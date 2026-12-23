#!/usr/bin/env bats
# covers: _lib/shell-write-targets.sh
#
# The record protocol of the tokenizer symlink-write-guard.sh (#2660) relies
# on: what a command writes, where it cd's, and when the parse is partial.
# Pure text in, records out, so every case is exact and needs no filesystem.
# The policy built on top (which writes are refused) is tested in
# .claude/tests/hooks/symlink-write-guard.bats.

load '../assert'

setup() {
	PLUGIN=$(cd "${BATS_TEST_DIRNAME}/../../.." && pwd)
	# shellcheck source=../../../_lib/shell-write-targets.sh
	source "$PLUGIN/_lib/shell-write-targets.sh"
}

_lex() { # $1 = command → records with TAB shown as " | " and \036 as "<NL>"
	# The tokenizer's status is checked BEFORE sed: in a pipeline sed would
	# exit 0 on empty input and a failed run would read as "no records".
	local recs
	recs=$(printf '%s' "$1" | shell_write_targets /HOME) || {
		echo "shell_write_targets failed (rc=$?) for: $1" >&2
		return 1
	}
	printf '%s' "$recs" | sed $'s/\t/ | /; s/\036/<NL>/g; s/\034/<DYN>/g'
}

_expect() { # $1 = command, $2 = expected records (newline-separated)
	local got
	got=$(_lex "$1") || return 1
	[ "$got" = "$2" ] || {
		printf 'command:  %s\nexpected: %s\ngot:      %s\n' "$1" "$2" "$got"
		return 1
	}
}

# --- write operators ----------------------------------------------------------

@test "every write operator yields its target" {
	local op
	for op in '>' '>>' '>|' '<>' '&>' '&>>' '2>' '2>>' '>&'; do
		_expect "echo x $op out.txt" "T | out.txt" || return 1
	done
}

@test "zsh clobber operators are writes too: >! >>! >>| &>! &>|" {
	# Claude Code runs Bash-tool commands in the user's shell, which may be zsh.
	local op
	for op in '>!' '>>!' '>>|' '&>!' '&>|'; do
		_expect "echo x $op out.txt" "T | out.txt" || return 1
	done
}

@test "an fd duplication and an input redirect are not writes" {
	_expect 'ls 2>&1 >/dev/null' "T | /dev/null"
	_expect 'echo x >&2' ""
	_expect 'cat < in.txt' ""
	_expect 'cat <<< "x > y"' ""
}

@test "tee: every operand, options skipped, -- ends options" {
	_expect 'echo x | tee a b -a c' "$(printf 'T | a\nT | b\nT | c')"
	_expect 'echo x | tee -- -dash.txt' "T | -dash.txt"
}

@test "tee and dd count in command position and after a wrapper, not as arguments" {
	_expect 'sudo -u root tee f' "T | f"
	_expect 'env A=1 tee f' "T | f"
	_expect 'xargs -I{} tee f' "T | f"
	_expect 'dd if=/dev/zero of=f bs=1' "T | f"
	# Read-only commands that merely MENTION tee/dd must not grow targets.
	_expect 'grep -n tee .claude/scripts/x.sh' ""
	_expect 'echo dd of=.claude/scripts/x.sh' ""
}

@test "inside [[ ]] a > is a comparison" {
	_expect '[[ a > b ]] && echo ok' ""
}

# --- quoting, heredocs, substitutions ----------------------------------------

@test "quoted text is data, and a quoted target keeps its spaces" {
	_expect 'echo "a -> .claude/scripts/x.sh" | wc -l' ""
	_expect 'printf x > "/work/Media Stack/x"' "T | /work/Media Stack/x"
	_expect "echo x > 'a b'" "T | a b"
	_expect 'echo x > a\ b.sh' "T | a b.sh"
}

@test "ANSI-C quoting is decoded, so an escape cannot hide a name" {
	_expect "echo x > \$'\\x2eclaude/hooks/f'" "T | .claude/hooks/f"
	_expect "echo x > \$'\\056claude/hooks/f'" "T | .claude/hooks/f"
	_expect "echo x > \$'\\u002eclaude/hooks/f'" "T | .claude/hooks/f"
	# Above ASCII the escape is kept as written, without doubling a digit.
	_expect "echo x > \$'\\377z'" 'T | \377z'
}

@test "heredoc bodies are data: plain, quoted, <<- with tabs, fd-prefixed" {
	_expect "$(printf 'cat <<EOF > /tmp/n\nfoo > a\nEOF')" "T | /tmp/n"
	_expect "$(printf 'cat <<%sEOF%s\nfoo > a\nEOF' "'" "'")" ""
	_expect "$(printf 'cat <<"END"\nfoo > a\nEND')" ""
	_expect "$(printf 'cat <<-EOF\n\tfoo > a\n\tEOF')" ""
	_expect "$(printf 'cat 3<<EOF\nfoo > a\nEOF')" ""
}

