#!/usr/bin/env bash
set -euo pipefail
# Usage: OUT_DIR=/path/to/out LLAMA_SERVER_URL=... ./infer_one_frame_http.sh <img>
: "${LLAMA_SERVER_URL:?export LLAMA_SERVER_URL first}"
: "${OUT_DIR:?export OUT_DIR to your out folder first}"

img="$1"
base="$(basename "$img" .jpg)"
out_json="$OUT_DIR/${base}.json"
mkdir -p "$OUT_DIR"  # ensure exists

tmpdir="$(mktemp -d)"
raw_file="$tmpdir/img.b64"
payload="$tmpdir/payload.json"
resp_file="$tmpdir/resp.json"

base64 -w0 "$img" > "$raw_file"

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

ok=false
if [[ "$http_code" == "200" ]]; then
  content="$(jq -r '.choices[0].message.content // .choices[0].text' "$resp_file" 2>/dev/null || true)"
  if [[ -n "$content" ]]; then
    printf '%s\n' "$content" > "$out_json"
    if jq -e . "$out_json" >/dev/null 2>&1; then ok=true; fi
  else
    cp -f "$resp_file" "$out_json"
  fi
else
  cp -f "$resp_file" "$out_json"
fi

rm -rf "$tmpdir"
"$ok"

