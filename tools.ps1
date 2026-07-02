#Requires -Version 5.1
<#
.SYNOPSIS
    Diagnostic tools for SystemGuard Agentic Loop.
.DESCRIPTION
    Loaded by SystemGuard.ps1. Provides 10 tools that the AI can invoke
    via OpenAI function-calling to inspect system state.
    All tools are DIAGNOSTIC (read-only) except propose_fix which returns
    a proposal string for user confirmation.
.NOTES
    PowerShell 5.1 compatible. Pure ASCII. Set-StrictMode -Version Latest safe.
    Expects to be dot-sourced by SystemGuard.ps1 which provides:
      - Write-AgentLog (function)
      - $script:AppRoot (string)
      - Set-StrictMode -Version Latest (already active)
      - $ErrorActionPreference = 'Stop' (already active)
#>

# ============================================================================
# Tool Schema Definitions (OpenAI function-calling format)
# ============================================================================
$script:ToolDefinitions = @(
    # 1. get_system_metrics
    @{
        type = 'function'
        function = @{
            name = 'get_system_metrics'
            description = 'Get overall system metrics: CPU usage %, available/total memory MB, disk free space per drive, total handles/threads/processes, and uptime.'
            parameters = @{
                type = 'object'
                properties = @{}
            }
        }
    }
    # 2. get_top_processes
    @{
        type = 'function'
        function = @{
            name = 'get_top_processes'
            description = 'Get top N processes sorted by CPU or memory usage. Useful for identifying resource hogs.'
            parameters = @{
                type = 'object'
                properties = @{
                    count   = @{ type = 'integer'; description = 'Number of processes to return (default 5, max 20)' }
                    sort_by = @{ type = 'string'; enum = @('cpu','memory'); description = "Sort criterion (default 'memory')" }
                }
            }
        }
    }
    # 3. get_process_detail
    @{
        type = 'function'
        function = @{
            name = 'get_process_detail'
            description = 'Get detailed information for a single process: threads, handles, modules count, working set, CPU time, start time, and executable path. Provide pid OR name.'
            parameters = @{
                type = 'object'
                properties = @{
                    pid  = @{ type = 'integer'; description = 'Process ID to look up' }
                    name = @{ type = 'string'; description = 'Process name to look up (without .exe). Used if pid is not provided.' }
                }
            }
        }
    }
    # 4. check_hung_windows
    @{
        type = 'function'
        function = @{
            name = 'check_hung_windows'
            description = 'Detect hung (unresponsive) top-level windows using the Win32 IsHungAppWindow API. Returns window titles and owning process info.'
            parameters = @{
                type = 'object'
                properties = @{}
            }
        }
    }
    # 5. read_event_log
    @{
        type = 'function'
        function = @{
            name = 'read_event_log'
            description = 'Read recent events from a Windows Event Log. Levels: 1=Critical, 2=Error, 3=Warning, 4=Information.'
            parameters = @{
                type = 'object'
                properties = @{
                    log_name = @{ type = 'string'; description = "Event log name (default 'System')" }
                    count    = @{ type = 'integer'; description = 'Number of events to return (default 10, max 50)' }
                    level    = @{ type = 'array'; items = @{ type = 'integer' }; description = 'Event levels to include (default [1,2,3] = Critical,Error,Warning)' }
                }
            }
        }
    }
    # 6. get_service_status
    @{
        type = 'function'
        function = @{
            name = 'get_service_status'
            description = 'List Windows services with optional filtering by name pattern and/or state. Returns name, status, start type, and dependent service count.'
            parameters = @{
                type = 'object'
                properties = @{
                    name  = @{ type = 'string'; description = 'Filter by service name or display name (wildcard match)' }
                    state = @{ type = 'string'; enum = @('Running','Stopped'); description = 'Filter by service state' }
                }
            }
        }
    }
    # 7. get_disk_info
    @{
        type = 'function'
        function = @{
            name = 'get_disk_info'
            description = 'Get disk space information for logical drives and SMART health status for physical disks.'
            parameters = @{
                type = 'object'
                properties = @{
                    drive = @{ type = 'string'; description = "Filter by drive letter, e.g. 'C:' (optional)" }
                }
            }
        }
    }
    # 8. get_network_state
    @{
        type = 'function'
        function = @{
            name = 'get_network_state'
            description = 'Get network diagnostics: DNS resolution, ping latency, active network adapters, and default gateway.'
            parameters = @{
                type = 'object'
                properties = @{
                    host = @{ type = 'string'; description = "Host to ping and resolve (default '8.8.8.8')" }
                }
            }
        }
    }
    # 9. run_diagnostic_cmd
    @{
        type = 'function'
        function = @{
            name = 'run_diagnostic_cmd'
            description = 'Run one pre-approved safe diagnostic command. The command MUST be exactly one of: ipconfig /all, systeminfo, tasklist /svc, netstat -ano, whoami /priv. Any other command is rejected.'
            parameters = @{
                type = 'object'
                properties = @{
                    command = @{ type = 'string'; description = 'The exact command string to run. Must be one of the whitelisted commands.' }
                }
                required = @('command')
            }
        }
    }
    # 10. propose_fix
    @{
        type = 'function'
        function = @{
            name = 'propose_fix'
            description = 'Propose a fix script for the user to review and confirm. Does NOT execute anything. Returns a JSON proposal with description, script, and risk level. The caller must display this to the user for confirmation before executing.'
            parameters = @{
                type = 'object'
                properties = @{
                    description = @{ type = 'string'; description = 'Human-readable description of what the fix does and why' }
                    script      = @{ type = 'string'; description = 'PowerShell script to execute the fix' }
                    risk        = @{ type = 'string'; enum = @('LOW','MEDIUM','HIGH'); description = 'Risk level of the fix' }
                }
                required = @('description','script','risk')
            }
        }
    }
)

