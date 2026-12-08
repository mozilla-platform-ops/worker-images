function Write-CoTKey {
    param(
        [Parameter(Mandatory)][string] $Path,
        [Parameter(Mandatory)][string] $Value
    )

    # generic-worker refuses to start if the CoT signing key is readable by
    # anyone other than SYSTEM and Administrators. A new file would inherit
    # the parent directory's ACL (which grants Users read), so lock the empty
    # file down before writing the key into it.
    $fileSddl = 'O:BAG:BAD:P(A;;FA;;;SY)(A;;FA;;;BA)'
    $acl = [System.Security.AccessControl.FileSecurity]::new()
    $acl.SetSecurityDescriptorSddlForm($fileSddl)

    New-Item -Path $Path -ItemType File -Force -ErrorAction Stop | Out-Null
    Set-Acl -LiteralPath $Path -AclObject $acl -ErrorAction Stop

    $sections = [System.Security.AccessControl.AccessControlSections]::Access -bor
        [System.Security.AccessControl.AccessControlSections]::Owner
    if (((Get-Acl -LiteralPath $Path -ErrorAction Stop).GetSecurityDescriptorSddlForm($sections) -replace 'D:PAI', 'D:P') -ne
        $acl.GetSecurityDescriptorSddlForm($sections)) {
        throw "Failed to restrict $Path to SYSTEM and Administrators."
    }

    Set-Content -LiteralPath $Path -Value $Value -ErrorAction Stop
}
