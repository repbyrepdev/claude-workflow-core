#!/usr/bin/env bats
# covers: hooks/lint-gate-bash.sh _lib/review-base.sh scripts/test-touched.sh
#
# (#2665) The review-scope readers took a base NAME (default `main`) and
# diffed against the local tip of it. After a squash merge + rebase onto
# origin/main, local main is stale, so each of them pulled the merged PR's
# files into this branch's scope: lint-gate-bash.sh refused commits over lint
# in already-merged files, and test-touched.sh routed the merged PR's suites.
# They now resolve the base through _lib/review-base.sh (SSOT): the merge-base
# with origin/<base> when it exists. This is the cross-reader suite for that
# contract; the third reader, _lib/branch-review.sh, is tested against the
# same fixture in branch-review.bats.
#
# The hook runs from a plugin-shaped copy (hooks/ + _lib/) so it resolves its
# own _lib/ siblings exactly as installed.

load ../review-base-fixture

setup() {
	REPO_ROOT=$(cd "${BATS_TEST_DIRNAME}/../../.." && pwd)
	TEST_TMP=$(mktemp -d -t review-scope.XXXXXX) || return 1
	TREE="$TEST_TMP/tree"
	mkdir -p "$TREE/hooks" "$TREE/_lib" "$TEST_TMP/rb" || return 1
	local f
	cp "$REPO_ROOT/hooks/lint-gate-bash.sh" "$TREE/hooks/" || return 1
	for f in review-base.sh resolve-plugin-helper.sh hook-deny.sh hook-inline-sentinel.sh lint-gate-core.sh lint-log.sh lint-tool.sh; do
		cp "$REPO_ROOT/_lib/$f" "$TREE/_lib/" || return 1
	done
}

teardown() {
	case "${TEST_TMP:-}" in
	*/review-scope.*) rm -rf "$TEST_TMP" ;;
	esac
	return 0
}

@test "lint-gate-bash: lint in an already-merged file does not refuse this branch's commit" {
	# a.sh, merged upstream, does not parse; b.sh, this branch's, is clean.
	review_base_fixture "$TEST_TMP/rb" a.sh b.sh 'if then' "$(printf '#!/bin/bash\necho hi')" || return 1
	run bash -c "cd '$RB_REPO' && printf '%s' '{\"tool_input\":{\"command\":\"git commit -m x\"}}' | bash '$TREE/hooks/lint-gate-bash.sh'"
	[ "$status" -eq 0 ] || return 1
	case "$output" in *'"permissionDecision":"deny"'* | *a.sh*)
		echo "the commit was refused over a file this branch did not touch: $output"
		return 1
		;;
	esac
}

@test "lint-gate-bash: lint in this branch's own file still refuses the commit" {
	# The control: scoping must not switch the gate off.
	review_base_fixture "$TEST_TMP/rb" a.sh b.sh "$(printf '#!/bin/bash\necho hi')" 'if then' || return 1
	run bash -c "cd '$RB_REPO' && printf '%s' '{\"tool_input\":{\"command\":\"git commit -m x\"}}' | bash '$TREE/hooks/lint-gate-bash.sh'"
	[ "$status" -eq 0 ] || return 1
	case "$output" in *'"permissionDecision":"deny"'*) ;; *)
		echo "broken lint in this branch's own b.sh was let through: $output"
		return 1
		;;
	esac
	case "$output" in *b.sh*) ;; *)
		echo "the refusal does not name b.sh: $output"
		return 1
		;;
	esac
}

@test "test-touched: the default base is the merge-base with origin/main, not a stale local main" {
	# After a squash merge + rebase onto origin/main, `main...HEAD` starts
	# at the stale local main and routes the suites of the merged PR's files.
	review_base_fixture "$TEST_TMP/rb" _lib/merged-lib.sh hooks/branch-hook.sh || return 1
	local w="$RB_REPO"
	# Test infrastructure stays UNTRACKED so it is never itself "touched".
	mkdir -p "$w/scripts" "$w/.claude/tests"
	cp "$REPO_ROOT/scripts/test-touched.sh" "$w/scripts/" || return 1
	cp "$REPO_ROOT/_lib/review-base.sh" "$w/_lib/" || return 1
	printf '#!/usr/bin/env bats\n# covers: _lib/merged-lib.sh\n@test "m" { true; }\n' >"$w/.claude/tests/merged.bats"
	printf '#!/usr/bin/env bats\n# covers: hooks/branch-hook.sh\n@test "b" { true; }\n' >"$w/.claude/tests/branch.bats"
	run env -u LIST_ONLY bash -c "cd '$w' && scripts/test-touched.sh --list"
	[ "$status" -eq 0 ] || {
		echo "test-touched failed: $output"
		return 1
	}
	case "$output" in
	*branch.bats*) ;;
	*)
		echo "this branch's suite did not route: $output"
		return 1
		;;
	esac
	case "$output" in
	*merged.bats*)
		echo "the suite of a file already squash-merged on origin/main routed: $output"
		return 1
		;;
	esac
}