# ============================================================================
# Helpers
# ============================================================================

# Truncate output to keep AI context window manageable.
function Out-ToolString {
    param(
        [Parameter(Mandatory)][string]$Text,
        [int]$MaxLen = 4000
    )
    if ($Text.Length -gt $MaxLen) {
        return $Text.Substring(0, $MaxLen) + '...[truncated]'
    }
    return $Text
}

# ============================================================================
# Tool Implementations
# ============================================================================

# ----------------------------------------------------------------------------
# 1. get_system_metrics
# ----------------------------------------------------------------------------
function Get-SystemMetrics {
    param($ToolArgs)
    if ($null -eq $ToolArgs) { $ToolArgs = [pscustomobject]@{} }
    try {
        Write-AgentLog -Level DEBUG -Message 'Tool: get_system_metrics invoked'

        $os = Get-CimInstance Win32_OperatingSystem -ErrorAction Stop

        # CPU load - handle single/multi-processor and null LoadPercentage
        $cpuLoad = $null
        try {
            $cpuObjs = @(Get-CimInstance Win32_Processor -ErrorAction Stop)
            $loads = @($cpuObjs | ForEach-Object { $_.LoadPercentage } | Where-Object { $null -ne $_ })
            if ($loads.Count -gt 0) {
                $cpuLoad = [math]::Round(($loads | Measure-Object -Average).Average, 1)
            }
        } catch { }

        # Disks
        $diskRows = @(
            foreach ($d in (Get-CimInstance Win32_LogicalDisk -Filter 'DriveType=3' -ErrorAction Stop)) {
                $pct = if ($d.Size -gt 0) { [math]::Round($d.FreeSpace / $d.Size * 100, 1) } else { 0 }
                [pscustomobject]@{
                    drive     = $d.DeviceID
                    total_gb  = [math]::Round($d.Size / 1GB, 1)
                    free_gb   = [math]::Round($d.FreeSpace / 1GB, 1)
                    pct_free  = $pct
                }
            }
        )

        # Process aggregates
        $procs = @(Get-Process -ErrorAction Stop)
        $totalHandles = 0
        $totalThreads = 0
        foreach ($p in $procs) {
            try { $totalHandles += $p.HandleCount } catch { }
            try { $totalThreads += $p.Threads.Count } catch { }
        }

        # Uptime
        $uptimeHours = $null
        try {
            $uptimeHours = [math]::Round(((Get-Date) - $os.LastBootUpTime).TotalHours, 1)
        } catch { }

        $result = [pscustomobject]@{
            cpu_pct         = $cpuLoad
            avail_mem_mb    = [math]::Round($os.FreePhysicalMemory / 1024, 1)
            total_mem_mb    = [math]::Round($os.TotalVisibleMemorySize / 1024, 1)
            mem_pct_used    = if ($os.TotalVisibleMemorySize -gt 0) {
                [math]::Round(($os.TotalVisibleMemorySize - $os.FreePhysicalMemory) / $os.TotalVisibleMemorySize * 100, 1)
            } else { 0 }
            uptime_hours    = $uptimeHours
            process_count   = $procs.Count
            handle_count    = $totalHandles
            thread_count    = $totalThreads
            disks           = $diskRows
        }
        $json = $result | ConvertTo-Json -Depth 4
        return (Out-ToolString -Text $json)
    } catch {
        Write-AgentLog -Level ERROR -Message 'get_system_metrics failed' -Detail $_.Exception.Message
        return "ERROR: $($_.Exception.Message)"
    }
}

