#!/usr/bin/env bats
# covers: _lib/call-repo.sh hooks/lint-gate-bash.sh hooks/phase0.5-before-cr.sh hooks/phase0.5-before-phase1.sh hooks/phase1-before-cr.sh hooks/pre-merge-cr-comments-gate.sh hooks/issue-before-code.sh hooks/ship-cycle-director-gate.sh hooks/ship-cycle-guard.sh hooks/bash-safety-write-guard.sh hooks/lint-dispatch.sh hooks/test-sh-scope-nudge.sh hooks/recreate-baseline-gate.sh hooks/memory-guard.sh hooks/skip-env-approval-gate.sh hooks/monitor-misuse-block.sh hooks/edit-corruption-pretooluse-guard.sh hooks/stop-uncommitted-changes.sh
#
# (#2668) Claude Code runs a session's hooks in the directory the session
# STARTED in. The tool call can work somewhere else — a git worktree, another
# repo — and the payload's `.cwd` says where. Every hook here decides by the
# state of "this repo" (its branch, HEAD, logs, config, the PR it is on), so
# each one is run the way production runs it when the two differ:
#
#   process cwd  = repo A   (where the session started)
#   payload .cwd = repo B   (where the call works)
#
# and a git/gh shim records the directory every lookup resolved in. The hook
# passes when it looked at B, at least once, and never at A. Before #2668 each
# of these resolved in A.
#
# The bypass rows and the per-repo files (memory-guard's rules, skip
# approvals, uncommitted changes) are checked by what lands where.

load ../assert

setup() {
	PLUGIN=$(cd "${BATS_TEST_DIRNAME}/../../.." && pwd -P)
	TEST_TMP=$(mktemp -d -t callrepo.XXXXXX) || return 1
	# PHYSICAL paths: git reports /private/var/..., mktemp /var/... on macOS.
	TEST_TMP=$(cd "$TEST_TMP" && pwd -P) || return 1
	A="$TEST_TMP/a"
	B="$TEST_TMP/b"
	CALLS="$TEST_TMP/calls.log"
	_mkrepo "$A" || return 1
	_mkrepo "$B" || return 1
	mkdir -p "$TEST_TMP/home/.claude" "$TEST_TMP/shim"
	local real_git
	real_git=$(command -v git) || return 1
	# The shim applies -C the way git does, records where the call resolved,
	# then hands the ORIGINAL argv to the real git.
	cat >"$TEST_TMP/shim/git" <<SH
#!/bin/bash
start=\$PWD
args=("\$@")
while [ \$# -gt 0 ]; do
	case "\$1" in
	-C) cd "\$2" 2>/dev/null; shift 2 ;;
	-c) shift 2 ;;
	*) break ;;
	esac
done
printf 'git\t%s\t%s\n' "\$(pwd -P)" "\${args[*]}" >>"$CALLS"
cd "\$start" 2>/dev/null
exec "$real_git" "\${args[@]}"
SH
	# gh and every external reviewer CLI a hook might start: record, never
	# touch the network.
	local b
	for b in gh copilot gemini codex coderabbit claude; do
		printf '#!/bin/bash\nprintf "%s\\t%%s\\t%%s\\n" "$(pwd -P)" "$*" >>"%s"\nexit 1\n' "$b" "$CALLS" >"$TEST_TMP/shim/$b"
	done
	chmod +x "$TEST_TMP/shim/"*
}

teardown() {
	case "${TEST_TMP:-}" in
	*/callrepo.*) rm -rf "$TEST_TMP" ;;
	esac
}

_mkrepo() { # $1 = dir: a repo on a pipeline-shaped branch with one commit ahead of main
	mkdir -p "$1/.claude/.session-state" "$1/.claude/logs" "$1/hooks" &&
		git -C "$1" init -q -b main &&
		git -C "$1" config user.email t@t &&
		git -C "$1" config user.name t &&
		printf 'x\n' >"$1/f.txt" &&
		git -C "$1" add -A &&
		git -C "$1" commit -qm init &&
		git -C "$1" checkout -qb fix/v0.0.1/1-test &&
		printf 'y\n' >>"$1/f.txt" &&
		git -C "$1" commit -qam "fix(v0.0.1): y

Closes #1"
}

