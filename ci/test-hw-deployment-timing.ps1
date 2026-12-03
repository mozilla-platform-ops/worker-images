$ErrorActionPreference = 'Stop'
$deployRoot = Join-Path (Split-Path -Parent $PSScriptRoot) 'provisioners/windows/MDC1Windows'
$writer = Join-Path $deployRoot 'Write-DeploymentTiming.ps1'
foreach ($script in 'OS-deploy.ps1', 'Get-Bootstrap.ps1', 'bootstrap.ps1', 'Write-DeploymentTiming.ps1') {
    $errors = $null
    [void][System.Management.Automation.Language.Parser]::ParseFile(
        (Join-Path $deployRoot $script), [ref]$null, [ref]$errors)
    if ($errors.Count) { throw ($errors | Out-String) }
}

$dir = New-Item -ItemType Directory -Path (Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid()))
try {
    $directory = $dir.FullName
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
        & $writer -Directory $directory -Event worker_runner_start -Timestamp $deployStart.AddSeconds(1330) -Since bootstrap_end
        & $writer -Directory $directory -Event generic_worker_start -Timestamp $deployStart.AddSeconds(1331.25).ToOffset([timespan]::FromHours(-8)) -Since worker_runner_start
        & $writer -Directory $directory -Event worker_runner_start -Timestamp $deployStart.AddSeconds(2000)

        $rows = @(Get-Content -LiteralPath $path | ForEach-Object { ConvertFrom-Json -InputObject $_ })
        if ($rows[0].elapsed_seconds -ne 0 -or $rows[-1].event -ne 'generic_worker_start') { throw 'Wrong first total or final event.' }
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
        if ($rows[-1].duration_seconds -ne 1.25 -or $rows[-1].elapsed_seconds -ne 1331.25) { throw 'Wrong Generic Worker startup timing.' }
        $copy = $rows | Where-Object event -eq media_copy_end
        $benchmark = $rows | Where-Object event -eq fleetbench_end | Select-Object -Last 1
        if ($cacheHit -and ($copy -or $benchmark)) { throw 'Skipped steps left events in the new deployment.' }
        if (-not $cacheHit -and ($copy.duration_seconds -ne 60 -or $benchmark.duration_seconds -ne 900)) { throw 'Wrong optional step duration.' }
        Rename-Item -LiteralPath $path -NewName "$id.jsonl.archived"
    }

    Set-Content -LiteralPath (Join-Path $directory 'invalid.jsonl') -Value 'invalid json'
    & $writer -Directory $directory -Event bootstrap_start 3>$null
    if ((Get-Content -LiteralPath (Join-Path $directory 'invalid.jsonl')) -ne 'invalid json') { throw 'Invalid timing data was overwritten.' }
}
finally { Remove-Item -LiteralPath $dir.FullName -Recurse -Force }
'Hardware deployment timing checks passed.'
