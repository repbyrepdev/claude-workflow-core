#!/usr/bin/env bats
# covers: _lib/bash4-features-check.sh _lib/require-bash4.sh
#
# #2645 — first behavioral coverage for the bash-3.2 portability SSOT (it was
# pattern-matched, never executed, and had zero tests). Locks three contracts:
#   1. every detector fires on CODE using its feature (old six + new six);
#   2. comment-only mentions do NOT flag (the false-positive that hit three
#      shipped files: scripts/test.sh, skills/_lib/skill-common.sh,
#      hooks/phase1-launcher.sh);
#   3. delimiter negatives — legal 3.2 constructs that LOOK like features
#      (`cmd; &`, `2>&1`, `${1:-x}`, `local -i n=5`) stay clean.
# Plus one honest execution proof: on a machine whose /bin/bash IS 3.2, `;&`
# is a hard parse error — the exact failure class the gate exists to stop.

setup() {
	LIB="${BATS_TEST_DIRNAME}/../../../_lib/bash4-features-check.sh"
	[ -f "$LIB" ]
	# shellcheck source=../../../_lib/bash4-features-check.sh
	. "$LIB"
}

# _chk <content> — run the SSOT entrypoint with a fixed display name.
_chk() {
	bash4_features_check_content "fixture.sh" "$1"
}

# assert_output_contains / assert_output_lacks: .claude/tests/assert.bash
# (#2631 — a bare [[ ]] cannot fail on bash 3.2).
load ../assert

@test "#2645: no bash shebang exempts a bash-4 feature: env bash and Homebrew's bash are refused" {
	# On stock macOS `env bash` finds /bin/bash 3.2: the shebang promises
	# nothing, so it no longer buys an exemption.
	local sb
	for sb in '#!/usr/bin/env bash' '#!/opt/homebrew/bin/bash' '#!/usr/bin/env -S bash -e'; do
		run _chk "$sb"$'\ndeclare -A m=()'
		[ "$status" -eq 1 ] || {
			echo "$sb with declare -A was not refused: $output"
			return 1
		}
		assert_output_contains "declare -A" || return 1
		assert_output_contains "whatever the shebang says" || return 1
	done
}

@test "#2645: a non-bash interpreter is out of scope" {
	run _chk $'#!/bin/sh\ndeclare -A m=()'
	[ "$status" -eq 0 ] || return 1
	run _chk $'#!/usr/bin/env bats\ndeclare -A m=()'
	[ "$status" -eq 0 ] || return 1
}

@test "#!/bin/bash with clean 3.2 code passes" {
	run _chk $'#!/bin/bash\nset -u\nfor f in a b; do echo "$f"; done'
	[ "$status" -eq 0 ] || return 1
	[ -z "$output" ]
}

@test "mapfile -d flags (bash 4.4)" {
	run _chk $'#!/bin/bash\nmapfile -d "" arr < x'
	[ "$status" -eq 1 ]
	[[ $output == *"mapfile -d"* ]]
}

@test "mapfile -t -d with split flag clusters flags (#2649)" {
	run _chk $'#!/bin/bash\nmapfile -t -d "" arr < x'
	[ "$status" -eq 1 ]
	[[ $output == *"mapfile -d"* ]]
}

@test "whitespace shebang variants are still unsafe; safe interpreters never match (#2649)" {
	run _chk $'#! /bin/bash\ndeclare -A m'
	[ "$status" -eq 1 ] || return 1
	[[ $output == *"declare -A"* ]] || return 1
	run _chk $'#!/bin/bash \t\ndeclare -A m'
	[ "$status" -eq 1 ] || return 1
	[[ $output == *"declare -A"* ]] || return 1
	# (#2645) Every bash interpreter is held to 3.2 now; others never match.
	run bash4_features_unsafe_shebang '#!/opt/homebrew/bin/bash'
	[ "$status" -eq 0 ] || return 1
	run bash4_features_unsafe_shebang '#!/usr/bin/env bash'
	[ "$status" -eq 0 ] || return 1
	run bash4_features_unsafe_shebang '#!/usr/bin/env python3'
	[ "$status" -eq 1 ] || return 1
	[ -z "$output" ]
}

@test "builtin/command/time prefixes flag; bare mapfile has a rule (#2649 r3)" {
	run _chk $'#!/bin/bash\nbuiltin declare -A values'
	[ "$status" -eq 1 ] || return 1
	[[ $output == *"declare -A"* ]] || return 1
	run _chk $'#!/bin/bash\ncommand readarray values'
	[ "$status" -eq 1 ] || return 1
	[[ $output == *"readarray (bash 4.0)"* ]] || return 1
	run _chk $'#!/bin/bash\ntime mapfile values < input'
	[ "$status" -eq 1 ] || return 1
	[[ $output == *"mapfile / readarray (bash 4.0)"* ]]
}

