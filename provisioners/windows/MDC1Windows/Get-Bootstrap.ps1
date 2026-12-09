param([switch]$FirstLogon)

$ErrorActionPreference = 'Stop'
$bootstrapStartUtc = [datetimeoffset]::UtcNow
$worker_images_revision = 'WIRevisionPlaceholder'
$smokeCredentialId = 'SmokeCredentialIdPlaceholder'
$bootstrapSkipReason = ''
if ($worker_images_revision -notmatch '^[0-9a-fA-F]{40}$') {
    throw 'Get-Bootstrap received an invalid worker-images revision.'
}

$timingScript = 'D:\deployment-timing\Write-DeploymentTiming.ps1'

function Write-DeploymentFunctionTiming {
    param([string]$Name, [datetimeoffset]$StartedUtc, [guid]$InvocationId, [switch]$Start, [Nullable[double]]$DurationSeconds)

    $event = if ($Start) { 'function_start' } else { 'function_end' }
    $timestamp = if ($Start) { $StartedUtc } else { [datetimeoffset]::UtcNow }
    try {
        if (Test-Path -LiteralPath $timingScript -PathType Leaf -ErrorAction Stop) {
            & $timingScript -Event $event -Timestamp $timestamp -FunctionInvocationId $InvocationId -FunctionName $Name -FunctionScript 'Get-Bootstrap.ps1' -FunctionStartedUtc $StartedUtc -DurationSeconds $DurationSeconds
        }
    }
    catch { Write-Warning "Could not write function timing for '$Name': $($_.Exception.Message)" }
}

function Write-Log {
    param (
        [string] $message,
        [string] $severity = 'INFO',
        [string] $source = 'BootStrap',
        [string] $logName = 'Application'
    )
    $functionStartedUtc = [datetimeoffset]::UtcNow
    $functionTimer = [Diagnostics.Stopwatch]::StartNew()
    $functionInvocationId = [guid]::NewGuid()
    if (${function:Write-DeploymentFunctionTiming}) { Write-DeploymentFunctionTiming $MyInvocation.MyCommand.Name $functionStartedUtc $functionInvocationId -Start }
    try {
        if (!([Diagnostics.EventLog]::Exists($logName)) -or !([Diagnostics.EventLog]::SourceExists($source))) {
            New-EventLog -LogName $logName -Source $source
        }
        switch ($severity) {
            'DEBUG' {
                $entryType = 'SuccessAudit'
                $eventId = 2
                break
            }
            'WARN' {
                $entryType = 'Warning'
                $eventId = 3
                break
            }
            'ERROR' {
                $entryType = 'Error'
                $eventId = 4
                break
            }
            default {
                $entryType = 'Information'
                $eventId = 1
                break
            }
        }
        Write-EventLog -LogName $logName -Source $source -EntryType $entryType -Category 0 -EventID $eventId -Message $message
        if ([Environment]::UserInteractive) {
            $fc = @{ 'Information' = 'White'; 'Error' = 'Red'; 'Warning' = 'DarkYellow'; 'SuccessAudit' = 'DarkGray' }[$entryType]
            Write-Host  -object $message -ForegroundColor $fc
        }
    }
    finally {
        if (${function:Write-DeploymentFunctionTiming}) { Write-DeploymentFunctionTiming $MyInvocation.MyCommand.Name $functionStartedUtc $functionInvocationId -DurationSeconds $functionTimer.Elapsed.TotalSeconds }
    }
}

function Save-DeploymentBootstrapStart {
    param([datetimeoffset]$StartedUtc)

    try {
        if (-not (Test-Path -LiteralPath $timingScript -PathType Leaf -ErrorAction Stop)) { return }
        $clockScript = 'D:\deployment-timing\Get-DeploymentUtc.ps1'
        $verified = $false
        if (Test-Path -LiteralPath $clockScript -PathType Leaf) {
            $reference = & $clockScript
            if ($reference) {
                $verified = [math]::Abs(([datetimeoffset]::UtcNow - $reference).TotalSeconds) -le 5
            }
        }
        & $timingScript -Event bootstrap_launcher_start -Timestamp $StartedUtc -ClockVerified $verified
    }
    catch { Write-Warning "Could not record bootstrap launcher timing: $($_.Exception.Message)" }
}

