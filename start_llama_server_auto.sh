#!/usr/bin/env bash
set -euo pipefail

BIN="/mnt/nvme/mobileDetQwenn/llama.cpp/build/bin/llama-server"
MODEL="/mnt/nvme/mobileDetQwenn/llama.cpp/build/Qwen2.5-VL-7B-Instruct-Q4_K_M.gguf"
MPROJ="/mnt/nvme/mobileDetQwenn/llama.cpp/build/mmproj-Qwen2.5-VL-7B-Instruct-Q8_0.gguf"
HOST="127.0.0.1"
PORT="${PORT:-10085}"

# ---- Clean old processes & log
pkill -f '/llama.cpp/build/bin/llama-server' || true
: > server.log

# ---- Build args that your binary supports
ARGS=( -m "$MODEL" --mmproj "$MPROJ" -ngl 999 -c 1024 -n 64 -t 4 --host "$HOST" --port "$PORT" )
HELP="$("$BIN" --help 2>/dev/null || true)"

# Optional feature: parallel decode
if grep -q -- '--parallel ' <<<"$HELP"; then
  ARGS+=( --parallel 4 )
fi

# (Some builds have --timeout, harmless if present)
if grep -q -- '--timeout ' <<<"$HELP"; then
  ARGS+=( --timeout 600 )
fi

# (Your build likely does NOT have --slots; only add if shown)
if grep -q -- '--slots ' <<<"$HELP"; then
  ARGS+=( --slots 64 )
fi

echo "[*] Starting: $BIN ${ARGS[*]}" | tee -a server.log
nohup "$BIN" "${ARGS[@]}" > server.log 2>&1 & echo $! > server.pid
sleep 1

# ---- Confirm bind or print log head
if ss -ltnp | grep -q ":$PORT "; then
  echo "[*] Listening on http://$HOST:$PORT"
else
  echo "[!] Did not bind. Recent log:"
  sed -n '1,120p' server.log
  exit 1
fi

# Quick API probe (use supported endpoint)
if curl -fsS "http://$HOST:$PORT/v1/models" >/dev/null; then
  echo "[*] /v1/models OK"
else
  echo "[!] /v1/models probe failed; log head:"
  sed -n '1,120p' server.log
fi

