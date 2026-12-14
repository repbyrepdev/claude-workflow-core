#!/usr/bin/env bats
# covers: _lib/git-hooks-dir.sh
#
# (#2667) git_hooks_dir: where git runs this repository's hooks from, and
# whether that dir belongs to the repository. Each answer below is first
# checked against git itself, so a test cannot pass by never reaching the
# case it names (a relative answer, a common-dir answer, a shared dir).

setup() {
	LIB="${BATS_TEST_DIRNAME}/../../../_lib/git-hooks-dir.sh"
	[ -r "$LIB" ] || {
		echo "FATAL: subject under test missing at $LIB" >&2
		return 1
	}
	TEST_TMP=$(mktemp -d -t git-hooks-dir.XXXXXX) || return 1
	# Physical, because git's absolute answers are (macOS: /var -> /private/var).
	TEST_TMP=$(cd -P "$TEST_TMP" && pwd -P) || return 1
	REPO="$TEST_TMP/repo"
	# Outside the repository, as a global or system core.hooksPath would be.
	SHARED="$TEST_TMP/shared-hooks"
	mkdir -p "$SHARED"
	git init -q -b main "$REPO" || return 1
	git -C "$REPO" -c user.email=t@t -c user.name=t commit -q --allow-empty -m init || return 1
}

teardown() {
	case "${TEST_TMP:-}" in
	*/git-hooks-dir.*) rm -rf "$TEST_TMP" ;;
	esac
	return 0
}

# _hooks <dir> [env assignments...]: git_hooks_dir in a clean shell.
# stdout -> $output, stderr -> $TEST_TMP/err.
_hooks() {
	local dir="$1"
	shift
	run env "$@" bash -c ". '$LIB'; git_hooks_dir '$dir' 2>'$TEST_TMP/err'"
}

@test "main checkout: git's relative answer comes back absolute, under the -C dir" {
	[ "$(git -C "$REPO" rev-parse --git-path hooks)" = ".git/hooks" ] || {
		echo "precondition: git no longer answers relative here, so this test proves nothing"
		return 1
	}
	_hooks "$REPO"
	[ "$status" -eq 0 ] || {
		echo "rc $status: $output / $(cat "$TEST_TMP/err")"
		return 1
	}
	[ "$output" = "$REPO/.git/hooks" ]
}

@test "linked worktree: the answer is the common dir's hooks, and that is inside" {
	git -C "$REPO" worktree add -q -b wt "$TEST_TMP/wt" || return 1
	[ -f "$TEST_TMP/wt/.git" ] || return 1
	_hooks "$TEST_TMP/wt"
	[ "$status" -eq 0 ] || {
		echo "rc $status: $output / $(cat "$TEST_TMP/err")"
		return 1
	}
	# Not the worktree's own (nonexistent) .git/hooks.
	[ "$output" = "$REPO/.git/hooks" ]
}

@test "repo-local core.hooksPath, relative and not created yet, is inside the working tree" {
	git -C "$REPO" config core.hooksPath .githooks
	[ ! -e "$REPO/.githooks" ] || return 1
	_hooks "$REPO"
	[ "$status" -eq 0 ] || {
		echo "a repo-local hooks dir was refused (rc $status): $output"
		return 1
	}
	[ "$output" = "$REPO/.githooks" ]
}

@test "a core.hooksPath outside the repository is rc 2, and still named" {
	# Command-scope config (the env form of `git -c`), as a wrapper or CI
	# job would set it.
	_hooks "$REPO" GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.hooksPath "GIT_CONFIG_VALUE_0=$SHARED"
	[ "$status" -eq 2 ] || {
		echo "a shared hooks dir was accepted (rc $status): $output"
		return 1
	}
	[ "$output" = "$SHARED" ]
}

@test "a global core.hooksPath outside the repository is rc 2" {
	mkdir -p "$TEST_TMP/home"
	printf '[core]\n\thooksPath = %s\n' "$SHARED" >"$TEST_TMP/home/.gitconfig"
	local seen
	seen=$(HOME="$TEST_TMP/home" XDG_CONFIG_HOME="$TEST_TMP/home/.config" \
		git -C "$REPO" config --show-scope --get core.hooksPath) || seen=""
	[ "$seen" = "$(printf 'global\t%s' "$SHARED")" ] || {
		echo "precondition: git does not read the fixture's global config (got '$seen')"
		return 1
	}
	_hooks "$REPO" "HOME=$TEST_TMP/home" "XDG_CONFIG_HOME=$TEST_TMP/home/.config"
	[ "$status" -eq 2 ] || {
		echo "a global hooks dir was accepted (rc $status): $output"
		return 1
	}
	[ "$output" = "$SHARED" ]
}

@test "a relative core.hooksPath that climbs out of the repository is rc 2" {
	git -C "$REPO" config core.hooksPath ../shared-hooks
	_hooks "$REPO"
	[ "$status" -eq 2 ] || {
		echo "../shared-hooks was accepted (rc $status): $output"
		return 1
	}
	[ "$output" = "$REPO/../shared-hooks" ]
}

@test "a .git/hooks that is a symlink to a shared dir is rc 2" {
	rm -rf "${REPO:?}/.git/hooks"
	ln -s "$SHARED" "$REPO/.git/hooks"
	_hooks "$REPO"
	[ "$status" -eq 2 ] || {
		echo "a symlinked shared hooks dir was accepted (rc $status): $output"
		return 1
	}
	[ "$output" = "$REPO/.git/hooks" ]
}

@test "outside a repository: rc 1, nothing on stdout" {
	mkdir -p "$TEST_TMP/plain"
	_hooks "$TEST_TMP/plain" GIT_CEILING_DIRECTORIES="$TEST_TMP"
	[ "$status" -eq 1 ] || {
		echo "expected rc 1, got $status: $output"
		return 1
	}
	[ -z "$output" ]
}
