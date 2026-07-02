#Requires -Version 5.1
<#
.SYNOPSIS
    SystemGuard Event Correlation Engine (Phase 2.6)
.DESCRIPTION
    Sliding-window event correlation to detect:
      1. Same Source >= 3 Errors within 60s -> Critical Alert escalation
      2. Same Source Warning + Error within 60s -> merged correlation group
      3. Multiple different Sources with Errors within 30s -> likely root cause hint
    Events are added via Add-EventToCorrelator by ProcessEventRecord.
    Correlation is evaluated on each add.
.NOTES
    PowerShell 5.1 compatible. Pure ASCII. Set-StrictMode safe.
#>

# ============================================================================
# State
# ============================================================================
# Buffer of recent events: each item = @{ Ts; Source; Level; EventId; RecordId }
$script:EventCorrelationBuffer = [System.Collections.Generic.List[hashtable]]::new()
$script:EventCorrelationWindowSec = 60
$script:EventCorrelationLastAlert = [datetime]::MinValue
$script:EventCorrelationCooldownSec = 30

# ============================================================================
# Section 1: Buffer Management
# ============================================================================

function Add-EventToCorrelator {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Source,
        [Parameter(Mandatory)][int]$Level,        # 1=Critical, 2=Error, 3=Warning
        [Parameter(Mandatory)][int]$EventId,
        [string]$RecordId = '',
        [datetime]$Timestamp = (Get-Date)
    )

    $entry = @{
        Ts       = $Timestamp
        Source   = $Source
        Level    = $Level
        EventId  = $EventId
        RecordId = $RecordId
    }
    $script:EventCorrelationBuffer.Add($entry)

    # Prune entries older than window
    $cutoff = (Get-Date).AddSeconds(-$script:EventCorrelationWindowSec)
    for ($i = $script:EventCorrelationBuffer.Count - 1; $i -ge 0; $i--) {
        if ($script:EventCorrelationBuffer[$i].Ts -lt $cutoff) {
            $script:EventCorrelationBuffer.RemoveAt($i)
        }
    }

    # Evaluate correlation rules on the new event.
    # Wrap in @() because PowerShell unwraps empty arrays returned from
    # functions to $null, which would break .Count access in callers.
    return @(Test-CorrelationRules)
}

# ============================================================================
# Section 2: Correlation Rules
# ============================================================================

function Test-CorrelationRules {
    [CmdletBinding()]
    param()

    if ($script:EventCorrelationBuffer.Count -eq 0) { return @() }

    $now = Get-Date
    $windowCutoff = $now.AddSeconds(-$script:EventCorrelationWindowSec)
    $shortWindowCutoff = $now.AddSeconds(-30)

    $recentEvents = @($script:EventCorrelationBuffer | Where-Object { $_.Ts -ge $windowCutoff })
    if ($recentEvents.Count -eq 0) { return @() }

    # Group by Source
    $bySource = @{}
    foreach ($e in $recentEvents) {
        if (-not $bySource.ContainsKey($e.Source)) {
            $bySource[$e.Source] = @()
        }
        $bySource[$e.Source] += $e
    }

    $alerts = @()

    # --- Rule 1: Same Source >= 3 Errors (Level 1 or 2) within 60s ---
    foreach ($source in $bySource.Keys) {
        $events = $bySource[$source]
        $errors = @($events | Where-Object { $_.Level -le 2 })
        if ($errors.Count -ge 3) {
            $alerts += [pscustomobject]@{
                Type = 'ErrorBurst'
                Severity = 'CRITICAL'
                Source = $source
                Count = $errors.Count
                Detail = "${source}: $($errors.Count) Errors within 60s (burst)"
                Events = $errors
            }
        }
    }

    # --- Rule 2: Same Source Warning + Error within 60s (merged group) ---
    foreach ($source in $bySource.Keys) {
        $events = $bySource[$source]
        # Wrap in @() so that Where-Object returning $null (no matches) or a
        # single object is coerced to an array with a valid .Count property.
        $errorArr   = @($events | Where-Object { $_.Level -le 2 })
        $warningArr = @($events | Where-Object { $_.Level -eq 3 })
        $errorCount   = $errorArr.Count
        $warningCount = $warningArr.Count

        if ($errorCount -gt 0 -and $warningCount -gt 0 -and $errorCount -lt 3) {
            # Only flag if not already escalated by Rule 1
            $alerts += [pscustomobject]@{
                Type = 'WarningErrorCorrelation'
                Severity = 'WARN'
                Source = $source
                Count = $events.Count
                Detail = "${source}: $warningCount Warning(s) + $errorCount Error(s) within 60s (correlated)"
                Events = $events
            }
        }
    }

    # --- Rule 3: Multiple different Sources with Errors within 30s ---
    $shortWindowErrors = @($recentEvents | Where-Object { $_.Ts -ge $shortWindowCutoff -and $_.Level -le 2 })
    $distinctSources = @($shortWindowErrors | ForEach-Object { $_.Source } | Sort-Object -Unique)
    if ($distinctSources.Count -ge 3) {
        $alerts += [pscustomobject]@{
            Type = 'MultiSourceErrors'
            Severity = 'WARN'
            Source = 'MULTIPLE'
            Count = $shortWindowErrors.Count
            Detail = "$($distinctSources.Count) distinct sources with Errors within 30s: $($distinctSources -join ', ')"
            Events = $shortWindowErrors
        }
    }

    return $alerts
}

# ============================================================================
# Section 3: Main Entry Point (for periodic standalone check)
# ============================================================================

function Invoke-EventCorrelationCheck {
    [CmdletBinding()]
    param()
    <#
    Standalone check (no new event). Returns current alerts without adding.
    Useful for heartbeat-driven periodic evaluation.
    #>

    # Wrap in @() because PowerShell unwraps empty arrays returned from
    # functions to $null, which would break .Count access below.
    $alerts = @(Test-CorrelationRules)

    if ($alerts.Count -eq 0) { return $alerts }

    # Cooldown on alert logging
    $elapsed = ((Get-Date) - $script:EventCorrelationLastAlert).TotalSeconds
    if ($elapsed -ge $script:EventCorrelationCooldownSec) {
        $script:EventCorrelationLastAlert = Get-Date
        foreach ($a in $alerts) {
            $level = if ($a.Severity -eq 'CRITICAL') { 'ERROR' } else { 'WARN' }
            Write-AgentLog -Level $level -Message "EventCorrelation: [$($a.Type)] $($a.Detail)"
        }
    }

    return $alerts
}

Write-Host "EventCorrelator monitor loaded" -ForegroundColor DarkGray
