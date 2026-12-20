#!/usr/bin/env bats
# audits: hooks/*.sh _lib/*.sh
#
# (#2697) Three PostToolUse hooks never ran a line of their work. Each gated on
# `.tool_response.exitCode`, a field Claude Code's Bash payload does not carry,
# and one printed a top-level `additionalContext`, which Claude Code drops. Their
# own suites hand-built payloads WITH an exit code, so every suite was green.
#
# This suite keeps that from coming back, in two halves:
#   contract  every hook that declares `# event: PostToolUse` is run on the
#             payload Claude Code really sends for Bash. Each must exit 0 and
#             print nothing, or one JSON object whose context, if it has any,
#             sits under hookSpecificOutput.additionalContext with
#             hookEventName "PostToolUse".
#   lint      no hook (or _lib file a hook sources) reads tool_response's
#             exit code, and none prints a top-level additionalContext.
#
# `audits:`, not `covers:`: this sweeps every hook against one contract and
# exercises none of their behaviour, so it routes on any hook change and earns
# no coverage credit (AGENTS.md, "audits: header").

bats_require_minimum_version 1.5.0
load ../assert

setup() {
	PLUGIN=$(cd "${BATS_TEST_DIRNAME}/../../.." && pwd -P)
	TEST_TMP=$(mktemp -d -t ptu-contract.XXXXXX) || return 1
	TEST_TMP=$(cd "$TEST_TMP" && pwd -P) || return 1
	REPO="$TEST_TMP/repo"
	mkdir -p "$REPO/.claude/.session-state" "$REPO/.claude/logs" "$TEST_TMP/home/.claude" "$TEST_TMP/shim" || return 1
	(
		set -e
		git -C "$REPO" init -q -b main
		git -C "$REPO" config user.email t@t
		git -C "$REPO" config user.name t
		printf 'x\n' >"$REPO/f.txt"
		git -C "$REPO" add -A
		git -C "$REPO" commit -qm init
		git -C "$REPO" checkout -qb fix/v0.0.1/1-test
		printf 'y\n' >>"$REPO/f.txt"
		git -C "$REPO" commit -qam "fix(v0.0.1): y (#1)"
	) || return 1
	# gh and every reviewer CLI a hook might start: fail, never touch the network.
	local b
	for b in gh copilot gemini codex coderabbit claude; do
		printf '#!/bin/bash\nexit 1\n' >"$TEST_TMP/shim/$b"
		chmod +x "$TEST_TMP/shim/$b"
	done
}

teardown() {
	case "${TEST_TMP:-}" in
	*/ptu-contract.*) rm -rf "$TEST_TMP" ;;
	esac
}

# The payload Claude Code sends a PostToolUse hook for a Bash call that ran:
# tool_response holds stdout, stderr, interrupted, isImage and
# noOutputExpected — and no exit code, since a failed call is a
# PostToolUseFailure event instead. $1 = command, $2 = its stdout.
_real_bash_payload() {
	jq -nc --arg c "$1" --arg o "${2:-}" --arg cwd "$REPO" '{
		session_id: "sess-contract", transcript_path: "/nonexistent", cwd: $cwd,
		permission_mode: "default", hook_event_name: "PostToolUse", tool_name: "Bash",
		tool_input: {command: $c, description: "contract probe"},
		tool_response: {stdout: $o, stderr: "", interrupted: false, isImage: false, noOutputExpected: false},
		tool_use_id: "toolu_contract"}'
}

# Every hook declaring `# event: PostToolUse` in its frontmatter window.
_posttooluse_hooks() {
	local f
	for f in "$PLUGIN"/hooks/*.sh; do
		case "${f##*/}" in _* | install-*) continue ;; esac
		head -n 30 "$f" | grep -qE '^# event:[[:space:]]*PostToolUse([[:space:]]|$)' && printf '%s\n' "$f"
	done
	return 0
}

# Run hook $1 on payload $2 as Claude Code does: from the session's directory,
# payload on stdin, nothing inherited from the session running this suite.
_run_hook() {
	run --separate-stderr env -i HOME="$TEST_TMP/home" PATH="$TEST_TMP/shim:$PATH" \
		TMPDIR="${TMPDIR:-/tmp}" CLAUDE_PROJECT_DIR="$REPO" SHIP_CYCLE_POST_COMMIT_SKIP=1 \
		bash -c 'cd "$1" && bash "$2" <<<"$3"' _ "$REPO" "$1" "$2"
}

