#!/usr/bin/env bats
# covers: hooks/consumer-pin-staleness-prompt.sh
#
# #2664: the consumer pin-staleness advisory also runs on the first prompt in a
# repo the session has not checked yet. session-start-consumer-pin-staleness.sh
# fires at SessionStart only, for the repo the session started in, so a Claude
# Desktop session that moved into a consumer mid-session never saw it and a
# stale pin surfaced only when a commit failed.

load ../assert

setup() {
	HOOK="${BATS_TEST_DIRNAME}/../../../hooks/consumer-pin-staleness-prompt.sh"
	TEST_TMP=$(mktemp -d -t pinprompt.XXXXXX) || {
		echo "FATAL: mktemp failed" >&2
		return 1
	}
	# The cache the check compares the pin with: v0.34.307 installed.
	export SESSION_START_CONSUMER_PIN_CACHE_DIR="$TEST_TMP/cache"
	mkdir -p "$SESSION_START_CONSUMER_PIN_CACHE_DIR/0.34.307"
	unset SESSION_START_CONSUMER_PIN_CONFIG SESSION_START_CONSUMER_PIN_SKIP CONSUMER_PIN_PROMPT_CHECK
}

teardown() {
	cd /tmp 2>/dev/null || true
	if [ -n "${TEST_TMP:-}" ] && [ -d "$TEST_TMP" ] && [[ $TEST_TMP == */pinprompt.* ]]; then
		rm -rf "$TEST_TMP"
	fi
}

# A git repo pinning claude-workflow-core at $2 (no pin when $2 is empty).
_make_repo() { # $1 = dir, $2 = rev
	mkdir -p "$1/sub/dir"
	(cd "$1" && git init -q) || return 1
	if [ -n "${2:-}" ]; then
		printf 'repos:\n  - repo: https://github.com/repbyrepdev/claude-workflow-core\n    rev: %s\n    hooks:\n      - id: bash-safety\n' \
			"$2" >"$1/.pre-commit-config.yaml"
	else
		printf 'repos:\n  - repo: https://github.com/adrienverge/yamllint\n    rev: v1.38.0\n    hooks:\n      - id: yamllint\n' \
			>"$1/.pre-commit-config.yaml"
	fi
}

# Feed one UserPromptSubmit payload; only STDOUT is kept, since that is what
# Claude Code adds to the prompt's context.
_prompt() { # $1 = session id, $2 = cwd
	run bash -c 'jq -cn --arg s "$1" --arg c "$2" "{session_id:\$s, cwd:\$c, hook_event_name:\"UserPromptSubmit\", prompt:\"hi\"}" | bash "$3" 2>/dev/null' \
		_ "$1" "$2" "$HOOK"
}

@test "first prompt inside a consumer with a stale pin puts the advisory on stdout" {
	_make_repo "$TEST_TMP/consumer" v0.34.108 || return 1
	# A subdirectory of the repo counts as the repo.
	_prompt s1 "$TEST_TMP/consumer/sub/dir"
	[ "$status" -eq 0 ] || return 1
	assert_output_contains "pins claude-workflow-core v0.34.108 but v0.34.307 is installed"
}

@test "a later prompt in the same session and repo stays silent" {
	_make_repo "$TEST_TMP/consumer" v0.34.108 || return 1
	_prompt s1 "$TEST_TMP/consumer"
	[ -n "$output" ] || return 1
	_prompt s1 "$TEST_TMP/consumer/sub"
	[ "$status" -eq 0 ] || return 1
	[ -z "$output" ]
}

@test "a new session, or another repo in the same session, is checked again" {
	_make_repo "$TEST_TMP/consumer" v0.34.108 || return 1
	_make_repo "$TEST_TMP/worktree2" v0.34.200 || return 1
	_prompt s1 "$TEST_TMP/consumer"
	_prompt s2 "$TEST_TMP/consumer"
	assert_output_contains "v0.34.108" || return 1
	_prompt s1 "$TEST_TMP/worktree2"
	assert_output_contains "v0.34.200"
}

