#!/bin/bash
# bats-required: 0  # Self-referential: this IS the bats runner.
set -euo pipefail
# v4.19 (#517) + v4.23-H (#554): run bats test suite + emit per-file
# JSONL results to .claude/logs/bats-run.jsonl.
#
# Usage:
#   scripts/test.sh                         # run all tests, log results
#   scripts/test.sh <path>                  # run specific bats file or dir
#   scripts/test.sh --coverage              # summarize .sh vs .bats ratio
#   scripts/test.sh --no-log                # skip JSONL logging
#
# TEST_TIME_LIMIT: the seconds one test may take, 300 unless set.
#
# Log schema (one line per file, one run = N lines):
#   { ts, sha, file, file_hash, passed, failed, status, tested_files,
#     baseline, shell, shell_major }
#     status ∈ { "pass", "fail", "error" }
#     tested_files: [{path, hash}] of the scripts its `# covers:` line names
#
# _lib/test-pass.sh reads it: the commit gate and the push gate ask there
# whether a script has passed its tests at the content they look at.

REPO_ROOT=$(cd "$(dirname "$0")/.." && pwd)
# TEST_REPO_ROOT names another repository whose suites to run. A consumer's own
# scripts/test.sh can run this one that way instead of being a copy of it, and
# this script's own suite gives it fixture trees. Set but empty is refused: a
# $(...) of the caller has probably failed. The suites do not inherit it.
if [ "${TEST_REPO_ROOT+set}" = "set" ]; then
	if [ -z "$TEST_REPO_ROOT" ]; then
		echo "ERROR: TEST_REPO_ROOT is set but empty — refusing to silently fall back" >&2
		exit 2
	fi
	if [ ! -d "$TEST_REPO_ROOT" ]; then
		echo "ERROR: TEST_REPO_ROOT='$TEST_REPO_ROOT' is not a directory" >&2
		exit 2
	fi
	REPO_ROOT="$TEST_REPO_ROOT"
	unset TEST_REPO_ROOT
fi

if ! command -v bats >/dev/null 2>&1; then
	echo "ERROR: bats not installed. Install: brew install bats-core" >&2
	exit 2
fi

# --- harness trust (#2631 follow-up) -------------------------------------
#
# bats reports a failed test through an ERR trap. On bash 3.2 — the 2007
# build macOS ships at /bin/bash and can never update, because bash 4.0
# relicensed to GPLv3 — a failing `[[ ]]` fires NEITHER that trap NOR
# `set -e`, so the script simply continues and the test PASSES. Demonstrate
# it in one line:
#
#   /bin/bash -c 'set -eET; trap "echo TRAP" ERR; [[ a == b ]]; echo REACHED'
#   → REACHED        (with bash 5: TRAP, and the script stops)
#
# Consequence: every `[[ ]]` assertion that is not a test's LAST command is
# a silent no-op. Measured at 749 across 96 files when this was found — a
# green run under 3.2 proved only that the `[ ]` assertions held, which is
# not what "green" is read to mean.
#
# The fix was to make the SUITE portable rather than to constrain the
# environment: every assertion is now written in a form that fails on 3.2 as
# well as 4/5 (`[ ]`, `case`, `|| return 1`, `assert_*`), and
# pre-commit-hooks/bats-assertion-gate.sh keeps it that way. Refusing to run
# on 3.2 would only have moved the problem — GitHub's macOS runners ship 3.2,
# so a refusal there stops CI rather than testing anything.
#
# NEITHER shell's green run implies the other's. They check different things:
#
#   bash 3.2  proves no bash-4-only syntax; proves nothing about enforcement,
#             since the no-op assertion forms pass there
#   bash 5    proves every assertion can actually fail; proves nothing about
#             whether the suite even parses on 3.2 (`declare -A`, `${v^^}`)
#
# So run both. This started out claiming green on 3.2 implied green on 5 —
# backwards for enforcement — and the correction then over-swung to claiming
# the reverse, which is equally untrue. Two shells, two properties.
#
# `--shell` is what makes checking both possible: it builds a shim dir and
# VERIFIES the shell took effect, because `bats` re-execs
# `#!/usr/bin/env bash` helpers and a naive `<shell> <bats>` reaches only the
# front-end. A run that reported 3.2 and executed under 5 is exactly what
# phase-1 review caught here.

