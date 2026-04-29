#!/usr/bin/env bash
set -euo pipefail

# Build helper for the Task Set 1.2 movable-page fragmentation controller.
#
# Example:
#   ./project_task_set1/scripts/build_movable_frag_ctl_android.sh \
#     ~/haolong_phase1/kernel-android15
#
# Optional:
#   NDK_ROOT=/path/to/android-ndk-rXX ./project_task_set1/scripts/build_movable_frag_ctl_android.sh
#   SRC=... OUT=... ./project_task_set1/scripts/build_movable_frag_ctl_android.sh /path/to/aosp-or-ndk

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SET1_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
SRC="${SRC:-$SET1_DIR/tools/movable_frag_ctl.c}"
OUT="${OUT:-$SET1_DIR/bin/movable_frag_ctl}"
ROOT_ARG="${1:-${NDK_ROOT:-${AOSP_DIR:-}}}"

if [[ -z "$ROOT_ARG" ]]; then
  echo "Usage: $0 /path/to/aosp-or-android-ndk" >&2
  echo "Or set NDK_ROOT=/path/to/android-ndk-rXX" >&2
  exit 2
fi

if [[ ! -f "$SRC" ]]; then
  echo "Source file not found: $SRC" >&2
  exit 1
fi

if [[ -d "$ROOT_ARG/toolchains/llvm/prebuilt/linux-x86_64/bin" ]]; then
  TOOLCHAIN_ROOT="$ROOT_ARG/toolchains/llvm/prebuilt/linux-x86_64/bin"
elif [[ -d "$ROOT_ARG/prebuilts/ndk/current/toolchains/llvm/prebuilt/linux-x86_64/bin" ]]; then
  TOOLCHAIN_ROOT="$ROOT_ARG/prebuilts/ndk/current/toolchains/llvm/prebuilt/linux-x86_64/bin"
elif [[ -d "$ROOT_ARG/prebuilts/clang/host/linux-x86" ]]; then
  TOOLCHAIN_ROOT="$ROOT_ARG/prebuilts/clang/host/linux-x86"
else
  echo "Could not find an Android NDK/toolchain under: $ROOT_ARG" >&2
  echo "Expected one of:" >&2
  echo "  <ndk>/toolchains/llvm/prebuilt/linux-x86_64/bin" >&2
  echo "  <aosp>/prebuilts/ndk/current/toolchains/llvm/prebuilt/linux-x86_64/bin" >&2
  echo "  <aosp>/prebuilts/clang/host/linux-x86" >&2
  exit 1
fi

TOOLCHAIN_BIN="$(
  find "$TOOLCHAIN_ROOT" \
    -type f \
    \( -name 'aarch64-linux-android21-clang' -o -name 'aarch64-linux-android*-clang' \) \
    | sort \
    | head -n 1
)"

if [[ -z "$TOOLCHAIN_BIN" || ! -x "$TOOLCHAIN_BIN" ]]; then
  echo "Could not find an NDK-style aarch64-linux-androidXX-clang wrapper under: $TOOLCHAIN_ROOT" >&2
  echo "The plain kernel clang is not enough for this user-space binary because it lacks Android/Bionic sysroot." >&2
  echo "Install or locate Android NDK, then run with NDK_ROOT=/path/to/android-ndk-rXX or pass that path as the first argument." >&2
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

echo "Built movable_frag_ctl:"
echo "  $OUT"
file "$OUT" || true
