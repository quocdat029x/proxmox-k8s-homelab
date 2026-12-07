#!/usr/bin/env bash
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="${HERE}/../files/pve-boot-gate.sh"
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
  "$SCRIPT" "$@" >"$out" 2>&1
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
  check "both up: logs ready" "$(has 'ready after 0s')"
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
test_usage_error

printf '%d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