LOG_FILE="${BATS_LOG:-$REPO_ROOT/.claude/logs/bats-run.jsonl}"
mkdir -p "$(dirname "$LOG_FILE")"

DO_LOG=1
TARGET=""
MODE="run"
BASELINE=0
while [ "$#" -gt 0 ]; do
	case "$1" in
	--no-log)
		DO_LOG=0
		shift
		;;
	--shell)
		# (#2572) Run bats under a SPECIFIC bash. The suite is portable, so
		# the honest acceptance test is "same verdict on the oldest and the
		# newest shell we support" — and that is only checkable if the shell
		# is selectable. Read above by TEST_BASH, which this sets.
		if [ -z "${2:-}" ]; then
			echo "error: --shell requires a path to a bash binary" >&2
			exit 2
		fi
		TEST_BASH="$2"
		export TEST_BASH
		shift 2
		;;
	--coverage)
		MODE="coverage"
		shift
		;;
	--baseline)
		# v4.23-V (#591): mark this run as a weekly-cron baseline. Each
		# JSONL entry gets `baseline: true` so push-time gate's 7-day
		# staleness fallback can accept these as trusted recent state.
		BASELINE=1
		shift
		;;
	-h | --help)
		grep '^#' "$0" | sed 's/^# \?//'
		exit 0
		;;
	-*)
		echo "error: unknown flag '$1'" >&2
		exit 2
		;;
	*)
		[ -z "$TARGET" ] || {
			echo "error: only one target allowed" >&2
			exit 2
		}
		TARGET="$1"
		shift
		;;
	esac
done

# --- resolve and VERIFY the shell the tests will run under ----------------
#
# After the parse loop, so `--shell` is visible here — the gate that used to
# sit above it exited before its own advertised remedy could be parsed.
#
# `bats` re-execs several `#!/usr/bin/env bash` helpers, so invoking it as
# `<shell> <bats-path>` overrides only the front-end and the test bodies still
# get whatever `bash` PATH resolves to. The fix is a shim dir on PATH; the
# verification is what makes "this ran under 3.2" checkable rather than
# asserted. Phase-1 review caught a run that reported 3.2 and executed under 5.
#
# TEST_BASH is honoured from the environment as well as from `--shell`, so it
# is validated the same way either way: a non-bash there would otherwise sail
# through as a green run of zero tests.
SHELL_SHIM_DIR="" RUN_DIR="" BATS_GROUP="" WATCH_GROUP=""
_cleanup() {
	# `return 0` is load-bearing: an EXIT trap whose last command fails
	# REPLACES the script's exit status with that failure. Written as
	# `[ -n "$X" ] && rm -rf "$X"` it turned every clean run into exit 1 —
	# including `--coverage` and the refusals below, which then reported the
	# wrong code while printing the right message.
	local x
	for x in $WATCH_GROUP $BATS_GROUP; do
		kill -- "-$x" 2>/dev/null || true
	done
	for x in "$SHELL_SHIM_DIR" "$RUN_DIR"; do
		[ -z "$x" ] || rm -rf "$x"
	done
	return 0
}
trap _cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM HUP

