#!/usr/bin/env python3
"""Lift Repentance+ v1.9.7.20.J514 to portable C (work/v19720/lift/gu).

1. Generates starts_union.txt from pe-index.sqlite + PE reloc code pointers +
   orphan addr escapes + boot/TLS/XI/XC + SEH FuncInfo catch handlers & continuations
   + all relocated REPENTOGON hooks.
2. Runs upstream lift_parallel.py across CPU cores.
3. Runs patch_reentry.py (using v1.9.7.20 call_cont.txt from pe-index.sqlite).
4. Runs mkdispatch.py (with v1.9.7.20 TEXT_HI and missing_fns_v19720.c) + mkstubs.py.
"""
from __future__ import annotations

import bisect
import json
import os
import sqlite3
import struct
import subprocess
import sys
import time
from pathlib import Path

from patch_lifted_v19720 import patch_sprite_paths

ROOT = Path(__file__).resolve().parents[1]
UPSTREAM = ROOT / "upstream" / "the-browsing-of-isaac"
LIFT_SCRIPTS = UPSTREAM / "scripts" / "recomp" / "lift"
WORK = ROOT / "work" / "v19720"
EXE_PATH = WORK / "isaac-ng.exe"
DB_PATH = WORK / "pe-index.sqlite"
LIFT_DIR = WORK / "lift"
GU_DIR = LIFT_DIR / "gu"
MISSING_FNS = ROOT / "runtime" / "missing_fns_v19720.c"


def build_starts_union() -> tuple[Path, Path, int]:
    LIFT_DIR.mkdir(parents=True, exist_ok=True)
    sys.path.insert(0, str(LIFT_SCRIPTS))
    from pe import PE32
    from codeptrs import code_pointers

    pe = PE32(str(EXE_PATH))
    text = pe.text()
    tlo, thi = text.vaddr, text.vaddr + text.vsize

    con = sqlite3.connect(DB_PATH)
    # 1. All indexed function starts (call targets + int3-padded starts)
    func_starts = {va for (va,) in con.execute("SELECT start FROM func")}
    valid_insns = {va for (va,) in con.execute("SELECT va FROM insn")}
    jtab_ranges = list(con.execute("SELECT start, end FROM seg WHERE kind='jtab' ORDER BY start"))
    jtab_starts = [a for a, _ in jtab_ranges]

    def is_jtab(va: int) -> bool:
        i = bisect.bisect_right(jtab_starts, va) - 1
        return i >= 0 and jtab_ranges[i][0] <= va < jtab_ranges[i][1]

    # 2. All .rdata/.data code pointers (vtables, callbacks, static inits, SEH)
    ptrs = code_pointers(pe)
    ptr_targets = {t for slots in ptrs.values() for _, t in slots if tlo <= t < thi and t in valid_insns and not is_jtab(t)}

    # 3. Orphan addr-escaped functions (including non-16-byte-aligned / post-ret /
    #    virtual thunks missed when requiring preceded_by_int3 & (dst & 0xf) == 0).
    mn_map = dict(con.execute("SELECT va, mn FROM insn"))
    ops_map = dict(con.execute("SELECT va, ops FROM insn"))
    extents = sorted(con.execute("SELECT start, end FROM func"))
    ext_lo = [a for a, _ in extents]

    def inside_func(va: int) -> bool:
        i = bisect.bisect_right(ext_lo, va) - 1
        return i >= 0 and extents[i][0] < va < extents[i][1]

    addr_refs: dict[int, list[tuple[int, str | None, str | None]]] = {}
    for dst, src, mn, ops in con.execute(
        "SELECT x.dst, x.src, i.mn, i.ops "
        "FROM xref x LEFT JOIN insn i ON i.va = x.src "
        "WHERE x.kind='addr' AND x.dst >= ? AND x.dst < ?",
        (tlo, thi),
    ):
        addr_refs.setdefault(dst, []).append((src, mn, ops))

    orphans = set()
    for dst, refs in addr_refs.items():
        if dst not in valid_insns or is_jtab(dst) or inside_func(dst):
            continue
        if any(0 < (dst - src) <= 16 and mn == "mov" and (ops or "").startswith("eax,") for src, mn, ops in refs):
            continue
        if 0x00b118a0 <= dst < 0x00b3a000 and (
            mn_map.get(dst) == "nop" or (mn_map.get(dst) == "mov" and (ops_map.get(dst) or "").startswith("eax, 0x"))
        ):
            continue
        orphans.add(dst)

    # 4. Boot tables (entry, main, TLS, XI/XC) + missed PE .reloc adjustors + RGON hooks
    boot = json.loads((WORK / "host" / "boot-tables.json").read_text(encoding="utf-8"))
    extra = {boot["entryVa"], boot["startup"]["scrtCommonMainSehVa"], boot["startup"]["mainVa"]}
    extra.update({0x0041854b, 0x0062b7e0})
    extra.update(boot["tls"].get("callbacks", []))
    for tbl in boot["startup"]["initTermTables"]:
        extra.update(v for v in tbl["targets"] if v)
    hooks_path = WORK / "rgon" / "hooks-20.json"
    if hooks_path.exists():
        hj = json.loads(hooks_path.read_text(encoding="utf-8"))
        for r in hj.get("resolved", []):
            extra.add(int(r["va"], 16))
    extra = {v for v in extra if tlo <= v < thi and v in valid_insns}

    # 5. Also collect all call continuations (va + size for call instructions) for patch_reentry.py
    call_conts = sorted({va for (va,) in con.execute("SELECT va + size FROM insn WHERE mn = 'call'")})
    con.close()

    union = sorted((func_starts & valid_insns) | ptr_targets | orphans | extra)
    starts_path = LIFT_DIR / "starts_union.txt"
    starts_path.write_text("".join(f"0x{va:08x}\n" for va in union), encoding="utf-8")

    cont_path = LIFT_DIR / "call_cont.txt"
    cont_path.write_text("".join(f"0x{va:08x}\n" for va in call_conts), encoding="utf-8")

    print(
        f"[starts] union={len(union)} (func={len(func_starts)}, ptrs={len(ptr_targets)}, "
        f"orphans={len(orphans)}, extra={len(extra)}); call_conts={len(call_conts)}",
        flush=True,
    )
    return starts_path, cont_path, thi


