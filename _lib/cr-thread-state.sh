#!/bin/bash
set -u
# NB: sourced lib → `set -u` (nounset) ONLY, intentionally NOT `set -euo
# pipefail`: sourcing scripts define their own option discipline.
#
# auto-register: false
# (#2548) What a CodeRabbit thread, comment or review says, read one way
# everywhere. First among the questions here: has anyone answered this thread?
#
# Three readers, and they must never disagree:
#
#   hooks/_pr-cr-findings.sh       the MERGE GATE: does the thread block?
#   scripts/cr/thread-reply.sh     lists the open threads, answers and closes them
#   scripts/cr/pr-review.sh        says what is left to do (#2718)
#
# Written more than once, they drift, and the failure is silent: the list says
# everything is answered while the gate still blocks, or, worse, the gate
# passes a thread nobody was asked to address.
#
# THE RULE: a thread is `replied-awaiting-CR` when the LAST comment on it is
# from someone other than CodeRabbit. Otherwise it is `unaddressed`.
#
# POSITIONAL, not "any human comment exists" — that earlier form LATCHED OPEN.
# Verified against the real fragment: the sequence
#
#     coderabbitai: "bug here"
#     me:           "fixed in abc123"
#     coderabbitai: "No — still broken, the fix is not present"
#
# read as ANSWERED, so the merge gate stopped counting a thread on which CR had
# explicitly REJECTED the evidence. A reply permanently silenced the thread no
# matter what CR said next. Reading the last comment instead means CR's
# rebuttal puts the thread straight back into `unaddressed`. A CLOSED thread is
# past this rule, so thread-reply.sh lists CodeRabbit's answers in those
# separately (#2718).
#
# Read server-side, from the thread's own comments — never from a local log.
# Server state survives a session reset and cannot drift from the real PR.
#
# Every reader needs the predicate inside a larger jq program, so it is
# exported as a jq FRAGMENT rather than a function: one string, interpolated
# wherever it is needed, impossible to paraphrase differently.

# jq SOURCE TEXT, not a value — the `_JQ` suffix says so, because a name
# ending in COUNT reads like a number and invites `[ "$X" -gt 0 ]`, which
# would silently compare a string of jq code against an integer.
#
# Given a thread node as input, it emits 1 when the thread has been answered
# and 0 otherwise. Answered means BOTH:
#   - more than one comment exists (comment 0 is the finding itself, so a
#     lone opening comment is never an answer to itself), AND
#   - the LAST comment is not CodeRabbit's, AND
#   - that comment has a readable author.
#
# An EMPTY or missing author login counts as NOT answered. A deleted or ghost
# account previously read as a human reply and silenced the thread — an
# unidentifiable commenter is not evidence that anyone addressed the finding,
# and this predicate gates a merge, so the unknown case fails closed.
#
# The bot match is ANCHORED (^coderabbit(ai)?(\[bot\])?$). As a substring it
# also matched any human login containing "coderabbit", whose replies would
# then never count and whose thread would block forever with no diagnosable
# cause.
#
# The name says COUNT because callers compare it numerically and because it
# is the same shape the earlier counting form had; it is now 0-or-1.
#
# SC2089/SC2090 are suppressed deliberately: this variable holds jq SOURCE
# TEXT that is interpolated into a larger jq program, not a command line. The
# quotes inside are MEANT to reach jq literally — precisely the behaviour
# those checks warn about. Their suggested fix, an array, cannot be spliced
# into a jq expression at all.
# shellcheck disable=SC2089,SC2090
CR_THREAD_HUMAN_REPLY_COUNT_JQ='(((.comments.nodes // []) | length) as $n | if $n < 2 then 0 else (((.comments.nodes // []) | last | .author.login) // "") as $who | if ($who == "") then 0 elif ($who | test("^coderabbit(ai)?(\\[bot\\])?$"; "i")) then 0 else 1 end end)'

# The OTHER half of the same agreement: which threads are even in scope.
#
# The reply PREDICATE above was shared from the start; the POPULATION was
# not, and the two consumers had already drifted — the stage matched the
# ANCHORED form while the gate matched the substring `test("coderabbit"; "i")`
# in three separate places. So a human login merely CONTAINING "coderabbit"
# ("coderabbit-fan") opened a thread that the gate counted as a CR finding and
# the stage did not, which is the stage-vs-gate disagreement this file exists
# to make impossible. Copying the anchored pattern into the second file would
# have fixed today's drift and left tomorrow's in place.
#
# Given a thread node as input, emits true when comment 0 — the finding
# itself — is CodeRabbit's.
#
# Anchored for the same reason as the bot match above, and a missing or empty
# login is NOT CodeRabbit: an unidentifiable author is a human thread, which
# fails toward asking a person rather than toward silently dropping it from
# both the stage's work-list and the gate's block-list.
# shellcheck disable=SC2089,SC2090
CR_THREAD_IS_CR_AUTHORED_JQ='((((.comments.nodes // [])[0].author.login) // "") | test("^coderabbit(ai)?(\\[bot\\])?$"; "i"))'

