#!/usr/bin/env bash
set -euo pipefail

# run0/systemd_run regression helper
# - Runs tests in permissive mode
# - Prints each command and observed SELinux context
# - Shows fresh AVCs after each step
#
# VM / fresh host (as root): create dedicated test users, then run tests:
#   sudo ./test-run0-regression.sh --setup-users
#   sudo ./test-run0-regression.sh run0t_reg run0t_a run0t_b
#   INVOKE_FROM_USERS=run0t_reg sudo ./test-run0-regression.sh run0t_reg run0t_a run0t_b
#
# Usage:
#   sudo ./test-run0-regression.sh --setup-users
#                    Create users run0t_reg, run0t_a, run0t_b (idempotent), then exit.
#
#   sudo ./test-run0-regression.sh [regular_user] [run0_target_user ...]
#
#   regular_user   — for section 4 (systemctl --user / systemd-run --user).
#                    Omit to auto-detect (logname). Use "" to keep auto-detect
#                    but still pass run0 targets, e.g.:
#                    sudo ./test-run0-regression.sh '' alice nobody
#
#   Extra args     — each is tested with: run0 -u <user> … (see section 1b).
#
# Optional environment:
#   RUN0_EXTRA_TARGETS="u1 u2"   — more -u targets (merged with positional extras).
#   INVOKE_FROM_USERS="u1 u2"    — run `su - u -c 'run0 …'` if policy allows (section 1c).
#   RUN0_DNF_CMD="dnf update"    — with --dnf-user-test only (default: dnf help).
#
# Focused DNF test under different run0 -u targets (exits after this block):
#   sudo ./test-run0-regression.sh --dnf-user-test run0t_a run0t_b nobody
#   RUN0_DNF_CMD="dnf update" sudo ./test-run0-regression.sh --dnf-user-test run0t_reg
#
# Complex probes (passwd, polkit, D-Bus): see test-run0-complex.sh in this directory.

# Accounts created by --setup-users (names unlikely to clash with distro users).
RUN0T_REG_USER="run0t_reg"
RUN0T_USER_A="run0t_a"
RUN0T_USER_B="run0t_b"

