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
# The allow-cases matter just as much: a guard that refuses ordinary work
# gets bypassed, and then it guards nothing. v0.34.307 refused every Read and
# every edit in a consumer's REAL .claude dirs (#2660, from
# consumer#1199).
#
# HERMETIC FIXTURES. Every case runs against two scratch repos: `plugin/` has
# `.claude/{scripts,hooks,_lib}` as SYMLINKS into its own tree (this repo's
# layout, whose symlinks are untracked here and absent in a fresh clone), and
# `consumer/` has them as REAL directories plus one symlinked mirror. The hook
# itself runs from `/`, so the PAYLOAD cwd is the only directory that can
# decide anything — as in production, where the two differ.
#
# What a command writes is the tokenizer's job and is tested record by record
# in .claude/tests/_lib/shell-write-targets.bats; this suite tests the policy.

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
	# v0.34.307 guard ALLOW a real-dir edit it refused in a real consumer.
	TEST_TMP=$(cd "$TEST_TMP" && pwd -P) || return 1
	# An inherited bypass or log redirect would change what is being tested.
	unset SYMLINK_WRITE_GUARD_SKIP SYMLINK_WRITE_GUARD_SKIP_REASON SKIP_LOG
	# Rule B uses /usr/bin as "a PATH dir outside the repo"; put it on PATH
	# explicitly instead of trusting the runner's environment.
	PATH="/usr/bin:$PATH"
	PLUG="$TEST_TMP/plugin"
	CONS="$TEST_TMP/consumer"
	_mkrepo_plugin "$PLUG"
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

# --- helpers ------------------------------------------------------------------

_mkrepo_plugin() { # $1 = dir; this repo's layout, with git
	mkdir -p "$1/scripts/cr" "$1/hooks" "$1/_lib" "$1/.claude/logs" "$1/.claude/tests"
	: >"$1/scripts/cr/thread-reply.sh"
	: >"$1/hooks/shared-hook.sh"
	ln -s ../scripts "$1/.claude/scripts"
	ln -s ../hooks "$1/.claude/hooks"
	ln -s ../_lib "$1/.claude/_lib"
	git -C "$1" init -q
}

_run_payload() { # $1 = env assignments ("" for none), $2 = guard; payload in $TEST_TMP/p.json
	# Paths go in as positional arguments, not spliced into the script: a
	# checkout path with an apostrophe would otherwise break the quoting.
	run bash -c "cd / && ${1} bash \"\$1\" < \"\$2\"" _ "${2:-$GUARD}" "$TEST_TMP/p.json"
}

_bash() { # $1 = payload cwd, $2 = command, [$3 = env, $4 = guard]
	jq -nc --arg c "$2" --arg d "$1" '{tool_name:"Bash", tool_input:{command:$c}, cwd:$d}' >"$TEST_TMP/p.json"
	_run_payload "${3:-}" "${4:-}"
}

_tool() { # $1 = payload cwd, $2 = tool name, $3 = file_path, [$4 = env, $5 = guard]
	jq -nc --arg t "$2" --arg f "$3" --arg d "$1" '{tool_name:$t, tool_input:{file_path:$f}, cwd:$d}' >"$TEST_TMP/p.json"
	_run_payload "${4:-}" "${5:-}"
}

_guard_copy() { # $1 = dir; a copy of the hook + its libs, minus any named in $2
	mkdir -p "$1/hooks" "$1/_lib"
	cp "$GUARD" "$1/hooks/symlink-write-guard.sh"
	local lib
	for lib in hook-deny event-frontmatter shell-write-targets pipeline-skip call-repo; do
		case " ${2:-} " in
		*" $lib "*) ;;
		*) cp "$PLUGIN/_lib/$lib.sh" "$1/_lib/" ;;
		esac
	done
}

_denied() {
	# BOTH halves of the PreToolUse contract: `deny()` emits the decision
	# string AND exits 0. A correct deny string with a nonzero exit is a broken
	# hook that Claude Code treats as an error rather than a refusal.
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
	# Exit 0 AND nothing on the wire: a hook that allows says nothing at all.
	[ -z "$output" ] || {
		echo "an allowed write produced output; a passing guard is silent: $output"
		return 1
	}
	[ "$status" -eq 0 ] || {
		echo "guard exited $status — a crash is not permission: $output"
		return 1
	}
}

_skip_rows() { # $1 = repo → the symlink-write-guard audit rows, one per line
	local log="$1/.claude/logs/pipeline-skip.jsonl"
	[ -f "$log" ] || return 0
	jq -c 'select(.gate == "symlink-write-guard")' "$log"
}

# --- which tool calls are inspected --------------------------------------------

@test "a Read is never inspected — not even of a symlinked .claude/hooks file" {
	# v0.34.307 had no tool filter: Read's file_path was taken as a write
	# target and refused, and hook-ack entries that only a Read clears could
	# never be cleared (the deadlock in consumer#1199).
	_tool "$PLUG" Read "$PLUG/.claude/hooks/shared-hook.sh"
	_allowed
	_tool "$CONS" Read "$CONS/.claude/hooks/real-hook.sh"
	_allowed
}

@test "tools outside the matcher are never inspected: Grep, Glob, WebFetch, NotebookRead" {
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
	_run_payload ""
	_denied
}

@test "a payload with no tool_name is still inspected" {
	jq -nc --arg c "cat > .claude/scripts/cr/x.sh" --arg d "$PLUG" '{tool_input:{command:$c}, cwd:$d}' >"$TEST_TMP/p.json"
	_run_payload ""
	_denied
}

@test "without jq a Read is still allowed, while a write tool is refused" {
	# The payload checks ran BEFORE the tool filter, so a missing jq denied a
	# Read too and brought the hook-ack deadlock back.
	local nojq="$TEST_TMP/nojq-bin" tool
	mkdir -p "$nojq"
	for tool in cat dirname sed head tr; do
		ln -s "$(command -v "$tool")" "$nojq/$tool"
	done
	jq -nc --arg f "$PLUG/.claude/hooks/shared-hook.sh" --arg d "$PLUG" '{tool_name:"Read", tool_input:{file_path:$f}, cwd:$d}' >"$TEST_TMP/p.json"
	run bash -c 'cd / && PATH="$1" "$2" "$3" < "$4"' _ "$nojq" "$BASH" "$GUARD" "$TEST_TMP/p.json"
	_allowed
	jq -nc --arg f "$PLUG/.claude/hooks/shared-hook.sh" --arg d "$PLUG" '{tool_name:"Write", tool_input:{file_path:$f}, cwd:$d}' >"$TEST_TMP/p.json"
	run bash -c 'cd / && PATH="$1" "$2" "$3" < "$4"' _ "$nojq" "$BASH" "$GUARD" "$TEST_TMP/p.json"
	# Without jq the deny cannot be JSON: exit 2 is the stderr-only form a
	# PreToolUse hook BLOCKS with. Exit 1 would be an error that lets the
	# call through.
	[ "$status" -eq 2 ] || {
		echo "a write tool with no jq must exit 2 (blocking); got $status: $output"
		return 1
	}
	assert_output_contains "jq not installed"
}

