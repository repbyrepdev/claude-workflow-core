#!/usr/bin/env bats
# covers: _lib/lint-log.sh _lib/lint-gate-core.sh

# v0.30.G (#194): round-trip + field-name lock for the lint-run.jsonl helpers.
# The hash field is `content_hash` (sha256 of FILE CONTENT), renamed from the
# misleading `sha` so it isn't conflated with commit-sha logs. These tests
# assert the append/verdict round-trip works AND that the on-disk field is
# `content_hash`, not `sha`.
#
# SC2030/SC2031: the #2706 helpers read bats' $output and $status, which each
# @test's `run` sets in that test's own subshell — the intended scope.
# shellcheck disable=SC2030,SC2031

setup() {
	LIB="${BATS_TEST_DIRNAME}/../../../_lib/lint-log.sh"
	[ -f "$LIB" ]
	command -v jq >/dev/null
	# Need a sha256 tool for the round-trip; skip if neither present.
	command -v sha256sum >/dev/null 2>&1 || command -v shasum >/dev/null 2>&1 || skip "no sha256 tool"
	TEST_TMP=$(mktemp -d -t lint-log.XXXXXX)
	# lint_log_append resolves repo root via git; init one so the log lands
	# under $TEST_TMP/.claude/logs/.
	(cd "$TEST_TMP" && git init -q && git config user.email t@t.t && git config user.name t)
}

teardown() {
	[ -n "${TEST_TMP:-}" ] && [ -d "$TEST_TMP" ] && rm -rf "$TEST_TMP"
	return 0
}

@test "append then verdict returns pass for unchanged content" {
	# shellcheck source=/dev/null
	source "$LIB"
	(
		cd "$TEST_TMP" || exit 1
		echo 'echo hi' >f.sh
		lint_log_append f.sh shellcheck pass 0 "clean"
		v=$(lint_log_verdict f.sh shellcheck)
		[ "$v" = pass ]
	)
}

@test "on-disk field is content_hash, NOT sha (#194 rename lock)" {
	# shellcheck source=/dev/null
	source "$LIB"
	(
		cd "$TEST_TMP" || exit 1
		echo 'echo hi' >f.sh
		lint_log_append f.sh shellcheck pass 0 "clean"
		entry=$(tail -1 .claude/logs/lint-run.jsonl)
		# content_hash present + 64-char sha256; legacy `sha` key absent.
		ch=$(printf '%s' "$entry" | jq -r '.content_hash')
		[ "${#ch}" -eq 64 ]
		[ "$(printf '%s' "$entry" | jq -r 'has("sha")')" = false ]
	)
}

@test "verdict is unknown after content changes (hash mismatch)" {
	# shellcheck source=/dev/null
	source "$LIB"
	(
		cd "$TEST_TMP" || exit 1
		echo 'echo hi' >f.sh
		lint_log_append f.sh shellcheck pass 0 "clean"
		echo 'echo changed' >f.sh # content hash now differs
		run lint_log_verdict f.sh shellcheck
		[ "$output" = unknown ]
		[ "$status" -eq 2 ]
	)
}

@test "verdict is unknown for a file with no log entry" {
	# shellcheck source=/dev/null
	source "$LIB"
	(
		cd "$TEST_TMP" || exit 1
		echo 'x' >never-linted.sh
		run lint_log_verdict never-linted.sh shellcheck
		[ "$output" = unknown ]
		[ "$status" -eq 2 ]
	)
}

@test "mixed log: legacy sha-keyed entry ignored; new content_hash wins (#194 transition)" {
	# The exact transition scenario from the rename: a log with BOTH a legacy
	# `sha`-keyed entry AND a new `content_hash` entry. The legacy entry (even
	# at a matching hash value) must be IGNORED (verdict keys on content_hash),
	# so a stale legacy `fail` can never override a fresh `content_hash` pass.
	# Guards against a "backward-compat" refactor that re-matches `.sha`.
	# shellcheck source=/dev/null
	source "$LIB"
	(
		cd "$TEST_TMP" || exit 1
		echo 'echo hi' >f.sh
		h=$(lint_sha256_file f.sh)
		mkdir -p .claude/logs
		# Legacy entry: same hash value but under the OLD `sha` key, status fail.
		printf '{"ts":"2020-01-01T00:00:00Z","sha":"%s","file":"f.sh","linter":"shellcheck","status":"fail","issues":9,"detail":"legacy"}\n' "$h" >.claude/logs/lint-run.jsonl
		# Legacy-only → verdict must be unknown (NOT fail — the old key is ignored).
		run lint_log_verdict f.sh shellcheck
		[ "$output" = unknown ]
		[ "$status" -eq 2 ]
		# Now append a fresh content_hash PASS; mixed log → pass must win.
		lint_log_append f.sh shellcheck pass 0 "fresh"
		v=$(lint_log_verdict f.sh shellcheck)
		[ "$v" = pass ]
	)
}

