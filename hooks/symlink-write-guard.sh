#!/bin/bash
set -uo pipefail
# event: PreToolUse
# matcher: Bash|Monitor|mcp__terminal__run_in_terminal|Write|Edit|MultiEdit|NotebookEdit
# enforcement: deny
# auto-register: true
#
# Refuse a write whose path resolves, THROUGH A SYMLINK, into something the
# write plainly did not mean to touch. Two incidents in one session, same
# shape both times, both silent:
#
#   1. `printf '...' > "$dir/brew"` with $dir=/opt/homebrew/bin. That entry is
#      a symlink into the Cellar, so the redirect followed it and replaced the
#      real brew binary with a 3-line stub. brew simply went quiet afterwards.
#
#   2. A bats test doing `cat > .claude/scripts/cr/thread-reply.sh` to build a
#      fixture. In this repo `.claude/scripts` is a SYMLINK to scripts/, so the
#      fixture write replaced a production helper — and the test then passed
#      against its own stub.
#
# WHICH CALLS ARE INSPECTED (#2660): the tools the `# matcher:` header names,
# read at run time through the SSOT parser (_lib/event-frontmatter.sh) and
# matched as Claude Code does, as a regex: the ones that write a file, and
# the ones that run a shell command (Bash, Monitor, the terminal MCP tool —
# a `command` field is lexed whichever of them sends it; another MCP tool
# that runs commands must be added to the header). Any other tool — Read above all —
# exits 0 as soon as its name is known, even when jq is missing or the
# payload is malformed (the name is then taken with sed), because v0.34.307
# inspected Reads and deadlocked hook-ack entries that only a Read clears.
# Registrations made before the header had a matcher still fire on every
# tool, which is why the filter is enforced here too. Only an empty payload
# or a header that lost its matcher is refused for every tool: those are a
# broken install, not a call to judge.
#
# HOW A BASH COMMAND IS READ: _lib/shell-write-targets.sh, a quote-, heredoc-
# and substitution-aware tokenizer (its header lists what counts as a write
# and what it does not parse). A redirect operator or separator inside quotes
# or a heredoc body is data, not a redirect.
#
# WHAT IS REFUSED:
#   A. A write whose path passes through a `.claude/{scripts,hooks,_lib}`
#      component AND traverses a SYMLINK at or below `.claude` — the `.claude`
#      dir itself, the protected dir, a deeper dir, or the leaf (a dangling
#      link included). Decided by the filesystem, not by the name: in this
#      plugin repo those dirs are symlinks into the production tree, in a
#      consumer they are REAL directories holding vendored mirrors, and
#      refusing those by name (v0.34.307) blocked every legitimate consumer
#      edit. Paths are normalised first (`//`, `/./`, `..` resolved
#      lexically), so `.claude//hooks` is `.claude/hooks` — except that every
#      prefix a `..` climbs out of is checked first: `.claude/scripts/../x`
#      climbs out of the symlink's TARGET, not out of `.claude`. Where the
#      kernel takes a `..` (out of the physical directory) is checked too.
#      A target with wildcards (real globs and braces, plus an expansion that
#      cannot be evaluated: `$var`, `$(...)`) is checked through its static
#      part, and a wildcard right after `.claude/` is tried as each protected
#      dir it can match. BELOW an existing protected dir a glob is expanded
#      against the filesystem and every match is checked, and an expansion
#      is refused: it can name anything there.
#   B. A write landing in a PATH directory outside this repo — /usr/bin,
#      /usr/local/bin, /opt/homebrew/bin — relative or absolute, judged where
#      the write LANDS: a repo path that is itself a symlink into /usr/bin
#      counts, and so does `<repo>/link/../bin/x` with the link's target in
#      a directory next to such a bin/. A glob (`*`, `?`, `[...]`) is
#      expanded as the shell expands it and every match is judged: with
#      links/tool -> /usr/bin/tool, `> links/*` counts. An empty or relative
#      PATH entry names a PATH directory in every directory the command may
#      be in: where the call starts, and each directory it cd's to. Installing
#      a tool is a job for a package manager, not a redirect.
#   A file-tool path containing a newline is refused outright: it cannot be
#   checked as one path. So is a command target that holds a QUOTED wildcard
#   character next to an unquoted one or an expansion (`'links[ab]'/*`):
#   without its quotes the hook cannot tell which the shell expands.
#
# Relative targets are checked against the payload cwd AND every directory
# the command cd's/pushd's to (a chained `cd a && cd b` included; a cd
# through `..` counts as both the lexical and the physical directory). A cd
# the hook cannot resolve (`cd -`, `cd "$X"`) refuses a relative write that
# would name a protected dir there, and nothing else.
#
# KNOWN BOUNDS: Rule A does not expand a wildcard ABOVE `.claude` (nor a
# `.claude` component spelled with one); a brace or recursive `**` below a
# protected dir is not expanded either, but refused when any symlink lies
# below that dir. Outside the protected dirs an expansion this hook cannot
# evaluate (`$name`, `$(...)`) cannot be expanded, and refusing every such
# write would leave the guard unusable, so Rule B judges that target by its
# literal directory alone (`> links/$name`, with links/tool -> /usr/bin/tool,
# passes); Rule B does not expand a brace either, and takes a recursive `**`
# one level deep. An empty or relative PATH entry is resolved against the
# start directory and every cd target the hook can follow, not against a cd
# it cannot resolve (`cd "$X"`). cp/mv/install/ln/`sed -i` and writes inside scripts are not
# parsed (see the lib). A command that leaves a quote, substitution or
# heredoc unterminated is checked through every word that names a protected
# dir.
#
# Bypass: SYMLINK_WRITE_GUARD_SKIP=1 as a leading assignment of the command,
# or set in the environment the hook itself runs in (a hook never sees the
# command's own environment, so `export X=1; ...` inside the command does
# not count), with SYMLINK_WRITE_GUARD_SKIP_REASON="why". Audit-logged
# through _lib/pipeline-skip.sh (`gate:"symlink-write-guard"`); when the row
# cannot be written the bypass is REFUSED. Honoured only in the leading
# assignments of the FIRST command, because an unanchored match meant
# `echo SYMLINK_WRITE_GUARD_SKIP=1 > production.sh` disabled the guard using
# the very text it was about to write.