if [ -n "${TEST_BASH:-}" ]; then
	if [ ! -x "$TEST_BASH" ]; then
		echo "ERROR: --shell/TEST_BASH '$TEST_BASH' is not executable" >&2
		exit 2
	fi
	_want_ver=$("$TEST_BASH" -c 'echo "${BASH_VERSION:-}"' 2>/dev/null || echo "")
	if [ -z "$_want_ver" ]; then
		echo "ERROR: --shell/TEST_BASH '$TEST_BASH' reports no \$BASH_VERSION." >&2
		echo "  It is not a bash, so it cannot run the suite. Refusing rather" >&2
		echo "  than logging a green run of zero tests." >&2
		exit 2
	fi
	# Absolute path before the symlink: the shim lives in a temp dir, so a
	# relative `--shell ./bash-3.2` would link to a path that does not exist
	# from there. The version check below would catch it, but as a confusing
	# "did not take effect" rather than the real cause.
	case "$TEST_BASH" in
	/*) ;;
	*) TEST_BASH=$(cd "$(dirname "$TEST_BASH")" && pwd)/$(basename "$TEST_BASH") || exit 2 ;;
	esac
	SHELL_SHIM_DIR=$(mktemp -d -t bats-shell.XXXXXX) || exit 2
	ln -s "$TEST_BASH" "$SHELL_SHIM_DIR/bash" || exit 2
	_got_ver=$(PATH="$SHELL_SHIM_DIR:$PATH" /usr/bin/env bash -c 'echo "${BASH_VERSION:-}"' 2>/dev/null || echo "")
	if [ "$_want_ver" != "$_got_ver" ]; then
		echo "ERROR: --shell '$TEST_BASH' ($_want_ver) did not take effect;" >&2
		echo "  \`env bash\` still resolves to '${_got_ver:-nothing}'." >&2
		exit 2
	fi
fi

cd "$REPO_ROOT" || exit 2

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
	! command -v bats_in_scope >/dev/null 2>&1 && . "$_scope_self/.claude/_lib/bats-scope.sh"

# --coverage: inventory mode, doesn't run tests.
if [ "$MODE" = "coverage" ]; then
	echo "=== bats coverage inventory ==="
	# v0.9.4 (#53): filter roots to those that exist first. `find` returns
	# rc=1 on any missing starting path; under `set -o pipefail` the
	# `find | wc -l` pipeline inherits that rc=1 and `set -e` aborts the
	# script. CR-CLI flagged this on #51 (plugin root ships no .claude/
	# scripts or .claude/hooks).
	# (#2642) Roots from _lib/bats-scope.sh. This denominator counted the
	# same consumer-only paths as the two gates, so --coverage reported a
	# percentage over 22% of the repo — printing exactly 60% (30 of the 50
	# files it could see) while the true figure across all 229 was 58.95%.
	# That near-coincidence is why the wrong denominator went unnoticed for
	# so long.
	#
	# (58.5% appeared here originally and does not reproduce. The PR flags
	# that figure as wrong elsewhere; this copy was missed, which is its
	# own small instance of the same thing.)
	if ! [ "$(type -t bats_scope_files 2>/dev/null)" = "function" ]; then
		# Refuse rather than invent a denominator. A coverage percentage
		# over an unknown scope is the defect this issue is about: the old
		# copy of the list here reported ~60% over 22% of the repo, and the
		# near-coincidence with the true 58.95% is why it went unnoticed.
		echo "test.sh: ERROR: _lib/bats-scope.sh did not load — refusing to print a coverage figure over an unknown denominator. Fix the plugin install." >&2
		exit 2
	fi
	# Tracked files, from git — not a filesystem walk. See bats_scope_files.
	_scope_files=$(bats_scope_files) || exit 2
	# A misconfigured scope is refused; a legitimately empty selection is
	# not. Those are different, and the first version of this guard
	# conflated them with a BROADER test than the gates use: it refused
	# whenever the selection was empty and ANY tracked .sh existed anywhere
	# in the repo.
	#
	# The backup reviewer found the false positive that produces: a
	# consumer with a real but currently-empty `scripts/`, plus a tracked
	# `vendor/thing.sh` outside every scope root. bats_scope_is_unusable
	# correctly calls that USABLE — a configured directory exists — so both
	# gates proceed, while --coverage hard-refused the same valid setup.
	# The coverage tool disagreeing with the gates it was modelled on is
	# the shape of defect this whole issue is about.
	#
	# Same criterion as the gates now: is any configured root real?
	if bats_scope_is_unusable 2>/dev/null; then
		echo "test.sh: ERROR: BATS_SCOPE_DIRS points at NO directory that exists here ('${BATS_SCOPE_DIRS-<unset>}') — check for a typo. Refusing to report coverage over a scope that cannot select anything." >&2
		exit 2
	fi
	if [ -n "$_scope_files" ]; then
		sh_count=$(printf '%s\n' "$_scope_files" | grep -c . || true)
	else
		sh_count=0
	fi
	case "$sh_count" in '' | *[!0-9]*)
		# Refuse, do not coerce. A corrupted count silently becoming 0
		# reports "zero files in scope", which reads as a clean inventory
		# of an empty repo rather than as a failure to count.
		echo "test.sh: ERROR: could not count in-scope files (got '$sh_count') — refusing to report coverage over it" >&2
		exit 2
		;;
	esac
	if [ -d .claude/tests ]; then
		bats_count=$(find .claude/tests -name "*.bats" | wc -l | tr -d ' ')
		# Scan bats files for explicit "# covers: <path>" declarations (SSOT).
		# Trailing `|| true` is belt-and-suspenders. The CURRENT pipeline
		# is already safe because `find ... -exec grep ... \;` (note: `\;`
		# semicolon form, one grep invocation per file) does NOT propagate
		# per-invocation rc to find's exit. Verified on BSD/macOS + GNU
		# findutils: `find . -exec false {} \;` returns rc=0. The guard
		# remains in case a future refactor swaps to `find -exec ... +`
		# (aggregated grep) or `find | xargs grep` / `find | grep`, where
		# grep's rc=1 on no-match WOULD propagate under set -o pipefail.
		# -m1: FIRST covers: line per file, matching every other consumer
		# (test-touched.sh routing, bats-gate.sh, the mirror-drift gate — all
		# `grep -m1`). Without it a second covers: line earned coverage credit
		# here while being silently ignored everywhere else, so a path could
		# read as covered and still not route or satisfy the commit gate.
		# `-exec ... \;` already runs one grep per file, so -m1 is per-file.
		COVERED_PATHS=$(find .claude/tests -name "*.bats" -exec grep -m1 -hE '^#[[:space:]]*covers:' {} \; | sed -E 's/^#[[:space:]]*covers:[[:space:]]*//' | tr ' ' '\n' | sort -u || true)
	else
		bats_count=0
		COVERED_PATHS=""
	fi
	echo "Shell scripts in scope: $sh_count"
	echo "Bats test files:        $bats_count"
	echo ""
	covered=0
	uncovered=0
	# Same tracked list the denominator used — one source, so numerator and
	# denominator cannot disagree about what is in scope.
	if [ -n "$_scope_files" ]; then
		while IFS= read -r sh; do
			[ -z "$sh" ] && continue
			# Normalize to relative path matching covers: declarations
			if grep -qxF "$sh" <<<"$COVERED_PATHS"; then
				covered=$((covered + 1))
			else
				uncovered=$((uncovered + 1))
			fi
		done < <(printf '%s\n' "$_scope_files")
	fi
	echo "Covered (referenced in some .bats): $covered"
	echo "Uncovered:                           $uncovered"
	if [ "$sh_count" -eq 0 ]; then
		echo "Coverage: N/A (no .sh files found)"
	else
		pct=$((covered * 100 / sh_count))
		echo "Coverage: ${pct}%"
	fi
	exit 0
