#!/usr/bin/env python3
"""Assemble self-contained unsigned iOS IPAs locally on Windows by APPENDING
directly onto a verbatim copy of the verified macOS `xcodebuild` Shell IPA:
  - Preserves EVERY entry from Isaac-iOS-Shell-unsigned.ipa bit-for-bit
    (Isaac, Info.plist, Assets.car, LaunchScreen.storyboardc, AppIcon CgBI PNGs,
     _CodeSignature/CodeResources, Frameworks/libisaac_host.dylib, rgon_mod/)
  - Outputs BOTH:
      1. dist/Isaac-Engine-Test-v6.ipa (~24 MiB: Shell + libisaac_lifted.dylib + isaac.segs.bin)
      2. dist/Isaac-RepentancePlus-1.9.7.20-iOS-unsigned.ipa (~1.50 GiB: Full game with GameData/resources/)
  - Strips all PC/macOS/Linux native binaries (.so/.dll/.dylib/.exe, linux32/, linux64/)
"""
from __future__ import annotations

import argparse
import shutil
import struct
import sys
import time
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
GAME_DIR = Path("E:/IsaacGame")
SHELL_IPA = ROOT / "out" / "ci" / "Isaac-iOS-Shell-unsigned.ipa"
LIFTED_DYLIB = ROOT / "work" / "v19720" / "ios_out" / "libisaac_lifted.dylib"
SEGS_BIN = ROOT / "work" / "v19720" / "host" / "isaac.segs.bin"
LOCALIZED_PACKS = ROOT / "work" / "v19720" / "localized_packs"

STORE_EXTS = {".a", ".png", ".ogg", ".ogv", ".jpg", ".jpeg", ".zip", ".mp4", ".wav"}
LEGACY_CHINESE_MENUS = (
    "gamemenu.anm2", "gamemenu.png",
    "optionsextra.png", "optionsmenu.anm2", "optionsmenu.png", "optionsmenudark.png",
)


def file_entry(src: Path, arcname: str, mode: int, compress: int) -> zipfile.ZipInfo:
    zi = zipfile.ZipInfo(arcname)
    st = src.stat()
    zi.date_time = time.localtime(st.st_mtime)[:6]
    zi.create_system = 3  # Unix
    zi.external_attr = mode << 16
    zi.compress_type = compress
    zi.file_size = st.st_size
    return zi


def append_file(zf: zipfile.ZipFile, src: Path, arcname: str, mode: int, compress: int) -> int:
    zi = file_entry(src, arcname, mode, compress)
    with src.open("rb") as inp, zf.open(zi, "w", force_zip64=zi.file_size >= zipfile.ZIP64_LIMIT) as out:
        shutil.copyfileobj(inp, out, length=4 * 1024 * 1024)
    return zi.file_size


def archive_path_hash(path: str) -> tuple[int, int]:
    first, second = 0x1505, 0x5BB2220E
    for byte in path.encode("ascii"):
        first = (first * 33 + byte) & 0xFFFFFFFF
        second = ((second ^ byte) * 0x01000193) & 0xFFFFFFFF
    return first, second


def append_chinese_archive(zf: zipfile.ZipFile, src: Path, arcname: str) -> int:
    # The shipped Chinese menu artwork predates Repentance+'s online entry
    # and settings. Without these index entries the engine uses its current menus.
    # The original archive and all localized artwork bytes stay intact.
    data = bytearray(src.read_bytes())
    if len(data) < 16 or data[:7] != b"ARCH000":
        raise ValueError(f"Unrecognized Chinese resource archive: {src}")
    table_offset, count = struct.unpack_from("<IH", data, 8)
    if table_offset < 16 or table_offset + count * 20 != len(data):
        raise ValueError(f"Invalid Chinese resource archive index: {src}")
    excluded = {archive_path_hash(f"resources.zh/gfx/ui/main menu/{name}") for name in LEGACY_CHINESE_MENUS}
    rows = [data[pos:pos + 20] for pos in range(table_offset, len(data), 20)]
    compatible = [row for row in rows if struct.unpack_from("<II", row) not in excluded]
    struct.pack_into("<H", data, 12, len(compatible))
    data[table_offset:] = b"".join(compatible)
    zf.writestr(file_entry(src, arcname, 0o100644, zipfile.ZIP_STORED), data)
    return len(data)


