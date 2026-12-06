#!/usr/bin/env python3
"""Stage 1-2 pipeline for local Binding of Isaac Repentance+ v1.9.7.20.J514:
1. Build pe-index.sqlite (linear+skipdata+jtab-mask v2 + fld table)
2. Run import census (imports.json)
3. Extract boot tables (IAT, TLS, _initterm XI/XC, entry/main VAs)
4. Generate shim tables (shim-table.json, shim_table.c, shim_decls.h, shim_weak.c)
5. Build memory image snapshot (isaac.segs.bin)

Never mutates the user's game folder or upstream repo.
"""
from __future__ import annotations

import hashlib
import json
import os
import shutil
import sqlite3
import struct
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
UPSTREAM = ROOT / "upstream" / "the-browsing-of-isaac"
DEFAULT_EXE = Path(
    r"E:\移植3\The Binding of Isaac Rebirth\The-Binding-Of-Isaac-Rebirth\The Binding of Isaac Rebirth\isaac-ng.exe"
)
WORK = ROOT / "work" / "v19720"


def ensure_local_exe(src: Path) -> Path:
    WORK.mkdir(parents=True, exist_ok=True)
    dst = WORK / "isaac-ng.exe"
    if not dst.exists() or dst.stat().st_size != src.stat().st_size:
        shutil.copy2(src, dst)
    return dst


