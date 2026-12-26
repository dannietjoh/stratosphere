#!/usr/bin/env bash
# Starts the standalone Qwen-Image image server (image_server.py), completely apart from the Strata chat
# server.  Usage:
#   ./image-server.sh [config.yaml]          run it in the foreground
#   ./image-server.sh --stop [config.yaml]   stop the running server (via its PID file)
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
STOP=0
if [[ "${1:-}" == "--stop" ]]; then STOP=1; shift; fi
CONFIG="${1:-$HERE/../config/image-server.yaml}"

if [[ $STOP == 1 ]]; then
  PF="$(python3 - "$CONFIG" "$HERE/.." <<'PY' 2>/dev/null || true
import os, sys, tempfile
sys.path.insert(0, sys.argv[2])
import yamlite
try:
    cfg = yamlite.load(sys.argv[1])
    if not isinstance(cfg, dict):
        cfg = {}
except Exception:
    cfg = {}
print(cfg.get("pid_file") or os.path.join(tempfile.gettempdir(), "strata-image-server",
                                          str(cfg.get("port") or 18082) + ".pid"))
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
  echo "no config at $CONFIG (copy config/image-server.example.yaml and fill it in)" >&2
  exit 1
fi
exec python3 "$HERE/image_server.py" --config "$CONFIG"