HOOK_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
LIB_DENY="${HOOK_DIR}/../_lib/hook-deny.sh"
if [ -f "$LIB_DENY" ]; then
	# shellcheck source=../_lib/hook-deny.sh
	source "$LIB_DENY"
else
	hook_deny() {
		echo "$1: $2" >&2
		exit 2
	}
fi

PAYLOAD=$(cat 2>/dev/null) || hook_deny "symlink-write-guard" "stdin read failed — failing closed"
[ -n "$PAYLOAD" ] || hook_deny "symlink-write-guard" "empty hook payload — failing closed"

# The inspected tools: this hook's own `# matcher:` line, read by the same
# parser registration uses. A header that lost its matcher fails CLOSED: an
# empty list would otherwise wave every tool through.
_MATCHER=""
if [ -f "${HOOK_DIR}/../_lib/event-frontmatter.sh" ]; then
	# shellcheck source=../_lib/event-frontmatter.sh
	source "${HOOK_DIR}/../_lib/event-frontmatter.sh" &&
		_MATCHER=$(event_frontmatter_parse "${BASH_SOURCE[0]}" 2>/dev/null | sed -n 2p)
fi
[ -n "$_MATCHER" ] ||
	hook_deny "symlink-write-guard" "could not read this hook's '# matcher:' header (the list of tools it inspects) — failing closed"

# The tool name, by jq when it can be read; by sed when jq is missing or the
# payload is not JSON, so that a NON-write tool is never refused for either.
_JQ_OK=0
TOOL=""
if command -v jq >/dev/null 2>&1 && TOOL=$(printf '%s' "$PAYLOAD" | jq -r '.tool_name // ""' 2>/dev/null); then
	_JQ_OK=1
else
	TOOL=$(printf '%s' "$PAYLOAD" | LC_ALL=C sed -n 's/.*"tool_name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n 1)
fi
if [ -n "$TOOL" ] && ! [[ $TOOL =~ ^($_MATCHER)$ ]]; then
	exit 0
fi

# From here on: a write tool, or a payload that does not say. Fail CLOSED on
# anything that cannot be parsed, matching the sibling gate
# (pre-merge-cr-comments-gate.sh), whose own comment records that coercing a
# bad payload to {} hid real bugs.
command -v jq >/dev/null 2>&1 ||
	hook_deny "symlink-write-guard" "jq not installed — this guard cannot parse a write tool's payload without it, and silently allowing writes is how both incidents happened. Install jq."
if [ "$_JQ_OK" != "1" ] || ! printf '%s' "$PAYLOAD" | jq -e . >/dev/null 2>&1; then
	hook_deny "symlink-write-guard" "hook payload is not valid JSON — failing closed"
fi

# Both fields, from whichever inspected tool sends them (an empty tool_name
# is inspected rather than waved through: it may still carry either).
CMD=$(printf '%s' "$PAYLOAD" | jq -r '.tool_input.command // "" | if type == "string" then . else "" end')
# A file path holding a newline is refused, and while it is still JSON. A
# newline inside it would split the path into two unrelated lines of TARGETS
# below, neither of them where the file tool writes: `.../a<LF>b/.claude/
# scripts/x` went unchecked through a symlinked scripts dir. And $( ) drops a
# TRAILING newline, so `.../scripts/x<LF>` reached the checks as
# `.../scripts/x`: the guard judged a different leaf than the one written, and
# a symlink named `x<LF>` beside a plain `x` went through (CR on consumer PR
# #1249). (Command targets get the same treatment from the tokenizer's X record.)
if printf '%s' "$PAYLOAD" | jq -e '(.tool_input.file_path // .tool_input.notebook_path // "") | type == "string" and contains("\n")' >/dev/null 2>&1; then
	hook_deny "symlink-write-guard" "REFUSED: the file path contains a newline, so this hook cannot check where it lands. Rewrite the path."
fi
FILE_PATH=$(printf '%s' "$PAYLOAD" | jq -r '.tool_input.file_path // .tool_input.notebook_path // "" | if type == "string" then . else "" end')
# The call's directory, from the one shared resolver (#2668, _lib/call-repo.sh):
# the payload's cwd when it names a directory, else where the hook runs. This
# guard never enters it — every path below is resolved against $CWD explicitly.
# (#2697) The cwd the call STARTS in (call_repo_cwd), not the directory its
# command moves to: the tokenizer follows every cd in the command from here
# itself, and would otherwise apply them twice.
LIB_CALL_REPO="$HOOK_DIR/../_lib/call-repo.sh"
[ -f "$LIB_CALL_REPO" ] ||
	hook_deny "symlink-write-guard" "$LIB_CALL_REPO is missing — this guard cannot tell which directory the call writes from; failing closed"
# shellcheck source=../_lib/call-repo.sh
source "$LIB_CALL_REPO"
CWD=$(call_repo_cwd "$PAYLOAD")

_nl=$'\n'
# The tokenizer's G record marks an expansion it cannot evaluate ($name,
# $(...)) as \034, apart from a glob: below a protected dir a glob is
# expanded here, an expansion is refused. A message shows it as `*`.
_DYN=$'\034'
_shown() { printf '%s' "${1//$_DYN/*}"; }

# --- tokenize -----------------------------------------------------------------
LEX_OUT=""
if [ -n "$CMD" ]; then
	_lex_lib="${HOOK_DIR}/../_lib/shell-write-targets.sh"
	[ -f "$_lex_lib" ] ||
		hook_deny "symlink-write-guard" "$_lex_lib is missing — this guard cannot tell what a command writes without it; failing closed"
	# shellcheck source=../_lib/shell-write-targets.sh
	source "$_lex_lib"
	# Code hidden in a string (S: `bash -c`, `eval`, a heredoc fed to a shell)
	# is lexed in its own right, three levels deep at most. Deeper nesting is
	# REFUSED (a D record): the fallback scan for an incomplete parse knows
	# only the protected-dir names, so a write into a PATH dir four levels
	# down went unchecked. Its assignments are dropped: only the operator's
	# FIRST command can carry the bypass.
	_lex_all() { # $1 = command, $2 = depth → records; rc 1 when a lexer run failed
		local out rec code
		out=$(printf '%s' "$1" | shell_write_targets "${HOME:-}") || return 1
		while IFS= read -r rec; do
			case "$rec" in
			"S	"*)
				if [ "$2" -ge 3 ]; then
					printf 'D\tdepth\n'
					continue
				fi
				code=$(printf '%s' "${rec#S	}" | tr '\036' '\n')
				_lex_all "$code" $(($2 + 1)) | sed '/^A	/d' || return 1
				;;
			?*) printf '%s\n' "$rec" ;;
			esac
		done <<LEX_EOF
