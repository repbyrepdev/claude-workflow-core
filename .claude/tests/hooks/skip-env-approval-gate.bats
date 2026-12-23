#!/usr/bin/env bats
# covers: hooks/skip-env-approval-gate.sh
#
# v0.30.0 (#180): regression locks for the v0.28.0 (#178) per-call skip-approval
# gate. These pin the CR fixes baked into #178 (quote-aware detection, full-CMD
# hash, jq fail-closed, recursion guard) so a future refactor can't silently
# re-open the fail-open holes. Covers the highest-priority gaps T1/T2/T3/T5/T16.
#
# The hook is a PreToolUse Bash gate: it reads a JSON payload on stdin, extracts
# .tool_input.command, and refuses (rc 2) when any command segment in it
# (#2685) sets a `*_SKIP=` / `*_BYPASS=` / HOOK_ACK_CLEAR= env var lacking a
# per-call approval file. REPO_ROOT is resolved from cwd via git.

setup() {
	HOOK="${BATS_TEST_DIRNAME}/../../../hooks/skip-env-approval-gate.sh"
	[ -f "$HOOK" ]
	command -v jq >/dev/null
	TEST_TMP=$(mktemp -d -t skip-gate.XXXXXX) || {
		echo "FATAL: mktemp failed" >&2
		return 1
	}
	(
		set -e
		cd "$TEST_TMP"
		git init -q
		git config user.email t@t.t
		git config user.name t
	) || {
		echo "FATAL: TEST_TMP fixture init failed" >&2
		return 1
	}
	# The recursion guard is operator-set ONLY; make sure it isn't leaking in
	# from the parent process (T3) and silently disabling the gate.
	unset SKIP_APPROVAL_GATE_RECURSED
}

teardown() {
	# shellcheck disable=SC2164
	cd /tmp 2>/dev/null || true
	if [ -n "${TEST_TMP:-}" ] && [ -d "$TEST_TMP" ] && [[ $TEST_TMP == */skip-gate.* ]]; then
		rm -rf "$TEST_TMP"
	fi
}

# Feed a PreToolUse payload (JSON via stdin) to the hook with cwd = the tmp repo
# so its `git rev-parse` resolves REPO_ROOT there. The command is written to a
# file (not interpolated) to avoid quoting hazards.
_run_hook() {
	jq -nc --arg c "$1" '{tool_input:{command:$c}}' >"$TEST_TMP/payload.json"
	run bash -c "cd '$TEST_TMP' && bash '$HOOK' < '$TEST_TMP/payload.json'"
}

@test "quoted-whitespace env prefix does not break skip detection — refused (T1)" {
	# CR fix #7: a preceding `FOO='bar baz'` must NOT word-split and hide the
	# trailing skip var. The quote-aware regex still detects MEMORY_DRIFT_GATE_SKIP.
	_run_hook "FOO='bar baz' MEMORY_DRIFT_GATE_SKIP=1 echo hi"
	[ "$status" -eq 2 ]
	[[ $output == *"MEMORY_DRIFT_GATE_SKIP"* ]]
}

@test "TEST_GATE_WEAKEN_OK needs the owner's approval, like any skip (#2692)" {
	# It lets bats-gate accept weakened assertions, so it switches a check off
	# although its name ends in _OK.
	_run_hook "TEST_GATE_WEAKEN_OK=1 TEST_GATE_WEAKEN_REASON=x git commit -m y"
	[ "$status" -eq 2 ]
	[[ $output == *"skip_var:    TEST_GATE_WEAKEN_OK"* ]] || return 1
	# Only mentioned in quoted text, it stays ungated, as the others do.
	_run_hook "echo 'TEST_GATE_WEAKEN_OK=1 is the override'"
	[ "$status" -eq 0 ]
}

