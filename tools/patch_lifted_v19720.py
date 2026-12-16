"""Apply v1.9.7.20.J514 fixes to generated C before compilation."""

from pathlib import Path


FUNCTION = "void sub_006c1f20(CpuState *restrict s) {"
LAYER_PATH = "L_006c2634: ;\n"
NEXT_LAYER = "L_006c270d: ;\n"
LOG_DECL = 'extern void isaac_log(const char *fmt, ...);\n'
FIX = """\
  /* A missing sprite sheet can leave the base path empty. The variant
     builder strips a four-byte extension whenever either modifier is set.
     The temporary path is stored inline for lengths below four, so the
     invalid layer can take the loop's existing continuation directly. */
  {
    const uint32_t path_length = MEMR32(EBP - 0x34u);
    const uint32_t prefix_length = MEMR32(EBP - 0x64u);
    const uint32_t suffix_length = MEMR32(EBP - 0x7cu);
    if (path_length < 4u && (prefix_length || suffix_length)) {
      const uint32_t entity = MEMR32(EBP - 0xc8u);
      isaac_log("[isaac][sprites] skipping variant for entity %u.%u.%u layer %u: "
                "sheet=0x%08x path length=%u prefix length=%u suffix length=%u",
                MEMR32(entity + 0x28u), MEMR32(entity + 0x2cu), MEMR32(entity + 0x30u),
                MEMR32(EBP - 0xb4u), MEMR32(EDI), path_length, prefix_length, suffix_length);
      /* Match the original loop state for a layer without a variant. */
      MEMW32(EDI + 0x8cu, MEMR32(EDI + 0x8cu) & ~0x10u);
      MEMW8(EBP - 4u, 4u);
      goto L_006c270d;
    }
  }
"""


def patch_sprite_paths(lift_dir: Path) -> None:
    function_marker = FUNCTION.encode("ascii")
    matches = [path for path in sorted(lift_dir.glob("lifted_*.c"))
               if function_marker in path.read_bytes()]
    if len(matches) != 1:
        raise RuntimeError(f"Expected one J514 sprite-layer routine in {lift_dir}, found {len(matches)}")

    source = matches[0]
    text = source.read_text(encoding="utf-8")
    start = text.index(FUNCTION)
    end = text.index("\n}", start)
    body = text[start:end]
    if body.count(LAYER_PATH) != 1 or body.count(NEXT_LAYER) != 1:
        raise RuntimeError(f"Unexpected J514 sprite-layer layout in {source}")
    if LAYER_PATH + FIX in body:
        if LOG_DECL not in text:
            raise RuntimeError(f"Missing log declaration in patched file {source}")
        return

    call = "  sub_006c0c20(s); if (recomp_jmp_pending) recomp_run_pending(s);"
    if body.count(call) != 1 or not body.index(LAYER_PATH) < body.index(call) < body.index(NEXT_LAYER):
        raise RuntimeError(f"Expected the J514 sprite-path call between the layer labels in {source}")
    text = text[:start] + body.replace(LAYER_PATH, LAYER_PATH + FIX, 1) + text[end:]
    if LOG_DECL not in text:
        first_line, rest = text.split("\n", 1)
        text = first_line + "\n" + LOG_DECL + rest
    source.write_text(text, encoding="utf-8", newline="\n")
    print(f"[lift] Applied J514 sprite-path fix to {source.name}", flush=True)


