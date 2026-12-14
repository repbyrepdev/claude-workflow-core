#!/usr/bin/env bats
# covers: _lib/cr-phase2-coverage.sh
#
# #238: cr_phase2_clean_for_sha is the SSOT "is this sha's Phase 2 review clean
# OR fully addressed?" check, shared by the pre-push-gate AND ship-pr-cycle's
# round-cap. These unit-tests lock its contract: findings=0 → clean; findings>0
# → clean iff source=cr prove-yourself records scoped to the sha cover them
# (sum covers_count >= findings, default 1); and FAIL-CLOSED on missing
# log / missing audit / non-numeric findings (never whitewash).
#
# Each test also asserts `[ -z "$output" ]`: the function is documented SILENT
# (callers emit their own messages — see the lib header), so any stray
# stdout/stderr is a contract regression. `run` merges both streams into
# $output, so this single assertion covers stdout AND stderr — bats has no
# $error var, so do NOT assert on one. [#238 phase2 r1, CR major]

setup() {
	LIB="${BATS_TEST_DIRNAME}/../../../_lib/cr-phase2-coverage.sh"
	[ -f "$LIB" ]
	command -v jq >/dev/null
	TEST_TMP=$(mktemp -d -t crp2cov.XXXXXX) || return 1
	export REPO_ROOT="$TEST_TMP"
	mkdir -p "$TEST_TMP/.claude/logs" "$TEST_TMP/.claude/audit"
	CR_LOG="$TEST_TMP/.claude/logs/cr-local-review.jsonl"
	AUDIT="$TEST_TMP/.claude/audit/prove-yourself.jsonl"
	SHA="abc1234def5678901234567890123456789012ab" # short = abc1234
	# shellcheck source=../../../_lib/cr-phase2-coverage.sh
	. "$LIB"
}

teardown() {
	[ -n "${TEST_TMP:-}" ] && [ -d "$TEST_TMP" ] && [[ $TEST_TMP == */crp2cov.* ]] && rm -rf "$TEST_TMP"
	return 0
}

_log() { printf '{"sha":"abc1234","findings":%s,"complete":true}\n' "$1" >>"$CR_LOG"; }
_cover() { printf '{"source":"cr","covered_sha":"%s","covers_count":%s}\n' "$SHA" "$1" >>"$AUDIT"; }
# An entry written by a pre-#2544 writer: no `complete` field at all. The gate
# requires POSITIVE evidence, so this must fail closed rather than be trusted.
_log_no_complete() { printf '{"sha":"abc1234","findings":%s}\n' "$1" >>"$CR_LOG"; }
# A run that was KILLED before completing. local-review.sh writes exactly this
# shape on the exit-4 timeout path: findings is what was SEEN, not what EXISTS.
# NOTE these three deliberately set complete:true alongside the flags. The real
# writer sets complete:false on the timeout path, so a realistic fixture would
# be rejected by the complete check alone and would pin nothing. Claiming
# complete AND flagging is the belt-and-braces case: a writer that gets the
# completion signal wrong must still be caught by the flags.
_log_partial() {
	printf '{"sha":"abc1234","findings":%s,"timeout":true,"partial":true,"complete":true}\n' "$1" >>"$CR_LOG"
}
# The guard ORs two INDEPENDENT flags. _log_partial sets both, so on its own it
# would leave either branch free to be deleted with the suite still green. These
# two write exactly one flag each so each disjunct is pinned by its own test.
_log_timeout_only() {
	printf '{"sha":"abc1234","findings":%s,"timeout":true,"complete":true}\n' "$1" >>"$CR_LOG"
}
_log_partial_only() {
	printf '{"sha":"abc1234","findings":%s,"partial":true,"complete":true}\n' "$1" >>"$CR_LOG"
}

@test "findings=0 → clean (rc 0)" {
	_log 0
	run cr_phase2_clean_for_sha "$SHA"
	[ "$status" -eq 0 ]
	[ -z "$output" ] # silent-contract: no stdout/stderr leak
}

@test "#2544 an entry with NO complete field is NOT clean (positive evidence required)" {
	# THE CORE RULE. A pre-#2544 writer, a truncated line, or any future writer
	# that forgets the field must fail CLOSED. This is what makes the guard
	# correct in principle rather than a blocklist that leaks on every path
	# nobody thought of.
	_log_no_complete 0
	run cr_phase2_clean_for_sha "$SHA"
	[ "$status" -ne 0 ] || {
		echo "an entry with no 'complete' field was accepted as CLEAN"
		return 1
	}
	[[ $output == *"no COMPLETED CR review"* ]] || {
		echo "refused SILENTLY — operator gets no reason. output: '$output'"
		return 1
	}
}

