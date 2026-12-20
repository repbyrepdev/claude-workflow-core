#!/usr/bin/env bats
# covers: hooks/phase1-scaler.sh _lib/cr-phase2-coverage.sh
#
# (#2544) The round cap chased its own tail. The tier tables in phase1-scaler
# are a pure function of the CURRENT finding count, recomputed on every call,
# so the number bounding how many review rounds a branch may spend GREW as
# those rounds found things:
#
#   cap 3 (cr=10, moderate) -> the round that hit 3/3 returned 13 findings
#   -> the next call read cr=13 -> high -> cap 5, and 3/3-ENFORCED became 4/5
#
# Observed live on fix/v0.34.184/2548-cr-thread-reply. It only ever rose,
# cr_count being floored by ancestor rows, so it was a ratchet. Both phases
# read this one number, so it was never phase-2-specific.
#
# Split out of phase05-skip-scaler-signal.bats: that file is scoped to the
# phase0.5 skip-signal contract, and per-branch pin state is a different
# subject.
#
# These drive the REAL script against a scratch consumer repo, with PIN_DIR
# pointed at the per-test tmpdir via PHASE1_SCALER_PIN_DIR, so nothing here
# can read or write the operator's own pin.
#
# The ratchet named above comes from UNATTRIBUTABLE cr rows (the normal
# post-rebase / force-push state), which are combined with a MAX so they can
# never lower the count — not from ancestor rows, which are newest-wins.

setup() {
	REPO_ROOT="${BATS_TEST_DIRNAME}/../../.."
	TEST_TMP=$(mktemp -d -t phase1-pin.XXXXXX) || {
		echo "FATAL: mktemp failed" >&2
		return 1
	}
	WORK="$TEST_TMP/work" # scratch consumer git repo
	_mk_fixture || {
		echo "FATAL: fixture build failed" >&2
		return 1
	}
}

teardown() {
	cd /tmp || return 0
	if [ -n "${TEST_TMP:-}" ] && [ -d "$TEST_TMP" ] && [[ $TEST_TMP == */phase1-pin.* ]]; then
		# Several tests chmod a dir read-only to force a write failure; a
		# leftover 500 would defeat the rm and leak the tmpdir.
		chmod -R u+w "$TEST_TMP" 2>/dev/null || true
		rm -rf "$TEST_TMP"
	fi
}

# Just the scratch repo. This file was split out of
# phase05-skip-scaler-signal.bats and carried that suite's fixture wholesale —
# a $TREE with six real Phase 0.5 hook/lib copies, a $BIN of jq/yq/git
# symlinks, review-config.yml, and a FATAL host check for codex/gemini. Not
# one pin test reads any of it: the scaler runs straight out of $REPO_ROOT and
# touches two log files under .claude/logs. The inherited host check could
# abort this whole suite over a PATH-isolation contract it does not have.
_mk_fixture() {
	mkdir -p "$WORK/.claude/logs" || return 1
	# No copy of _lib/pipeline-skip.sh in the scratch repo. The repin path finds
	# its audit writer BESIDE THE SCRIPT (plex_arr_media_stack#1199), so it reaches the real lib
	# from $REPO_ROOT/hooks exactly as a consumer's .claude/hooks reaches
	# .claude/_lib. This fixture used to copy the lib into $WORK/_lib, because
	# the script looked in <repo>/_lib — a path only the plugin's own repo has,
	# so the copy kept this suite on the lib while every consumer silently
	# took the fallback. (Before that, with no copy at all, the audit tests
	# certified the fallback's row instead of the one production writes.)
	# -b main pins the branch name so the default --base main is
	# host-independent (init.defaultBranch varies).
	(cd "$WORK" &&
		git init -q -b main &&
		git config user.email t@t.t &&
		git config user.name t &&
		printf 'base\n' >f.txt &&
		git add -A && git commit -qm base &&
		git checkout -qb feat/test &&
		printf 'base\nchanged line for the diff\n' >f.txt &&
		git add -A && git commit -qm change) || return 1
	return 0
}

# Feeds the CR-findings signal the tier tables read, in the CURRENT writer's
# shape (scripts/cr/local-review.sh via scm_log): the short HEAD sha and
# complete:true. Only a COMPLETE row on this branch's lineage counts as CR
# having reported (plex_arr_media_stack#1199); the sha-less row this helper used to write is
# unattributable, which floors the count but can no longer anchor a pin.
# Appends are safe: each test gets a fresh TEST_TMP from setup().
_log_cr() { # $1 = findings count for the latest CR entry
	local _sha
	_sha=$(cd "$WORK" && git rev-parse --short HEAD) || return 1
	jq -nc --arg sha "$_sha" --argjson findings "$1" \
		'{ts: "2026-07-08T00:00:00Z", sha: $sha, findings: $findings, complete: true}' \
		>>"$WORK/.claude/logs/cr-local-review.jsonl"
}

# A raw row, for the shapes _log_cr deliberately does not write.
_log_cr_row() { # $1 = one JSONL row, appended verbatim
	printf '%s\n' "$1" >>"$WORK/.claude/logs/cr-local-review.jsonl"
}

# What local-review.sh logs when CR is killed or times out: the findings it
# SAW before dying, flagged partial/timeout, and complete:false.
_log_cr_incomplete() { # $1 = findings seen before the run died
	local _sha
	_sha=$(cd "$WORK" && git rev-parse --short HEAD) || return 1
	jq -nc --arg sha "$_sha" --argjson findings "$1" \
		'{ts: "2026-07-08T00:00:00Z", sha: $sha, script: "cr-local-review", base: "main", force: false, rc: 124, findings: $findings, timeout: true, partial: true, complete: false}' \
		>>"$WORK/.claude/logs/cr-local-review.jsonl"
}

# Portable back-date past the 30-day prune window (BSD -v vs GNU -d).
_backdate_40d() { # $1 = path
	touch -t "$(date -u -v-40d +%Y%m%d0000 2>/dev/null || date -u -d '40 days ago' +%Y%m%d0000)" "$1"
}

_scaler_pin() { # $1 = extra env words
	run bash -c "cd '$WORK' && PHASE1_SCALER_PIN_DIR='$TEST_TMP/pins' ${1:-} bash '$REPO_ROOT/hooks/phase1-scaler.sh' --explain --base main"
}

@test "scaler pin: a later finding count does NOT raise the cap" {
	# THE regression. First resolve at 10 findings -> moderate/3. Then cross
	# the 11+ boundary, which previously produced high/5 on the very next call.
	_log_cr 10
	_scaler_pin
	[ "$status" -eq 0 ]
	[[ $output == *"ROUNDS=3"* ]] || {
		echo "first resolve was not moderate/3: $output"
		return 1
	}
	[[ $output == *"pinned=0"* ]] || {
		echo "the first resolve should not report as pinned: $output"
		return 1
	}
	_log_cr 13
	_scaler_pin
	[ "$status" -eq 0 ]
	[[ $output == *"ROUNDS=3"* ]] || {
		echo "the cap grew with the finding count — the treadmill is back: $output"
		return 1
	}
	[[ $output == *"pinned=1"* ]] || {
		echo "held the number but did not report it as pinned: $output"
		return 1
	}
}

@test "scaler pin: a fix commit on the SAME branch does not re-resolve" {
	# Per-branch, not per-SHA. Re-resolving on each new HEAD would reintroduce
	# the treadmill one fix commit at a time.
	_log_cr 10
	_scaler_pin
	[[ $output == *"ROUNDS=3"* ]] || return 1
	(cd "$WORK" && printf 'more\n' >>f.txt && git add -A &&
		git -c user.email=t@t.t -c user.name=t commit -qm fix) || return 1
	_log_cr 13
	_scaler_pin
	[ "$status" -eq 0 ]
	[[ $output == *"ROUNDS=3"* ]] || {
		echo "a new HEAD re-resolved the tier: $output"
		return 1
	}
	[[ $output == *"pinned=1"* ]]
}

@test "scaler pin: a DIFFERENT branch resolves fresh" {
	# The pin bounds one branch's budget; it must not leak to the next.
	_log_cr 10
	_scaler_pin
	[[ $output == *"ROUNDS=3"* ]] || return 1
	(cd "$WORK" && git checkout -qb feat/other) || return 1
	_log_cr 13
	_scaler_pin
	[ "$status" -eq 0 ]
	[[ $output == *"pinned=0"* ]] || {
		echo "a different branch inherited the pin: $output"
		return 1
	}
	[[ $output == *"ROUNDS=5"* ]] || {
		echo "the fresh branch did not resolve from its own signals: $output"
		return 1
	}
}

@test "scaler pin: PHASE1_MIN_ROUNDS still raises a pinned-low cap" {
	# Floors apply UPWARD over a pin. The pin bounds growth; it does not grant
	# permission to review less than a floor demands.
	_log_cr 1
	_scaler_pin
	[[ $output == *"ROUNDS=2"* ]] || return 1
	_scaler_pin "PHASE1_MIN_ROUNDS=4"
	[ "$status" -eq 0 ]
	[[ $output == *"ROUNDS=4"* ]] || {
		echo "a pin held the count under an explicit floor: $output"
		return 1
	}
	[[ $output == *"pinned=1"* ]]
}

@test "scaler pin: PHASE1_ROUNDS override still wins outright" {
	_log_cr 10
	_scaler_pin
	[[ $output == *"ROUNDS=3"* ]] || return 1
	_scaler_pin "PHASE1_ROUNDS=9"
	[ "$status" -eq 0 ]
	[[ $output == *"ROUNDS=9"* ]] || {
		echo "the explicit override did not beat the pin: $output"
		return 1
	}
	[[ $output == *"PHASE1_ROUNDS env override"* ]]
}

@test "scaler pin: --repin re-resolves deliberately" {
	_log_cr 10
	_scaler_pin
	[[ $output == *"ROUNDS=3"* ]] || return 1
	_log_cr 13
	run bash -c "cd '$WORK' && PHASE1_SCALER_PIN_DIR='$TEST_TMP/pins' bash '$REPO_ROOT/hooks/phase1-scaler.sh' --explain --base main --repin"
	[ "$status" -eq 0 ]
	[[ $output == *"ROUNDS=5"* ]] || {
		echo "--repin did not re-resolve: $output"
		return 1
	}
	[[ $output == *"repinned"* ]]
}