def patch_game_language(lift_dir: Path) -> None:
    function = "void sub_0096a380(CpuState *restrict s) {"
    locations = ("96a38a", "96a3ad", "96a3bb", "96a3c8", "96a3e8", "96a3f6")
    # J514 selects English (0) in both resource maps at boot. Preserve the
    # original map lookups and only substitute the requested language ID.
    selector = (
        '\n  const char *locale = getenv("ISAAC_GAME_LANGUAGE");\n'
        "  const uint32_t language = locale && locale[0] == 'z' && locale[1] == 'h' && locale[2] == 0 ? 13u : 0u;"
    )
    matches = [path for path in sorted(lift_dir.glob("lifted_*.c"))
               if function.encode("ascii") in path.read_bytes()]
    if len(matches) != 1:
        raise RuntimeError(f"Expected one J514 language selector in {lift_dir}, found {len(matches)}")
    source = matches[0]
    text = source.read_text(encoding="utf-8")
    start = text.index(function)
    end = text.index("\n}", start)
    body = text[start:end]
    if selector in body:
        return
    for location in locations:
        marker = f"RECOMP_VA(0x{location}u);"
        if body.count(marker) != 1:
            raise RuntimeError(f"Unexpected J514 language selector at 0x{location}")
        begin = body.index(marker)
        stop = body.index("\n  RECOMP_VA", begin)
        instruction = body[begin:stop]
        if "((uint32_t)0x0u)" not in instruction:
            raise RuntimeError(f"Expected English default at 0x{location}")
        body = body[:begin] + instruction.replace("((uint32_t)0x0u)", "language") + body[stop:]
    body = body.replace(function, function + selector, 1)
    text = text[:start] + body + text[end:]
    if "#include <stdlib.h>" not in text:
        text = "#include <stdlib.h>\n" + text
    source.write_text(text, encoding="utf-8", newline="\n")
    print(f"[lift] Applied J514 language selection to {source.name}", flush=True)


def patch_rgon_forward_decls(lift_dir: Path) -> None:
    """Ensure every injected sub_XXXXXXXX__lifted wrapper has a preceding C11 prototype."""
    import re
    pat = re.compile(
        r"(?<!__lifted\(CpuState \*restrict s\);\n\n)"
        r"void (sub_[0-9a-f]{8})\(CpuState \*restrict s\) \{\n"
        r"  /\* LIFT-PATCH wrap 0x[0-9a-f]{8}: REPENTOGON-layer hook"
    )
    fixed_files = 0
    fixed_wraps = 0
    for path in sorted(lift_dir.glob("lifted_*.c")):
        text = path.read_text(encoding="utf-8")
        if "REPENTOGON-layer hook" not in text:
            continue
        def _repl(m: re.Match[str]) -> str:
            nonlocal fixed_wraps
            fixed_wraps += 1
            fn = m.group(1)
            return f"static void {fn}__lifted(CpuState *restrict s);\n\n" + m.group(0)
        new_text = pat.sub(_repl, text)
        if new_text != text:
            path.write_text(new_text, encoding="utf-8", newline="\n")
            fixed_files += 1
    if fixed_files:
        print(f"[lift] Added {fixed_wraps} C11 forward decl(s) across {fixed_files} lifted TU(s)", flush=True)


def patch_lua_getclass(lift_dir: Path) -> None:
    marker = "LIFT-PATCH wrap 0x00865e70:"
    target = "void sub_00865e70(CpuState *restrict s) {"
    wrapper = """\
static void sub_00865e70__lifted(CpuState *restrict s);

void sub_00865e70(CpuState *restrict s) {
  /* LIFT-PATCH wrap 0x00865e70: luabridge's class check, natively when it passes (host_lua.c) */
  extern int isaac_lua_getclass(CpuState *restrict);
  extern void isaac_lua_getclass_verify(const CpuState *);
  RECOMP_VA(0x865e70u);
  if (g_reentry_eip) { sub_00865e70__lifted(s); return; }
  const int r = isaac_lua_getclass(s);
  if (r == 1) return;
  sub_00865e70__lifted(s);
  if (r == 2) { if (recomp_jmp_pending) recomp_run_pending(s); isaac_lua_getclass_verify(s); }
}

static void sub_00865e70__lifted(CpuState *restrict s) {"""
    matches = [path for path in sorted(lift_dir.glob("lifted_*.c"))
               if target.encode("ascii") in path.read_bytes()]
    if not matches:
        raise RuntimeError(f"Expected sub_00865e70 in {lift_dir}, found none")
    source = matches[0]
    text = source.read_text(encoding="utf-8")
    if marker in text:
        return
    if text.count(target) != 1:
        raise RuntimeError(f"Unexpected sub_00865e70 occurrences in {source}")
    text = text.replace(target, wrapper, 1)
    source.write_text(text, encoding="utf-8", newline="\n")
    print(f"[lift] Applied J514 isaac_lua_getclass wrapper to {source.name}", flush=True)


