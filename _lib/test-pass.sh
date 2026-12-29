#!/bin/bash
# set-u: opt-out — sourced library; inherits the caller's set -u/-e options.
# (#2720) When the tests of a script have passed. The commit gate
# (pre-commit-hooks/bats-gate.sh) and the push gate
# (hooks/pre-push-pipeline-gate.sh) both ask here, so that the one does not
# refuse, or test again, what the other accepts.
#
# scripts/test.sh logs a row for each suite it runs. A pass counts when
#   - the script and the suite have the same content as in that run. A row
#     that does not say what the suite was counts for nothing;
#   - it is less than a day old: the content says nothing of how far everything
#     around the script has moved. Or it is from the weekly baseline and less
#     than a week old, and the suite passed there under bash 3.2 and under a
#     modern bash. Neither run implies the other (#2645);
#   - no suite failed in its last run at this content, under any bash. An
#     earlier pass, or another suite's, does not outweigh that.
# A suite that is not in the commit counts for nothing.
# For a suite itself its own runs count, and there the scripts that it covers
# have the content of the commit too (#2726).
#
# test_pass_check <log> <rev> <path>
#   Whether the tests of the script <path>, or the suite <path>, have passed at
#   its content in <rev>:
#   a commit of the current repository, or "" for the index. rc 0 when they
#   have. rc 1 when not, with a line "<suite><tab><major version of bash>" for
#   every suite whose last run failed. rc 2 when that cannot be told, with the
#   reason on stderr.
# test_pass_suites_missing <log> <rev> <path>
#   (#2743) The suites that name the script <path> on their first "# covers:"
#   line in <rev> and hold no pass at its content there, one per line. A pass
#   counts by the rules above. A suite that failed last is test_pass_check's to
#   say. Nothing for a suite. rc 0 when that could be told, rc 2 when not, with
#   the reason on stderr.
# test_pass_command <suite> [<major version of bash>]
#   The command that runs the suite, for a message.
# test_pass_not_needed <rev> <path> [<base>]
#   rc 0 when a script says that it needs no tests: "# bats-required: 0". Or
#   when its code is the same in the commit <base>, so that only comments or the
#   layout have changed. The header lines of a hook are code, and so is every
#   line of a suite.

# shellcheck source=semantic-hash.sh
[ ! -r "${BASH_SOURCE[0]%/*}/semantic-hash.sh" ] || . "${BASH_SOURCE[0]%/*}/semantic-hash.sh"

# The rows about $path at the content $hash: of the suites that ran the script,
# or of the suite itself.
_TEST_PASS_ROWS='[inputs | fromjson? | select(type == "object")
	| select((.file == $path and .file_hash == $hash)
		or ($path | endswith(".bats") | not)
			and (try (.tested_files | any(.path == $path and .hash == $hash)) catch false))]'

# Whether the runs of one suite hold a pass that still counts: one less than a
# day old, or the weekly baseline's pair, under bash 3.2 and under a modern bash.
_TEST_PASS_COUNTS='def counts: any(.[]; .pass and .at > now - 86400)
	or (map(select(.pass and .baseline and .at > now - 604800 and (.bash | type) == "number"))
		| any(.[]; .bash < 4) and any(.[]; .bash >= 4));'