@test "prefixes with options flag: command -p readarray and time -p mapfile (#2649 r4)" {
	run _chk $'#!/bin/bash\ncommand -p readarray values'
	[ "$status" -eq 1 ] || return 1
	[[ $output == *"readarray (bash 4.0)"* ]] || return 1
	run _chk $'#!/bin/bash\ntime -p mapfile values < input'
	[ "$status" -eq 1 ] || return 1
	[[ $output == *"mapfile / readarray (bash 4.0)"* ]]
}

@test "assignment and redirection prefixes flag (#2649 r5)" {
	run _chk $'#!/bin/bash\nB4_TEST=1 mapfile values < input'
	[ "$status" -eq 1 ] || return 1
	[[ $output == *"mapfile / readarray (bash 4.0)"* ]] || return 1
	run _chk $'#!/bin/bash\nLC_ALL=C declare -A values'
	[ "$status" -eq 1 ] || return 1
	[[ $output == *"declare -A"* ]] || return 1
	run _chk $'#!/bin/bash\na[0]=v declare -A m'
	[ "$status" -eq 1 ] || return 1
	[[ $output == *"declare -A"* ]] || return 1
	run _chk $'#!/bin/bash\n< input mapfile values'
	[ "$status" -eq 1 ] || return 1
	[[ $output == *"mapfile / readarray (bash 4.0)"* ]] || return 1
	run _chk $'#!/bin/bash\n2>log readarray values'
	[ "$status" -eq 1 ] || return 1
	[[ $output == *"readarray (bash 4.0)"* ]]
}

@test "backtick substitution is a command boundary: legacy backtick-wrapped features flag (#2649 backup review)" {
	run _chk $'#!/bin/bash\nn=`declare -A seen; echo "${#seen[@]}"`'
	[ "$status" -eq 1 ] || return 1
	[[ $output == *"declare -A"* ]] || return 1
	run _chk $'#!/bin/bash\narr=`mapfile -t a < f; echo done`'
	[ "$status" -eq 1 ] || return 1
	[[ $output == *"mapfile / readarray (bash 4.0)"* ]]
}

@test "CRLF shebang does not disable the gate (#2649 backup review)" {
	run _chk $'#!/bin/bash\r\ndeclare -A m'
	[ "$status" -eq 1 ] || return 1
	[[ $output == *"declare -A"* ]]
}

@test "negated commands flag: if ! mapfile ... and bare ! declare (#2649 r2)" {
	run _chk $'#!/bin/bash\nif ! mapfile -d "" items < input; then :; fi'
	[ "$status" -eq 1 ] || return 1
	[[ $output == *"mapfile -d"* ]] || return 1
	run _chk $'#!/bin/bash\n! declare -A m'
	[ "$status" -eq 1 ] || return 1
	[[ $output == *"declare -A"* ]]
}

@test "declare -A flags (bash 4.0)" {
	run _chk $'#!/bin/bash\ndeclare -A map'
	[ "$status" -eq 1 ]
	[[ $output == *"declare -A"* ]]
}

@test "bare readarray flags (bash 4.0)" {
	run _chk $'#!/bin/bash\nreadarray -t arr < input.txt'
	[ "$status" -eq 1 ]
	[[ $output == *"readarray (bash 4.0)"* ]]
}

@test "case transform in CODE flags" {
	run _chk $'#!/bin/bash\necho "${name^^}"'
	[ "$status" -eq 1 ]
	[[ $output == *"case transforms"* ]]
}

@test "case transform in a COMMENT only does NOT flag (#2645 fix)" {
	run _chk $'#!/bin/bash\n# Lowercase via tr for 3.2 compat - ${var,,} is bash 4+.\nlower=$(printf %s "$v" | tr A-Z a-z)'
	[ "$status" -eq 0 ]
}

@test "globstar mention in a COMMENT only does NOT flag (#2645 fix)" {
	run _chk $'#!/bin/bash\n# avoid shopt -s globstar here; find(1) instead\nfind . -name "*.sh"'
	[ "$status" -eq 0 ]
}

@test "&>> in CODE flags" {
	run _chk $'#!/bin/bash\ncmd &>>log.txt'
	[ "$status" -eq 1 ]
	[[ $output == *"&>>"* ]]
}

