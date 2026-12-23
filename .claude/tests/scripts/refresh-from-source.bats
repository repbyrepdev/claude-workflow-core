#!/usr/bin/env bats
# covers: scripts/refresh-from-source.sh

load ../assert

setup() {
	REPO_ROOT=$(cd "${BATS_TEST_DIRNAME}/../../.." 2>&1 && pwd) || {
		echo "FATAL: cd failed: $REPO_ROOT" >&2
		return 1
	}
	SCRIPT="${REPO_ROOT}/scripts/refresh-from-source.sh"
	TEST_TMP=$(mktemp -d -t rfs.XXXXXX) || {
		echo "FATAL: mktemp failed" >&2
		return 1
	}
	# Build a self-contained mini plugin-tree under TEST_TMP/plugin and a
	# consumer-tree under TEST_TMP/consumer so we can exercise the script
	# in isolation.
	(
		set -e
		PLUGIN="$TEST_TMP/plugin"
		mkdir -p "$PLUGIN/scripts" "$PLUGIN/.claude" "$PLUGIN/.github" \
			"$PLUGIN/.claude-plugin" "$PLUGIN/_lib"
		cp "$SCRIPT" "$PLUGIN/scripts/refresh-from-source.sh"
		chmod +x "$PLUGIN/scripts/refresh-from-source.sh"
		# The pin reader + the identity it reads the plugin's repo from
		# (#2664). Not in the fixture's .source-hashes.json, so not copied.
		cp "$REPO_ROOT/_lib/resolve-plugin-pin.sh" "$REPO_ROOT/_lib/resolve-plugin-identity.sh" "$PLUGIN/_lib/"
		# Minimal plugin.json: version lookup + identity.
		cat >"$PLUGIN/.claude-plugin/plugin.json" <<'JSON'
{"name":"test","version":"9.9.9","repository":"https://github.com/repbyrepdev/claude-workflow-core"}
JSON
		# The pre-commit hooks this release has (#2719).
		printf -- '- id: bash-safety\n- id: hash-drift-verify\n' >"$PLUGIN/.pre-commit-hooks.yaml"
		# Minimal consumers.yml
		cat >"$PLUGIN/.github/consumers.yml" <<YAML
schema_version: 1
consumers:
  - name: alpha
    repo: org/alpha
    local_path: $TEST_TMP/consumer
    overrides_file: .claude/local-overrides.yml
    bootstrap_date: 2026-05-28
    contact: "@t"
    notes: "test fixture"
YAML
		# Two source files for the cascade test.
		echo "echo source-A" >"$PLUGIN/_lib/file-a.sh"
		echo "echo source-B" >"$PLUGIN/_lib/file-b.sh"
		# Compute hashes for .source-hashes.json
		hash_a=$(shasum -a 256 "$PLUGIN/_lib/file-a.sh" | awk '{print $1}')
		hash_b=$(shasum -a 256 "$PLUGIN/_lib/file-b.sh" | awk '{print $1}')
		cat >"$PLUGIN/.claude/.source-hashes.json" <<JSON
{
  "algorithm": "sha256",
  "files": {
    "_lib/file-a.sh": "$hash_a",
    "_lib/file-b.sh": "$hash_b"
  }
}
JSON
		# Consumer dir — no copies yet (all-missing initial state).
		mkdir -p "$TEST_TMP/consumer/.claude"
	) || {
		echo "FATAL: fixture init failed" >&2
		return 1
	}
}

teardown() {
	# shellcheck disable=SC2164
	cd /tmp 2>/dev/null || cd "${BATS_TEST_DIRNAME:-/}" 2>/dev/null || true
	if [ -n "${TEST_TMP:-}" ] && [ -d "$TEST_TMP" ] && [[ $TEST_TMP == */rfs.* ]]; then
		rm -rf "$TEST_TMP"
	fi
}

@test "--help emits usage" {
	run "$SCRIPT" --help
	[ "$status" -eq 0 ]
	[[ $output == *"Usage"* ]] || return 1
	[[ $output == *"--consumer"* ]] || return 1
	[[ $output == *"--all-consumers"* ]] || return 1
	[[ $output == *"--dry-run"* ]]
}

@test "fails when no target arg given" {
	run "$SCRIPT"
	[ "$status" -eq 2 ]
	[[ $output == *"must specify ONE of"* ]]
}

