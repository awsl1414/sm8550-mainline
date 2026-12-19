#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-only
# Cameras: libcamera enumeration, GStreamer source checks, dynamic ID/subdev
# resolution (no silent hardcoded fallbacks), s5kjn1 per-mode analogue_gain
# exact range check (Issue #2), rotation/flip controls, and frame capture.

# shellcheck disable=SC2034
MOD_ID="04-camera"
# shellcheck disable=SC2034
MOD_DESC="Cameras: libcamera, s5kjn1 gain per-mode 1..16/64 (Issue #2), rotation/flip, capture"
# shellcheck disable=SC2034
MOD_TAGS="smoke,full,exclusive"
# shellcheck disable=SC2034
MOD_ISSUES="2"

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../lib/core.sh
source "$DIR/lib/core.sh"
# shellcheck source=../lib/transport.sh
source "$DIR/lib/transport.sh"
# shellcheck source=../lib/diag.sh
source "$DIR/lib/diag.sh"

FRONT_PATH="/base/soc@0/cci@ac16000/i2c-bus@1/camera@10"
BACK_PATH="/base/soc@0/cci@ac15000/i2c-bus@1/camera@10"

resolve_cam_id() {
	local cam_list="$1" pattern="$2"
	printf '%s\n' "$cam_list" | awk -v pat="$pattern" '
		index($0, pat) > 0 {
			if (match($0, /^[[:space:]]*[0-9]+:/)) {
				id = substr($0, RSTART, RLENGTH)
				gsub(/[^0-9]/, "", id)
				print id
				exit
			}
		}
	'
}

resolve_subdev() {
	local model="$1"
	sheng_exec "for d in /sys/class/video4linux/v4l-subdev*/name; do [ -r \"\$d\" ] || continue; case \"\$(cat \"\$d\")\" in ${model}*) basename \"\$(dirname \"\$d\")\"; break;; esac; done" 2>/dev/null || true
}

