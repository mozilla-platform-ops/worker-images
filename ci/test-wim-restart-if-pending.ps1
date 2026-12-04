$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$restart = Join-Path $PSScriptRoot '../provisioners/windows/win-hw-wim/scripts/restart-if-pending.ps1'
$probe = @{ Key = $false; Renames = $null; Update = $false; Failed = $false; Restarts = 0 }

function Test-Path { $probe.Key }
function Get-ItemProperty {
    if ($probe.Failed) { throw 'Probe error' }
    [pscustomobject]@{ PendingFileRenameOperations = $probe.Renames; PendingFileRenameOperations2 = $null }
}
function New-Object { [pscustomobject]@{ RebootRequired = $probe.Update } }
function Remove-Item {}
function shutdown.exe {
    $probe.Restarts++
    $global:LASTEXITCODE = 0
}

& $restart
if ($probe.Restarts -ne 0) { throw 'A clean guest was restarted.' }
foreach ($condition in 'Key', 'Renames', 'Update', 'Failed') {
    $probe[$condition] = $true
    & $restart
    if ($probe.Restarts -ne 1) { throw "A reboot was missed for $condition." }
    $probe[$condition] = $false
    $probe.Restarts = 0
}
Write-Host 'Pending restart checks passed.'
