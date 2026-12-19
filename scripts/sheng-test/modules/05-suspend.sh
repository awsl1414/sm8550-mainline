#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-only
# Suspend: verify s2idle default and run configurable RTC-woken sleep cycles
# with cursor-based incremental kernel log checks and wakeup diagnostics.

# shellcheck disable=SC2034
MOD_ID="05-suspend"
# shellcheck disable=SC2034
MOD_DESC="Suspend: s2idle default, configurable RTC sleep cycles, resume log check"
# shellcheck disable=SC2034
MOD_TAGS="full,stress,destructive,exclusive"
# shellcheck disable=SC2034
MOD_ISSUES="9"

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../lib/core.sh
source "$DIR/lib/core.sh"
# shellcheck source=../lib/transport.sh
source "$DIR/lib/transport.sh"
# shellcheck source=../lib/diag.sh
source "$DIR/lib/diag.sh"

module_init

mem="$(sheng_exec 'cat /sys/power/mem_sleep' 2>/dev/null || true)"
check_contains_fixed "s2idle selected by default" "$mem" "[s2idle]"

if [ -n "${SHENG_SUSPEND_CYCLES:-}" ]; then
	cycles="$SHENG_SUSPEND_CYCLES"
elif sheng_profile_is "stress"; then
	cycles=3
else
	cycles=1
fi
sleep_s="${SHENG_SUSPEND_SECONDS:-4}"
case "$cycles" in
	''|*[!0-9]*|0)
		fail "suspend cycles valid" "SHENG_SUSPEND_CYCLES must be a positive integer (got '${cycles}')"
		module_done
		;;
esac
case "$sleep_s" in
	''|*[!0-9]*|0)
		fail "suspend duration valid" "SHENG_SUSPEND_SECONDS must be a positive integer (got '${sleep_s}')"
		module_done
		;;
esac
max_elapsed=$((sleep_s + 6))

for cycle in $(seq 1 "$cycles"); do
	before_ok="$(sheng_sudo 'cat /sys/power/suspend_stats/success' 2>/dev/null | tr -d '[:space:]' || true)"
	before_fail="$(sheng_sudo 'cat /sys/power/suspend_stats/fail' 2>/dev/null | tr -d '[:space:]' || true)"
	cursor="$(sheng_exec 'journalctl -b -k --show-cursor -n 0 --no-pager 2>/dev/null | sed -n "s/^-- cursor: //p"' 2>/dev/null || true)"

	out="$(sheng_sudo "
set -e
echo 0 > /sys/class/rtc/rtc0/wakealarm
echo +${sleep_s} > /sys/class/rtc/rtc0/wakealarm
t0=\$(date +%s)
echo mem > /sys/power/state
t1=\$(date +%s)
echo elapsed=\$((t1 - t0))
" 2>/dev/null || true)"

	after_ok="$(sheng_sudo 'cat /sys/power/suspend_stats/success' 2>/dev/null | tr -d '[:space:]' || true)"
	after_fail="$(sheng_sudo 'cat /sys/power/suspend_stats/fail' 2>/dev/null | tr -d '[:space:]' || true)"
	elapsed="$(printf '%s\n' "$out" | sed -n 's/^elapsed=//p' | tail -n1)"

	wake_diag=""
	if [ -z "$elapsed" ] || [ "${after_ok:-0}" != "$(( ${before_ok:-0} + 1 ))" ] || [ "${after_fail:-0}" != "${before_fail:-0}" ]; then
		wake_diag="$(sheng_sudo '
for f in /sys/power/suspend_stats/*; do
	[ -r "$f" ] && printf "%s: %s\n" "$(basename "$f")" "$(tr "\n" " " < "$f")"
done
echo "--- last_wakeup_sources ---"
if [ -r /sys/kernel/debug/wakeup_sources ]; then
	awk "NR==1 || \$2 > 0 {print}" /sys/kernel/debug/wakeup_sources | head -n 20
fi
' 2>/dev/null || true)"
	fi

	check_range "cycle ${cycle}/${cycles} s2idle elapsed (s)" "${elapsed:-?}" "$sleep_s" "$max_elapsed" "$wake_diag"
	if [ -n "$before_ok" ] && [ -n "$after_ok" ]; then
		check_eq "cycle ${cycle}/${cycles} suspend_stats success incremented" "$after_ok" "$((before_ok + 1))" "$wake_diag"
	else
		fail "cycle ${cycle}/${cycles} suspend_stats success incremented" "could not read suspend_stats/success" "$wake_diag"
	fi
	if [ -n "$before_fail" ] && [ -n "$after_fail" ]; then
		check_eq "cycle ${cycle}/${cycles} suspend_stats fail unchanged" "$after_fail" "$before_fail" "$wake_diag"
	else
		fail "cycle ${cycle}/${cycles} suspend_stats fail unchanged" "could not read suspend_stats/fail" "$wake_diag"
	fi

	if [ -n "$cursor" ]; then
		kdelta="$(sheng_exec "journalctl -b -k --after-cursor=$(sheng_sh_quote "$cursor") --no-pager -o cat" 2>/dev/null || true)"
	else
		warn "cycle ${cycle}/${cycles} journal cursor" "unavailable, falling back to last 200 kernel lines"
		kdelta="$(sheng_exec 'journalctl -b -k --no-pager -o cat | tail -n 200' 2>/dev/null || true)"
	fi

	check_absent_ere "cycle ${cycle}/${cycles} no HS-PHY L2 error" "$kdelta" "HS-PHY not in L2"
	check_absent_ere "cycle ${cycle}/${cycles} no touch fw reset" "$kdelta" "Recover for fw reset"
	check_absent_ere "cycle ${cycle}/${cycles} no wcd938x error" "$kdelta" "wcd938x.*(error|fail|ramp error)"
	check_absent_ere "cycle ${cycle}/${cycles} no USB PHY init timeout" "$kdelta" "phy initialization timed-out"
	check_absent_ere "cycle ${cycle}/${cycles} no clk double disable" "$kdelta" "already disabled|already unprepared"
	check_absent_ere "cycle ${cycle}/${cycles} no kernel WARNING" "$kdelta" "WARNING: .* at "
done

module_done
