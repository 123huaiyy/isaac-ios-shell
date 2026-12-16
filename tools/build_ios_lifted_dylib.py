#!/usr/bin/env python3
"""Cross-compile Repentance+ v1.9.7.20.J514 lifted C TUs locally on Windows into
native ARM64 iOS 16+ Mach-O Frameworks/libisaac_lifted.dylib using LLVM Clang + ld64.lld
and the open-source .tbd stubs exported by GitHub Actions macOS-15 CI.

ZERO copyrighted game code ever leaves this Windows machine!
"""
from __future__ import annotations

import concurrent.futures as cf
import os
import re
import subprocess
import sys
import time
from pathlib import Path

from patch_lifted_v19720 import (
    patch_game_language,
    patch_hud_safe_area_j514,
    patch_lua_getclass,
    patch_rgon_forward_decls,
    patch_skip_archive_verify_j514,
    patch_sprite_paths,
    patch_zh_localization_j514,
)

ROOT = Path(__file__).resolve().parents[1]
LLVM_BIN = Path("E:/LLVM/bin")
CLANG = LLVM_BIN / "clang.exe"
LD64_LLD = LLVM_BIN / "ld64.lld.exe"
LLVM_READOBJ = LLVM_BIN / "llvm-readobj.exe"
LLVM_NM = LLVM_BIN / "llvm-nm.exe"

WORK = ROOT / "work" / "v19720"
GU_DIR = WORK / "lift" / "gu"
GEN_DIR = WORK / "host" / "generated"
OBJ_DIR = WORK / "ios_obj"
OUT_DIR = WORK / "ios_out"
SDK_DIR = ROOT / "out" / "ci" / "ios-cross-sdk"

IOS_CROSS_INC = ROOT / "runtime" / "ios_cross_inc"
COMPAT_INC = ROOT / "runtime" / "compat_include"
HOST_INC = ROOT / "runtime" / "host" / "include"


def load_host_exports() -> set[str]:
    exp_file = SDK_DIR / "libisaac_host.exports.txt"
    tbd_file = SDK_DIR / "libisaac_host.tbd"
    syms: set[str] = set()
    if exp_file.exists():
        for line in exp_file.read_text(encoding="utf-8", errors="replace").splitlines():
            s = line.strip()
            if s.startswith("_"):
                syms.add(s[1:])
            elif s:
                syms.add(s)
    elif tbd_file.exists():
        txt = tbd_file.read_text(encoding="utf-8", errors="replace")
        for m in re.findall(r"_imp_[A-Za-z0-9_]+", txt):
            syms.add(m[1:])
    else:
        raise FileNotFoundError(f"Missing CI cross-link stubs in {SDK_DIR}")
    return syms


def emit_filtered_shim_weak_ios(strong_syms: set[str]) -> Path:
    src = (GEN_DIR / "shim_weak.c").read_text(encoding="utf-8")
    out_lines: list[str] = []
    skip = False
    kept = 0
    skipped = 0
    for line in src.splitlines(keepends=True):
        m = re.match(r"__attribute__\(\(weak\)\)\s+void\s+(imp_[A-Za-z0-9_]+)\s*\(", line)
        if m:
            sym = m.group(1)
            if sym in strong_syms:
                skip = True
                skipped += 1
                continue
            skip = False
            kept += 1
            line = line.replace("__attribute__((weak)) ", "")
        if skip:
            if line.strip() == "}":
                skip = False
            continue
        out_lines.append(line)
    out_path = GEN_DIR / "shim_weak_ios.c"
    out_path.write_text("".join(out_lines), encoding="utf-8")
    print(f"[tbd] Filtered shim_weak_ios.c: {skipped} provided by libisaac_host.dylib, {kept} trap stubs kept.")
    return out_path


def compile_one(src: Path, obj: Path, flags: list[str]) -> tuple[Path, int, str]:
    if obj.exists() and obj.stat().st_mtime >= src.stat().st_mtime:
        return (src, 0, "cached")
    cmd = [str(CLANG), *flags, "-c", str(src), "-o", str(obj)]
    r = subprocess.run(cmd, capture_output=True, encoding="utf-8", errors="replace")
    return (src, r.returncode, r.stderr)


