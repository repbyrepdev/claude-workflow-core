#!/bin/bash
set -euo pipefail
# v4.23-I (#555): commit-time bats-gate with assertion-weakening detection.
# Absorbs v4.23-K (#557) scope.
#
# LAYER 1 (staged .sh files): refuse commit unless content has been
# exercised by matching bats within last 1h at current content hash.
#
# LAYER 2 (staged .bats files): refuse commit on net-negative assertion
# changes OR new `skip "..."` without a #NNN ref in the skip message.
#
# Bypass:
#   TEST_GATE_SKIP=1 TEST_GATE_SKIP_REASON="<text>" git commit ...
#     — full bypass, reason required, logged + counted
#   TEST_GATE_WEAKEN_OK=1 git commit ...
#     — allow assertion-weakening specifically (legit spec changes)
#   BATS_GATE_AUTORUN=0 git commit ... (v4.30.C #798)
#     — refuse on drift instead of auto-running scripts/test.sh inside
#       the gate. Default (=1) auto-runs missing test + accepts on pass.
#
# Both bypasses log to .claude/logs/test-gate-skip.jsonl.
# session-start-report surfaces >3/day routine use.

REPO_ROOT=$(git rev-parse --show-toplevel 2>/dev/null || pwd)
cd "$REPO_ROOT" || exit 2

# v0.6.2 (#35): graceful no-op for consumers without bats infra.
# Detect by presence of .claude/tests/ OR scripts/test.sh. If neither
# exists, the gate doesn't apply — consumer hasn't adopted bats yet.
# Honor BATS_GATE_OPTIONAL=0 to force the gate even without infra (for
# operators who want the gate as a forcing function to set up bats).
if [ "${BATS_GATE_OPTIONAL:-1}" = "1" ]; then
	if [ ! -d "$REPO_ROOT/.claude/tests" ] && [ ! -x "$REPO_ROOT/scripts/test.sh" ]; then
		exit 0
	fi
fi

# v4.28-W3-C r5 (#676 expansion): every gate appends to the universal
# acknowledgment sentinel on FAIL so a single `cat hook-output-pending.txt`
# surfaces all blockers (bats + dogfood + lint + prove-yourself) in one
# place instead of per-gate jsonl walks.
LIB_HOOK_ACK="$(dirname "$0")/../_lib/hook-ack.sh"
# shellcheck source=../_lib/hook-ack.sh
[ -f "$LIB_HOOK_ACK" ] && source "$LIB_HOOK_ACK"
# v0.34.31 (#2235): consumer-aware canonical-skip — no-op in the plugin itself.
LIB_CCS="$(dirname "$0")/../_lib/canonical-consumer-skip.sh"
# shellcheck source=../_lib/canonical-consumer-skip.sh
[ -f "$LIB_CCS" ] && source "$LIB_CCS"
# (#2642) The bats-scope SSOT. Four lines, identical in all three
# consumers (pre-commit-hooks/bats-gate.sh, hooks/pre-push-pipeline-gate.sh,
# scripts/test.sh). Something must find _lib/ before anything in _lib/ can
# run — resolve-plugin-helper.sh lives there too, so it shares the problem —
# but everything ELSE the block used to do (capture stderr, warn on a
# partial load) now happens inside the library, which is where it belongs.
# Flagged three rounds running as duplication; this is the irreducible part.
_scope_self=$(cd "$(dirname "$0")/.." 2>/dev/null && pwd) || _scope_self=""
# shellcheck source=../_lib/bats-scope.sh
[ -n "$_scope_self" ] && [ -r "$_scope_self/_lib/bats-scope.sh" ] && . "$_scope_self/_lib/bats-scope.sh"
# shellcheck source=../_lib/bats-scope.sh
[ -n "$_scope_self" ] && [ -r "$_scope_self/.claude/_lib/bats-scope.sh" ] &&
	! [ "$(type -t bats_in_scope 2>/dev/null)" = "function" ] && . "$_scope_self/.claude/_lib/bats-scope.sh"