def run_parallel_lift(starts_path: Path, jobs: int) -> None:
    GU_DIR.mkdir(parents=True, exist_ok=True)
    cmd = [
        sys.executable,
        str(LIFT_SCRIPTS / "lift_parallel.py"),
        "--jobs", str(jobs),
        "--exe", str(EXE_PATH),
        "--pe-index", str(DB_PATH),
        "--imports", str(WORK / "census" / "imports.json"),
        "--shim-table", str(WORK / "host" / "shim-table.json"),
        "--va-file", str(starts_path),
        "--hand-written", str(MISSING_FNS),
        "--dispatch", "auto",
        "--follow",
        "--max-insns", "100000",
        "--split-va", "0x30000",
        "--trace-va",
        "--out", str(GU_DIR),
        "--module", "lifted",
        "--stats", str(GU_DIR / "stats.json"),
    ]
    print("[lift] Running:", " ".join(cmd), flush=True)
    t0 = time.time()
    rc = subprocess.run(cmd).returncode
    if rc != 0:
        raise SystemExit(f"lift_parallel.py failed with rc={rc}")
    print(f"[lift] Completed in {time.time() - t0:.1f}s", flush=True)


def run_post_lift(cont_path: Path, text_hi: int) -> None:
    # 1. patch_reentry.py (pass --cont directly so it never checks canonical SHA256)
    cmd_re = [
        sys.executable,
        str(LIFT_SCRIPTS / "patch_reentry.py"),
        "--dir", str(GU_DIR),
        "--cont", str(cont_path),
    ]
    print("[reentry] Running:", " ".join(cmd_re), flush=True)
    rc = subprocess.run(cmd_re).returncode
    if rc != 0:
        raise SystemExit(f"patch_reentry.py failed with rc={rc}")

    # 2. mkdispatch.py with TEXT_HI overridden for v1.9.7.20 and missing_fns_v19720.c
    sys.path.insert(0, str(LIFT_SCRIPTS))
    import mkdispatch
    mkdispatch.TEXT_HI = text_hi
    # Copy missing_fns_v19720.c into GU_DIR so mkdispatch scans it automatically, or patch its mf lookup!
    orig_argv = sys.argv[:]
    # Monkeypatch os.path.isfile / path lookup? Easier: write a tiny wrapper invoking mkdispatch with our mf list
    # Wait: mkdispatch reads mf = ../../host/src/missing_fns.c relative to itself; instead, let's copy missing_fns_v19720.c
    # into GU_DIR/lifted_missing.c? No, mkdispatch scans lifted_*.c!
    # Wait: mkdispatch scans `lifted_*.c` AND `missing_fns.c`! If we temporarily patch mkdispatch's os.path.join or
    # just generate dispatch_tbl.c directly with our clean helper calling mkdispatch.scan_lifted_sources!
    # Let's check: mkdispatch uses `os.path.join(..., "..", "host", "src", "missing_fns.c")`.
    # We'll invoke a clean patch on mkdispatch source in memory so it reads MISSING_FNS instead of upstream missing_fns.c!
    src = (LIFT_SCRIPTS / "mkdispatch.py").read_text(encoding="utf-8")
    src = src.replace("TEXT_HI = 0x00B17134", f"TEXT_HI = 0x{text_hi:08X}")
    src = src.replace(
        'os.path.join(os.path.dirname(os.path.abspath(__file__)),\n                      "..", "host", "src", "missing_fns.c")',
        repr(str(MISSING_FNS)),
    )
    # Also ensure it reads our call_cont.txt if present inside GU_DIR
    shutil_cont = GU_DIR / "call_cont.txt"
    shutil_cont.write_text(cont_path.read_text(encoding="utf-8"), encoding="utf-8")
    ns = {"__file__": str(LIFT_SCRIPTS / "mkdispatch.py"), "__name__": "__main__"}
    sys.argv = ["mkdispatch.py", "--dir", str(GU_DIR), "--exe", str(EXE_PATH)]
    try:
        exec(compile(src, str(LIFT_SCRIPTS / "mkdispatch.py"), "exec"), ns)
    finally:
        sys.argv = orig_argv
    print("[dispatch] Generated dispatch_tbl.c / dispatch_tbl.h", flush=True)

    # 3. mkstubs.py
    cmd_st = [
        sys.executable,
        str(LIFT_SCRIPTS / "mkstubs.py"),
        "--dir", str(GU_DIR),
    ]
    print("[stubs] Running:", " ".join(cmd_st), flush=True)
    rc = subprocess.run(cmd_st).returncode
    if rc != 0:
        print(f"[stubs] mkstubs.py returned {rc} (continuing to inspect)", flush=True)


def main():
    jobs = int(os.environ.get("ISAAC_LIFT_JOBS", min(12, os.cpu_count() or 4)))
    starts_path, cont_path, text_hi = build_starts_union()
    if "--skip-lift" not in sys.argv:
        run_parallel_lift(starts_path, jobs)
    run_post_lift(cont_path, text_hi)
    patch_sprite_paths(GU_DIR)
    stats_file = GU_DIR / "stats.json"
    if stats_file.exists():
        st = json.loads(stats_file.read_text(encoding="utf-8"))
        if isinstance(st, dict):
            print("[lift stats]", json.dumps({k: v for k, v in st.items() if not isinstance(v, (list, dict))}, indent=2))
        elif isinstance(st, list):
            print(f"[lift stats] {len(st)} TU entries")


if __name__ == "__main__":
    main()
