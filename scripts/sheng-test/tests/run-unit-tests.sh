#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-only
#
# Offline unit tests for scripts/sheng-test/ using the mock transport layer.
# No real device or network access is required.

set -euo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/sheng-unit.XXXXXX")"
trap 'rm -rf "$TMP_ROOT"' EXIT

TESTS_RUN=0
TESTS_FAIL=0

ut_pass() {
	TESTS_RUN=$((TESTS_RUN + 1))
	printf 'PASS [unit] %s\n' "$1"
}

ut_fail() {
	TESTS_RUN=$((TESTS_RUN + 1))
	TESTS_FAIL=$((TESTS_FAIL + 1))
	printf 'FAIL [unit] %s: %s\n' "$1" "$2"
}

assert_eq() {
	local name="$1" got="$2" want="$3"
	if [ "$got" = "$want" ]; then
		ut_pass "$name"
	else
		ut_fail "$name" "got '$got', want '$want'"
	fi
}

assert_contains() {
	local name="$1" haystack="$2" needle="$3"
	if grep -Fq -- "$needle" <<< "$haystack"; then
		ut_pass "$name"
	else
		ut_fail "$name" "output missing '$needle'"
	fi
}

assert_not_contains() {
	local name="$1" haystack="$2" needle="$3"
	if grep -Fq -- "$needle" <<< "$haystack"; then
		ut_fail "$name" "output unexpectedly contained '$needle'"
	else
		ut_pass "$name"
	fi
}

# 1. Core assertion tests (fixed vs ERE true positives and false-positive guards).
test_core_assertions() {
	local out rc

	out="$(bash -c '
		set -euo pipefail
		source "$1/lib/core.sh"
		MOD_ID="ut-core"
		module_init
		check_absent_fixed "fixed literal [1001021]" "ok line\nCMD timeout for [1001021] opcode" "CMD timeout for [1001021]"
		check_absent_fixed "fixed literal clean" "CMD timeout for 1 opcode" "CMD timeout for [1001021]"
		check_absent_ere "ere q6apm" "CMD timeout for [1001021] opcode" "CMD timeout for \[1001021\]"
		check_absent_ere "ere cci timeout" "i2c-qcom-cci ac15000.cci: master 0 queue 0 timeout" "i2c-qcom-cci.*timeout|CCI (halt|reset) timeout|master [0-9]+ queue [0-9]+ timeout"
		check_absent_ere "ere clk rcg2 warn" "disp_cc_mdss: rcg didn'\''t update its configuration." "rcg didn'\''t update its configuration"
		check_absent_ere "ere enc dynamic id" "enc35 timeout pending" "enc[0-9]+ timeout pending"
		check_absent_ere "ere enc other id" "enc42 timeout pending" "enc[0-9]+ timeout pending"
		check_absent_ere "ere clean log" "normal boot message" "enc[0-9]+ timeout pending"
		check_contains_fixed "contains fixed literal" "foo [1001021] bar" "[1001021]"
		check_range "range pass" 5 4 10
		check_range "range fail" 12 4 10
		module_done
	' _ "$DIR" 2>&1)" && rc=0 || rc=$?

	assert_eq "core assertions return non-zero on failures" "$rc" "1"
	assert_contains "fixed [1001021] catches literal" "$out" "FAIL fixed literal [1001021]"
	assert_contains "fixed [1001021] does not treat brackets as class" "$out" "PASS fixed literal clean"
	assert_contains "ERE catches q6apm CMD timeout" "$out" "FAIL ere q6apm"
	assert_contains "ERE catches i2c-qcom-cci timeout" "$out" "FAIL ere cci timeout"
	assert_contains "ERE catches clk-rcg2 WARN" "$out" "FAIL ere clk rcg2 warn"
	assert_contains "ERE catches enc35 timeout pending" "$out" "FAIL ere enc dynamic id"
	assert_contains "ERE catches enc42 timeout pending" "$out" "FAIL ere enc other id"
	assert_contains "ERE passes clean log" "$out" "PASS ere clean log"
	assert_contains "range check passes in bounds" "$out" "PASS range pass"
	assert_contains "range check fails out of bounds" "$out" "FAIL range fail"
}