# Run hook $1 from A with payload $2, its .cwd set to B. $3: env assignments.
_run_from_a() {
	local p
	p=$(printf '%s' "$2" | jq -c --arg c "$B" '. + {cwd: $c, session_id: "sess-1", transcript_path: "/nonexistent"}') || return 1
	: >"$CALLS"
	# env -i: nothing from the session running the suite (a bypass, a
	# CLAUDE_* variable) can leak into the hook. $3 is word-split on purpose.
	# shellcheck disable=SC2086
	run env -i HOME="$TEST_TMP/home" PATH="$TEST_TMP/shim:$PATH" TMPDIR="${TMPDIR:-/tmp}" \
		CLAUDE_PROJECT_DIR="$A" SHIP_CYCLE_POST_COMMIT_SKIP=1 ${3:-} \
		bash -c 'cd "$1" && bash "$2" <<<"$3"' _ "$A" "$PLUGIN/hooks/$1" "$p"
}

# The hook answered as it should — exit status $1, and output holding $2, or
# no output at all when $2 is '-' — and every git/gh lookup resolved inside B,
# at least one of them (a hook that exits before looking at any repo proves
# nothing; one that looked at B and then crashed proves nothing either).
#
# ONE lookup in A is expected and allowed: `git -C <A> rev-parse
# --show-toplevel`, which is call_repo_session_root finding the SESSION's repo
# for the hook-ack queue (session state stays where the session started; see
# the last two tests). Anything else in A is the bug.
_resolved_only_in_b() { # $1 = expected status, $2 = expected output fragment, or '-' for none
	[ "$status" -eq "$1" ] || {
		echo "the hook exited $status, expected $1. output: $output"
		return 1
	}
	if [ "$2" = - ]; then
		[ -z "$output" ] || {
			echo "expected no output, got: $output"
			return 1
		}
	else
		assert_output_contains "$2" || return 1
	fi
	[ -s "$CALLS" ] || {
		echo "no git/gh call recorded — the hook never reached its repo-state logic"
		echo "output: $output"
		return 1
	}
	local in_a
	in_a=$(grep "	$A" "$CALLS" | grep -vxF "git	$A	-C $A rev-parse --show-toplevel" || true)
	if [ -n "$in_a" ]; then
		echo "resolved in the START repo (A) — must be the call's repo (B):"
		printf '%s\n' "$in_a"
		return 1
	fi
	grep -q "	$B" "$CALLS" || {
		echo "no lookup resolved in B:"
		cat "$CALLS"
		return 1
	}
}

_bash_pre() { printf '{"hook_event_name":"PreToolUse","tool_name":"Bash","tool_input":{"command":%s}}' "$(jq -Rn --arg c "$1" '$c')"; }

# --- PreToolUse gates --------------------------------------------------------

@test "lint-gate-bash judges the call's repo (#2668)" {
	_run_from_a lint-gate-bash.sh "$(_bash_pre 'git commit -m x')"
	_resolved_only_in_b 0 -
}

@test "phase0.5-before-cr judges the call's repo (#2668)" {
	_run_from_a phase0.5-before-cr.sh "$(_bash_pre 'coderabbit review --plain')"
	_resolved_only_in_b 0 'phase0.5-before-cr: Phase 0.5 log not found'
}

@test "phase0.5-before-phase1 judges the call's repo (#2668)" {
	_run_from_a phase0.5-before-phase1.sh "$(_bash_pre '.claude/hooks/phase1-launcher.sh')"
	_resolved_only_in_b 0 'phase0.5-before-phase1: Phase 0.5 log not found'
}

@test "phase1-before-cr judges the call's repo (#2668)" {
	_run_from_a phase1-before-cr.sh "$(_bash_pre 'coderabbit review --plain')"
	_resolved_only_in_b 0 'phase1-before-cr: .claude/hooks/list-phase1-agents.sh missing'
}

@test "pre-merge-cr-comments-gate looks the PR up from the call's repo (#2668)" {
	_run_from_a pre-merge-cr-comments-gate.sh "$(_bash_pre 'gh pr merge 5 --squash')"
	_resolved_only_in_b 0 'PR #5 has UNADDRESSED CodeRabbit findings — merge refused'
}

