#Requires -Version 5.1
<#
.SYNOPSIS
    SystemGuard Fail-Safe Layer - circuit breaker, graceful degradation,
    and offline rule execution.

.DESCRIPTION
    Provides three layers of protection:
      1. Circuit Breaker - stops AI calls after 5 consecutive failures
      2. Graceful Degradation - L0-L4 degradation levels based on
         system health
      3. Offline Rule Library - executes pre-approved fixes when AI is
         unavailable (network down / circuit open)

.NOTES
    Designed to be dot-sourced by SystemGuard.ps1. All state lives in
    $script: variables to share scope with the parent script.
#>

# ============================================================================
# Section 1: Circuit Breaker
# ============================================================================
# Three states: CLOSED (normal), OPEN (failed, blocking), HALF_OPEN (probing)
# Opens after N consecutive failures, auto-recovers after M minutes.

$script:CircuitState         = 'CLOSED'
$script:CircuitFailureCount  = 0
$script:CircuitOpenedAt      = $null
$script:CircuitThreshold     = 5      # consecutive failures to open
$script:CircuitRecoveryMin   = 5      # base minutes before half-open probe
# F2: Progressive recovery backoff. Each failed probe increases the wait.
$script:CircuitProbeAttempts = 0      # how many probes have failed since OPEN

function Test-CircuitBreaker {
    <# Returns $true if AI calls are allowed right now #>
    switch ($script:CircuitState) {
        'CLOSED' { return $true }
        'OPEN' {
            if ($null -eq $script:CircuitOpenedAt) {
                $script:CircuitState = 'CLOSED'
                return $true
            }
            $elapsed = (Get-Date) - $script:CircuitOpenedAt
            # F2: Progressive backoff — 2min, 5min, 10min, 15min, 15min...
            $recoveryMin = switch ($script:CircuitProbeAttempts) {
                0        { 2 }
                1        { 5 }
                2        { 10 }
                default  { 15 }
            }
            if ($elapsed.TotalMinutes -ge $recoveryMin) {
                $script:CircuitState = 'HALF_OPEN'
                Write-AgentLog -Level WARN -Message "Circuit entering HALF_OPEN after $([int]$elapsed.TotalMinutes)min (probe #$($script:CircuitProbeAttempts + 1)), probing"
                return $true
            }
            return $false
        }
        'HALF_OPEN' { return $true }  # allow single probe
    }
    return $true
}

function Register-CircuitFailure {
    <# Call this when an AI call fails #>
    $script:CircuitFailureCount++
    Write-AgentLog -Level DEBUG -Message "Circuit failure count=$($script:CircuitFailureCount)/$($script:CircuitThreshold)"

    if ($script:CircuitFailureCount -ge $script:CircuitThreshold -and $script:CircuitState -ne 'OPEN') {
        $script:CircuitState = 'OPEN'
        $script:CircuitOpenedAt = Get-Date
        $script:CircuitProbeAttempts = 0
        Write-AgentLog -Level ERROR -Message "Circuit OPENED after $($script:CircuitFailureCount) consecutive failures, entering degradation"
    } elseif ($script:CircuitState -eq 'HALF_OPEN') {
        # Probe failed - go back to OPEN with increased backoff
        $script:CircuitProbeAttempts++
        $script:CircuitState = 'OPEN'
        $script:CircuitOpenedAt = Get-Date
        $nextMin = switch ($script:CircuitProbeAttempts) { 0 { 2 } 1 { 5 } 2 { 10 } default { 15 } }
        Write-AgentLog -Level WARN -Message "Circuit HALF_OPEN probe failed (attempt $($script:CircuitProbeAttempts)), returning to OPEN, next probe in ${nextMin}min"
    }
}

function Register-CircuitSuccess {
    <# Call this when an AI call succeeds #>
    if ($script:CircuitState -ne 'CLOSED') {
        Write-AgentLog -Level INFO -Message "Circuit recovered to CLOSED (was $($script:CircuitState))"
    }
    $script:CircuitState = 'CLOSED'
    $script:CircuitFailureCount = 0
    $script:CircuitProbeAttempts = 0
}

function Get-CircuitState {
    return @{
        State         = $script:CircuitState
        FailureCount  = $script:CircuitFailureCount
        OpenedAt      = $script:CircuitOpenedAt
        Threshold     = $script:CircuitThreshold
        RecoveryMin   = $script:CircuitRecoveryMin
    }
}

# ============================================================================
# Section 2: Network Connectivity Check (for degradation level)
# ============================================================================