# Helper to create an executable mock script.
make_mock() {
	local path="$1" body="$2"
	{
		printf '#!/usr/bin/env bash\n'
		printf 'set -u\n'
		printf 'MODE="$1"; CMD="$2"\n'
		printf '%s\n' "$body"
	} > "$path"
	chmod +x "$path"
}

# 2. 01-boot-log.sh catches WARN-level clk-rcg2, enc35, CCI timeout, and [1001021].
test_boot_log_regression() {
	local mock="$TMP_ROOT/mock-boot.sh" out rc diag="$TMP_ROOT/diag-boot"
	make_mock "$mock" '
case "$CMD" in
	*"is-system-running"*) echo "running" ;;
	*"--failed"*) echo "" ;;
	*"/sys/kernel/btf/vmlinux"*) echo "yes" ;;
	*"bpf-restrict-fs"*) echo "1" ;;
	*"journalctl -b -k -p warning"*)
		cat <<LOG
enc35 timeout pending
disp_cc_mdss_byte0_clk_src: rcg didn'\''t update its configuration.
CMD timeout for [1001021] opcode
i2c-qcom-cci ac15000.cci: CCI halt timeout
wcd938x_codec: Impedance detect ramp error, c1=1, x1=0x2
LOG
		;;
	*"journalctl -b -p err"*) echo "wlp1s0: multicast RX registrations are not supported" ;;
	*"adsprpcd-sensorspd"*) echo "masked" ;;
	*"iio-sensor-proxy"*) echo "inactive" ;;
	*"ddcutilrc"*) echo "--ignore-bus 6" ;;
	*"id -un"*) echo "testuser" ;;
	*"id -nG"*) echo "testuser wheel i2c video" ;;
esac
'
	out="$(SHENG_TRANSPORT=mock SHENG_MOCK_CMD="$mock" SHENG_DIAG_DIR="$diag" SHENG_PROFILE=smoke bash "$DIR/modules/01-boot-log.sh" 2>&1)" && rc=0 || rc=$?
	assert_eq "01-boot-log fails on injected warnings/errors" "$rc" "1"
	assert_contains "01-boot-log catches enc[0-9]+ timeout pending" "$out" 'FAIL kernel log: enc[0-9]+ timeout pending'
	assert_contains "01-boot-log catches clk-rcg2 WARN" "$out" "FAIL kernel log: rcg didn't update its configuration"
	assert_contains "01-boot-log catches q6apm [1001021]" "$out" 'FAIL kernel log: CMD timeout for \[1001021\]'
	assert_contains "01-boot-log catches CCI timeout" "$out" "FAIL kernel log: i2c-qcom-cci.*timeout"
	assert_contains "01-boot-log catches WCD938x ramp error" "$out" "FAIL kernel log: Impedance detect ramp error"
	assert_contains "01-boot-log allows wpa_supplicant multicast notice" "$out" "PASS no unexpected user-space errors"
	assert_contains "01-boot-log checks dynamic user" "$out" "PASS user testuser in i2c group"
	if [ -d "$diag" ] && [ "$(find "$diag" -name '*.log' | wc -l)" -ge 4 ]; then
		ut_pass "01-boot-log saves failure diagnostics to diag-dir"
	else
		ut_fail "01-boot-log saves failure diagnostics to diag-dir" "expected >=4 diag .log files in $diag"
	fi
}

# 3. 02-display.sh tracefs dpu_crtc_disable: 0 PASS, >0 FAIL, unavailable SKIP.
test_display_tracefs() {
	local mock="$TMP_ROOT/mock-disp.sh" out rc

	for mode in zero nonzero skip; do
		TRACE_MODE="$mode"
		cat > "$mock" <<EOF
#!/usr/bin/env bash
set -u
MODE="\$1"; CMD="\$2"
case "\$CMD" in
	*"/status"*) echo "connected" ;;
	*"/modes"*) echo "3048x2032" ;;
	*"/sys/class/drm/card*-DSI-"*) echo "/sys/class/drm/card1-DSI-1" ;;
	*"plasma-kwin_wayland"*) echo "active" ;;
	*"dpu_crtc_disable"*)
		case "$TRACE_MODE" in
			zero) printf 'STATUS=OK\nEVENT=dpu/dpu_crtc_disable\nCOUNT=0\n' ;;
			nonzero) printf 'STATUS=OK\nEVENT=dpu/dpu_crtc_disable\nCOUNT=2\nLINES<<EOF\nkwin-123 dpu_crtc_disable: id=35\nkwin-123 dpu_crtc_disable: id=35\n' ;;
			skip) printf 'STATUS=SKIP\nREASON=tracefs not mounted\n' ;;
		esac
		;;