@test "fails when multiple target args given (mutually exclusive)" {
	run "$SCRIPT" --consumer alpha --all-consumers
	[ "$status" -eq 2 ]
	[[ $output == *"mutually exclusive"* ]]
}

@test "fails on unknown consumer name" {
	cd "$TEST_TMP/plugin" || return 1
	run scripts/refresh-from-source.sh --consumer nonexistent --dry-run
	[ "$status" -eq 2 ]
	[[ $output == *"not found"* ]]
}

@test "dry-run copies 2 missing files (DIFF + would-copy)" {
	cd "$TEST_TMP/plugin" || return 1
	run scripts/refresh-from-source.sh --consumer alpha --dry-run
	[ "$status" -eq 0 ]
	[[ $output == *"DIFF"* ]] || return 1
	[[ $output == *"file-a.sh"* ]] || return 1
	[[ $output == *"file-b.sh"* ]] || return 1
	[[ $output == *"replaced=2"* ]] || return 1
	# No files actually copied — dry-run.
	[ ! -f "$TEST_TMP/consumer/.claude/_lib/file-a.sh" ]
}

@test "real run copies 2 missing files atomically" {
	cd "$TEST_TMP/plugin" || return 1
	run scripts/refresh-from-source.sh --consumer alpha
	[ "$status" -eq 0 ]
	[[ $output == *"REPLACED"* ]] || return 1
	[ -f "$TEST_TMP/consumer/.claude/_lib/file-a.sh" ]
	[ -f "$TEST_TMP/consumer/.claude/_lib/file-b.sh" ]
	# Content matches source.
	[ "$(cat "$TEST_TMP/consumer/.claude/_lib/file-a.sh")" = "echo source-A" ]
}

@test "second run is idempotent (zero replacements)" {
	cd "$TEST_TMP/plugin" || return 1
	scripts/refresh-from-source.sh --consumer alpha >/dev/null 2>&1
	run scripts/refresh-from-source.sh --consumer alpha
	[ "$status" -eq 0 ]
	[[ $output == *"clean=2"* ]] || return 1
	[[ $output == *"replaced=0"* ]]
}

@test "honors local-overrides skip-list" {
	cd "$TEST_TMP/plugin" || return 1
	# Add an override skipping file-a.
	cat >"$TEST_TMP/consumer/.claude/local-overrides.yml" <<'YAML'
schema_version: 1
overrides:
  - path: .claude/_lib/file-a.sh
    category: domain-extension
    reason: "Test override; consumer keeps its own copy"
    added: "2026-05-28"
YAML
	run scripts/refresh-from-source.sh --consumer alpha --dry-run
	[ "$status" -eq 0 ]
	[[ $output == *"OVERRIDE"* ]] || return 1
	[[ $output == *"file-a.sh"* ]] || return 1
	[[ $output == *"overridden=1"* ]] || return 1
	# file-b not overridden — still appears in DIFF.
	[[ $output == *"DIFF"* ]] || return 1
	[[ $output == *"file-b.sh"* ]]
}

@test "--consumer-path bypasses consumers.yml lookup" {
	cd "$TEST_TMP/plugin" || return 1
	run scripts/refresh-from-source.sh --consumer-path "$TEST_TMP/consumer" --dry-run
	[ "$status" -eq 0 ]
	[[ $output == *"replaced=2"* ]]
}

@test "maps skills/ship-pr-cycle/run.sh under consumer .claude/skills, not repo-root (#2237)" {
	# #2237: the skills/* path-map arm must place the wrapper under the
	# consumer's .claude/skills/ (mirroring hooks/_lib), NOT verbatim at
	# repo-root skills/ where the consumer never loads it. A revert dropping
	# `skills/*` from the case would copy it to the wrong place + re-introduce
	# the phase1 deadlock with the suite still green.
	PLUGIN="$TEST_TMP/plugin"
	mkdir -p "$PLUGIN/skills/ship-pr-cycle"
	echo "echo wrapper" >"$PLUGIN/skills/ship-pr-cycle/run.sh"
	hash_a=$(shasum -a 256 "$PLUGIN/_lib/file-a.sh" | awk '{print $1}')
	hash_b=$(shasum -a 256 "$PLUGIN/_lib/file-b.sh" | awk '{print $1}')
	hash_w=$(shasum -a 256 "$PLUGIN/skills/ship-pr-cycle/run.sh" | awk '{print $1}')
	cat >"$PLUGIN/.claude/.source-hashes.json" <<JSON
{
  "algorithm": "sha256",
  "files": {
    "_lib/file-a.sh": "$hash_a",
    "_lib/file-b.sh": "$hash_b",
    "skills/ship-pr-cycle/run.sh": "$hash_w"
  }
}
JSON
	cd "$PLUGIN" || return 1
	run scripts/refresh-from-source.sh --consumer alpha
	[ "$status" -eq 0 ]
	[ -f "$TEST_TMP/consumer/.claude/skills/ship-pr-cycle/run.sh" ]
	[ ! -f "$TEST_TMP/consumer/skills/ship-pr-cycle/run.sh" ]
	[ "$(cat "$TEST_TMP/consumer/.claude/skills/ship-pr-cycle/run.sh")" = "echo wrapper" ]
}

