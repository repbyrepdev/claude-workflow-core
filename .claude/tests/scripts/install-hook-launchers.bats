#!/usr/bin/env bats
# covers: scripts/install-hook-launchers.sh _lib/plugin-cache-resolve.sh hooks/install-hooks.sh _lib/retired-hooks.sh
# shellcheck disable=SC1090  # $LIB resolves at runtime from $BATS_TEST_DIRNAME; a
# `source=` directive cannot sit inside a @test brace group (SC1009/SC1072/SC1073).
#
# v0.34.122 (#2536): version-agnostic hook launchers + the settings.json
# migration onto them.
#
# The migration MUTATES the operator's global settings.json, and the first
# attempt at this shipped six defects doing exactly that. Each of those defects
# has a named test below so a regression is loud:
#   1 verification failed OPEN   → fail-closed tests
#   2 healed only the max version → mixed-version test
#   3 predictable $$ temp         → mktemp (asserted via no-clobber + concurrency)
#   4 mode/owner lost via mv      → mode-preservation test
#   5 backup self-overwrite       → re-run keeps ONE pristine backup
#   6 causeless failure message   → STEP=-tagged failure tests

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

# settings.json referencing $1.. as version-pinned hook paths
_seed_settings() {
	local out="[" first=1 spec v b
	for spec in "$@"; do
		v=${spec%%:*}
		b=${spec#*:}
		[ "$first" -eq 1 ] || out="$out,"
		first=0
		out="$out{\"type\":\"command\",\"command\":\"$CR/$v/hooks/$b\"}"
	done
	out="$out]"
	printf '{"hooks":{"PreToolUse":[{"matcher":"Bash","hooks":%s}]},"unrelated":"keep-me"}\n' "$out" >"$CLAUDE_SETTINGS_FILE"
	chmod 644 "$CLAUDE_SETTINGS_FILE"
}

_pinned_count() {
	grep -coE 'claude-workflow-core/[0-9]+\.[0-9]+\.[0-9]+/hooks/' "$CLAUDE_SETTINGS_FILE" || true
}

@test "generates an executable launcher per hook" {
	run "$SCRIPT" --generate
	[ "$status" -eq 0 ] || return 1
	[ -x "$PLUGIN_LAUNCHER_DIR/phase1-directive-pending-guard.sh" ] || return 1
}

@test "launcher set is NOT gated on 'auto-register: true'" {
	# `auto-register: true` answers "should register-hook.sh --all-auto-register
	# add this to settings.json?" — true for only 10 of 87 hooks. Launcher
	# generation answers a DIFFERENT question: "is this hook ever EXECUTED from
	# settings.json?", which is any of them. Gating on auto-register produced 10
	# launchers against 51 referenced refs on the real machine, leaving 41
	# version-pinned and still able to 404 after a cache GC — the exact failure
	# this script exists to end. Assert a hook that carries NO auto-register
	# frontmatter still gets a launcher.
	local hooks_dir="${BATS_TEST_DIRNAME}/../../../hooks"
	[ -f "$hooks_dir/skill-bypass-guard.sh" ] || return 1
	run grep -cE '^#[[:space:]]*auto-register:[[:space:]]*true' "$hooks_dir/skill-bypass-guard.sh"
	[ "$output" = "0" ] || return 1 # precondition: this hook does NOT opt in
	"$SCRIPT" --generate
	[ -x "$PLUGIN_LAUNCHER_DIR/skill-bypass-guard.sh" ] || return 1
}

@test "helpers (_*) and installers (install-*) get no launcher" {
	"$SCRIPT" --generate
	run bash -c "ls -1 '$PLUGIN_LAUNCHER_DIR'/_* '$PLUGIN_LAUNCHER_DIR'/install-* 2>/dev/null | wc -l | tr -d ' '"
	[ "$output" = "0" ] || return 1
}

@test "launcher case-patterns are paren-balanced for the bash 3.2 parser" {
	# bash 3.2 (macOS /bin/bash) mis-parses a paren-LESS case pattern inside $( )
	# and dies "syntax error near ';;'". shellcheck does not catch it. This
	# assertion is STATIC so it runs everywhere (no skip — a skip is not a pass,
	# and the bats-gate rightly distrusts one): the generated launcher must use
	# the leading-`(` form on every case pattern in its version scan.
	"$SCRIPT" --generate
	local L="$PLUGIN_LAUNCHER_DIR/phase1-directive-pending-guard.sh"
	# every `case`-pattern line ending in `)` inside the launcher body must open
	# with `(` — grep for the un-parenthesised `[0-9]...)` form and assert none.
	# POSIX [[:space:]], not \s: `\s` is a GNU-grep extension with no meaning in
	# POSIX ERE, so on a grep without it the pattern matches NOTHING and this
	# assertion passes vacuously — a tautology guarding the bash-3.2 parse rule
	# (CR-in-CI #2540). [[:space:]] is equivalent and portable.
	run grep -nE '^[[:space:]]+\[0-9\][^(]*\)[^)]*;;' "$L"
	[ "$status" -ne 0 ] || return 1 # no un-parenthesised case pattern present
	# and the balanced forms ARE present
	run grep -qF '([0-9]*.[0-9]*.[0-9]*)' "$L"
	[ "$status" -eq 0 ] || return 1
}

@test "launcher parses under a real bash 3.2 when one is available" {
	# Belt-and-braces on the dev machine (macOS /bin/bash IS 3.2). Where no 3.2
	# interpreter exists (Linux CI), the static assertion above already covers
	# the regression, so this is a genuine no-op rather than a masked gap.
	local bash32=""
	# BASH32 is an optional operator override (path to a pinned 3.2); usually unset.
	# shellcheck disable=SC2153
	for cand in "${BASH32:-}" /bin/bash /opt/local/bin/bash-3.2; do
		[ -n "$cand" ] && [ -x "$cand" ] || continue
		case "$("$cand" --version 2>/dev/null | head -1)" in
		*"version 3.2"*)
			bash32=$cand
			break
			;;
		esac
	done
	# Honest `skip` when no 3.2 interpreter exists (CI/Linux) — a silent `return 0`
	# inflated the pass count with a no-op (CR-in-CI #2540). This is a PLATFORM-
	# conditional skip, not a neutering one: on the 3.2 dev machine it runs for
	# real, and the static paren-balance test above covers the regression where it
	# does not. bats reports it as skipped, not a spurious pass.
	[ -n "$bash32" ] || skip "no bash 3.2 interpreter available (static test covers the regression)"
	"$SCRIPT" --generate
	run "$bash32" -n "$PLUGIN_LAUNCHER_DIR/phase1-directive-pending-guard.sh"
	[ "$status" -eq 0 ] || return 1
}