def patch_zh_localization_j514(lift_dir: Path) -> None:
    """Apply J514 Simplified Chinese UI typography, minimap time font & IID patches cleanly."""
    import re

    # 1. Minimap time label font fix (0x009a67b8: use lanapixel font when ISAAC_GAME_LANGUAGE=zh)
    for path in sorted(lift_dir.glob("lifted_*.c")):
        txt = path.read_text(encoding="utf-8")
        if "RECOMP_VA(0x9a67b8u);" in txt:
            marker_mm = "/* LIFT-PATCH 0x009a67b8: zh minimap time label font */"
            if marker_mm not in txt:
                old_mm = "  RECOMP_VA(0x9a67b8u);\n  ubf00_1 = (uint8_t)(!ZF);"
                new_mm = (
                    "  RECOMP_VA(0x9a67b8u);\n"
                    f"  {marker_mm}\n"
                    "  { extern int isaac_is_zh_lang(void); ubf00_1 = (uint8_t)(!ZF && !isaac_is_zh_lang()); }"
                )
                if old_mm not in txt:
                    raise RuntimeError(f"Expected minimap patch pattern not found in {path.name}")
                path.write_text(txt.replace(old_mm, new_mm, 1), encoding="utf-8", newline="\n")
                print(f"[lift] Applied J514 minimap time label ZH font fix to {path.name}", flush=True)
            break

    # 2. Internal Item Descriptions UTF-8 glyph lookup (0x00a09339) + CJK line wrap (0x00a09c2c)
    for path in sorted(lift_dir.glob("lifted_*.c")):
        txt = path.read_text(encoding="utf-8")
        if "RECOMP_VA(0xa09339u);" not in txt:
            continue
        changed = False
        marker_g = "/* LIFT-PATCH 0x00a09339: zh IID UTF-8 glyph decode */"
        if marker_g not in txt:
            pat_g = re.compile(
                r"(RECOMP_VA\(0xa09339u\);[\s\S]{0,600}?s->EIP = EIP;\n)"
                r"(  sub_00417760\(s\); if \(recomp_jmp_pending\) recomp_run_pending\(s\);)"
            )
            new_txt, ng = pat_g.subn(
                rf"\1  {marker_g}\n"
                r"  { extern void isaac_zh_iid_pre_glyph(CpuState *restrict); isaac_zh_iid_pre_glyph(s); }\n"
                r"\2",
                txt,
                count=1,
            )
            if ng != 1:
                raise RuntimeError(f"Expected 1 IID glyph hook site in {path.name}, matched {ng}")
            txt = new_txt
            changed = True

        marker_b = "/* LIFT-PATCH 0x00a09c2c: zh IID CJK line break */"
        if marker_b not in txt:
            old_b = "  RECOMP_VA(0xa09c2cu);\n  ubf00_1 = (uint8_t)(!ZF);"
            new_b = (
                "  RECOMP_VA(0xa09c2cu);\n"
                f"  {marker_b}\n"
                "  { extern int isaac_zh_iid_can_break(void); ubf00_1 = (uint8_t)(!ZF && !isaac_zh_iid_can_break()); }"
            )
            if old_b not in txt:
                raise RuntimeError(f"Expected IID line-break site 0x00a09c2c in {path.name}")
            txt = txt.replace(old_b, new_b, 1)
            changed = True

        if changed:
            path.write_text(txt, encoding="utf-8", newline="\n")
            print(f"[lift] Applied J514 IID UTF-8 & CJK line-break fixes to {path.name}", flush=True)
        break

    # 3. Internal Item Descriptions stat labels (0x00856e30) + heal/heart phrases (0x00858c10)
    for path in sorted(lift_dir.glob("lifted_*.c")):
        txt = path.read_text(encoding="utf-8")
        if "void sub_00856e30(CpuState *restrict s) {" not in txt:
            continue
        changed = False
        marker_stat = "/* LIFT-PATCH wrap 0x00856e30: zh IID stat label */"
        if marker_stat not in txt:
            target_s = "void sub_00856e30(CpuState *restrict s) {"
            wrap_s = (
                "static void sub_00856e30__lifted(CpuState *restrict s);\n\n"
                "void sub_00856e30(CpuState *restrict s) {\n"
                f"  {marker_stat}\n"
                "  extern void isaac_zh_iid_rewrite_stat_label(CpuState *restrict);\n"
                "  RECOMP_VA(0x856e30u);\n"
                "  if (!g_reentry_eip) isaac_zh_iid_rewrite_stat_label(s);\n"
                "  sub_00856e30__lifted(s);\n"
                "}\n\n"
                "static void sub_00856e30__lifted(CpuState *restrict s) {"
            )
            if txt.count(target_s) != 1:
                raise RuntimeError(f"Expected 1 sub_00856e30 in {path.name}")
            txt = txt.replace(target_s, wrap_s, 1)
            changed = True

        marker_heal = "/* LIFT-PATCH 0x00858c10: zh IID heal/pickup phrases */"
        if marker_heal not in txt:
            m_start = re.search(r"^void sub_00858c10\(CpuState \*restrict s\) \{", txt, re.M)
            if not m_start:
                raise RuntimeError(f"Expected sub_00858c10 in {path.name}")
            s_idx = m_start.start()
            e_idx = txt.find("\n}\n", s_idx)
            if e_idx < 0:
                e_idx = len(txt)
            body = txt[s_idx:e_idx]
            body = marker_heal + "\n" + body
            body = body.replace(
                "  sub_0049dfa0(s);",
                "  { extern void isaac_zh_iid_fix_str2(CpuState *restrict); isaac_zh_iid_fix_str2(s); }\n  sub_0049dfa0(s);",
            )
            body = body.replace(
                "  sub_0040e1d0(s);",
                "  { extern void isaac_zh_iid_fix_str2(CpuState *restrict); isaac_zh_iid_fix_str2(s); }\n  sub_0040e1d0(s);",
            )
            body = body.replace(
                "  sub_006584a0(s);",
                "  { extern void isaac_zh_iid_fix_str3(CpuState *restrict); isaac_zh_iid_fix_str3(s); }\n  sub_006584a0(s);",
            )
            body = body.replace(
                "  sub_00612e30(s);",
                "  { extern void isaac_zh_iid_fix_cstr1(CpuState *restrict); isaac_zh_iid_fix_cstr1(s); }\n  sub_00612e30(s);",
            )
            txt = txt[:s_idx] + body + txt[e_idx:]
            changed = True

        if changed:
            path.write_text(txt, encoding="utf-8", newline="\n")
            print(f"[lift] Applied J514 IID stat/heal ZH patches to {path.name}", flush=True)
        break


