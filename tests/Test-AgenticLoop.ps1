<#
.SYNOPSIS
    Smoke test for P1.1 Agentic Loop functions.
    Tests Invoke-ToolCall dispatch + Invoke-AgenticLoop fallback path.
    Does NOT call the real AI API.
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$srcPath = 'C:\Tools\SystemGuard\SystemGuard.ps1'
$toolsPath = 'C:\Tools\SystemGuard\tools.ps1'
$failsafePath = 'C:\Tools\SystemGuard\FailSafe.ps1'

$script:Total = 0; $script:Passed = 0; $script:Failed = 0

function Write-Test {
    param([string]$Name, [bool]$Pass, [string]$Detail = '')
    $status = if ($Pass) { 'PASS' } else { 'FAIL' }
    $color  = if ($Pass) { 'Green' } else { 'Red' }
    $line   = "[$status] $Name" + $(if ($Detail) { " :: $Detail" } else { '' })
    Write-Host $line -ForegroundColor $color
    $script:Total++
    if ($Pass) { $script:Passed++ } else { $script:Failed++ }
}

Write-Host ''
Write-Host 'Loading SystemGuard.ps1 (sections 1-10 only)...' -ForegroundColor Cyan
$src = Get-Content -LiteralPath $srcPath -Raw -Encoding UTF8
$src = $src -replace '(?m)^#Requires[^\r\n]*\r?\n', ''
$marker = '# SECTION 11'
$idx = $src.IndexOf($marker)
if ($idx -le 0) { throw "Could not locate SECTION 11 marker" }
$prefix = $src.Substring(0, $idx)
$prefix = $prefix -replace [regex]::Escape('C:\ProgramData\SystemGuard'), (Join-Path $env:TEMP 'SystemGuard.Test')
Invoke-Expression $prefix
Write-Host '  Loaded.' -ForegroundColor Green

Write-Host 'Loading tools.ps1...' -ForegroundColor Cyan
. $toolsPath
Write-Host "  Loaded ($($script:ToolDefinitions.Count) tool definitions)" -ForegroundColor Green

Write-Host 'Loading FailSafe.ps1...' -ForegroundColor Cyan
. $failsafePath
Write-Host '  Loaded.' -ForegroundColor Green

# Initialise minimal state for testing
$script:Config = [ordered]@{
    ApiEndpoint      = 'https://api.example.com/v1'
    ApiKey           = 'test-key'
    Model            = 'test-model'
    MaxCallsPerHour  = 20
    CooldownSeconds  = 600
    AllowedRisks     = @('LOW')
    AppRoot          = Join-Path $env:TEMP 'SystemGuard.Test'
    DryRun           = $true
}
$script:LogDir = Join-Path $env:TEMP 'SystemGuard.Test.Logs'
if (-not (Test-Path $script:LogDir)) { New-Item -ItemType Directory -Path $script:LogDir -Force | Out-Null }
$script:AIAttemptCount = 0
$script:AICallHistory = @()

# ---------------------------------------------------------------
Write-Host ''
Write-Host '=== Test 1: ToolDefinitions count ===' -ForegroundColor Cyan
Write-Test -Name 'ToolDefinitions has 10 tools' -Pass ($script:ToolDefinitions.Count -eq 10) -Detail "Count=$($script:ToolDefinitions.Count)"

# ---------------------------------------------------------------
Write-Host ''
Write-Host '=== Test 2: Dispatch table coverage ===' -ForegroundColor Cyan
$expectedTools = @('get_system_metrics','get_top_processes','get_process_detail','check_hung_windows','read_event_log','get_service_status','get_disk_info','get_network_state','run_diagnostic_cmd','propose_fix')
$definedNames = $script:ToolDefinitions | ForEach-Object { $_.function.name }
foreach ($t in $expectedTools) {
    Write-Test -Name "Tool def exists: $t" -Pass ($definedNames -contains $t)
}

# ---------------------------------------------------------------
Write-Host ''
Write-Host '=== Test 3: Invoke-ToolCall unknown tool ===' -ForegroundColor Cyan
$mockUnknown = [pscustomobject]@{
    id = 'call_unknown_1'
    type = 'function'
    function = [pscustomobject]@{
        name = 'nonexistent_tool'
        arguments = '{}'
    }
}
$result = Invoke-ToolCall -ToolCall $mockUnknown
Write-Test -Name 'Unknown tool returns ERROR' -Pass ($result -like 'ERROR: Unknown tool*') -Detail $result.Substring(0, [Math]::Min(80, $result.Length))

