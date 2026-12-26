#!/usr/bin/env bash
# Starts the standalone Qwen-Image image server (image_server.py), completely apart from the Strata chat
# server.  Usage:
#   ./start-image-server.sh [config.json]          run it in the foreground
#   ./start-image-server.sh --stop [config.json]   stop the running server (via its PID file)
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
STOP=0
if [[ "${1:-}" == "--stop" ]]; then STOP=1; shift; fi
CONFIG="${1:-$HERE/../config/image-server.json}"

if [[ $STOP == 1 ]]; then
  PF="$(python3 - "$CONFIG" <<'PY' 2>/dev/null || true
import json, os, sys, tempfile
try:
    cfg = json.load(open(sys.argv[1]))
except Exception:
    cfg = {}
print(cfg.get("pid_file") or os.path.join(tempfile.gettempdir(), "strata-image-server",
                                          str(cfg.get("port") or 18081) + ".pid"))
PY
)"
  if [[ -n "$PF" && -f "$PF" ]]; then
    kill "$(cat "$PF")" 2>/dev/null || true
    rm -f "$PF"
    echo "stopped the image server"
    exit 0
  fi
  echo "no PID file at '${PF:-?}'; the server may not be running" >&2
  exit 1
fi

if [[ ! -f "$CONFIG" ]]; then
  echo "no config at $CONFIG (copy config/image-server.example.json and fill it in)" >&2
  exit 1
fi
exec python3 "$HERE/image_server.py" --config "$CONFIG"