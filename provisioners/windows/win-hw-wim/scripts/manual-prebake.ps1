# Runs as SYSTEM on the ephemeral Hyper-V host.
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $IdentityClientId,
    [Parameter(Mandatory)] [ValidatePattern('^win11-24h2-manual-prebake-[0-9]+-[0-9]+$')] [string] $BuildId
)
$ErrorActionPreference = 'Stop'
$env:Path = [Environment]::GetEnvironmentVariable('Path', 'Machine')
$root = 'F:\manual-prebake'
$vm = 'manual-prebake'
New-Item -ItemType Directory -Path $root | Out-Null
& icacls.exe $root /inheritance:r /grant:r '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F' | Out-Null
if ($LASTEXITCODE) { throw 'Could not secure the operator handoff directory.' }
function Publish-State([string] $Message) {
    Set-Content -LiteralPath (Join-Path $root 'status.txt') -Value $Message -Encoding ASCII
}

function Wait-DefenderStatus([string] $Check, [datetime] $PreviousBoot) {
    $deadline = (Get-Date).AddMinutes(20)
    $previousReason = ''
    do {
        $status = $null
        try {
            $status = Invoke-Command -VMName $verifyVm -Credential $verifyCredential -ScriptBlock {
                $ErrorActionPreference = 'Stop'
                $setup = Get-ItemPropertyValue 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Setup\State' ImageState
                if ($setup -ne 'IMAGE_STATE_COMPLETE') { return [pscustomobject]@{ Reason = 'Windows setup is incomplete' } }
                try { $defender = Get-MpComputerStatus }
                catch { return [pscustomobject]@{ Reason = 'Defender status is unavailable' } }
                [pscustomobject]@{
                    Reason = $null
                    BootTime = (Get-CimInstance Win32_OperatingSystem).LastBootUpTime
                    IsTamperProtected = $defender.IsTamperProtected
                    RealTimeProtectionEnabled = $defender.RealTimeProtectionEnabled
                    OnAccessProtectionEnabled = $defender.OnAccessProtectionEnabled
                }
            }
        } catch {
            # Error IDs distinguish remoting and guest errors without logging guest exception text.
            $status = [pscustomobject]@{ Reason = "Guest probe failed ($($_.FullyQualifiedErrorId -replace '[^\w.,-]', ''))" }
        }
        $reason = if (-not $status) { 'Guest probe returned no data' }
        elseif ($status.Reason) { $status.Reason }
        elseif ($status.BootTime -isnot [datetime] -or $status.BootTime -le $PreviousBoot) { 'Waiting for a new Windows boot' }
        elseif ($status.IsTamperProtected -isnot [bool] -or $status.RealTimeProtectionEnabled -isnot [bool] -or
            $status.OnAccessProtectionEnabled -isnot [bool]) { 'Defender status is incomplete' }
        else { return $status }
        if ($reason -ne $previousReason) {
            Publish-State "VERIFYING ($Check, $reason)"
            $previousReason = $reason
        }
        Start-Sleep -Seconds 10
    } while ((Get-Date) -lt $deadline)
    $script:verificationFailure = "$Check timed out: $previousReason"
    throw 'The validation guest did not report Defender status.'
}

