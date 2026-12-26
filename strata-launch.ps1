param(
    [Parameter(Mandatory = $true, Position = 0)]
    [string] $ConfigPath,

    # Force noTui off (launch with the console/TUI) regardless of the config.
    [switch] $Console,

    # Skip the lazy engine-package swap that repairs the installed main engine
    # when a launch fails the step-1 GPU check (see Get-EnginePackageStatus).
    [switch] $NoEngineSwap,

    # Print the launch plan and the engine-coverage report — including what a
    # swap would do if a launch failed the GPU check — without moving anything
    # and without launching.
    [switch] $DryRun,

    # Stop the running model instead of launching it.
    [switch] $Stop
)

# The config path is used as-is: it must be absolute (no config-dir fallback).
if (-not [System.IO.Path]::IsPathRooted($ConfigPath)) {
    throw "Config path must be absolute: $ConfigPath (e.g. D:\Strata\config\q2_0.yaml)"
}

if (-not (Test-Path -LiteralPath $ConfigPath -PathType Leaf)) {
    throw "Config file not found: $ConfigPath"
}

# Configs are YAML (JSON is still accepted — it is a subset), read through
# yamlite.py (stdlib-only Python, the same interpreter the bash launcher uses).
$pyCmd = Get-Command python -ErrorAction SilentlyContinue
if (-not $pyCmd) { $pyCmd = Get-Command py -ErrorAction SilentlyContinue }
if (-not $pyCmd) {
    throw "python is required to read YAML config files (install Python 3 or put it on PATH): $ConfigPath"
}
$pyArgs = @((Join-Path $PSScriptRoot 'yamlite.py'), '--to-json', $ConfigPath)
if ($pyCmd.Name -eq 'py') { $pyArgs = @('-3') + $pyArgs }
$configRaw = & $pyCmd.Source @pyArgs
if ($LASTEXITCODE -ne 0) {
    throw "Failed to parse config file as YAML: $ConfigPath"
}
$config = ($configRaw | Out-String) | ConvertFrom-Json

foreach ($required in 'model', 'context') {
    if (-not $config.$required) {
        throw "Config file is missing required parameter: $required"
    }
}

