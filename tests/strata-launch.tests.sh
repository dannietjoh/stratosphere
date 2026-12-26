#!/usr/bin/env bash
#
# Test suite for strata-launch.sh — plain bash, no test framework required.
#
# Mirrors tests/strata-launch.tests.ps1 (Pester) field for field, plus a few
# bash-specific additions (config-dir resolution, CLI surface, exit-code
# propagation).
#
# Run with:
#   bash tests/strata-launch.tests.sh
# or every bash suite via:
#   bash tests/run-tests.sh
#
# Requires: bash, python3 (the launcher itself needs it for YAML parsing).
# The real `strata` CLI is stubbed: a fake `strata` earlier on PATH records
# the arguments and environment it was invoked with, so the suite runs
# anywhere without a model server.
# Config fixtures appear in both formats: YAML (block style — the format the
# configs use now) and JSON (still accepted: it is a subset of YAML).

set -u

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="$REPO_ROOT/strata-launch.sh"
EXAMPLE_CONFIG="$REPO_ROOT/config/config.example.yaml"

PASS=0
FAIL=0

TEST_TMP="$(mktemp -d)"
trap 'rm -rf "$TEST_TMP"' EXIT

# --- strata stub ---------------------------------------------------------
# Records the arguments (space-joined, like the Pester stub) and a snapshot
# of the environment it inherited, so the tests can assert on both.
# Lazy engine-swap tests: STRATA_STUB_FAIL_ONCE makes the first `launch`
# invocation fail with STRATA_STUB_FAIL_TEXT (the step-1 GPU-check wording)
# and exit 6, so the launcher's swap-and-retry path runs; the retry succeeds.
# The launch counter (STRATA_STUB_COUNT_FILE) lets tests confirm the launcher
# retried exactly once.
STUB_ARGS="$TEST_TMP/stub-args.txt"
STUB_ENV="$TEST_TMP/stub-env.txt"
STUB_COUNT="$TEST_TMP/stub-launch-count.txt"
STUB_MONITOR_ARGS="$TEST_TMP/stub-monitor-args.txt"
mkdir -p "$TEST_TMP/bin"
cat >"$TEST_TMP/bin/strata" <<'STUB'
#!/usr/bin/env bash
if [[ "${1:-}" == "status" && -n "${STRATA_STUB_STATUS_JSON:-}" ]]; then
    printf '%s' "$STRATA_STUB_STATUS_JSON"
fi
printf '%s ' "$*" >"$STRATA_STUB_ARGS_FILE"
env >"$STRATA_STUB_ENV_FILE"
# Monitor stub: record the arguments so tests can verify the URL.
if [[ "${1:-}" == "monitor" ]]; then
    printf '%s ' "$*" >"${STRATA_STUB_MONITOR_ARGS_FILE:-/dev/null}"
    exit 0
fi
if [[ "${1:-}" == "launch" ]]; then
    # Always count launch invocations so tests can assert how many times the
    # launcher launched (a swap-and-retry path launches twice).
    count_file="${STRATA_STUB_COUNT_FILE:-/dev/null}"
    count=0
    if [[ -f "$count_file" ]]; then
        count="$(cat "$count_file")"
    fi
    count=$((count + 1))
    printf '%s' "$count" >"$count_file"
    if [[ -n "${STRATA_STUB_FAIL_ONCE:-}" && "$count" -eq 1 ]]; then
        if [[ -n "${STRATA_STUB_FAIL_TEXT:-}" ]]; then
            printf '%s\n' "$STRATA_STUB_FAIL_TEXT"
        fi
        exit "${STRATA_STUB_FAIL_EXIT:-6}"
    fi
    # Already-serving stub: print the "Already serving" message so tests can
    # verify the launcher attaches to the monitor.
    if [[ -n "${STRATA_STUB_ALREADY_SERVING:-}" ]]; then
        printf 'Already serving these choices; nothing was restarted.\n'
    fi
fi
exit "${STRATA_STUB_EXIT:-0}"
STUB
chmod +x "$TEST_TMP/bin/strata"
export STRATA_STUB_COUNT_FILE="$STUB_COUNT"

export PATH="$TEST_TMP/bin:$PATH"
export STRATA_STUB_ARGS_FILE="$STUB_ARGS"
export STRATA_STUB_ENV_FILE="$STUB_ENV"
export STRATA_STUB_MONITOR_ARGS_FILE="$STUB_MONITOR_ARGS"

# Start from a clean slate: none of the variables the launcher may set are
# predefined (WSL imports Windows user env vars, which could include
# STRATA_API_KEY or STRATA_COMPONENTS_DIR on a developer machine).
unset STRATA_API_KEY STRATA_TEST_VAR_A STRATA_TEST_VAR_B \
      STRATA_ENGINE_BACKEND STRATA_RDNA2_PERF STRATA_STUB_EXIT \
      STRATA_COMPONENTS_DIR STRATA_DEVICE_EXE STRATA_STUB_STATUS_JSON \
      STRATA_STUB_FAIL_ONCE STRATA_STUB_FAIL_TEXT STRATA_STUB_FAIL_EXIT
rm -f "$STUB_COUNT"

# --- helpers -------------------------------------------------------------

ok() {
    PASS=$((PASS + 1))
    printf '  [+] %s\n' "$1"
}

bad() {
    FAIL=$((FAIL + 1))
    printf '  [-] %s\n' "$1"
    if [[ -n "${2:-}" ]]; then
        printf '      %s\n' "$2"
    fi
}

assert_contains() { # assert_contains <desc> <haystack> <needle>
    if [[ "$2" == *"$3"* ]]; then
        ok "$1"
    else
        bad "$1" "expected to contain: $3 | got: $2"
    fi
}

assert_not_contains() { # assert_not_contains <desc> <haystack> <needle>
    if [[ "$2" != *"$3"* ]]; then
        ok "$1"
    else
        bad "$1" "expected NOT to contain: $3 | got: $2"
    fi
}

