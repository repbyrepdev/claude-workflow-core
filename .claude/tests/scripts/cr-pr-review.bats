#!/usr/bin/env bats
# covers: scripts/cr/pr-review.sh
#
# (#2718) Runs the real command, with the real thread list and the real merge
# check behind it, against a stubbed `gh` that serves SCENES: what GitHub says
# at one moment. The stubbed `sleep` moves on to the next scene, and the last
# one stays.
#
# CodeRabbit's texts are the ones it wrote on this repository's pull requests.

load ../assert

HEAD=1111111111111111111111111111111111111111
OLD=2222222222222222222222222222222222222222

setup() {
	PLUGIN=$(cd "$BATS_TEST_DIRNAME/../../.." && pwd)
	CMD="$PLUGIN/scripts/cr/pr-review.sh"
	mkdir -p "$BATS_TEST_TMPDIR/bin" "$BATS_TEST_TMPDIR/repo"
	git init -q "$BATS_TEST_TMPDIR/repo"
	cd "$BATS_TEST_TMPDIR/repo" || return 1
	PLAY=0
	_play

	cat >"$BATS_TEST_TMPDIR/bin/gh" <<-'STUB'
		#!/bin/bash
		set -u
		echo "$*" >>"$SCENES/calls"
		n=$(cat "$SCENES/now")
		while [ ! -f "$SCENES/$n.json" ]; do n=$((n - 1)); done
		scene="$SCENES/$n.json"
		if [ "$(jq -r .down "$scene")" = "true" ]; then
			echo "HTTP 502: Bad Gateway" >&2
			exit 1
		fi
		case "$*" in
		"pr comment 7 --body "*)
			jq -nc --arg body "$5" --argjson age "${ASK_AGE:-0}" \
				'{id: 99, user: {login: "someone"}, body: $body, created_at: (now - $age | todate)}' >>"$SCENES/posted"
			;;
		"pr view --json number"*) echo 7 ;;
		"pr view 7 --json headRefOid"*) jq -r .pr.head.sha "$scene" ;;
		"repo view --json nameWithOwner"*) echo o/r ;;
		"repo view --json owner"*) echo o ;;
		"repo view --json name"*) echo r ;;
		"api graphql"*)
			jq '{data: {repository: {pullRequest: {reviewThreads: {pageInfo: {hasNextPage: false, endCursor: null}, nodes: .threads}}}}}' "$scene"
			;;
		*"/pulls/7/reviews"*) jq .reviews "$scene" ;;
		# Two pages, the second one only for who asks for all of them.
		"api --paginate "*"/check-runs"*) jq '{check_runs: .runs[:1]}, {check_runs: .runs[1:]}' "$scene" ;;
		*"/check-runs"*) jq '{check_runs: .runs[:1]}' "$scene" ;;
		*"/status?"*) jq '{statuses}' "$scene" ;;
		*"/issues/7/comments"*)
			touch "$SCENES/posted"
			jq --slurpfile posted "$SCENES/posted" '.comments + $posted' "$scene"
			;;
		*"/pulls/7") jq .pr "$scene" ;;
		*)
			echo "stub gh: not expected: $*" >&2
			exit 1
			;;
		esac
	STUB
	cat >"$BATS_TEST_TMPDIR/bin/sleep" <<-'STUB'
		#!/bin/bash
		echo "$1" >>"$SCENES/slept"
		echo $(($(cat "$SCENES/now") + 1)) >"$SCENES/now"
	STUB
	chmod +x "$BATS_TEST_TMPDIR/bin/gh" "$BATS_TEST_TMPDIR/bin/sleep"
	PATH="$BATS_TEST_TMPDIR/bin:$PATH"
}

# Starts over: a pull request with no scenes yet.
_play() {
	PLAY=$((PLAY + 1))
	N=0
	export SCENES="$BATS_TEST_TMPDIR/play$PLAY"
	mkdir "$SCENES"
	echo 1 >"$SCENES/now"
}

