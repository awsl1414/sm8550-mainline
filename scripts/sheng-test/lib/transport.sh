#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-only
#
# Transport abstraction for scripts/sheng-test/.
#
# Supports three backends selected via SHENG_TRANSPORT:
#   ssh    Remote execution over SSH with optional ControlMaster multiplexing
#          (default when neither --local nor mock is requested).
#   local  Direct execution on the device without SSH.
#   mock   Offline test backend invoking SHENG_MOCK_CMD <exec|sudo> <command>.
#
# Configuration (never hardcoded in source):
#   SHENG_CONFIG          Optional env file (default: ~/.config/sheng-test.env)
#   SHENG_HOST            SSH target, e.g. user@host (required in ssh mode)
#   SHENG_PASS            Optional SSH/sudo password (used via sshpass -e / stdin)
#   SHENG_SSH             Optional extra SSH flags string
#   SHENG_CONTROL_DIR     Optional ControlMaster socket directory (internal)
#   SHENG_CONTROL_SOCKET  Optional ControlMaster socket path (internal)
#   SHENG_MOCK_CMD        Executable hook for mock transport

_sheng_load_config() {
	local cfg="${SHENG_CONFIG:-${HOME:-}/.config/sheng-test.env}"
	if [ "${SHENG_TRANSPORT:-}" = "mock" ] || [ "${SHENG_TRANSPORT:-}" = "local" ]; then
		return 0
	fi
	if [ -n "$cfg" ] && [ "$cfg" != "/dev/null" ] && [ -r "$cfg" ]; then
		# shellcheck disable=SC1090
		source "$cfg"
	fi
}

_sheng_load_config

: "${SHENG_TRANSPORT:=ssh}"
: "${SHENG_HOST:=}"
: "${SHENG_PASS:=}"
: "${SHENG_SSH:=}"
: "${SHENG_MOCK_CMD:=}"
: "${SHENG_CONTROL_DIR:=}"
: "${SHENG_CONTROL_SOCKET:=}"
: "${SHENG_SSH_CONNECT_TIMEOUT:=8}"

SHENG_SSH_BASE_OPTS=(
	-o StrictHostKeyChecking=no
	-o UserKnownHostsFile=/dev/null
	-o "ConnectTimeout=${SHENG_SSH_CONNECT_TIMEOUT}"
	-o LogLevel=ERROR
)

sheng_sh_quote() {
	local s="$1"
	s="${s//\'/\'\\\'\'}"
	printf "'%s'" "$s"
}

_sheng_build_ssh_opts() {
	SHENG_RESOLVED_SSH_OPTS=("${SHENG_SSH_BASE_OPTS[@]}")
	if [ -n "$SHENG_CONTROL_SOCKET" ]; then
		SHENG_RESOLVED_SSH_OPTS+=(
			-o ControlMaster=auto
			-o ControlPersist=120
			-o "ControlPath=${SHENG_CONTROL_SOCKET}"
		)
	fi
	if [ -z "$SHENG_PASS" ]; then
		SHENG_RESOLVED_SSH_OPTS+=(-o BatchMode=yes)
	fi
	if [ -n "$SHENG_SSH" ]; then
		local -a extra=()
		read -r -a extra <<< "$SHENG_SSH"
		SHENG_RESOLVED_SSH_OPTS+=("${extra[@]}")
	fi
}

_sheng_require_ssh_ready() {
	if [ -z "$SHENG_HOST" ]; then
		printf 'ERROR: SHENG_HOST is not set. Export SHENG_HOST=user@host (or configure ~/.config/sheng-test.env), or pass --local.\n' >&2
		return 2
	fi
	if [ -n "$SHENG_PASS" ] && ! command -v sshpass >/dev/null 2>&1; then
		printf 'ERROR: SHENG_PASS is set but sshpass is not installed.\n' >&2
		return 2
	fi
	return 0
}

_sheng_ssh_raw() {
	_sheng_require_ssh_ready || return $?
	_sheng_build_ssh_opts
	if [ -n "$SHENG_PASS" ]; then
		SSHPASS="$SHENG_PASS" sshpass -e ssh "${SHENG_RESOLVED_SSH_OPTS[@]}" "$SHENG_HOST" "$@"
	else
		ssh "${SHENG_RESOLVED_SSH_OPTS[@]}" "$SHENG_HOST" "$@"
	fi
}

sheng_transport_init() {
	if [ "$SHENG_TRANSPORT" != "ssh" ]; then
		return 0
	fi
	_sheng_require_ssh_ready || return $?
	if [ -z "$SHENG_CONTROL_SOCKET" ]; then
		SHENG_CONTROL_DIR="$(mktemp -d "${TMPDIR:-/tmp}/sheng-ssh.XXXXXX")"
		chmod 700 "$SHENG_CONTROL_DIR"
		SHENG_CONTROL_SOCKET="$SHENG_CONTROL_DIR/ctrl"
		export SHENG_CONTROL_DIR SHENG_CONTROL_SOCKET
	fi
	_sheng_build_ssh_opts
	# Establish the master socket once; reuse it across all parallel modules.
	if [ -n "$SHENG_PASS" ]; then
		SSHPASS="$SHENG_PASS" sshpass -e ssh "${SHENG_RESOLVED_SSH_OPTS[@]}" -o ControlMaster=yes -fN "$SHENG_HOST"
	else
		ssh "${SHENG_RESOLVED_SSH_OPTS[@]}" -o ControlMaster=yes -fN "$SHENG_HOST"
	fi
}

