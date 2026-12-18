#!/usr/bin/env bats
# covers: hooks/next-step-advisor.sh
#
# (#2694) This hook had no tests. After `sops encrypt` it told Claude that two
# pre-commit hooks (check-enc-sync, roundtrip-encrypt) would block the commit,
# and neither exists any more, in the plugin or in a consumer. Its
# add-container advice also restated the skill's steps, and that copy went
# stale when the consumer stopped keeping encrypted secrets in the repo.
#
# These tests pin what each branch SAYS, not that Claude receives it. Two
# problems older than #2694 keep the advice from arriving (#2695 decides
# whether to fix the hook or delete it):
#   - The gate reads tool_response.exitCode, and a real Bash PostToolUse
#     payload has none (it carries stdout, stderr, interrupted, isImage and
#     noOutputExpected). On a real call the hook therefore exits silently.
#     _run_hook supplies exitCode itself so the branches can be reached.
#   - The hook prints a top-level additionalContext, while Claude Code reads
#     PostToolUse context only from hookSpecificOutput.additionalContext.
#     _assert_advice reads either shape.
#
# After a command its gate accepts, the hook prints its advice as JSON and
# exits 0. After anything else it prints nothing and exits 0. Each silent
# case checks the status as well as the empty output, because a crash before
# the first emit prints nothing too.

load ../assert

setup() {
	REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/../../.." && pwd)"
	HOOK="$REPO_ROOT/hooks/next-step-advisor.sh"
	# FAIL, do not skip: a skipped suite reports success.
	[ -x "$HOOK" ] || {
		echo "FATAL: hook missing or not executable at $HOOK" >&2
		return 1
	}
	# The helpers build payloads with jq, and without jq the hook exits 0
	# silently, so the empty-stdin case would pass for the wrong reason.
	command -v jq >/dev/null || {
		echo "FATAL: jq is required" >&2
		return 1
	}
}

# Runs the hook with $1 as its stdin.
_feed_hook() {
	run "$HOOK" <<<"$1"
}

# $1 = the Bash command, $2 = the exit code the gate should see (default 0).
_run_hook() {
	local payload
	payload=$(jq -cn --arg c "$1" --argjson rc "${2:-0}" \
		'{tool_name: "Bash", tool_input: {command: $c}, tool_response: {exitCode: $rc}}') || return 1
	_feed_hook "$payload"
}

_assert_silent() {
	[ "$status" -eq 0 ] || {
		echo "the hook exited $status; an advisor must never fail the tool call: $output"
		return 1
	}
	[ -z "$output" ] || {
		echo "expected no advice, got: $output"
		return 1
	}
}

# Replaces $output with the advice text. Fails unless the hook exited 0 and
# printed a non-empty additionalContext, at the top level or under
# hookSpecificOutput.
_assert_advice() {
	[ "$status" -eq 0 ] || {
		echo "the hook exited $status: $output"
		return 1
	}
	local advice
	advice=$(printf '%s' "$output" |
		jq -er '(.hookSpecificOutput.additionalContext // .additionalContext) | select(length > 0)') || {
		echo "expected advice in additionalContext, got: $output"
		return 1
	}
	output=$advice
}

@test "new stack directory: points at the add-container skill and its SKILL.md" {
	_run_hook "mkdir -p stacks/newsvc"
	_assert_advice
	assert_output_contains "add-container skill"
	assert_output_contains "SKILL.md"
}

@test "new stack directory: no longer restates the skill's steps" {
	_run_hook "mkdir -p stacks/newsvc"
	_assert_advice
	# The stale copy's own words, and the arrows and a step that joined its
	# list. The skill's SKILL.md is the step list now.
	assert_output_lacks "SOPS"
	assert_output_lacks "round-trip"
	assert_output_lacks "restore.sh"
	assert_output_lacks "→"
	assert_output_lacks "trivy"
}

@test "sops encrypt: no advice (the round-trip branch is gone)" {
	_run_hook "sops encrypt --output config/app.enc config/app.yml"
	_assert_silent
}

@test "age -r ... -o *.enc: no advice (the round-trip branch is gone)" {
	_run_hook "age -r age1examplerecipient -o config/app.enc config/app.yml"
	_assert_silent
}

@test "the hook names none of the retired workflow's commands or checks" {
	# Static guard: a re-added branch or advice line would name one of these.
	run grep -niE 'sops|\.enc\b|age -[rd]|check-enc-sync|roundtrip-encrypt|decrypt_all_configs' "$HOOK"
	[ "$status" -eq 1 ] || {
		echo "grep exited $status (1 = no match); matches: $output"
		return 1
	}
}

@test "a known transition still advises: git tag" {
	_run_hook "git tag v1.2.3"
	_assert_advice
	assert_output_contains "git push --tags"
}

@test "a failed command gets no advice" {
	_run_hook "git tag v1.2.3" 1
	_assert_silent
}

@test "an unrelated command gets no advice" {
	_run_hook "ls -la"
	_assert_silent
}

@test "empty stdin gets no advice" {
	run "$HOOK" </dev/null
	_assert_silent
}