def main() -> int:
    t0 = time.time()
    compile_only = "--compile-only" in sys.argv
    OBJ_DIR.mkdir(parents=True, exist_ok=True)
    OUT_DIR.mkdir(parents=True, exist_ok=True)

    host_tbd = SDK_DIR / "libisaac_host.tbd"
    sys_tbd = SDK_DIR / "libSystem.B.tbd"
    shim_weak_ios: Path | None = None
    if not compile_only:
        if not host_tbd.exists() or not sys_tbd.exists():
            print(f"[ERROR] Missing .tbd files in {SDK_DIR}", file=sys.stderr)
            return 1
        strong_syms = load_host_exports()
        imp_count = sum(1 for s in strong_syms if s.startswith("imp_"))
        print(f"[tbd] Loaded {len(strong_syms)} exported symbols ({imp_count} imp_* shims) from libisaac_host.dylib")
        shim_weak_ios = emit_filtered_shim_weak_ios(strong_syms)

    base_flags = [
        "--target=arm64-apple-ios16.0",
        "-fPIC",
        "-w",
        "-DISAAC_LIFTED_MODULE=1",
        "-DRECOMP_MEM_IDENTITY=0",
        "-DRECOMP_MEM_CHECK=0",
        f"-I{IOS_CROSS_INC.as_posix()}",
        f"-I{COMPAT_INC.as_posix()}",
        f"-I{HOST_INC.as_posix()}",
        f"-I{GU_DIR.as_posix()}",
    ]
    lifted_flags = ["-O2", "-DRECOMP_CALL_IC=1", *base_flags]
    glue_flags = ["-O2", *base_flags]

    jobs: list[tuple[Path, Path, list[str]]] = []
    patch_rgon_forward_decls(GU_DIR)
    patch_sprite_paths(GU_DIR)
    patch_game_language(GU_DIR)
    patch_lua_getclass(GU_DIR)
    patch_zh_localization_j514(GU_DIR)
    patch_hud_safe_area_j514(GU_DIR)
    patch_skip_archive_verify_j514(GU_DIR)
    lifted_tus = sorted(GU_DIR.glob("lifted_*.c"))
    for src in lifted_tus:
        jobs.append((src, OBJ_DIR / f"{src.stem}.o", lifted_flags))

    glue_sources = [
        GU_DIR / "dispatch_tbl.c",
        ROOT / "runtime" / "missing_fns_v19720.c",
        GEN_DIR / "shim_table.c",
        ROOT / "runtime" / "lifted_module_entry.c",
    ]
    if shim_weak_ios is not None:
        glue_sources.append(shim_weak_ios)
    for src in glue_sources:
        jobs.append((src, OBJ_DIR / f"glue_{src.stem}.o", glue_flags))

    workers = min(12, os.cpu_count() or 8)
    print(f"[ios-arm64] Cross-compiling {len(jobs)} C TUs (--target=arm64-apple-ios16.0) with {workers} workers...")
    t_comp = time.time()
    failed = 0
    cached = 0
    with cf.ThreadPoolExecutor(max_workers=workers) as ex:
        futs = [ex.submit(compile_one, s, o, fl) for s, o, fl in jobs]
        done = 0
        for fut in cf.as_completed(futs):
            src, rc, err = fut.result()
            done += 1
            if rc != 0:
                failed += 1
                print(f"[FAIL] {src.name}:\n{err[:1200]}", file=sys.stderr)
            elif err == "cached":
                cached += 1
            if done % 10 == 0 or done == len(jobs):
                print(f"  progress: {done}/{len(jobs)} ({time.time() - t_comp:.1f}s)")
    if failed:
        print(f"[ERROR] {failed} TU(s) failed to cross-compile!", file=sys.stderr)
        return 1
    print(f"[OK] Cross-compiled {len(jobs)} ARM64 iOS objects ({cached} cached) in {time.time() - t_comp:.1f}s!")
    if compile_only:
        return 0

    out_dylib = OUT_DIR / "libisaac_lifted.dylib"
    rsp = OUT_DIR / "link_ios.rsp"
    obj_paths = [o.as_posix() for _, o, _ in jobs]
    rsp.write_text("\n".join(obj_paths) + "\n", encoding="utf-8")

    link_cmd = [
        str(LD64_LLD),
        "-arch", "arm64",
        "-platform_version", "ios", "16.0", "18.5",
        "-dylib",
        "-install_name", "@rpath/libisaac_lifted.dylib",
        "-rpath", "@loader_path",
        "-rpath", "@executable_path/Frameworks",
        "-headerpad_max_install_names",
        "-adhoc_codesign",
        "-fixup_chains",
        "-u", "_isaac_lifted_module_register",
        f"@{rsp.as_posix()}",
        host_tbd.as_posix(),
        sys_tbd.as_posix(),
        "-o", out_dylib.as_posix(),
    ]
    print(f"[link] Linking {out_dylib} via ld64.lld (-adhoc_codesign)...")
    t_link = time.time()
    r = subprocess.run(link_cmd, capture_output=True, encoding="utf-8", errors="replace")
    if r.returncode != 0:
        print("[FAIL] ld64.lld link failed:", file=sys.stderr)
        print(r.stderr[:4000], file=sys.stderr)
        return r.returncode

    # CRITICAL Apple iOS arm64 dyld4/XNU/ZSign check:
    # 1. Align every LC_SEGMENT_64 (including __LINKEDIT) vmsize to 16 KiB (0x4000).
    # 2. If we modified header page 0, update page 0's SHA-256 hash inside the ad-hoc
    #    CodeDirectory so the ad-hoc LC_CODE_SIGNATURE remains 100% cryptographically valid!
    # 3. Also check ZSign's ReallocCodeSignSpace() arithmetic so even if ZSign expands
    #    the signature space on-device, the resulting __LINKEDIT.vmsize stays 16 KiB aligned!
    import hashlib
    import struct
    raw = bytearray(out_dylib.read_bytes())
    magic, _, _, _, ncmds, sizeofcmds, _ = struct.unpack_from("<IIIIIII", raw, 0)
    assert magic == 0xFEEDFACF, f"unexpected Mach-O magic {hex(magic)}"
    off = 32
    patched = 0
    cs_off = cs_size = None
    linkedit_off = None
    for _ in range(ncmds):
        cmd, cmdsize = struct.unpack_from("<II", raw, off)
        if cmd == 0x19:  # LC_SEGMENT_64
            segname = raw[off + 8 : off + 24].split(b"\x00", 1)[0].decode("ascii", "ignore")
            vmaddr, vmsize, fileoff, filesize = struct.unpack_from("<QQQQ", raw, off + 24)
            aligned_vm = (vmsize + 0x3FFF) & ~0x3FFF
            if segname == "__LINKEDIT":
                linkedit_off = off
            if aligned_vm != vmsize:
                struct.pack_into("<Q", raw, off + 32, aligned_vm)
                print(f"[macho] Aligned {segname}.vmsize: {hex(vmsize)} -> {hex(aligned_vm)} (16 KiB iOS page)")
                patched += 1
            assert (vmaddr & 0x3FFF) == 0, f"{segname}.vmaddr {hex(vmaddr)} not 16 KiB aligned"
        elif cmd == 0x1D:  # LC_CODE_SIGNATURE
            cs_off, cs_size = struct.unpack_from("<II", raw, off + 8)
        off += cmdsize

    assert cs_off is not None and cs_size is not None, "ld64.lld did not emit LC_CODE_SIGNATURE!"

    # Ensure ZSign's ReallocCodeSignSpace() (if triggered on LiveContainer 3.x) produces a 16 KiB-aligned __LINKEDIT.vmsize!
    # ZSign computes: uNewLength = cs_off + ByteAlign(((cs_off//4096)+1)*52, 4096) + 16384
    #                 new_vmsize = ByteAlign(vmsize + (uNewLength - file_len), 4096)
    def byte_align(v: int, a: int) -> int:
        return v if (v % a) == 0 else v + (a - (v % a))

    file_len = len(raw)
    u_new_len = cs_off + byte_align(((cs_off // 4096) + 1) * 52, 4096) + 65536
    if linkedit_off is not None and u_new_len > file_len:
        cur_vm = struct.unpack_from("<Q", raw, linkedit_off + 32)[0]
        zsign_vm = byte_align(cur_vm + (u_new_len - file_len), 4096)
        # Pad file_len (and LC_CODE_SIGNATURE.datasize + __LINKEDIT.filesize) slightly so zsign_vm % 0x4000 == 0,
        # OR even better: expand LC_CODE_SIGNATURE + __LINKEDIT right now so file_len >= u_new_len (ZSign signs IN-PLACE!).
        extra = byte_align(u_new_len - file_len, 16)
        if extra > 0:
            raw.extend(b"\x00" * extra)
            new_file_len = len(raw)
            le_fileoff = struct.unpack_from("<Q", raw, linkedit_off + 40)[0]
            new_le_filesz = new_file_len - le_fileoff
            new_le_vmsz = (new_le_filesz + 0x3FFF) & ~0x3FFF
            struct.pack_into("<Q", raw, linkedit_off + 32, new_le_vmsz)
            struct.pack_into("<Q", raw, linkedit_off + 48, new_le_filesz)
            # Update LC_CODE_SIGNATURE datasize to cover the trailing padding cleanly
            off = 32
            for _ in range(ncmds):
                cmd, cmdsize = struct.unpack_from("<II", raw, off)
                if cmd == 0x1D:
                    struct.pack_into("<I", raw, off + 12, new_file_len - cs_off)
                    cs_size = new_file_len - cs_off
                    break
                off += cmdsize
            patched += 1
            print(f"[macho] Pre-sized LC_CODE_SIGNATURE for ZSign in-place signing: +{extra} B, "
                  f"__LINKEDIT.vmsize={hex(new_le_vmsz)} (16 KiB aligned!), datasize={cs_size}")

    if patched:
        # Recompute page-0 SHA-256 hash inside the ad-hoc CS_CodeDirectory so ad-hoc sig stays 100% valid
        sb_magic, sb_len, sb_cnt = struct.unpack_from(">III", raw, cs_off)
        assert sb_magic == 0xFADE0CC0, f"unexpected SuperBlob magic {hex(sb_magic)}"
        for i in range(sb_cnt):
            btype, boff = struct.unpack_from(">II", raw, cs_off + 12 + i * 8)
            if btype == 0:  # CSSLOT_CODEDIRECTORY
                cd = cs_off + boff
                cd_magic, cd_len, cd_ver, cd_flags, hash_off, ident_off, n_special, n_code, code_limit, hash_size, hash_type, _plat, page_shift = struct.unpack_from(
                    ">IIIIIIIIIBBBB", raw, cd
                )
                assert cd_magic == 0xFADE0C02 and hash_size == 32 and hash_type == 2
                page_size = 1 << page_shift
                p0_hash = hashlib.sha256(bytes(raw[0:page_size])).digest()
                raw[cd + hash_off : cd + hash_off + 32] = p0_hash
                print(f"[macho] Refreshed ad-hoc CodeDirectory page-0 SHA-256 (pageSize={page_size}, nCodeSlots={n_code})")
                break
        out_dylib.write_bytes(bytes(raw))

    sz_mb = out_dylib.stat().st_size / (1024.0 * 1024.0)
    print(f"[SUCCESS] Linked {out_dylib} ({sz_mb:.2f} MiB) in {time.time() - t_link:.1f}s (total {time.time() - t0:.1f}s)!")

    # Verify Mach-O headers & exports
    v = subprocess.run(
        [str(LLVM_READOBJ), "--file-header", "--macho-version-min", "--needed-libs", str(out_dylib)],
        capture_output=True, encoding="utf-8", errors="replace", check=True,
    )
    print("=== Mach-O Verification ===")
    print(v.stdout.strip())
    nm_out = subprocess.run(
        [str(LLVM_NM), "-gU", str(out_dylib)],
        capture_output=True, encoding="utf-8", errors="replace", check=True,
    ).stdout
    has_reg = "_isaac_lifted_module_register" in nm_out
    print(f"Export _isaac_lifted_module_register: {'OK' if has_reg else 'MISSING!'}")
    return 0 if has_reg else 1


if __name__ == "__main__":
    raise SystemExit(main())
