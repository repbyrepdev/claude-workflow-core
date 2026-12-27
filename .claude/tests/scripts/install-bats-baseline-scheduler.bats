#!/usr/bin/env bats
# covers: scripts/install-bats-baseline-scheduler.sh
#
# (#2642) Two hooks have pointed at this script since v4.23-V and it did
# not exist — pre-push-pipeline-gate.sh and session-start-report.sh, three
# citations between them. (Line numbers omitted: this branch moved the
# pre-push one twice while open. Grep for the message.) So the push gate's 7-day baseline fallback never fired
# (zero rows in bats-run.jsonl carry baseline:true) and session-start has
# been telling the operator to run a command that would answer "No such
# file". An error message pointing at nothing reads as a supported path.
#
# THESE TESTS NEVER INSTALL ANYTHING. --install writes a launchd plist into
# the operator's real ~/Library/LaunchAgents and calls launchctl; a test
# suite that did that would be modifying the machine it runs on. Only the
# read-only paths are exercised, and --verify is pointed at fixture logs
# via a fake repo root.
#
# shellcheck disable=SC2030,SC2031  # bats runs each @test in a subshell;
# SCHED_PLATFORM is set in the test body and read by _sched in that same
# shell, which is the intent — the warning describes bats, not a bug.

setup() {
	REPO_ROOT=$(cd "${BATS_TEST_DIRNAME}/../../.." && pwd)
	SCRIPT="$REPO_ROOT/scripts/install-bats-baseline-scheduler.sh"
	[ -x "$SCRIPT" ]
	WORK=$(mktemp -d -t bats-sched.XXXXXX) || return 1
	(
		cd "$WORK"
		git init -q
		mkdir -p .claude/logs
	) || return 1
	RUN_LOG="$WORK/.claude/logs/bats-run.jsonl"
}

teardown() {
	cd "${TMPDIR:-/tmp}" 2>/dev/null || cd "$HOME" || return 0
	case "${WORK:-}" in
	*/bats-sched.*) rm -rf "$WORK" ;;
	esac
	return 0
}

_in_repo() { # runs the script with $WORK as the git toplevel
	# STUBBED TOO. This helper looked read-only — it only ever runs
	# --verify — but --verify calls _install_state, which on macOS runs
	# `launchctl print gui/$(id -u)/...` against the OPERATOR'S REAL
	# DOMAIN. So a "fresh repo" assertion was reading host state: it would
	# start failing the day someone followed this script's own --install
	# advice, and it is the same domain-vs-HOME confusion that left a live
	# agent registered on the development machine.
	#
	# Containment is not optional for the read paths either.
	_stub_scheduler
	run env \
		HOME="$FAKEHOME" \
		PATH="$WORK/bin:$PATH" \
		CRONTAB_FILE="$CRONTAB_FILE" \
		LAUNCHCTL_STATE="$LAUNCHCTL_STATE" \
		SCHED_PLATFORM="${SCHED_PLATFORM:-}" \
		bash -c "cd '$WORK' && '$SCRIPT' $1"
}

@test "scheduler: the file the session report cites actually exists and is executable" {
	# The whole finding, in one assertion.
	[ -x "$SCRIPT" ] || {
		echo "the remedy the session report points at is missing"
		return 1
	}
	# And the report still points HERE — a rename would recreate the defect.
	_stub_scheduler
	printf '#!/bin/sh\nexit 1\n' >"$WORK/bin/gh" # nothing here asks GitHub
	chmod +x "$WORK/bin/gh"
	printf '{"ts":"2099-01-01T00:00:00Z","status":"pass","baseline":false}\n' >"$RUN_LOG"
	run env HOME="$FAKEHOME" PATH="$WORK/bin:$PATH" \
		bash -c 'cd "$1" && bash "$2" </dev/null 2>/dev/null' _ "$WORK" "$REPO_ROOT/hooks/session-start-report.sh"
	[ "$status" -eq 0 ]
	[[ $output == *"No bats baseline run recorded yet"*"install via scripts/install-bats-baseline-scheduler.sh"* ]] || {
		echo "the session report does not name this script: $output"
		return 1
	}
}

@test "scheduler: --dry-run changes nothing and says what it would do" {
	_in_repo --dry-run
	[ "$status" -eq 0 ]
	[[ $output == *"--baseline"* ]] || {
		echo "dry-run does not name the command it would schedule: $output"
		return 1
	}
	[[ $output == *"TEST_SH_FULL_OK=1"* ]] || {
		echo "dry-run omits the env a scheduled full run REQUIRES — a bare scripts/test.sh is refused by design: $output"
		return 1
	}
	# Nothing installed as a side effect — asserted as UNCHANGED, not as
	# absent. The first version skipped when an agent already existed on
	# the machine, which made the inertness claim conditional on operator
	# state and, worse, silently untested on exactly the machines where a
	# stray install would matter. Comparing before to after works either
	# way and needs no skip. (The commit gate refused the bare skip for
	# want of an issue ref, which was the right call for the wrong
	# reason — the skip should not have been there at all.)
	# WATCH THE PATH THE RUN ACTUALLY USES. _in_repo now redirects HOME to
	# $FAKEHOME, so a before/after on the REAL $HOME plist compares a file
	# the run could never touch — always equal, always passing, whatever
	# --dry-run does. The stubs must be initialised first so FAKEHOME
	# exists, hence _stub_scheduler before the snapshot.
	_stub_scheduler
	local plist="$FAKEHOME/Library/LaunchAgents/com.repbyrep.claude-workflow-core.bats-baseline.plist"
	local before after
	before=$([ -f "$plist" ] && cksum <"$plist" || echo absent)
	_in_repo --dry-run
	after=$([ -f "$plist" ] && cksum <"$plist" || echo absent)
	[ "$before" = "$after" ] || {
		echo "--dry-run wrote the agent plist (before=$before after=$after)"
		return 1
	}
	# And nothing registered with the (stubbed) launchd either.
	[ ! -s "$LAUNCHCTL_STATE" ] || {
		echo "--dry-run registered a job: $(cat "$LAUNCHCTL_STATE")"
		return 1
	}
}

