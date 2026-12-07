#!/usr/bin/env bash
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="${HERE}/../files/pve-boot-gate.sh"
DROPIN="${HERE}/../files/boot-gate.conf"
SHIPPED_CONF="${HERE}/../files/pve-boot-gate.conf"
WORK="$(mktemp -d)"
PIDS=""
cleanup() {
  for pid in $PIDS; do
    kill "$pid" 2>/dev/null
  done
  rm -rf "$WORK"
}
trap cleanup EXIT

PASS=0
FAIL=0

if ! command -v timeout >/dev/null 2>&1; then
  mkdir -p "${WORK}/shim"
  cat >"${WORK}/shim/timeout" <<'SHIM'
#!/usr/bin/env bash
shift
exec "$@"
SHIM
  chmod +x "${WORK}/shim/timeout"
  export PATH="${WORK}/shim:${PATH}"
fi

free_port() {
  python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])'
}

listen_after() {
  local delay="$1" port="$2"
  python3 -c '
import socket, sys, time
time.sleep(float(sys.argv[1]))
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", int(sys.argv[2])))
s.listen(16)
time.sleep(60)
' "$delay" "$port" &
  PIDS="${PIDS} $!"
  disown
}

run_gate() {
  local out="${WORK}/out.log" start
  start=$(date +%s)
  if [ "${CLEAN_ENV:-0}" = "1" ]; then
    env -u GATE_HOST -u GATE_PORTS -u GATE_TIMEOUT -u GATE_INTERVAL -u GATE_CONNECT_TIMEOUT \
      "$SCRIPT" "$@" >"$out" 2>&1
  else
    "$SCRIPT" "$@" >"$out" 2>&1
  fi
  RC=$?
  ELAPSED=$(($(date +%s) - start))
  OUT="$(cat "$out")"
}

check() {
  local name="$1" ok="$2"
  if [ "$ok" = "1" ]; then
    PASS=$((PASS + 1))
    printf 'ok   %s\n' "$name"
  else
    FAIL=$((FAIL + 1))
    printf 'FAIL %s\n---\n%s\n---\n' "$name" "$OUT"
  fi
}

has() {
  case "$OUT" in
    *"$1"*) echo 1 ;;
    *) echo 0 ;;
  esac
}

export GATE_CONF="${WORK}/none.conf"
export GATE_HOST=127.0.0.1
export GATE_INTERVAL=1
export GATE_CONNECT_TIMEOUT=2

test_both_up_no_wait() {
  local a b
  a=$(free_port)
  b=$(free_port)
  listen_after 0 "$a"
  listen_after 0 "$b"
  sleep 1
  GATE_PORTS="$a $b" GATE_TIMEOUT=30 run_gate
  check "both up: exit 0" "$([ $RC -eq 0 ] && echo 1 || echo 0)"
  check "both up: no wait" "$([ $ELAPSED -le 1 ] && echo 1 || echo 0)"
  check "both up: logs ready" "$(has 'ready after')"
}

test_nas_down_then_up() {
  local a b
  a=$(free_port)
  b=$(free_port)
  listen_after 0 "$a"
  listen_after 3 "$b"
  sleep 1
  GATE_PORTS="$a $b" GATE_TIMEOUT=30 run_gate
  check "down then up: exit 0" "$([ $RC -eq 0 ] && echo 1 || echo 0)"
  check "down then up: started after the port came up, before the timeout" "$([ $ELAPSED -ge 2 ] && [ $ELAPSED -lt 15 ] && echo 1 || echo 0)"
  check "down then up: wait is logged" "$(has "no answer on 127.0.0.1 port(s) ${b}")"
  check "down then up: logs ready" "$(has 'ready after')"
}

