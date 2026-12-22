#!/usr/bin/env bats
# covers: scripts/hash-drift.sh
#
# Tests for the producer-consumer hash-drift gate (#90).

load ../assert

setup() {
	SCRIPT="${BATS_TEST_DIRNAME}/../../../scripts/hash-drift.sh"
	TEST_TMP=$(mktemp -d -t hash-drift.XXXXXX) || {
		echo "FATAL: mktemp failed" >&2
		return 1
	}
	# Every case builds its own scratch repos, so none may inherit a git hook's
	# environment (GIT_DIR, GIT_INDEX_FILE, ...): run inside `git commit`, they
	# would point these git calls at the real repository. --gate also reads
	# GIT_INDEX_FILE as "a commit is being made" and PRE_COMMIT_FROM_REF/
	# PRE_COMMIT_TO_REF as a pushed range; a case that means either sets it
	# for that call. Refuse to run if git names no local variables at all —
	# then nothing here was cleared.
	local _git_env
	_git_env=$(git rev-parse --local-env-vars) || return 1
	[ -n "$_git_env" ] || {
		echo "FATAL: git rev-parse --local-env-vars listed nothing to clear" >&2
		return 1
	}
	# shellcheck disable=SC2086 # one variable name per word
	unset $_git_env
	unset PRE_COMMIT_FROM_REF PRE_COMMIT_TO_REF
}

teardown() {
	# shellcheck disable=SC2164
	cd /tmp
	if [ -n "${TEST_TMP:-}" ] && [ -d "$TEST_TMP" ] && [[ $TEST_TMP == */hash-drift.* ]]; then
		rm -rf "$TEST_TMP"
	fi
}

# Helper: build a producer-side repo with hooks/ + _lib/ files.
_make_producer() {
	local root=$1
	(
		cd "$root" || exit 1
		git init -q
		mkdir -p hooks _lib
		printf 'echo hook1\n' >hooks/foo.sh
		printf 'echo hook2\n' >hooks/bar.sh
		printf 'echo lib1\n' >_lib/baz.sh
	)
}

# Helper: build a consumer-side repo with .claude/{hooks,_lib} + plugin cache.
_make_consumer() {
	local consumer=$1 plugin=$2
	(
		cd "$consumer" || exit 1
		git init -q
		mkdir -p .claude/hooks .claude/_lib
		# Mirror plugin files into consumer's .claude/ tree.
		cp "$plugin/hooks/foo.sh" .claude/hooks/foo.sh
		cp "$plugin/hooks/bar.sh" .claude/hooks/bar.sh
		cp "$plugin/_lib/baz.sh" .claude/_lib/baz.sh
		# Mirror plugin's .source-hashes.json into the plugin-cache location.
		mkdir -p plugin-cache/.claude
		cp "$plugin/.claude/.source-hashes.json" plugin-cache/.claude/.source-hashes.json
	)
}

@test "script exists and is executable" {
	[ -x "$SCRIPT" ]
}

@test "--generate writes valid JSON with hook + _lib entries (schema_version:1)" {
	PRODUCER="$TEST_TMP/producer"
	mkdir -p "$PRODUCER"
	_make_producer "$PRODUCER"
	(cd "$PRODUCER" && bash "$SCRIPT" --generate)
	[ -f "$PRODUCER/.claude/.source-hashes.json" ]
	jq empty "$PRODUCER/.claude/.source-hashes.json"
	# v0.18.1 (#140): schema-wrapped manifest with metadata + .files entries.
	[ "$(jq -r '.schema_version' "$PRODUCER/.claude/.source-hashes.json")" = "1" ]
	[ "$(jq -r '.algorithm' "$PRODUCER/.claude/.source-hashes.json")" = "sha256" ]
	# 3 file entries: hooks/foo.sh, hooks/bar.sh, _lib/baz.sh.
	[ "$(jq '.files | length' "$PRODUCER/.claude/.source-hashes.json")" -eq 3 ]
	# Each value is a 64-char hex hash.
	jq -r '.files[] | length' "$PRODUCER/.claude/.source-hashes.json" | sort -u | grep -q '^64$'
}

@test "--verify clean: identical files → exit 0 + clean message" {
	PRODUCER="$TEST_TMP/producer"
	CONSUMER="$TEST_TMP/consumer"
	mkdir -p "$PRODUCER" "$CONSUMER"
	_make_producer "$PRODUCER"
	(cd "$PRODUCER" && bash "$SCRIPT" --generate)
	_make_consumer "$CONSUMER" "$PRODUCER"
	run bash -c "cd '$CONSUMER' && bash '$SCRIPT' --verify --plugin-cache '$CONSUMER/plugin-cache' 2>&1"
	[ "$status" -eq 0 ]
	[[ $output == *"clean"* ]] || return 1
	[[ $output == *"3 files match"* ]]
}

