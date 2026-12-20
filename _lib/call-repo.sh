#!/bin/bash
# set-u: opt-out — SOURCED library; every expansion is guarded, and shell options are the caller's business.
# auto-register: false
#
# (#2668) SSOT for "which repo is this tool call about?"
#
# WHY THIS EXISTS. Claude Code runs a session's hooks in the directory the
# session STARTED in. The tool call itself can work somewhere else: the Bash
# tool keeps its own cwd, so a session that started in one checkout and moved
# into a git worktree, or into another repo, calls its hooks from the start
# checkout while every command runs in the other one. A hook that asks
# `git rev-parse`, reads `.claude/` or runs `gh` without `-R` from its own
# working directory then judges the wrong repo, or the same repo on another
# session's branch. Seen on 2026-12-13 (#2659):
#   - issue-before-code looked claude-workflow-core#2659 up in
#     plex_arr_media_stack and reported it missing;
#   - ship-cycle-guard refused Phase 1 agents for want of a directive that
#     only the start checkout's unrelated branch could emit;
#   - bypass audit rows landed in the start checkout's logs, not the repo the
#     bypassed command ran in.
#
# The payload Claude Code sends every hook carries `.cwd`: the directory the
# call runs in. This lib turns it into a directory (and a repo) so every hook
# resolves it the same way, as _lib/review-base.sh is the one place the review
# base is resolved.
#
# THE COMMAND NAMES ITS OWN DIRECTORY TOO (#2697). `git -C /other/repo push`
# and `cd /other/repo && git push` work in /other/repo whatever `.cwd` says:
# judged by `.cwd` alone, such a push was weighed against the session repo's
# review cycle while the repo it pushed had none. So call_repo_dir starts at
# `.cwd` and then follows what the command does before anything else:
#   - leading `cd <dir>` / `pushd <dir>` segments, each ended by `&&`, `;`, a
#     newline or `|| exit` / `|| return`, inside a leading `(` or `{ ` too;
#   - then the first command's `-C <dir>` options when it is git, after any
#     leading assignments, each `-C` relative to the one before, as git does.
#     git's other global options are walked past the way git reads them
#     (_call_repo_git_walk), so a `-C` after `-c k=v` counts too.
# Each move resolves the way its own command resolves it: a plain `cd` or
# `pushd` logically, `cd -P` and git's `-C` (a chdir()) physically, so a
# symlink comes before `..`.
# Only what this lib can read for certain counts: a literal word, quoted or
# not, a leading `~`, `~/`, `$HOME` or `${HOME}`. A target with any other
# expansion (`cd "$X"`), `cd -`, a bare `pushd`, a redirection after the cd,
# `--git-dir`, `--work-tree` or `--bare`, or a GIT_DIR-style assignment before
# git (git then ignores the directory for the repo) leaves the answer at
# `.cwd`, as before this change. So does a target that is no directory: a `cd` that fails
# runs nothing after `&&`, and after `;` the rest runs where it started. And so
# does one in no git repository: a command that leaves every repo (`cd /tmp &&
# …`) is still about the one it starts in, where its approvals and logs live.
#
# WHICH ONE A HOOK WANTS. call_repo_dir (and _enter, _root) answers "which repo
# does this command act on?", which is what the workflow gates ask: lint
# before a commit, the review cycle before a push, the PR a merge merges, where
# a skip approval lives. A hook whose POLICY must not move with the command
# reads call_repo_cwd instead, or a `cd` prefix would escape it:
#   - memory-guard applies the session repo's blocking rules (`rm -rf $X`):
#     `cd /tmp && rm -rf "$X"` must meet the rules of the repo the call
#     started in, not those of /tmp, which has none;
#   - recreate-baseline-gate asks for a health baseline: `cd /tmp && docker
#     compose -f <stack> up --force-recreate` recreates the same stack;
#   - symlink-write-guard follows every cd in the command itself, from the
#     directory the call starts in, and exempts writes inside "this repo" from
#     its PATH-directory rule: judged by the target, `cd /opt/homebrew && … >
#     bin/brew` would be a write inside Homebrew's own git checkout.
#
# API (each takes the hook's raw payload JSON as $1):
#   call_repo_cwd <payload>    echo the directory the call STARTS in: the
#                              payload's `.cwd` when it names an existing
#                              directory, else $PWD (no payload, no `.cwd`, or
#                              one that is gone — then the hook's own directory
#                              is all there is, exactly as before this lib).
#                              Always rc 0.
#   call_repo_dir <payload>    echo the directory the call WORKS in:
#                              call_repo_cwd, moved by the directories the
#                              command names (see above). Always rc 0.
#   call_repo_enter <payload>  cd into call_repo_dir, so everything after it —
#                              `git rev-parse`, a relative `.claude/` path, `gh`
#                              without -R, and the libs that resolve the repo
#                              from the working directory (hook-ack.sh,
#                              hook-inline-sentinel.sh) — sees the call's repo.
#                              rc 1 (cwd unchanged, message on stderr) when the
#                              directory exists but cannot be entered; the
#                              caller picks its own fail-open or fail-closed.
#                              Once it has moved, it also clears git's
#                              repo-local variables (call_repo_clear_git_env).
#   call_repo_enter_cwd <payload>  the same, into call_repo_cwd.
#   call_repo_root <payload>   echo the git top level of call_repo_dir; rc 1
#                              outside a repo. Leaves the caller's environment
#                              alone.
#   call_repo_toplevel <dir>   the same for any directory (call_repo_root is
#                              this on call_repo_dir).
#   call_repo_cmd_rest <command>  echo the command without the directory
#                              changes call_repo_dir follows: its leading
#                              cd / pushd segments and openers go, leading
#                              assignments stay. When git then runs a
#                              subcommand, all of git's global options go
#                              too (`git -C x -c k=v push` → `git push`);
#                              when it runs none, only its -C options go
#                              (`git -C x --help push` → `git --help push`,
#                              no push). Unchanged when the directory changes
#                              cannot all be read (`cd "$X" && git push`,
#                              `git -C "$X" push`): no gate can judge those
#                              in the repo they act on.
#                              For a gate that knows a command by how it
#                              starts (ship-cycle-director-gate, lint-gate-
#                              bash, issue-before-code), so every gate that
#                              matches a git subcommand reads git's options
#                              the same way. Always rc 0.
#   call_repo_git_subcommand <command>  echo the subcommand git runs and its
#                              arguments, as written (`git -c k=v push -u
#                              origin` → `push -u origin`): the answer
#                              call_repo_cmd_rest builds on. rc 1 when the
#                              first command is no git, runs no subcommand
#                              (`git --version`), or cannot be read as above.
#   call_repo_clear_git_env    unset git's repo-local variables (GIT_DIR,
#                              GIT_WORK_TREE, …), for a hook that enters the
#                              call's directory by its own rule instead of
#                              call_repo_enter (ship-cycle-guard.sh). Rc 0.
#   call_repo_session_root     echo the git top level of the directory the
#                              hook STARTED in — the session's start checkout,
#                              where Claude Code runs it — even after
#                              call_repo_enter moved on (it records that
#                              directory in CALL_REPO_START_DIR first, and the
#                              root itself in CALL_REPO_SESSION_ROOT before it
#                              clears git's variables, so the answer is the one
#                              the session's readers get). Falls back to the
#                              directory itself outside a repo. Always rc 0.
#
# SESSION STATE STAYS PUT. Some state belongs to the session, not to whichever
# repo a call happens to work in: the hook-ack queue (_lib/hook-ack.sh, read
# by stale-state-gate.sh and cleared by hook-ack-clear.sh), the task queue
# (_lib/task-queue.sh) and the claims on skip approvals
# (_lib/skip-approval.sh). They resolve their directory through
# call_repo_session_root, so a hook that entered the call's repo still writes
# them where their readers — which never move — look. Following the call
# instead would split one session's queue across every repo it touched.
#
# NOT FOR: SessionStart hooks (their `.cwd` is the start directory itself), and
# hooks that must judge the START checkout on purpose — ship-cycle-guard.sh
# reads the call's directory itself so a call outside a pipeline branch cannot
# opt out of its gate by changing directory.
#
# Requires jq. Without it the payload cannot be read, and both directories
# fall back to $PWD: the same answer every hook gave before.