@test "issue-before-code looks the issue up from the call's repo (#2668)" {
	_run_from_a issue-before-code.sh "$(_bash_pre 'git checkout -b fix/v0.0.2/2-y')"
	_resolved_only_in_b 0 'gh issue view #2 failed (rc=1) — skipping verification'
}

@test "ship-cycle-director-gate judges the call's repo (#2668)" {
	_run_from_a ship-cycle-director-gate.sh "$(_bash_pre 'git push -u origin HEAD')"
	_resolved_only_in_b 0 'phase-graduation.sh not found at REPO_ROOT/_lib or plugin cache — fail-open on graduation'
}

@test "ship-cycle-guard reads the call's directory through the shared resolver (#2668)" {
	_run_from_a ship-cycle-guard.sh "$(_bash_pre 'gh pr merge 5 --squash')"
	_resolved_only_in_b 0 -
}

@test "ship-cycle-guard judges the call's active pipeline even with an inherited GIT_DIR (#2668)" {
	# Git reads GIT_DIR before the working directory. With one inherited from
	# the session (here a repo on main), the guard asked THAT repo whether the
	# call's branch was a pipeline branch, fell back to the start checkout,
	# found no active cycle there and let the merge through. B's cycle is
	# active, so the merge must be refused.
	git init -q -b main "$TEST_TMP/c" || return 1
	mkdir -p "$B/.claude/.session-state/ship-cycle"
	printf '{"stage":"phase1"}\n' >"$B/.claude/.session-state/ship-cycle/$(git -C "$B" rev-parse HEAD).json"
	_run_from_a ship-cycle-guard.sh "$(_bash_pre 'gh pr merge 5 --squash')" "GIT_DIR=$TEST_TMP/c/.git"
	_resolved_only_in_b 0 "raw 'gh pr merge' detected" || return 1
	assert_output_contains '"permissionDecision":"deny"'
}

@test "test-sh-scope-nudge judges the call's repo (#2668)" {
	_run_from_a test-sh-scope-nudge.sh "$(_bash_pre 'scripts/test.sh')"
	_resolved_only_in_b 0 'BLOCKED: bare `scripts/test.sh` runs all'
}

@test "recreate-baseline-gate judges the call's repo (#2668)" {
	_run_from_a recreate-baseline-gate.sh "$(_bash_pre 'docker compose up -d --force-recreate grafana')"
	_resolved_only_in_b 0 'without recent health-check baseline'
}

@test "skip-env-approval-gate keeps its approval state in the call's repo (#2668)" {
	_run_from_a skip-env-approval-gate.sh "$(_bash_pre 'LINT_GATE_SKIP=1 git commit -m x')"
	_resolved_only_in_b 2 'BLOCKED by skip-env-approval-gate' || return 1
	assert_output_contains "approval-state path: $B/.claude/.session-state/skip-approvals/" || return 1
	[ -d "$B/.claude/.session-state/skip-approvals" ] || return 1
	[ ! -e "$A/.claude/.session-state/skip-approvals" ]
}

@test "bash-safety-write-guard judges the call's repo (#2668)" {
	_run_from_a bash-safety-write-guard.sh \
		"$(jq -nc --arg f "$B/hooks/x.sh" '{hook_event_name:"PreToolUse", tool_name:"Write", tool_input:{file_path:$f, content:"#!/bin/bash\necho hi\n"}}')"
	_resolved_only_in_b 0 "shared lib missing at $B/.claude/_lib/bash-safety-check.sh"
}

@test "memory-guard applies the CALL's repo rules, not the start repo's (#2668)" {
	mkdir -p "$B/.claude/hooks"
	printf '{"rules":[{"id":"t2668","tool":"Bash","pattern":"forbidden-thing","message":"no","block":true}]}\n' \
		>"$B/.claude/hooks/memory-guard.rules.json"
	_run_from_a memory-guard.sh "$(_bash_pre 'echo forbidden-thing')"
	[ "$status" -eq 0 ] || return 1
	assert_output_contains '"permissionDecision":"deny"' || return 1
	assert_output_contains "t2668"
}

