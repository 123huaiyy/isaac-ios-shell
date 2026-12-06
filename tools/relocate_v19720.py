#!/usr/bin/env python3
"""Relocate all host globals, boot constants, Lua registration methods, RTTI vtables,
SEH catch continuations, and REPENTOGON hook addresses for v1.9.7.20.J514.

Outputs:
  work/v19720/relocated_symbols.json
  work/v19720/rgon/bindings-20.json
  work/v19720/rgon/vtables-20.json
  work/v19720/host/generated/isaac_v19720_addrs.h
"""
from __future__ import annotations

import json
import re
import sqlite3
import struct
import sys
from pathlib import Path

from capstone import CS_ARCH_X86, CS_MODE_32, Cs

ROOT = Path(__file__).resolve().parents[1]
UPSTREAM = ROOT / "upstream" / "the-browsing-of-isaac"
WORK = ROOT / "work" / "v19720"
EXE_PATH = WORK / "isaac-ng.exe"
DB_PATH = WORK / "pe-index.sqlite"


class Binary:
    def __init__(self, exe_path: Path, db_path: Path):
        self.data = exe_path.read_bytes()
        self.db = sqlite3.connect(db_path)
        pe_off = struct.unpack_from("<I", self.data, 0x3C)[0]
        nsec = struct.unpack_from("<H", self.data, pe_off + 6)[0]
        opt_sz = struct.unpack_from("<H", self.data, pe_off + 20)[0]
        opt = pe_off + 24
        self.image_base = struct.unpack_from("<I", self.data, opt + 28)[0]
        self.size_of_image = struct.unpack_from("<I", self.data, opt + 56)[0]
        self.sections = []
        for i in range(nsec):
            o = opt + opt_sz + i * 40
            name = self.data[o : o + 8].rstrip(b"\0").decode("ascii", "replace")
            vsize, rva, rsize, rptr = struct.unpack_from("<IIII", self.data, o + 8)
            self.sections.append((name, self.image_base + rva, vsize, rptr, rsize))
        self.sec_by_name = {s[0]: s for s in self.sections}
        self.text = self.sec_by_name[".text"]
        self.rdata = self.sec_by_name[".rdata"]
        self.dat = self.sec_by_name[".data"]
        self.md = Cs(CS_ARCH_X86, CS_MODE_32)

    def va_to_off(self, va: int) -> int | None:
        for _, sva, vs, rp, rs in self.sections:
            if sva <= va < sva + rs:
                return rp + (va - sva)
        return None

    def read_va(self, va: int, n: int) -> bytes:
        off = self.va_to_off(va)
        if off is None:
            return b""
        return self.data[off : off + n]

    def u32(self, va: int) -> int | None:
        b = self.read_va(va, 4)
        return struct.unpack("<I", b)[0] if len(b) == 4 else None

    def cstr(self, va: int, limit: int = 128) -> str | None:
        off = self.va_to_off(va)
        if off is None:
            return None
        end = self.data.find(b"\0", off, off + limit)
        if end < 0:
            return None
        try:
            return self.data[off:end].decode("ascii")
        except UnicodeDecodeError:
            return None

    def in_text(self, va: int) -> bool:
        return self.text[1] <= va < self.text[1] + self.text[2]

    def find_str_vas(self, exact: str) -> list[int]:
        return [r[0] for r in self.db.execute("SELECT va FROM str WHERE s = ?", (exact,))]

    def find_str_like(self, pattern: str) -> list[tuple[int, str]]:
        return list(self.db.execute("SELECT va, s FROM str WHERE s LIKE ?", (pattern,)))

    def xrefs_to(self, dst: int) -> list[tuple[int, str]]:
        return list(self.db.execute("SELECT src, kind FROM xref WHERE dst = ? ORDER BY src", (dst,)))

    def func_of(self, va: int) -> tuple[int, int] | None:
        row = self.db.execute(
            "SELECT start, end FROM func WHERE start <= ? AND end > ? ORDER BY start DESC LIMIT 1",
            (va, va),
        ).fetchone()
        return (row[0], row[1]) if row else None

    def insns_in(self, lo: int, hi: int) -> list[tuple[int, int, str, str]]:
        return list(
            self.db.execute("SELECT va, size, mn, ops FROM insn WHERE va >= ? AND va < ? ORDER BY va", (lo, hi))
        )

    def find_bytes_in_sec(self, sec_name: str, needle: bytes) -> list[int]:
        _, sva, _, rp, rs = self.sec_by_name[sec_name]
        blob = self.data[rp : rp + rs]
        out = []
        pos = 0
        while True:
            idx = blob.find(needle, pos)
            if idx < 0:
                break
            out.append(sva + idx)
            pos = idx + 1
        return out


