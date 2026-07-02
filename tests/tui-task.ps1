#requires -version 5.1
<#
.SYNOPSIS
    Single-window TUI for natural-language task processing.
.DESCRIPTION
    Replaces the multi-step WinForms dialog flow (dialog-input -> AI call ->
    dialog-text -> dialog-confirm) with a single console TUI that:
      1. Asks for task input (single line, Enter to submit - no '.' terminator)
      2. Calls the AI API and shows the response
      3. Asks for confirmation (Y/N)
      4. Executes the fix (with safety filter) and shows real-time output
      5. Logs to the agent's log file

    Launched by SystemGuard.ps1 Invoke-TaskInput via Start-Process.
    The console window IS the UI - no WinForms, no focus issues.

    ENCODING DESIGN: This .ps1 file is intentionally PURE ASCII. All Chinese
    user-facing strings live in tui-labels.json (UTF-8) and are loaded at
    startup. This avoids PS 5.1's broken handling of UTF-8 .ps1 files
    (without BOM, literals are misread as cp936 -> mojibake; and the Edit
    tool keeps stripping BOM). Same pattern as the parent SystemGuard.ps1
    which uses menu-labels.json for the same reason.
#>
[CmdletBinding()]
param(
    [string]$ConfigFile = 'C:\ProgramData\SystemGuard\config.json'
)

$ErrorActionPreference = 'Stop'

