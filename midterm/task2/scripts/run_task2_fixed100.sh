#!/usr/bin/env bash
set -euo pipefail

# Task2 retest driver:
# - fixed capture window (default 100s)
# - reboot, then low_frag, then high_frag
# - repeat for N runs (default 3)
#
# Usage:
#   ./midterm/task2/scripts/run_task2_fixed100.sh
#   WINDOW_SEC=100 RUNS=3 REBOOT_WAIT_SEC=210 ./midterm/task2/scripts/run_task2_fixed100.sh

WINDOW_SEC="${WINDOW_SEC:-100}"
RUNS="${RUNS:-3}"
REBOOT_WAIT_SEC="${REBOOT_WAIT_SEC:-210}"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
TASK2_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
RAW_BASE="$TASK2_DIR/raw_fixed100"
LOW_DIR="$RAW_BASE/low_frag"
HIGH_DIR="$RAW_BASE/high_frag"
mkdir -p "$LOW_DIR" "$HIGH_DIR"

PKGS=(
  "com.sohu.inputmethod.sogou"
  "org.fdroid.fdroid"
  "com.UCMobile"
)

log() {
  printf '[%s] %s\n' "$(date '+%H:%M:%S')" "$*"
}

ensure_adb_root() {
  adb wait-for-device
  adb root >/dev/null 2>&1 || true
  adb wait-for-device
}

run_measure_workload() {
  # ~90s baseline + monkey overhead.
  for i in $(seq 1 5); do
    for p in "${PKGS[@]}"; do
      adb shell monkey -p "$p" -c android.intent.category.LAUNCHER 1 >/dev/null 2>&1 || true
      sleep 6
    done
  done
}

run_high_prefrag() {
  # Stronger stress phase to build fragmentation before high_frag measurement.
  for i in $(seq 1 12); do
    for p in "${PKGS[@]}"; do
      adb shell monkey -p "$p" -c android.intent.category.LAUNCHER 1 >/dev/null 2>&1 || true
      sleep 8
    done
  done
}

capture_phase_fixed_window() {
  local level="$1"   # low_frag | high_frag
  local run_tag="$2"
  local out_dir="$3"
  local out_file="$out_dir/$(date +%Y%m%d_%H%M%S)_${run_tag}.log"

  ensure_adb_root
  # Clear current kernel ring buffer so this run captures only new messages.
  adb shell dmesg -c >/dev/null 2>&1 || true

  log "[$level] Capture window started: ${WINDOW_SEC}s"
  log "[$level] Output file: $out_file"

  run_measure_workload &
  local workload_pid=$!

  sleep "$WINDOW_SEC"

  # Keep fixed window strict: stop workload if still running.
  kill "$workload_pid" >/dev/null 2>&1 || true
  wait "$workload_pid" 2>/dev/null || true

  # Dump only CS703 lines from this window.
  adb shell "dmesg | grep CS703" > "$out_file" || true

  local line_count
  line_count="$(wc -l < "$out_file" | tr -d ' ')"
  log "[$level] Captured lines: $line_count"
}

for r in $(seq 1 "$RUNS"); do
  log "===== Run ${r}/${RUNS}: reboot -> low_frag -> high_frag ====="

  log "Rebooting device..."
  adb reboot
  sleep "$REBOOT_WAIT_SEC"
  ensure_adb_root
  adb shell id | head -n 1 || true

  capture_phase_fixed_window "low_frag" "low_fixed100_run${r}" "$LOW_DIR"

  log "[high_frag] Running pre-fragmentation stress..."
  run_high_prefrag

  capture_phase_fixed_window "high_frag" "high_fixed100_run${r}" "$HIGH_DIR"
done

log "All done."
log "Low logs:  $LOW_DIR"
log "High logs: $HIGH_DIR"
