#!/usr/bin/env bats
# covers: hooks/symlink-write-guard.sh
#
# Two clobbers in one session, same shape both times — a write whose path
# resolved THROUGH A SYMLINK into something real, succeeding silently:
#
#   1. `printf '...' > "$dir/brew"` with $dir=/opt/homebrew/bin. The entry is
#      a symlink into the Cellar; the redirect followed it and replaced the
#      real brew binary with a 3-line stub. brew then just went quiet.
#   2. A bats test writing `.claude/scripts/cr/thread-reply.sh` to build a
#      fixture. `.claude/scripts` is a SYMLINK to the repo's scripts/ dir, so
#      it replaced a 292-line production helper — and the test then passed
#      against its own stub.
#
# Both are in here as literal regressions. The allow-cases matter just as
# much: a guard that refuses ordinary work gets bypassed, and then it guards
# nothing.
#
# HERMETIC FIXTURES (#2660). Every case runs against two scratch repos, not
# against this checkout: `plugin/` has `.claude/{scripts,hooks,_lib}` as
# SYMLINKS into its own tree (this repo's layout — and those symlinks are
# untracked here, so a fresh clone does not have them), `consumer/` has them
# as REAL directories (a consumer's vendored mirrors) plus one symlinked leaf.
# The guard's decision depends on which of the two it is looking at, which is
# the whole of #2660: v0.34.307 refused both by name, and refused Reads too.

load '../assert'

setup() {
	PLUGIN=$(cd "${BATS_TEST_DIRNAME}/../../.." && pwd)
	GUARD="$PLUGIN/hooks/symlink-write-guard.sh"
	[ -x "$GUARD" ]
	command -v jq >/dev/null
	TEST_TMP=$(mktemp -d -t symguard.XXXXXX) || {
		echo "FATAL: mktemp failed" >&2
		return 1
	}
	# PHYSICAL path, like a real checkout. macOS spells temp dirs /var/...
	# while git reports /private/var/..., and that mismatch alone made the
	# v0.34.307 guard ALLOW a real-dir edit it refused in a real consumer —
	# a fixture that differs from production in exactly the property under
	# test proves nothing.
	TEST_TMP=$(cd "$TEST_TMP" && pwd -P) || return 1
	# An inherited bypass or log redirect would change what is being tested.
	unset SYMLINK_WRITE_GUARD_SKIP SYMLINK_WRITE_GUARD_SKIP_REASON SKIP_LOG
	# Rule B cases use /usr/bin as "a PATH dir outside the repo". Put it on
	# PATH explicitly instead of trusting the runner's environment.
	PATH="/usr/bin:$PATH"
	_mkrepo_plugin "$TEST_TMP/plugin"
	PLUG="$TEST_TMP/plugin"
	CONS="$TEST_TMP/consumer"
	mkdir -p "$CONS/.claude/scripts/deploy" "$CONS/.claude/hooks" "$CONS/.claude/_lib"
	: >"$CONS/.claude/scripts/deploy/verify-specifics.sh"
	: >"$CONS/.claude/hooks/real-hook.sh"
	# A mirror vendored as a SYMLINK into a plugin tree: writing it would
	# rewrite the plugin's file, not the consumer's.
	ln -s "$PLUG/hooks/shared-hook.sh" "$CONS/.claude/hooks/linked-hook.sh"
	git -C "$CONS" init -q
}

teardown() {
	case "${TEST_TMP:-}" in
	*/symguard.*) rm -rf "$TEST_TMP" ;;
	esac
}

_mkrepo_plugin() { # $1 = dir; this repo's layout, with git
	mkdir -p "$1/scripts/cr" "$1/hooks" "$1/_lib" "$1/.claude/logs"
	: >"$1/scripts/cr/thread-reply.sh"
	: >"$1/hooks/shared-hook.sh"
	ln -s ../scripts "$1/.claude/scripts"
	ln -s ../hooks "$1/.claude/hooks"
	ln -s ../_lib "$1/.claude/_lib"
	git -C "$1" init -q
}

_run_in() { # $1 = cwd for the hook (also the payload cwd), payload in $TEST_TMP/p.json
	run bash -c "cd '$1' && bash '$GUARD' < '$TEST_TMP/p.json'"
}