@test "--files filters to subset" {
	cd "$TEST_TMP/plugin" || return 1
	run scripts/refresh-from-source.sh --consumer alpha --files _lib/file-a.sh --dry-run
	[ "$status" -eq 0 ]
	# file-a in subset → DIFF; file-b filtered out (no DIFF for it).
	[[ $output == *"file-a.sh"* ]] || return 1
	[[ $output == *"replaced=1"* ]]
}

@test "writes audit log on real run" {
	cd "$TEST_TMP/plugin" || return 1
	run scripts/refresh-from-source.sh --consumer alpha
	[ "$status" -eq 0 ]
	[ -f "$TEST_TMP/consumer/.claude/logs/refresh-from-source.jsonl" ]
	# Latest entry has the expected counts.
	last=$(tail -1 "$TEST_TMP/consumer/.claude/logs/refresh-from-source.jsonl")
	echo "$last" | jq -e '.files_replaced == 2'
	echo "$last" | jq -e '.plugin_version == "9.9.9"'
}

@test "preserves executable bit when source is executable" {
	cd "$TEST_TMP/plugin" || return 1
	chmod +x "$TEST_TMP/plugin/_lib/file-a.sh"
	# Re-hash after chmod (shasum is content-only; should match).
	hash_a=$(shasum -a 256 "$TEST_TMP/plugin/_lib/file-a.sh" | awk '{print $1}')
	hash_b=$(shasum -a 256 "$TEST_TMP/plugin/_lib/file-b.sh" | awk '{print $1}')
	cat >"$TEST_TMP/plugin/.claude/.source-hashes.json" <<JSON
{
  "algorithm": "sha256",
  "files": {
    "_lib/file-a.sh": "$hash_a",
    "_lib/file-b.sh": "$hash_b"
  }
}
JSON
	run scripts/refresh-from-source.sh --consumer alpha
	[ "$status" -eq 0 ]
	[ -x "$TEST_TMP/consumer/.claude/_lib/file-a.sh" ]
}

# #232 — .github byte-SSOT files map VERBATIM to the consumer repo root (the
# way hooks/_lib map under .claude/). Augment the fixture manifest with a
# .github entry and assert the propagation target.
_register_github_ssot() {
	mkdir -p "$TEST_TMP/plugin/.github"
	printf '## Summary\n' >"$TEST_TMP/plugin/.github/pull_request_template.md"
	local hp ha hb
	hp=$(shasum -a 256 "$TEST_TMP/plugin/.github/pull_request_template.md" | awk '{print $1}')
	ha=$(shasum -a 256 "$TEST_TMP/plugin/_lib/file-a.sh" | awk '{print $1}')
	hb=$(shasum -a 256 "$TEST_TMP/plugin/_lib/file-b.sh" | awk '{print $1}')
	cat >"$TEST_TMP/plugin/.claude/.source-hashes.json" <<JSON
{
  "algorithm": "sha256",
  "files": {
    "_lib/file-a.sh": "$ha",
    "_lib/file-b.sh": "$hb",
    ".github/pull_request_template.md": "$hp"
  }
}
JSON
}

