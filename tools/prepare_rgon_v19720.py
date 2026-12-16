#!/usr/bin/env python3
"""Prepare REPENTOGON compatibility Lua layer + lifted C hooks for Repentance+ v1.9.7.20.J514.

1. Generates runtime/rgon_mod/*.lua from upstream rgon/*.lua with complete J514 VA + struct relocations.
2. Generates runtime/rgon_mod/hook_slots.lua for all active hooks + instruction hooks (+ upstream name aliases).
3. Injects C wrapper thunks (sub_XXXXXXXX__lifted + g_rgon_hook_on[slot]) into work/v19720/lift/gu/lifted_*.c.
4. Injects all 10 instruction hooks (EvaluateItems stats, control_bombs, Tear splits, Character Portrait)
   right after RECOMP_VA(0x<insn_va>u); in work/v19720/lift/gu/lifted_*.c.
"""
from __future__ import annotations

import json
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
WORK = ROOT / "work" / "v19720"
UP_RGON = ROOT / "upstream" / "the-browsing-of-isaac" / "scripts" / "recomp" / "rgon"
HOOKS_JSON = WORK / "rgon" / "hooks-20.json"
GU_DIR = WORK / "lift" / "gu"
DST_RGON = ROOT / "runtime" / "rgon_mod"

RGON_LUA_FILES = [
    "main.lua",
    "rgon.lua",
    "gate_names.lua",
    "api_misc.lua",
    "api_lua.lua",
    "api_extra.lua",
    "api_callbacks.lua",
    "api_objects.lua",
    "api_game.lua",
    "api_more.lua",
    "api_sprite.lua",
    "api_player.lua",
    "api_data.lua",
    "api_innate.lua",
    "api_hooks.lua",
]

# Inherited vtable duplicates / _purecall intentionally omitted from wrapper patching
# (matches upstream lift_patches.py RGON_HOOKS; Entity::TakeDamage at 0x006b3e10 covers subclasses).
SKIP_WRAP_SLOTS = {140, 142, 143, 144, 145, 146, 148, 156}

# Alias J514/Pass2 insn_hook names -> upstream names referenced by api_hooks.lua
INSN_HOOK_ALIASES = {
    "Entity_Tear::Collision_00676be0@ParasiteSplit": "Entity_Tear::MakeSplitTear@ParasiteSplit",
    "Entity_Tear::Collision_00676be0@BoneSplit": "Entity_Tear::MakeSplitTear@BoneSplit",
    "ModManager::RenderCharacterPortrait_008f8860@Frame": "Menu_Character::Render@Portrait",
}

WRAP_TEMPLATE = """static void sub_%(va)08x__lifted(CpuState *restrict s);

void sub_%(va)08x(CpuState *restrict s) {
  /* LIFT-PATCH wrap 0x%(va)08x: REPENTOGON-layer hook %(slot)d, %(what)s (host_rgon.c) */
  extern uint8_t g_rgon_hook_on[];
  extern int isaac_rgon_hook_pre(int, CpuState *restrict, void *);
  extern void isaac_rgon_hook_post(int, CpuState *restrict, void *);
  RECOMP_VA(0x%(va)xu);
  if (!g_rgon_hook_on[%(slot)d] || g_reentry_eip) { sub_%(va)08x__lifted(s); return; }
  uint32_t frame[4];
  if (isaac_rgon_hook_pre(%(slot)d, s, frame)) return;
  sub_%(va)08x__lifted(s);
  if (recomp_jmp_pending) recomp_run_pending(s);
  isaac_rgon_hook_post(%(slot)d, s, frame);
}
"""

