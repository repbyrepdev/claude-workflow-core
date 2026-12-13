#!/bin/bash
set -uo pipefail
# event: PreToolUse
# matcher: Bash|Write|Edit|MultiEdit|NotebookEdit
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
# WHAT IS INSPECTED — WRITE TOOLS ONLY (#2660). Bash, Write, Edit, MultiEdit
# and NotebookEdit. Everything else, Read above all, exits 0 before any
# parsing. v0.34.307 had no matcher and no tool filter, so a Read's file_path
# was treated as a write target: Reads of `.claude/hooks/*.sh` were refused,
# and hook-ack entries that only a Read can clear became a deadlock. The
# filter is enforced HERE as well as in the matcher above, because
# registrations made before the matcher existed still fire on every tool.
#
# HOW A BASH COMMAND IS READ. A quote- and heredoc-aware tokenizer (the awk
# program in _LEX_AWK, run by _lex), not a regex over the raw text:
#   Inspected:  `> path`, `>> path`, `>| path`, `N> path`, `&> path`,
#               `<> path`, every `tee` operand, `dd of=path`, and the
#               Write/Edit/MultiEdit `file_path` / NotebookEdit `notebook_path`.
#   Not writes: anything inside quotes, heredoc bodies, comments, fd
#               duplications (`2>&1`), input redirects. v0.34.307 grepped the
#               raw text, so prose like "a -> b" in a quoted argument or a
#               heredoc was taken for a redirect, and a quoted target with a
#               space (`> "/work/Media Stack/x"`) was cut at the space.
#   Expanded:   `$PWD`, `${PWD}`, `$HOME`, `${HOME}`, a leading `~`, and a
#               `cd`/`pushd` earlier in the command (relative targets are
#               checked against the payload cwd AND every cd target).
#   NOT parsed: cp, mv, install, ln, `sed -i`, and writes performed inside a
#               script this hook cannot see. Real gaps, listed so nobody
#               assumes coverage that is not here. A target built from any
#               other variable ($TEST_TMP/...) cannot be resolved and is
#               skipped; that is the fixture idiom the denial recommends.
#
# WHAT IS REFUSED:
#   A. A write whose path passes through a `.claude/{scripts,hooks,_lib}`
#      component AND traverses a SYMLINK at or below `.claude` — the
#      `.claude` dir itself, the protected dir, any deeper directory, or the
#      leaf file. Decided by the filesystem, not by the name: in this plugin
#      repo those three dirs are symlinks into the production tree, while in a
#      consumer repo they are REAL directories holding vendored mirrors, and
#      refusing those by name (v0.34.307) blocked every legitimate consumer
#      edit. A leaf that is itself a symlink (a mirror linked into the plugin
#      cache) is refused for the same reason. Independent of `git`: v0.34.307
#      decided "inside this repo" from `git rev-parse`, and any git error
#      silently turned the rule off.
#   B. A write landing in a PATH directory outside this repo — /usr/bin,
#      /usr/local/bin, /opt/homebrew/bin — relative or absolute. Installing a
#      tool is a job for a package manager, not a redirect.
#
# Bypass: SYMLINK_WRITE_GUARD_SKIP=1 as a leading assignment of the command
# (or exported), with SYMLINK_WRITE_GUARD_SKIP_REASON="why". Audit-logged
# through _lib/pipeline-skip.sh (jq-escaped, `gate:"symlink-write-guard"`);
# when the row cannot be written the bypass is REFUSED. The token is honoured
# only in the leading assignments of the FIRST command, because an
# unanchored match meant `echo SYMLINK_WRITE_GUARD_SKIP=1 > production.sh`
# disabled the guard using the very text it was about to write.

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

# Fail CLOSED on unreadable input, matching the sibling gate
# (pre-merge-cr-comments-gate.sh), whose own comment records that silently
# coercing a bad payload to {} hid real bugs.
PAYLOAD=$(cat 2>/dev/null) || hook_deny "symlink-write-guard" "stdin read failed — failing closed"
[ -n "$PAYLOAD" ] || hook_deny "symlink-write-guard" "empty hook payload — failing closed"
command -v jq >/dev/null 2>&1 ||
	hook_deny "symlink-write-guard" "jq not installed — this guard cannot parse its payload without it, and silently allowing writes is how both incidents happened. Install jq."
