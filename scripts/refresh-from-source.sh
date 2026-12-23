#!/bin/bash
set -euo pipefail
# v0.21.0 (#151) — producer→consumer cascade primitive.
#
# Copies plugin SSOT files (every path in .claude/.source-hashes.json)
# into a consumer directory, honoring the consumer's local-overrides.yml
# skip-list. Atomic per-file. Re-runnable. Writes an audit log.
#
# Usage:
#   scripts/refresh-from-source.sh --consumer <name>          # by consumers.yml name
#   scripts/refresh-from-source.sh --consumer-path <path>     # by absolute path
#   scripts/refresh-from-source.sh --all-consumers            # iterate consumers.yml
#   scripts/refresh-from-source.sh --dry-run                  # show what would change
#   scripts/refresh-from-source.sh --files file1,file2        # subset
#
# Plugin pin (#2664): when the consumer's .pre-commit-config.yaml pins this
# plugin (a `repo:` naming the repository plugin.json records, in any URL
# form — https, `.git`, SSH — with its own `rev:` line), a full real run moves
# that rev to v<plugin.json version> together with the files. Left behind,
# pre-commit kept running the old hook code and ship-pr-cycle looked for a
# driver at the old pin. The entry is found by _lib/resolve-plugin-pin.sh's
# plugin_pin_locate, the reader every pin check shares. --files (a
# deliberate subset) leaves the pin and says so; --dry-run reports it.
#
# Hooks that are gone (#2719): pre-commit runs no hook at all while a config
# lists one its pinned repository lacks. So the ids that .pre-commit-hooks.yaml
# does not have leave the plugin's entry together with the old pin, and no
# later refresh puts one back.
#
# Exit codes:
#   0 — refresh succeeded (or dry-run completed)
#   2 — precondition error (missing yq/jq, consumer not found, bad args,
#       parse failure on consumers.yml / local-overrides.yml /
#       .source-hashes.json / .pre-commit-config.yaml, or a plugin pin
#       whose `rev:` line cannot be located or safely rewritten, or a hook
#       that is gone and cannot be taken out — refused BEFORE copying)
#   3 — partial failure (some file copies failed mid-cascade — audit log
#       lists which — or the pin rewrite failed after the copy; consumer
#       left in inconsistent state, manual recovery required). Takes
#       precedence over 4: an inconsistent filesystem is reported even when
#       a covering test also drifted.
#   4 — mirror-test drift gate blocked (#2525): a refreshed mirror hook's
#       consumer bats still assert the OLD contract. Refresh those tests in
#       this cascade PR, or override with REFRESH_DRIFT_GATE_SKIP=1.
#
# Deferred behaviors (gated on other unshipped subs):
#   - settings.json re-render via templates/settings.json.tpl — Sub 12
#   - Post-cascade hash-drift.sh --verify validation — Sub 10
#   Both are TODO no-ops here; the cascade copy logic stands alone.

CONSUMER=""
CONSUMER_PATH=""
ALL_CONSUMERS=0
DRY_RUN=0
FILES_FILTER=""

while [ $# -gt 0 ]; do
	case "$1" in
	--consumer)
		[ $# -lt 2 ] && {
			echo "refresh-from-source: --consumer requires a name" >&2
			exit 2
		}
		CONSUMER=$2
		shift 2
		;;
	--consumer-path)
		[ $# -lt 2 ] && {
			echo "refresh-from-source: --consumer-path requires a path" >&2
			exit 2
		}
		CONSUMER_PATH=$2
		shift 2
		;;
	--all-consumers)
		ALL_CONSUMERS=1
		shift
		;;
	--dry-run)
		DRY_RUN=1
		shift
		;;
	--files)
		[ $# -lt 2 ] && {
			echo "refresh-from-source: --files requires a comma-separated list" >&2
			exit 2
		}
		FILES_FILTER=$2
		shift 2
		;;
	-h | --help)
		# Emit the leading comment header as usage text. Same pattern as
		# scripts/list-consumers.sh --help.
		awk '
			NR == 1 { next }
			/^set / { next }
			/^# (event|auto-register):/ { next }
			/^#/ { in_header = 1; sub(/^# ?/, ""); print; next }
			NF == 0 && in_header { print; next }
			in_header { exit }
		' "$0"
		exit 0
		;;
	*)
		echo "refresh-from-source: unknown arg: $1" >&2
		exit 2
		;;
	esac
done

# Mutual-exclusion validation: exactly ONE of --consumer / --consumer-path
# / --all-consumers must be set.
N_TARGETS=0
[ -n "$CONSUMER" ] && N_TARGETS=$((N_TARGETS + 1))
[ -n "$CONSUMER_PATH" ] && N_TARGETS=$((N_TARGETS + 1))
[ "$ALL_CONSUMERS" -eq 1 ] && N_TARGETS=$((N_TARGETS + 1))
if [ "$N_TARGETS" -eq 0 ]; then
	echo "refresh-from-source: must specify ONE of --consumer / --consumer-path / --all-consumers" >&2
	exit 2
fi
if [ "$N_TARGETS" -gt 1 ]; then
	echo "refresh-from-source: --consumer / --consumer-path / --all-consumers are mutually exclusive" >&2
	exit 2
fi

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
PLUGIN_ROOT=$(cd "$SCRIPT_DIR/.." && pwd)
REGISTRY="$PLUGIN_ROOT/.github/consumers.yml"
HASHES="$PLUGIN_ROOT/.claude/.source-hashes.json"

[ -f "$REGISTRY" ] || {
	echo "refresh-from-source: $REGISTRY missing (Sub 3 must ship)" >&2
	exit 2
}
[ -f "$HASHES" ] || {
	echo "refresh-from-source: $HASHES missing (Sub 2 must ship)" >&2
	exit 2
}

for cmd in yq jq shasum; do
	command -v "$cmd" >/dev/null 2>&1 || {
		echo "refresh-from-source: $cmd required" >&2
		exit 2
	}
done

