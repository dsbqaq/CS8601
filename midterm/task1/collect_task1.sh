#!/usr/bin/env bash
set -euo pipefail
SCENARIO="$1"          # reboot_idle / apps_opened / app_switch_stress
N="${2:-10}"           # 采样次数
INTV="${3:-5}"         # 采样间隔秒

OUT="midterm/task1/raw/${SCENARIO}"
mkdir -p "$OUT"

for i in $(seq 1 "$N"); do
  ts=$(date +%Y%m%d_%H%M%S)
  adb shell cat /proc/buddyinfo > "${OUT}/buddyinfo_${ts}.txt"
  adb shell "cat /proc/meminfo | egrep 'MemAvailable|MemFree|SwapFree|Active|Inactive'" \
    > "${OUT}/meminfo_${ts}.txt"
  sleep "$INTV"
done
echo "Done: ${SCENARIO}"
