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
#                  scope, and every changed suite (#2726), passed at the content
#                  being pushed. For a script one passing suite is enough; where
#                  .claude/test-gate.yml says "push_needs: every-suite", every
#                  suite that names it on its covers line has to (#2743). The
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

for _ppg_lib in branch-review bats-scope test-pass; do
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

# (#2743) What a push here needs of a changed script's suites: "one-suite", or
# "every-suite" where .claude/test-gate.yml says "push_needs: every-suite". The
# file is read in the pushed commit and in the branch's base, and the stricter
# word holds: a branch cannot switch the rule off for its own push. rc 1, with
# the reason on stderr, when the file says a word that this gate does not know.
_push_needs() {
	local rev="" text="" value="" needs="one-suite"
	for rev in "$1" "$2"; do
		text=$(git -C "$REPO_ROOT" show "$rev:.claude/test-gate.yml" 2>/dev/null) || continue
		value=$(sed -nE '/^push_needs:/{s/^push_needs:[[:space:]]*//;s/[[:space:]]*(#.*)?$//;p;q;}' <<<"$text")
		case "$value" in
		every-suite) needs="every-suite" ;;
		one-suite | "") ;;
		*)
			echo "  .claude/test-gate.yml says 'push_needs: $value'. The push gate knows one-suite and every-suite." >&2
			return 1
			;;
		esac
	done
	echo "$needs"
}

# The scripts in test scope whose code changed, and the suites that changed, that
# have not passed at the pushed content (_lib/test-pass.sh), one per line. rc 1,
# with the reason on stderr, when that cannot be told.
_untested() {
	local base="$1" sha="$2" log="$REPO_ROOT/.claude/logs/bats-run.jsonl"
	local changed="" path="" plugin="" suites="" suite="" major="" red="" needs="" missing=""
	# An empty scope reads as "nothing to check", which would pass every push.
	if ! _have bats_in_scope; then
		echo "  _lib/bats-scope.sh did not load, so which scripts need tests is unknown. Fix the plugin install." >&2
		return 1
	fi
	if bats_scope_is_empty || bats_scope_is_unusable; then
		echo "  BATS_SCOPE_DIRS names no directory that exists here ('${BATS_SCOPE_DIRS-<unset>}'), so no script would be checked." >&2
		return 1
	fi
	if ! _have test_pass_check; then
		echo "  _lib/test-pass.sh did not load, so no test pass can be looked up. Fix the plugin install." >&2
		return 1
	fi
	needs=$(_push_needs "$base" "$sha") || return 1
	if [ "$needs" = "every-suite" ] && ! _have test_pass_suites_missing; then
		echo "  .claude/test-gate.yml asks for every suite, and this _lib/test-pass.sh is too old to say which ones. Fix the plugin install." >&2
		return 1
	fi
	changed=$(branch_review_names "$REPO_ROOT" "$base" "$sha" --diff-filter=d) || return 1
	plugin=$(branch_review_plugin_root "$REPO_ROOT" "$sha") || plugin=""
	while IFS= read -r path; do
		case "$path" in
		.claude/tests/*.bats) ;;
		*.sh) bats_in_scope "$path" || continue ;;
		*) continue ;;
		esac
		if branch_review_is_copy "$REPO_ROOT" "$sha" "$path" "$plugin" || test_pass_not_needed "$sha" "$path" "$base"; then
			continue
		fi
		red=""
		if suites=$(test_pass_check "$log" "$sha" "$path"); then
			# One suite passed, and none failed. (#2743) Where the repository asks
			# for it, every suite that names the script has to have passed.
			[ "$needs" = "every-suite" ] || continue
			missing=$(test_pass_suites_missing "$log" "$sha" "$path") || return 1
			[ -n "$missing" ] || continue
			while IFS= read -r suite; do
				red="$red; no pass yet: $(test_pass_command "$suite")"
			done <<<"$missing"
		else
			while IFS=$'\t' read -r suite major; do
				[ -z "$suite" ] || red="$red; failed last: $(test_pass_command "$suite" "$major") (bash $major)"
			done <<<"$suites"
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

	if ! base=$(branch_review_base "$REPO_ROOT" "$local_sha") || ! untested=$(_untested "$base" "$local_sha"); then
		refuse "cannot tell what in $branch was tested."
	elif [ -n "$untested" ]; then
		refuse "these have no test pass at the content being pushed:"
		printf '%s\n' "$untested" | sed 's/^/  /' >&2
		echo "  Run their suites: scripts/test-touched.sh" >&2
	fi
done

if [ "$FAILED" -eq 1 ]; then
	echo "Push refused." >&2
	exit 1
fi
exit 0
