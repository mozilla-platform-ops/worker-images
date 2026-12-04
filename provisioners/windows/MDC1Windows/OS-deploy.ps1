param(
    [string]$deployuser,
    [string]$deploymentaccess,
    [string]$branch = "main",
    [string]$worker_images_revision,
    [switch]$devlopment_script = $false,
    [string]$RecoveryPool

)
$deployStartedUtc = [datetimeoffset]::UtcNow
$deployTimer = [Diagnostics.Stopwatch]::StartNew()
$timingDirectory = 'D:\deployment-timing'
$timingScript = 'D:\deployment-timing\Write-DeploymentTiming.ps1'
$pendingFunctionTimings = [System.Collections.Generic.List[hashtable]]::new()
$timingReady = $false

function Write-DeploymentFunctionTiming {
    param([string]$Name, [datetimeoffset]$StartedUtc, [guid]$InvocationId, [switch]$Start, [Nullable[double]]$DurationSeconds)

    $elapsed = $deployTimer.Elapsed
    $startedElapsed = $elapsed - [timespan]::FromSeconds($DurationSeconds)
    $event = if ($Start) { 'function_start' } else { 'function_end' }
    $timing = @{
        Event = $event
        ClockPhase = 'winpe'
        FunctionInvocationId = $InvocationId
        DurationSeconds = $DurationSeconds
        FunctionName = $Name
        FunctionScript = 'OS-deploy.ps1'
    }
    if ($timingReady) {
        $timing.Timestamp = $deployStartedUtc + $elapsed
        $timing.FunctionStartedUtc = $deployStartedUtc + $startedElapsed
        try { & $timingScript @timing }
        catch { Write-Warning "Could not write function timing for '$Name': $($_.Exception.Message)" }
    }
    else {
        $pendingFunctionTimings.Add(@{ Timing = $timing; Elapsed = $elapsed; StartedElapsed = $startedElapsed })
    }
}

function Write-Timing {
    param([string]$Event, [string]$Since, [string]$Detail, [Nullable[double]]$DurationSeconds)
    if (-not $timingReady) { return }
    try {
        & $timingScript -Event $Event -Since $Since -Detail $Detail -ClockPhase winpe -Timestamp ($deployStartedUtc + $deployTimer.Elapsed) -DurationSeconds $DurationSeconds
    }
    catch { Write-Warning "Could not record deployment timing for '$Event': $($_.Exception.Message)" }
}