@test ";& case fall-through flags as a PARSE error class (#2645 new)" {
	run _chk $'#!/bin/bash\ncase $x in\na) echo a ;&\nb) echo b ;;\nesac'
	[ "$status" -eq 1 ]
	[[ $output == *"PARSE error"* ]]
}

@test ";;& case terminator flags (#2645 new)" {
	run _chk $'#!/bin/bash\ncase $x in\na) echo a ;;&\nb) echo b ;;\nesac'
	[ "$status" -eq 1 ]
	[[ $output == *";;&"* ]]
}

@test "legal 3.2 lookalikes do not flag: spaced semicolon-ampersand and 2>&1" {
	run _chk $'#!/bin/bash\n(sleep 1; echo x) & wait\ncmd 2>&1 | tee log'
	[ "$status" -eq 0 ]
}

@test "coproc flags (#2645 new)" {
	run _chk $'#!/bin/bash\ncoproc mycop { cat; }'
	[ "$status" -eq 1 ]
	[[ $output == *"coproc"* ]]
}

@test "declare -g flags (#2645 new, bash 4.2)" {
	run _chk $'#!/bin/bash\nf() { declare -g shared=1; }'
	[ "$status" -eq 1 ]
	[[ $output == *"declare -g"* ]]
}

@test "local -n nameref flags while local -i n=5 stays clean (#2645 new)" {
	run _chk $'#!/bin/bash\nf() { local -n ref=$1; }'
	[ "$status" -eq 1 ]
	[[ $output == *"nameref"* ]] || return 1
	run _chk $'#!/bin/bash\nf() { local -i n=5; echo "$n"; }'
	[ "$status" -eq 0 ]
}

@test "a bash-4 flag in a LATER option cluster flags: -r -A, -x -g, -r -n (consumer#1199)" {
	# The -A/-g/-n rules only read the FIRST cluster after the builtin, so
	# one harmless flag in front (`declare -r -A m`) walked past all three.
	# Every line below is an `invalid option` error on bash 3.2.
	local c
	for c in 'declare -r -A m' 'typeset -i -A m' 'declare +x -A m' 'f() { local -r -A m; }'; do
		run _chk "#!/bin/bash"$'\n'"$c"
		[ "$status" -eq 1 ] || {
			echo "not flagged: $c"
			return 1
		}
		assert_output_contains "declare -A" || return 1
	done
	for c in 'declare -x -g v=1' 'typeset -r -g v=1' 'f() { local -x -g v=1; }'; do
		run _chk "#!/bin/bash"$'\n'"$c"
		[ "$status" -eq 1 ] || {
			echo "not flagged: $c"
			return 1
		}
		assert_output_contains "declare -g" || return 1
	done
	for c in 'declare -r -n ref=x' 'f() { local -r -n ref=$1; }' 'typeset -x -rn ref=x'; do
		run _chk "#!/bin/bash"$'\n'"$c"
		[ "$status" -eq 1 ] || {
			echo "not flagged: $c"
			return 1
		}
		assert_output_contains "nameref" || return 1
	done
}

@test "local -A and local -g flag like their declare forms (consumer#1199)" {
	# `local` takes declare's options; bash 5 accepts both, 3.2 rejects
	# both as invalid options. Only the -n rule listed `local` before.
	run _chk $'#!/bin/bash\nf() { local -A m; }'
	[ "$status" -eq 1 ] || return 1
	assert_output_contains "declare -A" || return 1
	run _chk $'#!/bin/bash\nf() { local -g v=1; }'
	[ "$status" -eq 1 ] || return 1
	assert_output_contains "declare -g"
}

@test "later-cluster scan adds no false positives: flag letters as names or inside values (consumer#1199)" {
	# Only a contiguous run of option words after the builtin is read. A
	# variable that happens to be named A/g/n, flag text inside a quoted
	# value, and option-looking array elements all stay clean — each of
	# these parses and runs on bash 3.2.
	run _chk $'#!/bin/bash\ndeclare -r A=1\ndeclare -x g=1\ntypeset -i -r A\ndeclare -r msg="use -A, -g or -n"\necho "declare -r -A m"\nf() { local -r n=1; local -a opts=(-n -g -A); }'
	[ "$status" -eq 0 ] || return 1
	[ -z "$output" ]
}

@test "negative subscript arr[-1] flags while positional-default stays clean (#2645 new)" {
	run _chk $'#!/bin/bash\nlast=${arr[-1]}'
	[ "$status" -eq 1 ]
	[[ $output == *"negative array subscripts"* ]] || return 1
	run _chk $'#!/bin/bash\narg=${1:-default}\nn=${#arr[@]}'
	[ "$status" -eq 0 ]
}

