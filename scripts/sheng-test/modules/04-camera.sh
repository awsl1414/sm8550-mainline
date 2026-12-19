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

# libcamera camera indexes follow probe order, so resolve by path.
cam_id() {
	sheng_ssh "cam -l 2>/dev/null | grep '$1' | cut -d: -f1" 2>/dev/null | head -n1
}

front_id="$(cam_id 'cci@ac16000/i2c-bus@1/camera@10')"
back_id="$(cam_id 'cci@ac15000/i2c-bus@1/camera@10')"
props="$(sheng_ssh "cam -c ${front_id:-3} -p 2>/dev/null | grep 'Rotation'" 2>/dev/null)"
check_contains "front rotation 180" "$props" "Rotation = 180"
props="$(sheng_ssh "cam -c ${back_id:-2} -p 2>/dev/null | grep 'Rotation'" 2>/dev/null)"
check_contains "back rotation 0" "$props" "Rotation = 0"

# v4l-subdev numbers also follow probe order; resolve by subdev name.
subdev_for() {
	sheng_ssh "for d in /sys/class/video4linux/v4l-subdev*/name; do case \"\$(cat \$d)\" in $1*) basename \$(dirname \$d);; esac; done" 2>/dev/null | head -n1
}

for model in ov32d40 s5kjn1; do
	sub="$(subdev_for "$model")"
	if [ -z "$sub" ]; then
		fail "$model subdev found" "no v4l-subdev"
		continue
	fi
	ctrls="$(sheng_ssh "v4l2-ctl -d /dev/$sub --list-ctrls 2>/dev/null" 2>/dev/null)"
	check_contains "$model hflip control" "$ctrls" "horizontal_flip"
	check_contains "$model vflip control" "$ctrls" "vertical_flip"
done

cap="$(sheng_ssh 'rm -rf /tmp/st && mkdir -p /tmp/st && timeout 15 gst-launch-1.0 -q libcamerasrc camera-name="/base/soc@0/cci@ac16000/i2c-bus@1/camera@10" ! video/x-raw,width=640,height=480 ! videoconvert ! multifilesink location=/tmp/st/f%03d.raw >/dev/null 2>&1; ls /tmp/st/f*.raw 2>/dev/null | wc -l; rm -rf /tmp/st' 2>/dev/null | tail -n1)"
[ "${cap:-0}" -ge 1 ] && pass "front camera captures frames" || fail "front camera captures frames" "no frames"
cap="$(sheng_ssh 'rm -rf /tmp/st && mkdir -p /tmp/st && timeout 15 gst-launch-1.0 -q libcamerasrc camera-name="/base/soc@0/cci@ac15000/i2c-bus@1/camera@10" ! video/x-raw,width=640,height=480 ! videoconvert ! multifilesink location=/tmp/st/f%03d.raw >/dev/null 2>&1; ls /tmp/st/f*.raw 2>/dev/null | wc -l; rm -rf /tmp/st' 2>/dev/null | tail -n1)"
[ "${cap:-0}" -ge 1 ] && pass "back camera captures frames" || fail "back camera captures frames" "no frames"

module_done
