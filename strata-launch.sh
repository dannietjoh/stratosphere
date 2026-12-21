#!/usr/bin/env bash
#
# strata-launch.sh — bash equivalent of strata-launch.ps1.
#
# Launches a Strata model instance with all parameters sourced from a JSON
# config file. Mirrors strata-launch.ps1 field for field, including the
# --api-key-env handling that keeps API keys off the command line.
#
# Usage:
#   ./strata-launch.sh <config> [--console]
#
# Config resolution:
#   * An absolute path (POSIX "/..." or Windows-style "D:\..." / "D:/...")
#     is used as-is.
#   * Otherwise the name is resolved against $STRATA_CONFIG_DIR, which
#     defaults to $HOME/.config/strata.
#
# Dependencies: bash 3.2+, python3 (JSON parsing), strata on PATH.

set -euo pipefail

usage() {
    cat <<'USAGE'
Usage: strata-launch.sh <config> [options]

Launches a Strata model instance; all parameters are sourced from a JSON
config file (the bash equivalent of strata-launch.ps1).

Arguments:
  <config>      Config file name, resolved against $STRATA_CONFIG_DIR
                (default: ~/.config/strata), or an absolute path (POSIX or
                Windows-style).

Options:
  --console     Force noTui off (launch with the console/TUI) regardless of
                the config. (-Console is accepted as an alias.)
  -h, --help    Show this help and exit.

Environment:
  STRATA_CONFIG_DIR   Directory that relative config names are resolved
                      against.

Requires: bash 3.2+, python3 (JSON parsing), strata on PATH.
USAGE
}

config_arg=""
console=0

while [[ $# -gt 0 ]]; do
    case "$1" in
        --console|-Console)
            console=1
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        -*)
            echo "Unknown option: $1" >&2
            usage >&2
            exit 2
        ;;
        *)
            if [[ -n "$config_arg" ]]; then
                echo "Unexpected extra argument: $1" >&2
                usage >&2
                exit 2
            fi
            config_arg="$1"
            shift
        ;;
    esac
done

if [[ -z "$config_arg" ]]; then
    echo "Error: a config file name or path is required." >&2
    usage >&2
    exit 2
fi