@test "#2544 complete:false is NOT clean even with findings=0" {
	printf '{"sha":"abc1234","findings":0,"complete":false}\n' >>"$CR_LOG"
	run cr_phase2_clean_for_sha "$SHA"
	[ "$status" -ne 0 ] || {
		echo "an explicitly incomplete run was accepted as CLEAN"
		return 1
	}
	[[ $output == *"no COMPLETED CR review"* ]] || {
		echo "refused SILENTLY — operator gets no reason. output: '$output'"
		return 1
	}
}

@test "#2544 a CR crash (rc!=0, findings:0, no flags) is NOT clean" {
	# The live hole Phase 1 found: only rc 124/137 and CR's timeout event reach
	# the flagged writer. Auth failure, rate limit, network error and CLI crash
	# all land in the PLAIN logger with rc:1/findings:0 and no partial/timeout
	# flag at all. The old blocklist read this as CLEAN.
	printf '{"sha":"abc1234","base":"main","rc":2,"findings":0,"complete":false}\n' >>"$CR_LOG"
	run cr_phase2_clean_for_sha "$SHA"
	[ "$status" -ne 0 ] || {
		echo "a crashed CR run was accepted as CLEAN"
		return 1
	}
	[[ $output == *"no COMPLETED CR review"* ]] || {
		echo "refused SILENTLY — operator gets no reason. output: '$output'"
		return 1
	}
}

@test "#2544 a ledger with entries but NONE for this sha is NOT clean" {
	# The mutant that survived every earlier test: `else -1 end` -> `else 0 end`.
	# No fixture covered "ledger exists, has rows, none match this SHA" — yet
	# that is the LIVE shape on every commit after the first, because the ledger
	# accumulates rows for other SHAs. Under that mutation "no review has ever
	# run for this SHA" reads CLEAN.
	printf '{"sha":"9999999","findings":0,"complete":true}\n' >>"$CR_LOG"
	run cr_phase2_clean_for_sha "$SHA"
	[ "$status" -ne 0 ] || {
		echo "a sha with no CR run of its own was accepted as CLEAN"
		return 1
	}
	[[ $output == *"no COMPLETED CR review"* ]] || {
		echo "refused SILENTLY — operator gets no reason. output: '$output'"
		return 1
	}
}

@test "#2544 a STRING findings count is NOT clean (type-confusion)" {
	# jq -r prints a string bare, so "0" would pass the shell digit test and
	# read CLEAN. Two independent reviewers found this one.
	printf '{"sha":"abc1234","findings":"0","complete":true}\n' >>"$CR_LOG"
	run cr_phase2_clean_for_sha "$SHA"
	[ "$status" -ne 0 ] || {
		echo 'an entry with findings:"0" (string) was accepted as CLEAN'
		return 1
	}
	[[ $output == *"no COMPLETED CR review"* ]] || {
		echo "refused SILENTLY — operator gets no reason. output: '$output'"
		return 1
	}
}

@test "#2544 partial/timeout run with findings=0 is NOT clean (laundering guard)" {
	# THE BUG: a review killed before emitting anything logs findings:0 —
	# "0 findings were SEEN", not "0 findings EXIST". Reading only .findings
	# made that CLEAN, so the pre-push gate accepted a SHA whose local review
	# never ran. Observed live on PR #2540's f21b3d1.
	_log_partial 0
	run cr_phase2_clean_for_sha "$SHA"
	[ "$status" -ne 0 ] || {
		echo "a timed-out review with 0 findings was accepted as CLEAN"
		return 1
	}
	[[ $output == *"no COMPLETED CR review"* ]] || {
		echo "refused SILENTLY — operator gets no reason. output: '$output'"
		return 1
	}
}

@test "#2544 timeout:true ALONE (no partial flag) is NOT clean" {
	# Pins the first disjunct: deleting the .timeout test from the guard must
	# turn this red even though .partial is absent from the entry.
	_log_timeout_only 0
	run cr_phase2_clean_for_sha "$SHA"
	[ "$status" -ne 0 ] || {
		echo "an entry flagged timeout:true (partial absent) was accepted as CLEAN"
		return 1
	}
	[[ $output == *"no COMPLETED CR review"* ]] || {
		echo "refused SILENTLY — operator gets no reason. output: '$output'"
		return 1
	}
}

