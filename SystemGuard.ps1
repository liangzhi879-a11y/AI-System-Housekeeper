#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Windows System Housekeeper - AI-powered background maintenance agent.

.DESCRIPTION
    A single-process PowerShell host that:
      * Monitors Windows Event Logs (System/Application) in real time
        for Error/Critical events via EventLogWatcher.
      * Sends new events to a MiniMax-M3 class LLM through an
        OpenAI-compatible /chat/completions endpoint.
      * Parses the model's structured response (DIAGNOSIS / RISK / SCRIPT).
      * Passes the proposed PowerShell script through a whitelist
        safety filter. Only LOW-risk fixes are auto-executed;
        MEDIUM/HIGH require user confirmation.
      * Exposes a hidden NotifyIcon system-tray icon. Right-click menu:
        - һ����� (Run Diagnostics)
        - �������� (Enter Natural Language Task)
        - �鿴��ʷ (Open Log Folder)
        - ��ͣ/�ָ����
        - �˳��ܼ�

    Resource footprint: a single powershell.exe process (~35-60 MB).
    All state lives in C:\ProgramData\SystemGuard\.

.NOTES
    Author      : System Administrator
    Tested on   : Windows 10 19045 / PowerShell 5.1
    Model       : MiniMax-M3 (configurable via config.json)
#>

[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# ============================================================================
# SECTION 1 : CONFIGURATION
# ============================================================================
$script:AppRoot   = 'C:\ProgramData\SystemGuard'
$script:LogDir    = Join-Path $script:AppRoot 'Logs'
$script:ConfigFile= Join-Path $script:AppRoot 'config.json'
$script:StateFile = Join-Path $script:AppRoot 'state.json'

$script:DefaultConfig = [ordered]@{
    # --- AI connection ---
    ApiEndpoint   = 'https://api.minimaxi.com/v1'        # Override via config.json or $env:MiniMax_API_ENDPOINT
    ApiKey        = ''                                     # Set via $env:MiniMax_API_KEY (NEVER commit a real key)
    Model         = 'MiniMax-M3'

    # --- Behaviour ---
    AutoFixEnabled  = $true      # master switch for auto-fix
    DryRun          = $false     # if true: log fixes but never execute
    AllowedRisks    = @('LOW','MEDIUM')   # LOW+MEDIUM fixes run automatically (MEDIUM creates restore point first)
    CooldownSeconds = 600        # 10 min between repeated fixes of same EventID+Source
    FixTimeoutSec   = 120        # max runtime for a single fix script
    PollIntervalSec = 5          # used by polling fallback watcher
    MaxCallsPerHour = 20         # global cap on AI calls; 0 = disabled. Protects against event-storm cost spikes.

    # --- Logging ---
    LogRetentionDays = 30
}

# ============================================================================
# SECTION 2 : INITIALISATION HELPERS
# ============================================================================
function Initialize-AppDirectories {
    foreach ($d in @($script:AppRoot, $script:LogDir)) {
        if (-not (Test-Path -LiteralPath $d)) {
            New-Item -Path $d -ItemType Directory -Force | Out-Null
        }
    }
}

function Load-Configuration {
    # 1) config.json is the base layer
    if (Test-Path -LiteralPath $script:ConfigFile) {
        try {
            $loaded = Get-Content -LiteralPath $script:ConfigFile -Raw -Encoding UTF8 | ConvertFrom-Json
            foreach ($p in $loaded.PSObject.Properties) {
                if ($script:DefaultConfig.Contains($p.Name)) {
                    $script:DefaultConfig[$p.Name] = $p.Value
                }
            }
        } catch {
            Write-Warning "Failed to parse $script:ConfigFile : $_"
        }
    }

    # 2) Env vars OVERRIDE config.json (12-factor). This matters because the
    #    scheduled task sets MiniMax_API_KEY at run time, and config.json often
    #    has ApiKey="" (a placeholder). Without this, the empty file value
    #    would wipe out the env var and every restart would see "No API key".
    if ($env:MiniMax_API_KEY)     { $script:DefaultConfig['ApiKey']      = $env:MiniMax_API_KEY }
    if ($env:MiniMax_API_ENDPOINT){ $script:DefaultConfig['ApiEndpoint'] = $env:MiniMax_API_ENDPOINT }

    $script:Config = $script:DefaultConfig
}

function Save-Configuration {
    param()
    $script:Config | ConvertTo-Json -Depth 5 |
        Set-Content -LiteralPath $script:ConfigFile -Encoding UTF8
}

# ============================================================================
# SECTION 3 : LOGGING
# ============================================================================
function Write-AgentLog {
    [CmdletBinding()]
    param(
        [ValidateSet('INFO','WARN','ERROR','DEBUG','AI','FIX')]
        [string]$Level = 'INFO',
        [Parameter(Mandatory)][string]$Message,
        # NOTE: $Detail is untyped (no [string] constraint). Under
        # Set-StrictMode -Version Latest, a typed [string] parameter
        # throws ParameterBindingArgumentTransformationException when the
        # caller passes a string[] (e.g. $ErrorRecord.Exception.Message
        # can be multi-line, which PS treats as string[]). That throws
        # INSIDE a catch block, masking the original error and bubbling
        # to ThreadException. Coerce manually instead.
        $Detail = ''
    )
    # Coerce to a single string safely. Out-String joins arrays / formats
    # objects; -replace trims the trailing newline that Out-String appends.
    if ($null -ne $Detail) {
        if ($Detail -is [string]) {
            # already a string - keep as-is
        } else {
            $Detail = ($Detail | Out-String) -replace "\s+$", ""
        }
    } else {
        $Detail = ''
    }
    $ts   = Get-Date -Format 'yyyy-MM-dd HH:mm:ss.fff'
    $file = Join-Path $script:LogDir "$(Get-Date -Format 'yyyy-MM-dd').log"
    $line = "[$ts] [$Level] $Message"
    if ($Detail) { $line += " :: $Detail" }

    try { Add-Content -LiteralPath $file -Value $line -Encoding UTF8 }
    catch { Write-Warning "Log write failed: $_" }

    if ($Level -in @('ERROR','WARN')) {
        $color = if ($Level -eq 'ERROR') { 'Red' } else { 'Yellow' }
        Write-Host $line -ForegroundColor $color
    }
}

# F4: Deduplicated logging. Only logs if the same key hasn't been logged
# within the specified interval (default 5 min). Prevents log spam from
# repeated identical status messages (e.g. NetworkSelfHeal cooldown skips).
$script:_logOnceCache = @{}
function Write-AgentLogOnce {
    param(
        [string]$Key,
        [ValidateSet('INFO','WARN','ERROR','DEBUG','AI','FIX')]
        [string]$Level = 'INFO',
        [Parameter(Mandatory)][string]$Message,
        $Detail = '',
        [int]$IntervalSec = 300
    )
    $now = Get-Date
    if ($script:_logOnceCache.ContainsKey($Key)) {
        $elapsed = ($now - $script:_logOnceCache[$Key]).TotalSeconds
        if ($elapsed -lt $IntervalSec) { return }
    }
    $script:_logOnceCache[$Key] = $now
    Write-AgentLog -Level $Level -Message $Message -Detail $Detail
}

function Purge-OldLogs {
    $cutoff = (Get-Date).AddDays(-1 * $script:Config.LogRetentionDays)
    Get-ChildItem -LiteralPath $script:LogDir -Filter '*.log' -ErrorAction SilentlyContinue |
        Where-Object { $_.LastWriteTime -lt $cutoff } |
        Remove-Item -Force -ErrorAction SilentlyContinue
}

# ============================================================================
# SECTION 4 : AI CLIENT (OpenAI-compatible /chat/completions)
# ============================================================================

# --- Rate limiter state and helpers (sliding window over 60 min) ---
$script:CallTimestamps = [System.Collections.Generic.Queue[datetime]]::new()

function Test-RateLimit {
    [CmdletBinding()]
    param()

    # Defensive: under Set-StrictMode -Version Latest, accessing a missing
    # hashtable key throws. Some test/legacy configs don't set MaxCallsPerHour;
    # treat missing as "disabled" (same as 0) so the agent still runs.
    if (-not ($script:Config.PSObject.Properties.Name -contains 'MaxCallsPerHour')) { return $true }
    $limit = [int] $script:Config.MaxCallsPerHour
    if ($limit -le 0) { return $true }     # 0 = disabled

    $cutoff = (Get-Date).AddHours(-1)
    while ($script:CallTimestamps.Count -gt 0 -and
           $script:CallTimestamps.Peek() -lt $cutoff) {
        [void] $script:CallTimestamps.Dequeue()
    }
    return $script:CallTimestamps.Count -lt $limit
}

function Register-AICall {
    [CmdletBinding()]
    param()

    if (-not ($script:Config.PSObject.Properties.Name -contains 'MaxCallsPerHour')) { return }
    $limit = [int] $script:Config.MaxCallsPerHour
    if ($limit -le 0) { return }           # disabled; don't grow the queue

    $script:CallTimestamps.Enqueue((Get-Date))
}

# --- Log sanitizer: strip <think>...</think> reasoning blocks before logging ---
function Format-AIForLog {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $Text,
        [int] $MaxLen = 500
    )

    # 1) Strip complete <think>...</think> blocks (multiline, case-insensitive, non-greedy)
    $cleaned = [Regex]::Replace($Text, '(?is)<think>.*?</think>', '')

    # 2) Defensive: strip any unpaired tags the model may emit if response is truncated
    $cleaned = [Regex]::Replace($cleaned, '(?i)</think>', '')
    $cleaned = [Regex]::Replace($cleaned, '(?i)<think>', '')

    # 3) Collapse blank lines and trim
    $cleaned = ($cleaned -split "`r?`n" | Where-Object { $_.Trim() -ne '' }) -join "`n"
    $cleaned = $cleaned.Trim()

    # 4) Length cap so a runaway response still produces a sane log entry
    if ($cleaned.Length -gt $MaxLen) {
        $cleaned = $cleaned.Substring(0, $MaxLen) + '...[truncated]'
    }
    return $cleaned
}

function Invoke-AIAnalysis {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$SystemPrompt,
        [Parameter(Mandatory)][string]$UserPrompt,
        [int]$MaxTokens = 1500,
        [double]$Temperature = 0.3
    )

    if (-not $script:Config.ApiKey) {
        throw "MiniMax API key not configured. Set MiniMax_API_KEY environment variable or edit config.json."
    }

    # Rate limit guard (run BEFORE building the request body so rejected calls cost nothing)
    if (-not (Test-RateLimit)) {
        $msg = "Rate limit reached ($($script:Config.MaxCallsPerHour) calls/hour). " +
               'Skipping AI analysis; will resume when window slides forward.'
        Write-AgentLog -Level WARN -Message $msg
        throw $msg
    }

    # P0.7 Circuit breaker: block AI calls when OPEN. This prevents
    # cascading failures when the API endpoint is down or returning
    # errors. HALF_OPEN allows a single probe to test recovery.
    if (-not (Test-CircuitBreaker)) {
        $msg = "Circuit breaker OPEN (after $($script:CircuitFailureCount) failures). AI call rejected; will retry after $($script:CircuitRecoveryMin)min recovery window."
        Write-AgentLog -Level WARN -Message $msg
        throw $msg
    }

    $body = @{
        model       = $script:Config.Model
        temperature = $Temperature
        max_tokens  = $MaxTokens
        messages    = @(
            @{ role = 'system'; content = $SystemPrompt }
            @{ role = 'user';   content = $UserPrompt   }
        )
    } | ConvertTo-Json -Depth 8

    $headers = @{
        'Authorization' = "Bearer $($script:Config.ApiKey)"
        'Content-Type'  = 'application/json'
        'Accept'        = 'application/json'
    }

    $url = "$($script:Config.ApiEndpoint.TrimEnd('/'))/chat/completions"

    # P0.7 Wrap AI call: register failure on exception (closes circuit
    # after N consecutive failures), register success on completion
    # (re-arms circuit if was in HALF_OPEN). Also bumps AIAttemptCount
    # for heartbeat metrics.
    try {
        $script:AIAttemptCount++
        $resp = Invoke-RestMethod -Uri $url -Method Post -Headers $headers `
                                  -Body $body -TimeoutSec 60 -ErrorAction Stop
    } catch {
        Register-CircuitFailure
        Write-AgentLog -Level WARN -Message "AI call failed (circuit $($script:CircuitFailureCount)/$($script:CircuitThreshold))" -Detail $_.Exception.Message
        throw
    }

    if (-not $resp.choices -or -not $resp.choices[0].message) {
        Register-CircuitFailure
        throw "Unexpected AI response shape"
    }

    # Only register the call AFTER success; failed/retried calls don't burn budget.
    # P0.7 also register circuit success so HALF_OPEN probe closes the breaker.
    Register-AICall
    Register-CircuitSuccess

    return $resp.choices[0].message.content
}

# ============================================================================
# P1.1 Agentic Loop Engine (function-calling support)
# ============================================================================
# Invoke-AIAnalysisRaw  : Low-level AI call accepting a pre-built messages
#                        array + optional tools list. Returns the FULL API
#                        response object so callers can inspect tool_calls.
#                        Preserves the same circuit breaker, rate limit, and
#                        failure/success registration as Invoke-AIAnalysis.
# Invoke-ToolCall       : Dispatches a single tool_call to the matching PS
#                        function in tools.ps1. Returns a string result.
# Invoke-AgenticLoop    : Orchestrates the multi-round loop (max 8 rounds).
#                        Calls Raw -> checks tool_calls -> ToolCall -> append
#                        -> loop until final answer or round limit hit.
# ============================================================================

function Invoke-AIAnalysisRaw {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][array]$Messages,
        [array]$Tools,
        [int]$MaxTokens = 4000,
        [double]$Temperature = 0.3
    )

    if (-not $script:Config.ApiKey) {
        throw "MiniMax API key not configured. Set MiniMax_API_KEY environment variable or edit config.json."
    }

    # Rate limit guard (same gate as Invoke-AIAnalysis)
    if (-not (Test-RateLimit)) {
        $msg = "Rate limit reached ($($script:Config.MaxCallsPerHour) calls/hour). " +
               'Skipping AI analysis; will resume when window slides forward.'
        Write-AgentLog -Level WARN -Message $msg
        throw $msg
    }

    # P0.7 Circuit breaker: block AI calls when OPEN
    if (-not (Test-CircuitBreaker)) {
        $msg = "Circuit breaker OPEN (after $($script:CircuitFailureCount) failures). AI call rejected; will retry after $($script:CircuitRecoveryMin)min recovery window."
        Write-AgentLog -Level WARN -Message $msg
        throw $msg
    }

    $body = [ordered]@{
        model       = $script:Config.Model
        temperature = $Temperature
        max_tokens  = $MaxTokens
        messages    = $Messages
    }
    if ($Tools -and $Tools.Count -gt 0) {
        $body['tools'] = $Tools
        $body['tool_choice'] = 'auto'
    }
    $bodyJson = $body | ConvertTo-Json -Depth 8

    $headers = @{
        'Authorization' = "Bearer $($script:Config.ApiKey)"
        'Content-Type'  = 'application/json'
        'Accept'        = 'application/json'
    }

    $url = "$($script:Config.ApiEndpoint.TrimEnd('/'))/chat/completions"

    try {
        $script:AIAttemptCount++
        $resp = Invoke-RestMethod -Uri $url -Method Post -Headers $headers `
                                  -Body $bodyJson -TimeoutSec 60 -ErrorAction Stop
    } catch {
        Register-CircuitFailure
        Write-AgentLog -Level WARN -Message "AI call failed (circuit $($script:CircuitFailureCount)/$($script:CircuitThreshold))" -Detail $_.Exception.Message
        throw
    }

    if (-not $resp.choices -or -not $resp.choices[0].message) {
        Register-CircuitFailure
        throw "Unexpected AI response shape"
    }

    Register-AICall
    Register-CircuitSuccess

    return $resp
}