fi

# Figure out which files to run.
TARGET_PATH="${TARGET:-.claude/tests/}"
if [ ! -e "$TARGET_PATH" ]; then
	echo "error: target '$TARGET_PATH' does not exist" >&2
	exit 2
fi

SHA=$(git rev-parse HEAD 2>/dev/null || echo "no-head")
TS=$(date -u +%Y-%m-%dT%H:%M:%SZ)

# v4.23-H: per-file logging. We run bats once per file (not one big sweep)
# so each file's pass/fail is recorded distinctly. Slower for huge suites
# but this repo's suite is small enough that the overhead is negligible
# and per-file granularity is what v4.23-I blocking-enforcement needs.
#
# v4.23-H.2 (#v4.23-H.2): also record tested_files with content hashes.
# Lets the future enforcement gate (v4.23-I/J/K) skip re-runs when a
# touched .sh has the SAME content hash as a prior pass-logged run — so
# editing file A doesn't invalidate file B's prior test state. Source:
# `# covers: <path1> <path2>` header in the .bats file (explicit-only —
# basename-grep fallback was dropped to avoid false positives; see
# _tested_files_json comment).
# Hashing uses sha256sum (linux) / shasum -a 256 (macos).

_sha256() {
	local file=$1
	# v4.30.B #802: prefer semantic hash (shfmt -mn normalized) so the
	# read side (bats-gate) and write side (this) agree on what counts
	# as "same content". Falls back to byte-exact when shfmt is missing
	# or the file isn't recognized as shell.
	# CR PR #803 r2 MAJOR: use script-level $REPO_ROOT (BASH_SOURCE-
	# derived at line 21) instead of re-deriving via git rev-parse;
	# that handles installer/non-repo contexts correctly.
	local repo_root="$REPO_ROOT"
	# Probe consumer layout first (.claude/_lib/) then plugin layout (_lib/).
	# Consumers install the helper under .claude/_lib via bootstrap-repo.sh;
	# the plugin's own repo keeps it at top-level _lib/. Without this fallback
	# the plugin can't dogfood semantic-hash on its own files — scripts/test.sh
	# silently writes byte-hash entries that bats-gate (semantic-hash reader)
	# can't match.
	local sem_lib=""
	if [ -r "$repo_root/.claude/_lib/semantic-hash.sh" ]; then
		sem_lib="$repo_root/.claude/_lib/semantic-hash.sh"
	elif [ -r "$repo_root/_lib/semantic-hash.sh" ]; then
		sem_lib="$repo_root/_lib/semantic-hash.sh"
	fi
	if [ -n "$sem_lib" ]; then
		# shellcheck disable=SC1090  # path resolved at runtime per repo layout
		. "$sem_lib"
		# CR PR #803 r2 MAJOR: capture rc per AGENTS.md rule. Bare
		# `h=$(...)` under set -e exits before the byte-exact fallback
		# below can run.
		local h="" sem_rc=0
		h=$(compute_semantic_hash "$file" 2>/dev/null) || sem_rc=$?
		[ "$sem_rc" -eq 0 ] || h=""
		if [ -n "$h" ]; then
			printf '%s' "$h"
			return 0
		fi
	fi
	if command -v sha256sum >/dev/null 2>&1; then
		sha256sum "$file" 2>/dev/null | awk '{print $1}'
	elif command -v shasum >/dev/null 2>&1; then
		shasum -a 256 "$file" 2>/dev/null | awk '{print $1}'
	else
		if [ -z "${SHA256_WARNED:-}" ]; then
			echo "WARNING: no sha256 tool found (sha256sum or shasum) — content hashing disabled" >&2
			export SHA256_WARNED=1
		fi
		echo ""
	fi
}

