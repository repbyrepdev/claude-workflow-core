#!/bin/bash
set -euo pipefail
# v4.20 (#519): github-pr-merge skill wrapper.
# Validates required checks, resolves stranded CR threads, requires explicit
# user gate, merges, and optionally auto-tags + invokes auto-release.sh.
# Sets SKILL_WRAPPER=1 so skill-bypass-guard allows gh pr merge.
#
# Usage:
#   .claude/skills/github-pr-merge/run.sh --pr <num> \
#     [--squash|--merge|--rebase] [--delete-branch] [--tag vX.Y.Z] [--auto]
#
# Defaults: --squash --delete-branch.
# If --tag is provided, runs auto-release.sh after merge (respecting
# ACTIONS_MODE guard via auto-release.sh's own check).
#
# --auto (#2487, gold-standard merge model): ARM GitHub native auto-merge
# instead of merging now. The platform merges when the branch ruleset is
# satisfied — two-party review is enforced ONLY when that ruleset requires
# an approving review (GitHub blocks author self-approval; CodeRabbit
# satisfies it via request_changes_workflow). On a repo without a
# review-required rule, --auto merges on green required checks alone.
# Of the immediate path's gates, the one for failed checks runs here too:
# GitHub holds the merge only for REQUIRED checks (#2725). The mergeable
# bail and the stranded-thread check do not run. CAVEAT:
# gh's clean-status fallback merges an already-green PR IMMEDIATELY
# instead of arming — the wrapper verifies the outcome post-call and
# reports which happened (post-merge steps run in neither case).
# Incompatible with --tag (the tag needs the merge commit; tag after the
# platform merges).
#
# The repository's own checks (#2733): every .claude/hooks/*-pre-merge.sh runs
# once this wrapper's own checks of the pull request have passed, before the
# approval gate and the merge (or the arming), with the pull request's number
# and the verified head as its arguments. One that fails refuses the merge,
# and so does one that can't run: nothing is merged, and the exit code is 3.
# The hooks are those of the checkout that this runs in, so run it from a
# current checkout of the default branch. With --auto they judge the head at
# the arming only: GitHub merges a later push unasked. A repository's steps
# after the merge are its *-post-merge.sh hooks, which can only warn.
#
# Exit code 3 is for a pre-merge hook that refused, and for nothing else. Any
# other code but 0 is this wrapper's own trouble, before or after the merge:
# its last lines say which.

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
# v0.6.7 (#15): REPO_ROOT via git rev-parse (works whether the wrapper
# lives in consumer .claude/skills/<name>/ or in plugin-cache
# <cache>/skills/<name>/). Fallback to SCRIPT_DIR ancestor for the
# legacy in-repo invocation path. `{ ... ; }` grouping avoids the
# v0.6.5 precedence bug (newline-corrupted REPO_ROOT).
REPO_ROOT=$(git rev-parse --show-toplevel 2>/dev/null || { cd "$SCRIPT_DIR/../../.." && pwd; })
# skill-common.sh sits next to this wrapper in BOTH the consumer
# (.claude/skills/_lib/) and the plugin cache (<cache>/skills/_lib/) —
# relative-to-SCRIPT_DIR resolves either way.
# shellcheck source=../_lib/skill-common.sh
source "$SCRIPT_DIR/../_lib/skill-common.sh"

PR=""
METHOD="--squash"
DELETE_BRANCH=1
TAG=""
AUTO=0

while [ $# -gt 0 ]; do
	case "$1" in
	--pr)
		[ $# -ge 2 ] || {
			echo "error: --pr requires a value" >&2
			exit 2
		}
		PR="$2"
		shift 2
		;;
	--squash | --merge | --rebase)
		METHOD="$1"
		shift
		;;
	--delete-branch)
		DELETE_BRANCH=1
		shift
		;;
	--no-delete-branch)
		DELETE_BRANCH=0
		shift
		;;
	--tag)
		[ $# -ge 2 ] || {
			echo "error: --tag requires a value" >&2
			exit 2
		}
		TAG="$2"
		shift 2
		;;
	--auto)
		AUTO=1
		shift
		;;
	-h | --help)
		grep '^#' "$0" | sed 's/^# \?//'
		exit 0
		;;
	--yes | --approve)
		# #2544: non-interactive approval WITHOUT an env-var prefix. See
		# skc_approve_or_exit in ../_lib/skill-common.sh.
		# shellcheck disable=SC2034 # read by skc_approve_or_exit (sourced lib)
		SKC_ASSUME_YES=1
		shift
		;;
	*)
		echo "unknown arg: $1" >&2
		exit 2
		;;
	esac
done

if [ -z "$PR" ] || ! [[ $PR =~ ^[0-9]+$ ]]; then
	echo "Usage: $0 --pr <num> [--squash|--merge|--rebase] [--delete-branch|--no-delete-branch] [--tag vX.Y.Z] [--auto]" >&2
	exit 2
fi

if [ "$AUTO" = "1" ] && [ -n "$TAG" ]; then
	echo "error: --tag is incompatible with --auto — the tag needs the merge commit; tag after the platform merges" >&2
	exit 2
fi

# Pre-merge state check. gh's list of the checks has runs (Actions and
# CodeRabbit) as well as commit statuses, and a check that ran more than once
# with its newest run for each event. Reading only commit statuses made every
# failed run invisible here (#2725).
STATE=$(gh pr view "$PR" --json state,mergeable,mergeStateStatus,headRefOid \
	--jq '{state, mergeable, mergeStateStatus, head: .headRefOid}')
