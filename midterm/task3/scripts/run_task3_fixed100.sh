#!/usr/bin/env bash
set -euo pipefail

# Task3 fixed-window (Perfetto) collection driver, memhog edition.
#
# This version avoids using cross-app switching as the primary pressure source.
# Instead it uses a dedicated anonymous-memory hog for a clearer contrast:
#   - mem_sufficient: rebooted baseline + light target-app activity
#   - mem_high: target app + explicit anonymous memory pressure
#
# Usage:
#   ./midterm/task3/scripts/run_task3_fixed100.sh
#   WINDOW_SEC=60 RUNS=1 ./midterm/task3/scripts/run_task3_fixed100.sh
#   HOG_TARGET_KB=900000 ./midterm/task3/scripts/run_task3_fixed100.sh

WINDOW_SEC="${WINDOW_SEC:-60}"
RUNS="${RUNS:-1}"
REBOOT_WAIT_SEC="${REBOOT_WAIT_SEC:-75}"
STABILIZE_SEC="${STABILIZE_SEC:-0}"
APP_GAP_SEC="${APP_GAP_SEC:-10}"
TRACE_EXT="${TRACE_EXT:-pftrace}"

HOG_TARGET_KB="${HOG_TARGET_KB:-1200000}"
HOG_CHUNK_MB="${HOG_CHUNK_MB:-256}"
HOG_MAX_CHUNKS="${HOG_MAX_CHUNKS:-40}"
HOG_STATUS_SEC="${HOG_STATUS_SEC:-2}"
HOG_HOLD_PAD_SEC="${HOG_HOLD_PAD_SEC:-20}"
HOG_WARMUP_SEC="${HOG_WARMUP_SEC:-25}"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
TASK3_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
RAW_SUBDIR="${RAW_SUBDIR:-raw_memhog}"
RAW_BASE="$TASK3_DIR/$RAW_SUBDIR"
SUF_DIR="$RAW_BASE/mem_sufficient"
HIGH_DIR="$RAW_BASE/mem_high"
BIN_DIR="$TASK3_DIR/bin"
mkdir -p "$SUF_DIR" "$HIGH_DIR" "$BIN_DIR"

HOG_HOST="${HOG_HOST:-$BIN_DIR/mem_pressure_hog}"
HOG_REMOTE="/data/local/tmp/mem_pressure_hog"

CFG_REMOTE_DIR="/data/misc/perfetto-configs"
TRACE_REMOTE_DIR="/data/misc/perfetto-traces"
CFG_HOST="$SCRIPT_DIR/task3_perfetto_${WINDOW_SEC}s.cfg"
CFG_REMOTE="${CFG_REMOTE_DIR}/task3_perfetto_${WINDOW_SEC}s.cfg"

if ! command -v adb >/dev/null 2>&1; then
  echo "adb not found in PATH." >&2
  exit 1
fi

if [[ -n "${APPS_CSV:-}" ]]; then
  IFS=',' read -r -a APPS <<<"$APPS_CSV"
else
  APPS=(
    "com.sohu.inputmethod.sogou"
    "com.google.android.apps.photos"
    "com.UCMobile"
    "com.termux"
    "com.tencent.android.qqdownloader"
    "com.google.android.GoogleCamera"
  )
fi

log() {
  printf '[%s] %s\n' "$(date '+%H:%M:%S')" "$*"
}

ensure_adb_root() {
  adb wait-for-device
  adb root >/dev/null 2>&1 || true
  adb wait-for-device
}

read_mem_available_kb() {
  adb shell "awk '/MemAvailable:/ {print \$2}' /proc/meminfo" 2>/dev/null | tr -d '\r' | tail -n 1
}

