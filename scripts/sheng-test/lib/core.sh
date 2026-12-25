#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-only
#
# Core assertion, timing, status, and machine-readable result helpers for
# scripts/sheng-test/.

set -euo pipefail

: "${SHENG_PROFILE:=smoke}"
: "${SHENG_RESULT_FILE:=}"
: "${SHENG_SUMMARY_FILE:=}"
: "${SHENG_DIAG_DIR:=}"
: "${MOD_ID:=$(basename "${BASH_SOURCE[1]:-$0}" .sh)}"
: "${MOD_ISSUES:=}"

SHENG_CHECKS=0
SHENG_PASS_COUNT=0
SHENG_FAIL_COUNT=0
SHENG_SKIP_COUNT=0
SHENG_WARN_COUNT=0
SHENG_MODULE_START_MS=0

_sheng_now_ms() {
	local ts
	ts="$(date +%s%3N 2>/dev/null || true)"
	case "$ts" in
		''|*[!0-9]*) printf '%s000\n' "$(date +%s)" ;;
		*) printf '%s\n' "$ts" ;;
	esac
}

sheng_json_escape() {
	local s="$1"
	s="${s//\\/\\\\}"
	s="${s//\"/\\\"}"
	s="${s//$'\r'/\\r}"
	s="${s//$'\n'/\\n}"
	s="${s//$'\t'/\\t}"
	s="${s//$'\033'/\\u001b}"
	s="${s//$'\b'/\\b}"
	s="${s//$'\f'/\\f}"
	printf '%s' "$s"
}

sheng_issues_json_array() {
	local raw="${1:-}"
	local out="" item
	local IFS=','
	for item in $raw; do
		item="${item//[[:space:]]/}"
		[ -z "$item" ] && continue
		if [ -n "$out" ]; then
			out+=","
		fi
		case "$item" in
			*[!0-9]*) out+="\"$(sheng_json_escape "$item")\"" ;;
			*) out+="$item" ;;
		esac
	done
	printf '[%s]' "$out"
}

_sheng_emit_result() {
	local status="$1"
	local name="$2"
	local reason="${3:-}"
	local diag_file="${4:-}"
	local dur_ms="${5:-0}"

	[ -z "$SHENG_RESULT_FILE" ] && return 0
	printf '{"module":"%s","check":"%s","status":"%s","reason":"%s","duration_ms":%s,"issues":%s,"diag_file":"%s"}\n' \
		"$(sheng_json_escape "$MOD_ID")" \
		"$(sheng_json_escape "$name")" \
		"$(sheng_json_escape "$status")" \
		"$(sheng_json_escape "$reason")" \
		"$dur_ms" \
		"$(sheng_issues_json_array "$MOD_ISSUES")" \
		"$(sheng_json_escape "$diag_file")" >> "$SHENG_RESULT_FILE"
}

pass() {
	local name="$1"
	local detail="${2:-}"
	SHENG_CHECKS=$((SHENG_CHECKS + 1))
	SHENG_PASS_COUNT=$((SHENG_PASS_COUNT + 1))
	if [ -n "$detail" ]; then
		printf 'PASS %s (%s)\n' "$name" "$detail"
	else
		printf 'PASS %s\n' "$name"
	fi
	_sheng_emit_result "PASS" "$name" "$detail" "" 0
}

fail() {
	local name="$1"
	local reason="$2"
	local snippet="${3:-}"
	local diag_file=""
	SHENG_CHECKS=$((SHENG_CHECKS + 1))
	SHENG_FAIL_COUNT=$((SHENG_FAIL_COUNT + 1))
	printf 'FAIL %s: %s\n' "$name" "$reason"
	if [ -n "$snippet" ] && declare -F sheng_diag_record_failure >/dev/null 2>&1; then
		diag_file="$(sheng_diag_record_failure "$MOD_ID" "$name" "$reason" "$snippet")"
		sed -n '1,6s/^/  | /p' <<< "$snippet"
		if [ -n "$diag_file" ]; then
			printf '  | [diag saved: %s]\n' "$diag_file"
		fi
	fi
	_sheng_emit_result "FAIL" "$name" "$reason" "$diag_file" 0
}

skip() {
	local name="$1"
	local reason="${2:-not applicable}"
	SHENG_CHECKS=$((SHENG_CHECKS + 1))
	SHENG_SKIP_COUNT=$((SHENG_SKIP_COUNT + 1))
	printf 'SKIP %s: %s\n' "$name" "$reason"
	_sheng_emit_result "SKIP" "$name" "$reason" "" 0
}

warn() {
	local name="$1"
	local reason="$2"
	local snippet="${3:-}"
	local diag_file=""
	SHENG_CHECKS=$((SHENG_CHECKS + 1))
	SHENG_WARN_COUNT=$((SHENG_WARN_COUNT + 1))
	printf 'WARN %s: %s\n' "$name" "$reason"
	if [ -n "$snippet" ] && declare -F sheng_diag_record_failure >/dev/null 2>&1; then
		diag_file="$(sheng_diag_record_failure "$MOD_ID" "$name" "$reason" "$snippet")"
		sed -n '1,6s/^/  | /p' <<< "$snippet"
	fi
	_sheng_emit_result "WARN" "$name" "$reason" "$diag_file" 0
}

# check_eq NAME GOT WANT [DIAG]
check_eq() {
	local name="$1" got="$2" want="$3" diag="${4:-}"
	if [ "$got" = "$want" ]; then
		pass "$name"
	else
		fail "$name" "got '$got', want '$want'" "$diag"
	fi
}

