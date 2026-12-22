#!/usr/bin/env bats
# covers: scripts/cr/thread-reply.sh
#
# (#2548, #2718) A CodeRabbit thread that is fixed, wrong, or right but
# declined needs an answer, not another push. Until #2548 nothing said what to
# do with one, and the merge gate stalled on it (PR #2540: 5 threads, 1 fixable
# by code). Until #2718 the answer left the thread open for CodeRabbit to
# close, and it never closes one that was declined.
#
# Drives the REAL script against a tmp git repo with a PATH-stubbed `gh`, so
# the GraphQL read/classify/reply/close paths run without the network.
#
# What matters, and why each is here:
#   * An answer closes its thread, and a thread nobody answered is never closed.
#   * verified-fixed is gated on `git show HEAD:<path>`. On #2540 a commit
#     message claimed a fix that had been lost from the tree; CR was right to
#     keep flagging it. "Verify against the committed file, not memory" has to
#     be a command, not a habit.
#   * actionable is refused for reply: a real defect must not leave with prose
#     attached instead of a code change.
#   * reply_state is read SERVER-SIDE, so it survives a session reset.

# Per-test STUB exports feed PATH-stubbed children within the same test
# (SC2030/SC2031 false positives — same as the sibling cr suites).
# shellcheck disable=SC2030,SC2031

load ../assert

setup() {
	PLUGIN=$(cd "${BATS_TEST_DIRNAME}/../../.." && pwd)
	TR="$PLUGIN/scripts/cr/thread-reply.sh"
	[ -x "$TR" ]
	command -v git >/dev/null
	command -v jq >/dev/null
	TEST_TMP=$(mktemp -d -t cr-threadreply.XXXXXX) || {
		echo "FATAL: mktemp failed" >&2
		return 1
	}
	(
		set -e
		cd "$TEST_TMP"
		git init -q
		mkdir -p bin .claude/logs
		printf 'committed\n' >tracked.txt
		git add tracked.txt
		git -c user.email=t@t -c user.name=t commit -q -m init
	) || {
		echo "FATAL: TEST_TMP fixture init failed" >&2
		return 1
	}
	GH_CALLS="$TEST_TMP/gh-calls.log"
	: >"$GH_CALLS"
}

teardown() {
	case "${TEST_TMP:-}" in
	*/cr-threadreply.*) rm -rf "$TEST_TMP" ;;
	esac
}

# Stub `gh`: records every invocation, answers `repo view` and the
# reviewThreads query from $1, and accepts an answer. It closes a thread unless
# GH_CLOSES=false.
_stub_gh() { # $1 = threads JSON array (the .nodes payload)
	local nodes="$1"
	printf '%s' "$nodes" >"$TEST_TMP/nodes.json"
	cat >"$TEST_TMP/bin/gh" <<-'STUB'
		#!/bin/bash
		printf '%s\n' "$*" >>"$GH_CALLS"
		case "$*" in
		*"repo view"*) printf 'o/r\n'; exit 0 ;;
		esac
		case "$*" in
		*addPullRequestReviewThreadReply*)
			printf '{"data":{"addPullRequestReviewThreadReply":{"comment":{"id":"C_1","url":"https://example/c/1"}}}}\n'
			exit 0
			;;
		*resolveReviewThread*)
			printf '{"data":{"resolveReviewThread":{"thread":{"isResolved":%s}}}}\n' "${GH_CLOSES:-true}"
			exit 0
			;;
		*reviewThreads*)
			nodes=$(cat "$NODES_FILE")
			printf '{"data":{"repository":{"pullRequest":{"reviewThreads":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":%s}}}}}\n' "$nodes"
			exit 0
			;;
		esac
		printf '{}\n'
	STUB
	chmod +x "$TEST_TMP/bin/gh"
	export GH_CALLS
	export NODES_FILE="$TEST_TMP/nodes.json"
}