def build_pe_index(exe_path: Path, db_path: Path) -> dict:
    sys.path.insert(0, str(UPSTREAM / "scripts" / "decomp" / "tools"))
    import pe as decomp_pe
    import importlib
    from capstone import CS_ARCH_X86, CS_MODE_32, Cs, CS_AC_READ, CS_AC_WRITE
    from capstone.x86 import X86_OP_IMM, X86_OP_MEM, X86_OP_REG
    import capstone.x86 as _x86

    # Patch EXPECTED_SHA256 dynamically for v1.9.7.20.J514
    pe_obj = decomp_pe.PEImage(exe_path, verify_hash=False)
    print(f"[index] Target: {exe_path} (SHA256={pe_obj.sha256[:16]}..., size={len(pe_obj.buf)})", flush=True)

    if db_path.exists():
        with sqlite3.connect(db_path) as existing:
            meta = dict(existing.execute("SELECT key, value FROM meta"))
            if meta.get("sha256") == pe_obj.sha256 and "v2" in meta.get("decode_config", ""):
                print(f"[index] Reusing valid existing {db_path}", flush=True)
                return meta
        db_path.unlink()

    import importlib.util
    spec = importlib.util.spec_from_file_location(
        "upstream_build_pe_index", UPSTREAM / "scripts" / "decomp" / "tools" / "build-pe-index.py"
    )
    bpi = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(bpi)

    t0 = time.time()
    db_path.parent.mkdir(parents=True, exist_ok=True)
    db = sqlite3.connect(db_path)
    db.executescript(bpi.SCHEMA)
    db.execute("PRAGMA journal_mode=OFF")
    db.execute("PRAGMA synchronous=OFF")

    text = pe_obj.text
    image_base, image_end = pe_obj.image_base, pe_obj.image_end

    print("[1/5] jump tables ...", flush=True)
    tables, masks = bpi.find_jump_tables(pe_obj)
    jtab_rows = []
    for base, tgts in tables.items():
        for k, t in enumerate(tgts):
            jtab_rows.append((base + 4 * k, t, "jtab"))
    db.executemany("INSERT INTO xref VALUES (?,?,?)", jtab_rows)
    db.executemany("INSERT INTO seg VALUES (?,?,?)", [(s, e, "jtab") for s, e in masks])
    print(f"      {len(tables)} tables, {len(jtab_rows)} entries, {sum(e-s for s,e in masks)} bytes masked", flush=True)

    print("[2/5] linear decode of .text ...", flush=True)
    md = Cs(CS_ARCH_X86, CS_MODE_32)
    md.detail = True
    md.skipdata = True

    gaps = []
    cur = text.va
    text_raw_end_va = text.va + text.raw_size
    for s, e in masks:
        if s > cur:
            gaps.append((cur, s))
        cur = max(cur, e)
    if cur < text_raw_end_va:
        gaps.append((cur, text_raw_end_va))

    insn_rows = []
    xref_rows = []
    fld_rows = []
    stack_regs = {_x86.X86_REG_ESP, _x86.X86_REG_EBP, _x86.X86_REG_SP, _x86.X86_REG_BP}
    call_targets: set[int] = set()
    int3_starts: list[int] = []
    total, resync = 0, 0
    BATCH = 50_000

    def flush():
        nonlocal insn_rows, xref_rows, fld_rows
        db.executemany("INSERT OR REPLACE INTO insn VALUES (?,?,?,?)", insn_rows)
        db.executemany("INSERT INTO xref VALUES (?,?,?)", xref_rows)
        db.executemany("INSERT INTO fld VALUES (?,?,?,?,?)", fld_rows)
        insn_rows, xref_rows, fld_rows = [], [], []

    branch_mn_call = {"call", "lcall"}
    first_gap = True
    for gs, ge in gaps:
        goff = pe_obj.va_to_off(gs)
        buf = pe_obj.buf[goff : goff + (ge - gs)]
        prev_was_pad = first_gap
        first_gap = False
        for insn in md.disasm(buf, gs):
            mn = insn.mnemonic
            if mn == ".byte":
                resync += insn.size
                prev_was_pad = False
                continue
            total += 1
            if mn == "int3" or (mn == "nop" and prev_was_pad):
                prev_was_pad = True
            else:
                if prev_was_pad:
                    int3_starts.append(insn.address)
                prev_was_pad = False
            insn_rows.append((insn.address, insn.size, mn, insn.op_str))
            grp_call = mn in branch_mn_call
            grp_jmp = mn == "jmp" or mn == "ljmp"
            grp_jcc = mn.startswith("j") and not grp_jmp
            for op in insn.operands:
                if op.type == X86_OP_IMM:
                    imm = op.imm & 0xFFFFFFFF
                    if grp_call:
                        xref_rows.append((insn.address, imm, "call"))
                        call_targets.add(imm)
                    elif grp_jmp:
                        xref_rows.append((insn.address, imm, "jmp"))
                    elif grp_jcc:
                        xref_rows.append((insn.address, imm, "jcc"))
                    elif image_base <= imm < image_end:
                        xref_rows.append((insn.address, imm, "addr"))
                elif op.type == X86_OP_MEM:
                    m = op.mem
                    disp = m.disp & 0xFFFFFFFF
                    absolute = m.base == 0 and m.index == 0
                    if m.base != 0 and m.base not in stack_regs and m.segment == 0:
                        if mn == "lea":
                            fkind = "addr"
                        else:
                            fr = bool(op.access & CS_AC_READ)
                            fw = bool(op.access & CS_AC_WRITE)
                            fkind = "rw" if (fr and fw) else ("w" if fw else "r")
                        fld_rows.append((insn.address, m.disp, fkind, insn.reg_name(m.base), op.size))
                    in_img = image_base <= disp < image_end
                    if grp_call:
                        if absolute and in_img:
                            xref_rows.append((insn.address, disp, "call_mem"))
                        else:
                            xref_rows.append((insn.address, 0, "call_reg"))
                    elif grp_jmp:
                        if absolute and in_img:
                            xref_rows.append((insn.address, disp, "jmp_mem"))
                    elif in_img:
                        if mn == "lea":
                            xref_rows.append((insn.address, disp, "addr"))
                        else:
                            r = bool(op.access & CS_AC_READ)
                            w = bool(op.access & CS_AC_WRITE)
                            kind = "mem_rw" if (r and w) else ("mem_w" if w else "mem_r")
                            if not absolute:
                                kind += "_idx"
                            xref_rows.append((insn.address, disp, kind))
                elif op.type == X86_OP_REG:
                    if grp_call:
                        xref_rows.append((insn.address, 0, "call_reg"))
            if len(insn_rows) >= BATCH:
                flush()
                print(f"      ... {total} insns @ 0x{insn.address:08x}", flush=True)
    flush()
    print(f"      {total} instructions, {resync} resync bytes", flush=True)

    print("[3/5] resolving call_mem slots + imports ...", flush=True)
    imports = pe_obj.imports()
    db.executemany("INSERT OR REPLACE INTO imp VALUES (?,?)", list(imports.items()))
    slot_rows = []
    for (src, dst) in db.execute("SELECT src, dst FROM xref WHERE kind='call_mem'").fetchall():
        if dst in imports:
            continue
        try:
            tgt = pe_obj.u32(dst)
        except (KeyError, decomp_pe.ZeroAtLoad):
            continue
        if text.contains(tgt):
            slot_rows.append((src, tgt, "call_slot"))
            call_targets.add(tgt)
    db.executemany("INSERT INTO xref VALUES (?,?,?)", slot_rows)
    print(f"      {len(imports)} imports, {len(slot_rows)} call_slot resolutions", flush=True)

    print("[4/5] function segmentation ...", flush=True)
    starts = sorted({s for s in call_targets if text.contains(s)} | set(int3_starts))
    func_rows = []
    text_end_va = text.va + max(text.vsize, text.raw_size)
    for i, s in enumerate(starts):
        e = starts[i + 1] if i + 1 < len(starts) else text_end_va
        func_rows.append((s, e))
    db.executemany("INSERT INTO func (start, end, ninsn) VALUES (?,?,0)", func_rows)
    db.execute("UPDATE func SET ninsn = (SELECT COUNT(*) FROM insn WHERE va >= func.start AND va < func.end)")
    print(f"      {len(func_rows)} function starts", flush=True)

    print("[5/5] strings + indexes ...", flush=True)
    db.executemany("INSERT OR REPLACE INTO str VALUES (?,?)", bpi.scan_strings(pe_obj))
    db.execute("CREATE INDEX ix_xref_dst ON xref(dst, kind)")
    db.execute("CREATE INDEX ix_xref_src ON xref(src)")
    db.execute("CREATE INDEX ix_func_end ON func(end)")
    db.execute("CREATE INDEX ix_fld_disp ON fld(disp)")
    db.execute("CREATE INDEX ix_fld_va ON fld(va)")

    meta = {
        "sha256": pe_obj.sha256,
        "decode_config": "linear+skipdata+jtab-mask v2 (+fld object-field census)",
        "capstone": __import__("capstone").__version__,
        "insn_total": str(total),
        "resync_bytes": str(resync),
        "jtab_tables": str(len(tables)),
        "jtab_masked_bytes": str(sum(e - s for s, e in masks)),
        "built_unix": str(int(time.time())),
        "elapsed_s": f"{time.time() - t0:.1f}",
        "sections": ";".join(
            f"{s.name}:va=0x{s.va:x},vsize=0x{s.vsize:x},raw=0x{s.raw_ptr:x},rawsz=0x{s.raw_size:x}"
            for s in pe_obj.sections
        ),
    }
    db.executemany("INSERT INTO meta VALUES (?,?)", list(meta.items()))
    db.commit()
    db.close()
    print(f"[index] done in {time.time() - t0:.1f}s -> {db_path}", flush=True)
    return meta


