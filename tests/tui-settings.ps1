#Requires -Version 5.1
<#
.SYNOPSIS
    Single-window TUI for model settings (API endpoint, model, key).
.DESCRIPTION
    Allows the user to customize the AI model configuration at runtime:
      1. API endpoint (any OpenAI-compatible endpoint)
      2. Model name
      3. API key
      4. Test connection (sends a minimal request to verify)
      5. Save to config.json and exit
      6. Exit without saving

    Launched by SystemGuard.ps1 Invoke-ModelSettings via Start-Process.
    The console window IS the UI - no WinForms, no focus issues.

    ENCODING DESIGN: This .ps1 file is intentionally PURE ASCII. All Chinese
    user-facing strings are inline (small enough to not warrant a separate
    JSON file). PS 5.1 UTF-8/BOM handling is avoided.
#>
[CmdletBinding()]
param(
    [string]$ConfigFile = 'C:\ProgramData\SystemGuard\config.json'
)

$ErrorActionPreference = 'Stop'

# ============================================================================
# CONSOLE ENCODING - force UTF-8 for console I/O
# ============================================================================
try {
    [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
    [Console]::InputEncoding  = [System.Text.Encoding]::UTF8
    $OutputEncoding = [System.Text.Encoding]::UTF8
    chcp 65001 > $null
} catch { }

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
# CONFIG LOADING (mirrors SystemGuard.ps1 Load-Configuration)
# ============================================================================
$AppRoot      = 'C:\ProgramData\SystemGuard'
$LogDir       = Join-Path $AppRoot 'Logs'
$DefaultConfig = [ordered]@{
    ApiEndpoint   = 'https://api.minimaxi.com/v1'
    ApiKey        = ''
    Model         = 'MiniMax-M3'
}

$config = [ordered]@{
    ApiEndpoint   = $DefaultConfig.ApiEndpoint
    ApiKey        = $DefaultConfig.ApiKey
    Model         = $DefaultConfig.Model
}

if (Test-Path -LiteralPath $ConfigFile) {
    try {
        $loaded = Get-Content -LiteralPath $ConfigFile -Raw -Encoding UTF8 | ConvertFrom-Json
        foreach ($p in $loaded.PSObject.Properties) {
            if ($config.Contains($p.Name)) {
                $config[$p.Name] = $p.Value
            }
        }
    } catch { }
}

# Env vars override file (but user can still change them in the TUI)
$envKey      = $env:MiniMax_API_KEY
$envEndpoint = $env:MiniMax_API_ENDPOINT
if ($envKey)      { $config['ApiKey']      = $envKey }
if ($envEndpoint) { $config['ApiEndpoint'] = $envEndpoint }

# Track if env vars are active (affects display + save behavior)
$hasEnvKey      = [bool]$envKey
$hasEnvEndpoint = [bool]$envEndpoint

# ============================================================================
# LOGGING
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
# TEST CONNECTION - sends a minimal chat completion request
# ============================================================================
function Test-Connection {
    param([string]$Endpoint, [string]$Key, [string]$ModelName)

    if (-not $Key) {
        Write-Host "    ERROR: API key is empty. Set it first (option 3)." -ForegroundColor Red
        return $false
    }

    $url = "$($Endpoint.TrimEnd('/'))/chat/completions"
    $body = @{
        model       = $ModelName
        max_tokens  = 5
        messages    = @(
            @{ role = 'user'; content = 'Reply with just: OK' }
        )
    } | ConvertTo-Json -Depth 5

    $headers = @{
        'Authorization' = "Bearer $Key"
        'Content-Type'  = 'application/json; charset=utf-8'
        'Accept'        = 'application/json'
    }

    # Use UTF-8 byte array to avoid PS 5.1 cp936 encoding issue
    $bodyBytes = [System.Text.Encoding]::UTF8.GetBytes($body)

    Write-Host "    Sending test request to $url ..." -ForegroundColor DarkGray
    try {
        $resp = Invoke-RestMethod -Uri $url -Method Post -Headers $headers `
                                  -Body $bodyBytes -TimeoutSec 30 -ErrorAction Stop
        if ($resp.choices -and $resp.choices[0].message) {
            $reply = $resp.choices[0].message.content
            Write-Host "    SUCCESS: Connection OK. Model replied: '$reply'" -ForegroundColor Green
            Write-TuiLog -Level INFO -Message "Model settings test connection OK" -Detail "$Endpoint / $ModelName"
            return $true
        } else {
            Write-Host "    WARNING: Got response but unexpected shape." -ForegroundColor Yellow
            return $false
        }
    } catch {
        $errMsg = $_.Exception.Message
        Write-Host "    FAILED: $errMsg" -ForegroundColor Red
        Write-TuiLog -Level WARN -Message "Model settings test connection failed" -Detail $errMsg
        return $false
    }
}

# ============================================================================
# SAVE CONFIG - merges our 3 keys back into the full config.json
# ============================================================================
function Save-Config {
    param([hashtable]$NewValues)

    # Read the full existing config (to preserve other keys like DryRun, CooldownSeconds, etc.)
    $fullConfig = [ordered]@{}
    if (Test-Path -LiteralPath $ConfigFile) {
        try {
            $existing = Get-Content -LiteralPath $ConfigFile -Raw -Encoding UTF8 | ConvertFrom-Json
            foreach ($p in $existing.PSObject.Properties) {
                $fullConfig[$p.Name] = $p.Value
            }
        } catch { }
    }

    # Override with new values
    foreach ($k in $NewValues.Keys) {
        $fullConfig[$k] = $NewValues[$k]
    }

    # Write back
    $json = $fullConfig | ConvertTo-Json -Depth 5
    try {
        $json | Set-Content -LiteralPath $ConfigFile -Encoding UTF8
        Write-Host "    Saved to $ConfigFile" -ForegroundColor Green
        Write-TuiLog -Level INFO -Message "Model settings saved" -Detail "Endpoint=$($NewValues.ApiEndpoint) Model=$($NewValues.Model)"
        return $true
    } catch {
        Write-Host "    ERROR saving: $($_.Exception.Message)" -ForegroundColor Red
        return $false
    }
}

# ============================================================================
# DISPLAY HELPERS
# ============================================================================
function Show-Bar($color = 'Cyan', $char = '=') {
    $w = [Math]::Max(50, [Console]::WindowWidth - 2)
    Write-Host ($char * $w) -ForegroundColor $color
}

function Show-CurrentConfig {
    Write-Host ""
    Write-Host "  Current Config:" -ForegroundColor Cyan
    Write-Host "    API Endpoint: " -NoNewline -ForegroundColor White
    Write-Host $config.ApiEndpoint -ForegroundColor Green
    Write-Host "    Model Name:   " -NoNewline -ForegroundColor White
    Write-Host $config.Model -ForegroundColor Green

    Write-Host "    API Key:      " -NoNewline -ForegroundColor White
    if ($config.ApiKey) {
        $masked = $config.ApiKey.Substring(0, [Math]::Min(4, $config.ApiKey.Length)) + '***(' + $config.ApiKey.Length + ' chars)'
        Write-Host $masked -ForegroundColor Green
    } else {
        Write-Host "(not set)" -ForegroundColor Red
    }

    if ($hasEnvKey) {
        Write-Host "    [Note: MiniMax_API_KEY env var is active - overrides file]" -ForegroundColor Yellow
    }
    if ($hasEnvEndpoint) {
        Write-Host "    [Note: MiniMax_API_ENDPOINT env var is active - overrides file]" -ForegroundColor Yellow
    }
    Write-Host ""
}

# ============================================================================
# MAIN LOOP
# ============================================================================
$changed = $false
$running = $true

while ($running) {
    Clear-Host
    Show-Bar 'Cyan'
    Write-Host "  SystemGuard - Model Settings" -ForegroundColor Cyan
    Show-Bar 'Cyan'

    Show-CurrentConfig

    Write-Host "  Select an option:" -ForegroundColor Yellow
    Write-Host "    [1] API Endpoint"
    Write-Host "    [2] Model Name"
    Write-Host "    [3] API Key"
    Write-Host "    [4] Test Connection"
    Write-Host "    [5] Save & Exit"
    Write-Host "    [6] Exit without saving"
    Write-Host ""
    $choice = Read-Host "  Option (1-6)"

    switch ($choice) {
        '1' {
            Write-Host ""
            Write-Host "  Current: $($config.ApiEndpoint)" -ForegroundColor DarkGray
            $new = Read-Host "  New API Endpoint (Enter to keep current)"
            if ($new.Trim()) {
                $config.ApiEndpoint = $new.Trim()
                $changed = $true
                Write-Host "  Updated." -ForegroundColor Green
            } else {
                Write-Host "  No change." -ForegroundColor DarkGray
            }
            Start-Sleep -Seconds 1
        }
        '2' {
            Write-Host ""
            Write-Host "  Current: $($config.Model)" -ForegroundColor DarkGray
            $new = Read-Host "  New Model Name (Enter to keep current)"
            if ($new.Trim()) {
                $config.Model = $new.Trim()
                $changed = $true
                Write-Host "  Updated." -ForegroundColor Green
            } else {
                Write-Host "  No change." -ForegroundColor DarkGray
            }
            Start-Sleep -Seconds 1
        }
        '3' {
            Write-Host ""
            Write-Host "  Current key length: $($config.ApiKey.Length) chars" -ForegroundColor DarkGray
            Write-Host "  (Input will be hidden)" -ForegroundColor DarkGray
            $sec = Read-Host "  New API Key" -AsSecureString
            $plain = [Runtime.InteropServices.Marshal]::PtrToStringAuto(
                        [Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec))
            if ($plain) {
                $config.ApiKey = $plain
                $changed = $true
                Write-Host "  Updated (key length: $($plain.Length) chars)." -ForegroundColor Green
            } else {
                Write-Host "  No change." -ForegroundColor DarkGray
            }
            Start-Sleep -Seconds 1
        }
        '4' {
            Write-Host ""
            Show-Bar 'Yellow' '-'
            Write-Host "  Testing connection..." -ForegroundColor Yellow
            Show-Bar 'Yellow' '-'
            Test-Connection -Endpoint $config.ApiEndpoint -Key $config.ApiKey -ModelName $config.Model | Out-Null
            Write-Host ""
            Write-Host "  Press any key to continue..." -ForegroundColor DarkGray
            [void][Console]::ReadKey($true)
        }
        '5' {
            Write-Host ""
            if ($changed) {
                Show-Bar 'Green' '-'
                Write-Host "  Saving..." -ForegroundColor Green
                Show-Bar 'Green' '-'

                $saveValues = [ordered]@{
                    ApiEndpoint = $config.ApiEndpoint
                    ApiKey      = $config.ApiKey
                    Model       = $config.Model
                }

                Save-Config -NewValues $saveValues | Out-Null

                # P5.6: Auto-sync env vars so the agent picks up the new config
                # immediately on next restart (scheduled task runs as SYSTEM
                # and inherits Machine-level env vars). User-level is set
                # first (always works); Machine-level requires admin.
                Write-Host ""
                Write-Host "  Syncing environment variables..." -ForegroundColor Cyan
                try {
                    [System.Environment]::SetEnvironmentVariable('MiniMax_API_KEY', $config.ApiKey, 'User')
                    [System.Environment]::SetEnvironmentVariable('MiniMax_API_ENDPOINT', $config.ApiEndpoint, 'User')
                    Write-Host "    User-level synced." -ForegroundColor Green
                } catch {
                    Write-Host "    WARNING: Failed User-level sync: $($_.Exception.Message)" -ForegroundColor Yellow
                }
                try {
                    [System.Environment]::SetEnvironmentVariable('MiniMax_API_KEY', $config.ApiKey, 'Machine')
                    [System.Environment]::SetEnvironmentVariable('MiniMax_API_ENDPOINT', $config.ApiEndpoint, 'Machine')
                    Write-Host "    Machine-level synced." -ForegroundColor Green
                } catch {
                    Write-Host "    Note: Machine-level sync skipped (admin required)." -ForegroundColor DarkGray
                    Write-Host "    User-level env vars will still take effect on restart." -ForegroundColor DarkGray
                }
            } else {
                Write-Host "  No changes to save." -ForegroundColor DarkGray
            }
            $running = $false
        }
        '6' {
            $running = $false
        }
        default {
            Write-Host "  Invalid option. Please enter 1-6." -ForegroundColor Red
            Start-Sleep -Seconds 1
        }
    }
}

Write-Host ""
Show-Bar 'DarkGray'
Write-Host "  Press any key to close..." -ForegroundColor DarkGray
[void][Console]::ReadKey($true)