# The contract, for the run just made of hook $1 on command $2.
_meets_contract() {
	[ "$status" -eq 0 ] || {
		echo "${1##*/} on '$2' exited $status. stderr: ${stderr:-}"
		return 1
	}
	[ -n "$output" ] || return 0
	printf '%s' "$output" | jq -e 'type == "object"' >/dev/null 2>&1 || {
		echo "${1##*/} on '$2' printed something that is not one JSON object: $output"
		return 1
	}
	printf '%s' "$output" | jq -e 'has("additionalContext") | not' >/dev/null || {
		echo "${1##*/} on '$2' printed a TOP-LEVEL additionalContext, which Claude Code drops: $output"
		return 1
	}
	printf '%s' "$output" | jq -e '(.hookSpecificOutput // null) as $h
		| $h == null or (($h.hookEventName == "PostToolUse")
			and (($h.additionalContext // "") | type == "string"))' >/dev/null || {
		echo "${1##*/} on '$2': hookSpecificOutput must name PostToolUse and carry its context as a string: $output"
		return 1
	}
}

@test "every PostToolUse hook meets the contract on real Bash payloads (#2697)" {
	local hooks h cmd n=0
	hooks=$(_posttooluse_hooks)
	[ -n "$hooks" ] || return 1
	while IFS= read -r h; do
		n=$((n + 1))
		for cmd in "git status" "git commit -m 'fix(v0.0.1): y (#1)'" "git push -u origin HEAD" \
			"gh pr create --title t --body b" "gh pr merge 5 --squash"; do
			case "$cmd" in
			"gh pr create"*) _run_hook "$h" "$(_real_bash_payload "$cmd" 'https://github.com/o/r/pull/5')" ;;
			*) _run_hook "$h" "$(_real_bash_payload "$cmd" '')" ;;
			esac
			_meets_contract "$h" "$cmd" || return 1
		done
	done <<<"$hooks"
	# The sweep found the hooks it is meant to police.
	[ "$n" -ge 5 ]
}

@test "the contract itself rejects what the deleted hooks printed (#2697)" {
	# A contract that cannot fail proves nothing. Feed it the deleted advisor's
	# exact output shape, and the deleted prune hook's plain-text line, and
	# require both refused, each for its own reason.
	local msg rc
	status=0
	output=$(jq -nc '{additionalContext: "advice"}')
	rc=0
	msg=$(_meets_contract "hook.sh" "git push") || rc=$?
	[ "$rc" -ne 0 ] || return 1
	case "$msg" in *"TOP-LEVEL additionalContext"*) ;; *)
		echo "refused for the wrong reason: $msg"
		return 1
		;;
	esac
	output="Pruned 1 stale remote-tracking ref(s) after PR action"
	rc=0
	msg=$(_meets_contract "hook.sh" "gh pr merge 5") || rc=$?
	[ "$rc" -ne 0 ] || return 1
	case "$msg" in *"not one JSON object"*) ;; *)
		echo "refused for the wrong reason: $msg"
		return 1
		;;
	esac
	# ...and accepts the shape Claude Code reads.
	output=$(jq -nc '{hookSpecificOutput: {hookEventName: "PostToolUse", additionalContext: "advice"}}')
	_meets_contract "hook.sh" "git push"
}

# --- lint ------------------------------------------------------------------------

# Matches in hooks/*.sh and _lib/*.sh, comment lines excepted, of ERE $1.
_code_matches() {
	grep -nE "$1" "$PLUGIN"/hooks/*.sh "$PLUGIN"/_lib/*.sh 2>/dev/null |
		grep -vE '^[^:]+:[0-9]+:[[:space:]]*#' || true
}

@test "no hook prints a top-level additionalContext (#2697)" {
	# The JSON key at the TOP of a printed object: `{additionalContext:` from jq
	# or `{"additionalContext":` from a literal. Under hookSpecificOutput the key
	# follows `hookEventName`, so it never directly follows the opening brace.
	local found
	found=$(_code_matches '\{[[:space:]]*"?additionalContext"?[[:space:]]*:')
	[ -z "$found" ] || {
		echo "top-level additionalContext (Claude Code reads only hookSpecificOutput.additionalContext):"
		printf '%s\n' "$found"
		return 1
	}
}

# Hooks that still read tool_response's exit code, each waiting on the owner's
# fix-or-delete call (#2697 out of scope: "file them separately"). On the real
# payload each one sees no exit code and stands down, as the three deleted
# hooks did. The list may only shrink: the test below fails once an entry no
# longer reads one, so a fix takes its entry out with it.
EXIT_CODE_PENDING="hooks/phase1-post-commit-resume.sh
hooks/post-tool-failure.sh
hooks/pr-trigger.sh
_lib/post-commit-detect.sh"

@test "no hook reads tool_response's exit code, beyond the listed pending ones (#2697)" {
	local found f rel bad=""
	found=$(_code_matches 'tool_response.*(exitCode|exit_code)')
	while IFS= read -r f; do
		[ -n "$f" ] || continue
		rel=${f#"$PLUGIN"/}
		rel=${rel%%:*}
		printf '%s\n' "$EXIT_CODE_PENDING" | grep -qxF "$rel" || bad="$bad$f"$'\n'
	done <<<"$found"
	[ -z "$bad" ] || {
		echo "reads an exit code Claude Code's Bash payload never carries (a failed call is a PostToolUseFailure event):"
		printf '%s' "$bad"
		return 1
	}
}

@test "every pending exit-code reader still reads one, so the list only shrinks (#2697)" {
	local p
	while IFS= read -r p; do
		[ -f "$PLUGIN/$p" ] || {
			echo "$p is gone: take it out of EXIT_CODE_PENDING"
			return 1
		}
		grep -vE '^[[:space:]]*#' "$PLUGIN/$p" | grep -qE 'tool_response.*(exitCode|exit_code)' || {
			echo "$p no longer reads an exit code: take it out of EXIT_CODE_PENDING"
			return 1
		}
	done <<<"$EXIT_CODE_PENDING"
}