@test "a verdict counts for the version and the options that gave it (#2720)" {
	local verdict options="-S warning" version
	cd "$TEST_TMP" || return 1
	echo 'echo hi' >f.sh
	# As Homebrew does it: the link stays, and points to another version.
	mkdir bin
	for version in 1 2; do
		mkdir -p "cellar/$version"
		printf '#!/bin/sh\n' >"cellar/$version/shellcheck"
		chmod +x "cellar/$version/shellcheck"
	done
	ln -s ../cellar/1/shellcheck bin/shellcheck
	# What lint_tool finds: this program, with the options of the moment.
	# shellcheck disable=SC2329  # called by the library under test
	lint_tool() {
		# shellcheck disable=SC2034,SC2206  # read there; two words
		LINT_TOOL=("$TEST_TMP/bin/$1" $options)
	}
	# shellcheck source=/dev/null
	source "$LIB"
	verdict() { verdict=$(lint_log_verdict f.sh shellcheck 2>/dev/null) || true; }
	lint_log_append f.sh shellcheck pass 0 ""
	[ "$(jq -r .tool .claude/logs/lint-run.jsonl)" = "$TEST_TMP/bin/shellcheck -S warning (../cellar/1/shellcheck)" ]
	verdict
	[ "$verdict" = pass ]
	ln -sfn ../cellar/2/shellcheck bin/shellcheck
	verdict
	[ "$verdict" = unknown ]
	lint_log_append f.sh shellcheck fail 1 "a new rule"
	verdict
	[ "$verdict" = fail ]
	ln -sfn ../cellar/1/shellcheck bin/shellcheck
	verdict
	[ "$verdict" = pass ]
	options="-S style"
	verdict
	[ "$verdict" = unknown ]
	# Nor does a row from before the field was there.
	options="-S warning"
	jq -c 'del(.tool)' .claude/logs/lint-run.jsonl >old.jsonl
	mv old.jsonl .claude/logs/lint-run.jsonl
	verdict
	[ "$verdict" = unknown ]
}

@test "the library finds the tools by itself, and a verdict names one (#2720)" {
	cd "$TEST_TMP" || return 1
	echo 'echo hi' >f.sh
	mkdir bin
	printf '#!/bin/sh\n' >bin/shellcheck
	chmod +x bin/shellcheck
	PATH="$TEST_TMP/bin:$PATH" REPO_ROOT="$TEST_TMP" run bash -c '. "$1" && lint_log_append f.sh shellcheck pass 0 "" &&
		lint_log_verdict f.sh shellcheck' _ "$LIB"
	[ "$status" -eq 0 ]
	[ "$output" = pass ]
	[ "$(jq -r .tool .claude/logs/lint-run.jsonl)" = "$TEST_TMP/bin/shellcheck -S warning" ]
}

@test "multi-linter: verdict selects the right linter (no cross-linter bleed)" {
	# file + content_hash match but a DIFFERENT linter must not satisfy the
	# query — guards the .linter clause in the verdict selector.
	# shellcheck source=/dev/null
	source "$LIB"
	(
		cd "$TEST_TMP" || exit 1
		echo 'echo hi' >f.sh
		lint_log_append f.sh shellcheck pass 0 "sc clean"
		lint_log_append f.sh shfmt fail 2 "shfmt diff"
		# assign-then-test (avoid inline $() under set -e) — shellcheck=pass.
		sc=$(lint_log_verdict f.sh shellcheck) || true
		[ "$sc" = pass ]
		# shfmt entry is fail → verdict fail/1 (different linter, not bled).
		sf=$(lint_log_verdict f.sh shfmt) || true
		[ "$sf" = fail ]
	)
}

@test "fail verdict round-trips with detail on stderr" {
	# shellcheck source=/dev/null
	source "$LIB"
	(
		cd "$TEST_TMP" || exit 1
		echo 'bad' >f.sh
		lint_log_append f.sh shellcheck fail 3 "SC1000 example"
		# --separate-stderr so $output is stdout (the 'fail' verdict) and
		# $stderr is the detail line. Keeps the explicit status/output
		# assertions AND additionally asserts the detail text round-trips
		# (CR #202: previously only 'fail' + rc were checked, so a dropped
		# detail would have passed silently).
		run --separate-stderr lint_log_verdict f.sh shellcheck
		[ "$status" -eq 1 ]
		[ "$output" = fail ]
		# shellcheck disable=SC2154  # $stderr is set by bats `run --separate-stderr`
		[[ $stderr == *"SC1000 example"* ]] || return 1
	)
}