# ---------------------------------------------------------------
Write-Host ''
Write-Host '=== Test 4: Invoke-ToolCall real tool (get_system_metrics) ===' -ForegroundColor Cyan
$mockSysMetrics = [pscustomobject]@{
    id = 'call_sm_1'
    type = 'function'
    function = [pscustomobject]@{
        name = 'get_system_metrics'
        arguments = '{}'
    }
}
$result2 = Invoke-ToolCall -ToolCall $mockSysMetrics
$isOk = ($result2 -is [string]) -and ($result2.Length -gt 0) -and (-not ($result2 -like 'ERROR:*'))
Write-Test -Name 'get_system_metrics returns string' -Pass $isOk -Detail "Length=$($result2.Length)"

# ---------------------------------------------------------------
Write-Host ''
Write-Host '=== Test 5: Invoke-ToolCall real tool (get_disk_info) ===' -ForegroundColor Cyan
$mockDisk = [pscustomobject]@{
    id = 'call_disk_1'
    type = 'function'
    function = [pscustomobject]@{
        name = 'get_disk_info'
        arguments = '{"drive":"C:"}'
    }
}
$result3 = Invoke-ToolCall -ToolCall $mockDisk
$isOk3 = ($result3 -is [string]) -and ($result3.Length -gt 0) -and (-not ($result3 -like 'ERROR:*'))
Write-Test -Name 'get_disk_info returns string' -Pass $isOk3 -Detail "Length=$($result3.Length)"

# ---------------------------------------------------------------
Write-Host ''
Write-Host '=== Test 6: Invoke-ToolCall with malformed arguments ===' -ForegroundColor Cyan
$mockBadArgs = [pscustomobject]@{
    id = 'call_bad_1'
    type = 'function'
    function = [pscustomobject]@{
        name = 'get_system_metrics'
        arguments = 'NOT VALID JSON {'
    }
}
$result4 = Invoke-ToolCall -ToolCall $mockBadArgs
$isOk4 = ($result4 -is [string]) -and ($result4.Length -gt 0)
Write-Test -Name 'Malformed args handled gracefully' -Pass $isOk4 -Detail "Length=$($result4.Length)"

# ---------------------------------------------------------------
Write-Host ''
Write-Host '=== Test 7: Invoke-ToolCall propose_fix ===' -ForegroundColor Cyan
$mockPropose = [pscustomobject]@{
    id = 'call_pf_1'
    type = 'function'
    function = [pscustomobject]@{
        name = 'propose_fix'
        arguments = '{"description":"Restart spooler","script":"Restart-Service Spooler","risk":"LOW"}'
    }
}
$result5 = Invoke-ToolCall -ToolCall $mockPropose
$isOk5 = ($result5 -is [string]) -and ($result5 -like '*PROPOSED*')
Write-Test -Name 'propose_fix returns PROPOSED' -Pass $isOk5 -Detail ($result5.Substring(0, [Math]::Min(80, $result5.Length)))

# ---------------------------------------------------------------
Write-Host ''
Write-Host '=== Test 8: Invoke-ToolCall propose_fix rejects bad risk ===' -ForegroundColor Cyan
$mockBadRisk = [pscustomobject]@{
    id = 'call_pf_2'
    type = 'function'
    function = [pscustomobject]@{
        name = 'propose_fix'
        arguments = '{"description":"test","script":"Get-Process","risk":"EXTREME"}'
    }
}
$result6 = Invoke-ToolCall -ToolCall $mockBadRisk
Write-Test -Name 'Bad risk rejected' -Pass ($result6 -like 'ERROR:*risk*') -Detail ($result6.Substring(0, [Math]::Min(80, $result6.Length)))

# ---------------------------------------------------------------
Write-Host ''
Write-Host '=== Test 9: Invoke-ToolCall run_diagnostic_cmd whitelist ===' -ForegroundColor Cyan
$mockBadCmd = [pscustomobject]@{
    id = 'call_cmd_1'
    type = 'function'
    function = [pscustomobject]@{
        name = 'run_diagnostic_cmd'
        arguments = '{"command":"format C:"}'
    }
}
$result7 = Invoke-ToolCall -ToolCall $mockBadCmd
Write-Test -Name 'Non-whitelisted cmd rejected' -Pass ($result7 -like '*not in whitelist*' -or $result7 -like 'ERROR:*') -Detail ($result7.Substring(0, [Math]::Min(80, $result7.Length)))