NON_HOOK_VA_RELOCS = {
    # Globals
    "0x00c7169c": "0x00c9b194",  # g_Manager
    "0x00c71678": "0x00c9a5f8",  # g_Game
    "0x00c71690": "0x00c9a614",  # g_LuaEngine
    "0x00c37a10": "0x00c5ff60",  # KAGE FileManager*
    "0x00c79884": "0x00c9f0dc",  # MOD_MAP
    "0x00c79888": "0x00c9f0e0",  # MOD_MAP_END
    # Entity / Slot vtables (vtables-20.json)
    "0x00b6730c": "0x00b8b678",  # Entity
    "0x00b6bdd0": "0x00b901e0",  # EntityPlayer
    "0x00b67468": "0x00b8bb50",  # EntityNPC
    "0x00b67f24": "0x00b8bd08",  # EntityPickup
    "0x00b64eac": "0x00b891fc",  # EntityTear
    "0x00b6491c": "0x00b88c34",  # EntityFamiliar
    "0x00b63bdc": "0x00b87efc",  # EntityEffect
    "0x00b670f4": "0x00b8b45c",  # EntityBomb
    "0x00b7cd40": "0x00ba1564",  # EntityLaser
    "0x00b7cb4c": "0x00ba1370",  # EntityKnife
    "0x00b64990": "0x00b88ca0",  # EntityProjectile
    "0x00b64c50": "0x00b88f80",  # Slot
    # api_sprite.lua
    "0x0040ace0": "0x0040bfa0",  # ANM2::GetNullFrame
    "0x0040add0": "0x0040c090",  # ANM2::IsEventTriggered
    "0x0040ae70": "0x0040c130",  # ANM2::WasEventTriggered
    "0x0040a1b0": "0x0040b470",  # ANM2::Rewind
    # api_data.lua
    "0x00a178d0": "0x00a314c0",  # KAGE_Files::Open
    "0x00929aa0": "0x0093ef30",  # PersistentGameData::Unlocked
    "0x00929a20": "0x0093eeb0",  # PersistentGameData::TryUnlock
    "0x00929b40": "0x0093efd0",  # IncreaseEventCounter
    "0x0092b070": "0x00940500",  # GetBestiaryDeathCount
    "0x0092b100": "0x00940590",  # GetBestiaryKillCount
    "0x0092b190": "0x00940620",  # GetBestiaryEncounterCount
    # api_extra.lua
    "0x00791320": "0x00799fa0",  # MAX_OF_SLOT
    "0x00791380": "0x0079a000",  # MIN_OF_SLOT
    "0x00781b90": "0x0078a340",  # GetMultiShotParams
    "0x00782160": "0x0078a910",  # GetMultiShotPositionVelocity
    # api_game.lua
    "0x006ae420": "0x006b5330",  # AddBleeding
    "0x006b7560": "0x006be3f0",  # AddBaited
    "0x006b78d0": "0x006be740",  # AddBrimstoneMark
    "0x006b79d0": "0x006be830",  # AddIce
    "0x006b77d0": "0x006be650",  # AddWeakness
    "0x006b7a80": "0x006be8c0",  # AddKnockback
    "0x006a8f80": "0x006afc10",  # CanDevolve
    "0x006b62b0": "0x006bd150",  # GetHitListIndex
    "0x006c04b0": "0x006c7c00",  # UpdateDirtColor
    "0x006b9910": "0x006c0920",  # TryForceTarget
    "0x0067a190": "0x00680f00",  # MakeMultidimensionalCopy
    "0x00705080": "0x0070c0b0",  # AchievementUnlocksDisallowed
    "0x0070b2a0": "0x007123c0",  # IsBreakableRock
    "0x0071aaf0": "0x00721ba0",  # UpdateNeighbors
    "0x0074efd0": "0x007569e0",  # HasAbandonedMineshaft
    "0x0074cd70": "0x00754da0",  # CanSpawnDoorOutline
    "0x00815800": "0x0081de90",  # TriggerRestock
    "0x007915a0": "0x0079a220",  # AddActiveCharge
    "0x00753980": "0x0075ba20",  # EnableWeaponType
    "0x0075ea20": "0x00766c70",  # SetItemState
    "0x007c3380": "0x007cbf20",  # CanCrushRocks
    "0x007db700": "0x007e3bc0",  # IsHologram
    "0x007d3480": "0x007df1d0",  # AddUrnSouls
    "0x0075e190": "0x00766380",  # ClearQueueItem
    "0x007ce390": "0x007d6f70",  # GetGreedsGulletHearts
    "0x007db6b0": "0x007e3b70",  # HasInstantDeathCurse
    "0x00983970": "0x0099b0f0",  # IsGreedBoss
    "0x009839b0": "0x0099b130",  # IsGreedFinalBoss
    "0x0081e980": "0x00827440",  # RemoveGridEntityImmediate
    "0x00812e60": "0x0081b4f0",  # GetGridIndexByTile
    "0x007a4850": "0x007ad670",  # RemovePocketItem
    "0x007d12c0": "0x007d9ea0",  # GetGlyphOfBalanceDrop
    "0x007c9350": "0x007d1f00",  # ShootBlueCandle
    "0x006b6af0": "0x006bd990",  # GetNullOffset
    "0x006b66c0": "0x006bd560",  # MakeBloodPoof
    "0x006b6550": "0x006bd3f0",  # MakeGroundPoof
    "0x006b2f50": "0x006b9e50",  # ForceCollide
    "0x007706e0": "0x00778ad0",  # HasCollectible
    "0x009305f0": "0x00945b90",  # HasCollectibleEffect
    "0x007cb6e0": "0x007d42c0",  # GetTrinketMultiplier
    "0x006ee440": "0x006f4e30",  # GetRandomPickupVelocity
    # api_hooks.lua
    "0x0078fc45": "0x00798860",  # FROM_REMOVE
    "0x007d7b5f": "0x007e01da",  # FROM_WISPS
    "0x006acd10": "0x006b3ca0",  # IGNORES
    "0x0066a36b": "0x00670fab",  # TEAR_DIES
    "0x006580b8": "0x0065ec48",  # PROJ_DIES
    "0x00810c97": "0x008193aa",  # MC_POST_ROOM_RENDER_ENTITIES SITE
    "0x00781b84": "0x0078a334",  # control_bombs cancel_va
    "0x0094c44a": "0x00961eec",  # Menu_Character::Render portrait return VA
    "0x0040a7e0": "0x0040baa0",  # ANM2::SetLayerFrame
    # api_innate.lua / api_player.lua
    "0x007d7740": "0x007dfdc0",  # WISP_RECOUNT
    "0x007ad860": "0x007b6280",  # TriggerTrinketAdded
    "0x007adb30": "0x007b6520",  # TriggerTrinketRemoved
    "0x00771620": "0x007799b0",  # HasGoldenTrinket
    # api_more.lua
    "0x0075d9c0": "0x00765bb0",  # IsCollectibleCostumeVisible
    "0x00721c00": "0x007290c0",  # RemoveHistoryItemByIndex
    # api_objects.lua
    "0x006b8160": "0x006bf190",  # CP_EMPLACE
    "0x006ae7a0": "0x006b56b0",  # CopyStatusEffects
    "0x006b6ed0": "0x006bdd70",  # GetWaterClipInfo
    # rgon.lua
    "0x009ba980": "0x009d24c0",  # PlayerManager::CoopBabiesOnly
}


