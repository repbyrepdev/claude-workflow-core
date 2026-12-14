#!/usr/bin/env bats
# covers: _lib/resolve-plugin-pin.sh
#
# resolve_plugin_pin reads the claude-workflow-core `rev:` from a consumer's
# .pre-commit-config.yaml; the ship-pr-cycle wrapper and resolve-orchestrator
# use it to pick the pinned cache driver. These tests lock the parser
# invariants its header lists, the rc contract (1 = no pin, 2 = bad input),
# and the sourcing contract its `# set-u: opt-out` marker claims (#2666):
# sourcing it leaves the caller's shell options alone.
#
# Each case runs the lib in a `bash -c` child so the real bash parses it.

setup() {
	LIB="${BATS_TEST_DIRNAME}/../../../_lib/resolve-plugin-pin.sh"
	[ -f "$LIB" ] || return 1
	TEST_TMP=$(mktemp -d -t resolve-pin.XXXXXX) || return 1
	CONFIG="$TEST_TMP/.pre-commit-config.yaml"
}

teardown() {
	if [ -n "${TEST_TMP:-}" ] && [ -d "$TEST_TMP" ] && [[ $TEST_TMP == */resolve-pin.* ]]; then
		rm -rf "$TEST_TMP"
	fi
}

_pin() { # $1 = config path
	run bash -c '. "$1"; resolve_plugin_pin "$2"' _ "$LIB" "$1"
}

@test "unquoted v-prefixed rev → numeric pin" {
	printf 'repos:\n  - repo: https://github.com/repbyrepdev/claude-workflow-core\n    rev: v0.34.307\n    hooks:\n      - id: bash-safety\n' >"$CONFIG"
	_pin "$CONFIG"
	[ "$status" -eq 0 ] || return 1
	[ "$output" = "0.34.307" ]
}

@test "quoted rev with a trailing comment → numeric pin" {
	printf 'repos:\n  - repo: https://github.com/repbyrepdev/claude-workflow-core\n    rev: "v0.7.0" # pinned\n' >"$CONFIG"
	_pin "$CONFIG"
	[ "$status" -eq 0 ] || return 1
	[ "$output" = "0.7.0" ]
}

@test "the rev of ANOTHER repo block is not taken" {
	printf 'repos:\n  - repo: https://github.com/scop/pre-commit-shfmt\n    rev: v3.13.1-1\n  - repo: https://github.com/repbyrepdev/claude-workflow-core\n    rev: v0.34.1\n' >"$CONFIG"
	_pin "$CONFIG"
	[ "$status" -eq 0 ] || return 1
	[ "$output" = "0.34.1" ]
}

@test "a fork URL ending in claude-workflow-core is not the plugin → rc 1" {
	printf 'repos:\n  - repo: https://github.com/someone/claude-workflow-core\n    rev: v9.9.9\n' >"$CONFIG"
	_pin "$CONFIG"
	[ "$status" -eq 1 ] || return 1
	[[ $output == *"no claude-workflow-core rev: found"* ]]
}

@test "missing config → rc 1" {
	_pin "$TEST_TMP/absent.yaml"
	[ "$status" -eq 1 ] || return 1
	[[ $output == *"config not found"* ]]
}

@test "empty config-path argument → rc 2" {
	_pin ""
	[ "$status" -eq 2 ] || return 1
	[[ $output == *"missing config-path argument"* ]]
}

@test "a pin that could traverse the cache root → rc 2" {
	printf 'repos:\n  - repo: https://github.com/repbyrepdev/claude-workflow-core\n    rev: ../../etc\n' >"$CONFIG"
	_pin "$CONFIG"
	[ "$status" -eq 2 ] || return 1
	[[ $output == *"invalid PIN value"* ]]
}

@test "sourcing leaves the caller's shell options alone (the set-u opt-out contract, #2666)" {
	# The lib opts out of bash-safety's `set -u` rule because it is sourced:
	# a top-level `set` would leak into the caller. Hold it to that.
	run bash -c 'set +euo pipefail; before="$-:$(set -o | grep pipefail)"; . "$1"; after="$-:$(set -o | grep pipefail)"; [ "$before" = "$after" ] || { echo "options changed: [$before] -> [$after]"; exit 1; }' _ "$LIB"
	[ "$status" -eq 0 ]
}