@test "launcher resolves the newest version that ACTUALLY contains its hook" {
	mkdir -p "$CR/0.34.121/hooks" # newer, but does NOT ship demo.sh
	printf '#!/usr/bin/env bash\necho ran-0.34.108\n' >"$CR/0.34.108/hooks/demo.sh"
	chmod +x "$CR/0.34.108/hooks/demo.sh"
	. "$LIB"
	pcr_launcher_body demo.sh >"$TEST_TMP/demo.sh"
	chmod +x "$TEST_TMP/demo.sh"
	run "$TEST_TMP/demo.sh"
	[ "$status" -eq 0 ] || return 1
	[ "$output" = "ran-0.34.108" ] || return 1
}

@test "launcher forwards argv, stdin, and the real hook's exit status" {
	printf '#!/usr/bin/env bash\necho "argv=[$*] stdin=[$(cat)]"\nexit 7\n' >"$CR/0.34.108/hooks/demo.sh"
	chmod +x "$CR/0.34.108/hooks/demo.sh"
	. "$LIB"
	pcr_launcher_body demo.sh >"$TEST_TMP/demo.sh"
	chmod +x "$TEST_TMP/demo.sh"
	run bash -c "printf PAYLOAD | '$TEST_TMP/demo.sh' --flag a"
	[ "$status" -eq 7 ] || return 1
	[ "$output" = "argv=[--flag a] stdin=[PAYLOAD]" ] || return 1
}

@test 'launcher execs cleanly with ZERO argv (the ${1+"$@"} empty-args guard)' {
	# Hooks are invoked with NO argv — payload on stdin. Under the launcher's
	# `set -u`, a bare `"$@"` expanded empty aborts on bash <4.4 before exec, so
	# every hook would silently no-op; the `${1+"$@"}` form fixes it. The bash-3.2
	# parse test only PARSES, and it skips off-3.2 — so this EXECUTES the launcher
	# with zero args on WHATEVER bash runs the suite (incl. CI), which is the only
	# coverage that actually exercises the empty-args branch (CR-in-CI #2540).
	printf '#!/usr/bin/env bash\necho "argc=[$#] stdin=[$(cat)]"\nexit 0\n' >"$CR/0.34.108/hooks/demo.sh"
	chmod +x "$CR/0.34.108/hooks/demo.sh"
	. "$LIB"
	pcr_launcher_body demo.sh >"$TEST_TMP/demo.sh"
	chmod +x "$TEST_TMP/demo.sh"
	# NO argv, payload on stdin — exactly how a hook is called.
	run bash -c "printf PAYLOAD | '$TEST_TMP/demo.sh'"
	[ "$status" -eq 0 ] || return 1                        # did NOT abort on empty "$@"
	[ "$output" = "argc=[0] stdin=[PAYLOAD]" ] || return 1 # reached the hook, 0 args, stdin intact
}

@test "pcr_launcher_body REFUSES an unsafe hook basename (no injection into the generated script)" {
	# @@HOOK@@ is substituted into `exec "$_best/hooks/@@HOOK@@"` — inside double
	# quotes — and the result is written to disk and exec'd. A basename carrying a
	# quote/`$`/backtick/`;`/newline or a path separator would break out of that
	# string and inject code into EVERY generated launcher (CR-in-CI #2540).
	# Must fail closed (rc 2, nothing emitted).
	. "$LIB"
	for bad in 'a";rm -rf /;x.sh' 'a$(id).sh' 'a`id`.sh' '../evil.sh' 'sub/dir.sh' '-rf.sh' '' 'noext'; do
		run pcr_launcher_body "$bad"
		[ "$status" -ne 0 ] || {
			echo "accepted unsafe basename: [$bad]"
			return 1
		}
		# and it must not have emitted a launcher body
		[[ $output != *"exec "* ]] || {
			echo "emitted a body for unsafe basename: [$bad]"
			return 1
		}
	done
	# a legitimate basename still works
	run pcr_launcher_body "phase1-directive-pending-guard.sh"
	[ "$status" -eq 0 ] || return 1
	[[ $output == *"hooks/phase1-directive-pending-guard.sh"* ]] || return 1
}

@test "launcher fails OPEN with a named warning when no cache version has the hook" {
	# A hook we cannot locate must never wedge the session.
	. "$LIB"
	pcr_launcher_body demo.sh >"$TEST_TMP/demo.sh"
	chmod +x "$TEST_TMP/demo.sh"
	run "$TEST_TMP/demo.sh"
	[ "$status" -eq 0 ] || return 1
	[[ $output == *"no plugin-cache version"* ]] || return 1
}

@test "migrate rewrites a pinned ref onto its launcher" {
	"$SCRIPT" --generate
	_seed_settings "0.34.108:phase1-directive-pending-guard.sh"
	run "$SCRIPT" --migrate
	[ "$status" -eq 0 ] || return 1
	[ "$(_pinned_count)" = "0" ] || return 1
	run jq -r '[.. | strings | select(test("/launchers/"))] | length' "$CLAUDE_SETTINGS_FILE"
	[ "$output" = "1" ] || return 1
}

@test "defect 1: a ref with NO launcher is left pinned, never dangled" {
	# The warning must be enforced by a membership gate, not just printed. The
	# pre-fix walk rewrote every matching ref including ones it warned about.
	"$SCRIPT" --generate
	_seed_settings "0.34.108:phase1-directive-pending-guard.sh" "0.34.100:no-such-hook.sh"
	run "$SCRIPT" --migrate
	[ "$status" -eq 0 ] || return 1
	[[ $output == *"no executable launcher for no-such-hook.sh"* ]] || return 1
	# the un-launchered ref is still pinned (safe), not pointing at a missing file
	run grep -c "0.34.100/hooks/no-such-hook.sh" "$CLAUDE_SETTINGS_FILE"
	[ "$output" = "1" ] || return 1
	[ ! -e "$PLUGIN_LAUNCHER_DIR/no-such-hook.sh" ] || return 1
}

