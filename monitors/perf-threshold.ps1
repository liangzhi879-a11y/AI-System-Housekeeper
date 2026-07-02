#Requires -Version 5.1
<#
.SYNOPSIS
    SystemGuard Performance & Disk Monitor (Phase 2.3 + 2.4)
.DESCRIPTION
    Proactive monitor for system performance and disk health:
      1. CPU total > 90% sustained 120s
      2. Available memory < 10% of total sustained 60s
      3. Disk avg response time > 100ms sustained 60s
      4. System handle count > 100000 (instant)
      5. Page file usage > 80% sustained 60s
      6. Fixed disk free space < 10% or < 5GB
      7. Disk queue length > 2 sustained 30s
      8. SMART health status (Get-PhysicalDisk)
    Uses sliding window of 8 samples (~2min at 15s interval).
.NOTES
    PowerShell 5.1 compatible. Pure ASCII. Set-StrictMode safe.
    Expects to be dot-sourced by SystemGuard.ps1.
#>

# ============================================================================
# State
# ============================================================================
$script:PerfSamples = [System.Collections.Generic.Queue[hashtable]]::new()
$script:PerfMaxSamples = 8          # 8 * 15s = 2min sliding window
$script:PerfLastAlert  = [datetime]::MinValue
$script:PerfCooldownSec = 60

# ============================================================================
# Section 1: Sample Collection
# ============================================================================

function Get-PerfSample {
    [CmdletBinding()]
    param()
    <# Returns a hashtable of current perf metrics. Returns $null on failure. #>

    $sample = @{
        Timestamp = Get-Date
        CpuPct    = $null
        MemAvailMB= $null
        MemTotalMB= $null
        Handles   = $null
        PageFilePct = $null
        Disks     = @()
        DiskQueue = $null
        DiskRespMs = $null
    }

    # --- CPU % (counter; single sample) ---
    try {
        $cpu = (Get-Counter '\Processor(_Total)\% Processor Time' -ErrorAction Stop).CounterSamples.CookedValue
        $sample.CpuPct = [math]::Round($cpu, 1)
    } catch { }

    # --- Memory ---
    try {
        $os = Get-CimInstance Win32_OperatingSystem -ErrorAction Stop
        $sample.MemAvailMB = [math]::Round($os.FreePhysicalMemory / 1024, 0)
        $sample.MemTotalMB = [math]::Round($os.TotalVisibleMemorySize / 1024, 0)
    } catch { }

    # --- Handle count (instant metric) ---
    try {
        $handles = (Get-Process -ErrorAction SilentlyContinue | Measure-Object -Property HandleCount -Sum).Sum
        $sample.Handles = $handles
    } catch { }

    # --- Page file usage ---
    try {
        $pf = Get-CimInstance Win32_PageFileUsage -ErrorAction Stop
        if ($pf) {
            $used = ($pf | Measure-Object -Property CurrentUsage -Sum).Sum
            $alloc = ($pf | Measure-Object -Property AllocatedBaseSize -Sum).Sum
            if ($alloc -gt 0) {
                $sample.PageFilePct = [math]::Round(($used / $alloc) * 100, 1)
            }
        }
    } catch { }

    # --- Disk: free space per drive ---
    try {
        $disks = Get-CimInstance Win32_LogicalDisk -Filter "DriveType=3" -ErrorAction Stop
        foreach ($d in $disks) {
            $freePct = if ($d.Size -gt 0) { [math]::Round(($d.FreeSpace / $d.Size) * 100, 1) } else { 0 }
            $freeGB  = [math]::Round($d.FreeSpace / 1GB, 1)
            $sample.Disks += @{
                Drive   = $d.DeviceID
                FreePct = $freePct
                FreeGB  = $freeGB
                SizeGB  = [math]::Round($d.Size / 1GB, 1)
            }
        }
    } catch { }

    # --- Disk queue length & response time (counter) ---
    try {
        $queue = (Get-Counter '\PhysicalDisk(_Total)\Current Disk Queue Length' -ErrorAction Stop).CounterSamples.CookedValue
        $sample.DiskQueue = [math]::Round($queue, 2)
    } catch { }

    try {
        # Avg disk sec/transfer (response time in seconds)
        $resp = (Get-Counter '\PhysicalDisk(_Total)\Avg. Disk sec/Transfer' -ErrorAction Stop).CounterSamples.CookedValue
        $sample.DiskRespMs = [math]::Round($resp * 1000, 2)
    } catch { }

    return $sample
}