# (#2664) The plugin-pin reader every pin check shares; it reads this
# plugin's repository from plugin.json (resolve-plugin-identity.sh).
PIN_LIB="$PLUGIN_ROOT/_lib/resolve-plugin-pin.sh"
[ -r "$PIN_LIB" ] || {
	echo "refresh-from-source: $PIN_LIB missing — this plugin checkout is incomplete" >&2
	exit 2
}
# shellcheck source=../_lib/resolve-plugin-pin.sh
. "$PIN_LIB"

# r3 silent-failure-hunter MEDIUM: initialize _in_flight_new BEFORE
# mktemp + trap registration. If mktemp fails (exit 2 below), the EXIT
# trap fires; under bash 3.2 + set -u, ${#_in_flight_new[@]} would
# crash if the array were unbound. Declared first → safe.
_in_flight_new=()
yq_err=""

# r2 code-reviewer + silent-failure-hunter HIGH: promote .new tracking
# to script scope so the trap can actually clean up. Prior r1 declared
# this array `local` inside _refresh_one_consumer with _cleanup_new
# unwired — dead code on SIGINT mid-cascade.
# shellcheck disable=SC2329,SC2317
_cleanup() {
	[ -n "$yq_err" ] && rm -f "$yq_err"
	# Iterate via index — `"${_in_flight_new[@]:-}"` with `set -e` causes
	# the empty-default empty-string iteration to fire `[ -n "" ]` which
	# returns rc=1 and aborts the trap. Indexed iteration sidesteps that.
	local i n f
	n=${#_in_flight_new[@]}
	for ((i = 0; i < n; i++)); do
		f=${_in_flight_new[$i]}
		if [ -n "$f" ] && [ -f "$f" ]; then
			rm -f "$f"
		fi
	done
}
trap _cleanup EXIT INT TERM HUP

yq_err=$(mktemp -t rfs-yq.XXXXXX) || {
	echo "refresh-from-source: mktemp failed" >&2
	exit 2
}

_resolve_consumer_path() {
	# Resolve --consumer <name> against consumers.yml; expand ~/.
	local name=$1
	local consumers_json
	if ! consumers_json=$(yq -o=json '.consumers' "$REGISTRY" 2>"$yq_err"); then
		echo "refresh-from-source: yq failed parsing $REGISTRY:" >&2
		cat "$yq_err" >&2
		exit 2
	fi
	local found match_count
	if ! found=$(jq -r --arg n "$name" '.[] | select(.name == $n) | .local_path' <<<"$consumers_json" 2>"$yq_err"); then
		echo "refresh-from-source: jq failed querying consumers.yml:" >&2
		cat "$yq_err" >&2
		exit 2
	fi
	if [ -z "$found" ] || [ "$found" = "null" ]; then
		echo "refresh-from-source: consumer '$name' not found in $REGISTRY" >&2
		exit 2
	fi
	# r1 silent-failure-hunter MEDIUM: defend against duplicate-name
	# scenarios. consumers-schema-check already blocks duplicates, but
	# this gate doesn't run on remote/fetched consumers.yml.
	match_count=$(echo "$found" | wc -l | tr -d ' ')
	if [ "$match_count" -gt 1 ]; then
		echo "refresh-from-source: consumer '$name' has $match_count entries in $REGISTRY — refusing to guess" >&2
		exit 2
	fi
	# Expand leading ~. shellcheck flags SC2088 (tilde doesn't expand
	# in quotes) but the intent here is to match a LITERAL '~/' prefix
	# in YAML-loaded text, then strip it manually. Disable applies to
	# the whole function.
	# shellcheck disable=SC2088
	case "$found" in
	"~/"*) found="$HOME/${found#"~/"}" ;;
	"~") found="$HOME" ;;
	esac
	printf '%s' "$found"
}

_list_all_consumer_paths() {
	# Emit one consumer-path per line (expanded). r1 code-reviewer +
	# silent-failure-hunter dup: capture jq output explicitly before
	# iterating, so a jq pipeline failure surfaces (not gets swallowed
	# by while-read's rc).
	local consumers_json paths
	if ! consumers_json=$(yq -o=json '.consumers' "$REGISTRY" 2>"$yq_err"); then
		echo "refresh-from-source: yq failed parsing $REGISTRY:" >&2
		cat "$yq_err" >&2
		exit 2
	fi
	if ! paths=$(jq -r '.[].local_path' <<<"$consumers_json" 2>"$yq_err"); then
		echo "refresh-from-source: jq failed enumerating consumers.yml:" >&2
		cat "$yq_err" >&2
		exit 2
	fi
	[ -n "$paths" ] || {
		echo "refresh-from-source: $REGISTRY .consumers is empty" >&2
		exit 2
	}
	# shellcheck disable=SC2088
	while IFS= read -r p; do
		case "$p" in
		"~/"*) p="$HOME/${p#"~/"}" ;;
		"~") p="$HOME" ;;
		esac
		printf '%s\n' "$p"
	done <<<"$paths"
}

_load_overrides_paths() {
	# Read consumer's .claude/local-overrides.yml; emit one skip-path per
	# line. Empty if the file doesn't exist.
	local cpath=$1
	local ov="$cpath/.claude/local-overrides.yml"
	[ -f "$ov" ] || return 0
	if ! yq -r '.overrides // [] | .[].path' "$ov" 2>"$yq_err"; then
		echo "refresh-from-source: yq failed parsing $ov:" >&2
		cat "$yq_err" >&2
		exit 2
	fi
}

