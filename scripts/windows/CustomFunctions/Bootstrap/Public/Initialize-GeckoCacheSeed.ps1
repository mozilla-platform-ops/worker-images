function Initialize-GeckoCacheSeed {
    $ErrorActionPreference = 'Stop'

    if ($env:GECKO_SEED_LEVEL -notin @('1', '3')) { throw 'Invalid cache level' }
    if ([Security.Principal.WindowsIdentity]::GetCurrent().User.Value -ne 'S-1-5-18') {
        throw 'Build image seeds as SYSTEM so new cache files have the correct owner'
    }
    if (Get-Service worker-runner -ErrorAction SilentlyContinue | Where-Object Status -eq 'Running') {
        throw 'Stop worker-runner before building the image seed'
    }
    $stateFile = 'C:\worker-runner\directory-caches.json'
    if (Test-Path -LiteralPath $stateFile) {
        throw 'Build seeds on a fresh image without Generic Worker cache state'
    }
    $git = 'C:\Program Files\Git\cmd\git.exe'
    $env:GIT_CONFIG_NOSYSTEM = '1'
    $env:GIT_CONFIG_GLOBAL = 'NUL'
    $env:GIT_TERMINAL_PROMPT = '0'
    $temp = Join-Path ([IO.Path]::GetTempPath()) ('.gecko-seed-' + [guid]::NewGuid())
    $null = New-Item -ItemType Directory -Path $temp
    try {
        $tc = 'https://firefox-ci-tc.services.mozilla.com/api'
        $null = Invoke-DownloadWithRetry -Url "$tc/index/v1/task/gecko.v2.autoland.latest.taskgraph.decision" -Path "$temp\decision.json"
        $decision = (Get-Content -Raw "$temp\decision.json" | ConvertFrom-Json).taskId
        $null = Invoke-DownloadWithRetry -Url "$tc/queue/v1/task/$decision/artifacts/public/parameters.yml" -Path "$temp\parameters.yml"
        $revision = [regex]::Match((Get-Content -Raw "$temp\parameters.yml"), '(?m)^head_git_rev:\s*([0-9a-f]{40})\s*$').Groups[1].Value
        if (-not $revision) { throw "No autoland Git revision in decision $decision" }
        $null = Invoke-DownloadWithRetry -Url "$tc/queue/v1/task/$decision/artifacts/public/run-task-git" -Path "$temp\run-task-git"
        $hash = (Get-FileHash -Algorithm SHA256 -LiteralPath "$temp\run-task-git").Hash.ToLowerInvariant()
        $name = "gecko-level-$env:GECKO_SEED_LEVEL-checkouts-git-shallow-v3-$($hash.Substring(0, 20))"
        $cache = Join-Path 'C:\caches' $name
        New-GitSeed $revision 'https://github.com/mozilla-firefox/firefox' $cache
        $state = @{ $name = @(@{ key = $name; location = $cache; created = [DateTime]::UtcNow.ToString('o') }) }
        Write-SeedState $state $stateFile
    }
    finally {
        Remove-Item -LiteralPath $temp -Recurse -Force
    }
}
