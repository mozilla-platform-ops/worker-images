Describe 'Worker configuration' {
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
