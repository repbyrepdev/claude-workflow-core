#!/usr/bin/env bats
# covers: _lib/issue-trailers.sh
#
# (#2544) The SSOT for GitHub's issue-closing trailers, extracted after the
# pattern turned out to exist twice, written independently.
#
# The two copies were equivalent — `[ds]?` in one, `[sd]?` in the other, same
# language — which is luck rather than design, and neither had a test. This
# file is the test the contract never had.
#
# The keyword set is GITHUB'S. Widening it here without GitHub widening it
# would make this repo believe an issue closes when it will not, so the
# negative cases below are as load-bearing as the positive ones.

setup() {
	REPO_ROOT="${BATS_TEST_DIRNAME}/../../.."
	LIB="$REPO_ROOT/_lib/issue-trailers.sh"
	[ -r "$LIB" ]
	# Created BEFORE the source: the library sets `set -u` at top level and
	# that persists into the caller, so an unbound TEST_TMP afterwards is
	# fatal rather than empty.
	TEST_TMP=$(mktemp -d -t issue-trailers.XXXXXX) || {
		echo "FATAL: mktemp failed" >&2
		return 1
	}
	# shellcheck source=../../../_lib/issue-trailers.sh
	source "$LIB"
}

teardown() {
	cd "${TMPDIR:-/tmp}" 2>/dev/null || cd "$HOME" || return 0
	case "${TEST_TMP:-}" in
	*/issue-trailers.*) rm -rf "$TEST_TMP" ;;
	esac
	true
}

_extract() { issue_trailers_extract "$@"; }

