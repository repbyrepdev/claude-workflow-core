#!/usr/bin/env bats
# covers: skills/github-pr-merge/run.sh
# shellcheck disable=SC2030,SC2031
#
# (#2699) After a merge, the wrapper prunes the remote-tracking refs of
# branches GitHub deleted, so `git branch -r` stops listing the merged head.
# A PostToolUse hook was meant to do this and never ran: it gated on an exit
# code Bash payloads do not carry, and it watched for a raw `gh pr merge`
# that skill-bypass-guard refuses anyway. Every merge goes through this
# wrapper, so the prune lives here.
#
# These drive the REAL wrapper against a REAL bare origin (the wrapper pulls
# and prunes over git, so a stub would test the stub). GitHub's part, merging
# and deleting the head branch, is played by a stubbed gh and a ref deleted
# straight out of the origin.

setup() {
	REPO_ROOT=$(cd "${BATS_TEST_DIRNAME}/../../.." && pwd)
	SCRIPT="${REPO_ROOT}/skills/github-pr-merge/run.sh"
	[ -x "$SCRIPT" ] || return 1
	TEST_TMP=$(mktemp -d -t gh-pr-merge-prune.XXXXXX) || return 1
	export APPROVAL_GATE_POLICY="$TEST_TMP/gate-off.yml"
	printf 'require_approving_review: false\n' >"$TEST_TMP/gate-off.yml"
	export AC_LOG="$TEST_TMP/autoclose-calls.log"
	: >"$AC_LOG"

	WORK="$TEST_TMP/work"
	ORIGIN="$TEST_TMP/origin.git"
	MERGED=fix/v0.0.1/1-merged
	LIVE=feat/v0.0.1/2-live
	mkdir -p "$WORK"
	(
		set -e
		git init -q --bare -b main "$ORIGIN"
		cd "$WORK"
		git init -q -b main
		git config user.email t@t.t
		git config user.name t
		printf 'seed\n' >f.txt
		git add -A
		git commit -qm "fix(x): the squash subject (#1)"
		git remote add origin "$ORIGIN"
		git push -q -u origin main
		# Two branches on the origin, each with a remote-tracking ref here:
		# the one this merge closes, and one that stays open.
		git push -q origin "main:refs/heads/$MERGED" "main:refs/heads/$LIVE"
		git fetch -q origin
	) || {
		echo "FATAL: fixture repo init failed" >&2
		return 1
	}
	MERGE_SHA=$(git -C "$WORK" rev-parse HEAD)

	mkdir -p "$WORK/.claude/hooks" "$TEST_TMP/bin"
	cat >"$WORK/.claude/hooks/auto-close-parent.sh" <<'AC'
#!/bin/bash
printf '%s\n' "$1" >>"$AC_LOG"
exit 0
AC
	chmod +x "$WORK/.claude/hooks/auto-close-parent.sh"
	# gh merges on GitHub and GitHub deletes the head branch: the stub's
	# `pr merge` removes it from the origin, as delete_branch_on_merge does.
	cat >"$TEST_TMP/bin/gh" <<SHIM
#!/bin/bash
case "\$1 \$2" in
"pr view")
	case "\$*" in
	*closingIssuesReferences*) printf '%s' "\${FAKE_CLOSING:-}" ;;
	*mergeCommit*) printf '%s\n' "$MERGE_SHA" ;;
	*mergeStateStatus*) printf '%s\n' '{"state":"OPEN","mergeable":"MERGEABLE","mergeStateStatus":"CLEAN","head":"$MERGE_SHA"}' ;;
	*) echo "{}" ;;
	esac
	;;
"pr checks") echo '[]' ;;
"pr merge")
	git --git-dir="$ORIGIN" update-ref -d "refs/heads/$MERGED"
	exit 0
	;;
"repo view")
	case "\$*" in
	*nameWithOwner*) printf 'testowner/testrepo\n' ;;
	*) printf 'false\n' ;;
	esac
	;;
*) exit 0 ;;
esac
SHIM
	chmod +x "$TEST_TMP/bin/gh"
	export PATH="$TEST_TMP/bin:$PATH"
}

teardown() {
	cd "${TMPDIR:-/tmp}" 2>/dev/null || cd "$HOME" || return 0
	case "${TEST_TMP:-}" in
	*/gh-pr-merge-prune.*) rm -rf "$TEST_TMP" ;;
	esac
	return 0
}

_run_merge() {
	run bash -c "cd '$WORK' && APPROVE=1 AC_LOG='$AC_LOG' bash '$SCRIPT' --pr 7 --squash --yes </dev/null"
}

_remote_branches() { git -C "$WORK" branch -r --format='%(refname:short)'; }

