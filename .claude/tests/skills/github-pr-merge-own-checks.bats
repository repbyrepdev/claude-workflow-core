#!/usr/bin/env bats
# covers: skills/github-pr-merge/run.sh
#
# (#2733) A repository's own checks before a merge. The wrapper runs the
# repository's .claude/hooks/*-pre-merge.sh once its own checks of the pull
# request have passed. One that fails, or that can't run, stops the merge
# before anything is merged or armed. Until this, a repository had a place for
# its own steps only after the merge, when a finding costs one more pull
# request.

load ../gh-stub

HEAD_SHA=beadbead000011112222333344445555666bead0

setup() {
	SCRIPT="$(cd "$BATS_TEST_DIRNAME/../../.." && pwd)/skills/github-pr-merge/run.sh"
	export APPROVAL_GATE_POLICY="$BATS_TEST_TMPDIR/policy.yml" CHECKS='[]'
	echo 'require_approving_review: false' >"$APPROVAL_GATE_POLICY"
	# The wrapper reads the hooks of the repository it runs in: one of its own.
	REPO="$BATS_TEST_TMPDIR/repo"
	git init -q "$REPO"
	mkdir -p "$REPO/.claude/hooks"
	SEEN="$BATS_TEST_TMPDIR/seen"
	# The merge itself is refused, so nothing after it runs here.
	gh_stub "$BATS_TEST_TMPDIR" <<'SH'
HEAD=${PR_HEAD:-beadbead000011112222333344445555666bead0}
case "$*" in
*mergeStateStatus*) say "{\"state\": \"OPEN\", \"mergeable\": \"MERGEABLE\", \"mergeStateStatus\": \"CLEAN\",
	\"headRefOid\": \"$HEAD\"}" ;;
"pr checks"*) say "$CHECKS" ;;
"repo view"*) say '{"nameWithOwner": "o/r"}' ;;
*reviewThreads*) say '{"data": {"repository": {"pullRequest": {"reviewThreads": {"nodes": []}}}}}' ;;
"pr merge"*) fail 1 "merge refused by the stub" ;;
*"--json state,headRefOid"*) say "{\"state\": \"OPEN\", \"headRefOid\": \"$HEAD\"}" ;;
esac
SH
}

# _hook NAME LINE...: a pre-merge hook of the repository, executable. Each
# hook first notes its name and its arguments in $SEEN.
_hook() {
	local file="$REPO/.claude/hooks/$1"
	shift
	printf '%s\n' '#!/bin/bash' "echo \"\${0##*/} \$*\" >>'$SEEN'" "$@" >"$file"
	chmod +x "$file"
}

# _merge: runs the wrapper in the repository, with nobody to ask.
_merge() {
	run bash -c 'cd "$1" && shift && exec bash "$@"' _ "$REPO" "$SCRIPT" --pr 7 "${HOW:---yes}" </dev/null
}

_merge_called() { grep -q '^pr merge' "$BATS_TEST_TMPDIR/gh.log"; }
# _tried: the wrapper went on to the merge, which the stand-in refuses.
_tried() { _merge_called && [ "$status" -eq 2 ] && [[ $output == *"merge refused by the stub"* ]]; }
# _gate_asked: it went on to the approval gate, which finds no review here.
_gate_asked() { grep -q 'pulls/7/reviews' "$BATS_TEST_TMPDIR/gh.log" && [ "$status" -eq 2 ] && [[ $output == *"approval gate refused"* ]]; }

# _approvers: a policy under which the approval gate asks GitHub for the reviews.
_approvers() {
	printf '%s\n' 'require_approving_review: true' 'approvers:' '  - coderabbitai[bot]' \
		'nudge_comment: "@coderabbitai approve"' 'nudge_timeout_seconds: 1' >"$APPROVAL_GATE_POLICY"
}

# _never_asked PATTERN: gh got no call that holds it.
_never_asked() {
	grep -q -- "$1" "$BATS_TEST_TMPDIR/gh.log" || return 0
	echo "gh was asked: $1"
	cat "$BATS_TEST_TMPDIR/gh.log"
	return 1
}

has() {
	[[ $output == *"$1"* ]] && return 0
	echo "missing: $1"
	echo "$output"
	return 1
}

lacks() {
	[[ $output != *"$1"* ]] && return 0
	echo "unexpected: $1"
	echo "$output"
	return 1
}

# _refused: the repository's hook stopped the merge, and nothing was merged.
_refused() {
	[ "$status" -eq 3 ] && ! _merge_called && return 0
	echo "expected exit 3 and no merge call; got exit $status"
	echo "$output"
	cat "$BATS_TEST_TMPDIR/gh.log"
	return 1
}

@test "a repository without a hook of its own merges as before" {
	_merge
	_tried
	lacks "Pre-merge hook"
}