def patch_hud_safe_area_j514(lift_dir: Path) -> None:
    """Shift corner HUD & Minimap panels inside safe areas (zero black bars) and track active menus."""
    fn_target = "void sub_009bf9f0(CpuState *restrict s) {"
    matches = [path for path in sorted(lift_dir.glob("lifted_*.c"))
               if fn_target.encode("ascii") in path.read_bytes()]
    if len(matches) != 1:
        raise RuntimeError(f"Expected 1 sub_009bf9f0 in {lift_dir}, found {len(matches)}")
    source = matches[0]
    txt = source.read_text(encoding="utf-8")
    changed = False

    marker_hud = "/* LIFT-PATCH wrap 0x009bf9f0: safe-area HUD panel offsets */"
    if marker_hud not in txt:
        if txt.count(fn_target) != 1:
            raise RuntimeError(f"Unexpected sub_009bf9f0 occurrences in {source.name}")
        wrapper = (
            "static void sub_009bf9f0__lifted(CpuState *restrict s);\n\n"
            "void sub_009bf9f0(CpuState *restrict s) {\n"
            f"  {marker_hud}\n"
            "  extern void isaac_hud_apply_corner_shifts(CpuState *restrict, uint32_t);\n"
            "  RECOMP_VA(0x9bf9f0u);\n"
            "  if (g_reentry_eip) { sub_009bf9f0__lifted(s); return; }\n"
            "  const uint32_t hud_va = s->ECX;\n"
            "  sub_009bf9f0__lifted(s);\n"
            "  isaac_hud_apply_corner_shifts(s, hud_va);\n"
            "}\n\n"
            "static void sub_009bf9f0__lifted(CpuState *restrict s) {"
        )
        txt = txt.replace(fn_target, wrapper, 1)
        changed = True

    replacements = [
        (
            "/* LIFT-PATCH 0x009a5c46: minimap safe-area shift */",
            "  RECOMP_VA(0x9a5c3eu);\n"
            "  recomp_wr32(&s->ZMM1[0], recomp_fmul_f32(recomp_rd32(&s->ZMM1[0]), MEMR32(0xbcffdcu)));\n"
            "  RECOMP_VA(0x9a5c46u);",
            "  RECOMP_VA(0x9a5c3eu);\n"
            "  recomp_wr32(&s->ZMM1[0], recomp_fmul_f32(recomp_rd32(&s->ZMM1[0]), MEMR32(0xbcffdcu)));\n"
            "  /* LIFT-PATCH 0x009a5c46: minimap safe-area shift */\n"
            "  { extern uint32_t isaac_hud_minimap_add_x_bits(uint32_t); extern uint32_t isaac_hud_minimap_add_y_bits(uint32_t); recomp_wr32(&s->ZMM2[0], isaac_hud_minimap_add_x_bits(recomp_rd32(&s->ZMM2[0]))); recomp_wr32(&s->ZMM1[0], isaac_hud_minimap_add_y_bits(recomp_rd32(&s->ZMM1[0]))); }\n"
            "  RECOMP_VA(0x9a5c46u);",
        ),
        (
            "/* LIFT-PATCH 0x009a69be: expanded minimap label safe-area X */",
            "  RECOMP_VA(0x9a69beu);\n"
            "  recomp_wr32(&s->ZMM3[0], recomp_fadd_f32(recomp_rd32(&s->ZMM3[0]), recomp_rd32(&s->ZMM1[0])));",
            "  /* LIFT-PATCH 0x009a69be: expanded minimap label safe-area X */\n"
            "  { extern uint32_t isaac_hud_minimap_add_x_bits(uint32_t); recomp_wr32(&s->ZMM1[0], isaac_hud_minimap_add_x_bits(recomp_rd32(&s->ZMM1[0]))); recomp_wr32(&s->ZMM0[0], isaac_hud_minimap_add_x_bits(recomp_rd32(&s->ZMM0[0]))); }\n"
            "  RECOMP_VA(0x9a69beu);\n"
            "  recomp_wr32(&s->ZMM3[0], recomp_fadd_f32(recomp_rd32(&s->ZMM3[0]), recomp_rd32(&s->ZMM1[0])));",
        ),
        (
            "/* LIFT-PATCH 0x009a67ec: expanded minimap label safe-area Y */",
            "  RECOMP_VA(0x9a67e4u);\n"
            "  recomp_wr32(&s->ZMM0[0], recomp_fmul_f32(recomp_rd32(&s->ZMM0[0]), MEMR32(0xbd0004u)));\n"
            "  RECOMP_VA(0x9a67ecu);",
            "  RECOMP_VA(0x9a67e4u);\n"
            "  recomp_wr32(&s->ZMM0[0], recomp_fmul_f32(recomp_rd32(&s->ZMM0[0]), MEMR32(0xbd0004u)));\n"
            "  /* LIFT-PATCH 0x009a67ec: expanded minimap label safe-area Y */\n"
            "  { extern uint32_t isaac_hud_minimap_add_y_bits(uint32_t); recomp_wr32(&s->ZMM0[0], isaac_hud_minimap_add_y_bits(recomp_rd32(&s->ZMM0[0]))); }\n"
            "  RECOMP_VA(0x9a67ecu);",
        ),
        (
            "/* LIFT-PATCH 0x009bb789: hud minimap frame safe-area shift */",
            "  RECOMP_VA(0x9bb781u);\n"
            "  recomp_wr32(&s->ZMM2[0], recomp_fmul_f32(recomp_rd32(&s->ZMM2[0]), MEMR32(0xbcfa90u)));\n"
            "  RECOMP_VA(0x9bb789u);",
            "  RECOMP_VA(0x9bb781u);\n"
            "  recomp_wr32(&s->ZMM2[0], recomp_fmul_f32(recomp_rd32(&s->ZMM2[0]), MEMR32(0xbcfa90u)));\n"
            "  /* LIFT-PATCH 0x009bb789: hud minimap frame safe-area shift */\n"
            "  { extern uint32_t isaac_hud_minimap_add_x_bits(uint32_t); extern uint32_t isaac_hud_minimap_add_y_bits(uint32_t); recomp_wr32(&s->ZMM2[0], isaac_hud_minimap_add_x_bits(recomp_rd32(&s->ZMM2[0]))); recomp_wr32(&s->ZMM3[0], isaac_hud_minimap_add_y_bits(recomp_rd32(&s->ZMM3[0]))); }\n"
            "  RECOMP_VA(0x9bb789u);",
        ),
        (
            "/* LIFT-PATCH 0x009a153a: menu frame state tracker */",
            "  EAX = uba00_4;\n"
            "  RECOMP_VA(0x9a153au);",
            "  EAX = uba00_4;\n"
            "  /* LIFT-PATCH 0x009a153a: menu frame state tracker */\n"
            "  { extern void isaac_note_menu_frame(uint32_t); isaac_note_menu_frame(EAX); }\n"
            "  RECOMP_VA(0x9a153au);",
        ),
    ]
    for marker, old, new in replacements:
        if marker in txt:
            continue
        if txt.count(old) != 1:
            raise RuntimeError(f"Expected 1 occurrence for {marker} in {source.name}, got {txt.count(old)}")
        txt = txt.replace(old, new, 1)
        changed = True

    if changed:
        source.write_text(txt, encoding="utf-8", newline="\n")
        print(f"[lift] Applied J514 safe-area HUD & menu tracking patches to {source.name}", flush=True)


