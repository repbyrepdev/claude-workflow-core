# A `gh` for tests that talks as the real one does since 2.108: its answer goes
# to stdout, and beside it a hint goes to stderr, which is no part of it (#2725).
#
# gh_stub DIR <<'SH'
#   case "$*" in
#   "repo view"*) say '{"nameWithOwner": "o/r"}' ;;
#   "issue view 7 "*) fail 1 "HTTP 404: Not Found" ;;
#   esac
# SH
#   Writes DIR/bin/gh and puts it first in PATH. The body answers a call with
#   `say JSON`, which goes through the call's own --jq as in gh, or refuses it
#   with `fail CODE TEXT`. A call that the body doesn't know fails, and so does
#   an option gh doesn't have. DIR/gh.log gets one line for each call.

gh_stub() {
	mkdir -p "$1/bin" || return 1
	{
		cat <<'SH'
#!/bin/bash
set -u
printf '%s\n' "$*" | tr '\n' ' ' >>"${0%/*}/../gh.log"
echo >>"${0%/*}/../gh.log"
printf 'hint: there is more to this pull request\n  gh pr checks 7\n  gh pr diff 7\n' >&2
JQ="" LAST=""
for a in "$@"; do
	[ "$a" != "--argjson" ] || {
		echo "unknown flag: --argjson" >&2
		exit 1
	}
	case "$LAST" in --jq | -q) JQ="$a" ;; esac
	LAST="$a"
done
say() {
	if [ -n "$JQ" ]; then
		jq -rc "$JQ" <<<"$1"
	else
		printf '%s\n' "$1"
	fi
	exit
}
fail() {
	echo "$2" >&2
	exit "$1"
}
SH
		cat
		printf '%s\n' 'fail 97 "gh-stub: no answer for: $*"'
	} >"$1/bin/gh"
	chmod +x "$1/bin/gh"
	PATH="$1/bin:$PATH"
}
