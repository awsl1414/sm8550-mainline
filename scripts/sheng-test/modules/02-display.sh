#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-only
# Display: DRM DSI connector, KWin Wayland, tracefs DPU CRTC disable check,
# and optional refresh-rate switch regression test.

# shellcheck disable=SC2034
MOD_ID="02-display"
# shellcheck disable=SC2034
MOD_DESC="Display: DRM DSI state, KWin, tracefs dpu_crtc_disable, refresh-rate check"
# shellcheck disable=SC2034
MOD_TAGS="smoke,full,exclusive"
# shellcheck disable=SC2034
MOD_ISSUES="3,4"

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../lib/core.sh
source "$DIR/lib/core.sh"
# shellcheck source=../lib/transport.sh
source "$DIR/lib/transport.sh"
# shellcheck source=../lib/diag.sh
source "$DIR/lib/diag.sh"

module_init

# Dynamically locate the DSI connector instead of hardcoding card0-DSI-1.
dsi_path="$(sheng_exec 'for c in /sys/class/drm/card*-DSI-*; do [ -d "$c" ] || continue; echo "$c"; break; done' 2>/dev/null || true)"
if [ -z "$dsi_path" ]; then
	fail "DSI connector found" "no /sys/class/drm/card*-DSI-* device"
	module_done
fi
pass "DSI connector found" "$(basename "$dsi_path")"

status="$(sheng_exec "cat $(sheng_sh_quote "${dsi_path}/status")" 2>/dev/null || true)"
check_eq "DSI panel connected" "$status" "connected"

mode="$(sheng_exec "head -n1 $(sheng_sh_quote "${dsi_path}/modes")" 2>/dev/null || true)"
check_eq "DSI preferred mode" "$mode" "3048x2032"

kwin="$(sheng_exec_session 'systemctl --user is-active plasma-kwin_wayland.service' 2>/dev/null || true)"
if [ -z "$kwin" ] || [ "$kwin" = "unknown" ]; then
	skip "KWin Wayland active" "no active user systemd session"
else
	check_eq "KWin Wayland active" "$kwin" "active"
fi

# Verify DPU full-modeset count via tracefs (dpu_crtc_disable is a tracepoint,
# NOT a kernel log message). Explicitly SKIP when tracefs/event is unavailable
# or inaccessible rather than returning a false PASS.
trace_window="${SHENG_DPU_TRACE_SECONDS:-1}"
case "$trace_window" in
	''|*[!0-9]*|0)
		fail "DPU trace window valid" "SHENG_DPU_TRACE_SECONDS must be a positive integer (got '${trace_window}')"
		trace_window=1
		;;
esac
trace_script=$(cat <<EOF
set -u
ev=""
for p in \
	/sys/kernel/tracing/events/dpu/dpu_crtc_disable \
	/sys/kernel/tracing/events/drm_msm/dpu_crtc_disable \
	/sys/kernel/debug/tracing/events/dpu/dpu_crtc_disable \
	/sys/kernel/debug/tracing/events/drm_msm/dpu_crtc_disable \
	/sys/kernel/tracing/events/*/dpu_crtc_disable \
	/sys/kernel/debug/tracing/events/*/dpu_crtc_disable; do
	if [ -d "\$p" ] && [ -w "\$p/enable" ]; then
		ev="\$p"
		break
	fi
done
if [ -z "\$ev" ]; then
	echo "STATUS=SKIP"
	echo "REASON=dpu_crtc_disable tracefs event unavailable or not writable"
	exit 0
fi

trace_root="\$(dirname "\$(dirname "\$(dirname "\$ev")")")"
subsys="\$(basename "\$(dirname "\$ev")")"
evname="\$(basename "\$ev")"
inst=""
use_inst=0
if [ -d "\${trace_root}/instances" ] && [ -w "\${trace_root}/instances" ]; then
	inst="\${trace_root}/instances/sheng_dpu_\$\$"
	if mkdir "\$inst" 2>/dev/null && [ -w "\${inst}/events/\${subsys}/\${evname}/enable" ]; then
		use_inst=1
	else
		rmdir "\$inst" 2>/dev/null || true
		inst=""
	fi
fi

if [ "\$use_inst" -eq 1 ]; then
	trap 'echo 0 > "\${inst}/events/\${subsys}/\${evname}/enable" 2>/dev/null || true; rmdir "\$inst" 2>/dev/null || true' EXIT
	echo > "\${inst}/trace" 2>/dev/null || true
	echo 1 > "\${inst}/events/\${subsys}/\${evname}/enable"
	sleep ${trace_window}
	lines="\$(grep -F "dpu_crtc_disable:" "\${inst}/trace" 2>/dev/null || true)"
else
	was_enabled="\$(cat "\$ev/enable" 2>/dev/null || echo 0)"
	trap 'echo "\$was_enabled" > "\$ev/enable" 2>/dev/null || true' EXIT
	echo > "\${trace_root}/trace" 2>/dev/null || true
	echo 1 > "\$ev/enable"
	sleep ${trace_window}
	lines="\$(grep -F "dpu_crtc_disable:" "\${trace_root}/trace" 2>/dev/null || true)"
fi

if [ -n "\$lines" ]; then
	count="\$(printf '%s\n' "\$lines" | wc -l | tr -d ' ')"
else
	count=0
fi
echo "STATUS=OK"
echo "EVENT=\${subsys}/\${evname}"
echo "COUNT=\$count"
if [ -n "\$lines" ]; then
	echo "LINES<<EOF"
	printf '%s\n' "\$lines" | head -n 10
fi
EOF
)