@test "scheduler: --verify reports the scheduler and the baseline SEPARATELY" {
	# Two independent questions with different fixes. Collapsing them is how
	# a broken cron reads as healthy: "scheduled" and "actually ran" fail
	# for different reasons and want different remedies.
	#
	# A repo with no log at all is its own case, distinct from a log that
	# exists but holds no baseline row (below) — "nothing has ever run" and
	# "runs happen but never the baseline" are different diagnoses.
	_in_repo --verify
	[ "$status" -eq 1 ] || {
		echo "verify on a fresh repo returned $status, expected 1: $output"
		return 1
	}
	[[ $output == *"NOT INSTALLED"* ]] || {
		echo "verify does not report the missing scheduler: $output"
		return 1
	}
	[[ $output == *"nothing has ever run"* ]] || {
		echo "verify does not report the absent log: $output"
		return 1
	}
}

@test "scheduler: a log with NO baseline row says so, and names the consequence" {
	# The state this repo was actually in: 752 rows, not one of them a
	# baseline, so the push gate's 7-day fallback had never fired. The
	# message has to say that, or the operator reads "no baseline" as
	# cosmetic.
	printf '{"ts":"2099-01-01T00:00:00Z","sha":"abc","status":"pass","baseline":false}\n' >"$RUN_LOG"
	_in_repo --verify
	[ "$status" -ne 0 ]
	[[ $output == *"NEVER RUN"* ]] || {
		echo "verify does not report the missing baseline: $output"
		return 1
	}
	[[ $output == *"never fired"* ]] || {
		echo "verify does not explain the consequence (the 7-day fallback): $output"
		return 1
	}
}

@test "scheduler: --verify reads a RECENT baseline row as healthy" {
	# The row shape the push gate's CUTOFF_7D arm actually reads.
	local now
	now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
	printf '{"ts":"%s","sha":"abc","status":"pass","baseline":true}\n' "$now" >"$RUN_LOG"
	_in_repo --verify
	[[ $output == *"last run $now"* ]] || {
		echo "verify did not find the fresh baseline row: $output"
		return 1
	}
	[[ $output != *"NEVER RUN"* ]] || {
		echo "a present baseline row was reported as never run: $output"
		return 1
	}
	[[ $output == *"0d old"* ]] || {
		echo "verify did not age the row correctly: $output"
		return 1
	}
}

@test "scheduler: --verify returns 0 when installed AND fresh" {
	# NO test asserted --verify's success path. Every one asserted rc 1 or
	# rc != 0, so `_verify` could have been mutated to `return 1`
	# unconditionally and the whole suite would still have passed — while
	# the documented contract is "0 ok" and session-start-report tells the
	# operator to run it.
	SCHED_PLATFORM=cron
	_stub_scheduler
	_sched --install
	[ "$status" -eq 0 ]
	local now
	now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
	printf '{"ts":"%s","sha":"abc","status":"pass","baseline":true}\n' "$now" >"$RUN_LOG"
	_sched --verify
	[ "$status" -eq 0 ] || {
		echo "verify on an installed, fresh scheduler returned $status, expected 0: $output"
		return 1
	}
}

@test "scheduler: an UNPARSEABLE timestamp is not reported as healthy" {
	# When neither date(1) dialect parses the row, the first version printed
	# "(age unknown)" and returned the installed-rc — 0. Freshness is the
	# entire point of --verify, and not knowing it is not the same as it
	# being fine. The jq path already returns 1 for the same class.
	SCHED_PLATFORM=cron
	_stub_scheduler
	_sched --install
	[ "$status" -eq 0 ]
	printf '{"ts":"not-a-timestamp","baseline":true}\n' >"$RUN_LOG"
	_sched --verify
	[ "$status" -ne 0 ] || {
		echo "an unparseable baseline timestamp was reported as healthy: $output"
		return 1
	}
}

@test "scheduler: an UNREADABLE log is undeterminable, not 'never ran'" {
	# `[ ! -r ]` was true both when the log was absent and when it existed
	# but could not be read, and both printed "nothing has ever run" — an
	# assertion about history the script had not verified, sending the
	# operator to --install when the fix is a permission.
	SCHED_PLATFORM=cron
	_stub_scheduler
	printf '{"ts":"2099-01-01T00:00:00Z","baseline":true}\n' >"$RUN_LOG"
	chmod 000 "$RUN_LOG"
	_sched --verify
	chmod 644 "$RUN_LOG" 2>/dev/null || true
	if [ "$(id -u)" -eq 0 ]; then
		skip "runs as root (#2642): chmod 000 does not deny, so this cannot fail"
	fi
	[[ $output != *"nothing has ever run"* ]] || {
		echo "an unreadable log was reported as never-run: $output"
		return 1
	}
}

@test "scheduler: --verify reports a STALE baseline, and fails" {
	# >14 days is two missed weekly cadences — the signal session-start
	# surfaces. It must be non-zero, or nothing downstream can act on it.
	printf '{"ts":"2020-01-01T00:00:00Z","sha":"abc","status":"pass","baseline":true}\n' >"$RUN_LOG"
	_in_repo --verify
	[ "$status" -ne 0 ] || {
		echo "a years-old baseline was reported as healthy: $output"
		return 1
	}
	[[ $output == *STALE* ]] || {
		echo "verify does not name the staleness: $output"
		return 1
	}
}

@test "scheduler: a NON-baseline row does not satisfy --verify" {
	# Ordinary per-file runs write rows too. Counting them would report a
	# baseline that never happened — the log is full of them, which is
	# exactly how this could look healthy while being broken.
	printf '{"ts":"2099-01-01T00:00:00Z","sha":"abc","status":"pass","baseline":false}\n' >"$RUN_LOG"
	_in_repo --verify
	[[ $output == *"NEVER RUN"* ]] || {
		echo "an ordinary run row was counted as a baseline: $output"
		return 1
	}
}

@test "scheduler: a corrupt log line does not abort the walk" {
	# fromjson? skips malformed lines. A half-written row must not make
	# verify claim there is no baseline at all.
	local now
	now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
	printf 'this is not json\n{"ts":"%s","status":"pass","baseline":true}\n' "$now" >"$RUN_LOG"
	_in_repo --verify
	[[ $output == *"last run $now"* ]] || {
		echo "a corrupt line hid a real baseline row: $output"
		return 1
	}
}

@test "scheduler: an unknown argument refuses instead of installing" {
	# The dangerous default. A typo must never fall through to --install.
	_in_repo --instal
	[ "$status" -eq 2 ] || {
		echo "a typo'd flag returned $status, expected 2: $output"
		return 1
	}
	[[ $output == *"unknown argument"* ]] || {
		echo "the refusal does not name the problem: $output"
		return 1
	}
}