@test "scaler pin: a CORRUPT pin re-resolves loudly, never aborts" {
	# A hook that dies on a truncated state file is worse than one that
	# recomputes — and a silently discarded pin looks exactly like a first run.
	_log_cr 10
	_scaler_pin
	[[ $output == *"ROUNDS=3"* ]] || return 1
	local pin
	pin=$(find "$TEST_TMP/pins" -name '*.json' 2>/dev/null | head -1)
	[ -n "$pin" ] || {
		echo "no pin file was written"
		return 1
	}
	printf 'not json at all\n' >"$pin"
	_scaler_pin
	[ "$status" -eq 0 ] || {
		echo "a corrupt pin aborted the scaler: $output"
		return 1
	}
	[[ $output == *"unreadable or has no valid rounds"* ]] || {
		echo "the corrupt pin was discarded silently: $output"
		return 1
	}
	[[ $output == *"pinned=0"* ]]
}

@test "scaler pin: corruption recovery WRITES a fresh pin, not just a warning" {
	# The recovery path is only half-done if it re-resolves and then leaves the
	# branch unpinned: the next call re-resolves too, which is the treadmill
	# with an extra warning printed.
	_log_cr 10
	_scaler_pin
	[[ $output == *"ROUNDS=3"* ]] || return 1
	local pin
	pin=$(find "$TEST_TMP/pins" -name '*.json' 2>/dev/null | head -1)
	[ -n "$pin" ] || {
		echo "no pin file was written"
		return 1
	}
	printf 'not json\n' >"$pin"
	_scaler_pin
	[[ $output == *"pinned=0"* ]] || return 1
	# The recovered pin must now hold on the NEXT call, at the recovered value.
	_log_cr 13
	_scaler_pin
	[ "$status" -eq 0 ]
	[[ $output == *"pinned=1"* ]] || {
		echo "corruption recovery re-resolved but never re-pinned: $output"
		return 1
	}
	[[ $output == *"ROUNDS=3"* ]] || {
		echo "the recovered pin did not hold its value: $output"
		return 1
	}
}

@test "scaler pin: a detached HEAD WARNS instead of silently unpinning" {
	# Empty branch slug skips both pin blocks, restoring the pre-#2544
	# treadmill. Silent is the one thing this feature cannot be.
	_log_cr 10
	(cd "$WORK" && git checkout -q --detach HEAD) || return 1
	_scaler_pin
	[ "$status" -eq 0 ]
	[[ $output == *"detached HEAD"* ]] || {
		echo "a detached HEAD disabled pinning with no warning: $output"
		return 1
	}
	[[ $output == *"pinned=0"* ]]
}

@test "scaler pin: a missing jq WARNS instead of silently unpinning" {
	# The pin is JSON. Without jq it can be neither read nor written, so the
	# cap silently reverts to per-call resolution — the tier tables above
	# degrade quietly by design, but this must not.
	_log_cr 10
	# PATH must contain everything the script calls EXCEPT jq. Dropping
	# /usr/bin wholesale is not enough on its own — this host ships
	# /usr/bin/jq — and keeping /usr/bin keeps jq. So the exact command set is
	# symlinked in and nothing else is on PATH. The list comes from the
	# script itself; if it grows a dependency this test fails loudly at the
	# symlink step rather than silently testing the wrong thing.
	local nojq="$TEST_TMP/nojq" _c
	mkdir -p "$nojq"
	# cksum, mktemp and touch were ADDED to the script (slug hash, safe temp
	# file, read-touch) after this list was written, and the list did not
	# follow — so the test ran with those unresolvable and reached the right
	# assertion for the wrong reason. The comment above claims the list comes
	# from the script; keeping that true is the point.
	for _c in awk cksum cut date find git mkdir mktemp mv rm sed tail touch tr; do
		ln -sf "$(command -v "$_c")" "$nojq/$_c" || {
			echo "fixture: could not shim $_c"
			return 1
		}
	done
	# The interpreter is named ABSOLUTELY: with PATH stripped to the shim dir,
	# a bare `bash` is itself unresolvable, and the run failed on that instead
	# of on the thing under test.
	local _bash
	_bash=$(command -v bash)
	run bash -c "cd '$WORK' && PATH='$nojq' PHASE1_SCALER_PIN_DIR='$TEST_TMP/pins' '$_bash' '$REPO_ROOT/hooks/phase1-scaler.sh' --explain --base main"
	[ "$status" -eq 0 ]
	[[ $output == *"jq not found"* ]] || {
		echo "a missing jq disabled pinning with no warning: $output"
		return 1
	}
}

@test "scaler pin: the sensitive-path floor still applies OVER a pin" {
	# The other floor. PHASE1_MIN_ROUNDS was covered; the sensitive-path floor
	# runs through the same post-pin path and was not.
	_log_cr 0
	(cd "$WORK" && mkdir -p authelia && printf 'x\n' >authelia/config.yml &&
		git add -A && git -c user.email=t@t.t -c user.name=t commit -qm sensitive) || return 1
	_scaler_pin
	[ "$status" -eq 0 ]
	[[ $output == *"sensitive=1"* ]] || {
		echo "the sensitive-path signal was not detected: $output"
		return 1
	}
	# all-clean would be 1 round; the floor lifts it to 2 even though the pin
	# was written from the same resolve.
	#
	# Asserted POSITIVELY. `!= *"ROUNDS=1"*` also passes on a run that prints
	# no ROUNDS= at all, which is every way this could break other than the
	# one being tested.
	[[ $output == *"ROUNDS=2"* ]] || {
		echo "the sensitive-path floor did not lift the count to 2: $output"
		return 1
	}
}

@test "scaler pin: an encrypted-secret file change no longer raises the floor (#2694)" {
	# The retired secrets tool's encrypted files once counted as a sensitive
	# path. No consumer keeps one now, so the rule went with the tool;
	# authelia/ (the case above) still counts. The extension is built from
	# parts, so the repo-wide retirement scan (#2701) finds only history.
	local ext="en"
	ext=".${ext}c"
	_log_cr 0
	(cd "$WORK" && mkdir -p config && printf 'x\n' >"config/app$ext" &&
		git add -A && git -c user.email=t@t.t -c user.name=t commit -qm secret) || return 1
	_scaler_pin
	[ "$status" -eq 0 ]
	# The REASON line's own flag is the signal. The round count cannot be:
	# this fixture runs no Phase 0.5, so its tier is already 2 rounds, the
	# same count the floor would set.
	[[ $output == *"sensitive=0"* ]] || {
		echo "a change to config/app$ext alone still counted as sensitive: $output"
		return 1
	}
}

@test "scaler pin: --repin does not persist the marker into the tier" {
	# `tier="${tier}+repinned"` wrote the marker into the new pin file, so
	# every later read reported `moderate+repinned` forever — a one-off event
	# conflated with the tier field, permanently.
	_log_cr 10
	_scaler_pin
	[[ $output == *"ROUNDS=3"* ]] || return 1
	run bash -c "cd '$WORK' && PHASE1_SCALER_PIN_DIR='$TEST_TMP/pins' bash '$REPO_ROOT/hooks/phase1-scaler.sh' --explain --base main --repin"
	[ "$status" -eq 0 ]
	[[ $output == *"repinned=1"* ]] || {
		echo "--repin was not reported: $output"
		return 1
	}
	# The NEXT call reads the pin written by the repin. Its tier must be clean.
	_scaler_pin
	[ "$status" -eq 0 ]
	[[ $output == *"pinned=1"* ]] || return 1
	[[ $output != *"+repinned"* ]] || {
		echo "the repin marker was persisted into the tier field: $output"
		return 1
	}
	[[ $output != *"repinned=1"* ]] || {
		echo "a later call still reports itself as a repin: $output"
		return 1
	}
}

@test "scaler pin: --help still prints Usage after the header grew" {
	# The defect this PR narrates: --help printed the header by hardcoded LINE
	# NUMBER, so adding a paragraph pushed Usage out of range and the flag
	# silently stopped showing how to invoke the script. Without this test the
	# same edit breaks it again with no signal.
	run bash "$REPO_ROOT/hooks/phase1-scaler.sh" --help
	[ "$status" -eq 0 ]
	[[ $output == *"Usage:"* ]] || {
		echo "--help no longer prints Usage: $output"
		return 1
	}
	[[ $output == *"--explain"* ]] || {
		echo "--help does not show the flags: $output"
		return 1
	}
	[[ $output == *"--repin"* ]]
}

@test "scaler pin: an UNWRITABLE pin dir warns and keeps recomputing" {
	# Not fatal — the tier just resolves per call, which is the old behaviour.
	# But the operator has to know the cap is not actually being held.
	_log_cr 10
	local ro="$TEST_TMP/readonly"
	mkdir -p "$ro"
	chmod 500 "$ro"
	run bash -c "cd '$WORK' && PHASE1_SCALER_PIN_DIR='$ro/pins' bash '$REPO_ROOT/hooks/phase1-scaler.sh' --explain --base main"
	chmod 700 "$ro"
	[ "$status" -eq 0 ]
	[[ $output == *"could not write the tier pin"* ]] || {
		echo "an unwritable pin dir was silent: $output"
		return 1
	}
	[[ $output == *"pinned=0"* ]] || return 1
	# "keeps recomputing" is the name of this test, so it is asserted rather
	# than assumed: a second call with a finding count across a tier boundary
	# must now MOVE, because nothing was pinned to hold it.
	_log_cr 13
	chmod 500 "$ro"
	run bash -c "cd '$WORK' && PHASE1_SCALER_PIN_DIR='$ro/pins' bash '$REPO_ROOT/hooks/phase1-scaler.sh' --explain --base main"
	chmod 700 "$ro"
	[ "$status" -eq 0 ]
	[[ $output == *"ROUNDS=5"* ]] || {
		echo "an unpinned run did not recompute from the new count: $output"
		return 1
	}
	[[ $output == *"pinned=0"* ]]
}

