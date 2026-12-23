#!/usr/bin/env bats
# covers: scripts/register-hook.sh _lib/hook-limits.sh
#
# Regression tests for register-hook.sh (#68 + #69). Covers arg parsing,
# frontmatter discovery, idempotent register/unregister, drift --check,
# and dry-run preview.

setup() {
	SCRIPT="${BATS_TEST_DIRNAME}/../../../scripts/register-hook.sh"
	TEST_TMP=$(mktemp -d -t register-hook.XXXXXX) || {
		echo "FATAL: mktemp -d failed" >&2
		return 1
	}
	# Isolated settings.json + isolated hook directory per test
	export CLAUDE_SETTINGS_FILE="$TEST_TMP/settings.json"
	echo '{}' >"$CLAUDE_SETTINGS_FILE"
	# Isolated launcher dir for EVERY test, set once here rather than exported
	# per-test: registration resolves onto a launcher when one exists, so without
	# isolation a test would depend on the developer's real ~/.claude launcher
	# dir. Hoisting it also avoids SC2030/SC2031 (each @test is a subshell, so a
	# per-test export is local to it and shellcheck flags the pattern).
	export PLUGIN_LAUNCHER_DIR="$TEST_TMP/launchers"
	mkdir -p "$PLUGIN_LAUNCHER_DIR"
}

teardown() {
	unset CLAUDE_SETTINGS_FILE
	if [ -n "${TEST_TMP:-}" ] && [ -d "$TEST_TMP" ] && [[ $TEST_TMP == */register-hook.* ]]; then
		rm -rf "$TEST_TMP"
	fi
}

# assert_output_contains / assert_output_lacks and WHY they exist:
# .claude/tests/assert.bash (#2631 — a bare [[ ]] cannot fail on bash 3.2).
load ../assert

# --- arg parsing ------------------------------------------------------

@test "register-hook.sh exists and is executable" {
	[ -x "$SCRIPT" ]
}

@test "--help shows usage" {
	run "$SCRIPT" --help
	[ "$status" -eq 0 ]
	[[ $output == *"register/unregister"* ]] || return 1
	[[ $output == *"# event:"* ]] || return 1
	[[ $output == *"Exit codes"* ]]
}

@test "unknown flag rejected with exit 2" {
	run "$SCRIPT" --bogus
	[ "$status" -eq 2 ]
	[[ $output == *"unknown flag"* ]]
}

@test "--unregister without value rejected with exit 2" {
	run "$SCRIPT" --unregister
	[ "$status" -eq 2 ]
	[[ $output == *"requires a hook path"* ]]
}

@test "no hook paths supplied refused with exit 2" {
	run "$SCRIPT"
	[ "$status" -eq 2 ]
	[[ $output == *"no hook paths supplied"* ]]
}

@test "non-existent hook path refused with exit 2" {
	run "$SCRIPT" hooks/does-not-exist.sh
	[ "$status" -eq 2 ]
	[[ $output == *"hook file not found"* ]]
}

# --- frontmatter parsing + register ----------------------------------

@test "register hook with event-only frontmatter" {
	run "$SCRIPT" hooks/cr-auto-parse-poll.sh
	[ "$status" -eq 0 ]
	[[ $output == *"event=SessionStart"* ]] || return 1
	# Verify settings.json has the entry.
	# (#2536) Assert the BASENAME, not a `hooks/<name>.sh` substring: the command
	# is now a version-agnostic launcher (`<launcher-dir>/<name>.sh`) whenever one
	# exists, and only falls back to a `…/hooks/<name>.sh` path when it does not.
	# The old substring encoded the version-pinned contract this change removes.
	registered=$(jq -r '.hooks.SessionStart[0].hooks[0].command' "$CLAUDE_SETTINGS_FILE")
	# `|| return 1`: bats has no set -e, so this middle assertion would otherwise
	# be masked by the `[ -x ]` that follows it (CR-in-CI #2540).
	[[ $registered == */cr-auto-parse-poll.sh ]] || return 1
	# whichever form it took, it must point at something real
	[ -x "$registered" ] || return 1
}

@test "register hook with event + matcher frontmatter" {
	want="Bash|Monitor|mcp__terminal__run_in_terminal|Write|Edit|MultiEdit|NotebookEdit"
	run "$SCRIPT" hooks/symlink-write-guard.sh
	[ "$status" -eq 0 ]
	[[ $output == *"matcher=$want"* ]] || return 1
	matcher=$(jq -r '.hooks.PreToolUse[0].matcher' "$CLAUDE_SETTINGS_FILE")
	[ "$matcher" = "$want" ]
}

@test "register hook with packed 'PreToolUse Bash' event splits to event + matcher" {
	mkdir -p "$TEST_TMP/packed/hooks"
	cd "$TEST_TMP/packed" || return 1
	git init -q
	printf '#!/bin/bash\n# event: PreToolUse Bash\nexit 0\n' >hooks/packed.sh
	chmod +x hooks/packed.sh
	run "$SCRIPT" hooks/packed.sh
	[ "$status" -eq 0 ]
	[[ $output == *"event=PreToolUse"* ]] || return 1
	[[ $output == *"matcher=Bash"* ]]
}

