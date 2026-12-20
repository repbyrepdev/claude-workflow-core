#!/usr/bin/env bats
# covers: scripts/commit/validate-message.sh
#
# (#2697) The commit-message validator skills/git-commit/run.sh runs before it
# commits. It had no suite of its own: the wrapper's suites stub it, and the
# post-commit hook that also called it was retired. These run the real
# validator against this repo's .github/commit-template.yml.

setup() {
	REPO_ROOT=$(cd "${BATS_TEST_DIRNAME}/../../.." && pwd)
	V="$REPO_ROOT/scripts/commit/validate-message.sh"
	[ -x "$V" ] || return 1
	cd "$REPO_ROOT" || return 1
	TEST_TMP=$(mktemp -d -t validate-message.XXXXXX) || return 1
}

teardown() {
	if [ -n "${TEST_TMP:-}" ]; then
		rm -rf "${TEST_TMP:?}"
	fi
}

_message() { # $1 = subject; the body and trailer follow the template
	printf '%s\n\n%s\n\n%s\n' "$1" \
		"The body says why the change is needed." \
		"Co-Authored-By: Claude <noreply@anthropic.com>"
}

@test "a message that follows the template is clean" {
	run bash -c 'printf "%s" "$2" | "$1"' _ "$V" "$(_message 'fix(v0.0.1): keep the validator honest (#1)')"
	[ "$status" -eq 0 ]
	[ -z "$output" ]
}

@test "a subject over the template's length cap is drift" {
	local long
	long="fix(v0.0.1): $(printf 'x%.0s' $(seq 1 80)) (#1)"
	run bash -c 'printf "%s" "$2" | "$1"' _ "$V" "$(_message "$long")"
	[ "$status" -eq 1 ]
	[[ $output == *"Subject is ${#long} chars"* ]]
}

@test "a subject without a valid type is drift" {
	run bash -c 'printf "%s" "$2" | "$1"' _ "$V" "$(_message 'tidy things up (#1)')"
	[ "$status" -eq 1 ]
	[[ $output == *"does not start with a valid type"* ]]
}

@test "a fix with no body is drift" {
	run bash -c 'printf "%s\n\n%s\n" "$2" "Co-Authored-By: Claude <noreply@anthropic.com>" | "$1"' _ "$V" 'fix(v0.0.1): keep the validator honest (#1)'
	[ "$status" -eq 1 ]
	[[ $output == *"requires a body"* ]]
}

@test "a missing Co-Authored-By trailer is drift" {
	run bash -c 'printf "%s\n\n%s\n" "$2" "The body says why." | "$1"' _ "$V" 'fix(v0.0.1): keep the validator honest (#1)'
	[ "$status" -eq 1 ]
	[[ $output == *"Missing Co-Authored-By trailer"* ]]
}

@test "--file reads the message from a file" {
	_message 'docs(v0.0.1): say what the validator checks (#1)' >"$TEST_TMP/msg"
	run "$V" --file "$TEST_TMP/msg"
	[ "$status" -eq 0 ] || return 1
	[ -z "$output" ]
}

@test "an unknown argument is a usage error" {
	run "$V" --bogus
	[ "$status" -eq 2 ]
	[[ $output == *"unknown arg"* ]]
}
