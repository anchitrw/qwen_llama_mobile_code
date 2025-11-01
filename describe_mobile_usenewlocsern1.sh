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
# Output folders/files:
#   frames_run_ll_<NAME>__fps<FPS>_<STAMP>/
#     ├── frames/        (extracted JPGs)
#     ├── out/           (per-frame *.json or raw output)
#     ├── results.csv    (frame,json_path,ok,json_snippet + TOTALS row)
#     ├── summary.txt    (human-readable timings/throughput)
#     └── run.log        (stderr / diagnostics)
#
# The prompt asks ONLY for JSON (strict). Adjust as you like.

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
IMAGE_FLAG="${IMAGE_FLAG:---image}"  # alternatives seen: --image-file, --images

# ---- timing helpers ----
now_ns() { date +%s%N; }
ns_to_sec() { awk -v ns="$1" 'BEGIN{ printf "%.3f", ns/1e9 }'; }
safe_div() { awk -v a="$1" -v b="$2" 'BEGIN{ if (b>0) printf "%.3f", a/b; else print "0.000" }'; }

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
SUMMARY="$WORKDIR/summary.txt"

mkdir -p "$FRAMES_DIR" "$OUT_DIR"
echo "Workdir: $WORKDIR"
echo "MODEL:   $MODEL"
echo "MPROJ:   $MPROJ"
echo "BIN:     $CLI_BIN"
echo "FPS:     $FPS"

# =========================
# 1) Extract frames
# =========================
T0_EXTRACT_NS="$(now_ns)"
echo "[1/3] Extracting frames @ ${FPS} fps → $FRAMES_DIR"
ffmpeg -y -loglevel error -i "$VIDEO" -vf "fps=${FPS}" "$FRAMES_DIR/frame_%06d.jpg"
T1_EXTRACT_NS="$(now_ns)"

# =========================
# 2) Run llama-mtmd-cli for each frame
# =========================
echo "frame,json_path,ok,json_snippet" > "$CSV"
echo "[2/3] Running llama-mtmd-cli per frame" | tee -a "$LOG"

# Strict JSON-only prompt
PROMPT=$'You are a vision JSON generator. Return ONLY valid, single-line JSON with this schema and nothing else:\n{"state":"object_in_hand|no_object_in_hand|hand_in_pocket","which_hand":"left|right|unknown","confidence":0.0-1.0,"reason":"<12 words>"}'

shopt -s nullglob
count=0
T0_PROC_NS="$(now_ns)"     # start inference timing
for IMG in "$FRAMES_DIR"/*.jpg; do
  ((count++)) || true
  base="$(basename "$IMG" .jpg)"
  out_json="$OUT_DIR/${base}.json"
  tmp_out="$OUT_DIR/${base}.raw"

  # Run the CLI (capture stdout to raw; stderr -> log)
  set +e
  "$CLI_BIN" \
    -m "$MODEL" \
    --mmproj "$MPROJ" \
    "$IMAGE_FLAG" "$IMG" \
    --prompt "$PROMPT" \
    > "$tmp_out" 2>>"$LOG"
  rc=$?
  set -e

  ok="false"
  snippet=""

  if command -v jq >/dev/null 2>&1; then
    # Ideal: model emits only JSON
    if jq -e . "$tmp_out" >/dev/null 2>&1; then
      mv "$tmp_out" "$out_json"
      ok="true"
      snippet="$(jq -c '.' "$out_json" | head -c 160)"
    else
      # Fallback: grab first {...} block heuristically
      extracted="$(sed -n '/{/,/}/p' "$tmp_out")"
      if [[ -n "$extracted" ]]; then
        printf "%s\n" "$extracted" > "$out_json.tmp" || true
        if jq -e . "$out_json.tmp" >/dev/null 2>&1; then
          mv "$out_json.tmp" "$out_json"
          ok="true"
          snippet="$(jq -c '.' "$out_json" | head -c 160)"
          rm -f "$tmp_out"
        else
          rm -f "$out_json.tmp"
          mv "$tmp_out" "$out_json"   # keep raw for inspection
          snippet="$(head -c 160 "$out_json" | tr '\n' ' ')"
        fi
      else
        mv "$tmp_out" "$out_json"     # keep raw for inspection
        snippet="$(head -c 160 "$out_json" | tr '\n' ' ')"
      fi
    fi
  else
    # jq unavailable: keep raw
    mv "$tmp_out" "$out_json"
    snippet="$(head -c 160 "$out_json" | tr '\n' ' ')"
  fi

  printf "%s,%s,%s,\"%s\"\n" "$(basename "$IMG")" "$out_json" "$ok" "$snippet" >> "$CSV"
  printf "\rProcessed: %d" "$count"
done
T1_PROC_NS="$(now_ns)"     # end inference timing
echo

# =========================
# 3) Timings & summary
# =========================
T_TOTAL_END_NS="$(now_ns)"

EXTRACT_SEC="$(ns_to_sec $((T1_EXTRACT_NS - T0_EXTRACT_NS)))"
PROC_SEC="$(ns_to_sec $((T1_PROC_NS - T0_PROC_NS)))"
TOTAL_SEC="$(ns_to_sec $((T_TOTAL_END_NS - T0_EXTRACT_NS)))"
PROC_FPS="$(safe_div "$count" "$PROC_SEC")"

{
  echo "Video:          $VIDEO"
  echo "Frames:         $count"
  echo "Target FPS:     $FPS"
  echo "Model:          $MODEL"
  echo "mmproj:         $MPROJ"
  echo
  echo "Time (sec):"
  echo "  Extract:      $EXTRACT_SEC"
  echo "  Inference:    $PROC_SEC"
  echo "  Total:        $TOTAL_SEC"
  echo
  echo "Throughput:"
  echo "  Inference FPS: $PROC_FPS"
} | tee "$SUMMARY"

# Append totals as a parseable CSV row
echo "TOTALS,$count,true,\"extract_sec=$EXTRACT_SEC;proc_sec=$PROC_SEC;total_sec=$TOTAL_SEC;proc_fps=$PROC_FPS\"" >> "$CSV"

# =========================
# 4) Final notes
# =========================
echo "[3/3] Done."
echo
echo "Outputs:"
echo "• Per-frame JSON: $OUT_DIR"
echo "• Summary CSV:    $CSV"
echo "• Summary TXT:    $SUMMARY"
echo "• Log:            $LOG"
echo
echo "Tips:"
echo "- If you see an image-flag error, check:"
echo "    $CLI_BIN --help | grep -i image"
echo "  and set: export IMAGE_FLAG=--image-file (or similar)."