capture_camera_frames() {
	local label="$1" cam_path="$2"
	local qpath cap
	qpath="$(sheng_sh_quote "$cam_path")"
	cap="$(sheng_exec "
set -u
tmp=\"\$(mktemp -d /tmp/sheng-cam.XXXXXX)\"
trap 'rm -rf \"\$tmp\"' EXIT
timeout 15 gst-launch-1.0 -q libcamerasrc camera-name=${qpath} ! video/x-raw,width=640,height=480 ! videoconvert ! multifilesink location=\"\${tmp}/f%03d.raw\" >/dev/null 2>&1 || true
count=0
for f in \"\${tmp}\"/f*.raw; do
	[ -s \"\$f\" ] && count=\$((count + 1))
done
echo \"\$count\"
" 2>/dev/null | tail -n1 || true)"
	check_ge "${label} captures frames" "${cap:-0}" 1
}

module_init

cam_list="$(sheng_exec 'cam -l 2>/dev/null' 2>/dev/null || true)"
cam_count="$(printf '%s\n' "$cam_list" | grep -Ec 'Internal .* camera' || true)"
check_eq "libcamera enumerates 3 cameras" "${cam_count:-0}" "3" "$cam_list"

gst="$(sheng_exec 'timeout 15 gst-device-monitor-1.0 Video/Source 2>/dev/null' 2>/dev/null || true)"
check_contains_fixed "GStreamer uses PipeWire libcamera" "$gst" "device.api = libcamera"
check_contains_fixed "GStreamer sees s5kjn1" "$gst" "device.product.name = s5kjn1"
check_contains_fixed "GStreamer sees ov32d40" "$gst" "device.product.name = ov32d40"
check_absent_fixed "no raw qcom-camss v4l2 devices" "$gst" "device.product.name = Qualcomm Camera Subsystem"

# Dynamic lookup with strict failure when unresolved (no hardcoded ID fallback).
front_id="$(resolve_cam_id "$cam_list" "cci@ac16000/i2c-bus@1/camera@10")"
if [ -z "$front_id" ]; then
	fail "front camera ID resolved" "could not parse front camera ID from cam -l" "$cam_list"
else
	pass "front camera ID resolved" "id=${front_id}"
	front_props="$(sheng_exec "cam -c $(sheng_sh_quote "$front_id") -p 2>/dev/null" 2>/dev/null || true)"
	check_contains_fixed "front rotation 180" "$front_props" "Rotation = 180"
fi

back_id="$(resolve_cam_id "$cam_list" "cci@ac15000/i2c-bus@1/camera@10")"
if [ -z "$back_id" ]; then
	fail "back camera ID resolved" "could not parse back camera ID from cam -l" "$cam_list"
else
	pass "back camera ID resolved" "id=${back_id}"
	back_props="$(sheng_exec "cam -c $(sheng_sh_quote "$back_id") -p 2>/dev/null" 2>/dev/null || true)"
	check_contains_fixed "back rotation 0" "$back_props" "Rotation = 0"
fi

for model in ov32d40 s5kjn1; do
	sub="$(resolve_subdev "$model")"
	if [ -z "$sub" ]; then
		fail "$model subdev found" "no matching v4l-subdev under /sys/class/video4linux"
		continue
	fi
	pass "$model subdev found" "/dev/$sub"
	ctrls="$(sheng_exec "v4l2-ctl -d $(sheng_sh_quote "/dev/${sub}") --list-ctrls 2>/dev/null" 2>/dev/null || true)"
	check_contains_fixed "$model hflip control" "$ctrls" "horizontal_flip"
	check_contains_fixed "$model vflip control" "$ctrls" "vertical_flip"

	if [ "$model" = "ov32d40" ]; then
		for ctrl in horizontal_blanking vertical_blanking; do
			ctrl_line="$(printf '%s\n' "$ctrls" | grep -E "^[[:space:]]*${ctrl}[[:space:]]" | head -n1 || true)"
			if [ -z "$ctrl_line" ]; then
				fail "ov32d40 ${ctrl} control present" "missing ${ctrl} in v4l2-ctl --list-ctrls" "$ctrls"
				continue
			fi
			ctrl_min="$(printf '%s\n' "$ctrl_line" | sed -n 's/.*min=\(-\{0,1\}[0-9][0-9]*\).*/\1/p')"
			ctrl_val="$(printf '%s\n' "$ctrl_line" | sed -n 's/.*value=\(-\{0,1\}[0-9][0-9]*\).*/\1/p')"
			check_ge "ov32d40 ${ctrl} min" "${ctrl_min:-}" 0 "$ctrl_line"
			check_ge "ov32d40 ${ctrl} value" "${ctrl_val:-}" 0 "$ctrl_line"
		done
	fi

	# Issue #2 regression guard: s5kjn1-sheng.c exposes analogue_gain in
	# real gain units (min=1), with max=16 for full-res 8160x6120 and max=64
	# for the binned modes (4080x3060, 4080x2296, 3840x2160) instead of raw
	# register codes (32..512 / 32..2048).
	if [ "$model" = "s5kjn1" ]; then
		gain_line="$(printf '%s\n' "$ctrls" | grep -E 'analogue_gain[[:space:]]' | head -n1 || true)"
		if [ -z "$gain_line" ]; then
			fail "s5kjn1 analogue_gain control present" "missing analogue_gain in v4l2-ctl --list-ctrls" "$ctrls"
		else
			sub_fmt="$(sheng_exec "v4l2-ctl -d $(sheng_sh_quote "/dev/${sub}") --get-subdev-fmt 0 2>/dev/null" 2>/dev/null || true)"
			sub_res="$(printf '%s\n' "$sub_fmt" | sed -n 's/^[[:space:]]*Width\/Height[[:space:]]*:[[:space:]]*\([0-9][0-9]*\/[0-9][0-9]*\).*/\1/p' | head -n1)"
			gain_min="$(printf '%s\n' "$gain_line" | sed -n 's/.*min=\([0-9-]*\).*/\1/p')"
			gain_max="$(printf '%s\n' "$gain_line" | sed -n 's/.*max=\([0-9-]*\).*/\1/p')"
			if [ -z "$sub_res" ]; then
				fail "s5kjn1 active mode resolved" "could not parse Width/Height from v4l2-ctl --get-subdev-fmt 0" "$sub_fmt"
			else
				expected_max=""
				case "$sub_res" in
					8160/6120) expected_max=16 ;;
					4080/3060|4080/2296|3840/2160) expected_max=64 ;;
					*)
						fail "s5kjn1 active mode known" "unexpected mode '${sub_res}' (expected 8160/6120, 4080/3060, 4080/2296, or 3840/2160)" "$sub_fmt"
						;;
				esac
				if [ -n "$expected_max" ]; then
					pass "s5kjn1 active mode resolved" "${sub_res} -> expected gain 1..${expected_max}"
					check_eq "s5kjn1 analogue_gain min" "${gain_min:-?}" "1" "$gain_line"
					check_eq "s5kjn1 analogue_gain max" "${gain_max:-?}" "$expected_max" "$gain_line"
				fi
			fi
		fi
	fi
done

capture_camera_frames "front camera" "$FRONT_PATH"
capture_camera_frames "back camera" "$BACK_PATH"

module_done
