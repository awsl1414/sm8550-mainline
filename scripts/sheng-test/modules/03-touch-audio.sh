#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-only
# Touch (THP), ALSA/PipeWire audio, WCD938x MBHC check, and optional audio I/O smoke.

# shellcheck disable=SC2034
MOD_ID="03-touch-audio"
# shellcheck disable=SC2034
MOD_DESC="Touch (THP), ALSA/PipeWire state, q6apm/WCD938x errors, audio smoke"
# shellcheck disable=SC2034
MOD_TAGS="smoke,full"
# shellcheck disable=SC2034
MOD_ISSUES="5,9"

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../lib/core.sh
source "$DIR/lib/core.sh"
# shellcheck source=../lib/transport.sh
source "$DIR/lib/transport.sh"
# shellcheck source=../lib/diag.sh
source "$DIR/lib/diag.sh"

module_init

thp="$(sheng_exec 'systemctl is-active xiaomi-sheng-thp.service' 2>/dev/null || true)"
check_eq "THP service active" "$thp" "active"

status="$(sheng_sudo 'cat /proc/nvt_thp_status' 2>/dev/null || true)"
if [ -z "$status" ]; then
	fail "THP status readable" "/proc/nvt_thp_status empty or unreadable"
else
	check_contains_fixed "THP latest frame valid" "$status" "latest_valid: 1"
	check_contains_fixed "THP no read errors" "$status" "read_errors: 0"
fi

cards="$(sheng_exec 'cat /proc/asound/cards' 2>/dev/null || true)"
check_matches_ere "ALSA sound card present" "$cards" 'XiaomiPad6SPro|^ *[0-9]+ \['

wp_out="$(sheng_exec_session 'command -v wpctl >/dev/null 2>&1 && wpctl status 2>/dev/null || echo __NO_WPCTL__' 2>/dev/null || true)"
if [ "$wp_out" = "__NO_WPCTL__" ] || [ -z "$wp_out" ]; then
	skip "PipeWire speaker sink" "wpctl unavailable or no active audio session"
else
	check_matches_ere "PipeWire speaker sink" "$wp_out" 'Speaker( playback)?'
fi

klog="$(sheng_exec 'journalctl -b -k --no-pager -o cat' 2>/dev/null || true)"
# Fixed-string match so [1001021] is matched literally, not as a character class.
check_absent_fixed "no q6apm CMD timeout [1001021]" "$klog" "CMD timeout for [1001021]"
check_absent_ere "no WCD938x impedance detect ramp error" "$klog" "Impedance detect ramp error"

# Full profile: short playback and capture smoke tests (skip cleanly if tools missing).
if sheng_profile_is "full" || sheng_profile_is "stress"; then
	play_res="$(sheng_exec_session '
set -u
tmp=""
cleanup() { [ -n "$tmp" ] && rm -rf "$tmp"; }
trap cleanup EXIT
if command -v pw-play >/dev/null 2>&1 || command -v aplay >/dev/null 2>&1; then
	tmp="$(mktemp -d /tmp/sheng-audio.XXXXXX)"
	wav="$tmp/silence.wav"
	# Generate a tiny 0.25s 48kHz mono 16-bit PCM silence WAV (no external generator needed).
	python3 - "$wav" <<PY 2>/dev/null || true
import sys, wave
with wave.open(sys.argv[1], "wb") as w:
    w.setnchannels(1)
    w.setsampwidth(2)
    w.setframerate(48000)
    w.writeframes(b"\x00\x00" * 12000)
PY
	if [ ! -s "$wav" ]; then
		echo "SKIP:could not generate test wav"
		exit 0
	fi
	if command -v pw-play >/dev/null 2>&1; then
		timeout 10 pw-play "$wav" >/dev/null 2>&1 && echo "PASS:pw-play" || echo "FAIL:pw-play failed"
	else
		timeout 10 aplay -q "$wav" >/dev/null 2>&1 && echo "PASS:aplay" || echo "FAIL:aplay failed"
	fi
else
	echo "SKIP:neither pw-play nor aplay installed"
fi
' 2>/dev/null || true)"
	case "$play_res" in
		PASS:*) pass "audio playback smoke (${play_res#PASS:})" ;;
		SKIP:*) skip "audio playback smoke" "${play_res#SKIP:}" ;;
		FAIL:*) fail "audio playback smoke" "${play_res#FAIL:}" ;;
		*) fail "audio playback smoke" "unexpected result '${play_res:-empty}'" ;;
	esac

	rec_res="$(sheng_exec_session '
set -u
tmp=""
cleanup() { [ -n "$tmp" ] && rm -rf "$tmp"; }
trap cleanup EXIT
if command -v pw-record >/dev/null 2>&1 || command -v arecord >/dev/null 2>&1; then
	tmp="$(mktemp -d /tmp/sheng-rec.XXXXXX)"
	wav="$tmp/rec.wav"
	if command -v pw-record >/dev/null 2>&1; then
		timeout 2 pw-record "$wav" >/dev/null 2>&1 || true
	else
		timeout 2 arecord -q -d 1 "$wav" >/dev/null 2>&1 || true
	fi
	if [ -s "$wav" ]; then
		sz="$(wc -c < "$wav" | tr -d " ")"
		echo "PASS:${sz} bytes"
	else
		echo "FAIL:captured file empty or missing"
	fi
else
	echo "SKIP:neither pw-record nor arecord installed"
fi
' 2>/dev/null || true)"
	case "$rec_res" in
		PASS:*) pass "audio capture smoke" "${rec_res#PASS:}" ;;
		SKIP:*) skip "audio capture smoke" "${rec_res#SKIP:}" ;;
		FAIL:*) fail "audio capture smoke" "${rec_res#FAIL:}" ;;
		*) fail "audio capture smoke" "unexpected result '${rec_res:-empty}'" ;;
	esac
fi

module_done