# ============================================================================
# CONSOLE ENCODING - force UTF-8 for console I/O.
#   * PS 5.1 defaults $OutputEncoding to ASCII -> Chinese chars become '?'
#     when piped (e.g. to Invoke-RestMethod body).
#   * [Console]::OutputEncoding defaults to system codepage (cp936 on zh-CN).
#   * chcp 65001 makes the console use UTF-8 for both input and display.
# ============================================================================
try {
    [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
    [Console]::InputEncoding  = [System.Text.Encoding]::UTF8
    $OutputEncoding = [System.Text.Encoding]::UTF8
    chcp 65001 > $null
} catch { }

# ============================================================================
# CONFIG LOADING (mirrors SystemGuard.ps1 Load-Configuration)
# ============================================================================
$AppRoot   = 'C:\ProgramData\SystemGuard'
$LogDir    = Join-Path $AppRoot 'Logs'
$DefaultConfig = [ordered]@{
    ApiEndpoint   = 'https://api.minimaxi.com/v1'
    ApiKey        = ''
    Model         = 'MiniMax-M3'
    DryRun        = $false
    AllowedRisks  = @('LOW')
    FixTimeoutSec = 120
}

if (Test-Path -LiteralPath $ConfigFile) {
    try {
        $loaded = Get-Content -LiteralPath $ConfigFile -Raw -Encoding UTF8 | ConvertFrom-Json
        foreach ($p in $loaded.PSObject.Properties) {
            if ($DefaultConfig.Contains($p.Name)) {
                $DefaultConfig[$p.Name] = $p.Value
            }
        }
    } catch { }
}
if ($env:MiniMax_API_KEY)      { $DefaultConfig['ApiKey']      = $env:MiniMax_API_KEY }
if ($env:MiniMax_API_ENDPOINT) { $DefaultConfig['ApiEndpoint'] = $env:MiniMax_API_ENDPOINT }
$Config = $DefaultConfig

# ============================================================================
# LABELS LOADING - all Chinese strings live in tui-labels.json (UTF-8).
# Keeps this .ps1 file pure ASCII to avoid PS 5.1 UTF-8/BOM issues.
# ============================================================================
$LabelFile = Join-Path $PSScriptRoot 'tui-labels.json'
$L = $null
if (Test-Path -LiteralPath $LabelFile) {
    try {
        $L = Get-Content -LiteralPath $LabelFile -Raw -Encoding UTF8 | ConvertFrom-Json
    } catch { $L = $null }
}
if ($null -eq $L) {
    # Fallback: English-only labels if JSON fails to load
    $L = [pscustomobject]@{
        title            = 'SystemGuard - Task Input'
        inputPrompt      = 'Enter your task (Enter to submit, empty Enter to cancel):'
        cancelled        = 'Cancelled (no task entered)'
        pressAnyKey      = 'Press any key to close...'
        aiAnalyzing      = 'AI analyzing...'
        aiDone           = 'AI response received'
        aiNoCommand      = 'AI returned no executable command'
        rawResponse      = 'Raw response:'
        proposedCommand  = 'Proposed command:'
        commandLabel     = 'Command:'
        riskLabel        = 'Risk:'
        explanationLabel = 'Explanation:'
        safetyCheck      = 'Safety check:'
        reasonLabel      = 'Reason:'
        dryRunMode       = '[DryRun mode] command will be logged but not executed'
        confirmPrompt    = 'Execute this command? [Y] yes  [N] no  (Enter = Y)'
        confirmInput     = 'Confirm [Y/N]'
        invalidInput     = 'Please type Y or N'
        executing        = 'Executing...'
        outputLabel      = 'Output:'
        noOutput         = '(no output)'
        resultLabel      = 'Result:'
        errorLabel       = 'Error:'
        aiCallFailed     = 'AI call failed:'
    }
}

# ============================================================================
# LOGGING (writes to the same log file as the parent agent)
# ============================================================================
function Write-TuiLog {
    param([string]$Level = 'INFO', [string]$Message, $Detail = '')
    if ($null -ne $Detail -and $Detail -isnot [string]) {
        $Detail = ($Detail | Out-String) -replace "\s+$", ""
    }
    if ($null -eq $Detail) { $Detail = '' }
    $ts   = Get-Date -Format 'yyyy-MM-dd HH:mm:ss.fff'
    $file = Join-Path $LogDir "$(Get-Date -Format 'yyyy-MM-dd').log"
    $line = "[$ts] [$Level] $Message"
    if ($Detail) { $line += " :: $Detail" }
    try { Add-Content -LiteralPath $file -Value $line -Encoding UTF8 } catch { }
}

# ============================================================================
# BRING CONSOLE TO FOREGROUND
# ============================================================================
$sig = @'
[DllImport("kernel32.dll")]
public static extern IntPtr GetConsoleWindow();
[DllImport("user32.dll")]
public static extern bool SetForegroundWindow(IntPtr hWnd);
[DllImport("user32.dll")]
public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
'@
if (-not ('TuiFocus' -as [type])) {
    Add-Type -MemberDefinition $sig -Name 'TuiFocus' -Namespace '' -PassThru | Out-Null
}
$hwnd = [TuiFocus]::GetConsoleWindow()
if ($hwnd -ne [IntPtr]::Zero) {
    [void][TuiFocus]::ShowWindow($hwnd, 9)  # SW_RESTORE
    [void][TuiFocus]::SetForegroundWindow($hwnd)
}

# ============================================================================
# SAFETY FILTER - three-tier classification
#   SAFE       : LOW risk + whitelisted -> normal confirm
#   SENSITIVE  : not whitelisted OR non-LOW risk -> user-gated, reject = retry
#   BLOCKED    : catastrophic (format/shutdown/disk wipe) -> hard block, retry
# ============================================================================
$AllowedPatterns = @(
    '^(Restart|Stop|Start|Set)-Service\b'
    '^(Get|Set)-ItemProperty\s+-Path\s+["'']?HKLM:\\SYSTEM\\CurrentControlSet\\Services'
    '^(Get|Set)-ItemProperty\s+-Path\s+["'']?HKLM:\\SOFTWARE\\Microsoft\\Windows\\WindowsUpdate'
    '^Repair-Volume\b','^Optimize-Volume\b','^Clear-RecycleBin\b'
    '^DISM\s+/Online\s+/Cleanup-Image\s+/StartComponentCleanup'
    '^sfc\s+/scannow'
    '^ipconfig\s+/flushdns','^netsh\s+winsock\s+reset'
    '^taskkill\s+/F\s+/IM\s+[A-Za-z0-9._-]+\s*$'
    '^Start-Sleep\b','^(Write-Host|Write-Output|Write-Verbose)\b'
    '^Get-(Process|Service|ChildItem|CimInstance|WinEvent|Volume|Disk)\b'
    '^Remove-Item\s+-Path\s+.*\$env:TEMP.*-Recurse.*-Force.*-ErrorAction\s+SilentlyContinue'
    '^Remove-Item\s+-Path\s+.*\$env:TMP.*-Recurse.*-Force.*-ErrorAction\s+SilentlyContinue'
    '^Remove-Item\s+-Path\s+.*C:\\Windows\\Temp.*-Recurse.*-Force.*-ErrorAction\s+SilentlyContinue'
    '^#','^\s*$'
)
# Catastrophic patterns - NEVER execute, even with user consent. These cause
# irreversible system damage (data loss, bricked OS, security bypass).
$CatastrophicPatterns = @(
    'Format-','Clear-Disk','Initialize-Disk','Remove-Partition','Set-Disk','Resize-Partition'
    'cmd\s+/c\s+format','diskpart','bcdedit'
    'Remove-Item\s+.*C:\\Windows\\(?!Temp[\\/"''])'
    'Remove-Item\s+.*C:\\Program Files[\\/"'']'
    'Remove-Item\s+.*C:\\ProgramData[\\/"''](?!Microsoft\\Windows\\Start Menu)'
    'del\s+/[sS]\s+[cC]:\\','rm\s+-rf\s+/'
    'Stop-Computer','Restart-Computer','Shutdown\s+/[sr]'
    'reg\s+delete\s+HKLM','Remove-ItemProperty\s+-Path\s+HKLM:\\(SYSTEM|SOFTWARE\\Microsoft\\Windows\\CurrentVersion)'
    'Invoke-Expression\s*\(\s*\$\(','[Nn]ew-Object\s+System\.Net\.WebClient','Start-BitsTransfer','Invoke-WebRequest\s+-Uri\s+http'
    'Set-MpPreference','Add-MpPreference','Remove-MpPreference'
    'taskkill[^|]*\s+/T\b','taskkill[^|]*\s+/PID\b','taskkill[^|]*\s+/IM\s+\*'
    'Invoke-WmiMethod\s+-Class\s+Win32_Process.*-Name\s+Create','Invoke-CimMethod\s+-MethodName\s+Create'
)

function Test-ScriptSafety {
    param([string]$Script, [string]$Risk = 'HIGH')
    if ([string]::IsNullOrWhiteSpace($Script)) {
        return @{ Tier = 'BLOCKED'; Reason = 'Empty script' }
    }
    foreach ($line in ($Script -split "`r?`n")) {
        $t = $line.Trim()
        if (-not $t -or $t.StartsWith('#')) { continue }
        foreach ($bad in $CatastrophicPatterns) {
            if ($t -match $bad) { return @{ Tier = 'BLOCKED'; Reason = "Catastrophic: $t" } }
        }
        $ok = $false
        foreach ($good in $AllowedPatterns) {
            if ($t -match $good) { $ok = $true; break }
        }
        if (-not $ok) { return @{ Tier = 'SENSITIVE'; Reason = "Not whitelisted: $t" } }
    }
    # All lines whitelisted. Still SENSITIVE if risk is not LOW.
    if ($Risk -ne 'LOW') { return @{ Tier = 'SENSITIVE'; Reason = "Risk=$Risk (non-LOW)" } }
    return @{ Tier = 'SAFE'; Reason = '' }
}

# ============================================================================
# AI CALL (mirrors Invoke-AIAnalysis)
# ============================================================================
function Invoke-AICall {
    param([string]$SystemPrompt, [string]$UserPrompt, [int]$MaxTokens = 1500)

    if (-not $Config.ApiKey) {
        throw "API key not configured. Set MiniMax_API_KEY env var or edit config.json."
    }

    $body = @{
        model       = $Config.Model
        temperature = 0.3
        max_tokens  = $MaxTokens
        messages    = @(
            @{ role = 'system'; content = $SystemPrompt }
            @{ role = 'user';   content = $UserPrompt   }
        )
    } | ConvertTo-Json -Depth 8

    $headers = @{
        'Authorization' = "Bearer $($Config.ApiKey)"
        'Content-Type'  = 'application/json; charset=utf-8'
        'Accept'        = 'application/json'
    }
    $url = "$($Config.ApiEndpoint.TrimEnd('/'))/chat/completions"

    # CRITICAL: PS 5.1's Invoke-RestMethod encodes string bodies using the
    # system codepage (cp936 on zh-CN Windows), NOT UTF-8. The AI API
    # expects UTF-8, so Chinese user input becomes garbled bytes on arrival.
    # Fix: explicitly convert the JSON string to a UTF-8 byte array and
    # pass that to -Body. Byte arrays bypass PS's string-encoding logic.
    $bodyBytes = [System.Text.Encoding]::UTF8.GetBytes($body)
    $resp = Invoke-RestMethod -Uri $url -Method Post -Headers $headers `
                              -Body $bodyBytes -TimeoutSec 60 -ErrorAction Stop
    if (-not $resp.choices -or -not $resp.choices[0].message) {
        throw "Unexpected AI response shape"
    }
    return $resp.choices[0].message.content
}

# ============================================================================
# RESPONSE PARSER - handles BOTH COMMAND: and SCRIPT: formats
# ============================================================================
function Parse-TaskResponse {
    param([string]$Text)
    $r = @{ Command = ''; Risk = 'HIGH'; Explanation = ''; Script = ''; Status = 'NEEDS_MORE' }

    # STATUS: RESOLVED or NEEDS_MORE
    if ($Text -match '(?im)^STATUS:\s*(RESOLVED|NEEDS_MORE)\s*$') {
        $r.Status = $matches[1]
    }
    # COMMAND: format (used by task input system prompt)
    if ($Text -match '(?im)^COMMAND:\s*(.+?)\s*$') {
        $r.Command = $matches[1].Trim()
        $r.Script  = $r.Command  # alias for safety filter
    }
    # SCRIPT: format (used by event-driven fix system prompt)
    if ($Text -match '(?ims)^SCRIPT:\s*\r?\n(.*?)(\r?\n(?:RISK:|EXPLANATION:|DIAGNOSIS:|ANALYSIS:|STATUS:)|\Z)') {
        $r.Script  = $matches[1].TrimEnd()
        $r.Command = $r.Script
    }
    if ($Text -match '(?im)^RISK:\s*(LOW|MEDIUM|HIGH)') { $r.Risk = $matches[1] }
    if ($Text -match '(?im)^(EXPLANATION|ANALYSIS|DIAGNOSIS):\s*(.+?)\s*$') { $r.Explanation = $matches[2] }

    return $r
}

# ============================================================================
# LOCAL DIAGNOSTICS - gather system state before AI analysis
# ============================================================================
function Get-TuiSystemMetrics {
    try {
        $os = Get-CimInstance Win32_OperatingSystem -ErrorAction Stop
        $cpuLoad = $null
        try {
            $cpuObjs = @(Get-CimInstance Win32_Processor -ErrorAction Stop)
            $loads = @($cpuObjs | ForEach-Object { $_.LoadPercentage } | Where-Object { $null -ne $_ })
            if ($loads.Count -gt 0) { $cpuLoad = [math]::Round(($loads | Measure-Object -Average).Average, 1) }
        } catch { }
        $procs = @(Get-Process -ErrorAction Stop)
        $totalHandles = 0; $totalThreads = 0
        foreach ($p in $procs) {
            try { $totalHandles += $p.HandleCount } catch { }
            try { $totalThreads += $p.Threads.Count } catch { }
        }
        $uptimeHours = $null
        try { $uptimeHours = [math]::Round(((Get-Date) - $os.LastBootUpTime).TotalHours, 1) } catch { }
        $memAvailMB = [math]::Round($os.FreePhysicalMemory / 1024, 1)
        $memTotalMB = [math]::Round($os.TotalVisibleMemorySize / 1024, 1)
        $memPctUsed  = if ($os.TotalVisibleMemorySize -gt 0) {
            [math]::Round(($os.TotalVisibleMemorySize - $os.FreePhysicalMemory) / $os.TotalVisibleMemorySize * 100, 1)
        } else { 0 }

        $disks = @(Get-CimInstance Win32_LogicalDisk -Filter 'DriveType=3' -ErrorAction Stop | ForEach-Object {
            $pct = if ($_.Size -gt 0) { [math]::Round($_.FreeSpace / $_.Size * 100, 1) } else { 0 }
            "$($_.DeviceID) total=$([math]::Round($_.Size/1GB,0))GB free=$([math]::Round($_.FreeSpace/1GB,1))GB ($pct% free)"
        })

        return @"
CPU: $cpuLoad% | Memory: ${memAvailMB}MB free / ${memTotalMB}MB total (${memPctUsed}% used)
Uptime: ${uptimeHours}h | Processes: $($procs.Count) | Handles: ${totalHandles} | Threads: ${totalThreads}
Disks:
  $($disks -join "`n  ")
"@
    } catch {
        return "ERROR gathering system metrics: $($_.Exception.Message)"
    }
}

