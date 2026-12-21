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
        $log = Join-Path $windows 'System32\Sysprep\Panther\setuperr.log'
        $errors = if (Test-Path -LiteralPath $log) {
            # Report operation names and codes without publishing raw setup logs.
            Get-Content -LiteralPath $log -Tail 12 | ForEach-Object {
                [regex]::Matches($_, '\bSYSPRP\s+[\w.]+|\b0x[0-9a-fA-F]+\b') | ForEach-Object Value
            } | Select-Object -Unique
        }
        if ($errors) { return "Sysprep errors: $($errors -join ' ')" }
        return 'No Sysprep error codes were recorded'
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
    $vhdx = Join-Path $root 'guest\base.vhdx'
    & "$PSScriptRoot\prepare-base-vhdx.ps1" -SourceWim $basePath -Index 3 -OutVhdx $vhdx -AuditCapture
    & "$PSScriptRoot\register-base-vm.ps1" -VmName $vm -Vhdx $vhdx -SwitchName 'wim-nat'
    Disconnect-VMNetworkAdapter -VMName $vm
    Start-VM -Name $vm

    $handoff = Join-Path $root 'console.txt'
    $marker = Join-Path $root 'continue.capture'
    @(
        "From an elevated PowerShell on the build host, run vmconnect.exe localhost $vm."
        'Use Basic Session Mode. At the first Windows setup screen, press Ctrl+Shift+F3.'
        'Wait for the built-in Administrator desktop in Audit Mode, then close the Sysprep dialog.'
        'Turn off Tamper Protection in Windows Security inside the guest.'
        'In guest PowerShell, confirm IsTamperProtected is False and RealTimeProtectionEnabled is True:'
        'Get-MpComputerStatus | Select-Object IsTamperProtected,RealTimeProtectionEnabled'
        'In elevated PowerShell on the outer host, arm the capture:'
        "New-Item -ItemType File '$marker' -Force"
        'Back inside the guest, run this in elevated PowerShell to generalize and shut down:'
        '& "$env:SystemRoot\System32\Sysprep\Sysprep.exe" /generalize /oobe /shutdown'
    ) | Set-Content -LiteralPath $handoff -Encoding ASCII
    Publish-State 'WAITING_FOR_OPERATOR (Audit Mode console)'

    $deadline = (Get-Date).AddMinutes(90)
    while (-not (Test-Path -LiteralPath $marker)) {
        if ((Get-Date) -ge $deadline) { throw 'Timed out waiting for the Audit Mode capture trigger.' }
        # Nested Hyper-V can power off the guest when entering Audit Mode.
        if ((Get-VM -Name $vm).State -eq 'Off' -and -not (Test-Path -LiteralPath $marker)) {
            Start-VM -Name $vm
        }
        Start-Sleep -Seconds 5
    }
    Remove-Item -LiteralPath $handoff
    Publish-State 'GENERALIZING (waiting for Sysprep shutdown from Audit Mode)'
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
