# Power loss and the boot gate

What happens to the lab when mains power fails and returns, what the repo does about it, and how to test it by pulling the plug.

## Facts this design rests on

| Fact | Source |
|---|---|
| Only the NAS (`192.168.1.254`: Vault `8200`, NFS `2049`) is on the UPS. The Proxmox host (`192.168.1.237`) is not, so it dies the moment mains fails and can never get a warning. | stated by the lab owner; the host cannot reach the UPS |
| Guests have `onboot=1` and no `startup` order (`qm config <id> \| grep -E 'onboot\|startup'` on VMs 101–108). | read from the host, 2026-12-07 |
| The cluster leaves through the Proxmox host with NAT, so the NAS sees `192.168.1.237`. | `docs/architecture.md` |
| The host has no NFS storage of its own (`/etc/pve/storage.cfg` lists only `local` and `local-lvm`). The NFS the cluster needs is mounted inside the VMs. | read from the host |

Because the host dies first, nothing can shut the VMs down cleanly on a power cut; they are stopped like a pulled plug. The repo can only make the **return** safe: the guests must not start before the NAS can serve NFS and Vault.

## Timeline

T0 is the moment mains fails. R is the moment mains returns; R is later than T0 by an unknown time. Every row is counted from T0 or from R, as its first column says.

| Time | What happens | Owner |
|---|---|---|
| T0 | Proxmox is off at once; the VMs die with it | physics |
| T0 | UPS runs the NAS on battery | UPS |
| T0 + 1 min | NAS enters Safe Mode (DSM setting) | DSM |
| T0 + 1 min 30 s | UPS turns its output off, about 30 s after Safe Mode (DSM: shut down UPS in Safe Mode) | DSM + UPS |
| R | mains returns; if the UPS output is off, it stays off for 180 s | UPS (Dat confirms the setting) |
| R + 180 s | UPS output turns on; the NAS boots by itself (DSM: restart automatically after a power failure) | UPS + DSM |
| about R + 180 s | Proxmox boots by itself (BIOS: power on after power loss) | BIOS |
| host up | `pve-guests.service` runs `pve-boot-gate`: waits for NFS `2049` and Vault `8200` on the NAS | this repo |
| NAS answers, or 10 min after the host is up | guests start (`startall`); with the NAS up there is no delay | Proxmox |
| after the guests are up | Vault is sealed: unseal it by hand; ESO and the NFS mounts then recover | Dat |

### Mains returns at different moments

| R falls | What happens | What to do |
|---|---|---|
| before T0 + 1 min (before Safe Mode) | the NAS never went down: the gate finds both ports open and the guests start at once | nothing |
| after Safe Mode, before the UPS output is off | there is no abort: Safe Mode is not cancelled when mains returns. DSM has stopped its services, so `2049` and `8200` are closed. Whether the UPS still cuts its output and turns it on again after 180 s, or keeps it on with the NAS idle in Safe Mode, depends on the UPS model: not verified, Dat confirms it on the UPS | if the NAS is not back by itself, power-cycle it. The gate waits 10 minutes with the ports closed and then starts the guests anyway |
| after the UPS output is off | the normal path in the table above | nothing |

## The boot gate

`pve-guests.service` is what starts the `onboot` guests at host boot. A drop-in adds one line to it:

```
ExecStartPre=-/usr/bin/timeout 900 /usr/local/sbin/pve-boot-gate
```

`pve-boot-gate` probes TCP `2049` and `8200` on `192.168.1.254` every 5 s and exits as soon as both answer. After 600 s it gives up waiting and exits 0 anyway, so the guests start. Every state change and the final result are logged to the journal under `pve-guests`.

| Behaviour | How it is guaranteed |
|---|---|
| Never blocks forever | the loop stops at `GATE_TIMEOUT` (600 s, at most 900 s); each probe is capped by `timeout`; the unit line wraps everything in `timeout 900`; the leading `-` ignores a failing exit status; the script itself always exits 0 |
| No delay on a normal reboot | both ports answer on the first probe, so the gate returns in about 1 s |
| Fails open | a missing `timeout` command, bad settings or a bad config file never stop the guests from starting |
| The host's own `startall-onboot-delay` is kept | the drop-in only adds a second `ExecStartPre`; the shipped `pve-startall-delay` runs first |

Settings are in `/etc/pve-boot-gate.conf` (`GATE_HOST`, `GATE_PORTS`, `GATE_TIMEOUT`, `GATE_INTERVAL`, `GATE_CONNECT_TIMEOUT`); an existing file is not overwritten by a re-install.

`GATE_TIMEOUT` has a ceiling of 900 s, the `timeout 900` on the unit line. A larger value is cut to 900 s and the journal says so. In the worst case the gate ends about one probe round (one `GATE_CONNECT_TIMEOUT` per port) after `GATE_TIMEOUT`.

### Why this mechanism and not another