@test "SKIP_APPROVAL_GATE_RECURSED=1 lets a skip command through (T3 recursion guard)" {
	jq -nc --arg c "LINT_GATE_SKIP=1 echo hi" '{tool_input:{command:$c}}' >"$TEST_TMP/payload.json"
	run bash -c "cd '$TEST_TMP' && SKIP_APPROVAL_GATE_RECURSED=1 bash '$HOOK' < '$TEST_TMP/payload.json'"
	[ "$status" -eq 0 ]
	# rc 0 must come from the recursion guard, not a fail-open in the deny path.
	[[ $output != *"BLOCKED by skip-env-approval-gate"* ]]
}

@test "approval is per-exact-command — same >50-char prefix does NOT collide (T2)" {
	# CR fix #4: hash the FULL command, not a 50-char preview, so two commands
	# sharing a >50-char prefix get DISTINCT approval files. This test must
	# exercise the COLLISION directly: grant A, then fire B *while A's grant is
	# still present* — under the OLD 50-char-preview hash B would ride A's file
	# (rc 0); with the full-CMD hash B has a distinct hash so it stays refused
	# (rc 2). (Consuming A before firing B would make B fail on the empty dir
	# regardless of the hash — a false-green; silent-failure-hunter #180 r1.)
	local pfx="LINT_GATE_SKIP=1 echo aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
	# A refused; grab its approval-file path from the labeled deny line (anchored
	# on the label, not a no-space glob, so a space in $TMPDIR can't truncate it).
	_run_hook "$pfx ONE"
	[ "$status" -eq 2 ]
	local fileA
	fileA=$(printf '%s\n' "$output" | sed -nE 's/^[[:space:]]*approval-state path:[[:space:]]*//p' | head -1)
	[ -n "$fileA" ]
	# Grant A — but do NOT consume it yet.
	touch "$fileA"
	# B shares the >50-char prefix, differs in the tail → distinct full-CMD hash
	# → A's still-present grant must NOT let B through.
	_run_hook "$pfx TWO"
	[ "$status" -eq 2 ]
	local fileB
	fileB=$(printf '%s\n' "$output" | sed -nE 's/^[[:space:]]*approval-state path:[[:space:]]*//p' | head -1)
	# Pin hash-distinctness directly: A and B map to different approval files.
	[ -n "$fileB" ]
	[ "$(basename "$fileA")" != "$(basename "$fileB")" ]
	# A's grant is still present + is consumed-on-use (proves the grant was real).
	_run_hook "$pfx ONE"
	[ "$status" -eq 0 ]
}

@test "jq missing → fail-closed (refuse skip), not fail-open (T5)" {
	# CR fix #2: when jq can't be found the gate cannot read the payload, so it
	# must REFUSE (rc 2), never let the skip through. Build a PATH with the
	# hook's other tools symlinked but jq deliberately absent.
	local nojq="$TEST_TMP/nojq" t src
	mkdir -p "$nojq"
	for t in bash git sha256sum shasum mktemp cat mv rm mkdir date head awk sed grep dirname; do
		src=$(command -v "$t" 2>/dev/null) && ln -sf "$src" "$nojq/$t"
	done
	jq -nc --arg c "LINT_GATE_SKIP=1 echo hi" '{tool_input:{command:$c}}' >"$TEST_TMP/payload.json"
	run env -i PATH="$nojq" HOME="$HOME" bash -c "cd '$TEST_TMP' && bash '$HOOK' < '$TEST_TMP/payload.json'"
	[ "$status" -eq 2 ]
	[[ $output == *"jq missing"* ]] || return 1
	# Confirm it refused via the jq-missing branch, NOT the normal no-approval
	# deny — so rc 2 alone (shared by both) can't false-pass this test.
	[[ $output != *"BLOCKED by skip-env-approval-gate"* ]]
}