@test "parsing resumes after a heredoc" {
	_expect "$(printf 'cat <<EOF\nbody\nEOF\necho x > after.txt')" "T | after.txt"
}

@test "a heredoc inside a command-substitution commit message is data" {
	_expect "$(printf '%s\n' 'git commit -m "$(cat <<'"'"'EOF'"'"'' 'fix: a > b "quoted"' 'EOF' ')"')" ""
}

@test "writes nested in command substitution, backticks and process substitution are found" {
	# The assignment itself is reported too (its value is opaque: *).
	_expect 'x=$(echo y > a)' "$(printf 'T | a\nA | x=*')"
	_expect 'echo `echo y > b`' "T | b"
	_expect 'echo y | tee >(cat > c) >/dev/null' "$(printf 'T | c\nT | /dev/null')"
}

@test "a word after >(...) does not inherit its dynamic flag" {
	# A literal '$PWD/lit' (single-quoted) is a file named that, not $PWD.
	_expect "tee >(cat) '\$PWD/lit' </dev/null" 'T | $PWD/lit'
}

@test "quotes inside a braced parameter expansion do not end it early" {
	_expect "echo \${x:-'}'} > f" "T | f"
}

@test "arithmetic is not a redirect: arithmetic expansion and the (( )) command" {
	_expect 'echo $((1 > 0)) > f' "T | f"
	_expect "$(printf '(( y = 1 << 2 ))\necho x > g')" "T | g"
}

@test "comments are skipped" {
	_expect 'echo ok # > f' ""
}

# --- expansions -----------------------------------------------------------------

@test "tilde, HOME and braced HOME expand to the given home" {
	_expect 'echo x > ~/a' "T | /HOME/a"
	_expect 'echo x > "$HOME/b"' "T | /HOME/b"
	_expect 'echo x > "${HOME}/c"' "T | /HOME/c"
}

@test "PWD-rooted targets come out RELATIVE, so the caller joins them to every cd" {
	_expect 'printf x > "$PWD/a/b"' "T | a/b"
	_expect 'printf x > "${PWD}/c"' "T | c"
	_expect 'cd /p && printf x > $PWD/d' "$(printf 'C | /p\nT | d')"
}

@test 'an unexpandable part becomes a \034 marker: the static part stays checkable' {
	_expect 'cat > .claude/hooks/$name.sh' "G | .claude/hooks/<DYN>.sh"
	_expect 'cat > .claude/scripts/cr/$(basename $f)' "G | .claude/scripts/cr/<DYN>"
	_expect 'cat > "$TEST_TMP/.claude/scripts/x.sh"' "G | <DYN>/.claude/scripts/x.sh"
}

@test "a glob word holding a QUOTED wildcard character is Q, for the caller to refuse" {
	# Once the quotes are gone a caller cannot tell which characters the
	# shell expands: quoted, links[ab] is a name; unquoted, a character class
	# (CodeRabbit, #2669).
	_expect "printf x > 'links[ab]'/*" "Q | links[ab]/*"
	_expect 'printf x > links\[ab\]/*' "Q | links[ab]/*"
	_expect "printf x > 'a*b'/*" "Q | a*b/*"
	_expect "echo x | tee \$'a?'/* 'a{b,c}'/x*" "$(printf 'Q | a?/*\nQ | a{b,c}/x*')"
	# ...and next to an expansion, shown as *.
	_expect "printf x > \"\$d\"'[x]'" "Q | *[x]"
	# With no unquoted wildcard the word is a literal path, as before...
	_expect "printf x > 'links[ab]'/x" "T | links[ab]/x"
	_expect "printf x > 'a*b'/x" "T | a*b/x"
	# ...and a glob beside a quoted plain part stays G; a cd target is not Q.
	_expect "echo x | tee 'my dir'/* \"\$PWD\"/*.log" "$(printf 'G | my dir/*\nG | *.log')"
	_expect "cd 'a[b]'/* && cd 'c*'" "$(printf 'CU | a[b]/*\nC | c*')"
}

@test "in a write target an expansion stays distinct from a glob; elsewhere it is *" {
	# The caller expands a glob against the filesystem, but an expansion it
	# cannot evaluate can name anything, so the two must not look alike
	# (CodeRabbit, #2669).
	_expect 'cat > .claude/hooks/*/$name' "G | .claude/hooks/*/<DYN>"
	_expect 'echo x | tee `pwd`/a*' "G | <DYN>/a*"
	_expect 'A=$(z) cd "$X/y" && cat > b' "$(printf 'A | A=*\nCU | */y\nT | b')"
	_expect "$(printf 'cat > "$d\nx"')" 'X | *\nx'
}

