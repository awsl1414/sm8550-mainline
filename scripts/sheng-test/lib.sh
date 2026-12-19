#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-only
#
# Shared helpers for the sheng on-device test modules.
#
# Environment:
#   SHENG_HOST   ssh target (default: logan@192.168.255.155)
#   SHENG_PASS   sudo/ssh password (default: 0000)
#   SHENG_SSH    extra ssh options
#
# Each module prints "PASS <name>" / "FAIL <name>: <reason>" lines and exits
# non-zero if any check failed, so run-all.sh can aggregate the results.

: "${SHENG_HOST:=logan@192.168.255.155}"
: "${SHENG_PASS:=0000}"

# Arrays are used here because word-splitting an option string breaks when the
# caller has set IFS (e.g. to parse a captured output list).
SHENG_SSH_OPTS=(-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=8 -o LogLevel=ERROR)

SHENG_FAILS=0
SHENG_CHECKS=0

sheng_ssh() {
	sshpass -p "$SHENG_PASS" ssh "${SHENG_SSH_OPTS[@]}" "$SHENG_HOST" "$@"
}

# Run a command on the device with sudo, preserving stdout/stderr.  The
# command is base64-encoded so the remote login shell (zsh) cannot mangle it.
sheng_sudo() {
	local b64
	b64="$(printf '%s' "$1" | base64 -w0)"
	sheng_ssh "echo $SHENG_PASS | sudo -S sh -c 'echo $b64 | base64 -d | sh'"
}

pass() {
	SHENG_CHECKS=$((SHENG_CHECKS + 1))
	printf 'PASS %s\n' "$1"
}

fail() {
	SHENG_CHECKS=$((SHENG_CHECKS + 1))
	SHENG_FAILS=$((SHENG_FAILS + 1))
	printf 'FAIL %s: %s\n' "$1" "$2"
}

# check_eq NAME GOT WANT
check_eq() {
	if [ "$2" = "$3" ]; then
		pass "$1"
	else
		fail "$1" "got '$2', want '$3'"
	fi
}

# check_contains NAME HAYSTACK NEEDLE
check_contains() {
	case "$2" in
		*"$3"*) pass "$1" ;;
		*) fail "$1" "missing '$3'" ;;
	esac
}

# check_absent NAME HAYSTACK NEEDLE
check_absent() {
	case "$2" in
		*"$3"*) fail "$1" "found '$3'" ;;
		*) pass "$1" ;;
	esac
}

module_init() {
	printf '=== %s ===\n' "$(basename "$0" .sh)"
}

module_done() {
	if [ "$SHENG_FAILS" -eq 0 ]; then
		printf 'MODULE PASS %s (%d checks)\n' "$(basename "$0" .sh)" "$SHENG_CHECKS"
		exit 0
	else
		printf 'MODULE FAIL %s (%d/%d checks failed)\n' "$(basename "$0" .sh)" "$SHENG_FAILS" "$SHENG_CHECKS"
		exit 1
	fi
}
