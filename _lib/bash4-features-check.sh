#!/bin/bash
set -u
# v4.24-P (#603) — shared detector for bash 4.0+ features in shell scripts.
# Used by:
#   - .claude/pre-commit-hooks/bash4-features-check.sh (commit gate)
#   - .claude/hooks/bash4-features-write-guard.sh (PreToolUse Write/Edit/MultiEdit gate)
#
# Rule (#2645, the shebang contract): EVERY bash file must run on bash 3.2,
# whatever its shebang. On stock macOS both /bin/bash and
# `#!/usr/bin/env bash` resolve to 3.2, and a consumer runs these files
# there, so `#!/usr/bin/env bash` and `#!/opt/homebrew/bin/bash` are no
# longer exemptions: a bash 4.0+ feature in any bash file is REFUSED. The one
# way to use bash 4 is to declare it, `# bash4-required: <reason>`, AND to
# source _lib/require-bash4.sh as the file's first command (only `set` lines
# may come before it), so bash 3.2 stops with a clear message before it ever
# parses the bash-4 code. A declaration without that guard is refused.
# Also refused, independent of any feature match (#2645 r1): a malformed or
# unknown-key `# bash4-waiver:`, and any internal tool failure
# (head/sed/grep/awk) — the detectors fail CLOSED, never toward a clean bill
# they cannot vouch for.
#
# Anchor case: CR autofix introduced `mapfile -d ''` into phase1-launcher.sh
# v4.24-R cycle — silently failed, caused phantom test skips, ~15min debug.
#
# Detected features (bash-4+):
#   mapfile -d, readarray -d         — bash 4.4
#   shopt -s globstar                — bash 4.0
#   declare/typeset/local -A         — bash 4.0 (assoc arrays)
#   ${var^^}, ${var,,}, ${var^}, ${var,}  — bash 4.0 (case transforms)
#   &>>                               — bash 4.0 (append both streams)
#   mapfile / readarray builtins     — bash 4.0 (any form)
#   ;& and ;;& case terminators      — bash 4.0 (PARSE error on 3.2)
#   coproc                            — bash 4.0
#   declare/typeset/local -g         — bash 4.2
#   declare/typeset/local -n nameref — bash 4.3
#   ${arr[-1]} negative subscripts   — bash 4.3
#   ${var@Q} parameter transforms    — bash 4.4+ (@Q @E @P @A @K @a @k @U @u @L)
#
# All detectors scan COMMENT-STRIPPED content (whole comment lines removed):
# prose like `# ${var,,} is bash 4+` must not flag a file that deliberately
# AVOIDS the feature (#2645 — three shipped files false-positived exactly
# this way). Limitation, accepted: an inline TRAILING comment on a code line
# can still false-positive; keep feature mentions on their own comment line.
#
# SCOPE (#2645 r1 security-review): this is a LEXICAL gate targeting
# accidental/autofix regressions. Deliberate evasion — line-continuation
# splits (`declare \` + `-A`), eval/indirection, variable-built flags — is
# out of scope; no line-regex can hold that door, and a deliberate attacker
# has strictly easier paths any such gate misses. (Common LEGITIMATE
# prefixes are in scope: builtin/command/time joined the _B4_PRE chain in
# CR round 3 — `builtin declare -A` is an accidental shape, not evasion.)
#
# Args: $1 = display-name, $2 = content.
# Returns 0 if safe, 1 if refused (emits BLOCK message on stderr).

# Waiver keys — ONE definition (#2645 r1). The per-detector suppression
# calls, the membership validation, and the unknown-key error text all read
# this constant; adding a detector means adding its key HERE and nowhere
# else. Keys follow the bash-manual term for the feature (declare-A,
# declare-g, nameref, fallthrough, ...) and MUST stay [A-Za-z-] — they
# interpolate unescaped into a grep -E pattern in _b4_waived.
_B4_WAIVER_KEYS="mapfile-d globstar declare-A case-transform readarray append-redirect fallthrough coproc declare-g nameref neg-subscript param-transform"

