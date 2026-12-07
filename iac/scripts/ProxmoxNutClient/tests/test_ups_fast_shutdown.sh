#!/usr/bin/env bash
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="${HERE}/../files/ups-fast-shutdown.sh"
EVENT="${HERE}/../files/ups-event.sh"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

PASS=0
FAIL=0

make_fakes() {
  local dir="$1"
  mkdir -p "$dir"
  cat >"${dir}/qm" <<'FAKE'
#!/usr/bin/env bash
printf 'qm %s\n' "$*" >>"$FAKE_LOG"
case "$1" in
  list) cat "$FAKE_QM_LIST" ;;
  status) printf 'status: %s\n' "${FAKE_QM_STATUS_AFTER_FAIL:-stopped}" ;;
  shutdown) [ "${FAKE_QM_SHUTDOWN_FAILS:-}" = "$2" ] && exit 1; exit 0 ;;
  stop) exit 0 ;;
esac
FAKE
  cat >"${dir}/upsc" <<'FAKE'
#!/usr/bin/env bash
printf 'upsc %s\n' "$*" >>"$FAKE_LOG"
[ -n "${FAKE_UPS_STATUS_FILE:-}" ] && [ -r "$FAKE_UPS_STATUS_FILE" ] && cat "$FAKE_UPS_STATUS_FILE" && exit 0
printf '%s\n' "${FAKE_UPS_STATUS:-OB DISCHRG}"
FAKE
  cat >"${dir}/systemctl" <<'FAKE'
#!/usr/bin/env bash
printf 'systemctl %s\n' "$*" >>"$FAKE_LOG"
FAKE
  cat >"${dir}/flock" <<'FAKE'
#!/usr/bin/env bash
[ "${FAKE_FLOCK_BUSY:-}" = "1" ] && exit 1
exit 0
FAKE
  cat >"${dir}/timeout" <<'FAKE'