esac
EOF
		chmod +x "$mock"
		out="$(SHENG_TRANSPORT=mock SHENG_MOCK_CMD="$mock" SHENG_PROFILE=smoke bash "$DIR/modules/02-display.sh" 2>&1)" && rc=0 || rc=$?
		case "$mode" in
			zero)
				assert_eq "02-display passes when dpu_crtc_disable=0" "$rc" "0"
				assert_contains "02-display reports dynamic connector card1-DSI-1" "$out" "card1-DSI-1"
				assert_contains "02-display tracefs PASS" "$out" "PASS tracefs dpu/dpu_crtc_disable count during window"
				;;
			nonzero)
				assert_eq "02-display fails when dpu_crtc_disable>0" "$rc" "1"
				assert_contains "02-display tracefs FAIL" "$out" "FAIL tracefs dpu/dpu_crtc_disable count during window"
				;;
			skip)
				assert_eq "02-display exits 0 when tracefs SKIP" "$rc" "0"
				assert_contains "02-display tracefs SKIP (never fake PASS)" "$out" "SKIP tracefs dpu_crtc_disable check"
				;;
		esac
	done
}

# 4. 04-camera.sh: unresolved IDs MUST fail (no silent fallback) & exact per-mode s5kjn1 gain checks.
test_camera_guards() {
	local mock="$TMP_ROOT/mock-cam.sh" out rc

	run_cam_mock() {
		local cam_mode="$1" fmt_line="$2" gain_min="$3" gain_max="$4"
		local vblank_min="${5:-206}" vblank_val="${6:-206}"
		local hblank_min="${7:-6681}" hblank_val="${8:-6681}"
		local hblank_line="            horizontal_blanking 0x009e0902 (int)    : min=$hblank_min max=$hblank_min step=1 default=$hblank_min value=$hblank_val"
		local vblank_line="              vertical_blanking 0x009e0901 (int)    : min=$vblank_min max=126174 step=2 default=$vblank_min value=$vblank_val"
		if [ "$vblank_min" = "omit" ]; then
			vblank_line=""
		fi
		if [ "$hblank_min" = "omit" ]; then
			hblank_line=""
		fi
		cat > "$mock" <<EOF
#!/usr/bin/env bash
set -u
MODE="\$1"; CMD="\$2"
case "\$CMD" in
	*"cam -l"*)
		if [ "$cam_mode" = "missing" ]; then
			echo "No cameras found"
		else
			cat <<CAMS
Available cameras:
1: Internal back camera (/base/soc@0/cci@ac15000/i2c-bus@0/camera@10)
2: Internal front camera (/base/soc@0/cci@ac16000/i2c-bus@1/camera@10)
3: Internal back camera (/base/soc@0/cci@ac15000/i2c-bus@1/camera@10)
CAMS
		fi
		;;
	*"cam -c '2' -p"*) echo "Property: Rotation = 180" ;;
	*"cam -c '3' -p"*) echo "Property: Rotation = 0" ;;
	*"gst-device-monitor"*)
		if [ "$cam_mode" = "missing" ]; then
			printf "device.api = libcamera\ndevice.product.name = s5kjn1\n"
		else
			printf "device.api = libcamera\ndevice.product.name = s5kjn1\ndevice.product.name = ov32d40\n"
		fi
		;;
	*"--get-subdev-fmt"*)
		printf 'ioctl: VIDIOC_SUBDEV_G_FMT (pad=0,stream=0)\n\t%s\n' "$fmt_line"
		;;
	*"v4l2-ctl"*)
		cat <<CTRLS
                horizontal_flip 0x00980914 (bool)   : default=0 value=0
                  vertical_flip 0x00980915 (bool)   : default=0 value=0
${vblank_line}
${hblank_line}
                  analogue_gain 0x009e0903 (int)    : min=$gain_min max=$gain_max step=1 default=6 value=6
