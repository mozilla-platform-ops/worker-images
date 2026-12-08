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
}