# ---------------------------------------------------------------
Write-Host ''
Write-Host '=== Test 10: Invoke-AgenticLoop fallback (no tools) ===' -ForegroundColor Cyan
# Without tools and without a real API, Invoke-AgenticLoop should fall back
# to Invoke-AIAnalysis which will fail at the API call. But the fallback
# path itself (no tools -> single-call mode) is what we're verifying.
# We mock Invoke-AIAnalysis to avoid network calls.
$filter = { param($s) $s -match 'function Invoke-AIAnalysis\b' }
$origInvokeAIAnalysis = Get-Item Function:\Invoke-AIAnalysis -ErrorAction SilentlyContinue
function global:Invoke-AIAnalysis { param($SystemPrompt, $UserPrompt, $MaxTokens = 1500, $Temperature = 0.3) return "MOCK_AI_RESPONSE" }

try {
    # Clear ToolDefinitions to force fallback
    $savedTools = $script:ToolDefinitions
    $script:ToolDefinitions = $null
    $fbResult = Invoke-AgenticLoop -SystemPrompt 'test' -UserPrompt 'hello'
    Write-Test -Name 'Fallback returns mock response' -Pass ($fbResult -eq 'MOCK_AI_RESPONSE') -Detail $fbResult
    $script:ToolDefinitions = $savedTools
} catch {
    Write-Test -Name 'Fallback returns mock response' -Pass $false -Detail $_.Exception.Message
    $script:ToolDefinitions = $savedTools
}

# Restore original (or leave mock - test scope is ephemeral)

# ---------------------------------------------------------------
Write-Host ''
Write-Host '=== Test 11: Invoke-AgenticLoop uses provided Tools (no fallback) ===' -ForegroundColor Cyan
# With Tools provided but mock AI, verify it tries to call AI (not fallback)
function global:Invoke-AIAnalysisRaw {
    param($Messages, $Tools, $MaxTokens = 4000, $Temperature = 0.3)
    return [pscustomobject]@{
        choices = @(
            [pscustomobject]@{
                message = [pscustomobject]@{
                    role = 'assistant'
                    content = 'MOCK_RAW_RESPONSE'
                    tool_calls = $null
                }
            }
        )
    }
}
try {
    $loopResult = Invoke-AgenticLoop -SystemPrompt 'sys' -UserPrompt 'usr' -Tools $script:ToolDefinitions
    Write-Test -Name 'Loop with tools returns mock response' -Pass ($loopResult -eq 'MOCK_RAW_RESPONSE') -Detail $loopResult
} catch {
    Write-Test -Name 'Loop with tools returns mock response' -Pass $false -Detail $_.Exception.Message
}

# ---------------------------------------------------------------
Write-Host ''
Write-Host '=== Test 12: Invoke-AgenticLoop multi-round with tool_calls ===' -ForegroundColor Cyan
$script:MockRound = 0
function global:Invoke-AIAnalysisRaw {
    param($Messages, $Tools, $MaxTokens = 4000, $Temperature = 0.3)
    $script:MockRound++
    if ($script:MockRound -eq 1) {
        # Round 1: return a tool_call
        return [pscustomobject]@{
            choices = @(
                [pscustomobject]@{
                    message = [pscustomobject]@{
                        role = 'assistant'
                        content = $null
                        tool_calls = @(
                            [pscustomobject]@{
                                id = 'call_test_1'
                                type = 'function'
                                function = [pscustomobject]@{
                                    name = 'get_system_metrics'
                                    arguments = '{}'
                                }
                            }
                        )
                    }
                }
            )
        }
    } else {
        # Round 2: return final answer
        return [pscustomobject]@{
            choices = @(
                [pscustomobject]@{
                    message = [pscustomobject]@{
                        role = 'assistant'
                        content = 'FINAL_ANSWER_AFTER_TOOL'
                        tool_calls = $null
                    }
                }
            )
        }
    }
}
try {
    $mrResult = Invoke-AgenticLoop -SystemPrompt 'sys' -UserPrompt 'usr' -Tools $script:ToolDefinitions
    Write-Test -Name 'Multi-round loop returns final answer' -Pass ($mrResult -eq 'FINAL_ANSWER_AFTER_TOOL') -Detail "Rounds=$($script:MockRound) Result=$mrResult"
} catch {
    Write-Test -Name 'Multi-round loop returns final answer' -Pass $false -Detail $_.Exception.Message
}

# ---------------------------------------------------------------
Write-Host ''
Write-Host '=================================================' -ForegroundColor Cyan
Write-Host "  Total : $script:Total"
Write-Host "  Passed: $script:Passed"
Write-Host "  Failed: $script:Failed"
Write-Host '=================================================' -ForegroundColor Cyan
if ($script:Failed -gt 0) { exit 1 } else { exit 0 }
