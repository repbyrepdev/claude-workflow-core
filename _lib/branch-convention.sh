#!/bin/bash
set -u
# _lib/branch-convention.sh — SSOT for the canonical work-branch naming
# convention (#2416). Sourced by every enforcer that validates a branch NAME so
# the rule lives in exactly ONE place and cannot drift: the creation-time gate
# (issue-before-code) and the PR-time verify (meta-bootstrap feature-branch).
# NO per-repo or per-enforcer variants — that divergence (feat-only `vX.Y-Z` in
# one enforcer vs all-types `vX.Y.Z` in another) is the bug this lib exists to
# kill. (pre-push gates on tags/abandoned commits, not branch names, so it does
# not consume this lib.)
#
# Canonical form: <type>/vX.Y.Z[-suffix]/<issue-num>-<slug>
#   type   — Conventional Commits type: feat fix chore docs refactor perf test build ci revert
#   vX.Y.Z — dotted SemVer (optional -suffix, e.g. v4.28.0-W4)
#   issue  — the GitHub issue number this branch closes/advances
#   slug   — lowercase kebab-case
#
# No-issue work (#2667) has NO work-branch form. `[no-issue: <reason>]` is a
# COMMIT-level escape (pre-commit-hooks/commit-scope-to-issue.sh): it lets a
# commit through without an issue, but it never makes a branch PR-able —
# every PR must link an issue (pr-lint, and the github-pr-creation wrapper's
# pre-create check, refuse a body without `Closes/Fixes/Resolves/Advances
# #N`). So no-issue work lives on a scratch branch (no <type>/ prefix): the
# creation gate allows it, and the PR-time verify refuses it until the issue
# exists and the branch is renamed to the convention. A <type>/ prefix
# always claims an issue in both gates. Both print
# branch_convention_no_issue_hint so the guidance cannot drift either.
#
# Functions (pure string ops, no side effects):
#   branch_convention_re                   — echo the canonical regex (the SSOT)
#   branch_convention_expected             — echo the human-readable expected form
#   branch_convention_no_issue_hint        — echo where no-issue work goes
#   branch_convention_validate <name>      — rc 0 valid · rc 1 scratch (no type
#                                            prefix, or empty → allowed) · rc 2
#                                            malformed work branch (claims
#                                            <type>/ but does not match → block)
#   branch_convention_extract_issue <name> — echo the embedded issue number
#                                            (canonical path-segment, or #NNN);
#                                            empty when none
#
# Usage:
#   source "$(dirname "$0")/../_lib/branch-convention.sh"

# The ONE canonical definition. Static parts single-quoted (so `\.` and the `$`
# anchor stay literal); the type alternation is the only interpolation.
#   version  vX.Y.Z with an optional SemVer-2.0 pre-release suffix: `-` then
#            dot-separated identifiers, each non-empty alnum/hyphen — so `-W4`
#            and `-rc.1` pass while `-W4.`, `-.W4`, `-W..4` (leading/trailing/
#            consecutive dots) do not.
#   slug     lowercase-kebab with NO leading/trailing dash (the trailing
#            `([a-z0-9-]*[a-z0-9])?` still allows a single-char slug).
# validate uses the full-match rc only; branch_convention_extract_issue uses its
# OWN sub-pattern (below), so neither depends on this regex's capture-group
# numbering — a future suffix/slug tweak can't silently shift the issue index.
_BRANCH_CONVENTION_TYPES='feat|fix|chore|docs|refactor|perf|test|build|ci|revert'
_BRANCH_CONVENTION_RE='^('"$_BRANCH_CONVENTION_TYPES"')/v[0-9]+\.[0-9]+\.[0-9]+(-([0-9A-Za-z-]+\.)*[0-9A-Za-z-]+)?/[0-9]+-[a-z0-9]([a-z0-9-]*[a-z0-9])?$'
# A name that merely starts with a known type prefix is CLAIMING to be a work
# branch; it must then fully match the convention or it is malformed (NOT a
# harmless scratch branch).
_BRANCH_CONVENTION_TYPE_PREFIX_RE='^('"$_BRANCH_CONVENTION_TYPES"')/'

branch_convention_re() { printf '%s' "$_BRANCH_CONVENTION_RE"; }

branch_convention_expected() {
	printf '%s' '<type>/vX.Y.Z[-suffix]/<issue-num>-<slug>  (type: feat|fix|chore|docs|refactor|perf|test|build|ci|revert; version dotted SemVer with optional -suffix; slug lowercase-kebab)'
}

# The no-issue rule from the header, as the one sentence both gates print.
branch_convention_no_issue_hint() {
	printf '%s' 'No issue yet? [no-issue: <reason>] work stays on a scratch branch (no <type>/ prefix); a PR always needs one, so file the issue first and give the branch the form above.'
}

# rc 0 = valid canonical convention (caller should verify issue existence next)
# rc 1 = scratch branch (no <type>/ prefix) OR empty name — allowed, no issue check
# rc 2 = malformed work branch (claims a <type>/ prefix but does not match) — block
branch_convention_validate() {
	local name="${1:-}"
	[ -z "$name" ] && return 1
	[[ $name =~ $_BRANCH_CONVENTION_RE ]] && return 0
	[[ $name =~ $_BRANCH_CONVENTION_TYPE_PREFIX_RE ]] && return 2
	return 1
}

# Echo the issue number embedded in a branch name: the digits of the issue
# path-segment (immediately after `<type>/vVERSION/`) first, then an explicit
# `#NNN` fallback. Empty output when no issue is embedded.
#
# Uses a DEDICATED sub-pattern (not the full convention regex) so extraction
# never depends on that regex's capture-group numbering — the `[^/]+` version
# segment tolerates any suffix. The `#NNN` fallback is for callers that pass a
# NON-canonical name (the issue-before-code hook only reaches this after a rc-0
# canonical validate; this lib is a shared SSOT and the fallback is exercised
# directly by the unit tests). `:-` defaults keep `set -u` safe.
branch_convention_extract_issue() {
	local name="${1:-}"
	if [[ $name =~ ^[^/]+/v[^/]+/([0-9]+)- ]]; then
		printf '%s' "${BASH_REMATCH[1]:-}"
		return 0
	fi
	if [[ $name =~ \#([0-9]+) ]]; then
		printf '%s' "${BASH_REMATCH[1]:-}"
		return 0
	fi
	return 0
}
