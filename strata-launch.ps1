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

# GPU selection: "gpu" accepts either card numbers ("0" or "0,1", passed
# straight through to --gpu) or a GPU name as it is called in the OS (e.g.
# "AMD Radeon RX 6950 XT"). A name is resolved to the card number the Strata
# runtime numbers cards with. The lookup runs the installed engine package's
# strata-device helper, which lists every GPU numbered the way the HIP/CUDA
# runtime numbers them — the same numbering --gpu expects; a running server's
# `strata status --json` is the fallback when no engine package is found.
# STRATA_COMPONENTS_DIR overrides where engine packages are looked for (the
# same variable Strata itself uses).
function Get-StrataComponentsDir {
    if ($env:STRATA_COMPONENTS_DIR) {
        return $env:STRATA_COMPONENTS_DIR
    }
    $localAppData = $env:LOCALAPPDATA
    if (-not $localAppData) {
        $localAppData = Join-Path $env:USERPROFILE 'AppData\Local'
    }
    return (Join-Path $localAppData 'Strata\components')
}

function Find-StrataDeviceExe {
    # An explicit STRATA_DEVICE_EXE wins (an escape hatch for unusual setups;
    # the variable Strata itself uses, STRATA_COMPONENTS_DIR, is honoured
    # below for the automatic search).
    if ($env:STRATA_DEVICE_EXE -and (Test-Path -LiteralPath $env:STRATA_DEVICE_EXE -PathType Leaf)) {
        return $env:STRATA_DEVICE_EXE
    }
    $componentsDir = Get-StrataComponentsDir
    if (-not (Test-Path -LiteralPath $componentsDir -PathType Container)) {
        return $null
    }
    $exeName = 'strata-device.exe'
    $candidates = @()
    # Standard engine packages: <components>/engine/<version>-<platform>-<backend>/
    $engineRoot = Join-Path $componentsDir 'engine'
    if (Test-Path -LiteralPath $engineRoot -PathType Container) {
        $candidates += @(Get-ChildItem -LiteralPath $engineRoot -Directory -ErrorAction SilentlyContinue |
            ForEach-Object { Join-Path $_.FullName $exeName } |
            Where-Object { Test-Path -LiteralPath $_ -PathType Leaf })
    }
    # Shape engines: <components>/shapes/<shape>/engine/<version>-<platform>-<backend>/
    $shapesRoot = Join-Path $componentsDir 'shapes'
    if (Test-Path -LiteralPath $shapesRoot -PathType Container) {
        $candidates += @(Get-ChildItem -LiteralPath $shapesRoot -Directory -ErrorAction SilentlyContinue |
            ForEach-Object { Join-Path $_.FullName 'engine' } |
            Where-Object { Test-Path -LiteralPath $_ -PathType Container } |
            ForEach-Object { Get-ChildItem -LiteralPath $_ -Directory -ErrorAction SilentlyContinue } |
            ForEach-Object { Join-Path $_.FullName $exeName } |
            Where-Object { Test-Path -LiteralPath $_ -PathType Leaf })
    }
    if (-not $candidates) {
        return $null
    }
    # Newest engine version first (folder names start with the version, e.g.
    # "0.1.89-windows-x86_64-hip"); folders whose version cannot be parsed
    # sort last.
    $best = $candidates | Sort-Object {
        $folderName = Split-Path (Split-Path $_ -Parent) -Leaf
        $parsed = $null
        if ($folderName -match '^(\d+(?:\.\d+)+)' -and [version]::TryParse($Matches[1], [ref]$parsed)) {
            $parsed
        }
    } -Descending | Select-Object -First 1
    return $best
}

function Get-StrataDeviceList {
    # Returns objects with .index and .name for every GPU the runtime can
    # see, or $null when the cards cannot be listed at all.
    $deviceExe = Find-StrataDeviceExe
    if ($deviceExe) {
        $output = & $deviceExe --list-devices 2>$null
        if ($LASTEXITCODE -eq 0) {
            $devices = @()
            foreach ($line in @($output)) {
                if ($line -match '^device\s+(\d+):\s*(.+?)\s*$') {
                    $devices += [pscustomobject]@{ index = [int]$Matches[1]; name = $Matches[2] }
                }
            }
            if ($devices) {
                return $devices
            }
        }
    }
    # Fallback: ask a running server for its device snapshot.
    try {
        $statusRaw = & strata status --json 2>$null
        if ($LASTEXITCODE -ne 0 -or -not $statusRaw) {
            return $null
        }
        $status = ($statusRaw | Out-String) | ConvertFrom-Json
        $devices = @($status.snapshot.devices) | Where-Object { $null -ne $_.index -and $_.name }
        if ($devices) {
            return $devices
        }
    } catch {
        return $null
    }
    return $null
}

function Resolve-GpuSelection {
    param([string]$Value)
    $trimmed = $Value.Trim()
    # A card number or list of card numbers ("0", "0, 1") passes straight
    # through — the historical behaviour.
    if ($trimmed -match '^\d+(\s*,\s*\d+)*$') {
        return ($trimmed -replace '\s', '')
    }
    $devices = Get-StrataDeviceList
    if (-not $devices) {
        throw "Could not look up GPU name '$trimmed': no GPU list is available. Install a Strata engine (it ships strata-device) or start a Strata instance first, or set gpu to a card number instead of a name."
    }
    # Exact match first (case-insensitive, whitespace-normalised).
    $normalized = ($trimmed -replace '\s+', ' ').Trim()
    $exact = @($devices | Where-Object { (($_.name -replace '\s+', ' ').Trim()) -ieq $normalized })
    if ($exact.Count -eq 1) {
        return [string]$exact[0].index
    }
    # Otherwise a unique card whose name contains what was asked for
    # ("RX 6950 XT" inside "AMD Radeon RX 6950 XT").
    $escaped = [regex]::Escape($normalized)
    $partial = @($devices | Where-Object { (($_.name -replace '\s+', ' ').Trim()) -imatch $escaped })
    if ($partial.Count -eq 1) {
        return [string]$partial[0].index
    }
    $listing = ($devices | ForEach-Object { "  $($_.index) = $($_.name)" }) -join "`n"
    throw "GPU name '$trimmed' did not match exactly one card. Cards Strata can see:`n$listing`nSet gpu to one of these names or to a card number."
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
if ($null -ne $config.gpu -and -not [string]::IsNullOrWhiteSpace([string]$config.gpu)) {
    $arguments += '--gpu', (Resolve-GpuSelection ([string]$config.gpu))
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