def build_va_reloc_map(hooks_data: dict) -> dict[str, str]:
    reloc: dict[str, str] = {}
    for h in hooks_data.get("resolved", []):
        ova = h.get("old_va")
        nva = h.get("va")
        if ova is None or not nva:
            continue
        old_s = f"0x{int(ova, 16) if isinstance(ova, str) else int(ova):08x}"
        new_s = f"0x{int(nva, 16) if isinstance(nva, str) else int(nva):08x}"
        if old_s != new_s:
            reloc[old_s] = new_s
    # Verified non-hook VAs and exact J514 globals take precedence if overlapping
    reloc.update(NON_HOOK_VA_RELOCS)
    return reloc


def _sub_exact(txt: str, old: str, new: str, label: str) -> str:
    if old not in txt:
        raise RuntimeError(f"Expected snippet not found for {label}: {old!r}")
    return txt.replace(old, new)


def apply_struct_and_behavior_patches(fname: str, txt: str) -> str:
    if fname == "api_data.lua":
        txt = _sub_exact(txt, "r32(man + 0x2a6c0), r32(man + 0x2a6c4)", "r32(man + 0x2a990), r32(man + 0x2a994)", "api_data mod vec")
        txt = _sub_exact(txt, "local on = r8(e + 0xfc)", "local on = r8(e + 0xfd)", "api_data ModEntry disabled")
        txt = _sub_exact(
            txt,
            "local ADDR = { players = 0x2a678, challenges = 0x2a664 }",
            "local ADDR = { players = 0x2a948, challenges = 0x2a934 }",
            "api_data players/challenges",
        )
    elif fname == "api_game.lua":
        txt = _sub_exact(
            txt,
            'gcall("Room", "SetPauseTimer", 0x007ea260, "i", "void")',
            'method("Room", "SetPauseTimer", function(self, ticks)\n  w32(this(self, "SetPauseTimer") + 0x777c, int_arg(ticks, 1, "SetPauseTimer") & 0xffffffff)\nend)',
            "api_game Room:SetPauseTimer inlined",
        )
        txt = _sub_exact(txt, "wrap(\"Sprite\", manager + 0x4b2a8)", "wrap(\"Sprite\", manager + 0x4b578)", "api_game cursor.anm2")
        txt = _sub_exact(
            txt,
            'field("Room", "GetWaterAmount", "SetWaterAmount", 0x7240, "f32")',
            'field("Room", "GetWaterAmount", "SetWaterAmount", 0x7258, "f32")',
            "api_game Room::_waterAmount",
        )
        txt = _sub_exact(
            txt,
            "local first, last = r32(a + 0x6774c), r32(a + 0x67750)",
            "local first, last = r32(a + 0x67e3c), r32(a + 0x67e40)",
            "api_game Game::_erasedEntities",
        )
        txt = _sub_exact(txt, "ri32(player + 0x2ef8) == 0x59", "ri32(player + 0x2f24) == 0x59", "api_game FoundSoul id")
        txt = _sub_exact(txt, "r8(player + 0x2ef0) ~= 0", "r8(player + 0x2f1c) ~= 0", "api_game FoundSoul flag")
        txt = _sub_exact(txt, "ri32(player + 0x13c0)", "ri32(player + 0x13c4)", "api_game _playerType")
        txt = _sub_exact(txt, "ri32(twin + 0x161c)", "ri32(twin + 0x1620)", "api_game twin index 1")
        txt = _sub_exact(txt, "ti < ri32(player + 0x161c)", "ti < ri32(player + 0x1620)", "api_game twin index 2")
    elif fname == "api_player.lua":
        txt = _sub_exact(
            txt,
            'r32(this(self, "GetHeldEntity") + 0x1410)',
            'r32(this(self, "GetHeldEntity") + 0x1414)',
            "api_player _heldEntity",
        )
    elif fname == "api_hooks.lua":
        txt = _sub_exact(
            txt,
            "ptr(Game():GetRoom()) + 0x7310",
            "ptr(Game():GetRoom()) + 0x7328",
            "api_hooks Room TemporaryEffects",
        )
        txt = _sub_exact(
            txt,
            'local p = as("EntityPlayer", self, "Entity_Player::TriggerNewStage")\n    if p then return { p, bool_at(esp + 4) } end',
            'local p = as("EntityPlayer", self, "Entity_Player::TriggerNewStage")\n    if p then return { p, false } end',
            "api_hooks TriggerNewStage 0-arg",
        )
        txt = _sub_exact(txt, "ebp - 0x474", "ebp - 0x478", "api_hooks TearsUp slot")
        txt = _sub_exact(txt, "esi == pa + 0x1470", "esi == pa + 0x1474", "api_hooks DamageUp")
        txt = _sub_exact(txt, "return pa + 0x1470", "return pa + 0x1474", "api_hooks FlatDamage")
    elif fname == "rgon.lua":
        txt = txt.replace("for game v1.9.7.17:", "for game v1.9.7.20:")
    return txt


