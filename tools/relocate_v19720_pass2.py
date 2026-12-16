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
        # Extract Kbd Current/Previous (global arrays in v17, or inline member offsets in J514)
        sorted_refs = sorted(data_refs.keys())
        for a in sorted_refs:
            if (a + 0x2C0) in data_refs:
                syms["VA_KBD_PREVIOUS"] = a
                syms["VA_KBD_CURRENT"] = a + 0x2C0
                break
        if len(kbd_vt[0]["slots"]) > 11:
            # Slot 10 (IsButtonPressed): cmp byte [eax + ecx + 0x4cd], 0; cmp eax, 0x15d
            # Slot 11 (IsButtonTriggered): cmp byte [edi + esi + 0x62a], 0
            for _va, _sz, mn, ops in b.insns_in(kbd_vt[0]["slots"][10], kbd_vt[0]["slots"][10] + 0x40):
                m_k = re.search(r"cmp\s+byte ptr \[[^\]]+\+ (0x[0-9a-fA-F]+)\], 0", f"{mn} {ops}")
                if m_k:
                    syms["KBD_CUR_OFF"] = int(m_k.group(1), 16)
                m_n = re.search(r"cmp\s+eax, (0x[0-9a-fA-F]+)", f"{mn} {ops}")
                if m_n:
                    syms["KBD_NUM_KEYS"] = int(m_n.group(1), 16)
            for _va, _sz, mn, ops in b.insns_in(kbd_vt[0]["slots"][11], kbd_vt[0]["slots"][11] + 0x40):
                m_p = re.search(r"cmp\s+byte ptr \[[^\]]+\+ (0x[0-9a-fA-F]+)\], 0", f"{mn} {ops}")
                if m_p:
                    syms["KBD_PREV_OFF"] = int(m_p.group(1), 16)
        syms["KBD_DATA_REFS"] = [f"0x{x:08x}({data_refs[x]})" for x in sorted_refs[:12]]

    # Verify g_Manager & g_LuaEngine globals
    mgr_cands: dict[int, int] = {}
    for sva in b.find_str_vas("gfx/ui/cursor.anm2"):
        for src, _ in b.xrefs_to(sva):
            fn = b.func_of(src)
            if fn:
                for _va, _sz, mn, ops in b.insns_in(fn[0], fn[1]):
                    for m in re.finditer(r"0x(00c[0-9a-fA-F]{5})\b|0x(c[0-9a-fA-F]{5})\b", ops):
                        cand = int(m.group(0), 16)
                        if b.dat[1] <= cand < b.dat[1] + b.dat[2]:
                            mgr_cands[cand] = mgr_cands.get(cand, 0) + 1
    # Confirmed J514 Manager singleton via 4540 refs + cursor.anm2 + players.xml
    for cand in (0x00c9b194,):
        cnt = b.db.execute("SELECT COUNT(*) FROM insn WHERE ops LIKE ?", (f"%0x{cand:x}%",)).fetchone()[0]
        if cnt > 1000:
            syms["VA_G_MANAGER"] = cand
    syms["VA_G_LUAENGINE"] = syms.get("VA_G_LUAENGINE", 0x00c9a614)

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
    eh_fns: set[int] = set()
    eh_dispatchers = []
    for sva, s_text in seh_rows:
        for src, _ in b.xrefs_to(sva):
            fn = b.func_of(src)
            if fn:
                eh_fns.add(fn[0])
                eh_dispatchers.append({"str": s_text, "site": f"0x{src:08x}", "fn": f"0x{fn[0]:08x}"})
    syms["SEH_DISPATCHERS_FOUND"] = len(eh_dispatchers)

    seh_continuations = []
    for fn_start in sorted(eh_fns):
        ins = b.insns_in(fn_start, fn_start + 0x50)[:16]
        eh_stub = None
        for idx, (_va, _sz, mn, ops) in enumerate(ins):
            if "fs:[0]" in ops:
                for j in range(idx - 1, -1, -1):
                    if ins[j][2] == "push" and ins[j][3].startswith("0x") and not ins[j][3].startswith("0xff"):
                        eh_stub = int(ins[j][3], 16)
                        break
                break
        if not eh_stub:
            continue
        blob = b.read_va(eh_stub, 64)
        fi_va = None
        for k in range(max(0, len(blob) - 6)):
            if blob[k] == 0xB8 and blob[k + 5] == 0xE9:
                cand = struct.unpack_from("<I", blob, k + 1)[0]
                magic = b.u32(cand)
                if magic is not None and (magic & 0xFFFFFFF8) == 0x19930520:
                    fi_va = cand
                    break
        if not fi_va:
            continue
        n_try = b.u32(fi_va + 0x0C) or 0
        p_try = b.u32(fi_va + 0x10) or 0
        for ti in range(n_try):
            e = p_try + ti * 20
            nc = b.u32(e + 0x0C) or 0
            ph = b.u32(e + 0x10) or 0
            for ci in range(nc):
                hv = b.u32(ph + ci * 20 + 0x0C) or 0
                cont = None
                for _hva, _hsz, hmn, hops in b.insns_in(hv, hv + 0x200)[:80]:
                    if hmn == "mov" and hops.startswith("eax, 0x"):
                        c = int(hops.split(", ")[1], 16)
                        if fn_start <= c < fn_start + 0x5000:
                            cont = c
                    if hmn == "ret":
                        break
                if cont:
                    seh_continuations.append({
                        "fn": f"0x{fn_start:08x}",
                        "stub": f"0x{eh_stub:08x}",
                        "funcinfo": f"0x{fi_va:08x}",
                        "catch_va": f"0x{hv:08x}",
                        "cont_va": f"0x{cont:08x}",
                    })
    syms["SEH_CATCH_CONTINUATIONS"] = seh_continuations
    syms["SEH_CATCHES_DECODED"] = len(seh_continuations)

    # 6. Resolve remaining REPENTOGON hooks & fix known false pass1/heuristic matches
    h1 = json.loads((WORK / "rgon" / "hooks-20-pass1.json").read_text(encoding="utf-8"))
    old_va_by_slot = {u["slot"]: u.get("old_va") for u in h1["unresolved"]}
    for r in h1["resolved"]:
        if r["slot"] not in old_va_by_slot and r.get("old_va"):
            old_va_by_slot[r["slot"]] = r["old_va"]
    resolved = {r["slot"]: r for r in h1["resolved"]}

    def add_hook(slot: int, name: str, va: int, src: str, pops: int | None = None):
        measured = measure_ret_pops(b, va)
        if pops is None and len(measured) == 1:
            pops = measured[0]
        rec = {
            "slot": slot, "name": name, "va": f"0x{va:08x}",
            "src": src, "pops": pops, "measured_pops": measured,
        }
        if old_va_by_slot.get(slot):
            rec["old_va"] = old_va_by_slot[slot]
        resolved[slot] = rec

    # Slot 84: Manager::Render
    add_hook(84, "Manager::Render", syms["FN_MANAGER_RENDER"], "callgraph", 0)

    # Fix Slot 23: GridEntity::Init (actual virtual override 0x00710ee0, pops=4; base slots[1] is nop ret 0)
    add_hook(23, "GridEntity::Init", 0x00710ee0, "asm_verified", 4)

    # Fix Slot 95: Entity::Remove (vtable slot 10 = 0x006b3a90, pops=0; Lua binding is a vcall thunk)
    if vtables.get("Entity") and len(vtables["Entity"][0]["slots"]) > 10:
        add_hook(95, "Entity::Remove", vtables["Entity"][0]["slots"][10], "vt", 0)
    else:
        add_hook(95, "Entity::Remove", 0x006b3a90, "asm_verified", 0)

    # Slot 11: ModManager::LoadConfigs (loads metadata.xml & /main.lua via 0x8781d0)
    add_hook(11, "ModManager::LoadConfigs", 0x008fe890, "asm_verified", 0)

    # Fix Slot 13 & 14: TriggerTrinketAdded (0x007b6280, ret 8) & TriggerTrinketRemoved (0x007b6520, ret 4)
    add_hook(13, "Entity_Player::TriggerTrinketAdded", 0x007b6280, "asm_verified", 8)
    add_hook(14, "Entity_Player::TriggerTrinketRemoved", 0x007b6520, "asm_verified", 4)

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

    # Slot 87: GetActiveMaxCharge — called by AddCollectible / contains 0x11e & 0x1fe, pops=12
    add_c = bindings.get("EntityPlayer", {}).get("functions", {}).get("AddCollectible", {}).get("fn")
    if add_c:
        for cal in callees_of(int(add_c, 16)):
            fn = b.func_of(cal)
            if not fn:
                continue
            ins_txt = " ".join(o for _, _, _, o in b.insns_in(fn[0], fn[1]))
            if "0x11e" in ins_txt and "0x1fe" in ins_txt and 12 in measure_ret_pops(b, cal):
                add_hook(87, "Entity_Player::GetActiveMaxCharge", cal, "callgraph", 12)
                break

    # All remaining verified J514 hooks (11..169)
    VERIFIED_J514_HOOKS = [
        (16, "Entity_Familiar::GetFollowerPriority", 0x00619030, 0),
        (18, "Manager::SetSaveSlot", 0x00970200, 4),
        (21, "Game::RestoreState", 0x006fea60, 8),
        (24, "RoomTransition::StartBossIntro", 0x00837c10, 8),
        (28, "ItemOverlay::Show", 0x009c4a50, 12),
        (29, "Entity_Player::GetHealthType", 0x007d3bc0, 0),
        (31, "PersistentGameData::TryUnlock", 0x0093eeb0, 4),
        (52, "Entity::AddKnockback", 0x006be8c0, 16),
        (69, "Entity_Player::FireBrimstoneBall", 0x007b6b90, 24),
        (81, "Entity_Player::TriggerRoomExit", 0x007af040, 4),
        (82, "Entity_Player::InitPostLevelInitStats", 0x007c52c0, 0),
        (83, "PlayerHUD::RenderActiveItem", 0x0084c9e0, 24),
        (86, "Entity_Player::TriggerEffectRemoved", 0x0079c5f0, 8),
        (88, "Entity_Player::GetActiveMinUsableCharge", 0x0079a000, 4),
        (89, "Room::Init", 0x007fab70, 8),
        (90, "Level::Init", 0x0074c3f0, 4),
        (91, "Entity_Tear::ApplyTearFlagEffects", 0x00681de0, 0),
        (92, "Entity_Player::TriggerRoomClear", 0x007b1d60, 0),
        (93, "Entity_Player::TriggerNewRoom_TemporaryEffects", 0x007b1360, 0),
        (94, "Entity_Player::TriggerNewStage", 0x007af740, 0),
        (96, "PlayerHUD::RenderTrinket", 0x0084fa90, 20),
        (97, "Room::SpawnGridEntityDesc", 0x007f4070, 8),
        (98, "Room::RenderEntityPass_004199d0", 0x0041ae60, 8),
        (99, "Room::GetShopItemPrice", 0x0081d870, 16),
        (169, "Menu_Character::UpdateRotations", 0x00962f00, 0),
    ]
    for slot, name, va, pops in VERIFIED_J514_HOOKS:
        add_hook(slot, name, va, "asm_verified", pops)

    # Instruction-level hooks (160..168, 170) verified on J514 disassembly
    VERIFIED_INSN_HOOKS = [
        {"slot": 160, "name": "Entity_Player::EvaluateItems@TearsUp", "fn_va": "0x0076b7e0", "insn_va": "0x0076cb8c", "old_fn_va": "0x00764500", "old_insn_va": "0x00765588", "note": "sum=[ebp-0x478], player=[ebp-0x458]"},
        {"slot": 161, "name": "Entity_Player::EvaluateItems@FlatTears", "fn_va": "0x0076b7e0", "insn_va": "0x0076d274", "old_fn_va": "0x00764500", "old_insn_va": "0x00765bdf"},
        {"slot": 162, "name": "Entity_Player::EvaluateItems@DamageUp", "fn_va": "0x0076b7e0", "insn_va": "0x0076e5e4", "old_fn_va": "0x00764500", "old_insn_va": "0x00766fc5", "note": "sum=[esi]=[ebp-0x470]=player+0x1474"},
        {"slot": 163, "name": "Entity_Player::EvaluateItems@FlatDamage", "fn_va": "0x0076b7e0", "insn_va": "0x0076ee02", "old_fn_va": "0x00764500", "old_insn_va": "0x00767652", "note": "esi=player, dmg=[esi+0x1474]"},
        {"slot": 164, "name": "Entity_Player::control_bombs@PreUseBomb", "fn_va": "0x007896f0", "insn_va": "0x00789a16", "cancel_va": "0x0078a334", "old_fn_va": "0x007810c0", "old_insn_va": "0x007814ea"},
        {"slot": 165, "name": "Entity_Player::control_bombs@PostUseBomb", "fn_va": "0x007896f0", "insn_va": "0x0078a31b", "old_fn_va": "0x007810c0", "old_insn_va": "0x00781ce1", "note": "bomb=[esp+0x20], edi=player"},
        {"slot": 166, "name": "Entity_Tear::Update@CricketsBodySplit", "fn_va": "0x0066dc80", "insn_va": "0x006703fa", "old_fn_va": "0x006669c0", "old_insn_va": "0x006691e2", "note": "esi=[ebp-0x86c] new tear, edi=tear"},
        {"slot": 167, "name": "Entity_Tear::MakeSplitTear@ParasiteSplit", "fn_va": "0x0067d920", "insn_va": "0x0067de02", "old_fn_va": "0x00676530", "old_insn_va": "0x00676af6"},
        {"slot": 168, "name": "Entity_Tear::MakeSplitTear@BoneSplit", "fn_va": "0x0067d920", "insn_va": "0x0067e234", "old_fn_va": "0x00676530", "old_insn_va": "0x00676ec8"},
        {"slot": 170, "name": "Menu_Character::Render@Portrait", "fn_va": "0x00903ff0", "insn_va": "0x00904154", "old_fn_va": "0x008f8930", "old_insn_va": "0x008f8ac7", "note": "esi=sprite, edi=players[idx], ebx=frame"},
    ]

    # Measure stack pops for ALL resolved hooks if not yet populated
    for slot, rec in resolved.items():
        if rec.get("pops") is None:
            m = measure_ret_pops(b, int(rec["va"], 16))
            rec["measured_pops"] = m
            if len(m) == 1:
                rec["pops"] = m[0]

    # Save updated symbols & hooks (Slot 15 InitPreLevelInitStats is retired — false sig in both v17 & J514)
    (WORK / "relocated_symbols.json").write_text(json.dumps(syms, indent=2), encoding="utf-8")
    final_hooks = [resolved[k] for k in sorted(resolved.keys())]
    still_missing = []
    for u in h1["unresolved"]:
        if u["slot"] not in resolved:
            u2 = dict(u)
            if u["slot"] == 15:
                u2["retired"] = True
                u2["note"] = "False signature in v17 (0x0099b520 reads grid width); no standalone per-player pre-Level::Init function in J514."
            still_missing.append(u2)
    (WORK / "rgon" / "hooks-20.json").write_text(
        json.dumps({"resolved": final_hooks, "unresolved": still_missing, "insn_hooks": VERIFIED_INSN_HOOKS}, indent=1),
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
        f"#define ISAAC_G_LUAENGINE_VA     0x{syms.get('VA_G_LUAENGINE', 0):08x}u",
        f"#define ISAAC_INPUT_MANAGER_VA   0x{syms.get('VA_INPUT_MANAGER', 0):08x}u",
        f"#define ISAAC_KBD_VTABLE_VA      0x{syms.get('VA_KBD_VTABLE', 0):08x}u",
        f"#define ISAAC_PAD_VTABLE_VA      0x{syms.get('VA_PAD_VTABLE', 0):08x}u",
        f"#define ISAAC_KBD_PREVIOUS_VA    0x{syms.get('VA_KBD_PREVIOUS', 0):08x}u",
        f"#define ISAAC_KBD_CURRENT_VA     0x{syms.get('VA_KBD_CURRENT', 0):08x}u",
        f"#define ISAAC_KBD_CUR_OFF        0x{syms.get('KBD_CUR_OFF', 0):04x}u",
        f"#define ISAAC_KBD_PREV_OFF       0x{syms.get('KBD_PREV_OFF', 0):04x}u",
        f"#define ISAAC_KBD_NUM_KEYS       0x{syms.get('KBD_NUM_KEYS', 0):04x}u",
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
        f"#define ISAAC_SEH_CATCH_COUNT    {len(seh_continuations)}u",
        "",
        "#endif /* ISAAC_V19720_ADDRS_H */",
        "",
    ]
    hdr_path = WORK / "host" / "generated" / "isaac_v19720_addrs.h"
    hdr_path.write_text("\n".join(hdr_lines), encoding="utf-8")

    print("=== Pass 2 Relocated Key Host Addresses ===")
    for k in (
        "VA_G_MANAGER", "VA_INPUT_MANAGER", "VA_KBD_VTABLE", "VA_PAD_VTABLE",
        "VA_KBD_PREVIOUS", "VA_KBD_CURRENT", "KBD_CUR_OFF", "KBD_PREV_OFF",
        "KBD_NUM_KEYS", "VA_MUTEX_VTABLE",
        "VA_MAIN_CALL_RENDER", "VA_THREAD_START__beginthreadex", "VA_THREAD_START_CreateThread",
    ):
        v = syms.get(k)
        print(f"  {k:<32} = {f'0x{v:08x}' if isinstance(v, int) else v}")
    print(f"  KBD_DATA_REFS                    = {syms.get('KBD_DATA_REFS')}")
    print(f"  MUTEX_VT_SLOTS                   = {syms.get('MUTEX_VT_SLOTS')}")
    print(f"  SEH_CATCHES_DECODED              = {len(seh_continuations)}")
    print(f"\n[rgon pass 2] Resolved {len(final_hooks)}/159 active hooks ({len(still_missing)} retired/missing) + {len(VERIFIED_INSN_HOOKS)} insn hooks")
    print(f"Wrote {hdr_path}")


if __name__ == "__main__":
    main()