@test "idempotent: re-registering same hook doesn't duplicate" {
	"$SCRIPT" hooks/cr-auto-parse-poll.sh
	"$SCRIPT" hooks/cr-auto-parse-poll.sh
	count=$(jq '.hooks.SessionStart[0].hooks | length' "$CLAUDE_SETTINGS_FILE")
	[ "$count" = "1" ]
}

@test "registering 2 different hooks under same matcher coexists" {
	# Register one from the plugin repo
	cd "${BATS_TEST_DIRNAME}/../../.."
	"$SCRIPT" hooks/cr-auto-parse-poll.sh
	# Set up a 2nd fake hook in its own git repo + register from there
	mkdir -p "$TEST_TMP/repo/hooks"
	cd "$TEST_TMP/repo" || return 1
	git init -q
	git config user.email "test@test"
	git config user.name "test"
	cat >hooks/test-sessionstart.sh <<-'EOF'
		#!/bin/bash
		set -euo pipefail
		# event: SessionStart
		echo "test"
	EOF
	chmod +x hooks/test-sessionstart.sh
	git add . >/dev/null
	git commit -q -m "initial"
	"$SCRIPT" hooks/test-sessionstart.sh
	count=$(jq '.hooks.SessionStart[0].hooks | length' "$CLAUDE_SETTINGS_FILE")
	[ "$count" = "2" ]
}

# --- unregister -------------------------------------------------------

@test "--unregister removes the entry" {
	"$SCRIPT" hooks/cr-auto-parse-poll.sh
	"$SCRIPT" --unregister hooks/cr-auto-parse-poll.sh
	count=$(jq '.hooks.SessionStart // [] | length' "$CLAUDE_SETTINGS_FILE")
	[ "$count" = "0" ]
}

@test "--unregister on never-registered hook is a no-op (idempotent)" {
	run "$SCRIPT" --unregister hooks/cr-auto-parse-poll.sh
	[ "$status" -eq 0 ]
	[[ $output == *"no-op"* ]]
}

@test "--unregister does NOT delete a same-named hook from an unrelated path (#2540)" {
	# Basename-only matching over-matches: an operator's own hook that merely
	# shares a filename lives in a path we do not own, and unregister must not
	# reach into the global settings.json and delete it. Only paths under the
	# launcher dir, or legacy `…/hooks/<name>.sh` pinned paths, are ours.
	printf '#!/usr/bin/env bash\nexit 0\n' >"$PLUGIN_LAUNCHER_DIR/cr-auto-parse-poll.sh"
	chmod +x "$PLUGIN_LAUNCHER_DIR/cr-auto-parse-poll.sh"
	"$SCRIPT" hooks/cr-auto-parse-poll.sh
	# Add a FOREIGN registration with the SAME basename, under a path we don't own.
	local foreign="$TEST_TMP/my-own-tools/cr-auto-parse-poll.sh"
	mkdir -p "$TEST_TMP/my-own-tools"
	printf '#!/usr/bin/env bash\nexit 0\n' >"$foreign"
	chmod +x "$foreign"
	jq --arg f "$foreign" \
		'.hooks.SessionStart[0].hooks += [{type:"command",command:$f}]' \
		"$CLAUDE_SETTINGS_FILE" >"$TEST_TMP/s.json"
	mv "$TEST_TMP/s.json" "$CLAUDE_SETTINGS_FILE"
	run "$SCRIPT" --unregister hooks/cr-auto-parse-poll.sh
	[ "$status" -eq 0 ] || return 1
	# ours is gone…
	run jq -r '[.hooks.SessionStart[]?.hooks[]?.command] | map(select(test("/launchers/"))) | length' "$CLAUDE_SETTINGS_FILE"
	[ "$status" -eq 0 ] || return 1 # jq itself must succeed, not just match
	[ "$output" = "0" ] || return 1
	# …and the FOREIGN one survives untouched
	run jq -r --arg f "$foreign" '[.hooks.SessionStart[]?.hooks[]?.command] | map(select(. == $f)) | length' "$CLAUDE_SETTINGS_FILE"
	[ "$status" -eq 0 ] || return 1 # jq itself must succeed, not just match
	[ "$output" = "1" ] || {
		echo "foreign same-named hook was wrongly deleted"
		return 1
	}
}

