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
  --console          Force noTui off (launch with the console/TUI) regardless
                     of the config. (-Console is accepted as an alias.)
  --no-engine-swap   Skip the engine-package check that keeps the installed
                     main engine compatible with the configured GPU.
  --dry-run          Print what the launcher would do — including any
                     engine-package swap — without moving anything and
                     without launching.
  -h, --help         Show this help and exit.

Environment:
  STRATA_CONFIG_DIR        Directory that relative config names are resolved
                           against.
  STRATA_COMPONENTS_DIR    Directory that Strata's engine packages live in;
                           used to look up GPU names (default:
                           ~/.local/share/strata/components, honouring
                           XDG_DATA_HOME).
  STRATA_DEVICE_EXE        Path to the strata-device helper to run directly,
                           bypassing the engine-package search (GPU names).
  STRATA_ENGINE_PARK_DIR   Directory engine packages that do not cover the
                           configured GPU are parked in (default: the "parked"
                           directory next to the components directory).

Requires: bash 3.2+, python3 (JSON parsing), strata on PATH.
USAGE
}

config_arg=""
console=0
engine_swap=1
dry_run=0

while [[ $# -gt 0 ]]; do
    case "$1" in
        --console|-Console)
            console=1
            shift
            ;;
        --no-engine-swap)
            engine_swap=0
            shift
            ;;
        --dry-run)
            dry_run=1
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

# --- GPU name resolution ------------------------------------------------------
# "gpu" accepts card numbers ("0" or "0,1" — passed straight through) or a GPU
# name as it is called in the OS (e.g. "AMD Radeon RX 6950 XT"), which is
# resolved to the card number the Strata runtime numbers cards with. The
# lookup runs the installed engine package's strata-device helper, which lists
# every GPU numbered the way the HIP/CUDA runtime numbers them — the same
# numbering --gpu expects; a running server's `strata status --json` is the
# fallback when no engine package is found. STRATA_COMPONENTS_DIR overrides
# where engine packages are looked for (the same variable Strata itself uses).

strata_components_dir() {
    if [[ -n "${STRATA_COMPONENTS_DIR:-}" ]]; then
        printf '%s' "$STRATA_COMPONENTS_DIR"
    else
        printf '%s' "${XDG_DATA_HOME:-$HOME/.local/share}/strata/components"
    fi
}

