#Requires -Version 5.1
<#
.SYNOPSIS
    SystemGuard Process Health Monitor (Phase 2.1)
.DESCRIPTION
    Proactive monitor for process-level anomalies:
      1. Hung (unresponsive) top-level windows
      2. Process resource anomalies: CPU > 80% sustained 60s,
         or memory growth > 100 MB/min
      3. Zombie processes: all threads in Wait state > 10 min
      4. Critical process missing: explorer/winlogon/csrss etc.
    Invoked periodically by SystemGuard heartbeat. Returns a list of
    anomaly records; caller decides whether to escalate to AI / offline
    rules / user notification.
.NOTES
    PowerShell 5.1 compatible. Pure ASCII. Set-StrictMode safe.
    Expects to be dot-sourced by SystemGuard.ps1 which provides:
      - Write-AgentLog (function)
      - Check-HungWindows (function, from tools.ps1)
      - Set-StrictMode -Version Latest (already active)
#>

# ============================================================================
# State (module-level, persists across invocations)
# ============================================================================
# Sliding-window samples for CPU/memory delta detection.
# Key = PID, Value = @{ CPU=$seconds; Mem=$bytes; Name=$string }
$script:ProcHealthLastSample = @{}
$script:ProcHealthLastSampleTs = [datetime]::MinValue   # timestamp of last sample
$script:ProcHealthLastCheck  = [datetime]::MinValue
$script:ProcHealthCooldownSec = 60   # min interval between alert logs

# Critical Windows processes that must exist
$script:CriticalProcessNames = @(
    'System','smss','csrss','wininit','services','lsass','winlogon'
)

# ============================================================================
# Section 1: Hung Window Detection
# ============================================================================
# Reuses Check-HungWindows from tools.ps1 if available; otherwise returns
# empty (monitor degrades gracefully if tool not loaded).

function Get-HungWindowAnomalies {
    [CmdletBinding()]
    param()

    $anomalies = @()

    # Check-HungWindows (from tools.ps1) is an AI tool that returns a STRING
    # ("No hung windows detected." or JSON or "ERROR: ..."). We cannot call
    # it directly for structured data. Instead, ensure the C# type is loaded
    # (by calling Check-HungWindows once as a side-effect), then call the
    # underlying FindHungWindows() method which returns List[string] of
    # "pid|title" entries.
    if (-not ('SystemGuardTools.HungWindowChecker' -as [type])) {
        if (Get-Command Check-HungWindows -ErrorAction SilentlyContinue) {
            $null = Check-HungWindows   # triggers Add-Type as side effect
        } else {
            return $anomalies
        }
    }

    try {
        $hungList = [SystemGuardTools.HungWindowChecker]::FindHungWindows()
        if (-not $hungList -or $hungList.Count -eq 0) {
            return $anomalies
        }

        foreach ($entry in $hungList) {
            $parts = $entry -split '\|', 2
            $winPid = [int]$parts[0]
            $title  = if ($parts.Count -gt 1) { $parts[1] } else { '(no title)' }
            $procName = 'unknown'
            try { $procName = (Get-Process -Id $winPid -ErrorAction Stop).ProcessName } catch { }

            $anomalies += [pscustomobject]@{
                Type      = 'HungWindow'
                Process   = $procName
                Pid       = $winPid
                Window    = $title
                Severity  = 'WARN'
                Detail    = "Window not responding: $title (pid=$winPid)"
            }
        }
    } catch {
        Write-AgentLog -Level DEBUG -Message "ProcessHealth: hung-window check failed" -Detail $_.Exception.Message
    }

    return $anomalies
}

# ============================================================================
# Section 2: Process Resource Anomalies (CPU sustained + memory growth)
# ============================================================================

function Get-ResourceAnomalies {
    [CmdletBinding()]
    param()

    $anomalies = @()
    $now = Get-Date

    try {
        $procs = Get-Process -ErrorAction SilentlyContinue | Where-Object {
            $_.Id -ne $PID -and $_.Id -gt 0
        }
    } catch {
        return $anomalies
    }

    $currentSample = @{}
    foreach ($p in $procs) {
        try {
            # .CPU is total seconds since process start (cumulative).
            # We compute delta against last sample to get per-interval CPU.
            $currentSample[$p.Id] = @{
                CPU  = $p.CPU
                Mem  = $p.WorkingSet64
                Name = $p.ProcessName
            }
        } catch { }
    }

    # Compare against last sample (if exists)
    if ($script:ProcHealthLastSample.Count -gt 0 -and $script:ProcHealthLastSampleTs -ne [datetime]::MinValue) {
        $intervalSec = ($now - $script:ProcHealthLastSampleTs).TotalSeconds
        if ($intervalSec -gt 0 -and $intervalSec -lt 300) {
            # Sanity check: interval should be 15-60s. Skip if > 5min (stale).

            foreach ($procId in $currentSample.Keys) {
                if (-not $script:ProcHealthLastSample.ContainsKey($procId)) { continue }
                $prev = $script:ProcHealthLastSample[$procId]
                $curr = $currentSample[$procId]

                # Skip if either CPU value is null (process may have just started
                # or CPU property unavailable). $null arithmetic works in PS but
                # produces nonsensical deltas.
                if ($null -eq $prev.CPU -or $null -eq $curr.CPU) { continue }

                # CPU anomaly: > 80% sustained (delta > 0.8 * interval)
                $cpuDelta = $curr.CPU - $prev.CPU
                $cpuThreshold = 0.8 * $intervalSec
                if ($cpuDelta -gt $cpuThreshold) {
                    $anomalies += [pscustomobject]@{
                        Type     = 'HighCPU'
                        Process  = $curr.Name
                        Pid      = $procId
                        Severity = 'WARN'
                        Detail   = "CPU $([math]::Round(($cpuDelta/$intervalSec)*100,0))% over ${intervalSec}s (pid=$procId)"
                    }
                }

                # Memory growth anomaly: > 100 MB/min
                if ($null -ne $prev.Mem -and $null -ne $curr.Mem) {
                    $memDeltaMB = ($curr.Mem - $prev.Mem) / 1MB
                    $memGrowthRate = $memDeltaMB / ($intervalSec / 60)  # MB/min
                    if ($memGrowthRate -gt 100) {
                        $anomalies += [pscustomobject]@{
                            Type     = 'MemLeak'
                            Process  = $curr.Name
                            Pid      = $procId
                            Severity = 'WARN'
                            Detail   = "Memory growth $([math]::Round($memGrowthRate,1)) MB/min (+$([math]::Round($memDeltaMB,1)) MB over ${intervalSec}s, pid=$procId)"
                        }
                    }
                }
            }
        }
    }

    # Save current sample + timestamp for next invocation
    $script:ProcHealthLastSample = $currentSample
    $script:ProcHealthLastSampleTs = $now

    return $anomalies
}