# $1 = jq that turns an open pull request, reviewed ten minutes ago with no
# verdict and nothing open, into the next scene.
_scene() {
	N=$((N + 1))
	jq -n --arg head "$HEAD" --arg old "$OLD" '
		def ago($s): now - $s | todate;
		def run($name; $f): {id: 10, name: $name, app: {slug: "github-actions"}, status: "completed",
			conclusion: "success", completed_at: ago(600), html_url: "https://example/\($name)", output: {title: null, summary: null}} + $f;
		def cr($f): run("CodeRabbit"; {app: {slug: "coderabbitai"},
			output: {title: "Finished", summary: "Result: Success - Review completed"}} + $f);
		def limited($s): cr({conclusion: "neutral", completed_at: ago($s),
			output: {title: "Review rate limited", summary: "Result: Rate limited - Review rate limited"}});
		def review($state; $sha; $s): {user: {login: "coderabbitai[bot]"}, state: $state, commit_id: $sha, submitted_at: ago($s), body: ""};
		def note($body; $s): {id: 5, user: {login: "coderabbitai[bot]"}, body: $body, created_at: ago($s), updated_at: ago($s)};
		def thread($id; $severity; $title): {id: $id, isResolved: false, isOutdated: false, resolvedBy: null, path: "a.sh", line: 12,
			originalLine: 12, comments: {nodes: [{author: {login: "coderabbitai"},
				body: "**<picture><img alt=\"\($severity)\"></picture> \($severity)** · **Functional Correctness**\n\n**\($title)**\n\nThe reason."}]}};
		{pr: {merged: false, state: "open", mergeable: true, head: {sha: $head}}, down: false,
		 reviews: [], runs: [cr({})], statuses: [], comments: [], threads: []} | '"$1" >"$SCENES/$N.json"
}

# What CodeRabbit writes into its comment when it does not approve, as a JSON
# string. _notice <its reason> [<the commit it is about>]
_notice() {
	jq -n --arg why "$1" --arg about "${2:-${HEAD:0:12}}" '"<!-- approval_notice_start -->\n**Automatic approval withheld**\n\n" + $why
		+ "\n\nCommit: `" + $about + "`.\n<!-- approval_notice_end -->\n\nThe rest of its comment."'
}
# shellcheck disable=SC2016  # its Markdown
EXCLUDED='The saved review excluded files that the target branch'"'"'s `reviews.path_filters` include. Restore coverage for those files and run a full review.

A reviewer can post `@coderabbitai approve` as a new top-level comment to request approval.'

# $1 = jq on the first scene that gives a time → the clock time it is printed as.
_clock() { jq -r "$1 | strflocaltime(\"%H:%M\")" "$SCENES/1.json"; }

_asked() { grep -c '^pr comment 7 --body @coderabbitai review$' "$SCENES/calls" || true; }

# --- status ----------------------------------------------------------------

@test "approved at the last commit with nothing open: ready to merge" {
	_scene '.reviews = [review("CHANGES_REQUESTED"; $old; 900), review("APPROVED"; $head; 60), review("COMMENTED"; $head; 30)]'
	run "$CMD" status 7
	[ "$status" -eq 0 ]
	assert_output_contains "CodeRabbit approved commit 11111111."
	assert_output_contains "Merge it with the github-pr-merge skill"
}

@test "an approval of an earlier commit says nothing about the last one" {
	_scene '.reviews = [review("APPROVED"; $old; 60)] | .runs = [cr({status: "in_progress", conclusion: null, completed_at: null})]'
	run "$CMD" status 7
	[ "$status" -eq 3 ]
	assert_output_contains "CodeRabbit is reviewing commit 11111111."
	assert_output_contains "pr-review.sh wait 7"
}

@test "changes asked for on an earlier commit say nothing about the last one" {
	_scene '.reviews = [review("CHANGES_REQUESTED"; $old; 900)] | .runs = [limited(60)]'
	run "$CMD" status 7
	[ "$status" -eq 3 ]
	assert_output_contains "no review left right now for commit 11111111."
	assert_output_lacks "asked for changes"
}

@test "changes asked for: the findings, the worst first, and one push for all" {
	_scene '.reviews = [review("APPROVED"; $head; 900), review("CHANGES_REQUESTED"; $head; 60)]
		| .threads = [thread("T1"; "Minor"; "Quote the path."), thread("T2"; "Major"; "Fail closed.")]'
	run "$CMD" status 7
	[ "$status" -eq 1 ]
	assert_output_contains "CodeRabbit asked for changes on commit 11111111."
	assert_output_contains "[major] a.sh:12  Fail closed."
	assert_output_contains "    T2  unaddressed"
	assert_output_contains "    The reason."
	[ "$(grep -o '\[m[a-z]*\]' <<<"$output" | tr -d '\n')" = "[major][minor]" ]
	assert_output_contains "in ONE commit and push once"
	assert_output_contains "thread-reply.sh 7 --thread ID --class"
}

