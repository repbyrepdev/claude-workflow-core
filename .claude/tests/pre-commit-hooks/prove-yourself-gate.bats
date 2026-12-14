#!/usr/bin/env bats
# covers: pre-commit-hooks/prove-yourself-gate.sh _lib/prove-yourself-scope.sh
#
# #2291: pre-commit gate enforcing per-finding prove-yourself coverage +
# graduation. It delegates record-shape validation to the skill (check-commit),
# then enforces that the latest Phase 1 round's findings are all covered by
# prove-yourself records before allowing the commit, and writes a graduation
# marker on success. bash-3.2 compatible (no mapfile).
#
# Injection points exercised: PROVE_YOURSELF_GATE_SKIP[_REASON] (bypass),
# PROVE_YOURSELF_SKILL (stub skill / fail-closed path), and the review-log +
# prove-yourself state-file fixtures for the coverage math.
#
# Every test asserts behaviour (stdout/stderr content or a filesystem side
# effect), not just exit status: silent paths assert empty output, the bypass
# asserts its stderr notice, and graduation asserts both the marker contents
# AND the success message. Outputs were dogfooded against the live hook.

setup() {
	SCRIPT="${BATS_TEST_DIRNAME}/../../../pre-commit-hooks/prove-yourself-gate.sh"
	[ -f "$SCRIPT" ]
	TEST_TMP=$(mktemp -d -t prove-yourself-gate.XXXXXX) || {
		echo "FATAL: mktemp failed" >&2
		return 1
	}
	# `-b main`: with no main, scoping takes its ancestry fallback (and
	# WARNs), so a bare `git init` would make the scope arm under test
	# depend on the host's init.defaultBranch.
	(
		cd "$TEST_TMP" || exit 1
		git init -q -b main
		git config user.email t@t.t
		git config user.name t
		git commit -q --allow-empty -m seed
	) || {
		echo "FATAL: fixture init failed" >&2
		return 1
	}
	mkdir -p "$TEST_TMP/.claude/review-log" \
		"$TEST_TMP/.claude/.session-state/prove-yourself" \
		"$TEST_TMP/.claude/logs"
	# Stub skill: `check-commit` exits ${STUB_RC:-0}. Wired via the
	# PROVE_YOURSELF_SKILL override so tests never touch the real skill.
	STUB="$TEST_TMP/stub-skill.sh"
	cat >"$STUB" <<'EOF'
#!/bin/bash
[ "${1:-}" = "check-commit" ] && exit "${STUB_RC:-0}"
exit 0
EOF
	chmod +x "$STUB"
	HEAD_SHA=$(cd "$TEST_TMP" && git rev-parse HEAD)
	BRANCH=$(cd "$TEST_TMP" && git symbolic-ref --short HEAD)
}

teardown() {
	[ -n "${TEST_TMP:-}" ] && rm -rf "$TEST_TMP"
}

# Write a Phase 1 round-1 review-log entry with <findings> findings.
_seed_round() {
	printf '{"phase":1,"round":1,"agent":"code-reviewer","findings":%s,"ts":"2020-01-01T00:00:00Z","status":"ok"}\n' \
		"$1" >"$TEST_TMP/.claude/review-log/${HEAD_SHA}.jsonl"
}

# _seed_cover <covers_count> [source=phase1] [ts=2020-01-02T00:00:00Z] [branch=$BRANCH]
# Default ts is AFTER the round start; default source is phase1; default
# branch is the fixture's own (#2665: only this branch's records count).
_seed_cover() {
	_COVER_N=$((${_COVER_N:-0} + 1))
	printf '{"source":"%s","covers_count":%s,"ts":"%s","branch":"%s"}\n' \
		"${2:-phase1}" "$1" "${3:-2020-01-02T00:00:00Z}" "${4:-$BRANCH}" \
		>"$TEST_TMP/.claude/.session-state/prove-yourself/cover-${_COVER_N}.json"
}