# Args are forwarded through "$@", NOT interpolated into a `bash -c` string:
# a `--body "two words"` collapses under $* and the second word arrives as a
# stray argument.
_run_tr() { # remaining args passed to thread-reply.sh
	run env PATH="$TEST_TMP/bin:$PATH" GH_CALLS="$GH_CALLS" NODES_FILE="$TEST_TMP/nodes.json" \
		GH_CLOSES="${GH_CLOSES:-true}" \
		bash -c 'cd "$1" || exit 9; shift; exec "$@"' _ "$TEST_TMP" "$TR" "$@"
}

# One unaddressed thread (only CR has spoken) + one replied (a human answered).
_two_threads() {
	cat <<-'J'
		[
		 {"id":"T_un","isResolved":false,"isOutdated":false,"path":"a.sh","line":10,
		  "comments":{"nodes":[{"author":{"login":"coderabbitai"},"body":"first finding"}]}},
		 {"id":"T_rep","isResolved":false,"isOutdated":false,"path":"b.sh","line":20,
		  "comments":{"nodes":[{"author":{"login":"coderabbitai"},"body":"second finding"},
		                       {"author":{"login":"someone"},"body":"here is the disproof"}]}},
		 {"id":"T_done","isResolved":true,"isOutdated":false,"path":"c.sh","line":30,
		  "comments":{"nodes":[{"author":{"login":"coderabbitai"},"body":"already resolved"}]}}
		]
	J
}

@test "classifies unaddressed vs replied-awaiting-CR from SERVER state" {
	# The distinction the merge gate depends on. Read from the thread's own
	# comments — not a local log — so it survives a session reset and cannot
	# drift from the real PR.
	_stub_gh "$(_two_threads)"
	_run_tr 7 --json
	[ "$status" -eq 0 ]
	[ "$(printf '%s' "$output" | jq -r '.unaddressed')" = "1" ]
	[ "$(printf '%s' "$output" | jq -r '.replied_awaiting_cr')" = "1" ]
	# The RESOLVED thread is out of scope entirely — 3 nodes, 2 unresolved.
	[ "$(printf '%s' "$output" | jq -r '.unresolved')" = "2" ]
	[ "$(printf '%s' "$output" | jq -r '.threads[] | select(.id=="T_un") | .reply_state')" = "unaddressed" ]
	[ "$(printf '%s' "$output" | jq -r '.threads[] | select(.id=="T_rep") | .reply_state')" = "replied-awaiting-CR" ]
	[ "$(printf '%s' "$output" | jq -c '[.threads[] | {(.id): .answered}] | add')" = '{"T_un":false,"T_rep":true}' ]
}

@test "a STRANDED thread gets its own bucket, not 'unaddressed'" {
	# isResolved=false + isOutdated=true. Bucketed as `unaddressed`, it asked
	# for a REPLY, while the merge gate says a stranded thread needs closing,
	# via resolve-stranded.sh: the wrong remedy.
	_stub_gh '[{"id":"T_str","isResolved":false,"isOutdated":true,"path":"a.sh","line":1,
	            "comments":{"nodes":[{"author":{"login":"coderabbitai"},"body":"old finding"}]}}]'
	_run_tr 7 --json
	[ "$status" -eq 0 ]
	[ "$(printf '%s' "$output" | jq -r '.stranded')" = "1" ]
	[ "$(printf '%s' "$output" | jq -r '.unaddressed')" = "0" ]
	[ "$(printf '%s' "$output" | jq -r '.threads[0].reply_state')" = "stranded" ]
	[ "$(printf '%s' "$output" | jq -r '.threads[0].answered')" = "false" ]
	# ...and --count must not include it, since replying is not the remedy.
	_run_tr 7 --count
	[ "$status" -eq 0 ]
	[ "$output" = "0" ]
}

