#!/bin/bash
set -euo pipefail
# (#2642) The weekly bats-baseline scheduler.
#
# TWO HOOKS HAVE CITED THIS FILE AS THE REMEDY SINCE v4.23-V, AND IT DID
# NOT EXIST:
#
#   hooks/pre-push-pipeline-gate.sh      "rely on weekly baseline cron
#                                         (check: ... --verify)"
#   hooks/session-start-report.sh        "install via ..."
#   hooks/session-start-report.sh        "The weekly run of all tests is N
#                                         days old. See ... --verify"
#
# (Line numbers deliberately omitted. The first version cited :859; this
# branch then moved that line twice, to :884 and back to :858, so the
# correction drifted as fast as the thing it corrected. A citation that
# drifts is worse than none — it sends the reader somewhere wrong with
# confidence. Grep for the message instead.)
#
# So the push gate's 7-day baseline fallback (its CUTOFF_7D arm) has never
# once fired — `grep -c '"baseline":true' .claude/logs/bats-run.jsonl`
# returned 0 across the whole log — and session-start-report has been
# telling the operator to run a command that would fail with "No such
# file". An error message pointing at nothing is worse than none: it reads
# as a supported path and costs a debugging detour to discover it is not.
#
# WHY THIS MATTERS MORE NOW (#2642): bats deliberately does NOT run in CI —
# a 15-18 minute serial suite on billed Actions minutes is the wrong trade.
# The enforcement is entirely local: per-file content-hash pass rows from
# the commit gate, plus this weekly baseline as the backstop for files
# nobody has touched lately. With CI ruled out, the baseline is the only
# thing standing behind the per-file runs, so it has to actually exist.
#
# WHAT IT SCHEDULES
#
#   TEST_SH_FULL_OK=1 scripts/test.sh --baseline --shell /bin/bash
#   TEST_SH_FULL_OK=1 scripts/test.sh --baseline --shell <Homebrew bash>
#
# (#2645 item 4) The whole suite twice: under bash 3.2, which stock macOS
# runs, and under a modern bash. The two runs prove different things
# (AGENTS.md), so the gates count a baseline only when both passed
# (_lib/test-pass.sh); each row records the bash it ran under. The job ends
# with an error when either run does (#2726): it used to end like the second,
# so whoever asked launchd about it never heard of a failure in the first. The old
# command passed `--full`, a flag scripts/test.sh does not have: it would have
# failed at once, every week, had the job ever been installed.
#
# (#2730) Both get SCHED_PATH as their search path. launchd and cron start a
# job without Homebrew's folders, where bats is: the first scheduled run ended
# within a second, without a test, while every run by hand worked. The job also
# writes its start and its end into its log, where --verify reads how the last
# run went: launchd forgets that at the next login, and cron never knows it.
#
# `--baseline` stamps every JSONL row with `baseline: true`, which is what
# the push gate's 7-day window reads. `TEST_SH_FULL_OK=1` is required
# because a bare `scripts/test.sh` is refused by design (it defeats the
# iteration loop); a scheduled run is exactly the sanctioned exception.
#
# Usage:
#   install-bats-baseline-scheduler.sh --install   # launchd (macOS) / cron
#   install-bats-baseline-scheduler.sh --verify    # is it installed + fresh?
#   install-bats-baseline-scheduler.sh --uninstall
#   install-bats-baseline-scheduler.sh --dry-run   # print, change nothing
#
# Exit: 0 ok · 1 verify found a problem · 2 usage/precondition

# NO `|| pwd` fallback. This script SCHEDULES a command that cds into
# REPO_ROOT and runs the test suite weekly. Falling back to the current
# directory means scheduling a job against wherever the operator happened
# to be standing — which will not be a repo, so the job fails silently
# every week, and the backstop this whole change exists to provide reports
# itself installed. Outside a repo there is no right answer, so refuse.
REPO_ROOT=$(git rev-parse --show-toplevel 2>/dev/null) || REPO_ROOT=""
if [ -z "$REPO_ROOT" ]; then
	echo "install-bats-baseline-scheduler: not inside a git repository — refusing to schedule a job against an arbitrary directory" >&2
	exit 2