@test "#2544 partial:true ALONE (no timeout flag) is NOT clean" {
	# Pins the second disjunct, symmetrically.
	_log_partial_only 0
	run cr_phase2_clean_for_sha "$SHA"
	[ "$status" -ne 0 ] || {
		echo "an entry flagged partial:true (timeout absent) was accepted as CLEAN"
		return 1
	}
	[[ $output == *"no COMPLETED CR review"* ]] || {
		echo "refused SILENTLY — operator gets no reason. output: '$output'"
		return 1
	}
}

@test "#2544 a non-boolean truthy partial flag is still NOT clean (fail-closed)" {
	# A strict `== true` would let the string "true" through and silently
	# re-open the laundering hole. We control the only writer today, but the
	# gate must not depend on that staying true.
	printf '{"sha":"abc1234","findings":0,"partial":"true","complete":true}\n' >>"$CR_LOG"
	run cr_phase2_clean_for_sha "$SHA"
	[ "$status" -ne 0 ] || {
		echo 'an entry flagged partial:"true" (string) was accepted as CLEAN'
		return 1
	}
	[[ $output == *"no COMPLETED CR review"* ]] || {
		echo "refused SILENTLY — operator gets no reason. output: '$output'"
		return 1
	}
}

@test "#2544 a non-boolean truthy TIMEOUT flag is still NOT clean (fail-closed)" {
	# Symmetric to the partial:"true" case — both disjuncts get the same
	# non-boolean treatment, so neither can regress to strict equality alone.
	printf '{"sha":"abc1234","findings":0,"timeout":"true","complete":true}\n' >>"$CR_LOG"
	run cr_phase2_clean_for_sha "$SHA"
	[ "$status" -ne 0 ] || {
		echo 'an entry flagged timeout:"true" (string) was accepted as CLEAN'
		return 1
	}
	[[ $output == *"no COMPLETED CR review"* ]] || {
		echo "refused SILENTLY — operator gets no reason. output: '$output'"
		return 1
	}
}

@test "#2544 a NUMERIC 1 flag is still NOT clean (fail-closed)" {
	# The lib comment names `1` specifically as a value that must not slip
	# past the guard. Pin the claim so the comment cannot go stale.
	printf '{"sha":"abc1234","findings":0,"partial":1,"complete":true}\n' >>"$CR_LOG"
	run cr_phase2_clean_for_sha "$SHA"
	[ "$status" -ne 0 ] || {
		echo "an entry flagged partial:1 (numeric) was accepted as CLEAN"
		return 1
	}
	[[ $output == *"no COMPLETED CR review"* ]] || {
		echo "refused SILENTLY — operator gets no reason. output: '$output'"
		return 1
	}
}

@test "#2544 an explicit partial:null is NOT clean (null != absent)" {
	# `// false` collapsed absent and null into the same value. They mean
	# different things: absent is an old writer predating the field, null is a
	# writer that tried to state completion and produced nothing.
	printf '{"sha":"abc1234","findings":0,"partial":null,"complete":true}\n' >>"$CR_LOG"
	run cr_phase2_clean_for_sha "$SHA"
	[ "$status" -ne 0 ] || {
		echo "an entry with partial:null was accepted as CLEAN"
		return 1
	}
	[[ $output == *"no COMPLETED CR review"* ]] || {
		echo "refused SILENTLY — operator gets no reason. output: '$output'"
		return 1
	}
}

@test "#2544 an explicit timeout:null is NOT clean (null != absent)" {
	printf '{"sha":"abc1234","findings":0,"timeout":null,"complete":true}\n' >>"$CR_LOG"
	run cr_phase2_clean_for_sha "$SHA"
	[ "$status" -ne 0 ] || {
		echo "an entry with timeout:null was accepted as CLEAN"
		return 1
	}
	[[ $output == *"no COMPLETED CR review"* ]] || {
		echo "refused SILENTLY — operator gets no reason. output: '$output'"
		return 1
	}
}

@test "#2544 ABSENT flags stay clean (old writers remain compatible)" {
	# The other side of has(): an entry with neither key — every pre-flag
	# writer — must still read clean when complete:true. Without this the
	# has() change would wall off the entire existing ledger.
	printf '{"sha":"abc1234","findings":0,"complete":true}\n' >>"$CR_LOG"
	run cr_phase2_clean_for_sha "$SHA"
	[ "$status" -eq 0 ] || {
		echo "an entry with no partial/timeout keys was wrongly refused"
		return 1
	}
	[ -z "$output" ]
}

