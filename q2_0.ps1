param(
    [Parameter(Mandatory = $true, Position = 0)]
    [string] $ConfigName
)

$configDir = 'D:\Strata\config'
$configPath = if ([System.IO.Path]::IsAbsolutePath($ConfigName)) {
    $ConfigName
} else {
    Join-Path $configDir $ConfigName
}

if (-not (Test-Path -LiteralPath $configPath -PathType Leaf)) {
    throw "Config file not found: $configPath"
}

$config = Get-Content -LiteralPath $configPath -Raw | ConvertFrom-Json

foreach ($required in 'model', 'context', 'access', 'listen', 'port', 'apiKey') {
    if (-not $config.$required) {
        throw "Config file is missing required parameter: $required"
    }
}

$arguments = @(
    'launch',
    '--model', $config.model,
    '--context', $config.context,
    '--access', $config.access,
    '--listen', $config.listen,
    '--port', $config.port,
    '--api-key', $config.apiKey
)

if ($config.savePreset) {
    $arguments += '--save-preset', $config.savePreset
}
if ($config.noTui) {
    $arguments += '--no-tui'
}
if ($config.yes) {
    $arguments += '--yes'
}
if ($null -ne $config.gpu) {
    $arguments += '--gpu', $config.gpu
}

& strata @arguments
if ($LASTEXITCODE -ne 0) {
    throw "Strata exited with code $LASTEXITCODE."
}