@test "--unregister run FROM A CONSUMER repo spares that consumer's hooks/ (#2540)" {
	# REPO_ROOT resolves from the CALLER's cwd, so keying "plugin-owned" on it
	# meant running this script from a consumer repo made THAT repo's hooks/ dir
	# look like ours — and unregister would delete the consumer's own
	# same-basename registration from the GLOBAL settings.json. Ownership must be
	# derived from the script's own location (PLUGIN_ROOT via BASH_SOURCE).
	printf '#!/usr/bin/env bash\nexit 0\n' >"$PLUGIN_LAUNCHER_DIR/cr-auto-parse-poll.sh"
	chmod +x "$PLUGIN_LAUNCHER_DIR/cr-auto-parse-poll.sh"
	"$SCRIPT" hooks/cr-auto-parse-poll.sh
	# Build a CONSUMER repo with a same-named hook and register it by hand.
	local consumer="$TEST_TMP/consumer"
	mkdir -p "$consumer/hooks"
	printf '#!/usr/bin/env bash\nexit 0\n' >"$consumer/hooks/cr-auto-parse-poll.sh"
	chmod +x "$consumer/hooks/cr-auto-parse-poll.sh"
	(cd "$consumer" && git init -q && git config user.email t@t && git config user.name t)
	# Register the PHYSICAL path. On macOS $TMPDIR is /var/... while
	# `git rev-parse --show-toplevel` (and pwd -P) return /private/var/..., so a
	# registration written with the logical path can never string-match the
	# script's resolved root — the comparison would be vacuously false and this
	# test would pass no matter what the code does. Mutation testing caught
	# exactly that: swapping PLUGIN_ROOT back to REPO_ROOT left the suite green.
	local consumer_phys
	consumer_phys=$(cd "$consumer" && pwd -P)
	jq --arg c "$consumer_phys/hooks/cr-auto-parse-poll.sh" \
		'.hooks.SessionStart[0].hooks += [{type:"command",command:$c}]' \
		"$CLAUDE_SETTINGS_FILE" >"$TEST_TMP/s.json"
	mv "$TEST_TMP/s.json" "$CLAUDE_SETTINGS_FILE"
	# Invoke the plugin's script FROM INSIDE the consumer repo.
	run bash -c "cd '$consumer' && '$SCRIPT' --unregister hooks/cr-auto-parse-poll.sh"
	[ "$status" -eq 0 ] || return 1
	# the CONSUMER's own hook must survive
	run jq -r --arg c "$consumer_phys/hooks/cr-auto-parse-poll.sh" \
		'[.hooks.SessionStart[]?.hooks[]?.command] | map(select(. == $c)) | length' "$CLAUDE_SETTINGS_FILE"
	[ "$status" -eq 0 ] || return 1
	[ "$output" = "1" ] || {
		echo "consumer's own hooks/ registration was wrongly deleted"
		return 1
	}
}

@test "--unregister spares a THIRD-PARTY tool that also uses a hooks/ dir (#2540)" {
	# A bare `/hooks/` test is not "plugin-owned": plenty of tools keep their own
	# hooks/ directory. Only the doubled plugin-cache segment + semver (the shape
	# install-hook-launchers.sh migrates) counts as legacy-ours.
	printf '#!/usr/bin/env bash\nexit 0\n' >"$PLUGIN_LAUNCHER_DIR/cr-auto-parse-poll.sh"
	chmod +x "$PLUGIN_LAUNCHER_DIR/cr-auto-parse-poll.sh"
	"$SCRIPT" hooks/cr-auto-parse-poll.sh
	local third="$TEST_TMP/some-other-tool/hooks/cr-auto-parse-poll.sh"
	local ours_legacy="$TEST_TMP/c/claude-workflow-core/claude-workflow-core/0.34.108/hooks/cr-auto-parse-poll.sh"
	mkdir -p "$(dirname "$third")" "$(dirname "$ours_legacy")"
	jq --arg t "$third" --arg o "$ours_legacy" \
		'.hooks.SessionStart[0].hooks += [{type:"command",command:$t},{type:"command",command:$o}]' \
		"$CLAUDE_SETTINGS_FILE" >"$TEST_TMP/s.json"
	mv "$TEST_TMP/s.json" "$CLAUDE_SETTINGS_FILE"
	run "$SCRIPT" --unregister hooks/cr-auto-parse-poll.sh
	[ "$status" -eq 0 ] || return 1
	# the THIRD-PARTY hooks/ path must survive — it is not ours
	run jq -r --arg t "$third" '[.hooks.SessionStart[]?.hooks[]?.command] | map(select(. == $t)) | length' "$CLAUDE_SETTINGS_FILE"
	[ "$status" -eq 0 ] || return 1 # jq itself must succeed, not just match
	[ "$output" = "1" ] || {
		echo "third-party hooks/ path was wrongly deleted"
		return 1
	}
	# our LEGACY version-pinned plugin-cache path must be removed
	run jq -r --arg o "$ours_legacy" '[.hooks.SessionStart[]?.hooks[]?.command] | map(select(. == $o)) | length' "$CLAUDE_SETTINGS_FILE"
	[ "$status" -eq 0 ] || return 1 # jq itself must succeed, not just match
	[ "$output" = "0" ] || {
		echo "our legacy pinned path was NOT removed"
		return 1
	}
}

@test "--unregister removes a launcher-based entry even after the launcher is GC'd (#2540)" {
	# Regression: _unregister_one matched the RESOLVED command path. Once a
	# launcher is pruned, _resolve_hook_command returns a version-pinned fallback
	# that no longer equals the registered launcher path, so unregister silently
	# no-oped and left a stale registration active. Match by BASENAME instead.
	# `|| return 1` on each assertion — bats has no set -e, middle checks must abort.
	# a real, executable launcher so register resolves ONTO it
	printf '#!/usr/bin/env bash\nexit 0\n' >"$PLUGIN_LAUNCHER_DIR/cr-auto-parse-poll.sh"
	chmod +x "$PLUGIN_LAUNCHER_DIR/cr-auto-parse-poll.sh"
	run "$SCRIPT" hooks/cr-auto-parse-poll.sh
	[ "$status" -eq 0 ] || return 1
	# the registered command must be the launcher path (proves the setup is real)
	run jq -r '.hooks.SessionStart[0].hooks[0].command' "$CLAUDE_SETTINGS_FILE"
	[ "$status" -eq 0 ] || return 1 # jq itself must succeed, not just match
	[[ $output == "$PLUGIN_LAUNCHER_DIR/cr-auto-parse-poll.sh" ]] || return 1
	# GC the launcher — _resolve_hook_command can now only return the fallback
	rm -f "$PLUGIN_LAUNCHER_DIR/cr-auto-parse-poll.sh"
	# Assert the unregister itself SUCCEEDED before trusting the count below — a
	# non-zero exit with an unchanged settings.json would otherwise read as a pass
	# via the count assertion alone (CR-in-CI #2540).
	run "$SCRIPT" --unregister hooks/cr-auto-parse-poll.sh
	[ "$status" -eq 0 ] || return 1
	# Parenthesize so BOTH a missing key AND an existing empty array yield 0 —
	# `.hooks.SessionStart // [] | length` without parens is fine in jq (// binds
	# tighter than |), but the explicit group documents intent and is robust to a
	# future filter change (CR-in-CI #2540).
	count=$(jq '(.hooks.SessionStart // []) | length' "$CLAUDE_SETTINGS_FILE")
	[ "$count" = "0" ] || return 1
}

