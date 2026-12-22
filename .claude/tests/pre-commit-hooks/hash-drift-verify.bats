#!/usr/bin/env bats
# covers: pre-commit-hooks/hash-drift-verify.sh

setup() {
	REPO_ROOT=$(cd "${BATS_TEST_DIRNAME}/../../.." && pwd) || {
		echo "FATAL: cd to repo root failed" >&2
		return 1
	}
	SHIM="${REPO_ROOT}/pre-commit-hooks/hash-drift-verify.sh"
	TEST_TMP=$(mktemp -d -t hdv.XXXXXX) || {
		echo "FATAL: mktemp failed" >&2
		return 1
	}

	(
		set -e
		mkdir -p "$TEST_TMP/pre-commit-hooks" "$TEST_TMP/scripts" "$TEST_TMP/home/.claude/logs"
		cp "$SHIM" "$TEST_TMP/pre-commit-hooks/hash-drift-verify.sh"
		chmod +x "$TEST_TMP/pre-commit-hooks/hash-drift-verify.sh"
	) || {
		echo "FATAL: fixture init failed" >&2
		return 1
	}
}

teardown() {
	# shellcheck disable=SC2164
	cd /tmp 2>/dev/null || true
	if [ -n "${TEST_TMP:-}" ] && [ -d "$TEST_TMP" ] && [[ $TEST_TMP == */hdv.* ]]; then
		rm -rf "$TEST_TMP"
	fi
}

_write_stub_hash_drift() {
	# $1 = exit code the stub returns
	# Writes args to a file for exact-match assertion + emits stderr for visibility.
	cat >"$TEST_TMP/scripts/hash-drift.sh" <<EOF
#!/bin/bash
printf '%s\n' "\$*" >"$TEST_TMP/stub-args.txt"
echo "stub-hash-drift called: \$*" >&2
exit $1
EOF
	chmod +x "$TEST_TMP/scripts/hash-drift.sh"
}

@test "forwards exit 0 from hash-drift.sh --verify clean" {
	_write_stub_hash_drift 0
	run "$TEST_TMP/pre-commit-hooks/hash-drift-verify.sh"
	[ "$status" -eq 0 ]
	# r2 silent-failure-hunter MEDIUM: assert EXACT args, not substring.
	# Locks the contract: shim passes ONLY `--verify --gate` (#2664: the
	# commit/push gate mode), no extras.
	[ -f "$TEST_TMP/stub-args.txt" ]
	[ "$(cat "$TEST_TMP/stub-args.txt")" = "--verify --gate" ]
}

# (#2664) End to end, the way pre-commit runs it: the shim and the REAL
# hash-drift.sh inside a clone of the release the consumer pins (v0.34.108),
# while the Desktop plugin cache has auto-updated to v0.34.307 only.
_make_clone() { # $1 = dir, $2 = version, $3 = hooks/foo.sh body
	local root=$1
	mkdir -p "$root/pre-commit-hooks" "$root/scripts" "$root/hooks" "$root/_lib" "$root/.claude-plugin" \
		"$root/.github" "$root/skills/ship-pr-cycle"
	cp "$SHIM" "$root/pre-commit-hooks/hash-drift-verify.sh"
	cp "$REPO_ROOT/scripts/hash-drift.sh" "$root/scripts/hash-drift.sh"
	# The plugin-pin reader hash-drift.sh shares with every pin check (#2664).
	cp "$REPO_ROOT/_lib/resolve-plugin-pin.sh" "$REPO_ROOT/_lib/resolve-plugin-identity.sh" "$root/_lib/"
	chmod +x "$root/pre-commit-hooks/hash-drift-verify.sh" "$root/scripts/hash-drift.sh"
	printf '%s\n' "$3" >"$root/hooks/foo.sh"
	printf 'echo wrapper\n' | tee "$root/skills/ship-pr-cycle/SKILL.md" >"$root/skills/ship-pr-cycle/run.sh"
	printf '{"name":"claude-workflow-core","version":"%s"}\n' "$2" >"$root/.claude-plugin/plugin.json"
	(cd "$root" && git init -q && bash scripts/hash-drift.sh --generate >/dev/null 2>&1)
}

@test "pre-commit layout (#2664): an auto-updated plugin cache does not block an unrelated commit" {
	local clone="$TEST_TMP/clone" c="$TEST_TMP/consumer" base="$TEST_TMP/cachebase"
	_make_clone "$clone" 0.34.108 'echo v108' || return 1
	_make_clone "$TEST_TMP/rel307" 0.34.307 'echo v307' || return 1
	mkdir -p "$base/0.34.307/.claude"
	cp "$TEST_TMP/rel307/.claude/.source-hashes.json" "$base/0.34.307/.claude/"
	# A consumer exactly in step with its v0.34.108 pin.
	mkdir -p "$c/.claude/hooks" "$c/stacks"
	cp "$clone/hooks/foo.sh" "$c/.claude/hooks/foo.sh"
	printf 'services: {}\n' >"$c/stacks/compose.yaml"
	printf 'repos:\n  - repo: https://github.com/repbyrepdev/claude-workflow-core\n    rev: v0.34.108\n    hooks:\n      - id: hash-drift-verify\n' \
		>"$c/.pre-commit-config.yaml"
	(cd "$c" && git init -q && git -c core.excludesFile=/dev/null add -A &&
		git -c user.email=t@t -c user.name=t -c commit.gpgsign=false \
			-c core.hooksPath=/dev/null commit -qm synced) || return 1
	# The unrelated change being committed.
	printf 'services: {a: {}}\n' >"$c/stacks/compose.yaml"
	git -C "$c" add stacks/compose.yaml
	run env HASH_DRIFT_PLUGIN_CACHE_BASE="$base" bash -c 'cd "$1" && "$2" 2>&1' _ "$c" "$clone/pre-commit-hooks/hash-drift-verify.sh"
	[ "$status" -eq 0 ] || return 1
	[[ $output != *"drifted"* ]] || return 1
}

