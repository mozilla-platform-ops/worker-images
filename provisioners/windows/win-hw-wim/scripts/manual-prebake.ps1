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

function Get-GeneralizationFailure([string] $DiskPath) {
    $mounted = $false
    try {
        if ((Get-VM -Name $vm).State -ne 'Off') {
            # This guest is discarded after a timeout. Its disk cannot be mounted while it runs.
            Stop-VM -Name $vm -TurnOff -Force
        }
        $disk = Mount-VHD -Path $DiskPath -ReadOnly -Passthru
        $mounted = $true
        $volume = $disk | Get-Disk | Get-Partition | Where-Object {
            $_.DriveLetter -and (Test-Path ("$($_.DriveLetter):\Windows\System32\ntoskrnl.exe"))
        } | Select-Object -First 1
        if (-not $volume) { return 'Windows volume unavailable' }
        $windows = "$($volume.DriveLetter):\Windows"
        $journal = Join-Path $windows 'Temp\manual-prebake-generalize.txt'
        $phase = if (Test-Path -LiteralPath $journal) { Get-Content -LiteralPath $journal -Tail 1 }
        if (-not $phase) { $phase = 'SYSTEM task wrote no checkpoint' }
        $log = Join-Path $windows 'System32\Sysprep\Panther\setuperr.log'
        $errors = if (Test-Path -LiteralPath $log) {
            # Report operation names and codes without publishing raw setup logs.
            Get-Content -LiteralPath $log -Tail 12 | ForEach-Object {
                [regex]::Matches($_, '\bSYSPRP\s+[\w.]+|\b0x[0-9a-fA-F]+\b') | ForEach-Object Value
            } | Select-Object -Unique
        }
        if ($errors) { return "$phase, Sysprep errors: $($errors -join ' ')" }
        return $phase
    } catch {
        return "offline diagnostics unavailable ($($_.Exception.GetType().Name))"
    } finally {
        if ($mounted) { Dismount-VHD -Path $DiskPath -ErrorAction SilentlyContinue }
    }
}

