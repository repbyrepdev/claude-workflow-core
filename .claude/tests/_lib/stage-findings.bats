#!/usr/bin/env bats
# covers: _lib/stage-findings.sh
#
# (#2643) The guard for a real, expensive mistake — and, on its first
# attempt, a demonstration of the same mistake.
#
# 42 phase0.5 findings across three shas were recorded as `--source issue`.
# The work was done and committed; the label was wrong. The graduation gate
# counts only `source == "phase0.5"`, so it reported 0/17, 0/13, 0/12, and
# because `covered_sha` was stamped from HEAD the records could not be
# corrected. The only exits were a bypass or re-running three rounds.
#
# THE FIRST VERSION OF THESE TESTS PINNED SCHEMAS THAT DO NOT EXIST. They
# fed `{"finding_id":"a"}` rows to the phase1 arm and full shas to the cr
# arm, both of which the real writers never produce — so the suite was green
# over a guard that returned 0 for every sha on two of three stages. A test
# that invents its own fixture format validates the invention, not the code.
#
# Every fixture below is now copied from a REAL row emitted by the real
# writer, with the writer named. That is the only thing that makes these
# tests worth anything.

setup() {
	REPO_ROOT=$(cd "${BATS_TEST_DIRNAME}/../../.." && pwd)
	LIB="$REPO_ROOT/_lib/stage-findings.sh"
	# FAIL, do not skip — a missing subject must not read as a pass.
	[ -r "$LIB" ] || {
		echo "FATAL: subject under test missing at $LIB" >&2
		return 1
	}
	WORK=$(mktemp -d -t stage-findings.XXXXXX) || return 1
	mkdir -p "$WORK/.claude/logs" "$WORK/.claude/review-log"
}

teardown() {
	case "${WORK:-}" in
	*/stage-findings.*) rm -rf "$WORK" ;;
	esac
	return 0
}

_load() {
	# shellcheck source=/dev/null
	. "$LIB"
}

# ---- phase0.5: the terminal aggregate is the authority --------------------
# Writer: _lib/phase05-dedupe.sh. Per-agent rows are written BEFORE emission;
# only {agent:"<all>", status:"emitted"} is trustworthy. Summing or maxing the
# per-agent rows is measured wrong by up to 4x, in both directions —
# scripts/ship-pr-cycle.sh::_phase05_findings_for_sha documents the numbers.

@test "phase0.5 reads the terminal aggregate, not the per-agent rows" {
	_load
	{
		printf '{"sha":"aaaa111","agent":"copilot","findings":9,"status":"parsed"}\n'
		printf '{"sha":"aaaa111","agent":"other","findings":14,"status":"parsed"}\n'
		printf '{"sha":"aaaa111","agent":"<all>","findings":12,"status":"emitted"}\n'
	} >"$WORK/.claude/logs/phase0.5-run.jsonl"
	run _stage_findings_count "$WORK" phase0.5 aaaa111
	[ "$status" -eq 0 ]
	[ "$output" = "12" ] || {
		echo "expected the aggregate's 12, got '$output' — a per-agent row was used"
		return 1
	}
}

@test "phase0.5 rows with NO terminal aggregate are 'unknown', never zero" {
	# A crashed emit leaves per-agent rows and no aggregate. Reporting 0
	# there would mark the sha covered and shrink the graduation bar.
	_load
	printf '{"sha":"bbbb222","agent":"copilot","findings":9,"status":"parsed"}\n' \
		>"$WORK/.claude/logs/phase0.5-run.jsonl"
	run _stage_findings_count "$WORK" phase0.5 bbbb222
	[ "$output" = "unknown" ] || {
		echo "a crashed emit reported '$output' instead of unknown"
		return 1
	}
	[ "$status" -eq 2 ]
}

@test "phase0.5 takes the NEWEST aggregate when the prefilter re-ran" {
	_load
	{
		printf '{"sha":"cccc333","agent":"<all>","findings":17,"status":"emitted"}\n'
		printf '{"sha":"cccc333","agent":"<all>","findings":4,"status":"emitted"}\n'
	} >"$WORK/.claude/logs/phase0.5-run.jsonl"
	run _stage_findings_count "$WORK" phase0.5 cccc333
	[ "$output" = "4" ] || {
		echo "expected the newest aggregate (4), got '$output'"
		return 1
	}
}

