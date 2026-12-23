param([bool] $IncludeLogs, [bool] $ReadinessOnly)

$oobeComplete = $null
$oobeQueryError = $null
try {
    if (-not ('WinHwWim.SetupStatus' -as [type])) {
        Add-Type -ErrorAction Stop -TypeDefinition @'
using System.Runtime.InteropServices;

namespace WinHwWim {
    public static class SetupStatus {
        [DllImport("kernel32.dll", SetLastError = true)]
        [return: MarshalAs(UnmanagedType.Bool)]
        public static extern bool OOBEComplete([MarshalAs(UnmanagedType.Bool)] out bool complete);
    }
}
'@
    }
    $complete = $false
    if ([WinHwWim.SetupStatus]::OOBEComplete([ref]$complete)) {
        $oobeComplete = $complete
    } else {
        $oobeQueryError = [Runtime.InteropServices.Marshal]::GetLastWin32Error()
    }
} catch {
    $oobeQueryError = $_.FullyQualifiedErrorId
}

$setup = Get-ItemProperty -LiteralPath 'HKLM:\SYSTEM\Setup'
$imageState = Get-ItemPropertyValue 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Setup\State' ImageState -ErrorAction SilentlyContinue
$service = Get-CimInstance Win32_Service -Filter "Name='WinRM'"
$boot = (Get-CimInstance Win32_OperatingSystem).LastBootUpTime
if ($ReadinessOnly) {
    $address = Get-NetIPAddress -AddressFamily IPv4 -IPAddress '192.168.234.10' -ErrorAction SilentlyContinue |
        Where-Object { $_.PrefixLength -eq 24 -and $_.AddressState -eq 'Preferred' } | Select-Object -First 1
    $gateway = if ($address) {
        Get-NetRoute -InterfaceIndex $address.InterfaceIndex -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue |
            Where-Object NextHop -eq '192.168.234.1'
    }
    $listener = Get-NetTCPConnection -LocalPort 5985 -State Listen -ErrorAction SilentlyContinue |
        Where-Object LocalAddress -in '::','0.0.0.0','192.168.234.10'
    [ordered]@{
        bootUtc = $boot.ToUniversalTime().ToString('o')
        setupState = $imageState
        setupInProgress = $setup.SystemSetupInProgress
        oobeInProgress = $setup.OOBEInProgress
        oobeComplete = $oobeComplete
        oobeQueryError = $oobeQueryError
        interfaceIndex = $address.InterfaceIndex
        gatewayReady = [bool]$gateway
        winrmPid = $service.ProcessId
        winrmReady = $service.State -eq 'Running' -and [bool]$listener
    } | ConvertTo-Json -Compress
    return
}
$account = Get-LocalUser -Name packer -ErrorAction SilentlyContinue
$winlogon = Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon'
$interactive = & { $ErrorActionPreference = 'Continue'; quser.exe 2>&1 }
$packerTasks = Get-ScheduledTask -TaskName 'packer-*' -ErrorAction SilentlyContinue | ForEach-Object {
    $info = $_ | Get-ScheduledTaskInfo
    @{ name = $_.TaskName; state = [string]$_.State; principal = $_.Principal.UserId
       logonType = [string]$_.Principal.LogonType; runLevel = [string]$_.Principal.RunLevel
       multipleInstances = [string]$_.Settings.MultipleInstances; executionTimeLimit = $_.Settings.ExecutionTimeLimit
       idleRequired = $_.Settings.RunOnlyIfIdle; networkRequired = $_.Settings.RunOnlyIfNetworkAvailable
       disallowStartOnBatteries = $_.Settings.DisallowStartIfOnBatteries
       lastRunUtc = $info.LastRunTime.ToUniversalTime().ToString('o'); result = $info.LastTaskResult }
}
$task = Get-ScheduledTask -TaskName BakeNetwork -ErrorAction SilentlyContinue
$taskInfo = if ($task) { $task | Get-ScheduledTaskInfo }
$pending = Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending'
$oobe = Get-Process -Name msoobe,oobeldr,CloudExperienceHostBroker,setup,setuphost,TiWorker -ErrorAction SilentlyContinue |
    Select-Object -ExpandProperty ProcessName -Unique

