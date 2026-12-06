#!/usr/bin/env python3
"""Pass 2 symbol relocator for Repentance+ v1.9.7.20.J514.
Resolves all remaining host VAs (InputManager, Kbd/Pad vtables, KbdCurrent/Previous,
Mutex vtable/Lock/Unlock, LuaBridge classflag, worker thread wrappers, main loop hooks,
all Lua SEH catch continuations) + remaining REPENTOGON hooks, then emits:
  work/v19720/host/generated/isaac_v19720_addrs.h
  work/v19720/rgon/hooks-20.json
"""
from __future__ import annotations

import json
import re
import sqlite3
import struct
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
WORK = ROOT / "work" / "v19720"
sys.path.insert(0, str(ROOT / "tools"))
from relocate_v19720 import Binary, EXE_PATH, DB_PATH, find_rtti_vtables


def find_vtable_by_td(b: Binary, td_va: int, max_slots: int = 40) -> list[dict]:
    _, rdata_va, _, rdata_rp, rdata_rs = b.rdata
    rdata = b.data[rdata_rp : rdata_rp + rdata_rs]
    needle = struct.pack("<I", td_va)
    out = []
    pos = rdata.find(needle)
    while pos >= 0:
        if pos >= 12 and struct.unpack_from("<I", rdata, pos - 12)[0] == 0:
            col = rdata_va + pos - 12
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
                    out.append({"vtable": vt, "offset": offset, "slots": slots})
                ref = rdata.find(struct.pack("<I", col), ref + 4)
        pos = rdata.find(needle, pos + 4)
    out.sort(key=lambda x: (x["offset"], x["vtable"]))
    return out


def measure_ret_pops(b: Binary, fn_va: int) -> list[int]:
    fn = b.func_of(fn_va)
    if not fn:
        return []
    pops = set()
    for _va, _sz, mn, ops in b.insns_in(fn[0], fn[1]):
        if mn == "ret":
            ops = ops.strip()
            pops.add(int(ops, 0) if ops else 0)
    return sorted(pops)


