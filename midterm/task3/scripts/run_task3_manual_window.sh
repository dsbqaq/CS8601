#!/usr/bin/env bash
set -euo pipefail

# Task3 single-run helper:
# - reboot device
# - wait for stabilization
# - enable rooted adb
# - push stress-ng + Perfetto config
# - start mmap/vm stressors
# - start a 60s Perfetto window
# - notify the user that the phone can be operated manually during that window
# - notify when time is up
# - pull trace/logs back to the local Mac
#
# Example:
#   ./midterm/task3/scripts/run_task3_manual_window.sh com.google.android.GoogleCamera
#   WINDOW_SEC=90 MMAP_BYTES=7G VM_BYTES=4G ./midterm/task3/scripts/run_task3_manual_window.sh com.google.android.apps.photos
#   STATE_LABEL=mem_sufficient ./midterm/task3/scripts/run_task3_manual_window.sh com.google.android.apps.photos

if [[ $# -lt 1 ]]; then
  echo "Usage: $0 <app_package>" >&2
  echo "  Optional env: STATE_LABEL=mem_insufficient|mem_sufficient (default: mem_insufficient)" >&2
  exit 1
fi

APP_PKG="$1"
STATE_LABEL="${STATE_LABEL:-mem_insufficient}"
WINDOW_SEC="${WINDOW_SEC:-60}"
REBOOT_WAIT_SEC="${REBOOT_WAIT_SEC:-75}"
STABILIZE_SEC="${STABILIZE_SEC:-0}"

MMAP_BYTES="${MMAP_BYTES:-6G}"
VM_BYTES="${VM_BYTES:-3G}"
STRESS_TIMEOUT_SEC="${STRESS_TIMEOUT_SEC:-240}"
STARTUP_CHECK_SEC="${STARTUP_CHECK_SEC:-3}"

COMPACTION_PROACTIVENESS="${COMPACTION_PROACTIVENESS:-80}"
EXTFRAG_THRESHOLD="${EXTFRAG_THRESHOLD:-200}"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
TASK3_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
BIN_DIR="$TASK3_DIR/bin"
OUT_DIR="$TASK3_DIR/raw/${STATE_LABEL}/$APP_PKG"

STRESS_HOST="${STRESS_HOST:-$BIN_DIR/stress-ng}"
STRESS_REMOTE="/data/local/tmp/stress-ng"
REMOTE_MMAP_STARTER="/data/local/tmp/start_stress_mmap.sh"
REMOTE_VM_STARTER="/data/local/tmp/start_stress_vm.sh"

CFG_REMOTE_DIR="/data/misc/perfetto-configs"
TRACE_REMOTE_DIR="/data/misc/perfetto-traces"
CFG_HOST="$SCRIPT_DIR/task3_perfetto_${WINDOW_SEC}s.cfg"
CFG_REMOTE="${CFG_REMOTE_DIR}/task3_perfetto_${WINDOW_SEC}s.cfg"

TRACE_EXT="${TRACE_EXT:-pftrace}"
APP_TAG="${APP_PKG//./_}"
TS="$(date +%Y%m%d_%H%M%S)"
BASE="${TS}_run1_${STATE_LABEL}_${APP_TAG}"

REMOTE_TRACE="${TRACE_REMOTE_DIR}/${BASE}.${TRACE_EXT}"
REMOTE_ERR="/data/local/tmp/${BASE}_perfetto.err"
REMOTE_MMAP_LOG="/data/local/tmp/${BASE}_stress_mmap.log"
REMOTE_VM_LOG="/data/local/tmp/${BASE}_stress_vm.log"

LOCAL_TRACE="${OUT_DIR}/${BASE}.${TRACE_EXT}"
LOCAL_ERR="${OUT_DIR}/${BASE}_perfetto.err"
LOCAL_MMAP_LOG="${OUT_DIR}/${BASE}_stress_mmap.log"
LOCAL_VM_LOG="${OUT_DIR}/${BASE}_stress_vm.log"

mkdir -p "$OUT_DIR"

log() {
  printf '[%s] %s\n' "$(date '+%H:%M:%S')" "$*"
}

notify_user() {
  local title="$1"
  local message="$2"
  printf '\a'
  log "$title: $message"
  if command -v osascript >/dev/null 2>&1; then
    osascript -e "display notification \"${message//\"/\\\"}\" with title \"${title//\"/\\\"}\"" >/dev/null 2>&1 || true
  fi
  if command -v say >/dev/null 2>&1; then
    say "$title" >/dev/null 2>&1 || true
  fi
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

force_stop_and_home() {
  adb shell am force-stop "$APP_PKG" >/dev/null 2>&1 || true
  adb shell input keyevent KEYCODE_HOME >/dev/null 2>&1 || true
}

start_stressor() {
  local kind="$1"
  local bytes="$2"
  local remote_log="$3"
  local starter="$4"
  local extra_flag
  if [[ "$kind" == "mmap" ]]; then
    extra_flag="--mmap-write-check"
  else
    extra_flag="--vm-keep"
  fi

  adb shell "rm -f '$remote_log' '$starter'" >/dev/null 2>&1 || true
  adb shell "cat > '$starter' <<'EOF'
#!/system/bin/sh
cd /data/local/tmp || exit 1
exec ./stress-ng --temp-path /data/local/tmp --${kind} 1 --${kind}-bytes ${bytes} ${extra_flag} --timeout ${STRESS_TIMEOUT_SEC}s > '${remote_log}' 2>&1 < /dev/null
EOF
chmod 755 '$starter'" >/dev/null 2>&1
  adb shell "sh '$starter' >/dev/null 2>&1 &" >/dev/null 2>&1
}

count_stressors() {
  adb shell "ps -A | grep -c stress-ng" 2>/dev/null | tr -d '\r' | tail -n 1
}

stop_all_stressors() {
  adb shell "pkill -TERM stress-ng" >/dev/null 2>&1 || true
  sleep 1
  adb shell "pkill -KILL stress-ng" >/dev/null 2>&1 || true
}


collect_snapshot() {
  local prefix="$1"
  adb shell 'grep -E "MemTotal|MemFree|MemAvailable" /proc/meminfo' > "${OUT_DIR}/${prefix}_meminfo.txt"
  adb shell 'cat /proc/vmstat | grep -E "compact_daemon_wake|compact_daemon_migrate_scanned|compact_daemon_free_scanned|compact_stall|compact_success|compact_fail"' > "${OUT_DIR}/${prefix}_vmstat.txt"
}

cleanup_remote() {
  adb shell "rm -f '${REMOTE_TRACE}' '${REMOTE_ERR}' '${REMOTE_MMAP_LOG}' '${REMOTE_VM_LOG}' '${REMOTE_MMAP_STARTER}' '${REMOTE_VM_STARTER}'" >/dev/null 2>&1 || true
}

main() {
  local perf_pid="" stress_count=""

  log "App package: ${APP_PKG}"
  log "State label: ${STATE_LABEL}"
  log "Output dir: ${OUT_DIR}"
  log "Stress config: mmap=${MMAP_BYTES}, vm=${VM_BYTES}, timeout=${STRESS_TIMEOUT_SEC}s"
  log "Startup check delay: ${STARTUP_CHECK_SEC}s"

  ensure_adb_root
  ensure_perfetto_cfg
  ensure_stress_binary

  log "Rebooting device..."
  adb reboot >/dev/null 2>&1 || true
  sleep "$REBOOT_WAIT_SEC"
  ensure_adb_root
  ensure_perfetto_cfg
  ensure_stress_binary
  set_vm_knobs
  force_stop_and_home

  if (( STABILIZE_SEC > 0 )); then
    log "Stabilizing for ${STABILIZE_SEC}s..."
    sleep "$STABILIZE_SEC"
  fi

  collect_snapshot "${BASE}_before"

  log "Starting stressors..."
  start_stressor mmap "$MMAP_BYTES" "$REMOTE_MMAP_LOG" "$REMOTE_MMAP_STARTER"
  start_stressor vm "$VM_BYTES" "$REMOTE_VM_LOG" "$REMOTE_VM_STARTER"
  sleep "$STARTUP_CHECK_SEC"
  stress_count="$(count_stressors)"
  log "stress-ng processes visible after launch: ${stress_count:-unknown}"
  log "Current MemAvailable: $(read_mem_available_kb) kB"

  cleanup_remote
  log "Starting Perfetto recording for ${WINDOW_SEC}s"
  adb shell "/system/bin/perfetto --txt -c '${CFG_REMOTE}' -o '${REMOTE_TRACE}' 2>'${REMOTE_ERR}'" >/dev/null 2>&1 &
  perf_pid=$!

  notify_user "Task3 Started" "Open and operate ${APP_PKG} on the phone now. You have ${WINDOW_SEC} seconds."

  local remaining="$WINDOW_SEC"
  while (( remaining > 0 )); do
    if (( remaining == WINDOW_SEC || remaining == 30 || remaining == 10 || remaining <= 5 )); then
      log "Manual interaction window remaining: ${remaining}s"
    fi
    sleep 1
    remaining=$((remaining - 1))
  done

  wait "$perf_pid" || true
  notify_user "Task3 Finished" "The ${WINDOW_SEC}s window is over. Pulling logs now."

  collect_snapshot "${BASE}_after"

  stop_all_stressors

  if ! adb shell "[ -f '${REMOTE_TRACE}' ]"; then
    log "ERROR: missing trace ${REMOTE_TRACE}"
    adb shell "tail -n 60 '${REMOTE_ERR}'" || true
    exit 1
  fi

  adb pull "$REMOTE_TRACE" "$LOCAL_TRACE" >/dev/null
  adb pull "$REMOTE_ERR" "$LOCAL_ERR" >/dev/null 2>&1 || true
  adb pull "$REMOTE_MMAP_LOG" "$LOCAL_MMAP_LOG" >/dev/null 2>&1 || true
  adb pull "$REMOTE_VM_LOG" "$LOCAL_VM_LOG" >/dev/null 2>&1 || true

  cleanup_remote

  log "Saved trace: ${LOCAL_TRACE}"
  log "Saved stress logs: ${LOCAL_MMAP_LOG}, ${LOCAL_VM_LOG}"
  log "Final MemAvailable: $(read_mem_available_kb) kB"
}

main "$@"