assert_eq() { # assert_eq <desc> <actual> <expected>
    if [[ "$2" == "$3" ]]; then
        ok "$1"
    else
        bad "$1" "expected: $3 | got: $2"
    fi
}

# env_val <NAME> — value the stub saw for NAME, or <unset>.
env_val() {
    local line
    line="$(grep "^$1=" "$STUB_ENV" | head -n 1)"
    if [[ -z "$line" ]]; then
        printf '<unset>'
    else
        printf '%s' "${line#*=}"
    fi
}

stub_args() {
    cat "$STUB_ARGS"
}

# new_config <yaml-or-json> — write a config file, echo its path.
config_seq=0
new_config() {
    config_seq=$((config_seq + 1))
    local path="$TEST_TMP/config-$config_seq.yaml"
    printf '%s' "$1" >"$path"
    printf '%s' "$path"
}

RC=0
# run_launcher <config-path-or-name> [launcher args...]
run_launcher() {
    : >"$STUB_ARGS"
    : >"$STUB_ENV"
    rm -f "$STUB_COUNT"
    RC=0
    bash "$SCRIPT" "$@" 2>"$TEST_TMP/stderr.txt" || RC=$?
}

# stub_launch_count — how many times the stub was invoked as `launch`.
stub_launch_count() {
    if [[ -f "$STUB_COUNT" ]]; then
        cat "$STUB_COUNT"
    else
        printf '0'
    fi
}

# stub_arch_failure — arm the stub to fail the next launch with the step-1
# GPU-check architecture refusal (wording the launcher's text gate recognises)
# and succeed on the retry, exercising the lazy swap-and-retry path.
stub_arch_failure() {
    export STRATA_STUB_FAIL_ONCE=1
    export STRATA_STUB_FAIL_TEXT='The model could not be installed. AMD GPU 0 cannot be used. use one of: --gpu 1'
}

# clear_stub_failure — disarm the stub so the next launch succeeds first try.
clear_stub_failure() {
    unset STRATA_STUB_FAIL_ONCE STRATA_STUB_FAIL_TEXT STRATA_STUB_FAIL_EXIT
    rm -f "$STUB_COUNT"
}

stderr_text() {
    cat "$TEST_TMP/stderr.txt"
}

minimal_yaml='model: q2_0
context: 256k'
full_yaml='model: q2_0
context: 256k
access: lan
listen: 192.168.1.23
port: 8080
apiKey: test-key'

printf 'Describing strata-launch.sh\n'

# --- Context: Script and example config are well-formed -------------------

printf ' Context: Script and example config are well-formed\n'

if bash -n "$SCRIPT" 2>"$TEST_TMP/stderr.txt"; then
    ok 'parses without syntax errors'
else
    bad 'parses without syntax errors' "$(stderr_text)"
fi

if python3 "$REPO_ROOT/yamlite.py" --to-json "$EXAMPLE_CONFIG" >/dev/null 2>&1; then
    ok 'example config is valid YAML'
else
    bad 'example config is valid YAML'
fi

if python3 -c 'import sys; sys.path.insert(0, sys.argv[2]); import yamlite; c=yamlite.load(sys.argv[1]); sys.exit(0 if isinstance(c.get("env"), dict) else 1)' "$EXAMPLE_CONFIG" "$REPO_ROOT" 2>/dev/null; then
    ok 'example config defines an env object'
else
    bad 'example config defines an env object'
fi

# --- Context: Required parameters are enforced ----------------------------

printf ' Context: Required parameters are enforced\n'

path="$(new_config 'context: 256k')"
run_launcher "$path"
if [[ $RC -ne 0 ]] && [[ "$(stderr_text)" == *"missing required parameter: model"* ]]; then
    ok 'throws when model is missing'
else
    bad 'throws when model is missing' "rc=$RC stderr=$(stderr_text)"
fi

path="$(new_config 'model: q2_0')"
run_launcher "$path"
if [[ $RC -ne 0 ]] && [[ "$(stderr_text)" == *"missing required parameter: context"* ]]; then
    ok 'throws when context is missing'
else
    bad 'throws when context is missing' "rc=$RC stderr=$(stderr_text)"
fi

run_launcher "$TEST_TMP/does-not-exist.yaml"
if [[ $RC -ne 0 ]] && [[ "$(stderr_text)" == *"Config file not found"* ]]; then
    ok 'throws when the config file does not exist'
else
    bad 'throws when the config file does not exist' "rc=$RC stderr=$(stderr_text)"
fi

path="$(new_config "x: 'unclosed")"
run_launcher "$path"
if [[ $RC -ne 0 ]] && [[ "$(stderr_text)" == *"Failed to parse config file as YAML"* ]]; then
    ok 'throws when the config is not valid YAML'
else
    bad 'throws when the config is not valid YAML' "rc=$RC stderr=$(stderr_text)"
fi

# --- Context: Launch arguments --------------------------------------------

printf ' Context: Launch arguments\n'

path="$(new_config "$minimal_yaml")"
run_launcher "$path"
args="$(stub_args)"
assert_eq 'minimal config exits 0' "$RC" '0'
assert_contains 'passes launch subcommand' "$args" 'launch'
assert_contains 'passes --model' "$args" '--model q2_0'
assert_contains 'passes --context' "$args" '--context 256k'

path="$(new_config "$full_yaml")"
run_launcher "$path"
args="$(stub_args)"
assert_contains 'passes --access' "$args" '--access lan'
assert_contains 'passes --listen' "$args" '--listen 192.168.1.23'
assert_contains 'passes --port' "$args" '--port 8080'
assert_contains 'passes the key via --api-key-env' "$args" '--api-key-env STRATA_API_KEY'
assert_not_contains 'never passes the key itself' "$args" 'test-key'
assert_eq 'exports STRATA_API_KEY for the launch' "$(env_val STRATA_API_KEY)" 'test-key'

path="$(new_config "$minimal_yaml")"
run_launcher "$path"
args="$(stub_args)"
assert_not_contains 'omits --access when absent' "$args" '--access'
assert_not_contains 'omits --listen when absent' "$args" '--listen'
assert_not_contains 'omits --port when absent' "$args" '--port'
assert_not_contains 'omits key flags when absent' "$args" '--api-key'