printf '%s' "$PAYLOAD" | jq -e . >/dev/null 2>&1 ||
	hook_deny "symlink-write-guard" "hook payload is not valid JSON — failing closed"

TOOL=$(printf '%s' "$PAYLOAD" | jq -r '.tool_name // ""')
# The `# matcher:` header is the ONE list of inspected tools. Registration
# reads it, and so does this filter, so the two cannot drift apart. A header
# that lost its matcher fails CLOSED: an empty list would otherwise wave
# every tool through.
_MATCHER=$(sed -n 's/^# matcher:[[:space:]]*//p' "${BASH_SOURCE[0]}" 2>/dev/null | head -n 1)
[ -n "$_MATCHER" ] ||
	hook_deny "symlink-write-guard" "could not read this hook's own '# matcher:' header, which is the list of tools it inspects — failing closed"
# An empty tool_name is inspected rather than waved through: a payload that
# does not say what it is may still carry a command or a file_path.
if [ -n "$TOOL" ]; then
	case "|$_MATCHER|" in
	*"|$TOOL|"*) ;;
	*) exit 0 ;;
	esac
fi

CMD=""
FILE_PATH=""
if [ "$TOOL" = "Bash" ] || [ -z "$TOOL" ]; then
	CMD=$(printf '%s' "$PAYLOAD" | jq -r '.tool_input.command // ""')
fi
if [ "$TOOL" != "Bash" ]; then
	FILE_PATH=$(printf '%s' "$PAYLOAD" | jq -r '.tool_input.file_path // .tool_input.notebook_path // ""')
fi
CWD=$(printf '%s' "$PAYLOAD" | jq -r '.cwd // ""')
[ -n "$CWD" ] || CWD=$PWD