_bash() { # $1 = repo/cwd, $2 = command string
	jq -nc --arg c "$2" --arg d "$1" '{tool_name:"Bash", tool_input:{command:$c}, cwd:$d}' >"$TEST_TMP/p.json"
	_run_in "$1"
}

_tool() { # $1 = repo/cwd, $2 = tool name, $3 = file_path
	jq -nc --arg t "$2" --arg f "$3" --arg d "$1" '{tool_name:$t, tool_input:{file_path:$f}, cwd:$d}' >"$TEST_TMP/p.json"
	_run_in "$1"
}

_denied() {
	# BOTH halves of the PreToolUse contract: `deny()` emits the decision
	# string AND exits 0. Asserting only the string let a hook that emitted a
	# correct deny and then exited nonzero — a broken hook Claude Code treats
	# as an error rather than a refusal — pass as a working guard.
	case "$output" in
	*'"permissionDecision":"deny"'*) ;;
	*)
		echo "expected a deny DECISION; got: $output"
		return 1
		;;
	esac
	[ "$status" -eq 0 ] || {
		echo "deny must exit 0 (the JSON is the signal, not the status); got $status: $output"
		return 1
	}
}

_allowed() {
	# Exit 0 AND nothing on the wire. A hook that allows says nothing at all,
	# so "no deny string" was too weak — an unexpected diagnostic or a partial
	# error printed alongside exit 0 read as a clean allow.
	[ -z "$output" ] || {
		echo "an allowed write produced output; a passing guard is silent: $output"
		return 1
	}
	[ "$status" -eq 0 ] || {
		echo "guard exited $status — a crash is not permission: $output"
		return 1
	}
}

_skip_row() { # $1 = repo; echoes the LAST symlink-write-guard audit row
	local log="$1/.claude/logs/pipeline-skip.jsonl"
	[ -f "$log" ] || {
		echo "no audit log at $log" >&2
		return 1
	}
	jq -c 'select(.gate == "symlink-write-guard")' "$log" | tail -n 1
}

# --- #2660: inspect writes only, refuse only REAL symlink traversal ---------

@test "#2660: a Read is never inspected — not even of a symlinked .claude/hooks file" {
	# v0.34.307 had no tool filter: Read's file_path was taken as a write
	# target and refused, and hook-ack entries that only a Read clears could
	# never be cleared (the deadlock in plex_arr_media_stack#1199).
	_tool "$PLUG" Read "$PLUG/.claude/hooks/shared-hook.sh"
	_allowed
	_tool "$CONS" Read "$CONS/.claude/hooks/real-hook.sh"
	_allowed
}

@test "#2660: the registration matcher names the write tools only" {
	local m
	m=$(sed -n 's/^# matcher:[[:space:]]*//p' "$GUARD" | head -n 1)
	[ "$m" = "Bash|Write|Edit|MultiEdit|NotebookEdit" ] || {
		echo "matcher=[$m]"
		return 1
	}
}

@test "#2660: an Edit in a consumer's REAL .claude/scripts dir is allowed" {
	# Live 2026-12-13: the consumer's own deploy script could not be edited.
	_tool "$CONS" Edit "$CONS/.claude/scripts/deploy/verify-specifics.sh"
	_allowed
	_tool "$CONS" Write "$CONS/.claude/hooks/new-hook.sh"
	_allowed
}

@test "#2660: a Bash write into a consumer's real .claude dirs is allowed" {
	_bash "$CONS" "cat > .claude/scripts/deploy/verify-specifics.sh"
	_allowed
	_bash "$CONS" "echo x >> .claude/_lib/lib.sh"
	_allowed
}

@test "#2660: a consumer mirror that is itself a symlink is refused" {
	_tool "$CONS" Edit "$CONS/.claude/hooks/linked-hook.sh"
	_denied
	assert_output_contains "linked-hook.sh"
}

@test "#2660 / CR :113: Rule A does not depend on git — a dir where git fails still refuses" {
	# `|| REPO_ROOT=""` turned any git error into "no repo", and the absolute
	# arm then returned 1 and allowed the write through the symlink.
	local nogit="$TEST_TMP/nogit"
	mkdir -p "$nogit/scripts" "$nogit/.claude"
	ln -s ../scripts "$nogit/.claude/scripts"
	_bash "$nogit" "cat > $nogit/.claude/scripts/x.sh"
	_denied
}

# --- the two incidents, against the plugin layout --------------------------

