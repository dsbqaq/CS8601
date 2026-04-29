#!/usr/bin/env bash
set -euo pipefail

# Task3 batch collector for mem_insufficient runs using stress-ng.
#
# For each target app, this script:
#   1. reboots the phone into a clean state
#   2. enables rooted adb and pushes Perfetto config / stress-ng
#   3. starts two background stressors (mmap + vm)
#   4. launches the target app
#   5. records a fixed-window Perfetto trace
#   6. pulls the trace and stress logs into:
#        midterm/task3/raw/mem_insufficient/<package_name>/
#
# Usage:
#   ./midterm/task3/scripts/run_task3_stressng_mem_insufficient.sh
#   WINDOW_SEC=90 MMAP_BYTES=7G VM_BYTES=4G ./midterm/task3/scripts/run_task3_stressng_mem_insufficient.sh
#   APPS_CSV="com.google.android.GoogleCamera,com.google.android.apps.photos" ./midterm/task3/scripts/run_task3_stressng_mem_insufficient.sh

WINDOW_SEC="${WINDOW_SEC:-60}"
REBOOT_WAIT_SEC="${REBOOT_WAIT_SEC:-75}"
STABILIZE_SEC="${STABILIZE_SEC:-0}"
TRACE_EXT="${TRACE_EXT:-pftrace}"

MMAP_BYTES="${MMAP_BYTES:-6G}"
VM_BYTES="${VM_BYTES:-3G}"
STRESS_TIMEOUT_SEC="${STRESS_TIMEOUT_SEC:-240}"
WARMUP_SEC="${WARMUP_SEC:-45}"
WARMUP_TARGET_KB="${WARMUP_TARGET_KB:-1500000}"
POST_LAUNCH_SEC="${POST_LAUNCH_SEC:-5}"

COMPACTION_PROACTIVENESS="${COMPACTION_PROACTIVENESS:-80}"
EXTFRAG_THRESHOLD="${EXTFRAG_THRESHOLD:-200}"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
TASK3_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
RAW_BASE="$TASK3_DIR/raw/mem_insufficient"
BIN_DIR="$TASK3_DIR/bin"

CFG_REMOTE_DIR="/data/misc/perfetto-configs"
TRACE_REMOTE_DIR="/data/misc/perfetto-traces"
CFG_HOST="$SCRIPT_DIR/task3_perfetto_${WINDOW_SEC}s.cfg"
CFG_REMOTE="${CFG_REMOTE_DIR}/task3_perfetto_${WINDOW_SEC}s.cfg"

STRESS_HOST="${STRESS_HOST:-$BIN_DIR/stress-ng}"
STRESS_REMOTE="/data/local/tmp/stress-ng"

mkdir -p "$RAW_BASE"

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

ensure_perfetto_cfg() {
  adb shell "mkdir -p ${CFG_REMOTE_DIR} ${TRACE_REMOTE_DIR}" >/dev/null 2>&1 || true

  if [[ ! -f "$CFG_HOST" ]]; then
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
  fi

  adb push "$CFG_HOST" "$CFG_REMOTE" >/dev/null
}

ensure_stress_binary() {
  if [[ ! -x "$STRESS_HOST" ]]; then
    echo "stress-ng binary not found or not executable: $STRESS_HOST" >&2
    exit 1
  fi
  adb push "$STRESS_HOST" "$STRESS_REMOTE" >/dev/null
  adb shell "chmod 755 '$STRESS_REMOTE'" >/dev/null
}

set_vm_knobs() {
  if adb shell "[ -f /proc/sys/vm/compaction_proactiveness ]" >/dev/null 2>&1; then
    adb shell "echo '${COMPACTION_PROACTIVENESS}' > /proc/sys/vm/compaction_proactiveness" >/dev/null 2>&1 || true
  fi
  if adb shell "[ -f /proc/sys/vm/extfrag_threshold ]" >/dev/null 2>&1; then
    adb shell "echo '${EXTFRAG_THRESHOLD}' > /proc/sys/vm/extfrag_threshold" >/dev/null 2>&1 || true
  fi
}

launch_app_once() {
  local pkg="$1"
  adb shell monkey -p "$pkg" -c android.intent.category.LAUNCHER 1 >/dev/null 2>&1 || true
}

force_stop_all() {
  local pkg
  for pkg in "${APPS[@]}"; do
    adb shell am force-stop "$pkg" >/dev/null 2>&1 || true
  done
  adb shell input keyevent KEYCODE_HOME >/dev/null 2>&1 || true
}

start_stressor() {
  local kind="$1"
  local bytes="$2"
  local remote_log="$3"
  local pid

  adb shell "rm -f '$remote_log'" >/dev/null 2>&1 || true
  pid="$(
    adb shell "cd /data/local/tmp && nohup ./stress-ng --temp-path /data/local/tmp --${kind} 1 --${kind}-bytes ${bytes} $( [[ "$kind" == "mmap" ]] && printf '%s' '--mmap-write-check' || printf '%s' '--vm-keep' ) --timeout ${STRESS_TIMEOUT_SEC}s > '${remote_log}' 2>&1 < /dev/null & echo \$!" \
      | tr -d '\r'
  )"
  echo "$pid"
}

stop_remote_pid() {
  local pid="$1"
  [[ -z "$pid" ]] && return 0
  adb shell "kill -TERM '$pid'" >/dev/null 2>&1 || true
  sleep 1
  adb shell "kill -KILL '$pid'" >/dev/null 2>&1 || true
}