@test "a skip var only mentioned in quoted text is not gated; beside text that runs as code it is (T16)" {
	# security-review (#178 r1): a mention inside a quoted string is not an
	# assignment, so it stays ungated.
	_run_hook 'echo "this line merely mentions LINT_GATE_SKIP=1 in prose"'
	[ "$status" -eq 0 ]
	# #2686: where the command can run quoted text as code, $( ) here, the gate
	# can't tell a mention from a skip (T45), so it refuses: one approval.
	_run_hook 'echo "$(date): LINT_GATE_SKIP=1 is just text here"'
	[ "$status" -eq 2 ]
	[[ $output == *"skip_var:"*"LINT_GATE_SKIP"* ]] || return 1
}

@test "leading-whitespace skip prefix is detected — refused (T17, #224)" {
	# v0.31 #224: the old `^`-anchored SKIP_RE missed a leading-whitespace prefix
	# (indented copy-paste). Whitespace before the first token is now allowed so
	# it can't slip past the approval popup. (Since #2685 every line is checked,
	# so a heredoc line that starts with a skip assignment is refused too.)
	_run_hook "  LINT_GATE_SKIP=1 echo hi"
	[ "$status" -eq 2 ]
	[[ $output == *"LINT_GATE_SKIP"* ]]
}

@test "export-prefixed skip is detected — refused (T18, #224)" {
	# v0.31 #224: `export LINT_GATE_SKIP=1; cmd` set the skip var for the gated
	# tool within the same Bash call while sailing past the popup.
	# `(export[[:space:]]+)?` now catches it; the skip var is BASH_REMATCH[4].
	_run_hook "export LINT_GATE_SKIP=1; echo hi"
	[ "$status" -eq 2 ]
	[[ $output == *"LINT_GATE_SKIP"* ]]
}

@test "export + benign env prefix before the skip is detected — refused (T19, #224 r2)" {
	# pr-test-analyzer r1: locks the BASH_REMATCH[4] capture on the combined
	# export + leading-assignment path (G1 export, G2 consumes FOO=1, G4 = skip).
	_run_hook "export FOO=1 LINT_GATE_SKIP=1 echo hi"
	[ "$status" -eq 2 ]
	[[ $output == *"LINT_GATE_SKIP"* ]]
}

@test "lowercase benign prefix before the skip is detected — refused (T20, #224 r2)" {
	# silent-failure-hunter r1: the old [A-Z_] leading-assignment class made a
	# lowercase benign prefix fail the WHOLE match → SKIP_VAR="" → silent exit-0
	# let-through. [A-Za-z_] closes that fail-open. This is the load-bearing case.
	_run_hook "foo=bar LINT_GATE_SKIP=1 echo hi"
	[ "$status" -eq 2 ]
	[[ $output == *"LINT_GATE_SKIP"* ]]
}

@test "indented BENIGN command (no skip var) is NOT gated (T21, #224 r2 negative)" {
	# pr-test-analyzer r1: prove the new `^[[:space:]]*` anchor did not over-broaden
	# — a leading-whitespace command with no top-level skip assignment stays allowed.
	_run_hook "  echo LINT_GATE_SKIP is only mentioned"
	[ "$status" -eq 0 ]
}

@test "EMPTY benign assignment before the skip is detected — refused (T22, #224 CR r2)" {
	# CR-CLI critical: the leading-assignment unquoted value was `+` (one-or-more),
	# so `FOO= LINT_GATE_SKIP=1 cmd` (empty value) failed the WHOLE match →
	# SKIP_VAR="" → silent let-through. `*` (zero-or-more) closes it.
	_run_hook "FOO= LINT_GATE_SKIP=1 echo hi"
	[ "$status" -eq 2 ]
	[[ $output == *"LINT_GATE_SKIP"* ]]
}

@test "skip on a later line, after a cd line, is detected — refused and audited (T23, #2685)" {
	# #2685, the live miss: `cd <dir> || exit 1` on the first line and the skip
	# on the second. The old `^`-anchored =~ saw only the payload's start.
	_run_hook "cd /tmp || exit 1
PIPELINE_GATE_SKIP=1 git status"
	[ "$status" -eq 2 ]
	[[ $output == *"PIPELINE_GATE_SKIP"* ]] || return 1
	# The refusal is audited, not only printed.
	grep -q '"event":"refused","skip_var":"PIPELINE_GATE_SKIP"' "$TEST_TMP/.claude/logs/skip-approvals.jsonl"
}