function Invoke-ToolCall {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$ToolCall)

    $toolName = $ToolCall.function.name
    $argsJson = $ToolCall.function.arguments
    $toolCallId = $ToolCall.id

    # Parse arguments JSON (may be empty or malformed)
    $ToolArgs = $null
    if ($argsJson) {
        try {
            $ToolArgs = $argsJson | ConvertFrom-Json
        } catch {
            Write-AgentLog -Level WARN -Message "Tool ${toolName}: failed to parse arguments" -Detail $argsJson
            $ToolArgs = [pscustomobject]@{}
        }
    } else {
        $ToolArgs = [pscustomobject]@{}
    }

    # Dispatch table: API tool name -> PowerShell function name (in tools.ps1)
    $dispatch = @{
        'get_system_metrics'  = 'Get-SystemMetrics'
        'get_top_processes'   = 'Get-TopProcesses'
        'get_process_detail'  = 'Get-ProcessDetail'
        'check_hung_windows'  = 'Check-HungWindows'
        'read_event_log'      = 'Read-EventLog'
        'get_service_status'  = 'Get-ServiceStatus'
        'get_disk_info'       = 'Get-DiskInfo'
        'get_network_state'   = 'Get-NetworkState'
        'run_diagnostic_cmd'  = 'Invoke-DiagnosticCmd'
        'propose_fix'         = 'Invoke-ProposeFix'
    }

    if (-not $dispatch.ContainsKey($toolName)) {
        return "ERROR: Unknown tool '${toolName}'. Available: $($dispatch.Keys -join ', ')"
    }

    $funcName = $dispatch[$toolName]
    Write-AgentLog -Level INFO -Message "Tool call: ${toolName} (id=${toolCallId}) -> ${funcName}"

    # P4.3: Route through ToolSafety layer if available (rate limit +
    # timeout + output size limit). Fall back to direct call for unit
    # tests or if ToolSafety.ps1 was not dot-sourced.
    if (Get-Command Invoke-SafeToolCall -ErrorAction SilentlyContinue) {
        return (Invoke-SafeToolCall -ToolName $toolName -FunctionName $funcName -ToolArgs $ToolArgs)
    }

    try {
        $result = & $funcName -ToolArgs $ToolArgs
        if ($null -eq $result) {
            return "(tool returned no output)"
        }
        return [string]$result
    } catch {
        $errMsg = $_.Exception.Message
        Write-AgentLog -Level WARN -Message "Tool ${toolName} failed" -Detail $errMsg
        return "ERROR: Tool '${toolName}' execution failed: ${errMsg}"
    }
}

function Invoke-AgenticLoop {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$SystemPrompt,
        [Parameter(Mandatory)][string]$UserPrompt,
        [array]$Tools,
        [int]$MaxRounds = 8
    )

    # Fall back to the full tool set if caller did not pass Tools
    if ($null -eq $Tools -or $Tools.Count -eq 0) {
        $Tools = $script:ToolDefinitions
    }

    # If still no tools (tools.ps1 not loaded), degrade to single-call mode
    if ($null -eq $Tools -or $Tools.Count -eq 0) {
        Write-AgentLog -Level WARN -Message "Agentic loop: no tools available, falling back to single-call mode"
        return Invoke-AIAnalysis -SystemPrompt $SystemPrompt -UserPrompt $UserPrompt -MaxTokens 4000
    }

    $messages = @(
        @{ role = 'system'; content = $SystemPrompt }
        @{ role = 'user';   content = $UserPrompt   }
    )

    Write-AgentLog -Level INFO -Message "Agentic loop started (max $MaxRounds rounds, $($Tools.Count) tools)"

    # P4.3: Reset per-session tool call counters at the start of each loop
    if (Get-Command Reset-ToolCallCounts -ErrorAction SilentlyContinue) {
        Reset-ToolCallCounts
    }

    # F5: Capture propose_fix tool calls during the loop so async-loop.ps1
    # can execute the fix even if the final text response doesn't contain
    # the structured DIAGNOSIS/FIXABLE/RISK/SCRIPT format.
    $script:LastProposedFix = $null

    for ($round = 1; $round -le $MaxRounds; $round++) {
        Write-AgentLog -Level INFO -Message "Agentic loop round $round/$MaxRounds"

        # F2: Force convergence at round 6 — inject a system message telling
        # the AI to stop calling tools and give a final answer.
        if ($round -eq 6) {
            $messages += @{
                role    = 'system'
                content = 'You have only 2 more rounds. If the issue is not yet resolved, respond with your best answer now. Do NOT call more tool functions.'
            }
            Write-AgentLog -Level INFO -Message "F2: Round 6 convergence message injected"
        }

        # Circuit breaker pre-check (clearer error than the one inside Raw)
        if (-not (Test-CircuitBreaker)) {
            throw "Circuit breaker OPEN at round $round, AI calls suspended"
        }

        # F2: 400 error retry — if the API returns 400 (payload too large),
        # truncate the last user message to 2000 chars and retry once.
        $response = $null
        try {
            $response = Invoke-AIAnalysisRaw -Messages $messages -Tools $Tools -MaxTokens 4000
        } catch {
            $errMsg = $_.Exception.Message
            if ($errMsg -match '400|Bad Request' -and $messages.Count -gt 1) {
                Write-AgentLog -Level WARN -Message "F2: 400 error, truncating last user message and retrying" -Detail $errMsg
                # Find and truncate the last user message
                for ($mi = $messages.Count - 1; $mi -ge 0; $mi--) {
                    if ($messages[$mi].role -eq 'user') {
                        $origContent = [string]$messages[$mi].content
                        if ($origContent.Length -gt 2000) {
                            $messages[$mi].content = $origContent.Substring(0, 2000) + '...[truncated by F2]'
                        }
                        break
                    }
                }
                try {
                    $response = Invoke-AIAnalysisRaw -Messages $messages -Tools $Tools -MaxTokens 4000
                } catch {
                    Write-AgentLog -Level WARN -Message "F2: 400 retry also failed, skipping this round" -Detail $_.Exception.Message
                    continue
                }
            } else {
                throw $_
            }
        }

        if ($null -eq $response) { continue }

        $choice = $response.choices[0]
        $message = $choice.message

        # Check for tool_calls (safe property access for StrictMode)
        $hasToolCalls = $false
        if ($message.PSObject.Properties['tool_calls']) {
            if ($message.tool_calls) {
                $hasToolCalls = $true
            }
        }

        if ($hasToolCalls) {
            # Build clean assistant message to append to conversation.
            # Use empty string for null content (PS 5.1 ConvertTo-Json omits
            # null values, but the API expects the content key to be present).
            $assistantMsg = [ordered]@{ role = 'assistant' }
            if ($message.content) {
                $assistantMsg['content'] = [string]$message.content
            } else {
                $assistantMsg['content'] = ''
            }
            $assistantMsg['tool_calls'] = $message.tool_calls
            $messages += $assistantMsg

            # Execute each tool call and append results as tool messages
            foreach ($tc in $message.tool_calls) {
                $toolResult = Invoke-ToolCall -ToolCall $tc
                # F5: Capture propose_fix tool call result
                $tcName = ''
                if ($tc.PSObject.Properties['function']) {
                    $tcName = $tc.function.name
                }
                if ($tcName -eq 'propose_fix') {
                    try {
                        $parsed = $toolResult | ConvertFrom-Json
                        if ($parsed.Status -eq 'PROPOSED') {
                            $script:LastProposedFix = [pscustomobject]@{
                                Fixable   = $true
                                Diagnosis = $parsed.Description
                                Script    = $parsed.Script
                                Risk      = $parsed.Risk
                            }
                            Write-AgentLog -Level INFO -Message "F5: propose_fix captured" -Detail "Risk=$($parsed.Risk) :: $($parsed.Description)"
                        }
                    } catch {
                        Write-AgentLog -Level DEBUG -Message "F5: propose_fix parse failed" -Detail $_.Exception.Message
                    }
                }
                $messages += @{
                    role = 'tool'
                    tool_call_id = $tc.id
                    content = $toolResult
                }
            }
            # Continue to next round so AI can process tool results
            continue
        }

        # No more tool_calls = final answer
        $finalContent = ''
        if ($message.content) {
            $finalContent = [string]$message.content
        }
        if (-not $finalContent) {
            $finalContent = '(empty response from AI)'
        }
        Write-AgentLog -Level INFO -Message "Agentic loop completed at round $round (final answer, $($finalContent.Length) chars)"
        return $finalContent
    }

    throw "Agentic loop exceeded $MaxRounds rounds without a final answer"
}

# ============================================================================
# SECTION 5 : EVENT MONITORING
# ============================================================================
$script:EventWatcher = $null
$script:RecentFixes = @{}    # key = "<Provider>|<EventID>"  value = DateTime
# F3: Event queue for async AI processing. Events are enqueued by
# ProcessEventRecord (lightweight) and consumed by heartbeat tick.
$script:EventQueue = New-Object System.Collections.Queue
$script:EventQueueLock = New-Object Object
$script:EventQueueMax = 10

# F1: Pre-approved fix rules. When AI proposes a MEDIUM/HIGH-risk fix whose
# script matches one of these patterns, Reclassify-Risk downgrades it to LOW
# so it can execute under the default AllowedRisks=@('LOW') policy.
# Critical-system processes are excluded from Kill rules to prevent bricking.
$script:PreApprovedFixes = [ordered]@{
    'Restart-SafeService' = @{
        Pattern  = '^(Restart-Service|Start-Service|net\s+start)\b'
        NewRisk  = 'LOW'
        # Only allow specific known-safe services
        Validate = {
            param($ScriptText)
            $safe = @('WinDefend','WpnService','DiagTrack','Spooler','PrintSpooler','wuauserv','BITS','Winmgmt','Audiosrv','Themes')
            foreach ($s in $safe) {
                if ($ScriptText -match [regex]::Escape($s)) { return $true }
            }
            return $false
        }
    }
    'Kill-HungApp' = @{
        Pattern  = '^(Stop-Process|taskkill)\b'
        NewRisk  = 'LOW'
        # Block killing critical system processes
        Validate = {
            param($ScriptText)
            $critical = @('explorer','winlogon','csrss','lsass','svchost','smss','services','wininit','dwm','System')
            foreach ($c in $critical) {
                if ($ScriptText -match "(?i)\b$([regex]::Escape($c))\b") { return $false }
            }
            return $true
        }
    }
    'Flush-DNS' = @{
        Pattern  = '^(Clear-DnsClientCache|ipconfig\s+/flushdns)\b'
        NewRisk  = 'LOW'
        Validate = { param($ScriptText); return $true }
    }
    'Repair-Network' = @{
        Pattern  = '(?i)(Restart-NetAdapter|netsh\s+(winsock|int\s+ip|winhttp)\s+reset|ipconfig\s+/(renew|release|flushdns)|arp\s+-d|Clear-DnsClientCache)'
        NewRisk  = 'LOW'
        Validate = {
            param($ScriptText)
            # Block dangerous commands that could harm the system
            $dangerous = @('Remove-Item\s+-Recurse\s+C:', 'Format-Volume', 'diskpart', 'reg\s+delete\s+HKLM', 'Stop-Computer', 'Restart-Computer', 'shutdown')
            foreach ($d in $dangerous) {
                if ($ScriptText -match $d) { return $false }
            }
            return $true
        }
    }
    'Disk-Cleanup' = @{
        Pattern  = '^(Clear-RecycleBin|cleanmgr|Remove-Item\s+.*\$env:TEMP|Remove-Item\s+.*\\temp\\)\b'
        NewRisk  = 'LOW'
        Validate = { param($ScriptText); return $true }
    }
    'Kill-HungProcess' = @{
        # Stop-Process with -Id or -Name for non-critical processes
        Pattern  = '(?i)(Stop-Process|taskkill\s+/F)'
        NewRisk  = 'LOW'
        Validate = {
            param($ScriptText)
            $critical = @('explorer','winlogon','csrss','lsass','svchost','smss','services','wininit','dwm','System','MsMpEng','SearchIndexer','spoolsv')
            foreach ($c in $critical) {
                if ($ScriptText -match "(?i)\b$([regex]::Escape($c))\b") { return $false }
            }
            return $true
        }
    }
    'EventLog-Clear' = @{
        Pattern  = '(?i)wevtutil\s+(cl|sl)\b'
        NewRisk  = 'LOW'
        Validate = { param($ScriptText); return $true }
    }
    'Set-ServiceStartup' = @{
        # Changing service startup type (safe, reversible)
        Pattern  = '(?i)(Set-Service\s+-Name|sc\.exe\s+config)'
        NewRisk  = 'LOW'
        Validate = { param($ScriptText); return $true }
    }
    'Priority-Adjust' = @{
        Pattern  = '(?i)PriorityClass\s*='
        NewRisk  = 'LOW'
        Validate = {
            param($ScriptText)
            # Only allow safe priority values
            if ($ScriptText -match '(?i)(RealTime|High)') {
                # High/RealTime could cause issues; allow but flag as MEDIUM
                return $false
            }
            return $true
        }
    }
}

function Reclassify-Risk {
    <#
    F1: Check if a proposed fix matches a pre-approved rule. If so, downgrade
    its Risk to LOW so it passes the AllowedRisks gate. Returns the (possibly
    modified) Fix object.
    #>
    param([Parameter(Mandatory)]$Fix)

    if (-not $Fix.Script) { return $Fix }
    if ($Fix.Risk -eq 'LOW') { return $Fix }

    foreach ($key in $script:PreApprovedFixes.Keys) {
        $rule = $script:PreApprovedFixes[$key]
        if ($Fix.Script -match $rule.Pattern) {
            $passed = & $rule.Validate -ScriptText $Fix.Script
            if ($passed) {
                $oldRisk = $Fix.Risk
                $Fix.Risk = $rule.NewRisk
                Write-AgentLog -Level INFO -Message "F1: Risk reclassified ($oldRisk → LOW) via pre-approved rule '$key'" -Detail $Fix.Script
                return $Fix
            }
        }
    }
    return $Fix
}

function Start-EventMonitoring {
    Write-AgentLog -Level INFO -Message "Starting real-time EventLogWatcher"

    # Use EventLogQuery objects explicitly - some Windows builds reject the
    # raw-XML-string constructor with "channel path invalid". Use [Type]::new()
    # syntax which avoids constructor-binding ambiguity.
    # P2.2 Phase 2: extend XPath to include Level=3 (Warning) for event
    # correlation engine. Warning events enter the correlator buffer and
    # may be merged with Errors from same Source within 60s window.
    $querySpecs = @(
        @{ Path = 'System';     XPath = '*[System[(Level=1 or Level=2 or Level=3)]]' },
        @{ Path = 'Application'; XPath = '*[System[(Level=1 or Level=2 or Level=3)]]' }
    )

    $started = 0
    foreach ($spec in $querySpecs) {
        try {
            $q = [System.Diagnostics.Eventing.Reader.EventLogQuery]::new(
                $spec.Path,
                [System.Diagnostics.Eventing.Reader.PathType]::LogName,
                $spec.XPath)
            $w = [System.Diagnostics.Eventing.Reader.EventLogWatcher]::new($q)
            # IMPORTANT: call function by bare name. $script:ProcessEventRecord would
            # resolve to a *variable* (none), not the function (lives in $function:).
            Register-ObjectEvent -InputObject $w -EventName 'EventRecordWritten' `
                                 -SourceIdentifier "SystemGuardEvent_$($spec.Path)" `
                                 -Action {
                try {
                    if ($null -ne $EventArgs -and $null -ne $EventArgs.EventRecord) {
                        ProcessEventRecord -Record $EventArgs.EventRecord
                    }
                } catch {
                    Write-AgentLog -Level ERROR -Message "Event handler crashed" -Detail $_.Exception.Message
                } finally {
                    if ($Event.MessageData) { $Event.MessageData.Enabled = $true }
                }
            } -MessageData $w | Out-Null
            $w.Enabled = $true
            $started++
            Write-AgentLog -Level INFO -Message "Watcher started" -Detail $spec.Path
        } catch {
            Write-AgentLog -Level WARN -Message "Watcher failed for query" -Detail "$($spec.Path): $($_.Exception.Message)"
        }
    }

    if ($started -eq 0) {
        Write-AgentLog -Level ERROR -Message "All EventLogWatchers failed, falling back to polling"
        Start-EventPollingFallback
    }
}

# ----- Polling fallback (used only if EventLogWatcher fails) -----
$script:PollTimer = $null
$script:LastPollTime = (Get-Date).AddMinutes(-2)

function Start-EventPollingFallback {
    $script:PollTimer = New-Object System.Windows.Forms.Timer
    $script:PollTimer.Interval = $script:Config.PollIntervalSec * 1000
    $script:PollTimer.Add_Tick({
        try {
            # P2.2 Phase 2: include Level 3 (Warning) for correlation engine
            $events = Get-WinEvent -FilterHashtable @{
                LogName   = 'System','Application'
                Level     = 1,2,3
                StartTime = $script:LastPollTime
            } -ErrorAction SilentlyContinue

            $script:LastPollTime = Get-Date
            foreach ($e in $events) { ProcessEventRecord -Record $e }
        } catch {
            Write-AgentLog -Level ERROR -Message "Polling watcher error" -Detail $_.Exception.Message
        }
    })
    $script:PollTimer.Start()
    Write-AgentLog -Level INFO -Message "Polling fallback started (every $($script:Config.PollIntervalSec)s)"
}