@test "var-at-Q parameter transform flags (#2645 new)" {
	run _chk $'#!/bin/bash\nprintf %s "${v@Q}"'
	[ "$status" -eq 1 ]
	[[ $output == *"parameter transforms"* ]]
}

@test "inline function body is not a blind spot for declare -A (#2645)" {
	run _chk $'#!/bin/bash\nf() { declare -A m; }'
	[ "$status" -eq 1 ]
	[[ $output == *"declare -A"* ]]
}

@test "valid waiver with reason suppresses exactly that detector (#2645)" {
	run _chk $'#!/bin/bash\n# bash4-waiver: globstar — guarded with || true, degradation documented\nshopt -s globstar 2>/dev/null || true'
	[ "$status" -eq 0 ]
}

@test "waiver does not leak to other detectors" {
	run _chk $'#!/bin/bash\n# bash4-waiver: globstar — guarded here\nshopt -s globstar 2>/dev/null || true\ndeclare -A m'
	[ "$status" -eq 1 ]
	[[ $output == *"declare -A"* ]] || return 1
	[[ $output != *"globstar (bash 4.0)"* ]]
}

@test "reasonless waiver does NOT suppress and is itself reported (#2645)" {
	run _chk $'#!/bin/bash\n# bash4-waiver: globstar\nshopt -s globstar || true'
	[ "$status" -eq 1 ]
	[[ $output == *"shopt -s globstar"* ]] || return 1
	[[ $output == *"NO reason"* ]]
}

@test "unknown waiver key is reported as malformed (#2645)" {
	run _chk $'#!/bin/bash\n# bash4-waiver: globbstar — typo key\necho ok'
	[ "$status" -eq 1 ]
	[[ $output == *"unknown bash4-waiver key"* ]]
}

@test "keyword-prefixed one-liners flag: do/then forms are not a blind spot (#2645 r1)" {
	# Probed fail-open hole: do/then sat between the delimiter and the
	# builtin, so `for ...; do readarray ...` sailed through both gates —
	# the anchor regression class in its most common compact shape.
	run _chk $'#!/bin/bash\nfor f in a b; do readarray -t x <"$f"; done'
	[ "$status" -eq 1 ] || return 1
	[[ $output == *"readarray"* ]] || return 1
	run _chk $'#!/bin/bash\nwhile :; do mapfile -d "" x; done'
	[ "$status" -eq 1 ] || return 1
	[[ $output == *"mapfile -d"* ]] || return 1
	run _chk $'#!/bin/bash\nif declare -A m; then :; fi'
	[ "$status" -eq 1 ] || return 1
	[[ $output == *"declare -A"* ]]
}

@test "grep tool error is a BLOCK, not a clean bill (#2645 r1 fail-closed)" {
	# A grep that errors (rc 2) must not read as "no features found". The
	# override is visible to run's subshell; every detector then errors and
	# the accumulated _B4_TOOL_ERR turns into a BLOCK.
	# shellcheck disable=SC2317,SC2329  # invoked indirectly inside run subshell
	grep() { return 2; }
	run _chk $'#!/bin/bash\necho ok'
	unset -f grep
	[ "$status" -eq 1 ] || return 1
	[[ $output == *"detector errored; failing closed"* ]]
}

@test "sed comment-strip failure is a BLOCK (#2645 r1 fail-closed)" {
	# sed failing would disable ALL detectors at once — the widest silent
	# blast radius; must fail closed.
	# shellcheck disable=SC2317,SC2329  # invoked indirectly inside run subshell
	sed() { return 1; }
	run _chk $'#!/bin/bash\necho ok'
	unset -f sed
	[ "$status" -eq 1 ] || return 1
	[[ $output == *"comment-strip failed"* ]]
}

@test "exempt_path is exactly one file wide: the detector lib in any layout (#2645 r1)" {
	run bash4_features_exempt_path "_lib/bash4-features-check.sh"
	[ "$status" -eq 0 ]
	run bash4_features_exempt_path ".claude/_lib/bash4-features-check.sh"
	[ "$status" -eq 0 ]
	run bash4_features_exempt_path "pre-commit-hooks/bash4-features-check.sh"
	[ "$status" -eq 1 ]
	run bash4_features_exempt_path "skills/_lib/skill-common.sh"
	[ "$status" -eq 1 ]
}

@test "execution proof: ;& is a hard parse error under a real bash 3.2" {
	/bin/bash --version 2>/dev/null | head -1 | grep -q ' 3\.' ||
		skip "pending #2642 — /bin/bash here is not 3.x; the dual-version execution gate rides that issue"
	run /bin/bash -n -c $'case x in\nx) echo a ;&\nesac'
	[ "$status" -ne 0 ] || return 1
	[[ $output == *"syntax error"* ]]
}

