#Requires -Version 5.1
<#
.SYNOPSIS
    Starts the standalone Qwen-Image image server (image_server.py) on its own port, completely apart
    from the Strata chat server.
.DESCRIPTION
    Runs image_server.py in the foreground with a YAML config (default: ..\config\image-server.yaml).
    Python is resolved in this order: the -Python argument, the config's "python" key, `python` on PATH,
    `py -3`.  With -Stop, stops the running server: its PID file first, then whatever listens on the
    config's port.
.EXAMPLE
    .\image-server.ps1
.EXAMPLE
    .\image-server.ps1 -Stop
.EXAMPLE
    .\image-server.ps1 -Config ..\config\image-server.yaml -Python C:\path\to\python.exe
#>
param(
    [string]$Config = (Join-Path $PSScriptRoot '..\config\image-server.yaml'),
    [switch]$Stop,
    [string]$Python
)

$ErrorActionPreference = 'Stop'

function Read-Config([string]$Path) {
    # The config is YAML, read through yamlite.py (best effort: -Stop must not
    # die over a config it cannot read -- it falls back to the default pid/port).
    if (-not (Test-Path $Path)) { return $null }
    $cmd = Get-Command python -ErrorAction SilentlyContinue
    if (-not $cmd) { $cmd = Get-Command py -ErrorAction SilentlyContinue }
    if (-not $cmd) { return $null }
    $pyArgs = @((Join-Path $PSScriptRoot '..\yamlite.py'), '--to-json', $Path)
    if ($cmd.Name -eq 'py') { $pyArgs = @('-3') + $pyArgs }
    try {
        $raw = & $cmd.Source @pyArgs
        if ($LASTEXITCODE -ne 0) { return $null }
        return ($raw | Out-String) | ConvertFrom-Json
    } catch { return $null }
}

function Get-PidFilePath($Cfg) {
    if ($Cfg -and $Cfg.pid_file) { return [string]$Cfg.pid_file }
    $port = if ($Cfg -and $Cfg.port) { $Cfg.port } else { 18082 }
    return (Join-Path $env:TEMP "strata-image-server\$port.pid")
}

function Resolve-Python {
    param([string]$Explicit, $Cfg)
    if ($Explicit) { return @{ Exe = $Explicit; Args = @() } }
    if ($Cfg -and $Cfg.python) { return @{ Exe = [string]$Cfg.python; Args = @() } }
    $cmd = Get-Command python -ErrorAction SilentlyContinue
    if ($cmd) { return @{ Exe = $cmd.Source; Args = @() } }
    $py = Get-Command py -ErrorAction SilentlyContinue
    if ($py) { return @{ Exe = $py.Source; Args = @('-3') } }
    throw 'no python found: pass -Python, set "python" in the config, or install Python 3'
}

if ($Stop) {
    $cfg = Read-Config $Config
    $stopped = $false
    $pf = Get-PidFilePath $cfg
    if (Test-Path $pf) {
        $srvPid = 0
        if ([int]::TryParse((Get-Content $pf -Raw).Trim(), [ref]$srvPid)) {
            $proc = Get-Process -Id $srvPid -ErrorAction SilentlyContinue
            if ($proc) {
                Stop-Process -Id $srvPid -Force
                $stopped = $true
                Write-Output "stopped the image server (PID $srvPid)"
            }
        }
        Remove-Item $pf -Force -ErrorAction SilentlyContinue
    }
    if (-not $stopped) {
        $port = if ($cfg -and $cfg.port) { [int]$cfg.port } else { 18082 }
        $conn = Get-NetTCPConnection -LocalPort $port -State Listen -ErrorAction SilentlyContinue |
            Select-Object -First 1
        if ($conn) {
            Stop-Process -Id $conn.OwningProcess -Force
            $stopped = $true
            Write-Output "stopped the process listening on port $port (PID $($conn.OwningProcess))"
        }
    }
    if (-not $stopped) { Write-Output 'no running image server found'; exit 1 }
    exit 0
}

if (-not (Test-Path $Config)) {
    throw "no config at $Config (copy config\image-server.example.yaml and fill it in)"
}
$cfg = Read-Config $Config
$py = Resolve-Python -Explicit $Python -Cfg $cfg
$server = Join-Path $PSScriptRoot 'image_server.py'
Write-Output "starting the image server with $Config ..."
& $py.Exe @($py.Args + @($server, '--config', $Config))
exit $LASTEXITCODE