#!/usr/bin/env bats
# covers: pre-commit-hooks/unused-scripts.sh
#
# #2720: a shell script that nothing uses is refused. Each test stages a small
# repository and asks the check about it.

load ../assert

setup() {
	CHECK="${BATS_TEST_DIRNAME}/../../../pre-commit-hooks/unused-scripts.sh"
	cd "$BATS_TEST_TMPDIR" || return 1
	git init -q repo || return 1
	cd repo || return 1
}

# put <path> [line…]: a staged file with these lines.
put() {
	local path=$1
	shift
	mkdir -p "$(dirname "$path")" || return 1
	printf '%s\n' "$@" >"$path" || return 1
	git add -- "$path"
}

script() { put "$1" '#!/bin/bash' "${@:2}"; }

unused() { # the scripts that are refused, one per line; none: the check passes
	run "$CHECK"
	if [ $# -eq 0 ]; then
		[ "$status" -eq 0 ] && [ -z "$output" ] && return 0
	else
		[ "$status" -eq 1 ] && [ "$(sed -n 's/^    //p' <<<"$output")" = "$(printf '%s\n' "$@")" ] && return 0
	fi
	echo "expected to be refused: $*"
	echo "status $status: $output"
	return 1
}

@test "a script that nothing names is refused, with what to do about it" {
	script scripts/lonely.sh
	unused scripts/lonely.sh
	assert_output_contains "# used-by: who, and what for"
	assert_output_contains "Delete each with its tests"
}

@test "a workflow, a commit hook or a skill that names a script uses it" {
	git config color.ui always
	script scripts/one.sh
	script scripts/two.sh
	script skills/x/run.sh
	script _lib/three.sh
	put .github/workflows/a.yml 'jobs:' '  a:' '    steps:' '      - run: echo " # " && scripts/one.sh --check'
	put .pre-commit-config.yaml '  entry: scripts/two.sh'
	put skills/x/SKILL.md '# Run it' 'bash skills/x/run.sh' '# or _lib/three.sh'
	unused
}

@test "a comment, a test, a document or a list of files is no use" {
	script scripts/lonely.sh
	put .github/workflows/a.yml '# scripts/lonely.sh runs here' 'on: push # and scripts/lonely.sh too'
	git config grep.column true
	script .claude/tests/helper.sh 'scripts/lonely.sh'
	put .claude/tests/a.bats '# covers: scripts/lonely.sh' 'run scripts/lonely.sh'
	put README.md 'Run scripts/lonely.sh.'
	put docs/skills.md 'Run scripts/lonely.sh.'
	put scripts/bootstrap-manifest.yml '- scripts/lonely.sh'
	put .claude/.source-hashes.json '{"scripts/lonely.sh": "abc"}'
	unused scripts/lonely.sh
}

@test "a script that only unused scripts call is unused too" {
	script scripts/first.sh '. _lib/second.sh'
	script _lib/second.sh '. _lib/third.sh'
	script _lib/third.sh 'scripts/first.sh'
	unused _lib/second.sh _lib/third.sh scripts/first.sh
	# One caller, and all three are in use.
	put .github/workflows/a.yml 'run: "$ROOT/scripts/first.sh"'
	unused
}

@test "a script that names itself does not use itself" {
	script scripts/lonely.sh 'echo "usage: scripts/lonely.sh"'
	unused scripts/lonely.sh
}

@test "a hook that Claude Code runs is in use, and so is what it loads" {
	script hooks/guard.sh '# event: PreToolUse' '. "$DIR/../_lib/parse.sh"'
	script _lib/parse.sh
	unused
	# Only in hooks/, and only with an event.
	script hooks/other.sh '# event: '
	script scripts/not-a-hook.sh '# event: PreToolUse'
	unused hooks/other.sh scripts/not-a-hook.sh
}

@test "a script whose header says who runs it is in use" {
	script scripts/by-hand.sh '# used-by: a maintainer, by hand, to look around' '. _lib/part.sh'
	script _lib/part.sh
	unused
	script scripts/by-nobody.sh '# used-by:'
	script scripts/in-text.sh 'echo "# used-by: someone"'
	unused scripts/by-nobody.sh scripts/in-text.sh
}

@test "a longer name is another script" {
	script scripts/audit.sh
	script scripts/deep-audit.sh
	put a.yml 'run: scripts/deep-audit.sh' 'see: scripts/audit.shell'
	unused scripts/audit.sh
}

@test "of two scripts with one name, the folder tells which is used" {
	script _lib/check.sh
	script hooks/check.sh
	put a.yml 'run: "$ROOT/hooks/check.sh"'
	unused _lib/check.sh
	# Without a folder it could be either.
	put a.yml 'run: check.sh'
	unused
}

@test "what counts is what is staged" {
	script scripts/lonely.sh
	put a.yml 'run: scripts/lonely.sh'
	unused
	# The last caller goes, and the script stays.
	git rm -q --cached a.yml
	unused scripts/lonely.sh
	git add a.yml
	echo 'run: nothing' >a.yml
	unused
}

@test "from a subfolder, and in a repository without scripts" {
	put a.txt 'nothing'
	unused
	script scripts/lonely.sh
	cd scripts
	unused scripts/lonely.sh
}

@test "a check that cannot look refuses the commit" {
	script scripts/lonely.sh
	echo broken >.git/index
	run "$CHECK"
	[ "$status" -eq 2 ]
	assert_output_contains "unused-scripts: git ls-files failed"
	cd "$BATS_TEST_TMPDIR"
	run "$CHECK"
	[ "$status" -eq 2 ]
}