@test "compact terminators flag: echo x;& and :;& without leading space (#2645 r2)" {
	run _chk $'#!/bin/bash\ncase $x in\na) echo x;&\nb) echo b ;;\nesac'
	[ "$status" -eq 1 ] || return 1
	[[ $output == *"PARSE error"* ]] || return 1
	run _chk $'#!/bin/bash\ncase $y in\na) :;&\nb) : ;;\nesac'
	[ "$status" -eq 1 ] || return 1
	[[ $output == *"PARSE error"* ]]
}

# #2652 dogfood: run the check under the COMMIT GATE's shell contract —
# pre-commit-hooks/bash4-features-check.sh sets `set -euo pipefail`, and
# the SIGPIPE class this pins only exists under pipefail (the write-guard
# runs `set -u` only and never surfaced it; the bats harness does not set
# pipefail either, which is exactly how the bug hid from a plain _chk
# call). Content travels via a temp FILE, not argv — Linux caps a single
# exec argument at MAX_ARG_STRLEN (~128KB), so a ~350KB argv would E2BIG
# on any Linux runner (phase1 test-analysis).
_chk_pipefail() {
	printf '%s' "$1" >"$BATS_TEST_TMPDIR/pf-content" || return 1
	run bash -c 'set -euo pipefail; . "$1"; bash4_features_check_content chk.sh "$(cat "$2")"' _ \
		"${BATS_TEST_DIRNAME}/../../../_lib/bash4-features-check.sh" \
		"$BATS_TEST_TMPDIR/pf-content"
}

# _big_body <shebang> [early-line] [tail-line] — ~350KB of content with a
# feature optionally placed before or after the buffer-pressure filler.
# One home for the 10000-line constant (phase1 simplifier).
_big_body() {
	awk -v sb="$1" -v early="${2:-}" -v tl="${3:-}" \
		'BEGIN{print sb; if (early != "") print early; for (i = 0; i < 10000; i++) print "echo filler line for buffer pressure"; if (tl != "") print tl}'
}

@test "large content does not SIGPIPE shebang extraction into a spurious BLOCK" {
	# `printf | head -1` under the commit gate's pipefail broke on blobs
	# past the pipe buffer; a ~350KB safe-shebang file must pass.
	local big
	big=$(_big_body '#!/usr/bin/env bash')
	_chk_pipefail "$big"
	[ "$status" -eq 0 ] || return 1
	[[ $output != *'cannot extract shebang'* ]]
}

@test "large bin-bash content still detects its bash-4 feature at the tail" {
	local big
	big=$(_big_body '#!/bin/bash' '' 'declare -A m=()')
	_chk_pipefail "$big"
	[ "$status" -eq 1 ] || return 1
	[[ $output == *'declare -A'* ]]
}

@test "feature EARLY in large content is a finding, not a detector error" {
	# The same SIGPIPE class one function over (#2652 phase1,
	# live-probed): grep -Eq exits on its first match, so an EARLY match
	# SIGPIPE'd _b4_hit's printf and the rc-141 fail-closed turned a
	# real finding into 'detector errored'. The tail-placement test
	# above cannot catch this — grep reaches EOF there.
	local big
	big=$(_big_body '#!/bin/bash' 'declare -A m=()')
	_chk_pipefail "$big"
	[ "$status" -eq 1 ] || return 1
	[[ $output == *'declare -A'* ]] || return 1
	[[ $output != *'detector errored'* ]]
}

# ---- quoted text and trailing comments are not code (#2645) ----------------
#
# Each of the six features the issue names flags in code, and none flags when
# the same text sits in a string, a comment (whole-line or trailing), an email
# address or a URL. The quoted forms used to flag: `;&` in any quotes, and
# ${v@Q} / ${a[-1]} in single quotes, where nothing expands.

_b4_feature_code() { # $1 = feature key → one line of code that uses it
	case "$1" in
	fallthrough) printf '%s' 'case $x in a) echo a ;& b) echo b ;; esac' ;;
	fallthrough2) printf '%s' 'case $x in a) echo a ;;& b) echo b ;; esac' ;;
	coproc) printf '%s' 'coproc cat' ;;
	nameref) printf '%s' 'f() { local -n ref=$1; }' ;;
	transform) printf '%s' 'echo "${v@Q}"' ;;
	negsub) printf '%s' 'echo "${a[-1]}"' ;;
	esac
}