@test "#2544 mixed flags (partial:false, timeout:true) is NOT clean" {
	# The flags are independent: one being explicitly false must not vouch
	# for the other. A naive `and` — or reading only the first flag — passes
	# every other test in this file but fails this one.
	# complete:true so this actually exercises the flag arm — without it the
	# entry is caught by the complete-required check and pins nothing.
	printf '{"sha":"abc1234","findings":0,"partial":false,"timeout":true,"complete":true}\n' >>"$CR_LOG"
	run cr_phase2_clean_for_sha "$SHA"
	[ "$status" -ne 0 ] || {
		echo "partial:false alongside timeout:true was accepted as CLEAN"
		return 1
	}
	[[ $output == *"no COMPLETED CR review"* ]] || {
		echo "refused SILENTLY — operator gets no reason. output: '$output'"
		return 1
	}
}

@test "#2544 an explicit partial:false is clean (no over-rejection)" {
	# The other side of `!= false`: a completed run that spells the flag out
	# must not be caught by the guard.
	printf '{"sha":"abc1234","findings":0,"partial":false,"timeout":false,"complete":true}\n' >>"$CR_LOG"
	run cr_phase2_clean_for_sha "$SHA"
	[ "$status" -eq 0 ] || {
		echo "an explicit partial:false/timeout:false run was wrongly refused"
		return 1
	}
	[ -z "$output" ] # silent-contract: no stdout/stderr leak
}

@test "#2544 partial/timeout run is NOT clean even with findings>0 and full coverage" {
	# A partial run cannot certify the SHA on its own: the findings it salvaged
	# are the ones it happened to see before dying, so covering them proves
	# nothing about the rest. Only a COMPLETE run can be coverage-cleared.
	# This is the test that pins the mapping as UNCONDITIONAL — it must ignore
	# .findings entirely rather than fall through to the coverage path.
	_log_partial 2
	_cover 2
	run cr_phase2_clean_for_sha "$SHA"
	[ "$status" -ne 0 ] || {
		echo "a timed-out review was coverage-cleared as CLEAN"
		return 1
	}
	[[ $output == *"no COMPLETED CR review"* ]] || {
		echo "refused SILENTLY — operator gets no reason. output: '$output'"
		return 1
	}
}

@test "#2544 a COMPLETE run after a partial one still clears (partial is not sticky)" {
	# The guard keys on the LATEST entry only. A partial run followed by a real
	# completed run must clear — otherwise one timeout would poison the SHA
	# forever and strand the branch.
	_log_partial 0
	_log 0
	run cr_phase2_clean_for_sha "$SHA"
	[ "$status" -eq 0 ] || {
		echo "a completed run following a partial one was wrongly refused"
		return 1
	}
	[ -z "$output" ] # silent-contract: no stdout/stderr leak
}

@test "findings>0 fully covered (covers_count >= findings) → clean" {
	_log 2
	_cover 2
	run cr_phase2_clean_for_sha "$SHA"
	[ "$status" -eq 0 ]
	[ -z "$output" ] # silent-contract: no stdout/stderr leak
}

@test "findings>0 under-covered (covers_count < findings) → NOT clean" {
	_log 2
	_cover 1
	run cr_phase2_clean_for_sha "$SHA"
	[ "$status" -ne 0 ]
	[ -z "$output" ] # silent-contract: no stdout/stderr leak
}

@test "findings>0 with NO prove-yourself audit log → NOT clean (fail-closed)" {
	_log 2
	# no $AUDIT file written
	run cr_phase2_clean_for_sha "$SHA"
	[ "$status" -ne 0 ]
	[ -z "$output" ] # silent-contract: no stdout/stderr leak
}

@test "covers_count defaults to 1 when absent (pre-#238 records still count 1)" {
	_log 1
	printf '{"source":"cr","covered_sha":"%s"}\n' "$SHA" >>"$AUDIT" # no covers_count
	run cr_phase2_clean_for_sha "$SHA"
	[ "$status" -eq 0 ]
	[ -z "$output" ] # silent-contract: no stdout/stderr leak
}

@test "latest entry wins (oscillation): last findings>covered → NOT clean" {
	_log 0 # earlier clean run
	_log 4 # latest run has 4
	_cover 2
	run cr_phase2_clean_for_sha "$SHA"
	[ "$status" -ne 0 ]
	[ -z "$output" ] # silent-contract: no stdout/stderr leak
}