# _b4_waived <content> <key> — rc 0 when <content> carries a VALID waiver
# comment for <key>: `# bash4-waiver: <key> <reason containing a letter>`.
# A reasonless or unknown-key waiver does NOT suppress — the caller's
# post-scan reports it as a finding. Waivers are FILE-scoped by design:
# comment-stripping precedes any line tracking, so a next-line disable
# convention is not available here — waive only narrowly-reasoned,
# guarded uses, and expect review to hold the line.
_b4_waived() {
	printf '%s' "${1:-}" | grep -Eq "^[[:space:]]*#[[:space:]]*bash4-waiver:[[:space:]]*${2}[[:space:]]+[^[:space:]].*[A-Za-z]"
}

# bash4_features_exempt_path <path> — rc 0 ONLY for the detector lib itself
# (this file): its source necessarily contains the feature regexes, so it
# self-matches. The exemption is exactly one file wide (#2645 r1 — narrowed
# from a blanket _lib/ carve-out: sourced libs execute under the CALLER's
# bash, so a bash-4 feature in any other lib breaks every 3.2 caller; those
# use per-key waivers instead). Shared by both front-end gates so the scope
# predicate has one home (they drifted once before — v4.24-Q2 #609).
bash4_features_exempt_path() {
	case "${1:-}" in
	_lib/bash4-features-check.sh | */_lib/bash4-features-check.sh) return 0 ;;
	esac
	return 1
}

# bash4_features_skip_basename <path> — rc 0 for `_*.sh` basenames. This is
# the PRE-EXISTING scope carve-out both front-end gates apply, held here so
# it cannot drift between them (#2645 r1 simplifier; same in-lib pattern as
# bash-safety-check's carve-out). Retained for continuity, NOT because
# sourced code is safe on 3.2 (it is not — sourced libs execute under the
# caller's bash). Narrowing it is deliberately out of #2645's scope; until
# then, underscore-named libs are the one unscanned class.
bash4_features_skip_basename() {
	case "$(basename "${1:-}")" in
	_*.sh) return 0 ;;
	esac
	return 1
}

# bash4_features_unsafe_shebang <first-line> — rc 0 when the line names a
# bash interpreter by any path: `#!/bin/bash`, `#!/opt/homebrew/bin/bash`,
# `#!/usr/bin/env bash`, `#!/usr/bin/env -S bash -e`. Each of them is held to
# bash 3.2 (#2645, the shebang contract): `env bash` resolves through PATH,
# which on stock macOS finds /bin/bash 3.2, so no bash shebang is "safe". A
# non-bash interpreter (sh, bats, python) is out of scope. ONE definition,
# shared by the lib's own scan and both gates (#2645 r1 simplifier).
bash4_features_unsafe_shebang() {
	# Whitespace-robust (CR #2649): `#! /bin/bash`, tab-separated args and
	# trailing blanks are the same interpreter. CRLF checkout (backup review
	# #2649): a trailing CR on the last token is stripped first.
	local _b4_line="${1:-}"
	_b4_line="${_b4_line%$'\r'}"
	case "$_b4_line" in
	"#!"*) ;;
	*) return 1 ;;
	esac
	# shellcheck disable=SC2086  # deliberate word-split: interpreter, then its args
	set -- ${_b4_line#"#!"}
	local _b4_arg=${1:-}
	case "${_b4_arg##*/}" in
	bash) return 0 ;;
	env)
		shift
		# env's own options and NAME=value assignments come before the
		# program; -u and -C/-P take an argument. A malformed line (`env -u`
		# with nothing after it, or `env` alone) must end the loop and must
		# not trip set -u (CR on #2709): it names no bash.
		while [ "$#" -gt 0 ]; do
			case "$1" in
			-u | -C | -P)
				[ "$#" -ge 2 ] || return 1
				shift 2
				;;
			-S?*)
				# Text attached to -S is env's split string: options or the
				# program, `-Sbash -e` or `-S-i bash`. Put its words back in
				# the list and keep parsing (CR on #2709).
				_b4_arg=${1#-S}
				shift
				# shellcheck disable=SC2086  # deliberate word-split of env -S text
				set -- $_b4_arg "$@"
				;;
			-* | *=*) shift ;;
			*) break ;;
			esac
		done
		_b4_arg=${1:-}
		[ "${_b4_arg##*/}" = bash ] && return 0
		;;
	esac
	return 1
}

# _b4_declared <content> — rc 0 when the file declares bash 4 on purpose:
# `# bash4-required: <reason containing a letter>` (#2645).
_b4_declared() {
	grep -Eq '^[[:space:]]*#[[:space:]]*bash4-required:[[:space:]]*[^[:space:]].*[A-Za-z]' <<<"${1:-}"
}

