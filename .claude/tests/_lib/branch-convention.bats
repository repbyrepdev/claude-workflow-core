#!/usr/bin/env bats
# covers: _lib/branch-convention.sh
#
# #2416 branch-name convention SSOT. ONE canonical definition consumed by every
# enforcer (creation gate, PR-time verify, pre-push) so the rule cannot drift.
# These tests lock the pure string contract:
#   - canonical <type>/vX.Y.Z/<issue>-<slug> for ALL 10 conventional types → rc 0;
#   - the exact case that bit #2289 (`chore/labels/2289-x`) → rc 2 (malformed);
#   - the OLD divergent dash form (`feat/v0.34-W/...`) → rc 2 (converged out);
#   - scratch names (no <type>/ prefix) → rc 1 (allowed, no issue check);
#   - issue extraction: canonical path-segment + `#NNN` fallback;
#   - re/expected accessors emit the single source.
#
# validate is rc-only — it must never print — so every validate case also
# asserts empty output, catching a regression that leaks to stdout/stderr.
#
# Each test sources the lib fresh inside a `bash -c` subshell so the lib's
# `set -u` is contained and the real `#!/bin/bash` interpreter is exercised
# (not the test runner's zsh, where [[ =~ ]] populates $match not $BASH_REMATCH).

setup() {
	LIB="${BATS_TEST_DIRNAME}/../../../_lib/branch-convention.sh"
	[ -f "$LIB" ] || return 1
}
# No teardown: every test is stateless (sources the lib in a `bash -c` subshell;
# no temp files), so there is nothing to clean up.

# --- branch_convention_validate: valid canonical (rc 0) ---

@test "validate: canonical feat branch → rc 0" {
	run bash -c '. "$1"; branch_convention_validate "$2"' _ "$LIB" "feat/v0.34.73/2416-branch-convention-ssot"
	[ "$status" -eq 0 ]
	[ -z "$output" ]
}

@test "validate: chore with dotted version → rc 0" {
	run bash -c '. "$1"; branch_convention_validate "$2"' _ "$LIB" "chore/v0.34.72/2289-area-infra-normalize"
	[ "$status" -eq 0 ]
	[ -z "$output" ]
}

@test "validate: version with -suffix (vX.Y.Z-W4) → rc 0" {
	run bash -c '. "$1"; branch_convention_validate "$2"' _ "$LIB" "feat/v4.28.0-W4/708-foo-bar"
	[ "$status" -eq 0 ]
	[ -z "$output" ]
}

@test "validate: dot-separated SemVer pre-release suffix (-rc.1) → rc 0" {
	run bash -c '. "$1"; branch_convention_validate "$2"' _ "$LIB" "feat/v1.2.3-rc.1/9-thing"
	[ "$status" -eq 0 ]
	[ -z "$output" ]
}

@test "validate: trailing-dot suffix → rc 2 (not SemVer-valid)" {
	run bash -c '. "$1"; branch_convention_validate "$2"' _ "$LIB" "feat/v1.2.3-W4./5-x"
	[ "$status" -eq 2 ]
	[ -z "$output" ]
}

@test "validate: consecutive-dot suffix → rc 2 (not SemVer-valid)" {
	run bash -c '. "$1"; branch_convention_validate "$2"' _ "$LIB" "feat/v1.2.3-W..4/5-x"
	[ "$status" -eq 2 ]
	[ -z "$output" ]
}

@test "validate: leading-dot suffix → rc 2 (not SemVer-valid)" {
	run bash -c '. "$1"; branch_convention_validate "$2"' _ "$LIB" "feat/v1.2.3-.W4/5-x"
	[ "$status" -eq 2 ]
	[ -z "$output" ]
}

@test "validate: minimal slug + single-digit version → rc 0" {
	run bash -c '. "$1"; branch_convention_validate "$2"' _ "$LIB" "fix/v0.0.1/1-a"
	[ "$status" -eq 0 ]
	[ -z "$output" ]
}