def append_dir_entry(zf: zipfile.ZipFile, arcdir: str, mtime: float) -> None:
    zi = zipfile.ZipInfo(arcdir.rstrip("/") + "/")
    zi.date_time = time.localtime(mtime)[:6]
    zi.create_system = 3  # Unix
    zi.external_attr = (0o40755 << 16) | 0x10
    zf.writestr(zi, b"", compress_type=zipfile.ZIP_STORED)


def should_skip_resource(rel_p: Path, is_dir: bool) -> bool:
    for part in rel_p.parts:
        if part.lower() in ("linux32", "linux64"):
            return True
    if not is_dir and rel_p.suffix.lower() in (".so", ".dll", ".dylib", ".exe"):
        return True
    return False


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--game-dir", type=Path, default=GAME_DIR)
    parser.add_argument("--output-dir", type=Path, default=ROOT / "dist")
    parser.add_argument("--shell-ipa", type=Path, default=SHELL_IPA)
    args = parser.parse_args()
    engine_test_ipa = args.output_dir / "Isaac-Engine-Test-v6.ipa"
    final_ipa = args.output_dir / "Isaac-RepentancePlus-1.9.7.20-iOS-unsigned.ipa"
    res_root = args.game_dir / "resources"
    t0 = time.time()
    for req in (args.shell_ipa, LIFTED_DYLIB, SEGS_BIN, res_root):
        if not req.exists():
            print(f"[ERROR] Missing required input: {req}", file=sys.stderr)
            return 1

    args.output_dir.mkdir(parents=True, exist_ok=True)

    # 1. Build Engine-only IPA (~22 MiB) by verbatim-copying the working macOS Shell IPA & appending lifted dylib + segs
    print(f"[ipa] 1/3 Building Engine Test IPA -> {engine_test_ipa.name} (verbatim Shell + lifted dylib + segs)...")
    shutil.copy2(args.shell_ipa, engine_test_ipa)
    with zipfile.ZipFile(engine_test_ipa, "a", allowZip64=True) as zf:
        existing = set(zf.namelist())
        assert "Payload/Isaac.app/Isaac" in existing
        assert "Payload/Isaac.app/Frameworks/libisaac_host.dylib" in existing
        append_file(zf, LIFTED_DYLIB, "Payload/Isaac.app/Frameworks/libisaac_lifted.dylib", 0o100755, zipfile.ZIP_DEFLATED)
        append_file(zf, SEGS_BIN, "Payload/Isaac.app/isaac.segs.bin", 0o100644, zipfile.ZIP_DEFLATED)

    eng_mb = engine_test_ipa.stat().st_size / (1024.0 * 1024.0)
    print(f"[OK]  Built {engine_test_ipa.name} ({eng_mb:.2f} MiB) in {time.time() - t0:.1f}s!")

    # 2. Build Full IPA (~1.50 GiB) by copying Engine Test IPA & appending clean GameData/resources/
    #    CRITICAL Apple iOS CFBundle rule: NEVER create a top-level Payload/Isaac.app/resources/
    #    (or Resources/) directory! CoreFoundation _CFBundleGetBundleVersionForURL matches
    #    "Resources" case-insensitively and misclassifies the flat iOS .app as a legacy wrapped
    #    bundle, causing instant crash before main()! Placing assets in GameData/resources/ keeps
    #    the .app root 100% Apple-compliant while preserving the exact PC resources/ subtree.
    print(f"[ipa] 2/3 Appending Repentance+ v1.9.7.20 GameData/resources/ -> {final_ipa.name}...")
    shutil.copy2(engine_test_ipa, final_ipa)
    added_files = 0
    added_bytes = 0
    with zipfile.ZipFile(final_ipa, "a", allowZip64=True) as zf:
        append_dir_entry(zf, "Payload/Isaac.app/GameData/", res_root.stat().st_mtime)
        append_dir_entry(zf, "Payload/Isaac.app/GameData/resources/", res_root.stat().st_mtime)
        dirs = [p for p in sorted(res_root.rglob("*")) if p.is_dir() and not should_skip_resource(p.relative_to(res_root), True)]
        for d in dirs:
            rel = d.relative_to(res_root).as_posix()
            append_dir_entry(zf, f"Payload/Isaac.app/GameData/resources/{rel}/", d.stat().st_mtime)

        for p in sorted(res_root.rglob("*")):
            if p.is_dir():
                continue
            rel_p = p.relative_to(res_root)
            if should_skip_resource(rel_p, False):
                continue
            # Audit: guarantee ZERO foreign Mach-O binaries in resources/
            if p.stat().st_size >= 4:
                with p.open("rb") as fh:
                    hdr = fh.read(4)
                if hdr in (b"\xcf\xfa\xed\xfe", b"\xce\xfa\xed\xfe", b"\xca\xfe\xba\xbe", b"\xbe\xba\xfe\xca"):
                    print(f"[FAIL] Foreign Mach-O leaked into resources/: {p}", file=sys.stderr)
                    return 1
            arcname = f"Payload/Isaac.app/GameData/resources/{rel_p.as_posix()}"
            comp = zipfile.ZIP_STORED if p.suffix.lower() in STORE_EXTS else zipfile.ZIP_DEFLATED
            rel_posix = rel_p.as_posix()
            if rel_posix == "packed/afterbirthp.a" and (LOCALIZED_PACKS / "afterbirthp.a").exists():
                ovl = LOCALIZED_PACKS / "afterbirthp.a"
                print(f"[ipa]     overlay localized {rel_posix} ({ovl.stat().st_size / 1048576:.2f} MiB)")
                added_bytes += append_file(zf, ovl, arcname, 0o100644, comp)
            elif rel_posix == "packed/repentance_zh.a":
                ovl = LOCALIZED_PACKS / "repentance_zh.a"
                if ovl.exists():
                    print(f"[ipa]     overlay localized {rel_posix} ({ovl.stat().st_size / 1048576:.2f} MiB)")
                    added_bytes += append_file(zf, ovl, arcname, 0o100644, comp)
                else:
                    added_bytes += append_chinese_archive(zf, p, arcname)
            else:
                added_bytes += append_file(zf, p, arcname, 0o100644, comp)
            added_files += 1

    ipa_mb = final_ipa.stat().st_size / (1024.0 * 1024.0)
    print(f"[ipa] 3/3 Verifying final IPA ({ipa_mb:.2f} MiB, +{added_files} resource files, {added_bytes/1048576:.1f} MiB) in {time.time() - t0:.1f}s...")

    required = [
        "Payload/Isaac.app/Isaac",
        "Payload/Isaac.app/Info.plist",
        "Payload/Isaac.app/Assets.car",
        "Payload/Isaac.app/LaunchScreen.storyboardc/Info.plist",
        "Payload/Isaac.app/_CodeSignature/CodeResources",
        "Payload/Isaac.app/Frameworks/libisaac_host.dylib",
        "Payload/Isaac.app/Frameworks/libisaac_lifted.dylib",
        "Payload/Isaac.app/isaac.segs.bin",
        "Payload/Isaac.app/rgon_mod/rgon.lua",
        "Payload/Isaac.app/GameData/resources/packed/repentance.a",
        "Payload/Isaac.app/GameData/resources/packed/afterbirthp.a",
        "Payload/Isaac.app/GameData/resources/packed/repentance_zh.a",
    ]
    with zipfile.ZipFile(final_ipa, "r") as zchk:
        names = set(zchk.namelist())
        for n in names:
            parts = n.split("/")
            if len(parts) >= 3 and parts[0] == "Payload" and parts[1] == "Isaac.app":
                if parts[2].lower() == "resources":
                    print(f"[FAIL] Forbidden top-level iOS .app/resources entry: {n}", file=sys.stderr)
                    return 1
        for r in required:
            if r not in names:
                print(f"[FAIL] Missing entry: {r}", file=sys.stderr)
                return 1
            info = zchk.getinfo(r)
            mode = (info.external_attr >> 16) & 0o7777
            print(f"  [OK] {r:56s} {info.file_size/1048576:7.2f} MiB  mode={oct(mode)}")
    print(f"[SUCCESS] Packaged {engine_test_ipa.name} + {final_ipa.name}!")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