function Get-TuiTopProcesses {
    try {
        $procs = @(Get-Process -ErrorAction Stop)
        $topCpu = $procs | Sort-Object CPU -Descending -ErrorAction SilentlyContinue | Select-Object -First 10 |
            ForEach-Object {
                $cpu = try { [math]::Round($_.CPU, 1) } catch { 0 }
                $mem = [math]::Round($_.WorkingSet64 / 1MB, 1)
                "{0,-8} {1,-25} CPU={2,8:F1}s  Mem={3,8:F1}MB" -f $_.Id, $_.ProcessName, $cpu, $mem
            }
        $topMem = $procs | Sort-Object WorkingSet64 -Descending -ErrorAction SilentlyContinue | Select-Object -First 10 |
            ForEach-Object {
                $cpu = try { [math]::Round($_.CPU, 1) } catch { 0 }
                $mem = [math]::Round($_.WorkingSet64 / 1MB, 1)
                "{0,-8} {1,-25} CPU={2,8:F1}s  Mem={3,8:F1}MB" -f $_.Id, $_.ProcessName, $cpu, $mem
            }
        return @"
Top 10 by CPU:
  $($topCpu -join "`n  ")
Top 10 by Memory:
  $($topMem -join "`n  ")
"@
    } catch {
        return "ERROR gathering process info: $($_.Exception.Message)"
    }
}

