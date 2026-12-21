#Requires -Modules Pester
# Pester test suite for strata-launch.ps1.
#
# Run with:
#   powershell -NoProfile -ExecutionPolicy Bypass -File tests\run-tests.ps1
# or:
#   Invoke-Pester .\tests\strata-launch.tests.ps1
#
# The launcher normally invokes the real `strata` CLI, which is not present in
# the test environment. Each test therefore installs a lightweight `strata`
# stub function first; the launcher's `& strata @arguments` call resolves to
# the stub, letting the script run end-to-end so we can assert on the
# environment variables and arguments it produces.

$repoRoot = Split-Path -Parent $PSScriptRoot
$scriptPath = Join-Path $repoRoot 'strata-launch.ps1'
$exampleConfigPath = Join-Path $repoRoot 'config.example.json'

# Write a config JSON to a temp file and return its path.
function New-TestConfig {
    param([hashtable]$Config)
    $path = Join-Path $env:TEMP ('strata-test-' + [guid]::NewGuid().ToString() + '.json')
    $Config | ConvertTo-Json | Set-Content -LiteralPath $path
    return $path
}

# Config with only the required fields (model, context).
function Get-MinimalConfig {
    return @{
        model   = 'q2_0'
        context = '256k'
    }
}

# Config with every field populated (required + optional network params).
function Get-FullConfig {
    return @{
        model   = 'q2_0'
        context = '256k'
        access  = 'lan'
        listen  = '192.168.1.23'
        port    = 8080
        apiKey  = 'test-key'
    }
}

