<#
.SYNOPSIS
  Capture the Windows partition of an attached Azure Marketplace OS disk into a base WIM.

.DESCRIPTION
  ci/win-hw-wim-vm.ps1 -BaseImage creates a managed disk from a Marketplace image and
  attaches it to the build VM as a data disk. The disk is never booted, so the OS on it is
  still the generalized image Microsoft published. This script finds that disk, mounts it
  read-only, and captures its Windows partition as a single-image WIM named <Edition>, the
  same shape prepare-base-vhdx.ps1 expects from a base WIM. Writes an <OutWim>.sha256
  sidecar so upload-wim.ps1 can publish both.

  Runs on the Windows build host (admin). Needs Storage cmdlets and DISM.

.PARAMETER OutWim
  Path to write the base WIM (convention: <os>-base-install.wim).

.PARAMETER Edition
  Image name written into the WIM. prepare-base-vhdx.ps1 resolves base.edition to an index
  by this name.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $OutWim,
    [Parameter(Mandatory)] [string] $Edition
)
$ErrorActionPreference = 'Stop'

$outDir = Split-Path -Parent $OutWim
if ($outDir -and -not (Test-Path $outDir)) { New-Item -ItemType Directory -Path $outDir -Force | Out-Null }
if (Test-Path -LiteralPath $OutWim) { Remove-Item -LiteralPath $OutWim -Force }

# The OS disk is the only attached data disk that holds a Windows install.
$found = @()
foreach ($disk in @(Get-Disk | Where-Object { -not $_.IsBoot -and -not $_.IsSystem })) {
    if ($disk.IsOffline) { Set-Disk -Number $disk.Number -IsOffline $false }
    foreach ($part in @(Get-Partition -DiskNumber $disk.Number | Where-Object { $_.Type -eq 'Basic' })) {
        if (-not $part.DriveLetter -or $part.DriveLetter -eq [char]0) {
            Add-PartitionAccessPath -DiskNumber $disk.Number -PartitionNumber $part.PartitionNumber -AssignDriveLetter
            $part = Get-Partition -DiskNumber $disk.Number -PartitionNumber $part.PartitionNumber
        }
        $letter = $part.DriveLetter
        if ($letter -and (Test-Path -LiteralPath "${letter}:\Windows\System32\config\SYSTEM")) {
            $found += [pscustomobject]@{ Disk = $disk.Number; Letter = $letter }
        }
    }
}
if ($found.Count -ne 1) {
    throw "Expected exactly one attached Windows OS disk; found $($found.Count): $(($found | ForEach-Object { "disk $($_.Disk) ($($_.Letter):)" }) -join ', ')"
}
# Read-only only for the OS disk: the other data disk is the build work disk.
Set-Disk -Number $found[0].Disk -IsReadOnly $true
$capture = "$($found[0].Letter):\"

Write-Host "== Capturing $capture (disk $($found[0].Disk)) -> $OutWim as '$Edition' =="
New-WindowsImage -ImagePath $OutWim -CapturePath $capture -Name $Edition -CompressionType Max -Verify | Out-Null

$images = @(Get-WindowsImage -ImagePath $OutWim)
if ($images.Count -ne 1 -or $images[0].ImageIndex -ne 1 -or $images[0].ImageName -ne $Edition) {
    throw "Captured WIM does not contain exactly '$Edition' at index 1."
}

$hash = (Get-FileHash -LiteralPath $OutWim -Algorithm SHA256).Hash.ToLower()
[System.IO.File]::WriteAllText("$OutWim.sha256", "$hash  $(Split-Path -Leaf $OutWim)", [System.Text.ASCIIEncoding]::new())
$sizeGb = [math]::Round((Get-Item -LiteralPath $OutWim).Length / 1GB, 2)
Write-Host "== Captured base WIM: $OutWim ($sizeGb GB)  sha256=$hash =="