def stage_rgon_lua(hooks_data: dict) -> None:
    DST_RGON.mkdir(parents=True, exist_ok=True)
    va_map = build_va_reloc_map(hooks_data)
    hex_pat = re.compile(r"0x00[0-9a-fA-F]{6}")
    replaced_total = 0
    copied = 0
    for fname in RGON_LUA_FILES:
        src = UP_RGON / fname
        if not src.exists():
            continue
        txt = src.read_text(encoding="utf-8")
        txt = apply_struct_and_behavior_patches(fname, txt)

        def _sub(m: re.Match) -> str:
            nonlocal replaced_total
            k = m.group(0).lower()
            v = va_map.get(k)
            if v and v != k:
                replaced_total += 1
                return v
            return m.group(0)

        txt = hex_pat.sub(_sub, txt)
        (DST_RGON / fname).write_text(txt, encoding="utf-8")
        copied += 1

    # Emit v1.9.7.20 hook_slots.lua (all active resolved slots + insn_hooks + aliases)
    lines = ["-- generated by prepare_rgon_v19720.py for Repentance+ v1.9.7.20.J514", "return {"]
    active_resolved = [
        h for h in hooks_data.get("resolved", [])
        if int(h["slot"]) not in SKIP_WRAP_SLOTS
    ]
    for h in sorted(active_resolved, key=lambda x: x["slot"]):
        pops = h.get("pops")
        pops_s = "false" if pops is None else hex(int(pops))
        lines.append(f'  ["{h["name"]}"] = {{ {h["slot"]}, {pops_s} }},')
    for h in sorted(hooks_data.get("insn_hooks", []), key=lambda x: x["slot"]):
        lines.append(f'  ["{h["name"]}"] = {{ {h["slot"]}, false }},')
    for alias, target in INSN_HOOK_ALIASES.items():
        lines.append(f'  ["{alias}"] = "{target}",')
    lines.append("}")
    (DST_RGON / "hook_slots.lua").write_text("\n".join(lines) + "\n", encoding="utf-8")
    print(
        f"[rgon] Staged {copied} files + hook_slots.lua "
        f"({len(active_resolved)} fn hooks + {len(hooks_data.get('insn_hooks', []))} insn hooks + "
        f"{len(INSN_HOOK_ALIASES)} aliases, {replaced_total} VA relocs) in {DST_RGON}"
    )