Describe 'strata-launch.ps1' {

    BeforeAll {
        # Install a `strata` stub for the duration of the suite. It records the
        # arguments it was invoked with to a file and reports success.
        $script:stubArgsFile = Join-Path $env:TEMP ('strata-stub-args-' + [guid]::NewGuid().ToString() + '.txt')
        function global:strata {
            param([Parameter(ValueFromRemainingArguments = $true)]$rest)
            $rest -join ' ' | Set-Content -LiteralPath $env:STRATA_STUB_ARGS_FILE
            $global:LASTEXITCODE = 0
        }
        $env:STRATA_STUB_ARGS_FILE = $script:stubArgsFile
    }

    AfterAll {
        Remove-Item Function:\strata -ErrorAction SilentlyContinue
        Remove-Item Env:\STRATA_STUB_ARGS_FILE -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $script:stubArgsFile -Force -ErrorAction SilentlyContinue
    }

    Context 'Script and example config are well-formed' {

        It 'parses without syntax errors' {
            $errors = $null
            [System.Management.Automation.Language.Parser]::ParseFile(
                $scriptPath, [ref]$null, [ref]$errors) | Out-Null
            $errors.Count | Should Be 0
        }

        It 'example config is valid JSON' {
            { Get-Content -LiteralPath $exampleConfigPath -Raw | ConvertFrom-Json } | Should Not Throw
        }

        It 'example config defines an env object' {
            $config = Get-Content -LiteralPath $exampleConfigPath -Raw | ConvertFrom-Json
            $config.env | Should Not Be $null
        }
    }

    Context 'Required parameters are enforced' {

        It 'throws when model is missing' {
            $config = Get-MinimalConfig
            $config.Remove('model')
            $path = New-TestConfig $config
            { & $scriptPath $path } | Should Throw
            Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
        }

        It 'throws when context is missing' {
            $config = Get-MinimalConfig
            $config.Remove('context')
            $path = New-TestConfig $config
            { & $scriptPath $path } | Should Throw
            Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
        }

        It 'throws when the config file does not exist' {
            $missing = Join-Path $env:TEMP ('strata-nope-' + [guid]::NewGuid().ToString() + '.json')
            { & $scriptPath $missing } | Should Throw
        }
    }

    Context 'Launch arguments' {

        It 'passes the required parameters to strata' {
            $path = New-TestConfig (Get-MinimalConfig)
            & $scriptPath $path
            $args = Get-Content -LiteralPath $env:STRATA_STUB_ARGS_FILE -Raw
            $args | Should Match 'launch'
            $args | Should Match '--model q2_0'
            $args | Should Match '--context 256k'
            Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
        }

        It 'passes the optional network parameters when present' {
            $path = New-TestConfig (Get-FullConfig)
            & $scriptPath $path
            $args = Get-Content -LiteralPath $env:STRATA_STUB_ARGS_FILE -Raw
            $args | Should Match '--access lan'
            $args | Should Match '--listen 192.168.1.23'
            $args | Should Match '--port 8080'
            $args | Should Match '--api-key-env STRATA_API_KEY'
            $args | Should Not Match 'test-key'
            [System.Environment]::GetEnvironmentVariable('STRATA_API_KEY', 'Process') | Should Be 'test-key'
            [System.Environment]::SetEnvironmentVariable('STRATA_API_KEY', $null, 'Process')
            Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
        }

        It 'omits the optional network parameters when absent' {
            $path = New-TestConfig (Get-MinimalConfig)
            & $scriptPath $path
            $args = Get-Content -LiteralPath $env:STRATA_STUB_ARGS_FILE -Raw
            $args | Should Not Match '--access'
            $args | Should Not Match '--listen'
            $args | Should Not Match '--port'
            $args | Should Not Match '--api-key'
            Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
        }

        It 'includes other optional flags when present' {
            $config = Get-FullConfig
            $config['savePreset'] = 'q2_0'
            $config['noTui'] = $true
            $config['yes'] = $true
            $config['gpu'] = '0'
            $path = New-TestConfig $config
            & $scriptPath $path
            $args = Get-Content -LiteralPath $env:STRATA_STUB_ARGS_FILE -Raw
            $args | Should Match '--save-preset q2_0'
            $args | Should Match '--no-tui'
            $args | Should Match '--yes'
            $args | Should Match '--gpu 0'
            Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
        }

        It 'suppresses --no-tui when -Console is passed even if noTui is set' {
            $config = Get-FullConfig
            $config['noTui'] = $true
            $path = New-TestConfig $config
            & $scriptPath $path -Console
            $args = Get-Content -LiteralPath $env:STRATA_STUB_ARGS_FILE -Raw
            $args | Should Not Match '--no-tui'
            Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
        }

        It 'accepts -Console when the config has no noTui setting' {
            $path = New-TestConfig (Get-MinimalConfig)
            { & $scriptPath $path -Console } | Should Not Throw
            $args = Get-Content -LiteralPath $env:STRATA_STUB_ARGS_FILE -Raw
            $args | Should Not Match '--no-tui'
            Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
        }
    }

    Context 'API key handling' {

        # Other tests use configs with apiKey, which export STRATA_API_KEY into
        # the process environment; start and end each test from a clean slate.
        BeforeEach {
            [System.Environment]::SetEnvironmentVariable('STRATA_API_KEY', $null, 'Process')
        }

        AfterEach {
            [System.Environment]::SetEnvironmentVariable('STRATA_API_KEY', $null, 'Process')
        }

        It 'passes --api-key-env with the named variable when apiKeyEnv is set' {
            $config = Get-MinimalConfig
            $config['apiKeyEnv'] = 'MY_STRATA_KEY'
            $path = New-TestConfig $config
            & $scriptPath $path
            $args = Get-Content -LiteralPath $env:STRATA_STUB_ARGS_FILE -Raw
            $args | Should Match '--api-key-env MY_STRATA_KEY'
            Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
        }

        It 'prefers apiKeyEnv over apiKey when both are set' {
            $config = Get-FullConfig
            $config['apiKeyEnv'] = 'MY_STRATA_KEY'
            $path = New-TestConfig $config
            & $scriptPath $path
            $args = Get-Content -LiteralPath $env:STRATA_STUB_ARGS_FILE -Raw
            $args | Should Match '--api-key-env MY_STRATA_KEY'
            $args | Should Not Match 'test-key'
            [System.Environment]::GetEnvironmentVariable('STRATA_API_KEY', 'Process') | Should Be $null
            Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
        }

        It 'omits key flags when neither apiKey nor apiKeyEnv is set' {
            $path = New-TestConfig (Get-MinimalConfig)
            & $scriptPath $path
            $args = Get-Content -LiteralPath $env:STRATA_STUB_ARGS_FILE -Raw
            $args | Should Not Match '--api-key'
            Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
        }
    }

    Context 'Engine and model options' {

        It 'passes kv and mtp when present' {
            $config = Get-FullConfig
            $config['kv'] = 'int8'
            $config['mtp'] = 'on'
            $path = New-TestConfig $config
            & $scriptPath $path
            $args = Get-Content -LiteralPath $env:STRATA_STUB_ARGS_FILE -Raw
            $args | Should Match '--kv int8'
            $args | Should Match '--mtp on'
            Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
        }

        It 'omits kv and mtp when absent' {
            $path = New-TestConfig (Get-MinimalConfig)
            & $scriptPath $path
            $args = Get-Content -LiteralPath $env:STRATA_STUB_ARGS_FILE -Raw
            $args | Should Not Match '--kv'
            $args | Should Not Match '--mtp'
            Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
        }

        It 'passes engine settings through --set when present' {
            $config = Get-MinimalConfig
            $config['kv-resident'] = 32768
            $config['expert-cache'] = 'auto'
            $config['prefill'] = 'auto'
            $config['spec'] = 2
            $config['spec-min-p'] = 0.5
            $config['vram-reserve-mib'] = 1024
            $path = New-TestConfig $config
            & $scriptPath $path
            $args = Get-Content -LiteralPath $env:STRATA_STUB_ARGS_FILE -Raw
            $args | Should Match '--set kv-resident=32768'
            $args | Should Match '--set expert-cache=auto'
            $args | Should Match '--set prefill=auto'
            $args | Should Match '--set spec=2'
            $args | Should Match '--set spec-min-p=0.5'
            $args | Should Match '--set vram-reserve-mib=1024'
            Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
        }

        It 'omits engine settings when absent' {
            $path = New-TestConfig (Get-MinimalConfig)
            & $scriptPath $path
            $args = Get-Content -LiteralPath $env:STRATA_STUB_ARGS_FILE -Raw
            $args | Should Not Match '--set'
            Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
        }

        It 'passes only the engine settings that are present' {
            $config = Get-MinimalConfig
            $config['spec'] = 2
            $path = New-TestConfig $config
            & $scriptPath $path
            $args = Get-Content -LiteralPath $env:STRATA_STUB_ARGS_FILE -Raw
            $args | Should Match '--set spec=2'
            $args | Should Not Match '--set prefill'
            $args | Should Not Match '--set expert-cache'
            Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
        }
    }

    Context 'Environment variables from config' {

        AfterEach {
            foreach ($name in 'STRATA_TEST_VAR_A', 'STRATA_TEST_VAR_B') {
                [System.Environment]::SetEnvironmentVariable($name, $null, 'Process')
            }
        }

        It 'sets variables defined in the env object' {
            $config = Get-FullConfig
            $config['env'] = @{
                STRATA_TEST_VAR_A = 'alpha'
                STRATA_TEST_VAR_B = 'beta'
            }
            $path = New-TestConfig $config
            & $scriptPath $path
            [System.Environment]::GetEnvironmentVariable('STRATA_TEST_VAR_A', 'Process') | Should Be 'alpha'
            [System.Environment]::GetEnvironmentVariable('STRATA_TEST_VAR_B', 'Process') | Should Be 'beta'
            Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
        }

        It 'is a no-op when no env object is present' {
            $path = New-TestConfig (Get-FullConfig)
            { & $scriptPath $path } | Should Not Throw
            [System.Environment]::GetEnvironmentVariable('STRATA_TEST_VAR_A', 'Process') | Should Be $null
            Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
        }
    }
}