config='{"model":"q2_0","context":"256k","access":"lan","listen":"192.168.1.23","port":8080,"apiKey":"test-key","savePreset":"q2_0","noTui":true,"yes":true,"gpu":"0"}'
path="$(new_config "$config")"
run_launcher "$path"
args="$(stub_args)"
assert_contains 'passes --save-preset' "$args" '--save-preset q2_0'
assert_contains 'passes --no-tui when noTui is true' "$args" '--no-tui'
assert_contains 'passes --yes when yes is true' "$args" '--yes'
assert_contains 'passes --gpu' "$args" '--gpu 0'

config='{"model":"q2_0","context":"256k","noTui":true}'
path="$(new_config "$config")"
# Provide "y" input for the interactive prompt when --console is used
echo "y" | run_launcher "$path" --console
args="$(stub_args)"
assert_eq 'exits 0 with --console' "$RC" '0'
assert_not_contains 'suppresses --no-tui with --console' "$args" '--no-tui'

path="$(new_config "$minimal_yaml")"
# Provide "y" input for the interactive prompt when --console is used
echo "y" | run_launcher "$path" --console
args="$(stub_args)"
assert_eq 'exits 0 with --console and no noTui setting' "$RC" '0'
assert_not_contains 'no --no-tui when config has none' "$args" '--no-tui'

# Test: attaches to running model with strata monitor when --console and already serving
config='{"model":"q2_0","context":"256k","port":18080,"listen":"192.168.1.11"}'
path="$(new_config "$config")"
export STRATA_STUB_ALREADY_SERVING=1
rm -f "$TEST_TMP/stub-monitor-args.txt"
# Provide "y" input for the interactive prompt when --console is used
echo "y" | run_launcher "$path" --console
args="$(stub_args)"
monitor_args="$(cat "$TEST_TMP/stub-monitor-args.txt" 2>/dev/null || echo '')"
assert_eq 'attaches-to-monitor exits 0' "$RC" '0'
assert_contains 'attaches-to-monitor calls monitor' "$monitor_args" 'monitor'
assert_contains 'attaches-to-monitor passes --url' "$monitor_args" '--url'
assert_contains 'attaches-to-monitor uses correct URL' "$monitor_args" 'http://192.168.1.11:18080'
unset STRATA_STUB_ALREADY_SERVING

# Test: does not attach to monitor when --console is not passed
config='{"model":"q2_0","context":"256k","port":18080}'
path="$(new_config "$config")"
export STRATA_STUB_ALREADY_SERVING=1
rm -f "$TEST_TMP/stub-monitor-args.txt"
run_launcher "$path"
args="$(stub_args)"
if [[ ! -f "$TEST_TMP/stub-monitor-args.txt" ]]; then
    ok 'no-monitor-without-console does not call monitor'
else
    bad 'no-monitor-without-console does not call monitor' "monitor was called: $(cat "$TEST_TMP/stub-monitor-args.txt")"
fi
unset STRATA_STUB_ALREADY_SERVING

# Test: accepts a config path relative to the working directory (the path is
# used as-is — there is no config-dir fallback).
printf 'model: q2_0\ncontext: 256k' >"$TEST_TMP/relative-test.yaml"
cd "$TEST_TMP"
run_launcher relative-test.yaml
cd "$OLDPWD"
args="$(stub_args)"
assert_eq 'relative config path resolves against the working directory' "$RC" '0'
assert_contains 'relative config passes --model' "$args" '--model q2_0'

# --- Context: API key handling ---------------------------------------------

printf ' Context: API key handling\n'

config='{"model":"q2_0","context":"256k","apiKeyEnv":"MY_STRATA_KEY"}'
path="$(new_config "$config")"
run_launcher "$path"
args="$(stub_args)"
assert_contains 'passes --api-key-env with the named variable' "$args" '--api-key-env MY_STRATA_KEY'
assert_eq 'does not touch STRATA_API_KEY' "$(env_val STRATA_API_KEY)" '<unset>'

config='{"model":"q2_0","context":"256k","access":"lan","listen":"192.168.1.23","port":8080,"apiKey":"test-key","apiKeyEnv":"MY_STRATA_KEY"}'
path="$(new_config "$config")"
run_launcher "$path"
args="$(stub_args)"
assert_contains 'prefers apiKeyEnv over apiKey' "$args" '--api-key-env MY_STRATA_KEY'
assert_not_contains 'apiKey value never reaches the arguments' "$args" 'test-key'
assert_eq 'apiKey is not exported when apiKeyEnv wins' "$(env_val STRATA_API_KEY)" '<unset>'

# --- Context: Engine and model options -------------------------------------

printf ' Context: Engine and model options\n'

config='{"model":"q2_0","context":"256k","kv":"int8","mtp":"on","vision":"on"}'
path="$(new_config "$config")"
run_launcher "$path"
args="$(stub_args)"
assert_contains 'passes --kv' "$args" '--kv int8'
assert_contains 'passes --mtp' "$args" '--mtp on'
assert_contains 'passes --vision' "$args" '--vision on'

path="$(new_config "$minimal_yaml")"
run_launcher "$path"
args="$(stub_args)"
assert_not_contains 'omits --kv when absent' "$args" '--kv'
assert_not_contains 'omits --mtp when absent' "$args" '--mtp'
assert_not_contains 'omits --vision when absent' "$args" '--vision'

config='model: q2_0
context: 256k
kv-resident: 32768
expert-cache: auto
prefill: auto
spec: 2
spec-min-p: 0.5
vram-reserve-mib: 1024'
path="$(new_config "$config")"
run_launcher "$path"
args="$(stub_args)"
assert_contains 'passes --set kv-resident' "$args" '--set kv-resident=32768'
assert_contains 'passes --set expert-cache' "$args" '--set expert-cache=auto'
assert_contains 'passes --set prefill' "$args" '--set prefill=auto'
assert_contains 'passes --set spec' "$args" '--set spec=2'
assert_contains 'passes --set spec-min-p' "$args" '--set spec-min-p=0.5'
assert_contains 'passes --set vram-reserve-mib' "$args" '--set vram-reserve-mib=1024'