CTRLS
		;;
	*"v4l-subdev"*)
		case "\$CMD" in
			*ov32d40*) echo "v4l-subdev7" ;;
			*s5kjn1*) echo "v4l-subdev8" ;;
		esac
		;;
	*"gst-launch-1.0"*)
		if [ "$cam_mode" = "missing" ]; then echo "0"; else echo "2"; fi
		;;
esac
EOF
		chmod +x "$mock"
		SHENG_TRANSPORT=mock SHENG_MOCK_CMD="$mock" SHENG_PROFILE=smoke bash "$DIR/modules/04-camera.sh" 2>&1
	}

	out="$(run_cam_mock missing "Width/Height      : 4080/3060" 32 2048)" && rc=0 || rc=$?
	assert_eq "04-camera fails when IDs unresolved and gain 32..2048" "$rc" "1"
	assert_contains "04-camera fails unresolved front ID (no fallback)" "$out" "FAIL front camera ID resolved"
	assert_contains "04-camera fails unresolved back ID (no fallback)" "$out" "FAIL back camera ID resolved"
	assert_contains "04-camera fails old s5kjn1 gain min=32 (4080/3060)" "$out" "FAIL s5kjn1 analogue_gain min: got '32', want '1'"
	assert_contains "04-camera fails old s5kjn1 gain max=2048 (4080/3060)" "$out" "FAIL s5kjn1 analogue_gain max: got '2048', want '64'"

	out="$(run_cam_mock ok "Width/Height      : 8160/6120" 32 512)" && rc=0 || rc=$?
	assert_eq "04-camera fails old raw gain 32..512 on 8160/6120" "$rc" "1"
	assert_contains "04-camera fails old s5kjn1 gain min=32 (8160/6120)" "$out" "FAIL s5kjn1 analogue_gain min: got '32', want '1'"
	assert_contains "04-camera fails old s5kjn1 gain max=512 (8160/6120)" "$out" "FAIL s5kjn1 analogue_gain max: got '512', want '16'"

	out="$(run_cam_mock ok "Width/Height      : 8160/6120" 1 64)" && rc=0 || rc=$?
	assert_eq "04-camera rejects max=64 on full-res 8160/6120" "$rc" "1"
	assert_contains "04-camera exact max=16 mismatch on 8160/6120" "$out" "FAIL s5kjn1 analogue_gain max: got '64', want '16'"

	out="$(run_cam_mock ok "Width/Height      : 8160/6120" 1 16)" && rc=0 || rc=$?
	assert_eq "04-camera passes 8160/6120 with gain 1..16" "$rc" "0"
	assert_contains "04-camera verifies 8160/6120 gain max=16" "$out" "PASS s5kjn1 analogue_gain max"

	out="$(run_cam_mock ok "Width/Height      : 4080/3060" 1 64)" && rc=0 || rc=$?
	assert_eq "04-camera passes 4080/3060 with gain 1..64" "$rc" "0"
	assert_contains "04-camera verifies 4080/3060 gain max=64" "$out" "PASS s5kjn1 analogue_gain max"

	out="$(run_cam_mock ok "Width/Height      : 4080/2296" 1 64)" && rc=0 || rc=$?
	assert_eq "04-camera passes 4080/2296 with gain 1..64" "$rc" "0"

	out="$(run_cam_mock ok "Width/Height      : 3840/2160" 1 64)" && rc=0 || rc=$?
	assert_eq "04-camera passes 3840/2160 with gain 1..64" "$rc" "0"

	out="$(run_cam_mock ok "Width/Height      : 2040/1530" 1 64)" && rc=0 || rc=$?
	assert_eq "04-camera fails unsupported mode 2040/1530" "$rc" "1"
	assert_contains "04-camera reports unknown mode" "$out" "FAIL s5kjn1 active mode known"

	out="$(run_cam_mock ok "unparseable output" 1 64)" && rc=0 || rc=$?
	assert_eq "04-camera fails unparseable subdev fmt" "$rc" "1"
	assert_contains "04-camera reports unresolved mode" "$out" "FAIL s5kjn1 active mode resolved"

	out="$(run_cam_mock ok "Width/Height      : 4080/3060" 1 64 206 206 6681 6681)" && rc=0 || rc=$?
	assert_eq "04-camera passes non-negative ov32d40 blanking" "$rc" "0"
	assert_contains "04-camera verifies ov32d40 hblank min >= 0" "$out" "PASS ov32d40 horizontal_blanking min"
	assert_contains "04-camera verifies ov32d40 hblank value >= 0" "$out" "PASS ov32d40 horizontal_blanking value"
	assert_contains "04-camera verifies ov32d40 vblank min >= 0" "$out" "PASS ov32d40 vertical_blanking min"
	assert_contains "04-camera verifies ov32d40 vblank value >= 0" "$out" "PASS ov32d40 vertical_blanking value"

	out="$(run_cam_mock ok "Width/Height      : 4080/3060" 1 64 -2345 -2345 -2608 -2608)" && rc=0 || rc=$?
	assert_eq "04-camera fails negative ov32d40 blanking" "$rc" "1"
	assert_contains "04-camera catches negative ov32d40 hblank min" "$out" "FAIL ov32d40 horizontal_blanking min: got -2608, want >= 0"
	assert_contains "04-camera catches negative ov32d40 hblank value" "$out" "FAIL ov32d40 horizontal_blanking value: got -2608, want >= 0"
	assert_contains "04-camera catches negative ov32d40 vblank min" "$out" "FAIL ov32d40 vertical_blanking min: got -2345, want >= 0"
	assert_contains "04-camera catches negative ov32d40 vblank value" "$out" "FAIL ov32d40 vertical_blanking value: got -2345, want >= 0"

	out="$(run_cam_mock ok "Width/Height      : 4080/3060" 1 64 omit omit omit omit)" && rc=0 || rc=$?
	assert_eq "04-camera fails missing ov32d40 blanking controls" "$rc" "1"
	assert_contains "04-camera reports missing ov32d40 hblank" "$out" "FAIL ov32d40 horizontal_blanking control present"
	assert_contains "04-camera reports missing ov32d40 vblank" "$out" "FAIL ov32d40 vertical_blanking control present"
}