# _b4_guard_first <content> — rc 0 when the file's first command, after the
# shebang, blank and comment lines and `set` lines, sources
# _lib/require-bash4.sh: then bash 3.2 stops there, before it parses any
# bash-4 code below (#2645).
_b4_guard_first() {
	# The command must be `.` or `source` with ONE operand, and that operand,
	# the file bash sources, must be a path ending in _lib/require-bash4.sh
	# (an optional closing quote allowed). A trailing comment is cut first; no
	# `;`, `&` or `|` may appear. `$(...)` substitutions in the path (the
	# usual `$(dirname ...)`) are set aside before the operand is split on
	# blanks, so a second word means the guard is only an ARGUMENT, as in
	# `source ./other.sh _lib/require-bash4.sh`. A mention elsewhere, or a
	# `.bak` copy, is not the guard either (CR on #2709).
	awk '
		NR == 1 && /^#!/ { next }
		/^[ \t]*$/ || /^[ \t]*#/ || /^[ \t]*set[ \t]/ { next }
		{
			line = $0
			sub(/[ \t]+#.*$/, "", line)
			sub(/[ \t]+$/, "", line)
			found = 0
			if (line ~ /^[ \t]*(\.|source)[ \t]+/ && line !~ /[;&|]/) {
				op = line
				sub(/^[ \t]*(\.|source)[ \t]+/, "", op)
				gsub(/\$\([^)]*\)/, "", op)
				# One shell word: blanks inside quotes do not split it
				# (`. "/a b/_lib/require-bash4.sh"`); outside they do.
				words = op
				gsub(/"[^"]*"/, "Q", words)
				gsub(/\047[^\047]*\047/, "Q", words)
				found = (words !~ /[ \t]/ && op ~ /_lib\/require-bash4\.sh["\047]?$/)
			}
			exit
		}
		END { exit !found }
	' <<<"${1:-}"
}

# _b4_unquote <blank-double-quotes: 0|1> < body — the body with quoted text
# blanked (quote characters kept, so columns line up) and any `#` comment
# that starts a word outside quotes cut off (#2645). Single-quoted text is
# always blanked; double-quoted text only with 1. A backslash escapes the next
# character outside single quotes. Quote state resets at each line end.
_b4_unquote() {
	# An ANSI-C string, $'...', takes backslash escapes, so `\'` inside it does
	# not end it: treated as a plain single-quoted span it ended early and
	# blanked the code after it, hiding a feature there (CR on #2709).
	# A line where the scanner meets a command substitution, $( or a
	# backquote, in shell text (code or a double-quoted string) is passed
	# through untouched: quotes nest inside it (`x="$(echo "a'")"`), and a
	# per-line tracker that misreads them blanks real code after it. Untouched
	# is the fail-closed choice: such a line can only flag more. One in a
	# comment or a single-quoted string is inert and does not count (CR on
	# #2709).
	awk -v blankdq="${1:-0}" '{
		out = ""; n = length($0); i = 1; sq = 0; dq = 0; ansi = 0; raw = 0
		while (i <= n) {
			c = substr($0, i, 1)
			if (sq) {
				if (ansi && c == "\\" && i < n) { out = out "  "; i += 2; continue }
				if (c == "\047") { sq = 0; ansi = 0; out = out c } else out = out " "
				i++; continue
			}
			if (c == "\\" && i < n) {
				out = out ((dq && blankdq) ? "  " : substr($0, i, 2)); i += 2; continue
			}
			if (c == "`" || (c == "$" && substr($0, i + 1, 1) == "(")) { raw = 1; break }
			if (dq) {
				if (c == "\"") { dq = 0; out = out c } else out = out (blankdq ? " " : c)
				i++; continue
			}
			if (c == "\047") { sq = 1; ansi = (i > 1 && substr($0, i - 1, 1) == "$"); out = out c; i++; continue }
			if (c == "\"") { dq = 1; out = out c; i++; continue }
			if (c == "#" && (i == 1 || index(" \t;&|(", substr($0, i - 1, 1)) > 0)) break
			out = out c; i++
		}
		print (raw ? $0 : out)
	}'
}

# _b4_hit <body> <regex> — grep -Eq wrapper that separates "no match" from
# "grep itself failed" (rc >= 2: bad regex, missing binary, signal). A tool
# failure must not read as a clean bill (#2645 r1 silent-failure): it sets
# _B4_TOOL_ERR — dynamically scoped from bash4_features_check_content, the
# only caller; if that coupling ever breaks the degraded behavior is the
# old fail-open, not a crash — and returns non-zero so the detector body
# is skipped; the caller turns a non-empty _B4_TOOL_ERR into a BLOCK.
_b4_hit() {
	# Herestring, not `printf | grep -Eq`: grep -q exits on its FIRST
	# match, so under a pipefail caller a feature appearing EARLY in
	# large content SIGPIPE'd the printf (rc 141 → "detector errored"
	# BLOCK) — the same class as the shebang extraction fix, surviving
	# one function over because the shipped tests only placed features
	# at the tail (#2652 phase1, live-probed at 370KB).
	grep -Eq -- "${2:-}" <<<"${1:-}"
	local _rc=$?
	if [ "$_rc" -ge 2 ]; then
		_B4_TOOL_ERR="grep rc=$_rc on regex: ${2:-}"
	fi
	return "$_rc"
}

# Shared boundary prefix for builtin-keyword rules (#2645 r1, extended r1
# test-analysis): a builtin counts when it follows line start, a control
# char (; { ( ) & |), or a CHAIN of reserved words after one of those —
# `for f in a b; do readarray ...`, `if declare -A m; then` are the anchor
# regression class in its most common single-line shape, and the bare
# control-char class missed them (probed live: rc=1). The chain form
# `((word)[[:space:]]+)*` also covers `do while :; do ...` nesting, and
# `!` (a reserved word in command position) covers negated commands like
# `if ! mapfile -d '' x <f; then` (CR #2649 r2 fail-open). Chain words may
# carry option tokens (`command -p readarray`, `time -p mapfile` — r4);
# reserved words never take options, so the extra `(-opt)*` there is inert.
# r5 closes the remaining simple-command prefix grammar: ASSIGNMENT words
# (`B4_TEST=1 mapfile x`, `a[0]=v declare -A m` — unquoted values; a
# space inside a QUOTED value still breaks the chain, accepted as rare +
# same-direction miss) and leading REDIRECTIONS (`< input mapfile x`,
# `2>log readarray y`).
_B4_PRE='(^|[;{()&|`])[[:space:]]*(((if|then|elif|else|do|while|until|!|builtin|command|time)([[:space:]]+-[A-Za-z][A-Za-z-]*)*|[A-Za-z_][A-Za-z0-9_]*(\[[^]]*\])?=[^[:space:]]*|[0-9]*[<>]{1,2}[[:space:]]*[^[:space:]]+)[[:space:]]+)*'

# Attribute builtin + its option words, up to the start of the word that
# carries the bash-4 flag; each rule appends its flag letter (consumer#1199). These
# builtins read EVERY leading option word, so `declare -r -A m` is exactly
# `declare -rA m` — but the old form (`[[:space:]]+-[a-zA-Z]*A`) read only
# the FIRST word, and one harmless flag in front walked past the -A/-g/-n
# rules. `+` words are options to the same parser (`declare +x -A m`), and
# `local` takes declare's options (3.2 rejects `local -A`/`-g` as well).
# Only a CONTIGUOUS run of option words is read: the first other word (a
# name, `name=value`, `--`) ends it, so `declare -r msg="-A"` stays clean.
_B4_DECL_OPTS='(declare|typeset|local)([[:space:]]+[-+][a-zA-Z]+)*[[:space:]]+[-+][a-zA-Z]*'

bash4_features_check_content() {
	local display="${1:-}" content="${2:-}" body shebang
	[ -n "$display" ] && [ -n "$content" ] || return 0
	local _B4_TOOL_ERR=""
	# Extract shebang (first line) via parameter expansion. The previous
	# `printf '%s' "$content" | head -1` SIGPIPE'd the printf under the
	# COMMIT GATE's pipefail once content exceeded the pipe buffer (head
	# exits after line 1), and the r1 fail-closed branch turned that into
	# a spurious BLOCK on every large staged file (#2652 dogfood: the
	# ~120KB prove-yourself run.sh). The write-guard caller runs under
	# `set -u` only, so the bug never surfaced there. Expansion cannot
	# fail and forks nothing — the fail-closed branch it replaces guarded
	# a tool that no longer exists here.
	shebang=${content%%$'\n'*}
	# A non-bash interpreter is out of scope (shared predicate, one definition).
	# A file with no shebang is a sourced helper, run by whichever bash sources
	# it, so it is held to 3.2 too (CR on #2709); the gates hand this lib only
	# .sh files.
	case "$shebang" in
	"#!"*) bash4_features_unsafe_shebang "$shebang" || return 0 ;;
	esac
	# (#2645) A file that declares bash 4 must run the guard first; one that
	# declares and does run it may use bash-4 features.
	local _declared=0
	if _b4_declared "$content"; then
		_declared=1
		if ! _b4_guard_first "$content"; then
			echo "BLOCK: $display — declares \`# bash4-required:\` but its first command does not source _lib/require-bash4.sh, so bash 3.2 would still parse the bash-4 code. Source it right after the \`set\` lines:" >&2
			# shellcheck disable=SC2016  # literal text for the operator
			echo '  . "$(dirname "${BASH_SOURCE[0]}")/../_lib/require-bash4.sh"' >&2
			return 1
		fi
	fi
	# Detect features. Using grep -E so the regex set is explicit + auditable.
	# Comment-line stripping is hoisted here for ALL detectors (#2645): the
	# sed removes lines whose first non-whitespace char is `#`. The shebang
	# (line 1, `#!`) goes too — irrelevant, no detector targets it. Prior to
	# this hoist only the &>> rule stripped comments, and three shipped files
	# false-positived on comment PROSE mentioning the very feature their code
	# avoids (scripts/test.sh, skills/_lib/skill-common.sh, phase1-launcher).
	local findings=""
	# sed failure would empty $body and disable ALL detectors at once —
	# fail closed instead (#2645 r1 silent-failure).
	if ! body=$(printf '%s' "$content" | sed '/^[[:space:]]*#/d'); then
		echo "BLOCK: $display — comment-strip failed (sed); failing closed" >&2
		return 1
	fi
	# Quote-aware views of $body (#2645): text inside quotes is not code, and
	# neither is a TRAILING comment. body_lit blanks single-quoted text, where
	# nothing expands, for the expansion detectors (${v@Q}, ${a[-1]},
	# ${v^^}); body_code also blanks double-quoted text, for the ;& / ;;&
	# terminators, which are never expansions. Both cut a `#` comment that
	# starts a word outside quotes. Quote state is per line, so an apostrophe
	# in a heredoc line cannot blank the lines after it.
	local body_lit body_code
	if ! body_lit=$(_b4_unquote 0 <<<"$body") || ! body_code=$(_b4_unquote 1 <<<"$body"); then
		echo "BLOCK: $display — quote-strip failed (awk); failing closed" >&2
		return 1
	fi
	# Builtin-keyword rules share the $_B4_PRE boundary prefix (defined
	# above) instead of line-start only (#2645): real code writes
	# `f() { declare -n ref=$1; }`, `x) mapfile -d ...`, and single-line
	# `for ...; do readarray ...` — the old ^-anchor missed every
	# inline-body use, and the bare control-char class missed the
	# reserved-word forms. Prose in plain strings stays unmatched (the
	# builtin must follow a control char / reserved-word chain, not a
	# quote), which keeps comment-free false positives rare.
	#
	# Deliberate, guarded use gets a WAIVER, not a path exemption (#2645):
	# a comment line `# bash4-waiver: <key> — <reason>` suppresses exactly
	# that detector for the file. The reason is MANDATORY — a bare key does
	# not suppress and is itself reported as malformed, as is an unknown
	# key (typo insurance). The key vocabulary lives in $_B4_WAIVER_KEYS —
	# one definition. A waiver is for a use that is guarded, degradation-
	# documented, and genuinely needed — not a convenience escape.
	if _b4_hit "$body" "${_B4_PRE}(mapfile|readarray)([[:space:]]+-[A-Za-z]+)*[[:space:]]+-[a-z]*d[a-z]*\b" && ! _b4_waived "$content" mapfile-d; then
		findings="${findings:+$findings
}  - mapfile -d / readarray -d (bash 4.4) — CR autofix favorite, silently fails on /bin/bash 3.2"
	fi
	# shopt -s globstar (bash 4.0)
	if _b4_hit "$body" "${_B4_PRE}shopt[[:space:]]+-s[[:space:]]+globstar" && ! _b4_waived "$content" globstar; then
		findings="${findings:+$findings
}  - shopt -s globstar (bash 4.0)"
	fi
	# declare -A / typeset -A / local -A (bash 4.0), in any option word.
	if _b4_hit "$body" "${_B4_PRE}${_B4_DECL_OPTS}A" && ! _b4_waived "$content" declare-A; then
		findings="${findings:+$findings
}  - declare -A / typeset -A / local -A (bash 4.0 associative arrays)"
	fi
	# Case transforms ${var^^} ${var,,} etc. (bash 4.0). The optional
	# `(\[[^]]+\])?` catches array-element forms like ${arr[0]^^} or
	# ${arr[$i],,} (v4.24-Q2 #608 CR finding).
	if _b4_hit "$body_lit" '\$\{[a-zA-Z_][a-zA-Z0-9_]*(\[[^]]+\])?(\^\^|,,|\^|,)[^}]*\}' && ! _b4_waived "$content" case-transform; then
		findings="${findings:+$findings
}  - \${var^^}/\${var,,} case transforms (bash 4.0)"
	fi
	# mapfile / readarray builtins (any form — bash 4.0; they are synonyms,
	# and bare `mapfile` had NO rule until CR #2649 r3 — only the 4.4 -d
	# sub-case was covered). The -d sub-case ALSO matches the earlier rule;
	# the intentional double-match is fine, both point at the same fix.
	if _b4_hit "$body" "${_B4_PRE}(mapfile|readarray)\b" && ! _b4_waived "$content" readarray; then
		findings="${findings:+$findings
}  - mapfile / readarray (bash 4.0)"
	fi
	# &>> append-both-streams redirect (bash 4.0). v4.24-Q2 #609 gap fix.
	# (Comment stripping now happens once, above, for every detector.)
	if _b4_hit "$body" '&>>[[:space:]]*[^[:space:]]' && ! _b4_waived "$content" append-redirect; then
		findings="${findings:+$findings
}  - &>> append-both-streams redirect (bash 4.0)"
	fi
	# ;& and ;;& case-branch terminators (bash 4.0). On 3.2 these are PARSE
	# errors — the whole script dies before running a single line, which is
	# the worst failure mode this gate exists for (#2645; hit by hand in
	# #2641). The token must be contiguous and end at space/EOL, but may be
	# PRECEDED by any non-;& char (phase2 r2: compact `echo x;&` / `:;&`
	# were missed by the old leading-space requirement). `[^;&]` before the
	# alternation keeps the `;&` tail inside `;;&` from double-matching and
	# keeps `cmd; & sleep` (legal 3.2) and `2>&1` unmatched.
	if _b4_hit "$body_code" '(^|[^;&])(;;&|;&)([[:space:]]|$)' && ! _b4_waived "$content" fallthrough; then
		findings="${findings:+$findings
}  - ;& / ;;& case fall-through terminators (bash 4.0 — PARSE error on 3.2)"
	fi
	# coproc keyword (bash 4.0).
	if _b4_hit "$body" "${_B4_PRE}coproc\b" && ! _b4_waived "$content" coproc; then
		findings="${findings:+$findings
}  - coproc (bash 4.0)"
	fi
	# declare/typeset/local -g global-scope flag (bash 4.2), any option word.
	if _b4_hit "$body" "${_B4_PRE}${_B4_DECL_OPTS}g" && ! _b4_waived "$content" declare-g; then
		findings="${findings:+$findings
}  - declare -g / typeset -g / local -g (bash 4.2)"
	fi
	# declare/typeset/local -n namerefs (bash 4.3), any option word. The `n`
	# must sit inside an option word itself (`-n`, `-in`, `-r -n`); a
	# separate variable that happens to be named n (`local -i n=5`) does not
	# match.
	if _b4_hit "$body" "${_B4_PRE}${_B4_DECL_OPTS}n[a-zA-Z]*\b" && ! _b4_waived "$content" nameref; then
		findings="${findings:+$findings
}  - declare -n / local -n namerefs (bash 4.3)"
	fi
	# Negative array subscripts ${arr[-1]} / ${#arr[-1]} (bash 4.3). `:-`
	# default-expansion never matches — the `[` is required before the `-`.
	if _b4_hit "$body_lit" '\$\{[#!]?[a-zA-Z_][a-zA-Z0-9_]*\[[[:space:]]*-[0-9]' && ! _b4_waived "$content" neg-subscript; then
		findings="${findings:+$findings
}  - \${arr[-1]} negative array subscripts (bash 4.3)"
	fi
	# ${var@Q}-style parameter transformations (bash 4.4; U/u/L are 5.1).
	if _b4_hit "$body_lit" '\$\{[a-zA-Z_][a-zA-Z0-9_]*(\[[^]]+\])?@[QEPAKakULu]\}' && ! _b4_waived "$content" param-transform; then
		findings="${findings:+$findings
}  - \${var@Q} parameter transforms (bash 4.4+)"
	fi
	# (#2645) Declared and guarded: bash 4 is allowed, so its features are not
	# findings. Waiver problems below still are.
	[ "$_declared" -eq 0 ] || findings=""
	# Malformed / unknown waivers are FINDINGS themselves — a typo'd key must
	# not silently fail to suppress (the operator believes they are covered),
	# and a reasonless waiver is an unaudited bypass. Scans the ORIGINAL
	# content (waivers live on comment lines, which $body no longer has).
	# Materialized first (CR #2649): in the old `done < <(... grep ...)`
	# form this was the one detector-path grep whose rc >= 2 escaped
	# set -e AND the _B4_TOOL_ERR accumulator — a grep failure silently
	# skipped malformed-waiver reporting. rc 1 (no waiver lines) is normal.
	local _wline _wkey _wlines="" _wrc=0
	_wlines=$(printf '%s' "$content" | grep -E '^[[:space:]]*#[[:space:]]*bash4-waiver:') || _wrc=$?
	if [ "$_wrc" -ge 2 ]; then
		_B4_TOOL_ERR="grep rc=$_wrc scanning bash4-waiver lines"
	fi
	while IFS= read -r _wline; do
		[ -n "$_wline" ] || continue
		_wkey=$(printf '%s' "$_wline" | sed -E 's/^[[:space:]]*#[[:space:]]*bash4-waiver:[[:space:]]*//; s/[[:space:]].*$//')
		case " $_B4_WAIVER_KEYS " in
		*" $_wkey "*)
			# Validity is judged by the SAME predicate that grants
			# suppression (_b4_waived) — one definition, so "suppresses"
			# and "reported malformed" can never disagree (#2645 r1).
			_b4_waived "$_wline" "$_wkey" || findings="${findings:+$findings
}  - bash4-waiver '${_wkey}' has NO reason — a reason is mandatory, waiver ignored"
			;;
		*)
			findings="${findings:+$findings
}  - unknown bash4-waiver key '${_wkey}' — valid keys: ${_B4_WAIVER_KEYS}"
			;;
		esac
	done <<<"$_wlines"
	# A detector-tool failure is a BLOCK, not a clean bill (#2645 r1): with
	# grep erroring, "no features found" is exactly what we cannot claim.
	if [ -n "$_B4_TOOL_ERR" ]; then
		echo "BLOCK: $display — detector errored; failing closed ($_B4_TOOL_ERR)" >&2
		return 1
	fi
	[ -z "$findings" ] && return 0
	{
		echo "BLOCK: $display — bash 4.0+ features in a bash file (macOS runs it with bash 3.2, whatever the shebang says)"
		echo "$findings"
		echo ""
		printf '%s\n' "  Fix: rewrite to avoid the 4.0+ features (e.g. \`mapfile -d ''\` → \`tr '\\0' '\\n' | while IFS= read -r\`)."
		echo '  Only if bash 4 is truly needed: declare it with `# bash4-required: <reason>`'
		echo '  and source _lib/require-bash4.sh as the first command, so bash 3.2 stops'
		echo '  with a clear message instead of a parse error (#2645).'
		echo '  A shebang alone does not help: `#!/usr/bin/env bash` is 3.2 on stock macOS.'
	} >&2
	return 1
}

bash4_features_check_file() {
	local path="${1:-}" content
	[ -f "$path" ] || return 0
	# Capture cat's exit status explicitly — `$(cat "$path")` failure
	# previously fell through with empty content, silently passing the
	# check even though the file was unreadable (permissions, race, etc).
	# Fail-closed per the v4.24 enforcement model.
	if ! content=$(cat "$path" 2>/dev/null); then
		echo "BLOCK: $path — unable to read file (permissions? race?)" >&2
		return 1
	fi
	bash4_features_check_content "$path" "$content"
}