sheng_transport_cleanup() {
	if [ "$SHENG_TRANSPORT" = "ssh" ] && [ -n "$SHENG_CONTROL_SOCKET" ]; then
		if [ -S "$SHENG_CONTROL_SOCKET" ]; then
			ssh -o "ControlPath=${SHENG_CONTROL_SOCKET}" -O exit "$SHENG_HOST" >/dev/null 2>&1 || true
		fi
		if [ -n "$SHENG_CONTROL_DIR" ] && [ -d "$SHENG_CONTROL_DIR" ]; then
			rm -rf "$SHENG_CONTROL_DIR"
		fi
		SHENG_CONTROL_SOCKET=""
		SHENG_CONTROL_DIR=""
	fi
}

sheng_exec() {
	local cmd="$1"
	local b64
	case "$SHENG_TRANSPORT" in
		local)
			sh -c "$cmd"
			;;
		mock)
			if [ -z "$SHENG_MOCK_CMD" ]; then
				printf 'ERROR: SHENG_TRANSPORT=mock requires SHENG_MOCK_CMD\n' >&2
				return 2
			fi
			"$SHENG_MOCK_CMD" exec "$cmd"
			;;
		ssh)
			# Base64-encode scripts so a non-POSIX remote login shell (e.g. zsh)
			# cannot alter globbing, quoting, or word splitting.
			b64="$(printf '%s' "$cmd" | base64 | tr -d '\n')"
			_sheng_ssh_raw "printf '%s' $(sheng_sh_quote "$b64") | base64 -d | sh"
			;;
		*)
			printf 'ERROR: unknown SHENG_TRANSPORT=%s\n' "$SHENG_TRANSPORT" >&2
			return 2
			;;
	esac
}

# Execute a command with sudo without putting any password in remote argv.
sheng_sudo() {
	local cmd="$1"
	local b64
	case "$SHENG_TRANSPORT" in
		local)
			if [ "$(id -u)" -eq 0 ]; then
				sh -c "$cmd"
			elif [ -n "$SHENG_PASS" ]; then
				printf '%s\n' "$SHENG_PASS" | sudo -S -p '' sh -c "$cmd"
			else
				sudo -n sh -c "$cmd"
			fi
			;;
		mock)
			if [ -z "$SHENG_MOCK_CMD" ]; then
				printf 'ERROR: SHENG_TRANSPORT=mock requires SHENG_MOCK_CMD\n' >&2
				return 2
			fi
			"$SHENG_MOCK_CMD" sudo "$cmd"
			;;
		ssh)
			b64="$(printf '%s' "$cmd" | base64 | tr -d '\n')"
			if [ -n "$SHENG_PASS" ]; then
				# Go straight to sudo -S -p '' when SHENG_PASS is supplied so we
				# never pollute the journal with "sudo: a password is required"
				# from a failing sudo -n probe.
				printf '%s\n' "$SHENG_PASS" | _sheng_ssh_raw \
					"IFS= read -r _sp; printf '%s\n' \"\$_sp\" | sudo -S -p '' sh -c $(sheng_sh_quote "printf '%s' '$b64' | base64 -d | sh")"
			else
				_sheng_ssh_raw "printf '%s' $(sheng_sh_quote "$b64") | base64 -d | sudo -n sh"
			fi
			;;
		*)
			printf 'ERROR: unknown SHENG_TRANSPORT=%s\n' "$SHENG_TRANSPORT" >&2
			return 2
			;;
	esac
}

# POSIX shell snippet that dynamically discovers the active graphical session's
# XDG_RUNTIME_DIR and WAYLAND_DISPLAY without hardcoding a UID.
sheng_session_env_snippet() {
	cat <<'EOF'
if [ -z "${XDG_RUNTIME_DIR:-}" ] || [ ! -d "${XDG_RUNTIME_DIR:-}" ]; then
	_cur_uid="$(id -u)"
	if [ -d "/run/user/${_cur_uid}" ]; then
		XDG_RUNTIME_DIR="/run/user/${_cur_uid}"
	else
		for _sock in /run/user/*/wayland-[0-9]*; do
			[ -S "$_sock" ] || continue
			XDG_RUNTIME_DIR="$(dirname "$_sock")"
			break
		done
	fi
fi
if [ -z "${WAYLAND_DISPLAY:-}" ] && [ -n "${XDG_RUNTIME_DIR:-}" ]; then
	for _sock in "${XDG_RUNTIME_DIR}"/wayland-[0-9]*; do
		case "$_sock" in
			*.lock) continue ;;
		esac
		[ -S "$_sock" ] || continue
		WAYLAND_DISPLAY="$(basename "$_sock")"
		break
	done
fi
if [ -z "${DBUS_SESSION_BUS_ADDRESS:-}" ] && [ -n "${XDG_RUNTIME_DIR:-}" ] && [ -S "${XDG_RUNTIME_DIR}/bus" ]; then
	DBUS_SESSION_BUS_ADDRESS="unix:path=${XDG_RUNTIME_DIR}/bus"
fi
export XDG_RUNTIME_DIR WAYLAND_DISPLAY DBUS_SESSION_BUS_ADDRESS
EOF
}

sheng_exec_session() {
	local cmd="$1"
	sheng_exec "$(sheng_session_env_snippet)"$'\n'"$cmd"
}
