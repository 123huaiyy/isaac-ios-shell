#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT_BIN="${TMPDIR:-/tmp}/isaac_autocompat_tests"

echo "[test] Compiling IsaacAutoCompat host unit tests with swiftc..."
swiftc -O \
    -parse-as-library \
    "$ROOT_DIR/native/compat/IsaacAutoCompat.swift" \
    "$ROOT_DIR/tests/IsaacAutoCompatTests.swift" \
    -o "$OUT_BIN"

echo "[test] Running IsaacAutoCompatTestRunner..."
"$OUT_BIN"
