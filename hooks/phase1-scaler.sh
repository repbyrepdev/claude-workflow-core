#!/bin/bash
set -euo pipefail
# auto-register: false
# v4.24-R (#605) — smart scaler for Phase 1 Claude round count.
#
# Reads upstream phase signals (Phase 0.5 prefilter findings — copilot/
# codex/gemini — + CR CLI findings) + diff sensitivity + optional
# override, emits a ROUNDS=<N> decision on stdout.
#
# Tier table:
#   Phase 0.5 + CR both clean (pre-filter RAN)  → 1 round (streak confirmation)
#   Zero findings but pre-filter never ran      → 2 rounds (no-prefilter-signal)
#   Either has <3 findings total                → 2 rounds (minimal)
#   3-10 findings total                         → 3 rounds
#   11+ findings total                          → 5 rounds
# Sensitive-path floor: compose/crypto/auth touched → min 2 rounds.
# Override: PHASE1_ROUNDS=<N> env var wins always.
#
# PINNED PER BRANCH (#2544): the tier is resolved ONCE per branch and held.
# The table above is a pure function of the current finding count, so
# recomputing it every call let the cap grow as the rounds found things —
# cap 3 became cap 5 because the round that hit 3/3 returned 13 findings. It
# only ever rose, since UNATTRIBUTABLE cr rows are combined with a MAX and can
# never lower the count. Both phases read this number, so the treadmill was
# never phase-2-specific. See the pin block for the full account.
#
# The pin is CR-ANCHORED: it is taken on the first resolve that has heard
# from CR, the dominant signal — a COMPLETE review of a commit on this
# branch — and deferred before that. Deferring only on
# no-prefilter-signal was not enough — ship-pr-cycle calls the scaler from its
# phase1 handler, before phase 2 has ever written a CR row, so every branch
# pinned its whole budget from prefilter data alone. `--repin` re-resolves on
# purpose (audit-logged, and refused when the row cannot be written); floors
# still apply upward over a pin.
#
# Env:
#   PHASE1_ROUNDS          override the cap outright
#   PHASE1_MIN_ROUNDS      floor, applied over a pin
#   PHASE1_SCALER_PIN_DIR  relocate pin state (shared/read-only checkouts)
#   PHASE1_REPIN_REASON    rationale recorded by --repin
#
# Usage:
#   .claude/hooks/phase1-scaler.sh [--base main] [--explain] [--repin]
# Output (stdout): integer (no trailing newline) OR "ROUNDS=<N>\nREASON=..."
# when --explain is set.

REPO_ROOT=$(git rev-parse --show-toplevel 2>/dev/null || pwd)
# This script's OWN directory, resolved before the cd below: afterwards a
# relative ${BASH_SOURCE[0]} would resolve against REPO_ROOT instead. Libraries
# are found relative to it, which holds in both install layouts — <plugin>/hooks
# reaches <plugin>/_lib, a consumer's <repo>/.claude/hooks reaches
# <repo>/.claude/_lib. $REPO_ROOT/_lib exists only in the plugin's own repo, so
# a lookup there missed in every consumer (plex_arr_media_stack#1199).
SCALER_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd) || SCALER_DIR=""
cd "$REPO_ROOT" || exit 2

BASE="main"
EXPLAIN=0
REPIN=0
while [ "$#" -gt 0 ]; do
	case "$1" in
	--repin)
		# Deliberately re-resolve a pinned branch. Audit-logged, same posture
		# as the other escapes — the pin exists to stop the cap drifting
		# upward on its own, not to stop an operator changing it on purpose.
		REPIN=1
		shift
		;;
	--base)
		[ "$#" -ge 2 ] || {
			echo "phase1-scaler: --base requires value" >&2
			exit 2
		}
		BASE="$2"
		shift 2
		;;
	--explain)
		EXPLAIN=1
		shift
		;;
	-h | --help)
		# Derived, not hardcoded. `sed -n '4,22p'` printed the header by
		# LINE NUMBER, so adding the pin paragraph pushed Usage/Output out of
		# range and --help silently stopped showing how to invoke the script.
		# Print the comment block from line 4 up to the first non-comment
		# line, which cannot drift as the header grows.
		awk 'NR>3 { if ($0 !~ /^#/) exit; sub(/^# ?/, ""); print }' "$0"
		exit 0
		;;
	*)
		echo "phase1-scaler: unknown arg: $1" >&2
		exit 2
		;;
	esac
done

# Override wins.
if [ -n "${PHASE1_ROUNDS:-}" ] && [[ $PHASE1_ROUNDS =~ ^[1-9][0-9]*$ ]]; then
	if [ "$EXPLAIN" = "1" ]; then
		echo "ROUNDS=$PHASE1_ROUNDS"
		echo "REASON=PHASE1_ROUNDS env override"
	else
		printf '%s' "$PHASE1_ROUNDS"
	fi
	exit 0
fi