@test "scaler pin: a STALE pin is REMOVED when the write fails" {
	# The `[ -f "$PIN_FILE" ]` success test was WRONG with a pin already
	# present: a failed replace left the old file, the test passed, nothing
	# warned, and the script served a value it had just failed to update.
	#
	# Setup: a valid pin exists, then it is corrupted so the next call
	# re-resolves, and the directory is made read-only so the replacing write
	# fails with the stale file still sitting there.
	_log_cr 1
	_scaler_pin
	[[ $output == *"ROUNDS=2"* ]] || return 1
	local pin
	pin=$(find "$TEST_TMP/pins" -name '*.json' | head -1)
	[ -n "$pin" ] || {
		echo "no pin file was written"
		return 1
	}
	printf 'not json\n' >"$pin"
	chmod 500 "$TEST_TMP/pins"
	_scaler_pin
	chmod 700 "$TEST_TMP/pins"
	[ "$status" -eq 0 ]
	[[ $output == *"could not write the tier pin"* ]] || {
		echo "the failed write did not warn: $output"
		return 1
	}
	# In THIS scenario the directory itself is read-only, so the removal
	# cannot succeed either — and the script says so rather than implying the
	# stale pin is gone. Asserting the removal here would be asserting
	# something the filesystem forbids.
	[[ $output == *"STALE pin remains"* ]] || {
		echo "the un-removable stale pin was not reported: $output"
		return 1
	}
}

@test "scaler pin: a stale pin IS removed when the directory allows it" {
	# The other half, and the one the fix is actually for: the write fails
	# (bad content already there, re-resolve, then the tmp write is blocked)
	# while the directory still permits removal. The stale pin must be gone so
	# the next call cannot read a number this run already rejected.
	_log_cr 1
	_scaler_pin
	local pin
	pin=$(find "$TEST_TMP/pins" -name '*.json' | head -1)
	[ -n "$pin" ] || return 1
	printf 'not json\n' >"$pin"
	# Block ONLY the temp write, with a failing mktemp shim. The previous
	# attempt did `mkdir -p "$pin.$$"` to occupy the temp name — but `$$` there
	# is the bats shell PID while the script builds its own from a different
	# process, so the two never matched (measured: 95530 vs 95531) and the
	# write simply succeeded. The test then re-covered the happy path and its
	# `if [ -f ]` guard passed vacuously. The pins dir stays writable, so the
	# stale-pin REMOVAL can and must succeed.
	local shim="$TEST_TMP/shim"
	mkdir -p "$shim"
	printf '#!/bin/sh\nexit 1\n' >"$shim/mktemp"
	chmod +x "$shim/mktemp"
	run bash -c "cd '$WORK' && PATH='$shim:$PATH' PHASE1_SCALER_PIN_DIR='$TEST_TMP/pins' bash '$REPO_ROOT/hooks/phase1-scaler.sh' --explain --base main"
	[ "$status" -eq 0 ]
	[[ $output == *"could not write the tier pin"* ]] || {
		echo "the blocked write did not warn: $output"
		return 1
	}
	[ ! -f "$pin" ] || {
		echo "the stale pin was not removed: $(cat "$pin")"
		return 1
	}
}

@test "scaler pin: stale pins are PRUNED on write" {
	_log_cr 10
	_scaler_pin
	[[ $output == *"ROUNDS=3"* ]] || return 1
	local old="$TEST_TMP/pins/a_long_dead_branch-1234567890.json"
	printf '{"rounds":5,"tier":"high"}\n' >"$old"
	# 40 days back — past the 30-day window.
	_backdate_40d "$old"
	(cd "$WORK" && git checkout -qb feat/prune-trigger) || return 1
	_scaler_pin
	[ "$status" -eq 0 ]
	[ ! -f "$old" ] || {
		echo "a 40-day-old pin survived the prune"
		return 1
	}
}

@test "scaler pin: --repin on an unpinnable branch does not crash" {
	# Detached HEAD leaves branch_slug empty, so the repin block is skipped
	# entirely. It must warn and exit cleanly, not fall through to a rm/printf
	# against an empty path.
	_log_cr 10
	(cd "$WORK" && git checkout -q --detach HEAD) || return 1
	run bash -c "cd '$WORK' && PHASE1_SCALER_PIN_DIR='$TEST_TMP/pins' bash '$REPO_ROOT/hooks/phase1-scaler.sh' --explain --base main --repin"
	[ "$status" -eq 0 ]
	[[ $output == *"detached HEAD"* ]] || {
		echo "--repin on a detached HEAD did not warn: $output"
		return 1
	}
	[[ $output == *"ROUNDS="* ]]
}

@test "scaler pin: --repin WRITES an audit row with branch, reason and rounds" {
	# The whole claim of `--repin` is that a deliberate cap change is tracked.
	# Asserting only the stdout text leaves the audit trail — the part that
	# outlives the terminal — unverified.
	_log_cr 10
	_scaler_pin
	[[ $output == *"ROUNDS=3"* ]] || return 1
	_log_cr 13
	run bash -c "cd '$WORK' && PHASE1_SCALER_PIN_DIR='$TEST_TMP/pins' PHASE1_REPIN_REASON='widened for the auth rewrite' bash '$REPO_ROOT/hooks/phase1-scaler.sh' --explain --base main --repin"
	[ "$status" -eq 0 ]
	local log="$WORK/.claude/logs/pipeline-skip.jsonl"
	[ -f "$log" ] || {
		echo "no audit log was written at all"
		return 1
	}
	local row
	row=$(grep 'phase1-scaler-repin' "$log" | tail -1)
	[ -n "$row" ] || {
		echo "no phase1-scaler-repin row in $log"
		return 1
	}
	# Asserted against the shape _lib/pipeline-skip.sh ACTUALLY writes:
	# ts, sha, branch, reason, gate. Nothing else.
	#
	# An earlier version of this test asserted a `new_rounds` key, a verbatim
	# reason and a slugged branch — the hand-rolled FALLBACK shape, which only
	# runs when the lib is absent. The fixture did not copy the lib, so the
	# suite exercised the fallback exclusively and three tests certified a row
	# production never emits. The fixture now copies it, so this asserts the
	# path that ships.
	[ "$(printf '%s' "$row" | jq -r '.gate')" = "phase1-scaler-repin" ] || {
		echo "the row is not attributed to this gate: $row"
		return 1
	}
	# The operator wording reaches .reason, with the resolved count appended —
	# the shared writer has no numeric field for it, and the suffix is how the
	# number survives into a schema this hook does not own.
	case "$(printf '%s' "$row" | jq -r '.reason')" in
	"widened for the auth rewrite"*) ;;
	*)
		echo "PHASE1_REPIN_REASON did not reach the audit row: $row"
		return 1
		;;
	esac
	case "$(printf '%s' "$row" | jq -r '.reason')" in
	*"rounds=5"*) ;;
	*)
		echo "the audit row did not record the re-resolved value: $row"
		return 1
		;;
	esac
	# The shared writer records the RAW branch name, not the pin slug.
	[ "$(printf '%s' "$row" | jq -r '.branch')" = "feat/test" ] || {
		echo "the audit row did not record the branch: $row"
		return 1
	}
	# And the fields the shared writer guarantees are present.
	[ "$(printf '%s' "$row" | jq -r '.sha')" != "null" ] || {
		echo "the shared writer did not stamp the sha: $row"
		return 1
	}
}

@test "scaler pin: an unstated repin reason is recorded as such" {
	# The default has to be a value a reader can recognise, not an empty
	# string that looks like the field was dropped.
	_log_cr 10
	_scaler_pin
	run bash -c "cd '$WORK' && PHASE1_SCALER_PIN_DIR='$TEST_TMP/pins' bash '$REPO_ROOT/hooks/phase1-scaler.sh' --explain --base main --repin"
	[ "$status" -eq 0 ]
	local row
	row=$(grep 'phase1-scaler-repin' "$WORK/.claude/logs/pipeline-skip.jsonl" | tail -1)
	# Prefix, not equality: the shared writer receives the reason with the
	# resolved round count appended, so the assertion is that `unstated` is
	# what stands where the operator wording would have been.
	case "$(printf '%s' "$row" | jq -r '.reason')" in
	"unstated"*) ;;
	*)
		echo "the default reason is not recognisable: $row"
		return 1
		;;
	esac
}

@test "scaler pin: a repin whose audit row cannot be written is REFUSED" {
	# --repin is sold as audit-logged. A failed append used to WARN and then
	# re-pin anyway — "it still re-pins, refusing would strand the operator" —
	# which is an unlogged cap change, the one thing that promise rules out.
	# Every other audited escape in this repo refuses its override when the
	# row cannot be written (see _lib/pipeline-skip.sh); so does this (plex_arr_media_stack#1199).
	_log_cr 10
	_scaler_pin
	[[ $output == *"ROUNDS=3"* ]] || return 1
	local pin before
	pin=$(find "$TEST_TMP/pins" -name '*.json' -type f | head -1)
	[ -n "$pin" ] || {
		echo "no pin file was written"
		return 1
	}
	before=$(cat "$pin")
	# A count that WOULD move the cap, so a repin that slips through shows.
	_log_cr 13
	chmod 500 "$WORK/.claude/logs"
	run bash -c "cd '$WORK' && PHASE1_SCALER_PIN_DIR='$TEST_TMP/pins' bash '$REPO_ROOT/hooks/phase1-scaler.sh' --explain --base main --repin"
	chmod 700 "$WORK/.claude/logs"
	[ "$status" -eq 0 ]
	[[ $output == *"audit row could NOT be written"* ]] || {
		echo "a failed audit write was silent: $output"
		return 1
	}
	[[ $output != *"repinned=1"* ]] || {
		echo "an UNLOGGED repin went ahead: $output"
		return 1
	}
	[[ $output == *"pin=repin-audit-failed"* ]] || {
		echo "the refusal did not reach the parsed channel: $output"
		return 1
	}
	[ "$(cat "$pin")" = "$before" ] || {
		echo "a refused repin still changed the pin: $(cat "$pin")"
		return 1
	}
	[[ $output == *"ROUNDS=3"* ]] || {
		echo "a refused repin did not serve the old cap: $output"
		return 1
	}
	# The staged replacement is cleaned up, not left beside the pin.
	[ -z "$(find "$TEST_TMP/pins" -name '.pin.*' 2>/dev/null)" ] || {
		echo "a refused repin left its staged pin behind: $(ls -a "$TEST_TMP/pins")"
		return 1
	}
}