@test "defect 2: a MIXED-version settings.json migrates every version, not just max" {
	"$SCRIPT" --generate
	_seed_settings "0.34.108:phase1-directive-pending-guard.sh" "0.34.100:ship-cycle-guard.sh"
	run "$SCRIPT" --migrate
	[ "$status" -eq 0 ] || return 1
	[[ $output == *"v0.34.100"* ]] || return 1 # per-version reporting, not an averaged max
	[[ $output == *"v0.34.108"* ]] || return 1
	[ "$(_pinned_count)" = "0" ] || return 1
}

@test "defect 4: file mode is preserved across the rewrite" {
	# Assert the SEEDED 644 survives — do NOT chmod 600 first. 600 is mktemp's
	# own default, so the original version of this test passed with the entire
	# mode-preservation block deleted: it asserted the value the temp file
	# already had. 644 can only survive if chmod --reference actually runs.
	"$SCRIPT" --generate
	_seed_settings "0.34.108:phase1-directive-pending-guard.sh" # chmods 644
	run "$SCRIPT" --migrate
	[ "$status" -eq 0 ] || return 1
	run bash -c "stat -f '%Lp' '$CLAUDE_SETTINGS_FILE' 2>/dev/null || stat -c '%a' '$CLAUDE_SETTINGS_FILE'"
	[ "$output" = "644" ] || return 1
}

@test "migrate preserves hook command ARGUMENTS and non-.hooks subtrees" {
	# The walk() used to replace the ENTIRE matched string, silently dropping
	# arguments and mangling pinned paths embedded in permissions rules.
	"$SCRIPT" --generate
	python3 - "$CLAUDE_SETTINGS_FILE" "$CR" <<'PY'
import json,sys
p,cr=sys.argv[1],sys.argv[2]
json.dump({"hooks":{"PreToolUse":[{"matcher":"Bash","hooks":[
  {"type":"command","command":f"{cr}/0.34.108/hooks/phase1-directive-pending-guard.sh --strict"}]}]},
  "permissions":{"allow":[f"Bash({cr}/0.34.108/hooks/phase1-directive-pending-guard.sh:*)"]}},
  open(p,"w"))
PY
	chmod 644 "$CLAUDE_SETTINGS_FILE"
	run "$SCRIPT" --migrate
	[ "$status" -eq 0 ] || return 1
	# the permissions rule must be byte-identical (never in scope for rewriting)
	run jq -r '.permissions.allow[0]' "$CLAUDE_SETTINGS_FILE"
	# `|| return 1` on EVERY assertion: bats runs the test body WITHOUT `set -e`,
	# so a bare `[[ ]]` that fails mid-test is masked by the last command's status
	# — the middle-assert-passes-spuriously trap. Each check must abort on its own.
	[[ $output == *"0.34.108/hooks/phase1-directive-pending-guard.sh:*)"* ]] || return 1
	# and the HOOK command must be rewritten onto the launcher WITH its argument
	# re-appended — the `$rest` join branch. Deleting that branch drops `--strict`
	# and leaves this suite green otherwise, which is the mutation gap the test
	# name promises to close (CR-in-CI #2540).
	run jq -r '.hooks.PreToolUse[0].hooks[0].command' "$CLAUDE_SETTINGS_FILE"
	[[ $output == *"/phase1-directive-pending-guard.sh --strict" ]] || return 1
	# rewritten onto the version-agnostic launcher dir, NOT a version-pinned path
	[[ $output != *"/0.34.108/"* ]] || return 1
}

@test "defect 5: re-running keeps exactly ONE pristine backup (no self-overwrite)" {
	"$SCRIPT" --generate
	_seed_settings "0.34.108:phase1-directive-pending-guard.sh"
	cp "$CLAUDE_SETTINGS_FILE" "$TEST_TMP/original.json"
	"$SCRIPT" --migrate
	"$SCRIPT" --migrate # second run: nothing pinned, must not create/clobber
	run bash -c "ls -1 '$CLAUDE_SETTINGS_FILE'.bak-launchers.* 2>/dev/null | wc -l | tr -d ' '"
	[ "$output" = "1" ] || return 1
	# and that one backup is still the PRE-migration content
	run bash -c "diff -q '$TEST_TMP/original.json' \"\$(ls -1 '$CLAUDE_SETTINGS_FILE'.bak-launchers.*)\" >/dev/null && echo same"
	[ "$output" = "same" ] || return 1
}

@test "defect 6: corrupt settings.json is refused by name and left byte-identical" {
	"$SCRIPT" --generate
	printf 'not json {{{' >"$CLAUDE_SETTINGS_FILE"
	run "$SCRIPT" --migrate
	[ "$status" -eq 3 ] || return 1
	[[ $output == *"not valid JSON"* ]] || return 1
	[[ $output == *"refusing to touch"* ]] || return 1
	[ "$(cat "$CLAUDE_SETTINGS_FILE")" = "not json {{{" ] || return 1
}

@test "unrelated settings keys survive the rewrite" {
	"$SCRIPT" --generate
	_seed_settings "0.34.108:phase1-directive-pending-guard.sh"
	"$SCRIPT" --migrate
	run jq -r '.unrelated' "$CLAUDE_SETTINGS_FILE"
	[ "$output" = "keep-me" ] || return 1
}

@test "migration is idempotent — a second run reports nothing pinned" {
	"$SCRIPT" --generate
	_seed_settings "0.34.108:phase1-directive-pending-guard.sh"
	"$SCRIPT" --migrate
	run "$SCRIPT" --migrate
	[ "$status" -eq 0 ] || return 1
	[[ $output == *"no version-pinned hook refs"* ]] || return 1
}

@test "--check reports drift without mutating settings.json" {
	"$SCRIPT" --generate
	_seed_settings "0.34.108:phase1-directive-pending-guard.sh"
	local before
	before=$(cat "$CLAUDE_SETTINGS_FILE")
	run "$SCRIPT" --check
	[ "$status" -eq 1 ] || return 1 # drift found
	[ "$(cat "$CLAUDE_SETTINGS_FILE")" = "$before" ] || return 1
}

@test "absent settings.json is a no-op, not an error" {
	rm -f "$CLAUDE_SETTINGS_FILE"
	run "$SCRIPT" --migrate
	[ "$status" -eq 0 ] || return 1
	[[ $output == *"nothing to migrate"* ]] || return 1
}

# --- --verify ------------------------------------------------------------
# One command replaces the ad-hoc `python3 -c '…settings.json…' && stat && ls
# && jq` pipeline. That shape gets refused by the permission classifier (it
# reads the operator's global config), and hand-rebuilding it each time is how
# a check drifts from what it claims to test.