@test "#2645: each named feature flags in code" {
	local k
	for k in fallthrough fallthrough2 coproc nameref transform negsub; do
		run _chk "#!/bin/bash"$'\n'"$(_b4_feature_code "$k")"
		[ "$status" -eq 1 ] || {
			echo "$k in code did not flag: $output"
			return 1
		}
	done
}

@test "#2645: none flags inside a string, double- or single-quoted" {
	local line
	while IFS= read -r line; do
		[ -n "$line" ] || continue
		run _chk "#!/bin/bash"$'\n'"$line"
		[ "$status" -eq 0 ] || {
			echo "a string false-positived: $line → $output"
			return 1
		}
	done <<'LINES'
echo "a ;& b"
echo 'a ;;& b'
echo "run coproc cat"
msg='coproc x'
echo "use local -n ref"
echo 'declare -n x'
echo 'value ${v@Q}'
echo 'last ${a[-1]}'
LINES
}

@test "#2645: none flags in a comment, whole-line or trailing" {
	local line
	while IFS= read -r line; do
		[ -n "$line" ] || continue
		run _chk "#!/bin/bash"$'\n'"$line"
		[ "$status" -eq 0 ] || {
			echo "a comment false-positived: $line → $output"
			return 1
		}
	done <<'LINES'
# use ;& to fall through
# ;;& tests the next pattern
# coproc is bash 4
# local -n is bash 4.3
# ${v@Q} quotes
# ${a[-1]} is the last
echo hi # ;& falls through
true # ;;& too
true # coproc cat
true # local -n ref
true # ${v@Q} and ${a[-1]}
LINES
}

@test "#2645: none flags in an email address or a URL" {
	local line
	while IFS= read -r line; do
		[ -n "$line" ] || continue
		run _chk "#!/bin/bash"$'\n'"$line"
		[ "$status" -eq 0 ] || {
			echo "an email or URL false-positived: $line → $output"
			return 1
		}
	done <<'LINES'
echo "mail admin@Qhost.example"
echo "${user}@Example.com"
git config user.email t@n.example
curl "https://h.example/p?a=1;&b=2"
curl "https://h.example/p?a=1;& b=2"
curl 'https://h.example/q?x=1;;& y=2'
curl "https://h.example/x[-1]"
curl "https://h.example/${v}@Q"
curl "https://h.example/coproc"
curl "https://h.example/local -n"
LINES
}

@test "#2645: a feature next to a quoted string still flags" {
	run _chk $'#!/bin/bash\necho "a b" ; case $x in a) echo a ;& b) echo b ;; esac'
	[ "$status" -eq 1 ] || return 1
	run _chk $'#!/bin/bash\necho \'${v@Q}\' "${a[-1]}"'
	[ "$status" -eq 1 ] || return 1
	assert_output_contains "negative array subscripts" || return 1
}

# ---- the shebang contract: declared and guarded bash 4 (#2645 item 3) ---------

_b4_guarded() { # $1 = shebang, $2 = declaration line ("" for none), $3 = the line(s) before the code
	printf '%s\n' "$1"
	[ -z "$2" ] || printf '%s\n' "$2"
	printf '%s\n' 'set -euo pipefail'
	[ -z "$3" ] || printf '%s\n' "$3"
	printf '%s\n' 'declare -A m=()' 'echo "${#m[@]}"'
}
_B4_GUARD_LINE='. "$(dirname "${BASH_SOURCE[0]}")/../_lib/require-bash4.sh"'
_B4_DECL='# bash4-required: associative arrays index the cache by key'

@test "#2645: a bash4-required declaration with the guard as its first command is accepted" {
	local sb
	for sb in '#!/usr/bin/env bash' '#!/bin/bash'; do
		run _chk "$(_b4_guarded "$sb" "$_B4_DECL" "$_B4_GUARD_LINE")"
		[ "$status" -eq 0 ] || {
			echo "a declared, guarded file ($sb) was refused: $output"
			return 1
		}
	done
}

@test "#2645: a declaration without the guard is refused" {
	run _chk "$(_b4_guarded '#!/usr/bin/env bash' "$_B4_DECL" '')"
	[ "$status" -eq 1 ] || {
		echo "a declaration with no guard was accepted: $output"
		return 1
	}
	assert_output_contains "does not source _lib/require-bash4.sh" || return 1
}

@test "#2645: the guard must come first: a command before it is refused" {
	run _chk "$(_b4_guarded '#!/usr/bin/env bash' "$_B4_DECL" "echo starting"$'\n'"$_B4_GUARD_LINE")"
	[ "$status" -eq 1 ] || {
		echo "a guard after another command was accepted: $output"
		return 1
	}
	assert_output_contains "does not source _lib/require-bash4.sh" || return 1
}

