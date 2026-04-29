#!/usr/bin/env bash
set -euo pipefail

# Build helper for Task3 mem_pressure_hog on an Ubuntu/AOSP host.
#
# Example:
#   ./midterm/task3/scripts/build_mem_pressure_hog_android.sh \
#     ~/haolong_phase1/kernel-android15/aosp

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
TASK3_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
SRC="${SRC:-$SCRIPT_DIR/mem_pressure_hog.c}"
OUT="${OUT:-$TASK3_DIR/bin/mem_pressure_hog}"
AOSP_DIR="${1:-${AOSP_DIR:-}}"

if [[ -z "$AOSP_DIR" ]]; then
  echo "Usage: $0 /path/to/aosp" >&2
  exit 2
fi

if [[ ! -f "$SRC" ]]; then
  echo "Source file not found: $SRC" >&2
  exit 1
fi

TOOLCHAIN_BIN="$(
  find "$AOSP_DIR/prebuilts/clang/host/linux-x86" \
    -type f \
    \( -name 'aarch64-linux-android21-clang' -o -name 'aarch64-linux-android*-clang' \) \
    | sort \
    | tail -n 1
)"

if [[ -z "$TOOLCHAIN_BIN" || ! -x "$TOOLCHAIN_BIN" ]]; then
  echo "Could not find Android cross-clang under: $AOSP_DIR/prebuilts/clang/host/linux-x86" >&2
  exit 1
fi

mkdir -p "$(dirname "$OUT")"

"$TOOLCHAIN_BIN" \
  -O2 \
  -Wall \
  -Wextra \
  -fPIE \
  -pie \
  "$SRC" \
  -o "$OUT"

echo "Built mem_pressure_hog:"
echo "  $OUT"
file "$OUT" || true