# The fixture cache must actually SHIP the probe hook, executable, or the
# launcher fails open — which is now a verify FAILURE, and was previously a
# silent false pass hiding inside this very test.
_stock_cache_hook() {
	printf '#!/usr/bin/env bash\nexit 0\n' >"$CR/0.34.108/hooks/phase1-directive-pending-guard.sh"
	chmod +x "$CR/0.34.108/hooks/phase1-directive-pending-guard.sh"
}

@test "--verify passes on a fully migrated settings.json" {
	"$SCRIPT" --generate
	_stock_cache_hook
	_seed_settings "0.34.108:phase1-directive-pending-guard.sh"
	"$SCRIPT" --migrate
	run "$SCRIPT" --verify
	[ "$status" -eq 0 ] || return 1
	[[ $output == *"0 version-pinned hook refs"* ]] || return 1
	[[ $output == *"all executable"* ]] || return 1
	[[ $output == *"no fail-open"* ]] || return 1
	[[ $output == *"resolves to 0.34.108"* ]] || return 1
}

@test "--verify FAILS when the launcher fails open (empty cache)" {
	# THE headline regression. rc 0 is shared by "hook ran" and "failed open",
	# so the original probe passed for the exact condition it was written to
	# detect — and the fixture's cache was empty, so the passing test above
	# contained that false positive.
	"$SCRIPT" --generate
	_stock_cache_hook
	_seed_settings "0.34.108:phase1-directive-pending-guard.sh"
	"$SCRIPT" --migrate
	rm -rf "$PLUGIN_CACHE_ROOT" # cache GC'd: every hook is now a silent no-op
	run "$SCRIPT" --verify
	[ "$status" -eq 1 ] || return 1
	[[ $output == *"FAILED OPEN"* ]] || return 1
}

@test "--verify FAILS when the cache hook exists but is NOT executable" {
	# -f passes, -x does not; exec would die 126 rather than failing open.
	"$SCRIPT" --generate
	_stock_cache_hook
	_seed_settings "0.34.108:phase1-directive-pending-guard.sh"
	"$SCRIPT" --migrate
	chmod -x "$CR/0.34.108/hooks/phase1-directive-pending-guard.sh"
	run "$SCRIPT" --verify
	[ "$status" -eq 1 ] || return 1
	# Assert WHICH check failed, not just that SOMETHING did — --verify returns 1
	# for six distinct conditions, so a bare status check passes even if the -x/-f
	# distinction regresses, provided any other check trips (CR-in-CI #2540). The
	# resolver only prints "executable" when it rejects a non-executable hook via
	# `-x`; a regression to `-f` would resolve it and never emit this line.
	# `|| return 1`: bats has no set -e, so a middle assertion must abort itself.
	[[ $output == *"executable"* ]] || return 1
}

@test "--verify FAILS on a settings.json with zero launcher refs" {
	# '0 refs, all executable' is vacuously true and read as a pass, blessing
	# the single most catastrophic state: nothing registered at all.
	"$SCRIPT" --generate
	printf '{}' >"$CLAUDE_SETTINGS_FILE"
	run "$SCRIPT" --verify
	[ "$status" -eq 1 ] || return 1
	[[ $output == *"no launcher refs"* ]] || return 1
}

@test "--verify FAILS while version-pinned refs remain" {
	"$SCRIPT" --generate
	_seed_settings "0.34.108:phase1-directive-pending-guard.sh"
	run "$SCRIPT" --verify # not migrated yet
	[ "$status" -eq 1 ] || return 1
	[[ $output == *"version-pinned hook ref(s) remain"* ]] || return 1
}

@test "--verify FAILS when a launcher ref points at a missing file" {
	# The failure this whole change exists to prevent: a registration that
	# resolves to nothing. Must be caught explicitly, never inferred.
	"$SCRIPT" --generate
	_seed_settings "0.34.108:phase1-directive-pending-guard.sh"
	"$SCRIPT" --migrate
	rm -f "$PLUGIN_LAUNCHER_DIR/phase1-directive-pending-guard.sh"
	run "$SCRIPT" --verify
	[ "$status" -eq 1 ] || return 1
	[[ $output == *"not executable"* ]] || return 1
}

@test "--verify refuses corrupt settings.json without mutating it" {
	printf 'not json {{{' >"$CLAUDE_SETTINGS_FILE"
	run "$SCRIPT" --verify
	[ "$status" -eq 1 ] || return 1
	[[ $output == *"not valid JSON"* ]] || return 1
	[ "$(cat "$CLAUDE_SETTINGS_FILE")" = "not json {{{" ] || return 1
}

@test "pcr_newest_complete honors semver ordering (0.10.0 beats 0.9.5)" {
	mkdir -p "$PLUGIN_CACHE_ROOT/0.9.5/hooks" "$PLUGIN_CACHE_ROOT/0.10.0/hooks"
	# chmod +x is REQUIRED now: the probe is -x, not -e, because every caller
	# probes a hook it intends to execute.
	touch "$PLUGIN_CACHE_ROOT/0.9.5/hooks/x.sh" "$PLUGIN_CACHE_ROOT/0.10.0/hooks/x.sh"
	chmod +x "$PLUGIN_CACHE_ROOT/0.9.5/hooks/x.sh" "$PLUGIN_CACHE_ROOT/0.10.0/hooks/x.sh"
	. "$LIB"
	run pcr_newest_complete "$PLUGIN_CACHE_ROOT" hooks/x.sh
	[ "$status" -eq 0 ] || return 1
	[[ $output == */0.10.0 ]] || return 1
}

@test "pcr_newest_complete SKIPS a version whose hook is not executable" {
	# -e (the original) was satisfied by a non-executable file — and even by a
	# directory — so resolution could stop on a version that cannot run, and the
	# launcher would exec it and die 126 instead of falling back.
	mkdir -p "$PLUGIN_CACHE_ROOT/0.9.5/hooks" "$PLUGIN_CACHE_ROOT/0.10.0/hooks"
	touch "$PLUGIN_CACHE_ROOT/0.10.0/hooks/x.sh" # newer, NOT executable
	touch "$PLUGIN_CACHE_ROOT/0.9.5/hooks/x.sh"
	chmod +x "$PLUGIN_CACHE_ROOT/0.9.5/hooks/x.sh"
	. "$LIB"
	run pcr_newest_complete "$PLUGIN_CACHE_ROOT" hooks/x.sh
	[ "$status" -eq 0 ] || return 1
	[[ $output == */0.9.5 ]] || return 1 # falls back to the runnable one
}

