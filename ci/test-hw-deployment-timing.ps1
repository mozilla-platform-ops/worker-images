$ErrorActionPreference = 'Stop'
$deployRoot = Join-Path (Split-Path -Parent $PSScriptRoot) 'provisioners/windows/MDC1Windows'
$writer = Join-Path $deployRoot 'Write-DeploymentTiming.ps1'
foreach ($script in 'OS-deploy.ps1', 'Get-Bootstrap.ps1', 'bootstrap.ps1', 'Write-DeploymentTiming.ps1', 'Get-DeploymentUtc.ps1', 'Run-Smoke.ps1', 'WorkerStartup.Tests.ps1', 'WorkerConfiguration.Tests.ps1', 'HardwareReadiness.Tests.ps1') {
    $errors = $null
    [void][System.Management.Automation.Language.Parser]::ParseFile(
        (Join-Path $deployRoot $script), [ref]$null, [ref]$errors)
    if ($errors.Count) { throw ($errors | Out-String) }
}

& {
    $bootstrapAst = [System.Management.Automation.Language.Parser]::ParseFile(
        (Join-Path $deployRoot 'bootstrap.ps1'), [ref]$null, [ref]$null)
    $complete = $bootstrapAst.Find({
        param($node)
        $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Complete-RoninBootstrap'
    }, $false)
    . ([scriptblock]::Create($complete.Extent.Text))
    $startupCheck = $bootstrapAst.Find({
        param($node)
        $node -is [System.Management.Automation.Language.AssignmentStatementAst] -and
            $node.Left.Extent.Text -eq '$hardwareStartup'
    }, $true)
    $checkStartup = [scriptblock]::Create($startupCheck.Extent.Text + "`n" + '$hardwareStartup')
    function Test-Path { param($LiteralPath, $PathType) $hasEarlyManifest }

    function Get-ScheduledTask {
        param($TaskPath, $TaskName)
        $state = if ($TaskName -eq 'maintain_system') { $maintenanceState } else { 'Ready' }
        [pscustomobject]@{ TaskName = $TaskName; State = $state; Settings = @{ AllowDemandStart = $true } }
    }
    function Start-ScheduledTask {
        param($InputObject)
        if ($failDispatch) { throw 'Scheduler failed' }
        $calls.Add($InputObject.TaskName)
    }
    function Set-ItemProperty { param($LiteralPath, $Name, $Value) $calls.Add("${Name}=$Value") }
    function Get-CimInstance { param($ClassName) [pscustomobject]@{ LastBootUpTime = $bootTime } }
    function Remove-ProvisioningSecrets { $calls.Add('cleanup') }
    function Invoke-DeploymentSmoke { $calls.Add('pester') }
    function Write-BootstrapTiming { $calls.Add($args[0]) }
    function Write-Log {}
    function Start-Sleep { param($Seconds) $calls.Add("sleep=$Seconds") }
    function Restart-Computer { param([switch]$Confirm, [switch]$Force) $calls.Add('reboot') }

    $earlyManifest = 'provisioners\windows\early_observability.pp'
    $hasEarlyManifest = $true
    $ronnin_key = 'fixture'
    $bootstrapTimer = [Diagnostics.Stopwatch]::StartNew()
    $bootTime = [datetime]::UtcNow
    $calls = [Collections.Generic.List[string]]::new()
    $maintenanceState = 'Ready'
    $failDispatch = $false
    $expected = "first_worker_boot=$($bootTime.ToFileTimeUtc()),last_run_exit=2,cleanup,bootstrap_end,pester,bootstrap_stage=complete,maintain_system,maintenance_task_dispatched"
    foreach ($suffix in '', '-ref', '-ref-alpha', '-relops1213', '-perf-debug', '-alpha') {
        $worker_pool_id = "win11-64-24h2-hw$suffix"
        $calls.Clear()
        Complete-RoninBootstrap -PuppetExitCode 2 -StartMaintenance:(& $checkStartup)
        if (($calls -join ',') -ne $expected) {
            throw "Incorrect bootstrap handoff for ${worker_pool_id}: $calls"
        }
    }

    $calls.Clear()
    $failDispatch = $true
    Complete-RoninBootstrap -PuppetExitCode 0 -StartMaintenance:(& $checkStartup)
    if (($calls | Select-Object -Last 2) -join ',' -ne 'maintenance_task_dispatch_failed,reboot') {
        throw "Failed task launch should fall back to the boot trigger: $calls"
    }

    $calls.Clear()
    $maintenanceState = 'Disabled'
    $failure = $null
    try { Complete-RoninBootstrap -PuppetExitCode 2 -StartMaintenance:(& $checkStartup) }
    catch { $failure = $_ }
    if ($failure.Exception.Message -notmatch 'maintain_system.*unavailable' -or $calls.Count) {
        throw 'An unavailable maintenance task must fail before cleanup and completion.'
    }

    $worker_pool_id = 'win11-26h2-a11y'
    if (& $checkStartup) {
        throw 'The standalone accessibility pool should skip hardware startup.'
    }
    $worker_pool_id = 'win11-64-24h2-hw'
    $hasEarlyManifest = $false
    $calls.Clear()
    Complete-RoninBootstrap -PuppetExitCode 0 -StartMaintenance:(& $checkStartup)
    if (($calls -join ',') -ne 'last_run_exit=0,cleanup,sleep=120,bootstrap_end,pester,bootstrap_stage=complete,reboot') {
        throw "An older Ronin pin should keep the reboot path: $calls"
    }
}

