$ErrorActionPreference = 'Stop'
. ./bin/WorkerImages/Public/ConvertFrom-Yaml.ps1

# Keep these in sync with the CPU and GPU regions in fxci-config.
$expected = @('centralus', 'eastus', 'eastus2', 'northcentralus', 'southcentralus', 'westus2', 'westus3')
$hcl = Get-Content azure.pkr.hcl -Raw
$block = [regex]::Match($hcl, '(?s)variable "replication_regions"\s*\{.*?default\s*=\s*\[(.*?)\]')
if (-not $block.Success) { throw 'Packer replication default not found' }
$regions = @([regex]::Matches($block.Groups[1].Value, '"([^"]+)"') | ForEach-Object { $_.Groups[1].Value })
if (Compare-Object $expected $regions) { throw "Unexpected Packer regions: $regions" }

foreach ($file in Get-ChildItem config/*win*.yaml | Where-Object Name -ne 'windows_production_defaults.yaml') {
    $config = ConvertFrom-Yaml (Get-Content $file.FullName -Raw)
    $effective = if ($config.azure.locations) { @($config.azure.locations) } else { $regions }
    foreach ($region in $expected) {
        if ($region -notin $effective) { throw "Missing pool region $region in $file" }
    }
    if ($config.azure.build_location -notin $effective) { throw "Build region not covered: $file" }
}
Write-Host 'Firefox CI Windows replication defaults and build locations passed.'