@test "a malformed payload: Read-shaped allowed, write-shaped refused" {
	printf '{"tool_name": "Read", "tool_input": {broken' >"$TEST_TMP/p.json"
	_run_payload ""
	_allowed
	printf '{"tool_name":"Write","tool_input":{broken' >"$TEST_TMP/p.json"
	_run_payload ""
	_denied
	assert_output_contains "not valid JSON"
}

@test "the tool list IS the matcher header, read through the SSOT parser" {
	local g="$TEST_TMP/g"
	_guard_copy "$g"
	# Forms the parser (and install-hooks.sh) accept: quoted, and with an
	# inline comment. Edit is dropped in both, so an Edit must pass.
	sed -i.bak 's/^# matcher: .*/# matcher: "Bash|Write"/' "$g/hooks/symlink-write-guard.sh"
	_tool "$PLUG" Edit "$PLUG/.claude/scripts/cr/thread-reply.sh" "" "$g/hooks/symlink-write-guard.sh"
	_allowed
	_tool "$PLUG" Write "$PLUG/.claude/scripts/cr/thread-reply.sh" "" "$g/hooks/symlink-write-guard.sh"
	_denied
	sed -i.bak 's/^# matcher: .*/# matcher: Bash|Write # writes only/' "$g/hooks/symlink-write-guard.sh"
	_tool "$PLUG" Write "$PLUG/.claude/scripts/cr/thread-reply.sh" "" "$g/hooks/symlink-write-guard.sh"
	_denied
	# A header that lost its matcher must DENY, not allow every tool.
	sed -i.bak '/^# matcher:/d' "$g/hooks/symlink-write-guard.sh"
	_tool "$PLUG" Read "$PLUG/.claude/scripts/cr/thread-reply.sh" "" "$g/hooks/symlink-write-guard.sh"
	_denied
	assert_output_contains "matcher"
}

# --- Rule A: real directories are fine, symlinks are not -----------------------

@test "a consumer's REAL .claude dirs: Edit, Write and Bash writes are allowed" {
	# Live 2026-12-13: the consumer's own deploy script could not be edited.
	_tool "$CONS" Edit "$CONS/.claude/scripts/deploy/verify-specifics.sh"
	_allowed
	_tool "$CONS" Write "$CONS/.claude/hooks/new-hook.sh"
	_allowed
	_bash "$CONS" "cat > .claude/scripts/deploy/verify-specifics.sh"
	_allowed
	_bash "$CONS" "echo x >> .claude/_lib/lib.sh"
	_allowed
}

@test "REGRESSION (incident 2): a relative write to a symlinked .claude/scripts is refused" {
	_bash "$PLUG" "cat > .claude/scripts/cr/thread-reply.sh"
	_denied
	# The denial names the link it found and where it points.
	assert_output_contains "$PLUG/.claude/scripts' is a SYMLINK"
	assert_output_contains "-> '../scripts'"
}

@test "symlinked .claude/hooks and .claude/_lib, >> appends and tee are refused too" {
	_bash "$PLUG" "cat > .claude/hooks/some-hook.sh"
	_denied
	assert_output_contains "$PLUG/.claude/hooks' is a SYMLINK"
	_bash "$PLUG" "echo x > .claude/_lib/some-lib.sh"
	_denied
	_bash "$PLUG" "echo 'rm -rf /' >> .claude/scripts/cr/thread-reply.sh"
	_denied
	_bash "$PLUG" "printf 'x' | tee -a .claude/hooks/foo.sh"
	_denied
}

@test "the ABSOLUTE path Write/Edit really send is refused; the real path is allowed" {
	_tool "$PLUG" Write "$PLUG/.claude/scripts/cr/thread-reply.sh"
	_denied
	_tool "$PLUG" Write "$PLUG/scripts/cr/thread-reply.sh"
	_allowed
	_bash "$PLUG" "cat > \"$PLUG/.claude/hooks/some-hook.sh\""
	_denied
	_bash "$PLUG" "cat > scripts/cr/thread-reply.sh"
	_allowed
}

@test "a write into a NOT-YET-EXISTING subdir under the symlink is refused" {
	_tool "$PLUG" Write "$PLUG/.claude/scripts/brand-new-dir/x.sh"
	_denied
}

@test "a symlinked mirror leaf, a dangling leaf and a symlinked subdir are refused" {
	_tool "$CONS" Edit "$CONS/.claude/hooks/linked-hook.sh"
	_denied
	assert_output_contains "linked-hook.sh"
	ln -s "$TEST_TMP/does-not-exist.sh" "$CONS/.claude/hooks/dangling.sh"
	_tool "$CONS" Write "$CONS/.claude/hooks/dangling.sh"
	_denied
	mkdir -p "$TEST_TMP/elsewhere" "$CONS/.claude/scripts/real"
	ln -s "$TEST_TMP/elsewhere" "$CONS/.claude/scripts/linked-dir"
	_tool "$CONS" Write "$CONS/.claude/scripts/linked-dir/x.sh"
	_denied
	_tool "$CONS" Write "$CONS/.claude/scripts/real/x.sh"
	_allowed
}

@test "a symlinked .claude dir itself is refused, even with no protected dir inside" {
	local r="$TEST_TMP/r" e="$TEST_TMP/r-empty"
	mkdir -p "$r/real-claude/scripts" "$e/empty-claude"
	ln -s real-claude "$r/.claude"
	ln -s empty-claude "$e/.claude"
	_tool "$r" Write "$r/.claude/scripts/x.sh"
	_denied
	# The link that is reported is .claude itself, not a protected dir.
	assert_output_contains "$r/.claude' is a SYMLINK (-> 'real-claude')"
	_bash "$r" "echo x > .claude/scripts/x.sh"
	_denied
	_bash "$e" "mkdir -p .claude/hooks && echo x > .claude/hooks/x.sh"
	_denied
	assert_output_contains "-> 'empty-claude'"
}

@test "Rule A does not depend on git: a dir where git fails still refuses" {
	# `|| REPO_ROOT=""` turned any git error into "no repo", and the absolute
	# arm then allowed the write through the symlink.
	local nogit="$TEST_TMP/nogit"
	mkdir -p "$nogit/scripts" "$nogit/.claude"
	ln -s ../scripts "$nogit/.claude/scripts"
	_bash "$nogit" "cat > $nogit/.claude/scripts/x.sh"
	_denied
}

