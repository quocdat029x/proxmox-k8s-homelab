#!/usr/bin/env bash
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FILES="${HERE}/files"

PROXMOX_HOST="${PROXMOX_HOST:-192.168.1.237}"
PROXMOX_USER="${PROXMOX_USER:-root}"
APPLY=0
UNINSTALL=0

usage() {
  cat <<USAGE
Usage: install.sh [--apply] [--uninstall]

Installs the boot gate on the Proxmox host over SSH: pve-guests.service waits
for the NAS (NFS 2049, Vault 8200) before it starts the guests.
Without --apply it only prints what it would do and touches nothing.
--uninstall removes the gate (with --apply).

Environment: PROXMOX_HOST (${PROXMOX_HOST}), PROXMOX_USER (${PROXMOX_USER}).
USAGE
}

say() {
  printf 'install: %s\n' "$*"
}

parse_args() {
  for arg in "$@"; do
    case "$arg" in
      --apply) APPLY=1 ;;
      --dry-run) APPLY=0 ;;
      --uninstall) UNINSTALL=1 ;;
      -h | --help)
        usage
        exit 0
        ;;
      *)
        usage >&2
        exit 64
        ;;
    esac
  done
}

print_plan() {
  say "DRY RUN against ${PROXMOX_USER}@${PROXMOX_HOST}, nothing is sent"
  if [ "$UNINSTALL" -eq 1 ]; then
    say "step 1: rm /etc/systemd/system/pve-guests.service.d/boot-gate.conf /usr/local/sbin/pve-boot-gate /etc/pve-boot-gate.conf"
    say "step 2: systemctl daemon-reload (pve-guests is not restarted, no guest is touched)"
  else
    say "step 1: pve-boot-gate.sh -> /usr/local/sbin/pve-boot-gate (0755 root:root)"
    say "step 2: pve-boot-gate.conf -> /etc/pve-boot-gate.conf (0644 root:root), kept if it exists"
    say "step 3: boot-gate.conf -> /etc/systemd/system/pve-guests.service.d/boot-gate.conf (0644 root:root)"
    say "step 4: systemctl daemon-reload (pve-guests is not restarted, no guest is touched)"
    say "step 5: read only checks: systemctl cat pve-guests, pve-boot-gate --dry-run"
  fi
  say "re-run with --apply to do it"
}

remote() {
  ssh -o BatchMode=yes "${PROXMOX_USER}@${PROXMOX_HOST}" "$@"
}

copy_files() {
  tar -C "$FILES" -cf - . | remote 'rm -rf /root/pve-boot-gate-stage && mkdir -p /root/pve-boot-gate-stage && tar -C /root/pve-boot-gate-stage -xf -'
}

install_remote() {
  remote 'set -euo pipefail
stage=/root/pve-boot-gate-stage
install -m 0755 -o root -g root "$stage/pve-boot-gate.sh" /usr/local/sbin/pve-boot-gate
if [ ! -e /etc/pve-boot-gate.conf ]; then
  install -m 0644 -o root -g root "$stage/pve-boot-gate.conf" /etc/pve-boot-gate.conf
fi
install -d -m 0755 /etc/systemd/system/pve-guests.service.d
install -m 0644 -o root -g root "$stage/boot-gate.conf" /etc/systemd/system/pve-guests.service.d/boot-gate.conf
rm -rf "$stage"
systemctl daemon-reload'
}

uninstall_remote() {
  remote 'set -euo pipefail
rm -f /etc/systemd/system/pve-guests.service.d/boot-gate.conf /usr/local/sbin/pve-boot-gate /etc/pve-boot-gate.conf
rmdir --ignore-fail-on-non-empty /etc/systemd/system/pve-guests.service.d
systemctl daemon-reload'
}

verify_remote() {
  say "read only check: the unit as systemd sees it"
  remote "systemctl cat pve-guests | grep -n -E 'ExecStartPre|boot-gate'"
  say "read only check: one probe of the NAS, nothing waits"
  remote "/usr/local/sbin/pve-boot-gate --dry-run"
}

main() {
  parse_args "$@"
  if [ "$APPLY" -eq 0 ]; then
    print_plan
    return 0
  fi
  if [ "$UNINSTALL" -eq 1 ]; then
    uninstall_remote
    return 0
  fi
  copy_files
  install_remote
  verify_remote
}

main "$@"
