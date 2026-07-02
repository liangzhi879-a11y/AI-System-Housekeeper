#Requires -Version 5.1
<#
.SYNOPSIS
    SystemGuard Network Connectivity Monitor (Phase 2.7)
.DESCRIPTION
    Proactive monitor for network health:
      1. DNS resolution timeout (>3s to resolve well-known host)
      2. Default gateway ping latency > 1000ms
      3. TCP half-open connections count anomaly (>50)
      4. Network adapter status changes (Up<->Down transitions)
    Complements FailSafe.ps1 Test-NetworkLayer (which is reactive,
    triggered on AI call failure). This monitor runs proactively.
.NOTES
    PowerShell 5.1 compatible. Pure ASCII. Set-StrictMode safe.
#>

# ============================================================================
# State
# ============================================================================
$script:NetMonLastCheck = [datetime]::MinValue
$script:NetMonCooldownSec = 120      # 2 min between alert logs
$script:NetMonLastAdapterStatus = @{}   # adapter name -> status

# Well-known host for DNS resolution test (Google DNS)
$script:NetMonDnsTestHost = 'dns.google'

# ============================================================================
# Section 1: DNS Resolution Test
# ============================================================================

function Test-DnsResolutionLatency {
    [CmdletBinding()]
    param()

    $anomalies = @()
    $timeoutMs = 3000

    try {
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $null = Resolve-DnsName -Name $script:NetMonDnsTestHost -ErrorAction Stop -DnsOnly -QuickTimeout
        $sw.Stop()

        if ($sw.ElapsedMilliseconds -gt $timeoutMs) {
            $anomalies += [pscustomobject]@{
                Type = 'DNSSlow'
                Severity = 'WARN'
                Detail = "DNS resolution for $($script:NetMonDnsTestHost) took $($sw.ElapsedMilliseconds)ms (>$timeoutMs ms)"
            }
        }
    } catch {
        $anomalies += [pscustomobject]@{
            Type = 'DNSFail'
            Severity = 'WARN'
            Detail = "DNS resolution for $($script:NetMonDnsTestHost) failed: $($_.Exception.Message)"
        }
    }

    return $anomalies
}

# ============================================================================
# Section 2: Default Gateway Latency
# ============================================================================

function Test-GatewayLatency {
    [CmdletBinding()]
    param()

    $anomalies = @()
    $thresholdMs = 1000

    try {
        # Get default gateway from route table
        $routes = Get-NetRoute -DestinationPrefix '0.0.0.0/0' -ErrorAction Stop
        $gateway = ($routes | Select-Object -First 1).NextHop
        if (-not $gateway) { return $anomalies }

        $ping = Test-Connection -ComputerName $gateway -Count 1 -ErrorAction SilentlyContinue
        if (-not $ping) {
            $anomalies += [pscustomobject]@{
                Type = 'GatewayUnreachable'
                Severity = 'WARN'
                Detail = "Default gateway $gateway unreachable (ping failed)"
            }
        } elseif ($ping.ResponseTime -gt $thresholdMs) {
            $anomalies += [pscustomobject]@{
                Type = 'GatewaySlow'
                Severity = 'WARN'
                Detail = "Default gateway $gateway latency $($ping.ResponseTime)ms (>$thresholdMs ms)"
            }
        }
    } catch {
        # Get-NetRoute may not be available; skip silently
    }

    return $anomalies
}

# ============================================================================
# Section 3: TCP Half-Open Connections
# ============================================================================

function Test-TcpHalfOpenCount {
    [CmdletBinding()]
    param()

    $anomalies = @()
    $threshold = 50

    try {
        # Count TCP connections in SYN_SENT or SYN_RCVD state
        # Using netstat for PS 5.1 compatibility
        $netstat = netstat -ano | Select-String 'SYN_SENT|SYN_RCVD'
        $count = ($netstat | Measure-Object).Count

        if ($count -gt $threshold) {
            $anomalies += [pscustomobject]@{
                Type = 'TcpHalfOpen'
                Severity = 'WARN'
                Detail = "TCP half-open connections: $count (>$threshold)"
            }
        }
    } catch {
        # netstat may fail silently; skip
    }

    return $anomalies
}

# ============================================================================
# Section 4: Network Adapter Status Changes
# ============================================================================

function Test-AdapterStatusChange {
    [CmdletBinding()]
    param()

    $anomalies = @()

    try {
        $adapters = Get-NetAdapter -ErrorAction Stop
    } catch {
        return $anomalies
    }

    $currentStatus = @{}
    foreach ($a in $adapters) {
        $currentStatus[$a.Name] = $a.Status

        # Compare against last known status
        if ($script:NetMonLastAdapterStatus.ContainsKey($a.Name)) {
            $prevStatus = $script:NetMonLastAdapterStatus[$a.Name]
            if ($prevStatus -ne $a.Status) {
                $anomalies += [pscustomobject]@{
                    Type = 'AdapterStatusChange'
                    Severity = 'WARN'
                    Detail = "Adapter $($a.Name) status changed: $prevStatus -> $($a.Status)"
                }
            }
        }
    }

    # Update stored status for next check
    $script:NetMonLastAdapterStatus = $currentStatus

    return $anomalies
}

# ============================================================================
# Section 5: Main Entry Point
# ============================================================================

function Invoke-NetworkMonitorCheck {
    [CmdletBinding()]
    param()

    $elapsed = ((Get-Date) - $script:NetMonLastCheck).TotalSeconds
    $script:NetMonLastCheck = Get-Date
    $withinCooldown = $elapsed -lt $script:NetMonCooldownSec

    $allAnomalies = @()
    $allAnomalies += Test-DnsResolutionLatency
    $allAnomalies += Test-GatewayLatency
    $allAnomalies += Test-TcpHalfOpenCount
    $allAnomalies += Test-AdapterStatusChange

    if ($allAnomalies.Count -eq 0) { return $allAnomalies }

    # Cooldown on alert logging
    if (-not $withinCooldown) {
        foreach ($a in $allAnomalies) {
            $level = if ($a.Severity -eq 'CRITICAL') { 'ERROR' } else { 'WARN' }
            Write-AgentLog -Level $level -Message "NetworkMonitor: [$($a.Type)] $($a.Detail)"
        }
    }

    return $allAnomalies
}

Write-Host "NetworkMonitor loaded" -ForegroundColor DarkGray