function Get-TuiServiceStatus {
    try {
        $stopped = @(Get-Service -ErrorAction Stop | Where-Object { $_.Status -eq 'Stopped' -and $_.StartType -eq 'Automatic' } |
            Select-Object -First 10 | ForEach-Object { "$($_.DisplayName) ($($_.Name))" })
        $svcInfo = @"
Auto-start services that are currently STOPPED:
  $(if ($stopped.Count -eq 0) { '(none)' } else { $stopped -join "`n  " })
"@
        return $svcInfo
    } catch {
        return "ERROR gathering service status: $($_.Exception.Message)"
    }
}

function Format-ToolOutput {
    param($RawOutput)
    if ($null -eq $RawOutput) { return '(no output)' }
    $lines = @($RawOutput | ForEach-Object {
        if ($_ -is [System.Diagnostics.Process]) {
            $cpu = try { [math]::Round($_.CPU, 1) } catch { 0 }
            $mem = [math]::Round($_.WorkingSet64 / 1MB, 1)
            "{0,-8} {1,-25} CPU={2,8:F1}s  Mem={3,8:F1}MB" -f $_.Id, $_.ProcessName, $cpu, $mem
        } elseif ($_ -is [System.Management.ManagementBaseObject] -or $_ -is [System.Management.ManagementObject]) {
            $_.ToString()
        } else {
            $_.ToString()
        }
    })
    return ($lines -join "`n")
}