@test "REGRESSION: a relative write to .claude/scripts is refused" {
	_bash "$PLUG" "cat > .claude/scripts/cr/thread-reply.sh"
	_denied
}

@test "REGRESSION: a write to a PATH dir outside the repo is refused (the brew shape)" {
	# /usr/bin: on PATH and outside the repo on every platform; the guard only
	# inspects, it never writes. The original incident was /opt/homebrew/bin.
	_bash "$PLUG" "printf 'x' > /usr/bin/not-a-real-tool-xyz"
	_denied
}

@test ".claude/hooks and .claude/_lib are refused too when they are symlinks" {
	_bash "$PLUG" "cat > .claude/hooks/some-hook.sh"
	_denied
	_bash "$PLUG" "echo x > .claude/_lib/some-lib.sh"
	_denied
}

@test "a >> append through the symlink is refused, not just >" {
	_bash "$PLUG" "echo 'rm -rf /' >> .claude/scripts/cr/thread-reply.sh"
	_denied
}

@test "tee through the symlink is refused" {
	_bash "$PLUG" "printf 'x' | tee .claude/scripts/foo.sh"
	_denied
	_bash "$PLUG" "printf 'x' | tee -a .claude/hooks/foo.sh"
	_denied
}

@test "ALLOWED: a fixture under an absolute temp path" {
	_bash "$PLUG" "cat > /var/folders/ab/T/t.99/.claude/scripts/cr/x.sh"
	_allowed
	_bash "$PLUG" "cat > /tmp/fixture/.claude/hooks/x.sh"
	_allowed
}

@test "ALLOWED: editing the real script by its real path" {
	_bash "$PLUG" "cat > scripts/cr/thread-reply.sh"
	_allowed
	_bash "$PLUG" "cat > hooks/skill-bypass-guard.sh"
	_allowed
}

@test "ALLOWED: ordinary writes inside the repo and to logs" {
	_bash "$PLUG" "echo x > .claude/logs/run.jsonl"
	_allowed
	_bash "$PLUG" "jq . < a.json > b.json"
	_allowed
}

@test "ALLOWED: reading through the symlink with Bash is untouched" {
	_bash "$PLUG" "cat .claude/scripts/cr/thread-reply.sh"
	_allowed
	_bash "$PLUG" "bash .claude/hooks/review-log.sh phase1 1 x 0 ok"
	_allowed
}

@test "the Write/Edit shape is inspected — with the ABSOLUTE path it really sends" {
	_tool "$PLUG" Write "$PLUG/.claude/scripts/cr/thread-reply.sh"
	_denied
	_tool "$PLUG" Write "$PLUG/scripts/cr/thread-reply.sh"
	_allowed
}

@test "an absolute redirect through the symlink is refused too" {
	_bash "$PLUG" "cat > $PLUG/.claude/hooks/some-hook.sh"
	_denied
}

@test "an absolute write into a NOT-YET-EXISTING subdir under the symlink is refused" {
	_tool "$PLUG" Write "$PLUG/.claude/scripts/brand-new-dir/x.sh"
	_denied
}

@test "a SINGLE-quoted PATH target is refused, not just a bare one" {
	_bash "$PLUG" "printf x > '/usr/bin/not-a-real-tool-xyz'"
	_denied
}

@test "a directory that merely ENDS in .claude is not refused" {
	mkdir -p "$PLUG/notes.claude"
	ln -s ../scripts "$PLUG/notes.claude/scripts"
	_bash "$PLUG" "cat > notes.claude/scripts/x.sh"
	_allowed
}

# --- CodeRabbit findings on v0.34.307 (#2660) ------------------------------

@test "CR :154: quoted text containing a redirect-like string is not a write" {
	# Confirmed live: the guard denied a command whose QUOTED argument
	# mentioned a redirect into a protected path.
	_bash "$PLUG" 'echo "note: x > .claude/scripts/cr/y.sh" | wc -l'
	_allowed
}

@test 'CR :154: a heredoc body is data, including inside a $(...) commit message' {
	_bash "$PLUG" "$(printf '%s\n' "cat <<'EOF' > /tmp/notes.md" 'foo > .claude/scripts/cr/x.sh' 'EOF')"
	_allowed
	_bash "$PLUG" "$(printf '%s\n' 'git commit -m "$(cat <<'"'"'EOF'"'"'' 'fix: a > .claude/hooks/y "quoted"' 'EOF' ')"')"
	_allowed
}