trace_out="$(sheng_sudo "$trace_script" 2>/dev/null || true)"
trace_status="$(printf '%s\n' "$trace_out" | sed -n 's/^STATUS=//p' | head -n1)"
if [ "$trace_status" = "OK" ]; then
	trace_event="$(printf '%s\n' "$trace_out" | sed -n 's/^EVENT=//p' | head -n1)"
	trace_count="$(printf '%s\n' "$trace_out" | sed -n 's/^COUNT=//p' | head -n1)"
	trace_lines="$(printf '%s\n' "$trace_out" | sed -n '/^LINES<<EOF$/,$p' | tail -n +2)"
	check_eq "tracefs ${trace_event} count during window" "${trace_count:-?}" "0" "$trace_lines"
else
	trace_reason="$(printf '%s\n' "$trace_out" | sed -n 's/^REASON=//p' | head -n1)"
	skip "tracefs dpu_crtc_disable check" "${trace_reason:-tracefs access failed or sudo unavailable}"
fi

# In full/stress profiles, inspect available refresh rates and optionally cycle
# through a secondary mode while watching for clk-rcg2 WARN regressions.
if sheng_profile_is "full" || sheng_profile_is "stress"; then
	kscreen_out="$(sheng_exec_session 'command -v kscreen-doctor >/dev/null 2>&1 && kscreen-doctor -o || echo __NO_KSCREEN__' 2>/dev/null | sed $'s/\033\\[[0-9;]*m//g' || true)"
	if [ "$kscreen_out" = "__NO_KSCREEN__" ] || [ -z "$kscreen_out" ]; then
		skip "refresh rate modes check" "kscreen-doctor unavailable or no Wayland session"
	else
		check_matches_ere "kscreen-doctor reports DSI output" "$kscreen_out" 'DSI-'
		modes_line="$(printf '%s\n' "$kscreen_out" | grep -m1 'Modes:' || true)"
		if [ -n "$modes_line" ]; then
			pass "refresh rate modes reported" "$(printf '%s' "$modes_line" | tr '\t' ' ' | tr -s ' ' | cut -c1-120)"
		else
			warn "refresh rate modes reported" "no Modes line in kscreen-doctor output" "$kscreen_out"
		fi

		if [ "${SHENG_DISPLAY_SWITCH:-1}" = "1" ]; then
			# Extract output name, current mode ID (marked with *), and one alt mode
			# sharing the same resolution (different refresh rate).
			switch_info="$(printf '%s\n' "$kscreen_out" | awk '
				/^Output:/ { out=$3 }
				/Modes:/ {
					for (i=1; i<=NF; i++) {
						tok=$i
						if (tok ~ /^[0-9]+:[0-9]+x[0-9]+@[0-9]+(\.[0-9]+)?\*!?$/) {
							cur=tok; sub(/:.*/, "", cur)
							res=tok; sub(/^[0-9]+:/, "", res); sub(/@.*/, "", res)
							cur_res=res
							cur_tok=tok
						}
					}
					for (i=1; i<=NF; i++) {
						tok=$i
						if (tok ~ /^[0-9]+:[0-9]+x[0-9]+@[0-9]+(\.[0-9]+)?!?$/ && tok !~ /\*/) {
							res=tok; sub(/^[0-9]+:/, "", res); sub(/@.*/, "", res)
							id=tok; sub(/:.*/, "", id)
							if (res == cur_res && id != cur && alt == "") {
								alt=id
							}
						}
					}
				}
				END { if (out != "" && cur != "" && alt != "") printf "%s %s %s\n", out, cur, alt }
			')"

			if [ -z "$switch_info" ]; then
				skip "refresh rate switch test" "only one mode at current resolution"
			else
				read -r out_name cur_id alt_id <<< "$switch_info"
				cursor="$(sheng_exec 'journalctl -b -k --show-cursor -n 0 --no-pager 2>/dev/null | sed -n "s/^-- cursor: //p"' 2>/dev/null || true)"
				sw_cmd="trap 'kscreen-doctor output.$(sheng_sh_quote "$out_name").mode.$(sheng_sh_quote "$cur_id") >/dev/null 2>&1 || true' EXIT; kscreen-doctor output.$(sheng_sh_quote "$out_name").mode.$(sheng_sh_quote "$alt_id") >/dev/null 2>&1 && sleep 1 && kscreen-doctor output.$(sheng_sh_quote "$out_name").mode.$(sheng_sh_quote "$cur_id") >/dev/null 2>&1"
				if sheng_exec_session "$sw_cmd" >/dev/null 2>&1; then
					pass "refresh rate switch (${cur_id} -> ${alt_id} -> ${cur_id})"
				else
					fail "refresh rate switch (${cur_id} -> ${alt_id} -> ${cur_id})" "kscreen-doctor returned non-zero"
				fi
				if [ -n "$cursor" ]; then
					delta="$(sheng_exec "journalctl -b -k -p warning --after-cursor=$(sheng_sh_quote "$cursor") --no-pager -o cat" 2>/dev/null || true)"
				else
					delta="$(sheng_exec 'journalctl -b -k -p warning --no-pager -o cat' 2>/dev/null || true)"
				fi
				check_absent_ere "no clk-rcg2 WARN during refresh switch" "$delta" "rcg didn't update its configuration"
			fi
		fi
	fi
fi

module_done