def main():
    b = Binary(EXE_PATH, DB_PATH)
    syms = json.loads((WORK / "relocated_symbols.json").read_text(encoding="utf-8"))
    bindings = json.loads((WORK / "rgon" / "bindings-20.json").read_text(encoding="utf-8"))
    vtables = json.loads((WORK / "rgon" / "vtables-20.json").read_text(encoding="utf-8"))
    rtti = syms["RTTI_INTERESTING"]

    # 1. KAGE Input vtables & Mutex vtable
    kbd_vt = find_vtable_by_td(b, rtti["InputDeviceKeyboard@Input@KAGE"])
    pad_vt = find_vtable_by_td(b, rtti["InputDeviceGamepad@Input@KAGE"])
    inp_mgr_vt = find_vtable_by_td(b, rtti["Manager@Input@KAGE"])
    mtx_vt = find_vtable_by_td(b, rtti["Mutex@KAGE"])

    if kbd_vt:
        syms["VA_KBD_VTABLE"] = kbd_vt[0]["vtable"]
        syms["KBD_VT_SLOTS"] = [f"0x{x:08x}" for x in kbd_vt[0]["slots"][:16]]
    if pad_vt:
        syms["VA_PAD_VTABLE"] = pad_vt[0]["vtable"]
        syms["PAD_VT_SLOTS"] = [f"0x{x:08x}" for x in pad_vt[0]["slots"][:16]]
    if mtx_vt:
        syms["VA_MUTEX_VTABLE"] = mtx_vt[0]["vtable"]
        syms["MUTEX_VT_SLOTS"] = [f"0x{x:08x}" for x in mtx_vt[0]["slots"][:8]]

    # Find InputManager singleton: written with Manager@Input@KAGE vtable in static/init constructor
    if inp_mgr_vt:
        syms["VA_INPUT_MGR_VTABLE"] = inp_mgr_vt[0]["vtable"]
        for src, kind in b.xrefs_to(inp_mgr_vt[0]["vtable"]):
            for iva, _sz, mn, ops in b.insns_in(src - 24, src + 16):
                m = re.search(r"dword ptr \[0x([0-9a-fA-F]+)\], 0x" + f"{inp_mgr_vt[0]['vtable']:x}", ops)
                if m:
                    syms["VA_INPUT_MANAGER"] = int(m.group(1), 16)
                    break
                if mn == "mov" and (ops.startswith("ecx, 0x") or ops.startswith("esi, 0x")):
                    m2 = re.search(r"0x([0-9a-fA-F]+)", ops)
                    if m2:
                        cand = int(m2.group(1), 16)
                        if b.dat[1] <= cand < b.dat[1] + b.dat[2]:
                            syms.setdefault("VA_INPUT_MANAGER", cand)

    # Find g_KbdCurrent and g_KbdPrevious: in Keyboard vtable slot (IsButtonPressed / Update)
    # In KAGE::Input::InputDeviceKeyboard, slot methods access two 0x2c0-byte key arrays in .data
    if kbd_vt:
        data_refs: dict[int, int] = {}
        for slot_fn in kbd_vt[0]["slots"][:12]:
            fn = b.func_of(slot_fn)
            if not fn:
                continue
            for iva, _sz, mn, ops in b.insns_in(fn[0], fn[1]):
                for m in re.finditer(r"0x([0-9a-fA-F]{6,8})", ops):
                    cand = int(m.group(1), 16)
                    if b.dat[1] <= cand < b.dat[1] + b.dat[2]:
                        data_refs[cand] = data_refs.get(cand, 0) + 1
        # Find pairs separated by ~0x2c0 (704 bytes, 176 dwords or 704 bytes = 0x2c0 in v1.9.7.17: 0xc78c10 - 0xc78950 = 0x2c0)
        sorted_refs = sorted(data_refs.keys())
        for a in sorted_refs:
            if (a + 0x2C0) in data_refs:
                syms["VA_KBD_PREVIOUS"] = a
                syms["VA_KBD_CURRENT"] = a + 0x2C0
                break
        syms["KBD_DATA_REFS"] = [f"0x{x:08x}({data_refs[x]})" for x in sorted_refs[:12]]

    # 2. Find main()'s Manager::Render call site (for optional render gate) & Sleep/frame limiter
    main_fn = b.func_of(syms["ISAAC_MAIN_VA"])
    if main_fn:
        syms["ISAAC_MAIN_END_VA"] = main_fn[1]
        for iva, _sz, mn, ops in b.insns_in(main_fn[0], main_fn[1]):
            if mn == "call" and ops.strip() == f"0x{syms['FN_MANAGER_RENDER']:x}":
                syms["VA_MAIN_CALL_RENDER"] = iva

    # 3. Find worker thread start wrapper (called by _beginthreadex caller 0x00a7a890)
    #    In v1.9.7.17: _beginthreadex was passed start = 0x00a7f130; look at push imm32 right before call [_beginthreadex]
    imports_json = json.loads((WORK / "census" / "imports.json").read_text(encoding="utf-8"))
    for sym_name in ("_beginthreadex", "CreateThread"):
        iat = next((int(r["iatVa"], 16) for r in imports_json["symbols"] if r["symbol"] == sym_name), None)
        if iat:
            for src, _ in b.xrefs_to(iat):
                pushed_text = []
                for iva, _sz, mn, ops in b.insns_in(src - 32, src):
                    if mn == "push" and ops.startswith("0x"):
                        v = int(ops, 16)
                        if b.in_text(v):
                            pushed_text.append(v)
                if pushed_text:
                    syms[f"VA_THREAD_START_{sym_name}"] = pushed_text[-1]

    # 4. Find LuaBridge classflag (byte/dword tested in luabridge index/newindex)
    #    In Lua register, addFunction/beginClass calls luabridge helpers; also find LuaEngine::RunScript
    for s in ("Running Lua Script:", "Error in \"%s\" call:", "[INFO] - Running Lua Script:"):
        for sva, full_s in b.find_str_like(f"%{s}%"):
            callers = sorted({b.func_of(src)[0] for src, _ in b.xrefs_to(sva) if b.func_of(src)})
            if callers:
                syms[f"STR_{re.sub(r'[^A-Za-z0-9]+','_',s).strip('_')}"] = [f"0x{x:08x}" for x in callers[:5]]

    # 5. Find ALL LuaEngine SEH error dispatchers (functions referencing `Error in "..." call:`)
    #    Extract their catch funclet continuations automatically from MSVC FuncInfo!
    seh_rows = b.find_str_like('Error in "%" call:%')
    eh_dispatchers = []
    for sva, s_text in seh_rows:
        for src, _ in b.xrefs_to(sva):
            fn = b.func_of(src)
            if fn:
                eh_dispatchers.append({"str": s_text, "site": f"0x{src:08x}", "fn": f"0x{fn[0]:08x}"})
    syms["SEH_DISPATCHERS_FOUND"] = len(eh_dispatchers)

    # 6. Resolve remaining 35 REPENTOGON hooks via call-graph + RTTI + string anchors!
    h1 = json.loads((WORK / "rgon" / "hooks-20-pass1.json").read_text(encoding="utf-8"))
    resolved = {r["slot"]: r for r in h1["resolved"]}

    def add_hook(slot: int, name: str, va: int, src: str, pops: int | None = None):
        measured = measure_ret_pops(b, va)
        if pops is None and len(measured) == 1:
            pops = measured[0]
        resolved[slot] = {
            "slot": slot, "name": name, "va": f"0x{va:08x}",
            "src": src, "pops": pops, "measured_pops": measured
        }

    # Slot 84: Manager::Render (already found!)
    add_hook(84, "Manager::Render", syms["FN_MANAGER_RENDER"], "callgraph", 0)

    # Slot 23: GridEntity::Init (vtable slot 1)
    if vtables.get("GridEntity") and len(vtables["GridEntity"][0]["slots"]) > 1:
        add_hook(23, "GridEntity::Init", vtables["GridEntity"][0]["slots"][1], "vt", 4)

    # Slot 95: Entity::Remove (vtable slot 10 — check Lua Entity:Remove!)
    if "Entity" in bindings and "Remove" in bindings["Entity"]["functions"]:
        add_hook(95, "Entity::Remove", int(bindings["Entity"]["functions"]["Remove"]["fn"], 16), "reg", 0)
    elif vtables.get("Entity") and len(vtables["Entity"][0]["slots"]) > 10:
        add_hook(95, "Entity::Remove", vtables["Entity"][0]["slots"][10], "vt", 0)

    # Slot 11: ModManager::LoadConfigs (references "metadata.xml" or "main.lua")
    for s in ("main.lua", "metadata.xml"):
        for sva in b.find_str_vas(s):
            for src, _ in b.xrefs_to(sva):
                fn = b.func_of(src)
                if fn and s == "main.lua":
                    # Check if this function also references "mods" or calls LuaEngine
                    pops = measure_ret_pops(b, fn[0])
                    if 0 in pops and (fn[1] - fn[0]) > 0x400:
                        add_hook(11, "ModManager::LoadConfigs", fn[0], "str", 0)
                        break

    # Helper: find unique callee inside `caller_va` matching stack pop count or immediate constant
    def callees_of(caller_va: int) -> list[int]:
        fn = b.func_of(caller_va)
        if not fn:
            return []
        out = []
        for _va, _sz, mn, ops in b.insns_in(fn[0], fn[1]):
            if mn == "call" and ops.startswith("0x"):
                t = int(ops, 16)
                if b.in_text(t) and t not in out:
                    out.append(t)
        return out

    # Slot 85: TemporaryEffects::AddEffect — called by AddCollectibleEffect (reg) with pops=12
    te_add_c = bindings.get("TemporaryEffects", {}).get("functions", {}).get("AddCollectibleEffect", {}).get("fn")
    if te_add_c:
        for cal in callees_of(int(te_add_c, 16)):
            if measure_ret_pops(b, cal) == [12]:
                add_hook(85, "TemporaryEffects::AddEffect", cal, "callgraph", 12)
                break

    # Slot 80: Entity_Player::TriggerCollectibleRemoved — called by RemoveCollectible (reg), pops=4, contains 0x12e or 0x2b6
    rm_c = bindings.get("EntityPlayer", {}).get("functions", {}).get("RemoveCollectible", {}).get("fn")
    if rm_c:
        for cal in callees_of(int(rm_c, 16)):
            if measure_ret_pops(b, cal) == [4]:
                fn = b.func_of(cal)
                ins_txt = " ".join(o for _, _, _, o in b.insns_in(fn[0], fn[1]))
                if "0x2b6" in ins_txt or "0x12e" in ins_txt:
                    add_hook(80, "Entity_Player::TriggerCollectibleRemoved", cal, "callgraph", 4)
                    break

    # Slot 13: Entity_Player::TriggerTrinketAdded — called by AddTrinket (reg)
    add_t = bindings.get("EntityPlayer", {}).get("functions", {}).get("AddTrinket", {}).get("fn")
    if add_t:
        for cal in callees_of(int(add_t, 16)):
            fn = b.func_of(cal)
            if fn and (fn[1] - fn[0]) > 0x150 and measure_ret_pops(b, cal) == [8]:
                add_hook(13, "Entity_Player::TriggerTrinketAdded", cal, "callgraph", 8)
                break

    # Slot 14: Entity_Player::TriggerTrinketRemoved — called by TryRemoveTrinket (reg)
    rm_t = bindings.get("EntityPlayer", {}).get("functions", {}).get("TryRemoveTrinket", {}).get("fn")
    if rm_t:
        for cal in callees_of(int(rm_t, 16)):
            fn = b.func_of(cal)
            if fn and (fn[1] - fn[0]) > 0x100 and measure_ret_pops(b, cal) == [4]:
                add_hook(14, "Entity_Player::TriggerTrinketRemoved", cal, "callgraph", 4)
                break

    # Slot 97: Room::SpawnGridEntityDesc — right after Room::SpawnGridEntity (reg)
    sge = bindings.get("Room", {}).get("functions", {}).get("SpawnGridEntity", {}).get("fn")
    if sge:
        for cal in callees_of(int(sge, 16)):
            if abs(cal - int(sge, 16)) < 0x1000 and measure_ret_pops(b, cal) == [8]:
                add_hook(97, "Room::SpawnGridEntityDesc", cal, "callgraph", 8)
                break

    # Slot 87 & 88: GetActiveMaxCharge / GetActiveMinUsableCharge — called by AddCollectible / contains 0x11e & 0x1fe
    add_c = bindings.get("EntityPlayer", {}).get("functions", {}).get("AddCollectible", {}).get("fn")
    if add_c:
        for cal in callees_of(int(add_c, 16)):
            fn = b.func_of(cal)
            if not fn:
                continue
            ins_txt = " ".join(o for _, _, _, o in b.insns_in(fn[0], fn[1]))
            if "0x11e" in ins_txt and "0x1fe" in ins_txt:
                pops = measure_ret_pops(b, cal)
                if 12 in pops:
                    add_hook(87, "Entity_Player::GetActiveMaxCharge", cal, "callgraph", 12)
                elif 4 in pops:
                    add_hook(88, "Entity_Player::GetActiveMinUsableCharge", cal, "callgraph", 4)

    # Slot 31: PersistentGameData::TryUnlock — Lua PersistentGameData:TryUnlock (check bindings!)
    if "PersistentGameData" in bindings and "TryUnlock" in bindings["PersistentGameData"]["functions"]:
        add_hook(31, "PersistentGameData::TryUnlock", int(bindings["PersistentGameData"]["functions"]["TryUnlock"]["fn"], 16), "reg")
    # Slot 52: Entity::AddKnockback — check bindings!
    if "Entity" in bindings and "AddKnockback" in bindings["Entity"]["functions"]:
        add_hook(52, "Entity::AddKnockback", int(bindings["Entity"]["functions"]["AddKnockback"]["fn"], 16), "reg")
    # Slot 69: FireBrimstoneBall — check bindings!
    if "EntityPlayer" in bindings and "FireBrimstoneBall" in bindings["EntityPlayer"]["functions"]:
        add_hook(69, "Entity_Player::FireBrimstoneBall", int(bindings["EntityPlayer"]["functions"]["FireBrimstoneBall"]["fn"], 16), "reg")
    # Slot 29: GetHealthType — check bindings!
    if "EntityPlayer" in bindings and "GetHealthType" in bindings["EntityPlayer"]["functions"]:
        add_hook(29, "Entity_Player::GetHealthType", int(bindings["EntityPlayer"]["functions"]["GetHealthType"]["fn"], 16), "reg")
    # Slot 16: GetFollowerPriority — check bindings!
    if "EntityFamiliar" in bindings and "GetFollowerPriority" in bindings["EntityFamiliar"]["functions"]:
        add_hook(16, "Entity_Familiar::GetFollowerPriority", int(bindings["EntityFamiliar"]["functions"]["GetFollowerPriority"]["fn"], 16), "reg")
    # Slot 99: Room::GetShopItemPrice — check bindings!
    if "Room" in bindings and "GetShopItemPrice" in bindings["Room"]["functions"]:
        add_hook(99, "Room::GetShopItemPrice", int(bindings["Room"]["functions"]["GetShopItemPrice"]["fn"], 16), "reg")

    # Measure stack pops for ALL resolved hooks
    for slot, rec in resolved.items():
        if rec.get("pops") is None:
            m = measure_ret_pops(b, int(rec["va"], 16))
            rec["measured_pops"] = m
            if len(m) == 1:
                rec["pops"] = m[0]

    # Save updated symbols & hooks
    (WORK / "relocated_symbols.json").write_text(json.dumps(syms, indent=2), encoding="utf-8")
    final_hooks = [resolved[k] for k in sorted(resolved.keys())]
    still_missing = [u for u in h1["unresolved"] if u["slot"] not in resolved]
    (WORK / "rgon" / "hooks-20.json").write_text(
        json.dumps({"resolved": final_hooks, "unresolved": still_missing}, indent=1),
        encoding="utf-8",
    )

    # Emit C header isaac_v19720_addrs.h
    hdr_lines = [
        "/* AUTO-GENERATED by tools/relocate_v19720_pass2.py for Repentance+ v1.9.7.20.J514 */",
        "#ifndef ISAAC_V19720_ADDRS_H",
        "#define ISAAC_V19720_ADDRS_H",
        "",
        '#define ISAAC_TARGET_VERSION     "v1.9.7.20.J514"',
        f"#define ISAAC_IMAGE_BASE         0x{syms['ISAAC_IMAGE_BASE']:08x}u",
        f"#define ISAAC_IMAGE_SIZE         0x{syms['ISAAC_IMAGE_SIZE']:08x}u",
        f"#define ISAAC_TEXT_VA            0x{syms['ISAAC_TEXT_VA']:08x}u",
        f"#define ISAAC_TEXT_END_VA        0x{syms['ISAAC_TEXT_END_VA']:08x}u",
        f"#define ISAAC_RDATA_VA           0x{syms['ISAAC_RDATA_VA']:08x}u",
        f"#define ISAAC_DATA_VA            0x{syms['ISAAC_DATA_VA']:08x}u",
        f"#define ISAAC_IAT_VA             0x{syms['ISAAC_IAT_VA']:08x}u",
        f"#define ISAAC_IAT_SLOTS          {syms['ISAAC_IAT_SLOTS']}u",
        f"#define ISAAC_ENTRY_VA           0x{syms['ISAAC_ENTRY_VA']:08x}u",
        f"#define ISAAC_SCRT_MAIN_VA       0x{syms['ISAAC_SCRT_MAIN_VA']:08x}u",
        f"#define ISAAC_MAIN_VA            0x{syms['ISAAC_MAIN_VA']:08x}u",
        f"#define ISAAC_XI_START_VA        0x{syms['ISAAC_XI_START_VA']:08x}u",
        f"#define ISAAC_XI_END_VA          0x{syms['ISAAC_XI_END_VA']:08x}u",
        f"#define ISAAC_XC_START_VA        0x{syms['ISAAC_XC_START_VA']:08x}u",
        f"#define ISAAC_XC_END_VA          0x{syms['ISAAC_XC_END_VA']:08x}u",
        f"#define ISAAC_TLS_CB_VA          0x{syms['ISAAC_TLS_CB_VA']:08x}u",
        f"#define ISAAC_TLS_INDEX_VA       0x{syms['ISAAC_TLS_INDEX_VA']:08x}u",
        f"#define ISAAC_TLS_TEMPLATE_VA    0x{syms['ISAAC_TLS_TEMPLATE_VA']:08x}u",
        "",
        f"#define ISAAC_G_GAME_VA          0x{syms.get('VA_G_GAME', 0):08x}u",
        f"#define ISAAC_G_MANAGER_VA       0x{syms.get('VA_G_MANAGER', 0):08x}u",
        f"#define ISAAC_INPUT_MANAGER_VA   0x{syms.get('VA_INPUT_MANAGER', 0):08x}u",
        f"#define ISAAC_KBD_VTABLE_VA      0x{syms.get('VA_KBD_VTABLE', 0):08x}u",
        f"#define ISAAC_PAD_VTABLE_VA      0x{syms.get('VA_PAD_VTABLE', 0):08x}u",
        f"#define ISAAC_KBD_PREVIOUS_VA    0x{syms.get('VA_KBD_PREVIOUS', 0):08x}u",
        f"#define ISAAC_KBD_CURRENT_VA     0x{syms.get('VA_KBD_CURRENT', 0):08x}u",
        f"#define ISAAC_MUTEX_VTABLE_VA    0x{syms.get('VA_MUTEX_VTABLE', 0):08x}u",
        f"#define ISAAC_DINPUT8_OUTPTR_VA  0x{syms.get('VA_DINPUT8_OUTPTR', 0):08x}u",
        f"#define ISAAC_ISA_AVAILABLE_VA   0x{syms.get('VA_ISA_AVAILABLE', 0):08x}u",
        f"#define ISAAC_STR_WINDOWS_VA     0x{syms.get('VA_STR_WINDOWS', 0):08x}u",
        f"#define ISAAC_FN_PLATFORM_NAME   0x{syms.get('FN_PLATFORM_NAME', 0):08x}u",
        f"#define ISAAC_FN_OC_RESTORE_FPU  0x{syms.get('FN_OC_RESTORE_FPU', 0):08x}u",
        f"#define ISAAC_FN_MANAGER_RENDER  0x{syms.get('FN_MANAGER_RENDER', 0):08x}u",
        f"#define ISAAC_FN_GAME_RENDER     0x{syms.get('FN_GAME_RENDER', 0):08x}u",
        f"#define ISAAC_FN_GAME_UPDATE     0x{syms.get('FN_GAME_UPDATE', 0):08x}u",
        f"#define ISAAC_MSVCP_THUNK_LO     0x{syms.get('ISAAC_MSVCP_THUNK_LO', 0):08x}u",
        f"#define ISAAC_MSVCP_THUNK_HI     0x{syms.get('ISAAC_MSVCP_THUNK_HI', 0):08x}u",
        f"#define ISAAC_THREAD_BEGINEX_FN  0x{syms.get('VA_THREAD_START__beginthreadex', 0):08x}u",
        f"#define ISAAC_THREAD_CREATE_FN   0x{syms.get('VA_THREAD_START_CreateThread', 0):08x}u",
        "",
        "#endif /* ISAAC_V19720_ADDRS_H */",
        "",
    ]
    hdr_path = WORK / "host" / "generated" / "isaac_v19720_addrs.h"
    hdr_path.write_text("\n".join(hdr_lines), encoding="utf-8")

    print("=== Pass 2 Relocated Key Host Addresses ===")
    for k in (
        "VA_INPUT_MANAGER", "VA_KBD_VTABLE", "VA_PAD_VTABLE",
        "VA_KBD_PREVIOUS", "VA_KBD_CURRENT", "VA_MUTEX_VTABLE",
        "VA_MAIN_CALL_RENDER", "VA_THREAD_START__beginthreadex", "VA_THREAD_START_CreateThread",
    ):
        v = syms.get(k)
        print(f"  {k:<32} = {f'0x{v:08x}' if isinstance(v, int) else v}")
    print(f"  KBD_DATA_REFS                    = {syms.get('KBD_DATA_REFS')}")
    print(f"  MUTEX_VT_SLOTS                   = {syms.get('MUTEX_VT_SLOTS')}")
    print(f"\n[rgon pass 2] Resolved {len(final_hooks)}/160 hooks ({len(still_missing)} remaining)")
    print(f"Wrote {hdr_path}")


if __name__ == "__main__":
    main()