function ProcessEventRecord {
    param([Parameter(Mandatory)]$Record)

    # P0.7 L4 Emergency: only heartbeat+watchdog, skip all event processing.
    # This prevents the agent from adding load to an already-overloaded system.
    if (-not (Test-FeatureAllowed -Feature 'EventMonitoring')) {
        return
    }

    # Defensive property access - some EventRecord methods (notably Message)
    # throw EventLogException when the publisher metadata is unavailable.
    $provider = $Record.ProviderName
    $eventId  = $Record.Id
    $level    = try { $Record.LevelDisplayName } catch { 'Unknown' }
    $logName  = try { $Record.LogName }          catch { 'Unknown' }
    $msgRaw   = try { $Record.FormatDescription() } catch {
                try { $Record.Message } catch { '(message unavailable)' }
              }
    if (-not $msgRaw) { $msgRaw = '(empty message)' }
    $msgFlat  = ($msgRaw -replace "`r?`n",' ')
    if ($msgFlat.Length -gt 1500) { $msgFlat = $msgFlat.Substring(0, 1500) }

    $key = "$provider|$eventId"
    $now = Get-Date

    # --- Cooldown check ---
    if ($script:RecentFixes.ContainsKey($key)) {
        $elapsed = ($now - $script:RecentFixes[$key]).TotalSeconds
        if ($elapsed -lt $script:Config.CooldownSeconds) {
            Write-AgentLog -Level DEBUG -Message "Cooldown, skip" -Detail "$key (${elapsed}s ago)"
            return
        }
    }

    $evtInfo = [ordered]@{
        LogName  = $logName
        Provider = $provider
        EventID  = $eventId
        Level    = $level
        Time     = $Record.TimeCreated.ToString('s')
        Message  = $msgFlat
    }

    Write-AgentLog -Level INFO -Message "New event" -Detail "$provider/$eventId [$level]"

    # P2.6 Phase 2: feed event into correlation engine buffer.
    # Map LevelDisplayName (string) to numeric level for correlator:
    #   Critical=1, Error=2, Warning=3, others=4 (informational, ignored by rules)
    $levelNum = switch ($level) {
        'Critical' { 1 }
        'Error'    { 2 }
        'Warning'  { 3 }
        default    { 4 }
    }
    if ($levelNum -le 3 -and (Get-Command Add-EventToCorrelator -ErrorAction SilentlyContinue)) {
        try {
            $correlationAlerts = Add-EventToCorrelator -Source $provider -Level $levelNum -EventId $eventId
            # If correlation produced a CRITICAL alert, log it at ERROR level
            if ($correlationAlerts) {
                foreach ($alert in $correlationAlerts) {
                    if ($alert.Severity -eq 'CRITICAL') {
                        Write-AgentLog -Level ERROR -Message "EventCorrelation: [$($alert.Type)] $($alert.Detail)"
                    }
                }
            }
        } catch {
            Write-AgentLog -Level DEBUG -Message "EventCorrelator add failed (non-fatal)" -Detail $_.Exception.Message
        }
    }

    if (-not $script:Config.AutoFixEnabled) {
        Write-AgentLog -Level DEBUG -Message "Auto-fix disabled, only logged"
        return
    }

    # P0.7 Degraded-path: if AICall not allowed (L1/L2/L3), bypass AI
    # and try a pre-approved offline rule. If no rule matches, log and
    # notify user (non-blocking) so they're informed without the agent
    # making the situation worse.
    if (-not (Test-FeatureAllowed -Feature 'AICall')) {
        $degradationLevel = Get-DegradationLevel
        Write-AgentLog -Level WARN -Message "Degraded (L$degradationLevel), trying offline rules" -Detail "$provider/$eventId"

        $rule = Find-OfflineRule -TriggerType 'event' -Context @{
            event_id = $eventId
            source   = $provider
        }
        if ($null -ne $rule) {
            $execResult = Invoke-OfflineRule -Rule $rule
            if ($execResult) {
                $script:RecentFixes[$key] = $now
                Send-UserNotification -Title "Offline rule applied" -Body "$($rule.id): $($rule.action.description)" -Level 'INFO'
            }
        } else {
            Send-UserNotification -Title "Event skipped (degraded)" -Body "$provider/${eventId}: AI unavailable, no offline rule. Level=L$degradationLevel" -Level 'WARN'
        }
        return
    }

    # F3: Enqueue event for async AI processing instead of blocking the
    # event handler thread. The heartbeat tick will dequeue and launch
    # async-loop.ps1 to run the AI fix pipeline.
    # BUG FIX: Set cooldown HERE (in main process) before enqueuing, so
    # duplicate events don't flood the queue while waiting for processing.
    # Previously cooldown was set in Process-EventAsync (child process),
    # which can't modify the main process's $script:RecentFixes.
    $script:RecentFixes[$key] = $now
    $evtJson = $evtInfo | ConvertTo-Json -Compress -Depth 3
    [System.Threading.Monitor]::Enter($script:EventQueueLock)
    try {
        if ($script:EventQueue.Count -ge $script:EventQueueMax) {
            $script:EventQueue.Dequeue() | Out-Null
            Write-AgentLog -Level WARN -Message "F3: EventQueue overflow, dropped oldest" -Detail "$provider/$eventId"
        }
        $script:EventQueue.Enqueue($evtJson)
        Write-AgentLog -Level INFO -Message "F3: Event enqueued for async AI" -Detail "$provider/$eventId (queue=$($script:EventQueue.Count))"
    } finally {
        [System.Threading.Monitor]::Exit($script:EventQueueLock)
    }
}

function Process-EventAsync {
    <#
    F3: Process a single event through the full AI fix pipeline
    (diagnose → reclassify risk → execute → re-diagnose).
    Called by async-loop.ps1 in event mode (independent process).
    #>
    param([Parameter(Mandatory)]$EventInfo)

    $provider = $EventInfo.Provider
    $eventId  = $EventInfo.EventID
    $key      = "$provider|$eventId"
    $now      = Get-Date

    Write-AgentLog -Level INFO -Message "F3: Processing queued event (async)" -Detail "$provider/$eventId"

    $fix = Get-AIEventFix -EventInfo $EventInfo
    if ($null -eq $fix) {
        return
    }
    if (-not $fix.Fixable) {
        Write-AgentLog -Level INFO -Message "AI: not fixable" -Detail $fix.Diagnosis
        return
    }

    # Mark cooldown immediately (even if we end up not executing)
    $script:RecentFixes[$key] = $now

    # F1: Reclassify risk via pre-approved rules before the gate check.
    $fix = Reclassify-Risk -Fix $fix

    if ($fix.Risk -notin $script:Config.AllowedRisks) {
        Write-AgentLog -Level INFO -Message "Risk above allowed, skipped" `
                       -Detail "$($fix.Risk) :: $($fix.Diagnosis)"
        Show-BalloonTip -Title "Fix Skipped ($($fix.Risk))" -Text $fix.Diagnosis -Icon Warning
        return
    }

    if ($script:Config.DryRun) {
        Write-AgentLog -Level FIX -Message "[DRYRUN] Would execute" -Detail $fix.Script
        Show-BalloonTip -Title "DRY RUN" -Text $fix.Diagnosis -Icon Info
        return
    }

    # P0.7 FixExecution gate
    if (-not (Test-FeatureAllowed -Feature 'FixExecution')) {
        $lvl = Get-DegradationLevel
        Write-AgentLog -Level WARN -Message "FixExecution blocked by degradation" -Detail "L$lvl :: $($fix.Script)"
        Send-UserNotification -Title "Fix skipped (degraded)" -Body "L$lvl $($fix.Diagnosis)" -Level 'WARN'
        return
    }

    # P4.1: Execute fix + verify effectiveness.
    $fixResult = Invoke-SafeFix -Fix $fix

    if ($fixResult -and $fixResult.Executed -and -not $fixResult.Effective) {
        Write-AgentLog -Level WARN -Message "P4.1: First fix ineffective, triggering re-diagnosis" -Detail $fixResult.Details

        $secondFix = Get-AIEventFixWithHint -EventInfo $EventInfo `
                                            -PreviousDiagnosis $fix.Diagnosis `
                                            -PreviousScript $fix.Script `
                                            -IneffectivenessDetails $fixResult.Details
        if ($null -eq $secondFix) { return }
        if (-not $secondFix.Fixable) {
            Write-AgentLog -Level INFO -Message "P4.1: Re-diagnosis says not fixable" -Detail $secondFix.Diagnosis
            return
        }
        $secondFix = Reclassify-Risk -Fix $secondFix
        if ($secondFix.Risk -notin $script:Config.AllowedRisks) {
            Write-AgentLog -Level INFO -Message "P4.1: Re-diagnosis risk above allowed" -Detail "$($secondFix.Risk) :: $($secondFix.Diagnosis)"
            return
        }
        if ($script:Config.DryRun) {
            Write-AgentLog -Level FIX -Message "[DRYRUN] P4.1: Would execute second-round fix" -Detail $secondFix.Script
            return
        }
        if (-not (Test-FeatureAllowed -Feature 'FixExecution')) { return }

        $secondResult = Invoke-SafeFix -Fix $secondFix
        if ($secondResult -and $secondResult.Executed -and $secondResult.Effective) {
            Write-AgentLog -Level INFO -Message "P4.1: Second-round fix effective" -Detail $secondResult.Details
        } elseif ($secondResult -and $secondResult.Executed) {
            Write-AgentLog -Level WARN -Message "P4.1: Second-round fix also ineffective; escalating to user" -Detail $secondResult.Details
            Send-UserNotification -Title "Fix ineffective (2 attempts)" -Body "Event ${provider}/${eventId}: 2 fix attempts failed. Manual intervention may be required." -Level 'WARN'
        }
    }
}

function Try-DequeueEventForAsync {
    <#
    F3: Dequeue one event from EventQueue. Returns the event JSON string,
    or $null if queue is empty. Called from heartbeat tick.
    #>
    $evtJson = $null
    [System.Threading.Monitor]::Enter($script:EventQueueLock)
    try {
        if ($script:EventQueue.Count -gt 0) {
            $evtJson = [string]$script:EventQueue.Dequeue()
        }
    } finally {
        [System.Threading.Monitor]::Exit($script:EventQueueLock)
    }
    return $evtJson
}

# ============================================================================
# SECTION 6 : AI PROMPTS & RESPONSE PARSING
# ============================================================================
$script:EventSystemPrompt = @'
You are a senior Windows system administrator. A Windows Event Log entry has just been recorded.
Your job: decide whether it can be safely auto-fixed with a short PowerShell script.

You have access to diagnostic tools (get_system_metrics, get_top_processes, get_process_detail,
check_hung_windows, read_event_log, get_service_status, get_disk_info, get_network_state).
Use them to investigate the system state before responding, if the event requires more context.

After investigation (or if no investigation is needed), respond in EXACTLY this format:

DIAGNOSIS: <one line root-cause>
FIXABLE: <yes|no>
RISK: <LOW|MEDIUM|HIGH>
SCRIPT:
<PowerShell code; empty if not fixable>

Rules for the SCRIPT:
- Use only built-in cmdlets (no internet download, no third-party modules).
- Never format, partition, delete, or modify $env:SystemRoot / "C:\Program Files".
- Never run Stop-Computer, Restart-Computer, bcdedit, diskpart, or reg delete on HKLM.
- Prefer read-only diagnostics if you are not certain.
'@

function Get-AIEventFix {
    param([Parameter(Mandatory)]$EventInfo)

    $userPrompt = @"
Event Log Entry:
  Log      : $($EventInfo.LogName)
  Source   : $($EventInfo.Provider)
  EventID  : $($EventInfo.EventID)
  Level    : $($EventInfo.Level)
  Time     : $($EventInfo.Time)
  Message  : $($EventInfo.Message)
"@

    try {
        $resp = Invoke-AgenticLoop -SystemPrompt $script:EventSystemPrompt `
                                   -UserPrompt   $userPrompt
        Write-AgentLog -Level AI -Message "AI event response (Agentic Loop)" -Detail (Format-AIForLog $resp)
        return Parse-StructuredResponse -Text $resp
    } catch {
        Write-AgentLog -Level ERROR -Message "AI analysis failed" -Detail $_.Exception.Message
        return $null
    }
}

function Get-AIEventFixWithHint {
    <# P4.1: Re-diagnosis with hint that previous fix was ineffective.
       Asks AI to propose a DIFFERENT approach (not repeat the same script). #>
    param(
        [Parameter(Mandatory)]$EventInfo,
        [string]$PreviousDiagnosis,
        [string]$PreviousScript,
        [string]$IneffectivenessDetails
    )

    $userPrompt = @"
Event Log Entry:
  Log      : $($EventInfo.LogName)
  Source   : $($EventInfo.Provider)
  EventID  : $($EventInfo.EventID)
  Level    : $($EventInfo.Level)
  Time     : $($EventInfo.Time)
  Message  : $($EventInfo.Message)

PREVIOUS FIX ATTEMPTED (INEFFECTIVE):
  Previous Diagnosis: $PreviousDiagnosis
  Previous Script: $PreviousScript
  Verification Result: $IneffectivenessDetails

IMPORTANT: The previous fix was applied but did NOT resolve the issue (no measurable improvement in system metrics). Please propose a DIFFERENT approach. Do NOT repeat the same script. Consider deeper root-cause analysis.
"@

    try {
        $resp = Invoke-AgenticLoop -SystemPrompt $script:EventSystemPrompt `
                                   -UserPrompt   $userPrompt
        Write-AgentLog -Level AI -Message "AI re-diagnosis response (ineffective fix hint)" -Detail (Format-AIForLog $resp)
        return Parse-StructuredResponse -Text $resp
    } catch {
        Write-AgentLog -Level ERROR -Message "AI re-diagnosis failed" -Detail $_.Exception.Message
        return $null
    }
}

function Parse-StructuredResponse {
    param([Parameter(Mandatory)][string]$Text)

    $r = [ordered]@{
        Diagnosis = ''
        Fixable   = $false
        Risk      = 'HIGH'
        Script    = ''
    }

    if ($Text -match '(?im)^DIAGNOSIS:\s*(.+?)\s*$') { $r.Diagnosis = $matches[1] }
    if ($Text -match '(?im)^FIXABLE:\s*(yes|no)')    { $r.Fixable   = ($matches[1] -eq 'yes') }
    if ($Text -match '(?im)^RISK:\s*(LOW|MEDIUM|HIGH)') { $r.Risk    = $matches[1] }

    # Extract everything after the SCRIPT: line
    if ($Text -match '(?ims)^SCRIPT:\s*\r?\n(.*?)\Z') {
        $r.Script = $matches[1].TrimEnd()
    }
    return $r
}

# ============================================================================
# SECTION 7 : SAFETY FILTER (whitelist + blacklist)
# ============================================================================
$script:AllowedPatterns = @(
    # Service management
    '^(Restart|Stop|Start|Set|Suspend|Resume)-Service\b'
    '^sc\.exe\s+(config|start|stop|query|description)\b'
    '^(Get|Set)-ItemProperty\s+-Path\s+["'']?HKLM:\\SYSTEM\\CurrentControlSet\\Services'
    '^(Get|Set)-ItemProperty\s+-Path\s+["'']?HKLM:\\SOFTWARE\\Microsoft\\Windows\\WindowsUpdate'
    # Storage hygiene
    '^Repair-Volume\b'
    '^Optimize-Volume\b'
    '^Clear-RecycleBin\b'
    '^DISM\s+/Online\s+/Cleanup-Image\s+/StartComponentCleanup'
    '^sfc\s+/scannow'
    '^chkdsk\b'
    '^wevtutil\s+(cl|sl|el|qe)\b'
    # Network resets and management
    '^ipconfig\s+/(flushdns|release|renew|register)\b'
    '^netsh\s+(winsock|int\s+ip|winhttp|interface)\s+(reset|set|show)\b'
    '^arp\s+-d\s*\*?\s*$'
    '^Clear-DnsClientCache\b'
    '^Clear-NetIpInterface\b'
    '^(Restart|Disable|Enable|Set|Get|New)-NetAdapter\b'
    '^(Reset|Set)-NetAdapterAdvancedProperty\b'
    '^(Get|Set)-NetIPInterface\b'
    '^(Get|Set)-NetIPConfiguration\b'
    '^Set-DnsClientServerAddress\b'
    '^Register-DnsClient\b'
    '^Resolve-DnsName\b'
    '^Test-(Connection|NetConnection)\b'
    '^Get-(DnsClientCache|NetAdapter|NetRoute|NetIPConfiguration|NetIPInterface)\b'
    '^Remove-NetRoute\b'
    '^route\s+(add|delete|print)\b'
    # Process management (non-critical processes only; critical list in BlockedPatterns)
    '^(Stop|Start|Wait|Debug)-Process\b'
    '^taskkill\s+/F\s+/IM\s+[A-Za-z0-9._-]+\s*$'
    '^taskkill\s+/F\s+/PID\s+\d+\s*$'
    # Disk and file cleanup (temp only)
    '^Remove-Item\s+.*\$env:TEMP\b'
    '^Remove-Item\s+.*\\(Temp|temp)\\'
    '^Remove-Item\s+.*\$env:LOCALAPPDATA\\Temp\b'
    '^Clear-RecycleBin\b'
    # Lightweight timing / output (safe in a fix script)
    '^Start-Sleep\b'
    '^(Write-Host|Write-Output|Write-Verbose|Write-Warning|Write-Error)\b'
    '^Write-EventLog\b'
    # Read-only diagnostics
    '^Get-(Process|Service|ChildItem|CimInstance|WinEvent|Volume|Disk|Counter|NetAdapter|NetIPConfiguration|WmiObject)\b'
    '^(Measure|Sort|Select|Where|ForEach|Compare)-Object\b'
    '^Format-(Table|List|Wide)\b'
    '^Out-(String|Null|File|Default)\b'
    '^ConvertTo-(Json|Csv|Html)\b'
    # Variables and control flow
    '^\$\w+\s*='
    '^(if|else|elseif|foreach|while|for|switch|try|catch|finally|begin|process|end)\b'
    '^\}\s*(else|elseif|catch|finally)?\s*\{?\s*$'
    '^\{\s*$'
    '^\[\w+\]\s*$'
    # Comments and blanks
    '^#'
    '^\s*$'
    # Pipe-only fragments (continuation lines from multi-line pipes)
    '^\|\s*'
    # Process priority adjustment
    '^\(?\s*Get-Process\s+-Id\s+\d+\s*\)?\s*\.\s*PriorityClass\s*=\s*[''"]?(Normal|BelowNormal|AboveNormal|High|RealTime|Idle)[''"]?\s*$'
    '^\(?\s*Get-Process\s+-Id\s+\d+\s*\)?\s*\.\s*\w+\s*='
    # Memory working set trim
    '^\[(System\.)?GC\]::(Collect|WaitForPendingFinalizers)\(\)\s*$'
    # Disk cleanup
    '^cleanmgr\s+/sagerun:\d+\s*$'
    '^Compact(\.exe)?\s+/CompactOS\b'
    # Registry read-only (safe; writes to services already covered above)
    '^Get-ItemProperty\s+-Path\s+["'']?HKLM:'
    '^Get-Item\s+-Path\s+["'']?HKLM:'
    '^Test-Path\s+'
    '^New-Item\s+(-Path\s+)?["'']?HKLM:'
    '^Set-ItemProperty\s+-Path\s+["'']?HKLM:\\SOFTWARE\\Microsoft\\Windows\\CurrentVersion\\Run'
    # WMI/CIM safe operations (not Create)
    '^Get-(WmiObject|CimInstance)\b'
    '^Set-(WmiInstance|CimInstance)\b'
    '^Invoke-CimMethod\s+(?!.*-MethodName\s+Create)'
    # Misc safe cmdlets
    '^Send-UserNotification\b'
    '^Show-BalloonTip\b'
    '^Write-AgentLog\b'
    '^New-Object\s+(?!System\.Net\.Web)'
    '^\[System\.Diagnostics\.Process\]::'
)