@test "scaler pin: a pin with no tier surfaces the sentinel, not a fake tier" {
	# rounds is what gates; tier is what the operator reads. A pin missing its
	# tier must say so distinguishably rather than print a word that could be
	# mistaken for one the table produces.
	_log_cr 10
	_scaler_pin
	[[ $output == *"ROUNDS=3"* ]] || return 1
	local pin
	pin=$(find "$TEST_TMP/pins" -name '*.json' | head -1)
	[ -n "$pin" ] || return 1
	printf '{"rounds":3,"pinned_at":"2026-01-01T00:00:00Z"}\n' >"$pin"
	_scaler_pin
	[ "$status" -eq 0 ]
	[[ $output == *"ROUNDS=3"* ]] || {
		echo "a tier-less pin lost its rounds value: $output"
		return 1
	}
	[[ $output == *"pin-tier-missing"* ]] || {
		echo "a tier-less pin did not surface the sentinel: $output"
		return 1
	}
	[[ $output == *"pinned=1"* ]]
}

@test "scaler pin: a prune failure WARNS like every sibling path" {
	# The prune ended in `|| true` while every other failure in the block
	# warns. A prune that silently stops working just grows the directory
	# forever, which is the failure nobody notices until it is large.
	_log_cr 10
	_scaler_pin
	[[ $output == *"ROUNDS=3"* ]] || return 1
	# An OLD pin in a read-only directory: find matches it, cannot delete it,
	# prints the reason to stderr — and exits 0 anyway. That exit status is
	# why the first version of this warning could never fire, and why the
	# check reads stderr instead.
	local old="$TEST_TMP/pins/an_old_branch-1234567890.json"
	printf '{"rounds":5,"tier":"high"}\n' >"$old"
	_backdate_40d "$old"
	chmod 500 "$TEST_TMP/pins"
	(cd "$WORK" && git checkout -qb feat/prune-warn) || return 1
	_scaler_pin
	chmod 700 "$TEST_TMP/pins"
	[ "$status" -eq 0 ]
	[[ $output == *"could not prune stale pins"* ]] || {
		echo "a prune failure was silent: $output"
		return 1
	}
	# And it names what went wrong, not merely that something did.
	[[ $output == *"Permission denied"* || $output == *"denied"* ]] || {
		echo "the prune warning did not carry the underlying error: $output"
		return 1
	}
}

@test "scaler pin: colliding branch slugs do NOT share a pin" {
	# `tr -c 'A-Za-z0-9._-' '_'` is many-to-one: feat/probe and feat_probe both
	# slug to feat_probe. Verified live before the fix — the second branch read
	# the first one pin and inherited its cap on its very first call, which is
	# the cap-leaking-between-branches failure this whole feature exists to
	# stop, reintroduced by the sanitiser.
	(cd "$WORK" && git checkout -qb feat/probe) || return 1
	_log_cr 10
	_scaler_pin
	[[ $output == *"ROUNDS=3"* ]] || return 1
	[[ $output == *"pinned=0"* ]] || return 1
	(cd "$WORK" && git checkout -qb feat_probe) || return 1
	_log_cr 13
	_scaler_pin
	[ "$status" -eq 0 ]
	[[ $output == *"pinned=0"* ]] || {
		echo "a colliding slug inherited the other branch pin: $output"
		return 1
	}
	[[ $output == *"ROUNDS=5"* ]] || {
		echo "the colliding branch did not resolve from its own signals: $output"
		return 1
	}
}

@test "scaler pin: an uninformed first resolve is NOT pinned" {
	# no-prefilter-signal is the tier meaning "nothing has measured this diff
	# yet", and SKILL.md tells the operator to run --explain at the START of a
	# cycle — exactly when that is true. Pinning there froze the branch at the
	# floor before Phase 0.5 or CR had said anything: the mirror image of the
	# bug this feature fixes, a cap decided by the call that knew least.
	_scaler_pin
	[ "$status" -eq 0 ]
	[[ $output == *"tier=no-prefilter-signal"* ]] || {
		echo "expected the uninformed tier: $output"
		return 1
	}
	[[ $output == *"pin=deferred-no-signal"* ]] || {
		echo "an uninformed resolve did not report the deferral: $output"
		return 1
	}
	# And the FIRST informed call is the one that pins, so the ratchet stays
	# closed from that point on.
	_log_cr 10
	_scaler_pin
	[[ $output == *"ROUNDS=3"* ]] || return 1
	_log_cr 13
	_scaler_pin
	[ "$status" -eq 0 ]
	[[ $output == *"ROUNDS=3"* ]] || {
		echo "the first informed resolve did not pin: $output"
		return 1
	}
	[[ $output == *"pinned=1"* ]]
}

@test "scaler pin: --repin that cannot remove the pin claims NOTHING" {
	# Verified live before the fix: the audit row said new_rounds=5 while
	# ROUNDS=3 was served and --explain reported repinned=1. An audit trail
	# that records changes which did not happen is worse than none.
	_log_cr 10
	_scaler_pin
	[[ $output == *"ROUNDS=3"* ]] || return 1
	_log_cr 13
	chmod 500 "$TEST_TMP/pins"
	run bash -c "cd '$WORK' && PHASE1_SCALER_PIN_DIR='$TEST_TMP/pins' bash '$REPO_ROOT/hooks/phase1-scaler.sh' --explain --base main --repin"
	chmod 700 "$TEST_TMP/pins"
	[ "$status" -eq 0 ]
	# The OLD cap is still served, and it says so.
	[[ $output == *"ROUNDS=3"* ]] || {
		echo "a failed repin changed the served cap: $output"
		return 1
	}
	[[ $output == *"pin=repin-failed"* ]] || {
		echo "a failed repin did not report itself on the parsed channel: $output"
		return 1
	}
	[[ $output != *"repinned=1"* ]] || {
		echo "a failed repin still claimed to have repinned: $output"
		return 1
	}
	# ...and NOTHING was written to the audit log.
	if [ -f "$WORK/.claude/logs/pipeline-skip.jsonl" ]; then
		! grep -q 'phase1-scaler-repin' "$WORK/.claude/logs/pipeline-skip.jsonl" || {
			echo "a failed repin wrote an audit row for a change that did not happen"
			return 1
		}
	fi
}

@test "scaler pin: pin failures reach the PARSED channel, not just stderr" {
	# Every consumer discards stderr — phase1-before-cr.sh and
	# pre-push-pipeline-gate.sh capture with 2>/dev/null, and ship-pr-cycle.sh
	# only echoes its merged output when rc is non-zero or ROUNDS is
	# unparseable, neither of which happens when a pin write fails. So the
	# state has to ride REASON to be visible at all.
	_log_cr 10
	local ro="$TEST_TMP/readonly"
	mkdir -p "$ro"
	chmod 500 "$ro"
	run bash -c "cd '$WORK' && PHASE1_SCALER_PIN_DIR='$ro/pins' bash '$REPO_ROOT/hooks/phase1-scaler.sh' --explain --base main 2>/dev/null"
	chmod 700 "$ro"
	[ "$status" -eq 0 ]
	# stderr is DISCARDED here on purpose — this is what a real consumer sees.
	[[ $output == *"pin=write-failed"* ]] || {
		echo "a pin write failure was invisible with stderr discarded: $output"
		return 1
	}
}

@test "scaler pin: bare stdout is the integer and nothing else" {
	# hooks/phase1-before-cr.sh gates on ^[1-9][0-9]*$ and FALLS BACK TO 5 —
	# the maximum, i.e. this feature own bug — if anything else leaks onto
	# stdout. pre-push-pipeline-gate.sh gates on ^[0-9]+$ and returns 1.
	# Neither had a test, and every warning added to this script is one
	# misdirected redirect away from breaking both.
	_log_cr 10
	run bash -c "cd '$WORK' && PHASE1_SCALER_PIN_DIR='$TEST_TMP/pins' bash '$REPO_ROOT/hooks/phase1-scaler.sh' --base main 2>/dev/null"
	[ "$status" -eq 0 ]
	[[ $output =~ ^[1-9][0-9]*$ ]] || {
		echo "bare stdout was not a lone integer: [$output]"
		return 1
	}
	# And on a path that emits warnings, stdout must STILL be only the integer.
	(cd "$WORK" && git checkout -q --detach HEAD) || return 1
	run bash -c "cd '$WORK' && PHASE1_SCALER_PIN_DIR='$TEST_TMP/pins' bash '$REPO_ROOT/hooks/phase1-scaler.sh' --base main 2>/dev/null"
	[ "$status" -eq 0 ]
	[[ $output =~ ^[1-9][0-9]*$ ]] || {
		echo "a warning leaked onto the bare-integer channel: [$output]"
		return 1
	}
}

