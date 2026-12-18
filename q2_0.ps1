$model = 'q2_0'
$apiKeyPath = Join-Path 'D:\Strata\apikeys' $model

if (-not (Test-Path -LiteralPath $apiKeyPath -PathType Leaf)) {
    throw "API key file not found: $apiKeyPath"
}

$apiKey = (Get-Content -LiteralPath $apiKeyPath -Raw).Trim()
if ([string]::IsNullOrWhiteSpace($apiKey)) {
    throw "API key file is empty: $apiKeyPath"
}

$arguments = @(
    'launch',
    '--model', $model,
    '--context', '256k',
    '--access', 'lan',
    '--listen', '192.168.1.11',
    '--port', '18080',
    '--api-key', $apiKey,
    '--save-preset', $model,
    '--no-tui',
    '--yes',
    '--gpu', '0'
)

& strata @arguments
if ($LASTEXITCODE -ne 0) {
    throw "Strata exited with code $LASTEXITCODE."
}
