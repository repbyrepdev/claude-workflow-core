#!/bin/bash
set -uo pipefail
# event: SubagentStop
# auto-register: true
# enforcement: enforce
#
# (#2717) Records what the branch reviewer reported (_lib/branch-review.sh).
#
# It reads the reviewer's own words, not the session's account of them: the
# session that wrote the code never writes the record. Any other subagent is
# left alone.
#
# WHICH SUBAGENT. The one whose prompt carries the "(review ID)" of a review
# that `ship-pr-cycle start` asked for. Its report counts only when that prompt
# is all it was told: a reviewer that hears what the session believes tends to
# agree. So a fork's report, which starts from all of it, does not count either,
# nor does one whose prompt cannot be read.
#
# WHERE THE REPORT IS. In last_assistant_message, or, where the subagent
# hands its report back through a tool call, in that call's `message` in the
# subagent's transcript. The transcript is written with a delay, so a report
# that is not there yet is looked for again for a few seconds.
#
# A report that cannot be read goes back to the reviewer once, with the
# reason. If the second one cannot be read either, nothing is recorded, and
# the push gate keeps refusing. Why a report was not recorded is kept beside the
# request, where the gate finds it.
#
# Never exits non-zero: a broken recorder must not trap a subagent.

exec 3>&1 1>&2 # only the decision goes to stdout

command -v jq >/dev/null 2>&1 || {
	echo "branch-review-record: jq is not installed, so no review can be recorded."
	exit 0
}

shopt -s nullglob
requests=("${HOME:-/nonexistent}"/.claude/branch-review/*/*/request.json)
[ "${#requests[@]}" -gt 0 ] || exit 0

input=$(cat)
field() { jq -r --arg k "$1" '.[$k] // empty | tostring' <<<"$input" 2>/dev/null; }

[ "$(field hook_event_name)" = "SubagentStop" ] || exit 0
agent_type=$(field agent_type)
agent_id=$(field agent_id)
transcript=$(field agent_transcript_path)
[ "${transcript#\~/}" = "$transcript" ] || transcript="$HOME/${transcript#\~/}"
last=$(field last_assistant_message)

