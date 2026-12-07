#!/bin/sh
set -eu

TRIGGER_FILE="${UPS_TRIGGER_FILE:-/run/nut/ups-fast-shutdown.trigger}"

case "${NOTIFYTYPE:-}" in
  ONBATT)
    printf 'onbatt\n' >"$TRIGGER_FILE"
    ;;
  ONLINE)
    rm -f "$TRIGGER_FILE"
    ;;
  *) ;;
esac
