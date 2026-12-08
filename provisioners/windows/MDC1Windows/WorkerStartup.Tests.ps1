Describe 'Worker startup' {
    It 'has the Taskcluster worker binaries' {
        foreach ($path in 'C:\worker-runner\start-worker.exe', 'C:\generic-worker\generic-worker.exe',
            'C:\generic-worker\taskcluster-proxy.exe', 'C:\generic-worker\livelog.exe') {
            (Test-Path -LiteralPath $path -PathType Leaf) | Should -BeTrue
        }
    }

    It 'keeps worker-runner stopped and demand-start before handoff' {
        $service = Get-CimInstance Win32_Service -Filter "Name='worker-runner'" -ErrorAction Stop
        $service.State | Should -BeExactly 'Stopped'
        $service.StartMode | Should -BeExactly 'Manual'
    }

    It 'protects the worker-runner configuration' {
        $acl = Get-Acl -LiteralPath 'C:\worker-runner\runner.yml' -ErrorAction Stop
        $acl.GetOwner([System.Security.Principal.SecurityIdentifier]).Value | Should -BeExactly 'S-1-5-18'
    }

    It 'enables maintenance as SYSTEM' {
        $task = Get-ScheduledTask -TaskPath '\' -TaskName maintain_system -ErrorAction Stop
        $task.Settings.Enabled | Should -BeTrue
        ($task.Principal.UserId -in 'SYSTEM', 'NT AUTHORITY\SYSTEM', 'S-1-5-18') | Should -BeTrue
    }
}