# --- --all-auto-register ----------------------------------------------

@test "--all-auto-register registers exactly the hooks that declare it" {
	# Against the headers, not a list of names: one kept here went stale twice.
	run "$SCRIPT" --all-auto-register
	[ "$status" -eq 0 ]
	want=$(cd "${BATS_TEST_DIRNAME}/../../../hooks" && grep -l '^# auto-register: true' ./*.sh | sed 's|.*/||' | sort)
	got=$(jq -r '.hooks[][].hooks[].command' "$CLAUDE_SETTINGS_FILE" | sed 's|.*/||' | sort)
	[ -n "$want" ]
	[ "$got" = "$want" ]
}

# --- --dry-run --------------------------------------------------------

@test "--dry-run does not modify settings.json" {
	checksum_before=$(shasum -a 256 "$CLAUDE_SETTINGS_FILE" | awk '{print $1}')
	run "$SCRIPT" --dry-run hooks/cr-auto-parse-poll.sh
	[ "$status" -eq 0 ]
	[[ $output == *"[dry-run]"* ]] || return 1
	checksum_after=$(shasum -a 256 "$CLAUDE_SETTINGS_FILE" | awk '{print $1}')
	[ "$checksum_before" = "$checksum_after" ]
}

# --- --check (drift detection) ---------------------------------------

@test "--check clean returns 0 (all sentinel hooks registered + no orphans)" {
	# Must register every hook with `# auto-register: true` to be clean.
	"$SCRIPT" --all-auto-register
	run "$SCRIPT" --check
	[ "$status" -eq 0 ]
	[[ $output == *"drift=0"* ]]
}

@test "--check detects orphaned settings ref (file missing)" {
	# Manually inject a ref to a non-existent hook
	jq '.hooks = {"SessionStart": [{"matcher":"","hooks":[{"type":"command","command":"/tmp/hooks/ghost.sh"}]}]}' \
		"$CLAUDE_SETTINGS_FILE" >"$CLAUDE_SETTINGS_FILE.tmp"
	mv "$CLAUDE_SETTINGS_FILE.tmp" "$CLAUDE_SETTINGS_FILE"
	run "$SCRIPT" --check
	[ "$status" -eq 1 ]
	[[ $output == *"ghost.sh"* ]] || return 1
	[[ $output == *"does not exist"* ]]
}

# --- error handling ---------------------------------------------------

@test "malformed settings.json refused with exit 3" {
	echo 'not json' >"$CLAUDE_SETTINGS_FILE"
	run "$SCRIPT" hooks/cr-auto-parse-poll.sh
	[ "$status" -eq 3 ]
	[[ $output == *"malformed JSON"* ]]
}

@test "register preserves pre-existing hooks under different events" {
	# Pre-populate with an unrelated hook entry (e.g. PostToolUse)
	jq '.hooks = {"PostToolUse": [{"matcher":"","hooks":[{"type":"command","command":"/x/sibling.sh"}]}]}' \
		"$CLAUDE_SETTINGS_FILE" >"$CLAUDE_SETTINGS_FILE.tmp"
	mv "$CLAUDE_SETTINGS_FILE.tmp" "$CLAUDE_SETTINGS_FILE"
	"$SCRIPT" hooks/cr-auto-parse-poll.sh
	# Both should coexist
	[ "$(jq -r '.hooks.PostToolUse[0].hooks[0].command' "$CLAUDE_SETTINGS_FILE")" = "/x/sibling.sh" ]
	[[ $(jq -r '.hooks.SessionStart[0].hooks[0].command' "$CLAUDE_SETTINGS_FILE") == *"cr-auto-parse-poll.sh"* ]]
}

@test "--check detects unregistered auto-register hook (bidirectional drift)" {
	# Plugin has monitor-misuse-block.sh with auto-register:true; with
	# empty settings.json, --check should flag the unregistered direction.
	echo '{}' >"$CLAUDE_SETTINGS_FILE"
	run "$SCRIPT" --check
	[ "$status" -eq 1 ]
	[[ $output == *"monitor-misuse-block.sh"* ]] || return 1
	[[ $output == *"not in settings.json"* ]]
}

@test "register-hook handles paths with embedded spaces" {
	# jq's --arg should round-trip arbitrary strings; verify with a
	# space-containing fixture path.
	mkdir -p "$TEST_TMP/repo with space/hooks"
	cd "$TEST_TMP/repo with space" || return 1
	git init -q
	git config user.email "test@test"
	git config user.name "test"
	cat >hooks/spaced.sh <<-'EOF'
		#!/bin/bash
		set -euo pipefail
		# event: SessionStart
		echo "spaced"
	EOF
	chmod +x hooks/spaced.sh
	git add . >/dev/null
	git commit -q -m "initial"
	"$SCRIPT" hooks/spaced.sh
	cmd=$(jq -r '.hooks.SessionStart[0].hooks[0].command' "$CLAUDE_SETTINGS_FILE")
	[[ $cmd == *"repo with space/hooks/spaced.sh" ]]
}

@test "frontmatter with trailing whitespace stripped (silent-mismatch guard)" {
	mkdir -p "$TEST_TMP/repo/hooks"
	cd "$TEST_TMP/repo" || return 1
	git init -q
	git config user.email "test@test"
	git config user.name "test"
	# Trailing space after event name — must be stripped
	printf '#!/bin/bash\nset -euo pipefail\n# event: SessionStart   \necho ok\n' >hooks/trail.sh
	chmod +x hooks/trail.sh
	git add . >/dev/null
	git commit -q -m "initial"
	"$SCRIPT" hooks/trail.sh
	# Key in settings.json should be exactly "SessionStart" (no trailing whitespace)
	[ -n "$(jq -r '.hooks.SessionStart // null' "$CLAUDE_SETTINGS_FILE")" ]
	# Verify the trailing-whitespace key was NOT created
	[ "$(jq -r '.hooks | keys[]' "$CLAUDE_SETTINGS_FILE" | grep -c 'SessionStart$')" = "1" ]
}

@test "--check on malformed settings.json refused with exit 3" {
	echo 'not json' >"$CLAUDE_SETTINGS_FILE"
	run "$SCRIPT" --check
	[ "$status" -eq 3 ]
	[[ $output == *"malformed JSON"* ]]
}

@test "missing settings.json is created with empty hooks" {
	rm -f "$CLAUDE_SETTINGS_FILE"
	run "$SCRIPT" hooks/cr-auto-parse-poll.sh
	[ "$status" -eq 0 ]
	[ -f "$CLAUDE_SETTINGS_FILE" ]
	[[ $(jq -r '.hooks.SessionStart[0].hooks[0].command' "$CLAUDE_SETTINGS_FILE") == *"cr-auto-parse-poll.sh"* ]]
}

@test "hook with no '# event:' frontmatter refused" {
	# Need a git repo so the script's REPO_ROOT resolve doesn't fail.
	mkdir -p "$TEST_TMP/repo/hooks"
	cd "$TEST_TMP/repo" || return 1
	git init -q
	git config user.email "test@test"
	git config user.name "test"
	cat >hooks/no-event.sh <<-'EOF'
		#!/bin/bash
		# this hook has no event declaration
		echo "x"
	EOF
	chmod +x hooks/no-event.sh
	git add . >/dev/null
	git commit -q -m "initial"
	run "$SCRIPT" hooks/no-event.sh
	[ "$status" -eq 2 ]
	[[ $output == *"no '# event:' frontmatter"* ]]
}

# --- a hook whose matcher changed (#2659) ---------------------------------

# The hook's `# matcher:` as its frontmatter declares it today, so a later
# matcher edit does not break tests whose behavior it did not change.
_frontmatter_matcher() { # $1 = hook basename
	sed -n 's/^# matcher:[[:space:]]*//p' "${BATS_TEST_DIRNAME}/../../../hooks/$1" | head -n 1
}

@test "re-registering after a matcher change REPLACES the stale entry in that event (#2659)" {
	# symlink-write-guard was registered before #2660 gave it a `# matcher:`.
	# Re-registering added the matcher entry and KEPT the matcher-less one, so
	# the guard ran twice on the tools it should check and still on every Read.
	local l="$PLUGIN_LAUNCHER_DIR/symlink-write-guard.sh" want
	want=$(_frontmatter_matcher symlink-write-guard.sh) || return 1
	printf '{"hooks":{"PreToolUse":[{"hooks":[{"type":"command","command":"%s"},{"type":"command","command":"/opt/other/symlink-write-guard.sh"}]}],"Stop":[{"hooks":[{"type":"command","command":"%s"}]}]}}\n' \
		"$l" "$l" >"$CLAUDE_SETTINGS_FILE"
	run "$SCRIPT" hooks/symlink-write-guard.sh
	[ "$status" -eq 0 ] || return 1
	# one PreToolUse registration of ours, under the frontmatter matcher
	run jq -r --arg l "$l" '[.hooks.PreToolUse[] | select(any(.hooks[]?; .command == $l)) | .matcher // "<none>"] | join(",")' "$CLAUDE_SETTINGS_FILE"
	[ "$output" = "$want" ] || return 1
	# a third-party hook that merely shares the name is not ours: kept
	run jq -r '[.hooks.PreToolUse[] | .hooks[]? | .command | select(startswith("/opt/other/"))] | length' "$CLAUDE_SETTINGS_FILE"
	[ "$output" = "1" ] || return 1
	# a registration under ANOTHER event was put there on purpose: kept
	run jq -r '.hooks.Stop[0].hooks[0].command' "$CLAUDE_SETTINGS_FILE"
	[ "$output" = "$l" ]
}

@test "a consumer's own hook that shares a plugin hook's name never evicts the plugin's entry (#2659)" {
	local l="$PLUGIN_LAUNCHER_DIR/real-hook.sh"
	printf '{"hooks":{"PreToolUse":[{"matcher":"Edit","hooks":[{"type":"command","command":"%s"}]}]}}\n' "$l" >"$CLAUDE_SETTINGS_FILE"
	# The plugin's launcher of that name EXISTS — the normal case. The consumer's
	# hook then registers AS that launcher, and a prune would delete the
	# plugin's entry under its own matcher (reported in review, round 1).
	printf '#!/bin/bash\nexit 0\n' >"$l"
	chmod +x "$l"
	mkdir -p "$TEST_TMP/consumer/hooks"
	printf '#!/bin/bash\n# event: PreToolUse\n# matcher: Bash\nexit 0\n' >"$TEST_TMP/consumer/hooks/real-hook.sh"
	chmod +x "$TEST_TMP/consumer/hooks/real-hook.sh"
	(cd "$TEST_TMP/consumer" && git init -q) || return 1
	run bash -c 'cd "$1" && "$2" hooks/real-hook.sh' _ "$TEST_TMP/consumer" "$SCRIPT"
	[ "$status" -eq 0 ] || return 1
	# git reports the PHYSICAL top level (/private/var/... on macOS)
	local c
	c=$(cd "$TEST_TMP/consumer" && pwd -P) || return 1
	# the plugin-owned Edit entry survives beside the consumer's Bash entry
	run jq -r '[.hooks.PreToolUse[] | "\(.matcher)=\(.hooks[0].command)"] | join(" ")' "$CLAUDE_SETTINGS_FILE"
	[ "$output" = "Edit=$l Bash=$l" ] || [ "$output" = "Edit=$l Bash=$c/hooks/real-hook.sh" ]
}

@test "a launcher that cannot be written REFUSES the registration — no checkout path instead (#2659)" {
	printf '{}' >"$CLAUDE_SETTINGS_FILE"
	# a FILE where the launcher dir should be: nothing can be written under it
	rm -rf "$PLUGIN_LAUNCHER_DIR"
	: >"$PLUGIN_LAUNCHER_DIR"
	run "$SCRIPT" hooks/task-queue-track.sh
	[ "$status" -eq 3 ] || return 1
	assert_output_contains "refusing to register its checkout path instead" || return 1
	# settings.json is untouched
	run cat "$CLAUDE_SETTINGS_FILE"
	[ "$output" = "{}" ]
}

@test "the stale-matcher prune keeps other hooks in a shared group, and an untouched empty group (#2659)" {
	local l="$PLUGIN_LAUNCHER_DIR/symlink-write-guard.sh"
	printf '{"hooks":{"PreToolUse":[{"hooks":[{"type":"command","command":"/opt/x/keep-me.sh"},{"type":"command","command":"%s"}]},{"matcher":"Edit","hooks":[]}]}}\n' "$l" >"$CLAUDE_SETTINGS_FILE"
	run "$SCRIPT" hooks/symlink-write-guard.sh
	[ "$status" -eq 0 ] || return 1
	# the shared group lost only our stale entry
	run jq -r '[.hooks.PreToolUse[] | select(has("matcher") | not) | .hooks[].command] | join(",")' "$CLAUDE_SETTINGS_FILE"
	[ "$output" = "/opt/x/keep-me.sh" ] || return 1
	# an empty group this run did not empty is not ours to drop
	run jq -r '[.hooks.PreToolUse[] | select(.matcher == "Edit")] | length' "$CLAUDE_SETTINGS_FILE"
	[ "$output" = "1" ]
}

@test "a stale matcher ALONE in its group: the emptied group goes too (#2659)" {
	local l="$PLUGIN_LAUNCHER_DIR/symlink-write-guard.sh" want
	want=$(_frontmatter_matcher symlink-write-guard.sh) || return 1
	printf '{"hooks":{"PreToolUse":[{"matcher":"Bash|Write","hooks":[{"type":"command","command":"%s"}]}]}}\n' "$l" >"$CLAUDE_SETTINGS_FILE"
	run "$SCRIPT" hooks/symlink-write-guard.sh
	[ "$status" -eq 0 ] || return 1
	run jq -r '[.hooks.PreToolUse[] | .matcher] | join(",")' "$CLAUDE_SETTINGS_FILE"
	[ "$output" = "$want" ]
}

@test "ANOTHER copy of the plugin registering this checkout still writes a launcher (#2659)" {
	# The cache's copy (or main's, run in a worktree) is not this checkout's
	# own script. Deciding "is this the plugin?" by which copy runs sent those
	# registrations down the consumer branch, onto the checkout path.
	local copy="$TEST_TMP/copy" plugin
	plugin=$(cd "${BATS_TEST_DIRNAME}/../../.." && pwd -P)
	mkdir -p "$copy"
	cp -R "$plugin/scripts" "$plugin/_lib" "$plugin/.claude-plugin" "$copy/"
	printf '{}' >"$CLAUDE_SETTINGS_FILE"
	run bash -c 'cd "$1" && "$2/scripts/register-hook.sh" hooks/task-queue-track.sh' _ "$plugin" "$copy"
	[ "$status" -eq 0 ] || return 1
	run jq -r '.hooks.PostToolUse[0].hooks[0].command' "$CLAUDE_SETTINGS_FILE"
	[ "$output" = "$PLUGIN_LAUNCHER_DIR/task-queue-track.sh" ]
}

@test "registering through the .claude/scripts symlink still writes a launcher (#2659)" {
	# <checkout>/.claude/scripts -> ../scripts: the script's logical `..` is
	# <checkout>/.claude, which used to make the checkout look like a consumer.
	local co="$TEST_TMP/co" plugin
	plugin=$(cd "${BATS_TEST_DIRNAME}/../../.." && pwd -P)
	mkdir -p "$co/hooks" "$co/.claude"
	cp -R "$plugin/scripts" "$plugin/_lib" "$plugin/.claude-plugin" "$co/"
	cp "$plugin/hooks/task-queue-track.sh" "$co/hooks/"
	ln -s ../scripts "$co/.claude/scripts"
	(cd "$co" && git init -q) || return 1
	printf '{}' >"$CLAUDE_SETTINGS_FILE"
	run bash -c 'cd "$1" && .claude/scripts/register-hook.sh hooks/task-queue-track.sh' _ "$co"
	[ "$status" -eq 0 ] || return 1
	run jq -r '.hooks.PostToolUse[0].hooks[0].command' "$CLAUDE_SETTINGS_FILE"
	[ "$output" = "$PLUGIN_LAUNCHER_DIR/task-queue-track.sh" ]
}

@test "registering a hook no installed version ships yet WARNS that its launcher allows every call (#2659)" {
	printf '{}' >"$CLAUDE_SETTINGS_FILE"
	mkdir -p "$TEST_TMP/empty-cache"
	run env PLUGIN_CACHE_ROOT="$TEST_TMP/empty-cache" "$SCRIPT" hooks/task-queue-track.sh
	[ "$status" -eq 0 ] || return 1
	assert_output_contains "WARN: no installed plugin version ships hooks/task-queue-track.sh yet" || return 1
	assert_output_contains "allows every call"
}

@test "a stale or non-executable launcher is rewritten on registration (#2659)" {
	printf '{}' >"$CLAUDE_SETTINGS_FILE"
	local l="$PLUGIN_LAUNCHER_DIR/task-queue-track.sh" lib
	lib="${BATS_TEST_DIRNAME}/../../../_lib/plugin-cache-resolve.sh"
	# an outdated body
	printf '#!/bin/bash\nexit 0\n' >"$l"
	chmod +x "$l"
	run "$SCRIPT" hooks/task-queue-track.sh
	[ "$status" -eq 0 ] || return 1
	run bash -c '. "$1" && pcr_launcher_current task-queue-track.sh' _ "$lib"
	[ "$status" -eq 0 ] || return 1
	# the right body, but not executable
	chmod 644 "$l"
	run "$SCRIPT" hooks/task-queue-track.sh
	[ "$status" -eq 0 ] || return 1
	[ -x "$l" ]
}

# ---- registering onto LAUNCHERS (#2536, #2659; moved here by #2678) -------------
# --- the two resolvers that WRITE settings.json ---------------------------
# Generating launchers is only half the fix: if register-hook.sh and
# install-hooks.sh keep emitting version-pinned paths, every NEW registration
# re-introduces the exact bug the launchers exist to remove.

# The launcher fixture these cases share with install-hook-launchers.bats: a
# fake plugin cache, the generator ($GEN) and the cache-resolve lib ($LIB).
# setup() already isolates CLAUDE_SETTINGS_FILE and PLUGIN_LAUNCHER_DIR.
_launcher_fixture() {
	GEN="${BATS_TEST_DIRNAME}/../../../scripts/install-hook-launchers.sh"
	LIB="${BATS_TEST_DIRNAME}/../../../_lib/plugin-cache-resolve.sh"
	[ -x "$GEN" ] && [ -f "$LIB" ] || return 1
	export PLUGIN_CACHE_ROOT="$TEST_TMP/cache/claude-workflow-core/claude-workflow-core"
	mkdir -p "$PLUGIN_CACHE_ROOT/0.34.108/hooks"
}

@test "register-hook.sh registers the LAUNCHER path when one exists (#2536)" {
	_launcher_fixture || return 1
	"$GEN" --generate
	printf '{}' >"$CLAUDE_SETTINGS_FILE"
	run env CLAUDE_SETTINGS_FILE="$CLAUDE_SETTINGS_FILE" \
		"${BATS_TEST_DIRNAME}/../../../scripts/register-hook.sh" --dry-run \
		hooks/symlink-write-guard.sh
	[ "$status" -eq 0 ] || return 1
	[[ $output == *"$PLUGIN_LAUNCHER_DIR/symlink-write-guard.sh"* ]] || return 1
	# and NOT a version-pinned cache path
	[[ $output != *"claude-workflow-core/0."*"/hooks/"* ]] || return 1
}

@test "register-hook.sh with no launcher yet plans one, never the checkout path (#2659)" {
	_launcher_fixture || return 1
	# A fresh install before install-hook-launchers.sh has run used to register
	# the hook by its CHECKOUT path, "<plugin>/hooks/<name>.sh". Every session on
	# the machine then ran whatever branch that working copy had checked out
	# (symlink-write-guard and three task-queue hooks, live, until #2659). Now
	# the writer plans the launcher instead; --dry-run writes nothing.
	rm -rf "$PLUGIN_LAUNCHER_DIR"
	printf '{}' >"$CLAUDE_SETTINGS_FILE"
	local plugin
	plugin=$(cd "${BATS_TEST_DIRNAME}/../../.." && pwd -P)
	run bash -c 'cd "$1" && env CLAUDE_SETTINGS_FILE="$2" scripts/register-hook.sh --dry-run hooks/symlink-write-guard.sh 2>&1' \
		_ "$plugin" "$CLAUDE_SETTINGS_FILE"
	[ "$status" -eq 0 ] || return 1
	assert_output_contains "would write launcher $PLUGIN_LAUNCHER_DIR/symlink-write-guard.sh" || return 1
	assert_output_contains "command=$PLUGIN_LAUNCHER_DIR/symlink-write-guard.sh" || return 1
	# never the checkout's own copy
	assert_output_lacks "command=$plugin/hooks/" || return 1
	# and --dry-run created nothing
	[ ! -e "$PLUGIN_LAUNCHER_DIR/symlink-write-guard.sh" ] || return 1
}

@test "register-hook.sh WRITES the missing launcher and registers it (#2659)" {
	_launcher_fixture || return 1
	rm -rf "$PLUGIN_LAUNCHER_DIR"
	printf '{}' >"$CLAUDE_SETTINGS_FILE"
	local plugin
	plugin=$(cd "${BATS_TEST_DIRNAME}/../../.." && pwd -P)
	run bash -c 'cd "$1" && env CLAUDE_SETTINGS_FILE="$2" scripts/register-hook.sh hooks/task-queue-track.sh 2>&1' \
		_ "$plugin" "$CLAUDE_SETTINGS_FILE"
	[ "$status" -eq 0 ] || return 1
	[ -x "$PLUGIN_LAUNCHER_DIR/task-queue-track.sh" ] || return 1
	run jq -r '.hooks.PostToolUse[0].hooks[0].command' "$CLAUDE_SETTINGS_FILE"
	[ "$output" = "$PLUGIN_LAUNCHER_DIR/task-queue-track.sh" ] || return 1
	# the launcher it wrote is the generator's, byte for byte
	run bash -c '. "$1" && pcr_launcher_current task-queue-track.sh' _ "$LIB"
	[ "$status" -eq 0 ]
}

# --- the limits a hook's header asks for (#2720) ------------------------------

# A hook of somebody else's repo, with the header lines given.
_own_hook() {
	mkdir -p "$TEST_TMP/own/hooks"
	cd "$TEST_TMP/own" || return 1
	[ -d .git ] || git init -q
	{
		printf '#!/bin/bash\n# event: PreToolUse\n# matcher: Bash\n'
		[ "$#" -eq 0 ] || printf '%s\n' "$@"
		echo 'exit 0'
	} >hooks/mine.sh
	chmod +x hooks/mine.sh
}
_mine() { jq -c '[.hooks.PreToolUse[].hooks[] | select(.command | endswith("/mine.sh")) | [.timeout, .onFailure]]' "$CLAUDE_SETTINGS_FILE"; }

@test "a registration carries the limits of the header, and follows them when they change (#2720)" {
	_own_hook '# timeout: 120' '# on-failure: block' || return 1
	run "$SCRIPT" hooks/mine.sh
	[ "$status" -eq 0 ] || return 1
	[ "$(_mine)" = '[[120,"block"]]' ] || return 1
	_own_hook || return 1
	run "$SCRIPT" hooks/mine.sh
	[ "$status" -eq 0 ] || return 1
	[ "$(_mine)" = '[[30,null]]' ]
}

@test "an entry written by hand with another limit is corrected, its neighbours are not (#2720)" {
	_own_hook || return 1
	jq -n --arg c "$(pwd -P)/hooks/mine.sh" '{hooks: {PreToolUse: [{matcher: "Bash", hooks: [
		{type: "command", command: $c, timeout: 3},
		{type: "command", command: "/opt/other/thing.sh", timeout: 3}]}]}}' >"$CLAUDE_SETTINGS_FILE"
	run "$SCRIPT" hooks/mine.sh
	[ "$status" -eq 0 ] || return 1
	[ "$(jq -c '[.hooks.PreToolUse[].hooks[].timeout]' "$CLAUDE_SETTINGS_FILE")" = '[30,3]' ]
}

@test "two hooks of one name get each its own limits (#2720)" {
	_own_hook '# timeout: 120' || return 1
	mkdir other
	sed 's/120/60/' hooks/mine.sh >other/mine.sh
	run "$SCRIPT" hooks/mine.sh other/mine.sh
	[ "$status" -eq 0 ] || return 1
	[ "$(_mine)" = '[[120,null],[60,null]]' ]
}

@test "a header whose limit cannot be read is refused, and nothing is registered (#2720)" {
	_own_hook '# timeout: 0' || return 1
	run "$SCRIPT" hooks/mine.sh
	[ "$status" -ne 0 ] || return 1
	assert_output_contains "'# timeout: 0'" || return 1
	[ "$(cat "$CLAUDE_SETTINGS_FILE")" = '{}' ]
}