@test "phase0.5 with no rows for the sha is a real zero" {
	_load
	printf '{"sha":"aaaa111","agent":"<all>","findings":12,"status":"emitted"}\n' \
		>"$WORK/.claude/logs/phase0.5-run.jsonl"
	run _stage_findings_count "$WORK" phase0.5 zzzz999
	[ "$status" -eq 0 ]
	[ "$output" = "0" ]
}

# ---- phase0.5: a run-level skip is a terminal that found nothing (#2665) ---
# Writers: the size guard / no-agents / absent-CLI exits of
# hooks/phase0.5-{copilot,codex,gemini}-prefilter.sh and
# _lib/phase05-auth-summary.sh's no-reviewable-agents backfill. Each writes
# ONE {agent:"<all>", findings:0, status:"skipped-*"} row and NO emitted
# aggregate. The authority (ship-pr-cycle.sh::_phase05_findings_for_sha)
# reads a sha whose rows are all skips as 0; this arm read it as `unknown`,
# so record-fix refused every record on a sha whose diff was too large for
# the prefilter (#2665: a diff of re-encrypted secret files routinely was).

@test "phase0.5: a sha whose only row is the run-level skip is a definitive 0 (#2665)" {
	_load
	# Copied from the codex prefilter's PHASE05_DIFF_MAX_BYTES guard.
	printf '{"ts":"2026-12-13T20:00:00Z","sha":"dddd444","phase":"0.5","cli":"codex","agent":"<all>","findings":0,"status":"skipped-diff-too-large","diff_bytes":250000,"max_bytes":102400}\n' \
		>"$WORK/.claude/logs/phase0.5-run.jsonl"
	run _stage_findings_count "$WORK" phase0.5 dddd444
	[ "$status" -eq 0 ] || {
		echo "a run-level skip was undeterminable (rc $status, output '$output') — the prefilter's own terminal row was rejected"
		return 1
	}
	[ "$output" = "0" ] || {
		echo "expected 0 from a skip-only sha, got '$output'"
		return 1
	}
}

@test "phase0.5: skip rows from all three prefilters, and nothing else, are still 0 (#2665)" {
	_load
	# copilot's rows carry no cli field; codex/gemini tag theirs.
	{
		printf '{"ts":"t","sha":"dddd555","phase":"0.5","agent":"<all>","findings":0,"status":"skipped-diff-too-large","diff_bytes":250000,"max_bytes":102400}\n'
		printf '{"ts":"t","sha":"dddd555","phase":"0.5","cli":"codex","agent":"<all>","findings":0,"status":"skipped-no-reviewable-agents"}\n'
		printf '{"ts":"t","sha":"dddd555","phase":"0.5","cli":"gemini","agent":"<all>","findings":0,"status":"skipped-no-gemini-cli"}\n'
	} >"$WORK/.claude/logs/phase0.5-run.jsonl"
	run _stage_findings_count "$WORK" phase0.5 dddd555
	[ "$status" -eq 0 ] || {
		echo "skip-only rows read as undeterminable (rc $status): $output"
		return 1
	}
	[ "$output" = "0" ]
}

@test "phase0.5: a skip row does not launder a crashed emit — still 'unknown' (#2665)" {
	# The other half of the authority's rule. A run that wrote per-agent
	# rows and then failed to emit has findings that may or may not exist;
	# a skip logged for the same sha by a later run must not turn that
	# into a clean 0.
	_load
	{
		printf '{"ts":"t","sha":"dddd666","phase":"0.5","agent":"code-reviewer","findings":4,"status":"ok","partial":false}\n'
		printf '{"ts":"t","sha":"dddd666","phase":"0.5","agent":"<all>","findings":4,"status":"errored-emit","emit_rc":1}\n'
		printf '{"ts":"t","sha":"dddd666","phase":"0.5","cli":"codex","agent":"<all>","findings":0,"status":"skipped-diff-too-large","diff_bytes":250000,"max_bytes":102400}\n'
	} >"$WORK/.claude/logs/phase0.5-run.jsonl"
	run _stage_findings_count "$WORK" phase0.5 dddd666
	[ "$output" = "unknown" ] || {
		echo "a crashed emit was read as '$output' because a skip row sat next to it"
		return 1
	}
	[ "$status" -eq 2 ]
}