def run_census_and_host_tables(exe_path: Path):
    census_dir = WORK / "census"
    host_dir = WORK / "host"
    gen_dir = host_dir / "generated"
    census_dir.mkdir(parents=True, exist_ok=True)
    host_dir.mkdir(parents=True, exist_ok=True)
    gen_dir.mkdir(parents=True, exist_ok=True)

    # 1. Import & function census
    sys.path.insert(0, str(UPSTREAM / "scripts" / "recomp" / "census"))
    import pe_model
    import imports as census_imports
    if not (census_dir / "imports.json").exists():
        census_imports.OUT = census_dir
        census_imports.default_target = lambda: exe_path
        old_argv = sys.argv[:]
        sys.argv = ["imports.py", str(exe_path)]
        try:
            census_imports.main()
        finally:
            sys.argv = old_argv

    if not (census_dir / "functions.json").exists():
        import functions as census_functions
        census_functions.OUT = census_dir
        census_functions.default_target = lambda: exe_path
        old_argv = sys.argv[:]
        sys.argv = ["functions.py", str(exe_path)]
        try:
            census_functions.main()
        finally:
            sys.argv = old_argv

    # 2. Boot tables + memimage + gen_shims
    sys.modules.pop("pe", None)
    sys.path.insert(0, str(UPSTREAM / "scripts" / "recomp" / "host"))
    import pe as host_pe
    host_pe.TARGET = exe_path
    host_pe.OUT_DIR = host_dir
    host_pe.CENSUS_DIR = census_dir

    import boot_tables
    boot_tables.OUT_DIR = host_dir
    boot_tables.PE = lambda path=exe_path: host_pe.PE(exe_path)
    boot_tables.main()

    import memimage
    pe_h = host_pe.PE(exe_path)
    full, placed_full = memimage.build_image(pe_h, drop=set(), strip_text=False, strip_rdata_loader=False)
    segs = memimage.segment(full, threshold=memimage.PACK_ZERO_RUN_THRESHOLD)
    packed = memimage.pack_segments(segs, pe_h.image_base)
    (host_dir / "isaac.segs.bin").write_bytes(packed)
    print(f"[memimage] wrote full unstripped isaac.segs.bin ({len(packed):,} bytes, {len(segs)} segs)", flush=True)

    import gen_shims
    gen_shims.OUT_DIR = host_dir
    gen_shims.CENSUS_DIR = census_dir
    gen_shims.GEN_DIR = gen_dir
    gen_shims.PE = lambda path=exe_path: host_pe.PE(exe_path)
    gen_shims.main()

    print("[done] All Stage 1-2 analysis tables generated under", WORK, flush=True)


if __name__ == "__main__":
    src = Path(sys.argv[1]) if len(sys.argv) > 1 else DEFAULT_EXE
    exe = ensure_local_exe(src)
    build_pe_index(exe, WORK / "pe-index.sqlite")
    run_census_and_host_tables(exe)
