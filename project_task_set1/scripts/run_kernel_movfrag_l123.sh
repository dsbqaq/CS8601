#!/usr/bin/env bash
set -euo pipefail

# Run kernel-assisted movable fragmentation control for L1/L2/L3.
#
# Each level starts from a fresh reboot:
#   reboot -> adb root -> mount debugfs -> reset movfrag -> run controller
#   -> pull csv/log/status/buddyinfo
#
# Usage:
#   ./project_task_set1/scripts/run_kernel_movfrag_l123.sh
#   RUNS=3 HOLD_SEC=45 ./project_task_set1/scripts/run_kernel_movfrag_l123.sh
#   TARGET_L1=10 TARGET_L2=25 TARGET_L3=45 ./project_task_set1/scripts/run_kernel_movfrag_l123.sh

RUNS="${RUNS:-1}"
LEVELS="${LEVELS:-L1 L2 L3}"
REBOOT_WAIT_SEC="${REBOOT_WAIT_SEC:-75}"
ROOT_WAIT_SEC="${ROOT_WAIT_SEC:-2}"
HOLD_SEC="${HOLD_SEC:-30}"
STATUS_SEC="${STATUS_SEC:-5}"
TOLERANCE="${TOLERANCE:-2}"
ORDER="${ORDER:-9}"
MAX_ITERS="${MAX_ITERS:-80}"

TARGET_L1="${TARGET_L1:-10}"
TARGET_L2="${TARGET_L2:-25}"
TARGET_L3="${TARGET_L3:-45}"

KERNEL_CONTROL="${KERNEL_CONTROL:-/sys/kernel/debug/movfrag/control}"
KERNEL_STATUS="${KERNEL_STATUS:-/sys/kernel/debug/movfrag/status}"
KERNEL_KEEP_PAGES="${KERNEL_KEEP_PAGES:-1}"
KERNEL_BATCH_BLOCKS="${KERNEL_BATCH_BLOCKS:-8}"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SET1_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
TOOL_HOST="${TOOL_HOST:-$SET1_DIR/bin/movable_frag_ctl}"
TOOL_REMOTE="${TOOL_REMOTE:-/data/local/tmp/movable_frag_ctl}"
RAW_BASE="${RAW_BASE:-$SET1_DIR/raw_movable_frag_ctl/kernel_l123}"
RUN_TAG="${RUN_TAG:-$(date +%Y%m%d_%H%M%S)}"
OUT_DIR="$RAW_BASE/$RUN_TAG"

mkdir -p "$OUT_DIR"

log() {
  printf '[%s] %s\n' "$(date '+%H:%M:%S')" "$*"
}

target_for_level() {
  case "$1" in
    L1) printf '%s\n' "$TARGET_L1" ;;
    L2) printf '%s\n' "$TARGET_L2" ;;
    L3) printf '%s\n' "$TARGET_L3" ;;
    *) echo "Unknown level: $1" >&2; exit 2 ;;
  esac
}

ensure_adb() {
  if ! command -v adb >/dev/null 2>&1; then
    echo "adb not found in PATH." >&2
    exit 1
  fi
  if [[ ! -x "$TOOL_HOST" ]]; then
    echo "movable_frag_ctl binary not found or not executable: $TOOL_HOST" >&2
    echo "Build/pull the new binary first; it must support --kernel-control." >&2
    exit 1
  fi
}

root_and_prepare() {
  adb wait-for-device
  adb root >/dev/null 2>&1 || true
  adb wait-for-device
  sleep "$ROOT_WAIT_SEC"

  adb shell 'mount -t debugfs none /sys/kernel/debug 2>/dev/null || true' >/dev/null 2>&1 || true
  if ! adb shell "[ -e '$KERNEL_CONTROL' ]" >/dev/null 2>&1; then
    echo "Kernel control path not found: $KERNEL_CONTROL" >&2
    echo "Check that the phone is running the kernel with movfrag_debugfs.c." >&2
    exit 1
  fi

  adb push "$TOOL_HOST" "$TOOL_REMOTE" >/dev/null
  adb shell "chmod 755 '$TOOL_REMOTE'" >/dev/null
  if ! adb shell "'$TOOL_REMOTE' --help 2>&1 | grep -q -- --kernel-control" >/dev/null 2>&1; then
    echo "Remote movable_frag_ctl does not support --kernel-control." >&2
    echo "Rebuild the updated project_task_set1/tools/movable_frag_ctl.c." >&2
    exit 1
  fi

  adb shell "echo reset > '$KERNEL_CONTROL'" >/dev/null
}

snapshot() {
  local prefix="$1"
  adb shell cat /proc/buddyinfo > "${prefix}_buddyinfo.txt" || true
  adb shell 'grep -E "MemTotal|MemFree|MemAvailable|AnonPages|Unevictable|CmaFree" /proc/meminfo' > "${prefix}_meminfo.txt" || true
  adb shell cat "$KERNEL_STATUS" > "${prefix}_movfrag_status.txt" || true
}

