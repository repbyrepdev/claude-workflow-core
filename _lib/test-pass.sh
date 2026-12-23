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

test_pass_check() {
	local log="$1" rev="$2" path="$3" hash="" names="" name="" own="" current="{}" answer=""
	# The log holds semantic hashes. Another kind would match none of its rows.
	if [ "$(type -t compute_semantic_hash_blob)" != "function" ]; then
		echo "_lib/semantic-hash.sh did not load, so no test pass can be looked up. Fix the plugin install." >&2
		return 2
	fi
	hash=$(compute_semantic_hash_blob "$rev:$path") || return 2
	[ -e "$log" ] || return 1
	names=$(jq -nRr --arg path "$path" --arg hash "$hash" "$_TEST_PASS_ROWS"'
		| [.[] | .file, (select(.file == $path) | .tested_files[]? | objects | .path) | strings] | unique[]
	' "$log") || return 2
	while IFS= read -r name; do
		git cat-file blob "$rev:$name" >/dev/null 2>&1 || continue
		own=$(compute_semantic_hash_blob "$rev:$name") || return 2
		current=$(jq -c --arg name "$name" --arg own "$own" '. + {($name): $own}' <<<"$current") || return 2
	done <<<"$names"
	answer=$(jq -nRr --arg path "$path" --arg hash "$hash" --argjson current "$current" "$_TEST_PASS_ROWS"'
		| [.[]
			| select(.file | strings | $current[.])
			| select(.file_hash == $current[.file])
			| select(.file != $path
				or all(.tested_files[]? | objects; .hash == ($current[.path | tostring] // .hash)))
			| {suite: .file, bash: .shell_major, pass: (.status == "pass"), baseline: (.baseline == true),
				at: ((.ts | fromdateiso8601?) // 0)}] as $runs
		# A row that names no version of bash ran under the current one.
		| [$runs | group_by([.suite, .bash // 5])[] | max_by(.at) | select(.pass | not)] as $failed
		| [$runs[] | select(.pass)] as $passed
		| if $failed != [] then $failed[] | "\(.suite)\t\(.bash // 5)"
		  elif any($passed[]; .at > now - 86400)
			or any($passed | map(select(.baseline and .at > now - 604800 and (.bash | type) == "number"))
				| group_by(.suite)[]; any(.[]; .bash < 4) and any(.[]; .bash >= 4))
		  then "passed" else empty end
	' "$log") || return 2
	[ "$answer" != "passed" ] || return 0
	[ -z "$answer" ] || printf '%s\n' "$answer"
	return 1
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