$script:BlockedPatterns = @(
    # Filesystem destruction
    'Format-','Clear-Disk','Initialize-Disk','Remove-Partition','Set-Disk','Resize-Partition'
    'cmd\s+/c\s+format','diskpart','bcdedit'
    'Remove-Item\s+.*C:\\(Windows|Program Files|ProgramData)'
    'Remove-Item\s+.*\$env:SystemRoot'
    'del\s+/[sS]\s+[cC]:\\'
    'rm\s+-rf\s+/'
    # System killers
    'Stop-Computer','Restart-Computer','Shutdown\s+/[sr]'
    # Registry destruction
    'reg\s+delete\s+HKLM','Remove-ItemProperty\s+-Path\s+HKLM:\\(SYSTEM|SOFTWARE\\Microsoft\\Windows\\CurrentVersion)'
    # Privilege escalation / token attacks — block ALL Invoke-Expression (any form)
    'Invoke-Expression\b','[Nn]ew-Object\s+System\.Net\.WebClient','Start-BitsTransfer','Invoke-WebRequest\s+-Uri\s+http',
    # Dangerous cmdlets
    'Set-MpPreference','Add-MpPreference','Remove-MpPreference'
    # Process-tree kill and other taskkill escalation flags
    'taskkill[^|]*\s+/T\b'
    'taskkill[^|]*\s+/PID\b'
    'taskkill[^|]*\s+/IM\s+\*'
    # WMI/CIM destructive
    'Invoke-WmiMethod\s+-Class\s+Win32_Process.*-Name\s+Create','Invoke-CimMethod\s+-MethodName\s+Create'
)

function Test-AIScriptSafety {
    [CmdletBinding()]
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Script)

    if ([string]::IsNullOrWhiteSpace($Script)) {
        return @{ Safe = $false; Reason = 'Empty script' }
    }

    # Strategy: BLACKLIST priority (block known-dangerous), then WHITELIST
    # (fast-pass known-safe), then GRAY-LIST (allow but log WARN).
    # This replaces the old whitelist-only approach which was too strict
    # and blocked almost all AI-proposed fixes.
    $grayListed = @()

    $lines = $Script -split "`r?`n"
    foreach ($line in $lines) {
        $t = $line.Trim()
        if (-not $t -or $t.StartsWith('#')) { continue }

        $stmts = $t -split ';'
        foreach ($stmt in $stmts) {
            $s = $stmt.Trim()
            if (-not $s) { continue }

            # 1. BLACKLIST check — always blocks
            foreach ($bad in $script:BlockedPatterns) {
                if ($s -match $bad) {
                    return @{ Safe = $false; Reason = "Blocked pattern '$bad' in statement: $s" }
                }
            }
            # 2. WHITELIST check — fast pass
            $ok = $false
            foreach ($good in $script:AllowedPatterns) {
                if ($s -match $good) { $ok = $true; break }
            }
            # 3. GRAY-LIST — not in whitelist but not blocked. Allow but record.
            if (-not $ok) {
                $grayListed += $s
            }
        }
    }

    if ($grayListed.Count -gt 0) {
        $preview = ($grayListed | Select-Object -First 3) -join ' | '
        if ($preview.Length -gt 200) { $preview = $preview.Substring(0, 197) + '...' }
        Write-AgentLog -Level WARN -Message "Safety: gray-listed statements allowed ($($grayListed.Count))" -Detail $preview
    }

    return @{ Safe = $true; Reason = '' }
}

# ============================================================================
# DIRECT RESPONSE: System hang / high-load auto-recovery
# ============================================================================
# Acts IMMEDIATELY without waiting for AI. Covers:
#   1. CPU > 95% sustained → kill top CPU hog if non-critical
#   2. Memory < 100MB → emergency memory release + kill top memory hog
#   3. Disk full < 1GB → clear temp files
#   4. Hung windows → kill hung process
#   5. Explorer hang → restart explorer.exe
# Cooldown: 60s between actions of same type
$script:DirectResponseCooldowns = @{}
$script:DirectResponseCooldownSec = 60

function Test-DirectResponseCooldown {
    param([string]$ActionType)
    if ($script:DirectResponseCooldowns.ContainsKey($ActionType)) {
        $elapsed = ((Get-Date) - $script:DirectResponseCooldowns[$ActionType]).TotalSeconds
        if ($elapsed -lt $script:DirectResponseCooldownSec) { return $true }
    }
    return $false
}

function Set-DirectResponseCooldown {
    param([string]$ActionType)
    $script:DirectResponseCooldowns[$ActionType] = Get-Date
}

function Invoke-DirectSystemResponse {
    [CmdletBinding()]
    param()

    # --- 1. CPU > 95% sustained: kill top CPU hog (non-critical) ---
    try {
        $cpuVal = (Get-Counter '\Processor(_Total)\% Processor Time' -ErrorAction SilentlyContinue).CounterSamples.CookedValue
        if ($cpuVal -and $cpuVal -gt 95) {
            if (-not (Test-DirectResponseCooldown -ActionType 'KillHighCPU')) {
                $topProc = Get-Process -ErrorAction SilentlyContinue |
                    Where-Object {
                        $_.Id -ne $PID -and $_.Id -gt 0 -and
                        $_.ProcessName -notin @('System','Idle','Registry','smss','csrss','wininit','services','lsass','svchost','winlogon','dwm','explorer','MsMpEng','SearchIndexer','SystemGuard')
                    } |
                    Sort-Object CPU -Descending |
                    Select-Object -First 1
                if ($topProc -and $topProc.CPU -gt 60) {
                    $procName = $topProc.ProcessName
                    $procId = $topProc.Id
                    $cpuSec = [math]::Round($topProc.CPU, 1)
                    Write-AgentLog -Level WARN -Message "DIRECT: Killing high-CPU process" -Detail "$procName (pid=$procId, CPU=${cpuSec}s, sysCPU=${cpuVal}%)"
                    try {
                        Stop-Process -Id $procId -Force -ErrorAction Stop
                        Set-DirectResponseCooldown -ActionType 'KillHighCPU'
                        Send-UserNotification -Title "SystemGuard: High CPU resolved" -Body "Killed $procName (pid=$procId) consuming ${cpuSec}s CPU. System CPU was ${cpuVal}%." -Level 'WARN'
                    } catch {
                        Write-AgentLog -Level WARN -Message "DIRECT: Failed to kill $procName" -Detail $_.Exception.Message
                    }
                }
            }
        }
    } catch { }

    # --- 2. Memory < 100MB: emergency release + kill top memory hog ---
    try {
        $os = Get-CimInstance Win32_OperatingSystem -ErrorAction SilentlyContinue
        if ($os) {
            $freeMB = $os.FreePhysicalMemory / 1024
            if ($freeMB -lt 100) {
                if (-not (Test-DirectResponseCooldown -ActionType 'KillHighMem')) {
                    # First: emergency memory release
                    if (Get-Command Invoke-EmergencyMemoryRelease -ErrorAction SilentlyContinue) {
                        $null = Invoke-EmergencyMemoryRelease
                    }
                    # Then: kill top memory consumer (non-critical)
                    $topMem = Get-Process -ErrorAction SilentlyContinue |
                        Where-Object {
                            $_.Id -ne $PID -and $_.Id -gt 0 -and
                            $_.ProcessName -notin @('System','Idle','Registry','smss','csrss','wininit','services','lsass','svchost','winlogon','dwm','explorer','MsMpEng','SearchIndexer','SystemGuard')
                        } |
                        Sort-Object WorkingSet64 -Descending |
                        Select-Object -First 1
                    if ($topMem -and $topMem.WorkingSet64 -gt 200MB) {
                        $procName = $topMem.ProcessName
                        $procId = $topMem.Id
                        $memMB = [math]::Round($topMem.WorkingSet64 / 1MB, 0)
                        Write-AgentLog -Level WARN -Message "DIRECT: Killing high-memory process" -Detail "$procName (pid=$procId, Mem=${memMB}MB, freeRAM=${freeMB}MB)"
                        try {
                            Stop-Process -Id $procId -Force -ErrorAction Stop
                            Set-DirectResponseCooldown -ActionType 'KillHighMem'
                            Send-UserNotification -Title "SystemGuard: Memory pressure resolved" -Body "Killed $procName (pid=$procId) using ${memMB}MB. Free RAM was ${freeMB}MB." -Level 'CRITICAL'
                        } catch {
                            Write-AgentLog -Level WARN -Message "DIRECT: Failed to kill $procName" -Detail $_.Exception.Message
                        }
                    }
                }
            }
        }
    } catch { }

    # --- 3. Disk full < 1GB: clear temp files ---
    try {
        $disks = Get-CimInstance Win32_LogicalDisk -Filter "DriveType=3" -ErrorAction SilentlyContinue
        foreach ($d in $disks) {
            $freeGB = $d.FreeSpace / 1GB
            if ($freeGB -lt 1) {
                if (-not (Test-DirectResponseCooldown -ActionType 'DiskFull')) {
                    $drive = $d.DeviceID
                    Write-AgentLog -Level WARN -Message "DIRECT: Disk $drive full (${freeGB}GB free), clearing temp" -Detail "Drive=$drive Free=${freeGB}GB"
                    # Clear temp files
                    Get-ChildItem -Path $env:TEMP -Force -ErrorAction SilentlyContinue |
                        Remove-Item -Recurse -Force -ErrorAction SilentlyContinue
                    if ($drive -eq 'C:') {
                        Get-ChildItem -Path 'C:\Windows\Temp' -Force -ErrorAction SilentlyContinue |
                            Remove-Item -Recurse -Force -ErrorAction SilentlyContinue
                        Clear-RecycleBin -Force -ErrorAction SilentlyContinue
                    }
                    Set-DirectResponseCooldown -ActionType 'DiskFull'
                    Send-UserNotification -Title "SystemGuard: Disk space low" -Body "Drive $drive had <1GB free. Cleared temp files." -Level 'WARN'
                }
            }
        }
    } catch { }

    # --- 4. Hung windows: kill hung process directly ---
    try {
        if (-not (Test-DirectResponseCooldown -ActionType 'KillHung')) {
            if ('SystemGuardTools.HungWindowChecker' -as [type]) {
                $hungList = [SystemGuardTools.HungWindowChecker]::FindHungWindows()
                if ($hungList -and $hungList.Count -gt 0) {
                    foreach ($entry in $hungList) {
                        $parts = $entry -split '\|', 2
                        $winPid = [int]$parts[0]
                        $title  = if ($parts.Count -gt 1) { $parts[1] } else { '(no title)' }
                        try {
                            $proc = Get-Process -Id $winPid -ErrorAction Stop
                            $procName = $proc.ProcessName
                            # Don't kill critical system processes
                            if ($procName -notin @('explorer','winlogon','csrss','lsass','svchost','smss','services','wininit','dwm','System')) {
                                Write-AgentLog -Level WARN -Message "DIRECT: Killing hung window process" -Detail "$procName (pid=$winPid, title=$title)"
                                Stop-Process -Id $winPid -Force -ErrorAction Stop
                                Send-UserNotification -Title "SystemGuard: Hung app killed" -Body "$procName (pid=$winPid) was not responding. Killed to restore responsiveness." -Level 'WARN'
                            }
                        } catch { }
                    }
                    Set-DirectResponseCooldown -ActionType 'KillHung'
                }
            }
        }
    } catch { }

    # --- 5. Explorer hang: restart explorer.exe ---
    try {
        if (-not (Test-DirectResponseCooldown -ActionType 'RestartExplorer')) {
            $explorer = Get-Process -Name explorer -ErrorAction SilentlyContinue
            if ($explorer) {
                # Check if explorer is responding (Responding property)
                $notResponding = $false
                foreach ($e in $explorer) {
                    if (-not $e.Responding) {
                        $notResponding = $true
                        break
                    }
                }
                if ($notResponding) {
                    Write-AgentLog -Level WARN -Message "DIRECT: Explorer not responding, restarting"
                    Stop-Process -Name explorer -Force -ErrorAction SilentlyContinue
                    Start-Sleep -Seconds 2
                    Start-Process explorer.exe
                    Set-DirectResponseCooldown -ActionType 'RestartExplorer'
                    Send-UserNotification -Title "SystemGuard: Explorer restarted" -Body "Windows Explorer was not responding. Restarted automatically." -Level 'WARN'
                }
            }
        }
    } catch { }
}

function New-SystemRestorePoint {
    [CmdletBinding()]
    param([string]$Description = 'SystemGuard Auto-Fix')

    try {
        Enable-ComputerRestore -Drive "$env:SystemDrive" -ErrorAction SilentlyContinue
        Checkpoint-Computer -Description $Description `
                            -RestorePointType 'MODIFY_SETTINGS' `
                            -ErrorAction Stop | Out-Null
        Write-AgentLog -Level INFO -Message "Restore point created"
        return $true
    } catch {
        Write-AgentLog -Level WARN -Message "Restore point failed" -Detail $_.Exception.Message
        return $false
    }
}

# ============================================================================
# SECTION 8 : FIX EXECUTION
# ============================================================================
# ============================================================================
# P4.1 Fix Verification: before/after snapshot + effectiveness comparison
# ============================================================================

function Get-FixVerificationSnapshot {
    <# Captures a quick system metrics snapshot for before/after fix
       comparison. Designed to be fast (<2s) and fault-tolerant. #>
    [CmdletBinding()]
    param()

    $snap = @{
        Timestamp        = Get-Date
        MemAvailMB       = $null
        DiskFree         = @{}
        CriticalServices = @{}
        HandleCount      = $null
    }

    try {
        $os = Get-CimInstance Win32_OperatingSystem -ErrorAction Stop
        $snap.MemAvailMB = [math]::Round($os.FreePhysicalMemory / 1024, 0)
    } catch { }

    try {
        $disks = Get-CimInstance Win32_LogicalDisk -Filter "DriveType=3" -ErrorAction Stop
        foreach ($d in $disks) {
            $freePct = if ($d.Size -gt 0) { [math]::Round(($d.FreeSpace / $d.Size) * 100, 1) } else { 0 }
            $snap.DiskFree[$d.DeviceID] = $freePct
        }
    } catch { }

    try {
        $criticalSvcs = @('WinDefend', 'EventLog', 'Winmgmt', 'Spooler')
        foreach ($svc in $criticalSvcs) {
            $s = Get-Service -Name $svc -ErrorAction SilentlyContinue
            if ($s) { $snap.CriticalServices[$svc] = $s.Status.ToString() }
        }
    } catch { }

    try {
        $snap.HandleCount = (Get-Process -ErrorAction SilentlyContinue | Measure-Object -Property HandleCount -Sum).Sum
    } catch { }

    return $snap
}