@test "nothing serious left: answering costs no review, a push does" {
	_scene '.reviews = [review("CHANGES_REQUESTED"; $head; 60)] | .threads = [thread("T1"; "Minor"; "Quote the path.")]'
	run "$CMD" status 7
	[ "$status" -eq 1 ]
	assert_output_contains "nothing here is serious, so this can be the last round"
	assert_output_lacks "in ONE commit"
}

@test "a serious finding that GitHub calls outdated is serious until somebody answers it" {
	_scene '.reviews = [review("CHANGES_REQUESTED"; $head; 60)]
		| .threads = [thread("T1"; "Critical"; "Fail closed.") | .isOutdated = true]'
	run "$CMD" status 7
	[ "$status" -eq 1 ]
	assert_output_contains "T1  stranded"
	assert_output_contains "in ONE commit"
	assert_output_contains "does not mean that it is fixed"
	_play
	_scene '.reviews = [review("CHANGES_REQUESTED"; $head; 60)]
		| .threads = [thread("T1"; "Critical"; "Fail closed.") | .isOutdated = true
			| .comments.nodes += [{author: {login: "someone"}, body: "Fixed in a.sh:14."}]]'
	run "$CMD" status 7
	[ "$status" -eq 1 ]
	assert_output_contains "nothing here is serious"
}

@test "a finding without a severity counts as a serious one" {
	_scene '.reviews = [review("CHANGES_REQUESTED"; $head; 60)]
		| .threads = [thread("T1"; "Minor"; "x") | .comments.nodes[0].body = "Something is off here."]'
	run "$CMD" status 7
	[ "$status" -eq 1 ]
	assert_output_contains "[unknown] a.sh:12"
	assert_output_contains "in ONE commit"
}

@test "every thread closed after a change request: it approves by itself" {
	_scene '.reviews = [review("CHANGES_REQUESTED"; $head; 60)]
		| .threads = [thread("T1"; "Major"; "Fail closed.") | .isResolved = true]'
	run "$CMD" status 7
	[ "$status" -eq 3 ]
	assert_output_contains "it approves this commit by itself"
}

@test "an approval that CodeRabbit withholds does not come by itself: its reason, at once (#2725)" {
	local verb review
	for review in DISMISSED CHANGES_REQUESTED; do
		for verb in status wait; do
			_play
			_scene '.reviews = [review("'"$review"'"; $head; 60)] | .comments = [note('"$(_notice "$EXCLUDED")"'; 60)]'
			run "$CMD" "$verb" 7
			[ "$status" -eq 4 ]
			assert_output_contains "CodeRabbit withholds its approval of commit 11111111:"
			assert_output_contains "    The saved review excluded files that the target branch's \`reviews.path_filters\` include."
			assert_output_contains "Remove the reason and push."
			assert_output_lacks "coderabbitai approve"
			assert_output_lacks "by itself"
			[ ! -e "$SCENES/slept" ]
		done
	done
}

@test "a withheld approval beside open threads: both in one push" {
	_scene '.reviews = [review("CHANGES_REQUESTED"; $head; 60)] | .comments = [note('"$(_notice "$EXCLUDED")"'; 60)]
		| .threads = [thread("T1"; "Minor"; "Quote the path.")]'
	run "$CMD" status 7
	[ "$status" -eq 1 ]
	assert_output_contains "[minor] a.sh:12  Quote the path."
	assert_output_contains "Fix what is open above in the same commit."
	assert_output_lacks "nothing here is serious"
}

