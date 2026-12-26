#Requires -Modules Pester
# Runs yamlite's Python tests (tests/yamlite.tests.py) so the repo's runner picks them up.
# The suite needs Python on PATH (the same interpreter the launchers read configs with).
Describe 'yamlite python tests' {
    It 'yamlite.tests.py passes' {
        $py = (Get-Command python -ErrorAction Stop).Source
        $tests = Join-Path $PSScriptRoot 'yamlite.tests.py'
        & $py $tests
        $LASTEXITCODE | Should Be 0
    }
}