fi
cd "$REPO_ROOT" || exit 2

# The repo path is interpolated into an XML document AND into a crontab
# line AND into a `bash -lc` command string. Each has different
# metacharacters, and the security pass demonstrated all three: a path
# containing `</string>` injects extra ProgramArguments that launchd then
# executes weekly; a path containing a newline injects a whole additional
# crontab entry; `;` or `$(...)` is shell injection into the scheduled
# command. A `%` truncates a cron command, and a bare space breaks the `cd`
# so the job silently never runs.
#
# Escaping correctly for three grammars at once is the kind of thing that
# is wrong in one of them. REFUSING is the honest move: these characters do
# not belong in a repository path, the operator can see the problem
# immediately, and nothing is scheduled from an ambiguous string.
#
# Stated as an ALLOW-LIST, not a deny-list. The first version enumerated
# the dangerous characters and got the bracket-expression escaping wrong,
# refusing this repo's own perfectly ordinary path — a deny-list has to be
# exhaustive across three grammars AND correctly escaped, and it was
# neither. An allow-list is wrong only in the safe direction: it refuses a
# path it could have handled, and says so.
case "$REPO_ROOT" in
*[!a-zA-Z0-9/._-]*)
	echo "install-bats-baseline-scheduler: REFUSING — the repository path contains a character that cannot be safely written into a launchd plist or a crontab line:" >&2
	echo "  $REPO_ROOT" >&2
	echo "  Scheduling from it risks injecting extra arguments or an extra cron entry. Move the repo to a path without spaces, quotes, or shell/XML metacharacters." >&2
	exit 2
	;;
esac

LABEL="com.repbyrep.claude-workflow-core.bats-baseline"
PLIST="$HOME/Library/LaunchAgents/${LABEL}.plist"
LOG_DIR="$REPO_ROOT/.claude/logs"
BASELINE_LOG="$LOG_DIR/bats-baseline.log"
RUN_LOG="$LOG_DIR/bats-run.jsonl"
# Sunday 03:00 local. Weekly, matching the push gate's 7-day window.
#
# ONE definition, consumed by both back-ends. It was written twice — once
# in CRON_LINE and once in the plist's StartCalendarInterval — so a change
# to one would have silently left the platforms on different schedules,
# and nothing compares them.
SCHED_WEEKDAY=0 # 0 = Sunday, in both cron's and launchd's numbering
SCHED_HOUR=3
SCHED_MINUTE=0
# The two shells (#2645 item 4). The modern one is Homebrew's, found once
# here; SCHED_NEW_BASH overrides it (testing, or a bash elsewhere).
SCHED_OLD_BASH=${SCHED_OLD_BASH:-/bin/bash}
if [ -z "${SCHED_NEW_BASH:-}" ]; then
	for _b in ${SCHED_BASH_CANDIDATES:-/opt/homebrew/bin/bash /usr/local/bin/bash}; do
		if [ -x "$_b" ]; then
			SCHED_NEW_BASH=$_b
			break
		fi
	done
fi
SCHED_NEW_BASH=${SCHED_NEW_BASH:-}
# Where the job looks for programs (#2730): in the folders that SCHED_PATH
# names, then in Homebrew's (SCHED_BREW_PATH: testing) and the system's. Never
# this shell's path: --verify compares the installed command with the one it
# would write.
SCHED_PATH=${SCHED_PATH:+$SCHED_PATH:}${SCHED_BREW_PATH:-/opt/homebrew/bin:/usr/local/bin}:/usr/bin:/bin:/usr/sbin:/sbin
case "$SCHED_PATH" in
*[!a-zA-Z0-9/._:-]*)
	echo "install-bats-baseline-scheduler: REFUSING — SCHED_PATH contains a character that cannot be safely written into a launchd plist or a crontab line:" >&2
	echo "  $SCHED_PATH" >&2
	exit 2
	;;
