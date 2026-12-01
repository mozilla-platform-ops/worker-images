# Local checks: no Azure calls, mounted disks, or Windows servicing.
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$wim = Join-Path $root 'provisioners/windows/win-hw-wim'
function Assert-Fails([scriptblock]$Action, [string]$Pattern) {
    try { & $Action | Out-Null } catch { if ($_.Exception.Message -match $Pattern) { return }; throw "Wrong failure: $($_.Exception.Message)" }
    throw 'Expected failure.'
}

# Scripts parse.
foreach ($f in 'scripts/capture-marketplace-base.ps1', 'bin/WinHwWim/New-WinHwWim.ps1', '../../../ci/win-hw-wim-vm.ps1') {
    $errors = $null
    [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $wim $f), [ref]$null, [ref]$errors) | Out-Null
    if ($errors.Count) { throw "$f does not parse: $($errors | Out-String)" }
}

# The config pins an exact Marketplace version.
$config = Get-Content -Raw (Join-Path $wim 'config/win11-24h2-hw-marketplace.yaml')
if ($config -notmatch '(?m)^\s+marketplace:\s*"MicrosoftWindowsDesktop:windows-11:win11-24h2-ent:\d+\.\d+\.\d+"') { throw 'Config must pin an exact Marketplace version.' }

# Capture compression defaults to Max so existing images are unchanged; the test config opts into Fast.
$captureAst = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $wim 'scripts/capture-wim.ps1'), [ref]$null, [ref]$null)
$default = $captureAst.ParamBlock.Parameters | Where-Object { $_.Name.VariablePath.UserPath -eq 'Compression' } | ForEach-Object { $_.DefaultValue.Value }
if ($default -ne 'Max') { throw 'capture-wim.ps1 must default to Max compression.' }
if ($config -notmatch '(?m)^wim:\s*\n\s+compression:\s*Fast') { throw 'Marketplace test config must set wim.compression: Fast.' }
if ((Get-Content -Raw (Join-Path $wim 'config/win11-24h2-hw.yaml')) -match 'compression') { throw 'Production config must keep the default compression.' }

# capture-marketplace-base.ps1 picks the one data disk that holds Windows, mounts it
# read-only, and captures it under the configured edition name.
$script = Join-Path $wim 'scripts/capture-marketplace-base.ps1'
$scratch = Join-Path ([IO.Path]::GetTempPath()) ('wim-marketplace-test-' + [guid]::NewGuid())
New-Item -ItemType Directory -Path $scratch | Out-Null
$outWim = Join-Path $scratch 'base.wim'
$global:calls = @(); $global:assigned = $false; $global:osDisks = @(2)
function Get-Disk {
    @([pscustomobject]@{ Number = 0; IsBoot = $true; IsSystem = $true; IsOffline = $false },
      [pscustomobject]@{ Number = 1; IsBoot = $false; IsSystem = $false; IsOffline = $false }) +
    @($global:osDisks | ForEach-Object { [pscustomobject]@{ Number = $_; IsBoot = $false; IsSystem = $false; IsOffline = $true } })
}
function Set-Disk { param($Number, $IsOffline, $IsReadOnly) $global:calls += "set-disk $Number offline=$IsOffline readonly=$IsReadOnly" }
function Get-Partition {
    param($DiskNumber, $PartitionNumber)
    $letter = if ($DiskNumber -eq 1) { 'F' } elseif ($global:assigned) { [char](71 + $DiskNumber - 2) } else { [char]0 }
    [pscustomobject]@{ DiskNumber = $DiskNumber; PartitionNumber = 3; Type = 'Basic'; DriveLetter = $letter }
}
function Add-PartitionAccessPath { param($DiskNumber, $PartitionNumber, [switch]$AssignDriveLetter) $global:assigned = $true }
function Test-Path {
    param($LiteralPath, $Path)
    $p = if ($LiteralPath) { $LiteralPath } else { $Path }
    if ($p -match '^[A-Z]:\\Windows\\System32\\config\\SYSTEM$') { return $p[0] -ne 'F' }
    return Microsoft.PowerShell.Management\Test-Path @PSBoundParameters
}
function New-WindowsImage { param($ImagePath, $CapturePath, $Name, $CompressionType, [switch]$Verify) $global:calls += "capture $CapturePath as $Name"; [IO.File]::WriteAllText($ImagePath, 'wim') }
function Get-WindowsImage { param($ImagePath) [pscustomobject]@{ ImageIndex = 1; ImageName = 'Windows 11 Enterprise' } }

& $script -OutWim $outWim -Edition 'Windows 11 Enterprise'
if ($global:calls -notcontains 'set-disk 2 offline=False readonly=') { throw 'OS disk was not brought online.' }
if ($global:calls -notcontains 'set-disk 2 offline= readonly=True') { throw 'OS disk was not set read-only.' }
if ($global:calls -match 'set-disk 1 ') { throw 'The build work disk must not be touched.' }
if ($global:calls -notcontains 'capture G:\ as Windows 11 Enterprise') { throw "Wrong capture: $($global:calls -join '; ')" }
if (-not (Test-Path "$outWim.sha256")) { throw 'Missing SHA-256 sidecar.' }
if ((Get-Content -Raw "$outWim.sha256") -notmatch '^[0-9a-f]{64}  base\.wim$') { throw 'Bad SHA-256 sidecar.' }

# No Windows disk, or two of them, fails before any capture.
foreach ($case in @(@(), @(2, 3))) {
    $global:osDisks = $case; $global:calls = @(); $global:assigned = $false
    Assert-Fails { & $script -OutWim $outWim -Edition 'Windows 11 Enterprise' } 'Expected exactly one attached Windows OS disk'
    if ($global:calls -match '^capture') { throw 'Captured despite ambiguous disks.' }
}
Remove-Item -Recurse -Force $scratch
Write-Host 'WIM marketplace base checks passed.'