# (#2719) The hook ids config $1 lists for this plugin that this release does
# not have, one on each line. rc 1, with the reason, when it cannot tell.
_ids_gone() {
	local cfg=$1 own="$PLUGIN_ROOT/.pre-commit-hooks.yaml" offered entries repos repo i=0
	if ! offered=$(yq -o=json -I=0 '[.[].id]' "$own" 2>"$yq_err") ||
		! entries=$(yq -o=json -I=0 '.repos // []' "$cfg" 2>"$yq_err") ||
		! repos=$(jq -r '.[] | .repo // ""' <<<"$entries" 2>"$yq_err"); then
		echo "refresh-from-source: cannot compare the hooks $cfg lists with the ones in $own: $(cat "$yq_err")" >&2
		return 1
	fi
	if [ "$offered" = "[]" ]; then
		echo "refresh-from-source: cannot compare the hooks $cfg lists with the ones in $own: it is empty" >&2
		return 1
	fi
	while IFS= read -r repo; do
		if plugin_pin_names "$repo"; then
			jq -r --argjson i "$i" --argjson offered "$offered" \
				'(.[$i].hooks // [])[] | .id // empty | select(. as $id | $offered | index($id) | not)' <<<"$entries"
			return
		fi
		i=$((i + 1))
	done <<<"$repos"
}

