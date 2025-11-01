#!/usr/bin/env bash
# describe_mobile_usenewlocsern1_http.sh  (CSV-postpass, race-proof)
# Usage:
#   ./describe_mobile_usenewlocsern1_http.sh <video_path> [fps=1] [frame_concurrency=2]
#
# Requires:
#   export LLAMA_SERVER_URL="http://127.0.0.1:10080/v1/chat/completions"
# Tools: bash ≥4.3, ffmpeg, jq, curl, coreutils

set -euo pipefail
unset BASH_ENV ENV

: "${LLAMA_SERVER_URL:?export LLAMA_SERVER_URL first (e.g. http://127.0.0.1:10080/v1/chat/completions)}"

VIDEO="${1:?video path required}"
FPS="${2:-1}"
FRAME_CONCURRENCY="${3:-2}"
FFMPEG="${FFMPEG:-ffmpeg}"

[[ -f "$VIDEO" ]] || { echo "Video not found: $VIDEO" >&2; exit 1; }
command -v "$FFMPEG" >/dev/null 2>&1 || { echo "ffmpeg not found" >&2; exit 1; }
command -v jq      >/dev/null 2>&1 || { echo "jq not found" >&2; exit 1; }
command -v curl    >/dev/null 2>&1 || { echo "curl not found" >&2; exit 1; }
command -v base64  >/dev/null 2>&1 || { echo "base64 not found" >&2; exit 1; }

BASENAME="$(basename "$VIDEO")"
NAME_NO_EXT="${BASENAME%.*}"
SAFE_NAME="$(echo "$NAME_NO_EXT" | tr -cs 'A-Za-z0-9._-' '_')"
STAMP="$(date +%Y%m%d_%H%M%S)"

WORKDIR="$(pwd)/frames_run_ll_${SAFE_NAME}__fps${FPS}_${STAMP}"
FRAMES_DIR="$WORKDIR/frames"
OUT_DIR="$WORKDIR/out"
CSV="$WORKDIR/results.csv"
RUNLOG="$WORKDIR/run.log"
ELAPSED="$WORKDIR/elapsed.txt"

mkdir -p "$FRAMES_DIR" "$OUT_DIR"

echo "Workdir: $WORKDIR"
echo "Server:  $LLAMA_SERVER_URL"
echo "FPS:     $FPS"
echo "Video:   $VIDEO"

t0=$(date +%s)

echo "[1/3] Extracting frames @ ${FPS} fps → $FRAMES_DIR" | tee -a "$RUNLOG"
"$FFMPEG" -y -loglevel error -i "$VIDEO" -vf "fps=${FPS}" "$FRAMES_DIR/frame_%06d.jpg"

echo "[2/3] Inference per frame (concurrency=$FRAME_CONCURRENCY)" | tee -a "$RUNLOG"

PROMPT='Return ONLY JSON: "Check if there is mobile usage in frame. Provide json with reasoning."'

active_jobs=0
rc_any=0

process_one_frame() (
  set -euo pipefail
  img="$1"
  base="$(basename "$img" .jpg)"
  out_json="$OUT_DIR/${base}.json"
  line_file="$OUT_DIR/${base}.csvline"

  tmpdir="$(mktemp -d)"
  raw_file="$tmpdir/img.b64"
  payload="$tmpdir/payload.json"
  resp_file="$tmpdir/resp.json"

  base64 -w0 "$img" > "$raw_file"

  jq -n \
    --arg model "llama" \
    --arg prompt "$PROMPT" \
    --rawfile b64 "$raw_file" \
    --argjson temperature 0.0 \
    --argjson top_p 1.0 \
    --argjson seed 1337 \
    --argjson max_tokens 64 '
  {
    model: $model,
    messages: [{
      role: "user",
      content: [
        {type:"text", text: ("Return ONLY valid one-line JSON:\n" + $prompt)},
        {type:"image_url", image_url:{url: ("data:image/jpeg;base64," + ($b64|tostring))}}
      ]
    }],
    temperature: $temperature,
    top_p: $top_p,
    seed: $seed,
    max_tokens: $max_tokens,
    response_format: {type:"json_object"}
  }' > "$payload"

  http_code=$(
    curl -sS -o "$resp_file" \
      -H "Content-Type: application/json" \
      --data-binary @"$payload" \
      --max-time 300 \
      -w '%{http_code}' \
      "$LLAMA_SERVER_URL" || true
  )

  ok=false
  snippet=""
  if [[ "$http_code" == "200" ]]; then
    content="$(jq -r '.choices[0].message.content // .choices[0].text' "$resp_file" 2>/dev/null || true)"
    if [[ -n "$content" ]]; then
      printf '%s\n' "$content" > "$out_json"
      if jq -e . "$out_json" >/dev/null 2>&1; then
        ok=true
        snippet="$(jq -c '.' "$out_json" | head -c 160)"
      else
        snippet="$(head -c 160 "$out_json" | tr '\n' ' ')"
      fi
    else
      cp -f "$resp_file" "$out_json"
      snippet="$(head -c 160 "$out_json" | tr '\n' ' ')"
    fi
  else
    cp -f "$resp_file" "$out_json"
    snippet="$(head -c 160 "$out_json" | tr '\n' ' ')"
  fi

  # write the CSV line to a sidecar file (avoids races)
  printf "%s,%s,%s,\"%s\"\n" "$(basename "$img")" "$out_json" "$ok" "$snippet" > "$line_file"

  rm -rf "$tmpdir"
)

shopt -s nullglob
for img in "$FRAMES_DIR"/*.jpg; do
  while (( active_jobs >= FRAME_CONCURRENCY )); do
    if ! wait -n; then rc_any=1; fi
    active_jobs=$((active_jobs - 1))
  done
  process_one_frame "$img" >>"$RUNLOG" 2>&1 &
  active_jobs=$((active_jobs + 1))
done
while (( active_jobs > 0 )); do
  if ! wait -n; then rc_any=1; fi
  active_jobs=$((active_jobs - 1))
done

# --- Post-pass: assemble results.csv deterministically ---
echo "frame,json_path,ok,json_snippet" > "$CSV"
# if .csvline files exist, use them; else synthesize from .json
if compgen -G "$OUT_DIR/*.csvline" >/dev/null; then
  # sort by frame name for stable order
  find "$OUT_DIR" -maxdepth 1 -type f -name '*.csvline' -print0 \
    | sort -z \
    | xargs -0 -I{} cat "{}" >> "$CSV"
else
  # fallback: build lines from jsons if sidecars missing
  for j in $(ls -1 "$OUT_DIR"/*.json 2>/dev/null | sort); do
    frame="$(basename "$j" .json).jpg"
    ok="false"
    if jq -e . "$j" >/dev/null 2>&1; then ok="true"; fi
    snippet="$(jq -c '.' "$j" 2>/dev/null | head -c 160 || head -c 160 "$j" | tr '\n' ' ')"
    printf "%s,%s,%s,\"%s\"\n" "$frame" "$j" "$ok" "$snippet" >> "$CSV"
  done
fi

t1=$(date +%s)
elapsed=$((t1 - t0))
echo "$elapsed" > "$ELAPSED"

echo "[3/3] Done. Total seconds: $elapsed" | tee -a "$RUNLOG"
echo
echo "Outputs:"
echo "• Per-frame JSON: $OUT_DIR"
echo "• Summary CSV:    $CSV"
echo "• Log:            $RUNLOG"
echo "• Elapsed (s):    $(cat "$ELAPSED")"

exit "$rc_any"