@test "approval withheld for the open threads is a change request like any other" {
	# shellcheck disable=SC2016  # its Markdown
	local why='1 review thread is still open and must be resolved first:

- [`a.sh:12`](https://github.com/o/r/pull/7#discussion_r1)

Resolve them on the pull request. A reviewer with write access can also post `@coderabbitai approve` as a new top-level comment to resolve the threads CodeRabbit started and request approval. Other requirements can still hold approval.'
	_scene '.reviews = [review("CHANGES_REQUESTED"; $head; 60)] | .comments = [note('"$(_notice "$why")"'; 60)]
		| .threads = [thread("T1"; "Minor"; "Quote the path.")]'
	run "$CMD" status 7
	[ "$status" -eq 1 ]
	assert_output_contains "nothing here is serious"
	assert_output_lacks "withholds"
	_play
	_scene '.reviews = [review("CHANGES_REQUESTED"; $head; 60)] | .comments = [note('"$(_notice "${why/1 review thread is/7 CodeRabbit review threads are}")"'; 60)]'
	run "$CMD" status 7
	[ "$status" -eq 3 ]
	assert_output_contains "it approves this commit by itself"
}

@test "a withheld approval is over with the next commit, and with the next request for a review" {
	_scene '.comments = [note('"$(_notice "$EXCLUDED" "${OLD:0:12}")"'; 60)]'
	run "$CMD" status 7
	[ "$status" -eq 0 ]
	assert_output_lacks "withholds"
	_play
	_scene '.comments = [note('"$(_notice "$EXCLUDED")"'; 120),
		{id: 6, user: {login: "someone"}, body: "@coderabbitai full review", created_at: ago(60)}]'
	run "$CMD" status 7
	[ "$status" -eq 3 ]
	assert_output_contains "CodeRabbit was asked at"
}

@test "a review without a verdict and nothing open can merge: the merge step asks" {
	_scene '.'
	run "$CMD" status 7
	[ "$status" -eq 0 ]
	assert_output_contains "reviewed commit 11111111 and left no verdict."
	assert_output_contains "The merge step asks for its approval."
}

@test "CodeRabbit's own older request is named when it left no verdict on the last commit" {
	_scene '.reviews = [review("CHANGES_REQUESTED"; $old; 900)]'
	run "$CMD" status 7
	[ "$status" -eq 0 ]
	assert_output_contains "It asked for changes on commit 22222222 and has not taken that back."
	assert_output_contains "The merge step asks for its approval."
	_play
	_scene '.reviews = [review("CHANGES_REQUESTED"; $old; 900), review("APPROVED"; $head; 60)]'
	run "$CMD" status 7
	[ "$status" -eq 0 ]
	assert_output_lacks "has not taken that back"
}

@test "a check that finished a moment ago is no verdict yet" {
	_scene '.runs = [cr({completed_at: ago(20)})]'
	run "$CMD" status 7
	[ "$status" -eq 3 ]
	assert_output_contains "finished with commit 11111111 a moment ago"
}

@test "no allowance left: says when the next review can start" {
	# Counted from the notice. The comment around it was edited again since.
	_scene '.runs = [limited(600)] | .comments = [note("## Review limit reached\n\n**Next included review available in 48 minutes.**"; 60)]'
	run "$CMD" status 7
	[ "$status" -eq 3 ]
	assert_output_contains "no review left right now"
	assert_output_contains "The next can start at $(_clock '.runs[0].completed_at | fromdate + 48 * 60 + 15')."
	# An older wording, about an earlier commit.
	_play
	_scene '.runs = [limited(60)] | .comments = [note("Please wait **11 minutes and 47 seconds** before requesting another review."; 600)]'
	run "$CMD" status 7
	[ "$status" -eq 3 ]
	assert_output_contains "The next can start at $(_clock '.comments[0].updated_at | fromdate + 11 * 60 + 47 + 15')."
}

@test "no allowance left and no time given: an hour" {
	_scene '.runs = [limited(600)]'
	run "$CMD" status 7
	[ "$status" -eq 3 ]
	assert_output_contains "The next can start at $(_clock '.runs[0].completed_at | fromdate + 3600 + 15')."
}

@test "paused reviews are said to be paused" {
	_scene '.runs = [cr({conclusion: "skipped", output: {title: "Review paused", summary: "Result: Skipped - Review paused"}})]'
	run "$CMD" status 7
	[ "$status" -eq 3 ]
	assert_output_contains "CodeRabbit paused its reviews"
}

@test "a skipped review gives its reason, and none will come by itself" {
	_scene '.runs = [cr({conclusion: "skipped", output: {title: "Review skipped", summary: "Too many files!\n\n166 files, 16 over the limit of 150."}})]'
	run "$CMD" status 7
	[ "$status" -eq 4 ]
	assert_output_contains "did not review commit 11111111: Review skipped Too many files! 166 files, 16 over the limit of 150."
}