# Parse `# covers:` header directive from a bats file. Returns space-
# separated paths on stdout. Empty if none declared.
_covers_from_header() {
	local bats=$1
	grep -m1 -E '^#[[:space:]]*covers:' "$bats" 2>/dev/null |
		sed -E 's/^#[[:space:]]*covers:[[:space:]]*//'
}

# Build tested_files JSON array for a bats file. Each entry: {path, hash}.
# If the file under `path` doesn't exist or can't be hashed, the entry is
# skipped — don't fail the log write, but record the fact via empty array
# if no files hashable.
_tested_files_json() {
	local bats=$1
	local covers
	covers=$(_covers_from_header "$bats")
	# If no header, we don't infer — explicit-only avoids false positives
	# where a bats file happens to mention a .sh filename in a test string.
	if [ -z "$covers" ]; then
		echo "[]"
		return
	fi
	local entries="[]"
	# Split `covers` on whitespace into an array — safe even if a path
	# contained spaces (paths in this repo don't, but `for x in $var`
	# relies on default IFS which is brittle to shell-level setup).
	local -a paths
	# shellcheck disable=SC2206
	paths=($covers)
	for path in "${paths[@]}"; do
		# Resolve relative paths against REPO_ROOT.
		local abs="$REPO_ROOT/$path"
		[ -f "$abs" ] || continue
		local hash
		hash=$(_sha256 "$abs")
		[ -n "$hash" ] || continue
		entries=$(printf '%s' "$entries" |
			jq --arg p "$path" --arg h "$hash" '. + [{path: $p, hash: $h}]')
	done
	printf '%s\n' "$entries"
}