$out
LEX_EOF
	}
	# rc checked OUTSIDE the substitution so a failing tokenizer denies in
	# THIS shell instead of being captured as text.
	_rc=0
	LEX_OUT=$(_lex_all "$CMD" 0) || _rc=$?
	[ "$_rc" -eq 0 ] ||
		hook_deny "symlink-write-guard" "command tokenizer failed (rc=$_rc) — failing closed rather than treating an unparsed command as having no write targets"
fi

# --- bypass -------------------------------------------------------------------
INLINE_SKIP=0
INLINE_REASON=""
while IFS= read -r _rec; do
	case "$_rec" in
	"A	SYMLINK_WRITE_GUARD_SKIP=1") INLINE_SKIP=1 ;;
	"A	SYMLINK_WRITE_GUARD_SKIP_REASON="*)
		# The tokenizer encodes a newline in a value as \036.
		INLINE_REASON=$(printf '%s' "${_rec#A	SYMLINK_WRITE_GUARD_SKIP_REASON=}" | tr '\036' '\n')
		;;
	esac
done <<EOF
$LEX_OUT
EOF

# Through _lib/pipeline-skip.sh, the designated writer for this log: jq
# escapes the reason (v0.34.307 escaped by hand and missed tabs and control
# characters), and every row carries a `gate` so session-start-report.sh can
# tell these apart from pre-push bypasses. The reason comes from the INLINE
# assignment when there is one: a hook does not inherit the command's
# environment, so the inline form — the one the denial advertises — used to
# be logged as "unstated". The writer's own diagnostic is kept and quoted in
# the refusal, so the operator learns WHY the row did not land.
if [ "$INLINE_SKIP" = "1" ] || [ "${SYMLINK_WRITE_GUARD_SKIP:-0}" = "1" ]; then
	_audit_err=""
	_skip_lib="${HOOK_DIR}/../_lib/pipeline-skip.sh"
	# shellcheck source=../_lib/pipeline-skip.sh
	if [ ! -f "$_skip_lib" ]; then
		_audit_err="$_skip_lib not found next to this hook"
	elif ! source "$_skip_lib"; then
		_audit_err="could not source $_skip_lib"
	elif _audit_err=$(
		cd "$CWD" 2>&1 || exit 1
		PIPELINE_GATE_SKIP_REASON=${INLINE_REASON:-${SYMLINK_WRITE_GUARD_SKIP_REASON:-unstated}} \
			pipeline_skip_log "symlink-write-guard" 2>&1 >/dev/null
	); then
		exit 0
	fi
	hook_deny "symlink-write-guard" "bypass REFUSED — the audit row could not be written to .claude/logs/pipeline-skip.jsonl (${_audit_err:-no diagnostic}), and an unlogged bypass is not a bypass this guard offers. Fix the log path, then retry."
fi