@test "generated launcher also skips a non-executable hook and falls back" {
	mkdir -p "$CR/0.34.121/hooks"
	printf '#!/usr/bin/env bash\necho ran-0.34.108\n' >"$CR/0.34.108/hooks/demo.sh"
	chmod +x "$CR/0.34.108/hooks/demo.sh"
	printf '#!/usr/bin/env bash\necho ran-0.34.121\n' >"$CR/0.34.121/hooks/demo.sh" # newer, no +x
	. "$LIB"
	pcr_launcher_body demo.sh >"$TEST_TMP/demo.sh"
	chmod +x "$TEST_TMP/demo.sh"
	run "$TEST_TMP/demo.sh"
	[ "$status" -eq 0 ] || return 1
	[ "$output" = "ran-0.34.108" ] || return 1
}

@test "pcr_newest_complete SKIPS a version where the hook path is a DIRECTORY" {
	# -x alone does not mean "runnable file": a directory with its search bit
	# set passes it, which is every directory mkdir makes. The probe stopped on
	# the newer version below and the launcher then exec'd a directory.
	mkdir -p "$PLUGIN_CACHE_ROOT/0.9.5/hooks" "$PLUGIN_CACHE_ROOT/0.10.0/hooks/x.sh"
	touch "$PLUGIN_CACHE_ROOT/0.9.5/hooks/x.sh"
	chmod +x "$PLUGIN_CACHE_ROOT/0.9.5/hooks/x.sh"
	. "$LIB"
	run pcr_newest_complete "$PLUGIN_CACHE_ROOT" hooks/x.sh
	[ "$status" -eq 0 ] || return 1
	[[ $output == */0.9.5 ]] || {
		echo "resolved to a version whose hooks/x.sh is a directory: $output"
		return 1
	}
}

@test "generated launcher also skips a DIRECTORY named like its hook and falls back" {
	# The launcher carries its own copy of the probe (it cannot source the lib),
	# so the same directory case is pinned here separately.
	mkdir -p "$CR/0.34.121/hooks/demo.sh" # newer, a directory
	printf '#!/usr/bin/env bash\necho ran-0.34.108\n' >"$CR/0.34.108/hooks/demo.sh"
	chmod +x "$CR/0.34.108/hooks/demo.sh"
	. "$LIB"
	pcr_launcher_body demo.sh >"$TEST_TMP/demo.sh"
	chmod +x "$TEST_TMP/demo.sh"
	run "$TEST_TMP/demo.sh"
	[ "$status" -eq 0 ] || {
		echo "the launcher exec'd the directory instead of falling back (rc $status): $output"
		return 1
	}
	[ "$output" = "ran-0.34.108" ] || return 1
}

@test "pcr_newest_complete returns rc 1 when no version satisfies the probe" {
	mkdir -p "$PLUGIN_CACHE_ROOT/0.9.5/hooks"
	. "$LIB"
	run pcr_newest_complete "$PLUGIN_CACHE_ROOT" hooks/absent.sh
	[ "$status" -eq 1 ] || return 1
	[ -z "$output" ] || return 1
}

# --- the two resolvers that WRITE settings.json ---------------------------
# Generating launchers is only half the fix: if register-hook.sh and
# install-hooks.sh keep emitting version-pinned paths, every NEW registration
# re-introduces the exact bug the launchers exist to remove.

@test "register-hook.sh registers the LAUNCHER path when one exists (#2536)" {
	"$SCRIPT" --generate
	printf '{}' >"$CLAUDE_SETTINGS_FILE"
	run env CLAUDE_SETTINGS_FILE="$CLAUDE_SETTINGS_FILE" \
		"${BATS_TEST_DIRNAME}/../../../scripts/register-hook.sh" --dry-run \
		hooks/phase1-directive-pending-guard.sh
	[ "$status" -eq 0 ] || return 1
	[[ $output == *"$PLUGIN_LAUNCHER_DIR/phase1-directive-pending-guard.sh"* ]] || return 1
	# and NOT a version-pinned cache path
	[[ $output != *"claude-workflow-core/0."*"/hooks/"* ]] || return 1
}

@test "register-hook.sh with no launcher yet plans one, never the checkout path (#2659)" {
	# A fresh install before install-hook-launchers.sh has run used to register
	# the hook by its CHECKOUT path, "<plugin>/hooks/<name>.sh". Every session on
	# the machine then ran whatever branch that working copy had checked out
	# (symlink-write-guard and three task-queue hooks, live, until #2659). Now
	# the writer plans the launcher instead; --dry-run writes nothing.
	rm -rf "$PLUGIN_LAUNCHER_DIR"
	printf '{}' >"$CLAUDE_SETTINGS_FILE"
	local plugin
	plugin=$(cd "${BATS_TEST_DIRNAME}/../../.." && pwd -P)
	run bash -c 'cd "$1" && env CLAUDE_SETTINGS_FILE="$2" scripts/register-hook.sh --dry-run hooks/phase1-directive-pending-guard.sh 2>&1' \
		_ "$plugin" "$CLAUDE_SETTINGS_FILE"
	[ "$status" -eq 0 ] || return 1
	assert_output_contains "would write launcher $PLUGIN_LAUNCHER_DIR/phase1-directive-pending-guard.sh" || return 1
	assert_output_contains "command=$PLUGIN_LAUNCHER_DIR/phase1-directive-pending-guard.sh" || return 1
	# never the checkout's own copy
	assert_output_lacks "command=$plugin/hooks/" || return 1
	# and --dry-run created nothing
	[ ! -e "$PLUGIN_LAUNCHER_DIR/phase1-directive-pending-guard.sh" ] || return 1
}