@test "CR :153: a QUOTED target with a space is checked whole, not cut at the space" {
	# `> "/work/Media Stack/x"` became `/work/Media`, which passed both rules.
	_mkrepo_plugin "$TEST_TMP/Media Stack"
	_bash "$PLUG" "cat > \"$TEST_TMP/Media Stack/.claude/scripts/x.sh\""
	_denied
	_bash "$PLUG" "dd if=/dev/zero of=\"$TEST_TMP/Media Stack/.claude/hooks/x.sh\" bs=1 count=1"
	_denied
}

@test 'CR :303: a $PWD-rooted write is expanded and checked, not skipped' {
	_bash "$PLUG" 'printf x > "$PWD/.claude/scripts/cr/x.sh"'
	_denied
	_bash "$PLUG" 'printf x > "${PWD}/.claude/hooks/x.sh"'
	_denied
	# Still allowed where the path is real.
	_bash "$CONS" 'printf x > "$PWD/.claude/scripts/deploy/x.sh"'
	_allowed
}

@test "an unexpanded fixture variable stays allowed (the remedy the denial prints)" {
	_bash "$PLUG" 'cat > "$TEST_TMP/.claude/scripts/x.sh"'
	_allowed
}

@test "CR :332: a relative write while cwd is a PATH directory is refused" {
	_bash /usr/bin "printf x > not-a-real-tool-xyz"
	_denied
	_bash "$PLUG" "cd /usr/bin && printf x > not-a-real-tool-xyz"
	_denied
}

@test "a relative write after a cd that cannot be resolved names the remedy" {
	_bash "$PLUG" 'cd "$SOMEWHERE" && cat > .claude/scripts/x.sh'
	_denied
	assert_output_contains "absolute path"
	# Same for pushd, and for a real-dir repo: the hook cannot know which
	# repo "$SOMEWHERE" is, so the relative protected write is not guessed at.
	_bash "$CONS" 'pushd -- "$SOMEWHERE" && cat > .claude/hooks/x.sh'
	_denied
	assert_output_contains "absolute path"
}

@test "a cd INTO a protected symlink dir is followed" {
	_bash "$PLUG" "cd .claude/hooks && echo x > new.sh"
	_denied
}

@test "CR :81/:87/:89: an inline bypass is audit-logged with its reason, jq-escaped, with a gate" {
	_bash "$PLUG" "$(printf 'SYMLINK_WRITE_GUARD_SKIP=1 SYMLINK_WRITE_GUARD_SKIP_REASON="two words\twith a tab" cat > .claude/scripts/cr/x.sh')"
	_allowed
	local row
	row=$(_skip_row "$PLUG") || return 1
	[ -n "$row" ] || {
		echo "no symlink-write-guard row (gate field missing?)"
		return 1
	}
	[ "$(printf '%s' "$row" | jq -r .reason)" = "$(printf 'two words\twith a tab')" ] || {
		echo "row: $row"
		return 1
	}
}

@test "a bypass from the hook's environment records that reason" {
	jq -nc --arg c "cat > .claude/scripts/cr/x.sh" --arg d "$PLUG" '{tool_name:"Bash", tool_input:{command:$c}, cwd:$d}' >"$TEST_TMP/p.json"
	run bash -c "cd '$PLUG' && SYMLINK_WRITE_GUARD_SKIP=1 SYMLINK_WRITE_GUARD_SKIP_REASON=from-env bash '$GUARD' < '$TEST_TMP/p.json'"
	_allowed
	local row
	row=$(_skip_row "$PLUG") || return 1
	[ "$(printf '%s' "$row" | jq -c '{reason, gate}')" = '{"reason":"from-env","gate":"symlink-write-guard"}' ] || {
		echo "row: $row"
		return 1
	}
	# The fixture repo has no commits: the sha is the explicit placeholder,
	# not "HEAD\nunknown" glued together.
	[ "$(printf '%s' "$row" | jq -r .sha)" = "unknown" ] || return 1
}

@test "a bypass whose audit row cannot be written is REFUSED" {
	rm -rf "$PLUG/.claude/logs"
	: >"$PLUG/.claude/logs" # a FILE where the log dir should be
	_bash "$PLUG" "SYMLINK_WRITE_GUARD_SKIP=1 cat > .claude/scripts/cr/x.sh"
	_denied
	assert_output_contains "bypass REFUSED"
}

