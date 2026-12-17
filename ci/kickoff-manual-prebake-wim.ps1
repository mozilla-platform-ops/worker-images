# Start the detached pre-bake capture task on the build host and relay its state.
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

& "$PSScriptRoot/az-relogin.ps1"
$revision = (git rev-parse HEAD).Trim()
if ($LASTEXITCODE -ne 0 -or $revision -notmatch '^[0-9a-f]{40}$') { throw 'Invalid pipeline revision.' }
if ($env:GITHUB_RUN_ID -notmatch '^[0-9]+$' -or $env:GITHUB_RUN_ATTEMPT -notmatch '^[1-9][0-9]*$') {
    throw 'Invalid workflow run identity.'
}
$buildId = "win11-24h2-manual-prebake-$env:GITHUB_RUN_ID-$env:GITHUB_RUN_ATTEMPT"
$rg = $env:RESOURCE_GROUP
$vm = $env:VM_NAME
$identity = az identity show -g $rg -n id-central-us-hardware-imaging-builder --query clientId -o tsv
if ($LASTEXITCODE -ne 0 -or $identity -notmatch '^[0-9a-f-]{36}$') { throw 'Could not resolve the build identity.' }

function Invoke-HostCommand([string] $Script) {
    $arguments = @('vm', 'run-command', 'invoke', '-g', $rg, '-n', $vm,
        '--command-id', 'RunPowerShellScript', '--scripts', $Script, '--query', 'value[0].message', '-o', 'tsv')
    $output = az @arguments 2>&1
    if ($LASTEXITCODE -ne 0 -and ($output -join "`n") -match 'AADSTS700024|ExpiredAuthenticationToken') {
        # Authentication failed before Azure could run the script.
        & "$PSScriptRoot/az-relogin.ps1"
        $output = az @arguments 2>&1
    }
    if ($LASTEXITCODE -ne 0) { throw "Azure VM Run Command failed: $($output -join "`n")" }
    return ($output -join "`n")
}

$start = @'
$ErrorActionPreference = 'Stop'
$env:Path = [Environment]::GetEnvironmentVariable('Path','Machine')
$repo = 'C:\worker-images'
git init $repo
if ($LASTEXITCODE) { throw 'git init failed' }
git -C $repo fetch --depth=1 https://github.com/mozilla-platform-ops/worker-images.git '@REVISION@'
if ($LASTEXITCODE) { throw 'Pipeline commit fetch failed' }
git -C $repo checkout --detach '@REVISION@'
if ($LASTEXITCODE -or (git -C $repo rev-parse HEAD).Trim() -ne '@REVISION@') { throw 'Pipeline checkout failed' }
$path = Join-Path $repo 'provisioners\windows\win-hw-wim\scripts\manual-prebake.ps1'
$action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File $path -IdentityClientId @IDENTITY@ -BuildId @BUILDID@"
Register-ScheduledTask -TaskName 'manual-prebake-wim' -User 'SYSTEM' -RunLevel Highest -Action $action | Out-Null
Start-ScheduledTask -TaskName 'manual-prebake-wim'
'MANUAL_PREBAKE_STARTED'
'@
$start = $start.Replace('@REVISION@', $revision).Replace('@IDENTITY@', $identity).Replace('@BUILDID@', $buildId)
if ((Invoke-HostCommand $start) -notmatch '(?m)^MANUAL_PREBAKE_STARTED\s*$') {
    throw 'Could not start the manual pre-bake task.'
}

$hostJson = az vm show -d -g $rg -n $vm --query '{ip:publicIps,id:id}' -o json
if ($LASTEXITCODE -ne 0) { throw 'Could not look up the build host.' }
$buildHost = $hostJson | ConvertFrom-Json
if (-not $buildHost.ip -or -not $buildHost.id) { throw 'Could not resolve the build host RDP address or resource ID.' }
$instructions = @"
RDP to $($buildHost.ip) as nucadmin using the temporary operator password.
When the job says WAITING_FOR_OPERATOR, open F:\manual-prebake\console.txt on the build host for VMConnect instructions, guest credentials, and the capture trigger.
The workflow uploads resources/WIMs/$buildId.wim and its checksum before booting the validation VM.
"@
# The same instructions appear while the step is running and in the final summary.
$instructions | Write-Host
$instructions >> $env:GITHUB_STEP_SUMMARY

$probe = @'
$ErrorActionPreference = 'Stop'
$path = 'F:\manual-prebake\status.txt'
$task = Get-ScheduledTask -TaskName 'manual-prebake-wim'
if (Test-Path -LiteralPath 'F:\manual-prebake\candidate-published') { 'PREBAKE_CANDIDATE_UPLOADED' }
if (Test-Path -LiteralPath $path) {
    $state = (Get-Content -LiteralPath $path -Raw).Trim()
    if ($state -match '^(PREPARING|WAITING_FOR_OPERATOR|GENERALIZING|CAPTURING|VERIFYING|PUBLISHING|FAILED|VALIDATED|REVERTED)') {
        "PREBAKE_STATE=$state"
        if ($state -match '^(FAILED|VALIDATED|REVERTED)') { return }
    }
}
if ($task.State -ne 'Running') {
    $result = (Get-ScheduledTaskInfo -InputObject $task).LastTaskResult
    if ($result -ne 267009) { "PREBAKE_STOPPED=$result" }
}
'@
$deadline = (Get-Date).AddMinutes(225)
# GitHub's OIDC assertion expires after five minutes, even when Azure caches an access token.
$refresh = (Get-Date).AddMinutes(3)
$previous = ''
$publishedPhase = ''
$reportedCandidate = $false
while ((Get-Date) -lt $deadline) {
    if ((Get-Date) -ge $refresh) {
        & "$PSScriptRoot/az-relogin.ps1"
        $refresh = (Get-Date).AddMinutes(3)
    }
    $output = Invoke-HostCommand $probe
    if (-not $reportedCandidate -and $output -match '(?m)^PREBAKE_CANDIDATE_UPLOADED\s*$') {
        $artifact = "Available for troubleshooting: resources/WIMs/$buildId.wim and its SHA-256 sidecar."
        $artifact | Write-Host
        $artifact >> $env:GITHUB_STEP_SUMMARY
        $reportedCandidate = $true
    }
    if ($output -match '(?m)^PREBAKE_STATE=(.+)$') {
        $state = $Matches[1].Trim()
        if ($state -ne $previous) {
            Write-Host $state
            $previous = $state
        }
        $phase = ($state -split ' ', 2)[0]
        if ($phase -ne $publishedPhase) {
            # Publish only the phase so operators can read it without invoking Run Command.
            az tag update --resource-id $buildHost.id --operation Merge --tags "manual-prebake-state=$phase" --output none
            if ($LASTEXITCODE -eq 0) { $publishedPhase = $phase }
            else { Write-Warning 'Could not publish the pre-bake phase to the build host tag.' }
        }
        if ($state -match '^(VALIDATED|REVERTED) (\{.+\})$') {
            $outcome = $Matches[1]
            $result = $Matches[2] | ConvertFrom-Json
            '### Defender status on the fresh VM' >> $env:GITHUB_STEP_SUMMARY
            "- **Pipeline revision** $revision" >> $env:GITHUB_STEP_SUMMARY
            '| Check | Tamper Protection | Real-time protection | On-access protection |' >> $env:GITHUB_STEP_SUMMARY
            '| --- | --- | --- | --- |' >> $env:GITHUB_STEP_SUMMARY
            foreach ($check in 'afterOobe', 'afterReboot') {
                $status = $result.$check
                "| $check | $($status.IsTamperProtected) | $($status.RealTimeProtectionEnabled) | $($status.OnAccessProtectionEnabled) |" >> $env:GITHUB_STEP_SUMMARY
            }
            if ($outcome -eq 'REVERTED') {
                $failure = 'Validation failed: Tamper Protection turned back on. The captured WIM remains available for troubleshooting.'
                $failure >> $env:GITHUB_STEP_SUMMARY
                throw $failure
            }
            'Validation passed after Windows setup and reboot.' >> $env:GITHUB_STEP_SUMMARY
            return
        }
        if ($state -like 'FAILED*') {
            $state >> $env:GITHUB_STEP_SUMMARY
            throw $state
        }
    }
    if ($output -match '(?m)^PREBAKE_STOPPED=(.+)$') { throw "Capture task stopped before validation ended (task result $($Matches[1]))." }
    Start-Sleep -Seconds 30
}
throw 'Timed out waiting for capture and validation.'
