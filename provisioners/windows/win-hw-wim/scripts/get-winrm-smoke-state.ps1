param([bool] $IncludeLogs)

$setup = Get-ItemProperty -LiteralPath 'HKLM:\SYSTEM\Setup'
$imageState = Get-ItemPropertyValue 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Setup\State' ImageState -ErrorAction SilentlyContinue
$service = Get-CimInstance Win32_Service -Filter "Name='WinRM'"
$account = Get-LocalUser -Name packer -ErrorAction SilentlyContinue
$winlogon = Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon'
$interactive = & { $ErrorActionPreference = 'Continue'; quser.exe 2>&1 }
$packerTasks = Get-ScheduledTask -TaskName 'packer-*' -ErrorAction SilentlyContinue | ForEach-Object {
    $info = $_ | Get-ScheduledTaskInfo
    @{ name = $_.TaskName; state = [string]$_.State; logonType = [string]$_.Principal.LogonType
       lastRunUtc = $info.LastRunTime.ToUniversalTime().ToString('o'); result = $info.LastTaskResult }
}
$task = Get-ScheduledTask -TaskName BakeNetwork -ErrorAction SilentlyContinue
$taskInfo = if ($task) { $task | Get-ScheduledTaskInfo }
$boot = (Get-CimInstance Win32_OperatingSystem).LastBootUpTime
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
    packer = $accountState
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
winrm.exe enumerate winrm/config/listener 2>$null

$logs = 'Microsoft-Windows-WinRM/Operational', 'Microsoft-Windows-NetworkProfile/Operational',
    'Microsoft-Windows-TaskScheduler/Operational', 'Microsoft-Windows-PowerShell/Operational', 'System', 'Application'
foreach ($channel in $logs) {
    "Event channel $channel"
    Get-WinEvent -FilterHashtable @{ LogName = $channel; StartTime = (Get-Date).AddMinutes(-3) } -MaxEvents 40 -ErrorAction SilentlyContinue |
        ForEach-Object { '{0:o} {1} ID={2} Record={3}' -f $_.TimeCreated.ToUniversalTime(), $_.ProviderName, $_.Id, $_.RecordId }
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
    $pattern = '(?i)firstlogoncommands|set-bake-network\.ps1|remove-build-access|runsynchronous|oobesystem|specialize|autologon|localaccounts|skipping pass|no unattend|already processed|[a-z]:\\[\w.\\ -]+\.xml|0x[0-9a-f]+'
    Get-Content -LiteralPath $path -Tail 1500 | ForEach-Object {
        $terms = [regex]::Matches($_, $pattern) | ForEach-Object Value
        if ($terms) {
            $stamp = [regex]::Match($_, '^\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}').Value
            # Setup log records do not carry a zone. Preserve their original timestamps.
            "recordedTime=$stamp $($terms -join ' ')"
        }
    } | Select-Object -Last 32
}