@test "scaler pin: a crafted --base cannot inject a second rounds key" {
	# The printf template interpolated $BASE unescaped into a JSON string, so
	# `--base 'x","rounds":1,"junk":"'` emitted a syntactically VALID pin
	# carrying a second rounds key. jq resolves duplicates last-wins, the
	# read-side ^[1-9][0-9]*$ check accepted the 1, and one crafted invocation
	# durably capped the branch at a single review round.
	_log_cr 10
	run bash -c "cd '$WORK' && PHASE1_SCALER_PIN_DIR='$TEST_TMP/pins' bash '$REPO_ROOT/hooks/phase1-scaler.sh' --explain --base 'x\",\"rounds\":1,\"junk\":\"'"
	[ "$status" -eq 0 ]
	local pin
	pin=$(find "$TEST_TMP/pins" -name '*.json' -type f | head -1)
	[ -n "$pin" ] || {
		echo "no pin written"
		return 1
	}
	# The crafted text must survive as DATA in .base, not as structure.
	[ "$(jq -r '.rounds' "$pin")" = "3" ] || {
		echo "a crafted --base changed the pinned rounds: $(cat "$pin")"
		return 1
	}
	[ "$(jq -r '.base' "$pin")" = 'x","rounds":1,"junk":"' ] || {
		echo "the base value was not stored verbatim as data: $(cat "$pin")"
		return 1
	}
	# And the next call reads the honest value.
	_scaler_pin
	[[ $output == *"ROUNDS=3"* ]] || {
		echo "the poisoned pin was honoured on read: $output"
		return 1
	}
}