@test "stages_at: a skip-only phase0.5 sha still names phase1 (#2665)" {
	# The record-fix path end to end at the library level: the Phase 0.5
	# skip used to make the whole answer undeterminable, so a correct
	# --source phase1 record was refused.
	_load
	printf '{"ts":"t","sha":"dddd777","phase":"0.5","cli":"codex","agent":"<all>","findings":0,"status":"skipped-diff-too-large","diff_bytes":250000,"max_bytes":102400}\n' \
		>"$WORK/.claude/logs/phase0.5-run.jsonl"
	printf '{"ts":"t","sha":"dddd777","phase":1,"round":1,"agent":"code-reviewer","findings":2,"status":"ok","diff_hash":"x"}\n' \
		>"$WORK/.claude/review-log/dddd777.jsonl"
	run _stage_findings_stages_at "$WORK" dddd777
	[ "$status" -eq 0 ] || {
		echo "stages_at failed (rc $status) on a skip-only phase0.5 sha: $output"
		return 1
	}
	[ "$output" = "phase1" ] || {
		echo "expected exactly 'phase1', got '$output'"
		return 1
	}
}

@test "phase0.5: a jq failure on the skip-only status scan is 'unknown', not a skip-only 0" {
	# The fallback's status read must keep jq's exit status. A dead jq that
	# read as "no rows" or "only skips" would turn into a clean 0.
	_load
	printf '{"ts":"t","sha":"dddd888","phase":"0.5","cli":"codex","agent":"<all>","findings":0,"status":"skipped-diff-too-large"}\n' \
		>"$WORK/.claude/logs/phase0.5-run.jsonl"
	# The same sha with a working jq: a real skip-only 0, so the failure
	# below is what changes the answer.
	run _stage_findings_count "$WORK" phase0.5 dddd888
	[ "$status" -eq 0 ] || {
		echo "precondition: skip-only sha gave rc $status: $output"
		return 1
	}
	[ "$output" = "0" ] || {
		echo "precondition: expected 0, got '$output'"
		return 1
	}
	# A jq that fails ONLY the status scan; every other call is the real jq.
	local real_jq
	real_jq=$(command -v jq) || return 1
	mkdir -p "$WORK/shim"
	cat >"$WORK/shim/jq" <<EOF
#!/bin/bash
for a in "\$@"; do
	case "\$a" in
	*'(.status // "?")'*)
		: >'$WORK/shim-fired'
		exit 5
		;;
	esac
done
exec '$real_jq' "\$@"
EOF
	chmod +x "$WORK/shim/jq"
	run bash -c "PATH='$WORK/shim':\"\$PATH\"; . '$LIB'; _stage_findings_count '$WORK' phase0.5 dddd888"
	[ -f "$WORK/shim-fired" ] || {
		echo "the shim never saw the status scan, so this test exercised nothing (output: $output)"
		return 1
	}
	[ "$output" = "unknown" ] || {
		echo "a jq failure on the status scan read as '$output'"
		return 1
	}
	[ "$status" -eq 2 ]
}

@test "phase0.5: an empty or newline-ended status is not a skip, even as the last row" {
	# Neither is a run-level skip. Both used to print an empty line that the
	# reader counted as a non-skip status. Read through a command
	# substitution, a trailing empty line is stripped, so the row would
	# vanish and the sha would read as skip-only 0.
	_load
	{
		printf '{"ts":"t","sha":"dddd999","phase":"0.5","agent":"<all>","findings":0,"status":"skipped-diff-too-large"}\n'
		printf '{"ts":"t","sha":"dddd999","phase":"0.5","agent":"code-reviewer","findings":3,"status":""}\n'
		printf '{"ts":"t","sha":"ddddaaa","phase":"0.5","agent":"<all>","findings":0,"status":"skipped-diff-too-large"}\n'
		printf '{"ts":"t","sha":"ddddaaa","phase":"0.5","agent":"<all>","findings":0,"status":"skipped-no-gemini-cli\\n"}\n'
	} >"$WORK/.claude/logs/phase0.5-run.jsonl"
	local s
	for s in dddd999 ddddaaa; do
		run _stage_findings_count "$WORK" phase0.5 "$s"
		[ "$output" = "unknown" ] || {
			echo "$s: expected unknown, got '$output'"
			return 1
		}
		[ "$status" -eq 2 ] || {
			echo "$s: expected rc 2, got $status"
			return 1
		}
	done
}