# check_ge NAME GOT MIN [DIAG]
check_ge() {
	local name="$1" got="$2" min="$3" diag="${4:-}"
	case "$got" in
		''|*[!0-9-]*)
			fail "$name" "non-integer value '$got' (want >= $min)" "$diag"
			return 0
			;;
	esac
	if [ "$got" -ge "$min" ]; then
		pass "$name" "$got >= $min"
	else
		fail "$name" "got $got, want >= $min" "$diag"
	fi
}

# check_range NAME GOT MIN MAX [DIAG]
check_range() {
	local name="$1" got="$2" min="$3" max="$4" diag="${5:-}"
	case "$got" in
		''|*[!0-9-]*)
			fail "$name" "non-integer value '$got' (want $min..$max)" "$diag"
			return 0
			;;
	esac
	if [ "$got" -ge "$min" ] && [ "$got" -le "$max" ]; then
		pass "$name" "$got in $min..$max"
	else
		fail "$name" "got $got, want $min..$max" "$diag"
	fi
}

# check_contains_fixed NAME HAYSTACK NEEDLE
# Uses literal substring matching (grep -Fq).
check_contains_fixed() {
	local name="$1" haystack="$2" needle="$3"
	if grep -Fq -- "$needle" <<< "$haystack"; then
		pass "$name"
	else
		fail "$name" "missing literal '$needle'" "$haystack"
	fi
}

# check_absent_fixed NAME HAYSTACK NEEDLE
# Uses literal substring matching (grep -Fq).
check_absent_fixed() {
	local name="$1" haystack="$2" needle="$3"
	local matches
	if [ -z "$haystack" ]; then
		pass "$name"
		return 0
	fi
	matches="$(printf '%s\n' "$haystack" | grep -F -- "$needle" || true)"
	if [ -n "$matches" ]; then
		fail "$name" "found forbidden literal '$needle'" "$matches"
	else
		pass "$name"
	fi
}

# check_matches_ere NAME HAYSTACK PATTERN
# Uses POSIX Extended Regular Expression matching (grep -Eq).
check_matches_ere() {
	local name="$1" haystack="$2" pattern="$3"
	if grep -Eq -- "$pattern" <<< "$haystack"; then
		pass "$name"
	else
		fail "$name" "did not match ERE '$pattern'" "$haystack"
	fi
}

# check_absent_ere NAME HAYSTACK PATTERN
# Uses POSIX Extended Regular Expression matching (grep -Eq).
check_absent_ere() {
	local name="$1" haystack="$2" pattern="$3"
	local matches
	if [ -z "$haystack" ]; then
		pass "$name"
		return 0
	fi
	matches="$(printf '%s\n' "$haystack" | grep -E -- "$pattern" || true)"
	if [ -n "$matches" ]; then
		fail "$name" "matched forbidden ERE '$pattern'" "$matches"
	else
		pass "$name"
	fi
}

sheng_has_tag() {
	local tags="${1:-}" target="$2" item
	local IFS=','
	for item in $tags; do
		if [ "${item//[[:space:]]/}" = "$target" ]; then
			return 0
		fi
	done
	return 1
}

sheng_profile_is() {
	[ "$SHENG_PROFILE" = "$1" ]
}

sheng_trim() {
	local s="$1"
	s="${s#"${s%%[![:space:]]*}"}"
	s="${s%"${s##*[![:space:]]}"}"
	printf '%s' "$s"
}

module_init() {
	SHENG_MODULE_START_MS="$(_sheng_now_ms)"
	printf '=== %s ===\n' "$MOD_ID"
}

module_done() {
	local end_ms dur_ms status
	end_ms="$(_sheng_now_ms)"
	dur_ms=$((end_ms - SHENG_MODULE_START_MS))
	[ "$dur_ms" -lt 0 ] && dur_ms=0

	if [ "$SHENG_FAIL_COUNT" -eq 0 ]; then
		status="PASS"
		printf 'MODULE PASS %s (pass=%d fail=%d skip=%d warn=%d, %dms)\n' \
			"$MOD_ID" "$SHENG_PASS_COUNT" "$SHENG_FAIL_COUNT" \
			"$SHENG_SKIP_COUNT" "$SHENG_WARN_COUNT" "$dur_ms"
	else
		status="FAIL"
		printf 'MODULE FAIL %s (pass=%d fail=%d skip=%d warn=%d, %dms)\n' \
			"$MOD_ID" "$SHENG_PASS_COUNT" "$SHENG_FAIL_COUNT" \
			"$SHENG_SKIP_COUNT" "$SHENG_WARN_COUNT" "$dur_ms"
	fi

	if [ -n "$SHENG_SUMMARY_FILE" ]; then
		printf '{"module":"%s","status":"%s","pass":%d,"fail":%d,"skip":%d,"warn":%d,"checks":%d,"duration_ms":%d,"issues":%s}\n' \
			"$(sheng_json_escape "$MOD_ID")" \
			"$status" \
			"$SHENG_PASS_COUNT" \
			"$SHENG_FAIL_COUNT" \
			"$SHENG_SKIP_COUNT" \
			"$SHENG_WARN_COUNT" \
			"$SHENG_CHECKS" \
			"$dur_ms" \
			"$(sheng_issues_json_array "$MOD_ISSUES")" >> "$SHENG_SUMMARY_FILE"
	fi

	if [ "$SHENG_FAIL_COUNT" -eq 0 ]; then
		exit 0
	fi
	exit 1
}
