#!/usr/bin/env bash
# Focused helper: run only DNF via run0 (default root, optional run0 -u <user> per target).
# Prints process lines so you can compare e.g. systemd_run_t on run0 vs rpm_t on dnf.
#
# IMPORTANT: Do not pass a multiline script as `run0 sh -c '…'`. systemd/run0 flattens
# newlines in the command line, which breaks the shell script (you see one long line and
# odd `?` characters). We run a temp file with bash instead.
#
# Usage (as root):
#   RUN0_DNF_CMD="dnf update" sudo ./test-run0-dnf-labels.sh
#   RUN0_DNF_CMD="dnf update" sudo ./test-run0-dnf-labels.sh run0t_a run0t_b
#
# run0 -u <user> runs the payload as that UID (not root). dnf update / install need root,
# so they will refuse with "requires superuser privileges". For -u targets use read-only
# commands instead, e.g. RUN0_DNF_CMD='dnf repolist' or 'dnf check-update'.
#
# Small transaction (stays visible in ps longer):
#   RUN0_DNF_CMD="dnf install -y setools-console" sudo ./test-run0-dnf-labels.sh run0t_a
#
# Very fast "dnf update" exits before a single sleep; we poll in parallel (see RUN0_SNAPSHOT_*).
#   RUN0_SNAPSHOT_POLL=0.01 RUN0_SNAPSHOT_MAX_POLLS=800 sudo ./test-run0-dnf-labels.sh
#
# Create test users first (idempotent):
#   sudo ./test-run0-regression.sh --setup-users

set -euo pipefail

_script_dir=$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)
_regression_setup="${_script_dir}/test-run0-regression.sh"

if [[ "${EUID}" -ne 0 ]]; then
	echo "Run as root (sudo)."
	exit 1
fi

if ! command -v run0 >/dev/null 2>&1; then
	echo "run0 not in PATH."
	exit 1
fi

RUN0_DNF_CMD=${RUN0_DNF_CMD:-dnf update}
RUN0_SNAPSHOT_POLL=${RUN0_SNAPSHOT_POLL:-0.02}
RUN0_SNAPSHOT_MAX_POLLS=${RUN0_SNAPSHOT_MAX_POLLS:-500}
export RUN0_DNF_CMD RUN0_SNAPSHOT_POLL RUN0_SNAPSHOT_MAX_POLLS

_DNF_SNAPSHOT_SCRIPT=$(mktemp /tmp/run0-dnf-labels.XXXXXX.sh) || exit 1
# run0 -u <non-root> runs the payload as that user; they must be able to read this file.
chmod 644 "${_DNF_SNAPSHOT_SCRIPT}"
trap 'rm -f "${_DNF_SNAPSHOT_SCRIPT}"' EXIT

cat >"${_DNF_SNAPSHOT_SCRIPT}" <<'INNER_EOF'
#!/usr/bin/env bash
set +e
_poll=${RUN0_SNAPSHOT_POLL:-0.02}
_maxp=${RUN0_SNAPSHOT_MAX_POLLS:-500}

# Avoid piping through grep -E '...bash...': the pattern text ends up in grep's argv and matches initrc_t lines.
_ps_interesting() {
	ps -eZ ww 2>/dev/null | awk '
		{
			L = tolower($0)
			if ($0 ~ /[[:space:]](\/usr\/bin\/|\/bin\/)?(grep|awk)[[:space:]]/) next
			if ($0 ~ /systemd_run_t:.*[[:space:]]run0[[:space:]]/) { print; next }
			if ($0 ~ /rpm_t:/ && L ~ /dnf|platform-python|python/) { print; next }
			if (L ~ /\/usr\/bin\/dnf|\/bin\/dnf|dnf-3|libdnf|hawkey/ && L !~ /run0-dnf-labels/) { print; next }
			if ($0 ~ /initrc_t:/ && $0 ~ /run0-dnf-labels\.[A-Za-z0-9]+\.sh/) print
		}
	'
}