# The runs that count for <path> at its content in <rev>, as one JSON array of
# {suite, bash, pass, baseline, at}: of the suites that <rev> has, with the
# content that they ran with. rc 1 without a log, rc 2 when that cannot be told.
_test_pass_runs() {
	local log="$1" rev="$2" path="$3" hash="" names="" name="" own="" current="{}"
	# The log holds semantic hashes. Another kind would match none of its rows.
	if [ "$(type -t compute_semantic_hash_blob)" != "function" ]; then
		echo "_lib/semantic-hash.sh did not load, so no test pass can be looked up. Fix the plugin install." >&2
		return 2
	fi
	hash=$(compute_semantic_hash_blob "$rev:$path") || return 2
	[ -e "$log" ] || return 1
	names=$(jq -nRr --arg path "$path" --arg hash "$hash" "$_TEST_PASS_ROWS"'
		| [.[] | .file, (select(.file == $path) | .tested_files[]? | objects | .path) | strings] | unique[]
	' "$log") || {
		# Said here: not every jq says why it could not read a file.
		echo "the test log $log could not be read." >&2
		return 2
	}
	while IFS= read -r name; do
		git cat-file blob "$rev:$name" >/dev/null 2>&1 || continue
		own=$(compute_semantic_hash_blob "$rev:$name") || return 2
		current=$(jq -c --arg name "$name" --arg own "$own" '. + {($name): $own}' <<<"$current") || return 2
	done <<<"$names"
	jq -nRc --arg path "$path" --arg hash "$hash" --argjson current "$current" "$_TEST_PASS_ROWS"'
		| [.[]
			| select(.file | strings | $current[.])
			| select(.file_hash == $current[.file])
			| select(.file != $path
				or all(.tested_files[]? | objects; .hash == ($current[.path | tostring] // .hash)))
			| {suite: .file, bash: .shell_major, pass: (.status == "pass"), baseline: (.baseline == true),
				at: ((.ts | fromdateiso8601?) // 0)}]
	' "$log" || {
		echo "the test log $log could not be read." >&2
		return 2
	}
}

test_pass_check() {
	local runs="" answer="" rc=0
	runs=$(_test_pass_runs "$1" "$2" "$3") || rc=$?
	[ "$rc" -eq 0 ] || return "$rc"
	answer=$(jq -r "$_TEST_PASS_COUNTS"'
		# A row that names no version of bash ran under the current one.
		[group_by([.suite, .bash // 5])[] | max_by(.at) | select(.pass | not)] as $failed
		| if $failed != [] then $failed[] | "\(.suite)\t\(.bash // 5)"
		  elif any(group_by(.suite)[]; counts) then "passed" else empty end
	' <<<"$runs") || return 2
	[ "$answer" != "passed" ] || return 0
	[ -z "$answer" ] || printf '%s\n' "$answer"
	return 1
}

# The suites whose first "# covers:" line names <path>, in the commit <rev> or,
# for "", in the index, one per line. The first line only, as for every other
# reader of it. rc 2 when git could not read them.
_test_pass_covering() {
	local rev="$1" path="$2" lines="" rc=0
	# git grep ends with 1 when no suite has such a line, which is an answer. The
	# suites are looked for from the top of the work tree, wherever this runs.
	lines=$(
		set -o pipefail
		if [ -n "$rev" ]; then
			git grep --full-name --no-line-number --no-column --no-color -zE '^#[[:space:]]*covers:' "$rev" -- ':(top).claude/tests/*.bats'
		else
			git grep --full-name --no-line-number --no-column --no-color --cached -zE '^#[[:space:]]*covers:' -- ':(top).claude/tests/*.bats'
		fi | tr '\0' '\t'
	) || rc=$?
	if [ "$rc" -gt 1 ]; then
		echo "git could not read the suites' covers lines in ${rev:-the index}." >&2
		return 2
	fi
	awk -v script="$path" -v rev="$rev" '
		{
			cut = index($0, "\t")
			if (cut == 0) next
			suite = substr($0, 1, cut - 1)
			if (rev != "") sub(/^[^:]*:/, "", suite)
			if (seen[suite]++) next
			line = substr($0, cut + 1)
			sub(/^#[[:space:]]*covers:/, "", line)
			n = split(line, covered, /[[:space:]]+/)
			for (i = 1; i <= n; i++) if (covered[i] == script) { print suite; break }
		}' <<<"$lines"
}

test_pass_suites_missing() {
	local log="$1" rev="$2" path="$3" covering="" runs="" rc=0
	[ "${path%.bats}" = "$path" ] || return 0
	covering=$(_test_pass_covering "$rev" "$path") || return 2
	[ -n "$covering" ] || return 0
	runs=$(_test_pass_runs "$log" "$rev" "$path") || rc=$?
	case "$rc" in
	0) ;;
	1) runs="[]" ;; # without a log no suite has run
	*) return 2 ;;
	esac
	jq -r --arg covering "$covering" "$_TEST_PASS_COUNTS"'
		($covering | split("\n") | map(select(. != "")))
			- [group_by(.suite)[] | select(counts) | .[0].suite] | .[]
	' <<<"$runs" || return 2
}

test_pass_command() {
	echo "scripts/test.sh $([ "${2:-}" != 3 ] || echo "--shell /bin/bash ")$1"
}

test_pass_not_needed() {
	local now="" before=""
	# In a suite that line belongs to a script which the suite writes.
	if [ "${2%.bats}" = "$2" ] &&
		grep -qE '^#[[:space:]]*bats-required:[[:space:]]*0\b' < <(git show "$1:$2" 2>/dev/null); then
		return 0
	fi
	[ -n "${3:-}" ] && now=$(compute_semantic_hash_blob "$1:$2" 2>/dev/null) &&
		before=$(compute_semantic_hash_blob "$3:$2" 2>/dev/null) && [ "$now" = "$before" ]
}
