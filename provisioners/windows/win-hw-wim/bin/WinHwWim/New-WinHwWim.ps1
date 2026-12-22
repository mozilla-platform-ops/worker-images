<#
.SYNOPSIS
  Build a golden Windows HW install.wim from a per-image YAML config. The scalable entry
  point for the wim-packer pipeline (one config = one WIM). Mirrors the
  worker-images bin/WorkerImages driver + config/*.yaml convention.

.DESCRIPTION
  Given -Image <name>, reads config/<name>.yaml (falling back to
  config/win-hw-wim-defaults.yaml for any field set to the string "default"),
  derives per-image namespaced names so many WIMs coexist, and runs the pipeline:

    prep    : get base WIM (download, or capture it from the attached Marketplace
              disk / extract it from base.iso if the WIM is absent)
              -> prepare-base-vhdx -> register-base-vm
    build   : packer build (WU -> bake role -> sysprep -> capture)  -> <image>.wim
    publish : upload captured WIM (+ .sha256) to captured/<image>/

  Derived, per-image (from -Image and -BuildId):
    work dir   work/<image>/
    base WIM   work/<image>/<base.wim>          (from resources/WIMs/<base.wim>)
    VHDX       work/<image>/base.vhdx
    VM name    wim-bake-<image>
    build dir  work/<image>/build               (packer output_directory)
    golden WIM work/<image>/<image>-<buildid>.wim
    blob       captured/WIMs/<image>/<image>-<buildid>.wim

  Auth: if AZ_CLIENT_ID / AZ_CLIENT_SECRET / AZ_TENANT are set, logs in as that
  SP; otherwise assumes an existing `az login` (a Relops member). Storage is
  Entra-only (no keys).

.PARAMETER Image
  Config basename under config/ (e.g. win11-24h2-hw).

.PARAMETER Stages
  Subset of prep,build,publish to run (default: all three, in order).

.PARAMETER WinRMPassword
  Password for the build-only WinRM account injected into the base VHDX.
  Auto-generated if not supplied (build-scoped; scrubbed before capture).

.PARAMETER BuildId
  Build identifier used in output names. Default: yyyyMMdd-HHmmss.

.PARAMETER KeepArtifacts
  Keep the per-image VM / VHDX / build dir after a successful run (default: clean up).

.EXAMPLE
  # Full build of the Win11 24H2 hw image:
  .\bin\WinHwWim\New-WinHwWim.ps1 -Image win11-24h2-hw

.EXAMPLE
  # Just re-publish an already-captured WIM:
  .\bin\WinHwWim\New-WinHwWim.ps1 -Image win11-24h2-hw -Stages publish -BuildId 20260723-101500
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $Image,
    [ValidateSet('prep', 'build', 'publish', 'iso', 'plain')] [string[]] $Stages = @('prep', 'build', 'publish'),
    [string] $WinRMPassword,
    [string] $BuildId,
    [ValidatePattern('^_status/[A-Za-z0-9][A-Za-z0-9._-]*/[A-Za-z0-9][A-Za-z0-9_-]*/[1-9][0-9]*$')] [string] $StatusPrefix,
    # Client ID of the user-assigned managed identity to log in with on the build VM.
    # The VM is attached a USER-assigned identity (no system-assigned), so bare
    # `az login --identity` fails ("Please run az login") — it must be told which one.
    [string] $IdentityClientId,
    [switch] $KeepArtifacts
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$smokeSource = [regex]::Match([string]$BuildId, '^winrm-smoke-(stock|manual)(-gated)?-[0-9]+-[0-9]+$')
if ($Image -ne 'win11-24h2-hw-test' -or -not $smokeSource.Success) {
    throw 'This experiment only accepts win11-24h2-hw-test with a stock or manual smoke build ID with an optional -gated suffix.'
}
$sourceCase = $smokeSource.Groups[1].Value
$readinessGate = $smokeSource.Groups[2].Success

# --- Paths -------------------------------------------------------------------
$Root      = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path   # wim-packer/
$ConfigDir = Join-Path $Root 'config'
$ScriptDir = Join-Path $Root 'scripts'
$imgCfg    = Join-Path $ConfigDir "$Image.yaml"
$hostNetworkBootstrap = $Image -eq 'win11-24h2-hw-test'
$defCfg    = Join-Path $ConfigDir 'win-hw-wim-defaults.yaml'
foreach ($p in @($imgCfg, $defCfg)) { if (-not (Test-Path $p)) { throw "Config not found: $p" } }

# --- YAML ---------------------------------------------------------------------
if (-not (Get-Module -ListAvailable -Name powershell-yaml)) {
    Write-Host '== Installing powershell-yaml module =='
    # Avoid the non-interactive NuGet-provider / PSGallery-trust prompt hang.
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    Install-PackageProvider -Name NuGet -MinimumVersion 2.8.5.201 -Force | Out-Null
    Set-PSRepository -Name PSGallery -InstallationPolicy Trusted
    Install-Module powershell-yaml -Scope CurrentUser -Force -Confirm:$false
}
Import-Module powershell-yaml
$cfg = ConvertFrom-Yaml (Get-Content -Raw $imgCfg)
$def = ConvertFrom-Yaml (Get-Content -Raw $defCfg)

# Resolve a config value, falling back to the defaults file when it is "default"
# or absent. $Section/$Key index into both maps.
function Get-Val {
    param([string]$Section, [string]$Key)
    $v = $null
    if ($cfg.ContainsKey($Section) -and $cfg[$Section] -and $cfg[$Section].ContainsKey($Key)) { $v = $cfg[$Section][$Key] }
    if ($null -eq $v -or "$v" -eq 'default') {
        if ($def.ContainsKey($Section) -and $def[$Section] -and $def[$Section].ContainsKey($Key)) { $v = $def[$Section][$Key] }
    }
    return $v
}

if (-not $BuildId) { $BuildId = Get-Date -Format 'yyyyMMdd-HHmmss' }
if (-not $StatusPrefix) { $StatusPrefix = "_status/$Image/manual-$([guid]::NewGuid().ToString('N'))/1" }
if (-not $StatusPrefix.StartsWith("_status/$Image/")) { throw 'Status prefix does not match image.' }

