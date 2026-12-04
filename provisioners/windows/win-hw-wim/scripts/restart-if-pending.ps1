$ErrorActionPreference = 'Stop'

try {
    $rebootKeys = @(
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending'
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\PackagesPending'
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootInProgress'
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired'
    )
    $session = Get-ItemProperty -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager'
    $pending = ($rebootKeys | Where-Object { Test-Path -LiteralPath $_ }) -or
        $session.PendingFileRenameOperations -or $session.PendingFileRenameOperations2 -or
        (New-Object -ComObject Microsoft.Update.SystemInfo).RebootRequired
}
catch {
    Write-Warning "Could not determine pending reboot state. Restarting the guest. $_"
    $pending = $true
}

Remove-Item -LiteralPath $PSCommandPath -Force
if ($pending) {
    Write-Host 'WIM pre-bake restart: pending'
    & shutdown.exe /r /f /t 0 /c 'packer restart'
    exit $LASTEXITCODE
}
Write-Host 'WIM pre-bake restart: skipped (no reboot pending)'
