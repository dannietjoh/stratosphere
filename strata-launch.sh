#!/usr/bin/env bash
#
# strata-launch.sh — bash equivalent of strata-launch.ps1.
#
# Launches a Strata model instance with all parameters sourced from a YAML
# config file (JSON configs are still accepted — they are a subset). Mirrors
# strata-launch.ps1 field for field, including the --api-key-env handling that
# keeps API keys off the command line.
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
# Dependencies: bash 3.2+, python3 (YAML parsing), strata on PATH.

set -euo pipefail

# This script's directory: yamlite.py (the config parser) lives next to it.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

usage() {
    cat <<'USAGE'
Usage: strata-launch.sh <config> [options]

Launches a Strata model instance; all parameters are sourced from a YAML
config file (the bash equivalent of strata-launch.ps1).

Arguments:
  <config>      Config file name, resolved against $STRATA_CONFIG_DIR
                (default: ~/.config/strata), or an absolute path (POSIX or
                Windows-style).

Options:
  --console          Force noTui off (launch with the console/TUI) regardless
                     of the config. (-Console is accepted as an alias.)
  --no-engine-swap   Skip the lazy engine-package swap that repairs the
                     installed main engine when a launch fails the step-1
                     GPU check.
  --dry-run          Print the launch plan and the engine-coverage report —
                     including what a swap would do if a launch failed the GPU
                     check — without moving anything and without launching.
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

Requires: bash 3.2+, python3 (YAML parsing), strata on PATH.
USAGE
}

config_arg=""
console=0
engine_swap=1
dry_run=0
stop=0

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
        --stop)
            stop=1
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
    echo "python3 is required for YAML parsing but was not found on PATH." >&2
    exit 1
fi

# Parse the config (YAML; JSON is still accepted — it is a subset) with
# python3 + yamlite.py into flat "kind<TAB>..." lines:
#   KEY<TAB>value              a present scalar field
#   ENV<TAB>name<TAB>value     one entry of the "env" object
#   IMAGES<TAB>json            the "images" section, re-serialized as JSON
# Absent, null, false and empty-string fields are omitted, mirroring
# PowerShell truthiness. Values are stringified (numbers stay exact).
if ! parsed="$(python3 - "$config_path" "$SCRIPT_DIR" <<'PARSER'
import json
import sys

sys.path.insert(0, sys.argv[2])
import yamlite

try:
    config = yamlite.load(sys.argv[1])
except Exception as error:
    sys.exit("config is not valid YAML: %s" % error)

if not isinstance(config, dict):
    sys.exit("config root must be a YAML mapping")

def stringify(value):
    if isinstance(value, bool):
        return "true" if value else "false"
    return str(value)

SCALARS = (
    "model", "context", "access", "listen", "port",
    "apiKeyEnv", "apiKey", "family", "savePreset",
    "noTui", "yes", "gpu", "kv", "mtp", "vision", "preWarm",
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

images = config.get("images")
if isinstance(images, dict) and images:
    out.append("IMAGES\t%s" % json.dumps(images, ensure_ascii=False))

sys.stdout.write("\n".join(out))
PARSER
)"; then
    echo "Failed to parse config file as YAML: $config_path" >&2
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

strata_install_dir() {
    if [[ -n "${STRATA_INSTALL_DIR:-}" ]]; then
        printf '%s' "$STRATA_INSTALL_DIR"
    else
        printf '%s' "${XDG_DATA_HOME:-$HOME/.local/share}/strata/install"
    fi
}