# --- Resolved settings --------------------------------------------------------
$account   = $def['storage']['account']
$baseCont  = $def['storage']['base_container']
$capCont   = $def['storage']['captured_container']

# Null-safe section access: an iso-only config (config/*-iso.yaml) has no base:/ronin: sections.
$baseCfg   = if ($cfg.ContainsKey('base') -and $cfg['base']) { $cfg['base'] } else { @{} }
$baseWim   = $baseCfg['wim']       # source WIM blob (WIM bakes)
$edition   = $baseCfg['edition']
$baseIso   = $baseCfg['iso']       # source Win11 ISO blob (iso builds)
# Pinned Azure Marketplace image URN (publisher:offer:sku:version). The workflow attaches a disk
# made from it to the build VM; prep captures that disk when the base WIM blob is absent.
$baseMarketplace = "$($baseCfg['marketplace'])".Trim()

# Robust bool: handles real YAML booleans AND quoted strings ("true"/"false").
$drvInject = ("$(Get-Val 'drivers' 'inject')".Trim() -match '^(true|1|yes)$')
# Scalable driver injection: 'drivers.cabs' is a YAML list of cab URLs. Normalize to
# a trimmed, non-empty string array. Back-compat: also accept a single 'drivers.cab_url'.
$drvCabUrls = @(Get-Val 'drivers' 'cabs' | ForEach-Object { "$_".Trim() } | Where-Object { $_ })
# 'extras.files' is a YAML list of payloads copied verbatim into the image at C:\extras\
# for the DEPLOY-time puppet apply to run (e.g. the Intel graphics installer, which
# supplies IntelGraphicsSoftwareService). Not drivers: never expanded, never DISM-injected.
# Staged offline because neither the guest nor a deployed NUC has an Azure identity and the
# payloads live in the Entra-only hardwareimaging account. These DO ship in the golden WIM.
$extraUrls = @(Get-Val 'extras' 'files' | ForEach-Object { "$_".Trim() } | Where-Object { $_ })
if ($drvCabUrls.Count -eq 0) {
    $legacyCab = "$(Get-Val 'drivers' 'cab_url')".Trim()
    if ($legacyCab) { $drvCabUrls = @($legacyCab) }
}

# ISO builder: source media is base.iso; the requirement bypass etc. come from scripts:.
# The built ISO is a captured OUTPUT (see $capIsoBlob) named like the golden WIMs, so the
# only per-image setting is the volume label.
$isoLabel = "$(Get-Val 'iso' 'label')".Trim()
if (-not $isoLabel) { $isoLabel = 'WIN11_NOCHK' }

# Provisioning option 'scripts': inject-library scripts (scripts/inject/<name>.ps1) run against the
# media/image before capture (the alternative to 'ronin'). e.g. scripts: [nocheck].
$scripts = @()
if ($cfg.ContainsKey('scripts') -and $cfg['scripts']) { $scripts = @($cfg['scripts'] | ForEach-Object { "$_".Trim() } | Where-Object { $_ }) }

# Config-driven stage selection: iso.enabled builds an ISO; wim.plain exports an
# edition without a bake. Existing configs retain prep/build/publish. -Stages overrides.
$isoEnabled = ("$(Get-Val 'iso' 'enabled')".Trim() -match '^(true|1|yes)$')
$plainWim = ("$(Get-Val 'wim' 'plain')".Trim() -match '^(true|1|yes)$')
$Stages = @('prep', 'build')
if ($sourceCase -eq 'stock') { $baseWim = 'win11-24h2-base-install.wim' }

$roninOrg  = Get-Val 'ronin' 'org'
$roninRepo = Get-Val 'ronin' 'repo'
# Null-safe: an iso-only config has no ronin: section.
$roninCfg  = if ($cfg.ContainsKey('ronin') -and $cfg['ronin']) { $cfg['ronin'] } else { @{} }
$roninBr   = $roninCfg['branch']
$roninHash = if ($roninCfg.ContainsKey('hash')) { [string]$roninCfg['hash'] } else { '' }
$bakeRole  = $roninCfg['bake_role']
$extSrc    = $def['ronin']['ext_src']

$puppetV   = Get-Val 'vm' 'puppet_version'
$gitV      = Get-Val 'vm' 'git_version'
$openvoxV  = Get-Val 'vm' 'openvox_version'
$cpus      = [int](Get-Val 'vm' 'cpus')
$memMb     = [int](Get-Val 'vm' 'memory_mb')
$switch    = Get-Val 'vm' 'switch_name'
# Robust bool (real YAML bool OR quoted string). Shared default is false.
$winUpdate = ("$(Get-Val 'vm' 'windows_update')".Trim() -match '^(true|1|yes)$')

# --- Validate required inputs (fail fast, before touching disks/Azure) ---------
# The WIM-bake inputs (base.wim/edition/bake_role/drivers) are only needed for prep/build;
# the 'iso' stage is standalone and validates its own inputs.
$wimStages = ($Stages -contains 'prep') -or ($Stages -contains 'build')
if ($wimStages -and -not $baseWim) { throw "config/$Image.yaml: base.wim is required." }
if ($wimStages -and -not $edition) { throw "config/$Image.yaml: base.edition is required (the WIM edition name; empty would silently default to index 1)." }
if (($Stages -contains 'build') -and -not $bakeRole) { throw "config/$Image.yaml: ronin.bake_role is required." }
if ($baseMarketplace -and $baseMarketplace -notmatch '^[^:\s]+:[^:\s]+:[^:\s]+:\d+(\.\d+)+$') {
    throw "config/$Image.yaml: base.marketplace must be publisher:offer:sku:<exact version>; 'latest' is not allowed."
}
if ($drvInject -and $drvCabUrls.Count -eq 0) { throw "config/$Image.yaml: drivers.inject is true but drivers.cabs is empty." }
if (($Stages -contains 'iso') -and -not $baseIso) { throw "config/$Image.yaml: base.iso is required for the iso stage." }
if ($Stages -contains 'plain') {
    if (-not $baseIso -or -not $edition) { throw "config/$Image.yaml: plain WIM export requires base.iso and base.edition." }
    if ($bakeRole -or $scripts.Count -gt 0 -or $extraUrls.Count -gt 0 -or $winUpdate) {
        throw 'Plain WIM export does not run provisioning, extras, or Windows Update.'
    }
}
# Provisioning is EITHER ronin (bake_role) OR scripts, not both.
if ($scripts.Count -gt 0 -and $bakeRole) { throw "config/$Image.yaml: use EITHER ronin (bake_role) OR scripts, not both." }