# ---- the lint gate skips unchanged plugin copies (#2706) ----------------------
#
# A consumer's lint gate ran the machine's own shellcheck on the plugin files
# refresh-from-source.sh copies in. A newer shellcheck than the one the plugin
# pins (0.12's SC2337) then refused byte-identical copies. Here shellcheck is a
# stub that always fails, the consumer pins v9.9.9, and a fake plugin cache
# holds that release's manifest. The commit-time gate runs from this checkout.

_lg_fixture() { # $1 = the release the consumer pins
	PLUGIN_ROOT=$(cd "${BATS_TEST_DIRNAME}/../../.." && pwd)
	CONS="$TEST_TMP/consumer"
	CACHE="$TEST_TMP/cache"
	STUBS="$TEST_TMP/stubs"
	mkdir -p "$CONS/.claude/hooks" "$STUBS" "$CACHE/9.9.9/.claude" "$CACHE/9.9.9/.claude-plugin"
	git -C "$CONS" init -q || return 1
	printf '%s\n' 'repos:' '  - repo: https://github.com/repbyrepdev/claude-workflow-core' \
		"    rev: v$1" '    hooks:' '      - id: lint-gate' >"$CONS/.pre-commit-config.yaml"
	git -C "$CONS" add .pre-commit-config.yaml || return 1
	git -C "$CONS" -c core.hooksPath=/dev/null -c commit.gpgsign=false -c user.email=t@t -c user.name=t \
		commit -q -m pin || return 1
	printf '%s\n' '#!/bin/bash' 'echo copied' >"$CONS/.claude/hooks/copied.sh"
	local h
	if command -v sha256sum >/dev/null 2>&1; then
		h=$(sha256sum "$CONS/.claude/hooks/copied.sh" | awk '{print $1}')
	else
		h=$(shasum -a 256 "$CONS/.claude/hooks/copied.sh" | awk '{print $1}')
	fi
	jq -n --arg h "$h" '{schema_version: 1, algorithm: "sha256", files: {"hooks/copied.sh": $h}}' \
		>"$CACHE/9.9.9/.claude/.source-hashes.json" || return 1
	printf '{"version": "9.9.9"}\n' >"$CACHE/9.9.9/.claude-plugin/plugin.json"
	printf '%s\n' '#!/bin/bash' 'echo "In $1 line 1:"' 'echo "SC2337 (stub): always fails"' 'exit 1' >"$STUBS/shellcheck"
	printf '%s\n' '#!/bin/bash' 'exit 0' >"$STUBS/shfmt"
	chmod +x "$STUBS/shellcheck" "$STUBS/shfmt"
	git -C "$CONS" add .claude/hooks/copied.sh || return 1
}

_lg_gate() { # the commit-time gate, run in the consumer
	run bash -c 'cd "$1" && PATH="$2:$PATH" HASH_DRIFT_PLUGIN_CACHE_BASE="$3" "$4"' \
		_ "$CONS" "$STUBS" "$CACHE" "$PLUGIN_ROOT/pre-commit-hooks/lint-gate.sh"
}

_lg_refused() { # the copy was linted and refused, and not skipped
	[ "$status" -eq 1 ] || {
		echo "expected the gate to refuse (1), got $status: $output"
		return 1
	}
	case "$output" in
	*".claude/hooks/copied.sh (shellcheck): fail"*) ;;
	*)
		echo "expected the copy to be linted and refused: $output"
		return 1
		;;
	esac
	case "$output" in
	*"lint-gate: skipped"*)
		echo "the copy was linted but also reported as skipped: $output"
		return 1
		;;
	esac
}

@test "#2706: an unchanged copy of the plugin's file is skipped, and the skip is named" {
	_lg_fixture 9.9.9 || return 1
	_lg_gate
	[ "$status" -eq 0 ] || {
		echo "an unchanged plugin copy was refused (rc $status): $output"
		return 1
	}
	case "$output" in
	*"lint-gate: skipped .claude/hooks/copied.sh — an unchanged copy of the plugin's hooks/copied.sh (v9.9.9)"*) ;;
	*)
		echo "the skip is not named: $output"
		return 1
		;;
	esac
}

@test "#2706: a fail already logged for an unchanged copy (lint-dispatch's path) does not block either" {
	_lg_fixture 9.9.9 || return 1
	# The PostToolUse lint-dispatch logs a fail at the copy's hash; the
	# linter stub passes now, so only that logged fail could refuse.
	# shellcheck source=/dev/null
	(cd "$CONS" && . "$LIB" && lint_log_append .claude/hooks/copied.sh shellcheck fail 1 "SC2337 (logged)") || return 1
	printf '%s\n' '#!/bin/bash' 'exit 0' >"$STUBS/shellcheck"
	_lg_gate
	[ "$status" -eq 0 ] || {
		echo "a logged fail for an unchanged copy blocked (rc $status): $output"
		return 1
	}
	case "$output" in
	*"lint-gate: skipped .claude/hooks/copied.sh"*) ;;
	*)
		echo "the skip is not named: $output"
		return 1
		;;
	esac
}

