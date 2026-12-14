#!/bin/bash
# set-u: opt-out — SOURCED library; every expansion is guarded, and shell options are the caller's business.
# auto-register: false
#
# (#2665) SSOT for "which prove-yourself records belong to THIS commit?"
#
# WHY THIS EXISTS. The commit gate validated and counted every record in
# .claude/.session-state/prove-yourself/, with no branch or HEAD filter.
# The directory outlives the PR cycles that wrote it, so after a consumer
# bumped its plugin pin, 330 records from finished cycles (the newest two
# months old, written before retest_verified/retest_actual_rc existed)
# failed the newer schema and refused EVERY commit. Records from another
# branch are not this commit's evidence, so they can neither fail the
# commit nor count toward its coverage.
#
# Both consumers use this one predicate:
#   skills/prove-yourself-audit/run.sh   check-commit / audit (validation)
#   pre-commit-hooks/prove-yourself-gate.sh  per-finding coverage (count)
# They must agree. A record that counts toward coverage without being
# validated is a forged-evidence hole; a record that is validated without
# counting just costs time.
#
# A RECORD BELONGS TO THE CURRENT BRANCH when either:
#   (a) its stamped .branch equals the current branch (record-rejection has
#       stamped it since v0.30; record-fix since #2665), or
#   (b) a sha it was recorded against is on this branch: the record's own
#       .covered_sha (#2665), else the tracked ledger's covered_sha for its
#       evidence_path (.claude/audit/prove-yourself.jsonl, every record
#       since v0.8.3). "On this branch" = HEAD itself, or a commit in
#       merge-base(HEAD, base)..HEAD with the base resolved by
#       _lib/review-base.sh, so a stale local main cannot pull an already
#       merged PR's commits into range.
# Anything else is out of scope: a stamp naming another branch, a sha from
# a squash-merged branch (not an ancestor of HEAD), or a legacy record that
# carries no attribution at all. A record without attribution proves
# nothing either way, and it is excluded from BOTH validation and coverage,
# so omitting the fields cannot buy credit.
#
# Undeterminable scope (not a git repo, no commit yet): every record, the
# pre-#2665 behaviour.
#
# The base name is ${BASE_BRANCH:-main}, the variable ship-pr-cycle.sh
# reads for the same purpose.

_prove_scope_lib_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd) || _prove_scope_lib_dir=""
if [ -n "$_prove_scope_lib_dir" ] && [ -r "$_prove_scope_lib_dir/review-base.sh" ]; then
	# shellcheck source=./review-base.sh
	. "$_prove_scope_lib_dir/review-base.sh"
fi
unset _prove_scope_lib_dir