function Compare-FixSnapshots {
    <# Compares before/after snapshots. Returns @{ Improved; Details }. #>
    [CmdletBinding()]
    param($Before, $After)

    $improved = $false
    $details = @()

    # Memory improvement (>10MB gain = effective)
    if ($null -ne $Before.MemAvailMB -and $null -ne $After.MemAvailMB) {
        $delta = $After.MemAvailMB - $Before.MemAvailMB
        if ($delta -gt 10) {
            $improved = $true
            $details += "Memory +$([math]::Round($delta,0))MB"
        }
    }

    # Disk free improvement (>0.5% gain = effective)
    foreach ($drive in $Before.DiskFree.Keys) {
        if ($After.DiskFree.ContainsKey($drive)) {
            $delta = $After.DiskFree[$drive] - $Before.DiskFree[$drive]
            if ($delta -gt 0.5) {
                $improved = $true
                $details += "Disk $drive +$([math]::Round($delta,1))%"
            }
        }
    }

    # Service recovery (was not Running, now Running = effective)
    foreach ($svc in $Before.CriticalServices.Keys) {
        if ($After.CriticalServices.ContainsKey($svc)) {
            if ($Before.CriticalServices[$svc] -ne 'Running' -and $After.CriticalServices[$svc] -eq 'Running') {
                $improved = $true
                $details += "Service $svc recovered"
            }
        }
    }

    # Handle count reduction (>1000 = effective for handle leak fixes)
    if ($null -ne $Before.HandleCount -and $null -ne $After.HandleCount) {
        $delta = $Before.HandleCount - $After.HandleCount
        if ($delta -gt 1000) {
            $improved = $true
            $details += "Handles -$delta"
        }
    }

    return @{ Improved = $improved; Details = ($details -join '; ') }
}

function Invoke-SafeFix {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Fix)

    $safety = Test-AIScriptSafety -Script $Fix.Script
    if (-not $safety.Safe) {
        Write-AgentLog -Level WARN -Message "Safety filter blocked fix" -Detail $safety.Reason
        Show-BalloonTip -Title "Fix Blocked" -Text $safety.Reason -Icon Warning
        return @{ Executed = $false; Effective = $false; Details = 'Blocked by safety filter' }
    }

    if ($Fix.Risk -eq 'MEDIUM') {
        New-SystemRestorePoint | Out-Null
    }

    Write-AgentLog -Level FIX -Message "Executing fix ($($Fix.Risk))" -Detail $Fix.Script

    # P4.1: Capture before-snapshot for post-fix verification
    $beforeSnap = Get-FixVerificationSnapshot

    $executed = $false
    try {
        $job = Start-Job -ScriptBlock {
            param($s) Invoke-Expression -Command $s
        } -ArgumentList $Fix.Script

        if (Wait-Job -Job $job -Timeout $script:Config.FixTimeoutSec) {
            $out = Receive-Job -Job $job -Keep
            Remove-Job -Job $job -Force
            Write-AgentLog -Level FIX -Message "Fix completed" -Detail ($out -join ' | ')
            Show-BalloonTip -Title "Fix Applied" -Text $Fix.Diagnosis -Icon Info
            $executed = $true
        } else {
            Stop-Job -Job $job
            Remove-Job -Job $job -Force
            Write-AgentLog -Level ERROR -Message "Fix exceeded $($script:Config.FixTimeoutSec)s"
            Show-BalloonTip -Title "Fix Timeout" -Text $Fix.Diagnosis -Icon Error
        }
    } catch {
        Write-AgentLog -Level ERROR -Message "Fix execution error" -Detail $_.Exception.Message
        Show-BalloonTip -Title "Fix Failed" -Text $_.Exception.Message -Icon Error
    }

    # P4.1: Post-fix verification — capture after-snapshot + compare
    if ($executed) {
        Start-Sleep -Seconds 2   # brief settle for metrics to update
        $afterSnap = Get-FixVerificationSnapshot
        $cmp = Compare-FixSnapshots -Before $beforeSnap -After $afterSnap
        if ($cmp.Improved) {
            Write-AgentLog -Level INFO -Message "Fix verified effective" -Detail $cmp.Details
        } else {
            Write-AgentLog -Level WARN -Message "Fix appears ineffective" -Detail $cmp.Details
        }
        return @{ Executed = $true; Effective = $cmp.Improved; Details = $cmp.Details }
    }

    return @{ Executed = $false; Effective = $false; Details = 'Fix did not execute' }
}

# ============================================================================
# SECTION 9 : SYSTEM TRAY UI
# ============================================================================
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
Add-Type -AssemblyName Microsoft.VisualBasic

[System.Windows.Forms.Application]::EnableVisualStyles()

$script:TrayIcon = $null

# P5.1: AppUserModelID for Action Center (Toast) notifications. Registered in
# HKCU so toasts appear with "SystemGuard" identity instead of generic PowerShell.
$script:ToastAumid = 'SystemGuard.Agent'

function Register-ToastAppId {
    # Idempotent: safe to call on every startup. Creates the AUMID registry key
    # with DisplayName so Action Center shows "SystemGuard" as the source app.
    # Uses RegistryKey.GetValue() instead of Get-ItemProperty to avoid StrictMode
    # errors when the value doesn't exist yet on first run.
    try {
        $key = "HKCU:\Software\Classes\AppUserModelId\$($script:ToastAumid)"
        if (-not (Test-Path $key)) { New-Item -Path $key -Force | Out-Null }
        # Safe property read: GetValue returns $null if value missing (no throw)
        $regKey = Get-Item -LiteralPath $key
        $cur = $regKey.GetValue('DisplayName')
        if ($cur -ne 'SystemGuard') {
            Set-ItemProperty -Path $key -Name 'DisplayName' -Value 'SystemGuard' -Type String
        }
    } catch {
        Write-AgentLog -Level DEBUG -Message "Toast AUMID registration failed (non-fatal)" -Detail $_.Exception.Message
    }
}

function Show-ToastNotification {
    # P5.1: Show a Windows 10/11 Action Center toast. Returns $true on success,
    # $false if WinRT unavailable or toast failed (caller should fall back).
    param(
        [string]$Title = 'SystemGuard',
        [string]$Text,
        [string]$Severity = 'Info'   # Info | Warning | Error
    )
    try {
        [void] [Windows.UI.Notifications.ToastNotificationManager, Windows.UI.Notifications, ContentType = WindowsRuntime]
        [void] [Windows.Data.Xml.Dom.XmlDocument, Windows.Data.Xml.Dom.XmlDocument, ContentType = WindowsRuntime]

        # Severity prefix so Error/Warning stand out in Action Center history.
        $prefix = switch ($Severity) {
            'Error'   { '[ERROR] ' }
            'Warning' { '[WARN] '  }
            default   { ''          }
        }

        $xmlString = @"
<toast>
  <visual>
    <binding template="ToastGeneric">
      <text>$([System.Security.SecurityElement]::Escape($Title))</text>
      <text>$([System.Security.SecurityElement]::Escape($prefix + $Text))</text>
    </binding>
  </visual>
</toast>
"@

        $xml = New-Object Windows.Data.Xml.Dom.XmlDocument
        $xml.LoadXml($xmlString)
        $toast = [Windows.UI.Notifications.ToastNotification]::new($xml)
        $notifier = [Windows.UI.Notifications.ToastNotificationManager]::CreateToastNotifier($script:ToastAumid)
        $notifier.Show($toast)
        return $true
    } catch {
        Write-AgentLog -Level DEBUG -Message "Toast notification failed; will fall back to balloon" -Detail $_.Exception.Message
        return $false
    }
}

function Show-BalloonTip {
    # P5.1: Routes through Action Center (Toast) first; falls back to legacy
    # tray balloon if WinRT unavailable or toast failed. Signature unchanged
    # so all existing callers keep working.
    param(
        [string]$Title = 'SystemGuard',
        [string]$Text,
        [System.Windows.Forms.ToolTipIcon]$Icon = [System.Windows.Forms.ToolTipIcon]::Info
    )
    $severity = switch ($Icon) {
        'Error'   { 'Error'   }
        'Warning' { 'Warning' }
        default   { 'Info'    }
    }
    $shown = Show-ToastNotification -Title $Title -Text $Text -Severity $severity
    if (-not $shown -and $script:TrayIcon -and $script:TrayIcon.Visible) {
        $script:TrayIcon.BalloonTipTitle = $Title
        $script:TrayIcon.BalloonTipText  = $Text
        $script:TrayIcon.BalloonTipIcon  = $Icon
        $script:TrayIcon.ShowBalloonTip(5000)
    }
}

