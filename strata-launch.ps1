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
if ($config.apiKey) {
    $arguments += '--api-key', $config.apiKey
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