# ----------------------------------------------------------------------------
# 2. get_top_processes
# ----------------------------------------------------------------------------
function Get-TopProcesses {
    param($ToolArgs)
    if ($null -eq $ToolArgs) { $ToolArgs = [pscustomobject]@{} }
    try {
        Write-AgentLog -Level DEBUG -Message 'Tool: get_top_processes invoked'

        $count = 5
        if ($ToolArgs.PSObject.Properties['count']) { $count = [int]$ToolArgs.count }
        $sortBy = 'memory'
        if ($ToolArgs.PSObject.Properties['sort_by']) { $sortBy = [string]$ToolArgs.sort_by }

        if ($count -lt 1) { $count = 1 }
        if ($count -gt 20) { $count = 20 }
        if ($sortBy -notin @('cpu', 'memory')) { $sortBy = 'memory' }

        $procs = @(Get-Process -ErrorAction Stop)
        if ($sortBy -eq 'cpu') {
            $sorted = $procs | Sort-Object -Property CPU -Descending -ErrorAction SilentlyContinue
        } else {
            $sorted = $procs | Sort-Object -Property WorkingSet -Descending -ErrorAction SilentlyContinue
        }
        $top = $sorted | Select-Object -First $count

        $rows = @(foreach ($p in $top) {
            $cpuSec = 0
            try { if ($null -ne $p.CPU) { $cpuSec = [math]::Round($p.CPU, 2) } } catch { }
            $threadCount = 0
            try { $threadCount = $p.Threads.Count } catch { }
            $handleCount = 0
            try { $handleCount = $p.HandleCount } catch { }
            [pscustomobject]@{
                pid       = $p.Id
                name      = $p.ProcessName
                cpu_s     = $cpuSec
                mem_mb    = [math]::Round($p.WorkingSet / 1MB, 1)
                handles   = $handleCount
                threads   = $threadCount
            }
        })

        if ($rows.Count -eq 0) { return 'No processes found.' }
        $json = ConvertTo-Json -InputObject $rows -Depth 3
        return (Out-ToolString -Text $json)
    } catch {
        Write-AgentLog -Level ERROR -Message 'get_top_processes failed' -Detail $_.Exception.Message
        return "ERROR: $($_.Exception.Message)"
    }
}