@test "a quoted, commented repo: URL counts as a consumer — the shared pin reader decides (#2664)" {
	mkdir -p "$TEST_TMP/consumer"
	(cd "$TEST_TMP/consumer" && git init -q) || return 1
	printf 'repos:\n  - repo: "https://github.com/repbyrepdev/claude-workflow-core"  # plugin\n    rev: v0.34.108\n' \
		>"$TEST_TMP/consumer/.pre-commit-config.yaml"
	_prompt s1 "$TEST_TMP/consumer"
	[ "$status" -eq 0 ] || return 1
	assert_output_contains "pins claude-workflow-core v0.34.108 but v0.34.307 is installed"
}

@test "a plugin entry whose rev: cannot be located is reported on the first prompt, not skipped (#2664)" {
	mkdir -p "$TEST_TMP/consumer"
	(cd "$TEST_TMP/consumer" && git init -q) || return 1
	printf 'repos:\n  - {repo: git@github.com:repbyrepdev/claude-workflow-core.git, rev: v0.34.108}\n' \
		>"$TEST_TMP/consumer/.pre-commit-config.yaml"
	_prompt s1 "$TEST_TMP/consumer"
	[ "$status" -eq 0 ] || return 1
	assert_output_contains "rev: line could not be located"
}

@test "silent and stateless in a repo that does not pin the plugin" {
	_make_repo "$TEST_TMP/other" "" || return 1
	_prompt s1 "$TEST_TMP/other"
	[ "$status" -eq 0 ] || return 1
	[ -z "$output" ] || return 1
	[ ! -e "$TEST_TMP/other/.claude" ]
}

@test "an inherited GIT_DIR does not make it judge another repo's pin (#2668)" {
	# Git reads GIT_DIR and GIT_WORK_TREE before -C, so the session's repo
	# (here one that pins nothing) answered for the consumer the call is in,
	# and its stale pin went unreported.
	_make_repo "$TEST_TMP/consumer" v0.34.108 || return 1
	_make_repo "$TEST_TMP/other" "" || return 1
	run bash -c 'jq -cn --arg c "$1" "{session_id:\"s1\", cwd:\$c, hook_event_name:\"UserPromptSubmit\", prompt:\"hi\"}" |
		GIT_DIR="$2/.git" GIT_WORK_TREE="$2" bash "$3" 2>/dev/null' _ "$TEST_TMP/consumer" "$TEST_TMP/other" "$HOOK"
	[ "$status" -eq 0 ] || return 1
	assert_output_contains "pins claude-workflow-core v0.34.108 but v0.34.307 is installed"
}

@test "silent outside a git repo" {
	mkdir -p "$TEST_TMP/plain"
	_prompt s1 "$TEST_TMP/plain"
	[ "$status" -eq 0 ] || return 1
	[ -z "$output" ]
}

@test "an up-to-date pin is checked once and says nothing" {
	_make_repo "$TEST_TMP/consumer" v0.34.307 || return 1
	_prompt s1 "$TEST_TMP/consumer"
	[ "$status" -eq 0 ] || return 1
	[ -z "$output" ] || return 1
	[ -n "$(ls "$TEST_TMP/consumer/.claude/.session-state/consumer-pin-staleness")" ]
}

@test "never blocks: exit 0 even when the check itself fails" {
	_make_repo "$TEST_TMP/consumer" v0.34.108 || return 1
	printf '#!/bin/bash\necho broken >&2\nexit 3\n' >"$TEST_TMP/failing-check.sh"
	CONSUMER_PIN_PROMPT_CHECK="$TEST_TMP/failing-check.sh" _prompt s1 "$TEST_TMP/consumer"
	[ "$status" -eq 0 ]
}

