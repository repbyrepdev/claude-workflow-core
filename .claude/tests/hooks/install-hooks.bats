#!/usr/bin/env bats
# covers: hooks/install-hooks.sh _lib/hook-limits.sh
#
# (#2678) hooks/install-hooks.sh's own suite. Its cases used to live in
# .claude/tests/scripts/install-hook-launchers.bats, which tests the launcher
# generator; they share its fixture: a fake plugin cache, an isolated
# launcher dir and settings.json, and the generator to write launchers with.

# assert_output_contains / assert_output_lacks: .claude/tests/assert.bash
# (#2631 — a bare [[ ]] cannot fail a test on bash 3.2).
load ../assert

setup() {
	SCRIPT="${BATS_TEST_DIRNAME}/../../../scripts/install-hook-launchers.sh"
	LIB="${BATS_TEST_DIRNAME}/../../../_lib/plugin-cache-resolve.sh"
	[ -x "$SCRIPT" ] || return 1
	[ -f "$LIB" ] || return 1
	command -v jq >/dev/null
	TEST_TMP=$(mktemp -d -t launchers.XXXXXX) || return 1
	export PLUGIN_LAUNCHER_DIR="$TEST_TMP/launchers"
	export CLAUDE_SETTINGS_FILE="$TEST_TMP/settings.json"
	# The cache ROOT already ends in the doubled `claude-workflow-core/
	# claude-workflow-core` segment (that is the real on-disk layout), so
	# PLUGIN_CACHE_ROOT and $CR must be the SAME path. Setting the root one level
	# up made launchers probe `<root>/<ver>/hooks` while the fixture wrote to
	# `<root>/claude-workflow-core/claude-workflow-core/<ver>/hooks`, and the
	# version-pinned regex in the migrator only matches the doubled form anyway.
	export PLUGIN_CACHE_ROOT="$TEST_TMP/cache/claude-workflow-core/claude-workflow-core"
	CR="$PLUGIN_CACHE_ROOT"
	mkdir -p "$CR/0.34.108/hooks"
}

teardown() {
	[ -n "${TEST_TMP:-}" ] && [ -d "$TEST_TMP" ] && [[ $TEST_TMP == */launchers.* ]] && rm -rf "$TEST_TMP"
	return 0
}

_plugin_checkout() { # the repo these tests run from: a real checkout of the plugin
	cd "${BATS_TEST_DIRNAME}/../../.." && pwd -P
}

# --- the two resolvers that WRITE settings.json ---------------------------
# Generating launchers is only half the fix: if register-hook.sh and
# install-hooks.sh keep emitting version-pinned paths, every NEW registration
# re-introduces the exact bug the launchers exist to remove.

@test 'install-hooks.sh registers launcher paths, not its own $BASH_SOURCE dir' {
	"$SCRIPT" --generate
	mkdir -p "$TEST_TMP/home/.claude"
	printf '{}' >"$TEST_TMP/home/.claude/settings.json"
	run env HOME="$TEST_TMP/home" PLUGIN_LAUNCHER_DIR="$PLUGIN_LAUNCHER_DIR" \
		"${BATS_TEST_DIRNAME}/../../../hooks/install-hooks.sh"
	[ "$status" -eq 0 ] || return 1
	# Assert against $PLUGIN_LAUNCHER_DIR, NOT the literal "/plugin-hooks/" —
	# that substring is only in the production default; the fixture overrides
	# the dir, so a literal check silently passes for the wrong reason.
	run jq -r --arg d "$PLUGIN_LAUNCHER_DIR" \
		'[.. | strings | select(startswith($d + "/"))] | length' \
		"$TEST_TMP/home/.claude/settings.json"
	[ "$output" -gt 0 ] || return 1
	# nothing may remain pinned to a concrete cache version
	run jq -r '[.. | strings | select(test("claude-workflow-core/[0-9]+\\.[0-9]+\\.[0-9]+/hooks/"))] | length' \
		"$TEST_TMP/home/.claude/settings.json"
	[ "$output" = "0" ] || return 1
}