@test "the bypass token must be a PREFIX, not text inside the payload" {
	_bash "$PLUG" "echo SYMLINK_WRITE_GUARD_SKIP=1 > .claude/scripts/cr/x.sh"
	_denied
}

@test "the bypass token AFTER the write does not authorise it" {
	_bash "$PLUG" "cat > .claude/scripts/cr/x.sh; SYMLINK_WRITE_GUARD_SKIP=1 true"
	_denied
}

# --- tee / dd operand handling ----------------------------------------------

@test "EVERY tee operand is inspected, not just the first" {
	_bash "$PLUG" "echo x | tee /tmp/safe .claude/scripts/cr/x.sh"
	_denied
}

@test "tee operands after -- are still inspected" {
	_bash "$PLUG" "echo x | tee -- .claude/scripts/cr/x.sh"
	_denied
}

@test "a quoted separator in a tee operand is DATA: the protected operand is still seen" {
	_bash "$PLUG" "echo x | tee '/tmp/safe|decoy' .claude/scripts/cr/x.sh"
	_denied
	_bash "$PLUG" "echo x | tee \"/tmp/safe\" '/tmp/decoy|tail' .claude/scripts/cr/x.sh"
	_denied
}

@test "a quoted separator in a tee operand is DATA: a real-dir write is not refused" {
	# v0.34.307 could not tokenize, so it refused every such clause outright.
	_bash "$CONS" "echo x | tee '/tmp/safe|decoy' .claude/scripts/deploy/x.sh"
	_allowed
}

@test "quoted operands with no separator stay allowed" {
	_bash "$PLUG" "echo x | tee \"/tmp/a b\" '/tmp/c d'"
	_allowed
}

@test "prose that merely MENTIONS tee and a quoted pipe is not refused" {
	_bash "$PLUG" "some-tool --note 'the tee extractor stops at a quoted | separator'"
	_allowed
}

@test "an ordinary multi-operand tee is still allowed" {
	_bash "$PLUG" "echo x | tee /tmp/a /tmp/b"
	_allowed
}

@test "dd of= is inspected like a redirect" {
	_bash "$PLUG" "dd if=/dev/zero of=.claude/scripts/cr/x.sh bs=1 count=1"
	_denied
}

@test "an fd duplication is not a write target" {
	_bash "$PLUG" "ls 2>&1 >/dev/null | head"
	_allowed
}

@test "a command the tokenizer cannot finish still checks the protected words in it" {
	_bash "$PLUG" "cat > .claude/scripts/cr/x.sh 'unterminated"
	_denied
}

@test "a write target containing a newline is refused, not half-checked" {
	_bash "$PLUG" "$(printf 'cat > "/tmp/a\nb"')"
	_denied
	assert_output_contains "newline"
}

# --- the denial itself --------------------------------------------------------

@test "the denial names its own bypass" {
	_bash "$PLUG" "cat > .claude/scripts/cr/x.sh"
	_denied
	assert_output_contains "SYMLINK_WRITE_GUARD_SKIP"
}

@test "the denial explains the FIX, not just the refusal" {
	_bash "$PLUG" "cat > .claude/scripts/cr/x.sh"
	_denied
	assert_output_contains "TEST_TMP"
	assert_output_contains "real path"
}

# --- coverage added from the Phase 0.5 review of #2660 ---------------------

_guard_copy() { # $1 = dir, $2 = "no-skip-lib" to leave the audit writer out
	mkdir -p "$1/hooks" "$1/_lib"
	cp "$GUARD" "$1/hooks/symlink-write-guard.sh"
	cp "$PLUGIN/_lib/hook-deny.sh" "$1/_lib/"
	[ "${2:-}" = "no-skip-lib" ] || cp "$PLUGIN/_lib/pipeline-skip.sh" "$1/_lib/"
}

@test "tools outside the matcher are never inspected: Grep, Glob, WebFetch" {
	local t
	for t in Grep Glob WebFetch NotebookRead; do
		_tool "$PLUG" "$t" "$PLUG/.claude/hooks/shared-hook.sh"
		_allowed || {
			echo "tool=$t"
			return 1
		}
	done
}