@test "propagates .github SSOT file to consumer REPO ROOT, not under .claude/ (#232)" {
	cd "$TEST_TMP/plugin" || return 1
	_register_github_ssot
	run scripts/refresh-from-source.sh --consumer alpha
	[ "$status" -eq 0 ]
	# .github file landed at the consumer REPO ROOT.
	[ -f "$TEST_TMP/consumer/.github/pull_request_template.md" ]
	# NOT under .claude/ (the pre-#232 mis-mapping that would silently miss).
	[ ! -f "$TEST_TMP/consumer/.claude/.github/pull_request_template.md" ]
	[ "$(cat "$TEST_TMP/consumer/.github/pull_request_template.md")" = "## Summary" ]
	# hooks/_lib still map under .claude/.
	[ -f "$TEST_TMP/consumer/.claude/_lib/file-a.sh" ]
	# Idempotency (#232 r2 pr-test-analyzer): a second run sees the .github
	# file already in place → clean, zero replacements (the verbatim-repo-root
	# mapping + hash-compare are stable across runs).
	run scripts/refresh-from-source.sh --consumer alpha
	[ "$status" -eq 0 ]
	[[ $output == *"clean=3"* ]] || return 1
	[[ $output == *"replaced=0"* ]]
}

# ---------------------------------------------------------------------------
# #2664 — a refresh keeps the consumer's plugin pin in step with the files it
# copies. The consumer pins this plugin's pre-commit hooks by `rev:` in
# .pre-commit-config.yaml; a refresh that left it behind kept pre-commit on the
# old hook code and broke ship-pr-cycle's pinned-driver lookup.
# ---------------------------------------------------------------------------