path="$(new_config "$minimal_yaml")"
run_launcher "$path"
args="$(stub_args)"
assert_not_contains 'omits --set when absent' "$args" '--set'

config='{"model":"q2_0","context":"256k","spec":2}'
path="$(new_config "$config")"
run_launcher "$path"
args="$(stub_args)"
assert_contains 'passes only the engine settings that are present' "$args" '--set spec=2'
assert_not_contains 'omits absent --set prefill' "$args" '--set prefill'
assert_not_contains 'omits absent --set expert-cache' "$args" '--set expert-cache'

# --- Context: Environment variables from config ----------------------------

printf ' Context: Environment variables from config\n'

config='model: q2_0
context: 256k
env:
  STRATA_TEST_VAR_A: alpha
  STRATA_TEST_VAR_B: beta'
path="$(new_config "$config")"
run_launcher "$path"
assert_eq 'sets variables defined in the env object (A)' "$(env_val STRATA_TEST_VAR_A)" 'alpha'
assert_eq 'sets variables defined in the env object (B)' "$(env_val STRATA_TEST_VAR_B)" 'beta'

path="$(new_config "$full_yaml")"
run_launcher "$path"
assert_eq 'is a no-op when no env object is present (A)' "$(env_val STRATA_TEST_VAR_A)" '<unset>'
assert_eq 'is a no-op when no env object is present (B)' "$(env_val STRATA_TEST_VAR_B)" '<unset>'

# --- Context: GPU selection ---------------------------------------------------

printf ' Context: GPU selection\n'

# A fake engine package whose strata-device lists two cards, numbered the way
# the HIP runtime numbers them.
GPU_COMPONENTS="$TEST_TMP/components"
mkdir -p "$GPU_COMPONENTS/engine/0.0.9-test"
cat >"$GPU_COMPONENTS/engine/0.0.9-test/strata-device" <<'DEVICE'
#!/usr/bin/env bash
echo "device 0: AMD Radeon RX 6950 XT"
echo "  arch gfx1030, 16.0 GiB, wave32"
echo "device 1: AMD Radeon RX 7900 XTX"
echo "  arch gfx1100, 24.0 GiB, wave32"
exit 0
DEVICE
chmod +x "$GPU_COMPONENTS/engine/0.0.9-test/strata-device"
export STRATA_COMPONENTS_DIR="$GPU_COMPONENTS"

config='{"model":"q2_0","context":"256k","gpu":"0,1"}'
path="$(new_config "$config")"
run_launcher "$path"
assert_eq 'card list exits 0' "$RC" '0'
assert_contains 'passes card lists straight through' "$(stub_args)" '--gpu 0,1'

config='{"model":"q2_0","context":"256k","gpu":"AMD Radeon RX 6950 XT"}'
path="$(new_config "$config")"
run_launcher "$path"
assert_eq 'exact GPU name exits 0' "$RC" '0'
assert_contains 'resolves the GPU name via strata-device' "$(stub_args)" '--gpu 0'

config='{"model":"q2_0","context":"256k","gpu":"amd radeon rx 6950 xt"}'
path="$(new_config "$config")"
run_launcher "$path"
assert_contains 'resolves the GPU name case-insensitively' "$(stub_args)" '--gpu 0'

config='{"model":"q2_0","context":"256k","gpu":"RX 7900 XTX"}'
path="$(new_config "$config")"
run_launcher "$path"
assert_contains 'resolves a unique partial GPU name' "$(stub_args)" '--gpu 1'

# STRATA_DEVICE_EXE points at the helper directly, bypassing the search.
export STRATA_DEVICE_EXE="$GPU_COMPONENTS/engine/0.0.9-test/strata-device"
export STRATA_COMPONENTS_DIR="$TEST_TMP/no-components"
config='{"model":"q2_0","context":"256k","gpu":"AMD Radeon RX 6950 XT"}'
path="$(new_config "$config")"
run_launcher "$path"
assert_contains 'honours STRATA_DEVICE_EXE' "$(stub_args)" '--gpu 0'
unset STRATA_DEVICE_EXE
export STRATA_COMPONENTS_DIR="$GPU_COMPONENTS"

config='{"model":"q2_0","context":"256k","gpu":"NVIDIA RTX 4090"}'
path="$(new_config "$config")"
run_launcher "$path"
if [[ $RC -ne 0 ]] && [[ "$(stderr_text)" == *"did not match any card"* ]]; then
    ok 'fails when the GPU name matches no card'
    assert_not_contains 'does not launch when the name does not match' "$(stub_args)" 'launch'
else
    bad 'fails when the GPU name matches no card' "rc=$RC stderr=$(stderr_text)"
fi

config='{"model":"q2_0","context":"256k","gpu":"AMD Radeon RX"}'
path="$(new_config "$config")"
run_launcher "$path"
if [[ $RC -ne 0 ]] && [[ "$(stderr_text)" == *"matches more than one card"* ]]; then
    ok 'fails when the GPU name matches more than one card'
else
    bad 'fails when the GPU name matches more than one card' "rc=$RC stderr=$(stderr_text)"
fi

# No engine package installed: a running server's status is the fallback.
export STRATA_COMPONENTS_DIR="$TEST_TMP/no-components"
export STRATA_STUB_STATUS_JSON='{"snapshot":{"devices":[{"index":0,"name":"AMD Radeon RX 6950 XT"},{"index":1,"name":"AMD Radeon RX 7900 XTX"}]}}'
config='{"model":"q2_0","context":"256k","gpu":"AMD Radeon RX 7900 XTX"}'
path="$(new_config "$config")"
run_launcher "$path"
assert_eq 'status fallback exits 0' "$RC" '0'
assert_contains 'falls back to strata status when no engine is installed' "$(stub_args)" '--gpu 1'

