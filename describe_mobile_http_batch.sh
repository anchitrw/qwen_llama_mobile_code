#!/usr/bin/env bash
set -euo pipefail

# Usage:
#   nohup ./describe_mobile_http_batch.sh -j <jobs> -f <fps> <video1> ... > batch.log 2>&1 &
: "${LLAMA_SERVER_URL:?export LLAMA_SERVER_URL first (e.g. http://127.0.0.1:10080/v1/chat/completions)}"

# Defaults
JOBS=4
FPS=1
FRAME_CONCURRENCY="${FRAME_CONCURRENCY:-3}"
RUN_SCRIPT="$(readlink -f ./describe_mobile_usenewlocsern1_http.sh)"

# Parse flags
while getopts ":j:f:" opt; do
  case "$opt" in
    j) JOBS="$OPTARG" ;;
    f) FPS="$OPTARG" ;;
    *) echo "Usage: $0 -j <jobs> -f <fps> <videos...>"; exit 1 ;;
  esac
done
shift $((OPTIND - 1))

# Inputs
if [[ $# -lt 1 ]]; then
  echo "Provide at least one video path" >&2
  exit 1
fi
[[ -x "$RUN_SCRIPT" ]] || { echo "Runner not found/executable: $RUN_SCRIPT" >&2; exit 1; }

# Avoid inherited auto-sourcing in THIS shell (best effort)
unset BASH_ENV ENV

STAMP="$(date +%Y%m%d_%H%M%S)"
BATCH_DIR="$(pwd)/batch_runs_${STAMP}"
LOGS="$BATCH_DIR/logs"
mkdir -p "$LOGS"

echo "LLAMA_SERVER_URL=$LLAMA_SERVER_URL"
echo "JOBS=$JOBS, FPS=$FPS, FRAME_CONCURRENCY=$FRAME_CONCURRENCY"
echo "RUN_SCRIPT=$RUN_SCRIPT"
echo "Logs: $LOGS"
echo "Videos:"; for v in "$@"; do echo "  - $v"; done

# Run N videos in parallel with a CLEAN environment per job
# Only pass the variables we actually need.
printf "%s\0" "$@" \
| xargs -0 -I{} -P "$JOBS" \
  env -i \
    PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin" \
    SHELL="/bin/bash" \
    HOME="$HOME" \
    TZ="${TZ:-UTC}" \
    LLAMA_SERVER_URL="$LLAMA_SERVER_URL" \
    FRAME_CONCURRENCY="$FRAME_CONCURRENCY" \
    FPS="$FPS" \
    RUN_SCRIPT="$RUN_SCRIPT" \
    LOGS="$LOGS" \
    bash -c '
      set -euo pipefail
      vid="$1"
      base="$(basename "$vid")"
      log="$LOGS/${base%.mp4}.log"

      # no auto-sourcing now; clean env in place
      : > "$log" || true

      if [[ ! -f "$vid" ]]; then
        printf "%s WARN: not a file, skipping: %s\n" "$(date "+%F %T")" "$vid" | tee -a "$log"
        exit 0
      fi

      printf "%s START %s (fps=%s, frame_conc=%s)\n" \
        "$(date "+%F %T")" "$base" "$FPS" "$FRAME_CONCURRENCY" | tee -a "$log"

      # call the per-video runner
      "$RUN_SCRIPT" "$vid" "$FPS" "$FRAME_CONCURRENCY" >>"$log" 2>&1
      rc=$?

      printf "%s DONE  %s rc=%s\n" "$(date "+%F %T")" "$base" "$rc" | tee -a "$log"
      exit "$rc"
    ' _ "{}"

echo
echo "Batch complete. Per-video logs in: $LOGS"