checks=$(gh_read pr checks "$PR" --json name,state --jq '[.[] | {context: .name, state}]' 2>&1) || case "$checks" in
*"no checks reported"*) checks='[]' ;;
*)
	echo "error: could not read the checks of PR #$PR: $checks" >&2
	exit 2
	;;
esac
STATE=$(jq -c --argjson checks "$checks" '. + {$checks}' <<<"$STATE")
echo "=== Pre-merge state for PR #$PR ==="
printf '%s\n' "$STATE" | jq .

# #2567: hoisted once — the gate pins this exact sha, and both merge
# calls pass it to --match-head-commit. On the immediate path GitHub
# refuses the merge if the head moved after gate verification; on the
# --auto path the pin is validated at the ARM call only — once armed,
# post-arm drift is governed by the branch ruleset (see the drift note
# in SKILL.md). Guarded: rc failure aborts via set -e, and the 40-hex
# check below catches the rc-0 degenerate (`jq -r` prints the STRING
# "null" for a missing field) so a wrapper data bug is named here, not
# misreported downstream as a policy refusal.
HEAD_OID=$(printf '%s' "$STATE" | jq -r '.head')
if ! [[ $HEAD_OID =~ ^[0-9a-f]{40}$ ]]; then
	echo "error: headRefOid from gh pr view is '$HEAD_OID' (want 40-hex) — gh payload drift? STATE: $STATE" >&2
	exit 2
fi
OWNER_NAME=$(skc_repo_owner_name)
# Same fail-fast posture as the HEAD_OID guard: a malformed slug (no
# slash — e.g. gh answering the wrong field) must be named HERE, not
# surface as the gate's bad-args refusal ("approval gate refused" would
# misattribute a wrapper data bug to policy).
if [[ $OWNER_NAME != */* ]]; then
	echo "error: repo slug from gh is '$OWNER_NAME' (want owner/name) — gh payload drift?" >&2
	exit 2
fi

# merged_at_verified_head RC LABEL (#2687): after a `gh pr merge` call (LABEL)
# exited RC, ask GitHub whether the PR merged anyway at the gate-verified
# head. That happens when gh merges on GitHub and then fails to delete the
# local branch, because a worktree has it checked out. Returns 0 when it
# did. Otherwise it says why the merge failed and returns 1: a PR merged at
# another head (someone merged a newer push), or at a head GitHub doesn't
# report, is not this skill's merge, so no post-merge step may run for it.
merged_at_verified_head() {
	local rc="$1" label="$2" merged merged_head
	merged=$(gh pr view "$PR" --json state,headRefOid --jq '"\(.state) \(.headRefOid)"' 2>/dev/null) || merged=""
	[ "$merged" = "MERGED $HEAD_OID" ] && return 0
	case "$merged" in
	MERGED\ *)
		merged_head=${merged#MERGED }
		case "$merged_head" in "" | null) merged_head="(not reported)" ;; esac
		echo "$label failed (rc=$rc). PR #$PR is merged, but at head $merged_head, not the gate-verified $HEAD_OID. Not running the post-merge steps for a head this skill did not verify." >&2
		;;
	*)
		echo "$label failed (rc=$rc). If the error above says the head branch was modified: the head moved past the gate-verified sha $HEAD_OID — re-run this skill to re-gate the new head." >&2
		;;
	esac
	return 1
}

# checks_that failed|running: those checks of STATE, as a list. A check passes
# with one of three results. Anything else it ends with is a failure, a result
# this has never heard of included.
checks_that() {
	jq -c --arg which "$1" '
		def stands: if IN("PENDING", "EXPECTED", "QUEUED", "IN_PROGRESS", "WAITING", "REQUESTED") then "running"
			elif IN("SUCCESS", "NEUTRAL", "SKIPPED") then "passed" else "failed" end;
		[.checks[] | select((.state | stands) == $which)]' <<<"$STATE"
}

# unattended: true when nobody is asked before the merge, because of --yes or
# because there is no terminal.
unattended() { [ "${SKC_ASSUME_YES:-0}" = "1" ] || [ ! -t 0 ]; }

# stop_on_failed_checks: names the checks that failed, and refuses when nobody
# is asked: the whole point of the wrapper is to be a safer merge gate.
stop_on_failed_checks() {
	local failed count
	failed=$(checks_that failed)
	count=$(jq 'length' <<<"$failed")
	[ "$count" != "0" ] || return 0
	echo "⚠ $count FAILED check(s):" >&2
	jq -r '.[] | "    - \(.context) (\(.state))"' <<<"$failed" >&2
	unattended || return 0
	echo "Refusing to merge over FAILED checks with nobody to ask (--yes, or no terminal)." >&2
	exit 2
}

# run_pre_merge_hooks: the repository's own checks, before anything is merged
# or armed (#2733). Every .claude/hooks/*-pre-merge.sh, in name order, gets the
# pull request's number and the head that this wrapper verified. A hook that
# fails stops here with exit 3, and its output says why. A hook that can't run
# stops here too (no executable bit, or a link to nowhere): a check that can't
# run must not count as passed. And a pull request is never judged by its own
# copy of a check, which is what a checkout on the pull request's head has.
run_pre_merge_hooks() {
	local hook rc
	for hook in "$REPO_ROOT"/.claude/hooks/*-pre-merge.sh; do
		[ -e "$hook" ] || [ -L "$hook" ] || continue
		echo "=== Pre-merge hook: ${hook##*/} ==="
		if [ "$(git -C "$REPO_ROOT" rev-parse -q --verify HEAD 2>/dev/null)" = "$HEAD_OID" ]; then
			echo "✗ This checkout stands on the head of PR #$PR, so its hooks are the pull request's own copies: PR #$PR is not merged. Merge from a checkout of the default branch." >&2
			exit 3
		fi
		if [ ! -f "$hook" ] || [ ! -x "$hook" ]; then
			echo "✗ ${hook##*/} can't run (no executable bit, or a link to nowhere), so the repository's check didn't: PR #$PR is not merged. Mend the file, commit that, and merge again." >&2
			exit 3
		fi
		rc=0
		"$hook" "$PR" "$HEAD_OID" 2>&1 || rc=$?
		if [ "$rc" -ne 0 ]; then
			echo "✗ ${hook##*/} refused (exit $rc): PR #$PR is not merged. What it printed is above." >&2
			[ "$AUTO" != "1" ] || echo "  A pull request that was armed earlier stays armed: gh pr merge --disable-auto $PR" >&2
			exit 3
		fi
	done
}