@test "#2706: the same copy, edited in the consumer, is linted and refused" {
	_lg_fixture 9.9.9 || return 1
	printf '%s\n' 'echo edited' >>"$CONS/.claude/hooks/copied.sh"
	git -C "$CONS" add .claude/hooks/copied.sh || return 1
	_lg_gate
	_lg_refused || return 1
}

@test "#2706: in the plugin repo itself, nothing is skipped" {
	_lg_fixture 9.9.9 || return 1
	mkdir -p "$CONS/.claude-plugin"
	printf '{"version": "9.9.9"}\n' >"$CONS/.claude-plugin/plugin.json"
	_lg_gate
	_lg_refused || return 1
}

@test "#2706: a pin with no installed release falls back to linting, not to another release" {
	# The consumer pins v9.9.8; only v9.9.9's manifest is installed, and the
	# copy matches it. It is never matched against a release it does not pin.
	_lg_fixture 9.9.8 || return 1
	_lg_gate
	_lg_refused || return 1
}

@test "#2706: a pinned manifest that does not parse falls back to linting" {
	_lg_fixture 9.9.9 || return 1
	printf '{ broken\n' >"$CACHE/9.9.9/.claude/.source-hashes.json"
	_lg_gate
	_lg_refused || return 1
}

# ---- the linters that the commit hooks run (#2720) ----------------------------

# The linters that $ROOT pins, as pre-commit would have installed them: each
# notes how it was called, and shfmt sees a formatting diff until it writes.
_pinned_linters() {
	local name
	export PRE_COMMIT_HOME="$TEST_TMP/store"
	mkdir -p "$PRE_COMMIT_HOME/pinned/py_env-python3/bin" || return 1
	sqlite3 "$PRE_COMMIT_HOME/db.db" 'CREATE TABLE repos (repo TEXT, ref TEXT, path TEXT)' \
		"INSERT INTO repos VALUES ('https://example.com/linters', 'v1', '$PRE_COMMIT_HOME/pinned')" || return 1
	printf '%s\n' 'repos:' '  - repo: https://example.com/linters' '    rev: v1' '    hooks:' \
		'      - id: shellcheck' '        args: [-S, info]' '      - id: shfmt' '        args: [-w, -s]' \
		'      - id: yamllint' '        args: []' '      - id: actionlint' '        args: []' >"$ROOT/.pre-commit-config.yaml"
	for name in shellcheck shfmt yamllint actionlint; do
		printf '%s\n' '#!/bin/sh' "echo \"$name \$*\" >>'$TEST_TMP/called'" 'case "$*" in *-d*) echo a-diff ;; esac' \
			>"$PRE_COMMIT_HOME/pinned/py_env-python3/bin/$name"
	done
	chmod +x "$PRE_COMMIT_HOME"/pinned/py_env-python3/bin/*
}

@test "#2720: the gate lints with the version and the options that the commit hooks use" {
	ROOT="$TEST_TMP/repo"
	mkdir -p "$ROOT/.github/workflows"
	git -C "$ROOT" init -q
	_pinned_linters
	# The ones on PATH would refuse each of these files.
	printf '#!/bin/bash\nset -u\ncd nowhere\n' >"$ROOT/a.sh"
	printf 'key: [unclosed\n' >"$ROOT/a.yml"
	printf 'on: push\nnope: 1\n' >"$ROOT/.github/workflows/a.yml"
	git -C "$ROOT" add -A
	run bash -c 'cd "$1" && "$2"' _ "$ROOT" "$BATS_TEST_DIRNAME/../../../pre-commit-hooks/lint-gate.sh"
	# Of the four, only the stand-in for shfmt finds something.
	[ "$status" -eq 1 ]
	[ "$(grep -c '✗' <<<"$output")" -eq 1 ]
	grep -qF '✗ a.sh (shfmt): fail' <<<"$output"
	sort "$TEST_TMP/called" | diff - <(printf '%s\n' 'actionlint .github/workflows/a.yml' 'shellcheck -S info a.sh' \
		'shfmt -s -d a.sh' 'yamllint .github/workflows/a.yml' 'yamllint .pre-commit-config.yaml' 'yamllint a.yml')
	# What to run is the pinned one too.
	run jq -r 'select(.linter == "shfmt") | .detail' "$ROOT/.claude/logs/lint-run.jsonl"
	[ "$output" = "formatting diff — run $PRE_COMMIT_HOME/pinned/py_env-python3/bin/shfmt -s -w a.sh" ]
}
