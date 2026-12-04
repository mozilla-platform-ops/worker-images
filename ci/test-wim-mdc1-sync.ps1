$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$sync = Join-Path $PSScriptRoot '../provisioners/windows/win-hw-wim/scripts/sync-mdc1-wim.ps1'
$root = Join-Path ([IO.Path]::GetTempPath()) "wim-sync-$([guid]::NewGuid())"
$image = 'win11-24h2-hw-test'
$fixtureState = @{ Version = "$image-2"; Copies = 0; BadChecksum = $false }

function azcopy {
    $global:LASTEXITCODE = 0
    if ($env:AZCOPY_AUTO_LOGIN_TYPE -ne 'SPN' -or $env:AZCOPY_SPA_CLIENT_SECRET -ne 'mock') {
        throw 'AzCopy did not receive the downloader identity.'
    }
    if ($args[0] -eq 'list') {
        foreach ($item in @(
            @{ Path = "$($fixtureState.Version).wim"; LastModifiedTime = '2026-12-03T11:59:00Z' }
            @{ Path = "$($fixtureState.Version).wim.sha256"; LastModifiedTime = '2026-12-03T12:00:00Z' }
            @{ Path = "$image-old.wim"; LastModifiedTime = '2026-12-02T11:59:00Z' }
            @{ Path = "$image-old.wim.sha256"; LastModifiedTime = '2026-12-02T12:00:00Z' }
            @{ Path = "$image-unfinished.wim"; LastModifiedTime = '2026-12-04T12:00:00Z' }
            @{ Path = "$image-orphaned.wim.sha256"; LastModifiedTime = '2026-12-04T12:00:00Z' }
            @{ Path = "subdir/$image-wrong.wim"; LastModifiedTime = '2026-12-04T11:59:00Z' }
            @{ Path = "subdir/$image-wrong.wim.sha256"; LastModifiedTime = '2026-12-04T12:00:00Z' }
        )) {
            @{ MessageType = 'ListObject'; MessageContent = ($item | ConvertTo-Json -Compress) } | ConvertTo-Json -Compress
        }
        return
    }
    if ($args[0] -ne 'copy' -or $args[1] -notlike "*/$($fixtureState.Version).wim*") {
        throw "Unexpected AzCopy operation: $args"
    }
    $fixtureState.Copies++
    if ($args[1].EndsWith('.sha256')) {
        $hash = if ($fixtureState.BadChecksum) { '0' * 64 } else { $fixtureState.Hash }
        "$hash  $($fixtureState.Version).wim" | Set-Content -LiteralPath $args[2]
    } else {
        Copy-Item -LiteralPath $fixtureState.File -Destination $args[2]
    }
}

New-Item -ItemType Directory -Path $root | Out-Null
try {
    $credentialPath = Join-Path $root 'credential.xml'
    $credential = [pscredential]::new([string][guid]::NewGuid(), (ConvertTo-SecureString 'mock' -AsPlainText -Force))
    $credential | Export-Clixml -LiteralPath $credentialPath
    $fixtureState.File = Join-Path $root 'fixture'
    'test WIM contents' | Set-Content -LiteralPath $fixtureState.File
    $fixtureState.Hash = (Get-FileHash -LiteralPath $fixtureState.File).Hash
    $params = @{ Image = $image; StagingRoot = $root; TenantId = [guid]::NewGuid(); CredentialPath = $credentialPath }
    $originalAuth = $env:AZCOPY_AUTO_LOGIN_TYPE

    & $sync @params
    $verified = Join-Path $root $fixtureState.Version
    $wim = Join-Path $verified "$($fixtureState.Version).wim"
    if (-not (Test-Path -LiteralPath "$wim.sha256") -or (Get-FileHash -LiteralPath $wim).Hash -ne $fixtureState.Hash) {
        throw 'The verified WIM and checksum were not staged together.'
    }
    & $sync @params
    if ($fixtureState.Copies -ne 2) { throw 'A staged WIM was downloaded again.' }

    $fixtureState.Version = "$image-3"
    $fixtureState.BadChecksum = $true
    try {
        & $sync @params
        throw 'A corrupt WIM was accepted.'
    } catch {
        if ($_ -notlike '*SHA-256 mismatch*') { throw }
    }
    if ((Test-Path -LiteralPath (Join-Path $root $fixtureState.Version)) -or
        (Test-Path -LiteralPath (Join-Path $root ".$image.partial")) -or
        -not (Test-Path -LiteralPath $verified)) {
        throw 'The checksum failure changed the verified staging directory or left a partial download.'
    }
    if ($env:AZCOPY_AUTO_LOGIN_TYPE -ne $originalAuth) { throw 'AzCopy auth leaked into the caller.' }

    $fixtureState.BadChecksum = $false
    & $sync @params
    if (-not (Test-Path -LiteralPath (Join-Path $root $fixtureState.Version))) { throw 'Retry failed.' }
}
finally {
    Remove-Item -LiteralPath $root -Recurse -Force
}
Write-Host 'MDC1 WIM sync checks passed.'