# --- Derived, per-image names -------------------------------------------------
# Large artifacts (base WIM ~5.6 GB, base VHDX, packer's clone/export, captured WIM)
# go on the big data disk (F:, 512 GB) when present — the C: OS disk (128 GB) is far
# too small to hold them all. bootstrap-build-host.ps1 formats F: as the data disk.
$workRoot  = if (Test-Path 'F:\') { 'F:\wim-work' } else { Join-Path $Root 'work' }
$work      = Join-Path $workRoot $Image
$localBase = Join-Path $work $baseWim
# Blob layout (folders are prefixes): SOURCES under resources/WIMs & resources/ISOs, plus
# resources/drivers & resources/tools; OUTPUTS under captured/WIMs & captured/ISOs.
# (Containers: 'resources' = $baseCont, 'captured' = $capCont.)
$baseWimBlob = "WIMs/$baseWim"   # source base WIM  -> <resources>/WIMs/<baseWim>
$baseIsoBlob = "ISOs/$baseIso"   # source Win11 ISO -> <resources>/ISOs/<baseIso>
$vhdx      = Join-Path $work 'base.vhdx'
$vmName    = "wim-bake-$Image"
$buildDir  = Join-Path $work 'build'
$goldenWim = Join-Path $work "$Image-$BuildId.wim"
$capBlob   = "WIMs/$Image/$Image-$BuildId.wim"
# Publish notes beside the WIM and in this run attempt's status directory.
$sbomMd      = Join-Path $work "$Image-$BuildId.md"
$sbomBlob    = "WIMs/$Image/$Image-$BuildId.md"
$sbomRunBlob = "$StatusPrefix/$Image-$BuildId.md"
# iso stage output — a captured OUTPUT artifact, so it mirrors the golden-WIM naming
# (captured/ISOs/<image>/<image>-<buildid>.iso) instead of a fixed name in resources/.
$goldenIso = Join-Path $work "$Image-$BuildId.iso"
$capIsoBlob = "ISOs/$Image/$Image-$BuildId.iso"

New-Item -ItemType Directory -Path $work -Force | Out-Null

Write-Host "==================================================================="
Write-Host " Image      : $Image   (build $BuildId)"
Write-Host " Base WIM   : $baseCont/$baseWimBlob  (edition '$edition')"
Write-Host " Bake role  : $bakeRole   ronin $roninOrg/$roninRepo@$roninBr"
Write-Host " Versions   : puppet $puppetV / git $gitV / openvox $openvoxV"
Write-Host " WindowsUpd : $(if ($winUpdate) { 'ON (full online patch pass)' } else { 'OFF (skipped)' })"
Write-Host " Output     : $(if ($isoEnabled) { "$goldenIso  ->  $capCont/$capIsoBlob" } else { "$goldenWim  ->  $capCont/$capBlob" })"
Write-Host " Stages     : $($Stages -join ', ')"
Write-Host "==================================================================="

# --- Auth: SP if creds present; else managed identity if nothing logged in ----
# azcopy reuses the az CLI identity (scripts set AZCOPY_AUTO_LOGIN_TYPE=AZCLI), so
# az must be logged in. On the build VM (headless) fall back to its managed identity.
#
# IMPORTANT: `az` writes routine diagnostics (incl. the "Please run 'az login'" notice)
# to stderr. Under this script's $ErrorActionPreference='Stop', WinPS 5.1 turns any
# native-command stderr into a TERMINATING NativeCommandError - even when redirected with
# 2>$null - so a harmless "am I logged in?" probe was aborting the whole build. Probe via
# exit code with the preference relaxed, and only hard-fail on a genuine login failure.
function Test-AzLoggedIn {
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'SilentlyContinue'
    try {
        az account show 1>$null 2>$null
        return ($LASTEXITCODE -eq 0)
    }
    finally { $ErrorActionPreference = $prev }
}

# Does a blob exist? Same stderr-under-Stop caveat as Test-AzLoggedIn (az writes
# diagnostics to stderr, which WinPS 5.1 turns into a terminating NativeCommandError
# under $ErrorActionPreference='Stop'), so probe with the preference relaxed.
function Test-BlobExists {
    param([string]$Acct, [string]$Container, [string]$Name)
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'SilentlyContinue'
    try {
        $r = az storage blob exists --account-name $Acct --container-name $Container --name $Name --auth-mode login --query exists -o tsv 2>$null
        return ("$r".Trim() -eq 'true')
    }
    finally { $ErrorActionPreference = $prev }
}

if ($env:AZ_CLIENT_ID -and $env:AZ_CLIENT_SECRET -and $env:AZ_TENANT) {
    Write-Host '== az login (service principal) =='
    $ErrorActionPreference = 'Continue'
    az login --service-principal -u $env:AZ_CLIENT_ID -p $env:AZ_CLIENT_SECRET --tenant $env:AZ_TENANT --only-show-errors | Out-Null
    $ErrorActionPreference = 'Stop'
    if (-not (Test-AzLoggedIn)) { throw 'az login (service principal) failed - no active account.' }
}
elseif (-not (Test-AzLoggedIn)) {
    # The build VM has a USER-assigned identity (no system-assigned), so bare
    # `az login --identity` fails - the UAMI client id must be passed explicitly
    # (az CLI >= 2.88 uses --client-id, not --username). Retry: on a freshly created
    # VM the identity/IMDS token endpoint can lag a bit behind first boot, and errors
    # are surfaced (not hidden) so a real failure is diagnosable in the build log.
    if (-not $IdentityClientId) {
        throw 'No active az session and no -IdentityClientId supplied; cannot authenticate on the build VM.'
    }
    Write-Host "== az login (user-assigned managed identity $IdentityClientId) =="
    $loggedIn = $false
    for ($attempt = 1; $attempt -le 6; $attempt++) {
        $ErrorActionPreference = 'Continue'
        $out = az login --identity --client-id $IdentityClientId 2>&1
        $rc = $LASTEXITCODE
        $ErrorActionPreference = 'Stop'
        if ($rc -eq 0 -and (Test-AzLoggedIn)) { $loggedIn = $true; break }
        Write-Warning "az login --identity attempt $attempt/6 failed (rc=$rc): $($out -join ' ')"
        Start-Sleep -Seconds 10
    }
    if (-not $loggedIn) { throw "az login (managed identity $IdentityClientId) failed after 6 attempts." }
    Write-Host '== az login OK =='
}

$ps = { param($f, $a) & powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $ScriptDir $f) @a; if ($LASTEXITCODE) { throw "$f failed rc=$LASTEXITCODE" } }