@test "a hook that passes lets the merge through, and gets the pull request's number and the verified head" {
	_hook wiki-pre-merge.sh 'echo "the wiki covers the code"'
	_merge
	_tried
	has "=== Pre-merge hook: wiki-pre-merge.sh ==="
	has "the wiki covers the code"
	[ "$(cat "$SEEN")" = "wiki-pre-merge.sh 7 $HEAD_SHA" ]
}

@test "a hook that fails stops the merge before anything is merged, and says why" {
	_hook wiki-pre-merge.sh 'echo "the wiki is behind the code: 3 files"' 'exit 1'
	_merge
	_refused
	has "the wiki is behind the code: 3 files"
	has "wiki-pre-merge.sh refused (exit 1): PR #7 is not merged"
}

@test "what a failing hook writes to stderr is shown too" {
	_hook wiki-pre-merge.sh 'echo "only on stderr" >&2' 'exit 4'
	_merge
	_refused
	has "only on stderr"
	has "refused (exit 4)"
}

@test "hooks run in name order, and none runs after one that failed" {
	_hook c-pre-merge.sh 'exit 0'
	_hook a-pre-merge.sh 'exit 0'
	_hook b-pre-merge.sh 'exit 1'
	_merge
	_refused
	[ "$(cut -d' ' -f1 "$SEEN" | tr '\n' ' ')" = "a-pre-merge.sh b-pre-merge.sh " ]
	has "b-pre-merge.sh refused"
}

@test "a hook that isn't executable stops the merge: a check that can't run hasn't passed" {
	_hook wiki-pre-merge.sh 'exit 0'
	chmod -x "$REPO/.claude/hooks/wiki-pre-merge.sh"
	_merge
	_refused
	has "wiki-pre-merge.sh can't run"
	[ ! -e "$SEEN" ]
}

@test "only files named *-pre-merge.sh are the repository's checks" {
	_hook pre-merge-notes.sh 'exit 1'
	_hook wiki-post-merge.sh 'exit 1'
	_merge
	_tried
	lacks "Pre-merge hook"
	[ ! -e "$SEEN" ]
}

@test "the wrapper's own refusal comes first, and stays exit 2" {
	_hook wiki-pre-merge.sh 'exit 0'
	CHECKS='[{"name": "verify", "state": "FAILURE", "event": "pull_request"}]' _merge
	[ "$status" -eq 2 ]
	_never_asked '^pr merge'
	has "Refusing to merge over FAILED checks"
	[ ! -e "$SEEN" ]
}

@test "the hooks come before the approval gate, which is asked only once they have passed" {
	_approvers
	_hook wiki-pre-merge.sh 'exit 1'
	_merge
	_refused
	_never_asked 'pulls/7/reviews'
	_hook wiki-pre-merge.sh 'exit 0'
	_merge
	_gate_asked
}

@test "with --auto too they stand after the wrapper's own checks and before the approval gate" {
	_approvers
	_hook wiki-pre-merge.sh 'exit 1'
	HOW=--auto APPROVE=1 _merge
	_refused
	_never_asked 'pulls/7/reviews'
	has "stays armed: gh pr merge --disable-auto 7"
	rm "$SEEN"
	CHECKS='[{"name": "verify", "state": "FAILURE", "event": "pull_request"}]' HOW=--auto APPROVE=1 _merge
	[ "$status" -eq 2 ]
	[ ! -e "$SEEN" ]
	_hook wiki-pre-merge.sh 'exit 0'
	HOW=--auto APPROVE=1 _merge
	_gate_asked
}

@test "a hook that is a link to nowhere stops the merge: it couldn't run either" {
	ln -s "$BATS_TEST_TMPDIR/gone.sh" "$REPO/.claude/hooks/wiki-pre-merge.sh"
	_merge
	_refused
	has "wiki-pre-merge.sh can't run"
}

@test "a checkout on the pull request's own head is refused: its hooks are the pull request's copies" {
	_hook wiki-pre-merge.sh 'exit 0'
	git -C "$REPO" -c user.email=t@t -c user.name=t commit -q --allow-empty -m "the head"
	PR_HEAD=$(git -C "$REPO" rev-parse HEAD) _merge
	_refused
	has "its hooks are the pull request's own copies"
	[ ! -e "$SEEN" ]
}

@test "with --auto a failing hook stops it before anything is armed" {
	_hook wiki-pre-merge.sh 'echo "not yet"' 'exit 1'
	HOW=--auto APPROVE=1 _merge
	_refused
	has "not yet"
}

@test "with --auto a passing hook lets it go on to the arming" {
	_hook wiki-pre-merge.sh 'exit 0'
	HOW=--auto APPROVE=1 _merge
	_tried
	[ "$(cat "$SEEN")" = "wiki-pre-merge.sh 7 $HEAD_SHA" ]
}
