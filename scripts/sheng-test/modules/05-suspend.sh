#!/usr/bin/env bash
# Suspend: s2idle is the default, RTC-woken cycle actually sleeps.
DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$DIR/lib.sh"
module_init

mem="$(sheng_ssh 'cat /sys/power/mem_sleep' 2>/dev/null)"
check_contains "s2idle selected by default" "$mem" "[s2idle]"

before="$(sheng_sudo 'cat /sys/power/suspend_stats/success' 2>/dev/null | tr -d ' ')"
out="$(sheng_sudo '
echo 0 > /sys/class/rtc/rtc0/wakealarm
echo +4 > /sys/class/rtc/rtc0/wakealarm
t0=$(date +%s)
echo mem > /sys/power/state
t1=$(date +%s)
echo "elapsed=$((t1 - t0))"
' 2>/dev/null)"
after="$(sheng_sudo 'cat /sys/power/suspend_stats/success' 2>/dev/null | tr -d ' ')"
# The wake alarm resolution is 1 s and s2idle entry/exit adds ~2 s, so the
# wall-clock elapsed time is between 4 and 8 s when the cycle actually slept.
elapsed="$(printf '%s\n' "$out" | sed -n 's/^elapsed=//p' | tail -n1)"
if [ -n "$elapsed" ] && [ "$elapsed" -ge 4 ] && [ "$elapsed" -le 9 ]; then
	pass "s2idle slept until RTC (elapsed=${elapsed}s)"
else
	fail "s2idle slept until RTC" "elapsed='${elapsed:-?}'"
fi
check_eq "suspend_stats success incremented" "$after" "$((before + 1))"

kerr="$(sheng_ssh 'journalctl -b -k --no-pager -o cat | tail -n 200' 2>/dev/null)"
check_absent "no HS-PHY L2 error after resume" "$kerr" "HS-PHY not in L2"

module_done
