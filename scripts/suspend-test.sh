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
  start=$(date +%s)
  say "cycle $i/$cycles: suspending"
  rtcwake -m no -s "$seconds" > /dev/null
  systemctl suspend --wait
  woke=$(( $(date +%s) - start ))
  for _ in $(seq 1 20); do
    journalctl -k --since "@$start" --no-pager 2> /dev/null | grep -q "PM: suspend exit" && break
    sleep 0.5
  done
  kernel=$(journalctl -k --since "@$start" --no-pager 2> /dev/null || true)
  service=$(journalctl -u llama-mtp --since "@$start" --no-pager 2> /dev/null || true)
  sleep_tool=$(journalctl -u systemd-suspend.service --since "@$start" --no-pager 2> /dev/null || true)
  resumed=$(grep -c "PM: suspend exit" <<< "$kernel" || true)
  stopped=$(grep -c "Stopped llama.cpp" <<< "$service" || true)
  freeze_fails=$(( $(grep -c "freezable tasks failed" <<< "$kernel" || true) + $(grep -c "Failed to freeze unit" <<< "$sleep_tool" || true) ))
  reload=0
  until health; do
    reload=$((reload + 1))
    [ "$reload" -lt 120 ] || break
    sleep 1
  done
  verdict=pass
  [ "$resumed" -ge 1 ] || verdict=FAIL
  [ "$freeze_fails" -eq 0 ] || verdict=FAIL
  health || verdict=FAIL
  [ "$woke" -le $(( seconds * 3 + 30 )) ] || verdict+=/no-rtc-wake
  if [ "$verdict" = pass ]; then
    passed=$((passed + 1))
  fi
  say "cycle $i/$cycles: $verdict | down ${woke}s (alarm ${seconds}s) | stopped before sleep: $stopped | freeze failures $freeze_fails | llama-mtp healthy ${reload}s after resume"
done

say "result: $passed/$cycles cycles passed"
