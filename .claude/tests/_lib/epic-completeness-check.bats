#!/usr/bin/env bats
# covers: _lib/epic-completeness-check.sh
#
# epic_completeness_check <pr>: the ship-pr-cycle merge gate refuses a PR
# that closes an epic while prove-yourself rejection records sit without a
# followup_issue. .claude/tests/_lib/issue-trailers.bats audits how this
# function reads closing references; this file covers the function's own
# verdicts, its CLI branch, and the sourcing contract its
# `# set-u: opt-out` marker claims (#2666).
#
# Hermetic: a stub `gh` answers the three calls the gate makes (repo, the
# PR's closing references, an issue's labels); records live in a throwaway
# git repo's .claude/.session-state/prove-yourself/.

setup() {
	LIB="${BATS_TEST_DIRNAME}/../../../_lib/epic-completeness-check.sh"
	[ -f "$LIB" ] || return 1
	command -v jq >/dev/null || return 1
	TEST_TMP=$(mktemp -d -t epic-completeness.XXXXXX) || return 1
	W="$TEST_TMP/repo"
	mkdir -p "$TEST_TMP/bin" "$W/.claude/.session-state/prove-yourself" || return 1
	git -C "$W" init -q || return 1
	cat >"$TEST_TMP/bin/gh" <<'STUB'
#!/bin/bash
case "$1 $2" in
"repo view") printf 'o/r\n' ;;
"pr view")
	# The authoritative closing-references query; ECC_CLOSING = one id per
	# line. An empty answer is a SUCCESSFUL "closes nothing", so rc 0.
	if [ -n "${ECC_CLOSING:-}" ]; then
		printf '%s\n' "$ECC_CLOSING"
	fi
	;;
"issue view")
	case " ${ECC_EPICS:-} " in
	*" $3 "*) printf '{"labels":[{"name":"epic"}],"number":%s}\n' "$3" ;;
	*) printf '{"labels":[],"number":%s}\n' "$3" ;;
	esac
	;;
*)
	echo "stub: unexpected gh $*" >&2
	exit 1
	;;
esac
STUB
	chmod +x "$TEST_TMP/bin/gh" || return 1
	export PATH="$TEST_TMP/bin:$PATH"
}

teardown() {
	cd /tmp 2>/dev/null || true
	if [ -n "${TEST_TMP:-}" ] && [ -d "$TEST_TMP" ] && [[ $TEST_TMP == */epic-completeness.* ]]; then
		rm -rf "$TEST_TMP"
	fi
}

_rejection() { # $1 = file stem, $2 = followup_issue JSON value
	printf '{"kind":"rejection","source":"phase1","followup_issue":%s}\n' "$2" \
		>"$W/.claude/.session-state/prove-yourself/$1.json"
}

_check() { # $1 = pr number
	run bash -c 'cd "$1" && . "$2" && epic_completeness_check "$3"' _ "$W" "$LIB" "$1"
}

@test "a PR that closes no issue passes" {
	_rejection r1 null
	ECC_CLOSING="" _check 7
	[ "$status" -eq 0 ]
}

@test "closing an epic with an unlinked rejection record is REFUSED and names the epic" {
	_rejection r1 null
	ECC_CLOSING="12" ECC_EPICS="12" _check 7
	[ "$status" -eq 1 ] || return 1
	[[ $output == *"REFUSED"* ]] || return 1
	[[ $output == *"Epic #12: 1 prove-yourself rejection(s) without linked followup_issue"* ]]
}

@test "closing an epic whose rejections all link a followup passes" {
	_rejection r1 '"34"'
	ECC_CLOSING="12" ECC_EPICS="12" _check 7
	[ "$status" -eq 0 ]
}

@test "closing a non-epic issue is not checked" {
	_rejection r1 null
	ECC_CLOSING="12" ECC_EPICS="" _check 7
	[ "$status" -eq 0 ]
}

@test "CLI: NO_ORPHAN_DEFERRALS_SKIP=1 bypasses with a message" {
	run env NO_ORPHAN_DEFERRALS_SKIP=1 bash "$LIB" 7
	[ "$status" -eq 0 ] || return 1
	[[ $output == *"NO_ORPHAN_DEFERRALS_SKIP=1 — bypassing"* ]]
}

@test "CLI: no PR number → usage, rc 2 (not an unbound-variable crash)" {
	cd "$W" || return 1
	run bash "$LIB"
	[ "$status" -eq 2 ] || return 1
	[[ $output == *"usage <pr-number>"* ]]
}

@test "sourcing leaves the caller's shell options alone (the set-u opt-out contract, #2666)" {
	run bash -c 'set +euo pipefail; before="$-:$(set -o | grep pipefail)"; . "$1"; after="$-:$(set -o | grep pipefail)"; [ "$before" = "$after" ] || { echo "options changed: [$before] -> [$after]"; exit 1; }' _ "$LIB"
	[ "$status" -eq 0 ]
}
