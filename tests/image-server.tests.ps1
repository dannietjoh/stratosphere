#Requires -Modules Pester
# Runs the image server's Python tests (tests/image_server.tests.py) so the repo's runner picks them up.
# The suite needs Python on PATH (the same interpreter the server runs with).
Describe 'image-server python tests' {
    It 'image_server.tests.py passes' {
        $py = (Get-Command python -ErrorAction Stop).Source
        $tests = Join-Path $PSScriptRoot 'image_server.tests.py'
        # The runner sets $ErrorActionPreference to Stop, which would turn the
        # unittest progress python writes to stderr into terminating errors.
        # Run the suite with Continue so only its exit code decides.
        $ErrorActionPreference = 'Continue'
        & $py $tests
        $exitCode = $LASTEXITCODE
        $exitCode | Should Be 0
    }
}