@test "without a cwd in the payload it uses its working directory" {
	_make_repo "$TEST_TMP/consumer" v0.34.108 || return 1
	run bash -c 'cd "$1" && printf "{\"session_id\":\"s1\"}" | bash "$2" 2>/dev/null' _ "$TEST_TMP/consumer/sub" "$HOOK"
	[ "$status" -eq 0 ] || return 1
	assert_output_contains "v0.34.108"
}

@test "SESSION_START_CONSUMER_PIN_SKIP=1 silences it too" {
	_make_repo "$TEST_TMP/consumer" v0.34.108 || return 1
	SESSION_START_CONSUMER_PIN_SKIP=1 _prompt s1 "$TEST_TMP/consumer"
	[ "$status" -eq 0 ] || return 1
	[ -z "$output" ]
}

@test "registers for UserPromptSubmit and auto-registration" {
	run grep -m1 -E '^# event:' "$HOOK"
	[ "$output" = "# event: UserPromptSubmit" ] || return 1
	grep -qxF '# auto-register: true' "$HOOK"
}

# --- CodeRabbit on the consumer refresh, plex_arr_media_stack#1249 (#2659) ----------

@test "a symlinked state dir is never written through, and the check is skipped (#2659)" {
	_make_repo "$TEST_TMP/consumer" v0.34.108 || return 1
	mkdir -p "$TEST_TMP/outside" "$TEST_TMP/consumer/.claude/.session-state"
	ln -s "$TEST_TMP/outside" "$TEST_TMP/consumer/.claude/.session-state/consumer-pin-staleness"
	_prompt s1 "$TEST_TMP/consumer"
	[ "$status" -eq 0 ] || return 1
	[ -z "$output" ] || return 1
	# nothing was created where the link points
	run find "$TEST_TMP/outside" -type f
	[ -z "$output" ]
}

@test "a symlinked .claude/.session-state is refused the same way (#2659)" {
	_make_repo "$TEST_TMP/consumer" v0.34.108 || return 1
	mkdir -p "$TEST_TMP/outside" "$TEST_TMP/consumer/.claude"
	ln -s "$TEST_TMP/outside" "$TEST_TMP/consumer/.claude/.session-state"
	_prompt s1 "$TEST_TMP/consumer"
	[ "$status" -eq 0 ] || return 1
	[ -z "$output" ] || return 1
	run find "$TEST_TMP/outside" -type f
	[ -z "$output" ]
}

@test "a dangling symlink planted at the marker path is not written through (#2659)" {
	_make_repo "$TEST_TMP/consumer" v0.34.108 || return 1
	local d="$TEST_TMP/consumer/.claude/.session-state/consumer-pin-staleness" m
	mkdir -p "$d"
	# the marker name the hook derives for session `s1`
	m="$d/s1-$(printf '%s' s1 | cksum | cut -d' ' -f1)"
	ln -s "$TEST_TMP/victim" "$m"
	_prompt s1 "$TEST_TMP/consumer"
	[ "$status" -eq 0 ] || return 1
	[ ! -e "$TEST_TMP/victim" ]
}

@test "...while a REAL state dir still gets its marker and the advisory (#2659)" {
	_make_repo "$TEST_TMP/consumer" v0.34.108 || return 1
	mkdir -p "$TEST_TMP/consumer/.claude/.session-state"
	_prompt s1 "$TEST_TMP/consumer"
	[ "$status" -eq 0 ] || return 1
	assert_output_contains "pins claude-workflow-core v0.34.108" || return 1
	run find "$TEST_TMP/consumer/.claude/.session-state/consumer-pin-staleness" -type f
	[ -n "$output" ]
}

@test "a symlinked .claude dir is refused the same way (#2659)" {
	_make_repo "$TEST_TMP/consumer" v0.34.108 || return 1
	mkdir -p "$TEST_TMP/outside"
	ln -s "$TEST_TMP/outside" "$TEST_TMP/consumer/.claude"
	_prompt s1 "$TEST_TMP/consumer"
	[ "$status" -eq 0 ] || return 1
	[ -z "$output" ] || return 1
	run find "$TEST_TMP/outside" -type f
	[ -z "$output" ]
}