# --- Stage: plain (single-edition ISO export; no guest VM or Ronin) -------------
if ($Stages -contains 'plain') {
    $localSrcIso = Join-Path $work $baseIso
    & $ps 'download-wim.ps1' @('-Blob', "$baseCont/$baseIsoBlob", '-Dest', $localSrcIso, '-Account', $account)
    $extractArgs = @('-SourceIso', $localSrcIso, '-OutWim', $goldenWim, '-Edition', $edition)
    if ($drvInject) { $extractArgs += @('-DriverCabUrls', ($drvCabUrls -join '|')) }
    & $ps 'extract-wim-from-iso.ps1' $extractArgs
    & $ps 'add-post-install-to-wim.ps1' @('-Wim', $goldenWim)
    # Use the existing release-notes handoff; plain exports have source provenance,
    # without a Ronin software inventory.
    @("# $Image", '', "Source ISO: $baseIso", "Edition: $edition", "Build: $BuildId",
        'Plain ISO export; provisioning occurs at deployment.',
        "Driver packs: $(if ($drvInject) { $drvCabUrls -join ', ' } else { 'none' })") |
        Set-Content -LiteralPath $sbomMd -Encoding UTF8
}

# --- Stage: prep --------------------------------------------------------------
if ($Stages -contains 'prep') {
    Write-Host "`n### prep ########################################################"
    # Base WIM: download it if present. Otherwise, if the config names a fallback base.iso,
    # extract sources\install.wim from that ISO, save it as the base WIM (naming convention
    # <os>-base-install.wim), and cache it back to resources/WIMs/ so later bakes reuse it — so a WIM
    # bake can start from just an uploaded ISO.
    if (Test-BlobExists $account $baseCont $baseWimBlob) {
        & $ps 'download-wim.ps1' @('-Blob', "$baseCont/$baseWimBlob", '-Dest', $localBase, '-Account', $account)
    }
    elseif ($baseMarketplace) {
        Write-Host "  $baseCont/$baseWimBlob not present -> capturing it from the attached Marketplace disk ($baseMarketplace)"
        & $ps 'capture-marketplace-base.ps1' @('-OutWim', $localBase, '-Edition', $edition)
        Write-Host "  caching captured base WIM back to $baseCont/$baseWimBlob"
        & $ps 'upload-wim.ps1'               @('-Wim', $localBase, '-Container', $baseCont, '-Account', $account, '-BlobName', $baseWimBlob)
    }
    elseif ($baseIso) {
        Write-Host "  $baseCont/$baseWimBlob not present -> extracting it from $baseCont/$baseIsoBlob"
        $localSrcIso = Join-Path $work $baseIso
        & $ps 'download-wim.ps1'        @('-Blob', "$baseCont/$baseIsoBlob", '-Dest', $localSrcIso, '-Account', $account)
        & $ps 'extract-wim-from-iso.ps1' @('-SourceIso', $localSrcIso, '-OutWim', $localBase)
        Write-Host "  caching extracted base WIM back to $baseCont/$baseWimBlob"
        & $ps 'upload-wim.ps1'          @('-Wim', $localBase, '-Container', $baseCont, '-Account', $account, '-BlobName', $baseWimBlob)
        Remove-Item $localSrcIso -Force -ErrorAction SilentlyContinue
    }
    else {
        throw "$baseCont/$baseWimBlob not found and config/$Image.yaml has no base.marketplace or base.iso fallback to create it from."
    }

    if (-not $WinRMPassword) {
        # Portable random password (avoid the Windows-only System.Web assembly).
        $WinRMPassword = 'Aa1!' + [guid]::NewGuid().ToString('N') + [guid]::NewGuid().ToString('N').Substring(0, 12)
        Write-Host '  (generated a build-only WinRM password)'
    }
    if (Test-Path $vhdx) { Remove-Item $vhdx -Force }
    $prepArgs = @('-SourceWim', $localBase, '-OutVhdx', $vhdx, '-Edition', $edition, '-WinRMPassword', $WinRMPassword, '-ComputerName', 'nuc-bake')
    if ($drvInject) {
        Write-Host "  driver injection ON -> $($drvCabUrls.Count) cab(s):"
        $drvCabUrls | ForEach-Object { Write-Host "    $_" }
        # Join with '|' into ONE arg: PowerShell -File can't bind a real array param
        # (extra space-separated values spill onto positional params). prepare-base-vhdx splits it.
        $prepArgs += @('-InjectDrivers', '-DriverCabUrls', ($drvCabUrls -join '|'))
    }
    if ($extraUrls.Count -gt 0) {
        Write-Host "  staging $($extraUrls.Count) extra(s) -> C:\extras:"
        $extraUrls | ForEach-Object { Write-Host "    $_" }
        $prepArgs += @('-ExtrasUrls', ($extraUrls -join '|'))
    }
    if ($hostNetworkBootstrap) { $prepArgs += '-HostNetworkBootstrap' }
    & $ps 'prepare-base-vhdx.ps1' $prepArgs

    if (Get-VM -Name $vmName -ErrorAction SilentlyContinue) { Remove-VM -Name $vmName -Force }
    & $ps 'register-base-vm.ps1' @('-VmName', $vmName, '-Vhdx', $vhdx, '-SwitchName', $switch, '-Cpus', $cpus, '-MemoryStartupMB', $memMb)
}

