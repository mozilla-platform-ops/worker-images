# WIM storage design (Azure Blob, Entra-only)

Store both the base and captured WIMs in an **Azure Blob** account
(`hardwareimaging`, Central US). Access is **Entra-only**: the account has a public
endpoint open to all networks, but no anonymous access and **no shared account
keys** — every caller must present an Entra identity holding a Storage Blob Data
RBAC role. This avoids building an Azure↔MDC1 VPN (which does not exist today).

> History: this started as a Tier-1 IP-firewalled account, but split-tunnel VPN
> made per-workstation IP allow-listing unworkable, so it moved to Entra-only
> (RBAC gates access regardless of source network).

## Why not reuse `roninpuppetassets`
It's fully public (`container_access_type = "blob"`, anonymous read). WIMs must
not be anonymously downloadable, so we use a **separate, Entra-gated** account.

## What is provisioned (Terraform)
`relops_infra_as_code/terraform/azure_fxci/nuc-wim-storage.tf` (branch
`nuc-wim-storage`, **PR #313**) — applied to the FXCI DevTest subscription:
- RG `rg-central-us-hardware-imaging`, VNet `vn-central-us-hardware-imaging` + subnet
  `sn-central-us-hardware-imaging-packer` (retained; not required for access now).
- Storage account **`hardwareimaging`** (StorageV2, LRS): `network_rules.default_action
  = Allow` (no IP firewall), `shared_access_key_enabled = false` (no key/SAS),
  `allow_nested_items_to_be_public = false`, TLS1.2, HTTPS-only. Managed via an
  aliased `azurerm` provider with `storage_use_azuread = true` (keys disabled).
- Containers: `resources` (sources: WIMs/, ISOs/, drivers/, tools/), `captured` (outputs: WIMs/, ISOs/), and `legacy-images` (old previously-built images) — all private.
- RBAC: Packer/`worker_images` SP = **Blob Data Contributor**; MDC1 downloader SP
  = **Blob Data Reader** on `captured` only; **Relops group** = Blob Data
  Owner + Contributor (+ Queue/File Data roles so Terraform can read service
  properties via AAD).

`relops_infra_as_code/terraform/azure_ad/sp_nuc_wim_downloader.tf`:
- Entra app/SP `sp-relops-nuc-wim-downloader` for the on-site MDC1 server + a
  client secret. **Not** stored in Key Vault (MDC1 isn't Entra-joined) — kept as a
  local file on the box; lives only in Terraform state.

## Access paths (all Entra `--auth-mode login`, any network)
- **Azure build VM**: authenticates with its **system-assigned managed identity**
  (granted Blob Data Contributor by `New-WinHwWimBuildVm.ps1`) — reads `resources`,
  writes `captured`. No secret on the box.
- **On-site MDC1 server**: AzCopy authenticates with the downloader SP
  (needs outbound HTTPS to Entra and Blob Storage), reads `captured`.
- **Operators**: their own Entra identity via the Relops group.

## Pipeline wiring
- Build host, before build: `download-wim.ps1` pulls the base WIM from `resources/WIMs/` →
  `prepare-base-vhdx.ps1`.
- Build host, after capture: `upload-wim.ps1` pushes the WIM (+ `.sha256`) to
  `captured/WIMs/<image>/`.
- MDC1: `sync-mdc1-wim.ps1` pulls the newest checksummed WIM for a configured
  image into local staging. Versioned folders use the layout expected by the
  MDT share, so an operator can promote the verified folder to `deployments\Images`.

## Schedule a canary pull on MDC1

Install AzCopy 10.34.1 on the machine PATH. Use a dedicated Windows task account
with **Log on as a batch job** and write access to a local staging directory
outside the PXE share. Store the scripts and credential file in a directory
restricted to administrators and the task account. Give the Entra app
`Storage Blob Data Reader` on `captured`.

Run this on `mdt2022.ad.mozilla.com` as the Windows account that will run the
task. Substitute the installed script path, local staging path, app client ID,
and Entra tenant ID. Enter the Entra client secret when prompted. The resulting
credential file can be decrypted by this Windows account on this host.

```powershell
$script = 'C:\WimSync\sync-mdc1-wim.ps1'
$credentialPath = 'C:\WimSync\downloader.credential.xml'
$staging = 'D:\WimStaging'
$tenantId = '<tenant-id>'
$image = 'win11-24h2-hw-test'
Get-Credential -UserName '<app-client-id>' -Message 'Enter the WIM downloader client secret' |
    Export-Clixml -LiteralPath $credentialPath

# Verify an interactive pull under the task account before scheduling it.
& $script -Image $image -StagingRoot $staging -TenantId $tenantId -CredentialPath $credentialPath
```

Register from an administrator session using the same paths and image. The
second prompt is for the Windows task account and password.

```powershell
$taskName = "MDC1 WIM sync ($image)"
$taskAccount = Get-Credential -Message 'Enter the Windows task account credentials'
$arguments = "-NoProfile -NonInteractive -ExecutionPolicy RemoteSigned -File `"$script`" -Image $image -StagingRoot `"$staging`" -TenantId $tenantId -CredentialPath `"$credentialPath`""
$action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument $arguments
$trigger = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) -RepetitionInterval (New-TimeSpan -Minutes 15)
$settings = New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew -StartWhenAvailable
Register-ScheduledTask -TaskName $taskName -Action $action -Trigger $trigger -Settings $settings `
    -User $taskAccount.UserName -Password $taskAccount.GetNetworkCredential().Password
Start-ScheduledTask -TaskName $taskName
Get-ScheduledTaskInfo -TaskName $taskName
```

The publisher uploads the SHA-256 sidecar after the WIM. The task uses the
sidecar's Blob last-modified time to select a version, downloads both files into a
temporary directory, verifies the hash, and renames the directory into place.
Repeat runs skip versions already staged. Use unique build IDs. Remove old
staged versions as part of MDT image retention. To rotate the secret, repeat the
credential export as the task account.

## Notes
- Verified: anonymous → `PublicAccessNotPermitted`; account-key → `KeyBasedAuthenticationNotPermitted`;
  Entra identity + Blob Data role → works from any network.
- Resources rebranded `nuc-wim` → `hardware-imaging` (RG/VNet/subnet/UAMI/account) for
  prod prep; the pipeline tooling uses the generic `win-hw-wim` naming. The downloader SP
  `sp-relops-nuc-wim-downloader` keeps its name (renaming would rotate its secret).
