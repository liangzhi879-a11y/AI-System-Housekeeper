#Requires -Version 5.1
#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Cleanup script for leftover ClaudeSystemAgent artifacts after migration
    to SystemGuard.
.DESCRIPTION
    Scans for and optionally removes:
      1. Old scheduled tasks named "ClaudeSystemAgent*" (or similar legacy names)
      2. Old script directory C:\Tools\ClaudeSystemAgent\
      3. Start Menu / Desktop shortcuts pointing to old paths
      4. Old registry entries under HKLM\SOFTWARE\ClaudeSystemAgent
    Safe by default: shows what would be removed, asks for confirmation,
    supports -DryRun to preview without deleting anything.
.NOTES
    Run as Administrator. Does NOT touch C:\ProgramData\SystemGuard (the
    current data directory) or C:\Tools\SystemGuard (current install).
#>
[CmdletBinding()]
param(
    [switch]$DryRun,
    [switch]$Force   # skip confirmation prompts
)

$ErrorActionPreference = 'Continue'

function Write-Step  { param([string]$Msg) Write-Host "[*] $Msg" -ForegroundColor Cyan }
function Write-Found { param([string]$Msg) Write-Host "    [FOUND] $Msg" -ForegroundColor Yellow }
function Write-Removed { param([string]$Msg) Write-Host "    [REMOVED] $Msg" -ForegroundColor Green }
function Write-Skip  { param([string]$Msg) Write-Host "    [SKIP] $Msg" -ForegroundColor DarkGray }
function Write-Dry   { param([string]$Msg) Write-Host "    [DRYRUN] $Msg" -ForegroundColor Magenta }

$oldTaskPatterns = @('ClaudeSystemAgent*', 'SystemAgent*')
$oldScriptDir    = 'C:\Tools\ClaudeSystemAgent'
$oldRegKey       = 'HKLM:\SOFTWARE\ClaudeSystemAgent'
$shortcutLocations = @(
    "$env:ProgramData\Microsoft\Windows\Start Menu\Programs",
    "$env:APPDATA\Microsoft\Windows\Start Menu\Programs",
    "$env:USERPROFILE\Desktop",
    "$env:PUBLIC\Desktop"
)

# ============================================================================
# 1. Old scheduled tasks
# ============================================================================
Write-Step "Scanning for old scheduled tasks..."
$oldTasks = @()
foreach ($pattern in $oldTaskPatterns) {
    $tasks = Get-ScheduledTask -TaskName $pattern -ErrorAction SilentlyContinue |
        Where-Object { $_.TaskName -notlike 'SystemGuard*' }
    foreach ($t in $tasks) {
        $oldTasks += $t
        Write-Found "Task: $($t.TaskName)"
    }
}
if ($oldTasks.Count -eq 0) { Write-Skip "No old scheduled tasks found" }

# ============================================================================
# 2. Old script directory
# ============================================================================
Write-Step "Scanning for old script directory..."
if (Test-Path -LiteralPath $oldScriptDir) {
    Write-Found "Directory: $oldScriptDir"
    $oldScriptDirExists = $true
} else {
    Write-Skip "No old script directory at $oldScriptDir"
    $oldScriptDirExists = $false
}

# ============================================================================
# 3. Shortcuts pointing to old paths
# ============================================================================
Write-Step "Scanning for shortcuts referencing old paths..."
$oldShortcuts = @()
foreach ($loc in $shortcutLocations) {
    if (-not (Test-Path -LiteralPath $loc)) { continue }
    $links = Get-ChildItem -LiteralPath $loc -Filter '*.lnk' -Recurse -ErrorAction SilentlyContinue
    foreach ($link in $links) {
        try {
            $shell = New-Object -ComObject WScript.Shell
            $target = $shell.CreateShortcut($link.FullName).TargetPath
            if ($target -and ($target -like '*ClaudeSystemAgent*' -or $target -like '*\SystemAgent.ps1')) {
                $oldShortcuts += $link.FullName
                Write-Found "Shortcut: $($link.FullName) -> $target"
            }
        } catch { }
    }
}
if ($oldShortcuts.Count -eq 0) { Write-Skip "No old shortcuts found" }

# ============================================================================
# 4. Old registry entries
# ============================================================================
Write-Step "Scanning for old registry entries..."
if (Test-Path -LiteralPath $oldRegKey) {
    Write-Found "Registry: $oldRegKey"
    $oldRegExists = $true
} else {
    Write-Skip "No old registry key at $oldRegKey"
    $oldRegExists = $false
}

# ============================================================================
# Summary + Confirmation
# ============================================================================
$totalFound = $oldTasks.Count + $oldShortcuts.Count + `
              ([int]$oldScriptDirExists) + ([int]$oldRegExists)

Write-Host ""
if ($totalFound -eq 0) {
    Write-Host "=== Nothing to clean up. System is tidy. ===" -ForegroundColor Green
    exit 0
}

Write-Host "=== Summary: $totalFound item(s) found ===" -ForegroundColor Cyan
Write-Host "  - Scheduled tasks : $($oldTasks.Count)"
Write-Host "  - Script directory: $([int]$oldScriptDirExists)"
Write-Host "  - Shortcuts       : $($oldShortcuts.Count)"
Write-Host "  - Registry keys   : $([int]$oldRegExists)"
Write-Host ""

if ($DryRun) {
    Write-Host "[DRYRUN] No changes made. Re-run without -DryRun to remove." -ForegroundColor Magenta
    exit 0
}

if (-not $Force) {
    $ans = Read-Host "Remove all $totalFound item(s)? (yes/no)"
    if ($ans -ne 'yes') {
        Write-Host "Aborted. No changes made." -ForegroundColor Yellow
        exit 0
    }
}

# ============================================================================
# Removal
# ============================================================================
foreach ($t in $oldTasks) {
    try {
        Unregister-ScheduledTask -TaskName $t.TaskName -Confirm:$false -ErrorAction Stop
        Write-Removed "Task: $($t.TaskName)"
    } catch {
        Write-Skip "Failed to remove task $($t.TaskName): $_"
    }
}

if ($oldScriptDirExists) {
    try {
        Remove-Item -LiteralPath $oldScriptDir -Recurse -Force -ErrorAction Stop
        Write-Removed "Directory: $oldScriptDir"
    } catch {
        Write-Skip "Failed to remove $oldScriptDir : $_"
    }
}

foreach ($sc in $oldShortcuts) {
    try {
        Remove-Item -LiteralPath $sc -Force -ErrorAction Stop
        Write-Removed "Shortcut: $sc"
    } catch {
        Write-Skip "Failed to remove shortcut $sc : $_"
    }
}

if ($oldRegExists) {
    try {
        Remove-Item -LiteralPath $oldRegKey -Recurse -Force -ErrorAction Stop
        Write-Removed "Registry: $oldRegKey"
    } catch {
        Write-Skip "Failed to remove $oldRegKey : $_"
    }
}

Write-Host ""
Write-Host "=== Cleanup complete ===" -ForegroundColor Green
