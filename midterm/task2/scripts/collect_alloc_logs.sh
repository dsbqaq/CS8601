#!/usr/bin/env bash
set -euo pipefail

if [[ $# -lt 2 ]]; then
  echo "Usage: $0 <low_frag|high_frag> <tag>"
  echo "Example: $0 low_frag reboot_idle_run1"
  exit 1
fi

FRAG_LEVEL="$1"
TAG="$2"

if [[ "$FRAG_LEVEL" != "low_frag" && "$FRAG_LEVEL" != "high_frag" ]]; then
  echo "Error: first argument must be low_frag or high_frag"
  exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
TASK2_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
OUT_DIR="$TASK2_DIR/raw/$FRAG_LEVEL"
mkdir -p "$OUT_DIR"

TS="$(date +%Y%m%d_%H%M%S)"
OUT_FILE="$OUT_DIR/${TS}_${TAG}.log"

echo "[1/3] Waiting for device..."
adb wait-for-device
adb root >/dev/null 2>&1 || true
adb wait-for-device

echo "[2/3] Start log capture."
echo "Output: $OUT_FILE"
echo "Run your workload now, then press Ctrl+C to stop logging."
echo
echo "Preferred command from assignment: adb shell cat /proc/kmsg | grep CS703 | tee ..."
echo

set +e
adb shell cat /proc/kmsg | grep CS703 | tee "$OUT_FILE"
STATUS=$?
set -e

if [[ $STATUS -ne 0 ]]; then
  echo
  echo "[Fallback] /proc/kmsg capture failed or ended unexpectedly. Trying dmesg -w..."
  set +e
  adb shell dmesg -w | grep CS703 | tee "$OUT_FILE"
  set -e
fi

echo "[3/3] Done. Saved to: $OUT_FILE"