function Set-PXE {
    $functionStartedUtc = [datetimeoffset]::UtcNow
    $functionTimer = [Diagnostics.Stopwatch]::StartNew()
    $functionInvocationId = [guid]::NewGuid()
    if (${function:Write-DeploymentFunctionTiming}) { Write-DeploymentFunctionTiming $MyInvocation.MyCommand.Name $functionStartedUtc $functionInvocationId -Start }
    try {
        Import-Module Microsoft.Windows.Bcd.Cmdlets
        $data = (Get-BcdStore).entries | ForEach-Object {
            $d = ($_.Elements | Where-Object { $_.Name -eq "Description" }).value
            if ($d -match "IPv4") { $PSItem }
        }
        bcdedit /set "{fwbootmgr}" BOOTSEQUENCE "{$($data.Identifier.Guid)}"
        Restart-Computer -Force
    }
    finally {
        if (${function:Write-DeploymentFunctionTiming}) { Write-DeploymentFunctionTiming $MyInvocation.MyCommand.Name $functionStartedUtc $functionInvocationId -DurationSeconds $functionTimer.Elapsed.TotalSeconds }
    }
}

function Test-ConnectionUntilOnline {
    param (
        [string]$Hostname = "www.google.com",
        [int]$Interval = 5,
        [int]$TotalTime = 120
    )
    $functionStartedUtc = [datetimeoffset]::UtcNow
    $functionTimer = [Diagnostics.Stopwatch]::StartNew()
    $functionInvocationId = [guid]::NewGuid()
    if (${function:Write-DeploymentFunctionTiming}) { Write-DeploymentFunctionTiming $MyInvocation.MyCommand.Name $functionStartedUtc $functionInvocationId -Start }
    try {
        $elapsedTime = 0
        while ($elapsedTime -lt $TotalTime) {
            if (Test-Connection -ComputerName $Hostname -Count 1 -Quiet) {
                Write-Log -message ('{0} :: {1} is online! Continuing.' -f $MyInvocation.MyCommand.Name, $ENV:COMPUTERNAME) -severity 'DEBUG'
                return
            } else {
                Write-Log -message ('{0} :: {1} is not online, checking again in {2}' -f $MyInvocation.MyCommand.Name, $ENV:COMPUTERNAME, $Interval) -severity 'DEBUG'
                Start-Sleep -Seconds $Interval
                $elapsedTime += $Interval
            }
        }
        Write-Log -message ('{0} :: {1} did not come online within {2} seconds' -f $MyInvocation.MyCommand.Name, $ENV:COMPUTERNAME, $TotalTime) -severity 'DEBUG'
        throw "Connection timeout."
    }
    finally {
        if (${function:Write-DeploymentFunctionTiming}) { Write-DeploymentFunctionTiming $MyInvocation.MyCommand.Name $functionStartedUtc $functionInvocationId -DurationSeconds $functionTimer.Elapsed.TotalSeconds }
    }
}

function Invoke-DownloadWithRetry {
    Param(
        [Parameter(Mandatory)] [string] $Url,
        [Alias("Destination")] [string] $Path
    )
    $functionStartedUtc = [datetimeoffset]::UtcNow
    $functionTimer = [Diagnostics.Stopwatch]::StartNew()
    $functionInvocationId = [guid]::NewGuid()
    if (${function:Write-DeploymentFunctionTiming}) { Write-DeploymentFunctionTiming $MyInvocation.MyCommand.Name $functionStartedUtc $functionInvocationId -Start }
    try {
        if (-not $Path) {
            $invalidChars = [IO.Path]::GetInvalidFileNameChars() -join ''
            $re = "[{0}]" -f [RegEx]::Escape($invalidChars)
            $fileName = [IO.Path]::GetFileName($Url) -replace $re
            if ([String]::IsNullOrEmpty($fileName)) { $fileName = [System.IO.Path]::GetRandomFileName() }
            $Path = Join-Path -Path "${env:Temp}" -ChildPath $fileName
        }
        Write-Host "Downloading package from $Url to $Path..."
        Write-Log -message ('{0} :: Downloading {1} to {2} - {3:o}' -f $MyInvocation.MyCommand.Name, $url, $path, (Get-Date).ToUniversalTime()) -severity 'DEBUG'

        $interval = 30
        $downloadStartTime = Get-Date
        for ($retries = 20; $retries -gt 0; $retries--) {
            try {
                $attemptStartTime = Get-Date
                (New-Object System.Net.WebClient).DownloadFile($Url, $Path)
                $attemptSeconds = [math]::Round(($(Get-Date) - $attemptStartTime).TotalSeconds, 2)
                Write-Host "Package downloaded in $attemptSeconds seconds"
                Write-Log -message ('{0} :: Package downloaded in {1} seconds - {2:o}' -f $MyInvocation.MyCommand.Name, $attemptSeconds, (Get-Date).ToUniversalTime()) -severity 'DEBUG'
                break
            } catch {
                $attemptSeconds = [math]::Round(($(Get-Date) - $attemptStartTime).TotalSeconds, 2)
                Write-Warning "Package download failed in $attemptSeconds seconds"
                Write-Log -message ('{0} :: Package download failed in {1} seconds - {2:o}' -f $MyInvocation.MyCommand.Name, $attemptSeconds, (Get-Date).ToUniversalTime()) -severity 'DEBUG'
                Write-Warning $_.Exception.Message
                if ($_.Exception.InnerException.Response.StatusCode -eq [System.Net.HttpStatusCode]::NotFound) {
                    Write-Warning "Request returned 404 Not Found. Aborting download."
                    Write-Log -message ('{0} :: Request returned 404 Not Found. Aborting download. - {1:o}' -f $MyInvocation.MyCommand.Name, (Get-Date).ToUniversalTime()) -severity 'DEBUG'
                    $retries = 0
                }
            }
            if ($retries -eq 0) {
                $totalSeconds = [math]::Round(($(Get-Date) - $downloadStartTime).TotalSeconds, 2)
                throw "Package download failed after $totalSeconds seconds"
            }
            Write-Warning "Waiting $interval seconds before retrying (retries left: $retries)..."
            Write-Log -message ('{0} :: Waiting {1} seconds before retrying (retries left: {2})... - {3:o}' -f $MyInvocation.MyCommand.Name, $interval, $retries, (Get-Date).ToUniversalTime()) -severity 'DEBUG'
            Start-Sleep -Seconds $interval
        }
        return $Path
    }
    finally {
        if (${function:Write-DeploymentFunctionTiming}) { Write-DeploymentFunctionTiming $MyInvocation.MyCommand.Name $functionStartedUtc $functionInvocationId -DurationSeconds $functionTimer.Elapsed.TotalSeconds }
    }
}

