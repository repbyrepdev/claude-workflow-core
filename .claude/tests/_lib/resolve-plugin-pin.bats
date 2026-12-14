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
# (#2664) plugin_pin_locate is the ONE reader of that pin: refresh-from-source.sh
# (which rewrites it), hash-drift.sh and both staleness hooks go through it, so
# they cannot disagree about which `repo:` is the plugin. The plugin is the
# repository resolve-plugin-identity.sh derives from plugin.json, in any URL
# form pre-commit accepts for it.
#
# Each case runs the lib in a `bash -c` child so the real bash parses it.

load ../assert

setup() {
	LIB="${BATS_TEST_DIRNAME}/../../../_lib/resolve-plugin-pin.sh"
	IDENTITY_LIB="${BATS_TEST_DIRNAME}/../../../_lib/resolve-plugin-identity.sh"
	[ -f "$LIB" ] || return 1
	TEST_TMP=$(mktemp -d -t resolve-pin.XXXXXX) || return 1
	CONFIG="$TEST_TMP/.pre-commit-config.yaml"
}

teardown() {
	if [ -n "${TEST_TMP:-}" ] && [ -d "$TEST_TMP" ] && [[ $TEST_TMP == */resolve-pin.* ]]; then
		rm -rf "$TEST_TMP"
	fi
}

_pin() { # $1 = config path, [$2 = the lib to source]
	run bash -c '. "$1"; resolve_plugin_pin "$2"' _ "${2:-$LIB}" "$1"
}

_locate() { # $1 = config path
	run bash -c '. "$1"; plugin_pin_locate "$2"' _ "$LIB" "$1"
}

# A plugin root holding copies of the two libs and a plugin.json naming
# repository $2. $1 = dir.
_plugin_named() {
	mkdir -p "$1/_lib" "$1/.claude-plugin"
	cp "$LIB" "$IDENTITY_LIB" "$1/_lib/"
	printf '{"name":"x","version":"1.0.0","repository":"%s"}\n' "$2" >"$1/.claude-plugin/plugin.json"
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

@test "plugin_pin_locate prints the plugin's rev: line number and value, past other repos' revs (#2664)" {
	printf 'repos:\n  - repo: https://github.com/adrienverge/yamllint\n    rev: v1.38.0\n  # the plugin\n  - repo: https://github.com/repbyrepdev/claude-workflow-core\n    hooks:\n      - id: bash-safety\n    rev: "v0.34.108"  # frozen\n' >"$CONFIG"
	_locate "$CONFIG"
	[ "$status" -eq 0 ] || return 1
	[ "$output" = "$(printf '8\tv0.34.108')" ]
}

@test "a .git-suffixed, an SSH, an ssh:// and a quoted repo URL each name the plugin (#2664)" {
	local url
	for url in https://github.com/repbyrepdev/claude-workflow-core.git \
		git@github.com:repbyrepdev/claude-workflow-core.git \
		ssh://git@github.com/repbyrepdev/claude-workflow-core \
		'"https://github.com/repbyrepdev/claude-workflow-core"'; do
		printf 'repos:\n  - repo: %s\n    rev: v0.34.200\n' "$url" >"$CONFIG"
		_pin "$CONFIG"
		[ "$status" -eq 0 ] || {
			echo "not read: $url -> $output"
			return 1
		}
		[ "$output" = "0.34.200" ] || return 1
	done
}

@test "a plugin entry whose rev: cannot be located is reported, never read as unpinned (#2664)" {
	# A flow mapping, rev: written before repo:, and no rev: at all (followed
	# by another repo's, which must not be taken) — each names the plugin.
	printf 'repos:\n  - {repo: https://github.com/repbyrepdev/claude-workflow-core, rev: v0.34.1}\n' >"$CONFIG"
	_locate "$CONFIG"
	[ "$status" -eq 3 ] || return 1
	printf 'repos:\n  - rev: v0.34.1\n    repo: https://github.com/repbyrepdev/claude-workflow-core\n  - repo: local\n    hooks: []\n' >"$CONFIG"
	_locate "$CONFIG"
	[ "$status" -eq 3 ] || return 1
	printf 'repos:\n  - repo: https://github.com/repbyrepdev/claude-workflow-core\n    rev: ""\n' >"$CONFIG"
	_locate "$CONFIG"
	[ "$status" -eq 3 ] || return 1
	printf 'repos:\n  - repo: https://github.com/repbyrepdev/claude-workflow-core\n    hooks:\n      - id: bash-safety\n  - repo: https://github.com/pre-commit/pre-commit-hooks\n    rev: v4.0.0\n' >"$CONFIG"
	_locate "$CONFIG"
	[ "$status" -eq 3 ] || return 1
	_pin "$CONFIG"
	[ "$status" -eq 1 ] || return 1
	assert_output_contains "could not be located" || return 1
	assert_output_lacks "4.0.0"
}

@test "plugin_pin_names applies the locator's own test to a bare URL (#2664)" {
	run bash -c '. "$1"; plugin_pin_names git@github.com:repbyrepdev/claude-workflow-core.git && plugin_pin_names HTTPS://GitHub.com/RepByRepDev/claude-workflow-core/' _ "$LIB"
	[ "$status" -eq 0 ] || return 1
	run bash -c '. "$1"; plugin_pin_names https://github.com/someone/claude-workflow-core' _ "$LIB"
	[ "$status" -eq 1 ] || return 1
	run bash -c '. "$1"; plugin_pin_names https://github.com/repbyrepdev/claude-workflow-core-fork' _ "$LIB"
	[ "$status" -eq 1 ]
}

@test "a config naming no plugin repo → plugin_pin_locate rc 1, nothing printed (#2664)" {
	printf 'repos:\n  - repo: https://github.com/repbyrepdev/claude-workflow-core-fork\n    rev: v1.0.0\n' >"$CONFIG"
	_locate "$CONFIG"
	[ "$status" -eq 1 ] || return 1
	[ -z "$output" ]
}

@test "the plugin is the repository plugin.json names, not a hardcoded URL (#2664)" {
	_plugin_named "$TEST_TMP/plug" https://github.com/someone/forked-core
	printf 'repos:\n  - repo: https://github.com/someone/forked-core\n    rev: v1.0.0\n' >"$CONFIG"
	_pin "$CONFIG" "$TEST_TMP/plug/_lib/resolve-plugin-pin.sh"
	[ "$status" -eq 0 ] || return 1
	[ "$output" = "1.0.0" ] || return 1
	printf 'repos:\n  - repo: https://github.com/repbyrepdev/claude-workflow-core\n    rev: v1.0.0\n' >"$CONFIG"
	_pin "$CONFIG" "$TEST_TMP/plug/_lib/resolve-plugin-pin.sh"
	[ "$status" -eq 1 ]
}

@test "a consumer's mirrored copy, with no plugin.json beside it, reads the published repository quietly (#2664)" {
	mkdir -p "$TEST_TMP/consumer/.claude/_lib"
	cp "$LIB" "$IDENTITY_LIB" "$TEST_TMP/consumer/.claude/_lib/"
	printf 'repos:\n  - repo: https://github.com/repbyrepdev/claude-workflow-core\n    rev: v0.34.5\n' >"$CONFIG"
	_pin "$CONFIG" "$TEST_TMP/consumer/.claude/_lib/resolve-plugin-pin.sh"
	[ "$status" -eq 0 ] || return 1
	[ "$output" = "0.34.5" ]
}