def wrap_lifted_hooks(hooks_data: dict) -> None:
    by_va: dict[int, dict] = {}
    for h in hooks_data.get("resolved", []):
        if int(h["slot"]) in SKIP_WRAP_SLOTS:
            continue
        va = int(h["va"], 16)
        if va in by_va:
            raise RuntimeError(f"Duplicate hook VA 0x{va:08x}: {by_va[va]} vs {h}")
        by_va[va] = h

    wrapped_count = 0
    touched_files = 0
    for tu in sorted(GU_DIR.glob("lifted_*.c")):
        txt = tu.read_text(encoding="utf-8")
        new_txt = txt
        changed = False
        # Find lifted functions defined in this TU
        for m in list(re.finditer(r"^void\s+sub_([0-9a-f]{8})\s*\(\s*CpuState\s*\*restrict\s+s\s*\)\s*\{", txt, re.M)):
            va = int(m.group(1), 16)
            h = by_va.get(va)
            if not h:
                continue
            lifted_decl = f"static void sub_{va:08x}__lifted(CpuState *restrict s) {{"
            if lifted_decl in new_txt:
                continue
            wrapper = WRAP_TEMPLATE % {"va": va, "slot": h["slot"], "what": h["name"]}
            orig_decl = m.group(0)
            new_txt = new_txt.replace(orig_decl, f"{wrapper}\n{lifted_decl}", 1)
            wrapped_count += 1
            changed = True
        if changed:
            tu.write_text(new_txt, encoding="utf-8")
            touched_files += 1
    print(f"[rgon] Wrapped {wrapped_count}/{len(by_va)} RGON hook functions across {touched_files} lifted_*.c TUs")


