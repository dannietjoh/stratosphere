#Requires -Modules Pester
# Test runner for the Strata repository.
#
# Usage:
#   powershell -NoProfile -ExecutionPolicy Bypass -File tests\run-tests.ps1
#
# Discovers every *.tests.ps1 in this folder, runs them with Pester, and exits
# non-zero if any test fails (so it can be used in CI or pre-commit hooks).

$ErrorActionPreference = 'Stop'

$testFiles = Get-ChildItem -LiteralPath $PSScriptRoot -Filter '*.tests.ps1' |
    Select-Object -ExpandProperty FullName

if (-not $testFiles) {
    Write-Error 'No *.tests.ps1 files found in the tests folder.'
    exit 1
}

Write-Output ('Running ' + $testFiles.Count + ' test file(s):')
$testFiles | ForEach-Object { Write-Output ('  ' + $_) }
Write-Output ''

$result = Invoke-Pester -Script $testFiles -PassThru

if ($result.failedCount -gt 0) {
    Write-Output ''
    Write-Output ('RESULT: ' + $result.failedCount + ' test(s) failed, ' + $result.passedCount + ' passed.')
    exit 1
}

Write-Output ''
Write-Output ('RESULT: all ' + $result.passedCount + ' test(s) passed.')
exit 0