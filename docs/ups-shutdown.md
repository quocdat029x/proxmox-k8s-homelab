# UPS fast shutdown

What happens to the lab when mains power is lost, how it is built, and how to test it by pulling the plug.

## Goal and timeline

The UPS is USB-attached to the NAS (`192.168.1.254`), which runs the NUT server (port 3493). The NAS is the NUT primary. The Proxmox host (`192.168.1.237`) is a NUT **secondary** (`netclient` mode). Everything on Proxmox must be off before the NAS stops, because the cluster uses NFS and Vault on the NAS.

| Time after the plug is pulled | What happens | Owner |
|---|---|---|
| 0 s | UPS switches to battery, `ups.status` becomes `OB DISCHRG` | UPS |
| about 2–4 s | `upsmon` on Proxmox sees `OB` (`POLLFREQ 2`), `ups-event` drops a trigger file | NUT client |
| about 4 s | `ups-fast-shutdown.path` starts `ups-fast-shutdown.service`, which re-polls the UPS every second for 15 s | systemd |
| about 19 s | still on battery: every running VM gets `qm shutdown <id> --timeout <n> --forceStop 1`, all in parallel | script |
| 19 s to about 95 s | VMs stop on their own; a VM still up after its timeout is force-stopped by `qm` | script |
| about 100–120 s | `systemctl poweroff` on the host. **Target: Proxmox off by about 2 min** | script |
| 180 s | NAS enters Safe Mode (DSM setting), stops services, shuts down | DSM |
| after the NAS is down | the UPS turns its output off (`Shut down UPS in Safe Mode`) | DSM + UPS |

The margin between Proxmox done (about 2 min) and Safe Mode (3 min) is about 60 s. If you lengthen any VM timeout, keep `DEBOUNCE_SECONDS + VM_BUDGET_SECONDS + about 25 s` under 150 s.

## Design

```
UPS --USB--> NAS (nutdrv_qx, upsd :3493, primary)
                  |  ups@192.168.1.254
                  v
Proxmox host: upsmon (MODE=netclient, MONITOR ... slave)
   ONBATT --> ups-event --> /run/nut/ups-fast-shutdown.trigger
                                  |  ups-fast-shutdown.path
                                  v
                       ups-fast-shutdown.service  (--reason onbatt)
   FSD    --> SHUTDOWNCMD --> ups-fast-shutdown-fsd.service  (--reason fsd)
                                  |
          qm shutdown <id> --timeout <n> --forceStop 1   (parallel)  -->  systemctl poweroff
```

- **15 s debounce.** `ups-fast-shutdown` polls `upsc` every second for 15 s. One `OL` reading aborts the run, so a flicker does not stop the lab. An unreadable UPS counts as still on battery.
- **Two entry points, one script.** `ONBATT` plus 15 s is the normal path. `FSD` (the NAS sets it when the battery is low or DSM goes down) is the safety net and skips the debounce. A lock (`flock`) makes the two runs mutually exclusive.
- **Graceful first.** `qm shutdown --timeout <n> --forceStop 1` sends ACPI shutdown, waits `n` seconds, and only then stops the VM. `qm stop` is used only when `qm shutdown` itself failed and the VM is still running (for example a backup lock).
- **Parallel.** All running VMs start together. The longest timeout is listed first. A timeout above `VM_BUDGET_SECONDS` is lowered to it. The VM-ordering problem is solved by the clock, not by order: the cluster is stopped by about 95 s, the NAS at 180 s.
- **Host last.** After every VM job has returned, `sync` and `systemctl poweroff`.
- **Settings as code.** `iac/scripts/ProxmoxNutClient/files/ups-fast-shutdown.conf` holds the debounce, default timeout, budget and per-VM overrides (`name`, `vmid` or `prefix*` = seconds). The bastion and the deployer get 30 s because they hold no state.
- **No secrets in git.** The NUT user and password live in Vault at `proxmox/nut-client` (fields `username`, `password`, a new path, nothing existing is changed). `install.sh` reads them with the `vault` CLI and sends them over SSH stdin into `/etc/nut/upsmon.conf` (`0640 root:nut`); they never appear in a command line or a file in the repo.

