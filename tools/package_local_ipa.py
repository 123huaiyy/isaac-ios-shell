#!/usr/bin/env python3
"""Assemble the final self-contained unsigned iOS IPA locally on Windows:
  - Starts from GitHub Actions' open-source Isaac-iOS-Shell-unsigned.ipa
  - Injects locally cross-compiled ARM64 Frameworks/libisaac_lifted.dylib
  - Injects local isaac.segs.bin, game resources/ (packed/*.a + scripts/), rgon_mod/, and official icons
  - Preserves exact POSIX executable mode bits (0o755 on Mach-O executables & dylibs)
  - Stores already-compressed assets (ZIP_STORED) for fast sideloading via TrollStore / LiveContainer / SideStore
"""
from __future__ import annotations

import shutil
import sys
import time
import zipfile
from pathlib import Path

from extract_exe_icon import extract_ios_icons

ROOT = Path("E:/IsaacIOS")
GAME_DIR = Path("E:/IsaacGame")
SHELL_IPA = ROOT / "out" / "ci" / "Isaac-iOS-Shell-unsigned.ipa"
LIFTED_DYLIB = ROOT / "work" / "v19720" / "ios_out" / "libisaac_lifted.dylib"
SEGS_BIN = ROOT / "work" / "v19720" / "host" / "isaac.segs.bin"
RGON_MOD = ROOT / "runtime" / "rgon_mod"
STAGE_DIR = ROOT / "work" / "v19720" / "ipa_stage"
DIST_DIR = ROOT / "dist"
FINAL_IPA = DIST_DIR / "Isaac-RepentancePlus-1.9.7.20-iOS-unsigned.ipa"

STORE_EXTS = {".a", ".png", ".ogg", ".ogv", ".jpg", ".jpeg", ".zip", ".mp4", ".wav"}


def add_dir_to_zip(zf: zipfile.ZipFile, base_dir: Path, rel_root: Path) -> tuple[int, int]:
    files = 0
    total_bytes = 0
    # Emit explicit Unix directory entries first (matching Xcode / macOS zip -r)
    dirs = [base_dir] + [p for p in sorted(base_dir.rglob("*")) if p.is_dir()]
    for d in dirs:
        arcdir = d.relative_to(rel_root).as_posix().rstrip("/") + "/"
        zi = zipfile.ZipInfo(arcdir)
        st = d.stat()
        zi.date_time = time.localtime(st.st_mtime)[:6]
        zi.create_system = 3  # Unix
        zi.external_attr = (0o40755 << 16) | 0x10
        zf.writestr(zi, b"", compress_type=zipfile.ZIP_STORED)

    for p in sorted(base_dir.rglob("*")):
        if p.is_dir():
            continue
        arcname = p.relative_to(rel_root).as_posix()
        is_exec = (
            arcname == "Payload/Isaac.app/Isaac"
            or (arcname.startswith("Payload/Isaac.app/Frameworks/") and arcname.endswith(".dylib"))
        )
        mode = 0o100755 if is_exec else 0o100644
        zi = zipfile.ZipInfo(arcname)
        st = p.stat()
        zi.date_time = time.localtime(st.st_mtime)[:6]
        zi.create_system = 3  # Unix
        zi.external_attr = mode << 16
        compress = zipfile.ZIP_STORED if p.suffix.lower() in STORE_EXTS else zipfile.ZIP_DEFLATED
        with p.open("rb") as fh:
            data = fh.read()
        zf.writestr(zi, data, compress_type=compress)
        files += 1
        total_bytes += len(data)
    return files, total_bytes