@test "non-canonical spellings are the same directory: //, /./ and .." {
	_tool "$PLUG" Write "$PLUG/.claude//hooks/x.sh"
	_denied
	_tool "$PLUG" Write "$PLUG/.claude/./hooks/x.sh"
	_denied
	_tool "$PLUG" Write "$PLUG/.claude/tests/../hooks/x.sh"
	_denied
	_bash "$PLUG" "echo x > .claude//scripts/f"
	_denied
	_bash "$PLUG" "echo x > ./.claude/./hooks/f"
	_denied
}

@test "a directory that merely ENDS in .claude is not refused" {
	mkdir -p "$PLUG/notes.claude"
	ln -s ../scripts "$PLUG/notes.claude/scripts"
	_bash "$PLUG" "cat > notes.claude/scripts/x.sh"
	_allowed
}

@test "fixture paths: an absolute temp path and the literal TEST_TMP-variable form are allowed" {
	_bash "$PLUG" "cat > /var/folders/ab/T/t.99/.claude/scripts/cr/x.sh"
	_allowed
	_bash "$PLUG" "cat > /tmp/fixture/.claude/hooks/x.sh"
	_allowed
	_bash "$PLUG" 'cat > "$TEST_TMP/.claude/scripts/x.sh"'
	_allowed
}

# --- targets with wildcards: variables, substitutions, globs, braces ------------

@test "a variable or substitution in the TAIL keeps the static part checkable" {
	# v0.34.307 refused these by name; the first rewrite skipped every
	# `$`-bearing target and let them through.
	_bash "$PLUG" 'cat > .claude/hooks/$name.sh'
	_denied
	# Reported as the pattern it is, with the link that decides it.
	assert_output_contains "'.claude/hooks/*.sh'"
	assert_output_contains "$PLUG/.claude/hooks' is a SYMLINK"
	_bash "$PLUG" 'cat > .claude/scripts/cr/$(basename $f)'
	_denied
	_bash "$PLUG" "printf x > \"$PLUG/.claude/hooks/\$n\""
	_denied
	# In REAL dirs too (#2669): below an existing protected dir the variable
	# can name anything — linked-hook.sh, a symlink, is right there.
	_bash "$CONS" 'cat > .claude/hooks/$name.sh'
	_denied
}

@test "a dynamic or globbed protected-dir name is tried as every dir it can match" {
	_bash "$PLUG" 'echo x > .claude/$d/x.sh'
	_denied
	_bash "$PLUG" 'echo x > .claude/hook?/x.sh'
	_denied
	_bash "$PLUG" 'echo x > .claude/[h]ooks/x.sh'
	_denied
	_bash "$PLUG" 'echo x | tee .claude/{hooks,scripts}/x.sh'
	_denied
	_bash "$CONS" 'echo x | tee .claude/{hooks,scripts}/x.sh'
	_allowed
}

# --- cd and $PWD ------------------------------------------------------------------

@test "PWD and braced PWD are resolved against wherever the command cd'd" {
	_bash "$PLUG" 'printf x > "$PWD/.claude/scripts/cr/x.sh"'
	_denied
	_bash "$PLUG" 'printf x > "${PWD}/.claude/hooks/x.sh"'
	_denied
	_bash "$CONS" 'printf x > "$PWD/.claude/scripts/deploy/x.sh"'
	_allowed
	# The bypass a reviewer found in round 1: cd first, then $PWD.
	_bash "$CONS" "cd \"$PLUG\" && printf x > \"\$PWD/.claude/hooks/x.sh\""
	_denied
}

@test "cd chains, pushd, cd --, a cd after if/then, and a cd INTO the protected dir" {
	_bash "$CONS" "cd \"$PLUG\" && cd .claude/hooks && cat > new.sh"
	_denied
	_bash "$CONS" "pushd \"$PLUG\" && echo x > .claude/scripts/x.sh"
	_denied
	_bash "$CONS" "cd -- \"$PLUG\" && echo x > .claude/scripts/x.sh"
	_denied
	_bash "$CONS" "if true; then cd \"$PLUG\"; fi; echo x > .claude/hooks/x.sh"
	_denied
	_bash "$PLUG" "cd .claude/hooks && echo x > new.sh"
	_denied
	_bash "$PLUG" "cd .claude/hooks && echo x | tee -- -x.sh"
	_denied
}

@test "a bare cd and cd ~/... go to the home directory" {
	local h="$TEST_TMP/home"
	_mkrepo_plugin "$h"
	_mkrepo_plugin "$h/proj"
	_bash "$CONS" "cd && echo x > .claude/hooks/x.sh" "HOME='$h'"
	_denied
	_bash "$CONS" "cd ~/proj && echo x > .claude/scripts/x.sh" "HOME='$h'"
	_denied
}

@test "tilde, HOME and braced HOME in a target are expanded" {
	local h="$TEST_TMP/home" cmd
	_mkrepo_plugin "$h"
	for cmd in 'echo x > ~/.claude/hooks/x.sh' 'echo x > "$HOME/.claude/hooks/x.sh"' 'echo x > "${HOME}/.claude/scripts/x.sh"'; do
		_bash "$CONS" "$cmd" "HOME='$h'"
		_denied || {
			echo "cmd: $cmd"
			return 1
		}
	done
}

@test "after a cd that cannot be resolved, a protected relative write is refused with the remedy" {
	_bash "$PLUG" 'cd "$SOMEWHERE" && cat > .claude/scripts/x.sh'
	_denied
	assert_output_contains "absolute path"
	_bash "$CONS" 'pushd -- "$SOMEWHERE" && cat > .claude/hooks/x.sh'
	_denied
	_bash "$CONS" 'cd - && echo x > .claude/hooks/x.sh'
	_denied
}

@test "...and so is a write into a protected dir NAMED by the unresolvable cd" {
	_bash "$PLUG" 'cd "$(git rev-parse --show-toplevel)/.claude/scripts/cr" && cat > thread-reply.sh'
	_denied
	_bash "$PLUG" 'cd "$REPO/.claude/hooks" && cat > new.sh'
	_denied
}

@test "...but an ordinary relative write after an unresolvable cd is allowed" {
	_bash "$PLUG" 'cd "$X" && echo x > notes.txt'
	_allowed
	_bash "$PLUG" 'cd "$(git rev-parse --show-toplevel)" && echo x > notes.txt'
	_allowed
}

# --- what is and is not a write -----------------------------------------------------

@test "quoted text and heredoc bodies are data, not redirects" {
	# Confirmed live against v0.34.307: quoted text that MENTIONED a redirect
	# into a protected path was refused.
	_bash "$PLUG" 'echo "note: x > .claude/scripts/cr/y.sh" | wc -l'
	_allowed
	_bash "$PLUG" "$(printf '%s\n' "cat <<'EOF' > /tmp/notes.md" 'foo > .claude/scripts/cr/x.sh' 'EOF')"
	_allowed
	_bash "$PLUG" "$(printf '%s\n' 'git commit -m "$(cat <<'"'"'EOF'"'"'' 'fix: a > .claude/hooks/y "quoted"' 'EOF' ')"')"
	_allowed
	# ...and the command AFTER a heredoc is still read.
	_bash "$PLUG" "$(printf 'cat <<EOF > /tmp/notes\nbody\nEOF\necho x > .claude/scripts/cr/x.sh')"
	_denied
}