# --auto (#2487): ARM platform auto-merge and exit. The mergeable bail and
# the stranded-thread check below do not run — GitHub holds the merge until
# the branch ruleset is satisfied, WHATEVER it requires. NOTE
# (Phase 1 r1): gh's clean-status fallback means a PR that ALREADY
# satisfies the ruleset is merged IMMEDIATELY by this call rather than
# armed — the post-call verification below detects which outcome happened
# and says so, because the post-merge steps (checkout main, tag, trivy,
# auto-close-parent) do NOT run in this path either way.
if [ "$AUTO" = "1" ]; then
	# Refuse deterministically before spending the approval on a PR that
	# cannot be armed (already merged/closed).
	pr_state=$(printf '%s' "$STATE" | jq -r '.state')
	if [ "$pr_state" != "OPEN" ]; then
		echo "PR #$PR is $pr_state — cannot arm auto-merge; refusing" >&2
		exit 2
	fi
	# The ruleset holds the merge only for REQUIRED checks, so any other that
	# failed would ride through (#2725).
	stop_on_failed_checks
	# The repository's own checks come before the approval gate, which can
	# post a comment on the pull request (#2733).
	run_pre_merge_hooks
	# #2567: approving-review gate — runs in the arm path too. Until the
	# native ruleset requires an approving review, an armed PR would merge
	# on green checks alone; the wrapper is the only place the policy holds.
	if ! "$SCRIPT_DIR/_approval-gate.sh" --pr "$PR" \
		--head "$HEAD_OID" --owner-name "$OWNER_NAME"; then
		echo "approval gate refused — not arming auto-merge for PR #$PR" >&2
		exit 2
	fi
	skc_approve_or_exit "Arm auto-merge for PR #$PR ($METHOD)? The platform merges when the branch ruleset is satisfied (whatever it requires)"
	# Pin the merge to the head the operator just approved: a push between
	# this approval and the platform merge would otherwise merge a commit
	# nobody reviewed (arm-time TOCTOU). --match-head-commit makes GitHub
	# refuse the merge if the head has moved past the approved sha.
	MERGE_ARGS=(pr merge "$PR" "$METHOD" --auto --match-head-commit "$HEAD_OID")
	# Kept for the clean-status fallback (an immediate merge DOES honor it).
	# On a genuinely armed PR gh exits before any merge, so deletion is
	# governed solely by the repo's delete-branch-on-merge setting — the
	# outcome echo below tells the truth per that setting.
	[ "$DELETE_BRANCH" = "1" ] && MERGE_ARGS+=(--delete-branch)
	# rc-captured for the same designed-TOCTOU framing as the immediate
	# path (#2567 r3): an arm-time --match-head-commit refusal means the
	# head moved since gate verification.
	arm_rc=0
	SKILL_WRAPPER=1 gh "${MERGE_ARGS[@]}" || arm_rc=$?
	if [ "$arm_rc" -ne 0 ]; then
		# #2687: the clean-status fallback merges at once and then deletes the
		# local branch, which fails when a worktree has it checked out. A
		# merge at the verified head goes on to the outcome report below.
		merged_at_verified_head "$arm_rc" "gh pr merge --auto" || exit 2
		echo "⚠ gh pr merge --auto exited $arm_rc, but GitHub shows PR #$PR merged at the gate-verified head $HEAD_OID. The error above is likely the local branch cleanup: a worktree that has the branch checked out keeps it, so delete it once that worktree is done." >&2
	fi
	# Verify the outcome instead of asserting it: gh rc 0 covers BOTH
	# "armed" and "merged immediately" (clean-status fallback).
	# #2489: rc-capture — the merge/arm side effect ALREADY HAPPENED, so a
	# failing verification query (network blip, gh version lacking a field)
	# must degrade to a WARN + exit 0, never a set -e death that eats the
	# outcome report (observed live on #2488: mergeQueueEntry was not a
	# valid gh --json field and the wrapper died post-merge). Merge-queue
	# membership is therefore probed via a separate rc-captured GraphQL
	# query (gh's --json export-field allowlist has no queue field on this
	# gh version).
	post_rc=0
	# stderr captured SEPARATELY from stdout (one temp file reused by both
	# probes): a stray gh notice on stderr would otherwise pollute the
	# jq-parsed payloads (POST JSON / post_queued boolean). mktemp failure
	# degrades to /dev/null — payloads stay clean, diagnostics reduce to rc.
	_verr=$(mktemp "${TMPDIR:-/tmp}/ghpm-verr.XXXXXX" 2>/dev/null) || _verr=""
	POST=$(gh pr view "$PR" --json state,autoMergeRequest,headRefOid \
		--jq '{state: .state, armed: (.autoMergeRequest != null), head: .headRefOid}' \
		2>"${_verr:-/dev/null}") || post_rc=$?
	if [ "$post_rc" -ne 0 ]; then
		post_err=""
		[ -n "$_verr" ] && {
			post_err=$(cat "$_verr" 2>/dev/null)
			rm -f "$_verr"
		}
		echo "⚠ outcome verification unavailable (gh pr view failed rc=$post_rc): ${post_err:-no stderr}" >&2
		echo "  The merge/arm call itself exited 0 — verify manually: gh pr view $PR --json state,autoMergeRequest" >&2
		exit 0
	fi
	post_state=$(printf '%s' "$POST" | jq -r '.state')
	post_armed=$(printf '%s' "$POST" | jq -r '.armed')
	post_head=$(printf '%s' "$POST" | jq -r '.head')
	# Queue probe (probe_rc-captured; queue-less repos yield false, a FAILED
	# probe yields "unknown" + WARN — never coerced to false, which would
	# escalate a successful enqueue into the exit-2 branch below).
	probe_rc=0
	# OWNER_NAME hoisted at the top (#2567) — guaranteed non-empty past
	# that guarded assignment, so no re-resolution or empty-slug arm here.
	# -f (raw string) for the String! vars — -F would type-coerce a numeric-
	# looking owner/name into an Int and fail GraphQL validation; -F stays
	# correct for the Int! PR number.
	post_queued=$(gh api graphql -f query='query($o:String!,$r:String!,$n:Int!){repository(owner:$o,name:$r){pullRequest(number:$n){mergeQueueEntry{position}}}}' \
		-f o="${OWNER_NAME%%/*}" -f r="${OWNER_NAME##*/}" \
		-F n="$PR" --jq '(.data.repository.pullRequest.mergeQueueEntry != null)' \
		2>"${_verr:-/dev/null}") || probe_rc=$?
	probe_err=""
	[ -n "$_verr" ] && {
		probe_err=$(cat "$_verr" 2>/dev/null)
		rm -f "$_verr"
	}
	if [ "$probe_rc" -ne 0 ]; then
		echo "⚠ merge-queue probe unavailable (rc=$probe_rc): ${probe_err:-no stderr}" >&2
		post_queued="unknown"
	elif [ "$post_queued" != "true" ]; then
		post_queued="false"
	fi
	if [ "$post_state" = "MERGED" ]; then
		echo "⚠ PR #$PR already satisfied the ruleset — gh merged it IMMEDIATELY (clean-status fallback); auto-merge was NOT armed."
		echo "  Post-merge steps did NOT run in this path: checkout main + pull, auto-close-parent, trivy, tag."
		echo "  Run them via the repo's post-merge flow (or re-invoke this skill's immediate path conventions manually)."
	elif [ "$post_state" = "OPEN" ] && [ "$post_armed" = "true" ]; then
		echo "✓ Auto-merge armed for PR #$PR ($METHOD) at head $post_head — the platform merges when the branch ruleset is satisfied."
		echo "  Two-party review holds ONLY if the ruleset requires an approving review (author self-approval is blocked by GitHub)."
		echo "  A push after arming re-verifies checks but NOT stale approvals unless the ruleset dismisses them — see SKILL.md."
		if del_setting=$(gh repo view --json deleteBranchOnMerge --jq '.deleteBranchOnMerge' 2>/dev/null); then
			if [ "$del_setting" = "true" ]; then
				echo "  Branch cleanup: GitHub auto-deletes the head branch on merge (repo setting)."
			elif [ "$DELETE_BRANCH" = "1" ]; then
				echo "  ⚠ --delete-branch has no effect on an ARMED merge and repo auto-delete is OFF — delete the branch manually after the platform merges." >&2
			fi
		fi
		echo "  Poll: gh pr view $PR --json state,autoMergeRequest"
	elif [ "$post_state" = "OPEN" ] && [ "$post_queued" = "true" ]; then
		echo "✓ PR #$PR entered the merge queue ($METHOD) — the platform merges when the queue processes it."
		echo "  Watch the queue on the PR page (gh pr view has no queue field on this gh version); merged-state poll: gh pr view $PR --json state"
	elif [ "$post_queued" = "unknown" ]; then
		# The merge/arm side effect already happened; a failed PROBE must not
		# report failure (same posture as the POST-failure WARN above).
		echo "⚠ PR #$PR is $post_state, armed=$post_armed, queue state UNKNOWN (probe failed) — check queue membership on the PR page (not visible to gh pr view); state/armed: gh pr view $PR --json state,autoMergeRequest" >&2
		exit 0
	else
		echo "gh exited 0 but PR #$PR is $post_state, armed=$post_armed, queued=$post_queued — neither merged, armed, nor queued; investigate" >&2
		exit 2
	fi
	exit 0