@test "monitor-misuse-block writes its bypass row in the call's repo (#2668)" {
	_run_from_a monitor-misuse-block.sh \
		'{"hook_event_name":"PreToolUse","tool_name":"Monitor","tool_input":{"command":"tail -f x"}}' \
		"MONITOR_MISUSE_SKIP=1"
	[ "$status" -eq 0 ] || return 1
	assert_output_contains "MONITOR_MISUSE_SKIP=1 — passing through" || return 1
	[ -s "$B/.claude/logs/monitor-misuse-bypass.jsonl" ] || return 1
	[ ! -e "$A/.claude/logs/monitor-misuse-bypass.jsonl" ]
}

@test "edit-corruption-pretooluse-guard writes its bypass row in the call's repo (#2668)" {
	_run_from_a edit-corruption-pretooluse-guard.sh \
		"$(jq -nc --arg f "$B/f.txt" '{hook_event_name:"PreToolUse", tool_name:"Write", tool_input:{file_path:$f, content:"x"}}')" \
		"COMMIT_CORRUPT_GUARD_SKIP=1"
	[ "$status" -eq 0 ] || return 1
	assert_output_contains "COMMIT_CORRUPT_GUARD_SKIP=1 — bypassing (audit-logged)" || return 1
	# it used to go to the hook's own grandparent directory, never to B
	[ -s "$B/.claude/logs/edit-corrupt-guard-skip.jsonl" ] || return 1
	[ ! -e "$A/.claude/logs/edit-corrupt-guard-skip.jsonl" ]
}

@test "an inline bypass row lands in the call's repo, not the start repo (#2668)" {
	_run_from_a issue-before-code.sh \
		"$(_bash_pre 'ISSUE_BEFORE_CODE_SKIP=1 ISSUE_BEFORE_CODE_SKIP_REASON=test git checkout -b fix/v0.0.2/2-y')"
	[ "$status" -eq 0 ] || return 1
	assert_output_contains "bypassing (reason: test; logged to $B/.claude/logs/issue-before-code-skip.jsonl)" || return 1
	[ -s "$B/.claude/logs/issue-before-code-skip.jsonl" ] || return 1
	[ ! -e "$A/.claude/logs/issue-before-code-skip.jsonl" ]
}

# --- PostToolUse ---------------------------------------------------------------

@test "lint-dispatch lints in the call's repo (#2668)" {
	_run_from_a lint-dispatch.sh \
		"$(jq -nc --arg f "$B/hooks/x.sh" '{hook_event_name:"PostToolUse", tool_name:"Write", tool_input:{file_path:$f, content:"echo hi"}, tool_response:{success:true}}')"
	_resolved_only_in_b 0 -
}

@test "a hook run by a bare relative path with CDPATH set still finds its libs (#2668)" {
	# When a CDPATH entry resolves the directory, `cd` prints it, and a
	# captured HOOK_DIR would hold two lines: the lib check then fails, and the
	# hook stays in the start repo. `CDPATH='' cd --` keeps the capture clean.
	local p
	p=$(_bash_pre 'coderabbit review --plain' | jq -c --arg c "$B" '. + {cwd: $c}')
	: >"$CALLS"
	run env -i HOME="$TEST_TMP/home" PATH="$TEST_TMP/shim:$PATH" TMPDIR="${TMPDIR:-/tmp}" CDPATH=".:$TEST_TMP" \
		bash -c 'cd "$1" && bash hooks/phase0.5-before-cr.sh <<<"$2"' _ "$PLUGIN" "$p"
	[[ $output != *"call-repo.sh missing"* ]] || return 1
	_resolved_only_in_b 0 'phase0.5-before-cr: Phase 0.5 log not found'
}

# --- Stop ---------------------------------------------------------------------

@test "stop-uncommitted-changes reports the call's repo's changes (#2668)" {
	# B has an uncommitted edit; A is clean. The hook stays quiet within 90s
	# of a commit, so B's last commit is moved back first.
	GIT_COMMITTER_DATE="2026-01-01T00:00:00Z" git -C "$B" commit -q --amend --no-edit --date "2026-01-01T00:00:00Z"
	printf 'dirty\n' >>"$B/f.txt"
	_run_from_a stop-uncommitted-changes.sh '{"hook_event_name":"Stop","stop_hook_active":false}'
	_resolved_only_in_b 0 '1 uncommitted file(s) on `fix/v0.0.1/1-test`' || return 1
	assert_output_contains "f.txt"
}

# --- session state stays where the session started ------------------------------