@test "globs and braces are patterns" {
	_expect 'echo x > .claude/hook?/x.sh' "G | .claude/hook?/x.sh"
	_expect 'echo x | tee .claude/{hooks,scripts}/x.sh' "G | .claude/{hooks,scripts}/x.sh"
}

# --- cd ---------------------------------------------------------------------------

@test "cd targets, in order: absolute, relative, chained, bare, after if/then" {
	_expect 'cd /p && cd .claude/hooks && cat > new.sh' "$(printf 'C | /p\nC | .claude/hooks\nT | new.sh')"
	_expect 'cd && echo x > a' "$(printf 'C | /HOME\nT | a')"
	_expect 'cd -- /q && echo x > b' "$(printf 'C | /q\nT | b')"
	_expect 'pushd /r && echo x > c' "$(printf 'C | /r\nT | c')"
	_expect 'if true; then cd /s; fi; echo x > d' "$(printf 'C | /s\nT | d')"
}

@test "an unresolvable cd is CU: cd -, a variable, a substitution, a newline" {
	_expect 'cd - && echo x > a' "$(printf 'CU | -\nT | a')"
	_expect 'cd "$X" && echo x > b' "$(printf 'CU | *\nT | b')"
	_expect 'cd "$(git rev-parse --show-toplevel)/.claude/scripts" && cat > c' "$(printf 'CU | */.claude/scripts\nT | c')"
	_expect "$(printf 'cd "/a\nb" && ls')" 'CU | /a\nb'
}

# --- the first command's leading assignments -----------------------------------------

@test "leading assignments of the FIRST command only, quotes removed, newlines encoded" {
	_expect 'A=1 B="x y" cat > f' "$(printf 'A | A=1\nA | B=x y\nT | f')"
	_expect "$(printf 'R="two\nlines" true')" "A | R=two<NL>lines"
	_expect 'true; A=1 cat > f' "T | f"
	_expect 'echo A=1 > f' "T | f"
	_expect '"A=1" cat' ""
}

# --- code inside a string ------------------------------------------------------------

@test "a shell's -c operand is code (S), also after a wrapper and with an option cluster" {
	_expect "bash -c 'cat > a'" "S | cat > a"
	_expect 'sh -lc "printf x > b"' "S | printf x > b"
	_expect 'sudo bash -c "echo > c"' "S | echo > c"
	_expect "xargs -I{} sh -c 'echo {} > d'" "S | echo {} > d"
	# A shell running a FILE: nothing hidden, only its own redirects count.
	_expect 'bash script.sh > out.log' "T | out.log"
}

@test "eval's arguments are code, joined by spaces" {
	_expect "eval echo y '>' z" "S | echo y > z "
}

@test "a heredoc fed to a shell is code; fed to anything else it is data" {
	_expect "$(printf 'bash <<%sEOF%s\ncat > h\nEOF' "'" "'")" "S | cat > h<NL>"
	_expect "$(printf 'cat <<%sEOF%s > /tmp/p\ncat > h\nEOF' "'" "'")" "T | /tmp/p"
}

@test "the code record keeps nested shells for the caller to unwrap" {
	_expect "bash -c 'bash -c \"echo > deep\"'" 'S | bash -c "echo > deep"'
}

@test "a substitution inside eval or a -c operand does not drop the outer code" {
	# The nested command reset the outer one's state, and the eval's words
	# and the pending -c operand were lost (CodeRabbit, phase 2 r1).
	_expect 'eval echo y '"'"'>'"'"' z "$(true)"' "S | echo y > z <DYN> "
	_expect 'bash -c "echo > a $(true)"' "S | echo > a <DYN>"
}

@test "shell option parsing: the first non-option word is the script, and its args are data" {
	_expect "bash -o pipefail -c 'cat > x'" "S | cat > x"
	_expect "bash --rcfile rc -c 'cat > y'" "S | cat > y"
	# After the script name a -c belongs to the script.
	_expect "bash ./show-args.sh -c 'echo x > z'" ""
	# Only the first -c operand is code; a second is a positional argument.
	_expect "bash -c 'echo a' -c 'echo b > w'" "S | echo a"
	# A heredoc fed to a SCRIPT is that script's stdin, not code.
	_expect "$(printf 'bash ./s.sh <<EOF\n> v\nEOF')" ""
}

