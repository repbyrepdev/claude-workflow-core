#!/usr/bin/env bats
# covers: skills/prove-yourself-audit/run.sh _lib/prove-yourself-scope.sh
# shellcheck disable=SC2030,SC2031  # each bats test runs in its own subshell — env exports (PROVE_RETEST_TIMEOUT) are deliberately per-test
#
# #2562: record-fix re-executes its retest evidence. These tests pin the
# three mechanical guarantees: (1) the recorded command is RUN and its
# actual rc must match the claimed --retest-rc (EVIDENCE MISMATCH refusal
# otherwise); (2) the written record carries the retest_verified stamp and
# audit refuses fix records without it (hand-forged / pre-#2562 records
# cannot pass the commit gate); (3) cited cycle-critical files demand the
# real entry point inside the retest command text.
#
# The suite runs the REAL skill inside a throwaway git repo so REPO_ROOT
# (and therefore STATE_DIR + the tracked audit log) resolve to the sandbox,
# never to this repo's live session state.

load ../review-base-fixture

setup() {
	SKILL="${BATS_TEST_DIRNAME}/../../../skills/prove-yourself-audit/run.sh"
	[ -f "$SKILL" ]
	TEST_TMP=$(mktemp -d -t prove-yourself-audit.XXXXXX) || {
		echo "FATAL: mktemp failed" >&2
		return 1
	}
	# `-b main`: with no main, check-commit's scoping takes its ancestry
	# fallback (and WARNs), so a bare `git init` would make the scope arm
	# under test depend on the host's init.defaultBranch.
	(
		cd "$TEST_TMP" || exit 1
		git init -q -b main
		git config user.email t@t.t
		git config user.name t
		git commit -q --allow-empty -m seed
		# A cycle-critical file for the entry-point rule tests. Exits 0 so
		# it can double as the (truthful) retest command itself.
		mkdir -p hooks
		printf '#!/bin/bash\nexit 0\n' >hooks/x.sh
		chmod +x hooks/x.sh
		# A non-critical citable file.
		echo "doc" >README.md
	) || {
		echo "FATAL: fixture init failed" >&2
		return 1
	}
}

# _reap_holder — kill and wait for the lock holder _hold_t1_lock started, if
# any. The holder loops until killed, so teardown reaps it too: a test that
# fails, or a readiness poll that expires, never leaves it running (CR on
# #2709).
_reap_holder() {
	[ -n "${HOLDER:-}" ] || return 0
	kill -9 "$HOLDER" 2>/dev/null || true
	wait "$HOLDER" 2>/dev/null || true
	HOLDER=""
}

teardown() {
	_reap_holder
	[ -n "${TEST_TMP:-}" ] && rm -rf "$TEST_TMP"
}

# p2r1: guarantee a `timeout` on PATH — real one if present, else a stub
# that sleeps out the duration and returns 124 (the deadline shape) so
# the refusal branches execute on every host instead of skipping.
_ensure_timeout_on_path() {
	command -v timeout >/dev/null 2>&1 && return 0
	mkdir -p "$TEST_TMP/tbin"
	printf '#!/bin/bash\nd="$1"; shift\n"$@" &\np=$!\nfor _ in $(seq 1 "$d"); do sleep 1; kill -0 "$p" 2>/dev/null || { wait "$p"; exit $?; }\ndone\nkill "$p" 2>/dev/null\nexit 124\n' >"$TEST_TMP/tbin/timeout"
	chmod +x "$TEST_TMP/tbin/timeout"
	export PATH="$TEST_TMP/tbin:$PATH"
}

