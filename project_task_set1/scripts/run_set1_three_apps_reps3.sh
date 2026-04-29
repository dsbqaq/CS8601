#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/../.." && pwd)"
ONE_APP_SCRIPT="$ROOT_DIR/project_task_set1/scripts/run_set1_cold_launch_l123.sh"

if [[ ! -x "$ONE_APP_SCRIPT" ]]; then
  echo "Missing executable script: $ONE_APP_SCRIPT" >&2
  exit 1
fi

APPS=(
  "com.tencent.tmgp.sgame"
  "com.ss.android.ugc.aweme"
  "com.UCMobile"
)

REPS_VALUE="${REPS:-3}"

log() {
  printf '[%s] %s\n' "$(date '+%H:%M:%S')" "$*"
}

log "Batch run for 3 apps"
log "Repetitions per app: $REPS_VALUE"
log "Apps: ${APPS[*]}"

for app in "${APPS[@]}"; do
  log "===== Starting $app ====="
  REPS="$REPS_VALUE" "$ONE_APP_SCRIPT" "$app"
  log "===== Finished $app ====="
done

log "All app runs completed."