@test "--generate emits the ship-pr-cycle skill + --verify maps it under .claude/skills (#2237, #2717)" {
	# The one mirrored skill, its command and its text. --generate must emit
	# both, and --verify must map skills/* under the consumer's .claude/skills/
	# (mirroring hooks/_lib).
	PRODUCER="$TEST_TMP/producer"
	CONSUMER="$TEST_TMP/consumer"
	mkdir -p "$PRODUCER" "$CONSUMER"
	_make_producer "$PRODUCER"
	mkdir -p "$PRODUCER/skills/ship-pr-cycle"
	printf 'echo wrapper\n' >"$PRODUCER/skills/ship-pr-cycle/run.sh"
	printf '# the text\n' >"$PRODUCER/skills/ship-pr-cycle/SKILL.md"
	(cd "$PRODUCER" && bash "$SCRIPT" --generate)
	[ "$(jq -r '.files | keys | map(select(startswith("skills/"))) | join(" ")' "$PRODUCER/.claude/.source-hashes.json")" = "skills/ship-pr-cycle/SKILL.md skills/ship-pr-cycle/run.sh" ]
	_make_consumer "$CONSUMER" "$PRODUCER"
	mkdir -p "$CONSUMER/.claude/skills/ship-pr-cycle"
	cp "$PRODUCER"/skills/ship-pr-cycle/* "$CONSUMER/.claude/skills/ship-pr-cycle/"
	run bash -c "cd '$CONSUMER' && bash '$SCRIPT' --verify --plugin-cache '$CONSUMER/plugin-cache' 2>&1"
	[ "$status" -eq 0 ]
	[[ $output == *"clean"* ]] || return 1
	[[ $output == *"5 files match"* ]] || return 1
}

@test "--verify reports skills wrapper drift at .claude/skills path, NOT repo-root (#2237)" {
	PRODUCER="$TEST_TMP/producer"
	CONSUMER="$TEST_TMP/consumer"
	mkdir -p "$PRODUCER" "$CONSUMER"
	_make_producer "$PRODUCER"
	mkdir -p "$PRODUCER/skills/ship-pr-cycle"
	printf 'echo wrapper\n' >"$PRODUCER/skills/ship-pr-cycle/run.sh"
	(cd "$PRODUCER" && bash "$SCRIPT" --generate)
	_make_consumer "$CONSUMER" "$PRODUCER"
	mkdir -p "$CONSUMER/.claude/skills/ship-pr-cycle"
	printf 'echo DRIFTED\n' >"$CONSUMER/.claude/skills/ship-pr-cycle/run.sh"
	run bash -c "cd '$CONSUMER' && bash '$SCRIPT' --verify --plugin-cache '$CONSUMER/plugin-cache' 2>&1"
	[ "$status" -eq 1 ]
	[[ $output == *".claude/skills/ship-pr-cycle/run.sh"* ]]
}

@test "--generate ABORTS when a plugin (plugin.json) is missing the coupled wrapper (#2238 CR)" {
	# In the real plugin the wrapper MUST exist; silently skipping it would drop
	# drift coverage. Refuse loud.
	PRODUCER="$TEST_TMP/producer-plugin"
	mkdir -p "$PRODUCER/.claude-plugin"
	_make_producer "$PRODUCER"
	echo '{"name":"x","version":"9.9.9"}' >"$PRODUCER/.claude-plugin/plugin.json"
	# Deliberately NO skills/ship-pr-cycle/run.sh, then no text beside it.
	local missing
	for missing in run.sh SKILL.md; do
		run bash -c "cd '$PRODUCER' && bash '$SCRIPT' --generate"
		[ "$status" -eq 2 ]
		[[ $output == *"$missing missing in plugin"*"refusing a coverage hole"* ]] || return 1
		mkdir -p "$PRODUCER/skills/ship-pr-cycle"
		echo x >"$PRODUCER/skills/ship-pr-cycle/run.sh"
	done
}

@test "--generate SKIPS the wrapper for a minimal producer (no plugin.json), no abort (#2238 CR)" {
	# Minimal/test producers legitimately lack the wrapper — must still generate
	# hooks/_lib without aborting (regression lock for the plugin-aware guard).
	PRODUCER="$TEST_TMP/producer-min"
	mkdir -p "$PRODUCER"
	_make_producer "$PRODUCER"
	run bash -c "cd '$PRODUCER' && bash '$SCRIPT' --generate"
	[ "$status" -eq 0 ]
	[ -f "$PRODUCER/.claude/.source-hashes.json" ]
	[ "$(jq -r '.files | has("skills/ship-pr-cycle/run.sh")' "$PRODUCER/.claude/.source-hashes.json")" = "false" ]
}

@test "--verify drift: consumer-edited file → exit 1 with drift report" {
	PRODUCER="$TEST_TMP/producer"
	CONSUMER="$TEST_TMP/consumer"
	mkdir -p "$PRODUCER" "$CONSUMER"
	_make_producer "$PRODUCER"
	(cd "$PRODUCER" && bash "$SCRIPT" --generate)
	_make_consumer "$CONSUMER" "$PRODUCER"
	# Consumer modifies one hook.
	printf 'echo DRIFTED\n' >"$CONSUMER/.claude/hooks/foo.sh"
	run bash -c "cd '$CONSUMER' && bash '$SCRIPT' --verify --plugin-cache '$CONSUMER/plugin-cache' 2>&1"
	[ "$status" -eq 1 ]
	[[ $output == *"drifted from plugin source"* ]] || return 1
	[[ $output == *".claude/hooks/foo.sh"* ]] || return 1
	[[ $output == *"local-overrides.yml"* ]]
}

@test "--verify override: drifted file in override list → silent + clean" {
	PRODUCER="$TEST_TMP/producer"
	CONSUMER="$TEST_TMP/consumer"
	mkdir -p "$PRODUCER" "$CONSUMER"
	_make_producer "$PRODUCER"
	(cd "$PRODUCER" && bash "$SCRIPT" --generate)
	_make_consumer "$CONSUMER" "$PRODUCER"
	# Consumer modifies + adds to override list. #2224: use the STRUCTURED
	# `overrides:` schema (the canonical shape the template + schema-check gate +
	# refresh-from-source all use). hash-drift.sh now parses it via yq, matching
	# those readers — the prior flat `path: reason` form is no longer the schema.
	printf 'echo LOCAL OVERRIDE\n' >"$CONSUMER/.claude/hooks/foo.sh"
	cat >"$CONSUMER/.claude/local-overrides.yml" <<'EOF'
# Local overrides — files we intentionally diverge from plugin source.
schema_version: 1
overrides:
  - path: .claude/hooks/foo.sh
    category: domain-extension
    reason: project-specific tweak
    added: "2026-06-01"
EOF
	run bash -c "cd '$CONSUMER' && bash '$SCRIPT' --verify --plugin-cache '$CONSUMER/plugin-cache' 2>&1"
	[ "$status" -eq 0 ]
	[[ $output == *"clean"* ]] || return 1
	[[ $output == *"1 overridden"* ]]
}

@test "--verify with .source-hashes.json missing → silent no-op (exit 0)" {
	CONSUMER="$TEST_TMP/consumer"
	mkdir -p "$CONSUMER/plugin-cache/.claude"
	(cd "$CONSUMER" && git init -q)
	run bash -c "cd '$CONSUMER' && bash '$SCRIPT' --verify --plugin-cache '$CONSUMER/plugin-cache' 2>&1"
	[ "$status" -eq 0 ]
	[[ $output == *"predates #90"* ]]
}

@test "--verify with malformed .source-hashes.json → exit 2" {
	CONSUMER="$TEST_TMP/consumer"
	mkdir -p "$CONSUMER/plugin-cache/.claude"
	echo "{ broken" >"$CONSUMER/plugin-cache/.claude/.source-hashes.json"
	(cd "$CONSUMER" && git init -q)
	run bash -c "cd '$CONSUMER' && bash '$SCRIPT' --verify --plugin-cache '$CONSUMER/plugin-cache' 2>&1"
	[ "$status" -eq 2 ]
	[[ $output == *"malformed"* ]]
}

@test "--verify consumer missing a producer file → not drift (counts as missing)" {
	PRODUCER="$TEST_TMP/producer"
	CONSUMER="$TEST_TMP/consumer"
	mkdir -p "$PRODUCER" "$CONSUMER"
	_make_producer "$PRODUCER"
	(cd "$PRODUCER" && bash "$SCRIPT" --generate)
	_make_consumer "$CONSUMER" "$PRODUCER"
	# Consumer deletes one hook (not installed locally).
	rm "$CONSUMER/.claude/hooks/foo.sh"
	run bash -c "cd '$CONSUMER' && bash '$SCRIPT' --verify --plugin-cache '$CONSUMER/plugin-cache' 2>&1"
	[ "$status" -eq 0 ]
	[[ $output == *"clean"* ]] || return 1
	[[ $output == *"1 not-installed"* ]]
}

@test "--generate is idempotent (same content → same hashes)" {
	PRODUCER="$TEST_TMP/producer"
	mkdir -p "$PRODUCER"
	_make_producer "$PRODUCER"
	(cd "$PRODUCER" && bash "$SCRIPT" --generate)
	first=$(jq -S . "$PRODUCER/.claude/.source-hashes.json")
	(cd "$PRODUCER" && bash "$SCRIPT" --generate)
	second=$(jq -S . "$PRODUCER/.claude/.source-hashes.json")
	[ "$first" = "$second" ]
}

@test "--verify both directions (producer-newer vs consumer-edited)" {
	# Producer ships v1, consumer installs v1 cleanly → clean.
	# Producer edits → ships v2 hashes. Consumer still has v1 → drift.
	PRODUCER="$TEST_TMP/producer"
	CONSUMER="$TEST_TMP/consumer"
	mkdir -p "$PRODUCER" "$CONSUMER"
	_make_producer "$PRODUCER"
	(cd "$PRODUCER" && bash "$SCRIPT" --generate)
	_make_consumer "$CONSUMER" "$PRODUCER"

	# Producer edits hook + regenerates hashes.
	printf 'echo PRODUCER-NEW\n' >"$PRODUCER/hooks/foo.sh"
	(cd "$PRODUCER" && bash "$SCRIPT" --generate)
	# Re-sync the hashes.json into consumer's plugin-cache (release.sh
	# would do this).
	cp "$PRODUCER/.claude/.source-hashes.json" "$CONSUMER/plugin-cache/.claude/.source-hashes.json"

	# Consumer's local .claude/hooks/foo.sh is still old.
	run bash -c "cd '$CONSUMER' && bash '$SCRIPT' --verify --plugin-cache '$CONSUMER/plugin-cache' 2>&1"
	[ "$status" -eq 1 ]
	[[ $output == *"drifted"* ]] || return 1
	[[ $output == *"foo.sh"* ]]
}

# ---------------------------------------------------------------------------
# #232 — .github byte-SSOT coverage (process templates declared `hashed: true`
# in scripts/bootstrap-manifest.yml). Producer-side: generation hashes them.
# Consumer-side: verify maps .github/* to the consumer REPO ROOT (not under
# .claude/, the way hooks/_lib map).
# ---------------------------------------------------------------------------

# Producer with hooks/_lib AND a bootstrap-manifest declaring 3 hashed .github
# process templates + 1 NON-hashed .github file (labels.yml, intentionally not
# created — proves the selector only touches `hashed: true` and the missing-
# file check is scoped to hashed entries).
_make_producer_gh() {
	local root=$1
	(
		cd "$root" || exit 1
		git init -q
		mkdir -p hooks _lib scripts .github/ISSUE_TEMPLATE
		printf 'echo hook1\n' >hooks/foo.sh
		printf 'echo lib1\n' >_lib/baz.sh
		printf '## Summary\n' >.github/pull_request_template.md
		printf 'schema:\n  subject:\n    max_length: 70\n' >.github/commit-template.yml
		printf 'name: Bug\n' >.github/ISSUE_TEMPLATE/bug.yml
		cat >scripts/bootstrap-manifest.yml <<'EOF'
schema_version: 1
files:
  - path: .github/pull_request_template.md
    mode: "644"
    hashed: true
  - path: .github/commit-template.yml
    mode: "644"
    hashed: true
  - path: .github/ISSUE_TEMPLATE/bug.yml
    mode: "644"
    hashed: true
  - path: .github/labels.yml
    mode: "644"
EOF
	)
}

# Consumer mirror: hooks/_lib under .claude/, but .github/* VERBATIM at the
# consumer root (the path-mapping under test).
_make_consumer_gh() {
	local consumer=$1 plugin=$2
	(
		cd "$consumer" || exit 1
		git init -q
		mkdir -p .claude/hooks .claude/_lib .github/ISSUE_TEMPLATE
		cp "$plugin/hooks/foo.sh" .claude/hooks/foo.sh
		cp "$plugin/_lib/baz.sh" .claude/_lib/baz.sh
		cp "$plugin/.github/pull_request_template.md" .github/pull_request_template.md
		cp "$plugin/.github/commit-template.yml" .github/commit-template.yml
		cp "$plugin/.github/ISSUE_TEMPLATE/bug.yml" .github/ISSUE_TEMPLATE/bug.yml
		mkdir -p plugin-cache/.claude
		cp "$plugin/.claude/.source-hashes.json" plugin-cache/.claude/.source-hashes.json
	)
}

@test "--generate hashes manifest hashed:true .github files, skips non-hashed (#232)" {
	PRODUCER="$TEST_TMP/producer"
	mkdir -p "$PRODUCER"
	_make_producer_gh "$PRODUCER"
	(cd "$PRODUCER" && bash "$SCRIPT" --generate)
	M="$PRODUCER/.claude/.source-hashes.json"
	# 2 (hooks/_lib) + 3 (hashed .github) = 5; labels.yml (not hashed) excluded.
	[ "$(jq '.files | length' "$M")" -eq 5 ]
	jq -e '.files[".github/pull_request_template.md"]' "$M"
	jq -e '.files[".github/commit-template.yml"]' "$M"
	jq -e '.files[".github/ISSUE_TEMPLATE/bug.yml"]' "$M"
	# labels.yml is in the manifest but NOT hashed:true → must be absent.
	run jq -e '.files[".github/labels.yml"]' "$M"
	[ "$status" -ne 0 ]
}

@test "--generate FAILS CLOSED when a hashed:true file is missing (#232)" {
	PRODUCER="$TEST_TMP/producer"
	mkdir -p "$PRODUCER"
	_make_producer_gh "$PRODUCER"
	# Remove a DECLARED hashed file → coverage hole must abort generation.
	rm "$PRODUCER/.github/commit-template.yml"
	run bash -c "cd '$PRODUCER' && bash '$SCRIPT' --generate 2>&1"
	[ "$status" -eq 2 ]
	[[ $output == *"coverage hole"* || $output == *"missing"* ]]
}

@test "--verify clean: .github files map to consumer REPO ROOT (#232)" {
	PRODUCER="$TEST_TMP/producer"
	CONSUMER="$TEST_TMP/consumer"
	mkdir -p "$PRODUCER" "$CONSUMER"
	_make_producer_gh "$PRODUCER"
	(cd "$PRODUCER" && bash "$SCRIPT" --generate)
	_make_consumer_gh "$CONSUMER" "$PRODUCER"
	run bash -c "cd '$CONSUMER' && bash '$SCRIPT' --verify --plugin-cache '$CONSUMER/plugin-cache' 2>&1"
	[ "$status" -eq 0 ]
	[[ $output == *"clean"* ]] || return 1
	[[ $output == *"5 files match"* ]] || return 1
}

@test "--verify .github drift → exit 1, reports repo-root path NOT .claude/.github (#232)" {
	PRODUCER="$TEST_TMP/producer"
	CONSUMER="$TEST_TMP/consumer"
	mkdir -p "$PRODUCER" "$CONSUMER"
	_make_producer_gh "$PRODUCER"
	(cd "$PRODUCER" && bash "$SCRIPT" --generate)
	_make_consumer_gh "$CONSUMER" "$PRODUCER"
	# Drift the consumer's .github commit-template.
	printf 'schema:\n  subject:\n    max_length: 50\n' >"$CONSUMER/.github/commit-template.yml"
	run bash -c "cd '$CONSUMER' && bash '$SCRIPT' --verify --plugin-cache '$CONSUMER/plugin-cache' 2>&1"
	[ "$status" -eq 1 ]
	[[ $output == *"drifted from plugin source"* ]] || return 1
	[[ $output == *".github/commit-template.yml"* ]] || return 1
	# The pre-#232 bug signature: mapping .github under .claude/ would print
	# `.claude/.github/...` and silently never find the file. Must NOT appear.
	[[ $output != *".claude/.github"* ]]
}

@test "--verify .github file absent on consumer → not-installed, not drift (#232)" {
	PRODUCER="$TEST_TMP/producer"
	CONSUMER="$TEST_TMP/consumer"
	mkdir -p "$PRODUCER" "$CONSUMER"
	_make_producer_gh "$PRODUCER"
	(cd "$PRODUCER" && bash "$SCRIPT" --generate)
	_make_consumer_gh "$CONSUMER" "$PRODUCER"
	# Consumer never installed the issue template.
	rm "$CONSUMER/.github/ISSUE_TEMPLATE/bug.yml"
	run bash -c "cd '$CONSUMER' && bash '$SCRIPT' --verify --plugin-cache '$CONSUMER/plugin-cache' 2>&1"
	[ "$status" -eq 0 ]
	[[ $output == *"clean"* ]] || return 1
	[[ $output == *"1 not-installed"* ]]
}

@test "--verify MIXED drift: hooks AND .github both drift → exit 1, both reported (#232 r2)" {
	# pr-test-analyzer r1: single-category tests each flex only ONE arm of the
	# path-mapping case. A mixed run is the only test proving both branches
	# (.claude/ for hooks, verbatim for .github) fire correctly in ONE pass.
	PRODUCER="$TEST_TMP/producer"
	CONSUMER="$TEST_TMP/consumer"
	mkdir -p "$PRODUCER" "$CONSUMER"
	_make_producer_gh "$PRODUCER"
	(cd "$PRODUCER" && bash "$SCRIPT" --generate)
	_make_consumer_gh "$CONSUMER" "$PRODUCER"
	# Drift BOTH a hooks file AND a .github file.
	printf 'echo DRIFTED\n' >"$CONSUMER/.claude/hooks/foo.sh"
	printf 'schema:\n  subject:\n    max_length: 50\n' >"$CONSUMER/.github/commit-template.yml"
	run bash -c "cd '$CONSUMER' && bash '$SCRIPT' --verify --plugin-cache '$CONSUMER/plugin-cache' 2>&1"
	[ "$status" -eq 1 ]
	[[ $output == *".claude/hooks/foo.sh"* ]] || return 1        # hooks arm → under .claude/
	[[ $output == *".github/commit-template.yml"* ]] || return 1 # .github arm → repo root
	[[ $output != *".claude/.github"* ]] || return 1             # never the mis-mapped form
	[[ $output == *"2 file(s) drifted"* ]]                       # both counted, mapping intact
}

@test "--generate FAILS CLOSED when yq missing but manifest present (#232 r2)" {
	# pr-test-analyzer r1: the `command -v yq || exit 2` branch (manifest
	# present, yq unavailable) must fail closed — never silently emit a
	# hooks/_lib-only manifest that drops .github coverage. Build a PATH shim
	# with every tool --generate needs EXCEPT yq so the branch fires.
	PRODUCER="$TEST_TMP/producer"
	mkdir -p "$PRODUCER"
	_make_producer_gh "$PRODUCER"
	SHIM="$TEST_TMP/shim"
	mkdir -p "$SHIM"
	for t in bash git jq find sort shasum sha256sum awk mktemp rm mkdir sed grep cat dirname env; do
		p=$(command -v "$t" 2>/dev/null) && ln -sf "$p" "$SHIM/$t"
	done
	# Sanity: yq must NOT resolve under the shim PATH (else the test is moot).
	run env PATH="$SHIM" bash -c 'command -v yq'
	[ "$status" -ne 0 ]
	# --generate with the yq-less PATH; manifest present → must exit 2.
	run env PATH="$SHIM" bash -c "cd '$PRODUCER' && bash '$SCRIPT' --generate"
	[ "$status" -eq 2 ]
	[[ $output == *"yq required"* ]]
}

@test "--generate FAILS CLOSED on a non-boolean hashed: value (typo guard) (#232 r2)" {
	# silent-failure-hunter r1: a typo'd `hashed: ture` (or `yes`) is parsed as
	# a string, so yq's `== true` selector silently skips it → coverage hole
	# with no signal. The tag-validation guard must catch it and exit 2.
	PRODUCER="$TEST_TMP/producer"
	mkdir -p "$PRODUCER"
	_make_producer_gh "$PRODUCER"
	# Corrupt one hashed value to a typo.
	yq -i '(.files[] | select(.path == ".github/commit-template.yml") | .hashed) = "ture"' \
		"$PRODUCER/scripts/bootstrap-manifest.yml"
	run bash -c "cd '$PRODUCER' && bash '$SCRIPT' --generate"
	[ "$status" -eq 2 ]
	[[ $output == *"non-boolean hashed"* ]] || return 1
	[[ $output == *".github/commit-template.yml"* ]]
}

# ---------------------------------------------------------------------------
# v0.34.29 (#2224) — STRUCTURED `overrides:` parser (yq '.overrides[].path').
# The prior flat `grep|sed` parser extracted text-before-the-first-colon, which
# on the structured schema yields the metadata KEYS (schema_version, overrides,
# category, reason, added) as garbage "paths" instead of the real override
# paths. These tests regression-lock the new parser: a non-path key must NOT
# suppress a genuinely-drifted file, yq-absence must fail closed, and malformed
# or path-less entries must be handled safely.
# ---------------------------------------------------------------------------

@test "--verify NEGATIVE-LOCK: structured override suppresses foo, but drifted bar.sh (not overridden) IS reported (#2224)" {
	# The #2224 fix: `yq '.overrides[].path'` extracts ONLY the path values, not
	# the sibling metadata keys. The OLD grep|sed parser extracted
	# schema_version/category/reason/added as phantom override paths — none of
	# which match a real consumer path, so they were harmless noise — BUT the OLD
	# parser ALSO never extracted the real `path:` value (it sat after `- path:`,
	# not at line-start), so the legitimate override was NOT honored and the file
	# was reported as drift. Conversely a genuinely-drifted, NON-overridden file
	# (bar.sh) must STILL be reported. This test pins BOTH halves: foo.sh
	# overridden+suppressed, bar.sh drifted+reported. A revert to grep|sed FAILS
	# here (foo.sh would NOT be suppressed → drift_count=2, message lists foo.sh).
	PRODUCER="$TEST_TMP/producer"
	CONSUMER="$TEST_TMP/consumer"
	mkdir -p "$PRODUCER" "$CONSUMER"
	_make_producer "$PRODUCER"
	(cd "$PRODUCER" && bash "$SCRIPT" --generate)
	_make_consumer "$CONSUMER" "$PRODUCER"
	# Drift BOTH foo.sh (overridden) AND bar.sh (NOT overridden).
	printf 'echo FOO LOCAL OVERRIDE\n' >"$CONSUMER/.claude/hooks/foo.sh"
	printf 'echo BAR GENUINE DRIFT\n' >"$CONSUMER/.claude/hooks/bar.sh"
	# Override declares ONLY foo.sh — bar.sh is genuine, un-declared drift.
	cat >"$CONSUMER/.claude/local-overrides.yml" <<'EOF'
schema_version: 1
overrides:
  - path: .claude/hooks/foo.sh
    category: domain-extension
    reason: project-specific tweak
    added: "2026-06-01"
EOF
	run bash -c "cd '$CONSUMER' && bash '$SCRIPT' --verify --plugin-cache '$CONSUMER/plugin-cache' 2>&1"
	# bar.sh drift → exit 1.
	[ "$status" -eq 1 ]
	# bar.sh IS reported as drift (the un-overridden, genuinely-drifted file).
	[[ $output == *".claude/hooks/bar.sh"* ]] || return 1
	# Exactly ONE file drifted — foo.sh is suppressed by the override, so a
	# phantom-key extraction (grep|sed) that failed to honor foo.sh would make
	# this "2 file(s) drifted" + list foo.sh → revert tripwire.
	[[ $output == *"1 file(s) drifted"* ]] || return 1
	# Drift-branch summary phrasing is `overridden: N` (clean-branch is `N overridden`).
	[[ $output == *"overridden: 1"* ]] || return 1
	# foo.sh must NOT appear in the drift report (it is overridden).
	[[ $output != *".claude/hooks/foo.sh"* ]]
}

@test "--verify FAILS CLOSED when overrides file present but yq missing (#2224)" {
	# pr-test-analyzer: the consumer-side `command -v yq || exit 2` branch — an
	# overrides file present with yq unavailable must fail closed (never fall
	# back to a parser that silently mishandles the structured schema). PATH-shim
	# pattern mirroring the producer-side yq-missing test above.
	PRODUCER="$TEST_TMP/producer"
	CONSUMER="$TEST_TMP/consumer"
	mkdir -p "$PRODUCER" "$CONSUMER"
	_make_producer "$PRODUCER"
	(cd "$PRODUCER" && bash "$SCRIPT" --generate)
	_make_consumer "$CONSUMER" "$PRODUCER"
	# An overrides file must be PRESENT for the yq guard to fire.
	cat >"$CONSUMER/.claude/local-overrides.yml" <<'EOF'
schema_version: 1
overrides:
  - path: .claude/hooks/foo.sh
    category: domain-extension
    reason: x
    added: "2026-06-01"
EOF
	SHIM="$TEST_TMP/shim"
	mkdir -p "$SHIM"
	# Every tool consumer-verify needs EXCEPT yq (jq IS present; mktemp/cat for
	# the override-parse error path).
	for t in bash git jq find sort shasum sha256sum awk mktemp rm mkdir sed grep cat dirname env; do
		p=$(command -v "$t" 2>/dev/null) && ln -sf "$p" "$SHIM/$t"
	done
	# Sanity: yq must NOT resolve under the shim PATH (else the test is moot).
	run env PATH="$SHIM" bash -c 'command -v yq'
	[ "$status" -ne 0 ]
	run env PATH="$SHIM" bash -c "cd '$CONSUMER' && bash '$SCRIPT' --verify --plugin-cache '$CONSUMER/plugin-cache'"
	[ "$status" -eq 2 ]
	[[ $output == *"yq required"* ]]
}

@test "--verify FAILS CLOSED on malformed overrides YAML (yq parse failure → exit 2 + stderr) (#2224)" {
	# pr-test-analyzer: syntactically-broken overrides YAML must surface yq's
	# parse failure (exit 2 + stderr passthrough), not silently treat the file as
	# having no overrides (which would mis-report a legit override as drift).
	PRODUCER="$TEST_TMP/producer"
	CONSUMER="$TEST_TMP/consumer"
	mkdir -p "$PRODUCER" "$CONSUMER"
	_make_producer "$PRODUCER"
	(cd "$PRODUCER" && bash "$SCRIPT" --generate)
	_make_consumer "$CONSUMER" "$PRODUCER"
	# Broken YAML: unbalanced flow-mapping bracket → yq parse error.
	printf 'overrides: [ { path: .claude/hooks/foo.sh, \n' >"$CONSUMER/.claude/local-overrides.yml"
	run bash -c "cd '$CONSUMER' && bash '$SCRIPT' --verify --plugin-cache '$CONSUMER/plugin-cache' 2>&1"
	[ "$status" -eq 2 ]
	[[ $output == *"yq failed parsing"* ]]
}

@test "--verify path-less override entry parses cleanly + doesn't suppress real drift; sibling honored (#2224)" {
	# pr-test-analyzer + CR phase2 r1: a structured entry MISSING its `path:`
	# field makes `.overrides[].path` emit the literal "null", which the
	# `!= "null"` guard drops. The guard is DEFENSIVE DEPTH and its drop is not
	# separately observable here (a tracked file cannot have the literal path
	# "null", so the count is `overridden: 1` with or without the guard). This
	# test therefore asserts the OBSERVABLE behavior: the path-less entry parses
	# without error, does NOT suppress a genuine drift (bar.sh still reported),
	# and the VALID sibling override (foo.sh) is still honored.
	PRODUCER="$TEST_TMP/producer"
	CONSUMER="$TEST_TMP/consumer"
	mkdir -p "$PRODUCER" "$CONSUMER"
	_make_producer "$PRODUCER"
	(cd "$PRODUCER" && bash "$SCRIPT" --generate)
	_make_consumer "$CONSUMER" "$PRODUCER"
	# Drift foo.sh (declared via a valid entry) AND bar.sh (NOT overridden — the
	# path-less entry must NOT accidentally cover it).
	printf 'echo FOO OVERRIDE\n' >"$CONSUMER/.claude/hooks/foo.sh"
	printf 'echo BAR DRIFT\n' >"$CONSUMER/.claude/hooks/bar.sh"
	cat >"$CONSUMER/.claude/local-overrides.yml" <<'EOF'
schema_version: 1
overrides:
  - path: .claude/hooks/foo.sh
    category: domain-extension
    reason: valid sibling override
    added: "2026-06-01"
  - category: legacy
    reason: this entry has NO path field — yields literal "null"
    added: "2026-06-01"
EOF
	run bash -c "cd '$CONSUMER' && bash '$SCRIPT' --verify --plugin-cache '$CONSUMER/plugin-cache' 2>&1"
	# bar.sh still drifts (path-less entry did NOT suppress it) → exit 1.
	[ "$status" -eq 1 ]
	[[ $output == *".claude/hooks/bar.sh"* ]] || return 1
	# foo.sh honored by the valid sibling → not in the drift report, counted overridden.
	[[ $output != *".claude/hooks/foo.sh"* ]] || return 1
	[[ $output == *"1 file(s) drifted"* ]] || return 1
	# Drift-branch summary phrasing is `overridden: N`.
	[[ $output == *"overridden: 1"* ]]
}

# ---------------------------------------------------------------------------
# #2331 — pin-aware cache resolution. When --plugin-cache is NOT supplied,
# --verify resolves the cache from the version the consumer PINS
# (.pre-commit-config.yaml `rev:` for the claude-workflow-core repo), NOT the
# highest-semver cache. Comparing mirrors against a different version than the
# one pinned reports false "drift" (version skew). Falls back to highest-semver
# (with a NOTE) only when the pinned version is not installed. These exercise
# the auto-discovery branch (no --plugin-cache), unlike the tests above.
# ---------------------------------------------------------------------------

@test "--verify pin-aware: picks the PINNED cache version, not the highest (#2331)" {
	PRODUCER="$TEST_TMP/producer"
	CONSUMER="$TEST_TMP/consumer"
	mkdir -p "$PRODUCER" "$CONSUMER"
	_make_producer "$PRODUCER"
	(cd "$PRODUCER" && bash "$SCRIPT" --generate)
	# Consumer mirrors == this (the PINNED 0.34.50) version.
	_make_consumer "$CONSUMER" "$PRODUCER"
	BASE="$TEST_TMP/cachebase"
	mkdir -p "$BASE/0.34.50/.claude" "$BASE/0.34.52/.claude"
	cp "$PRODUCER/.claude/.source-hashes.json" "$BASE/0.34.50/.claude/.source-hashes.json"
	# Build a HIGHER 0.34.52 cache with DIFFERENT hashes (edit a producer file +
	# regen) — the consumer would falsely "drift" against it if it were picked.
	printf 'echo HIGHER-VERSION\n' >"$PRODUCER/hooks/foo.sh"
	(cd "$PRODUCER" && bash "$SCRIPT" --generate)
	cp "$PRODUCER/.claude/.source-hashes.json" "$BASE/0.34.52/.claude/.source-hashes.json"
	# Consumer pins v0.34.50 (NOT the highest installed, 0.34.52).
	cat >"$CONSUMER/.pre-commit-config.yaml" <<'EOF'
repos:
  - repo: https://github.com/repbyrepdev/claude-workflow-core
    rev: v0.34.50
    hooks:
      - id: hash-drift-verify
EOF
	# No --plugin-cache → exercises the auto-discovery (pin-aware) block.
	run bash -c "cd '$CONSUMER' && HASH_DRIFT_PLUGIN_CACHE_BASE='$BASE' bash '$SCRIPT' --verify 2>&1"
	# Pinned 0.34.50 matches the consumer mirrors → clean. The OLD highest-semver
	# behavior would pick 0.34.52 → foo.sh drift → exit 1 (regression tripwire).
	[ "$status" -eq 0 ]
	[[ $output == *"clean"* ]]
}

@test "--verify skew fallback: pinned version absent from cache → highest-semver + NOTE (#2331)" {
	PRODUCER="$TEST_TMP/producer"
	CONSUMER="$TEST_TMP/consumer"
	mkdir -p "$PRODUCER" "$CONSUMER"
	_make_producer "$PRODUCER"
	(cd "$PRODUCER" && bash "$SCRIPT" --generate)
	_make_consumer "$CONSUMER" "$PRODUCER"
	BASE="$TEST_TMP/cachebase"
	mkdir -p "$BASE/0.34.52/.claude"
	cp "$PRODUCER/.claude/.source-hashes.json" "$BASE/0.34.52/.claude/.source-hashes.json"
	# Consumer pins a version that has NO installed cache.
	cat >"$CONSUMER/.pre-commit-config.yaml" <<'EOF'
repos:
  - repo: https://github.com/repbyrepdev/claude-workflow-core
    rev: v0.99.0
    hooks:
      - id: hash-drift-verify
EOF
	run bash -c "cd '$CONSUMER' && HASH_DRIFT_PLUGIN_CACHE_BASE='$BASE' bash '$SCRIPT' --verify 2>&1"
	# Fallback cache 0.34.52 == the consumer mirrors → clean exit 0 (CR r1 major).
	[ "$status" -eq 0 ]
	# Falls back to the only installed cache (0.34.52) and emits the skew NOTE so
	# the operator isn't misled into thinking it verified against the pinned ver.
	[[ $output == *"NOTE pinned plugin v0.99.0 has no installed cache"* ]] || return 1
	[[ $output == *"comparing against installed v0.34.52"* ]]
}

# Two installed releases for the pin-reading cases below: 0.34.50, which the
# consumer's mirrors match, and a newer 0.34.52 they would drift against.
_two_cached_releases() {
	PRODUCER="$TEST_TMP/producer"
	CONSUMER="$TEST_TMP/consumer"
	mkdir -p "$PRODUCER" "$CONSUMER"
	_make_producer "$PRODUCER"
	(cd "$PRODUCER" && bash "$SCRIPT" --generate) || return 1
	_make_consumer "$CONSUMER" "$PRODUCER"
	BASE="$TEST_TMP/cachebase"
	mkdir -p "$BASE/0.34.50/.claude" "$BASE/0.34.52/.claude"
	cp "$PRODUCER/.claude/.source-hashes.json" "$BASE/0.34.50/.claude/"
	printf 'echo HIGHER-VERSION\n' >"$PRODUCER/hooks/foo.sh"
	(cd "$PRODUCER" && bash "$SCRIPT" --generate) || return 1
	cp "$PRODUCER/.claude/.source-hashes.json" "$BASE/0.34.52/.claude/"
}

@test "--verify (#2664): a .git-suffixed or SSH-form pin is read too, so the PINNED cache is the baseline" {
	_two_cached_releases || return 1
	local url
	for url in https://github.com/repbyrepdev/claude-workflow-core.git \
		git@github.com:repbyrepdev/claude-workflow-core.git; do
		printf 'repos:\n  - repo: %s\n    rev: v0.34.50\n    hooks:\n      - id: hash-drift-verify\n' "$url" \
			>"$CONSUMER/.pre-commit-config.yaml"
		run bash -c "cd '$CONSUMER' && HASH_DRIFT_PLUGIN_CACHE_BASE='$BASE' bash '$SCRIPT' --verify 2>&1"
		[ "$status" -eq 0 ] || {
			echo "pin not read for $url"
			return 1
		}
		assert_output_lacks "comparing against installed" || return 1
	done
}

@test "--verify (#2664): a plugin entry whose rev: the shared reader cannot locate is reported, not read as unpinned" {
	_two_cached_releases || return 1
	printf 'repos:\n  - {repo: https://github.com/repbyrepdev/claude-workflow-core, rev: v0.34.50}\n' \
		>"$CONSUMER/.pre-commit-config.yaml"
	run bash -c "cd '$CONSUMER' && HASH_DRIFT_PLUGIN_CACHE_BASE='$BASE' bash '$SCRIPT' --verify 2>&1"
	# Unread, the pin cannot pick 0.34.50: the newest release, 0.34.52, is the
	# baseline, and the mirrors drift from it.
	[ "$status" -eq 1 ] || return 1
	assert_output_contains "rev: could not be read" || return 1
	assert_output_contains "comparing against the newest installed release"
}

@test "--verify (#2664): a cache dir without a manifest is no candidate; the newest COMPLETE release is used" {
	# The pinned 0.34.55 and the newer 0.34.60 are half-populated (no manifest).
	# Either used to win and end in the "predates #90" no-op, verifying nothing.
	_two_cached_releases || return 1
	rm -rf "${BASE:?}/0.34.52"
	mkdir -p "$BASE/0.34.55" "$BASE/0.34.60"
	printf 'repos:\n  - repo: https://github.com/repbyrepdev/claude-workflow-core\n    rev: v0.34.55\n' \
		>"$CONSUMER/.pre-commit-config.yaml"
	run bash -c "cd '$CONSUMER' && HASH_DRIFT_PLUGIN_CACHE_BASE='$BASE' bash '$SCRIPT' --verify 2>&1"
	[ "$status" -eq 0 ] || return 1
	assert_output_contains "comparing against installed v0.34.50" || return 1
	assert_output_lacks "predates"
}

@test "--verify (#2664): no installed release with a manifest exits 2, not the 'predates #90' no-op" {
	_two_cached_releases || return 1
	rm -rf "${BASE:?}/0.34.50" "${BASE:?}/0.34.52"
	mkdir -p "$BASE/0.34.55" "$BASE/0.34.60"
	printf 'repos:\n  - repo: https://github.com/repbyrepdev/claude-workflow-core\n    rev: v0.34.55\n' \
		>"$CONSUMER/.pre-commit-config.yaml"
	run bash -c "cd '$CONSUMER' && HASH_DRIFT_PLUGIN_CACHE_BASE='$BASE' bash '$SCRIPT' --verify 2>&1"
	[ "$status" -eq 2 ] || return 1
	assert_output_contains "no plugin cache found"
}

@test "--verify (#2664): a hasher that prints no sha256 exits 2 rather than reporting phantom drift" {
	PRODUCER="$TEST_TMP/producer"
	CONSUMER="$TEST_TMP/consumer"
	mkdir -p "$PRODUCER" "$CONSUMER" "$TEST_TMP/fakebin"
	_make_producer "$PRODUCER"
	(cd "$PRODUCER" && bash "$SCRIPT" --generate) || return 1
	_make_consumer "$CONSUMER" "$PRODUCER"
	printf '#!/bin/sh\necho "not-a-hash  $1"\n' >"$TEST_TMP/fakebin/sha256sum"
	chmod +x "$TEST_TMP/fakebin/sha256sum"
	run env PATH="$TEST_TMP/fakebin:$PATH" bash -c "cd '$CONSUMER' && bash '$SCRIPT' --verify --plugin-cache '$CONSUMER/plugin-cache' 2>&1"
	[ "$status" -eq 2 ] || return 1
	assert_output_contains "invalid hash"
}

@test "#2237 coupled-wrapper coverage-hole refusal is a positive contract (#2552, p1r1: moved here from the regen-gate suite for covers: routing)" {
	# Until #2552 this refusal was only ever OBSERVED accidentally — as the
	# mystery rc=2 that broke the regen-gate suite. Pin it deliberately: a
	# plugin (plugin.json present) whose skills/ship-pr-cycle/run.sh is
	# missing must refuse generation rather than emit a hash set with a
	# coverage hole for the coupled wrapper.
	mkdir -p "$TEST_TMP/plug"
	(
		set -e
		cd "$TEST_TMP/plug"
		git init -q
		mkdir -p .claude-plugin hooks _lib scripts
		echo '{"version":"0.0.0"}' >.claude-plugin/plugin.json
		printf '#!/bin/bash\necho v1\n' >hooks/h.sh
		cp "$SCRIPT" scripts/hash-drift.sh
		chmod +x scripts/hash-drift.sh hooks/h.sh
		# deliberately NO skills/ship-pr-cycle/run.sh
	)
	cd "$TEST_TMP/plug" || return 1
	run scripts/hash-drift.sh --generate
	[ "$status" -eq 2 ]
	[[ $output == *"refusing a coverage hole for the coupled wrapper"* ]]
}

# ---------------------------------------------------------------------------
# #2664 — verify against the release the consumer last SYNCED, and as a
# commit/push gate (--gate) block only a change that touches plugin-managed
# files. Before this, --verify fell back to the newest INSTALLED cache when the
# pinned version was not installed; the Desktop plugin cache auto-updates, so
# one auto-update blocked every unrelated commit in every consumer.
# ---------------------------------------------------------------------------

# A plugin release laid out the way pre-commit clones it for a consumer's
# `rev:` — its own scripts/hash-drift.sh, plugin.json, committed manifest and
# consumer registry side by side. $1 = dir, $2 = version, $3 = hooks/foo.sh
# body (the one file that differs between the releases built here).
_make_release() {
	local root=$1 ver=$2 foo=$3
	mkdir -p "$root/hooks" "$root/_lib" "$root/scripts" "$root/.claude-plugin" \
		"$root/.github" "$root/skills/ship-pr-cycle"
	printf '%s\n' "$foo" >"$root/hooks/foo.sh"
	printf 'echo hook2\n' >"$root/hooks/bar.sh"
	printf 'echo lib1\n' >"$root/_lib/baz.sh"
	printf 'echo wrapper\n' >"$root/skills/ship-pr-cycle/run.sh"
	printf '# the text\n' >"$root/skills/ship-pr-cycle/SKILL.md"
	cp "$SCRIPT" "$root/scripts/hash-drift.sh"
	# The plugin-pin reader hash-drift.sh shares with every pin check (#2664).
	cp "$(dirname "$SCRIPT")/../_lib/resolve-plugin-pin.sh" \
		"$(dirname "$SCRIPT")/../_lib/resolve-plugin-identity.sh" "$root/_lib/"
	printf '#!/bin/bash\nexit 0\n' >"$root/scripts/refresh-from-source.sh"
	chmod +x "$root/scripts/hash-drift.sh" "$root/scripts/refresh-from-source.sh"
	printf '{"name":"claude-workflow-core","version":"%s"}\n' "$ver" >"$root/.claude-plugin/plugin.json"
	printf 'schema_version: 1\nconsumers:\n  - name: alpha\n    local_path: %s\n' \
		"$TEST_TMP/consumer" >"$root/.github/consumers.yml"
	(cd "$root" && git init -q && bash scripts/hash-drift.sh --generate >/dev/null 2>&1) || return 1
}

_git_commit_all() { # $1 = repo, $2 = message
	(cd "$1" && git -c core.excludesFile=/dev/null add -A &&
		git -c user.email=t@t -c user.name=t -c commit.gpgsign=false \
			-c core.hooksPath=/dev/null commit -qm "$2")
}

# A committed consumer whose mirrors are copies of release $1, pinning
# claude-workflow-core at v$2 (under repo: URL $3, if given), plus one
# unrelated file.
_make_synced_consumer() {
	local rel=$1 pin=$2 c="$TEST_TMP/consumer"
	mkdir -p "$c/.claude/hooks" "$c/.claude/_lib" "$c/stacks"
	cp "$rel/hooks/foo.sh" "$rel/hooks/bar.sh" "$c/.claude/hooks/"
	cp "$rel"/_lib/*.sh "$c/.claude/_lib/"
	printf 'services: {}\n' >"$c/stacks/compose.yaml"
	_write_pin "$pin" "${3:-}"
	(cd "$c" && git init -q) || return 1
	_git_commit_all "$c" "consumer synced"
}

_write_pin() { # $1 = plugin version the consumer pins, [$2 = its repo: URL]
	cat >"$TEST_TMP/consumer/.pre-commit-config.yaml" <<EOF
repos:
  - repo: https://github.com/adrienverge/yamllint
    rev: v1.38.0
    hooks:
      - id: yamllint
  - repo: ${2:-https://github.com/repbyrepdev/claude-workflow-core}
    rev: v$1
    hooks:
      - id: hash-drift-verify
EOF
}

# The consumer checkout as git names it (/var → /private/var on macOS).
_consumer_real() { (cd "$TEST_TMP/consumer" && pwd -P); }

# The Desktop cache after an auto-update: only a NEWER release is installed.
_install_newer_cache() {
	BASE="$TEST_TMP/cachebase"
	_make_release "$TEST_TMP/rel307" 0.34.307 'echo v307' || return 1
	mkdir -p "$BASE/0.34.307/.claude"
	cp "$TEST_TMP/rel307/.claude/.source-hashes.json" "$BASE/0.34.307/.claude/"
}

# Run the pinned release's own hash-drift.sh from inside the consumer.
_hd() { # args → hash-drift.sh
	run env HASH_DRIFT_PLUGIN_CACHE_BASE="$BASE" bash -c \
		'cd "$1" && shift && bash "$@" 2>&1' _ "$TEST_TMP/consumer" "$TEST_TMP/rel108/scripts/hash-drift.sh" "$@"
}

@test "--verify (#2664): uses its own release manifest when it IS the pinned version, not the newest cache" {
	_make_release "$TEST_TMP/rel108" 0.34.108 'echo v108' || return 1
	_make_synced_consumer "$TEST_TMP/rel108" 0.34.108 || return 1
	_install_newer_cache || return 1
	_hd --verify
	[ "$status" -eq 0 ] || return 1
	assert_output_contains "clean" || return 1
	assert_output_lacks "comparing against installed v0.34.307"
}

@test "--gate (#2664): drift in files the commit does not touch is an advisory, exit 0" {
	_make_release "$TEST_TMP/rel108" 0.34.108 'echo v108' || return 1
	_make_synced_consumer "$TEST_TMP/rel108" 0.34.108 || return 1
	# The mirrors were last synced at an OLDER release than the pin.
	printf 'echo v55\n' >"$TEST_TMP/consumer/.claude/hooks/foo.sh"
	_git_commit_all "$TEST_TMP/consumer" "older mirror" || return 1
	printf 'services: {a: {}}\n' >"$TEST_TMP/consumer/stacks/compose.yaml"
	git -C "$TEST_TMP/consumer" add stacks/compose.yaml
	_hd --verify --gate
	[ "$status" -eq 0 ] || return 1
	assert_output_contains ".claude/hooks/foo.sh" || return 1
	assert_output_contains "not blocking" || return 1
	assert_output_contains "scripts/refresh-from-source.sh --consumer-path '$(_consumer_real)'"
}

@test "--gate (#2664): a staged drifted mirror blocks with the exact refresh command" {
	# The registry names this very checkout `alpha`; the command still names
	# it by path. --consumer <name> resolves to the same local_path, so the
	# registry lookup bought nothing — and named some other checkout for a
	# linked worktree.
	_make_release "$TEST_TMP/rel108" 0.34.108 'echo v108' || return 1
	_make_synced_consumer "$TEST_TMP/rel108" 0.34.108 || return 1
	printf 'echo LOCAL EDIT\n' >"$TEST_TMP/consumer/.claude/hooks/foo.sh"
	git -C "$TEST_TMP/consumer" add .claude/hooks/foo.sh
	_hd --verify --gate
	[ "$status" -eq 1 ] || return 1
	assert_output_contains ".claude/hooks/foo.sh" || return 1
	assert_output_contains "cd '$TEST_TMP/rel108' && scripts/refresh-from-source.sh --consumer-path '$(_consumer_real)'" || return 1
	assert_output_lacks "--consumer alpha" || return 1
	assert_output_contains "local-overrides.yml"
}

@test "--gate (#2664): it is the STAGED content that is checked, not the working tree" {
	_make_release "$TEST_TMP/rel108" 0.34.108 'echo v108' || return 1
	_make_synced_consumer "$TEST_TMP/rel108" 0.34.108 || return 1
	printf 'echo LOCAL EDIT\n' >"$TEST_TMP/consumer/.claude/hooks/foo.sh"
	git -C "$TEST_TMP/consumer" add .claude/hooks/foo.sh
	# Restoring the working copy without unstaging still commits the edit.
	cp "$TEST_TMP/rel108/hooks/foo.sh" "$TEST_TMP/consumer/.claude/hooks/foo.sh"
	_hd --verify --gate
	[ "$status" -eq 1 ] || return 1
	assert_output_contains ".claude/hooks/foo.sh"
}

@test "--gate (#2664): a staged deletion of a mirror is not drift" {
	# Retiring a mirror the consumer does not use: absent from the commit, so
	# "not installed", the same as --verify treats a missing file.
	_make_release "$TEST_TMP/rel108" 0.34.108 'echo v108' || return 1
	_make_synced_consumer "$TEST_TMP/rel108" 0.34.108 || return 1
	git -C "$TEST_TMP/consumer" rm -q .claude/hooks/bar.sh
	_hd --verify --gate
	[ "$status" -eq 0 ] || return 1
	# bar.sh plus the skill's two files, which this consumer never mirrored.
	assert_output_contains "3 not-installed"
}

@test "--gate (#2664): a declared local override still lets a staged mirror edit through" {
	_make_release "$TEST_TMP/rel108" 0.34.108 'echo v108' || return 1
	_make_synced_consumer "$TEST_TMP/rel108" 0.34.108 || return 1
	printf 'echo LOCAL EDIT\n' >"$TEST_TMP/consumer/.claude/hooks/foo.sh"
	cat >"$TEST_TMP/consumer/.claude/local-overrides.yml" <<'EOF'
schema_version: 1
overrides:
  - path: .claude/hooks/foo.sh
    category: domain-extension
    reason: consumer-specific tweak
    added: "2026-12-13"
EOF
	git -C "$TEST_TMP/consumer" add .claude
	_hd --verify --gate
	[ "$status" -eq 0 ] || return 1
	assert_output_contains "1 overridden"
}

@test "--gate (#2664): moving the plugin rev re-checks EVERY managed path" {
	# The pin moves to v0.34.307 but the mirrors stay at v0.34.108. pre-commit
	# runs the hook from its clone of the NEW rev, so the gate is the 307
	# release's script — and no mirror is staged.
	_make_release "$TEST_TMP/rel108" 0.34.108 'echo v108' || return 1
	_make_synced_consumer "$TEST_TMP/rel108" 0.34.108 || return 1
	_make_release "$TEST_TMP/rel307" 0.34.307 'echo v307' || return 1
	_write_pin 0.34.307
	git -C "$TEST_TMP/consumer" add .pre-commit-config.yaml
	run bash -c 'cd "$1" && bash "$2" --verify --gate 2>&1' _ "$TEST_TMP/consumer" "$TEST_TMP/rel307/scripts/hash-drift.sh"
	[ "$status" -eq 1 ] || return 1
	assert_output_contains ".claude/hooks/foo.sh"
}

@test "--gate (#2664): a config edit that leaves the plugin rev alone does not re-baseline" {
	_make_release "$TEST_TMP/rel108" 0.34.108 'echo v108' || return 1
	_make_synced_consumer "$TEST_TMP/rel108" 0.34.108 || return 1
	printf 'echo v55\n' >"$TEST_TMP/consumer/.claude/hooks/foo.sh"
	_git_commit_all "$TEST_TMP/consumer" "older mirror" || return 1
	/usr/bin/sed -i.bak 's/rev: v1.38.0/rev: v1.39.0/' "$TEST_TMP/consumer/.pre-commit-config.yaml"
	git -C "$TEST_TMP/consumer" add .pre-commit-config.yaml
	_hd --verify --gate
	[ "$status" -eq 0 ] || return 1
	assert_output_contains "not blocking"
}

@test "--gate (#2664): a refresh commit (rev bump + refreshed mirrors) passes" {
	_make_release "$TEST_TMP/rel108" 0.34.108 'echo v108' || return 1
	_make_synced_consumer "$TEST_TMP/rel108" 0.34.108 || return 1
	_make_release "$TEST_TMP/rel307" 0.34.307 'echo v307' || return 1
	cp "$TEST_TMP/rel307/hooks/foo.sh" "$TEST_TMP/consumer/.claude/hooks/foo.sh"
	_write_pin 0.34.307
	git -C "$TEST_TMP/consumer" add -A
	run bash -c 'cd "$1" && bash "$2" --verify --gate 2>&1' _ "$TEST_TMP/consumer" "$TEST_TMP/rel307/scripts/hash-drift.sh"
	[ "$status" -eq 0 ] || return 1
	assert_output_lacks "drifted"
}

@test "--gate (#2664): at pre-push only the pushed range's paths can block" {
	_make_release "$TEST_TMP/rel108" 0.34.108 'echo v108' || return 1
	_make_synced_consumer "$TEST_TMP/rel108" 0.34.108 || return 1
	local base
	base=$(git -C "$TEST_TMP/consumer" rev-parse HEAD)
	printf 'services: {a: {}}\n' >"$TEST_TMP/consumer/stacks/compose.yaml"
	_git_commit_all "$TEST_TMP/consumer" "unrelated" || return 1
	# A drifted mirror that is NOT part of the pushed commits.
	printf 'echo v55\n' >"$TEST_TMP/consumer/.claude/hooks/foo.sh"
	PRE_COMMIT_FROM_REF=$base PRE_COMMIT_TO_REF=HEAD _hd --verify --gate
	[ "$status" -eq 0 ] || return 1
	# Now push a commit that drifts the mirror itself.
	_git_commit_all "$TEST_TMP/consumer" "drift a mirror" || return 1
	PRE_COMMIT_FROM_REF=$base PRE_COMMIT_TO_REF=HEAD _hd --verify --gate
	[ "$status" -eq 1 ] || return 1
	assert_output_contains ".claude/hooks/foo.sh"
}

@test "--gate (#2664): staging ONLY the removal of an override re-checks the mirror it covered" {
	# foo.sh drifted under a declared override, both committed. The commit
	# drops the override and touches nothing else: foo.sh is now undeclared
	# drift, so the changed override list must put it back in the gate.
	_make_release "$TEST_TMP/rel108" 0.34.108 'echo v108' || return 1
	_make_synced_consumer "$TEST_TMP/rel108" 0.34.108 || return 1
	printf 'echo LOCAL EDIT\n' >"$TEST_TMP/consumer/.claude/hooks/foo.sh"
	cat >"$TEST_TMP/consumer/.claude/local-overrides.yml" <<'EOF'
schema_version: 1
overrides:
  - path: .claude/hooks/foo.sh
    category: domain-extension
    reason: consumer-specific tweak
    added: "2026-12-13"
EOF
	_git_commit_all "$TEST_TMP/consumer" "declared override" || return 1
	printf 'schema_version: 1\noverrides: []\n' >"$TEST_TMP/consumer/.claude/local-overrides.yml"
	git -C "$TEST_TMP/consumer" add .claude/local-overrides.yml
	_hd --verify --gate
	[ "$status" -eq 1 ] || return 1
	assert_output_contains ".claude/hooks/foo.sh"
}

@test "--gate (#2664): moving an SSH-form plugin pin re-checks EVERY managed path" {
	# The shared pin reader sees the move in any URL form; an exact-URL match
	# read both versions of this config as unpinned, so nothing re-baselined.
	local ssh=git@github.com:repbyrepdev/claude-workflow-core.git
	_make_release "$TEST_TMP/rel108" 0.34.108 'echo v108' || return 1
	_make_synced_consumer "$TEST_TMP/rel108" 0.34.108 "$ssh" || return 1
	_make_release "$TEST_TMP/rel307" 0.34.307 'echo v307' || return 1
	_write_pin 0.34.307 "$ssh"
	git -C "$TEST_TMP/consumer" add .pre-commit-config.yaml
	mkdir -p "$TEST_TMP/nocache"
	run env HASH_DRIFT_PLUGIN_CACHE_BASE="$TEST_TMP/nocache" bash -c 'cd "$1" && bash "$2" --verify --gate 2>&1' \
		_ "$TEST_TMP/consumer" "$TEST_TMP/rel307/scripts/hash-drift.sh"
	[ "$status" -eq 1 ] || return 1
	assert_output_contains ".claude/hooks/foo.sh"
}

@test "--gate (#2664): git failing to read the index exits 2, never passes the change unchecked" {
	# A corrupt index: the change cannot be listed or read. Reading each path
	# from git one by one fails the same way, and used to count every touched
	# path as "not installed" — a clean pass.
	_make_release "$TEST_TMP/rel108" 0.34.108 'echo v108' || return 1
	_make_synced_consumer "$TEST_TMP/rel108" 0.34.108 || return 1
	printf 'echo LOCAL EDIT\n' >"$TEST_TMP/consumer/.claude/hooks/foo.sh"
	git -C "$TEST_TMP/consumer" add .claude/hooks/foo.sh
	printf 'garbage' >"$TEST_TMP/consumer/.git/index"
	_hd --verify --gate
	[ "$status" -eq 2 ] || return 1
	assert_output_lacks "clean"
}

@test "--gate (#2664): inherited PRE_COMMIT_FROM_REF/TO_REF cannot wave a staged drifted mirror through a commit" {
	# pre-commit sets the two only at pre-push and never clears them at the
	# commit stage. Set to HEAD for a real `git commit`, they used to turn the
	# gate into "check this empty push": the staged drift passed as advisory,
	# with no HASH_DRIFT_VERIFY_SKIP audit entry.
	_make_release "$TEST_TMP/rel108" 0.34.108 'echo v108' || return 1
	_make_synced_consumer "$TEST_TMP/rel108" 0.34.108 || return 1
	mkdir -p "$TEST_TMP/hooks"
	printf '#!/bin/sh\nexec bash "%s" --verify --gate\n' "$TEST_TMP/rel108/scripts/hash-drift.sh" \
		>"$TEST_TMP/hooks/pre-commit"
	chmod +x "$TEST_TMP/hooks/pre-commit"
	printf 'echo LOCAL EDIT\n' >"$TEST_TMP/consumer/.claude/hooks/foo.sh"
	git -C "$TEST_TMP/consumer" add .claude/hooks/foo.sh
	run env PRE_COMMIT_FROM_REF=HEAD PRE_COMMIT_TO_REF=HEAD git -C "$TEST_TMP/consumer" \
		-c core.hooksPath="$TEST_TMP/hooks" -c user.email=t@t -c user.name=t -c commit.gpgsign=false \
		commit -qm "drift a mirror"
	[ "$status" -ne 0 ] || return 1
	assert_output_contains ".claude/hooks/foo.sh" || return 1
	# Nothing was committed.
	[ "$(git -C "$TEST_TMP/consumer" rev-list --count HEAD)" -eq 1 ] || return 1
	# A real pre-push (git exports no GIT_INDEX_FILE there) still checks only
	# the pushed range: the staged, unpushed edit is not what is being pushed.
	PRE_COMMIT_FROM_REF=HEAD PRE_COMMIT_TO_REF=HEAD _hd --verify --gate
	[ "$status" -eq 0 ] || return 1
	assert_output_contains "not blocking"
}

@test "--gate (#2664): a pushed-range ref that names no commit exits 2 and never reaches git as an option" {
	_make_release "$TEST_TMP/rel108" 0.34.108 'echo v108' || return 1
	_make_synced_consumer "$TEST_TMP/rel108" 0.34.108 || return 1
	PRE_COMMIT_FROM_REF="--output=$TEST_TMP/injected" PRE_COMMIT_TO_REF=HEAD _hd --verify --gate
	[ "$status" -eq 2 ] || return 1
	assert_output_contains "PRE_COMMIT_FROM_REF" || return 1
	[ ! -e "$TEST_TMP/injected" ]
}

# Write an override for each consumer path given to the consumer's
# .claude/local-overrides.yml.
_override() {
	local p
	{
		printf 'schema_version: 1\noverrides:\n'
		for p in "$@"; do
			printf '  - path: %s\n    category: legacy\n    reason: test\n    added: "2026-12-14"\n' "$p"
		done
	} >"$TEST_TMP/consumer/.claude/local-overrides.yml"
}

# On a branch `upgrade`, a refresh to 0.34.307 (mirrors and pin together);
# the checkout is left on the original branch, pinned at 0.34.108. Prints
# the commit the consumer started from, then the upgrade commit.
_upgrade_branch() {
	local c="$TEST_TMP/consumer" base
	base=$(git -C "$c" rev-parse HEAD) || return 1
	git -C "$c" checkout -q -b upgrade || return 1
	cp "$TEST_TMP/rel307/hooks/foo.sh" "$c/.claude/hooks/foo.sh"
	_write_pin 0.34.307
	_git_commit_all "$c" "refresh to 0.34.307" >/dev/null || return 1
	printf '%s %s\n' "$base" "$(git -C "$c" rev-parse HEAD)"
	git -C "$c" checkout -q - || return 1
}

@test "--gate (#2664): a change git cannot list exits 2, even when every managed path is overridden" {
	# Listing failure used to mean "check every managed path" — which passes
	# when every one of them is overridden, so a corrupt index went through.
	_make_release "$TEST_TMP/rel108" 0.34.108 'echo v108' || return 1
	_make_synced_consumer "$TEST_TMP/rel108" 0.34.108 || return 1
	_override .claude/hooks/foo.sh .claude/hooks/bar.sh .claude/_lib/baz.sh \
		.claude/_lib/resolve-plugin-pin.sh .claude/_lib/resolve-plugin-identity.sh \
		.claude/skills/ship-pr-cycle/run.sh
	_git_commit_all "$TEST_TMP/consumer" "override every mirror" || return 1
	printf 'garbage' >"$TEST_TMP/consumer/.git/index"
	_hd --verify --gate
	[ "$status" -eq 2 ] || return 1
	assert_output_contains "could not list the paths this commit changes"
}

@test "--gate (#2664): a staged mirror is judged by its staged bytes, not a working copy git converts" {
	# eol=crlf: git stores LF, checks out CRLF and calls the two equal. The
	# staged blob is the release's; the working copy's bytes are not.
	_make_release "$TEST_TMP/rel108" 0.34.108 'echo v108' || return 1
	_make_synced_consumer "$TEST_TMP/rel108" 0.34.108 || return 1
	printf '.claude/hooks/foo.sh text eol=crlf\n' >"$TEST_TMP/consumer/.gitattributes"
	printf 'echo v55\n' >"$TEST_TMP/consumer/.claude/hooks/foo.sh"
	_git_commit_all "$TEST_TMP/consumer" "older mirror, crlf checkout" || return 1
	printf 'echo v108\r\n' >"$TEST_TMP/consumer/.claude/hooks/foo.sh"
	git -C "$TEST_TMP/consumer" add .claude/hooks/foo.sh
	# git stores the release's bytes and calls the working copy unchanged.
	[ "$(git -C "$TEST_TMP/consumer" cat-file blob :.claude/hooks/foo.sh)" = "echo v108" ] || return 1
	[ -z "$(git -C "$TEST_TMP/consumer" diff --name-only -- .claude/hooks/foo.sh)" ] || return 1
	_hd --verify --gate
	[ "$status" -eq 0 ] || return 1
	assert_output_lacks "drifted"
}

@test "--verify (#2664): with a baseline of unknown version the refresh command names no other checkout" {
	# The manifest-only cache dir records no version: nothing says this
	# script's own checkout is the release that manifest came from.
	PRODUCER="$TEST_TMP/producer"
	CONSUMER="$TEST_TMP/consumer"
	mkdir -p "$PRODUCER" "$CONSUMER"
	_make_producer "$PRODUCER"
	(cd "$PRODUCER" && bash "$SCRIPT" --generate) || return 1
	_make_consumer "$CONSUMER" "$PRODUCER"
	printf 'echo DRIFTED\n' >"$CONSUMER/.claude/hooks/foo.sh"
	run bash -c "cd '$CONSUMER' && bash '$SCRIPT' --verify --plugin-cache '$CONSUMER/plugin-cache' 2>&1"
	[ "$status" -eq 1 ] || return 1
	assert_output_lacks "&& scripts/refresh-from-source.sh" || return 1
	assert_output_contains "supplied $CONSUMER/plugin-cache/.claude/.source-hashes.json"
}

@test "--verify (#2664): a baseline plugin.json that does not parse exits 2, not 'version unknown'" {
	PRODUCER="$TEST_TMP/producer"
	CONSUMER="$TEST_TMP/consumer"
	mkdir -p "$PRODUCER" "$CONSUMER"
	_make_producer "$PRODUCER"
	(cd "$PRODUCER" && bash "$SCRIPT" --generate) || return 1
	_make_consumer "$CONSUMER" "$PRODUCER"
	mkdir -p "$CONSUMER/plugin-cache/.claude-plugin"
	printf '{broken' >"$CONSUMER/plugin-cache/.claude-plugin/plugin.json"
	run bash -c "cd '$CONSUMER' && bash '$SCRIPT' --verify --plugin-cache '$CONSUMER/plugin-cache' 2>&1"
	[ "$status" -eq 2 ] || return 1
	assert_output_contains "does not parse"
}

@test "--gate (#2664): at pre-push an override that exists only in the checkout does not exempt pushed content" {
	_make_release "$TEST_TMP/rel108" 0.34.108 'echo v108' || return 1
	_make_synced_consumer "$TEST_TMP/rel108" 0.34.108 || return 1
	local base
	base=$(git -C "$TEST_TMP/consumer" rev-parse HEAD)
	printf 'echo LOCAL EDIT\n' >"$TEST_TMP/consumer/.claude/hooks/foo.sh"
	_git_commit_all "$TEST_TMP/consumer" "drift a mirror" || return 1
	_override .claude/hooks/foo.sh
	PRE_COMMIT_FROM_REF=$base PRE_COMMIT_TO_REF=HEAD _hd --verify --gate
	[ "$status" -eq 1 ] || return 1
	assert_output_contains ".claude/hooks/foo.sh"
}

@test "--gate (#2664): at commit an override the commit does not stage does not exempt the staged mirror" {
	_make_release "$TEST_TMP/rel108" 0.34.108 'echo v108' || return 1
	_make_synced_consumer "$TEST_TMP/rel108" 0.34.108 || return 1
	printf 'echo LOCAL EDIT\n' >"$TEST_TMP/consumer/.claude/hooks/foo.sh"
	git -C "$TEST_TMP/consumer" add .claude/hooks/foo.sh
	_override .claude/hooks/foo.sh
	_hd --verify --gate
	[ "$status" -eq 1 ] || return 1
	assert_output_contains ".claude/hooks/foo.sh"
}

@test "--gate (#2664): a push is checked against the release ITS commit pins, not the checkout's" {
	# The checkout pins 0.34.108, so 0.34.108's script runs; the pushed branch
	# is a refresh to 0.34.307, correct against 0.34.307 alone.
	_make_release "$TEST_TMP/rel108" 0.34.108 'echo v108' || return 1
	_make_synced_consumer "$TEST_TMP/rel108" 0.34.108 || return 1
	_install_newer_cache || return 1
	local range
	range=$(_upgrade_branch) || return 1
	PRE_COMMIT_FROM_REF=${range% *} PRE_COMMIT_TO_REF=${range#* } _hd --verify --gate
	[ "$status" -eq 0 ] || return 1
	assert_output_lacks "drifted"
}

@test "--gate (#2664): refs a commit inherits that name a range pinned to another release exit 2" {
	# The commit's own baseline (0.34.108) and the range's (0.34.307) differ;
	# neither may judge the other's content.
	_make_release "$TEST_TMP/rel108" 0.34.108 'echo v108' || return 1
	_make_synced_consumer "$TEST_TMP/rel108" 0.34.108 || return 1
	_install_newer_cache || return 1
	local range
	range=$(_upgrade_branch) || return 1
	GIT_INDEX_FILE=.git/index PRE_COMMIT_FROM_REF=${range% *} PRE_COMMIT_TO_REF=${range#* } _hd --verify --gate
	[ "$status" -eq 2 ] || return 1
	assert_output_contains "PRE_COMMIT_FROM_REF"
}

@test "--verify (#2664): a frozen commit-SHA pin is matched by the clone that IS that commit" {
	# `pre-commit autoupdate --freeze` pins a commit, not a version. The clone
	# pre-commit made of it is the exact release, whatever plugin.json says;
	# only a newer installed cache exists besides.
	_make_release "$TEST_TMP/rel108" 0.34.108 'echo v108' || return 1
	_git_commit_all "$TEST_TMP/rel108" "release 0.34.108" || return 1
	local sha
	sha=$(git -C "$TEST_TMP/rel108" rev-parse HEAD) || return 1
	_make_synced_consumer "$TEST_TMP/rel108" 0.34.108 || return 1
	/usr/bin/sed -i.bak "s|rev: v0.34.108|rev: $sha  # frozen: v0.34.108|" "$TEST_TMP/consumer/.pre-commit-config.yaml"
	_install_newer_cache || return 1
	_hd --verify
	[ "$status" -eq 0 ] || return 1
	assert_output_lacks "comparing against installed" || return 1
	# A hook's GIT_DIR names the consumer; the lookup into the clone ignores it.
	GIT_DIR="$TEST_TMP/consumer/.git" _hd --verify
	[ "$status" -eq 0 ] || return 1
	assert_output_lacks "comparing against installed"
}

# Install release dir $1's manifest as installed cache version $2 (BASE).
_cache_release() {
	BASE="$TEST_TMP/cachebase"
	mkdir -p "$BASE/$2/.claude" || return 1
	cp "$1/.claude/.source-hashes.json" "$BASE/$2/.claude/"
}

# Delete the loose object the consumer stores for spec $1 — a damaged object
# store, as a disk fault or an interrupted copy leaves one.
_drop_object() {
	local oid
	oid=$(git -C "$TEST_TMP/consumer" rev-parse --verify --quiet "$1") || return 1
	rm -f "$TEST_TMP/consumer/.git/objects/${oid:0:2}/${oid:2}"
	! git -C "$TEST_TMP/consumer" cat-file -e "$oid" 2>/dev/null
}

@test "--gate (#2664): a pushed config git cannot read exits 2, never falls back to another release" {
	# Only the config's blob is lost; git still lists the range and the tree.
	# Read as "no config", the push was judged against the newest installed
	# release instead of the one it pins.
	_make_release "$TEST_TMP/rel108" 0.34.108 'echo v108' || return 1
	_make_synced_consumer "$TEST_TMP/rel108" 0.34.108 || return 1
	_cache_release "$TEST_TMP/rel108" 0.34.108 || return 1
	local base
	base=$(git -C "$TEST_TMP/consumer" rev-parse HEAD)
	/usr/bin/sed -i.bak 's/rev: v1.38.0/rev: v1.39.0/' "$TEST_TMP/consumer/.pre-commit-config.yaml"
	_git_commit_all "$TEST_TMP/consumer" "bump yamllint" || return 1
	_drop_object HEAD:.pre-commit-config.yaml || return 1
	PRE_COMMIT_FROM_REF=$base PRE_COMMIT_TO_REF=HEAD _hd --verify --gate
	[ "$status" -eq 2 ] || return 1
	assert_output_contains "could not read .pre-commit-config.yaml"
}

@test "--gate (#2664): a pushed override list git cannot read exits 2, never drops the declared override" {
	_make_release "$TEST_TMP/rel108" 0.34.108 'echo v108' || return 1
	_make_synced_consumer "$TEST_TMP/rel108" 0.34.108 || return 1
	local base
	base=$(git -C "$TEST_TMP/consumer" rev-parse HEAD)
	printf 'echo LOCAL EDIT\n' >"$TEST_TMP/consumer/.claude/hooks/foo.sh"
	_override .claude/hooks/foo.sh
	_git_commit_all "$TEST_TMP/consumer" "declared override" || return 1
	_drop_object HEAD:.claude/local-overrides.yml || return 1
	PRE_COMMIT_FROM_REF=$base PRE_COMMIT_TO_REF=HEAD _hd --verify --gate
	[ "$status" -eq 2 ] || return 1
	assert_output_contains "could not read .claude/local-overrides.yml"
}

@test "--gate (#2664): a pushed range whose history git cannot walk exits 2, never diffs from FROM instead" {
	_make_release "$TEST_TMP/rel108" 0.34.108 'echo v108' || return 1
	_make_synced_consumer "$TEST_TMP/rel108" 0.34.108 || return 1
	local base mid
	base=$(git -C "$TEST_TMP/consumer" rev-parse HEAD)
	printf 'services: {a: {}}\n' >"$TEST_TMP/consumer/stacks/compose.yaml"
	_git_commit_all "$TEST_TMP/consumer" "middle" || return 1
	mid=$(git -C "$TEST_TMP/consumer" rev-parse HEAD)
	printf 'services: {b: {}}\n' >"$TEST_TMP/consumer/stacks/compose.yaml"
	_git_commit_all "$TEST_TMP/consumer" "top" || return 1
	_drop_object "$mid" || return 1
	PRE_COMMIT_FROM_REF=$base PRE_COMMIT_TO_REF=HEAD _hd --verify --gate
	[ "$status" -eq 2 ] || return 1
	assert_output_contains "merge-base"
}

@test "--gate (#2664): a FROM with no common ancestor is diffed directly, as before" {
	# merge-base's own "none" (exit 1) is an unrelated history, not an error:
	# everything the pushed commit holds is in the range.
	_make_release "$TEST_TMP/rel108" 0.34.108 'echo v108' || return 1
	_make_synced_consumer "$TEST_TMP/rel108" 0.34.108 || return 1
	local orphan
	orphan=$(git -C "$TEST_TMP/consumer" -c user.email=t@t -c user.name=t \
		commit-tree "$(git -C "$TEST_TMP/consumer" hash-object -t tree /dev/null)" -m unrelated) || return 1
	PRE_COMMIT_FROM_REF=$orphan PRE_COMMIT_TO_REF=HEAD _hd --verify --gate
	[ "$status" -eq 0 ] || return 1
	assert_output_lacks "drifted"
}

@test "--gate (#2664): a staged pin the reader cannot locate exits 2 and names it; no fallback release judges the commit" {
	_make_release "$TEST_TMP/rel108" 0.34.108 'echo v108' || return 1
	_make_synced_consumer "$TEST_TMP/rel108" 0.34.108 || return 1
	_cache_release "$TEST_TMP/rel108" 0.34.108 || return 1
	printf 'repos:\n  - {repo: https://github.com/repbyrepdev/claude-workflow-core, rev: v0.34.108}\n' \
		>"$TEST_TMP/consumer/.pre-commit-config.yaml"
	git -C "$TEST_TMP/consumer" add .pre-commit-config.yaml
	_hd --verify --gate
	[ "$status" -eq 2 ] || return 1
	assert_output_contains "the staged .pre-commit-config.yaml"
}

@test "--gate (#2664): a pinned release installed nowhere exits 2 and names it; plain --verify still falls back" {
	_make_release "$TEST_TMP/rel108" 0.34.108 'echo v108' || return 1
	_make_synced_consumer "$TEST_TMP/rel108" 0.34.55 || return 1
	_cache_release "$TEST_TMP/rel108" 0.34.108 || return 1
	_hd --verify --gate
	[ "$status" -eq 2 ] || return 1
	assert_output_contains "v0.34.55" || return 1
	_hd --verify
	[ "$status" -eq 0 ] || return 1
	assert_output_contains "comparing against installed v0.34.108"
}

@test "--verify (#2664): a manifest that is not an object, or whose files is not one, exits 2, never 'clean'" {
	# `files: null` used to yield no rows and an expected count of 0, which
	# matched: a manifest listing nothing passed as clean.
	CONSUMER="$TEST_TMP/consumer"
	mkdir -p "$CONSUMER/plugin-cache/.claude"
	(cd "$CONSUMER" && git init -q) || return 1
	local doc
	for doc in '{"schema_version":1,"files":null}' '{"schema_version":1,"files":[]}' \
		'{"schema_version":1,"files":"x"}' '[]'; do
		printf '%s\n' "$doc" >"$CONSUMER/plugin-cache/.claude/.source-hashes.json"
		run bash -c "cd '$CONSUMER' && bash '$SCRIPT' --verify --plugin-cache '$CONSUMER/plugin-cache' 2>&1"
		[ "$status" -eq 2 ] || {
			echo "accepted: $doc -> $status $output"
			return 1
		}
	done
}