@test "register-hook.sh WRITES the missing launcher and registers it (#2659)" {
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

# --- refs into a plugin CHECKOUT, and stale matchers (#2659) -------------------------

_plugin_checkout() { # the repo these tests run from: a real checkout of the plugin
	cd "${BATS_TEST_DIRNAME}/../../.." && pwd -P
}

_seed_checkout_ref() { # $1 = hook basename, [$2 = a non-plugin path with the same name]
	local plugin extra=""
	plugin=$(_plugin_checkout) || return 1
	[ -z "${2:-}" ] || extra=",{\"type\":\"command\",\"command\":\"$2\"}"
	printf '{"hooks":{"PostToolUse":[{"hooks":[{"type":"command","command":"%s/hooks/%s"}%s]}]},"permissions":{"allow":["Bash(%s/hooks/%s:*)"]}}\n' \
		"$plugin" "$1" "$extra" "$plugin" "$1" >"$CLAUDE_SETTINGS_FILE"
}

@test "--verify FAILS while a hook runs straight from a plugin checkout (#2659)" {
	"$SCRIPT" --generate
	_stock_cache_hook
	_seed_checkout_ref task-queue-track.sh
	run "$SCRIPT" --verify
	[ "$status" -eq 1 ] || return 1
	assert_output_contains "1 hook ref(s) run straight from a plugin checkout" || return 1
	assert_output_contains "$(_plugin_checkout)/hooks/task-queue-track.sh"
}

@test "--migrate moves a plugin-checkout ref onto its launcher, and nothing else (#2659)" {
	"$SCRIPT" --generate
	_seed_checkout_ref task-queue-track.sh /elsewhere/hooks/task-queue-track.sh
	run "$SCRIPT" --migrate
	[ "$status" -eq 0 ] || return 1
	assert_output_contains "found 1 hook ref(s) running straight from a plugin checkout" || return 1
	run jq -r '.hooks.PostToolUse[0].hooks[0].command' "$CLAUDE_SETTINGS_FILE"
	[ "$output" = "$PLUGIN_LAUNCHER_DIR/task-queue-track.sh" ] || return 1
	# a hooks/ path that is NOT a checkout of this plugin is not ours to move
	run jq -r '.hooks.PostToolUse[0].hooks[1].command' "$CLAUDE_SETTINGS_FILE"
	[ "$output" = "/elsewhere/hooks/task-queue-track.sh" ] || return 1
	# nothing outside .hooks is rewritten (a permissions rule keeps its path)
	run jq -r '.permissions.allow[0]' "$CLAUDE_SETTINGS_FILE"
	[ "$output" = "Bash($(_plugin_checkout)/hooks/task-queue-track.sh:*)" ] || return 1
	run "$SCRIPT" --check
	[ "$status" -eq 0 ]
}

@test "--check reports a plugin-checkout ref as drift (#2659)" {
	"$SCRIPT" --generate
	_seed_checkout_ref task-queue-track.sh
	run "$SCRIPT" --check
	[ "$status" -eq 1 ] || return 1
	assert_output_contains "would rewrite 1 ref(s)"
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

@test "--migrate follows the .claude/hooks link to the checkout behind it (#2659)" {
	# <checkout>/.claude/hooks -> ../hooks: the manifest sits next to hooks/,
	# not under .claude/, so a lexical test skipped this ref.
	"$SCRIPT" --generate
	local co="$TEST_TMP/co"
	mkdir -p "$co/hooks" "$co/.claude" "$co/.claude-plugin"
	cp "$(_plugin_checkout)/.claude-plugin/plugin.json" "$co/.claude-plugin/"
	: >"$co/hooks/task-queue-track.sh"
	ln -s ../hooks "$co/.claude/hooks"
	printf '{"hooks":{"PostToolUse":[{"hooks":[{"type":"command","command":"%s"}]}]}}\n' \
		"$co/.claude/hooks/task-queue-track.sh" >"$CLAUDE_SETTINGS_FILE"
	run "$SCRIPT" --migrate
	[ "$status" -eq 0 ] || return 1
	run jq -r '.hooks.PostToolUse[0].hooks[0].command' "$CLAUDE_SETTINGS_FILE"
	[ "$output" = "$PLUGIN_LAUNCHER_DIR/task-queue-track.sh" ]
}

@test "--migrate leaves ANOTHER plugin's checkout alone, and --verify does not count it (#2659)" {
	"$SCRIPT" --generate
	_stock_cache_hook
	local other="$TEST_TMP/other"
	mkdir -p "$other/hooks" "$other/.claude-plugin"
	printf '{"name":"some-other-plugin"}\n' >"$other/.claude-plugin/plugin.json"
	: >"$other/hooks/task-queue-track.sh"
	printf '{"hooks":{"PostToolUse":[{"hooks":[{"type":"command","command":"%s"},{"type":"command","command":"%s"}]}]}}\n' \
		"$other/hooks/task-queue-track.sh" "$PLUGIN_LAUNCHER_DIR/phase1-directive-pending-guard.sh" >"$CLAUDE_SETTINGS_FILE"
	run "$SCRIPT" --migrate
	[ "$status" -eq 0 ] || return 1
	run jq -r '.hooks.PostToolUse[0].hooks[0].command' "$CLAUDE_SETTINGS_FILE"
	[ "$output" = "$other/hooks/task-queue-track.sh" ] || return 1
	run "$SCRIPT" --verify
	assert_output_contains "0 hook refs run straight from a plugin checkout"
}

@test "--verify FAILS CLOSED when a checkout's manifest cannot be read (#2659)" {
	"$SCRIPT" --generate
	local co="$TEST_TMP/broken"
	mkdir -p "$co/hooks" "$co/.claude-plugin"
	printf '<<<<<<< HEAD\n{"name":\n' >"$co/.claude-plugin/plugin.json"
	: >"$co/hooks/task-queue-track.sh"
	printf '{"hooks":{"PostToolUse":[{"hooks":[{"type":"command","command":"%s"}]}]}}\n' \
		"$co/hooks/task-queue-track.sh" >"$CLAUDE_SETTINGS_FILE"
	run "$SCRIPT" --verify
	[ "$status" -eq 1 ] || return 1
	assert_output_contains "could not enumerate plugin-checkout refs" || return 1
	run "$SCRIPT" --migrate
	[ "$status" -eq 3 ]
}

@test "--generate rewrites a launcher whose body is stale or that lost its exec bit (#2659)" {
	"$SCRIPT" --generate
	printf '{}' >"$CLAUDE_SETTINGS_FILE" # --check reports nothing without one
	local l="$PLUGIN_LAUNCHER_DIR/task-queue-track.sh"
	printf '#!/bin/bash\nexit 0\n' >"$l"
	run "$SCRIPT" --check
	[ "$status" -eq 1 ] || return 1
	"$SCRIPT" --generate
	run bash -c '. "$1" && pcr_launcher_current task-queue-track.sh' _ "$LIB"
	[ "$status" -eq 0 ] || return 1
	chmod 644 "$l"
	"$SCRIPT" --generate
	[ -x "$l" ]
}

@test "--migrate rewrites a checkout ref whose checkout path itself holds /hooks/ (CR on #2679)" {
	# progtoken splits at the FIRST /hooks/, so this ref became
	# "core/hooks/task-queue-track.sh", found no launcher, and was left as is.
	"$SCRIPT" --generate
	local co="$TEST_TMP/hooks/core"
	mkdir -p "$co/hooks" "$co/.claude-plugin"
	cp "$(_plugin_checkout)/.claude-plugin/plugin.json" "$co/.claude-plugin/"
	: >"$co/hooks/task-queue-track.sh"
	printf '{"hooks":{"PostToolUse":[{"hooks":[{"type":"command","command":"%s --flag"}]}]}}\n' \
		"$co/hooks/task-queue-track.sh" >"$CLAUDE_SETTINGS_FILE"
	run "$SCRIPT" --migrate
	[ "$status" -eq 0 ] || return 1
	run jq -r '.hooks.PostToolUse[0].hooks[0].command' "$CLAUDE_SETTINGS_FILE"
	# the launcher, with the argument kept
	[ "$output" = "$PLUGIN_LAUNCHER_DIR/task-queue-track.sh --flag" ]
}

# --- (#2697) retired hooks ------------------------------------------------------
# A deleted hook keeps running: settings.json names its launcher, and the
# launcher runs the newest cached release that still ships it (or, once none
# does, allows every call with a fail-open warning). _lib/retired-hooks.sh lists
# such hooks, and this script deletes their launchers (--generate) and their
# plugin-owned registrations (--migrate). Every run here uses a scratch HOME
# as well as the scratch settings file and launcher dir from setup().

_ihl() { run env HOME="$TEST_TMP/home" "$SCRIPT" "$@"; }

_retired() { bash -c '. "$1" && retired_hooks' _ "${BATS_TEST_DIRNAME}/../../../_lib/retired-hooks.sh"; }

# A launcher left behind for each retired hook, as on the operator's machine.
_stale_retired_launchers() {
	local b
	mkdir -p "$PLUGIN_LAUNCHER_DIR" || return 1
	while IFS= read -r b; do
		printf '#!/usr/bin/env bash\nexit 0\n' >"$PLUGIN_LAUNCHER_DIR/$b"
		chmod +x "$PLUGIN_LAUNCHER_DIR/$b"
	done < <(_retired)
}

# The names come from the SSOT, never spelled out here, so these tests follow
# the list and the retired names stay in one file (#2697's done check): sets
# RETIRED_LIST, RETIRED_N (how many) and R1 (the first).
_load_retired() {
	RETIRED_LIST=$(_retired) || return 1
	RETIRED_N=$(printf '%s\n' "$RETIRED_LIST" | grep -c .)
	R1=$(printf '%s\n' "$RETIRED_LIST" | sed -n 1p)
	[ "$RETIRED_N" -ge 1 ] && [ -n "$R1" ]
}

# The operator's real shape (2026-12-20): every retired launcher in the
# PostToolUse/Bash group beside a live hook. Plus: a group holding only a
# retired ref (it must go), an operator's OWN hook of a retired name (not ours:
# it must stay), an already-empty group (somebody else's: it stays), and a
# permissions rule naming a retired launcher (outside .hooks: untouched).
_seed_retired_settings() {
	_load_retired || return 1
	jq -n --arg ld "$PLUGIN_LAUNCHER_DIR" --arg own "$TEST_TMP/home/my-hooks/$R1" --arg r1 "$R1" \
		--argjson retired "$(printf '%s\n' "$RETIRED_LIST" | jq -Rsc 'split("\n") | map(select(length > 0))')" '{
		hooks: {
			PostToolUse: [
				{matcher: "Bash", hooks: ([{type: "command", command: ($ld + "/persist-session-state.sh")}]
					+ [$retired[] | {type: "command", command: ($ld + "/" + .)}])},
				{matcher: "Write", hooks: [{type: "command", command: ($ld + "/" + $r1)}]},
				{matcher: "Read", hooks: [{type: "command", command: $own}]},
				{matcher: "Edit", hooks: []}]},
		permissions: {allow: [("Bash(" + $ld + "/" + $r1 + ":*)")]},
		unrelated: "keep-me"}' >"$CLAUDE_SETTINGS_FILE"
}

@test "the retired list names safe basenames, and none of them is back in hooks/ (#2697)" {
	local b n=0
	while IFS= read -r b; do
		n=$((n + 1))
		[[ $b =~ ^[A-Za-z0-9._-]+\.sh$ ]] || {
			echo "unsafe name in the retired list: '$b'"
			return 1
		}
		[ ! -e "${BATS_TEST_DIRNAME}/../../../hooks/$b" ] || {
			echo "hooks/$b is back, but _lib/retired-hooks.sh still retires it: drop one or the other"
			return 1
		}
	done < <(_retired)
	[ "$n" -ge 3 ]
}

@test "--generate deletes each retired hook's launcher and keeps the rest (#2697)" {
	_stale_retired_launchers || return 1
	_ihl --generate
	[ "$status" -eq 0 ] || {
		echo "status $status: $output"
		return 1
	}
	local b
	while IFS= read -r b; do
		[ ! -e "$PLUGIN_LAUNCHER_DIR/$b" ] || {
			echo "the launcher of retired hook $b is still there"
			return 1
		}
		assert_output_contains "removed the launcher of retired hook: $b" || return 1
	done < <(_retired)
	[ -x "$PLUGIN_LAUNCHER_DIR/persist-session-state.sh" ]
}

@test "--migrate removes retired hooks' plugin-owned registrations and nothing else (#2697)" {
	"$SCRIPT" --generate
	_seed_retired_settings
	_ihl --migrate
	[ "$status" -eq 0 ] || {
		echo "status $status: $output"
		return 1
	}
	# One ref per retired name: the Write group's is the Bash group's string.
	assert_output_contains "removed $RETIRED_N ref(s) to retired hooks" || return 1
	local ld=$PLUGIN_LAUNCHER_DIR
	# The Bash group keeps its live hook and loses every retired one.
	run jq -c '[.hooks.PostToolUse[] | select(.matcher == "Bash") | .hooks[].command]' "$CLAUDE_SETTINGS_FILE"
	[ "$output" = "[\"$ld/persist-session-state.sh\"]" ] || {
		echo "Bash group: $output"
		return 1
	}
	# The Write group held only a retired ref, so it is gone; the already
	# empty Edit group is somebody else's and stays.
	run jq -c '[.hooks.PostToolUse[].matcher]' "$CLAUDE_SETTINGS_FILE"
	[ "$output" = '["Bash","Read","Edit"]' ] || {
		echo "groups: $output"
		return 1
	}
	# The operator's own hook of a retired name is not ours to remove.
	run jq -r '.hooks.PostToolUse[] | select(.matcher == "Read") | .hooks[0].command' "$CLAUDE_SETTINGS_FILE"
	[ "$output" = "$TEST_TMP/home/my-hooks/$R1" ] || return 1
	# Outside .hooks nothing changes.
	run jq -r '.permissions.allow[0], .unrelated' "$CLAUDE_SETTINGS_FILE"
	[ "$output" = "Bash($ld/$R1:*)"$'\n'"keep-me" ]
}

@test "--migrate removes a VERSION-PINNED registration of a retired hook, with no launcher warning (#2697)" {
	_load_retired || return 1
	"$SCRIPT" --generate
	_seed_settings "0.34.108:$R1" "0.34.108:phase1-directive-pending-guard.sh"
	_ihl --migrate
	[ "$status" -eq 0 ] || {
		echo "status $status: $output"
		return 1
	}
	assert_output_lacks "no executable launcher for $R1" || return 1
	run jq -c '[.hooks.PreToolUse[0].hooks[].command]' "$CLAUDE_SETTINGS_FILE"
	[ "$output" = "[\"$PLUGIN_LAUNCHER_DIR/phase1-directive-pending-guard.sh\"]" ] || {
		echo "after: $output"
		return 1
	}
}

@test "--check reports a retired registration as drift and changes nothing (#2697)" {
	"$SCRIPT" --generate
	_seed_retired_settings
	local before
	before=$(cat "$CLAUDE_SETTINGS_FILE")
	_ihl --check
	[ "$status" -eq 1 ] || {
		echo "status $status: $output"
		return 1
	}
	assert_output_contains "would remove $RETIRED_N ref(s) to retired hooks" || return 1
	[ "$(cat "$CLAUDE_SETTINGS_FILE")" = "$before" ]
}

@test "--check reports a retired launcher as drift even with no settings.json (#2697)" {
	_load_retired || return 1
	_stale_retired_launchers || return 1
	rm -f "$CLAUDE_SETTINGS_FILE"
	_ihl --check
	[ "$status" -eq 1 ] || {
		echo "status $status: $output"
		return 1
	}
	assert_output_contains "would remove the launcher of retired hook" || return 1
	[ -x "$PLUGIN_LAUNCHER_DIR/$R1" ]
}

@test "a bare --dry-run previews the settings.json retirement too (#2697)" {
	"$SCRIPT" --generate
	_seed_retired_settings
	local before
	before=$(cat "$CLAUDE_SETTINGS_FILE")
	_ihl --dry-run
	[ "$status" -eq 0 ] || {
		echo "status $status: $output"
		return 1
	}
	assert_output_contains "would remove $RETIRED_N ref(s) to retired hooks" || return 1
	[ "$(cat "$CLAUDE_SETTINGS_FILE")" = "$before" ]
}

@test "a missing retired-hook list is a precondition failure, exit 2, not drift (#2697)" {
	local copy="$TEST_TMP/plugin-copy"
	mkdir -p "$copy/scripts" "$copy/hooks" || return 1
	cp -R "${BATS_TEST_DIRNAME}/../../../_lib" "$copy/_lib" || return 1
	rm -f "${copy:?}/_lib/retired-hooks.sh"
	cp "$SCRIPT" "$copy/scripts/" || return 1
	run env HOME="$TEST_TMP/home" bash "$copy/scripts/install-hook-launchers.sh" --check
	[ "$status" -eq 2 ] || {
		echo "status $status: $output"
		return 1
	}
	assert_output_contains "retired-hooks.sh is missing"
}

@test "--dry-run previews the retirement, changes nothing, exits 0 (#2697)" {
	"$SCRIPT" --generate
	_stale_retired_launchers || return 1
	_seed_retired_settings
	local before
	before=$(cat "$CLAUDE_SETTINGS_FILE")
	_ihl --generate --migrate --dry-run
	[ "$status" -eq 0 ] || {
		echo "status $status: $output"
		return 1
	}
	assert_output_contains "would remove the launcher of retired hook $R1" || return 1
	assert_output_contains "would remove $RETIRED_N ref(s) to retired hooks" || return 1
	[ -x "$PLUGIN_LAUNCHER_DIR/$R1" ] || return 1
	[ "$(cat "$CLAUDE_SETTINGS_FILE")" = "$before" ]
}

@test "--verify FAILS while a retired hook remains, and passes once --generate --migrate ran (#2697)" {
	"$SCRIPT" --generate
	_stock_cache_hook
	_stale_retired_launchers || return 1
	_seed_retired_settings
	_ihl --verify
	[ "$status" -eq 1 ] || {
		echo "status $status: $output"
		return 1
	}
	assert_output_contains "launcher(s) of retired hooks remain" || return 1
	assert_output_contains "$RETIRED_N ref(s) to retired hooks remain" || return 1
	_ihl --generate --migrate
	[ "$status" -eq 0 ] || {
		echo "retire run: status $status: $output"
		return 1
	}
	_ihl --verify
	[ "$status" -eq 0 ] || {
		echo "verify after retiring: status $status: $output"
		return 1
	}
	assert_output_contains "no launcher or registration of a retired hook"
}

@test "retiring is idempotent: a second --generate --migrate changes nothing (#2697)" {
	"$SCRIPT" --generate
	_stale_retired_launchers || return 1
	_seed_retired_settings
	_ihl --generate --migrate
	[ "$status" -eq 0 ] || return 1
	local after
	after=$(cat "$CLAUDE_SETTINGS_FILE")
	_ihl --generate --migrate
	[ "$status" -eq 0 ] || return 1
	assert_output_lacks "removed the launcher of retired hook" || return 1
	assert_output_lacks "ref(s) to retired hooks" || return 1
	[ "$(cat "$CLAUDE_SETTINGS_FILE")" = "$after" ] || return 1
	_ihl --check
	[ "$status" -eq 0 ]
}