_run_gate() {
	run bash -c "cd '$TEST_TMP' && PROVE_YOURSELF_SKILL='$STUB' '$SCRIPT'"
}

@test "no review log → passes (exit 0)" {
	_run_gate
	# Clean pass with no output proves the no-log short-circuit ran (a real
	# coverage path would emit a coverage/graduation message).
	[ "$status" -eq 0 ]
	[ -z "$output" ]
}

@test "PROVE_YOURSELF_GATE_SKIP=1 with reason → passes + audit-logged" {
	run bash -c "cd '$TEST_TMP' && PROVE_YOURSELF_GATE_SKIP=1 PROVE_YOURSELF_GATE_SKIP_REASON='ci hotfix' PROVE_YOURSELF_SKILL='$STUB' '$SCRIPT'"
	[ "$status" -eq 0 ]
	# The bypass announces itself on stderr (not a silent pass).
	[[ $output == *bypass* ]] || return 1
	[ -f "$TEST_TMP/.claude/logs/prove-yourself-gate-skip.jsonl" ]
	# Key assertion last: the reason reached the audit log.
	grep -q 'ci hotfix' "$TEST_TMP/.claude/logs/prove-yourself-gate-skip.jsonl"
}

@test "PROVE_YOURSELF_GATE_SKIP=1 without reason → still passes, logs no-reason" {
	# Documented behaviour: the bypass exits 0 regardless of reason. The #2275
	# plan's 'deny without reason' is NOT what the hook does (dogfooded).
	run bash -c "cd '$TEST_TMP' && PROVE_YOURSELF_GATE_SKIP=1 PROVE_YOURSELF_SKILL='$STUB' '$SCRIPT'"
	[ "$status" -eq 0 ]
	[[ $output == *bypass* ]] || return 1
	grep -q 'no-reason' "$TEST_TMP/.claude/logs/prove-yourself-gate-skip.jsonl"
}

@test "skill not found / not executable → fail-closed (exit 1)" {
	run bash -c "cd '$TEST_TMP' && PROVE_YOURSELF_SKILL='$TEST_TMP/does-not-exist' '$SCRIPT'"
	[ "$status" -eq 1 ]
	[[ $output == *"not found or not executable"* ]]
}

@test "skill check-commit non-zero → forwards the exit code" {
	run bash -c "cd '$TEST_TMP' && STUB_RC=3 PROVE_YOURSELF_SKILL='$STUB' '$SCRIPT'"
	# The stub is silent, so the hook forwards the code with no extra output.
	[ "$status" -eq 3 ]
	[ -z "$output" ]
}

@test "round findings fully covered → passes + graduation marker written" {
	_seed_round 2
	_seed_cover 1
	_seed_cover 1
	_run_gate
	[ "$status" -eq 0 ]
	# The success path announces graduation on stderr...
	[[ $output == *graduated* ]] || return 1
	# ...and (key assertions last) the marker exists AND records this round (not
	# just any stray .json), proving graduation_mark wrote a well-formed marker.
	marker=$(find "$TEST_TMP/.claude/.session-state/phase-graduation" -name '*.json' 2>/dev/null | head -1)
	[ -n "$marker" ]
	[ "$(jq -r '.phase1_round' "$marker")" = "1" ]
}

@test "round findings under-covered → BLOCKED (exit 1)" {
	_seed_round 2
	_seed_cover 1
	_run_gate
	# Key assertions last: non-zero exit AND the coverage-gap message.
	[ "$status" -eq 1 ]
	[[ $output == *coverage* ]]
}

@test "a non-phase1 source record does NOT count toward coverage (BLOCKED)" {
	# The source filter (records without source==phase1 are excluded) is what
	# stops a --source cr / phase0.5 record from satisfying the Phase 1 gate.
	_seed_round 2
	_seed_cover 2 cr
	_run_gate
	[ "$status" -eq 1 ]
	[[ $output == *coverage* ]]
}