# --- Stage: build -------------------------------------------------------------
if ($Stages -contains 'build') {
    Write-Host "`n### build #######################################################"
    if (-not $WinRMPassword) { throw 'build stage needs -WinRMPassword (the one used in prep).' }
    if (Test-Path $buildDir) { Remove-Item $buildDir -Recurse -Force }
    if (Test-Path $goldenWim) { Remove-Item $goldenWim -Force }
    # Packer builds the working VM (+ its RAM-sized memory file) under temp_path.
    $pkrTmp = Join-Path $work 'pkrtmp'
    New-Item -ItemType Directory -Path $pkrTmp -Force | Out-Null

    $payload = [IO.File]::Create((Join-Path $pkrTmp 'winrm-smoke.bin'))
    try { $payload.SetLength(16MB) } finally { $payload.Dispose() }

    # Keep credentials out of the variable file.
    $varFile = Join-Path $work 'build.pkrvars.hcl'
    @"
source_vm_name   = "$vmName"
switch_name      = "$switch"
winrm_username   = "packer"
cpus             = $cpus
memory_mb        = $memMb
ronin_org        = "$roninOrg"
ronin_repo       = "$roninRepo"
ronin_branch     = "$roninBr"
ronin_hash       = "$roninHash"
bake_role        = "$bakeRole"
puppet_version   = "$puppetV"
git_version      = "$gitV"
openvox_version  = "$openvoxV"
ronin_ext_src    = "$extSrc"
windows_update   = $($winUpdate.ToString().ToLower())
output_directory = "$($buildDir -replace '\\','/')"
temp_path        = "$($pkrTmp -replace '\\','/')"
output_wim       = "$($goldenWim -replace '\\','/')"
capture_name     = "$Image-$BuildId"
image_name       = "$Image"
build_id         = "$BuildId"
smoke_readiness = $($readinessGate.ToString().ToLowerInvariant())
sbom_path        = "$($sbomMd -replace '\\','/')"
"@ | Set-Content -Path $varFile -Encoding utf8

    # --- Boot watchdog --------------------------------------------------------
    # EVERY guest-initiated reboot on this Gen2 clone lands as a full power-OFF, not a
    # soft reboot (nested-virt reboot behavior, observed 2026-07-28 on both the
    # post-specialize reboot AND the mid-bake windows-restart provisioners). Packer
    # never restarts a VM that powered itself off, so it hangs at "Waiting for WinRM"
    # / "Waiting for machine to restart". Run a background watchdog that (re)starts the
    # clone whenever it is Off, for the WHOLE build, UNTIL the sysprep provisioner
    # announces its intended /shutdown (the 'WIM-WATCHDOG-STOP' marker emitted at the
    # top of sysprep-generalize.ps1, streamed by Packer into $pkrLog). After that the
    # power-off is expected and Packer captures the VHDX, so the watchdog must NOT
    # restart it.
    # The watchdog logs every state transition + restart it performs to $wdLog. It runs
    # in a background job, so that file is the ONLY record of what it did; on a build
    # failure we tail it, which tells us whether a "Timeout waiting for machine to
    # restart" was a guest that never came back up (watchdog restarted it, WinRM stayed
    # dead) or one the watchdog never touched (VM was Running the whole time).
    $cloneVm = 'packer-nuc'   # hyperv builder default vm_name = packer-<source name 'nuc'>
    $pkrLog  = Join-Path $work 'packer-build.log'
    # Written into run-build-task's dir when it exists (C:\win-hw-wim-build) so that script's
    # live uploader can stream it to blob and the GH job can tail it AS THE BUILD RUNS;
    # falls back to the work dir for standalone/dev runs where that dir doesn't exist.
    $wdDir  = 'C:\win-hw-wim-build'
    $wdLog  = if (Test-Path $wdDir) { Join-Path $wdDir 'boot-watchdog.log' } else { Join-Path $work 'boot-watchdog.log' }
    Remove-Item $pkrLog, $wdLog -Force -ErrorAction SilentlyContinue
    $watchdog = Start-Job -Name 'wim-boot-watchdog' -ScriptBlock {
        param($vm, $log, $wdLog, $guestUser, $guestPass, $hostNetworkBootstrap)
        $cred = [pscredential]::new($guestUser, (ConvertTo-SecureString $guestPass -AsPlainText -Force))
        $bakeIp = '192.168.234.10'
        function Write-Wd($msg) {
            "$([DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ')) $msg" |
                Add-Content -Path $wdLog -Encoding utf8 -ErrorAction SilentlyContinue
        }

        # --- Stall capture over PowerShell Direct ---------------------------------
        # When Packer stops making progress there is normally NO way to see what the guest
        # is doing: its network/WinRM are usually exactly what died (run 31428853582 sat 30
        # min in "Waiting for machine to restart" and we never learned whether Windows was
        # applying updates or was simply wedged). PowerShell Direct talks over the Hyper-V
        # VMBus, so it needs neither network nor WinRM - it works precisely when the normal
        # channels are gone. Record guest network, WinRM, and boot state in $wdLog.
        function Get-GuestSnapshot {
            Invoke-Command -VMName $vm -Credential $cred -ErrorAction Stop -ScriptBlock {
                $os = Get-CimInstance Win32_OperatingSystem
                "uptime: booted $($os.LastBootUpTime) (now $(Get-Date))"
                $pending = @(
                    'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending',
                    'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired'
                ) | Where-Object { Test-Path $_ }
                if ($pending) { "reboot pending: $($pending -join ', ')" } else { 'reboot pending: no' }
                'bake-bootstrap progress:'
                if (Test-Path -LiteralPath 'C:\bake\logs\bake-bootstrap.progress') {
                    Get-Content -LiteralPath 'C:\bake\logs\bake-bootstrap.progress' -Tail 12
                } else { '  <bootstrap did not write a start marker>' }
                'bake-network.log:'
                if (Test-Path 'C:\Windows\Temp\bake-network.log') {
                    Get-Content 'C:\Windows\Temp\bake-network.log' -Tail 30 | ForEach-Object { "  $_" }
                } else { '  <missing>' }
                'IPv4 addresses:'
                Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
                    Where-Object { $_.IPAddress -ne '127.0.0.1' } |
                    ForEach-Object { "  $($_.InterfaceAlias): $($_.IPAddress)/$($_.PrefixLength)" }
                'network profiles:'
                Get-NetConnectionProfile -ErrorAction SilentlyContinue |
                    ForEach-Object { "  $($_.InterfaceAlias): $($_.NetworkCategory)" }
                $winrm = Get-Service WinRM -ErrorAction SilentlyContinue
                "WinRM service: $($winrm.Status) (startup: $($winrm.StartType))"
                'WinRM listeners:'
                Get-ChildItem WSMan:\localhost\Listener -ErrorAction SilentlyContinue |
                    ForEach-Object { "  $($_.Name)" }
                'WinRM firewall rules:'
                Get-NetFirewallRule -DisplayName 'WinRM-HTTP-In-5985' -ErrorAction SilentlyContinue |
                    ForEach-Object {
                        $remote = ($_ | Get-NetFirewallAddressFilter -ErrorAction SilentlyContinue).RemoteAddress -join ','
                        "  enabled=$($_.Enabled) profile=$($_.Profile) remote=$remote"
                    }
                'recent events:'
                Get-WinEvent -MaxEvents 25 -ErrorAction SilentlyContinue -FilterHashtable @{
                    LogName = 'System', 'Application'; StartTime = (Get-Date).AddMinutes(-20)
                } | Sort-Object TimeCreated | ForEach-Object {
                    '  {0:HH:mm:ss} {1,-11} {2}: {3}' -f $_.TimeCreated, $_.LevelDisplayName, $_.ProviderName,
                    (($_.Message -split "`r?`n") | Select-Object -First 1)
                }
            }
        }
        function Start-GuestNetwork {
            $result = Invoke-Command -VMName $vm -Credential $cred -ErrorAction Stop -ArgumentList $bakeIp -ScriptBlock {
                param($ExpectedIp)
                $ErrorActionPreference = 'Stop'
                $helper = Join-Path $env:SystemRoot 'Setup\Scripts\set-bake-network.ps1'
                if (-not (Test-Path -LiteralPath $helper)) { throw 'Bake network helper is missing.' }
                $taskChannel = 'Microsoft-Windows-TaskScheduler/Operational'
                try {
                    if (-not (Get-WinEvent -ListLog $taskChannel).IsEnabled) {
                        & wevtutil.exe sl $taskChannel /e:true | Out-Null
                        if ($LASTEXITCODE) { throw 'wevtutil could not enable the task channel' }
                    }
                    $taskTrace = 'enabled'
                } catch { $taskTrace = 'unavailable' }
                $started = $false
                if (-not (Get-NetIPAddress -IPAddress $ExpectedIp -ErrorAction SilentlyContinue) -or
                    (Get-Service WinRM).Status -ne 'Running') {
                    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $helper | Out-Null
                    if ($LASTEXITCODE -ne 0) { throw "Bake network helper exit code $LASTEXITCODE." }
                    $started = $true
                }
                [pscustomobject]@{
                    Started = $started
                    HasIp = [bool](Get-NetIPAddress -IPAddress $ExpectedIp -ErrorAction SilentlyContinue)
                    WinRMRunning = (Get-Service WinRM).Status -eq 'Running'
                    TaskTrace = $taskTrace
                }
            }
            Write-Wd "Task Scheduler Operational log: $($result.TaskTrace)"
            if ($result.Started) { Write-Wd 'host network bootstrap: ran set-bake-network.ps1 over PowerShell Direct' }
            if (-not ($result.HasIp -and $result.WinRMRunning)) {
                return "guest reports static IP=$($result.HasIp), WinRM running=$($result.WinRMRunning)"
            }
            if (Test-NetConnection -ComputerName $bakeIp -Port 5985 -InformationLevel Quiet -WarningAction SilentlyContinue) {
                return "WinRM port reachable on $bakeIp"
            }
            return "guest has $bakeIp and WinRM is running, but the host cannot reach TCP 5985"
        }

        # PHASE 1 - stay HANDS-OFF until Packer has cloned+configured the VM and started it
        # once. StepCloneVM sets the CPU count + secure boot on the freshly-cloned (Off) VM;
        # if the watchdog Start-VMs it during that window those Set-VMProcessor/Set-VMFirmware
        # calls fail with "cannot be performed while the object is in its current state" and
        # the build dies at StepCloneVM (this was the intermittent ~50% clone flake). Wait
        # for Packer's own "Starting the virtual machine" (logged at StepRun, AFTER config).
        Write-Wd "watchdog started (vm=$vm); phase 1: waiting for Packer to start the VM"
        while ($true) {
            if (Test-Path $log) {
                if (Select-String -Path $log -Pattern 'WIM-WATCHDOG-STOP' -SimpleMatch -Quiet) {
                    Write-Wd 'sysprep marker seen during phase 1; exiting'
                    return
                }
                if (Select-String -Path $log -Pattern 'Starting the virtual machine' -SimpleMatch -Quiet) { break }
            }
            Start-Sleep -Seconds 3
        }
        # PHASE 2 - Packer has started the VM; now (re)start it on any guest-initiated
        # power-off until the sysprep provisioner announces its intended /shutdown.
        Write-Wd 'phase 2: restarting the VM on any guest-initiated power-off'
        $lastState = ''
        # Packer logs 'Starting the virtual machine' BEFORE its Start-VM completes, so phase 1
        # can break while the VM is still Off. Without this gate the very first phase-2 poll
        # would race Packer's own start: whichever Start-VM lands second dies with "failed to
        # change state / the operation cannot be performed while the object is in its current
        # state" and the build errors in ~3 min at StepStartVM. Only ever restart a VM we have
        # positively seen Running - that is what "guest-initiated power-off" means, and it makes
        # the watchdog incapable of fighting Packer's initial start.
        $hasRun = $false
        # Stall = Packer's log has not grown for this long. 10 min is well clear of the
        # normal quiet stretches (a WU pass or an AppX sweep logs nothing for minutes) while
        # still firing four times inside a 60m restart_timeout.
        $stallSec     = 600
        $maxSnapshots = 6      # bounded so a truly dead build can't fill the log
        $lastSize     = -1
        $lastGrowth   = [DateTime]::UtcNow
        $snapshots    = 0
        $bootstrapStatus = ''
        $nextBootstrap = [DateTime]::MinValue
        while ($true) {
            if ((Test-Path $log) -and (Select-String -Path $log -Pattern 'WIM-WATCHDOG-STOP' -SimpleMatch -Quiet)) {
                Write-Wd 'sysprep marker seen; hands off from here (the /shutdown is expected)'
                break
            }
            $v = Get-VM -Name $vm -ErrorAction SilentlyContinue
            $state = if ($v) { [string]$v.State } else { '<missing>' }
            if ($state -ne $lastState) { Write-Wd "VM state -> $state"; $lastState = $state }
            if ($v -and $v.State -eq 'Running') { $hasRun = $true }
            if ($v -and $v.State -eq 'Off') {
                if (-not $hasRun) {
                    Write-Wd 'VM is Off but has never been seen Running - leaving it to Packer (not racing its initial start)'
                }
                else {
                    Write-Wd 'VM is Off; issuing Start-VM'
                    Start-VM -Name $vm -ErrorAction SilentlyContinue
                }
            }

            if ($hostNetworkBootstrap -and $state -eq 'Running' -and [DateTime]::UtcNow -ge $nextBootstrap -and
                (Test-Path $log) -and (Select-String -Path $log -Pattern 'Waiting for WinRM to become available' -SimpleMatch -Quiet)) {
                $nextBootstrap = [DateTime]::UtcNow.AddSeconds(15)
                try {
                    $outcome = Start-GuestNetwork
                    if ($outcome -eq "WinRM port reachable on $bakeIp") { $hostNetworkBootstrap = $false }
                } catch {
                    $errorId = $_.FullyQualifiedErrorId -replace '[^\w.,-]', ''
                    $outcome = "PowerShell Direct probe failed ($errorId)"
                }
                if ($outcome -ne $bootstrapStatus) {
                    Write-Wd "host network bootstrap: $outcome"
                    $bootstrapStatus = $outcome
                }
            }

            $size = if (Test-Path $log) { (Get-Item $log -ErrorAction SilentlyContinue).Length } else { 0 }
            if ($size -ne $lastSize) { $lastSize = $size; $lastGrowth = [DateTime]::UtcNow }
            elseif ((([DateTime]::UtcNow - $lastGrowth).TotalSeconds -ge $stallSec) -and $v -and $v.State -eq 'Running') {
                $lastGrowth = [DateTime]::UtcNow   # re-arm regardless of the outcome below
                if ($snapshots -ge $maxSnapshots) {
                    Write-Wd "stalled again; snapshot cap ($maxSnapshots) reached, not capturing further"
                }
                else {
                    $snapshots++
                    # ${...} around the trailing var: "$maxSnapshots:" parses the ':' as a
                    # scope/drive separator and fails at parse time.
                    Write-Wd "no Packer output for $([int]($stallSec / 60)) min and the VM is Running - PowerShell Direct snapshot $snapshots/${maxSnapshots}:"
                    try { Get-GuestSnapshot | ForEach-Object { Write-Wd "  $_" } }
                    catch {
                        # Itself diagnostic: 'credential invalid' means the guest is mid-boot
                        # or the account is gone, not that PS Direct is broken.
                        Write-Wd "  PowerShell Direct snapshot failed: $($_.Exception.Message)"
                    }
                }
            }
            Start-Sleep -Seconds 6
        }
    } -ArgumentList $cloneVm, $pkrLog, $wdLog, 'packer', $WinRMPassword, $hostNetworkBootstrap

    $probe = [scriptblock]::Create((Get-Content -LiteralPath (Join-Path $ScriptDir 'get-winrm-smoke-state.ps1') -Raw))
    $monitor = Start-Job -ArgumentList $cloneVm, $WinRMPassword, $probe.ToString() -ScriptBlock {
        param($Name, $Password, $Body)
        $credential = [pscredential]::new('packer', (ConvertTo-SecureString $Password -AsPlainText -Force))
        $probe = [scriptblock]::Create($Body)
        $previous = ''
        while ($true) {
            try {
                if ((Get-VM -Name $Name -ErrorAction Stop).State -eq 'Running') {
                    $line = Invoke-Command -VMName $Name -Credential $credential -ScriptBlock $probe -ErrorAction Stop
                    if ($line -ne $previous) {
                        Write-Output "$([datetime]::UtcNow.ToString('o')) GUEST $line"
                        $previous = $line
                    }
                }
            } catch {
                $id = $_.FullyQualifiedErrorId -replace '[^\w.,-]', ''
                if ($previous -ne $id) {
                    Write-Output "$([datetime]::UtcNow.ToString('o')) GUEST sample unavailable ($id)"
                    $previous = $id
                }
            }
            Start-Sleep -Seconds 4
        }
    }

    $previousWinrmPassword = [Environment]::GetEnvironmentVariable('PKR_VAR_winrm_password', 'Process')
    $diagnosticCredential = [pscredential]::new('packer', (ConvertTo-SecureString $WinRMPassword -AsPlainText -Force))
    function Write-SmokeDiagnostics([string] $Label) {
        try {
            & (Join-Path $ScriptDir 'winrm-smoke-host.ps1') -Phase $Label -Credential $diagnosticCredential -VmName $cloneVm
        }
        catch { Write-Host "$Label snapshot unavailable ($($_.FullyQualifiedErrorId -replace '[^\w.,-]', ''))" }
    }
    Push-Location $Root
    try {
        $env:PKR_VAR_winrm_password = $WinRMPassword
        # Pass the DIRECTORY (.), not a single file: `packer build foo.pkr.hcl` loads
        # only that file and ignores variables.pkr.hcl, so var.* declarations go missing.
        & packer init .; if ($LASTEXITCODE) { throw "packer init rc=$LASTEXITCODE" }
        # Tee Packer's output to $pkrLog so the watchdog can see the sysprep marker.
        # (Tee-Object is a cmdlet, so $LASTEXITCODE still reflects packer's exit code.)
        # -on-error=abort leaves the failed VM + dirs in place so the bake (esp. the
        # puppet apply) can be inspected / iterated via PowerShell Direct instead of a
        # ~40-min rebuild. Successful runs still clean up normally.
        $required = foreach ($phase in 'before','after') {
            foreach ($check in 'elevated','large upload') { "WINRM-SMOKE $phase reboot $check OK at " }
        }
        $seen = [Collections.Generic.HashSet[string]]::new()
        & packer version
        & packer build -on-error=abort -var-file="$varFile" . 2>&1 | ForEach-Object {
            Receive-Job -Job $monitor -ErrorAction SilentlyContinue | Write-Host
            "$([datetime]::UtcNow.ToString('o')) $_"
            foreach ($marker in $required) {
                if ("$_".Contains($marker)) { [void]$seen.Add($marker) }
            }
        } | Tee-Object -FilePath $pkrLog
        $packerExit = $LASTEXITCODE
        if ($packerExit) {
            Write-SmokeDiagnostics 'FAILURE'
            throw "Packer smoke failed (exit $packerExit)."
        }
        $missing = @($required | Where-Object { -not $seen.Contains($_) })
        if ($missing.Count) { throw "Packer exited without required guest checkpoints: $($missing -join ', ')" }
    }
    finally {
        [Environment]::SetEnvironmentVariable('PKR_VAR_winrm_password', $previousWinrmPassword, 'Process')
        Pop-Location
        Stop-Job -Job $monitor -ErrorAction SilentlyContinue
        Receive-Job -Job $monitor -ErrorAction SilentlyContinue | Write-Host
        Remove-Job -Job $monitor -Force -ErrorAction SilentlyContinue
        if ($watchdog) { Stop-Job $watchdog -ErrorAction SilentlyContinue; Remove-Job $watchdog -Force -ErrorAction SilentlyContinue }
        if (Test-Path -LiteralPath $varFile) { Remove-Item -LiteralPath $varFile -Force -ErrorAction Stop }
    }
    Write-Host 'WINRM-SMOKE PASSED before and after reboot'
    return
}