esac
# No "&", "<" or "%" in the command: it goes into the plist and the crontab as it is.
SCHED_CMD="{ export PATH=$SCHED_PATH; echo \"baseline job: started \$(date)\"; TEST_SH_FULL_OK=1 scripts/test.sh --baseline --shell $SCHED_OLD_BASH; rc=\$?; TEST_SH_FULL_OK=1 scripts/test.sh --baseline --shell ${SCHED_NEW_BASH:-<no-bash-4+>}; rc=\$((rc | \$?)); echo \"baseline job: ended with exit code \$rc, \$(date)\"; exit \$rc; }"
CRON_LINE="$SCHED_MINUTE $SCHED_HOUR * * $SCHED_WEEKDAY cd $REPO_ROOT && $SCHED_CMD >>$BASELINE_LOG 2>&1"
CRON_TAG="# claude-workflow-core bats baseline (#2642)"

_usage() {
	# A here-doc, not `sed -n '4,40p' "$0"`. The range was already wrong —
	# it stopped at the "# Usage:" header and printed none of the usage —
	# and a hand-maintained line range over the file's own comments is the
	# same drifting-citation defect the header of this file complains
	# about, one screen further down.
	cat >&2 <<'USAGE'
install-bats-baseline-scheduler.sh — weekly bats baseline scheduler

  --install     schedule it (launchd on macOS, cron elsewhere)
  --verify      is it scheduled, and did it actually run? (default)
  --uninstall   remove it
  --dry-run     print what would be scheduled, change nothing

Env, the same in every call:
  SCHED_PATH=DIR[:DIR...]       where bats is, if not in Homebrew's folders,
                                which the job looks in too
  SCHED_NEW_BASH=FILE           a bash 4+, if not Homebrew's
  SCHED_PLATFORM=launchd|cron   force a back-end (testing)

Exit: 0 ok · 1 verify found a problem · 2 usage/precondition
USAGE
	exit 2
}

# SCHED_PLATFORM overrides the auto-detected back-end. It exists so the
# cron path can be exercised on a macOS developer machine — without it the
# entire cron half is unreachable on the only platform this suite runs on,
# and the tests that claim to check it assert nothing. The test suite
# passed a `_FORCE_CRON` that this script never read, which is exactly that
# failure wearing the appearance of coverage.
_platform() {
	case "${SCHED_PLATFORM:-}" in
	launchd | cron)
		printf '%s\n' "$SCHED_PLATFORM"
		return 0
		;;
	'') ;;
	*)
		echo "install-bats-baseline-scheduler: SCHED_PLATFORM must be 'launchd' or 'cron', got '$SCHED_PLATFORM'" >&2
		exit 2
		;;
	esac
	case "$(uname -s)" in
	Darwin) printf 'launchd\n' ;;
	*) printf 'cron\n' ;;
	esac
}

# Resolved ONCE. It cannot change within a run, and it was being recomputed
# through a command substitution seven times.
PLATFORM=$(_platform)

_plist_body() {
	# StartCalendarInterval, not StartInterval: a laptop that was asleep at
	# 03:00 Sunday runs the job when it next wakes, which is the behaviour
	# a weekly backstop wants. StartInterval would silently skip the week.
	cat <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>${LABEL}</string>
  <key>ProgramArguments</key>
  <array>
    <string>/bin/bash</string>
    <string>-lc</string>
    <string>cd ${REPO_ROOT} &amp;&amp; ${SCHED_CMD}</string>
  </array>
  <key>StartCalendarInterval</key>
  <dict>
    <key>Weekday</key><integer>${SCHED_WEEKDAY}</integer>
    <key>Hour</key><integer>${SCHED_HOUR}</integer>
    <key>Minute</key><integer>${SCHED_MINUTE}</integer>
  </dict>
  <key>StandardOutPath</key><string>${BASELINE_LOG}</string>
  <key>StandardErrorPath</key><string>${BASELINE_LOG}</string>
  <key>RunAtLoad</key><false/>
</dict>
</plist>
PLIST
}