@test "--list names resolve-stranded.sh when a stranded thread exists" {
	# A bucket the operator cannot act on is as bad as no bucket. The list
	# must point at the right tool.
	_stub_gh '[{"id":"T_str","isResolved":false,"isOutdated":true,"path":"a.sh","line":1,
	            "comments":{"nodes":[{"author":{"login":"coderabbitai"},"body":"old finding"}]}}]'
	_run_tr 7 --list
	[ "$status" -eq 0 ]
	case "$output" in
	*"Check that the finding is fixed"*resolve-stranded.sh*) ;;
	*)
		echo "expected the stranded remedy to be named; got: $output"
		return 1
		;;
	esac
	# By a path that works from any directory.
	[ -x "$(grep -oE '/[^ ]*/resolve-stranded\.sh' <<<"$output")" ]
}

@test "--count reports UNADDRESSED only, not total unresolved" {
	# What still needs an answer. Total unresolved would count the threads that
	# have one.
	_stub_gh "$(_two_threads)"
	_run_tr 7 --count
	[ "$status" -eq 0 ]
	[ "$output" = "1" ]
}

# How often the stubbed gh was asked for $1.
_calls() { grep -c -- "$1" "$GH_CALLS" || true; }

@test "an answer closes its thread in the same call" {
	# CodeRabbit writes back but leaves a declined finding open, and approves
	# only once every thread is closed.
	_stub_gh "$(_two_threads)"
	_run_tr 7 --thread T_un --class false-positive --body "disproof here"
	[ "$status" -eq 0 ]
	assert_output_contains "replied to thread (false-positive): https://example/c/1"
	assert_output_contains "closed thread T_un"
	[ "$(_calls addPullRequestReviewThreadReply)" = "1" ]
	[ "$(_calls resolveReviewThread)" = "1" ]
}

@test "--keep-open answers and leaves the thread to CodeRabbit" {
	_stub_gh "$(_two_threads)"
	_run_tr 7 --thread T_un --class rejected-by-design --body "why it stays" --keep-open
	[ "$status" -eq 0 ]
	assert_output_contains "replied to thread (rejected-by-design)"
	assert_output_lacks "closed thread"
	[ "$(_calls addPullRequestReviewThreadReply)" = "1" ]
	[ "$(_calls resolveReviewThread)" = "0" ]
}

@test "--resolve closes an answered thread and one whose code is gone" {
	_stub_gh '[{"id":"T_rep","isResolved":false,"isOutdated":false,"path":"b.sh","line":2,
	            "comments":{"nodes":[{"author":{"login":"coderabbitai"},"body":"a finding"},
	                                 {"author":{"login":"someone"},"body":"the disproof"}]}},
	           {"id":"T_str","isResolved":false,"isOutdated":true,"path":"a.sh","line":1,
	            "comments":{"nodes":[{"author":{"login":"coderabbitai"},"body":"old finding"}]}}]'
	_run_tr 7 --thread T_rep --resolve
	[ "$status" -eq 0 ]
	assert_output_contains "closed thread T_rep"
	_run_tr 7 --thread T_str --resolve
	[ "$status" -eq 0 ]
	assert_output_contains "closed thread T_str"
	[ "$(_calls resolveReviewThread)" = "2" ]
	[ "$(_calls addPullRequestReviewThreadReply)" = "0" ]
}

@test "--resolve is refused for a finding nobody has answered" {
	# Closing it would hide it from the merge gate without a word.
	_stub_gh "$(_two_threads)"
	_run_tr 7 --thread T_un --resolve
	[ "$status" -eq 3 ]
	assert_output_contains "REFUSING to close a thread nobody has answered"
	[ "$(_calls resolveReviewThread)" = "0" ]
}

@test "--resolve takes no answer with it" {
	_stub_gh "$(_two_threads)"
	_run_tr 7 --thread T_rep --resolve --class false-positive --body "x"
	[ "$status" -ne 0 ]
	assert_output_contains "--resolve closes a thread as it is"
	[ "$(_calls graphql)" = "0" ]
}