@test "a merge prunes the deleted head's remote-tracking ref (#2699)" {
	# Precondition: the ref exists before the merge, or the test proves nothing.
	_remote_branches | grep -qx "origin/$MERGED" || return 1
	export FAKE_CLOSING=$'1\n'
	_run_merge
	[ "$status" -eq 0 ] || {
		echo "status $status; output: $output"
		return 1
	}
	if _remote_branches | grep -qx "origin/$MERGED"; then
		echo "origin/$MERGED is still listed after the merge: $(_remote_branches | tr '\n' ' ')"
		return 1
	fi
	assert_branch_live || return 1
	[[ $output == *"Pruned 1 remote-tracking ref(s) of deleted branches."* ]] || {
		echo "the prune was not reported: $output"
		return 1
	}
}

@test "a branch still on the origin is not pruned (#2699)" {
	_run_merge
	[ "$status" -eq 0 ] || {
		echo "status $status; output: $output"
		return 1
	}
	assert_branch_live
}

@test "what a git hook says about the pull is shown, and nothing else of it (#2725)" {
	local new
	# The pull has to bring something, or git runs no post-merge hook.
	new=$(git --git-dir="$ORIGIN" -c user.email=t@t.t -c user.name=t \
		commit-tree -p main -m merged 'main^{tree}') || return 1
	git --git-dir="$ORIGIN" update-ref refs/heads/main "$new" || return 1
	printf '#!/bin/bash\necho "post-merge: this merge releases nothing" >&2\n' >"$WORK/.git/hooks/post-merge"
	chmod +x "$WORK/.git/hooks/post-merge"
	_run_merge
	[ "$status" -eq 0 ]
	[ "$(git -C "$WORK" rev-parse HEAD)" = "$new" ]
	printf '%s\n' "$output" | grep -qx "post-merge: this merge releases nothing" || return 1
	[[ $output != *Fast-forward* ]]
}

@test "a failed prune warns and the post-merge steps still run (#2699)" {
	# The merge has landed by now, so a prune failure must not strand the
	# rollup, deploy, tag and release steps after it. A git wrapper fails
	# only the prune; every other git call is the real one.
	local real_git
	real_git=$(command -v git) || return 1
	cat >"$TEST_TMP/bin/git" <<GIT
#!/bin/bash
case " \$* " in
*" fetch --prune "*)
	echo "fatal: unable to access 'origin': simulated outage" >&2
	exit 128
	;;
esac
exec "$real_git" "\$@"
GIT
	chmod +x "$TEST_TMP/bin/git"
	export FAKE_CLOSING=$'1\n'
	_run_merge
	[ "$status" -eq 0 ] || {
		echo "a failed prune stopped the wrapper (status $status): $output"
		return 1
	}
	[[ $output == *"git fetch --prune origin failed"*"simulated outage"* ]] || {
		echo "the prune failure was not reported: $output"
		return 1
	}
	grep -qx 1 "$AC_LOG" || {
		echo "the epic rollup after the prune never ran; log: $(cat "$AC_LOG")"
		return 1
	}
}

assert_branch_live() {
	_remote_branches | grep -qx "origin/$LIVE" && return 0
	echo "origin/$LIVE (still on the origin) was pruned: $(_remote_branches | tr '\n' ' ')"
	return 1
}

@test "#2709: every executable consumer post-merge hook runs with the pre-merge SHA, and a failure is reported" {
	# It used to run one fixed hook name; a consumer hook under any other
	# name never ran.
	local h
	for h in a-post-merge b-post-merge; do
		printf '%s\n' '#!/bin/bash' 'printf "%s %s\n" "${0##*/}" "$1" >>"$PM_LOG"' >"$WORK/.claude/hooks/$h.sh"
		chmod +x "$WORK/.claude/hooks/$h.sh"
	done
	printf '%s\n' 'exit 3' >>"$WORK/.claude/hooks/b-post-merge.sh"
	# Not executable: not a hook to run.
	printf '%s\n' '#!/bin/bash' 'printf "c\n" >>"$PM_LOG"' >"$WORK/.claude/hooks/c-post-merge.sh"
	run bash -c "cd '$WORK' && APPROVE=1 AC_LOG='$AC_LOG' PM_LOG='$TEST_TMP/pm.log' bash '$SCRIPT' --pr 7 --squash --yes </dev/null"
	[ "$status" -eq 0 ] || {
		echo "a failing post-merge hook blocked the merge (status $status): $output"
		return 1
	}
	[ "$(cat "$TEST_TMP/pm.log" 2>/dev/null)" = "a-post-merge.sh $MERGE_SHA~1
b-post-merge.sh $MERGE_SHA~1" ] || {
		echo "the hooks that ran, with their argument: $(cat "$TEST_TMP/pm.log" 2>/dev/null)"
		return 1
	}
	[[ $output == *"⚠ b-post-merge.sh exited 3"* ]] || {
		echo "the failing hook's exit was not reported: $output"
		return 1
	}
}