def find_rtti_vtables(b: Binary, classes: list[str], max_slots: int = 96) -> dict:
    _, rdata_va, _, rdata_rp, rdata_rs = b.rdata
    _, dat_va, _, dat_rp, dat_rs = b.dat
    rdata = b.data[rdata_rp : rdata_rp + rdata_rs]
    dat = b.data[dat_rp : dat_rp + dat_rs]
    out = {}
    for cls in classes:
        found = []
        c = cls.encode("ascii")
        # Support nested namespaces too via exact suffix match
        patterns = [
            b".?AV" + c + b"@IsaacRepentancePlus@@\0",
            b".?AU" + c + b"@IsaacRepentancePlus@@\0",
            b".?AV" + c + b"@@\0",
            b".?AU" + c + b"@@\0",
        ]
        for mangled in patterns:
            at = dat.find(mangled)
            while at >= 0:
                td = dat_va + at - 8
                needle = struct.pack("<I", td)
                pos = rdata.find(needle)
                while pos >= 0:
                    col = rdata_va + pos - 12
                    if pos >= 12 and struct.unpack_from("<I", rdata, pos - 12)[0] == 0:
                        offset = struct.unpack_from("<I", rdata, pos - 8)[0]
                        ref = rdata.find(struct.pack("<I", col))
                        while ref >= 0:
                            vt = rdata_va + ref + 4
                            slots = []
                            for i in range(max_slots):
                                o = ref + 4 + 4 * i
                                if o + 4 > len(rdata):
                                    break
                                fn = struct.unpack_from("<I", rdata, o)[0]
                                if not b.in_text(fn):
                                    break
                                slots.append(fn)
                            if slots:
                                found.append({"vtable": vt, "offset": offset, "slots": slots})
                            ref = rdata.find(struct.pack("<I", col), ref + 4)
                    pos = rdata.find(needle, pos + 4)
                at = dat.find(mangled, at + 1)
        found.sort(key=lambda v: (v["offset"], v["vtable"]))
        out[cls] = found
    return out