SETUP_USERS_ONLY=0
DNF_USER_TEST_ONLY=0
DNF_USER_TEST_USERS=()
FILTERED_ARGS=()
_args=("$@")
_i=0
while [[ ${_i} -lt ${#_args[@]} ]]; do
	_a="${_args[${_i}]}"
	case "${_a}" in
	--setup-users)
		SETUP_USERS_ONLY=1
		_i=$((_i + 1))
		;;
	--dnf-user-test)
		DNF_USER_TEST_ONLY=1
		_i=$((_i + 1))
		while [[ ${_i} -lt ${#_args[@]} ]]; do
			DNF_USER_TEST_USERS+=("${_args[${_i}]}")
			_i=$((_i + 1))
		done
		;;
	*)
		FILTERED_ARGS+=("${_a}")
		_i=$((_i + 1))
		;;
	esac
done
set -- "${FILTERED_ARGS[@]}"

if [[ "${EUID}" -ne 0 ]]; then
	echo "This script must run as root."
	exit 1
fi

ensure_run0_test_users() {
	local u hd
	for u in "${RUN0T_REG_USER}" "${RUN0T_USER_A}" "${RUN0T_USER_B}"; do
		if id "${u}" >/dev/null 2>&1; then
			echo "User already exists: ${u}"
		else
			useradd -m -s /bin/bash "${u}"
			echo "Created user: ${u} (/home/${u}, /bin/bash)"
		fi
	done
	if command -v restorecon >/dev/null 2>&1; then
		for u in "${RUN0T_REG_USER}" "${RUN0T_USER_A}" "${RUN0T_USER_B}"; do
			hd="$(getent passwd "${u}" | cut -d: -f6)"
			if [[ -n "${hd}" && -d "${hd}" ]]; then
				restorecon -RF "${hd}" 2>/dev/null || true
			fi
		done
		echo "restorecon applied on test user home dirs (if SELinux tools present)."
	fi
	if command -v loginctl >/dev/null 2>&1; then
		if loginctl enable-linger "${RUN0T_REG_USER}" 2>/dev/null; then
			echo "loginctl enable-linger ${RUN0T_REG_USER} (helps systemctl --user when not logged in on console)."
		fi
	fi
}

if [[ "${SETUP_USERS_ONLY}" -eq 1 ]]; then
	echo "== Creating run0 regression test users (idempotent)"
	ensure_run0_test_users
	echo
	echo "Next (full suite with those users):"
	echo "  sudo ${0} ${RUN0T_REG_USER} ${RUN0T_USER_A} ${RUN0T_USER_B}"
	echo "Optional (su -> run0 from the regular test account):"
	echo "  INVOKE_FROM_USERS=${RUN0T_REG_USER} sudo ${0} ${RUN0T_REG_USER} ${RUN0T_USER_A} ${RUN0T_USER_B}"
	echo "Focused DNF under run0 -u <user>:"
	echo "  RUN0_DNF_CMD='dnf update' sudo ${0} --dnf-user-test ${RUN0T_REG_USER} ${RUN0T_USER_A}"
	exit 0
fi

if ! command -v run0 >/dev/null 2>&1; then
	echo "run0 not found in PATH."
	exit 1
fi

if ! command -v ausearch >/dev/null 2>&1; then
	echo "ausearch not found in PATH."
	exit 1
fi

REGULAR_USER=""
RUN0_TARGETS=()
if [[ $# -ge 1 ]]; then
	REGULAR_USER="$1"
	shift
	RUN0_TARGETS=( "$@" )
fi

if [[ -n "${RUN0_EXTRA_TARGETS:-}" ]]; then
	read -r -a _env_rt <<< "${RUN0_EXTRA_TARGETS}"
	RUN0_TARGETS=( "${_env_rt[@]}" "${RUN0_TARGETS[@]}" )
fi

if [[ -z "${REGULAR_USER}" ]]; then
	# Best-effort auto-detect a non-root interactive user.
	CANDIDATE_USER="$(logname 2>/dev/null || true)"
	if [[ -n "${CANDIDATE_USER}" && "${CANDIDATE_USER}" != "root" ]]; then
		REGULAR_USER="${CANDIDATE_USER}"
	fi
fi

# Concatenate inside `sh -c '… '"${_SNIPPET_FULL_CTX}"' …'` so it runs in the *child* shell (run0 / su / plain sh).
# shellcheck disable=SC2016
_SNIPPET_FULL_CTX='echo "=== id (full) ==="; id; echo "=== ps -eZ (full, wide) ==="; ps -eZ ww 2>/dev/null || ps -eZ; echo "=== end ps ==="'

# su - user -c is non-interactive: no pam_systemd session, so systemctl --user needs explicit user bus
# (works with loginctl enable-linger and /run/user/<uid>/bus).
# shellcheck disable=SC2016
_USER_SYSTEMD_ENV='export XDG_RUNTIME_DIR=/run/user/$(id -u); export DBUS_SESSION_BUS_ADDRESS=unix:path=${XDG_RUNTIME_DIR}/bus; '

ORIG_MODE="$(getenforce || true)"

restore_mode() {
	if [[ -n "${ORIG_MODE}" ]]; then
		echo
		echo "== Restoring SELinux mode to: ${ORIG_MODE}"
		setenforce "${ORIG_MODE}" >/dev/null 2>&1 || true
	fi
}
trap restore_mode EXIT

print_avc_since_now() {
	echo "-- AVCs since now:"
	ausearch -m avc -ts now -i >/tmp/run0-avc.out 2>/tmp/run0-avc.err || true

	# ausearch can return non-zero for "no matches"; classify by output text.
	if [[ -s /tmp/run0-avc.out ]]; then
		if grep -q -E 'no matches|<no matches>' /tmp/run0-avc.out; then
			echo "<no matches>"
		else
			cat /tmp/run0-avc.out
		fi
	else
		if [[ -s /tmp/run0-avc.err ]]; then
			echo "<ausearch error>"
			cat /tmp/run0-avc.err
		else
			echo "<no matches>"
		fi
	fi
}

run_step() {
	local title="$1"
	shift
	echo
	echo "============================================================"
	echo "STEP: ${title}"
	echo "COMMAND: $*"
	echo "ROOT CONTEXT: $(id -Z)"
	"$@"
	print_avc_since_now
}

echo "== Switching SELinux to permissive mode"
setenforce 0
echo "Current mode: $(getenforce)"

if [[ "${DNF_USER_TEST_ONLY}" -eq 1 ]]; then
	if [[ ${#DNF_USER_TEST_USERS[@]} -eq 0 ]]; then
		echo "Usage: sudo ${0} --dnf-user-test <user> [user ...]"
		echo "Optional: RUN0_DNF_CMD='dnf update'   (default: dnf help)"
		exit 1
	fi
	_dnf_cmd="${RUN0_DNF_CMD:-dnf help}"
	echo
	echo "== DNF-focused run0 -u tests (RUN0_DNF_CMD=${_dnf_cmd})"
	for _du in "${DNF_USER_TEST_USERS[@]}"; do
		if ! id "${_du}" >/dev/null 2>&1; then
			echo "Skipping unknown user: ${_du}"
			continue
		fi
		run_step "run0 -u ${_du}: ${_dnf_cmd} + ps | dnf" \
			run0 -u "${_du}" sh -c 'echo "run0 -u $(id -un)  id -Z: $(id -Z)"; echo "=== '"${_dnf_cmd}"' ==="; '"${_dnf_cmd}"'; echo "=== ps axlZ | grep [d]nf ==="; ps axlZ 2>/dev/null | grep -E "[d]nf" || true; echo "=== ps -eZww | grep [d]nf ==="; ps -eZww 2>/dev/null | grep -E "[d]nf" || true'
	done
	echo
	echo "DNF user-targeted run finished."
	exit 0
fi

if [[ ${#RUN0_TARGETS[@]} -gt 0 ]]; then
	echo
	echo "== run0 -u targets: ${RUN0_TARGETS[*]}"
fi
if [[ -n "${INVOKE_FROM_USERS:-}" ]]; then
	echo "== INVOKE_FROM_USERS: ${INVOKE_FROM_USERS}"
fi

echo
echo "== 1) run0 expected path checks (root invokes, default target user)"
run_step "run0 context check" run0 sh -c 'echo "RUN0 CONTEXT: $(id -Z)"; '"${_SNIPPET_FULL_CTX}"''
run_step "run0 dnf update" run0 sh -c 'echo "RUN0 CONTEXT: $(id -Z)"; '"${_SNIPPET_FULL_CTX}"'; exec dnf update'
run_step "run0 sleep 1" run0 sh -c 'echo "RUN0 CONTEXT: $(id -Z)"; '"${_SNIPPET_FULL_CTX}"'; exec sleep 1'
run_step "run0 systemctl status sshd" run0 sh -c 'echo "RUN0 CONTEXT: $(id -Z)"; '"${_SNIPPET_FULL_CTX}"'; exec systemctl --no-pager status sshd'

echo
echo "== 1b) run0 as different *target* users (-u / --user)"
if [[ ${#RUN0_TARGETS[@]} -eq 0 ]]; then
	echo "No extra usernames passed; skipping. Example (after: sudo $0 --setup-users):"
	echo "  sudo $0 ${RUN0T_REG_USER} ${RUN0T_USER_A} ${RUN0T_USER_B}"
	echo "Or with system users: sudo $0 ${REGULAR_USER:-yourlogin} nobody postfix"
	echo "Or: RUN0_EXTRA_TARGETS=\"nobody\" sudo $0"
else
	for tu in "${RUN0_TARGETS[@]}"; do
		if ! id "${tu}" >/dev/null 2>&1; then
			echo "Skipping unknown user: ${tu}"
			continue
		fi
		run_step "run0 -u ${tu} (full id + ps, sleep)" \
			run0 -u "${tu}" sh -c 'echo "RUN0 CONTEXT: $(id -Z)"; '"${_SNIPPET_FULL_CTX}"'; exec sleep 1'
	done
fi

echo
echo "== 1c) run0 invoked from other *login* users (su), if allowed"
if [[ -z "${INVOKE_FROM_USERS:-}" ]]; then
	echo "Not set; skipping. Example:"
	echo "  INVOKE_FROM_USERS=\"${RUN0T_REG_USER}\" sudo $0 ${RUN0T_REG_USER} ${RUN0T_USER_A} ${RUN0T_USER_B}"
else
	read -r -a _inv <<< "${INVOKE_FROM_USERS}"
	for u in "${_inv[@]}"; do
		[[ -n "${u}" ]] || continue
		if ! id "${u}" >/dev/null 2>&1; then
			echo "Skipping unknown user: ${u}"
			continue
		fi
		run_step "su - ${u} -> run0 (full id + ps)" \
			su - "${u}" -c 'command -v run0 >/dev/null 2>&1 || { echo "no run0 in PATH"; exit 0; }; run0 /bin/sh -c '"'"'echo "RUN0_CONTEXT: $(id -Z)"; echo "=== id (full) ==="; id; echo "=== ps -eZ (full, wide) ==="; ps -eZ ww 2>/dev/null || ps -eZ; echo "=== end ps ==="'"'"'' \
			|| echo "(su/run0 failed for ${u} — often expected if only root may elevate)"
	done
fi

echo
echo "== 2) verify transition behavior around dnf (same full dump as other run0 steps)"
run_step \
	"run0 context + process labels (full ps -eZ, id)" \
	run0 sh -c 'echo "RUN0 CONTEXT: $(id -Z)"; '"${_SNIPPET_FULL_CTX}"''

echo
echo "== 3) baseline checks without run0"
run_step "plain shell context check" sh -c 'echo "PLAIN CONTEXT: $(id -Z)"; '"${_SNIPPET_FULL_CTX}"''
run_step "plain dnf update" sh -c 'echo "PLAIN CONTEXT: $(id -Z)"; '"${_SNIPPET_FULL_CTX}"'; exec dnf update'
run_step "plain sleep 1" sh -c 'echo "PLAIN CONTEXT: $(id -Z)"; '"${_SNIPPET_FULL_CTX}"'; exec sleep 1'
run_step "plain systemctl status sshd" sh -c 'echo "PLAIN CONTEXT: $(id -Z)"; '"${_SNIPPET_FULL_CTX}"'; exec systemctl --no-pager status sshd'

echo
echo "== 4) ensure normal user manager unchanged"
if [[ -n "${REGULAR_USER}" ]]; then
	echo "Using regular_user: ${REGULAR_USER}"
	run_step "systemctl --user status (${REGULAR_USER})" \
		su - "${REGULAR_USER}" -c ''"${_USER_SYSTEMD_ENV}"'echo "USER CONTEXT (login shell): $(id -Z)"; '"${_SNIPPET_FULL_CTX}"'; systemctl --user --no-pager status'
	run_step "systemd-run --user (full id + ps in unit) (${REGULAR_USER})" \
		su - "${REGULAR_USER}" -c ''"${_USER_SYSTEMD_ENV}"'echo "USER CONTEXT (login shell): $(id -Z)"; '"${_SNIPPET_FULL_CTX}"'; systemd-run --user --wait /usr/bin/sh -c '"'"'echo "IN-UNIT CONTEXT: $(id -Z)"; echo "=== id (full) ==="; id; echo "=== ps -eZ (full, wide) ==="; ps -eZ ww 2>/dev/null || ps -eZ; echo "=== end ps ==="'"'"''
	run_step "systemd-run --user sleep (${REGULAR_USER})" \
		su - "${REGULAR_USER}" -c ''"${_USER_SYSTEMD_ENV}"'echo "USER CONTEXT (login shell): $(id -Z)"; '"${_SNIPPET_FULL_CTX}"'; systemd-run --user --wait /usr/bin/sh -c '"'"'echo "IN-UNIT CONTEXT: $(id -Z)"; echo "=== id (full) ==="; id; echo "=== ps -eZ (full, wide) ==="; ps -eZ ww 2>/dev/null || ps -eZ; echo "=== end ps ==="; exec sleep 1'"'"''
else
	echo "Could not auto-detect a non-root regular_user; skipping --user checks."
	echo "On a VM run first: sudo $0 --setup-users"
	echo "Then: sudo $0 ${RUN0T_REG_USER} ${RUN0T_USER_A} ${RUN0T_USER_B}"
fi

echo
echo "All requested checks finished."
