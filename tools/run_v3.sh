#!/usr/bin/env bash
# Run all spec v3 stages on Populace data.
#
# Usage: tools/run_v3.sh [--rerun] [--jobs N]
#   --rerun   run a stage again even if it already has a result.pkl
#   --jobs N  run up to N stages at the same time (default: from the memory)
#
# In a codespace, start it in the background and follow the log:
#   nohup tools/run_v3.sh &
#   tail -f outputs/v3/run.log
#
# Each stage writes outputs/v3/<stage>_2026/. The baseline is cached in
# outputs/.cache/.
# On a large machine, the script first builds the baseline, then runs several
# stages at the same time: one per FLATUBI_STAGE_GB (default 48) GB of memory,
# at most 7. Each stage then writes its own log, outputs/v3/logs/<stage>.log,
# and run.log shows when each stage starts and ends. If a stage fails, the
# other stages go on, and the script stops after them. With one stage at a
# time (less than 2 x FLATUBI_STAGE_GB GB, or --jobs 1), all output goes to
# run.log, and the script stops on the first error.
# Medicaid needs more than 16 GB. On a machine with less than 30 GB of memory,
# the script skips Medicaid (FLATUBI_SKIP_MEDICAID=1), because a Medicaid
# simulation that runs out of memory can crash the whole machine.
# If poverty rises from step 4 to step 5, it prints a warning and goes on, so
# that the run always gives results for all seven stages.
# It never passes --no-mtr: the behavior module needs the MTRs later.

set -euo pipefail

RERUN=0
JOBS=${FLATUBI_JOBS:-}
STEP5_WARNING=
while [ $# -gt 0 ]; do
  arg=$1
  shift
  case "$arg" in
    --rerun) RERUN=1 ;;
    --jobs)
      JOBS=${1:-}
      shift || true
      if ! [[ "$JOBS" =~ ^[1-9][0-9]*$ ]]; then echo "--jobs needs a number, 1 or more"; exit 2; fi
      ;;
    -h|--help) sed -n 2,26p "$0"; exit 0 ;;
    *) echo "Unknown option: $arg (use --rerun or --jobs N)"; exit 2 ;;
  esac
done

cd "$(dirname "$0")/.."
CONFIG=configs/v3.yaml
OUT=outputs/v3
YEAR=2026
LOG=$OUT/run.log
STAGE_FILE=$OUT/.run_stage
STAGE_LOGS=$OUT/logs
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