$accountState = if ($account) {
    $lastLogon = if ($account.LastLogon) { $account.LastLogon.ToUniversalTime().ToString('o') }
    @{ enabled = $account.Enabled; lastLogonUtc = $lastLogon }
}
$taskState = if ($task) {
    @{ state = [string]$task.State; lastRunUtc = $taskInfo.LastRunTime.ToUniversalTime().ToString('o'); result = $taskInfo.LastTaskResult }
}

[ordered]@{
    bootUtc = $boot.ToUniversalTime().ToString('o')
    setupState = $imageState
    setupInProgress = $setup.SystemSetupInProgress
    oobeInProgress = $setup.OOBEInProgress
    oobeComplete = $oobeComplete
    oobeQueryError = $oobeQueryError
    answerPointer = $setup.UnattendFile
    setupProcesses = @($oobe)
    setupQueues = @(Get-ChildItem -LiteralPath "$env:SystemRoot\Panther\actionqueue" -Filter '*.uaq' -ErrorAction SilentlyContinue |
        ForEach-Object { @{ name = $_.Name; modifiedUtc = $_.LastWriteTimeUtc.ToString('o') } })
    servicingRebootPending = $pending
    winrm = $service | Select-Object State, StartMode, ProcessId
    listen = @(Get-NetTCPConnection -LocalPort 5985 -State Listen -ErrorAction SilentlyContinue | Select-Object LocalAddress, OwningProcess)
    adapter = @(Get-NetAdapter -ErrorAction SilentlyContinue | Select-Object InterfaceIndex, Name, Status, InterfaceGuid)
    ipv4 = @(Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue | Select-Object InterfaceIndex, IPAddress, PrefixLength, AddressState)
    profile = @(Get-NetConnectionProfile -ErrorAction SilentlyContinue | Select-Object InterfaceIndex, NetworkCategory)
    gateway = @(Get-NetRoute -AddressFamily IPv4 -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue | Select-Object InterfaceIndex, NextHop)
    dnsServers = @(Get-DnsClientServerAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue | Where-Object ServerAddresses |
        Select-Object InterfaceIndex, ServerAddresses)
    packer = $accountState
    taskScheduler = [string](Get-Service Schedule).Status
    packerInteractive = [bool]($interactive -match '(?i)\bpacker\b')
    packerTasks = @($packerTasks)
    autologon = @{
        enabled = $winlogon.AutoAdminLogon
        count = $winlogon.AutoLogonCount
        defaultUserIsPacker = $winlogon.DefaultUserName -eq 'packer'
        sidPresent = [bool]$winlogon.AutoLogonSID
        sidMatchesPacker = [bool]($account -and $winlogon.AutoLogonSID -eq $account.SID.Value)
    }
    bakeTask = $taskState
} | ConvertTo-Json -Compress -Depth 5

if (-not $IncludeLogs) { return }

'WinRM listener configuration:'
& (Join-Path $env:SystemRoot 'System32\winrm.cmd') enumerate winrm/config/listener 2>$null

$logs = 'Microsoft-Windows-WinRM/Operational', 'Microsoft-Windows-NetworkProfile/Operational',
    'Microsoft-Windows-TaskScheduler/Operational', 'Microsoft-Windows-PowerShell/Operational',
    'Microsoft-Windows-WindowsUpdateClient/Operational', 'Microsoft-Windows-DNS-Client/Operational',
    'Setup', 'System', 'Application'
