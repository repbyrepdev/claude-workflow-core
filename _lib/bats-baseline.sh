#!/bin/bash
# set-u: opt-out — sourced library; inherits the caller's set -u/-e options.
# (#2645 item 4) When the weekly baseline vouches for a file's content.
#
# The baseline runs the whole suite twice, under bash 3.2 (/bin/bash, what
# stock macOS runs) and under a modern bash, through scripts/test.sh --shell,
# and every row of bats-run.jsonl records the bash it ran under (shell,
# shell_major). The two runs prove different things (AGENTS.md: "Neither run
# implies the other"), so the baseline vouches for a file only when BOTH did:
# a bash-5 pass must not mask a 3.2 failure, nor the reverse.
#
# bats_baseline_blesses <log> <path> <sha256> <cutoff-epoch>
#   rc 0 when, among the baseline rows newer than the cutoff that tested
#   <path> at <sha256>, the LATEST one run under a bash older than 4 passed
#   AND the latest one run under bash 4+ passed. A row with no recorded
#   shell (written before #2645) counts for neither. rc 1 otherwise, and
#   when the log is missing or unreadable.
bats_baseline_blesses() {
	local log="${1:-}" path="${2:-}" hash="${3:-}" cutoff="${4:-0}"
	[ -n "$log" ] && [ -r "$log" ] && [ -n "$path" ] && [ -n "$hash" ] || return 1
	jq -R -n -e --arg p "$path" --arg h "$hash" --argjson cutoff "$cutoff" '
		[inputs | fromjson? | select(type == "object")
			| select((.baseline // false) == true)
			| select((.tested_files // []) | any(.path == $p and .hash == $h))
			| ((.ts // "") | fromdateiso8601? // 0) as $ts
			| select($ts > $cutoff)
			| select((.shell_major | type) == "number")
			| {ts: $ts, pass: (.status == "pass"), cls: (if .shell_major < 4 then "old" else "new" end)}]
		| group_by(.cls) | map(max_by(.ts)) as $latest
		| ["old", "new"] | all(. as $c | $latest | any(.cls == $c and .pass))
	' "$log" >/dev/null 2>&1
}