# FAIL CLOSED, once, here — not per file. An unloadable scope predicate must
# not silently mean "nothing is in scope", which is the gate quietly
# switching itself off and would look exactly like a passing commit. Checked
# at load rather than inside the per-file loop: the condition cannot change
# between files, and a guard that fires on the first file reads as a
# property of that file.
# `type -t` == function, NOT `command -v`. command -v also finds
# EXECUTABLES on PATH, so a stray file named bats_in_scope anywhere on
# $PATH would satisfy this guard and then BE the scope predicate — an
# external program deciding what the gate enforces. Requiring a shell
# function means only the sourced library can satisfy it.
if ! [ "$(type -t bats_in_scope 2>/dev/null)" = "function" ]; then
	echo "bats-gate: ERROR: _lib/bats-scope.sh did not load — refusing to run with an unknown scope (an empty scope would pass every commit silently). Fix the plugin install." >&2
	exit 2
fi
# Empty OR useless. A non-empty list that selects nothing — a typo, which
# is likelier than the deliberate off switch — produces the identical
# silent pass, so the RESULT is what gets checked, not the spelling.
if bats_scope_is_empty || bats_scope_is_unusable; then
	echo "bats-gate: ERROR: BATS_SCOPE_DIRS points at NO directory that exists here ('${BATS_SCOPE_DIRS-<unset>}') — every staged script would pass with no test and no recorded bypass. Check for a typo. To disable the gate deliberately, use TEST_GATE_SKIP=1 TEST_GATE_SKIP_REASON=\"...\", which is audited." >&2
	exit 2
fi
_bats_gate_ack() {
	command -v hook_ack_append >/dev/null 2>&1 &&
		hook_ack_append "bats-gate" "$1" "$2"
}

# An auto-run suite runs INSIDE `git commit`, where git exports GIT_DIR,
# GIT_INDEX_FILE and friends. A suite that builds a scratch repo (`git init`,
# `git config` in a temp dir) then acts on THIS repository instead: on
# 2026-12-14 that re-initialised a consumer repo and this one as bare and
# rewrote a repo's user identity. So a suite runs with them cleared; the gate
# keeps them for its own reads of the staged content.
#
# Cleared from git's OWN list, not a hand-written one: `git rev-parse
# --local-env-vars` names every repo-local variable (15 on git 2.50: among
# them GIT_CONFIG_PARAMETERS, which carries `-c` config into each child git,
# and GIT_CONFIG_COUNT) and answers outside a repository too. A list that
# cannot be read is a refusal, not a suite run with the commit's env intact.
_run_suite() { # $1 = .bats file; the output and status of scripts/test.sh
	(
		if ! _git_env=$(git rev-parse --local-env-vars) || [ -z "$_git_env" ]; then
			echo "bats-gate: ERROR: \`git rev-parse --local-env-vars\` gave no list — refusing to auto-run $1 with the commit's git environment still exported" >&2
			exit 2
		fi
		while IFS= read -r _v; do
			[ -z "$_v" ] || unset "$_v"
		done <<<"$_git_env"
		scripts/test.sh "$1"
	)
}

# Full-bypass path — log + allow.
if [ "${TEST_GATE_SKIP:-0}" = "1" ]; then
	reason="${TEST_GATE_SKIP_REASON:-}"
	if [ -z "$reason" ]; then
		echo 'bats-gate: TEST_GATE_SKIP=1 requires TEST_GATE_SKIP_REASON="<text>"' >&2
		exit 2
	fi
	SKIP_LOG="$REPO_ROOT/.claude/logs/test-gate-skip.jsonl"
	mkdir -p "$(dirname "$SKIP_LOG")" 2>/dev/null || true
	jq -nc --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg reason "$reason" \
		--arg kind "full-skip" \
		'{ts: $ts, kind: $kind, reason: $reason}' \
		>>"$SKIP_LOG" 2>/dev/null || true
	echo "bats-gate: TEST_GATE_SKIP=1 — bypassing (reason: $reason)" >&2
	exit 0
fi

STAGED=$(git diff --cached --name-only --diff-filter=ACMR)
[ -z "$STAGED" ] && exit 0

BATS_LOG="$REPO_ROOT/.claude/logs/bats-run.jsonl"
GATE_SKIP_LOG="$REPO_ROOT/.claude/logs/test-gate-skip.jsonl"
FAIL=0

