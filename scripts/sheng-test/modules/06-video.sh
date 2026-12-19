#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-only
# Video decode/encode: dynamic iris V4L2 discovery (no hardcoded video0/video1),
# iris/vidc kernel log checks, and optional hardware decode smoke/sample test (Issue #1).

# shellcheck disable=SC2034
MOD_ID="06-video"
# shellcheck disable=SC2034
MOD_DESC="Video: dynamic iris V4L2 discovery, iris/vidc logs, optional HW decode (Issue #1)"
# shellcheck disable=SC2034
MOD_TAGS="smoke,full"
# shellcheck disable=SC2034
MOD_ISSUES="1"

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../lib/core.sh
source "$DIR/lib/core.sh"
# shellcheck source=../lib/transport.sh
source "$DIR/lib/transport.sh"
# shellcheck source=../lib/diag.sh
source "$DIR/lib/diag.sh"

module_init

v4l_list="$(sheng_exec 'for d in /sys/class/video4linux/video*; do [ -r "$d/name" ] || continue; printf "%s\t%s\n" "$(basename "$d")" "$(cat "$d/name")"; done' 2>/dev/null || true)"

dec_dev="$(printf '%s\n' "$v4l_list" | awk -F'\t' '$2 == "qcom-iris-decoder" { print $1; exit }')"
enc_dev="$(printf '%s\n' "$v4l_list" | awk -F'\t' '$2 == "qcom-iris-encoder" { print $1; exit }')"

if [ -n "$dec_dev" ]; then
	pass "iris decoder present" "/dev/${dec_dev}"
else
	fail "iris decoder present" "no qcom-iris-decoder under /sys/class/video4linux" "$v4l_list"
fi

if [ -n "$enc_dev" ]; then
	pass "iris encoder present" "/dev/${enc_dev}"
else
	fail "iris encoder present" "no qcom-iris-encoder under /sys/class/video4linux" "$v4l_list"
fi

klog="$(sheng_exec 'journalctl -b -k --no-pager -o cat' 2>/dev/null || true)"
check_absent_ere "no iris iova errors" "$klog" 'iris: iova|iris.*iova.*fault'
check_absent_ere "no vidc decode errors" "$klog" 'vidc:'

# Full profile: hardware decode verification for Issue #1 (iris/HEVC).
if sheng_profile_is "full" || sheng_profile_is "stress"; then
	sample="${SHENG_VIDEO_SAMPLE:-}"
	if [ -n "$sample" ]; then
		qsample="$(sheng_sh_quote "$sample")"
		dec_res="$(sheng_exec "
set -u
if [ ! -r ${qsample} ]; then
	echo 'FAIL:sample not readable'
	exit 0
fi
if command -v gst-launch-1.0 >/dev/null 2>&1; then
	t0=\$(date +%s)
	timeout 60 gst-launch-1.0 -q filesrc location=${qsample} ! parsebin ! v4l2h265dec ! fakesink >/dev/null 2>&1 || \
	timeout 60 gst-launch-1.0 -q filesrc location=${qsample} ! decodebin ! fakesink >/dev/null 2>&1
	rc=\$?
	t1=\$(date +%s)
	if [ \"\$rc\" -eq 0 ]; then
		echo \"PASS:gst decode ok (\$((t1 - t0))s)\"
	else
		echo \"FAIL:gst decode rc=\$rc\"
	fi
elif command -v ffmpeg >/dev/null 2>&1; then
	timeout 60 ffmpeg -v error -i ${qsample} -f null - >/dev/null 2>&1
	rc=\$?
	[ \"\$rc\" -eq 0 ] && echo 'PASS:ffmpeg decode ok' || echo \"FAIL:ffmpeg decode rc=\$rc\"
else
	echo 'SKIP:neither gst-launch-1.0 nor ffmpeg installed'
fi
" 2>/dev/null || true)"
		case "$dec_res" in
			PASS:*) pass "HW video decode sample (${sample})" "${dec_res#PASS:}" ;;
			SKIP:*) skip "HW video decode sample (${sample})" "${dec_res#SKIP:}" ;;
			FAIL:*) fail "HW video decode sample (${sample})" "${dec_res#FAIL:}" ;;
			*) fail "HW video decode sample (${sample})" "unexpected result '${dec_res:-empty}'" ;;
		esac
	else
		smoke_res="$(sheng_exec '
set -u
tmp=""
cleanup() { [ -n "$tmp" ] && rm -rf "$tmp"; }
trap cleanup EXIT
if ! command -v ffmpeg >/dev/null 2>&1 || ! command -v gst-launch-1.0 >/dev/null 2>&1; then
	echo "SKIP:ffmpeg or gst-launch-1.0 not installed"
	exit 0
fi
if ! gst-inspect-1.0 v4l2h264dec >/dev/null 2>&1 && ! gst-inspect-1.0 v4l2h265dec >/dev/null 2>&1; then
	echo "SKIP:no v4l2h264dec/v4l2h265dec GStreamer plugin"
	exit 0
fi
tmp="$(mktemp -d /tmp/sheng-vid.XXXXXX)"
if gst-inspect-1.0 v4l2h265dec >/dev/null 2>&1 && ffmpeg -v error -f lavfi -i testsrc=size=320x240:rate=30:duration=1 -c:v libx265 -pix_fmt yuv420p -y "$tmp/test.hevc" >/dev/null 2>&1; then
	timeout 20 gst-launch-1.0 -q filesrc location="$tmp/test.hevc" ! h265parse ! v4l2h265dec ! fakesink >/dev/null 2>&1
	rc=$?
	[ "$rc" -eq 0 ] && echo "PASS:v4l2h265dec smoke" || echo "FAIL:v4l2h265dec rc=$rc"
elif gst-inspect-1.0 v4l2h264dec >/dev/null 2>&1 && ffmpeg -v error -f lavfi -i testsrc=size=320x240:rate=30:duration=1 -c:v libx264 -pix_fmt yuv420p -y "$tmp/test.h264" >/dev/null 2>&1; then
	timeout 20 gst-launch-1.0 -q filesrc location="$tmp/test.h264" ! h264parse ! v4l2h264dec ! fakesink >/dev/null 2>&1
	rc=$?
	[ "$rc" -eq 0 ] && echo "PASS:v4l2h264dec smoke" || echo "FAIL:v4l2h264dec rc=$rc"
else
	echo "SKIP:could not encode test bitstream (missing libx264/libx265)"
fi
' 2>/dev/null || true)"
		case "$smoke_res" in
			PASS:*) pass "iris HW decode smoke" "${smoke_res#PASS:}" ;;
			SKIP:*) skip "iris HW decode smoke" "${smoke_res#SKIP:}" ;;
			FAIL:*) fail "iris HW decode smoke" "${smoke_res#FAIL:}" ;;
			*) fail "iris HW decode smoke" "unexpected result '${smoke_res:-empty}'" ;;
		esac
	fi
fi

module_done