def apply_insn_hooks(hooks_data: dict) -> None:
    insn_hooks = hooks_data.get("insn_hooks", [])
    if not insn_hooks:
        return
    all_regs = ("EAX", "ECX", "EDX", "EBX", "ESP", "EBP", "ESI", "EDI")
    reg_decl_re = re.compile(r"\buint32_t\s+(E[ABCD]X|E[SD]I|E[BS]P)\b")
    fn_hdr_re = re.compile(r"(?:static\s+)?void\s+(sub_[0-9a-f]{8}(?:__lifted)?)\s*\(")

    # First strip any previously installed LIFT-PATCH insn blocks for idempotency
    strip_re = re.compile(
        r"\s*/\* LIFT-PATCH insn 0x[0-9a-f]{8} slot \d+ begin:.*?/\* LIFT-PATCH insn 0x[0-9a-f]{8} slot \d+ end \*/\r?\n?",
        re.S,
    )

    by_tu: dict[Path, list[dict]] = {}
    tu_texts: dict[Path, str] = {}
    for tu in sorted(GU_DIR.glob("lifted_*.c")):
        txt = tu.read_text(encoding="utf-8")
        cleaned = strip_re.sub("\n", txt)
        if cleaned != txt:
            tu_texts[tu] = cleaned
        for h in insn_hooks:
            iva = int(h["insn_va"], 16)
            marker = f"RECOMP_VA(0x{iva:x}u);"
            if marker in cleaned:
                by_tu.setdefault(tu, []).append(h)
                tu_texts.setdefault(tu, cleaned)

    seen_slots: set[int] = set()
    for tu, hlist in sorted(by_tu.items()):
        txt = tu_texts[tu]
        for h in hlist:
            slot = int(h["slot"])
            iva = int(h["insn_va"], 16)
            what = h["name"]
            cancel_va = int(h["cancel_va"], 16) if h.get("cancel_va") else None
            seen_slots.add(slot)
            marker = f"RECOMP_VA(0x{iva:x}u);"
            cnt = txt.count(marker)
            if cnt != 1:
                raise RuntimeError(f"Expected 1 occurrence of {marker} in {tu.name}, got {cnt}")
            idx = txt.index(marker)
            # Determine enclosing function local register declarations (so we never touch undeclared regs)
            fn_matches = list(fn_hdr_re.finditer(txt, 0, idx))
            if not fn_matches:
                raise RuntimeError(f"Cannot locate enclosing function for {marker} in {tu.name}")
            fn_start = fn_matches[-1].start()
            # Scan first 1600 chars of function body for uint32_t E* declarations
            decl_regs = set(reg_decl_re.findall(txt[fn_start : min(idx, fn_start + 1600)]))
            regs = [r for r in all_regs if r in decl_regs]
            if not regs:
                raise RuntimeError(f"No register locals found in {tu.name} at 0x{iva:08x}")

            after_pos = idx + len(marker)
            lbl = f"L_{iva:08x}: ;"
            rest = txt[after_pos:]
            # Place hook AFTER L_<va>: ; if it immediately follows RECOMP_VA, so branches to L_<va> execute it
            m_lbl = re.match(r"([ \t]*\r?\n[ \t]*" + re.escape(lbl) + r")", rest)
            if m_lbl:
                insert_at = after_pos + m_lbl.end()
            else:
                insert_at = after_pos

            if cancel_va is not None:
                clbl = f"L_{cancel_va:08x}:"
                if clbl not in txt[fn_start:]:
                    raise RuntimeError(f"Cancel label {clbl} missing in {tu.name}")
                targets_c = f"{{ 0x{cancel_va:08x}u, 0u }}"
            else:
                targets_c = "{ 0u }"

            spill_c = " ".join(f"s->{r} = {r};" for r in regs)
            reload_c = " ".join(f"{r} = s->{r};" for r in regs)
            lines = [
                "",
                f"  /* LIFT-PATCH insn 0x{iva:08x} slot {slot} begin: {what} (host_rgon.c isaac_rgon_insn_hook) */",
                "  { extern uint8_t g_rgon_hook_on[];",
                "    extern uint32_t isaac_rgon_insn_hook(int, CpuState *restrict, uint32_t, const uint32_t *);",
                f"    if (g_rgon_hook_on[{slot}]) {{",
                f"      static const uint32_t rgon_to[] = {targets_c};",
                f"      {spill_c}",
                f"      uint32_t rgon_go = isaac_rgon_insn_hook({slot}, s, 0x{iva:08x}u, rgon_to);",
                f"      {reload_c}",
            ]
            if cancel_va is not None:
                lines.append(f"      if (rgon_go == 0x{cancel_va:08x}u) goto L_{cancel_va:08x};")
            else:
                lines.append("      (void)rgon_go;")
            lines.append("    } }")
            lines.append(f"  /* LIFT-PATCH insn 0x{iva:08x} slot {slot} end */")
            block = "\n".join(lines)
            txt = txt[:insert_at] + block + txt[insert_at:]
        tu_texts[tu] = txt

    expected_slots = {int(h["slot"]) for h in insn_hooks}
    if seen_slots != expected_slots:
        raise RuntimeError(f"Installed insn hooks mismatch: got {sorted(seen_slots)}, expected {sorted(expected_slots)}")
    for tu, txt in tu_texts.items():
        tu.write_text(txt, encoding="utf-8")
    print(f"[rgon] Installed {len(insn_hooks)} instruction hooks across {len(by_tu)} lifted_*.c TUs")


def main() -> int:
    hooks_data = json.loads(HOOKS_JSON.read_text(encoding="utf-8"))
    stage_rgon_lua(hooks_data)
    if "--lua-only" not in sys.argv:
        wrap_lifted_hooks(hooks_data)
        apply_insn_hooks(hooks_data)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
