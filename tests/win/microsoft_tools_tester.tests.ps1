## CLEAN-UP Software versions should be in Hiera

## Skip if this is run on a builder
Describe "Microsoft Tools - Tester" {
    BeforeDiscovery {
        $Hiera = $Data.Hiera
    }

    BeforeAll {
        $Directories = Get-WinFactsDirectories
    }
    It "<_.DisplayName> is installed" -ForEach @(
        Show-WinDotNet48
    ) {
        $_.DisplayName | Should -Not -Be $Null
    }
    It "<_.DisplayName> is version 4.8.04084" -ForEach @(
        Show-WinDotNet48
    ) {
        $_.DisplayVersion | Should -Be "4.8.04084"
    }
    It "<_.DisplayName> is installed" -ForEach @(
        Show-vcc2019
    ) {
        $_.DisplayName | Should -Not -Be $Null
    }
    It "<_.DisplayName> is version 14.26.28720" -ForEach @(
        Show-vcc2019
    ) {
        $_.DisplayVersion | Should -Be "14.26.28720"
    }
}