# --- Stage: publish -----------------------------------------------------------
if ($Stages -contains 'publish') {
    Write-Host "`n### publish #####################################################"
    if (-not (Test-Path $goldenWim)) { throw "no captured WIM to publish at $goldenWim (run build first, or pass the matching -BuildId)." }
    & $ps 'upload-wim.ps1' @('-Wim', $goldenWim, '-Container', $capCont, '-Account', $account, '-BlobName', $capBlob)
    Write-Host "== Published $capCont/$capBlob =="

    # Release notes / SBOM alongside the WIM. az (not azcopy) because this is a ~10 KB
    # file with no .sha256 sidecar, and az is already logged in as the UAMI - same call
    # shape run-build-task.ps1 uses for its _status blobs.
    # Best-effort: a missing or unpublishable SBOM must not fail a build that produced a
    # good WIM, but it IS reported loudly so it can't rot unnoticed.
    if (Test-Path $sbomMd) {
        foreach ($dest in @($sbomBlob, $sbomRunBlob)) {
            az storage blob upload --account-name $account --container-name $capCont --name $dest --file $sbomMd --overwrite --auth-mode login --only-show-errors -o none
            if ($LASTEXITCODE -eq 0) { Write-Host "== Published $capCont/$dest ==" }
            else { Write-Warning "release notes upload FAILED (rc=$LASTEXITCODE): $capCont/$dest" }
        }
    }
    else { Write-Warning "no release notes at $sbomMd - the SBOM will be missing for this build" }
}

