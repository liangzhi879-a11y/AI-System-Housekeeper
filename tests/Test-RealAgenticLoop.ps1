#requires -version 5.1
<#
.SYNOPSIS
    Real API test for P1.1 Agentic Loop function-calling.
    Tests that the AI can call diagnostic tools and return a final answer.
    Uses the real MiniMax API key from $env:MiniMax_API_KEY.
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Continue'

Write-Host ''
Write-Host '=== P1 Agentic Loop Real API Test ===' -ForegroundColor Cyan
Write-Host ''

# --- Load SystemGuard.ps1 (sections 1-10 only, strip #Requires + MAIN) ---
$srcPath = 'C:\Tools\SystemGuard\SystemGuard.ps1'
$toolsPath = 'C:\Tools\SystemGuard\tools.ps1'
$failsafePath = 'C:\Tools\SystemGuard\FailSafe.ps1'

if (-not (Test-Path $srcPath)) { Write-Host "FAIL: $srcPath not found" -ForegroundColor Red; exit 1 }

Write-Host "Loading SystemGuard.ps1..." -ForegroundColor Yellow
$src = Get-Content -LiteralPath $srcPath -Raw -Encoding UTF8
$src = $src -replace '(?m)^#Requires[^\r\n]*\r?\n', ''
# Strip MAIN section (everything from SECTION 11 onwards)
$mainIdx = $src.IndexOf('# SECTION 11 : MAIN')
if ($mainIdx -gt 0) { $src = $src.Substring(0, $mainIdx) }
# Redirect AppRoot to temp for testing
$src = $src -replace [regex]::Escape('C:\ProgramData\SystemGuard'), (Join-Path $env:TEMP 'SystemGuard.Test')
# Execute the pure functions
Invoke-Expression $src

# --- Load FailSafe.ps1 ---
Write-Host "Loading FailSafe.ps1..." -ForegroundColor Yellow
. $failsafePath
$script:AppRoot = Join-Path $env:TEMP 'SystemGuard.Test'
$script:LogDir = Join-Path $env:TEMP 'SystemGuard.Test.Logs'
if (-not (Test-Path $script:LogDir)) { New-Item -Path $script:LogDir -ItemType Directory -Force | Out-Null }
$script:Config = @{
    ApiEndpoint = 'https://api.minimaxi.com/v1'
    ApiKey      = $env:MiniMax_API_KEY
    Model       = 'MiniMax-M3'
    MaxCallsPerHour = 0
}
Initialize-FailSafe
$script:AIAttemptCount = 0  # normally initialized in MAIN (stripped for testing)

# --- Load tools.ps1 ---
Write-Host "Loading tools.ps1..." -ForegroundColor Yellow
. $toolsPath
Write-Host "ToolDefinitions loaded: $($script:ToolDefinitions.Count) tools" -ForegroundColor Green

# --- Verify API key ---
if (-not $script:Config.ApiKey) {
    Write-Host "FAIL: MiniMax_API_KEY environment variable not set" -ForegroundColor Red
    exit 1
}
Write-Host "API key: SET (length=$($script:Config.ApiKey.Length))" -ForegroundColor Green
Write-Host "Model: $($script:Config.Model)" -ForegroundColor Green
Write-Host ''

# --- Define the test prompt ---
$systemPrompt = @'
You are SystemGuard, a Windows system diagnostic agent.
You have access to diagnostic tools. Use them to investigate the system state before answering.

When you receive a task:
1. Call relevant tools to gather diagnostic data
2. Analyze the results
3. Provide a clear summary with any issues found and recommended actions

Respond in Chinese (Simplified) for user-facing text.
'@

$userPrompt = @'
Analyze the current system performance. Check overall metrics, top processes by CPU and memory, and disk space. Identify any performance issues and suggest fixes if needed.
'@

Write-Host "=== Calling Invoke-AgenticLoop ===" -ForegroundColor Cyan
Write-Host "System prompt: $systemPrompt".Substring(0, 80) + '...' -ForegroundColor Gray
Write-Host "User prompt: $userPrompt".Substring(0, 80) + '...' -ForegroundColor Gray
Write-Host ''

try {
    $startTime = Get-Date
    $result = Invoke-AgenticLoop -SystemPrompt $systemPrompt -UserPrompt $userPrompt -MaxRounds 5
    $elapsed = ((Get-Date) - $startTime).TotalSeconds

    Write-Host ''
    Write-Host "=== RESULT ===" -ForegroundColor Green
    Write-Host "Elapsed: $([math]::Round($elapsed, 1))s" -ForegroundColor Yellow
    Write-Host "Response length: $($result.Length) chars" -ForegroundColor Yellow
    Write-Host ''
    Write-Host "--- AI Response ---" -ForegroundColor Cyan
    Write-Host $result
    Write-Host ''
    Write-Host "--- End Response ---" -ForegroundColor Cyan

    if ($result -and $result.Length -gt 10) {
        Write-Host ''
        Write-Host "TEST PASSED: Agentic Loop returned a valid response" -ForegroundColor Green
        exit 0
    } else {
        Write-Host ''
        Write-Host "TEST FAILED: Response too short or empty" -ForegroundColor Red
        exit 1
    }
} catch {
    Write-Host ''
    Write-Host "TEST FAILED: $_" -ForegroundColor Red
    Write-Host $_.Exception.Message -ForegroundColor Red
    Write-Host $_.ScriptStackTrace -ForegroundColor Gray
    exit 1
}
