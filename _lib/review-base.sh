#!/bin/bash
# set-u: opt-out — SOURCED library; every expansion is guarded, and shell options are the caller's business.
# auto-register: false
#
# (#2665) SSOT for "where does this branch's review scope start?"
#
# WHY THIS EXISTS. Every reader of "this branch's changes" computed it
# against the LOCAL base ref: `git diff main..HEAD`, `git rev-list
# main..HEAD`. After a squash merge and a rebase onto origin/main, local main
# is stale. It predates the squash commit the branch now sits on, so
# `main..HEAD` pulled already-merged files into the review scope, and the
# agents reviewed someone else's finished PR.
#
# Two-dot diffs had a second defect of the same kind: `git diff A..B` is
# `git diff A B`, a tree compare. When A moved on after the fork point, the
# diff also carried the inverse of every commit A gained. The merge-base is
# the only point that means "where this branch started".
#
# READERS, each resolving its base here:
#   hooks/phase1-launcher.sh, _lib/phase1-agent-prompt.sh  the Phase 1 scope and prompt
#   hooks/list-phase1-agents.sh, hooks/list-agent-files.sh which agents, on which files
#   hooks/_phase1-collect-logs.sh                          this branch's review rounds
#   hooks/phase0.5-{copilot,codex,gemini}-prefilter.sh     the prefilter diff
#   hooks/phase1-scaler.sh                                 the sensitive-path floor
#   scripts/ship-pr-cycle.sh (_review_base)                the phase-1 and phase-2 round
#                                                          counts, the branch-ready count
#   _lib/cr-phase2-coverage.sh                             the phase-2 graduation scope
#   _lib/branch-review.sh                                  what a branch changes: for its one
#                                                          review, and for the push gate
#   hooks/lint-gate-bash.sh                                the files that must lint clean
#   scripts/test-touched.sh                                the suites that route
#   _lib/prove-yourself-scope.sh                           the records that count
#
# RESOLUTION. The scope starts at merge-base(<head>, R), where R is the
# freshest ref available for the base name:
#   1. origin/<base>        the remote-tracking ref, i.e. what the PR is
#                           diffed against on the server
#   2. <base>@{upstream}    the base's configured upstream, for a remote
#                           that is not called origin
#   3. <base>               local only, no remote-tracking ref exists
# Steps 1 and 2 apply only when <base> is a plain branch name. A sha,
# `origin/main` or `HEAD~1` is used as given, so `origin/HEAD~1` can never
# be synthesised from a relative ref.
#
# NEVER FETCHES. Hooks must not touch the network. origin/<base> is only as
# fresh as the last fetch, which is still never older than a local <base>
# that `git pull` updates through the same fetch.
#
# API (each takes an optional repo dir, default the cwd):
#   review_base_sha <base> [dir] [head]  echoes merge-base(<head>, R) as a
#                                        full sha; rc 1 when R or the
#                                        merge-base cannot be resolved
#                                        (unrelated histories, shallow clone)
#   review_base_rev <base> [dir] [head]  the revision to write in a diff or
#                                        range: <base> itself while its tip
#                                        IS that merge-base (`main..HEAD` is
#                                        then exact, and the familiar name
#                                        stays in prompts and output), else
#                                        the merge-base sha. Always rc 0:
#                                        when nothing resolves it echoes
#                                        <base> unchanged, so the caller's
#                                        own validation and error text still
#                                        apply.
# review_base_sha prints nothing on rc 1, so
# `x=$(review_base_sha main) || x=main` keeps a caller's old behaviour.
#
# R itself is PRIVATE: _review_base_ref below. R is the remote-tracking TIP,
# not a point to diff from — `git diff "$(_review_base_ref main)"..HEAD` is
# the two-dot tree compare described above — and the public name it used to
# have sat one letter from review_base_rev.

# Echoes R; rc 1, printing nothing, when nothing resolves.
_review_base_ref() {
	local base="${1:-main}" dir="${2:-.}" up=""
	# show-ref --verify takes an exact ref name and no rev syntax.
	if git -C "$dir" show-ref --verify --quiet "refs/remotes/origin/$base" 2>/dev/null; then
		printf 'origin/%s\n' "$base"
		return 0
	fi
	if git -C "$dir" show-ref --verify --quiet "refs/heads/$base" 2>/dev/null; then
		up=$(git -C "$dir" rev-parse --abbrev-ref --symbolic-full-name "${base}@{upstream}" 2>/dev/null) || up=""
		if [ -n "$up" ] && git -C "$dir" rev-parse --verify --quiet "${up}^{commit}" >/dev/null 2>&1; then
			printf '%s\n' "$up"
			return 0
		fi
	fi
	if git -C "$dir" rev-parse --verify --quiet "${base}^{commit}" >/dev/null 2>&1; then
		printf '%s\n' "$base"
		return 0
	fi
	return 1
}

review_base_sha() {
	local base="${1:-main}" dir="${2:-.}" head="${3:-HEAD}" ref="" mb=""
	ref=$(_review_base_ref "$base" "$dir") || return 1
	mb=$(git -C "$dir" merge-base "$head" "$ref" 2>/dev/null) || return 1
	[ -n "$mb" ] || return 1
	printf '%s\n' "$mb"
}

review_base_rev() {
	local base="${1:-main}" dir="${2:-.}" head="${3:-HEAD}" mb="" tip=""
	mb=$(review_base_sha "$base" "$dir" "$head") || {
		printf '%s\n' "$base"
		return 0
	}
	tip=$(git -C "$dir" rev-parse --verify --quiet "${base}^{commit}" 2>/dev/null) || tip=""
	if [ "$tip" = "$mb" ]; then
		printf '%s\n' "$base"
	else
		printf '%s\n' "$mb"
	fi
}