# Three states, not two. "the plist is on disk" is a PROXY for "launchd
# knows about this job", and they come apart on the path this script itself
# creates: _install treats a failed `launchctl bootstrap` as non-fatal and
# leaves the plist behind, after which a file check reports "installed"
# for a job launchd has never heard of — the unfalsifiable "cron may be
# broken" state this script exists to end.
#
# A job that runs another command than this version writes is outdated: an
# older version installed it, and its runs can prove less (#2726).
#
# Echoes: loaded | outdated | written-not-loaded | absent | unknown
_install_state() {
	case "$PLATFORM" in
	launchd)
		# launchctl's rc distinguishes "no such service" from "could not
		# ask" — 113 is the not-found code, anything else means the query
		# itself failed and the answer is UNKNOWN, not absent. Collapsing
		# them would report a job as missing when launchctl is simply
		# unavailable, and the remedy for those differs.
		local lrc=0
		launchctl print "gui/$(id -u)/${LABEL}" >/dev/null 2>&1 || lrc=$?
		if [ "$lrc" -eq 0 ]; then
			if grep -qF -- "$SCHED_CMD" "$PLIST" 2>/dev/null; then
				printf 'loaded\n'
			else
				printf 'outdated\n'
			fi
		elif [ "$lrc" -ne 113 ]; then
			# ANY rc other than 0 or 113 means the QUERY failed, not that the
			# job is absent — no gui domain over ssh, denied, broken launchd.
			# The first version additionally required launchctl to be MISSING,
			# which made this arm nearly unreachable and sent every real query
			# failure to the absent/written branches instead.
			printf 'unknown\n'
		elif [ -f "$PLIST" ]; then
			printf 'written-not-loaded\n'
		else
			printf 'absent\n'
		fi
		;;
	cron)
		local out crc=0
		out=$(crontab -l 2>/dev/null) || crc=$?
		out=$(_cron_entry <<<"$out")
		if [ "$crc" -gt 1 ]; then
			printf 'unknown\n'
		elif [ -z "$out" ]; then
			printf 'absent\n'
		elif grep -qF -- "$SCHED_CMD" <<<"$out"; then
			printf 'loaded\n'
		else
			printf 'outdated\n'
		fi
		;;
	esac
}

# The log that the job writes to. launchd has one job for this Mac, and its log
# is in the checkout that installed it, which may be another one than this.
_job_log() {
	local log=""
	[ "$PLATFORM" != launchd ] || log=$(sed -n 's|.*<key>StandardOutPath</key><string>\(.*\)</string>.*|\1|p' "$PLIST" 2>/dev/null) || true
	printf '%s\n' "${log:-$BASELINE_LOG}"
}

# How the job's last run went wrong, by the two lines that it writes into its
# log $1, or by launchd: when that can't write the log, it starts nothing, and
# only its exit code says so. Empty when the run ended well, when it goes on,
# or when there was none.
_last_failure() {
	local last code=""
	last=$(grep -a '^baseline job: ' "$1" 2>/dev/null | tail -1) || last=""
	last=${last#baseline job: }
	case "$last" in
	'' | 'ended with exit code 0, '*)
		[ "$PLATFORM" != launchd ] || code=$(launchctl print "gui/$(id -u)/${LABEL}" 2>/dev/null | sed -n 's/^[[:space:]]*last exit code = //p') || true
		case "$code" in
		'' | 0 | '(never exited)') ;;
		*) printf 'exit code %s, by launchd\n' "$code" ;;
		esac
		;;
	'ended with '*) printf '%s\n' "${last#ended with }" ;;
	# A suite writes a line when it ends, and none takes an hour.
	*) [ -z "$(find "$1" -mmin +60)" ] || printf 'cut off, %s\n' "$last" ;;
	esac
}

_is_installed() {
	case "$(_install_state)" in loaded | outdated) ;; *) return 1 ;; esac
}

