#!/bin/bash
# set-u: opt-out — sourced library; inherits the caller's set -u/-e options.
# (#2725) gh's answer, without what gh says beside it.
#
# gh writes more than errors to its error stream: since 2.108 a hint of eight
# lines whenever it shows an open pull request. A script that reads that stream
# together with the answer, `x=$(gh ... 2>&1)`, takes the hint for data.
#
# gh_read ARG...
#   Runs `gh ARG...` and prints its answer. What gh wrote to its error stream
#   is passed on only when gh failed. Returns gh's exit code.
#
# For an answer that a script uses. Where the output is only shown to a person,
# as after `gh issue close`, `2>&1` is right.

gh_read() {
	local said="" rc=0
	{ said=$(gh "$@" 2>&1 >&3 3>&-); } 3>&1 || rc=$?
	[ "$rc" -eq 0 ] || [ -z "$said" ] || printf '%s\n' "$said" >&2
	return "$rc"
}
