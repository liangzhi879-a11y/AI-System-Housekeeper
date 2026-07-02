# ============================================================================
# emergency-actions.ps1 — Phase 3.1: Emergency memory release
# ============================================================================
# Invoked when system is under severe memory pressure (L4: free RAM < 200MB).
# Uses EmptyWorkingSet to push pages from large non-system processes to
# pagefile. Does NOT reduce committed memory; only relieves physical RAM
# pressure. Cooldown 30 minutes to prevent thrashing.
#
# WARNING: EmptyWorkingSet is NOT free — it forces page faults when the
# trimmed process next touches its working set. Call sparingly.
# ============================================================================

Set-StrictMode -Version Latest

# P/Invoke: psapi.dll EmptyWorkingSet
if (-not ('Psapi+SafeNativeMethods' -as [type])) {
    Add-Type -Namespace Psapi -Name SafeNativeMethods -MemberDefinition @"
[System.Runtime.InteropServices.DllImport("psapi.dll")]
public static extern int EmptyWorkingSet(IntPtr hProcess);
"@ -ErrorAction SilentlyContinue
}

# Cooldown state: last invoke timestamp
$script:LastEmergencyMemoryRelease = [datetime]::MinValue
$script:LastSelfTrim = [datetime]::MinValue

# Excluded critical system processes — NEVER trim these
$script:SystemProcessExclusions = @(
    'Idle','System','Registry','smss','csrss','wininit','services',
    'lsass','svchost','winlogon','dwm','explorer','fontdrvhost',
    'sihost','taskhostw','RuntimeBroker','SystemGuard','powershell',
    'conhost','SearchIndexer','Search','MsMpEng','SecurityHealthService',
    'Spooler','WUDFHost','Memory_Compression','SystemSettings'
)

function Invoke-EmergencyMemoryRelease {
    <#
    .SYNOPSIS
        Release physical memory by trimming working sets of large non-system
        processes. Only fires when system free RAM < 200MB AND 30-minute
        cooldown has elapsed.
    .OUTPUTS
        [bool] True if action was taken; False if skipped (cooldown or no candidates)
    #>
    [CmdletBinding()]
    param()

    # Cooldown check (30 min)
    $cooldownMin = 30
    $elapsed = ((Get-Date) - $script:LastEmergencyMemoryRelease).TotalMinutes
    if ($elapsed -lt $cooldownMin) {
        Write-AgentLog -Level DEBUG -Message "EmergencyMemoryRelease skipped: cooldown ($([math]::Round($elapsed,1))min < $cooldownMin min)"
        return $false
    }

    # Verify system is actually under memory pressure (defensive)
    try {
        $os = Get-CimInstance Win32_OperatingSystem -ErrorAction Stop
        $freeMB = $os.FreePhysicalMemory / 1024
        if ($freeMB -ge 200) {
            # No longer under pressure — skip
            return $false
        }
    } catch {
        Write-AgentLog -Level WARN -Message "EmergencyMemoryRelease: cannot check system memory, aborting"
        return $false
    }

    Write-AgentLog -Level WARN -Message "EmergencyMemoryRelease triggered: free RAM=${freeMB}MB (<200MB threshold)"

    # Find candidate processes: large working set, not system-critical, not self
    $candidates = Get-Process -ErrorAction SilentlyContinue | Where-Object {
        $_.WorkingSet64 -gt 100MB -and
        $_.Id -ne $PID -and
        $_.ProcessName -and
        $_.ProcessName -notin $script:SystemProcessExclusions -and
        $_.Handle -ne $null
    }

    $freed = 0
    $processed = 0
    foreach ($p in $candidates) {
        try {
            $before = $p.WorkingSet64
            [Psapi.SafeNativeMethods]::EmptyWorkingSet($p.Handle) | Out-Null
            # Re-read working set to compute delta (refresh)
            $p.Refresh()
            $after = $p.WorkingSet64
            $delta = $before - $after
            if ($delta -gt 0) {
                $freed += $delta
                $processed++
            }
        } catch {
            # Process may have exited between enumeration and trim; ignore
        }
    }

    # Force GC on self to release our own managed garbage
    [System.GC]::Collect()
    [System.GC]::WaitForPendingFinalizers()

    $script:LastEmergencyMemoryRelease = Get-Date

    $freedMB = [math]::Round($freed / 1MB, 1)
    Write-AgentLog -Level WARN -Message "EmergencyMemoryRelease complete: trimmed $processed processes, freed ${freedMB}MB"

    # Notify user of action taken
    Send-UserNotification -Title '系统内存紧张' -Body "Agent 已对 $processed 个大进程执行工作集裁剪，释放 ${freedMB}MB 内存" -Level WARN

    return $true
}

function Trim-SelfWorkingSet {
    <#
    .SYNOPSIS
        Trim own process working set + force GC. Safe to call periodically
        (every heartbeat / 15s). Lightweight: only touches self.
    #>
    [CmdletBinding()]
    param()

    # Self-trim cooldown: 60s (don't trim more often than heartbeat)
    $elapsed = ((Get-Date) - $script:LastSelfTrim).TotalSeconds
    if ($elapsed -lt 60) { return }

    try {
        $self = Get-Process -Id $PID -ErrorAction Stop
        if ($self.Handle) {
            [Psapi.SafeNativeMethods]::EmptyWorkingSet($self.Handle) | Out-Null
        }
        [System.GC]::Collect()
        $script:LastSelfTrim = Get-Date
    } catch {
        # Non-fatal: best-effort trim
    }
}

Write-Host "EmergencyActions module loaded" -ForegroundColor DarkGray
