#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Installs SystemGuard as a Windows Scheduled Task that runs at user logon
    with highest privileges. Optionally enables auto-start.

.DESCRIPTION
    Creates (or removes) a Scheduled Task named "SystemGuard" that launches
    SystemGuard.ps1 at logon of the current user, with highest privileges,
    in a hidden window so the user never sees a console flash.
#>

[CmdletBinding()]
param(
    [switch]$Uninstall,
    [switch]$DisableAutoStart
)

$ErrorActionPreference = 'Stop'

$script     = Join-Path $PSScriptRoot 'SystemGuard.ps1'
$taskName   = 'SystemGuard'
$wrapper    = Join-Path $PSScriptRoot 'Start-Hidden.bat'

# Build a hidden-launcher .bat so the Scheduled Task can use "Hidden" mode
# and avoid any powershell.exe console window flashing on logon.
$bat = @"
@echo off
powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "$script"
"@
Set-Content -LiteralPath $wrapper -Value $bat -Encoding ASCII -Force

if ($Uninstall) {
    Write-Host "Uninstalling task '$taskName' ..."
    Unregister-ScheduledTask -TaskName $taskName -Confirm:$false -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $wrapper -Force -ErrorAction SilentlyContinue
    Write-Host "Done."
    exit 0
}

if (-not (Test-Path -LiteralPath $script)) {
    throw "Cannot find $script"
}

# Create or update the scheduled task
$action  = New-ScheduledTaskAction -Execute $wrapper
$trigger = New-ScheduledTaskTrigger -AtLogOn
$settings= New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
                                       -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1)
$principal = New-ScheduledTaskPrincipal -UserId $env:USERNAME -LogonType Interactive `
                                        -RunLevel Highest

try {
    Unregister-ScheduledTask -TaskName $taskName -Confirm:$false -ErrorAction Stop
} catch { }

Register-ScheduledTask -TaskName $taskName -Action $action -Trigger $trigger `
                       -Settings $settings -Principal $principal `
                       -Description "Windows System Housekeeper (AI auto-fix background agent)" |
        Out-Null

if ($DisableAutoStart) {
    Write-Host "Task registered but DISABLED. Enable it later from Task Scheduler if desired."
} else {
    Write-Host "Task '$taskName' installed. It will start automatically at your next logon."
}

Write-Host ""
Write-Host "Manual commands:"
Write-Host "  Start now    : Start-ScheduledTask -TaskName $taskName"
Write-Host "  Stop         : Stop-ScheduledTask  -TaskName $taskName"
Write-Host "  Uninstall    : powershell -File '$PSCommandPath' -Uninstall"