# ============================================================================
# TUI HELPERS
# ============================================================================
function Show-Bar($color = 'Cyan', $char = '=') {
    $w = [Math]::Max(40, [Console]::WindowWidth - 2)
    Write-Host ($char * $w) -ForegroundColor $color
}

# ============================================================================
# MAIN FLOW
# ============================================================================
Clear-Host
Show-Bar 'Cyan'
Write-Host "  $($L.title)" -ForegroundColor Cyan
Show-Bar 'Cyan'
Write-Host ""
Write-Host "  $($L.inputPrompt)" -ForegroundColor DarkGray
Write-Host ""

$task = Read-Host ">>>"

if ([string]::IsNullOrWhiteSpace($task)) {
    Write-Host ""
    Write-Host "  $($L.cancelled)" -ForegroundColor DarkGray
    Write-Host ""
    Write-Host "  $($L.pressAnyKey)" -ForegroundColor DarkGray
    [void][Console]::ReadKey($true)
    exit 0
}

Write-TuiLog -Level INFO -Message "User task (TUI)" -Detail $task

# ============================================================================
# DIAGNOSE -> FIX -> VERIFY AGENTIC LOOP
#
# Round structure:
#   1. Gather system diagnostics
#   2. Send diagnostics + task to AI
#   3. AI responds with STATUS (RESOLVED|NEEDS_MORE) + ANALYSIS + optional COMMAND
#   4. If RESOLVED: show summary, done
#   5. If NEEDS_MORE + COMMAND: execute, re-gather diagnostics, loop to step 2
#   6. If NEEDS_MORE but no COMMAND: AI is stuck, show what it has
#   7. Max 5 rounds; AI can declare RESOLVED at any round
# ============================================================================
$MaxRounds = 5
$round = 0
$allActions = @()  # track what was done for the final summary
$done = $false

