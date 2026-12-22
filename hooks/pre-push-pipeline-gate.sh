#!/bin/bash
set -euo pipefail
# auto-register: false
# (Invoked by .git/hooks/pre-push, not a Claude tool-use hook —
#  install-hooks.sh skips opted-out files.)
#
# git pre-push hook. Git writes one line per pushed ref to stdin:
#   <local_ref> <local_sha> <remote_ref> <remote_sha>
#
# WHAT IT ASKS
#   of a branch    (#2717) its one local review is recorded, no blocker is
#                  open, and the branch has not outgrown it
#                  (_lib/branch-review.sh); and every changed script in test
#                  scope passed its tests at the content being pushed. The
#                  plugin tested a consumer's byte copies of its files.
#   of a v* tag    .claude/scripts/deploy/tag-eligibility.sh agrees, where the
#                  repository has one (#521): a release must be deployed.
#   of the rest    nothing: other tags, and deletions.
#
# FAILS CLOSED. What cannot be checked is refused, with the reason.
#
# PIPELINE_GATE_SKIP=1 skips all of it, for an emergency the owner has
# approved. It is logged, and a skip that cannot be logged is refused.

# This script's real directory. .git/hooks/pre-push may be a SYMLINK to it, at
# another depth, where ../_lib is not (#2252). The hop count ends a cycle;
# plain `readlink` is what stock macOS has. When the chain cannot be followed
# PPG_DIR is empty or wrong, no library loads, and the push is refused below.
_ppg_self="${BASH_SOURCE[0]:-$0}"
_ppg_hops=0
while [ -L "$_ppg_self" ] && [ "$_ppg_hops" -lt 40 ]; do
	_ppg_hops=$((_ppg_hops + 1))
	_ppg_link="$(readlink "$_ppg_self" 2>/dev/null)" || break
	case "$_ppg_link" in
	/*) _ppg_self="$_ppg_link" ;;
	*)
		# A relative link is relative to the link's own directory.
		_ppg_parent="$(CDPATH='' cd -- "$(dirname "$_ppg_self")" 2>/dev/null && pwd)" || _ppg_parent=""
		[ -n "$_ppg_parent" ] || break
		_ppg_self="$_ppg_parent/$_ppg_link"
		;;
	esac
done
PPG_DIR="$(CDPATH='' cd -- "$(dirname "$_ppg_self")" 2>/dev/null && pwd)" || PPG_DIR=""

for _ppg_lib in branch-review bats-scope bats-baseline semantic-hash; do
	# A library that is missing is reported where its function is needed.
	# shellcheck source=/dev/null
	[ ! -r "$PPG_DIR/../_lib/$_ppg_lib.sh" ] || . "$PPG_DIR/../_lib/$_ppg_lib.sh"
done

_have() { [ "$(type -t "$1" 2>/dev/null)" = "function" ]; }

# v0.31 #228: fail-soft hook-wiring drift advisory. Defined ABOVE the
# SOURCED_FOR_TEST early-return so bats can source + exercise it. Runs the orphan
# detector (--strict exits 1 on any auto-register:true hook missing from
# ~/.claude/settings.json) and WARNS to stderr — it NEVER blocks the push (the
# wiring is per-machine; a hard block would wedge a fresh clone). Always rc 0.
_orphan_hook_advisory() {
	local repo_root="${1:-${REPO_ROOT:-$(git rev-parse --show-toplevel 2>/dev/null || pwd)}}"
	[ "${ORPHAN_HOOK_CHECK_SKIP:-0}" = "1" ] && return 0
	local detect="$repo_root/scripts/discover-orphan-hooks.sh"
	[ -x "$detect" ] || return 0
	local out rc=0
	out=$("$detect" --strict 2>&1) || rc=$?
	# discover-orphan-hooks exit codes: 0=clean, 1=orphans found, 2=precondition
	# error (missing settings.json / jq / hooks dir). #228 r1: distinguish them —
	# a tooling/precondition error must NOT be framed as "drift" with a
	# register-hook remediation that wouldn't resolve it (misleading on a fresh
	# clone). All paths still return 0 — the advisory never blocks the push.
	case "$rc" in
	0) : ;; # clean — silent
	1)
		echo "pre-push-pipeline-gate: hook-wiring drift (advisory — NOT blocking the push):" >&2
		printf '%s\n' "$out" | sed 's/^/  /' >&2
		echo "  → Run: scripts/register-hook.sh --all-auto-register" >&2
		;;
	*)
		echo "pre-push-pipeline-gate: orphan-hook check could not run (detector rc=$rc, advisory skipped):" >&2
		printf '%s\n' "$out" | sed 's/^/  /' >&2
		;;
	esac
	return 0
}

# A script's tests count when they passed at the pushed content this recently.
# The content hash is what ties the pass to the script; the age only bounds
# how far everything around it can have moved. A day, not the commit gate's
# hour: CodeRabbit's rounds are hours apart, and nothing in the script has
# changed in between.
BATS_PASS_SECONDS=86400

# What the log of scripts/test.sh says of <path> at <hash>: "recent" for a pass
# since <epoch>, and "red", the suite and its bash for every suite whose LAST
# run at that content failed, for each major version of bash by itself. An
# earlier pass does not outweigh that: something the script depends on may have
# changed in between. A row that names no version ran the current one.
_test_results() {
	jq -nRr --arg path "$2" --arg hash "$3" --argjson since "$4" '
		[inputs | fromjson? | select(type == "object")
			| select(try (.tested_files | any(.path == $path and .hash == $hash)) catch false)
			| {suite: (.file // ""), bash: (.shell_major // 5),
				pass: (.status == "pass"), at: ((.ts // "" | fromdateiso8601?) // 0)}]
		| group_by([.suite, .bash])[] | max_by(.at)
		| if .pass | not then "red\t\(.suite)\t\(.bash)"
		  elif .at > $since then "recent" else empty end
	' "$1" 2>/dev/null
}

# The changed scripts in test scope that have no such pass, or whose tests
# failed last, one per line. rc 1, with the reason on stderr, when that cannot
# be told.
_untested_scripts() {
	local base="$1" sha="$2" log="$REPO_ROOT/.claude/logs/bats-run.jsonl"
	local changed="" path="" hash="" now="" plugin="" word="" suite="" major="" recent="" red=""
	# An empty scope reads as "nothing to check", which would pass every push.
	if ! _have bats_in_scope; then
		echo "  _lib/bats-scope.sh did not load, so which scripts need tests is unknown. Fix the plugin install." >&2
		return 1
	fi
	if bats_scope_is_empty || bats_scope_is_unusable; then
		echo "  BATS_SCOPE_DIRS names no directory that exists here ('${BATS_SCOPE_DIRS-<unset>}'), so no script would be checked." >&2
		return 1
	fi
	# The log holds semantic hashes. A plain one would match none of its rows.
	if ! _have compute_semantic_hash_blob; then
		echo "  _lib/semantic-hash.sh did not load, so no test pass can be looked up. Fix the plugin install." >&2
		return 1
	fi
	changed=$(branch_review_names "$REPO_ROOT" "$base" "$sha" --diff-filter=d) || return 1
	plugin=$(branch_review_plugin_root "$REPO_ROOT" "$sha") || plugin=""
	now=$(date -u +%s)
	while IFS= read -r path; do
		case "$path" in *.sh) ;; *) continue ;; esac
		if ! bats_in_scope "$path" || branch_review_is_copy "$REPO_ROOT" "$sha" "$path" "$plugin"; then
			continue
		fi
		# A script may say that it needs none.
		grep -qE '^#[[:space:]]*bats-required:[[:space:]]*0\b' < <(git show "$sha:$path" | head -5) && continue
		hash=$(compute_semantic_hash_blob "$sha:$path") || hash=""
		recent="" red=""
		if [ -n "$hash" ] && [ -r "$log" ]; then
			while IFS=$'\t' read -r word suite major; do
				if [ "$word" = "recent" ]; then
					recent=1
				elif [ "$word" = "red" ] && git cat-file -e "$sha:$suite" 2>/dev/null; then
					# A suite that is gone cannot pass again, so it does not count.
					red="$red; failed last: scripts/test.sh --shell $([ "$major" != 3 ] || echo /bin/)bash $suite (bash $major)"
				fi
			done < <(_test_results "$log" "$path" "$hash" "$((now - BATS_PASS_SECONDS))")
			if [ -z "$red" ]; then
				[ -z "$recent" ] || continue
				# Or the weekly baseline, under both bash versions (#2645).
				_have bats_baseline_blesses && bats_baseline_blesses "$log" "$path" "$hash" "$((now - 604800))" && continue
			fi
		fi
		printf '%s%s\n' "$path" "$red"
	done <<<"$changed"
}

[ "${SOURCED_FOR_TEST:-0}" = "1" ] && return 0

REPO_ROOT=$(git rev-parse --show-toplevel 2>/dev/null) || REPO_ROOT=""
if [ -z "$REPO_ROOT" ]; then
	echo "pre-push-pipeline-gate: cannot resolve the repository root, so nothing can be checked. Push refused." >&2
	exit 1
fi

_orphan_hook_advisory "$REPO_ROOT"

if [ "${PIPELINE_GATE_SKIP:-0}" = "1" ]; then
	# (#2567) No row in the log, no skip: the row is the only lasting sign
	# that the owner approved this one. `declare -F`, not `command -v`: a
	# program of that name on PATH must not stand in for the writer.
	if [ -r "$PPG_DIR/../_lib/pipeline-skip.sh" ]; then
		# shellcheck source=../_lib/pipeline-skip.sh
		. "$PPG_DIR/../_lib/pipeline-skip.sh" || true
	fi
	if ! declare -F pipeline_skip_log >/dev/null 2>&1; then
		echo "pre-push-pipeline-gate: _lib/pipeline-skip.sh is unavailable, so the skip cannot be logged. Push refused." >&2
		exit 1
	fi
	pipeline_skip_log "pre-push" || {
		echo "pre-push-pipeline-gate: the skip could not be logged (see above). Push refused." >&2
		exit 1
	}
	echo "pre-push-pipeline-gate: skipped by PIPELINE_GATE_SKIP, and logged." >&2
	exit 0
fi

FAILED=0
refuse() {
	printf 'pre-push-pipeline-gate: %s\n' "$@" >&2
	FAILED=1
}

while read -r local_ref local_sha remote_ref _; do
	case "$local_sha" in
	*[!0]*) ;;
	*) continue ;; # all zeros: a deletion
	esac
	case "$local_ref" in
	refs/tags/v[0-9]*)
		tag=${local_ref#refs/tags/}
		eligible="$REPO_ROOT/.claude/scripts/deploy/tag-eligibility.sh"
		if [ -x "$eligible" ] && ! "$eligible" "$tag" >&2; then
			refuse "tag $tag is not eligible for release yet (see above)."
		fi
		continue
		;;
	refs/tags/*) continue ;;
	esac

	# `git push origin HEAD:refs/heads/x` has no branch on its left side.
	branch=${local_ref#refs/heads/}
	[ "$branch" != "$local_ref" ] || branch=${remote_ref#refs/heads/}

	if ! _have branch_review_check; then
		refuse "_lib/branch-review.sh did not load, so the review of $branch cannot be checked. Fix the plugin install."
		continue
	fi
	review=$(branch_review_check "$REPO_ROOT" "$branch" "$local_sha") || refuse "$review"

	if ! base=$(branch_review_base "$REPO_ROOT" "$local_sha") || ! untested=$(_untested_scripts "$base" "$local_sha"); then
		refuse "cannot tell which scripts in $branch were tested."
	elif [ -n "$untested" ]; then
		refuse "these scripts have no test pass at the content being pushed:"
		printf '%s\n' "$untested" | sed 's/^/  /' >&2
		echo "  Run their suites: scripts/test-touched.sh" >&2
	fi
done

if [ "$FAILED" -eq 1 ]; then
	echo "Push refused." >&2
	exit 1
fi
exit 0