@test "#2645: the guard without a declaration does not allow bash 4" {
	run _chk "$(_b4_guarded '#!/usr/bin/env bash' '' "$_B4_GUARD_LINE")"
	[ "$status" -eq 1 ] || {
		echo "a guard without the declaration allowed bash 4: $output"
		return 1
	}
	assert_output_contains "declare -A" || return 1
	# A reasonless declaration is no declaration.
	run _chk "$(_b4_guarded '#!/usr/bin/env bash' '# bash4-required:' "$_B4_GUARD_LINE")"
	[ "$status" -eq 1 ] || return 1
}

@test "#2645: require-bash4.sh stops a too-old bash with a clear message and lets a new enough one through" {
	# Always run, on any machine (CR on #2709): BASH_VERSINFO is read-only, so
	# copies of the guard with the threshold moved make the running bash
	# "too old" and "new enough" in turn, whatever version it is.
	local guard sh v
	guard="${BATS_TEST_DIRNAME}/../../../_lib/require-bash4.sh"
	grep -q -- '-lt 4 ]' "$guard" || {
		echo "the guard's threshold is not where this test moves it"
		return 1
	}
	sed 's/-lt 4 ]/-lt 99 ]/' "$guard" >"$BATS_TEST_TMPDIR/too-old.sh"
	sed 's/-lt 4 ]/-lt 0 ]/' "$guard" >"$BATS_TEST_TMPDIR/new-enough.sh"
	run bash -c '. "$1"; echo REACHED' _ "$BATS_TEST_TMPDIR/too-old.sh"
	[ "$status" -ne 0 ] || {
		echo "the too-old branch let the script go on: $output"
		return 1
	}
	assert_output_contains "needs bash 4+" || return 1
	assert_output_contains "brew install bash" || return 1
	assert_output_lacks "REACHED" || return 1
	run bash -c '. "$1"; echo REACHED' _ "$BATS_TEST_TMPDIR/new-enough.sh"
	[ "$status" -eq 0 ] || {
		echo "the new-enough branch stopped the script: $output"
		return 1
	}
	assert_output_contains "REACHED" || return 1
	# And the real guard against each real bash this machine has.
	for sh in /bin/bash /opt/homebrew/bin/bash /usr/local/bin/bash; do
		[ -x "$sh" ] || continue
		v=$("$sh" -c 'echo "${BASH_VERSINFO[0]}"') || continue
		run "$sh" -c '. "$1"; echo REACHED' _ "$guard"
		if [ "$v" -lt 4 ]; then
			[ "$status" -ne 0 ] || return 1
			assert_output_contains "needs bash 4+" || return 1
		else
			[ "$status" -eq 0 ] || return 1
			assert_output_contains "REACHED" || return 1
		fi
	done
}

# ---- (CR on #2709) the shebang parser, the guard check, ANSI-C strings -------

_chk_bounded() { # $1 = content; the check in a fresh set -u bash, killed after 10s
	run bash -c '
		set -u
		. "$1"
		( bash4_features_check_content fixture.sh "$2" ) &
		p=$!
		for _ in $(seq 1 100); do
			kill -0 "$p" 2>/dev/null || break
			sleep 0.1
		done
		if kill -0 "$p" 2>/dev/null; then
			kill "$p"
			echo HUNG
			exit 124
		fi
		wait "$p"
	' _ "$LIB" "$1"
}

@test "#2709: a malformed env shebang neither hangs nor aborts under set -u" {
	local sb
	for sb in '#!/usr/bin/env -u' '#!/usr/bin/env -C' '#!' '#!/usr/bin/env'; do
		_chk_bounded "$sb"$'\ndeclare -A m'
		[ "$status" -eq 0 ] || {
			echo "'$sb' gave $status (124 = hung): $output"
			return 1
		}
	done
}

@test "#2709: only a real source of _lib/require-bash4.sh counts as the guard" {
	local decl='# bash4-required: associative arrays index the cache by key' line
	while IFS= read -r line; do
		[ -n "$line" ] || continue
		run _chk "$(_b4_guarded '#!/usr/bin/env bash' "$decl" "$line")"
		[ "$status" -eq 1 ] || {
			echo "a mention passed as the guard: $line → $output"
			return 1
		}
	done <<'LINES'
. ./other.sh # require-bash4.sh
source "$x" || true; echo _lib/require-bash4.sh
. ../_lib/require-bash4.sh.bak
. ../_lib/require-bash4.sh && echo more
source ./other.sh _lib/require-bash4.sh
. "$(dirname "$0")/other.sh" ../_lib/require-bash4.sh
LINES
	run _chk "$(_b4_guarded '#!/usr/bin/env bash' "$decl" "$_B4_GUARD_LINE # the guard")"
	[ "$status" -eq 0 ] || {
		echo "the real guard with a trailing comment was refused: $output"
		return 1
	}
}