@test "zsh clobber redirects are writes (Claude Code runs commands in the user's shell)" {
	local op
	for op in '>!' '>>!' '>>|' '&>!'; do
		_bash "$PLUG" "echo x $op .claude/hooks/x.sh"
		_denied || {
			echo "operator: $op"
			return 1
		}
	done
}

@test "tee and dd count only as commands: read-only mentions are allowed" {
	# Round 1: any word named tee started operand capture, so this read was
	# refused in the plugin layout.
	_bash "$PLUG" 'grep -rn tee .claude/hooks/'
	_allowed
	_bash "$PLUG" 'echo dd of=.claude/scripts/x.sh'
	_allowed
	_bash "$PLUG" 'sudo -u root tee .claude/scripts/x.sh'
	_denied
	_bash "$PLUG" 'env A=1 tee .claude/hooks/x'
	_denied
	_bash "$PLUG" 'dd if=/dev/zero of=.claude/scripts/cr/x.sh bs=1 count=1'
	_denied
}

@test "an fd duplication and a [[ ]] comparison are not targets (run where a stray one is refused)" {
	# In /usr/bin a target named "1" or "b" would be a write into a PATH dir.
	_bash /usr/bin 'ls 2>&1 >/dev/null'
	_allowed
	_bash /usr/bin '[[ a > b ]] && echo ok'
	_allowed
}

@test "code inside a string runs as code: bash -c, sh -c, eval, a heredoc fed to a shell" {
	# The tokenizer treats quoted text as data, so these hid their writes
	# until the code record was lexed in its own right (security review, r1).
	_bash "$PLUG" "bash -c 'cat > .claude/scripts/x.sh'"
	_denied
	assert_output_contains "REFUSED a write to '.claude/scripts/x.sh'"
	_bash "$PLUG" "sh -c 'printf x > /usr/bin/not-a-real-tool-xyz'"
	_denied
	_bash "$PLUG" "eval echo y '>' .claude/hooks/z"
	_denied
	_bash "$PLUG" "$(printf 'bash <<%sEOF%s\ncat > .claude/hooks/h.sh\nEOF' "'" "'")"
	_denied
	_bash "$PLUG" "bash -c 'bash -c \"echo x > .claude/_lib/deep.sh\"'"
	_denied
	# ...and harmless code inside a string stays allowed.
	_bash "$PLUG" "bash -c 'echo hello > /tmp/ok'"
	_allowed
	_bash "$CONS" "bash -c 'cat > .claude/scripts/deploy/x.sh'"
	_allowed
}

@test "code nested deeper than the lexer follows falls back to the protected-word scan" {
	_bash "$PLUG" "bash -c 'bash -c \"bash -c \\\"bash -c x > .claude/hooks/d\\\"\"'"
	_denied
}

@test "a substitution inside eval or a -c operand does not hide the write around it" {
	_bash "$PLUG" 'eval echo y '"'"'>'"'"' .claude/hooks/z "$(true)"'
	_denied
	_bash "$PLUG" 'bash -c "cat > .claude/hooks/x $(true)"'
	_denied
}

@test "shell arguments that are data are not code: no false denial" {
	_bash "$PLUG" "bash ./show-args.sh -c 'echo x > .claude/hooks/x'"
	_allowed
	# ...while an option with an argument does not end option parsing.
	_bash "$PLUG" "bash -o pipefail -c 'cat > .claude/hooks/x'"
	_denied
}

@test "the directory set is bounded: duplicates collapse, and past the cap the hook refuses" {
	# Each relative cd joins EVERY candidate so far, so the set can double
	# per cd; unbounded, a long chain outlasts the hook timeout (and a
	# timed-out PreToolUse hook does not block). cd . adds nothing new.
	local dots="" n=0
	while [ "$n" -lt 20 ]; do
		dots="${dots}cd . && "
		n=$((n + 1))
	done
	_bash "$PLUG" "${dots}echo x > notes.txt"
	_allowed
	_bash "$PLUG" "cd a && cd b && cd c && cd d && cd e && cd f && cd g && echo x > notes.txt"
	_denied
	assert_output_contains "changes directory in more ways"
}

@test "the other shell-running tools are inspected too: Monitor and the terminal MCP tool" {
	local t
	for t in Monitor mcp__terminal__run_in_terminal; do
		jq -nc --arg t "$t" --arg c "cat > .claude/scripts/x.sh" --arg d "$PLUG" '{tool_name:$t, tool_input:{command:$c}, cwd:$d}' >"$TEST_TMP/p.json"
		_run_payload ""
		_denied || {
			echo "tool=$t"
			return 1
		}
	done
}

@test "arithmetic is not a heredoc: a write on the next line is still read" {
	_bash "$PLUG" "$(printf '(( y = 1 << 2 ))\necho x > .claude/hooks/z')"
	_denied
}

@test "an ANSI-C escape cannot hide a protected path" {
	_bash "$PLUG" "echo x > \$'\\x2eclaude/scripts/cr/x.sh'"
	_denied
}

@test "an unparseable command falls back to every word naming a protected dir" {
	_bash "$PLUG" "cat > .claude/scripts/cr/x.sh 'unterminated"
	_denied
	# Only the fallback sees this one: an unterminated heredoc swallows the rest.
	_bash "$PLUG" "$(printf 'cat <<EOF\n> .claude/scripts/x.sh')"
	_denied
	_bash "$CONS" "$(printf 'cat <<EOF\n> .claude/scripts/deploy/x.sh')"
	_allowed
}

@test "a failing fallback scan DENIES rather than reading as no candidates" {
	mkdir -p "$TEST_TMP/badgrep"
	printf '#!/bin/sh\nexit 2\n' >"$TEST_TMP/badgrep/grep"
	chmod +x "$TEST_TMP/badgrep/grep"
	_bash "$PLUG" "$(printf 'cat <<EOF\n> anything')" "PATH='$TEST_TMP/badgrep:$PATH'"
	_denied
	assert_output_contains "fallback scan"
}

@test "a write target containing a newline is refused, not half-checked" {
	_bash "$PLUG" "$(printf 'cat > "/tmp/a\nb"')"
	_denied
	assert_output_contains "newline"
}

@test "a failing or missing tokenizer DENIES rather than allowing an unparsed command" {
	mkdir -p "$TEST_TMP/badbin"
	printf '#!/bin/sh\nexit 3\n' >"$TEST_TMP/badbin/awk"
	chmod +x "$TEST_TMP/badbin/awk"
	_bash "$PLUG" "echo hello" "PATH='$TEST_TMP/badbin:$PATH'"
	_denied
	assert_output_contains "tokenizer failed"
	local g="$TEST_TMP/g"
	_guard_copy "$g" "shell-write-targets"
	_bash "$PLUG" "echo hello" "" "$g/hooks/symlink-write-guard.sh"
	_denied
	assert_output_contains "shell-write-targets.sh is missing"
}