# T24-T26: every command in the list must be refused (rc 2) and name
# LINT_GATE_SKIP; the first one that isn't fails the test, by name.
@test "skip after a separator (&&, ;, ||, |) is detected — refused (T24, #2685)" {
	local c
	for c in "cd /tmp && LINT_GATE_SKIP=1 echo hi" "true; LINT_GATE_SKIP=1 echo hi" \
		"false || LINT_GATE_SKIP=1 echo hi" "echo x | LINT_GATE_SKIP=1 cat"; do
		_run_hook "$c"
		if [ "$status" -ne 2 ]; then
			echo "not refused (rc $status): $c"
			return 1
		fi
		[[ $output == *"LINT_GATE_SKIP"* ]] || return 1
	done
}

@test "skip inside a group or behind a wrapper is detected — refused (T25, #2685)" {
	local c
	for c in "( LINT_GATE_SKIP=1 echo hi )" "{ LINT_GATE_SKIP=1 echo hi; }" \
		"env LINT_GATE_SKIP=1 echo hi" "sudo -E LINT_GATE_SKIP=1 echo hi" \
		"{ export LINT_GATE_SKIP=1; echo hi; }"; do
		_run_hook "$c"
		if [ "$status" -ne 2 ]; then
			echo "not refused (rc $status): $c"
			return 1
		fi
		[[ $output == *"LINT_GATE_SKIP"* ]] || return 1
	done
}

@test "skip after a shell keyword is detected — refused (T26, #2685)" {
	local c
	for c in "if true; then LINT_GATE_SKIP=1 echo hi; fi" \
		"while false; do LINT_GATE_SKIP=1 echo hi; done" "! LINT_GATE_SKIP=1 echo hi"; do
		_run_hook "$c"
		if [ "$status" -ne 2 ]; then
			echo "not refused (rc $status): $c"
			return 1
		fi
		[[ $output == *"LINT_GATE_SKIP"* ]] || return 1
	done
}

@test "an approval lets the exact multi-line command through once (T27, #2685)" {
	local cmd="cd /tmp || exit 1
PIPELINE_GATE_SKIP=1 git status" file
	_run_hook "$cmd"
	[ "$status" -eq 2 ]
	file=$(printf '%s\n' "$output" | sed -nE 's/^[[:space:]]*approval-state path:[[:space:]]*//p' | head -1)
	[ -n "$file" ]
	touch "$file"
	_run_hook "$cmd"
	[ "$status" -eq 0 ]
	[ ! -e "$file" ]
	# Consumed on use: the same command is refused again.
	_run_hook "$cmd"
	[ "$status" -eq 2 ]
}

@test "a comment or a quoted mention on another line stays ungated (T28, #2685 negative)" {
	_run_hook "echo hi
# PIPELINE_GATE_SKIP=1 is only named in this comment"
	[ "$status" -eq 0 ]
	[ -z "$output" ]
	_run_hook "grep -n 'LINT_GATE_SKIP=1' notes.txt; echo done"
	[ "$status" -eq 0 ]
	[ -z "$output" ]
}

@test "a skip after a quoted value that spans lines is detected — refused (T30, #2686)" {
	_run_hook 'FOO="a
b" LINT_GATE_SKIP=1 echo hi'
	[ "$status" -eq 2 ]
	[[ $output == *"skip_var:"*"LINT_GATE_SKIP"* ]] || return 1
	_run_hook "cd /tmp; BAR='x
y' PIPELINE_GATE_SKIP=1 git push"
	[ "$status" -eq 2 ]
	[[ $output == *"skip_var:"*"PIPELINE_GATE_SKIP"* ]] || return 1
}