# How many stages run at the same time.
STAGE_GB=${FLATUBI_STAGE_GB:-48}
if [ -z "$JOBS" ]; then
  JOBS=$(( MEM_GB / STAGE_GB ))
  if [ "$JOBS" -lt 1 ]; then JOBS=1; fi
  if [ "$JOBS" -gt "${#STAGES[@]}" ]; then JOBS=${#STAGES[@]}; fi
fi
echo "Stages at the same time: $JOBS (one per $STAGE_GB GB of memory, FLATUBI_STAGE_GB; or --jobs N)."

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

# True if the stage must run (no result.pkl, or --rerun).
needs_run() {
  [ "$RERUN" -eq 1 ] || [ ! -f "$(result_of "$1")" ]
}

# One stage, output to the screen and run.log (one stage at a time).
run_stage() {
  local stage=$1
  if ! needs_run "$stage"; then
    echo "--- $stage: skipped, $(result_of "$stage") exists (use --rerun to run it again)"
    return
  fi
  echo "$stage" > "$STAGE_FILE"
  local t0
  t0=$(date +%s)
  echo "--- $stage: started $(date '+%H:%M:%S')"
  python -m flatubi run --config "$CONFIG" --scenario "$stage"
  echo "--- $stage: done in $(( ($(date +%s) - t0) / 60 )) min"
}

# Builds the cached baseline before the stages start, so that the stages
# that run at the same time do not each build it. It is the same baseline
# that `python -m flatubi run` makes (with MTRs and the same Medicaid
# setting), so the stages read it from the cache.
build_baseline() {
  echo "baseline" > "$STAGE_FILE"
  local t0
  t0=$(date +%s)
  echo "--- baseline: started $(date '+%H:%M:%S')"
  python - "$CONFIG" "$YEAR" <<'EOF'
import sys
from flatubi.config import load_config
from flatubi.run import run_baseline
run_baseline(load_config(sys.argv[1]), int(sys.argv[2]), mtr=True, log=lambda m: print(m, flush=True))
EOF
  echo "--- baseline: done in $(( ($(date +%s) - t0) / 60 )) min"
}

# Several stages at the same time. Each writes $STAGE_LOGS/<stage>.log.
declare -A STAGE_OF=()   # process id -> stage
declare -A START_OF=()   # stage -> start time
FAILED=()

show_running() {
  echo "running: ${STAGE_OF[*]}" > "$STAGE_FILE"
}

launch_stage() {
  local stage=$1
  local log=$STAGE_LOGS/$stage.log
  START_OF[$stage]=$(date +%s)
  echo "--- $stage: started $(date '+%H:%M:%S'), log $log"
  python -m flatubi run --config "$CONFIG" --scenario "$stage" > "$log" 2>&1 &
  STAGE_OF[$!]=$stage
  show_running
}

# Waits for one running stage to end.
reap_stage() {
  local pid= code=0 stage
  wait -n -p pid "${!STAGE_OF[@]}" || code=$?
  stage=${STAGE_OF[$pid]}
  unset "STAGE_OF[$pid]"
  local min=$(( ($(date +%s) - START_OF[$stage]) / 60 ))
  if [ "$code" -eq 0 ]; then
    echo "--- $stage: done in $min min"
  else
    echo "--- $stage: FAILED after $min min, exit code $code. Last lines of $STAGE_LOGS/$stage.log:"
    tail -n 20 "$STAGE_LOGS/$stage.log" | sed 's/^/    /'
    FAILED+=("$stage")
  fi
  show_running
}

# Prints, for each result.pkl given, whether Medicaid was computed.
check_medicaid() {
  python - "$@" <<'EOF'
import os, pickle, sys
not_computed = []
for path in sys.argv[1:]:
    if not os.path.exists(path):
        continue
    with open(path, "rb") as f:
        res = pickle.load(f)
    missing = set(res.baseline.meta.get("not_computed", [])) | set(res.reform.meta.get("not_computed", []))
    stage = os.path.basename(os.path.dirname(path))
    if "medicaid" in missing:
        not_computed.append(stage)
        print(f"Medicaid, {stage}: NOT computed (skipped for low memory, skip_medicaid: true, or out of memory)")
    else:
        print(f"Medicaid, {stage}: computed")
if not_computed and os.environ.get("FLATUBI_SKIP_MEDICAID") != "1":
    print("WARNING: Medicaid is not computed in " + ", ".join(not_computed) + ". If the machine ran out of memory,")
    print("delete those folders and start the script again with fewer stages at the same time (--jobs N).")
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

step5_check() {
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
}

if [ "$JOBS" -eq 1 ]; then
  for stage in "${STAGES[@]}"; do
    run_stage "$stage"
    if [ "$stage" = v3_phase1 ]; then
      check_medicaid "$(result_of v3_phase1)"
    fi
    if [ "$stage" = v3_step5 ]; then
      step5_check
    fi
  done
else
  TODO=()
  for stage in "${STAGES[@]}"; do
    if needs_run "$stage"; then
      TODO+=("$stage")
    else
      echo "--- $stage: skipped, $(result_of "$stage") exists (use --rerun to run it again)"
    fi
  done
  if [ "${#TODO[@]}" -gt 0 ]; then
    build_baseline
    mkdir -p "$STAGE_LOGS"
    for stage in "${TODO[@]}"; do
      while [ "${#STAGE_OF[@]}" -ge "$JOBS" ]; do
        reap_stage
      done
      launch_stage "$stage"
    done
    while [ "${#STAGE_OF[@]}" -gt 0 ]; do
      reap_stage
    done
  fi
  PKLS=()
  for stage in "${STAGES[@]}"; do PKLS+=("$(result_of "$stage")"); done
  check_medicaid "${PKLS[@]}"
  if [ "${#FAILED[@]}" -gt 0 ]; then
    echo "These stages failed: ${FAILED[*]}. See their logs in $STAGE_LOGS/."
    echo "Start the script again: it runs only the stages that have no result.pkl."
    exit 1
  fi
  step5_check
fi

echo "summary" > "$STAGE_FILE"
echo "--- summary: $OUT/stages.md"
python tools/summary_v2.py "$OUT" > "$OUT/stages.md"
cat "$OUT/stages.md"

# The same stages with the rough work response (configs/v3.yaml, behavior).
# No new simulation: seconds per stage. Writes outputs/v3_behavior/.
echo "behavior" > "$STAGE_FILE"
echo "--- behavior: outputs/v3_behavior/"
for stage in "${STAGES[@]}"; do
  if [ -f "$(result_of "$stage")" ]; then
    python -m flatubi behavior --config "$CONFIG" --scenario "$stage" | grep -E "^(Revenue-neutral|Change in earnings)" | sed "s/^/  $stage: /" \
      || echo "  $stage: behavior step FAILED (the static results are not affected)"
  fi
done
python tools/summary_v2.py outputs/v3_behavior > outputs/v3_behavior/stages.md || true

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