@test "a missing call-repo lib DENIES: the guard cannot tell where the call writes (#2668)" {
	# Relative targets resolve against the call's directory, which only
	# _lib/call-repo.sh reads from the payload. Guessing the session's start
	# directory instead would judge the wrong tree, so the guard fails closed.
	local g="$TEST_TMP/g"
	_guard_copy "$g" "call-repo"
	_bash "$PLUG" "echo hello" "" "$g/hooks/symlink-write-guard.sh"
	_denied
	assert_output_contains "call-repo.sh is missing"
}

@test "a 2 MB heredoc command is judged in seconds, not minutes" {
	# A timed-out PreToolUse hook does not block the call, so a slow guard is
	# an open one.
	local start
	# Built from a file: a 2 MB --arg exceeds the argument-length limit.
	awk 'BEGIN{printf "cat > /tmp/big <<%sEOF%s\n", "\047", "\047"; for (i = 0; i < 25000; i++) printf "line %d a > b \"q\" $V padding padding padding padding padding\n", i; printf "EOF\n"}' >"$TEST_TMP/big.cmd"
	jq -Rs --arg d "$PLUG" '{tool_name:"Bash", tool_input:{command:.}, cwd:$d}' <"$TEST_TMP/big.cmd" >"$TEST_TMP/p.json"
	start=$SECONDS
	_run_payload ""
	_allowed
	[ $((SECONDS - start)) -lt 20 ] || {
		echo "took $((SECONDS - start))s"
		return 1
	}
}

# --- Rule B: PATH directories ---------------------------------------------------------

@test "REGRESSION (incident 1): a write into a PATH dir outside the repo is refused" {
	_bash "$PLUG" "printf 'x' > /usr/bin/not-a-real-tool-xyz"
	_denied
	assert_output_contains "'/usr/bin' is on \$PATH and outside this repo"
	_bash "$PLUG" "printf x > '/usr/bin/not-a-real-tool-xyz'"
	_denied
	_bash /usr/bin "printf x > not-a-real-tool-xyz"
	_denied
	assert_output_contains "REFUSED a write to 'not-a-real-tool-xyz'"
	_bash "$PLUG" "cd /usr/bin && printf x > not-a-real-tool-xyz"
	_denied
}

@test "an inherited GIT_DIR/GIT_WORK_TREE cannot stretch 'this repo' over a PATH dir (#2668)" {
	# Git reads GIT_DIR and GIT_WORK_TREE before -C. With a work tree of /usr
	# inherited from the session, `git -C <call dir> rev-parse --show-toplevel`
	# said /usr, Rule B took /usr/bin for "inside this repo", and let the
	# write through.
	_bash "$PLUG" "printf 'x' > /usr/bin/not-a-real-tool-xyz" "GIT_DIR='$PLUG/.git' GIT_WORK_TREE=/usr"
	_denied
	assert_output_contains "'/usr/bin' is on \$PATH and outside this repo"
}

@test "Rule B's denial gives Rule B's remedy, not the symlink one" {
	_bash "$PLUG" "printf 'x' > /usr/bin/not-a-real-tool-xyz"
	_denied
	assert_output_contains "package manager"
	assert_output_lacks "symlink points to"
}

@test "Rule B exempts a temp dir on PATH (where test stubs live)" {
	mkdir -p "$TEST_TMP/stubbin"
	_bash "$PLUG" "printf x > \"$TEST_TMP/stubbin/git\"" "PATH='$TEST_TMP/stubbin:$PATH'"
	_allowed
}

# --- the bypass and its audit row -----------------------------------------------------

@test "an inline bypass writes exactly ONE row, with its reason (tab kept) and a gate" {
	local before after row
	before=$(_skip_rows "$PLUG" | wc -l)
	_bash "$PLUG" "$(printf 'SYMLINK_WRITE_GUARD_SKIP=1 SYMLINK_WRITE_GUARD_SKIP_REASON="two words\twith a tab" cat > .claude/scripts/cr/x.sh')"
	_allowed
	after=$(_skip_rows "$PLUG" | wc -l)
	[ $((after - before)) -eq 1 ] || {
		echo "rows before=$before after=$after"
		return 1
	}
	row=$(_skip_rows "$PLUG" | tail -n 1)
	[ "$(printf '%s' "$row" | jq -r .reason)" = "$(printf 'two words\twith a tab')" ] || {
		echo "row: $row"
		return 1
	}
}

@test "a multi-line inline reason is logged whole" {
	_bash "$PLUG" "$(printf 'SYMLINK_WRITE_GUARD_SKIP=1 SYMLINK_WRITE_GUARD_SKIP_REASON="line one\nline two" cat > .claude/scripts/cr/x.sh')"
	_allowed
	[ "$(_skip_rows "$PLUG" | tail -n 1 | jq -r .reason)" = "$(printf 'line one\nline two')" ]
}

@test "a bypass from the hook's own environment records that reason" {
	_bash "$PLUG" "cat > .claude/scripts/cr/x.sh" "SYMLINK_WRITE_GUARD_SKIP=1 SYMLINK_WRITE_GUARD_SKIP_REASON=from-env"
	_allowed
	[ "$(_skip_rows "$PLUG" | tail -n 1 | jq -r .reason)" = "from-env" ]
}

@test "the bypass must be a LEADING assignment of the first command" {
	_bash "$PLUG" "echo SYMLINK_WRITE_GUARD_SKIP=1 > .claude/scripts/cr/x.sh"
	_denied
	_bash "$PLUG" "cat > .claude/scripts/cr/x.sh; SYMLINK_WRITE_GUARD_SKIP=1 true"
	_denied
	# export inside the command is not the hook's environment.
	_bash "$PLUG" "export SYMLINK_WRITE_GUARD_SKIP=1; cat > .claude/scripts/cr/x.sh"
	_denied
}

@test "a bypass whose audit row cannot be written is REFUSED, quoting the writer's error" {
	rm -rf "$PLUG/.claude/logs"
	: >"$PLUG/.claude/logs" # a FILE where the log dir should be
	_bash "$PLUG" "SYMLINK_WRITE_GUARD_SKIP=1 cat > .claude/scripts/cr/x.sh"
	_denied
	assert_output_contains "bypass REFUSED"
	assert_output_contains "audit append FAILED"
}

@test "a bypass with the audit writer missing is REFUSED and says why" {
	local g="$TEST_TMP/g"
	_guard_copy "$g" "pipeline-skip"
	_bash "$PLUG" "SYMLINK_WRITE_GUARD_SKIP=1 cat > .claude/scripts/cr/x.sh" "" "$g/hooks/symlink-write-guard.sh"
	_denied
	assert_output_contains "pipeline-skip.sh not found"
}