@test "validate: all 10 conventional types accepted" {
	for t in feat fix chore docs refactor perf test build ci revert; do
		run bash -c '. "$1"; branch_convention_validate "$2"' _ "$LIB" "$t/v1.2.3/5-x"
		[ "$status" -eq 0 ] || {
			echo "type '$t' should be valid but status=$status"
			return 1
		}
		[ -z "$output" ] || {
			echo "type '$t' should produce no output but got: $output"
			return 1
		}
	done
}

@test "validate: single-char slug → rc 0 (tail group is optional)" {
	run bash -c '. "$1"; branch_convention_validate "$2"' _ "$LIB" "feat/v1.2.3/5-x"
	[ "$status" -eq 0 ]
	[ -z "$output" ]
}

@test "validate: large multi-digit version + long slug → rc 0" {
	run bash -c '. "$1"; branch_convention_validate "$2"' _ "$LIB" "feat/v10.20.30/12345-some-long-kebab-slug"
	[ "$status" -eq 0 ]
	[ -z "$output" ]
}

@test "validate: REGRESSION #2289 — chore/labels/2289-x → rc 2 (malformed, blocked)" {
	# 'labels' sits where vX.Y.Z must be. This is the exact branch that slipped
	# past the feat-only creation gate and only failed at PR time. Must block.
	run bash -c '. "$1"; branch_convention_validate "$2"' _ "$LIB" "chore/labels/2289-area-infra-normalize"
	[ "$status" -eq 2 ]
	[ -z "$output" ]
}

@test "validate: OLD dash version form (vX.Y-Z) → rc 2 (converged out)" {
	# The pre-#2416 issue-before-code form was feat/vX.Y-Z/NNN (dash, feat-only).
	# The SSOT converged to dotted vX.Y.Z — the dash form is now malformed.
	run bash -c '. "$1"; branch_convention_validate "$2"' _ "$LIB" "feat/v0.34-W/708-x"
	[ "$status" -eq 2 ]
	[ -z "$output" ]
}

@test "validate: type prefix but no version/issue → rc 2" {
	run bash -c '. "$1"; branch_convention_validate "$2"' _ "$LIB" "feat/incomplete"
	[ "$status" -eq 2 ]
	[ -z "$output" ]
}

@test "validate: uppercase slug → rc 2 (slug must be lowercase-kebab)" {
	run bash -c '. "$1"; branch_convention_validate "$2"' _ "$LIB" "feat/v1.2.3/5-Foo"
	[ "$status" -eq 2 ]
	[ -z "$output" ]
}

@test "validate: trailing-dash slug → rc 2 (no trailing dash in kebab-case)" {
	run bash -c '. "$1"; branch_convention_validate "$2"' _ "$LIB" "feat/v1.2.3/5-foo-"
	[ "$status" -eq 2 ]
	[ -z "$output" ]
}

@test "validate: missing issue number segment → rc 2" {
	run bash -c '. "$1"; branch_convention_validate "$2"' _ "$LIB" "feat/v1.2.3/no-issue-num"
	[ "$status" -eq 2 ]
	[ -z "$output" ]
}

# --- branch_convention_validate: scratch (rc 1 → allow, no issue check) ---

@test "validate: bare scratch name → rc 1" {
	run bash -c '. "$1"; branch_convention_validate "$2"' _ "$LIB" "wip"
	[ "$status" -eq 1 ]
	[ -z "$output" ]
}

@test "validate: slashed scratch with non-type prefix → rc 1" {
	run bash -c '. "$1"; branch_convention_validate "$2"' _ "$LIB" "myname/scratch-thing"
	[ "$status" -eq 1 ]
	[ -z "$output" ]
}

@test "validate: 'main' → rc 1 (scratch, not a work branch)" {
	run bash -c '. "$1"; branch_convention_validate "$2"' _ "$LIB" "main"
	[ "$status" -eq 1 ]
	[ -z "$output" ]
}

@test "validate: empty string → rc 1" {
	run bash -c '. "$1"; branch_convention_validate "$2"' _ "$LIB" ""
	[ "$status" -eq 1 ]
	[ -z "$output" ]
}

# --- branch_convention_extract_issue ---