function Wait-DefenderStatus([string] $Check, [datetime] $PreviousBoot, [int] $TimeoutMinutes) {
    $deadline = (Get-Date).AddMinutes($TimeoutMinutes)
    $previousReason = ''
    do {
        $status = $null
        try {
            $status = Invoke-Command -VMName $verifyVm -Credential $verifyCredential -ScriptBlock {
                $ErrorActionPreference = 'Stop'
                $setup = Get-ItemPropertyValue 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Setup\State' ImageState
                if ($setup -ne 'IMAGE_STATE_COMPLETE') {
                    return [pscustomobject]@{ Reason = "Windows setup ImageState=$($setup -replace '[^A-Z0-9_]', '')" }
                }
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
    $script:failureDetail = "$Check timed out after $TimeoutMinutes minutes: $previousReason"
    throw 'The validation guest did not report Defender status.'
}

$failureDetail = ''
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
    $password = 'Aa1!' + [guid]::NewGuid().ToString('N').Substring(0, 16)
    $credential = [pscredential]::new($user, (ConvertTo-SecureString $password -AsPlainText -Force))
    $vhdx = Join-Path $root 'guest\base.vhdx'
    $prepare = @{SourceWim=$basePath; Index=3; OutVhdx=$vhdx; WinRMUser=$user; WinRMPassword=$password; ComputerName=$vm; PowerShellDirectOnly=$true; ManualLogon=$true}
    & "$PSScriptRoot\prepare-base-vhdx.ps1" @prepare
    & "$PSScriptRoot\register-base-vm.ps1" -VmName $vm -Vhdx $vhdx -SwitchName 'wim-nat'
    Disconnect-VMNetworkAdapter -VMName $vm
    Start-VM -Name $vm

    $deadline = (Get-Date).AddMinutes(25)
    $guestReady = $false
    while ((Get-Date) -lt $deadline -and -not $guestReady) {
        try {
            $guestReady = Invoke-Command -VMName $vm -Credential $credential -ErrorAction Stop -ScriptBlock { $true }
        } catch {
            # PowerShell Direct is unavailable until unattended setup creates the account.
            $guestReady = $false
        }
        if (-not $guestReady) { Start-Sleep -Seconds 10 }
    }
    if (-not $guestReady) { throw 'The nested VM did not accept the operator credentials.' }

    $handoff = Join-Path $root 'console.txt'
    @(
        "From an elevated PowerShell on the build host, run vmconnect.exe localhost $vm."
        'Use Basic Session Mode and sign in manually.'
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
            $blocker = Invoke-Command -VMName $vm -Credential $credential -ScriptBlock {
                $ErrorActionPreference = 'Stop'
                $sessions = & {
                    # quser writes to stderr when no sessions exist.
                    $ErrorActionPreference = 'Continue'
                    quser.exe 2>&1
                }
                if ($LASTEXITCODE -ne 0 -and ($sessions -join "`n").Trim() -ne 'No User exists for *') {
                    throw 'Could not query guest user sessions.'
                }
                if ($sessions -match '(?i)\bwimoperator\s') { return 'sign out of the nested guest' }
                $status = Get-MpComputerStatus
                if ($status.IsTamperProtected -isnot [bool]) { return 'Defender status unavailable' }
                if ($status.IsTamperProtected) { return 'turn off Tamper Protection in the nested guest' }
            }
        } catch {
            $blocker = "guest check failed ($($_.FullyQualifiedErrorId -replace '[^\w.,-]', ''))"
        }
        $confirmed = -not $blocker
        if ($blocker) { Publish-State "WAITING_FOR_OPERATOR ($blocker)" }
    }
    if (-not $confirmed) { throw 'Timed out waiting for the capture trigger and Tamper Protection off.' }
    Remove-Item -LiteralPath $handoff
    # Remove the operator account/profile from a SYSTEM task after PowerShell Direct disconnects.
    $cleanup = {
        $ErrorActionPreference = 'Stop'
        $journal = Join-Path $env:SystemRoot 'Temp\manual-prebake-generalize.txt'
        $phase = 'checking operator profile'
        try {
            Add-Content -LiteralPath $journal -Value $phase
            $user = Get-LocalUser -Name 'wimoperator'
            $sid = $user.SID.Value
            $profile = Get-CimInstance Win32_UserProfile -Filter "SID='$sid'"
            for ($i = 0; $profile -and $profile.Loaded -and $i -lt 24; $i++) {
                Start-Sleep -Seconds 5
                $profile = Get-CimInstance Win32_UserProfile -Filter "SID='$sid'"
            }
            if ($profile -and $profile.Loaded) {
                $phase = 'waiting for operator profile to unload'
                throw 'The operator profile was still loaded.'
            }

            $phase = 'removing operator profile and account'
            Add-Content -LiteralPath $journal -Value $phase
            if ($profile) { $profile | Remove-CimInstance }
            Remove-LocalUser -SID $user.SID

            $phase = 'removing setup credentials and task'
            Add-Content -LiteralPath $journal -Value $phase
            $wl = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon'
            Set-ItemProperty $wl AutoAdminLogon '0'
            foreach ($value in 'DefaultPassword', 'DefaultUserName', 'AutoLogonCount') {
                Remove-ItemProperty $wl $value -ErrorAction SilentlyContinue
            }
            foreach ($dir in "$env:SystemRoot\Panther", "$env:SystemRoot\System32\Sysprep") {
                Get-ChildItem -LiteralPath $dir -Recurse -File |
                    Where-Object Name -in 'unattend.xml', 'autounattend.xml' | Remove-Item -Force
            }
            Unregister-ScheduledTask -TaskName 'ManualPrebakeGeneralize' -Confirm:$false

            $phase = 'running Sysprep'
            Add-Content -LiteralPath $journal -Value $phase
            $process = Start-Process -FilePath "$env:SystemRoot\System32\Sysprep\Sysprep.exe" `
                -ArgumentList '/generalize', '/oobe', '/shutdown', '/quiet' -Wait -PassThru
            Add-Content -LiteralPath $journal -Value "Sysprep returned $($process.ExitCode)"
        } catch {
            $errorId = $_.FullyQualifiedErrorId -replace '[^\w.,-]', ''
            Add-Content -LiteralPath $journal -Value "$phase failed ($errorId)"
            throw
        }
    }
    $encodedCleanup = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($cleanup.ToString()))
    Invoke-Command -VMName $vm -Credential $credential -ArgumentList $encodedCleanup -ScriptBlock {
        param($EncodedCleanup)
        $ErrorActionPreference = 'Stop'
        $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "-NoProfile -NonInteractive -EncodedCommand $EncodedCleanup"
        $trigger = New-ScheduledTaskTrigger -Once -At (Get-Date).AddSeconds(30)
        Register-ScheduledTask -TaskName 'ManualPrebakeGeneralize' -Action $action -Trigger $trigger -RunLevel Highest -User 'SYSTEM' | Out-Null
    }
    Publish-State 'GENERALIZING (SYSTEM task scheduled after PowerShell Direct disconnects)'
    $deadline = (Get-Date).AddMinutes(25)
    while ((Get-VM -Name $vm).State -ne 'Off' -and (Get-Date) -lt $deadline) { Start-Sleep -Seconds 10 }
    if ((Get-VM -Name $vm).State -ne 'Off') {
        $failureDetail = "generalization timed out: $(Get-GeneralizationFailure $vhdx)"
        throw 'Guest did not shut down after generalization.'
    }

    Publish-State 'CAPTURING'
    $outWim = Join-Path $root "$BuildId.wim"
    & "$PSScriptRoot\capture-wim.ps1" -BuildDir (Split-Path -Parent $vhdx) -OutWim $outWim -Name $base.edition -PreBake
    $image = @(Get-WindowsImage -ImagePath $outWim)
    if ($image.Count -ne 1 -or $image[0].ImageIndex -ne 1 -or $image[0].ImageName -ne $base.edition) {
        throw 'Unexpected edition or index in the captured base WIM.'
    }

    Publish-State 'PUBLISHING (unvalidated capture)'
    & "$PSScriptRoot\upload-wim.ps1" -Wim $outWim -Account $storage.account -Container $storage.base_container -BlobName "WIMs/$BuildId.wim"
    New-Item -ItemType File -Path (Join-Path $root 'candidate-published') | Out-Null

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
    $first = Wait-DefenderStatus 'after OOBE' ([datetime]::MinValue) 20
    Publish-State 'VERIFYING (restarting validation guest)'
    Invoke-Command -VMName $verifyVm -Credential $verifyCredential -ScriptBlock {
        shutdown.exe /r /t 5
        if ($LASTEXITCODE) { throw 'Could not restart the validation guest.' }
    }
    $reboot = Wait-DefenderStatus 'after reboot' $first.BootTime 45
    $result = [ordered]@{
        afterOobe = $first | Select-Object IsTamperProtected, RealTimeProtectionEnabled, OnAccessProtectionEnabled
        afterReboot = $reboot | Select-Object IsTamperProtected, RealTimeProtectionEnabled, OnAccessProtectionEnabled
    } | ConvertTo-Json -Compress
    if ($first.IsTamperProtected -or $reboot.IsTamperProtected) {
        Publish-State "REVERTED $result"
        return
    }
    Publish-State "VALIDATED $result"
} catch {
    # Avoid streaming diagnostics from guest setup commands that could contain credentials.
    if ($failureDetail) { Publish-State "FAILED ($failureDetail)" }
    else { Publish-State "FAILED (line $($_.InvocationInfo.ScriptLineNumber), $($_.Exception.GetType().Name))" }
    exit 1
}