# 5. 06-video.sh dynamically discovers video4/video5 (not hardcoded video0/video1).
test_video_dynamic_discovery() {
	local mock="$TMP_ROOT/mock-video.sh" out rc
	make_mock "$mock" '
case "$CMD" in
	*"/sys/class/video4linux/video*"*)
		printf "video4\tqcom-iris-decoder\nvideo5\tqcom-iris-encoder\n"
		;;
	*"journalctl -b -k"*) echo "" ;;
esac
'
	out="$(SHENG_TRANSPORT=mock SHENG_MOCK_CMD="$mock" SHENG_PROFILE=smoke bash "$DIR/modules/06-video.sh" 2>&1)" && rc=0 || rc=$?
	assert_eq "06-video passes with video4/video5" "$rc" "0"
	assert_contains "06-video discovers /dev/video4 decoder" "$out" "/dev/video4"
	assert_contains "06-video discovers /dev/video5 encoder" "$out" "/dev/video5"
}

# 6. run.sh scheduler: --list, --issue, --profile, --dry-run, parallel/serial execution, JSON report, diag-dir.
test_scheduler() {
	local out rc report="$TMP_ROOT/report.json" diag="$TMP_ROOT/diag-run" mock="$TMP_ROOT/mock-run.sh"

	out="$(bash "$DIR/run.sh" --list 2>&1)" && rc=0 || rc=$?
	assert_eq "run.sh --list exits 0" "$rc" "0"
	assert_contains "run.sh --list includes 01-boot-log" "$out" "01-boot-log"
	assert_contains "run.sh --list includes 08-power-thermal" "$out" "08-power-thermal"
	assert_contains "run.sh --list includes 09-kernel-config" "$out" "09-kernel-config"

	out="$(bash "$DIR/run.sh" --dry-run --issue 1,2,3,4,5,9 2>&1)" && rc=0 || rc=$?
	assert_eq "run.sh --dry-run --issue 1,2,3,4,5,9 exits 0" "$rc" "0"
	assert_contains "scheduler places 01-boot-log in parallel pool" "$out" "[parallel] 01-boot-log"
	assert_contains "scheduler places 07-input in parallel pool" "$out" "[parallel] 07-input"
	assert_contains "scheduler places 09-kernel-config in parallel pool" "$out" "[parallel] 09-kernel-config"
	assert_contains "scheduler places 05-suspend in serial queue" "$out" "[serial]   05-suspend"
	assert_contains "scheduler places 04-camera in serial queue" "$out" "[serial]   04-camera"

	out="$(bash "$DIR/run.sh" --dry-run --profile readonly 2>&1)" && rc=0 || rc=$?
	assert_eq "run.sh --dry-run --profile readonly exits 0" "$rc" "0"
	assert_not_contains "readonly profile excludes 05-suspend" "$out" "05-suspend"
	assert_not_contains "readonly profile excludes 04-camera" "$out" "04-camera"
	assert_contains "readonly profile includes 01-boot-log" "$out" "01-boot-log"

	# Execute a mixed parallel+serial run via mock transport and verify JSON report + diag dir.
	make_mock "$mock" '
case "$CMD" in
	*"is-system-running"*) echo "running" ;;
	*"--failed"*) echo "" ;;
	*"/sys/kernel/btf/vmlinux"*) echo "yes" ;;
	*"bpf-restrict-fs"*) echo "1" ;;
	*"journalctl -b -k -p warning"*) echo "" ;;
	*"journalctl -b -p err"*) echo "" ;;
	*"adsprpcd-sensorspd"*) echo "masked" ;;
	*"iio-sensor-proxy"*) echo "inactive" ;;
	*"ddcutilrc"*) echo "--ignore-bus 6" ;;
	*"id -un"*) echo "dev" ;;
	*"id -nG"*) echo "dev i2c" ;;
	*"transparent_hugepage"*) echo "always [madvise] never" ;;
	*"zswap/parameters/enabled"*) echo "Y" ;;
	*"zswap/parameters/shrinker_enabled"*) echo "Y" ;;
	*"current_governor"*) echo "teo" ;;
	*"tcp_available_congestion_control"*) echo "reno cubic bbr" ;;
	*"/sys/kernel/security/lsm"*) echo "lockdown,capability,yama,bpf" ;;
	*"devices_deferred"*) printf "__OK__\n" ;;
	*"/sys/class/video4linux/video*"*) printf "video2\tqcom-iris-decoder\nvideo3\tqcom-iris-encoder\n" ;;
	*"journalctl -b -k"*) echo "" ;;