# Image generation: persists the config's "images" section (image generation:
# POST /v1/images/generations) into the model's installed run config,
# <install dir>/strata-<family>-<model>.json. `strata launch` deep-copies that
# installed config into the private launch config on every launch, so a section
# living only in the launch config is dropped by the next restart; the installed
# config is the one place that survives every launch. A config that declares no
# images section is left untouched. Mirrors Sync-ImagesSection in
# strata-launch.ps1.
sync_images_section() { # $1: the images section as JSON
    local images_json="$1"
    local install_dir family model model_lower candidate path matches count rc
    install_dir="$(strata_install_dir)"
    if [[ ! -d "$install_dir" ]]; then
        echo "[images] warning: install directory not found ($install_dir): nothing to sync. The images section applies once the model has been installed (run this launcher again afterwards)." >&2
        return 0
    fi
    family="$(cfg_get family)"
    model="$(cfg_get model)"
    if [[ -z "$family" ]]; then
        echo "[images] error: the config declares an images section but has no family; family is needed to locate the installed run config." >&2
        return 1
    fi
    # images.gpu accepts a GPU name just like the general gpu field: it is
    # resolved to the card number the runtime reports (the same lookup the
    # general field goes through — resolve_gpu_selection) and the resolved
    # number is what gets persisted, because images.py feeds it straight to
    # GGML_VK_VISIBLE_DEVICES. Numbers and numeric lists pass straight
    # through.
    local gpu_name resolved
    gpu_name="$(printf '%s' "$images_json" | python3 -c 'import json,sys; c=json.load(sys.stdin); g=c.get("gpu"); print(g if isinstance(g, str) else "")')"
    if [[ -n "$gpu_name" ]]; then
        if ! resolved="$(resolve_gpu_selection "$gpu_name")"; then
            echo "[images] error: the images section's gpu '$gpu_name' could not be resolved." >&2
            return 1
        fi
        images_json="$(printf '%s' "$images_json" | IMAGES_GPU="$resolved" python3 -c 'import json,os,sys; c=json.load(sys.stdin); g=os.environ["IMAGES_GPU"]; c["gpu"]=int(g) if g.isdigit() else g; print(json.dumps(c, ensure_ascii=False))')"
    fi
    # The installed run config is named strata-<tag>.json with tag = family tag
    # + model (lower case); the family tag is normally the family name itself.
    # When the straight guess is missing, fall back to any installed config
    # whose name ends with this model.
    model_lower="$(printf '%s' "$model" | tr '[:upper:]' '[:lower:]')"
    path="$install_dir/strata-$(printf '%s' "$family" | tr '[:upper:]' '[:lower:]')-$model_lower.json"
    if [[ ! -f "$path" ]]; then
        matches=()
        for candidate in "$install_dir"/strata-*.json; do
            [[ -f "$candidate" ]] || continue
            case "$(printf '%s' "$candidate" | tr '[:upper:]' '[:lower:]')" in
                *"$model_lower.json") matches+=("$candidate") ;;
            esac
        done
        count=${#matches[@]}
        if [[ $count -eq 0 ]]; then
            echo "[images] warning: no installed run config for $family $model in $install_dir: skipping the images sync (the first launch installs the model; run this launcher again afterwards)." >&2
            return 0
        fi
        if [[ $count -gt 1 ]]; then
            echo "[images] error: several installed run configs in $install_dir match $model (${matches[*]}): cannot tell which one the images section belongs to." >&2
            return 1
        fi
        path="${matches[0]}"
    fi

    IMAGES_JSON="$images_json" python3 - "$path" <<'MERGE'
import json
import os
import sys
import tempfile

path = sys.argv[1]
try:
    with open(path, encoding="utf-8-sig") as handle:
        config = json.load(handle)
except Exception as error:
    sys.exit("cannot read the installed run config %s: %s" % (path, error))
if not isinstance(config, dict):
    sys.exit("the installed run config %s is not a JSON object" % path)
try:
    images = json.loads(os.environ["IMAGES_JSON"])
except Exception as error:
    sys.exit("the images section is not valid JSON: %s" % error)
if config.get("images") == images:
    sys.exit(3)                                   # already carries this section
config["images"] = images
directory = os.path.dirname(path) or "."
handle, temp_path = tempfile.mkstemp(dir=directory, suffix=".tmp")
with os.fdopen(handle, "w", encoding="utf-8") as out:
    json.dump(config, out, indent=2, ensure_ascii=False)
    out.write("\n")
os.replace(temp_path, path)
MERGE
    rc=$?
    case $rc in
        0) echo "[images] merged the images section into $path" ;;
        3) echo "[images] installed run config already carries this images section ($path)." ;;
        *) echo "[images] error: failed to sync the images section into $path." >&2
           return 1 ;;
    esac
    return 0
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