@test "extract: canonical branch → path-segment issue number" {
	# rc-0 paths (canonical + #NNN match) assert status too — a crash that
	# happened to print the right digits can't pass spuriously.
	run bash -c '. "$1"; branch_convention_extract_issue "$2"' _ "$LIB" "feat/v0.34.73/2416-branch-convention-ssot"
	[ "$status" -eq 0 ]
	[ "$output" = "2416" ]
}

@test "extract: version-suffix branch → issue after version" {
	run bash -c '. "$1"; branch_convention_extract_issue "$2"' _ "$LIB" "feat/v4.28.0-W4/708-foo-bar"
	[ "$status" -eq 0 ]
	[ "$output" = "708" ]
}

@test "extract: dot-separated-suffix branch → issue (decoupled sub-pattern)" {
	# extract uses its own ^[^/]+/v[^/]+/([0-9]+)- sub-pattern, so a dotted
	# version suffix in the middle segment does not perturb the issue capture.
	run bash -c '. "$1"; branch_convention_extract_issue "$2"' _ "$LIB" "feat/v1.2.3-rc.1/9-thing"
	[ "$status" -eq 0 ]
	[ "$output" = "9" ]
}

@test "extract: large multi-digit issue number → digits" {
	run bash -c '. "$1"; branch_convention_extract_issue "$2"' _ "$LIB" "feat/v10.20.30/12345-some-long-kebab-slug"
	[ "$status" -eq 0 ]
	[ "$output" = "12345" ]
}

@test "extract: non-canonical with #NNN → fallback issue number" {
	run bash -c '. "$1"; branch_convention_extract_issue "$2"' _ "$LIB" "hotfix-for-#1234-thing"
	[ "$status" -eq 0 ]
	[ "$output" = "1234" ]
}

@test "extract: scratch name with no issue → empty" {
	run bash -c '. "$1"; branch_convention_extract_issue "$2"' _ "$LIB" "myname/scratch-thing"
	[ "$status" -eq 0 ]
	[ -z "$output" ]
}

@test "extract: malformed work branch with no number → empty" {
	run bash -c '. "$1"; branch_convention_extract_issue "$2"' _ "$LIB" "feat/incomplete"
	[ "$status" -eq 0 ]
	[ -z "$output" ]
}

# --- accessors: the single source is emittable ---

@test "branch_convention_re: emits one regex with all types + dotted version" {
	run bash -c '. "$1"; branch_convention_re' _ "$LIB"
	[ "$status" -eq 0 ]
	[[ $output == *'feat|fix|chore'* ]] || return 1
	[[ $output == *'revert'* ]] || return 1
	[[ $output == *'v[0-9]+\.[0-9]+\.[0-9]+'* ]]
}

@test "branch_convention_expected: emits human-readable form" {
	run bash -c '. "$1"; branch_convention_expected' _ "$LIB"
	[ "$status" -eq 0 ]
	[[ $output == *'<type>/vX.Y.Z[-suffix]/<issue-num>-<slug>'* ]]
}

# --- the no-issue path (#2667) ---

@test "validate: no-issue work-branch shape (<type>/vX.Y.Z/<slug>) → rc 2 (there is no such form)" {
	# A consumer's PR #1226 branch. A <type>/ prefix always claims an issue;
	# no-issue work uses a scratch name instead. Locks the #2667 decision.
	run bash -c '. "$1"; branch_convention_validate "$2"' _ "$LIB" "chore/v4.33.0/statusline-payload-tap"
	[ "$status" -eq 2 ]
	[ -z "$output" ]
}

@test "branch_convention_no_issue_hint: names the scratch path and the marker, not a PR path (#2667)" {
	run bash -c '. "$1"; branch_convention_no_issue_hint' _ "$LIB"
	[ "$status" -eq 0 ] || return 1
	[[ $output == *'scratch branch (no <type>/ prefix)'* ]] || return 1
	[[ $output == *'[no-issue: <reason>]'* ]] || return 1
	# Every PR must link an issue (pr-lint), so the hint must say so rather
	# than imply a scratch branch can open one.
	[[ $output == *'a PR always needs one'* ]]
}