# (#2645 item 4) The bash this run's tests ran under, recorded on every row
# (shell, shell_major): bats runs under PATH's `bash`, which --shell has
# pointed at TEST_BASH. The weekly baseline runs twice, under 3.2 and under a
# modern bash, and _lib/test-pass.sh counts it only when both passed.
RUN_SHELL=$(/usr/bin/env bash -c 'echo "${BASH_VERSION:-}"' 2>/dev/null || echo "")
if [ -n "$SHELL_SHIM_DIR" ]; then
	RUN_SHELL=$(PATH="$SHELL_SHIM_DIR:$PATH" /usr/bin/env bash -c 'echo "${BASH_VERSION:-}"' 2>/dev/null || echo "")
fi
RUN_SHELL_MAJOR=${RUN_SHELL%%.*}
case "$RUN_SHELL_MAJOR" in
"" | *[!0-9]*) RUN_SHELL_MAJOR=null ;;
esac

log_one() {
	local file=$1 rc=$2 passed=$3 failed=$4 status
	if [ "$rc" -eq 0 ] && [ "$passed" -gt 0 ]; then
		status="pass"
	elif [ "$rc" -eq 0 ]; then
		# rc=0 with nothing executed. Every consumer of this log — bats-gate
		# and the pre-push pipeline gate among them — reads `pass` as
		# "this file's tests ran and held". A run that executed zero tests
		# proves nothing, so it must never be able to say `pass`. This is the
		# shape a non-bash TEST_BASH produced before the gate above rejected
		# it (`✓ file (0 passed)`, exit 0, logged pass); belt and braces.
		status="error"
	elif [ "$rc" -eq 1 ]; then
		status="fail"
	else
		status="error"
	fi
	if [ "$DO_LOG" = "1" ]; then
		local tested_files file_hash name
		tested_files=$(_tested_files_json "$file")
		# (#2720) A pass says nothing of the suite once that has changed. The
		# gates look for it under the name that git has for it.
		file_hash=$(_sha256 "$file")
		name=$(git -c core.quotePath=false ls-files --full-name -- "$file" 2>/dev/null) || name=""
		jq -nc --arg ts "$TS" --arg sha "$SHA" --arg file "${name:-$file}" --arg file_hash "$file_hash" \
			--argjson passed "$passed" --argjson failed "$failed" \
			--arg status "$status" --argjson tested_files "$tested_files" \
			--argjson baseline "$BASELINE" \
			--arg shell "$RUN_SHELL" --argjson shell_major "$RUN_SHELL_MAJOR" \
			'{ts: $ts, sha: $sha, file: $file, file_hash: (if $file_hash == "" then null else $file_hash end), passed: $passed, failed: $failed, status: $status, tested_files: $tested_files, baseline: ($baseline == 1), shell: (if $shell == "" then null else $shell end), shell_major: $shell_major}' \
			>>"$LOG_FILE"
	fi
}

if [ -f "$TARGET_PATH" ]; then
	FILES=("$TARGET_PATH")
