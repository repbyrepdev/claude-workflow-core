#!/bin/bash
set -u
# _lib/shell-write-targets.sh — which paths does a shell command WRITE, and
# where does it cd? (#2660) And does it run a given program, with which words?
# (#2717) A quote-, heredoc- and substitution-aware tokenizer for PreToolUse
# guards, so that a guard reasons about what the command really does instead of
# grepping its raw text. The raw-text approach it replaced read quoted prose and
# heredoc bodies as redirects and cut a quoted target at its first space.
#
# Usage:
#   source "$LIB/shell-write-targets.sh"
#   printf '%s' "$cmd" | shell_write_targets "$HOME"
# rc 0 with records on stdout; non-zero only when awk itself failed (a caller
# that guards something must then fail CLOSED).
#   printf '%s' "$cmd" | shell_runs git
# one line per simple command that runs git, as in the R record below; see the
# function for its rc.
#
# Records, one per line (TAB after the kind):
#   A  NAME=value  a leading assignment of the FIRST simple command (the
#                  value's newlines are encoded as \036, an unexpandable
#                  part is *)
#   T  path        a write target, fully known: absolute, or relative to the
#                  directory the command is in at that point (`$PWD/x` comes
#                  out as the relative `x`, so a caller resolves it against
#                  every cd target exactly like any relative path)
#   G  pattern     a write target with wildcards: unquoted glob/brace
#                  characters, kept as written, or an expansion this lexer
#                  cannot evaluate (`$name`, `$(...)`, backticks), each one
#                  \034. The two stay apart because a caller can expand a
#                  glob against the filesystem, while an expansion can name
#                  anything (#2669). So a target with a STATIC protected part
#                  (`.claude/hooks/$n.sh`) stays checkable, and one whose
#                  first component is dynamic (`$TEST_TMP/...`) matches
#                  nothing real
#   C  path        a cd/pushd target, known; relative to the previous cd. A
#                  bare `cd` is the home directory
#   CU pattern     a cd/pushd target that cannot be resolved (`cd -`, an
#                  expansion, a glob, a newline), an expansion shown as `*`
#   X  text        a write target containing a newline (\n shown escaped,
#                  an expansion as `*`)
#   Q  text        a write target that is a pattern (as for G) and ALSO holds
#                  a quoted wildcard character (* ? [ {), which the shell
#                  takes as a plain character: `'links[ab]'/*`. The quotes are
#                  gone from the text, so a caller cannot tell which of its
#                  wildcards the shell expands, and refuses it (#2669). An
#                  expansion is shown as `*`. Without an unquoted wildcard or
#                  an expansion the word stays T, a literal path
#   S  code        shell code hidden in a string, to be lexed in its own
#                  right (newlines as \036): the operand of a shell's -c
#                  (`bash -c`, `sh -lc`, also after sudo/xargs), `eval`'s
#                  arguments, a heredoc or here-string a shell reads as its
#                  script (`bash <<EOF`, `<<EOF sh`, `cat <<EOF | bash`,
#                  `sh <<< 'code'`; decided once the command has ended, so
#                  `bash script.sh <<EOF` stays data), and the text of a
#                  ${...} expansion that holds a substitution
#   E  incomplete  the input ends inside a quote, substitution, arithmetic
#                  or heredoc: what came before is reported, the rest is not
#   R  words       only with -v run=NAME: a simple command that runs NAME, by
#                  any path, in command position or anywhere after a wrapper.
#                  All its words, assignments and wrappers included, each one
#                  followed by \035; a newline in a word is \036, an expansion
#                  \034
#
# What counts as a write: > >> >| <> &> &>> >& N>... (with a file, not an fd
# number), zsh's >! >>! >>| &>|, every operand of a `tee` in command position
# (also after sudo/env/command/builtin/exec/nohup/nice/time/stdbuf/timeout/xargs), and
# `dd of=`. NOT parsed: cp, mv, install, ln, `sed -i`, and writes inside a
# script or function this lexer cannot see; nor a heredoc that reaches a
# shell through a ( ) or { } group. Inside `[[ ]]`, across && || and
# parentheses, `<`/`>` compare. A substitution counts wherever bash runs it:
# inside arithmetic, inside ${...}, and in the body of a heredoc whose
# delimiter is unquoted, whatever command reads that body.
#
# Cost: linear in the input. Lines are lexed one at a time (a heredoc body
# only when its delimiter is unquoted and the line holds a $ or a backtick),
# and a word, an ANSI-C quote and a ${...} are each collected as pieces
# joined pairwise at the end: on macOS awk, appending one character at a time
# to a growing string, or `sub(/.*\//, ...)` on a long slash-free word, is
# quadratic — a 200 KB argument took minutes, longer than a hook timeout,
# and a timed-out PreToolUse hook does not block the call.
#
# The awk program lives in a single-quoted string, so it contains no
# apostrophe anywhere (\047 is used in code). The append-both-streams
# operator is written as "&" ">>": as one literal it would trip the bash-4
# lexical gate, which cannot tell awk from bash.

