#!/usr/bin/env bash
set -euo pipefail

# run0 / systemd_run — complex-flow probes (passwd, polkit, D-Bus, systemd helpers)
#
# These steps exercise chains beyond "run0 dnf …" (chkpwd, polkit, ask-password
# agent, PID 1 D-Bus). Many are expected to emit AVCs in enforcing until policy
# covers auth_domtrans_chkpwd, systemd_passwd_agent_domtrans, policykit_*, init_*.
#
# Usage:
#   sudo ./test-run0-complex.sh              # permissive, full suite
#   sudo ./test-run0-complex.sh --enforcing # do not switch to permissive (stricter)
#   sudo ./test-run0-complex.sh --help
#
# Optional:
#   RUN0_BIN=run0              # default: run0 from PATH
#   COMPLEX_SKIP_DBUS=1        # skip system D-Bus send test
#   COMPLEX_SKIP_PKEXEC=1      # skip pkexec probe (avoids polkit agent in some setups)
#
# Interpreting id -Z inside the run0 scope:
#   You may see system_u:system_r:initrc_t (or systemd_run_t) depending on how the
#   transient unit is labeled and which policy is loaded; compare to plain run0 dnf.
#
# See also: test-run0-regression.sh, support/run0-pam-test.md ("Simple vs complex").

RUN0_BIN="${RUN0_BIN:-run0}"

# Avoid systemd pager, OSC color queries to the terminal, and minimal PATH in scopes.
export SYSTEMD_PAGER=cat
export SYSTEMD_COLORS=false
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

ORIG_MODE=""
SHOW_HELP=0
ENFORCING_ONLY=0
_args=("$@")
_i=0
while [[ ${_i} -lt ${#_args[@]} ]]; do
	case "${_args[${_i}]}" in
	--help|-h)
		SHOW_HELP=1
		_i=$((_i + 1))
		;;
	--enforcing)
		ENFORCING_ONLY=1
		_i=$((_i + 1))
		;;
	*)
		echo "Unknown option: ${_args[${_i}]}" >&2
		echo "Use: sudo $0 [--enforcing]   or   sudo $0 --help" >&2
		exit 1
		;;
	esac
done

if [[ "${SHOW_HELP}" -eq 1 ]]; then
	sed -n '1,25p' "$0" | sed -n '/^#/p'
	exit 0
fi

if [[ "${EUID}" -ne 0 ]]; then
	echo "This script must run as root."
	exit 1
fi

if ! command -v "${RUN0_BIN}" >/dev/null 2>&1; then
	echo "${RUN0_BIN} not found in PATH."
	exit 1
fi

if ! command -v ausearch >/dev/null 2>&1; then
	echo "ausearch not found in PATH."
	exit 1
fi

ORIG_MODE="$(getenforce || true)"

restore_mode() {
	if [[ -n "${ORIG_MODE}" && "${ENFORCING_ONLY}" -eq 0 ]]; then
		echo
		echo "== Restoring SELinux mode to: ${ORIG_MODE}"
		setenforce "${ORIG_MODE}" >/dev/null 2>&1 || true
	fi
}
trap restore_mode EXIT

print_avc_since_now() {
	local out=/tmp/run0-complex-avc.out
	local err=/tmp/run0-complex-avc.err
	echo "-- AVCs (last ~2m, then filter this step; empty if audit quiet):"
	# -ts now is racy with fast steps; -ts recent covers a short window on recent audit.
	if ausearch -m avc -ts recent -i >"${out}" 2>"${err}" || ausearch -m avc -ts today -i >"${out}" 2>"${err}"; then
		:
	else
		true
	fi
	if [[ -s "${out}" ]] && ! grep -q -E 'no matches|<no matches>' "${out}"; then
		tail -n 40 "${out}"
	elif [[ -s /var/log/audit/audit.log ]] 2>/dev/null; then
		tail -n 15 /var/log/audit/audit.log | grep -E 'type=AVC|type=USER_AVC' || echo "<no recent AVC lines in audit.log tail>"
	else
		if [[ -s "${err}" ]]; then
			echo "(ausearch: )"
			cat "${err}"
		else
			echo "<no matches or audit unavailable>"
		fi
	fi
}

run_step() {
	local title="$1"
	shift
	echo
	echo "============================================================"
	echo "STEP: ${title}"
	printf 'COMMAND:'
	printf ' %q' "$@"
	echo
	echo "ROOT CONTEXT: $(id -Z)"
	"$@" || true
	print_avc_since_now
}

# Transient units often get a minimal environment: set PATH inside the scope so
# /usr/bin/dbus-send, /usr/sbin/pkexec, etc. resolve (matches policy expectations).
# shellcheck disable=SC2016
_SNIPPET_CTX='export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"; echo "=== id -Z ==="; id -Z; echo "=== id ==="; id'

echo "== run0 complex-flow probe suite"
echo "RUN0_BIN=${RUN0_BIN}"
if command -v semodule >/dev/null 2>&1; then
	echo "Loaded systemd_run policy (if empty, rebuild/reload): $(semodule -l 2>/dev/null | grep -E '^systemd_run' || echo '<none>')"
fi
echo "If AVCs for systemd_passwd_agent_t + user_tmp_t or systemd_run_t signal persist, reload the policy module that contains systemd_signal_passwd_agent + user_tmp dir allows (see systemd_run.te)."
if [[ "${ENFORCING_ONLY}" -eq 1 ]]; then
	echo "Mode: leaving SELinux as-is ($(getenforce 2>/dev/null || echo unknown))"
