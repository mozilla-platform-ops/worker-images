Describe "Task storage configuration" {
    It "Configures direct task and cache paths" {
        $config = Get-Content 'C:\worker-runner\runner.yml' -Raw | ConvertFrom-Yaml
        $workVolume = (Get-ItemProperty 'HKLM:\SOFTWARE\Mozilla\ronin_puppet' -ErrorAction Stop).work_volume
        $tasksDir = if ($workVolume -eq 1) { 'D:\tasks' } else { 'C:\Users' }
        $drive = if ($workVolume -eq 1) { 'D:' } else { 'C:' }
        $config.workerConfig.tasksDir | Should -BeExactly $tasksDir
        if ($workVolume -eq 1) {
            'C:\ProgramData\PuppetLabs\ronin\configure_work_volume.ps1' | Should -Exist
        }
        $config.workerConfig.cachesDir | Should -BeExactly "$drive\caches"
        $config.workerConfig.downloadsDir | Should -BeExactly "$drive\downloads"
        Get-ItemPropertyValue 'HKLM:\SOFTWARE\Mozilla\ronin_puppet' -Name task_drive | Should -BeExactly 'C:'
    }

    It "Configures the pagefile on C:" {
        $paging = Get-ItemPropertyValue 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Memory Management' -Name PagingFiles
        @($paging) | Should -Contain 'C:\pagefile.sys 8192 8192'
        @($paging | Where-Object { $_ -like 'D:*' }).Count | Should -Be 0
    }
}

Describe 'Gecko image seed' -Skip:($env:config -notlike '*-alpha') {
    It 'Registers a shallow Git task cache' {
        $level = if ($env:config -like 'trusted-*') { 3 } else { 1 }
        $state = Get-Content 'C:\worker-runner\directory-caches.json' -Raw -ErrorAction Stop | ConvertFrom-Json
        $names = @($state.PSObject.Properties.Name)
        $names.Count | Should -Be 1
        $name = $names[0]
        $name | Should -Match "^gecko-level-$level-checkouts-git-shallow-v3-[0-9a-f]{20}$"
        $entry = $state.$name[0]
        $entry.key | Should -BeExactly $name
        $entry.location | Should -BeExactly "C:\caches\$name"
        $repo = Join-Path $entry.location 'src'
        "$repo\.git\shallow" | Should -Exist
        $revision = (Get-Content "$repo\.git\worker-image-seed" -Raw -ErrorAction Stop).Trim()
        & 'C:\Program Files\Git\cmd\git.exe' -C $repo rev-parse --verify 'HEAD^{commit}' | Should -BeExactly $revision
        $LASTEXITCODE | Should -Be 0
    }
}
