[CmdletBinding()]
param(
    [Parameter(Mandatory)] [ValidatePattern('^[a-z0-9][a-z0-9-]+$')] [string] $Image,
    [Parameter(Mandatory)] [string] $StagingRoot,
    [Parameter(Mandatory)] [guid] $TenantId,
    [Parameter(Mandatory)] [string] $CredentialPath
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

# Export-Clixml encrypts PSCredential passwords for the task's Windows account and host.
$credential = Import-Clixml -LiteralPath $CredentialPath
if ($credential -isnot [pscredential]) { throw 'Expected an Entra app PSCredential.' }
$appId = [guid]$credential.UserName
$azcopy = Get-Command azcopy -ErrorAction Stop
$root = (Get-Item -LiteralPath $StagingRoot).FullName
$url = "https://hardwareimaging.blob.core.windows.net/captured/WIMs/$Image"
$namePattern = '^' + [regex]::Escape($Image) + '-[a-zA-Z0-9][a-zA-Z0-9._-]*\.wim\.sha256$'

$lockPath = Join-Path $root ".$Image.lock"
$lock = [IO.File]::Open($lockPath, 'OpenOrCreate', 'ReadWrite', 'None')
$partial = Join-Path $root ".$Image.partial"
$auth = @{
    AZCOPY_AUTO_LOGIN_TYPE = 'SPN'
    AZCOPY_TENANT_ID = "$TenantId"
    AZCOPY_SPA_APPLICATION_ID = "$appId"
    AZCOPY_SPA_CLIENT_SECRET = $credential.GetNetworkCredential().Password
}
$previous = @{}
try {
    foreach ($name in $auth.Keys) {
        $previous[$name] = [Environment]::GetEnvironmentVariable($name, 'Process')
        [Environment]::SetEnvironmentVariable($name, $auth[$name], 'Process')
    }

    $listing = & $azcopy list "$url/" --properties=LastModifiedTime --output-type=json
    if ($LASTEXITCODE -ne 0) { throw "AzCopy list failed (exit $LASTEXITCODE)." }
    $inventory = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::Ordinal)
    foreach ($line in $listing) {
        $message = ConvertFrom-Json -InputObject $line
        if ($message.MessageType -eq 'ListObject') {
            $item = ConvertFrom-Json -InputObject $message.MessageContent
            $inventory[$item.Path] = $item
        }
    }
    $latest = $inventory.Values | Where-Object {
        $_.Path -cmatch $namePattern -and $inventory.ContainsKey([IO.Path]::GetFileNameWithoutExtension($_.Path))
    } | Sort-Object @{ Expression = { [datetimeoffset]$_.LastModifiedTime }; Descending = $true }, Path |
        Select-Object -First 1
    if (-not $latest) {
        Write-Host "No checksummed WIMs found for $Image."
        return
    }

    $wimName = [IO.Path]::GetFileNameWithoutExtension($latest.Path)
    $final = Join-Path $root ([IO.Path]::GetFileNameWithoutExtension($wimName))
    if (Test-Path -LiteralPath $final) {
        if ((Test-Path -LiteralPath (Join-Path $final $wimName) -PathType Leaf) -and
            (Test-Path -LiteralPath (Join-Path $final $latest.Path) -PathType Leaf)) {
            Write-Host "Already staged: $final"
            return
        }
        throw "Incomplete staging folder exists: $final"
    }

    if (Test-Path -LiteralPath $partial) { Remove-Item -LiteralPath $partial -Recurse -Force }
    New-Item -ItemType Directory -Path $partial | Out-Null
    foreach ($leaf in @($latest.Path, $wimName)) {
        & $azcopy copy "$url/$leaf" (Join-Path $partial $leaf) --overwrite=false
        if ($LASTEXITCODE -ne 0) { throw "AzCopy download failed for $leaf (exit $LASTEXITCODE)." }
    }

    $checksum = (Get-Content -LiteralPath (Join-Path $partial $latest.Path) -Raw).Trim()
    if ($checksum -notmatch ('^([0-9a-f]{64})\s+' + [regex]::Escape($wimName) + '$')) {
        throw "Invalid checksum sidecar: $($latest.Path)"
    }
    $expected = $Matches[1]
    $actual = (Get-FileHash -LiteralPath (Join-Path $partial $wimName) -Algorithm SHA256).Hash
    if ($actual -ne $expected) { throw "SHA-256 mismatch for $wimName (expected $expected, got $actual)." }

    # A same-volume rename makes the WIM and sidecar visible together.
    [IO.Directory]::Move($partial, $final)
    Write-Host "Verified and staged: $final"
}
finally {
    try {
        foreach ($name in $previous.Keys) {
            [Environment]::SetEnvironmentVariable($name, $previous[$name], 'Process')
        }
        if (Test-Path -LiteralPath $partial) { Remove-Item -LiteralPath $partial -Recurse -Force }
    }
    finally {
        $lock.Dispose()
    }
}
