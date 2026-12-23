#!/bin/bash
set -euo pipefail
# (#2718) Where a pull request stands: CodeRabbit's verdict, what it still has
# open, the checks beside it, and what to do next. The same command waits.
#
# Usage:
#   pr-review.sh status [PR]
#   pr-review.sh wait [PR] [--timeout MINUTES]      default 90; run it in the
#                                                   background
#
# Without a number it takes the current branch's pull request.
#
# `status` only reads. `wait` returns as soon as there is something to do. When
# CodeRabbit's hourly allowance was used up, or it paused its reviews, it does
# not come back to the commit by itself, so `wait` asks for the review with a
# comment (`@coderabbitai review`) as soon as one can start. It ends at once when
# CodeRabbit says that it withholds its approval for a reason that closing the
# threads does not remove, such as files it was told not to read (#2725).
#
# The verdict is CodeRabbit's latest decision on the pull request's LAST commit.
# Its green check alone is no verdict: a review it skipped, paused or had no
# allowance for ends as a finished check too. A change request from anybody else
# holds back the merge as well, so it is listed with the findings. CodeRabbit's
# own on an earlier commit is only named: it reads every new commit again, and
# the merge step asks it for the approval that takes the request back.
#
# Exit:
#   0  ready for github-pr-merge, or merged already
#   1  something to fix, to answer or to decide; it is listed
#   2  wrong use, or GitHub could not be read
#   3  not done: the review, its verdict, a check or GitHub's own answer about
#      conflicts is still to come
#   4  no review, or no approval, will come by itself; the reason is printed

HERE=$(CDPATH='' cd -- "$(dirname "$0")" && pwd)
REPLY="$HERE/thread-reply.sh"
GATE="$HERE/../../hooks/_pr-cr-findings.sh"
# How a review and a comment read, shared with the merge gate.
# shellcheck source=../../_lib/cr-thread-state.sh
source "$HERE/../../_lib/cr-thread-state.sh" || exit 2

_wrong() {
	echo "pr-review: $1" >&2
	sed -n '/^# Usage:/,/^# Without/p' "$0" | sed 's/^# \{0,1\}//; $d' >&2
	exit 2
}

VERB="${1:-}"
[ $# -eq 0 ] || shift
PR=""
MINUTES=90
while [ $# -gt 0 ]; do
	case "$1" in
	--timeout)
		[[ ${2:-} =~ ^[1-9][0-9]*$ ]] || _wrong "--timeout takes a number of minutes"
		MINUTES="$2"
		shift 2
		;;
	*)
		if [ -n "$PR" ] || ! [[ $1 =~ ^[1-9][0-9]*$ ]]; then
			_wrong "not understood: $1"
		fi
		PR="$1"
		shift
		;;
	esac
done
case "$VERB" in
status | wait) ;;
-h | --help | help)
	sed -n '3,/^$/p' "$0" | sed 's/^# \{0,1\}//'
	exit 0
	;;
*) _wrong "say status or wait" ;;
esac

WORK=$(mktemp -d "${TMPDIR:-/tmp}/pr-review.XXXXXX") || exit 2
trap 'rm -rf "$WORK"' EXIT

if [ -z "$PR" ] && ! PR=$(gh pr view --json number --jq .number 2>"$WORK/err"); then
	_wrong "this branch has no pull request ($(head -c 200 "$WORK/err")); name one"
fi

# --- what GitHub says -----------------------------------------------------

# Everything `status` and `wait` decide on, from five reads. `line` is the state
# in words. Of several runs of one check, the newest counts. Some services report
# by a commit status instead, which GitHub shows among the checks too.
# shellcheck disable=SC2016
STATE_JQ="$CR_DEFS_JQ"'
def cr: .user.login | cr_login;
def seconds: [scan("([0-9]+)\\s*(second|minute|hour|day)")
	| (.[0] | tonumber) * {second: 1, minute: 60, hour: 3600, day: 86400}[.[1]]] | add;
