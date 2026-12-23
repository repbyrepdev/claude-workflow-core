#!/usr/bin/env bats
# covers: scripts/test-touched.sh
# Which suites a change routes to is tested in audits-header.bats. Here: that
# all of them run, and what the answer is.

load ../assert

setup() {
	while IFS= read -r _gv; do unset "$_gv"; done < <(git rev-parse --local-env-vars)
	SCRIPT="$BATS_TEST_DIRNAME/../../../scripts/test-touched.sh"
	unset BASE
	export TEST_REPO_ROOT="$BATS_TEST_TMPDIR/repo"
	mkdir -p "$TEST_REPO_ROOT/scripts" "$TEST_REPO_ROOT/.claude/tests"
	cd "$TEST_REPO_ROOT" || return 1
	git init -q -b main .
	git config user.email t@t
	git config user.name t
	# The repository's own runner. The first suite takes all of its stdin.
	cat >scripts/test.sh <<'EOF'
#!/bin/bash
echo "ran $*"
case "$*" in
*a-reads*) cat >/dev/null ;;
*c-fails*) exit 1 ;;
esac
EOF
	chmod +x scripts/test.sh
	for name in a-reads b-next c-fails; do
		echo "echo one" >"scripts/$name.sh"
		echo "# covers: scripts/$name.sh" >".claude/tests/$name.bats"
	done
	git add -A
	git commit -qm base
	git checkout -qb feat
}

@test "every suite of what changed runs, committed or not, with the flags given" {
	echo "echo two" >>scripts/a-reads.sh
	git commit -qam change
	echo "echo two" >>scripts/b-next.sh
	run "$SCRIPT" --shell /bin/bash
	[ "$status" -eq 0 ]
	assert_output_contains "ran --shell /bin/bash .claude/tests/a-reads.bats"
	assert_output_contains "ran --shell /bin/bash .claude/tests/b-next.bats"
	assert_output_lacks "c-fails"
	# A relative TEST_REPO_ROOT is the same folder, for the runner and the base.
	echo 'echo "in $TEST_REPO_ROOT"' >>scripts/test.sh
	mkdir _lib && echo 'review_base_rev() { echo HEAD; }' >_lib/review-base.sh
	cd ..
	TEST_REPO_ROOT=repo run "$SCRIPT"
	assert_output_contains "(vs HEAD)"
	assert_output_contains "in $PWD/repo"
}

@test "a suite that fails makes the answer 1, and the next one still runs" {
	echo "echo two" >>scripts/c-fails.sh
	echo "# covers: scripts/c-fails.sh" >.claude/tests/d-last.bats
	git add -A
	run "$SCRIPT"
	[ "$status" -eq 1 ]
	assert_output_contains "ran .claude/tests/d-last.bats"
	assert_output_contains "1 target(s) FAILED"
}

@test "a TEST_REPO_ROOT that is empty, or no folder, is refused and not taken for this repository" {
	local root
	for root in "" "$BATS_TEST_TMPDIR/none" "$TEST_REPO_ROOT/scripts/test.sh"; do
		TEST_REPO_ROOT=$root run "$SCRIPT" --list
		[ "$status" -eq 2 ] || return 1
		assert_output_contains "TEST_REPO_ROOT='$root' is not a directory" || return 1
	done
}

@test "nothing to run is no failure, and a base that does not exist is one" {
	run "$SCRIPT"
	[ "$status" -eq 0 ]
	assert_output_lacks "ran "
	run "$SCRIPT" --base none-such
	[ "$status" -eq 2 ]
	assert_output_contains "none-such"
}
