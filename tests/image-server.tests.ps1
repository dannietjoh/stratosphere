#Requires -Modules Pester
# Runs the image server's Python tests (tests/image_server.tests.py) so the repo's runner picks them up.
# The suite needs Python on PATH (the same interpreter the server runs with).
Describe 'image-server python tests' {
    It 'image_server.tests.py passes' {
        $py = (Get-Command python -ErrorAction Stop).Source
        $tests = Join-Path $PSScriptRoot 'image_server.tests.py'
        & $py $tests
        $LASTEXITCODE | Should Be 0
    }
}