@test "scheduler: the default action is --verify, not --install" {
	# Running it bare must REPORT, never mutate the machine.
	_in_repo ""
	[[ $output == *scheduler:* ]] || {
		echo "the bare invocation did not run verify: $output"
		return 1
	}
	[[ $output != *installed\ launchd* ]] || {
		echo "the bare invocation INSTALLED something: $output"
		return 1
	}
}

# ---- --install / --uninstall, exercised for real but harmlessly ----------
#
# Phase 0.5 was right that "untested by design" is a poor answer for the
# half of a script that mutates the machine. The reason it looked
# unavoidable was HOME: the plist path is $HOME/Library/LaunchAgents/...,
# so a naive test writes into the operator's real login agents.
#
# HOME redirects the plist FILE. It does NOT redirect the launchd DOMAIN.
#
# The first version of this comment claimed `launchctl bootstrap` "still
# fails there". It does not: bootstrap takes an arbitrary plist path, and
# the domain target is `gui/$(id -u)` — the operator's real one. A phase-1
# agent found a LIVE LaunchAgent registered on the development machine,
# pointing at a bats fixture temp dir that had already been deleted. The
# suite installed it and teardown removed only the file.
#
# Worse than residue: if the operator has actually installed the scheduler
# — the entire point of this change — running the suite would `bootout`
# their real agent, and `--verify` (which then checked only for the plist
# FILE) would keep reporting "installed" while the weekly baseline silently
# stopped firing. The exact never-fired failure this script exists to fix,
# caused by its own tests.
#
# So launchctl is STUBBED, exactly as crontab is. Neither back-end may
# reach the machine.
#
# CRONTAB IS NOT LIKE HOME. On a non-Darwin runner these same tests take
# the cron branch, which calls `crontab -` and would REWRITE THE
# DEVELOPER'S ACTUAL CRONTAB. Phase 0.5 caught that in the first version,
# where the plist assertions were Darwin-guarded but the invocation was
# not — the guard protected the assertion and not the side effect.
#
# So a stub `crontab` goes on PATH for every mutating test. It records
# what it was asked to do into the fixture, which is also what makes the
# cron path assertable at all rather than merely unexercised.
_stub_launchctl() {
	mkdir -p "$WORK/bin"
	cat >"$WORK/bin/launchctl" <<'STUB'
#!/bin/bash
# Records instead of touching the real launchd domain.
FAKE="${LAUNCHCTL_STATE:?stub needs LAUNCHCTL_STATE}"
case "${1:-}" in
bootstrap)
	# $3 is the plist path; register it.
	printf '%s
' "${3:-}" >"$FAKE"
	;;
bootout)
	rm -f "$FAKE"
	;;
print)
	[ -s "$FAKE" ] || exit 113
	printf 'stub: loaded from %s
' "$(cat "$FAKE")"
	[ ! -e "$FAKE.says" ] || cat "$FAKE.says"
	;;
*) exit 2 ;;
esac
STUB
	chmod +x "$WORK/bin/launchctl"
	export LAUNCHCTL_STATE="$WORK/fake-launchd"
}

# Both back-ends stubbed, plus a redirected HOME. Used by every test that
# invokes --install or --uninstall. The job's search path leads to a stub too:
# where this machine has bats decides no test.
_stub_scheduler() {
	_stub_crontab
	_stub_launchctl
	printf '#!/bin/sh\n' >"$WORK/bin/bats"
	chmod +x "$WORK/bin/bats"
	export SCHED_PATH="$WORK/bin"
	FAKEHOME="$WORK/home"
	mkdir -p "$FAKEHOME"
}

_sched() { # $1 = args, $2 = the checkout, if not $WORK; runs with every side effect contained
	# SELF-ARMING. bats runs each @test in its own process, so a test that
	# forgot _stub_scheduler reaches here with FAKEHOME unset — and then
	# passes HOME="" with no launchctl stub on PATH, so _install_state
	# queries the operator's REAL launchd. That is how a live agent ended
	# up registered on the development machine, and one test still had the
	# hole after the first fix. Arming here removes the chance to forget.
	[ -n "${FAKEHOME:-}" ] || _stub_scheduler
	# PATH is built HERE and passed via `env`, not written into the inner
	# shell's command string. A quoted "$PATH" inside that string does not
	# expand, leaving the stub dir as the ENTIRE path — every real command
	# then fails with "uname: command not found" and the test reports the
	# script broken. Second time this exact trap has fired in this session.
	run env \
		HOME="$FAKEHOME" \
		PATH="$WORK/bin:$PATH" \
		CRONTAB_FILE="$CRONTAB_FILE" \
		LAUNCHCTL_STATE="$LAUNCHCTL_STATE" \
		SCHED_PLATFORM="${SCHED_PLATFORM:-}" \
		bash -c "cd '${2:-$WORK}' && '$SCRIPT' $1"
}

# Runs the installed job's command as launchd or cron would: with their search
# path, which has no folder of Homebrew's, with nothing else of this shell, and
# with the log that the job names.
_run_job() {
	local job plist out err
	if [ "$SCHED_PLATFORM" = cron ]; then
		job=$(grep -F 'scripts/test.sh' "$CRONTAB_FILE" | cut -d ' ' -f 6-)
		env -i HOME="$FAKEHOME" PATH=/usr/bin:/bin /bin/sh -c "$job"
	else
		plist="$FAKEHOME/Library/LaunchAgents/com.repbyrep.claude-workflow-core.bats-baseline.plist"
		job=$(sed -n 's|^ *<string>\(cd .*\)</string>$|\1|p' "$plist" | sed 's/&amp;/\&/g')
		out=$(sed -n 's|^ *<key>StandardOutPath</key><string>\(.*\)</string>$|\1|p' "$plist")
		err=$(sed -n 's|^ *<key>StandardErrorPath</key><string>\(.*\)</string>$|\1|p' "$plist")
		env -i HOME="$FAKEHOME" PATH=/usr/bin:/bin:/usr/sbin:/sbin /bin/bash -lc "$job" >>"$out" 2>>"$err"
	fi
}

_stub_crontab() {
	mkdir -p "$WORK/bin"
	cat >"$WORK/bin/crontab" <<'STUB'
#!/bin/bash
# Records instead of mutating. -l prints the fake table; `-` reads a new one.
FAKE="${CRONTAB_FILE:?stub needs CRONTAB_FILE}"
case "${1:-}" in
-l) [ -f "$FAKE" ] && cat "$FAKE" || exit 1 ;;
-) cat >"$FAKE" ;;
*) exit 2 ;;
esac
STUB
	chmod +x "$WORK/bin/crontab"
	export CRONTAB_FILE="$WORK/fake-crontab"
}

