#!/usr/bin/env bats
# covers: hooks/auto-close-parent.sh
#
# auto-close-parent.sh <closed-issue>: when the last open sub-issue of an epic
# closes, close the epic, then recurse to its own parent. It closes issues, so
# the cases that must NOT close are as load-bearing as the one that does:
#   no parent / parent already closed / an open sibling / truncated
#   sub-issue page / GraphQL error  → no `gh issue close`
#   every sub-issue closed          → close the parent, recurse upward
#
# Hermetic: a stub `gh` on PATH answers from per-issue JSON fixtures and logs
# every call, so "did it close?" is read from the log rather than inferred.
# The hook runs inside a throwaway git repo (it resolves the toplevel).

setup() {
	HOOK="${BATS_TEST_DIRNAME}/../../../hooks/auto-close-parent.sh"
	[ -f "$HOOK" ] || return 1
	command -v jq >/dev/null || return 1
	TEST_TMP=$(mktemp -d -t auto-close-parent.XXXXXX) || return 1
	FX="$TEST_TMP/fx"
	mkdir -p "$TEST_TMP/bin" "$FX" "$TEST_TMP/repo" || return 1
	git -C "$TEST_TMP/repo" init -q || return 1
	export ACP_DIR="$FX" ACP_LOG="$TEST_TMP/gh.log"
	: >"$ACP_LOG"
	cat >"$TEST_TMP/bin/gh" <<'STUB'
#!/bin/bash
printf '%s\n' "$*" >>"$ACP_LOG"
case "$1 $2" in
"repo view")
	case "$*" in
	*owner*) echo o ;;
	*) echo r ;;
	esac
	exit 0
	;;
"api graphql")
	num="" q=""
	for a in "$@"; do
		case "$a" in
		num=*) num=${a#num=} ;;
		query=*) q=$a ;;
		esac
	done
	case "$q" in
	*subIssues*) f="$ACP_DIR/subs-$num.json" ;;
	*) f="$ACP_DIR/parent-$num.json" ;;
	esac
	[ -f "$f" ] || {
		echo "stub: no fixture $f" >&2
		exit 1
	}
	cat "$f"
	exit 0
	;;
"issue close")
	[ -z "${ACP_CLOSE_ERROR:-}" ] || {
		echo "$ACP_CLOSE_ERROR" >&2
		exit 1
	}
	exit 0
	;;
esac
echo "stub: unexpected gh $*" >&2
exit 1
STUB
	chmod +x "$TEST_TMP/bin/gh" || return 1
	export PATH="$TEST_TMP/bin:$PATH"
}

teardown() {
	cd /tmp 2>/dev/null || true
	if [ -n "${TEST_TMP:-}" ] && [ -d "$TEST_TMP" ] && [[ $TEST_TMP == */auto-close-parent.* ]]; then
		rm -rf "$TEST_TMP"
	fi
}

_parent() { # $1 = issue, $2 = parent number or "none", $3 = parent state, $4 = its repository
	if [ "$2" = none ]; then
		printf '{"data":{"repository":{"issue":{"parent":null}}}}' >"$FX/parent-$1.json"
	else
		printf '{"data":{"repository":{"issue":{"parent":{"number":%s,"state":"%s","repository":{"nameWithOwner":"%s"}}}}}}' \
			"$2" "$3" "${4-o/r}" >"$FX/parent-$1.json"
	fi
}

_subs() { # $1 = parent, $2 = JSON node list, $3 = hasNextPage
	printf '{"data":{"repository":{"issue":{"subIssues":{"nodes":%s,"pageInfo":{"hasNextPage":%s}}}}}}' "$2" "${3:-false}" >"$FX/subs-$1.json"
}

_closed_any() { grep -q '^issue close' "$ACP_LOG"; }

@test "no argument → usage, rc 2" {
	cd "$TEST_TMP/repo" || return 1
	run "$HOOK"
	[ "$status" -eq 2 ] || return 1
	[[ $output == *"Usage:"* ]]
}