@test "an answer whose thread stays open says so, and not to post it again" {
	GH_CLOSES=false
	_stub_gh "$(_two_threads)"
	_run_tr 7 --thread T_un --class false-positive --body "disproof here"
	[ "$status" -eq 2 ]
	assert_output_contains "thread T_un is still open"
	assert_output_contains "Its answer is posted, so do not post it again"
	assert_output_contains "7 --thread T_un --resolve"
}

@test "an id that is not an open CodeRabbit thread is refused before anything is posted" {
	# A mistyped id, a closed thread, and a person's own thread.
	_stub_gh '[{"id":"T_done","isResolved":true,"isOutdated":false,"path":"c.sh","line":3,
	            "comments":{"nodes":[{"author":{"login":"coderabbitai"},"body":"closed"}]}},
	           {"id":"T_person","isResolved":false,"isOutdated":false,"path":"d.sh","line":4,
	            "comments":{"nodes":[{"author":{"login":"someone"},"body":"a question"}]}}]'
	_run_tr 7 --thread T_none --class false-positive --body "x"
	[ "$status" -ne 0 ]
	assert_output_contains "T_none is not an open CodeRabbit thread on PR #7"
	_run_tr 7 --thread T_done --class false-positive --body "x"
	[ "$status" -ne 0 ]
	assert_output_contains "T_done is not an open CodeRabbit thread"
	_run_tr 7 --thread T_person --class false-positive --body "x"
	[ "$status" -ne 0 ]
	assert_output_contains "T_person is not an open CodeRabbit thread"
	[ "$(_calls 'addPullRequestReviewThreadReply\|resolveReviewThread')" = "0" ]
}

@test "the list says how serious each finding is, the worst first" {
	# Both of CodeRabbit's layouts. One without a severity is "unknown", never
	# taken for a small one.
	jq -n '[
	  {id: "T_minor", body: "<!-- fingerprint -->\n\n**<picture><img alt=\"Minor\" src=\"x\"></picture> Minor** · **Functional Correctness** · **Quick win**\n\n**Quote the path.**\n\nIt breaks on a space.\n\n<details>\n<summary>Proposed fix</summary>\n\n**Not the title**\n</details>"},
	  {id: "T_plain", body: "Something is off here."},
	  {id: "T_major", body: "_\u26a0\ufe0f Potential issue_ | _\ud83d\udfe0 Major_ | _Quick win_\n\n**Fail closed on a read error.**\n\nIt reads as clean."}
	 ] | map({id, isResolved: false, isOutdated: false, path: "a.sh", line: 1,
	          comments: {nodes: [{author: {login: "coderabbitai"}, body}]}})' >"$TEST_TMP/three.json"
	_stub_gh "$(cat "$TEST_TMP/three.json")"
	_run_tr 7 --json
	[ "$status" -eq 0 ]
	[ "$(printf '%s' "$output" | jq -r '[.threads[] | "\(.severity) \(.title)"] | join("|")')" = \
		"major Fail closed on a read error.|unknown Something is off here.|minor Quote the path." ]
	[ "$(printf '%s' "$output" | jq -r '.threads[2].text')" = "It breaks on a space." ]
	_run_tr 7
	[ "$status" -eq 0 ]
	assert_output_contains "[major] a.sh:1  Fail closed on a read error."
}

