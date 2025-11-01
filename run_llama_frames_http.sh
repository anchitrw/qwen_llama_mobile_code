#!/usr/bin/env bash
set -euo pipefail
# Usage:
#   ./run_llama_frames_http.sh <video_path> [fps] [frame_concurrency]
#
# Env:
#   LLAMA_SERVER_URL must be set (chat/completions endpoint)
#   FFMPEG=ffmpeg (override if needed)
#
# Output (under $PWD):
#   frames_run_ll_<safe_name>__fps<fps>_<stamp>/
#     ├─ frames/            # extracted jpg frames
#     ├─ out/               # per-frame *.json (model content)
#     ├─ run.log            # detailed log
#     ├─ results.csv        # frame,json_path,ok,json_snippet
#     └─ elapsed.txt        # total processing time (sec)

: "${LLAMA_SERVER_URL:?export LLAMA_SERVER_URL first (e.g. http://127.0.0.1:10080/v1/chat/completions)}"

VIDEO="${1:?video path required}"
FPS="${2:-1}"
FRAME_CONCURRENCY="${3:-2}"
FFMPEG="${FFMPEG:-ffmpeg}"

[[ -f "$VIDEO" ]] || { echo "Video not found: $VIDEO" >&2; exit 1; }
command -v "$FFMPEG" >/dev/null 2>&1 || { echo "ffmpeg not found" >&2; exit 1; }
command -v jq >/dev/null 2>&1 || { echo "jq not found" >&2; exit 1; }
command -v base64 >/dev/null 2>&1 || { echo "base64 not found" >&2; exit 1; }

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

# timing
t0=$(date +%s)

# 1) Extract frames
echo "[1/3] Extracting frames @ ${FPS} fps → $FRAMES_DIR" | tee -a "$RUNLOG"
"$FFMPEG" -y -loglevel error -i "$VIDEO" -vf "fps=${FPS}" "$FRAMES_DIR/frame_%06d.jpg"

# 2) Per-frame inference (optionally parallel)
echo "frame,json_path,ok,json_snippet" > "$CSV"
echo "[2/3] Inference per frame (concurrency=$FRAME_CONCURRENCY)" | tee -a "$RUNLOG"

# function for one frame (runs in subshell for xargs -P)
infer_one_frame() {
  local img="$1"
  local out_json="$2"
  local tmpdir raw_file payload resp_file http_code content ok snippet

  tmpdir="$(mktemp -d)"
  raw_file="$tmpdir/img.b64"
  payload="$tmpdir/payload.json"
  resp_file="$tmpdir/resp.json"

  base64 -w0 "$img" > "$raw_file"

  # build payload
  jq -n \
    --arg model "llama" \
    --arg prompt 'Return ONLY JSON: {"state":"object_in_hand|no_object_in_hand|hand_in_pocket","which_hand":"left|right|unknown","confidence":0-1,"reason":"<12 words>"}' \
    --rawfile b64 "$raw_file" \
    --argjson temperature 0.0 \
    --argjson top_p 1.0 \
    --argjson seed 1337 \
    --argjson max_tokens 128 '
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
    max_tokens: $max_tokens
  }
  ' > "$payload"

  http_code=$(
    curl -sS -o "$resp_file" \
      -H "Content-Type: application/json" \
      --data-binary @"$payload" \
      --max-time 300 \
      -w '%{http_code}' \
      "$LLAMA_SERVER_URL" || true
  )

  ok="false"
  if [[ "$http_code" == "200" ]]; then
    # extract the model's JSON line (string)
    content="$(jq -r '.choices[0].message.content // .choices[0].text' "$resp_file" 2>/dev/null || true)"
    if [[ -n "$content" ]]; then
      printf '%s\n' "$content" > "$out_json"
      # validate JSON
      if jq -e . "$out_json" >/dev/null 2>&1; then
        ok="true"
        snippet="$(jq -c '.' "$out_json" | head -c 160)"
      else
        snippet="$(head -c 160 "$out_json" | tr '\n' ' ')"
      fi
    else
      # keep raw response for inspection
      cp -f "$resp_file" "$out_json"
      snippet="$(head -c 160 "$out_json" | tr '\n' ' ')"
    fi
  else
    # error: keep raw body for inspection
    cp -f "$resp_file" "$out_json"
    snippet="$(head -c 160 "$out_json" | tr '\n' ' ')"
  fi

  printf "%s,%s,%s,\"%s\"\n" "$(basename "$img")" "$out_json" "$ok" "$snippet" >> "$CSV"
  rm -rf "$tmpdir"
}

export LLAMA_SERVER_URL
export -f infer_one_frame

# run with xargs -P for per-video parallel frames
find "$FRAMES_DIR" -type f -name '*.jpg' -print0 \
| sort -z \
| xargs -0 -I{} -P "$FRAME_CONCURRENCY" bash -c '
  img="{}"
  base="$(basename "$img" .jpg)"
  out_json="'"$OUT_DIR"'/${base}.json"
  infer_one_frame "$img" "$out_json"
'

# 3) timing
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