@test "install-hooks.sh writes a missing launcher instead of registering its own path (#2659)" {
	rm -rf "$PLUGIN_LAUNCHER_DIR"
	mkdir -p "$TEST_TMP/home/.claude"
	printf '{}' >"$TEST_TMP/home/.claude/settings.json"
	run env HOME="$TEST_TMP/home" PLUGIN_LAUNCHER_DIR="$PLUGIN_LAUNCHER_DIR" \
		"${BATS_TEST_DIRNAME}/../../../hooks/install-hooks.sh"
	[ "$status" -eq 0 ] || return 1
	[ -x "$PLUGIN_LAUNCHER_DIR/task-queue-track.sh" ] || return 1
	# every registration is a launcher; none points into the checkout's hooks/
	run jq -r --arg p "$(_plugin_checkout)/hooks/" \
		'[.hooks[][] | .hooks[]?.command | select(startswith($p))] | length' \
		"$TEST_TMP/home/.claude/settings.json"
	[ "$output" = "0" ] || return 1
	run jq -r --arg d "$PLUGIN_LAUNCHER_DIR/" \
		'[.hooks[][] | .hooks[]?.command | select(startswith($d) | not)] | length' \
		"$TEST_TMP/home/.claude/settings.json"
	[ "$output" = "0" ]
}

@test "install-hooks.sh replaces a registration whose matcher changed, keeps other events (#2659)" {
	"$SCRIPT" --generate
	mkdir -p "$TEST_TMP/home/.claude"
	local l="$PLUGIN_LAUNCHER_DIR/symlink-write-guard.sh"
	# the pre-#2660 shape: no matcher, so it ran on every Read too; plus a copy
	# under another event and a third-party hook that merely shares the name
	printf '{"hooks":{"PreToolUse":[{"hooks":[{"type":"command","command":"%s"},{"type":"command","command":"/opt/other/symlink-write-guard.sh"}]}],"Stop":[{"hooks":[{"type":"command","command":"%s"}]}]}}\n' \
		"$l" "$l" >"$TEST_TMP/home/.claude/settings.json"
	run env HOME="$TEST_TMP/home" PLUGIN_LAUNCHER_DIR="$PLUGIN_LAUNCHER_DIR" \
		"${BATS_TEST_DIRNAME}/../../../hooks/install-hooks.sh"
	[ "$status" -eq 0 ] || return 1
	assert_output_contains "replaced a registration of symlink-write-guard.sh under a stale matcher" || return 1
	# exactly one PreToolUse registration of ours, under the frontmatter matcher
	run jq -r --arg l "$l" '[.hooks.PreToolUse[] | select(any(.hooks[]?; .command == $l)) | .matcher // "<none>"] | join(",")' \
		"$TEST_TMP/home/.claude/settings.json"
	[ "$output" = "$(sed -n 's/^# matcher:[[:space:]]*//p' "$(_plugin_checkout)/hooks/symlink-write-guard.sh" | head -n 1)" ] || return 1
	# the other event's copy and the third-party hook are untouched
	run jq -r '[.hooks.Stop[0].hooks[0].command, (.hooks.PreToolUse[] | .hooks[]? | .command | select(startswith("/opt/other/")))] | join(",")' \
		"$TEST_TMP/home/.claude/settings.json"
	[ "$output" = "$l,/opt/other/symlink-write-guard.sh" ] || return 1
	# and a second run changes nothing
	run env HOME="$TEST_TMP/home" PLUGIN_LAUNCHER_DIR="$PLUGIN_LAUNCHER_DIR" \
		"${BATS_TEST_DIRNAME}/../../../hooks/install-hooks.sh"
	assert_output_contains "0 new registration(s) (already up to date)"
}

@test "install-hooks.sh REFUSES when a launcher cannot be written, settings untouched (#2659)" {
	mkdir -p "$TEST_TMP/home/.claude"
	printf '{}' >"$TEST_TMP/home/.claude/settings.json"
	rm -rf "$PLUGIN_LAUNCHER_DIR"
	: >"$PLUGIN_LAUNCHER_DIR" # a file where the dir should be
	run env HOME="$TEST_TMP/home" PLUGIN_LAUNCHER_DIR="$PLUGIN_LAUNCHER_DIR" \
		"${BATS_TEST_DIRNAME}/../../../hooks/install-hooks.sh"
	[ "$status" -eq 1 ] || return 1
	assert_output_contains "refusing to register its checkout path instead" || return 1
	run cat "$TEST_TMP/home/.claude/settings.json"
	[ "$output" = "{}" ]
}