@test "a failed check is something to fix, beside an approval too" {
	_scene '.reviews = [review("APPROVED"; $head; 60)] | .runs += [run("verify"; {conclusion: "failure"})]'
	run "$CMD" status 7
	[ "$status" -eq 1 ]
	assert_output_contains "Check failed: verify (failure)"
	assert_output_contains "https://example/verify"
}

@test "only the newest run of a check counts" {
	_scene '.reviews = [review("APPROVED"; $head; 60)]
		| .runs += [run("pr-lint"; {id: 12}), run("pr-lint"; {id: 11, conclusion: "failure"})]'
	run "$CMD" status 7
	[ "$status" -eq 0 ]
	assert_output_lacks "Check failed"
	# And the other way around.
	_play
	_scene '.reviews = [review("APPROVED"; $head; 60)]
		| .runs += [run("pr-lint"; {id: 11}), run("pr-lint"; {id: 12, conclusion: "failure"})]'
	run "$CMD" status 7
	[ "$status" -eq 1 ]
	assert_output_contains "Check failed: pr-lint"
}

@test "a commit status counts like a check, but for CodeRabbit's own" {
	local state
	for state in '1|Check failed: scan (error)|{context: "scan", state: "error"}' \
		'3|Still running: scan.|{context: "scan", state: "pending"}' \
		'0|nothing is open|{context: "scan", state: "success"}, {context: "CodeRabbit", state: "failure"}'; do
		_play
		_scene '.reviews = [review("APPROVED"; $head; 60)] | .statuses = ['"${state#*|*|}]"
		run "$CMD" status 7
		[ "$status" -eq "${state%%|*}" ]
		state=${state#*|}
		assert_output_contains "${state%%|*}"
	done
}

@test "a check still running holds back the merge" {
	_scene '.reviews = [review("APPROVED"; $head; 60)] | .runs += [run("verify"; {status: "in_progress", conclusion: null})]'
	run "$CMD" status 7
	[ "$status" -eq 3 ]
	assert_output_contains "Still running: verify."
}

@test "a check of the same name from another app is not CodeRabbit's" {
	_scene '.runs = [run("CodeRabbit"; {})]'
	run "$CMD" status 7
	[ "$status" -eq 3 ]
	assert_output_contains "CodeRabbit has not started on commit 11111111."
}

@test "a conflict with the base branch is something to fix" {
	_scene '.reviews = [review("APPROVED"; $head; 60)] | .pr.mergeable = false'
	run "$CMD" status 7
	[ "$status" -eq 1 ]
	assert_output_contains "It conflicts with its base branch"
}

@test "until GitHub knows whether it conflicts, it is not ready" {
	_scene '.reviews = [review("APPROVED"; $head; 60)] | .pr.mergeable = null'
	run "$CMD" status 7
	[ "$status" -eq 3 ]
	assert_output_contains "GitHub has not worked out yet whether it conflicts"
	assert_output_lacks "github-pr-merge"
	_scene '.reviews = [review("APPROVED"; $head; 60)]'
	run "$CMD" wait 7
	[ "$status" -eq 0 ]
	assert_output_contains "has not worked out yet"
	assert_output_contains "Merge it with the github-pr-merge skill"
}

@test "a draft is not ready, whatever CodeRabbit said, and nobody waits for it" {
	_scene '.reviews = [review("APPROVED"; $head; 60)] | .pr.draft = true'
	run "$CMD" status 7
	[ "$status" -eq 1 ]
	assert_output_contains "It is a draft."
	assert_output_contains "gh pr ready 7"
	assert_output_lacks "github-pr-merge"
	_play
	_scene '.pr.draft = true | .runs = []'
	run "$CMD" wait 7
	[ "$status" -eq 1 ]
	assert_output_contains "gh pr ready 7"
	[ ! -e "$SCENES/slept" ]
}

@test "a finding outside the diff has no thread, and is shown all the same" {
	_scene '.reviews = [review("CHANGES_REQUESTED"; $head; 60)
		| .body = "<details>\n<summary>⚠️ Outside diff range comments (1)</summary>\n\n`b.sh`: 40: The caller still expects two values.\n</details>"]'
	run "$CMD" status 7
	[ "$status" -eq 1 ]
	assert_output_contains "The caller still expects two values."
	assert_output_contains "in ONE commit"
}

