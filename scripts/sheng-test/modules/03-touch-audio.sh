#!/usr/bin/env bash
# Touch (THP), audio card and PipeWire state.
DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$DIR/lib.sh"
module_init

thp="$(sheng_ssh 'systemctl is-active xiaomi-sheng-thp.service' 2>/dev/null)"
check_eq "THP service active" "$thp" "active"

status="$(sheng_sudo 'cat /proc/nvt_thp_status' 2>/dev/null)"
check_contains "THP latest frame valid" "$status" "latest_valid: 1"
check_contains "THP no read errors" "$status" "read_errors: 0"

card="$(sheng_ssh 'grep -c "^ 0 \\[" /proc/asound/cards' 2>/dev/null)"
check_eq "ALSA card0 present" "$card" "1"

sink="$(sheng_ssh 'wpctl status 2>/dev/null | grep -c "Speaker playback"' 2>/dev/null)"
check_eq "PipeWire speaker sink" "$sink" "1"

kerr="$(sheng_ssh 'journalctl -b -k --no-pager -o cat' 2>/dev/null)"
check_absent "no q6apm CMD timeout" "$kerr" "CMD timeout for [1001021]"

module_done