else
	# Bash 3.2 (macOS default) has no `mapfile` — use a read-loop.
	# Observed 2026-04-22 during v4.23-L.2 dogfood: mapfile silently
	# broke test.sh on stock macOS. Replaced with portable form.
	FILES=()
	while IFS= read -r f; do FILES+=("$f"); done < <(find "$TARGET_PATH" -name "*.bats" 2>/dev/null | sort)
fi

[ "${#FILES[@]}" -gt 0 ] || {
	echo "error: no .bats files found under $TARGET_PATH" >&2
	exit 2
}

TOTAL_PASS=0
TOTAL_FAIL=0
TOTAL_FILES=0
FAIL_FILES=0

# (#2720) A test that hangs fails, and the run goes on. A test prints its result
# when it ends, so a suite that prints nothing for TEST_TIME_LIMIT seconds hangs.
# A second process watches for that. It ends the running test, and bats goes on
# with the next one. If that does not help, or no test is running, it ends the
# whole suite: a setup_file hangs, or bats waits for a process that a test left
# behind with its output open.
#
# bats has BATS_TEST_TIMEOUT for the first of these. In 1.14, a test that is
# over at once can make it miss the end of its own countdown, and then the suite
# lasts for the whole limit.
TEST_TIME_LIMIT=${TEST_TIME_LIMIT:-300}
case "$TEST_TIME_LIMIT" in
0* | *[!0-9]*)
	echo "error: TEST_TIME_LIMIT is a number of seconds, not '$TEST_TIME_LIMIT'" >&2
	exit 2
	;;
esac
RUN_DIR=$(mktemp -d "${TMPDIR:-/tmp}/test-run.XXXXXX") || exit 2

# The running test of bats' process group: its process, and all below it.
running_test() {
	ps -axo pid=,ppid=,pgid=,command= | LC_ALL=C awk -v group="$BATS_GROUP" '
		{ parent[$1] = $2 }
		$3 == group && /bats-exec-test/ { test[$1] = 1 }
		END {
			for (p in parent) {
				top = ""
				for (q = p; q in parent && q > 1; q = parent[q]) if (q in test) top = q
				# Its parent runs the suite. A test that is over has none.
				if (top != "" && parent[top] > 1) print p
			}
		}'
}

watch_bats() {
	local size last=-1 silent=0 tried=0 running
	while sleep 1; do
		# Killed, this script cannot end its tests itself.
		kill -0 "$$" 2>/dev/null || break
		size=$(wc -c <"$RUN_DIR/out")
		if [ "$size" -ne "$last" ]; then
			last=$size silent=0 tried=0
			continue
		fi
		silent=$((silent + 1))
		[ "$silent" -ge "$TEST_TIME_LIMIT" ] || continue
		running=""
		[ "$tried" -eq 1 ] || running=$(running_test)
		if [ -z "$running" ]; then
			: >"$RUN_DIR/ended"
			break
		fi
		echo "# the next test was ended after ${TEST_TIME_LIMIT}s" >>"$RUN_DIR/out"
		last=$(wc -c <"$RUN_DIR/out") silent=0 tried=1
		# shellcheck disable=SC2086 # one number per process
		kill $running || true
	done
	kill -- "-$BATS_GROUP" || true
	sleep 2
	kill -KILL -- "-$BATS_GROUP"
}

# Runs bats on the file $1, with its output in $RUN_DIR/out.
run_bats() {
	local rc=0
	rm -f "$RUN_DIR/ended"
	: >"$RUN_DIR/out"
	set -m
	# (#2572) --shell/TEST_BASH: run bats UNDER a chosen bash, via the shim
	# dir built and VERIFIED above. PATH — not `<shell> <bats-path>` — is what
	# reaches the test bodies: bats re-execs `bats-exec-test` and friends,
	# each `#!/usr/bin/env bash`, so only PATH decides what interprets an
	# assertion.
	PATH="${SHELL_SHIM_DIR:+$SHELL_SHIM_DIR:}$PATH" bats --tap "$1" >>"$RUN_DIR/out" 2>&1 </dev/null &
	BATS_GROUP=$!
	# 3 and 4: bats' own, in the tests of this script. It waits for them.
	watch_bats </dev/null >/dev/null 2>&1 3>&- 4>&- &
	WATCH_GROUP=$!
	set +m
	{
		wait "$BATS_GROUP" || rc=$?
		if [ -e "$RUN_DIR/ended" ]; then
			rc=124
		else
			kill -- "-$WATCH_GROUP"
		fi
		wait "$WATCH_GROUP"
	} 2>/dev/null
	BATS_GROUP="" WATCH_GROUP=""
	return "$rc"
}