# This repository's cron entry is the tag line and, right after it, a job
# that cds into $REPO_ROOT and runs scripts/test.sh --baseline: the line any
# version of this script wrote. A tag over any other job, another
# repository's included, is not this entry, and neither line is touched
# (CR on #2709). _cron_entry prints this entry's job line; _cron_without_entry
# prints the crontab without the entry, and without any untagged copy of the
# current line.
_CRON_OURS_AWK='function ours(s) { return index(s, own) > 0 && index(s, "scripts/test.sh --baseline") > 0 }'
_cron_entry() {
	awk -v tag="$CRON_TAG" -v own="cd $REPO_ROOT && " "$_CRON_OURS_AWK"'
		take { if (ours($0)) { print; exit } take = 0 }
		$0 == tag { take = 1 }'
}
_cron_without_entry() {
	awk -v tag="$CRON_TAG" -v line="$CRON_LINE" -v own="cd $REPO_ROOT && " "$_CRON_OURS_AWK"'
		pending { pending = 0; if (ours($0)) next; print tag }
		$0 == tag { pending = 1; next }
		$0 == line { next }
		{ print }
		END { if (pending) print tag }'
}

_install() {
	# (#2645 item 4) A baseline with one shell can never count: refuse to
	# install a job that would run weekly and vouch for nothing.
	if [ -z "$SCHED_NEW_BASH" ]; then
		echo "install-bats-baseline-scheduler: no bash 4+ found (tried ${SCHED_BASH_CANDIDATES:-/opt/homebrew/bin/bash /usr/local/bin/bash}) — the baseline must run under bash 3.2 AND a modern bash to count. brew install bash, or set SCHED_NEW_BASH." >&2
		exit 2
	fi
	# (#2730) What this shell finds says nothing about the job.
	if ! (PATH=$SCHED_PATH && command -v bats) >/dev/null 2>&1; then
		echo "install-bats-baseline-scheduler: no bats on the job's search path ($SCHED_PATH) — it would run no test. brew install bats-core, or name its folder in SCHED_PATH, in every call of this script." >&2
		exit 2
	fi
	mkdir -p "$LOG_DIR" || {
		echo "install-bats-baseline-scheduler: cannot create $LOG_DIR" >&2
		exit 2
	}
	case "$PLATFORM" in
	launchd)
		mkdir -p "$(dirname "$PLIST")" || {
			echo "install-bats-baseline-scheduler: cannot create $(dirname "$PLIST")" >&2
			exit 2
		}
		_plist_body >"$PLIST" || {
			echo "install-bats-baseline-scheduler: cannot write $PLIST" >&2
			exit 2
		}
		# bootout first so a re-install replaces rather than erroring on a
		# duplicate label; its failure when nothing is loaded is expected.
		launchctl bootout "gui/$(id -u)/${LABEL}" 2>/dev/null || true
		local _lc_err _lc_detail
		_lc_err=$(mktemp -t sched-lc.XXXXXX) || _lc_err="/dev/null"
		if ! launchctl bootstrap "gui/$(id -u)" "$PLIST" 2>"$_lc_err"; then
			_lc_detail=""
			[ "$_lc_err" != "/dev/null" ] && [ -s "$_lc_err" ] && _lc_detail=" launchctl said: $(head -c 200 "$_lc_err")"
			echo "install-bats-baseline-scheduler: wrote $PLIST but launchctl bootstrap failed.${_lc_detail}" >&2
			echo "  The job will load at next login. To load now: launchctl bootstrap gui/$(id -u) $PLIST" >&2
			[ "$_lc_err" != "/dev/null" ] && rm -f "$_lc_err"
			# NOT "✓ installed". _verify classifies this exact state as
			# written-not-loaded and returns 1; --install claiming success
			# for a job launchd never accepted is the two halves of one
			# script disagreeing about the same fact, and the operator
			# believes the half that said it worked.
			echo "install-bats-baseline-scheduler: plist written but NOT LOADED — the weekly baseline will not fire until it is." >&2
			exit 1
		fi
		[ "$_lc_err" != "/dev/null" ] && rm -f "$_lc_err"
		printf '✓ installed launchd agent %s (weekday=%s %02d:%02d)\n' "$LABEL" "$SCHED_WEEKDAY" "$SCHED_HOUR" "$SCHED_MINUTE"
		echo "  plist: $PLIST"
		;;
	cron)
		local current crc=0
		# rc 1 = "no crontab for user", a normal empty start. Anything else
		# (127 = crontab missing, denied by cron.deny, broken spool) means
		# we do NOT know the current contents — and writing back from an
		# assumed-empty string would delete every other job the operator
		# has. The uninstall path was hardened for grep's rc and this read,
		# which produces its input, was not.
		current=$(crontab -l 2>/dev/null) || crc=$?
		if [ "$crc" -gt 1 ]; then
			echo "install-bats-baseline-scheduler: cannot read the current crontab (rc=$crc) — REFUSING to write one, which would replace any other scheduled jobs" >&2
			exit 2
		fi
		if grep -qF "$CRON_TAG" <<<"$current"; then
			if [ "$(_cron_entry <<<"$current")" = "$CRON_LINE" ]; then
				echo "✓ already installed (cron)"
				return 0
			fi
			# An entry from an older version of this script: replace it, so a
			# re-install never leaves the old command behind.
			local kept
			kept=$(_cron_without_entry <<<"$current") || {
				echo "install-bats-baseline-scheduler: could not filter the old entry out of the crontab — NOT writing it" >&2
				exit 2
			}
			[ "$kept" = "$current" ] || echo "  replacing the older cron entry"
			current=$kept
		fi
		printf '%s\n%s\n%s\n' "$current" "$CRON_TAG" "$CRON_LINE" | crontab - || {
			echo "install-bats-baseline-scheduler: crontab write failed" >&2
			exit 2
		}
		printf '✓ installed cron entry (weekday=%s %02d:%02d)\n' "$SCHED_WEEKDAY" "$SCHED_HOUR" "$SCHED_MINUTE"
		;;
	esac
	echo "  runs: $SCHED_CMD"
	echo "  log:  $BASELINE_LOG"
}