version_newer() { # true when $1 is newer than $2 (dot-separated numbers)
    local a=(${1//./ }) b=(${2//./ })
    local i x y
    for ((i = 0; i < ${#a[@]} || i < ${#b[@]}; i++)); do
        x="${a[$i]:-0}"
        y="${b[$i]:-0}"
        if ((10#$x > 10#$y)); then return 0; fi
        if ((10#$x < 10#$y)); then return 1; fi
    done
    return 1
}

find_strata_device() { # echoes the newest installed strata-device helper
    local components_dir dir candidate folder_ver best="" best_ver=""
    # An explicit STRATA_DEVICE_EXE wins (escape hatch for unusual setups).
    if [[ -n "${STRATA_DEVICE_EXE:-}" && -x "${STRATA_DEVICE_EXE:-}" ]]; then
        printf '%s' "$STRATA_DEVICE_EXE"
        return 0
    fi
    components_dir="$(strata_components_dir)"
    [[ -d "$components_dir" ]] || return 1
    # Standard engine packages first, then shape engines; newest version wins.
    for dir in "$components_dir"/engine/*/ "$components_dir"/shapes/*/engine/*/; do
        [[ -d "$dir" ]] || continue
        candidate="${dir}strata-device"
        [[ -x "$candidate" ]] || continue
        folder_ver="$(basename "$dir")"
        folder_ver="${folder_ver%%-*}"
        [[ "$folder_ver" =~ ^[0-9]+(\.[0-9]+)*$ ]] || continue
        if [[ -z "$best_ver" ]] || version_newer "$folder_ver" "$best_ver"; then
            best="$candidate"
            best_ver="$folder_ver"
        fi
    done
    [[ -n "$best" ]] || return 1
    printf '%s' "$best"
}

list_strata_devices() { # echoes "index<TAB>name<TAB>arch" lines for every GPU (arch may be empty)
    local out
    out="$("$1" --list-devices 2>/dev/null)" || return 1
    printf '%s\n' "$out" | awk '
        /^device [0-9]+:/ {
            line = $0
            sub(/^device[ ]+/, "", line)
            idx = line
            sub(/:.*$/, "", idx)
            name = line
            sub(/^[0-9]+:[ ]*/, "", name)
            arch = ""
            if (name != "") { n++; IDX[n] = idx; NAME[n] = name; ARCH[n] = arch }
        }
        /^[ \t]*arch[ \t]+[^ \t,]/ {
            # The architecture line follows the "device N:" line of the card
            # and is printed even for cards this engine cannot run.
            arch = $2
            sub(/,$/, "", arch)
            if (n > 0) { ARCH[n] = arch }
        }
        END { for (i = 1; i <= n; i++) { printf "%s\t%s\t%s\n", IDX[i], NAME[i], ARCH[i] } }
    '
}

status_strata_devices() { # same output, from a running server's status snapshot
    strata status --json 2>/dev/null | python3 -c '
import json, sys
try:
    data = json.load(sys.stdin)
except Exception:
    sys.exit(1)
devices = data.get("devices")
if devices is None:
    devices = (data.get("snapshot") or {}).get("devices") or []
for device in devices:
    if isinstance(device, dict) and device.get("name") is not None and "index" in device:
        print("%s\t%s\t%s" % (device["index"], device["name"], device.get("arch") or ""))
'
}

match_gpu_name() { # match_gpu_name <device-list> <requested-name>
    # Echoes the matching card index: 0 = found, 1 = no match, 2 = ambiguous.
    printf '%s\n' "$1" | awk -F '\t' -v want="$2" '
        function norm(s) {
            gsub(/[ \t]+/, " ", s)
            sub(/^ +/, "", s)
            sub(/ +$/, "", s)
            return tolower(s)
        }
        BEGIN { want = norm(want); n = 0 }
        {
            idx[n] = $1
            name[n] = $2
            norm_name[n] = norm($2)
            n++
        }
        END {
            if (want == "") { exit 1 }
            for (i = 0; i < n; i++) {
                if (norm_name[i] == want) { print idx[i]; exit 0 }
            }
            hit = -1
            for (i = 0; i < n; i++) {
                if (index(norm_name[i], want) > 0) {
                    if (hit >= 0) { exit 2 }
                    hit = i
                }
            }
            if (hit >= 0) { print idx[hit]; exit 0 }
            exit 1
        }
    '
}

resolve_gpu_selection() { # resolves the config's gpu value for --gpu
    local value="$1" trimmed devices device_exe match rc
    # Trim surrounding whitespace (bash-3.2-safe).
    trimmed="${value#"${value%%[![:space:]]*}"}"
    trimmed="${trimmed%"${trimmed##*[![:space:]]}"}"
    # A card number or list of card numbers passes straight through — the
    # historical behaviour.
    if [[ "$trimmed" =~ ^[0-9]+([[:space:]]*,[[:space:]]*[0-9]+)*$ ]]; then
        printf '%s' "${trimmed//[[:space:]]/}"
        return 0
    fi
    devices=""
    device_exe="$(find_strata_device)" || device_exe=""
    if [[ -n "$device_exe" ]]; then
        devices="$(list_strata_devices "$device_exe")" || devices=""
    fi
    if [[ -z "$devices" ]]; then
        # Fallback: ask a running server for its device snapshot.
        devices="$(status_strata_devices)" || devices=""
    fi
    if [[ -z "$devices" ]]; then
        echo "Could not look up GPU name '$trimmed': no GPU list is available." >&2
        echo "Install a Strata engine (it ships strata-device) or start a Strata" >&2
        echo 'instance first, or set "gpu" to a card number instead of a name.' >&2
        return 1
    fi
    rc=0
    match="$(match_gpu_name "$devices" "$trimmed")" || rc=$?
    if [[ $rc -eq 0 ]]; then
        printf '%s' "$match"
        return 0
    fi
    if [[ $rc -eq 2 ]]; then
        echo "GPU name '$trimmed' matches more than one card; use the exact name:" >&2
    else
        echo "GPU name '$trimmed' did not match any card Strata can see:" >&2
    fi
    printf '%s\n' "$devices" | awk -F '\t' '{ printf "  %s = %s\n", $1, $2 }' >&2
    echo 'Set "gpu" to one of these names or to a card number.' >&2
    return 1
}

# --- Main engine package switching ------------------------------------------
# Mirrors strata-launch.ps1: the step-1 GPU check runs the main engine package
# Strata resolves from <components>/engine/, and engine packages are built per
# AMD generation (rdna2 covers gfx1030-1032, rdna3 covers gfx1100-1102/1151).
# The launcher keeps the installed packages covering the configured GPU(s):
# packages that do not cover are "parked" (moved to a park directory — default
# the "parked" directory next to the components directory, override with
# STRATA_ENGINE_PARK_DIR) and a package that covers is moved in. Packages are
# never deleted; a same-named package already at the destination is only
# replaced when it is an identical copy, and a package a running process is
# started from is never moved.

strata_engine_park_dir() {
    if [[ -n "${STRATA_ENGINE_PARK_DIR:-}" ]]; then
        printf '%s' "$STRATA_ENGINE_PARK_DIR"
    else
        printf '%s' "$(dirname "$(strata_components_dir)")/parked"
    fi
}

engine_package_archs() { # echoes the architectures a package declares, space-separated (empty when none)
    python3 - "$1" <<'PY'
import json
import os
import sys

package = sys.argv[1]
for meta in ("engine-component.json", "BUILD.json"):
    path = os.path.join(package, meta)
    try:
        with open(path, encoding="utf-8") as handle:
            data = json.load(handle)
    except Exception:
        continue
    archs = data.get("archs")
    if isinstance(archs, list) and archs:
        printed = [str(arch).strip() for arch in archs if str(arch).strip()]
        if printed:
            print(" ".join(printed))
        break
PY
}

engine_package_covers() { # engine_package_covers <package-dir> <arch>... ; exit 0 when it covers all of them
    local package="$1"
    shift
    local archs arch
    archs="$(engine_package_archs "$package")"
    [[ -n "$archs" ]] || return 1
    for arch in "$@"; do
        [[ " $archs " == *" $arch "* ]] || return 1
    done
    return 0
}

newest_engine_package() { # echoes the newest (by folder version) of the given package dirs
    local best="$1"
    local best_ver=""
    local package version
    shift
    for package in "$@"; do
        version="$(basename "$package")"
        version="${version%%-*}"
        [[ "$version" =~ ^[0-9]+(\.[0-9]+)*$ ]] || continue
        if [[ -z "$best_ver" ]] || version_newer "$version" "$best_ver"; then
            best="$package"
            best_ver="$version"
        fi
    done
    printf '%s' "$best"
}

process_using_dir() { # echoes "pid name" for a process running from <dir> (Linux /proc; nothing to check on macOS)
    local dir="$1"
    [[ -d /proc ]] || return 0
    local pid exe
    for pid in /proc/[0-9]*; do
        [[ -e "$pid/exe" ]] || continue
        exe="$(readlink "$pid/exe" 2>/dev/null)" || continue
        if [[ "$exe" == "$dir"/* ]]; then
            printf '%s %s' "${pid##*/}" "$(cat "$pid/comm" 2>/dev/null)"
            return 0
        fi
    done
    return 0
}

dir_file_stats() { # echoes "file-count bytes" for the files under <dir>
    python3 - "$1" <<'PY'
import os
import sys

count = 0
total = 0
for root, _dirs, files in os.walk(sys.argv[1]):
    for name in files:
        count += 1
        try:
            total += os.path.getsize(os.path.join(root, name))
        except OSError:
            pass
print(count, total)
PY
}

move_engine_package() { # move_engine_package <package-dir> <destination-root>
    local package="$1"
    local dest_root="$2"
    local name dest user stats_src stats_dst
    name="$(basename "$package")"
    user="$(process_using_dir "$package")"
    if [[ -n "$user" ]]; then
        echo "Error: cannot move engine package '$name': process ${user%% *} (${user#* }) is running from it ($package). Stop that Strata instance first, or pass --no-engine-swap." >&2
        return 1
    fi
    dest="$dest_root/$name"
    if [[ -e "$dest" ]]; then
        # A package with the same name is already at the destination. Replace
        # it only when it is an identical copy (same files, same sizes) — e.g.
        # the parked duplicate of a package that is also installed. Anything
        # else is reported instead of guessed at.
        stats_src="$(dir_file_stats "$package")"
        stats_dst="$(dir_file_stats "$dest")"
        if [[ "$stats_src" == "$stats_dst" ]]; then
            rm -rf -- "$dest"
        else
            echo "Error: cannot move engine package '$name' to '$dest_root': a different package named '$name' is already there. Move or rename it first." >&2
            return 1
        fi
    fi
    mkdir -p -- "$dest_root"
    if ! mv -- "$package" "$dest_root"/; then
        echo "Error: failed to move engine package '$name' to '$dest_root'." >&2
        return 1
    fi
}

sync_engine_packages() { # sync_engine_packages <gpu-list> [dry-run:1]
    local gpu_list="$1"
    local dry="${2:-0}"
    local components_dir engine_root park_dir devices device_exe package arch name idx
    local installed=() parked=() covering_installed=() covering_parked=()
    local wanted="" wanted_desc="" chosen

    components_dir="$(strata_components_dir)"
    engine_root="$components_dir/engine"
    park_dir="$(strata_engine_park_dir)"

    devices=""
    device_exe="$(find_strata_device)" || device_exe=""
    if [[ -n "$device_exe" ]]; then
        devices="$(list_strata_devices "$device_exe")" || devices=""
    fi
    if [[ -z "$devices" ]]; then
        devices="$(status_strata_devices)" || devices=""
    fi
    if [[ -z "$devices" ]]; then
        echo "Warning: engine check skipped: no GPU list is available." >&2
        return 0
    fi

    for idx in ${gpu_list//,/ }; do
        name="$(printf '%s\n' "$devices" | awk -F '\t' -v i="$idx" '$1 == i { print $2; exit }')"
        arch="$(printf '%s\n' "$devices" | awk -F '\t' -v i="$idx" '$1 == i { print $3; exit }')"
        if [[ -z "$name" ]]; then
            echo "Error: GPU $idx is not a card Strata can see." >&2
            printf '%s\n' "$devices" | awk -F '\t' '{ printf "  %s = %s\n", $1, $2 }' >&2
            return 1
        fi
        if [[ -z "$arch" ]]; then
            echo "Warning: engine check skipped: no architecture is reported for GPU $idx ($name)." >&2
            return 0
        fi
        if [[ " $wanted " != *" $arch "* ]]; then
            wanted="$wanted $arch"
        fi
        if [[ -n "$wanted_desc" ]]; then
            wanted_desc="$wanted_desc; "
        fi
        wanted_desc="${wanted_desc}GPU $idx ($name): $arch"
    done
    wanted="${wanted# }"

    for package in "$engine_root"/*/; do
        if [[ -d "$package" ]]; then
            installed+=("${package%/}")
        fi
    done
    for package in "$park_dir"/*/; do
        if [[ -d "$package" ]]; then
            parked+=("${package%/}")
        fi
    done

    # A package that declares no architectures cannot be verified against the
    # card; leave everything as it is rather than guess.
    for package in ${installed[@]+"${installed[@]}"}; do
        if [[ -z "$(engine_package_archs "$package")" ]]; then
            echo "Warning: engine check skipped: installed package '$(basename "$package")' declares no architectures; leaving the installed packages as they are." >&2
            return 0
        fi
    done

    for package in ${installed[@]+"${installed[@]}"}; do
        if engine_package_covers "$package" $wanted; then
            covering_installed+=("$package")
        fi
    done
    if [[ ${#installed[@]} -gt 0 && ${#covering_installed[@]} -eq ${#installed[@]} ]]; then
        return 0  # every installed package covers the card(s): nothing to do
    fi
    if [[ ${#covering_installed[@]} -gt 0 ]]; then
        # At least one installed package covers: keep the newest, park the rest.
        chosen="$(newest_engine_package ${covering_installed[@]+"${covering_installed[@]}"})"
        if [[ $dry -eq 1 ]]; then
            for package in ${installed[@]+"${installed[@]}"}; do
                if [[ "$package" != "$chosen" ]]; then
                    echo "[engine] dry run: would park '$(basename "$package")' (does not cover $wanted_desc)"
                fi
            done
            return 0
        fi
        for package in ${installed[@]+"${installed[@]}"}; do
            if [[ "$package" != "$chosen" ]]; then
                move_engine_package "$package" "$park_dir" || return 1
                echo "[engine] parked '$(basename "$package")' (does not cover $wanted_desc)"
            fi
        done
        return 0
    fi

    # No installed package covers; look for one in the park directory.
    for package in ${parked[@]+"${parked[@]}"}; do
        if engine_package_covers "$package" $wanted; then
            covering_parked+=("$package")
        fi
    done
    if [[ ${#covering_parked[@]} -eq 0 ]]; then
        if [[ ${#installed[@]} -eq 0 ]]; then
            echo "Warning: engine check skipped: no engine package is installed and none in '$park_dir' covers $wanted_desc." >&2
            return 0
        fi
        echo "Error: no engine package covers $wanted_desc." >&2
        echo "Installed packages:" >&2
        for package in ${installed[@]+"${installed[@]}"}; do
            printf '  %s (%s)\n' "$(basename "$package")" "$(engine_package_archs "$package")" >&2
        done
        echo "Parked packages:" >&2
        if [[ ${#parked[@]} -eq 0 ]]; then
            echo '  (none)' >&2
        else
            for package in ${parked[@]+"${parked[@]}"}; do
                printf '  %s (%s)\n' "$(basename "$package")" "$(engine_package_archs "$package")" >&2
            done
        fi
        echo "Install a package for these architectures (for AMD: strata update --backend hip-rdna2 or hip-rdna3), park one that covers them in '$park_dir', or pass --no-engine-swap to skip this check." >&2
        return 1
    fi
    chosen="$(newest_engine_package ${covering_parked[@]+"${covering_parked[@]}"})"
    if [[ $dry -eq 1 ]]; then
        for package in ${installed[@]+"${installed[@]}"}; do
            echo "[engine] dry run: would park '$(basename "$package")' (does not cover $wanted_desc)"
        done
        echo "[engine] dry run: would install '$(basename "$chosen")' (covers $wanted_desc) from '$park_dir'"
        return 0
    fi
    for package in ${installed[@]+"${installed[@]}"}; do
        move_engine_package "$package" "$park_dir" || return 1
        echo "[engine] parked '$(basename "$package")' (does not cover $wanted_desc)"
    done
    move_engine_package "$chosen" "$engine_root" || return 1
    echo "[engine] installed '$(basename "$chosen")' (covers $wanted_desc)"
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
    if ! gpu="$(resolve_gpu_selection "$gpu")"; then
        exit 1
    fi
    arguments+=(--gpu "$gpu")
    # Keep the installed main engine packages compatible with the card(s)
    # before the step-1 GPU check runs (see sync_engine_packages).
    if [[ $engine_swap -eq 1 ]]; then
        if ! sync_engine_packages "$gpu" "$dry_run"; then
            exit 1
        fi
    fi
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

if [[ $dry_run -eq 1 ]]; then
    echo "Dry run: engine check complete; nothing launched."
    exit 0
fi

set +e
strata "${arguments[@]}"
rc=$?
set -e

if [[ $rc -ne 0 ]]; then
    echo "Strata exited with code $rc." >&2
    exit "$rc"
fi
