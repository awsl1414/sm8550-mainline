#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-only
# Input: touchscreen, pens, keyboard, touchpad and clickpad buttonpad property.

# shellcheck disable=SC2034
MOD_ID="07-input"
# shellcheck disable=SC2034
MOD_DESC="Input: touchscreen, pens, keyboard, touchpad buttonpad property"
# shellcheck disable=SC2034
MOD_TAGS="readonly,smoke,full"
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

devs="$(sheng_exec 'cat /proc/bus/input/devices' 2>/dev/null || true)"
for name in \
	"NVTCapacitiveTouchScreen" \
	"NVTCapacitivePenM80p" \
	"NVTCapacitivePenP81c" \
	"Xiaomi Keyboard" \
	"Xiaomi Touchpad" \
	"Xiaomi Focus Pen"; do
	# The Bluetooth pen is only enumerated while paired and connected.
	if [ "$name" = "Xiaomi Focus Pen" ] && ! printf '%s\n' "$devs" | grep -Fq 'Name="Xiaomi Focus Pen"'; then
		skip "input device: $name" "Bluetooth pen not connected"
		continue
	fi
	check_contains_fixed "input device: $name" "$devs" "Name=\"$name\""
done

# Touchpad must expose INPUT_PROP_BUTTONPAD (bit 2 => mask 0x4) so libinput
# does not fall back to its "missing right button" heuristic.
tp_props="$(sheng_exec '
for d in /sys/class/input/input*/name; do
	[ -r "$d" ] || continue
	if [ "$(cat "$d")" = "Xiaomi Touchpad" ]; then
		cat "$(dirname "$d")/properties"
		break
	fi
done
' 2>/dev/null | tr -d '[:space:]' || true)"

if [ -z "$tp_props" ]; then
	fail "touchpad buttonpad property" "Xiaomi Touchpad properties not found"
elif [[ "$tp_props" =~ ^[0-9a-fA-F]+$ ]]; then
	# INPUT_PROP_BUTTONPAD is bit 2 (0x4); typical clickpad value is 0x5.
	if (( (16#${tp_props} & 0x4) != 0 )); then
		pass "touchpad is a buttonpad (INPUT_PROP_BUTTONPAD)" "properties=0x${tp_props}"
	else
		fail "touchpad is a buttonpad (INPUT_PROP_BUTTONPAD)" "properties=0x${tp_props} missing bit 0x4"
	fi
else
	fail "touchpad buttonpad property" "unexpected properties value '${tp_props}'"
fi

kwin_warn="$(sheng_exec 'journalctl -b --no-pager -o cat 2>/dev/null | grep -Fc "missing right button" || true' 2>/dev/null || true)"
check_eq "no libinput missing-right-button warning" "${kwin_warn:-0}" "0"

module_done