@test "a failed pre-merge check names its remedy, a warning does not block" {
	_scene '.reviews = [review("APPROVED"; $head; 60)]
		| .comments = [note("🚥 Pre-merge checks | ✅ 3 | ❌ 1\n\n| Description check | ❌ Error | No test plan. |\n</details>"; 60)]'
	run "$CMD" status 7
	[ "$status" -eq 1 ]
	assert_output_contains "No test plan."
	assert_output_contains "@coderabbitai run pre-merge checks"
	_play
	_scene '.reviews = [review("APPROVED"; $head; 60)]
		| .comments = [note("<summary>Pre-merge checks: <img src=\"x/pre-merge-checks-counter-failed-14-v2.svg\"> 1</summary>\n\n| ![Warning](https://x/pre-merge-checks-warning.svg)&nbsp;Linked Issues check | One point is open. |"; 60)]'
	run "$CMD" status 7
	[ "$status" -eq 0 ]
	assert_output_contains "Warning: Linked Issues check | One point is open."
}

@test "somebody else's change request holds back the merge, with its text" {
	_scene '.reviews = [review("APPROVED"; $head; 60),
		(review("CHANGES_REQUESTED"; $head; 30) | .user.login = "github-actions[bot]" | .body = "1. `a.sh:3` drops the error.\n2. No test.")]'
	run "$CMD" status 7
	[ "$status" -eq 1 ]
	assert_output_contains "CodeRabbit approved commit 11111111."
	assert_output_contains "github-actions[bot] asked for changes on commit 11111111"
	assert_output_contains '    1. `a.sh:3` drops the error.'
	assert_output_contains "    2. No test."
	assert_output_contains "in ONE commit"
}

@test "their request on an earlier commit stands, once no check can still take it back" {
	_scene '.reviews = [review("APPROVED"; $head; 60), (review("CHANGES_REQUESTED"; $old; 900) | .user.login = "someone")]
		| .runs += [run("Backup review"; {status: "in_progress", conclusion: null})]'
	_scene '.reviews = [review("APPROVED"; $head; 60), (review("CHANGES_REQUESTED"; $old; 900) | .user.login = "someone")]'
	run "$CMD" wait 7
	[ "$status" -eq 1 ]
	assert_output_contains "Still running: Backup review."
	assert_output_contains "someone asked for changes on commit 22222222"
	# Taken back: by their own approval, or by a dismissal.
	for taken in APPROVED DISMISSED; do
		_play
		_scene '.reviews = [review("APPROVED"; $head; 60), (review("CHANGES_REQUESTED"; $old; 900), review("'"$taken"'"; $old; 800) | .user.login = "someone")]'
		run "$CMD" status 7
		[ "$status" -eq 0 ]
	done
}

@test "an objection in a thread we closed is shown" {
	_scene '.reviews = [review("APPROVED"; $head; 60)]
		| .threads = [thread("T1"; "Minor"; "Quote the path.") | .isResolved = true | .resolvedBy = {login: "someone"}
			| .comments.nodes += [{author: {login: "someone"}, body: "fixed"}, {author: {login: "coderabbitai"}, body: "One case remains."}]]'
	run "$CMD" status 7
	[ "$status" -eq 0 ]
	assert_output_contains "is it an objection?"
	assert_output_contains "a.sh:12  One case remains."
}

@test "merged and closed pull requests need nothing read about them" {
	_scene '.pr.merged = true | .pr.state = "closed"'
	run "$CMD" status 7
	[ "$status" -eq 0 ]
	assert_output_contains "It is merged."
	_play
	_scene '.pr.state = "closed"'
	run "$CMD" status 7
	[ "$status" -eq 4 ]
	assert_output_contains "closed without a merge"
}