# ============================================================================
# Section 2: Threshold Evaluation (against sliding window)
# ============================================================================

function Test-PerfThresholds {
    [CmdletBinding()]
    param()

    $anomalies = @()
    if ($script:PerfSamples.Count -lt 2) { return $anomalies }

    $samples = @($script:PerfSamples)
    $count = $samples.Count
    $latest = $samples[-1]

    # --- CPU > 90% sustained 120s (8 samples * 15s = 120s) ---
    if ($latest.CpuPct -ne $null) {
        # Wrap in @() so that Where-Object returning $null (no matches) is
        # coerced to an empty array with a valid .Count property.
        $cpuHighArr = @($samples | Where-Object { $_.CpuPct -ne $null -and $_.CpuPct -gt 90 })
        $cpuHighCount = $cpuHighArr.Count
        # 120s = 8 samples; but allow 1 sample tolerance (7 of 8)
        if ($count -ge 8 -and $cpuHighCount -ge 7) {
            $anomalies += [pscustomobject]@{
                Type = 'HighCPU'
                Severity = 'WARN'
                Detail = "CPU > 90% sustained 120s (avg $([math]::Round((($samples | ForEach-Object { $_.CpuPct } | Measure-Object -Average).Average),1))%)"
            }
        }
    }

    # --- Available memory < 10% sustained 60s (4 samples) ---
    if ($latest.MemAvailMB -ne $null -and $latest.MemTotalMB -gt 0) {
        $memPct = ($latest.MemAvailMB / $latest.MemTotalMB) * 100
        if ($memPct -lt 10) {
            $memLowCount = ($samples | Where-Object {
                $_.MemAvailMB -ne $null -and $_.MemTotalMB -gt 0 -and
                (($_.MemAvailMB / $_.MemTotalMB) * 100) -lt 10
            }).Count
            if ($count -ge 4 -and $memLowCount -ge 4) {
                $anomalies += [pscustomobject]@{
                    Type = 'LowMemory'
                    Severity = 'WARN'
                    Detail = "Available memory $([math]::Round($memPct,1))% (< 10% for 60s, avail=$($latest.MemAvailMB)MB / total=$($latest.MemTotalMB)MB)"
                }
            }
        }
    }

    # --- Disk response time > 100ms sustained 60s (4 samples) ---
    if ($latest.DiskRespMs -ne $null -and $latest.DiskRespMs -gt 100) {
        $respHighCount = ($samples | Where-Object { $_.DiskRespMs -ne $null -and $_.DiskRespMs -gt 100 }).Count
        if ($count -ge 4 -and $respHighCount -ge 4) {
            $anomalies += [pscustomobject]@{
                Type = 'SlowDisk'
                Severity = 'WARN'
                Detail = "Disk response $([math]::Round($latest.DiskRespMs,1))ms (>100ms for 60s)"
            }
        }
    }

    # --- Disk queue > 2 sustained 30s (2 samples) ---
    if ($latest.DiskQueue -ne $null -and $latest.DiskQueue -gt 2) {
        $queueHighCount = ($samples | Where-Object { $_.DiskQueue -ne $null -and $_.DiskQueue -gt 2 }).Count
        if ($count -ge 2 -and $queueHighCount -ge 2) {
            $anomalies += [pscustomobject]@{
                Type = 'DiskQueueHigh'
                Severity = 'WARN'
                Detail = "Disk queue $([math]::Round($latest.DiskQueue,2)) (>2 for 30s)"
            }
        }
    }

    # --- Handle count > 100000 (instant) ---
    if ($latest.Handles -ne $null -and $latest.Handles -gt 100000) {
        $anomalies += [pscustomobject]@{
            Type = 'HandleLeak'
            Severity = 'WARN'
            Detail = "System handle count $($latest.Handles) (>100000)"
        }
    }

    # --- Page file > 80% sustained 60s (4 samples) ---
    if ($latest.PageFilePct -ne $null -and $latest.PageFilePct -gt 80) {
        # Wrap in @() so that Where-Object returning $null (no matches) is
        # coerced to an empty array with a valid .Count property.
        $pfHighArr = @($samples | Where-Object { $_.PageFilePct -ne $null -and $_.PageFilePct -gt 80 })
        $pfHighCount = $pfHighArr.Count
        if ($count -ge 4 -and $pfHighCount -ge 4) {
            $anomalies += [pscustomobject]@{
                Type = 'PageFileHigh'
                Severity = 'WARN'
                Detail = "Page file usage $([math]::Round($latest.PageFilePct,1))% (>80% for 60s)"
            }
        }
    }

    return $anomalies
}

