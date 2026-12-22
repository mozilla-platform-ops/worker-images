<#
.SYNOPSIS
  Step 1 of the wim-packer pipeline: apply a bring-your-own base install.wim into
  a bootable UEFI/GPT VHDX that Packer's Hyper-V builder can boot.

.DESCRIPTION
  Creates a dynamic VHDX, partitions it GPT (EFI + MSR + Windows), applies the
  chosen image index from the source WIM with DISM, and writes UEFI boot files
  with bcdboot. The result is a generation-2 (UEFI) bootable disk.

  Run on the Windows host in an ELEVATED PowerShell. This touches disks via
  diskpart-equivalent cmdlets scoped to the new VHDX only (never a physical disk).

.PARAMETER SourceWim
  Path to your base install.wim (Win11 24H2).

.PARAMETER OutVhdx
  Path of the VHDX to create.

.PARAMETER Index
  Image index inside the WIM to apply (default 1). Use Get-WindowsImage to list.

.PARAMETER SizeGB
  Maximum (dynamic) size of the VHDX. Default 80.

.EXAMPLE
  .\prepare-base-vhdx.ps1 -SourceWim D:\images\install.wim -OutVhdx .\output\base.vhdx -Index 1
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $SourceWim,
    [Parameter(Mandatory)] [string] $OutVhdx,
    # Pick the image inside the WIM by edition NAME (resolved to an index via
    # Get-WindowsImage). Falls back to -Index when -Edition is not given.
    [string] $Edition,
    [int] $Index = 0,
    [int] $SizeGB = 80,
    # Optional offline driver injection (DISM /Add-Driver) into the applied image.
    # One or more driver-pack URLs (scalable: pass as many as needed). Each may be a
    # .cab OR a .zip (sniffed by extension); all are downloaded, expanded, and injected
    # in a single recursive /Add-Driver.
    [switch] $InjectDrivers,
    # '|'-delimited list of driver-pack URLs. PowerShell's -File invocation can't bind a real
    # array parameter (extra space-separated values spill onto the next positional param), so
    # New-WinHwWim joins the list with '|' and we split it here.
    [string] $DriverCabUrls,
    # Optional payloads copied VERBATIM into the image at C:\extras\ (no expansion,
    # no execution here). Same '|'-delimited convention as -DriverCabUrls.
    #
    # This exists because a deployed NUC cannot reach our storage: hardwareimaging is
    # Entra-only (anonymous GET -> 409) and the nodes have no Azure identity. Only the
    # build host has one, so anything a NUC needs to run has to be staged into the
    # image from here.
    #
    # NOTE the destination is C:\extras, NOT C:\bake\extras: these payloads must SHIP in
    # the golden WIM, and sysprep-generalize.ps1 deletes C:\bake wholesale before capture.
    # ronin's win_intel_graphics_software runs the Intel installer from here at DEPLOY
    # time, on real hardware - it cannot run at bake (rc=1008 in the GPU-less Hyper-V
    # guest, and the MSIX it installs is per-user, so sysprep would strip it anyway).
    [string] $ExtrasUrls,
    # Build-only WinRM account injected via unattend so Packer can connect.
    # Scrubbed by sysprep-generalize.ps1 before capture — never ships in the WIM.
    [string] $WinRMUser = 'packer',
    [Parameter(Mandatory)] [string] $WinRMPassword,
    [string] $ComputerName = 'nuc-bake',
    [switch] $HostNetworkBootstrap
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

function Assert-Admin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    $p  = New-Object Security.Principal.WindowsPrincipal($id)
    if (-not $p.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        throw 'Must run elevated (Administrator).'
    }
}

. (Join-Path $PSScriptRoot 'offline-drivers.ps1')

Assert-Admin
if (-not (Test-Path -LiteralPath $SourceWim)) { throw "SourceWim not found: $SourceWim" }
$SourceWim = (Resolve-Path -LiteralPath $SourceWim).Path

# Resolve output path (may not exist yet) and ensure parent dir.
$outDir = Split-Path -Parent $OutVhdx
if ($outDir -and -not (Test-Path -LiteralPath $outDir)) { New-Item -ItemType Directory -Path $outDir -Force | Out-Null }
# Make relative paths absolute against the CWD, but leave an already-rooted path
# alone — Join-Path'ing a rooted path onto the CWD yields 'C:\cwd\C:\...' which
# GetFullPath rejects ("path's format is not supported").
if (-not [System.IO.Path]::IsPathRooted($OutVhdx)) { $OutVhdx = Join-Path (Get-Location) $OutVhdx }
$OutVhdx = [System.IO.Path]::GetFullPath($OutVhdx)
if (Test-Path -LiteralPath $OutVhdx) { throw "OutVhdx already exists (refusing to overwrite): $OutVhdx" }