function Get-WinDisplayVersion {
    $functionStartedUtc = [datetimeoffset]::UtcNow
    $functionTimer = [Diagnostics.Stopwatch]::StartNew()
    $functionInvocationId = [guid]::NewGuid()
    if (${function:Write-DeploymentFunctionTiming}) { Write-DeploymentFunctionTiming $MyInvocation.MyCommand.Name $functionStartedUtc $functionInvocationId -Start }
    try {
        (Get-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion').DisplayVersion
    }
    finally {
        if (${function:Write-DeploymentFunctionTiming}) { Write-DeploymentFunctionTiming $MyInvocation.MyCommand.Name $functionStartedUtc $functionInvocationId -DurationSeconds $functionTimer.Elapsed.TotalSeconds }
    }
}

function Set-SSH {
    $functionStartedUtc = [datetimeoffset]::UtcNow
    $functionTimer = [Diagnostics.Stopwatch]::StartNew()
    $functionInvocationId = [guid]::NewGuid()
    if (${function:Write-DeploymentFunctionTiming}) { Write-DeploymentFunctionTiming $MyInvocation.MyCommand.Name $functionStartedUtc $functionInvocationId -Start }
    try {
        $sshdService = Get-Service -Name sshd -ErrorAction SilentlyContinue
        if (-not $sshdService -or $bootstrapSkipReason) {
            $sshDirectory = Join-Path $env:ProgramData 'ssh'
            $config = Join-Path $sshDirectory 'sshd_config'
            $keys = Join-Path $sshDirectory 'administrators_authorized_keys'
            New-Item -ItemType Directory -Path $sshDirectory -Force | Out-Null

            if ($bootstrapSkipReason) {
                Copy-Item -LiteralPath 'D:\scripts\recovery_authorized_keys' -Destination $keys -Force
                Copy-Item -LiteralPath 'D:\scripts\recovery_sshd_config' -Destination $config -Force
                $installer = 'D:\scripts\recovery_OpenSSH.msi'
            }
            else {
                $sshAssets = "https://raw.githubusercontent.com/mozilla-platform-ops/worker-images/$worker_images_revision/provisioners/windows/MDC1Windows/ssh"
                Invoke-DownloadWithRetry "$sshAssets/authorized_keys" -Path $keys | Out-Null
                Invoke-DownloadWithRetry "$sshAssets/sshd_config" -Path $config | Out-Null
                $installer = Invoke-DownloadWithRetry 'https://github.com/PowerShell/Win32-OpenSSH/releases/download/v9.8.3.0p2-Preview/OpenSSH-Win64-v9.8.3.0.msi'
            }

            $acl = [System.Security.AccessControl.FileSecurity]::new()
            $acl.SetSecurityDescriptorSddlForm('O:BAG:BAD:P(A;;FA;;;SY)(A;;FA;;;BA)')
            Set-Acl -LiteralPath $keys -AclObject $acl
            Add-Content -LiteralPath $config -Encoding ASCII -Value @"

Match Group administrators
    AuthorizedKeysFile __PROGRAMDATA__/ssh/administrators_authorized_keys
"@

            if (-not $sshdService) {
                Get-WindowsCapability -Online | Where-Object { $_.Name -match 'OpenSSH' -and $_.State -eq 'Present' } |
                    ForEach-Object { Remove-WindowsCapability -Online -Name $_.Name | Out-Null }
                $install = Start-Process -FilePath msiexec.exe -ArgumentList "/i `"$installer`" /quiet /norestart ADDLOCAL=Server" -Wait -PassThru -NoNewWindow
                if ($install.ExitCode -notin 0, 3010) { throw "OpenSSH installation failed: $($install.ExitCode)." }
                [Environment]::SetEnvironmentVariable('Path', [Environment]::GetEnvironmentVariable('Path', 'Machine') + ';' + $env:ProgramFiles + '\OpenSSH', 'Machine')
            }

            if (-not (Get-NetFirewallRule -Name 'AllowSSH' -ErrorAction SilentlyContinue)) {
                # Port 22 is restricted by the upstream VPN/firewall. Workgroup nodes can be Public.
                New-NetFirewallRule -Name 'AllowSSH' -DisplayName 'Allow SSH' -Profile Any -Direction Inbound -Action Allow -Protocol TCP -LocalPort 22 | Out-Null
            }
            # Reload the policy even if the MSI or baked image already started sshd.
            Restart-Service -Name sshd
        }
        Set-Service -Name sshd -StartupType Automatic
        Start-Service -Name sshd
    }
    finally {
        if (${function:Write-DeploymentFunctionTiming}) { Write-DeploymentFunctionTiming $MyInvocation.MyCommand.Name $functionStartedUtc $functionInvocationId -DurationSeconds $functionTimer.Elapsed.TotalSeconds }
    }
}

function Set-WinRM {
    [CmdletBinding()]
    param (
        [int]$Retries = 2,
        [int]$DelaySeconds = 10
    )

    $functionStartedUtc = [datetimeoffset]::UtcNow
    $functionTimer = [Diagnostics.Stopwatch]::StartNew()
    $functionInvocationId = [guid]::NewGuid()
    if (${function:Write-DeploymentFunctionTiming}) { Write-DeploymentFunctionTiming $MyInvocation.MyCommand.Name $functionStartedUtc $functionInvocationId -Start }
    try {
        Write-Log -message ('{0} :: Preparing to enable WinRM (retries={1}, delay={2}s)' -f $MyInvocation.MyCommand.Name, $Retries, $DelaySeconds) -severity 'DEBUG'

        for ($attempt = 1; $attempt -le $Retries; $attempt++) {
            try {
                Write-Log -message ('{0} :: Attempt {1}/{2}' -f $MyInvocation.MyCommand.Name, $attempt, $Retries) -severity 'DEBUG'

                # Prefer the NIC with the default route
                $defaultRoute = Get-NetRoute -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue |
                                Sort-Object -Property RouteMetric, IfIndex | Select-Object -First 1

                $activeAdapter = $null
                if ($null -ne $defaultRoute) {
                    $activeAdapter = Get-NetAdapter -IfIndex $defaultRoute.IfIndex -ErrorAction SilentlyContinue
                }
                if ($null -eq $activeAdapter) {
                    $activeAdapter = Get-NetAdapter | Where-Object { $_.Status -eq 'Up' } |
                                     Sort-Object -Property IfIndex | Select-Object -First 1
                }

                if ($null -ne $activeAdapter) {
                    $netProfile = Get-NetConnectionProfile -InterfaceIndex $activeAdapter.IfIndex -ErrorAction SilentlyContinue
                    if ($null -eq $netProfile -or $netProfile.NetworkCategory -ne 'Private') {
                        Write-Log -message ('{0} :: Setting network category on {1} to Private (was: {2})' -f $MyInvocation.MyCommand.Name, $activeAdapter.Name, ($netProfile.NetworkCategory | ForEach-Object { $_ })) -severity 'DEBUG'
                        try {
                            Set-NetConnectionProfile -InterfaceIndex $activeAdapter.IfIndex -NetworkCategory Private -ErrorAction Stop
                        } catch {
                            Write-Log -message ('{0} :: WARN: Failed to set Private on {1}: {2}' -f $MyInvocation.MyCommand.Name, $activeAdapter.Name, $_.Exception.Message) -severity 'WARN'
                        }
                    }
                } else {
                    Write-Log -message ('{0} :: WARN: Could not determine an active adapter; continuing' -f $MyInvocation.MyCommand.Name) -severity 'WARN'
                }

                # Ensure WinRM service
                Set-Service -Name WinRM -StartupType Automatic -ErrorAction SilentlyContinue
                $svc = Get-Service -Name WinRM -ErrorAction SilentlyContinue
                if ($null -eq $svc -or $svc.Status -ne 'Running') {
                    Start-Service -Name WinRM -ErrorAction SilentlyContinue
                }

                # Configure remoting + listeners (idempotent)
                Write-Log -message ('{0} :: Running Enable-PSRemoting -Force -SkipNetworkProfileCheck' -f $MyInvocation.MyCommand.Name) -severity 'DEBUG'
                Enable-PSRemoting -Force -SkipNetworkProfileCheck

                # Firewall rule (idempotent)
                if (-not (Get-NetFirewallRule -DisplayName 'WinRM HTTP-In' -ErrorAction SilentlyContinue)) {
                    New-NetFirewallRule -DisplayName 'WinRM HTTP-In' -Name 'WinRM-HTTP-In' -Profile Domain,Private,Public `
                        -Direction Inbound -Action Allow -Protocol TCP -LocalPort 5985 | Out-Null
                }

                # Validate listener + port
                $hasListener = $false
                try {
                    $listeners = Get-ChildItem WSMan:\localhost\Listener -ErrorAction Stop
                    $hasListener = ($listeners | Where-Object { $_.Keys['Transport'] -eq 'HTTP' }).Count -ge 1
                } catch { $hasListener = $false }

                $portOk = $false
                try { $portOk = [bool](Test-NetConnection -ComputerName 'localhost' -Port 5985 -InformationLevel Quiet) } catch { $portOk = $false }

                $svc = Get-Service -Name WinRM -ErrorAction SilentlyContinue
                $ok = ($svc -and $svc.Status -eq 'Running' -and $hasListener -and $portOk)
                Write-Log -message ('{0} :: Validation -> Service={1}; Listener={2}; Port5985={3}' -f $MyInvocation.MyCommand.Name, ($svc.Status | ForEach-Object { $_ }), $hasListener, $portOk) -severity 'DEBUG'

                if ($ok) {
                    Write-Log -message ('{0} :: WinRM is READY' -f $MyInvocation.MyCommand.Name) -severity 'DEBUG'
                    return $true
                }
                throw "Validation failed (Service/Listener/Port not ready)."
            }
            catch {
                Write-Log -message ('{0} :: Attempt {1} failed: {2}' -f $MyInvocation.MyCommand.Name, $attempt, $_.Exception.Message) -severity 'WARN'
                if ($attempt -lt $Retries) {
                    Write-Log -message ('{0} :: Sleeping {1}s before retry' -f $MyInvocation.MyCommand.Name, $DelaySeconds) -severity 'DEBUG'
                    Start-Sleep -Seconds $DelaySeconds
                }
            }
        }

        Write-Log -message ('{0} :: WinRM could not be enabled after {1} attempts (continuing anyway)' -f $MyInvocation.MyCommand.Name, $Retries) -severity 'WARN'
        return $false
    }
    finally {
        if (${function:Write-DeploymentFunctionTiming}) { Write-DeploymentFunctionTiming $MyInvocation.MyCommand.Name $functionStartedUtc $functionInvocationId -DurationSeconds $functionTimer.Elapsed.TotalSeconds }
    }
}