# ----------------------------------------------------------------------------
# 3. get_process_detail
# ----------------------------------------------------------------------------
function Get-ProcessDetail {
    param($ToolArgs)
    if ($null -eq $ToolArgs) { $ToolArgs = [pscustomobject]@{} }
    try {
        Write-AgentLog -Level DEBUG -Message 'Tool: get_process_detail invoked'

        $proc = $null
        $hasPid  = ($ToolArgs.PSObject.Properties['pid']  -and $ToolArgs.pid)
        $hasName = ($ToolArgs.PSObject.Properties['name'] -and $ToolArgs.name)

        if ($hasPid) {
            $procId = [int]$ToolArgs.pid
            $proc = Get-Process -Id $procId -ErrorAction Stop
        } elseif ($hasName) {
            $procName = [string]$ToolArgs.name
            $proc = Get-Process -Name $procName -ErrorAction Stop | Select-Object -First 1
        } else {
            return "ERROR: Either 'pid' (int) or 'name' (string) parameter is required."
        }
        if ($null -eq $proc) { return 'ERROR: Process not found.' }

        # Defensive access - many properties throw on protected/system processes
        $startTime = 'access_denied'
        try { $startTime = $proc.StartTime.ToString('s') } catch { }
        $path = 'access_denied'
        try { $path = $proc.Path } catch { }
        $modules = 'access_denied'
        try { $modules = $proc.Modules.Count } catch { }
        $threads = 0
        try { $threads = $proc.Threads.Count } catch { }
        $cpuSec = 0
        try { if ($null -ne $proc.CPU) { $cpuSec = [math]::Round($proc.CPU, 2) } } catch { }
        $handleCount = 0
        try { $handleCount = $proc.HandleCount } catch { }

        $result = [pscustomobject]@{
            pid              = $proc.Id
            name             = $proc.ProcessName
            threads          = $threads
            handles          = $handleCount
            modules          = $modules
            working_set_mb   = [math]::Round($proc.WorkingSet / 1MB, 1)
            cpu_seconds      = $cpuSec
            start_time       = $startTime
            path             = $path
        }
        $json = $result | ConvertTo-Json -Depth 3
        return (Out-ToolString -Text $json)
    } catch {
        Write-AgentLog -Level ERROR -Message 'get_process_detail failed' -Detail $_.Exception.Message
        return "ERROR: $($_.Exception.Message)"
    }
}

# ----------------------------------------------------------------------------
# 4. check_hung_windows
# ----------------------------------------------------------------------------
function Check-HungWindows {
    param($ToolArgs)
    if ($null -eq $ToolArgs) { $ToolArgs = [pscustomobject]@{} }
    try {
        Write-AgentLog -Level DEBUG -Message 'Tool: check_hung_windows invoked'

        $typeName = 'SystemGuardTools.HungWindowChecker'
        if (-not ($typeName -as [type])) {
            $csharp = @'
namespace SystemGuardTools {
    using System;
    using System.Collections.Generic;
    using System.Runtime.InteropServices;
    using System.Text;

    public class HungWindowChecker {
        private static EnumWindowsProc _callback;

        public delegate bool EnumWindowsProc(IntPtr hWnd, IntPtr lParam);

        [DllImport("user32.dll")]
        public static extern bool IsHungAppWindow(IntPtr hWnd);

        [DllImport("user32.dll")]
        public static extern int GetWindowText(IntPtr hWnd, StringBuilder text, int count);

        [DllImport("user32.dll")]
        public static extern int GetWindowThreadProcessId(IntPtr hWnd, out int procId);

        [DllImport("user32.dll")]
        public static extern bool EnumWindows(EnumWindowsProc enumProc, IntPtr lParam);

        public static List<string> FindHungWindows() {
            var hung = new List<string>();
            _callback = delegate(IntPtr hWnd, IntPtr lParam) {
                try {
                    if (IsHungAppWindow(hWnd)) {
                        var sb = new StringBuilder(256);
                        GetWindowText(hWnd, sb, 256);
                        int procId;
                        GetWindowThreadProcessId(hWnd, out procId);
                        string title = sb.ToString();
                        if (string.IsNullOrEmpty(title)) { title = "(no title)"; }
                        hung.Add(procId + "|" + title);
                    }
                } catch { }
                return true;
            };
            EnumWindows(_callback, IntPtr.Zero);
            return hung;
        }
    }
}
'@
            Add-Type -TypeDefinition $csharp -ErrorAction Stop
        }

        $hungList = [SystemGuardTools.HungWindowChecker]::FindHungWindows()
        if ($hungList.Count -eq 0) {
            return 'No hung windows detected.'
        }

        $rows = @(foreach ($entry in $hungList) {
            $parts = $entry -split '\|', 2
            $winPid = [int]$parts[0]
            $title  = if ($parts.Count -gt 1) { $parts[1] } else { '(no title)' }
            $procName = 'unknown'
            try { $procName = (Get-Process -Id $winPid -ErrorAction Stop).ProcessName } catch { }
            [pscustomobject]@{
                pid      = $winPid
                process  = $procName
                title    = $title
            }
        })

        $json = ConvertTo-Json -InputObject $rows -Depth 3
        return (Out-ToolString -Text $json)
    } catch {
        Write-AgentLog -Level ERROR -Message 'check_hung_windows failed' -Detail $_.Exception.Message
        return "ERROR: $($_.Exception.Message)"
    }
}

