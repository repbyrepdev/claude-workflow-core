#!/bin/bash
set -euo pipefail
# v4.21 (#520): poll the CodeRabbit status check on a PR until it
# reaches a terminal state (success/failure/cancelled). Prints a
# heartbeat every poll + a final summary.
#
# Usage:
#   .claude/scripts/cr/watch-until-done.sh <pr-num>
#   .claude/scripts/cr/watch-until-done.sh <pr-num> --interval 30 --timeout 600
#
# Exit codes:
#   0 — CR completed successfully (pass)
#   1 — CR completed with failure
#   2 — timeout reached OR invocation error (arg validation, gh failure)
#   3 — CR not applicable: posted nothing (PR paths outside .coderabbit.yaml
#       auto_review path_filters), CR is not a required check, and every other
#       check is terminal — there is no CR check to wait for (#2332)
#   4 — CR rate-limited the PR's head (#2700): its check completed neutral,
#       titled "Review rate limited", and it will not review that head on
#       its own, even after the wait it states. Homelab PR #1354 was still
#       unreviewed seven hours past its 59-minute wait. So the watch prints
#       when the next included review is available and exits, rather than
#       polling to the timeout (PR #2696 polled 900 s) or waiting out a
#       window that ends with no review either.
#
# Two CodeRabbit states are read from the PR itself (#2700):
#   paused        CodeRabbit posts no check for commits pushed after it
#                 paused reviews (`auto_pause_after_reviewed_commits`), so
#                 the row stays absent. While it is absent the watch reads
#                 the PR's comments, and on a pause nobody has resumed it
#                 posts `@coderabbitai resume` once, plus `@coderabbitai
#                 review` only under the #2571 rule (_cr_handle_pause), then
#                 keeps polling. This replaces a PostToolUse pause hook that
#                 never ran: it gated on an exit code Bash payloads lack.
#   rate limited  exit 4, above.

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
# REPO_ROOT pre-seeds the value the sourced _common.sh consumes (its
# `: "${REPO_ROOT:=...}"` default-assign + export), and the paused-review
# audit log lands under it. The script-relative fallback is more robust than
# _common.sh's bare `pwd` when cwd != repo root.
REPO_ROOT=$(git rev-parse --show-toplevel 2>/dev/null || { cd "$SCRIPT_DIR/../../.." && pwd; })
# shellcheck source=../_common.sh
source "$SCRIPT_DIR/../_common.sh"

# #2332: detect the "CR posts nothing because the PR is path-filtered out of
# .coderabbit.yaml auto_review" case, so the poll loop can exit terminal
# instead of waiting out the full timeout (the false "CR is down" trap that
# parked PR #2330 for ~15h). Used ONLY to avoid an infinite wait — never to
# skip a review that is actually coming: CR posts its pending check within
# seconds when it engages, so sustained absence reliably means it will not.

# Resolve whether CodeRabbit is a REQUIRED status check on the PR's base
# branch. Echoes exactly one of: yes | no | unknown.
#
#   yes     — CodeRabbit is in the base branch's required-check list.
#   no      — branch protected but CR not required, OR branch unprotected
#             (the plugin's own main is unprotected — it MUST stay exit-3
#             eligible, so unprotected resolves to "no", not "unknown").
#   unknown — could not determine (transient gh/auth/permission/network
#             error). Callers MUST treat `unknown` like `yes`: keep waiting.
#             Never let an indeterminate result enable the exit-3 path, or a
#             gh blip could skip a genuinely-required review (#2332 r1: fail
#             CLOSED, not open).
#
# Call only inside a command substitution (`x=$(_cr_required_state)`); a bare
# call under `set -e` whose final command returned non-zero would abort.
_cr_required_state() {
	local owner_repo base protected req
	owner_repo=$(gh repo view --json nameWithOwner --jq '.nameWithOwner' 2>/dev/null) || {
		echo unknown
		return
	}
	base=$(gh pr view "$PR" --json baseRefName --jq '.baseRefName' 2>/dev/null) || {
		echo unknown
		return
	}
	# Branch-object read needs no admin scope and reports whether the branch
	# is protected at all. Unprotected → CR cannot be a required check → "no".
	# A failure here is indeterminate → "unknown".
	protected=$(gh api "repos/$owner_repo/branches/$base" --jq '.protected' 2>/dev/null) || {
		echo unknown
		return
	}
	[ "$protected" = false ] && {
		echo no
		return
	}
	[ "$protected" = true ] || {
		echo unknown
		return
	}
	# Protected branch: read the required-check list (needs admin scope). A
	# failure here (403 token scope / 5xx / network) is indeterminate →
	# "unknown" (fail closed: keep waiting, don't risk skipping a required CR).
	req=$(gh api "repos/$owner_repo/branches/$base/protection" \
		--jq '((.required_status_checks.contexts // []) + ((.required_status_checks.checks // []) | map(.context))) | any(ascii_downcase == "coderabbit")' 2>/dev/null) || {
		echo unknown
		return
	}
	if [ "$req" = true ]; then echo yes; else echo no; fi
}

