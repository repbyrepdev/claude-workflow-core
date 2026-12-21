#!/bin/bash
# set-u: opt-out — sourced library; inherits the caller's set -u/-e options.
# (#2675, CR on #2709) An exclusive lock held by the kernel on a file
# descriptor, so it ends the moment its holder exits, is killed (even with
# SIGKILL) or closes the descriptor: there is no stale lock to judge by age
# or pid, and so no reclaim, token or mutex that could misjudge a paused
# holder. Tools: flock(1) (util-linux on Linux, Homebrew on macOS), else
# macOS/BSD lockf(1), which locks a descriptor in place when given no
# command. Both work on bash 3.2.
#
#   fd_lock <file> <timeout-seconds>
#     Opens <file> on fd 9, for append: it is never truncated, never
#     deleted, and holds nothing but the lock. Locks it, waiting up to the
#     timeout. rc 0 = held; 75 = the timeout passed (the lock is busy); 2 =
#     no lock tool, or the file cannot be opened. FAIL CLOSED: callers treat
#     anything but 0 as "do not enter". Call it directly, never in $(...):
#     a subshell's fd 9 closes with the subshell, and the lock with it.
#   fd_unlock
#     Closes fd 9, which releases the lock. Exiting does the same.
#
# FD_LOCK_TOOL=flock|lockf forces one tool (tests); the default takes flock
# when it exists, else lockf.
#
# INHERITANCE: a child process inherits fd 9, and the lock lives until every
# copy of the descriptor is closed. While holding the lock, start anything
# long-lived (a background job, a daemon) with 9>&- so it does not keep the
# lock after the caller is gone. Short commands that finish inside the
# critical section are harmless.
fd_lock() {
	local file="${1:-}" timeout="${2:-30}" tool="${FD_LOCK_TOOL:-auto}" rc=0
	if [ -z "$file" ]; then
		echo "fd_lock: no lock file given" >&2
		return 2
	fi
	case "$tool" in
	auto)
		if command -v flock >/dev/null 2>&1; then
			tool=flock
		elif command -v lockf >/dev/null 2>&1; then
			tool=lockf
		else
			tool=""
		fi
		;;
	flock | lockf) command -v "$tool" >/dev/null 2>&1 || tool="" ;;
	*)
		echo "fd_lock: FD_LOCK_TOOL must be flock or lockf, not '$tool'" >&2
		return 2
		;;
	esac
	if [ -z "$tool" ]; then
		echo "fd_lock: neither flock(1) nor lockf(1) is available, so $file cannot be locked — refusing to go on unlocked. Install flock (util-linux; brew install flock on macOS)." >&2
		return 2
	fi
	if ! exec 9>>"$file"; then
		echo "fd_lock: cannot open $file for locking" >&2
		return 2
	fi
	case "$tool" in
	flock) flock -E 75 -w "$timeout" 9 || rc=$? ;;
	lockf) lockf -s -t "$timeout" 9 || rc=$? ;;
	esac
	case "$rc" in
	0) return 0 ;;
	75)
		exec 9>&-
		return 75
		;;
	*)
		exec 9>&-
		echo "fd_lock: $tool failed on $file (rc $rc)" >&2
		return 2
		;;
	esac
}

fd_unlock() {
	exec 9>&-
}