# --- Main engine package switching (lazy) -----------------------------------
# Mirrors strata-launch.ps1: the step-1 GPU check runs the main engine package
# Strata resolves from <components>/engine/, and engine packages are built per
# AMD generation (rdna2 covers gfx1030-1032, rdna3 covers gfx1100-1102/1151).
# The check only runs when a model is actually being installed or reconfigured,
# and shape models run on their own self-contained shape engines, so the main
# engine's architecture only matters at that setup step. The launcher therefore
# swaps engines lazily: it launches first and only acts when strata fails the
# step-1 GPU check because no installed engine package covers the configured
# card. Packages that do not cover are "parked" (moved to a park directory —
# default the "parked" directory next to the components directory, override with
# STRATA_ENGINE_PARK_DIR) and a package that covers is moved in, then the launch
# is retried once. Packages are never deleted; a same-named package already at
# the destination is only replaced when it is an identical copy, and a package a
# running process is started from is never moved.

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

# The lazy swap is split into an analysis step (analyze_engine_packages, which
# fills the ENGINE_STATUS_* globals and sets ENGINE_STATUS_ACTION) and a repair
# step (repair_engine_packages) that performs the moves. The action is one of:
#   none              every installed package covers the card(s)
#   park-noncovering  some cover; park the rest so the resolver keeps one that covers
#   install-parked    none installed cover; move a covering one in from the park
#   nothing-covers    installed packages exist but none covers, and none parked either
#   no-packages       nothing installed and nothing parked covers
#   skip              the check cannot be performed (no GPU list / arch / unknown-arch package)

engine_failure_text() { # engine_failure_text <text> ; exit 0 when it reads like the step-1 GPU-check arch refusal
    local lower
    lower="$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')"
    if [[ "$lower" == *"not an architecture this strata engine was compiled for"* ]]; then return 0; fi
    if [[ "$lower" == *"cannot be used"* ]]; then return 0; fi
    if [[ "$lower" == *"could not be installed"* ]]; then return 0; fi
    return 1
}