# jq definitions (#2718), for the start of a program:
#
#   cr_login    is this login CodeRabbit's? The same anchored test as above
#   cr_lines    the text of a comment as a list of lines: no HTML comments, no
#               folded sections, no picture or layout tags, no blank lines
#   cr_finding  {severity, title, text} of a comment that opens a thread
#   cr_withheld {commit, reason} of a comment in which CodeRabbit says why it
#               holds back its approval of a commit, and nothing of any other
#               (#2725). Open threads are not taken for a reason: every reader
#               lists those, and closing them brings the approval. What it says
#               about asking for the approval is left out, because the reason
#               stands whoever asks.
#
# The first line of a finding names its severity ("**<picture>...</picture>
# Minor** · **Functional Correctness** · **Quick win**", earlier
# "_⚠️ Potential issue_ | _🟠 Major_"), and the next bold line is its title. A
# comment without a severity word says "unknown", never a guess, so that a
# reader treats it as one that may matter. Its first line is text like the rest.
#
# Plain splitting, because a lazy regex over a body of several KB can end in
# "match-stack limit over".
# shellcheck disable=SC2089,SC2090
CR_DEFS_JQ='
def cr_login: (. // "") | test("^coderabbit(ai)?(\\[bot\\])?$"; "i");
def cr_cut($from; $to): split($from) | (.[0] // "") + ([.[1:][] | split($to)[1:] | join($to)] | join(""));
def cr_lines: (. // "") | gsub("\r"; "") | cr_cut("<!--"; "-->") | cr_cut("<details"; "</details>")
	| gsub("</?(picture|source|img|summary|details|strong|em|sup|sub|dl|dd|dt|br|p|a|b|i)\\b[^>\n]*>"; "")
	| split("\n") | map(gsub("^[ \t]+|[ \t]+$"; "")) | map(select(. != ""));
def cr_finding: cr_lines as $l
	| ([($l[0] // "") | capture("(?<![a-z])(?<s>critical|major|minor|trivial|nitpick|info)(?![a-z])"; "i").s | ascii_downcase][0] // "unknown") as $severity
	| (if $severity == "unknown" then 0 else 1 end) as $from
	| ([$l | to_entries[] | select(.key >= $from) | {key} + (.value | capture("^\\*\\*(?<title>.+?)\\*\\*[ \t]*(?<rest>.*)$"))][0]
	   // {key: $from, title: ($l[$from] // $l[0] // ""), rest: ""}) as $t
	| {severity: $severity, title: ($t.title | .[0:160]),
	   text: ($l[$from:$t.key] + [$t.rest] + $l[$t.key + 1:] | map(select(. != "")) | join("\n") | .[0:900])};
def cr_withheld: (.body // "") | split("<!-- approval_notice_start -->")[1] // "" | split("<!-- approval_notice_end -->")[0] // ""
	| gsub("[^.\n]*@coderabbitai[^.\n]*[.]?"; "") | cr_lines
	| select(.[0] // "" | test("approval withheld"; "i"))
	| {commit: (map(capture("^Commit: `(?<sha>[0-9a-f]{7,40})`").sha)[0] // ""),
	   reason: (.[1:] | map(select(startswith("Commit: ") | not)) | join("\n") | .[0:900] | if . == "" then "It gives no reason." else . end)}
	| select(.reason | test("review threads? (is|are) still open") | not);
'

# Each reviewer's latest decision, from one array of GitHub's review records.
# COMMENTED is no decision: CodeRabbit posts one with every batch of thread
# replies, and GitHub passes over them the same way.
# shellcheck disable=SC2089,SC2090
PR_LATEST_DECISIONS_JQ='([.[] | select(.state == "APPROVED" or .state == "CHANGES_REQUESTED" or .state == "DISMISSED")] | group_by(.user.login) | map(sort_by(.submitted_at) | last))'

# No ready-made booleans beside these (CR_THREAD_IS_REPLIED and the like): the
# callers make their own comparison, so such names would be dead surface.
# shellcheck disable=SC2090
export CR_DEFS_JQ
# shellcheck disable=SC2090
export PR_LATEST_DECISIONS_JQ
# shellcheck disable=SC2090
export CR_THREAD_HUMAN_REPLY_COUNT_JQ
# shellcheck disable=SC2090
export CR_THREAD_IS_CR_AUTHORED_JQ