# Neither an engine package nor a running server: fail loudly, launch nothing.
unset STRATA_STUB_STATUS_JSON
config='{"model":"q2_0","context":"256k","gpu":"AMD Radeon RX 6950 XT"}'
path="$(new_config "$config")"
run_launcher "$path"
if [[ $RC -ne 0 ]] && [[ "$(stderr_text)" == *"no GPU list is available"* ]]; then
    ok 'fails when no GPU source is available'
    assert_not_contains 'does not launch when no GPU source is available' "$(stub_args)" 'launch'
else
    bad 'fails when no GPU source is available' "rc=$RC stderr=$(stderr_text)"
fi

# --- Context: Engine package switching ----------------------------------------

printf ' Context: Engine package switching\n'

# A sandbox with its own components and park directories plus a strata-device
# stub listing two cards (index 0 = gfx1030, index 1 = gfx1100), mirroring a
# two-generation AMD machine.
SWAP_ROOT="$TEST_TMP/engine-swap"
SWAP_COMPONENTS="$SWAP_ROOT/components"
SWAP_PARK="$SWAP_ROOT/parked"
mkdir -p "$SWAP_ROOT"
cat >"$SWAP_ROOT/strata-device" <<'DEVICE'
#!/usr/bin/env bash
echo "device 0: AMD Radeon RX 6950 XT"
echo "  arch gfx1030, 16.0 GiB, wave32"
echo "device 1: AMD Radeon RX 7900 XTX"
echo "  arch gfx1100, 24.0 GiB, wave32"
exit 0
DEVICE
chmod +x "$SWAP_ROOT/strata-device"
export STRATA_DEVICE_EXE="$SWAP_ROOT/strata-device"
export STRATA_COMPONENTS_DIR="$SWAP_COMPONENTS"
export STRATA_ENGINE_PARK_DIR="$SWAP_PARK"

# reset_swap — empty engine and park directories and a disarmed stub for the
# next test; tests that need a failing launch opt in with stub_arch_failure.
reset_swap() {
    rm -rf "$SWAP_COMPONENTS" "$SWAP_PARK"
    mkdir -p "$SWAP_COMPONENTS/engine" "$SWAP_PARK"
    clear_stub_failure
}

# new_test_package <parent-dir> <name> <archs-space-separated> [payload]
# Creates a fake engine package: metadata declaring the architectures plus a
# payload file.
new_test_package() {
    local parent="$1" name="$2" archs="$3" payload="${4:-payload}"
    local dir="$parent/$name"
    mkdir -p "$dir"
    printf '{"archs": %s}' "$(python3 -c 'import json,sys; print(json.dumps(sys.argv[1].split()))' "$archs")" >"$dir/engine-component.json"
    printf '%s' "$payload" >"$dir/payload.txt"
}

reset_swap
new_test_package "$SWAP_COMPONENTS/engine" '0.0.9-test-rdna3' 'gfx1100 gfx1101'
config='{"model":"q2_0","context":"256k","gpu":"1"}'
path="$(new_config "$config")"
run_launcher "$path"
assert_eq 'installed-cover exits 0' "$RC" '0'
assert_contains 'installed-cover passes --gpu' "$(stub_args)" '--gpu 1'
assert_eq 'installed-cover launches once (no repair, no retry)' "$(stub_launch_count)" '1'
if [[ -d "$SWAP_COMPONENTS/engine/0.0.9-test-rdna3" && ! -e "$SWAP_PARK/0.0.9-test-rdna3" ]]; then
    ok 'installed-cover leaves the packages in place'
else
    bad 'installed-cover leaves the packages in place' "engine: $(ls "$SWAP_COMPONENTS/engine") park: $(ls "$SWAP_PARK")"
fi

reset_swap
new_test_package "$SWAP_COMPONENTS/engine" '0.0.9-test-rdna3' 'gfx1100 gfx1101'
new_test_package "$SWAP_PARK" '0.0.9-test-rdna2' 'gfx1030 gfx1031 gfx1032'
config='{"model":"q2_0","context":"256k","gpu":"0"}'
path="$(new_config "$config")"
stub_arch_failure
run_launcher "$path"
assert_eq 'parked-cover exits 0' "$RC" '0'
assert_contains 'parked-cover passes --gpu' "$(stub_args)" '--gpu 0'
assert_eq 'parked-cover fails once then retries once' "$(stub_launch_count)" '2'
if [[ -d "$SWAP_COMPONENTS/engine/0.0.9-test-rdna2" && ! -e "$SWAP_COMPONENTS/engine/0.0.9-test-rdna3" && -d "$SWAP_PARK/0.0.9-test-rdna3" ]]; then
    ok 'parked-cover swaps the packages after the launch fails'
else
    bad 'parked-cover swaps the packages after the launch fails' "engine: $(ls "$SWAP_COMPONENTS/engine") park: $(ls "$SWAP_PARK")"
fi

reset_swap
new_test_package "$SWAP_COMPONENTS/engine" '0.0.9-test-rdna3' 'gfx1100 gfx1101'
new_test_package "$SWAP_COMPONENTS/engine" '0.0.9-test-rdna2' 'gfx1030 gfx1031 gfx1032'
config='{"model":"q2_0","context":"256k","gpu":"1"}'
path="$(new_config "$config")"
stub_arch_failure
run_launcher "$path"
assert_eq 'two-installed exits 0' "$RC" '0'
if [[ -d "$SWAP_COMPONENTS/engine/0.0.9-test-rdna3" && ! -e "$SWAP_COMPONENTS/engine/0.0.9-test-rdna2" && -d "$SWAP_PARK/0.0.9-test-rdna2" ]]; then
    ok 'two-installed parks the package that does not cover after the launch fails'
else
    bad 'two-installed parks the package that does not cover after the launch fails' "engine: $(ls "$SWAP_COMPONENTS/engine") park: $(ls "$SWAP_PARK")"
fi