# (#2664) Write config $1 to file $5 with the value on line $2 — the plugin's
# rev: line, read as $3 — changed to $4, keeping its indentation, quotes and
# trailing comment, and without that entry's hooks whose ids are in $6, one on
# each line (#2719). Then check the result two ways: plugin_pin_locate must
# read $4 on that same line, and the YAML parser must see exactly these changes
# and no other, in an entry whose repo: plugin_pin_names accepts. Both edits go
# by line, so a layout they could misread (a tagged value, a `rev:` inside a
# block scalar, hooks in a flow list) fails the parser's half and is refused,
# never misedited. So is an entry with no hook left: it reads as null. (No YAML
# line numbers: yq counts them from the end of a leading comment.) rc 1 on any
# failure.
_pin_rewrite_to() {
	local cfg=$1 ln=$2 old=$3 rev=$4 out=$5 gone=${6:-} got before after repo
	# A hook is its `- id:` line and the lines further in than its dash.
	sed -E "${ln}s/^([[:space:]]*rev:[[:space:]]*[\"']?)[^\"'[:space:]#]+/\\1${rev}/" "$cfg" |
		GONE=$gone LC_ALL=C awk -v ln="$ln" '
			BEGIN {
				n = split(ENVIRON["GONE"], ids, "\n")
				for (i = 1; i <= n; i++) gone[ids[i]] = 1
			}
			{ indent = match($0, /[^ ]/) - 1 }
			NR == ln { key = indent }
			NR <= ln || past || indent < 0 { print; next }
			dropped && indent > dash { next }
			/^ *#/ { print; next }
			{ dropped = 0; past = indent < key }
			!past && match($0, /^ *- +id:[ \t]*/) {
				id = substr($0, RLENGTH + 1)
				sub(/[ \t]+#.*$/, "", id)
				sub(/[ \t]+$/, "", id)
				gsub(/^["\047]|["\047]$/, "", id)
				if (id in gone) { dash = indent; dropped = 1; next }
			}
			{ print }
		' >"$out" || return 1
	got=$(plugin_pin_locate "$out" 2>/dev/null) || return 1
	[ "$got" = "$ln"$'\t'"$rev" ] || return 1
	before=$(yq -o=json -I=0 '.' "$cfg" 2>/dev/null) || return 1
	after=$(yq -o=json -I=0 '.' "$out" 2>/dev/null) || return 1
	repo=$(jq -nr --argjson b "$before" --argjson a "$after" --arg o "$old" --arg n "$rev" --arg gone "$gone" '
		($gone | split("\n")) as $ids
		| [range($b.repos | length) | select($b.repos[.] != $a.repos[.])][0] as $i
		| if $i != null and ($b.repos[$i].rev | tostring) == $o and
			$a == ($b | .repos[$i].rev = $n |
				if $gone == "" then . else .repos[$i].hooks |= map(select(.id as $id | $ids | index($id) | not)) end)
		then $b.repos[$i].repo else empty end' 2>/dev/null) || return 1
	[ -n "$repo" ] && plugin_pin_names "$repo"
}

# Rewrite the plugin pin of config $1 (rev: on line $2, now $3) to rev $4 as
# _pin_rewrite_to checks it, without the hooks in $5, swapped in atomically; on
# any failure the config is untouched and rc is 1.
_plugin_pin_write() {
	local cfg=$1 tmp
	tmp=$(mktemp "$cfg.rfs.XXXXXX") || return 1
	_in_flight_new+=("$tmp")
	# cp -p first so the file swapped in keeps the config's permissions.
	if ! cp -p "$cfg" "$tmp" || ! _pin_rewrite_to "$cfg" "$2" "$3" "$4" "$tmp" "$5" || ! mv "$tmp" "$cfg"; then
		rm -f "$tmp"
		return 1
	fi
}

# (#2664) Managed mirror shell files (args, consumer-relative) that still
# differ from the consumer's HEAD: replaced by this run, or by an earlier run
# whose change is not committed yet. The BLOCKED message below tells the
# operator to fix the tests and re-run; that re-run replaces nothing, so a gate
# fed only this run's replacements verified nothing and exited 0 over the same
# red suite. Prints nothing when $1 is not the top of a git work tree or has no
# commit yet — then nothing is "uncommitted since HEAD". Once it has both, a
# list git cannot produce is rc 2 (diagnostic printed): read as "none pending",
# the re-run verified nothing and passed.
_pending_mirror_sh() {
	local cpath=$1 top real changed p
	shift
	[ "$#" -gt 0 ] || return 0
	top=$(git -C "$cpath" rev-parse --show-toplevel 2>/dev/null) || return 0
	real=$(cd "$cpath" && pwd -P) || return 0
	[ "$(cd "$top" && pwd -P)" = "$real" ] || return 0
	git -C "$cpath" rev-parse --verify --quiet HEAD >/dev/null 2>&1 || return 0
	if ! changed=$(git -C "$cpath" diff --name-only HEAD -- "$@" &&
		git -C "$cpath" ls-files --others --exclude-standard -- "$@"); then
		echo "  [drift-gate] REFUSING: git could not list the uncommitted mirror changes in $cpath — the mirrors a re-run must verify are unknown" >&2
		return 2
	fi
	while IFS= read -r p; do
		if [ -n "$p" ] && [ -f "$cpath/$p" ]; then
			printf '%s\n' "$p"
		fi
	done <<<"$changed"
	return 0
}

# Stream markers between _drift_gate_covering_tests and its caller.
_DG_UNVERIFIED_MARK="!!drift-gate-coverage-unverified!!"
_DG_UNCOVERED_PREFIX="!!drift-gate-uncovered!!"

# Covering-test discovery for _mirror_test_drift_gate. For each mirror path
# in "$@" (consumer-relative), prints the consumer *.bats under $1 whose
# `# covers:` header names it, a "$_DG_UNCOVERED_PREFIX<mirror>" line when no
# suite does, and "$_DG_UNVERIFIED_MARK" when coverage could not be read.
#
# A function rather than a loop written inline in `<( ... )` (#2664): bash 3.2
# — /bin/bash on macOS, this script's shebang — scans a process-substitution
# body with its own quote matcher, which tripped over the apostrophes and
# backticks in that loop's comments. It printed the loop's source as a "bad
# substitution" error, the gate found no covering test, and the refresh
# exited 0 over a red suite. A function body goes through the normal parser
# on every bash.
_drift_gate_covering_tests() {
	local tests_dir=$1
	shift
	local hook relpath esc re matched grc=0 _bats_list _b _hgrc _hdr _headers=""
	# Enumerate the suites and read each header ONCE, not once per mirror.
	# find's status is checked here, in the shell that owns it: a failed
	# enumeration that read as "no matches" made the gate verify nothing.
	_bats_list=$(find "$tests_dir" -name '*.bats' -type f 2>/dev/null) || grc=$?
	if [ "$grc" -gt 0 ]; then
		echo "  [drift-gate] WARN: find failed (rc=$grc) scanning $tests_dir" >&2
		printf '%s\n' "$_DG_UNVERIFIED_MARK"
	fi
	while IFS= read -r _b; do
		[ -n "$_b" ] || continue
		# (#2572) `covers:` ONLY, deliberately not `audits:`: a repo-wide
		# meta-lint sweeps many files without running any of them, so taking
		# one as the verifying test would certify a mirror on the strength of
		# a scan that never executed it. FIRST covers: line only (`grep -m1`),
		# like every other reader of the header (test-touched.sh routing,
		# test.sh --coverage, bats-gate.sh).
		# grep rc 1 is "no covers: header", which is normal. rc>1 is an
		# unreadable file whose header may well name a mirror, so it is
		# reported as unverified rather than dropped from the set.
		_hgrc=0
		_hdr=$(grep -m1 -E '^#[[:space:]]*covers:' "$_b" 2>/dev/null) || _hgrc=$?
		if [ "$_hgrc" -gt 1 ]; then
			echo "  [drift-gate] WARN: cannot read $_b (grep rc=$_hgrc) — its coverage is UNVERIFIED" >&2
			printf '%s\n' "$_DG_UNVERIFIED_MARK"
			continue
		fi
		if [ -n "$_hdr" ]; then
			_headers="$_headers$_b"$'\t'"$_hdr"$'\n'
		fi
	done <<<"$_bats_list"
	for hook in "$@"; do
		# Match the SSOT-relative PATH (`hooks/foo.sh`, `skills/x/run.sh`),
		# not the basename — every skill wrapper is a `run.sh`. Bounded by
		# non-alphanumerics so `hooks/foo.sh` does not match
		# `otherhooks/foo.sh`, and so the header may name it with or without
		# the `.claude/` prefix.
		relpath=${hook#.claude/}
		# Unquoted on purpose: how a backslash in a `//` replacement survives
		# inside double quotes has varied across bash releases.
		esc=${relpath//./\\.}
		re="(^|[^[:alnum:]])${esc}(\$|[^[:alnum:]])"
		matched=0
		while IFS=$'\t' read -r _b _hdr; do
			[ -n "$_b" ] || continue
			if [[ $_hdr =~ $re ]]; then
				printf '%s\n' "$_b"
				matched=1
			fi
		done <<<"$_headers"
		[ "$matched" -eq 1 ] || printf '%s%s\n' "$_DG_UNCOVERED_PREFIX" "$hook"
	done
	return 0
}

# #2525 mirror-test drift gate. Given a consumer path + the list of refreshed
# mirror shell files (consumer-relative, e.g. .claude/hooks/lint-dispatch.sh),
# find the consumer's bats whose `# covers:` header names each one and run
# them. A red covering test means the cascade updated the hook but its
# consumer-local test still asserts the OLD contract — fail loud (return 1) so
# the operator refreshes the tests in the SAME cascade PR.
#
# Best-effort, not airtight. Covering-test discovery reads `# covers:`
# headers, so a header in a shape the match misses counts as no coverage. A
# refreshed mirror with no covering suite is NAMED as UNVERIFIED (#2664): a
# passing run must not read as "every refreshed mirror was checked". A
# covering test whose cases all `skip` (e.g. a `command -v yq || skip` guard
# in a lean env) exits 0 but verifies NOTHING — also reported as UNVERIFIED,
# never scored as a silent pass ("bats skip = pass" trap). Returns 0 (with a
# note) when it genuinely cannot verify — bats absent, no test tree, no
# covering test — 1 only on an actual red covering test, and 2 when coverage
# could not be read at all. Escape hatch for a genuine unrelated pre-existing
# failure: REFRESH_DRIFT_GATE_SKIP=1.
_mirror_test_drift_gate() {
	local cpath=$1 pver=$2
	shift 2
	local replaced=("$@")

	if [ "${REFRESH_DRIFT_GATE_SKIP:-0}" = "1" ]; then
		echo "  [drift-gate] skipped via REFRESH_DRIFT_GATE_SKIP=1" >&2
		return 0
	fi
	if ! command -v bats >/dev/null 2>&1; then
		echo "  [drift-gate] WARN: bats not installed — cannot verify mirror-test drift (install bats to enforce)" >&2
		return 0
	fi
	local tests_dir="$cpath/.claude/tests"
	[ -d "$tests_dir" ] || {
		echo "  [drift-gate] consumer keeps no .claude/tests tree — nothing to verify" >&2
		return 0
	}

	# Discovery runs in a command substitution, so its findings travel as
	# lines (see _drift_gate_covering_tests). An unreadable candidate or a
	# failed enumeration arrives as a sentinel line and REFUSES below; without
	# it they reached the "nothing to verify" path and certified a mirror
	# whose coverage was never checked. `sort -u` dedups a suite that covers
	# several mirrors (no associative arrays — bash 3.2). `replaced` is
	# non-empty (caller guard), so it never expands empty under set -u.
	local bats_to_run=() uncovered=() covering _coverage_unverified=0 _disc _disc_rc=0
	_disc=$(_drift_gate_covering_tests "$tests_dir" "${replaced[@]}" | sort -u) || _disc_rc=$?
	if [ "$_disc_rc" -ne 0 ]; then
		echo "  [drift-gate] REFUSING: covering-test discovery failed (rc=$_disc_rc) — a refreshed mirror must not be certified unchecked" >&2
		return 2
	fi
	while IFS= read -r covering; do
		case "$covering" in
		"") ;;
		"$_DG_UNVERIFIED_MARK") _coverage_unverified=1 ;;
		"$_DG_UNCOVERED_PREFIX"*) uncovered+=("${covering#"$_DG_UNCOVERED_PREFIX"}") ;;
		*) bats_to_run+=("$covering") ;;
		esac
	done <<<"$_disc"
	if [ "$_coverage_unverified" = "1" ]; then
		echo "  [drift-gate] REFUSING: coverage could not be determined for at least one refreshed mirror hook — a refreshed mirror must not be certified on an unread header" >&2
		return 2
	fi
	if [ "${#uncovered[@]}" -gt 0 ]; then
		{
			if [ "${#bats_to_run[@]}" -eq 0 ]; then
				echo "  [drift-gate] UNVERIFIED: no consumer bats cover the ${#replaced[@]} refreshed mirror hook(s) — no test checked their consumer-side contract:"
			else
				echo "  [drift-gate] UNVERIFIED: no consumer bats cover ${#uncovered[@]} of the ${#replaced[@]} refreshed mirror hook(s) — no test checked their consumer-side contract:"
			fi
			local u
			for u in "${uncovered[@]}"; do echo "    - $u"; done
		} >&2
	fi
	[ "${#bats_to_run[@]}" -gt 0 ] || return 0

	echo "  [drift-gate] verifying ${#bats_to_run[@]} consumer bats covering the refreshed v${pver} mirror hook(s)..."
	local failed=() unverified=()
	local b rel out
	for b in "${bats_to_run[@]}"; do
		rel=${b#"$cpath"/}
		# Capture stdout+stderr (not >/dev/null) so a red run can surface
		# WHICH assertion failed, and so an all-skipped run is detected.
		# Run the CONSUMER-RELATIVE path after cd so a relative --consumer-
		# path (e.g. ./consumer) doesn't double up into a non-existent path.
		if out=$(cd "$cpath" && bats "$rel" 2>&1); then
			if grep -q '# skip' <<<"$out"; then
				echo "    ⚠ $rel (contains skipped case(s) — drift NOT fully verified)"
				unverified+=("$rel")
			else
				echo "    ✓ $rel"
			fi
		else
			echo "    ✗ $rel (drifted from the refreshed hook contract)"
			printf '%s\n' "$out" | grep -E '^(not ok|# )' | sed 's/^/        /' >&2 || true
			failed+=("$rel")
		fi
	done

	if [ "${#failed[@]}" -gt 0 ]; then
		{
			echo ""
			echo "  [drift-gate] BLOCKED: ${#failed[@]} consumer test file(s) drifted from the refreshed v${pver} mirror hooks:"
			local f
			for f in "${failed[@]}"; do echo "    - $f"; done
			echo "  The cascade updated the mirror hooks but these consumer tests still assert"
			echo "  the OLD contract. Refresh them to the current contract in THIS cascade PR"
			echo "  (see repbyrepdev/claude-workflow-core#2525), then re-run refresh-from-source."
			echo "  Genuine unrelated pre-existing failure? Override with REFRESH_DRIFT_GATE_SKIP=1."
		} >&2
		return 1
	fi
	if [ "${#unverified[@]}" -gt 0 ]; then
		# Don't claim a clean "passed ✓" when some covering tests only
		# skipped — that would be the same false-verified signal the gate
		# exists to catch.
		echo "  [drift-gate] WARN: ${#unverified[@]} covering test(s) only skipped — drift NOT verified; check their skip guards" >&2
		echo "  [drift-gate] covering consumer tests ran, but ${#unverified[@]} were UNVERIFIED (skipped)"
		return 0
	fi
	echo "  [drift-gate] covering consumer tests passed against the refreshed hooks ✓"
	return 0
}

_refresh_one_consumer() {
	local cpath=$1
	if [ ! -d "$cpath" ]; then
		echo "refresh-from-source: consumer path $cpath does not exist" >&2
		return 2
	fi

	echo "==> Refresh: $cpath"

	# Build skip-list from consumer's overrides (one path per line).
	local overrides
	overrides=$(_load_overrides_paths "$cpath")

	# Materialize the SSOT path list (every file in .source-hashes.json).
	local ssot_paths
	if ! ssot_paths=$(jq -r '.files | keys[]' "$HASHES" 2>"$yq_err"); then
		echo "refresh-from-source: jq failed reading $HASHES:" >&2
		cat "$yq_err" >&2
		return 2
	fi
	# r1 silent-failure-hunter HIGH: empty .files would silent-pass.
	[ -n "$ssot_paths" ] || {
		echo "refresh-from-source: $HASHES has empty file list — refusing" >&2
		return 2
	}

	local n_clean=0 n_replaced=0 n_overridden=0 n_failed=0
	local now
	now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
	# r2 silent-failure-hunter MEDIUM: jq plugin_version had no error
	# handling. Match the explicit error-trapping pattern used everywhere
	# else in this script.
	local plugin_version
	if ! plugin_version=$(jq -r '.version' "$PLUGIN_ROOT/.claude-plugin/plugin.json" 2>"$yq_err"); then
		echo "refresh-from-source: jq failed reading plugin.json:" >&2
		cat "$yq_err" >&2
		return 2
	fi
	if [ -z "$plugin_version" ] || [ "$plugin_version" = "null" ]; then
		echo "refresh-from-source: plugin.json .version missing or null" >&2
		return 2
	fi

	# (#2664) Locate the consumer's plugin pin BEFORE copying anything: the
	# files and the pin must move together, so a pin that cannot be rewritten
	# refuses the whole refresh rather than leaving the two out of step.
	local cfg="$cpath/.pre-commit-config.yaml" pin_old="" pin_ln="" pin_new="v$plugin_version" _loc _loc_rc=0 _probe
	local pin_gone=""
	if [ -f "$cfg" ]; then
		_loc=$(plugin_pin_locate "$cfg") || _loc_rc=$?
		case "$_loc_rc" in
		0)
			pin_ln=${_loc%%$'\t'*}
			pin_old=${_loc#*$'\t'}
			# The version goes into a sed replacement and a git rev; accept
			# only the characters a release tag can carry.
			if ! [[ $plugin_version =~ ^[0-9A-Za-z][0-9A-Za-z._-]*$ ]]; then
				echo "refresh-from-source: plugin.json .version '$plugin_version' cannot be written as a pre-commit rev" >&2
				return 2
			fi
			# A subset moves no pin, so the hooks of the old one stay too.
			if [ -z "$FILES_FILTER" ]; then
				pin_gone=$(_ids_gone "$cfg") || return 2
			fi
			# Try the rewrite on a scratch copy now: a pin it cannot move
			# is refused before any file is copied.
			_probe=$(mktemp -t rfs-pin.XXXXXX) || return 2
			_in_flight_new+=("$_probe")
			if [ "$pin_old" != "$pin_new" ]; then
				_pin_rewrite_to "$cfg" "$pin_ln" "$pin_old" "$pin_new" "$_probe" || _loc_rc=3
			fi
			if [ "$_loc_rc" -eq 0 ] && [ -n "$pin_gone" ] &&
				! _pin_rewrite_to "$cfg" "$pin_ln" "$pin_old" "$pin_new" "$_probe" "$pin_gone"; then
				rm -f "$_probe"
				echo "refresh-from-source: $cfg lists hooks that $pin_new does not have. While it lists one, pre-commit runs no hook at all: ${pin_gone//$'\n'/, }" >&2
				echo "  They could not be taken out safely. Remove them by hand (and the plugin's entry, if none is left), then re-run." >&2
				return 2
			fi
			rm -f "$_probe"
			;;
		1 | 3) ;;      # no plugin entry; or one whose rev: is not locatable (below)
		*) return 2 ;; # unreadable (plugin_pin_locate said why)
		esac
		if [ "$_loc_rc" -eq 3 ]; then
			echo "refresh-from-source: $cfg names this plugin's repo, but its rev: line could not be located for rewriting — refusing to copy files the pin would then disagree with." >&2
			echo "  Give that entry block-style '- repo:' and 'rev:' lines of its own, repo: first, then re-run." >&2
			return 2
		fi
	fi

	# r2 code-reviewer + silent-failure-hunter HIGH: reset the script-
	# scope _in_flight_new at the top of each consumer call so prior
	# consumer's tracked .new (already cleaned up via mv) doesn't pollute
	# this consumer's trap-cleanup behavior.
	_in_flight_new=()
	# #2525 mirror-test drift gate: collect the consumer-relative paths of
	# replaced mirror SHELL files (hooks/ + _lib/) so we can run their
	# covering consumer bats afterward and fail loud on drift. _managed_sh
	# (#2664) is every mirror shell file this run manages, replaced or not:
	# the ones still uncommitted are re-verified on a re-run.
	local _replaced_sh=() _managed_sh=()

	# Filter to --files subset if requested.
	local filter_arr=()
	if [ -n "$FILES_FILTER" ]; then
		IFS=',' read -ra filter_arr <<<"$FILES_FILTER"
	fi
	_is_in_filter() {
		local f=$1
		[ "${#filter_arr[@]}" -eq 0 ] && return 0
		local x
		for x in "${filter_arr[@]}"; do
			[ "$x" = "$f" ] && return 0
		done
		return 1
	}

	# Map producer-relative path $1 → consumer location, in $consumer_rel.
	# hooks/ and _lib/ mirror under .claude/; .github/ files (and any other
	# repo-root path) map VERBATIM. Mirrors hash-drift.sh --verify (#232) so a
	# .github SSOT file lands at <consumer>/.github/..., not
	# <consumer>/.claude/.github/...
	local consumer_rel
	_map_rel() {
		case "$1" in
		hooks/* | _lib/* | skills/*) consumer_rel=".claude/$1" ;;
		*) consumer_rel="$1" ;;
		esac
	}
	# 0 when local-overrides.yml skips relpath $1, mapped by _map_rel first:
	# BOTH the mapped form and the bare relpath are checked, so either may
	# appear there.
	_overridden() {
		grep -Fxq "$consumer_rel" <<<"$overrides" || grep -Fxq "$1" <<<"$overrides"
	}

	# (#2664) Every selected, non-overridden source must exist BEFORE the
	# first copy. One skipped as missing still let the pin move to a release
	# whose files this run did not all copy. An incomplete plugin checkout is
	# a precondition failure: nothing is copied and the pin stays.
	local _missing=""
	while IFS= read -r relpath; do
		[ -n "$relpath" ] || continue
		_is_in_filter "$relpath" || continue
		_map_rel "$relpath"
		if _overridden "$relpath"; then continue; fi
		[ -f "$PLUGIN_ROOT/$relpath" ] || _missing="$_missing    - $relpath"$'\n'
	done <<<"$ssot_paths"
	if [ -n "$_missing" ]; then
		{
			echo "refresh-from-source: $PLUGIN_ROOT lacks source file(s) its .source-hashes.json lists — refusing to copy from an incomplete checkout (the pin is not moved):"
			printf '%s' "$_missing"
		} >&2
		return 2
	fi

	while IFS= read -r relpath; do
		[ -n "$relpath" ] || continue
		_is_in_filter "$relpath" || continue

		_map_rel "$relpath"
		if _overridden "$relpath"; then
			n_overridden=$((n_overridden + 1))
			echo "  [OVERRIDE] $relpath"
			continue
		fi

		local src="$PLUGIN_ROOT/$relpath"
		local dst="$cpath/$consumer_rel"

		if [ ! -f "$src" ]; then
			# Present when checked above: it vanished mid-run.
			echo "  [FAIL] $relpath (source vanished from the plugin checkout)" >&2
			n_failed=$((n_failed + 1))
			continue
		fi
		# A mirror shell file: the drift gate's subject. Matched ONCE here
		# and tested below where a replacement is recorded, so the two lists
		# cannot disagree about what counts. In `case` globs `*` spans `/`,
		# so `.claude/skills/*.sh` already covers a skill's run.sh at any
		# nesting depth.
		local _mirror_sh=0
		case "$consumer_rel" in
		.claude/hooks/*.sh | .claude/_lib/*.sh | .claude/skills/*.sh)
			_mirror_sh=1
			_managed_sh+=("$consumer_rel")
			;;
		esac

		# Existing consumer copy hash vs plugin source hash.
		# r1 silent-failure-hunter CRITICAL: validate hash-shape — a
		# missing/broken shasum returning empty string would compare
		# `"" = ""` as TRUE and silently report "clean" on every drift.
		local src_hash dst_hash
		src_hash=$(shasum -a 256 "$src" | awk '{print $1}')
		[[ $src_hash =~ ^[0-9a-f]{64}$ ]] || {
			echo "refresh-from-source: shasum produced malformed output for src $src ('$src_hash')" >&2
			n_failed=$((n_failed + 1))
			continue
		}
		if [ -f "$dst" ]; then
			dst_hash=$(shasum -a 256 "$dst" | awk '{print $1}')
			[[ $dst_hash =~ ^[0-9a-f]{64}$ ]] || {
				echo "refresh-from-source: shasum produced malformed output for dst $dst ('$dst_hash')" >&2
				n_failed=$((n_failed + 1))
				continue
			}
		else
			dst_hash="(missing)"
		fi

		if [ "$src_hash" = "$dst_hash" ]; then
			n_clean=$((n_clean + 1))
			continue
		fi

		# Differs — copy atomically (.new + mv).
		if [ "$DRY_RUN" -eq 1 ]; then
			echo "  [DIFF] $relpath (would copy; src=${src_hash:0:8} dst=${dst_hash:0:8})"
			n_replaced=$((n_replaced + 1))
			continue
		fi

		mkdir -p "$(dirname "$dst")"
		_in_flight_new+=("$dst.new")
		if ! cp "$src" "$dst.new"; then
			echo "  [FAIL] $relpath (cp source → .new failed)" >&2
			# r1 code-reviewer Important: clean up partial .new before continue.
			rm -f "$dst.new"
			n_failed=$((n_failed + 1))
			continue
		fi
		if ! mv "$dst.new" "$dst"; then
			echo "  [FAIL] $relpath (atomic mv .new → live failed)" >&2
			rm -f "$dst.new"
			n_failed=$((n_failed + 1))
			continue
		fi
		# Preserve executable bit if source is executable.
		[ -x "$src" ] && chmod +x "$dst"
		echo "  [REPLACED] $relpath (dst=${dst_hash:0:8} → src=${src_hash:0:8})"
		n_replaced=$((n_replaced + 1))
		# #2525: track replaced mirror shell files for the drift gate.
		if [ "$_mirror_sh" -eq 1 ]; then
			_replaced_sh+=("$consumer_rel")
		fi
	done <<<"$ssot_paths"

	# Audit log to consumer.
	# r1 silent-failure-hunter MEDIUM: explicit jq failure check; if
	# audit-log construction fails, refuse to silently exit with
	# success — operator must know there's no record.
	if [ "$DRY_RUN" -eq 0 ]; then
		local audit_dir="$cpath/.claude/logs"
		mkdir -p "$audit_dir"
		local audit_file="$audit_dir/refresh-from-source.jsonl"
		local entry
		if ! entry=$(jq -cn --arg ts "$now" --arg pv "$plugin_version" \
			--argjson clean "$n_clean" \
			--argjson replaced "$n_replaced" \
			--argjson overridden "$n_overridden" \
			--argjson failed "$n_failed" \
			--arg cpath "$cpath" \
			'{ts: $ts, plugin_version: $pv, consumer_path: $cpath, files_clean: $clean, files_replaced: $replaced, files_overridden: $overridden, files_failed: $failed}' 2>"$yq_err"); then
			echo "refresh-from-source: jq audit-log entry construction failed:" >&2
			cat "$yq_err" >&2
			return 3
		fi
		if ! printf '%s\n' "$entry" >>"$audit_file"; then
			echo "refresh-from-source: failed to write audit log $audit_file" >&2
			return 3
		fi
	fi

	echo "  Summary: clean=$n_clean replaced=$n_replaced overridden=$n_overridden failed=$n_failed"

	# A partial-copy failure leaves the consumer in an inconsistent state
	# (rc=3) that outranks a mere test drift (rc=4) — report it FIRST so the
	# more-urgent "manual recovery required" signal is never masked by the
	# drift gate below.
	if [ "$n_failed" -gt 0 ]; then
		if [ -n "$pin_old" ]; then
			echo "  [PIN] .pre-commit-config.yaml left at $pin_old — the copy did not complete" >&2
		fi
		return 3
	fi

	# (#2664) Move the plugin pin with the files. pre-commit runs the plugin's
	# hooks at this rev and ship-pr-cycle resolves its driver from it, so a
	# pin left behind ran old hook code against new mirrors. Done before the
	# drift gate: the files are already replaced whatever the gate decides,
	# and the pin must describe the files on disk.
	if [ -n "$pin_old" ]; then
		local _pin_note=""
		if [[ ${pin_old#v} =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] &&
			[ "$(printf '%s\n%s\n' "${pin_old#v}" "$plugin_version" | sort -V | tail -1)" = "${pin_old#v}" ]; then
			_pin_note=" (DOWNGRADE: this plugin checkout is older than the pin${pin_gone:+; no later refresh puts back the hooks removed now})"
		fi
		local _pin_ids="${pin_gone//$'\n'/, }"
		if [ "$pin_old" = "$pin_new" ] && [ -z "$pin_gone" ]; then
			echo "  [PIN] .pre-commit-config.yaml claude-workflow-core rev already $pin_new"
		elif [ -n "$FILES_FILTER" ]; then
			echo "  [PIN] WARN: --files refreshed a subset from $pin_new, so .pre-commit-config.yaml stays at $pin_old — the pin and the refreshed files are out of step until a full refresh" >&2
		elif [ "$DRY_RUN" -eq 1 ]; then
			[ "$pin_old" = "$pin_new" ] ||
				echo "  [PIN] .pre-commit-config.yaml claude-workflow-core rev $pin_old → $pin_new (would bump)$_pin_note"
			[ -z "$pin_gone" ] || echo "  [PIN] hooks that $pin_new does not have (would remove): $_pin_ids"
		elif _plugin_pin_write "$cfg" "$pin_ln" "$pin_old" "$pin_new" "$pin_gone"; then
			[ "$pin_old" = "$pin_new" ] ||
				echo "  [PIN] .pre-commit-config.yaml claude-workflow-core rev $pin_old → $pin_new$_pin_note"
			[ -z "$pin_gone" ] || echo "  [PIN] removed hooks that $pin_new does not have: $_pin_ids"
		else
			echo "refresh-from-source: the files are now at $pin_new but rewriting the rev: on line $pin_ln of $cfg failed — it still pins $pin_old. Set 'rev: $pin_new' there before committing${_pin_ids:+, and remove the hooks $_pin_ids}." >&2
			return 3
		fi
	fi

	# #2525 mirror-test drift gate. A cascade re-pin updates the consumer's
	# mirror HOOKS but the consumer's own bats copies of those hooks are not
	# in the sync set, so they drift from the hook contract and go red —
	# silently, since consumer bats is not a required CI check. Run the
	# covering consumer bats for every refreshed mirror hook NOW and fail
	# loud, so drift is caught at refresh time (before a cascade PR opens)
	# instead of by accident mid-review. Real (non-dry) runs only. The
	# helper returns 1 on drift; map that to the caller's rc=4 contract.
	# "Refreshed" is this run's replacements plus (#2664) managed mirrors a
	# previous run replaced that are still uncommitted, so the re-run the
	# BLOCKED message asks for verifies again instead of passing on nothing.
	local _gate_sh=() _seen=$'\n' _p _pending=""
	if [ "$DRY_RUN" -eq 0 ] && [ "${#_managed_sh[@]}" -gt 0 ]; then
		_pending=$(_pending_mirror_sh "$cpath" "${_managed_sh[@]}") || return 2
	fi
	while IFS= read -r _p; do
		[ -n "$_p" ] || continue
		case "$_seen" in *$'\n'"$_p"$'\n'*) continue ;; esac
		_seen="$_seen$_p"$'\n'
		_gate_sh+=("$_p")
	done <<<"$(printf '%s\n' "${_replaced_sh[@]:-}" "$_pending")"
	if [ "$DRY_RUN" -eq 0 ] && [ "${#_gate_sh[@]}" -gt 0 ]; then
		_dg_rc=0
		_mirror_test_drift_gate "$cpath" "$plugin_version" "${_gate_sh[@]}" || _dg_rc=$?
		# Distinguish the two failures. rc 2 is "coverage could not be
		# DETERMINED" (a candidate suite was unreadable) — a precondition
		# error, and the caller's documented meaning for 2. Collapsing it into
		# 4 would report test DRIFT, sending the operator to refresh tests
		# that were never the problem.
		case "$_dg_rc" in
		0) ;;
		2) return 2 ;;
		*) return 4 ;;
		esac
	fi

	# TODO (deferred to other unshipped subs):
	#   * Re-render consumer's settings.json from templates/settings.json.tpl
	#     (Sub 12) — preserves operator-only voice/marketplace sections.
	#   * Post-cascade `hash-drift.sh --verify` (Sub 10) to confirm zero
	#     drift on cascade-target paths.

	return 0
}

# Resolve target consumer paths.
target_paths=()
if [ -n "$CONSUMER" ]; then
	target_paths+=("$(_resolve_consumer_path "$CONSUMER")")
elif [ -n "$CONSUMER_PATH" ]; then
	target_paths+=("$CONSUMER_PATH")
elif [ "$ALL_CONSUMERS" -eq 1 ]; then
	while IFS= read -r p; do
		[ -n "$p" ] && target_paths+=("$p")
	done < <(_list_all_consumer_paths)
fi

# r1 silent-failure-hunter MEDIUM: refuse zero-target runs (e.g. empty
# consumers.yml under --all-consumers). Without this, the for-loop
# iterates zero times, overall_rc stays 0, script reports success.
if [ "${#target_paths[@]}" -eq 0 ]; then
	echo "refresh-from-source: no target consumers resolved — nothing to do" >&2
	exit 2
fi

# r1 code-reviewer Important: propagate WORST rc across consumers, not
# LAST. Prior code overwrote on every non-zero, so consumer-A=3 then
# consumer-B=2 would exit 2 (mis-classifying partial-failure as
# precondition-error).
overall_rc=0
for p in "${target_paths[@]}"; do
	rc=0
	_refresh_one_consumer "$p" || rc=$?
	if [ "$rc" -gt "$overall_rc" ]; then
		overall_rc=$rc
	fi
done

exit "$overall_rc"