function Build-DiagnosticContext {
    param($RoundNum)

    Write-Host ""
    if ($RoundNum -eq 1) {
        Show-Bar 'DarkGray'
        Write-Host "  $($L.gatheringDiagnostics)" -ForegroundColor Yellow
        Show-Bar 'DarkGray'
    } else {
        Write-Host "  $($L.recheckingAfterFix)" -ForegroundColor Yellow
    }

    $sysMetrics = Get-TuiSystemMetrics
    $topProcs   = Get-TuiTopProcesses
    $svcStatus  = Get-TuiServiceStatus

    if ($RoundNum -eq 1) {
        Write-Host "  $($L.diagnosticsDone)" -ForegroundColor Green
    }

    return @"
=== SYSTEM STATE (round $RoundNum, collected at $(Get-Date -Format 'HH:mm:ss')) ===

$sysMetrics

$topProcs

$svcStatus
"@
}

# Initial diagnostic snapshot
$diagCtx = Build-DiagnosticContext -RoundNum 1

# System prompt that supports the loop
$sys = @'
You are a senior Windows system administrator working through a user-reported problem.
You are given REAL system metrics, process lists, and service status.
This is a multi-round conversation: you may see updated metrics after each fix.

Respond in EXACTLY this format:
STATUS: <RESOLVED|NEEDS_MORE>
ANALYSIS: <2-3 sentences about current system state. If RESOLVED, explain what improved. If NEEDS_MORE, identify the remaining problem.>
COMMAND: <one-line PowerShell fix. Leave EMPTY if RESOLVED or if no safe fix exists.>
RISK: <LOW|MEDIUM|HIGH. Only include if COMMAND is present.>
EXPLANATION: <one line about what this command does. Only include if COMMAND is present.>

Hard rules:
- Base your analysis STRICTLY on the system metrics provided.
- STATUS: RESOLVED means the problem is fixed AND metrics look healthy. Use it when:
  * CPU usage is reasonable (<50% overall, no single process dominating)
  * Memory usage is reasonable (>500MB free or <85% used)
  * Disks have >10% free space on all drives
  * No stopped auto-start services that are critical
- STATUS: NEEDS_MORE means the problem persists or new issues appeared.
- For "slow" issues, check: high CPU processes, low memory, disk nearly full, or stopped services.
- No format, partition, reg delete, Stop-Computer, Restart-Computer, bcdedit, diskpart.
- No modifications to C:\Windows\System32, C:\Windows\WinSxS, or C:\Program Files.
- Always append -ErrorAction SilentlyContinue to Remove-Item cleanup commands.
- Do not repeat the same fix if it didn't work in the previous round. Try a different approach.
- If RESOLVED, do NOT include COMMAND/RISK/EXPLANATION lines.
'@

$context = "USER TASK: $task`n`n$diagCtx"

