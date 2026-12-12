#!/usr/bin/env bash
# Run all spec v3 stages on Populace data, one after the other.
#
# Usage: tools/run_v3.sh [--rerun]
#   --rerun   run a stage again even if it already has a result.pkl
#
# In a codespace, start it in the background and follow the log:
#   nohup tools/run_v3.sh &
#   tail -f outputs/v3/run.log
#
# Each stage writes outputs/v3/<stage>_2026/. The first stage also builds the
# baseline (cached in outputs/.cache/). The script stops on the first error.
# Medicaid needs more than 16 GB. On a machine with less than 30 GB of memory,
# the script skips Medicaid (FLATUBI_SKIP_MEDICAID=1), because a Medicaid
# simulation that runs out of memory can crash the whole machine.
# If poverty rises from step 4 to step 5, it prints a warning and goes on, so
# that the run always gives results for all seven stages.
# It never passes --no-mtr: the behavior module needs the MTRs later.

set -euo pipefail

RERUN=0
STEP5_WARNING=
for arg in "$@"; do
  case "$arg" in
    --rerun) RERUN=1 ;;
    -h|--help) sed -n 2,16p "$0"; exit 0 ;;
    *) echo "Unknown option: $arg (use --rerun)"; exit 2 ;;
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

echo "=== run_v3.sh started $(date '+%Y-%m-%d %H:%M:%S') (rerun=$RERUN) ==="
echo "starting" > "$STAGE_FILE"

MEM_GB=$(awk '/^MemTotal:/ {printf "%.0f", $2 / 1e6}' /proc/meminfo)
FREE_GB=$(awk '/^MemAvailable:/ {printf "%.1f", $2 / 1e6}' /proc/meminfo)
# Computed values that do not fit in memory go to disk, in this folder.
export TMPDIR="$PWD/outputs/.cache/tmp"
rm -rf "$TMPDIR"
mkdir -p "$TMPDIR"
if [ "$MEM_GB" -lt 30 ]; then
  export FLATUBI_SKIP_MEDICAID=1
  # A simulation needs about 13 GB if it keeps all values in memory. With
  # VS Code running, a 16 GB machine has only about 10 GB free.
  export FLATUBI_SPILL_AT=0.6
  echo "Memory: $MEM_GB GB ($FREE_GB GB available). Medicaid needs more than 16 GB, so this run skips it (FLATUBI_SKIP_MEDICAID=1)."
  echo "Computed values go to disk once 60% of the memory is in use (FLATUBI_SPILL_AT=0.6). This is slower."
else
  echo "Memory: $MEM_GB GB ($FREE_GB GB available). Medicaid is computed if configs/v3.yaml does not skip it."
fi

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
    print("Medicaid: not computed (skipped for low memory, skip_medicaid: true, or out of memory)")
else:
    print("Medicaid: computed")
EOF
}

# Returns 3 if total poverty rises from step 4 to step 5 (any other non-zero
# code is an error in the check itself).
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
sys.exit(3 if s5["All people"] - s4["All people"] > 0.05 else 0)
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
    else
      code=$?
      if [ "$code" -ne 3 ]; then
        exit "$code"
      fi
      STEP5_WARNING="WARNING: poverty still rises from step 4 to step 5. Check the step 5 fix (spec v3, item 13.7)."
      echo "$STEP5_WARNING"
      echo "The run goes on, to give results for all stages."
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

if [ -n "$STEP5_WARNING" ]; then
  echo "$STEP5_WARNING"
  echo "The step 4 and step 5 poverty table is in $LOG, after v3_step5."
fi
echo "=== run_v3.sh finished $(date '+%Y-%m-%d %H:%M:%S') ==="