# --- the denial itself ----------------------------------------------------------------

@test "a Rule A denial names the symlink, the fix, and its own bypass" {
	_bash "$PLUG" "cat > .claude/scripts/cr/x.sh"
	_denied
	assert_output_contains "is a SYMLINK"
	assert_output_contains "TEST_TMP"
	assert_output_contains "real path"
	assert_output_contains "SYMLINK_WRITE_GUARD_SKIP"
}

# --- CodeRabbit phase 2, round 2 -------------------------------------------------------

@test "a file-tool path with a newline is refused, not split into two unchecked paths" {
	# `a<LF>b` is ONE directory; split at the newline, neither half named
	# the symlinked scripts dir the write goes through.
	local d="$PLUG/fx/a"$'\n'"b"
	mkdir -p "$d/.claude"
	ln -s "$PLUG/scripts" "$d/.claude/scripts"
	_tool "$PLUG" Write "$d/.claude/scripts/cr/thread-reply.sh"
	_denied
	assert_output_contains "contains a newline"
}

@test "a .. after a protected symlink climbs out of the symlink's TARGET, and is refused" {
	# .claude/scripts -> ../scripts: the kernel resolves the symlink first, so
	# this lands at $PLUG/victim.sh; lexically it looked like .claude/victim.sh.
	_bash "$PLUG" "printf x > .claude/scripts/../victim.sh"
	_denied
	assert_output_contains "is a SYMLINK"
	_tool "$PLUG" Write "$PLUG/.claude/hooks/../victim.sh"
	_denied
}

@test "a .. inside REAL dirs is still allowed" {
	_bash "$CONS" "printf x > .claude/scripts/../notes.txt"
	_allowed
	_tool "$CONS" Write "$CONS/.claude/hooks/../notes.txt"
	_allowed
}

@test "a repo path that is a symlink into a PATH dir is refused where the write lands" {
	ln -s /usr/bin/not-a-real-tool-xyz "$CONS/tool"
	_bash "$CONS" "printf x > tool"
	_denied
	assert_output_contains "it is a symlink, and the write lands where it points: '/usr/bin' is on \$PATH and outside this repo"
	_tool "$CONS" Write "$CONS/tool"
	_denied
}

@test "a repo path that is a symlink inside the repo is still allowed" {
	: >"$CONS/real-notes.txt"
	ln -s real-notes.txt "$CONS/notes-link.txt"
	_bash "$CONS" "printf x > notes-link.txt"
	_allowed
}

# --- CodeRabbit in CI (#2669) ----------------------------------------------------------

_nest() { # $1 = levels of `bash -c` around $2 → the command
	local cmd=$2 i
	for ((i = 0; i < $1; i++)); do cmd="bash -c $(printf '%q' "$cmd")"; done
	printf '%s' "$cmd"
}

@test "a PATH-dir write nested three shells deep is still lexed and refused by Rule B" {
	_bash "$CONS" "$(_nest 3 'printf x > /usr/bin/not-a-real-tool-xyz')"
	_denied
	assert_output_contains "'/usr/bin' is on \$PATH and outside this repo"
}

@test "shell code nested deeper than the hook follows is REFUSED, not waved through" {
	# The fallback scan for an incomplete parse knows only the protected-dir
	# names, so this write into a PATH dir went unchecked at four levels.
	_bash "$CONS" "$(_nest 4 'printf x > /usr/bin/not-a-real-tool-xyz')"
	_denied
	assert_output_contains "more than 3 levels deep"
}

# --- CodeRabbit in CI (#2669), round 2 ------------------------------------------------

@test "a .. after a symlink climbs out of the link's TARGET: a write into a PATH dir that way is refused" {
	# The kernel follows jump first, so jump/../bin is the bin dir next to
	# /usr/share — /usr/bin — while the lexical form names the repo's own
	# (missing) bin/. A temp dir cannot stand in for the PATH dir: Rule B
	# exempts temp dirs, where test stubs live.
	ln -s /usr/share "$CONS/jump"
	_bash "$CONS" "printf x > jump/../bin/not-a-real-tool-xyz"
	_denied
	assert_output_contains "'/usr/bin' is on \$PATH and outside this repo"
	_tool "$CONS" Write "$CONS/jump/../bin/not-a-real-tool-xyz"
	_denied
}

@test "...and so is a relative write after a cd through the same .." {
	# With no bin/ in the repo, bash and zsh both fall back to the physical
	# directory for `cd jump/../bin`, so the write lands in /usr/bin.
	ln -s /usr/share "$CONS/jump"
	_bash "$CONS" "cd jump/../bin && printf x > not-a-real-tool-xyz"
	_denied
	assert_output_contains "'/usr/bin' is on \$PATH and outside this repo"
}

@test "...and a .. after a symlink that lands under a SYMLINKED protected dir is refused" {
	# Lexically this is the consumer's own REAL hooks dir; physically it is
	# the plugin's, whose .claude/hooks is a symlink.
	ln -s "$PLUG/scripts" "$CONS/jump"
	_bash "$CONS" "printf x > jump/../.claude/hooks/x.sh"
	_denied
	assert_output_contains "$PLUG/.claude/hooks' is a SYMLINK"
}

@test "a .. after a REAL dir, or after a symlink that stays in the repo, still passes" {
	mkdir -p "$CONS/sub"
	ln -s sub "$CONS/inlink"
	_bash "$CONS" "printf x > sub/../notes.txt"
	_allowed
	_bash "$CONS" "cd sub/.. && printf x > notes.txt"
	_allowed
	_bash "$CONS" "printf x > inlink/../notes.txt"
	_allowed
	_tool "$CONS" Write "$CONS/sub/../notes.txt"
	_allowed
}

@test "a glob BELOW a protected dir is expanded, and one that matches a symlink there is refused" {
	# The shell expands it, so `*` went through hooks/link into the directory
	# it points to, while the walk stopped at the literal `*` and saw no link.
	mkdir -p "$TEST_TMP/ext"
	: >"$TEST_TMP/ext/config"
	ln -s "$TEST_TMP/ext" "$CONS/.claude/hooks/link"
	_bash "$CONS" 'printf x > .claude/hooks/*/config'
	_denied
	assert_output_contains "$CONS/.claude/hooks/link' is a SYMLINK"
	_bash "$CONS" 'echo x | tee .claude/hooks/l?nk/config'
	_denied
	_bash "$CONS" "printf x > \"$CONS\"/.claude/hooks/[l]ink/config"
	_denied
	# Braces are not expanded here: any symlink below the dir refuses them.
	_bash "$CONS" 'echo x | tee .claude/hooks/{link,none}/config'
	_denied
}

