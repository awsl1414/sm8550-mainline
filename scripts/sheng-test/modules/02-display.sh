#!/usr/bin/env bash
# Display: DRM state, KWin running, no DPU modeset errors.
DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$DIR/lib.sh"
module_init

status="$(sheng_ssh 'cat /sys/class/drm/card0-DSI-1/status' 2>/dev/null)"
check_eq "DSI panel connected" "$status" "connected"

mode="$(sheng_ssh 'head -n1 /sys/class/drm/card0-DSI-1/modes' 2>/dev/null)"
check_eq "DSI mode" "$mode" "3048x2032"

kwin="$(sheng_ssh 'systemctl --user is-active plasma-kwin_wayland.service' 2>/dev/null)"
check_eq "KWin active" "$kwin" "active"

# Gamma/CTM updates from the compositor must not trigger a full modeset.
ms="$(sheng_ssh 'journalctl -b -k --no-pager -o cat | grep -c "dpu_crtc_disable"' 2>/dev/null)"
check_eq "no DPU CRTC disable during boot" "$ms" "0"

module_done