$verificationFailure = ''
Publish-State 'PREPARING'
try {
    $imageRoot = Split-Path -Parent $PSScriptRoot
    Import-Module powershell-yaml
    $base = (Get-Content -Raw "$imageRoot\config\win11-24h2-hw.yaml" | ConvertFrom-Yaml).base
    $storage = (Get-Content -Raw "$imageRoot\config\win-hw-wim-defaults.yaml" | ConvertFrom-Yaml).storage
    & az login --identity --client-id $IdentityClientId --allow-no-subscriptions --output none
    if ($LASTEXITCODE) { throw 'Build host identity login failed.' }
    $basePath = Join-Path $root $base.wim
    & "$PSScriptRoot\download-wim.ps1" -Account $storage.account -Blob "$($storage.base_container)/WIMs/$($base.wim)" -Dest $basePath
    if ((Get-WindowsImage -ImagePath $basePath -Index 3).ImageName -ne $base.edition) {
        throw 'Unexpected edition at raw WIM index 3.'
    }
    $user = 'wimoperator'
    $password = 'Aa1!' + [guid]::NewGuid().ToString('N')
    $credential = [pscredential]::new($user, (ConvertTo-SecureString $password -AsPlainText -Force))
    $vhdx = Join-Path $root 'guest\base.vhdx'
    $prepare = @{SourceWim=$basePath; Index=3; OutVhdx=$vhdx; WinRMUser=$user; WinRMPassword=$password; ComputerName=$vm; PowerShellDirectOnly=$true}
    & "$PSScriptRoot\prepare-base-vhdx.ps1" @prepare
    & "$PSScriptRoot\register-base-vm.ps1" -VmName $vm -Vhdx $vhdx -SwitchName 'wim-nat'
    Start-VM -Name $vm

    $deadline = (Get-Date).AddMinutes(25)
    $guestReady = $false
    while ((Get-Date) -lt $deadline -and -not $guestReady) {
        try {
            $guestReady = Invoke-Command -VMName $vm -Credential $credential -ScriptBlock {
                $ErrorActionPreference = 'Stop'
                if (-not (Get-NetIPAddress -IPAddress '192.168.234.10' -ErrorAction SilentlyContinue)) {
                    $nic = @(Get-NetAdapter | Where-Object Status -eq 'Up')
                    if ($nic.Count -ne 1) { return $false }
                    New-NetIPAddress -InterfaceIndex $nic[0].ifIndex -IPAddress '192.168.234.10' -PrefixLength 24 | Out-Null
                }
                $wl = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon'
                Set-ItemProperty $wl AutoAdminLogon '0'
                Remove-ItemProperty $wl DefaultPassword -ErrorAction SilentlyContinue
                $ts = 'HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server'
                Set-ItemProperty $ts fDenyTSConnections 0
                Set-ItemProperty "$ts\WinStations\RDP-Tcp" UserAuthentication 1
                if (-not (Get-NetFirewallRule -Name 'ManualPrebakeRdp' -ErrorAction SilentlyContinue)) {
                    $rule = @{Name='ManualPrebakeRdp'; DisplayName='Manual pre-bake RDP'; Direction='Inbound'; Action='Allow'; Protocol='TCP'; LocalPort=3389; RemoteAddress='192.168.234.1'}
                    New-NetFirewallRule @rule | Out-Null
                }
                Start-Service TermService
                return $true
            }
        } catch {
            # PowerShell Direct is unavailable until unattended setup creates the account.
            $guestReady = $false
        }
        if (-not $guestReady) { Start-Sleep -Seconds 10 }
    }
    if (-not $guestReady) { throw 'Nested VM did not become ready for RDP.' }

    $handoff = Join-Path $root 'rdp.txt'
    @(
        'From the build host, run mstsc.exe /v:192.168.234.10.'
        "Guest user: .\$user"
        "Guest password: $password"
        'Turn off Tamper Protection in Windows Security inside the guest.'
        'Sign out of the guest session. From an elevated PowerShell on the outer host run:'
        "New-Item -ItemType File '$root\continue.capture' -Force"
    ) | Set-Content -LiteralPath $handoff -Encoding ASCII
    Publish-State 'WAITING_FOR_OPERATOR'

    $marker = Join-Path $root 'continue.capture'
    $deadline = (Get-Date).AddMinutes(90)
    $confirmed = $false
    while ((Get-Date) -lt $deadline -and -not $confirmed) {
        if (-not (Test-Path -LiteralPath $marker)) { Start-Sleep -Seconds 5; continue }
        Remove-Item -LiteralPath $marker
        try {
            $confirmed = Invoke-Command -VMName $vm -Credential $credential -ScriptBlock {
                $ErrorActionPreference = 'Stop'
                $sessions = & {
                    # quser writes to stderr when no sessions exist.
                    $ErrorActionPreference = 'Continue'
                    quser.exe 2>&1
                }
                if ($LASTEXITCODE -ne 0 -and ($sessions -join "`n").Trim() -ne 'No User exists for *') {
                    throw 'Could not query guest user sessions.'
                }
                if ($sessions -match '(?i)\bwimoperator\s') { return $false }
                $status = Get-MpComputerStatus
                return ($status.IsTamperProtected -is [bool] -and -not $status.IsTamperProtected)
            }
        } catch {
            Publish-State 'WAITING_FOR_OPERATOR (Defender status unavailable)'
            continue
        }
        if (-not $confirmed) { Publish-State 'WAITING_FOR_OPERATOR (turn Tamper Protection off and sign out of the guest)' }
    }
    if (-not $confirmed) { throw 'Timed out waiting for the capture trigger and Tamper Protection off.' }
    Remove-Item -LiteralPath $handoff
    Publish-State 'GENERALIZING'

    # Remove the operator account/profile from a SYSTEM task after PowerShell Direct disconnects.
    $cleanup = {
        $ErrorActionPreference = 'Stop'
        $user = Get-LocalUser -Name 'wimoperator'
        $sid = $user.SID.Value
        $profile = Get-CimInstance Win32_UserProfile -Filter "SID='$sid'"
        for ($i = 0; $profile -and $profile.Loaded -and $i -lt 24; $i++) {
            Start-Sleep -Seconds 5
            $profile = Get-CimInstance Win32_UserProfile -Filter "SID='$sid'"
        }
        if ($profile -and $profile.Loaded) { throw 'Sign out of the nested guest before triggering capture.' }
        Unregister-ScheduledTask -TaskName 'ManualPrebakeGeneralize' -Confirm:$false
        if ($profile) { $profile | Remove-CimInstance }
        Remove-LocalUser -SID $user.SID
        $wl = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon'
        Set-ItemProperty $wl AutoAdminLogon '0'
        foreach ($value in 'DefaultPassword', 'DefaultUserName', 'AutoLogonCount') {
            Remove-ItemProperty $wl $value -ErrorAction SilentlyContinue
        }
        foreach ($dir in "$env:SystemRoot\Panther", "$env:SystemRoot\System32\Sysprep") {
            Get-ChildItem -LiteralPath $dir -Recurse -File |
                Where-Object Name -in 'unattend.xml', 'autounattend.xml' | Remove-Item -Force
        }
        Set-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server' fDenyTSConnections 1
        Remove-NetFirewallRule -Name 'ManualPrebakeRdp'
        $ip = Get-NetIPAddress -IPAddress '192.168.234.10'
        $ip | Remove-NetIPAddress -Confirm:$false
        Set-NetIPInterface -InterfaceIndex $ip.InterfaceIndex -AddressFamily IPv4 -Dhcp Enabled
        Set-DnsClientServerAddress -InterfaceIndex $ip.InterfaceIndex -ResetServerAddresses
        & "$env:SystemRoot\System32\Sysprep\Sysprep.exe" /generalize /oobe /shutdown /quiet
        if ($LASTEXITCODE) { throw "Sysprep exit code: $LASTEXITCODE" }
    }
    $encodedCleanup = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($cleanup.ToString()))
    Invoke-Command -VMName $vm -Credential $credential -ArgumentList $encodedCleanup -ScriptBlock {
        param($EncodedCleanup)
        $ErrorActionPreference = 'Stop'
        $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "-NoProfile -NonInteractive -EncodedCommand $EncodedCleanup"
        Register-ScheduledTask -TaskName 'ManualPrebakeGeneralize' -Action $action -RunLevel Highest -User 'SYSTEM' | Out-Null
        Start-ScheduledTask -TaskName 'ManualPrebakeGeneralize'
    }
    $deadline = (Get-Date).AddMinutes(25)
    while ((Get-VM -Name $vm).State -ne 'Off' -and (Get-Date) -lt $deadline) { Start-Sleep -Seconds 10 }
    if ((Get-VM -Name $vm).State -ne 'Off') { throw 'Guest did not shut down after generalization.' }

    Publish-State 'CAPTURING'
    $outWim = Join-Path $root "$BuildId.wim"
    & "$PSScriptRoot\capture-wim.ps1" -BuildDir (Split-Path -Parent $vhdx) -OutWim $outWim -Name $base.edition -PreBake
    $image = @(Get-WindowsImage -ImagePath $outWim)
    if ($image.Count -ne 1 -or $image[0].ImageIndex -ne 1 -or $image[0].ImageName -ne $base.edition) {
        throw 'Unexpected edition or index in the captured base WIM.'
    }

    Publish-State 'VERIFYING'
    $verifyVm = 'prebake-verify'
    $verifyUser = 'wimverify'
    $verifyPassword = 'Aa1!' + [guid]::NewGuid().ToString('N')
    $verifyCredential = [pscredential]::new($verifyUser, (ConvertTo-SecureString $verifyPassword -AsPlainText -Force))
    $verifyDisk = Join-Path $root 'verify\base.vhdx'
    $prepare = @{SourceWim=$outWim; Index=1; OutVhdx=$verifyDisk; WinRMUser=$verifyUser; WinRMPassword=$verifyPassword; ComputerName=$verifyVm; PowerShellDirectOnly=$true}
    & "$PSScriptRoot\prepare-base-vhdx.ps1" @prepare
    & "$PSScriptRoot\register-base-vm.ps1" -VmName $verifyVm -Vhdx $verifyDisk -SwitchName 'wim-nat'
    Disconnect-VMNetworkAdapter -VMName $verifyVm
    Start-VM -Name $verifyVm
    $first = Wait-DefenderStatus 'after OOBE' ([datetime]::MinValue)
    Publish-State 'VERIFYING (restarting validation guest)'
    Invoke-Command -VMName $verifyVm -Credential $verifyCredential -ScriptBlock {
        shutdown.exe /r /t 5
        if ($LASTEXITCODE) { throw 'Could not restart the validation guest.' }
    }
    $reboot = Wait-DefenderStatus 'after reboot' $first.BootTime
    $result = [ordered]@{
        afterOobe = $first | Select-Object IsTamperProtected, RealTimeProtectionEnabled, OnAccessProtectionEnabled
        afterReboot = $reboot | Select-Object IsTamperProtected, RealTimeProtectionEnabled, OnAccessProtectionEnabled
    } | ConvertTo-Json -Compress
    if ($first.IsTamperProtected -or $reboot.IsTamperProtected) {
        Publish-State "REVERTED $result"
        return
    }
    $blob = "WIMs/$BuildId.wim"
    Publish-State "PUBLISHING $result"
    & "$PSScriptRoot\upload-wim.ps1" -Wim $outWim -Account $storage.account -Container $storage.base_container -BlobName $blob
    Publish-State "PUBLISHED $result"
} catch {
    # Avoid streaming diagnostics from guest setup commands that could contain credentials.
    if ($verificationFailure) { Publish-State "FAILED ($verificationFailure)" }
    else { Publish-State "FAILED (line $($_.InvocationInfo.ScriptLineNumber), $($_.Exception.GetType().Name))" }
    exit 1
}