# `//` and `/./` collapsed, `..` resolved lexically. The protected-dir match
# and the symlink walk compare components, and `.claude//hooks` or
# `.claude/tests/../hooks` is the same directory to the kernel.
_norm() { # $1 = absolute path
	local rest=${1#/} comp out=""
	while [ -n "$rest" ]; do
		case "$rest" in
		*/*)
			comp=${rest%%/*}
			rest=${rest#*/}
			;;
		*)
			comp=$rest
			rest=""
			;;
		esac
		case "$comp" in
		"" | .) ;;
		..) out=${out%/*} ;;
		*) out="$out/$comp" ;;
		esac
	done
	printf '%s' "${out:-/}"
}

# Where the kernel takes a path holding `..`. It resolves one component at a
# time, so a `..` climbs out of the PHYSICAL directory reached so far — out
# of a symlink's target, not out of the link: with jump -> /home/a/.local/share
# and /home/a/.local/bin on PATH, `<repo>/jump/../bin/tool` is
# /home/a/.local/bin/tool, while its lexical form is the repo's own bin/tool,
# the only path Rule B compared (#2669). So each `..` is applied to the
# physical location (cd -P) of the directory before it; one that does not
# exist is removed lexically, since nothing can be written through it. The
# components after the last `..` stay as written, so Rule A still sees a
# symlink among them.
# Prints each prefix a `..` climbs out of whose form here differs from the
# lexical one (Rule A checks it, as _check_dotdot checks the lexical ones),
# then the resolved path, last. A subshell: one per path, however many `..`.
# The records are lines, so a path holding a newline (a symlink's target can)
# is not printed: rc 3 instead, before either record.
_phys() { # $1 = absolute path
	(
		rest=${1#/} lex="" phy=""
		while [ -n "$rest" ]; do
			case "$rest" in
			*/*)
				comp=${rest%%/*}
				rest=${rest#*/}
				;;
			*)
				comp=$rest
				rest=""
				;;
			esac
			case "$comp" in
			"" | .) ;;
			..)
				if [ "$phy" != "$lex" ]; then
					case "$phy" in *"$_nl"*) exit 3 ;; esac
					printf '%s\n' "${phy:-/}"
				fi
				cd -P "${phy:-/}" 2>/dev/null && phy=$PWD
				phy=${phy%/*}
				lex=${lex%/*}
				;;
			*)
				lex="$lex/$comp"
				phy="$phy/$comp"
				;;
			esac
		done
		case "$phy" in *"$_nl"*) exit 3 ;; esac
		printf '%s\n' "${phy:-/}"
	)
}

# _phys for a caller that must refuse when it fails; the output goes to
# _PHYS. A newline in a physical path is refused (#2669): read as records,
# the text after its last newline was checked in place of the directory the
# write really uses.
_PHYS=""
_phys_or_deny() { # $1 = what is resolved, for the message ("a write to 'x'"), $2 = absolute path
	local rc=0
	_PHYS=$(_phys "$2") || rc=$?
	case "$rc" in
	0) return 0 ;;
	3)
		hook_deny "symlink-write-guard" "REFUSED $1 — a '..' in it climbs out of a directory whose physical path contains a newline, so this hook cannot check where it leads. Rewrite the path, or use the audited bypass:
  SYMLINK_WRITE_GUARD_SKIP=1 SYMLINK_WRITE_GUARD_SKIP_REASON=\"why\" <command>"
		;;
	esac
	hook_deny "symlink-write-guard" "could not resolve the '..' in $1 — failing closed"
}

# BASES: every directory a relative path may be relative to, normalised and
# de-duplicated as it grows. A cd through `..` adds two: the lexical form,
# where bash and zsh go when it exists, and the physical one (_phys), where
# they go when it does not — and where `cd -P` always goes. Each relative cd
# is joined to EVERY base so far, so the set can double per cd: without the
# dedupe `cd .` sixteen times made 65,536 entries, and without the cap a long
# enough chain would outlast the hook timeout — and a timed-out PreToolUse
# hook does not block the call.
_MAX_BASES=64
_NBASES=0
BASES=""
_add_base() { # $1 = absolute dir
	local b forms
	forms=$(_norm "$1")
	case "/$1/" in
	*/../*)
		_phys_or_deny "a cd to '$1'" "$1"
		b=${_PHYS##*"$_nl"}
		[ "$b" = "$forms" ] || forms="$forms$_nl$b"
		;;
	esac
	while IFS= read -r b; do
		case "$_nl$BASES$_nl" in
		*"$_nl$b$_nl"*) continue ;;
		esac
		_NBASES=$((_NBASES + 1))
		[ "$_NBASES" -le "$_MAX_BASES" ] ||
			hook_deny "symlink-write-guard" "the command changes directory in more ways than this hook follows ($_MAX_BASES distinct directories) — failing closed. Split the command, or write absolute paths."
		BASES="${BASES:+$BASES$_nl}$b"
	done <<F_EOF
$forms
F_EOF
}
_add_base "$CWD"

# --- collect targets ----------------------------------------------------------
# TARGETS: literal paths. PATTERNS: paths with wildcards. CUS: unresolvable
# cd targets.
TARGETS=$FILE_PATH
PATTERNS=""
CUS=""
_incomplete=0
while IFS= read -r _rec; do
	case "$_rec" in
	"T	"*) TARGETS=$(printf '%s\n%s' "$TARGETS" "${_rec#T	}") ;;
	"G	"*) PATTERNS=$(printf '%s\n%s' "$PATTERNS" "${_rec#G	}") ;;
	"C	"*)
		# A chain: a relative cd is relative to wherever the previous ones
		# may have left the shell, so it is joined to EVERY base so far
		# (iterating over a snapshot, since _add_base grows the set).
		_cdt=${_rec#C	}
		case "$_cdt" in
		/*) _add_base "$_cdt" ;;
		*)
			_snap=$BASES
			while IFS= read -r _b; do
				[ -n "$_b" ] && _add_base "$_b/$_cdt"
			done <<B_EOF
$_snap
B_EOF
			;;
		esac
		;;
	"CU	"*) CUS=$(printf '%s\n%s' "$CUS" "${_rec#CU	}") ;;
	"X	"*)
		hook_deny "symlink-write-guard" "REFUSED: a write target contains a newline ('${_rec#X	}'), so this hook cannot check where it lands. Rewrite the path, or use the audited bypass."
		;;
	"Q	"*)
		# The tokenizer strips the quotes, so the text alone cannot say which
		# wildcard the shell expands: 'links[ab]'/* expanded here as a
		# character class matched nothing, and the write through
		# links[ab]/tool went unchecked (#2669). Refused, never guessed at.
		hook_deny "symlink-write-guard" "REFUSED a write to '${_rec#Q	}' — it holds a QUOTED wildcard character (* ? [ {, a plain character to the shell) next to a wildcard or expansion that is not quoted, and with the quotes gone this hook cannot tell which the shell expands, so it cannot check where the write lands. Name the files without quoted wildcard characters, or use the audited bypass:
  SYMLINK_WRITE_GUARD_SKIP=1 SYMLINK_WRITE_GUARD_SKIP_REASON=\"why\" <command>"
		;;
	"E	"*) _incomplete=1 ;;
	"D	"*)
		hook_deny "symlink-write-guard" "REFUSED: the command nests shell code (bash -c, eval, a heredoc fed to a shell) more than 3 levels deep, deeper than this hook follows, so it cannot check what the innermost level writes — failing closed. Flatten the command, or use the audited bypass."
		;;
	esac
done <<EOF
$LEX_OUT
EOF

# A command the tokenizer could not finish is not treated as having no
# targets: every word that names a protected dir becomes a candidate, and
# Rule A decides from the filesystem. grep rc 1 is "no match"; anything else
# is the scan itself failing, which must not read as "no candidates".
if [ "$_incomplete" = "1" ]; then
	_rc=0
	_cand=$(printf '%s\n' "$CMD" | grep -oE '[^[:space:]"'"'"'<>|;&()]*\.claude/+(scripts|hooks|_lib)(/[^[:space:]"'"'"'<>|;&()]*)?' 2>/dev/null) || _rc=$?
	[ "$_rc" -le 1 ] ||
		hook_deny "symlink-write-guard" "the fallback scan of an unparseable command failed (grep rc=$_rc) — failing closed"
	[ -n "$_cand" ] && PATTERNS=$(printf '%s\n%s' "$PATTERNS" "$_cand")
fi

[ -n "$(printf '%s%s' "$TARGETS" "$PATTERNS" | tr -d '[:space:]')" ] || exit 0

# Through call_repo_toplevel, not `git -C "$CWD"`: git reads an inherited
# GIT_DIR or GIT_WORK_TREE before -C, so a work tree of /usr inherited from the
# session made /usr/bin "inside this repo" and Rule B let a write into it
# through. call_repo_toplevel clears them when the call works somewhere else
# (#2668). (#2697) The repo of $CWD, where the call starts, not of the
# directory its command moves to: Homebrew's prefix is a git checkout, so
# judged by the target, `cd /opt/homebrew && … > bin/brew` would be a write
# "inside this repo", and Rule B would let through the clobber it exists for.
REPO_ROOT=$(call_repo_toplevel "$CWD") || REPO_ROOT=""

_BYPASS_HINT='Bypass (audit-logged to .claude/logs/pipeline-skip.jsonl):
  SYMLINK_WRITE_GUARD_SKIP=1 SYMLINK_WRITE_GUARD_SKIP_REASON="why" <command>'

_deny_symlink() { # $1 = path written, $2 = the symlink, $3 = where it points
	hook_deny "symlink-write-guard" "REFUSED a write to '$(_shown "$1")' — '$2' is a SYMLINK (-> '$3'), so the write lands on whatever it points to, not at the path written.

This is the shape that replaced /opt/homebrew/bin/brew with a stub, and that
replaced a production helper with a test fixture. Both succeeded silently; the
damage surfaced much later.

If this is a TEST FIXTURE: build it where .claude/{scripts,hooks,_lib} are
real directories, e.g. under \$TEST_TMP. (A path written as the literal
\"\\\$TEST_TMP/...\" is never refused for a symlink: it cannot be resolved here.)

If you really mean to change the production file: edit the real path the
symlink points to ('$3'), so the change shows up in the diff.

$_BYPASS_HINT"
}

_deny_path_dir() { # $1 = path written, $2 = the PATH dir it lands in, [$3 = the symlink followed]
	hook_deny "symlink-write-guard" "REFUSED a write to '$(_shown "$1")' — ${3:+it is a symlink, and the write lands where it points: }'$2' is on \$PATH and outside this repo, so writing there replaces a binary other tools resolve.

Install a tool with its package manager. A script you mean to run belongs
inside the repo (or a temp dir), run by its path.

$_BYPASS_HINT"
}

_has_protected() { # $1 = path; rc 0 when it passes through .claude/{scripts,hooks,_lib}
	case "/$1/" in
	*/.claude/scripts/* | */.claude/hooks/* | */.claude/_lib/*) return 0 ;;
	esac
	return 1
}

# Rule A. Echoes "<symlink>\t<its target>" for the first symlink at or below
# the protected `.claude` dir, rc 0; rc 1 when the path is symlink-free there.
# Walks the path AS GIVEN (normalised), so a not-yet-existing tail (a
# fixture's new subdirectory, a wildcard component) is where the walk stops.
_protected_symlink() { # $1 = absolute, normalised path
	local rest comp cur="" armed=0 prev=""
	rest=${1#/}
	while [ -n "$rest" ]; do
		case "$rest" in
		*/*)
			comp=${rest%%/*}
			rest=${rest#*/}
			;;
		*)
			comp=$rest
			rest=""
			;;
		esac
		cur="$cur/$comp"
		if [ "$armed" = "0" ] && [ "$prev" = ".claude" ]; then
			case "$comp" in
			scripts | hooks | _lib)
				armed=1
				# The .claude dir above it counts too: a symlinked .claude
				# moves every protected dir with it.
				if [ -L "${cur%/*}" ]; then
					printf '%s\t%s\n' "${cur%/*}" "$(readlink "${cur%/*}" 2>/dev/null)"
					return 0
				fi
				;;
			esac
		fi
		prev=$comp
		[ "$armed" = "1" ] || continue
		if [ -L "$cur" ]; then
			printf '%s\t%s\n' "$cur" "$(readlink "$cur" 2>/dev/null)"
			return 0
		fi
		[ -e "$cur" ] || return 1
	done
	return 1
}

_check_rule_a() { # $1 = path as written, $2 = absolute normalised candidate
	local hit
	_has_protected "$2" || return 0
	hit=$(_protected_symlink "$2") || return 0
	_deny_symlink "$1" "${hit%%	*}" "${hit#*	}"
}

# Where a write to a symlink lands: the chain followed, as open() follows it.
# rc 1 on a loop (the write itself would fail with ELOOP).
_leaf_dest() { # $1 = a path that is a symlink
	local p=$1 l n=0
	while [ -L "$p" ]; do
		n=$((n + 1))
		[ "$n" -le 40 ] || return 1
		l=$(readlink "$p") || return 1
		case "$l" in
		/*) p=$l ;;
		*) p="$(dirname "$p")/$l" ;;
		esac
	done
	printf '%s' "$p"
}

# The physical PATH dirs, newline-framed, for Rule B. An ABSOLUTE entry is
# resolved once per run. An EMPTY entry (`::`, or a leading or trailing `:`)
# is the current directory and a RELATIVE one is searched from it, so they
# are resolved against EVERY directory in BASES: the call's start directory
# and each one the command may cd to. A write into any of them plants a
# binary the shell can run before the command ends. Resolving them against
# the start directory alone let `cd /elsewhere && printf x > bin/tool` with
# `bin` on PATH through (#2705). Each base is resolved once, the first time a
# check needs it, and kept: a glob that checks many directories still forks
# once per entry and base, not once per check.
_PATH_REAL=""
_PATH_REL=""   # the empty and relative entries as written, each ended by `:` ("." for an empty one)
_PATH_SPLIT=0  # 1 once PATH is split and its absolute entries resolved
_PATH_NBASES=0 # how many of BASES the relative entries are resolved against
_path_real() {
	local d d_real rest b i=0
	if [ "$_PATH_SPLIT" = "0" ]; then
		# Split PATH by hand, not with `for d in $PATH`: that drops a trailing
		# empty entry and glob-expands the rest (and the old loop skipped every
		# other empty entry itself); skipping them let a write into a directory
		# the shell searches through (CR on consumer PR #1249).
		rest="$PATH:"
		while [ -n "$rest" ]; do
			d=${rest%%:*}
			rest=${rest#*:}
			case "$d" in
			/*)
				# cd -P: a `..` in an entry is taken after its symlinks, as the
				# shell searches it — `jump/../bin` with jump -> /opt/x/lib is
				# /opt/x/bin, and a logical cd recorded <cwd>/bin instead (CR on
				# #2679).
				d_real=$(cd -P "$d" 2>/dev/null && pwd -P) || continue
				_PATH_REAL="$_PATH_REAL$_nl$d_real"
				;;
			# Kept whole until resolved, so each is ended by `:`, which no entry
			# can hold: a newline can be in one, and splitting on it lost the
			# entry (CR on #2704).
			"") _PATH_REL="$_PATH_REL.:" ;;
			*) _PATH_REL="$_PATH_REL$d:" ;;
			esac
		done
		_PATH_SPLIT=1
	fi
	# BASES only grows, by appending: resolve the bases added since last time.
	[ "$_PATH_NBASES" -lt "$_NBASES" ] || return 0
	if [ -n "$_PATH_REL" ]; then
		while IFS= read -r b; do
			[ -n "$b" ] || continue
			i=$((i + 1))
			[ "$i" -gt "$_PATH_NBASES" ] || continue
			rest=$_PATH_REL
			while [ -n "$rest" ]; do
				d=${rest%%:*}
				rest=${rest#*:}
				# Joined without doubling a `/` base: `//` may name a different
				# root, and `pwd -P` keeps it.
				case "$d" in
				.) d=$b ;;
				*) d="${b%/}/$d" ;;
				esac
				d_real=$(cd -P "$d" 2>/dev/null && pwd -P) || continue
				_PATH_REAL="$_PATH_REAL$_nl$d_real"
			done
		done <<B_EOF
$BASES
B_EOF
	fi
	_PATH_NBASES=$_NBASES
}

_check_rule_b() { # $1 = path as written, $2 = absolute normalised candidate
	local t_dir t_real dest=$2 via="" leaf
	# A redirect follows a symlink AT the target too: `> /repo/tool`, with
	# tool -> /usr/local/bin/tool, rewrites the binary while /repo itself is
	# exempt. So the check is made where the write LANDS. A link with no
	# destination (a loop, or one that vanished before readlink) is judged in
	# its own directory, never skipped: skipping let a write go through
	# unchecked into a PATH dir whose symlink was removed mid-check; for a
	# loop, the write fails with ELOOP either way.
	if [ -L "$dest" ] && leaf=$(_leaf_dest "$dest"); then
		dest=$leaf
		via=$2
	fi
	t_dir=$(dirname "$dest")
	# A missing directory cannot be written into by a redirect at all.
	[ -d "$t_dir" ] || return 0
	# -P: a `..` (one a relative leaf link brings in) is taken physically, as
	# open() takes it, not lexically as a plain cd would.
	t_real=$(cd -P "$t_dir" 2>/dev/null && pwd -P) || return 0
	if [ -n "$REPO_ROOT" ]; then
		case "$t_real/" in
		"$REPO_ROOT"/*) return 0 ;;
		esac
	fi
	case "$t_real" in
	/tmp/* | /private/tmp/* | /var/folders/* | /private/var/folders/*) return 0 ;;
	esac
	_path_real
	case "$_PATH_REAL$_nl" in
	*"$_nl$t_real$_nl"*) _deny_path_dir "$1" "$t_real" "$via" ;;
	esac
}

_is_pattern() { # $1 = one path component, or a path
	case "$1" in
	*[*?[]* | *\{*,*\}* | *"$_DYN"*) return 0 ;;
	esac
	return 1
}

_comp_matches() { # $1 = name, $2 = component pattern (globs, one level of {a,b}; an expansion as *)
	local pat=${2//$_DYN/*} pre inner post alt rest
	case "$pat" in
	*\{*,*\}*)
		pre=${pat%%\{*}
		inner=${pat#*\{}
		post=${inner#*\}}
		inner=${inner%%\}*}
		rest=$inner
		while :; do
			alt=${rest%%,*}
			# shellcheck disable=SC2254 # the pattern IS meant to glob
			case "$1" in
			$pre$alt$post) return 0 ;;
			esac
			[ "$rest" != "$alt" ] || break
			rest=${rest#*,}
		done
		return 1
		;;
	esac
	# shellcheck disable=SC2254 # the pattern IS meant to glob
	case "$1" in
	$pat) return 0 ;;
	esac
	return 1
}

# A wildcard right after `.claude/` may BE a protected dir: try each one it
# matches. Otherwise the pattern is checked as written: its static protected
# part, if any, is walked, and the walk stops at the first wildcard component.
_pattern_candidates() { # $1 = absolute, normalised pattern
	local rest=${1#/} comp pre="" prev="" name hit=0
	while [ -n "$rest" ]; do
		case "$rest" in
		*/*)
			comp=${rest%%/*}
			rest=${rest#*/}
			;;
		*)
			comp=$rest
			rest=""
			;;
		esac
		if [ "$prev" = ".claude" ] && _is_pattern "$comp"; then
			for name in scripts hooks _lib; do
				if _comp_matches "$name" "$comp"; then
					printf '%s\n' "$pre/$name${rest:+/$rest}"
					hit=1
				fi
			done
			[ "$hit" = "0" ] || return 0
		fi
		pre="$pre/$comp"
		prev=$comp
	done
	printf '%s\n' "$1"
}

