#!/usr/bin/env bash
set -euo pipefail
# Usage: ./call_llama_once.sh /path/to/frame.jpg
# Requires:
#   export LLAMA_SERVER_URL="http://127.0.0.1:10080/v1/chat/completions"
# Tools: jq, curl, coreutils

: "${LLAMA_SERVER_URL:?export LLAMA_SERVER_URL, e.g. http://127.0.0.1:10080/v1/chat/completions}"
IMG="${1:?Pass an image path}"
[[ -f "$IMG" ]] || { echo "No such file: $IMG" >&2; exit 1; }

PROMPT='Return ONLY JSON: {"state":"object_in_hand|no_object_in_hand|hand_in_pocket","which_hand":"left|right|unknown","confidence":0-1,"reason":"<12 words>"}'

TMPDIR="$(mktemp -d)"
B64_FILE="$TMPDIR/img.b64"
PAYLOAD="$TMPDIR/payload.json"
RESP="$TMPDIR/resp.json"

# base64 → file (avoid ARG_MAX)
base64 -w0 "$IMG" > "$B64_FILE"

# build payload using --rawfile (safe for large data)
jq -n \
  --arg model "llama" \
  --arg prompt "$PROMPT" \
  --rawfile b64 "$B64_FILE" \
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
' > "$PAYLOAD"

HTTP_CODE=$(
  curl -sS -o "$RESP" \
    -H "Content-Type: application/json" \
    --data-binary @"$PAYLOAD" \
    --max-time 300 \
    -w '%{http_code}' \
    "$LLAMA_SERVER_URL"
)

if [[ "$HTTP_CODE" != "200" ]]; then
  echo "HTTP $HTTP_CODE — server replied:" >&2
  if [[ -s "$RESP" ]]; then cat "$RESP" >&2; else echo "(empty body)" >&2; fi
  exit 1
fi

# Some builds return .choices[0].text; others chat .message.content
jq -r '.choices[0].message.content // .choices[0].text' "$RESP"