def parse_lua_registration(b: Binary) -> tuple[int, dict]:
    """Locate the giant Lua registration function and extract every class/function/property/data binding."""
    # Find strings uniquely pushed in luabridge registration
    anchor_counts: dict[int, int] = {}
    for s in ("AddCollectible", "AddTrinket", "GetMultiShotParams", "FireBrimstone", "EntityPlayer", "SpawnGridEntity"):
        for sva in b.find_str_vas(s):
            for src, _ in b.xrefs_to(sva):
                fn = b.func_of(src)
                if fn:
                    anchor_counts[fn[0]] = anchor_counts.get(fn[0], 0) + 1
    if not anchor_counts:
        raise RuntimeError("Could not locate Lua registration function")
    reg_start = max(anchor_counts, key=anchor_counts.get)
    # Lua registration can span multiple int3/func chunks if big; find actual extent via ret / next big func
    # Let's check func_of(reg_start) and also check all anchor srcs min/max
    anchor_vas = []
    for s in ("AddCollectible", "AddTrinket", "GetMultiShotParams", "FireBrimstone", "EntityPlayer", "SpawnGridEntity", "StartRoomTransition", "RenderHead", "EvaluateItems"):
        for sva in b.find_str_vas(s):
            for src, _ in b.xrefs_to(sva):
                if abs(src - reg_start) < 0x30000:
                    anchor_vas.append(src)
    fn_lo = min(b.func_of(v)[0] for v in anchor_vas if b.func_of(v))
    fn_hi = max(b.func_of(v)[1] for v in anchor_vas if b.func_of(v))
    # Expand fn_hi slightly until next int3 padding after ret
    ins = b.insns_in(fn_lo, fn_hi)
    NAME = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*$")
    rdata_lo = b.rdata[1]
    data_hi = b.dat[1] + b.dat[2]

    def parse_imm(op: str):
        m = re.match(r"^(-?)(0x[0-9a-fA-F]+|\d+)$", op.strip())
        if not m:
            return None
        v = int(m.group(2), 0)
        return -v if m.group(1) else v

    def str_at_imm(v: int | None):
        if v is None or not (rdata_lo <= v < data_hi):
            return None
        s = b.cstr(v, 64)
        return s if (s and NAME.match(s)) else None

    classes: dict[str, dict] = {}
    cur = None
    for i, (va, _sz, mn, ops) in enumerate(ins):
        if mn != "push":
            continue
        v = parse_imm(ops)
        s = str_at_imm(v)
        if s is None:
            continue
        args = []
        j = i - 1
        while j >= 0 and ins[j][2] == "push" and len(args) < 3:
            av = parse_imm(ins[j][3])
            if av is None:
                break
            kind = "text" if b.in_text(av) else ("str" if str_at_imm(av) else "imm")
            args.append((av, kind))
            j -= 1
        k, call = i + 1, None
        while k < len(ins) and k < i + 6:
            if ins[k][2] == "call":
                call = ins[k][3].split()[0]
                break
            k += 1
        nxt = ins[i + 1] if i + 1 < len(ins) else None
        if nxt is not None and nxt[2] == "lea" and nxt[3].startswith("ecx, [ebp"):
            cur = s
            classes.setdefault(cur, {"at": f"0x{va:08x}", "functions": {}, "properties": {}, "data": {}, "other": {}})
            continue
        if cur is None:
            continue
        c = classes[cur]
        texts = [a for a, k2 in args if k2 == "text"]
        imms = [a for a, k2 in args if k2 == "imm"]
        rec = {"at": f"0x{va:08x}", "via": call}
        if len(texts) == 1 and not imms:
            rec["fn"] = f"0x{texts[0]:08x}"
            c["functions"].setdefault(s, rec)
        elif len(texts) >= 2:
            rec["get"] = f"0x{texts[0]:08x}"
            rec["set"] = f"0x{texts[1]:08x}"
            c["properties"].setdefault(s, rec)
        elif len(texts) == 1 and imms:
            rec["fn"] = f"0x{texts[0]:08x}"
            rec["imm"] = imms
            c["other"].setdefault(s, rec)
        elif imms:
            rec["offset"] = f"0x{imms[0] & 0xFFFFFFFF:x}"
            rec["extra"] = imms[1:]
            c["data"].setdefault(s, rec)
        else:
            c["other"].setdefault(s, rec)
    return fn_lo, classes