# Coverage is bad (rdna3 cannot serve GPU 0 / gfx1030) but the failure text is
# a runtime error, so the launcher must not swap: propagate the failure as-is.
reset_swap
new_test_package "$SWAP_COMPONENTS/engine" '0.0.9-test-rdna3' 'gfx1100 gfx1101'
new_test_package "$SWAP_PARK" '0.0.9-test-rdna2' 'gfx1030 gfx1031 gfx1032'
config='{"model":"q2_0","context":"256k","gpu":"0"}'
path="$(new_config "$config")"
export STRATA_STUB_FAIL_ONCE=1
export STRATA_STUB_FAIL_TEXT='The server failed to start: port 18080 is already in use.'
run_launcher "$path"
if [[ $RC -eq 6 ]] && [[ "$(stub_launch_count)" -eq 1 ]]; then
    ok 'non-engine failure propagates without a swap or retry'
else
    bad 'non-engine failure propagates without a swap or retry' "rc=$RC launches=$(stub_launch_count) stderr=$(stderr_text)"
fi
if [[ -d "$SWAP_COMPONENTS/engine/0.0.9-test-rdna3" && ! -e "$SWAP_COMPONENTS/engine/0.0.9-test-rdna2" && -d "$SWAP_PARK/0.0.9-test-rdna2" ]]; then
    ok 'non-engine failure leaves the packages in place'
else
    bad 'non-engine failure leaves the packages in place' "engine: $(ls "$SWAP_COMPONENTS/engine") park: $(ls "$SWAP_PARK")"
fi

reset_swap
new_test_package "$SWAP_COMPONENTS/engine" '0.0.9-test-rdna3' 'gfx1100 gfx1101'
new_test_package "$SWAP_PARK" '0.0.9-test-rdna3' 'gfx1100 gfx1101'
new_test_package "$SWAP_PARK" '0.0.9-test-rdna2' 'gfx1030 gfx1031 gfx1032'
config='{"model":"q2_0","context":"256k","gpu":"0"}'
path="$(new_config "$config")"
stub_arch_failure
run_launcher "$path"
assert_eq 'identical-duplicate exits 0' "$RC" '0'
park_dirs="$(find "$SWAP_PARK" -mindepth 1 -maxdepth 1 -type d | wc -l)"
if [[ -d "$SWAP_COMPONENTS/engine/0.0.9-test-rdna2" && -d "$SWAP_PARK/0.0.9-test-rdna3" && "$park_dirs" -eq 1 ]]; then
    ok 'identical-duplicate replaces the same-named parked copy'
else
    bad 'identical-duplicate replaces the same-named parked copy' "engine: $(ls "$SWAP_COMPONENTS/engine") park: $(ls "$SWAP_PARK")"
fi

reset_swap
new_test_package "$SWAP_COMPONENTS/engine" '0.0.9-test-rdna3' 'gfx1100 gfx1101'
new_test_package "$SWAP_PARK" '0.0.9-test-rdna3' 'gfx1100 gfx1101' 'different'
new_test_package "$SWAP_PARK" '0.0.9-test-rdna2' 'gfx1030 gfx1031 gfx1032'
config='{"model":"q2_0","context":"256k","gpu":"0"}'
path="$(new_config "$config")"
stub_arch_failure
run_launcher "$path"
if [[ $RC -ne 0 ]] && [[ "$(stderr_text)" == *"different package named"* ]]; then
    ok 'different-duplicate refuses the move'
    # The launch was attempted (and failed) before the repair refused.
    assert_contains 'different-duplicate attempted the launch' "$(stub_args)" '--gpu 0'
    if [[ -d "$SWAP_COMPONENTS/engine/0.0.9-test-rdna3" ]]; then
        ok 'different-duplicate leaves the installed package alone'
    else
        bad 'different-duplicate leaves the installed package alone' "engine: $(ls "$SWAP_COMPONENTS/engine")"
    fi
else
    bad 'different-duplicate refuses the move' "rc=$RC stderr=$(stderr_text)"
fi

reset_swap
new_test_package "$SWAP_COMPONENTS/engine" '0.0.9-test-rdna3' 'gfx1100 gfx1101'
config='{"model":"q2_0","context":"256k","gpu":"0"}'
path="$(new_config "$config")"
stub_arch_failure
run_launcher "$path"
if [[ $RC -ne 0 ]] && [[ "$(stderr_text)" == *"no engine package covers"* ]] && [[ "$(stderr_text)" == *"hip-rdna2"* ]]; then
    ok 'nothing-covers fails with guidance'
    assert_contains 'nothing-covers attempted the launch' "$(stub_args)" '--gpu 0'
else
    bad 'nothing-covers fails with guidance' "rc=$RC stderr=$(stderr_text)"
fi

reset_swap
new_test_package "$SWAP_COMPONENTS/engine" '0.0.9-test-rdna3' 'gfx1100 gfx1101'
new_test_package "$SWAP_PARK" '0.0.9-test-rdna2' 'gfx1030 gfx1031 gfx1032'
config='{"model":"q2_0","context":"256k","gpu":"0"}'
path="$(new_config "$config")"
stub_arch_failure
run_launcher "$path" --no-engine-swap
# The launch fails on the GPU check and --no-engine-swap suppresses the repair:
# the failure propagates untouched.
assert_eq 'no-engine-swap propagates the failure' "$RC" '6'
assert_contains 'no-engine-swap passes --gpu' "$(stub_args)" '--gpu 0'
assert_eq 'no-engine-swap does not retry' "$(stub_launch_count)" '1'
if [[ -d "$SWAP_COMPONENTS/engine/0.0.9-test-rdna3" && ! -e "$SWAP_COMPONENTS/engine/0.0.9-test-rdna2" ]]; then
    ok 'no-engine-swap does not move anything'
else
    bad 'no-engine-swap does not move anything' "engine: $(ls "$SWAP_COMPONENTS/engine") park: $(ls "$SWAP_PARK")"
fi

