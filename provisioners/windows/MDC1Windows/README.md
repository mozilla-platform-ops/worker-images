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

The active deployment timeline is `D:\deployment-timing\<deployment_id>.jsonl`.
Each line contains the UTC timestamp, the total seconds since OS-deploy
started (`elapsed_seconds`). Where a milestone has a matching earlier event,
`since_event` names it and `duration_seconds` gives the time between them. The log starts at `os_deploy_start` and closes
at `worker_runner_start`. WinPE saves the entry timestamp as soon as D: is
available and protected. A new deployment archives the prior timeline on D:
when the partition is reused. Before creating a new timeline, WinPE moves old
logs and clock metadata into `D:\deployment-timing\back` and removes archived
files older than 30 days when it has verified UTC.

- A media copy records `media_copy_start` and `media_copy_end`. A cached
  image records `media_cache_hit`.
- Direct DISM apply records `image_apply_start` and `image_apply_end`
  around DISM, followed by `winpe_reboot`. On the Windows Setup path,
  `image_apply_end` is recorded at the first specialize command, so its
  duration includes the boot into specialize.
- `bootstrap_launcher_start` covers the handoff to the bootstrap script.
  `bootstrap_start` and `bootstrap_end` cover Puppet, secret cleanup, and
  any legacy boot wait. Post-bootstrap Pester and worker startup follow.

Windows hardware pools with a Ronin pin that includes the early observability
manifest start NSClient and NXLog before the full Puppet apply and start
`maintain_system` immediately after Puppet succeeds. Older pins use the
reboot-triggered maintenance task.
- Fleetbench records `fleetbench_start` and `fleetbench_end` only when the
  collector runs. `worker_runner_start` uses the Windows process creation
  time. Startup observes worker-runner for 30 seconds, and the existing
  watchdog can record a later start.

PowerShell functions in OS-deploy, Get-Bootstrap, bootstrap, hardware
MaintainSystem, and the worker watchdog also write `function_start` and
`function_end` events. Each invocation has its own ID, script and function
name, and cumulative elapsed seconds. The end event includes the call
duration. Function parameters and output stay out of the timeline. WinPE
buffers events until it can write to D:. A reboot or interruption can leave
a start event without an end event.

WinPE queries the MDC1 NTP peer and uses a stopwatch to reconstruct the
OS-deploy entry time and buffer timestamps recorded before the query.
Windows checks the same peer at bootstrap and at worker-runner startup.
When reference time cannot be verified, the log flags the clock and leaves
the cross-boot total empty. Stopwatch durations remain available for
same-boot work.

PXE preserves existing Fleetbench results on D:. Ronin reuses them for 72 hours.

Search Papertrail for `DeployTiming` and filter by `deployment_id` to follow
one run. During Puppet bootstrap, Ronin brings up NSClient++ for monitoring
and configures NXLog to read the entire active timeline from D: and forward
each new line as a readable message. Durations and totals use minutes and
seconds, for example `2m 08.4s`. The JSON keeps the original UTC timestamp
and numeric seconds.

## Post-deployment Pester smoke tests

Set the hostname's value in its pool's `node_options` map to a suite name.
Keep the hostname in the `nodes` list so PXE and pool audit tools can find it.
Any Ronin-managed pool in this deployment inventory can use a suite.

```yaml
    nodes:
      - nuc13-071
    node_options:
      nuc13-071: smoke-win11-64-24h2-hw
```

Define the suite at the bottom of `pools.yml`. Use unique `.Tests.ps1` filenames
from the MDC1Windows directory. Bootstrap downloads the listed scripts from
the Worker Images revision pinned by PXE.

```yaml
pester_suites:
  smoke-win11-64-24h2-hw:
    - WorkerStartup.Tests.ps1
    - WorkerConfiguration.Tests.ps1
    - HardwareReadiness.Tests.ps1
```

The smoke suite runs after Puppet, provisioning secret cleanup, and
`bootstrap_end`, before bootstrap releases the maintenance task that starts
`worker-runner`. Hardware checks cover the OS build, Intel graphics, physical
IPv4 connectivity, fixed storage, and the performance power plan. The
deployment ID identifies a local report under
`D:\pester-reports`. Failures and timeouts are reported and the worker can
start. The public report includes test names and verdicts. Raw diagnostics
stay out of the report.

For publishing, stage a fine-grained PAT with Actions write permission on
`mozilla-platform-ops/hw-win-pester-collector` as
`Z:\secrets\GH_pester_token.txt` on the deployment share. The file contains
only the raw PAT on one plain-text line. WinPE stages it under a
deployment-specific filename and passes its ID to bootstrap only after the
write succeeds. Bootstrap reads that copy before the existing secret cleanup.
Results remain local when the credential cannot be staged. The collector's
`collect.yml` workflow must be available on its default branch.