@test "the manifest entry is verbose, so a PASSING run still shows the untouched-drift NOTE (#2664)" {
	# --gate reports drift in untouched mirrors as a NOTE with the refresh
	# command and exits 0. pre-commit discards the output of a hook that
	# passes unless the hook sets `verbose: true` — without it that drift,
	# which used to block, would go unseen.
	run yq -r '.[] | select(.id == "hash-drift-verify") | .verbose' "$REPO_ROOT/.pre-commit-hooks.yaml"
	[ "$status" -eq 0 ] || return 1
	[ "$output" = "true" ]
}

@test "forwards exit 1 from hash-drift.sh --verify (drift)" {
	_write_stub_hash_drift 1
	run "$TEST_TMP/pre-commit-hooks/hash-drift-verify.sh"
	[ "$status" -eq 1 ]
}

@test "missing scripts/hash-drift.sh sibling → exit 2 with MISSING-specific diagnostic" {
	run "$TEST_TMP/pre-commit-hooks/hash-drift-verify.sh"
	[ "$status" -eq 2 ]
	[[ $output == *"sibling scripts/hash-drift.sh MISSING"* ]] || return 1
	[[ $output == *"Reinstall the plugin"* ]]
}

@test "non-executable hash-drift.sh → exit 2 with chmod-specific diagnostic" {
	cat >"$TEST_TMP/scripts/hash-drift.sh" <<'EOF'
#!/bin/bash
exit 0
EOF
	# Intentionally NOT chmod +x
	run "$TEST_TMP/pre-commit-hooks/hash-drift-verify.sh"
	[ "$status" -eq 2 ]
	[[ $output == *"NOT EXECUTABLE"* ]] || return 1
	[[ $output == *"chmod +x"* ]]
}

@test "sibling path is a directory → exit 2 with directory-specific diagnostic" {
	mkdir -p "$TEST_TMP/scripts/hash-drift.sh"
	run "$TEST_TMP/pre-commit-hooks/hash-drift-verify.sh"
	[ "$status" -eq 2 ]
	[[ $output == *"is a directory, not a file"* ]]
}

@test "HASH_DRIFT_VERIFY_SKIP=1 bypass exits 0 + writes JSONL audit log (per #148 path)" {
	_write_stub_hash_drift 1
	HASH_DRIFT_VERIFY_SKIP=1 HOME="$TEST_TMP/home" run "$TEST_TMP/pre-commit-hooks/hash-drift-verify.sh"
	[ "$status" -eq 0 ]
	[[ $output == *"HASH_DRIFT_VERIFY_SKIP=1"* ]] || return 1
	[[ $output == *"BYPASS"* ]] || return 1
	# CR Phase 2 MAJOR: log path is hash-drift-skip.jsonl per #148 spec.
	[ -f "$TEST_TMP/home/.claude/logs/hash-drift-skip.jsonl" ]
	jq -e . "$TEST_TMP/home/.claude/logs/hash-drift-skip.jsonl"
	grep -q '"event":"hash-drift-verify-skip"' "$TEST_TMP/home/.claude/logs/hash-drift-skip.jsonl"
}

@test "HASH_DRIFT_VERIFY_SKIP=1 FAILS CLOSED when audit log write fails (mkdir denied)" {
	_write_stub_hash_drift 1
	# Remove the pre-created .claude dir (setup() created it for the
	# happy-path test) + recreate parent as unwritable so mkdir -p
	# .claude/logs inside the shim fails.
	rm -rf "$TEST_TMP/home/.claude"
	mkdir -p "$TEST_TMP/home"
	chmod 0500 "$TEST_TMP/home"
	HASH_DRIFT_VERIFY_SKIP=1 HOME="$TEST_TMP/home" run "$TEST_TMP/pre-commit-hooks/hash-drift-verify.sh"
	# Restore perms for teardown cleanup
	chmod 0755 "$TEST_TMP/home"
	# Per CR Phase 2: bypass must fail-closed when audit-logging fails.
	[ "$status" -eq 2 ]
	[[ $output == *"audit log write FAILED"* ]] || return 1
	[[ $output == *"#148"* ]]
}

@test "extra args rejected with exit 2 + clear message (locked-down contract)" {
	_write_stub_hash_drift 0
	run "$TEST_TMP/pre-commit-hooks/hash-drift-verify.sh" --json --plugin-cache /tmp/x
	[ "$status" -eq 2 ]
	[[ $output == *"this shim hardcodes --verify"* ]] || return 1
	[[ $output == *"extra args rejected"* ]] || return 1
	# Stub should NOT have been invoked.
	[ ! -f "$TEST_TMP/stub-args.txt" ]
}
