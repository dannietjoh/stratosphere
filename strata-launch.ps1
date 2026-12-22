param(
    [Parameter(Mandatory = $true, Position = 0)]
    [string] $ConfigName,

    # Force noTui off (launch with the console/TUI) regardless of the config.
    [switch] $Console,

    # Skip the engine-package check that keeps the installed main engine
    # compatible with the configured GPU (see Set-EnginePackageForGpu).
    [switch] $NoEngineSwap,

    # Print what the launcher would do — including any engine-package swap —
    # without moving anything and without launching.
    [switch] $DryRun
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

function Get-FolderVersion {
    # Parses the leading version of a package folder name
    # ("0.1.84-windows-x86_64-hip-rdna2" -> 0.1.84); $null when the name does
    # not start with a version.
    param([string]$Name)
    $parsed = $null
    if ($Name -match '^(\d+(?:\.\d+)+)' -and [version]::TryParse($Matches[1], [ref]$parsed)) {
        return $parsed
    }
    return $null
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
        Get-FolderVersion (Split-Path (Split-Path $_ -Parent) -Leaf)
    } -Descending | Select-Object -First 1
    return $best
}

function Get-StrataDeviceList {
    # Returns objects with .index, .name and .arch for every GPU the runtime
    # can see (.arch is $null when the source does not report one — strata-device
    # prints an "arch gfxNNNN" line per card, the status snapshot may not), or
    # $null when the cards cannot be listed at all.
    $deviceExe = Find-StrataDeviceExe
    if ($deviceExe) {
        $output = & $deviceExe --list-devices 2>$null
        if ($LASTEXITCODE -eq 0) {
            $devices = @()
            foreach ($line in @($output)) {
                if ($line -match '^device\s+(\d+):\s*(.+?)\s*$') {
                    $devices += [pscustomobject]@{ index = [int]$Matches[1]; name = $Matches[2]; arch = $null }
                } elseif ($devices.Count -gt 0 -and $line -match '^\s*arch\s+([^\s,]+)') {
                    # The architecture line follows its card's "device N:" line;
                    # it is printed even for cards this engine cannot run.
                    $devices[$devices.Count - 1].arch = $Matches[1]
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
        $devices = @($status.snapshot.devices) |
            Where-Object { $null -ne $_.index -and $_.name } |
            ForEach-Object { [pscustomobject]@{ index = $_.index; name = $_.name; arch = $_.arch } }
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

# --- Main engine package switching ------------------------------------------
# The step-1 GPU check runs the main engine package Strata resolves from
# components\engine\, and engine packages are built per AMD generation: an
# rdna2 package covers gfx1030-1032, an rdna3 package gfx1100-1102/1151. On a
# machine with cards of more than one generation the installed package may not
# cover the configured card — and when several packages are installed the
# resolver prefers the rdna3 build. The launcher therefore keeps the installed
# packages covering the configured GPU(s): packages that do not cover are
# "parked" (moved to a park directory — default <components>\..\parked,
# override with STRATA_ENGINE_PARK_DIR) and a package that covers is moved in.
# Packages are never deleted; a same-named package already at the destination
# is only replaced when it is an identical copy, and a package a running
# process is started from is never moved.

function Get-EngineParkDir {
    if ($env:STRATA_ENGINE_PARK_DIR) {
        return $env:STRATA_ENGINE_PARK_DIR
    }
    $componentsDir = Get-StrataComponentsDir
    # Path.GetDirectoryName avoids Split-Path, whose -LiteralPath set cannot be
    # combined with -Parent on Windows PowerShell 5.1.
    $parentDir = [System.IO.Path]::GetDirectoryName($componentsDir)
    return (Join-Path $parentDir 'parked')
}

function Get-EnginePackages {
    param([string]$Root)
    if (-not (Test-Path -LiteralPath $Root -PathType Container)) {
        return @()
    }
    return @(Get-ChildItem -LiteralPath $Root -Directory -ErrorAction SilentlyContinue)
}

function Get-EnginePackageArchs {
    # The architectures a package declares for itself (engine-component.json,
    # falling back to BUILD.json), or $null when it declares none.
    param([string]$PackageDir)
    foreach ($meta in 'engine-component.json', 'BUILD.json') {
        $path = Join-Path $PackageDir $meta
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
            continue
        }
        try {
            $json = Get-Content -LiteralPath $path -Raw -ErrorAction Stop | ConvertFrom-Json
        } catch {
            continue
        }
        $archs = @($json.archs) | Where-Object { $_ } | ForEach-Object { "$_" }
        if ($archs.Count -gt 0) {
            return $archs
        }
    }
    return $null
}

function Test-EnginePackageCovers {
    param(
        [string]$PackageDir,
        [string[]]$Archs
    )
    $packageArchs = Get-EnginePackageArchs $PackageDir
    if ($null -eq $packageArchs) {
        return $false
    }
    foreach ($arch in $Archs) {
        if ($packageArchs -notcontains $arch) {
            return $false
        }
    }
    return $true
}

function Get-RunningProcesses {
    # Snapshot of every process with an executable path, used to refuse moving
    # a package a running server is started from.
    $processes = @()
    foreach ($process in @(Get-CimInstance -ClassName Win32_Process -ErrorAction SilentlyContinue)) {
        if ($process.ExecutablePath) {
            $processes += [pscustomobject]@{
                id   = $process.ProcessId
                name = $process.Name
                path = $process.ExecutablePath
            }
        }
    }
    return $processes
}

function Find-ProcessUsingDirectory {
    param(
        [string]$Directory,
        [object[]]$Processes
    )
    $prefix = [System.IO.Path]::GetFullPath($Directory).TrimEnd([System.IO.Path]::DirectorySeparatorChar) + [System.IO.Path]::DirectorySeparatorChar
    foreach ($process in $Processes) {
        if ($process.path.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)) {
            return $process
        }
    }
    return $null
}

function Move-EnginePackage {
    param(
        [string]$PackageDir,
        [string]$DestinationRoot,
        [object[]]$Processes
    )
    $name = (Get-Item -LiteralPath $PackageDir).Name
    $user = Find-ProcessUsingDirectory $PackageDir $Processes
    if ($user) {
        throw "Cannot move engine package '$name': process $($user.id) ($($user.name)) is running from it ($($user.path)). Stop that Strata instance first, or pass -NoEngineSwap to skip the engine check."
    }
    $destination = Join-Path $DestinationRoot $name
    if (Test-Path -LiteralPath $destination) {
        # A package with the same name is already at the destination. Replace
        # it only when it is an identical copy (same files, same sizes) — e.g.
        # the parked duplicate of a package that is also installed. Anything
        # else is reported instead of guessed at.
        $source = Get-ChildItem -LiteralPath $PackageDir -Recurse -File -ErrorAction SilentlyContinue |
            Measure-Object -Property Length -Sum
        $existing = Get-ChildItem -LiteralPath $destination -Recurse -File -ErrorAction SilentlyContinue |
            Measure-Object -Property Length -Sum
        if ($source.Count -eq $existing.Count -and $source.Sum -eq $existing.Sum) {
            Remove-Item -LiteralPath $destination -Recurse -Force
        } else {
            throw "Cannot move engine package '$name' to '$DestinationRoot': a different package named '$name' is already there. Move or rename it first."
        }
    }
    if (-not (Test-Path -LiteralPath $DestinationRoot -PathType Container)) {
        New-Item -ItemType Directory -Path $DestinationRoot -Force | Out-Null
    }
    Move-Item -LiteralPath $PackageDir -Destination $DestinationRoot -ErrorAction Stop
}

function Set-EnginePackageForGpu {
    param(
        [int[]]$GpuIndices,
        [switch]$DryRun
    )
    # Resolves the configured card(s) to architectures, then makes sure the
    # installed engine packages cover them (see the switching notes above).
    $devices = Get-StrataDeviceList
    if (-not $devices) {
        Write-Warning 'Engine check skipped: no GPU list is available (no engine package ships strata-device and no Strata instance is running).'
        return
    }
    $wanted = @()
    $wantedDesc = ''
    foreach ($index in $GpuIndices) {
        $device = @($devices | Where-Object { $_.index -eq $index }) | Select-Object -First 1
        if (-not $device) {
            $listing = ($devices | ForEach-Object { "  $($_.index) = $($_.name)" }) -join "`n"
            throw "GPU $index is not a card Strata can see.`nCards Strata can see:`n$listing"
        }
        if (-not $device.arch) {
            Write-Warning "Engine check skipped: no architecture is reported for GPU $index ($($device.name))."
            return
        }
        if ($wanted -notcontains $device.arch) {
            $wanted += $device.arch
        }
        $entry = "GPU $index ($($device.name)): $($device.arch)"
        if ($wantedDesc) {
            $wantedDesc += '; '
        }
        $wantedDesc += $entry
    }

    $componentsDir = Get-StrataComponentsDir
    $engineRoot = Join-Path $componentsDir 'engine'
    $parkDir = Get-EngineParkDir
    $installed = Get-EnginePackages $engineRoot
    $parked = Get-EnginePackages $parkDir

    # A package that declares no architectures cannot be verified against the
    # card; leave everything as it is rather than guess.
    foreach ($package in $installed) {
        if ($null -eq (Get-EnginePackageArchs $package.FullName)) {
            Write-Warning "Engine check skipped: installed package '$($package.Name)' declares no architectures; leaving the installed packages as they are."
            return
        }
    }

    $coveringInstalled = @($installed | Where-Object { Test-EnginePackageCovers -PackageDir $_.FullName -Archs $wanted })
    if ($installed.Count -gt 0 -and $coveringInstalled.Count -eq $installed.Count) {
        return  # every installed package covers the card(s): nothing to do
    }
    if ($coveringInstalled.Count -gt 0) {
        # At least one installed package covers: keep the newest, park the rest.
        $chosen = $coveringInstalled | Sort-Object { Get-FolderVersion $_.Name } -Descending | Select-Object -First 1
        $toPark = @($installed | Where-Object { $_.FullName -ne $chosen.FullName })
        if ($DryRun) {
            foreach ($package in $toPark) {
                Write-Host "[engine] dry run: would park '$($package.Name)' (does not cover $wantedDesc)"
            }
            return
        }
        $processes = Get-RunningProcesses
        foreach ($package in $toPark) {
            Move-EnginePackage -PackageDir $package.FullName -DestinationRoot $parkDir -Processes $processes
            Write-Host "[engine] parked '$($package.Name)' (does not cover $wantedDesc)"
        }
        return
    }

    # No installed package covers; look for one in the park directory.
    $coveringParked = @($parked | Where-Object { Test-EnginePackageCovers -PackageDir $_.FullName -Archs $wanted })
    if ($coveringParked.Count -eq 0) {
        if ($installed.Count -eq 0) {
            Write-Warning "Engine check skipped: no engine package is installed and none in '$parkDir' covers $wantedDesc."
            return
        }
        $installedListing = ($installed | ForEach-Object {
            '  {0} ({1})' -f $_.Name, ((Get-EnginePackageArchs $_.FullName) -join ', ')
        }) -join "`n"
        $parkedListing = if ($parked.Count -gt 0) {
            ($parked | ForEach-Object {
                '  {0} ({1})' -f $_.Name, ((Get-EnginePackageArchs $_.FullName) -join ', ')
            }) -join "`n"
        } else {
            '  (none)'
        }
        throw "No engine package covers $wantedDesc.`nInstalled packages:`n$installedListing`nParked packages:`n$parkedListing`nInstall a package for these architectures (for AMD: strata update --backend hip-rdna2 or hip-rdna3), park one that covers them in '$parkDir', or pass -NoEngineSwap to skip this check."
    }
    $chosen = $coveringParked | Sort-Object { Get-FolderVersion $_.Name } -Descending | Select-Object -First 1
    if ($DryRun) {
        foreach ($package in $installed) {
            Write-Host "[engine] dry run: would park '$($package.Name)' (does not cover $wantedDesc)"
        }
        Write-Host "[engine] dry run: would install '$($chosen.Name)' (covers $wantedDesc) from '$parkDir'"
        return
    }
    $processes = Get-RunningProcesses
    foreach ($package in $installed) {
        Move-EnginePackage -PackageDir $package.FullName -DestinationRoot $parkDir -Processes $processes
        Write-Host "[engine] parked '$($package.Name)' (does not cover $wantedDesc)"
    }
    Move-EnginePackage -PackageDir $chosen.FullName -DestinationRoot $engineRoot -Processes $processes
    Write-Host "[engine] installed '$($chosen.Name)' (covers $wantedDesc)"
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
    $gpuSelection = Resolve-GpuSelection ([string]$config.gpu)
    $arguments += '--gpu', $gpuSelection
    # Keep the installed main engine packages compatible with the card(s)
    # before the step-1 GPU check runs (see Set-EnginePackageForGpu).
    if (-not $NoEngineSwap) {
        Set-EnginePackageForGpu -GpuIndices @(($gpuSelection -split ',') | ForEach-Object { [int]$_ }) -DryRun:$DryRun
    }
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

if ($DryRun) {
    Write-Host 'Dry run: engine check complete; nothing launched.'
} else {
    & strata @arguments
    if ($LASTEXITCODE -ne 0) {
        throw "Strata exited with code $LASTEXITCODE."
    }
}