_uninstall() {
	case "$PLATFORM" in
	launchd)
		launchctl bootout "gui/$(id -u)/${LABEL}" 2>/dev/null || true
		# `rm -f` succeeds on a missing file, which is the intent — but it
		# can still FAIL on a read-only directory, and printing "removed"
		# after that is a claim the script did not verify. Same defect the
		# cron branch had.
		rm -f "$PLIST"
		if [ -e "$PLIST" ]; then
			echo "install-bats-baseline-scheduler: could not remove $PLIST — the agent is still installed" >&2
			exit 2
		fi
		echo "✓ removed launchd agent $LABEL"
		;;
	cron)
		local current filtered crc=0
		current=$(crontab -l 2>/dev/null) || crc=$?
		if [ "$crc" -gt 1 ]; then
			echo "install-bats-baseline-scheduler: cannot read the current crontab (rc=$crc) — REFUSING to write one, which would delete every other scheduled job" >&2
			exit 2
		fi
		# grep rc 1 means "nothing left after filtering", which is a normal
		# outcome here (the entry was the only line). Only rc >1 is a real
		# failure. `|| true` on the whole pipeline flattened both, and then
		# printed success regardless of whether the crontab was written —
		# _install checks the same command and errors on it, so this half
		# was claiming a removal it had not verified.
		# ONE grep, not two piped. With two stages under `set -o pipefail`,
		# a hard failure in the FIRST (rc 2) produces no output, so the
		# second selects nothing and exits 1 — and pipefail reports the
		# rightmost non-zero status, which is that 1. The failure reads as
		# "no lines matched", `filtered` becomes empty, and an EMPTY
		# crontab is written over the operator's jobs. A single grep -v
		# with two patterns has one status to read.
		local grc=0
		# By the tag, whatever command line follows it (CR on #2709): an entry
		# an older version wrote goes too.
		filtered=$(_cron_without_entry <<<"$current") || grc=$?
		if [ "$grc" -gt 1 ]; then
			echo "install-bats-baseline-scheduler: grep failed (rc=$grc) filtering the crontab — NOT writing it back" >&2
			exit 2
		fi
		if ! printf '%s\n' "$filtered" | crontab -; then
			echo "install-bats-baseline-scheduler: crontab write FAILED — the entry was NOT removed" >&2
			exit 2
		fi
		echo "✓ removed cron entry"
		;;
	esac
}