@test "status never writes, whatever the state" {
	local state
	for state in '3|paused its reviews|.runs = [cr({conclusion: "skipped", output: {title: "Review paused", summary: ""}})]' \
		'3|no review left|.runs = [limited(9000)] | .threads = [thread("T1"; "Major"; "x")]' \
		'1|asked for changes|.reviews = [review("CHANGES_REQUESTED"; $head; 60)] | .threads = [thread("T1"; "Minor"; "x")]'; do
		_play
		_scene "${state#*|*|}"
		run "$CMD" status 7
		[ "$status" -eq "${state%%|*}" ]
		state=${state#*|}
		assert_output_contains "${state%%|*}"
		[ "$(grep -c 'pr comment\|mutation' "$SCENES/calls" || true)" = "0" ]
	done
}

@test "what cannot be read is said, and is no state" {
	_scene '.down = true'
	run "$CMD" status 7
	[ "$status" -eq 2 ]
	assert_output_contains "could not read pull request #7: HTTP 502"
	# The threads alone cannot be read: an approval is not reported as ready.
	_play
	_scene '.reviews = [review("APPROVED"; $head; 60)] | .threads = null'
	run "$CMD" status 7
	[ "$status" -eq 2 ]
	assert_output_lacks "github-pr-merge"
}

@test "without a number it takes the branch's own pull request; the rest is refused" {
	_scene '.reviews = [review("APPROVED"; $head; 60)]'
	run "$CMD" status
	[ "$status" -eq 0 ]
	for args in "" "look 7" "status 7 8" "status seven" "wait 7 --timeout 0" "wait 7 --timeout"; do
		# shellcheck disable=SC2086  # the words of one command line
		run "$CMD" $args
		[ "$status" -eq 2 ] || {
			echo "accepted: '$args'"
			return 1
		}
		assert_output_contains "Usage:"
	done
	run "$CMD" --help
	[ "$status" -eq 0 ]
	assert_output_contains "Exit:"
}

# --- wait ------------------------------------------------------------------

@test "wait says each state once and returns with the approval" {
	_scene '.runs = [cr({status: "in_progress", conclusion: null, completed_at: null})]'
	_scene '.runs = [cr({status: "in_progress", conclusion: null, completed_at: null})]'
	_scene '.runs = [cr({completed_at: ago(5)})]'
	_scene '.reviews = [review("APPROVED"; $head; 1)] | .runs = [cr({completed_at: ago(35)})]'
	run "$CMD" wait 7
	[ "$status" -eq 0 ]
	[ "$(grep -c 'is reviewing commit' <<<"$output")" = "1" ]
	assert_output_contains "a moment ago"
	assert_output_contains "Merge it with the github-pr-merge skill"
	[ "$(tr '\n' ' ' <"$SCENES/slept")" = "60 60 30 " ]
	[ "$(_asked)" = "0" ]
}

@test "wait returns with the findings" {
	_scene '.runs = [cr({status: "queued", conclusion: null, completed_at: null})]'
	_scene '.reviews = [review("CHANGES_REQUESTED"; $head; 1)] | .threads = [thread("T1"; "Major"; "Fail closed.")]'
	run "$CMD" wait 7
	[ "$status" -eq 1 ]
	assert_output_contains "[major] a.sh:12  Fail closed."
}

@test "wait asks for a limited review once it can start, once" {
	_scene '.runs = [limited(60)] | .comments = [note("**Next included review available in 3 minutes.**"; 60)]'
	_scene '.runs = [limited(200)] | .comments = [note("**Next included review available in 3 minutes.**"; 200)]'
	_scene '.runs = [limited(260)] | .comments = [note("**Next included review available in 3 minutes.**"; 260)]'
	_scene '.runs = [cr({id: 20, status: "in_progress", conclusion: null, completed_at: null}), limited(320)]'
	_scene '.reviews = [review("APPROVED"; $head; 1)]'
	run "$CMD" wait 7
	[ "$status" -eq 0 ]
	assert_output_contains "no review left right now"
	assert_output_contains "Asked CodeRabbit for the review."
	assert_output_contains "CodeRabbit was asked at"
	[ "$(_asked)" = "1" ]
	# In the second scene, and not before: 3 minutes and 15 seconds are over.
	[ "$(sed -n '/pr comment/=' "$SCENES/calls")" -gt "$(sed -n '/check-runs/=' "$SCENES/calls" | sed -n 2p)" ]
}

@test "wait asks a paused CodeRabbit at once, and somebody's request counts as one" {
	_scene '.runs = [cr({conclusion: "skipped", output: {title: "Review paused", summary: ""}})]'
	_scene '.reviews = [review("APPROVED"; $head; 1)]'
	run "$CMD" wait 7
	[ "$status" -eq 0 ]
	[ "$(_asked)" = "1" ]

	_play
	_scene '.runs = [limited(4000)] | .comments = [{id: 6, user: {login: "someone"}, body: "@coderabbitai full review", created_at: ago(120)}]'
	_scene '.reviews = [review("APPROVED"; $head; 1)]'
	run "$CMD" wait 7
	[ "$status" -eq 0 ]
	assert_output_contains "CodeRabbit was asked at"
	[ "$(_asked)" = "0" ]
}

@test "wait gives up after three requests that started nothing" {
	export ASK_AGE=700
	_scene '.runs = [limited(9000)]'
	run "$CMD" wait 7
	[ "$status" -eq 4 ]
	assert_output_contains "asked three times and has not started"
	[ "$(_asked)" = "3" ]
}

@test "a failed check: fixed first when no review has started, with its findings when one has" {
	_scene '.runs = [limited(60), run("verify"; {conclusion: "failure"})]'
	run "$CMD" wait 7
	[ "$status" -eq 1 ]
	assert_output_contains "Check failed: verify"
	assert_output_contains "this push costs none"

	_play
	_scene '.runs = [cr({status: "in_progress", conclusion: null, completed_at: null}), run("verify"; {conclusion: "failure"})]'
	_scene '.reviews = [review("CHANGES_REQUESTED"; $head; 1)] | .runs += [run("verify"; {conclusion: "failure"})]
		| .threads = [thread("T1"; "Minor"; "Quote the path.")]'
	run "$CMD" wait 7
	[ "$status" -eq 1 ]
	assert_output_contains "Check failed: verify"
	assert_output_contains "[minor] a.sh:12  Quote the path."
	assert_output_contains "in ONE commit"
}

@test "wait goes on for a check that still runs after the approval" {
	_scene '.reviews = [review("APPROVED"; $head; 60)] | .runs += [run("verify"; {status: "in_progress", conclusion: null})]'
	_scene '.reviews = [review("APPROVED"; $head; 60)] | .runs += [run("verify"; {})]'
	run "$CMD" wait 7
	[ "$status" -eq 0 ]
	assert_output_contains "Still running: verify."
	[ "$(wc -l <"$SCENES/slept" | tr -d ' ')" = "1" ]
}

@test "wait returns when CodeRabbit does not start, or does not approve, within ten minutes" {
	_scene '.runs = []'
	run "$CMD" wait 7
	[ "$status" -eq 4 ]
	assert_output_contains "Is CodeRabbit set up"
	[ "$(wc -l <"$SCENES/slept" | tr -d ' ')" = "10" ]

	_play
	_scene '.reviews = [review("CHANGES_REQUESTED"; $head; 60)]'
	run "$CMD" wait 7
	[ "$status" -eq 4 ]
	assert_output_contains "it has not approved"
	[ "$(wc -l <"$SCENES/slept" | tr -d ' ')" = "10" ]
}

@test "wait rides out four failed reads, not five" {
	_scene '.down = true'
	for _ in 2 3 4; do _scene '.down = true'; done
	_scene '.reviews = [review("APPROVED"; $head; 60)]'
	run "$CMD" wait 7
	[ "$status" -eq 0 ]

	_play
	_scene '.down = true'
	run "$CMD" wait 7
	[ "$status" -eq 2 ]
	assert_output_contains "could not read pull request #7: HTTP 502"
	[ "$(wc -l <"$SCENES/slept" | tr -d ' ')" = "4" ]
}

@test "wait ends at its own time limit" {
	_scene '.runs = [cr({status: "in_progress", conclusion: null, completed_at: null})]'
	run "$CMD" wait 7 --timeout 3
	[ "$status" -eq 3 ]
	assert_output_contains "Not done after 3 minutes"
	[ "$(tr '\n' ' ' <"$SCENES/slept")" = "60 60 60 " ]
	# The last pause is only as long as what is left.
	_play
	_scene '.runs = [cr({completed_at: ago(5)})]'
	_scene '.runs = [cr({status: "in_progress", conclusion: null, completed_at: null})]'
	run "$CMD" wait 7 --timeout 1
	[ "$status" -eq 3 ]
	assert_output_contains "Not done after 1 minutes"
	[ "$(tr '\n' ' ' <"$SCENES/slept")" = "30 30 " ]
}
