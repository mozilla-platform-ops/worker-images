# Azure Run Command injects the validated builder identity and checkout revision.
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$env:Path = [Environment]::GetEnvironmentVariable('Path', 'Machine')

$repo = 'C:\worker-images'
git init $repo
if ($LASTEXITCODE -ne 0) { throw 'Could not initialize the builder checkout.' }
git -C $repo fetch --depth=1 https://github.com/mozilla-platform-ops/worker-images.git $revision
if ($LASTEXITCODE -ne 0) { throw 'Could not fetch the workflow revision.' }
git -C $repo checkout --detach $revision
if ($LASTEXITCODE -ne 0) { throw 'Could not check out the workflow revision.' }

$pipeline = Join-Path $repo 'provisioners\windows\win-hw-wim'
Import-Module powershell-yaml
$base = (Get-Content -Raw "$pipeline\config\win11-24h2-hw.yaml" | ConvertFrom-Yaml).base
$storage = (Get-Content -Raw "$pipeline\config\win-hw-wim-defaults.yaml" | ConvertFrom-Yaml).storage
az login --identity --client-id $identity --allow-no-subscriptions --output none
if ($LASTEXITCODE -ne 0) { throw 'Build host identity login failed.' }

$root = 'F:\raw-wim-test'
$wim = Join-Path $root $base.wim
$scripts = Join-Path $pipeline 'scripts'
& "$scripts\download-wim.ps1" -Account $storage.account -Blob "$($storage.base_container)/WIMs/$($base.wim)" -Dest $wim
$image = Get-WindowsImage -ImagePath $wim -Index 3
if ($image.ImageName -ne $base.edition) { throw "Unexpected edition at WIM index 3: $($image.ImageName)" }
$sha256 = (Get-FileHash -LiteralPath $wim).Hash.ToLowerInvariant()

$vm = 'raw-wim-test'
$user = 'wimtest'
$password = 'Aa1!' + [guid]::NewGuid().ToString('N')
$credential = [pscredential]::new($user, (ConvertTo-SecureString $password -AsPlainText -Force))
$disk = Join-Path $root 'base.vhdx'
& "$scripts\prepare-base-vhdx.ps1" -SourceWim $wim -Index 3 -OutVhdx $disk -ComputerName $vm -WinRMUser $user -WinRMPassword $password
& "$scripts\register-base-vm.ps1" -VmName $vm -Vhdx $disk -SwitchName 'wim-nat'
Disconnect-VMNetworkAdapter -VMName $vm
Start-VM -Name $vm | Out-Null

$deadline = (Get-Date).AddMinutes(20)
do {
    try {
        $status = Invoke-Command -VMName $vm -Credential $credential -ErrorAction Stop -ScriptBlock {
            $ErrorActionPreference = 'Stop'
            $defender = Get-MpComputerStatus
            $windows = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'
            [ordered]@{
                Edition = $windows.EditionID
                Build = "$($windows.CurrentBuild).$($windows.UBR)"
                IsTamperProtected = $defender.IsTamperProtected
                RealTimeProtectionEnabled = $defender.RealTimeProtectionEnabled
                OnAccessProtectionEnabled = $defender.OnAccessProtectionEnabled
                WinDefend = (Get-Service WinDefend).Status.ToString()
                AppXSvcStartMode = (Get-CimInstance Win32_Service -Filter "Name='AppXSvc'").StartMode
            } | ConvertTo-Json -Compress
        }
        $baseline = $status | ConvertFrom-Json
        if ($baseline.IsTamperProtected -isnot [bool] -or
            $baseline.RealTimeProtectionEnabled -isnot [bool] -or
            $baseline.OnAccessProtectionEnabled -isnot [bool]) {
            throw 'Defender status is incomplete.'
        }
        $baseline | Add-Member -NotePropertyName SourceWim -NotePropertyValue $base.wim
        $baseline | Add-Member -NotePropertyName SourceIndex -NotePropertyValue 3
        $baseline | Add-Member -NotePropertyName SourceSHA256 -NotePropertyValue $sha256
        "RAW_WIM_BOOT_RESULT=$($baseline | ConvertTo-Json -Compress)"
        return
    } catch {
        $lastError = $_.Exception.Message
        Start-Sleep -Seconds 10
    }
} while ((Get-Date) -lt $deadline)
throw "Timed out reading the nested Windows guest over PowerShell Direct. Last error: $lastError"