# ============================================================================
# MAIN LOOP
# ============================================================================
while (-not $done -and $round -lt $MaxRounds) {
    $round++

    Write-Host ""
    Show-Bar 'DarkGray'
    Write-Host "  === $($L.roundLabel) $round/$MaxRounds ===" -ForegroundColor Cyan

    # --- AI call ---
    try {
        $resp = Invoke-AICall -SystemPrompt $sys -UserPrompt $context -MaxTokens 2000
    } catch {
        Write-Host ""
        Write-Host "  $($L.aiCallFailed) $($_.Exception.Message)" -ForegroundColor Red
        Write-TuiLog -Level ERROR -Message "AI call failed (TUI round $round)" -Detail $_.Exception.Message
        Write-Host ""
        Write-Host "  $($L.pressAnyKey)" -ForegroundColor DarkGray
        [void][Console]::ReadKey($true)
        exit 1
    }

    Write-TuiLog -Level AI -Message "Task AI response (TUI round $round)" -Detail $resp
    $cleanResp = [Regex]::Replace($resp, '(?is)<think>.*?</think>', '').Trim()
    if ([string]::IsNullOrWhiteSpace($cleanResp)) { $cleanResp = $resp }

    $parsed = Parse-TaskResponse -Text $resp

    Write-Host "  $($L.aiDone)" -ForegroundColor Green
    Write-Host ""

    # --- Show AI analysis ---
    if ($parsed.Explanation) {
        Show-Bar 'DarkGray'
        Write-Host "  $($L.analysisLabel)" -ForegroundColor Cyan
        Write-Host "  $($parsed.Explanation)" -ForegroundColor White
    }

    # --- Handle RESOLVED ---
    if ($parsed.Status -eq 'RESOLVED') {
        Write-Host ""
        Show-Bar 'Green'
        Write-Host "  $($L.aiDeclaresResolved)" -ForegroundColor Green
        Show-Bar 'Green'
        Write-TuiLog -Level INFO -Message "TUI task resolved at round $round" -Detail $parsed.Explanation
        $done = $true
        break
    }

    # --- NEEDS_MORE but no command: AI stuck ---
    if (-not $parsed.Command) {
        Show-Bar 'Yellow'
        Write-Host "  $($L.cannotHandle)" -ForegroundColor Yellow
        Write-Host ""
        Write-Host "  $($L.rawResponse)" -ForegroundColor DarkGray
        Write-Host $cleanResp -ForegroundColor DarkGray
        Write-TuiLog -Level WARN -Message "AI cannot propose next fix (round $round)"
        break
    }

    # --- Show proposed command ---
    Write-Host ""
    Show-Bar 'Cyan'
    Write-Host "  $($L.proposedCommand)" -ForegroundColor Cyan
    Show-Bar 'Cyan'
    Write-Host ""
    Write-Host "  $($L.commandLabel) " -NoNewline -ForegroundColor White
    Write-Host $parsed.Command -ForegroundColor Green
    Write-Host "  $($L.riskLabel) " -NoNewline -ForegroundColor White
    $riskColor = switch ($parsed.Risk) { 'LOW' { 'Green' } 'MEDIUM' { 'Yellow' } default { 'Red' } }
    Write-Host $parsed.Risk -ForegroundColor $riskColor
    Write-Host "  $($L.explanationLabel) " -NoNewline -ForegroundColor White
    Write-Host $parsed.Explanation -ForegroundColor White
    Write-Host ""

    # --- Safety check ---
    $safety = Test-ScriptSafety -Script $parsed.Script -Risk $parsed.Risk

    Write-Host "  $($L.safetyCheck) " -NoNewline -ForegroundColor White
    switch ($safety.Tier) {
        'SAFE'      { Write-Host "SAFE" -ForegroundColor Green }
        'SENSITIVE' { Write-Host "SENSITIVE" -ForegroundColor Yellow }
        'BLOCKED'   { Write-Host "BLOCKED" -ForegroundColor Red }
    }
    if ($safety.Reason) {
        Write-Host "  $($L.reasonLabel) $($safety.Reason)" -ForegroundColor DarkGray
    }

    # --- BLOCKED: skip this command, re-diagnose ---
    if ($safety.Tier -eq 'BLOCKED') {
        Write-Host ""
        Write-Host "  $($L.catastrophicBlocked)" -ForegroundColor Red
        $context = "USER TASK: $task`n`n$diagCtx`n`nPREVIOUS ACTION: A fix was blocked by safety: $($parsed.Command)`nReason: $($safety.Reason)`nDo NOT propose destructive commands. Think of a safe alternative."
        Start-Sleep -Seconds 2
        continue
    }

    # --- DryRun check ---
    if ($Config.DryRun) {
        Write-Host ""
        Write-Host "  $($L.dryRunMode)" -ForegroundColor Yellow
        Write-Host ""
        Write-Host "  $($L.pressAnyKey)" -ForegroundColor DarkGray
        [void][Console]::ReadKey($true)
        Write-TuiLog -Level FIX -Message "DryRun - fix not executed (TUI)" -Detail $parsed.Script
        exit 0
    }

    # --- Confirmation ---
    Write-Host ""
    Show-Bar 'Yellow'
    if ($safety.Tier -eq 'SENSITIVE') {
        Write-Host "  $($L.highSensitivityPrompt)" -ForegroundColor Yellow
    } else {
        Write-Host "  $($L.confirmPrompt)" -ForegroundColor Yellow
    }
    Show-Bar 'Yellow'

    $confirm = $null
    while ($null -eq $confirm) {
        Write-Host ""
        $key = Read-Host $L.confirmInput
        $k = $key.Trim().ToUpper()
        if ($k -eq '' -or $k -eq 'Y' -or $k -eq 'YES') { $confirm = $true }
        elseif ($k -eq 'N' -or $k -eq 'NO') { $confirm = $false }
        else { Write-Host "  $($L.invalidInput)" -ForegroundColor Red }
    }

    if (-not $confirm) {
        # User rejected - send back to AI for alternative
        Write-Host ""
        Write-Host "  $($L.rejectedRetrying)" -ForegroundColor DarkGray
        $context = "USER TASK: $task`n`n$diagCtx`n`nPREVIOUS ACTION: User REJECTED: $($parsed.Command)`nThink of a DIFFERENT, safer approach."
        Start-Sleep -Seconds 1
        continue
    }

    # --- Execute ---
    Write-Host ""
    Show-Bar 'Green'
    Write-Host "  $($L.executing)" -ForegroundColor Green
    Show-Bar 'Green'
    Write-Host ""
    Write-TuiLog -Level FIX -Message "Executing fix (TUI round $round)" -Detail "$($parsed.Risk) :: $($parsed.Script)"

    $execOk = $false
    try {
        $job = Start-Job -ScriptBlock {
            param($s) Invoke-Expression -Command $s
        } -ArgumentList $parsed.Script

        if (Wait-Job -Job $job -Timeout ([int]$Config.FixTimeoutSec)) {
            $rawOut = Receive-Job -Job $job -Keep
            Remove-Job -Job $job -Force

            Write-Host "  $($L.outputLabel)" -ForegroundColor White
            $formattedOut = Format-ToolOutput -RawOutput $rawOut
            if ($formattedOut) {
                $formattedOut -split "`n" | ForEach-Object { Write-Host "    $_" -ForegroundColor Gray }
            } else {
                Write-Host "    $($L.noOutput)" -ForegroundColor DarkGray
            }
            Write-Host ""
            Write-Host "  $($L.resultLabel) " -NoNewline -ForegroundColor White
            Write-Host "DONE" -ForegroundColor Green
            Write-TuiLog -Level FIX -Message "Fix completed (TUI round $round)" -Detail ($formattedOut -join ' | ')
            $execOk = $true
        } else {
            Remove-Job -Job $job -Force
            Write-Host "  $($L.resultLabel) " -NoNewline -ForegroundColor White
            Write-Host "TIMEOUT" -ForegroundColor Red
            Write-TuiLog -Level ERROR -Message "Fix timed out (TUI round $round)" -Detail "$($Config.FixTimeoutSec)s"
        }
    } catch {
        Write-Host "  $($L.resultLabel) " -NoNewline -ForegroundColor White
        Write-Host "ERROR" -ForegroundColor Red
        Write-Host "  $($L.errorLabel) $($_.Exception.Message)" -ForegroundColor Red
        Write-TuiLog -Level ERROR -Message "Fix failed (TUI round $round)" -Detail $_.Exception.Message
    }

    # Record action
    $allActions += [pscustomobject]@{
        Round   = $round
        Command = $parsed.Command
        Risk    = $parsed.Risk
        Result  = if ($execOk) { 'DONE' } else { 'FAILED' }
    }

    # --- Re-gather diagnostics for next round ---
    if ($round -lt $MaxRounds) {
        Write-Host ""
        Write-Host "  $($L.autoLooping)" -ForegroundColor DarkGray
        Start-Sleep -Seconds 2
        $diagCtx = Build-DiagnosticContext -RoundNum ($round + 1)
        $context = "USER TASK: $task`n`nPREVIOUS ROUND: Executed [$($parsed.Command)] (result: $(if($execOk){'OK'}else{'FAILED'})).`n`n$diagCtx`n`nEvaluate if the problem is now resolved. If not, propose a DIFFERENT fix."
    }
}

