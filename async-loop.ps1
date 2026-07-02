#Requires -Version 5.1
<#
.SYNOPSIS
    Async Agentic Loop runner for SystemGuard P2 escalation and event processing.
.DESCRIPTION
    Launched by SystemGuard.ps1 heartbeat tick handler via Start-Process.
    Runs Invoke-AgenticLoop (P2 mode) or Process-EventAsync (Event mode) in
    an independent process so the main agent's heartbeat timer is never
    blocked. Cleans the async-loop.running marker file on exit.
.PARAMETER SystemPrompt
    AI system prompt file path (P2 mode only).
.PARAMETER UserPrompt
    AI user prompt file path (P2 mode only).
.PARAMETER EventMode
    Switch: run in event mode instead of P2 monitor mode.
.PARAMETER EventFile
    Event JSON file path (Event mode only).
.PARAMETER MonitorName
    Name of the proactive monitor or 'EventQueue' for event mode.
.PARAMETER AgentPath
    Full path to SystemGuard.ps1 (to dot-source).
.PARAMETER LogDir
    Log directory for async output.
.PARAMETER MarkerFile
    Path to async-loop.running marker file to clean on exit.
#>
param(
    [string]$SystemPrompt,
    [string]$UserPrompt,
    [switch]$EventMode,
    [string]$EventFile,
    [Parameter(Mandatory)] [string]$MonitorName,
    [Parameter(Mandatory)] [string]$AgentPath,
    [Parameter(Mandatory)] [string]$LogDir,
    [Parameter(Mandatory)] [string]$MarkerFile
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Write-JobLog {
    param($Level='INFO', $Message='', $Detail='')
    $ts = Get-Date -Format 'yyyy-MM-dd HH:mm:ss.fff'
    $file = Join-Path $LogDir "$(Get-Date -Format 'yyyy-MM-dd').log"
    $line = "[$ts] [$Level] P2-Async $Message"
    if ($Detail) { $line += " :: $Detail" }
    try { Add-Content -LiteralPath $file -Value $line -Encoding UTF8 } catch { }
}

try {
    if (-not (Test-Path $AgentPath)) {
        throw "AgentPath not found: $AgentPath"
    }

    # Dot-source the main agent module to get Invoke-AgenticLoop + tools.
    # Set SkipMain BEFORE dot-sourcing to prevent the child process from
    # executing SECTION 11 (MAIN), which would start a duplicate heartbeat
    # timer and message loop, deadlocking the async child forever.
    $script:SkipMain = $true
    . $AgentPath 2>$null

    if ($EventMode) {
        # F3: Event mode — process a queued Windows event through the full
        # AI fix pipeline (diagnose → reclassify → execute → re-diagnose).
        if (-not (Test-Path $EventFile)) {
            throw "EventFile not found: $EventFile"
        }
        $evtJson = [System.IO.File]::ReadAllText($EventFile, [System.Text.Encoding]::UTF8)
        $evtInfo = $evtJson | ConvertFrom-Json
        Write-JobLog -Level INFO -Message "F3: Event mode started" -Detail "$($evtInfo.Provider)/$($evtInfo.EventID)"

        Process-EventAsync -EventInfo $evtInfo

        Write-JobLog -Level INFO -Message "F3: Event mode completed" -Detail "$($evtInfo.Provider)/$($evtInfo.EventID)"
    } else {
        # P2 monitor mode — run Agentic Loop for proactive monitor findings.
        $sysPrompt = [System.IO.File]::ReadAllText($SystemPrompt, [System.Text.Encoding]::UTF8)
        $usrPrompt = [System.IO.File]::ReadAllText($UserPrompt, [System.Text.Encoding]::UTF8)

        $resp = Invoke-AgenticLoop -SystemPrompt $sysPrompt -UserPrompt $usrPrompt

        # Mini Format-AIForLog clone
        $cleaned = [Regex]::Replace($resp, '(?is)<think>.*?</think>', '')
        if ($cleaned.Length -gt 500) { $cleaned = $cleaned.Substring(0, 500) + '...[truncated]' }
        Write-JobLog -Level AI -Message "P2 Agentic Loop ($MonitorName) response" -Detail $cleaned

        # F5: Fix execution closure. Parse the AI response, reclassify risk via
        # pre-approved rules, and execute the fix if it passes the safety gate.
        # Also check $script:LastProposedFix (captured from propose_fix tool calls).
        if ($cleaned -and $cleaned.Length -gt 10) {
            try {
                $fix = Parse-StructuredResponse -Text $resp
                # F5: If structured parsing didn't find a script, check if the AI
                # used the propose_fix tool call during the loop.
                if ((-not $fix -or -not $fix.Fixable -or -not $fix.Script) -and $script:LastProposedFix) {
                    $fix = $script:LastProposedFix
                    Write-JobLog -Level INFO -Message "F5: Using propose_fix tool call result" -Detail "Risk=$($fix.Risk)"
                }
                if ($fix -and $fix.Fixable -and $fix.Script) {
                    # F1: Reclassify risk via pre-approved rules
                    $fix = Reclassify-Risk -Fix $fix
                    if ($fix.Risk -in $script:Config.AllowedRisks) {
                        if (-not $script:Config.DryRun) {
                            $fixResult = Invoke-SafeFix -Fix $fix
                            if ($fixResult -and $fixResult.Executed) {
                                $effTag = if ($fixResult.Effective) { 'effective' } else { 'ineffective' }
                                Write-JobLog -Level FIX -Message "P2-Async-Fix executed ($effTag)" -Detail "$($fix.Diagnosis) | $($fixResult.Details)"
                            } else {
                                Write-JobLog -Level WARN -Message "P2-Async-Fix not executed" -Detail ($fixResult.Details)
                            }
                        } else {
                            Write-JobLog -Level FIX -Message "P2-Async [DRYRUN] Would execute" -Detail $fix.Script
                        }
                    } else {
                        Write-JobLog -Level INFO -Message "P2-Async-Fix skipped (risk=$($fix.Risk))" -Detail $fix.Diagnosis
                    }
                } else {
                    Write-JobLog -Level INFO -Message "P2-Async: AI diagnosis not fixable or no script" -Detail ($fix.Diagnosis)
                }
            } catch {
                Write-JobLog -Level WARN -Message "P2-Async fix execution error" -Detail $_.Exception.Message
            }
        }
    }
} catch {
    Write-JobLog -Level DEBUG -Message "P2 Agentic Loop ($MonitorName) async error" -Detail $_.Exception.Message
} finally {
    # Remove async-loop marker
    if (Test-Path -LiteralPath $MarkerFile) {
        Remove-Item -LiteralPath $MarkerFile -Force -ErrorAction SilentlyContinue
    }
    # Clean temp files (parent process writes prompts/events to temp files)
    if ($SystemPrompt -and (Test-Path -LiteralPath $SystemPrompt)) { Remove-Item -LiteralPath $SystemPrompt -Force -ErrorAction SilentlyContinue }
    if ($UserPrompt -and (Test-Path -LiteralPath $UserPrompt))   { Remove-Item -LiteralPath $UserPrompt   -Force -ErrorAction SilentlyContinue }
    if ($EventFile -and (Test-Path -LiteralPath $EventFile))     { Remove-Item -LiteralPath $EventFile     -Force -ErrorAction SilentlyContinue }
}