# Count Phase 0.5 findings for the CURRENT HEAD. p05_ran distinguishes
# "pre-filter RAN and found N" from "pre-filter was SKIPPED" (#2259): a
# skipped-* status entry (e.g. skipped-no-copilot-helper) used to yield
# p05_count=0, indistinguishable from a clean run, letting the skip lower
# the Claude round count as if the pre-filter had vouched for the diff.
# Observed incident: a consumer-repo skip scaled a branch to 1 round; that
# single round then surfaced 20 findings.
#
# Scoped to HEAD (not the log's last-line sha): entries logged for an
# OLDER commit must not vouch for THIS one (stale-sha vouching). Every jq
# pipeline is rc-guarded — a corrupt/truncated log degrades to the
# no-prefilter-signal floor with a loud WARN instead of a silent set -e
# abort that masquerades as an arg error.
p05_count=0
p05_ran=0
p05_log="$REPO_ROOT/.claude/logs/phase0.5-run.jsonl"
if [ -f "$p05_log" ] && command -v jq >/dev/null 2>&1; then
	_scaler_sha=$(git rev-parse HEAD 2>/dev/null) || _scaler_sha=""
	if [ -n "$_scaler_sha" ]; then
		if ! p05_ran=$(jq -rs --arg s "$_scaler_sha" '[.[] | select(.sha==$s and .status=="ok")] | length' "$p05_log" 2>/dev/null); then
			echo "phase1-scaler: WARN — jq failed reading $p05_log (corrupt log?); treating as no pre-filter signal" >&2
			p05_ran=0
		fi
		[[ $p05_ran =~ ^[0-9]+$ ]] || p05_ran=0
		if [ "$p05_ran" -gt 0 ]; then
			# Latest run PER CLI, summed across CLIs (CR-in-CI #2524
			# Major): each prefilter (copilot/codex/gemini) appends its
			# own ok batch — one entry PER AGENT sharing one ts, copilot
			# rows carry no cli field (defaulted). A single global
			# max_by(.ts) took only the NEWEST batch, so a later
			# 0-finding CLI hid an earlier CLI's findings (under-scale);
			# per-cli latest still keeps a re-run of one CLI from
			# double-counting its earlier batch. Non-numeric findings
			# values are dropped defensively; the bash guard below
			# catches the rest. Fail CLOSED: a count we cannot read must
			# also clear the ran-signal, else corrupt data lands in the
			# 1-round all-clean tier (count=0 with p05_ran>0 reads as
			# vouched).
			_p05_pair=""
			if ! _p05_pair=$(jq -rs --arg s "$_scaler_sha" '[.[] | select(.sha==$s and .status=="ok")] | group_by(.cli // "copilot") | map(group_by(.ts) | max_by(.[0].ts) | map(.findings) | map(select(type=="number"))) | flatten | "\(add // 0) \(length)"' "$p05_log" 2>/dev/null); then
				echo "phase1-scaler: WARN — jq failed summing findings in $p05_log (corrupt log?); treating as no pre-filter signal" >&2
				_p05_pair="0 0"
			fi
			p05_count=${_p05_pair% *}
			_p05_valid=${_p05_pair#* }
			[[ $p05_count =~ ^[0-9]+$ ]] || {
				p05_count=0
				_p05_valid=0
			}
			[[ $_p05_valid =~ ^[0-9]+$ ]] || _p05_valid=0
			# CR r8 Major: an ok batch whose findings values are ALL
			# malformed (every one dropped by the type filter) must not
			# vouch — count=0 with the ran-signal intact reads as
			# all-clean. A sum built from ZERO numeric values clears the
			# signal; mixed batches still sum their readable values.
			if [ "$_p05_valid" -eq 0 ]; then
				echo "phase1-scaler: WARN — latest ok batch in $p05_log has no numeric findings values (malformed); treating as no pre-filter signal" >&2
				p05_count=0
				p05_ran=0
			fi
		fi
	fi
fi

# Count CR CLI findings (latest run). Fail CLOSED like the p05 pipelines:
# an unreadable/non-numeric CR log must not read as "clean" — force at
# least the minimal tier instead of silently vouching 0.
cr_count=0
# Whether CR has REPORTED for this branch at all, which cr_count cannot say:
# 0 means both "CR ran and found nothing" and "CR has never run". The pin
# defers on the second and not the first.
#
# Set ONLY by a COMPLETE review of a commit on this branch (plex_arr_media_stack#1199). Two other
# kinds of row used to set it, and either could then anchor the pin before
# this branch's own review had landed: a killed or timed-out run
# (complete:false — it never finished reading the diff), and an
# unattributable row (it may be any branch's).
cr_ran=0
# Set when the completeness rule below cannot be loaded; carried to the
# parsed REASON line as pin=no-cr-rule once the pin state exists.
_cr_rule_missing=0
cr_log="$REPO_ROOT/.claude/logs/cr-local-review.jsonl"
if [ -f "$cr_log" ] && command -v jq >/dev/null 2>&1; then
	# Whether a row is COMPLETE is decided by cr_row_complete, from the one copy
	# of that rule: CR_ROW_COMPLETE_JQ in _lib/cr-phase2-coverage.sh, which the
	# push gate and the phase-2 cap judge the same rows with. Found BESIDE THIS
	# SCRIPT, like the other libs. Without it no row can be shown complete, so
	# every row reads incomplete: counts floor, cr_ran stays 0 and the pin
	# defers — toward MORE review, and said on the parsed channel too.
	_cr_rule_jq=""
	if [ -n "$SCALER_DIR" ] && [ -r "$SCALER_DIR/../_lib/cr-phase2-coverage.sh" ]; then
		# shellcheck source=../_lib/cr-phase2-coverage.sh
		. "$SCALER_DIR/../_lib/cr-phase2-coverage.sh" && _cr_rule_jq=${CR_ROW_COMPLETE_JQ:-}
	fi
	if [ -z "$_cr_rule_jq" ]; then
		echo "phase1-scaler: WARN — the CR-row completeness rule (CR_ROW_COMPLETE_JQ, ${SCALER_DIR:-<script dir unresolved>}/../_lib/cr-phase2-coverage.sh) did not load; no CR row can count as COMPLETE, so CR counts floor and the pin defers. Fix the plugin install." >&2
		_cr_rule_missing=1
		_cr_rule_jq='def cr_row_complete: false;'
	fi
	# (#2523) Scope the lookup to THIS branch. The log is append-only and shared
	# across branches, so a bare `tail -1` can read a sibling branch's entry —
	# over-escalating the tier (wasteful) or, after log rotation, failing to
	# escalate a legitimate re-walk. A commit on an unmerged sibling branch is
	# NOT an ancestor of HEAD, so ancestry is the branch-scope test. Walk the
	# recent window forward and keep the LAST ancestor match (newest wins).
	_cr_rows=""
	# An entry with NO usable .sha cannot be branch-attributed. Emit it as "-"
	# and treat it as IN-SCOPE below: dropping it would lower cr_count, which
	# lowers the round cap — the UNSAFE direction (less review). Every entry the
	# current writer produces carries .sha; "-" covers legacy/rotated rows only.
	# `length > 0` matters: an EMPTY-STRING sha would emit a leading blank, and
	# `read -r _e_sha _e_find` strips leading whitespace — shifting the findings
	# count into _e_sha and silently DROPPING the row (CR silent-failure-hunter).
	# `tail -50` runs BEFORE jq so a malformed record in the older history cannot
	# fail the parse of the whole file (the log is append-only and long-lived),
	# and jq only ever reads the recent window. `.findings` is emitted RAW — the
	# former `// 0` turned a MISSING/null field into a valid 0, vouching a clean
	# branch from a row that carried no count at all and defeating the
	# fail-closed path below. Absent now renders as "null", which the canonical-
	# decimal guard rejects, marking the row bad (CR).
	# The findings value is TYPE-CHECKED in jq, not just rendered: string
	# interpolation collapses the number 0 and the string "0" to the same text,
	# so a wrong-typed value would sail through the canonical-decimal guard below
	# as a valid 0 and vouch a clean branch. Anything that is not a JSON number
	# renders as an explicit sentinel the guard rejects (CR).
	# The THIRD field is completeness (plex_arr_media_stack#1199): cr_row_complete,
	# loaded above. Reading only sha+findings took a killed run's row —
	# local-review.sh logs a timeout as `findings:<seen> complete:false` — for a
	# count, so its "0 SEEN" read as "0 EXIST".
	# The `type != "object"` test wraps the WHOLE expression, because .sha and
	# .findings fail jq on a number, string, array or boolean, and a jq failure
	# discards the whole window — cr forced to 1, cr_ran=0, the pin deferred
	# (rc 5 when the stray is the last line). Such a row instead renders as an
	# unattributable MALFORMED row, rejected below like any other: it floors a
	# 0 count and hides nothing else in the window.
	if ! _cr_rows=$(tail -50 "$cr_log" 2>/dev/null | jq -r "$_cr_rule_jq"'
		if type != "object" then "- __invalid_findings__ incomplete"
		else
			(if (.sha | type) == "string" and (.sha | length) > 0 then .sha else "-" end) as $sha
			| (if (.findings | type) == "number" then .findings else "__invalid_findings__" end) as $find
			| (if cr_row_complete then "complete" else "incomplete" end) as $state
			| "\($sha) \($find) \($state)"
		end' 2>/dev/null); then
		echo "phase1-scaler: WARN — jq failed reading $cr_log (corrupt log?); forcing minimal tier" >&2
		cr_count=1
	elif [ -s "$cr_log" ] && [ -z "$_cr_rows" ]; then
		# jq exited 0 but produced NOTHING from a NON-EMPTY log — the file is
		# unreadable/corrupt in a way that does not raise a jq error (binary
		# content, a truncated write). Fail CLOSED to the minimal tier rather
		# than vouching clean. A MISSING log is a different case entirely and is
		# handled by the `[ -f "$cr_log" ]` guard above, which correctly leaves
		# cr_count at 0 (a first run legitimately has no CR signal). (CR)
		echo "phase1-scaler: WARN — $cr_log is non-empty but yielded no readable rows (corrupt?); forcing minimal tier" >&2
		cr_count=1
	else
		# Tracked SEPARATELY (CR): sharing one accumulator let a later low
		# ancestor row overwrite a higher unattributable one downward — the very
		# lowering those rows are admitted to prevent. _cr_anc keeps the LATEST
		# numeric ancestor value (newest wins for this branch); _cr_unattr keeps
		# the MAX numeric unattributable value (it cannot be ordered). They are
		# combined below by taking the greater, so unattributable rows act as a
		# FLOOR on the tier and can never pull it down.
		_cr_anc=""
		_cr_unattr=""
		# Runs that never COMPLETED (plex_arr_media_stack#1199). What such a run saw is a LOWER
		# BOUND on what exists, so it floors the count and never vouches for
		# it. _cr_inc holds the max over this branch's incomplete rows since
		# its latest complete one; _cr_unattr_inc marks an incomplete
		# unattributable row, which nothing can supersede.
		_cr_inc=""
		_cr_unattr_inc=0
		_cr_scoped=""
		_cr_any=0
		_cr_bad=0
		while read -r _e_sha _e_find _e_state; do
			[ -n "$_e_sha" ] || continue
			_cr_any=1
			_anc_rc=0
			[ "$_e_sha" = "-" ] || git -C "$REPO_ROOT" merge-base --is-ancestor "$_e_sha" HEAD 2>/dev/null || _anc_rc=$?
			# rc=1: a real commit that is genuinely NOT on this branch — a
			# sibling's row. Dropped BEFORE validation (plex_arr_media_stack#1199): it says nothing
			# about this branch, so neither its count nor its malformation may
			# reach this branch's tier. Validating first let a sibling's
			# unparseable -1 floor a clean branch at cr=1, and the pin held it.
			[ "$_anc_rc" -ne 1 ] || continue
			# Validate ONCE, before any accumulator is touched: a malformed
			# findings value must not land in the tier input by any path.
			# CANONICAL DECIMAL only — `^[0-9]+$` alone would admit "008", and
			# bash arithmetic reads a leading zero as OCTAL, so the later -gt
			# comparison aborts with "value too great for base" (CR). The length
			# bound keeps values inside the signed-64-bit range bash can compare.
			if ! [[ $_e_find =~ ^(0|[1-9][0-9]*)$ ]] || [ "${#_e_find}" -gt 18 ]; then
				# Remember that a row was REJECTED. Without this, a log whose
				# rows are ALL malformed leaves both accumulators empty and
				# cr_count vouching 0 — clean — from a log nothing could be read
				# from. Forced to the minimal tier below instead (CR).
				_cr_bad=1
				continue
			fi
			if [ "$_e_sha" = "-" ] || [ "$_anc_rc" -ge 2 ]; then
				# Unattributable row: no .sha, or git could not decide (rc>=2 —
				# unknown/GC'd object, the normal state after a rebase or
				# force-push, both of which this workflow uses). rc=1 alone means
				# genuinely not on this branch. Such a row cannot be ordered
				# against branch rows, so take the MAX rather than overwrite:
				# admitting it must never LOWER cr_count, which is the entire
				# justification for admitting it (CR silent-failure-hunter).
				# Complete or not: a count SEEN is a lower bound either way.
				if [ -z "$_cr_unattr" ] || [ "$_e_find" -gt "$_cr_unattr" ]; then
					_cr_unattr=$_e_find
				fi
				# A FLOOR only (plex_arr_media_stack#1199): it may be any branch's, so it never sets
				# cr_ran — that let such a row anchor this branch's pin.
				[ "$_e_state" = "complete" ] || _cr_unattr_inc=1
			elif [ "$_e_state" = "complete" ]; then
				# Genuine ancestor — newest wins (forward walk, last assignment).
				_cr_anc=$_e_find
				# CR has actually reported for this branch. Distinct from
				# cr_count, which is 0 both when CR ran and found nothing AND
				# when CR has never run — and the pin below must tell those apart.
				cr_ran=1
				# It also supersedes every incomplete run before it — NON-STICKY,
				# as cr_phase2_clean_for_sha is: a timeout followed by a re-run
				# that came back clean must read clean, or no re-run could count.
				_cr_inc=""
			else
				# Ancestor, but the run never finished: a floor, never newest-wins.
				# Overwriting let a killed run's "0 SEEN" LOWER the complete
				# count before it (plex_arr_media_stack#1199).
				if [ -z "$_cr_inc" ] || [ "$_e_find" -gt "$_cr_inc" ]; then
					_cr_inc=$_e_find
				fi
			fi
		done <<EOF
$_cr_rows
EOF
		# Combine: this branch's own latest complete count, FLOORED by every
		# count that cannot be ordered against it (unattributable) or does not
		# cover the whole diff (incomplete). Taking the greatest is what makes
		# admitting those rows strictly non-lowering.
		for _cr_v in "$_cr_anc" "$_cr_unattr" "$_cr_inc"; do
			[ -n "$_cr_v" ] || continue
			if [ -z "$_cr_scoped" ] || [ "$_cr_v" -gt "$_cr_scoped" ]; then
				_cr_scoped=$_cr_v
			fi
		done
		if [ -n "$_cr_scoped" ]; then
			cr_count=$_cr_scoped
			# A rejected row must FLOOR the tier even when another row produced a
			# usable value: an older clean ancestor yielding 0 would otherwise let
			# a malformed newer row vouch a clean branch, which is the same
			# fail-open in a different shape (CR).
			if [ "$_cr_bad" -eq 1 ] && [ "$cr_count" -eq 0 ]; then
				echo "phase1-scaler: WARN — $cr_log had a malformed row alongside a 0-finding one; flooring at the minimal tier rather than vouching clean" >&2
				cr_count=1
			fi
			# And the same again for a run that did not finish (plex_arr_media_stack#1199): its 0 is
			# "0 SEEN", not "0 EXIST", until a complete review supersedes it.
			if [ "$cr_count" -eq 0 ] && { [ -n "$_cr_inc" ] || [ "$_cr_unattr_inc" -eq 1 ]; }; then
				echo "phase1-scaler: WARN — $cr_log has an INCOMPLETE CR run (killed, timed out or crashed: complete is not true) that no complete review supersedes; flooring at the minimal tier rather than vouching clean" >&2
				cr_count=1
			fi
		elif [ "$_cr_bad" -eq 1 ]; then
			# Rows were present but NONE yielded a usable count. That is an
			# unreadable log, not a clean branch — fail CLOSED to the minimal
			# tier rather than vouching 0 findings (CR).
			echo "phase1-scaler: WARN — $cr_log rows had no usable findings values (malformed); forcing minimal tier" >&2
			cr_count=1
		elif [ "$_cr_any" -eq 1 ] && [ -f "$REPO_ROOT/.claude/review-log/$(git -C "$REPO_ROOT" rev-parse HEAD 2>/dev/null).jsonl" ]; then
			# Entries exist but none belong to this branch's lineage. On a FRESH
			# branch that is simply correct (cr=0, no escalation) and must stay
			# silent — after a squash-merge no prior sha is an ancestor, so an
			# unconditional warning would fire on every new branch. Warn only
			# when this sha has ALREADY had phase-1 rounds (a review-log exists),
			# which is the re-walk case the entries should have covered: they
			# likely rotated out of the window (#2523).
			echo "phase1-scaler: WARN — $cr_log has entries but none on this branch's lineage, yet this sha already has phase-1 rounds; treating as no CR signal (cr=0). Prior CR entries for this branch may have rotated out of the retained window." >&2
		fi
		[[ $cr_count =~ ^[0-9]+$ ]] || cr_count=1
	fi
fi

total=$((p05_count + cr_count))

# The ceiling the tier table can produce, named ONCE. The pin read clamps to
# it (a corrupt pin must not demand more rounds than the table has), and the
# `high` tier assigns from it — so the clamp and the table cannot drift apart,
# which they would the moment either number was edited alone.
SCALER_MAX_ROUNDS=5

# Tier decision. The 1-round all-clean tier requires the pre-filter to have
# ACTUALLY RUN (#2259): with no pre-filter signal (skipped or never logged
# for THIS sha), zero findings proves nothing — floor at 2 rounds instead.
if [ "$total" -eq 0 ] && [ "$p05_ran" -eq 0 ]; then
	rounds=2
	tier="no-prefilter-signal"
elif [ "$total" -eq 0 ]; then
	rounds=1
	tier="all-clean"
elif [ "$total" -lt 3 ]; then
	rounds=2
	tier="minimal"
elif [ "$total" -le 10 ]; then
	rounds=3
	tier="moderate"
else
	rounds=$SCALER_MAX_ROUNDS
	tier="high"
fi

# --- PIN the tier for the branch (#2544) ----------------------------------
#
# THE CAP CHASED ITS OWN TAIL. Everything above is a pure function of the
# CURRENT finding count, recomputed on EVERY call. So the number that bounds
# how many review rounds a branch may spend grew as those rounds found things:
#
#   cap 3 (cr=10, moderate) → the round that hit 3/3 returned 13 findings
#   → next call: cr=13 → high → cap 5 → "3/3 ENFORCED" became "4/5"
#
# Observed live on branch fix/v0.34.184/2548-cr-thread-reply. And it only ever
# went up: cr_count is deliberately floored by ancestor rows and "must never
# LOWER" (see the _cr_anc combine above), so this is a ratchet. A branch whose
# rounds keep finding >= 11 things can never reach its own cap.
#
# Both phases read this one number — `_phase1_cap_gate` and the phase-2 cap
# both call this script — so the treadmill was never phase-2-specific.
#
# The SIZING RULE is sound: a messy diff deserves more review. The defect is
# WHEN it is evaluated. Resolving once per branch keeps the rule and makes the
# number reachable.
#
# Per BRANCH, not per SHA: a fix commit moves HEAD, and re-resolving there
# would reintroduce the treadmill one commit at a time. Same scoping decision
# `_phase2_branch_run_count` already makes (#2354).
#
# Floors are applied BELOW this block, so a pin can never hold the count under
# a sensitive-path or PHASE1_MIN_ROUNDS floor — the pin bounds growth, it does
# not grant permission to review less.
pinned=0
pin_ts=""
repinned=0
# EVERY pin failure signal below is also carried HERE, on the parsed --explain
# line, because stderr does not reach a single consumer: phase1-before-cr.sh
# and pre-push-pipeline-gate.sh both capture with `2>/dev/null`, and
# ship-pr-cycle.sh merges `2>&1` into a variable it only echoes when rc is
# non-zero or ROUNDS is unparseable — neither of which happens when a pin
# write fails. So three rounds of carefully-worded warnings were invisible in
# production. A diagnostic nobody can read is not a diagnostic.
pin_state="ok"
# ACCUMULATES. More than one of these can be true in a single call — a
# tracked pin is ignored and THEN the replacement write fails — and a plain
# assignment kept only the last, dropping the reason the operator most needed.
_pin_state_add() { # $1 = token
	if [ "$pin_state" = "ok" ]; then
		pin_state="$1"
	else
		pin_state="$pin_state,$1"
	fi
}
# A missing completeness rule (see the CR block) also reads as "deferred"
# below, which on its own would say CR has not reported. Name the real cause.
[ "$_cr_rule_missing" = "0" ] || _pin_state_add "no-cr-rule"
# ONE seam, and it is operator-facing rather than test-only: relocating pin
# state is a legitimate thing to want (a shared checkout, a read-only tree).
#
# No bats branch. Two earlier cuts had one, and both were wrong in a way worth
# recording: the first keyed on BATS_RUN_TMPDIR, which is per-RUN, so every
# test in a file shared one pin directory under one fixture branch name and
# the first test to resolve silently capped the next six — a pin leaking
# between tests being the same bug as a cap leaking between branches. The
# second keyed on BATS_TEST_TMPDIR, which is correct but put test-harness
# variables in the control flow of a production gate for no gain: PIN_DIR
# derives from REPO_ROOT, and a bats fixture that `cd`s into its own scratch
# repo ALREADY has REPO_ROOT pointed at that scratch repo. The isolation was
# there before the special case was.
PIN_DIR="${PHASE1_SCALER_PIN_DIR:-$REPO_ROOT/.claude/.session-state/phase1-scaler}"
branch_name=$(git rev-parse --abbrev-ref HEAD 2>/dev/null) || branch_name=""
# Slugged so a branch name with slashes cannot escape PIN_DIR — and SUFFIXED
# with a hash of the full name, because the slug is many-to-one: `feat/probe`
# and `feat_probe` both map to `feat_probe`, and the second branch then read
# the first one's pin and inherited its cap on its very first call. That is
# the cap-leaking-between-branches failure this whole feature exists to stop,
# reintroduced by the sanitiser. The slug is kept in the filename so the
# directory stays readable by a human.
branch_slug=$(printf '%s' "$branch_name" | tr -c 'A-Za-z0-9._-' '_')
if [ -n "$branch_slug" ]; then
	_slug_hash=$(printf '%s' "$branch_name" | cksum | cut -d' ' -f1) || _slug_hash=""
	[ -n "$_slug_hash" ] && branch_slug="${branch_slug}-${_slug_hash}"
fi
# An unreadable branch name yields an EMPTY slug; a detached HEAD yields the
# literal string "HEAD", which slugs to a non-empty "HEAD". Both must disable
# pinning, which is why the second clause below is not redundant — without it
# every detached checkout would share one HEAD.json. (An earlier version of
# this comment said a detached HEAD gives an empty slug, which would have
# invited exactly that deletion.)
if [ -z "$branch_slug" ] || [ "$branch_name" = "HEAD" ]; then
	_pin_state_add "no-branch"
	echo "phase1-scaler: WARN: no branch name (detached HEAD?) — the tier cannot be pinned, so the cap will be re-resolved on every call and can grow with the finding count (#2544)" >&2
	branch_slug=""
fi
# Same for a missing jq: the pin is JSON, so without it the cap is recomputed
# every call. The tier tables above degrade quietly by design; this must not.
if [ -n "$branch_slug" ] && ! command -v jq >/dev/null 2>&1; then
	_pin_state_add "no-jq"
	echo "phase1-scaler: WARN: jq not found — the tier pin cannot be read or written, so the cap will be re-resolved on every call (#2544)" >&2
	branch_slug=""
fi
PIN_FILE="$PIN_DIR/${branch_slug}.json"

# A pin that arrived WITH THE BRANCH is not this machine's decision about how
# much review the branch needs — it is the branch's own claim about that, and
# the two are opposites. `.claude/.session-state/` is gitignored, but nothing
# stops `git add -f`, so a hostile PR could ship `{"rounds":1}` and the
# reviewer's checked-out pipeline would honour it as both the phase1-before-cr
# floor and the ship-pr-cycle cap — cutting the review its own diff receives.
#
# Tracked pin => ignore it and pin locally, beside it. Cheap check, and it
# fails toward MORE review.
#
# Decided FIRST — before --repin, the read and the write — because all three
# act on PIN_FILE and none of them may act on a tracked file (plex_arr_media_stack#1199). --repin
# used to delete the canonical path ahead of this check, which then passed it
# by because it also required the file to EXIST: the replacement was written
# over the tracked path while later reads kept honouring the stale redirect.
# Existence is no longer required — a tracked path missing from the working
# tree is still the branch's, and writing it would modify the branch.
_pin_tracked() { # $1 = path; rc 0 iff git tracks it
	git ls-files --error-unmatch -- "$1" >/dev/null 2>&1
}
if [ -n "$branch_slug" ] && _pin_tracked "$PIN_FILE"; then
	_pin_state_add "tracked-ignored"
	echo "phase1-scaler: WARN: $PIN_FILE is TRACKED BY GIT — a pin that arrives with the branch is the branch's claim about its own review depth, not this machine's. Ignoring it and re-resolving locally; remove it from the index (git rm --cached)." >&2
	PIN_FILE="$PIN_DIR/${branch_slug}.json.ignored-tracked"
	# The redirect target is a fixed name too, and a branch can ship it as
	# easily as the first: it was read unchecked, so shipping both names set
	# the cap after all (plex_arr_media_stack#1199). There is no third name a branch could not
	# also ship, so stop pinning for this call instead — every call
	# re-resolves, which fails toward MORE review.
	if _pin_tracked "$PIN_FILE"; then
		_pin_state_add "tracked-unpinnable"
		echo "phase1-scaler: WARN: $PIN_FILE is TRACKED BY GIT as well — the branch ships both pin names, so no local pin path can be trusted. Pinning is DISABLED and the cap re-resolves on every call (toward MORE review); remove both from the index (git rm --cached)." >&2
		branch_slug=""
	fi
fi

# Stages a pin for THIS resolve in a fresh temp file inside PIN_DIR and prints
# the temp path; rc 1, leaving nothing behind, on any failure. Both writers —
# the first-time pin and --repin — go through it, so a pin only ever replaces
# its predecessor by a rename, after being written in full.
_pin_stage() { # $1 = pinned_at
	local _tmp
	mkdir -p "$PIN_DIR" 2>/dev/null || return 1
	# mktemp, not "$PIN_FILE.$$". The predictable name was opened with a
	# plain `>`, which FOLLOWS a pre-planted symlink and truncates whatever
	# it points at — verified. That matters precisely in the shared or
	# relocated pin directory PHASE1_SCALER_PIN_DIR advertises, and
	# symlink-write-guard.sh does not see writes made inside a script.
	_tmp=$(mktemp "$PIN_DIR/.pin.XXXXXX" 2>/dev/null) || return 1
	[ -n "$_tmp" ] || return 1
	# jq builds the JSON, so every interpolated value is ESCAPED. The
	# printf template this replaced put $BASE — the raw `--base` argument —
	# unescaped into a JSON string: `--base 'x","rounds":1,"junk":"'`
	# emitted a syntactically valid pin carrying a SECOND rounds key, which
	# jq resolves last-wins as 1, and the read-side `^[1-9][0-9]*$` check
	# accepted it. One crafted invocation durably capped the branch at a
	# single review round. Verified.
	if jq -nc --argjson rounds "$rounds" --arg tier "$tier" \
		--arg pinned_at "$1" --arg base "$BASE" \
		--argjson cr_at_pin "$cr_count" --argjson p05_at_pin "$p05_count" \
		'{rounds:$rounds, tier:$tier, pinned_at:$pinned_at, base:$base, cr_at_pin:$cr_at_pin, p05_at_pin:$p05_at_pin}' \
		>"$_tmp" 2>/dev/null; then
		printf '%s' "$_tmp"
		return 0
	fi
	rm -f "$_tmp" 2>/dev/null || true
	return 1
}

# The --repin audit row; rc 0 ONLY once it is durably appended.
#
# Written through _lib/pipeline-skip.sh, the repo's DESIGNATED single writer
# for this log, which escapes via `jq --arg`. The hand-rolled printf this
# replaced interpolated PHASE1_REPIN_REASON unescaped: a reason containing `"}`
# and a newline appended attacker-authored rows that `jq -rs` then parsed as
# genuine records — forged bypass entries in the durable audit log that
# session-start-report.sh counts, or an unbalanced quote that broke the
# whole-file pass. Verified.
#
# Found BESIDE THIS SCRIPT (SCALER_DIR), not at $REPO_ROOT/_lib, which only the
# plugin's own repo has (plex_arr_media_stack#1199). `declare -F`, not `command -v`: only the
# sourced FUNCTION may stand in for the writer, never a same-named executable
# on PATH — the pre-push gate's rule for the same lib.
#
# The fallback is for a broken install, and says so. Its row has the lib's
# exact shape, `gate` included: session-start-report.sh groups this log by
# `gate`, and filed the old fallback's `kind`-keyed row under pre-push.
_repin_log="${SKIP_LOG:-$REPO_ROOT/.claude/logs/pipeline-skip.jsonl}"
_repin_audit() {
	local _reason _lib
	_reason="${PHASE1_REPIN_REASON:-unstated} (phase1-scaler --repin -> rounds=$rounds)"
	_lib="${SCALER_DIR:+$SCALER_DIR/../_lib/pipeline-skip.sh}"
	if [ -n "$_lib" ] && [ -r "$_lib" ]; then
		# shellcheck source=../_lib/pipeline-skip.sh
		# shellcheck disable=SC1090
		. "$_lib" 2>/dev/null || true
	fi
	if declare -F pipeline_skip_log >/dev/null 2>&1; then
		PIPELINE_GATE_SKIP_REASON="$_reason" pipeline_skip_log "phase1-scaler-repin"
		return
	fi
	echo "phase1-scaler: WARN: audit lib unavailable at ${_lib:-<script dir unresolved>} (missing, or it failed to load) — writing the --repin row with the built-in fallback; fix the plugin install" >&2
	mkdir -p "$(dirname "$_repin_log")" 2>/dev/null || return 1
	jq -nc --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
		--arg sha "$(git rev-parse HEAD 2>/dev/null || echo unknown)" \
		--arg branch "${branch_name:-unknown}" --arg reason "$_reason" \
		--arg gate "phase1-scaler-repin" \
		'{ts: $ts, sha: $sha, branch: $branch, reason: $reason, gate: $gate}' \
		>>"$_repin_log" 2>/dev/null
}

# DEFER, DON'T DESTROY. `--repin` used to remove the old pin and log the
# change even while cr_ran=0, where the CR-informed gate further down declines
# to WRITE a replacement. Run in that state, --repin left the branch with: the
# old pin deleted, a durable audit row claiming a new cap, and NO pin at all —
# so every later ordinary call re-resolved fresh, which is precisely the
# ratchet this whole feature removes, with the trail asserting the opposite.
#
# cr_ran can be 0 on a branch that HAS been pinned: cr-local-review.jsonl is
# append-only and SHARED across branches, and the scan window is the last 50
# rows, so a busy repo rolls a branch's own row out of view between the pin
# and a later --repin.
#
# So the same rule the first-time pin follows applies here: if the informed
# value is not available, change nothing and say why. Refusing costs a retry;
# proceeding costs the pin and lies about it.
if [ "$REPIN" = "1" ] && [ -n "$branch_slug" ] && [ "$cr_ran" = "0" ]; then
	_pin_state_add "repin-deferred-no-cr"
	echo "phase1-scaler: WARN: --repin REFUSED — CR has not reported for this branch (cr_ran=0: no COMPLETE review of a commit on this branch in the scan window), so there is no informed value to re-pin to. The existing pin is UNTOUCHED and nothing was logged; re-run after a CR round. (A shared, append-only cr-local-review.jsonl can roll this branch's row out of the 50-row scan window, which looks the same from here.)" >&2
elif [ "$REPIN" = "1" ] && [ -n "$branch_slug" ]; then
	# STAGE → AUDIT → SWAP (plex_arr_media_stack#1199). Nothing about the existing pin changes
	# until its replacement is written AND the change is on record:
	#
	#   stage  the new pin goes to a temp file beside the old one. Unwritable:
	#          refuse — old pin untouched, nothing logged.
	#   audit  then the row. --repin is sold as audit-logged, so a failed
	#          append REFUSES the repin, as every other audited escape in
	#          this repo refuses its override (see _lib/pipeline-skip.sh).
	#   swap   then one rename replaces the old pin.
	#
	# The previous order — remove, log, write — failed at every step: a failed
	# write left NO pin while --explain said repinned=1 and the row claimed a
	# new cap, and a failed append only warned before changing the cap. The
	# order before THAT logged first and removed second, so a failed removal
	# logged a change that never happened (verified: ROUNDS=3 served while the
	# row claimed new_rounds=5). An audit trail that records changes which did
	# not occur is worse than none; so is one that misses a change that did.
	#
	# One narrow window remains: the rename failing after a write into the same
	# directory succeeded (a sticky shared PHASE1_SCALER_PIN_DIR where another
	# user owns the old pin). It is reported, and the row then overstates.
	# Swapping before logging would trade it for an UNLOGGED change instead,
	# which is the worse of the two.
	_repin_ts=$(date -u +%Y-%m-%dT%H:%M:%SZ)
	_repin_tmp=$(_pin_stage "$_repin_ts") || _repin_tmp=""
	if [ -z "$_repin_tmp" ]; then
		_pin_state_add "repin-failed"
		echo "phase1-scaler: WARN: --repin could NOT write a replacement pin in $PIN_DIR — the pinned cap is UNCHANGED and nothing was logged. Fix the permissions and retry." >&2
	elif ! _repin_audit; then
		rm -f "$_repin_tmp" 2>/dev/null || true
		_pin_state_add "repin-audit-failed"
		echo "phase1-scaler: WARN: --repin REFUSED — its audit row could NOT be written to $_repin_log, and an unlogged cap change is what audit-logging rules out. The pinned cap is UNCHANGED; fix the log's permissions and retry." >&2
	elif ! mv -f "$_repin_tmp" "$PIN_FILE" 2>/dev/null; then
		rm -f "$_repin_tmp" 2>/dev/null || true
		_pin_state_add "repin-failed"
		echo "phase1-scaler: WARN: --repin logged its audit row but could NOT move the new pin into $PIN_FILE — the pinned cap is UNCHANGED, so that row records a re-pin that did not happen. Fix the permissions and retry." >&2
	else
		# Tracked SEPARATELY from `tier`. Appending "+repinned" to the tier
		# string meant the marker was persisted into the new pin file and
		# every later read reported `moderate+repinned` forever — a one-off
		# event conflated with the tier field, permanently.
		repinned=1
		pin_ts=$_repin_ts
	fi
fi

# Not after a successful --repin: the pin was just replaced with THIS resolve,
# and reading it back would only relabel a fresh number as a held one. A
# refused or failed --repin does read, so the old cap is still served.
if [ "$repinned" = "0" ] && [ -n "$branch_slug" ] && [ -f "$PIN_FILE" ]; then
	# ONE jq, not three. This runs on every gate call, and three sequential
	# forks reading the same small file — each with its own rc guard — is
	# three times the process cost for one read.
	#
	# NEWLINE-separated with one `read` per field, NOT `@tsv` + a single
	# `IFS=$'\t' read`. Tab is IFS *whitespace*, so consecutive tabs COLLAPSE:
	# a pin with no `.tier` produced `3\t\t<timestamp>`, the empty field
	# vanished, and pinned_at shifted into tier — REASON printed
	# `tier=2026-01-01T00:00:00Z`. Caught by the sentinel test, which is what
	# it was for. One field per line has no such rule: an empty line reads as
	# an empty variable, which is the whole point of reading it.
	# Each `read` is guarded because a CORRUPT pin makes jq fail, leaving
	# `_pin_vals` empty — the second and third reads then hit EOF, return
	# non-zero, and under `set -e` the group aborts the whole script. The
	# corrupt-pin path is supposed to WARN and re-resolve, so aborting there
	# would break the recovery this block exists to provide (and did, until
	# the corrupt-pin test caught it).
	_pin_rounds=""
	_pin_tier=""
	pin_ts=""
	_pin_vals=$(jq -r '(.rounds // ""), (.tier // ""), (.pinned_at // "")' "$PIN_FILE" 2>/dev/null) || _pin_vals=""
	{
		read -r _pin_rounds || true
		read -r _pin_tier || true
		read -r pin_ts || true
	} <<<"$_pin_vals"
	# CLAMPED to the table's own maximum, not merely "a positive integer".
	# The regex alone accepts `999`, so a corrupt or hand-edited pin could
	# demand a round count the tier table can never produce — and since the
	# cap is a ceiling on review iteration, an absurdly high one is a
	# treadmill with extra steps. Derived from SCALER_MAX_ROUNDS, which the
	# `high` tier also assigns from, so the two cannot drift.
	if [[ ${_pin_rounds:-} =~ ^[1-9][0-9]*$ ]] && [ "$_pin_rounds" -le "$SCALER_MAX_ROUNDS" ]; then
		rounds="$_pin_rounds"
		# A distinguishable sentinel, not the bare word "unknown" — which
		# reads like a tier name in REASON output and could be mistaken for
		# one the table actually produces.
		tier="${_pin_tier:-<pin-tier-missing>}"
		pinned=1
		# Touch on READ, so the prune below measures "last used" rather than
		# "first written". Without this a branch open past the prune window
		# loses its pin to any other branch's write and re-resolves at the
		# now-higher finding count — which is the #2544 treadmill, re-armed by
		# the housekeeping meant to be harmless.
		touch "$PIN_FILE" 2>/dev/null || true
	else
		# Corrupt or truncated pin: re-resolve rather than abort inside a hook,
		# and SAY so — a silently discarded pin looks identical to a first run.
		_pin_state_add "corrupt-recovered"
		echo "phase1-scaler: WARN: pin file $PIN_FILE is unreadable or has no valid rounds; re-resolving from current signals" >&2
		rm -f "$PIN_FILE" 2>/dev/null || true
		pin_ts=""
	fi
fi

# DO NOT PIN BEFORE CR HAS REPORTED. CR is the dominant signal — Phase 0.5 is
# a prefilter — and `cr-local-review.jsonl` is written ONLY by
# scripts/cr/local-review.sh, which ship-pr-cycle.sh invokes ONLY from its
# `phase2)` stage. But `_scaler_rounds` is called from the `phase1)` handler
# too (ship-pr-cycle.sh:1898), which runs BEFORE Phase 2 ever has.
#
# So on the mechanized path the first call reaching here always has p05_ran=1
# and cr_ran=0. An earlier version of this guard deferred only on
# `no-prefilter-signal` (p05_ran=0) — a tier that call sequence never
# produces. Every branch therefore pinned its ENTIRE budget from Phase-0.5
# data alone, and both consumers read that one pin: a branch whose prefilter
# came back clean pinned `all-clean rounds=1`, so when CR later returned 13
# findings the Phase-2 cap was already spent after a single round.
#
# That traded "ratchets upward forever" for "freezes too low before the
# dominant signal arrives" — worse, because it fires on the common path and,
# unlike the ratchet, cannot self-correct: nothing in the automated flow calls
# `--repin`.
#
# The rule is therefore CR-anchored: defer while CR has not reported, pin on
# the first resolve that has heard from it. `cr_ran`, not `cr_count`, because
# a genuine 0-finding CR round IS informed and must pin.
# `cr_ran` ALONE. An earlier cut also deferred on tier=no-prefilter-signal,
# kept as belt-and-braces from the previous rule — but that clause re-opened
# the ratchet: CR reporting 0 findings with no Phase 0.5 row gives total=0,
# p05_ran=0, hence that tier, so the resolve stayed unpinned at 2 even though
# CR HAD spoken. A later 13-finding round then raised the cap to 5. The whole
# bug, reintroduced by a redundant guard.
#
# Never under --repin, which has already settled the pin above: a successful
# one wrote it, and a refused one changes NOTHING — not even an absent pin.
if [ "$pinned" = "0" ] && [ -n "$branch_slug" ] && [ "$cr_ran" = "0" ]; then
	_pin_state_add "deferred-no-signal"
elif [ "$pinned" = "0" ] && [ -n "$branch_slug" ] && [ "$REPIN" = "0" ]; then
	pin_ts=$(date -u +%Y-%m-%dT%H:%M:%SZ)
	# Tracked explicitly rather than inferred from `[ -f "$PIN_FILE" ]`. The
	# existence test was WRONG when a stale pin from a prior run was already
	# there: a failed `mv` left the old file in place, the test passed, no
	# warning was printed, and the script went on serving a pin it had just
	# failed to update. That is the one outcome worse than not pinning.
	_pin_written=0
	if mkdir -p "$PIN_DIR" 2>/dev/null; then
		# Prune on write, so merged and deleted branches do not accumulate pins
		# forever. mtime is refreshed on every pinned READ (see above), so the
		# window measures time since the branch was last WORKED ON, not since
		# the pin was first written.
		#
		# Stated plainly rather than reassuringly: a wrongly-pruned pin costs
		# a RE-RESOLVE, and a re-resolve at a later, higher finding count is
		# exactly how the cap grows. So the 30-day window is a real tradeoff,
		# not a free one — it is survivable only because the read-touch keeps
		# an active branch out of range. A branch genuinely dormant for 30
		# days losing its cap is the accepted cost.
		#
		# BOTH signals, because neither alone is guaranteed. `find -delete`
		# does exit non-zero on a permission error here (measured: rc 1), so
		# the exit status is real — an earlier version of this comment claimed
		# it exits 0 and called the rc check decoration, which was WRONG: that
		# reading came from `$?` after a PIPELINE, which reports the last
		# command in the pipe, not find. Corrected rather than quietly
		# reworded, because the same mismeasurement would recur.
		#
		# stderr is still captured and checked, since a tool that reports a
		# partial failure without setting rc would otherwise prune nothing and
		# say nothing — and a prune that silently stops working just grows the
		# directory forever, which is the failure nobody notices until it is
		# large.
		# OUR filename shape exactly, not every JSON in the directory: the
		# slug, a dash, the cksum digits, `.json` — and that plus
		# `.ignored-tracked`, the name the tracked-pin redirect writes, or
		# those would accumulate forever. PHASE1_SCALER_PIN_DIR is
		# operator-supplied, and a `-delete` over files that merely LOOK like
		# ours, in a directory that turned out to hold something else, is a
		# destructive default for a hook that runs automatically. Narrow
		# first, delete second.
		#
		# `-regex`, because a glob cannot say "digits up to the extension": the
		# `-name '*-[0-9]*.json'` this replaced matched any dash-digit before
		# `.json` — report-2025-final.json included (plex_arr_media_stack#1199). Only `.`, `*`,
		# `[...]` and `\.` are used, which read the same in BSD find's basic
		# regex and GNU find's emacs default, and -regex matches the WHOLE path
		# on both — hence the leading `.*/`.
		_prune_rc=0
		_prune_err=$(find "$PIN_DIR" -maxdepth 1 \
			\( -regex '.*/[A-Za-z0-9._-][A-Za-z0-9._-]*-[0-9][0-9]*\.json' \
			-o -regex '.*/[A-Za-z0-9._-][A-Za-z0-9._-]*-[0-9][0-9]*\.json\.ignored-tracked' \) \
			-type f -mtime +30 -delete 2>&1 >/dev/null) || _prune_rc=$?
		if [ "$_prune_rc" -ne 0 ] || [ -n "$_prune_err" ]; then
			echo "phase1-scaler: WARN: could not prune stale pins in $PIN_DIR (rc=$_prune_rc${_prune_err:+: $_prune_err}); old branch pins may accumulate" >&2
		fi
		_pin_tmp=$(_pin_stage "$pin_ts") || _pin_tmp=""
		if [ -n "$_pin_tmp" ]; then
			if mv -f "$_pin_tmp" "$PIN_FILE" 2>/dev/null; then
				_pin_written=1
			else
				rm -f "$_pin_tmp" 2>/dev/null || true
			fi
		fi
	fi
	# An unwritable pin is not fatal: the tier just gets recomputed next call,
	# which is the old behaviour. Advisory, because the operator should know
	# the cap is not actually being held.
	if [ "$_pin_written" = "0" ]; then
		_pin_state_add "write-failed"
		echo "phase1-scaler: WARN: could not write the tier pin to $PIN_FILE — the cap will be re-resolved on every call (the pre-#2544 treadmill)" >&2
		# A pin that could not be replaced must not be READ next call either:
		# it holds a number this run already decided was out of date.
		#
		# Checked by ABSENCE. `rm -f` does return non-zero here on a
		# permission error (measured: rc 1) — an earlier comment claimed `-f`
		# always suppresses it, which is not what this platform does — but the
		# file being GONE is the property that actually matters, and it holds
		# whatever any rm implementation chooses to report.
		rm -f "$PIN_FILE" 2>/dev/null || true
		[ ! -f "$PIN_FILE" ] ||
			echo "phase1-scaler: WARN: a STALE pin remains at $PIN_FILE and could not be removed; the next call may read an out-of-date cap. Remove it by hand, or re-run with --repin once the directory is writable." >&2
	fi
fi

# Sensitive-path floor — compose/crypto/auth edits force min 2 rounds.
# (#2665) Diffed from the merge-base with the freshest ref for $BASE, like
# every other Phase 1 reader (_lib/review-base.sh is the SSOT): with a stale
# local main, an already-merged PR's compose or auth file landed in this list
# and raised the floor for a branch that never touched one.
_scope_base=$BASE
if [ -n "$SCALER_DIR" ] && [ -r "$SCALER_DIR/../_lib/review-base.sh" ]; then
	# shellcheck source=../_lib/review-base.sh
	. "$SCALER_DIR/../_lib/review-base.sh" && _scope_base=$(review_base_rev "$BASE")
fi
sensitive=0
changed_files=$(git diff --name-only "${_scope_base}..HEAD" 2>/dev/null || echo "")
case "$changed_files" in
*"stacks/"*compose.yaml* | *"config/"*.enc* | *"authelia/"* | *"swag/"* | *".gitleaks"*)
	sensitive=1
	;;
esac
if [ "$sensitive" = "1" ] && [ "$rounds" -lt 2 ]; then
	rounds=2
	tier="${tier}+sensitive-floor"
fi

# PHASE1_MIN_ROUNDS (CLAUDE.md legacy env var) is also honored — if set,
# round count never drops below it. Defaults to 0 so the scaler tier
# decision is authoritative when the env var is unset.
min_rounds="${PHASE1_MIN_ROUNDS:-0}"
if [[ $min_rounds =~ ^[0-9]+$ ]] && [ "$rounds" -lt "$min_rounds" ]; then
	rounds="$min_rounds"
	tier="${tier}+min=$min_rounds"
fi

if [ "$EXPLAIN" = "1" ]; then
	echo "ROUNDS=$rounds"
	# `pinned` is reported so the operator can tell a held cap from a freshly
	# computed one — without it, a pin and a coincidentally-equal recompute
	# print identically, and the whole point is knowing the number is stable.
	# `repinned` is reported as its OWN field rather than appended to `tier`.
	# The first cut did `tier="${tier}+repinned"`, which then got persisted into
	# the new pin file — so every later read reported `moderate+repinned`
	# forever, conflating a one-off event with the tier field permanently.
	#
	# Built up plainly instead of inline. The previous form embedded control
	# flow in the string via `$([ x ] && printf ...)`, a command substitution
	# whose non-zero exit was silently load-bearing, sitting next to a `${x:+}`
	# expansion — dense enough to be hard to edit safely.
	_reason_extra=""
	[ -n "$pin_ts" ] && _reason_extra=" pinned_at=$pin_ts"
	[ "$repinned" = "1" ] && _reason_extra="$_reason_extra repinned=1"
	# pin_state rides the PARSED channel so consumers that discard stderr can
	# still see that pinning failed — see the pin_state declaration for why
	# that matters.
	[ "$pin_state" = "ok" ] || _reason_extra="$_reason_extra pin=$pin_state"
	echo "REASON=tier=$tier phase0.5=$p05_count p05_ran=$p05_ran cr=$cr_count sensitive=$sensitive pinned=$pinned$_reason_extra"
else
	# STDOUT IS THE INTEGER AND NOTHING ELSE on this path. Two consumers gate
	# on `^[1-9][0-9]*$` / `^[0-9]+$` (hooks/phase1-before-cr.sh,
	# hooks/pre-push-pipeline-gate.sh) and fall back to 5 rounds — the MAXIMUM,
	# i.e. this feature's own bug — if anything else leaks here. Every
	# diagnostic above goes to stderr for exactly this reason.
	printf '%s' "$rounds"
fi