_other_checks_terminal() {
	# 0 = every NON-CodeRabbit check row is in a known TERMINAL state.
	# $1 = raw `gh pr checks` output (tab-separated: name<TAB>bucket<TAB>...).
	# Column 2 is gh's BUCKET string (pass|fail|pending|skipping|cancel); we
	# allowlist the terminal ones (plus the raw-state spellings the main poll
	# loop also accepts). ANY other value — pending, queued, in_progress,
	# waiting, a blank state column, or an unrecognized future state — counts
	# as non-terminal (keep waiting). Empty input (no rows observed) is
	# non-terminal too. Fail closed: never let an unmodeled state look
	# terminal and trip a premature exit 3.
	[ -n "$1" ] || return 1
	printf '%s\n' "$1" | awk -F'\t' '
		tolower($1) == "coderabbit" { next }
		{
			s = tolower($2)
			if (s != "pass" && s != "success" && s != "fail" && s != "failure" &&
			    s != "error" && s != "cancel" && s != "cancelled" && s != "canceled" &&
			    s != "skipping" && s != "skipped" && s != "neutral")
				pend = 1
		}
		END { exit pend ? 1 : 0 }
	'
}

# ---- #2700: CodeRabbit's paused and rate-limited states ---------------------
#
# Both used to read as "CR has not reported yet". A paused PR polled to the
# timeout, or, where CR is not a required check, exited 3 as though its paths
# were filtered out. A rate-limited head printed "skipping (unrecognized —
# polling)" for the whole 900 s (PR #2696). `gh pr checks` shows neither, so
# they are read from the PR: its comments and CodeRabbit's check run.
#
# REST names the bot coderabbitai[bot]; coderabbitai, its GraphQL login, is
# accepted too. A comment is dated by updated_at, because CodeRabbit writes
# both notices INTO its summary comment, which it created when the PR opened.
CR_JQ_DEFS='
def cr: ((.user.login // "") | test("^coderabbitai(\\[bot\\])?$"));
def at: (.updated_at // .created_at // "");
'
CR_NWO=""
CR_WARNED=" "
CR_ENGAGED=""
CR_PAUSE_ACTED=""
CR_HEAD=""
CR_REASON=""
CR_RUN_REASON=""

_cr_warn_once() { # $1 = key, $2 = message: one warning per key per watch
	case "$CR_WARNED" in *" $1 "*) return 0 ;; esac
	CR_WARNED="$CR_WARNED$1 "
	scm_warn "$2"
}

# Resolve owner/repo once per watch. Call it as a condition (`if`, `||`): it
# returns 1 when gh cannot say, and the caller decides what that costs.
_cr_resolve_nwo() {
	if [ -z "$CR_NWO" ]; then
		CR_NWO=$(gh repo view --json nameWithOwner --jq '.nameWithOwner' 2>/dev/null) || CR_NWO=""
	fi
	[ -n "$CR_NWO" ]
}

# The PR's comments as ONE JSON array on stdout. --paginate prints one array
# per page, and jq -s joins them: a filter run page by page answers once per
# page. rc non-zero when gh fails or the pages are not comment lists.
_cr_comments() {
	local raw
	raw=$(gh api "repos/$CR_NWO/issues/$PR/comments?per_page=100" --paginate 2>/dev/null) || return 1
	printf '%s' "$raw" |
		jq -cs 'if all(type == "array") then (add // []) else error("not a comment list") end' 2>/dev/null
}

# GitHub's UTC timestamp to epoch seconds; rc non-zero when it does not parse.
_cr_epoch() {
	jq -nr --arg t "$1" '$t | fromdateiso8601 | floor' 2>/dev/null
}

# _cr_handle_pause — run while the CodeRabbit row is ABSENT. The logic is the
# deleted pause hook's (#708, #2571), moved here with two corrections for what
# real comments carry: the bot login above, and updated_at as the pause time
# (created_at is the summary comment's, often days older).
#   1. CodeRabbit's latest comment holding "Reviews paused" dates the pause.
#      The full phrase: "paused" alone fires on summaries that use the word.
#   2. A later `@coderabbitai resume` from anyone else means the pause was
#      already answered: nothing is posted. CodeRabbit's own comments are left
#      out, since its notice quotes that very command.
#   3. Otherwise post `@coderabbitai resume`, and `@coderabbitai review` ONLY
#      when the head commit is at or after the pause and no review is queued:
#      no CodeRabbit in-progress or review-triggered note and no other
#      `@coderabbitai review` since the pause. Each request spends the
#      allowance whose exhaustion is the rate-limited state, and the ship
#      cycle otherwise never posts one (#2571). The head's committer time
#      stands in for "landed during the pause": a commit made earlier but
#      pushed after it is missed, which errs toward not posting, and the
#      next push recovers. An input that cannot be read errs the same way.
# Two comments, not one: a body with both commands has been seen to drop the
# second. Every attempt is recorded in .claude/logs/cr-resume-fired.jsonl,
# naming the post that failed if one did. It acts once per watch, and any
# pause notice marks CodeRabbit as engaged on the PR, which rules out exit 3.
# Fail-soft for the watch: rc 0 when it read the PR's comments (paused or
# not), 1 when it could not, with a warning. The exit-3 check reads that 1
# as "no answer" and keeps waiting.
_cr_handle_pause() {
	local comments pause_ts resume_ts head head_sha branch head_ts head_epoch pause_epoch queued
	local need_review=0 resume_rc=0 review_rc=0 review_posted=0 post_rc status=ok resume_json=null log
	if ! _cr_resolve_nwo; then
		_cr_warn_once pause-nwo "cannot check PR #$PR for a review pause: gh repo view failed"
		return 1
	fi
	if ! comments=$(_cr_comments); then
		_cr_warn_once pause-comments "cannot check PR #$PR for a review pause: its comments could not be read"
		return 1
	fi
	pause_ts=$(printf '%s' "$comments" | jq -r "$CR_JQ_DEFS"'
		[.[] | select(cr and ((.body // "") | contains("Reviews paused")))]
		| sort_by(at) | last | if . == null then "" else at end' 2>/dev/null) || {
		_cr_warn_once pause-parse "cannot check PR #$PR for a review pause: its comments did not parse"
		return 1
	}
	[ -n "$pause_ts" ] || return 0
	CR_ENGAGED=1
	[ -z "$CR_PAUSE_ACTED" ] || return 0
	CR_PAUSE_ACTED=1
	resume_ts=$(printf '%s' "$comments" | jq -r "$CR_JQ_DEFS"'
		[.[] | select((cr | not) and ((.body // "") | test("@coderabbitai[[:space:]]+resume"; "i")))]
		| sort_by(.created_at // "") | last | .created_at // ""' 2>/dev/null) || {
		scm_warn "PR #$PR has a review pause, but its resume comments did not parse — posting nothing"
		return 0
	}
	# ISO-8601 stamps of one format order as strings do.
	if [ -n "$resume_ts" ] && [ "$resume_ts" \> "$pause_ts" ]; then
		echo "[${ELAPSED}s] CodeRabbit: reviews were paused at $pause_ts and resumed at $resume_ts — waiting for its review"
		return 0
	fi

	head=$(gh pr view "$PR" --json headRefOid,headRefName --jq '.headRefOid + "\t" + .headRefName' 2>/dev/null) || head=""
	head_sha=${head%%$'\t'*}
	branch=${head#*$'\t'}
	head_ts=""
	if [ -n "$head_sha" ]; then
		head_ts=$(gh api "repos/$CR_NWO/commits/$head_sha" --jq '.commit.committer.date' 2>/dev/null) || head_ts=""
	fi
	head_epoch=$(_cr_epoch "$head_ts") || head_epoch=""
	pause_epoch=$(_cr_epoch "$pause_ts") || pause_epoch=""
	# Say which input was missing: "could not tell" must read differently
	# from "decided not to" in the trail.
	if ! [[ $head_epoch =~ ^[0-9]+$ ]]; then
		scm_warn "PR #$PR: the head commit's time is unavailable — not posting @coderabbitai review"
	fi
	if ! [[ $pause_epoch =~ ^[0-9]+$ ]]; then
		scm_warn "PR #$PR: pause timestamp '$pause_ts' does not parse — not posting @coderabbitai review"
	fi
	if [[ $head_epoch =~ ^[0-9]+$ ]] && [[ $pause_epoch =~ ^[0-9]+$ ]] && [ "$head_epoch" -ge "$pause_epoch" ]; then
		queued=$(printf '%s' "$comments" | jq -r --arg ts "$pause_ts" "$CR_JQ_DEFS"'
			[.[] | select(
				(cr and (at > $ts)
					and ((.body // "") | test("Currently processing|Come back again in a few minutes|Review triggered")))
				or ((cr | not) and ((.created_at // "") > $ts)
					and ((.body // "") | test("@coderabbitai[[:space:]]+(full[[:space:]]+)?review([^a-z]|$)"; "i"))))]
			| length' 2>/dev/null) || queued=""
		if [ "$queued" = 0 ]; then
			need_review=1
		fi
	fi

	gh pr comment "$PR" --body "@coderabbitai resume" >/dev/null 2>&1 || resume_rc=$?
	if [ "$resume_rc" -eq 0 ] && [ "$need_review" -eq 1 ]; then
		# The record keeps the OUTCOME: a review decided on but not posted
		# must not read as posted.
		if gh pr comment "$PR" --body "@coderabbitai review" >/dev/null 2>&1; then
			review_posted=1
		else
			review_rc=$?
		fi
	fi
	post_rc=$((resume_rc != 0 ? resume_rc : review_rc))
	if [ "$resume_rc" -ne 0 ]; then
		status=errored-resume-post-failed
	elif [ "$review_rc" -ne 0 ]; then
		status=errored-review-post-failed
	fi
	if [ -n "$resume_ts" ]; then
		resume_json=$(jq -n --arg t "$resume_ts" '$t') || resume_json=null
	fi
	log="$REPO_ROOT/.claude/logs/cr-resume-fired.jsonl"
	if ! { mkdir -p "${log%/*}" &&
		jq -nc --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --argjson pr "$PR" --arg branch "$branch" \
			--arg pause_ts "$pause_ts" --argjson prior_resume_ts "$resume_json" --arg status "$status" \
			--argjson post_rc "$post_rc" --argjson review_posted "$review_posted" \
			'{ts: $ts, source: "watch-until-done", pr: $pr, branch: $branch, pause_ts: $pause_ts,
			  prior_resume_ts: $prior_resume_ts, status: $status, post_rc: $post_rc,
			  review_posted: ($review_posted == 1)}' >>"$log"; } 2>/dev/null; then
		scm_warn "could not record the pause posts for PR #$PR in $log"
	fi
	if [ "$post_rc" -ne 0 ]; then
		scm_warn "CodeRabbit reviews are paused on PR #$PR, but posting to it failed ($status, rc=$post_rc); see $log"
	elif [ "$review_posted" -eq 1 ]; then
		echo "[${ELAPSED}s] CodeRabbit: reviews were paused at $pause_ts — posted @coderabbitai resume and @coderabbitai review (commits landed during the pause, no review queued)"
	else
		echo "[${ELAPSED}s] CodeRabbit: reviews were paused at $pause_ts — posted @coderabbitai resume only (#2571: no commit at or after the pause, a review already queued, or an input could not be read; see any warning above)"
	fi
	return 0
}

# _cr_check_reason <sha> — the title and first summary line of CodeRabbit's
# check run on that commit ("Review rate limited — Result: Rate limited -
# Review rate limited"). `gh pr checks` prints no title for a check RUN (its
# description column is empty for one), so the run is read itself. Empty when
# CodeRabbit has no run there; rc non-zero when gh cannot say.
_cr_check_reason() {
	gh api "repos/$CR_NWO/commits/$1/check-runs?per_page=100" --jq '
		[.check_runs[] | select((.app.slug // "") == "coderabbitai" or .name == "CodeRabbit")]
		| sort_by(.started_at // "") | last
		| if . == null then ""
		  else [(.output.title // ""), ((.output.summary // "") | split("\n")[0])]
		       | map(select(. != "")) | join(" — ") end' 2>/dev/null
}

# _cr_load_reason <raw checks> — set CR_HEAD and CR_REASON: why CodeRabbit's
# check on the PR head neither passed nor failed, from the row's description
# (a commit status carries one) and the check run's title. The run is read on
# every call, not once per head: a review asked for again on the same head
# starts a new run, which can be rate limited while the row says nothing. A
# failed read leaves the row's text alone and warns once.
_cr_load_reason() {
	local desc head
	desc=$(printf '%s\n' "$1" | awk -F'\t' 'tolower($1) == "coderabbit" {print $5; exit}')
	CR_REASON=$desc
	if ! _cr_resolve_nwo ||
		! head=$(gh pr view "$PR" --json headRefOid --jq '.headRefOid' 2>/dev/null) || [ -z "$head" ]; then
		_cr_warn_once reason-head "cannot read PR #$PR's head commit, so the reason CodeRabbit gave on it is unknown"
		return 0
	fi
	CR_HEAD=$head
	if ! CR_RUN_REASON=$(_cr_check_reason "$head"); then
		CR_RUN_REASON=""
		_cr_warn_once "reason-run-$head" "cannot read CodeRabbit's check run on $head, so a rate limit there cannot be confirmed"
	fi
	if [ -n "$desc" ] && [ -n "$CR_RUN_REASON" ]; then
		CR_REASON="$desc — $CR_RUN_REASON"
	else
		CR_REASON="$desc$CR_RUN_REASON"
	fi
	return 0
}

# _cr_rate_limit_wait — "<when>\t<seconds from now>" for the next included
# review, from CodeRabbit's newest rate-limit notice: "Next included review
# available in 10 minutes." (PRs #2689, #2691) or the older "Please wait **11
# minutes and 47 seconds**". The notice's comment is dated by updated_at, when
# CodeRabbit wrote it. Prints nothing when no notice states a wait (PR #2696
# had none); rc non-zero when the comments cannot be read.
_cr_rate_limit_wait() {
	local comments
	_cr_resolve_nwo || return 1
	comments=$(_cr_comments) || return 1
	printf '%s' "$comments" | jq -r --argjson now "$(date -u +%s)" "$CR_JQ_DEFS"'
		def secs: [scan("([0-9]+)\\s*(second|minute|hour|day)")
			| (.[0] | tonumber) * ({"second": 1, "minute": 60, "hour": 3600, "day": 86400}[.[1]])]
			| if length == 0 then null else add end;
		[.[] | select(cr and ((.body // "")
			| test("rate limited by coderabbit\\.ai|Review limit reached|Rate limit exceeded"; "i")))]
		| sort_by(at) | last
		| if . == null then empty else
			((.body | (capture("Next included review available in (?<w>[^.\\n*]+)")
				// capture("Please wait \\*\\*(?<w>[^*]+)\\*\\*") // {w: ""}) | .w) | secs) as $s
			| if $s == null then empty
			  else ((at | fromdateiso8601) + $s | floor) as $t | [($t | todateiso8601), ($t - $now)] | @tsv end
		  end' 2>/dev/null
}

# Report the rate limit and exit 4 (the header says why not wait it out).
_cr_rate_limited_exit() { # $1 = head sha (may be empty), $2 = CodeRabbit's reason
	local wait="" when="" secs note head_label="the PR's head"
	[ -z "$1" ] || head_label="head ${1:0:7}"
	if wait=$(_cr_rate_limit_wait) && [ -n "$wait" ]; then
		when=${wait%%$'\t'*}
		secs=${wait#*$'\t'}
		if [ "$secs" -gt 0 ]; then
			note="Next included review: $when (in about $(((secs + 59) / 60)) min), per CodeRabbit's comment."
		else
			note="The wait CodeRabbit stated ended at $when."
		fi
	else
		note="CodeRabbit did not say when its next included review is available."
	fi
	echo "[${ELAPSED}s] CodeRabbit: rate limited — it did not review $head_label (${2})."
	echo "  $note"
	echo "  It does not review that head on its own once the wait ends. Next step: after it, push the next commit (each push gets a review); with nothing left to push, the owner decides between '@coderabbitai review' (this pipeline never posts it) and merging without one."
	scm_log cr-watch "$(jq -cn --argjson pr "$PR" --argjson elapsed "$ELAPSED" --arg head "$1" --arg at "$when" \
		'{pr: $pr, outcome: "rate-limited", elapsed: $elapsed, head: $head, next_review_at: (if $at == "" then null else $at end)}')"
	exit 4
}

PR=""
INTERVAL=20
TIMEOUT=900
while [ $# -gt 0 ]; do
	case "$1" in
	--interval)
		INTERVAL="${2:?}"
		shift 2
		;;
	--timeout)
		TIMEOUT="${2:?}"
		shift 2
		;;
	-h | --help)
		grep '^#' "$0" | sed 's/^# \?//'
		exit 0
		;;
	*)
		if [ -z "$PR" ] && [[ $1 =~ ^[0-9]+$ ]]; then
			PR="$1"
			shift
		else
			scm_fail "unknown arg: $1"
		fi
		;;
	esac
done
[ -n "$PR" ] || scm_fail "usage: $0 <pr-num> [--interval SEC] [--timeout SEC]"
[[ $INTERVAL =~ ^[0-9]+$ ]] || scm_fail "interval must be numeric"
[[ $TIMEOUT =~ ^[0-9]+$ ]] || scm_fail "timeout must be numeric"

START=$(date +%s)
echo "Watching CodeRabbit on PR #$PR (poll every ${INTERVAL}s, timeout ${TIMEOUT}s)..."

# #2332: resolve once whether CodeRabbit is required (doesn't change during the
# watch). Only a definite "no" (CR cannot block merge) enables the path-filtered
# exit-3 below; "yes" and "unknown" both keep waiting (fail closed).
CR_REQUIRED=$(_cr_required_state)

# Poll loop: parse field 2 (state) of the CodeRabbit row from
# `gh pr checks` output (one row per status check). Track consecutive
# polls where the CR row is absent from otherwise-populated output so
# we can distinguish "CR not yet queued" from "CR not installed on repo".
ABSENT_WITH_OTHERS=0
ABSENT_WARN_THRESHOLD=3
# #2700: every absent poll, consecutive or not; the pause check runs on the
# first and on every third after it.
ABSENT_POLLS=0
# #2352 phase1 r1: one-shot guard so a FAILED non-CodeRabbit check (surfaced in
# the rc=1 branch below) is warned about once, not on every poll.
SIBLING_FAIL_WARNED=""
while :; do
	ELAPSED=$(($(date +%s) - START))
	if [ "$ELAPSED" -ge "$TIMEOUT" ]; then
		scm_warn "timeout reached (${TIMEOUT}s) before CR reached terminal state"
		scm_log cr-watch "$(printf '{"pr":%s,"outcome":"timeout","elapsed":%s}' "$PR" "$ELAPSED")"
		exit 2
	fi

	# Split gh call from awk parse: if we pipe directly + `|| true`, every
	# gh failure (auth, network, PR not found) collapses to STATE="" and
	# routes to the pending branch — silently polling until timeout instead
	# of surfacing the real error.
	#
	# #2352: but `gh pr checks` OVERLOADS its exit code to signal aggregate
	# check state, not just invocation failure — so the old `if ! ...` aborted
	# the watch the moment ANY check was pending or failed. Capture rc:
	#   rc=0  — all checks passed
	#   rc=8  — >=1 check still pending/queued (expected mid-CI — keep polling)
	#   rc=1  — >=1 check failed, OR no checks exist, OR a genuine gh error
	#   other — genuine invocation error
	# (rc capture uses `cmd || rc=$?`; `cmd; rc=$?` aborts under set -e and
	# `if ! cmd` always yields 0 — neither preserves gh's real exit code.)
	gh_rc=0
	RAW=$(gh pr checks "$PR" 2>&1) || gh_rc=$?
	case "$gh_rc" in
	0 | 8) : ;; # all-pass or pending: parse RAW + continue the poll below
	1)
		# rc=1 is overloaded. A parseable checks TABLE (tab-separated rows,
		# NF>=2 — at least one check failed) means gh RAN: fall through to the
		# STATE parse (a failed CR row exits 1; CR-absence is treated as
		# pending). Anything ELSE at rc=1 — empty output, gh's "no checks
		# reported on …" line, OR a genuine invocation error (auth/network/
		# unknown PR) that prints an error message — has NO tab-separated check
		# rows; it must NOT silently fall through to the pending branch (that
		# masks the real error, polling to timeout). Test for an actual check
		# ROW, not just non-empty RAW, so the contract does not couple to gh's
		# blank-vs-message error output (#2352 phase0.5 prefilter r1). Fail loud.
		if ! printf '%s\n' "$RAW" | awk -F'\t' 'NF>=2{f=1} END{exit !f}'; then
			scm_fail "gh pr checks failed for #$PR (rc=1, no parseable check rows): ${RAW:-<no output>}"
		fi
		# #2352 phase1 r1 (silent-failure-hunter): rc=1 means >=1 check FAILED.
		# A failed CodeRabbit row is handled by the STATE parse below (exit 1).
		# But if the failure is a NON-CR sibling while CR is still pending/absent,
		# the poll keeps waiting for CR — so the eventual exit-2 "timeout" would
		# be the operator's ONLY signal, hiding that a sibling already failed (the
		# merge-gate will block on it). Surface it ONCE; the watch stays
		# CR-scoped and continues polling.
		if [ -z "$SIBLING_FAIL_WARNED" ] &&
			printf '%s\n' "$RAW" | awk -F'\t' 'tolower($1) == "coderabbit" {next} tolower($2) ~ /^(fail|failure|error|cancel|cancelled|canceled)$/ {found = 1} END {exit !found}'; then
			scm_warn "a non-CodeRabbit check has FAILED on #$PR (gh rc=1); the CR watch continues, but the PR will not merge until that check is addressed"
			SIBLING_FAIL_WARNED=1
		fi
		;;
	*)
		scm_fail "gh pr checks failed for #$PR (rc=$gh_rc): $RAW"
		;;
	esac
	# `-F '\t'`: `gh pr checks` uses tab-separated columns. Default FS
	# splits on any whitespace, which would break if a check name ever
	# contained spaces.
	STATE=$(printf '%s\n' "$RAW" | awk -F'\t' 'tolower($1) == "coderabbit" {print $2; exit}')
	case "$STATE" in
	pass | success)
		echo "[${ELAPSED}s] CodeRabbit: $STATE ✓"
		scm_log cr-watch "$(printf '{"pr":%s,"outcome":"pass","elapsed":%s}' "$PR" "$ELAPSED")"
		exit 0
		;;
	fail | failure | error | cancelled)
		echo "[${ELAPSED}s] CodeRabbit: $STATE ✗"
		scm_log cr-watch "$(printf '{"pr":%s,"outcome":"fail","state":"%s","elapsed":%s}' "$PR" "$STATE" "$ELAPSED")"
		exit 1
		;;
	pending | queued | "")
		# "Is the CodeRabbit row missing from gh output, vs present-but-
		# transiently-empty-state?" Use the actual awk presence test, not
		# the STATE variable (which goes empty on both "row absent" AND
		# "row present with blank state column" during transient queuing).
		if printf '%s\n' "$RAW" | awk -F'\t' 'tolower($1) == "coderabbit" {found=1} END {exit !found}'; then
			# CR row IS present — reset counter so intermittent blips
			# don't accumulate across a long watch.
			ABSENT_WITH_OTHERS=0
		elif [ -n "$RAW" ]; then
			# CR row genuinely absent AND gh produced output (the empty-RAW
			# case can't reach here — gh failure already exited via scm_fail
			# above). Count CONSECUTIVE absence polls (the reset above is
			# what makes the count consecutive, not cumulative).
			ABSENT_WITH_OTHERS=$((ABSENT_WITH_OTHERS + 1))
			# #2700: an absent row is also what a paused PR looks like.
			ABSENT_POLLS=$((ABSENT_POLLS + 1))
			if [ $((ABSENT_POLLS % 3)) -eq 1 ]; then
				_cr_handle_pause || true
			fi
			if [ "$ABSENT_WITH_OTHERS" = "$ABSENT_WARN_THRESHOLD" ] && [ -z "$CR_ENGAGED" ]; then
				scm_warn "CodeRabbit row absent from gh checks for $ABSENT_WITH_OTHERS consecutive polls — is coderabbitai installed on this repo?"
			fi
		fi
		# #2332: sustained-absent + not required + all other checks terminal →
		# the PR is path-filtered out of CR auto_review (see preamble). Exit
		# terminal (3) rather than wait out the timeout. The counter is only
		# nonzero after sustained absence, so this can't fire while CR is live,
		# nor on a PR CodeRabbit paused (#2700): its notice shows CR reviews it.
		if [ "$ABSENT_WITH_OTHERS" -ge "$ABSENT_WARN_THRESHOLD" ] && [ -z "$CR_ENGAGED" ] &&
			[ "$CR_REQUIRED" = no ] && _other_checks_terminal "$RAW"; then
			# The pause check above runs on one absent poll in three, so a notice
			# posted since then, or a read that failed, would let this exit skip a
			# paused review. Read again, and exit only when a read that worked
			# found no pause.
			if _cr_handle_pause && [ -z "$CR_ENGAGED" ]; then
				echo "[${ELAPSED}s] CodeRabbit: absent + not a required check + all other checks terminal → not applicable (PR paths outside .coderabbit.yaml auto_review). Treating as terminal; force '@coderabbitai review' if a review is desired."
				scm_log cr-watch "$(printf '{"pr":%s,"outcome":"not-applicable-path-filtered","elapsed":%s}' "$PR" "$ELAPSED")"
				exit 3
			fi
		fi
		echo "[${ELAPSED}s] CodeRabbit: ${STATE:-not-started} (poll again in ${INTERVAL}s)"
		sleep "$INTERVAL"
		;;
	skipping | neutral | skipped)
		# #2700: CodeRabbit completed its check without passing or failing it.
		# A rate limit is the reason with a next step (exit 4); any other
		# keeps polling, as before, and is named on the poll line.
		_cr_load_reason "$RAW"
		if printf '%s' "$CR_REASON" | grep -qiE 'rate.?limit|review limit reached'; then
			_cr_rate_limited_exit "$CR_HEAD" "$CR_REASON"
		fi
		echo "[${ELAPSED}s] CodeRabbit: $STATE${CR_REASON:+ ($CR_REASON)} (not a rate limit — polling)"
		sleep "$INTERVAL"
		;;
	*)
		echo "[${ELAPSED}s] CodeRabbit: $STATE (unrecognized — polling)"
		sleep "$INTERVAL"
		;;
	esac
done
