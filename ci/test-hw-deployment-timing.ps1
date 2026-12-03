$ErrorActionPreference = 'Stop'
$deployRoot = Join-Path (Split-Path -Parent $PSScriptRoot) 'provisioners/windows/MDC1Windows'
foreach ($pair in @(
    @{ file = 'OS-deploy.ps1'; name = 'Save-DeploymentTiming' },
    @{ file = 'Get-Bootstrap.ps1'; name = 'Save-DeploymentBootstrapStart' },
    @{ file = 'bootstrap.ps1'; name = 'Publish-DeploymentTiming' }
)) {
    $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile(
        (Join-Path $deployRoot $pair.file), [ref]$null, [ref]$errors)
    if ($errors.Count) { throw ($errors | Out-String) }
    $definition = $ast.Find({
        param($node)
        $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $pair.name
    }, $false)
    . ([scriptblock]::Create($definition.Extent.Text))
}

function Write-Log {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidOverwritingBuiltInCmdlets', '', Justification = 'Stub the bootstrap event sink.')]
    param($Message)
    $script:events += $Message
}

$dir = New-Item -ItemType Directory -Path (Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid()))
try {
    $path = Join-Path $dir.FullName 'deploy-timing.json'
    $script:events = @()
    Save-DeploymentBootstrapStart '2026-12-02T21:13:00Z' -Path $path
    Publish-DeploymentTiming -Path $path
    if ((Test-Path -LiteralPath $path) -or $script:events.Count) { throw 'A legacy install must not emit timing.' }

    foreach ($method in 'setup', 'dism') {
        $timing = [ordered]@{
            deployment_id = [guid]::NewGuid().ToString()
            node = 't-nuc12-003'
            pool = 'win11-64-24h2-hw-ref-alpha'
            image = 'win11-24H2-NUC-01-16-2025'
            winpe_start_utc = '2026-12-02T21:00:00Z'
            install_start_utc = '2026-12-02T21:03:00Z'
            install_method = $method
            media_cache_hit = ($method -eq 'dism')
        }
        if (-not $timing.media_cache_hit) {
            $timing.media_copy_start_utc = '2026-12-02T21:00:30Z'
            $timing.media_copy_end_utc = '2026-12-02T21:02:00Z'
        }
        else {
            $timing.image_applied_utc = '2026-12-02T21:05:00Z'
            $timing.winpe_reboot_utc = '2026-12-02T21:05:10Z'
        }
        Save-DeploymentTiming $timing -Path $path
        Save-DeploymentBootstrapStart '2026-12-02T21:13:00Z' -Path $path
        Save-DeploymentBootstrapStart '2026-12-02T21:15:00Z' -Path $path
        Publish-DeploymentTiming -Path $path
        $message = $script:events[-1]
        if ($message -notlike 'DeployTiming :: *') { throw 'Missing deployment timing event.' }
        $record = ($message -replace '^DeployTiming :: ', '') | ConvertFrom-Json
        foreach ($key in $timing.Keys) {
            $expected = $timing[$key]
            if ($key.EndsWith('_utc')) {
                if ([datetimeoffset]$record.$key -ne [datetimeoffset]$expected) { throw "Wrong timestamp for $key." }
            }
            elseif ($record.$key -ne $expected) { throw "Wrong value for $key." }
        }
        if ([datetimeoffset]$record.bootstrap_start_utc -ne [datetimeoffset]'2026-12-02T21:13:00Z') {
            throw 'A bootstrap retry or later deployment changed the first launcher timestamp.'
        }
        if ($timing.media_cache_hit -and $record.media_copy_start_utc) { throw 'Cached media inherited old copy times.' }
    }

    Set-Content -LiteralPath $path -Value 'invalid json'
    Save-DeploymentBootstrapStart '2026-12-02T21:13:00Z' -Path $path 3>$null
    Publish-DeploymentTiming -Path $path 3>$null
    if ($script:events.Count -ne 2) { throw 'Invalid timing data emitted a deployment event.' }
    Save-DeploymentTiming $timing -Path $dir.FullName 3>$null
}
finally { Remove-Item -LiteralPath $dir.FullName -Recurse -Force }
'Hardware deployment timing checks passed.'