# ----------------------------------------------------------------------------
# 5. read_event_log
# ----------------------------------------------------------------------------
function Read-EventLog {
    param($ToolArgs)
    if ($null -eq $ToolArgs) { $ToolArgs = [pscustomobject]@{} }
    try {
        Write-AgentLog -Level DEBUG -Message 'Tool: read_event_log invoked'

        $logName = 'System'
        if ($ToolArgs.PSObject.Properties['log_name'] -and $ToolArgs.log_name) {
            $logName = [string]$ToolArgs.log_name
        }
        $count = 10
        if ($ToolArgs.PSObject.Properties['count']) { $count = [int]$ToolArgs.count }
        $level = @(1, 2, 3)
        if ($ToolArgs.PSObject.Properties['level'] -and $ToolArgs.level) {
            $level = @($ToolArgs.level)
        }
        if ($count -lt 1) { $count = 1 }
        if ($count -gt 50) { $count = 50 }

        $filter = @{ LogName = $logName; Level = $level }

        $events = $null
        try {
            $events = Get-WinEvent -FilterHashtable $filter -MaxEvents $count -ErrorAction Stop
        } catch {
            if ($_.Exception.Message -match 'No events were found') {
                return "No events found in log '$logName' matching the filter."
            }
            throw
        }

        $rows = @(foreach ($e in $events) {
            $msg = '(unavailable)'
            try { $msg = $e.Message } catch { }
            if ($msg -isnot [string]) { $msg = ($msg | Out-String) }
            if ($null -ne $msg -and $msg.Length -gt 200) { $msg = $msg.Substring(0, 200) + '...' }
            $evtTime = $null
            try { $evtTime = $e.TimeCreated.ToString('s') } catch { }
            $evtProvider = 'unknown'
            try { $evtProvider = $e.ProviderName } catch { }
            $evtId = 0
            try { $evtId = $e.Id } catch { }
            $evtLevel = '?'
            try { $evtLevel = $e.LevelDisplayName } catch { }
            [pscustomobject]@{
                time     = $evtTime
                provider = $evtProvider
                id       = $evtId
                level    = $evtLevel
                message  = if ($msg) { $msg.Trim() } else { '' }
            }
        })

        if ($rows.Count -eq 0) { return 'No events found.' }
        $json = ConvertTo-Json -InputObject $rows -Depth 3
        return (Out-ToolString -Text $json)
    } catch {
        Write-AgentLog -Level ERROR -Message 'read_event_log failed' -Detail $_.Exception.Message
        return "ERROR: $($_.Exception.Message)"
    }
}