function Set-PXEWin10 {
    begin {
        $functionStartedUtc = [datetimeoffset]::UtcNow
        $functionTimer = [Diagnostics.Stopwatch]::StartNew()
        $functionInvocationId = [guid]::NewGuid()
        if (${function:Write-DeploymentFunctionTiming}) { Write-DeploymentFunctionTiming $MyInvocation.MyCommand.Name $functionStartedUtc $functionInvocationId -Start }
        Write-Log -message ('{0} :: begin - {1:o}' -f $MyInvocation.MyCommand.Name, (Get-Date).ToUniversalTime()) -severity 'DEBUG'
    }
    process {
        try {
            $tempPath = "C:\temp\"
            New-Item -ItemType Directory -Force -Path $tempPath -ErrorAction SilentlyContinue | Out-Null
            bcdedit /enum firmware > "$tempPath\firmware.txt"
            $fwBootMgr = Select-String -Path "$tempPath\firmware.txt" -Pattern "{fwbootmgr}"
            if (!$fwBootMgr) {
                Write-Log -message ('{0} :: Device is configured for Legacy Boot. Exiting!' -f $MyInvocation.MyCommand.Name) -severity 'DEBUG'
                Exit 999
            }
            Try {
                $pxeGUID = ((Get-Content "$tempPath\firmware.txt" | Select-String "IPV4|EFI Network" -Context 1 -ErrorAction Stop).context.precontext)[0]
                $pxeGUID = '{' + $pxeGUID.split('{')[1]
                bcdedit /set "{fwbootmgr}" bootsequence "$pxeGUID"
                Write-Log -message ('{0} :: Device will PXE boot. Restarting' -f $MyInvocation.MyCommand.Name) -severity 'DEBUG'
                Restart-Computer -Force
            } Catch {
                Write-Log -message ('{0} :: Unable to set next boot to PXE. Exiting!' -f $MyInvocation.MyCommand.Name) -severity 'DEBUG'
                Exit 888
            }
        }
        catch {
            if (${function:Write-DeploymentFunctionTiming}) { Write-DeploymentFunctionTiming $MyInvocation.MyCommand.Name $functionStartedUtc $functionInvocationId -DurationSeconds $functionTimer.Elapsed.TotalSeconds }
            throw
        }
    }
    end {
        try {
            Write-Log -message ('{0} :: end - {1:o}' -f $MyInvocation.MyCommand.Name, (Get-Date).ToUniversalTime()) -severity 'DEBUG'
        }
        finally {
            if (${function:Write-DeploymentFunctionTiming}) { Write-DeploymentFunctionTiming $MyInvocation.MyCommand.Name $functionStartedUtc $functionInvocationId -DurationSeconds $functionTimer.Elapsed.TotalSeconds }
        }
    }
}