@test "non-numeric argument → usage, rc 2" {
	cd "$TEST_TMP/repo" || return 1
	run "$HOOK" abc
	[ "$status" -eq 2 ] || return 1
	[[ $output == *"Usage:"* ]]
}

@test "issue with no parent → nothing to close" {
	_parent 5 none
	cd "$TEST_TMP/repo" || return 1
	run "$HOOK" 5
	[ "$status" -eq 0 ] || return 1
	[[ $output == *"#5 has no parent epic"* ]] || return 1
	if _closed_any; then return 1; fi
}

@test "parent already closed → no close" {
	_parent 5 10 CLOSED
	cd "$TEST_TMP/repo" || return 1
	run "$HOOK" 5
	[ "$status" -eq 0 ] || return 1
	[[ $output == *"parent #10 already closed"* ]] || return 1
	if _closed_any; then return 1; fi
}

@test "an open sibling keeps the parent open" {
	_parent 5 10 OPEN
	_subs 10 '[{"number":5,"state":"CLOSED"},{"number":6,"state":"OPEN"}]'
	cd "$TEST_TMP/repo" || return 1
	run "$HOOK" 5
	[ "$status" -eq 0 ] || return 1
	[[ $output == *"parent #10 has 1 open sub-issue(s) — not closing"* ]] || return 1
	if _closed_any; then return 1; fi
}

@test "a parent in another repository is left alone, whatever has its number here (#2720)" {
	_parent 5 10 OPEN o/elsewhere
	_subs 10 '[{"number":7,"state":"CLOSED"}]'
	cd "$TEST_TMP/repo" || return 1
	run "$HOOK" 5
	[ "$status" -eq 0 ] || return 1
	[[ $output == *"in another repository (o/elsewhere#10): left alone"* ]] || return 1
	if _closed_any; then return 1; fi
	# Not being told which one is no licence to close either.
	_parent 5 10 OPEN ""
	run "$HOOK" 5
	[ "$status" -eq 2 ] || return 1
	if _closed_any; then return 1; fi
}

@test "a truncated sub-issue page never closes the parent" {
	_parent 5 10 OPEN
	_subs 10 '[{"number":5,"state":"CLOSED"}]' true
	cd "$TEST_TMP/repo" || return 1
	run "$HOOK" 5
	[ "$status" -eq 0 ] || return 1
	[[ $output == *">100 sub-issues — skipping close"* ]] || return 1
	if _closed_any; then return 1; fi
}

@test "a GraphQL error is loud (rc 2), not read as 'no parent'" {
	printf '{"errors":[{"message":"boom"}]}' >"$FX/parent-5.json"
	cd "$TEST_TMP/repo" || return 1
	run "$HOOK" 5
	[ "$status" -eq 2 ] || return 1
	[[ $output == *"graphql parent lookup returned errors"* ]] || return 1
	if _closed_any; then return 1; fi
}

@test "a parent that another run closed first is closed; one that cannot be closed is an error" {
	_parent 5 10 OPEN
	_subs 10 '[{"number":5,"state":"CLOSED"}]'
	_parent 10 none
	cd "$TEST_TMP/repo" || return 1
	ACP_CLOSE_ERROR="issue o/r#10 is already closed" run "$HOOK" 5
	[ "$status" -eq 0 ] || return 1
	[[ $output == *"already closed by concurrent actor"* ]] || return 1
	ACP_CLOSE_ERROR="HTTP 403: Forbidden" run "$HOOK" 5
	[ "$status" -eq 2 ] || return 1
	[[ $output == *"gh issue close #10 failed"*"HTTP 403"* ]]
}

@test "every sub-issue closed → closes the parent, then checks the grandparent" {
	_parent 5 10 OPEN
	_subs 10 '[{"number":5,"state":"CLOSED"},{"number":6,"state":"CLOSED"}]'
	_parent 10 none
	cd "$TEST_TMP/repo" || return 1
	run "$HOOK" 5
	[ "$status" -eq 0 ] || return 1
	grep -q '^issue close 10 ' "$ACP_LOG" || return 1
	# The recursion asked about #10's own parent.
	[[ $output == *"#10 has no parent epic"* ]]
}
