#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-only
#
# Run every sheng test module (full regression) and print a summary.
# Usage: scripts/sheng-test/run-all.sh [module ...]

set -u

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
source "$DIR/lib.sh"

if [ "$#" -gt 0 ]; then
	modules=("$@")
else
	modules=()
	for m in "$DIR"/modules/*.sh; do
		modules+=("$m")
	done
fi

passed=0
failed=0
failed_names=()

for m in "${modules[@]}"; do
	if bash "$m"; then
		passed=$((passed + 1))
	else
		failed=$((failed + 1))
		failed_names+=("$(basename "$m" .sh)")
	fi
	echo
done

printf '=== summary ===\n'
printf 'modules passed: %d, failed: %d\n' "$passed" "$failed"
if [ "$failed" -gt 0 ]; then
	printf 'failed modules: %s\n' "${failed_names[*]}"
	exit 1
fi
exit 0
