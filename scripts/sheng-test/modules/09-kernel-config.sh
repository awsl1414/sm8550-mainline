#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-only
# Runtime kernel configuration checks: BTF, THP, zswap, cpuidle governor,
# TCP congestion controls, LSMs, and deferred probe list.

# shellcheck disable=SC2034
MOD_ID="09-kernel-config"
# shellcheck disable=SC2034
MOD_DESC="Kernel runtime: BTF, THP, zswap, teo cpuidle, bbr/cubic, LSM, deferred_probe"
# shellcheck disable=SC2034
MOD_TAGS="readonly,smoke,full"
# shellcheck disable=SC2034
MOD_ISSUES="9"

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../lib/core.sh
source "$DIR/lib/core.sh"
# shellcheck source=../lib/transport.sh
source "$DIR/lib/transport.sh"
# shellcheck source=../lib/diag.sh
source "$DIR/lib/diag.sh"

module_init

btf="$(sheng_exec 'test -r /sys/kernel/btf/vmlinux && echo yes || echo no' 2>/dev/null || true)"
check_eq "kernel BTF readable" "$btf" "yes"

thp="$(sheng_exec 'test -r /sys/kernel/mm/transparent_hugepage/enabled && cat /sys/kernel/mm/transparent_hugepage/enabled || echo __MISSING__' 2>/dev/null || true)"
if [ "$thp" = "__MISSING__" ]; then
	fail "THP sysfs present" "/sys/kernel/mm/transparent_hugepage/enabled missing"
else
	check_contains_fixed "THP mode = madvise" "$thp" "[madvise]"
fi

zswap="$(sheng_exec 'test -r /sys/module/zswap/parameters/enabled && cat /sys/module/zswap/parameters/enabled || echo __MISSING__' 2>/dev/null || true)"
if [ "$zswap" = "__MISSING__" ]; then
	fail "zswap enabled parameter present" "/sys/module/zswap/parameters/enabled missing"
else
	check_matches_ere "zswap enabled = Y" "$zswap" '^[Y1]$'
fi

zswap_shrinker="$(sheng_exec 'test -r /sys/module/zswap/parameters/shrinker_enabled && cat /sys/module/zswap/parameters/shrinker_enabled || echo __MISSING__' 2>/dev/null || true)"
if [ "$zswap_shrinker" = "__MISSING__" ]; then
	fail "zswap shrinker_enabled parameter present" "/sys/module/zswap/parameters/shrinker_enabled missing"
else
	check_matches_ere "zswap shrinker_enabled = Y" "$zswap_shrinker" '^[Y1]$'
fi

gov="$(sheng_exec 'cat /sys/devices/system/cpu/cpuidle/current_governor 2>/dev/null || true' 2>/dev/null || true)"
check_eq "cpuidle governor = teo" "$gov" "teo"

cc="$(sheng_exec 'cat /proc/sys/net/ipv4/tcp_available_congestion_control 2>/dev/null || true' 2>/dev/null || true)"
check_matches_ere "TCP congestion control includes cubic" "$cc" '(^|[[:space:]])cubic([[:space:]]|$)'
check_matches_ere "TCP congestion control includes bbr" "$cc" '(^|[[:space:]])bbr([[:space:]]|$)'

lsm="$(sheng_exec 'cat /sys/kernel/security/lsm 2>/dev/null || true' 2>/dev/null || true)"
check_matches_ere "LSM includes yama" "$lsm" '(^|,)yama(,|$)'
check_matches_ere "LSM includes bpf" "$lsm" '(^|,)bpf(,|$)'

deferred_raw="$(sheng_sudo 'if [ -r /sys/kernel/debug/devices_deferred ]; then echo "__OK__"; cat /sys/kernel/debug/devices_deferred; else echo "__SKIP__"; fi' 2>/dev/null || true)"
deferred_hdr="$(printf '%s\n' "$deferred_raw" | head -n1)"
if [ "$deferred_hdr" = "__OK__" ]; then
	deferred="$(printf '%s\n' "$deferred_raw" | tail -n +2 | sed '/^[[:space:]]*$/d')"
	if [ -z "$deferred" ]; then
		pass "no deferred probes remaining"
	else
		def_cnt="$(printf '%s\n' "$deferred" | wc -l | tr -d '[:space:]')"
		warn "deferred probes remaining" "${def_cnt} device(s) still deferred" "$deferred"
	fi
else
	skip "deferred probes check" "debugfs /sys/kernel/debug/devices_deferred inaccessible"
fi

module_done