function Test-NetworkConnectivity {
    <# Returns $true if we can reach the AI API endpoint #>
    try {
        $endpoint = if ($script:Config -and $script:Config.Contains('ApiEndpoint')) {
            $script:Config.ApiEndpoint
        } else {
            Write-AgentLog -Level WARN -Message "Network check: Config is null=$($null -eq $script:Config), Keys=$($script:Config.Keys -join ',')"
            return $false
        }
        if (-not $endpoint) {
            Write-AgentLog -Level WARN -Message "Network check: empty endpoint"
            return $false
        }
        $uri = [Uri]$endpoint
        $hostToCheck = $uri.Host

        # DNS check
        $dns = Resolve-DnsName -Name $hostToCheck -ErrorAction Stop -DnsOnly
        if (-not $dns) {
            Write-AgentLog -Level WARN -Message "Network check: DNS resolution failed for $hostToCheck"
            return $false
        }

        # TCP check (don't wait too long)
        $tcp = Test-NetConnection -ComputerName $hostToCheck -Port 443 -WarningAction SilentlyContinue -InformationLevel Quiet
        if (-not $tcp) {
            Write-AgentLog -Level WARN -Message "Network check: TCP 443 to $hostToCheck failed"
        }
        return $tcp
    } catch {
        Write-AgentLog -Level WARN -Message "Network check exception" -Detail "$($_.Exception.GetType().Name): $($_.Exception.Message)"
        return $false
    }
}

function Test-NetworkLayer {
    <# Returns 'OK' / 'DNS' / 'TCP' / 'HTTP' to identify failure layer #>
    try {
        $endpoint = $script:Config.ApiEndpoint
        if (-not $endpoint) { return 'HTTP' }
        $uri = [Uri]$endpoint
        $host = $uri.Host

        # DNS
        try {
            Resolve-DnsName -Name $host -ErrorAction Stop -DnsOnly | Out-Null
        } catch { return 'DNS' }

        # TCP
        $tcp = Test-NetConnection -ComputerName $host -Port 443 -WarningAction SilentlyContinue
        if (-not $tcp.TcpTestSucceeded) { return 'TCP' }

        return 'OK'
    } catch {
        return 'HTTP'
    }
}

# ============================================================================
# Section 3: Graceful Degradation Levels
# ============================================================================
# L0: Normal - all features active
# L1: AI degraded - circuit open, only log events, no AI calls
# L2: Network degraded - API unreachable, use offline rules only
# L3: Resource degraded - self memory > 200MB or CPU high, reduce sampling
# L4: Emergency - system memory < 200MB, only heartbeat + watchdog

function Get-DegradationLevel {
    <# Returns current degradation level 0-4 #>
    $level = 0

    # L1: Circuit open
    if ($script:CircuitState -eq 'OPEN') {
        $level = [Math]::Max($level, 1)
    }

    # L2: Network down
    try {
        if (-not (Test-NetworkConnectivity)) {
            $level = [Math]::Max($level, 2)
        }
    } catch {
        $level = [Math]::Max($level, 2)
    }

    # L3: Self resource pressure
    try {
        $selfMem = (Get-Process -Id $PID -ErrorAction SilentlyContinue).WorkingSet64 / 1MB
        if ($selfMem -gt 200) {
            $level = [Math]::Max($level, 3)
        }
    } catch { }

    # L4: System memory emergency
    try {
        $os = Get-CimInstance Win32_OperatingSystem -ErrorAction SilentlyContinue
        if ($os) {
            $freeMemMB = $os.FreePhysicalMemory / 1024
            if ($freeMemMB -lt 200) {
                $level = [Math]::Max($level, 4)
            }
        }
    } catch { }

    return $level
}

function Get-DegradationLabel {
    param([int]$Level)
    switch ($Level) {
        0 { return 'L0 Normal' }
        1 { return 'L1 AI-Degraded (circuit open)' }
        2 { return 'L2 Network-Degraded (offline rules only)' }
        3 { return 'L3 Resource-Degraded (reduced sampling)' }
        4 { return 'L4 Emergency (heartbeat+watchdog only)' }
        default { return "L$Level Unknown" }
    }
}