reset_swap
new_test_package "$SWAP_COMPONENTS/engine" '0.0.9-test-rdna3' 'gfx1100 gfx1101'
new_test_package "$SWAP_PARK" '0.0.9-test-rdna2' 'gfx1030 gfx1031 gfx1032'
config='{"model":"q2_0","context":"256k","gpu":"0"}'
path="$(new_config "$config")"
run_launcher "$path" --dry-run
assert_eq 'dry-run exits 0' "$RC" '0'
assert_not_contains 'dry-run does not launch' "$(stub_args)" 'launch'
if [[ -d "$SWAP_COMPONENTS/engine/0.0.9-test-rdna3" && ! -e "$SWAP_COMPONENTS/engine/0.0.9-test-rdna2" ]]; then
    ok 'dry-run does not move anything'
else
    bad 'dry-run does not move anything' "engine: $(ls "$SWAP_COMPONENTS/engine") park: $(ls "$SWAP_PARK")"
fi

reset_swap
mkdir -p "$SWAP_COMPONENTS/engine/0.0.9-test-unknown"
printf 'payload' >"$SWAP_COMPONENTS/engine/0.0.9-test-unknown/payload.txt"
new_test_package "$SWAP_PARK" '0.0.9-test-rdna2' 'gfx1030 gfx1031 gfx1032'
config='{"model":"q2_0","context":"256k","gpu":"0"}'
path="$(new_config "$config")"
stub_arch_failure
run_launcher "$path"
# The launch fails, but an installed package that declares no architectures
# cannot be verified against the card: the repair is skipped and the launch
# failure propagates.
assert_eq 'unknown-archs propagates the failure' "$RC" '6'
assert_contains 'unknown-archs passes --gpu' "$(stub_args)" '--gpu 0'
if [[ -d "$SWAP_COMPONENTS/engine/0.0.9-test-unknown" && ! -e "$SWAP_COMPONENTS/engine/0.0.9-test-rdna2" ]]; then
    ok 'unknown-archs skips the repair and moves nothing'
else
    bad 'unknown-archs skips the repair and moves nothing' "engine: $(ls "$SWAP_COMPONENTS/engine") park: $(ls "$SWAP_PARK")"
fi

# A process whose executable lives inside the package blocks the move
# (checked via /proc; skipped on systems without it, e.g. macOS).
if [[ -d /proc ]]; then
    reset_swap
    new_test_package "$SWAP_COMPONENTS/engine" '0.0.9-test-rdna3' 'gfx1100 gfx1101'
    new_test_package "$SWAP_PARK" '0.0.9-test-rdna2' 'gfx1030 gfx1031 gfx1032'
    cp "$(command -v sleep)" "$SWAP_COMPONENTS/engine/0.0.9-test-rdna3/busy-sleep"
    "$SWAP_COMPONENTS/engine/0.0.9-test-rdna3/busy-sleep" 60 &
    busy_pid=$!
    sleep 0.3
    config='{"model":"q2_0","context":"256k","gpu":"0"}'
    path="$(new_config "$config")"
    stub_arch_failure
    run_launcher "$path"
    if [[ $RC -ne 0 ]] && [[ "$(stderr_text)" == *"running from it"* ]]; then
        ok 'in-use refuses the move'
        # The launch was attempted (and failed) before the repair refused.
        assert_contains 'in-use attempted the launch' "$(stub_args)" '--gpu 0'
        if [[ -d "$SWAP_COMPONENTS/engine/0.0.9-test-rdna3" && ! -e "$SWAP_COMPONENTS/engine/0.0.9-test-rdna2" ]]; then
            ok 'in-use leaves the packages in place'
        else
            bad 'in-use leaves the packages in place' "engine: $(ls "$SWAP_COMPONENTS/engine") park: $(ls "$SWAP_PARK")"
        fi
    else
        bad 'in-use refuses the move' "rc=$RC stderr=$(stderr_text)"
    fi
    kill "$busy_pid" 2>/dev/null
    wait "$busy_pid" 2>/dev/null
    clear_stub_failure
else
    printf '  [skip] in-use refuses the move (no /proc on this system)\n'
fi

# --- Context: CLI surface ---------------------------------------------------

printf ' Context: CLI surface\n'

RC=0
bash "$SCRIPT" --help >"$TEST_TMP/stdout.txt" 2>&1 || RC=$?
if [[ $RC -eq 0 ]] && grep -q 'Usage:' "$TEST_TMP/stdout.txt"; then
    ok '--help prints usage and exits 0'
else
    bad '--help prints usage and exits 0' "rc=$RC"
fi

RC=0
bash "$SCRIPT" --bogus >/dev/null 2>&1 || RC=$?
if [[ $RC -eq 2 ]]; then
    ok 'rejects unknown options with exit 2'
else
    bad 'rejects unknown options with exit 2' "rc=$RC"
fi

RC=0
bash "$SCRIPT" >/dev/null 2>&1 || RC=$?
if [[ $RC -eq 2 ]]; then
    ok 'requires a config argument (exit 2)'
else
    bad 'requires a config argument (exit 2)' "rc=$RC"
fi

export STRATA_STUB_EXIT=42
path="$(new_config "$minimal_yaml")"
run_launcher "$path"
if [[ $RC -eq 42 ]] && [[ "$(stderr_text)" == *"Strata exited with code 42"* ]]; then
    ok 'propagates the strata exit code'
else
    bad 'propagates the strata exit code' "rc=$RC stderr=$(stderr_text)"
fi
unset STRATA_STUB_EXIT

# --- Context: Images section sync --------------------------------------------

printf ' Context: Images section sync\n'

images_install="$TEST_TMP/images-install"
images_empty="$TEST_TMP/images-empty"
mkdir -p "$images_install" "$images_empty"
images_installed="$images_install/strata-qwen4-35b-a3b-gsq-rco-iq3_s.json"
images_config_yaml='model: gsq-rco-iq3_s
context: 256k
family: qwen4-35b-a3b
images:
  backend: vulkan
  gpu: 0
  gpu_policy: keep'

export STRATA_INSTALL_DIR="$images_install"