test_never_up_times_out() {
  local a b
  a=$(free_port)
  b=$(free_port)
  listen_after 0 "$a"
  sleep 1
  GATE_PORTS="$a $b" GATE_TIMEOUT=4 run_gate
  check "never up: exit 0 so the guests still start" "$([ $RC -eq 0 ] && echo 1 || echo 0)"
  check "never up: stops waiting at the timeout" "$([ $ELAPSED -ge 4 ] && [ $ELAPSED -le 7 ] && echo 1 || echo 0)"
  check "never up: logs the timeout" "$(has 'timeout after 4s')"
}

test_all_down_times_out() {
  local a b
  a=$(free_port)
  b=$(free_port)
  GATE_PORTS="$a $b" GATE_TIMEOUT=3 run_gate
  check "all down: exit 0" "$([ $RC -eq 0 ] && echo 1 || echo 0)"
  check "all down: logs both ports" "$(has "port(s) ${a} ${b}")"
  check "all down: logs the timeout" "$(has 'starting the guests anyway')"
}

test_dry_run() {
  local a b
  a=$(free_port)
  b=$(free_port)
  listen_after 0 "$a"
  sleep 1
  GATE_PORTS="$a $b" GATE_TIMEOUT=600 run_gate --dry-run
  check "dry run: returns at once with a port down" "$([ $RC -eq 0 ] && [ $ELAPSED -le 3 ] && echo 1 || echo 0)"
  check "dry run: says it would wait" "$(has 'would wait up to 600s')"
  check "dry run: prints the settings" "$(has "host 127.0.0.1, ports ${a} ${b}, timeout 600s")"
}

test_conf_file_and_env_precedence() {
  local a
  a=$(free_port)
  listen_after 0 "$a"
  sleep 1
  printf 'GATE_HOST=127.0.0.1\nGATE_PORTS="%s"\nGATE_TIMEOUT=7\n' "$a" >"${WORK}/gate.conf"
  GATE_CONF="${WORK}/gate.conf" GATE_HOST='' GATE_PORTS='' run_gate --dry-run
  check "conf file: values are read" "$(has "ports ${a}, timeout 7s")"
  GATE_CONF="${WORK}/gate.conf" GATE_HOST='' GATE_PORTS='' GATE_TIMEOUT=9 run_gate --dry-run
  check "conf file: environment wins" "$(has 'timeout 9s')"
}

test_bad_settings_fall_back() {
  GATE_PORTS="abc 99999" GATE_TIMEOUT=-5 GATE_INTERVAL=x run_gate --dry-run
  check "bad settings: exit 0" "$([ $RC -eq 0 ] && echo 1 || echo 0)"
  check "bad settings: default ports" "$(has 'ports 2049 8200')"
  check "bad settings: default timeout" "$(has 'timeout 600s, interval 5s')"
}

test_missing_timeout_command_fails_open() {
  local a
  a=$(free_port)
  GATE_PORTS="$a" GATE_TIMEOUT=600 GATE_TIMEOUT_CMD=no-such-command run_gate
  check "no timeout command: exit 0 without waiting" "$([ $RC -eq 0 ] && [ $ELAPSED -le 1 ] && echo 1 || echo 0)"
  check "no timeout command: says so" "$(has 'starting the guests without waiting')"
}

test_conf_file_without_trailing_newline() {
  local a
  a=$(free_port)
  printf 'GATE_HOST=127.0.0.1\nGATE_TIMEOUT=7\nGATE_PORTS="%s"' "$a" >"${WORK}/nonl.conf"
  GATE_CONF="${WORK}/nonl.conf" GATE_HOST='' GATE_PORTS='' run_gate --dry-run
  check "conf without trailing newline: last line is read" "$(has "ports ${a}, timeout 7s")"
}