fi

# Bail if not mergeable. Note: UNKNOWN (GitHub still computing mergeable
# state) is treated the same as CONFLICTING here — if you hit UNKNOWN
# repeatedly, re-run after ~30s so GH's background job finishes.
mergeable=$(printf '%s' "$STATE" | jq -r .mergeable)
if [ "$mergeable" != "MERGEABLE" ]; then
	echo "PR #$PR is not mergeable (mergeable=$mergeable) — refusing" >&2
	exit 2
fi

stop_on_failed_checks
# One still running did not fail, and does not stop the merge.
PENDING_JSON=$(checks_that running)
pending_count=$(printf '%s' "$PENDING_JSON" | jq 'length')
if [ "$pending_count" != "0" ]; then
	echo "ℹ $pending_count check(s) still running:" >&2
	printf '%s' "$PENDING_JSON" | jq -r '.[] | "    - " + .context' >&2
fi

# Stranded-thread check (isResolved=false + isOutdated=true means CR
# flagged something that's now been fixed but not marked resolved).
# OWNER_NAME hoisted to the top with HEAD_OID (#2567).
OWNER="${OWNER_NAME%/*}"
NAME="${OWNER_NAME#*/}"
if ! STRANDED=$(gh_read api graphql -f query="query { repository(owner: \"$OWNER\", name: \"$NAME\") { pullRequest(number: $PR) { reviewThreads(first: 100) { nodes { isResolved isOutdated } } } } }" \
	--jq '[.data.repository.pullRequest.reviewThreads.nodes[] | select(.isResolved == false and .isOutdated == true)] | length'); then
	echo "⚠ stranded-thread query failed: $STRANDED" >&2
	echo "  Cannot verify PR #$PR is clear of unresolved CR threads — investigate before merge." >&2
	# Nobody is asked: refuse rather than merge in the dark, as above.
	if unattended; then
		echo "Refusing to merge when the stranded-thread check couldn't run, with nobody to ask." >&2
		exit 2
	fi
