#!/usr/bin/env bash
set -euo pipefail

cycles=${1:-10}
seconds=${2:-20}
log=${SUSPEND_TEST_LOG:-/var/tmp/suspend-test.log}

health() {
  curl -sf -m 2 http://127.0.0.1:1234/health > /dev/null 2>&1
}

say() {
  echo "$*" | tee -a "$log"
}

since() {
  journalctl --after-cursor "$cursor" --no-pager -o json "$@" 2> /dev/null || true
}

count() {
  local pattern=$1
  shift
  since "$@" | grep -c -- "$pattern" || true
}

stamp() {
  { since -k || true; } | { grep "\"MESSAGE\":\"$1" || true; } | { grep -o '"__REALTIME_TIMESTAMP":"[0-9]*"' || true; } | cut -d '"' -f4 | sed -n "${2:-1}p"
}

hook=$(sed -n 's/^ExecStart=//p' /run/current-system/etc/systemd/system/sleep-actions.service | tr -d ' ')
if ! grep -q llama-mtp "$hook"; then
  say "aborting: the running system's pre-sleep hook does not stop llama-mtp (rebuild first)"
  exit 1
fi

passed=0
say "suspend test: $cycles cycles, RTC wake after ${seconds}s, llama-mtp=$(systemctl is-active llama-mtp.service)"

for i in $(seq 1 "$cycles"); do
  until health; do
    say "cycle $i/$cycles: waiting for llama-mtp"
    sleep 5
  done
  cursor=$(journalctl -n 1 --no-pager -o json | grep -o '"__CURSOR":"[^"]*"' | cut -d '"' -f4)
  [ -n "$cursor" ] || {
    say "aborting: could not read the journal cursor"
    exit 1
  }
  say "cycle $i/$cycles: suspending"
  rtcwake -m no -s "$seconds" > /dev/null
  systemctl suspend
  for _ in $(seq 1 600); do
    since -k | grep -q '"MESSAGE":"PM: suspend exit' && break
    sleep 0.5
  done
  entry=$(stamp "PM: suspend entry")
  exit_at=$(stamp "PM: suspend exit" '$')
  slept=$(( $(( ${exit_at:-0} - ${entry:-0} )) / 1000000 ))
  resumed=$(count "PM: suspend exit" -k)
  stopped=$(count "Stopped llama.cpp" -u llama-mtp)
  freeze_fails=$(( $(count "freezable tasks failed" -k) + $(count "Failed to freeze unit" -u systemd-suspend.service) ))
  reload=0
  until since -u llama-mtp | grep -q 'listening on'; do
    reload=$((reload + 1))
    [ "$reload" -lt 120 ] || break
    sleep 1
  done
  health || reload=120
  verdict=pass
  [ "$resumed" -ge 1 ] || verdict=FAIL
  [ "$freeze_fails" -eq 0 ] || verdict=FAIL
  health || verdict=FAIL
  [ "$slept" -le $(( seconds * 3 + 30 )) ] || verdict+=/long-sleep
  if [ "$verdict" = pass ]; then
    passed=$((passed + 1))
  fi
  say "cycle $i/$cycles: $verdict | asleep ${slept}s (alarm ${seconds}s) | stopped before sleep: $stopped | freeze failures $freeze_fails | llama-mtp listening ${reload}s after resume"
done

say "result: $passed/$cycles cycles passed"
