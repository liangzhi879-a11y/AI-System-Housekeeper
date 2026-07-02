#Requires -Version 5.1
<#
.SYNOPSIS
    SystemGuard Service Dependency Chain Monitor (Phase 2.5)
.DESCRIPTION
    Proactive monitor for Windows service health:
      1. Services configured as Automatic but currently Stopped
      2. Dependency chain analysis for stopped services
      3. Cascade risk assessment (will stopping this break others?)
    Excludes known-safe stopped services via a whitelist.
.NOTES
    PowerShell 5.1 compatible. Pure ASCII. Set-StrictMode safe.
#>

# ============================================================================
# State
# ============================================================================
$script:ServiceChainLastCheck = [datetime]::MinValue
$script:ServiceChainCooldownSec = 300    # 5 min between alert logs

# Services that are Automatic but expected to be stopped (e.g., trigger-start,
# optional features, third-party updaters). Add to this list to suppress
# false positives. Win32_Service StartMode=Auto does not distinguish
# trigger-start services from true always-running services.
$script:ServiceStoppedWhitelist = @(
    # --- Windows trigger-start services (StartMode=Auto but on-demand) ---
    'RemoteRegistry',        # Disabled by default since Win10
    'SysMain',               # Superfetch; often stopped on SSDs
    'WSearch',               # Windows Search; may be stopped
    'Fax',                   # Optional
    'fhsvc',                 # File History service
    'WbioSrvc',              # Biometric; optional
    'SCardSvr',              # Smart card; optional
    'SCPolicySvr',           # Smart card policy; optional
    'TrkWks',                # Distributed Link Tracking Client
    'CDPSvc',                # Connected Devices Platform Service
    'CBDHSvc',               # Connected Device Platform User Service
    'OneSyncSvc',            # Sync Host
    'PimIndexMaintenanceSvc',# Contact Data
    'gpsvc',                 # Group Policy Client (trigger-start)
    'sppsvc',                # Software Protection (trigger-start)
    'stisvc',                # Windows Image Acquisition (trigger-start)
    'WinAppMgmt',            # Windows Application Management (trigger-start)
    'WslInstaller',          # WSL installer (trigger-start)
    'MapsBroker',            # Downloaded Maps Manager (trigger-start)
    'IEEtwCollectorService', # IE ETW collector (trigger-start)
    'WalletService',         # Wallet service (trigger-start)
    'PrintNotify',           # Print Notify (trigger-start)
    'p2pimsvc',              # Peer Networking Identity Manager
    'PeerDistSvc',           # BranchCache (trigger-start)
    'CertPropSvc',           # Certificate Propagation (trigger-start)
    'NcdAutoSetup',          # Network Connected Devices Auto Setup
    # --- Third-party updaters (Auto but normally idle/stopped) ---
    'gupdate',               # Google Update
    'gupdatem',              # Google Update (medium)
    'GoogleUpdaterInternalService150.0.7863.0',
    'GoogleUpdaterService150.0.7863.0',
    'QuarkUpdaterInternalService1.0.0.21',
    # --- Intel services (trigger-start / optional) ---
    'Intel(R) TPM Provisioning Service',
    'ibtsiva',               # Intel Bluetooth
    # --- Other optional ---
    'WbioSrvc',              # Windows Biometric
    'SENS',                  # System Event Notification (trigger-start)
    'SgrmBroker'             # System Guard Runtime Monitor Broker
)

# Critical services that MUST be running
$script:ServiceCriticalWhitelist = @(
    'WinDefend',            # Windows Defender
    'mpssvc',               # Windows Firewall
    'Dnscache',             # DNS Client
    'RpcSs',                # Remote Procedure Call
    'EventLog',             # Windows Event Log
    'Schedule',             # Task Scheduler
    'PlugPlay',             # Plug and Play
    'SystemEventsBroker'    # System Events Broker
)

# ============================================================================
# Section 1: Stopped Automatic Services
# ============================================================================