@test "what CodeRabbit wrote in a thread we closed is listed" {
	# It can object after the answer closed the thread, and the merge gate
	# passes over closed threads. One that CodeRabbit closed is settled.
	_stub_gh '[{"id":"T_obj","isResolved":true,"isOutdated":false,"path":"b.sh","line":2,
	            "resolvedBy":{"login":"someone"},
	            "comments":{"nodes":[{"author":{"login":"coderabbitai"},"body":"a finding"},
	                                 {"author":{"login":"someone"},"body":"the disproof"},
	                                 {"author":{"login":"coderabbitai"},"body":"That does not cover\nthe empty case."}]}},
	           {"id":"T_agreed","isResolved":true,"isOutdated":false,"path":"d.sh","line":4,
	            "resolvedBy":{"login":"coderabbitai[bot]"},
	            "comments":{"nodes":[{"author":{"login":"coderabbitai"},"body":"a finding"},
	                                 {"author":{"login":"someone"},"body":"fixed in abc"},
	                                 {"author":{"login":"coderabbitai"},"body":"Thanks."}]}},
	           {"id":"T_quiet","isResolved":true,"isOutdated":false,"path":"c.sh","line":3,
	            "comments":{"nodes":[{"author":{"login":"coderabbitai"},"body":"closed by itself"}]}}]'
	_run_tr 7 --json
	[ "$status" -eq 0 ]
	[ "$(printf '%s' "$output" | jq -r '.unresolved')" = "0" ]
	[ "$(printf '%s' "$output" | jq -c '.answers')" = \
		'[{"id":"T_obj","path":"b.sh","line":2,"text":"That does not cover the empty case."}]' ]
}

@test "verified-fixed is REFUSED when the path is not in the committed tree" {
	# The #2540 case made mechanical: a commit message claimed a fix that had
	# been lost from the working tree, and CR was right to keep flagging it.
	_stub_gh "$(_two_threads)"
	_run_tr 7 --thread T_un --class verified-fixed --path missing.txt --body "fixed in abc123"
	[ "$status" -eq 3 ]
	case "$output" in
	*REFUSING*) ;;
	*)
		echo "expected an explicit refusal; got: $output"
		return 1
		;;
	esac
	run grep -c 'addPullRequestReviewThreadReply' "$GH_CALLS"
	[ "$output" = "0" ] || {
		echo "a reply was posted despite the evidence gate failing"
		return 1
	}
}

@test "verified-fixed PASSES when the path IS committed" {
	# The counterpart: the gate must not reject a legitimate claim, or the
	# class becomes unusable and the operator routes around it.
	_stub_gh "$(_two_threads)"
	_run_tr 7 --thread T_un --class verified-fixed --path tracked.txt --body "fixed in abc123"
	[ "$status" -eq 0 ]
	run grep -c 'addPullRequestReviewThreadReply' "$GH_CALLS"
	[ "$output" -ge 1 ]
}

@test "verified-fixed without --path is refused before any network call" {
	_stub_gh "$(_two_threads)"
	_run_tr 7 --thread T_un --class verified-fixed --body "fixed"
	[ "$status" -ne 0 ]
	# The reason, not just a nonzero exit. This script's `cd` wrapper exits 9,
	# an absent lib exits 2, and a bash syntax error exits 2 as well — all of
	# which satisfy "nonzero and posted nothing" while proving nothing about
	# the evidence gate this test is named for.
	case "$output" in
	*"requires --path"*) ;;
	*)
		echo "refused, but not for the missing --path; got: $output"
		return 1
		;;
	esac
	run grep -c 'addPullRequestReviewThreadReply' "$GH_CALLS"
	[ "$output" = "0" ]
}

@test "class 'actionable' is refused — fix it, do not explain it" {
	# An actionable finding is closed by CHANGING THE CODE. Replying would let
	# a real defect leave with prose attached.
	_stub_gh "$(_two_threads)"
	_run_tr 7 --thread T_un --class actionable --body "acknowledged"
	[ "$status" -eq 2 ]
	case "$output" in
	*"fix it in the code instead"*) ;;
	*)
		echo "expected the refusal to ask for a fix in the code; got: $output"
		return 1
		;;
	esac
	run grep -c 'addPullRequestReviewThreadReply' "$GH_CALLS"
	[ "$output" = "0" ]
}