@test "scheduler: --install writes a plist and reports where" {
	_stub_scheduler
	_sched --install
	[ "$status" -eq 0 ] || {
		echo "--install failed (rc $status): $output"
		return 1
	}
	local plist="$FAKEHOME/Library/LaunchAgents/com.repbyrep.claude-workflow-core.bats-baseline.plist"
	if [ "$(uname -s)" = "Darwin" ]; then
		[ -s "$plist" ] || {
			echo "--install reported success but wrote no plist at $plist"
			return 1
		}
		# The scheduled command must carry the env a full run REQUIRES; a
		# bare scripts/test.sh is refused by design, so a plist missing it
		# would install a job that can never succeed.
		grep -q 'TEST_SH_FULL_OK=1' "$plist" || {
			echo "the installed job omits TEST_SH_FULL_OK — it would be refused every week: $(cat "$plist")"
			return 1
		}
		grep -q -- '--baseline' "$plist" || {
			echo "the installed job does not pass --baseline, so its rows would not satisfy the push gate: $(cat "$plist")"
			return 1
		}
		# And it must run in THIS repo, not wherever launchd starts.
		grep -qF "$WORK" "$plist" || {
			echo "the installed job does not cd into the repo: $(cat "$plist")"
			return 1
		}
	fi
	[[ $output == *installed* ]] || {
		echo "--install did not say what it did: $output"
		return 1
	}
}

@test "scheduler: --install is idempotent — one entry, not two" {
	# The title says "not duplicate or error" and the first version asserted
	# only the "not error" half: rc 0 twice. Remove the already-installed
	# early return from the cron branch and a second run appends a second
	# tag and line — and that test still passed, because nothing read the
	# crontab back. The duplication is the claim, so the duplication is what
	# gets counted.
	SCHED_PLATFORM=cron
	_stub_scheduler
	_sched --install
	[ "$status" -eq 0 ]
	_sched --install
	[ "$status" -eq 0 ] || {
		echo "a second --install failed (rc $status): $output"
		return 1
	}
	local n
	n=$(grep -cF "claude-workflow-core bats baseline" "$CRONTAB_FILE" 2>/dev/null || true)
	[ "$n" -eq 1 ] || {
		echo "two --install runs left $n entries, expected exactly 1: $(cat "$CRONTAB_FILE")"
		return 1
	}
}

@test "scheduler: --uninstall removes what --install wrote" {
	_stub_scheduler
	local plist="$FAKEHOME/Library/LaunchAgents/com.repbyrep.claude-workflow-core.bats-baseline.plist"
	_stub_crontab
	_sched --install
	[ "$status" -eq 0 ]
	_sched --uninstall
	[ "$status" -eq 0 ] || {
		echo "--uninstall failed (rc $status): $output"
		return 1
	}
	if [ "$(uname -s)" = "Darwin" ]; then
		[ ! -f "$plist" ] || {
			echo "--uninstall reported success but the plist is still there"
			return 1
		}
	fi
}

@test "scheduler: --uninstall removes the CRON entry, and nothing else" {
	# The cron removal was asserted on no platform: skipped on Darwin,
	# executed-but-uninspected on Linux — and it is the branch whose own
	# comment records that it once "claimed a removal it had not verified".
	# It is also the half that mutates operator state, where the failure
	# mode is a scheduler the operator believes is gone.
	SCHED_PLATFORM=cron
	_stub_scheduler
	# A pre-existing unrelated job, which must survive.
	printf '%s\n' "0 9 * * 1 echo somebody-elses-job" >"$CRONTAB_FILE"
	_sched --install
	[ "$status" -eq 0 ]
	grep -qF "claude-workflow-core bats baseline" "$CRONTAB_FILE" || {
		echo "install did not write the entry: $(cat "$CRONTAB_FILE")"
		return 1
	}
	_sched --uninstall
	[ "$status" -eq 0 ] || {
		echo "--uninstall failed (rc $status): $output"
		return 1
	}
	grep -qF "claude-workflow-core bats baseline" "$CRONTAB_FILE" && {
		echo "--uninstall reported success but the entry is still there: $(cat "$CRONTAB_FILE")"
		return 1
	}
	grep -qF "somebody-elses-job" "$CRONTAB_FILE" || {
		echo "--uninstall deleted an UNRELATED job: $(cat "$CRONTAB_FILE")"
		return 1
	}
}

@test "scheduler: an unreadable crontab REFUSES rather than replacing it" {
	# `crontab -l` rc 1 means "no crontab yet" — a normal empty start. Any
	# other rc means we do not know the contents, and writing back from an
	# assumed-empty string replaces every job the operator has with ours.
	# The uninstall path was hardened for grep's rc while the read that
	# PRODUCES its input was not.
	SCHED_PLATFORM=cron
	_stub_scheduler
	# A stub whose -l fails hard (rc 2), as a denied or broken spool does.
	cat >"$WORK/bin/crontab" <<'STUB'
#!/bin/bash
case "${1:-}" in
-l) echo "crontab: cannot read" >&2; exit 2 ;;
-) cat >"${CRONTAB_FILE:?}" ;;
esac
STUB
	chmod +x "$WORK/bin/crontab"
	printf '%s\n' "0 9 * * 1 echo precious" >"$CRONTAB_FILE"
	_sched --install
	[ "$status" -eq 2 ] || {
		echo "an unreadable crontab did not refuse (rc $status): $output"
		return 1
	}
	grep -qF precious "$CRONTAB_FILE" || {
		echo "the operator's crontab was REPLACED despite the read failing: $(cat "$CRONTAB_FILE")"
		return 1
	}
}

@test "scheduler: --verify sees the agent that --install wrote" {
	# The two halves must agree. An installer whose own verify cannot find
	# its work is how "cron may be broken" becomes unfalsifiable.
	_stub_scheduler
	_sched --install
	[ "$status" -eq 0 ]
	_sched --verify
	[[ $output == *"scheduler:  installed"* ]] || {
		echo "verify cannot see the agent install just wrote: $output"
		return 1
	}
	[[ $output != *"NOT INSTALLED"* ]] || {
		echo "verify reports NOT INSTALLED right after a successful install: $output"
		return 1
	}
}

