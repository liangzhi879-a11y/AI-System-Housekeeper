#Requires -Version 5.1
<#
.SYNOPSIS
    TUI log viewer for SystemGuard with search and level filtering.
.DESCRIPTION
    Launched by SystemGuard.ps1 Open-LogFolder via Start-Process.
    Replaces the old "open Explorer" behaviour with an interactive
    console viewer that supports:
      * View today's log (or pick another date)
      * Search by keyword (case-insensitive substring match)
      * Filter by log level (INFO/WARN/ERROR/AI/FIX/DEBUG)
      * Colour-coded output
      * PageUp/PageDown/arrow scrolling; Q to quit
    Pure ASCII file; Chinese strings inline. No WinForms.
#>
[CmdletBinding()]
param(
    [string]$LogDir = 'C:\ProgramData\SystemGuard\Logs'
)

$ErrorActionPreference = 'Stop'

# ============================================================================
# CONSOLE ENCODING + FOREGROUND
# ============================================================================
try {
    [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
    [Console]::InputEncoding  = [System.Text.Encoding]::UTF8
    $OutputEncoding = [System.Text.Encoding]::UTF8
    chcp 65001 > $null
} catch { }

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
# STATE
# ============================================================================
$script:LogDir        = $LogDir
$script:SelectedDate  = (Get-Date -Format 'yyyy-MM-dd')
$script:SearchKeyword = ''
$script:LevelFilter   = 'ALL'   # ALL | INFO | WARN | ERROR | AI | FIX | DEBUG
$script:ScrollOffset  = 0
$script:FilteredLines = @()

# ============================================================================
# HELPERS
# ============================================================================
function Get-AvailableLogDates {
    Get-ChildItem -LiteralPath $script:LogDir -Filter '*.log' -ErrorAction SilentlyContinue |
        Sort-Object Name -Descending |
        ForEach-Object { [System.IO.Path]::GetFileNameWithoutExtension($_.Name) }
}

function Get-LevelColor {
    param([string]$Level)
    switch ($Level) {
        'ERROR' { 'Red' }
        'WARN'  { 'Yellow' }
        'AI'    { 'Cyan' }
        'FIX'   { 'Green' }
        'DEBUG' { 'DarkGray' }
        default { 'White' }
    }
}

function Load-AndFilterLog {
    $path = Join-Path $script:LogDir "$($script:SelectedDate).log"
    if (-not (Test-Path -LiteralPath $path)) {
        $script:FilteredLines = @()
        return
    }
    $raw = Get-Content -LiteralPath $path -Encoding UTF8 -ErrorAction SilentlyContinue
    if (-not $raw) { $script:FilteredLines = @(); return }

    $lines = @($raw)
    # Level filter
    if ($script:LevelFilter -ne 'ALL') {
        $pattern = "\[$script:LevelFilter\]"
        $lines = @($lines | Where-Object { $_ -match $pattern })
    }
    # Keyword search (case-insensitive)
    if ($script:SearchKeyword) {
        $kw = [System.Text.RegularExpressions.Regex]::Escape($script:SearchKeyword)
        $lines = @($lines | Where-Object { $_ -match "(?i)$kw" })
    }
    $script:FilteredLines = $lines
    $script:ScrollOffset  = 0
}

function Get-ConsoleHeight {
    try { return [Console]::WindowHeight } catch { return 50 }
}

function Show-Header {
    Clear-Host
    $date   = $script:SelectedDate
    $level  = $script:LevelFilter
    $search = if ($script:SearchKeyword) { $script:SearchKeyword } else { '(none)' }
    $count  = $script:FilteredLines.Count

    Write-Host "=== SystemGuard Log Viewer ===" -ForegroundColor White
    Write-Host "Date    : $date"
    Write-Host "Level   : $level"
    Write-Host "Search  : $search"
    Write-Host "Matches : $count line(s)"
    Write-Host "-------------------------------------------"
    Write-Host "[S] Search  [F] Level filter  [D] Date  [C] Clear  [Q] Quit"
    Write-Host "Arrows/PageUp/PageDown to scroll."
    Write-Host "-------------------------------------------"
}

function Show-LogPage {
    $consoleHeight = Get-ConsoleHeight
    # Reserve ~10 lines for header + footer
    $pageHeight = [Math]::Max(5, $consoleHeight - 12)
    $total = $script:FilteredLines.Count
    if ($total -eq 0) {
        Write-Host "(no matching log lines)" -ForegroundColor DarkGray
        return
    }

    # Clamp scroll offset
    $maxOffset = [Math]::Max(0, $total - $pageHeight)
    if ($script:ScrollOffset -lt 0) { $script:ScrollOffset = 0 }
    if ($script:ScrollOffset -gt $maxOffset) { $script:ScrollOffset = $maxOffset }

    $end = [Math]::Min($script:ScrollOffset + $pageHeight, $total)
    for ($i = $script:ScrollOffset; $i -lt $end; $i++) {
        $line = $script:FilteredLines[$i]
        # Extract level token [YYYY-MM-DD HH:MM:SS.fff] [LEVEL] ...
        $level = 'INFO'
        if ($line -match '\]\s+\[(INFO|WARN|ERROR|AI|FIX|DEBUG)\]\s') {
            $level = $matches[1]
        }
        $color = Get-LevelColor -Level $level
        Write-Host $line -ForegroundColor $color
    }
    Write-Host "-------------------------------------------"
    Write-Host "Lines $($script:ScrollOffset + 1)-$end of $total" -ForegroundColor DarkGray
}

function Prompt-Search {
    Write-Host ""
    $kw = Read-Host "Enter search keyword (empty to clear)"
    if ($kw) {
        $script:SearchKeyword = $kw.Trim()
    } else {
        $script:SearchKeyword = ''
    }
    Load-AndFilterLog
}

function Prompt-LevelFilter {
    Write-Host ""
    Write-Host "Available levels: ALL INFO WARN ERROR AI FIX DEBUG"
    $lv = Read-Host "Enter level (default ALL)"
    $lv = $lv.Trim().ToUpper()
    if ($lv -in @('ALL','INFO','WARN','ERROR','AI','FIX','DEBUG')) {
        $script:LevelFilter = $lv
    } else {
        $script:LevelFilter = 'ALL'
    }
    Load-AndFilterLog
}

function Prompt-Date {
    Write-Host ""
    $dates = Get-AvailableLogDates
    if ($dates.Count -eq 0) {
        Write-Host "No log files found in $script:LogDir" -ForegroundColor Yellow
        Start-Sleep -Seconds 2
        return
    }
    Write-Host "Available dates (most recent first):"
    for ($i = 0; $i -lt $dates.Count; $i++) {
        Write-Host ("  {0,2}. {1}" -f ($i + 1), $dates[$i])
    }
    $choice = Read-Host "Pick number (Enter = today)"
    if (-not $choice) {
        $script:SelectedDate = (Get-Date -Format 'yyyy-MM-dd')
    } else {
        $idx = 0
        if ([int]::TryParse($choice, [ref]$idx) -and $idx -ge 1 -and $idx -le $dates.Count) {
            $script:SelectedDate = $dates[$idx - 1]
        }
    }
    Load-AndFilterLog
}

function Read-Key {
    $info = [Console]::ReadKey($true)
    return $info.Key, $info.KeyChar
}

# ============================================================================
# MAIN LOOP
# ============================================================================
Load-AndFilterLog

while ($true) {
    Show-Header
    Show-LogPage
    Write-Host ""
    Write-Host "Press a key: S/F/D/C/Q or arrows to scroll" -NoNewline -ForegroundColor DarkGray
    $key, $ch = Read-Key
    $chUp = ('' + $ch).ToUpper()

    switch ($chUp) {
        'S' { Prompt-Search }
        'F' { Prompt-LevelFilter }
        'D' { Prompt-Date }
        'C' { $script:SearchKeyword = ''; $script:LevelFilter = 'ALL'; Load-AndFilterLog }
        'Q' { Clear-Host; Write-Host "Log viewer closed."; exit 0 }
        default {
            # Scroll keys
            switch ($key) {
                'UpArrow'        { $script:ScrollOffset-- }
                'DownArrow'      { $script:ScrollOffset++ }
                'PageUp'         { $script:ScrollOffset -= 10 }
                'PageDown'       { $script:ScrollOffset += 10 }
                'Home'           { $script:ScrollOffset = 0 }
                'End'            { $script:ScrollOffset = [int]::MaxValue }
                default { }
            }
        }
    }
}
