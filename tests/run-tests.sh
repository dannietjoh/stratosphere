#!/usr/bin/env bash
#
# Test runner for the bash test suites (mirrors tests/run-tests.ps1).
#
# Usage:
#   bash tests/run-tests.sh
#
# Discovers every *.tests.sh in this folder, runs them with bash, and exits
# non-zero if any suite fails, so it can be used in CI or pre-commit hooks.

set -u

shopt -s nullglob
test_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
test_files=("$test_dir"/*.tests.sh)

if [[ ${#test_files[@]} -eq 0 ]]; then
    echo 'No *.tests.sh files found in the tests folder.' >&2
    exit 1
fi

echo "Running ${#test_files[@]} bash test file(s):"
printf '  %s\n' "${test_files[@]}"
echo

status=0
for file in "${test_files[@]}"; do
    bash "$file" || status=1
done

echo
if [[ $status -ne 0 ]]; then
    echo 'RESULT: at least one bash test suite failed.'
    exit 1
fi
echo 'RESULT: all bash test suites passed.'
exit 0