@test "an unknown class is refused rather than posted" {
	_stub_gh "$(_two_threads)"
	_run_tr 7 --thread T_un --class whatever --body "x"
	[ "$status" -ne 0 ]
	# Naming the four valid classes is the whole value of this refusal — a
	# bare nonzero exit leaves the operator guessing which word was wrong.
	case "$output" in
	*"--class must be one of"*) ;;
	*)
		echo "refused, but without naming the valid classes; got: $output"
		return 1
		;;
	esac
	run grep -c 'addPullRequestReviewThreadReply' "$GH_CALLS"
	[ "$output" = "0" ]
}

@test "--dry-run posts nothing" {
	_stub_gh "$(_two_threads)"
	_run_tr 7 --thread T_un --class false-positive --body "would say this" --dry-run
	[ "$status" -eq 0 ]
	case "$output" in
	*"dry-run"*) ;;
	*)
		echo "expected dry-run output; got: $output"
		return 1
		;;
	esac
	run grep -c 'addPullRequestReviewThreadReply' "$GH_CALLS"
	[ "$output" = "0" ]
}

@test "a GraphQL .errors payload FAILS CLOSED — never reads as zero threads" {
	# An error that reported 0 unaddressed would pass a PR whose findings were
	# never read.
	cat >"$TEST_TMP/bin/gh" <<-'STUB'
		#!/bin/bash
		case "$*" in
		*"repo view"*) printf 'o/r\n'; exit 0 ;;
		esac
		printf '{"errors":[{"message":"rate limited"}]}\n'
	STUB
	chmod +x "$TEST_TMP/bin/gh"
	run env PATH="$TEST_TMP/bin:$PATH" bash -c "cd '$TEST_TMP' && '$TR' 7 --count"
	[ "$status" -ne 0 ] || {
		echo "a GraphQL error reported success: $output"
		return 1
	}
	# Named, so a SILENT failure elsewhere (a missing lib, the cd wrapper, a
	# syntax error) cannot satisfy a test whose whole subject is that the
	# GraphQL error surfaced rather than being swallowed.
	case "$output" in
	*"graphql returned .errors"*) ;;
	*)
		echo "failed, but the GraphQL error was not the stated reason: $output"
		return 1
		;;
	esac
	case "$output" in
	*0*)
		# A bare "0" on stdout would be read as "nothing to do".
		[ "$(printf '%s' "$output" | tr -d '[:space:]')" != "0" ] || {
			echo "an error path printed a bare 0 count"
			return 1
		}
		;;
	esac
}

@test "a structurally EMPTY page is refused, not read as zero threads" {
	# `{}` passes the .errors check, and `$a + null` in jq is the IDENTITY
	# rather than an error — so the page merged cleanly, hasNextPage read as
	# null, pagination stopped, and page 1 returned []. `--count` then printed
	# 0: nothing to answer.
	cat >"$TEST_TMP/bin/gh" <<-'STUB'
		#!/bin/bash
		case "$*" in
		*"repo view"*) printf 'o/r\n'; exit 0 ;;
		esac
		printf '{}\n'
	STUB
	chmod +x "$TEST_TMP/bin/gh"
	run env PATH="$TEST_TMP/bin:$PATH" bash -c "cd '$TEST_TMP' && '$TR' 7 --count"
	[ "$status" -ne 0 ] || {
		echo "an empty GraphQL page reported success: $output"
		return 1
	}
	case "$output" in
	*"no .data.repository.pullRequest.reviewThreads.nodes ARRAY"*) ;;
	*)
		echo "failed, but not on the missing node list: $output"
		return 1
		;;
	esac
	[ "$(printf '%s' "$output" | tr -d '[:space:]')" != "0" ] || {
		echo "an empty page printed a bare 0 count"
		return 1
	}
}

@test "zero unresolved threads is a clean, quiet answer" {
	_stub_gh '[]'
	_run_tr 7 --count
	[ "$status" -eq 0 ]
	[ "$output" = "0" ]
}