esac
'
	out="$(SHENG_TRANSPORT=mock SHENG_MOCK_CMD="$mock" bash "$DIR/run.sh" --modules 01-boot-log,09-kernel-config,06-video --jobs 2 --report-json "$report" --diag-dir "$diag" 2>&1)" && rc=0 || rc=$?
	assert_eq "run.sh mixed parallel+serial execution passes" "$rc" "0"
	assert_contains "run.sh prints issue summary" "$out" "Issue #1"
	assert_contains "run.sh prints issue #9 summary" "$out" "Issue #9"
	if [ -s "$report" ] && python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); assert d["totals"]["modules_total"]==3 and d["totals"]["fail"]==0 and "1" in d["issues"] and "9" in d["issues"]' "$report"; then
		ut_pass "run.sh generates valid JSON report with totals & issues"
	else
		ut_fail "run.sh generates valid JSON report with totals & issues" "invalid or missing report $report"
	fi
}

# 7. Ensure ssh mode refuses to proceed silently without SHENG_HOST (no hardcoded personal IP).
test_no_hardcoded_host() {
	local out rc
	out="$(SHENG_CONFIG=/dev/null SHENG_HOST="" SHENG_PASS="" SHENG_TRANSPORT=ssh bash "$DIR/run.sh" --modules 09-kernel-config 2>&1)" && rc=0 || rc=$?
	if [ "$rc" -ne 0 ] && grep -Fq "SHENG_HOST is not set" <<< "$out"; then
		ut_pass "ssh mode requires explicit SHENG_HOST"
	else
		ut_fail "ssh mode requires explicit SHENG_HOST" "rc=$rc out='$out'"
	fi
}

test_core_assertions
test_boot_log_regression
test_display_tracefs
test_camera_guards
test_video_dynamic_discovery
test_scheduler
test_no_hardcoded_host

printf '\n=== unit test summary ===\n'
printf 'assertions run: %d, failed: %d\n' "$TESTS_RUN" "$TESTS_FAIL"
[ "$TESTS_FAIL" -eq 0 ]