@test "scheduler: the CRON entry it writes is complete and correct" {
	SCHED_PLATFORM=cron
	# Phase 0.5 conf 6: the cron branch's status was checked but its CONTENT
	# never was, so a CRON_LINE missing TEST_SH_FULL_OK — which a bare
	# scripts/test.sh is refused without — would install a job that can
	# never succeed, weekly, silently. The stub records what was written,
	# which is what makes this assertable at all.
	_stub_scheduler
	_sched --install
	[ "$status" -eq 0 ] || {
		echo "--install failed: $output"
		return 1
	}
	[ -s "$CRONTAB_FILE" ] || {
		echo "the cron branch wrote nothing"
		return 1
	}
	grep -q 'TEST_SH_FULL_OK=1' "$CRONTAB_FILE" || {
		echo "the cron entry omits TEST_SH_FULL_OK — a bare scripts/test.sh is refused, so this job could never succeed: $(cat "$CRONTAB_FILE")"
		return 1
	}
	grep -q -- '--baseline' "$CRONTAB_FILE" || {
		echo "the cron entry does not pass --baseline, so its rows would not satisfy the push gate: $(cat "$CRONTAB_FILE")"
		return 1
	}
}

@test "scheduler: both back-ends schedule the SAME time" {
	# ASSERT THE ARTIFACTS, not the script's text. Every assertion here used
	# to be a grep over $SCRIPT — which passes for a script that never runs,
	# fails for any equivalent refactor, and (as CR pointed out) would still
	# pass with Hour and Minute transposed in the plist, since it only
	# checked that the constants were REFERENCED. The stubs record both
	# artifacts, so the two back-ends can be compared on real output.
	_stub_scheduler

	SCHED_PLATFORM=cron
	_sched --install
	[ "$status" -eq 0 ] || {
		echo "the cron install failed (rc $status): $output"
		return 1
	}
	[[ $output == *installed* ]] || {
		echo "the cron install did not report what it did: $output"
		return 1
	}
	local cron_line
	cron_line=$(grep -F "claude-workflow-core" -A1 "$CRONTAB_FILE" | tail -1)
	[ -n "$cron_line" ] || {
		echo "no cron line was written: $(cat "$CRONTAB_FILE")"
		return 1
	}
	local c_min c_hour c_wday
	c_min=$(printf '%s\n' "$cron_line" | awk '{print $1}')
	c_hour=$(printf '%s\n' "$cron_line" | awk '{print $2}')
	c_wday=$(printf '%s\n' "$cron_line" | awk '{print $5}')

	SCHED_PLATFORM=launchd
	_sched --install
	# ASSERT THE STATUS TOO. A failed `launchctl bootstrap` still writes the
	# plist, so the artifact checks below would pass after an install that
	# did not take — which is exactly the written-but-not-loaded state this
	# script now exits 1 for.
	[ "$status" -eq 0 ] || {
		echo "the launchd install failed (rc $status): $output"
		return 1
	}
	[[ $output == *installed* ]] || {
		echo "the launchd install did not report what it did: $output"
		return 1
	}
	local plist="$FAKEHOME/Library/LaunchAgents/com.repbyrep.claude-workflow-core.bats-baseline.plist"
	[ -s "$plist" ] || {
		echo "no plist was written"
		return 1
	}
	local p_min p_hour p_wday
	p_wday=$(sed -n 's:.*<key>Weekday</key><integer>\([0-9]*\)</integer>.*:\1:p' "$plist" | head -1)
	p_hour=$(sed -n 's:.*<key>Hour</key><integer>\([0-9]*\)</integer>.*:\1:p' "$plist" | head -1)
	p_min=$(sed -n 's:.*<key>Minute</key><integer>\([0-9]*\)</integer>.*:\1:p' "$plist" | head -1)

	[ -n "$p_wday" ] && [ -n "$p_hour" ] && [ -n "$p_min" ] || {
		echo "could not parse the schedule out of the plist: $(cat "$plist")"
		return 1
	}
	[ "$c_min" = "$p_min" ] && [ "$c_hour" = "$p_hour" ] && [ "$c_wday" = "$p_wday" ] || {
		echo "the two back-ends schedule DIFFERENT times — cron=${c_wday} ${c_hour}:${c_min}, launchd=${p_wday} ${p_hour}:${p_min}"
		return 1
	}
}

@test "scheduler: a jq failure is UNDETERMINABLE, not 'never run'" {
	# Same empty last_ts either way, completely different remedy: one is
	# "install the scheduler", the other is "install jq". Reporting the
	# first for the second sends the operator down the wrong path.
	#
	# Forced with a jq stub that fails, earlier on PATH than the real one.
	mkdir -p "$WORK/bin"
	printf '#!/bin/bash\necho "jq: simulated failure" >&2\nexit 5\n' >"$WORK/bin/jq"
	chmod +x "$WORK/bin/jq"
	printf '{"ts":"2099-01-01T00:00:00Z","baseline":true}\n' >"$RUN_LOG"
	# Through _sched, so the jq stub sits on the SAME contained PATH every
	# other invocation uses — a bare `bash -c` here rebuilt the environment
	# by hand and reached the real launchd through _install_state.
	_sched --verify
	[ "$status" -ne 0 ]
	[[ $output == *UNDETERMINABLE* ]] || {
		echo "a jq failure was reported as a missing baseline: $output"
		return 1
	}
	[[ $output == *"NOT the same as"* ]] || {
		echo "the message does not distinguish the two cases: $output"
		return 1
	}
}

@test "#2645: the scheduled job runs the suite under bash 3.2 AND a modern bash, through --shell" {
	SCHED_PLATFORM=cron
	_stub_scheduler
	export SCHED_NEW_BASH=/opt/example/bin/bash
	_sched --install
	[ "$status" -eq 0 ] || {
		echo "--install failed: $output"
		return 1
	}
	grep -qF -- 'scripts/test.sh --baseline --shell /bin/bash;' "$CRONTAB_FILE" || {
		echo "no bash 3.2 run in the cron entry: $(cat "$CRONTAB_FILE")"
		return 1
	}
	grep -qF -- 'scripts/test.sh --baseline --shell /opt/example/bin/bash;' "$CRONTAB_FILE" || {
		echo "no modern-bash run in the cron entry: $(cat "$CRONTAB_FILE")"
		return 1
	}
	# Both runs, and their output, sit inside the cd and the log redirect.
	grep -qE -- '&& \{ export PATH=[^ ;]+; .*; exit \$rc; \} >>' "$CRONTAB_FILE" || {
		echo "the two runs are not grouped after the cd: $(cat "$CRONTAB_FILE")"
		return 1
	}
	# --full is not a scripts/test.sh flag; the old job died on it.
	if grep -qF -- '--full' "$CRONTAB_FILE"; then
		echo "the job still passes --full: $(cat "$CRONTAB_FILE")"
		return 1
	fi
}

