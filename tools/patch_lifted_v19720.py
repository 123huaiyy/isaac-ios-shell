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
