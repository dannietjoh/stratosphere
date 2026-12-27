param(
    [Parameter(Mandatory = $true, Position = 0)]
    [string] $ConfigPath,

    # Force noTui off (launch with the console/TUI) regardless of the config.
    [switch] $Console,

    # Print what the launch would do (e.g. an images-section sync) without
    # launching or touching any files.
    [switch] $DryRun,

    # Stop the running model instead of launching it.
    [switch] $Stop
)

# The config path is used as-is: relative paths resolve against the current
# working directory.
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

# Fields with extra logic stay in their own blocks (the API key never touches
# the command line, noTui obeys the -Console switch, gpu resolves names to
# card numbers); every other optional parameter lives in the passthrough
# tables further down.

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
# noTui: the -Console switch forces it off regardless of the config.
if ($config.noTui -and -not $Console) {
    $arguments += '--no-tui'
}
if ($null -ne $config.gpu -and -not [string]::IsNullOrWhiteSpace([string]$config.gpu)) {
    $gpuSelection = Resolve-GpuSelection ([string]$config.gpu)
    $arguments += '--gpu', $gpuSelection
}

# Every other optional `strata launch` parameter lives in the two tables below.
# Value fields are passed straight through when present and non-empty; boolean
# fields add their flag when true. The README's config-parameter table carries
# the full inventory.

# Value-valued fields: config field -> strata flag.
$valueFields = [ordered]@{
    # what to run
    preset        = 'preset'           # start from a saved preset
    modelPath     = 'model-path'       # use model files you already have
    customLabel   = 'custom-label'     # name for --model-path builds
    family        = 'family'           # the model family when several offer the size
    savePreset    = 'save-preset'      # save these choices under this name
    dataDir       = 'data-dir'         # where downloaded model files are stored

    # engine picks and speed
    enginePath    = 'engine-path'      # hy4-flash: locally built engine
    packPath      = 'pack-path'        # hy4-flash: prepared pack
    expertVram    = 'expert-vram'      # hy4-flash: resident GPU expert budget (GiB)
    dflyModel     = 'dfly-model'       # hy4-flash: external DFly2.1 draft GGUF
    draftTokens   = 'draft-tokens'     # hy4-flash: speculative tokens per verify window
    kv            = 'kv'               # conversation memory format (int8, q4_0, fp16, ...)
    visionMode    = 'vision-mode'      # where the picture encoder runs (cpu|gpu)
    vision        = 'vision'           # picture reading (on, off, cpu or gpu)
    mtp           = 'mtp'              # the draft layer that makes answers faster (on|off|auto)
    drafting      = 'drafting'         # which drafter guesses words ahead
    draft         = 'draft'            # Inkling-2-Mini: ask for the DFlash 2 drafter
    draftVocab    = 'draft-vocab'      # which tokens the drafter may guess
    splitEngine   = 'split-engine'     # NVIDIA: split every layer across cards
    thinking      = 'thinking'         # Ling-3.2-Air: think before answering
    effort        = 'effort'           # Qwen4-35B-A3B: how hard it thinks
    loop          = 'loop'             # Qwen4-35B-A3B: looped transformer loops
    ple           = 'ple'              # Qwen4-35B-A3B: PLE n-gram table
    tier          = 'tier'             # Ling-3.2-Air: where its experts live
    vramBudgetGib = 'vram-budget-gib'  # Ling-3.2-Air: VRAM cap (GiB)
    ramBudgetGib  = 'ram-budget-gib'   # Ling-3.2-Air: RAM cap (GiB)
    expertSkip    = 'expert-skip'      # Ling-3.2-Air: skip low-weight experts
    cpuCoexec     = 'cpu-coexec'       # Ling-3.2-Air: CPU threads on off-card experts
    backend       = 'backend'          # nvidia|amd|intel|auto on multi-make PCs
    gpuRoles      = 'gpu-roles'        # per-card roles, e.g. 1=main,0=helper
    tune          = 'tune'             # quick|thorough|skip
    poolCores     = 'pool-cores'       # pin CPU workers to logical processors
    parallel      = 'parallel'         # requests answered at the same time

    # serving
    access        = 'access'           # local|lan|address|cloudflare|tailscale
    listen        = 'listen'           # serve on this one address of this computer
    port          = 'port'             # port (default 8080)
    feed          = 'feed'             # signed update feed (engine downloads)
    output        = 'output'           # human|json
}
foreach ($field in $valueFields.Keys) {
    $value = $config.$field
    if ($null -ne $value -and "$value" -ne '') {
        $arguments += ('--' + $valueFields[$field]), ([string]$value)
    }
}

# Boolean fields: the flag is added when the field is true.
$boolFields = [ordered]@{
    yes             = 'yes'                # do not ask questions
    residentExperts = 'resident-experts'   # hy4-flash: split trunk experts across GPU and RAM
    moveData        = 'move-data'          # with data-dir: move the models you already have
    turboSsd        = 'turbo-ssd'          # Ling-3.2-Air tier C: faster cold expert reads
    tuneAllowSmall  = 'tune-allow-small'   # let the tuner try answer-changing settings
    turbo           = 'turbo'              # Inkling-2-Mini: skip least-relevant experts
    turboMax        = 'turbo-max'          # like turbo, skips more
    fastKernels     = 'fast-kernels'       # Inkling-2-Mini: whole fast kernel set
    deterministic   = 'deterministic'      # same prompt+settings -> same answer
    newKey          = 'new-key'            # make a new API key
    noApiKey        = 'no-api-key'         # share beyond this computer without a key
    retune          = 'retune'             # measure again even when already tuned
    restart         = 'restart'            # stop a running instance and start these choices
    open            = 'open'               # open the server page once serving
    plan            = 'plan'               # show what would happen and exit
}
foreach ($field in $boolFields.Keys) {
    if ($config.$field) {
        $arguments += ('--' + $boolFields[$field])
    }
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

# Check if the model is already running before launching. A config that sets
# `restart` or `plan` skips the check: --restart stops the running instance and
# starts these choices itself; --plan exits before serving anything.
if (-not $config.restart -and -not $config.plan) {
    if (Test-ModelIsRunning -ServerUrl $serverUrl) {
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
}

# Model is not running. If -Console is passed, ask the user if they want to launch.
if ($Console) {
    $response = $null
    try {
        $response = Read-Host "Model is not running. Launch it now? (y/n)"
    } catch {
        # Read-Host is unavailable in non-interactive hosts (CI, services,
        # scheduled tasks); there the explicit -Console already answers the
        # question, so launch without asking.
        $response = 'y'
    }
    if ($response -notmatch '^[yY]') {
        Write-Host 'Launch cancelled.'
        return
    }
}

# Launch the model.
& strata @arguments
$exitCode = $LASTEXITCODE
if ($exitCode -eq 0) {
    # --plan only showed what would happen; nothing is serving, so there is
    # nothing to attach to and nothing to pre-warm.
    if ($config.plan) {
        return
    }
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

throw "Strata exited with code $exitCode."