function Test-FeatureAllowed {
    <# Returns $true if the named feature is allowed at current degradation level #>
    param(
        [Parameter(Mandatory)][ValidateSet('AICall','EventMonitoring','FixExecution','UserDialog','WatchdogHeartbeat')]
        [string]$Feature
    )

    $level = Get-DegradationLevel

    # Always allowed
    if ($Feature -in @('WatchdogHeartbeat')) { return $true }

    switch ($level) {
        0 { return $true }   # everything allowed
        1 {
            # AI circuit open: no AI calls, but monitoring/logging OK
            if ($Feature -eq 'AICall') { return $false }
            return $true
        }
        2 {
            # Network down: no AI calls, no fix execution (can't verify),
            # but event monitoring and offline rules OK
            if ($Feature -in @('AICall','FixExecution')) { return $false }
            return $true
        }
        3 {
            # Resource pressure: only monitoring + heartbeat
            if ($Feature -in @('AICall','FixExecution','UserDialog')) { return $false }
            return $true
        }
        4 {
            # Emergency: only heartbeat + watchdog
            if ($Feature -ne 'WatchdogHeartbeat') { return $false }
            return $true
        }
    }
    return $false
}

# ============================================================================
# Section 4: Offline Rule Library
# ============================================================================
# Pre-approved fixes that can run without AI when network is down or
# circuit is open. Rules defined in offline-rules.json.

$script:OfflineRules       = @()
$script:OfflineRulesFile   = Join-Path $script:AppRoot 'offline-rules.json'
$script:OfflineCooldowns   = @{}    # ruleId -> lastRunTime
$script:OfflineCooldownMin = 30     # default cooldown

function Load-OfflineRules {
    if (-not (Test-Path -LiteralPath $script:OfflineRulesFile)) {
        Write-AgentLog -Level WARN -Message "Offline rules file not found: $($script:OfflineRulesFile)"
        return
    }
    try {
        $data = Get-Content -LiteralPath $script:OfflineRulesFile -Raw -Encoding UTF8 | ConvertFrom-Json
        $script:OfflineRules = $data.rules
        Write-AgentLog -Level INFO -Message "Loaded $($script:OfflineRules.Count) offline rules"
    } catch {
        Write-AgentLog -Level ERROR -Message "Failed to load offline rules" -Detail $_.Exception.Message
        $script:OfflineRules = @()
    }
}

function Find-OfflineRule {
    <#
        Finds a matching offline rule for the given trigger.
        Returns the rule object or $null.
    #>
    param(
        [Parameter(Mandatory)][string]$TriggerType,
        [hashtable]$Context = @{}
    )

    foreach ($rule in $script:OfflineRules) {
        if ($rule.trigger.type -ne $TriggerType) { continue }

        $matched = $true
        foreach ($prop in $rule.trigger.PSObject.Properties) {
            if ($prop.Name -eq 'type') { continue }
            $expected = $prop.Value
            $actual   = $Context[$prop.Name]
            if ($null -eq $actual -or "$actual" -ne "$expected") {
                $matched = $false
                break
            }
        }

        if ($matched) {
            # Check cooldown
            $cooldownMin = if ($rule.cooldown_minutes) { [int]$rule.cooldown_minutes } else { $script:OfflineCooldownMin }
            if ($script:OfflineCooldowns.ContainsKey($rule.id)) {
                $age = ((Get-Date) - $script:OfflineCooldowns[$rule.id]).TotalMinutes
                if ($age -lt $cooldownMin) {
                    Write-AgentLog -Level DEBUG -Message "Offline rule $($rule.id) in cooldown ($([int]$age)/${cooldownMin}min)"
                    return $null
                }
            }
            return $rule
        }
    }
    return $null
}

function Invoke-OfflineRule {
    <#
        Executes an offline rule's script. Returns $true on success.
        Does NOT respect DryRun - offline rules are pre-approved safety
        nets meant to run even when AI is unavailable.
    #>
    param([Parameter(Mandatory)]$Rule)

    try {
        Write-AgentLog -Level INFO -Message "Executing offline rule: $($Rule.id) - $($Rule.action.description)"

        # Substitute context variables in the script
        $script_text = $Rule.action.script

        # Execute via ScriptBlock (safer than Invoke-Expression)
        $sb = [ScriptBlock]::Create($script_text)
        & $sb 2>&1 | ForEach-Object {
            Write-AgentLog -Level DEBUG -Message "Rule output: $_"
        }

        $script:OfflineCooldowns[$Rule.id] = Get-Date
        Write-AgentLog -Level INFO -Message "Offline rule $($Rule.id) executed successfully"
        return $true
    } catch {
        Write-AgentLog -Level ERROR -Message "Offline rule $($Rule.id) failed" -Detail $_.Exception.Message
        $script:OfflineCooldowns[$Rule.id] = Get-Date  # cooldown even on failure
        return $false
    }
}