@test "coverage filed before the round start does NOT count (BLOCKED)" {
	# The time-window (ts >= round-start) is what stops prior-PR records from
	# giving every commit a free pass.
	_seed_round 2
	_seed_cover 2 phase1 2019-12-31T00:00:00Z
	_run_gate
	[ "$status" -eq 1 ]
	[[ $output == *coverage* ]]
}

# ---- #2665: only THIS branch's records count ------------------------------
# The coverage count walked the whole state dir recursively. check-commit
# validates only this branch's top-level records, so anything else that
# counted was coverage nobody had validated.

@test "#2665: another branch's record does NOT count toward coverage (BLOCKED)" {
	_seed_round 2
	_seed_cover 1
	_seed_cover 1 phase1 2020-01-02T00:00:00Z "feat/some-other-pr"
	_run_gate
	[ "$status" -eq 1 ] || {
		echo "another branch's record satisfied this branch's coverage: $output"
		return 1
	}
	[[ $output == *"Prove-yourself records cover: 1"* ]]
}

@test "#2665: a record with no attribution at all does NOT count (BLOCKED)" {
	_seed_round 1
	printf '{"source":"phase1","covers_count":1,"ts":"2020-01-02T00:00:00Z"}\n' \
		>"$TEST_TMP/.claude/.session-state/prove-yourself/legacy.json"
	_run_gate
	[ "$status" -eq 1 ] || {
		echo "an unattributed record counted as this branch's coverage: $output"
		return 1
	}
	[[ $output == *"Prove-yourself records cover: 0"* ]]
}

@test "#2665: a record parked in a subdirectory does NOT count (BLOCKED)" {
	# check-commit's glob never validates it, so it must not count either.
	_seed_round 1
	mkdir -p "$TEST_TMP/.claude/.session-state/prove-yourself/archive"
	printf '{"source":"phase1","covers_count":1,"ts":"2020-01-02T00:00:00Z","branch":"%s"}\n' "$BRANCH" \
		>"$TEST_TMP/.claude/.session-state/prove-yourself/archive/x.json"
	_run_gate
	[ "$status" -eq 1 ] || {
		echo "an unvalidated record in a subdirectory counted: $output"
		return 1
	}
	[[ $output == *"Prove-yourself records cover: 0"* ]]
}

@test "#2665: a record attributed by its covered sha counts without a branch stamp" {
	# Detached-HEAD records carry no branch; the sha alone places them.
	_seed_round 1
	printf '{"source":"phase1","covers_count":1,"ts":"2020-01-02T00:00:00Z","covered_sha":"%s"}\n' "$HEAD_SHA" \
		>"$TEST_TMP/.claude/.session-state/prove-yourself/by-sha.json"
	_run_gate
	[ "$status" -eq 0 ] || {
		echo "a record covering HEAD did not count: $output"
		return 1
	}
	[[ $output == *graduated* ]]
}

@test "#2665: an older recorder's fix record counts through its ledger row" {
	# Fix records written before #2665 have neither stamp; the tracked
	# ledger row for the same evidence_path holds the sha they covered.
	_seed_round 1
	printf '{"source":"phase1","covers_count":1,"ts":"2020-01-02T00:00:00Z"}\n' \
		>"$TEST_TMP/.claude/.session-state/prove-yourself/inflight.json"
	mkdir -p "$TEST_TMP/.claude/audit"
	printf '{"kind":"fix","covered_sha":"%s","evidence_path":".claude/.session-state/prove-yourself/inflight.json"}\n' "$HEAD_SHA" \
		>"$TEST_TMP/.claude/audit/prove-yourself.jsonl"
	_run_gate
	[ "$status" -eq 0 ] || {
		echo "an in-flight record attributed by the ledger did not count: $output"
		return 1
	}
	[[ $output == *graduated* ]]
}

# ---- #2665: "could not tell" refuses ---------------------------------------
# When scope cannot be determined the gate must refuse. Counting zero, or
# counting everything, would each answer a question nobody could answer.

