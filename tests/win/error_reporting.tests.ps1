Describe "Error reporting" {
    BeforeDiscovery {
        $Hiera = $Data.Hiera
    }

    BeforeAll {
        $DumpPath = "C:\error-dumps"
        $WerKey = "HKLM:\Software\Microsoft\Windows\Windows Error Reporting"
        $LocalDumpsKey = "$WerKey\LocalDumps"
        $FirefoxDumpsKey = "$LocalDumpsKey\firefox.exe"
    }

    It "Error dump folder exists" {
        Test-Path $DumpPath | Should -Be $True
    }
    It "Error localdumps dump count registry exists" {
        Get-ItemPropertyValue $LocalDumpsKey -Name "DumpCount" -ErrorAction SilentlyContinue | Should -Be 0
    }
    It "Error firefox dumpfolder registry exists" {
        Get-ItemPropertyValue $FirefoxDumpsKey -Name "DumpFolder" -ErrorAction SilentlyContinue | Should -Be $DumpPath
    }
    It "Error firefox dumpcount registry exists" {
        Get-ItemPropertyValue $FirefoxDumpsKey -Name "DumpCount" -ErrorAction SilentlyContinue | Should -Be 10
    }
    It "Error firefox dumptype registry exists" {
        Get-ItemPropertyValue $FirefoxDumpsKey -Name "DumpType" -ErrorAction SilentlyContinue | Should -Be 1
    }
    It "Error DontShowUI registry exists" {
        Get-ItemPropertyValue $WerKey -Name "DontShowUI" -ErrorAction SilentlyContinue | Should -Be 1
    }
}