@test "a hook that entered the call's repo still queues its ack in the START repo (#2668)" {
	# The ack queue is session state: stale-state-gate and hook-ack-clear read
	# it from the directory the session started in, and they never move.
	run bash -c '
		cd "$1" || exit 9
		. "$2/_lib/call-repo.sh"
		. "$2/_lib/hook-ack.sh"
		call_repo_enter "{\"cwd\":\"$3\"}" || exit 8
		[ "$PWD" = "$3" ] || exit 7
		HOOK_ACK_BATS_SKIP=0 hook_ack_append "t2668" "reason" "$3/f.txt"
	' _ "$A" "$PLUGIN" "$B"
	[ "$status" -eq 0 ] || return 1
	[ -z "$output" ] || return 1
	[ -s "$A/.claude/.session-state/hook-output-pending.txt" ] || return 1
	[ ! -e "$B/.claude/.session-state/hook-output-pending.txt" ]
}

@test "...and the task queue stays in the START repo too (#2668)" {
	run bash -c '
		cd "$1" || exit 9
		. "$2/_lib/call-repo.sh"
		. "$2/_lib/task-queue.sh"
		call_repo_enter "{\"cwd\":\"$3\"}" || exit 8
		_task_queue_state_dir
	' _ "$A" "$PLUGIN" "$B"
	[ "$status" -eq 0 ] || return 1
	[ "$output" = "$A/.claude/.session-state/task-queue" ]
}

# --- the command names the repo it works in (#2697) ------------------------------
#
# Here the call STARTS where the session did — process cwd and payload .cwd are
# both A — but the command itself works in B: `cd "$B" && …` or `git -C "$B" …`.
# Every gate that asks "which repo does this command act on?" must judge B, the
# way the tests above judge the payload's cwd. Until #2697 each judged A.

# Run hook $1 from A with payload $2, its .cwd A as well. $3: env assignments.
_run_in_a() {
	local p
	p=$(printf '%s' "$2" | jq -c --arg c "$A" '. + {cwd: $c, session_id: "sess-1", transcript_path: "/nonexistent"}') || return 1
	: >"$CALLS"
	# shellcheck disable=SC2086
	run env -i HOME="$TEST_TMP/home" PATH="$TEST_TMP/shim:$PATH" TMPDIR="${TMPDIR:-/tmp}" \
		CLAUDE_PROJECT_DIR="$A" SHIP_CYCLE_POST_COMMIT_SKIP=1 ${3:-} \
		bash -c 'cd "$1" && bash "$2" <<<"$3"' _ "$A" "$PLUGIN/hooks/$1" "$p"
}

# One row per gate: hook@@expected status@@expected output (- for none)@@the
# command it gates, which each test prefixes with the directory change.
_GATES_ON_B='lint-gate-bash.sh@@0@@-@@git commit -m x
phase0.5-before-cr.sh@@0@@phase0.5-before-cr: Phase 0.5 log not found@@coderabbit review --plain
phase0.5-before-phase1.sh@@0@@phase0.5-before-phase1: Phase 0.5 log not found@@.claude/hooks/phase1-launcher.sh
phase1-before-cr.sh@@0@@phase1-before-cr: .claude/hooks/list-phase1-agents.sh missing@@coderabbit review --plain
pre-merge-cr-comments-gate.sh@@0@@PR #5 has UNADDRESSED CodeRabbit findings — merge refused@@gh pr merge 5 --squash
ship-cycle-director-gate.sh@@0@@phase-graduation.sh not found at REPO_ROOT/_lib or plugin cache — fail-open on graduation@@git push -u origin HEAD
ship-cycle-guard.sh@@0@@-@@gh pr merge 5 --squash
test-sh-scope-nudge.sh@@0@@BLOCKED: bare `scripts/test.sh` runs all@@scripts/test.sh
skip-env-approval-gate.sh@@2@@BLOCKED by skip-env-approval-gate@@LINT_GATE_SKIP=1 git commit -m x'