foreach ($channel in $logs) {
    "Event channel $channel"
    Get-WinEvent -FilterHashtable @{ LogName = $channel; StartTime = (Get-Date).AddMinutes(-10) } -MaxEvents 40 -ErrorAction SilentlyContinue |
        ForEach-Object {
            $event = ([xml]$_.ToXml()).Event
            $taskName = $event.EventData.Data | Where-Object { $_.Name -eq 'TaskName' -and $_.'#text' -match '^\\(?:packer-[0-9a-f-]+|BakeNetwork)$' } |
                Select-Object -ExpandProperty '#text'
            $result = $event.EventData.Data | Where-Object { $_.Name -in 'ResultCode','ErrorCode' -and $_.'#text' -match '^(?:0x)?[0-9a-f]+$' } |
                Select-Object -ExpandProperty '#text'
            $restart = if ($_.Id -eq 1074) {
                [regex]::Matches([string]$_.Message, '(?i)CloudExperienceHostBroker\.exe|packer restart|Operating System: Reconfiguration|0x[0-9a-f]{8}') |
                    Select-Object -ExpandProperty Value -Unique
            }
            '{0} {1} ID={2} Record={3} Task={4} Result={5} {6}' -f $event.System.TimeCreated.SystemTime, $_.ProviderName, $_.Id, $_.RecordId, $taskName, $result, ($restart -join ',')
        }
}

'Recent audited task-related processes and batch logon failures:'
Get-WinEvent -FilterHashtable @{ LogName = 'Security'; Id = 4688,4625; StartTime = (Get-Date).AddMinutes(-5) } -MaxEvents 100 -ErrorAction SilentlyContinue |
    ForEach-Object {
        $event = ([xml]$_.ToXml()).Event
        $fields = @{}
        foreach ($entry in $event.EventData.Data) { $fields[$entry.Name] = $entry.'#text' }
        $stamp = $event.System.TimeCreated.SystemTime
        if ($_.Id -eq 4688 -and $fields.NewProcessName -match '\\(powershell|cmd|CloudExperienceHostBroker)\.exe$') {
            "$stamp Security ID=4688 image=$($Matches[1]).exe pid=$($fields.NewProcessId) parent=$($fields.ProcessId)"
        } elseif ($_.Id -eq 4625 -and $fields.TargetUserName -eq 'packer' -and $fields.LogonType -eq '4') {
            "$stamp Security ID=4625 logonType=4 status=$($fields.Status) subStatus=$($fields.SubStatus)"
        }
    }

foreach ($file in 'Temp\remove-build-access.log', 'Temp\bake-network.log', 'Panther\setupact.log', 'Panther\setuperr.log',
    'Panther\UnattendGC\setupact.log', 'System32\Sysprep\Panther\setupact.log') {
    $path = Join-Path $env:SystemRoot $file
    $item = Get-Item -LiteralPath $path -ErrorAction SilentlyContinue
    if (-not $item) { "Log $file absent"; continue }
    "Log $file modified UTC=$($item.LastWriteTimeUtc.ToString('o'))"
    if ($file -eq 'Temp\bake-network.log') {
        Get-Content -LiteralPath $path -Tail 35
        continue
    }
    # These logs can mention Windows Setup inputs. Emit known terms, dates and XML filenames only.
    $pattern = @(
        '(?i)firstlogoncommands|set-bake-network\.ps1|remove-build-access|runsynchronous|oobesystem|specialize|autologon|localaccounts'
        'skipping pass|no unattend|already processed|[a-z]:\\[\w.\\ -]+\.xml|0x[0-9a-f]+|IMAGE_STATE_[A-Z_]+'
        'ZDP_[A-Z]+|Launching ZDP background task in response to NETWORKSTATUS setting change|Detected Reboot Required after ZDP install'
        'UserOOBEController::Exit\(\) started \[\d+\]|OOBE Monitor event received: \d+'
    ) -join '|'
    Get-Content -LiteralPath $path -Tail 1500 | ForEach-Object {
        $terms = [regex]::Matches($_, $pattern) | ForEach-Object Value
        if ($terms) {
            $stamp = [regex]::Match($_, '^\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}').Value
            # Setup log records do not carry a zone. Preserve their original timestamps.
            "recordedTime=$stamp $($terms -join ' ')"
        }
    } | Select-Object -Last 32
}
