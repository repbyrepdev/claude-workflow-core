#!/bin/bash
set -euo pipefail
# v4.24-O (#601) — scoped bats runner for the iteration loop.
#
# Problem this solves: `scripts/test.sh` (full suite) on every loop runs
# 668 tests when you only need the 10-20 that cover the file you touched.
# Before this helper I (Claude) was cycling through the whole suite ~4×
# per session — 2600+ redundant test executions per multi-commit PR.
#
# What this does:
#   1. Compute touched .sh + .bats via `git diff --name-only` against a
#      reference (default: HEAD vs main; configurable via BASE= env var or
#      --base <ref>).
#   2. For each touched .sh, find matching .bats via `# covers:` header
#      directive (same SSOT bats-gate + scripts/test.sh already consume).
#   3. Union with directly-touched .bats files.
#   4. Run only those files via `scripts/test.sh <file1> <file2> …`.
#   5. Nothing touched → no-op (exit 0 silently).
#
# Flags:
#   --base <ref>   diff against <ref> instead of main (also: BASE= env var)
#   --list         print the .bats files this change routes to, then stop.
#                  Makes the covers:/audits: routing rules observable, and
#                  therefore testable. Exits 0 with empty stdout when nothing
#                  routes — a list of nothing, not an error.
#   --help, -h     this header
#
# When to use this vs full `scripts/test.sh`:
#   - Iteration loop, between edits → test-touched.sh (fast)
#   - Before commit and before push → nothing more: both gates ask for a pass
#     of each changed script, and the commit gate runs what has none. The push
#     gate asks for one of each changed suite too, which this has run
#   - The full suite → the weekly baseline run, which also covers what this
#     cannot see: a suite that only uses a changed script and does not name it

# TEST_REPO_ROOT names another repository to do this for, as in scripts/test.sh:
# empty, it is refused there and here. Its own scripts/test.sh runs the suites.
REPO_ROOT=${TEST_REPO_ROOT-$(cd "$(dirname "$0")/.." && pwd)}
if [ ! -d "$REPO_ROOT" ]; then
	echo "test-touched: TEST_REPO_ROOT='$REPO_ROOT' is not a directory" >&2
	exit 2
fi
cd "$REPO_ROOT" || exit 2
REPO_ROOT=$PWD # from here a relative path would name another folder
[ -z "${TEST_REPO_ROOT+x}" ] || export TEST_REPO_ROOT=$PWD

