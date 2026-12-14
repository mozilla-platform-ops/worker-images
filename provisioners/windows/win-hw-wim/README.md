# win-hw-wim — Baked `install.wim` pipeline for Windows HW CI workers

A Packer (**nested Hyper-V**) workflow that starts from **your own base
`install.wim`** (BYO, from the `hardwareimaging` `resources/` blob), runs the ronin Puppet
*bake* (stable, expensive config), Sysprep generalizes, and captures a new golden
`install.wim`. No Azure marketplace or compute-gallery dependency.

Goal: move the ~30-min deploy-time AppX removal (and most of the ~36-min Puppet
run) into a pre-baked image, cutting NUC deploy time from ~63 min toward ~20–25 min.

The build runs on an **Azure VM** (nested-virtualization SKU) stood up by
`New-WinHwWimBuildVm.ps1`; the WIM build itself is Packer (`bin/WinHwWim/New-WinHwWim.ps1`).
Lives in worker-images at `provisioners/windows/win-hw-wim/`.

> Constraint: nothing here pushes to `main`/`master`. The one ronin change (the
> `win116424h2hwbake` role) is authored on a feature branch in the `ronin_puppet`
> checkout.

Workflow builds resolve `pipeline_ref` to one commit and verify it on the runner
and builder. Build IDs include the workflow run ID and attempt, after any custom
label. Logs, completion markers, release notes, and `provenance.json` are stored
under `captured/_status/<image>/<run-id>/<attempt>/`. The provenance receipt records
the build ID and pipeline commit; a failed receipt upload makes the build fail.

## Pipeline

```
your base install.wim
  1. prepare-base-vhdx.ps1   apply WIM -> bootable VHDX (DISM /Apply-Image + bcdboot)
  2. packer build win-hw-wim    Hyper-V boots VHDX
  3.   bake-bootstrap.ps1    install puppet/git, clone ronin, AppX (provisioned) removal,
                             Windows Update, puppet apply of the BAKE role
  4.   sysprep-generalize    scrub machine state + Sysprep /generalize /shutdown
  5.   capture-wim.ps1       mount generalized VHDX -> DISM /Capture-Image -> install.wim + SHA256
  6. publish                 copy install.wim to the MDT/WDS deployment share
  7. deploy                  existing PXE dance -> first-boot personalization + worker registration
```

## Plain accessibility WIM

`win11-26h2-a11y` exports Windows 11 Pro from its source ISO as a single-image
WIM at index 1, injects the configured driver packs offline, and publishes the
WIM and its final SHA-256. It does not run the Ronin bake or Windows Update.
Build it with the existing Windows HW WIM Build workflow and image choice.

Its driver ZIP is extracted from HPE Gen12 SPP 2026.09.00.00:
`resources/drivers/hpe-gen12-spp-2026.09.00.00-win-driverpack-12.01.zip`
in the private `hardwareimaging` account. SHA-256:
`6fa6c2c3c7299a44f99d7c365fdba92825cc92d7635a65a0d7533a4f1e726761`.
The build host downloads it using its existing Azure identity. Only the
extracted INF drivers are added; component installers and firmware are not run.
HPE's package metadata lists Windows Server support; Windows 11 compatibility
and device matching must be validated on the DL325 Gen12 before rollout.

Run `powershell.exe -NoProfile -File ci/test-wim-pool-build.ps1` for local
regression checks. Windows image servicing and Azure downloads are mocked.

## Layout