# --- Stage: iso (requirement-bypass Win11 ISO) --------------------------------
# Standalone from prep/build/publish (run with -Stages iso). Downloads the base Win11
# ISO from resources/ISOs/ (the SOURCE), injects the LabConfig/MoSetup requirement-bypass
# autounattend, and uploads the repackaged bootable ISO (+ .sha256) to
# captured/ISOs/<image>/<image>-<buildid>.iso (same naming as the golden WIMs). NOT a ronin base image.
if ($Stages -contains 'iso') {
    Write-Host "`n### iso #########################################################"
    $localSrcIso = Join-Path $work $baseIso
    & $ps 'download-wim.ps1' @('-Blob', "$baseCont/$baseIsoBlob", '-Dest', $localSrcIso, '-Account', $account)
    # oscdimg (ADK Deployment Tools) is needed to repackage a bootable ISO and isn't native;
    # pull it from our blob (resources/tools) instead of the MS CDN at build time.
    & $ps 'ensure-oscdimg.ps1' @('-Account', $account)
    # create-iso runs the config's scripts: (inject-library names) against the media before oscdimg,
    # and (if drivers.inject) DISM-injects the config's drivers.cabs into boot.wim + install.wim.
    $isoArgs = @('-SourceIso', $localSrcIso, '-OutIso', $goldenIso, '-Label', $isoLabel, '-InjectScripts', ($scripts -join ','), '-Account', $account)
    if ($drvInject) {
        Write-Host "  iso driver injection ON -> $($drvCabUrls.Count) pack(s)"
        $isoArgs += @('-DriverZips', ($drvCabUrls -join '|'))
    }
    & $ps 'create-iso.ps1' $isoArgs
    & $ps 'upload-wim.ps1'   @('-Wim', $goldenIso, '-Container', $capCont, '-Account', $account, '-BlobName', $capIsoBlob)
    Write-Host "== Published $capCont/$capIsoBlob (Win11 ISO; injected: $($scripts -join ', ')) =="
}

# --- Cleanup ------------------------------------------------------------------
if (-not $KeepArtifacts -and ($Stages -contains 'build')) {
    Write-Host "`n== Cleanup (VM + VHDX + build dir; pass -KeepArtifacts to retain) =="
    if (Get-VM -Name $vmName -ErrorAction SilentlyContinue) { Remove-VM -Name $vmName -Force }
    foreach ($p in @($vhdx, $buildDir)) { if (Test-Path $p) { Remove-Item $p -Recurse -Force -ErrorAction SilentlyContinue } }
}

Write-Host "`n== DONE: $Image ($BuildId) =="