# _call_repo_payload <payload>: the payload's `.cwd` into _CR_CWD (a directory
# that exists, else $PWD) and its `.tool_input.command` into _CR_CMD (empty
# when it has none). One jq for both.
_call_repo_payload() {
	local out="" d=""
	_CR_CWD=$PWD
	_CR_CMD=""
	if [ -n "${1:-}" ] && command -v jq >/dev/null 2>&1; then
		# A `.cwd` holding a newline is refused while it is still JSON: `$( )`
		# drops a TRAILING newline, which would turn it into another path.
		# The `x` keeps a command's trailing newlines from being cut, so the
		# first line is always the cwd.
		out=$(printf '%s' "$1" | jq -r '(.cwd // "" | if type == "string" and (test("\n") | not) then . else "" end),
			(.tool_input.command // "" | if type == "string" then . else "" end), "x"' 2>/dev/null) || out=""
	fi
	if [ -n "$out" ]; then
		d=${out%%$'\n'*}
		out=${out#*$'\n'}
		out=${out%$'\n'x}
		_CR_CMD=$out
	fi
	if [ -n "$d" ] && [ -d "$d" ]; then
		_CR_CWD=$d
	fi
}

call_repo_cwd() {
	_call_repo_payload "${1:-}"
	printf '%s\n' "$_CR_CWD"
}

# _call_repo_word_value <raw word>: the word's value into _CR_VALUE, quotes
# removed. rc 1 when it may expand to something else (a $ other than a leading
# $HOME, a backtick, a glob or brace character, ~user) or is not closed.
_call_repo_word_value() {
	local w=$1 v="" seg c homed=0
	# A leading home reference: ~ or ~/…, $HOME or ${HOME}, bare or opening a
	# "…" string. Nothing else that starts with ~ or $ is read, nor a word that
	# starts a comment.
	case $w in
	\~ | \~/*) homed=1 w=${w:1} ;;
	'${HOME}'*) homed=1 w=${w:7} ;;
	'"${HOME}'*) homed=1 w="\"${w:8}" ;;
	'$HOME'*)
		# $HOMEDIR is another variable.
		case ${w:5:1} in [A-Za-z0-9_]) return 1 ;; esac
		homed=1 w=${w:5}
		;;
	'"$HOME'*)
		case ${w:6:1} in [A-Za-z0-9_]) return 1 ;; esac
		homed=1 w="\"${w:6}"
		;;
	\~* | \#*) return 1 ;;
	esac
	if [ "$homed" = 1 ]; then
		[ -n "${HOME:-}" ] || return 1
		v=$HOME
	fi
	while [ -n "$w" ]; do
		case $w in
		"'"*)
			seg=${w:1}
			case $seg in *"'"*) ;; *) return 1 ;; esac
			v=$v${seg%%\'*}
			w=${seg#*\'}
			;;
		'"'*)
			# Inside "…" only \$ \` \" and \\ are escapes; any other $ or `
			# expands, so the word is not read.
			w=${w:1}
			while :; do
				[ -n "$w" ] || return 1
				c=${w:0:1}
				case $c in
				'"')
					w=${w:1}
					break
					;;
				'$' | '`') return 1 ;;
				\\)
					case ${w:1:1} in
					'$' | '`' | '"' | \\) v=$v${w:1:1} w=${w:2} ;;
					*) v=$v$c w=${w:1} ;;
					esac
					;;
				*) v=$v$c w=${w:1} ;;
				esac
			done
			;;
		\\*)
			[ "${#w}" -ge 2 ] || return 1
			v=$v${w:1:1}
			w=${w:2}
			;;
		*)
			seg=${w%%[\'\"\\]*}
			case $seg in
			*'$'* | *'`'* | *[*?[]* | *'{'* | *'}'*) return 1 ;;
			esac
			v=$v$seg
			w=${w:${#seg}}
			;;
		esac
	done
	case $v in *$'\n'*) return 1 ;; esac
	_CR_VALUE=$v
}

# _call_repo_cmd_parse <command>: the directory changes the command makes
# before it does anything else. Sets _CR_STEPS (one per line, each relative to
# the one before, led by how it resolves: L logically, as a plain `cd` does,
# or P physically, as `cd -P` and git's -C, a chdir(), do: symlinks first,
# then `..`), _CR_REST (call_repo_cmd_rest's answer), _CR_MOOT (1 when git is
# told its repository outright, so no directory names it) and, for git, what
# _call_repo_git_walk sets. rc 1 when one of them cannot be read for certain.
#
# One shell word, by extent only: '…', "…" with backslash escapes, a backslash
# pair, or a run of characters that end no word. Its value is read separately
# (_call_repo_word_value), which refuses what expands.
_CALL_REPO_RE_WORD="^('[^']*'|\"([^\"\\\\]|\\\\.)*\"|\\\\.|[^][:space:]'\"\\\\;&|()<>])+"
_call_repo_cmd_parse() {
	local s=$1 q="'" nl=$'\n' re_word=$_CALL_REPO_RE_WORD re_assign re_or_exit raw pre="" name git_env=0 verb mode opts
	_CR_STEPS=""
	_CR_REST=$1
	_CR_MOOT=0
	_CR_GIT_RUN=0
	_CR_GIT_SUB=""
	_CR_GIT_KEPT=""
	re_or_exit="^[|][|][	 ]*(exit|return)([	 ]+[0-9]+)?[	 ]*(\$|;|&&|${nl})"
	re_assign="^([A-Za-z_][A-Za-z0-9_]*)=(${q}[^${q}]*${q}|\"([^\"\\\\]|\\\\.)*\"|\\\\.|[^][:space:]${q}\"\\\\;&|()<>])*[[:space:]]+"
	while :; do
		s=${s#"${s%%[![:space:]]*}"}
		case $s in
		'('*)
			s=${s:1}
			continue
			;;
		'{ '* | "{${nl}"* | '{	'*)
			s=${s:1}
			continue
			;;
		esac
		[[ $s =~ ^(cd|pushd)([[:space:]]|$) ]] || break
		verb=${BASH_REMATCH[1]}
		s=${s:${#verb}}
		# Blanks only: a newline right after the verb ends a bare cd.
		s=${s#"${s%%[!	 ]*}"}
		# cd's own options: -L and -P say how the target resolves, the last
		# one given winning, as in bash; -e and -@ leave it alone. pushd -n
		# does not move at all, so no pushd option is read.
		mode=L
		while [[ $s =~ ^-([LPe@]+)([	 ]+|$) ]]; do
			[ "$verb" = cd ] || return 1
			opts=${BASH_REMATCH[1]}
			s=${s:${#BASH_REMATCH[0]}}
			while [ -n "$opts" ]; do
				case ${opts:0:1} in
				L) mode=L ;;
				P) mode=P ;;
				esac
				opts=${opts:1}
			done
		done
		if [[ $s =~ ^--([	 ]+|$) ]]; then
			s=${s:${#BASH_REMATCH[0]}}
		fi
		case $s in
		'' | '&&'* | ';'* | '||'* | "$nl"*)
			# A bare cd goes home; a bare pushd swaps directories.
			[ "$verb" = cd ] && [ -n "${HOME:-}" ] || return 1
			_CR_STEPS=$_CR_STEPS$mode$HOME$nl
			;;
		*)
			[[ $s =~ $re_word ]] || return 1
			raw=${BASH_REMATCH[0]}
			[ "$raw" != "-" ] || return 1
			_call_repo_word_value "$raw" || return 1
			[ -n "$_CR_VALUE" ] || return 1
			_CR_STEPS=$_CR_STEPS$mode$_CR_VALUE$nl
			s=${s:${#raw}}
			;;
		esac
		# What ends the segment: && ; a newline, or the end; `|| exit` and
		# `|| return` (with a status) before one of those. Anything else (a
		# redirection, a pipe, &) is not read.
		s=${s#"${s%%[!	 ]*}"}
		if [[ $s =~ $re_or_exit ]]; then
			s=${s:${#BASH_REMATCH[0]}}
			continue
		fi
		case $s in
		'') break ;;
		'&&'*) s=${s:2} ;;
		';'* | "$nl"*) s=${s:1} ;;
		*) return 1 ;;
		esac
	done
	# The first command's leading assignments: skipped, never read. One that
	# points git elsewhere makes the directory moot for the repo.
	while [[ $s =~ $re_assign ]]; do
		name=${BASH_REMATCH[1]}
		case $name in
		GIT_DIR | GIT_WORK_TREE | GIT_COMMON_DIR | GIT_INDEX_FILE | GIT_OBJECT_DIRECTORY | GIT_NAMESPACE) git_env=1 ;;
		esac
		pre=$pre${BASH_REMATCH[0]}
		s=${s:${#BASH_REMATCH[0]}}
	done
	# Blanks only after `git`: a newline ends the command (`git⏎push` runs
	# no push).
	if [[ $s =~ ^git([	 ]+|$) ]]; then
		s=${s:${#BASH_REMATCH[0]}}
		_CR_MOOT=$git_env
		_call_repo_git_walk "$s" || return 1
		if [ "$_CR_GIT_RUN" = 1 ]; then
			# A subcommand runs: every global option goes, so `git -c k=v
			# push` reads `git push` to each gate that knows a push by how
			# it starts.
			_CR_REST="${pre}git $_CR_GIT_SUB"
		else
			# No subcommand runs (`git --help push`, `git --version`): only
			# -C goes, and what changes the operation stays (CR on #2702).
			_CR_REST="${pre}git $_CR_GIT_KEPT$_CR_GIT_SUB"
			# `git -C x --version`: no trailing blank either.
			[ -n "$_CR_GIT_SUB" ] || _CR_REST=${_CR_REST% }
		fi
	else
		_CR_REST=$pre$s
	fi
	return 0
}

# _call_repo_git_walk <what follows `git `>: git's global options, walked the
# way git reads them (handle_options in git.c), as git(1) on git 2.50 lists
# them (`git help git`, OPTIONS):
#   - with a value, skipped with it: -C <path>, -c <name>=<value>, and
#     --config-env, --git-dir, --work-tree, --namespace, --attr-source, each
#     as `--opt=<value>` or `--opt <value>`; --exec-path=<path>; the
#     undocumented --shallow-file <file>, and an older git's --super-prefix;
#   - flags, skipped: -p, --paginate, -P, --no-pager, --bare,
#     --no-replace-objects, --no-lazy-fetch, --no-optional-locks,
#     --no-advice, and the --*-pathspecs family (--literal-, --glob-,
#     --noglob-, --icase-, and the undocumented --no-literal-pathspecs);
#   - no subcommand runs after -h, --help, -v, --version (git turns them into
#     `git help …` and `git version …`), --html-path, --man-path, --info-path,
#     --exec-path with no `=` (git prints the path and exits) or --list-cmds=.
# An option missing from that list is skipped as a flag, so the command is
# taken for the subcommand that follows it, if there is one. That is the
# fail-closed reading. This git refuses an option it does not know and runs
# nothing (usage, rc 129), so the reading can only matter for an option a
# newer git adds, and a gate that then judges `git --new-flag push` as a push
# refuses visibly, where one that called it harmless would let an unreviewed
# push through in silence.
# Sets _CR_GIT_RUN (1 when a subcommand runs), _CR_GIT_SUB (from the
# subcommand on, its word unquoted when it can be read; when none runs, from
# the option that stops it on), _CR_GIT_KEPT (the options before that, all but
# -C, as written, each with a blank after it), and adds a step to _CR_STEPS for
# each -C. --git-dir, --work-tree and --bare name the repository outright, so
# they set _CR_MOOT, as a GIT_DIR=… assignment in front does. rc 1 when a word
# cannot be delimited, or a -C target read for certain.
_call_repo_git_walk() {
	local s=$1 w v nl=$'\n'
	_CR_GIT_RUN=0
	_CR_GIT_SUB=""
	_CR_GIT_KEPT=""
	while :; do
		# Blanks and line continuations between words; a newline ends git.
		while :; do
			s=${s#"${s%%[!	 ]*}"}
			case $s in
			"\\$nl"*) s=${s:2} ;;
			*) break ;;
			esac
		done
		case $s in
		'' | "$nl"*)
			# `git -c k=v` alone: git prints its usage.
			_CR_GIT_SUB=$s
			return 0
			;;
		esac
		[[ $s =~ $_CALL_REPO_RE_WORD ]] || return 1
		w=${BASH_REMATCH[0]}
		# Each word is judged by its value when it has a certain one (`"-c"`
		# is -c to git), else as written.
		v=$w
		if _call_repo_word_value "$w"; then
			v=$_CR_VALUE
		fi
		case $v in
		-h | --help | -v | --version | --html-path | --man-path | --info-path | --list-cmds=*)
			_CR_GIT_SUB=$s
			return 0
			;;
		--exec-path=*) ;;
		--exec-path*)
			_CR_GIT_SUB=$s
			return 0
			;;
		-C)
			s=${s:${#w}}
			s=${s#"${s%%[!	 ]*}"}
			[[ $s =~ $_CALL_REPO_RE_WORD ]] || return 1
			w=${BASH_REMATCH[0]}
			_call_repo_word_value "$w" || return 1
			# git -C "" stays where it is.
			[ -z "$_CR_VALUE" ] || _CR_STEPS=${_CR_STEPS}P$_CR_VALUE$nl
			s=${s:${#w}}
			continue
			;;
		-c | --config-env | --git-dir | --work-tree | --namespace | --attr-source | --shallow-file | --super-prefix)
			case $v in
			--git-dir | --work-tree) _CR_MOOT=1 ;;
			esac
			_CR_GIT_KEPT="$_CR_GIT_KEPT$w "
			s=${s:${#w}}
			s=${s#"${s%%[!	 ]*}"}
			# The value is the next word, read by extent only: git takes any.
			[[ $s =~ $_CALL_REPO_RE_WORD ]] || return 1
			_CR_GIT_KEPT="$_CR_GIT_KEPT${BASH_REMATCH[0]} "
			s=${s:${#BASH_REMATCH[0]}}
			continue
			;;
		--git-dir=* | --work-tree=* | --bare) _CR_MOOT=1 ;;
		-*) ;;
		*)
			# The subcommand: the first word that is no option.
			_CR_GIT_RUN=1
			_CR_GIT_SUB=$v${s:${#w}}
			return 0
			;;
		esac
		# A flag, a value joined to its option, or an option this walk does
		# not know (see above).
		_CR_GIT_KEPT="$_CR_GIT_KEPT$w "
		s=${s:${#w}}
	done
}

call_repo_cmd_rest() {
	if _call_repo_cmd_parse "${1:-}"; then
		printf '%s\n' "$_CR_REST"
	else
		printf '%s\n' "${1:-}"
	fi
}

call_repo_git_subcommand() {
	_call_repo_cmd_parse "${1:-}" || return 1
	[ "${_CR_GIT_RUN:-0}" = 1 ] || return 1
	printf '%s\n' "$_CR_GIT_SUB"
}

# _call_repo_in_work_tree <absolute dir>: is it inside a git work tree? Found
# the way git discovers one, a `.git` in it or above it, with no fork, and no
# inherited GIT_DIR to answer for it.
_call_repo_in_work_tree() {
	local p=$1
	while :; do
		[ -e "$p/.git" ] && return 0
		case $p in
		/ | '') return 1 ;;
		esac
		p=${p%/*}
		[ -n "$p" ] || p=/
	done
}

call_repo_dir() {
	local d t
	_call_repo_payload "${1:-}"
	d=$_CR_CWD
	# A command that tells git its repository outright (`--git-dir`, a GIT_DIR=
	# in front) is not followed: no directory names that repository.
	if [ -n "$_CR_CMD" ] && _call_repo_cmd_parse "$_CR_CMD" && [ "$_CR_MOOT" = 0 ] && [ -n "$_CR_STEPS" ]; then
		# The steps replayed as the shell takes them, each in its own mode, so
		# `cd -P link/..` lands where bash lands (CR on #2702), and the answer
		# comes out normalised: callers compare it with $PWD. A step that
		# fails leaves the cwd, as the command's own `&&` would.
		t=$(
			CDPATH=''
			cd -- "$d" 2>/dev/null || exit 1
			# No `case` in here: bash 3.2 misreads a case pattern inside $( ).
			while IFS= read -r step; do
				[ -n "$step" ] || continue
				if [ "${step#P}" != "$step" ]; then
					cd -P -- "${step#P}" 2>/dev/null || exit 1
				else
					cd -- "${step#L}" 2>/dev/null || exit 1
				fi
			done <<<"$_CR_STEPS"
			pwd
		) || t=""
		# Only inside a repo: a command that leaves every repo (`cd /tmp && …`)
		# is still about the one the call starts in — its approvals, its logs.
		if [ -n "$t" ] && _call_repo_in_work_tree "$t"; then
			d=$t
		fi
	fi
	printf '%s\n' "$d"
}

# Git applies GIT_DIR, GIT_WORK_TREE and its other repo-local variables BEFORE
# it looks at the working directory (or at -C), so one inherited from the
# session's environment would keep every lookup on the start repo after a move
# into the call's directory. Clear git's own list of them, as
# scripts/hash-drift.sh and pre-commit-hooks/bats-gate.sh do for their
# cross-repository calls. Only for a call that works somewhere else: in the
# start directory an inherited GIT_DIR (a bare dotfiles repo, say) is the
# session's own choice, and the hook judges there exactly as it always did.
call_repo_clear_git_env() {
	local _v
	for _v in $(git rev-parse --local-env-vars 2>/dev/null); do
		unset "$_v"
	done
}

# _call_repo_enter_dir <dir>: call_repo_enter's move, into any directory.
_call_repo_enter_dir() {
	local d=$1
	# Recorded before any move, and only once: a second call must not
	# overwrite the start directory with the call's.
	[ -n "${CALL_REPO_START_DIR:-}" ] || CALL_REPO_START_DIR=$PWD
	[ "$d" = "$PWD" ] && return 0
	# The session root, resolved BEFORE the move and the clear below. The
	# readers of session state (stale-state-gate, hook-ack-clear) never move
	# and keep the session's git environment, so this is where they look; one
	# resolved after the clear could differ, and split the session's queues.
	[ -n "${CALL_REPO_SESSION_ROOT:-}" ] || CALL_REPO_SESSION_ROOT=$(call_repo_session_root)
	cd "$d" 2>/dev/null || {
		echo "call-repo: cannot enter the call's directory '$d' — staying in '$PWD'" >&2
		return 1
	}
	call_repo_clear_git_env
}

call_repo_enter() {
	_call_repo_enter_dir "$(call_repo_dir "${1:-}")"
}

call_repo_enter_cwd() {
	_call_repo_enter_dir "$(call_repo_cwd "${1:-}")"
}

call_repo_toplevel() {
	local d=${1:-$PWD}
	(
		[ "$d" = "$PWD" ] || call_repo_clear_git_env
		git -C "$d" rev-parse --show-toplevel 2>/dev/null
	)
}

call_repo_root() {
	call_repo_toplevel "$(call_repo_dir "${1:-}")"
}

call_repo_session_root() {
	if [ -n "${CALL_REPO_SESSION_ROOT:-}" ]; then
		printf '%s\n' "$CALL_REPO_SESSION_ROOT"
		return 0
	fi
	local d=${CALL_REPO_START_DIR:-$PWD}
	git -C "$d" rev-parse --show-toplevel 2>/dev/null || printf '%s\n' "$d"
}