Checked against the installed Proxmox VE 8.2.2 (`/lib/systemd/system/pve-guests.service`, `/usr/share/perl5/PVE/API2/Nodes.pm`, `/usr/share/pve-manager/helpers/pve-startall-delay`) on 2026-12-07:

| Option | Delays `onboot` guests on a condition? | Why |
|---|---|---|
| Drop-in with `ExecStartPre` on `pve-guests.service` (chosen) | yes | `pve-guests.service` is `Type=oneshot` with `ExecStart=pvesh create /nodes/localhost/startall`; `startall` is what starts the guests. A failing or slow `ExecStartPre` runs before it. `TimeoutSec=infinity` on the unit means systemd will not kill the wait, so the script bounds itself. |
| `startup: order=N,up=S` on each VM | no | in `startall` the `up` value is a fixed `sleep` after a guest has started (3 s default for qemu); `order` only sorts guests. Neither looks at the network. |
| Node option `startall-onboot-delay` | no | a fixed `sleep` in `pve-startall-delay`; the NAS may need longer or be faster, and it never checks. |
| VM `hookscript` (`pre-start`) | partly | runs per VM, so it needs a config change on every VM (a change to the VM resources in OpenTofu, with plan risk on existing VMs) and a snippet on storage; a failing pre-start hook aborts that VM's start instead of failing open. |
| A new unit `Before=pve-guests.service` | yes, but equal | works, but a drop-in on the unit that does the work is one file less and keeps ordering and logs in one place. |

### Install and uninstall (Dat's step)

The installer follows the repo's existing host-bootstrap pattern (`iac/scripts/HCVault`, `iac/scripts/InitialSetupTFUser`): reviewed scripts run from the admin machine over SSH. It is outside OpenTofu, so `tofu plan` is unchanged: no `.tf` file is part of this change, and no VM, disk or `vm_secret` resource is touched.

```bash
iac/scripts/ProxmoxBootGate/install.sh            # dry run: prints the plan, sends nothing
iac/scripts/ProxmoxBootGate/install.sh --apply    # installs over SSH, then daemon-reload
iac/scripts/ProxmoxBootGate/install.sh --uninstall --apply
```

`--apply` copies the script to `/usr/local/sbin/pve-boot-gate`, the drop-in to `/etc/systemd/system/pve-guests.service.d/boot-gate.conf`, and runs `systemctl daemon-reload`. It does not restart `pve-guests` and does not start, stop or reboot anything. Afterwards the installer prints `systemctl cat pve-guests` lines and one `pve-boot-gate --dry-run` probe.

Check on the host after the install:

- `systemctl cat pve-guests` shows both `ExecStartPre` lines.
- `/usr/local/sbin/pve-boot-gate --dry-run` prints `every port answers` while the NAS is up.
- After the next boot: `journalctl -b -u pve-guests | grep pve-boot-gate` shows `ready after Ns` or `timeout after 600s`.

### Limits worth knowing

- The gate checks that the ports answer, not that Vault is unsealed. A sealed Vault listens on `8200`, so the guests start and ESO retries until you unseal it.
- A planned reboot of the host while the NAS is down (for example NAS maintenance) holds the guests for up to 10 minutes. Lower `GATE_TIMEOUT` in `/etc/pve-boot-gate.conf` beforehand, or start the guests by hand with `qm start <id>` (the gate does not block manual starts).
- VMs are killed uncleanly on every power cut, because the host has no warning. etcd and databases recover from a crash but it is a risk; putting the Proxmox host on a UPS (or a second UPS) is the only way to remove it.

## Settings Dat sets himself

Only Dat can confirm these; menu wording differs by DSM version and by BIOS vendor, and nothing here has been verified on the devices.

### DSM (Control Panel, Hardware & Power)

| Tab | Setting | Value |
|---|---|---|
| General | Restart automatically after a power failure | on |
| UPS | Enable UPS support, type USB UPS | on |
| UPS | Time before DiskStation enters Safe Mode | **1 minute** |
| UPS | Shut down UPS when the system enters Safe Mode | **on** |

DSM steps: open Control Panel, Hardware & Power, tab UPS, tick *Enable UPS support*, set the Safe Mode time to 1 minute, tick *Shut down UPS when the system enters Safe Mode*, Apply; tab General, tick *Restart automatically after a power failure*, Apply.

### UPS

Output turn-on delay after power returns: **180 s**. Where it is set depends on the UPS model (front panel or vendor tool). Dat confirms the model supports it and that the 30 s between Safe Mode and output off holds.

### Proxmox host BIOS/UEFI

Power setting *Restore on AC Power Loss* (also called *AC Back* or *After Power Loss*): **Power On**. Without it the host stays off after the outage.

## Post-outage checklist

In this order:

