#!/bin/bash
# set-u: opt-out — SOURCED library; every expansion is guarded, and shell options are the caller's business.
# auto-register: false
#
# (#2668) SSOT for "which repo is this tool call about?"
#
# WHY THIS EXISTS. Claude Code runs a session's hooks in the directory the
# session STARTED in. The tool call itself can work somewhere else: the Bash
# tool keeps its own cwd, so a session that started in one checkout and moved
# into a git worktree, or into another repo, calls its hooks from the start
# checkout while every command runs in the other one. A hook that asks
# `git rev-parse`, reads `.claude/` or runs `gh` without `-R` from its own
# working directory then judges the wrong repo, or the same repo on another
# session's branch. Seen on 2026-12-13 (#2659):
#   - issue-before-code looked claude-workflow-core#2659 up in
#     plex_arr_media_stack and reported it missing;
#   - ship-cycle-guard refused Phase 1 agents for want of a directive that
#     only the start checkout's unrelated branch could emit;
#   - bypass audit rows landed in the start checkout's logs, not the repo the
#     bypassed command ran in.
#
# The payload Claude Code sends every hook carries `.cwd`: the directory the
# call runs in. This lib turns it into a directory (and a repo) so every hook
# resolves it the same way, as _lib/review-base.sh is the one place the review
# base is resolved.
#
# API (each takes the hook's raw payload JSON as $1):
#   call_repo_dir <payload>    echo the call's directory: the payload's `.cwd`
#                              when it names an existing directory, else $PWD
#                              (no payload, no `.cwd`, or one that is gone —
#                              then the hook's own directory is all there is,
#                              exactly as before this lib). Always rc 0.
#   call_repo_enter <payload>  cd into call_repo_dir, so everything after it —
#                              `git rev-parse`, a relative `.claude/` path, `gh`
#                              without -R, and the libs that resolve the repo
#                              from the working directory (hook-ack.sh,
#                              hook-inline-sentinel.sh) — sees the call's repo.
#                              rc 1 (cwd unchanged, message on stderr) when the
#                              directory exists but cannot be entered; the
#                              caller picks its own fail-open or fail-closed.
#                              Once it has moved, it also clears git's
#                              repo-local variables (call_repo_clear_git_env).
#   call_repo_root <payload>   echo the git top level of call_repo_dir; rc 1
#                              outside a repo. Leaves the caller's environment
#                              alone.
#   call_repo_clear_git_env    unset git's repo-local variables (GIT_DIR,
#                              GIT_WORK_TREE, …), for a hook that enters the
#                              call's directory by its own rule instead of
#                              call_repo_enter (ship-cycle-guard.sh). Rc 0.
#   call_repo_session_root     echo the git top level of the directory the
#                              hook STARTED in — the session's start checkout,
#                              where Claude Code runs it — even after
#                              call_repo_enter moved on (it records that
#                              directory in CALL_REPO_START_DIR first, and the
#                              root itself in CALL_REPO_SESSION_ROOT before it
#                              clears git's variables, so the answer is the one
#                              the session's readers get). Falls back to the
#                              directory itself outside a repo. Always rc 0.
#
# SESSION STATE STAYS PUT. Two queues belong to the session, not to whichever
# repo a call happens to work in: the hook-ack queue (_lib/hook-ack.sh, read
# by stale-state-gate.sh and cleared by hook-ack-clear.sh) and the task queue
# (_lib/task-queue.sh). Both resolve their directory through
# call_repo_session_root, so a hook that entered the call's repo still writes
# them where their readers — which never move — look. Following the call
# instead would split one session's queue across every repo it touched.
#
# NOT FOR: SessionStart hooks (their `.cwd` is the start directory itself), and
# hooks that must judge the START checkout on purpose — ship-cycle-guard.sh
# reads `.cwd` itself so a call outside a pipeline branch cannot opt out of its
# gate by changing directory.
#
# Requires jq. Without it `.cwd` cannot be read, and call_repo_dir falls back
# to $PWD: the same answer every hook gave before.

call_repo_dir() {
	local d=""
	if [ -n "${1:-}" ] && command -v jq >/dev/null 2>&1; then
		# A `.cwd` holding a newline is refused while it is still JSON: `$( )`
		# drops a TRAILING newline, which would turn it into another path.
		d=$(printf '%s' "$1" | jq -r '.cwd // empty | if type == "string" and (test("\n") | not) then . else empty end' 2>/dev/null) || d=""
	fi
	if [ -n "$d" ] && [ -d "$d" ]; then
		printf '%s\n' "$d"
	else
		printf '%s\n' "$PWD"
	fi
}

# Git applies GIT_DIR, GIT_WORK_TREE and its other repo-local variables BEFORE
# it looks at the working directory (or at -C), so one inherited from the
# session's environment would keep every lookup on the start repo after a move
# into the call's directory. Clear git's own list of them, as
# scripts/hash-drift.sh and pre-commit-hooks/bats-gate.sh do for their
# cross-repository calls. Only for a call that works somewhere else: in the
# start directory an inherited GIT_DIR (a bare dotfiles repo, say) is the
# session's own choice, and the hook judges there exactly as it always did.
call_repo_clear_git_env() {
	local _v
	for _v in $(git rev-parse --local-env-vars 2>/dev/null); do
		unset "$_v"
	done
}

call_repo_enter() {
	local d
	# Recorded before any move, and only once: a second call must not
	# overwrite the start directory with the call's.
	[ -n "${CALL_REPO_START_DIR:-}" ] || CALL_REPO_START_DIR=$PWD
	d=$(call_repo_dir "${1:-}")
	[ "$d" = "$PWD" ] && return 0
	# The session root, resolved BEFORE the move and the clear below. The
	# readers of session state (stale-state-gate, hook-ack-clear) never move
	# and keep the session's git environment, so this is where they look; one
	# resolved after the clear could differ, and split the session's queues.
	[ -n "${CALL_REPO_SESSION_ROOT:-}" ] || CALL_REPO_SESSION_ROOT=$(call_repo_session_root)
	cd "$d" 2>/dev/null || {
		echo "call-repo: cannot enter the call's directory '$d' — staying in '$PWD'" >&2
		return 1
	}
	call_repo_clear_git_env
}

call_repo_root() {
	local d
	d=$(call_repo_dir "${1:-}")
	(
		[ "$d" = "$PWD" ] || call_repo_clear_git_env
		git -C "$d" rev-parse --show-toplevel 2>/dev/null
	)
}

call_repo_session_root() {
	if [ -n "${CALL_REPO_SESSION_ROOT:-}" ]; then
		printf '%s\n' "$CALL_REPO_SESSION_ROOT"
		return 0
	fi
	local d=${CALL_REPO_START_DIR:-$PWD}
	git -C "$d" rev-parse --show-toplevel 2>/dev/null || printf '%s\n' "$d"
}