@test "coverage scoped by sha: a record for a DIFFERENT sha does not count" {
	_log 2
	printf '{"source":"cr","covered_sha":"deadbeefdeadbeef","covers_count":5}\n' >>"$AUDIT"
	run cr_phase2_clean_for_sha "$SHA"
	[ "$status" -ne 0 ]
	[ -z "$output" ] # silent-contract: no stdout/stderr leak
}

@test "#2544 a CORRUPT ledger fails closed AND explains why (not silently)" {
	# The one documented exception to the silent contract. A malformed ledger
	# is not a verdict — it means the input is broken. Returning the same mute
	# rc 1 as a real finding left the operator unable to tell a refused push
	# caused by CR findings from one caused by a torn log write.
	printf '{"sha":"abc1234","findings":0,"complete":true}\n{"sha":"abc12\n' >>"$CR_LOG"
	run cr_phase2_clean_for_sha "$SHA"
	[ "$status" -ne 0 ] || {
		echo "a corrupt ledger was accepted as CLEAN"
		return 1
	}
	# `run` merges stdout+stderr into $output.
	[[ $output == *"jq failed reading"* ]] || {
		echo "corrupt ledger refused SILENTLY — no diagnostic. output: '$output'"
		return 1
	}
}

@test "coverage scoped by SOURCE: a non-cr prove-yourself record does not count" {
	# prove-yourself.jsonl is a SHARED ledger — phase0.5, phase1 and cr all
	# write to it. Deleting `select(.source == "cr")` left every test green,
	# so nothing stopped a phase1 rejection from clearing unaddressed CR-CLI
	# findings on the same SHA. Live source:"phase0.5" records exist.
	_log 2
	printf '{"source":"phase1","covered_sha":"%s","covers_count":5}\n' "$SHA" >>"$AUDIT"
	run cr_phase2_clean_for_sha "$SHA"
	[ "$status" -ne 0 ] || {
		echo "a non-cr prove-yourself record cleared CR findings"
		return 1
	}
	[ -z "$output" ]
}

@test "an UNSCOPED prove-yourself record (no covered_sha) does not count" {
	# `(.covered_sha // "")` -> `// $s` left every test green. Under that
	# mutation one unscoped record satisfies EVERY sha, permanently clearing
	# the gate for the rest of the branch's life.
	_log 1
	printf '{"source":"cr","covers_count":5}\n' >>"$AUDIT"
	run cr_phase2_clean_for_sha "$SHA"
	[ "$status" -ne 0 ] || {
		echo "an unscoped record cleared a scoped finding"
		return 1
	}
	[ -z "$output" ]
}

@test "#2544 an entry with NO findings key → NOT clean (fail-closed)" {
	# `($l.findings // -1)` -> `// 0` left every test green: no fixture ever
	# omitted the key. A truncated or schema-drifted writer would read CLEAN.
	printf '{"sha":"abc1234","complete":true}\n' >>"$CR_LOG"
	run cr_phase2_clean_for_sha "$SHA"
	[ "$status" -ne 0 ] || {
		echo "an entry with no .findings key was accepted as CLEAN"
		return 1
	}
	[[ $output == *"no COMPLETED CR review"* ]] || {
		echo "refused SILENTLY — operator gets no reason. output: '$output'"
		return 1
	}
}

@test "#2544 a NEGATIVE findings count is NOT clean (sentinel cannot be coverage-cleared)" {
	# local-review.sh writes findings:-1 when it cannot parse a count. Coverage
	# is stacked high so nothing but the negative-count arm can refuse. If that
	# arm were deleted, jq would emit a bare "-1" that still trips the refusal
	# case but prints "Reason: -1" — the assertion on "negative" pins the arm
	# itself, not just the refusal.
	_log -1
	_cover 5
	run cr_phase2_clean_for_sha "$SHA"
	[ "$status" -ne 0 ] || {
		echo "a negative findings count was accepted as CLEAN"
		return 1
	}
	[[ $output == *"no COMPLETED CR review"* ]] || {
		echo "refused SILENTLY — operator gets no reason. output: '$output'"
		return 1
	}
	[[ $output == *"negative"* ]] || {
		echo "refusal did not name the negative-count cause. output: '$output'"
		return 1
	}
}

@test "no cr-local-review.jsonl at all → NOT clean (fail-closed)" {
	rm -f "$CR_LOG"
	run cr_phase2_clean_for_sha "$SHA"
	[ "$status" -ne 0 ]
	[ -z "$output" ] # silent-contract: no stdout/stderr leak
}

