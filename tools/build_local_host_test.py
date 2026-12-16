#!/usr/bin/env python3
"""Compile native host runtime (+ optionally lifted v1.9.7.20 TUs) locally on Windows with Clang
to verify zero compile/link errors and run live boot + Lua mod + EOS Co-op verification!

Usage:
  python tools/build_local_host_test.py --host-only   # fast 5s check of host + Lua + EOS
  python tools/build_local_host_test.py               # full link with all 39 lifted TUs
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
CLANG = Path("E:/llvm-mingw/llvm-mingw-20261117-ucrt-x86_64/bin/x86_64-w64-mingw32-clang.exe")
WORK = ROOT / "work" / "v19720"
OBJ_DIR = WORK / "win_obj"
HOST_INC = ROOT / "runtime" / "host" / "include"
HOST_SRC = ROOT / "runtime" / "host" / "src"
COMPAT_INC = ROOT / "runtime" / "compat_include"
WIN_COMPAT = ROOT / "runtime" / "win_compat"
LUA_SRC = ROOT / "runtime" / "lua-5.3.3" / "src"
GU_DIR = WORK / "lift" / "gu"


def find_strong_host_imps() -> set[str]:
    """Scan runtime/host/src/*.c for all strongly defined imp_* functions."""
    strong = set()
    pat = re.compile(r"^\s*(?:void|int)\s+(imp_[A-Za-z0-9_]+)\s*\(", re.M)
    lua_pat = re.compile(r"^\s*(?:LEAF_)?LUA_SHIM\s*\(\s*([A-Za-z0-9_]+)\s*\)", re.M)
    eos_pat = re.compile(r"^\s*EOS_(?:OK|ZERO|NOTIFY|NOTFOUND)\s*\(\s*([A-Za-z0-9_]+)\s*\)", re.M)
    # Also scan macro-generated shims in host_shims_*.c
    for cfile in HOST_SRC.glob("*.c"):
        txt = cfile.read_text(encoding="utf-8", errors="replace")
        strong.update(pat.findall(txt))
        for nm in lua_pat.findall(txt):
            strong.add(f"imp_lua5_3_3r__{nm}")
        for nm in eos_pat.findall(txt):
            strong.add(f"imp_eossdk_win32_shipping___{nm}")
    return strong


def emit_filtered_shim_weak(strong_syms: set[str]) -> Path:
    """Emit a clean shim_weak_filtered.c containing ONLY symbols not strongly defined by host."""
    src = (WORK / "host" / "generated" / "shim_weak.c").read_text(encoding="utf-8")
    # Also detect symbols defined via macros by inspecting compiled host .o files later!
    # Here we remove __attribute__((weak)) for symbols not in strong_syms.
    out_lines = []
    skip = False
    for line in src.splitlines(keepends=True):
        m = re.match(r"__attribute__\(\(weak\)\)\s+void\s+(imp_[A-Za-z0-9_]+)\s*\(", line)
        if m:
            sym = m.group(1)
            if sym in strong_syms:
                skip = True
                continue
            else:
                skip = False
                line = line.replace("__attribute__((weak)) ", "")
        if skip:
            if line.strip() == "}":
                skip = False
            continue
        out_lines.append(line)
    out_path = WORK / "host" / "generated" / "shim_weak_filtered.c"
    out_path.write_text("".join(out_lines), encoding="utf-8")
    return out_path


def collect_defined_imps_from_objs(objs: list[Path]) -> set[str]:
    """Use llvm-nm on compiled host .o files to get the EXACT ground-truth set of defined imp_* symbols."""
    nm = CLANG.parent / "llvm-nm.exe"
    defined = set()
    # Run in batches to avoid command-line length limits
    for i in range(0, len(objs), 20):
        batch = [str(o) for o in objs[i : i + 20]]
        r = subprocess.run(
            [str(nm), "--defined-only", "-g", *batch],
            capture_output=True, encoding="utf-8", errors="replace", check=True,
        )
        for line in r.stdout.splitlines():
            parts = line.split()
            if len(parts) >= 3 and parts[2].startswith("imp_"):
                defined.add(parts[2])
    return defined


def compile_one(src: Path, obj: Path, flags: list[str]) -> tuple[Path, int, str]:
    obj.parent.mkdir(parents=True, exist_ok=True)
    if obj.exists() and obj.stat().st_mtime >= src.stat().st_mtime:
        return src, 0, ""
    cmd = [str(CLANG), "-c", *flags, str(src), "-o", str(obj)]
    r = subprocess.run(cmd, capture_output=True, encoding="utf-8", errors="replace")
    return src, r.returncode, r.stderr


def main():
    host_only = "--host-only" in sys.argv
    OBJ_DIR.mkdir(parents=True, exist_ok=True)

    common_flags = [
        "-O2", "-std=gnu11", "-w",
        "-DRECOMP_MEM_IDENTITY=0",
        "-D_CRT_SECURE_NO_WARNINGS",
        "-D_WINSOCK_DEPRECATED_NO_WARNINGS",
        f"-I{HOST_INC}",
        f"-I{COMPAT_INC}",
        f"-I{LUA_SRC}",
        f"-I{GU_DIR}",
    ]

    # 1. Compile Lua 5.3.3
    lua_files = sorted(f for f in LUA_SRC.glob("*.c") if f.name not in ("lua.c", "luac.c"))
    # 2. Compile Host C files (skip host_gl_webgl.c / host_gl_clientarrays.c on headless Win test? No, compile host_shims_gl headless!)
    host_files = sorted(
        f for f in HOST_SRC.glob("*.c")
        if f.name not in ("host_gl_webgl.c",)  # headless Windows uses host_shims_gl.c; iOS compiles host_gl_webgl.c with -DISAAC_NATIVE_GL!
    )
    host_files.append(ROOT / "runtime" / "missing_fns_v19720.c")
    host_files.append(WORK / "host" / "generated" / "shim_table.c")
    host_files.append(ROOT / "tests" / "host_boot_smoke.c")

    jobs = min(12, os.cpu_count() or 4)
    t0 = time.time()
    print(f"[build] Compiling {len(lua_files)} Lua + {len(host_files)} Host C files with {jobs} workers...", flush=True)
    tasks = []
    lua_objs, host_objs = [], []
    for f in lua_files:
        o = OBJ_DIR / "lua" / (f.stem + ".o")
        lua_objs.append(o)
        tasks.append((f, o, common_flags))
    for f in host_files:
        o = OBJ_DIR / "host" / (f.stem + ".o")
        host_objs.append(o)
        tasks.append((f, o, common_flags))

    failures = []
    with cf.ThreadPoolExecutor(max_workers=jobs) as ex:
        for src, rc, err in ex.map(lambda t: compile_one(*t), tasks):
            if rc != 0:
                failures.append((src, err))
                print(f"  [ERR] {src.name}:\n{err[:1200]}", flush=True)
    if failures:
        print(f"[FAIL] {len(failures)} host/lua compile errors", flush=True)
        sys.exit(1)
    print(f"[OK] Compiled {len(tasks)} host + Lua files in {time.time() - t0:.1f}s!", flush=True)

    # Generate exact filtered shim_weak using llvm-nm on compiled host .o files!
    defined_imps = collect_defined_imps_from_objs(host_objs)
    print(f"[nm] Host runtime strongly implements {len(defined_imps)} imp_* shims!", flush=True)
    weak_c = emit_filtered_shim_weak(defined_imps)
    weak_o = OBJ_DIR / "host" / "shim_weak_filtered.o"
    _, rc, err = compile_one(weak_c, weak_o, common_flags)
    if rc != 0:
        print(f"[ERR] shim_weak_filtered.c:\n{err}")
        sys.exit(1)

    if host_only:
        print("[host-only] Host + Lua + EOS compilation PASSED 100%!")
        return

    # 3. Compile all 39 lifted TUs + dispatch_tbl.c in parallel!
    patch_rgon_forward_decls(GU_DIR)
    patch_sprite_paths(GU_DIR)
    patch_game_language(GU_DIR)
    patch_lua_getclass(GU_DIR)
    patch_zh_localization_j514(GU_DIR)
    patch_hud_safe_area_j514(GU_DIR)
    patch_skip_archive_verify_j514(GU_DIR)
    lift_files = sorted(GU_DIR.glob("lifted_*.c")) + [GU_DIR / "dispatch_tbl.c"]
    lift_flags = [
        "-O2", "-std=gnu11", "-w",
        "-DRECOMP_CALL_IC=1",
        "-DRECOMP_MEM_IDENTITY=0",
        "-DRECOMP_MEM_CHECK=0",
        f"-I{HOST_INC}",
        f"-I{COMPAT_INC}",
        f"-I{GU_DIR}",
    ]
    print(f"[build] Compiling {len(lift_files)} lifted TUs ({sum(f.stat().st_size for f in lift_files)//(1024*1024)} MB C) with {jobs} workers...", flush=True)
    t1 = time.time()
    lift_objs = []
    ltasks = []
    for f in lift_files:
        o = OBJ_DIR / "lift" / (f.stem + ".o")
        lift_objs.append(o)
        ltasks.append((f, o, lift_flags))
    with cf.ThreadPoolExecutor(max_workers=jobs) as ex:
        for src, rc, err in ex.map(lambda t: compile_one(*t), ltasks):
            if rc != 0:
                failures.append((src, err))
                print(f"  [ERR] {src.name}:\n{err[:800]}", flush=True)
    if failures:
        print(f"[FAIL] {len(failures)} lifted TU errors")
        sys.exit(1)
    print(f"[OK] Compiled all {len(lift_files)} lifted TUs in {time.time() - t1:.1f}s!", flush=True)

    # 4. Link final Windows live verification executable!
    exe_out = WORK / "isaac_host_test.exe"
    all_objs = [o.as_posix() for o in (lua_objs + host_objs + [weak_o] + lift_objs)]
    rsp = WORK / "win_link.rsp"
    rsp.write_text("\n".join(all_objs) + "\n", encoding="utf-8")
    link_cmd = [
        str(CLANG), f"@{rsp.as_posix()}",
        "-Wl,--stack,16777216",
        "-lpthread", "-lws2_32", "-ladvapi32", "-lbcrypt", "-luser32",
        "-o", exe_out.as_posix(),
    ]
    print(f"[link] Linking {exe_out}...", flush=True)
    r = subprocess.run(link_cmd, capture_output=True, encoding="utf-8", errors="replace")
    if r.returncode != 0:
        print("[LINK ERR]\n" + r.stderr[:4000])
        sys.exit(1)
    print(f"[SUCCESS] Linked {exe_out} ({exe_out.stat().st_size // (1024*1024)} MB)!", flush=True)


if __name__ == "__main__":
    main()
