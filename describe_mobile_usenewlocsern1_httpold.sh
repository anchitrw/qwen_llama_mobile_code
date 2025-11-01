#!/usr/bin/env bash
set -euo pipefail

# =========================================================
# Usage:
#   ./describe_mobile_usenewlocsern1_http.sh <video_path> [fps]
#
# Requires a running llama.cpp server (see start_llama_server.sh)
# Outputs:
#   frames_run_ll_<NAME>__fps<FPS>_<STAMP>/{frames,out,results.csv,summary.txt,run.log}
# =========================================================

if [[ $# -lt 1 ]]; then
  echo "Usage: $0 <video_path> [fps]"
  exit 1
fi

VIDEO="$1"
FPS="${2:-1}"

# ---- Config ----
LLAMA_SERVER_URL="${LLAMA_SERVER_URL:-http://127.0.0.1:8080/v1/chat/completions}"
MODEL_NAME="${MODEL_NAME:-llama}"        # llama-server ignores name; keep for completeness
TEMPERATURE="${TEMPERATURE:-0.1}"
MAX_TOKENS="${MAX_TOKENS:-128}"
FRAME_CONCURRENCY="${FRAME_CONCURRENCY:-4}"   # how many frames to hit server simultaneously
CURL_TIMEOUT="${CURL_TIMEOUT:-180}"           # seconds per request
CURL_RETRIES="${CURL_RETRIES:-2}"             # extra retries on transient failures
PROMPT='Return ONLY JSON: {"state":"object_in_hand|no_object_in_hand|hand_in_pocket","which_hand":"left|right|unknown","confidence":0-1,"reason":"<12 words>"}'

# ---- Deps & inputs ----
command -v ffmpeg >/dev/null 2>&1 || { echo "ffmpeg not found"; exit 1; }
command -v jq >/dev/null 2>&1 || { echo "jq not found"; exit 1; }
[[ -f "$VIDEO" ]] || { echo "Video not found: $VIDEO"; exit 1; }

# ---- timing helpers ----
now_ns() { date +%s%N; }
ns_to_sec() { awk -v ns="$1" 'BEGIN{ printf "%.3f", ns/1e9 }'; }
safe_div() { awk -v a="$1" -v b="$2" 'BEGIN{ if (b>0) printf "%.3f", a/b; else print "0.000" }'; }

# ---- workspace ----
BASENAME="$(basename "$VIDEO")"
NAME_NO_EXT="${BASENAME%.*}"
SAFE_NAME="$(echo "$NAME_NO_EXT" | tr -cs 'A-Za-z0-9._-' '_')"
STAMP="$(date +%Y%m%d_%H%M%S)"

WORKDIR="$(pwd)/frames_run_ll_${SAFE_NAME}__fps${FPS}_${STAMP}"
FRAMES_DIR="$WORKDIR/frames"
OUT_DIR="$WORKDIR/out"
CSV="$WORKDIR/results.csv"
LOG="$WORKDIR/run.log"
SUMMARY="$WORKDIR/summary.txt"
mkdir -p "$FRAMES_DIR" "$OUT_DIR"

# ---- log header ----
{
  echo "Workdir: $WORKDIR"
  echo "SERVER:  ${LLAMA_SERVER_URL}"
  echo "MODEL:   ${MODEL_NAME}"
  echo "FPS:     ${FPS}"
  echo "CONC:    ${FRAME_CONCURRENCY}"
} | tee -a "$LOG"

# =========================
# 1) Extract frames
# =========================
T0_EXTRACT="$(now_ns)"
echo "[1/3] Extracting frames @ ${FPS} fps → $FRAMES_DIR" | tee -a "$LOG"
ffmpeg -y -loglevel error -i "$VIDEO" -vf "fps=${FPS},scale=iw:ih:flags=bicubic" "$FRAMES_DIR/frame_%06d.jpg"
T1_EXTRACT="$(now_ns)"

# frames count
mapfile -t FRAMES < <(ls -1 "$FRAMES_DIR"/frame_*.jpg 2>/dev/null | sort)
TOTAL_FRAMES="${#FRAMES[@]}"
if [[ "$TOTAL_FRAMES" -eq 0 ]]; then
  echo "No frames extracted; aborting." | tee -a "$LOG"
  exit 2
fi

# =========================
# 2) Call server per frame (with concurrency)
# =========================
echo "frame,json_path,ok,json_snippet" > "$CSV"
echo "[2/3] Querying llama-server per frame" | tee -a "$LOG"

# --- simple semaphore ---
SEM="/tmp/.sem.$$"
mkfifo "$SEM"
exec 9<>"$SEM"
rm -f "$SEM"
for _ in $(seq 1 "$FRAME_CONCURRENCY"); do
  printf '.' >&9
done

T0_PROC="$(now_ns)"
PROCESSED=0
FAILS=0

process_one() {
  local img="$1"
  local base out_json raw_json tries rc ts_start ts_end elapsed
  base="$(basename "$img" .jpg)"
  out_json="$OUT_DIR/${base}.json"
  raw_json="$OUT_DIR/${base}.raw"

  echo ">> $(date '+%F %T') START $base" >> "$LOG"
  ts_start="$(now_ns)"
  rc=1
  for tries in $(seq 0 "$CURL_RETRIES"); do
    # Compose the request payload
    # Note: we inline variables safely with jq -Rs for the JSON content
    payload="$(jq -n --arg prompt "$PROMPT" --arg img "file://$img" --arg model "$MODEL_NAME" --argjson temp "$TEMPERATURE" --argjson maxtok "$MAX_TOKENS" '
      {
        model: $model,
        messages: [{
          role: "user",
          content: [
            {type:"text", text: ("Return ONLY valid one-line JSON:\n" + $prompt)},
            {type:"image_url", image_url:{url:$img}}
          ]
        }],
        temperature: ($temp|tonumber),
        max_tokens: ($maxtok|tonumber)
      }')"

    # Call the server
    if curl -sS --fail --max-time "$CURL_TIMEOUT" \
        -H "Content-Type: application/json" \
        -d "$payload" \
        "$LLAMA_SERVER_URL" > "$raw_json" 2>>"$LOG"; then
      rc=0
      break
    else
      echo "[WARN] curl failed ($base) attempt $((tries+1))/$((CURL_RETRIES+1))" >> "$LOG"
      sleep 1
    fi
  done
  ts_end="$(now_ns)"
  elapsed="$(ns_to_sec $((ts_end - ts_start)))"

  ok="false"; snippet=""
  if [[ $rc -eq 0 ]] && jq -e '.choices[0].message.content' "$raw_json" >/dev/null 2>&1; then
    content="$(jq -r '.choices[0].message.content' "$raw_json")"
    # try to find JSON in content
    if jq -e . >/dev/null 2>&1 <<<"$content"; then
      printf '%s\n' "$content" > "$out_json"
      ok="true"
      snippet="$(jq -c '.' "$out_json" | head -c 160)"
    else
      # greedy extract {...}
      extracted="$(sed -n '/{/,/}/p' <<<"$content")"
      if [[ -n "$extracted" ]] && jq -e . >/dev/null 2>&1 <<<"$extracted"; then
        printf '%s\n' "$extracted" > "$out_json"
        ok="true"
        snippet="$(jq -c '.' "$out_json" | head -c 160)"
      else
        printf '%s\n' "$content" > "$out_json"
        snippet="$(head -c 160 "$out_json" | tr '\n' ' ')"
      fi
    fi
  else
    # keep raw server reply for inspection
    mv "$raw_json" "$out_json" 2>/dev/null || true
    snippet="$(head -c 160 "$out_json" 2>/dev/null | tr '\n' ' ')"
  fi

  printf "%s,%s,%s,\"%s\"\n" "$(basename "$img")" "$out_json" "$ok" "$snippet" >> "$CSV"
  echo ">> $(date '+%F %T') END   $base rc=$rc elapsed=${elapsed}s" >> "$LOG"

  if [[ "$ok" != "true" ]]; then
    return 1
  fi
  return 0
}

# launch workers
for IMG in "${FRAMES[@]}"; do
  # take token
  read -r -n1 _ <&9
  {
    if process_one "$IMG"; then
      :
    else
      : $(( FAILS+=1 )) 2>/dev/null || true
    fi
    : $(( PROCESSED+=1 )) 2>/dev/null || true
    printf "\rProcessed: %d / %d" "$PROCESSED" "$TOTAL_FRAMES"
    # return token
    echo >&9
  } &
done

wait
exec 9>&-   # close sem
echo

T1_PROC="$(now_ns)"

# =========================
# 3) Timings & summary
# =========================
EXTRACT_SEC="$(ns_to_sec $((T1_EXTRACT - T0_EXTRACT)))"
PROC_SEC="$(ns_to_sec $((T1_PROC - T0_PROC)))"
TOTAL_SEC="$(ns_to_sec $((T1_PROC - T0_EXTRACT)))"
PROC_FPS="$(safe_div "$TOTAL_FRAMES" "$PROC_SEC")"

{
  echo "Video:          $VIDEO"
  echo "Frames:         $TOTAL_FRAMES"
  echo "Target FPS:     $FPS"
  echo "Server:         $LLAMA_SERVER_URL"
  echo "Temp/MaxTok:    $TEMPERATURE / $MAX_TOKENS"
  echo "Frame Concur.:  $FRAME_CONCURRENCY"
  echo
  echo "Time (sec):"
  echo "  Extract:      $EXTRACT_SEC"
  echo "  Inference:    $PROC_SEC"
  echo "  Total:        $TOTAL_SEC"
  echo
  echo "Throughput:"
  echo "  Inference FPS: $PROC_FPS"
  echo
  echo "Failures:       $FAILS"
} | tee "$SUMMARY"

echo "TOTALS,$TOTAL_FRAMES,true,\"extract_sec=$EXTRACT_SEC;proc_sec=$PROC_SEC;total_sec=$TOTAL_SEC;proc_fps=$PROC_FPS;failures=$FAILS\"" >> "$CSV"

echo "[3/3] Done."
echo "Outputs:"
echo "• Per-frame JSON: $OUT_DIR"
echo "• Summary CSV:    $CSV"
echo "• Summary TXT:    $SUMMARY"
echo "• Log:            $LOG"

