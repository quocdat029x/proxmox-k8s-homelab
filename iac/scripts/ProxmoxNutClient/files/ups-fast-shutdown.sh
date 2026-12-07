#!/usr/bin/env bash
set -uo pipefail

CONFIG_FILE="${UPS_FAST_SHUTDOWN_CONFIG:-/etc/ups-fast-shutdown.conf}"
QM_BIN="${QM_BIN:-qm}"
UPSC_BIN="${UPSC_BIN:-upsc}"
SYSTEMCTL_BIN="${SYSTEMCTL_BIN:-systemctl}"
TIMEOUT_BIN="${TIMEOUT_BIN:-timeout}"
TRIGGER_FILE="${UPS_TRIGGER_FILE:-/run/nut/ups-fast-shutdown.trigger}"
LOCK_FILE="${UPS_LOCK_FILE:-/run/ups-fast-shutdown.lock}"
FLOCK_BIN="${FLOCK_BIN:-flock}"

UPS_TARGET="ups@192.168.1.254"
DEBOUNCE_SECONDS=15
DEFAULT_VM_TIMEOUT=60
VM_BUDGET_SECONDS=75
VM_TIMEOUTS=""

DRY_RUN=0
REASON="onbatt"

usage() {
  cat <<USAGE
Usage: ups-fast-shutdown [--dry-run] [--reason onbatt|fsd] [--config FILE]

  --dry-run   print the plan; never shut a VM or the host down
  --reason    onbatt: wait out the debounce and re-check the UPS first (default)
              fsd:    the UPS server asked for shutdown, act at once
  --config    settings file (default ${CONFIG_FILE})
USAGE
}

log() {
  printf '%s ups-fast-shutdown: %s\n' "$(date '+%Y-%m-%dT%H:%M:%S%z')" "$*"
}

die_usage() {
  printf 'ups-fast-shutdown: %s\n' "$1" >&2
  usage >&2
  exit 64
}

parse_args() {
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --dry-run) DRY_RUN=1 ;;
      --reason)
        [ "$#" -ge 2 ] || die_usage "--reason needs a value"
        REASON="$2"
        shift
        ;;
      --config)
        [ "$#" -ge 2 ] || die_usage "--config needs a value"
        CONFIG_FILE="$2"
        shift
        ;;
      -h | --help)
        usage
        exit 0
        ;;
      *) die_usage "unknown argument: $1" ;;
    esac
    shift
  done
  case "$REASON" in
    onbatt | fsd) ;;
    *) die_usage "--reason must be onbatt or fsd" ;;
  esac
}

apply_setting() {
  local key="$1" value="$2"
  value="${value%\"}"
  value="${value#\"}"
  case "$key" in
    UPS_TARGET) UPS_TARGET="$value" ;;
    DEBOUNCE_SECONDS) DEBOUNCE_SECONDS="$value" ;;
    DEFAULT_VM_TIMEOUT) DEFAULT_VM_TIMEOUT="$value" ;;
    VM_BUDGET_SECONDS) VM_BUDGET_SECONDS="$value" ;;
    VM_TIMEOUTS) VM_TIMEOUTS="$value" ;;
    *) log "ignoring unknown setting '${key}' in ${CONFIG_FILE}" ;;
  esac
}

load_config() {
  local key value
  if [ -r "$CONFIG_FILE" ]; then
    while IFS='=' read -r key value; do
      case "$key" in '' | ' '*) continue ;; esac
      apply_setting "$key" "$value"
    done <"$CONFIG_FILE"
  fi
  for var in DEBOUNCE_SECONDS DEFAULT_VM_TIMEOUT VM_BUDGET_SECONDS; do
    case "${!var}" in
      '' | *[!0-9]*) log "invalid ${var}='${!var}', must be a whole number"; exit 78 ;;
    esac
  done
}

ups_status() {
  "$UPSC_BIN" "$UPS_TARGET" ups.status 2>/dev/null
}

status_is_online() {
  case " $1 " in
    *" OL "*) return 0 ;;
    *) return 1 ;;
  esac
}

pattern_matches() {
  local pattern="$1" subject="$2"
  case "$pattern" in
    *'*') [[ "$subject" == "${pattern%\*}"* ]] ;;
    *) [[ "$subject" == "$pattern" ]] ;;
  esac
}