analyze_engine_packages() { # analyze_engine_packages <gpu-list> ; fills ENGINE_STATUS_* ; exit 1 only for an unknown GPU
    local gpu_list="$1"
    local components_dir engine_root park_dir devices device_exe package arch name idx
    local wanted="" covering_installed=() covering_parked=()
    ENGINE_STATUS_ACTION=""
    ENGINE_STATUS_SKIP_REASON=""
    ENGINE_STATUS_WANTED_DESC=""
    ENGINE_STATUS_CHOSEN=""
    ENGINE_STATUS_INSTALLED=()
    ENGINE_STATUS_PARKED=()

    devices=""
    device_exe="$(find_strata_device)" || device_exe=""
    if [[ -n "$device_exe" ]]; then
        devices="$(list_strata_devices "$device_exe")" || devices=""
    fi
    if [[ -z "$devices" ]]; then
        devices="$(status_strata_devices)" || devices=""
    fi
    if [[ -z "$devices" ]]; then
        ENGINE_STATUS_ACTION="skip"
        ENGINE_STATUS_SKIP_REASON="no GPU list is available (no engine package ships strata-device and no Strata instance is running)."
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
            ENGINE_STATUS_ACTION="skip"
            ENGINE_STATUS_SKIP_REASON="no architecture is reported for GPU $idx ($name)."
            return 0
        fi
        if [[ " $wanted " != *" $arch "* ]]; then
            wanted="$wanted $arch"
        fi
        if [[ -n "$ENGINE_STATUS_WANTED_DESC" ]]; then
            ENGINE_STATUS_WANTED_DESC="$ENGINE_STATUS_WANTED_DESC; "
        fi
        ENGINE_STATUS_WANTED_DESC="${ENGINE_STATUS_WANTED_DESC}GPU $idx ($name): $arch"
    done
    wanted="${wanted# }"

    components_dir="$(strata_components_dir)"
    ENGINE_STATUS_ENGINE_ROOT="$components_dir/engine"
    ENGINE_STATUS_PARK_DIR="$(strata_engine_park_dir)"
    engine_root="$ENGINE_STATUS_ENGINE_ROOT"
    park_dir="$ENGINE_STATUS_PARK_DIR"

    for package in "$engine_root"/*/; do
        if [[ -d "$package" ]]; then
            ENGINE_STATUS_INSTALLED+=("${package%/}")
        fi
    done
    for package in "$park_dir"/*/; do
        if [[ -d "$package" ]]; then
            ENGINE_STATUS_PARKED+=("${package%/}")
        fi
    done

    # A package that declares no architectures cannot be verified against the
    # card; do not guess.
    for package in ${ENGINE_STATUS_INSTALLED[@]+"${ENGINE_STATUS_INSTALLED[@]}"}; do
        if [[ -z "$(engine_package_archs "$package")" ]]; then
            ENGINE_STATUS_ACTION="skip"
            ENGINE_STATUS_SKIP_REASON="installed package '$(basename "$package")' declares no architectures."
            return 0
        fi
    done

    for package in ${ENGINE_STATUS_INSTALLED[@]+"${ENGINE_STATUS_INSTALLED[@]}"}; do
        if engine_package_covers "$package" $wanted; then
            covering_installed+=("$package")
        fi
    done
    if [[ ${#ENGINE_STATUS_INSTALLED[@]} -gt 0 && ${#covering_installed[@]} -eq ${#ENGINE_STATUS_INSTALLED[@]} ]]; then
        ENGINE_STATUS_ACTION="none"
        return 0
    fi
    if [[ ${#covering_installed[@]} -gt 0 ]]; then
        ENGINE_STATUS_ACTION="park-noncovering"
        ENGINE_STATUS_CHOSEN="$(newest_engine_package ${covering_installed[@]+"${covering_installed[@]}"})"
        return 0
    fi
    for package in ${ENGINE_STATUS_PARKED[@]+"${ENGINE_STATUS_PARKED[@]}"}; do
        if engine_package_covers "$package" $wanted; then
            covering_parked+=("$package")
        fi
    done
    if [[ ${#covering_parked[@]} -gt 0 ]]; then
        ENGINE_STATUS_ACTION="install-parked"
        ENGINE_STATUS_CHOSEN="$(newest_engine_package ${covering_parked[@]+"${covering_parked[@]}"})"
        return 0
    fi
    if [[ ${#ENGINE_STATUS_INSTALLED[@]} -eq 0 ]]; then
        ENGINE_STATUS_ACTION="no-packages"
        return 0
    fi
    ENGINE_STATUS_ACTION="nothing-covers"
    return 0
}

repair_engine_packages() { # performs the move the status calls for (uses the analyze_engine_packages globals)
    local package
    case "$ENGINE_STATUS_ACTION" in
        park-noncovering)
            for package in ${ENGINE_STATUS_INSTALLED[@]+"${ENGINE_STATUS_INSTALLED[@]}"}; do
                if [[ "$package" != "$ENGINE_STATUS_CHOSEN" ]]; then
                    move_engine_package "$package" "$ENGINE_STATUS_PARK_DIR" || return 1
                    echo "[engine] parked '$(basename "$package")' (not kept: the installed set keeps '$(basename "$ENGINE_STATUS_CHOSEN")', which covers $ENGINE_STATUS_WANTED_DESC)"
                fi
            done
            ;;
        install-parked)
            for package in ${ENGINE_STATUS_INSTALLED[@]+"${ENGINE_STATUS_INSTALLED[@]}"}; do
                move_engine_package "$package" "$ENGINE_STATUS_PARK_DIR" || return 1
                echo "[engine] parked '$(basename "$package")' (does not cover $ENGINE_STATUS_WANTED_DESC)"
            done
            move_engine_package "$ENGINE_STATUS_CHOSEN" "$ENGINE_STATUS_ENGINE_ROOT" || return 1
            echo "[engine] installed '$(basename "$ENGINE_STATUS_CHOSEN")' (covers $ENGINE_STATUS_WANTED_DESC)"
            ;;
    esac
    return 0
}

engine_no_cover_message() { # prints the installed/parked listing and guidance to stderr
    local package
    echo "Error: no engine package covers $ENGINE_STATUS_WANTED_DESC." >&2
    echo "Installed packages:" >&2
    if [[ ${#ENGINE_STATUS_INSTALLED[@]} -eq 0 ]]; then
        echo '  (none)' >&2
    else
        for package in ${ENGINE_STATUS_INSTALLED[@]+"${ENGINE_STATUS_INSTALLED[@]}"}; do
            printf '  %s (%s)\n' "$(basename "$package")" "$(engine_package_archs "$package")" >&2
        done
    fi
    echo "Parked packages:" >&2
    if [[ ${#ENGINE_STATUS_PARKED[@]} -eq 0 ]]; then
        echo '  (none)' >&2
    else
        for package in ${ENGINE_STATUS_PARKED[@]+"${ENGINE_STATUS_PARKED[@]}"}; do
            printf '  %s (%s)\n' "$(basename "$package")" "$(engine_package_archs "$package")" >&2
        done
    fi
    echo "Install a package for these architectures (for AMD: strata update --backend hip-rdna2 or hip-rdna3), park one that covers them in '$ENGINE_STATUS_PARK_DIR', or pass --no-engine-swap to skip this check." >&2
}

write_engine_status_report() { # dry-run report of what the lazy swap would do for the configured GPU(s)
    local package
    if [[ "$ENGINE_STATUS_ACTION" == "skip" ]]; then
        echo "[engine] dry run: the check would be skipped ($ENGINE_STATUS_SKIP_REASON)"
        return 0
    fi
    case "$ENGINE_STATUS_ACTION" in
        none)
            echo "[engine] dry run: installed packages cover $ENGINE_STATUS_WANTED_DESC; no swap would be needed."
            ;;
        park-noncovering)
            for package in ${ENGINE_STATUS_INSTALLED[@]+"${ENGINE_STATUS_INSTALLED[@]}"}; do
                if [[ "$package" != "$ENGINE_STATUS_CHOSEN" ]]; then
                    echo "[engine] dry run: would park '$(basename "$package")' (does not cover $ENGINE_STATUS_WANTED_DESC)"
                fi
            done
            ;;
        install-parked)
            for package in ${ENGINE_STATUS_INSTALLED[@]+"${ENGINE_STATUS_INSTALLED[@]}"}; do
                echo "[engine] dry run: would park '$(basename "$package")' (does not cover $ENGINE_STATUS_WANTED_DESC)"
            done
            echo "[engine] dry run: would install '$(basename "$ENGINE_STATUS_CHOSEN")' (covers $ENGINE_STATUS_WANTED_DESC) from '$ENGINE_STATUS_PARK_DIR'"
            ;;
        nothing-covers)
            echo "[engine] dry run: no package covers $ENGINE_STATUS_WANTED_DESC; a launch on this GPU would fail the engine check. Install one (for AMD: strata update --backend hip-rdna2 or hip-rdna3)."
            ;;
        no-packages)
            echo "[engine] dry run: no engine package is installed and none in '$ENGINE_STATUS_PARK_DIR' covers $ENGINE_STATUS_WANTED_DESC."
            ;;
    esac
    echo '[engine] dry run: the swap happens automatically only if a launch fails on the architecture of the configured GPU.'
    return 0
}

test_model_is_running() {
    # Checks if a model is already running at the given URL.
    # Returns 0 if the model is loaded and ready, 1 otherwise.
    local server_url="$1"
    
    local status_json
    if status_json=$(strata status --url "$server_url" --json 2>/dev/null); then
        local is_running
        is_running=$(echo "$status_json" | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
    snap = d.get("snapshot", {})
    is_loaded = snap.get("model", {}).get("loaded", False)
    instance_state = snap.get("instance", {}).get("state", "")
    # Model is running if loaded AND instance is ready
    print("True" if (is_loaded and instance_state == "ready") else "False")
except:
    print("False")
' 2>/dev/null || echo "False")
        if [[ "$is_running" == "True" ]]; then
            return 0
        fi
    fi
    
    return 1
}

invoke_model_pre_warm() {
    # Pre-warms the model by polling for readiness and sending a minimal request.
    # This compensates for Strata's lack of built-in model pre-warming support.
    local server_url="$1"
    local api_key_env="${2:-STRATA_API_KEY}"
    local timeout_seconds="${3:-300}"
    local poll_interval_seconds="${4:-2}"
    
    # Check if the model is already ready and pre-warmed; if so, skip pre-warming entirely.
    # Pre-warming is skipped if the model is loaded, ready, AND warm (recently used).
    # A model is "cold" and should be pre-warmed if:
    # - It was recently started (boot_time < 5 minutes ago), OR
    # - It hasn't been used recently (last request > 5 minutes ago or no requests)
    local status_json
    if status_json=$(strata status --url "$server_url" --json 2>/dev/null); then
        local is_warm
        is_warm=$(echo "$status_json" | python3 -c '
import json, sys, time
try:
    d = json.load(sys.stdin)
    snap = d.get("snapshot", {})
    is_loaded = snap.get("model", {}).get("loaded", False)
    instance_state = snap.get("instance", {}).get("state", "")
    boot_time = snap.get("instance", {}).get("boot_time", 0)
    
    if not is_loaded or instance_state != "ready":
        # Model not loaded or not ready, proceed with pre-warming
        print("False")
    else:
        threshold_seconds = 300  # 5 minutes
        now = time.time()
        
        # Check if server was recently started (always pre-warm fresh boots)
        if boot_time and (now - boot_time) < threshold_seconds:
            time_since_boot = now - boot_time
            print(f"COLD_BOOT:{int(time_since_boot)}")  # Fresh boot, always pre-warm
        else:
            # Check if model has been used recently (warm check)
            recent_requests = snap.get("recent", [])
            
            if recent_requests and len(recent_requests) > 0:
                # Find the most recent request timestamp
                most_recent_time = max(r.get("time", 0) for r in recent_requests)
                time_since_last_request = now - most_recent_time
                
                if time_since_last_request < threshold_seconds:
                    print(f"WARM:{int(time_since_last_request)}")  # Model is warm
                else:
                    print("COLD_REQUESTS")  # Model is cold (no recent requests)
            else:
                print("COLD_NO_REQUESTS")  # No recent requests, model is cold
except:
    print("False")
' 2>/dev/null || echo "False")
        
        if [[ "$is_warm" == WARM:* ]]; then
            last_request_ago="${is_warm#WARM:}"
            echo "[prewarm] Model is warm (last request ${last_request_ago}s ago); skipping pre-warming."
            return 0
        elif [[ "$is_warm" == COLD_BOOT:* ]]; then
            boot_ago="${is_warm#COLD_BOOT:}"
            echo "[prewarm] Server started ${boot_ago}s ago (fresh boot); proceeding with pre-warming..."
        elif [[ "$is_warm" == COLD_REQUESTS || "$is_warm" == COLD_NO_REQUESTS ]]; then
            echo '[prewarm] Model is cold (not recently used); proceeding with pre-warming...'
        fi
    fi
    
    echo '[prewarm] Starting model pre-warming...'
    
    # Poll for readiness using strata status
    local deadline=$((SECONDS + timeout_seconds))
    local ready=0
    
    while [[ $SECONDS -lt $deadline ]]; do
        local status_json
        if status_json=$(strata status --url "$server_url" --json 2>/dev/null); then
            local model_loaded
            model_loaded=$(echo "$status_json" | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d.get("snapshot",{}).get("model",{}).get("loaded",False))' 2>/dev/null || echo "False")
            if [[ "$model_loaded" == "True" ]]; then
                ready=1
                break
            fi
        fi
        sleep "$poll_interval_seconds"
    done
    
    if [[ $ready -eq 0 ]]; then
        echo "[prewarm] Model did not become ready within timeout; skipping warmup request." >&2
        return 0
    fi
    
    echo '[prewarm] Model is ready; sending warmup request...'
    
    # Send a minimal warmup request
    local api_key="${!api_key_env:-}"
    local auth_header=""
    if [[ -n "$api_key" ]]; then
        auth_header="Authorization: Bearer $api_key"
    fi
    
    local body='{"model":"default","messages":[{"role":"user","content":"hi"}],"max_tokens":1,"temperature":0}'
    
    if command -v curl >/dev/null 2>&1; then
        local response
        if [[ -n "$auth_header" ]]; then
            response=$(curl -s -X POST "$server_url/v1/chat/completions" \
                -H "Content-Type: application/json" \
                -H "$auth_header" \
                -d "$body" \
                --max-time 60 2>&1)
        else
            response=$(curl -s -X POST "$server_url/v1/chat/completions" \
                -H "Content-Type: application/json" \
                -d "$body" \
                --max-time 60 2>&1)
        fi
        
        if [[ $? -eq 0 ]]; then
            echo '[prewarm] Warmup request completed successfully.'
        else
            echo "[prewarm] Warmup request failed: $response" >&2
        fi
    else
        echo "[prewarm] curl not found; cannot send warmup request." >&2
    fi
    
    return 0
}

for required in model context; do
    if [[ -z "$(cfg_get "$required")" ]]; then
        echo "Config file is missing required parameter: $required" >&2
        exit 1
    fi
done

# If --stop is passed, stop the running model and exit.
if [[ $stop -eq 1 ]]; then
    stop_args=(launch --stop)
    save_preset="$(cfg_get savePreset)"
    if [[ -n "$save_preset" ]]; then
        stop_args+=(--preset "$save_preset")
    fi
    echo "Stopping the running model..."
    strata "${stop_args[@]}"
    rc=$?
    if [[ $rc -ne 0 ]]; then
        echo "Failed to stop the model (exit code $rc)." >&2
        exit "$rc"
    fi
    echo "Model stopped successfully."
    exit 0
fi

# Image generation: when the config declares an "images" section, persist it
# into the model's installed run config before launching, so the
# POST /v1/images/generations route survives every launch (see
# sync_images_section). Skipped for --stop (nothing is launched) and --dry-run
# (the plan is printed without touching files).
images_json="$(awk -F '\t' '$1 == "IMAGES" { print $2; exit }' <<<"$parsed")"
if [[ -n "$images_json" ]]; then
    if [[ $dry_run -eq 1 ]]; then
        echo "[dry-run] config declares an images section; it would be merged into the installed run config at launch."
    else
        sync_images_section "$images_json" || exit 1
    fi
fi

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
gpu_indices=""
gpu="$(cfg_get gpu)"
if [[ -n "$gpu" ]]; then
    if ! gpu="$(resolve_gpu_selection "$gpu")"; then
        exit 1
    fi
    arguments+=(--gpu "$gpu")
    # Remember the card(s) so a failed launch can be repaired: the engine
    # package is only swapped after strata reports the step-1 GPU-check failure
    # (see the lazy engine-swap note above), never before a successful launch.
    gpu_indices="$gpu"
fi
kv="$(cfg_get kv)"
if [[ -n "$kv" ]]; then
    arguments+=(--kv "$kv")
fi
mtp="$(cfg_get mtp)"
if [[ -n "$mtp" ]]; then
    arguments+=(--mtp "$mtp")
fi
vision="$(cfg_get vision)"
if [[ -n "$vision" ]]; then
    arguments+=(--vision "$vision")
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
    if [[ -n "$gpu_indices" ]]; then
        if ! analyze_engine_packages "$gpu_indices"; then
            exit 1
        fi
        write_engine_status_report
    else
        echo "Dry run: no gpu is configured; the engine check would not apply."
    fi
    echo "Dry run: nothing launched."
    exit 0
fi

# Determine the server URL for status checks and monitor attachment.
warmup_port="$port"
if [[ -z "$warmup_port" ]]; then
    warmup_port=8080
fi
server_url="http://localhost:$warmup_port"
if [[ -n "$listen" ]]; then
    server_url="http://$listen:$warmup_port"
fi

# Check if the model is already running before launching.
if test_model_is_running "$server_url"; then
    # Model is already running.
    if [[ $console -eq 1 ]]; then
        echo "Model is already running. Attaching to console..."
        strata monitor --url "$server_url"
        exit 0
    else
        echo "Model is already running at $server_url"
        exit 0
    fi
fi

# Model is not running. If --console is passed, ask the user if they want to launch.
if [[ $console -eq 1 ]]; then
    read -p "Model is not running. Launch it now? (y/n) " -r response
    if [[ ! "$response" =~ ^[yY] ]]; then
        echo "Launch cancelled."
        exit 0
    fi
fi

# Launch, capturing the output so that a step-1 GPU-check failure (the installed
# engine not covering the configured card) can be recognised and repaired, then
# retried once. A steady-state launch succeeds and never touches the engine
# packages; the swap is the repair for a first setup the installed engine cannot
# serve, not something done before every launch.
launch_capture_file="$(mktemp)"
set +e
strata "${arguments[@]}" 2>&1 | tee "$launch_capture_file"
rc=${PIPESTATUS[0]}
set -e

if [[ $rc -eq 0 ]]; then
    # If --console is passed, attach to the monitor after successful launch.
    if [[ $console -eq 1 ]]; then
        echo "Attaching to the model's console..."
        strata monitor --url "$server_url"
    fi
    
    # Pre-warm the model if configured. This compensates for Strata's lack of
    # built-in model pre-warming by polling for readiness and sending a minimal
    # request to initialize the model.
    pre_warm="$(cfg_get preWarm)"
    if [[ "$pre_warm" == "true" ]]; then
        invoke_model_pre_warm "$server_url" "STRATA_API_KEY"
    fi
    
    rm -f -- "$launch_capture_file"
    exit 0
fi

if [[ $engine_swap -eq 0 || -z "$gpu_indices" ]] || ! engine_failure_text "$(cat "$launch_capture_file")"; then
    rm -f -- "$launch_capture_file"
    echo "Strata exited with code $rc." >&2
    exit "$rc"
fi

# The launch failed on the GPU check; make the installed engine packages cover
# the configured card(s), then retry the launch once.
if ! analyze_engine_packages "$gpu_indices"; then
    rm -f -- "$launch_capture_file"
    exit 1
fi
case "$ENGINE_STATUS_ACTION" in
    skip)
        rm -f -- "$launch_capture_file"
        echo "Warning: engine repair skipped: $ENGINE_STATUS_SKIP_REASON" >&2
        echo "Strata exited with code $rc." >&2
        exit "$rc"
        ;;
    none)
        rm -f -- "$launch_capture_file"
        echo "Strata exited with code $rc." >&2
        exit "$rc"
        ;;
    nothing-covers|no-packages)
        rm -f -- "$launch_capture_file"
        echo "Strata exited with code $rc." >&2
        engine_no_cover_message
        exit "$rc"
        ;;
esac
if ! repair_engine_packages; then
    rm -f -- "$launch_capture_file"
    exit 1
fi
echo "[engine] retrying the launch after the engine swap."
set +e
strata "${arguments[@]}" 2>&1 | tee "$launch_capture_file"
rc=${PIPESTATUS[0]}
set -e
rm -f -- "$launch_capture_file"
if [[ $rc -ne 0 ]]; then
    echo "Strata exited with code $rc (after an engine-package swap)." >&2
    exit "$rc"
fi