# ---------- LAYER 1: staged .sh gate ----------

check_sh_gate() {
	local sh=$1

	# v0.34.31 (#2235): canonical .sh in a consumer is validated upstream +
	# byte-identity-enforced by hash-drift — don't require a local bats pass.
	if command -v canonical_consumer_skip >/dev/null 2>&1 && canonical_consumer_skip "$sh"; then
		return 0
	fi

	# Opt-out: `# bats-required: 0` header. Scan the full file — a long
	# shebang/license block before the directive would hide it from the
	# prior `head -5` scan. grep -m1 short-circuits on the first match
	# so full-file scan has negligible cost on typical scripts.
	if git show ":$sh" 2>/dev/null | grep -m1 -qE '^#[[:space:]]*bats-required:[[:space:]]*0\b'; then
		return 0
	fi

	# (#2642) Scope comes from _lib/bats-scope.sh, not a local copy. The
	# copy that used to live here listed consumer paths only, so in this
	# repo it matched `scripts/` and nothing else — 22% of production.
	#
	bats_in_scope "$sh" || return 0

	# Find a .bats that `# covers:` this script. -print0/NUL-delimited
	# read so filenames containing newlines don't break the loop.
	local matching_bats=""
	while IFS= read -r -d '' b; do
		hdr=$(git show ":$b" 2>/dev/null | grep -m1 -E '^#[[:space:]]*covers:' | sed -E 's/^#[[:space:]]*covers:[[:space:]]*//' || true)
		for p in $hdr; do
			if [ "$p" = "$sh" ]; then
				matching_bats="$b"
				break 2
			fi
		done
	done < <(find .claude/tests -name "*.bats" -print0 2>/dev/null)

	if [ -z "$matching_bats" ]; then
		echo "bats-gate: $sh has no matching .bats (no 'covers: $sh' header)" >&2
		echo "  Write a bats file or mark this script '# bats-required: 0' with justification" >&2
		_bats_gate_ack "no-matching-bats" "$sh"
		FAIL=$((FAIL + 1))
		return
	fi

	# Compute current content hash from the STAGED blob, not working tree.
	# v4.30.B #802: semantic hash via shfmt -mn (comment + whitespace
	# stripped) so comment-only edits don't invalidate recent passes.
	# Falls back to byte-exact when shfmt is unavailable or rejects input.
	local hash=""
	if [ -r "$(dirname "$0")/../_lib/semantic-hash.sh" ]; then
		# shellcheck source=../_lib/semantic-hash.sh
		. "$(dirname "$0")/../_lib/semantic-hash.sh"
		# CR PR #803 r2 MAJOR: capture rc with `|| sem_rc=$?` per
		# AGENTS.md rule. Bare `hash=$(...)` under set -euo pipefail
		# exits the script when the function returns non-zero,
		# bypassing the documented byte-exact fallback below.
		local sem_rc=0
		hash=$(compute_semantic_hash_staged "$sh" 2>/dev/null) || sem_rc=$?
		[ "$sem_rc" -eq 0 ] || hash=""
	fi
	if [ -z "$hash" ]; then
		if command -v sha256sum >/dev/null 2>&1; then
			hash=$(git show ":$sh" 2>/dev/null | sha256sum | awk '{print $1}')
		elif command -v shasum >/dev/null 2>&1; then
			hash=$(git show ":$sh" 2>/dev/null | shasum -a 256 | awk '{print $1}')
		fi
	fi
	[ -n "$hash" ] || {
		echo "bats-gate: cannot compute hash for $sh (no sha256sum/shasum)" >&2
		_bats_gate_ack "no-hash-tool" "$sh"
		FAIL=$((FAIL + 1))
		return
	}

	# Look for recent (< 1h) pass log with matching path+hash
	if [ ! -f "$BATS_LOG" ]; then
		# v4.30.C #798: auto-run on no-log path too (not just hash-drift).
		# Same accept/refuse pattern as below.
		if [ "${BATS_GATE_AUTORUN:-1}" = "1" ]; then
			echo "bats-gate: $sh edited but no bats log yet — auto-running scripts/test.sh $matching_bats" >&2
			if _run_suite "$matching_bats" >&2; then
				echo "bats-gate: auto-run completed for $sh (log seeded)" >&2
				# CR PR #799 r3 MAJOR: defensively verify the log was
				# actually written. A stub or partial auto-run can exit 0
				# without seeding the log; falling through to jq under
				# set -euo pipefail would terminate the hook on jq's
				# read-of-missing-file rc, bypassing FAIL+=1 accounting.
				if [ ! -f "$BATS_LOG" ]; then
					echo "bats-gate: auto-run completed but did not write $BATS_LOG" >&2
					_bats_gate_ack "autorun-missing-log" "$sh"
					FAIL=$((FAIL + 1))
					return
				fi
				# Fall through to the hash-match check below; if scripts/
				# test.sh seeded a matching entry the next jq query passes.
			else
				echo "bats-gate: auto-run FAILED for $matching_bats — fix the failure above + retry" >&2
				_bats_gate_ack "autorun-failed" "$sh"
				FAIL=$((FAIL + 1))
				return
			fi
		else
			echo "bats-gate: $sh edited but .claude/logs/bats-run.jsonl doesn't exist yet" >&2
			echo "  Run: scripts/test.sh $matching_bats" >&2
			_bats_gate_ack "no-bats-log" "$sh"
			FAIL=$((FAIL + 1))
			return
		fi
	fi

	local now_s cutoff_s
	now_s=$(date -u +%s)
	cutoff_s=$((now_s - 3600))

	# jq filter: entries with matching path+hash, pass, AND ts > cutoff.
	# NOTE: jq precedence — `|` has LOWER precedence than `and`, so the
	# parens around `((...)|any(...))` are required. Without them the
	# filter parses as `(select(A and X)) | any(...)` which tries to
	# iterate a boolean and crashes with "Cannot iterate over boolean".
	local found
	found=$(jq -r --arg p "$sh" --arg h "$hash" --argjson cutoff "$cutoff_s" '
		select(
			.status == "pass" and
			((.tested_files // []) | any(.path == $p and .hash == $h))
		) |
		(.ts | fromdateiso8601? // 0) as $ts |
		select($ts > $cutoff) |
		.ts
	' "$BATS_LOG" 2>/dev/null | tail -1)

	if [ -z "$found" ]; then
		# v4.30.C #798: auto-run the missing test instead of refusing
		# the commit outright. Operator was about to run this manually
		# anyway; doing it inside the gate eliminates the round-trip.
		# Override: BATS_GATE_AUTORUN=0 keeps the old refuse-only path.
		if [ "${BATS_GATE_AUTORUN:-1}" = "1" ]; then
			echo "bats-gate: $sh content not verified — auto-running scripts/test.sh $matching_bats" >&2
			# scripts/test.sh writes to BATS_LOG on success; re-query
			# the same jq filter to confirm a fresh matching entry now
			# exists. Surface auto-run stderr if it fails.
			local autorun_err
			autorun_err=$(mktemp -t bats-gate-autorun.XXXXXX) || autorun_err=/dev/null
			if _run_suite "$matching_bats" >&2 2>"$autorun_err"; then
				# Re-check; auto-run should have added a matching entry.
				now_s=$(date -u +%s)
				cutoff_s=$((now_s - 3600))
				found=$(jq -r --arg p "$sh" --arg h "$hash" --argjson cutoff "$cutoff_s" '
					select(
						.status == "pass" and
						((.tested_files // []) | any(.path == $p and .hash == $h))
					) |
					(.ts | fromdateiso8601? // 0) as $ts |
					select($ts > $cutoff) |
					.ts
				' "$BATS_LOG" 2>/dev/null | tail -1)
				[ "$autorun_err" != /dev/null ] && rm -f "$autorun_err"
				if [ -n "$found" ]; then
					echo "bats-gate: auto-run cleared the drift for $sh" >&2
					return
				fi
				echo "bats-gate: auto-run completed but no matching log entry for $sh — check $matching_bats covers it" >&2
			else
				[ "$autorun_err" != /dev/null ] && [ -s "$autorun_err" ] && head -c 400 "$autorun_err" >&2
				[ "$autorun_err" != /dev/null ] && rm -f "$autorun_err"
				echo "bats-gate: auto-run FAILED for $matching_bats — fix the failure above + retry" >&2
			fi
		fi
		echo "bats-gate: $sh content not verified by recent bats pass" >&2
		echo "  Run: scripts/test.sh $matching_bats" >&2
		_bats_gate_ack "stale-bats-pass" "$sh"
		FAIL=$((FAIL + 1))
		return
	fi
}

# ---------- LAYER 2: staged .bats gate ----------
#
# What counts as an assertion line and as a skip line, in both the plain
# and the merge count below.
ASSERT_ERE='([[:space:]]\[[[:space:]]|[[:space:]]\[\[[[:space:]]|[[:space:]]run[[:space:]]|[[:space:]]assert_|\{[[:space:]]*\[[[:space:]])'
SKIP_ERE='[[:space:]]*skip[[:space:]]+["\047]'

# (#2703) In a MERGE, `git diff --cached` compares the result with HEAD,
# the first parent only, so every test edit that arrived from the other
# parent reads as this commit's own. A branch that rewrote or dropped an
# assertion, already gated on its own side, got its merge refused, and each
# such merge needed TEST_GATE_WEAKEN_OK=1, which the owner approves every
# time.
#
# So a merge is judged by what it changes against EVERY parent, counted by
# line content, not position: the order the parents hold their lines in
# must not hide a removal (git's combined diff aligns lines by position, so
# it missed them).
# For each distinct assertion line, the merge removes
#     max(0, its lowest count in any parent - its count in the result)
# and adds
#     max(0, its count in the result - its highest count in any parent),
# and added untracked skips are counted the same way. A file taken whole
# from one side counts nothing; a resolution that deletes an assertion
# every parent has counts it. Two sides each removing a different copy of
# the same line also counts as a removal, so the count errs toward refusing
# a clean merge, not toward passing a weakened one.
#
# FAIL CLOSED. A merge whose parents or file versions cannot be read, or
# whose count fails, is REFUSED. It does not fall back to the diff against
# HEAD: that diff nets the other side's added assertions against the
# merge's own removals, so it can pass a merge that drops an assertion
# every parent kept.
MERGE_STATE="" # plain, merge or broken; worked out at the first .bats file
MERGE_WHY=""
_merge_setup() {
	local head_file heads sha
	MERGE_STATE=broken
	if ! head_file=$(git rev-parse --git-path MERGE_HEAD 2>/dev/null) || [ -z "$head_file" ]; then
		MERGE_WHY="git cannot say where MERGE_HEAD is"
		return 0
	fi
	if [ ! -e "$head_file" ] && [ ! -L "$head_file" ]; then
		MERGE_STATE=plain
		return 0
	fi
	if ! heads=$(cat "$head_file" 2>/dev/null); then
		MERGE_WHY="cannot read $head_file"
		return 0
	fi
	if ! git rev-parse -q --verify 'HEAD^{commit}' >/dev/null 2>&1; then
		MERGE_WHY="HEAD is not a commit"
		return 0
	fi
	MERGE_PARENTS=(HEAD)
	# One line per merged head: two or more for an octopus merge.
	while IFS= read -r sha; do
		[ -n "$sha" ] || continue
		if ! git rev-parse -q --verify "$sha^{commit}" >/dev/null 2>&1; then
			MERGE_WHY="$head_file names '$sha', which is not a commit here"
			return 0
		fi
		MERGE_PARENTS+=("$sha")
	done <<<"$heads"
	if [ "${#MERGE_PARENTS[@]}" -lt 2 ]; then
		MERGE_WHY="$head_file names no commit"
		return 0
	fi
	MERGE_STATE=merge
}

_tag_lines() { # $1 = version, $2 = kind (A or S), $3 = lines; one tagged line each
	[ -n "$3" ] || return 0
	local l
	while IFS= read -r l; do
		printf '%s\t%s\t%s\n' "$1" "$2" "$l"
	done <<<"$3"
}

# Prints "<added> <removed> <untracked skips>" for $1 in a merge, counted as
# described above. Returns non-zero when any version of the file cannot be
# read or counted, and the caller refuses.
_merge_counts() {
	local b=$1 rev obj entry content lines chunk tagged="" v=0
	# Version 0 is the staged result, then one version per parent.
	for rev in "" "${MERGE_PARENTS[@]}"; do
		if [ -z "$rev" ]; then
			obj=$(git rev-parse -q --verify ":$b" 2>/dev/null) || return 1
		elif ! obj=$(git rev-parse -q --verify "$rev:$b" 2>/dev/null); then
			# A failed lookup is not proof the file is absent: an unreadable
			# tree fails it too, and counting that parent as empty would hide
			# a shared assertion's removal. The parent has none of the lines
			# only when its tree reads and does not hold the path.
			entry=$(git ls-tree "$rev" -- "$b" 2>/dev/null) || return 1
			[ -z "$entry" ] || return 1
			obj=""
		fi
		content=""
		if [ -n "$obj" ]; then
			content=$(git cat-file blob "$obj") || return 1
		fi
		# grep exits 1 for no match and 2 for an error.
		lines=$(printf '%s\n' "$content" | grep -E "$ASSERT_ERE") || [ $? -eq 1 ] || return 1
		chunk=$(_tag_lines "$v" A "$lines") || return 1
		tagged=$tagged$chunk$'\n'
		lines=$(printf '%s\n' "$content" | grep -E "^$SKIP_ERE") || [ $? -eq 1 ] || return 1
		if [ -n "$lines" ]; then
			lines=$(printf '%s\n' "$lines" | grep -vE '#[0-9]+') || [ $? -eq 1 ] || return 1
		fi
		chunk=$(_tag_lines "$v" S "$lines") || return 1
		tagged=$tagged$chunk$'\n'
		v=$((v + 1))
	done
	printf '%s' "$tagged" | awk -v n=$((v - 1)) '
		{
			t = index($0, "\t")
			if (!t) next
			key = substr($0, t + 1)
			seen[key] = 1
			count[substr($0, 1, t - 1) SUBSEP key]++
		}
		END {
			added = 0; removed = 0; skips = 0
			for (key in seen) {
				r = count["0" SUBSEP key] + 0
				lo = -1; hi = 0
				for (p = 1; p <= n; p++) {
					c = count[p SUBSEP key] + 0
					if (lo < 0 || c < lo) lo = c
					if (c > hi) hi = c
				}
				if (substr(key, 1, 1) == "A") {
					if (lo > r) removed += lo - r
					if (r > hi) added += r - hi
				} else if (r > hi) skips += r - hi
			}
			print added, removed, skips
		}'
}

_is_count() { case "$1" in "" | *[!0-9]*) return 1 ;; esac }

check_bats_gate() {
	local b=$1
	local added_asserts removed_asserts added_skips_no_ref

	# v4.23-W (#592): file-level opt-out. A bats file that intentionally
	# contains `skip "..."` strings or heredoc assertions as FIXTURE
	# content (e.g., tests that exercise the bats-gate itself) can
	# declare `# bats-gate: fixture-file` in its header. When present,
	# layer-2 checks are relaxed — we still print a note so the opt-out
	# is visible in pre-commit output, but we don't refuse.
	if git show ":$b" 2>/dev/null | head -5 | grep -qE '^#[[:space:]]*bats-gate:[[:space:]]*fixture-file\b'; then
		echo "bats-gate: $b marked 'fixture-file' — skipping assertion/skip checks" >&2
		return
	fi

	[ -n "$MERGE_STATE" ] || _merge_setup
	if [ "$MERGE_STATE" = broken ]; then
		echo "bats-gate: $b: a merge is in progress, but its parents cannot be read ($MERGE_WHY) — refusing rather than guessing what the merge changes" >&2
		_bats_gate_ack "merge-unreadable" "$b"
		FAIL=$((FAIL + 1))
		return
	fi

	if [ "$MERGE_STATE" = merge ]; then
		local counts extra=""
		if ! counts=$(_merge_counts "$b") ||
			! read -r added_asserts removed_asserts added_skips_no_ref extra <<<"$counts" ||
			! _is_count "$added_asserts" || ! _is_count "$removed_asserts" ||
			! _is_count "$added_skips_no_ref" || [ -n "$extra" ]; then
			echo "bats-gate: $b: could not count what this merge changes — refusing rather than letting it through unchecked" >&2
			_bats_gate_ack "merge-count-failed" "$b"
			FAIL=$((FAIL + 1))
			return
		fi
	else
		# Count added/removed assertion lines. Bats tests commonly have
		# assertions inline inside `{ ... }` blocks, so the regex matches
		# `[ ` / `[[ ` / `run ` / `assert_` ANYWHERE on a diff line, not just
		# at line start. The `|| true` suffixes are required under pipefail
		# because grep returns non-zero on zero matches.
		added_asserts=$(git diff --cached -- "$b" 2>/dev/null |
			grep -v '^+++' | grep -cE "^\\+.*$ASSERT_ERE" || true)
		removed_asserts=$(git diff --cached -- "$b" 2>/dev/null |
			grep -v '^---' | grep -cE "^-.*$ASSERT_ERE" || true)

		# Count added `skip "..."` OR `skip '...'` calls WITHOUT a #NNN ref in the message.
		added_skips_no_ref=$(git diff --cached -- "$b" 2>/dev/null |
			grep -E "^\\+$SKIP_ERE" |
			grep -vcE '#[0-9]+' || true)
	fi

	# Weakening bypass: allow net-negative asserts + unanchored skips.
	if [ "${TEST_GATE_WEAKEN_OK:-0}" = "1" ]; then
		if [ "$removed_asserts" -gt "$added_asserts" ] || [ "$added_skips_no_ref" -gt 0 ]; then
			mkdir -p "$(dirname "$GATE_SKIP_LOG")" 2>/dev/null || true
			jq -nc --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg file "$b" \
				--arg kind "weaken-ok" \
				--argjson removed "$removed_asserts" --argjson added "$added_asserts" \
				--argjson skips "$added_skips_no_ref" \
				'{ts: $ts, kind: $kind, file: $file, removed_asserts: $removed, added_asserts: $added, added_skips_no_ref: $skips}' \
				>>"$GATE_SKIP_LOG" 2>/dev/null || true
			echo "bats-gate: TEST_GATE_WEAKEN_OK=1 — allowing weakening in $b" >&2
		fi
		return
	fi

	# Net-negative assertions: refuse
	if [ "$removed_asserts" -gt "$added_asserts" ]; then
		echo "bats-gate: $b removed more assertions ($removed_asserts) than it added ($added_asserts)" >&2
		[ "$MERGE_STATE" != merge ] || echo "  (merge: only what this merge itself changes, against every parent)" >&2
		echo "  Looks like a silent weakening. If the spec genuinely changed, set TEST_GATE_WEAKEN_OK=1" >&2
		_bats_gate_ack "assertion-weakening" "$b"
		FAIL=$((FAIL + 1))
	fi

	# Silent skips (no #NNN tracking)
	if [ "$added_skips_no_ref" -gt 0 ]; then
		echo "bats-gate: $b added $added_skips_no_ref skip(s) without a #NNN sub-issue reference" >&2
		[ "$MERGE_STATE" != merge ] || echo "  (merge: only what this merge itself changes, against every parent)" >&2
		echo '  Tracked skips look like: skip "pending #1234 — reason"' >&2
		echo "  Silent skips are regression rot. If genuinely necessary, set TEST_GATE_WEAKEN_OK=1" >&2
		_bats_gate_ack "untracked-skip" "$b"
		FAIL=$((FAIL + 1))
	fi
}

# ---------- Apply gates ----------

while IFS= read -r f; do
	[ -z "$f" ] && continue
	case "$f" in
	*.sh)
		check_sh_gate "$f"
		;;
	*.bats)
		check_bats_gate "$f"
		;;
	esac
done <<<"$STAGED"

if [ "$FAIL" -gt 0 ]; then
	echo "" >&2
	echo "bats-gate: $FAIL gate violation(s). Emergency bypass:" >&2
	echo '  TEST_GATE_SKIP=1 TEST_GATE_SKIP_REASON="<reason>" git commit ...' >&2
	exit 1
fi

exit 0