@test "non-numeric latest findings → NOT clean (fail-closed, no whitewash)" {
	printf '{"sha":"abc1234","findings":"oops","complete":true}\n' >>"$CR_LOG"
	_cover 9
	run cr_phase2_clean_for_sha "$SHA"
	[ "$status" -ne 0 ]
	[[ $output == *"no COMPLETED CR review"* ]] || {
		echo "refused SILENTLY — operator gets no reason. output: '$output'"
		return 1
	}
}
# --- #2545 branch-ancestor graduation ----------------------------------------
# A fix commit orphans its review's sha (row under the reviewed commit, fixes
# under a new one), so strictly sha-scoped evidence made every post-cap fix
# require the audited override — rejections covered in place, fixes were
# punished (operator-flagged design bug). Graduation: HEAD with NO row is
# clean iff the NEWEST branch review row (BASE_BRANCH..HEAD) ITSELF passes
# the completeness rules AND its findings are covered by branch-scoped
# records — deliberately no backward search for an older completed row: a
# newer killed run blocks graduation (phase2 r3 pinned this wording). These
# tests build a real git repo in TEST_TMP (the helper anchors git to
# repo_root, never the bats cwd).

_grad_repo() {
	# main + branch with two commits; REVIEWED=first branch commit,
	# HEAD=fix commit (no row). Echoes nothing; sets G_REVIEWED / G_HEAD.
	(
		set -e
		cd "$TEST_TMP"
		git init -q
		git -c user.email=t@t -c user.name=t commit --allow-empty -q -m init
		git branch -M main
		git checkout -q -b fixbranch
		git -c user.email=t@t -c user.name=t commit --allow-empty -q -m reviewed
	) || return 1
	G_REVIEWED=$(cd "$TEST_TMP" && git rev-parse HEAD)
	(cd "$TEST_TMP" && git -c user.email=t@t -c user.name=t commit --allow-empty -q -m fixes) || return 1
	G_HEAD=$(cd "$TEST_TMP" && git rev-parse HEAD)
}

@test "#2545 GRADUATION: covered ancestor review clears an unreviewed fix HEAD" {
	_grad_repo
	printf '{"sha":"%s","findings":3,"complete":true}\n' "${G_REVIEWED:0:7}" >>"$CR_LOG"
	printf '{"source":"cr","covered_sha":"%s","covers_count":3}\n' "$G_HEAD" >>"$AUDIT"
	run cr_phase2_clean_for_sha "$G_HEAD"
	[ "$status" -eq 0 ] || {
		echo "covered ancestor did not graduate the fix HEAD. output: '$output'"
		return 1
	}
	[[ $output == *"GRADUATED via branch ancestor"* ]] || {
		echo "graduation happened silently — the operator loses the trust signal. output: '$output'"
		return 1
	}
}

@test "#2545 GRADUATION refused when ancestor coverage falls short" {
	_grad_repo
	printf '{"sha":"%s","findings":3,"complete":true}\n' "${G_REVIEWED:0:7}" >>"$CR_LOG"
	printf '{"source":"cr","covered_sha":"%s","covers_count":2}\n' "$G_HEAD" >>"$AUDIT"
	run cr_phase2_clean_for_sha "$G_HEAD"
	[ "$status" -ne 0 ] || {
		echo "2-of-3 coverage graduated — the gap was waved through"
		return 1
	}
	[[ $output == *"coverage is only 2"* ]] || {
		echo "refusal does not name the coverage gap. output: '$output'"
		return 1
	}
}

@test "#2545 GRADUATION refused when the only ancestor row is INCOMPLETE" {
	# A killed run on the ancestor is not evidence — same #2544 rule.
	_grad_repo
	printf '{"sha":"%s","findings":0,"complete":false}\n' "${G_REVIEWED:0:7}" >>"$CR_LOG"
	printf '{"source":"cr","covered_sha":"%s","covers_count":5}\n' "$G_HEAD" >>"$AUDIT"
	run cr_phase2_clean_for_sha "$G_HEAD"
	[ "$status" -ne 0 ] || {
		echo "an INCOMPLETE ancestor row graduated — #2544 laundering via the side door"
		return 1
	}
	[[ $output == *"no COMPLETED CR review"* ]] || {
		echo "expected the standard refusal. output: '$output'"
		return 1
	}
}