# --- tokenizer --------------------------------------------------------------
# One awk pass. Characters are split ONCE into an array, so the scan is linear
# even for a command carrying a large heredoc (bash substring indexing would
# be quadratic). Output protocol, one record per line:
#   A<TAB>NAME=value   a leading assignment of the FIRST simple command
#   T<TAB>path         a write target (expanded; absolute or relative)
#   U<TAB>raw          a write target that depends on an unexpanded variable
#   C<TAB>path         a cd/pushd target;  CU<TAB>raw  one that cannot be resolved
#   X<TAB>raw          a write target containing a newline (cannot be checked)
#   E<TAB>incomplete   unterminated quote / substitution: the parse is partial
# The append-both-streams operator is spelled "&" ">>" below: written as one
# literal it trips the bash-4 lexical gate, which cannot tell awk from bash.
# shellcheck disable=SC2016 # the awk program is single-quoted on purpose
_LEX_AWK='
function addc(x, quoted) {
	if (!wstarted && !quoted && x == "~") wtil = 1
	if (quoted && wqpos < 0) wqpos = length(w)
	w = w x; wstarted = 1
}
function emit_word() {
	if (!wstarted) return
	ntok++; tt[ntok] = "W"; tv[ntok] = w; tdyn[ntok] = wdyn; ttil[ntok] = wtil; tqp[ntok] = wqpos
	if (want_delim) { hd_n++; hd_delim[hd_n] = w; hd_dash[hd_n] = want_dash; want_delim = 0 }
	w = ""; wstarted = 0; wdyn = 0; wtil = 0; wqpos = -1
}
function emit_op(o) {
	emit_word()
	ntok++; tt[ntok] = "O"; tv[ntok] = o
	# fd-prefixed too (`3<<EOF`): matching only the bare operator left such
	# a heredoc body to be lexed as commands.
	if (o ~ /^[0-9]*<<-?$/) { want_delim = 1; want_dash = (o ~ /-$/) }
}
# A $(...) / `...` / >(...) / <(...) is a nested command: its tokens are
# fenced by <SUB / >SUB so the second pass analyses them with their own
# state, and the word being built around it is suspended, then resumed.
function push_cmd(kind) {
	fd++; fstack[fd] = kind; fdepth[fd] = 0
	sw[fd] = w; swst[fd] = wstarted; swtil[fd] = wtil; swqp[fd] = wqpos
	w = ""; wstarted = 0; wdyn = 0; wtil = 0; wqpos = -1
	ntok++; tt[ntok] = "O"; tv[ntok] = "<SUB"
}
function pop_cmd() {
	emit_word()
	ntok++; tt[ntok] = "O"; tv[ntok] = ">SUB"
	w = sw[fd]; wstarted = swst[fd]; wdyn = 1; wtil = swtil[fd]; wqpos = swqp[fd]
	fd--
}
function radix(s, base,   i, v) {
	v = 0
	for (i = 1; i <= length(s); i++) v = v * base + index("0123456789abcdef", tolower(substr(s, i, 1))) - 1
	return v
}
# ANSI-C quoting is decoded the way bash decodes it, so an escape cannot
# hide a path: the ANSI-C form of \x2eclaude/hooks/x IS .claude/hooks/x.
# A \u or \U escape above ASCII is kept raw (no protected name needs it).
# (No apostrophe may appear anywhere in this program: it lives inside a
# single-quoted bash string.)
function ansic(s,   out, i, n, ch, nx, d, lim, set) {
	out = ""; n = length(s); i = 1
	while (i <= n) {
		ch = substr(s, i, 1)
		if (ch != "\\" || i == n) { out = out ch; i++; continue }
		nx = substr(s, i + 1, 1)
		if (nx == "x" || nx == "u" || nx == "U" || nx ~ /[0-7]/) {
			if (nx ~ /[0-7]/) { set = "01234567"; lim = 3; i += 1 }
			else { set = "0123456789abcdefABCDEF"; lim = (nx == "x") ? 2 : (nx == "u" ? 4 : 8); i += 2 }
			d = ""
			while (length(d) < lim && i <= n && index(set, substr(s, i, 1)) > 0) { d = d substr(s, i, 1); i++ }
			if (d == "") { out = out "\\" nx; continue }
			if (radix(d, (set == "01234567") ? 8 : 16) < 128) out = out sprintf("%c", radix(d, (set == "01234567") ? 8 : 16))
			else out = out "\\" nx d
			continue
		}
		if (nx == "n") out = out "\n"
		else if (nx == "t") out = out "\t"
		else if (nx == "r") out = out "\r"
		else if (nx == "a") out = out "\007"
		else if (nx == "b") out = out "\010"
		else if (nx == "e" || nx == "E") out = out "\033"
		else if (nx == "f") out = out "\014"
		else if (nx == "v") out = out "\013"
		else if (nx == "\\" || nx == "\047" || nx == "\"" || nx == "?") out = out nx
		else out = out "\\" nx
		i += 2
	}
	return out
}
function dollar(i, inD,   y, j, depth) {
	y = c[i + 1]
	if (y == "(" && c[i + 2] == "(") {
		j = i + 3; depth = 0
		while (j <= n) {
			if (c[j] == "(") depth++
			else if (c[j] == ")") { if (depth == 0 && c[j + 1] == ")") break; depth-- }
			j++
		}
		addc("$((...))", inD); wdyn = 1
		if (j > n) { incomplete = 1; return n + 1 }
		return j + 2
	}
	if (y == "(") { addc("$(...)", inD); wdyn = 1; push_cmd("C"); return i + 2 }
	if (y == "{") {
		j = i + 2
		while (j <= n && c[j] != "}") j++
		if (j > n) { incomplete = 1; return n + 1 }
		addc(substr(buf, i, j - i + 1), inD); wdyn = 1
		return j + 1
	}
	if (y == "\047" && !inD) {
		j = i + 2
		while (j <= n && c[j] != "\047") { if (c[j] == "\\") j++; j++ }
		if (j > n) { incomplete = 1; return n + 1 }
		addc(ansic(substr(buf, i + 2, j - i - 2)), 1)
		return j + 1
	}
	addc("$", inD); wdyn = 1
	return i + 1
}
function redir(i,   x, y, z, fdp) {
	x = c[i]; y = c[i + 1]; z = c[i + 2]
	# An all-digit, unquoted word glued to the operator is its fd number.
	fdp = ""
	if (wstarted && w ~ /^[0-9]+$/ && wqpos < 0 && !wdyn) { fdp = w; w = ""; wstarted = 0 }
	if (x == ">") {
		if (y == "(") { emit_op("PSUB"); push_cmd("P"); return i + 2 }
		if (y == ">") { emit_op(fdp ">>"); return i + 2 }
		if (y == "|") { emit_op(fdp ">|"); return i + 2 }
		if (y == "&") { emit_op(fdp ">&"); return i + 2 }
		emit_op(fdp ">"); return i + 1
	}
	if (y == "(") { emit_op("PSUB"); push_cmd("P"); return i + 2 }
	if (y == "<" && z == "<") { emit_op(fdp "<<<"); return i + 3 }
	if (y == "<" && z == "-") { emit_op(fdp "<<-"); return i + 3 }
	if (y == "<") { emit_op(fdp "<<"); return i + 2 }
	if (y == ">") { emit_op(fdp "<>"); return i + 2 }
	if (y == "&") { emit_op(fdp "<&"); return i + 2 }
	emit_op(fdp "<"); return i + 1
}
function skip_heredocs(i,   k, line, j, cmp) {
	for (k = hd_done + 1; k <= hd_n; k++) {
		while (i <= n) {
			j = i; line = ""
			while (j <= n && c[j] != "\n") { line = line c[j]; j++ }
			i = j + 1
			cmp = line
			if (hd_dash[k]) sub(/^\t+/, "", cmp)
			if (cmp == hd_delim[k]) break
		}
	}
	hd_done = hd_n
	return i
}
function is_assign(k) {
	if (!match(tv[k], /^[A-Za-z_][A-Za-z0-9_]*=/)) return 0
	return (tqp[k] < 0 || tqp[k] >= RLENGTH)
}
function resolve(k, s,   r) {
	r = s
	if (ttil[k] && (r == "~" || substr(r, 1, 2) == "~/")) r = home substr(r, 2)
	if (tdyn[k]) {
		if (r ~ /^\$PWD(\/|$)/) r = cwd substr(r, 5)
		else if (r ~ /^\$\{PWD\}(\/|$)/) r = cwd substr(r, 7)
		else if (r ~ /^\$HOME(\/|$)/) r = home substr(r, 6)
		else if (r ~ /^\$\{HOME\}(\/|$)/) r = home substr(r, 8)
		if (index(r, "$") > 0) return "\001" s
	}
	return r
}
function out(kind, k, s,   r) {
	r = resolve(k, s)
	if (index(r, "\n") > 0) { gsub(/\n/, "\\n", r); print "X\t" r; return }
	if (substr(r, 1, 1) == "\001") { r = substr(r, 2); gsub(/\n/, "\\n", r); print (kind == "T" ? "U" : "CU") "\t" r; return }
	print kind "\t" r
}
{ buf = buf $0 "\n" }
END {
	n = split(buf, c, "")
	i = 1; fd = 0; w = ""; wstarted = 0; wdyn = 0; wtil = 0; wqpos = -1
	while (i <= n) {
		x = c[i]
		top = (fd > 0) ? fstack[fd] : "N"
		if (top == "D") {
			if (x == "\"") { fd--; i++; continue }
			if (x == "\\") {
				y = c[i + 1]
				if (y == "\n") { i += 2; continue }
				if (y == "$" || y == "`" || y == "\"" || y == "\\") { addc(y, 1); i += 2; continue }
				addc(x, 1); i++; continue
			}
			if (x == "$") { i = dollar(i, 1); continue }
			if (x == "`") { addc("$(...)", 1); wdyn = 1; push_cmd("B"); i++; continue }
			addc(x, 1); i++; continue
		}
		if (top == "B" && x == "`") { pop_cmd(); i++; continue }
		if (x == " " || x == "\t") { emit_word(); i++; continue }
		if (x == "\n") {
			emit_word(); emit_op("NL"); i++
			if (hd_n > hd_done) i = skip_heredocs(i)
			continue
		}
		if (x == "\\") {
			y = c[i + 1]
			if (y == "\n") { i += 2; continue }
			if (i < n) { addc(y, 1); i += 2; continue }
			i++; continue
		}
		if (x == "\047") {
			if (wqpos < 0) wqpos = length(w)
			wstarted = 1
			j = i + 1
			while (j <= n && c[j] != "\047") { w = w c[j]; j++ }
			if (j > n) { incomplete = 1; i = n + 1; continue }
			i = j + 1; continue
		}
		if (x == "\"") {
			if (wqpos < 0) wqpos = length(w)
			wstarted = 1
			fd++; fstack[fd] = "D"; i++; continue
		}
		if (x == "$") { i = dollar(i, 0); continue }
		if (x == "`") { addc("$(...)", 0); wdyn = 1; push_cmd("B"); i++; continue }
		if (x == "#" && !wstarted) {
			while (i <= n && c[i] != "\n") i++
			continue
		}
		if (x == ">" || x == "<") { i = redir(i); continue }
		if (x == "&") {
			if (c[i + 1] == "&") { emit_op("&&"); i += 2; continue }
			if (c[i + 1] == ">" && c[i + 2] == ">") { emit_op("&" ">>"); i += 3; continue }
			if (c[i + 1] == ">") { emit_op("&>"); i += 2; continue }
			emit_op("&"); i++; continue
		}
		if (x == "|") {
			if (c[i + 1] == "|") { emit_op("||"); i += 2; continue }
			if (c[i + 1] == "&") { emit_op("|&"); i += 2; continue }
			emit_op("|"); i++; continue
		}
		if (x == ";") {
			if (c[i + 1] == ";") { emit_op(";;"); i += 2; continue }
			emit_op(";"); i++; continue
		}
		if (x == "(") {
			if (top == "C" || top == "P") fdepth[fd]++
			emit_op("("); i++; continue
		}
		if (x == ")") {
			if ((top == "C" || top == "P") && fdepth[fd] == 0) { pop_cmd(); i++; continue }
			if (top == "C" || top == "P") fdepth[fd]--
			emit_op(")"); i++; continue
		}
		addc(x, 0); i++
	}
	emit_word()
	if (fd > 0) incomplete = 1

	# Second pass: which words are write targets. A nested command gets a
	# fresh state; the state of the command around it is restored after.
	sp = 0; expect = ""; cmdpos = 1; in_tee = 0; tee_dd = 0; in_dd = 0
	in_cd = 0; cd_dd = 0; first = 1; seen = 0
	for (k = 1; k <= ntok; k++) {
		if (tt[k] == "O") {
			o = tv[k]
			if (o == "<SUB") {
				sp++; Se[sp] = expect; Sc[sp] = cmdpos; St[sp] = in_tee; Sd[sp] = tee_dd
				Sdd[sp] = in_dd; Sf[sp] = first; Scd[sp] = in_cd
				expect = ""; cmdpos = 1; in_tee = 0; tee_dd = 0; in_dd = 0; in_cd = 0; first = 0
				continue
			}
			if (o == ">SUB") {
				if (sp > 0) {
					expect = Se[sp]; cmdpos = Sc[sp]; in_tee = St[sp]; tee_dd = Sd[sp]
					in_dd = Sdd[sp]; first = Sf[sp]; in_cd = Scd[sp]; sp--
				}
				continue
			}
			if (o == "PSUB") continue
			if (o == "NL" || o == ";" || o == ";;" || o == "&" || o == "&&" || o == "||" || o == "|" || o == "|&" || o == "(" || o == ")") {
				expect = ""; cmdpos = 1; in_tee = 0; tee_dd = 0; in_dd = 0; in_cd = 0
				if (seen) first = 0
				continue
			}
			seen = 1
			if (o ~ /^[0-9]*(>|>>|>\||<>)$/ || o == "&>" || o == "&" ">>") { expect = "file"; continue }
			if (o ~ /^[0-9]*>&$/) { expect = "dup"; continue }
			expect = "skip"; continue
		}
		wv = tv[k]
		if (expect == "file") { out("T", k, wv); expect = ""; continue }
		if (expect == "dup") { if (wv !~ /^[0-9]+-?$/ && wv != "-") out("T", k, wv); expect = ""; continue }
		if (expect == "skip") { expect = ""; continue }
		seen = 1
		if (cmdpos && is_assign(k)) { if (first) print "A\t" wv; continue }
		atcmd = cmdpos; cmdpos = 0
		if (in_cd) {
			if (!cd_dd && wv == "--") { cd_dd = 1; continue }
			if (!cd_dd && wv ~ /^-/) continue
			out("C", k, wv); in_cd = 0; continue
		}
		if (in_tee) {
			if (!tee_dd && wv == "--") { tee_dd = 1; continue }
			if (!tee_dd && wv ~ /^-/) continue
			out("T", k, wv); continue
		}
		base = wv; sub(/.*\//, "", base)
		if (base == "tee") { in_tee = 1; tee_dd = 0; continue }
		if (base == "dd") { in_dd = 1; continue }
		if (in_dd && wv ~ /^of=/) { out("T", k, substr(wv, 4)); continue }
		if (atcmd && (wv == "cd" || wv == "pushd")) { in_cd = 1; cd_dd = 0; continue }
	}
	if (incomplete) print "E\tincomplete"
}'

_lex() { # stdin = command; stdout = records (see protocol above)
	LC_ALL=C awk -v cwd="$CWD" -v home="${HOME:-}" "$_LEX_AWK"
}

# --- bypass -------------------------------------------------------------------
INLINE_SKIP=0
INLINE_REASON=""
LEX_OUT=""
if [ -n "$CMD" ]; then
	# rc checked OUTSIDE the substitution so a failing awk denies in THIS
	# shell instead of being captured as text.
	_rc=0
	LEX_OUT=$(printf '%s' "$CMD" | _lex) || _rc=$?
	[ "$_rc" -eq 0 ] ||
		hook_deny "symlink-write-guard" "command tokenizer failed (awk rc=$_rc) — failing closed rather than treating an unparsed command as having no write targets"
	while IFS= read -r _rec; do
		case "$_rec" in
		"A	SYMLINK_WRITE_GUARD_SKIP=1") INLINE_SKIP=1 ;;
		"A	SYMLINK_WRITE_GUARD_SKIP_REASON="*) INLINE_REASON=${_rec#A	SYMLINK_WRITE_GUARD_SKIP_REASON=} ;;
		esac
	done <<EOF
$LEX_OUT
EOF
fi

# Returns NON-ZERO when the audit row could not be written. The bypass is
# sold as audit-logged; if the row does not land, that sentence is false and
# the escape hatch becomes an untracked hole, so the caller refuses.
#
# Through _lib/pipeline-skip.sh, the designated single writer for this log:
# jq escapes the reason (v0.34.307 escaped by hand and missed tabs and
# control characters, which jq then rejected), and every row carries a `gate`
# so session-start-report.sh can tell these apart from pre-push bypasses. The
# reason comes from the INLINE assignment when there is one: a hook does not
# inherit the command's environment, so the inline form — the one the denial
# advertises — used to be logged as "unstated".
#
# The writer's own diagnostic is KEPT (in _AUDIT_ERR) and quoted in the
# refusal, so the operator learns WHY the row did not land.
_AUDIT_ERR=""
_audit_bypass() {
	local root lib reason
	root=$(git -C "$CWD" rev-parse --show-toplevel 2>/dev/null) || root=$CWD
	lib="${HOOK_DIR}/../_lib/pipeline-skip.sh"
	if [ ! -f "$lib" ]; then
		_AUDIT_ERR="$lib not found next to this hook"
		return 1
	fi
	# shellcheck source=../_lib/pipeline-skip.sh
	if ! source "$lib"; then
		_AUDIT_ERR="could not source $lib"
		return 1
	fi
	reason=${INLINE_REASON:-${SYMLINK_WRITE_GUARD_SKIP_REASON:-unstated}}
	_AUDIT_ERR=$(
		cd "$root" 2>&1 || exit 1
		PIPELINE_GATE_SKIP_REASON=$reason pipeline_skip_log "symlink-write-guard" 2>&1 >/dev/null
	)
}

_bypass_or_deny() {
	_audit_bypass && exit 0
	hook_deny "symlink-write-guard" "bypass REFUSED — the audit row could not be written to .claude/logs/pipeline-skip.jsonl (${_AUDIT_ERR:-no diagnostic}), and an unlogged bypass is not a bypass this guard offers. Fix the log path, then retry."
}

if [ "$INLINE_SKIP" = "1" ] || [ "${SYMLINK_WRITE_GUARD_SKIP:-0}" = "1" ]; then
	_bypass_or_deny
fi

# --- collect targets ----------------------------------------------------------
TARGETS=""
BASES=$CWD
CD_UNRESOLVED=""
[ -n "$FILE_PATH" ] && TARGETS=$FILE_PATH
_incomplete=0
while IFS= read -r _rec; do
	case "$_rec" in
	"T	"*) TARGETS=$(printf '%s\n%s' "$TARGETS" "${_rec#T	}") ;;
	"C	"*)
		_cdt=${_rec#C	}
		case "$_cdt" in
		/*) ;;
		*) _cdt="$CWD/$_cdt" ;;
		esac
		BASES=$(printf '%s\n%s' "$BASES" "$_cdt")
		;;
	"CU	"*) CD_UNRESOLVED=${_rec#CU	} ;;
	"X	"*)
		hook_deny "symlink-write-guard" "REFUSED: a write target contains a newline ('${_rec#X	}'), so this hook cannot check where it lands. Rewrite the path, or use the audited bypass."
		;;
	"E	"*) _incomplete=1 ;;
	esac
done <<EOF
$LEX_OUT
EOF

# A command the tokenizer could not finish (an unterminated quote or
# substitution) is not treated as having no targets: every word that names a
# protected dir becomes a candidate, and Rule A decides from the filesystem.
if [ "$_incomplete" = "1" ]; then
	# grep rc 1 is "no match" — a real, empty answer. Anything else is the
	# scan itself failing, and a failed safety scan must not read as "no
	# candidates", which would end in exit 0.
	_rc=0
	_cand=$(printf '%s\n' "$CMD" | grep -oE '[^[:space:]"'"'"'<>|;&()]*\.claude/(scripts|hooks|_lib)(/[^[:space:]"'"'"'<>|;&()]*)?' 2>/dev/null) || _rc=$?
	[ "$_rc" -le 1 ] ||
		hook_deny "symlink-write-guard" "the fallback scan of an unparseable command failed (grep rc=$_rc) — failing closed"
	[ -n "$_cand" ] && TARGETS=$(printf '%s\n%s' "$TARGETS" "$_cand")
fi

[ -n "$(printf '%s' "$TARGETS" | tr -d '[:space:]')" ] || exit 0

REPO_ROOT=$(git -C "$CWD" rev-parse --show-toplevel 2>/dev/null) || REPO_ROOT=""

_deny_symlink() { # $1 = path written, $2 = why, $3 = where it really goes (optional)
	local real_hint=""
	[ -n "${3:-}" ] && real_hint=" (here: '$3')"
	hook_deny "symlink-write-guard" "REFUSED a write to '$1' — $2

This is the shape that replaced /opt/homebrew/bin/brew with a stub, and that
replaced a production helper with a test fixture. Both succeeded silently; the
damage surfaced much later.

If this is a TEST FIXTURE: build the path from your \$TEST_TMP so it lands in
a temp dir — e.g. \"\\\$TEST_TMP/.claude/scripts/x.sh\". A temp path is allowed.

If you really mean to change the production file: edit the real path the
symlink points to$real_hint, so the change shows up in the diff.

Bypass (audit-logged to .claude/logs/pipeline-skip.jsonl):
  SYMLINK_WRITE_GUARD_SKIP=1 SYMLINK_WRITE_GUARD_SKIP_REASON=\"why\" <command>"
}

_has_protected() { # $1 = path; rc 0 when it passes through .claude/{scripts,hooks,_lib}
	case "/$1/" in
	*/.claude/scripts/* | */.claude/hooks/* | */.claude/_lib/*) return 0 ;;
	esac
	return 1
}

# Rule A. Echoes "<symlink>\t<its target>" for the first symlink at or below
# the protected `.claude` dir, rc 0; rc 1 when the path is symlink-free there.
# Walks the path AS WRITTEN, component by component, so a not-yet-existing
# tail (a fixture's new subdirectory) is simply where the walk stops.
_protected_symlink() { # $1 = absolute path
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
		[ -n "$comp" ] || continue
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

_check_rule_a() { # $1 = path as written, $2 = absolute candidate
	local hit link dest
	_has_protected "$2" || return 0
	hit=$(_protected_symlink "$2") || return 0
	link=${hit%%	*}
	dest=${hit#*	}
	_deny_symlink "$1" "'$link' is a SYMLINK (-> '$dest'), so this write lands on whatever it points to, not at the path written" "$dest"
}

_check_rule_b() { # $1 = path as written, $2 = absolute candidate
	local t_dir t_real d d_real on_path=0 old_ifs
	t_dir=$(dirname "$2")
	[ -d "$t_dir" ] || return 0
	t_real=$(cd "$t_dir" 2>/dev/null && pwd -P) || return 0
	if [ -n "$REPO_ROOT" ]; then
		case "$t_real/" in
		"$REPO_ROOT"/*) return 0 ;;
		esac
	fi
	case "$t_real" in
	/tmp/* | /private/tmp/* | /var/folders/* | /private/var/folders/*) return 0 ;;
	esac
	old_ifs=$IFS
	IFS=:
	for d in $PATH; do
		[ -n "$d" ] || continue
		d_real=$(cd "$d" 2>/dev/null && pwd -P) || continue
		if [ "$d_real" = "$t_real" ]; then
			on_path=1
			break
		fi
	done
	IFS=$old_ifs
	[ "$on_path" = "1" ] || return 0
	_deny_symlink "$1" "'$t_real' is on \$PATH and outside this repo — writing there replaces a binary other tools resolve"
}

while IFS= read -r t; do
	[ -n "$t" ] || continue
	case "$t" in
	/*)
		_check_rule_a "$t" "$t"
		_check_rule_b "$t" "$t"
		;;
	*)
		# Relative: the shell resolves it against wherever the command has
		# cd'd to by then. Every candidate base is checked; when a cd target
		# could not be resolved, a protected relative write cannot be checked
		# at all, and is refused with the remedy instead of guessed at.
		if [ -n "$CD_UNRESOLVED" ] && _has_protected "$t"; then
			hook_deny "symlink-write-guard" "REFUSED a write to '$t' — the command cd's to '$CD_UNRESOLVED', which this hook cannot resolve, so it cannot check whether .claude/{scripts,hooks,_lib} there is a symlink. Write the absolute path instead, or use the audited bypass:
  SYMLINK_WRITE_GUARD_SKIP=1 SYMLINK_WRITE_GUARD_SKIP_REASON=\"why\" <command>"
		fi
		while IFS= read -r _base; do
			[ -n "$_base" ] || continue
			_check_rule_a "$t" "$_base/${t#./}"
			_check_rule_b "$t" "$_base/${t#./}"
		done <<BASES_EOF
$BASES
BASES_EOF
		;;
	esac
done <<EOF
$TARGETS
EOF

exit 0