function Invoke-DownloadWithRetryGithub {
    Param(
        [Parameter(Mandatory)] [string] $Url,
        [Alias("Destination")] [string] $Path,
        [string] $PAT
    )
    $functionStartedUtc = [datetimeoffset]::UtcNow
    $functionTimer = [Diagnostics.Stopwatch]::StartNew()
    $functionInvocationId = [guid]::NewGuid()
    if (${function:Write-DeploymentFunctionTiming}) { Write-DeploymentFunctionTiming $MyInvocation.MyCommand.Name $functionStartedUtc $functionInvocationId -Start }
    try {
        if (-not $Path) {
            $invalidChars = [IO.Path]::GetInvalidFileNameChars() -join ''
            $re = "[{0}]" -f [RegEx]::Escape($invalidChars)
            $fileName = [IO.Path]::GetFileName($Url) -replace $re
            if ([String]::IsNullOrEmpty($fileName)) { $fileName = [System.IO.Path]::GetRandomFileName() }
            $Path = Join-Path -Path "${env:Temp}" -ChildPath $fileName
        }
        Write-Log -message ('{0} :: Downloading {1} to {2}.' -f $MyInvocation.MyCommand.Name, $Url, $Path) -severity 'DEBUG'
        $interval = 30
        $downloadStartTime = Get-Date
        for ($retries = 20; $retries -gt 0; $retries--) {
            try {
                $attemptStartTime = Get-Date
                $Headers = @{
                    Accept                 = "application/vnd.github+json"
                    Authorization          = "Bearer $($PAT)"
                    "X-GitHub-Api-Version" = "2022-11-28"
                }
                Invoke-WebRequest -Uri $Url -Headers $Headers -OutFile $Path
                $attemptSeconds = [math]::Round(($(Get-Date) - $attemptStartTime).TotalSeconds, 2)
                Write-Log -message ('{0} :: Package downloaded in {1} seconds.' -f $MyInvocation.MyCommand.Name, $attemptSeconds) -severity 'DEBUG'
                break
            } catch {
                $attemptSeconds = [math]::Round(($(Get-Date) - $attemptStartTime).TotalSeconds, 2)
                Write-Log -message ('{0} :: Package download failed in {1} seconds.' -f $MyInvocation.MyCommand.Name, $attemptSeconds) -severity 'WARN'
                Write-Log -message ('{0} :: Download failed: {1}' -f $MyInvocation.MyCommand.Name, $_.Exception.Message) -severity 'WARN'
                if ($_.Exception.InnerException.Response.StatusCode -eq [System.Net.HttpStatusCode]::NotFound) {
                    Write-Log -message ('{0} :: Request returned 404 Not Found. Aborting download.' -f $MyInvocation.MyCommand.Name) -severity 'ERROR'
                    $retries = 0
                }
            }
            if ($retries -eq 0) {
                $totalSeconds = [math]::Round(($(Get-Date) - $downloadStartTime).TotalSeconds, 2)
                throw "Package download failed after $totalSeconds seconds"
            }
            Write-Log -message ('{0} :: Waiting {1} seconds before retrying (retries left: {2}).' -f $MyInvocation.MyCommand.Name, $interval, $retries) -severity 'WARN'
            Start-Sleep -Seconds $interval
        }
        return $Path
    }
    finally {
        if (${function:Write-DeploymentFunctionTiming}) { Write-DeploymentFunctionTiming $MyInvocation.MyCommand.Name $functionStartedUtc $functionInvocationId -DurationSeconds $functionTimer.Elapsed.TotalSeconds }
    }
}