def main() -> int:
    t0 = time.time()
    for req in (SHELL_IPA, LIFTED_DYLIB, SEGS_BIN, GAME_DIR / "resources", GAME_DIR / "isaac-ng.exe"):
        if not req.exists():
            print(f"[ERROR] Missing required input: {req}", file=sys.stderr)
            return 1

    if STAGE_DIR.exists():
        shutil.rmtree(STAGE_DIR)
    STAGE_DIR.mkdir(parents=True, exist_ok=True)
    DIST_DIR.mkdir(parents=True, exist_ok=True)

    print(f"[ipa] 1/5 Unpacking open-source shell {SHELL_IPA.name}...")
    with zipfile.ZipFile(SHELL_IPA, "r") as zin:
        zin.extractall(STAGE_DIR)

    app_dir = STAGE_DIR / "Payload" / "Isaac.app"
    # Remove shell-only _CodeSignature/CodeResources so it doesn't conflict with added game resources/lifted dylib
    stale_cs = app_dir / "_CodeSignature"
    if stale_cs.exists():
        shutil.rmtree(stale_cs)
    fw_dir = app_dir / "Frameworks"
    fw_dir.mkdir(parents=True, exist_ok=True)

    print(f"[ipa] 2/5 Extracting official icons from {GAME_DIR / 'isaac-ng.exe'}...")
    extract_ios_icons(GAME_DIR / "isaac-ng.exe", app_dir)

    print("[ipa] 3/5 Injecting ARM64 libisaac_lifted.dylib, isaac.segs.bin, and rgon_mod/...")
    shutil.copy2(LIFTED_DYLIB, fw_dir / "libisaac_lifted.dylib")
    shutil.copy2(SEGS_BIN, app_dir / "isaac.segs.bin")
    dst_rgon = app_dir / "rgon_mod"
    if dst_rgon.exists():
        shutil.rmtree(dst_rgon)
    shutil.copytree(RGON_MOD, dst_rgon)

    print("[ipa] 4/5 Injecting Repentance+ v1.9.7.20 resources/ (stripping PC/macOS/Linux .so/.dll binaries)...")
    dst_res = app_dir / "resources"
    if dst_res.exists():
        shutil.rmtree(dst_res)

    def _ignore_desktop_binaries(src: str, names: list[str]) -> set[str]:
        ignored: set[str] = set()
        for n in names:
            nl = n.lower()
            if nl in ("linux32", "linux64") or nl.endswith((".so", ".dll", ".dylib", ".exe")):
                ignored.add(n)
        return ignored

    shutil.copytree(GAME_DIR / "resources", dst_res, ignore=_ignore_desktop_binaries)

    # Audit: ensure ZERO foreign Mach-O binaries exist under resources/ (which break ZSign in LiveContainer 3.8.14)
    for f in dst_res.rglob("*"):
        if not f.is_file() or f.stat().st_size < 4:
            continue
        hdr = f.read_bytes()[:4]
        if hdr in (b"\xcf\xfa\xed\xfe", b"\xce\xfa\xed\xfe", b"\xca\xfe\xba\xbe", b"\xbe\xba\xfe\xca"):
            print(f"[FAIL] Foreign Mach-O binary leaked into resources/: {f}", file=sys.stderr)
            return 1

    print(f"[ipa] 5/5 Writing final unsigned IPA -> {FINAL_IPA}...")
    if FINAL_IPA.exists():
        FINAL_IPA.unlink()
    with zipfile.ZipFile(FINAL_IPA, "w", allowZip64=True) as zf:
        nfiles, raw_bytes = add_dir_to_zip(zf, STAGE_DIR / "Payload", STAGE_DIR)

    ipa_mb = FINAL_IPA.stat().st_size / (1024.0 * 1024.0)
    raw_mb = raw_bytes / (1024.0 * 1024.0)
    print(f"[SUCCESS] Packaged {FINAL_IPA} ({ipa_mb:.1f} MiB compressed, {raw_mb:.1f} MiB uncompressed, {nfiles} files) in {time.time() - t0:.1f}s!")

    # Verify critical IPA entries & POSIX executable bits
    required = [
        "Payload/Isaac.app/Isaac",
        "Payload/Isaac.app/Info.plist",
        "Payload/Isaac.app/Frameworks/libisaac_host.dylib",
        "Payload/Isaac.app/Frameworks/libisaac_lifted.dylib",
        "Payload/Isaac.app/isaac.segs.bin",
        "Payload/Isaac.app/rgon_mod/rgon.lua",
        "Payload/Isaac.app/resources/packed/repentance.a",
        "Payload/Isaac.app/AppIcon60x60@3x.png",
    ]
    with zipfile.ZipFile(FINAL_IPA, "r") as zchk:
        names = set(zchk.namelist())
        for r in required:
            if r not in names:
                print(f"[FAIL] Missing entry in IPA: {r}", file=sys.stderr)
                return 1
            info = zchk.getinfo(r)
            mode = (info.external_attr >> 16) & 0o7777
            print(f"  [OK] {r:55s} {info.file_size/1048576:7.2f} MiB  mode={oct(mode)}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
