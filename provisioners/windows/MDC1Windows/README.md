# Windows hardware deployment

`OS-deploy.ps1` matches the node's reverse DNS hostname against `pools.yml`.
Nodes with missing deployment secrets, unregistered nodes, and nodes listed in
`Known-BAD` use the recovery pool for their hostname prefix. Without a matching
prefix, deployment uses `defaults.recovery_pool`. It logs a generated
`recovery-*` computer name when the hostname is unavailable. Pass
`-RecoveryPool <pool name>` at PXE deployment to select a different recovery image.

Recovery mode installs Windows and enables Administrator SSH with the existing
RelOps public key. The deploy log and the Windows Application log (source
`BootStrap`) record why worker bootstrap was skipped. Recovery mode persists
across reboots. Correct the reported issue, return repaired `Known-BAD` nodes to
the appropriate worker pool, and redeploy to resume normal bootstrap.

## Reimage timing

Search Papertrail for `DeployTiming`. The `BootStrap` event contains a JSON
record with a `deployment_id`, node, pool, image, and UTC timestamps. Use those
timestamps, not the time Papertrail received the event. If a bootstrap retry
logs the same `deployment_id`, count it as the same install.

- `winpe_start_utc`: entry to the `OS-deploy.ps1` invocation that installs Windows.
- `media_copy_start_utc` and `media_copy_end_utc`: copy of the image from MDT.
  On a media cache hit, both are absent and `media_cache_hit` is `true`.
- `install_start_utc`: launch of Windows Setup or start of DISM apply, as shown
  by `install_method`. Direct DISM apply also records `image_applied_utc` and
  `winpe_reboot_utc`.
- `bootstrap_start_utc`: first `Get-Bootstrap.ps1` entry for worker bootstrap.

WinPE stages `D:\scripts\deploy-timing.json` after disk and media cache cleanup.
The Windows launcher adds its timestamp, and `bootstrap.ps1` logs the record
after NXLog starts. Attempts that never reach this point do not get this event.
Use `Set-PXE` for the reboot request, `Run-Ronin-Run` for Puppet timing, and a
successful Taskcluster smoke task for worker readiness.