_each_gate_on_b() { # $1 = how the command names B: a prefix such as `cd "$B" && `; [$2 = what closes it]
	local row hook want_status want_out cmd
	while IFS= read -r row; do
		[ -n "$row" ] || continue
		hook=${row%%@@*}
		row=${row#*@@}
		want_status=${row%%@@*}
		row=${row#*@@}
		want_out=${row%%@@*}
		cmd=${row#*@@}
		_run_in_a "$hook" "$(_bash_pre "$1$cmd${2:-}")"
		_resolved_only_in_b "$want_status" "$want_out" || {
			echo "hook: $hook, command: $1$cmd${2:-}"
			return 1
		}
	done <<<"$_GATES_ON_B"
}

@test "every gate that judges the repo a command acts on judges the one its leading cd names (#2697)" {
	_each_gate_on_b "cd \"$B\" && " || return 1
	# The approval the skip gate asks for lives in B too.
	assert_output_contains "approval-state path: $B/.claude/.session-state/skip-approvals/" || return 1
	[ ! -e "$A/.claude/.session-state/skip-approvals" ]
}

@test "...and the one a leading subshell's cd names (#2697)" {
	_each_gate_on_b "(cd \"$B\" && " ")"
}

@test "a push or a commit that names its repo with git -C is judged in that repo (#2697)" {
	_run_in_a ship-cycle-director-gate.sh "$(_bash_pre "git -C \"$B\" push -u origin HEAD")"
	_resolved_only_in_b 0 'phase-graduation.sh not found at REPO_ROOT/_lib or plugin cache — fail-open on graduation' || return 1
	_run_in_a skip-env-approval-gate.sh "$(_bash_pre "LINT_GATE_SKIP=1 git -C \"$B\" commit -m x")"
	_resolved_only_in_b 2 'BLOCKED by skip-env-approval-gate' || return 1
	assert_output_contains "approval-state path: $B/.claude/.session-state/skip-approvals/"
}

@test "a cd in the command does not move the policy hooks off the repo the call starts in (#2697)" {
	# memory-guard's blocking rules and recreate-baseline-gate's health baseline
	# belong to where the call starts: a cd prefix must not escape them. A has
	# the rule and no baseline; B has a baseline and no rule.
	mkdir -p "$A/.claude/hooks" "$B/.claude/logs/health-check"
	printf '{"rules":[{"id":"t2697","tool":"Bash","pattern":"forbidden-thing","message":"no","block":true}]}\n' \
		>"$A/.claude/hooks/memory-guard.rules.json"
	: >"$B/.claude/logs/health-check/baseline.txt"
	_run_in_a memory-guard.sh "$(_bash_pre "cd \"$B\" && echo forbidden-thing")"
	[ "$status" -eq 0 ] || return 1
	assert_output_contains '"permissionDecision":"deny"' || return 1
	assert_output_contains "t2697" || return 1
	_run_in_a recreate-baseline-gate.sh "$(_bash_pre "cd \"$B\" && docker compose up -d --force-recreate grafana")"
	# Its refusal is a deny decision on stdout and exit 0, like memory-guard's.
	[ "$status" -eq 0 ] || return 1
	assert_output_contains '"permissionDecision":"deny"' || return 1
	assert_output_contains 'without recent health-check baseline'
}

@test "issue-before-code looks the issue up in the repo a git -C or a leading cd names (#2697)" {
	local c
	for c in "git -C \"$B\" checkout -b fix/v0.0.2/2-y" "git -C \"$B\" switch -c fix/v0.0.2/2-y" \
		"cd \"$B\" && git checkout -b fix/v0.0.2/2-y" "(cd \"$B\" && git checkout -b fix/v0.0.2/2-y)"; do
		_run_in_a issue-before-code.sh "$(_bash_pre "$c")"
		_resolved_only_in_b 0 'gh issue view #2 failed (rc=1) — skipping verification' || {
			echo "command: $c"
			return 1
		}
	done
}

@test "an inline ISSUE_BEFORE_CODE_SKIP behind a leading cd is honoured, its row in the named repo (#2697)" {
	# skip-env-approval-gate asks the owner for a skip after `&&`, so the gate
	# must honour it, or the approved call is blocked anyway.
	_run_in_a issue-before-code.sh \
		"$(_bash_pre "cd \"$B\" && ISSUE_BEFORE_CODE_SKIP=1 ISSUE_BEFORE_CODE_SKIP_REASON=test git checkout -b fix/v0.0.2/2-y")"
	[ "$status" -eq 0 ] || return 1
	assert_output_contains "bypassing (reason: test; logged to $B/.claude/logs/issue-before-code-skip.jsonl)" || return 1
	[ -s "$B/.claude/logs/issue-before-code-skip.jsonl" ] || return 1
	[ ! -e "$A/.claude/logs/issue-before-code-skip.jsonl" ]
}