@test "a quoted mention that spans lines stays ungated (T31, #2686 negative)" {
	_run_hook 'echo "first line
second line names LINT_GATE_SKIP=1 only as text"'
	[ "$status" -eq 0 ]
	[ -z "$output" ]
}

@test "an apostrophe in a heredoc body cannot hide a later skip line (T32, #2686)" {
	_run_hook "cat <<EOF
it's only text
EOF
PIPELINE_GATE_SKIP=1 git push"
	[ "$status" -eq 2 ]
	[[ $output == *"skip_var:"*"PIPELINE_GATE_SKIP"* ]] || return 1
}

@test "an apostrophe in a comment cannot hide a skip after a quoted value that spans lines (T33, #2686)" {
	_run_hook "# don't
FOO=\"a
b\" LINT_GATE_SKIP=1 echo hi"
	[ "$status" -eq 2 ]
	[[ $output == *"skip_var:"*"LINT_GATE_SKIP"* ]] || return 1
	_run_hook "echo hi # it's a comment
BAR='x
y' PIPELINE_GATE_SKIP=1 git push"
	[ "$status" -eq 2 ]
	[[ $output == *"skip_var:"*"PIPELINE_GATE_SKIP"* ]] || return 1
}

@test "a command larger than the pipe buffer (100 KB) is refused for approval, not as a failed scan, and runs once approved (T34, #2686)" {
	local cmd file
	# 100 KB: past any pipe buffer (64 KiB), under Linux's 128 KiB limit for
	# one argument (jq --arg below).
	cmd="LINT_GATE_SKIP=1 echo $(head -c 100000 /dev/zero | tr '\0' 'x')"
	_run_hook "$cmd"
	[ "$status" -eq 2 ]
	[[ $output != *"skip detection failed"* ]] || return 1
	[[ $output == *"skip_var:"*"LINT_GATE_SKIP"* ]] || return 1
	file=$(printf '%s\n' "$output" | sed -nE 's/^[[:space:]]*approval-state path:[[:space:]]*//p' | head -1)
	[ -n "$file" ]
	touch "$file"
	_run_hook "$cmd"
	[ "$status" -eq 0 ]
	[ ! -e "$file" ]
}

@test "an unexpected failure inside the gate refuses with exit 2, never another code (T36, #2686)" {
	# Claude Code runs a command whose hook failed with any code but 2. A gate
	# that dies mid-check must refuse: here sha256sum and shasum both fail.
	mkdir -p "$TEST_TMP/failbin"
	printf '#!/bin/bash\nexit 3\n' >"$TEST_TMP/failbin/sha256sum"
	printf '#!/bin/bash\nexit 3\n' >"$TEST_TMP/failbin/shasum"
	chmod +x "$TEST_TMP/failbin/sha256sum" "$TEST_TMP/failbin/shasum"
	jq -nc --arg c 'PIPELINE_GATE_SKIP=1 git status' '{tool_input:{command:$c}}' >"$TEST_TMP/payload.json"
	run bash -c "cd '$TEST_TMP' && PATH='$TEST_TMP/failbin':\"\$PATH\" bash '$HOOK' < '$TEST_TMP/payload.json'"
	[ "$status" -eq 2 ] || {
		echo "status $status; output: $output"
		return 1
	}
	# The refusal came from the failure itself, not from the normal denial.
	[[ $output != *"BLOCKED by skip-env-approval-gate"* ]] || return 1
	[[ $output != *"approval-state path"* ]] || return 1
}

@test "a # after an escaped delimiter is not a comment, so the quote it hides still joins lines (T37, #2686)" {
	# bash reads "a\ #" as one word, so the double quote after it opens a
	# string; the skip after FOO's multi-line value two lines down is real.
	_run_hook 'echo a\ #"
x" ; FOO="b
c" LINT_GATE_SKIP=1 echo hi'
	[ "$status" -eq 2 ]
	[[ $output == *"skip_var:"*"LINT_GATE_SKIP"* ]] || return 1
}