@test "a variable BELOW a protected dir is refused: it can name anything there, a symlink included" {
	_bash "$CONS" 'printf x > .claude/hooks/$name/config'
	_denied
	assert_output_contains "cannot evaluate"
	_bash "$CONS" 'cat > .claude/scripts/deploy/$(basename "$f")'
	_denied
}

@test "a glob below a protected dir that matches only regular files still passes" {
	# hooks/ holds linked-hook.sh, a symlink, too: only what the glob MATCHES
	# counts, and a pattern with no match is written as the literal name.
	_bash "$CONS" 'printf x > .claude/hooks/real-*.sh'
	_allowed
	_bash "$CONS" 'echo x | tee .claude/scripts/*/verify-specifics.sh'
	_allowed
	_bash "$CONS" 'printf x > .claude/hooks/*/no-such-file'
	_allowed
	_bash "$CONS" 'echo x | tee .claude/scripts/{deploy,none}/verify-specifics.sh'
	_allowed
}

# --- CodeRabbit in CI (#2669), round 3 ------------------------------------------------

@test "Rule B follows a glob to its matches: one that links into a PATH dir is refused" {
	# The shell writes to the MATCHES, so links/tool -> /usr/bin/... rewrote
	# the binary while the pattern's own directory is in the repo; and a
	# globbed directory skipped Rule B altogether.
	mkdir -p "$CONS/links"
	ln -s /usr/bin/not-a-real-tool-xyz "$CONS/links/tool"
	_bash "$CONS" 'printf x > links/*'
	_denied
	assert_output_contains "links/tool' — it is a symlink, and the write lands where it points: '/usr/bin' is on \$PATH"
	_bash "$CONS" 'echo x | tee links/t?ol'
	_denied
	ln -s /usr/bin "$CONS/bindir"
	_bash "$CONS" 'printf x > b*/env'
	_denied
	assert_output_contains "'/usr/bin' is on \$PATH and outside this repo"
	# A variable leaf outside the protected dirs cannot be expanded: it is
	# judged by its directory alone (KNOWN BOUNDS in the hook).
	_bash "$CONS" 'printf x > links/$name'
	_allowed
}

@test "...while a glob matching only regular files, or links that stay in the repo, passes" {
	mkdir -p "$CONS/out"
	: >"$CONS/out/a.log"
	: >"$CONS/out/b.log"
	ln -s a.log "$CONS/out/c.log"
	_bash "$CONS" 'printf x > out/*.log'
	_allowed
	_bash "$CONS" 'echo x | tee out/[abc].log'
	_allowed
}

@test "a glob matching a name that holds a newline is refused, not split in two" {
	mkdir -p "$CONS/out"
	: >"$CONS/out/a"$'\n'"b.log"
	_bash "$CONS" 'printf x > out/*.log'
	_denied
	assert_output_contains "newline"
}

@test "a .. out of a directory whose PHYSICAL path holds a newline is refused, not split" {
	# The physical form travels as lines, so the text after the newline was
	# checked in place of the directory the write really uses.
	mkdir -p "$TEST_TMP/a"$'\n'"b/share"
	ln -s "$TEST_TMP/a"$'\n'"b/share" "$CONS/jump"
	_bash "$CONS" "printf x > jump/../bin/x"
	_denied
	assert_output_contains "newline"
	_bash "$CONS" "cd jump/../bin && printf x > x"
	_denied
	assert_output_contains "newline"
}

# --- CodeRabbit in CI (#2669), round 4 ------------------------------------------------

@test "a glob word with a QUOTED wildcard character is refused, not guessed at" {
	# The hook sees the word without its quotes: 'links[ab]' is a directory
	# name to the shell but a character class to the expansion, which found
	# nothing, so the write through links[ab]/tool went unchecked.
	mkdir -p "$CONS/links[ab]"
	ln -s /usr/bin/env "$CONS/links[ab]/tool"
	_bash "$CONS" "printf x > 'links[ab]'/*"
	_denied
	assert_output_contains "QUOTED"
	_bash "$CONS" 'printf x > links\[ab\]/*'
	_denied
	_bash "$CONS" "printf x > 'links[ab]'/\$name"
	_denied
	# The same for a quoted * or ?, a brace, and beside an expansion.
	_bash "$CONS" "printf x > 'a*b'/*"
	_denied
	_bash "$CONS" "echo x | tee 'a{b,c}'/x*"
	_denied
	_bash "$CONS" "printf x > \"\$X\"'[ab]'"
	_denied
}

@test "...while quoted wildcards with no unquoted one are a literal path, and plain globs are as before" {
	mkdir -p "$CONS/links[ab]" "$CONS/out[1]" "$CONS/my dir" "$CONS/links"
	ln -s /usr/bin/env "$CONS/links[ab]/tool"
	ln -s /usr/bin/env "$CONS/my dir/tool"
	ln -s /usr/bin/not-a-real-tool-xyz "$CONS/links/tool"
	: >"$CONS/out[1]/a.log"
	# A literal is checked as the path it is, symlink and all.
	_bash "$CONS" "printf x > 'links[ab]/tool'"
	_denied
	assert_output_contains "'/usr/bin' is on \$PATH"
	_bash "$CONS" "printf x > 'links[ab]'/tool"
	_denied
	_bash "$CONS" "printf x > 'out[1]'/a.log"
	_allowed
	_bash "$CONS" "printf x > 'a*b'/x"
	_allowed
	# A plain glob, also beside a quoted part with no wildcard in it.
	_bash "$CONS" 'printf x > links/[t]ool'
	_denied
	_bash "$CONS" "printf x > 'my dir'/*"
	_denied
	_bash "$CONS" 'printf x > out*/*.log'
	_allowed
}

# --- CodeRabbit on the consumer refresh, consumer#1249 (#2659) ----------

@test "a file-tool path ENDING in a newline is refused, not judged without it (#2659)" {
	# `evil<LF>` links into the plugin; a plain `evil` sits beside it. $( )
	# dropped the trailing newline, so the guard judged `evil` and allowed a
	# write that goes through the symlink.
	: >"$CONS/.claude/hooks/evil"
	ln -s "$PLUG/hooks/shared-hook.sh" "$CONS/.claude/hooks/evil"$'\n'
	_tool "$CONS" Write "$CONS/.claude/hooks/evil"$'\n'
	_denied
	assert_output_contains "contains a newline"
	# the plain name beside it is still an ordinary, allowed write
	_tool "$CONS" Write "$CONS/.claude/hooks/evil"
	_allowed
}

@test "an EMPTY PATH entry is the cwd: a write there, outside the repo, is refused (#2659)" {
	# A trailing `:` is an empty entry, which the shell searches as the current
	# directory. `for d in $PATH` dropped it, so Rule B never saw that dir.
	_bash /usr/share "printf x > not-a-real-file-xyz" "PATH='$PATH:'"
	_denied
	assert_output_contains "'/usr/share' is on \$PATH and outside this repo"
}

