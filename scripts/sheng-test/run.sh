#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-only
#
# Unified scheduler CLI for scripts/sheng-test/.
# Usage: scripts/sheng-test/run.sh [options] [module ...]

set -euo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/core.sh
source "$DIR/lib/core.sh"
# shellcheck source=lib/transport.sh
source "$DIR/lib/transport.sh"
# shellcheck source=lib/diag.sh
source "$DIR/lib/diag.sh"

PROFILE="smoke"
PROFILE_EXPLICIT=0
ISSUE_FILTER=""
MODULES_FILTER=""
TAGS_FILTER=""
SKIP_TAGS=""
JOBS=4
FAIL_FAST=0
DRY_RUN=0
DO_LIST=0
REPORT_JSON=""
DIAG_DIR=""
COLLECT_DIAG_DIR=""
SUSPEND_CYCLES=""
POSITIONAL=()

usage() {
	cat <<'EOF'
Usage: scripts/sheng-test/run.sh [options] [module ...]

Options:
  --list                  List all modules with tags, issues, and description
  --profile <name>        Profile: readonly | smoke | full | stress (default: smoke)
  --issue <id[,id...]>    Run only modules linked to the given issue ID(s)
  --modules <m1,m2>       Run only specified module IDs/names/paths
  --tags <t1,t2>          Require modules to have at least one listed tag
  --skip-tags <t1,t2>     Exclude modules having any listed tag
  -j, --jobs <N>          Max parallel jobs for readonly modules (default: 4)
  --cycles <N>            Override suspend cycle count (05-suspend)
  --local                 Run directly on the sheng device (no SSH)
  --fail-fast             Stop scheduling further modules after first failure
  --dry-run               Print execution plan without connecting to device
  --report-json <file>    Write machine-readable JSON report to <file>
  --diag-dir <dir>        Save failure diagnostic snippets under <dir>
  --collect-diag <dir>    Collect a standard diagnostic snapshot and exit
  -h, --help              Show this help
EOF
}

require_arg() {
	if [ "$2" -lt 2 ]; then
		printf 'ERROR: option %s requires an argument\n' "$1" >&2
		usage >&2
		exit 2
	fi
}

while [ "$#" -gt 0 ]; do
	case "$1" in
		--list) DO_LIST=1; shift ;;
		--profile) require_arg "$1" "$#"; PROFILE="$2"; PROFILE_EXPLICIT=1; shift 2 ;;
		--issue) require_arg "$1" "$#"; ISSUE_FILTER="$2"; shift 2 ;;
		--modules) require_arg "$1" "$#"; MODULES_FILTER="$2"; shift 2 ;;
		--tags) require_arg "$1" "$#"; TAGS_FILTER="$2"; shift 2 ;;
		--skip-tags) require_arg "$1" "$#"; SKIP_TAGS="$2"; shift 2 ;;
		-j|--jobs) require_arg "$1" "$#"; JOBS="$2"; shift 2 ;;
		--cycles) require_arg "$1" "$#"; SUSPEND_CYCLES="$2"; shift 2 ;;
		--local) SHENG_TRANSPORT="local"; shift ;;
		--fail-fast) FAIL_FAST=1; shift ;;
		--dry-run) DRY_RUN=1; shift ;;
		--report-json) require_arg "$1" "$#"; REPORT_JSON="$2"; shift 2 ;;
		--diag-dir) require_arg "$1" "$#"; DIAG_DIR="$2"; shift 2 ;;
		--collect-diag) require_arg "$1" "$#"; COLLECT_DIAG_DIR="$2"; shift 2 ;;
		-h|--help) usage; exit 0 ;;
		--) shift; POSITIONAL+=("$@"); break ;;
		-*)
			printf 'ERROR: unknown option: %s\n' "$1" >&2
			usage >&2
			exit 2
			;;
		*) POSITIONAL+=("$1"); shift ;;
	esac
done