@test "phase0.5: the skip-only fallback answers under 'set -euo pipefail'" {
	# grep -c exits 1 when it counts nothing, which is the skip-only case.
	# Under the caller's pipefail that status must not leak out as a failure.
	{
		printf '{"ts":"t","sha":"ddddbbb","phase":"0.5","cli":"codex","agent":"<all>","findings":0,"status":"skipped-diff-too-large"}\n'
		printf '{"ts":"t","sha":"ddddccc","phase":"0.5","agent":"code-reviewer","findings":4,"status":"ok"}\n'
	} >"$WORK/.claude/logs/phase0.5-run.jsonl"
	run bash -c "set -euo pipefail; . '$LIB'; _stage_findings_count '$WORK' phase0.5 ddddbbb"
	[ "$status" -eq 0 ] || {
		echo "skip-only sha exited $status under pipefail: $output"
		return 1
	}
	[ "$output" = "0" ] || {
		echo "skip-only sha under pipefail: expected 0, got '$output'"
		return 1
	}
	run bash -c "set -euo pipefail; . '$LIB'; _stage_findings_count '$WORK' phase0.5 ddddccc"
	[ "$output" = "unknown" ] || {
		echo "a crashed emit under pipefail read as '$output'"
		return 1
	}
	[ "$status" -eq 2 ]
}

# ---- phase1: sum the latest round's per-agent rows ------------------------
# Writer: hooks/review-log.sh, which emits
# {ts,sha,phase,round,agent,findings,status,diff_hash} — NO finding_id.
# Authority for the sum: pre-commit-hooks/prove-yourself-gate.sh.

@test "phase1 SUMS the latest round's agent rows (real review-log schema)" {
	# The row shape here is copied from hooks/review-log.sh. The first
	# version of this test invented `{"finding_id":"a"}` rows, which the
	# writer never emits — so the arm returned 0 for every real sha and
	# this suite stayed green over a guard that never fired.
	_load
	{
		printf '{"ts":"t","sha":"eeee555","phase":1,"round":1,"agent":"code-reviewer","findings":3,"status":"ok"}\n'
		printf '{"ts":"t","sha":"eeee555","phase":1,"round":1,"agent":"silent-failure-hunter","findings":5,"status":"ok"}\n'
	} >"$WORK/.claude/review-log/eeee555.jsonl"
	run _stage_findings_count "$WORK" phase1 eeee555
	[ "$status" -eq 0 ]
	[ "$output" = "8" ] || {
		echo "expected 3+5=8 from the real schema, got '$output'"
		return 1
	}
}

@test "phase1 uses only the LATEST round" {
	_load
	{
		printf '{"sha":"ffff666","phase":1,"round":1,"agent":"a","findings":9,"status":"ok"}\n'
		printf '{"sha":"ffff666","phase":1,"round":2,"agent":"a","findings":2,"status":"ok"}\n'
	} >"$WORK/.claude/review-log/ffff666.jsonl"
	run _stage_findings_count "$WORK" phase1 ffff666
	[ "$output" = "2" ] || {
		echo "expected only round 2's findings (2), got '$output'"
		return 1
	}
}

# ---- cr: SHORT sha, and a partial run is not a clean one -----------------
# Writer: scripts/cr/local-review.sh via the cr budget log. It records a
# 7-char sha; the first version compared full shas and never matched.

@test "cr matches on the SHORT sha the log actually stores" {
	_load
	printf '{"ts":"t","sha":"1fa8580","script":"cr-local-review","rc":0,"findings":6}\n' \
		>"$WORK/.claude/logs/cr-local-review.jsonl"
	run _stage_findings_count "$WORK" cr 1fa8580abcdef1234567890abcdef1234567890a
	[ "$status" -eq 0 ]
	[ "$output" = "6" ] || {
		echo "a full sha did not match the short sha in the log: got '$output'"
		return 1
	}
}

@test "cr: a PARTIAL newest run is 'unknown', not 0 and not the older count" {
	# #2544: a killed CR-CLI logs findings:0 truthfully meaning "0 SEEN",
	# not "0 exist". Two wrong answers were considered here and both were
	# rejected. Returning 0 calls an unfinished review clean — the #2544
	# laundering. Returning the PREVIOUS run's 4 answers a question about a
	# review that has since been re-run and did not finish. The honest
	# answer is that the count is unknown, which fails closed.
	_load
	{
		printf '{"sha":"2bb2222","rc":0,"findings":4}\n'
		printf '{"sha":"2bb2222","rc":124,"findings":0,"partial":true,"timeout":true}\n'
	} >"$WORK/.claude/logs/cr-local-review.jsonl"
	run _stage_findings_count "$WORK" cr 2bb2222
	[ "$output" = "unknown" ] || {
		echo "a partial newest run reported '$output' instead of unknown"
		return 1
	}
	[ "$status" -eq 2 ]
}