# prove_scope_records <repo_root> [state_dir]
#   stdout: the in-scope records, one path per line, from the TOP LEVEL of
#           the state dir only. That is the set check-commit validates, so
#           a file parked in a subdirectory can no longer be counted
#           without having been validated.
#   rc 0 on success (empty output = no records in scope); rc 2 when an
#   input cannot be read (jq missing, ledger unreadable, no temp file, git
#   failing mid-walk). Callers fail closed on rc 2. A ledger LINE that does
#   not parse is skipped, and so is a row whose covered_sha is not a string.
#   The record then takes the previous row's covered_sha for its
#   evidence_path, or no ledger attribution when there is none. That is not
#   always the safe direction: an older row can name a commit of this
#   branch where the skipped newest row did not, and bring a legacy record
#   into scope.
prove_scope_records() {
	local root="${1:-}" sdir="${2:-}" head="" br="" mb="" range="" ledger="" lmap=""
	local f rel info r_br r_sha tab
	tab=$(printf '\t')
	[ -n "$root" ] || return 2
	[ -n "$sdir" ] || sdir="$root/.claude/.session-state/prove-yourself"
	[ -d "$sdir" ] || return 0
	command -v jq >/dev/null 2>&1 || return 2

	head=$(git -C "$root" rev-parse --verify --quiet HEAD 2>/dev/null) || head=""
	if [ -z "$head" ]; then
		for f in "$sdir"/*.json; do
			[ -f "$f" ] && printf '%s\n' "$f"
		done
		return 0
	fi
	# EMPTY on detached HEAD, never the literal "HEAD" — same resolution as
	# the writers, so (a) simply does not apply there and (b) still does.
	br=$(git -C "$root" symbolic-ref --quiet --short HEAD 2>/dev/null) || br=""
	if [ "$(type -t review_base_sha 2>/dev/null)" = "function" ]; then
		# The same widening as the lib-missing branch below, so the same
		# WARN. Silent, it put finished cycles' records back into
		# check-commit's validation with no hint why (#2665).
		if ! mb=$(review_base_sha "${BASE_BRANCH:-main}" "$root"); then
			mb=""
			echo "prove-yourself-scope: WARN: no merge-base with base branch '${BASE_BRANCH:-main}' (not found locally, shallow clone, or unrelated history) — scoping by ancestry of HEAD alone (wider than this branch). Set BASE_BRANCH if the default branch is not main." >&2
		fi
	else
		echo "prove-yourself-scope: WARN: _lib/review-base.sh not loaded — scoping by ancestry of HEAD alone (wider than this branch)" >&2
	fi
	if [ -n "$mb" ]; then
		range=$(git -C "$root" rev-list "$mb..$head" 2>/dev/null) || return 2
		range=" $(printf '%s' "$range" | tr '\n' ' ') "
	fi

	# evidence_path -> covered_sha from the tracked ledger, newest usable row
	# wins (a re-recorded finding overwrites its state file and appends a
	# row; see the header for what "usable" skips).
	# Kept in a file and read with --slurpfile: a long-lived ledger passed
	# with --argjson on every per-record jq would grow toward ARG_MAX.
	ledger="$root/.claude/audit/prove-yourself.jsonl"
	lmap=$(mktemp -t prove-scope-map.XXXXXX) || return 2
	if [ -e "$ledger" ]; then
		if [ ! -r "$ledger" ] || ! jq -c -R -s '
			[ split("\n")[] | fromjson? | objects
			  | select((.evidence_path | type) == "string" and (.covered_sha | type) == "string")
			  | {(.evidence_path): .covered_sha} ] | add // {}' "$ledger" >"$lmap" 2>/dev/null; then
			rm -f "$lmap"
			return 2
		fi
	else
		printf '{}\n' >"$lmap" || {
			rm -f "$lmap"
			return 2
		}
	fi

	for f in "$sdir"/*.json; do
		[ -f "$f" ] || continue
		rel=${f#"$root"/}
		# Two fields, never empty ("-" stands for absent): tab is IFS
		# whitespace, so an empty field would collapse and shift the next.
		# A record that does not parse is still attributable via the ledger.
		info=$(jq -r --slurpfile L "$lmap" --arg p "$rel" '
			[ (if (.branch | type) == "string" and .branch != "" then .branch else "-" end),
			  (if (.covered_sha | type) == "string" and .covered_sha != "" then .covered_sha
			   else ($L[0][$p] // "-") end) ] | @tsv' "$f" 2>/dev/null) ||
			info=$(jq -nr --slurpfile L "$lmap" --arg p "$rel" '["-", ($L[0][$p] // "-")] | @tsv') || {
			rm -f "$lmap"
			return 2
		}
		IFS="$tab" read -r r_br r_sha <<EOF
$info
EOF
		if [ -n "$br" ] && [ "$r_br" = "$br" ]; then
			printf '%s\n' "$f"
			continue
		fi
		case "$r_sha" in
		'' | - | *[!0-9a-f]*) continue ;;
		esac
		[ "${#r_sha}" -ge 7 ] || continue
		# Prefix match: older ledger rows may hold abbreviated shas.
		case "$head" in
		"$r_sha"*)
			printf '%s\n' "$f"
			continue
			;;
		esac
		if [ -n "$mb" ]; then
			case "$range" in
			*" $r_sha"*) printf '%s\n' "$f" ;;
			esac
		elif git -C "$root" merge-base --is-ancestor "$r_sha" "$head" 2>/dev/null; then
			printf '%s\n' "$f"
		fi
	done
	rm -f "$lmap"
	return 0
}
