#Requires -Version 5.1
<#
.SYNOPSIS
    SystemGuard Watchdog - monitors the primary agent process and restarts
    it if it crashes or hangs (no heartbeat for 60s).

.DESCRIPTION
    Runs as a separate lightweight PowerShell process scheduled to start
    at boot and every 5 minutes (to protect against the watchdog itself
    dying). Uses a two-layer detection:
      Layer 1: Process existence (catches crashes)
      Layer 2: Heartbeat file mtime (catches hangs where the process
               is alive but the message loop is stuck)

.NOTES
    Single-instance lock via mutex prevents multiple watchdogs.
#>

[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Continue'

# --- Configuration (mirrors SystemGuard.ps1) ---
$AppRoot         = 'C:\ProgramData\SystemGuard'
$LogDir          = Join-Path $AppRoot 'Logs'
$StateDir        = Join-Path $AppRoot 'state'
$HeartbeatFile   = Join-Path $StateDir 'heartbeat.json'
$PrimaryScript   = 'C:\Tools\SystemGuard\SystemGuard.ps1'
$StartBat        = 'C:\Tools\SystemGuard\Start-Hidden.bat'
$WatchdogLog     = Join-Path $LogDir 'watchdog.log'
$HangThreshold   = 60    # seconds without heartbeat = hung
$PollInterval    = 10    # seconds between checks
$BootGracePeriod = 30    # seconds to wait for primary to start at boot

# --- Ensure directories exist ---
foreach ($d in @($AppRoot, $LogDir, $StateDir)) {
    if (-not (Test-Path -LiteralPath $d)) {
        New-Item -Path $d -ItemType Directory -Force | Out-Null
    }
}

# --- Single-instance mutex ---
$mutex = New-Object System.Threading.Mutex($false, 'Global\SystemGuard-Watchdog-Mutex')
if (-not $mutex.WaitOne(0, $false)) {
    # Another watchdog is already running; exit quietly.
    exit 0
}

function Write-WatchLog {
    param([string]$Level = 'INFO', [Parameter(Mandatory)][string]$Message)
    $ts = Get-Date -Format 'yyyy-MM-dd HH:mm:ss.fff'
    $line = "[$ts] [$Level] $Message"
    try {
        Add-Content -LiteralPath $WatchdogLog -Value $line -Encoding UTF8
    } catch { }
    if ($Level -in @('ERROR','WARN')) {
        Write-Host $line
    }
}

function Get-PrimaryPid {
    <# Returns the PID of the running SystemGuard process, or $null #>
    $procs = Get-Process -Name powershell -ErrorAction SilentlyContinue |
        Where-Object {
            try {
                $cmd = (Get-CimInstance Win32_Process -Filter "ProcessId=$($_.Id)" -ErrorAction SilentlyContinue).CommandLine
                $cmd -and ($cmd -like "*SystemGuard.ps1*")
            } catch { $false }
        }
    if ($procs) { return $procs[0].Id } else { return $null }
}

function Start-Primary {
    Write-WatchLog 'INFO' "Starting primary agent..."
    try {
        if (Test-Path -LiteralPath $StartBat) {
            Start-Process -FilePath 'cmd.exe' -ArgumentList "/c `"$StartBat`"" -WindowStyle Hidden | Out-Null
        } else {
            Start-Process -FilePath 'powershell.exe' `
                -ArgumentList '-NoProfile','-ExecutionPolicy','Bypass','-WindowStyle','Minimized','-File',$PrimaryScript `
                -WindowStyle Hidden | Out-Null
        }
        Write-WatchLog 'INFO' "Primary start initiated"
    } catch {
        Write-WatchLog 'ERROR' "Failed to start primary: $($_.Exception.Message)"
    }
}

function Stop-PrimaryForce {
    param([int]$Pid)
    Write-WatchLog 'WARN' "Force-killing primary PID=$Pid"
    try {
        Stop-Process -Id $Pid -Force -ErrorAction Stop
        Start-Sleep -Seconds 2
    } catch {
        Write-WatchLog 'ERROR' "Force-kill failed: $($_.Exception.Message)"
    }
}

# ============================================================================
# Main loop
# ============================================================================
Write-WatchLog 'INFO' "=== Watchdog started (PID=$PID) ==="
Write-WatchLog 'INFO' "HeartbeatFile=$HeartbeatFile  HangThreshold=${HangThreshold}s  Poll=${PollInterval}s"

# Give primary a grace period at boot (it may not have written heartbeat yet)
$bootStartTime = Get-Date
$inBootGrace = $true

while ($true) {
    try {
        $primaryPid = Get-PrimaryPid

        if ($null -eq $primaryPid) {
            # Layer 1: Process not found = crashed or never started
            if ($inBootGrace) {
                $elapsed = ((Get-Date) - $bootStartTime).TotalSeconds
                if ($elapsed -lt $BootGracePeriod) {
                    # Still in boot grace period - primary may be starting
                    Start-Sleep -Seconds $PollInterval
                    continue
                }
                $inBootGrace = $false
            }
            Write-WatchLog 'WARN' "Primary not running, starting..."
            Start-Primary
            Start-Sleep -Seconds 15  # give it time to write heartbeat
            continue
        }

        # Process exists - check heartbeat for hang detection
        if (Test-Path -LiteralPath $HeartbeatFile) {
            $hbAge = ((Get-Date) - (Get-Item -LiteralPath $HeartbeatFile).LastWriteTime).TotalSeconds
            if ($hbAge -gt $HangThreshold) {
                # Layer 2: Process alive but no heartbeat = HUNG
                Write-WatchLog 'ERROR' "Primary HUNG (no heartbeat for $([int]$hbAge)s), force-killing and restarting"
                Stop-PrimaryForce -Pid $primaryPid
                Start-Primary
                Start-Sleep -Seconds 15
                continue
            }
        } else {
            # Heartbeat file doesn't exist - primary may be old version or just starting
            if (-not $inBootGrace) {
                Write-WatchLog 'WARN' "Heartbeat file missing: $HeartbeatFile"
            }
        }

        # Exit boot grace period once we see a fresh heartbeat
        if ($inBootGrace -and (Test-Path -LiteralPath $HeartbeatFile)) {
            $hbAge = ((Get-Date) - (Get-Item -LiteralPath $HeartbeatFile).LastWriteTime).TotalSeconds
            if ($hbAge -lt $HangThreshold) {
                $inBootGrace = $false
                Write-WatchLog 'INFO' "Boot grace period ended (heartbeat fresh, primary PID=$primaryPid)"
            }
        }
    } catch {
        Write-WatchLog 'ERROR' "Watchdog loop error: $($_.Exception.Message)"
    }

    Start-Sleep -Seconds $PollInterval
}