### What is in the repo

| Path | Purpose |
|---|---|
| `iac/scripts/ProxmoxNutClient/install.sh` | Installs everything on the host over SSH. Dry run by default, `--apply` to act |
| `iac/scripts/ProxmoxNutClient/files/` | `ups-fast-shutdown.sh`, `ups-event.sh`, `upsmon.conf.tmpl`, `nut.conf`, `ups-fast-shutdown.conf`, systemd units |
| `iac/scripts/ProxmoxNutClient/tests/test_ups_fast_shutdown.sh` | Tests of the plan, timeouts, abort, FSD, lock and fallbacks with fake `qm`, `upsc`, `systemctl` |

This follows how the repo already manages host bootstrap (`iac/scripts/InitialSetupTFUser`, `iac/scripts/HCVault`): reviewed scripts run from the admin machine over SSH, secrets from Vault.

### Limits worth knowing

- DSM generates the NUT server's user list itself, so a dedicated NUT user cannot be added on the NAS. The client uses the monitor account DSM provides, and its credentials are stored in Vault. If DSM regenerates it, update the Vault secret and re-run `install.sh --apply`.
- The UPS reports no runtime estimate, so the low-battery point is decided by the UPS's own charge threshold, not by time. The test records `battery.charge` to see how much margin 3 minutes leaves.
- A host `poweroff` also makes `pve-guests` stop any guest that is left, with its own timeouts. That is a second safety net, not the plan.
- The `vm` module sets no `startup` order, so after power returns all VMs with `onboot` start together. The shutdown order does not depend on it.

## After power returns

| Step | Who |
|---|---|
| UPS output comes back when mains returns and the battery has recharged enough | UPS |
| NAS powers on by itself (DSM: restart automatically after a power failure) | DSM |
| Proxmox powers on by itself (BIOS/UEFI: "Restore on AC power loss" = Power On) | BIOS |
| VMs with `onboot=1` start; check with `qm config <id> \| grep onboot` | Proxmox |
| NAS Docker and Vault start slowly; **Vault comes up sealed and must be unsealed by hand** | Dat |
| ESO and SecretStores recover once Vault is unsealed; NFS mounts in the cluster retry until the NAS answers | cluster |

## Preconditions (before the first install)

1. Your SSH key is in `root@192.168.1.237` (`ssh-copy-id`), so `ssh -o BatchMode=yes root@192.168.1.237 hostname` works.
2. DSM: Control Panel, Hardware & Power, UPS, UPS Server tab: enable the UPS server and add `192.168.1.237` to **Permitted DiskStation Devices**. Check from the host: `upsc ups@192.168.1.254 ups.status` prints `OL ...` (not `ACCESS-DENIED`). `upsc -l 192.168.1.254` lists the UPS name; this document assumes `ups`.
3. Vault holds `proxmox/nut-client` with `username` and `password`, only `A-Za-z0-9._~+/-` in them.
4. Install: `iac/scripts/ProxmoxNutClient/install.sh` (read the dry run), then `install.sh --apply`.
5. On the host: `systemctl is-active nut-monitor ups-fast-shutdown.path` prints `active` twice, and `/usr/local/sbin/ups-fast-shutdown --dry-run` lists every running VM.

## DSM settings (Dat sets these in DSM, bots have no access)

Control Panel, Hardware & Power (label wording differs a little between DSM versions):

| Tab | Setting | Value |
|---|---|---|
| General | Restart automatically after a power failure | on |
| UPS | Enable UPS support | on, type USB UPS |
| UPS | Time before DiskStation enters Safe Mode | **3 minutes** |
| UPS | Shut down UPS when the system enters Safe Mode | **on** |
| UPS Server | Enable UPS server | on |
| UPS Server | Permitted DiskStation Devices | `192.168.1.237` |

## Test plan: pull the plug

### 0. Rehearsal without pulling the plug

1. `ups-fast-shutdown --dry-run` on the host: expect the plan, no VM touched.
2. `touch /run/nut/ups-fast-shutdown.trigger` while the UPS is `OL`: expect `UPS back online after 1s ... aborting` in `journalctl -u ups-fast-shutdown`, and no VM stops.