& {
    $ast = [System.Management.Automation.Language.Parser]::ParseFile(
        (Join-Path $deployRoot 'bootstrap.ps1'), [ref]$null, [ref]$null)
    $smoke = $ast.Find({
        param($node)
        $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Invoke-DeploymentSmoke'
    }, $false)
    . ([scriptblock]::Create($smoke.Extent.Text))

    $worker_pool_id = 'win11-64-24h2-hw'
    $worker_images_revision = 'a' * 40
    $src_Branch = 'relops-2699-alpha-gw-from-master'
    $hash = 'b' * 40
    $downloads = [Collections.Generic.List[string]]::new()
    $reports = [Collections.Generic.List[string]]::new()
    $pool = @{ name = $worker_pool_id; nodes = @('nuc13-071'); node_options = @{} }
    $inventory = @{ pools = @($pool); pester_suites = @{ 'smoke-win11-64-24h2-hw' = @('WorkerConfiguration.Tests.ps1') } }

    function Get-ChildItem { [pscustomobject]@{ FullName = 'timeline.jsonl' } }
    function Get-Content {
        param($LiteralPath, $TotalCount, $Encoding, [switch]$Raw, $ErrorAction)
        if ($LiteralPath -eq 'timeline.jsonl') {
            '{"deployment_id":"fc1de714-25b0-4ff0-b18c-5d6bf4c87a13","node":"nuc13-071"}'
        }
    }
    function ConvertFrom-Yaml { $inventory }
    function Join-Path($Path, $ChildPath) {
        if ($ChildPath -eq 'junit.xml') { return $junitFile }
        "$Path/$ChildPath"
    }
    function Protect-PrivilegedDirectory {}
    function Test-Path { $false }
    function Write-BootstrapTiming {}
    function Write-Warning {}
    function Set-Content {
        param($LiteralPath, $Value, $Encoding, $ErrorAction)
        if ($LiteralPath -like '*/result.json') { $reports.Add($Value) }
    }
    function Invoke-WebRequest {
        param($Uri, $OutFile, [switch]$UseBasicParsing, $TimeoutSec, $ErrorAction)
        $downloads.Add(($Uri -split '/')[-1])
    }
    function Start-Process {
        param($FilePath, $ArgumentList, $WorkingDirectory, [switch]$PassThru, $ErrorAction)
        $process = [pscustomobject]@{ ExitCode = 0 }
        $process | Add-Member -MemberType ScriptMethod -Name WaitForExit -Value { $true }
        $process
    }

    Invoke-DeploymentSmoke
    if ($downloads.Count) { throw 'A node without a suite must not run Pester.' }

    $pool.node_options['nuc13-071'] = 'smoke-win11-64-24h2-hw'
    $junitFile = [IO.Path]::GetTempFileName()
    try {
        $junit = '<testsuite><testcase name="fixture"/></testsuite>'
        [IO.File]::WriteAllText($junitFile, $junit)
        Invoke-DeploymentSmoke
        if (($downloads -join ',') -cne 'Run-Smoke.ps1,WorkerConfiguration.Tests.ps1') {
            throw "Unexpected smoke suite downloads: $downloads"
        }
        $result = $reports[0] | ConvertFrom-Json
        if ($result.status -ne 'passed' -or $result.junit -isnot [string] -or $result.junit -cne $junit) {
            throw 'The collector must receive plain JUnit text in the JSON report.'
        }
        if ($result.ronin_branch -cne $src_Branch -or $result.ronin -cne $hash) {
            throw 'The collector must receive the configured Ronin branch and hash.'
        }
    }
    finally { [IO.File]::Delete($junitFile) }

    $downloads.Clear()
    $inventory.pester_suites['smoke-win11-64-24h2-hw'] = @('../Other.Tests.ps1')
    Invoke-DeploymentSmoke
    if ($downloads.Count) { throw 'A test path outside the deployment directory must be rejected.' }
}