# ============================================================================
# Section 3: Disk Space & SMART (instant check, no window needed)
# ============================================================================

function Test-DiskSpace {
    [CmdletBinding()]
    param()

    $anomalies = @()

    # --- Disk free space < 10% or < 5GB ---
    if ($script:PerfSamples.Count -gt 0) {
        $latest = $script:PerfSamples.ToArray()[-1]
        foreach ($d in $latest.Disks) {
            if ($d.FreePct -lt 10 -or $d.FreeGB -lt 5) {
                $anomalies += [pscustomobject]@{
                    Type = 'DiskFull'
                    Severity = 'WARN'
                    Detail = "Disk $($d.Drive) free $([math]::Round($d.FreePct,1))% ($($d.FreeGB)GB free of $($d.SizeGB)GB)"
                }
            }
        }
    }

    # --- SMART health ---
    try {
        $physicalDisks = Get-PhysicalDisk -ErrorAction Stop
        foreach ($pd in $physicalDisks) {
            if ($pd.HealthStatus -ne 'Healthy') {
                $anomalies += [pscustomobject]@{
                    Type = 'SMART'
                    Severity = 'CRITICAL'
                    Detail = "Physical disk $($pd.FriendlyId) health=$($pd.HealthStatus) (op=$($pd.OperationalStatus))"
                }
            }
        }
    } catch {
        # Get-PhysicalDisk may not be available on older systems
        Write-AgentLog -Level DEBUG -Message "PerfThreshold: Get-PhysicalDisk unavailable" -Detail $_.Exception.Message
    }

    return $anomalies
}

# ============================================================================
# Section 4: Main Entry Point
# ============================================================================

function Invoke-PerfThresholdCheck {
    [CmdletBinding()]
    param()

    # Collect sample
    $sample = Get-PerfSample
    if ($null -eq $sample) { return @() }

    # Add to sliding window
    $script:PerfSamples.Enqueue($sample)
    if ($script:PerfSamples.Count -gt $script:PerfMaxSamples) {
        [void]$script:PerfSamples.Dequeue()
    }

    $allAnomalies = @()
    $allAnomalies += Test-PerfThresholds
    $allAnomalies += Test-DiskSpace

    if ($allAnomalies.Count -eq 0) { return $allAnomalies }

    # Cooldown on alert logging
    $elapsed = ((Get-Date) - $script:PerfLastAlert).TotalSeconds
    if ($elapsed -ge $script:PerfCooldownSec) {
        $script:PerfLastAlert = Get-Date
        foreach ($a in $allAnomalies) {
            $level = if ($a.Severity -eq 'CRITICAL') { 'ERROR' } else { 'WARN' }
            Write-AgentLog -Level $level -Message "PerfThreshold: [$($a.Type)] $($a.Detail)"
        }
    }

    return $allAnomalies
}

Write-Host "PerfThreshold monitor loaded" -ForegroundColor DarkGray
