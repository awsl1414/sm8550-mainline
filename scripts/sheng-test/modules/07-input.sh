#!/usr/bin/env bash
# Input: touchscreen, pens, keyboard, touchpad and touchpad clickpad state.
DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$DIR/lib.sh"
module_init

devs="$(sheng_ssh 'cat /proc/bus/input/devices' 2>/dev/null)"
for name in "NVTCapacitiveTouchScreen" "NVTCapacitivePenM80p" "NVTCapacitivePenP81c" \
	"Xiaomi Keyboard" "Xiaomi Touchpad" "Xiaomi Focus Pen"; do
	# The Bluetooth pen only exists while the pen is paired/connected.
	if [ "$name" = "Xiaomi Focus Pen" ] && ! printf '%s' "$devs" | grep -q 'Name="Xiaomi Focus Pen"'; then
		continue
	fi
	check_contains "input device: $name" "$devs" "Name=\"$name\""
done

# Touchpad must expose BTN_LEFT and be a clickpad (INPUT_PROP_BUTTONPAD) so
# libinput does not fall back to its "missing right button" heuristic.
tp_props="$(sheng_ssh 'for d in /sys/class/input/input*/name; do if [ "$(cat $d)" = "Xiaomi Touchpad" ]; then cat $(dirname $d)/properties; fi; done' 2>/dev/null | tr -d ' ')"
check_contains "touchpad is a buttonpad (INPUT_PROP_POINTER|BUTTONPAD)" "$tp_props" "5"

kwin_log="$(sheng_ssh 'journalctl -b --no-pager -o cat | grep -c "missing right button"' 2>/dev/null)"
check_eq "no libinput missing-right-button warning" "$kwin_log" "0"

module_done
