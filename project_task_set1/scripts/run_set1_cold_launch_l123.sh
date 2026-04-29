#!/usr/bin/env bash
set -euo pipefail

# Project Task Set 1.1 helper:
# Measure cold-start launch latency for one app under three low-level memory states.
# State design:
#   L1: reboot + idle baseline
#   L2: moderate stressors remain active during cold launch
#   L3: heavy stressors remain active during cold launch
#
# High-level metric:
#   - TTID from logcat Displayed line (primary)
#   - TotalTime / WaitTime / ThisTime from `am start -W` (secondary)
# Low-level metric input:
#   - raw CS703 allocation-latency lines collected only around the launch window
#
# Example:
#   ./project_task_set1/scripts/run_set1_cold_launch_l123.sh com.tencent.tmgp.sgame
#   REPS=3 ./project_task_set1/scripts/run_set1_cold_launch_l123.sh com.tencent.tmgp.sgame

if [[ $# -lt 1 ]]; then
  echo "Usage: $0 <app_package>" >&2
  exit 1
fi

APP_PKG="$1"
REPS="${REPS:-1}"
WINDOW_POST_SEC="${WINDOW_POST_SEC:-5}"
REBOOT_WAIT_SEC="${REBOOT_WAIT_SEC:-75}"
BASE_IDLE_SEC="${BASE_IDLE_SEC:-10}"
STATE_SETTLE_SEC="${STATE_SETTLE_SEC:-3}"

# L2 moderate preconditioning
L2_MMAP_BYTES="${L2_MMAP_BYTES:-4G}"
L2_VM_BYTES="${L2_VM_BYTES:-2G}"
L2_STRESS_SEC="${L2_STRESS_SEC:-90}"
L2_WARMUP_SEC="${L2_WARMUP_SEC:-15}"

# L3 heavy preconditioning
L3_MMAP_BYTES="${L3_MMAP_BYTES:-8G}"
L3_VM_BYTES="${L3_VM_BYTES:-4G}"
L3_STRESS_SEC="${L3_STRESS_SEC:-180}"
L3_WARMUP_SEC="${L3_WARMUP_SEC:-20}"

COMPACTION_PROACTIVENESS="${COMPACTION_PROACTIVENESS:-80}"
EXTFRAG_THRESHOLD="${EXTFRAG_THRESHOLD:-200}"

ROOT_DIR="$(cd "$(dirname "$0")/../.." && pwd)"
SET1_DIR="$ROOT_DIR/project_task_set1"
RAW_DIR="$SET1_DIR/raw/$APP_PKG"
SCRIPT_DIR="$ROOT_DIR/project_task_set1/scripts"
TASK3_BIN_DIR="$ROOT_DIR/midterm/task3/bin"
STRESS_HOST="${STRESS_HOST:-$TASK3_BIN_DIR/stress-ng}"
STRESS_REMOTE="/data/local/tmp/stress-ng"
REMOTE_MMAP_LOG="/data/local/tmp/set1_stress_mmap.log"
REMOTE_VM_LOG="/data/local/tmp/set1_stress_vm.log"
REMOTE_MMAP_STARTER="/data/local/tmp/set1_start_stress_mmap.sh"
REMOTE_VM_STARTER="/data/local/tmp/set1_start_stress_vm.sh"

mkdir -p "$RAW_DIR"

log() {
  printf '[%s] %s\n' "$(date '+%H:%M:%S')" "$*"
}

ensure_adb_root() {
  adb wait-for-device
  adb root >/dev/null 2>&1 || true
  adb wait-for-device
}

reboot_and_stabilize() {
  log "Rebooting device..."
  adb reboot >/dev/null 2>&1 || true
  sleep "$REBOOT_WAIT_SEC"
  ensure_adb_root
  wake_and_unlock
  sleep "$BASE_IDLE_SEC"
}

set_vm_knobs() {
  if adb shell "[ -f /proc/sys/vm/compaction_proactiveness ]" >/dev/null 2>&1; then
    adb shell "echo '${COMPACTION_PROACTIVENESS}' > /proc/sys/vm/compaction_proactiveness" >/dev/null 2>&1 || true
  fi
  if adb shell "[ -f /proc/sys/vm/extfrag_threshold ]" >/dev/null 2>&1; then
    adb shell "echo '${EXTFRAG_THRESHOLD}' > /proc/sys/vm/extfrag_threshold" >/dev/null 2>&1 || true
  fi
}

ensure_stress_binary() {
  if [[ ! -x "$STRESS_HOST" ]]; then
    echo "stress-ng binary not found: $STRESS_HOST" >&2
    exit 1
  fi
  adb push "$STRESS_HOST" "$STRESS_REMOTE" >/dev/null
  adb shell "chmod 755 '$STRESS_REMOTE'" >/dev/null
}

stop_stressors() {
  adb shell "pkill -TERM stress-ng" >/dev/null 2>&1 || true
  sleep 1
  adb shell "pkill -KILL stress-ng" >/dev/null 2>&1 || true
}

wake_and_unlock() {
  adb shell input keyevent KEYCODE_WAKEUP >/dev/null 2>&1 || true
  adb shell input keyevent KEYCODE_MENU >/dev/null 2>&1 || true
  adb shell wm dismiss-keyguard >/dev/null 2>&1 || true
  adb shell input swipe 540 1800 540 400 200 >/dev/null 2>&1 || true
  sleep 1
}

start_stressors() {
  local mmap_bytes="$1"
  local vm_bytes="$2"
  local stress_sec="$3"

  adb shell "rm -f '$REMOTE_MMAP_LOG' '$REMOTE_VM_LOG' '$REMOTE_MMAP_STARTER' '$REMOTE_VM_STARTER'" >/dev/null 2>&1 || true
  adb shell "cat > '$REMOTE_MMAP_STARTER' <<'EOF'
#!/system/bin/sh
cd /data/local/tmp || exit 1
exec ./stress-ng --temp-path /data/local/tmp --mmap 1 --mmap-bytes ${mmap_bytes} --mmap-write-check --timeout ${stress_sec}s > '${REMOTE_MMAP_LOG}' 2>&1 < /dev/null
EOF
chmod 755 '$REMOTE_MMAP_STARTER'" >/dev/null 2>&1
  adb shell "cat > '$REMOTE_VM_STARTER' <<'EOF'
#!/system/bin/sh
cd /data/local/tmp || exit 1
exec ./stress-ng --temp-path /data/local/tmp --vm 1 --vm-bytes ${vm_bytes} --vm-keep --timeout ${stress_sec}s > '${REMOTE_VM_LOG}' 2>&1 < /dev/null
EOF
chmod 755 '$REMOTE_VM_STARTER'" >/dev/null 2>&1

  adb shell "sh '$REMOTE_MMAP_STARTER' >/dev/null 2>&1 &" >/dev/null 2>&1 || true
  adb shell "sh '$REMOTE_VM_STARTER' >/dev/null 2>&1 &" >/dev/null 2>&1 || true
}

count_stressors() {
  adb shell "ps -A | grep -c stress-ng" 2>/dev/null | tr -d '\r' | tail -n 1
}

force_cold_start_state() {
  adb shell am force-stop "$APP_PKG" >/dev/null 2>&1 || true
  sleep 1
}

resolve_activity() {
  adb shell cmd package resolve-activity --brief "$APP_PKG" 2>/dev/null | tr -d '\r' | tail -n 1
}

snapshot() {
  local out_prefix="$1"
  adb shell 'grep -E "MemTotal|MemFree|MemAvailable" /proc/meminfo' > "${out_prefix}_meminfo.txt"
  adb shell 'cat /proc/vmstat | grep -E "compact_daemon_wake|compact_daemon_migrate_scanned|compact_daemon_free_scanned|compact_stall|compact_success|compact_fail"' > "${out_prefix}_vmstat.txt"
}

run_one_launch() {
  local state="$1"
  local rep="$2"
  local out_dir="$RAW_DIR/$state"
  mkdir -p "$out_dir"

  local ts base activity startw_file logcat_file launch_log_file app_launch_log_file summary_file displayed_line fully_drawn_line ttid_ms fully_drawn_ms
  local tail15 pkg_leaf pkg_tail2
  ts="$(date +%Y%m%d_%H%M%S)"
  base="${ts}_${state}_run${rep}_${APP_PKG//./_}"
  startw_file="$out_dir/${base}_am_start_w.txt"
  logcat_file="$out_dir/${base}_logcat_displayed.txt"
  launch_log_file="$out_dir/${base}_cs703.log"
  app_launch_log_file="$out_dir/${base}_cs703_app_only.log"
  summary_file="$out_dir/${base}_summary.txt"

  activity="$(resolve_activity)"
  if [[ -z "$activity" || "$activity" == "No activity found" ]]; then
    echo "Failed to resolve launcher activity for $APP_PKG" >&2
    exit 1
  fi

  log "[$state][run ${rep}] Activity: $activity"

  snapshot "$out_dir/${base}_before"

  adb logcat -b all -c >/dev/null 2>&1 || true
  adb shell dmesg -c >/dev/null 2>&1 || true
  force_cold_start_state
  wake_and_unlock

  log "[$state][run ${rep}] Measuring cold start..."
  adb shell am start -W -n "$activity" > "$startw_file" 2>&1 || true
  sleep "$WINDOW_POST_SEC"
  adb logcat -b all -d | grep -E 'Displayed|Fully drawn' > "$logcat_file" || true
  adb shell "dmesg | grep CS703" > "$launch_log_file" || true

  tail15="${APP_PKG: -15}"
  pkg_leaf="${APP_PKG##*.}"
  pkg_tail2="$(printf '%s\n' "$APP_PKG" | awk -F. '{if (NF>=2) print $(NF-1) "." $NF; else print $NF}')"
  python3 - "$launch_log_file" "$app_launch_log_file" "$tail15" "$pkg_leaf" "$pkg_tail2" <<'PY'
from pathlib import Path
import re
import sys

src = Path(sys.argv[1])
dst = Path(sys.argv[2])
needles = [x for x in sys.argv[3:] if x]
pat = re.compile(r"thread_name=(.*?) order=")

with src.open("r", encoding="utf-8", errors="ignore") as fin, dst.open("w", encoding="utf-8") as fout:
    for line in fin:
        m = pat.search(line)
        if not m:
            continue
        thread_name = m.group(1)
        if any(needle in thread_name for needle in needles):
            fout.write(line)
PY

  snapshot "$out_dir/${base}_after"

  displayed_line="$(grep -m1 'Displayed ' "$logcat_file" || true)"
  fully_drawn_line="$(grep -m1 'Fully drawn ' "$logcat_file" || true)"
  ttid_ms="$(printf '%s\n' "$displayed_line" | sed -nE 's/.*: \\+(([0-9]+)s)?([0-9]+)ms/\\2 \\3/p' | awk '{print ($1==""?0:$1)*1000 + $2}' | head -n1)"
  fully_drawn_ms="$(printf '%s\n' "$fully_drawn_line" | sed -nE 's/.*: \\+(([0-9]+)s)?([0-9]+)ms/\\2 \\3/p' | awk '{print ($1==""?0:$1)*1000 + $2}' | head -n1)"
  ttid_ms="${ttid_ms:-}"
  fully_drawn_ms="${fully_drawn_ms:-}"

  {
    echo "app_package=$APP_PKG"
    echo "state=$state"
    echo "run=$rep"
    echo "activity=$activity"
    echo "measured_at=$ts"
    echo "ttid_ms=${ttid_ms:-NA}"
    echo "fully_drawn_ms=${fully_drawn_ms:-NA}"
    echo
    echo "[am_start_W]"
    cat "$startw_file"
    echo
    echo "[logcat_displayed]"
    cat "$logcat_file"
    echo
    echo "[cs703_count]"
    wc -l < "$launch_log_file" | tr -d ' '
    echo
    echo "[cs703_app_count]"
    wc -l < "$app_launch_log_file" | tr -d ' '
  } > "$summary_file"

  log "[$state][run ${rep}] Saved: $summary_file"
}

prepare_state() {
  local state="$1"
  case "$state" in
    L1)
      reboot_and_stabilize
      set_vm_knobs
      stop_stressors
      sleep "$STATE_SETTLE_SEC"
      ;;
    L2)
      reboot_and_stabilize
      set_vm_knobs
      ensure_stress_binary
      log "[L2] Starting stressors..."
      start_stressors "$L2_MMAP_BYTES" "$L2_VM_BYTES" "$L2_STRESS_SEC"
      log "[L2] stress-ng processes visible after launch: $(count_stressors)"
      log "[L2] Warmup for ${L2_WARMUP_SEC}s with mmap=${L2_MMAP_BYTES}, vm=${L2_VM_BYTES}; stressors will remain on during cold launch"
      sleep "$L2_WARMUP_SEC"
      sleep "$STATE_SETTLE_SEC"
      ;;
    L3)
      reboot_and_stabilize
      set_vm_knobs
      ensure_stress_binary
      log "[L3] Starting stressors..."
      start_stressors "$L3_MMAP_BYTES" "$L3_VM_BYTES" "$L3_STRESS_SEC"
      log "[L3] stress-ng processes visible after launch: $(count_stressors)"
      log "[L3] Warmup for ${L3_WARMUP_SEC}s with mmap=${L3_MMAP_BYTES}, vm=${L3_VM_BYTES}; stressors will remain on during cold launch"
      sleep "$L3_WARMUP_SEC"
      sleep "$STATE_SETTLE_SEC"
      ;;
    *)
      echo "Unknown state: $state" >&2
      exit 1
      ;;
  esac
}

main() {
  log "App package: $APP_PKG"
  log "Output root: $RAW_DIR"
  log "Repetitions per state: $REPS"
  log "L2 precondition: mmap=${L2_MMAP_BYTES}, vm=${L2_VM_BYTES}, ${L2_STRESS_SEC}s"
  log "L3 precondition: mmap=${L3_MMAP_BYTES}, vm=${L3_VM_BYTES}, ${L3_STRESS_SEC}s"

  ensure_adb_root
  set_vm_knobs

  for rep in $(seq 1 "$REPS"); do
    for state in L1 L2 L3; do
      log "===== ${state} / run ${rep} ====="
      prepare_state "$state"
      run_one_launch "$state" "$rep"
      if [[ "$state" != "L1" ]]; then
        stop_stressors
      fi
    done
  done

  log "Done. Results under: $RAW_DIR"
}

main "$@"
