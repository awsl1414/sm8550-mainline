#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-only
# Boot health: systemd state, BTF/BPF LSM, kernel err+warn logs, user-space errors.

# shellcheck disable=SC2034
MOD_ID="01-boot-log"
# shellcheck disable=SC2034
MOD_DESC="Boot health: systemd, BTF/BPF LSM, kernel err+warn logs, user-space errors"
# shellcheck disable=SC2034
MOD_TAGS="readonly,smoke,full"
# shellcheck disable=SC2034
MOD_ISSUES="3,4,5,9"

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../lib/core.sh
source "$DIR/lib/core.sh"
# shellcheck source=../lib/transport.sh
source "$DIR/lib/transport.sh"
# shellcheck source=../lib/diag.sh
source "$DIR/lib/diag.sh"

module_init

state="$(sheng_exec 'systemctl is-system-running' 2>/dev/null || true)"
failed_list="$(sheng_exec 'systemctl --failed --no-legend --plain' 2>/dev/null || true)"
check_eq "systemd running" "$state" "running" "$failed_list"

if [ -n "$failed_list" ]; then
	failed_units="$(printf '%s\n' "$failed_list" | grep -c '[^[:space:]]' || true)"
else
	failed_units=0
fi
check_eq "no failed systemd units" "$failed_units" "0" "$failed_list"

btf="$(sheng_exec 'test -r /sys/kernel/btf/vmlinux && echo yes || echo no' 2>/dev/null || true)"
check_eq "kernel BTF present" "$btf" "yes"

bpf_lsm="$(sheng_exec 'journalctl -b --no-pager -o cat 2>/dev/null | grep -Fc "bpf-restrict-fs: LSM BPF program attached" || true' 2>/dev/null || true)"
bpf_lsm="${bpf_lsm:-0}"
check_ge "bpf-restrict-fs LSM attached" "$bpf_lsm" 1

# Capture BOTH err and warning priorities so WARN() messages such as
# clk-rcg2 "rcg didn't update its configuration." are not missed.
klog="$(sheng_exec 'journalctl -b -k -p warning --no-pager -o cat' 2>/dev/null || true)"

for pat in \
	'enc[0-9]+ timeout pending' \
	'frame done wait timed out' \
	'wait for frame done failed' \
	"rcg didn't update its configuration" \
	'RCG did not turn on' \
	'CMD timeout for \[1001021\]' \
	'Impedance detect ramp error' \
	'Recover for fw reset' \
	'nvt_check_fw_reset_state.*(error|failed)' \
	'SPI transfer timed out' \
	'i2c-qcom-cci.*timeout|CCI (halt|reset) timeout|master [0-9]+ queue [0-9]+ timeout' \
	'Returned feature report did not match' \
	'HS-PHY not in L2' \
	'Timeout waiting for L2 entry' \
	'phy initialization timed-out' \
	'already disabled|already unprepared' \
	'WARNING: .* at ' \
	'Read of boolean property .* with a value' \
	'iommu-map has 1-cell entries'; do
	check_absent_ere "kernel log: $pat" "$klog" "$pat"
done

# Configurable allowlist (ERE) for known-harmless user-space error lines.
uerr_allow="${SHENG_UERR_ALLOWLIST:-multicast RX registrations are not supported}"
uerr_raw="$(sheng_exec 'journalctl -b -p err --no-pager -o cat' 2>/dev/null || true)"
if [ -n "$uerr_allow" ] && [ -n "$uerr_raw" ]; then
	uerr="$(printf '%s\n' "$uerr_raw" | grep -Ev "$uerr_allow" || true)"
else
	uerr="$uerr_raw"
fi
check_eq "no unexpected user-space errors" "$uerr" "" "$uerr"

# Device-side environment checks (derived dynamically from the active user,
# never hardcoded to a personal username).
adsprpcd_state="$(sheng_exec 'out="$(systemctl is-enabled adsprpcd-sensorspd.service 2>/dev/null || true)"; if [ -n "$out" ]; then printf "%s\n" "$out"; else echo missing; fi' 2>/dev/null || true)"
if [ "$adsprpcd_state" = "missing" ] || [ "$adsprpcd_state" = "not-found" ]; then
	skip "adsprpcd-sensorspd masked" "unit not installed"
else
	check_eq "adsprpcd-sensorspd masked" "$adsprpcd_state" "masked"
fi

# iio-sensor-proxy may exit cleanly on boards without an IIO sensor driver.
iio_failed="$(sheng_exec 'systemctl is-failed iio-sensor-proxy.service 2>/dev/null || true' 2>/dev/null || true)"
check_absent_fixed "iio-sensor-proxy not failed" "$iio_failed" "failed"

ddcutilrc="$(sheng_exec 'test -r /etc/xdg/ddcutil/ddcutilrc && cat /etc/xdg/ddcutil/ddcutilrc || echo __MISSING__' 2>/dev/null || true)"
if [ "$ddcutilrc" = "__MISSING__" ]; then
	skip "ddcutil excludes camera CCI buses" "/etc/xdg/ddcutil/ddcutilrc not present"
else
	check_contains_fixed "ddcutil excludes camera CCI buses" "$ddcutilrc" "--ignore-bus 6"
fi

dev_user="${SHENG_DEVICE_USER:-}"
if [ -z "$dev_user" ]; then
	dev_user="$(sheng_exec 'id -un' 2>/dev/null || true)"
fi
if [ -n "$dev_user" ]; then
	groups_out="$(sheng_exec "id -nG $(sheng_sh_quote "$dev_user")" 2>/dev/null || true)"
	check_matches_ere "user ${dev_user} in i2c group" "$groups_out" '(^|[[:space:]])i2c([[:space:]]|$)'
else
	skip "user in i2c group" "could not determine remote user"
fi

module_done