# --- odd input ---------------------------------------------------------------------

@test "a write target containing a newline is X" {
	_expect "$(printf 'cat > "/tmp/a\nb"')" 'X | /tmp/a\nb'
}

@test "an unterminated quote, substitution or heredoc reports what it saw, then E" {
	_expect "cat > a 'open" "$(printf 'T | a\nE | incomplete')"
	_expect 'cat > b $(echo' "$(printf 'T | b\nE | incomplete')"
	_expect "$(printf 'cat <<EOF\n> c')" "E | incomplete"
}

@test "linear on large input: a 2 MB heredoc and a 200 KB quoted word lex in seconds" {
	# Before the rewrite the word buffer grew by one character at a time and
	# a 200 KB slash-free word took minutes in macOS awk — longer than a hook
	# timeout, and a timed-out PreToolUse hook does not block the call.
	local big start
	big=$(awk 'BEGIN{printf "cat > /tmp/big <<%sEOF%s\n", "\047", "\047"; for (i = 0; i < 25000; i++) printf "line %d a > b \"q\" $V `t` padding padding padding padding\n", i; printf "EOF\necho x > after\n"}')
	start=$SECONDS
	_expect "$big" "$(printf 'T | /tmp/big\nT | after')"
	big=$(awk 'BEGIN{printf "printf %%s \""; for (i = 0; i < 200000; i++) printf "a"; printf "\" > /tmp/out\n"}')
	_expect "$big" "T | /tmp/out"
	[ $((SECONDS - start)) -lt 20 ] || {
		echo "took $((SECONDS - start))s"
		return 1
	}
}

# --- CodeRabbit phase 2, round 2 -------------------------------------------------

@test "an unquoted heredoc body runs its substitutions, whatever command reads it" {
	_expect "$(printf 'cat > notes.txt <<EOF\n$(echo x > a/b)\nEOF')" "$(printf 'T | notes.txt\nT | a/b')"
	_expect "$(printf 'cat <<EOF\n`echo y > c`\nEOF')" "T | c"
	# A substitution spanning body lines is followed to its end.
	_expect "$(printf 'cat <<EOF\n$(echo x\n > d)\nEOF')" "T | d"
}

@test "a quoted or escaped heredoc body stays inert" {
	_expect "$(printf 'cat <<%sEOF%s\n$(echo x > a)\nEOF' "'" "'")" ""
	_expect "$(printf 'cat <<"EOF"\n$(echo x > a)\nEOF')" ""
	_expect "$(printf 'cat <<EOF\n\\$(echo x > a)\nEOF')" ""
	# Plain prose in an unquoted body is still data.
	_expect "$(printf 'cat <<EOF\nuse > to redirect, $HOME is home\nEOF')" ""
}

@test "a heredoc is a shell script only once the whole command shows the shell reads stdin" {
	# The redirect before the shell word, and a pipe into a shell.
	_expect "$(printf '<<EOF bash\necho x > a\nEOF')" "S | echo x > a<NL>"
	_expect "$(printf 'cat <<EOF | bash\necho x > a\nEOF')" "S | echo x > a<NL>"
	_expect "$(printf 'cat <<EOF | sudo sh\necho x > a\nEOF')" "S | echo x > a<NL>"
	# -s and a bare -- still read stdin; a script file does not.
	_expect "$(printf 'bash -s arg <<EOF\necho x > a\nEOF')" "S | echo x > a<NL>"
	_expect "$(printf 'bash -- <<EOF\necho x > a\nEOF')" "S | echo x > a<NL>"
	_expect "$(printf 'bash <<EOF ./s.sh\necho x > a\nEOF')" ""
	# Piped into a shell running -c, the body is that command s stdin, data.
	_expect "$(printf 'cat <<EOF | bash -c true\necho x > a\nEOF')" "S | true"
}

@test "a here-string is a shell script when fed to a shell, data otherwise" {
	_expect "bash <<< 'echo x > a'" "S | echo x > a"
	_expect "cat <<< 'echo x > a'" ""
}

@test "inside [[ ]] a comparison survives && || and parentheses" {
	_expect '[[ x && a > b ]]' ""
	_expect '[[ x || ( a > b ) ]] && echo > c' "T | c"
}

@test "a substitution inside arithmetic or a braced expansion still runs" {
	_expect 'echo $(( $(echo > a) + 1 )) > f' "$(printf 'T | a\nT | f')"
	_expect 'echo ${x:-$(echo > a)} > f' "$(printf 'S | x:-$(echo > a)\nT | f')"
	# Without a substitution a braced expansion is just a value.
	_expect 'echo ${x:-dflt} > f' "T | f"
}