# ----------------------------------------------------------------------------
# 6. get_service_status
# ----------------------------------------------------------------------------
function Get-ServiceStatus {
    param($ToolArgs)
    if ($null -eq $ToolArgs) { $ToolArgs = [pscustomobject]@{} }
    try {
        Write-AgentLog -Level DEBUG -Message 'Tool: get_service_status invoked'

        $nameFilter = $null
        if ($ToolArgs.PSObject.Properties['name'] -and $ToolArgs.name) {
            $nameFilter = [string]$ToolArgs.name
        }
        $stateFilter = $null
        if ($ToolArgs.PSObject.Properties['state'] -and $ToolArgs.state) {
            $stateFilter = [string]$ToolArgs.state
        }

        $services = @(Get-CimInstance Win32_Service -ErrorAction Stop)
        if ($nameFilter) {
            $services = @($services | Where-Object {
                $_.Name -like "*$nameFilter*" -or $_.DisplayName -like "*$nameFilter*"
            })
        }
        if ($stateFilter) {
            $services = @($services | Where-Object { $_.State -eq $stateFilter })
        }

        # Cap output when no filter is applied to avoid huge payloads
        if (-not $nameFilter -and -not $stateFilter -and $services.Count -gt 60) {
            $services = $services | Select-Object -First 60
        }

        $rows = @(foreach ($s in $services) {
            $depCount = 0
            try {
                $svc = Get-Service -Name $s.Name -ErrorAction Stop
                $depCount = @($svc.DependentServices).Count
            } catch { }
            [pscustomobject]@{
                name           = $s.Name
                display_name   = $s.DisplayName
                status         = $s.State
                start_type     = $s.StartMode
                dependent_count = $depCount
            }
        })

        if ($rows.Count -eq 0) { return 'No services found matching the filter.' }
        $json = ConvertTo-Json -InputObject $rows -Depth 3
        return (Out-ToolString -Text $json)
    } catch {
        Write-AgentLog -Level ERROR -Message 'get_service_status failed' -Detail $_.Exception.Message
        return "ERROR: $($_.Exception.Message)"
    }
}

# ----------------------------------------------------------------------------
# 7. get_disk_info
# ----------------------------------------------------------------------------
function Get-DiskInfo {
    param($ToolArgs)
    if ($null -eq $ToolArgs) { $ToolArgs = [pscustomobject]@{} }
    try {
        Write-AgentLog -Level DEBUG -Message 'Tool: get_disk_info invoked'

        $driveFilter = $null
        if ($ToolArgs.PSObject.Properties['drive'] -and $ToolArgs.drive) {
            $driveFilter = [string]$ToolArgs.drive
        }

        $disks = @(Get-CimInstance Win32_LogicalDisk -Filter 'DriveType=3' -ErrorAction Stop)
        if ($driveFilter) {
            $disks = @($disks | Where-Object { $_.DeviceID -like "*$driveFilter*" })
        }

        $diskRows = @(foreach ($d in $disks) {
            $pct = if ($d.Size -gt 0) { [math]::Round($d.FreeSpace / $d.Size * 100, 1) } else { 0 }
            [pscustomobject]@{
                drive      = $d.DeviceID
                total_gb   = [math]::Round($d.Size / 1GB, 1)
                used_gb    = [math]::Round(($d.Size - $d.FreeSpace) / 1GB, 1)
                free_gb    = [math]::Round($d.FreeSpace / 1GB, 1)
                pct_free   = $pct
                filesystem = $d.FileSystem
            }
        })

        # SMART / physical disk health
        $smartRows = @()
        try {
            $physicalDisks = @(Get-PhysicalDisk -ErrorAction Stop)
            $smartRows = @(foreach ($pd in $physicalDisks) {
                $health = 'unknown'
                try { $health = $pd.HealthStatus.ToString() } catch { }
                $operational = 'unknown'
                try { $operational = ($pd.OperationalStatus | ForEach-Object { $_.ToString() }) -join ',' } catch { }
                [pscustomobject]@{
                    device_id      = $pd.DeviceId
                    friendly_name  = $pd.FriendlyName
                    health         = $health
                    operational    = $operational
                    size_gb        = [math]::Round($pd.Size / 1GB, 1)
                }
            })
        } catch { }

        $result = [pscustomobject]@{
            logical_disks  = $diskRows
            physical_disks = $smartRows
        }
        $json = $result | ConvertTo-Json -Depth 4
        return (Out-ToolString -Text $json)
    } catch {
        Write-AgentLog -Level ERROR -Message 'get_disk_info failed' -Detail $_.Exception.Message
        return "ERROR: $($_.Exception.Message)"
    }
}