@test "#2665: an unreadable ledger refuses the commit rather than counting (exit 1)" {
	# check-commit (stubbed) passes, so this is the gate's OWN scope call.
	# A record that would cover the round if it were counted.
	_seed_round 1
	_seed_cover 1
	# A directory where the tracked ledger should be: jq cannot read it.
	mkdir -p "$TEST_TMP/.claude/audit/prove-yourself.jsonl"
	_run_gate
	[ "$status" -eq 1 ] || {
		echo "an unreadable ledger did not refuse (rc $status): $output"
		return 1
	}
	# The refusal, not a coverage gap. A `|| true` on the scope call would
	# count zero records and block with the coverage message instead.
	[[ $output == *"could not determine which records belong to this branch"* ]] || {
		echo "blocked, but not by the scope refusal: $output"
		return 1
	}
	[ -z "$(find "$TEST_TMP/.claude/.session-state/phase-graduation" -name '*.json' 2>/dev/null)" ]
}

@test "#2665: a missing scope lib refuses the commit (exit 1)" {
	# A copy of the gate with no _lib/ beside it.
	mkdir -p "$TEST_TMP/plug/pre-commit-hooks"
	cp "$SCRIPT" "$TEST_TMP/plug/pre-commit-hooks/prove-yourself-gate.sh"
	_seed_round 1
	_seed_cover 1
	run bash -c "cd '$TEST_TMP' && PROVE_YOURSELF_SKILL='$STUB' bash '$TEST_TMP/plug/pre-commit-hooks/prove-yourself-gate.sh'"
	[ "$status" -eq 1 ] || {
		echo "a missing scope lib did not refuse (rc $status): $output"
		return 1
	}
	[[ $output == *"prove-yourself-scope.sh — this branch's coverage cannot be counted, refusing"* ]]
}

# ---- covers_count that is not an integer -----------------------------------
# check-commit does not type-check covers_count. Without the integer guard,
# `[ 1.5 -lt 1 ]` errors inside the `if`, skips the block, and the commit
# graduates. An unreadable count is no coverage.

@test "a fractional covers_count counts as no coverage (BLOCKED)" {
	_seed_round 1
	printf '{"source":"phase1","covers_count":1.5,"ts":"2020-01-02T00:00:00Z","branch":"%s"}\n' "$BRANCH" \
		>"$TEST_TMP/.claude/.session-state/prove-yourself/fraction.json"
	_run_gate
	[ "$status" -eq 1 ] || {
		echo "a covers_count of 1.5 let the commit through (rc $status): $output"
		return 1
	}
	[[ $output == *"Prove-yourself records cover: 0"* ]] || return 1
	[ -z "$(find "$TEST_TMP/.claude/.session-state/phase-graduation" -name '*.json' 2>/dev/null)" ]
}

@test "a string covers_count counts as no coverage (BLOCKED)" {
	_seed_round 1
	printf '{"source":"phase1","covers_count":"2","ts":"2020-01-02T00:00:00Z","branch":"%s"}\n' "$BRANCH" \
		>"$TEST_TMP/.claude/.session-state/prove-yourself/string.json"
	_run_gate
	[ "$status" -eq 1 ] || {
		echo "a covers_count of \"2\" let the commit through (rc $status): $output"
		return 1
	}
	[[ $output == *"Prove-yourself records cover: 0"* ]] || return 1
	[ -z "$(find "$TEST_TMP/.claude/.session-state/phase-graduation" -name '*.json' 2>/dev/null)" ]
}

@test "a round with zero findings passes without graduating" {
	_seed_round 0
	_run_gate
	[ "$status" -eq 0 ]
	# Zero findings short-circuits silently before the graduation step, so no
	# marker is written — distinguishes 'ran the coverage math, nothing to
	# enforce' from 'bailed early because no review log'.
	[ -z "$output" ]
	[ -z "$(find "$TEST_TMP/.claude/.session-state/phase-graduation" -name '*.json' 2>/dev/null)" ]
}