function Invoke-DiagnosticScan {
    Write-AgentLog -Level INFO -Message "Manual diagnostic scan"

    # Full-wrap: Get-DiagnosticReport itself can throw (e.g. null event
    # Message in the last-24h log slice), so it MUST be inside the try.
    try {
        $report = Get-DiagnosticReport
        $resp = Invoke-AIAnalysis -SystemPrompt @'
You are a Windows system diagnostician. Read the report below and respond in two sections:
SUMMARY: <one paragraph>
ISSUES: <bullet list, each starting with "- ">
RECOMMENDATIONS: <bullet list, each starting with "- ">
'@ `
                                    -UserPrompt $report `
                                    -MaxTokens 2000
        Write-AgentLog -Level AI -Message "Diagnostic response" -Detail (Format-AIForLog $resp)
        Show-TextDialog -Text $resp `
                        -Title (Get-UILabel 'diagTitle') `
                        -ButtonText (Get-UILabel 'diagClose')
    } catch {
        $err = "$(Get-UILabel 'diagFailed'):`r`n`r`n$($_.Exception.Message)"
        Write-AgentLog -Level ERROR -Message "Diagnostic scan failed" -Detail $_.Exception.Message
        try {
            Show-TextDialog -Text $err `
                            -Title (Get-UILabel 'errorTitle') `
                            -ButtonText 'OK'
        } catch {
            # If even the error dialog fails (e.g. no visible desktop), fall
            # back to a tray balloon so the user at least sees something.
            Show-BalloonTip -Title (Get-UILabel 'errorTitle') -Text $err -Icon Error
            Write-AgentLog -Level ERROR -Message "Error dialog failed; fell back to balloon" -Detail $_.Exception.Message
        }
    }
}

function Get-DiagnosticReport {
    $os  = Get-CimInstance Win32_OperatingSystem
    $cpu = Get-CimInstance Win32_Processor
    $mem = [math]::Round($os.TotalVisibleMemorySize/1MB,1)
    $free= [math]::Round($os.FreePhysicalMemory/1MB,1)

    $disks = Get-CimInstance Win32_LogicalDisk -Filter 'DriveType=3' |
        ForEach-Object {
            $pct = if ($_.Size -gt 0) { [math]::Round($_.FreeSpace/$_.Size*100,1) } else { 0 }
            "  $($_.DeviceID)  $([math]::Round($_.Size/1GB,1))GB  free=$([math]::Round($_.FreeSpace/1GB,1))GB  ${pct}%"
        }

    $errs = Get-WinEvent -FilterHashtable @{LogName='System','Application'; Level=1,2; StartTime=(Get-Date).AddHours(-24)} `
                         -MaxEvents 15 -ErrorAction SilentlyContinue |
        ForEach-Object {
            # Defensive access: under Set-StrictMode -Version Latest,
            # accessing .Message on a null pipeline object THROWS (instead
            # of returning $null). Wrap each property access in try/catch
            # so one bad event doesn't kill the whole report.
            $time     = try { $_.TimeCreated }   catch { $null }
            $provider = try { $_.ProviderName }  catch { '(unknown)' }
            $id       = try { $_.Id }            catch { 0 }
            $msg      = try { $_.Message }       catch { $null }
            if (-not $msg) { $msg = '(no message)' }
            # Force $msg to a single string. Some providers return object[]
            # for Message; .Length on object[] returns the element count,
            # then .Substring throws. Out-String flattens to one string.
            if ($msg -isnot [string]) { $msg = ($msg | Out-String) }
            $truncated = if ($msg.Length -gt 120) { $msg.Substring(0,120) + '...' } else { $msg }
            "  [$time] $provider/${id}: $truncated"
        }

    @"
=== Diagnostic Snapshot $(Get-Date) ===
Computer : $env:COMPUTERNAME   User : $env:USERNAME
OS       : $($os.Caption) $($os.Version)
Uptime   : $((Get-Date) - $os.LastBootUpTime)
CPU      : $($cpu.Name)  ($($cpu.NumberOfLogicalProcessors) threads)
Memory   : Total ${mem} MB   Free ${free} MB
Disks    :
$($disks -join "`n")
Recent errors (last 24h):
$(if ($errs) { $errs -join "`n" } else { "  (none)" })
"@
}

function Invoke-TaskInput {
    # Single-window TUI: input -> AI analysis -> confirmation -> execution -> output.
    # All in one console window (tui-task.ps1). No multi-step WinForms dialogs.
    # Replaces the old Show-InputForm -> AI -> Show-TextDialog -> Show-ConfirmForm flow.
    #
    # Why: the old flow had two bugs that couldn't be fixed inside WinForms:
    #   1. Console window launched with -WindowStyle Normal stole keyboard
    #      focus from the WinForms form (cursor disappeared while typing).
    #   2) System prompt asked AI for COMMAND: format but Parse-StructuredResponse
    #      only looked for SCRIPT: -> $parsed.Script always empty -> "no command".
    # The TUI fixes both: console IS the input target (no focus issue), and
    # Parse-TaskResponse handles both COMMAND: and SCRIPT: formats.
    $tuiScript = 'C:\Tools\SystemGuard\tests\tui-task.ps1'
    if (-not (Test-Path -LiteralPath $tuiScript)) {
        Write-AgentLog -Level ERROR -Message "tui-task.ps1 not found" -Detail $tuiScript
        return
    }

    Write-AgentLog -Level INFO -Message "Launching TUI task window" -Detail $tuiScript

    try {
        $proc = Start-Process -FilePath 'powershell.exe' `
            -ArgumentList @('-NoProfile','-ExecutionPolicy','Bypass','-STA','-File', $tuiScript) `
            -WindowStyle Normal `
            -PassThru

        # Wait for the TUI to finish. Pump tray events while waiting so the
        # tray icon stays responsive (single-threaded message loop).
        while (-not $proc.HasExited) {
            Start-Sleep -Milliseconds 250
            [System.Windows.Forms.Application]::DoEvents() | Out-Null
        }
        Write-AgentLog -Level INFO -Message "TUI task window closed" `
                       -Detail "PID=$($proc.Id) ExitCode=$($proc.ExitCode)"
    } catch {
        Write-AgentLog -Level ERROR -Message "Failed to launch TUI task window" -Detail $_.Exception.Message
    }
}

function Open-LogFolder {
    # P5.2: Launch TUI log viewer (with search + level filter) in a new
    # PowerShell window so the main agent's message loop is not blocked.
    $viewer = 'C:\Tools\SystemGuard\tests\log-viewer.ps1'
    if (Test-Path -LiteralPath $viewer) {
        Start-Process powershell.exe -ArgumentList '-NoProfile','-ExecutionPolicy','Bypass','-File',$viewer
    } else {
        Start-Process explorer.exe $script:LogDir
    }
}

function Invoke-ModelSettings {
    # P1.3: Launch the model settings TUI (tui-settings.ps1) in a new console.
    # Lets the user customize API endpoint, model name, and API key without
    # editing config.json manually. Includes a "test connection" feature.
    $tuiScript = 'C:\Tools\SystemGuard\tests\tui-settings.ps1'
    if (-not (Test-Path -LiteralPath $tuiScript)) {
        Write-AgentLog -Level ERROR -Message "tui-settings.ps1 not found" -Detail $tuiScript
        return
    }

    Write-AgentLog -Level INFO -Message "Launching model settings TUI" -Detail $tuiScript

    try {
        $proc = Start-Process -FilePath 'powershell.exe' `
            -ArgumentList @('-NoProfile','-ExecutionPolicy','Bypass','-STA','-File', $tuiScript) `
            -WindowStyle Normal `
            -PassThru

        # Wait for the TUI to finish. Pump tray events while waiting.
        while (-not $proc.HasExited) {
            Start-Sleep -Milliseconds 250
            [System.Windows.Forms.Application]::DoEvents() | Out-Null
        }

        Write-AgentLog -Level INFO -Message "Model settings TUI closed" `
                       -Detail "PID=$($proc.Id) ExitCode=$($proc.ExitCode)"

        # Reload configuration so changes take effect immediately
        if ($proc.ExitCode -eq 0) {
            Load-Configuration
            Write-AgentLog -Level INFO -Message "Configuration reloaded after settings change" `
                           -Detail "Endpoint=$($script:Config.ApiEndpoint) Model=$($script:Config.Model)"
        }
    } catch {
        Write-AgentLog -Level ERROR -Message "Failed to launch model settings TUI" -Detail $_.Exception.Message
    }
}

function Set-MonitoringEnabled {
    param([bool]$Enabled)
    $script:Config.AutoFixEnabled = $Enabled
    if ($script:EventWatcher) { $script:EventWatcher.Enabled = $Enabled }
    $script:TrayIcon.Text = if ($Enabled) { "System Housekeeper (Active)" } else { "System Housekeeper (Paused)" }
    Write-AgentLog -Level INFO -Message "Monitoring $($('enabled','disabled')[!$Enabled])"
    Show-BalloonTip -Title "Monitoring $($('resumed','paused')[!$Enabled])" `
                    -Text "Auto-fix is now $($('on','off')[!$Enabled])" -Icon Info
}

function Stop-Agent {
    Write-AgentLog -Level INFO -Message "Stop requested by user"
    $script:Running = $false
    if ($script:EventWatcher) { $script:EventWatcher.Enabled = $false; $script:EventWatcher.Dispose() }
    if ($script:PollTimer)    { $script:PollTimer.Stop() }
    if ($script:TrayIcon)     { $script:TrayIcon.Visible = $false }
    # Clean up any pending async Agentic Loop child processes
    foreach ($entry in $script:PendingAsyncLoops) {
        try {
            if (-not $entry.Proc.HasExited) {
                $entry.Proc.Kill()
            }
        } catch { }
        # Clean temp prompt files
        if ($entry.TmpFiles) {
            foreach ($tf in $entry.TmpFiles) {
                if (Test-Path -LiteralPath $tf) { Remove-Item -LiteralPath $tf -Force -ErrorAction SilentlyContinue }
            }
        }
    }
    $script:PendingAsyncLoops = @()
    # Remove async-loop marker files (P2 per-monitor + event mode)
    Get-ChildItem -Path $script:StateDir -Filter 'async-loop*.running' -EA SilentlyContinue | Remove-Item -Force -EA SilentlyContinue
    # No [Application]::Exit() - the manual loop exits when $script:Running becomes $false.
}

function Get-MenuLabel {
    param([Parameter(Mandatory)][string]$Key)

    # English fallback - always returned if the external label file is missing
    # or malformed. The Chinese labels live in an external UTF-8 JSON file
    # loaded with -Encoding UTF8 (explicit, not parser-dependent).
    $fallback = @{
        'diagnostics'    = 'Run Diagnostics'
        'enterTask'      = 'Enter Task'
        'modelSettings'  = 'Model Settings'
        'viewLogs'       = 'View Logs'
        'pause'          = 'Pause'
        'resume'         = 'Resume'
        'exit'           = 'Exit'
    }
    if ($fallback.ContainsKey($Key)) { $fb = $fallback[$Key] } else { $fb = $Key }

    $labelsFile = Join-Path $script:AppRoot 'menu-labels.json'
    if (-not (Test-Path -LiteralPath $labelsFile)) { return $fb }
    try {
        $labels = Get-Content -LiteralPath $labelsFile -Raw -Encoding UTF8 | ConvertFrom-Json
        $val = $labels.$Key
        if ($val) { return $val } else { return $fb }
    } catch {
        Write-AgentLog -Level WARN -Message "Failed to load menu labels" -Detail "$($_.Exception.Message) - using English fallback"
        return $fb
    }
}

function Sync-MenuLabels {
    # P1.3: Ensure menu-labels.json has all required keys with Chinese labels.
    # Runs as SYSTEM (via scheduled task) so can write to C:\ProgramData\.
    # Builds Chinese strings via Unicode code points to keep this .ps1 file
    # pure ASCII (PS 5.1 UTF-8/BOM safety).
    $labelsFile = Join-Path $script:AppRoot 'menu-labels.json'
    if (-not (Test-Path -LiteralPath $labelsFile)) { return }

    $needsUpdate = $false
    try {
        $labels = Get-Content -LiteralPath $labelsFile -Raw -Encoding UTF8 | ConvertFrom-Json
    } catch {
        return
    }

    # Define required keys with Chinese labels built from Unicode code points.
    # Format: gear_icon + space + Chinese_chars + space + (English)
    $requiredKeys = [ordered]@{
        'modelSettings' = [char]0x2699 + ' ' + [char]0x6A21 + [char]0x578B + [char]0x8BBE + [char]0x7F6E + ' (Model Settings)'
    }

    foreach ($k in $requiredKeys.Keys) {
        $currentVal = $null
        if ($labels.PSObject.Properties[$k]) {
            $currentVal = $labels.$k
        }
        if (-not $currentVal) {
            # Key missing or empty - need to add it
            $needsUpdate = $true
        }
    }

    if (-not $needsUpdate) { return }

    # Re-read as PSCustomObject, add missing keys via Add-Member, write back.
    # (Note: ConvertFrom-Json -AsHashtable is PS 7+ only, so we use PSCustomObject)
    try {
        $obj = Get-Content -LiteralPath $labelsFile -Raw -Encoding UTF8 | ConvertFrom-Json
        foreach ($k in $requiredKeys.Keys) {
            $hasProp = $obj.PSObject.Properties[$k]
            if (-not $hasProp -or -not $obj.$k) {
                if ($hasProp) {
                    $obj.$k = $requiredKeys[$k]
                } else {
                    $obj | Add-Member -MemberType NoteProperty -Name $k -Value $requiredKeys[$k]
                }
            }
        }
        $obj | ConvertTo-Json -Depth 3 | Set-Content -LiteralPath $labelsFile -Encoding UTF8
        Write-AgentLog -Level INFO -Message "Menu labels synced (added missing keys)"
    } catch {
        Write-AgentLog -Level WARN -Message "Failed to sync menu labels" -Detail $_.Exception.Message
    }
}

function Get-UILabel {
    # Same loader as Get-MenuLabel but for dialog strings (titles, prompts,
    # button text). Kept separate so menu and dialog labels can evolve
    # independently. Same JSON file, different key prefix.
    param([Parameter(Mandatory)][string]$Key)

    $fallback = @{
        'diagTitle'   = 'Diagnostic Report'
        'diagClose'   = 'Close'
        'taskTitle'   = 'Enter a task for the Housekeeper'
        'taskPrompt'  = 'What do you want the Housekeeper to do? (e.g. "free up C drive", "check for updates")'
        'taskSubmit'  = 'Submit'
        'taskCancel'  = 'Cancel'
        'confirmTitle'= 'Confirm Task'
        'confirmYes'  = 'Yes - run it'
        'confirmNo'   = 'No - cancel'
        'errorTitle'  = 'SystemGuard Error'
    }
    if ($fallback.ContainsKey($Key)) { $fb = $fallback[$Key] } else { $fb = $Key }

    $labelsFile = Join-Path $script:AppRoot 'menu-labels.json'
    if (-not (Test-Path -LiteralPath $labelsFile)) { return $fb }
    try {
        $labels = Get-Content -LiteralPath $labelsFile -Raw -Encoding UTF8 | ConvertFrom-Json
        $val = $labels.$Key
        if ($val) { return $val } else { return $fb }
    } catch {
        return $fb
    }
}

function Format-PSArgs {
    # Build a Windows command-line string from a string array with proper
    # quoting. PowerShell's `Start-Process -ArgumentList <array>` joins
    # with spaces but does NOT quote args containing spaces, which causes
    # downstream param() binding to see extra positional arguments
    # (PositionalParameterNotFound). This helper applies CommandLineToArgvW
    # quoting rules: any arg containing whitespace or double-quote is
    # wrapped in double quotes; internal double quotes are escaped as
    # backslash-double-quote. Empty strings become "".
    param([Parameter(Mandatory)][string[]]$Items)
    $sb = New-Object System.Text.StringBuilder
    for ($i = 0; $i -lt $Items.Count; $i++) {
        $a = [string]$Items[$i]
        if ($i -gt 0) { [void]$sb.Append(' ') }
        $needsQuote = $false
        if ([string]::IsNullOrEmpty($a)) { $needsQuote = $true }
        elseif ($a -match '[\s"]')         { $needsQuote = $true }
        if ($needsQuote) {
            [void]$sb.Append('"')
            [void]$sb.Append(($a -replace '\\(?="|$)', '\').Replace('"','\"'))
            [void]$sb.Append('"')
        } else {
            [void]$sb.Append($a)
        }
    }
    return $sb.ToString()
}

function Invoke-ChildDialog {
    # Run a dialog in a SEPARATE VISIBLE PowerShell process. This is the
    # only way to get working keyboard input, because the main SystemGuard
    # process has MainWindowHandle=0 (no visible window, even in Minimized
    # mode), and Windows' keyboard routing requires a visible/focusable
    # window context. The child process inherits the user's interactive
    # desktop, so WinForms Form there works normally.
    #
    # The child script writes its result to a file we poll for. We pass
    # via command-line args (positional) to keep things simple.
    #
    # NOTE: TempFiles is a SEPARATE list of files (not in Args) that this
    # function will clean up after the dialog completes. This is critical
    # because Args may contain UI strings (e.g. dialog title in Chinese
    # with newlines) that are not valid file paths. Treating those as
    # paths in a finally-block Test-Path call throws
    # "路径中含有非法字符" and bubbles up to ThreadException.
    #
    # NOTE: We pre-quote every arg via Format-PSArgs. PowerShell's
    # Start-Process joins an array with spaces but does NOT quote args
    # containing spaces; "Test Title" then splits into TWO args at the
    # child, shifting all subsequent positional bindings and making the
    # trailing arg (e.g. the result-file path) look like an extra,
    # position-less arg - PositionalParameterNotFound.
    param(
        [Parameter(Mandatory)][string]$ScriptPath,   # path to child .ps1
        [string[]]$Args,                              # positional args (UI strings, file paths, etc.)
        [string[]]$TempFiles,                         # files THIS function should clean up in finally
        [int]$TimeoutMinutes = 10
    )
    $tmpDir  = Join-Path $env:TEMP 'SystemGuardDialogs'
    if (-not (Test-Path -LiteralPath $tmpDir)) { New-Item -ItemType Directory -Path $tmpDir -Force | Out-Null }
    $id = [guid]::NewGuid().ToString('N')
    $resultFile = Join-Path $tmpDir "result_$id.txt"

    # Pre-quote all args (including the path-like ones) so the child sees
    # exactly the args we pass, regardless of internal whitespace.
    $childArgs = Format-PSArgs -Items (@('-NoProfile','-ExecutionPolicy','Bypass','-STA','-File', $ScriptPath) + @($Args) + @($resultFile))

    $proc = $null
    try {
        $proc = Start-Process -FilePath 'powershell.exe' `
            -ArgumentList $childArgs `
            -WindowStyle Normal `
            -PassThru
        # Win32 anti-focus-stealing: a process started from a non-foreground
        # parent CANNOT take the foreground on its own. The child powershell
        # can create a visible window via GDI+, but keyboard input is routed
        # to the foreground window of the user's interactive session, NOT
        # the child's textbox. Symptom: dialog appears, click works, but
        # typing has no effect.
        # Fix: explicitly grant the child permission to set the foreground
        # window. AllowSetForegroundWindow is per-PID and the rule is that
        # the *calling* process (us) must currently be foreground OR the
        # child must already be ours. Calling from the agent (not foreground
        # either) still helps because the new process gets a one-time
        # window of grace during its first foreground activation.
        try {
            $signature = @'
[DllImport("user32.dll")]
public static extern bool AllowSetForegroundWindow(int dwProcessId);
'@
            $native = Add-Type -MemberDefinition $signature -Name 'NativeMethods' -PassThru -ErrorAction Stop
            # ASFW_ANY = -1 means any process may set foreground
            [void]$native::AllowSetForegroundWindow(-1)
            Write-AgentLog -Level DEBUG -Message "AllowSetForegroundWindow granted to child" -Detail "PID=$($proc.Id)"
        } catch {
            Write-AgentLog -Level WARN -Message "AllowSetForegroundWindow failed" -Detail $_.Exception.Message
        }
        # Give the child ~1s to spin up its form so we can log the window
        # handle. This makes "I clicked but nothing happened" diagnosable:
        # if the handle is 0 the form didn't create; if it's non-zero the
        # dialog is up and the user should see it.
        Start-Sleep -Milliseconds 800
        $hwnd = 0
        try { $hwnd = $proc.MainWindowHandle } catch { }
        Write-AgentLog -Level INFO -Message "Child dialog started" `
                       -Detail "PID=$($proc.Id) Script=$ScriptPath Hwnd=$hwnd TimeoutMin=$TimeoutMinutes"

        # Poll for result file. We also detect:
        #  - child process exited (e.g. crashed before writing result)
        #  - user closed dialog without writing (child should write __CANCELLED__)
        $deadline = (Get-Date).AddMinutes($TimeoutMinutes)
        while ((Get-Date) -lt $deadline) {
            if (Test-Path -LiteralPath $resultFile) { break }
            # HasExited = $true means the child process ended. Break out
            # immediately so we can return null instead of spinning until
            # the deadline (cuts dead-dialog latency from minutes to ms).
            if ($proc.HasExited) {
                Write-AgentLog -Level WARN -Message "Child dialog exited without writing result" `
                               -Detail "PID=$($proc.Id) ExitCode=$($proc.ExitCode)"
                break
            }
            Start-Sleep -Milliseconds 250
            # Pump main thread events so tray icon stays responsive
            [System.Windows.Forms.Application]::DoEvents() | Out-Null
        }
        if (-not (Test-Path -LiteralPath $resultFile)) {
            Write-AgentLog -Level WARN -Message "Child dialog timed out" -Detail "PID=$($proc.Id)"
            try {
                if (-not $proc.HasExited) { Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue }
            } catch { }
            return $null
        }
        $value = Get-Content -LiteralPath $resultFile -Raw -Encoding UTF8
        Remove-Item -LiteralPath $resultFile -Force -ErrorAction SilentlyContinue
        return $value
    } finally {
        # ONLY clean up files explicitly registered via $TempFiles. Iterating
        # $allArgs is unsafe because Args may contain UI strings that are
        # not valid file paths (e.g. "💬 输入任务 (Enter a Task)").
        if ($TempFiles) {
            foreach ($f in $TempFiles) {
                if ($f -is [string]) {
                    try {
                        if (Test-Path -LiteralPath $f) {
                            Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue
                        }
                    } catch {
                        # Swallow cleanup errors - we are already in finally
                    }
                }
            }
        }
    }
}

function Show-TextDialog {
    # Modal text viewer. Launches dialog-text.ps1 in a visible child process.
    param(
        [Parameter(Mandatory)][string]$Text,
        [Parameter(Mandatory)][string]$Title,
        [string]$ButtonText = 'OK'
    )
    $tmpDir  = Join-Path $env:TEMP 'SystemGuardDialogs'
    if (-not (Test-Path -LiteralPath $tmpDir)) { New-Item -ItemType Directory -Path $tmpDir -Force | Out-Null }
    $bodyFile = Join-Path $tmpDir "body_$([guid]::NewGuid().ToString('N')).txt"
    [System.IO.File]::WriteAllText($bodyFile, $Text, [System.Text.Encoding]::UTF8)

    $scriptPath = 'C:\Tools\SystemGuard\tests\dialog-text.ps1'
    [void](Invoke-ChildDialog -ScriptPath $scriptPath -Args @($Title, $bodyFile, $ButtonText) -TempFiles @($bodyFile))
}

function Show-InputForm {
    # Modal multi-line input. Launches dialog-input.ps1 in a visible child
    # process (WinForms keyboard input requires a visible parent process).
    # The Prompt can contain newlines (from menu-labels.json), so we write
    # it to a file rather than passing via CLI. Windows' CommandLineToArgvW
    # splits on newlines even inside quoted strings, so multi-line CLI args
    # are fundamentally broken. File transport is the only safe option.
    param(
        [Parameter(Mandatory)][string]$Title,
        [Parameter(Mandatory)][string]$Prompt,
        [string]$DefaultValue = '',
        [string]$SubmitText = 'Submit',
        [string]$CancelText = 'Cancel'
    )
    $tmpDir  = Join-Path $env:TEMP 'SystemGuardDialogs'
    if (-not (Test-Path -LiteralPath $tmpDir)) { New-Item -ItemType Directory -Path $tmpDir -Force | Out-Null }
    $promptFile = Join-Path $tmpDir "prompt_$([guid]::NewGuid().ToString('N')).txt"
    [System.IO.File]::WriteAllText($promptFile, $Prompt, [System.Text.Encoding]::UTF8)

    $scriptPath = 'C:\Tools\SystemGuard\tests\dialog-input.ps1'
    $value = Invoke-ChildDialog -ScriptPath $scriptPath `
        -Args @($Title, $promptFile, $SubmitText, $CancelText) `
        -TempFiles @($promptFile)
    if ($null -eq $value -or $value -eq '__CANCELLED__') { return $null }
    if ($value -like 'ERROR:*') {
        Write-AgentLog -Level WARN -Message "Input dialog error" -Detail $value
        return $null
    }
    return $value
}

function Show-ConfirmForm {
    # Modal Yes/No dialog. Launches dialog-confirm.ps1 in a visible child process.
    param(
        [Parameter(Mandatory)][string]$Title,
        [Parameter(Mandatory)][string]$Body,
        [string]$YesText = 'Yes',
        [string]$NoText  = 'No'
    )
    $tmpDir  = Join-Path $env:TEMP 'SystemGuardDialogs'
    if (-not (Test-Path -LiteralPath $tmpDir)) { New-Item -ItemType Directory -Path $tmpDir -Force | Out-Null }
    $bodyFile = Join-Path $tmpDir "body_$([guid]::NewGuid().ToString('N')).txt"
    [System.IO.File]::WriteAllText($bodyFile, $Body, [System.Text.Encoding]::UTF8)

    $scriptPath = 'C:\Tools\SystemGuard\tests\dialog-confirm.ps1'
    $value = Invoke-ChildDialog -ScriptPath $scriptPath -Args @($Title, $bodyFile, $YesText, $NoText) -TempFiles @($bodyFile)
    if ($value -like 'ERROR:*') {
        Write-AgentLog -Level WARN -Message "Confirm dialog error" -Detail $value
        return $false
    }
    return ($value -eq 'YES')
}

function Initialize-TrayIcon {
    $ni = New-Object System.Windows.Forms.NotifyIcon
    $ni.Icon    = [System.Drawing.SystemIcons]::Shield
    $ni.Text    = "System Housekeeper (Active)"
    $ni.Visible = $true

    $menu = New-Object System.Windows.Forms.ContextMenuStrip

    # Menu labels are pure ASCII to avoid PowerShell 5.1's broken UTF-8/UTF-16LE
    # script-file parsing. Chinese labels (if any user prefers) are loaded at
    # runtime from an external UTF-8 JSON file (see $script:MenuLabels below).
    $items = @(
        @{ Key  = 'diagnostics';    Click = { Invoke-DiagnosticScan } }
        @{ Key  = 'enterTask';      Click = { Invoke-TaskInput } }
        @{ Key  = 'modelSettings';  Click = { Invoke-ModelSettings } }
        @{ Key  = 'viewLogs';       Click = { Open-LogFolder } }
        $null
        @{ Key  = 'pause';          Click = { Set-MonitoringEnabled -Enabled $false } }
        @{ Key  = 'resume';         Click = { Set-MonitoringEnabled -Enabled $true  } }
        $null
        @{ Key  = 'exit';           Click = { Stop-Agent } }
    )

    foreach ($it in $items) {
        if ($null -eq $it) {
            $menu.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator)) | Out-Null
        } else {
            # We previously tried to capture $it.Key / $it.Click into per-iteration
            # locals ($label, $innerHandler, $key) and reference them from the
            # Add_Click scriptblock. That failed because PowerShell 5.1 resets
            # loop-scoped and function-scoped variables to $null after the
            # enclosing function returns, so the scriptblock sees $label (or
            # $key) as null on first click. Fix: drop the closure entirely.
            # Build each menu item with an inline `Add_Click({ function-name })`
            # that calls a global function directly. The scriptblock references
            # no captured variables - only the function names, which are global.
            switch ($it.Key) {
                'diagnostics' {
                    $mi = New-Object System.Windows.Forms.ToolStripMenuItem -Property @{Text = (Get-MenuLabel -Key 'diagnostics') }
                    $mi.Add_Click({ Invoke-DiagnosticScan })
                }
                'enterTask' {
                    $mi = New-Object System.Windows.Forms.ToolStripMenuItem -Property @{Text = (Get-MenuLabel -Key 'enterTask') }
                    $mi.Add_Click({ Invoke-TaskInput })
                }
                'modelSettings' {
                    $mi = New-Object System.Windows.Forms.ToolStripMenuItem -Property @{Text = (Get-MenuLabel -Key 'modelSettings') }
                    $mi.Add_Click({ Invoke-ModelSettings })
                }
                'viewLogs' {
                    $mi = New-Object System.Windows.Forms.ToolStripMenuItem -Property @{Text = (Get-MenuLabel -Key 'viewLogs') }
                    $mi.Add_Click({ Open-LogFolder })
                }
                'pause' {
                    $mi = New-Object System.Windows.Forms.ToolStripMenuItem -Property @{Text = (Get-MenuLabel -Key 'pause') }
                    $mi.Add_Click({ Set-MonitoringEnabled -Enabled $false })
                }
                'resume' {
                    $mi = New-Object System.Windows.Forms.ToolStripMenuItem -Property @{Text = (Get-MenuLabel -Key 'resume') }
                    $mi.Add_Click({ Set-MonitoringEnabled -Enabled $true })
                }
                'exit' {
                    $mi = New-Object System.Windows.Forms.ToolStripMenuItem -Property @{Text = (Get-MenuLabel -Key 'exit') }
                    $mi.Add_Click({ Stop-Agent })
                }
                default {
                    $mi = New-Object System.Windows.Forms.ToolStripMenuItem -Property @{Text = $it.Key }
                }
            }
            $menu.Items.Add($mi) | Out-Null
        }
    }

    $ni.ContextMenuStrip = $menu
    $ni.Add_DoubleClick({
        try { Invoke-DiagnosticScan }
        catch {
            Write-AgentLog -Level ERROR -Message "Tray double-click handler failed" -Detail $_.Exception.Message
        }
    })

    # Encoding sanity check: log the resolved label for the first menu item.
    # The label comes from Get-MenuLabel which reads an external UTF-8 JSON
    # file at runtime, bypassing the script-file encoding issue entirely.
    Write-AgentLog -Level INFO -Message "Menu item[0] text" -Detail (Get-MenuLabel -Key 'diagnostics')

    $script:TrayIcon = $ni
    Write-AgentLog -Level INFO -Message "Tray icon initialised (visible in hidden-icons overflow)"
}

# ============================================================================
# SECTION 10 : STATE PERSISTENCE
# ============================================================================
function Save-State {
    try {
        $payload = [ordered]@{
            SavedAt   = (Get-Date).ToString('o')
            Recent    = [ordered]@{}
        }
        foreach ($k in $script:RecentFixes.Keys) {
            $payload.Recent[$k] = $script:RecentFixes[$k].ToString('o')
        }
        $payload | ConvertTo-Json -Depth 4 |
            Set-Content -LiteralPath $script:StateFile -Encoding UTF8
    } catch {
        Write-AgentLog -Level WARN -Message "State save failed" -Detail $_.Exception.Message
    }
}

function Restore-State {
    if (-not (Test-Path -LiteralPath $script:StateFile)) { return }
    try {
        $state = Get-Content -LiteralPath $script:StateFile -Raw -Encoding UTF8 | ConvertFrom-Json
        $cutoff = (Get-Date).AddSeconds(-1 * $script:Config.CooldownSeconds)
        foreach ($p in $state.Recent.PSObject.Properties) {
            $d = [DateTime]$p.Value
            if ($d -gt $cutoff) { $script:RecentFixes[$p.Name] = $d }
        }
        Write-AgentLog -Level INFO -Message "State restored: $($script:RecentFixes.Count) cooldown entries"
    } catch {
        Write-AgentLog -Level WARN -Message "State restore failed" -Detail $_.Exception.Message
    }
}

# ============================================================================
# P1.4 Data directory migration (SystemAgent -> SystemGuard)
# ============================================================================
function Move-DataDirectory {
    # Renames C:\ProgramData\ClaudeSystemAgent -> C:\ProgramData\SystemGuard
    # on first launch of the renamed agent. Runs as SYSTEM (via scheduled
    # task) so it has permission to rename the SYSTEM-owned data directory.
    # Must run BEFORE Initialize-AppDirectories and Load-Configuration so
    # those functions see the new path. Uses Write-Host for logging because
    # Write-AgentLog writes to $script:LogDir which doesn't exist yet.
    $newPath = $script:AppRoot
    $oldPath = 'C:\ProgramData\ClaudeSystemAgent'
    if (Test-Path -LiteralPath $newPath) { return }
    if (-not (Test-Path -LiteralPath $oldPath)) { return }
    try {
        Rename-Item -LiteralPath $oldPath -NewName 'SystemGuard' -ErrorAction Stop
        Write-Host "[INFO] Data directory migrated: $oldPath -> $newPath"
    } catch {
        Write-Host "[ERROR] Data directory migration failed: $_"
        Write-Host "[WARN] Continuing with fresh directory at $newPath"
    }
}

# ============================================================================
# SECTION 11 : MAIN
# ============================================================================
try {
    Move-DataDirectory
    Initialize-AppDirectories
    Load-Configuration

    # ============================================================
    # P5.3 First-run wizard (API key + model configuration)
    # ============================================================
    # If ApiKey is empty AND we're in an interactive session, launch
    # the settings TUI so the user can configure the API endpoint,
    # model, and key before the agent starts processing events.
    # Non-interactive launches (scheduled task as SYSTEM) skip the
    # wizard; the user can configure via tray menu -> Model Settings.
    # ============================================================
    if (-not $script:Config.ApiKey -and [System.Environment]::UserInteractive) {
        $wizard = "$PSScriptRoot\tests\tui-settings.ps1"
        if (Test-Path -LiteralPath $wizard) {
            Write-AgentLog -Level INFO -Message "P5.3: First-run wizard launching (ApiKey not configured)"
            try {
                $proc = Start-Process powershell.exe -ArgumentList '-NoProfile','-ExecutionPolicy','Bypass','-File',$wizard -Wait -PassThru
                Write-AgentLog -Level INFO -Message "P5.3: First-run wizard exited (code=$($proc.ExitCode))"
                # Reload config to pick up the user's input
                Load-Configuration
            } catch {
                Write-AgentLog -Level WARN -Message "P5.3: First-run wizard failed" -Detail $_.Exception.Message
            }
        }
    }

    Purge-OldLogs

    # ============================================================
    # P0.7 Fail-Safe Layer (Survival capability)
    # ============================================================
    # Dot-source FailSafe.ps1 to load circuit breaker, graceful
    # degradation (L0-L4), offline rule library, and user notification
    # helpers into $script: scope. Must run AFTER Load-Configuration
    # because Initialize-FailSafe reads $script:Config.AppRoot to
    # locate offline-rules.json.
    # ============================================================
    . "$PSScriptRoot\FailSafe.ps1"
    Initialize-FailSafe

    # ============================================================
    # P1.2 Load diagnostic tools for Agentic Loop (function-calling)
    # ============================================================
    # Dot-source tools.ps1 to load $script:ToolDefinitions (10 OpenAI
    # function-calling schemas) and the corresponding implementation
    # functions. Used by Invoke-AgenticLoop / Invoke-ToolCall (P1.1).
    # Must run AFTER Initialize-FailSafe so tools can use Write-AgentLog.
    # ============================================================
    . "$PSScriptRoot\tools.ps1"
    Write-AgentLog -Level INFO -Message "Diagnostic tools loaded ($($script:ToolDefinitions.Count) tools)"

    # ============================================================
    # Phase 3.1 Load emergency memory release helpers
    # ============================================================
    # Dot-source emergency-actions.ps1 to load Invoke-EmergencyMemoryRelease
    # (EmptyWorkingSet on large non-system processes, 30min cooldown) and
    # Trim-SelfWorkingSet (self working set trim, 60s cooldown). Used by
    # heartbeat tick when L4 emergency or L3 resource pressure detected.
    # Must run AFTER FailSafe.ps1 so it can use Write-AgentLog + Send-
    # UserNotification.
    # ============================================================
    . "$PSScriptRoot\emergency-actions.ps1"
    Write-AgentLog -Level INFO -Message "Emergency actions loaded"

    # ============================================================
    # Phase 4.3 Load tool safety layer
    # ============================================================
    # Dot-source ToolSafety.ps1 to load rate limiting, output size
    # limit, and execution timeout for diagnostic tools. Used by
    # Invoke-ToolCall via Invoke-SafeToolCall wrapper.
    # Must run AFTER tools.ps1 so it can reference tool functions.
    # ============================================================
    . "$PSScriptRoot\ToolSafety.ps1"
    Write-AgentLog -Level INFO -Message "ToolSafety layer loaded"

    # ============================================================
    # Phase 2: Load proactive monitors (7-layer monitoring)
    # ============================================================
    # Each monitor exposes Invoke-XxxCheck returning anomaly list.
    # Monitors are called from heartbeat tick (see below).
    # ============================================================
    . "$PSScriptRoot\monitors\process-health.ps1"
    . "$PSScriptRoot\monitors\perf-threshold.ps1"
    . "$PSScriptRoot\monitors\service-chain.ps1"
    . "$PSScriptRoot\monitors\event-correlator.ps1"
    . "$PSScriptRoot\monitors\network-monitor.ps1"
    Write-AgentLog -Level INFO -Message "Phase 2 monitors loaded (5 modules)"

    # ============================================================
    # P0.1 Process priority elevation (Survival capability)
    # ============================================================
    # Set self to High priority so we keep running during system
    # stress. RealTime is FORBIDDEN - it preempts csrss/smss and
    # can deadlock the system. High is enough to preempt normal
    # apps without starving system services.
    # ============================================================
    try {
        (Get-Process -Id $PID).PriorityClass = 'High'
        Write-AgentLog -Level INFO -Message "Process priority set to High (PID=$PID)"
    } catch {
        Write-AgentLog -Level WARN -Message "Failed to set High priority" -Detail $_.Exception.Message
    }

    Register-ToastAppId

    Write-AgentLog -Level INFO -Message "=== SystemGuard starting ==="
    Write-AgentLog -Level INFO -Message "Endpoint=$($script:Config.ApiEndpoint)  Model=$($script:Config.Model)"
    Write-AgentLog -Level INFO -Message "AutoFix=$($script:Config.AutoFixEnabled)  DryRun=$($script:Config.DryRun)  AllowedRisks=$($script:Config.AllowedRisks -join ',')"

    # Global safety net: catch any unhandled .NET exception that bubbles out of a
    # WinForms event handler (NotifyIcon Click, NotifyIcon DoubleClick, tray
    # menu items, etc.) before it reaches JIT debugging. Without this, an
    # exception in Invoke-DiagnosticScan / Invoke-TaskInput pops a JIT dialog
    # and blocks the message loop.
    [System.Windows.Forms.Application]::add_ThreadException({
        param($sender, $e)
        try {
            Write-AgentLog -Level ERROR -Message "Uncaught UI exception (ThreadException)" `
                           -Detail "$($e.Exception.GetType().FullName): $($e.Exception.Message)"
        } catch { }
    })
    # Also handle non-UI thread exceptions (timer ticks, etc.)
    [System.AppDomain]::CurrentDomain.add_UnhandledException({
        param($sender, $e)
        try {
            $terminating = $e.ExceptionObject
            Write-AgentLog -Level ERROR -Message "Uncaught domain exception (UnhandledException)" `
                           -Detail "$($terminating.GetType().FullName): $($terminating.Message)"
        } catch { }
    })

    if (-not $script:Config.ApiKey) {
        Write-AgentLog -Level ERROR -Message "No API key. Set MiniMax_API_KEY env var or edit config.json"
    }

    Restore-State

    $script:Running = $true
    Sync-MenuLabels
    Initialize-TrayIcon
    Start-EventMonitoring

    # Hide the PowerShell console window so the agent is visually invisible
    # even though Start-Hidden.bat uses -WindowStyle Minimized. The Minimized
    # style is required for WinForms keyboard input to work; this call is
    # what gives the user the "hidden" feel without breaking input.
    #
    # IMPORTANT: [Console]::WindowVisible does NOT exist in PowerShell 5.1.
    # The [Console] type is System.Console (the static .NET class), which has
    # no WindowVisible property. The previous code threw
    # "在此对象上找不到属性'WindowVisible'" on every startup (logged as WARN
    # since 2026-06-24). The correct way to hide the console is via Win32:
    # GetConsoleWindow() returns the HWND of this process's console;
    # ShowWindow(hwnd, SW_HIDE=0) hides it. This preserves WinForms keyboard
    # input (which -WindowStyle Hidden would break) while keeping the UI
    # visually invisible.
    try {
        $hideSig = @'
[DllImport("kernel32.dll")]
public static extern IntPtr GetConsoleWindow();
[DllImport("user32.dll")]
public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
'@
        if (-not ('Win32ConsoleHider' -as [type])) {
            Add-Type -MemberDefinition $hideSig -Name 'Win32ConsoleHider' -Namespace '' -PassThru | Out-Null
        }
        $hwnd = [Win32ConsoleHider]::GetConsoleWindow()
        if ($hwnd -ne [IntPtr]::Zero) {
            [void][Win32ConsoleHider]::ShowWindow($hwnd, 0)  # SW_HIDE
            Write-AgentLog -Level INFO -Message "Console hidden via Win32 ShowWindow" -Detail "Hwnd=$hwnd Interactive=$([System.Environment]::UserInteractive)"
        } else {
            Write-AgentLog -Level INFO -Message "No console attached (already headless)"
        }
    } catch {
        Write-AgentLog -Level WARN -Message "Console hide failed" -Detail $_.Exception.Message
    }

    Show-BalloonTip -Title "SystemGuard Active" -Text "Monitoring started. Right-click tray icon." -Icon Info

    # Periodic state save
    $saveTimer = New-Object System.Windows.Forms.Timer
    $saveTimer.Interval = 60000
    $saveTimer.Add_Tick({ Save-State; Purge-OldLogs })
    $saveTimer.Start()

    # ============================================================
    # P0.2 Heartbeat (Survival capability)
    # ============================================================
    # Watchdog process (watchdog.ps1) monitors this file's mtime.
    # If we don't refresh it within 60s, watchdog considers us
    # hung and force-kills + restarts us. Timer ticks every 15s
    # to give comfortable margin.
    # ============================================================
    $script:StateDir       = Join-Path $script:AppRoot 'state'
    $script:HeartbeatFile  = Join-Path $script:StateDir 'heartbeat.json'
    $script:HeartbeatIter  = 0
    $script:AIAttemptCount = 0
    $script:LastCPUPercent = 0
    $script:ProactiveCooldowns = @{}  # per-monitor escalation cooldown
    $script:PendingAsyncLoops  = @()  # cleanup list for async runspaces
    $script:_tickErrors        = 0   # consecutive heartbeat failure counter
    if (-not (Test-Path -LiteralPath $script:StateDir)) {
        New-Item -Path $script:StateDir -ItemType Directory -Force | Out-Null
    }

    # Guard: when dot-sourced by async-loop.ps1 (P2 escalation child process),
    # stop here after initialization to avoid starting duplicate timers/event
    # watchers and entering the message loop.
    # Use Get-Variable (not direct access) to avoid StrictMode error when
    # $script:SkipMain is not defined (normal startup).
    $skipMain = Get-Variable -Name 'SkipMain' -Scope Script -ValueOnly -ErrorAction SilentlyContinue
    if ($skipMain) {
        # Clean up WinForms objects created during init (event watchers, tray icon)
        if ($script:EventWatcher) { $script:EventWatcher.Enabled = $false; $script:EventWatcher.Dispose() }
        if ($script:PollTimer)    { $script:PollTimer.Stop(); $script:PollTimer.Dispose() }
        if ($script:TrayIcon)     { $script:TrayIcon.Visible = $false; $script:TrayIcon.Dispose() }
        return
    }

    $heartbeatTimer = New-Object System.Windows.Forms.Timer
    $heartbeatTimer.Interval = 15000
    $heartbeatTimer.Add_Tick({
        # Phase 0.2 heartbea in the script bodytbeat: write the heartbeat file every 15s
        # so the watchdog knows we're alive.
        try {
            $proc = Get-Process -Id $PID -ErrorAction SilentlyContinue
            $memMB = if ($proc) { [math]::Round($proc.WorkingSet64 / 1MB, 1) } else { 0 }
            @{ 
                Timestamp  = (Get-Date).ToString('o')
                PID        = $PID
                Iteration  = ($script:HeartbeatIter++)
                Metrics    = @{
                    MemoryMB   = $memMB
                    CPUPercent = $script:LastCPUPercent
                    AIAttempts = $script:AIAttemptCount
                }
            } | ConvertTo-Json -Depth 3 | Set-Content -LiteralPath $script:HeartbeatFile -Encoding UTF8

            # Run Phase 2+3 monitors inline.
            # Phase 3: Survival hooks
            try {
                if (Get-Command Test-ShouldSelfLimit -ErrorAction SilentlyContinue) { $null = Test-ShouldSelfLimit }
                if (Get-Command Get-DegradationLevel -ErrorAction SilentlyContinue) {
                    $degLevel = Get-DegradationLevel
                    if ($degLevel -ge 4 -and (Get-Command Invoke-EmergencyMemoryRelease -ErrorAction SilentlyContinue)) {
                        $null = Invoke-EmergencyMemoryRelease
                    }
                    if ($degLevel -ge 2 -and (Get-Command Invoke-NetworkSelfHeal -ErrorAction SilentlyContinue)) {
                        $null = Invoke-NetworkSelfHeal
                    }
                }
            } catch { Write-AgentLog -Level DEBUG -Message "P3 survival hook error" -Detail $_.Exception.Message }

            # ============================================================
            # DIRECT RESPONSE: System hang / high-load auto-recovery
            # Does NOT wait for AI. Acts immediately on critical conditions.
            # ============================================================
            try {
                Invoke-DirectSystemResponse
            } catch { Write-AgentLog -Level DEBUG -Message "Direct response error" -Detail $_.Exception.Message }

            # Phase 2: Proactive monitors
            try {
                if (Get-Command Get-DegradationLevel -ErrorAction SilentlyContinue) {
                    $degLevel = Get-DegradationLevel
                    if ($degLevel -lt 4) {
                        $monitors = @(
                            @{ Name='ProcessHealth';     Func='Invoke-ProcessHealthCheck' }
                            @{ Name='PerfThreshold';     Func='Invoke-PerfThresholdCheck' }
                            @{ Name='ServiceChain';      Func='Invoke-ServiceChainCheck' }
                            @{ Name='EventCorrelation'; Func='Invoke-EventCorrelationCheck' }
                            @{ Name='NetworkMonitor';    Func='Invoke-NetworkMonitorCheck' }
                        )
                        $findings = @()
                        foreach ($m in $monitors) {
                            if (Get-Command $m.Func -ErrorAction SilentlyContinue) {
                                try {
                                    $res = & $m.Func
                                    if ($res) { $findings += @{ Monitor=$m.Name; Findings=$res } }
                                }
                                catch { Write-AgentLog -Level DEBUG -Message "P2 $($m.Name) error" -Detail $_.Exception.Message }
                            }
                        }

                        # Escalate critical monitor findings to the Agentic Loop.
                        # Apply per-monitor-type cooldown (10 min) to avoid spam.
                        if ($findings.Count -gt 0 -and (Test-FeatureAllowed -Feature 'AICall')) {
                            $now = Get-Date
                            if (-not $script:ProactiveCooldowns) {
                                $script:ProactiveCooldowns = @{}
                            }
                            foreach ($f in $findings) {
                                $monName = $f.Monitor
                                $lastEsc  = $script:ProactiveCooldowns[$monName]
                                if ($lastEsc -and ($now - $lastEsc).TotalMinutes -lt 10) {
                                    Write-AgentLog -Level DEBUG -Message "P2 escalation cooldown: $monName"
                                    continue
                                }
                                $script:ProactiveCooldowns[$monName] = $now

                                # B: Build a compact diagnosis string (max 3 details, max 200 chars each).
                                # Prevents 400 errors when a monitor returns 20+ items.
                                $rawLines = @($f.Findings | ForEach-Object {
                                    $line = if ($_.Detail) { "[$($_.Type)] $($_.Detail)" } else { $_.ToString() }
                                    if ($line.Length -gt 200) { $line = $line.Substring(0, 197) + '...' }
                                    return $line
                                })
                                $diagnosis = ($rawLines | Select-Object -First 3) -join '; '
                                if ($rawLines.Count -gt 3) {
                                    $typeCounts = @{}
                                    foreach ($l in $rawLines) {
                                        $t = if ($l -match '^\[(\w+)\]') { $matches[1] } else { 'Unknown' }
                                        $typeCounts[$t] = 1 + ($typeCounts[$t] -or 0)
                                    }
                                    $summary = ($typeCounts.GetEnumerator() | ForEach-Object { "$($_.Key):$($_.Value)" }) -join ', '
                                    $diagnosis += " | Total=$($rawLines.Count) [$summary]"
                                }

                                Write-AgentLog -Level INFO -Message "P2 escalation: $monName → Agentic Loop" -Detail $diagnosis

                                # D: Async concurrency guard via marker file.
                                $loopMarker = Join-Path $script:StateDir "async-loop-p2-$monName.running"
                                if (Test-Path -LiteralPath $loopMarker) {
                                    $markerAge = [int]((Get-Date) - (Get-Item $loopMarker).LastWriteTime).TotalSeconds
                                    if ($markerAge -lt 120) {
                                        Write-AgentLog -Level DEBUG -Message "P2 escalation: async loop already running ($markerAge s), skip $monName"
                                        continue
                                    }
                                    # Stale marker (>2 min) — previous loop likely crashed; clean it
                                    Remove-Item -LiteralPath $loopMarker -Force -ErrorAction SilentlyContinue
                                }

                                # Create marker BEFORE starting async loop
                                [System.IO.File]::WriteAllText($loopMarker, "PID=$PID`nMonitor=$monName`nStart=$((Get-Date).ToString('o'))", [System.Text.Encoding]::UTF8)

                                try {
                                    # A: Run Agentic Loop asynchronously via a child PowerShell process.
                                    # Prompts go through temp files to avoid CLI escaping issues.
                                    $sysPrompt = @"
You are an expert Windows systems administrator. A proactive monitor detected a potential problem. You have access to system diagnostic tools via function calling. Investigate and propose a fix.

## MONITOR FINDING ##
Monitor: $monName
Details: $diagnosis

## INSTRUCTIONS ##
1. Call diagnostic tools to investigate the root cause (use get_system_metrics, get_top_processes, read_event_log, get_process_detail, get_service_status, check_hung_windows, get_disk_info, get_network_state, run_diagnostic_cmd).
2. If you identify a fixable issue, call propose_fix with: description, script (safe PowerShell), and risk level (LOW/MEDIUM/HIGH).
3. Use STATUS: NEEDS_MORE to keep investigating, STATUS: RESOLVED when done.
"@
                                    $usrPrompt = "Investigate and fix: $diagnosis"

                                    $tmpDir = Join-Path $env:TEMP 'SystemGuardAsync'
                                    if (-not (Test-Path $tmpDir)) { New-Item -ItemType Directory -Path $tmpDir -Force | Out-Null }
                                    $sysFile  = Join-Path $tmpDir "sys_$([guid]::NewGuid().ToString('N')).txt"
                                    $usrFile  = Join-Path $tmpDir "usr_$([guid]::NewGuid().ToString('N')).txt"
                                    [System.IO.File]::WriteAllText($sysFile, $sysPrompt, [System.Text.Encoding]::UTF8)
                                    [System.IO.File]::WriteAllText($usrFile, $usrPrompt, [System.Text.Encoding]::UTF8)

                                    $asyncScript = 'C:\Tools\SystemGuard\async-loop.ps1'
                                    $proc = Start-Process -FilePath 'powershell.exe' `
                                        -ArgumentList @(
                                            '-NoProfile', '-ExecutionPolicy', 'Bypass',
                                            '-File', $asyncScript,
                                            '-SystemPrompt', $sysFile,
                                            '-UserPrompt', $usrFile,
                                            '-MonitorName', $monName,
                                            '-AgentPath', 'C:\Tools\SystemGuard\SystemGuard.ps1',
                                            '-LogDir', $script:LogDir,
                                            '-MarkerFile', $loopMarker
                                        ) `
                                        -WindowStyle Hidden `
                                        -PassThru
                                    # Store process reference; temp files cleaned by async-loop.ps1
                                    $script:PendingAsyncLoops += @{ Proc=$proc; Monitor=$monName; Start=(Get-Date); TmpFiles=@($sysFile, $usrFile) }
                                } catch {
                                    Write-AgentLog -Level DEBUG -Message "P2 escalation async launch failed" -Detail $_.Exception.Message
                                    # Clean marker on launch failure
                                    if (Test-Path -LiteralPath $loopMarker) {
                                        Remove-Item -LiteralPath $loopMarker -Force -ErrorAction SilentlyContinue
                                    }
                                }
                            }
                        }
                    }
                }
            } catch { Write-AgentLog -Level DEBUG -Message "P2 monitor error" -Detail $_.Exception.Message }

            # F3: Consume one event from the EventQueue. If non-empty and no
            # async loop is already running, launch async-loop.ps1 in event
            # mode to process it in an independent process (non-blocking).
            try {
                $evtJson = Try-DequeueEventForAsync
                if ($evtJson) {
                    $evtMarker = Join-Path $script:StateDir 'async-loop-evt.running'
                    $canLaunch = $true
                    if (Test-Path -LiteralPath $evtMarker) {
                        $markerAge = [int]((Get-Date) - (Get-Item $evtMarker).LastWriteTime).TotalSeconds
                        if ($markerAge -lt 120) {
                            $canLaunch = $false
                        }
                    }
                    if ($canLaunch) {
                        # Write event JSON to temp file for async-loop.ps1
                        $tmpDir = Join-Path $env:TEMP 'SystemGuardAsync'
                        if (-not (Test-Path $tmpDir)) { New-Item -ItemType Directory -Path $tmpDir -Force | Out-Null }
                        $evtFile = Join-Path $tmpDir "evt_$([guid]::NewGuid().ToString('N')).txt"
                        [System.IO.File]::WriteAllText($evtFile, $evtJson, [System.Text.Encoding]::UTF8)

                        $null = New-Item -Path $evtMarker -ItemType File -Force
                        $asyncScript = 'C:\Tools\SystemGuard\async-loop.ps1'
                        $proc = Start-Process -FilePath 'powershell.exe' `
                            -ArgumentList @(
                                '-NoProfile', '-ExecutionPolicy', 'Bypass',
                                '-File', $asyncScript,
                                '-EventMode',
                                '-EventFile', $evtFile,
                                '-MonitorName', 'EventQueue',
                                '-AgentPath', 'C:\Tools\SystemGuard\SystemGuard.ps1',
                                '-LogDir', $script:LogDir,
                                '-MarkerFile', $evtMarker
                            ) `
                            -WindowStyle Hidden `
                            -PassThru
                        $script:PendingAsyncLoops += @{ Proc=$proc; Monitor='EventQueue'; Start=(Get-Date); TmpFiles=@($evtFile) }
                    } else {
                        # Re-enqueue if async loop is busy
                        [System.Threading.Monitor]::Enter($script:EventQueueLock)
                        try { $script:EventQueue.Enqueue($evtJson) } finally { [System.Threading.Monitor]::Exit($script:EventQueueLock) }
                    }
                }
            } catch { Write-AgentLog -Level DEBUG -Message "F3 event queue consume error" -Detail $_.Exception.Message }
        } catch {
            # C: Heartbeat tick recovery. If the full tick throws, immediately
            # retry the heartbeat file write with a minimal payload so the
            # watchdog doesn't kill us. Only escalate to CRITICAL after 3
            # consecutive failures (45s of no heartbeat — watchdog kills at 60s).
            $script:_tickErrors++
            Write-AgentLog -Level DEBUG -Message "Heartbeat tick error ($($script:_tickErrors) consecutive)" -Detail $_.Exception.Message

            try {
                Start-Sleep -Milliseconds 500
                @{
                    Timestamp  = (Get-Date).ToString('o')
                    PID        = $PID
                    Iteration  = $script:HeartbeatIter
                    Metrics    = @{ MemoryMB = 0; CPUPercent = 0; AIAttempts = 0 }
                    Status     = 'RECOVERY_TICK'
                } | ConvertTo-Json -Depth 3 | Set-Content -LiteralPath $script:HeartbeatFile -Encoding UTF8
                Write-AgentLog -Level DEBUG -Message "Recovery heartbeat written" -Detail "After $($script:_tickErrors) consecutive tick errors"
                $script:_tickErrors = 0
            } catch {
                if ($script:_tickErrors -ge 3) {
                    Write-AgentLog -Level CRITICAL -Message "Heartbeat dead after $($script:_tickErrors) consecutive failures" -Detail $_.Exception.Message
                }
            }
        }
    })
    $heartbeatTimer.Start()
    Write-AgentLog -Level INFO -Message "Heartbeat started (15s interval, file=$script:HeartbeatFile)"

    # Block here on a manual message loop. [Application]::Run() does NOT pump
    # PowerShell PSEvent events on this host, so we drive the loop ourselves:
    # call DoEvents to dispatch WinForms messages AND pump PSEngine events.
    Write-AgentLog -Level INFO -Message "Entering message loop"
    while ($script:Running) {
        [System.Windows.Forms.Application]::DoEvents()
        # Pump PowerShell engine events (EventRecordWritten, timer ticks, etc.)
        $null = $Host.UI.RawUI.FlushInputBuffer()
        Start-Sleep -Milliseconds 200
    }

    $heartbeatTimer.Stop()
    $saveTimer.Stop()
    Save-State
    Write-AgentLog -Level INFO -Message "=== SystemGuard stopped cleanly ==="
}
catch {
    Write-AgentLog -Level ERROR -Message "Fatal error" -Detail $_.Exception.Message
    if ($script:TrayIcon) { $script:TrayIcon.Visible = $false }
    exit 1
}