# For a subshell about to expand a glob as the shell expands a redirect or
# tee operand: dot-entries match too (zsh GLOB_DOTS, bash dotglob), and a
# pattern that matches nothing stays as written, neither dropped nor fatal.
_glob_opts() {
	unset GLOBIGNORE
	shopt -s dotglob
	shopt -u nullglob failglob
}

# The first symlink below an existing dir that a glob there can reach, or
# nothing. The glob is expanded as the shell expands it (_glob_opts; only
# names that exist count) and each match is walked below the dir. A brace or
# a recursive `**` is not expanded: the first symlink anywhere below the dir
# is reported. A subshell, so the glob options stay its own.
_glob_symlink() { # $1 = existing dir, $2 = glob below it
	(
		_glob_opts
		case "/$2/" in
		*[{}]* | */\*\*/* | */\*\*\*/*)
			_any_symlink "$1"
			exit 0
			;;
		esac
		IFS=
		for m in "$1"/$2; do
			[ -e "$m" ] || [ -L "$m" ] || continue
			rest=${m#"$1"/}
			cur=$1
			while [ -n "$rest" ]; do
				case "$rest" in
				*/*)
					comp=${rest%%/*}
					rest=${rest#*/}
					;;
				*)
					comp=$rest
					rest=""
					;;
				esac
				cur="$cur/$comp"
				if [ -L "$cur" ]; then
					printf '%s' "$cur"
					exit 0
				fi
			done
		done
	)
}

