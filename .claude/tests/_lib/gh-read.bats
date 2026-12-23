#!/usr/bin/env bats
# covers: _lib/gh-read.sh
#
# (#2725) gh writes hints to its error stream beside a good answer. gh_read
# keeps them apart, and no script may read the two streams as one answer.

load ../gh-stub

setup() {
	REPO=$(cd "$BATS_TEST_DIRNAME/../../.." && pwd)
	# shellcheck source=../../../_lib/gh-read.sh
	. "$REPO/_lib/gh-read.sh"
	gh_stub "$BATS_TEST_TMPDIR" <<'SH'
case "$1" in
ok) say '{"a": [1, 2]}' ;;
lines) printf 'x\ny\n'; exit 0 ;;
broken) echo part; fail 4 "HTTP 401: Bad credentials" ;;
esac
SH
}

@test "the answer comes without the hint, and the hint is not shown" {
	run gh_read ok
	[ "$status" -eq 0 ]
	[ "$output" = '{"a": [1, 2]}' ]
	run gh_read lines
	[ "$output" = $'x\ny' ]
	run gh_read ok --jq '.a[1]'
	[ "$output" = 2 ]
}

@test "a failure keeps gh's exit code and shows what gh said" {
	run gh_read broken
	[ "$status" -eq 4 ]
	case "$output" in *"HTTP 401: Bad credentials"*) ;; *) return 1 ;; esac
	# On the error stream: what the caller captures is only what gh answered.
	run bash -c '. "$1"; x=$(gh_read broken 2>/dev/null) || echo "[$x]"' _ "$REPO/_lib/gh-read.sh"
	[ "$output" = "[part]" ]
}

@test "a caller under set -euo pipefail goes on after a good answer and can handle a bad one" {
	for sh in /bin/bash bash; do
		run "$sh" -c 'set -euo pipefail; . "$1"
			x=$(gh_read ok --jq ".a[0]"); echo "got $x"
			if ! x=$(gh_read broken 2>/dev/null); then echo "refused"; fi
			gh_read broken 2>/dev/null >/dev/null; echo "not reached"' _ "$REPO/_lib/gh-read.sh"
		[ "$status" -eq 4 ]
		[ "$output" = $'got 1\nrefused' ]
	done
}

# One call can go over several lines, after a backslash or inside a quoted
# query. This joins them, and prints a call that asks gh something and takes the
# error stream with the answer. Silencing both streams, or keeping only the
# error stream, is not that.
_merged_reads() {
	awk '
		FNR == 1 { call = "" }
		call == "" { at = FNR; if (/^[[:space:]]*#/) next }
		{ call = call " " $0; left = call }
		/\\$/ || gsub(/\047/, "", left) % 2 { next }
		{
			gsub(/>[^&|;]*\/dev\/null[}"]* 2>&1|2>&1 >[^&][^ ]*/, "", call)
			if (call ~ /(^|[^[:alnum:]_.\/-])gh (api|[a-z]+ (view|list|diff|checks|status)) / && call ~ /2>&1/)
				print FILENAME ":" at
			call = ""
		}' "$@"
}

@test "no script takes gh's error stream for a part of its answer" {
	cd "$REPO" || return 1
	git ls-files -z '*.sh' '*.yml' ':!.claude/tests' >"$BATS_TEST_TMPDIR/files"
	run xargs -0 bash -c "$(declare -f _merged_reads); _merged_reads \"\$@\"" _ <"$BATS_TEST_TMPDIR/files"
	[ "$status" -eq 0 ]
	[ "$output" = "" ] || {
		echo "use gh_read of _lib/gh-read.sh here:"
		echo "$output"
		return 1
	}
}

@test "that search finds such a call on one line, on several, and in a query" {
	cat >"$BATS_TEST_TMPDIR/x.sh" <<'SH'
# x=$(gh issue view 1 2>&1)
x=$(gh issue view 1 --json body 2>&1)
x=$(gh api graphql \
	-f query='
query($n: Int!) {
  viewer { id }
}' -F n=1 2>&1)
gh pr view 1 >/dev/null 2>&1
x=$(gh release view v1 2>&1 >/dev/null)
gh issue view 1 --json state >"${err:-/dev/null}" 2>&1
x=$(gh issue close 1 2>&1)
x=$(gh_read issue view 1)
SH
	run _merged_reads "$BATS_TEST_TMPDIR/x.sh"
	[ "$output" = "$BATS_TEST_TMPDIR/x.sh:2"$'\n'"$BATS_TEST_TMPDIR/x.sh:3" ]
}
