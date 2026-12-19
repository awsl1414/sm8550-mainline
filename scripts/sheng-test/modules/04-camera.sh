#!/usr/bin/env bash
# Cameras: libcamera enumeration, no raw camss v4l2 devices in GStreamer,
# sensor rotation/flip controls, one-frame capture from both cameras.
DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$DIR/lib.sh"
module_init

cams="$(sheng_ssh 'cam -l 2>/dev/null | grep -c "Internal .* camera"' 2>/dev/null)"
check_eq "libcamera enumerates 3 cameras" "$cams" "3"

gst="$(sheng_ssh 'timeout 15 gst-device-monitor-1.0 Video/Source 2>/dev/null' 2>/dev/null)"
check_contains "GStreamer sees s5kjn1" "$gst" "api.libcamera.Model = s5kjn1"
check_contains "GStreamer sees ov32d40" "$gst" "api.libcamera.Model = ov32d40"
check_absent "no raw qcom-camss v4l2 devices" "$gst" "device.product.name = Qualcomm Camera Subsystem"

rot_front="$(sheng_ssh 'cat /sys/bus/i2c/devices/9-0010/../*/rotation 2>/dev/null; v4l2-ctl -d /dev/v4l-subdev34 --get-ctrl=rotation 2>/dev/null' 2>/dev/null)"
# The rotation property is exposed by libcamera from the DT rotation control.
props="$(sheng_ssh 'cam -c 3 -p 2>/dev/null | grep "Rotation"' 2>/dev/null)"
check_contains "front rotation 180" "$props" "Rotation = 180"
props="$(sheng_ssh 'cam -c 2 -p 2>/dev/null | grep "Rotation"' 2>/dev/null)"
check_contains "back rotation 0" "$props" "Rotation = 0"

for sub in 31 34; do
	ctrls="$(sheng_ssh "v4l2-ctl -d /dev/v4l-subdev$sub --list-ctrls 2>/dev/null" 2>/dev/null)"
	check_contains "subdev$sub hflip control" "$ctrls" "horizontal_flip"
	check_contains "subdev$sub vflip control" "$ctrls" "vertical_flip"
done

cap="$(sheng_ssh 'rm -rf /tmp/st && mkdir -p /tmp/st && timeout 15 gst-launch-1.0 -q libcamerasrc camera-name="/base/soc@0/cci@ac16000/i2c-bus@1/camera@10" ! video/x-raw,width=640,height=480 ! videoconvert ! multifilesink location=/tmp/st/f%03d.raw >/dev/null 2>&1; ls /tmp/st/f*.raw 2>/dev/null | wc -l; rm -rf /tmp/st' 2>/dev/null | tail -n1)"
[ "${cap:-0}" -ge 1 ] && pass "front camera captures frames" || fail "front camera captures frames" "no frames"
cap="$(sheng_ssh 'rm -rf /tmp/st && mkdir -p /tmp/st && timeout 15 gst-launch-1.0 -q libcamerasrc camera-name="/base/soc@0/cci@ac15000/i2c-bus@1/camera@10" ! video/x-raw,width=640,height=480 ! videoconvert ! multifilesink location=/tmp/st/f%03d.raw >/dev/null 2>&1; ls /tmp/st/f*.raw 2>/dev/null | wc -l; rm -rf /tmp/st' 2>/dev/null | tail -n1)"
[ "${cap:-0}" -ge 1 ] && pass "back camera captures frames" || fail "back camera captures frames" "no frames"

module_done
