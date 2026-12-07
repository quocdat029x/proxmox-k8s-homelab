#!/usr/bin/env bash
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FILES="${HERE}/files"

PROXMOX_HOST="${PROXMOX_HOST:-192.168.1.237}"
PROXMOX_USER="${PROXMOX_USER:-root}"
VAULT_ADDR="${VAULT_ADDR:-https://192.168.1.254:8200}"
VAULT_PATH="${VAULT_PATH:-proxmox/nut-client}"
UPS_TARGET="${UPS_TARGET:-ups@192.168.1.254}"
APPLY=0

usage() {
  cat <<USAGE
Usage: install.sh [--apply]

Installs the NUT client and the UPS fast shutdown on the Proxmox host over SSH.
Without --apply it only prints what it would do and touches nothing.

Environment: PROXMOX_HOST (${PROXMOX_HOST}), PROXMOX_USER (${PROXMOX_USER}),
VAULT_ADDR (${VAULT_ADDR}), VAULT_PATH (${VAULT_PATH}, fields username and password),
UPS_TARGET (${UPS_TARGET}).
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

remote_files() {
  printf '%s\n' \
    "ups-fast-shutdown.sh -> /usr/local/sbin/ups-fast-shutdown (0755 root:root)" \
    "ups-event.sh -> /usr/local/sbin/ups-event (0755 root:root)" \
    "ups-fast-shutdown.conf -> /etc/ups-fast-shutdown.conf (0644 root:root)" \
    "nut.conf -> /etc/nut/nut.conf (0644 root:root)" \
    "upsmon.conf.tmpl -> /etc/nut/upsmon.conf (0640 root:nut, credentials from ${VAULT_PATH})" \
    "ups-fast-shutdown.service, ups-fast-shutdown-fsd.service, ups-fast-shutdown.path -> /etc/systemd/system/"
}

print_plan() {
  say "DRY RUN against ${PROXMOX_USER}@${PROXMOX_HOST}, nothing is read from Vault or sent"
  say "step 1: apt-get install -y nut-client"
  say "step 2: copy and install"
  remote_files | sed 's/^/           /'
  say "step 3: systemctl daemon-reload; enable --now nut-monitor.service and ups-fast-shutdown.path"
  say "step 4: read only check: upsc ${UPS_TARGET} ups.status"
  say "step 5: ups-fast-shutdown --dry-run"
  say "re-run with --apply to do it"
}

read_credentials() {
  command -v vault >/dev/null || { say "vault CLI not found" >&2; exit 69; }
  NUT_USER="$(VAULT_ADDR="$VAULT_ADDR" vault kv get -field=username "$VAULT_PATH")"
  NUT_PASSWORD="$(VAULT_ADDR="$VAULT_ADDR" vault kv get -field=password "$VAULT_PATH")"
  if ! printf '%s%s' "$NUT_USER" "$NUT_PASSWORD" | grep -Eq '^[A-Za-z0-9._~+/-]+$'; then
    say "username or password in ${VAULT_PATH} is empty or has characters outside A-Z a-z 0-9 . _ ~ + / -" >&2
    exit 65
  fi
}

remote() {
  ssh -o BatchMode=yes "${PROXMOX_USER}@${PROXMOX_HOST}" "$@"
}

copy_files() {
  tar -C "$FILES" -cf - . | remote 'rm -rf /root/ups-fast-shutdown-stage && mkdir -p /root/ups-fast-shutdown-stage && tar -C /root/ups-fast-shutdown-stage -xf -'
}

install_remote() {
  printf '%s\n%s\n%s\n' "$UPS_TARGET" "$NUT_USER" "$NUT_PASSWORD" | remote 'set -euo pipefail
read -r ups_target
read -r nut_user
read -r nut_password
stage=/root/ups-fast-shutdown-stage
export DEBIAN_FRONTEND=noninteractive
apt-get install -y nut-client
install -m 0755 -o root -g root "$stage/ups-fast-shutdown.sh" /usr/local/sbin/ups-fast-shutdown
install -m 0755 -o root -g root "$stage/ups-event.sh" /usr/local/sbin/ups-event
install -m 0644 -o root -g root "$stage/ups-fast-shutdown.conf" /etc/ups-fast-shutdown.conf
install -m 0644 -o root -g root "$stage/nut.conf" /etc/nut/nut.conf
install -m 0644 -o root -g root "$stage/ups-fast-shutdown.service" /etc/systemd/system/ups-fast-shutdown.service
install -m 0644 -o root -g root "$stage/ups-fast-shutdown-fsd.service" /etc/systemd/system/ups-fast-shutdown-fsd.service
install -m 0644 -o root -g root "$stage/ups-fast-shutdown.path" /etc/systemd/system/ups-fast-shutdown.path
umask 027
tmp="$(mktemp)"
ups_target="$ups_target" nut_user="$nut_user" nut_password="$nut_password" \
awk "{gsub(/@UPS_TARGET@/, ENVIRON[\"ups_target\"]); gsub(/@NUT_USER@/, ENVIRON[\"nut_user\"]); gsub(/@NUT_PASSWORD@/, ENVIRON[\"nut_password\"]); print}" \
  "$stage/upsmon.conf.tmpl" >"$tmp"
install -m 0640 -o root -g nut "$tmp" /etc/nut/upsmon.conf
rm -f "$tmp"
rm -rf "$stage"
systemctl daemon-reload
systemctl enable --now nut-monitor.service
systemctl restart nut-monitor.service
systemctl enable --now ups-fast-shutdown.path'
}

verify_remote() {
  say "read only check of the UPS from the host"
  remote "upsc ${UPS_TARGET} ups.status" || say "the UPS server did not answer: see docs/ups-shutdown.md, preconditions"
  say "dry run of the shutdown plan on the host"
  remote "/usr/local/sbin/ups-fast-shutdown --dry-run"
}

main() {
  parse_args "$@"
  if [ "$APPLY" -eq 0 ]; then
    print_plan
    return 0
  fi
  read_credentials
  copy_files
  install_remote
  verify_remote
}

main "$@"