@test "install-hooks.sh writes a prune even when nothing new is registered (#2659)" {
	# The live #2660 state: everything registered, plus a stale matcher-less
	# entry beside the right one. Only the prune changes the file.
	"$SCRIPT" --generate
	mkdir -p "$TEST_TMP/home/.claude"
	printf '{}' >"$TEST_TMP/home/.claude/settings.json"
	env HOME="$TEST_TMP/home" PLUGIN_LAUNCHER_DIR="$PLUGIN_LAUNCHER_DIR" \
		"${BATS_TEST_DIRNAME}/../../../hooks/install-hooks.sh" >/dev/null || return 1
	local l="$PLUGIN_LAUNCHER_DIR/symlink-write-guard.sh"
	jq --arg l "$l" '.hooks.PreToolUse += [{hooks: [{type: "command", command: $l}]}]' \
		"$TEST_TMP/home/.claude/settings.json" >"$TEST_TMP/s.next" || return 1
	mv "$TEST_TMP/s.next" "$TEST_TMP/home/.claude/settings.json"
	run env HOME="$TEST_TMP/home" PLUGIN_LAUNCHER_DIR="$PLUGIN_LAUNCHER_DIR" \
		"${BATS_TEST_DIRNAME}/../../../hooks/install-hooks.sh"
	[ "$status" -eq 0 ] || return 1
	assert_output_contains "0 new registration(s), 1 stale-matcher registration(s) replaced" || return 1
	run jq -r --arg l "$l" '[.hooks.PreToolUse[] | select(has("matcher") | not) | .hooks[] | select(.command == $l)] | length' \
		"$TEST_TMP/home/.claude/settings.json"
	[ "$output" = "0" ]
}

@test "install-hooks.sh sets the limits of the headers, on entries it finds too (#2720)" {
	"$SCRIPT" --generate
	mkdir -p "$TEST_TMP/home/.claude"
	local settings="$TEST_TMP/home/.claude/settings.json" l="$PLUGIN_LAUNCHER_DIR/skill-bypass-guard.sh"
	local installer="${BATS_TEST_DIRNAME}/../../../hooks/install-hooks.sh"
	printf '{}' >"$settings"
	env HOME="$TEST_TMP/home" PLUGIN_LAUNCHER_DIR="$PLUGIN_LAUNCHER_DIR" "$installer" >/dev/null || return 1
	run jq -c --arg l "$l" '[.hooks.PreToolUse[].hooks[] | select(.command == $l) | [.timeout, .onFailure]]' "$settings"
	[ "$output" = '[[30,"block"]]' ] || return 1
	# only the limits are off: they are put right, and nothing is added
	jq --arg l "$l" '(.hooks.PreToolUse[].hooks[] | select(.command == $l)) |= (.timeout = 5 | del(.onFailure))' \
		"$settings" >"$TEST_TMP/s.next" || return 1
	mv "$TEST_TMP/s.next" "$settings"
	run env HOME="$TEST_TMP/home" PLUGIN_LAUNCHER_DIR="$PLUGIN_LAUNCHER_DIR" "$installer"
	[ "$status" -eq 0 ] || return 1
	assert_output_contains "limits set: skill-bypass-guard.sh (PreToolUse" || return 1
	run jq -c --arg l "$l" '[.hooks.PreToolUse[].hooks[] | select(.command == $l) | [.timeout, .onFailure]]' "$settings"
	[ "$output" = '[[30,"block"]]' ]
}

@test "a header with a limit that cannot be meant stops it, settings untouched (#2720)" {
	local own="$TEST_TMP/repo/.claude" src="${BATS_TEST_DIRNAME}/../../.."
	mkdir -p "$own/hooks" "$own/_lib" "$TEST_TMP/home/.claude"
	cp "$src/hooks/install-hooks.sh" "$own/hooks/"
	cp "$src/_lib/event-frontmatter.sh" "$src/_lib/hook-limits.sh" "$src/_lib/plugin-cache-resolve.sh" "$own/_lib/"
	printf '#!/bin/bash\nset -u\n# event: Stop\n# timeout: 60\nexit 0\n' >"$own/hooks/mine.sh"
	chmod +x "$own/hooks/mine.sh"
	printf '{}' >"$TEST_TMP/home/.claude/settings.json"
	run env HOME="$TEST_TMP/home" "$own/hooks/install-hooks.sh"
	[ "$status" -eq 0 ] || return 1
	run jq -c '[.hooks.Stop[].hooks[] | [.command, .timeout]]' "$TEST_TMP/home/.claude/settings.json"
	[ "$output" = "[[\"$own/hooks/mine.sh\",60]]" ] || return 1

	printf '{}' >"$TEST_TMP/home/.claude/settings.json"
	sed -i.bak 's/^# timeout: 60$/# timeout: 6000/' "$own/hooks/mine.sh"
	run env HOME="$TEST_TMP/home" "$own/hooks/install-hooks.sh"
	[ "$status" -eq 1 ] || return 1
	assert_output_contains "'# timeout: 6000' is not a number of seconds from 1 to 600" || return 1
	[ "$(cat "$TEST_TMP/home/.claude/settings.json")" = "{}" ]
}
