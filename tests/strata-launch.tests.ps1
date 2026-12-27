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
$exampleConfigPath = Join-Path $repoRoot 'config\config.example.yaml'

# Write a config file to a temp file and return its path. The fixtures are
# JSON — still accepted (the launcher reads configs through yamlite.py, and
# JSON is a subset of YAML); the block-style YAML path is covered by the
# dedicated tests below.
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
        # arguments it was invoked with to a file and reports success. When the
        # suite asks for it (STRATA_STUB_STATUS_DEVICES), a `status` call also
        # answers with a canned `--json` snapshot, for the GPU-name fallback.
        $script:stubArgsFile = Join-Path $env:TEMP ('strata-stub-args-' + [guid]::NewGuid().ToString() + '.txt')
        $script:stubMonitorArgsFile = Join-Path $env:TEMP ('strata-stub-monitor-args-' + [guid]::NewGuid().ToString() + '.txt')
        function global:strata {
            param([Parameter(ValueFromRemainingArguments = $true)]$rest)
            if ($env:STRATA_STUB_ARGS_FILE) {
                $rest -join ' ' | Set-Content -LiteralPath $env:STRATA_STUB_ARGS_FILE
            }
            if ($rest.Count -ge 1 -and $rest[0] -eq 'status' -and $env:STRATA_STUB_STATUS_DEVICES) {
                Write-Output $env:STRATA_STUB_STATUS_DEVICES
            }
            # Monitor stub: record the arguments so tests can verify the URL.
            if ($rest.Count -ge 1 -and $rest[0] -eq 'monitor') {
                if ($env:STRATA_STUB_MONITOR_ARGS_FILE) {
                    $rest -join ' ' | Set-Content -LiteralPath $env:STRATA_STUB_MONITOR_ARGS_FILE
                }
                $global:LASTEXITCODE = 0
                return
            }
            if ($rest.Count -ge 1 -and $rest[0] -eq 'launch') {
                # Already-serving stub: print the "Already serving" message so
                # tests can verify the launcher attaches to the monitor.
                if ($env:STRATA_STUB_ALREADY_SERVING) {
                    Write-Output 'Already serving these choices; nothing was restarted.'
                }
            }
            # STRATA_STUB_EXIT makes the stub fail with a specific exit code,
            # so tests can verify the launcher propagates it.
            if ($env:STRATA_STUB_EXIT) {
                $global:LASTEXITCODE = [int]$env:STRATA_STUB_EXIT
            } else {
                $global:LASTEXITCODE = 0
            }
        }
        $env:STRATA_STUB_ARGS_FILE = $script:stubArgsFile
        $env:STRATA_STUB_MONITOR_ARGS_FILE = $script:stubMonitorArgsFile
        # Point the launcher at an empty sandbox components directory so GPU
        # name lookup never runs the real machine's strata-device helper.
        $script:sandboxComponents = Join-Path $env:TEMP ('strata-sandbox-components-' + [guid]::NewGuid().ToString())
        $env:STRATA_COMPONENTS_DIR = $script:sandboxComponents
    }

    AfterAll {
        Remove-Item Function:\strata -ErrorAction SilentlyContinue
        Remove-Item Env:\STRATA_STUB_ARGS_FILE -ErrorAction SilentlyContinue
        Remove-Item Env:\STRATA_STUB_MONITOR_ARGS_FILE -ErrorAction SilentlyContinue
        Remove-Item Env:\STRATA_STUB_STATUS_DEVICES -ErrorAction SilentlyContinue
        Remove-Item Env:\STRATA_STUB_ALREADY_SERVING -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $script:stubArgsFile -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $script:stubMonitorArgsFile -Force -ErrorAction SilentlyContinue
        Remove-Item -Recurse -Force $script:sandboxComponents -ErrorAction SilentlyContinue
    }

    Context 'Script and example config are well-formed' {

        It 'parses without syntax errors' {
            $errors = $null
            [System.Management.Automation.Language.Parser]::ParseFile(
                $scriptPath, [ref]$null, [ref]$errors) | Out-Null
            $errors.Count | Should Be 0
        }

        It 'example config is valid YAML' {
            $yamlite = Join-Path $repoRoot 'yamlite.py'
            & python $yamlite --to-json $exampleConfigPath | Out-Null
            $LASTEXITCODE | Should Be 0
        }

        It 'example config defines an env object' {
            $yamlite = Join-Path $repoRoot 'yamlite.py'
            $config = (& python $yamlite --to-json $exampleConfigPath) | ConvertFrom-Json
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
            $missing = Join-Path $env:TEMP ('strata-nope-' + [guid]::NewGuid().ToString() + '.yaml')
            { & $scriptPath $missing } | Should Throw
        }

        It 'accepts a relative config path (resolved against the working directory)' {
            $path = New-TestConfig (Get-MinimalConfig)
            # Split-Path cannot mix -LiteralPath with -Leaf on PS 5.1 (separate
            # parameter sets), and a bare [Type]::Method($arg) token as a command
            # argument is not evaluated there — evaluate the helpers first.
            $dir = [System.IO.Path]::GetDirectoryName($path)
            $leaf = [System.IO.Path]::GetFileName($path)
            Push-Location -LiteralPath $dir
            try {
                & $scriptPath $leaf
            } finally {
                Pop-Location
            }
            $args = Get-Content -LiteralPath $env:STRATA_STUB_ARGS_FILE -Raw
            $args | Should Match '--model q2_0'
            Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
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

        It 'attaches to running model with strata monitor when -Console and already serving' {
            $config = Get-MinimalConfig
            $config['port'] = 18080
            $config['listen'] = '192.168.1.11'
            $path = New-TestConfig $config
            # Arm the stub to report "Already serving" on the next launch
            $env:STRATA_STUB_ALREADY_SERVING = '1'
            & $scriptPath $path -Console
            # Verify strata monitor was called with the correct URL
            $monitorArgs = Get-Content -LiteralPath $env:STRATA_STUB_MONITOR_ARGS_FILE -Raw -ErrorAction SilentlyContinue
            $monitorArgs | Should Match 'monitor'
            $monitorArgs | Should Match '--url'
            $monitorArgs | Should Match 'http://192.168.1.11:18080'
            Remove-Item Env:\STRATA_STUB_ALREADY_SERVING -ErrorAction SilentlyContinue
            Remove-Item Env:\STRATA_STUB_MONITOR_ARGS_FILE -ErrorAction SilentlyContinue
            Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
        }

        It 'does not attach to monitor when -Console is not passed' {
            $config = Get-MinimalConfig
            $config['port'] = 18080
            $path = New-TestConfig $config
            $env:STRATA_STUB_ALREADY_SERVING = '1'
            # Remove the monitor args file if it exists from a previous test
            if ($env:STRATA_STUB_MONITOR_ARGS_FILE -and (Test-Path -LiteralPath $env:STRATA_STUB_MONITOR_ARGS_FILE)) {
                Remove-Item -LiteralPath $env:STRATA_STUB_MONITOR_ARGS_FILE -Force
            }
            & $scriptPath $path
            # strata monitor should not be called
            $monitorCalled = $false
            if ($env:STRATA_STUB_MONITOR_ARGS_FILE -and (Test-Path -LiteralPath $env:STRATA_STUB_MONITOR_ARGS_FILE)) {
                $monitorCalled = $true
            }
            $monitorCalled | Should Be $false
            Remove-Item Env:\STRATA_STUB_ALREADY_SERVING -ErrorAction SilentlyContinue
            Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
        }

        It 'accepts -Console when the config has no noTui setting' {
            $path = New-TestConfig (Get-MinimalConfig)
            { & $scriptPath $path -Console } | Should Not Throw
            $args = Get-Content -LiteralPath $env:STRATA_STUB_ARGS_FILE -Raw
            $args | Should Not Match '--no-tui'
            Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
        }

        It 'reads a block-style YAML config' {
            $path = Join-Path $env:TEMP ('strata-test-' + [guid]::NewGuid().ToString() + '.yaml')
            @(
                '# a comment',
                'model: q2_0',
                'context: 256k',
                'access: lan',
                'listen: 192.168.1.23',
                'port: 8080',
                'noTui: true',
                'env:',
                '  STRATA_TEST_VAR_Y: yaml-value'
            ) -join "`n" | Set-Content -LiteralPath $path
            & $scriptPath $path
            $args = Get-Content -LiteralPath $env:STRATA_STUB_ARGS_FILE -Raw
            $args | Should Match '--access lan'
            $args | Should Match '--listen 192.168.1.23'
            $args | Should Match '--port 8080'
            $args | Should Match '--no-tui'
            [System.Environment]::GetEnvironmentVariable('STRATA_TEST_VAR_Y', 'Process') | Should Be 'yaml-value'
            [System.Environment]::SetEnvironmentVariable('STRATA_TEST_VAR_Y', $null, 'Process')
            Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
        }

        It 'does not launch with -DryRun' {
            $path = New-TestConfig (Get-MinimalConfig)
            Remove-Item -LiteralPath $env:STRATA_STUB_ARGS_FILE -Force -ErrorAction SilentlyContinue
            { & $scriptPath $path -DryRun } | Should Not Throw
            Test-Path -LiteralPath $env:STRATA_STUB_ARGS_FILE | Should Be $false
            Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
        }

        It 'propagates the strata exit code when the launch fails' {
            $path = New-TestConfig (Get-MinimalConfig)
            $env:STRATA_STUB_EXIT = '42'
            $caught = $null
            try {
                try { & $scriptPath $path } catch { $caught = $_ }
            } finally {
                Remove-Item Env:\STRATA_STUB_EXIT -ErrorAction SilentlyContinue
                Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
            }
            $null -ne $caught | Should Be $true
            $caught.Exception.Message | Should Match 'exited with code 42'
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

        It 'passes kv, mtp and vision when present' {
            $config = Get-FullConfig
            $config['kv'] = 'int8'
            $config['mtp'] = 'on'
            $config['vision'] = 'on'
            $path = New-TestConfig $config
            & $scriptPath $path
            $args = Get-Content -LiteralPath $env:STRATA_STUB_ARGS_FILE -Raw
            $args | Should Match '--kv int8'
            $args | Should Match '--mtp on'
            $args | Should Match '--vision on'
            Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
        }

        It 'omits kv, mtp and vision when absent' {
            $path = New-TestConfig (Get-MinimalConfig)
            & $scriptPath $path
            $args = Get-Content -LiteralPath $env:STRATA_STUB_ARGS_FILE -Raw
            $args | Should Not Match '--kv'
            $args | Should Not Match '--mtp'
            $args | Should Not Match '--vision'
            Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
        }

        It 'omits preWarm when absent' {
            $path = New-TestConfig (Get-MinimalConfig)
            & $scriptPath $path
            $args = Get-Content -LiteralPath $env:STRATA_STUB_ARGS_FILE -Raw
            # preWarm is not passed to strata as a CLI argument, so we just verify
            # the script runs successfully without it
            $args | Should Not Match '--pre-warm'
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

    Context 'Additional launch parameters' {

        It 'passes the additional value parameters when present' {
            $config = Get-MinimalConfig
            $config['preset'] = 'Office'
            $config['modelPath'] = 'D:\models\my-build'
            $config['customLabel'] = 'my-build'
            $config['parallel'] = 4
            $config['drafting'] = 'auto'
            $config['thinking'] = 'on'
            $config['effort'] = 'high'
            $config['backend'] = 'amd'
            $config['gpuRoles'] = '1=main,0=helper'
            $config['tune'] = 'quick'
            $config['poolCores'] = '2,4,6,8'
            $config['feed'] = 'https://feed.example'
            $config['output'] = 'json'
            $path = New-TestConfig $config
            & $scriptPath $path
            $args = Get-Content -LiteralPath $env:STRATA_STUB_ARGS_FILE -Raw
            $args | Should Match '--preset Office'
            # The model path contains backslashes, which are regex escapes in
            # Should Match — assert the flag and a backslash-free piece of it.
            $args | Should Match '--model-path'
            $args | Should Match 'my-build'
            $args | Should Match '--custom-label my-build'
            $args | Should Match '--parallel 4'
            $args | Should Match '--drafting auto'
            $args | Should Match '--thinking on'
            $args | Should Match '--effort high'
            $args | Should Match '--backend amd'
            $args | Should Match '--gpu-roles 1=main,0=helper'
            $args | Should Match '--tune quick'
            $args | Should Match '--pool-cores 2,4,6,8'
            $args | Should Match '--feed https://feed.example'
            $args | Should Match '--output json'
            Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
        }

        It 'passes the additional boolean flags when true' {
            $config = Get-MinimalConfig
            $config['residentExperts'] = $true
            $config['moveData'] = $true
            $config['turboSsd'] = $true
            $config['tuneAllowSmall'] = $true
            $config['turboMax'] = $true
            $config['fastKernels'] = $true
            $config['deterministic'] = $true
            $config['newKey'] = $true
            $config['noApiKey'] = $true
            $config['retune'] = $true
            $config['open'] = $true
            $path = New-TestConfig $config
            & $scriptPath $path
            $args = Get-Content -LiteralPath $env:STRATA_STUB_ARGS_FILE -Raw
            $args | Should Match '--resident-experts'
            $args | Should Match '--move-data'
            $args | Should Match '--turbo-ssd'
            $args | Should Match '--tune-allow-small'
            $args | Should Match '--turbo-max'
            $args | Should Match '--fast-kernels'
            $args | Should Match '--deterministic'
            $args | Should Match '--new-key'
            $args | Should Match '--no-api-key'
            $args | Should Match '--retune'
            $args | Should Match '--open'
            Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
        }

        It 'still launches with --restart when the model is already running' {
            # The stub's status snapshot reports a loaded, ready model: without
            # restart the launcher would stop at the already-running check, with
            # restart it must pass --restart so strata does the restart itself.
            $env:STRATA_STUB_STATUS_DEVICES = '{"snapshot":{"model":{"loaded":true},"instance":{"state":"ready"}}}'
            $config = Get-MinimalConfig
            $config['restart'] = $true
            $path = New-TestConfig $config
            Remove-Item -LiteralPath $env:STRATA_STUB_ARGS_FILE -Force -ErrorAction SilentlyContinue
            & $scriptPath $path
            $args = Get-Content -LiteralPath $env:STRATA_STUB_ARGS_FILE -Raw
            $args | Should Match '--restart'
            Remove-Item Env:\STRATA_STUB_STATUS_DEVICES -ErrorAction SilentlyContinue
            Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
        }

        It 'still launches with --plan when the model is already running' {
            $env:STRATA_STUB_STATUS_DEVICES = '{"snapshot":{"model":{"loaded":true},"instance":{"state":"ready"}}}'
            $config = Get-MinimalConfig
            $config['plan'] = $true
            $path = New-TestConfig $config
            Remove-Item -LiteralPath $env:STRATA_STUB_ARGS_FILE -Force -ErrorAction SilentlyContinue
            & $scriptPath $path
            $args = Get-Content -LiteralPath $env:STRATA_STUB_ARGS_FILE -Raw
            $args | Should Match '--plan'
            Remove-Item Env:\STRATA_STUB_STATUS_DEVICES -ErrorAction SilentlyContinue
            Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
        }

        It 'stops at the already-running check when neither restart nor plan is set' {
            # Same running snapshot: without the flags the launcher must not
            # launch at all (this is what makes the two tests above meaningful).
            $env:STRATA_STUB_STATUS_DEVICES = '{"snapshot":{"model":{"loaded":true},"instance":{"state":"ready"}}}'
            $config = Get-MinimalConfig
            $path = New-TestConfig $config
            Remove-Item -LiteralPath $env:STRATA_STUB_ARGS_FILE -Force -ErrorAction SilentlyContinue
            & $scriptPath $path
            $args = Get-Content -LiteralPath $env:STRATA_STUB_ARGS_FILE -Raw
            $args | Should Not Match 'launch'
            Remove-Item Env:\STRATA_STUB_STATUS_DEVICES -ErrorAction SilentlyContinue
            Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
        }

        It 'omits the additional parameters when absent' {
            $path = New-TestConfig (Get-MinimalConfig)
            & $scriptPath $path
            $args = Get-Content -LiteralPath $env:STRATA_STUB_ARGS_FILE -Raw
            $args | Should Not Match '--preset'
            $args | Should Not Match '--parallel'
            $args | Should Not Match '--turbo'
            $args | Should Not Match '--restart'
            $args | Should Not Match '--plan'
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

    Context 'GPU selection' {

        BeforeAll {
            # A fake engine package whose strata-device stub lists two cards,
            # numbered the way the HIP runtime numbers them. The stub is a
            # .cmd (a real .exe cannot be produced in a test), so the tests
            # point the launcher's STRATA_DEVICE_EXE escape hatch at it; the
            # paths are bridged through environment variables so every test
            # and the AfterAll can find them regardless of scope.
            $script:fakeComponents = Join-Path $env:TEMP ('strata-components-' + [guid]::NewGuid().ToString())
            $engineDir = Join-Path $script:fakeComponents 'engine\0.0.9-test'
            New-Item -ItemType Directory -Path $engineDir -Force | Out-Null
            @(
                '@echo device 0: AMD Radeon RX 6950 XT'
                '@echo   arch gfx1030, 16.0 GiB, wave32'
                '@echo device 1: AMD Radeon RX 7900 XTX'
                '@echo   arch gfx1100, 24.0 GiB, wave32'
                '@exit /b 0'
            ) | Set-Content -LiteralPath (Join-Path $engineDir 'strata-device.cmd')
            $env:STRATA_TEST_COMPONENTS = $script:fakeComponents
            $env:STRATA_TEST_DEVICE = (Join-Path $engineDir 'strata-device.cmd')
            $env:STRATA_COMPONENTS_DIR = $script:fakeComponents
        }

        AfterAll {
            Remove-Item -Recurse -Force $env:STRATA_TEST_COMPONENTS -ErrorAction SilentlyContinue
            Remove-Item Env:\STRATA_COMPONENTS_DIR -ErrorAction SilentlyContinue
            Remove-Item Env:\STRATA_TEST_COMPONENTS -ErrorAction SilentlyContinue
            Remove-Item Env:\STRATA_TEST_DEVICE -ErrorAction SilentlyContinue
            Remove-Item Env:\STRATA_DEVICE_EXE -ErrorAction SilentlyContinue
            Remove-Item Env:\STRATA_STUB_STATUS_DEVICES -ErrorAction SilentlyContinue
        }

        It 'passes card numbers and lists straight through' {
            Remove-Item Env:\STRATA_DEVICE_EXE -ErrorAction SilentlyContinue
            $config = Get-MinimalConfig
            $config['gpu'] = '0,1'
            $path = New-TestConfig $config
            & $scriptPath $path
            $args = Get-Content -LiteralPath $env:STRATA_STUB_ARGS_FILE -Raw
            $args | Should Match '--gpu 0,1'
            Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
        }

        It 'resolves a GPU name to the card number strata-device reports' {
            $env:STRATA_DEVICE_EXE = $env:STRATA_TEST_DEVICE
            $config = Get-MinimalConfig
            $config['gpu'] = 'AMD Radeon RX 6950 XT'
            $path = New-TestConfig $config
            & $scriptPath $path
            $args = Get-Content -LiteralPath $env:STRATA_STUB_ARGS_FILE -Raw
            $args | Should Match '--gpu 0'
            Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
        }

        It 'resolves a GPU name case-insensitively' {
            $env:STRATA_DEVICE_EXE = $env:STRATA_TEST_DEVICE
            $config = Get-MinimalConfig
            $config['gpu'] = 'amd radeon rx 6950 xt'
            $path = New-TestConfig $config
            & $scriptPath $path
            $args = Get-Content -LiteralPath $env:STRATA_STUB_ARGS_FILE -Raw
            $args | Should Match '--gpu 0'
            Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
        }

        It 'resolves a unique partial GPU name' {
            $env:STRATA_DEVICE_EXE = $env:STRATA_TEST_DEVICE
            $config = Get-MinimalConfig
            $config['gpu'] = 'RX 7900 XTX'
            $path = New-TestConfig $config
            & $scriptPath $path
            $args = Get-Content -LiteralPath $env:STRATA_STUB_ARGS_FILE -Raw
            $args | Should Match '--gpu 1'
            Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
        }

        It 'fails when the GPU name matches no card' {
            $env:STRATA_DEVICE_EXE = $env:STRATA_TEST_DEVICE
            $config = Get-MinimalConfig
            $config['gpu'] = 'NVIDIA RTX 4090'
            $path = New-TestConfig $config
            Remove-Item -LiteralPath $env:STRATA_STUB_ARGS_FILE -Force -ErrorAction SilentlyContinue
            { & $scriptPath $path } | Should Throw
            Test-Path -LiteralPath $env:STRATA_STUB_ARGS_FILE | Should Be $false
            Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
        }

        It 'fails when the GPU name matches more than one card' {
            $env:STRATA_DEVICE_EXE = $env:STRATA_TEST_DEVICE
            $config = Get-MinimalConfig
            $config['gpu'] = 'AMD Radeon RX'
            $path = New-TestConfig $config
            Remove-Item -LiteralPath $env:STRATA_STUB_ARGS_FILE -Force -ErrorAction SilentlyContinue
            { & $scriptPath $path } | Should Throw
            Test-Path -LiteralPath $env:STRATA_STUB_ARGS_FILE | Should Be $false
            Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
        }

        It 'falls back to strata status when no engine package is installed' {
            Remove-Item Env:\STRATA_DEVICE_EXE -ErrorAction SilentlyContinue
            $env:STRATA_COMPONENTS_DIR = Join-Path $env:TEMP ('strata-no-components-' + [guid]::NewGuid().ToString())
            $env:STRATA_STUB_STATUS_DEVICES = '{"snapshot":{"devices":[{"index":0,"name":"AMD Radeon RX 6950 XT"},{"index":1,"name":"AMD Radeon RX 7900 XTX"}]}}'
            $config = Get-MinimalConfig
            $config['gpu'] = 'AMD Radeon RX 7900 XTX'
            $path = New-TestConfig $config
            & $scriptPath $path
            $args = Get-Content -LiteralPath $env:STRATA_STUB_ARGS_FILE -Raw
            $args | Should Match '--gpu 1'
            Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
            $env:STRATA_COMPONENTS_DIR = $env:STRATA_TEST_COMPONENTS
            Remove-Item Env:\STRATA_STUB_STATUS_DEVICES -ErrorAction SilentlyContinue
        }

        It 'fails when no GPU source is available' {
            Remove-Item Env:\STRATA_DEVICE_EXE -ErrorAction SilentlyContinue
            $env:STRATA_COMPONENTS_DIR = Join-Path $env:TEMP ('strata-no-components-' + [guid]::NewGuid().ToString())
            Remove-Item Env:\STRATA_STUB_STATUS_DEVICES -ErrorAction SilentlyContinue
            $config = Get-MinimalConfig
            $config['gpu'] = 'AMD Radeon RX 6950 XT'
            $path = New-TestConfig $config
            Remove-Item -LiteralPath $env:STRATA_STUB_ARGS_FILE -Force -ErrorAction SilentlyContinue
            { & $scriptPath $path } | Should Throw
            $args = Get-Content -LiteralPath $env:STRATA_STUB_ARGS_FILE -Raw
            $args | Should Not Match 'launch'
            Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
            $env:STRATA_COMPONENTS_DIR = $env:STRATA_TEST_COMPONENTS
        }
    }

    Context 'Images section sync' {

        BeforeAll {
            # Fake strata-device for the images.gpu name-resolution tests:
            # lists one card (device 0: AMD Radeon RX 6950 XT). A .cmd stub
            # (a real .exe cannot be produced in a test), reached through the
            # launcher's STRATA_DEVICE_EXE escape hatch.
            $script:imagesComponents = Join-Path $env:TEMP ('strata-images-components-' + [guid]::NewGuid().ToString())
            $imagesEngineDir = Join-Path $script:imagesComponents 'engine\0.0.9-test'
            New-Item -ItemType Directory -Path $imagesEngineDir -Force | Out-Null
            @(
                '@echo device 0: AMD Radeon RX 6950 XT'
                '@exit /b 0'
            ) | Set-Content -LiteralPath (Join-Path $imagesEngineDir 'strata-device.cmd')
            $env:STRATA_TEST_IMAGES_DEVICE = (Join-Path $imagesEngineDir 'strata-device.cmd')
        }

        BeforeEach {
            # Sandbox install directory so the tests never touch the real
            # installed run configs on a developer machine.
            $script:imagesInstall = Join-Path $env:TEMP ('strata-sandbox-install-' + [guid]::NewGuid().ToString())
            New-Item -ItemType Directory -Path $script:imagesInstall | Out-Null
            $env:STRATA_INSTALL_DIR = $script:imagesInstall
        }

        AfterEach {
            Remove-Item Env:\STRATA_INSTALL_DIR -ErrorAction SilentlyContinue
            Remove-Item -Recurse -Force $script:imagesInstall -ErrorAction SilentlyContinue
        }

        AfterAll {
            Remove-Item -Recurse -Force $script:imagesComponents -ErrorAction SilentlyContinue
            Remove-Item Env:\STRATA_TEST_IMAGES_DEVICE -ErrorAction SilentlyContinue
            Remove-Item Env:\STRATA_DEVICE_EXE -ErrorAction SilentlyContinue
        }

        It 'merges the images section into the installed run config' {
            $installed = Join-Path $script:imagesInstall 'strata-qwen4-35b-a3b-gsq-rco-iq3_s.json'
            '{"family": "qwen4-35b-a3b", "model": "gsq-rco-iq3_s"}' | Set-Content -LiteralPath $installed
            $config = Get-MinimalConfig
            $config['family'] = 'qwen4-35b-a3b'
            $config['model'] = 'gsq-rco-iq3_s'
            $config['images'] = @{ backend = 'vulkan'; gpu = 0; gpu_policy = 'keep' }
            $path = New-TestConfig $config
            & $scriptPath $path
            $merged = Get-Content -LiteralPath $installed -Raw | ConvertFrom-Json
            $merged.images | Should Not Be $null
            $merged.images.backend | Should Be 'vulkan'
            $merged.images.gpu | Should Be 0
            $merged.images.gpu_policy | Should Be 'keep'
            $merged.model | Should Be 'gsq-rco-iq3_s'    # the rest of the config survives
            Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
        }

        It 'is a no-op on the second run (idempotent)' {
            $installed = Join-Path $script:imagesInstall 'strata-qwen4-35b-a3b-gsq-rco-iq3_s.json'
            '{"family": "qwen4-35b-a3b", "model": "gsq-rco-iq3_s"}' | Set-Content -LiteralPath $installed
            $config = Get-MinimalConfig
            $config['family'] = 'qwen4-35b-a3b'
            $config['model'] = 'gsq-rco-iq3_s'
            $config['images'] = @{ backend = 'vulkan' }
            $path = New-TestConfig $config
            & $scriptPath $path
            $first = Get-Content -LiteralPath $installed -Raw
            & $scriptPath $path
            $second = Get-Content -LiteralPath $installed -Raw
            $second | Should Be $first
            Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
        }

        It 'leaves the installed config untouched when the config declares no images' {
            $installed = Join-Path $script:imagesInstall 'strata-qwen4-35b-a3b-gsq-rco-iq3_s.json'
            '{"family": "qwen4-35b-a3b", "model": "gsq-rco-iq3_s", "tuned": true}' | Set-Content -LiteralPath $installed
            $before = Get-Content -LiteralPath $installed -Raw
            $config = Get-MinimalConfig
            $path = New-TestConfig $config
            & $scriptPath $path
            $after = Get-Content -LiteralPath $installed -Raw
            $after | Should Be $before
            Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
        }

        It 'warns but does not fail when the model is not installed yet' {
            # The sandbox install directory is empty: no installed run config.
            $config = Get-MinimalConfig
            $config['family'] = 'qwen4-35b-a3b'
            $config['model'] = 'gsq-rco-iq3_s'
            $config['images'] = @{ backend = 'vulkan' }
            $path = New-TestConfig $config
            { & $scriptPath $path } | Should Not Throw
            $args = Get-Content -LiteralPath $env:STRATA_STUB_ARGS_FILE -Raw
            $args | Should Match 'launch'
            Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
        }

        It 'throws when images is declared without family' {
            $config = Get-MinimalConfig
            $config['model'] = 'gsq-rco-iq3_s'
            $config['images'] = @{ backend = 'vulkan' }
            $path = New-TestConfig $config
            { & $scriptPath $path } | Should Throw
            Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
        }

        It 'does not sync with -DryRun' {
            $installed = Join-Path $script:imagesInstall 'strata-qwen4-35b-a3b-gsq-rco-iq3_s.json'
            '{"family": "qwen4-35b-a3b", "model": "gsq-rco-iq3_s"}' | Set-Content -LiteralPath $installed
            $before = Get-Content -LiteralPath $installed -Raw
            $config = Get-MinimalConfig
            $config['family'] = 'qwen4-35b-a3b'
            $config['model'] = 'gsq-rco-iq3_s'
            $config['images'] = @{ backend = 'vulkan' }
            $path = New-TestConfig $config
            & $scriptPath $path -DryRun
            $after = Get-Content -LiteralPath $installed -Raw
            $after | Should Be $before
            Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
        }

        It 'resolves a GPU name in images.gpu to the card number' {
            $env:STRATA_DEVICE_EXE = $env:STRATA_TEST_IMAGES_DEVICE
            $installed = Join-Path $script:imagesInstall 'strata-qwen4-35b-a3b-gsq-rco-iq3_s.json'
            '{"family": "qwen4-35b-a3b", "model": "gsq-rco-iq3_s"}' | Set-Content -LiteralPath $installed
            $config = Get-MinimalConfig
            $config['family'] = 'qwen4-35b-a3b'
            $config['model'] = 'gsq-rco-iq3_s'
            $config['images'] = @{ backend = 'vulkan'; gpu = 'AMD Radeon RX 6950 XT' }
            $path = New-TestConfig $config
            & $scriptPath $path
            $merged = Get-Content -LiteralPath $installed -Raw | ConvertFrom-Json
            $merged.images.gpu | Should Be 0
            $merged.images.backend | Should Be 'vulkan'
            Remove-Item Env:\STRATA_DEVICE_EXE -ErrorAction SilentlyContinue
            Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
        }

        It 'passes a numeric images.gpu straight through (as a number)' {
            Remove-Item Env:\STRATA_DEVICE_EXE -ErrorAction SilentlyContinue
            $installed = Join-Path $script:imagesInstall 'strata-qwen4-35b-a3b-gsq-rco-iq3_s.json'
            '{"family": "qwen4-35b-a3b", "model": "gsq-rco-iq3_s"}' | Set-Content -LiteralPath $installed
            $config = Get-MinimalConfig
            $config['family'] = 'qwen4-35b-a3b'
            $config['model'] = 'gsq-rco-iq3_s'
            $config['images'] = @{ backend = 'vulkan'; gpu = '1' }
            $path = New-TestConfig $config
            & $scriptPath $path
            $merged = Get-Content -LiteralPath $installed -Raw | ConvertFrom-Json
            $merged.images.gpu | Should Be 1
            Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
        }

        It 'fails when images.gpu matches no card' {
            $env:STRATA_DEVICE_EXE = $env:STRATA_TEST_IMAGES_DEVICE
            $installed = Join-Path $script:imagesInstall 'strata-qwen4-35b-a3b-gsq-rco-iq3_s.json'
            '{"family": "qwen4-35b-a3b", "model": "gsq-rco-iq3_s"}' | Set-Content -LiteralPath $installed
            $config = Get-MinimalConfig
            $config['family'] = 'qwen4-35b-a3b'
            $config['model'] = 'gsq-rco-iq3_s'
            $config['images'] = @{ backend = 'vulkan'; gpu = 'NVIDIA RTX 4090' }
            $path = New-TestConfig $config
            Remove-Item -LiteralPath $env:STRATA_STUB_ARGS_FILE -Force -ErrorAction SilentlyContinue
            { & $scriptPath $path } | Should Throw
            Test-Path -LiteralPath $env:STRATA_STUB_ARGS_FILE | Should Be $false
            Remove-Item Env:\STRATA_DEVICE_EXE -ErrorAction SilentlyContinue
            Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
        }

        It 'reads the images section from a block-style YAML config' {
            $installed = Join-Path $script:imagesInstall 'strata-qwen4-35b-a3b-gsq-rco-iq3_s.json'
            '{"family": "qwen4-35b-a3b", "model": "gsq-rco-iq3_s"}' | Set-Content -LiteralPath $installed
            $path = Join-Path $env:TEMP ('strata-test-' + [guid]::NewGuid().ToString() + '.yaml')
            @(
                'family: qwen4-35b-a3b',
                'model: gsq-rco-iq3_s',
                'context: 256k',
                'images:',
                '  backend: vulkan',
                '  gpu: 0',
                '  gpu_policy: keep'
            ) -join "`n" | Set-Content -LiteralPath $path
            & $scriptPath $path
            $merged = Get-Content -LiteralPath $installed -Raw | ConvertFrom-Json
            $merged.images.backend | Should Be 'vulkan'
            $merged.images.gpu | Should Be 0
            $merged.images.gpu_policy | Should Be 'keep'
            Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
        }
    }
}