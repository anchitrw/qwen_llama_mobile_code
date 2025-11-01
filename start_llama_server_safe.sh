#!/usr/bin/env bash
set -euo pipefail

# ========= User paths (adjust if needed) =========
BIN="/mnt/nvme/mobileDetQwenn/llama.cpp/build/bin/llama-server"
MODEL="/mnt/nvme/mobileDetQwenn/llama.cpp/build/Qwen2.5-VL-7B-Instruct-Q4_K_M.gguf"
MPROJ="/mnt/nvme/mobileDetQwenn/llama.cpp/build/mmproj-Qwen2.5-VL-7B-Instruct-Q8_0.gguf"

# Host/Port (PORT env may override; otherwise auto-pick free)
HOST="${HOST:-127.0.0.1}"
PORT="${PORT:-}"

# ========= Sanity checks =========
[[ -x "$BIN" ]]    || { echo "ERR: server binary not found/executable: $BIN"; exit 1; }
[[ -f "$MODEL" ]]  || { echo "ERR: MODEL not found: $MODEL"; exit 1; }
[[ -f "$MPROJ" ]]  || { echo "ERR: MPROJ not found: $MPROJ"; exit 1; }

# Ensure --mmproj is actually supported
HELP="$("$BIN" --help 2>/dev/null || true)"
if ! grep -qE '^\s*--mmproj(\s|=)' <<<"$HELP"; then
  echo "ERR: This llama-server build does not support --mmproj (multimodal). Rebuild with vision/mt support."
  exit 1
fi

# ========= Clean old servers & log =========
pkill -f '/llama.cpp/build/bin/llama-server' >/dev/null 2>&1 || true
: > server.log

# ========= Pick a free port if not provided =========
pick_free_port() {
  for p in $(seq 10080 10120); do
    if ! ss -ltn | grep -q ":$p "; then
      echo "$p"; return 0
    fi
  done
  # Fallback to a high port if the range is busy
  echo "18085"
}
if [[ -z "${PORT}" ]]; then
  PORT="$(pick_free_port)"
fi
echo "[*] Using HOST=$HOST PORT=$PORT"

# ========= Build args (only options your binary supports) =========
ARGS=( -m "$MODEL" --mmproj "$MPROJ" -ngl 999 -c 1024 -n 64 -t 4 --host "$HOST" --port "$PORT" )

# Add --parallel if truly supported (anchor at line start)
if grep -qE '^\s*--parallel(\s|=)' <<<"$HELP"; then
  ARGS+=( --parallel 4 )
fi

# Add --timeout if supported
if grep -qE '^\s*--timeout(\s|=)' <<<"$HELP"; then
  ARGS+=( --timeout 600 )
fi

# (Do NOT add --slots unless supported; many builds don't)
# if grep -qE '^\s*--slots(\s|=)' <<<"$HELP"; then
#   ARGS+=( --slots 64 )
# fi

# ========= Start server =========
echo "[*] Starting: $BIN ${ARGS[*]}" | tee -a server.log
nohup "$BIN" "${ARGS[@]}" > server.log 2>&1 & echo $! > server.pid
sleep 1

# ========= Confirm bind or print log head =========
if ss -ltnp | grep -q ":$PORT "; then
  echo "[*] Listening on http://$HOST:$PORT"
else
  echo "[!] Did not bind. Recent log:"
  sed -n '1,160p' server.log
  exit 1
fi

# ========= Probe API =========
if curl -fsS "http://$HOST:$PORT/v1/models" >/dev/null; then
  echo "[*] /v1/models OK"
else
  echo "[!] /v1/models probe failed; recent log:"
  sed -n '1,160p' server.log
  exit 1
fi

# ========= Output client env for convenience =========
echo
echo "Export this for your client/runner:"
echo "  export LLAMA_SERVER_URL=\"http://$HOST:$PORT/v1/chat/completions\""
echo "  export TEMPERATURE=0.0   # deterministic"
echo "  export MAX_TOKENS=128"
echo "  export FRAME_CONCURRENCY=3"
echo
echo "Server PID: $(cat server.pid)"
echo "Log: server.log"