# Resolve the image index from the edition name when provided.
if ($Edition) {
    $all = Get-WindowsImage -ImagePath $SourceWim
    $match = $all | Where-Object { $_.ImageName -eq $Edition }
    if (-not $match) {
        $list = ($all | ForEach-Object { '[{0}] {1}' -f $_.ImageIndex, $_.ImageName }) -join '; '
        throw "Edition '$Edition' not found in $SourceWim. Available: $list"
    }
    $Index = [int]($match | Select-Object -First 1).ImageIndex
    Write-Host "== Resolved edition '$Edition' -> index $Index =="
}
elseif ($Index -le 0) {
    $Index = 1
}

Write-Host "== Validating source WIM index $Index =="
$img = Get-WindowsImage -ImagePath $SourceWim -Index $Index
Write-Host ("  {0}  ({1})" -f $img.ImageName, $img.Architecture)

$vhd = $null
try {
    Write-Host "== Creating VHDX ($SizeGB GB dynamic): $OutVhdx =="
    New-VHD -Path $OutVhdx -SizeBytes ($SizeGB * 1GB) -Dynamic | Out-Null

    Write-Host "== Mounting and partitioning (GPT: EFI + MSR + Windows) =="
    $vhd  = Mount-VHD -Path $OutVhdx -Passthru | Get-Disk
    Initialize-Disk -Number $vhd.Number -PartitionStyle GPT -Confirm:$false | Out-Null

    # EFI System Partition (260 MB, FAT32)
    $efi = New-Partition -DiskNumber $vhd.Number -Size 260MB -GptType '{c12a7328-f81f-11d2-ba4b-00a0c93ec93b}'
    Format-Volume -Partition $efi -FileSystem FAT32 -NewFileSystemLabel 'System' -Confirm:$false | Out-Null
    $efi | Set-Partition -NewDriveLetter 'S'

    # Microsoft Reserved Partition (16 MB)
    New-Partition -DiskNumber $vhd.Number -Size 16MB -GptType '{e3c9e316-0b5c-4db8-817d-f92df00215ae}' | Out-Null

    # Windows partition (rest of disk, NTFS)
    $win = New-Partition -DiskNumber $vhd.Number -UseMaximumSize -GptType '{ebd0a0a2-b9e5-4433-87c0-68b6b72699c7}'
    Format-Volume -Partition $win -FileSystem NTFS -NewFileSystemLabel 'Windows' -Confirm:$false | Out-Null
    $win | Set-Partition -NewDriveLetter 'W'

    Write-Host "== Applying image (DISM /Apply-Image index $Index) to W:\ =="
    Expand-WindowsImage -ImagePath $SourceWim -Index $Index -ApplyPath 'W:\' | Out-Null

    # --- Optional: offline driver injection (default OFF) ---
    # Scalable: any number of driver packs, each a .cab OR a .zip (sniffed by extension).
    # Each pack is downloaded and expanded into its OWN subdir under a common root (so
    # files from different packs never collide), then a SINGLE recursive /Add-Driver over
    # the root injects them all at once.
    if ($InjectDrivers) { Add-OfflineDrivers -ImagePath 'W:\' -DriverCabUrls $DriverCabUrls }

    # --- Optional: stage payloads to C:\extras (default: none) ---
    # Copied verbatim - NOT expanded and NOT executed here. The DEPLOY-time puppet apply is
    # what runs them (ronin win_intel_graphics_software globs C:\extras\gfx_win_*.exe).
    #
    # These have to be staged offline because neither the packer guest nor a deployed NUC
    # can fetch them: the payloads live in hardwareimaging, which is Entra-only, and only
    # this build host has an Azure identity.
    #
    # C:\extras SHIPS in the golden WIM by design - that is the point. Do not move it under
    # C:\bake, which sysprep-generalize.ps1 deletes before capture.
    if ($ExtrasUrls) {
        $extraList = @($ExtrasUrls -split '\|' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
        if ($extraList.Count -gt 0) {
            $extrasDir = 'W:\extras'
            New-Item -ItemType Directory -Path $extrasDir -Force | Out-Null
            $m = 0
            foreach ($url in $extraList) {
                $m++
                # Strip any ?query so the staged file keeps its real name - the ronin class
                # globs on gfx_win_*.exe.
                $leaf = [System.IO.Path]::GetFileName((($url -split '\?')[0]))
                if (-not $leaf) { throw "Could not derive a file name from extras URL: $url" }
                $dest = Join-Path $extrasDir $leaf
                Write-Host "== [$m/$($extraList.Count)] Staging extra -> C:\extras\$leaf =="
                Get-BakeAsset -Url $url -Destination $dest
                $sz = (Get-Item -LiteralPath $dest).Length
                Write-Host ("== Staged {0} ({1:n0} bytes) ==" -f $leaf, $sz)
            }
        }
    }

    function Write-OfflineSetup($Phase) {
        Write-Host "$([datetime]::UtcNow.ToString('o')) OFFLINE $Phase $(Get-Content -LiteralPath 'W:\Windows\Setup\State\State.ini' -ErrorAction SilentlyContinue | Where-Object { $_ -like 'ImageState=*' })"
        foreach ($path in 'Windows\Panther\unattend.xml', 'Windows\Panther\Unattend\unattend.xml',
            'Windows\Panther\Unattend\autounattend.xml', 'Windows\System32\Sysprep\unattend.xml',
            'Windows\Setup\Scripts\SetupComplete.cmd', 'Windows\Setup\Scripts\Remove-BuildAccess.ps1',
            'Windows\Setup\Scripts\set-bake-network.ps1', 'Windows\System32\Tasks\BakeNetwork',
            'Windows\Panther\actionqueue\specialize.uaq', 'Windows\Panther\actionqueue\oobeSystem.uaq') {
            $file = Get-Item -LiteralPath (Join-Path 'W:\' $path) -ErrorAction SilentlyContinue
            if ($file) { Write-Host "  $path present, modifiedUtc=$($file.LastWriteTimeUtc.ToString('o'))" }
            else { Write-Host "  $path absent" }
        }
    }
    Write-OfflineSetup 'before injection'
    Write-Host "== Injecting build-only unattend (WinRM + admin) into Panther =="
    $tmpl = Join-Path $PSScriptRoot 'unattend\unattend.xml.template'
    if (-not (Test-Path -LiteralPath $tmpl)) { throw "unattend template not found: $tmpl" }
    $xml = Get-Content -LiteralPath $tmpl -Raw
    $xml = $xml.Replace('@@WINRM_USER@@',     $WinRMUser)
    $xml = $xml.Replace('@@WINRM_PASSWORD@@', $WinRMPassword)
    $xml = $xml.Replace('@@COMPUTERNAME@@',   $ComputerName)
    if ($HostNetworkBootstrap) {
        [xml] $answer = $xml
        $commands = $answer.SelectSingleNode("//*[local-name()='FirstLogonCommands']")
        if (-not $commands) { throw 'FirstLogonCommands is missing from the bake unattend template.' }
        $null = $commands.ParentNode.RemoveChild($commands)
        $xml = $answer.OuterXml
    }
    $panther = 'W:\Windows\Panther'
    New-Item -ItemType Directory -Path $panther -Force | Out-Null
    # Write UTF-8 without BOM (Windows Setup is picky about the unattend encoding).
    [System.IO.File]::WriteAllText((Join-Path $panther 'unattend.xml'), $xml, (New-Object System.Text.UTF8Encoding($false)))

    # Stage the network helper for first logon or PowerShell Direct. Sysprep scrubs it.
    Write-Host "== Injecting bake network helper (Setup\Scripts) =="
    $netHelperSrc = Join-Path $PSScriptRoot 'unattend\set-bake-network.ps1'
    if (-not (Test-Path -LiteralPath $netHelperSrc)) { throw "network helper not found: $netHelperSrc" }
    $setupScripts = 'W:\Windows\Setup\Scripts'
    New-Item -ItemType Directory -Path $setupScripts -Force | Out-Null
    Copy-Item -LiteralPath $netHelperSrc -Destination (Join-Path $setupScripts 'set-bake-network.ps1') -Force

    Write-OfflineSetup 'after injection'
    Write-Host "== Writing UEFI boot files (bcdboot) =="
    $bcd = & "$env:SystemRoot\System32\bcdboot.exe" 'W:\Windows' '/s' 'S:' '/f' 'UEFI'
    if ($LASTEXITCODE -ne 0) { throw "bcdboot failed rc=$LASTEXITCODE`n$bcd" }
    Write-Host "  $bcd"

    Write-Host "== Success. Bootable base VHDX ready: $OutVhdx =="
}
catch {
    Write-Warning "prepare-base-vhdx failed: $($_.Exception.Message)"
    throw
}
finally {
    # Always dismount so the VHDX is not left attached.
    if ($vhd) {
        try { Dismount-VHD -Path $OutVhdx -ErrorAction SilentlyContinue } catch {}
    }
}