# B carries a committed script that fails the gate's lint (a shellcheck warning
# and an shfmt diff); A is clean. So a lint gate that judges B refuses, and one
# that judges A lets the call through.
_lint_debt_in_b() {
	printf '#!/bin/bash\nset -u\nunused=1\nf() {\n    echo hi\n}\n' >"$B/bad.sh"
	git -C "$B" add bad.sh && git -C "$B" commit -qm "bad.sh (#1)"
}

@test "lint-gate-bash judges a commit or push that names its repo with git -C or a leading cd, in that repo (#2697)" {
	_lint_debt_in_b || return 1
	local c
	for c in "git -C \"$B\" commit -m x" "git -C \"$B\" -C . push -u origin HEAD" \
		"cd \"$B\" && git push" "(cd \"$B\" && git commit -m x)"; do
		_run_in_a lint-gate-bash.sh "$(_bash_pre "$c")"
		_resolved_only_in_b 0 'unresolved lint issues' || {
			echo "command: $c"
			return 1
		}
		assert_output_contains '"permissionDecision":"deny"' || return 1
	done
}

# `git -c a=b push` pushes, and the same holds for git's other global options.
# Each gate below knew its command only once -C came off, so any other option
# in front hid it and the call went out unjudged. _lib/call-repo.sh now walks
# git's options as git reads them, for all three gates alike.
@test "lint-gate-bash judges git -c a=b push or commit, in the repo -C or a cd names (#2697)" {
	_lint_debt_in_b || return 1
	local c
	for c in "git -C \"$B\" -c a=b push" "git -c a=b -C \"$B\" --no-pager commit -m x" \
		"cd \"$B\" && git -c a=b push -u origin HEAD"; do
		_run_in_a lint-gate-bash.sh "$(_bash_pre "$c")"
		_resolved_only_in_b 0 'unresolved lint issues' || {
			echo "command: $c"
			return 1
		}
		assert_output_contains '"permissionDecision":"deny"' || return 1
	done
}

@test "ship-cycle-director-gate judges git -c a=b push, in the repo -C or a cd names (#2697)" {
	local c
	for c in "git -c a=b -C \"$B\" push -u origin HEAD" "cd \"$B\" && git -c a=b --no-pager push"; do
		_run_in_a ship-cycle-director-gate.sh "$(_bash_pre "$c")"
		_resolved_only_in_b 0 'phase-graduation.sh not found at REPO_ROOT/_lib or plugin cache — fail-open on graduation' || {
			echo "command: $c"
			return 1
		}
	done
}

@test "issue-before-code judges git -c a=b checkout -b or switch -c, in the repo -C or a cd names (#2697)" {
	local c
	for c in "git -c a=b -C \"$B\" checkout -b fix/v0.0.2/2-y" \
		"cd \"$B\" && git --no-pager -c a=b switch -c fix/v0.0.2/2-y"; do
		_run_in_a issue-before-code.sh "$(_bash_pre "$c")"
		_resolved_only_in_b 0 'gh issue view #2 failed (rc=1) — skipping verification' || {
			echo "command: $c"
			return 1
		}
	done
}

@test "an inline LINT_GATE_SKIP behind a leading cd is honoured, its row in the named repo (#2697)" {
	# skip-env-approval-gate asks the owner for a skip after `&&`, so the gate
	# must honour it, or the approved call is refused anyway.
	_lint_debt_in_b || return 1
	_run_in_a lint-gate-bash.sh \
		"$(_bash_pre "cd \"$B\" && LINT_GATE_SKIP=1 LINT_GATE_SKIP_REASON=test git commit -m x")"
	[ "$status" -eq 0 ] || return 1
	[[ $output != *'"permissionDecision":"deny"'* ]] || {
		echo "refused despite the approved skip: $output"
		return 1
	}
	[ -s "$B/.claude/logs/lint-gate-skip.jsonl" ] || return 1
	[ ! -e "$A/.claude/logs/lint-gate-skip.jsonl" ]
}
