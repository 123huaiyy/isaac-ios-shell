#!/usr/bin/env python3
"""
fix_stdcall_purges.py -- Cross-verify & repair Win32 stdcall / MSVCP thiscall
arg_bytes in work/v19720/host/{shim-table.json, generated/shim_table.c} AND
in-place patch the exact affected call sites in work/v19720/lift/gu/lifted_*.c.
"""
import json
import re
import subprocess
from pathlib import Path

ROOT = Path(r"E:\IsaacIOS")
WORK = ROOT / "work" / "v19720"
GU_DIR = WORK / "lift" / "gu"
SHIM_JSON = WORK / "host" / "shim-table.json"
SHIM_C = WORK / "host" / "generated" / "shim_table.c"
NM = Path(r"E:\llvm-mingw\llvm-mingw-20261117-ucrt-x86_64\bin\llvm-nm.exe")
LIB_DIR = Path(r"E:\llvm-mingw\llvm-mingw-20261117-ucrt-x86_64\i686-w64-mingw32\lib")

EXTRA_FIXES = {
    ("msvcp140.dll", "?imbue@?$basic_streambuf@DU?$char_traits@D@std@@@std@@MAEXABVlocale@2@@Z"): 4,
    ("msvcp140.dll", "?setbuf@?$basic_streambuf@DU?$char_traits@D@std@@@std@@MAEPAV12@PAD_J@Z"): 12,
}


def load_mingw_x86_truth(dlls: list[str]) -> dict[tuple[str, str], int]:
    truth: dict[tuple[str, str], int] = {}
    for d in dlls:
        stem = d.lower().removesuffix(".dll")
        lib = LIB_DIR / f"lib{stem}.a"
        if not lib.exists():
            continue
        out = subprocess.run([str(NM), "--defined-only", str(lib)], capture_output=True, text=True).stdout
        for ln in out.splitlines():
            m = re.search(r" __imp__([A-Za-z0-9_]+)@(\d+)$", ln)
            if m:
                truth[(stem + ".dll", m.group(1))] = int(m.group(2))
    truth.update(EXTRA_FIXES)
    return truth


def main():
    st = json.loads(SHIM_JSON.read_text(encoding="utf-8"))
    rows = st["imports"] if isinstance(st, dict) else st
    truth = load_mingw_x86_truth(sorted({r["dll"] for r in rows}))

    # Always inspect all rows against truth so shim_table.c and lifted_*.c stay 100% synced!
    all_truth_cidents: dict[str, int] = {}
    for r in rows:
        key = (r["dll"].lower(), r["symbol"])
        if key not in truth:
            continue
        want = truth[key]
        all_truth_cidents[r["cident"]] = want
        old = int(r["argBytes"])
        if old != want or not r["isStdcall"]:
            print(f"[fix] {r['dll']}!{r['symbol']} ({r['cident']}): ({old}, std={r['isStdcall']}) -> ({want}, std=1)")
            r["argBytes"] = want
            r["isStdcall"] = True
            r["convention"] = "stdcall"
            r["argBytesSource"] = "i686-mingw-import-lib"

    # 1. Rewrite shim-table.json
    SHIM_JSON.write_text(json.dumps(st, indent=2), encoding="utf-8")

    # 2. Patch shim_table.c for any entry whose arg_bytes != want
    sc = SHIM_C.read_text(encoding="utf-8")
    sc_fixed = 0
    for cident, want in all_truth_cidents.items():
        pat = re.compile(
            r'(\{\s*"[^"]+",\s*"[^"]+",\s*0x[0-9a-fA-F]+u,\s*0x[0-9a-fA-F]+u,\s*)'
            r'(0x[0-9a-fA-F]+u|\d+),\s*(\d+)(,\s*ISAAC_V_[A-Z]+,\s*\d+,\s*' + re.escape(cident) + r'\s*\})'
        )
        m = pat.search(sc)
        if m and (m.group(2) != str(want) or m.group(3) != "1"):
            sc = pat.sub(rf'\g<1>{want}, 1\g<4>', sc, count=1)
            sc_fixed += 1
    if sc_fixed:
        SHIM_C.write_text(sc, encoding="utf-8")
    print(f"[OK] Synced shim_table.c ({sc_fixed} rows updated)")

    # 3. Patch direct imp_* call sites in lifted_*.c for ANY mismatching ESP purge!
    total_sites = 0
    touched_tus = []
    for tu in sorted(GU_DIR.glob("lifted_*.c")):
        txt = tu.read_text(encoding="utf-8")
        orig = txt
        for cident, want in all_truth_cidents.items():
            if cident not in txt:
                continue
            new_esp = "s->ESP += 4u;" if want == 0 else f"s->ESP += 4u + {want}u;"
            pat = re.compile(
                rf"({re.escape(cident)}\(s\);\r?\n\s*s->EIP = MEMR32\(s->ESP\);\r?\n\s*)(s->ESP \+= 4u(?: \+ \d+u)?;)"
            )
            def repl(m):
                if m.group(2) == new_esp:
                    return m.group(0)
                return m.group(1) + new_esp
            new_txt = pat.sub(repl, txt)
            if new_txt != txt:
                print(f"  [tu] {tu.name}: synced {cident} -> {new_esp}")
                total_sites += 1
                txt = new_txt
        if txt != orig:
            tu.write_text(txt, encoding="utf-8")
            touched_tus.append(tu.name)

    print(f"[DONE] Patched {total_sites} lifted symbol-TU pair(s) across {len(touched_tus)} TU(s): {touched_tus}")


if __name__ == "__main__":
    main()