@test "#2726: the job ends with an error when either of its two runs does" {
	SCHED_PLATFORM=cron
	_stub_scheduler
	export SCHED_NEW_BASH=/opt/example/bin/bash
	mkdir "$WORK/scripts"
	printf '#!/bin/bash\necho "$3"\n[ "$3" != "$(cat failing)" ]\n' >"$WORK/scripts/test.sh"
	chmod +x "$WORK/scripts/test.sh"
	_sched --install
	[ "$status" -eq 0 ]
	local job failing log="$WORK/.claude/logs/bats-baseline.log"
	job=$(grep -F 'scripts/test.sh' "$CRONTAB_FILE" | cut -d ' ' -f 6-)
	for failing in /bin/bash /opt/example/bin/bash; do
		echo "$failing" >"$WORK/failing"
		rm -f "$log"
		run bash -c "$job"
		[ "$status" -ne 0 ] || {
			echo "a failure under $failing went unnoticed"
			return 1
		}
		# The second run happens either way.
		[ "$(grep -v '^baseline job: ' "$log")" = $'/bin/bash\n/opt/example/bin/bash' ]
	done
	echo none >"$WORK/failing"
	run bash -c "$job"
	[ "$status" -eq 0 ]
}

@test "#2726, #2730: --verify tells a job that an older version installed from its own" {
	local entry part
	_stub_scheduler
	export SCHED_NEW_BASH=/opt/example/bin/bash
	# With a fresh baseline only the job can make --verify fail.
	printf '{"ts":"%s","baseline":true}\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >"$RUN_LOG"
	for SCHED_PLATFORM in launchd cron; do
		entry=$CRONTAB_FILE
		[ "$SCHED_PLATFORM" = cron ] ||
			entry="$FAKEHOME/Library/LaunchAgents/com.repbyrep.claude-workflow-core.bats-baseline.plist"
		_sched --install
		[ "$status" -eq 0 ] || return 1
		# Without what the older versions lacked: its own exit code (0.35.2), its
		# search path and its lines in the log (0.36.1).
		for part in 'exit \$rc' 'export PATH=[^;]*' 'echo "baseline job: started[^;]*'; do
			sed -i.old "s| $part;||" "$entry"
			! cmp -s "$entry" "$entry.old" || return 1
			_sched --verify
			[ "$status" -eq 1 ] || return 1
			[[ $output == *"scheduler:  OUTDATED"*"--install"* ]] || return 1
			_sched --dry-run
			[[ $output == *"installed now: yes"* ]] || return 1
			_sched --install
			[ "$status" -eq 0 ] || return 1
			_sched --verify
			[ "$status" -eq 0 ] || return 1
			[[ $output == *"scheduler:  installed and loaded"* ]] || return 1
		done
	done
	# Another repository's current entry says nothing about this one's.
	sed -i.own 's|cd [^ ]*|cd /other/repo|' "$CRONTAB_FILE"
	_sched --verify
	[ "$status" -eq 1 ] || return 1
	[[ $output == *"scheduler:  NOT INSTALLED"* ]] || return 1
	sed 's/ exit [^;]*;//' "$CRONTAB_FILE.own" >>"$CRONTAB_FILE"
	_sched --verify
	[ "$status" -eq 1 ] || return 1
	[[ $output == *"scheduler:  OUTDATED"* ]] || return 1
}

@test "#2645: --install refuses when no bash 4+ can be found" {
	SCHED_PLATFORM=cron
	_stub_scheduler
	export SCHED_NEW_BASH=""
	export SCHED_BASH_CANDIDATES=/nonexistent/bash
	_sched --install
	[ "$status" -eq 2 ] || {
		echo "--install with no modern bash returned $status, expected 2: $output"
		return 1
	}
	case "$output" in
	*"no bash 4+ found"*) ;;
	*)
		echo "the refusal does not say why: $output"
		return 1
		;;
	esac
	[ ! -s "$CRONTAB_FILE" ] || {
		echo "a one-shell job was installed anyway: $(cat "$CRONTAB_FILE")"
		return 1
	}
}

@test "#2730: the job finds the test program in the bare environment of launchd and cron" {
	_stub_scheduler
	mkdir "$WORK/scripts" "$WORK/brew"
	export SCHED_NEW_BASH=/opt/example/bin/bash SCHED_PATH="$WORK/brew"
	printf '#!/bin/sh\n' >"$WORK/brew/bats"
	printf '#!/bin/bash\ncommand -v bats >>found\n' >"$WORK/scripts/test.sh"
	chmod +x "$WORK/brew/bats" "$WORK/scripts/test.sh"
	for SCHED_PLATFORM in launchd cron; do
		_sched --install
		[ "$status" -eq 0 ] || return 1
		rm -f "$WORK/found"
		_run_job
		[ "$(cat "$WORK/found")" = "$WORK/brew/bats"$'\n'"$WORK/brew/bats" ] || {
			echo "$SCHED_PLATFORM: the two runs found: $(cat "$WORK/found")"
			return 1
		}
	done
}

@test "#2730: the job looks in Homebrew's folders, and before that in the ones it is told" {
	_stub_scheduler
	unset SCHED_PATH
	_sched --dry-run
	[ "$status" -eq 0 ]
	case "$output" in
	*"{ export PATH=/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin; "*) ;;
	*)
		echo "not the default search path: $output"
		return 1
		;;
	esac
	# Naming the folder of bats costs the job none of its other programs.
	export SCHED_PATH=/opt/example/bin
	_sched --dry-run
	[[ $output == *"{ export PATH=/opt/example/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin; "* ]]
}