@test "linear on large input: a 500 KB ANSI-C word and a 500 KB braced default lex in seconds" {
	# Both buffers grew one character at a time (CodeRabbit, phase 2 r2):
	# quadratic in macOS awk (measured: 4.9 s at 200 KB, 93 s at 800 KB for
	# the ANSI-C word), and a timed-out hook does not block the call. Linear
	# now: 7.7 s at 800 KB.
	local big start
	start=$SECONDS
	big=$(awk 'BEGIN{printf "printf %%s $\047"; for (i = 0; i < 500000; i++) printf "a"; printf "\047 > /tmp/out\n"}')
	_expect "$big" "T | /tmp/out"
	big=$(awk 'BEGIN{printf "echo ${x:-"; for (i = 0; i < 500000; i++) printf "a"; printf "} > /tmp/out2\n"}')
	_expect "$big" "T | /tmp/out2"
	[ $((SECONDS - start)) -lt 30 ] || {
		echo "took $((SECONDS - start))s"
		return 1
	}
}

# --- shell_runs: which commands run a program (#2717) --------------------------

_runs() { # $1 = command, $2 = expected lines, words joined by " | "; rc 0 or $3
	local got rc=0
	got=$(printf '%s' "$1" | shell_runs git) || rc=$?
	got=$(printf '%s' "$got" | sed $'s/\035$//; s/\035/ | /g; s/\036/<NL>/g; s/\034/<DYN>/g')
	if [ "$got" != "$2" ] || [ "$rc" -ne "${3:-0}" ]; then
		printf 'command:  %s\nexpected: %s (rc %s)\ngot:      %s (rc %s)\n' "$1" "$2" "${3:-0}" "$got" "$rc"
		return 1
	fi
}

@test "shell_runs: one line per command that runs it, with all its words" {
	_runs 'git push -u origin x' 'git | push | -u | origin | x' || return 1
	_runs 'cd /a && git add . ; git push' $'git | add | .\ngit | push' || return 1
	_runs 'A=1 B="x y" git push' 'A=1 | B=x y | git | push' || return 1
	_runs '/usr/bin/git push' '/usr/bin/git | push' || return 1
	_runs 'git -C "$D" log "a
b"' 'git | -C | <DYN> | log | a<NL>b' || return 1
	_runs 'ls -l' '' || return 1
	_runs '' ''
}

@test "shell_runs: a wrapper, a substitution, a group and a string that a shell runs hide nothing" {
	_runs 'timeout 600 git push' 'timeout | 600 | git | push' || return 1
	_runs 'env -i A=1 git push' 'env | -i | A=1 | git | push' || return 1
	_runs 'gtimeout 5 git push' 'gtimeout | 5 | git | push' || return 1
	_runs 'caffeinate -i git push' 'caffeinate | -i | git | push' || return 1
	_runs 'noglob git push' 'noglob | git | push' || return 1
	_runs 'time -p git push' 'time | -p | git | push' || return 1
	_runs 'time -p { /x/git a; }; git b' $'time | -p | { | /x/git | a\ngit | b' || return 1
	_runs '/usr/bin/time -l git push' '/usr/bin/time | -l | git | push' || return 1
	_runs 'builtin command git push' 'builtin | command | git | push' || return 1
	_runs '(git a); { git b; }; ! git c' $'git | a\n{ | git | b\n! | git | c' || return 1
	_runs 'x=$(git a) git b "$(git c d)" e' $'git | a\ngit | c | d\nx=<DYN> | git | b | <DYN> | e' || return 1
	_runs "bash -c 'git a; sh -c \"git b\"'" $'git | a\ngit | b' || return 1
	_runs $'bash <<EOF\ngit a\nEOF' 'git | a'
}

@test "shell_runs: the name as an argument, in quotes, in a comment or in a heredoc is no run" {
	_runs 'echo git push' '' || return 1
	_runs "echo 'x; git push'" '' || return 1
	_runs 'echo time -p git push' '' || return 1
	_runs '{ -p git push; }' '' || return 1
	_runs 'ls # git push' '' || return 1
	_runs $'cat <<EOF\ngit push\nEOF' '' || return 1
	_runs 'git log > git' 'git | log'
}

@test "shell_runs: rc 1 when the command cannot be read to its end" {
	_runs "git push 'x" 'git | push | x<NL>' 1 || return 1
	# Three strings deep is read, a fourth is not.
	local deep='git push'
	for _ in 1 2 3; do deep="eval $(printf '%q' "$deep")"; done
	_runs "$deep" 'git | push' || return 1
	_runs "eval $(printf '%q' "$deep")" '' 1
}