@test "#2545 GRADUATION never bypasses a rejected row for HEAD itself" {
	# HEAD HAS a row (incomplete) — something ran and died for THIS sha.
	# A covered ancestor must NOT graduate around it.
	_grad_repo
	printf '{"sha":"%s","findings":2,"complete":true}\n' "${G_REVIEWED:0:7}" >>"$CR_LOG"
	printf '{"sha":"%s","findings":0,"complete":false}\n' "${G_HEAD:0:7}" >>"$CR_LOG"
	printf '{"source":"cr","covered_sha":"%s","covers_count":2}\n' "$G_HEAD" >>"$AUDIT"
	run cr_phase2_clean_for_sha "$G_HEAD"
	[ "$status" -ne 0 ] || {
		echo "a covered ancestor graduated around HEAD's own killed run"
		return 1
	}
	[[ $output == *"missing complete:true"* ]] || {
		echo "expected HEAD's own incomplete-row refusal. output: '$output'"
		return 1
	}
}

@test "#2565 GRADUATION: an EARLIER round's coverage cannot pay a LATER review's debts" {
	# CR-in-CI Major: with a branch-wide sum, records covering round 1's
	# findings satisfied round 2's larger residual. Round 1 under the first
	# branch commit (2 findings, covered 2 — records land under that same
	# commit); round 2 under the child (3 findings, NO coverage). HEAD
	# unreviewed → must refuse, naming the at-or-after gap.
	_grad_repo
	printf '{"sha":"%s","findings":2,"complete":true}\n' "${G_REVIEWED:0:7}" >>"$CR_LOG"
	printf '{"source":"cr","covered_sha":"%s","covers_count":2}\n' "$G_REVIEWED" >>"$AUDIT"
	printf '{"sha":"%s","findings":3,"complete":true}\n' "${G_HEAD:0:7}" >>"$CR_LOG"
	(cd "$TEST_TMP" && git -c user.email=t@t -c user.name=t commit --allow-empty -q -m more-fixes) || return 1
	local head3
	head3=$(cd "$TEST_TMP" && git rev-parse HEAD)
	run cr_phase2_clean_for_sha "$head3"
	[ "$status" -ne 0 ] || {
		echo "round 1's stale coverage paid round 2's uncovered findings"
		return 1
	}
	[[ $output == *"at-or-after coverage is only 0"* ]] || {
		echo "refusal does not show the at-or-after gap. output: '$output'"
		return 1
	}
}

@test "#2565 GRADUATION: coverage recorded at-or-after the reviewed commit still clears" {
	# The converse guard: scoping must not break the legitimate flow —
	# records written while fixing (HEAD at-or-after the review) qualify.
	_grad_repo
	printf '{"sha":"%s","findings":2,"complete":true}\n' "${G_REVIEWED:0:7}" >>"$CR_LOG"
	printf '{"source":"cr","covered_sha":"%s","covers_count":2}\n' "$G_HEAD" >>"$AUDIT"
	run cr_phase2_clean_for_sha "$G_HEAD"
	[ "$status" -eq 0 ] || {
		echo "legitimate at-or-after coverage no longer graduates. output: '$output'"
		return 1
	}
}

# --- coverage belongs to the REVIEW it answers, not just to a sha ------------
# A prove-yourself record carries no review id — only covered_sha (HEAD when it
# was written) and ts. So a fix for review A, recorded AFTER its fix commit B
# landed, carries covered_sha=B: indistinguishable by sha from a fix for B's
# own review. Both ledgers stamp ts from the same `date -u` clock, and a
# record written BEFORE a review ran cannot be answering that review's
# findings, so the timestamps are what tell the two apart.
_row() { # $1 = ts, $2 = short sha, $3 = findings
	printf '{"ts":"%s","sha":"%s","findings":%s,"complete":true}\n' "$1" "$2" "$3" >>"$CR_LOG"
}
_rec() { # $1 = ts, $2 = covered sha, $3 = covers_count
	printf '{"ts":"%s","source":"cr","covered_sha":"%s","covers_count":%s}\n' "$1" "$2" "$3" >>"$AUDIT"
}

