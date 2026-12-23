#!/usr/bin/env bats
# covers: skills/github-pr-merge/run.sh
#
# (#2725) Which checks hold up a merge. The wrapper gets GitHub's list as it
# is, through its own query: it once read only commit statuses, so a failed
# Actions run or a failed CodeRabbit check never stopped anything.

load ../gh-stub

setup() {
	SCRIPT="$(cd "$BATS_TEST_DIRNAME/../../.." && pwd)/skills/github-pr-merge/run.sh"
	export APPROVAL_GATE_POLICY="$BATS_TEST_TMPDIR/policy.yml" CHECKS='[]'
	echo 'require_approving_review: false' >"$APPROVAL_GATE_POLICY"
	# The merge itself is refused, so nothing after it runs here.
	gh_stub "$BATS_TEST_TMPDIR" <<'SH'
HEAD=beadbead000011112222333344445555666bead0
case "$*" in
*mergeStateStatus*) say "{\"state\": \"OPEN\", \"mergeable\": \"MERGEABLE\", \"mergeStateStatus\": \"CLEAN\",
	\"headRefOid\": \"$HEAD\"}" ;;
"pr checks"*)
	[ -z "${NO_CHECKS:-}" ] || fail 1 "$NO_CHECKS"
	say "$CHECKS"
	;;
"repo view"*) say '{"nameWithOwner": "o/r"}' ;;
*reviewThreads*)
	[ -z "${NO_THREADS:-}" ] || fail 1 "HTTP 502"
	say '{"data": {"repository": {"pullRequest": {"reviewThreads": {"nodes": []}}}}}'
	;;
"pr merge"*) fail 1 "merge refused by the stub" ;;
*"--json state,headRefOid"*) say "{\"state\": \"OPEN\", \"headRefOid\": \"$HEAD\"}" ;;
esac
SH
}

# _check <name> <state> [<event>]: one of gh's list. CodeRabbit's has no event.
_check() { jq -nc --arg name "$1" --arg state "$2" --arg event "${3-pull_request}" '{$name, $state, $event}'; }

# _merge <check>...: runs the wrapper against those checks, nobody to ask.
_merge() {
	CHECKS=$(jq -sc . <<<"$*")
	run bash "$SCRIPT" --pr 7 "${HOW:---yes}" </dev/null
}

_tried() { grep -q '^pr merge' "$BATS_TEST_TMPDIR/gh.log"; }

_stopped_by() {
	[ "$status" -eq 2 ] && ! _tried && [[ $output == *"    - $1"* ]] && [[ $output == *"Refusing to merge over FAILED checks"* ]] && return 0
	echo "expected a refusal that names: $1"
	echo "$output"
	return 1
}

@test "a failed Actions run stops the merge" {
	_merge "$(_check lint SUCCESS)" "$(_check verify FAILURE)"
	_stopped_by "verify (FAILURE)"
}

@test "it does under APPROVE=1 as well as under --yes" {
	HOW=--squash APPROVE=1 _merge "$(_check verify FAILURE)"
	_stopped_by "verify (FAILURE)"
}

@test "a failed CodeRabbit check, which has no workflow, stops the merge" {
	_merge "$(_check CodeRabbit FAILURE "")"
	_stopped_by "CodeRabbit (FAILURE)"
}

@test "so does every other way to end without passing" {
	local how
	for how in CANCELLED TIMED_OUT ACTION_REQUIRED STARTUP_FAILURE STALE; do
		_merge "$(_check verify "$how")"
		_stopped_by "verify ($how)" || return 1
	done
}

@test "good, neutral and skipped checks let it through" {
	_merge "$(_check a SUCCESS)" "$(_check b NEUTRAL)" "$(_check c SKIPPED)"
	_tried
	[[ $output != *"FAILED check"* ]] || return 1
}

@test "a job that failed for one event stops it, although it passed for the other" {
	_merge "$(_check verify FAILURE)" "$(_check verify SUCCESS push)"
	_stopped_by "verify (FAILURE)"
	_merge "$(_check verify SUCCESS)" "$(_check verify FAILURE push)"
	_stopped_by "verify (FAILURE)"
}

@test "a pull request without checks is let through" {
	NO_CHECKS="no checks reported on the 'feat/x' branch" _merge
	_tried
	[[ $output != *"FAILED check"* ]] || return 1
}

@test "no answer about the checks stops it" {
	NO_CHECKS="HTTP 502" _merge
	[ "$status" -eq 2 ]
	[[ $output == *"could not read the checks of PR #7"*"HTTP 502"* ]] || return 1
	run _tried
	[ "$status" -ne 0 ]
}

@test "one that still runs is named and does not stop it" {
	_merge "$(_check verify IN_PROGRESS)" "$(_check ci/old PENDING)"
	_tried
	[[ $output == *"2 check(s) still running"* ]] || return 1
	[[ $output == *"    - verify"* ]] || return 1
}

@test "--auto is stopped by a failed run too: GitHub waits only for the required ones" {
	CHECKS=$(jq -sc . <<<"$(_check verify FAILURE)")
	run bash "$SCRIPT" --pr 7 --auto --yes </dev/null
	_stopped_by "verify (FAILURE)"
}

@test "no answer about the review threads stops it when nobody is asked" {
	NO_THREADS=1 _merge "$(_check lint SUCCESS)"
	[ "$status" -eq 2 ]
	[[ $output == *"HTTP 502"* ]] || return 1
	[[ $output == *"Refusing to merge when the stranded-thread check couldn't run"* ]] || return 1
	run _tried
	[ "$status" -ne 0 ]
}