def relocate_core_host(b: Binary, boot_tables: dict, imports_json: dict, bindings: dict, vtables: dict) -> dict:
    syms: dict[str, int] = {}

    # 1. Boot tables (exact from PE headers)
    syms["ISAAC_IMAGE_BASE"] = b.image_base
    syms["ISAAC_IMAGE_SIZE"] = b.size_of_image
    syms["ISAAC_TEXT_VA"] = b.text[1]
    syms["ISAAC_TEXT_END_VA"] = b.text[1] + b.text[2]
    syms["ISAAC_RDATA_VA"] = b.rdata[1]
    syms["ISAAC_DATA_VA"] = b.dat[1]
    syms["ISAAC_IAT_VA"] = b.image_base + boot_tables["iat"]["iatDirRva"]
    syms["ISAAC_IAT_SLOTS"] = boot_tables["iat"]["slotsWalked"]
    syms["ISAAC_ENTRY_VA"] = boot_tables["entryVa"]
    syms["ISAAC_SCRT_MAIN_VA"] = boot_tables["startup"]["scrtCommonMainSehVa"]
    syms["ISAAC_MAIN_VA"] = boot_tables["startup"]["mainVa"]
    syms["ISAAC_TLS_CB_VA"] = boot_tables["tls"]["callbacksAddrVa"]
    syms["ISAAC_TLS_INDEX_VA"] = boot_tables["tls"]["indexAddrVa"]
    syms["ISAAC_TLS_TEMPLATE_VA"] = boot_tables["tls"]["rawDataStartVa"]
    for t in boot_tables["startup"]["initTermTables"]:
        if "XI" in t.get("crtSection", ""):
            syms["ISAAC_XI_START_VA"] = t["startVa"]
            syms["ISAAC_XI_END_VA"] = t["endVa"]
        elif "XC" in t.get("crtSection", ""):
            syms["ISAAC_XC_START_VA"] = t["startVa"]
            syms["ISAAC_XC_END_VA"] = t["endVa"]

    # 2. MSVCP140 IAT thunk range (from imports.json)
    msvcp_thunks = []
    for r in imports_json["symbols"]:
        if r["dll"].lower() == "msvcp140.dll":
            for tv in r.get("thunkVas", []):
                msvcp_thunks.append(int(tv, 16) if isinstance(tv, str) else tv)
    if msvcp_thunks:
        syms["ISAAC_MSVCP_THUNK_LO"] = min(msvcp_thunks)
        syms["ISAAC_MSVCP_THUNK_HI"] = max(msvcp_thunks) + 6

    # 3. g_Game and g_Manager globals
    # Lua Isaac.GetPlayer / Game() returns g_Game; Manager::Render reads g_Manager right before calling Game::Render
    game_render_va = int(bindings["Game"]["functions"]["Render"]["fn"], 16)
    syms["FN_GAME_RENDER"] = game_render_va
    # Find callers of Game::Render -> Manager::Render loads ecx, [g_Manager]
    for src, kind in b.xrefs_to(game_render_va):
        if kind == "call":
            fn = b.func_of(src)
            if fn:
                syms["FN_MANAGER_RENDER"] = fn[0]
                for iva, _sz, mn, ops in b.insns_in(fn[0], src + 6):
                    m = re.search(r"\[0x([0-9a-fA-F]+)\]", ops)
                    if m and mn == "mov" and ops.startswith("ecx,"):
                        cand = int(m.group(1), 16)
                        if b.dat[1] <= cand < b.dat[1] + b.dat[2]:
                            syms.setdefault("VA_G_MANAGER", cand)
    # Find g_Game via Lua "Game" constructor/getter or Game::Update callers
    # In Isaac's Lua registration, global Game() pushes &g_Game or returns g_Game
    for s in ("Error in \"%s\" call:", "Running Lua Script:"):
        for sva in b.find_str_vas(s):
            pass
    # Look at Game() Lua getter: search for "Game" string xref inside Lua register or Game::Update callers
    game_update_va = int(bindings["Game"]["functions"]["Update"]["fn"], 16)
    syms["FN_GAME_UPDATE"] = game_update_va
    # Find most-referenced .data global right before calls to Game::Update / Game::Render (ecx = [g_Game])
    g_game_votes: dict[int, int] = {}
    for target_va in (game_update_va, game_render_va, int(bindings["Game"]["functions"]["End"]["fn"], 16)):
        for src, kind in b.xrefs_to(target_va):
            if kind != "call":
                continue
            for iva, _sz, mn, ops in b.insns_in(src - 24, src):
                if mn == "mov" and ops.startswith("ecx, dword ptr [0x"):
                    m = re.search(r"0x([0-9a-fA-F]+)", ops)
                    if m:
                        cand = int(m.group(1), 16)
                        if b.dat[1] <= cand < b.dat[1] + b.dat[2]:
                            g_game_votes[cand] = g_game_votes.get(cand, 0) + 1
    if g_game_votes:
        syms["VA_G_GAME"] = max(g_game_votes, key=g_game_votes.get)

    # 4. SteamInternal_ContextInit slots (all callers of SteamInternal_ContextInit push slot VA!)
    steam_iat = None
    for r in imports_json["symbols"]:
        if r["symbol"] == "SteamInternal_ContextInit":
            steam_iat = int(r["iatVa"], 16)
            break
    if steam_iat:
        steam_slots: dict[int, int] = {}
        for src, kind in b.xrefs_to(steam_iat):
            for iva, _sz, mn, ops in b.insns_in(src - 16, src):
                if mn == "push" and ops.startswith("0x"):
                    cand = int(ops, 16)
                    if b.dat[1] <= cand < b.dat[1] + b.dat[2]:
                        steam_slots[cand] = steam_slots.get(cand, 0) + 1
        syms["VA_STEAM_CTX_SLOTS"] = sorted(steam_slots.keys())

    # 5. DirectInput8Create out-pointer cell (caller loads "DirectInput8Create" or "DINPUT8.dll")
    for sva in b.find_str_vas("DirectInput8Create"):
        for src, _ in b.xrefs_to(sva):
            fn = b.func_of(src)
            if fn:
                syms["FN_DINPUT8_INIT"] = fn[0]
                # Look for push <global_data_va> right before call eax/esi/edi (DirectInput8Create takes 5 args, 4th is ppvOut)
                for iva, _sz, mn, ops in b.insns_in(src, min(fn[1], src + 0x180)):
                    if mn == "push" and ops.startswith("0x"):
                        cand = int(ops, 16)
                        if b.dat[1] <= cand < b.dat[1] + b.dat[2]:
                            syms.setdefault("VA_DINPUT8_OUTPTR", cand)

    # 6. InputManager / Keyboard / Pad vtables (via RTTI)
    inp_vt = find_rtti_vtables(b, ["Keyboard@Input@KAGE", "Controller@Input@KAGE", "InputKeyboard", "InputController", "Gamepad", "Keyboard", "Joystick"])
    for k, v in inp_vt.items():
        if v:
            syms[f"VT_{k.replace('@','_').upper()}"] = v[0]["vtable"]
    # Also scan .data for ALL RTTI names containing Input or Keyboard or Gamepad or Mutex
    _, dat_va, _, dat_rp, dat_rs = b.dat
    dat_blob = b.data[dat_rp : dat_rp + dat_rs]
    rtti_matches = {}
    for m in re.finditer(rb"\.\?A[VU]([^\x00]{2,80})@@\x00", dat_blob):
        nm = m.group(1).decode("ascii", "ignore")
        if any(tok in nm for tok in ("Input", "Keyboard", "Pad", "Mutex", "SampleSource", "Image", "ModManager", "LuaEngine")):
            rtti_matches[nm] = dat_va + m.start() - 8
    syms["RTTI_INTERESTING"] = rtti_matches

    # 7. missing_fns.c counterparts:
    #    - platform_name: `mov eax, <"Windows">; ret` (B8 imm32 C3)
    win_str_vas = set(b.find_str_vas("Windows"))
    for wva in win_str_vas:
        pat = b"\xb8" + struct.pack("<I", wva) + b"\xc3"
        hits = b.find_bytes_in_sec(".text", pat)
        if hits:
            syms["FN_PLATFORM_NAME"] = hits[0]
            syms["VA_STR_WINDOWS"] = wva
            break
    #    - oc_restore_fpu: `emms; ret` (0F 77 C3)
    emms_hits = b.find_bytes_in_sec(".text", b"\x0f\x77\xc3")
    if emms_hits:
        syms["FN_OC_RESTORE_FPU"] = emms_hits[0]
    #    - CRT __isa_available gate & __ltod3 / __ftoui3 / __dtoui3 / __dtoul3 / __ultod3
    #      Look for `vcvtqq2pd` (C5 F9 E6 / 62 F1 ... -> actually in 32-bit MSVC it's C5 F9 7E / 66 0F 3A 22 ... let's search for 0F 3A 22 or C4 E3 79 22)
    #      Better: search for `cmp dword ptr [__isa_available], 6` (`83 3D <va> 06` or `81 3D <va> 06 00 00 00`) near end of .text (CRT area > 0x00b00000)!
    _, tva, _, trp, trs = b.text
    tblob = b.data[trp : trp + trs]
    crt_off = max(0, 0x00b00000 - tva)
    isa_votes: dict[int, int] = {}
    for m in re.finditer(rb"\x83\x3d(....)\x06", tblob[crt_off:]):
        va = struct.unpack("<I", m.group(1))[0]
        if b.dat[1] <= va < b.dat[1] + b.dat[2]:
            isa_votes[va] = isa_votes.get(va, 0) + 1
    if isa_votes:
        isa_va = max(isa_votes, key=isa_votes.get)
        syms["VA_ISA_AVAILABLE"] = isa_va
        # List all CRT functions starting with `cmp dword ptr [isa_va], 6` (83 3d <isa_va> 06)
        cmp_pat = b"\x83\x3d" + struct.pack("<I", isa_va) + b"\x06"
        crt_fns = [tva + crt_off + m.start() for m in re.finditer(re.escape(cmp_pat), tblob[crt_off:])]
        syms["CRT_ISA_GATED_FNS"] = [f"0x{x:08x}" for x in crt_fns]

    # 8. Thread wrapper & GLFW window proc & Resource/KAGE loader VAs
    #    - Find "GLFW30" string xref
    for sva in b.find_str_vas("GLFW30"):
        for src, _ in b.xrefs_to(sva):
            fn = b.func_of(src)
            if fn:
                syms.setdefault("FN_GLFW_REGCLASS", fn[0])
    #    - Find CreateThread / _beginthreadex callers
    for r in imports_json["symbols"]:
        if r["symbol"] in ("CreateThread", "_beginthreadex"):
            iat = int(r["iatVa"], 16)
            callers = sorted({b.func_of(s)[0] for s, _ in b.xrefs_to(iat) if b.func_of(s)})
            syms[f"CALLERS_{r['symbol']}"] = [f"0x{x:08x}" for x in callers]

    # 9. Find KAGE resources/ mount function (was 0x009ab970 in v1.9.7.17) and SampleSourceWav loader
    for s in ("resources/", "Failed to open %s \"%s\""):
        for sva in b.find_str_vas(s):
            callers = sorted({b.func_of(src)[0] for src, _ in b.xrefs_to(sva) if b.func_of(src)})
            syms[f"STR_CALLERS_{re.sub(r'[^A-Za-z0-9]+', '_', s).strip('_')}"] = [f"0x{x:08x}" for x in callers[:10]]

    # 10. Find LuaEngine SEH error strings ("Error in \"...\" call:")
    seh_strings = b.find_str_like('Error in "%" call:%')
    syms["SEH_LUA_ERROR_COUNT"] = len(seh_strings)

    return syms


