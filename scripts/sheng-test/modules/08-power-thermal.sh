#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-only
# Power and thermal: ADC5 Gen3 IIO, thermal zones, battery/charging sysfs,
# power button action, and dynamic Wayland/DSI DPMS off/on toggle.

# shellcheck disable=SC2034
MOD_ID="08-power-thermal"
# shellcheck disable=SC2034
MOD_DESC="Power & thermal: ADC5 Gen3, thermal zones, battery, power button, DPMS"
# shellcheck disable=SC2034
MOD_TAGS="smoke,full,exclusive"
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

# 1. ADC5 Gen3 IIO device check
iio_names="$(sheng_exec 'for d in /sys/bus/iio/devices/iio:device*/name; do [ -r "$d" ] || continue; printf "%s\t%s\n" "$(basename "$(dirname "$d")")" "$(cat "$d")"; done' 2>/dev/null || true)"
check_matches_ere "ADC5 Gen3 IIO device present" "$iio_names" 'adc5-gen3|pmk8550.*adc|spmi-adc5'

# 2. Thermal zones enumeration and validity
tz_dump="$(sheng_exec 'for z in /sys/class/thermal/thermal_zone*; do [ -d "$z" ] || continue; printf "%s\t%s\t%s\n" "$(basename "$z")" "$(cat "$z/type" 2>/dev/null || echo ?)" "$(cat "$z/temp" 2>/dev/null || echo ?)"; done' 2>/dev/null || true)"
if [ -n "$tz_dump" ]; then
	tz_count="$(printf '%s\n' "$tz_dump" | wc -l | tr -d '[:space:]')"
else
	tz_count=0
fi
check_ge "thermal zones registered" "$tz_count" 10 "$tz_dump"
check_matches_ere "wlan-thermal zone present" "$tz_dump" 'wlan-thermal'

bad_tz="$(printf '%s\n' "$tz_dump" | awk -F'\t' '
	NF >= 3 {
		t = $3
		if (t !~ /^-?[0-9]+$/ || t < -40000 || t > 130000) {
			print $1 "(" $2 ")=" t
		}
	}
')"
if [ -n "$bad_tz" ]; then
	warn "thermal zone readings in range" "some zones unreadable or out of range" "$bad_tz"
else
	pass "thermal zone readings in range" "${tz_count} zones valid"
fi

# 3. Battery and charging limit sysfs (read-only)
bat_info="$(sheng_exec '
for p in /sys/class/power_supply/*; do
	[ -d "$p" ] || continue
	[ -r "$p/type" ] || continue
	[ "$(cat "$p/type")" = "Battery" ] || continue
	echo "NAME=$(basename "$p")"
	[ -r "$p/status" ] && echo "STATUS=$(cat "$p/status")"
	[ -r "$p/capacity" ] && echo "CAPACITY=$(cat "$p/capacity")"
	for f in charge_control_end_threshold charge_control_limit; do
		[ -r "$p/$f" ] && echo "CHARGE_LIMIT_${f}=$(cat "$p/$f")"
	done
	break
done
' 2>/dev/null || true)"
bat_name="$(printf '%s\n' "$bat_info" | sed -n 's/^NAME=//p' | head -n1)"
if [ -z "$bat_name" ]; then
	fail "battery power_supply present" "no Battery power_supply device found"
else
	pass "battery power_supply present" "$bat_name"
	bat_cap="$(printf '%s\n' "$bat_info" | sed -n 's/^CAPACITY=//p' | head -n1)"
	if [ -n "$bat_cap" ]; then
		check_range "battery capacity readable" "$bat_cap" 0 100 "$bat_info"
	else
		skip "battery capacity readable" "capacity attribute absent"
	fi
	if printf '%s\n' "$bat_info" | grep -q '^CHARGE_LIMIT_'; then
		pass "charge control limit sysfs readable" "$(printf '%s\n' "$bat_info" | grep '^CHARGE_LIMIT_' | tr '\n' ' ')"
	else
		skip "charge control limit sysfs readable" "not exposed on this battery driver"
	fi
fi

# 4. Short power button action config (KDE PowerDevil)
action="$(sheng_exec 'command -v kreadconfig6 >/dev/null 2>&1 && kreadconfig6 --file powerdevilrc --group AC --group SuspendAndShutdown --key PowerButtonAction || echo __NO_KREADCONFIG__' 2>/dev/null || true)"
if [ "$action" = "__NO_KREADCONFIG__" ]; then
	skip "power button action = TurnOffScreen (64)" "kreadconfig6 not installed"
else
	check_eq "power button action = TurnOffScreen (64)" "$action" "64"
fi

# 5. DPMS off/on using dynamic Wayland session and dynamic DSI connector.
if sheng_profile_is "readonly"; then
	skip "DPMS off/on toggle" "skipped in readonly profile"
	module_done
fi

dsi_path="$(sheng_exec 'for c in /sys/class/drm/card*-DSI-*; do [ -d "$c" ] || continue; echo "$c"; break; done' 2>/dev/null || true)"
if [ -z "$dsi_path" ]; then
	fail "DPMS off/on toggle" "no /sys/class/drm/card*-DSI-* connector found"
	module_done
fi

has_kscreen="$(sheng_exec_session 'command -v kscreen-doctor >/dev/null 2>&1 && [ -n "${WAYLAND_DISPLAY:-}" ] && echo yes || echo no' 2>/dev/null || true)"
if [ "$has_kscreen" != "yes" ]; then
	skip "DPMS off/on toggle" "kscreen-doctor or Wayland session unavailable"
	module_done
fi

_dpms_restore() {
	sheng_exec_session 'kscreen-doctor --dpms on' >/dev/null 2>&1 || true
}
trap _dpms_restore EXIT

sheng_exec_session 'kscreen-doctor --dpms off' >/dev/null 2>&1 || true
sleep 1
dpms_off="$(sheng_exec "cat $(sheng_sh_quote "${dsi_path}/dpms")" 2>/dev/null || true)"
check_eq "dpms off" "$dpms_off" "Off"

sheng_exec_session 'kscreen-doctor --dpms on' >/dev/null 2>&1 || true
sleep 1
dpms_on="$(sheng_exec "cat $(sheng_sh_quote "${dsi_path}/dpms")" 2>/dev/null || true)"
check_eq "dpms on" "$dpms_on" "On"
trap - EXIT

module_done