# If -Stop is passed, stop the running model and exit.
if ($Stop) {
    $stopArgs = @('launch', '--stop')
    if ($config.savePreset) {
        $stopArgs += '--preset', $config.savePreset
    }
    Write-Host "Stopping the running model..."
    & strata @stopArgs
    if ($LASTEXITCODE -ne 0) {
        throw "Failed to stop the model (exit code $LASTEXITCODE)."
    }
    Write-Host "Model stopped successfully."
    return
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

function Get-StrataInstallDir {
    # Where Strata keeps the run configs of installed models: the base config
    # that `strata launch` regenerates the private launch config from on every
    # launch. STRATA_INSTALL_DIR overrides the location (the same variable
    # Strata itself honours).
    if ($env:STRATA_INSTALL_DIR) {
        return $env:STRATA_INSTALL_DIR
    }
    $localAppData = $env:LOCALAPPDATA
    if (-not $localAppData) {
        $localAppData = Join-Path $env:USERPROFILE 'AppData\Local'
    }
    return (Join-Path $localAppData 'Strata\install')
}

function Sync-ImagesSection {
    # Persists the config's "images" section (image generation:
    # POST /v1/images/generations) into the model's installed run config,
    # <install dir>\strata-<family>-<model>.json. `strata launch` deep-copies
    # that installed config into the private launch config on every launch, so
    # a section living only in the launch config is dropped by the next
    # restart; the installed config is the one place that survives every
    # launch. A config that declares no images section is left untouched.
    param([Parameter(Mandatory = $true)][object]$Config)

    if (-not $Config.family) {
        throw "The config declares an 'images' section but has no 'family': family is needed to locate the installed run config."
    }

    # images.gpu accepts a GPU name just like the general "gpu" field: it is
    # resolved to the card number the runtime reports (the same lookup the
    # general field goes through — Resolve-GpuSelection) and the resolved
    # number is what gets persisted, because images.py feeds it straight to
    # GGML_VK_VISIBLE_DEVICES. Numbers and numeric lists pass straight
    # through.
    $images = $Config.images
    if ($images.gpu -is [string]) {
        try {
            $resolvedGpu = Resolve-GpuSelection -Value $images.gpu
        } catch {
            throw "The images section's 'gpu' could not be resolved: $($_.Exception.Message)"
        }
        $images = $Config.images | ConvertTo-Json -Depth 32 | ConvertFrom-Json   # deep copy
        if ($resolvedGpu -match '^\d+$') { $images.gpu = [int]$resolvedGpu } else { $images.gpu = $resolvedGpu }
    }

    $installDir = Get-StrataInstallDir
    if (-not (Test-Path -LiteralPath $installDir -PathType Container)) {
        Write-Warning "[images] install directory not found ($installDir): nothing to sync. The images section applies once the model has been installed (run this launcher again afterwards)."
        return
    }

    # The installed run config is named strata-<tag>.json with tag = family tag
    # + model (lower case); the family tag is normally the family name itself.
    # When the straight guess is missing, fall back to any installed config
    # whose name ends with this model.
    $modelLower = $Config.model.ToLowerInvariant()
    $path = Join-Path $installDir ('strata-' + $Config.family.ToLowerInvariant() + '-' + $modelLower + '.json')
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
        $found = @(Get-ChildItem -LiteralPath $installDir -Filter 'strata-*.json' -File |
            Where-Object { $_.Name.ToLowerInvariant().EndsWith($modelLower + '.json') })
        if ($found.Count -eq 0) {
            Write-Warning "[images] no installed run config for $($Config.family) $($Config.model) in ${installDir}: skipping the images sync (the first launch installs the model; run this launcher again afterwards)."
            return
        }
        if ($found.Count -gt 1) {
            throw "Several installed run configs in $installDir match $($Config.model) ($($found.Name -join ', ')): cannot tell which one the images section belongs to."
        }
        $path = $found[0].FullName
    }

    $json = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json
    if ($json.images) {
        if (($json.images | ConvertTo-Json -Depth 32) -eq ($images | ConvertTo-Json -Depth 32)) {
            Write-Host "[images] installed run config already carries this images section ($path)."
            return
        }
    }
    $json | Add-Member -NotePropertyName 'images' -NotePropertyValue $images -Force
    $tempPath = "$path.tmp"
    # UTF-8 without BOM: the file is read back by Strata's Python JSON loader.
    [System.IO.File]::WriteAllText($tempPath, ($json | ConvertTo-Json -Depth 32) + "`n", (New-Object System.Text.UTF8Encoding($false)))
    Move-Item -LiteralPath $tempPath -Destination $path -Force
    $backend = if ($Config.images.backend) { $Config.images.backend } else { '?' }
    Write-Host "[images] merged the images section (backend '$backend') into $path"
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

# --- Main engine package switching (lazy) -----------------------------------
# The step-1 GPU check runs the main engine package Strata resolves from
# components\engine\, and engine packages are built per AMD generation: an
# rdna2 package covers gfx1030-1032, an rdna3 package gfx1100-1102/1151. The
# check only runs when a model is actually being installed or reconfigured —
# re-launching a model that is already installed skips it — and shape models
# (Qwen4, Inkling) run on their own self-contained shape engines, so the main
# engine's architecture only matters at that setup step.
#
# The launcher therefore swaps engines lazily: it launches first and only acts
# when strata fails the step-1 GPU check because no installed engine package
# covers the configured card. Packages that do not cover are "parked" (moved
# to a park directory — default <components>\..\parked, override with
# STRATA_ENGINE_PARK_DIR) and a package that covers is moved in, then the
# launch is retried once. Steady-state launches succeed and never touch the
# engine packages. Packages are never deleted; a same-named package already at
# the destination is only replaced when it is an identical copy, and a package
# a running process is started from is never moved.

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

function Test-EngineFailureText {
    # True when strata's output reads like the step-1 GPU check refusing the
    # card because the installed engine was not compiled for its architecture
    # — the failure a launch hits when no installed engine package covers the
    # configured GPU. The wording is Strata's, so several phrasings are matched.
    # A launch that fails for any other reason (a port in use, a model crash)
    # does not match and therefore never triggers a swap.
    param([string]$Text)
    if (-not $Text) {
        return $false
    }
    $lower = $Text.ToLower()
    return ($lower.Contains('not an architecture this strata engine was compiled for') -or
            $lower.Contains('cannot be used') -or
            $lower.Contains('could not be installed'))
}

function New-EngineStatus {
    # Builds the status object Get-EnginePackageStatus returns.
    param(
        [string]$Action,
        [bool]$Skip = $false,
        [string]$SkipReason = '',
        [string[]]$Wanted = @(),
        [string]$WantedDesc = '',
        [object[]]$Installed = @(),
        [object[]]$Parked = @(),
        [object[]]$CoveringInstalled = @(),
        [object[]]$CoveringParked = @(),
        [object]$Chosen = $null,
        [string]$EngineRoot = '',
        [string]$ParkDir = ''
    )
    return [pscustomobject]@{
        Action = $Action; Skip = $Skip; SkipReason = $SkipReason; Wanted = $Wanted; WantedDesc = $WantedDesc
        Installed = $Installed; Parked = $Parked; CoveringInstalled = $CoveringInstalled
        CoveringParked = $CoveringParked; Chosen = $Chosen; EngineRoot = $EngineRoot; ParkDir = $ParkDir
    }
}

function Get-EnginePackageStatus {
    # Analysis only (moves nothing): resolves the configured card(s) to
    # architectures and compares them with the installed and parked engine
    # packages. The returned Action says what a repair would do:
    #   none              every installed package covers the card(s)
    #   park-noncovering  some cover; park the rest so the resolver keeps one that covers
    #   install-parked    none installed cover; move a covering one in from the park
    #   nothing-covers    installed packages exist but none covers, and none parked either
    #   no-packages       nothing installed and nothing parked covers
    #   skip              the check cannot be performed (no GPU list / arch / unknown-arch package)
    # Only a GPU that is not a card Strata can see is a hard error.
    param([int[]]$GpuIndices)
    $devices = Get-StrataDeviceList
    if (-not $devices) {
        return New-EngineStatus -Action 'skip' -Skip $true -SkipReason 'no GPU list is available (no engine package ships strata-device and no Strata instance is running).'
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
            return New-EngineStatus -Action 'skip' -Skip $true -SkipReason "no architecture is reported for GPU $index ($($device.name))." -Wanted $wanted -WantedDesc $wantedDesc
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
    # card; do not guess.
    foreach ($package in $installed) {
        if ($null -eq (Get-EnginePackageArchs $package.FullName)) {
            return New-EngineStatus -Action 'skip' -Skip $true -SkipReason "installed package '$($package.Name)' declares no architectures." -Wanted $wanted -WantedDesc $wantedDesc -Installed $installed -Parked $parked -EngineRoot $engineRoot -ParkDir $parkDir
        }
    }

    $coveringInstalled = @($installed | Where-Object { Test-EnginePackageCovers -PackageDir $_.FullName -Archs $wanted })
    $coveringParked = @($parked | Where-Object { Test-EnginePackageCovers -PackageDir $_.FullName -Archs $wanted })

    if ($installed.Count -gt 0 -and $coveringInstalled.Count -eq $installed.Count) {
        return New-EngineStatus -Action 'none' -Wanted $wanted -WantedDesc $wantedDesc -Installed $installed -Parked $parked -CoveringInstalled $coveringInstalled -CoveringParked $coveringParked -EngineRoot $engineRoot -ParkDir $parkDir
    }
    if ($coveringInstalled.Count -gt 0) {
        $chosen = $coveringInstalled | Sort-Object { Get-FolderVersion $_.Name } -Descending | Select-Object -First 1
        return New-EngineStatus -Action 'park-noncovering' -Wanted $wanted -WantedDesc $wantedDesc -Installed $installed -Parked $parked -CoveringInstalled $coveringInstalled -CoveringParked $coveringParked -Chosen $chosen -EngineRoot $engineRoot -ParkDir $parkDir
    }
    if ($coveringParked.Count -gt 0) {
        $chosen = $coveringParked | Sort-Object { Get-FolderVersion $_.Name } -Descending | Select-Object -First 1
        return New-EngineStatus -Action 'install-parked' -Wanted $wanted -WantedDesc $wantedDesc -Installed $installed -Parked $parked -CoveringInstalled $coveringInstalled -CoveringParked $coveringParked -Chosen $chosen -EngineRoot $engineRoot -ParkDir $parkDir
    }
    if ($installed.Count -eq 0) {
        return New-EngineStatus -Action 'no-packages' -Wanted $wanted -WantedDesc $wantedDesc -Installed $installed -Parked $parked -EngineRoot $engineRoot -ParkDir $parkDir
    }
    return New-EngineStatus -Action 'nothing-covers' -Wanted $wanted -WantedDesc $wantedDesc -Installed $installed -Parked $parked -EngineRoot $engineRoot -ParkDir $parkDir
}

function Repair-EnginePackages {
    # Performs the move a 'park-noncovering' or 'install-parked' status calls
    # for (see Get-EnginePackageStatus). Packages are only moved, never deleted;
    # Move-EnginePackage enforces the in-use and identical-copy rails.
    param([object]$Status)
    $processes = Get-RunningProcesses
    if ($Status.Action -eq 'park-noncovering') {
        foreach ($package in $Status.Installed) {
            if ($package.FullName -ne $Status.Chosen.FullName) {
                Move-EnginePackage -PackageDir $package.FullName -DestinationRoot $Status.ParkDir -Processes $processes
                Write-Host "[engine] parked '$($package.Name)' (not kept: the installed set keeps '$($Status.Chosen.Name)', which covers $($Status.WantedDesc))"
            }
        }
        return
    }
    if ($Status.Action -eq 'install-parked') {
        foreach ($package in $Status.Installed) {
            Move-EnginePackage -PackageDir $package.FullName -DestinationRoot $Status.ParkDir -Processes $processes
            Write-Host "[engine] parked '$($package.Name)' (does not cover $($Status.WantedDesc))"
        }
        Move-EnginePackage -PackageDir $Status.Chosen.FullName -DestinationRoot $Status.EngineRoot -Processes $processes
        Write-Host "[engine] installed '$($Status.Chosen.Name)' (covers $($Status.WantedDesc))"
    }
}

function Write-EngineStatusReport {
    # Dry-run report of what the lazy swap would do for the configured
    # card(s) if a launch were to fail on their architecture.
    param([object]$Status)
    if ($Status.Skip) {
        Write-Host "[engine] dry run: the check would be skipped ($($Status.SkipReason))"
        return
    }
    switch ($Status.Action) {
        'none' {
            Write-Host "[engine] dry run: installed packages cover $($Status.WantedDesc); no swap would be needed."
        }
        'park-noncovering' {
            foreach ($package in $Status.Installed) {
                if ($package.FullName -ne $Status.Chosen.FullName) {
                    Write-Host "[engine] dry run: would park '$($package.Name)' (does not cover $($Status.WantedDesc))"
                }
            }
        }
        'install-parked' {
            foreach ($package in $Status.Installed) {
                Write-Host "[engine] dry run: would park '$($package.Name)' (does not cover $($Status.WantedDesc))"
            }
            Write-Host "[engine] dry run: would install '$($Status.Chosen.Name)' (covers $($Status.WantedDesc)) from '$($Status.ParkDir)'"
        }
        'nothing-covers' {
            Write-Host "[engine] dry run: no package covers $($Status.WantedDesc); a launch on this GPU would fail the engine check. Install one (for AMD: strata update --backend hip-rdna2 or hip-rdna3)."
        }
        'no-packages' {
            Write-Host "[engine] dry run: no engine package is installed and none in '$($Status.ParkDir)' covers $($Status.WantedDesc)."
        }
    }
    Write-Host '[engine] dry run: the swap happens automatically only if a launch fails on the architecture of the configured GPU.'
}

function Test-ModelIsRunning {
    # Checks if a model is already running at the given URL.
    # Returns $true if the model is loaded and ready, $false otherwise.
    param(
        [string]$ServerUrl
    )
    
    try {
        $statusJson = & strata status --url $ServerUrl --json 2>$null | Out-String
        if ($LASTEXITCODE -eq 0 -and $statusJson) {
            $status = $statusJson | ConvertFrom-Json
            $isLoaded = $status.snapshot.model.loaded -eq $true
            $instanceState = $status.snapshot.instance.state
            $requestCount = $status.snapshot.totals.requests
            
            # Model is running if loaded AND instance is ready
            return ($isLoaded -and $instanceState -eq 'ready')
        }
    } catch {
        # Ignore errors; assume not running
    }
    
    return $false
}

function Invoke-ModelPreWarm {
    # Pre-warms the model by polling for readiness and sending a minimal request.
    # This compensates for Strata's lack of built-in model pre-warming support.
    param(
        [string]$ServerUrl,
        [string]$ApiKeyEnv = 'STRATA_API_KEY',
        [int]$TimeoutSeconds = 300,
        [int]$PollIntervalSeconds = 2
    )
    
    # Check if the model is already ready and pre-warmed; if so, skip pre-warming entirely.
    # Pre-warming is skipped if the model is loaded, ready, AND warm (recently used).
    # A model is "cold" and should be pre-warmed if:
    # - It was recently started (boot_time < 5 minutes ago), OR
    # - It hasn't been used recently (last request > 5 minutes ago or no requests)
    try {
        $statusJson = & strata status --url $ServerUrl --json 2>$null | Out-String
        if ($LASTEXITCODE -eq 0 -and $statusJson) {
            $status = $statusJson | ConvertFrom-Json
            $isLoaded = $status.snapshot.model.loaded -eq $true
            $instanceState = $status.snapshot.instance.state
            $bootTime = $status.snapshot.instance.boot_time
            
            if (-not $isLoaded -or $instanceState -ne 'ready') {
                # Model not loaded or not ready, proceed with pre-warming
                Write-Host '[prewarm] Model is not loaded or not ready; proceeding with pre-warming...'
            } else {
                $thresholdSeconds = 300  # 5 minutes
                $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
                
                # Check if server was recently started (always pre-warm fresh boots)
                if ($bootTime -and ($now - $bootTime) -lt $thresholdSeconds) {
                    $timeSinceBoot = $now - $bootTime
                    Write-Host "[prewarm] Server started ${timeSinceBoot}s ago (fresh boot); proceeding with pre-warming..."
                } else {
                    # Check if model has been used recently (warm check)
                    $recentRequests = $status.snapshot.recent
                    $isWarm = $false
                    
                    if ($recentRequests -and $recentRequests.Count -gt 0) {
                        # Find the most recent request timestamp
                        $mostRecentTime = ($recentRequests | ForEach-Object { $_.time } | Measure-Object -Maximum).Maximum
                        $timeSinceLastRequest = $now - $mostRecentTime
                        
                        if ($timeSinceLastRequest -lt $thresholdSeconds) {
                            Write-Host "[prewarm] Model is warm (last request ${timeSinceLastRequest}s ago); skipping pre-warming."
                            return
                        }
                    }
                    
                    if (-not $isWarm) {
                        Write-Host '[prewarm] Model is cold (not recently used); proceeding with pre-warming...'
                    }
                }
            }
        }
    } catch {
        # Ignore errors; model may not be ready yet, proceed with polling
    }
    
    Write-Host '[prewarm] Starting model pre-warming...'
    
    # Poll for readiness using strata status
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    $ready = $false
    
    while ((Get-Date) -lt $deadline) {
        try {
            $statusJson = & strata status --url $ServerUrl --json 2>$null | Out-String
            if ($LASTEXITCODE -eq 0 -and $statusJson) {
                $status = $statusJson | ConvertFrom-Json
                if ($status.snapshot.model.loaded -eq $true) {
                    $ready = $true
                    break
                }
            }
        } catch {
            # Ignore errors during polling; model may not be ready yet
        }
        Start-Sleep -Seconds $PollIntervalSeconds
    }
    
    if (-not $ready) {
        Write-Warning '[prewarm] Model did not become ready within timeout; skipping warmup request.'
        return
    }
    
    Write-Host '[prewarm] Model is ready; sending warmup request...'
    
    # Send a minimal warmup request
    try {
        $apiKey = [System.Environment]::GetEnvironmentVariable($ApiKeyEnv, 'Process')
        $headers = @{}
        if ($apiKey) {
            $headers['Authorization'] = "Bearer $apiKey"
        }
        
        $body = @{
            model = 'default'
            messages = @(
                @{
                    role = 'user'
                    content = 'hi'
                }
            )
            max_tokens = 1
            temperature = 0
        } | ConvertTo-Json -Depth 3
        
        $response = Invoke-RestMethod -Uri "$ServerUrl/v1/chat/completions" `
            -Method Post `
            -Headers $headers `
            -ContentType 'application/json' `
            -Body $body `
            -TimeoutSec 60 `
            -ErrorAction Stop
        
        Write-Host '[prewarm] Warmup request completed successfully.'
    } catch {
        Write-Warning "[prewarm] Warmup request failed: $($_.Exception.Message)"
    }
}

# Image generation: when the config declares an "images" section, persist it
# into the model's installed run config before launching, so the
# POST /v1/images/generations route survives every launch (see
# Sync-ImagesSection). Skipped for -Stop (nothing is launched — it exits
# above) and -DryRun (the plan is printed without touching files).
if ($config.images) {
    if ($DryRun) {
        Write-Host "[dry-run] config declares an images section (backend '$($config.images.backend)'); it would be merged into the installed run config at launch."
    } else {
        Sync-ImagesSection -Config $config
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
$gpuIndices = $null
if ($null -ne $config.gpu -and -not [string]::IsNullOrWhiteSpace([string]$config.gpu)) {
    $gpuSelection = Resolve-GpuSelection ([string]$config.gpu)
    $arguments += '--gpu', $gpuSelection
    # Remember the card(s) so a failed launch can be repaired: the engine
    # package is only swapped after strata reports the step-1 GPU-check failure
    # (see the lazy engine-swap note above), never before a successful launch.
    $gpuIndices = @(($gpuSelection -split ',') | ForEach-Object { [int]$_ })
}
# A GPU is configured when the index list is non-empty — test membership
# explicitly, because card 0 is valid and PowerShell treats the array @(0)
# as falsy in a boolean context (which would wrongly skip the engine check).
$gpuConfigured = ($null -ne $gpuIndices -and $gpuIndices.Count -gt 0)
if ($config.kv) {
    $arguments += '--kv', $config.kv
}
if ($config.mtp) {
    $arguments += '--mtp', $config.mtp
}
if ($config.vision) {
    $arguments += '--vision', $config.vision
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
    if ($gpuConfigured) {
        Write-EngineStatusReport -Status (Get-EnginePackageStatus -GpuIndices $gpuIndices)
    } else {
        Write-Host 'Dry run: no gpu is configured; the engine check would not apply.'
    }
    Write-Host 'Dry run: nothing launched.'
    return
}

# Determine the server URL for status checks and monitor attachment.
$port = if ($config.port) { $config.port } else { 8080 }
$serverUrl = if ($config.listen) {
    "http://$($config.listen):$port"
} else {
    "http://localhost:$port"
}

# Check if the model is already running before launching.
$modelIsRunning = Test-ModelIsRunning -ServerUrl $serverUrl

if ($modelIsRunning) {
    # Model is already running.
    if ($Console) {
        Write-Host "Model is already running. Attaching to console..."
        & strata monitor --url $serverUrl
        return
    } else {
        Write-Host "Model is already running at $serverUrl"
        return
    }
}

# Model is not running. If -Console is passed, ask the user if they want to launch.
if ($Console) {
    $response = Read-Host "Model is not running. Launch it now? (y/n)"
    if ($response -notmatch '^[yY]') {
        Write-Host 'Launch cancelled.'
        return
    }
}

# Launch, capturing the output so that a step-1 GPU-check failure (the installed
# engine not covering the configured card) can be recognised and repaired, then
# retried once. A steady-state launch succeeds and never touches the engine
# packages; the swap is the repair for a first setup that the installed engine
# cannot serve, not something done before every launch.
$strataOutput = @()
& strata @arguments 2>&1 | Tee-Object -Variable strataOutput
$exitCode = $LASTEXITCODE
if ($exitCode -eq 0) {
    # If -Console is passed, attach to the monitor after successful launch.
    if ($Console) {
        Write-Host "Attaching to the model's console..."
        & strata monitor --url $serverUrl
    }
    
    # Pre-warm the model if configured. This compensates for Strata's lack of
    # built-in model pre-warming by polling for readiness and sending a minimal
    # request to initialize the model.
    if ($config.preWarm) {
        Invoke-ModelPreWarm -ServerUrl $serverUrl -ApiKeyEnv 'STRATA_API_KEY'
    }
    
    return
}

$failureText = @($strataOutput | Out-String)
if ($NoEngineSwap -or -not $gpuConfigured -or -not (Test-EngineFailureText $failureText)) {
    throw "Strata exited with code $exitCode."
}

# The launch failed on the GPU check; make the installed engine packages cover
# the configured card(s), then retry the launch once.
$status = Get-EnginePackageStatus -GpuIndices $gpuIndices
if ($status.Skip) {
    Write-Warning "Engine repair skipped: $($status.SkipReason)"
    throw "Strata exited with code $exitCode."
}
if ($status.Action -eq 'none') {
    throw "Strata exited with code $exitCode."    # coverage is fine: not an engine problem
}
if ($status.Action -eq 'nothing-covers' -or $status.Action -eq 'no-packages') {
    $installedListing = ($status.Installed | ForEach-Object {
        '  {0} ({1})' -f $_.Name, ((Get-EnginePackageArchs $_.FullName) -join ', ')
    }) -join "`n"
    $parkedListing = if ($status.Parked.Count -gt 0) {
        ($status.Parked | ForEach-Object {
            '  {0} ({1})' -f $_.Name, ((Get-EnginePackageArchs $_.FullName) -join ', ')
        }) -join "`n"
    } else {
        '  (none)'
    }
    throw "Strata exited with code $exitCode. No engine package covers $($status.WantedDesc).`nInstalled packages:`n$installedListing`nParked packages:`n$parkedListing`nInstall a package for these architectures (for AMD: strata update --backend hip-rdna2 or hip-rdna3), park one that covers them in '$($status.ParkDir)', or pass -NoEngineSwap to skip this check."
}
Repair-EnginePackages -Status $status
Write-Host '[engine] retrying the launch after the engine swap.'
$strataOutput = @()
& strata @arguments 2>&1 | Tee-Object -Variable strataOutput
$exitCode = $LASTEXITCODE
if ($exitCode -ne 0) {
    throw "Strata exited with code $exitCode (after an engine-package swap)."
}