def main():
    b = Binary(EXE_PATH, DB_PATH)
    boot_tables = json.loads((WORK / "host" / "boot-tables.json").read_text(encoding="utf-8"))
    imports_json = json.loads((WORK / "census" / "imports.json").read_text(encoding="utf-8"))

    print("[1/3] Parsing v1.9.7.20 Lua registration table ...", flush=True)
    reg_va, bindings = parse_lua_registration(b)
    (WORK / "rgon").mkdir(parents=True, exist_ok=True)
    (WORK / "rgon" / "bindings-20.json").write_text(json.dumps(bindings, indent=1), encoding="utf-8")
    n_fn = sum(len(c["functions"]) for c in bindings.values())
    n_pr = sum(len(c["properties"]) for c in bindings.values())
    n_da = sum(len(c["data"]) for c in bindings.values())
    print(f"      Lua register @ 0x{reg_va:08x}: {len(bindings)} classes, {n_fn} functions, {n_pr} properties, {n_da} data members", flush=True)

    print("[2/3] Extracting MSVC RTTI vtables ...", flush=True)
    entity_classes = [
        "Entity", "Entity_Player", "Entity_NPC", "Entity_Pickup", "Entity_Tear",
        "Entity_Familiar", "Entity_Effect", "Entity_Bomb", "Entity_Laser",
        "Entity_Knife", "Entity_Projectile", "Entity_Slot",
        "GridEntity", "GridEntity_Door", "GridEntity_Rock", "GridEntity_Spikes",
        "Room", "Level", "Game", "HUD", "Manager", "ModManager", "LuaEngine",
    ]
    vtables = find_rtti_vtables(b, entity_classes)
    (WORK / "rgon" / "vtables-20.json").write_text(json.dumps(vtables, indent=1), encoding="utf-8")
    found_vt = sum(1 for v in vtables.values() if v)
    print(f"      Found RTTI vtables for {found_vt}/{len(entity_classes)} classes", flush=True)

    print("[3/3] Relocating core host symbols ...", flush=True)
    syms = relocate_core_host(b, boot_tables, imports_json, bindings, vtables)
    syms["FN_LUA_REGISTER"] = reg_va
    (WORK / "relocated_symbols.json").write_text(json.dumps(syms, indent=2), encoding="utf-8")

    for k, v in syms.items():
        if isinstance(v, int):
            print(f"  {k:<28} = 0x{v:08x}")
        elif isinstance(v, list) and len(v) <= 8:
            print(f"  {k:<28} = {[hex(x) if isinstance(x,int) else x for x in v]}")
        elif isinstance(v, dict):
            print(f"  {k:<28} = ({len(v)} entries)")

    # Cross-check against upstream hook_table.py to report exact relocation rate!
    sys.path.insert(0, str(UPSTREAM / "scripts" / "recomp" / "rgon" / "tools"))
    import hook_table
    reg_matched = 0
    vt_matched = 0
    total_hooks = 0
    # Class name mapping between hook_table ("Entity_Player") and Lua binding ("EntityPlayer")
    cls_to_lua = {
        "Entity_Player": "EntityPlayer", "Entity_NPC": "EntityNPC", "Entity_Pickup": "EntityPickup",
        "Entity_Tear": "EntityTear", "Entity_Familiar": "EntityFamiliar", "Entity_Effect": "EntityEffect",
        "Entity_Bomb": "EntityBomb", "Entity_Laser": "EntityLaser", "Entity_Knife": "EntityKnife",
        "Entity_Projectile": "EntityProjectile", "Entity_Slot": "EntitySlot",
    }
    relocated_hooks = []
    unresolved_hooks = []
    for slot, name, old_va, src_kind, pops, note in hook_table.HOOKS:
        total_hooks += 1
        cls, meth = name.split("::", 1)
        new_va = None
        if src_kind == "reg":
            lua_cls = cls_to_lua.get(cls, cls)
            if lua_cls in bindings and meth in bindings[lua_cls]["functions"]:
                new_va = int(bindings[lua_cls]["functions"][meth]["fn"], 16)
                reg_matched += 1
        elif src_kind == "vt":
            vslot = hook_table.VSLOT.get(meth)
            if vslot is not None and vtables.get(cls) and vslot < len(vtables[cls][0]["slots"]):
                new_va = vtables[cls][0]["slots"][vslot]
                vt_matched += 1
        if new_va is not None:
            relocated_hooks.append({"slot": slot, "name": name, "va": f"0x{new_va:08x}", "old_va": f"0x{old_va:08x}" if old_va else None, "src": src_kind, "pops": pops})
        else:
            unresolved_hooks.append({"slot": slot, "name": name, "old_va": f"0x{old_va:08x}" if old_va else None, "src": src_kind, "pops": pops})
    (WORK / "rgon" / "hooks-20-pass1.json").write_text(
        json.dumps({"resolved": relocated_hooks, "unresolved": unresolved_hooks}, indent=1),
        encoding="utf-8",
    )
    print(f"\n[rgon pass 1] Auto-relocated {len(relocated_hooks)}/{total_hooks} REPENTOGON hooks "
          f"(reg={reg_matched}, vt={vt_matched}, remaining sig/asm={len(unresolved_hooks)})")


if __name__ == "__main__":
    main()