vm_timeout_for() {
  local vmid="$1" name="$2" entry pattern value
  for entry in $VM_TIMEOUTS; do
    pattern="${entry%%=*}"
    value="${entry#*=}"
    case "$value" in '' | *[!0-9]*) continue ;; esac
    if pattern_matches "$pattern" "$vmid" || pattern_matches "$pattern" "$name"; then
      printf '%s\n' "$value"
      return
    fi
  done
  printf '%s\n' "$DEFAULT_VM_TIMEOUT"
}

plan_vms() {
  local vmid name status rest timeout
  while read -r vmid name status rest; do
    case "$vmid" in '' | *[!0-9]*) continue ;; esac
    [ "$status" = "running" ] || continue
    timeout="$(vm_timeout_for "$vmid" "$name")"
    if [ "$timeout" -gt "$VM_BUDGET_SECONDS" ]; then
      timeout="$VM_BUDGET_SECONDS"
    fi
    printf '%s %s %s\n' "$timeout" "$vmid" "$name"
  done < <("$QM_BIN" list 2>/dev/null) | sort -k1,1nr -k2,2n
}

shutdown_one_vm() {
  local timeout="$1" vmid="$2" name="$3" outer
  outer=$((timeout + 25))
  log "vm ${vmid} (${name}): shutdown, timeout ${timeout}s, force-stop only after it"
  if "$TIMEOUT_BIN" --kill-after=5 "$outer" "$QM_BIN" shutdown "$vmid" \
    --timeout "$timeout" --forceStop 1; then
    log "vm ${vmid} (${name}): stopped"
    return 0
  fi
  if "$QM_BIN" status "$vmid" 2>/dev/null | grep -q 'status: running'; then
    log "vm ${vmid} (${name}): still running after shutdown failed, forcing stop"
    "$TIMEOUT_BIN" --kill-after=5 30 "$QM_BIN" stop "$vmid" --skiplock 1 --timeout 15
  fi
  log "vm ${vmid} (${name}): shutdown returned an error"
  return 1
}

debounce_then_confirm() {
  local waited=0 status
  while [ "$waited" -lt "$DEBOUNCE_SECONDS" ]; do
    sleep 1
    waited=$((waited + 1))
    status="$(ups_status || true)"
    if status_is_online "$status"; then
      log "UPS back online after ${waited}s (status '${status}'), aborting"
      return 1
    fi
  done
  log "on battery for ${DEBOUNCE_SECONDS}s (status '${status:-unreadable}'), going ahead"
  return 0
}

run_plan() {
  local plan="$1" timeout vmid name pids=() failed=0 pid
  while read -r timeout vmid name; do
    [ -n "$vmid" ] || continue
    shutdown_one_vm "$timeout" "$vmid" "$name" &
    pids+=("$!")
  done <<<"$plan"
  for pid in "${pids[@]}"; do
    wait "$pid" || failed=$((failed + 1))
  done
  log "vm shutdown finished, ${failed} with errors"
  return 0
}

print_plan() {
  local plan="$1" timeout vmid name
  log "DRY RUN: reason=${REASON} ups=${UPS_TARGET}"
  if [ "$REASON" = "onbatt" ]; then
    log "DRY RUN: would poll ${UPS_TARGET} every second for ${DEBOUNCE_SECONDS}s and abort if it reports OL"
    log "DRY RUN: current status '$(ups_status || echo unreadable)'"
  else
    log "DRY RUN: reason fsd, no debounce"
  fi
  if [ -z "$plan" ]; then
    log "DRY RUN: no running VM"
  fi
  while read -r timeout vmid name; do
    [ -n "$vmid" ] || continue
    log "DRY RUN: would run: ${QM_BIN} shutdown ${vmid} --timeout ${timeout} --forceStop 1   (${name}, in parallel)"
  done <<<"$plan"
  log "DRY RUN: would then run: ${SYSTEMCTL_BIN} poweroff"
}

main() {
  parse_args "$@"
  load_config
  rm -f "$TRIGGER_FILE" 2>/dev/null || true

  local plan
  if [ "$DRY_RUN" -eq 1 ]; then
    plan="$(plan_vms)"
    print_plan "$plan"
    return 0
  fi

  exec 9>"$LOCK_FILE"
  if ! "$FLOCK_BIN" -n 9; then
    log "another ups-fast-shutdown run holds the lock, leaving it to that run"
    return 0
  fi
  log "start, reason=${REASON}"
  if [ "$REASON" = "onbatt" ]; then
    debounce_then_confirm || return 0
  fi
  plan="$(plan_vms)"
  run_plan "$plan"
  sync
  log "powering off the host"
  exec "$SYSTEMCTL_BIN" poweroff
}

main "$@"
