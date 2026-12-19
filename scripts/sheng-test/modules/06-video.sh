#!/usr/bin/env bash
# Video decode/encode: iris devices present, no iova/iris errors in log.
DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$DIR/lib.sh"
module_init

name="$(sheng_ssh 'cat /sys/class/video4linux/video0/name' 2>/dev/null)"
check_eq "video0 is iris decoder" "$name" "qcom-iris-decoder"
name="$(sheng_ssh 'cat /sys/class/video4linux/video1/name' 2>/dev/null)"
check_eq "video1 is iris encoder" "$name" "qcom-iris-encoder"

kerr="$(sheng_ssh 'journalctl -b -k --no-pager -o cat' 2>/dev/null)"
check_absent "no iris iova errors" "$kerr" "iris: iova"
check_absent "no video decode errors" "$kerr" "vidc:"

module_done
