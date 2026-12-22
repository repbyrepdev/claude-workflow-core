#!/usr/bin/env bats
# covers: _lib/semantic-hash.sh
# The hash that ties a logged test pass to a script's content: scripts/test.sh
# writes it, bats-gate reads it for the staged file, and the push gate for the
# committed one (#2717).

load ../assert

setup() {
	export HOME="$BATS_TEST_TMPDIR"
	cd "$BATS_TEST_TMPDIR" || return 1
	git init -q -b main repo
	cd repo || return 1
	git config user.email t@t
	git config user.name t
	mkdir hooks
	printf '#!/bin/bash\n# a comment\nif true; then\n\techo hi\nfi\n' >hooks/x.sh
	git add -A
	git commit -q -m x
	# shellcheck source=../../../_lib/semantic-hash.sh
	. "$BATS_TEST_DIRNAME/../../../_lib/semantic-hash.sh"
}

plain() {
	shasum -a 256 <"$1" | cut -d ' ' -f1
}

@test "comments and layout do not change a script's hash, code does" {
	local before
	before=$(compute_semantic_hash hooks/x.sh)
	[ "$before" != "$(plain hooks/x.sh)" ]
	printf '#!/bin/bash\n# another comment\nif true\nthen\n    echo hi\nfi\n' >hooks/x.sh
	[ "$(compute_semantic_hash hooks/x.sh)" = "$before" ]
	printf '#!/bin/bash\nif true; then\n\techo ho\nfi\n' >hooks/x.sh
	[ "$(compute_semantic_hash hooks/x.sh)" != "$before" ]
}

@test "a file has the same hash in the worktree, staged and committed" {
	local committed staged
	committed=$(compute_semantic_hash hooks/x.sh)
	printf '#!/bin/bash\necho staged\n' >hooks/x.sh
	staged=$(compute_semantic_hash hooks/x.sh)
	git add -A
	printf '#!/bin/bash\necho later\n' >hooks/x.sh
	[ "$(compute_semantic_hash_blob HEAD:hooks/x.sh)" = "$committed" ]
	[ "$(compute_semantic_hash_blob :hooks/x.sh)" = "$staged" ]
	[ "$(compute_semantic_hash_staged hooks/x.sh)" = "$staged" ]
}

@test "what is not shell, or cannot be read as shell, is hashed as it is" {
	printf 'a: 1 # one\n' >a.yml
	printf 'if then fi (\n' >bad.sh
	[ "$(compute_semantic_hash a.yml)" = "$(plain a.yml)" ]
	[ "$(compute_semantic_hash bad.sh)" = "$(plain bad.sh)" ]
}

@test "without shfmt a script is hashed as it is, on both sides alike" {
	# shellcheck disable=SC2329  # called by the library under test
	command() {
		[ "$*" != "-v shfmt" ] && builtin command "$@"
	}
	[ "$(compute_semantic_hash hooks/x.sh)" = "$(plain hooks/x.sh)" ]
	[ "$(compute_semantic_hash_blob HEAD:hooks/x.sh)" = "$(plain hooks/x.sh)" ]
}

@test "a blob that is not there has no hash, and leaves nothing behind" {
	export TMPDIR="$BATS_TEST_TMPDIR/tmp"
	mkdir "$TMPDIR"
	run compute_semantic_hash_blob HEAD:hooks/none.sh
	[ "$status" -eq 1 ]
	assert_output_contains "git show HEAD:hooks/none.sh failed"
	run compute_semantic_hash_blob hooks/x.sh
	[ "$status" -eq 1 ]
	assert_output_contains "usage"
	run compute_semantic_hash_staged ""
	[ "$status" -eq 1 ]
	compute_semantic_hash_blob HEAD:hooks/x.sh
	[ -z "$(ls "$TMPDIR")" ]
}