# ============================================================================
# Section 3: Zombie Process Detection
# ============================================================================
# A "zombie" here = process where ALL threads have been in Wait state for
# > 10 min. We approximate via threads with WaitReason != 'Execution' and
# StartTime older than 10 min. This is heuristic; full thread wait analysis
# requires ETW.

function Get-ZombieAnomalies {
    [CmdletBinding()]
    param()

    $anomalies = @()
    # Stricter thresholds to avoid false positives on service processes
    # (svchost/sqlservr/w3wp naturally have threads in Wait state awaiting
    # requests). A real zombie has: long uptime + all threads Wait + almost
    # zero total CPU time (process never did meaningful work).
    $ageCutoff = (Get-Date).AddMinutes(-60)    # must run > 60min
    $cpuThresholdSec = 10                       # < 10s total CPU since start

    try {
        $procs = Get-Process -ErrorAction SilentlyContinue | Where-Object {
            $_.Id -ne $PID -and $_.Id -gt 0 -and $_.Threads.Count -gt 0
        }
    } catch {
        return $anomalies
    }

    foreach ($p in $procs) {
        try {
            # Skip processes started recently (< 60 min) - can't be zombie yet
            if ($p.StartTime -gt $ageCutoff) { continue }

            # Skip processes with significant CPU activity - they're doing work
            if ($p.CPU -gt $cpuThresholdSec) { continue }

            $allWaiting = $true
            foreach ($t in $p.Threads) {
                if ($t.ThreadState -ne 'Wait') {
                    $allWaiting = $false
                    break
                }
            }

            # Only flag if ALL threads in Wait AND process has near-zero CPU
            if ($allWaiting) {
                $anomalies += [pscustomobject]@{
                    Type     = 'Zombie'
                    Process  = $p.ProcessName
                    Pid      = $p.Id
                    Severity = 'WARN'
                    Detail   = "All $($p.Threads.Count) threads in Wait, CPU=$([math]::Round($p.CPU,1))s over >60min uptime (pid=$($p.Id))"
                }
            }
        } catch {
            # Thread enumeration can fail for protected processes
            continue
        }
    }

    return $anomalies
}

# ============================================================================
# Section 4: Critical Process Missing
# ============================================================================

function Get-MissingCriticalAnomalies {
    [CmdletBinding()]
    param()

    $anomalies = @()

    try {
        $running = (Get-Process -ErrorAction SilentlyContinue).Name | Sort-Object -Unique
    } catch {
        return $anomalies
    }

    foreach ($name in $script:CriticalProcessNames) {
        if ($name -notin $running) {
            $anomalies += [pscustomobject]@{
                Type     = 'CriticalMissing'
                Process  = $name
                Pid      = $null
                Severity = 'CRITICAL'
                Detail   = "Critical process missing: $name"
            }
        }
    }

    return $anomalies
}

# ============================================================================
# Section 5: Main Entry Point
# ============================================================================

function Invoke-ProcessHealthCheck {
    [CmdletBinding()]
    param()

    # Cooldown: avoid alert spam. Return early (no alert log) if within cooldown.
    $elapsed = ((Get-Date) - $script:ProcHealthLastCheck).TotalSeconds
    $script:ProcHealthLastCheck = Get-Date
    $withinCooldown = $elapsed -lt $script:ProcHealthCooldownSec

    $allAnomalies = @()
    $allAnomalies += Get-HungWindowAnomalies
    $allAnomalies += Get-ResourceAnomalies
    # NOTE: Get-ZombieAnomalies disabled - too many false positives. Background
    # services (svchost, sqlservr, etc.) naturally have all threads in Wait
    # state when idle. Accurate zombie detection requires ETW thread wait
    # analysis which is too expensive for a 15s heartbeat. GUI hangs are
    # already covered by Get-HungWindowAnomalies (IsHungAppWindow API).
    # $allAnomalies += Get-ZombieAnomalies
    $allAnomalies += Get-MissingCriticalAnomalies

    if ($allAnomalies.Count -eq 0) {
        return $allAnomalies
    }

    # Log anomalies (subject to cooldown to avoid spam)
    if (-not $withinCooldown) {
        foreach ($a in $allAnomalies) {
            $level = if ($a.Severity -eq 'CRITICAL') { 'ERROR' } else { 'WARN' }
            Write-AgentLog -Level $level -Message "ProcessHealth: [$($a.Type)] $($a.Detail)"
        }
    }

    return $allAnomalies
}

Write-Host "ProcessHealth monitor loaded" -ForegroundColor DarkGray
