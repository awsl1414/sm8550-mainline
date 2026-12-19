#!/usr/bin/env bash
# Boot health: systemd state, BTF/BPF LSM, kernel and user-space error lines.
DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$DIR/lib.sh"
module_init

state="$(sheng_ssh 'systemctl is-system-running' 2>/dev/null)"
check_eq "systemd running" "$state" "running"

failed_units="$(sheng_ssh 'systemctl --failed --no-legend --plain' 2>/dev/null | wc -l | tr -d ' ')"
check_eq "no failed systemd units" "$failed_units" "0"

btf="$(sheng_ssh 'test -r /sys/kernel/btf/vmlinux && echo yes || echo no' 2>/dev/null)"
check_eq "kernel BTF present" "$btf" "yes"
bpf_lsm="$(sheng_ssh 'journalctl -b --no-pager -o cat | grep -c "bpf-restrict-fs: LSM BPF program attached"' 2>/dev/null)"
check_eq "bpf-restrict-fs LSM attached" "$bpf_lsm" "1"

kerr="$(sheng_ssh 'journalctl -b -k -p err --no-pager -o cat' 2>/dev/null)"
for pat in "enc35 timeout pending" "frame done wait timed out" "wait for frame done failed" \
	"Returned feature report did not match" "HS-PHY not in L2" \
	"Recover for fw reset" "CMD timeout for \[1001021\]" \
	"RCG did not turn on" "rcg update failed" \
	"SPI transfer timed out" "i2c-qcom-cci.*timeout"; do
	check_absent "kernel error: $pat" "$kerr" "$pat"
done

# wpa_supplicant logs a harmless "multicast RX registrations are not
# supported" notice on each interface; it is the only accepted user-space
# error line.
uerr="$(sheng_ssh 'journalctl -b -p err --no-pager -o cat | grep -v "multicast RX registrations are not supported"' 2>/dev/null)"
check_eq "no unexpected user-space errors" "$uerr" ""
check_eq "adsprpcd-sensorspd masked" "$(sheng_ssh 'systemctl is-enabled adsprpcd-sensorspd.service' 2>/dev/null)" "masked"
# iio-sensor-proxy exits cleanly on boards without an IIO sensor driver
# ("No sensors or missing kernel drivers"); only its failure matters.
check_absent "iio-sensor-proxy not failed" "$(sheng_ssh 'systemctl is-failed iio-sensor-proxy.service' 2>/dev/null)" "failed"
check_contains "ddcutil excludes camera CCI buses" "$(sheng_ssh 'cat /etc/xdg/ddcutil/ddcutilrc' 2>/dev/null)" "--ignore-bus 6"
check_contains "logan in i2c group" "$(sheng_ssh 'id -nG logan' 2>/dev/null)" "i2c"

module_done