- [ ] UPS and NAS are on; the NAS answers `ping 192.168.1.254`.
- [ ] Vault's container is running on the NAS (`docker ps` shows it; if not, its restart policy did not bring it back: start it, then continue).
- [ ] **Unseal Vault.** `curl -sk https://192.168.1.254:8200/v1/sys/health` shows `"sealed":false`.
- [ ] Proxmox is on; `journalctl -b -u pve-guests | grep pve-boot-gate` shows `ready` or `timeout`; `qm list` shows every VM `running` (otherwise `qm start <id>`, control planes first).
- [ ] `kubectl get nodes`: all `Ready`.
- [ ] etcd and the API server are healthy after the unclean VM stop: `kubectl get --raw /readyz` prints `ok`, and on a control plane `etcdctl endpoint health` reports healthy.
- [ ] ESO: `kubectl get secretstores,clustersecretstores,externalsecrets -A` all `Ready` / `SecretSynced` (delete nothing, wait a few minutes after the unseal).
- [ ] NFS mounts inside the nodes: `ssh <node> 'findmnt -t nfs,nfs4'` lists the mounts and `ls` on one answers.
- [ ] `kubectl get pods -A` shows every pod `Running` or `Completed`, none `Pending`, none `CrashLoopBackOff`; check again after 10 minutes.
- [ ] ArgoCD apps `Healthy` and `Synced`.
- [ ] `chronyc tracking` is fine on the host.

## Test plan: pull the plug

### 0. Rehearsal without pulling the plug

1. `bash iac/scripts/ProxmoxBootGate/tests/test_pve_boot_gate.sh` on any machine: expect `0 failed`.
2. After the install, `/usr/local/sbin/pve-boot-gate --dry-run` on the host: expect `every port answers`, no wait.
3. Optional: set `GATE_PORTS="2049 8299"` in the environment for one `pve-boot-gate --dry-run`: expect `no answer on port(s) 8299 ... would wait up to 600s`, and a return within seconds.

4. Optional, before the first real pull: stop the Proxmox host with a clean `shutdown -h now` instead of pulling its plug, then run the return path (NAS answering, gate, checklist). That tests the return path without the unclean-stop risk; pull the plug only afterwards.

### 1. Go / no-go

- [ ] Gate installed and rehearsed; DSM, UPS and BIOS settings above are set.
- [ ] A recent backup of the VMs and of the NAS data you care about (the test cuts both for real).
- [ ] No backup, snapshot or sync job running or due in the next hour.
- [ ] UPS at 100%, NAS shows mains power.
- [ ] Everyone who uses the lab knows it will be off for about 15 minutes.
- [ ] Physical access to the host and the NAS.
- [ ] Open: `ping` to `192.168.1.237` and `192.168.1.254`, the DSM log, and a note of wall-clock time.

### 2. Timeline with expected observations

Write down T0, the moment the plug is pulled.

| When | Expect | Where |
|---|---|---|
| T0 | Proxmox host stops answering ping at once; the VMs are gone | ping |
| T0 + 1 min | NAS enters Safe Mode (DSM log, services stop) | DSM log |
| about T0 + 1 min 30 s | NAS is down and the UPS output turns off | ping, UPS display |
| plug back in | UPS output stays off for about 180 s, then turns on | clock |
| UPS on + a few minutes | NAS boots (DSM log) | ping |
| about the same time | Proxmox host boots; the guests do not start yet if the NAS is still down | ping, console |
| host up | `journalctl -b -u pve-guests` shows `waiting for 192.168.1.254 ports 2049 8200` and then `no answer ... port(s)` while the NAS boots | host journal |
| NAS ports open | `ready after Ns ... starting the guests`; `Starting VM 101` follows | host journal |
| Vault not unsealed yet | VMs up, ESO secrets not synced | `kubectl` |

Pass: the guests start after the NAS answers and before 10 minutes, the host did not hang, and the checklist ends all green after the unseal. To see the timeout path too, keep the NAS off for 10 minutes once and expect `timeout after 600s ... starting the guests anyway`.

### 3. How to abort

- Before the NAS reaches Safe Mode (before T0 + 1 min): plug back in; nothing on the NAS stops, and only the Proxmox host and the VMs have been cut.
- After Safe Mode there is no abort: plugging back in does not cancel it (see "Mains returns at different moments"). Let the test run; if the NAS does not come back by itself, power-cycle it.
- After the host boots and the gate is waiting: nothing to abort; if you must start the guests now, run `qm start <id>` by hand (the gate does not block manual starts), or wait for the 10 minute timeout.
- To remove the gate: `iac/scripts/ProxmoxBootGate/install.sh --uninstall --apply`.

### 4. Record

| What | How |
|---|---|
| T0, NAS Safe Mode time, UPS off time, UPS on time, NAS answering, host answering, `ready` or `timeout` time | clocks plus `journalctl -b -u pve-guests` |
| Seconds the gate waited | the `ready after Ns` line |
| Anything `Pending`, `CrashLoopBackOff` or not synced after the unseal | the checklist |