# ============================================================================
# Section 5: User Notification (Toast / Balloon fallback)
# ============================================================================

function Send-UserNotification {
    param(
        [Parameter(Mandatory)][string]$Title,
        [Parameter(Mandatory)][string]$Body,
        [ValidateSet('INFO','WARN','CRITICAL')][string]$Level = 'INFO'
    )

    # Try BurntToast if available
    $burntToast = Get-Module -ListAvailable -Name BurntToast -ErrorAction SilentlyContinue
    if ($burntToast) {
        try {
            Import-Module BurntToast -ErrorAction Stop
            $params = @{ Text = @($Title, $Body) }
            if ($Level -eq 'CRITICAL') {
                $params.Urgent = $true
                $params.Sound  = 'Alarm'
            }
            New-BurntToastNotification @params
            return
        } catch {
            # fall through to balloon
        }
    }

    # Fallback: tray balloon (Win10 19045 still works)
    # BUG FIX: Use $script:TrayIcon (correct variable name) instead of $script:NotifyIcon
    if ($script:TrayIcon -and $script:TrayIcon.Visible) {
        $icon = switch ($Level) {
            'INFO'     { [System.Windows.Forms.ToolTipIcon]::Info }
            'WARN'     { [System.Windows.Forms.ToolTipIcon]::Warning }
            'CRITICAL' { [System.Windows.Forms.ToolTipIcon]::Error }
            default    { [System.Windows.Forms.ToolTipIcon]::Info }
        }
        try {
            $script:TrayIcon.ShowBalloonTip(5000, $Title, $Body, $icon)
        } catch {
            Write-AgentLog -Level DEBUG -Message "Balloon notification failed" -Detail $_.Exception.Message
        }
    } else {
        # TrayIcon not initialized yet - use Windows native msg.exe or write to log only
        Write-AgentLog -Level WARN -Message "TrayIcon not available, notification logged only" -Detail "$Title :: $Body"
    }

    # Always also log
    $logLevel = if ($Level -eq 'CRITICAL') { 'ERROR' } elseif ($Level -eq 'WARN') { 'WARN' } else { 'INFO' }
    Write-AgentLog -Level $logLevel -Message "User notification: $Title - $Body"
}

# ============================================================================
# Section 6: Initialization
# ============================================================================

function Initialize-FailSafe {
    <# Call this once at startup, after config is loaded #>
    Load-OfflineRules
    Write-AgentLog -Level INFO -Message "FailSafe layer initialized (circuit=CLOSED, rules=$($script:OfflineRules.Count))"
}

# ============================================================================
# Section 7: Network Self-Heal (Phase 3.2)
# ============================================================================
# Layered detection (DNS → TCP → HTTP) + tiered auto-heal.
# Red line: netsh winsock reset / netsh int ip reset NEVER auto-run
# (they need reboot and can break networking). Only Toast notify.
# ============================================================================

