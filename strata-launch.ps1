param(
    [Parameter(Mandatory = $true, Position = 0)]
    [string] $ConfigName,

    # Force noTui off (launch with the console/TUI) regardless of the config.
    [switch] $Console
)

$configDir = 'D:\Strata\config'
$configPath = if ([System.IO.Path]::IsPathRooted($ConfigName)) {
    $ConfigName
} else {
    Join-Path $configDir $ConfigName
}

if (-not (Test-Path -LiteralPath $configPath -PathType Leaf)) {
    throw "Config file not found: $configPath"
}

$config = Get-Content -LiteralPath $configPath -Raw | ConvertFrom-Json

foreach ($required in 'model', 'context') {
    if (-not $config.$required) {
        throw "Config file is missing required parameter: $required"
    }
}

$arguments = @(
    'launch',
    '--model', $config.model,
    '--context', $config.context
)

if ($config.access) {
    $arguments += '--access', $config.access
}
if ($config.listen) {
    $arguments += '--listen', $config.listen
}
if ($null -ne $config.port) {
    $arguments += '--port', $config.port
}
# API key: handed to strata via --api-key-env so the key never appears in the
# process command line (which is readable by every process on the machine).
# `apiKeyEnv` names an environment variable that already holds the key (e.g. a
# user or machine variable); `apiKey` holds the key itself and is exported as
# STRATA_API_KEY for this launch. apiKeyEnv wins when both are set.
if ($config.apiKeyEnv) {
    $arguments += '--api-key-env', $config.apiKeyEnv
} elseif ($config.apiKey) {
    [System.Environment]::SetEnvironmentVariable('STRATA_API_KEY', [string]$config.apiKey, 'Process')
    $arguments += '--api-key-env', 'STRATA_API_KEY'
}
if ($config.family) {
    $arguments += '--family', $config.family
}
if ($config.savePreset) {
    $arguments += '--save-preset', $config.savePreset
}
if ($config.noTui -and -not $Console) {
    $arguments += '--no-tui'
}
if ($config.yes) {
    $arguments += '--yes'
}
if ($null -ne $config.gpu) {
    $arguments += '--gpu', $config.gpu
}
if ($config.kv) {
    $arguments += '--kv', $config.kv
}
if ($config.mtp) {
    $arguments += '--mtp', $config.mtp
}

# Advanced engine settings: handed to the engine through the CLI's --set KEY=VALUE
# passthrough. Only passed when the key is present in the config.
foreach ($key in 'kv-resident', 'expert-cache', 'prefill', 'spec', 'spec-min-p', 'vram-reserve-mib') {
    $value = $config.$key
    if ($null -ne $value -and "$value" -ne '') {
        $arguments += '--set', "$key=$value"
    }
}

# Optionally set environment variables for the launch from the config's "env" object.
if ($config.env) {
    foreach ($prop in $config.env.PSObject.Properties) {
        [System.Environment]::SetEnvironmentVariable($prop.Name, [string]$prop.Value, 'Process')
    }
}

& strata @arguments
if ($LASTEXITCODE -ne 0) {
    throw "Strata exited with code $LASTEXITCODE."
}