def patch_skip_archive_verify_j514(lift_dir: Path) -> None:
    """Skip J514 1.5 GiB per-entry archive checksum pass on mount unless ISAAC_ARCHIVE_VERIFY=1."""
    fn_target = "void sub_00a315d0(CpuState *restrict s) {"
    matches = [path for path in sorted(lift_dir.glob("lifted_*.c"))
               if fn_target.encode("ascii") in path.read_bytes()]
    if len(matches) != 1:
        raise RuntimeError(f"Expected 1 sub_00a315d0 in {lift_dir}, found {len(matches)}")
    source = matches[0]
    txt = source.read_text(encoding="utf-8")
    marker = "/* LIFT-PATCH 0x00a318ee: skip 1.5 GiB archive verify unless ISAAC_ARCHIVE_VERIFY=1 */"
    if marker in txt:
        return
    old = (
        "L_00a318ee: ;\n"
        "  RECOMP_VA(0xa318eeu);"
    )
    new = (
        "L_00a318ee: ;\n"
        f"  {marker}\n"
        "  { extern int isaac_archive_verify_on(void); if (!isaac_archive_verify_on()) { EDI = MEMR32((uint32_t)(EBP + ((uint32_t)0xfffff194u))); goto L_00a319e1; } }\n"
        "  RECOMP_VA(0xa318eeu);"
    )
    if txt.count(old) != 1:
        raise RuntimeError(f"Expected 1 L_00a318ee target in {source.name}, got {txt.count(old)}")
    txt = txt.replace(old, new, 1)
    source.write_text(txt, encoding="utf-8", newline="\n")
    print(f"[lift] Applied J514 archive verify skip patch to {source.name}", flush=True)


if __name__ == "__main__":
    gu_dir = Path(__file__).resolve().parents[1] / "work" / "v19720" / "lift" / "gu"
    patch_rgon_forward_decls(gu_dir)
    patch_sprite_paths(gu_dir)
    patch_game_language(gu_dir)
    patch_lua_getclass(gu_dir)
    patch_zh_localization_j514(gu_dir)
    patch_hud_safe_area_j514(gu_dir)
    patch_skip_archive_verify_j514(gu_dir)