$deployAst = [System.Management.Automation.Language.Parser]::ParseFile(
    (Join-Path $deployRoot 'OS-deploy.ps1'), [ref]$null, [ref]$null)
$retention = $deployAst.Find({
    param($node)
    $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Move-DeploymentTimingHistory'
}, $false)
. ([scriptblock]::Create($retention.Extent.Text))

$dir = New-Item -ItemType Directory -Path (Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid()))
try {
    $directory = $dir.FullName
    $launcherAst = [System.Management.Automation.Language.Parser]::ParseFile(
        (Join-Path $deployRoot 'Get-Bootstrap.ps1'), [ref]$null, [ref]$null)
    $saveStart = $launcherAst.Find({
        param($node)
        $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Save-DeploymentBootstrapStart'
    }, $false)
    . ([scriptblock]::Create($saveStart.Extent.Text))
    $timingScript = Join-Path $directory 'broken-writer.ps1'
    Set-Content -LiteralPath $timingScript -Value '@{'
    $timingWarnings = @(Save-DeploymentBootstrapStart ([datetimeoffset]::UtcNow) 3>&1)
    if ($timingWarnings.Count -ne 1 -or $timingWarnings[0].ToString() -notmatch 'Could not record bootstrap launcher timing') {
        throw 'A broken optional timing writer should produce a warning and allow bootstrap to continue.'
    }
    Remove-Item -LiteralPath $timingScript

    $history = (New-Item -ItemType Directory -Path (Join-Path $directory 'history')).FullName
    $reference = [datetimeoffset]'2026-12-02T21:00:00Z'
    $recent = "$([guid]::NewGuid()).jsonl"
    $old = "$([guid]::NewGuid()).jsonl.archived"
    $sidecar = "$([guid]::NewGuid()).jsonl.windows-clock"
    foreach ($name in $recent, $old, $sidecar, 'Write-DeploymentTiming.ps1') {
        Set-Content -LiteralPath (Join-Path $history $name) -Value 'test'
    }
    (Get-Item -LiteralPath (Join-Path $history $old)).LastWriteTimeUtc = $reference.AddDays(-31).UtcDateTime
    (Get-Item -LiteralPath (Join-Path $history $recent)).LastWriteTimeUtc = $reference.AddDays(-30).UtcDateTime
    Move-DeploymentTimingHistory -Directory $history
    $archive = Join-Path $history 'back'
    foreach ($name in $recent, $old, $sidecar) {
        if ((Test-Path -LiteralPath (Join-Path $history $name)) -or -not (Test-Path -LiteralPath (Join-Path $archive $name))) {
            throw "Timing history was not moved to back: $name"
        }
    }
    Move-DeploymentTimingHistory -Directory $history -ReferenceUtc $reference
    if ((Test-Path -LiteralPath (Join-Path $archive $old)) -or
        -not (Test-Path -LiteralPath (Join-Path $archive $recent)) -or
        -not (Test-Path -LiteralPath (Join-Path $history 'Write-DeploymentTiming.ps1'))) {
        throw 'Timing retention removed the wrong files.'
    }
    Remove-Item -LiteralPath $history -Recurse -Force

    $deployStart = [datetimeoffset]'2026-12-02T21:00:00Z'
    & $writer -Directory $directory -Event bootstrap_start
    if (Get-ChildItem -LiteralPath $directory) { throw 'A legacy install must not create a timeline.' }

    foreach ($cacheHit in $false, $true) {
        $id = [guid]::NewGuid()
        $path = Join-Path $directory "$id.jsonl"
        & $writer -Directory $directory -Event os_deploy_start -Timestamp $deployStart -DeploymentId $id -Node 'nuc13-123' -Pool 'win11-64-24h2-hw' -Image 'test-wim'
        if ($cacheHit) {
            & $writer -Directory $directory -Event media_cache_hit -Timestamp $deployStart.AddSeconds(4)
        }
        else {
            & $writer -Directory $directory -Event media_copy_start -Timestamp $deployStart.AddSeconds(4)
            & $writer -Directory $directory -Event media_copy_end -Timestamp $deployStart.AddSeconds(64) -Since media_copy_start
        }
        $firstCall = [guid]::NewGuid()
        $secondCall = [guid]::NewGuid()
        $firstFunction = @{ Directory = $directory; FunctionInvocationId = $firstCall; FunctionStartedUtc = $deployStart.AddSeconds(69); FunctionName = 'Mount-ZDrive'; FunctionScript = 'OS-deploy.ps1' }
        $secondFunction = @{ Directory = $directory; FunctionInvocationId = $secondCall; FunctionStartedUtc = $deployStart.AddSeconds(73); FunctionName = 'Mount-ZDrive'; FunctionScript = 'OS-deploy.ps1' }
        & $writer @firstFunction -Event function_start -Timestamp $firstFunction.FunctionStartedUtc
        & $writer @firstFunction -Event function_end -Timestamp $deployStart.AddSeconds(71)
        & $writer @secondFunction -Event function_start -Timestamp $secondFunction.FunctionStartedUtc
        & $writer @secondFunction -Event function_end -Timestamp $deployStart.AddSeconds(76)
        & $writer -Directory $directory -Event image_apply_start -Timestamp $deployStart.AddSeconds(80) -Detail dism
        & $writer -Directory $directory -Event image_apply_end -Timestamp $deployStart.AddSeconds(150) -Since image_apply_start -Detail 'dism exit=0'
        & $writer -Directory $directory -Event bootstrap_start -Timestamp $deployStart.AddSeconds(210)
        & $writer -Directory $directory -Event bootstrap_start -Timestamp $deployStart.AddSeconds(230)
        & $writer -Directory $directory -Event bootstrap_end -Timestamp $deployStart.AddSeconds(290) -Since bootstrap_start
        if (-not $cacheHit) {
            & $writer -Directory $directory -Event fleetbench_start -Timestamp $deployStart.AddSeconds(390)
            & $writer -Directory $directory -Event fleetbench_end -Timestamp $deployStart.AddSeconds(399) -Since fleetbench_start -Detail 'exit=1'
            & $writer -Directory $directory -Event fleetbench_start -Timestamp $deployStart.AddSeconds(400)
            & $writer -Directory $directory -Event fleetbench_end -Timestamp $deployStart.AddSeconds(1300) -Since fleetbench_start -Detail 'exit=0'
        }
        & $writer -Directory $directory -Event worker_runner_start -Timestamp $deployStart.AddSeconds(1330.25).ToOffset([timespan]::FromHours(-8)) -Since bootstrap_end
        & $writer -Directory $directory -Event generic_worker_start -Timestamp $deployStart.AddSeconds(1331.25) -Since worker_runner_start
        & $writer @firstFunction -Event function_end -Timestamp $deployStart.AddSeconds(1332)
        & $writer -Directory $directory -Event worker_runner_start -Timestamp $deployStart.AddSeconds(2000)

        $rows = @(Get-Content -LiteralPath $path | ForEach-Object { ConvertFrom-Json -InputObject $_ })
        if ($rows[0].elapsed_seconds -ne 0 -or $rows[-1].event -ne 'worker_runner_start' -or
            @($rows | Where-Object event -eq worker_runner_start).Count -ne 1) { throw 'Timing must end with the first worker-runner start.' }
        foreach ($row in $rows) {
            $expectedTotal = ([datetimeoffset]$row.utc - $deployStart).TotalSeconds
            if ($row.elapsed_seconds -ne $expectedTotal -or $row.deployment_id -ne $id.ToString()) { throw "Incorrect total or ID for $($row.event)." }
        }
        $callStarts = @($rows | Where-Object event -eq function_start)
        $callEnds = @($rows | Where-Object event -eq function_end)
        if ($callStarts.Count -ne 2 -or $callEnds.Count -ne 2 -or
            $callStarts[0].invocation_id -ne $firstCall.ToString() -or $callEnds[0].invocation_id -ne $firstCall.ToString() -or
            $callStarts[1].invocation_id -ne $secondCall.ToString() -or $callEnds[1].invocation_id -ne $secondCall.ToString() -or
            $callEnds[0].function -ne 'Mount-ZDrive' -or $callEnds[0].script -ne 'OS-deploy.ps1' -or
            [datetimeoffset]$callEnds[0].started_utc -ne $deployStart.AddSeconds(69) -or $callEnds[0].start_elapsed_seconds -ne 69 -or
            $callEnds[0].duration_seconds -ne 2 -or $callEnds[1].duration_seconds -ne 3) {
            throw 'Incorrect function call timing or repeated calls were discarded.'
        }
        if (@($rows | Where-Object event -eq bootstrap_start).Count -ne 1) { throw 'A retry duplicated bootstrap start.' }
        if (($rows | Where-Object event -eq bootstrap_end).duration_seconds -ne 80) { throw 'Wrong bootstrap duration.' }
        if (($rows | Where-Object event -eq image_apply_end).duration_seconds -ne 70) { throw 'Wrong image apply duration.' }
        if ($rows[-1].elapsed_display -ne '22m 10.25s' -or $rows[-1].duration_display -ne '17m 20.25s') {
            throw 'Timing displays should show minutes and seconds without losing fractional seconds.'
        }
        if ($rows[-1].duration_seconds -ne 1040.25 -or $rows[-1].elapsed_seconds -ne 1330.25) { throw 'Wrong worker-runner startup timing.' }
        $copy = $rows | Where-Object event -eq media_copy_end
        $benchmark = $rows | Where-Object event -eq fleetbench_end | Select-Object -Last 1
        if ($cacheHit -and ($copy -or $benchmark)) { throw 'Skipped steps left events in the new deployment.' }
        if (-not $cacheHit -and ($copy.duration_seconds -ne 60 -or $benchmark.duration_seconds -ne 900)) { throw 'Wrong optional step duration.' }
        Rename-Item -LiteralPath $path -NewName "$id.jsonl.archived"
    }

    $clockScript = Join-Path $directory 'Get-DeploymentUtc.ps1'
    foreach ($clock in 'invalid_at_bootstrap', 'valid', 'drift_after_bootstrap') {
        $windowsClockVerified = $clock -ne 'invalid_at_bootstrap'
        $clockStub = if ($clock -eq 'drift_after_bootstrap') { '[datetimeoffset]::UtcNow.AddHours(-1)' } else { '[datetimeoffset]::UtcNow' }
        Set-Content -LiteralPath $clockScript -Value $clockStub
        $id = [guid]::NewGuid()
        $path = Join-Path $directory "$id.jsonl"
        & $writer -Directory $directory -Event os_deploy_start -Timestamp $deployStart -DeploymentId $id -ClockPhase winpe -ClockVerified $true
        & $writer -Directory $directory -Event winpe_reboot -Timestamp $deployStart.AddSeconds(90) -ClockPhase winpe
        $windowsStart = if ($windowsClockVerified) { $deployStart.AddSeconds(120) } else { $deployStart.AddHours(8) }
        & $writer -Directory $directory -Event bootstrap_launcher_start -Timestamp $windowsStart -ClockVerified $windowsClockVerified
        & $writer -Directory $directory -Event bootstrap_end -Timestamp $windowsStart.AddSeconds(10) -Since bootstrap_launcher_start -DurationSeconds 6
        $last = Get-Content -LiteralPath $path -Tail 1 | ConvertFrom-Json
        if ($last.duration_seconds -ne 6) { throw 'The measured duration was replaced by wall time.' }
        if ($windowsClockVerified -and ($last.elapsed_seconds -ne 130 -or $last.clock_status -ne 'valid')) { throw 'Verified cross-boot total is incorrect.' }
        if (-not $windowsClockVerified -and ($null -ne $last.elapsed_seconds -or $last.clock_status -ne 'unverified')) { throw 'A skewed Windows clock emitted a cross-boot total.' }
        & $writer -Directory $directory -Event worker_runner_start -Timestamp $windowsStart.AddSeconds(15) -Since bootstrap_end
        $last = Get-Content -LiteralPath $path -Tail 1 | ConvertFrom-Json
        if ($clock -eq 'valid' -and ($last.elapsed_seconds -ne 135 -or $last.clock_status -ne 'valid')) {
            throw 'The final worker-runner total is incorrect.'
        }
        if ($clock -ne 'valid' -and ($null -ne $last.elapsed_seconds -or $last.clock_status -ne 'unverified')) {
            throw 'The final worker-runner total accepted an unverified clock.'
        }
        Rename-Item -LiteralPath $path -NewName "$id.jsonl.archived"
    }

    Set-Content -LiteralPath (Join-Path $directory 'invalid.jsonl') -Value 'invalid json'
    & $writer -Directory $directory -Event bootstrap_start 3>$null
    if ((Get-Content -LiteralPath (Join-Path $directory 'invalid.jsonl')) -ne 'invalid json') { throw 'Invalid timing data was overwritten.' }
}
finally { Remove-Item -LiteralPath $dir.FullName -Recurse -Force }
'Hardware deployment timing checks passed.'