test_timeout_above_cap_is_clamped() {
  local a cap
  a=$(free_port)
  cap=$(sed -n 's|^ExecStartPre=-/usr/bin/timeout \([0-9][0-9]*\) .*|\1|p' "$DROPIN")
  GATE_PORTS="$a" GATE_TIMEOUT=5000 run_gate --dry-run
  check "timeout above the cap: clamped to the drop-in's outer timeout" "$(has "timeout ${cap}s")"
  check "timeout above the cap: warns" "$(has 'above')"
  GATE_PORTS="$a" GATE_TIMEOUT=$((cap - 1)) run_gate --dry-run
  check "timeout below the cap: kept" "$(has "timeout $((cap - 1))s")"
}

test_shipped_drop_in() {
  local line
  line=$(grep -c '^ExecStartPre=-/usr/bin/timeout 900 /usr/local/sbin/pve-boot-gate$' "$DROPIN")
  OUT="$(cat "$DROPIN")"
  check "drop-in: one ExecStartPre with the - prefix, timeout 900 and the installed path" "$([ "$line" = "1" ] && echo 1 || echo 0)"
  check "drop-in: is a [Service] section" "$(has '[Service]')"
}

test_shipped_conf_values() {
  CLEAN_ENV=1 GATE_CONF="$SHIPPED_CONF" GATE_TIMEOUT_CMD=false run_gate --dry-run
  check "shipped conf: host" "$(has 'host 192.168.1.254,')"
  check "shipped conf: ports" "$(has 'ports 2049 8200,')"
  check "shipped conf: timeout" "$(has 'timeout 600s,')"
  check "shipped conf: interval" "$(has 'interval 5s,')"
  check "shipped conf: connect timeout" "$(has 'connect timeout 3s')"
}

test_defaults_without_conf() {
  CLEAN_ENV=1 GATE_CONF="${WORK}/absent.conf" GATE_TIMEOUT_CMD=false run_gate --dry-run
  check "defaults: host" "$(has 'host 192.168.1.254,')"
  check "defaults: ports" "$(has 'ports 2049 8200,')"
  check "defaults: timeout" "$(has 'timeout 600s,')"
}

test_pause_never_overshoots_timeout() {
  local a
  a=$(free_port)
  GATE_PORTS="$a" GATE_TIMEOUT=2 GATE_INTERVAL=30 run_gate
  check "pause: exit 0" "$([ $RC -eq 0 ] && echo 1 || echo 0)"
  check "pause: clamped to the time left, not the full interval" "$([ $ELAPSED -le 6 ] && echo 1 || echo 0)"
}

test_probe_runs_under_connect_timeout() {
  local a
  a=$(free_port)
  cat >"${WORK}/recording-timeout" <<'REC'
#!/usr/bin/env bash
printf '%s\n' "$1" >>"$RECORD_FILE"
shift
exec "$@"
REC
  chmod +x "${WORK}/recording-timeout"
  : >"${WORK}/record.log"
  RECORD_FILE="${WORK}/record.log" GATE_TIMEOUT_CMD="${WORK}/recording-timeout" \
    GATE_CONNECT_TIMEOUT=7 GATE_PORTS="$a" GATE_TIMEOUT=1 run_gate
  OUT="$(cat "${WORK}/record.log")"
  check "connect timeout: every probe is wrapped with GATE_CONNECT_TIMEOUT" "$(has '7')"
  check "connect timeout: the wrapper was called at least once" "$([ -s "${WORK}/record.log" ] && echo 1 || echo 0)"
}

test_usage_error() {
  run_gate --bogus
  check "unknown flag: exit 64" "$([ $RC -eq 64 ] && echo 1 || echo 0)"
}

test_both_up_no_wait
test_nas_down_then_up
test_never_up_times_out
test_all_down_times_out
test_dry_run
test_conf_file_and_env_precedence
test_bad_settings_fall_back
test_missing_timeout_command_fails_open
test_conf_file_without_trailing_newline
test_timeout_above_cap_is_clamped
test_shipped_drop_in
test_shipped_conf_values
test_defaults_without_conf
test_pause_never_overshoots_timeout
test_probe_runs_under_connect_timeout
test_usage_error

printf '%d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