elif [ "$STRANDED" != "0" ]; then
	echo "⚠ $STRANDED stranded review thread(s) (isResolved=false + isOutdated=true) — consider resolving via GraphQL before merge" >&2
fi

# The repository's own checks (#2733): after this wrapper's own look at the
# pull request, and before the approval gate, which can post a comment.
run_pre_merge_hooks

# #2567: approving-review gate (SSOT: the default branch's
# .github/approval-policy.yml). Refuses without an APPROVED bot review
# at the final head; when CR has verifiably converged but skipped the
# record, the gate nudges (`@coderabbitai approve`) and waits for the
# real record — NOTE that nudge is a public PR comment posted BEFORE the
# operator prompt below (accepted trade-off: running this wrapper IS
# merge intent; the prompt is only ever offered on a policy-satisfying
# PR).
if ! "$SCRIPT_DIR/_approval-gate.sh" --pr "$PR" \
	--head "$HEAD_OID" --owner-name "$OWNER_NAME"; then
	echo "approval gate refused — not merging PR #$PR" >&2
	exit 2
fi

echo ""
skc_approve_or_exit "Merge PR #$PR ($METHOD)?"

# Merge — pinned to the head the gate verified (#2567): a push landing
# during the nudge poll or the prompt would otherwise merge a sha no bot
# approved. GitHub refuses the merge if the head moved (same pin the
# --auto arm path has always had).
MERGE_ARGS=(pr merge "$PR" "$METHOD" --match-head-commit "$HEAD_OID")
[ "$DELETE_BRANCH" = "1" ] && MERGE_ARGS+=(--delete-branch)
# rc-captured: a --match-head-commit refusal is the DESIGNED TOCTOU
# outcome (head moved between gate verification and merge), not an
# anomaly — frame it instead of dying on gh's terse error alone (#2567).
merge_rc=0
SKILL_WRAPPER=1 gh "${MERGE_ARGS[@]}" || merge_rc=$?
if [ "$merge_rc" -ne 0 ]; then
	# #2687: gh merges on GitHub first and deletes the local branch after;
	# a PR merged at the gate-verified head still gets every post-merge step
	# below (epic rollup, deploy, tag), which exiting here would skip.
	merged_at_verified_head "$merge_rc" "gh pr merge" || exit 2
	echo "⚠ gh pr merge exited $merge_rc, but GitHub shows PR #$PR merged at the gate-verified head $HEAD_OID. The error above is likely the local branch cleanup: a worktree that has the branch checked out keeps it, so delete it once that worktree is done. Going on with the post-merge steps." >&2
fi
echo "✓ Merged PR #$PR ($METHOD)"

# Resolve the exact merge-commit SHA via the GitHub API BEFORE any local
# fetch/pull that could move origin/main. This guarantees the tag (if
# --tag was passed) references the PR's actual mergeCommit.oid, not some
# later commit that landed on main between our fetch and rev-parse.
MERGE_SHA=$(gh_read pr view "$PR" --json mergeCommit --jq '.mergeCommit.oid') || true
if ! [[ $MERGE_SHA =~ ^[0-9a-f]{40}$ ]]; then
	echo "Could not resolve merge commit SHA for PR #$PR (gh returned: $MERGE_SHA)" >&2
	exit 2
fi

# Post-merge pull — fail loud, don't silently skip. A stale local main
# would break Step 11 (post-merge deploy) by recreating pre-merge state.
git fetch origin main --quiet
if ! git_out=$(git checkout main 2>&1); then
	echo "⚠ git checkout main failed: $git_out" >&2
	echo "  Merge succeeded remotely; fix local worktree before deploy." >&2
	exit 2