# Same style as manual `ps axlZ | grep dnf` (no grep: avoid matching our own argv).
_ps_axlZ_dnf() {
	echo "=== ps axlZ (run0 / rpm_t+dnf / real dnf path / [dnf]) ==="
	ps axlZ 2>/dev/null | awk '
		$0 ~ /[[:space:]](\/usr\/bin\/|\/bin\/)?awk[[:space:]]/ { next }
		/run0/ { print; next }
		/rpm_t:/ && /dnf/ { print; next }
		/\/usr\/bin\/dnf|\/bin\/dnf/ { print; next }
		/\[dnf\]/ { print }
	' || true
}

# True package-manager dnf in cmdline (not this helper script name run0-dnf-labels.*.sh).
_is_dnf_cmdline() {
	local lc=${1,,}
	[[ ${lc} == *run0-dnf-labels* ]] && return 1
	[[ ${lc} == */usr/bin/dnf* || ${lc} == */bin/dnf* || ${lc} == *dnf-3* || ${lc} == *libdnf* || ${lc} == *hawkey* ]] && return 0
	[[ ${lc} == *platform-python* && ${lc} == *dnf* ]] && return 0
	return 1
}

_proc_labeled() {
	local d pid ctx cmd
	echo "=== /proc (attr/current + cmdline): run0 / payload / real dnf ==="
	for d in /proc/[0-9]*; do
		[[ -r "${d}/attr/current" ]] || continue
		pid="${d#/proc/}"
		[[ "${pid}" =~ ^[0-9]+$ ]] || continue
		ctx=$(tr -d '\0' <"${d}/attr/current" 2>/dev/null) || continue
		cmd=$(tr '\0' ' ' <"${d}/cmdline" 2>/dev/null)
		[[ -z "${cmd}" ]] && continue
		if [[ ${cmd} == *run0* || ${cmd} == *run0-dnf-labels* ]]; then
			printf '%s  pid=%s  %s\n' "${ctx}" "${pid}" "${cmd}"
			continue
		fi
		if _is_dnf_cmdline "${cmd}"; then
			printf '%s  pid=%s  %s\n' "${ctx}" "${pid}" "${cmd}"
		fi
	done
}

_dump_pid_tree() {
	local root=$1
	local indent=${2:-}
	local c ctx cl
	[[ -z "${root}" || ! -r "/proc/${root}/attr/current" ]] && return 0
	ctx=$(tr -d '\0' <"/proc/${root}/attr/current" 2>/dev/null) || return 0
	cl=$(tr '\0' ' ' <"/proc/${root}/cmdline" 2>/dev/null)
	printf '%sjob pid %s  %s\n' "${indent}" "${root}" "${ctx}"
	printf '%s  cmdline: %s\n' "${indent}" "${cl}"
	if command -v pgrep >/dev/null 2>&1; then
		for c in $(pgrep -P "${root}" 2>/dev/null); do
			_dump_pid_tree "${c}" "  ${indent}"
		done
	fi
}

_children_of_payload_bash() {
	local ppid=$1
	local c ctx cl
	echo "children of payload bash (pid ${ppid}):"
	if ! command -v pgrep >/dev/null 2>&1; then
		echo "  (no pgrep)"
		return 0
	fi
	while read -r c; do
		[[ -z "${c}" ]] && continue
		[[ -r "/proc/${c}/attr/current" ]] || continue
		ctx=$(tr -d '\0' <"/proc/${c}/attr/current" 2>/dev/null) || continue
		cl=$(tr '\0' ' ' <"/proc/${c}/cmdline" 2>/dev/null)
		printf '  pid=%s  %s\n      %s\n' "${c}" "${ctx}" "${cl}"
	done < <(pgrep -P "${ppid}" 2>/dev/null || true)
}

_snapf=$(mktemp) || exit 1
trap 'rm -f "${_snapf}"' EXIT

_poll_append() {
	local tag=$1
	{
		echo ""
		echo "--- ${tag} ---"
		echo "dnf_pid=${dnf_pid} alive=$(kill -0 "${dnf_pid}" 2>/dev/null && echo yes || echo no)"
		echo "payload bash pid=${_payload_pid} (initrc_t script)"
		_dump_pid_tree "${dnf_pid}" ""
		_children_of_payload_bash "${_payload_pid}"
		_ps_interesting
		_ps_axlZ_dnf
	} >>"${_snapf}" 2>&1
}