@test "MultiEdit file_path and NotebookEdit notebook_path are inspected" {
	_tool "$PLUG" MultiEdit "$PLUG/.claude/scripts/cr/thread-reply.sh"
	_denied
	jq -nc --arg f "$PLUG/.claude/hooks/nb.ipynb" --arg d "$PLUG" '{tool_name:"NotebookEdit", tool_input:{notebook_path:$f}, cwd:$d}' >"$TEST_TMP/p.json"
	_run_in "$PLUG"
	_denied
}

@test "a payload with no tool_name is still inspected" {
	jq -nc --arg c "cat > .claude/scripts/cr/x.sh" --arg d "$PLUG" '{tool_input:{command:$c}, cwd:$d}' >"$TEST_TMP/p.json"
	_run_in "$PLUG"
	_denied
}

@test "the runtime tool list IS the matcher header: one list, and a lost header fails closed" {
	local g="$TEST_TMP/g"
	_guard_copy "$g"
	# Drop Edit from the header: the filter must follow it.
	sed -i.bak 's/^# matcher: .*/# matcher: Bash|Write/' "$g/hooks/symlink-write-guard.sh"
	jq -nc --arg f "$PLUG/.claude/scripts/cr/thread-reply.sh" --arg d "$PLUG" '{tool_name:"Edit", tool_input:{file_path:$f}, cwd:$d}' >"$TEST_TMP/p.json"
	run bash -c "cd '$PLUG' && bash '$g/hooks/symlink-write-guard.sh' < '$TEST_TMP/p.json'"
	_allowed
	# Delete the header line entirely: that must DENY, not allow everything.
	sed -i.bak '/^# matcher:/d' "$g/hooks/symlink-write-guard.sh"
	run bash -c "cd '$PLUG' && bash '$g/hooks/symlink-write-guard.sh' < '$TEST_TMP/p.json'"
	_denied
	assert_output_contains "matcher"
}

@test "every write operator is a write: >| &> &>> <> 2> 2>>" {
	local op
	for op in '>|' '&>' '&>>' '<>' '2>' '2>>'; do
		_bash "$PLUG" "echo x $op .claude/scripts/cr/x.sh"
		_denied || {
			echo "operator: $op"
			return 1
		}
	done
}

@test 'a write hidden inside $(...), backticks or >(...) is still seen' {
	_bash "$PLUG" 'x=$(echo y > .claude/scripts/cr/x.sh)'
	_denied
	_bash "$PLUG" 'echo `echo y > .claude/hooks/x.sh`'
	_denied
	_bash "$PLUG" 'echo y | tee >(cat > .claude/_lib/x.sh) >/dev/null'
	_denied
}

@test 'a leading ~, $HOME and ${HOME} are expanded' {
	local h="$TEST_TMP/home" cmd
	_mkrepo_plugin "$h"
	for cmd in 'echo x > ~/.claude/hooks/x.sh' 'echo x > "$HOME/.claude/hooks/x.sh"' 'echo x > "${HOME}/.claude/scripts/x.sh"'; do
		jq -nc --arg c "$cmd" --arg d "$CONS" '{tool_name:"Bash", tool_input:{command:$c}, cwd:$d}' >"$TEST_TMP/p.json"
		run bash -c "cd '$CONS' && HOME='$h' bash '$GUARD' < '$TEST_TMP/p.json'"
		_denied || {
			echo "cmd: $cmd"
			return 1
		}
	done
}

@test "pushd, cd -- and a second cd are all followed" {
	_bash "$CONS" "pushd $PLUG && echo x > .claude/scripts/x.sh"
	_denied
	_bash "$CONS" "cd -- $PLUG && echo x > .claude/scripts/x.sh"
	_denied
	_bash "$CONS" "cd /tmp && cd $PLUG && echo x > .claude/hooks/x.sh"
	_denied
}

@test "a <<- heredoc (tab-stripped) and a double-quoted delimiter are data too" {
	_bash "$PLUG" "$(printf 'cat <<-EOF > /tmp/notes\n\tfoo > .claude/scripts/cr/x.sh\n\tEOF\necho done')"
	_allowed
	_bash "$PLUG" "$(printf 'cat <<"END" > /tmp/notes\nfoo > .claude/hooks/x.sh\nEND')"
	_allowed
}