# Shorthand: record a fix with overridable retest cmd/rc + cited files.
_record_fix() {
	local cmd="$1" rc="$2" cited="${3:-}"
	# (#2643) Differential symptom evidence is REQUIRED for cycle-critical
	# citations, and most of this file's fixtures cite hooks/x.sh. These
	# tests are about the critical-path RETEST rule, not about symptom
	# evidence, so the helper supplies the smallest TRUTHFUL differential
	# the fixture affords and each test gets on with its own subject.
	#
	# Truthful, not a stub: hooks/x.sh is written into the working tree and
	# never committed, so at HEAD it genuinely does not exist and the
	# baseline genuinely exits 127. --allow-absence-baseline is the explicit
	# claim that absence IS the baseline here — precisely the case that flag
	# exists for, rather than a way around the check.
	local sym=()
	case "$cited" in
	# One pattern: `*hooks/*.sh` already covers pre-commit-hooks/, and `*`
	# matches `/`, so the extra arms were the same pattern written three
	# times. Every fixture in this file that cites a cycle-critical path
	# cites hooks/x.sh.
	*hooks/*.sh)
		sym=(--symptom-cmd "bash hooks/x.sh" --symptom-baseline-rc 127
			--symptom-fixed-rc 0 --allow-absence-baseline)
		;;
	esac
	run "$SKILL" record-fix \
		--finding-id t1 \
		--finding-text "sample finding" \
		--fix-summary "sample fix" \
		--retest-cmd "$cmd" \
		--retest-rc "$rc" \
		--source phase1 --confidence 5 \
		${cited:+--cited-files "$cited"} \
		"${sym[@]+"${sym[@]}"}"
}

@test "truthful rc-0 evidence records and stamps retest_verified" {
	cd "$TEST_TMP" || return 1
	_record_fix "true" 0
	[ "$status" -eq 0 ]
	[[ $output == *"Recorded fix"* ]] || return 1
	local f
	f=$(ls .claude/.session-state/prove-yourself/*.json)
	[ "$(jq -r '.decision_data.retest_verified' "$f")" = "true" ]
	[ "$(jq -r '.decision_data.retest_actual_rc' "$f")" = "0" ]
}

@test "false rc claim is refused as EVIDENCE MISMATCH, no record written" {
	cd "$TEST_TMP" || return 1
	_record_fix "false" 0
	[ "$status" -eq 1 ]
	[[ $output == *"EVIDENCE MISMATCH"* ]] || return 1
	[[ $output == *"rc=1"* ]] || return 1
	# No state file may exist — a refused record must leave nothing behind.
	local n
	n=$(find .claude/.session-state/prove-yourself -name '*.json' 2>/dev/null | wc -l | tr -d ' ')
	[ "$n" = "0" ]
}

@test "claimed NONZERO rc is legitimate evidence when it matches" {
	cd "$TEST_TMP" || return 1
	_record_fix "bash -c 'exit 3'" 3
	[ "$status" -eq 0 ]
	[[ $output == *"Recorded fix"* ]]
}

@test "retest timeout refuses with the PROVE_RETEST_TIMEOUT hint" {
	# p2r1 CR: no skip — hosts without a real timeout binary get a stub
	# emulating the deadline shape so the refusal branch always executes.
	cd "$TEST_TMP" || return 1
	_ensure_timeout_on_path
	export PROVE_RETEST_TIMEOUT=1
	_record_fix "sleep 5" 0
	unset PROVE_RETEST_TIMEOUT
	[ "$status" -eq 1 ]
	[[ $output == *"deadline"* ]] || return 1
	[[ $output == *"PROVE_RETEST_TIMEOUT"* ]]
}

@test "claimed rc 124 cannot launder a deadline kill (p2r1)" {
	# The CR major: claim 124, supply a hanging command — the wrapper's
	# own kill used to produce a matching 124 that proved nothing. A
	# deadline-elapsed 124 now refuses regardless of the claim.
	cd "$TEST_TMP" || return 1
	_ensure_timeout_on_path
	export PROVE_RETEST_TIMEOUT=1
	_record_fix "sleep 5" 124
	unset PROVE_RETEST_TIMEOUT
	[ "$status" -eq 1 ]
	[[ $output == *"never valid evidence"* ]]
}

@test "a child's own FAST inner timeout (rc 124 before the deadline) is still valid evidence (p2r1)" {
	cd "$TEST_TMP" || return 1
	# rc 124 returned instantly — far below the 120s default deadline, so
	# it is the CHILD's own semantics, not our wrapper kill.
	_record_fix "bash -c 'exit 124'" 124
	[ "$status" -eq 0 ]
	[[ $output == *"Recorded fix"* ]]
}

@test "MENTIONING a critical path without invoking it is refused (p2r1)" {
	cd "$TEST_TMP" || return 1
	_record_fix "echo hooks/x.sh" 0 "hooks/x.sh"
	[ "$status" -eq 2 ]
	[[ $output == *"command position"* ]]
}

@test "a launcher chain (env bash <path>) satisfies command position (p2r1)" {
	cd "$TEST_TMP" || return 1
	_record_fix "env bash hooks/x.sh" 0 "hooks/x.sh"
	[ "$status" -eq 0 ]
	[[ $output == *"Recorded fix"* ]]
}

@test "cycle-critical cited file demands its path inside the retest command" {
	cd "$TEST_TMP" || return 1
	_record_fix "true" 0 "hooks/x.sh"
	[ "$status" -eq 2 ]
	[[ $output == *"cycle-critical"* ]] || return 1
	[[ $output == *"hooks/x.sh"* ]]
}

@test "cycle-critical citation passes when the command invokes the entry point" {
	cd "$TEST_TMP" || return 1
	_record_fix "bash hooks/x.sh" 0 "hooks/x.sh"
	[ "$status" -eq 0 ]
	[[ $output == *"Recorded fix"* ]]
}

@test "non-critical cited file is exempt from the entry-point rule" {
	cd "$TEST_TMP" || return 1
	_record_fix "true" 0 "README.md"
	[ "$status" -eq 0 ]
}

@test "audit refuses a fix record lacking the retest_verified stamp" {
	cd "$TEST_TMP" || return 1
	mkdir -p .claude/.session-state/prove-yourself
	# (#2665) Stamped with THIS branch: the gate validates the current
	# branch's records, and this one claims to be one.
	jq -n --arg br "$(git symbolic-ref --short HEAD)" \
		'{finding_id: "forged", kind: "fix", finding_text: "x", ts: "2020-01-01T00:00:00Z",
	        branch: $br, covers_count: 1, confidence: 5, source: "phase1", cited_files: [],
	        decision_data: {fix_summary: "s", retest_cmd: "true", retest_rc: 0}}' \
		>.claude/.session-state/prove-yourself/forged.json
	run "$SKILL" audit
	[ "$status" -eq 1 ]
	[[ $output == *"retest_verified"* ]]
}

# ---- #2665: the commit gate checks THIS branch's records only ------------
# The state dir outlives the cycles that wrote it. After a consumer bumped
# its pin, 330 records from finished PR cycles (written before
# retest_verified / retest_actual_rc existed) failed the newer schema and
# refused every commit.

# A record in the pre-#2562 shape: no retest_verified, no retest_actual_rc.
# $1 file stem, $2 extra top-level fields as a JSON object (optional).
_legacy_fix() {
	local extra="${2:-}"
	[ -n "$extra" ] || extra='{}'
	mkdir -p .claude/.session-state/prove-yourself
	jq -n --arg id "$1" --argjson extra "$extra" \
		'{finding_id: $id, kind: "fix", finding_text: "old", ts: "2026-05-10T00:00:00Z",
		  covers_count: 1, confidence: 8, source: "phase1", cited_files: [],
		  decision_data: {fix_summary: "s", retest_cmd: "true", retest_rc: 0}} + $extra' \
		>".claude/.session-state/prove-yourself/$1.json"
}

@test "#2665: a finished cycle's old-schema records do not block this branch's commit" {
	cd "$TEST_TMP" || return 1
	# Shapes copied from the consumer's archive: a fix record with no branch
	# and no sha (fix records were never stamped), a rejection stamped with
	# another branch, and a fix whose ledger row names a commit that is not
	# on this branch (a squash-merged branch's commit).
	_legacy_fix old-unstamped
	mkdir -p .claude/.session-state/prove-yourself
	jq -n '{finding_id: "old-rej", kind: "rejection", finding_text: "old", ts: "2026-06-08T00:00:00Z",
	        branch: "chore/v0.34.52/969-plugin-refresh", covers_count: 1, source: "phase1",
	        decision_data: {dogfood_cmd: "true", dogfood_output: "", reason: "r"}}' \
		>.claude/.session-state/prove-yourself/old-rej.json
	_legacy_fix old-ledgered
	local gone
	gone=$(git commit-tree -m gone "$(git rev-parse 'HEAD^{tree}')") || return 1
	mkdir -p .claude/audit
	jq -nc --arg s "$gone" '{kind:"fix", finding_id:"old-ledgered", covered_sha:$s,
	        evidence_path:".claude/.session-state/prove-yourself/old-ledgered.json"}' \
		>>.claude/audit/prove-yourself.jsonl
	# And one record of THIS branch, written by the current recorder.
	_record_fix "true" 0
	[ "$status" -eq 0 ] || return 1

	run "$SKILL" check-commit
	[ "$status" -eq 0 ] || {
		echo "check-commit refused this branch's commit over other cycles' records: $output"
		return 1
	}
	[[ $output == *"Fixes recorded:      1"* ]] || return 1
	[[ $output == *"Not this branch's:   3"* ]] || {
		echo "the skipped records were not reported: $output"
		return 1
	}
}

@test "#2665: THIS branch's old-schema record still blocks, attributed by stamp or ledger" {
	cd "$TEST_TMP" || return 1
	local br head
	br=$(git symbolic-ref --short HEAD)
	head=$(git rev-parse HEAD)
	# (a) branch-stamped
	_legacy_fix mine-stamped "$(jq -nc --arg b "$br" '{branch: $b}')"
	run "$SKILL" check-commit
	[ "$status" -eq 1 ] || {
		echo "a branch-stamped malformed record was not validated: $output"
		return 1
	}
	[[ $output == *"mine-stamped.json: fix record lacks .decision_data.retest_verified"* ]] || return 1
	rm -f .claude/.session-state/prove-yourself/mine-stamped.json
	# (b) unstamped, but the tracked ledger says it was recorded at HEAD:
	# the shape of every fix record an older recorder wrote mid-cycle.
	_legacy_fix mine-ledgered
	mkdir -p .claude/audit
	jq -nc --arg s "$head" '{kind:"fix", finding_id:"mine-ledgered", covered_sha:$s,
	        evidence_path:".claude/.session-state/prove-yourself/mine-ledgered.json"}' \
		>>.claude/audit/prove-yourself.jsonl
	run "$SKILL" check-commit
	[ "$status" -eq 1 ] || {
		echo "a ledger-attributed malformed record of this branch was not validated: $output"
		return 1
	}
	[[ $output == *"mine-ledgered.json: fix record lacks .decision_data.retest_verified"* ]]
}

@test "#2665: record-fix and record-rejection stamp branch and covered_sha" {
	cd "$TEST_TMP" || return 1
	local br head f
	br=$(git symbolic-ref --short HEAD)
	head=$(git rev-parse HEAD)
	_record_fix "true" 0
	[ "$status" -eq 0 ] || return 1
	f=$(ls .claude/.session-state/prove-yourself/*.json)
	[ "$(jq -r '.branch' "$f")" = "$br" ] || return 1
	[ "$(jq -r '.covered_sha' "$f")" = "$head" ] || return 1
	run "$SKILL" record-rejection --finding-id r1 --finding-text "a rejected finding" \
		--dogfood-cmd "true" --dogfood-output "ok" --dogfood-rc 0 \
		--external-authority "bash manual: true exits 0" --reason "not a bug" \
		--source phase1 --confidence 5
	[ "$status" -eq 0 ] || {
		echo "record-rejection failed: $output"
		return 1
	}
	f=$(ls .claude/.session-state/prove-yourself/r1-*.json)
	[ "$(jq -r '.branch' "$f")" = "$br" ] || return 1
	[ "$(jq -r '.covered_sha' "$f")" = "$head" ]
}

@test "#2665: a stale local main does not pull an already-merged PR's records into scope" {
	# The squash commit that landed on origin/main IS in `main..HEAD` while
	# local main is stale, but it precedes the merge-base with origin/main.
	# A record covering it belongs to the merged PR's cycle.
	mkdir -p "$TEST_TMP/rb"
	review_base_fixture "$TEST_TMP/rb" || return 1
	cd "$RB_REPO" || return 1
	_legacy_fix merged-pr "$(jq -nc --arg s "$RB_MB" '{covered_sha: $s}')"
	run "$SKILL" check-commit
	[ "$status" -eq 0 ] || {
		echo "a record of the already-merged PR was validated as this branch's: $output"
		return 1
	}
	[[ $output == *"Not this branch's:   1"* ]]
}

# ---- #2665: "could not tell" refuses ---------------------------------------
# Each fixture holds a VALID record of this branch. Were a scope failure read
# as "no records in scope", check-commit would validate an empty set and pass.

@test "#2665: an unreadable ledger refuses: audit rc 2, check-commit blocks" {
	cd "$TEST_TMP" || return 1
	_record_fix "true" 0
	[ "$status" -eq 0 ] || return 1
	# A directory where the tracked ledger should be: jq cannot read it.
	rm -f .claude/audit/prove-yourself.jsonl
	mkdir .claude/audit/prove-yourself.jsonl
	run "$SKILL" audit
	[ "$status" -eq 2 ] || {
		echo "audit: expected rc 2 (could not tell), got $status: $output"
		return 1
	}
	[[ $output == *"could not determine which prove-yourself records belong to this branch"* ]] || return 1
	# check-commit maps every audit failure to its BLOCK rc, 1.
	run "$SKILL" check-commit
	[ "$status" -eq 1 ] || {
		echo "check-commit did not refuse an unreadable ledger (rc $status): $output"
		return 1
	}
	[[ $output == *"could not determine which prove-yourself records belong to this branch"* ]]
}

@test "#2665/#2643: with no lib reachable, check-commit and record-fix refuse" {
	cd "$TEST_TMP" || return 1
	_record_fix "true" 0
	[ "$status" -eq 0 ] || return 1
	# A copy of the skill with no _lib/ beside it, run in a repo with none
	# either, so every place _resolve_lib looks comes up empty.
	local copy="$TEST_TMP/plug/skills/prove-yourself-audit/run.sh"
	mkdir -p "$(dirname "$copy")"
	cp "$SKILL" "$copy"
	chmod +x "$copy"
	run "$copy" check-commit
	[ "$status" -eq 1 ] || {
		echo "check-commit without the scope lib did not refuse (rc $status): $output"
		return 1
	}
	[[ $output == *"cannot read _lib/prove-yourself-scope.sh"* ]] || return 1
	run "$copy" record-fix --finding-id t2 --finding-text "another finding" \
		--fix-summary "s" --retest-cmd "true" --retest-rc 0 \
		--source phase1 --confidence 5
	[ "$status" -eq 2 ] || {
		echo "record-fix without the stage-findings lib did not refuse (rc $status): $output"
		return 1
	}
	[[ $output == *"cannot read _lib/stage-findings.sh"* ]]
}

@test "audit passes a record written by the current recorder" {
	cd "$TEST_TMP" || return 1
	_record_fix "true" 0
	[ "$status" -eq 0 ]
	run "$SKILL" audit
	[ "$status" -eq 0 ]
	[[ $output == *"Fixes recorded:      1"* ]]
}

@test "retest output tail is captured into the record" {
	cd "$TEST_TMP" || return 1
	_record_fix "echo tail-marker-xyz" 0
	[ "$status" -eq 0 ]
	local f
	f=$(ls .claude/.session-state/prove-yourself/*.json)
	[[ $(jq -r '.decision_data.retest_output_tail' "$f") == *"tail-marker-xyz"* ]]
}

@test "no-timeout-binary fallback still verifies match AND mismatch (p1r1, p2-ci-r1 deterministic)" {
	# p2-ci-r1 CR major: PATH surgery was host-dependent — on GNU hosts
	# timeout lives in /usr/bin, the hide failed, and the guard converted
	# that into a silent skip on exactly the hosts CI runs. The
	# PROVE_RETEST_NO_TIMEOUT seam forces the unbounded branch
	# deterministically on every host; the WARN proves WHICH branch ran.
	cd "$TEST_TMP" || return 1
	export PROVE_RETEST_NO_TIMEOUT=1
	_record_fix "true" 0
	[ "$status" -eq 0 ]
	[[ $output == *"deadline is UNENFORCED"* ]] || return 1
	[[ $output == *"Recorded fix"* ]] || return 1
	run "$SKILL" record-fix --finding-id tf2 --finding-text x2 --fix-summary y \
		--retest-cmd false --retest-rc 0 --source phase1 --confidence 5
	unset PROVE_RETEST_NO_TIMEOUT
	[ "$status" -eq 1 ]
	[[ $output == *"EVIDENCE MISMATCH"* ]]
}

@test "retest runs anchored at REPO_ROOT even when invoked from a subdir (p1r1)" {
	cd "$TEST_TMP" || return 1
	mkdir -p sub/deeper
	cd sub/deeper || return 1
	run "$SKILL" record-fix --finding-id cwd1 --finding-text x --fix-summary y \
		--retest-cmd "bash hooks/x.sh" --retest-rc 0 --cited-files "hooks/x.sh" \
		--source phase1 --confidence 5 \
		--symptom-cmd "bash hooks/x.sh" --symptom-baseline-rc 127 --symptom-fixed-rc 0 --allow-absence-baseline
	[ "$status" -eq 0 ]
	[[ $output == *"Recorded fix"* ]]
}

@test "a .claude/-prefixed citation still triggers the cycle-critical rule (p1r1)" {
	cd "$TEST_TMP" || return 1
	mkdir -p .claude/hooks
	printf '#!/bin/bash\nexit 0\n' >.claude/hooks/m.sh
	chmod +x .claude/hooks/m.sh
	run "$SKILL" record-fix --finding-id mir1 --finding-text x --fix-summary y \
		--retest-cmd "true" --retest-rc 0 --cited-files ".claude/hooks/m.sh" \
		--source phase1 --confidence 5
	[ "$status" -eq 2 ]
	[[ $output == *"cycle-critical"* ]] || return 1
	# And the SSOT-relative spelling of the entry point satisfies it.
	run "$SKILL" record-fix --finding-id mir2 --finding-text x2 --fix-summary y \
		--retest-cmd "bash .claude/hooks/m.sh" --retest-rc 0 --cited-files ".claude/hooks/m.sh" \
		--source phase1 --confidence 5 \
		--symptom-cmd "bash .claude/hooks/m.sh" --symptom-baseline-rc 127 --symptom-fixed-rc 0 --allow-absence-baseline
	[ "$status" -eq 0 ]
}

@test "non-integer PROVE_RETEST_TIMEOUT warns and falls back to 120 (p1r1)" {
	cd "$TEST_TMP" || return 1
	export PROVE_RETEST_TIMEOUT=abc
	_record_fix "true" 0
	unset PROVE_RETEST_TIMEOUT
	[ "$status" -eq 0 ]
	[[ $output == *"not a positive integer"* ]] || return 1
	[[ $output == *"Recorded fix"* ]]
}

@test "rc-swallowing operator after the entry point is refused (p2-ci-r2/r4)" {
	# The backup reviewer's laundering, round 1: hooks/x.sh || true always
	# reports 0 regardless of the entry point's real exit status. The `;`
	# and `||` shapes now refuse at the single-pipeline rule; the trailing
	# single-pipe shape refuses at the after-path check. Each refusal
	# asserts its SPECIFIC message.
	cd "$TEST_TMP" || return 1
	_record_fix "bash hooks/x.sh || true" 0 "hooks/x.sh"
	[ "$status" -eq 2 ]
	[[ $output == *"SINGLE PIPELINE"* ]] || return 1
	_record_fix "bash hooks/x.sh; true" 0 "hooks/x.sh"
	[ "$status" -eq 2 ]
	[[ $output == *"SINGLE PIPELINE"* ]] || return 1
	_record_fix "bash hooks/x.sh | cat" 0 "hooks/x.sh"
	[ "$status" -eq 2 ]
	[[ $output == *"rc-swallowing"* ]]
}

@test "short-circuit BEFORE the entry point cannot skip its execution (p2-ci-r4)" {
	# The backup reviewer's round 2: `true || bash hooks/x.sh` NEVER runs
	# the entry point (shell short-circuit) yet reports true's rc 0 —
	# verified evidence for a hook that never executed. Mirror: `false &&`
	# launders a claimed nonzero.
	cd "$TEST_TMP" || return 1
	_record_fix "true || bash hooks/x.sh" 0 "hooks/x.sh"
	[ "$status" -eq 2 ]
	[[ $output == *"SINGLE PIPELINE"* ]] || return 1
	_record_fix "false && bash hooks/x.sh" 1 "hooks/x.sh"
	[ "$status" -eq 2 ]
	[[ $output == *"SINGLE PIPELINE"* ]]
}

@test "operators FEEDING the entry point stay legal; redirect digraphs are not operators (p2-ci-r2)" {
	cd "$TEST_TMP" || return 1
	_record_fix "printf x | bash hooks/x.sh" 0 "hooks/x.sh"
	[ "$status" -eq 0 ]
	[[ $output == *"Recorded fix"* ]] || return 1
	run "$SKILL" record-fix --finding-id rd1 --finding-text xr --fix-summary y \
		--retest-cmd "bash hooks/x.sh >/dev/null 2>&1" --retest-rc 0 \
		--cited-files "hooks/x.sh" --source phase1 --confidence 5 \
		--symptom-cmd "bash hooks/x.sh" --symptom-baseline-rc 127 --symptom-fixed-rc 0 --allow-absence-baseline
	[ "$status" -eq 0 ]
	[[ $output == *"Recorded fix"* ]]
}

@test "a ./-prefixed citation still triggers the cycle-critical rule (p2-cap)" {
	cd "$TEST_TMP" || return 1
	_record_fix "true" 0 "./hooks/x.sh"
	[ "$status" -eq 2 ]
	[[ $output == *"cycle-critical"* ]] || return 1
	_record_fix "bash ./hooks/x.sh" 0 "./hooks/x.sh"
	[ "$status" -eq 0 ]
	[[ $output == *"Recorded fix"* ]]
}

@test "COMBINED ./.claude/ prefixes still trigger the rule (p2-ci-r3)" {
	cd "$TEST_TMP" || return 1
	mkdir -p .claude/hooks
	printf '#!/bin/bash\nexit 0\n' >.claude/hooks/c.sh
	chmod +x .claude/hooks/c.sh
	_record_fix "true" 0 "./.claude/hooks/c.sh"
	[ "$status" -eq 2 ]
	[[ $output == *"cycle-critical"* ]]
}

@test "a lexical ..-segment citation still triggers the rule (p2-cap)" {
	cd "$TEST_TMP" || return 1
	_record_fix "true" 0 "hooks/../hooks/x.sh"
	[ "$status" -eq 2 ]
	[[ $output == *"cycle-critical"* ]]
}

@test "no timeout binary WITHOUT the explicit seam refuses fail-closed (p2-cap, p2-ci-r3 deterministic)" {
	# p2-ci-r3 CR: nb-ONLY PATH — /usr/bin:/bin exposed GNU timeout and
	# the old skip guard neutered the only fail-closed coverage there.
	# Every tool the skill needs is symlinked in, timeout deliberately
	# NOT, so the refusal branch runs on every host. No skip.
	cd "$TEST_TMP" || return 1
	mkdir -p nb
	for t in jq git bash sh grep sed tail head date mktemp shasum ls find mkdir rm cat sort tr uniq cut dirname basename wc env; do
		p=$(command -v "$t" 2>/dev/null) && ln -sf "$p" "nb/$t"
	done
	run env PATH="$TEST_TMP/nb" bash -c "cd '$TEST_TMP' && '$SKILL' record-fix --finding-id nt1 --finding-text x --fix-summary y --retest-cmd true --retest-rc 0 --source phase1 --confidence 5"
	[ "$status" -eq 1 ]
	[[ $output == *"refusing to run retest evidence UNBOUNDED"* ]] || return 1
	[[ $output == *"PROVE_RETEST_NO_TIMEOUT"* ]]
}

# $1 = --reason text. Everything else is a valid minimal rejection.
_record_rejection_reason() {
	run env HOME="$TEST_TMP" bash -c "cd '$TEST_TMP' && '$SKILL' record-rejection \
		--finding-id ap1 --finding-text 'sample finding' \
		--dogfood-cmd 'true' --dogfood-output 'ok' --dogfood-rc 0 \
		--external-authority 'GNU coreutils manual, timeout(1)' \
		--reason \"\$1\" --source cr --severity minor" _ "$1"
}

@test "anti-pattern match is WORD-BOUNDED, not bare substring (p2r1)" {
	# The guard's remedy line is "APPLY the fix instead of rejecting", so a
	# false positive actively pushes the reviewer toward making a change they
	# had correctly judged wrong. Found live: "od shows" fired inside
	# "dogfood shows", blocking a rejection whose evidence was a docs quote.
	cd "$TEST_TMP" || return 1
	_record_rejection_reason "The dogfood shows zero matches, so the suggestion would loosen the config."
	[ "$status" -eq 0 ] || {
		echo "word-bounded guard still blocked a legitimate reason: $output"
		return 1
	}
	[[ $output != *"anti-pattern"* ]]
}

@test "the real self-citation anti-patterns still BLOCK (not over-corrected) (p2r1)" {
	cd "$TEST_TMP" || return 1
	# Standalone, mid-sentence, and sentence-initial — every position a
	# boundary check has to get right.
	# The last two END at the field boundary: with text after every case, a
	# regression that rejected a match on an EMPTY `$after` would go unseen.
	for r in "od shows the bytes are fine" \
		"I checked and od shows nothing" \
		"memory says this was already settled" \
		"i remember rejecting this one before" \
		"od shows" \
		"I already checked and od shows"; do
		_record_rejection_reason "$r"
		# rc 2 is this skill's validation-refusal status (not 1).
		[ "$status" -eq 2 ] || {
			echo "anti-pattern NOT blocked (rc $status): $r"
			return 1
		}
		[[ $output == *"anti-pattern"* ]] || return 1
	done
}

# ---- (#2652) pre-fix baseline pairing -------------------------------------

# A retest surface whose rc the "fix" flips: fails WITH OUTPUT until
# `fixed` exists (the marker lets tests assert the output_tail actually
# round-trips into the evidence — phase1 test-analysis).
_write_flip_check() {
	printf '#!/bin/bash\nif [ -f fixed ]; then exit 0; fi\necho "FLIPCHECK-FAILING-MARKER"\nexit 1\n' >check.sh
}

# The canonical capture: flip check + baseline for id t1 (matches
# _record_fix's hardcoded --finding-id t1).
_baseline_t1() {
	_write_flip_check
	run "$SKILL" record-baseline --finding-id t1 --retest-cmd "bash check.sh"
	[ "$status" -eq 0 ]
}

@test "record-baseline refuses a passing command - no symptom demonstrated" {
	cd "$TEST_TMP" || return 1
	run "$SKILL" record-baseline --finding-id b1 --retest-cmd "true"
	[ "$status" -eq 1 ] || return 1
	[[ $output == *'baseline run PASSED'* ]] || return 1
	[ ! -f .claude/.session-state/prove-yourself-baselines/b1.json ]
}

@test "record-baseline captures a failing run keyed by finding-id" {
	cd "$TEST_TMP" || return 1
	_write_flip_check
	run "$SKILL" record-baseline --finding-id b2 --retest-cmd "bash check.sh" --note "sample"
	[ "$status" -eq 0 ] || return 1
	[[ $output == *'Captured pre-fix baseline'* ]] || return 1
	local f=.claude/.session-state/prove-yourself-baselines/b2.json
	[ -f "$f" ] || return 1
	[ "$(jq -r '.baseline_rc' "$f")" = "1" ] || return 1
	[ "$(jq -r '.retest_cmd' "$f")" = "bash check.sh" ] || return 1
	# The failure's own output is captured, not dropped (phase1).
	[[ $(jq -r '.output_tail' "$f") == *'FLIPCHECK-FAILING-MARKER'* ]] || return 1
	# The tracked ledger corroborates the capture (phase1 security).
	grep -q '"kind":"baseline"' .claude/audit/prove-yourself.jsonl
}

@test "record-baseline refuses path-shaped finding-ids" {
	cd "$TEST_TMP" || return 1
	run "$SKILL" record-baseline --finding-id "../evil" --retest-cmd "false"
	[ "$status" -eq 2 ] || return 1
	[[ $output == *'contain no'* ]] || return 1
	run "$SKILL" record-baseline --finding-id ".." --retest-cmd "false"
	[ "$status" -eq 2 ] || return 1
	[[ $output == *'contain no'* ]]
}

@test "record-baseline refuses missing key and missing command" {
	cd "$TEST_TMP" || return 1
	run "$SKILL" record-baseline --retest-cmd "false"
	[ "$status" -eq 2 ] || return 1
	[[ $output == *'--finding-id or --finding-text is required'* ]] || return 1
	run "$SKILL" record-baseline --finding-id b3
	[ "$status" -eq 2 ] || return 1
	[[ $output == *'--retest-cmd is required'* ]]
}

@test "record-baseline refuses rc 127 absence unless explicitly allowed" {
	cd "$TEST_TMP" || return 1
	run "$SKILL" record-baseline --finding-id b4 --retest-cmd "definitely-not-a-command-xyz"
	[ "$status" -eq 1 ] || return 1
	[[ $output == *'ABSENCE'* ]] || return 1
	[ ! -f .claude/.session-state/prove-yourself-baselines/b4.json ] || return 1
	run "$SKILL" record-baseline --finding-id b4 --retest-cmd "definitely-not-a-command-xyz" --allow-absence-baseline
	[ "$status" -eq 0 ] || return 1
	[ "$(jq -r '.baseline_rc' .claude/.session-state/prove-yourself-baselines/b4.json)" = "127" ]
}

@test "record-fix still accepts a path-shaped finding-id (no baseline possible)" {
	# CR-in-CI r1 major: record-baseline refuses slash ids, so record-fix
	# must treat them as "no pairing" — not hard-refuse ids that
	# _state_file_for_finding has always slugified legally.
	cd "$TEST_TMP" || return 1
	run "$SKILL" record-fix --finding-id "feat/x" --finding-text "slash id" \
		--fix-summary "s" --retest-cmd "true" --retest-rc 0 \
		--source phase1 --confidence 5
	[ "$status" -eq 0 ] || return 1
	[[ $output == *'Recorded fix'* ]]
}

@test "record-baseline answers --help like its siblings" {
	cd "$TEST_TMP" || return 1
	run "$SKILL" record-baseline --help
	[ "$status" -eq 0 ] || return 1
	[[ $output == *'record-baseline'* ]]
}

@test "record-baseline's own deadline kill is refused as evidence" {
	cd "$TEST_TMP" || return 1
	_ensure_timeout_on_path
	run env PROVE_RETEST_TIMEOUT=1 "$SKILL" record-baseline --finding-id b5 --retest-cmd "sleep 5"
	[ "$status" -eq 1 ] || return 1
	[[ $output == *'hit the PROVE_RETEST_TIMEOUT deadline'* ]] || return 1
	[ ! -f .claude/.session-state/prove-yourself-baselines/b5.json ]
}

@test "record-fix with a baseline refuses a DIFFERENT retest command" {
	cd "$TEST_TMP" || return 1
	_baseline_t1 || return 1
	_record_fix "true" 0
	[ "$status" -eq 2 ] || return 1
	[[ $output == *'BASELINE MISMATCH'* ]]
}

@test "record-fix with a baseline refuses a nonzero claimed retest rc" {
	cd "$TEST_TMP" || return 1
	_baseline_t1 || return 1
	_record_fix "bash check.sh" 1
	[ "$status" -eq 2 ] || return 1
	[[ $output == *'must PASS'* ]]
}

@test "record-fix with a baseline refuses when the post-fix retest still fails" {
	cd "$TEST_TMP" || return 1
	_baseline_t1 || return 1
	# No `fixed` marker: the retest still fails, so claiming 0 must be an
	# EVIDENCE MISMATCH from the existing re-execution machinery.
	_record_fix "bash check.sh" 0
	[ "$status" -eq 1 ] || return 1
	[[ $output == *'EVIDENCE MISMATCH'* ]]
}

@test "paired baseline plus fix stamps both halves and consumes the baseline" {
	cd "$TEST_TMP" || return 1
	_baseline_t1 || return 1
	touch fixed
	_record_fix "bash check.sh" 0
	[ "$status" -eq 0 ] || return 1
	[[ $output == *'before/after pair CONFIRMED'* ]] || return 1
	local f
	f=$(ls .claude/.session-state/prove-yourself/*.json)
	[ "$(jq -r '.decision_data.baseline_verified' "$f")" = "true" ] || return 1
	[ "$(jq -r '.decision_data.baseline_rc' "$f")" = "1" ] || return 1
	[ "$(jq -r '.decision_data.retest_actual_rc' "$f")" = "0" ] || return 1
	# Provenance stamped with real content, not nulls (phase0.5), the
	# failure output included (phase1 test-analysis).
	[ "$(jq -r '.decision_data.baseline_ts' "$f")" != "null" ] || return 1
	[ "$(jq -r '.decision_data.baseline_sha' "$f")" != "null" ] || return 1
	[[ $(jq -r '.decision_data.baseline_output_tail' "$f") == *'FLIPCHECK-FAILING-MARKER'* ]] || return 1
	# Consumed on stamp (phase1 lifecycle): the file must be gone.
	[ ! -f .claude/.session-state/prove-yourself-baselines/t1.json ]
}

@test "a finding-id containing a double quote still pairs (jq-escaped in ledger)" {
	# CR-in-CI r3: a raw grep -F prefilter missed jq-escaped ids and
	# rejected valid baselines as uncorroborated.
	cd "$TEST_TMP" || return 1
	_write_flip_check
	run "$SKILL" record-baseline --finding-id 'quo"te' --retest-cmd "bash check.sh"
	[ "$status" -eq 0 ] || return 1
	touch fixed
	run "$SKILL" record-fix --finding-id 'quo"te' --finding-text "q" \
		--fix-summary "s" --retest-cmd "bash check.sh" --retest-rc 0 \
		--source phase1 --confidence 5
	[ "$status" -eq 0 ] || return 1
	[[ $output == *'before/after pair CONFIRMED'* ]]
}

@test "default finding-text derivation pairs capture and fix without an explicit id" {
	cd "$TEST_TMP" || return 1
	_write_flip_check
	run "$SKILL" record-baseline --finding-text "derived key finding" --retest-cmd "bash check.sh"
	[ "$status" -eq 0 ] || return 1
	touch fixed
	run "$SKILL" record-fix --finding-text "derived key finding" \
		--fix-summary "s" --retest-cmd "bash check.sh" --retest-rc 0 \
		--source phase1 --confidence 5
	[ "$status" -eq 0 ] || return 1
	[[ $output == *'before/after pair CONFIRMED'* ]]
}

@test "record-fix refuses a MALFORMED baseline file instead of pairing garbage" {
	cd "$TEST_TMP" || return 1
	_write_flip_check
	mkdir -p .claude/.session-state/prove-yourself-baselines || return 1
	echo "not json" >.claude/.session-state/prove-yourself-baselines/t1.json
	touch fixed
	_record_fix "bash check.sh" 0
	[ "$status" -eq 2 ] || return 1
	[[ $output == *'malformed'* ]]
}

@test "cmd-tampered baseline with an honest ledger row is refused (full-pair binding)" {
	# Backup review on 11b7e56: an rc-only corroboration let an honest
	# throwaway capture (rc 1) unlock a hand-edited retest_cmd. The
	# ledger row must match the FULL pair.
	cd "$TEST_TMP" || return 1
	_baseline_t1 || return 1
	local f=.claude/.session-state/prove-yourself-baselines/t1.json
	jq '.retest_cmd = "true"' "$f" >"$f.tmp" || return 1
	mv "$f.tmp" "$f" || return 1
	run "$SKILL" record-fix --finding-id t1 --finding-text "sample finding" \
		--fix-summary "s" --retest-cmd "true" --retest-rc 0 \
		--source phase1 --confidence 5
	[ "$status" -eq 2 ] || return 1
	[[ $output == *'no corroborating baseline row'* ]]
}

@test "hand-forged baseline file without a ledger row is refused" {
	# phase1 security: the session-state file alone is forgeable; the
	# tracked ledger must corroborate the capture.
	cd "$TEST_TMP" || return 1
	_write_flip_check
	mkdir -p .claude/.session-state/prove-yourself-baselines || return 1
	jq -n --arg sha "$(git rev-parse HEAD)" \
		'{finding_id: "t1", ts: "2026-01-01T00:00:00Z", sha: $sha,
		  retest_cmd: "bash check.sh", baseline_rc: 1,
		  output_tail: "forged", note: null}' \
		>.claude/.session-state/prove-yourself-baselines/t1.json || return 1
	touch fixed
	_record_fix "bash check.sh" 0
	[ "$status" -eq 2 ] || return 1
	[[ $output == *'no corroborating baseline row'* ]]
}

@test "baseline captured on another line of history is refused (ancestry)" {
	cd "$TEST_TMP" || return 1
	_baseline_t1 || return 1
	# Tamper the capture sha to a commit that is not an ancestor of HEAD.
	local f=.claude/.session-state/prove-yourself-baselines/t1.json
	jq '.sha = "0123456789012345678901234567890123456789"' "$f" >"$f.tmp" || return 1
	mv "$f.tmp" "$f" || return 1
	touch fixed
	_record_fix "bash check.sh" 0
	[ "$status" -eq 2 ] || return 1
	[[ $output == *'not an ancestor of HEAD'* ]]
}

@test "corrupt non-integer baseline_rc is refused as malformed" {
	cd "$TEST_TMP" || return 1
	_baseline_t1 || return 1
	local f=.claude/.session-state/prove-yourself-baselines/t1.json
	jq '.baseline_rc = "abc"' "$f" >"$f.tmp" || return 1
	mv "$f.tmp" "$f" || return 1
	touch fixed
	_record_fix "bash check.sh" 0
	[ "$status" -eq 2 ] || return 1
	[[ $output == *'not a 1-255 integer'* ]]
}

@test "reset clears un-consumed baselines alongside the record store" {
	cd "$TEST_TMP" || return 1
	_baseline_t1 || return 1
	[ -f .claude/.session-state/prove-yourself-baselines/t1.json ] || return 1
	run "$SKILL" reset
	[ "$status" -eq 0 ] || return 1
	[ ! -f .claude/.session-state/prove-yourself-baselines/t1.json ]
}

@test "record-fix WITHOUT a baseline is unchanged and stamps baseline_verified false" {
	cd "$TEST_TMP" || return 1
	_record_fix "true" 0
	[ "$status" -eq 0 ] || return 1
	local f
	f=$(ls .claude/.session-state/prove-yourself/*.json)
	[ "$(jq -r '.decision_data.baseline_verified' "$f")" = "false" ]
}

# ---- (#2656) one record-fix at a time per finding-id ------------------------

# The lock file record-fix takes for finding-id t1: keyed like its state file.
_t1_lockfile() {
	local h
	if command -v sha256sum >/dev/null 2>&1; then
		h=$(printf '%s' t1 | sha256sum | cut -c1-16)
	else
		h=$(printf '%s' t1 | shasum -a 256 | cut -c1-16)
	fi
	printf '%s\n' "$TEST_TMP/.claude/.session-state/prove-yourself/.t1-$h.lock"
}

# Holds t1's lock from a background process, the way a record-fix inside its
# write window does, until the test kills it. Sets HOLDER.
_hold_t1_lock() {
	local lib lockfile
	lib="${BATS_TEST_DIRNAME}/../../../_lib/fd-lock.sh"
	lockfile=$(_t1_lockfile)
	mkdir -p "$(dirname "$lockfile")" || return 1
	rm -f "$TEST_TMP/holding"
	bash -c '. "$1"; fd_lock "$2" 5 || exit 9; : >"$3"; while :; do sleep 1; done' _ "$lib" "$lockfile" "$TEST_TMP/holding" &
	HOLDER=$!
	local _
	for _ in $(seq 1 50); do
		[ -f "$TEST_TMP/holding" ] && return 0
		sleep 0.1
	done
	echo "the holder never took the lock"
	_reap_holder
	return 1
}

@test "#2709: a lock holder left running is reaped" {
	# Its output is closed, so even a holder never reaped cannot hold the
	# test run open; it ends by itself in 30 seconds.
	sleep 30 >/dev/null 2>&1 3>&- &
	HOLDER=$!
	local pid=$HOLDER
	_reap_holder || return 1
	[ -z "$HOLDER" ] || return 1
	if kill -0 "$pid" 2>/dev/null; then
		echo "the holder $pid is still running"
		return 1
	fi
	# With no holder it is a no-op.
	run _reap_holder
	[ "$status" -eq 0 ] || return 1
}

@test "#2709: a record-fix whose lock holder is STOPPED times out instead of entering" {
	# CodeRabbit's case: a holder that is paused is still the holder. A
	# lock judged by pid or age could be taken from it; the kernel's cannot.
	cd "$TEST_TMP" || return 1
	_hold_t1_lock || return 1
	kill -STOP "$HOLDER"
	export PROVE_LOCK_TIMEOUT=2
	_record_fix "true" 0
	kill -9 "$HOLDER" 2>/dev/null || true
	[ "$status" -ne 0 ] || {
		echo "record-fix entered while the stopped holder had the lock: $output"
		return 1
	}
	case "$output" in
	*"could not lock finding-id t1 within 2s"*) ;;
	*)
		echo "the refusal does not say why: $output"
		return 1
		;;
	esac
	# Refused before the write window: no record, and the lock is a plain
	# file the kernel locks, not a directory anyone could remove.
	[ -z "$(ls .claude/.session-state/prove-yourself/*.json 2>/dev/null)" ] || {
		echo "a record was written while another caller held the lock"
		return 1
	}
	[ -f "$(_t1_lockfile)" ] || return 1
}

@test "#2709: a holder killed with SIGKILL frees the lock at once" {
	cd "$TEST_TMP" || return 1
	_hold_t1_lock || return 1
	kill -9 "$HOLDER"
	wait "$HOLDER" 2>/dev/null || true
	export PROVE_LOCK_TIMEOUT=2
	_record_fix "true" 0
	[ "$status" -eq 0 ] || {
		echo "the killed holder's lock outlived it: $output"
		return 1
	}
	case "$output" in
	*"Recorded fix: t1"*) ;;
	*)
		echo "record-fix did not record after the holder died: $output"
		return 1
		;;
	esac
	[ -s .claude/audit/prove-yourself.jsonl ] || return 1
	[ "$(jq -c 'select(.kind == "fix" and .finding_id == "t1")' .claude/audit/prove-yourself.jsonl | wc -l | tr -d ' ')" -eq 1 ] || {
		echo "the ledger does not hold exactly one fix row for t1"
		return 1
	}
	[ -f "$(_t1_lockfile)" ] || return 1
}

@test "#2677: concurrent record-fix calls on one finding-id consume its baseline exactly once" {
	cd "$TEST_TMP" || return 1
	_ensure_timeout_on_path
	# A barrier in the fixed retest: each caller has read the baseline before
	# its retest starts, and no retest finishes until all four have started,
	# so every caller reads the baseline before any of them reaches the
	# write — on unlocked code each one paired. A sleep could let a late
	# caller start after the consumption (CR on #2709). Bounded: after 30s
	# the retest passes anyway and leaves a marker the test reports.
	printf '%s\n' '#!/bin/bash' 'if [ -f fixed ]; then' \
		'	mkdir -p ready && : >"ready/$$"' \
		'	for _ in $(seq 1 300); do' \
		'		[ "$(ls ready | wc -l | tr -d " ")" -ge 4 ] && exit 0' \
		'		sleep 0.1' \
		'	done' \
		'	: >barrier-timeout' \
		'	exit 0' \
		'fi' 'echo "FLIPCHECK-FAILING-MARKER"' 'exit 1' >check.sh
	run "$SKILL" record-baseline --finding-id t1 --retest-cmd "bash check.sh"
	[ "$status" -eq 0 ] || {
		echo "baseline capture failed: $output"
		return 1
	}
	touch fixed
	local i n=4 paired=0 unpaired=0 refused=0 failed=0
	for i in $(seq 1 "$n"); do
		(
			rc=0
			"$SKILL" record-fix --finding-id t1 --finding-text "sample finding" \
				--fix-summary "sample fix" --retest-cmd "bash check.sh" --retest-rc 0 \
				--source phase1 --confidence 5 >"$TEST_TMP/rf.$i.out" 2>&1 || rc=$?
			printf '%s\n' "$rc" >"$TEST_TMP/rf.$i.rc"
		) &
	done
	wait
	for i in $(seq 1 "$n"); do
		if [ "$(cat "$TEST_TMP/rf.$i.rc")" != "0" ]; then
			# A lock-contention refusal is not a lost record: count apart.
			if grep -q 'could not lock finding-id' "$TEST_TMP/rf.$i.out"; then
				refused=$((refused + 1))
			else
				failed=$((failed + 1))
			fi
			continue
		fi
		if grep -q 'before/after pair CONFIRMED' "$TEST_TMP/rf.$i.out"; then
			paired=$((paired + 1))
		elif grep -q 'consumed by a concurrent record-fix' "$TEST_TMP/rf.$i.out"; then
			unpaired=$((unpaired + 1))
		fi
	done
	[ ! -e barrier-timeout ] || {
		echo "the barrier timed out: fewer than $n callers reached the retest within 30s"
		return 1
	}
	[ "$failed" -eq 0 ] && [ "$refused" -eq 0 ] || {
		echo "calls failed ($failed) or were refused for contention ($refused):"
		cat "$TEST_TMP"/rf.*.out
		return 1
	}
	[ "$paired" -eq 1 ] || {
		echo "the one baseline paired $paired times across $n concurrent calls"
		cat "$TEST_TMP"/rf.*.out
		return 1
	}
	[ "$unpaired" -eq $((n - 1)) ] || {
		echo "expected $((n - 1)) calls to record without the pair, saw $unpaired"
		return 1
	}
	# Every call's record reached the ledger, and the stores still parse.
	[ "$(jq -c 'select(.kind == "fix" and .finding_id == "t1")' .claude/audit/prove-yourself.jsonl | wc -l | tr -d ' ')" -eq "$n" ] || {
		echo "the ledger lost a record: $(cat .claude/audit/prove-yourself.jsonl)"
		return 1
	}
	jq -e . .claude/.session-state/prove-yourself/*.json >/dev/null || return 1
	[ ! -f .claude/.session-state/prove-yourself-baselines/t1.json ] || {
		echo "the baseline was not consumed"
		return 1
	}
	# The lock file stays (it only carries the lock); the lock must be free.
	run bash -c '. "$1"; fd_lock "$2" 1' _ "${BATS_TEST_DIRNAME}/../../../_lib/fd-lock.sh" "$(_t1_lockfile)"
	[ "$status" -eq 0 ] || {
		echo "the lock was still held after every caller finished: $output"
		return 1
	}
}