| Path | Purpose |
| --- | --- |
| `config/win-hw-wim-defaults.yaml` | Shared defaults (storage, ronin, versions, VM size). Fields set to `"default"` in an image config resolve here. |
| `config/<image>.yaml` | **One file per WIM.** Base WIM, edition, optional driver injection, bake role, branch, versions. Adding a WIM = adding a file. |
| `New-WinHwWimBuildVm.ps1` | Provision the Azure nested-virt build host (managed identity + Hyper-V + tooling). |
| `scripts/bootstrap-build-host.ps1` | On-VM bootstrap (Hyper-V + Packer/ADK/azcopy/git), run by the provisioner. |
| `bin/WinHwWim/New-WinHwWim.ps1` | **Orchestrator.** `-Image <name>` runs prep → build → publish with per-image namespacing. |
| `win-hw-wim.pkr.hcl` | Packer Hyper-V template (build + provision + capture) |
| `variables.pkr.hcl` | Input variable declarations |
| `example.pkrvars.hcl` | Reference only — the orchestrator generates the real var-file per build |
| `scripts/prepare-base-vhdx.ps1` | BYO WIM → bootable VHDX (Windows host, admin) |
| `scripts/bake-bootstrap.ps1` | Build-time bake (runs inside the VM via Packer) |
| `scripts/sysprep-generalize.ps1` | Scrub + Sysprep (runs inside the VM) |
| `scripts/capture-wim.ps1` | Capture WIM from generalized VHDX (Windows host, admin) |
| `scripts/download-wim.ps1` / `upload-wim.ps1` | Move WIMs to/from the private store (Entra auth) |
| `scripts/extract-wim-from-iso.ps1` | Extract `sources\install.wim` from a base ISO (prep's `base.iso` fallback when no base WIM exists) |
| `scripts/publish-wim.ps1` | Copy WIM to MDT share (Windows host) |
| `work/<image>/` | Per-image build artifacts (base WIM, VHDX, build dir, golden WIM) — gitignored |

Config style and tooling mirror **worker-images** (`config/*.yaml` + a `bin/` driver,
with the `"default"` → defaults-file resolution).

## Prerequisites (Windows host)

- Hyper-V enabled; `packer`, `az`, and `azcopy` on PATH; Windows ADK (DISM) available.
- Admin PowerShell; `powershell-yaml` module (auto-installed by the orchestrator); ~60–80 GB free disk.
- A base WIM uploaded to the `resources` container (e.g. `win11-24h2-base-install.wim`).
- Entra identity with Storage Blob Data access (a Relops member, or the uploader/downloader SP).
- For publish/deploy: write access to the MDT share + a canary NUC.

## Storage

Everything lives in the **`hardwareimaging`** Azure Blob account, **Entra-only**
(open network, no account keys, no anonymous — access is gated purely by Storage Blob
Data RBAC). Layout (folders are blob prefixes within each container):

```
resources/        SOURCES
  WIMs/           BYO base WIMs  (<os>-base-install.wim)
  ISOs/           source Win11 ISOs
  drivers/        offline driver packs (injected at bake)
  tools/          adksetup.exe + cached oscdimg (iso stage)
captured/         OUTPUTS
  WIMs/           golden WIMs   (<image>/<image>-<buildid>.wim)
  ISOs/           nocheck ISOs  (<image>/<image>-<buildid>.iso)
legacy-images/    old, previously-built images (archive)
```

See `STORAGE-DESIGN.md`; provisioned by Terraform (PR #313).

## Azure build host (one-time)

The build runs on an Azure VM with **nested virtualization** (for Hyper-V). Stand it
up from any machine with `az`:

```powershell
./New-WinHwWimBuildVm.ps1 -AllowRdpFrom <your-egress-cidr>
```

That creates `win-hw-wim-builder` (Standard_D8s_v5) in `rg-central-us-hardware-imaging` on the
existing `sn-central-us-hardware-imaging-packer` subnet, attaches a Premium data disk, gives it
a **system-assigned managed identity** granted *Storage Blob Data Contributor* on
`hardwareimaging` (no secrets on the box), and bootstraps Hyper-V + Packer + ADK + azcopy +
git (`scripts/bootstrap-build-host.ps1`, 2-phase around the Hyper-V reboot). SKU must
support nested virt (Dv3/Dv4/Dv5, Ev3+, Fsv2, …).

## Build (on the Azure build host)

RDP in (or `az vm run-command`), clone worker-images, then one command per WIM. The VM
uses its managed identity, so just:

```powershell
az login --identity                 # storage is Entra-only
.\bin\WinHwWim\New-WinHwWim.ps1 -Image win11-24h2-hw
```

That runs, per `config/win11-24h2-hw.yaml`:
`prep` (download base WIM → `prepare-base-vhdx` → `register-base-vm`) →
`build` (`packer build`: WU → bake role → sysprep → capture) →
`publish` (upload golden WIM to `captured/WIMs/<image>/`). Run a subset with `-Stages`, keep
the VM/VHDX with `-KeepArtifacts`, or re-publish a prior build with `-Stages publish -BuildId <id>`.

### Win11 ISO builder (`iso` stage — separate from the ronin base WIMs)

A DISTINCT function from the WIM bakes: build a Win11 install ISO from a base ISO, running a
config-selected set of **inject-library scripts** against the media before repackaging. The config
mirrors the WIM shape — a `base:` source plus a provisioning source — but the provisioning source is
`scripts:` (inject-library) instead of `ronin:` (clone+apply ronin_puppet); a config uses EITHER.

`config/win11-25h2-iso.yaml`:
```yaml
base:
  iso: "Win11_25H2_English_x64_v2.iso"   # base Win11 ISO you uploaded to resources/ISOs/
scripts:
  - nocheck                     # scripts/inject/nocheck.ps1 — TPM/SecureBoot/RAM/CPU/storage bypass
iso:
  enabled: true                 # build the ISO (iso stage) instead of the WIM bake
  label: "WIN11_25H2_NOCHK"     # volume label; output -> captured/ISOs/<image>/<image>-<buildid>.iso
```
```powershell
.\bin\WinHwWim\New-WinHwWim.ps1 -Image win11-25h2-iso     # iso.enabled selects the iso stage
```

Flow: azcopy-download `resources/ISOs/<base.iso>` (the source) → for each name in `scripts:` run
`scripts/inject/<name>.ps1 -MediaDir <extracted media>` (e.g. `nocheck` writes an `autounattend.xml`
with the `HKLM\SYSTEM\Setup\LabConfig` bypass keys + `MoSetup` for windowsPE) → repackage a bootable ISO
with `oscdimg` (ADK) → upload the built ISO (+ `.sha256`) to
**`captured/ISOs/<image>/<image>-<buildid>.iso`** (a captured OUTPUT, same naming as the golden WIMs). Add a
new behavior by dropping a script into `scripts/inject/` (contract: `-MediaDir`) and listing its name.
Ref: https://woshub.com/upgrade-to-windows-11-unsupported-pc/

`oscdimg` isn't native to Windows, so the iso stage runs `ensure-oscdimg.ps1` first: it restores the
ADK Deployment Tools' `oscdimg` from **our blob** (`resources/tools/oscdimg/`); on the first-ever build it
installs Deployment Tools from `resources/tools/adksetup.exe` (hosted by us) and caches `oscdimg` back to
`resources/tools/oscdimg/`, so later builds never touch the Microsoft ADK CDN.

Publishing to the MDT share for a canary deploy is still a deliberate step:

```powershell
.\scripts\publish-wim.ps1 -Wim .\work\win11-24h2-hw\win11-24h2-hw-<id>.wim -MediaTemplate <share media folder> -ImageName <name>
# On-site MDC1 pulls privately (Entra SP): .\scripts\download-wim.ps1 -Blob captured/win11-24h2-hw/<file> -Dest \\mdt2022...\staging\install.wim
```

## Adding another WIM (scalable — OS version *or* specialized pool)

1. Upload a base WIM to `base/` (convention: `<os>-base-install.wim`), if it's a new OS.
2. Add `config/<image>.yaml` (copy `win11-24h2-hw.yaml`). The image id is the filename.
   - **New OS version:** point `base.wim` at the new base, e.g. `win11-25h2-hw.yaml`.
   - **Specialized pool:** reuse the same `base.wim`, change `bake_role` / `worker_pool_id`,
     e.g. `win11-24h2-perf.yaml`.
3. `.\bin\WinHwWim\New-WinHwWim.ps1 -Image <image>`. Names (VHDX, VM, output, blob) are
   namespaced by image id, so builds never collide.

### `base.edition` and `drivers` (per-image config)

- **`base.iso` (fallback source)** — optional. If `base/<base.wim>` is not present, prep
  extracts `sources\install.wim` from `base/<base.iso>`, saves it as `base.wim` (naming
  convention `<os>-base-install.wim`), and caches it back to `resources/WIMs/` so later bakes reuse
  it — so a WIM bake can start from **just an uploaded ISO** (no manual WIM upload). If the
  media ships `install.esd`, every edition is exported to a WIM (`extract-wim-from-iso.ps1`).
- **`base.marketplace` (fallback source)** — optional pinned Azure Marketplace image URN
  (`publisher:offer:sku:exact-version`; `latest` is rejected). If `resources/WIMs/<base.wim>` is
  absent, the workflow attaches a disk made from that image to the build VM, prep captures its
  Windows partition as `base.wim` (named `base.edition`), and caches it in `resources/WIMs/`.
  Name `base.wim` after the version so a new version gets a new base WIM. Example:
  `config/win11-24h2-hw-marketplace.yaml`. Check the Marketplace license terms before using
  the result outside Azure. Marketplace images carry the Azure VM Agent; the bake does not remove it.
- **`base.edition`** — the edition NAME inside the WIM (a multi-edition `install.wim`
  has several indexes). `prepare-base-vhdx.ps1` resolves it to the index via
  `Get-WindowsImage`; if the name isn't found it fails and lists what's available. Run
  `dism /Get-WimInfo /WimFile:<wim>` to see the names.
- **`drivers`** — optional offline driver injection, **OFF by default**. `cabs` is a
  list, so any number of driver packs can be injected; each entry may be a **`.cab` or
  a `.zip`** (sniffed by extension — zip a driver directory with `Compress-Archive`):
  ```yaml
  drivers:
    inject: true
    cabs:
      - https://.../nuc13-24h2-nuc_driver.zip   # .cab or .zip; must expand to an .inf tree
      - https://.../extra-pack.cab              # add more as needed
  ```
  When `inject: true`, `prepare-base-vhdx.ps1` downloads each pack, expands them (cab via
  `expand.exe`, zip via `Expand-Archive`) into separate subdirs, and runs a single
  recursive `DISM /Add-Driver /Recurse` into the applied image **before capture**, so the
  drivers land in the golden WIM. (A single `cab_url: <url>` string is still accepted for
  back-compat.)

Everything is parameterized; nothing is hardcoded to a machine. Review each script
before running — these touch disks and Sysprep.

## Follow-ups (deferred until the current pipeline is working)

- **Deploy via `DISM /Apply-Image` (Option B in `DEPLOY-INTEGRATION.md`).** Replace
  `setup.exe /unattend` with a direct WIM apply + `bcdboot` + offline
  Panther unattend + offline driver injection. Deferred 2026-07-21: get Option A
  (drop baked WIM into the media folder, keep `setup.exe`) working first; the DISM
  path is a determinism/IO improvement, not the main time win.
- Fast-path the ronin AppX removal script itself (`Remove-AppxProvisionedPackage`
  only, drop the `Wait-AppxIdle`/`Invoke-WithTimeout` loop) — also speeds the
  deploy-time reconciliation run.
- Optionally bake Puppet/Git into the *base* WIM to shave the ~12-min early bootstrap.

### Build-host tooling

The build host installs Packer 1.16.2, AzCopy 10.34.1, Git 2.56.0.2, and
Azure CLI 2.92.0 directly from vendor releases when missing. Versioned URLs are
maintained in `scripts/bootstrap-build-host.ps1`; update them there when upgrading.
Chocolatey is not installed by hardware bootstrap or the WIM build host.
Deploy the Ronin RELOPS-2586 profile cleanup before using this bootstrap with
hardware roles; older Ronin revisions still require Chocolatey for feature settings.


### Manual Windows 11 24H2 pre-bake WIM

Run **Windows HW Manual Pre-bake WIM** from main with your IPv4 egress address. Set the
repository secret `WIN_HW_WIM_OPERATOR_PASSWORD` to a temporary password for
this run, at least 20 characters. Use a unique password and remove the secret
after the run. The build host only allows inbound RDP from the supplied IP.

1. Wait for `WAITING_FOR_OPERATOR` in the workflow log, then RDP to the listed
   build-host address as `nucadmin`.
2. On the build host, open `F:\manual-prebake\rdp.txt` in an elevated session.
   Follow it to RDP into the nested guest, change Tamper Protection in Windows
   Security, and sign out of the guest.
3. In an elevated PowerShell on the build host, create the trigger file.

   ```powershell
   New-Item -ItemType File 'F:\manual-prebake\continue.capture' -Force
   ```

The guest must report Tamper Protection off before generalization. The trigger
expires after 90 minutes. The workflow applies the captured WIM to a fresh,
network-disconnected VM and reports Defender status after OOBE and after a
reboot. If Tamper Protection stays off at both checks, the workflow publishes
the base image and checksum under `resources/WIMs/win11-24h2-manual-prebake-<run>-<attempt>.wim`.
The workflow removes the build host and temporary RDP resources on exit.