# ----------------------------------------------------------------------------
# 8. get_network_state
# ----------------------------------------------------------------------------
function Get-NetworkState {
    param($ToolArgs)
    if ($null -eq $ToolArgs) { $ToolArgs = [pscustomobject]@{} }
    try {
        Write-AgentLog -Level DEBUG -Message 'Tool: get_network_state invoked'

        $targetHost = '8.8.8.8'
        if ($ToolArgs.PSObject.Properties['host'] -and $ToolArgs.host) {
            $targetHost = [string]$ToolArgs.host
        }

        # DNS resolution
        $dnsStatus = 'failed'
        $dnsResult = ''
        try {
            $resolved = Resolve-DnsName -Name $targetHost -ErrorAction Stop
            $dnsStatus = 'ok'
            $dnsResult = 'resolved'
            try { $dnsResult = @($resolved)[0].IPAddress } catch {
                try { $dnsResult = @($resolved)[0].Name } catch { }
            }
        } catch {
            $dnsResult = ($_.Exception.Message -replace "`r?`n", ' ')
        }

        # Ping
        $pingMs = $null
        try {
            $pingResult = @(Test-Connection -ComputerName $targetHost -Count 4 -ErrorAction Stop)
            $times = @($pingResult | ForEach-Object { $_.ResponseTime } | Where-Object { $null -ne $_ })
            if ($times.Count -gt 0) {
                $pingMs = [math]::Round(($times | Measure-Object -Average).Average, 2)
            }
        } catch { }

        # Active adapters
        $adapters = @()
        try {
            $netAdapters = @(Get-NetAdapter -ErrorAction Stop | Where-Object { $_.Status -eq 'Up' })
            $adapters = @(foreach ($a in $netAdapters) {
                [pscustomobject]@{
                    name        = $a.Name
                    interface   = $a.InterfaceDescription
                    link_speed  = $a.LinkSpeed
                    mac         = $a.MacAddress
                }
            })
        } catch { }

        # Default gateway
        $gateway = $null
        try {
            $routes = @(Get-NetRoute -DestinationPrefix '0.0.0.0/0' -ErrorAction Stop)
            $gateways = @($routes | ForEach-Object { $_.NextHop } | Where-Object { $_ -and $_ -ne '0.0.0.0' } | Select-Object -Unique)
            $gateway = $gateways -join ', '
        } catch { }

        $result = [pscustomobject]@{
            target          = $targetHost
            dns_status      = $dnsStatus
            dns_result      = $dnsResult
            ping_ms         = $pingMs
            active_adapters = $adapters
            default_gateway = $gateway
        }
        $json = $result | ConvertTo-Json -Depth 4
        return (Out-ToolString -Text $json)
    } catch {
        Write-AgentLog -Level ERROR -Message 'get_network_state failed' -Detail $_.Exception.Message
        return "ERROR: $($_.Exception.Message)"
    }
}