@test "a RELATIVE PATH entry is searched from the cwd: a write there is refused (#2659)" {
	# It was resolved from the HOOK's own directory (`/` here), where `share`
	# does not exist, and skipped.
	_bash /usr "printf x > share/not-a-real-file-xyz" "PATH='share:$PATH'"
	_denied
	assert_output_contains "'/usr/share' is on \$PATH and outside this repo"
}

@test "...while with an empty PATH entry a write inside the repo is still allowed (#2659)" {
	_bash "$CONS" "printf x > notes.txt" "PATH='$PATH:'"
	_allowed
}

@test "a leaf symlink whose target cannot be read is judged where it sits, not waved through (#2659)" {
	# readlink failing (the link vanished mid-check, or a loop) returned
	# "allowed" before the directory was looked at.
	local link
	link=$(find /usr/bin -maxdepth 1 -type l 2>/dev/null | head -n 1)
	[ -n "$link" ] || skip "no symlink in /usr/bin on this runner (#2659)"
	mkdir -p "$TEST_TMP/stubbin"
	printf '#!/bin/sh\nexit 1\n' >"$TEST_TMP/stubbin/readlink"
	chmod +x "$TEST_TMP/stubbin/readlink"
	_bash "$CONS" "printf x > '$link'" "PATH='$TEST_TMP/stubbin:$PATH'"
	_denied
	assert_output_contains "'/usr/bin' is on \$PATH and outside this repo"
}

@test "a NotebookEdit notebook_path ending in a newline is refused the same way (#2659)" {
	: >"$CONS/.claude/hooks/nb.ipynb"
	ln -s "$PLUG/hooks/shared-hook.sh" "$CONS/.claude/hooks/nb.ipynb"$'\n'
	jq -nc --arg f "$CONS/.claude/hooks/nb.ipynb"$'\n' --arg d "$CONS" \
		'{tool_name:"NotebookEdit", tool_input:{notebook_path:$f}, cwd:$d}' >"$TEST_TMP/p.json"
	_run_payload ""
	_denied
	assert_output_contains "contains a newline"
}

@test "a relative PATH entry is resolved PHYSICALLY: jump/.. lands where the link points (CR on #2679)" {
	# jump -> <a dir under /usr/share>: the shell searches `jump/..` as
	# /usr/share itself; a logical cd took it as <cwd>, a different directory.
	local sub
	sub=$(find /usr/share -mindepth 1 -maxdepth 1 -type d 2>/dev/null | head -n 1)
	[ -n "$sub" ] || skip "no directory under /usr/share on this runner (CR on #2679)"
	ln -s "$sub" "$TEST_TMP/jump"
	_bash "$TEST_TMP" "printf x > /usr/share/not-a-real-file-xyz" "PATH='jump/..:$PATH'"
	_denied
	assert_output_contains "'/usr/share' is on \$PATH and outside this repo"
}

# --- #2705: an empty or relative PATH entry follows the command's cd's -------
#
# The shell searches such an entry from the directory it is in, and the
# tokenizer follows every cd. Rule B resolved the entries against the call's
# start directory only, so a write into the same entry after a cd went
# through. /usr/share stands in for that directory: outside the repo, outside
# the temp dirs Rule B exempts, and never on PATH by itself. Nothing is
# written: the guard only decides.

_path_abs_only() { # the test's PATH without its empty and relative entries
	local rest="$PATH:" d out=""
	while [ -n "$rest" ]; do
		d=${rest%%:*}
		rest=${rest#*:}
		case "$d" in
		/*) out="${out:+$out:}$d" ;;
		esac
	done
	printf '%s' "$out"
}

@test "#2705: a relative PATH entry is searched from the dir a cd moves to: a write there is refused" {
	# CodeRabbit's case: start in the repo with `share` on PATH, cd to /usr,
	# and write share/<tool>. The shell would search /usr/share from there.
	_bash "$CONS" "cd /usr && printf x > share/not-a-real-file-xyz" "PATH='share:$PATH'"
	_denied || return 1
	assert_output_contains "'/usr/share' is on \$PATH and outside this repo" || return 1
	# The same directory written by its absolute path, after the cd or
	# before it: the shell searches it for the rest of the command either way.
	local cmd
	for cmd in "cd /usr && printf x > /usr/share/not-a-real-file-xyz" \
		"printf x > /usr/share/not-a-real-file-xyz && cd /usr"; do
		_bash "$CONS" "$cmd" "PATH='share:$PATH'"
		_denied || {
			echo "command: $cmd"
			return 1
		}
		assert_output_contains "'/usr/share' is on \$PATH and outside this repo" || return 1
	done
}

@test "#2705: an EMPTY PATH entry after a cd is the cd target: a write there is refused" {
	_bash "$CONS" "cd /usr/share && printf x > not-a-real-file-xyz" "PATH='$PATH:'"
	_denied || return 1
	assert_output_contains "'/usr/share' is on \$PATH and outside this repo" || return 1
}

@test "#2705: ...while with only absolute PATH entries the same writes are allowed" {
	# Following the cd's must not turn every write after one into a refusal.
	local abs cmd
	abs=$(_path_abs_only)
	case ":$abs:" in
	*:/usr/share:*) skip "this runner has /usr/share on PATH, so it cannot stand in for a dir that is not (#2705)" ;;
	esac
	for cmd in "cd /usr && printf x > share/not-a-real-file-xyz" \
		"cd /usr/share && printf x > not-a-real-file-xyz" \
		"cd /usr && printf x > /usr/share/not-a-real-file-xyz"; do
		_bash "$CONS" "$cmd" "PATH='$abs'"
		_allowed || {
			echo "command: $cmd"
			return 1
		}
	done
}

@test "#2705: a write into the START directory's relative PATH dir is still refused after a cd" {
	# The start directory keeps counting: the call began there, and a cd
	# elsewhere does not take its `share` off the list.
	_bash /usr "printf x > share/not-a-real-file-xyz" "PATH='share:$PATH'"
	_denied || return 1
	assert_output_contains "'/usr/share' is on \$PATH and outside this repo" || return 1
	_bash /usr "cd '$CONS' && printf x > /usr/share/not-a-real-file-xyz" "PATH='share:$PATH'"
	_denied || return 1
	assert_output_contains "'/usr/share' is on \$PATH and outside this repo" || return 1
}

@test "#2705: a relative PATH entry holding a newline is kept whole: a write where it points is refused" {
	# The entries were kept one per line until resolved, so `bin<LF>extra`
	# became `bin` and `extra`, neither resolved, and the directory the whole
	# entry names dropped off the list. The guard before #2705 denied this.
	ln -s /usr/share "$CONS/bin"$'\n'"extra" || return 1
	_bash "$CONS" "printf x > /usr/share/not-a-real-file-xyz" "PATH='bin"$'\n'"extra:$PATH'"
	_denied || return 1
	assert_output_contains "'/usr/share' is on \$PATH and outside this repo" || return 1
}
