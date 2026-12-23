#!/usr/bin/env bats
# covers: _lib/main-checkout.sh
# (#2726) What the worktrees of a repository have in common: its main checkout,
# and the folder of Claude Code's memory for it.

setup() {
	# shellcheck source=../../../_lib/main-checkout.sh
	. "$BATS_TEST_DIRNAME/../../../_lib/main-checkout.sh"
	unset MEMORY_DIR
	cd "$BATS_TEST_TMPDIR" || return 1
	TOP=$(pwd -P)
	git init -q "my repo.v2"
	git -C "my repo.v2" -c user.email=t@t -c user.name=t commit -q --allow-empty -m one
	git -C "my repo.v2" worktree add -q "$TOP/wt"
}

@test "the main checkout is the same from its folders and from a worktree" {
	mkdir "my repo.v2/sub" wt/sub
	[ "$(main_checkout "my repo.v2" || echo failed)" = "$TOP/my repo.v2" ]
	[ "$(main_checkout "my repo.v2/sub" || echo failed)" = "$TOP/my repo.v2" ]
	[ "$(main_checkout wt/sub || echo failed)" = "$TOP/my repo.v2" ]
	cd wt
	[ "$(main_checkout || echo failed)" = "$TOP/my repo.v2" ]
}

@test "where there is no main checkout, that is said" {
	git init -q --bare bare.git
	mkdir none
	export GIT_CEILING_DIRECTORIES="$TOP"
	run main_checkout none
	[ "$status" -eq 1 ]
	[ -z "$output" ]
	run main_checkout bare.git
	[ "$status" -eq 1 ]
	run memory_dir none
	[ "$status" -eq 1 ]
	[ -z "$output" ]
}

@test "the memory folder is named as Claude Code names it, after the main checkout" {
	[ "$(HOME=/h memory_dir wt || echo failed)" = "/h/.claude/projects/$(printf '%s' "$TOP" | tr -c 'A-Za-z0-9' -)-my-repo-v2/memory" ]
	[ "$(MEMORY_DIR=/elsewhere memory_dir wt || echo failed)" = /elsewhere ]
}