fi
if ! git_out=$(git pull --ff-only --quiet 2>&1); then
	echo "⚠ git pull --ff-only failed: $git_out" >&2
	echo "  Local main behind or diverged — resolve before deploy." >&2
	exit 2
fi
# What a git hook said about the pull: the one that starts a release says here
# why it did not (#2725).
[ -z "$git_out" ] || printf '%s\n' "$git_out"
# (#2699) Drop the remote-tracking refs of branches GitHub deleted, this PR's
# head among them, so `git branch -r` lists only live branches. The hook that
# was meant to do this never ran, and this wrapper is how every merge happens.
# Warn-only: the merge has landed, and a stale ref must not stop the deploy,
# tag and release steps below.
if git_out=$(git fetch --prune origin 2>&1); then
	pruned=$(printf '%s\n' "$git_out" | grep -c '\[deleted\]' || true)
	if [ "${pruned:-0}" -gt 0 ]; then
		echo "Pruned $pruned remote-tracking ref(s) of deleted branches."
	fi
else
	echo "⚠ git fetch --prune origin failed: $git_out" >&2
	echo "  Refs of deleted branches may still show in 'git branch -r'; run it again later." >&2
fi

# The consumer's own post-merge hooks: every executable
# .claude/hooks/*-post-merge.sh (an image scan is one), each given the
# pre-merge SHA, in name order. Each hook decides what to check and how to
# report. Warn-only: a non-zero exit is surfaced per hook, never a blocked
# merge, since the merge has landed. It used to run one fixed name, so a
# consumer hook under any other name never ran (CR on #2709). `|| rc=$?`
# keeps set -e from aborting the wrapper; rc is reset per hook under set -u.
for PM_HOOK in "$REPO_ROOT"/.claude/hooks/*-post-merge.sh; do
	if [ ! -f "$PM_HOOK" ] || [ ! -x "$PM_HOOK" ]; then
		continue
	fi
	echo "=== Post-merge hook: ${PM_HOOK##*/} ==="
	rc=0
	"$PM_HOOK" "$MERGE_SHA~1" 2>&1 || rc=$?
	if [ "$rc" -ne 0 ]; then
		echo "⚠ ${PM_HOOK##*/} exited $rc — check output above. Not blocking merge." >&2
	fi
done

# v4.21 wire-in: auto-close-parent for any sub-issues this PR closed via
# "Closes #N" trailers. Fires recursively for nested epic chains. The script
# is idempotent (no-ops if the parent is already closed or has open subs).
#
# ONE AUTHORITY, ONE FALLBACK. This block does NOT scan the PR body — an
# earlier revision did, and that was the wrong shape twice over:
#
#   GitHub (authoritative)  `closingIssuesReferences`. GitHub decides what a
#                           PR closes, and publishes the decision. Verified
#                           on PR #2638: it returns exactly the four
#                           sub-issues, while a regex over the same text
#                           also returns numbers from a fenced code block,
#                           an HTML comment, and the phrase "does not close
#                           #N" — each of which would have had its parent
#                           epic closed.
#   commit msg (fallback)   Used ONLY when gh cannot be reached, and
#                           labelled as a guess. On a squash merge the
#                           commit carries no trailers at all, so an empty
#                           fallback proves nothing and must not be reported
#                           as "closes nothing" — that conflation is the
#                           original bug this stanza was opened for.
#
# The keyword set and the matching live in _lib/issue-trailers.sh; they are
# deliberately NOT restated here, because a prose copy of the contract is
# still a copy (Phase 1 found this comment carrying a third one).
#
# EVERY failure in this block is warn-only: it runs after the merge has
# landed, and nothing here may abort the wrapper and strand the post-merge
# deploy/tag/release chain below.
AUTO_CLOSE="$REPO_ROOT/.claude/hooks/auto-close-parent.sh"
if [ ! -x "$AUTO_CLOSE" ]; then
	# ANNOUNCED, not skipped in silence. A consumer repo without the hook
	# installed got no rollup and no word about it — the same "nothing
	# happened and nothing was said" this entire stanza exists to remove,
	# sitting one level above the code that removes it. Warn-only, like
	# everything else here: the merge has already landed.
	echo "⚠ auto-close-parent: $AUTO_CLOSE is missing or not executable — epic rollup SKIPPED." >&2
	echo "  Nothing was checked; parent epics will not auto-close for this merge." >&2
