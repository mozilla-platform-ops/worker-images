# WinPE archives the previous timeline so NXLog tails only the active .jsonl.
param(
    [Parameter(Mandatory)][string]$Event,
    [datetimeoffset]$Timestamp = [datetimeoffset]::UtcNow,
    [string]$Since,
    [string]$Detail,
    [ValidateSet('winpe', 'windows')][string]$ClockPhase = 'windows',
    [Nullable[bool]]$ClockVerified,
    [Nullable[double]]$DurationSeconds,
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

function Format-DeploymentDuration {
    param([double]$Seconds)

    $minutes = [math]::Floor($Seconds / 60)
    [string]::Format([Globalization.CultureInfo]::InvariantCulture,
        '{0}m {1:00.###}s', $minutes, ($Seconds - 60 * $minutes))
}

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
        $start = @{ deployment_id = $DeploymentId; node = $Node; pool = $Pool; image = $Image; utc = $Timestamp; clock_verified = $ClockVerified }
    }
    else {
        if ($Event -eq 'generic_worker_start') { return }
        $file = Get-ChildItem -LiteralPath $Directory -Filter '*.jsonl' -File -ErrorAction Stop | Select-Object -First 1
        if (-not $file) { return }

        $path = $file.FullName
        $lastLine = Get-Content -LiteralPath $path -Tail 1 -Encoding UTF8 -ErrorAction Stop
        if (-not $lastLine -or $lastLine -match '^\{"event":"(?:worker_runner_start|generic_worker_start)",') { return }
        $firstLine = Get-Content -LiteralPath $path -TotalCount 1 -Encoding UTF8 -ErrorAction Stop
        $start = ConvertFrom-Json -InputObject $firstLine -ErrorAction Stop
        if ($start.event -ne 'os_deploy_start') { return }
        if ($Event -eq 'bootstrap_launcher_start' -and $null -ne $ClockVerified) {
            [IO.File]::WriteAllText("$path.windows-clock", [string]$ClockVerified)
        }
        if (-not $isFunctionEvent) {
            $events = @(Get-Content -LiteralPath $path -Encoding UTF8 -ErrorAction Stop |
                Where-Object { -not $_.StartsWith('{"event":"function_') } |
                ForEach-Object { ConvertFrom-Json -InputObject $_ -ErrorAction Stop })
            if ($Event -notin 'fleetbench_start', 'fleetbench_end' -and $Event -in $events.event) { return }
        }
    }

    if ($Event -eq 'worker_runner_start' -and $start.clock_verified -eq $true) {
        $clockScript = Join-Path $Directory 'Get-DeploymentUtc.ps1'
        $reference = if (Test-Path -LiteralPath $clockScript -PathType Leaf) { & $clockScript }
        if (-not $reference -or [math]::Abs(([datetimeoffset]::UtcNow - $reference).TotalSeconds) -gt 5) {
            [IO.File]::WriteAllText("$path.windows-clock", 'False')
        }
    }

    $elapsed = ($Timestamp - [datetimeoffset]$start.utc).TotalSeconds
    $trusted = $elapsed -ge 0 -and $start.clock_verified -ne $false
    if ($trusted -and $start.clock_verified -eq $true -and $ClockPhase -eq 'windows') {
        $clockPath = "$path.windows-clock"
        $trusted = [IO.File]::Exists($clockPath) -and [IO.File]::ReadAllText($clockPath) -eq 'True'
    }
    $recordedElapsed = $null
    if ($trusted -or $Event -eq 'os_deploy_start') { $recordedElapsed = [math]::Round($elapsed, 3) }
    $clockStatus = if ($trusted) { 'valid' } else { 'unverified' }
    $record = [ordered]@{
        event = $Event
        utc = $Timestamp.UtcDateTime.ToString('o')
        elapsed_seconds = $recordedElapsed
        clock_status = $clockStatus
        deployment_id = $start.deployment_id
        node = $start.node
        pool = $start.pool
        image = $start.image
    }
    if ($Event -eq 'os_deploy_start') { $record.clock_verified = $ClockVerified }
    if ($null -ne $DurationSeconds -and $DurationSeconds -ge 0) {
        $record.duration_seconds = [math]::Round($DurationSeconds, 3)
    }
    if ($isFunctionEvent) {
        $record.invocation_id = $FunctionInvocationId
        $record.function = $FunctionName
        $record.script = $FunctionScript
        $record.started_utc = $FunctionStartedUtc.UtcDateTime.ToString('o')
        $startedElapsed = ($FunctionStartedUtc - [datetimeoffset]$start.utc).TotalSeconds
        if ($trusted -and $startedElapsed -ge 0) { $record.start_elapsed_seconds = [math]::Round($startedElapsed, 3) }
        if ($Event -eq 'function_end' -and $null -eq $DurationSeconds -and $Timestamp -ge $FunctionStartedUtc) {
            $record.duration_seconds = [math]::Round(($Timestamp - $FunctionStartedUtc).TotalSeconds, 3)
        }
    }
    if ($Since) {
        $previous = $events | Where-Object event -eq $Since | Select-Object -Last 1
        if ($previous) {
            $record.since_event = $Since
            $wallDuration = ($Timestamp - [datetimeoffset]$previous.utc).TotalSeconds
            if ($null -eq $DurationSeconds -and $trusted -and $previous.clock_status -ne 'unverified' -and $wallDuration -ge 0) {
                $record.duration_seconds = [math]::Round($wallDuration, 3)
            }
        }
    }
    if ($Detail) { $record.detail = $Detail }
    if ($null -ne $record.elapsed_seconds) { $record.elapsed_display = Format-DeploymentDuration $record.elapsed_seconds }
    if ($null -ne $record.duration_seconds) { $record.duration_display = Format-DeploymentDuration $record.duration_seconds }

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