config_dir="${STRATA_CONFIG_DIR:-$HOME/.config/strata}"
if [[ "$config_arg" == /* || "$config_arg" =~ ^[A-Za-z]:[\\/] ]]; then
    config_path="$config_arg"
else
    config_path="$config_dir/$config_arg"
fi

if [[ ! -f "$config_path" ]]; then
    echo "Config file not found: $config_path" >&2
    exit 1
fi

if ! command -v python3 >/dev/null 2>&1; then
    echo "python3 is required for JSON parsing but was not found on PATH." >&2
    exit 1
fi

# Parse the config with python3 into flat "kind<TAB>..." lines:
#   KEY<TAB>value              a present scalar field
#   ENV<TAB>name<TAB>value     one entry of the "env" object
# Absent, null, false and empty-string fields are omitted, mirroring
# PowerShell truthiness. Values are stringified (numbers stay exact).
if ! parsed="$(python3 - "$config_path" <<'PARSER'
import json
import sys

try:
    with open(sys.argv[1], encoding="utf-8-sig") as handle:
        config = json.load(handle)
except Exception as error:
    sys.exit("config is not valid JSON: %s" % error)

if not isinstance(config, dict):
    sys.exit("config root must be a JSON object")

def stringify(value):
    if isinstance(value, bool):
        return "true" if value else "false"
    return str(value)

SCALARS = (
    "model", "context", "access", "listen", "port",
    "apiKeyEnv", "apiKey", "family", "savePreset",
    "noTui", "yes", "gpu", "kv", "mtp",
    "kv-resident", "expert-cache", "prefill",
    "spec", "spec-min-p", "vram-reserve-mib",
)

out = []
for key in SCALARS:
    if key not in config:
        continue
    value = config[key]
    if value is None:
        continue
    if isinstance(value, bool) and not value:
        continue
    if isinstance(value, str) and value == "":
        continue
    out.append("%s\t%s" % (key, stringify(value)))

env = config.get("env")
if isinstance(env, dict):
    for name, value in env.items():
        text = "" if value is None else stringify(value)
        out.append("ENV\t%s\t%s" % (name, text))

sys.stdout.write("\n".join(out))
PARSER
)"; then
    echo "Failed to parse config file as JSON: $config_path" >&2
    exit 1
fi

# Field lookups over the parsed buffer. Plain awk keeps this bash-3.2-safe.
cfg_get() {
    awk -F '\t' -v key="$1" '$1 == key { print $2; exit }' <<<"$parsed"
}

env_get() {
    awk -F '\t' -v name="$1" '$1 == "ENV" && $2 == name { print $3; exit }' <<<"$parsed"
}

env_names() {
    awk -F '\t' '$1 == "ENV" { print $2 }' <<<"$parsed"
}

for required in model context; do
    if [[ -z "$(cfg_get "$required")" ]]; then
        echo "Config file is missing required parameter: $required" >&2
        exit 1
    fi
done

arguments=(launch --model "$(cfg_get model)" --context "$(cfg_get context)")

access="$(cfg_get access)"
if [[ -n "$access" ]]; then
    arguments+=(--access "$access")
fi
listen="$(cfg_get listen)"
if [[ -n "$listen" ]]; then
    arguments+=(--listen "$listen")
fi
port="$(cfg_get port)"
if [[ -n "$port" ]]; then
    arguments+=(--port "$port")
fi

# API key: handed to strata via --api-key-env so the key never appears in the
# process command line (which is readable by every process on the machine).
# `apiKeyEnv` names an environment variable that already holds the key (e.g. a
# user or machine variable); `apiKey` holds the key itself and is exported as
# STRATA_API_KEY for this launch. apiKeyEnv wins when both are set.
api_key_env="$(cfg_get apiKeyEnv)"
api_key="$(cfg_get apiKey)"
if [[ -n "$api_key_env" ]]; then
    arguments+=(--api-key-env "$api_key_env")
elif [[ -n "$api_key" ]]; then
    export STRATA_API_KEY="$api_key"
    arguments+=(--api-key-env STRATA_API_KEY)
fi

family="$(cfg_get family)"
if [[ -n "$family" ]]; then
    arguments+=(--family "$family")
fi
save_preset="$(cfg_get savePreset)"
if [[ -n "$save_preset" ]]; then
    arguments+=(--save-preset "$save_preset")
fi
no_tui="$(cfg_get noTui)"
if [[ "$no_tui" == "true" && $console -eq 0 ]]; then
    arguments+=(--no-tui)
fi
if [[ "$(cfg_get yes)" == "true" ]]; then
    arguments+=(--yes)
fi
gpu="$(cfg_get gpu)"
if [[ -n "$gpu" ]]; then
    arguments+=(--gpu "$gpu")
fi
kv="$(cfg_get kv)"
if [[ -n "$kv" ]]; then
    arguments+=(--kv "$kv")
fi
mtp="$(cfg_get mtp)"
if [[ -n "$mtp" ]]; then
    arguments+=(--mtp "$mtp")
fi

# Advanced engine settings: handed to the engine through the CLI's --set
# KEY=VALUE passthrough. Only passed when the key is present in the config.
for key in kv-resident expert-cache prefill spec spec-min-p vram-reserve-mib; do
    value="$(cfg_get "$key")"
    if [[ -n "$value" ]]; then
        arguments+=(--set "$key=$value")
    fi
done

# Optionally set environment variables for the launch from the config's "env"
# object. Names that cannot be exported are skipped with a warning.
while IFS= read -r name; do
    [[ -n "$name" ]] || continue
    value="$(env_get "$name")"
    if ! export "$name=$value" 2>/dev/null; then
        echo "Warning: skipping invalid environment variable name: $name" >&2
    fi
done < <(env_names)

set +e
strata "${arguments[@]}"
rc=$?
set -e

if [[ $rc -ne 0 ]]; then
    echo "Strata exited with code $rc." >&2
    exit "$rc"
fi
