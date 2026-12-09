#!/usr/bin/env bash
# Run all spec v3 stages on Populace data, one after the other.
#
# Usage: tools/run_v3.sh [--force] [--rerun]
#   --force   go on after step 5 even if poverty rises from step 4 to step 5
#   --rerun   run a stage again even if it already has a result.pkl
#
# In a codespace, start it in the background and follow the log:
#   nohup tools/run_v3.sh &
#   tail -f outputs/v3/run.log
#
# Each stage writes outputs/v3/<stage>_2026/. The first stage also builds the
# baseline (cached in outputs/.cache/). The script stops on the first error.
# It never passes --no-mtr: the behavior module needs the MTRs later.

set -euo pipefail

FORCE=0
RERUN=0
for arg in "$@"; do
  case "$arg" in
    --force) FORCE=1 ;;
    --rerun) RERUN=1 ;;
    -h|--help) sed -n 2,15p "$0"; exit 0 ;;
    *) echo "Unknown option: $arg (use --force or --rerun)"; exit 2 ;;
  esac
done

cd "$(dirname "$0")/.."
CONFIG=configs/v3.yaml
OUT=outputs/v3
YEAR=2026
LOG=$OUT/run.log
STAGE_FILE=$OUT/.run_stage
# Order: phase 1 and the step 4 -> step 5 check first, then the rest.
STAGES=(v3_phase1 v3_step4 v3_step5 v3_step1 v3_step2 v3_step3 v3_longrun)

mkdir -p "$OUT"
# Everything goes to the screen and to the log.
exec > >(tee -a "$LOG") 2>&1

echo "=== run_v3.sh started $(date '+%Y-%m-%d %H:%M:%S') (force=$FORCE, rerun=$RERUN) ==="
echo "starting" > "$STAGE_FILE"

# Heartbeat every 5 minutes: time, stage and memory. The output also keeps
# the codespace from going idle.
heartbeat() {
  # On stop, also stop the sleep, so that no process keeps the log open.
  trap 'kill "$sleep_pid" 2>/dev/null; exit 0' TERM
  while true; do
    sleep 300 &
    sleep_pid=$!
    wait "$sleep_pid"
    mem=$(free -g | awk '/^Mem:/ {print $3 " GB used, " $7 " GB available"}')
    echo "[heartbeat $(date '+%H:%M:%S')] stage: $(cat "$STAGE_FILE" 2>/dev/null) | memory: $mem"
  done
}
heartbeat &
HEARTBEAT_PID=$!

finish() {
  code=$?
  kill "$HEARTBEAT_PID" 2>/dev/null || true
  rm -f "$STAGE_FILE"
  if [ "$code" -ne 0 ]; then
    echo "=== run_v3.sh stopped $(date '+%Y-%m-%d %H:%M:%S'), exit code $code. See $LOG. ==="
  fi
}
trap finish EXIT

result_of() { echo "$OUT/$1_$YEAR/result.pkl"; }

run_stage() {
  local stage=$1
  local pkl
  pkl=$(result_of "$stage")
  if [ -f "$pkl" ] && [ "$RERUN" -eq 0 ]; then
    echo "--- $stage: skipped, $pkl exists (use --rerun to run it again)"
    return
  fi
  echo "$stage" > "$STAGE_FILE"
  local t0
  t0=$(date +%s)
  echo "--- $stage: started $(date '+%H:%M:%S')"
  python -m flatubi run --config "$CONFIG" --scenario "$stage"
  echo "--- $stage: done in $(( ($(date +%s) - t0) / 60 )) min"
}

check_medicaid() {
  python - "$(result_of v3_phase1)" <<'EOF'
import pickle, sys
with open(sys.argv[1], "rb") as f:
    res = pickle.load(f)
missing = set(res.baseline.meta.get("not_computed", [])) | set(res.reform.meta.get("not_computed", []))
if "medicaid" in missing:
    print("Medicaid: not computed (not enough memory, or skip_medicaid: true)")
else:
    print("Medicaid: computed")
EOF
}

# Returns 1 if total poverty rises from step 4 to step 5.
check_step5_poverty() {
  python - "$OUT/v3_step4_$YEAR/poverty.csv" "$OUT/v3_step5_$YEAR/poverty.csv" <<'EOF'
import sys
import pandas as pd
s4 = pd.read_csv(sys.argv[1]).set_index("group")["poverty_reform"]
s5 = pd.read_csv(sys.argv[2]).set_index("group")["poverty_reform"]
print("SPM poverty (%)        step 4   step 5   change")
for group, label in [("All people", "Total"), ("Children (under 18)", "Children"), ("People 65+", "65+")]:
    print(f"  {label:<20} {s4[group]:6.2f}   {s5[group]:6.2f}   {s5[group] - s4[group]:+6.2f}")
# A rise of more than 0.05 points shows as at least 0.1 in the tables.
sys.exit(1 if s5["All people"] - s4["All people"] > 0.05 else 0)
EOF
}

for stage in "${STAGES[@]}"; do
  run_stage "$stage"
  if [ "$stage" = v3_phase1 ]; then
    check_medicaid
  fi
  if [ "$stage" = v3_step5 ]; then
    if check_step5_poverty; then
      echo "Poverty does not rise at step 5."
    elif [ "$FORCE" -eq 1 ]; then
      echo "WARNING: poverty still rises at step 5. Going on (--force)."
    else
      echo "STOP: poverty still rises at step 5. Check the step 5 fix (spec v3, item 13.7)."
      echo "To go on anyway: tools/run_v3.sh --force"
      exit 1
    fi
  fi
done

echo "summary" > "$STAGE_FILE"
echo "--- summary: $OUT/stages.md"
python tools/summary_v2.py "$OUT" > "$OUT/stages.md"
cat "$OUT/stages.md"

# The result.pkl files are in .gitignore: pack them to download.
ARCHIVE=outputs/v3_results_$(date +%Y%m%d).tar.gz
tar -czf "$ARCHIVE" "$OUT"/*/result.pkl
echo "--- results packed: $ARCHIVE ($(du -h "$ARCHIVE" | cut -f1))"

if command -v gh >/dev/null 2>&1 && gh auth status >/dev/null 2>&1; then
  TAG=v3-results-$(date +%Y%m%d)
  UPLOAD="gh release create $TAG $ARCHIVE --prerelease --title \"v3 results $(date +%Y-%m-%d)\" --notes \"result.pkl files of all v3 stages\""
  if [ -t 0 ]; then
    read -r -p "Upload $ARCHIVE to a GitHub release ($TAG)? [y/N] " answer
    if [ "$answer" = y ] || [ "$answer" = Y ]; then
      eval "$UPLOAD"
    fi
  else
    echo "To upload the file to a GitHub release, run:"
    echo "  $UPLOAD"
  fi
fi

echo "=== run_v3.sh finished $(date '+%Y-%m-%d %H:%M:%S') ==="
