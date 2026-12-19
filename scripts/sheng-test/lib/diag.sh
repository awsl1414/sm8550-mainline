#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-only
#
# Diagnostic capture helpers for failure triage and snapshot collection.

sheng_diag_sanitize_name() {
	printf '%s' "$1" | tr -c 'A-Za-z0-9._-' '_' | sed 's/__*/_/g; s/^_//; s/_$//'
}

# Record a minimal diagnostic snippet for a failed/warned check.
# Prints the saved file path (if SHENG_DIAG_DIR is configured) to stdout.
sheng_diag_record_failure() {
	local mod="$1" check="$2" reason="$3" snippet="$4"
	[ -z "${SHENG_DIAG_DIR:-}" ] && return 0

	mkdir -p "$SHENG_DIAG_DIR"
	local safe_mod safe_check out_file
	safe_mod="$(sheng_diag_sanitize_name "$mod")"
	safe_check="$(sheng_diag_sanitize_name "$check")"
	out_file="${SHENG_DIAG_DIR}/${safe_mod}__${safe_check}.log"

	{
		printf 'module: %s\n' "$mod"
		printf 'check: %s\n' "$check"
		printf 'reason: %s\n' "$reason"
		printf 'timestamp: %s\n' "$(date -Is)"
		printf '%s\n' '---'
		printf '%s\n' "$snippet"
	} > "$out_file"

	printf '%s' "$out_file"
}

_sheng_diag_save_cmd() {
	local dir="$1" file="$2" use_sudo="$3" cmd="$4"
	if [ "$use_sudo" = "sudo" ]; then
		sheng_sudo "$cmd" > "${dir}/${file}" 2>&1 || true
	else
		sheng_exec "$cmd" > "${dir}/${file}" 2>&1 || true
	fi
}

# Collect a standard sheng diagnostic snapshot into DIR.
sheng_collect_diag() {
	local dir="$1"
	mkdir -p "$dir"

	{
		printf 'timestamp: %s\n' "$(date -Is)"
		printf 'transport: %s\n' "${SHENG_TRANSPORT:-ssh}"
		printf 'host: %s\n' "${SHENG_HOST:-local}"
		printf 'profile: %s\n' "${SHENG_PROFILE:-smoke}"
	} > "${dir}/meta.txt"

	_sheng_diag_save_cmd "$dir" "kernel.txt" exec \
		'uname -a; cat /proc/version 2>/dev/null || true'
	_sheng_diag_save_cmd "$dir" "cmdline.txt" exec \
		'cat /proc/cmdline 2>/dev/null || true'
	_sheng_diag_save_cmd "$dir" "dmesg-err-warn.log" exec \
		'journalctl -b -k -p warning --no-pager -o short-monotonic 2>/dev/null || dmesg --level=err,warn 2>/dev/null || true'
	_sheng_diag_save_cmd "$dir" "failed-units.txt" exec \
		'echo "state: $(systemctl is-system-running 2>&1 || true)"; systemctl --failed --no-legend --plain 2>/dev/null || true'
	_sheng_diag_save_cmd "$dir" "thermal.txt" exec \
		'for z in /sys/class/thermal/thermal_zone*; do [ -d "$z" ] || continue; printf "%s\t%s\t%s\n" "$(basename "$z")" "$(cat "$z/type" 2>/dev/null || echo ?)" "$(cat "$z/temp" 2>/dev/null || echo ?)"; done'
	_sheng_diag_save_cmd "$dir" "clk_summary.txt" sudo \
		'cat /sys/kernel/debug/clk/clk_summary 2>/dev/null || true'
	_sheng_diag_save_cmd "$dir" "drm.txt" exec \
		'for c in /sys/class/drm/card*-*; do [ -d "$c" ] || continue; printf "=== %s ===\n" "$(basename "$c")"; for f in status enabled dpms modes; do [ -r "$c/$f" ] && { printf "%s: " "$f"; tr "\n" " " < "$c/$f"; echo; }; done; done'
	_sheng_diag_save_cmd "$dir" "input.txt" exec \
		'cat /proc/bus/input/devices 2>/dev/null || true'
	_sheng_diag_save_cmd "$dir" "video-camera.txt" exec \
		'for d in /sys/class/video4linux/*; do [ -d "$d" ] || continue; printf "%s\t%s\n" "$(basename "$d")" "$(cat "$d/name" 2>/dev/null || echo ?)"; done; echo "---"; cam -l 2>&1 || true; echo "---"; v4l2-ctl --list-devices 2>&1 || true'
	_sheng_diag_save_cmd "$dir" "suspend_stats.txt" exec \
		'printf "mem_sleep: %s\n" "$(cat /sys/power/mem_sleep 2>/dev/null || echo ?)"; for f in /sys/power/suspend_stats/*; do [ -r "$f" ] || continue; printf "%s: %s\n" "$(basename "$f")" "$(tr "\n" " " < "$f" 2>/dev/null || echo ?)"; done'
	_sheng_diag_save_cmd "$dir" "audio.txt" exec \
		"$(sheng_session_env_snippet)"$'\ncat /proc/asound/cards 2>/dev/null || true; echo "---"; wpctl status 2>&1 || true'
	_sheng_diag_save_cmd "$dir" "deferred_probe.txt" sudo \
		'cat /sys/kernel/debug/devices_deferred 2>/dev/null || true'

	printf 'Diagnostics collected in %s\n' "$dir"
}