function Invoke-NetworkSelfHeal {
    <#
    .SYNOPSIS
        Detect failing network layer and apply appropriate self-heal action.
        Returns $true if network recovered after heal attempt.
    .NOTES
        Uses Test-NetworkLayer from Section 2. Cooldown 5 min to avoid
        restart-looping network adapters.
    #>
    [CmdletBinding()]
    param()

    $layer = Test-NetworkLayer
    if ($layer -eq 'OK') { return $true }

    # Cooldown: 5 min between heal attempts
    $cooldownSec = 300
    $elapsed = ((Get-Date) - $script:LastNetworkHeal).TotalSeconds
    if ($elapsed -lt $cooldownSec) {
        # F4: Suppress cooldown skip log (was 1091 entries/day). Only log
        # when state changes (heal attempted or recovered).
        return $false
    }
    $script:LastNetworkHeal = Get-Date

    Write-AgentLog -Level WARN -Message "Network self-heal: failure layer=$layer"

    switch ($layer) {
        'DNS' {
            # Safe: clearing DNS cache has no side effects
            try {
                Clear-DnsClientCache -ErrorAction SilentlyContinue
                ipconfig /flushdns | Out-Null
                ipconfig /registerdns | Out-Null
                Write-AgentLog -Level INFO -Message "NetworkSelfHeal DNS: cache flushed, re-registered"
            } catch {
                Write-AgentLog -Level WARN -Message "NetworkSelfHeal DNS action failed: $_"
            }
        }
        'TCP' {
            # Moderately disruptive: brief network blip. Auto-allowed per plan.
            try {
                Get-NetAdapter -ErrorAction SilentlyContinue |
                    Where-Object { $_.Status -eq 'Up' } |
                    ForEach-Object {
                        Write-AgentLog -Level INFO -Message "NetworkSelfHeal TCP: restarting adapter $($_.Name)"
                        Restart-NetAdapter -Name $_.Name -Confirm:$false -ErrorAction SilentlyContinue
                    }
                Start-Sleep -Seconds 5
            } catch {
                Write-AgentLog -Level WARN -Message "NetworkSelfHeal TCP action failed: $_"
            }
        }
        'HTTP' {
            # Could be proxy corruption. Reset WinHTTP proxy.
            try {
                netsh winhttp reset proxy | Out-Null
                Write-AgentLog -Level INFO -Message "NetworkSelfHeal HTTP: WinHTTP proxy reset"
            } catch {
                Write-AgentLog -Level WARN -Message "NetworkSelfHeal HTTP action failed: $_"
            }
        }
    }

    # Verify recovery
    Start-Sleep -Seconds 5
    $after = Test-NetworkLayer
    if ($after -eq 'OK') {
        Write-AgentLog -Level INFO -Message "NetworkSelfHeal: recovered (layer $layer -> OK)"
        return $true
    }

    # Still broken after heal → notify user, escalate to red-line advisory
    Write-AgentLog -Level WARN -Message "NetworkSelfHeal: still failing after heal (layer=$after). Escalating to user."
    Send-UserNotification -Title 'Network Still Down' -Body "Agent auto-heal failed to recover network (layer: $after). If persistent, manually run: netsh winsock reset (requires reboot). Agent will NOT auto-run this." -Level WARN

    return $false
}

# ============================================================================
# Section 8: Self Resource Limit (Phase 3.4)
# ============================================================================
# Hard constraints to ensure Agent never worsens system congestion.
# Returns $true when Agent should self-limit (reduce sampling, skip non-
# essential work). Caller is expected to act on the boolean.
# ============================================================================

function Test-ShouldSelfLimit {
    <#
    .SYNOPSIS
        Check whether Agent itself is consuming too much resource.
        Returns $true if caller should reduce activity (lower sample rate,
        skip non-essential diagnostics). Also actively trims self when
        memory is high.
    .OUTPUTS
        [bool] True if self-limiting recommended.
    #>
    [CmdletBinding()]
    param()

    $shouldLimit = $false

    # --- Self CPU check (delta-based, since .CPU is cumulative) ---
    try {
        $self = Get-Process -Id $PID -ErrorAction Stop
        $currentCPU = $self.CPU
        if ($script:LastSelfCPU) {
            $deltaCPU = $currentCPU - $script:LastSelfCPU
            # CPU is total seconds; over a 15s heartbeat, >30s CPU means >200%
            if ($deltaCPU -gt 30) {
                Write-AgentLog -Level WARN -Message "Self CPU high (delta=$([math]::Round($deltaCPU,1))s over heartbeat), reducing sample rate"
                $shouldLimit = $true
            }
        }
        $script:LastSelfCPU = $currentCPU
    } catch { }

    # --- Self memory check ---
    try {
        $selfMem = (Get-Process -Id $PID -ErrorAction Stop).WorkingSet64 / 1MB
        if ($selfMem -gt 200) {
            # Active trim before declaring limitation
            if (Get-Command Trim-SelfWorkingSet -ErrorAction SilentlyContinue) {
                Trim-SelfWorkingSet
            }
            # Re-check after trim
            $selfMemAfter = (Get-Process -Id $PID -ErrorAction Stop).WorkingSet64 / 1MB
            if ($selfMemAfter -gt 200) {
                $memAfterStr = [math]::Round($selfMemAfter,1)
                Write-AgentLog -Level WARN -Message ('Self memory over 200 MB after trim (' + $memAfterStr + ' MB), reducing features')
                $shouldLimit = $true
            }
        }
    } catch { }

    return $shouldLimit
}

# Initialise Section 7/8 state (called from Initialize-FailSafe)
# NOTE: Direct assignment instead of `if (-not $script:Var)` because
# Set-StrictMode -Version Latest throws when reading an uninitialised
# variable, which would prevent module load on first run.
$script:LastNetworkHeal  = [datetime]::MinValue
$script:LastSelfCPU      = 0

Write-Host "FailSafe module loaded" -ForegroundColor DarkGray
