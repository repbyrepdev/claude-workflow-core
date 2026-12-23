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
*statusCheckRollup*) say "{\"state\": \"OPEN\", \"mergeable\": \"MERGEABLE\", \"mergeStateStatus\": \"CLEAN\",
	\"headRefOid\": \"$HEAD\", \"statusCheckRollup\": $CHECKS}" ;;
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

# _run <name> <status> <conclusion> [<minute it started> [<workflow>]]
_run() {
	jq -nc --arg name "$1" --arg status "$2" --arg conclusion "$3" --arg at "${4:-10}" --arg workflow "${5-Lint}" \
		'{__typename: "CheckRun", $name, $status, $conclusion, workflowName: $workflow,
			startedAt: (if $at == "none" then "0001-01-01T00:00:00Z" else "2026-12-23T03:\($at):00Z" end)}'
}
_done() { _run "$1" COMPLETED "$2" "${@:3}"; }
_status() { jq -nc --arg s "$1" '{__typename: "StatusContext", context: "ci/old", state: $s, startedAt: "2026-12-23T03:10:00Z"}'; }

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
	_merge "$(_done lint SUCCESS)" "$(_done verify FAILURE)"
	_stopped_by "verify (FAILURE)"
}

@test "it does under APPROVE=1 as well as under --yes" {
	HOW=--squash APPROVE=1 _merge "$(_done verify FAILURE)"
	_stopped_by "verify (FAILURE)"
}

@test "a failed CodeRabbit check, which has no workflow, stops the merge" {
	_merge "$(_done CodeRabbit FAILURE 10 "")"
	_stopped_by "CodeRabbit (FAILURE)"
}

@test "so does every other way to end without passing" {
	local how
	for how in CANCELLED TIMED_OUT ACTION_REQUIRED STARTUP_FAILURE STALE; do
		_merge "$(_done verify "$how")"
		_stopped_by "verify ($how)" || return 1
	done
}

@test "good, neutral and skipped checks let it through" {
	_merge "$(_done a SUCCESS)" "$(_done b NEUTRAL)" "$(_done c SKIPPED)" "$(_status SUCCESS)"
	_tried
	[[ $output != *"FAILED check"* ]]
}

@test "of several runs of one check the newest counts" {
	_merge "$(_done lint SUCCESS 20)" "$(_done lint FAILURE 10)"
	_tried
	rm "$BATS_TEST_TMPDIR/gh.log"
	_merge "$(_done lint SUCCESS 10)" "$(_done lint FAILURE 20)"
	_stopped_by "lint (FAILURE)"
}

@test "the same job name in two workflows is two checks" {
	_merge "$(_done build SUCCESS 20 A)" "$(_done build FAILURE 10 B)"
	_stopped_by "build (FAILURE)"
}

@test "a run that waits for its start counts as newer than one that failed" {
	_merge "$(_done lint FAILURE 10)" "$(_run lint QUEUED "" none)"
	_tried
	[[ $output == *"1 check(s) still running"* ]]
}

@test "a commit status counts too" {
	_merge "$(_status FAILURE)"
	_stopped_by "ci/old (FAILURE)"
}

@test "one that still runs is named and does not stop it" {
	_merge "$(_run verify IN_PROGRESS "")" "$(_status PENDING)"
	_tried
	[[ $output == *"2 check(s) still running"* ]] || return 1
	[[ $output == *"    - verify"* ]]
}

@test "--auto is stopped by a failed run too: GitHub waits only for the required ones" {
	CHECKS=$(jq -sc . <<<"$(_done verify FAILURE)")
	run bash "$SCRIPT" --pr 7 --auto --yes </dev/null
	_stopped_by "verify (FAILURE)"
}

@test "no answer about the review threads stops it when nobody is asked" {
	NO_THREADS=1 _merge "$(_done lint SUCCESS)"
	[ "$status" -eq 2 ]
	[[ $output == *"HTTP 502"* ]] || return 1
	[[ $output == *"Refusing to merge when the stranded-thread check couldn't run"* ]] || return 1
	run _tried
	[ "$status" -ne 0 ]
}
