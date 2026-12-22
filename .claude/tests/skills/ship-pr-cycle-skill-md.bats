#!/usr/bin/env bats
# covers: skills/ship-pr-cycle/SKILL.md
#
# (#2717) The skill's text against the code it describes. An instruction that
# names a command, a file or a limit that is no longer so is worse than none.

load ../assert

setup() {
	PLUGIN=$(cd "$BATS_TEST_DIRNAME/../../.." && pwd)
	SKILL_MD="$PLUGIN/skills/ship-pr-cycle/SKILL.md"
	[ -f "$SKILL_MD" ]
}

@test "the frontmatter parses, and its description has the trigger phrases" {
	local front
	front=$(awk '/^---$/ { n++; next } n == 1' "$SKILL_MD")
	[ "$(yq -r .name <<<"$front")" = "ship-pr-cycle" ]
	# These phrases route a request to the skill.
	run yq -r .description <<<"$front"
	[ "$status" -eq 0 ]
	assert_output_contains '"ship"'
	assert_output_contains '"advance the cycle"'
	assert_output_contains '"ship this PR"'
	assert_output_contains "\"what's next on the pipeline\""
	assert_output_contains 'after `git commit`'
}

@test "every run.sh command it names is one that run.sh has" {
	local usage words
	usage=$(bash "$PLUGIN/skills/ship-pr-cycle/run.sh" --help)
	words=$(grep -oE 'run\.sh (pr )?[a-z]+' "$SKILL_MD" | sed 's/^run\.sh //' | sort -u)
	[ "$(wc -l <<<"$words")" -ge 5 ]
	while IFS= read -r word; do
		grep -qE "^  $word( |\$)" <<<"$usage" || {
			echo "SKILL.md names 'run.sh $word', which run.sh does not have"
			return 1
		}
	done <<<"$words"
}

@test "every file and skill it names is there" {
	local path name
	while IFS= read -r path; do
		[ -e "$PLUGIN/$path" ] || {
			echo "SKILL.md names $path, which is not there"
			return 1
		}
	done < <(grep -oE '`(hooks|scripts|_lib)/[^` ]+`' "$SKILL_MD" | tr -d '`' | sort -u)
	for name in git-commit github-pr-creation github-pr-merge; do
		grep -q "\`$name\`" "$SKILL_MD"
		[ -f "$PLUGIN/skills/$name/SKILL.md" ]
	done
}

@test "the room it gives a branch is the room the gate gives" {
	# shellcheck source=../../../_lib/branch-review.sh
	source "$PLUGIN/_lib/branch-review.sh"
	[ "$BRANCH_REVIEW_FREE_LINES" -eq 100 ]
	[ "$BRANCH_REVIEW_FREE_PERCENT" -eq 25 ]
	run tr -s ' \n' ' ' <"$SKILL_MD"
	[ "$status" -eq 0 ]
	assert_output_contains "may gain 100 changed lines, or a quarter of what the review read"
}

@test "it keeps the consumer's extension point" {
	# hash-drift.sh and the local-overrides schema know it by this name.
	grep -q 'domain-extension\.md' "$SKILL_MD"
	grep -q 'domain-extension' "$PLUGIN/scripts/hash-drift.sh"
}
