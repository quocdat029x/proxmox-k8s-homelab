#!/usr/bin/env bash
set -uo pipefail

CONF="${GATE_CONF:-/etc/pve-boot-gate.conf}"
DEFAULT_HOST="192.168.1.254"
DEFAULT_PORTS="2049 8200"
DEFAULT_TIMEOUT=600
MAX_TIMEOUT=900
DEFAULT_INTERVAL=5
DEFAULT_CONNECT_TIMEOUT=3
DRY_RUN=0

log() {
  printf 'pve-boot-gate: %s\n' "$*" >&2
}

usage() {
  cat <<USAGE
Usage: pve-boot-gate [--dry-run]

Waits until every TCP port in GATE_PORTS answers on GATE_HOST, or until
GATE_TIMEOUT seconds have passed, then exits 0 so the guests start either way.
--dry-run probes each port once, prints the settings and returns at once.

Settings (environment or ${CONF}): GATE_HOST (${DEFAULT_HOST}),
GATE_PORTS ("${DEFAULT_PORTS}"), GATE_TIMEOUT (${DEFAULT_TIMEOUT}, at most ${MAX_TIMEOUT}),
GATE_INTERVAL (${DEFAULT_INTERVAL}), GATE_CONNECT_TIMEOUT (${DEFAULT_CONNECT_TIMEOUT}).
USAGE
}

is_positive_int() {
  case "$1" in
    '' | *[!0-9]*) return 1 ;;
  esac
  [ "$1" -gt 0 ]
}

read_conf_file() {
  local key value
  [ -r "$CONF" ] || return 0
  while IFS='=' read -r key value || [ -n "$key" ]; do
    value="${value%\"}"
    value="${value#\"}"
    case "$key" in
      GATE_HOST) GATE_HOST="$value" ;;
      GATE_PORTS) GATE_PORTS="$value" ;;
      GATE_TIMEOUT) GATE_TIMEOUT="$value" ;;
      GATE_INTERVAL) GATE_INTERVAL="$value" ;;
      GATE_CONNECT_TIMEOUT) GATE_CONNECT_TIMEOUT="$value" ;;
    esac
  done <"$CONF"
}

load_settings() {
  local env_host="${GATE_HOST-}" env_ports="${GATE_PORTS-}" env_timeout="${GATE_TIMEOUT-}"
  local env_interval="${GATE_INTERVAL-}" env_connect="${GATE_CONNECT_TIMEOUT-}"
  read_conf_file
  HOST="${env_host:-${GATE_HOST:-$DEFAULT_HOST}}"
  PORTS="${env_ports:-${GATE_PORTS:-$DEFAULT_PORTS}}"
  TIMEOUT="${env_timeout:-${GATE_TIMEOUT:-$DEFAULT_TIMEOUT}}"
  INTERVAL="${env_interval:-${GATE_INTERVAL:-$DEFAULT_INTERVAL}}"
  CONNECT_TIMEOUT="${env_connect:-${GATE_CONNECT_TIMEOUT:-$DEFAULT_CONNECT_TIMEOUT}}"
  TIMEOUT_CMD="${GATE_TIMEOUT_CMD:-timeout}"
  if ! is_positive_int "$TIMEOUT"; then
    log "GATE_TIMEOUT '${TIMEOUT}' is not a positive integer, using ${DEFAULT_TIMEOUT}"
    TIMEOUT="$DEFAULT_TIMEOUT"
  fi
  if [ "$TIMEOUT" -gt "$MAX_TIMEOUT" ]; then
    log "GATE_TIMEOUT ${TIMEOUT}s is above the ${MAX_TIMEOUT}s the unit allows, using ${MAX_TIMEOUT}"
    TIMEOUT="$MAX_TIMEOUT"
  fi
  if ! is_positive_int "$INTERVAL"; then
    log "GATE_INTERVAL '${INTERVAL}' is not a positive integer, using ${DEFAULT_INTERVAL}"
    INTERVAL="$DEFAULT_INTERVAL"
  fi
  if ! is_positive_int "$CONNECT_TIMEOUT"; then
    log "GATE_CONNECT_TIMEOUT '${CONNECT_TIMEOUT}' is not a positive integer, using ${DEFAULT_CONNECT_TIMEOUT}"
    CONNECT_TIMEOUT="$DEFAULT_CONNECT_TIMEOUT"
  fi
  local port
  for port in $PORTS; do
    if ! is_positive_int "$port" || [ "$port" -gt 65535 ]; then
      log "GATE_PORTS has '${port}', using ${DEFAULT_PORTS}"
      PORTS="$DEFAULT_PORTS"
      break
    fi
  done
}

probe_port() {
  "$TIMEOUT_CMD" "$CONNECT_TIMEOUT" bash -c 'exec 3<>"/dev/tcp/$1/$2"' _ "$HOST" "$1" 2>/dev/null
}

check_all() {
  DOWN=""
  local port
  for port in $PORTS; do
    if ! probe_port "$port"; then
      DOWN="${DOWN:+${DOWN} }${port}"
    fi
  done
  [ -z "$DOWN" ]
}

dry_run() {
  log "dry run: host ${HOST}, ports ${PORTS}, timeout ${TIMEOUT}s, interval ${INTERVAL}s, connect timeout ${CONNECT_TIMEOUT}s"
  if check_all; then
    log "dry run: every port answers, the guests would start now"
  else
    log "dry run: no answer on port(s) ${DOWN}, the guests would wait up to ${TIMEOUT}s"
  fi
}

wait_for_ports() {
  local last_down="" remaining pause
  SECONDS=0
  log "waiting for ${HOST} ports ${PORTS}, at most ${TIMEOUT}s"
  while true; do
    if check_all; then
      log "ready after ${SECONDS}s: every port answers on ${HOST}, starting the guests"
      return 0
    fi
    if [ "$DOWN" != "$last_down" ]; then
      log "no answer on ${HOST} port(s) ${DOWN} after ${SECONDS}s"
      last_down="$DOWN"
    fi
    remaining=$((TIMEOUT - SECONDS))
    if [ "$remaining" -le 0 ]; then
      log "timeout after ${SECONDS}s, ${HOST} port(s) ${DOWN} still silent, starting the guests anyway"
      return 0
    fi
    pause="$INTERVAL"
    if [ "$pause" -gt "$remaining" ]; then
      pause="$remaining"
    fi
    sleep "$pause"
  done
}

main() {
  case "${1:-}" in
    --dry-run) DRY_RUN=1 ;;
    -h | --help)
      usage
      exit 0
      ;;
    '') ;;
    *)
      usage >&2
      exit 64
      ;;
  esac
  load_settings
  if ! command -v "$TIMEOUT_CMD" >/dev/null 2>&1; then
    log "'${TIMEOUT_CMD}' not found, cannot probe safely, starting the guests without waiting"
    exit 0
  fi
  if [ "$DRY_RUN" -eq 1 ]; then
    dry_run
    exit 0
  fi
  wait_for_ports
  exit 0
}

main "$@"