# merge: the declared section lands in the installed run config, the rest kept.
printf '{"family": "qwen4-35b-a3b", "model": "gsq-rco-iq3_s"}' >"$images_installed"
path="$(new_config "$images_config_yaml")"
run_launcher "$path"
if [[ $RC -eq 0 ]] && python3 -c 'import json,sys; c=json.load(open(sys.argv[1])); sys.exit(0 if c.get("images",{}).get("backend")=="vulkan" and c.get("model")=="gsq-rco-iq3_s" else 1)' "$images_installed" 2>/dev/null; then
    ok 'merges the images section into the installed run config'
else
    bad 'merges the images section into the installed run config' "rc=$RC stderr=$(stderr_text)"
fi

# idempotent: a second launch leaves the file byte-identical.
before="$(cat "$images_installed")"
run_launcher "$path"
assert_eq 'second run is a no-op' "$(cat "$images_installed")" "$before"

# untouched: a config without images never reads or writes the installed config.
printf '{"family": "qwen4-35b-a3b", "model": "gsq-rco-iq3_s", "tuned": true}' >"$images_installed"
untouched_before="$(cat "$images_installed")"
path="$(new_config 'model: gsq-rco-iq3_s
context: 256k
family: qwen4-35b-a3b')"
run_launcher "$path"
assert_eq 'config without images leaves the installed config untouched' "$(cat "$images_installed")" "$untouched_before"

# warns but does not fail when the model is not installed yet.
export STRATA_INSTALL_DIR="$images_empty"
path="$(new_config "$images_config_yaml")"
run_launcher "$path"
if [[ $RC -eq 0 ]] && [[ "$(stderr_text)" == *"no installed run config"* ]] && [[ "$(stub_launch_count)" == "1" ]]; then
    ok 'warns but does not fail when the model is not installed yet'
else
    bad 'warns but does not fail when the model is not installed yet' "rc=$RC stderr=$(stderr_text) launches=$(stub_launch_count)"
fi

# throws when images is declared without family.
export STRATA_INSTALL_DIR="$images_install"
path="$(new_config 'model: gsq-rco-iq3_s
context: 256k
images:
  backend: vulkan')"
run_launcher "$path"
if [[ $RC -ne 0 ]] && [[ "$(stderr_text)" == *"no family"* ]]; then
    ok 'throws when images is declared without family'
else
    bad 'throws when images is declared without family' "rc=$RC stderr=$(stderr_text)"
fi

# images.gpu accepts a GPU name: resolved through the same lookup as the
# general gpu field (STRATA_DEVICE_EXE escape hatch -> fake strata-device).
IMAGES_DEVICE_DIR="$TEST_TMP/images-components/engine/0.0.9-test"
mkdir -p "$IMAGES_DEVICE_DIR"
cat >"$IMAGES_DEVICE_DIR/strata-device" <<'DEVICE'
#!/usr/bin/env bash
echo "device 0: AMD Radeon RX 6950 XT"
echo "  arch gfx1030, 16.0 GiB, wave32"
exit 0
DEVICE
chmod +x "$IMAGES_DEVICE_DIR/strata-device"

printf '{"family": "qwen4-35b-a3b", "model": "gsq-rco-iq3_s"}' >"$images_installed"
path="$(new_config 'model: gsq-rco-iq3_s
context: 256k
family: qwen4-35b-a3b
images:
  backend: vulkan
  gpu: "AMD Radeon RX 6950 XT"')"
export STRATA_DEVICE_EXE="$IMAGES_DEVICE_DIR/strata-device"
run_launcher "$path"
if [[ $RC -eq 0 ]] && python3 -c 'import json,sys; c=json.load(open(sys.argv[1])); sys.exit(0 if c.get("images",{}).get("gpu")==0 else 1)' "$images_installed" 2>/dev/null; then
    ok 'resolves a GPU name in images.gpu to the card number'
else
    bad 'resolves a GPU name in images.gpu to the card number' "rc=$RC stderr=$(stderr_text)"
fi

# a numeric images.gpu string passes straight through, normalised to a number.
path="$(new_config 'model: gsq-rco-iq3_s
context: 256k
family: qwen4-35b-a3b
images:
  backend: vulkan
  gpu: "1"')"
run_launcher "$path"
if [[ $RC -eq 0 ]] && python3 -c 'import json,sys; c=json.load(open(sys.argv[1])); sys.exit(0 if c.get("images",{}).get("gpu")==1 else 1)' "$images_installed" 2>/dev/null; then
    ok 'passes a numeric images.gpu straight through'
else
    bad 'passes a numeric images.gpu straight through' "rc=$RC stderr=$(stderr_text)"
fi

# an unmatchable name fails the launch with the resolution error.
path="$(new_config 'model: gsq-rco-iq3_s
context: 256k
family: qwen4-35b-a3b
images:
  backend: vulkan
  gpu: NVIDIA RTX 4090')"
run_launcher "$path"
if [[ $RC -ne 0 ]] && [[ "$(stderr_text)" == *"could not be resolved"* ]]; then
    ok 'fails when images.gpu matches no card'
else
    bad 'fails when images.gpu matches no card' "rc=$RC stderr=$(stderr_text)"
fi
unset STRATA_DEVICE_EXE

# dry-run prints the plan without touching the installed config or launching.
printf '{"family": "qwen4-35b-a3b", "model": "gsq-rco-iq3_s"}' >"$images_installed"
dry_before="$(cat "$images_installed")"
path="$(new_config "$images_config_yaml")"
run_launcher "$path" --dry-run
assert_eq 'dry-run leaves the installed config untouched' "$(cat "$images_installed")" "$dry_before"
assert_not_contains 'dry-run does not launch' "$(stub_args)" 'launch'

unset STRATA_INSTALL_DIR

# --- Summary -----------------------------------------------------------------

printf 'Tests completed\n'
printf 'Passed: %d Failed: %d\n' "$PASS" "$FAIL"
if [[ $FAIL -gt 0 ]]; then
    exit 1
fi
exit 0