@test "#2709: an escaped quote in an ANSI-C string does not hide a feature after it" {
	run _chk $'#!/bin/bash\nx=$\'\\\'\'; case $y in a) echo a ;& b) :;; esac'
	[ "$status" -eq 1 ] || {
		echo "the ;& after an ANSI-C string was hidden: $output"
		return 1
	}
	assert_output_contains ";& / ;;&" || return 1
	run _chk $'#!/bin/bash\nmsg=$\'it\\\'s ;& here\''
	[ "$status" -eq 0 ] || {
		echo "a ;& inside an ANSI-C string flagged: $output"
		return 1
	}
}

@test "#2709: a .sh file with no shebang, a sourced helper, is held to bash 3.2 too" {
	run _chk $'# a sourced helper\ndeclare -A m=()'
	[ "$status" -eq 1 ] || {
		echo "a shebang-less helper with declare -A passed: $output"
		return 1
	}
	run _chk $'# a sourced helper\nhelper() { echo "$1"; }'
	[ "$status" -eq 0 ] || return 1
}

@test "#2709: an env -S shebang with the program attached is still a bash shebang" {
	run bash4_features_unsafe_shebang '#!/usr/bin/env -Sbash -e'
	[ "$status" -eq 0 ] || {
		echo "-Sbash was not read as bash"
		return 1
	}
	run bash4_features_unsafe_shebang '#!/usr/bin/env -Spython3'
	[ "$status" -eq 1 ] || return 1
	run _chk $'#!/usr/bin/env -Sbash -e\ndeclare -A m=()'
	[ "$status" -eq 1 ] || {
		echo "a -Sbash file with declare -A passed: $output"
		return 1
	}
}

@test "#2709: quotes nested in a command substitution cannot hide a feature on that line" {
	run _chk $'#!/bin/bash\nx="$(echo "a\'")" ; echo ${y^^}'
	[ "$status" -eq 1 ] || {
		echo "the case transform after a nested-quote substitution was hidden: $output"
		return 1
	}
	assert_output_contains "case transforms" || return 1
}

@test "#2709: options inside an attached -S string keep parsing: env -S-i bash is bash" {
	run bash4_features_unsafe_shebang '#!/usr/bin/env -S-i bash'
	[ "$status" -eq 0 ] || {
		echo "-S-i bash was not read as bash"
		return 1
	}
	run bash4_features_unsafe_shebang '#!/usr/bin/env -Sbash -e'
	[ "$status" -eq 0 ] || return 1
	run bash4_features_unsafe_shebang '#!/usr/bin/env -Spython3'
	[ "$status" -eq 1 ] || return 1
	run _chk $'#!/usr/bin/env -S-i bash\ndeclare -A m=()'
	[ "$status" -eq 1 ] || {
		echo "an env -S-i bash file with declare -A passed: $output"
		return 1
	}
}

@test "#2709: a quoted guard path holding a space is one operand" {
	run _chk "$(_b4_guarded '#!/usr/bin/env bash' "$_B4_DECL" '. "/tmp/work tree/_lib/require-bash4.sh"')"
	[ "$status" -eq 0 ] || {
		echo "a quoted guard path with a space was refused: $output"
		return 1
	}
	run _chk "$(_b4_guarded '#!/usr/bin/env bash' "$_B4_DECL" 'source ./other.sh _lib/require-bash4.sh')"
	[ "$status" -eq 1 ] || return 1
}

@test "#2709: a substitution in a comment or a single-quoted string is not active shell text" {
	run _chk $'#!/bin/bash\necho ok # avoid `${v^^}` on bash 3.2'
	[ "$status" -eq 0 ] || {
		echo "a backquote in a comment made the comment text scan as code: $output"
		return 1
	}
	run _chk $'#!/bin/bash\necho \'$(not run) `nor this` ${v^^}\' ; echo ok'
	[ "$status" -eq 0 ] || {
		echo "a substitution in single quotes made the string scan as code: $output"
		return 1
	}
	# A real one still leaves the line untouched: fail closed.
	run _chk $'#!/bin/bash\nx=`date`; echo ${y^^}'
	[ "$status" -eq 1 ] || return 1
}