#!/usr/bin/env bash
shift
shift
exec "$@"
FAKE
  chmod +x "${dir}"/*
}

new_case() {
  CASE_DIR="${WORK}/$1"
  make_fakes "${CASE_DIR}/bin"
  export FAKE_LOG="${CASE_DIR}/calls.log"
  export FAKE_QM_LIST="${CASE_DIR}/qm_list.txt"
  : >"$FAKE_LOG"
  cat >"$FAKE_QM_LIST" <<'LIST'
      VMID NAME                 STATUS     MEM(MB)    BOOTDISK(GB) PID
       100 ubuntu-cloud-template stopped    2048          20.00 0
       101 bastion-host-00      running    2048          20.00 1111
       110 kubespray-00         running    2048          20.00 1112
       120 control-plane-00     running    4096          40.00 1113
       121 control-plane-01     running    4096          40.00 1114
       130 k8s-worker-00        running    8192          60.00 1115
       131 k8s-worker-01        running    8192          60.00 1116
LIST
  cat >"${CASE_DIR}/ups.conf" <<'CONF'
DEBOUNCE_SECONDS=2
DEFAULT_VM_TIMEOUT=60
VM_BUDGET_SECONDS=75
VM_TIMEOUTS="bastion-host-*=30 kubespray-*=30 k8s-worker-01=200"
CONF
  export QM_BIN="${CASE_DIR}/bin/qm" UPSC_BIN="${CASE_DIR}/bin/upsc"
  export FLOCK_BIN="${CASE_DIR}/bin/flock" SYSTEMCTL_BIN="${CASE_DIR}/bin/systemctl" TIMEOUT_BIN="${CASE_DIR}/bin/timeout"
  export UPS_FAST_SHUTDOWN_CONFIG="${CASE_DIR}/ups.conf"
  export UPS_TRIGGER_FILE="${CASE_DIR}/trigger" UPS_LOCK_FILE="${CASE_DIR}/lock"
  unset FAKE_FLOCK_BUSY FAKE_UPS_STATUS FAKE_UPS_STATUS_FILE FAKE_QM_SHUTDOWN_FAILS FAKE_QM_STATUS_AFTER_FAIL
}

check() {
  local name="$1" condition="$2"
  if eval "$condition"; then
    PASS=$((PASS + 1))
    printf 'ok   %s\n' "$name"
  else
    FAIL=$((FAIL + 1))
    printf 'FAIL %s\n' "$name"
  fi
}

calls() {
  cat "$FAKE_LOG"
}

new_case dry_run
OUT="$("$SCRIPT" --dry-run 2>&1)"
export OUT
check "dry-run exits 0" "[ -n \"\$OUT\" ]"
check "dry-run never calls shutdown, stop or poweroff" \
  "! grep -Eq '^(qm (shutdown|stop)|systemctl)' \"\$FAKE_LOG\""
check "dry-run lists a shutdown per running VM" \
  "[ \"\$(printf '%s\n' \"\$OUT\" | grep -c 'would run: .*shutdown')\" -eq 6 ]"
check "dry-run skips the stopped template" "! printf '%s' \"\$OUT\" | grep -q 'shutdown 100 '"
check "dry-run says it would poweroff last" "printf '%s' \"\$OUT\" | tail -1 | grep -q 'would then run: .* poweroff'"
check "dry-run does not sleep for the debounce" "printf '%s' \"\$OUT\" | grep -q 'would poll'"

new_case timeouts
OUT="$("$SCRIPT" --dry-run 2>&1)"
export OUT
check "default timeout applies to control planes" \
  "printf '%s' \"\$OUT\" | grep -q 'shutdown 120 --timeout 60 --forceStop 1'"
check "prefix pattern gives the bastion 30s" \
  "printf '%s' \"\$OUT\" | grep -q 'shutdown 101 --timeout 30 --forceStop 1'"
check "exact name override is clamped to the budget" \
  "printf '%s' \"\$OUT\" | grep -q 'shutdown 131 --timeout 75 --forceStop 1'"
check "longest timeouts are listed first" \
  "[ \"\$(printf '%s\n' \"\$OUT\" | grep 'would run' | head -1 | grep -c 'shutdown 131')\" -eq 1 ]"

new_case real_onbatt
"$SCRIPT" --reason onbatt >"${CASE_DIR}/out.txt" 2>&1
RC=$?
check "real run exits 0" "[ $RC -eq 0 ]"
check "every running VM gets exactly one shutdown with forceStop" \
  "[ \"\$(grep -c '^qm shutdown .* --forceStop 1' \"\$FAKE_LOG\")\" -eq 6 ]"
check "never a bare qm stop when shutdown succeeds" "! grep -q '^qm stop' \"\$FAKE_LOG\""
check "the stopped VM is left alone" "! grep -q '^qm shutdown 100 ' \"\$FAKE_LOG\""
check "host poweroff is the last call" "[ \"\$(tail -1 \"\$FAKE_LOG\")\" = 'systemctl poweroff' ]"
check "poweroff happens once" "[ \"\$(grep -c '^systemctl poweroff' \"\$FAKE_LOG\")\" -eq 1 ]"
check "trigger file is cleared" "[ ! -e \"\$UPS_TRIGGER_FILE\" ]"

new_case power_returns
printf 'OL CHRG\n' >"${CASE_DIR}/status"
export FAKE_UPS_STATUS_FILE="${CASE_DIR}/status"
"$SCRIPT" --reason onbatt >"${CASE_DIR}/out.txt" 2>&1
check "power back during the debounce aborts: no shutdown" \
  "! grep -Eq '^(qm shutdown|systemctl)' \"\$FAKE_LOG\""
check "abort is logged" "grep -q 'back online' \"\${CASE_DIR}/out.txt\""

new_case fsd_skips_debounce
export FAKE_UPS_STATUS="OL"
"$SCRIPT" --reason fsd >"${CASE_DIR}/out.txt" 2>&1
check "fsd shuts down even if status reads OL" "grep -q '^systemctl poweroff' \"\$FAKE_LOG\""
check "fsd does not poll the UPS" "! grep -q '^upsc' \"\$FAKE_LOG\""

new_case unreadable_status
printf '#!/usr/bin/env bash\nexit 1\n' >"${CASE_DIR}/bin/upsc"
"$SCRIPT" --reason onbatt >"${CASE_DIR}/out.txt" 2>&1
check "unreadable UPS is treated as still on battery" "grep -q '^systemctl poweroff' \"\$FAKE_LOG\""

new_case shutdown_fails_vm_running
export FAKE_QM_SHUTDOWN_FAILS=120 FAKE_QM_STATUS_AFTER_FAIL=running
"$SCRIPT" --reason fsd >"${CASE_DIR}/out.txt" 2>&1
check "failed shutdown of a running VM falls back to stop after the attempt" \
  "grep -n 'qm shutdown 120 ' \"\$FAKE_LOG\" | head -1 | cut -d: -f1 | { read -r a; [ \"\$a\" -lt \"\$(grep -n 'qm stop 120 ' \"\$FAKE_LOG\" | head -1 | cut -d: -f1)\" ]; }"
check "other VMs are unaffected by one failure" \
  "[ \"\$(grep -c '^qm stop' \"\$FAKE_LOG\")\" -eq 1 ] && grep -q '^systemctl poweroff' \"\$FAKE_LOG\""

new_case lock_held
export FAKE_FLOCK_BUSY=1
"$SCRIPT" --reason fsd >"${CASE_DIR}/out.txt" 2>&1
check "a second run while one holds the lock does nothing" \
  "! grep -Eq '^(qm shutdown|systemctl)' \"\$FAKE_LOG\""

new_case bad_args
"$SCRIPT" --reason nonsense >/dev/null 2>&1
RC=$?
check "unknown reason is refused with 64" "[ $RC -eq 64 ]"
"$SCRIPT" --bogus >/dev/null 2>&1
RC=$?
check "unknown flag is refused with 64" "[ $RC -eq 64 ]"
printf 'DEBOUNCE_SECONDS=abc\n' >"${CASE_DIR}/ups.conf"
"$SCRIPT" --dry-run >/dev/null 2>&1
RC=$?
check "non numeric setting is refused with 78" "[ $RC -eq 78 ]"

new_case event
export UPS_TRIGGER_FILE="${CASE_DIR}/trigger"
NOTIFYTYPE=ONBATT "$EVENT"
check "ONBATT creates the trigger" "[ -e \"\$UPS_TRIGGER_FILE\" ]"
NOTIFYTYPE=ONLINE "$EVENT"
check "ONLINE removes the trigger" "[ ! -e \"\$UPS_TRIGGER_FILE\" ]"
NOTIFYTYPE=COMMBAD "$EVENT"
check "other events leave no trigger" "[ ! -e \"\$UPS_TRIGGER_FILE\" ]"

printf '\n%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