### 1. Go / no-go checklist

- [ ] Preconditions 1–5 done; DSM table above set.
- [ ] A recent backup of the VMs and of the NAS data you care about exists (the test stops the VMs and the NAS for real).
- [ ] No backup, snapshot or Hyper Backup/rsync job is running or due in the next hour.
- [ ] UPS charge is 100% and `ups.status` is `OL`.
- [ ] Everyone who uses the lab is told it will be off for about 15 minutes.
- [ ] You have a way to power the Proxmox host and the NAS on again (physical access or out-of-band).
- [ ] Open four terminals: `journalctl -fu nut-monitor -u ups-fast-shutdown` on the host, `watch -n 2 qm list` on the host, `watch -n 2 upsc ups@192.168.1.254` anywhere, the DSM log.

### 2. Timeline with expected evidence

Write down the wall-clock time of the pull as T0.

| T0 + | Expect | Where |
|---|---|---|
| 0–4 s | `UPS ups@192.168.1.254 on battery` | `journalctl -u nut-monitor` |
| about 4 s | `ups-fast-shutdown: start, reason=onbatt` | `journalctl -u ups-fast-shutdown` |
| about 19 s | `on battery for 15s (status 'OB DISCHRG'), going ahead` and one `vm <id> (<name>): shutdown, timeout <n>s, force-stop only after it` per running VM | same |
| 19–95 s | `vm <id> (<name>): stopped` for each VM; `qm list` shows `stopped`; no `forcing stop` line unless a VM hung | same, `qm list` |
| about 95 s | `vm shutdown finished, 0 with errors`, then `powering off the host` | same |
| about 100–120 s | host unreachable (ping stops). **Proxmox done by 2:00** | ping |
| 180 s | NAS: Safe Mode, then shutdown (DSM log, NAS stops answering) | DSM, ping |
| after the NAS stops | UPS output off, UPS display off | UPS |

Pass criteria: every VM stopped without `forcing stop`; host off by 2:00; NAS enters Safe Mode at about 3:00 and the UPS turns off after the NAS is down; no data service of the NAS was still serving NFS to a running client when it stopped.

### 3. How to abort

- Before about T0 + 19 s: plug back in. The log shows `UPS back online ... aborting`, nothing stops.
- After VM shutdowns start: they cannot be recalled. Let them finish, then power the host on and follow the recovery list.
- To disable the mechanism for maintenance: `systemctl disable --now ups-fast-shutdown.path nut-monitor.service`. To stop a run in progress: `systemctl stop ups-fast-shutdown.service ups-fast-shutdown-fsd.service`.

### 4. Recovery checklist after power returns

- [ ] UPS and NAS are on. Unseal Vault; `curl -sk https://192.168.1.254:8200/v1/sys/health` shows `sealed: false`.
- [ ] Proxmox is on, `qm list` shows every VM `running` (otherwise `qm start <id>` the control planes first, then the workers).
- [ ] `kubectl get nodes` all `Ready`; no pod `Pending` or `CrashLoopBackOff` after 10 minutes.
- [ ] SecretStores and ExternalSecrets are `Ready`; ArgoCD apps `Healthy`.
- [ ] `systemctl is-active nut-monitor ups-fast-shutdown.path` is `active` and `upsc ups@192.168.1.254 ups.status` is `OL`.
- [ ] Time sync and DNS fine (`chronyc tracking`, resolve a cluster name).

### 5. Record

| What | How |
|---|---|
| T0, time each VM stopped, time the host went off, time the NAS went off, time the UPS went off | clocks plus the journal |
| Any `forcing stop` or `returned an error` line and which VM | `journalctl -u ups-fast-shutdown` |
| `battery.charge` and `ups.load` at T0 and at the end | `upsc` |
| Boot times back: host, NAS, Vault unsealed, cluster Ready | clocks |
| What to change: per-VM timeouts in `ups-fast-shutdown.conf`, Safe Mode delay | edit, re-run `install.sh --apply`, dry-run again |
