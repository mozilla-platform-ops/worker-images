param(
    [string] $worker_pool_id,
    [string] $role,
    [string] $src_Organisation,
    [string] $src_Repository,
    [string] $src_Branch,
    [string] $hash,
    [string] $secret_date,
    [string] $puppet_version,
    [string] $git_version,
    [string] $openvox_version,
    [string] $worker_images_revision,
    [string] $image_provisioner = 'MDC1Windows',
    [guid] $smoke_credential_id = [guid]::Empty
)

$bootstrapStartedUtc = [datetimeoffset]::UtcNow
$bootstrapTimer = [Diagnostics.Stopwatch]::StartNew()
if ([string]::IsNullOrWhiteSpace($worker_images_revision)) {
    $worker_images_revision = (Get-ItemProperty -Path 'HKLM:\SOFTWARE\Mozilla\ronin_puppet' -Name worker_images_revision -ErrorAction SilentlyContinue).worker_images_revision
}
if ($worker_images_revision -and $worker_images_revision -notmatch '^[0-9a-fA-F]{40}$') {
    throw 'bootstrap received an invalid worker-images revision.'
}

$timingScript = 'D:\deployment-timing\Write-DeploymentTiming.ps1'
function Write-BootstrapTiming {
    param([string]$Event, [string]$Since, [datetimeoffset]$Timestamp, [Nullable[double]]$DurationSeconds, [string]$Detail)

    try {
        if (Test-Path -LiteralPath $timingScript -PathType Leaf -ErrorAction Stop) {
            & $timingScript -Event $Event -Since $Since -Timestamp $Timestamp -DurationSeconds $DurationSeconds -Detail $Detail
        }
    }
    catch { Write-Warning "Could not record bootstrap timing for '$Event': $($_.Exception.Message)" }
}

Write-BootstrapTiming bootstrap_start bootstrap_launcher_start $bootstrapStartedUtc

function Write-DeploymentFunctionTiming {
    param([string]$Name, [datetimeoffset]$StartedUtc, [guid]$InvocationId, [switch]$Start, [Nullable[double]]$DurationSeconds)

    $event = if ($Start) { 'function_start' } else { 'function_end' }
    $timestamp = if ($Start) { $StartedUtc } else { [datetimeoffset]::UtcNow }
    try {
        if (Test-Path -LiteralPath $timingScript -PathType Leaf -ErrorAction Stop) {
            & $timingScript -Event $event -Timestamp $timestamp -FunctionInvocationId $InvocationId -FunctionName $Name -FunctionScript 'bootstrap.ps1' -FunctionStartedUtc $StartedUtc -DurationSeconds $DurationSeconds
        }
    }
    catch { Write-Warning "Could not write function timing for '$Name': $($_.Exception.Message)" }
}

function Protect-PrivilegedDirectory {
    param([Parameter(Mandatory)][string] $Path)

    $functionStartedUtc = [datetimeoffset]::UtcNow
    $functionTimer = [Diagnostics.Stopwatch]::StartNew()
    $functionInvocationId = [guid]::NewGuid()
    if (${function:Write-DeploymentFunctionTiming}) { Write-DeploymentFunctionTiming $MyInvocation.MyCommand.Name $functionStartedUtc $functionInvocationId -Start }
    try {
        $directorySddl = 'O:BAG:BAD:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)'
        $fileSddl = 'O:BAG:BAD:P(A;;FA;;;SY)(A;;FA;;;BA)'
        $rootAcl = [System.Security.AccessControl.DirectorySecurity]::new()
        $rootAcl.SetSecurityDescriptorSddlForm($directorySddl)
        New-Item -ItemType Directory -Path $Path -Force | Out-Null
        Set-Acl -LiteralPath $Path -AclObject $rootAcl

        Get-ChildItem -LiteralPath $Path -Recurse -Force | ForEach-Object {
            $acl = if ($_.PSIsContainer) {
                [System.Security.AccessControl.DirectorySecurity]::new()
            } else {
                [System.Security.AccessControl.FileSecurity]::new()
            }
            $acl.SetSecurityDescriptorSddlForm($(if ($_.PSIsContainer) { $directorySddl } else { $fileSddl }))
            Set-Acl -LiteralPath $_.FullName -AclObject $acl
        }

        $access = [System.Security.AccessControl.AccessControlSections]::Access
        # Windows may add the AI flag when applying this protected DACL.
        if (((Get-Acl -LiteralPath $Path).GetSecurityDescriptorSddlForm($access) -replace '^D:PAI', 'D:P') -ne
            $rootAcl.GetSecurityDescriptorSddlForm($access)) {
            throw "Failed to restrict $Path to SYSTEM and Administrators."
        }
    }
    finally {
        if (${function:Write-DeploymentFunctionTiming}) { Write-DeploymentFunctionTiming $MyInvocation.MyCommand.Name $functionStartedUtc $functionInvocationId -DurationSeconds $functionTimer.Elapsed.TotalSeconds }
    }
}

# SECURITY: these paths contain provisioning secrets or scripts executed by SYSTEM.
# Reapply exact ACLs for existing images as well as newly deployed ones.
Protect-PrivilegedDirectory -Path "$env:systemdrive\bootstrap"
if (Test-Path -LiteralPath "$env:systemdrive\deploy") {
    Protect-PrivilegedDirectory -Path "$env:systemdrive\deploy"
}

# SECURITY: executable prerequisites are normally served from the RelOps-owned Azure Blob
# account, where write access is restricted to approved identities. HTTPS and Azure RBAC are
# the integrity trust boundary; a hash sidecar in that same account would not protect against
# a compromised authorized writer. Explicit GitHub fallback URLs are a separate trust source.
# Copied from https://github.com/actions/runner-images
function Invoke-DownloadWithRetry {
    <#
    .SYNOPSIS
        Downloads a file from a given URL with retry functionality.

    .DESCRIPTION
        The Invoke-DownloadWithRetry function downloads a file from the specified URL
        to the specified path. It includes retry functionality in case the download fails.

    .PARAMETER Url
        The URL of the file to download.

    .PARAMETER Path
        The path where the downloaded file will be saved. If not provided, a temporary path
        will be used.

    .EXAMPLE
        Invoke-DownloadWithRetry -Url "https://example.com/file.zip" -Path "C:\Downloads\file.zip"
        Downloads the file from the specified URL and saves it to the specified path.

    .EXAMPLE
        Invoke-DownloadWithRetry -Url "https://example.com/file.zip"
        Downloads the file from the specified URL and saves it to a temporary path.

    .OUTPUTS
        The path where the downloaded file is saved.
    #>

    Param
    (
        [Parameter(Mandatory)]
        [string] $Url,
        [Alias("Destination")]
        [string] $Path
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

            if ([String]::IsNullOrEmpty($fileName)) {
                $fileName = [System.IO.Path]::GetRandomFileName()
            }
            $Path = Join-Path -Path "${env:Temp}" -ChildPath $fileName
        }

        Write-Host "Downloading package from $Url to $Path..."
        Write-Log -message ('{0} :: Downloading {1} to {2} - {3:o}' -f $($MyInvocation.MyCommand.Name), $url, $path, (Get-Date).ToUniversalTime()) -severity 'DEBUG'

        $interval = 30
        $downloadStartTime = Get-Date
        for ($retries = 20; $retries -gt 0; $retries--) {
            try {
                $attemptStartTime = Get-Date
                (New-Object System.Net.WebClient).DownloadFile($Url, $Path)
                $attemptSeconds = [math]::Round(($(Get-Date) - $attemptStartTime).TotalSeconds, 2)
                Write-Host "Package downloaded in $attemptSeconds seconds"
                Write-Log -message ('{0} :: Package downloaded in {1} seconds - {2:o}' -f $($MyInvocation.MyCommand.Name), $attemptSeconds, (Get-Date).ToUniversalTime()) -severity 'DEBUG'
                break
            }
            catch {
                $attemptSeconds = [math]::Round(($(Get-Date) - $attemptStartTime).TotalSeconds, 2)
                Write-Warning "Package download failed in $attemptSeconds seconds"
                Write-Log -message ('{0} :: Package download failed in {1} seconds - {2:o}' -f $($MyInvocation.MyCommand.Name), $attemptSeconds, (Get-Date).ToUniversalTime()) -severity 'DEBUG'

                Write-Warning $_.Exception.Message

                if ($_.Exception.InnerException.Response.StatusCode -eq [System.Net.HttpStatusCode]::NotFound) {
                    Write-Warning "Request returned 404 Not Found. Aborting download."
                    Write-Log -message ('{0} :: Request returned 404 Not Found. Aborting download. - {1:o}' -f $($MyInvocation.MyCommand.Name), (Get-Date).ToUniversalTime()) -severity 'DEBUG'
                    $retries = 0
                }
            }

            if ($retries -eq 0) {
                $totalSeconds = [math]::Round(($(Get-Date) - $downloadStartTime).TotalSeconds, 2)
                throw "Package download failed after $totalSeconds seconds"
            }

            Write-Warning "Waiting $interval seconds before retrying (retries left: $retries)..."
            Write-Log -message ('{0} :: Waiting {1} seconds before retrying (retries left: {2})... - {3:o}' -f $($MyInvocation.MyCommand.Name), $interval, $retries, (Get-Date).ToUniversalTime()) -severity 'DEBUG'
            Start-Sleep -Seconds $interval
        }

        return $Path
    }
    finally {
        if (${function:Write-DeploymentFunctionTiming}) { Write-DeploymentFunctionTiming $MyInvocation.MyCommand.Name $functionStartedUtc $functionInvocationId -DurationSeconds $functionTimer.Elapsed.TotalSeconds }
    }
}



