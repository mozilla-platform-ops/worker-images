param(
    [Parameter(Mandatory)][ValidateSet('initial', 'post-restart', 'completion', 'failure')][string] $Phase,
    [ValidateRange(1, 300)][int] $SampleSeconds = 10,
    [ValidateRange(1, 1800)][int] $StableSeconds = 120,
    [ValidateRange(1, 3600)][int] $TimeoutSeconds = 1800,
    [string] $VmName = 'packer-nuc',
    [pscredential] $Credential
)

$ErrorActionPreference = 'Stop'
if (-not $Credential) {
    if (-not $env:PKR_VAR_winrm_password) { throw 'The smoke build credential was not inherited.' }
    $Credential = [pscredential]::new('packer', (ConvertTo-SecureString $env:PKR_VAR_winrm_password -AsPlainText -Force))
}
$probe = [scriptblock]::Create((Get-Content (Join-Path $PSScriptRoot 'get-winrm-smoke-state.ps1') -Raw))

function Get-GuestProbe([bool] $Diagnostics, [int] $WaitSeconds) {
    $job = Invoke-Command -VMName $VmName -Credential $Credential -ScriptBlock $probe -ArgumentList $Diagnostics,(!$Diagnostics) -AsJob
    try {
        if (-not (Wait-Job $job -Timeout $WaitSeconds)) { throw 'PowerShell Direct sample timed out.' }
        Receive-Job $job -ErrorAction Stop
    } finally { Remove-Job $job -Force -ErrorAction SilentlyContinue }
}

if ($Phase -in 'completion','failure') {
    $limit = [Diagnostics.Stopwatch]::StartNew()
    do {
        try {
            Get-GuestProbe $true 20 | ForEach-Object { Write-Output "$([datetime]::UtcNow.ToString('o')) $Phase $_" }
            return
        } catch {
            $errorId = $_.FullyQualifiedErrorId -replace '[^\w.,-]', ''
            if ($Phase -eq 'completion') { break }
            Start-Sleep -Seconds 5
        }
    } while ($limit.Elapsed.TotalSeconds -lt 45)
    Write-Output "$Phase snapshot unavailable ($errorId)"
    return
}

$clock = [Diagnostics.Stopwatch]::StartNew()
$stableSince = $null
$continuity = ''
$lastObservation = ''
Write-Output "$([datetime]::UtcNow.ToString('o')) SETUP GATE $Phase started (sample=${SampleSeconds}s stable=${StableSeconds}s timeout=${TimeoutSeconds}s)"
while ($clock.Elapsed.TotalSeconds -lt $TimeoutSeconds) {
    $sampleStart = $clock.Elapsed.TotalSeconds
    $wait = [Math]::Min($SampleSeconds, [Math]::Ceiling($TimeoutSeconds - $sampleStart))
    $key = ''
    try {
        $observation = Get-GuestProbe $false $wait
        if (-not $observation) { throw 'PowerShell Direct returned no readiness state.' }
        $state = $observation | ConvertFrom-Json
        if ($state.oobeComplete -eq $true -and $state.setupState -eq 'IMAGE_STATE_COMPLETE' -and
            $state.gatewayReady -and $state.winrmReady -and $state.bootUtc) {
            $key = "$($state.bootUtc) $($state.interfaceIndex) $($state.winrmPid)"
        }
    } catch { $observation = "sample unavailable ($($_.FullyQualifiedErrorId -replace '[^\w.,-]', ''))" }

    $elapsed = $clock.Elapsed.TotalSeconds
    if (-not $key -or $key -ne $continuity) {
        $stableSince = if ($key) { $elapsed }
        $continuity = $key
    }
    if ($observation -ne $lastObservation) {
        Write-Output "$([datetime]::UtcNow.ToString('o')) SETUP GATE $Phase $observation"
        $lastObservation = $observation
    }
    if ($null -ne $stableSince -and $elapsed - $stableSince -ge $StableSeconds -and $elapsed -lt $TimeoutSeconds) {
        Write-Output "$([datetime]::UtcNow.ToString('o')) SETUP GATE $Phase ready after $([int]$elapsed)s"
        return
    }
    $delay = [Math]::Min($SampleSeconds - ($elapsed - $sampleStart), $TimeoutSeconds - $elapsed)
    if ($delay -gt 0) { Start-Sleep -Milliseconds ([int]($delay * 1000)) }
}
throw "Setup readiness timed out in $Phase after ${TimeoutSeconds}s. Last observation: $lastObservation"