wait_for_pressure_window() {
  local start_ts now_ts avail_kb
  start_ts="$(date +%s)"

  while true; do
    avail_kb="$(read_mem_available_kb)"
    if [[ -n "$avail_kb" && "$avail_kb" =~ ^[0-9]+$ && "$avail_kb" -le "$WARMUP_TARGET_KB" ]]; then
      log "MemAvailable reached warmup target: ${avail_kb} kB"
      return 0
    fi

    now_ts="$(date +%s)"
    if (( now_ts - start_ts >= WARMUP_SEC )); then
      log "Warmup timeout reached; continuing with MemAvailable=${avail_kb:-unknown} kB"
      return 0
    fi
    sleep 2
  done
}

collect_snapshot() {
  local prefix="$1"
  local out_dir="$2"

  adb shell 'grep -E "MemTotal|MemFree|MemAvailable" /proc/meminfo' > "${out_dir}/${prefix}_meminfo.txt"
  adb shell 'cat /proc/vmstat | grep -E "compact_daemon_wake|compact_daemon_migrate_scanned|compact_daemon_free_scanned|compact_stall|compact_success|compact_fail"' > "${out_dir}/${prefix}_vmstat.txt"
}

run_one_app() {
  local pkg="$1"
  local app_tag="${pkg//./_}"
  local out_dir="${RAW_BASE}/${pkg}"
  local ts base
  local remote_trace remote_err remote_mmap_log remote_vm_log
  local local_trace
  local mmap_pid vm_pid perf_pid=""

  mkdir -p "$out_dir"
  ts="$(date +%Y%m%d_%H%M%S)"
  base="${ts}_run1_mem_insufficient_${app_tag}"

  remote_trace="${TRACE_REMOTE_DIR}/${base}.${TRACE_EXT}"
  remote_err="/data/local/tmp/${base}_perfetto.err"
  remote_mmap_log="/data/local/tmp/${base}_stress_mmap.log"
  remote_vm_log="/data/local/tmp/${base}_stress_vm.log"

  local_trace="${out_dir}/${base}.${TRACE_EXT}"

  log "===== ${pkg} ====="
  log "Rebooting device..."
  adb reboot >/dev/null 2>&1 || true
  sleep "$REBOOT_WAIT_SEC"
  ensure_adb_root
  ensure_perfetto_cfg
  ensure_stress_binary
  set_vm_knobs
  force_stop_all

  if (( STABILIZE_SEC > 0 )); then
    log "Stabilizing for ${STABILIZE_SEC}s..."
    sleep "$STABILIZE_SEC"
  fi

  collect_snapshot "${base}_before" "$out_dir"

  log "Starting stress-ng mmap=${MMAP_BYTES}, vm=${VM_BYTES}"
  mmap_pid="$(start_stressor mmap "$MMAP_BYTES" "$remote_mmap_log")"
  vm_pid="$(start_stressor vm "$VM_BYTES" "$remote_vm_log")"
  log "stress-ng pids: mmap=${mmap_pid} vm=${vm_pid}"

  wait_for_pressure_window

  log "Launching app: ${pkg}"
  launch_app_once "$pkg"
  sleep "$POST_LAUNCH_SEC"

  log "Recording Perfetto trace for ${WINDOW_SEC}s"
  adb shell "rm -f '${remote_trace}' '${remote_err}'" >/dev/null 2>&1 || true
  adb shell "/system/bin/perfetto --txt -c '${CFG_REMOTE}' -o '${remote_trace}' 2>'${remote_err}'" >/dev/null 2>&1 &
  perf_pid=$!
  wait "$perf_pid" || true

  collect_snapshot "${base}_after" "$out_dir"

  stop_remote_pid "$mmap_pid"
  stop_remote_pid "$vm_pid"

  if ! adb shell "[ -f '${remote_trace}' ]"; then
    log "ERROR: missing trace ${remote_trace}"
    adb shell "tail -n 40 '${remote_err}'" || true
    return 1
  fi

  adb pull "$remote_trace" "$local_trace" >/dev/null
  adb pull "$remote_mmap_log" "${out_dir}/${base}_stress_mmap.log" >/dev/null 2>&1 || true
  adb pull "$remote_vm_log" "${out_dir}/${base}_stress_vm.log" >/dev/null 2>&1 || true
  adb pull "$remote_err" "${out_dir}/${base}_perfetto.err" >/dev/null 2>&1 || true
  adb shell "rm -f '${remote_trace}' '${remote_err}' '${remote_mmap_log}' '${remote_vm_log}'" >/dev/null 2>&1 || true

  log "Saved outputs under: ${out_dir}"
  log "Final MemAvailable: $(read_mem_available_kb) kB"
}

main() {
  log "Apps (${#APPS[@]}): ${APPS[*]}"
  log "Output base: ${RAW_BASE}"
  log "stress-ng config: mmap=${MMAP_BYTES}, vm=${VM_BYTES}, timeout=${STRESS_TIMEOUT_SEC}s"
  log "Warmup target: MemAvailable <= ${WARMUP_TARGET_KB} kB (timeout ${WARMUP_SEC}s)"

  ensure_adb_root
  ensure_perfetto_cfg
  ensure_stress_binary

  local pkg
  for pkg in "${APPS[@]}"; do
    run_one_app "$pkg"
  done

  log "All mem_insufficient runs completed."
}

main "$@"