@test "the command AFTER a heredoc is still parsed" {
	_bash "$PLUG" "$(printf 'cat <<EOF > /tmp/notes\nbody\nEOF\necho x > .claude/scripts/cr/x.sh')"
	_denied
}

@test "a failing tokenizer DENIES rather than allowing an unparsed command" {
	mkdir -p "$TEST_TMP/badbin"
	printf '#!/bin/sh\nexit 3\n' >"$TEST_TMP/badbin/awk"
	chmod +x "$TEST_TMP/badbin/awk"
	jq -nc --arg c "echo hello" --arg d "$PLUG" '{tool_name:"Bash", tool_input:{command:$c}, cwd:$d}' >"$TEST_TMP/p.json"
	run bash -c "cd '$PLUG' && PATH='$TEST_TMP/badbin:$PATH' bash '$GUARD' < '$TEST_TMP/p.json'"
	_denied
	assert_output_contains "tokenizer failed"
}

@test "a bypass with the audit writer missing is REFUSED and says why" {
	local g="$TEST_TMP/g"
	_guard_copy "$g" no-skip-lib
	jq -nc --arg c "SYMLINK_WRITE_GUARD_SKIP=1 cat > .claude/scripts/cr/x.sh" --arg d "$PLUG" '{tool_name:"Bash", tool_input:{command:$c}, cwd:$d}' >"$TEST_TMP/p.json"
	run bash -c "cd '$PLUG' && bash '$g/hooks/symlink-write-guard.sh' < '$TEST_TMP/p.json'"
	_denied
	assert_output_contains "pipeline-skip.sh not found"
}

@test "an unfinished substitution, expansion or arithmetic still checks the protected words" {
	local cmd
	for cmd in 'cat > .claude/scripts/cr/x.sh $(echo' 'cat > .claude/hooks/x.sh ${X' 'cat > .claude/_lib/x.sh $((1+'; do
		_bash "$PLUG" "$cmd"
		_denied || {
			echo "cmd: $cmd"
			return 1
		}
	done
	# ...and the same unfinished shape over a REAL dir stays allowed.
	_bash "$CONS" 'cat > .claude/scripts/deploy/x.sh $(echo'
	_allowed
}

@test "a symlinked .claude dir itself, a symlinked subdir and a dangling leaf are refused" {
	local r="$TEST_TMP/r"
	mkdir -p "$r/real-claude/scripts" "$r/elsewhere"
	ln -s real-claude "$r/.claude"
	_tool "$r" Write "$r/.claude/scripts/x.sh"
	_denied
	# Real .claude/scripts, but a symlinked directory below it.
	mkdir -p "$CONS/.claude/scripts/real"
	ln -s "$r/elsewhere" "$CONS/.claude/scripts/linked-dir"
	_tool "$CONS" Write "$CONS/.claude/scripts/linked-dir/x.sh"
	_denied
	_tool "$CONS" Write "$CONS/.claude/scripts/real/x.sh"
	_allowed
	# A dangling leaf symlink: -L is checked before -e.
	ln -s "$r/does-not-exist.sh" "$CONS/.claude/hooks/dangling.sh"
	_tool "$CONS" Write "$CONS/.claude/hooks/dangling.sh"
	_denied
}

@test "Rule B exempts a temp dir on PATH (where test stubs live)" {
	mkdir -p "$TEST_TMP/stubbin"
	jq -nc --arg c "printf x > $TEST_TMP/stubbin/git" --arg d "$PLUG" '{tool_name:"Bash", tool_input:{command:$c}, cwd:$d}' >"$TEST_TMP/p.json"
	run bash -c "cd '$PLUG' && PATH='$TEST_TMP/stubbin:$PATH' bash '$GUARD' < '$TEST_TMP/p.json'"
	_allowed
}

# --- second Phase 0.5 round ---------------------------------------------------

@test "a relative Bash write through a symlinked .claude is refused, even with no protected dir inside" {
	local r="$TEST_TMP/r" e="$TEST_TMP/r-empty"
	mkdir -p "$r/real-claude/scripts" "$e/empty-claude"
	ln -s real-claude "$r/.claude"
	ln -s empty-claude "$e/.claude"
	_bash "$r" "echo x > .claude/scripts/x.sh"
	_denied
	# The protected dir does not exist under the linked .claude: the link
	# alone decides where a new .claude/hooks/ would be created.
	_bash "$e" "mkdir -p .claude/hooks && echo x > .claude/hooks/x.sh"
	_denied
}

