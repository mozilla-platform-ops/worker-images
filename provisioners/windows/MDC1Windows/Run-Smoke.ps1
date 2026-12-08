$ErrorActionPreference = 'Stop'
$version = '6.2.0'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
if (-not (Get-Module -ListAvailable Pester | Where-Object Version -eq $version)) {
    Install-Module Pester -RequiredVersion $version -Scope AllUsers -Force -SkipPublisherCheck -Confirm:$false
}
Import-Module Pester -RequiredVersion $version -Force

$config = New-PesterConfiguration
$testFiles = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'tests.txt')
$config.Run.Path = @($testFiles | ForEach-Object { Join-Path $PSScriptRoot $_ })
$config.Run.PassThru = $true
$config.Output.Verbosity = 'None'
$result = Invoke-Pester -Configuration $config
if ($result.TotalCount -eq 0 -or $result.FailedBlocksCount -or $result.FailedContainersCount) { exit 2 }

# Publish stable test names and outcomes only. Pester failure text can include live worker data.
$settings = [System.Xml.XmlWriterSettings]::new()
$settings.Encoding = [System.Text.UTF8Encoding]::new($false)
$writer = [System.Xml.XmlWriter]::Create((Join-Path $PSScriptRoot 'junit.xml'), $settings)
try {
    $writer.WriteStartElement('testsuite')
    $writer.WriteAttributeString('name', 'Worker startup')
    $writer.WriteAttributeString('tests', [string]$result.TotalCount)
    $writer.WriteAttributeString('failures', [string]$result.FailedCount)
    $writer.WriteAttributeString('skipped', [string]$result.SkippedCount)
    foreach ($test in $result.Tests) {
        $writer.WriteStartElement('testcase')
        $writer.WriteAttributeString('name', $test.Name)
        if ($test.Result -eq 'Failed') { $writer.WriteElementString('failure', 'Smoke assertion failed') }
        elseif ($test.Result -ne 'Passed') { $writer.WriteElementString('skipped', '') }
        $writer.WriteEndElement()
    }
    $writer.WriteEndElement()
}
finally { $writer.Dispose() }
if ($result.Result -ne 'Passed') { exit 1 }
exit 0
