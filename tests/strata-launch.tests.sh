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
# Requires: bash, python3 (the launcher itself needs it for JSON parsing).
# The real `strata` CLI is stubbed: a fake `strata` earlier on PATH records
# the arguments and environment it was invoked with, so the suite runs
# anywhere without a model server.

set -u

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="$REPO_ROOT/strata-launch.sh"
EXAMPLE_CONFIG="$REPO_ROOT/config.example.json"

PASS=0
FAIL=0

TEST_TMP="$(mktemp -d)"
trap 'rm -rf "$TEST_TMP"' EXIT

# --- strata stub ---------------------------------------------------------
# Records the arguments (space-joined, like the Pester stub) and a snapshot
# of the environment it inherited, so the tests can assert on both.
STUB_ARGS="$TEST_TMP/stub-args.txt"
STUB_ENV="$TEST_TMP/stub-env.txt"
mkdir -p "$TEST_TMP/bin" "$TEST_TMP/configdir"
cat >"$TEST_TMP/bin/strata" <<'STUB'
#!/usr/bin/env bash
printf '%s ' "$*" >"$STRATA_STUB_ARGS_FILE"
env >"$STRATA_STUB_ENV_FILE"
exit "${STRATA_STUB_EXIT:-0}"
STUB
chmod +x "$TEST_TMP/bin/strata"

export PATH="$TEST_TMP/bin:$PATH"
export STRATA_STUB_ARGS_FILE="$STUB_ARGS"
export STRATA_STUB_ENV_FILE="$STUB_ENV"
export STRATA_CONFIG_DIR="$TEST_TMP/configdir"

# Start from a clean slate: none of the variables the launcher may set are
# predefined (WSL imports Windows user env vars, which could include
# STRATA_API_KEY on a developer machine).
unset STRATA_API_KEY STRATA_TEST_VAR_A STRATA_TEST_VAR_B \
      STRATA_ENGINE_BACKEND STRATA_RDNA2_PERF STRATA_STUB_EXIT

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

# new_config <json> — write a config file, echo its path.
config_seq=0
new_config() {
    config_seq=$((config_seq + 1))
    local path="$TEST_TMP/config-$config_seq.json"
    printf '%s' "$1" >"$path"
    printf '%s' "$path"
}

RC=0
# run_launcher <config-path-or-name> [launcher args...]
run_launcher() {
    : >"$STUB_ARGS"
    : >"$STUB_ENV"
    RC=0
    bash "$SCRIPT" "$@" 2>"$TEST_TMP/stderr.txt" || RC=$?
}

stderr_text() {
    cat "$TEST_TMP/stderr.txt"
}

minimal_json='{"model":"q2_0","context":"256k"}'
full_json='{"model":"q2_0","context":"256k","access":"lan","listen":"192.168.1.23","port":8080,"apiKey":"test-key"}'

printf 'Describing strata-launch.sh\n'

# --- Context: Script and example config are well-formed -------------------

printf ' Context: Script and example config are well-formed\n'

if bash -n "$SCRIPT" 2>"$TEST_TMP/stderr.txt"; then
    ok 'parses without syntax errors'
else
    bad 'parses without syntax errors' "$(stderr_text)"
fi

if python3 -m json.tool "$EXAMPLE_CONFIG" >/dev/null 2>&1; then
    ok 'example config is valid JSON'
else
    bad 'example config is valid JSON'
fi

if python3 -c 'import json,sys; c=json.load(open(sys.argv[1])); sys.exit(0 if isinstance(c.get("env"), dict) else 1)' "$EXAMPLE_CONFIG" 2>/dev/null; then
    ok 'example config defines an env object'
else
    bad 'example config defines an env object'
fi

# --- Context: Required parameters are enforced ----------------------------

printf ' Context: Required parameters are enforced\n'

path="$(new_config '{"context":"256k"}')"
run_launcher "$path"
if [[ $RC -ne 0 ]] && [[ "$(stderr_text)" == *"missing required parameter: model"* ]]; then
    ok 'throws when model is missing'
else
    bad 'throws when model is missing' "rc=$RC stderr=$(stderr_text)"
fi

path="$(new_config '{"model":"q2_0"}')"
run_launcher "$path"
if [[ $RC -ne 0 ]] && [[ "$(stderr_text)" == *"missing required parameter: context"* ]]; then
    ok 'throws when context is missing'
else
    bad 'throws when context is missing' "rc=$RC stderr=$(stderr_text)"
fi

run_launcher "$TEST_TMP/does-not-exist.json"
if [[ $RC -ne 0 ]] && [[ "$(stderr_text)" == *"Config file not found"* ]]; then
    ok 'throws when the config file does not exist'
else
    bad 'throws when the config file does not exist' "rc=$RC stderr=$(stderr_text)"
fi

