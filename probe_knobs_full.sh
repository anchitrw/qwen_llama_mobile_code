#!/usr/bin/env bash
set -euo pipefail

# --- Config knobs ---
JOBS="${JOBS:-3}"                    # videos in parallel
FRAME_CONCURRENCY="${FRAME_CONCURRENCY:-1}"  # frames per video in flight
FPS="${FPS:-1}"                      # frame extraction fps
LOG="/tmp/probe_full.log"
TS_RAW="/tmp/ts_full.raw"

# --- Dependencies ---
command -v tegrastats >/dev/null || { echo "tegrastats not found"; exit 1; }
: "${LLAMA_SERVER_URL:?export LLAMA_SERVER_URL first (e.g. http://127.0.0.1:10080/v1/chat/completions)}"
[[ -x ./describe_mobile_http_batch.sh ]] || { echo "Runner ./describe_mobile_http_batch.sh not found/executable"; exit 1; }

# --- Inputs: three videos (args) ---
if (( $# < 3 )); then
  echo "Usage: $0 vid1.mp4 vid2.mp4 vid3.mp4"
  exit 1
fi

VID1="$1"; VID2="$2"; VID3="$3"
for v in "$VID1" "$VID2" "$VID3"; do
  [[ -f "$v" ]] || { echo "Missing video: $v"; exit 1; }
done

export FRAME_CONCURRENCY
: > "$LOG"; : > "$TS_RAW"

echo "[*] Running FULL probe"
echo "    JOBS=$JOBS FRAME_CONCURRENCY=$FRAME_CONCURRENCY FPS=$FPS"
echo "    LLAMA_SERVER_URL=$LLAMA_SERVER_URL"
printf "    Videos:\n    - %s\n    - %s\n    - %s\n" "$VID1" "$VID2" "$VID3"

# --- Start tegrastats sampler (1Hz) ---
tegrastats --interval 1000 > "$TS_RAW" 2>/dev/null & TS=$!
sleep 1

t0=$(date +%s)

# --- Full batch (no timeout) ---
nohup ./describe_mobile_http_batch.sh -j "$JOBS" -f "$FPS" \
  "$VID1" "$VID2" "$VID3" > "$LOG" 2>&1 || RC=$? || RC=$?

t1=$(date +%s)

# --- Stop sampler ---
kill "$TS" 2>/dev/null || true
sleep 1

# --- Compute GR3D average ---
GR3D_AVG="$(grep -o 'GR3D_FREQ [0-9]\+%' "$TS_RAW" \
            | awk '{gsub("%","",$2); sum+=$2; n++} END{if(n) printf("%.1f", sum/n); else print "0.0"}')"

ELAPSED=$(( t1 - t0 ))

echo
echo "=== FULL RUN REPORT ==="
echo "Knobs: JOBS=$JOBS FRAME_CONCURRENCY=$FRAME_CONCURRENCY FPS=$FPS"
echo "Average GR3D: ${GR3D_AVG}%"
echo "Elapsed Time: ${ELAPSED}s"
echo "Batch Log: $LOG"
echo "Tegrastats Log: $TS_RAW"

