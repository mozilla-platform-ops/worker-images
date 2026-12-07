$ErrorActionPreference = 'Stop'
. ./bin/WorkerImages/Public/ConvertFrom-Yaml.ps1
. ./bin/WorkerImages/Public/New-AzSharedWorkerImage.ps1

$check = @{ calls = @(); directory = ''; fail = '' }
function packer {
    $check.calls += $args[0]
    $check.directory = $env:PKR_VAR_upload_directory
    if (-not (Test-Path "$($check.directory)/Bootstrap.zip") -or
        -not (Test-Path "$($check.directory)/tests.zip")) {
        throw 'Packer started without both upload archives.'
    }
    if ($args[0] -eq 'build') {
        $regions = @($env:PKR_VAR_replication_regions | ConvertFrom-Json)
        $defaults = (ConvertFrom-Yaml (Get-Content config/windows_production_defaults.yaml -Raw)).azure.locations
        if (Compare-Object $defaults $regions) { throw "Replication defaults not passed to Packer: $regions" }
        if (($args -contains '-force') -ne ($env:PKR_VAR_config -like '*alpha*')) {
            throw 'The image overwrite policy changed.'
        }
        Expand-Archive "$($check.directory)/Bootstrap.zip" "$($check.directory)/Modules"
        Expand-Archive "$($check.directory)/tests.zip" "$($check.directory)/Tests"
        foreach ($pair in @(
            @('scripts/windows/CustomFunctions/Bootstrap', "$($check.directory)/Modules/Bootstrap"),
            @('tests/win', "$($check.directory)/Tests")
        )) {
            $source = (Resolve-Path $pair[0]).Path
            $files = @(Get-ChildItem $source -File -Recurse -Force)
            if ($files.Count -ne @(Get-ChildItem $pair[1] -File -Recurse -Force).Count) {
                throw "Archive file count changed: $source"
            }
            foreach ($file in $files) {
                $relative = [IO.Path]::GetRelativePath($source, $file.FullName)
                $copy = Join-Path $pair[1] $relative
                if ((Get-FileHash $file.FullName).Hash -ne (Get-FileHash $copy).Hash) {
                    throw "Archive changed a file: $relative"
                }
            }
        }
    }
    $global:LASTEXITCODE = if ($args[0] -eq $check.fail) { 7 } else { 0 }
}

foreach ($case in @(
    @('win11-64-25h2-alpha', '', ''),
    @('trusted-win2025-64-24h2', '', ''),
    @('trusted-win2025-64-24h2', '', '2026-07-05'),
    @('win11-64-25h2-alpha', 'init', ''),
    @('win11-64-25h2-alpha', 'build', '')
)) {
    $check.calls = @()
    $check.fail = $case[1]
    $env:IMAGE_BUILD_DATE = $case[2]
    $env:PKR_VAR_upload_directory = 'previous-value'
    $failure = $null
    $before = (Get-Date).ToUniversalTime().ToString('yyyy.MM.dd')
    try {
        New-AzSharedWorkerImage -Key $case[0] 6>$null
    } catch { $failure = $_ }
    if ($case[1]) {
        if (-not $failure -or $failure.ToString() -notlike "packer $($case[1]) failed with exit code 7*") {
            throw "Expected the native Packer failure, got: $failure"
        }
    } elseif ($failure) { throw $failure }
    if ($case[0] -like '*alpha*') {
        if ($env:PKR_VAR_sharedimage_version -ne '1.0.0') { throw 'Alpha image version changed.' }
    } elseif ($case[2]) {
        if ($env:PKR_VAR_sharedimage_version -ne '2026.07.05') {
            throw "Expected the supplied build date, got $env:PKR_VAR_sharedimage_version"
        }
    } elseif ($env:PKR_VAR_sharedimage_version -notin @($before, (Get-Date).ToUniversalTime().ToString('yyyy.MM.dd'))) {
        throw "Expected a UTC build-date gallery version, got $env:PKR_VAR_sharedimage_version"
    }
    $expectedCalls = if ($case[1] -eq 'init') { 'init' } else { 'init,build' }
    if (($check.calls -join ',') -ne $expectedCalls) { throw 'Wrong Packer call sequence.' }
    if (Test-Path $check.directory) { throw 'Upload archives were not removed.' }
    if ($env:PKR_VAR_upload_directory -ne 'previous-value') { throw 'Upload environment was not restored.' }
}
$global:LASTEXITCODE = 0
Write-Host 'Archive contents, overwrite policy, Packer failures, and cleanup passed.'
