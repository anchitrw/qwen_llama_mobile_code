#!/usr/bin/env bash
set -euo pipefail

# =========================
# Usage
# =========================
# ./run_llama_frames.sh <video_path> [fps] [model_path] [mmproj_path] [cli_bin]
#
# Defaults:
#   FPS       = 1
#   MODEL     = $MODEL (env) or /mnt/nvme/mobileDetQwenLl/Qwen2.5-VL-7B-Instruct-Q4_K_M.gguf
#   MPROJ     = $MPROJ (env) or /mnt/nvme/mobileDetQwenLl/mmproj-Qwen2.5-VL-7B-Instruct-Q8_0.gguf
#   CLI_BIN   = $CLI_BIN (env) or /mnt/nvme/mobileDetQwenLl/llama.cpp/build/bin/llama-mtmd-cli
#
# The prompt asks ONLY for JSON:
# {"state":"object_in_hand|no_object_in_hand|hand_in_pocket","which_hand":"left|right|unknown","confidence":0-1,"reason":"<12 words>"}

if [[ $# -lt 1 ]]; then
  echo "Usage: $0 <video_path> [fps] [model_path] [mmproj_path] [cli_bin]"
  exit 1
fi

VIDEO="$1"
FPS="${2:-1}"

# Defaults for MODEL / MPROJ / CLI_BIN
DEFAULT_MODEL="/mnt/nvme/mobileDetQwenn/llama.cpp/build/Qwen2.5-VL-7B-Instruct-Q4_K_M.gguf"
DEFAULT_MPROJ="/mnt/nvme/mobileDetQwenn/llama.cpp/build/mmproj-Qwen2.5-VL-7B-Instruct-Q8_0.gguf"
DEFAULT_BIN="/mnt/nvme/mobileDetQwenn/llama.cpp/build/bin/llama-mtmd-cli"

MODEL="${3:-${MODEL:-$DEFAULT_MODEL}}"
MPROJ="${4:-${MPROJ:-$DEFAULT_MPROJ}}"
CLI_BIN="${5:-${CLI_BIN:-$DEFAULT_BIN}}"

# Optional: override the image flag in case your build uses a different name
IMAGE_FLAG="${IMAGE_FLAG:---image}"  # common is --image; alternatives seen: --image-file, --images

# =========================
# Sanity checks
# =========================
command -v ffmpeg >/dev/null 2>&1 || { echo "ffmpeg not found"; exit 1; }
[[ -f "$VIDEO" ]] || { echo "Video not found: $VIDEO"; exit 1; }
[[ -f "$MODEL" ]] || { echo "MODEL not found: $MODEL"; exit 1; }
[[ -f "$MPROJ" ]] || { echo "MPROJ not found: $MPROJ"; exit 1; }
[[ -x "$CLI_BIN" ]] || { echo "CLI binary not executable: $CLI_BIN"; exit 1; }

# Quick GGUF magic check (prints 47475546 if valid)
if ! head -c 4 "$MODEL" | xxd -p | grep -qi '^47475546'; then
  echo "WARN: MODEL may not be a valid GGUF (magic != GGUF)."
fi
if ! head -c 4 "$MPROJ" | xxd -p | grep -qi '^47475546'; then
  echo "WARN: MPROJ may not be a valid GGUF (magic != GGUF)."
fi

# =========================
# Workspace
# =========================
BASENAME="$(basename "$VIDEO")"          # e.g., clip name
NAME_NO_EXT="${BASENAME%.*}"
SAFE_NAME="$(echo "$NAME_NO_EXT" | tr -cs 'A-Za-z0-9._-' '_')"
STAMP="$(date +%Y%m%d_%H%M%S)"

WORKDIR="$(pwd)/frames_run_ll_${SAFE_NAME}__fps${FPS}_${STAMP}"
FRAMES_DIR="$WORKDIR/frames"
OUT_DIR="$WORKDIR/out"
CSV="$WORKDIR/results.csv"
LOG="$WORKDIR/run.log"

mkdir -p "$FRAMES_DIR" "$OUT_DIR"
echo "Workdir: $WORKDIR"
echo "MODEL:   $MODEL"
echo "MPROJ:   $MPROJ"
echo "BIN:     $CLI_BIN"
echo "FPS:     $FPS"

# =========================
# 1) Extract frames
# =========================
echo "[1/3] Extracting frames @ ${FPS} fps → $FRAMES_DIR"
ffmpeg -y -loglevel error -i "$VIDEO" -vf "fps=${FPS}" "$FRAMES_DIR/frame_%06d.jpg"

# =========================
# 2) Run llama-mtmd-cli for each frame
# =========================
echo "frame,json_path,ok,json_snippet" > "$CSV"
echo "[2/3] Running llama-mtmd-cli per frame" | tee -a "$LOG"

PROMPT='Return ONLY JSON: {"Check if there is mobile usage in frame. If yes, provide json with confidenceand reasoning."}'

shopt -s nullglob
count=0
for IMG in "$FRAMES_DIR"/*.jpg; do
  ((count++)) || true
  base="$(basename "$IMG" .jpg)"
  out_json="$OUT_DIR/${base}.json"
  tmp_out="$OUT_DIR/${base}.raw"

  # Run the CLI
  # Note: using long --prompt form for clarity; some builds also accept -p
  set +e
  "$CLI_BIN" \
    -m "$MODEL" \
    --mmproj "$MPROJ" \
    "$IMAGE_FLAG" "$IMG" \
    --prompt "$PROMPT" \
    > "$tmp_out" 2>>"$LOG"
  rc=$?
  set -e

  # Try to extract valid JSON from output
  ok="false"
  snippet=""

  if command -v jq >/dev/null 2>&1; then
    # First try direct parse (ideal case: model prints only JSON)
    if jq -e . "$tmp_out" >/dev/null 2>&1; then
      mv "$tmp_out" "$out_json"
      ok="true"
      snippet="$(jq -c '.' "$out_json" | head -c 160)"
    else
      # Greedy fallback: pull the first {...} block
      # shellcheck disable=SC2002
      extracted="$(cat "$tmp_out" | sed -n '/{/,/}/p')"
      if [[ -n "$extracted" ]]; then
        printf "%s\n" "$extracted" > "$out_json.tmp" || true
        if jq -e . "$out_json.tmp" >/dev/null 2>&1; then
          mv "$out_json.tmp" "$out_json"
          ok="true"
          snippet="$(jq -c '.' "$out_json" | head -c 160)"
          rm -f "$tmp_out"
        else
          rm -f "$out_json.tmp"
          mv "$tmp_out" "$out_json"   # keep raw for later inspection
          snippet="$(head -c 160 "$out_json" | tr '\n' ' ')"
        fi
      else
        mv "$tmp_out" "$out_json"     # keep raw for inspection
        snippet="$(head -c 160 "$out_json" | tr '\n' ' ')"
      fi
    fi
  else
    # jq not available: just store raw output as ".json"
    mv "$tmp_out" "$out_json"
    # naive 160-char preview
    snippet="$(head -c 160 "$out_json" | tr '\n' ' ')"
  fi

  printf "%s,%s,%s,\"%s\"\n" "$(basename "$IMG")" "$out_json" "$ok" "$snippet" >> "$CSV"
  printf "\rProcessed: %d" "$count"
done
echo
echo "[3/3] Done."

echo "Outputs:"
echo "• Per-frame JSON: $OUT_DIR"
echo "• Summary CSV:    $CSV"
echo "• Log:            $LOG"

echo
echo "Tip:"
echo "- If you see 'invalid argument' for the image flag, rebuild from llama.cpp and run:"
echo "    $CLI_BIN --help | grep -i image"
echo "  Then set IMAGE_FLAG to what your binary expects, e.g.:"
echo "    export IMAGE_FLAG=--image-file"