@test "#2730: --install refuses when the job would not find the test program" {
	! PATH=/usr/bin:/bin:/usr/sbin:/sbin command -v bats >/dev/null || skip "this system keeps bats in its own folders (#2730)"
	_stub_scheduler
	mkdir "$WORK/empty"
	unset SCHED_PATH
	export SCHED_NEW_BASH=/opt/example/bin/bash SCHED_BREW_PATH="$WORK/empty"
	for SCHED_PLATFORM in launchd cron; do
		_sched --install
		[ "$status" -eq 2 ] || return 1
		case "$output" in
		*"no bats on the job's search path ($WORK/empty:"*"in every call of this script"*) ;;
		*)
			echo "the refusal does not say why: $output"
			return 1
			;;
		esac
	done
	[ ! -s "$CRONTAB_FILE" ]
	[ ! -e "$FAKEHOME/Library/LaunchAgents" ]
}

@test "#2730: a search path that could break out of the plist or the crontab line is refused" {
	_stub_scheduler
	for SCHED_PATH in '/my tools/bin' '/bin;id' '/bin</string>' '/bin%x' '$(id)' $'/bin\n* * * * * id'; do
		export SCHED_PATH
		_sched --install
		[ "$status" -eq 2 ] || return 1
		case "$output" in
		*"SCHED_PATH contains a character"*) ;;
		*)
			echo "not refused for what it holds: $SCHED_PATH: $output"
			return 1
			;;
		esac
	done
	[ ! -s "$CRONTAB_FILE" ]
	[ ! -e "$FAKEHOME/Library/LaunchAgents" ]
}

@test "#2730: --verify says when the job's last run failed, and where its log is" {
	local root log
	_stub_scheduler
	root=$(git -C "$WORK" rev-parse --show-toplevel)
	log="$root/.claude/logs/bats-baseline.log"
	export SCHED_NEW_BASH=/opt/example/bin/bash
	# With a fresh baseline only the job can make --verify fail.
	printf '{"ts":"%s","baseline":true}\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >"$RUN_LOG"
	mkdir "$WORK/scripts"
	# A suite's output can hold anything, a NUL byte too.
	printf '#!/bin/bash\nprintf "a\\0b\\n"\necho "the reason" >&2\nexit "$(cat code)"\n' >"$WORK/scripts/test.sh"
	chmod +x "$WORK/scripts/test.sh"
	for SCHED_PLATFORM in launchd cron; do
		rm -f "$log"
		_sched --install
		[ "$status" -eq 0 ] || return 1
		_sched --verify
		[ "$status" -eq 0 ] || return 1
		echo 2 >"$WORK/code"
		run _run_job
		[ "$status" -eq 2 ] || return 1
		_sched --verify
		[ "$status" -eq 1 ] || return 1
		[[ $output == *"scheduler:  the job's last run FAILED (exit code 2, "*"). Its log: $log"* ]] || {
			echo "$SCHED_PLATFORM: the failed run is not named: $output"
			return 1
		}
		grep -aqx 'the reason' "$log" || {
			echo "$SCHED_PLATFORM: what the run said on stderr isn't in that log"
			return 1
		}
		echo 0 >"$WORK/code"
		run _run_job
		[ "$status" -eq 0 ] || return 1
		_sched --verify
		[ "$status" -eq 0 ] || {
			echo "$SCHED_PLATFORM: a problem after a good run: $output"
			return 1
		}
	done
	# Started, and no end: a run that goes on, until its log stood still for an hour.
	echo 'baseline job: started Sun Dec 27 03:00:00 EST 2026' >>"$log"
	_sched --verify
	[ "$status" -eq 0 ]
	touch -t "$(_minutes_ago 55)" "$log"
	_sched --verify
	[ "$status" -eq 0 ]
	touch -t "$(_minutes_ago 65)" "$log"
	_sched --verify
	[ "$status" -eq 1 ]
	[[ $output == *"last run FAILED (cut off, started Sun Dec 27 03:00:00 EST 2026). Its log: $log"* ]]
}
_minutes_ago() { date -v-"$1"M +%Y%m%d%H%M 2>/dev/null || date -d "$1 minutes ago" +%Y%m%d%H%M; }

@test "#2730: --verify in another checkout reads the log of the one job that launchd has" {
	local root
	_stub_scheduler
	export SCHED_PLATFORM=launchd SCHED_NEW_BASH=/opt/example/bin/bash
	git -C "$WORK" -c user.name=t -c user.email=t@example.com commit -q --allow-empty -m x
	git -C "$WORK" worktree add -q "$WORK/other"
	root=$(git -C "$WORK" rev-parse --show-toplevel)
	# The job writes its rows in the checkout that installed it, and the other
	# one has none. With a fresh one only the job can make --verify fail.
	printf '{"ts":"%s","baseline":true}\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >"$RUN_LOG"
	_sched --install
	[ "$status" -eq 0 ]
	_sched --verify "$WORK/other"
	[ "$status" -eq 0 ]
	echo 'baseline job: ended with exit code 1, Sun Dec 27 03:50:00 EST 2026' >"$WORK/.claude/logs/bats-baseline.log"
	_sched --verify "$WORK/other"
	[ "$status" -eq 1 ]
	[[ $output == *"last run FAILED (exit code 1, Sun Dec 27 03:50:00 EST 2026). Its log: $root/.claude/logs/bats-baseline.log"* ]]
}

@test "#2730: --verify also says when launchd couldn't start the job, or when the job's log can't be read or written" {
	local log="$WORK/.claude/logs/bats-baseline.log"
	[ "$(id -u)" != 0 ] || skip "root reads any file (#2730)"
	_stub_scheduler
	export SCHED_PLATFORM=launchd SCHED_NEW_BASH=/opt/example/bin/bash
	printf '{"ts":"%s","baseline":true}\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >"$RUN_LOG"
	_sched --install
	[ "$status" -eq 0 ]
	# No log, one that an older version of the job wrote, and a good run's.
	for line in '' 'ERROR: bats not installed' 'baseline job: ended with exit code 0, Sun Dec 20 03:50:00 EST 2026'; do
		rm -f "$log"
		[ -z "$line" ] || echo "$line" >"$log"
		for says in '(never exited)' 0; do
			printf '\tstate = not running\n\tlast exit code = %s\n' "$says" >"$LAUNCHCTL_STATE.says"
			_sched --verify
			[ "$status" -eq 0 ] || return 1
		done
		# What launchd says when it can't write the log, which then holds nothing new.
		printf '\tstate = not running\n\tlast exit code = 78: EX_CONFIG\n' >"$LAUNCHCTL_STATE.says"
		_sched --verify
		[ "$status" -eq 1 ] || return 1
		[[ $output == *"the job's last run FAILED (exit code 78: EX_CONFIG, by launchd). Its log: "* ]] || return 1
	done
	rm "$LAUNCHCTL_STATE.says"
	# After the next login launchd has forgotten that, and cron never says it.
	chmod 444 "$log"
	_sched --verify
	[ "$status" -eq 1 ]
	[[ $output == *"the job CANNOT START — its log can't be written: "*"/bats-baseline.log"* ]] || return 1
	chmod 200 "$log"
	_sched --verify
	[ "$status" -eq 1 ]
	[[ $output == *"the job's log exists but cannot be read"* ]] || return 1
	rm -f "$log"
	chmod 555 "${log%/*}"
	_sched --verify
	chmod 755 "${log%/*}"
	[ "$status" -eq 1 ]
	[[ $output == *"the job CANNOT START"* ]] || return 1
	# launchd makes a folder that isn't there.
	rm -r "${log%/*}"
	_sched --verify
	[[ $output != *"CANNOT START"* ]]
}

