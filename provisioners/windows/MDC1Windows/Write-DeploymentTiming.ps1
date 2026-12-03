# WinPE archives the previous timeline so NXLog tails only the active .jsonl.
param(
    [Parameter(Mandatory)][string]$Event,
    [datetimeoffset]$Timestamp = [datetimeoffset]::UtcNow,
    [string]$Since,
    [string]$Detail,
    [guid]$DeploymentId,
    [string]$Node,
    [string]$Pool,
    [string]$Image,
    [guid]$FunctionInvocationId,
    [string]$FunctionName,
    [string]$FunctionScript,
    [datetimeoffset]$FunctionStartedUtc,
    [string]$Directory = 'D:\deployment-timing'
)

$mutex = $null
$ownsMutex = $false
$isFunctionEvent = $Event -in 'function_start', 'function_end'
try {
    if (-not (Test-Path -LiteralPath $Directory -PathType Container)) { return }
    $mutex = [System.Threading.Mutex]::new($false, 'Global\MozillaDeploymentTiming')
    try { $ownsMutex = $mutex.WaitOne(2000) }
    catch [System.Threading.AbandonedMutexException] { $ownsMutex = $true }
    if (-not $ownsMutex) { throw 'Timed out waiting for the deployment timing writer.' }

    if ($Event -eq 'os_deploy_start') {
        $path = Join-Path $Directory "$DeploymentId.jsonl"
        $start = @{ deployment_id = $DeploymentId; node = $Node; pool = $Pool; image = $Image; utc = $Timestamp }
    }
    else {
        $file = Get-ChildItem -LiteralPath $Directory -Filter '*.jsonl' -File -ErrorAction Stop | Select-Object -First 1
        if (-not $file) { return }

        $path = $file.FullName
        $lastLine = Get-Content -LiteralPath $path -Tail 1 -Encoding UTF8 -ErrorAction Stop
        if (-not $lastLine -or $lastLine.StartsWith('{"event":"generic_worker_start",')) { return }
        $firstLine = Get-Content -LiteralPath $path -TotalCount 1 -Encoding UTF8 -ErrorAction Stop
        $start = ConvertFrom-Json -InputObject $firstLine -ErrorAction Stop
        if ($start.event -ne 'os_deploy_start') { return }
        if (-not $isFunctionEvent) {
            $events = @(Get-Content -LiteralPath $path -Encoding UTF8 -ErrorAction Stop |
                Where-Object { -not $_.StartsWith('{"event":"function_') } |
                ForEach-Object { ConvertFrom-Json -InputObject $_ -ErrorAction Stop })
            if ($Event -notin 'fleetbench_start', 'fleetbench_end' -and $Event -in $events.event) { return }
        }
    }

    $elapsed = ($Timestamp - [datetimeoffset]$start.utc).TotalSeconds
    $record = [ordered]@{
        event = $Event
        utc = $Timestamp.UtcDateTime.ToString('o')
        elapsed_seconds = [math]::Round($elapsed, 3)
        deployment_id = $start.deployment_id
        node = $start.node
        pool = $start.pool
        image = $start.image
    }
    if ($isFunctionEvent) {
        $record.invocation_id = $FunctionInvocationId
        $record.function = $FunctionName
        $record.script = $FunctionScript
        $record.started_utc = $FunctionStartedUtc.UtcDateTime.ToString('o')
        $record.start_elapsed_seconds = [math]::Round(($FunctionStartedUtc - [datetimeoffset]$start.utc).TotalSeconds, 3)
        if ($Event -eq 'function_end') {
            $record.duration_seconds = [math]::Round(($Timestamp - $FunctionStartedUtc).TotalSeconds, 3)
        }
    }
    if ($Since) {
        $previous = $events | Where-Object event -eq $Since | Select-Object -Last 1
        if ($previous) {
            $record.since_event = $Since
            $record.duration_seconds = [math]::Round(($Timestamp - [datetimeoffset]$previous.utc).TotalSeconds, 3)
        }
    }
    if ($Detail) { $record.detail = $Detail }

    $line = $record | ConvertTo-Json -Compress
    # UTF-8 without a BOM, including on Windows PowerShell 5.1.
    [IO.File]::AppendAllText($path, $line + [Environment]::NewLine)
}
catch {
    Write-Warning "Could not write deployment timing event '$Event': $($_.Exception.Message)"
}
finally {
    if ($ownsMutex) { $mutex.ReleaseMutex() }
    if ($mutex) { $mutex.Dispose() }
}