# ----------------------------------------------------------------------------
# 9. run_diagnostic_cmd
# ----------------------------------------------------------------------------
function Invoke-DiagnosticCmd {
    param($ToolArgs)
    if ($null -eq $ToolArgs) { $ToolArgs = [pscustomobject]@{} }
    try {
        Write-AgentLog -Level DEBUG -Message 'Tool: run_diagnostic_cmd invoked'

        $command = $null
        if ($ToolArgs.PSObject.Properties['command'] -and $ToolArgs.command) {
            $command = [string]$ToolArgs.command
        }
        if (-not $command) {
            return "ERROR: 'command' parameter is required."
        }

        # Hard whitelist - exact string match only. Never accept partial matches.
        $whitelist = @(
            'ipconfig /all',
            'systeminfo',
            'tasklist /svc',
            'netstat -ano',
            'whoami /priv'
        )
        if ($whitelist -notcontains $command) {
            $allowed = $whitelist -join ', '
            return "ERROR: Command '$command' is not in the approved whitelist. Allowed commands: $allowed"
        }

        # Parse into exe + argument array. Safe: the whitelist is fixed and
        # contains no metacharacters. We use the call operator (&), NOT
        # Invoke-Expression, so there is no code injection surface.
        $parts = $command -split '\s+'
        $exe = $parts[0]
        $cmdArgs = @()
        if ($parts.Count -gt 1) {
            $cmdArgs = $parts[1..($parts.Count - 1)]
        }

        # Temporarily relax ErrorActionPreference so stderr writes from native
        # commands (redirected via 2>&1) don't throw as terminating errors.
        $prevEAP = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        try {
            if ($cmdArgs.Count -eq 0) {
                $output = & $exe 2>&1 | Out-String
            } else {
                $output = & $exe $cmdArgs 2>&1 | Out-String
            }
        } finally {
            $ErrorActionPreference = $prevEAP
        }

        if ($null -eq $output) { $output = '(no output)' }
        return (Out-ToolString -Text $output.Trim())
    } catch {
        Write-AgentLog -Level ERROR -Message 'run_diagnostic_cmd failed' -Detail $_.Exception.Message
        return "ERROR: $($_.Exception.Message)"
    }
}

# ----------------------------------------------------------------------------
# 10. propose_fix
# ----------------------------------------------------------------------------
function Invoke-ProposeFix {
    param($ToolArgs)
    if ($null -eq $ToolArgs) { $ToolArgs = [pscustomobject]@{} }
    try {
        Write-AgentLog -Level DEBUG -Message 'Tool: propose_fix invoked'

        $description = $null
        if ($ToolArgs.PSObject.Properties['description'] -and $ToolArgs.description) {
            $description = [string]$ToolArgs.description
        }
        $fixScript = $null
        if ($ToolArgs.PSObject.Properties['script'] -and $ToolArgs.script) {
            $fixScript = [string]$ToolArgs.script
        }
        $risk = $null
        if ($ToolArgs.PSObject.Properties['risk'] -and $ToolArgs.risk) {
            $risk = [string]$ToolArgs.risk
        }

        if (-not $description) { return "ERROR: 'description' parameter is required." }
        if (-not $fixScript)   { return "ERROR: 'script' parameter is required." }
        if ($risk -notin @('LOW', 'MEDIUM', 'HIGH')) {
            return "ERROR: 'risk' must be one of: LOW, MEDIUM, HIGH"
        }

        $proposal = [ordered]@{
            status      = 'PROPOSED'
            message     = 'Fix proposal generated. Awaiting user confirmation. Nothing has been executed.'
            risk        = $risk
            description = $description
            script      = $fixScript
            timestamp   = (Get-Date).ToString('o')
        }
        $json = $proposal | ConvertTo-Json -Depth 3
        return (Out-ToolString -Text $json)
    } catch {
        Write-AgentLog -Level ERROR -Message 'propose_fix failed' -Detail $_.Exception.Message
        return "ERROR: $($_.Exception.Message)"
    }
}