function Move-DeploymentTimingHistory {
    param([string]$Directory, [Nullable[datetimeoffset]]$ReferenceUtc)

    $archive = Join-Path $Directory 'back'
    $existingArchive = Get-Item -LiteralPath $archive -Force -ErrorAction SilentlyContinue
    if ($existingArchive -and ($existingArchive.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw "Deployment timing archive is a reparse point: $archive"
    }
    New-Item -ItemType Directory -Path $archive -Force -ErrorAction Stop | Out-Null

    $logName = '^[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}\.jsonl(?:\.(?:archived|windows-clock))?$'
    Get-ChildItem -LiteralPath $Directory -File -ErrorAction Stop |
        Where-Object { $_.Name -match $logName -and -not ($_.Attributes -band [IO.FileAttributes]::ReparsePoint) } |
        Move-Item -Destination $archive -ErrorAction Stop

    if ($null -ne $ReferenceUtc) {
        $cutoff = $ReferenceUtc.UtcDateTime.AddDays(-30)
        Get-ChildItem -LiteralPath $archive -File -ErrorAction Stop |
            Where-Object {
                $_.Name -match $logName -and $_.LastWriteTimeUtc -lt $cutoff -and
                -not ($_.Attributes -band [IO.FileAttributes]::ReparsePoint)
            } |
            Remove-Item -Force -ErrorAction Stop
    }
}

function Copy-LegacyFleetbenchResults {
    param(
        [string]$Source = 'C:\fleetbench',
        [string]$Destination = 'D:\fleetbench',
        [string]$Node
    )
    $functionStartedUtc = [datetimeoffset]::UtcNow
    $functionTimer = [Diagnostics.Stopwatch]::StartNew()
    $functionInvocationId = [guid]::NewGuid()
    if (${function:Write-DeploymentFunctionTiming}) { Write-DeploymentFunctionTiming $MyInvocation.MyCommand.Name $functionStartedUtc $functionInvocationId -Start }
    try {
        $sourceResults = Join-Path $Source 'results'
        if (-not (Test-Path -LiteralPath $sourceResults -PathType Container)) { return }
        $destinationResults = Join-Path $Destination 'results'
        foreach ($path in $Source, $sourceResults, $Destination, $destinationResults) {
            $item = Get-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
            if ($item -and ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
                throw "Fleetbench directory is a reparse point: $path"
            }
        }

        $pattern = '^\d{4}-\d{2}-\d{2}T\d{2}-\d{2}-\d{2}Z_' + [regex]::Escape($Node) + '_cpu\.json$'
        foreach ($result in (Get-ChildItem -LiteralPath $sourceResults -Filter '*.json' -File -ErrorAction Stop)) {
            if (($result.Name -notmatch $pattern -and $result.Name -ne 'fleetbench_status.json') -or
                ($result.Attributes -band [IO.FileAttributes]::ReparsePoint)) { continue }
            $target = Join-Path $destinationResults $result.Name
            if (Test-Path -LiteralPath $target) { continue }

            try { $null = Get-Content -LiteralPath $result.FullName -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop }
            catch { continue }
            New-Item -ItemType Directory -Path $destinationResults -Force -ErrorAction Stop | Out-Null
            $temporary = Join-Path $destinationResults ("$([guid]::NewGuid()).partial")
            Copy-Item -LiteralPath $result.FullName -Destination $temporary -ErrorAction Stop
            [IO.File]::SetLastWriteTimeUtc($temporary, $result.LastWriteTimeUtc)
            Move-Item -LiteralPath $temporary -Destination $target -ErrorAction Stop
        }
    }
    catch { Write-Warning "Could not preserve legacy Fleetbench history: $($_.Exception.Message)" }
    finally {
        if (${function:Write-DeploymentFunctionTiming}) { Write-DeploymentFunctionTiming $MyInvocation.MyCommand.Name $functionStartedUtc $functionInvocationId -DurationSeconds $functionTimer.Elapsed.TotalSeconds }
    }
}

function Deploy-OS-Dev {
    param (
        [string]$branch,
        [string]$Password
    )
    $functionStartedUtc = [datetimeoffset]::UtcNow
    $functionTimer = [Diagnostics.Stopwatch]::StartNew()
    $functionInvocationId = [guid]::NewGuid()
    if (${function:Write-DeploymentFunctionTiming}) { Write-DeploymentFunctionTiming $MyInvocation.MyCommand.Name $functionStartedUtc $functionInvocationId -Start }
    try {
        $local_dir = "X:\working"
        Mount-ZDrive
        try {
            $pat = Get-DeploymentPAT
            $revision = Resolve-WorkerImagesRevision -Ref $branch -PAT $pat
        }
        finally {
            Remove-Variable pat -ErrorAction SilentlyContinue
            Remove-PSDrive -Name Z -Scope Global -Force -ErrorAction SilentlyContinue
        }
        $source = "https://raw.githubusercontent.com/mozilla-platform-ops/worker-images/${revision}/provisioners/windows/MDC1Windows"
        $script = "OS-deploy.ps1"
        $deploy_script = "$local_dir\$script"

        Set-ExecutionPolicy Bypass -Scope Process -Force

        Write-Host "Beginning OS deployment."

        # Ensure the local directory exists
        New-Item -ItemType Directory -Path $local_dir -Force | Out-Null

        $maxRetries = 20  # 20 retries * 30 seconds each = 10 minutes
        $retryInterval = 30  # seconds

        # Remove existing files if present
        if (Test-Path -Path $deploy_script) {
            Remove-Item $deploy_script -Force
        }

        Write-Host "DEV Downloading OS deploy script."

        for ($retryCount = 1; $retryCount -le $maxRetries; $retryCount++) {
            try {
                Invoke-WebRequest -Uri "$source/$script" -OutFile $deploy_script
                break  # Break out of the loop if download is successful
            }
            catch {
                Write-Host "Attempt ${retryCount}: An error occurred - $Error[0]"
                Write-Host "Retrying in $retryInterval seconds..."
                Start-Sleep -Seconds $retryInterval
            }
        }

        if ($retryCount -gt $maxRetries) {
            Write-Host "Download failed after $maxRetries attempts. Exiting function."
            return
        }

        Write-Host "Running DEV deployment script..."
        $branch = "$($pool.dev)"
        & $deploy_script -deployuser "deployment" -deploymentaccess $Password -devlopment_script -branch $branch -worker_images_revision $revision
    }
    finally {
        if (${function:Write-DeploymentFunctionTiming}) { Write-DeploymentFunctionTiming $MyInvocation.MyCommand.Name $functionStartedUtc $functionInvocationId -DurationSeconds $functionTimer.Elapsed.TotalSeconds }
    }
}

function Get-DeploySendoff {
    param(
    )
    ## Sign-off line printed just before we hand the node over to Setup / reboot into the
    ## deployed OS. Cosmetic only - nothing parses this.
    $functionStartedUtc = [datetimeoffset]::UtcNow
    $functionTimer = [Diagnostics.Stopwatch]::StartNew()
    $functionInvocationId = [guid]::NewGuid()
    if (${function:Write-DeploymentFunctionTiming}) { Write-DeploymentFunctionTiming $MyInvocation.MyCommand.Name $functionStartedUtc $functionInvocationId -Start }
    try {
        $lines = @(
            'This is probably fine in every timeline.'
            'Please keep all limbs inside the deployment.'
            'Here be undocumented behavior.'
            'The wizard responsible has been notified.'
            'Success is now statistically possible.'
            'Do not feed the production environment.'
            'We have angered the dependency gods.'
            'Something ancient just returned exit code 1.'
            'The deployment must flow.'
            'Good luck. The machines are watching.'
            'The machine spirit is willing.'
        )
        return (Get-Random -InputObject $lines)
    }
    finally {
        if (${function:Write-DeploymentFunctionTiming}) { Write-DeploymentFunctionTiming $MyInvocation.MyCommand.Name $functionStartedUtc $functionInvocationId -DurationSeconds $functionTimer.Elapsed.TotalSeconds }
    }
}

function Mount-ZDrive {
    param(
    )
    ## Mount the deployment share only for this PowerShell session. Keeping the password
    ## in PSCredential avoids exposing it in net.exe process arguments.
    $functionStartedUtc = [datetimeoffset]::UtcNow
    $functionTimer = [Diagnostics.Stopwatch]::StartNew()
    $functionInvocationId = [guid]::NewGuid()
    if (${function:Write-DeploymentFunctionTiming}) { Write-DeploymentFunctionTiming $MyInvocation.MyCommand.Name $functionStartedUtc $functionInvocationId -Start }
    try {
        $deploypw = ConvertTo-SecureString -String $deploymentaccess -AsPlainText -Force
        $credential = New-Object System.Management.Automation.PSCredential($deployuser, $deploypw)

        $maxRetries = 20
        $retryInterval = 30

        Write-Host "Mounting Deployment Share."
        for ($retryCount = 1; $retryCount -le $maxRetries; $retryCount++) {
            try {
                Remove-PSDrive -Name Z -Scope Global -Force -ErrorAction SilentlyContinue
                New-PSDrive -Name Z -PSProvider FileSystem -Root '\\mdt2022.ad.mozilla.com\deployments' `
                    -Credential $credential -Scope Global -ErrorAction Stop | Out-Null
                break
            }
            catch {
                Write-Host Unable to mount Deployment Share
                Start-Sleep -Seconds $retryInterval
            }
        }
        if ($retryCount -gt $maxRetries) {
            Write-Host Failed to mount Deployment Share
            exit 99
        }
    }
    finally {
        if (${function:Write-DeploymentFunctionTiming}) { Write-DeploymentFunctionTiming $MyInvocation.MyCommand.Name $functionStartedUtc $functionInvocationId -DurationSeconds $functionTimer.Elapsed.TotalSeconds }
    }
}

function Get-DeploymentPAT {
    $functionStartedUtc = [datetimeoffset]::UtcNow
    $functionTimer = [Diagnostics.Stopwatch]::StartNew()
    $functionInvocationId = [guid]::NewGuid()
    if (${function:Write-DeploymentFunctionTiming}) { Write-DeploymentFunctionTiming $MyInvocation.MyCommand.Name $functionStartedUtc $functionInvocationId -Start }
    try {
        try { return ([string](Get-Content 'Z:\secrets\pat.txt' -Raw -ErrorAction Stop)).Trim() }
        catch { return '' }
    }
    finally {
        if (${function:Write-DeploymentFunctionTiming}) { Write-DeploymentFunctionTiming $MyInvocation.MyCommand.Name $functionStartedUtc $functionInvocationId -DurationSeconds $functionTimer.Elapsed.TotalSeconds }
    }
}

function Resolve-WorkerImagesRevision {
    param(
        [Parameter(Mandatory)][string] $Ref,
        [string] $PAT
    )

    $functionStartedUtc = [datetimeoffset]::UtcNow
    $functionTimer = [Diagnostics.Stopwatch]::StartNew()
    $functionInvocationId = [guid]::NewGuid()
    if (${function:Write-DeploymentFunctionTiming}) { Write-DeploymentFunctionTiming $MyInvocation.MyCommand.Name $functionStartedUtc $functionInvocationId -Start }
    try {
        $headers = @{
            Accept                 = 'application/vnd.github+json'
            'X-GitHub-Api-Version' = '2022-11-28'
            'User-Agent'           = 'worker-images-mdc1-deploy'
        }
        if ($PAT) { $headers.Authorization = "Bearer $PAT" }
        $encodedRef = [uri]::EscapeDataString($Ref)
        $result = Invoke-RestMethod -Uri "https://api.github.com/repos/mozilla-platform-ops/worker-images/commits/$encodedRef" -Headers $headers -ErrorAction Stop
        $revision = [string]$result.sha
        if ($revision -notmatch '^[0-9a-fA-F]{40}$') {
            throw "GitHub returned an invalid worker-images revision for '$Ref'."
        }
        return $revision.ToLowerInvariant()
    }
    finally {
        if (${function:Write-DeploymentFunctionTiming}) { Write-DeploymentFunctionTiming $MyInvocation.MyCommand.Name $functionStartedUtc $functionInvocationId -DurationSeconds $functionTimer.Elapsed.TotalSeconds }
    }
}

function Test-ProvisioningDriveAcl {
    param([System.Security.AccessControl.DirectorySecurity]$Acl)

    $functionStartedUtc = [datetimeoffset]::UtcNow
    $functionTimer = [Diagnostics.Stopwatch]::StartNew()
    $functionInvocationId = [guid]::NewGuid()
    if (${function:Write-DeploymentFunctionTiming}) { Write-DeploymentFunctionTiming $MyInvocation.MyCommand.Name $functionStartedUtc $functionInvocationId -Start }
    try {
        $admins = 'S-1-5-32-544'
        $allowedSids = @('S-1-5-18', $admins)
        $rules = @($Acl.GetAccessRules($true, $true, [System.Security.Principal.SecurityIdentifier]))
        if ((-not $Acl.AreAccessRulesProtected) -or
            ($Acl.GetOwner([System.Security.Principal.SecurityIdentifier]).Value -ne $admins) -or
            ($rules.Count -ne $allowedSids.Count)) {
            return $false
        }

        foreach ($sid in $allowedSids) {
            $rule = @($rules | Where-Object { $_.IdentityReference.Value -eq $sid })
            if (($rule.Count -ne 1) -or
                ($rule[0].AccessControlType -ne [System.Security.AccessControl.AccessControlType]::Allow) -or
                ($rule[0].FileSystemRights -ne [System.Security.AccessControl.FileSystemRights]::FullControl) -or
                ($rule[0].InheritanceFlags -ne ([System.Security.AccessControl.InheritanceFlags]::ContainerInherit -bor [System.Security.AccessControl.InheritanceFlags]::ObjectInherit)) -or
                ($rule[0].PropagationFlags -ne [System.Security.AccessControl.PropagationFlags]::None) -or
                $rule[0].IsInherited) {
                return $false
            }
        }
        return $true
    }
    finally {
        if (${function:Write-DeploymentFunctionTiming}) { Write-DeploymentFunctionTiming $MyInvocation.MyCommand.Name $functionStartedUtc $functionInvocationId -DurationSeconds $functionTimer.Elapsed.TotalSeconds }
    }
}

function Protect-ProvisioningDrive {
    param([switch]$Fresh)

    # Protected DACL: SYSTEM and built-in Administrators, inheritable full control.
    $functionStartedUtc = [datetimeoffset]::UtcNow
    $functionTimer = [Diagnostics.Stopwatch]::StartNew()
    $functionInvocationId = [guid]::NewGuid()
    if (${function:Write-DeploymentFunctionTiming}) { Write-DeploymentFunctionTiming $MyInvocation.MyCommand.Name $functionStartedUtc $functionInvocationId -Start }
    try {
        $acl = [System.Security.AccessControl.DirectorySecurity]::new()
        $acl.SetSecurityDescriptorSddlForm('O:BAG:BAD:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)')
        $currentAcl = Get-Acl -LiteralPath 'D:\'

        if (Test-ProvisioningDriveAcl $currentAcl) {
            return
        }

        if (-not $Fresh) {
            # Existing children may carry attacker-controlled protected ACLs, so changing only
            # the root DACL is insufficient. Recreate this cache volume once during rollout.
            Write-Warning 'D: was not protected; formatting it before reusing provisioning content.'
            Format-Volume -DriveLetter D -FileSystem NTFS -Force -Confirm:$false -ErrorAction Stop | Out-Null
        }

        Set-Acl -LiteralPath 'D:\' -AclObject $acl

        $actualAcl = Get-Acl -LiteralPath 'D:\'
        if (-not (Test-ProvisioningDriveAcl $actualAcl)) {
            $actualOwner = $actualAcl.GetOwner([System.Security.Principal.SecurityIdentifier]).Value
            throw "Failed to restrict D:\ to SYSTEM and Administrators. Owner=$actualOwner SDDL=$($actualAcl.Sddl)"
        }
    }
    finally {
        if (${function:Write-DeploymentFunctionTiming}) { Write-DeploymentFunctionTiming $MyInvocation.MyCommand.Name $functionStartedUtc $functionInvocationId -DurationSeconds $functionTimer.Elapsed.TotalSeconds }
    }
}

function Update-PATSecret {
    <#
    .SYNOPSIS
        Re-copies pat.txt from the deployment share and returns the refreshed token.

    .DESCRIPTION
        raw.githubusercontent.com answers a request for a public file that carries an
        expired or malformed bearer token with 404, not 401. A stale pat.txt on the node
        is therefore indistinguishable from a genuinely missing file. This re-copies
        pat.txt from the deployment share using the same mount and copy logic used during
        the initial file sync, then returns the new token so the caller can retry.

    .OUTPUTS
        The refreshed PAT as a trimmed string, or $null if it could not be refreshed.
    #>

    Param
    (
        [string] $Source = $source_secrets_pat,
        [string] $Destination = $PATsecret_file
    )

    $functionStartedUtc = [datetimeoffset]::UtcNow
    $functionTimer = [Diagnostics.Stopwatch]::StartNew()
    $functionInvocationId = [guid]::NewGuid()
    if (${function:Write-DeploymentFunctionTiming}) { Write-DeploymentFunctionTiming $MyInvocation.MyCommand.Name $functionStartedUtc $functionInvocationId -Start }
    try {
        if ([string]::IsNullOrWhiteSpace($Source) -or [string]::IsNullOrWhiteSpace($Destination)) {
            Write-Warning "PAT source or destination path is not set. Cannot refresh PAT."
            return $null
        }

        try {
            Mount-ZDrive

            if (-Not (Test-Path $Source)) {
                Write-Warning "$Source not found on the Deployment Share. Cannot refresh PAT."
                return $null
            }

            $destination_dir = Split-Path -Path $Destination -Parent
            if (-Not (Test-Path $destination_dir)) {
                Write-Host "Creating $destination_dir"
                New-Item -ItemType Directory -Path $destination_dir -Force | Out-Null
            }

            Write-Host "Copying $Source to $Destination"
            Copy-Item -Path $Source -Destination $Destination -Force

            return ((Get-Content $Destination -Raw).Trim())
        }
        catch {
            Write-Warning "PAT refresh failed: $($_.Exception.Message)"
            return $null
        }
        finally {
            Write-Host "Disconecting Deployment Share."
            Remove-PSDrive -Name Z -Scope Global -Force -ErrorAction SilentlyContinue
        }
    }
    finally {
        if (${function:Write-DeploymentFunctionTiming}) { Write-DeploymentFunctionTiming $MyInvocation.MyCommand.Name $functionStartedUtc $functionInvocationId -DurationSeconds $functionTimer.Elapsed.TotalSeconds }
    }
}
function Update-GetBoot {
    param(
        [Parameter(Mandatory)][string]$revision
    )
    $functionStartedUtc = [datetimeoffset]::UtcNow
    $functionTimer = [Diagnostics.Stopwatch]::StartNew()
    $functionInvocationId = [guid]::NewGuid()
    if (${function:Write-DeploymentFunctionTiming}) { Write-DeploymentFunctionTiming $MyInvocation.MyCommand.Name $functionStartedUtc $functionInvocationId -Start }
    try {
        $Get_Bootstrap = "D:\scripts\Get-Bootstrap.ps1"
        $Template_Get_Bootstrap = $local_scripts + "Template_Get-Bootstrap.ps1"

        ## Remove existing Get-Bootstrap.ps1 with latest values

        if (Test-Path $Get_Bootstrap) {
            Remove-Item $Get_Bootstrap -Force -ErrorAction Stop
        }
        if (Test-Path $Template_Get_Bootstrap) {
            Remove-Item $Template_Get_Bootstrap -Force -ErrorAction Stop
        }

        $bootstrapSplat = @{
            URI     = "https://raw.githubusercontent.com/mozilla-platform-ops/worker-images/$revision/provisioners/windows/MDC1Windows/Get-Bootstrap.ps1"
            OutFile = $Template_Get_Bootstrap
        }
        write-host checking
        write-host $revision
        write-host $pool.dev
        write-host "Invoke-WebRequest @bootstrapSplat"
        write-host $bootstrapSplat.URI

        if ($bootstrapSkipReason -or -not (Test-Path "D:\Secrets\pat.txt")) {
            $splat = @{
                Url  = $bootstrapSplat.URI
                Path = $bootstrapSplat.OutFile
            }

            Invoke-DownloadWithRetry @splat
        }
        else {
            $splat = @{
                Url  = $bootstrapSplat.URI
                Path = $bootstrapSplat.OutFile
                PAT  = Get-Content "D:\Secrets\pat.txt"
            }

            Invoke-DownloadWithRetryGithub @splat
        }

        # Presence of the pool key opts in once per OS deployment, including the same image.
        $fleetbenchDeployment = if ($pool.Contains('fleetbench_on_deploy')) { [guid]::NewGuid().ToString() } else { '' }
        $replacements = @(
            @{ OldString = "FleetbenchDeploymentPlaceholder"; NewString = $fleetbenchDeployment },
            @{ OldString = "WorkerPoolId"; NewString = $WorkerPool },
            @{ OldString = "1Role"; NewString = $role },
            @{ OldString = "SRCOrganisation"; NewString = $src_Organisation },
            @{ OldString = "SRCRepository"; NewString = $src_Repository },
            @{ OldString = "ImageProvisioner"; NewString = "MDC1Windows" },
            @{ OldString = "SRCBranch"; NewString = $src_Branch },
            @{ OldString = "1HASH"; NewString = $hash },
            @{ OldString = "1secret_date"; NewString = $secret_date },
            @{ OldString = "1puppet_version"; NewString = $puppet_version }
            @{ OldString = "1openvox_version"; NewString = $openvox_version }
            @{ OldString = "1git_version"; NewString = $git_version }
            @{ OldString = "WIRevisionPlaceholder"; NewString = $revision }
        )
        $content = Get-Content -Path $Template_Get_Bootstrap -Raw -ErrorAction Stop
        foreach ($replacement in $replacements) {
            $content = $content -replace $replacement.OldString, $replacement.NewString
        }

        if ($bootstrapSkipReason) {
            $normalMode = "`$bootstrapSkipReason = ''"
            if (-not $content.Contains($normalMode)) {
                throw 'The pinned Get-Bootstrap.ps1 does not support recovery deployments.'
            }
            $escapedReason = $bootstrapSkipReason.Replace("'", "''")
            $content = $content.Replace($normalMode, "`$bootstrapSkipReason = '$escapedReason'")
        }
        Set-Content -Path $Get_Bootstrap -Value $content -ErrorAction Stop
    }
    finally {
        if (${function:Write-DeploymentFunctionTiming}) { Write-DeploymentFunctionTiming $MyInvocation.MyCommand.Name $functionStartedUtc $functionInvocationId -DurationSeconds $functionTimer.Elapsed.TotalSeconds }
    }
}

# Function to partition and format a single disk with both C and D
function PartitionAndFormat-SingleDisk {
    $functionStartedUtc = [datetimeoffset]::UtcNow
    $functionTimer = [Diagnostics.Stopwatch]::StartNew()
    $functionInvocationId = [guid]::NewGuid()
    if (${function:Write-DeploymentFunctionTiming}) { Write-DeploymentFunctionTiming $MyInvocation.MyCommand.Name $functionStartedUtc $functionInvocationId -Start }
    try {
        $availableSpace = Get-Disk | Where-Object { $_.OperationalStatus -eq 'Online' } | Measure-Object -Property Size -Sum
        Write-Host "No partitions found. Partitioning disk."

        $local_files_size = 21480
        $all_space = [math]::Floor($availableSpace.Sum / 1MB)
        $primary_size = ($all_space - $local_files_size)

        Write-Host "Avilable space $all_space MB"
        Write-Host "Primary partition size is $primary_size MB"
        Write-Host "Local Install Partition is $local_files_size MB"

        $diskPartScript = @"
        select disk 0
        clean
        convert gpt
        create partition efi size=100
        format fs=fat32 label=EFI
        assign letter=S
        create partition msr size=16
        create partition primary size=$primary_size
        format fs=ntfs quick
        assign letter=C
        create partition primary $local_files
        format fs=ntfs quick
        assign letter=D
        exit
"@

        $diskPartScript | Out-File -FilePath "$env:TEMP\diskpart_script.txt" -Encoding ASCII
        $diskPartScript | Out-File -FilePath "test.txt" -Encoding ASCII
        Start-Process "diskpart.exe" -ArgumentList "/s $env:TEMP\diskpart_script.txt" -Wait
    }
    finally {
        if (${function:Write-DeploymentFunctionTiming}) { Write-DeploymentFunctionTiming $MyInvocation.MyCommand.Name $functionStartedUtc $functionInvocationId -DurationSeconds $functionTimer.Elapsed.TotalSeconds }
    }
}

function PartitionAndFormat-TwoDisks {
    param (
        [int]$DiskC, # Disk number for the larger disk
        [int]$DiskD  # Disk number for the smaller disk
    )

    # Get the sizes of all disks
    $functionStartedUtc = [datetimeoffset]::UtcNow
    $functionTimer = [Diagnostics.Stopwatch]::StartNew()
    $functionInvocationId = [guid]::NewGuid()
    if (${function:Write-DeploymentFunctionTiming}) { Write-DeploymentFunctionTiming $MyInvocation.MyCommand.Name $functionStartedUtc $functionInvocationId -Start }
    try {
        $diskSizes = Get-Disk | Where-Object { $_.OperationalStatus -eq 'Online' } | Select-Object Number, Size

        # Determine the main disk (largest storage) and secondary disk
        $mainDisk = $diskSizes | Sort-Object -Property Size -Descending | Select-Object -First 1
        $secondaryDisk = $diskSizes | Where-Object { $_.Number -ne $mainDisk.Number } | Select-Object -First 1

        $DiskC = $mainDisk.Number
        $DiskD = $secondaryDisk.Number

        Write-Host "Main Disk: Disk $DiskC with size $($mainDisk.Size / 1GB) GB"
        Write-Host "Secondary Disk: Disk $DiskD with size $($secondaryDisk.Size / 1GB) GB"

        # Define sizes for the EFI, MSR, and local files partitions
        $efiSize = 100  # EFI partition size in MB
        $msrSize = 16   # MSR partition size in MB
        $localFilesSize = 21480  # Local files partition size in MB

        # Calculate the primary partition size for the main disk (DiskC)
        $totalCSizeMB = [math]::Floor($mainDisk.Size / 1MB)
        $primaryPartitionSizeC = $totalCSizeMB - ($efiSize + $msrSize + $localFilesSize)

        Write-Host "Partitioning Main Disk (DiskC) with size $totalCSizeMB MB:" -ForegroundColor Green
        Write-Host "- EFI Partition: $efiSize MB"
        Write-Host "- MSR Partition: $msrSize MB"
        Write-Host "- Primary Partition (C): $primaryPartitionSizeC MB"
        Write-Host "- Local Install Partition: $localFilesSize MB"

        # Diskpart script for the main disk (DiskC)
        $diskPartScriptC = @"
select disk $DiskC
clean
convert gpt
create partition efi size=$efiSize
format fs=fat32 label=EFI quick
assign letter=S
create partition msr size=$msrSize
create partition primary size=$primaryPartitionSizeC
format fs=ntfs quick
assign letter=C
create partition primary size=$localFilesSize
format fs=ntfs quick
assign letter=E
exit
"@

        # Diskpart script for the secondary disk (DiskD)
        Write-Host "Partitioning Secondary Disk (DiskD) as a single partition:" -ForegroundColor Green

        $diskPartScriptD = @"
select disk $DiskD
clean
convert gpt
create partition primary
format fs=ntfs quick
assign letter=D
exit
"@

        # Save the Diskpart scripts
        $scriptPathC = "$env:TEMP\diskpart_script_c.txt"
        $diskPartScriptC | Out-File -FilePath $scriptPathC -Encoding ASCII
        $scriptPathD = "$env:TEMP\diskpart_script_d.txt"
        $diskPartScriptD | Out-File -FilePath $scriptPathD -Encoding ASCII

        # Run Diskpart for both disks
        Start-Process "diskpart.exe" -ArgumentList "/s $scriptPathC" -Wait
        Start-Process "diskpart.exe" -ArgumentList "/s $scriptPathD" -Wait

        Write-Host "Partitioning complete. Disk $DiskC has been partitioned as the primary drive with multiple partitions. Disk $DiskD is formatted as a single partition." -ForegroundColor Green
    }
    finally {
        if (${function:Write-DeploymentFunctionTiming}) { Write-DeploymentFunctionTiming $MyInvocation.MyCommand.Name $functionStartedUtc $functionInvocationId -DurationSeconds $functionTimer.Elapsed.TotalSeconds }
    }
}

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
        #Write-Log -message ('{0} :: Downloading {1} to {2} - {3:o}' -f $($MyInvocation.MyCommand.Name), $url, $path, (Get-Date).ToUniversalTime()) -severity 'DEBUG'

        $interval = 30
        $downloadStartTime = Get-Date
        for ($retries = 20; $retries -gt 0; $retries--) {
        try {
            $attemptStartTime = Get-Date

            [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
            Invoke-WebRequest -UseBasicParsing -Uri $Url -OutFile $Path

            $attemptSeconds = [math]::Round(($(Get-Date) - $attemptStartTime).TotalSeconds, 2)
            Write-Host "Package downloaded in $attemptSeconds seconds"
            #Write-Log -message ('{0} :: Package downloaded in {1} seconds - {2:o}' -f $($MyInvocation.MyCommand.Name), $attemptSeconds, (Get-Date).ToUniversalTime()) -severity 'DEBUG'
            break
        }
            catch {
                $attemptSeconds = [math]::Round(($(Get-Date) - $attemptStartTime).TotalSeconds, 2)
                Write-Warning "Package download failed in $attemptSeconds seconds"
                #Write-Log -message ('{0} :: Package download failed in {1} seconds - {2:o}' -f $($MyInvocation.MyCommand.Name), $attemptSeconds, (Get-Date).ToUniversalTime()) -severity 'DEBUG'

                Write-Warning $_.Exception.Message

                if ($_.Exception.InnerException.Response.StatusCode -eq [System.Net.HttpStatusCode]::NotFound) {
                    Write-Warning "Request returned 404 Not Found. Aborting download."
                    #Write-Log -message ('{0} :: Request returned 404 Not Found. Aborting download. - {1:o}' -f $($MyInvocation.MyCommand.Name), (Get-Date).ToUniversalTime()) -severity 'DEBUG'
                    $retries = 0
                }
            }

            if ($retries -le 1) {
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
        $PATrefreshed = $false
        for ($retries = 20; $retries -gt 0; $retries--) {
            try {
                $attemptStartTime = Get-Date
                $webClient = New-Object System.Net.WebClient
                $webClient.Headers.Add("Accept", "application/vnd.github+json")
                $webClient.Headers.Add("Authorization", "Bearer $($PAT)")
                $webClient.Headers.Add("X-GitHub-Api-Version", "2022-11-28")
                $webClient.DownloadFile($Url, $Path)
                $attemptSeconds = [math]::Round(($(Get-Date) - $attemptStartTime).TotalSeconds, 2)
                Write-Host "Package downloaded in $attemptSeconds seconds"
                #Write-Log -message ('{0} :: Package downloaded in {1} seconds - {2:o}' -f $($MyInvocation.MyCommand.Name), $attemptSeconds, (Get-Date).ToUniversalTime()) -severity 'DEBUG'
                break
            }
            catch {
                $attemptSeconds = [math]::Round(($(Get-Date) - $attemptStartTime).TotalSeconds, 2)
                Write-Warning "Package download failed in $attemptSeconds seconds"
                #Write-Log -message ('{0} :: Package download failed in {1} seconds - {2:o}' -f $($MyInvocation.MyCommand.Name), $attemptSeconds, (Get-Date).ToUniversalTime()) -severity 'DEBUG'

                Write-Warning $_.Exception.Message

                if ($_.Exception.InnerException.Response.StatusCode -eq [System.Net.HttpStatusCode]::NotFound) {
                    ## A 404 here is usually an expired PAT rather than a missing file, because
                    ## GitHub returns 404 instead of 401 for a bad bearer token. Refresh pat.txt
                    ## from the Deployment Share once and retry before giving up on the file.
                    if (-Not $PATrefreshed) {
                        $PATrefreshed = $true
                        Write-Warning "Request returned 404 Not Found. This is often an expired PAT. Refreshing PAT from the Deployment Share."
                        #Write-Log -message ('{0} :: Request returned 404 Not Found. Refreshing PAT from the Deployment Share. - {1:o}' -f $($MyInvocation.MyCommand.Name), (Get-Date).ToUniversalTime()) -severity 'DEBUG'

                        $refreshed_PAT = Update-PATSecret

                        if ([string]::IsNullOrWhiteSpace($refreshed_PAT)) {
                            Write-Warning "PAT could not be refreshed. Aborting download."
                            $retries = 0
                        }
                        elseif (($PAT -join '').Trim() -eq $refreshed_PAT) {
                            Write-Warning "Refreshed PAT matches the PAT that just failed. The PAT on the Deployment Share is stale and needs to be replaced. Aborting download."
                            $retries = 0
                        }
                        else {
                            Write-Host "PAT refreshed. Retrying download."
                            $PAT = $refreshed_PAT
                            continue
                        }
                    }
                    else {
                        Write-Warning "Request returned 404 Not Found after refreshing the PAT. Aborting download."
                        #Write-Log -message ('{0} :: Request returned 404 Not Found after refreshing the PAT. Aborting download. - {1:o}' -f $($MyInvocation.MyCommand.Name), (Get-Date).ToUniversalTime()) -severity 'DEBUG'
                        $retries = 0
                    }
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

function Resolve-DeploymentHostname {
    param([Parameter(Mandatory)][string[]]$IPAddresses)

    $functionStartedUtc = [datetimeoffset]::UtcNow
    $functionTimer = [Diagnostics.Stopwatch]::StartNew()
    $functionInvocationId = [guid]::NewGuid()
    if (${function:Write-DeploymentFunctionTiming}) { Write-DeploymentFunctionTiming $MyInvocation.MyCommand.Name $functionStartedUtc $functionInvocationId -Start }
    try {
        $names = @(foreach ($address in ($IPAddresses | Select-Object -Unique)) {
            try {
                Resolve-DnsName -Name $address -Server '10.48.75.120' -Type PTR -ErrorAction Stop |
                    Select-Object -ExpandProperty NameHost -ErrorAction Stop
            }
            catch { Write-Warning "Reverse DNS failed for ${address}: $_" }
        })
        $names = @($names | ForEach-Object { ([string]$_).TrimEnd('.').ToLowerInvariant() } | Select-Object -Unique)
        # WinPE's temporary name must not compete with the provisioned DNS hostname.
        $names = @($names | Where-Object { $_ -notmatch '^minint-' })
        if ($names.Count -ne 1 -or $names[0] -notmatch '^[A-Za-z0-9][A-Za-z0-9-]*\.[A-Za-z0-9.-]+$') {
            throw "Expected one deployment hostname for IP addresses [$($IPAddresses -join ', ')]; found [$($names -join ', ')]."
        }
        return $names[0]
    }
    finally {
        if (${function:Write-DeploymentFunctionTiming}) { Write-DeploymentFunctionTiming $MyInvocation.MyCommand.Name $functionStartedUtc $functionInvocationId -DurationSeconds $functionTimer.Elapsed.TotalSeconds }
    }
}

function Get-DeploymentPool {
    param($Config, [string]$NodeName, [string]$RecoveryPool, [string]$SkipReason)

    $functionStartedUtc = [datetimeoffset]::UtcNow
    $functionTimer = [Diagnostics.Stopwatch]::StartNew()
    $functionInvocationId = [guid]::NewGuid()
    if (${function:Write-DeploymentFunctionTiming}) { Write-DeploymentFunctionTiming $MyInvocation.MyCommand.Name $functionStartedUtc $functionInvocationId -Start }
    try {
        $nodePools = @($Config.pools | Where-Object { $_.nodes -contains $NodeName })
        $knownBad = $NodeName -and (@($Config['Known-BAD'].Values | ForEach-Object { $_ }) -contains $NodeName)

        $reason = if ($SkipReason) { $SkipReason }
        elseif ($knownBad) {
            "$NodeName is listed in Known-BAD. Repair the node and return it to a worker pool before redeploying."
        }
        elseif (-not $NodeName) {
            'No usable deployment hostname. Fix reverse DNS before redeploying.'
        }
        elseif ($nodePools.Count -ne 1) {
            "$NodeName must belong to exactly one worker pool. Correct pools.yml before redeploying."
        }

        if (-not $reason) {
            return [pscustomobject]@{ Pool = $nodePools[0]; SkipReason = $reason }
        }

        $poolName = $RecoveryPool
        if (-not $poolName -and $NodeName -match '^(.+)-[0-9]+$') {
            $poolName = $Config.defaults.recovery_pools_by_prefix[$Matches[1]]
        }
        if (-not $poolName) { $poolName = $Config.defaults.recovery_pool }

        $fallback = @($Config.pools | Where-Object { $_.name -eq $poolName })
        if ($fallback.Count -ne 1 -or -not $fallback[0].image) {
            throw "Recovery pool '$poolName' must identify exactly one pool with an image in pools.yml."
        }
        return [pscustomobject]@{ Pool = $fallback[0]; SkipReason = $reason }
    }
    finally {
        if (${function:Write-DeploymentFunctionTiming}) { Write-DeploymentFunctionTiming $MyInvocation.MyCommand.Name $functionStartedUtc $functionInvocationId -DurationSeconds $functionTimer.Elapsed.TotalSeconds }
    }
}

function Read-DeploymentSecrets {
    param([string]$Path)
    $functionStartedUtc = [datetimeoffset]::UtcNow
    $functionTimer = [Diagnostics.Stopwatch]::StartNew()
    $functionInvocationId = [guid]::NewGuid()
    if (${function:Write-DeploymentFunctionTiming}) { Write-DeploymentFunctionTiming $MyInvocation.MyCommand.Name $functionStartedUtc $functionInvocationId -Start }
    try {
        $yaml = Get-Content -LiteralPath $Path -Raw -Encoding UTF8 -ErrorAction Stop
        $secrets = ConvertFrom-Yaml $yaml -ErrorAction Stop
        $password = [string]$secrets.win_adminpw
        if ([string]::IsNullOrWhiteSpace($password)) { throw 'win_adminpw is missing from the deployment secrets.' }
        return [pscustomobject]@{ Yaml = $yaml; AdminPassword = $password }
    }
    finally {
        if (${function:Write-DeploymentFunctionTiming}) { Write-DeploymentFunctionTiming $MyInvocation.MyCommand.Name $functionStartedUtc $functionInvocationId -DurationSeconds $functionTimer.Elapsed.TotalSeconds }
    }
}

## Get node name
Set-Location X:\working -ErrorAction Stop
Import-Module "X:\Windows\System32\WindowsPowerShell\v1.0\Modules\DnsClient" -ErrorAction Stop
Import-Module "X:\Windows\System32\WindowsPowerShell\v1.0\Modules\powershell-yaml" -ErrorAction Stop

Write-Host "Working from branch "$branch"."

$Ethernet = [System.Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces() | Where-Object { $_.name -match "ethernet" }
try {
    $IPAddress = ($Ethernet.GetIPProperties().UnicastAddresses |
        Where-Object { $_.Address.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetwork -and $_.Address.IPAddressToString -ne "127.0.0.1" } |
        Select-Object -ExpandProperty Address).IPAddressToString

    if (-not $IPAddress) {
        throw "No IP address found using .NET method."
    }
}
catch {
    $NetshOutput = netsh interface ip show addresses
    $IPAddress = @($NetshOutput -match 'IP Address' | ForEach-Object {
        if ($_ -notmatch '127\.0\.0\.1') { ($_ -replace '.*?:\s*', '').Trim() }
    })
}

if ($IPAddress) {
    Write-Host "IP Address: $IPAddress"
}
else {
    Write-Host "No IP Address could be determined." -ForegroundColor Red
}

$shortname = $null
try {
    if ($IPAddress) {
        $resolvedName = Resolve-DeploymentHostname -IPAddresses @($IPAddress)
        $shortname = ($resolvedName -split '\.', 2)[0]
        if ($shortname -notmatch '^[a-z0-9](?:[a-z0-9-]{0,13}[a-z0-9])?$' -or $shortname -match '^[0-9]+$') {
            $shortname = $null
        }
    }
}
catch { Write-Warning $_.Exception.Message }

# Resolve the branch once and use its immutable revision for all deployment assets.
Mount-ZDrive
try {
    $workerImagesPAT = Get-DeploymentPAT
    if ($worker_images_revision) {
        if ($worker_images_revision -notmatch '^[0-9a-fA-F]{40}$') {
            throw 'OS-deploy received an invalid worker-images revision.'
        }
        $workerImagesRevision = $worker_images_revision.ToLowerInvariant()
    }
    else {
        $workerImagesRevision = Resolve-WorkerImagesRevision -Ref $branch -PAT $workerImagesPAT
    }
    Write-Host "Pinned worker-images '$branch' to $workerImagesRevision"
    $deployAssets = "https://raw.githubusercontent.com/mozilla-platform-ops/worker-images/$workerImagesRevision/provisioners/windows/MDC1Windows"
    Invoke-DownloadWithRetry -Url "$deployAssets/pools.yml" -Path 'X:\working\pools.yml' | Out-Null
    $YAML = ConvertFrom-Yaml (Get-Content 'pools.yml' -Raw -ErrorAction Stop) -ErrorAction Stop
    $selection = Get-DeploymentPool -Config $YAML -NodeName $shortname -RecoveryPool $RecoveryPool
    $pool = $selection.Pool
    $bootstrapSkipReason = $selection.SkipReason
    $secret_file_name = "$($pool.name)-$($pool.secret_date).yaml"
    $source_secrets = "Z:\secrets\$secret_file_name"
    if (-not $bootstrapSkipReason -and -not ($pool.ronin -eq $false -and $pool.dev -and -not $devlopment_script)) {
        if (-not $workerImagesPAT) {
            $bootstrapSkipReason = 'The deployment share is missing a usable pat.txt. Restore it before redeploying.'
        }
        else {
            try { $deploymentSecrets = Read-DeploymentSecrets -Path $source_secrets }
            catch { $bootstrapSkipReason = "Deployment secrets '$secret_file_name' are missing or invalid. Restore the file with win_adminpw before redeploying." }
        }
        if ($bootstrapSkipReason) {
            $pool = (Get-DeploymentPool -Config $YAML -NodeName $shortname -RecoveryPool $RecoveryPool -SkipReason $bootstrapSkipReason).Pool
        }
    }
}
finally {
    Remove-PSDrive -Name Z -Scope Global -Force -ErrorAction SilentlyContinue
}

if (-not $bootstrapSkipReason -and $pool.dev -and -not $devlopment_script) {
    Write-Host "Dev mode is enabled."
    Deploy-OS-Dev -Password $deploymentaccess -branch $pool.dev
    exit
}

if (-not $shortname) { $shortname = 'recovery-' + [guid]::NewGuid().ToString('N').Substring(0, 6) }
$neededImage = $pool.image
if (-not $neededImage) { throw "Pool '$($pool.name)' has no deployment image." }
$WorkerPool = $pool.name
$role = $WorkerPool -replace "-", ""
$src_Organisation = $pool.src_Organisation
$src_Repository = $pool.src_Repository
$src_Branch = $pool.src_Branch
$hash = $pool.hash
$secret_date = $pool.secret_date
$puppet_version = $pool.puppet_version
$openvox_version = $pool.openvox_version
$git_version = $pool.git_version
Write-Host "Deploying image '$neededImage' from pool '$WorkerPool' as '$shortname'."

Write-Host "Detecting available disks..."
$disks = Get-Disk | Where-Object { $_.OperationalStatus -eq 'Online' }
$diskCount = (Get-Disk | Measure-Object).Count

$existingC = Get-Partition | Where-Object { $_.DriveLetter -eq 'C' }
$existingD = Get-Partition | Where-Object { $_.DriveLetter -eq 'D' }

if ($existingC -and $existingD) {
    Write-Host "Drives C and D are already labeled and configured. Skipping partitioning."
    $skipPartitioning = $true
}
else {
    Write-Host "Partitioning required. Drives are not properly configured."
    $skipPartitioning = $false
}

# Main logic for disk selection and formatting
if (!($skipPartitioning)) {
    if ($diskCount -eq 2) {
        # Sort disks by size and select larger as C and smaller as D
        $sortedDisks = $disks | Sort-Object -Property Size -Descending
        $diskC = $sortedDisks[1].Number
        $diskD = $sortedDisks[0].Number

        Write-Host "Two disks found. Setting up the larger disk as C and the smaller as D."
        PartitionAndFormat-TwoDisks -DiskC $diskC -DiskD $diskD
    }
    elseif ($diskCount -eq 1) {
        # Only one disk found, use it for both C and D
        $singleDisk = $disks[0].Number
        Write-Host "Only one disk found. Setting up C and D partitions on the same disk."
        PartitionAndFormat-SingleDisk -DiskNumber $singleDisk
    }
    else {
        Write-Host "No suitable disks found or more than two disks detected."
    }
}

# Pause before label check
Start-Sleep -Seconds 5

# Label verification and correction
if ($disks.Count -eq 2) {
    # Check labels on two disks
    $partC = Get-Partition | Where-Object { $_.DriveLetter -eq 'C' }
    $partD = Get-Partition | Where-Object { $_.DriveLetter -eq 'D' }

    if (-not $partC) {
        Write-Host "OS Disk incorrectly labeled. Relabeling to C."
        $diskCPartition = Get-Partition -DiskNumber $diskC -PartitionNumber 3
        Set-Partition -DiskNumber $diskCPartition.DiskNumber -PartitionNumber $diskCPartition.PartitionNumber -NewDriveLetter C
    }

    if (-not $partD) {
        Write-Host "Second disk incorrectly labeled. Relabeling to D."
        $diskDPartition = Get-Partition -DiskNumber $diskD -PartitionNumber 1
        Set-Partition -DiskNumber $diskDPartition.DiskNumber -PartitionNumber $diskDPartition.PartitionNumber -NewDriveLetter D
    }
}
elseif ($disks.Count -eq 1) {
    # Check labels on single disk
    $partitions = Get-Partition -DiskNumber $singleDisk

    $partC = $partitions | Where-Object { $_.PartitionNumber -eq 3 -and $_.DriveLetter -ne 'C' }
    $partD = $partitions | Where-Object { $_.PartitionNumber -eq 4 -and $_.DriveLetter -ne 'D' }

    if ($partC) {
        Write-Host "OS Disk incorrectly labeled. Relabeling partition to C."
        Set-Partition -DiskNumber $partC.DiskNumber -PartitionNumber $partC.PartitionNumber -NewDriveLetter C
    }

    if ($partD) {
        Write-Host "Data partition incorrectly labeled. Relabeling partition to D."
        Set-Partition -DiskNumber $partD.DiskNumber -PartitionNumber $partD.PartitionNumber -NewDriveLetter D
    }
}

Write-Host "Partition labeling check and adjustments complete."

# D: persists across deployments and contains WIMs, bootstrap executables, and secrets.
# Restrict it before inspecting or reusing any cached content.
Protect-ProvisioningDrive -Fresh:(-not $skipPartitioning)
if ($WorkerPool -eq 'win11-64-24h2-hw-perf-debug') {
    Copy-LegacyFleetbenchResults -Node $shortname
}

try {
    New-Item -ItemType Directory -Path $timingDirectory -Force -ErrorAction Stop | Out-Null
    $clockVerified = $false
    $retentionReference = $null
    try {
        $clockScript = Join-Path $timingDirectory 'Get-DeploymentUtc.ps1'
        $download = Join-Path 'X:\working' 'Get-DeploymentUtc.ps1'
        Invoke-WebRequest -UseBasicParsing -Uri "$deployAssets/Get-DeploymentUtc.ps1" -OutFile $download -TimeoutSec 5 -ErrorAction Stop
        Copy-Item -LiteralPath $download -Destination $clockScript -Force -ErrorAction Stop
        $reference = & $clockScript
        if ($reference) {
            if ([math]::Abs(($reference - [datetimeoffset]::UtcNow).TotalHours) -gt 24) {
                throw 'WinPE clock differs from the time peer by more than 24 hours.'
            }
            $deployStartedUtc = $reference - $deployTimer.Elapsed
            $clockVerified = $true
            $retentionReference = $reference
            # Match the installed worker's UTC clock convention before setting WinPE time.
            Set-TimeZone -Id 'UTC' -ErrorAction Stop
            if ([math]::Abs(($reference - [datetimeoffset]::UtcNow).TotalSeconds) -gt 1) {
                Set-Date -Date ($deployStartedUtc + $deployTimer.Elapsed).LocalDateTime -ErrorAction Stop | Out-Null
            }
        }
    }
    catch { Write-Warning "Could not synchronize the WinPE clock: $($_.Exception.Message)" }

    Move-DeploymentTimingHistory -Directory $timingDirectory -ReferenceUtc $retentionReference
    # Stage the writer from the same pinned revision as the other deploy scripts.
    $download = Join-Path 'X:\working' 'Write-DeploymentTiming.ps1'
    Invoke-WebRequest -UseBasicParsing -Uri "$deployAssets/Write-DeploymentTiming.ps1" -OutFile $download -TimeoutSec 5 -ErrorAction Stop
    $timingParseErrors = $null
    [void][System.Management.Automation.Language.Parser]::ParseFile($download, [ref]$null, [ref]$timingParseErrors)
    if ($timingParseErrors.Count) { throw ($timingParseErrors[0].Message) }
    Copy-Item -LiteralPath $download -Destination $timingScript -Force -ErrorAction Stop

    & $timingScript -Event os_deploy_start -Timestamp $deployStartedUtc -DeploymentId ([guid]::NewGuid()) -Node $shortname -Pool $WorkerPool -Image $neededImage -ClockPhase winpe -ClockVerified $clockVerified
    foreach ($pending in $pendingFunctionTimings) {
        $timing = $pending.Timing
        $timing.Timestamp = $deployStartedUtc + $pending.Elapsed
        $timing.FunctionStartedUtc = $deployStartedUtc + $pending.StartedElapsed
        & $timingScript @timing
    }
    $pendingFunctionTimings.Clear()
    $timingReady = $true
}
catch {
    Write-Warning "Could not initialize deployment timing: $($_.Exception.Message)"
}

## Show if needed
#<#
foreach ($partition in $partitions) {
    Write-Host "Partition $($partition.DriveLetter):"
    Write-Host "   File System: $($partition.FileSystem)"
    Write-Host "   Capacity: $($partition.Size / 1GB) GB"
    Write-Host "   Free Space: $($partition.SizeRemaining / 1GB) GB"
    Write-Host ""
}
#>

## It seems like the Z: drive needs to be access before script exits to presists

$source_dir = "Z:\"
$local_install = "D:\"
Write-host "Source_dir is $source_dir"
Write-host "Needed image is $neededImage"
$source_install = $source_dir + "Images\" + $neededImage
Write-host "Source install is $source_install"
$OS_files = $local_install + $neededImage
$setup = $OS_files + "\setup.exe"
$secret_dir = $local_install + "secrets"
$secret_file = $secret_dir + "\" + $secret_file_name
$source_secrets_pat = $source_dir + "secrets\pat.txt"
$PATsecret_file = $secret_dir + "\pat.txt"
$source_scripts = $source_dir + "scripts\"
$local_scripts = $local_install + "scripts\"
$local_yaml_dir = $local_install + "yaml"
$local_yaml = $local_install + "yaml\pools.yaml"
$unattend = $OS_files + "\autounattend.xml"
$source_app = $source_dir + "applications"
$local_app = $local_install + "applications"


# Resync the local deploy files from the share only when they're actually missing. The
# sentinel for setup-media deploys is setup.exe; baked-WIM deploys require both the WIM and
# its adjacent SHA-256 sidecar.
# D: PERSISTS across (re)deploys when partitioning is skipped, so keying only on setup.exe made
# the WIM path ALWAYS wipe D:\* and recopy the ~6 GB WIM every single deploy. Also require the
# needed WIM to be absent, so a same-image redeploy reuses the cached WIM. (Get-Bootstrap +
# pools.yml are refreshed separately from GitHub, so skipping the resync doesn't stale those;
# on an image change the new WIM name is absent -> resync replaces the old media
# while preserving fleetbench and timing history.)
$needWim = Join-Path $OS_files "$neededImage.wim"
$needWimHash = "$needWim.sha256"
if ((!(Test-Path $setup)) -and ((!(Test-Path $needWim)) -or (!(Test-Path $needWimHash)))) {
    Write-Host "Install files wrong or missing."
    Write-Host "Will resync files."
    if ((Get-ChildItem -Path $local_install -Force).Count -gt 0) {
        Write-Host Wrong install files - REMOVING
        Get-ChildItem -LiteralPath $local_install -Force -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -notin 'fleetbench', 'deployment-timing' } |
            Remove-Item -Recurse -Force -ErrorAction SilentlyContinue
    }

    Mount-ZDrive

    Write-Host "Copying needed files"
    Write-Host "Creating $local_app"
    New-Item -ItemType Directory $local_app  | Out-Null
    Write-Host "Creating $local_yaml_dir"
    New-Item -ItemType Directory $local_yaml_dir  | Out-Null

    Write-host "Copying $source_install to $local_install"
    Write-Timing media_copy_start
    $copyTimer = [Diagnostics.Stopwatch]::StartNew()
    Copy-Item -Path $source_install -Destination $local_install -Recurse -Force
    $copyResult = if ($?) { 'success' } else { 'failed' }
    Write-Timing media_copy_end media_copy_start $copyResult $copyTimer.Elapsed.TotalSeconds
    Write-host "Copying $source_scripts to $local_scripts"
    Copy-Item -Path $source_scripts $local_scripts -Recurse -Force
    Write-host "Copying $source_app\* to $local_app"
    Copy-Item -Path $source_app\* $local_app -Recurse -Force

}
else {
    Write-Host "Local installation image is good. No image resync needed."
    Write-Timing media_cache_hit
}

Remove-PSDrive -Name Z -Scope Global -Force -ErrorAction SilentlyContinue

# Stage the same verified secrets that selected the image before the media was copied.
try {
    if (-not $bootstrapSkipReason) {
        New-Item -ItemType Directory -Path $secret_dir -Force -ErrorAction Stop | Out-Null
        [IO.File]::WriteAllText($secret_file, $deploymentSecrets.Yaml)
        Set-Content -LiteralPath $PATsecret_file -Value $workerImagesPAT -Encoding ASCII -NoNewline -ErrorAction Stop
        $adminPassword = $deploymentSecrets.AdminPassword
    }
}
finally {
    Remove-Variable deploymentSecrets, workerImagesPAT -ErrorAction SilentlyContinue
}

New-Item -ItemType Directory -Path $local_scripts, $local_yaml_dir -Force -ErrorAction Stop | Out-Null
if ($bootstrapSkipReason) {
    Write-Warning "Worker bootstrap skipped. $bootstrapSkipReason"
    if (Test-Path -LiteralPath $secret_dir) {
        Remove-Item -LiteralPath $secret_dir -Recurse -Force -ErrorAction Stop
    }
    Invoke-DownloadWithRetry -Url "$deployAssets/ssh/authorized_keys" -Path (Join-Path $local_scripts 'recovery_authorized_keys') | Out-Null
    Invoke-DownloadWithRetry -Url "$deployAssets/ssh/sshd_config" -Path (Join-Path $local_scripts 'recovery_sshd_config') | Out-Null
    Invoke-DownloadWithRetry -Url 'https://github.com/PowerShell/Win32-OpenSSH/releases/download/v9.8.3.0p2-Preview/OpenSSH-Win64-v9.8.3.0.msi' `
        -Path (Join-Path $local_scripts 'recovery_OpenSSH.msi') | Out-Null
}

# The populated answer file contains the current node name and Administrator password.
# Regenerate it every deployment rather than treating it as part of the persistent image cache.
Invoke-DownloadWithRetry -Url "$deployAssets/base-autounattend.xml" -Path $unattend | Out-Null
$cleanupScript = Join-Path $local_scripts 'Remove-BuildAccess.ps1'
Invoke-DownloadWithRetry -Url "https://raw.githubusercontent.com/mozilla-platform-ops/worker-images/$workerImagesRevision/provisioners/windows/win-hw-wim/scripts/post-install/Remove-BuildAccess.ps1" -Path $cleanupScript | Out-Null
if (-not (Test-Path -LiteralPath $cleanupScript -PathType Leaf)) { throw 'Post-install cleanup script is missing.' }

$DiskNumber = (Get-Partition -DriveLetter C).DiskNumber
$PartitionNumber = (Get-Partition -DriveLetter C).PartitionNumber
$content2 = (Get-Content -Path $unattend -Raw).
    Replace('THIS-IS-A-NAME', $shortname).
    Replace('<DiskID>0</DiskID>', "<DiskID>$DiskNumber</DiskID>").
    Replace('<PartitionID>3</PartitionID>', "<PartitionID>$PartitionNumber</PartitionID>")

$unattendXml = New-Object System.Xml.XmlDocument
$unattendXml.PreserveWhitespace = $true
$unattendXml.LoadXml($content2)
if ((Test-Path -LiteralPath $setup) -and $timingReady) {
    $runSync = $unattendXml.SelectSingleNode("//*[local-name()='settings' and @pass='specialize']//*[local-name()='RunSynchronous']")
    $firstCommand = $runSync.SelectSingleNode("*[local-name()='RunSynchronousCommand'][1]")
    $timingCommand = $firstCommand.CloneNode($true)
    foreach ($order in $runSync.SelectNodes("*[local-name()='RunSynchronousCommand']/*[local-name()='Order']")) {
        $order.InnerText = [string]([int]$order.InnerText + 1)
    }
    $timingCommand.SelectSingleNode("*[local-name()='Order']").InnerText = '1'
    $timingCommand.SelectSingleNode("*[local-name()='Path']").InnerText =
        'powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File D:\deployment-timing\Write-DeploymentTiming.ps1 -Event image_apply_end -Since image_apply_start -Detail setup-specialize'
    [void]$runSync.InsertBefore($timingCommand, $firstCommand)
}
if ($bootstrapSkipReason) {
    # Register the recovery task in specialize so SSH can start after Setup without an automatic logon.
    foreach ($name in 'AutoLogon', 'AdministratorPassword', 'FirstLogonCommands') {
        $node = $unattendXml.SelectSingleNode("//*[local-name()='$name']")
        [void]$node.ParentNode.RemoveChild($node)
    }
    # Recovery has no Administrator autologon. Keep its OOBE-only local account.
    $accounts = $unattendXml.SelectSingleNode("//*[local-name()='UserAccounts']")
    $accounts.InnerXml = @'
<LocalAccounts>
    <LocalAccount wcm:action="add">
        <Name>User</Name><Group>Users</Group>
        <Password><Value>NotARealPassword</Value><PlainText>true</PlainText></Password>
    </LocalAccount>
</LocalAccounts>
'@
    $runSync = $unattendXml.SelectSingleNode("//*[local-name()='settings' and @pass='specialize']//*[local-name()='RunSynchronous']")
    $recoveryCommand = $runSync.SelectSingleNode("*[local-name()='RunSynchronousCommand'][last()]").CloneNode($true)
    $recoveryOrder = $recoveryCommand.SelectSingleNode("*[local-name()='Order']")
    $recoveryOrder.InnerText = [string]([int]$recoveryOrder.InnerText + 1)
    $recoveryCommand.SelectSingleNode("*[local-name()='Path']").InnerText =
        'schtasks.exe /Create /TN ConfigureRecoverySSH /SC ONSTART /RU SYSTEM /DELAY 0001:00 /TR "powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File D:\scripts\Get-Bootstrap.ps1" /F'
    $recoveryCommand.SelectSingleNode("*[local-name()='WillReboot']").InnerText = 'Always'
    [void]$runSync.AppendChild($recoveryCommand)
    # Keep the unattended OOBE account with a unique password nobody needs to know.
    $adminPassword = [guid]::NewGuid().ToString('N') + 'Aa1!'
}
$passwordNodes = $unattendXml.SelectNodes("//*[local-name()='Value' and text()='NotARealPassword']")
if ($passwordNodes.Count -eq 0) { throw 'No Administrator password placeholders found in the unattend template.' }
foreach ($node in $passwordNodes) { $node.InnerText = $adminPassword }
$xmlSettings = New-Object System.Xml.XmlWriterSettings
$xmlSettings.Encoding = New-Object System.Text.UTF8Encoding($false)
$xmlWriter = [System.Xml.XmlWriter]::Create($unattend, $xmlSettings)
try { $unattendXml.Save($xmlWriter) } finally { $xmlWriter.Dispose() }

Update-GetBoot -revision $workerImagesRevision

## Update yaml files with recent changes
Copy-Item -Path pools.yml $local_yaml -Force -ErrorAction Stop

Set-Location -Path $OS_files
Write-Host "Initializing OS installation."

if (Test-Path $setup) {
    if (Get-ChildItem -Path C:\ -Force) {
        Write-Host "Previous installation detected. Formatting OS disk."
        Format-Volume -DriveLetter C -FileSystem NTFS -Force -Confirm:$false -ErrorAction Stop | Out-Null
    }
    ## Standard path: Windows Setup applies sources\install.wim per the unattend.
    $cleanupDestination = Join-Path $OS_files 'sources/$OEM$/$$/Setup/Scripts'
    New-Item -ItemType Directory -Path $cleanupDestination -Force -ErrorAction Stop | Out-Null
    Copy-Item -LiteralPath $cleanupScript -Destination $cleanupDestination -Force -ErrorAction Stop
    Write-Host Running: Start-Process -FilePath $setup -ArgumentList "/unattend:$unattend"
    Write-Host (Get-DeploySendoff)
    Write-Timing image_apply_start -Detail setup
    Start-Process -FilePath $setup -ArgumentList "/unattend:$unattend"
}
else {
    ## RELOPS-2487 baked-WIM path (DISM /Apply-Image). The image folder holds no
    ## setup.exe - just a bare, already-sysprep/generalize'd <name>.wim. Apply it
    ## directly, make the disk bootable with bcdboot, and drop the (already edited)
    ## unattend where a generalized image processes it on first boot
    ## (\Windows\Panther\unattend.xml), using the same launcher as the setup path.
    $wim = Join-Path $OS_files "$neededImage.wim"
    if (-not (Test-Path $wim)) {
        throw "No setup.exe and no baked WIM at '$wim' - nothing to deploy for image '$neededImage'."
    }

    $wimHash = "$wim.sha256"
    if (-not (Test-Path -LiteralPath $wimHash)) {
        throw "SHA-256 sidecar missing for baked WIM: $wimHash"
    }
    $sidecar = Get-Content -LiteralPath $wimHash -Raw
    if ($sidecar -notmatch '^\s*([0-9a-fA-F]{64})(?:\s|$)') {
        throw "Invalid SHA-256 sidecar: $wimHash"
    }
    $expectedHash = $Matches[1]
    $actualHash = (Get-FileHash -LiteralPath $wim -Algorithm SHA256).Hash
    if ($actualHash -ne $expectedHash) {
        throw "SHA-256 mismatch for $wim (expected $expectedHash, got $actualHash)"
    }
    Write-Host "== SHA-256 verified: $actualHash =="

    $winVol = "C:"   # Windows target (primary NTFS; diskpart 'assign letter=C')

    # Clean the Windows volume before applying. DISM /Apply-Image writes into the target AS-IS
    # (it does NOT format), and on a redeploy partitioning is skipped (C:/D: already labeled), so
    # C: would otherwise still hold the PREVIOUS OS and we'd layer the new image over stale files.
    # Quick-format just C: in place - keeps its drive letter (so the skip-partitioning check still
    # passes) and leaves the ESP and the persistent D: (cached WIM) untouched - for a clean apply
    # every deploy. Done AFTER the WIM existence check above so we never wipe C: then find no WIM.
    Write-Host "== Quick-formatting $winVol before apply (clean DISM target) =="
    Format-Volume -DriveLetter C -FileSystem NTFS -Force -Confirm:$false -ErrorAction Stop | Out-Null

    Write-Host "== DISM /Apply-Image '$wim' (index 1) -> $winVol\ =="
    Write-Timing image_apply_start -Detail dism
    $applyTimer = [Diagnostics.Stopwatch]::StartNew()
    dism.exe /Apply-Image /ImageFile:"$wim" /Index:1 /ApplyDir:"$winVol\"
    $applyExitCode = $LASTEXITCODE
    Write-Timing image_apply_end image_apply_start "dism exit=$applyExitCode" $applyTimer.Elapsed.TotalSeconds
    $rebootTimer = [Diagnostics.Stopwatch]::StartNew()
    if ($applyExitCode -ne 0) { throw "DISM /Apply-Image failed rc=$applyExitCode" }

    ## --- Deterministically set the node name in the OFFLINE image registry ---
    ## Do it HERE in WinPE (before the OS ever boots) so the very first boot already comes up
    ## as $shortname - i.e. BEFORE the baked nxlog service starts shipping logs, so every log
    ## line reports the node name from the start. On the DISM-applied generalized image the
    ## specialize-pass <ComputerName> from the unattend was NOT taking effect, so the baked
    ## 'nuc-bake' name persisted and all logs shipped as nuc-bake (verified in SolarWinds).
    ## A post-boot Rename-Computer would need a reboot to go active and would leak nuc-bake-
    ## labelled logs until then; the offline edit avoids that. $shortname = node reverse-DNS
    ## short name (e.g. nuc13-160), the same value substituted into the unattend ComputerName.
    if ($shortname) {
        $sysHive = "$winVol\Windows\System32\config\SYSTEM"
        Write-Host "== Offline-setting ComputerName -> $shortname in $sysHive =="
        reg load "HKLM\OFFSYS" "$sysHive" | Out-Null
        try {
            reg add "HKLM\OFFSYS\ControlSet001\Control\ComputerName\ComputerName"       /v ComputerName  /t REG_SZ /d $shortname /f | Out-Null
            reg add "HKLM\OFFSYS\ControlSet001\Control\ComputerName\ActiveComputerName" /v ComputerName  /t REG_SZ /d $shortname /f | Out-Null
            reg add "HKLM\OFFSYS\ControlSet001\Services\Tcpip\Parameters"               /v Hostname      /t REG_SZ /d $shortname /f | Out-Null
            reg add "HKLM\OFFSYS\ControlSet001\Services\Tcpip\Parameters"               /v "NV Hostname" /t REG_SZ /d $shortname /f | Out-Null
        }
        finally {
            [gc]::Collect(); Start-Sleep -Seconds 1
            reg unload "HKLM\OFFSYS" | Out-Null
        }
        Write-Host "== Offline ComputerName set to $shortname =="
    }
    else {
        Write-Warning "shortname is empty - skipping offline rename; node would keep the baked name."
    }

    ## bcdboot writes the UEFI boot files (\EFI\Microsoft\Boot + BCD) to the EFI System
    ## Partition, and /s can only address it by drive letter. diskpart does 'assign
    ## letter=S' at partition time, but that letter does NOT reliably persist on a GPT
    ## system partition (observed: list volume shows the ESP with no letter -> bcdboot
    ## /s S: fails rc=87). So locate the ESP on the SAME disk as C: and give it a letter
    ## right here. Targeting C:'s disk explicitly means a leftover/stale ESP on another
    ## disk can't be picked. (TODO/disk-clutter: diskpart may not be fully cleaning the
    ## disk - a ~644 MB leftover partition was seen on nuc13-160; see WORKLOG follow-up.)
    $espGuid = '{c12a7328-f81f-11d2-ba4b-00a0c93ec93b}'
    $cDisk = (Get-Partition -DriveLetter C).DiskNumber
    $esp = Get-Partition -DiskNumber $cDisk |
        Where-Object { $_.GptType -eq $espGuid } | Select-Object -First 1
    if (-not $esp) { throw "No EFI System Partition on disk $cDisk - cannot run bcdboot." }
    if ($esp.DriveLetter) {
        $efiVol = "$($esp.DriveLetter):"
    }
    else {
        $espDp = "select disk $cDisk`r`nselect partition $($esp.PartitionNumber)`r`nassign letter=S`r`nexit"
        $espDp | Out-File -FilePath "$env:TEMP\assign_esp.txt" -Encoding ASCII
        Start-Process "diskpart.exe" -ArgumentList "/s $env:TEMP\assign_esp.txt" -Wait
        $efiVol = "S:"
    }
    Write-Host "== ESP = disk $cDisk / partition $($esp.PartitionNumber) -> $efiVol =="

    Write-Host "== bcdboot $winVol\Windows /s $efiVol /f UEFI =="
    bcdboot.exe "$winVol\Windows" /s $efiVol /f UEFI
    if ($LASTEXITCODE -ne 0) { throw "bcdboot failed rc=$LASTEXITCODE" }

    # Stage the answer file for images that process Setup on first boot.
    # Offline cleanup also covers older WIMs that skip those Setup passes.
    $panther = Join-Path "$winVol\" "Windows\Panther"
    New-Item -ItemType Directory -Path $panther -Force | Out-Null
    Copy-Item -Path $unattend -Destination (Join-Path $panther "unattend.xml") -Force -ErrorAction Stop
    Write-Host "== Placed unattend at $panther\unattend.xml =="
    $cleanupDestination = Join-Path "$winVol\" 'Windows/Setup/Scripts'
    New-Item -ItemType Directory -Path $cleanupDestination -Force -ErrorAction Stop | Out-Null
    Copy-Item -LiteralPath $cleanupScript -Destination $cleanupDestination -Force -ErrorAction Stop
    # Older WIMs can boot through their startup task without rerunning Setup.
    & (Join-Path $PSHOME 'powershell.exe') -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $cleanupScript -OfflineWindowsRoot "$winVol\Windows"
    if ($LASTEXITCODE -ne 0) { throw "Offline build access cleanup failed: $LASTEXITCODE" }

    ## --- Re-assert the node name AFTER specialize (RELOPS-2487) ---
    ## The offline rename above is necessary but NOT sufficient: it runs in WinPE, and the
    ## first-boot SPECIALIZE pass runs AFTER it and regenerates a random WIN-xxxxxxxx into
    ## ActiveComputerName (the unattend's <ComputerName> does not take effect on this image).
    ## Observed 2026-08-20 on nuc13-158: ComputerName=NUC13-158 but ActiveComputerName=
    ## WIN-D81J5HC82S0, with Tcpip Hostname/NV Hostname still correct. That mismatch is not
    ## cosmetic - maintainsystem-hw looked the node up under the WIN- name, missed, and
    ## Set-PXE'd into an unbreakable re-image loop, and generic-worker's workerId reads the
    ## same value.
    ##
    ## SetupComplete.cmd is the first hook that runs AFTER specialize/oobeSystem and before
    ## any logon, so it is the earliest point where the name can be made authoritative.
    ## Deliberately NOT a Rename-Computer: that cmdlet compares against the PERSISTENT name,
    ## which is already correct, so it refuses with "the new name is the same as the current
    ## name". Writing ActiveComputerName directly is the only thing that works (verified on
    ## all five canary nodes, 2026-08-20).
    $setupScripts = Join-Path "$winVol\" "Windows\Setup\Scripts"
    New-Item -ItemType Directory -Path $setupScripts -Force | Out-Null

    $nameFixPs1 = @'
# Set-ActiveComputerName.ps1 - re-assert the node name after the specialize pass.
# Reads nothing from the deploy; the authoritative value is the persistent ComputerName
# that OS-deploy.ps1 set offline, so this is safe to run unconditionally on first boot.
$log = 'C:\Windows\Temp\setupcomplete-name.log'
function W([string]$m) { "$([DateTime]::UtcNow.ToString('o')) $m" | Out-File -FilePath $log -Append -Encoding utf8 }

$cnKey  = 'HKLM:\SYSTEM\CurrentControlSet\Control\ComputerName\ComputerName'
$acnKey = 'HKLM:\SYSTEM\CurrentControlSet\Control\ComputerName\ActiveComputerName'
$tcpip  = 'HKLM:\SYSTEM\CurrentControlSet\Services\Tcpip\Parameters'

try {
    $persistent = "$((Get-ItemProperty -Path $cnKey -ErrorAction Stop).ComputerName)".Trim()
    $active     = "$((Get-ItemProperty -Path $acnKey -ErrorAction SilentlyContinue).ComputerName)".Trim()
    W "persistent=$persistent active=$active"

    if (-not $persistent) { W 'persistent ComputerName empty - nothing to assert'; exit 0 }
    if ($active -eq $persistent) { W 'already in sync - no action'; exit 0 }

    New-ItemProperty -Path $acnKey -Name ComputerName   -Value $persistent -PropertyType String -Force | Out-Null
    New-ItemProperty -Path $tcpip  -Name Hostname       -Value $persistent -PropertyType String -Force | Out-Null
    New-ItemProperty -Path $tcpip  -Name 'NV Hostname'  -Value $persistent -PropertyType String -Force | Out-Null
    W "wrote ActiveComputerName/Hostname/NV Hostname = $persistent; restarting"
    Restart-Computer -Force
}
catch {
    W "FAILED: $($_.Exception.Message)"
    exit 1
}
'@

    $setupCompleteCmd = @'
@echo off
REM RELOPS-2487: re-assert the node name after specialize. See Set-ActiveComputerName.ps1.
powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "%~dp0Set-ActiveComputerName.ps1"
exit /b 0
'@

    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText((Join-Path $setupScripts 'Set-ActiveComputerName.ps1'), $nameFixPs1, $utf8NoBom)
    # SetupComplete.cmd must be ANSI/ASCII - cmd.exe will not parse a UTF-8 BOM.
    [System.IO.File]::WriteAllText((Join-Path $setupScripts 'SetupComplete.cmd'), $setupCompleteCmd, [System.Text.Encoding]::ASCII)
    Write-Host "== Placed SetupComplete.cmd + Set-ActiveComputerName.ps1 in $setupScripts =="

    Write-Host "Baked WIM applied. Rebooting into the deployed OS. $(Get-DeploySendoff)"
    Start-Sleep -Seconds 5
    Write-Timing winpe_reboot image_apply_end -DurationSeconds $rebootTimer.Elapsed.TotalSeconds
    wpeutil reboot
}
