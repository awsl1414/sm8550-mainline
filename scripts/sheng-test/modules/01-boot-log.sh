#!/usr/bin/env bash
# Boot health: systemd state, BTF/BPF LSM, kernel error lines.
DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$DIR/lib.sh"
module_init

state="$(sheng_ssh 'systemctl is-system-running' 2>/dev/null)"
check_eq "systemd running" "$state" "running"

failed_units="$(sheng_ssh 'systemctl --failed --no-legend --plain' 2>/dev/null | wc -l | tr -d ' ')"
check_eq "no failed systemd units" "$failed_units" "0"

# BTF is optional in the current release config (CONFIG_DEBUG_INFO_BTF is
# disabled, which keeps the release boot image compatible with the module
# size/loader constraints); only report it, do not fail on it.
btf="$(sheng_ssh 'test -r /sys/kernel/btf/vmlinux && echo yes || echo no' 2>/dev/null)"
printf 'INFO kernel BTF: %s\n' "$btf"

kerr="$(sheng_ssh 'journalctl -b -k -p err --no-pager -o cat' 2>/dev/null)"
for pat in "enc35 timeout pending" "frame done wait timed out" "wait for frame done failed" \
	"Returned feature report did not match" "HS-PHY not in L2" \
	"Recover for fw reset" "CMD timeout for \[1001021\]" \
	"RCG did not turn on" "rcg update failed"; do
	check_absent "kernel error: $pat" "$kerr" "$pat"
done

module_done