else
	# Both fetches degrade SYMMETRICALLY. A git-log failure used to abort
	# the whole stanza, which was right when the commit message was the only
	# source and is wrong now — the PR body alone is sufficient, and on a
	# squash merge it is the only source that carries anything.
	commit_body=""
	cb_rc=0
	commit_body=$(git log -1 --format=%B "$MERGE_SHA" 2>&1) || cb_rc=$?
	if [ "$cb_rc" -ne 0 ]; then
		echo "⚠ git log failed on $MERGE_SHA: $commit_body" >&2
		echo "  Continuing with the PR body alone — check that the merge commit is visible locally." >&2
		commit_body=""
	fi

	# Resolved relative to THIS script's location.
	closed_nums=""
	rollup_state="ok"
	pr_src="github"
	_it_lib="$SCRIPT_DIR/../../_lib/issue-trailers.sh"
	if [ ! -r "$_it_lib" ]; then
		rollup_state="no-library"
	else
		# THE SOURCE ITSELF IS GUARDED. `. file` returns the status of the
		# last statement in that file, so a library whose tail happens to
		# evaluate non-zero — a truncated write ending mid-conditional, a
		# future top-level guard — terminates the wrapper right here, under
		# `set -euo pipefail`, AFTER the merge has landed. Every other call
		# in this block is guarded for exactly that reason; the source was
		# the one that was not. `. file || …` is no guard on bash 3.2: there
		# `set -e` ends the script inside the file all the same (#2719).
		set +e
		# shellcheck source=../../_lib/issue-trailers.sh
		. "$_it_lib"
		src_rc=$?
		set -e
		if [ "$src_rc" -ne 0 ]; then
			echo "⚠ sourcing $_it_lib returned non-zero — treating the library as unusable." >&2
			rollup_state="no-library"
		fi
		# Readability is not usability: a truncated library passes `-r` and
		# then defines nothing, so the function itself is what gets checked.
		if [ "$rollup_state" = "no-library" ]; then
			: # the source failed; already decided
		elif ! command -v issue_trailers_for_pr >/dev/null 2>&1 ||
			! command -v issue_trailers_extract >/dev/null 2>&1 ||
			! command -v issue_trailers_count >/dev/null 2>&1 ||
			! [[ ${ISSUE_TRAILER_MAX:-} =~ ^[0-9]+$ ]]; then
			rollup_state="no-library"
		else
			# GITHUB IS ASKED FIRST, because GitHub is the authority on what
			# this PR closes. Scraping the body with a regex re-derives that
			# answer more loosely: Phase 1 security review showed fenced code
			# blocks, HTML comments and even "does not close #N" all yielding
			# numbers whose parent epics would then be closed. The body is
			# free-form text from whoever opened the PR, and this feeds a
			# destructive action.
			#
			# `|| api_rc=$?` because this is an unguarded assignment under
			# `set -euo pipefail` and the whole block must stay warn-only —
			# it runs after the merge has landed.
			api_rc=0
			closed_nums=$(issue_trailers_for_pr "$PR") || api_rc=$?
			if [ "$api_rc" -ne 0 ]; then
				# FALLBACK, and labelled as one. The merge-commit message is
				# written by the committer rather than being arbitrary
				# markdown, so the regex is far safer here than on a body —
				# but it is still a guess at what GitHub would have linked,
				# and on a squash merge the commit carries no trailers at
				# all, so this can legitimately come back empty.
				echo "⚠ could not ask GitHub which issues PR #$PR closes (gh rc=$api_rc)." >&2
				echo "  Falling back to trailers in the merge-commit message, which is a" >&2
				echo "  GUESS at GitHub's answer — and on a squash merge that message carries" >&2
				echo "  none, so an empty result here proves nothing." >&2
				pr_src="fallback"
				ex_rc=0
				closed_nums=$(issue_trailers_extract "$commit_body") || ex_rc=$?
				if [ "$ex_rc" -ne 0 ]; then
					rollup_state="extract-failed"
					closed_nums=""
				fi
			fi
		fi
	fi

	# A sanity cap. GitHub bounds closingIssuesReferences, but the fallback
	# scans a commit message with no bound at all, and each number costs
	# several API calls in a script that recurses upward through parents.
	# A merge that appears to close hundreds of issues is a malformed input,
	# not a big epic.
	if [ -n "$closed_nums" ]; then
		_n_closed=$(issue_trailers_count "$closed_nums")
		# `$ISSUE_TRAILER_MAX` directly, not `${ISSUE_TRAILER_MAX:-50}`: the
		# library is guaranteed sourced by this point (the gate above
		# refuses otherwise), so the default was unreachable AND a second
		# copy of the number the library already owns.
		if [ "$_n_closed" -gt "$ISSUE_TRAILER_MAX" ]; then
			echo "⚠ auto-close-parent SKIPPED: $_n_closed closing references is implausible (cap $ISSUE_TRAILER_MAX)." >&2
			echo "  Refusing to spend that many API calls on what is almost certainly a" >&2
			echo "  malformed commit message; check the PR and close parents manually." >&2
			rollup_state="too-many"
			closed_nums=""
		fi
	fi

	# ONE if/elif chain, not three independent tests of the same variable.
	# As separate ifs, the no-library and extract-failed paths ALSO printed
	# "no trailers found in the merge commit OR the PR body" — asserting a
	# scan that never happened, and telling the operator to go check their
	# trailers when the real cause was a half-installed plugin. Conflating
	# "found nothing" with "could not look" is precisely the defect this
	# whole change exists to remove, so the three outcomes are now mutually
	# exclusive and say different things.
	if [ "$rollup_state" = "too-many" ]; then
		: # already reported above; nothing further to say
	elif [ "$rollup_state" = "no-library" ]; then
		echo "⚠ auto-close-parent SKIPPED: _lib/issue-trailers.sh is missing or unusable at $_it_lib" >&2
		echo "  Nothing was parsed — this is NOT 'the PR closed no sub-issues'." >&2
		echo "  Parent epics will not auto-close for this merge; check them manually." >&2
	elif [ "$rollup_state" = "extract-failed" ]; then
		echo "⚠ auto-close-parent SKIPPED: trailer extraction failed (rc=$ex_rc); see the error above." >&2
		echo "  The trailer set is UNKNOWN, not empty. Parent epics will not auto-close;" >&2
		echo "  check them manually." >&2
	elif [ -z "$closed_nums" ]; then
		# LOUD, because silence here is what hid the original bug: a PR that
		# genuinely closes nothing and a parse that came up empty produced
		# byte-identical output, namely none.
		#
		# The message NAMES ITS SOURCE, because the two differ in weight:
		# GitHub saying "none" is authoritative, while the fallback coming
		# back empty is the expected outcome on a squash merge and proves
		# nothing at all.
		if [ "$pr_src" = "github" ]; then
			echo "auto-close-parent: GitHub reports PR #$PR closes no issues — no epic rollup needed."
			echo '  If it was meant to close sub-issues, add `Closes #N` to the PR body; GitHub links from there, and without a link nothing auto-closes.'
		else
			echo "⚠ auto-close-parent: no trailers in the merge-commit message, and GitHub could not be asked." >&2
			echo "  This is NOT evidence the PR closes nothing — on a squash merge the commit never carries them." >&2
			echo "  Check the parent epics manually." >&2
		fi
	else
		count=$(issue_trailers_count "$closed_nums")
		echo "=== Checking epic parent auto-close for $count closed sub-issue(s) ==="
		# `|| rc=$?` so `set -e` doesn't abort when a single auto-close
		# fails — warn and continue with the next. `if ! cmd; then rc=$?`
		# would report rc=0 (negated-test clobber); plain `cmd; rc=$?`
		# would abort before the assignment runs. Both avoided here.
		for n in $closed_nums; do
			rc=0
			"$AUTO_CLOSE" "$n" 2>&1 || rc=$?
			if [ "$rc" -ne 0 ]; then
				echo "⚠ auto-close-parent exited $rc on #$n — check parent epic state manually." >&2
			fi
		done
	fi
