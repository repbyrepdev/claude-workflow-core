#!/usr/bin/env bats
# covers: _lib/prove-yourself-scope.sh
#
# (#2665) prove_scope_records, driven directly. The consumer suites
# (skills/prove-yourself-audit.bats, pre-commit-hooks/prove-yourself-gate.bats)
# admit records only by branch stamp or by a sha equal to HEAD. Rule (b)'s
# other arms place a record whose sha is an EARLIER commit of this branch:
# the merge-base..HEAD range, or ancestry of HEAD when no base resolves. If
# either arm stopped matching, this branch's earlier records would drop out
# of validation and coverage alike, and no consumer test would notice.
#
# Every fixture names its initial branch. `git init` alone takes the host's
# init.defaultBranch, and whether a `main` exists decides which arm runs.

setup() {
	LIB="${BATS_TEST_DIRNAME}/../../../_lib/prove-yourself-scope.sh"
	[ -r "$LIB" ] || {
		echo "FATAL: subject under test missing at $LIB" >&2
		return 1
	}
	TEST_TMP=$(mktemp -d -t prove-scope.XXXXXX) || return 1
}

teardown() {
	case "${TEST_TMP:-}" in
	*/prove-scope.*) rm -rf "$TEST_TMP" ;;
	esac
	return 0
}

# _branch_repo <initial-branch>
# <initial-branch> holds one commit, "base". feat/x is cut from it and adds
# c1, then c2 (HEAD). No remote. Sets REPO, BASE_SHA, C1, SDIR.
_branch_repo() {
	REPO="$TEST_TMP/repo"
	git init -q -b "$1" "$REPO" || return 1
	(
		set -e
		cd "$REPO"
		git config user.email t@t
		git config user.name t
		git commit -q --allow-empty -m base
		git checkout -q -b feat/x
		git commit -q --allow-empty -m c1
		git commit -q --allow-empty -m c2
	) || return 1
	BASE_SHA=$(git -C "$REPO" rev-parse "$1") || return 1
	C1=$(git -C "$REPO" rev-parse HEAD~1) || return 1
	SDIR="$REPO/.claude/.session-state/prove-yourself"
	mkdir -p "$SDIR" "$REPO/.claude/audit"
}

# _records: unstamped records (no .branch) that only rule (b) can place.
#   full / short        own covered_sha = c1, full and 7-char
#   ledgered / ledgered-short
#                       no covered_sha; the tracked ledger row names c1
#   base                own covered_sha = the base commit: an ancestor of
#                       HEAD that is NOT one of this branch's commits
_records() {
	local short p
	short=$(printf '%s' "$C1" | cut -c1-7)
	p=".claude/.session-state/prove-yourself"
	printf '{"kind":"fix","covered_sha":"%s"}\n' "$C1" >"$SDIR/full.json"
	printf '{"kind":"fix","covered_sha":"%s"}\n' "$short" >"$SDIR/short.json"
	printf '{"kind":"fix"}\n' >"$SDIR/ledgered.json"
	printf '{"kind":"fix"}\n' >"$SDIR/ledgered-short.json"
	printf '{"kind":"fix","covered_sha":"%s"}\n' "$BASE_SHA" >"$SDIR/base.json"
	{
		printf '{"kind":"fix","covered_sha":"%s","evidence_path":"%s/ledgered.json"}\n' "$C1" "$p"
		printf '{"kind":"fix","covered_sha":"%s","evidence_path":"%s/ledgered-short.json"}\n' "$short" "$p"
	} >"$REPO/.claude/audit/prove-yourself.jsonl"
}

# Runs the predicate with BASE_BRANCH unset. stdout -> $output, stderr ->
# $TEST_TMP/err.
_scope() {
	run bash -c "unset BASE_BRANCH; . '$LIB'; prove_scope_records '$REPO' '$SDIR' 2>'$TEST_TMP/err'"
}

# _expect <record-name>...: $output names exactly these records. Compared
# sorted in the C locale: glob order follows the locale's collation, which
# need not put `ledgered-short` and `ledgered` in the same order everywhere.
_expect() {
	local want got n
	want=$(for n in "$@"; do printf '%s\n' "$SDIR/$n.json"; done | LC_ALL=C sort)
	got=$(printf '%s\n' "$output" | LC_ALL=C sort)
	[ "$got" = "$want" ] || {
		echo "expected:"
		echo "$want"
		echo "got:"
		echo "$got"
		return 1
	}
}

@test "range arm: an unstamped record covering an EARLIER branch commit is in scope (#2665)" {
	_branch_repo main || return 1
	_records || return 1
	_scope
	[ "$status" -eq 0 ] || {
		echo "prove_scope_records failed (rc $status): $output / $(cat "$TEST_TMP/err")"
		return 1
	}
	# `base` is missing: it is an ancestor of HEAD but precedes the
	# merge-base. Its absence is what shows the RANGE arm answered, not the
	# ancestry fallback, which would admit it.
	_expect full ledgered ledgered-short short || return 1
	# A base that resolves is not a widened scope.
	[ ! -s "$TEST_TMP/err" ] || {
		echo "unexpected stderr: $(cat "$TEST_TMP/err")"
		return 1
	}
}

@test "no base branch: the ancestry fallback admits the same records and WARNs that scope widened (#2665)" {
	# A repo whose default branch is master, with BASE_BRANCH unset:
	# review_base_sha fails, and the scope falls back to "any ancestor of
	# HEAD". Silently, that brought finished cycles' records back into
	# check-commit's validation with no hint why.
	_branch_repo master || return 1
	_records || return 1
	_scope
	[ "$status" -eq 0 ] || {
		echo "prove_scope_records failed (rc $status): $output / $(cat "$TEST_TMP/err")"
		return 1
	}
	# Wider than the branch: `base` is an ancestor of HEAD, so it is in.
	_expect base full ledgered ledgered-short short || return 1
	grep -q "prove-yourself-scope: WARN: .*scoping by ancestry of HEAD alone" "$TEST_TMP/err" || {
		echo "the widened scope was not announced. stderr: $(cat "$TEST_TMP/err")"
		return 1
	}
	# Names the base it looked for, so the operator knows what to set.
	grep -q "'main'" "$TEST_TMP/err"
}