# First logon and the startup task can overlap.
$bootstrapMutex = [System.Threading.Mutex]::new($false, 'Global\MozillaDeployBootstrap')
$ownsMutex = $false
try {
    if ($FirstLogon) {
        $winlogon = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon'
        New-ItemProperty -LiteralPath $winlogon -Name AutoLogonCount -Value 0 -PropertyType DWord -Force | Out-Null
    }
    try { $ownsMutex = $bootstrapMutex.WaitOne(0) }
    catch [System.Threading.AbandonedMutexException] { $ownsMutex = $true }
    if (-not $ownsMutex) { Write-Log -message ('{0} :: launcher already running.' -f $MyInvocation.MyCommand.Name) -severity 'DEBUG'; return }
    if ($bootstrapSkipReason) {
        Write-Log -message "Worker bootstrap skipped. $bootstrapSkipReason" -severity 'WARN'
        # A baked startup task can fire before Windows Installer is available.
        for ($attempt = 0; $attempt -lt 60; $attempt++) {
            $setup = Get-ItemProperty -Path 'HKLM:\SYSTEM\Setup'
            if (-not $setup.SystemSetupInProgress -and -not $setup.OOBEInProgress) { break }
            Start-Sleep -Seconds 10
        }
        if ($setup.SystemSetupInProgress -or $setup.OOBEInProgress) { throw 'Windows Setup is still in progress. Recovery SSH will retry on the next boot.' }
        $admin = Get-LocalUser | Where-Object { $_.SID.Value -match '-500$' }
        $password = ConvertTo-SecureString ([guid]::NewGuid().ToString('N') + 'Aa1!') -AsPlainText -Force
        $admin | Set-LocalUser -Password $password
        $admin | Enable-LocalUser
        Set-SSH
        powercfg.exe -x -standby-timeout-ac 0
        Write-Log -message 'Recovery SSH is configured. Redeploy after correcting the bootstrap prerequisites.'
        foreach ($name in 'RunDeployBootstrap', 'ConfigureRecoverySSH') {
            $task = Get-ScheduledTask -TaskName $name -ErrorAction SilentlyContinue
            if ($task) { Unregister-ScheduledTask -InputObject $task -Confirm:$false }
        }
        return
    }

    $stage = Get-ItemProperty -Path 'HKLM:\SOFTWARE\Mozilla\ronin_puppet' -ErrorAction SilentlyContinue
    if ($stage.bootstrap_stage -eq 'complete') { Write-Log -message ('{0} :: provisioning already complete.' -f $MyInvocation.MyCommand.Name) -severity 'DEBUG'; return }
    $running = Get-CimInstance Win32_Process -Filter "Name = 'powershell.exe'" | Where-Object {
        $_.CommandLine -match '(?i)(?:^|\s)-file\s+"?C:\\bootstrap\\bootstrap\.ps1"?(?:\s|$)'
    }
    if ($running) { Write-Log -message ('{0} :: bootstrap already running.' -f $MyInvocation.MyCommand.Name) -severity 'DEBUG'; return }

    Save-DeploymentBootstrapStart $bootstrapStartUtc
    Write-Log -message ('{0} :: begin - {1:o}' -f $MyInvocation.MyCommand.Name, (Get-Date).ToUniversalTime()) -severity 'DEBUG'

    powercfg.exe -x -standby-timeout-ac 0
    powercfg.exe -x -monitor-timeout-ac 0

    # Wait until internet works
    Test-ConnectionUntilOnline

    Write-Log -message ('{0} :: configuring SSH.' -f $MyInvocation.MyCommand.Name) -severity 'DEBUG'
    Set-SSH

    foreach ($file in 'D:\secrets\WorkerPoolId-1secret_date.yaml', 'D:\secrets\pat.txt') {
        if (-not (Test-Path -LiteralPath $file -PathType Leaf)) {
            throw "Required bootstrap file '$file' is missing. Restore the deployment secrets and redeploy."
        }
    }

    Write-Log -message ('{0} :: downloading bootstrap.ps1.' -f $MyInvocation.MyCommand.Name) -severity 'DEBUG'
    $bootstrapDir = 'C:\bootstrap'
    $directory = Get-Item -LiteralPath $bootstrapDir -Force -ErrorAction SilentlyContinue
    if ($directory -and (-not $directory.PSIsContainer -or ($directory.Attributes -band [IO.FileAttributes]::ReparsePoint))) {
        throw "Invalid bootstrap directory '$bootstrapDir'."
    }
    New-Item -ItemType Directory -Path $bootstrapDir -Force | Out-Null
    $acl = Get-Acl -LiteralPath $bootstrapDir
    $acl.SetSecurityDescriptorSddlForm('O:BAG:BAD:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)')
    Set-Acl -LiteralPath $bootstrapDir -AclObject $acl
    $local_bootstrap = "$bootstrapDir\bootstrap.ps1"
    $previousBootstrap = Get-Item -LiteralPath $local_bootstrap -Force -ErrorAction SilentlyContinue
    if ($previousBootstrap.PSIsContainer) { throw "Invalid bootstrap file '$local_bootstrap'." }
    if ($previousBootstrap) {
        Remove-Item -LiteralPath $local_bootstrap -Force -ErrorAction Stop
    }
    $splat = @{ Url = "https://raw.githubusercontent.com/mozilla-platform-ops/worker-images/$worker_images_revision/provisioners/windows/MDC1Windows/bootstrap.ps1"; Path = $local_bootstrap; PAT = Get-Content "D:\Secrets\pat.txt" }
    Invoke-DownloadWithRetryGithub @splat

    if (-Not (Test-Path -Path $local_bootstrap)) {
        throw 'Downloaded bootstrap.ps1 is missing; retry on next boot.'
    }

    # Wait for bootstrap so failures reach the startup task.
    New-Item -Path 'HKLM:\SOFTWARE\Mozilla' -Force | Out-Null
    New-Item -Path 'HKLM:\SOFTWARE\Mozilla\ronin_puppet' -Force | Out-Null
    New-ItemProperty -Path 'HKLM:\SOFTWARE\Mozilla\ronin_puppet' -Name worker_images_revision -Value $worker_images_revision -PropertyType String -Force | Out-Null
    New-ItemProperty -Path 'HKLM:\SOFTWARE\Mozilla\ronin_puppet' -Name fleetbench_deployment -Value 'FleetbenchDeploymentPlaceholder' -PropertyType String -Force | Out-Null
    Write-Log -message ('{0} :: starting bootstrap through PsExec.' -f $MyInvocation.MyCommand.Name) -severity 'DEBUG'
    $bootstrapArguments = @(
        '-i', '-s', '-accepteula', 'powershell.exe', '-ExecutionPolicy', 'Bypass', '-File', $local_bootstrap,
        '-worker_pool_id', 'WorkerPoolId',
        '-role', '1Role',
        '-src_Organisation', 'SRCOrganisation',
        '-src_Repository', 'SRCRepository',
        '-src_Branch', 'SRCBranch',
        '-hash', '1HASH',
        '-secret_date', '1secret_date',
        '-puppet_version', '1puppet_version',
        '-git_version', '1git_version',
        '-openvox_version', '1openvox_version',
        '-worker_images_revision', $worker_images_revision
    )
    if ($smokeCredentialId -match '^[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}$') {
        $bootstrapArguments += @('-smoke_credential_id', $smokeCredentialId)
    }
    $bootstrapProcess = Start-Process -FilePath 'D:\applications\psexec.exe' -Wait -PassThru -NoNewWindow -ArgumentList $bootstrapArguments
    Write-Log -message ('{0} :: PsExec/bootstrap returned {1}.' -f $MyInvocation.MyCommand.Name, $bootstrapProcess.ExitCode) -severity 'DEBUG'
    if ($bootstrapProcess.ExitCode -ne 0) { throw "PsExec/bootstrap failed: $($bootstrapProcess.ExitCode)" }
    Write-Log -message ('{0} :: end - {1:o}' -f $MyInvocation.MyCommand.Name, (Get-Date).ToUniversalTime()) -severity 'DEBUG'
}
catch {
    $failure = $_
    try { Write-Log -message ('{0} :: Failed: {1}' -f $MyInvocation.MyCommand.Name, $failure.Exception.Message) -severity 'ERROR' }
    catch { Write-Warning 'Get-Bootstrap :: could not write failure to the event log' }
    throw $failure
}
finally {
    if ($ownsMutex) { $bootstrapMutex.ReleaseMutex() }
    $bootstrapMutex.Dispose()
}
