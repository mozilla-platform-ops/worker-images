function Invoke-SeedGit {
    & $git @args
    if ($LASTEXITCODE -ne 0) { throw "Git seed command failed: $args" }
}

function New-GitSeed($Revision, $Source, $Cache) {
    if ($Revision -cnotmatch '^[0-9a-f]{40}$') { throw 'Use a full Git revision' }
    if (Test-Path -LiteralPath $Cache) { throw "Cache already exists: $Cache" }
    $repo = Join-Path $Cache 'src'
    Invoke-SeedGit init $repo | Out-Host
    Invoke-SeedGit -C $repo remote add origin $Source
    Invoke-SeedGit -C $repo fetch --progress --no-tags --depth=1 origin $Revision | Out-Host
    Invoke-SeedGit -C $repo update-ref HEAD $Revision
    [IO.File]::WriteAllText("$repo/.git/worker-image-seed", "$Revision`n")
}

function Write-SeedState($State, $StateFile) {
    $parent = Split-Path -Parent $StateFile
    $null = New-Item -ItemType Directory -Path $parent -Force
    $pending = Join-Path $parent ('.seed-state-' + [guid]::NewGuid())
    try {
        [IO.File]::WriteAllText($pending, ($State | ConvertTo-Json -Depth 5))
        # The two-argument Move refuses to replace existing worker state.
        [IO.File]::Move($pending, $StateFile)
    }
    finally {
        if (Test-Path -LiteralPath $pending) { Remove-Item -LiteralPath $pending -Force }
    }
}