# shellcheck disable=SC2016 # the awk program is single-quoted on purpose
_SHELL_WRITE_TARGETS_AWK='
# ---- word buffer: pieces, joined pairwise once ---------------------------
function wreset(   k) {
	for (k = 1; k <= wn; k++) delete wp[k]
	wn = 0; wlen = 0; wstarted = 0; wdyn = 0; wtil = 0; wqpos = -1; wglob = 0; wqglob = 0
}
# wglob: an UNQUOTED wildcard character; wqglob: a quoted one, a plain
# character to the shell (see the Q record).
function wadd(x, quoted) {
	if (!wstarted && !quoted && x == "~") wtil = 1
	if (quoted && wqpos < 0) wqpos = wlen
	if (quoted && !wqglob && (index(x, "*") || index(x, "?") || index(x, "[") || index(x, "{"))) wqglob = 1
	wp[++wn] = x; wlen += length(x); wstarted = 1
}
function wtext(   m, k) {
	while (wn > 1) {
		m = 0
		for (k = 1; k <= wn; k += 2) { m++; wp[m] = (k < wn) ? wp[k] wp[k + 1] : wp[k] }
		for (k = m + 1; k <= wn; k++) delete wp[k]
		wn = m
	}
	return (wn == 1) ? wp[1] : ""
}
# An expansion this lexer cannot evaluate: one \034 marker character.
function dynmark(quoted) { wadd("\034", quoted); wdyn = 1 }
function emit_word(   t) {
	if (!wstarted) return
	t = wtext()
	ntok++; tt[ntok] = "W"; tv[ntok] = t; tdyn[ntok] = wdyn; ttil[ntok] = wtil
	tqp[ntok] = wqpos; tglob[ntok] = wglob; tqglob[ntok] = wqglob
	# Any quoting in the delimiter (single quotes, <<"EOF", <<\EOF) makes the
	# body literal; unquoted, the body is expanded.
	if (want_delim) { hd_n++; hd_delim[hd_n] = t; hd_dash[hd_n] = want_dash; hd_q[hd_n] = (wqpos >= 0); want_delim = 0 }
	wreset()
}
function emit_op(o) {
	emit_word()
	ntok++; tt[ntok] = "O"; tv[ntok] = o
	# The heredoc this operator opens gets the next index: its body may turn
	# out to be CODE (fed to a shell), which the second pass decides.
	if (o == "<<" || o == "<<-") { want_delim = 1; want_dash = (o == "<<-"); hd_tok[ntok] = hd_n + 1 }
}
# Pairwise join of arr[1..cnt] with sep after each element (O(n log n)).
function pjoin(arr, cnt, sep,   m, k, jb, t) {
	for (k = 1; k <= cnt; k++) jb[k] = arr[k] sep
	while (cnt > 1) {
		m = 0
		for (k = 1; k <= cnt; k += 2) { m++; jb[m] = (k < cnt) ? jb[k] jb[k + 1] : jb[k] }
		for (k = m + 1; k <= cnt; k++) delete jb[k]
		cnt = m
	}
	t = (cnt == 1) ? jb[1] : ""
	return t
}
# The ANSI-C quote buffer and the ${...} buffer grow the same way: pieces,
# joined once when the quote or expansion closes.
function aclear(   k) { for (k = 1; k <= apn; k++) delete ap[k]; apn = 0 }
function xclear(   k) { for (k = 1; k <= xpn; k++) delete xp[k]; xpn = 0 }
function hd_body(idx,   k, cnt, lines) {
	cnt = hlc[idx] + 0
	for (k = 1; k <= cnt; k++) lines[k] = hl[idx, k]
	return pjoin(lines, cnt, "\n")
}
# Shell code inside a string: re-lexed by the caller (its newlines as \036).
function emit_code(s) { gsub(/\n/, "\036", s); print "S\t" s }
# A nested command ($(...), backticks, <(...), >(...)): its tokens are fenced
# by <SUB / >SUB so the second pass gives them their own state, and the word
# around it is suspended, then resumed.
function push_sub(kind) {
	nest++; fs[nest] = kind; fdep[nest] = 0
	sw[nest] = wtext(); swst[nest] = wstarted; swdyn[nest] = wdyn
	swtil[nest] = wtil; swqp[nest] = wqpos; swglob[nest] = wglob; swlen[nest] = wlen
	swqg[nest] = wqglob
	wreset()
	ntok++; tt[ntok] = "O"; tv[ntok] = "<SUB"
}
function pop_sub() {
	emit_word()
	ntok++; tt[ntok] = "O"; tv[ntok] = ">SUB"
	wreset()
	if (swst[nest]) { wp[1] = sw[nest]; wn = 1 }
	wstarted = swst[nest]; wdyn = swdyn[nest]; wtil = swtil[nest]
	wqpos = swqp[nest]; wglob = swglob[nest]; wlen = swlen[nest]; wqglob = swqg[nest]
	nest--
}
function radix(s, base,   i, v) {
	v = 0
	for (i = 1; i <= length(s); i++) v = v * base + index("0123456789abcdef", tolower(substr(s, i, 1))) - 1
	return v
}
# ANSI-C quoting, decoded the way bash decodes it, so an escape cannot hide a
# path: the ANSI-C form of \x2eclaude/hooks/x IS .claude/hooks/x. An escape
# above ASCII is kept as written (no protected name needs one).
function ansic(s,   op, on, cs, i, n, ch, nx, d, lim, set, base, start, v) {
	n = split(s, cs, ""); on = 0; i = 1
	while (i <= n) {
		ch = cs[i]
		if (ch != "\\" || i == n) { op[++on] = ch; i++; continue }
		nx = cs[i + 1]; start = i
		if (nx == "x" || nx == "u" || nx == "U" || nx ~ /[0-7]/) {
			if (nx ~ /[0-7]/) { set = "01234567"; base = 8; lim = 3; i += 1 }
			else {
				set = "0123456789abcdefABCDEF"; base = 16; i += 2
				if (nx == "x") lim = 2
				else if (nx == "u") lim = 4
				else lim = 8
			}
			d = ""
			while (length(d) < lim && i <= n && index(set, cs[i]) > 0) { d = d cs[i]; i++ }
			if (d == "") { op[++on] = "\\" nx; continue }
			v = radix(d, base)
			if (v < 128) op[++on] = sprintf("%c", v)
			else op[++on] = substr(s, start, i - start)
			continue
		}
		if (nx == "n") op[++on] = "\n"
		else if (nx == "t") op[++on] = "\t"
		else if (nx == "r") op[++on] = "\r"
		else if (nx == "a") op[++on] = "\007"
		else if (nx == "b") op[++on] = "\010"
		else if (nx == "e" || nx == "E") op[++on] = "\033"
		else if (nx == "f") op[++on] = "\014"
		else if (nx == "v") op[++on] = "\013"
		else if (nx == "\\" || nx == "\047" || nx == "\"" || nx == "?") op[++on] = nx
		else op[++on] = "\\" nx
		i += 2
	}
	return pjoin(op, on, "")
}
function open_quote(kind) {
	nest++; fs[nest] = kind
	wstarted = 1
	if (wqpos < 0) wqpos = wlen
}
function dollar(i, inD,   y, j, name) {
	y = c[i + 1]
	if (y == "(" && c[i + 2] == "(") { dynmark(inD); nest++; fs[nest] = "M"; fdep[nest] = 0; return i + 3 }
	if (y == "(") { dynmark(inD); push_sub("C"); return i + 2 }
	if (y == "{") { nest++; fs[nest] = "X"; xclear(); xq = ""; xdepth = 0; xin = inD; return i + 2 }
	if (y == "\047" && !inD) { open_quote("A"); aclear(); return i + 2 }
	if (y == "\"" && !inD) { open_quote("D"); return i + 2 }
	if (y ~ /[A-Za-z_]/) {
		# c[] is $0 split: the name is one substr, not grown a character
		# at a time.
		j = i + 1
		while (j <= n && c[j] ~ /[A-Za-z0-9_]/) j++
		name = substr($0, i + 1, j - i - 1)
		# $PWD and $HOME at the START of a word are resolvable; anything
		# else is opaque. "Start" is no text yet: an opening quote starts
		# the word but adds nothing, and "$PWD/x" is the common spelling.
		if (wlen == 0 && (name == "PWD" || name == "HOME")) { wadd("$" name, inD); wdyn = 1 }
		else dynmark(inD)
		return j
	}
	if (y ~ /[0-9@*#?$!-]/) { dynmark(inD); return i + 2 }
	wadd("$", inD); return i + 1
}
function xstep(i,   x, xbuf) {
	x = c[i]
	if (xq != "") {
		if (x == xq) xq = ""
		else if (x == "\\" && xq == "\"" && i < n) { xp[++xpn] = x c[i + 1]; return i + 2 }
		xp[++xpn] = x; return i + 1
	}
	if (x == "\047" || x == "\"") { xq = x; xp[++xpn] = x; return i + 1 }
	if (x == "\\" && i < n) { xp[++xpn] = x c[i + 1]; return i + 2 }
	if (x == "$" && c[i + 1] == "{") { xdepth++; xp[++xpn] = "${"; return i + 2 }
	if (x == "}") {
		if (xdepth > 0) { xdepth--; xp[++xpn] = x; return i + 1 }
		nest--
		xbuf = pjoin(xp, xpn, ""); xclear()
		# A substitution inside the expansion (${x:-$(cmd)}) still runs:
		# the expansion text is handed on as code, in token order, and the
		# second pass emits it for the caller to lex.
		if (index(xbuf, "$(") > 0 || index(xbuf, "`") > 0) { ntok++; tt[ntok] = "S"; tv[ntok] = xbuf }
		if (wlen == 0 && (xbuf == "PWD" || xbuf == "HOME")) { wadd("${" xbuf "}", xin); wdyn = 1 }
		else dynmark(xin)
		return i + 1
	}
	xp[++xpn] = x; return i + 1
}
function redir(i,   x, y, z) {
	x = c[i]; y = c[i + 1]; z = c[i + 2]
	# An all-digit unquoted word glued to the operator is its fd number.
	if (wstarted && wqpos < 0 && !wdyn && wlen <= 9 && wtext() ~ /^[0-9]+$/) wreset()
	if (y == "(") { emit_word(); push_sub("R"); return i + 2 }
	if (x == ">") {
		if (y == ">") {
			if (z == "|" || z == "!") { emit_op(">>|"); return i + 3 }
			emit_op(">>"); return i + 2
		}
		if (y == "|" || y == "!") { emit_op(">|"); return i + 2 }
		if (y == "&") { emit_op(">&"); return i + 2 }
		emit_op(">"); return i + 1
	}
	if (y == "<" && z == "<") { emit_op("<<<"); return i + 3 }
	if (y == "<" && z == "-") { emit_op("<<-"); return i + 3 }
	if (y == "<") { emit_op("<<"); return i + 2 }
	if (y == ">") { emit_op("<>"); return i + 2 }
	if (y == "&") { emit_op("<&"); return i + 2 }
	emit_op("<"); return i + 1
}
function step(i,   x, y, z, top) {
	x = c[i]; top = nest ? fs[nest] : "N"
	if (top == "S") {
		if (x == "\047") { nest--; return i + 1 }
		wadd(x, 1); return i + 1
	}
	if (top == "A") {
		if (x == "\\") { if (i < n) { ap[++apn] = x c[i + 1]; return i + 2 } ap[++apn] = x; return i + 1 }
		if (x == "\047") { nest--; wadd(ansic(pjoin(ap, apn, "")), 1); aclear(); return i + 1 }
		ap[++apn] = x; return i + 1
	}
	if (top == "X") return xstep(i)
	if (top == "H") {
		# A heredoc body whose delimiter is unquoted is EXPANDED: text,
		# except that $name, ${...}, $((...)), $(...) and backticks expand,
		# so a substitution there runs whatever command reads the body. A
		# backslash escapes only $, ` and \ in it.
		if (x == "\\") { y = c[i + 1]; if (y == "$" || y == "`" || y == "\\") return i + 2; return i + 1 }
		if (x == "$") return dollar(i, 1)
		if (x == "`") { push_sub("B"); return i + 1 }
		return i + 1
	}
	if (top == "M") {
		# A command substitution inside arithmetic still runs.
		if (x == "$" && c[i + 1] == "(" && c[i + 2] != "(") { push_sub("C"); return i + 2 }
		if (x == "`") { push_sub("B"); return i + 1 }
		if (x == "(") { fdep[nest]++; return i + 1 }
		if (x == ")") {
			if (fdep[nest] == 0 && c[i + 1] == ")") { nest--; return i + 2 }
			if (fdep[nest] > 0) fdep[nest]--
		}
		return i + 1
	}
	if (top == "D") {
		if (x == "\"") { nest--; return i + 1 }
		if (x == "\\") {
			if (i == n) { cont = 1; return i + 1 }
			y = c[i + 1]
			if (y == "$" || y == "`" || y == "\"" || y == "\\") { wadd(y, 1); return i + 2 }
			wadd(x, 1); return i + 1
		}
		if (x == "$") return dollar(i, 1)
		if (x == "`") { dynmark(1); push_sub("B"); return i + 1 }
		wadd(x, 1); return i + 1
	}
	# Shell code: the top level, $(...), backticks, <(...)/>(...).
	if (top == "B" && x == "`") { pop_sub(); return i + 1 }
	if (x == " " || x == "\t") { emit_word(); return i + 1 }
	if (x == "\\") {
		if (i == n) { cont = 1; return i + 1 }
		wadd(c[i + 1], 1); return i + 2
	}
	if (x == "\047") { open_quote("S"); return i + 1 }
	if (x == "\"") { open_quote("D"); return i + 1 }
	if (x == "$") return dollar(i, 0)
	if (x == "`") { dynmark(0); push_sub("B"); return i + 1 }
	if (x == "#" && !wstarted) return n + 1
	if (x == "(" && c[i + 1] == "(" && !wstarted) { emit_word(); nest++; fs[nest] = "M"; fdep[nest] = 0; return i + 2 }
	if (x == ">" || x == "<") return redir(i)
	if (x == "&") {
		y = c[i + 1]; z = c[i + 2]
		if (y == "&") { emit_op("&&"); return i + 2 }
		if (y == ">" && z == ">") {
			if (c[i + 3] == "|" || c[i + 3] == "!") { emit_op("&" ">>"); return i + 4 }
			emit_op("&" ">>"); return i + 3
		}
		if (y == ">" && (z == "|" || z == "!")) { emit_op("&>"); return i + 3 }
		if (y == ">") { emit_op("&>"); return i + 2 }
		emit_op("&"); return i + 1
	}
	if (x == "|") {
		if (c[i + 1] == "|") { emit_op("||"); return i + 2 }
		if (c[i + 1] == "&") { emit_op("|&"); return i + 2 }
		emit_op("|"); return i + 1
	}
	if (x == ";") {
		if (c[i + 1] == ";") { emit_op(";;"); return i + 2 }
		emit_op(";"); return i + 1
	}
	if (x == "(") {
		if (top == "C" || top == "R") fdep[nest]++
		emit_op("("); return i + 1
	}
	if (x == ")") {
		if ((top == "C" || top == "R") && fdep[nest] == 0) { pop_sub(); return i + 1 }
		if (top == "C" || top == "R") fdep[nest]--
		emit_op(")"); return i + 1
	}
	if (x == "*" || x == "?" || x == "[" || x == "{") wglob = 1
	wadd(x, 0); return i + 1
}
# End of an input line: a quoted newline is data, a continued line joins the
# next, anything else ends the simple command.
function eol(   top) {
	top = nest ? fs[nest] : "N"
	if (cont) { cont = 0; return }
	if (top == "S" || top == "D") { wadd("\n", 1); return }
	if (top == "A") { ap[++apn] = "\n"; return }
	if (top == "X") { xp[++xpn] = "\n"; return }
	if (top == "M" || top == "H") return
	emit_word(); emit_op("NL")
}
# The delimiter line of an unquoted heredoc: leave the body frame. A
# substitution still open there is cut off (bash rejects that body): what was
# seen stays, and the parse is marked incomplete.
function hclose() {
	if (!hopen) return
	while (nest > hbase) {
		if (fs[nest] == "C" || fs[nest] == "B" || fs[nest] == "R") pop_sub()
		else nest--
		incomplete = 1
	}
	nest--; wreset(); hopen = 0
}
# ---- second pass ---------------------------------------------------------
function is_assign(k) {
	if (!match(tv[k], /^[A-Za-z_][A-Za-z0-9_]*=/)) return 0
	return (tqp[k] < 0 || tqp[k] >= RLENGTH)
}
function is_reserved(w) {
	return (w == "if" || w == "then" || w == "else" || w == "elif" || w == "do" || \
		w == "while" || w == "until" || w == "{" || w == "!" || w == "time" || w == "[[")
}
function is_wrapper(b) {
	return (b == "sudo" || b == "doas" || b == "env" || b == "command" || b == "builtin" || b == "exec" || \
		b == "nohup" || b == "nice" || b == "ionice" || b == "time" || b == "stdbuf" || b == "timeout" || b == "xargs" || \
		b == "gtimeout" || b == "caffeinate" || b == "noglob")
}
function is_shell(b) {
	return (b == "bash" || b == "sh" || b == "zsh" || b == "dash" || b == "ksh" || b == "mksh")
}
# `eval a b c` runs its arguments joined by spaces, as code. The buffer is
# per nesting level (evb[sp, i]): a $(...) inside the arguments must not
# clear the eval around it.
function flush_eval(   t, i, tmp) {
	if (in_eval && evn[sp] > 0) {
		for (i = 1; i <= evn[sp]; i++) tmp[i] = evb[sp, i]
		t = pjoin(tmp, evn[sp], " ")
		emit_code(t)
	}
	in_eval = 0; evn[sp] = 0
}
# The R record. The words are kept per nesting level, as for eval; cmdreset()
# clears them.
function flush_run(   i, w) {
	if (hit[sp]) {
		printf "R\t"
		for (i = 1; i <= rwn[sp]; i++) { w = rw[sp, i]; gsub(/\n/, "\036", w); printf "%s\035", w }
		print ""
	}
}
# Every per-command flag, so <SUB can save them all and >SUB restore them.
function cmdreset() {
	expect = ""; cmdpos = 1; in_tee = 0; in_dd = 0; in_cd = 0; past_ddash = 0; wrapped = 0; in_test = 0
	in_shell = 0; shell_optarg = 0; want_code = 0; code_seen = 0; in_eval = 0; evn[sp] = 0
	is_shcmd = 0; sh_script = 0; sh_s = 0; sh_endopt = 0; timed = 0
	hit[sp] = 0; rwn[sp] = 0
}
function cmdsave() {
	S_expect[sp] = expect; S_cmdpos[sp] = cmdpos; S_tee[sp] = in_tee; S_dd[sp] = in_dd
	S_cd[sp] = in_cd; S_past[sp] = past_ddash; S_wrap[sp] = wrapped; S_test[sp] = in_test
	S_shell[sp] = in_shell; S_optarg[sp] = shell_optarg; S_want[sp] = want_code
	S_seen[sp] = code_seen; S_eval[sp] = in_eval; S_first[sp] = first
	S_isc[sp] = is_shcmd; S_scr[sp] = sh_script; S_ss[sp] = sh_s; S_seo[sp] = sh_endopt
}
function cmdrestore() {
	expect = S_expect[sp]; cmdpos = S_cmdpos[sp]; in_tee = S_tee[sp]; in_dd = S_dd[sp]
	in_cd = S_cd[sp]; past_ddash = S_past[sp]; wrapped = S_wrap[sp]; in_test = S_test[sp]
	in_shell = S_shell[sp]; shell_optarg = S_optarg[sp]; want_code = S_want[sp]
	code_seen = S_seen[sp]; in_eval = S_eval[sp]; first = S_first[sp]
	is_shcmd = S_isc[sp]; sh_script = S_scr[sp]; sh_s = S_ss[sp]; sh_endopt = S_seo[sp]
}
# The heredocs and here-strings of a command, and of the commands piped into
# it, are its SCRIPT when the command is a shell reading stdin: no -c, and no
# script file (or -s). Decided once the command has ENDED: the redirect may
# come before the shell word (`<<EOF bash`) or between the shell and its
# script (`bash <<EOF script.sh`, where the body is the script s data). Held
# per nesting level (hpk/hpv[sp, j]); a pipe carries them to the next command.
function hd_flush(sep,   j, code) {
	code = (is_shcmd && !code_seen && !want_code && (sh_s || !sh_script))
	if (!code && (sep == "|" || sep == "|&")) return
	for (j = 1; j <= hpn[sp]; j++) {
		if (code) emit_code(hpk[sp, j] == "H" ? hd_body(hpv[sp, j]) : hpv[sp, j])
		delete hpk[sp, j]; delete hpv[sp, j]
	}
	hpn[sp] = 0
}
function resolve(k, s,   r) {
	r = s
	if (ttil[k] && (r == "~" || substr(r, 1, 2) == "~/")) r = home substr(r, 2)
	if (tdyn[k]) {
		if (r ~ /^\$PWD(\/|$)/) { r = substr(r, 5); sub(/^\/+/, "", r); if (r == "") r = "." }
		else if (r ~ /^\$\{PWD\}(\/|$)/) { r = substr(r, 7); sub(/^\/+/, "", r); if (r == "") r = "." }
		else if (r ~ /^\$HOME(\/|$)/) r = home substr(r, 6)
		else if (r ~ /^\$\{HOME\}(\/|$)/) r = home substr(r, 8)
	}
	return r
}
# A write target keeps its \034 markers (see the G record); a cd target and
# the X and Q texts show them as *.
function out(kind, k, s,   r, pattern) {
	r = resolve(k, s)
	pattern = (tglob[k] || index(r, "\034") > 0)
	if (kind == "C" || index(r, "\n") > 0 || (pattern && tqglob[k])) gsub(/\034/, "*", r)
	if (index(r, "\n") > 0) {
		gsub(/\n/, "\\n", r)
		print ((kind == "C") ? "CU" : "X") "\t" r
		return
	}
	if (kind == "C") { print (pattern ? "CU" : "C") "\t" r; return }
	if (pattern && tqglob[k]) { print "Q\t" r; return }
	print (pattern ? "G" : "T") "\t" r
}
# An uninitialised awk variable compares as 0, not -1: without this the very
# first word "had a quote at offset 0", and `A=1 cmd` was not an assignment.
BEGIN { wreset() }
{
	if (hd_n > hd_done) {
		hx = hd_done + 1
		cmp = $0
		if (hd_dash[hx]) sub(/^\t+/, "", cmp)
		if (cmp == hd_delim[hx]) { hclose(); hd_done++; next }
		# Kept as lines (joined only if the body turns out to be code).
		hl[hx, ++hlc[hx]] = (hd_dash[hx] ? cmp : $0)
		# An unquoted delimiter: the body is expanded, so its substitutions
		# run in THIS shell whichever command reads the body. A line with no
		# $ or backtick is skipped, unless a substitution is still open.
		if (!hd_q[hx]) {
			if (!hopen) { nest++; fs[nest] = "H"; hbase = nest; hopen = 1 }
			if (nest > hbase || index($0, "$") > 0 || index($0, "`") > 0) {
				n = split($0, c, ""); i = 1
				while (i <= n) i = step(i)
				eol()
			}
		}
		next
	}
	n = split($0, c, "")
	i = 1
	while (i <= n) i = step(i)
	eol()
}
END {
	emit_word()
	if (nest > 0 || hd_n > hd_done) incomplete = 1

	cmdreset(); first = 1; seen = 0; sp = 0
	for (k = 1; k <= ntok; k++) {
		# Code found inside a ${...} expansion, in token order.
		if (tt[k] == "S") { emit_code(tv[k]); continue }
		if (tt[k] == "O") {
			o = tv[k]
			if (o == "<SUB") {
				# Save the outer command at this level, then start the
				# nested one a level deeper with a fresh state.
				cmdsave()
				sp++
				cmdreset(); first = 0; hpn[sp] = 0
				continue
			}
			if (o == ">SUB") {
				if (in_cd) print "C\t" home
				flush_eval()
				flush_run()
				hd_flush(o)
				if (sp > 0) { sp--; cmdrestore() }
				continue
			}
			# Inside [[ ]], && || ( ) are part of the conditional.
			if (in_test && (o == "&&" || o == "||" || o == "(" || o == ")")) continue
			if (o == "NL" || o == ";" || o == ";;" || o == "&" || o == "&&" || o == "||" || o == "|" || o == "|&" || o == "(" || o == ")") {
				if (in_cd) print "C\t" home
				flush_eval()
				flush_run()
				hd_flush(o)
				cmdreset()
				if (seen) first = 0
				continue
			}
			seen = 1
			if (in_test) { expect = "skip"; continue }
			# Held until the command ends, when hd_flush knows whether a
			# shell reads it as its script.
			if (o == "<<" || o == "<<-") { hpk[sp, ++hpn[sp]] = "H"; hpv[sp, hpn[sp]] = hd_tok[k]; expect = "skip"; continue }
			if (o == "<<<") { expect = "hstr"; continue }
			if (o == ">" || o == ">>" || o == ">|" || o == ">>|" || o == "<>" || o == "&>" || o == "&" ">>") { expect = "file"; continue }
			if (o == ">&") { expect = "dup"; continue }
			expect = "skip"; continue
		}
		wv = tv[k]
		if (expect == "file") { out("T", k, wv); expect = ""; continue }
		if (expect == "dup") { if (wv !~ /^[0-9]+-?$/ && wv != "-") out("T", k, wv); expect = ""; continue }
		if (expect == "skip") { expect = ""; continue }
		if (expect == "hstr") { hpk[sp, ++hpn[sp]] = "W"; hpv[sp, hpn[sp]] = wv; expect = ""; continue }
		seen = 1
		if (run != "") rw[sp, ++rwn[sp]] = wv
		if (cmdpos && is_assign(k)) {
			if (first) { v = wv; gsub(/\n/, "\036", v); gsub(/\034/, "*", v); print "A\t" v }
			continue
		}
		if (cmdpos && is_reserved(wv)) { if (wv == "[[") in_test = 1; timed = (wv == "time"); continue }
		# The options of the reserved word: `time -p cmd`.
		if (cmdpos && timed && wv ~ /^-/) continue
		if (wv == "]]") { in_test = 0; continue }
		atcmd = cmdpos; cmdpos = 0
		# A shell running a string or reading a heredoc runs CODE: `bash -c`,
		# `sh -lc`, `eval`. Quoted text is data everywhere else, so without
		# this `bash -c "cat > x"` would hide its write in a quoted word.
		if (want_code) { emit_code(wv); want_code = 0; code_seen = 1; in_shell = 0; continue }
		if (in_eval) { evb[sp, ++evn[sp]] = wv; continue }
		if (in_shell) {
			# Option parsing as bash does it: the first non-option word is
			# the script, and everything after it (a later -c included) is
			# that script s data. Options that take an argument consume the
			# next word without ending option parsing.
			if (shell_optarg) { shell_optarg = 0; continue }
			if (!sh_endopt) {
				if (wv == "-o" || wv == "+o" || wv == "-O" || wv == "+O" || wv == "--rcfile" || wv == "--init-file") { shell_optarg = 1; continue }
				if (wv ~ /^-[A-Za-z]*c[A-Za-z]*$/) { want_code = 1; continue }
				# -s: the script comes from stdin even with arguments.
				if (wv ~ /^-[A-Za-z]*s[A-Za-z]*$/) sh_s = 1
				if (wv == "--" || wv == "-") { sh_endopt = 1; continue }
				if (wv ~ /^[-+]/) continue
			}
			# The first non-option word: the script file, or with -s the
			# first positional parameter. Everything after it is data.
			sh_script = 1; in_shell = 0; continue
		}
		if (in_cd) {
			if (!past_ddash && wv == "--") { past_ddash = 1; continue }
			if (!past_ddash && wv == "-") { print "CU\t-"; in_cd = 0; continue }
			if (!past_ddash && wv ~ /^-/) continue
			out("C", k, wv); in_cd = 0; continue
		}
		if (in_tee) {
			if (!past_ddash && wv == "--") { past_ddash = 1; continue }
			if (!past_ddash && wv ~ /^-/) continue
			out("T", k, wv); continue
		}
		nb = split(wv, bp, "/"); base = (nb > 0) ? bp[nb] : wv
		if (atcmd || wrapped) {
			if (run != "" && base == run) hit[sp] = 1
			if (base == "tee") { in_tee = 1; past_ddash = 0; continue }
			if (base == "dd") { in_dd = 1; continue }
			if (is_shell(base)) { in_shell = 1; is_shcmd = 1; wrapped = 0; continue }
			if (base == "eval") { in_eval = 1; evn[sp] = 0; continue }
		}
		if (in_dd && wv ~ /^of=/) { out("T", k, substr(wv, 4)); continue }
		if (atcmd && (wv == "cd" || wv == "pushd")) { in_cd = 1; past_ddash = 0; continue }
		if (atcmd && is_wrapper(base)) { wrapped = 1; continue }
	}
	if (in_cd) print "C\t" home
	flush_eval()
	flush_run()
	hd_flush("END")
	if (incomplete) print "E\tincomplete"
}'

shell_write_targets() { # $1 = home dir for ~ and $HOME; stdin = the command
	LC_ALL=C awk -v home="${1:-}" "$_SHELL_WRITE_TARGETS_AWK"
}

# Every simple command that runs the program $1, code in strings included, one
# line each as in the R record. stdin = the command. rc 1 when it could not be
# read to its end (an open quote, code nested more than three strings deep): a
# guard then refuses what it cannot judge.
shell_runs() {
	local code="" recs=""
	code=$(cat) || return 1
	for _ in 0 1 2 3; do
		[ -n "$code" ] || return 0
		recs=$(printf '%s\n' "$code" | LC_ALL=C awk -v run="$1" "$_SHELL_WRITE_TARGETS_AWK") || return 1
		printf '%s\n' "$recs" | sed -n $'s/^R\t//p'
		case $'\n'"$recs" in *$'\nE\t'*) return 1 ;; esac
		code=$(printf '%s\n' "$recs" | sed -n $'s/^S\t//p' | tr '\036' '\n')
	done
	[ -z "$code" ]
}
