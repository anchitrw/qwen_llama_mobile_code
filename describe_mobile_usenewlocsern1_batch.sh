#!/usr/bin/env bash
set -euo pipefail

# =========================
# Usage
# =========================
# ./run_llama_frames_batch.sh [-j CONCURRENCY] [-f FPS] [--] <video1> <video2> ...
# or:
# ./run_llama_frames_batch.sh [-j CONCURRENCY] [-f FPS] --from-file filelist.txt
#
# Examples:
#   ./run_llama_frames_batch.sh -j 2 -f 1 mob2n_*.mp4
#   ./run_llama_frames_batch.sh -j 3 -f 2 --from-file vids.txt
#
# ENV you can set to control resources:
#   GPU=0                          # which GPU to use (via CUDA_VISIBLE_DEVICES)
#   OMP_NUM_THREADS=2              # CPU threads per proc
#   OPENBLAS_NUM_THREADS=2         # (optional) for libs
#   MKL_NUM_THREADS=2              # (optional)
#   NUMEXPR_NUM_THREADS=2          # (optional)
#   NICE=10                        # CPU nice level (lower = higher priority)
#   IONICE_CLASS=2 IONICE_PRIO=7   # disk io niceness
#
# Requires: run_llama_frames.sh in the same directory (or set RUNNER)

CONCURRENCY=2
FPS=1
FROM_FILE=""
RUNNER="${RUNNER:-$(dirname "$(readlink -f "$0")")/describe_mobile_usenewlocsern1_http.sh}"

# Parse args
while [[ $# -gt 0 ]]; do
  case "$1" in
    -j|--jobs)          CONCURRENCY="${2:-}"; shift 2;;
    -f|--fps)           FPS="${2:-}"; shift 2;;
    --from-file)        FROM_FILE="${2:-}"; shift 2;;
    --)                 shift; break;;
    -h|--help)          sed -n '1,70p' "$0"; exit 0;;
    *)                  break;;
  esac
done

# Collect videos
VIDEOS=()
if [[ -n "$FROM_FILE" ]]; then
  # shellcheck disable=SC2013
  while IFS= read -r line; do
    [[ -z "$line" ]] && continue
    VIDEOS+=("$line")
  done < "$FROM_FILE"
fi
# Also take positional videos
if [[ $# -gt 0 ]]; then
  VIDEOS+=("$@")
fi

if [[ ${#VIDEOS[@]} -eq 0 ]]; then
  echo "No videos specified. Use positional args or --from-file FILE."
  exit 1
fi

# Sanity checks
[[ -x "$RUNNER" ]] || { echo "Runner not executable: $RUNNER"; exit 1; }

# Workspace for this batch
STAMP="$(date +%Y%m%d_%H%M%S)"
BATCH_DIR="$(pwd)/batch_runs_${STAMP}"
LOG_DIR="$BATCH_DIR/logs"
mkdir -p "$LOG_DIR"

echo "Batch dir:  $BATCH_DIR"
echo "Logs:       $LOG_DIR"
echo "Runner:     $RUNNER"
echo "FPS:        $FPS"
echo "Jobs:       $CONCURRENCY"
echo "Videos:"
printf '  - %s\n' "${VIDEOS[@]}"

# Resource pinning (same resource for all jobs)
export CUDA_VISIBLE_DEVICES="${GPU:-0}"   # same GPU for all jobs
export OMP_NUM_THREADS="${OMP_NUM_THREADS:-2}"
export OPENBLAS_NUM_THREADS="${OPENBLAS_NUM_THREADS:-2}"
export MKL_NUM_THREADS="${MKL_NUM_THREADS:-2}"
export NUMEXPR_NUM_THREADS="${NUMEXPR_NUM_THREADS:-2}"

# Niceness defaults
NICE="${NICE:-10}"
IONICE_CLASS="${IONICE_CLASS:-2}"   # best-effort
IONICE_PRIO="${IONICE_PRIO:-7}"     # lowest priority within class

# --- simple semaphore using a named pipe ---
SEM="/tmp/.sem.$$"
mkfifo "$SEM"
exec 9<>"$SEM"
rm -f "$SEM"
# Preload tokens = CONCURRENCY
for _ in $(seq 1 "$CONCURRENCY"); do
  printf '.' >&9
done

pids=()
fail=0

launch_one() {
  local vid="$1"
  local fps="$2"
  local base name log_file
  base="$(basename "$vid")"
  name="${base%.*}"
  log_file="$LOG_DIR/${name}.log"

  # take a token
  read -r -n1 _ <&9

  {
    echo "[$(date '+%F %T')] START $base (fps=$fps)"
    # route both stdout+stderr to per-video log, but keep runner’s own logs separate too
    # use nice + ionice to soften CPU/disk use; all share same GPU via CUDA_VISIBLE_DEVICES
    if command -v ionice >/dev/null 2>&1; then
      ionice -c "$IONICE_CLASS" -n "$IONICE_PRIO" \
      nice -n "$NICE" \
      "$RUNNER" "$vid" "$fps" >>"$log_file" 2>&1
    else
      nice -n "$NICE" \
      "$RUNNER" "$vid" "$fps" >>"$log_file" 2>&1
    fi
    rc=$?
    echo "[$(date '+%F %T')] END   $base rc=$rc"
    echo >&9   # return token
    exit $rc
  } &
  pids+=("$!")
}

# Launch all
for v in "${VIDEOS[@]}"; do
  [[ -f "$v" ]] || { echo "WARN: not a file, skipping: $v"; continue; }
  launch_one "$v" "$FPS"
done

# Wait and record failures
for pid in "${pids[@]}"; do
  if ! wait "$pid"; then
    fail=$((fail+1))
  fi
done

exec 9>&-   # close semaphore fd

echo
echo "Batch complete. Failures: $fail"
echo "Per-video logs in: $LOG_DIR"
exit "$fail"