# What the subagent was told: the first message in its transcript. What it
# reads later arrives as tool results, which are not text blocks. A fork's
# transcript starts with the session's own messages.
prompt=""
if [ "$agent_type" != "fork" ] && [ -n "$transcript" ]; then
	for _ in 1 2 3 4 5 6 7 8 9 10; do
		prompt=$(head -n 40 "$transcript" 2>/dev/null | jq -nrR '
			first(inputs | fromjson? | select(.type == "user") | .message.content
				| if type == "string" then . else map(.text? // empty) | join("\n") end)
		' 2>/dev/null)
		[ -z "$prompt" ] || break
		sleep 0.5
	done
fi

# The request is read once, here. A `start` that runs meanwhile puts another one
# in its place, for a commit that this reviewer was not given.
dir="" id="" asked=""
for request in "${requests[@]}"; do
	asked=$(cat "$request" 2>/dev/null)
	id=$(jq -r '.id // empty' <<<"$asked" 2>/dev/null)
	[ -n "$id" ] || continue
	case "${prompt:-$last}" in
	*"(review $id)"*) [ -z "$prompt" ] || dir=${request%/*} ;;
	*"BRANCH-REVIEW $id"*) [ -n "$prompt" ] || dir=${request%/*} ;;
	esac
	[ -z "$dir" ] || break
done
[ -n "$dir" ] || exit 0

not_recorded() {
	echo "branch-review-record: the report of review $id was not recorded: $1"
	printf '%s\n' "$1" >"$dir/not-recorded"
}
if [ "$agent_type" = "fork" ]; then
	not_recorded "it is from a fork, which knows all that the session knows"
	exit 0
fi
if [ -z "$prompt" ]; then
	not_recorded "the transcript of its reviewer could not be read, so nobody knows what it was told"
	exit 0
fi
if [ "$prompt" != "$(jq -r '.prompt // empty' <<<"$asked")" ]; then
	not_recorded "its reviewer was told more than the prompt that start printed"
	exit 0
fi

# The last text of the reviewer that holds the report's first line.
find_report() {
	case "$last" in
	*"BRANCH-REVIEW $id"*)
		printf '%s\n' "$last"
		return 0
		;;
	esac
	[ -n "$transcript" ] && [ -r "$transcript" ] || return 1
	tail -n 60 "$transcript" | jq -nrR --arg id "$id" '
		[inputs | fromjson? | select(.type == "assistant") | .message.content[]?
			| (select(.type == "text") | .text), (select(.type == "tool_use") | .input.message? // empty)
			| strings | select(contains("BRANCH-REVIEW " + $id))] | last // empty
	' 2>/dev/null | grep . || return 1
}

# The report this reviewer sent and was asked to send again. While it is still
# the last one in the transcript, the new one is not there yet.
rejected="$dir/rejected.${agent_id//[!A-Za-z0-9_-]/_}"
report=""
for _ in 1 2 3 4 5 6 7 8 9 10; do
	report=$(find_report) && [ "$report" != "$(cat "$rejected" 2>/dev/null)" ] && break
	sleep 0.5
done

# One finding per line. A line that follows one belongs to it, so a claim that
# was wrapped keeps its end. The count must match, or a line was not read: a
# finding below the count is counted too.
# Prints {"found": [...]}, or {"why": "..."} for a report that cannot be read.
parsed=$(jq -cRs --arg id "$id" '
	def bare: gsub("^[\\s>*-]+|\\s+$"; "");
	"^[\\s>*-]*(?:[0-9]+[.)]\\s+)?[\\s>*-]*`?(?<path>[^`:]+):(?<line>[0-9]+)(-[0-9]+)?`?\\**\\s*[-\\x{2013}\\x{2014}:]*\\s*\\**\\[(?<level>BLOCKER|NOTE)\\]\\**:?\\s*(?<text>\\S.*)$" as $finding
	| split("\n")
	| (map(contains("BRANCH-REVIEW " + $id)) | rindex(true)) as $at
	| if $at == null then {why: "its first line, \"BRANCH-REVIEW \($id)\", is missing"} else
		reduce .[$at + 1:][] as $l ({found: [], count: null};
			if ($l | test($finding)) then .found += [$l | capture($finding)]
			elif .count != null then .
			elif ($l | test("^\\W*FINDINGS:\\W*[0-9]+")) then .count = ($l | capture("FINDINGS:\\W*(?<n>[0-9]+)").n | tonumber)
			elif (.found | length) > 0 and ($l | test("\\S")) then .found[-1].text += " " + ($l | bare)
			else . end)
		| (.found | length) as $n
		| if .count == null then {why: "it does not end with a line \"FINDINGS: <number>\""}
			elif .count != $n then {why: "it says FINDINGS: \(.count), and \($n) of its lines have the form of a finding"}
			else {found: (.found | map({level: (.level | ascii_downcase), path: (.path | bare | sub("^(\\./)+"; "")), line: (.line | tonumber), text: (.text | bare)}))} end
	end
' <<<"$report" 2>/dev/null) || parsed='{"why": "it could not be read"}'
why=$(jq -r '.why // empty' <<<"$parsed")

if [ -n "$why" ]; then
	# Once only, or a reviewer that cannot do it would never end.
	if [ -e "$rejected" ] || ! printf '%s\n' "$report" >"$rejected"; then
		not_recorded "$why"
	else
		echo "branch-review-record: the report of review $id was not recorded: $why. Asked for it again."
		jq -nc --arg why "$why" --arg id "$id" '{"decision": "block", "reason":
			("Your review report could not be recorded: " + $why + ". Send the whole report again as your final message, in exactly this form, one line per finding:\n\n"
			+ "BRANCH-REVIEW " + $id + "\npath/to/file:LINE - [BLOCKER] What is wrong, and the case that shows it.\npath/to/file:LINE - [NOTE] What is wrong.\nFINDINGS: 2")}' >&3
	fi
	exit 0
fi

patch="$dir/request.$id.patch"
if [ ! -e "$patch" ]; then
	echo "branch-review-record: review $id has been asked for again meanwhile, so its report is not recorded."
	exit 0
fi

# The record goes in before seen.patch. If the second move fails, the check
# finds no seen.patch, or one without the new lines, and refuses. The other
# way round it could pass a branch whose findings were lost.
earlier='{"reviews": [], "findings": []}'
[ ! -e "$dir/record.json" ] || earlier=$(cat "$dir/record.json")
if jq -n --argjson earlier "$earlier" --argjson parsed "$parsed" --argjson r "$asked" \
	--arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg agent "$agent_id" --arg type "$agent_type" '
	([$earlier.findings[].n] | max // 0) as $last
	| {branch: $r.branch, base: $r.base, head: $r.head, room: $r.room,
		reviews: ($earlier.reviews + [{id: $r.id, at: $at, base: $r.base, head: $r.head, agent_id: $agent, agent_type: $type}]),
		findings: ($earlier.findings + [$parsed.found | to_entries[] | {n: ($last + .key + 1)} + .value + {state: "open", evidence: null, review: $r.id}])}
' >"$dir/record.json.tmp" &&
	mv -f "$dir/record.json.tmp" "$dir/record.json" &&
	mv -f "$patch" "$dir/seen.patch"; then
	[ "$(jq -r .id "$dir/request.json" 2>/dev/null)" != "$id" ] || rm -f "$dir/request.json"
	rm -f "$dir/not-recorded" "$dir"/rejected.*
	echo "branch-review-record: review $id recorded: $(jq -r '"blockers: \([.found[] | select(.level == "blocker")] | length), notes: \([.found[] | select(.level == "note")] | length)"' <<<"$parsed")"
else
	rm -f "$dir/record.json.tmp"
	not_recorded "writing it in $dir failed"
fi
exit 0
