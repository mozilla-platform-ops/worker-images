Describe "WPTx64" {
    BeforeDiscovery {
        $Hiera = $Data.Hiera
    }

    BeforeAll {
        $expectedPackageName = "WPTx64"
        $expectedVersion = "10.1.16299.15"

        $software = Get-InstalledSoftware | Where-Object {
            $PSItem.DisplayName -eq $expectedPackageName
        }
    }

    It "WPTx64 installed" {
        $software | Should -Not -Be $null
    }

    It "WPTx64 version" {
        $software.DisplayVersion | Should -Be $expectedVersion
    }
}