@test "a line of a quoted string that starts with a skip assignment is refused, by design (T35, #2686)" {
	# The accepted over-refusal (see the hook's Bounds): telling this line from
	# a command needs quote tracking, which a heredoc apostrophe defeats (T32).
	_run_hook 'echo "first line
LINT_GATE_SKIP=1 starts this line, inside the quotes"'
	[ "$status" -eq 2 ]
	[[ $output == *"skip_var:"*"LINT_GATE_SKIP"* ]] || return 1
}

@test "a # that starts a continued line after a mid-word backslash is not a comment (T38, #2686)" {
	# bash drops backslash-newline, so line 2 continues the word "a": its #
	# is mid-word, its quote opens a string, and line 4 runs a real skip.
	_run_hook 'echo a\
#"
x"; FOO="b
c" LINT_GATE_SKIP=1 echo hi'
	[ "$status" -eq 2 ]
	[[ $output == *"skip_var:"*"LINT_GATE_SKIP"* ]] || return 1
}

@test "a backslash-newline inside an assignment joins the lines, so the skip after it is seen (T39, #2686)" {
	# bash reads this as FOO=ab LINT_GATE_SKIP=1 echo hi.
	_run_hook 'echo x; FOO=a\
b LINT_GATE_SKIP=1 echo hi'
	[ "$status" -eq 2 ]
	[[ $output == *"skip_var:"*"LINT_GATE_SKIP"* ]] || return 1
}

@test "a comment after a continued line that ended in a space stays a comment (T40, #2686)" {
	# bash reads lines 1-2 as "echo a # don't": a comment, so its apostrophe
	# opens nothing, and the skip after FOO's two-line value is real.
	_run_hook "echo a \\
# don't
FOO=\"a
b\" LINT_GATE_SKIP=1 echo hi"
	[ "$status" -eq 2 ]
	[[ $output == *"skip_var:"*"LINT_GATE_SKIP"* ]] || return 1
}

@test "a skip after a case pattern's ) is detected — refused (T41, #2686 backup review)" {
	_run_hook 'case 1 in 1) LINT_GATE_SKIP=1 git push --force ;; esac'
	[ "$status" -eq 2 ]
	[[ $output == *"skip_var:"*"LINT_GATE_SKIP"* ]] || return 1
}

@test "a skip behind a command the start grammar doesn't list is refused (T42, #2686)" {
	# xargs runs env, which runs git push with the skip set.
	_run_hook 'echo x | xargs env LINT_GATE_SKIP=1 git push'
	[ "$status" -eq 2 ]
	[[ $output == *"skip_var:"*"LINT_GATE_SKIP"* ]] || return 1
}

@test "after heredocs, a skip that follows a two-line value is refused (T43, #2686)" {
	# Two apostrophes in heredoc bodies balance, but the reader would track the
	# text between them as quoted; heredocs make the command fall back.
	_run_hook "cat <<EOF
don't
EOF
FOO=\"a
b\" LINT_GATE_SKIP=1 echo hi
cat <<EOF
won't
EOF"
	[ "$status" -eq 2 ]
	[[ $output == *"skip_var:"*"LINT_GATE_SKIP"* ]] || return 1
}

@test "after a \$'...' string, a skip that follows a two-line value is refused (T44, #2686)" {
	_run_hook "echo \$'it\\'s'
FOO=\"a
b\" LINT_GATE_SKIP=1 echo hi"
	[ "$status" -eq 2 ]
	[[ $output == *"skip_var:"*"LINT_GATE_SKIP"* ]] || return 1
}

@test 'a skip inside $( ) within quotes is refused (T45, #2686)' {
	_run_hook 'echo "$(LINT_GATE_SKIP=1 git push)"'
	[ "$status" -eq 2 ]
	[[ $output == *"skip_var:"*"LINT_GATE_SKIP"* ]] || return 1
}