@test "cr: a COMPLETE run after a partial one is read normally" {
	# The control: the partial-run rule must not poison a sha whose latest
	# review actually finished.
	_load
	{
		printf '{"sha":"3cc3333","rc":124,"findings":0,"partial":true,"timeout":true}\n'
		printf '{"sha":"3cc3333","rc":0,"findings":7}\n'
	} >"$WORK/.claude/logs/cr-local-review.jsonl"
	run _stage_findings_count "$WORK" cr 3cc3333
	[ "$status" -eq 0 ]
	[ "$output" = "7" ] || {
		echo "a completed re-run was not read: got '$output'"
		return 1
	}
}

# ---- failure handling ----------------------------------------------------

@test "an unreadable log is 'unknown', not zero" {
	# Coercing a read failure to 0 shrinks the graduation bar — the same
	# coercion _phase05_findings_for_sha refuses, for the same reason.
	_load
	printf 'this is not json at all\n' >"$WORK/.claude/logs/phase0.5-run.jsonl"
	run _stage_findings_count "$WORK" phase0.5 aaaa111
	[ "$output" = "unknown" ] || {
		echo "a corrupt log reported '$output' instead of unknown"
		return 1
	}
	[ "$status" -eq 2 ]
}

@test "a genuinely absent log is a real zero, not unknown" {
	# The distinction that keeps the guard usable: no log at all means the
	# stage never ran here, which IS zero findings.
	_load
	run _stage_findings_count "$WORK" cr dddd444
	[ "$status" -eq 0 ]
	[ "$output" = "0" ]
}

@test "an unknown stage name is 'unknown', not a silent zero" {
	_load
	run _stage_findings_count "$WORK" not-a-stage aaaa111
	[ "$output" = "unknown" ]
	[ "$status" -eq 2 ]
}

# ---- stages_at -----------------------------------------------------------

@test "stages_at names every stage with findings at that sha" {
	_load
	printf '{"sha":"ffff666","agent":"<all>","findings":3,"status":"emitted"}\n' \
		>"$WORK/.claude/logs/phase0.5-run.jsonl"
	printf '{"sha":"ffff666","rc":0,"findings":5}\n' \
		>"$WORK/.claude/logs/cr-local-review.jsonl"
	run _stage_findings_stages_at "$WORK" ffff666
	[ "$status" -eq 0 ]
	[[ $output == *phase0.5* ]] || {
		echo "phase0.5 missing: $output"
		return 1
	}
	[[ $output == *cr* ]] || {
		echo "cr missing: $output"
		return 1
	}
}

@test "stages_at finds phase1 through the REAL schema" {
	# The regression guard for the dead arm. Without it, phase1 could never
	# appear here and a correct --source phase1 would be refused on any sha
	# that also carried phase0.5 findings.
	_load
	printf '{"sha":"aaaa777","phase":1,"round":1,"agent":"a","findings":2,"status":"ok"}\n' \
		>"$WORK/.claude/review-log/aaaa777.jsonl"
	run _stage_findings_stages_at "$WORK" aaaa777
	[ "$status" -eq 0 ]
	[[ $output == *phase1* ]] || {
		echo "phase1 is invisible to stages_at — the arm is dead again: '$output'"
		return 1
	}
}

@test "stages_at is EMPTY when no stage logged findings" {
	# The load-bearing negative: a spurious stage here would make the
	# caller's mismatch refusal fire on every record.
	_load
	printf '{"sha":"ffff666","agent":"<all>","findings":0,"status":"emitted"}\n' \
		>"$WORK/.claude/logs/phase0.5-run.jsonl"
	run _stage_findings_stages_at "$WORK" ffff666
	[ "$status" -eq 0 ]
	[ -z "$output" ] || {
		echo "expected no stages, got: $output"
		return 1
	}
}

@test "stages_at propagates 'unknown' as a failure, not as no-findings" {
	_load
	printf 'garbage\n' >"$WORK/.claude/logs/phase0.5-run.jsonl"
	run _stage_findings_stages_at "$WORK" ffff666
	[ "$status" -ne 0 ] || {
		echo "an undeterminable stage reported success, which the caller reads as clean"
		return 1
	}
}

# ---- cycle state ---------------------------------------------------------

@test "cycle_started is false for a sha the machine never drove" {
	_load
	mkdir -p "$WORK/.claude/.session-state/ship-cycle"
	run _stage_findings_cycle_started "$WORK" 9999abc
	[ "$status" -ne 0 ]
}