_payload_pid=$$
eval "$RUN0_DNF_CMD" &
dnf_pid=$!

# First sample immediately: dnf often exits before any "sleep" in the main thread.
_poll_append "immediate (same moment as \$! assigned)"

(
	_n=0
	while [[ ${_n} -lt ${_maxp} ]]; do
		kill -0 "${dnf_pid}" 2>/dev/null || exit 0
		sleep "${_poll}"
		_poll_append "async poll ${_n}"
		_n=$((_n + 1))
	done
) &
_snapper=$!

wait "${dnf_pid}"
dnf_rc=$?

kill "${_snapper}" 2>/dev/null || true
wait "${_snapper}" 2>/dev/null || true

_poll_append "after wait (stale /proc possible)"

echo "=== snapshots while dnf ran (poll ${_poll}s, max ${_maxp}) ==="
cat "${_snapf}"
rm -f "${_snapf}"
trap - EXIT

echo ""
echo "=== final ps (same filter) ==="
_ps_interesting
_ps_axlZ_dnf
_proc_labeled

echo ""
echo "=== dnf exit code: ${dnf_rc} ==="
exit "${dnf_rc}"
INNER_EOF

run_one() {
	local label=$1
	shift
	local -a run0_cmd=(run0)
	while [[ $# -gt 0 ]]; do
		run0_cmd+=("$1")
		shift
	done
	run0_cmd+=(/usr/bin/bash "${_DNF_SNAPSHOT_SCRIPT}")

	echo "############################################################"
	echo "## TARGET: ${label}"
	printf '## COMMAND:'
	for _w in "${run0_cmd[@]}"; do
		printf ' %q' "${_w}"
	done
	printf '\n'
	echo "############################################################"
	"${run0_cmd[@]}"
	echo ""
}

echo "RUN0_DNF_CMD=${RUN0_DNF_CMD}"
echo "RUN0_SNAPSHOT_POLL=${RUN0_SNAPSHOT_POLL} RUN0_SNAPSHOT_MAX_POLLS=${RUN0_SNAPSHOT_MAX_POLLS}"
echo "snapshot script: ${_DNF_SNAPSHOT_SCRIPT}"
echo "SELinux: $(getenforce 2>/dev/null || echo unknown)"
if [[ $# -gt 0 ]]; then
	echo "run0 -u targets from args: $*"
	echo "If accounts are missing on this host, create them with:"
	if [[ -f "${_regression_setup}" ]]; then
		echo "  sudo ${_regression_setup} --setup-users"
	else
		echo "  sudo …/policy/modules/admin/test-run0-regression.sh --setup-users"
	fi
fi
echo ""

run_one "run0 (default uid 0 — no -u)"

_ran_u_targets=0
_skipped_users=()
for u in "$@"; do
	if [[ -z "${u}" ]]; then
		continue
	fi
	if ! id "${u}" >/dev/null 2>&1; then
		_skipped_users+=("${u}")
		echo "Skip unknown user: ${u} (no such account on this system)" >&2
		continue
	fi
	run_one "run0 -u ${u}" -u "${u}"
	_ran_u_targets=1
done

if [[ ${#_skipped_users[@]} -gt 0 ]]; then
	echo "" >&2
	echo "Skipped ${#_skipped_users[@]} unknown user(s): ${_skipped_users[*]}" >&2
	echo "Create run0t_reg, run0t_a, run0t_b (and fix home labels) with:" >&2
	if [[ -f "${_regression_setup}" ]]; then
		echo "  sudo ${_regression_setup} --setup-users" >&2
	else
		echo "  sudo …/test-run0-regression.sh --setup-users" >&2
	fi
fi

if [[ $# -gt 0 && ${_ran_u_targets} -eq 0 ]]; then
	echo "" >&2
	echo "No run0 -u tests ran (all given usernames unknown). Exiting 1." >&2
	exit 1
fi

if [[ $# -eq 0 ]]; then
	echo "Tip: pass test users to also run run0 -u <user>, e.g.:"
	echo "  RUN0_DNF_CMD='dnf update' sudo $0 run0t_a run0t_b"
fi