for f in "${FILES[@]}"; do
	TOTAL_FILES=$((TOTAL_FILES + 1))
	rc=0
	run_bats "$f" || rc=$?
	out=$(cat "$RUN_DIR/out")
	if [ -e "$RUN_DIR/ended" ]; then
		out="# the suite was ended after ${TEST_TIME_LIMIT}s without output: its setup_file hangs, or a process that a test started is still running
$out"
	fi
	passed=$(printf '%s\n' "$out" | grep -cE '^ok ' || true)
	failed=$(printf '%s\n' "$out" | grep -cE '^not ok ' || true)
	TOTAL_PASS=$((TOTAL_PASS + passed))
	TOTAL_FAIL=$((TOTAL_FAIL + failed))
	# rc=0 with nothing executed is a failure, not a pass. Reassigning rc here
	# keeps ONE verdict feeding the console line, the exit code and the JSONL
	# entry, so they cannot disagree. (No suite in .claude/tests has zero
	# @test, so this only ever fires on a broken harness.)
	# Newer bats exits 1 by itself for a file with no tests; the note is
	# added either way, so the reason reaches the operator.
	if [ "$passed" -eq 0 ] && [ "$failed" -eq 0 ]; then
		[ "$rc" -ne 0 ] || rc=66
		out="${out}
# no tests executed — refusing to report this file as passing"
	fi
	if [ "$rc" -ne 0 ]; then
		FAIL_FILES=$((FAIL_FILES + 1))
	fi
	log_one "$f" "$rc" "$passed" "$failed"
	if [ "$rc" -eq 0 ]; then
		echo "✓ $f ($passed passed)"
	else
		echo "✗ $f ($failed failed, rc=$rc)"
		# v4.28-W3-C: include TAP `# ` diagnostic lines alongside `not ok`
		# so test-side `printf "..." >&2` debug output reaches the operator.
		# Without this, the TAP comments are captured into $out but never
		# printed, leaving failures opaque ("not ok 4 — and that's it").
		# v0.9.4 (#53): || true on the grep pipeline. grep returns rc=1
		# when no lines match; under set -euo pipefail that aborts the
		# whole script, truncating the summary. CR-CLI flagged this on #51.
		printf '%s\n' "$out" | grep -E '^(not ok |# )' | head -30 | sed 's/^/    /' || true
		# Record full failure block for the bottom-of-run summary so a
		# single `tail -N` captures everything.
		FAIL_DETAILS="${FAIL_DETAILS:-}✗ $f ($failed failed, rc=$rc)
$(printf '%s\n' "$out" | grep -E '^(not ok |# )' | head -30 | sed 's/^/    /' || true)

"
	fi
done

echo ""
echo "=== Summary ==="
echo "Files:  $TOTAL_FILES total, $FAIL_FILES with failures"
echo "Tests:  $TOTAL_PASS passed, $TOTAL_FAIL failed"
if [ "$DO_LOG" = "1" ]; then
	echo "Log:    $LOG_FILE (+$TOTAL_FILES entries)"
fi

# v4.28-W3-C: bottom-of-run failure summary — duplicates per-file
# output but groups all failures at the end so `tail -50` captures
# the complete picture in one invocation.
if [ "$FAIL_FILES" -gt 0 ]; then
	echo ""
	echo "=== FAILURE DETAILS (recap) ==="
	printf '%s' "${FAIL_DETAILS:-}"
fi

[ "$FAIL_FILES" -eq 0 ] || exit 1