@test "a skip in a string run by bash -c or eval is refused (T46, #2686)" {
	_run_hook "bash -c 'LINT_GATE_SKIP=1 git push'"
	[ "$status" -eq 2 ]
	[[ $output == *"skip_var:"*"LINT_GATE_SKIP"* ]] || return 1
	_run_hook "eval 'LINT_GATE_SKIP=1 git push'"
	[ "$status" -eq 2 ]
	[[ $output == *"skip_var:"*"LINT_GATE_SKIP"* ]] || return 1
}

# _skip_var_is NAME OUTPUT: the refusal in OUTPUT names exactly NAME.
_skip_var_is() {
	printf '%s\n' "$2" | grep -qE "^[[:space:]]*skip_var:[[:space:]]+$1\$"
}

@test "a skip in a shell string run with a clustered or attached -c is refused (T47, #2690)" {
	_run_hook "bash -lc 'LINT_GATE_SKIP=1 git push'"
	[ "$status" -eq 2 ]
	_skip_var_is LINT_GATE_SKIP "$output" || return 1
	_run_hook 'bash -ec "LINT_GATE_SKIP=1 git push"'
	[ "$status" -eq 2 ]
	_skip_var_is LINT_GATE_SKIP "$output" || return 1
	_run_hook "sh -c'LINT_GATE_SKIP=1 git push'"
	[ "$status" -eq 2 ]
	_skip_var_is LINT_GATE_SKIP "$output" || return 1
}

@test "a quoted assignment handed to env, export or declare is refused (T48, #2690)" {
	_run_hook "env 'LINT_GATE_SKIP=1' git push"
	[ "$status" -eq 2 ]
	_skip_var_is LINT_GATE_SKIP "$output" || return 1
	_run_hook 'export "PIPELINE_GATE_SKIP=1"; git push'
	[ "$status" -eq 2 ]
	_skip_var_is PIPELINE_GATE_SKIP "$output" || return 1
	_run_hook "declare -x 'LINT_GATE_SKIP=1'"
	[ "$status" -eq 2 ]
	_skip_var_is LINT_GATE_SKIP "$output" || return 1
}

@test "a skip right after quoted text is named exactly, with no blanking glued on (T49, #2690)" {
	# The skeleton blanks quoted text; with a word character as the blank, the
	# name came out as ___LINT_GATE_SKIP.
	_run_hook '"x"LINT_GATE_SKIP=1 git push'
	[ "$status" -eq 2 ]
	_skip_var_is LINT_GATE_SKIP "$output" || {
		echo "output: $output"
		return 1
	}
}

@test "it is there for every Bash call, and refuses the call when it fails (#2720)" {
	[ "$(. "$BATS_TEST_DIRNAME/../../../_lib/event-frontmatter.sh" && event_frontmatter_parse "$HOOK" | sed -n '1,2p;6p')" = "PreToolUse
Bash
block" ]
}

@test "without _lib/cmd-anchor.sh the gate fails closed — even a quoted mention is refused (T29, #2685)" {
	# A copy of the hook with no _lib beside it: detection falls back to "a skip
	# assignment anywhere", which over-refuses but never lets a skip through.
	mkdir -p "$TEST_TMP/bare/hooks"
	cp "$HOOK" "$TEST_TMP/bare/hooks/"
	jq -nc --arg c 'echo "mentions LINT_GATE_SKIP=1 in prose"' '{tool_input:{command:$c}}' >"$TEST_TMP/payload.json"
	run bash -c "cd '$TEST_TMP' && bash '$TEST_TMP/bare/hooks/skip-env-approval-gate.sh' < '$TEST_TMP/payload.json'"
	[ "$status" -eq 2 ]
	[[ $output == *"treating a skip assignment anywhere as a skip"* ]] || return 1
	[[ $output == *"LINT_GATE_SKIP"* ]]
}