# A config shaped like media-server's: other repos with their own rev:, a
# comment inside the plugin block, and a local repo after it.
_write_pinned_config() { # $1 = the plugin rev line's value as written, [$2 = its repo: value]
	cat >"$TEST_TMP/consumer/.pre-commit-config.yaml" <<YAML
repos:
  - repo: https://github.com/adrienverge/yamllint
    rev: v1.38.0
    hooks:
      - id: yamllint

  # ---- Plugin-provided generic hooks ----
  - repo: ${2:-https://github.com/repbyrepdev/claude-workflow-core}
    rev: $1
    hooks:
      - id: bash-safety
      # hash-drift-verify blocks a commit that drifts a mirror
      - id: hash-drift-verify

  - repo: local
    hooks:
      - id: block-env-files
        name: Block plaintext .env files
        entry: bash -c 'exit 1'
        language: system
YAML
}

# The plugin rev the config pins, read the way hash-drift.sh reads it.
_pinned_rev() {
	yq -r '.repos[] | select(.repo == "https://github.com/repbyrepdev/claude-workflow-core") | .rev' \
		"$TEST_TMP/consumer/.pre-commit-config.yaml"
}

@test "real run bumps ONLY the claude-workflow-core rev: to the refreshed version (#2664)" {
	_write_pinned_config v0.34.108
	cp "$TEST_TMP/consumer/.pre-commit-config.yaml" "$TEST_TMP/config.before"
	cd "$TEST_TMP/plugin" || return 1
	run scripts/refresh-from-source.sh --consumer alpha
	[ "$status" -eq 0 ] || return 1
	[ "$(_pinned_rev)" = "v9.9.9" ] || return 1
	assert_output_contains "v0.34.108 → v9.9.9" || return 1
	# Exactly one line changed — the other repos' rev: lines, the comments and
	# the layout are untouched.
	run diff "$TEST_TMP/config.before" "$TEST_TMP/consumer/.pre-commit-config.yaml"
	[ "$(printf '%s\n' "$output" | grep -c '^[<>]')" -eq 2 ] || return 1
	assert_output_contains "<     rev: v0.34.108" || return 1
	assert_output_contains ">     rev: v9.9.9"
}

@test "the pin bump keeps the value's quotes and a trailing comment (#2664)" {
	_write_pinned_config '"v0.34.108"  # frozen: abc123'
	cd "$TEST_TMP/plugin" || return 1
	run scripts/refresh-from-source.sh --consumer alpha
	[ "$status" -eq 0 ] || return 1
	grep -qxF '    rev: "v9.9.9"  # frozen: abc123' "$TEST_TMP/consumer/.pre-commit-config.yaml"
}

@test "dry-run reports the pin bump without writing it (#2664)" {
	_write_pinned_config v0.34.108
	cd "$TEST_TMP/plugin" || return 1
	run scripts/refresh-from-source.sh --consumer alpha --dry-run
	[ "$status" -eq 0 ] || return 1
	assert_output_contains "v0.34.108 → v9.9.9 (would bump)" || return 1
	[ "$(_pinned_rev)" = "v0.34.108" ]
}

@test "refuses BEFORE copying when it cannot locate the plugin rev: line (#2664)" {
	# A flow-style entry pins the plugin (yq reads it) but has no rev: line of
	# its own to rewrite. Copying the files anyway would leave them out of step
	# with the pin, so nothing is copied.
	cat >"$TEST_TMP/consumer/.pre-commit-config.yaml" <<'YAML'
repos:
  - {repo: https://github.com/repbyrepdev/claude-workflow-core, rev: v0.34.108, hooks: [{id: bash-safety}]}
YAML
	cd "$TEST_TMP/plugin" || return 1
	run scripts/refresh-from-source.sh --consumer alpha
	[ "$status" -eq 2 ] || return 1
	assert_output_contains "could not be located" || return 1
	[ ! -f "$TEST_TMP/consumer/.claude/_lib/file-a.sh" ]
}

@test "a selected source the plugin checkout lacks refuses BEFORE copying, and the pin stays (#2664)" {
	# The manifest lists _lib/file-c.sh; this checkout has no such file. A
	# refresh that skipped it would still move the pin to a release whose
	# files it did not all copy.
	_write_pinned_config v0.34.108
	local ha hb
	ha=$(shasum -a 256 "$TEST_TMP/plugin/_lib/file-a.sh" | awk '{print $1}')
	hb=$(shasum -a 256 "$TEST_TMP/plugin/_lib/file-b.sh" | awk '{print $1}')
	jq -n --arg a "$ha" --arg b "$hb" \
		'{algorithm: "sha256", files: {"_lib/file-a.sh": $a, "_lib/file-b.sh": $b, "_lib/file-c.sh": $a}}' \
		>"$TEST_TMP/plugin/.claude/.source-hashes.json"
	cd "$TEST_TMP/plugin" || return 1
	run scripts/refresh-from-source.sh --consumer alpha
	[ "$status" -eq 2 ] || return 1
	assert_output_contains "_lib/file-c.sh" || return 1
	[ ! -f "$TEST_TMP/consumer/.claude/_lib/file-a.sh" ] || return 1
	[ "$(_pinned_rev)" = "v0.34.108" ] || return 1
	# A source the consumer overrides is not needed, so it may be absent.
	cat >"$TEST_TMP/consumer/.claude/local-overrides.yml" <<'YAML'
schema_version: 1
overrides:
  - path: .claude/_lib/file-c.sh
    category: domain-extension
    reason: "consumer keeps its own"
    added: "2026-12-14"
YAML
	run scripts/refresh-from-source.sh --consumer alpha
	[ "$status" -eq 0 ] || return 1
	[ "$(_pinned_rev)" = "v9.9.9" ]
}

@test "--files (a partial refresh) leaves the pin and says the two are out of step (#2664)" {
	_write_pinned_config v0.34.108
	cd "$TEST_TMP/plugin" || return 1
	run scripts/refresh-from-source.sh --consumer alpha --files _lib/file-a.sh
	[ "$status" -eq 0 ] || return 1
	[ "$(_pinned_rev)" = "v0.34.108" ] || return 1
	assert_output_contains "out of step"
}

@test "a config that does not pin the plugin is left byte-identical (#2664)" {
	printf 'repos:\n  - repo: https://github.com/adrienverge/yamllint\n    rev: v1.38.0\n    hooks:\n      - id: yamllint\n' \
		>"$TEST_TMP/consumer/.pre-commit-config.yaml"
	cp "$TEST_TMP/consumer/.pre-commit-config.yaml" "$TEST_TMP/config.before"
	cd "$TEST_TMP/plugin" || return 1
	run scripts/refresh-from-source.sh --consumer alpha
	[ "$status" -eq 0 ] || return 1
	cmp -s "$TEST_TMP/config.before" "$TEST_TMP/consumer/.pre-commit-config.yaml"
}

@test "a .git-suffixed or SSH-form plugin repo: is bumped too, never skipped silently (#2664)" {
	# The staleness advisories accept these forms and send the operator here;
	# an exact-URL match used to copy the files and leave such a pin behind.
	local url
	cd "$TEST_TMP/plugin" || return 1
	for url in https://github.com/repbyrepdev/claude-workflow-core.git \
		git@github.com:repbyrepdev/claude-workflow-core.git; do
		_write_pinned_config v0.34.108 "$url"
		run scripts/refresh-from-source.sh --consumer alpha
		[ "$status" -eq 0 ] || return 1
		assert_output_contains "v0.34.108 → v9.9.9" || return 1
		[ "$(yq -r ".repos[] | select(.repo == \"$url\") | .rev" "$TEST_TMP/consumer/.pre-commit-config.yaml")" = "v9.9.9" ] || {
			echo "pin not moved for $url"
			return 1
		}
	done
}

@test "a config that opens with comment lines still has its pin bumped (#2664)" {
	# bootstrap-repo.sh writes exactly this header. yq's line numbers count
	# from the end of a leading comment, so a line-number cross-check refused
	# every freshly bootstrapped consumer.
	{
		printf '# Pre-commit config. Layered:\n#   1. Upstream hooks\n#   2. Plugin hooks\n\n'
		printf 'repos:\n  # Plugin-provided workflow hooks\n  - repo: https://github.com/repbyrepdev/claude-workflow-core\n    rev: v0.34.108\n    hooks:\n      - id: bash-safety\n'
	} >"$TEST_TMP/consumer/.pre-commit-config.yaml"
	cd "$TEST_TMP/plugin" || return 1
	run scripts/refresh-from-source.sh --consumer alpha
	[ "$status" -eq 0 ] || return 1
	assert_output_contains "v0.34.108 → v9.9.9" || return 1
	[ "$(_pinned_rev)" = "v9.9.9" ]
}

@test "refuses BEFORE copying when the plugin's rev: value carries a YAML tag it cannot rewrite (#2664)" {
	# The line reader sees `!!str v0.34.108`; rewriting its first token would
	# corrupt the value. The rewrite is tried first and checked against the
	# YAML parser, so the refusal comes before any file is copied.
	_write_pinned_config '!!str v0.34.108'
	cd "$TEST_TMP/plugin" || return 1
	run scripts/refresh-from-source.sh --consumer alpha
	[ "$status" -eq 2 ] || return 1
	assert_output_contains "could not be located" || return 1
	[ ! -f "$TEST_TMP/consumer/.claude/_lib/file-a.sh" ] || return 1
	grep -qxF '    rev: !!str v0.34.108' "$TEST_TMP/consumer/.pre-commit-config.yaml"
}

@test "refuses BEFORE copying when the plugin's rev: is written before its repo: (#2664)" {
	cat >"$TEST_TMP/consumer/.pre-commit-config.yaml" <<'YAML'
repos:
  - rev: v0.34.108
    repo: https://github.com/repbyrepdev/claude-workflow-core
    hooks:
      - id: bash-safety
YAML
	cd "$TEST_TMP/plugin" || return 1
	run scripts/refresh-from-source.sh --consumer alpha
	[ "$status" -eq 2 ] || return 1
	assert_output_contains "could not be located" || return 1
	[ ! -f "$TEST_TMP/consumer/.claude/_lib/file-a.sh" ]
}

@test "a copy that fails partway leaves the pin where it was and says so (rc 3, #2664)" {
	# The consumer's .claude/_lib is a FILE, so neither mirror can be copied
	# into it. The files did not move, so the pin must not either.
	_write_pinned_config v0.34.108
	printf 'not-a-dir\n' >"$TEST_TMP/consumer/.claude/_lib"
	cd "$TEST_TMP/plugin" || return 1
	run scripts/refresh-from-source.sh --consumer alpha
	[ "$status" -eq 3 ] || return 1
	assert_output_contains "[FAIL] _lib/file-a.sh" || return 1
	assert_output_contains "[PIN] .pre-commit-config.yaml left at v0.34.108" || return 1
	[ "$(_pinned_rev)" = "v0.34.108" ]
}

# ---------------------------------------------------------------------------
# #2719 — pre-commit runs no hook at all while a config lists one that its
# pinned repository lacks. So the hooks a release dropped leave with the old pin.
# ---------------------------------------------------------------------------

_write_config_with_gone_hooks() { # $1 = the plugin's rev
	cat >"$TEST_TMP/consumer/.pre-commit-config.yaml" <<YAML
repos:
  - repo: https://github.com/adrienverge/yamllint
    rev: v1.38.0
    hooks:
      - id: yamllint
  - repo: https://github.com/repbyrepdev/claude-workflow-core
    rev: $1
    hooks:
      - id: first-gone # why it was here
      - id: bash-safety
        args: [--x]
      # about the next one
      - id: "middle-gone"
        name: its own name
        # a word on the files
        files: |
          (?x)^(
            a|b
          )$
# at the margin, and still between two hooks
      # hash-drift-verify blocks a commit that drifts a mirror
      - id: hash-drift-verify
      - id: last-gone

  # ---- Its own hooks ----
  - repo: local
    hooks:
      - id: first-gone
        name: a hook of its own, under the same id
        entry: bash -c 'exit 1'
        language: system
YAML
	cp "$TEST_TMP/consumer/.pre-commit-config.yaml" "$TEST_TMP/config.before"
	cat >"$TEST_TMP/config.after" <<'YAML'
repos:
  - repo: https://github.com/adrienverge/yamllint
    rev: v1.38.0
    hooks:
      - id: yamllint
  - repo: https://github.com/repbyrepdev/claude-workflow-core
    rev: v9.9.9
    hooks:
      - id: bash-safety
        args: [--x]
      # about the next one
# at the margin, and still between two hooks
      # hash-drift-verify blocks a commit that drifts a mirror
      - id: hash-drift-verify

  # ---- Its own hooks ----
  - repo: local
    hooks:
      - id: first-gone
        name: a hook of its own, under the same id
        entry: bash -c 'exit 1'
        language: system
YAML
}

@test "hooks the release does not have leave the plugin's entry, and nothing else does (#2719)" {
	cd "$TEST_TMP/plugin" || return 1
	_write_config_with_gone_hooks v0.34.108
	run scripts/refresh-from-source.sh --consumer alpha
	[ "$status" -eq 0 ] || return 1
	assert_output_contains "v0.34.108 → v9.9.9" || return 1
	assert_output_contains "removed hooks that v9.9.9 does not have: first-gone, middle-gone, last-gone" || return 1
	diff "$TEST_TMP/config.after" "$TEST_TMP/consumer/.pre-commit-config.yaml" || return 1
	# The pin was moved some other way: they still have to go.
	_write_config_with_gone_hooks v9.9.9
	run scripts/refresh-from-source.sh --consumer alpha
	[ "$status" -eq 0 ] || return 1
	assert_output_contains "removed hooks that v9.9.9 does not have: first-gone, middle-gone, last-gone" || return 1
	assert_output_lacks "→ v9.9.9" || return 1
	diff "$TEST_TMP/config.after" "$TEST_TMP/consumer/.pre-commit-config.yaml" || return 1
	run scripts/refresh-from-source.sh --consumer alpha
	[ "$status" -eq 0 ] || return 1
	assert_output_contains "rev already v9.9.9"
}

@test "a refresh to an older release says that no later one puts back the hooks it removes (#2719)" {
	cd "$TEST_TMP/plugin" || return 1
	_write_config_with_gone_hooks v9.10.0
	run scripts/refresh-from-source.sh --consumer alpha
	[ "$status" -eq 0 ] || return 1
	assert_output_contains "(DOWNGRADE: this plugin checkout is older than the pin; no later refresh puts back the hooks removed now)" || return 1
	diff "$TEST_TMP/config.after" "$TEST_TMP/consumer/.pre-commit-config.yaml" || return 1
	# Nothing removed, nothing to say about it.
	_write_pinned_config v9.10.0
	run scripts/refresh-from-source.sh --consumer alpha
	[ "$status" -eq 0 ] || return 1
	assert_output_contains "(DOWNGRADE: this plugin checkout is older than the pin)"
}

@test "a dry run names the hooks that would go, a subset leaves them (#2719)" {
	cd "$TEST_TMP/plugin" || return 1
	_write_config_with_gone_hooks v0.34.108
	run scripts/refresh-from-source.sh --consumer alpha --dry-run
	[ "$status" -eq 0 ] || return 1
	assert_output_contains "hooks that v9.9.9 does not have (would remove): first-gone, middle-gone, last-gone" || return 1
	cmp "$TEST_TMP/config.before" "$TEST_TMP/consumer/.pre-commit-config.yaml" || return 1
	run scripts/refresh-from-source.sh --consumer alpha --files _lib/file-a.sh
	[ "$status" -eq 0 ] || return 1
	assert_output_lacks "first-gone" || return 1
	cmp "$TEST_TMP/config.before" "$TEST_TMP/consumer/.pre-commit-config.yaml"
}

@test "refuses BEFORE copying, with their names, when such hooks cannot be taken out (#2719)" {
	local rev hooks
	cd "$TEST_TMP/plugin" || return 1
	for rev in v0.34.108 v9.9.9; do
		for hooks in ' [{id: bash-safety}, {id: first-gone}]' \
			$'\n      - id: bash-safety\n      - name: x\n        id: first-gone' \
			$'\n      - id: first-gone'; do
			printf 'repos:\n  - repo: https://github.com/repbyrepdev/claude-workflow-core\n    rev: %s\n    hooks:%s\n' \
				"$rev" "$hooks" >"$TEST_TMP/consumer/.pre-commit-config.yaml"
			cp "$TEST_TMP/consumer/.pre-commit-config.yaml" "$TEST_TMP/config.before"
			run scripts/refresh-from-source.sh --consumer alpha
			[ "$status" -eq 2 ] || return 1
			assert_output_contains "lists hooks that v9.9.9 does not have. While it lists one, pre-commit runs no hook at all: first-gone" || return 1
			[ ! -e "$TEST_TMP/consumer/.claude/_lib/file-a.sh" ] || return 1
			cmp "$TEST_TMP/config.before" "$TEST_TMP/consumer/.pre-commit-config.yaml" || return 1
		done
	done
	# A subset moves no pin, so they are no reason to refuse it.
	run scripts/refresh-from-source.sh --consumer alpha --files _lib/file-a.sh
	[ "$status" -eq 0 ] || return 1
	[ -e "$TEST_TMP/consumer/.claude/_lib/file-a.sh" ]
}

@test "refuses BEFORE copying when the config's repositories cannot be listed (#2719)" {
	cd "$TEST_TMP/plugin" || return 1
	_write_config_with_gone_hooks v0.34.108
	printf '  - only a word\n' >>"$TEST_TMP/consumer/.pre-commit-config.yaml"
	cp "$TEST_TMP/consumer/.pre-commit-config.yaml" "$TEST_TMP/config.before"
	run scripts/refresh-from-source.sh --consumer alpha
	[ "$status" -eq 2 ] || return 1
	assert_output_contains "cannot compare the hooks" || return 1
	[ ! -e "$TEST_TMP/consumer/.claude/_lib/file-a.sh" ] || return 1
	cmp "$TEST_TMP/config.before" "$TEST_TMP/consumer/.pre-commit-config.yaml"
}

@test "refuses BEFORE copying when this checkout does not say which hooks it has (#2719)" {
	cd "$TEST_TMP/plugin" || return 1
	_write_pinned_config v0.34.108
	: >.pre-commit-hooks.yaml
	run scripts/refresh-from-source.sh --consumer alpha
	[ "$status" -eq 2 ] || return 1
	assert_output_contains "/.pre-commit-hooks.yaml: it is empty" || return 1
	rm .pre-commit-hooks.yaml
	run scripts/refresh-from-source.sh --consumer alpha
	[ "$status" -eq 2 ] || return 1
	assert_output_contains "cannot compare the hooks" || return 1
	[ ! -e "$TEST_TMP/consumer/.claude/_lib/file-a.sh" ] || return 1
	[ "$(_pinned_rev)" = "v0.34.108" ]
}

@test ".github override via bare relpath is honored (#232)" {
	cd "$TEST_TMP/plugin" || return 1
	_register_github_ssot
	cat >"$TEST_TMP/consumer/.claude/local-overrides.yml" <<'YAML'
schema_version: 1
overrides:
  - path: .github/pull_request_template.md
    category: domain-extension
    reason: "consumer keeps its own PR template"
    added: "2026-05-31"
YAML
	run scripts/refresh-from-source.sh --consumer alpha --dry-run
	[ "$status" -eq 0 ]
	[[ $output == *"OVERRIDE"* ]] || return 1
	[[ $output == *"pull_request_template.md"* ]] || return 1
	[[ $output == *"overridden=1"* ]] || return 1
	# file-a/file-b not overridden — still appear as DIFF.
	[[ $output == *"file-a.sh"* ]]
}