path="$(new_config '{"model":')"
run_launcher "$path"
if [[ $RC -ne 0 ]] && [[ "$(stderr_text)" == *"Failed to parse config file as JSON"* ]]; then
    ok 'throws when the config is not valid JSON'
else
    bad 'throws when the config is not valid JSON' "rc=$RC stderr=$(stderr_text)"
fi

# --- Context: Launch arguments --------------------------------------------

printf ' Context: Launch arguments\n'

path="$(new_config "$minimal_json")"
run_launcher "$path"
args="$(stub_args)"
assert_eq 'minimal config exits 0' "$RC" '0'
assert_contains 'passes launch subcommand' "$args" 'launch'
assert_contains 'passes --model' "$args" '--model q2_0'
assert_contains 'passes --context' "$args" '--context 256k'

path="$(new_config "$full_json")"
run_launcher "$path"
args="$(stub_args)"
assert_contains 'passes --access' "$args" '--access lan'
assert_contains 'passes --listen' "$args" '--listen 192.168.1.23'
assert_contains 'passes --port' "$args" '--port 8080'
assert_contains 'passes the key via --api-key-env' "$args" '--api-key-env STRATA_API_KEY'
assert_not_contains 'never passes the key itself' "$args" 'test-key'
assert_eq 'exports STRATA_API_KEY for the launch' "$(env_val STRATA_API_KEY)" 'test-key'

path="$(new_config "$minimal_json")"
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
run_launcher "$path" --console
args="$(stub_args)"
assert_eq 'exits 0 with --console' "$RC" '0'
assert_not_contains 'suppresses --no-tui with --console' "$args" '--no-tui'

path="$(new_config "$minimal_json")"
run_launcher "$path" --console
args="$(stub_args)"
assert_eq 'exits 0 with --console and no noTui setting' "$RC" '0'
assert_not_contains 'no --no-tui when config has none' "$args" '--no-tui'

relative='{"model":"q2_0","context":"256k"}'
printf '%s' "$relative" >"$TEST_TMP/configdir/relative-test.json"
run_launcher 'relative-test.json'
args="$(stub_args)"
assert_eq 'resolves relative names against STRATA_CONFIG_DIR' "$RC" '0'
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

config='{"model":"q2_0","context":"256k","kv":"int8","mtp":"on"}'
path="$(new_config "$config")"
run_launcher "$path"
args="$(stub_args)"
assert_contains 'passes --kv' "$args" '--kv int8'
assert_contains 'passes --mtp' "$args" '--mtp on'

path="$(new_config "$minimal_json")"
run_launcher "$path"
args="$(stub_args)"
assert_not_contains 'omits --kv when absent' "$args" '--kv'
assert_not_contains 'omits --mtp when absent' "$args" '--mtp'

config='{"model":"q2_0","context":"256k","kv-resident":32768,"expert-cache":"auto","prefill":"auto","spec":2,"spec-min-p":0.5,"vram-reserve-mib":1024}'
path="$(new_config "$config")"
run_launcher "$path"
args="$(stub_args)"
assert_contains 'passes --set kv-resident' "$args" '--set kv-resident=32768'
assert_contains 'passes --set expert-cache' "$args" '--set expert-cache=auto'
assert_contains 'passes --set prefill' "$args" '--set prefill=auto'
assert_contains 'passes --set spec' "$args" '--set spec=2'
assert_contains 'passes --set spec-min-p' "$args" '--set spec-min-p=0.5'
assert_contains 'passes --set vram-reserve-mib' "$args" '--set vram-reserve-mib=1024'

path="$(new_config "$minimal_json")"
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

config='{"model":"q2_0","context":"256k","env":{"STRATA_TEST_VAR_A":"alpha","STRATA_TEST_VAR_B":"beta"}}'
path="$(new_config "$config")"
run_launcher "$path"
assert_eq 'sets variables defined in the env object (A)' "$(env_val STRATA_TEST_VAR_A)" 'alpha'
assert_eq 'sets variables defined in the env object (B)' "$(env_val STRATA_TEST_VAR_B)" 'beta'

path="$(new_config "$full_json")"
run_launcher "$path"
assert_eq 'is a no-op when no env object is present (A)' "$(env_val STRATA_TEST_VAR_A)" '<unset>'
assert_eq 'is a no-op when no env object is present (B)' "$(env_val STRATA_TEST_VAR_B)" '<unset>'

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
path="$(new_config "$minimal_json")"
run_launcher "$path"
if [[ $RC -eq 42 ]] && [[ "$(stderr_text)" == *"Strata exited with code 42"* ]]; then
    ok 'propagates the strata exit code'
else
    bad 'propagates the strata exit code' "rc=$RC stderr=$(stderr_text)"
fi
unset STRATA_STUB_EXIT

# --- Summary -----------------------------------------------------------------

printf 'Tests completed\n'
printf 'Passed: %d Failed: %d\n' "$PASS" "$FAIL"
if [[ $FAIL -gt 0 ]]; then
    exit 1
fi
exit 0