@test "an fd-prefixed heredoc (3<<EOF) is data too" {
	_bash "$PLUG" "$(printf 'cat 3<<EOF\nfoo > .claude/scripts/cr/x.sh\nEOF')"
	_allowed
	# ...and parsing resumes after it: an allow above is not an early exit.
	_bash "$PLUG" "$(printf 'cat 3<<EOF\nbody\nEOF\necho x > .claude/scripts/cr/x.sh')"
	_denied
	_bash "$PLUG" "$(printf 'cat <<-EOF\n\tbody\n\tEOF\necho x > .claude/hooks/x.sh')"
	_denied
}

@test "ANSI-C escapes are decoded, so they cannot hide a protected path" {
	# bash turns each of these into .claude/scripts/cr/x.sh before the
	# redirect opens it; the guard has to see the same name.
	local cmd
	for cmd in "echo x > \$'\\x2eclaude/scripts/cr/x.sh'" \
		"echo x > \$'\\056claude/scripts/cr/x.sh'" \
		"echo x > \$'\\u002eclaude/scripts/cr/x.sh'"; do
		_bash "$PLUG" "$cmd"
		_denied || {
			echo "cmd: $cmd"
			return 1
		}
	done
}

@test "tokenizer edges: ANSI-C quoting, >& file, |&, an escaped space" {
	_bash "$PLUG" "echo x > \$'.claude/scripts/cr/x.sh'"
	_denied
	_bash "$PLUG" "echo x >& .claude/scripts/cr/x.sh"
	_denied
	_bash "$PLUG" "echo x |& tee .claude/hooks/x.sh"
	_denied
	_bash "$PLUG" 'echo x > .claude/scripts/a\ b.sh'
	_denied
	assert_output_contains "a b.sh"
}

@test "tokenizer edges: a here-string and a comment are not writes" {
	_bash "$PLUG" 'cat <<< ".claude/scripts/x.sh > y" | wc -c'
	_allowed
	_bash "$PLUG" 'echo ok # > .claude/scripts/cr/x.sh'
	_allowed
	# ...but a real redirect after a here-string still is.
	_bash "$PLUG" 'cat <<< x > .claude/scripts/cr/x.sh'
	_denied
}

@test "a cd to ~/... and a relative cd are both followed" {
	local h="$TEST_TMP/home"
	_mkrepo_plugin "$h/proj"
	jq -nc --arg c "cd ~/proj && echo x > .claude/scripts/x.sh" --arg d "$CONS" '{tool_name:"Bash", tool_input:{command:$c}, cwd:$d}' >"$TEST_TMP/p.json"
	run bash -c "cd '$CONS' && HOME='$h' bash '$GUARD' < '$TEST_TMP/p.json'"
	_denied
	_bash "$TEST_TMP" "cd plugin && echo x > .claude/hooks/x.sh"
	_denied
	_bash "$TEST_TMP" "cd consumer && echo x > .claude/hooks/x.sh"
	_allowed
}

@test "an inline bypass adds exactly ONE row, with a real sha and branch when there are commits" {
	git -C "$PLUG" -c user.name=t -c user.email=t@example.invalid commit -q --allow-empty -m fixture
	local log="$PLUG/.claude/logs/pipeline-skip.jsonl" before=0 after row
	[ ! -f "$log" ] || before=$(wc -l <"$log")
	_bash "$PLUG" 'SYMLINK_WRITE_GUARD_SKIP=1 SYMLINK_WRITE_GUARD_SKIP_REASON=one cat > .claude/scripts/cr/x.sh'
	_allowed
	after=$(wc -l <"$log")
	[ $((after - before)) -eq 1 ] || {
		echo "rows before=$before after=$after"
		return 1
	}
	row=$(_skip_row "$PLUG") || return 1
	[[ $(printf '%s' "$row" | jq -r .sha) =~ ^[0-9a-f]{40}$ ]] || {
		echo "row: $row"
		return 1
	}
	[ -n "$(printf '%s' "$row" | jq -r .branch)" ] || return 1
	case "$(printf '%s' "$row" | jq -r .branch)" in
	*$'\n'* | unknown)
		echo "row: $row"
		return 1
		;;
	esac
}