function Invoke-DownloadWithRetryGithub {
    <#
    .SYNOPSIS
        Downloads a file from a given URL with retry functionality.

    .DESCRIPTION
        The Invoke-DownloadWithRetry function downloads a file from the specified URL
        to the specified path. It includes retry functionality in case the download fails.

    .PARAMETER Url
        The URL of the file to download.

    .PARAMETER Path
        The path where the downloaded file will be saved. If not provided, a temporary path
        will be used.

    .EXAMPLE
        Invoke-DownloadWithRetry -Url "https://example.com/file.zip" -Path "C:\Downloads\file.zip"
        Downloads the file from the specified URL and saves it to the specified path.

    .EXAMPLE
        Invoke-DownloadWithRetry -Url "https://example.com/file.zip"
        Downloads the file from the specified URL and saves it to a temporary path.

    .OUTPUTS
        The path where the downloaded file is saved.
    #>

    Param
    (
        [Parameter(Mandatory)]
        [string] $Url,
        [Alias("Destination")]
        [string] $Path,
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

            if ([String]::IsNullOrEmpty($fileName)) {
                $fileName = [System.IO.Path]::GetRandomFileName()
            }
            $Path = Join-Path -Path "${env:Temp}" -ChildPath $fileName
        }

        Write-Host "Downloading package from $Url to $Path..."
        #Write-Log -message ('{0} :: Downloading {1} to {2} - {3:o}' -f $($MyInvocation.MyCommand.Name), $url, $path, (Get-Date).ToUniversalTime()) -severity 'DEBUG'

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
                $response = Invoke-WebRequest -Uri $Url -Headers $Headers -OutFile $Path
                $attemptSeconds = [math]::Round(($(Get-Date) - $attemptStartTime).TotalSeconds, 2)
                Write-Host "Package downloaded in $attemptSeconds seconds"
                Write-host "Status: $($response.statuscode)"
                #Write-Log -message ('{0} :: Package downloaded in {1} seconds - {2:o}' -f $($MyInvocation.MyCommand.Name), $attemptSeconds, (Get-Date).ToUniversalTime()) -severity 'DEBUG'
                break
            }
            catch {
                $attemptSeconds = [math]::Round(($(Get-Date) - $attemptStartTime).TotalSeconds, 2)
                Write-Warning "Package download failed in $attemptSeconds seconds"
                Write-host "Status: $($response.statuscode)"
                #Write-Log -message ('{0} :: Package download failed in {1} seconds - {2:o}' -f $($MyInvocation.MyCommand.Name), $attemptSeconds, (Get-Date).ToUniversalTime()) -severity 'DEBUG'

                Write-Warning $_.Exception.Message

                if ($_.Exception.InnerException.Response.StatusCode -eq [System.Net.HttpStatusCode]::NotFound) {
                    Write-Warning "Request returned 404 Not Found. Aborting download."
                    #Write-Log -message ('{0} :: Request returned 404 Not Found. Aborting download. - {1:o}' -f $($MyInvocation.MyCommand.Name), (Get-Date).ToUniversalTime()) -severity 'DEBUG'
                    $retries = 0
                }
            }

            if ($retries -eq 0) {
                $totalSeconds = [math]::Round(($(Get-Date) - $downloadStartTime).TotalSeconds, 2)
                throw "Package download failed after $totalSeconds seconds"
            }

            Write-Warning "Waiting $interval seconds before retrying (retries left: $retries)..."
            #Write-Log -message ('{0} :: Waiting {1} seconds before retrying (retries left: {2})... - {3:o}' -f $($MyInvocation.MyCommand.Name), $interval, $retries, (Get-Date).ToUniversalTime()) -severity 'DEBUG'
            Start-Sleep -Seconds $interval
        }

        return $Path
    }
    finally {
        if (${function:Write-DeploymentFunctionTiming}) { Write-DeploymentFunctionTiming $MyInvocation.MyCommand.Name $functionStartedUtc $functionInvocationId -DurationSeconds $functionTimer.Elapsed.TotalSeconds }
    }
}
# Copied from https://github.com/actions/runner-images
function Get-WindowsUpdateStates {
    <#
    .SYNOPSIS
        Retrieves the status of Windows updates.

    .DESCRIPTION
        The Get-WindowsUpdateStates function checks the Windows Event Log for specific event IDs related to Windows updates and returns a custom PowerShell object with the state and title of each update.

    .PARAMETER None
        This function does not take any parameters.

    .OUTPUTS
        PSCustomObject. This function returns a collection of custom PowerShell objects. Each object has two properties:
        - State: A string that represents the state of the update. Possible values are "Installed", "Failed", and "Running".
        - Title: A string that represents the title of the update.

    .NOTES
        Event IDs used:
        - 19: Installation Successful: Windows successfully installed the following update
        - 20: Installation Failure: Windows failed to install the following update with error
        - 43: Installation Started: Windows has started installing the following update
    #>

    $functionStartedUtc = [datetimeoffset]::UtcNow
    $functionTimer = [Diagnostics.Stopwatch]::StartNew()
    $functionInvocationId = [guid]::NewGuid()
    if (${function:Write-DeploymentFunctionTiming}) { Write-DeploymentFunctionTiming $MyInvocation.MyCommand.Name $functionStartedUtc $functionInvocationId -Start }
    try {
        $completedUpdates = @{}
        $filter = @{
            LogName      = "System"
            Id           = 19, 20, 43
            ProviderName = "Microsoft-Windows-WindowsUpdateClient"
        }
        $events = Get-WinEvent -FilterHashtable $filter -ErrorAction SilentlyContinue | Sort-Object Id

        foreach ( $event in $events ) {
            switch ( $event.Id ) {
                19 {
                    $state = "Installed"
                    $title = $event.Properties[0].Value
                    $completedUpdates[$title] = ""
                    break
                }
                20 {
                    $state = "Failed"
                    $title = $event.Properties[1].Value
                    $completedUpdates[$title] = ""
                    break
                }
                43 {
                    $state = "Running"
                    $title = $event.Properties[0].Value
                    break
                }
            }

            # Skip update started event if it was already completed
            if ( $state -eq "Running" -and $completedUpdates.ContainsKey($title) ) {
                continue
            }

            [PSCustomObject]@{
                State = $state
                Title = $title
            }
        }
    }
    finally {
        if (${function:Write-DeploymentFunctionTiming}) { Write-DeploymentFunctionTiming $MyInvocation.MyCommand.Name $functionStartedUtc $functionInvocationId -DurationSeconds $functionTimer.Elapsed.TotalSeconds }
    }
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

function Set-SSH {
    [CmdletBinding()]
    param (
        [Switch]
        $DownloadKeys
    )

    ## OpenSSH
    $functionStartedUtc = [datetimeoffset]::UtcNow
    $functionTimer = [Diagnostics.Stopwatch]::StartNew()
    $functionInvocationId = [guid]::NewGuid()
    if (${function:Write-DeploymentFunctionTiming}) { Write-DeploymentFunctionTiming $MyInvocation.MyCommand.Name $functionStartedUtc $functionInvocationId -Start }
    try {
        $sshdService = Get-Service -Name sshd -ErrorAction SilentlyContinue
        if ($null -eq $sshdService) {
            Write-Log -message ('{0} :: Enabling OpenSSH.' -f $($MyInvocation.MyCommand.Name)) -severity 'DEBUG'
            $sshCapability = Get-WindowsCapability -Online | Where-Object { $_.Name -match "OpenSSH" }
            foreach ($ssh in $sshCapability) {
                if ($ssh.State -eq "Present") {
                    Write-Log -message ('{0} :: Uninstalling {1}.' -f $($MyInvocation.MyCommand.Name), $ssh.name) -severity 'DEBUG'
                    Remove-WindowsCapability -Online -Name $ssh.name
                }
            }
            Write-Log -message ('{0} :: Enabling OpenSSH.' -f $($MyInvocation.MyCommand.Name)) -severity 'DEBUG'
            $destinationDirectory = "C:\users\administrator\.ssh"
            $authorized_keys = $destinationDirectory + "\authorized_keys"
            New-Item -ItemType Directory -Path $destinationDirectory -Force
            ## Now let's install it
            $win32_openssh = Invoke-DownloadWithRetry "https://github.com/PowerShell/Win32-OpenSSH/releases/download/v9.8.3.0p2-Preview/OpenSSH-Win64-v9.8.3.0.msi"
            ## Install the server component
            $install = Start-Process -FilePath msiexec.exe -ArgumentList "/i $win32_openssh /quiet /norestart ADDLOCAL=Server" -Wait -PassThru -NoNewWindow
            Write-host "win32_openssh install exit code: $($install.ExitCode)"
            Invoke-DownloadWithRetry "https://raw.githubusercontent.com/mozilla-platform-ops/worker-images/$worker_images_revision/provisioners/windows/MDC1Windows/ssh/authorized_keys" -Path $authorized_keys
            Invoke-DownloadWithRetry "https://raw.githubusercontent.com/mozilla-platform-ops/worker-images/$worker_images_revision/provisioners/windows/MDC1Windows/ssh/sshd_config" -Path "C:\programdata\ssh\sshd_config"
            $sshdService = Get-Service -Name ssh* -ErrorAction SilentlyContinue
            foreach ($s in $sshdService) {
                Write-host "sshdService status: $($s.status)"
                Write-Log -message ('{0} :: sshdService status: {1}' -f $($MyInvocation.MyCommand.Name), $s.status) -severity 'DEBUG'
            }
            ## Refresh env variable for ssh to work
            [Environment]::SetEnvironmentVariable("Path", [Environment]::GetEnvironmentVariable("Path", [System.EnvironmentVariableTarget]::Machine) + ';' + ${Env:ProgramFiles} + '\OpenSSH', [System.EnvironmentVariableTarget]::Machine)
            $sshfw = @{
                # SECURITY: port 22 is reachable only through the upstream VPN/firewall;
                # Profile Any is required because these workgroup NUCs may classify as Public.
                Name        = "AllowSSH"
                DisplayName = "Allow SSH"
                Description = "Allow SSH traffic on port 22"
                Profile     = "Any"
                Direction   = "Inbound"
                Action      = "Allow"
                Protocol    = "TCP"
                LocalPort   = 22
            }
            New-NetFirewallRule @sshfw
        }
        else {
            Write-Log -message ('{0} :: SSHd is running.' -f $($MyInvocation.MyCommand.Name)) -severity 'DEBUG'
            if ($sshdService.Status -ne 'Running') {
                Start-Service sshd
                Set-Service -Name sshd -StartupType Automatic
            }
            else {
                Write-Log -message ('{0} :: SSHD service is already running.' -f $($MyInvocation.MyCommand.Name)) -severity 'DEBUG'
            }
        }
    }
    finally {
        if (${function:Write-DeploymentFunctionTiming}) { Write-DeploymentFunctionTiming $MyInvocation.MyCommand.Name $functionStartedUtc $functionInvocationId -DurationSeconds $functionTimer.Elapsed.TotalSeconds }
    }
}

function Set-WinRM {
    [CmdletBinding()]
    param (

    )
    ## WinRM
    $functionStartedUtc = [datetimeoffset]::UtcNow
    $functionTimer = [Diagnostics.Stopwatch]::StartNew()
    $functionInvocationId = [guid]::NewGuid()
    if (${function:Write-DeploymentFunctionTiming}) { Write-DeploymentFunctionTiming $MyInvocation.MyCommand.Name $functionStartedUtc $functionInvocationId -Start }
    try {
        Write-Log -message ('{0} :: Enabling WinRM.' -f $($MyInvocation.MyCommand.Name)) -severity 'DEBUG'
        $hardware = Get-CimInstance -ClassName Win32_ComputerSystem | Select-Object -Property Manufacturer, Model
        $model = $hardware.Model
        switch ($model) {
            "ProLiant m710x Server Cartridge" {
                Set-NetConnectionProfile -NetworkCategory "Private"
            }
            Default {
                $adapter = Get-NetAdapter | Where-Object { $psitem.name -match "Ethernet" }
                $network_category = Get-NetConnectionProfile -InterfaceAlias $adapter.Name
                ## WinRM only works on the the active network interface if it is set to private
                if ($network_category.NetworkCategory -ne "Private") {
                    Set-NetConnectionProfile -InterfaceAlias $adapter.name -NetworkCategory "Private"
                }
            }
        }
        Enable-PSRemoting -Force
    }
    finally {
        if (${function:Write-DeploymentFunctionTiming}) { Write-DeploymentFunctionTiming $MyInvocation.MyCommand.Name $functionStartedUtc $functionInvocationId -DurationSeconds $functionTimer.Elapsed.TotalSeconds }
    }
}

function Set-Logging {
    param (
        [string] $ext_src = "https://roninpuppetassets.blob.core.windows.net/binaries/prerequisites",
        [string] $local_dir = "$env:systemdrive\BootStrap",
        [string] $nxlog_msi = "nxlog-ce-2.10.2150.msi",
        [string] $nxlog_conf = "nxlog.conf",
        [string] $nxlog_pem = "papertrail-bundle.pem",
        [string] $nxlog_dir = "$env:systemdrive\Program Files (x86)\nxlog"
    )
    begin {
        $functionStartedUtc = [datetimeoffset]::UtcNow
        $functionTimer = [Diagnostics.Stopwatch]::StartNew()
        $functionInvocationId = [guid]::NewGuid()
        if (${function:Write-DeploymentFunctionTiming}) { Write-DeploymentFunctionTiming $MyInvocation.MyCommand.Name $functionStartedUtc $functionInvocationId -Start }
        Write-Host ('{0} :: begin - {1:o}' -f $($MyInvocation.MyCommand.Name), (Get-Date).ToUniversalTime())
    }
    process {
        # --- nxlog: skip when it is already present (consume the prebake) ---
        # Version doesn't matter here - if nxlog is installed at all (service present or the binary
        # is on disk), move on without reinstalling. Its conf + papertrail cert are baked alongside it.
        try {
            if ((Get-Service -Name nxlog -ErrorAction SilentlyContinue) -or (Test-Path "$nxlog_dir\nxlog.exe")) {
                Write-Host ('{0} :: nxlog already installed; skipping install' -f $($MyInvocation.MyCommand.Name))
                return
            }
            $null = New-Item -ItemType Directory -Force -Path $local_dir -ErrorAction SilentlyContinue
            Invoke-DownloadWithRetry $ext_src/$nxlog_msi -Path $local_dir\$nxlog_msi
            #Invoke-WebRequest $ext_src/$nxlog_msi -outfile $local_dir\$nxlog_msi -UseBasicParsing
            msiexec /i $local_dir\$nxlog_msi /passive
            while (!(Test-Path "$nxlog_dir\conf\")) { Start-Sleep 10 }
            Invoke-DownloadWithRetry -Url $ext_src/$nxlog_conf -Path "$nxlog_dir\conf\$nxlog_conf"
            #Invoke-WebRequest  $ext_src/$nxlog_conf -outfile "$nxlog_dir\conf\$nxlog_conf" -UseBasicParsing
            while (!(Test-Path "$nxlog_dir\conf\")) { Start-Sleep 10 }
            Invoke-DownloadWithRetry -Url $ext_src/$nxlog_pem -Path "$nxlog_dir\cert\$nxlog_pem"
            #Invoke-WebRequest  $ext_src/$nxlog_pem -outfile "$nxlog_dir\cert\$nxlog_pem" -UseBasicParsing
            Restart-Service -Name nxlog -force
        }
        catch {
            if (${function:Write-DeploymentFunctionTiming}) { Write-DeploymentFunctionTiming $MyInvocation.MyCommand.Name $functionStartedUtc $functionInvocationId -DurationSeconds $functionTimer.Elapsed.TotalSeconds }
            throw
        }
    }
    end {
        try {
            Write-Host ('{0} :: end - {1:o}' -f $($MyInvocation.MyCommand.Name), (Get-Date).ToUniversalTime())
        }
        finally {
            if (${function:Write-DeploymentFunctionTiming}) { Write-DeploymentFunctionTiming $MyInvocation.MyCommand.Name $functionStartedUtc $functionInvocationId -DurationSeconds $functionTimer.Elapsed.TotalSeconds }
        }
    }
}

function Get-PSModules {
    param (
        [array]$modules = @(
            "ugit",
            "Powershell-Yaml"
        )
    )
    begin {
        $functionStartedUtc = [datetimeoffset]::UtcNow
        $functionTimer = [Diagnostics.Stopwatch]::StartNew()
        $functionInvocationId = [guid]::NewGuid()
        if (${function:Write-DeploymentFunctionTiming}) { Write-DeploymentFunctionTiming $MyInvocation.MyCommand.Name $functionStartedUtc $functionInvocationId -Start }
        Write-Log -message ('{0} :: begin - {1:o}' -f $MyInvocation.MyCommand.Name, (Get-Date).ToUniversalTime()) -severity 'DEBUG'
    }
    process {
        ## Force TLS 1.2 to get around SSL errors with PowerShell Gallery
        ## https://github.com/PowerShell/PowerShellGallery/issues/328
        try {
            [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

            # NuGet provider: check ONCE, then install directly if missing. The old loop polled
            # 10x with 60s sleeps (~9 min) for a provider that never appears on its own, THEN
            # installed it anyway - pure dead time. On the baked WIM the provider is pre-installed
            # (bake-bootstrap), so this check passes immediately.
            $nugetProvider = Get-PackageProvider -Name NuGet -ListAvailable -ForceBootstrap -ErrorAction SilentlyContinue
            if ($null -eq $nugetProvider) {
                Write-Log -message ('{0} :: NuGet provider absent; installing.' -f $MyInvocation.MyCommand.Name) -severity 'DEBUG'
                try {
                    Install-PackageProvider -Name NuGet -MinimumVersion 2.8.5.208 -Force -Confirm:$false -ForceBootstrap -ErrorAction Stop
                }
                catch {
                    Write-Log -message ('{0} :: Failed to install NuGet Package Provider: {1}' -f $MyInvocation.MyCommand.Name, $_.Exception.Message) -severity 'ERROR'
                }
                $nugetProvider = Get-PackageProvider -Name NuGet -ListAvailable -ForceBootstrap -ErrorAction SilentlyContinue
                if ($null -eq $nugetProvider) {
                    Write-Log -message ('{0} :: NuGet provider still not available after install attempt; exiting 3' -f $MyInvocation.MyCommand.Name) -severity 'ERROR'
                    Write-Host exit 3
                    return
                }
            }
            Write-Log -message ('{0} :: NuGet provider present.' -f $MyInvocation.MyCommand.Name) -severity 'DEBUG'

            foreach ($module in $modules) {
                $hit = Get-Module -Name $module
                Write-Log -message ('{0} :: Installing {1} module' -f $MyInvocation.MyCommand.Name, $module) -severity 'DEBUG'

                if ($null -eq $hit -and -not (Get-Module -Name $module -ListAvailable)) {
                    try {
                        Install-Module -Name $module -AllowClobber -Force -Confirm:$false -ErrorAction Stop
                    }
                    catch {
                        Write-Log -message ('{0} :: Failed to install {1}: {2}' -f $MyInvocation.MyCommand.Name, $module, $_.Exception.Message) -severity 'ERROR'
                    }

                    if (-not (Get-Module -Name $module -ListAvailable)) {
                        Write-Log -message ('{0} :: {1} module did not install; exiting 3' -f $MyInvocation.MyCommand.Name, $module) -severity 'ERROR'
                        Write-Host exit 3
                        return
                    }
                }
                else {
                    Write-Log -message ('{0} :: {1} module is present' -f $MyInvocation.MyCommand.Name, $module) -severity 'DEBUG'
                }

                try {
                    Import-Module -Name $module -Force -PassThru | Out-Null
                    Write-Log -message ('{0} :: Imported module {1}' -f $MyInvocation.MyCommand.Name, $module) -severity 'DEBUG'
                }
                catch {
                    Write-Log -message ('{0} :: Failed to import module {1}: {2}' -f $MyInvocation.MyCommand.Name, $module, $_.Exception.Message) -severity 'ERROR'
                    Write-Host exit 3
                    return
                }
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

# Return the highest installed version (as [version]) matching any of the given
# Uninstall-registry DisplayName patterns, or $null if not installed.
function Get-InstalledVersion {
    param (
        [Parameter(Mandatory)]
        [string[]] $NameLike
    )
    $functionStartedUtc = [datetimeoffset]::UtcNow
    $functionTimer = [Diagnostics.Stopwatch]::StartNew()
    $functionInvocationId = [guid]::NewGuid()
    if (${function:Write-DeploymentFunctionTiming}) { Write-DeploymentFunctionTiming $MyInvocation.MyCommand.Name $functionStartedUtc $functionInvocationId -Start }
    try {
        $uninstallKeys = @(
            'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
            'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*'
        )
        $found = $null
        $entries = Get-ItemProperty $uninstallKeys -ErrorAction SilentlyContinue
        foreach ($pattern in $NameLike) {
            foreach ($e in ($entries | Where-Object { $_.DisplayName -like $pattern -and $_.DisplayVersion })) {
                # Normalise e.g. "2.54.0.windows.1" / "8.19.2" -> a comparable [version].
                $m = [regex]::Match([string]$e.DisplayVersion, '\d+(\.\d+){1,3}')
                if ($m.Success) {
                    try {
                        $v = [version]$m.Value
                        if ($null -eq $found -or $v -gt $found) { $found = $v }
                    }
                    catch { }
                }
            }
        }
        return $found
    }
    finally {
        if (${function:Write-DeploymentFunctionTiming}) { Write-DeploymentFunctionTiming $MyInvocation.MyCommand.Name $functionStartedUtc $functionInvocationId -DurationSeconds $functionTimer.Elapsed.TotalSeconds }
    }
}

# True when $Installed is present and >= the $Minimum version string.
function Test-VersionAtLeast {
    param (
        [version] $Installed,
        [string]  $Minimum
    )
    $functionStartedUtc = [datetimeoffset]::UtcNow
    $functionTimer = [Diagnostics.Stopwatch]::StartNew()
    $functionInvocationId = [guid]::NewGuid()
    if (${function:Write-DeploymentFunctionTiming}) { Write-DeploymentFunctionTiming $MyInvocation.MyCommand.Name $functionStartedUtc $functionInvocationId -Start }
    try {
        if ($null -eq $Installed) { return $false }
        $m = [regex]::Match([string]$Minimum, '\d+(\.\d+){1,3}')
        if (-not $m.Success) { return $false }
        try { return ($Installed -ge [version]$m.Value) } catch { return $false }
    }
    finally {
        if (${function:Write-DeploymentFunctionTiming}) { Write-DeploymentFunctionTiming $MyInvocation.MyCommand.Name $functionStartedUtc $functionInvocationId -DurationSeconds $functionTimer.Elapsed.TotalSeconds }
    }
}

function Get-PreRequ {
    param (
        [string]
        $puppet_version,
        [string]
        $openvox_version,
        [string]
        $git_version,
        [string]
        $ext_src = "https://roninpuppetassets.blob.core.windows.net/binaries/prerequisites"
    )
    begin {
        $functionStartedUtc = [datetimeoffset]::UtcNow
        $functionTimer = [Diagnostics.Stopwatch]::StartNew()
        $functionInvocationId = [guid]::NewGuid()
        if (${function:Write-DeploymentFunctionTiming}) { Write-DeploymentFunctionTiming $MyInvocation.MyCommand.Name $functionStartedUtc $functionInvocationId -Start }
        Write-Log -message ('{0} :: begin - {1:o}' -f $($MyInvocation.MyCommand.Name), (Get-Date).ToUniversalTime()) -severity 'DEBUG'
    }
    process {
        # The versions passed in (from pools.yml) are treated as a MINIMUM. With the
        # pre-baked install.wim these tools are already present at the win defaults, so
        # we detect the installed version and only download/install when the box is
        # missing the tool or is below the pools.yml minimum.
        try {
            if ($openvox_version) {
                $puppet     = "openvox-agent-$openvox_version-x64.msi"
                $agentMin   = $openvox_version
                $agentNames = @('OpenVox Agent*', 'Openvox*', '*openvox-agent*')
                $agentLabel = 'OpenVox agent'
            }
            else {
                $puppet     = ("puppet-agent-{0}-x64.msi") -f $puppet_version
                $agentMin   = $puppet_version
                $agentNames = @('Puppet Agent*', '*puppet-agent*')
                $agentLabel = 'Puppet agent'
            }

            switch ($env:PROCESSOR_ARCHITECTURE) {
                "AMD64" {
                    $git = "Git-$($git_version)-64-bit.exe"
                }
                "ARM64" {
                    $git = "Git-$($git_version)-arm64.exe"
                }
                Default {
                    $git = "Git-$($git_version)-64-bit.exe"
                }
            }
            # Git for Windows names a fourth-component rebuild 2.56.0.2 but tags it v2.56.0.windows.2.
            $git_release = if ($git_version -match '^(\d+\.\d+\.\d+)\.(\d+)$') {
                "$($Matches[1]).windows.$($Matches[2])"
            } else {
                "$git_version.windows.1"
            }
            $git_url = "https://github.com/git-for-windows/git/releases/download/v$git_release/$($git)"

            # --- Agent (Puppet/OpenVox): skip when baked WIM already meets the minimum ---
            $agentInstalled = Get-InstalledVersion -NameLike $agentNames
            if (Test-VersionAtLeast -Installed $agentInstalled -Minimum $agentMin) {
                Write-Log -Message ('{0} :: {1} {2} already present (>= min {3}); skipping install' -f $($MyInvocation.MyCommand.Name), $agentLabel, $agentInstalled, $agentMin) -severity 'DEBUG'
                Write-Host ('{0} :: {1} {2} satisfies minimum {3}; skipping install' -f $($MyInvocation.MyCommand.Name), $agentLabel, $agentInstalled, $agentMin)
            }
            else {
                Write-Log -Message ('{0} :: {1} install needed (installed={2}, min={3})' -f $($MyInvocation.MyCommand.Name), $agentLabel, $agentInstalled, $agentMin) -severity 'DEBUG'
                if (-Not (Test-Path "$env:systemdrive\$puppet")) {
                    Invoke-DownloadWithRetry "$ext_src/$puppet" -Path "$env:systemdrive\$puppet"
                }
                if (-Not (Test-Path "$env:systemdrive\$puppet")) {
                    Write-Log -Message ('{0} :: {1} failed to download' -f $($MyInvocation.MyCommand.Name), $agentLabel) -severity 'ERROR'
                    exit 1
                }
                Start-Process msiexec -ArgumentList @("/qn", "/norestart", "/i", "$env:systemdrive\$puppet") -Wait
                $agentInstalled = Get-InstalledVersion -NameLike $agentNames
                # Fall back to the bin-dir check (original behavior) so a registry
                # DisplayName miss can't fail a deploy where the agent installed fine.
                $agentOk = (Test-VersionAtLeast -Installed $agentInstalled -Minimum $agentMin) -or
                           (Test-Path 'C:\Program Files\Puppet Labs\Puppet\bin') -or
                           (Test-Path 'C:\Program Files\OpenVox\Puppet\bin')
                if (-Not $agentOk) {
                    Write-Host ('Did not install {0} to minimum {1} (got {2})' -f $agentLabel, $agentMin, $agentInstalled)
                    Write-Log -message  ('{0} :: {1} did not meet minimum {2} (got {3})' -f $($MyInvocation.MyCommand.Name), $agentLabel, $agentMin, $agentInstalled) -severity 'ERROR'
                    exit 1
                }
                Write-Log -message  ('{0} :: {1} installed :: {2}' -f $($MyInvocation.MyCommand.Name), $agentLabel, $agentInstalled) -severity 'DEBUG'
                Write-Host ('{0} :: {1} installed :: {2}' -f $($MyInvocation.MyCommand.Name), $agentLabel, $agentInstalled)
            }

            # --- Git: skip when baked WIM already meets the minimum ---
            $gitInstalled = Get-InstalledVersion -NameLike @('Git version*', 'Git')
            if (Test-VersionAtLeast -Installed $gitInstalled -Minimum $git_version) {
                Write-Log -Message ('{0} :: Git {1} already present (>= min {2}); skipping install' -f $($MyInvocation.MyCommand.Name), $gitInstalled, $git_version) -severity 'DEBUG'
                Write-Host ('{0} :: Git {1} satisfies minimum {2}; skipping install' -f $($MyInvocation.MyCommand.Name), $gitInstalled, $git_version)
            }
            else {
                Write-Log -Message ('{0} :: Git install needed (installed={1}, min={2}) from {3}' -f $($MyInvocation.MyCommand.Name), $gitInstalled, $git_version, $git_url) -severity 'DEBUG'
                if (-Not (Test-Path "$env:systemdrive\$git")) {
                    Invoke-DownloadWithRetryGithub -Url $git_url -Path "$env:systemdrive\$git" -PAT (Get-Content "D:\Secrets\pat.txt")
                }
                if (-Not (Test-Path "$env:systemdrive\$git")) {
                    Write-Log -Message ('{0} :: Git failed to download' -f $($MyInvocation.MyCommand.Name)) -severity 'ERROR'
                    exit 1
                }
                Start-Process "$env:systemdrive\$git" -ArgumentList "/verysilent" -Wait -NoNewWindow
                $gitInstalled = Get-InstalledVersion -NameLike @('Git version*', 'Git')
                # Bin-dir fallback (original behavior) guards against a registry detection miss.
                $gitOk = (Test-VersionAtLeast -Installed $gitInstalled -Minimum $git_version) -or (Test-Path 'C:\Program Files\Git\bin')
                if (-Not $gitOk) {
                    Write-Host "Git not installed to minimum $git_version (got $gitInstalled)"
                    Write-Log -message  ('{0} :: Git did not meet minimum {1} (got {2})' -f $($MyInvocation.MyCommand.Name), $git_version, $gitInstalled) -severity 'ERROR'
                    exit 1
                }
                Write-Log -message  ('{0} :: Git installed :: {1}' -f $($MyInvocation.MyCommand.Name), $gitInstalled) -severity 'DEBUG'
                Write-Host ('{0} :: Git installed :: {1}' -f $($MyInvocation.MyCommand.Name), $gitInstalled)
            }

            # Ensure tool bin dirs are on PATH whether we just installed them or inherited
            # them from the baked WIM.
            foreach ($bin in @(
                    'C:\Program Files\Git\bin',
                    'C:\Program Files\Git\cmd',
                    'C:\Program Files\Puppet Labs\Puppet\bin',
                    'C:\Program Files\OpenVox\Puppet\bin')) {
                if ((Test-Path $bin) -and ($env:PATH -notlike "*$bin*")) { $env:PATH += ";$bin" }
            }
            [Environment]::SetEnvironmentVariable("PATH", $env:PATH, [System.EnvironmentVariableTarget]::Machine)
        }
        catch {
            if (${function:Write-DeploymentFunctionTiming}) { Write-DeploymentFunctionTiming $MyInvocation.MyCommand.Name $functionStartedUtc $functionInvocationId -DurationSeconds $functionTimer.Elapsed.TotalSeconds }
            throw
        }
    }
    end {
        try {
            Write-Log -message ('{0} :: end - {1:o}' -f $($MyInvocation.MyCommand.Name), (Get-Date).ToUniversalTime()) -severity 'DEBUG'
        }
        finally {
            if (${function:Write-DeploymentFunctionTiming}) { Write-DeploymentFunctionTiming $MyInvocation.MyCommand.Name $functionStartedUtc $functionInvocationId -DurationSeconds $functionTimer.Elapsed.TotalSeconds }
        }
    }
}
function Install-Drivers {
    <#
    .SYNOPSIS
        On-host driver install for the pre-baked (DISM /Apply-Image) deploy path (RELOPS-2487).
    .DESCRIPTION
        The pre-baked WIM may not carry every NUC hardware driver (e.g. the Intel GPU), which
        leaves the node on the Microsoft Basic Display Adapter. Windows Update is disabled so
        nothing fetches the missing driver on its own. This actively installs a driver pack from
        the RelOps blob mirror on the host (pnputil /add-driver /install + /scan-devices):
          - installs from local files, no WU needed (proven: baked NIC drivers bind with WU off);
          - iterates without a full ~2h WIM re-bake (just refresh the pack on the mirror).
        Idempotent: skips when a real (non-generic) display adapter is already in use, so it is a
        no-op on normally-imaged nodes and on re-runs once the GPU driver is bound.
    #>
    param(
        [string] $ext_src = "https://roninpuppetassets.blob.core.windows.net/binaries/drivers/nuc13",
        [string[]] $packs = @("nuc13-24h2-nuc_driver.zip"),
        [string] $work = "$env:systemdrive\drivers"
    )
    begin {
        $functionStartedUtc = [datetimeoffset]::UtcNow
        $functionTimer = [Diagnostics.Stopwatch]::StartNew()
        $functionInvocationId = [guid]::NewGuid()
        if (${function:Write-DeploymentFunctionTiming}) { Write-DeploymentFunctionTiming $MyInvocation.MyCommand.Name $functionStartedUtc $functionInvocationId -Start }
        Write-Log -message ('{0} :: begin - {1:o}' -f $($MyInvocation.MyCommand.Name), (Get-Date).ToUniversalTime()) -severity 'DEBUG'
    }
    process {
        try {
            try {
                # Idempotent guard: real GPU already bound -> nothing to do (consume the prebake).
                $vc = @(Get-CimInstance Win32_VideoController | Select-Object -ExpandProperty Name)
                $real = $vc | Where-Object { $_ -notmatch 'Basic Display Adapter|Basic Render|Hyper-V Video' }
                if ($real) {
                    Write-Log -message ('{0} :: real display driver already present ({1}); skipping driver install' -f $($MyInvocation.MyCommand.Name), ($real -join ', ')) -severity 'DEBUG'
                    return
                }
                if (Test-Path $work) { Remove-Item $work -Recurse -Force -ErrorAction SilentlyContinue }
                New-Item -ItemType Directory -Path $work -Force | Out-Null
                foreach ($p in $packs) {
                    $url = "$ext_src/$p"
                    $dst = Join-Path $work $p
                    $sub = Join-Path $work ([System.IO.Path]::GetFileNameWithoutExtension($p))
                    New-Item -ItemType Directory -Path $sub -Force | Out-Null
                    Write-Log -message ('{0} :: downloading driver pack {1}' -f $($MyInvocation.MyCommand.Name), $url) -severity 'DEBUG'
                    Invoke-DownloadWithRetry -Url $url -Path $dst
                    $ext = [System.IO.Path]::GetExtension($p).ToLowerInvariant()
                    if ($ext -eq '.zip') { Expand-Archive -LiteralPath $dst -DestinationPath $sub -Force }
                    elseif ($ext -eq '.cab') { & expand.exe -F:* "$dst" "$sub" | Out-Null }
                    else { Write-Log -message ('{0} :: unsupported pack type {1}, skipping' -f $($MyInvocation.MyCommand.Name), $ext) -severity 'WARN'; continue }
                    Write-Log -message ('{0} :: pnputil /add-driver {1}\*.inf /subdirs /install' -f $($MyInvocation.MyCommand.Name), $sub) -severity 'DEBUG'
                    & pnputil.exe /add-driver "$sub\*.inf" /subdirs /install | Out-Null
                }
                & pnputil.exe /scan-devices | Out-Null
                $vc2 = @(Get-CimInstance Win32_VideoController | Select-Object -ExpandProperty Name)
                Write-Log -message ('{0} :: display adapters after install: {1}' -f $($MyInvocation.MyCommand.Name), ($vc2 -join ', ')) -severity 'DEBUG'
            }
            catch {
                # Best-effort: a missing/incomplete pack must not brick the deploy.
                Write-Log -message ('{0} :: driver install failed (continuing): {1}' -f $($MyInvocation.MyCommand.Name), $_.Exception.Message) -severity 'WARN'
            }
        }
        catch {
            if (${function:Write-DeploymentFunctionTiming}) { Write-DeploymentFunctionTiming $MyInvocation.MyCommand.Name $functionStartedUtc $functionInvocationId -DurationSeconds $functionTimer.Elapsed.TotalSeconds }
            throw
        }
    }
    end {
        try {
            Write-Log -message ('{0} :: end - {1:o}' -f $($MyInvocation.MyCommand.Name), (Get-Date).ToUniversalTime()) -severity 'DEBUG'
        }
        finally {
            if (${function:Write-DeploymentFunctionTiming}) { Write-DeploymentFunctionTiming $MyInvocation.MyCommand.Name $functionStartedUtc $functionInvocationId -DurationSeconds $functionTimer.Elapsed.TotalSeconds }
        }
    }
}
function Set-Ronin-Registry {
    param (
    )
    begin {
        $functionStartedUtc = [datetimeoffset]::UtcNow
        $functionTimer = [Diagnostics.Stopwatch]::StartNew()
        $functionInvocationId = [guid]::NewGuid()
        if (${function:Write-DeploymentFunctionTiming}) { Write-DeploymentFunctionTiming $MyInvocation.MyCommand.Name $functionStartedUtc $functionInvocationId -Start }
        Write-Log -message ('{0} :: begin - {1:o}' -f $($MyInvocation.MyCommand.Name), (Get-Date).ToUniversalTime()) -severity 'DEBUG'
    }
    process {
        # Prefer the params passed by Get-Bootstrap; only fall back to a value already in the
        # registry when the corresponding param is empty (a genuine no-param resume). This lets
        # us CONSUME the prebaked image's leftover HKLM\...\ronin_puppet key WITHOUT an empty/
        # stale value there clobbering the correct deploy params. The stock read-everything logic
        # did clobber them on the baked WIM (empty Organisation/Repository/GITHASH) -> git clone
        # https://github.com// -> invalid C:\ronin -> "cannot find nodes.pp" -> puppet exit 1 ->
        # Set-PXE re-image loop. (RELOPS-2487 prebake canary.)
        try {
            If ((test-path "HKLM:\SOFTWARE\Mozilla\ronin_puppet")) {
                $r = Get-ItemProperty -path "HKLM:\SOFTWARE\Mozilla\ronin_puppet"
                if ([string]::IsNullOrWhiteSpace($worker_pool_id))    { $worker_pool_id    = $r.worker_pool_id }
                if ([string]::IsNullOrWhiteSpace($role))              { $role              = $r.role }
                if ([string]::IsNullOrWhiteSpace($src_Organisation))  { $src_Organisation  = $r.Organisation }
                if ([string]::IsNullOrWhiteSpace($src_Repository))    { $src_Repository    = $r.Repository }
                if ([string]::IsNullOrWhiteSpace($src_Branch))        { $src_Branch        = $r.Branch }
                if ([string]::IsNullOrWhiteSpace($image_provisioner)) { $image_provisioner = $r.image_provisioner }
                if ([string]::IsNullOrWhiteSpace($secret_date))       { $secret_date       = $r.secret_date }
                if ([string]::IsNullOrWhiteSpace($hash))              { $hash              = $r.GITHASH }
                if ([string]::IsNullOrWhiteSpace($worker_images_revision)) { $worker_images_revision = $r.worker_images_revision }
            }
            if ($hash -notmatch '^[0-9a-fA-F]{7,40}$') {
                throw 'ronin_puppet GITHASH must be a 7- to 40-character hexadecimal commit ID.'
            }
            Write-Log -Message ('{0} :: Creating HKLM:\SOFTWARE\Mozilla\ronin_puppet' -f $($MyInvocation.MyCommand.Name)) -severity 'DEBUG'
            New-Item -Path HKLM:\SOFTWARE -Name Mozilla -force
            New-Item -Path HKLM:\SOFTWARE\Mozilla -name ronin_puppet -force

            Write-Log -Message ('{0} :: Setting HKLM:\SOFTWARE\Mozilla\ronin_puppet values' -f $($MyInvocation.MyCommand.Name)) -severity 'DEBUG'
            New-Item -Path "HKLM:\SOFTWARE\Mozilla\ronin_puppet" -Name source -force
            New-ItemProperty -Path "HKLM:\SOFTWARE\Mozilla\ronin_puppet" -Name 'image_provisioner' -Value $image_provisioner -PropertyType String -force
            New-ItemProperty -Path "HKLM:\SOFTWARE\Mozilla\ronin_puppet" -Name 'worker_pool_id' -Value $worker_pool_id -PropertyType String -force
            New-ItemProperty -Path "HKLM:\SOFTWARE\Mozilla\ronin_puppet" -Name 'role' -Value $role -PropertyType String -force
            New-ItemProperty -Path "HKLM:\SOFTWARE\Mozilla\ronin_puppet" -Name 'last_run_exit' -Value '0' -PropertyType Dword -force
            New-ItemProperty -Path "HKLM:\SOFTWARE\Mozilla\ronin_puppet" -Name 'bootstrap_stage' -Value 'setup' -PropertyType String -force
            New-ItemProperty -Path "HKLM:\SOFTWARE\Mozilla\ronin_puppet" -Name 'Organisation' -Value $src_Organisation -PropertyType String -force
            New-ItemProperty -Path "HKLM:\SOFTWARE\Mozilla\ronin_puppet" -Name 'Repository' -Value $src_Repository -PropertyType String -force
            New-ItemProperty -Path "HKLM:\SOFTWARE\Mozilla\ronin_puppet" -Name 'Branch' -Value $src_Branch -PropertyType String -force
            New-ItemProperty -Path "HKLM:\SOFTWARE\Mozilla\ronin_puppet" -Name 'GITHASH' -Value $hash -PropertyType String -force
            New-ItemProperty -Path "HKLM:\SOFTWARE\Mozilla\ronin_puppet" -Name 'secret_date' -Value $secret_date -PropertyType String -force
            New-ItemProperty -Path "HKLM:\SOFTWARE\Mozilla\ronin_puppet" -Name 'worker_images_revision' -Value $worker_images_revision -PropertyType String -force
        }
        catch {
            if (${function:Write-DeploymentFunctionTiming}) { Write-DeploymentFunctionTiming $MyInvocation.MyCommand.Name $functionStartedUtc $functionInvocationId -DurationSeconds $functionTimer.Elapsed.TotalSeconds }
            throw
        }
    }
    end {
        try {
            Write-Log -message ('{0} :: end - {1:o}' -f $($MyInvocation.MyCommand.Name), (Get-Date).ToUniversalTime()) -severity 'DEBUG'
        }
        finally {
            if (${function:Write-DeploymentFunctionTiming}) { Write-DeploymentFunctionTiming $MyInvocation.MyCommand.Name $functionStartedUtc $functionInvocationId -DurationSeconds $functionTimer.Elapsed.TotalSeconds }
        }
    }
}
function Get-Ronin {
    param (
    )
    begin {
        $functionStartedUtc = [datetimeoffset]::UtcNow
        $functionTimer = [Diagnostics.Stopwatch]::StartNew()
        $functionInvocationId = [guid]::NewGuid()
        if (${function:Write-DeploymentFunctionTiming}) { Write-DeploymentFunctionTiming $MyInvocation.MyCommand.Name $functionStartedUtc $functionInvocationId -Start }
        Write-Log -message ('{0} :: begin - {1:o}' -f $($MyInvocation.MyCommand.Name), (Get-Date).ToUniversalTime()) -severity 'DEBUG'
    }
    process {

        try {
            $src_Branch = (Get-ItemProperty -path "HKLM:\SOFTWARE\Mozilla\ronin_puppet").Branch
            $src_Organisation = (Get-ItemProperty -path "HKLM:\SOFTWARE\Mozilla\ronin_puppet").Organisation
            $src_Repository = (Get-ItemProperty -path "HKLM:\SOFTWARE\Mozilla\ronin_puppet").Repository
            $role = (Get-ItemProperty -path "HKLM:\SOFTWARE\Mozilla\ronin_puppet").role
            $hash = (Get-ItemProperty -path "HKLM:\SOFTWARE\Mozilla\ronin_puppet").GITHASH
            if ($hash -notmatch '^[0-9a-fA-F]{7,40}$') {
                throw 'Refusing to run Puppet without a valid ronin_puppet commit ID.'
            }

            $ronin_repo = "$env:systemdrive\ronin"

            if (Test-Path $ronin_repo) {
                Remove-Item $ronin_repo  -Force -Recurse
            }

            Write-Log -Message ('{0} :: Cloning {1}' -f $($MyInvocation.MyCommand.Name), "$src_Organisation/$src_Repository") -severity 'DEBUG'
            git config --global --add safe.directory $ronin_repo
            & git clone --no-checkout --single-branch --branch $src_Branch "https://github.com/$src_Organisation/$src_Repository" $ronin_repo
            if ($LASTEXITCODE -ne 0) { throw "git clone failed with exit code $LASTEXITCODE." }

            Push-Location $ronin_repo
            try {
                $resolvedHash = "$(git rev-parse --verify "${hash}^{commit}")".Trim().ToLowerInvariant()
                $resolveExit = $LASTEXITCODE
                if (($resolveExit -ne 0) -or ($resolvedHash -notmatch '^[0-9a-f]{40}$')) {
                    # A pinned historical commit may no longer be reachable from the branch after
                    # a force-push. Resolve the unique short ID through GitHub, then fetch only that
                    # exact full object. Never fall back to branch HEAD.
                    $headers = @{ Accept = 'application/vnd.github+json'; 'X-GitHub-Api-Version' = '2022-11-28' }
                    if (Test-Path -LiteralPath 'D:\Secrets\pat.txt') {
                        $token = (Get-Content -LiteralPath 'D:\Secrets\pat.txt' -Raw).Trim()
                        if ($token) { $headers.Authorization = "Bearer $token" }
                    }
                    $commit = Invoke-RestMethod -Uri "https://api.github.com/repos/$src_Organisation/$src_Repository/commits/$hash" -Headers $headers
                    $resolvedHash = "$($commit.sha)".Trim().ToLowerInvariant()
                    if (($resolvedHash -notmatch '^[0-9a-f]{40}$') -or
                        (-not $resolvedHash.StartsWith($hash, [System.StringComparison]::OrdinalIgnoreCase))) {
                        throw "GitHub did not resolve ronin_puppet commit prefix $hash uniquely."
                    }
                    & git fetch --no-tags origin $resolvedHash
                    if ($LASTEXITCODE -ne 0) { throw "git fetch $resolvedHash failed with exit code $LASTEXITCODE." }
                }
                & git checkout --detach $resolvedHash
                if ($LASTEXITCODE -ne 0) { throw "git checkout $resolvedHash failed with exit code $LASTEXITCODE." }
                $actualHash = "$(git rev-parse HEAD)".Trim().ToLowerInvariant()
                if (($LASTEXITCODE -ne 0) -or ($actualHash -ne $resolvedHash)) {
                    throw "ronin_puppet checkout verification failed: expected $resolvedHash, got $actualHash."
                }
            }
            finally {
                Pop-Location
            }
            Write-Log -message ('{0} :: Ronin Puppet HEAD is set to {1} ({2}).' -f $($MyInvocation.MyCommand.Name), $hash, $resolvedHash) -severity 'DEBUG'


            ## Set nodes.pp
            $content = @"
node default {
    include roles_profiles::roles::$role
}
"@
            Set-Content -Path "$env:systemdrive\ronin\manifests\nodes.pp" -Value $content

            $secrets_name = $worker_pool_id + "-" + $secret_date + ".yaml"
            New-Item -ItemType Directory -Path "$env:systemdrive\ronin\data\secrets" -Force
            if (Test-Path "$env:systemdrive\ronin\data\secrets") {
                Write-Log -message ('{0} :: Created c:\ronin\data\secrets directory - {1:o}' -f $($MyInvocation.MyCommand.Name), (Get-Date).ToUniversalTime()) -severity 'DEBUG'
            }
            else {
                Write-Log -message ('{0} :: Unable to create c:\ronin\data\secrets directory - {1:o}' -f $($MyInvocation.MyCommand.Name), (Get-Date).ToUniversalTime()) -severity 'DEBUG'
            }
            ## Copy the secrets from the D:\
            #New-Item -Path "$env:systemdrive\ronin\data\secrets" -Name "vault.yaml" -ItemType File -Force
            #$secrets = Get-Content -Path "D:\secrets\$secrets_name"
            #Set-Content -Path "$env:systemdrive\ronin\data\secrets\vault.yaml" -Value $secrets
            Copy-item -path "D:\secrets\$secrets_name" -destination "$env:systemdrive\ronin\data\secrets\vault.yaml" -force
            Protect-PrivilegedDirectory -Path $ronin_repo
            if (Test-Path "$env:systemdrive\ronin\data\secrets\vault.yaml") {
                Write-Log -message ('{0} :: vault.yml has been created - {1:o}' -f $($MyInvocation.MyCommand.Name), (Get-Date).ToUniversalTime()) -severity 'DEBUG'
            }
        }
        catch {
            if (${function:Write-DeploymentFunctionTiming}) { Write-DeploymentFunctionTiming $MyInvocation.MyCommand.Name $functionStartedUtc $functionInvocationId -DurationSeconds $functionTimer.Elapsed.TotalSeconds }
            throw
        }
    }
    end {
        try {
            Write-Log -message ('{0} :: end - {1:o}' -f $($MyInvocation.MyCommand.Name), (Get-Date).ToUniversalTime()) -severity 'DEBUG'
        }
        finally {
            if (${function:Write-DeploymentFunctionTiming}) { Write-DeploymentFunctionTiming $MyInvocation.MyCommand.Name $functionStartedUtc $functionInvocationId -DurationSeconds $functionTimer.Elapsed.TotalSeconds }
        }
    }
}

function Remove-ProvisioningSecrets {
    $functionStartedUtc = [datetimeoffset]::UtcNow
    $functionTimer = [Diagnostics.Stopwatch]::StartNew()
    $functionInvocationId = [guid]::NewGuid()
    if (${function:Write-DeploymentFunctionTiming}) { Write-DeploymentFunctionTiming $MyInvocation.MyCommand.Name $functionStartedUtc $functionInvocationId -Start }
    try {
        $answerFiles = @(
            "$env:systemdrive\Windows\Panther\unattend.xml",
            "$env:systemdrive\Windows\Panther\Unattend\unattend.xml",
            "$env:systemdrive\Windows\System32\Sysprep\unattend.xml"
        )
        $secretFiles = @(
            "$env:systemdrive\ronin\data\secrets\vault.yaml",
            "$env:systemdrive\bootstrap\vault.yaml"
        )

        foreach ($path in ($secretFiles + $answerFiles)) {
            if (Test-Path -LiteralPath $path) {
                Remove-Item -LiteralPath $path -Force -ErrorAction Stop
            }
        }
        Get-ChildItem -Path 'D:\*\autounattend.xml' -File -Force -ErrorAction SilentlyContinue |
            Remove-Item -Force -ErrorAction Stop

        $winlogon = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon'
        Set-ItemProperty -Path $winlogon -Name AutoAdminLogon -Value '0' -ErrorAction Stop
        $existing = (Get-Item -LiteralPath $winlogon -ErrorAction Stop).GetValueNames()
        foreach ($name in 'DefaultPassword', 'DefaultUserName', 'DefaultDomainName', 'AutoLogonSID', 'AutoLogonCount') {
            if ($name -in $existing) {
                Remove-ItemProperty -LiteralPath $winlogon -Name $name -ErrorAction Stop
            }
        }

        # MaintainSystem/CompareConfigBasic uses pat.txt on every boot to compare the node's
        # configuration with GitHub. Preserve only that runtime credential on the protected D: drive.
        $stagedSecrets = @(Get-ChildItem -LiteralPath 'D:\secrets' -Force -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -ne 'pat.txt' })
        $stagedSecrets | Remove-Item -Recurse -Force -ErrorAction Stop
        if (@(Get-ChildItem -LiteralPath 'D:\secrets' -Force -ErrorAction SilentlyContinue |
                Where-Object { $_.Name -ne 'pat.txt' }).Count -gt 0) {
            throw 'Provisioning secret cleanup left files other than D:\secrets\pat.txt.'
        }
        Write-Log -Message 'Bootstrap-only secrets and populated answer files removed; retained D:\secrets\pat.txt for boot-time GitHub configuration checks.' -severity 'DEBUG'
    }
    finally {
        if (${function:Write-DeploymentFunctionTiming}) { Write-DeploymentFunctionTiming $MyInvocation.MyCommand.Name $functionStartedUtc $functionInvocationId -DurationSeconds $functionTimer.Elapsed.TotalSeconds }
    }
}

function Invoke-DeploymentSmoke {
    param([string] $CollectorToken)

    try {
        $timeline = Get-ChildItem -LiteralPath 'D:\deployment-timing' -Filter '*.jsonl' -File -ErrorAction Stop | Select-Object -First 1
        if (-not $timeline) { return }
        $deployment = Get-Content -LiteralPath $timeline.FullName -TotalCount 1 -Encoding UTF8 -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
        $inventory = ConvertFrom-Yaml (Get-Content -LiteralPath 'D:\yaml\pools.yaml' -Raw -ErrorAction Stop) -ErrorAction Stop
        $pool = $inventory.pools | Where-Object { $_.name -eq $worker_pool_id -and $_.nodes -contains $deployment.node }
        $suite = if ($pool.node_options) { $pool.node_options[$deployment.node] }
        if (-not $suite) { return }
        $testFiles = if ($inventory.pester_suites) { ,$inventory.pester_suites[$suite] }
        if ($testFiles -isnot [System.Collections.IList] -or -not $testFiles.Count -or
            @($testFiles | Where-Object { $_ -isnot [string] -or $_ -cnotmatch '^[A-Za-z][A-Za-z0-9_-]*\.Tests\.ps1$' }).Count -or
            @($testFiles | Sort-Object -Unique).Count -ne $testFiles.Count) {
            throw 'Invalid Pester suite. Use a nonempty list of unique .Tests.ps1 filenames.'
        }
        if ($deployment.deployment_id -notmatch '^[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}$' -or -not $worker_images_revision) { throw 'Invalid deployment metadata.' }

        $reportDir = Join-Path 'D:\pester-reports' $deployment.deployment_id
        Protect-PrivilegedDirectory -Path $reportDir
        $report = Join-Path $reportDir 'result.json'
        if (Test-Path -LiteralPath $report) { return }
        Write-BootstrapTiming pester_start bootstrap_end ([datetimeoffset]::UtcNow)
        $status = 'error'
        $xml = ''
        try {
            $assets = "https://raw.githubusercontent.com/mozilla-platform-ops/worker-images/$worker_images_revision/provisioners/windows/MDC1Windows"
            foreach ($file in (@('Run-Smoke.ps1') + @($testFiles))) {
                Invoke-WebRequest -Uri "$assets/$file" -OutFile (Join-Path $reportDir $file) -UseBasicParsing -TimeoutSec 20 -ErrorAction Stop
            }
            Set-Content -LiteralPath (Join-Path $reportDir 'tests.txt') -Value $testFiles -Encoding ASCII -ErrorAction Stop
            $process = Start-Process -FilePath "$PSHOME\powershell.exe" -ArgumentList '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File Run-Smoke.ps1' -WorkingDirectory $reportDir -PassThru -ErrorAction Stop
            if (-not $process.WaitForExit(180000)) {
                Stop-Process -Id $process.Id -Force -ErrorAction SilentlyContinue
                $status = 'timeout'
            }
            elseif ($process.ExitCode -in 0, 1) {
                # Read plain text so Windows PowerShell does not serialize file provider properties.
                $xml = [IO.File]::ReadAllText((Join-Path $reportDir 'junit.xml'))
                $status = if ($process.ExitCode -eq 0) { 'passed' } else { 'failed' }
            }
        }
        catch { Write-Warning 'Post-deployment Pester could not produce a report.' }
        $result = [ordered]@{
            deployment_id = $deployment.deployment_id
            pool = $worker_pool_id
            worker_images = $worker_images_revision
            ronin_branch = $src_Branch
            ronin = $hash
            status = $status
            junit = $xml
        } | ConvertTo-Json -Compress
        Set-Content -LiteralPath $report -Value $result -Encoding UTF8 -ErrorAction Stop
        Write-BootstrapTiming pester_end pester_start ([datetimeoffset]::UtcNow) -Detail $status
        if (-not $CollectorToken) {
            Write-Warning 'Pester result saved locally. Collector credential is unavailable.'
            return
        }
        try {
            $body = @{ ref = 'main'; inputs = @{ report = $result } } | ConvertTo-Json -Depth 4 -Compress
            if ([Text.Encoding]::UTF8.GetByteCount($body) -gt 65000) { throw 'Dispatch payload is too large.' }
            Invoke-RestMethod -Method Post -Uri 'https://api.github.com/repos/mozilla-platform-ops/hw-win-pester-collector/actions/workflows/collect.yml/dispatches' -Headers @{
                Authorization = "Bearer $CollectorToken"
                Accept = 'application/vnd.github+json'
                'X-GitHub-Api-Version' = '2022-11-28'
            } -Body $body -ContentType 'application/json' -TimeoutSec 20 -ErrorAction Stop | Out-Null
        }
        catch { Write-Warning 'Pester result saved locally. GitHub collector dispatch failed.' }
    }
    catch { Write-Warning 'Post-deployment Pester could not run.' }
}

function Complete-RoninBootstrap {
    param([int]$PuppetExitCode, [switch]$StartMaintenance)

    $functionStartedUtc = [datetimeoffset]::UtcNow
    $functionTimer = [Diagnostics.Stopwatch]::StartNew()
    $functionInvocationId = [guid]::NewGuid()
    if (${function:Write-DeploymentFunctionTiming}) { Write-DeploymentFunctionTiming $MyInvocation.MyCommand.Name $functionStartedUtc $functionInvocationId -Start }
    try {
        if ($startMaintenance) {
            $maintenance = Get-ScheduledTask -TaskPath '\' -TaskName 'maintain_system' -ErrorAction Stop
            $userInit = Get-ScheduledTask -TaskPath '\' -TaskName 'at_task_user_logon' -ErrorAction Stop
            if ($maintenance.State -notin 'Ready', 'Running' -or -not $maintenance.Settings.AllowDemandStart) {
                throw "Scheduled task '$($maintenance.TaskName)' is unavailable (state $($maintenance.State))."
            }
            if ($userInit.State -notin 'Ready', 'Running') {
                throw "Scheduled task '$($userInit.TaskName)' is unavailable (state $($userInit.State))."
            }
            $bootTime = (Get-CimInstance Win32_OperatingSystem -ErrorAction Stop).LastBootUpTime
            Set-ItemProperty -LiteralPath $ronnin_key -Name first_worker_boot -Value "$($bootTime.ToFileTimeUtc())" -ErrorAction Stop
        }

        Write-Log -Message "Puppet apply succeeded (exit $PuppetExitCode)." -severity 'DEBUG'
        Set-ItemProperty -LiteralPath $ronnin_key -Name last_run_exit -Value $PuppetExitCode -ErrorAction Stop
        $collectorToken = $null
        if ($smoke_credential_id -and $smoke_credential_id -ne [guid]::Empty) {
            $collectorTokenPath = "D:\secrets\GH_pester_token.$smoke_credential_id.txt"
            try { $collectorToken = [IO.File]::ReadAllText($collectorTokenPath).Trim() }
            catch { Write-Warning 'The staged Pester collector credential could not be read.' }
        }
        Remove-ProvisioningSecrets
        if (-not $startMaintenance -and $PuppetExitCode -eq 0) { Start-Sleep -Seconds 120 }
        Write-BootstrapTiming bootstrap_end bootstrap_start ([datetimeoffset]::UtcNow) $bootstrapTimer.Elapsed.TotalSeconds

        # Ronin's maintenance task can start the worker as soon as it sees complete.
        Invoke-DeploymentSmoke -CollectorToken $collectorToken
        Remove-Variable collectorToken
        Set-ItemProperty -LiteralPath $ronnin_key -Name bootstrap_stage -Value 'complete' -ErrorAction Stop

        if ($startMaintenance) {
            try {
                $maintenance = Get-ScheduledTask -TaskPath '\' -TaskName 'maintain_system' -ErrorAction Stop
                if ($maintenance.State -ne 'Running') {
                    Start-ScheduledTask -InputObject $maintenance -ErrorAction Stop
                }
                Write-BootstrapTiming maintenance_task_dispatched bootstrap_end ([datetimeoffset]::UtcNow)
                return
            }
            catch {
                Write-Log -Message "Maintenance task dispatch failed. Rebooting to run the startup tasks. $($_.Exception.Message)" -severity 'WARN'
                Write-BootstrapTiming maintenance_task_dispatch_failed bootstrap_end ([datetimeoffset]::UtcNow)
            }
        }

        Restart-Computer -Confirm:$false -Force
    }
    finally {
        if (${function:Write-DeploymentFunctionTiming}) { Write-DeploymentFunctionTiming $MyInvocation.MyCommand.Name $functionStartedUtc $functionInvocationId -DurationSeconds $functionTimer.Elapsed.TotalSeconds }
    }
}

function Run-Ronin-Run {
    param (
    )
    begin {
        $functionStartedUtc = [datetimeoffset]::UtcNow
        $functionTimer = [Diagnostics.Stopwatch]::StartNew()
        $functionInvocationId = [guid]::NewGuid()
        if (${function:Write-DeploymentFunctionTiming}) { Write-DeploymentFunctionTiming $MyInvocation.MyCommand.Name $functionStartedUtc $functionInvocationId -Start }
        Write-Log -message ('{0} :: begin - {1:o}' -f $($MyInvocation.MyCommand.Name), (Get-Date).ToUniversalTime()) -severity 'DEBUG'
    }
    process {

        try {
            Set-Location $env:systemdrive\ronin
            Protect-PrivilegedDirectory -Path "$env:systemdrive\logs"
            If (-Not (test-path $env:systemdrive\logs\old)) {
                New-Item -ItemType Directory -Force -Path $env:systemdrive\logs\old
            }
            Set-Location $env:systemdrive\ronin
            Set-ItemProperty -Path "HKLM:\SOFTWARE\Mozilla\ronin_puppet" -Name 'bootstrap_stage' -Value 'inprogress'
            $env:path = "$env:programfiles\Puppet Labs\Puppet\bin;$env:path"
            $env:SSL_CERT_FILE = "$env:programfiles\Puppet Labs\Puppet\puppet\ssl\cert.pem"
            $env:SSL_CERT_DIR = "$env:programfiles\Puppet Labs\Puppet\puppet\ssl"
            $env:FACTER_env_windows_installdir = "$env:programfiles\Puppet Labs\Puppet"
            $env:HOMEPATH = "\Users\Administrator"
            $env:HOMEDRIVE = "C:"
            $env:PL_BASEDIR = "$env:programfiles\Puppet Labs\Puppet"
            $env:PUPPET_DIR = "$env:programfiles\Puppet Labs\Puppet"
            $env:RUBYLIB = "$env:programfiles\Puppet Labs\Puppet\lib"
            $env:USERNAME = "Administrator"
            $env:USERPROFILE = "$env:systemdrive\Users\Administrator"

            $ronnin_key = "HKLM:\SOFTWARE\Mozilla\ronin_puppet"
            $logdir = "$env:systemdrive\logs"

            #Get-ChildItem -Path $env:systemdrive\logs\*.log -Recurse -ErrorAction SilentlyContinue | Move-Item -Destination $env:systemdrive\logs\old -ErrorAction SilentlyContinue
            Get-ChildItem -Path $env:systemdrive\logs\*.json -Recurse -ErrorAction SilentlyContinue | Move-Item -Destination $env:systemdrive\logs\old -ErrorAction SilentlyContinue

            $logDate = $(get-date -format yyyyMMdd-HHmm)

            $puppetApplyOptions = @(
                '--onetime', '--verbose', '--no-daemonize', '--no-usecacheonfailure',
                '--detailed-exitcodes', '--no-splay', '--modulepath=modules;r10k_modules',
                '--hiera_config=hiera.yaml'
            )
            $earlyManifest = 'provisioners\windows\early_observability.pp'
            # Older Ronin pins need a reboot to run the user-init and maintenance tasks.
            $hardwareStartup = $worker_pool_id -match '^win[0-9]+-.*-hw(?:-|$)' -and
                (Test-Path -LiteralPath $earlyManifest -PathType Leaf)
            if ($hardwareStartup) {
                $earlyTimer = [Diagnostics.Stopwatch]::StartNew()
                Write-BootstrapTiming early_observability_start '' ([datetimeoffset]::UtcNow)
                puppet apply $earlyManifest @puppetApplyOptions --logdest "$logdir\$logdate-early-observability-puppet.json"
                $earlyExit = $LASTEXITCODE
                Write-BootstrapTiming early_observability_end early_observability_start ([datetimeoffset]::UtcNow) $earlyTimer.Elapsed.TotalSeconds -Detail "Puppet exit $earlyExit"
                if ($earlyExit -notin 0, 2) {
                    Write-Log -Message "Early observability Puppet apply exited with $earlyExit. The full apply will retry the monitoring configuration." -severity 'WARN'
                }
            }

            Write-Log -Message ('{0} :: Running Puppet' -f $($MyInvocation.MyCommand.Name)) -severity 'DEBUG'
            puppet apply manifests\nodes.pp @puppetApplyOptions --logdest "$logdir\$logdate-bootstrap-puppet.json"
            [int]$puppet_exit = $LastExitCode
            Write-Log -Message ('{0} :: Puppet error code {1}' -f $($MyInvocation.MyCommand.Name), $puppet_exit) -severity 'DEBUG'

            switch ($puppet_exit) {
                { $_ -in 0, 2 } {
                    Complete-RoninBootstrap -PuppetExitCode $puppet_exit -StartMaintenance:$hardwareStartup
                }
                1 {
                    Write-Log -message ('{0} :: Puppet apply failed :: Error code {1}' -f $($MyInvocation.MyCommand.Name), $puppet_exit) -severity 'DEBUG'
                    Write-Host ('{0} :: Puppet apply failed :: Error code {1}' -f $($MyInvocation.MyCommand.Name), $puppet_exit)
                    Set-ItemProperty -Path $ronnin_key -name "last_run_exit" -value $puppet_exit
                    ## The JSON file isn't formatted correctly, so add a ] to complete the json formatting and then output warnings or errors
                    Add-Content -Path "$logdir\$logdate-bootstrap-puppet.json" "]"
                    $log = Get-Content "$logdir\$logdate-bootstrap-puppet.json" | ConvertFrom-Json
                    $log | Where-Object {
                        $psitem.Level -match "warning|err" -and $_.message -notmatch "Client Certificate|Private Key"
                    } | ForEach-Object {
                        $data = $psitem
                        Write-Log -message ('{0} :: Puppet File {1}' -f $($MyInvocation.MyCommand.Name), $data.file) -severity 'DEBUG'
                        Write-Log -message ('{0} :: Puppet Message {1}' -f $($MyInvocation.MyCommand.Name), $data.message) -severity 'DEBUG'
                        Write-Log -message ('{0} :: Puppet Level {1}' -f $($MyInvocation.MyCommand.Name), $data.level) -severity 'DEBUG'
                        Write-Log -message ('{0} :: Puppet Line {1}' -f $($MyInvocation.MyCommand.Name), $data.line) -severity 'DEBUG'
                        Write-Log -message ('{0} :: Puppet Source {1}' -f $($MyInvocation.MyCommand.Name), $data.source) -severity 'DEBUG'
                    }
                    Start-sleep -Seconds 300
                    Set-PXE
                }
                4 {
                    Write-Log -message ('{0} :: Puppet apply succeeded, but some resources failed :: Error code {1}' -f $($MyInvocation.MyCommand.Name), $puppet_exit) -severity 'DEBUG'
                    Write-Host ('{0} :: Puppet apply succeeded, but some resources failed :: Error code {1}' -f $($MyInvocation.MyCommand.Name), $puppet_exit)
                    Set-ItemProperty -Path $ronnin_key -name last_run_exit -value $puppet_exit
                    ## The JSON file isn't formatted correctly, so add a ] to complete the json formatting and then output warnings or errors
                    Add-Content -Path "$logdir\$logdate-bootstrap-puppet.json" "]"
                    $log = Get-Content "$logdir\$logdate-bootstrap-puppet.json" | ConvertFrom-Json
                    $log | Where-Object {
                        $psitem.Level -match "warning|err" -and $_.message -notmatch "Client Certificate|Private Key"
                    } | ForEach-Object {
                        $data = $psitem
                        Write-Log -message ('{0} :: Puppet File {1}' -f $($MyInvocation.MyCommand.Name), $data.file) -severity 'DEBUG'
                        Write-Log -message ('{0} :: Puppet Message {1}' -f $($MyInvocation.MyCommand.Name), $data.message) -severity 'DEBUG'
                        Write-Log -message ('{0} :: Puppet Level {1}' -f $($MyInvocation.MyCommand.Name), $data.level) -severity 'DEBUG'
                        Write-Log -message ('{0} :: Puppet Line {1}' -f $($MyInvocation.MyCommand.Name), $data.line) -severity 'DEBUG'
                        Write-Log -message ('{0} :: Puppet Source {1}' -f $($MyInvocation.MyCommand.Name), $data.source) -severity 'DEBUG'
                    }
                    Start-sleep -Seconds 300
                    Set-PXE
                }
                6 {
                    Write-Log -message ('{0} :: Puppet apply succeeded, but included changes and failures :: Error code {1}' -f $($MyInvocation.MyCommand.Name), $puppet_exit) -severity 'DEBUG'
                    Write-Host ('{0} :: Puppet apply succeeded, but included changes and failures :: Error code {1}' -f $($MyInvocation.MyCommand.Name), $puppet_exit)
                    Set-ItemProperty -Path $ronnin_key -name last_run_exit -value $puppet_exit
                    ## The JSON file isn't formatted correctly, so add a ] to complete the json formatting and then output warnings or errors
                    Add-Content -Path "$logdir\$logdate-bootstrap-puppet.json" "]"

                    $log = Get-Content "$logdir\$logdate-bootstrap-puppet.json" | ConvertFrom-Json
                    $log | Where-Object {
                        $psitem.Level -match "warning|err" -and $_.message -notmatch "Client Certificate|Private Key"
                    } | ForEach-Object {
                        $data = $psitem
                        Write-Log -message ('{0} :: Puppet File {1}' -f $($MyInvocation.MyCommand.Name), $data.file) -severity 'DEBUG'
                        Write-Log -message ('{0} :: Puppet Message {1}' -f $($MyInvocation.MyCommand.Name), $data.message) -severity 'DEBUG'
                        Write-Log -message ('{0} :: Puppet Level {1}' -f $($MyInvocation.MyCommand.Name), $data.level) -severity 'DEBUG'
                        Write-Log -message ('{0} :: Puppet Line {1}' -f $($MyInvocation.MyCommand.Name), $data.line) -severity 'DEBUG'
                        Write-Log -message ('{0} :: Puppet Source {1}' -f $($MyInvocation.MyCommand.Name), $data.source) -severity 'DEBUG'
                    }
                    Start-sleep -Seconds 300
                    Set-PXE
                }
                Default {
                    Write-Log -message  ('{0} :: Unable to determine state post Puppet apply :: Error code {1}' -f $($MyInvocation.MyCommand.Name), $puppet_exit) -severity 'DEBUG'
                    Set-ItemProperty -Path $ronnin_key -name last_run_exit -value $last_exit
                    Start-sleep -Seconds 300
                    Set-PXE
                    exit 1
                }
            }
        }
        catch {
            if (${function:Write-DeploymentFunctionTiming}) { Write-DeploymentFunctionTiming $MyInvocation.MyCommand.Name $functionStartedUtc $functionInvocationId -DurationSeconds $functionTimer.Elapsed.TotalSeconds }
            throw
        }
    }
    end {
        try {
            Write-Log -message ('{0} :: end - {1:o}' -f $($MyInvocation.MyCommand.Name), (Get-Date).ToUniversalTime()) -severity 'DEBUG'
        }
        finally {
            if (${function:Write-DeploymentFunctionTiming}) { Write-DeploymentFunctionTiming $MyInvocation.MyCommand.Name $functionStartedUtc $functionInvocationId -DurationSeconds $functionTimer.Elapsed.TotalSeconds }
        }
    }
}
function Set-SCHTask {
    param (
    )
    begin {
        $functionStartedUtc = [datetimeoffset]::UtcNow
        $functionTimer = [Diagnostics.Stopwatch]::StartNew()
        $functionInvocationId = [guid]::NewGuid()
        if (${function:Write-DeploymentFunctionTiming}) { Write-DeploymentFunctionTiming $MyInvocation.MyCommand.Name $functionStartedUtc $functionInvocationId -Start }
        Write-Log -message ('{0} :: begin - {1:o}' -f $($MyInvocation.MyCommand.Name), (Get-Date).ToUniversalTime()) -severity 'DEBUG'
    }
    process {
        try {
            Schtasks /create /RU system /tn bootstrap /tr "powershell -file $env:systemdrive\BootStrap\bootstrap.ps1" /sc onstart /RL HIGHEST /f
        }
        catch {
            if (${function:Write-DeploymentFunctionTiming}) { Write-DeploymentFunctionTiming $MyInvocation.MyCommand.Name $functionStartedUtc $functionInvocationId -DurationSeconds $functionTimer.Elapsed.TotalSeconds }
            throw
        }
    }
    end {
        try {
            Write-Log -message ('{0} :: end - {1:o}' -f $($MyInvocation.MyCommand.Name), (Get-Date).ToUniversalTime()) -severity 'DEBUG'
        }
        finally {
            if (${function:Write-DeploymentFunctionTiming}) { Write-DeploymentFunctionTiming $MyInvocation.MyCommand.Name $functionStartedUtc $functionInvocationId -DurationSeconds $functionTimer.Elapsed.TotalSeconds }
        }
    }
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
            if ($d -match "IPv4") {
                $PSItem
            }
        }
        # Keep persistent benchmark history and timing when retrying a failed OS deployment.
        Get-ChildItem -LiteralPath 'D:\' -Force -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -notin 'fleetbench', 'deployment-timing' } |
            Remove-Item -Recurse -Force -ErrorAction SilentlyContinue

        bcdedit /set "{fwbootmgr}" BOOTSEQUENCE "{$($data.Identifier.Guid)}"
        Restart-Computer -Force
    }
    finally {
        if (${function:Write-DeploymentFunctionTiming}) { Write-DeploymentFunctionTiming $MyInvocation.MyCommand.Name $functionStartedUtc $functionInvocationId -DurationSeconds $functionTimer.Elapsed.TotalSeconds }
    }
}

function Set-WinHwRef {
    [CmdletBinding()]
    param (

    )

    ## TODO: This is a temporary workaround until this is moved to puppet.

    ## Check if C:\RelSRE exists, and if it doesn't, create it
    $functionStartedUtc = [datetimeoffset]::UtcNow
    $functionTimer = [Diagnostics.Stopwatch]::StartNew()
    $functionInvocationId = [guid]::NewGuid()
    if (${function:Write-DeploymentFunctionTiming}) { Write-DeploymentFunctionTiming $MyInvocation.MyCommand.Name $functionStartedUtc $functionInvocationId -Start }
    try {
        if (-Not (Test-Path "$env:systemdrive\RelSRE")) {
            ## Create the directory to store the files/binaries that will be used in the task-user-init script
            Write-Log -message  ('{0} :: Create C:\RelSRE' -f $($MyInvocation.MyCommand.Name)) -severity 'DEBUG'
            $null = New-Item -ItemType Directory -Force -Path "$env:systemdrive\RelSRE" -ErrorAction SilentlyContinue
            ## Set permissions for the generic worker task users to read from that directory
            icacls "C:\RelSRE" /grant 'Users:(OI)(CI)R'
            icacls 'C:\RelSRE' /grant 'Administrators:(OI)(CI)F'
        }

        ## Download the Microsoft Store AV1 Plugin locally
        ## Install microsoft store extension
        If (-Not (Test-Path "$env:systemdrive\RelSRE\Microsoft.AV1VideoExtension_1.1.62361.0_neutral_~_8wekyb3d8bbwe.AppxBundle")) {
            $srcVideoExtension = "https://roninpuppetassets.blob.core.windows.net/binaries/Microsoft.AV1VideoExtension_1.1.62361.0_neutral_~_8wekyb3d8bbwe.AppxBundle"
            $dstVideoExtension = "$env:systemdrive\RelSRE\Microsoft.AV1VideoExtension_1.1.62361.0_neutral_~_8wekyb3d8bbwe.AppxBundle"
            Write-Log -message  ('{0} :: Copying av1 extension from {1}' -f $($MyInvocation.MyCommand.Name), $srcVideoExtension) -severity 'DEBUG'
            Invoke-DownloadWithRetry $srcVideoExtension -Path $dstVideoExtension
            Write-Log -Message ('{0} :: Downloaded av1 extension' -f $($MyInvocation.MyCommand.Name)) -severity 'DEBUG'
        }
    }
    finally {
        if (${function:Write-DeploymentFunctionTiming}) { Write-DeploymentFunctionTiming $MyInvocation.MyCommand.Name $functionStartedUtc $functionInvocationId -DurationSeconds $functionTimer.Elapsed.TotalSeconds }
    }
}

function Get-WinDisplayVersion {
    [CmdletBinding()]
    param (

    )

    $functionStartedUtc = [datetimeoffset]::UtcNow
    $functionTimer = [Diagnostics.Stopwatch]::StartNew()
    $functionInvocationId = [guid]::NewGuid()
    if (${function:Write-DeploymentFunctionTiming}) { Write-DeploymentFunctionTiming $MyInvocation.MyCommand.Name $functionStartedUtc $functionInvocationId -Start }
    try {
        return (Get-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion').DisplayVersion
    }
    finally {
        if (${function:Write-DeploymentFunctionTiming}) { Write-DeploymentFunctionTiming $MyInvocation.MyCommand.Name $functionStartedUtc $functionInvocationId -DurationSeconds $functionTimer.Elapsed.TotalSeconds }
    }
}

## If debug will prevent git hash locking, some reboots and PXE boot fall back
#$debug = $true

## Write out the variables
Write-Host "Worker Pool ID: $worker_pool_id"
Write-Host "Role: $role"
Write-Host "Source Organisation: $src_Organisation"
Write-Host "Source Repository: $src_Repository"
Write-host "Source Branch: $src_Branch"
Write-Host "Hash: $hash"
Write-host "Secret Date: $secret_date"
Write-Host "Worker-images Revision: $worker_images_revision"
Write-Host "Image Provisioner: $image_provisioner"

# === Parameter validation: abort to PXE if any param is null/empty ===
# Place this right after Set-PXE and before any use of the parameters.

# Map parameter names to values (add/remove keys here if you want to exclude any from validation)
$__ParamMap = [ordered]@{
    worker_pool_id   = $worker_pool_id
    role             = $role
    src_Organisation = $src_Organisation
    src_Repository   = $src_Repository
    src_Branch       = $src_Branch
    hash             = $hash
    secret_date      = $secret_date
    puppet_version   = $puppet_version
    git_version      = $git_version
    openvox_version  = $openvox_version
    worker_images_revision = $worker_images_revision
    image_provisioner = $image_provisioner
}

$__badParams = @()
foreach ($kv in $__ParamMap.GetEnumerator()) {
    $v = $kv.Value
    if ($null -eq $v -or ([string]::IsNullOrWhiteSpace([string]$v))) {
        $__badParams += $kv.Key
    }
}

if ($__badParams.Count -gt 0) {
    try {
        Write-Log -message ("Parameter validation failed. Null/empty: {0}" -f ($__badParams -join ', ')) -severity 'ERROR'
    } catch { }  # logging might not be ready yet; ignore

    Write-Warning ("Parameter validation failed. Null/empty: {0}" -f ($__badParams -join ', '))
    # Immediately PXE boot
    Set-PXE
    exit 2
}
# === End parameter validation ===

# Optional pause for inspecting the bootstrap parameters at the console.
# Start-Sleep -Seconds 20

Set-ExecutionPolicy Unrestricted -Force -ErrorAction SilentlyContinue

## prevent standby and monitor timeout during bootstrap
powercfg.exe -x -standby-timeout-ac 0
powercfg.exe -x -monitor-timeout-ac 0

## Enable OpenSSH (WinRM disabled for the pre-baked NUC deploy).
## RELOPS-2487: Set-WinRM is skipped here - Enable-PSRemoting can't publish a listener on the
## NUC's Public/workgroup network (failed every deploy: "Listener=False ... continuing anyway")
## and nothing in the bootstrap path needs WinRM; SSH (baked) is the access path. If WinRM is
## ever actually required, let Puppet configure it.
# Set-WinRM
Set-SSH

## This is not being set yet, so it won't find the ronin_puppet registry entry
$stage = (Get-ItemProperty -path "HKLM:\SOFTWARE\Mozilla\ronin_puppet").bootstrap_stage

If ($stage -ne 'complete') {
    Set-Logging

    # ===== PARAMETER CHECK: log missing params, sleep 60s, PXE, then stop =====
    $requiredParams = @(
        'worker_pool_id','role','src_Organisation','src_Repository',
        'src_Branch','hash','secret_date','puppet_version','git_version','worker_images_revision'
    )
    $missingParams = @()
    foreach ($p in $requiredParams) {
        try { $v = (Get-Variable -Name $p -ErrorAction SilentlyContinue).Value } catch { $v = $null }
        if ([string]::IsNullOrWhiteSpace($v)) {
            Write-Log -message ("PARAM CHECK :: '{0}' is missing or empty." -f $p) -severity 'ERROR'
            $missingParams += $p
        }
    }
    if ($missingParams.Count -gt 0) {
        Write-Log -message ("PARAM CHECK :: Missing required parameters: {0}. Sleeping 60s, then triggering PXE." -f ($missingParams -join ', ')) -severity 'ERROR'
        Start-Sleep -Seconds 60
        Set-PXE
        return
    }
    # ==========================================================================

    Get-PSModules
    ## TODO: Figure out a way to install binaries/files as taskuser without defaulting to task-user-init
    switch ($role) {
        "win11642009hwref" {
            Write-Log -message  ('{0} :: Setting puppet role {1} bootstrap steps' -f $($MyInvocation.MyCommand.Name), $role) -severity 'DEBUG'
            Set-WinHwRef
        }
        "win11642009hwrefalpha" {
            Write-Log -message  ('{0} :: Setting puppet role {1} bootstrap steps' -f $($MyInvocation.MyCommand.Name), $role) -severity 'DEBUG'
            Set-WinHwRef
        }
        "win116424h2hwref" {
            Write-Log -message  ('{0} :: Setting puppet role {1} bootstrap steps' -f $($MyInvocation.MyCommand.Name), $role) -severity 'DEBUG'
            Set-WinHwRef
        }
        "win116424h2hwrefalpha" {
            Write-Log -message  ('{0} :: Setting puppet role {1} bootstrap steps' -f $($MyInvocation.MyCommand.Name), $role) -severity 'DEBUG'
            Set-WinHwRef
        }
        Default {
            Write-Log -message  ('{0} :: Skipping puppet role specific bootstrap steps' -f $($MyInvocation.MyCommand.Name)) -severity 'DEBUG'
        }
    }
    $preReq = @{
        puppet_version = $puppet_version
        openvox_version = $openvox_version
        git_version = $git_version
    }
    Get-PreRequ @preReq
    ## RELOPS-2487: temporarily disabled while we test a PXE boot with the KVM display
    ## disconnected (isolating whether the Raritan CIM EDID drives the display result).
    ## Re-enable once we resume on-host driver installs. Install-Drivers is idempotent/best-effort.
    # Install-Drivers
    Set-Ronin-Registry
    Get-Ronin
    Run-Ronin-Run
}
exit