fi
# v4.24-C (#568) wire-in: post-merge-deploy chain when the PR touched
# stacks/**/compose.yaml or config/**. Prior state was honor-system —
# SKILL.md Step 8 told the operator to recreate stacks manually, which
# the `feedback_merge_is_not_deploy` memory repeatedly caught getting
# skipped. This makes the recreate+verify+e2e chain automatic.
POST_MERGE_DEPLOY="$REPO_ROOT/.claude/scripts/deploy/post-merge-deploy.sh"
if [ -x "$POST_MERGE_DEPLOY" ]; then
	# Detect compose / config changes in the merge range.
	# Capture stderr so `git diff` failures (bad MERGE_SHA, shallow clone)
	# surface as warnings instead of silently skipping the deploy chain.
	if ! deploy_touched_raw=$(git diff --name-only "${MERGE_SHA}~1" "$MERGE_SHA" -- \
		'stacks/**/compose.yaml' 'config/**' 2>&1); then
		echo "⚠ git diff failed computing deploy-touched files: $deploy_touched_raw" >&2
		echo "  Skipping auto post-merge-deploy — run manually if compose/config changed." >&2
		deploy_touched=""
	else
		deploy_touched=$(printf '%s\n' "$deploy_touched_raw" | head -1)
	fi
	if [ -n "$deploy_touched" ]; then
		echo "=== Post-merge deploy chain (compose/config touched) ==="
		pmd_rc=0
		"$POST_MERGE_DEPLOY" "${MERGE_SHA}~1" "$MERGE_SHA" 2>&1 || pmd_rc=$?
		if [ "$pmd_rc" -ne 0 ]; then
			echo "⚠ post-merge-deploy exited $pmd_rc — verify stack state + run:" >&2
			echo "  $POST_MERGE_DEPLOY ${MERGE_SHA}~1 $MERGE_SHA" >&2
			echo "  (This is advisory; merge already landed. Deploy manually if the chain failed.)" >&2
		fi
	fi
fi

# Optional: create tag + auto-release.
if [ -n "$TAG" ]; then
	echo "=== Creating tag $TAG ==="
	skc_approve_or_exit "Tag this merge as $TAG and invoke auto-release.sh?"
	# MERGE_SHA was captured via gh pr view above (immediately after
	# the merge call returned, before any fetch/pull) — it references
	# the PR's actual mergeCommit.oid regardless of what happened on
	# main since, so tag always hits the merged commit.
	if ! git_out=$(git tag -a "$TAG" "$MERGE_SHA" -m "$TAG: release from PR #$PR ($MERGE_SHA)" 2>&1); then
		echo "git tag $TAG failed: $git_out" >&2
		echo "  Check: (a) tag already exists (git tag -l $TAG), (b) signing key, (c) HEAD is at intended commit" >&2
		exit 2
	fi
	# git push is not guarded by skill-bypass-guard (guard only targets gh).
	if ! git_out=$(git push origin "refs/tags/$TAG" 2>&1); then
		echo "git push $TAG failed: $git_out" >&2
		echo "  Tag not on origin; auto-release will refuse to proceed." >&2
		exit 2
	fi
	AUTO_RELEASE="$REPO_ROOT/.claude/local-backups/auto-release.sh"
	if [ -x "$AUTO_RELEASE" ]; then
		"$AUTO_RELEASE" "$TAG"
	elif [ -e "$AUTO_RELEASE" ]; then
		echo "⚠ $AUTO_RELEASE exists but is not executable — tag pushed, release NOT created." >&2
		echo "  Fix: chmod +x $AUTO_RELEASE && $AUTO_RELEASE $TAG" >&2
		exit 2
	else
		# Silent-skip here would leave tag pushed without a release page —
		# the "tagged-state ≠ released-state" gap: tag on origin but no
		# GitHub release page for users to discover the version.
		echo "⚠ $AUTO_RELEASE missing — tag pushed, release NOT created." >&2
		echo "  Run auto-release manually or restore the script." >&2
		exit 2
	fi
fi