BASE="${BASE:-}"
# Initialised here, NOT read as `${LIST_ONLY:-0}` at the use site: an exported
# LIST_ONLY=1 anywhere upstream would otherwise turn this runner into a lister
# that prints paths and exits 0 having run nothing, while callers that treat
# exit 0 as "scoped tests passed" stayed satisfied. A flag is not
# ambient state. The suite covering this had to `env -u LIST_ONLY` around every
# invocation, which was the smell.
LIST_ONLY=0
PASS_ARGS=()
while [ "$#" -gt 0 ]; do
	case "$1" in
	--base)
		if [ -z "${2:-}" ] || [[ ${2:-} == -* ]]; then
			echo "test-touched: Missing value for --base" >&2
			exit 1
		fi
		BASE="$2"
		shift 2
		;;
	--list)
		# Print the files this change routes to, then stop. Makes the
		# covers:/audits: routing rules observable — and therefore testable.
		LIST_ONLY=1
		shift
		;;
	--help | -h)
		# The header block runs from just after `set -...` to the first
		# non-comment line. Derived, not a hardcoded `4,30p` range — that
		# range silently stopped covering the header the moment a flag was
		# documented in it, so `--list` shipped absent from its own help.
		# Anchored on `set -` rather than on line 1 because the shebang and
		# the `# bats-required:` directive precede it and are not help text.
		awk '/^set -/ { inhdr = 1; next }
		     inhdr { if (!/^#/) exit; sub(/^# ?/, ""); print }' "$0"
		exit 0
		;;
	*)
		PASS_ARGS+=("$1")
		shift
		;;
	esac
done

# Default base: main (branch-scoped diff). Fall back to HEAD~1 on
# detached-head / no-main repos.
if [ -z "$BASE" ]; then
	if git rev-parse --verify main >/dev/null 2>&1; then
		BASE="main"
	else
		BASE="HEAD~1"
	fi
fi

# (#2665) The touched set starts at the merge-base with the freshest ref
# for $BASE (origin/<base> once fetched), not at the local tip: after a
# squash merge + rebase onto origin/main, `main...HEAD` measured from the
# stale local main and routed the merged PR's suites too. _lib/review-base.sh
# is the SSOT (plugin layout: _lib/; consumer: .claude/_lib/). BASE stays
# as given wherever that is already exact, and when nothing resolves.
for _rb_lib in "$REPO_ROOT/_lib/review-base.sh" "$REPO_ROOT/.claude/_lib/review-base.sh"; do
	if [ -r "$_rb_lib" ]; then
		# shellcheck source=../_lib/review-base.sh
		. "$_rb_lib"
		BASE=$(review_base_rev "$BASE")
		break
	fi
done

# Verify BASE is resolvable — previously the 3 stacked `|| true` calls
# conflated "nothing touched" with "git diff failed on bad base", silently
# reporting no-op when actually every query errored.
if ! git rev-parse --verify "$BASE" >/dev/null 2>&1; then
	echo "test-touched: base ref '$BASE' does not exist — fix or pass --base <ref>" >&2
	exit 2
fi

# Touched files = committed diff (BASE...HEAD, three-dot = diff from
# merge-base so main advancing on its own doesn't pollute the touched
# set) + working tree + staged.
# Let each git invocation fail-silent individually (e.g. no staged diff on
# clean tree is NOT an error); the BASE check above is the hard gate.
TOUCHED_RAW=$(
	{
		git diff --name-only "${BASE}...HEAD" 2>/dev/null || true
		git diff --name-only 2>/dev/null || true
		git diff --cached --name-only 2>/dev/null || true
	} | sort -u | grep -v '^$' || true
)

if [ -z "$TOUCHED_RAW" ]; then
	echo "test-touched: nothing changed vs $BASE — no-op" >&2
	exit 0
fi

TOUCHED_SH=$(printf '%s\n' "$TOUCHED_RAW" | grep -E '\.sh$' || true)
TOUCHED_BATS=$(printf '%s\n' "$TOUCHED_RAW" | grep -E '\.bats$' || true)

# The suites whose first `# covers:` line names a touched script, or whose first
# `# audits:` line has a pattern that matches one. (#2572) `# audits:` lists the
# SUBJECTS of a repo-wide meta-lint: it must run again when one of them changes,
# but it proves nothing about what they do, so it earns no coverage anywhere.
#
# Every header is read once, before any script is looked at (#2720). Reading
# them again for each script took 90 seconds on a branch with 117 scripts.
MATCHED_BATS=""
if [ -n "$TOUCHED_SH" ]; then
	SUITES=()
	while IFS= read -r -d '' b; do
		# A suite that cannot be read would drop out without a word.
		if [ -r "$b" ]; then
			SUITES+=("$b")
		else
			echo "test-touched: WARNING: cannot read $b — it will not route" >&2
		fi
	done < <(find .claude/tests -name '*.bats' -print0 2>/dev/null)
	# One line for each header: its kind, the suite, what it names.
	HEADERS=""
	if [ "${#SUITES[@]}" -gt 0 ]; then
		HEADERS=$(LC_ALL=C awk '
			FNR == 1 { covers = audits = 0 }
			!covers && /^#[[:space:]]*covers:/ { covers = 1; kind = "covers" }
			!audits && /^#[[:space:]]*audits:/ { audits = 1; kind = "audits" }
			kind != "" {
				names = $0
				sub(/^#[[:space:]]*(covers|audits):[[:space:]]*/, "", names)
				print kind "\t" FILENAME "\t" names
				kind = ""
			}
		' "${SUITES[@]}")
	fi
	# No pathname expansion of the patterns: a script that was deleted is still
	# in the list, and the files on disk would not match it.
	set -f
	while IFS=$'\t' read -r kind b names; do
		while IFS= read -r sh; do
			matched=""
			for name in $names; do
				# `covers:` is an exact path for every reader of it.
				if [ "$kind" = covers ]; then
					[ "$sh" != "$name" ] || matched=1
				else
					# shellcheck disable=SC2254 # $name is a pattern on purpose
					case "$sh" in $name) matched=1 ;; esac
				fi
			done
			if [ -n "$matched" ]; then
				MATCHED_BATS="$MATCHED_BATS$b"$'\n'
				break
			fi
		done <<<"$TOUCHED_SH"
	done <<<"$HEADERS"
	set +f
fi

# Union matched + directly touched, unique. Filter to existing files only —
# `git diff` includes deleted .bats files (status=D), but bats can't run a
# nonexistent path. Without this filter, a PR that deletes an orphan test
# (e.g. for a removed hook) fails test-touched on the deleted file.
# Uses `awk` (rc=0 on no-match) instead of `grep -v` (rc=1 on no-match)
# so the empty-pipeline case under set -euo pipefail doesn't spuriously
# abort. Real upstream errors (sort failure, etc.) still propagate.
TEST_TARGETS=$(
	printf '%s\n%s\n' "$MATCHED_BATS" "$TOUCHED_BATS" |
		sort -u |
		awk 'NF' |
		while IFS= read -r p; do if [ -f "$p" ]; then printf '%s\n' "$p"; fi; done
)

# (#2572) --list: print the routing decision and stop. Without it the only
# way to observe which files a change routes to is to RUN them, which makes
# the `covers:`/`audits:` routing rules untestable — and untestable routing
# is how an audit silently drops out of change-triggered runs.
#
# Ahead of the no-coverage branch below on purpose: `--list` asks what this
# change routes to, and "nothing" is a valid answer that must still come back
# as an empty list on stdout rather than as an advisory on stderr.
if [ "$LIST_ONLY" = "1" ]; then
	if [ -n "$TEST_TARGETS" ]; then
		printf '%s\n' "$TEST_TARGETS"
	fi
	exit 0
fi

if [ -z "$TEST_TARGETS" ]; then
	echo "test-touched: $(printf '%s\n' "$TOUCHED_RAW" | wc -l | tr -d ' ') file(s) touched but none have .bats coverage — no-op" >&2
	echo "  (consider: scripts/test.sh --coverage)" >&2
	exit 0
fi

count=$(printf '%s\n' "$TEST_TARGETS" | wc -l | tr -d ' ')

echo "test-touched: running $count bats file(s) covering touched files (vs $BASE)" >&2
# Pass each target to scripts/test.sh. scripts/test.sh takes ONE path per
# invocation, so loop. Accumulate failures.
fails=0
while IFS= read -r target; do
	[ -z "$target" ] && continue
	echo "" >&2
	echo "--- bats: $target ---" >&2
	# What reads stdin there must not take the rest of this list.
	if ! scripts/test.sh ${PASS_ARGS[@]+"${PASS_ARGS[@]}"} "$target" </dev/null; then
		fails=$((fails + 1))
	fi
done <<<"$TEST_TARGETS"

if [ "$fails" -gt 0 ]; then
	echo "" >&2
	echo "test-touched: $fails target(s) FAILED" >&2
	exit 1
fi
echo "" >&2
echo "test-touched: all $count target(s) passed" >&2
exit 0