def clock: strflocaltime("%H:%M");
$pr[0] as $pr | $pr.head.sha as $head | $head[0:8] as $commit
| ([$runs[].check_runs[]] | group_by([.app.slug, .name]) | map(max_by(.id))) as $checks
| ([$checks[] | select(.app.slug == "coderabbitai")] | max_by(.id)) as $run
| ([$checks[] | select(.app.slug != "coderabbitai")]
	+ [$statuses[].statuses[] | select(.context | cr_login | not)
		| {name: .context, html_url: .target_url, conclusion: .state, status: (if .state == "pending" then .state else "completed" end)}]) as $others
| [$others[] | select(.status != "completed") | .name] as $running
| ([$reviews[][]] | '"$PR_LATEST_DECISIONS_JQ"') as $decisions
| ([$decisions[] | select(cr)][0]) as $verdict
| (if $run.completed_at then $run.completed_at | fromdate else 0 end) as $done
| ([$comments[][] | select(cr | not) | select((.body // "") | test("@coderabbitai\\s+(full\\s+)?review\\b"; "i"))
	| .created_at | fromdate] | max // 0) as $asked
# "Next included review available in 48 minutes." counts from its writing; the
# comment may be edited again later, or be about an earlier commit.
| ([$comments[][] | select(cr) | {at: (.updated_at // .created_at | fromdate),
	wait: ((.body // "") | (capture("Next included review available in (?<w>[^.\\n*]+)").w
		// capture("[Pp]lease wait \\*\\*(?<w>[^*]+)\\*\\*").w // empty) | seconds // empty)}] | max_by(.at)) as $notice
| (if $notice then ([$notice.at, $done] | min) + $notice.wait else $done + 3600 end + 15) as $due
| "\($run.output.title // "") \($run.output.summary // "")" as $said
# Said about this commit, and nobody has asked for a new review since.
| ([$comments[][] | select(cr) | {at: (.updated_at // .created_at | fromdate)} + cr_withheld
	| select((.commit as $about | $head | startswith($about)) and .at >= $asked)] | max_by(.at)) as $withheld
| (if $pr.merged then "merged"
   elif $pr.state == "closed" then "closed"
   elif $pr.draft then "draft"
   elif $verdict.state == "APPROVED" and $verdict.commit_id == $head then "approved"
   elif $run == null then "absent"
   elif $run.status != "completed" then "reviewing"
   elif $withheld then "withheld"
   elif $verdict.state == "CHANGES_REQUESTED" and $verdict.commit_id == $head then "changes"
   elif $asked > $done and now - $asked < 600 then "asked"
   elif ($said | test("rate.?limit|review limit"; "i")) then "limited"
   elif ($said | test("review paused"; "i")) then "paused"
   elif now - $done < 180 then "settling"
   elif $run.conclusion != "success" then "skipped"
   else "reviewed" end) as $state
| {merged: "It is merged.",
   closed: "It was closed without a merge.",
   draft: "It is a draft. CodeRabbit leaves drafts alone, and nobody can merge one.",
   approved: "CodeRabbit approved commit \($commit).",
   absent: "CodeRabbit has not started on commit \($commit).",
   reviewing: "CodeRabbit is reviewing commit \($commit).",
   withheld: "CodeRabbit withholds its approval of commit \($commit):\n\($withheld.reason // "" | split("\n") | map("    " + .) | join("\n"))",
   changes: "CodeRabbit asked for changes on commit \($commit).",
   asked: "CodeRabbit was asked at \($asked | clock) to review commit \($commit), and has not started.",
   limited: "CodeRabbit has no review left right now for commit \($commit). The next can start at \($due | clock).",
   paused: "CodeRabbit paused its reviews of this pull request, so commit \($commit) has none.",
   settling: "CodeRabbit finished with commit \($commit) a moment ago; its verdict can follow within three minutes.",
   skipped: "CodeRabbit did not review commit \($commit): \($said | gsub("\\s+"; " ") | .[0:200])",
   reviewed: "CodeRabbit reviewed commit \($commit) and left no verdict."} as $lines
# GitHub works out whether it conflicts after every push, and says null until then.
| {state: $state, line: $lines[$state], due: $due, conflict: ($pr.mergeable == false), unsure: ($pr.mergeable == null),
   running: $running,
   earlier: (if $verdict.state == "CHANGES_REQUESTED" and $verdict.commit_id != $head then $verdict.commit_id[0:8] else null end),
   # One on an earlier commit stands, but a check that still runs may be the
   # same reviewer reading the new one.
   requests: [$decisions[] | select((cr | not) and .state == "CHANGES_REQUESTED" and (.commit_id == $head or $running == []))
	| {login: .user.login, commit: .commit_id[0:8], text: (.body | cr_lines | join("\n") | .[0:4000])}],
   failed: [$others[] | select(.status == "completed" and (.conclusion | IN("success", "neutral", "skipped") | not))
	| {name, conclusion, url: .html_url}]}'

# Reads the pull request into look.json. Fails, with the reason in err, when a
# read does: half an answer would pass for a state.
_look() {
	local api="repos/{owner}/{repo}" head
	gh api "$api/pulls/$PR" >"$WORK/pr.json" 2>"$WORK/err" || return 1
	head=$(jq -er .head.sha "$WORK/pr.json" 2>"$WORK/err") || return 1
	gh api --paginate "$api/pulls/$PR/reviews?per_page=100" >"$WORK/reviews.json" 2>"$WORK/err" || return 1
	gh api --paginate "$api/commits/$head/check-runs?per_page=100" >"$WORK/runs.json" 2>"$WORK/err" || return 1
	gh api --paginate "$api/commits/$head/status?per_page=100" >"$WORK/statuses.json" 2>"$WORK/err" || return 1
	gh api --paginate "$api/issues/$PR/comments?per_page=100" >"$WORK/comments.json" 2>"$WORK/err" || return 1
	jq -n --slurpfile pr "$WORK/pr.json" --slurpfile reviews "$WORK/reviews.json" \
		--slurpfile runs "$WORK/runs.json" --slurpfile statuses "$WORK/statuses.json" \
		--slurpfile comments "$WORK/comments.json" \
		"$STATE_JQ" >"$WORK/look.json" 2>"$WORK/err"
}

_get() { jq -r "$1" "$WORK/look.json"; }

# Counts what is left to do into LEFT: open threads, failed checks, a conflict,
# change requests from others, and the two kinds of finding that have no thread
# (a pre-merge check, a comment on a line outside the diff), which the merge
# gate's own check reads.
LEFT=0
_left() {
	"$REPLY" "$PR" --json >"$WORK/threads.json" 2>"$WORK/err" || return 1
	"$GATE" "$PR" >"$WORK/gate.txt" 2>"$WORK/err" || grep -q '^TOTAL needing cleanup: [1-9]' "$WORK/gate.txt" || return 1
	awk '/^=== (CR walkthrough|Outside-diff)/ { on = 1 } on' "$WORK/gate.txt" |
		sed -E 's/<[^>]*>//g; s/[[:space:]]+$//' | awk 'NF' >"$WORK/other.txt"
	awk '/^=== Pre-merge warnings/ { on = 1 } !NF { on = 0 } on' "$WORK/gate.txt" >"$WORK/warnings.txt"
	LEFT=$(jq -n --slurpfile look "$WORK/look.json" --slurpfile threads "$WORK/threads.json" --rawfile other "$WORK/other.txt" '
		$threads[0].unresolved + ($look[0].failed + $look[0].requests | length)
		+ (if $look[0].conflict then 1 else 0 end) + (if $other == "" then 0 else 1 end)')
}

# A check failed, or the pull request conflicts with its base: this needs a push
# whatever CodeRabbit says.
_blocked() { [ "$(_get '.conflict or (.failed != [])')" = "true" ]; }

# --- what to say ----------------------------------------------------------

_list() {
	local part
	_get '(if .conflict then "\nIt conflicts with its base branch. Merge the base into it." else empty end),
		(.failed[] | "\nCheck failed: \(.name) (\(.conclusion))\n    \(.url)"),
		(.requests[] | "\n\(.login) asked for changes on commit \(.commit), which stands until they approve:",
			(.text | split("\n")[] | "    " + .))'
	jq -r '(.threads[] | "\n[\(.severity)] \(.path):\(.line)  \(.title)\n    \(.id)  \(.reply_state)",
			(.text | select(. != "") | split("\n")[] | "    " + .)),
		(if (.answers | length) > 0 then "\nCodeRabbit wrote back in threads you closed; is it an objection?" else empty end),
		(.answers[] | "    \(.path):\(.line)  \(.text)")' "$WORK/threads.json"
	for part in warnings other; do
		[ ! -s "$WORK/$part.txt" ] || printf '\n%s\n' "$(cat "$WORK/$part.txt")"
	done
}

_advice() {
	local serious
	serious=$(jq '[.threads[] | select((.answered | not) and (.severity | IN("critical", "major", "unknown")))] | length' "$WORK/threads.json")
	echo
	if [ "$serious" -gt 0 ] || [ -s "$WORK/other.txt" ] || [ "$(_get '.requests != []')" = "true" ] || _blocked; then
		echo "Next: check each finding against the code. Fix the real ones, the small ones"
		echo "worth it too, in ONE commit and push once, because every push costs a review."
		echo "Answer the others, which also closes them:"
	else
		echo "Next: nothing here is serious, so this can be the last round. A push costs"
		echo "another review. An answer costs none, and CodeRabbit approves this commit once"
		echo "every thread is closed:"
	fi
	echo "  $REPLY $PR --thread ID --class false-positive|rejected-by-design|verified-fixed --body TEXT [--path FILE]"
	echo "  $REPLY $PR --thread ID --resolve        answered already, or stranded and checked:"
	echo "      a thread is stranded once its line changed, which does not mean that it is fixed"
	if grep -q '^=== CR walkthrough' "$WORK/other.txt"; then
		echo "A pre-merge check reads the text of the pull request and of its issue. Correct"
		echo "that, then comment: @coderabbitai run pre-merge checks"
	fi
}

_next_wait() {
	[ "$VERB" = "wait" ] || printf '\nNext: %s wait %s    (in the background)\n' "$0" "$PR"
}

# Everything below the state's own line. Returns the exit code; for `wait`, 3
# means go on.
_report() {
	local state running
	state=$(_get .state)
	case "$state" in
	merged) return 0 ;;
	closed) return 4 ;;
	draft)
		echo "Next, when it is ready: gh pr ready $PR"
		return 1
		;;
	esac
	_left || return 2
	_list
	case "$state" in
	absent | limited | paused)
		if _blocked; then
			printf '\nNext: fix that and push now. No review has started, so this push costs none.\n'
			return 1
		fi
		_next_wait
		return 3
		;;
	reviewing | settling | asked)
		# Open threads are from an earlier commit. This review closes the ones
		# whose finding is fixed, and may bring more to fix in the same push.
		_next_wait
		return 3
		;;
	esac
	if [ "$state" = "withheld" ]; then
		printf '\nNext: closing threads does not change that. Remove the reason and push. Files that\n'
		echo "it was told to skip: let it read them, or take them out of the branch."
		[ "$LEFT" -gt 0 ] || return 4
		echo "Fix what is open above in the same commit."
		return 1
	fi
	if [ "$LEFT" -gt 0 ]; then
		_advice
		return 1
	fi
	case "$state" in
	changes)
		echo "Every thread is closed, so it approves this commit by itself, usually within"
		echo "five minutes."
		_next_wait
		return 3
		;;
	skipped)
		echo "Next: remove the reason, or ask for the review with a comment: @coderabbitai review"
		return 4
		;;
	esac
	running=$(_get '.running | join(", ")')
	if [ -n "$running" ]; then
		echo "Still running: $running."
		_next_wait
		return 3
	fi
	if [ "$(_get .unsure)" = "true" ]; then
		echo "GitHub has not worked out yet whether it conflicts with its base branch."
		_next_wait
		return 3
	fi
	if [ "$state" != "approved" ]; then
		_get '.earlier | strings | "It asked for changes on commit \(.) and has not taken that back."'
		echo "The merge step asks for its approval."
	fi
	echo "Next: nothing is open. Merge it with the github-pr-merge skill."
}

_unread() { echo "pr-review: could not read pull request #$PR: $(head -c 300 "$WORK/err")" >&2; }

# --- the two commands -----------------------------------------------------

RC=0
if [ "$VERB" = "status" ]; then
	if _look; then
		_get .line
		_report || RC=$?
	else
		RC=2
	fi
	[ "$RC" -ne 2 ] || _unread
	exit "$RC"
fi

# Time is the sum of the pauses. STILL is how long nothing has changed.
WAITED=0
STILL=0
MISSED=0
ASKED=0
LAST=""
while :; do
	PAUSE=60
	RC=3
	if _look; then
		STATE=$(_get .state)
		SAID=$(_get .line)
		case "$STATE" in
		settling) PAUSE=30 ;;
		reviewing | asked) ;;
		*)
			if ! [[ $STATE =~ ^(absent|limited|paused)$ ]] || _blocked; then
				RC=0
				_report >"$WORK/report.txt" || RC=$?
				SAID="$SAID"$'\n'"$(cat "$WORK/report.txt")"
			fi
			;;
		esac
	else
		RC=2
	fi

	if [ "$RC" -eq 2 ]; then
		MISSED=$((MISSED + 1))
		if [ "$MISSED" -ge 5 ]; then
			_unread
			exit 2
		fi
	else
		MISSED=0
		if [ "$SAID" != "$LAST" ]; then
			echo "$(date '+%H:%M')  $SAID"
			LAST="$SAID"
			STILL=0
		fi
		[ "$RC" -eq 3 ] || exit "$RC"
		if [ "$STATE" = "paused" ] || { [ "$STATE" = "limited" ] && [ "$(_get 'now >= .due')" = "true" ]; }; then
			if [ "$ASKED" -ge 3 ]; then
				echo "CodeRabbit was asked three times and has not started."
				exit 4
			fi
			if gh pr comment "$PR" --body '@coderabbitai review' >/dev/null 2>"$WORK/err"; then
				ASKED=$((ASKED + 1))
				echo "$(date '+%H:%M')  Asked CodeRabbit for the review."
			else
				echo "pr-review: could not comment on #$PR: $(head -c 200 "$WORK/err")" >&2
			fi
		fi
		# Two states that should pass within minutes.
		if [ "$STILL" -ge 600 ] && [ "$STATE" = "absent" ]; then
			echo "Nothing has happened for ten minutes. Is CodeRabbit set up for this repository?"
			echo "Ask for the review with a comment: @coderabbitai review"
			exit 4
		elif [ "$STILL" -ge 600 ] && [ "$STATE" = "changes" ]; then
			echo "Ten minutes have passed and it has not approved. Ask it to look again with a"
			echo "comment, which costs a review: @coderabbitai review"
			exit 4
		fi
	fi

	UNTIL=$((MINUTES * 60 - WAITED))
	if [ "$UNTIL" -le 0 ]; then
		echo "Not done after $MINUTES minutes. Run the same command again to go on waiting."
		exit 3
	fi
	[ "$PAUSE" -le "$UNTIL" ] || PAUSE=$UNTIL
	sleep "$PAUSE"
	WAITED=$((WAITED + PAUSE))
	STILL=$((STILL + PAUSE))
done
