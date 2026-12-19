#!/usr/bin/env bash
# Power: short power button turns the screen off, DPMS works.
DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$DIR/lib.sh"
module_init

action="$(sheng_ssh 'kreadconfig6 --file powerdevilrc --group AC --group SuspendAndShutdown --key PowerButtonAction' 2>/dev/null)"
check_eq "power button action = TurnOffScreen (64)" "$action" "64"

# kscreen-doctor needs the session's Wayland socket.
sheng_session_kscreen() {
	sheng_ssh "export XDG_RUNTIME_DIR=/run/user/1001; export WAYLAND_DISPLAY=\$(ls /run/user/1001/wayland-[0-9] 2>/dev/null | head -n1 | xargs -r basename); kscreen-doctor $*" 2>/dev/null
}

sheng_session_kscreen --dpms off >/dev/null 2>&1
sleep 1
dpms="$(sheng_ssh 'cat /sys/class/drm/card0-DSI-1/dpms' 2>/dev/null)"
check_eq "dpms off" "$dpms" "Off"
sheng_session_kscreen --dpms on >/dev/null 2>&1
sleep 1
dpms="$(sheng_ssh 'cat /sys/class/drm/card0-DSI-1/dpms' 2>/dev/null)"
check_eq "dpms on" "$dpms" "On"

module_done