else
	echo "== Switching SELinux to permissive (use --enforcing to skip)"
	setenforce 0
	echo "Current mode: $(getenforce)"
fi

# --- passwd stack (no password change; help / status only) ---
run_step "run0: passwd --help" \
	"${RUN0_BIN}" sh -c "${_SNIPPET_CTX}; command -v passwd >/dev/null && passwd --help || echo no-passwd-binary"

run_step "run0: passwd -S root (status only, may fail on minimal images)" \
	"${RUN0_BIN}" sh -c "${_SNIPPET_CTX}; command -v passwd >/dev/null && passwd -S root 2>&1 || true"

run_step "run0: getent shadow root (first field only)" \
	"${RUN0_BIN}" sh -c "${_SNIPPET_CTX}; getent shadow root 2>/dev/null | cut -d: -f1 || true"

# --- chkpwd (often invoked by PAM; binary may be missing) ---
run_step "run0: unix_chkpwd / chkpwd presence" \
	"${RUN0_BIN}" sh -c "${_SNIPPET_CTX}; for b in /usr/sbin/unix_chkpwd /sbin/unix_chkpwd /usr/sbin/chkpwd; do [[ -x \"\$b\" ]] && echo \"found: \$b\" && \"\$b\" --help 2>&1 | head -2 && break; done || echo no-unix_chkpwd"

# --- systemd ask-password agent (version/help only) ---
run_step "run0: systemd-tty-ask-password-agent --help" \
	"${RUN0_BIN}" sh -c "${_SNIPPET_CTX}; command -v systemd-tty-ask-password-agent >/dev/null && systemd-tty-ask-password-agent --help 2>&1 | head -15 || echo no-agent"

# --- system D-Bus (read-only introspection-style) ---
if [[ -z "${COMPLEX_SKIP_DBUS:-}" ]]; then
	run_step "run0: dbus-send GetId (system bus)" \
		"${RUN0_BIN}" sh -c "${_SNIPPET_CTX}; _db=/usr/bin/dbus-send; [[ -x \${_db} ]] || _db=/bin/dbus-send; if [[ -x \${_db} ]]; then \"\${_db}\" --print-reply --system --dest=org.freedesktop.DBus /org/freedesktop/DBus org.freedesktop.DBus.GetId 2>&1 | head -8; else echo no-dbus-send; fi"
else
	echo
	echo "== Skipping D-Bus test (COMPLEX_SKIP_DBUS set)"
fi

# --- polkit / pkexec (non-interactive where possible) ---
if [[ -z "${COMPLEX_SKIP_PKEXEC:-}" ]]; then
	run_step "run0: pkexec --version / pkcheck --version" \
		"${RUN0_BIN}" sh -c "${_SNIPPET_CTX}; (/usr/sbin/pkexec --version 2>&1 || /usr/bin/pkexec --version 2>&1 || echo no-pkexec); (/usr/sbin/pkcheck --version 2>&1 || /usr/bin/pkcheck --version 2>&1 || echo no-pkcheck) | head -6"
	# Short timeout: may block waiting for agent on some desktops.
	run_step "run0: timeout 5 pkexec /usr/bin/true (may fail without polkit session)" \
		timeout 5 "${RUN0_BIN}" sh -c "${_SNIPPET_CTX}; if [[ -x /usr/sbin/pkexec ]]; then /usr/sbin/pkexec /usr/bin/true 2>&1; elif [[ -x /usr/bin/pkexec ]]; then /usr/bin/pkexec /usr/bin/true 2>&1; else echo pkexec-not-installed; fi"
	echo "(non-zero exit or pkexec hang/timeout is common without an active polkit agent)"
else
	echo
	echo "== Skipping pkexec probe (COMPLEX_SKIP_PKEXEC set)"
fi

# --- systemd / logind (read-only) ---
run_step "run0: systemctl is-system-running" \
	"${RUN0_BIN}" sh -c "${_SNIPPET_CTX}; systemctl is-system-running 2>&1 || true"

run_step "run0: systemctl show -p LogLevel systemd" \
	"${RUN0_BIN}" sh -c "${_SNIPPET_CTX}; systemctl show -p LogLevel systemd 2>&1 | head -5 || true"

run_step "run0: loginctl list-sessions (head)" \
	"${RUN0_BIN}" sh -c "${_SNIPPET_CTX}; command -v loginctl >/dev/null && loginctl list-sessions --no-legend 2>&1 | head -5 || echo no-loginctl"

# --- package / file tools sometimes chained with run0 ---
run_step "run0: rpm -q selinux-policy-targeted 2>/dev/null || rpm -q policycoreutils 2>/dev/null || rpm -qa | head -1" \
	"${RUN0_BIN}" sh -c "${_SNIPPET_CTX}; rpm -q selinux-policy-targeted 2>/dev/null || rpm -q policycoreutils 2>/dev/null || rpm -qa 2>/dev/null | head -1 || echo no-rpm"

run_step "run0: dnf --version (no transaction)" \
	"${RUN0_BIN}" sh -c "${_SNIPPET_CTX}; if command -v dnf5 >/dev/null 2>&1; then dnf5 --version | head -3; elif command -v dnf >/dev/null 2>&1; then dnf --version | head -3; else echo no-dnf; fi"

echo
echo "== Complex probe suite finished."
echo "Review AVC lines above; in enforcing, expect failures until policy covers:"
echo "  auth_domtrans_chkpwd, systemd_passwd_agent_domtrans, policykit_*, init_*, dbus, …"
echo "See support/run0-pam-test.md and policy/modules/admin/systemd_run.te optional_policy blocks."