case "$PROFILE" in
	readonly|smoke|full|stress) ;;
	*)
		printf 'ERROR: invalid profile %q (expected readonly|smoke|full|stress)\n' "$PROFILE" >&2
		exit 2
		;;
esac

case "$JOBS" in
	''|*[!0-9]*|0)
		printf 'ERROR: --jobs must be a positive integer (got %q)\n' "$JOBS" >&2
		exit 2
		;;
esac

export SHENG_TRANSPORT SHENG_PROFILE="$PROFILE"
[ -n "$SUSPEND_CYCLES" ] && export SHENG_SUSPEND_CYCLES="$SUSPEND_CYCLES"
[ -n "$DIAG_DIR" ] && export SHENG_DIAG_DIR="$DIAG_DIR"

# Extract a top-level metadata string assignment (MOD_ID="...") without sourcing.
parse_meta() {
	local file="$1" key="$2"
	sed -n "s/^${key}=\"\([^\"]*\)\".*/\1/p" "$file" | head -n1
}

# Load metadata for all modules in deterministic sorted order.
ALL_FILES=()
ALL_IDS=()
ALL_TAGS=()
ALL_ISSUES=()
ALL_DESCS=()

for f in "$DIR"/modules/*.sh; do
	[ -f "$f" ] || continue
	id="$(parse_meta "$f" MOD_ID)"
	[ -z "$id" ] && id="$(basename "$f" .sh)"
	tags="$(parse_meta "$f" MOD_TAGS)"
	issues="$(parse_meta "$f" MOD_ISSUES)"
	desc="$(parse_meta "$f" MOD_DESC)"
	ALL_FILES+=("$f")
	ALL_IDS+=("$id")
	ALL_TAGS+=("$tags")
	ALL_ISSUES+=("$issues")
	ALL_DESCS+=("$desc")
done

if [ "$DO_LIST" -eq 1 ]; then
	printf '%-18s %-30s %-10s %s\n' "MODULE" "TAGS" "ISSUES" "DESCRIPTION"
	printf '%-18s %-30s %-10s %s\n' "------" "----" "------" "-----------"
	for i in "${!ALL_IDS[@]}"; do
		printf '%-18s %-30s %-10s %s\n' \
			"${ALL_IDS[$i]}" "${ALL_TAGS[$i]}" "${ALL_ISSUES[$i]}" "${ALL_DESCS[$i]}"
	done
	exit 0
fi

if [ -n "$COLLECT_DIAG_DIR" ]; then
	sheng_transport_init
	trap sheng_transport_cleanup EXIT
	sheng_collect_diag "$COLLECT_DIAG_DIR"
	exit 0
fi

csv_matches_any() {
	local haystack_csv="$1" wanted_csv="$2"
	local w h
	local IFS=','
	for w in $wanted_csv; do
		w="$(sheng_trim "$w")"
		[ -z "$w" ] && continue
		for h in $haystack_csv; do
			h="$(sheng_trim "$h")"
			if [ "$h" = "$w" ]; then
				return 0
			fi
		done
	done
	return 1
}

matches_module_selector() {
	local file="$1" id="$2" selector_csv="$3"
	local base sel
	base="$(basename "$file" .sh)"
	local IFS=','
	for sel in $selector_csv; do
		sel="$(sheng_trim "$sel")"
		[ -z "$sel" ] && continue
		if [ "$sel" = "$id" ] || [ "$sel" = "$base" ] || [ "$sel" = "$(basename "$file")" ] || [ "$sel" = "$file" ]; then
			return 0
		fi
		# Allow short numeric prefix match, e.g. "01" -> "01-boot-log".
		if [[ "$id" == "${sel}-"* ]]; then
			return 0
		fi
	done
	return 1
}

# Build combined explicit module selector from --modules and positional args.
COMBINED_MODS="$MODULES_FILTER"
if [ "${#POSITIONAL[@]}" -gt 0 ]; then
	for p in "${POSITIONAL[@]}"; do
		if [ -n "$COMBINED_MODS" ]; then
			COMBINED_MODS+=",${p}"
		else
			COMBINED_MODS="$p"
		fi
	done
fi

PARALLEL_IDX=()
SERIAL_IDX=()

for i in "${!ALL_IDS[@]}"; do
	f="${ALL_FILES[$i]}"
	id="${ALL_IDS[$i]}"
	tags="${ALL_TAGS[$i]}"
	issues="${ALL_ISSUES[$i]}"

	if [ -n "$COMBINED_MODS" ]; then
		matches_module_selector "$f" "$id" "$COMBINED_MODS" || continue
	fi

	if [ -n "$ISSUE_FILTER" ]; then
		csv_matches_any "$issues" "$ISSUE_FILTER" || continue
	fi

	# Profile filtering: apply when --profile was explicitly given, OR when
	# neither --modules nor --issue was specified.
	if [ "$PROFILE_EXPLICIT" -eq 1 ] || { [ -z "$COMBINED_MODS" ] && [ -z "$ISSUE_FILTER" ]; }; then
		sheng_has_tag "$tags" "$PROFILE" || continue
	fi

	if [ -n "$TAGS_FILTER" ]; then
		csv_matches_any "$tags" "$TAGS_FILTER" || continue
	fi

	if [ -n "$SKIP_TAGS" ]; then
		if csv_matches_any "$tags" "$SKIP_TAGS"; then
			continue
		fi
	fi

	if sheng_has_tag "$tags" "readonly" && ! sheng_has_tag "$tags" "exclusive" && ! sheng_has_tag "$tags" "destructive"; then
		PARALLEL_IDX+=("$i")
	else
		SERIAL_IDX+=("$i")
	fi
done

TOTAL_SELECTED=$(( ${#PARALLEL_IDX[@]} + ${#SERIAL_IDX[@]} ))
if [ "$TOTAL_SELECTED" -eq 0 ]; then
	printf 'No modules matched selection (profile=%s, issues=%s, modules=%s, tags=%s).\n' \
		"$PROFILE" "${ISSUE_FILTER:-*}" "${COMBINED_MODS:-*}" "${TAGS_FILTER:-*}" >&2
	exit 1
fi

if [ "$DRY_RUN" -eq 1 ]; then
	printf 'Plan (profile=%s, jobs=%d, transport=%s):\n' "$PROFILE" "$JOBS" "$SHENG_TRANSPORT"
	printf 'Parallel pool (%d):\n' "${#PARALLEL_IDX[@]}"
	for i in "${PARALLEL_IDX[@]}"; do
		printf '  [parallel] %-18s tags=%s issues=%s\n' "${ALL_IDS[$i]}" "${ALL_TAGS[$i]}" "${ALL_ISSUES[$i]}"
	done
	printf 'Serial queue (%d):\n' "${#SERIAL_IDX[@]}"
	for i in "${SERIAL_IDX[@]}"; do
		printf '  [serial]   %-18s tags=%s issues=%s\n' "${ALL_IDS[$i]}" "${ALL_TAGS[$i]}" "${ALL_ISSUES[$i]}"
	done
	exit 0
fi

RUN_TMP="$(mktemp -d "${TMPDIR:-/tmp}/sheng-run.XXXXXX")"
RESULT_FILE="${RUN_TMP}/results.jsonl"
SUMMARY_FILE="${RUN_TMP}/summary.jsonl"
: > "$RESULT_FILE"
: > "$SUMMARY_FILE"
export SHENG_RESULT_FILE="$RESULT_FILE"
export SHENG_SUMMARY_FILE="$SUMMARY_FILE"

RUN_START_MS="$(_sheng_now_ms)"

_run_cleanup() {
	sheng_transport_cleanup
	rm -rf "$RUN_TMP"
}
trap _run_cleanup EXIT

if [ "$SHENG_TRANSPORT" = "ssh" ]; then
	sheng_transport_init
fi

MOD_PASSED=0
MOD_FAILED=0
FAILED_NAMES=()
STOP_EARLY=0

_record_mod_outcome() {
	local id="$1" rc="$2"
	if [ "$rc" -eq 0 ]; then
		MOD_PASSED=$((MOD_PASSED + 1))
	else
		MOD_FAILED=$((MOD_FAILED + 1))
		FAILED_NAMES+=("$id")
		if [ "$FAIL_FAST" -eq 1 ]; then
			STOP_EARLY=1
		fi
	fi
}

# 1. Run parallel readonly pool (bounded by JOBS).
if [ "${#PARALLEL_IDX[@]}" -gt 0 ]; then
	declare -a active_pids=()
	declare -a active_idx=()
	declare -a active_out=()
	declare -a active_rc=()

	# Launch with per-module temp result/summary files to avoid concurrent write tearing.
	launch_one() {
		local idx="$1"
		local f="${ALL_FILES[$idx]}"
		local id="${ALL_IDS[$idx]}"
		local out="${RUN_TMP}/${id}.out"
		local res="${RUN_TMP}/${id}.results.jsonl"
		local sum="${RUN_TMP}/${id}.summary.jsonl"
		local rcf="${RUN_TMP}/${id}.rc"
		(
			set +e
			SHENG_RESULT_FILE="$res" SHENG_SUMMARY_FILE="$sum" bash "$f" >"$out" 2>&1
			echo "$?" > "$rcf"
		) &
		active_pids+=("$!")
		active_idx+=("$idx")
		active_out+=("$out")
		active_rc+=("$rcf")
	}

	# Batch launch up to JOBS at a time; print output in deterministic order.
	next=0
	total_p="${#PARALLEL_IDX[@]}"
	while [ "$next" -lt "$total_p" ] && [ "$STOP_EARLY" -eq 0 ]; do
		active_pids=()
		active_idx=()
		active_out=()
		active_rc=()
		batch=0
		while [ "$next" -lt "$total_p" ] && [ "$batch" -lt "$JOBS" ]; do
			launch_one "${PARALLEL_IDX[$next]}"
			next=$((next + 1))
			batch=$((batch + 1))
		done
		for k in "${!active_pids[@]}"; do
			wait "${active_pids[$k]}" || true
			idx="${active_idx[$k]}"
			id="${ALL_IDS[$idx]}"
			rc="$(cat "${active_rc[$k]}" 2>/dev/null || echo 1)"
			[ -f "${active_out[$k]}" ] && cat "${active_out[$k]}"
			[ -f "${RUN_TMP}/${id}.results.jsonl" ] && cat "${RUN_TMP}/${id}.results.jsonl" >> "$RESULT_FILE"
			[ -f "${RUN_TMP}/${id}.summary.jsonl" ] && cat "${RUN_TMP}/${id}.summary.jsonl" >> "$SUMMARY_FILE"
			echo
			_record_mod_outcome "$id" "$rc"
		done
	done
fi

# 2. Run serial queue sequentially.
for i in "${SERIAL_IDX[@]}"; do
	[ "$STOP_EARLY" -eq 1 ] && break
	f="${ALL_FILES[$i]}"
	id="${ALL_IDS[$i]}"
	set +e
	bash "$f"
	rc=$?
	set -e
	echo
	_record_mod_outcome "$id" "$rc"
done

RUN_END_MS="$(_sheng_now_ms)"
TOTAL_MS=$((RUN_END_MS - RUN_START_MS))
[ "$TOTAL_MS" -lt 0 ] && TOTAL_MS=0

# Aggregate summary table & per-issue status via python3 if available (fallback to plain).
if command -v python3 >/dev/null 2>&1; then
	python3 - "$SUMMARY_FILE" "$RESULT_FILE" "$PROFILE" "$SHENG_TRANSPORT" "$TOTAL_MS" "$REPORT_JSON" <<'PY'
import json
import os
import sys
from collections import defaultdict

summary_path, result_path, profile, transport, total_ms, report_path = sys.argv[1:7]
total_ms = int(total_ms)

summaries = []
with open(summary_path, "r", encoding="utf-8") as f:
    for line in f:
        line = line.strip()
        if line:
            summaries.append(json.loads(line))

checks = []
with open(result_path, "r", encoding="utf-8") as f:
    for line in f:
        line = line.strip()
        if line:
            checks.append(json.loads(line))

print("=== summary ===")
print(f"{'MODULE':<18} {'STATUS':<6} {'PASS':>4} {'FAIL':>4} {'SKIP':>4} {'WARN':>4} {'TIME':>9}")
print(f"{'-'*18} {'-'*6} {'-'*4} {'-'*4} {'-'*4} {'-'*4} {'-'*9}")
tot_p = tot_f = tot_s = tot_w = 0
for s in summaries:
    tot_p += s["pass"]
    tot_f += s["fail"]
    tot_s += s["skip"]
    tot_w += s["warn"]
    print(f"{s['module']:<18} {s['status']:<6} {s['pass']:>4} {s['fail']:>4} {s['skip']:>4} {s['warn']:>4} {s['duration_ms']:>7}ms")
print(f"{'TOTAL':<18} {'FAIL' if tot_f else 'PASS':<6} {tot_p:>4} {tot_f:>4} {tot_s:>4} {tot_w:>4} {total_ms:>7}ms")

issue_mods = defaultdict(list)
issue_status = {}
for s in summaries:
    for iss in s.get("issues", []):
        key = str(iss)
        issue_mods[key].append(s["module"])
        cur = issue_status.setdefault(key, "PASS")
        if s["status"] == "FAIL":
            issue_status[key] = "FAIL"
        elif s["warn"] > 0 and cur == "PASS":
            issue_status[key] = "WARN"

if issue_mods:
    print()
    print("=== by issue ===")
    for iss in sorted(issue_mods.keys(), key=lambda x: int(x) if x.isdigit() else 9999):
        print(f"Issue #{iss:<3} {issue_status[iss]:<5} ({', '.join(issue_mods[iss])})")

if report_path:
    report = {
        "profile": profile,
        "transport": transport,
        "duration_ms": total_ms,
        "totals": {
            "modules_total": len(summaries),
            "modules_passed": sum(1 for s in summaries if s["status"] == "PASS"),
            "modules_failed": sum(1 for s in summaries if s["status"] == "FAIL"),
            "pass": tot_p,
            "fail": tot_f,
            "skip": tot_s,
            "warn": tot_w,
        },
        "issues": {
            iss: {"status": issue_status[iss], "modules": issue_mods[iss]}
            for iss in sorted(issue_mods.keys(), key=lambda x: int(x) if x.isdigit() else 9999)
        },
        "modules": summaries,
        "checks": checks,
    }
    parent = os.path.dirname(report_path)
    if parent:
        os.makedirs(parent, exist_ok=True)
    with open(report_path, "w", encoding="utf-8") as f:
        json.dump(report, f, indent=2, ensure_ascii=False)
        f.write("\n")
    print(f"\nJSON report written to {report_path}")
PY
else
	printf '=== summary ===\n'
	printf 'modules passed: %d, failed: %d, time: %dms\n' "$MOD_PASSED" "$MOD_FAILED" "$TOTAL_MS"
	if [ -n "$REPORT_JSON" ]; then
		printf 'WARN: python3 unavailable; skipping --report-json (%s)\n' "$REPORT_JSON" >&2
	fi
fi

if [ "$MOD_FAILED" -gt 0 ]; then
	printf 'failed modules: %s\n' "${FAILED_NAMES[*]}"
	exit 1
fi
exit 0