@test "#2709: --install replaces an older cron entry, and --uninstall removes one by its tag" {
	SCHED_PLATFORM=cron
	_stub_scheduler
	export SCHED_NEW_BASH=/opt/example/bin/bash
	# What an older version of this script installed, beside another job. It
	# names the repository by git's top level, symlinks resolved.
	local root
	root=$(git -C "$WORK" rev-parse --show-toplevel) || return 1
	printf '%s\n' '0 1 * * * other-job' '# claude-workflow-core bats baseline (#2642)' \
		"0 3 * * 0 cd $root && TEST_SH_FULL_OK=1 scripts/test.sh --baseline --full >>/tmp/x.log 2>&1" >"$CRONTAB_FILE"
	_sched --install
	[ "$status" -eq 0 ] || {
		echo "--install failed: $output"
		return 1
	}
	if grep -qF -- '--full' "$CRONTAB_FILE"; then
		echo "the older entry survived a re-install: $(cat "$CRONTAB_FILE")"
		return 1
	fi
	grep -qF -- '--shell /opt/example/bin/bash;' "$CRONTAB_FILE" || {
		echo "the new entry was not written: $(cat "$CRONTAB_FILE")"
		return 1
	}
	[ "$(grep -cF '# claude-workflow-core bats baseline (#2642)' "$CRONTAB_FILE")" -eq 1 ] || return 1
	grep -qx '0 1 \* \* \* other-job' "$CRONTAB_FILE" || return 1
	# Uninstall by the tag, even for the older command line.
	printf '%s\n' '0 1 * * * other-job' '# claude-workflow-core bats baseline (#2642)' \
		"0 3 * * 0 cd $root && TEST_SH_FULL_OK=1 scripts/test.sh --baseline --full >>/tmp/x.log 2>&1" >"$CRONTAB_FILE"
	_sched --uninstall
	[ "$status" -eq 0 ] || return 1
	if grep -qF -e 'bats baseline' -e 'scripts/test.sh' "$CRONTAB_FILE"; then
		echo "--uninstall left the older entry: $(cat "$CRONTAB_FILE")"
		return 1
	fi
	grep -qx '0 1 \* \* \* other-job' "$CRONTAB_FILE" || return 1
}

@test "#2709: a job someone put right after the tag line is kept" {
	SCHED_PLATFORM=cron
	_stub_scheduler
	export SCHED_NEW_BASH=/opt/example/bin/bash
	# A tag with no baseline line under it, then an unrelated job.
	printf '%s\n' '# claude-workflow-core bats baseline (#2642)' '30 2 * * * unrelated-job' >"$CRONTAB_FILE"
	_sched --uninstall
	[ "$status" -eq 0 ] || return 1
	grep -qx '30 2 \* \* \* unrelated-job' "$CRONTAB_FILE" || {
		echo "--uninstall deleted the job after the tag: $(cat "$CRONTAB_FILE")"
		return 1
	}
	printf '%s\n' '# claude-workflow-core bats baseline (#2642)' '30 2 * * * unrelated-job' >"$CRONTAB_FILE"
	_sched --install
	[ "$status" -eq 0 ] || return 1
	grep -qx '30 2 \* \* \* unrelated-job' "$CRONTAB_FILE" || {
		echo "--install deleted the job after the tag: $(cat "$CRONTAB_FILE")"
		return 1
	}
}

@test "#2709: another repository's test job after the tag is never removed" {
	SCHED_PLATFORM=cron
	_stub_scheduler
	export SCHED_NEW_BASH=/opt/example/bin/bash
	local other='30 2 * * * cd /other/repo && scripts/test.sh --affected'
	printf '%s\n' '# claude-workflow-core bats baseline (#2642)' "$other" >"$CRONTAB_FILE"
	_sched --uninstall
	[ "$status" -eq 0 ] || return 1
	grep -qxF "$other" "$CRONTAB_FILE" || {
		echo "--uninstall removed another repository's job: $(cat "$CRONTAB_FILE")"
		return 1
	}
	printf '%s\n' '# claude-workflow-core bats baseline (#2642)' "$other" >"$CRONTAB_FILE"
	_sched --install
	[ "$status" -eq 0 ] || return 1
	grep -qxF "$other" "$CRONTAB_FILE" || {
		echo "--install removed another repository's job: $(cat "$CRONTAB_FILE")"
		return 1
	}
	local root
	root=$(git -C "$WORK" rev-parse --show-toplevel) || return 1
	grep -qF -- "cd $root && { export PATH=" "$CRONTAB_FILE" || {
		echo "--install did not add this repository's entry: $(cat "$CRONTAB_FILE")"
		return 1
	}
	# A re-install finds this repository's entry under the second tag.
	_sched --install
	[ "$status" -eq 0 ] || return 1
	case "$output" in
	*"already installed"*) ;;
	*)
		echo "a re-install did not find the entry: $output"
		return 1
		;;
	esac
	# The tag over the other job stays with it.
	[ "$(grep -cxF '# claude-workflow-core bats baseline (#2642)' "$CRONTAB_FILE")" -eq 2 ] || return 1
	_sched --uninstall
	[ "$status" -eq 0 ] || return 1
	[ "$(cat "$CRONTAB_FILE")" = "$(printf '%s\n' '# claude-workflow-core bats baseline (#2642)' "$other")" ] || {
		echo "--uninstall did not leave exactly the other job and its tag: $(cat "$CRONTAB_FILE")"
		return 1
	}
}