_any_symlink() { # $1 = dir; prints the first symlink below it, rc 1 when none
	local e
	for e in "$1"/*; do
		if [ -L "$e" ]; then
			printf '%s' "$e"
			return 0
		fi
		[ -d "$e" ] && _any_symlink "$e" && return 0
	done
	return 1
}

# The names a glob matches, expanded as the shell expands it (_glob_opts):
# only names that exist, a dangling link included. One per line; a name
# holding a newline cannot travel as a line and comes out as a lone "!" for
# the caller to refuse (a real match always starts with /).
_glob_matches() { # $1 = literal dir ("" for /), $2 = glob below it
	(
		_glob_opts
		IFS=
		for m in "$1"/$2; do
			[ -e "$m" ] || [ -L "$m" ] || continue
			case "$m" in
			*"$_nl"*) m="!" ;;
			esac
			printf '%s\n' "$m"
		done
	)
}

# Rule B for the names a glob in a write target matches (#2669). The shell
# writes to the MATCHES, not to the pattern: with links/tool -> /usr/bin/tool,
# `printf x > links/*` rewrote the binary while the pattern's own directory
# is in the repo, and a globbed directory skipped Rule B altogether. So `*`,
# `?` and `[...]` are expanded here as the shell expands them, from the
# directory a relative target is relative to (kept literal), and each match
# is judged where it lands. A match that is not a symlink lands in its own
# directory, so one per directory is enough. An expansion this hook cannot
# evaluate ($name, $(...)) is not expanded: see KNOWN BOUNDS.
_check_glob_b() { # $1 = path as written, $2 = literal dir ("" for /), $3 = the pattern below it
	local ms m dir=""
	case "$3" in
	*"$_DYN"*) return 0 ;;
	*[*?[]*) ;;
	*) return 0 ;;
	esac
	ms=$(_glob_matches "$2" "$3") ||
		hook_deny "symlink-write-guard" "could not expand '$(_shown "$1")' — failing closed"
	while IFS= read -r m; do
		case "$m" in
		"") continue ;;
		"!")
			hook_deny "symlink-write-guard" "REFUSED a write to '$(_shown "$1")' — a name it matches contains a newline, so this hook cannot check where that write lands. Rewrite the path, or use the audited bypass:
  SYMLINK_WRITE_GUARD_SKIP=1 SYMLINK_WRITE_GUARD_SKIP_REASON=\"why\" <command>"
			;;
		esac
		if [ ! -L "$m" ]; then
			[ "${m%/*}" != "$dir" ] || continue
			dir=${m%/*}
		fi
		# The refusal names the match: the pattern alone does not say which
		# name lands where.
		_check_rule_b "$1', which matches '$m" "$m"
	done <<M_EOF
$ms
M_EOF
}

# Rule A below a protected dir, for a target with wildcards (#2669). The walk
# stops at the first wildcard, but the shell does not: it expands
# `.claude/hooks/*/config` against the filesystem, so with .claude/hooks/link
# pointing elsewhere the write went through the link unchecked. Below an
# EXISTING protected dir, then, a glob is expanded the same way and every
# match is checked (_glob_symlink), while an expansion this hook cannot
# evaluate ($name, $(...)) can name anything there — a symlink, a `..` — and
# is refused. A part above the protected dir that cannot be resolved is left
# as it was: it matches nothing real.
_check_below() { # $1 = path as written, $2 = absolute, normalised pattern
	local rest=${2#/} comp head="" prev="" link
	while [ -n "$rest" ]; do
		case "$rest" in
		*/*)
			comp=${rest%%/*}
			rest=${rest#*/}
			;;
		*)
			comp=$rest
			rest=""
			;;
		esac
		head="$head/$comp"
		if [ "$prev" = ".claude" ]; then
			case "$comp" in
			scripts | hooks | _lib) break ;;
			esac
		fi
		prev=$comp
	done
	[ -n "$rest" ] && _is_pattern "$rest" && [ -d "$head" ] || return 0
	case "$rest" in
	*"$_DYN"*)
		hook_deny "symlink-write-guard" "REFUSED a write to '$(_shown "$1")' — below '$head' it holds an expansion this hook cannot evaluate (a variable, \$(...) or backticks), which can name anything there, a symlink or a '..' included. Write the path out literally, or use the audited bypass:
  SYMLINK_WRITE_GUARD_SKIP=1 SYMLINK_WRITE_GUARD_SKIP_REASON=\"why\" <command>"
		;;
	esac
	link=$(_glob_symlink "$head" "$rest") ||
		hook_deny "symlink-write-guard" "could not expand '$(_shown "$1")' below '$head' — failing closed"
	[ -z "$link" ] || _deny_symlink "$1" "$link" "$(readlink "$link" 2>/dev/null)"
}

_check_pattern() { # $1 = path as written, $2 = absolute, normalised pattern
	local c
	while IFS= read -r c; do
		[ -n "$c" ] || continue
		_check_rule_a "$1" "$c"
		_check_below "$1" "$c"
	done <<C_EOF
$(_pattern_candidates "$2")
C_EOF
}

_check_a() { # $1 = path as written, $2 = absolute, normalised path, $3 = T or G
	if [ "$3" = "G" ]; then
		_check_pattern "$1" "$2"
	else
		_check_rule_a "$1" "$2"
	fi
}

# A `..` climbs out of where the kernel IS, not out of the path as written:
# with .claude/scripts -> ../scripts, `.claude/scripts/../victim.sh` is the
# repo's victim.sh, while the lexical form `.claude/victim.sh` names no
# protected dir at all. So every prefix a `..` climbs out of is checked by
# Rule A first; a protected symlink there means the write goes through it.
_check_dotdot() { # $1 = path as written, $2 = absolute path, not normalised, $3 = T or G
	local rest comp out=""
	case "/$2/" in
	*/../*) ;;
	*) return 0 ;;
	esac
	rest=${2#/}
	while [ -n "$rest" ]; do
		case "$rest" in
		*/*)
			comp=${rest%%/*}
			rest=${rest#*/}
			;;
		*)
			comp=$rest
			rest=""
			;;
		esac
		case "$comp" in
		"" | .) ;;
		..)
			_check_a "$1" "${out:-/}" "$3"
			out=${out%/*}
			;;
		*) out="$out/$comp" ;;
		esac
	done
}

_check_abs() { # $1 = path as written, $2 = absolute candidate, $3 = T or G, $4 = the literal dir it is relative to ("" when absolute)
	local cand dest c out
	_check_dotdot "$1" "$2" "$3"
	cand=$(_norm "$2")
	_check_a "$1" "$cand" "$3"
	# With a `..` the write lands where the kernel takes it (_phys): Rule A
	# checks that form too, and Rule B judges only that one.
	dest=$cand
	case "/$2/" in
	*/../*)
		_phys_or_deny "a write to '$(_shown "$1")'" "$2"
		out=$_PHYS
		dest=${out##*"$_nl"}
		while IFS= read -r c; do
			[ -n "$c" ] && [ "$c" != "$cand" ] && _check_a "$1" "$c" "$3"
		done <<P_EOF
$out
P_EOF
		;;
	esac
	# Rule B for a pattern: on the pattern itself when its directory part is
	# literal (no match leaves the name as written), and on every match. The
	# pattern is expanded as written, `..` and all: the kernel resolves it.
	if [ "$3" = "T" ] || ! _is_pattern "$(dirname "$dest")"; then
		_check_rule_b "$1" "$dest"
	fi
	[ "$3" = "T" ] || _check_glob_b "$1" "$4" "${2#"$4"/}"
}

_check_target() { # $1 = path as written, $2 = T or G
	local t=$1 cu base
	case "$t" in
	/*)
		_check_abs "$t" "$t" "$2" ""
		return 0
		;;
	esac
	# Relative after a cd that could not be resolved: refuse it if it would
	# name a protected dir there, rather than guess where "there" is.
	if [ -n "$CUS" ]; then
		while IFS= read -r cu; do
			[ -n "$cu" ] || continue
			if _has_protected "$t" || _has_protected "$cu/$t"; then
				hook_deny "symlink-write-guard" "REFUSED a write to '$(_shown "$t")' — the command cd's to '$cu', which this hook cannot resolve, so it cannot check whether .claude/{scripts,hooks,_lib} there is a symlink. Write the absolute path instead, or use the audited bypass:
  SYMLINK_WRITE_GUARD_SKIP=1 SYMLINK_WRITE_GUARD_SKIP_REASON=\"why\" <command>"
			fi
		done <<CU_EOF
$CUS
CU_EOF
	fi
	while IFS= read -r base; do
		[ -n "$base" ] && _check_abs "$t" "$base/$t" "$2" "$base"
	done <<BASES_EOF
$BASES
BASES_EOF
}

while IFS= read -r t; do
	[ -n "$t" ] && _check_target "$t" T
done <<EOF
$TARGETS
EOF
while IFS= read -r t; do
	[ -n "$t" ] && _check_target "$t" G
done <<EOF
$PATTERNS
EOF

exit 0