run_one() {
  local level="$1"
  local run_idx="$2"
  local target level_dir base remote_csv local_csv local_log

  target="$(target_for_level "$level")"
  level_dir="$OUT_DIR/$level"
  mkdir -p "$level_dir"
  base="${RUN_TAG}_${level}_run${run_idx}_target${target}"
  remote_csv="/data/local/tmp/${base}.csv"
  local_csv="$level_dir/${base}.csv"
  local_log="$level_dir/${base}.log"

  log "===== ${level} run ${run_idx}/${RUNS}: reboot -> target ${target} ====="
  adb reboot >/dev/null 2>&1 || true
  sleep "$REBOOT_WAIT_SEC"
  root_and_prepare

  snapshot "$level_dir/${base}_before"
  adb shell "rm -f '$remote_csv'" >/dev/null 2>&1 || true

  log "Running movable_frag_ctl for ${level} target=${target}"
  set +e
  adb shell "'$TOOL_REMOTE' \
    --kernel-control '$KERNEL_CONTROL' \
    --target-score '$target' \
    --tolerance '$TOLERANCE' \
    --order '$ORDER' \
    --kernel-keep-pages '$KERNEL_KEEP_PAGES' \
    --kernel-batch-blocks '$KERNEL_BATCH_BLOCKS' \
    --hold-sec '$HOLD_SEC' \
    --status-sec '$STATUS_SEC' \
    --max-iters '$MAX_ITERS' \
    --csv '$remote_csv'" 2>&1 | tee "$local_log"
  local rc=${PIPESTATUS[0]}
  set -e

  snapshot "$level_dir/${base}_after"
  adb pull "$remote_csv" "$local_csv" >/dev/null
  adb shell "rm -f '$remote_csv'" >/dev/null 2>&1 || true

  if (( rc != 0 )); then
    echo "movable_frag_ctl failed for ${level} run ${run_idx}; see $local_log" >&2
    exit "$rc"
  fi

  log "Saved CSV: $local_csv"
  log "Saved log: $local_log"
}

summarize() {
  python3 - "$OUT_DIR" <<'PY'
from __future__ import annotations

import csv
import statistics
import sys
from pathlib import Path

root = Path(sys.argv[1])
rows = []

def first(values):
    return values[0] if values else ""

def last(values):
    return values[-1] if values else ""

def fmt(value):
    return "" if value == "" else f"{float(value):.2f}"

for csv_path in sorted(root.glob("L*/*.csv")):
    level = csv_path.parent.name
    data = list(csv.DictReader(csv_path.open()))
    if not data:
        continue
    hold = [float(r["score"]) for r in data if r["phase"] == "hold"]
    initial = [float(r["score"]) for r in data if r["phase"] == "initial"]
    released = [float(r["score"]) for r in data if r["phase"] == "released"]
    raise_rows = [r for r in data if r["phase"] == "raise_kernel"]
    rows.append({
        "level": level,
        "csv": str(csv_path),
        "initial_score": first(initial),
        "hold_mean": statistics.mean(hold) if hold else "",
        "hold_std": statistics.pstdev(hold) if len(hold) > 1 else 0.0,
        "hold_min": min(hold) if hold else "",
        "hold_max": max(hold) if hold else "",
        "released_score": last(released),
        "raise_steps": len(raise_rows),
    })

summary = root / "kernel_l123_summary.csv"
with summary.open("w", newline="", encoding="utf-8") as f:
    fieldnames = ["level", "initial_score", "hold_mean", "hold_std",
                  "hold_min", "hold_max", "released_score", "raise_steps",
                  "csv"]
    writer = csv.DictWriter(f, fieldnames=fieldnames)
    writer.writeheader()
    writer.writerows(rows)

print("summary_csv=" + str(summary))
for r in rows:
    print(
        f"{r['level']}: initial={fmt(r['initial_score'])} "
        f"hold_mean={fmt(r['hold_mean'])} "
        f"hold_range=[{fmt(r['hold_min'])},{fmt(r['hold_max'])}] "
        f"released={fmt(r['released_score'])} "
        f"raise_steps={r['raise_steps']}"
    )
PY
}

main() {
  ensure_adb
  log "Output dir: $OUT_DIR"
  log "Levels: $LEVELS"
  log "Targets: L1=$TARGET_L1 L2=$TARGET_L2 L3=$TARGET_L3 tolerance=$TOLERANCE order=$ORDER max_iters=$MAX_ITERS"
  log "Kernel: control=$KERNEL_CONTROL keep_pages=$KERNEL_KEEP_PAGES batch_blocks=$KERNEL_BATCH_BLOCKS"

  local run level
  for run in $(seq 1 "$RUNS"); do
    for level in $LEVELS; do
      run_one "$level" "$run"
    done
  done

  summarize
  log "Done. Results under: $OUT_DIR"
}

main "$@"