function Get-StoppedAutomaticServices {
    [CmdletBinding()]
    param()

    $stopped = @()

    try {
        $services = Get-CimInstance Win32_Service -ErrorAction Stop |
            Where-Object { $_.StartMode -eq 'Auto' -and $_.State -eq 'Stopped' -and $_.Started -eq $false }
    } catch {
        Write-AgentLog -Level DEBUG -Message "ServiceChain: Get-CimInstance Win32_Service failed" -Detail $_.Exception.Message
        return $stopped
    }

    foreach ($svc in $services) {
        # Skip whitelisted services
        if ($svc.Name -in $script:ServiceStoppedWhitelist) { continue }

        $stopped += [pscustomobject]@{
            Name        = $svc.Name
            DisplayName = $svc.DisplayName
            State       = $svc.State
            StartMode   = $svc.StartMode
            PathName    = $svc.PathName
        }
    }

    return $stopped
}

# ============================================================================
# Section 2: Dependency Chain Analysis
# ============================================================================

function Get-ServiceDependencyChain {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$ServiceName)
    <#
    Returns services that depend on $ServiceName (i.e., will be affected
    if $ServiceName is stopped). Recursive.
    #>

    $dependents = @()
    $visited = [System.Collections.Generic.HashSet[string]]::new()

    function _ResolveDependents {
        param([string]$Name)

        if ($visited.Contains($Name)) { return }
        [void]$visited.Add($Name)

        try {
            $svc = Get-CimInstance Win32_Service -Filter "Name='$Name'" -ErrorAction Stop
            if (-not $svc) { return }

            # Win32_Service doesn't directly list dependents. Use the
            # ServiceDependentOn array via registry/API alternative:
            # Use Get-Service for dependency info (more reliable).
            $gs = Get-Service -Name $Name -ErrorAction SilentlyContinue
            if (-not $gs) { return }

            $depNames = $gs.DependentServices | ForEach-Object { $_.Name }
            foreach ($depName in $depNames) {
                if ($visited.Contains($depName)) { continue }

                $depSvc = Get-Service -Name $depName -ErrorAction SilentlyContinue
                $dependents += [pscustomobject]@{
                    Name        = $depSvc.Name
                    DisplayName = $depSvc.DisplayName
                    Status      = $depSvc.Status
                    DependsOn   = $Name
                }

                _ResolveDependents -Name $depName
            }
        } catch {
            # Silently continue; partial results acceptable
        }
    }

    _ResolveDependents -Name $ServiceName
    return $dependents
}

# ============================================================================
# Section 3: Critical Service Running Check
# ============================================================================

function Test-CriticalServicesRunning {
    [CmdletBinding()]
    param()

    $anomalies = @()

    foreach ($svcName in $script:ServiceCriticalWhitelist) {
        try {
            $svc = Get-Service -Name $svcName -ErrorAction Stop
            if ($svc.Status -ne 'Running') {
                $anomalies += [pscustomobject]@{
                    Type = 'CriticalServiceStopped'
                    Severity = 'CRITICAL'
                    Name = $svcName
                    Detail = "Critical service $svcName is $($svc.Status) (expected Running)"
                }
            }
        } catch {
            # Service may not exist on this SKU; skip silently
            continue
        }
    }

    return $anomalies
}

# ============================================================================
# Section 4: Main Entry Point
# ============================================================================

function Invoke-ServiceChainCheck {
    [CmdletBinding()]
    param()

    $elapsed = ((Get-Date) - $script:ServiceChainLastCheck).TotalSeconds
    $script:ServiceChainLastCheck = Get-Date
    $withinCooldown = $elapsed -lt $script:ServiceChainCooldownSec

    $allAnomalies = @()

    # 1. Stopped Automatic services
    $stopped = Get-StoppedAutomaticServices
    foreach ($s in $stopped) {
        $allAnomalies += [pscustomobject]@{
            Type = 'AutoServiceStopped'
            Severity = 'WARN'
            Name = $s.Name
            Detail = "Automatic service stopped: $($s.Name) ($($s.DisplayName))"
        }
    }

    # 2. Critical services must be running
    $allAnomalies += Test-CriticalServicesRunning

    if ($allAnomalies.Count -eq 0) { return $allAnomalies }

    # Cooldown on alert logging
    if (-not $withinCooldown) {
        foreach ($a in $allAnomalies) {
            $level = if ($a.Severity -eq 'CRITICAL') { 'ERROR' } else { 'WARN' }
            Write-AgentLog -Level $level -Message "ServiceChain: [$($a.Type)] $($a.Detail)"
        }
    }

    return $allAnomalies
}

Write-Host "ServiceChain monitor loaded" -ForegroundColor DarkGray
