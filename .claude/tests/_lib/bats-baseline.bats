#!/usr/bin/env bats
# covers: _lib/bats-baseline.sh
#
# (#2645 item 4) The weekly baseline runs the suite under bash 3.2 and under a
# modern bash, and vouches for a file's content only when BOTH passed: a
# bash-5 pass must not mask a 3.2 failure, nor the reverse.

load ../assert

setup() {
	LIB="${BATS_TEST_DIRNAME}/../../../_lib/bats-baseline.sh"
	[ -f "$LIB" ]
	command -v jq >/dev/null
	# shellcheck source=../../../_lib/bats-baseline.sh
	. "$LIB"
	TEST_TMP=$(mktemp -d -t bats-baseline.XXXXXX) || return 1
	LOG="$TEST_TMP/bats-run.jsonl"
	: >"$LOG"
	NOW=$(date -u +%s)
	CUTOFF=$((NOW - 604800))
}

teardown() {
	case "${TEST_TMP:-}" in
	*/bats-baseline.*) rm -rf "$TEST_TMP" ;;
	esac
	return 0
}

# _row <minutes ago> <status> <shell major|none> [hash] [baseline true|false]
_row() {
	local ts major
	ts=$(jq -rn --argjson t "$((NOW - $1 * 60))" '$t | todate')
	major=$3
	[ "$major" != none ] || major=null
	jq -nc --arg ts "$ts" --arg st "$2" --argjson m "$major" --arg h "${4:-H1}" \
		--argjson b "${5:-true}" \
		'{ts: $ts, status: $st, baseline: $b, shell: (if $m == null then null else "\($m).0" end), shell_major: $m,
		  tested_files: [{path: "hooks/x.sh", hash: $h}]}' >>"$LOG"
}

_blessed() { bats_baseline_blesses "$LOG" hooks/x.sh "${1:-H1}" "$CUTOFF"; }

@test "#2645: a pass under bash 3.2 AND under bash 5 counts" {
	_row 30 pass 3
	_row 20 pass 5
	_blessed || {
		echo "both shells passed, yet the baseline does not count: $(cat "$LOG")"
		return 1
	}
}

@test "#2645: one shell's pass alone does not count, either one" {
	_row 30 pass 5
	if _blessed; then
		echo "a bash-5 pass alone counted"
		return 1
	fi
	: >"$LOG"
	_row 30 pass 3
	if _blessed; then
		echo "a bash-3.2 pass alone counted"
		return 1
	fi
}

@test "#2645: a bash-5 pass does not mask a 3.2 failure, nor the reverse" {
	_row 30 fail 3
	_row 20 pass 5
	if _blessed; then
		echo "a 3.2 failure was masked by a bash-5 pass"
		return 1
	fi
	: >"$LOG"
	_row 30 pass 3
	_row 20 fail 5
	if _blessed; then
		echo "a bash-5 failure was masked by a 3.2 pass"
		return 1
	fi
}

@test "#2645: the LATEST row per shell decides" {
	# Failed last week, fixed and passed since: counts.
	_row 600 fail 3
	_row 300 pass 3
	_row 200 pass 5
	_blessed || return 1
	# Passed, then failed since: does not.
	_row 100 fail 5
	if _blessed; then
		echo "a later bash-5 failure was hidden by an earlier pass"
		return 1
	fi
}

@test "#2645: rows with no recorded shell, other content, old or non-baseline rows do not count" {
	_row 30 pass none
	_row 20 pass none
	if _blessed; then
		echo "rows without a shell counted"
		return 1
	fi
	: >"$LOG"
	_row 30 pass 3 H2
	_row 20 pass 5 H2
	if _blessed H1; then
		echo "rows for other content counted"
		return 1
	fi
	: >"$LOG"
	_row $((8 * 24 * 60)) pass 3
	_row 20 pass 5
	if _blessed; then
		echo "a row older than the cutoff counted"
		return 1
	fi
	: >"$LOG"
	_row 30 pass 3 H1 false
	_row 20 pass 5
	if _blessed; then
		echo "a non-baseline row counted"
		return 1
	fi
	# And a missing log is no blessing.
	if bats_baseline_blesses "$TEST_TMP/nope.jsonl" hooks/x.sh H1 "$CUTOFF"; then
		return 1
	fi
}