@test "GRADUATION: review A's fixes stamped at B do NOT pay review B's findings" {
	# A reviewed (3 findings) → fixed → committed as B → A's 3 fix records
	# written at HEAD=B → B reviewed (2 findings, none fixed) → fix commit C.
	# C has no row, so it graduates on B iff B's findings are covered — and the
	# only records at B were written for A, before B's review existed.
	_grad_repo
	(cd "$TEST_TMP" && git -c user.email=t@t -c user.name=t commit --allow-empty -q -m c) || return 1
	local head3
	head3=$(cd "$TEST_TMP" && git rev-parse HEAD)
	_row 2026-01-01T10:00:00Z "${G_REVIEWED:0:7}" 3
	_rec 2026-01-01T10:30:00Z "$G_HEAD" 3
	_row 2026-01-01T11:00:00Z "${G_HEAD:0:7}" 2
	run cr_phase2_clean_for_sha "$head3"
	[ "$status" -ne 0 ] || {
		echo "review A's records paid review B's findings: $output"
		return 1
	}
	[[ $output == *"at-or-after coverage is only 0"* ]] || {
		echo "refusal does not name the coverage gap. output: '$output'"
		return 1
	}
}

@test "GRADUATION: records written AFTER the ancestor's review still clear it" {
	# The converse: the legitimate flow — review B, fix, record at HEAD=B,
	# commit C — must keep graduating with timestamps in play.
	_grad_repo
	_row 2026-01-01T11:00:00Z "${G_REVIEWED:0:7}" 2
	_rec 2026-01-01T11:20:00Z "$G_REVIEWED" 1
	_rec 2026-01-01T11:25:00Z "$G_HEAD" 1
	run cr_phase2_clean_for_sha "$G_HEAD"
	[ "$status" -eq 0 ] || {
		echo "post-review records no longer graduate: $output"
		return 1
	}
	[[ $output == *"GRADUATED via branch ancestor"* ]] || {
		echo "graduation happened silently. output: '$output'"
		return 1
	}
}

@test "HEAD's own review: records written BEFORE it ran do not count" {
	# Same defect without graduation: B has its own row, and the only records
	# at B are review A's fixes, written before B was reviewed.
	_grad_repo
	_row 2026-01-01T10:00:00Z "${G_REVIEWED:0:7}" 3
	_rec 2026-01-01T10:30:00Z "$G_HEAD" 3
	_row 2026-01-01T11:00:00Z "${G_HEAD:0:7}" 2
	run cr_phase2_clean_for_sha "$G_HEAD"
	[ "$status" -ne 0 ] || {
		echo "records older than HEAD's review cleared its findings"
		return 1
	}
	[ -z "$output" ] # silent-contract: no stdout/stderr leak
	# ...and the same evidence written after the review does clear it.
	_rec 2026-01-01T11:10:00Z "$G_HEAD" 2
	run cr_phase2_clean_for_sha "$G_HEAD"
	[ "$status" -eq 0 ] || {
		echo "post-review records did not clear HEAD's own review"
		return 1
	}
}

@test "a record that cannot be shown to POSTDATE a dated review does not count" {
	# Fail closed: real records always carry ts (the writer has stamped it
	# since v0.1.0), so an absent or mangled one is not evidence — and a
	# record from the very second the review was logged is a tie, not "after".
	# Each record alone covers every finding, so any one of them counting
	# turns this clean.
	_row 2026-01-01T11:00:00Z abc1234 2
	printf '{"source":"cr","covered_sha":"%s","covers_count":2}\n' "$SHA" >>"$AUDIT"
	printf '{"ts":"yesterday","source":"cr","covered_sha":"%s","covers_count":2}\n' "$SHA" >>"$AUDIT"
	_rec 2026-01-01T11:00:00Z "$SHA" 2
	run cr_phase2_clean_for_sha "$SHA"
	[ "$status" -ne 0 ] || {
		echo "a record not provably after the review cleared it"
		return 1
	}
}

@test "a review row with NO ts keeps sha-only scoping (cache-reconcile rows)" {
	# ship-pr-cycle's cache-hit reconcile synthesizes a row without ts. It
	# stands in for a review of identical content, so records already written
	# at this sha may be answering it, and there is no time to order against.
	# Refusing here would re-create the #284 deadlock that row exists to break.
	printf '{"sha":"abc1234","findings":2,"complete":true,"source":"phase2-cache-reconcile"}\n' >>"$CR_LOG"
	# One dated record and one undated: both must still count.
	_rec 2026-01-01T09:00:00Z "$SHA" 1
	printf '{"source":"cr","covered_sha":"%s","covers_count":1}\n' "$SHA" >>"$AUDIT"
	run cr_phase2_clean_for_sha "$SHA"
	[ "$status" -eq 0 ] || {
		echo "a ts-less reconcile row refused records at its own sha"
		return 1
	}
}