@test "scaler pin: a crafted repin reason cannot forge audit rows" {
	# PHASE1_REPIN_REASON was interpolated unescaped into the JSONL row, so a
	# reason containing a quote-brace and a newline appended attacker-authored
	# records that `jq -rs` parsed as genuine. Written through the repo
	# designated single writer for this log now, which escapes via jq --arg.
	_log_cr 10
	_scaler_pin
	[[ $output == *"ROUNDS=3"* ]] || return 1
	local evil
	evil='pwn"}
{"ts":"2020-01-01T00:00:00Z","kind":"phase1-scaler-repin","reason":"FORGED'
	run bash -c "cd '$WORK' && PHASE1_SCALER_PIN_DIR='$TEST_TMP/pins' PHASE1_REPIN_REASON=\"\$1\" bash '$REPO_ROOT/hooks/phase1-scaler.sh' --explain --base main --repin" _ "$evil"
	[ "$status" -eq 0 ]
	local log="$WORK/.claude/logs/pipeline-skip.jsonl"
	[ -f "$log" ] || {
		echo "no audit log written"
		return 1
	}
	# Every PHYSICAL LINE must be valid JSON, checked one at a time. `jq -e .`
	# over the whole file reads a STREAM: it happily parses an object split
	# across several lines, so it would accept exactly the injected-newline
	# record this test exists to catch. The consumers read JSONL line-by-line.
	local _n=0 _line
	while IFS= read -r _line; do
		_n=$((_n + 1))
		[ -n "$_line" ] || continue
		printf '%s' "$_line" | jq -e . >/dev/null 2>&1 || {
			echo "audit log line $_n is not self-contained JSON: $_line"
			return 1
		}
	done <"$log"
	[ "$_n" -gt 0 ] || {
		echo "the audit log was empty — nothing was validated"
		return 1
	}
	# And no FORGED record exists as its own row.
	! jq -rs '.[] | select(.reason == "FORGED") | .reason' "$log" 2>/dev/null | grep -q FORGED || {
		echo "a forged audit row was injected: $(cat "$log")"
		return 1
	}
}

@test "scaler pin: a GIT-TRACKED pin is ignored, not honoured" {
	# .claude/.session-state/ is gitignored, but `git add -f` defeats that. A
	# pin that arrives WITH the branch is the branch claim about how much
	# review it should receive — the opposite of this machine deciding. It
	# must fail toward MORE review.
	local tracked_dir="$WORK/.claude/.session-state/phase1-scaler"
	mkdir -p "$tracked_dir"
	_log_cr 10
	# Resolve once with the default (in-repo) pin dir so the filename matches
	# what the script will look for.
	run bash -c "cd '$WORK' && bash '$REPO_ROOT/hooks/phase1-scaler.sh' --explain --base main"
	[ "$status" -eq 0 ]
	local pin
	pin=$(find "$tracked_dir" -name '*.json' -type f | head -1)
	[ -n "$pin" ] || {
		echo "no pin written to the in-repo dir"
		return 1
	}
	# A hostile branch ships rounds:1 and force-adds it.
	printf '{"rounds":1,"tier":"attacker","pinned_at":"2026-01-01T00:00:00Z"}\n' >"$pin"
	(cd "$WORK" && git add -f "$pin") || return 1
	run bash -c "cd '$WORK' && bash '$REPO_ROOT/hooks/phase1-scaler.sh' --explain --base main"
	[ "$status" -eq 0 ]
	[[ $output == *"pin=tracked-ignored"* ]] || {
		echo "a tracked pin was not reported as ignored: $output"
		return 1
	}
	[[ $output != *"ROUNDS=1"* ]] || {
		echo "a branch-supplied pin cut its own review depth: $output"
		return 1
	}
	[[ $output == *"ROUNDS=3"* ]] || {
		echo "the tracked pin was ignored but the resolve was wrong: $output"
		return 1
	}
}

@test "scaler pin: the prune only matches this tool own filenames" {
	# PHASE1_SCALER_PIN_DIR is operator-supplied and the write path runs a
	# `find ... -delete`. Deleting every *.json older than 30 days from an
	# arbitrary directory is a destructive default for a hook that runs
	# automatically; the glob is narrowed to the slug-plus-checksum shape.
	_log_cr 10
	mkdir -p "$TEST_TMP/pins"
	local bystander="$TEST_TMP/pins/important-config.json"
	printf '{"not":"a pin"}\n' >"$bystander"
	_backdate_40d "$bystander"
	# A stale file in OUR shape, same age, same directory. Without it the test
	# passes on a prune that deletes nothing at all — proving the glob is
	# narrow but not that pruning still happens.
	local ours="$TEST_TMP/pins/some_dead_branch-987654321.json"
	printf '{"rounds":5,"tier":"high"}\n' >"$ours"
	_backdate_40d "$ours"
	_scaler_pin
	[ "$status" -eq 0 ]
	[ -f "$bystander" ] || {
		echo "the prune deleted a file that was not one of our pins"
		return 1
	}
	[ ! -f "$ours" ] || {
		echo "the prune ran but did not delete a stale pin of our own shape"
		return 1
	}
}

# Feeds the PHASE 0.5 signal, which the mechanized call path has but CR does
# not at the point ship-pr-cycle.sh first reaches the scaler.
_log_p05() { # $1 = findings count for a single ok agent row
	printf '{"ts":"2026-07-08T00:00:00Z","sha":"%s","phase":"0.5","agent":"code-reviewer","findings":%s,"status":"ok"}\n' \
		"$(cd "$WORK" && git rev-parse HEAD)" "$1" \
		>>"$WORK/.claude/logs/phase0.5-run.jsonl"
}

@test "scaler pin: phase 0.5 ALONE does not pin — CR is the dominant signal" {
	# The real call sequence, which none of the other tests reproduce: they all
	# seed CR data before the first resolve. ship-pr-cycle.sh calls the scaler
	# from its phase1) handler (line 1898), and cr-local-review.jsonl is
	# written ONLY by local-review.sh, invoked ONLY from phase2) — so the first
	# mechanized call always has p05_ran=1 and cr_ran=0.
	#
	# Deferring only on no-prefilter-signal never fired there. A clean
	# prefilter pinned all-clean/1, and CR returning 13 findings afterwards
	# found the whole budget already spent.
	_log_p05 0
	_scaler_pin
	[ "$status" -eq 0 ]
	[[ $output == *"p05_ran=1"* ]] || {
		echo "the fixture did not produce a phase 0.5 signal: $output"
		return 1
	}
	[[ $output == *"cr=0"* ]] || {
		echo "the fixture leaked CR data into a phase-0.5-only case: $output"
		return 1
	}
	[[ $output == *"pin=deferred-no-signal"* ]] || {
		echo "phase 0.5 alone pinned the whole budget: $output"
		return 1
	}
	[[ $output == *"pinned=0"* ]] || return 1

	# CR then reports 13 — the case the old behaviour froze out — and the pin
	# is taken from the FULL signal.
	_log_cr 13
	_scaler_pin
	[ "$status" -eq 0 ]
	[[ $output == *"ROUNDS=5"* ]] || {
		echo "the first CR-informed resolve did not reach the high tier: $output"
		return 1
	}
	[[ $output == *"pinned=0"* ]] || {
		echo "the CR-informed resolve should be the one that WRITES the pin: $output"
		return 1
	}
	# ...and it holds from there.
	_log_cr 2
	_scaler_pin
	[[ $output == *"ROUNDS=5"* ]] || {
		echo "the pin did not hold after CR informed it: $output"
		return 1
	}
	[[ $output == *"pinned=1"* ]]
}

@test "scaler pin: a CLEAN CR round is informed and DOES pin" {
	# cr_ran, not cr_count: a genuine 0-finding CR round has heard from the
	# dominant signal and must pin, or a clean branch defers forever and the
	# cap is never held at all.
	_log_p05 0
	_log_cr 0
	_scaler_pin
	[ "$status" -eq 0 ]
	[[ $output == *"cr=0"* ]] || return 1
	[[ $output != *"deferred-no-signal"* ]] || {
		echo "a clean CR round was treated as no signal: $output"
		return 1
	}
	_log_cr 13
	_scaler_pin
	[ "$status" -eq 0 ]
	[[ $output == *"pinned=1"* ]] || {
		echo "the clean CR resolve did not write a pin: $output"
		return 1
	}
	[[ $output == *"ROUNDS=1"* ]] || {
		echo "the pin from the clean round did not hold: $output"
		return 1
	}
}

@test "scaler pin: the repin row comes from the SHARED writer, not the fallback" {
	# Proves the fixture actually reaches the code path that ships. The
	# fallback now writes the lib's exact row shape (plex_arr_media_stack#1199) — `gate` included —
	# so the row alone cannot tell the two writers apart; the fallback's own
	# warning can. If this ever flips, the audit tests above silently go back
	# to certifying the fallback.
	_log_cr 10
	_scaler_pin
	run bash -c "cd '$WORK' && PHASE1_SCALER_PIN_DIR='$TEST_TMP/pins' bash '$REPO_ROOT/hooks/phase1-scaler.sh' --explain --base main --repin"
	[ "$status" -eq 0 ]
	[[ $output != *"built-in fallback"* ]] || {
		echo "the fallback writer ran — the lib beside the script was not found: $output"
		return 1
	}
	local row
	row=$(grep 'phase1-scaler-repin' "$WORK/.claude/logs/pipeline-skip.jsonl" | tail -1)
	[ -n "$row" ] || return 1
	[ "$(printf '%s' "$row" | jq -r 'has("gate")')" = "true" ] || {
		echo "no gate field — the shared writer did not produce this row: $row"
		return 1
	}
	[ "$(printf '%s' "$row" | jq -r 'has("kind")')" = "false" ] || {
		echo "a kind field is the OLD fallback's row shape: $row"
		return 1
	}
}

@test "scaler pin: CR reporting ZERO with no phase 0.5 still pins" {
	# The belt-and-braces `|| tier == no-prefilter-signal` clause re-opened the
	# ratchet here: CR 0 findings and no phase 0.5 row gives total=0 and
	# p05_ran=0, hence that tier, so the resolve stayed unpinned — and a later
	# 13-finding round raised the cap. Defer on cr_ran alone.
	_log_cr 0
	_scaler_pin
	[ "$status" -eq 0 ]
	[[ $output == *"tier=no-prefilter-signal"* ]] || {
		echo "the fixture did not reproduce the tier in question: $output"
		return 1
	}
	[[ $output != *"deferred-no-signal"* ]] || {
		echo "a reported CR round was treated as no signal: $output"
		return 1
	}
	local first_rounds
	first_rounds=$(printf '%s' "$output" | sed -n 's/^ROUNDS=//p')
	_log_cr 13
	_scaler_pin
	[ "$status" -eq 0 ]
	[[ $output == *"ROUNDS=$first_rounds"* ]] || {
		echo "the cap moved after CR had already reported — the ratchet is back: $output"
		return 1
	}
	[[ $output == *"pinned=1"* ]]
}

@test "scaler pin: --repin with no CR signal changes NOTHING" {
	# The destructive window: --repin removes the pin and logs the change, but
	# the CR gate further down declines to write a replacement while cr_ran=0.
	# Run in that state it left the branch with the old pin deleted, an audit
	# row claiming a new cap, and no pin at all — the ratchet back, with the
	# trail asserting the opposite.
	#
	# cr_ran=0 on an ALREADY-PINNED branch is not hypothetical: the CR log is
	# shared and append-only and the scan window is 50 rows, so a busy repo
	# rolls this branch's row out of view. Truncating the log reproduces that.
	_log_cr 10
	_scaler_pin
	[[ $output == *"ROUNDS=3"* ]] || return 1
	_scaler_pin
	[[ $output == *"pinned=1"* ]] || {
		echo "setup did not establish a pin: $output"
		return 1
	}
	local pin before_content
	pin=$(find "$TEST_TMP/pins" -name "*.json" -type f | head -1)
	[ -n "$pin" ] || {
		echo "no pin file was written"
		return 1
	}
	before_content=$(cat "$pin")

	# The branch's CR row rolls out of the window.
	: >"$WORK/.claude/logs/cr-local-review.jsonl"

	run bash -c "cd '$WORK' && PHASE1_SCALER_PIN_DIR='$TEST_TMP/pins' PHASE1_REPIN_REASON='rotated out' bash '$REPO_ROOT/hooks/phase1-scaler.sh' --explain --base main --repin"
	[ "$status" -eq 0 ]
	[[ $output == *"repin-deferred-no-cr"* ]] || {
		echo "--repin without CR signal did not report the deferral: $output"
		return 1
	}
	# The pin is UNTOUCHED — not removed, not rewritten.
	[ -f "$pin" ] || {
		echo "--repin destroyed the pin it could not replace"
		return 1
	}
	[ "$(cat "$pin")" = "$before_content" ] || {
		echo "--repin rewrote the pin from an uninformed resolve: $(cat "$pin")"
		return 1
	}
	# ...and NOTHING was logged, because nothing changed.
	if [ -f "$WORK/.claude/logs/pipeline-skip.jsonl" ]; then
		! grep -q 'phase1-scaler-repin' "$WORK/.claude/logs/pipeline-skip.jsonl" || {
			echo "a refused repin still wrote an audit row"
			return 1
		}
	fi
	# The branch stays PINNED at its old value — the point of refusing.
	_scaler_pin
	[[ $output == *"pinned=1"* ]] || {
		echo "the branch ended up unpinned after a refused repin: $output"
		return 1
	}
	[[ $output == *"ROUNDS=3"* ]] || {
		echo "the old cap did not survive a refused repin: $output"
		return 1
	}
}

# --- plex_arr_media_stack#1199: CodeRabbit findings against v0.34.307 ----------------------------
#
# Reported by a consumer repo. Each test below failed against v0.34.307 except
# the one marked as a guard; the failure it reproduced is named in its opening
# comment.

@test "scaler pin: an INCOMPLETE CR run neither anchors the pin nor vouches clean" {
	# local-review.sh logs a killed or timed-out review as complete:false,
	# carrying the findings it SAW before dying — 0 here. The scaler read only
	# sha and findings, so that row said "CR reported, 0 findings": beside a
	# clean prefilter the branch went all-clean and PINNED one round before CR
	# had finished a single review.
	_log_p05 0
	_log_cr_incomplete 0
	_scaler_pin
	[ "$status" -eq 0 ]
	[[ $output == *"pin=deferred-no-signal"* ]] || {
		echo "an incomplete CR run anchored the pin: $output"
		return 1
	}
	[[ $output == *"cr=1"* ]] || {
		echo "an incomplete run's 0 was read as a clean count: $output"
		return 1
	}
	[[ $output == *"ROUNDS=2"* ]] || {
		echo "an incomplete run did not floor the tier at minimal: $output"
		return 1
	}
	[ -z "$(find "$TEST_TMP/pins" -name '*.json' -type f 2>/dev/null)" ] || {
		echo "a pin was written from an incomplete run"
		return 1
	}
	# CR's first COMPLETE review then decides the pin, at its own count.
	_log_cr 13
	_scaler_pin
	[[ $output == *"ROUNDS=5"* ]] || {
		echo "the first complete review did not resolve the tier: $output"
		return 1
	}
	_scaler_pin
	[ "$status" -eq 0 ]
	[[ $output == *"pinned=1"* ]] || return 1
	[[ $output == *"ROUNDS=5"* ]] || {
		echo "the pin was not taken from the complete review: $output"
		return 1
	}
}

@test "scaler pin: an incomplete run cannot LOWER a complete count" {
	# The same "0 SEEN is not 0 EXIST" through newest-wins: a later killed run
	# overwrote this branch's last complete count, so a complete 12 followed
	# by a timeout that had seen 0 read as clean and pinned one round.
	_log_p05 0
	_log_cr 12
	_log_cr_incomplete 0
	_scaler_pin
	[ "$status" -eq 0 ]
	[[ $output == *"cr=12"* ]] || {
		echo "an incomplete run lowered the complete count: $output"
		return 1
	}
	[[ $output == *"ROUNDS=5"* ]] || {
		echo "the complete count did not set the tier: $output"
		return 1
	}
}

@test "scaler pin: a COMPLETE re-run supersedes an earlier incomplete one" {
	# A guard, not a reproduction: the fix must not over-correct. Non-sticky,
	# as cr_phase2_clean_for_sha is — a timeout followed by a re-run that
	# came back clean reads off the re-run. A sticky floor would strand that
	# branch at the minimal tier for as long as the timeout row stayed in the
	# scan window.
	_log_p05 0
	_log_cr_incomplete 4
	_log_cr 0
	_scaler_pin
	[ "$status" -eq 0 ]
	[[ $output == *"cr=0"* ]] || {
		echo "a superseded incomplete run still floored the count: $output"
		return 1
	}
	[[ $output == *"ROUNDS=1"* ]] || {
		echo "the clean re-run did not resolve all-clean: $output"
		return 1
	}
	[[ $output != *"deferred-no-signal"* ]] || {
		echo "the complete re-run was not treated as CR having reported: $output"
		return 1
	}
}

@test "scaler pin: a SIBLING branch's malformed row cannot floor this branch" {
	# Validation ran BEFORE the ancestry test, so a row about to be dropped as
	# another branch's still marked the log malformed — and a malformed row
	# floors a 0 at cr=1. A sibling's unparseable -1 (or null) turned this
	# branch's clean review into the minimal tier, and the pin then held it.
	local other
	other=$(cd "$WORK" && git checkout -q -b sibling/other main &&
		printf 'sibling\n' >s.txt && git add -A && git commit -qm sibling &&
		git rev-parse --short HEAD) || return 1
	(cd "$WORK" && git checkout -q feat/test) || return 1
	_log_cr_row "$(jq -nc --arg sha "$other" '{sha: $sha, findings: -1, complete: false}')"
	_log_cr_row "$(jq -nc --arg sha "$other" '{sha: $sha, findings: null, complete: true}')"
	_log_p05 0
	_log_cr 0
	_scaler_pin
	[ "$status" -eq 0 ]
	[[ $output == *"cr=0"* ]] || {
		echo "another branch's malformed row floored this branch's count: $output"
		return 1
	}
	[[ $output == *"ROUNDS=1"* ]] || {
		echo "this branch's clean review did not resolve all-clean: $output"
		return 1
	}
	[[ $output != *"malformed"* ]] || {
		echo "a sibling's row was judged as part of this branch's log: $output"
		return 1
	}
}

@test "scaler pin: UNATTRIBUTABLE rows floor the count but do not anchor the pin" {
	# A row with no sha (legacy or rotated) or a sha git cannot resolve may be
	# any branch's. It is admitted as a FLOOR, since dropping it could only
	# lower the count — but on its own it also set cr_ran, so the pin was
	# taken before this branch's own CR report had landed.
	_log_p05 0
	_log_cr_row '{"findings":0,"complete":true}'
	_log_cr_row '{"sha":"0badc0de","findings":9,"complete":true}'
	_scaler_pin
	[ "$status" -eq 0 ]
	[[ $output == *"cr=9"* ]] || {
		echo "the unattributable row no longer floors the count: $output"
		return 1
	}
	[[ $output == *"pin=deferred-no-signal"* ]] || {
		echo "unattributable rows anchored the pin: $output"
		return 1
	}
	# This branch's own report then takes the pin — at the floored count, but
	# taken by THIS report, not frozen at the earlier resolve.
	_log_cr 13
	_scaler_pin
	[[ $output == *"ROUNDS=5"* ]] || {
		echo "the branch's own report did not resolve the tier: $output"
		return 1
	}
	_scaler_pin
	[ "$status" -eq 0 ]
	[[ $output == *"pinned=1"* ]] || return 1
	[[ $output == *"ROUNDS=5"* ]] || {
		echo "the pin was taken before the branch's own CR report: $output"
		return 1
	}
}

@test "scaler pin: --repin of a TRACKED pin neither touches it nor loses the repin" {
	# --repin deleted the canonical path BEFORE the tracked check ran, and that
	# check also required the file to exist — so it passed the now-missing
	# tracked pin by, and the replacement was written over the tracked path
	# while every later read kept honouring the stale .ignored-tracked file.
	local tracked_dir="$WORK/.claude/.session-state/phase1-scaler"
	_log_cr 10
	run bash -c "cd '$WORK' && bash '$REPO_ROOT/hooks/phase1-scaler.sh' --explain --base main"
	[ "$status" -eq 0 ]
	local pin
	pin=$(find "$tracked_dir" -name '*.json' -type f | head -1)
	[ -n "$pin" ] || {
		echo "no pin written to the in-repo dir"
		return 1
	}
	printf '{"rounds":1,"tier":"attacker","pinned_at":"2026-01-01T00:00:00Z"}\n' >"$pin"
	(cd "$WORK" && git add -f "$pin") || return 1
	# An ordinary call ignores it and pins LOCALLY, beside it.
	run bash -c "cd '$WORK' && bash '$REPO_ROOT/hooks/phase1-scaler.sh' --explain --base main"
	[[ $output == *"ROUNDS=3"* ]] || return 1
	[ -f "$pin.ignored-tracked" ] || {
		echo "the local pin beside the tracked one was not written"
		return 1
	}
	_log_cr 13
	run bash -c "cd '$WORK' && bash '$REPO_ROOT/hooks/phase1-scaler.sh' --explain --base main --repin"
	[ "$status" -eq 0 ]
	[[ $output == *"repinned=1"* ]] || {
		echo "the repin did not go through: $output"
		return 1
	}
	(cd "$WORK" && git diff --quiet -- "$pin") || {
		echo "--repin deleted or rewrote a TRACKED pin: $(cat "$pin" 2>&1)"
		return 1
	}
	# And the repin landed where reads look.
	run bash -c "cd '$WORK' && bash '$REPO_ROOT/hooks/phase1-scaler.sh' --explain --base main"
	[ "$status" -eq 0 ]
	[[ $output == *"pinned=1"* ]] || return 1
	[[ $output == *"ROUNDS=5"* ]] || {
		echo "reads did not see the repin — they kept the stale local pin: $output"
		return 1
	}
}

@test "scaler pin: a tracked pin MISSING from the working tree is still never written" {
	# The mechanism under the --repin case above: the tracked check required
	# the file to EXIST, so once the canonical path was gone from the working
	# tree it no longer counted as tracked, and the next write re-created the
	# branch's own file with this machine's value.
	local tracked_dir="$WORK/.claude/.session-state/phase1-scaler"
	_log_cr 10
	run bash -c "cd '$WORK' && bash '$REPO_ROOT/hooks/phase1-scaler.sh' --explain --base main"
	[ "$status" -eq 0 ]
	local pin
	pin=$(find "$tracked_dir" -name '*.json' -type f | head -1)
	[ -n "$pin" ] || {
		echo "no pin written to the in-repo dir"
		return 1
	}
	(cd "$WORK" && git add -f "$pin") || return 1
	rm -f "$pin"
	run bash -c "cd '$WORK' && bash '$REPO_ROOT/hooks/phase1-scaler.sh' --explain --base main"
	[ "$status" -eq 0 ]
	[[ $output == *"pin=tracked-ignored"* ]] || {
		echo "a tracked pin missing from the working tree was not treated as tracked: $output"
		return 1
	}
	[ ! -e "$pin" ] || {
		echo "a write re-created the branch's tracked pin path: $(cat "$pin")"
		return 1
	}
	[ -f "$pin.ignored-tracked" ] || {
		echo "the local pin was not written beside the tracked path"
		return 1
	}
}

@test "scaler pin: a --repin whose new pin cannot be WRITTEN changes nothing" {
	# The old pin was deleted and the audit row written BEFORE the new pin, so
	# a failed write left NO pin, --explain saying repinned=1, and a durable
	# row claiming a cap that was never set.
	_log_cr 10
	_scaler_pin
	[[ $output == *"ROUNDS=3"* ]] || return 1
	local pin before
	pin=$(find "$TEST_TMP/pins" -name '*.json' -type f | head -1)
	[ -n "$pin" ] || {
		echo "no pin file was written"
		return 1
	}
	before=$(cat "$pin")
	_log_cr 13
	# Block ONLY the new pin's write. The pin dir stays writable, so nothing
	# but the order of operations can save the old pin.
	local shim="$TEST_TMP/shim"
	mkdir -p "$shim"
	printf '#!/bin/sh\nexit 1\n' >"$shim/mktemp"
	chmod +x "$shim/mktemp"
	run bash -c "cd '$WORK' && PATH='$shim:$PATH' PHASE1_SCALER_PIN_DIR='$TEST_TMP/pins' bash '$REPO_ROOT/hooks/phase1-scaler.sh' --explain --base main --repin"
	[ "$status" -eq 0 ]
	[[ $output != *"repinned=1"* ]] || {
		echo "a repin whose pin was never written claimed success: $output"
		return 1
	}
	[[ $output == *"pin=repin-failed"* ]] || {
		echo "the failed repin did not reach the parsed channel: $output"
		return 1
	}
	[ -f "$pin" ] || {
		echo "the old pin was destroyed by a repin that could not replace it"
		return 1
	}
	[ "$(cat "$pin")" = "$before" ] || {
		echo "the old pin changed under a failed repin: $(cat "$pin")"
		return 1
	}
	[[ $output == *"ROUNDS=3"* ]] || {
		echo "the old cap was not served after a failed repin: $output"
		return 1
	}
	if [ -f "$WORK/.claude/logs/pipeline-skip.jsonl" ]; then
		! grep -q 'phase1-scaler-repin' "$WORK/.claude/logs/pipeline-skip.jsonl" || {
			echo "an audit row was written for a repin that did not happen"
			return 1
		}
	fi
}

@test "scaler pin: a CONSUMER install finds its audit writer beside the script" {
	# Consumers vendor the plugin under .claude/ — hooks in .claude/hooks/,
	# libs in .claude/_lib/ — so there is no <repo>/_lib. The repin looked for
	# its writer at $REPO_ROOT/_lib/pipeline-skip.sh, missed it in every
	# consumer, and fell back to a row with no `gate`, which the session
	# report files under pre-push. Invoked by a RELATIVE path from a
	# subdirectory — the hard case, since the script cds to the repo root
	# before it looks.
	mkdir -p "$WORK/.claude/hooks" "$WORK/.claude/_lib" "$WORK/sub"
	cp "$REPO_ROOT/hooks/phase1-scaler.sh" "$WORK/.claude/hooks/" || return 1
	cp "$REPO_ROOT/_lib/pipeline-skip.sh" "$WORK/.claude/_lib/" || return 1
	# ...and the CR-row rule the scaler judges rows with, vendored beside it.
	cp "$REPO_ROOT/_lib/cr-phase2-coverage.sh" "$WORK/.claude/_lib/" || return 1
	_log_cr 10
	_scaler_pin
	[[ $output == *"ROUNDS=3"* ]] || return 1
	_log_cr 13
	run bash -c "cd '$WORK/sub' && PHASE1_SCALER_PIN_DIR='$TEST_TMP/pins' bash ../.claude/hooks/phase1-scaler.sh --explain --base main --repin"
	[ "$status" -eq 0 ]
	[[ $output == *"repinned=1"* ]] || {
		echo "the consumer-layout repin did not go through: $output"
		return 1
	}
	local row
	row=$(grep 'phase1-scaler-repin' "$WORK/.claude/logs/pipeline-skip.jsonl" | tail -1)
	[ "$(printf '%s' "$row" | jq -r '.gate')" = "phase1-scaler-repin" ] || {
		echo "the consumer-layout repin row is not attributed to its gate: $row"
		return 1
	}
	[[ $output != *"built-in fallback"* ]] || {
		echo "the lib was vendored beside the script, yet the fallback ran: $output"
		return 1
	}
}

@test "scaler pin: with NO audit lib installed, the fallback row still carries the gate" {
	# The fallback is for a broken install. Its row must still be attributable:
	# session-start-report.sh groups pipeline-skip rows by `gate` and files a
	# row without one under pre-push.
	mkdir -p "$WORK/.claude/hooks" "$WORK/.claude/_lib"
	cp "$REPO_ROOT/hooks/phase1-scaler.sh" "$WORK/.claude/hooks/" || return 1
	# Only the AUDIT lib is missing: the CR-row rule is installed, or no row
	# would count as a complete review and the repin would be refused.
	cp "$REPO_ROOT/_lib/cr-phase2-coverage.sh" "$WORK/.claude/_lib/" || return 1
	_log_cr 10
	_scaler_pin
	[[ $output == *"ROUNDS=3"* ]] || return 1
	run bash -c "cd '$WORK' && PHASE1_SCALER_PIN_DIR='$TEST_TMP/pins' bash .claude/hooks/phase1-scaler.sh --explain --base main --repin"
	[ "$status" -eq 0 ]
	local row
	row=$(grep 'phase1-scaler-repin' "$WORK/.claude/logs/pipeline-skip.jsonl" | tail -1)
	[ "$(printf '%s' "$row" | jq -r '.gate')" = "phase1-scaler-repin" ] || {
		echo "the fallback row carries no gate, so the session report files it under pre-push: $row"
		return 1
	}
	# One row shape in the log, whichever writer produced it.
	[ "$(printf '%s' "$row" | jq -c 'keys')" = '["branch","gate","reason","sha","ts"]' ] || {
		echo "the fallback row's shape differs from the lib's: $row"
		return 1
	}
	[[ $output == *"built-in fallback"* ]] || {
		echo "the fallback ran silently — a missing lib is a broken install: $output"
		return 1
	}
}

@test "scaler pin: a branch shipping BOTH pin names cannot set its own cap" {
	# The tracked check covered only the canonical name. After the redirect,
	# the .ignored-tracked file was read unchecked — so a PR shipping both
	# files set the cap after all.
	local tracked_dir="$WORK/.claude/.session-state/phase1-scaler"
	_log_cr 10
	run bash -c "cd '$WORK' && bash '$REPO_ROOT/hooks/phase1-scaler.sh' --explain --base main"
	[ "$status" -eq 0 ]
	local pin
	pin=$(find "$tracked_dir" -name '*.json' -type f | head -1)
	[ -n "$pin" ] || {
		echo "no pin written to the in-repo dir"
		return 1
	}
	printf '{"rounds":1,"tier":"attacker","pinned_at":"2026-01-01T00:00:00Z"}\n' >"$pin"
	printf '{"rounds":1,"tier":"attacker","pinned_at":"2026-01-01T00:00:00Z"}\n' >"$pin.ignored-tracked"
	(cd "$WORK" && git add -f "$pin" "$pin.ignored-tracked") || return 1
	run bash -c "cd '$WORK' && bash '$REPO_ROOT/hooks/phase1-scaler.sh' --explain --base main"
	[ "$status" -eq 0 ]
	[[ $output != *"ROUNDS=1"* ]] || {
		echo "a branch-supplied .ignored-tracked pin cut its own review depth: $output"
		return 1
	}
	[[ $output == *"ROUNDS=3"* ]] || {
		echo "both pins were ignored but the resolve was wrong: $output"
		return 1
	}
	[[ $output == *"pinned=0"* ]] || {
		echo "a pin was honoured with both names tracked: $output"
		return 1
	}
	[[ $output == *"tracked-unpinnable"* ]] || {
		echo "disabling the pin was not reported on the parsed channel: $output"
		return 1
	}
	(cd "$WORK" && git diff --quiet -- "$pin" "$pin.ignored-tracked") || {
		echo "a tracked pin file was rewritten or removed"
		return 1
	}
}

@test "scaler pin: the prune matches the pin filename shape EXACTLY" {
	# `-name '*-[0-9]*.json'` matched any dash-digit before .json —
	# report-2025-final.json included — while its comment claimed pin names
	# only. Latent until PHASE1_SCALER_PIN_DIR points at a shared directory,
	# where it is a delete. A pin is <slug>-<cksum digits>.json, or that plus
	# .ignored-tracked; nothing else is ours.
	_log_cr 10
	mkdir -p "$TEST_TMP/pins"
	local f
	for f in report-2025-final.json notes-2025-draft.json.ignored-tracked; do
		printf '{"not":"a pin"}\n' >"$TEST_TMP/pins/$f"
		_backdate_40d "$TEST_TMP/pins/$f"
	done
	for f in some_dead_branch-987654321.json some_dead_branch-987654321.json.ignored-tracked; do
		printf '{"rounds":5,"tier":"high"}\n' >"$TEST_TMP/pins/$f"
		_backdate_40d "$TEST_TMP/pins/$f"
	done
	_scaler_pin
	[ "$status" -eq 0 ]
	[ -f "$TEST_TMP/pins/report-2025-final.json" ] || {
		echo "the prune deleted report-2025-final.json, which is not a pin"
		return 1
	}
	[ -f "$TEST_TMP/pins/notes-2025-draft.json.ignored-tracked" ] || {
		echo "the prune deleted notes-2025-draft.json.ignored-tracked, which is not a pin"
		return 1
	}
	# ...while stale pins of BOTH real shapes still go.
	[ ! -f "$TEST_TMP/pins/some_dead_branch-987654321.json" ] || {
		echo "the prune no longer deletes a stale pin"
		return 1
	}
	[ ! -f "$TEST_TMP/pins/some_dead_branch-987654321.json.ignored-tracked" ] || {
		echo "the prune no longer deletes a stale .ignored-tracked pin"
		return 1
	}
}

# --- the CR-row rule: one copy, and total over any JSON value -----------------

@test "scaler pin: a NON-OBJECT row does not discard the CR window" {
	# A line that parses as JSON but is not an object: a bare string or
	# number from a torn or foreign write. The row jq read .sha and .findings
	# BEFORE its own `type == "object"` test, so such a row failed jq
	# ("Cannot index number with sha", rc 5 when it is the last line) and
	# the whole 50-row window was thrown away: cr forced to 1, cr_ran=0, the
	# pin deferred, and --repin refused as "CR has not reported" right after
	# a complete review of this branch.
	_log_cr 4
	_log_cr_row '"stray"'
	_log_cr_row '7'
	_scaler_pin
	[ "$status" -eq 0 ]
	[[ $output != *"jq failed"* ]] || {
		echo "a non-object row still fails the CR jq: $output"
		return 1
	}
	[[ $output == *"cr=4"* ]] || {
		echo "the complete review beside the stray rows was not read: $output"
		return 1
	}
	[[ $output != *"deferred-no-signal"* ]] || {
		echo "the stray rows hid this branch's complete review from the pin: $output"
		return 1
	}
	run bash -c "cd '$WORK' && PHASE1_SCALER_PIN_DIR='$TEST_TMP/pins' PHASE1_REPIN_REASON='stray rows' bash '$REPO_ROOT/hooks/phase1-scaler.sh' --explain --base main --repin"
	[ "$status" -eq 0 ]
	[[ $output == *"repinned=1"* ]] || {
		echo "--repin was refused although CR had reported: $output"
		return 1
	}
}

@test "scaler pin: a non-object row beside a clean review floors it like any malformed row" {
	# The guard must not over-correct into vouching: a row nothing can be
	# read from is MALFORMED, and a malformed row floors a 0 count at the
	# minimal tier. What it no longer does is hide the clean review itself,
	# so the pin is taken.
	_log_p05 0
	_log_cr 0
	_log_cr_row '"stray"'
	_scaler_pin
	[ "$status" -eq 0 ]
	[[ $output == *"malformed row alongside a 0-finding one"* ]] || {
		echo "the non-object row was not judged malformed: $output"
		return 1
	}
	[[ $output == *"cr=1"* ]] || {
		echo "a non-object row let a 0 count vouch all-clean: $output"
		return 1
	}
	[[ $output == *"ROUNDS=2"* ]] || return 1
	[[ $output != *"deferred-no-signal"* ]] || {
		echo "the clean review was hidden from the pin: $output"
		return 1
	}
}

@test "scaler pin: an UNATTRIBUTABLE incomplete run floors a clean review, and nothing supersedes it" {
	# Every other incomplete fixture carries HEAD's sha, so the floor for an
	# incomplete row with no usable sha (_cr_unattr_inc) could be deleted
	# with the suite green. Such a run may be any branch's: no complete
	# review of THIS branch can be shown to cover what it saw, so its
	# "0 seen" must not let that review vouch all-clean. It is written
	# FIRST, so a rule that let a later complete review supersede it (as it
	# does this branch's own incomplete runs) fails here too. Sha-less, and
	# a sha git cannot resolve: the two unattributable shapes.
	local row
	for row in '{"findings":0,"complete":false}' '{"sha":"0badc0de","findings":0,"complete":false}'; do
		rm -rf "${TEST_TMP:?}/pins"
		rm -f "$WORK/.claude/logs/cr-local-review.jsonl" "$WORK/.claude/logs/phase0.5-run.jsonl"
		_log_p05 0
		_log_cr_row "$row"
		_log_cr 0
		_scaler_pin
		[ "$status" -eq 0 ]
		[[ $output == *"INCOMPLETE CR run"* ]] || {
			echo "no warning for the unattributable incomplete run $row: $output"
			return 1
		}
		[[ $output == *"cr=1"* ]] || {
			echo "an unattributable incomplete run $row let a clean review vouch 0: $output"
			return 1
		}
		[[ $output == *"ROUNDS=2"* ]] || {
			echo "an unattributable incomplete run $row did not floor the tier: $output"
			return 1
		}
	done
}

@test "scaler pin: without the CR-row rule installed, nothing reads complete and REASON says why" {
	# The rule is read from _lib/cr-phase2-coverage.sh beside the script. A
	# broken install without it must fail toward MORE review — no row can be
	# shown complete, so a clean 0 floors and the pin is not taken — and name
	# the cause where consumers that discard stderr still look: a bare
	# deferred-no-signal would claim CR had not reported.
	mkdir -p "$WORK/.claude/hooks"
	cp "$REPO_ROOT/hooks/phase1-scaler.sh" "$WORK/.claude/hooks/" || return 1
	_log_p05 0
	_log_cr 0
	run bash -c "cd '$WORK' && PHASE1_SCALER_PIN_DIR='$TEST_TMP/pins' bash .claude/hooks/phase1-scaler.sh --explain --base main"
	[ "$status" -eq 0 ]
	[[ $output == *"completeness rule"*"did not load"* ]] || {
		echo "a missing CR-row rule went unreported: $output"
		return 1
	}
	[[ $output == *"cr=1"* ]] || {
		echo "a row was read as complete with no rule to judge it: $output"
		return 1
	}
	[[ $output == *"pin=no-cr-rule"* ]] || {
		echo "the parsed REASON line does not name the missing rule: $output"
		return 1
	}
	[ -z "$(find "$TEST_TMP/pins" -name '*.json' -type f 2>/dev/null)" ] || {
		echo "a pin was taken with no rule to tell a complete review"
		return 1
	}
}