@test "cycle_started is true once a state file exists" {
	_load
	mkdir -p "$WORK/.claude/.session-state/ship-cycle"
	printf '{}\n' >"$WORK/.claude/.session-state/ship-cycle/9999abc.json"
	run _stage_findings_cycle_started "$WORK" 9999abc
	[ "$status" -eq 0 ]
}

@test "cycle_in_use distinguishes 'machine not running here' from 'sha unlogged'" {
	# This keeps the refusal proportionate. A repo that never adopted the
	# cycle has no state dir, and refusing there would block legitimate
	# recording for a machine that is not running — the kind of gate people
	# bypass on reflex and then trust from nobody.
	_load
	run _stage_findings_cycle_in_use "$WORK"
	[ "$status" -ne 0 ] || {
		echo "a repo with no ship-cycle dir reported the machine in use"
		return 1
	}
	mkdir -p "$WORK/.claude/.session-state/ship-cycle"
	run _stage_findings_cycle_in_use "$WORK"
	[ "$status" -eq 0 ] || {
		echo "a repo WITH the ship-cycle dir did not report the machine in use"
		return 1
	}
}

@test "every arm survives 'set -euo pipefail' — the caller runs under it" {
	# THE ONE THAT WOULD HAVE CAUGHT IT. The cr arm was written as a single
	# pipeline whose SECOND jq also took the log as a file argument, so it
	# re-parsed the raw bad line the first stage exists to drop. Under
	# pipefail that made the arm return `unknown` for EVERY sha — and the
	# reconciliation gate in run.sh, which runs under `set -euo pipefail`,
	# then refused a perfectly good record. Direct invocation from an
	# interactive shell returned 0 and hid it completely.
	_load
	{
		printf '{"sha":"aaaa111","agent":"<all>","findings":3,"status":"emitted"}\n'
		printf 'TRUNCATED LINE FROM A CRASHED APPEND\n'
	} >"$WORK/.claude/logs/phase0.5-run.jsonl"
	{
		printf '{"sha":"aaaa111","rc":0,"findings":2}\n'
		printf 'ANOTHER TRUNCATED LINE\n'
	} >"$WORK/.claude/logs/cr-local-review.jsonl"
	printf '{"sha":"aaaa111","phase":1,"round":1,"agent":"a","findings":4,"status":"ok"}\n' \
		>"$WORK/.claude/review-log/aaaa111.jsonl"

	local st
	for st in phase0.5 phase1 cr; do
		run bash -c "set -euo pipefail; . '$LIB'; _stage_findings_count '$WORK' $st aaaa111"
		[ "$status" -eq 0 ] || {
			echo "$st returned rc $status under pipefail (output: $output) — a real answer exists and the arm could not deliver it"
			return 1
		}
		[ "$output" != "unknown" ] || {
			echo "$st said 'unknown' under pipefail for a log it can read fine otherwise"
			return 1
		}
	done
	# EXACT counts, not merely "not unknown". Rejecting only `unknown`
	# accepts 0, and a regression that drops every matching row would pass
	# — the same not-quite-an-assertion this suite exists to avoid.
	# Status THEN output, every time. bats records the exit code in $status
	# without failing the test, so a `run` followed only by an output check
	# passes when the command failed outright.
	run bash -c "set -euo pipefail; . '$LIB'; _stage_findings_count '$WORK' phase0.5 aaaa111"
	[ "$status" -eq 0 ] || {
		echo "phase0.5 exited $status under pipefail: $output"
		return 1
	}
	[ "$output" = "3" ] || {
		echo "phase0.5 under pipefail: expected 3, got '$output'"
		return 1
	}
	run bash -c "set -euo pipefail; . '$LIB'; _stage_findings_count '$WORK' phase1 aaaa111"
	[ "$status" -eq 0 ] || {
		echo "phase1 exited $status under pipefail: $output"
		return 1
	}
	[ "$output" = "4" ] || {
		echo "phase1 under pipefail: expected 4, got '$output'"
		return 1
	}
	run bash -c "set -euo pipefail; . '$LIB'; _stage_findings_count '$WORK' cr aaaa111"
	[ "$status" -eq 0 ] || {
		echo "cr exited $status under pipefail: $output"
		return 1
	}
	[ "$output" = "2" ] || {
		echo "cr under pipefail: expected 2, got '$output'"
		return 1
	}
}