_verify() {
	# Two independent questions, reported separately — "scheduled" and
	# "actually ran recently" fail for different reasons and have different
	# fixes, and collapsing them is how a broken cron reads as healthy.
	# Report the STATE, not a boolean. _install_state distinguishes five
	# outcomes and collapsing them to installed/not-installed throws away
	# exactly the one that matters: a plist written but never loaded is the
	# unfalsifiable "cron may be broken" case this script exists to end,
	# and it is not the same as absent (different fix) or unknown (no
	# answer at all).
	local rc=0 state log failure
	state=$(_install_state)
	case "$state" in
	loaded)
		echo "scheduler:  installed and loaded ($PLATFORM)"
		;;
	outdated)
		echo "scheduler:  OUTDATED ($PLATFORM) — the installed job runs another command than this call would write: an older version of this script installed it, or a call with another SCHED_PATH or SCHED_NEW_BASH. Run: scripts/install-bats-baseline-scheduler.sh --install" >&2
		rc=1
		;;
	written-not-loaded)
		echo "scheduler:  plist WRITTEN BUT NOT LOADED ($PLATFORM) — launchd does not know about $LABEL, so nothing will fire. Re-run --install, or: launchctl bootstrap gui/$(id -u) $PLIST" >&2
		rc=1
		;;
	absent)
		echo "scheduler:  NOT INSTALLED — run: scripts/install-bats-baseline-scheduler.sh --install" >&2
		rc=1
		;;
	*)
		echo "scheduler:  UNDETERMINABLE ($PLATFORM) — could not read the current schedule. This is NOT the same as not installed." >&2
		rc=1
		;;
	esac
	# (#2730) A run that ends before its first test leaves no row below, so the
	# baseline alone would read as "never run".
	log=$(_job_log)
	# The job's rows are beside its log, in the checkout that it runs in.
	RUN_LOG=${log%/*}/${RUN_LOG##*/}
	if [ -e "$log" ] && [ ! -r "$log" ]; then
		echo "scheduler:  UNDETERMINABLE — the job's log exists but cannot be read, so how its last run went isn't known: $log" >&2
		rc=1
	fi
	# launchd and cron open the log first and start nothing when they can't.
	# Only launchd says so, and only until the next login.
	if { [ -e "$log" ] && [ ! -w "$log" ]; } || { [ ! -e "$log" ] && [ -d "${log%/*}" ] && [ ! -w "${log%/*}" ]; }; then
		echo "scheduler:  the job CANNOT START — its log can't be written: $log" >&2
		rc=1
	fi
	failure=$(_last_failure "$log")
	if [ -n "$failure" ]; then
		echo "scheduler:  the job's last run FAILED ($failure). Its log: $log" >&2
		rc=1
	fi

	# ABSENT and UNREADABLE are different facts with different fixes, and
	# `[ ! -r ]` was true of both — so a permissions problem was reported as
	# "nothing has ever run", an assertion about history the script had not
	# verified, sending the operator to --install when the fix is a chmod.
	# The jq branch below already draws this distinction; this one did not.
	if [ ! -e "$RUN_LOG" ]; then
		echo "baseline:   no $RUN_LOG yet — nothing has ever run" >&2
		return 1
	fi
	if [ ! -r "$RUN_LOG" ]; then
		echo "baseline:   UNDETERMINABLE — $RUN_LOG exists but cannot be read (permissions?). This is NOT the same as never run." >&2
		return 1
	fi
	local last_ts
	# The newest row with baseline:true. `fromjson?` skips malformed lines
	# rather than aborting the walk.
	local jq_err jq_rc=0
	jq_err=$(mktemp -t sched-jq.XXXXXX) || jq_err="/dev/null"
	last_ts=$(jq -r -R 'fromjson? | select(.baseline == true) | .ts // empty' "$RUN_LOG" 2>"$jq_err" | tail -1) || jq_rc=$?
	if [ "$jq_rc" -ne 0 ]; then
		# jq missing, jq broken, log unreadable — every one of those yields
		# an empty last_ts, identical to a log with no baseline row. Same
		# observable, completely different remedy: one is "install the
		# scheduler", the other is "install jq". Reporting the first for the
		# second sends the operator down the wrong path entirely.
		local detail=""
		[ "$jq_err" != "/dev/null" ] && [ -s "$jq_err" ] && detail=" — jq said: $(head -c 200 "$jq_err")"
		echo "baseline:   UNDETERMINABLE — jq failed reading $RUN_LOG (rc=$jq_rc)${detail}. This is NOT the same as 'never run'." >&2
		[ "$jq_err" != "/dev/null" ] && rm -f "$jq_err"
		return 1
	fi
	[ "$jq_err" != "/dev/null" ] && rm -f "$jq_err"
	if [ -z "$last_ts" ]; then
		echo "baseline:   NEVER RUN — no row in $RUN_LOG carries baseline:true." >&2
		echo "            The push gate's 7-day fallback has therefore never fired." >&2
		return 1
	fi
	echo "baseline:   last run $last_ts"

	# Age, in whole days, without GNU date: compare epoch seconds.
	local now_s last_s age_d
	now_s=$(date -u +%s)
	# BSD date needs -j -f; GNU needs -d. Try both, and if neither works
	# say so rather than reporting a wrong age.
	last_s=$(date -u -j -f '%Y-%m-%dT%H:%M:%SZ' "$last_ts" +%s 2>/dev/null ||
		date -u -d "$last_ts" +%s 2>/dev/null || printf '')
	if [ -z "$last_s" ]; then
		# NOT `return $rc` — which is 0 whenever the scheduler is installed,
		# reporting healthy for a freshness question that was never
		# answered. Freshness is the whole point of --verify, and the jq
		# branch above already returns 1 for the same class of not-knowing.
		echo "baseline:   UNDETERMINABLE — could not parse '$last_ts' with either date(1) dialect, so the age is unknown. This is NOT the same as fresh." >&2
		return 1
	fi
	age_d=$(((now_s - last_s) / 86400))
	if [ "$age_d" -lt 0 ]; then
		# A row dated in the future is not fresh, it is wrong — a clock
		# skew, a hand-edited log, or a fabricated entry. Reporting "-4000d
		# old" as healthy would let any such row satisfy the freshness
		# check forever, which is the easiest possible way to fake a
		# baseline that never ran.
		echo "baseline:   INVALID — '$last_ts' is in the FUTURE (${age_d}d). A future timestamp cannot be a record of a run that happened." >&2
		return 1
	fi
	echo "baseline:   ${age_d}d old"
	if [ "$age_d" -gt 14 ]; then
		echo "baseline:   STALE (>14d, two missed cadences) — the scheduler may be broken." >&2
		rc=1
	fi
	return "$rc"
}

case "${1:---verify}" in
--install) _install ;;
--uninstall) _uninstall ;;
--verify) _verify ;;
--dry-run)
	echo "platform: $PLATFORM"
	printf 'would schedule (weekday=%s %02d:%02d):\n' "$SCHED_WEEKDAY" "$SCHED_HOUR" "$SCHED_MINUTE"
	echo "  $SCHED_CMD"
	case "$PLATFORM" in
	launchd) echo "  via launchd agent at $PLIST" ;;
	cron) echo "  via cron: $CRON_LINE" ;;
	esac
	echo "installed now: $(_is_installed && echo yes || echo no)"
	;;
-h | --help) _usage ;;
*)
	echo "install-bats-baseline-scheduler: unknown argument '$1'" >&2
	_usage
	;;
esac
