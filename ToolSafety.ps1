#Requires -Version 5.1
<#
.SYNOPSIS
    SystemGuard Tool Safety Layer (Phase 4.3)
.DESCRIPTION
    Provides safety isolation for diagnostic tool execution:
      1. Rate limiting: max N calls per tool per Agentic Loop session
      2. Output size limit: truncate to prevent GB-level log reads
      3. Execution timeout: max 30s per tool call (via Start-Job)
.NOTES
    PowerShell 5.1 compatible. Pure ASCII. Set-StrictMode safe.
    Expects to be dot-sourced by SystemGuard.ps1 after tools.ps1.
#>

# ============================================================================
# Safety limits (configurable)
# ============================================================================
$script:ToolMaxOutputChars     = 10000   # ~10KB max output per tool call
$script:ToolTimeoutSec         = 30      # max execution time per tool
$script:ToolMaxCallsPerSession = 10      # per-tool rate limit per Agentic Loop

# Per-session call counters (reset at start of each Agentic Loop)
$script:ToolCallCounts = @{}

# ============================================================================
# Section 1: Rate Limiting
# ============================================================================

function Reset-ToolCallCounts {
    <# Called at the start of each Agentic Loop to reset per-session counters. #>
    $script:ToolCallCounts = @{}
}

function Test-ToolRateLimit {
    <# Returns $true if tool can be called again, $false if limit exceeded. #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$ToolName)

    $count = 0
    if ($script:ToolCallCounts.ContainsKey($ToolName)) {
        $count = $script:ToolCallCounts[$ToolName]
    }
    return ($count -lt $script:ToolMaxCallsPerSession)
}

function Register-ToolCall {
    <# Increments the call counter for a tool. #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$ToolName)

    if (-not $script:ToolCallCounts.ContainsKey($ToolName)) {
        $script:ToolCallCounts[$ToolName] = 0
    }
    $script:ToolCallCounts[$ToolName]++
}

# ============================================================================
# Section 2: Output Size Limit
# ============================================================================

function Limit-ToolOutput {
    <# Truncates output to ToolMaxOutputChars, appending a truncation notice. #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Output,
        [string]$ToolName = ''
    )

    if ($Output.Length -le $script:ToolMaxOutputChars) {
        return $Output
    }

    $truncated = $Output.Substring(0, $script:ToolMaxOutputChars)
    $notice = "`n...[truncated at $($script:ToolMaxOutputChars) chars; original $($Output.Length) chars]"
    if ($ToolName) {
        Write-AgentLog -Level DEBUG -Message "ToolSafety: ${ToolName} output truncated" -Detail "original=$($Output.Length) chars, limit=$($script:ToolMaxOutputChars)"
    }
    return $truncated + $notice
}

# ============================================================================
# Section 3: Execution Timeout (via Start-Job)
# ============================================================================

function Invoke-ToolWithTimeout {
    <# Executes a tool function call with a hard timeout.
       Uses Start-Job to enforce the timeout. The job re-sources tools.ps1
       and provides a Write-AgentLog stub so tool functions work correctly.
       Use for potentially slow tools (read_event_log, run_diagnostic_cmd). #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$ToolName,
        [Parameter(Mandatory)][string]$FunctionName,
        [Parameter(Mandatory)]$ToolArgs,
        [int]$TimeoutSec = $script:ToolTimeoutSec
    )

    $initScript = {
        # Minimal Write-AgentLog stub: silently consume log calls in job scope
        function Write-AgentLog { param($Level='INFO', $Message='', $Detail='') }
        # Re-source tools.ps1 to make tool functions available in job scope
        . 'C:\Tools\SystemGuard\tools.ps1'
    }

    $job = Start-Job -InitializationScript $initScript -ScriptBlock {
        param($fn, $ta)
        $result = & $fn -ToolArgs $ta
        if ($null -eq $result) { return '(tool returned no output)' }
        return [string]$result
    } -ArgumentList $FunctionName, $ToolArgs

    if (-not (Wait-Job -Job $job -Timeout $TimeoutSec)) {
        Stop-Job -Job $job -Force
        Remove-Job -Job $job -Force
        Write-AgentLog -Level WARN -Message "ToolSafety: ${ToolName} exceeded ${TimeoutSec}s timeout"
        return "ERROR: Tool '${ToolName}' exceeded ${TimeoutSec}s timeout."
    }

    $out = Receive-Job -Job $job -Keep
    Remove-Job -Job $job -Force

    if ($null -eq $out) { return '(tool returned no output)' }
    return [string]($out -join "`n")
}

# ============================================================================
# Section 4: Integrated Safe Tool Call
# ============================================================================

function Invoke-SafeToolCall {
    <# Full safety wrapper: rate limit + timeout + size limit.
       Called by Invoke-ToolCall for every tool invocation. #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$ToolName,
        [Parameter(Mandatory)][string]$FunctionName,
        [Parameter(Mandatory)]$ToolArgs
    )

    # 1. Rate limit check
    if (-not (Test-ToolRateLimit -ToolName $ToolName)) {
        Write-AgentLog -Level WARN -Message "ToolSafety: ${ToolName} rate limit exceeded ($($script:ToolMaxCallsPerSession) calls/session)"
        return "ERROR: Tool '${ToolName}' called too many times (max $($script:ToolMaxCallsPerSession) per session). Use a different tool or narrow your query."
    }
    Register-ToolCall -ToolName $ToolName

    # 2. Execute with timeout for slow tools; direct call for fast tools
    $slowTools = @('read_event_log', 'run_diagnostic_cmd')
    if ($ToolName -in $slowTools) {
        $result = Invoke-ToolWithTimeout -ToolName $ToolName -FunctionName $FunctionName -ToolArgs $ToolArgs
    } else {
        try {
            $result = & $FunctionName -ToolArgs $ToolArgs
            if ($null -eq $result) { $result = '(tool returned no output)' }
            $result = [string]$result
        } catch {
            $result = "ERROR: Tool '${ToolName}' execution failed: $($_.Exception.Message)"
        }
    }

    # 3. Output size limit
    return (Limit-ToolOutput -Output $result -ToolName $ToolName)
}

Write-Host "ToolSafety module loaded" -ForegroundColor DarkGray
