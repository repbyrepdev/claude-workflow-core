#!/usr/bin/env bats
# covers: hooks/next-step-advisor.sh
#
# (#2694) This hook had no tests. After `sops encrypt` it told Claude that two
# pre-commit hooks (check-enc-sync, roundtrip-encrypt) would block the commit,
# and neither exists any more, in the plugin or in a consumer. Its
# add-container advice also restated the skill's steps, and that copy went
# stale when the consumer stopped keeping encrypted secrets in the repo.
#
# The hook is a PostToolUse advisor. After a successful command it knows, it
# prints {"additionalContext": "..."} and exits 0. After anything else it
# prints nothing and exits 0. Each silent case checks the status as well as
# the empty output, because a crash before the first emit prints nothing too.

load ../assert

setup() {
	REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/../../.." && pwd)"
	HOOK="$REPO_ROOT/hooks/next-step-advisor.sh"
	# FAIL, do not skip: a skipped suite reports success.
	[ -x "$HOOK" ] || {
		echo "FATAL: hook missing or not executable at $HOOK" >&2
		return 1
	}
	# Without jq the hook exits 0 silently, so every silent case below would
	# pass for the wrong reason.
	command -v jq >/dev/null || {
		echo "FATAL: jq is required" >&2
		return 1
	}
}

# $1 = the Bash command, $2 = the exit code the tool reported (default 0).
_run_hook() {
	local payload
	payload=$(jq -cn --arg c "$1" --argjson rc "${2:-0}" \
		'{tool_name: "Bash", tool_input: {command: $c}, tool_response: {exitCode: $rc}}')
	run bash -c 'printf "%s" "$1" | "$2"' _ "$payload" "$HOOK"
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
# printed its JSON shape with a non-empty additionalContext.
_advice() {
	[ "$status" -eq 0 ] || {
		echo "the hook exited $status: $output"
		return 1
	}
	output=$(printf '%s' "$output" | jq -er '.additionalContext | select(length > 0)') || {
		echo "expected {\"additionalContext\": \"...\"}, got: $output"
		return 1
	}
}

@test "new stack directory: points at the add-container skill and its SKILL.md" {
	_run_hook "mkdir -p stacks/newsvc"
	_advice
	assert_output_contains "add-container skill"
	assert_output_contains "SKILL.md"
}

@test "new stack directory: no longer restates the skill's steps" {
	_run_hook "mkdir -p stacks/newsvc"
	_advice
	# The stale copy's own words. The skill's SKILL.md is the step list now.
	assert_output_lacks "SOPS"
	assert_output_lacks "round-trip"
	assert_output_lacks "restore.sh"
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
	_advice
	assert_output_contains "git push --tags"
}

@test "a failed command gets no advice" {
	_run_hook "git tag v1.2.3" 1
	_assert_silent
}

@test "a result with no exit code gets no advice" {
	# The hook reads a missing tool_response.exitCode as a failure, so a
	# result it cannot read never earns advice.
	run bash -c 'printf "%s" "$1" | "$2"' _ \
		'{"tool_name":"Bash","tool_input":{"command":"git tag v1.2.3"},"tool_response":{}}' "$HOOK"
	_assert_silent
}

@test "an unrelated command gets no advice" {
	_run_hook "ls -la"
	_assert_silent
}

@test "empty stdin gets no advice" {
	run bash -c '"$1" </dev/null' _ "$HOOK"
	_assert_silent
}