prepare_perfetto_cfg() {
  adb shell "mkdir -p ${CFG_REMOTE_DIR} ${TRACE_REMOTE_DIR}" >/dev/null 2>&1 || true
  cat > "$CFG_HOST" <<EOF
buffers: { size_kb: 32768 fill_policy: RING_BUFFER }
data_sources {
  config {
    name: "linux.ftrace"
    ftrace_config {
      ftrace_events: "sched/sched_switch"
      ftrace_events: "sched/sched_wakeup"
      ftrace_events: "sched/sched_wakeup_new"
    }
  }
}
duration_ms: $((WINDOW_SEC * 1000))
write_into_file: true
file_write_period_ms: 1000
EOF
  adb push "$CFG_HOST" "$CFG_REMOTE" >/dev/null
}

prepare_memhog_binary() {
  if [[ ! -x "$HOG_HOST" ]]; then
    echo "mem_pressure_hog binary not found: $HOG_HOST" >&2
    echo "Build it first on your Ubuntu/AOSP machine, e.g.:" >&2
    echo "  ./midterm/task3/scripts/build_mem_pressure_hog_android.sh /path/to/aosp" >&2
    exit 1
  fi
  adb push "$HOG_HOST" "$HOG_REMOTE" >/dev/null
  adb shell "chmod 755 '$HOG_REMOTE'" >/dev/null
}

launch_app_once() {
  local pkg="$1"
  adb shell monkey -p "$pkg" -c android.intent.category.LAUNCHER 1 >/dev/null 2>&1 || true
}

reset_ui_state() {
  local p
  for p in "${APPS[@]}"; do
    adb shell am force-stop "$p" >/dev/null 2>&1 || true
  done
  adb shell input keyevent KEYCODE_HOME >/dev/null 2>&1 || true
}

workload_target_loop() {
  local pkg="$1"
  while true; do
    launch_app_once "$pkg"
    sleep "$APP_GAP_SEC"
  done
}

start_memhog() {
  local remote_log="$1"
  local hold_sec=$((WINDOW_SEC + HOG_HOLD_PAD_SEC))
  local pid

  adb shell "rm -f '$remote_log'" >/dev/null 2>&1 || true
  pid="$(
    adb shell \
      "nohup '$HOG_REMOTE' --target-kb '$HOG_TARGET_KB' --chunk-mb '$HOG_CHUNK_MB' --hold-sec '$hold_sec' --status-sec '$HOG_STATUS_SEC' --max-chunks '$HOG_MAX_CHUNKS' >'$remote_log' 2>&1 </dev/null & echo \$!" \
      | tr -d '\r'
  )"
  echo "$pid"
}

wait_for_memhog_target() {
  local pid="$1"
  local start_ts
  start_ts="$(date +%s)"

  while true; do
    local avail_kb now_ts
    avail_kb="$(read_mem_available_kb)"
    if [[ -n "$avail_kb" && "$avail_kb" =~ ^[0-9]+$ && "$avail_kb" -le "$HOG_TARGET_KB" ]]; then
      log "[mem_high] MemAvailable reached target: ${avail_kb} kB"
      return 0
    fi

    if ! adb shell "kill -0 '$pid'" >/dev/null 2>&1; then
      log "[mem_high] memhog exited before target was reached."
      return 1
    fi

    now_ts="$(date +%s)"
    if (( now_ts - start_ts >= HOG_WARMUP_SEC )); then
      log "[mem_high] warmup timeout, continuing with current pressure (MemAvailable=${avail_kb:-unknown} kB)"
      return 0
    fi
    sleep 1
  done
}

stop_memhog() {
  local pid="$1"
  if [[ -z "$pid" ]]; then
    return 0
  fi
  adb shell "kill -TERM '$pid'" >/dev/null 2>&1 || true
  sleep 1
  adb shell "kill -KILL '$pid'" >/dev/null 2>&1 || true
}

