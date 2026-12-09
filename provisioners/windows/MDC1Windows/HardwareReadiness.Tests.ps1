Describe 'Windows hardware readiness' {
    It 'runs Windows 11 24H2' {
        (Get-CimInstance Win32_OperatingSystem -ErrorAction Stop).BuildNumber | Should -BeExactly '26100'
    }

    It 'uses an Intel display controller with a working driver' {
        $controllers = @(Get-CimInstance Win32_VideoController -ErrorAction Stop | Where-Object {
            $_.PNPDeviceID -like 'PCI\VEN_8086&*' -and $_.ConfigManagerErrorCode -eq 0 -and $_.DriverVersion
        })
        $controllers.Count | Should -BeGreaterThan 0
    }

    It 'has an IPv4 default route on an active physical adapter' {
        $adapters = @(Get-NetAdapter -Physical -ErrorAction Stop | Where-Object Status -eq 'Up')
        $routes = @(Get-NetRoute -AddressFamily IPv4 -DestinationPrefix '0.0.0.0/0' -ErrorAction Stop |
            Where-Object InterfaceIndex -in $adapters.ifIndex)
        $routes.Count | Should -BeGreaterThan 0
    }

    It 'has healthy fixed NTFS volumes for Windows and deployment files' {
        foreach ($letter in 'C', 'D') {
            $volume = Get-Volume -DriveLetter $letter -ErrorAction Stop
            [string]$volume.DriveType | Should -BeExactly 'Fixed'
            $volume.FileSystem | Should -BeExactly 'NTFS'
            [string]$volume.HealthStatus | Should -BeExactly 'Healthy'
        }
    }

    It 'uses a performance power plan' {
        $plan = powercfg.exe /getactivescheme
        $LASTEXITCODE | Should -Be 0
        # Ronin uses Ultimate Performance on older hardware pins and High Performance on newer ones.
        $plan | Should -Match '\b(?:e9a42b02-d5df-448d-aa00-03f14749eb61|8c5e7fda-e8bf-4a96-9a85-a6e23a8c635c)\b'
    }
}