# ============================================================================
# FINAL SUMMARY
# ============================================================================
Write-Host ""
Show-Bar 'DarkGray'

if ($done) {
    Write-Host "  $($L.resolvedFinal)" -ForegroundColor Green
} elseif ($round -ge $MaxRounds) {
    Write-Host "  $($L.maxRoundsReached)" -ForegroundColor Yellow
    # One last diagnostics display
    Write-Host ""
    Show-Bar 'DarkGray'
    Write-Host "  $($L.finalState)" -ForegroundColor Cyan
    $finalDiag = (Get-TuiSystemMetrics) -split "`n" | ForEach-Object { "  $_" }
    Write-Host ($finalDiag -join "`n") -ForegroundColor Gray
}

if ($allActions.Count -gt 0) {
    Write-Host ""
    Write-Host "  $($L.summaryHeader)" -ForegroundColor Cyan
    foreach ($a in $allActions) {
        $roundNum = $a.Round
        $risk    = $a.Risk
        $cmd     = $a.Command
        $result  = $a.Result
        $sym = if ($result -eq 'DONE') { '+' } else { '-' }
        Write-Host "    $sym $($L.roundPrefix)${roundNum} [$risk] $cmd" -ForegroundColor $(if ($result -eq 'DONE') { 'Green' } else { 'Red' })
    }
}

Write-Host ""
Show-Bar 'DarkGray'
Write-Host "  $($L.pressAnyKey)" -ForegroundColor DarkGray
[void][Console]::ReadKey($true)