capture_trace() {
  local state="$1"          # mem_sufficient | mem_high
  local target_pkg="$2"
  local run_idx="$3"
  local out_dir="$4"
  local mode="$5"           # baseline | high

  local app_tag="${target_pkg//./_}"
  local ts
  ts="$(date +%Y%m%d_%H%M%S)"
  local base="${ts}_run${run_idx}_${state}_${app_tag}"
  local remote_trace="${TRACE_REMOTE_DIR}/${base}.${TRACE_EXT}"
  local remote_err="/data/local/tmp/${base}_perfetto.err"
  local remote_hog_log="/data/local/tmp/${base}_memhog.log"
  local local_trace="${out_dir}/${base}.${TRACE_EXT}"
  local local_hog_log="${out_dir}/${base}_memhog.log"
  local work_pid=""
  local perf_pid=""
  local hog_pid=""

  reset_ui_state
  launch_app_once "$target_pkg"
  sleep 2

  log "[${state}] Start trace: app=${target_pkg}, run=${run_idx}, window=${WINDOW_SEC}s"
  adb shell "rm -f '${remote_trace}' '${remote_err}' '${remote_hog_log}'" >/dev/null 2>&1 || true

  adb shell "/system/bin/perfetto -c '${CFG_REMOTE}' --txt -o '${remote_trace}' 2>'${remote_err}'" >/dev/null 2>&1 &
  perf_pid=$!
  sleep 2

  workload_target_loop "$target_pkg" &
  work_pid=$!

  if [[ "$mode" == "high" ]]; then
    hog_pid="$(start_memhog "$remote_hog_log")"
    log "[mem_high] memhog pid=${hog_pid} target_kb=${HOG_TARGET_KB} chunk_mb=${HOG_CHUNK_MB}"
    wait_for_memhog_target "$hog_pid" || true
  fi

  wait "$perf_pid" || true
  kill "$work_pid" >/dev/null 2>&1 || true
  wait "$work_pid" 2>/dev/null || true
  stop_memhog "$hog_pid"

  if ! adb shell "[ -f '${remote_trace}' ]"; then
    log "[${state}] ERROR: trace file not generated: ${remote_trace}"
    log "[${state}] Perfetto stderr (tail):"
    adb shell "tail -n 40 '${remote_err}'" || true
    return 1
  fi

  adb pull "$remote_trace" "$local_trace" >/dev/null
  if [[ "$mode" == "high" ]]; then
    adb pull "$remote_hog_log" "$local_hog_log" >/dev/null 2>&1 || true
  fi
  adb shell "rm -f '${remote_trace}' '${remote_err}' '${remote_hog_log}'" >/dev/null 2>&1 || true
  log "[${state}] Saved: $local_trace"
  log "[${state}] MemAvailable after trace: $(read_mem_available_kb) kB"
}

main() {
  log "Apps (${#APPS[@]}): ${APPS[*]}"
  log "Raw output dir: $RAW_BASE"
  log "Plan: RUNS=${RUNS}, states=2, expected traces=$((RUNS * 2 * ${#APPS[@]}))"
  log "mem_high target: MemAvailable <= ${HOG_TARGET_KB} kB, chunk=${HOG_CHUNK_MB} MB"

  if [[ "${RUNS}" -le 0 ]]; then
    log "RUNS <= 0, nothing to do."
    exit 0
  fi

  ensure_adb_root
  prepare_perfetto_cfg
  prepare_memhog_binary

  local r app
  for r in $(seq 1 "$RUNS"); do
    log "===== Run ${r}/${RUNS} ====="
    log "Rebooting device..."
    adb reboot
    sleep "$REBOOT_WAIT_SEC"
    ensure_adb_root
    sleep "$STABILIZE_SEC"
    prepare_perfetto_cfg
    prepare_memhog_binary
    log "Post-reboot MemAvailable: $(read_mem_available_kb) kB"

    for app in "${APPS[@]}"; do
      capture_trace "mem_sufficient" "$app" "$r" "$SUF_DIR" "baseline"
      capture_trace "mem_high" "$app" "$r" "$HIGH_DIR" "high"
    done
  done

  log "Done."
  log "mem_sufficient traces: $SUF_DIR"
  log "mem_high traces:       $HIGH_DIR"
}

main "$@"
