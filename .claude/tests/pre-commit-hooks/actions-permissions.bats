#!/usr/bin/env bats
# covers: pre-commit-hooks/actions-permissions.sh
#
# A new workflow says what its token may do. Without that line the token may
# write everywhere.

load ../assert

setup() {
	HOOK=$(cd "$BATS_TEST_DIRNAME/../../.." && pwd)/pre-commit-hooks/actions-permissions.sh
	# Inside `git commit`, a hook's GIT_DIR would name the real repository.
	local git_env
	git_env=$(git rev-parse --local-env-vars) || return 1
	[ -n "$git_env" ] || return 1
	# shellcheck disable=SC2086 # one variable name per word
	unset $git_env
	export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
	mkdir -p "$BATS_TEST_TMPDIR/repo/.github/workflows"
	cd "$BATS_TEST_TMPDIR/repo" || return 1
	git init -q
	git config commit.gpgsign false
	git config core.hooksPath /dev/null
	echo 'name: old' >.github/workflows/old.yml
	git add -A
	git commit -qm first
}

# workflow LINE...: a staged workflow that the repository doesn't have yet.
workflow() {
	printf '%s\n' "$@" >.github/workflows/new.yml
	git add .github/workflows/new.yml
}

@test "a new workflow without permissions is refused, by name" {
	workflow 'name: new'
	run "$HOOK"
	[ "$status" -eq 1 ] || return 1
	assert_output_contains "BLOCK: .github/workflows/new.yml"
}

@test "permissions of one job aren't enough" {
	workflow 'name: new' 'jobs:' '  a:' '    permissions:' '      contents: read'
	run "$HOOK"
	[ "$status" -eq 1 ] || return 1
	assert_output_contains "BLOCK: .github/workflows/new.yml"
}

@test "one that has them passes, and so does one that says why it has none" {
	workflow 'name: new' 'permissions:' '  contents: read'
	run "$HOOK"
	[ "$status" -eq 0 ] && [ -z "$output" ] || return 1
	workflow '# permissions: opt-out — its token needs nothing' 'name: new'
	run "$HOOK"
	[ "$status" -eq 0 ] && [ -z "$output" ]
}

@test "a workflow that was there before is left alone" {
	echo '# changed' >>.github/workflows/old.yml
	git add -A
	run "$HOOK"
	[ "$status" -eq 0 ] && [ -z "$output" ]
}