@test "trailers: every GitHub keyword and inflection is recognised" {
	local got
	got=$(_extract "Closes #1
Close #2
Closed #3
Fixes #4
Fix #5
Fixed #6
Resolves #7
Resolve #8
Resolved #9")
	[ "$got" = "$(printf '1\n2\n3\n4\n5\n6\n7\n8\n9')" ] || {
		echo "missed a keyword inflection; got: $got"
		return 1
	}
}

@test "trailers: matching is CASE-INSENSITIVE" {
	# GitHub does not care, and PR bodies are written by hand.
	local got
	got=$(_extract "CLOSES #10
closes #11
ClOsEs #12")
	[ "$got" = "$(printf '10\n11\n12')" ] || {
		echo "case sensitivity crept in; got: $got"
		return 1
	}
}

@test "trailers: MULTIPLE sources are scanned together" {
	# The reason the function takes varargs at all: a merge commit message
	# and a PR body are two sources for one answer. Scanning them separately
	# and concatenating would dedupe per source, not across the union.
	local got
	got=$(_extract "Closes #20" "Fixes #21")
	[ "$got" = "$(printf '20\n21')" ] || {
		echo "a second source was ignored; got: $got"
		return 1
	}
}

@test "trailers: a number in BOTH sources is emitted once" {
	# github-pr-merge/run.sh prints "for N closed sub-issue(s)" from this
	# count. The rollup is idempotent, so a duplicate would not break
	# anything — it would just make that log line untrue.
	local got
	got=$(_extract "Closes #30
Closes #31" "Closes #30")
	[ "$got" = "$(printf '30\n31')" ] || {
		echo "a cross-source duplicate survived; got: $got"
		return 1
	}
}

@test "trailers: NO trailers is empty and rc 0, not an error" {
	# A doc-only PR closes nothing. That is ordinary, so it is not this
	# function's job to complain — the CALLER decides whether empty is worth
	# announcing, and in run.sh it is, because there an empty result used to
	# be indistinguishable from a broken parse.
	local got rc=0
	got=$(_extract "A refactor. Nothing to see.") || rc=$?
	[ "$rc" -eq 0 ] || {
		echo "empty input returned rc $rc"
		return 1
	}
	[ -z "$got" ] || {
		echo "manufactured a number from nothing: $got"
		return 1
	}
}

@test "trailers: NO ARGUMENTS at all is rc 0 and empty" {
	# NOTE ON WHAT THIS DOES NOT COVER, since Phase 1 proved it: deleting
	# the `[ "$#" -gt 0 ] || return 0` guard leaves this green, because
	# `printf` with no arguments feeds grep an empty line, grep returns 1,
	# and the function reaches the same rc-0-and-empty result by the longer
	# route. The guard is an early exit, not a behavioural boundary.
	#
	# The test is kept because the CONTRACT — no arguments is not an error —
	# is worth pinning against a future change that makes it one. It is
	# labelled here so nobody mistakes it for coverage of the guard itself.
	local got rc=0
	got=$(_extract) || rc=$?
	[ "$rc" -eq 0 ] || {
		echo "no arguments returned rc $rc; the contract says it is not an error"
		return 1
	}
	[ -z "$got" ] || {
		echo "no arguments produced output: $got"
		return 1
	}
}

@test "trailers: a bare '#123' is NOT a closing reference" {
	# The single most important negative. Issue bodies and commit messages
	# reference issues constantly without closing them — "see #123",
	# "follow-up to #456", "Refs #789". Treating those as closures would
	# roll up epics whose work is not done.
	local got
	got=$(_extract "This relates to #123 and follows #456.
Refs #789
See also #999")
	[ -z "$got" ] || {
		echo "a non-closing reference was treated as a closure: $got"
		return 1
	}
}

@test "trailers: a keyword INSIDE another word does not count" {
	# The gap Phase 1 proved rather than asserted. The pattern was
	# unanchored, so it matched substrings: `postfixes #12`, `unclosed #34`
	# and `prefix #56` all yielded numbers, and GitHub links none of them.
	#
	# That made the extractor strictly WIDER than the contract the library
	# header claims — it would have rolled up epics a PR never said it
	# closed, which is worse than the under-matching bug this branch started
	# from. The file's negatives covered non-keywords but never a substring,
	# so nothing enforced the stated invariant.
	local got
	got=$(_extract "This postfixes #12 and unclosed #34 and prefix #56 and refixes #78")
	[ -z "$got" ] || {
		echo "a keyword embedded in another word was treated as a closure: $got"
		return 1
	}
}

@test "trailers: a real keyword adjacent to punctuation STILL counts" {
	# The other half of word-boundary matching. Bullets, parentheses and
	# list markers are the normal way these appear in a PR body, and an
	# anchor that rejected them would silently stop closing real epics —
	# trading an over-match for an under-match.
	local got
	got=$(_extract "- Closes #1
(closes #2)
* Fixes #3
  Resolves #4
Closes #5.")
	[ "$got" = "$(printf '1\n2\n3\n4\n5')" ] || {
		echo "punctuation-adjacent keywords were rejected; got: $got"
		return 1
	}
}

@test "trailers: 'Refs' and 'See' are not closing keywords" {
	# Stated separately from the bare-# case because these read like
	# keywords and are the likeliest thing for someone to add by mistake.
	local got
	got=$(_extract "Refs #1
References #2
See #3
Addresses #4
Part of #5")
	[ -z "$got" ] || {
		echo "a non-GitHub keyword was accepted: $got"
		return 1
	}
}

@test "trailers: output is NUMERIC-sorted, not lexical" {
	# `sort -u` alone puts 10 before 9. The order is cosmetic for the
	# rollup, but the count message and the log read in this order and a
	# lexical jumble makes a long list hard to check by eye.
	local got
	got=$(_extract "Closes #9
Closes #10
Closes #100
Closes #2")
	[ "$got" = "$(printf '2\n9\n10\n100')" ] || {
		echo "not numerically sorted; got: $got"
		return 1
	}
}

@test "trailers: whitespace between keyword and # may be a tab or multiple" {
	local got
	got=$(_extract "$(printf 'Closes\t#40\nFixes   #41')")
	[ "$got" = "$(printf '40\n41')" ] || {
		echo "whitespace variation broke matching; got: $got"
		return 1
	}
}

@test "trailers: a REAL grep failure is reported, not returned as empty" {
	# The branch added to stop a blanket `|| true` swallowing everything.
	# grep rc 1 is no-match and ordinary; rc above 1 is grep reporting a
	# genuine failure, and returning empty for that is indistinguishable
	# from "this PR closes nothing" — the exact confusion this change
	# exists to remove.
	#
	# Forced with an invalid ERE, the realistic shape: a broken pattern or
	# a locale that makes the character class unparseable.
	local rc=0 out
	out=$(ISSUE_TRAILER_RE='[' issue_trailers_extract "Closes #1" 2>&1) || rc=$?
	[ "$rc" -gt 1 ] || {
		echo "a hard grep failure returned rc $rc — indistinguishable from no-match"
		return 1
	}
	case "$out" in
	*"UNRELIABLE"*) ;;
	*)
		echo "the failure was not reported to the operator: $out"
		return 1
		;;
	esac
}

@test "trailers: sourcing the extractor turns nounset ON in the caller" {
	# The documented side effect is the option leak: a top-level
	# `set -u` in a sourced file runs in the caller's shell. The library
	# header explains why it cannot be removed (bash-safety.sh mandates it),
	# so the behaviour should be pinned rather than described — a future
	# reader deciding it is safe to drop needs a test to argue with.
	run bash -c "
		set +u
		unset MAYBE_UNSET
		source '$LIB'
		printf 'still-here:%s\n' \"\${MAYBE_UNSET}\"
		echo NOTREACHED
	"
	# nounset is now ON in the caller, so reading an unset variable aborts.
	[ "$status" -ne 0 ] || {
		echo "the library did NOT turn nounset on in the caller — the documented leak is gone, so the header explaining it is now wrong: $output"
		return 1
	}
	case "$output" in
	*NOTREACHED*)
		echo "execution continued past an unset read; nounset did not take effect"
		return 1
		;;
	esac
}

@test "trailers: the extractor answers identically however it is sourced" {
	# SCOPE, stated honestly: this compares the extractor called directly
	# against the extractor reached through a sourced copy. What it pins is
	# that sourcing the library does not change its answers, which is the
	# property a divergent or partially-installed copy would break. The
	# merge skill itself is driven in
	# .claude/tests/skills/github-pr-merge-autoclose.bats.
	local input='Closes #11
Refs #12
postfixes #13
Fixes #15'
	local direct
	direct=$(_extract "$input")
	[ "$direct" = "$(printf '11\n15')" ] || {
		echo "the extractor answer changed: $direct"
		return 1
	}

	# Through a sourced copy, as the merge skill reaches it.
	local viaLib
	cp "$LIB" "$TEST_TMP/copy.sh"
	viaLib=$(bash -c "source '$TEST_TMP/copy.sh' && issue_trailers_extract \"\$1\"" _ "$input")
	[ "$viaLib" = "$direct" ] || {
		echo "a sourced copy disagreed with the direct call: '$viaLib' vs '$direct'"
		return 1
	}

	# The rejections are the load-bearing half: a divergent copy would show
	# up first as a non-keyword or a substring surviving.
	case "$direct" in
	*12* | *13*)
		echo "a substring or non-keyword reference survived: $direct"
		return 1
		;;
	esac
}

@test "trailers: the cap constant and counter live in the LIBRARY" {
	# A second copy of it is how the regex duplication that created this
	# library began.
	# Asserted in a CLEAN environment. The library reads
	# `${ISSUE_TRAILER_MAX:-50}`, so an exported value inherited from the
	# shell — or from another test — would make this assert the environment
	# rather than the default.
	local default_max
	default_max=$(env -u ISSUE_TRAILER_MAX bash -c "source '$REPO_ROOT/_lib/issue-trailers.sh'; printf '%s' \"\$ISSUE_TRAILER_MAX\"")
	[ "$default_max" = "50" ] || {
		echo "the shared cap default is not 50: $default_max"
		return 1
	}
	# And it is overridable, which is what the :- form is for.
	local override_max
	override_max=$(ISSUE_TRAILER_MAX=7 bash -c "source '$REPO_ROOT/_lib/issue-trailers.sh'; printf '%s' \"\$ISSUE_TRAILER_MAX\"")
	[ "$override_max" = "7" ] || {
		echo "the cap is not overridable: $override_max"
		return 1
	}
	[ "$(issue_trailers_count "$(printf '1\n2\n3')")" = "3" ] || {
		echo "counter miscounted three ids"
		return 1
	}
	# The single-line case is why this is not `wc -l`: a command
	# substitution has already stripped the trailing newline, so wc would
	# report 0 for one id.
	[ "$(issue_trailers_count '7')" = "1" ] || {
		echo "counter miscounted a single id"
		return 1
	}
	[ "$(issue_trailers_count '')" = "0" ] || {
		echo "counter miscounted the empty case"
		return 1
	}
}

@test "trailers: the counter returns ONE number, not two" {
	# `grep -c .` PRINTS its count and THEN exits 1 when that count is zero,
	# so a `|| printf '0'` fallback appended a second zero and the function
	# returned "0\n0" — which fails every numeric comparison it feeds, and
	# it feeds the merge skill's plausibility cap. Verified before the
	# fix; pinned here because the shape is invisible in a passing
	# `[ "$n" = "0" ]` written the obvious way.
	# THE INPUT MATTERS, and my first attempt at this test got it wrong:
	# both `""` and `"$(printf '\n')"` take the EARLY EXIT — command
	# substitution strips the trailing newline, so the second is also the
	# empty string — and neither ever reached the grep the bug lives in.
	# Mutation-verified: restoring the broken form left that version green.
	#
	# A bare newline assigned directly is non-empty (so it passes the early
	# exit) and contains no non-empty lines (so grep counts 0 and exits 1),
	# which is exactly the branch.
	local n nl
	nl=$'\n'
	n=$(issue_trailers_count "$nl")
	[ "$n" = "0" ] || {
		echo "counter returned [$n] where a single 0 was expected — the classic shape here is the two-line '0' that fails every numeric test it feeds"
		return 1
	}
	# Usable in arithmetic, which "0\n0" is not.
	[ "$n" -eq 0 ] 2>/dev/null || {
		echo "counter result is not usable in arithmetic: [$n]"
		return 1
	}
	# And the ordinary early-exit case still answers 0.
	[ "$(issue_trailers_count "")" = "0" ] || {
		echo "empty input did not answer 0"
		return 1
	}
}

# ---- issue_trailers_for_pr: issues closed in ANOTHER repository -----------
#
# closingIssuesReferences lists every issue the PR closes, in ANY repository:
# `Closes other/repo#42` is a closing reference too. The merge skill takes
# this function's output as issue numbers in THIS repository and runs
# auto-close-parent.sh on each, so a bare 42 from another repo names a
# different, unrelated local issue, and the rollup can close ITS parent epic.

# A gh shim that answers `pr view` from a JSON fixture the way the real gh
# does: only the fields named by --json are exported, and --jq runs over them
# with a real jq. So what is under test is the library's own filter, not an
# answer pre-baked into the stub — which is the gap that let the old filter
# (`.number` and nothing else) look correct.
_gh_pr_fixture_stub() { # $1 = full PR JSON (every field gh could export)
	mkdir -p "$TEST_TMP/bin"
	printf '%s' "$1" >"$TEST_TMP/pr.json"
	cat >"$TEST_TMP/bin/gh" <<'SHIM'
#!/bin/bash
set -u
[ "${1:-} ${2:-}" = "pr view" ] || exit 0
fields="" expr=""
while [ "$#" -gt 0 ]; do
	case "$1" in
	--json | --jq)
		[ "$#" -ge 2 ] || exit 2
		if [ "$1" = "--json" ]; then fields=$2; else expr=$2; fi
		shift 2
		;;
	*) shift ;;
	esac
done
jq -c --arg f "$fields" '($f | split(",")) as $k
	| with_entries(select(.key as $x | any($k[]; . == $x)))' "$GH_STUB_PR_JSON" |
	if [ -n "$expr" ]; then jq -r "$expr"; else cat; fi
SHIM
	chmod +x "$TEST_TMP/bin/gh"
	PATH="$TEST_TMP/bin:$PATH"
	GH_STUB_PR_JSON="$TEST_TMP/pr.json"
	export PATH GH_STUB_PR_JSON
}

@test "trailers: an issue closed in ANOTHER repository is not returned as a local number" {
	# #7 is local; other/repo#42 is not; #8 is local but spelled with the
	# owner's display case, which GitHub treats as the same repository.
	_gh_pr_fixture_stub '{
		"url": "https://github.com/testowner/testrepo/pull/123",
		"closingIssuesReferences": [
			{"number": 7, "repository": {"name": "testrepo", "owner": {"login": "testowner"}}},
			{"number": 42, "repository": {"name": "repo", "owner": {"login": "other"}}},
			{"number": 8, "repository": {"name": "TestRepo", "owner": {"login": "TestOwner"}}}
		]}'
	local got rc=0
	got=$(issue_trailers_for_pr 123 2>"$TEST_TMP/err") || rc=$?
	[ "$rc" -eq 0 ] || {
		echo "rc $rc: $(cat "$TEST_TMP/err")"
		return 1
	}
	[ "$got" = "$(printf '7\n8')" ] || {
		echo "expected only this repository's issues (7, 8); got: $(printf '%s' "$got" | tr '\n' ' ')"
		return 1
	}
	# Dropped ALOUD: the operator should know the PR also closes something
	# elsewhere that this repository's rollup will not touch.
	grep -qF 'other/repo#42' "$TEST_TMP/err" || {
		echo "the cross-repository reference was dropped silently: $(cat "$TEST_TMP/err")"
		return 1
	}
}

@test "trailers: a reference whose repository cannot be told is UNKNOWN, not local" {
	# No repository on the reference, or no parseable PR url to compare it
	# with: the number cannot be placed, so the answer is "could not ask"
	# (rc 1 — callers fall back and say so), never a bare local number.
	local fixture
	for fixture in \
		'{"url": "https://github.com/testowner/testrepo/pull/123", "closingIssuesReferences": [{"number": 9}]}' \
		'{"closingIssuesReferences": [{"number": 9, "repository": {"name": "testrepo", "owner": {"login": "testowner"}}}]}'; do
		_gh_pr_fixture_stub "$fixture"
		local got rc=0
		got=$(issue_trailers_for_pr 123 2>/dev/null) || rc=$?
		[ "$rc" -ne 0 ] || {
			echo "an unplaceable reference was returned as local (got: $got) for: $fixture"
			return 1
		}
		[ -z "$got" ] || {
			echo "a failed answer still emitted numbers: $got"
			return 1
		}
	done
}
