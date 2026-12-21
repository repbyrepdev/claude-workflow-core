#!/usr/bin/env bats
# audits: hooks/*.sh _lib/*.sh
#
# (#2697) Three PostToolUse hooks never ran a line of their work. Each gated on
# `.tool_response.exitCode`, a field Claude Code's Bash payload does not carry,
# and one printed a top-level `additionalContext`, which Claude Code drops. Their
# own suites hand-built payloads WITH an exit code, so every suite was green.
# Six more waited on the same field and were deleted the same way.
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
	printf '%s' "$output" | jq -se 'length == 1 and (.[0] | type == "object")' >/dev/null 2>&1 || {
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
# rc 2 when a file could not be read: grep's "no match" (1) is an empty
# answer, anything above it is an inspection that did not happen.
_code_matches() {
	local hits rc=0 kept
	hits=$(grep -nE "$1" "$PLUGIN"/hooks/*.sh "$PLUGIN"/_lib/*.sh) || rc=$?
	[ "$rc" -le 1 ] || {
		echo "_code_matches: grep could not read the audited files (rc $rc)" >&2
		return 2
	}
	[ -n "$hits" ] || return 0
	rc=0
	kept=$(printf '%s\n' "$hits" | grep -vE '^[^:]+:[0-9]+:[[:space:]]*#') || rc=$?
	[ "$rc" -le 1 ] || {
		echo "_code_matches: filtering the matches failed (rc $rc)" >&2
		return 2
	}
	[ -z "$kept" ] || printf '%s\n' "$kept"
}

# rc 0 when code line $1 prints additionalContext at the TOP of an object.
# The nested form, `hookSpecificOutput: {additionalContext: ...}`, is taken
# out first, so the order of the keys inside it never matters.
_top_level_context() {
	local rest
	rest=$(printf '%s' "$1" | sed -E 's/hookSpecificOutput"?[[:space:]]*:[[:space:]]*\{[[:space:]]*"?additionalContext"?[[:space:]]*:/hookSpecificOutput: {nested:/g')
	printf '%s' "$rest" | grep -qE '\{[[:space:]]*"?additionalContext"?[[:space:]]*:'
}

@test "no hook prints a top-level additionalContext (#2697)" {
	# The JSON key at the TOP of a printed object: `{additionalContext:` from jq
	# or `{"additionalContext":` from a literal. _top_level_context sets the
	# nested form aside first, whatever order its keys are in.
	local found f bad=""
	found=$(_code_matches '\{[[:space:]]*"?additionalContext"?[[:space:]]*:') || return 1
	while IFS= read -r f; do
		[ -n "$f" ] || continue
		_top_level_context "$f" && bad="$bad$f"$'\n'
	done <<<"$found"
	[ -z "$bad" ] || {
		echo "top-level additionalContext (Claude Code reads only hookSpecificOutput.additionalContext):"
		printf '%s' "$bad"
		return 1
	}
}

@test "the additionalContext lint reads nesting, not key order (#2697)" {
	_top_level_context 'jq -nc "{additionalContext: \"advice\"}"' || return 1
	_top_level_context "printf '{\"additionalContext\":\"x\"}'" || return 1
	! _top_level_context 'jq -nc "{hookSpecificOutput: {additionalContext: \"advice\", hookEventName: \"PostToolUse\"}}"' || return 1
	! _top_level_context 'jq -nc "{hookSpecificOutput: {hookEventName: \"PostToolUse\", additionalContext: \"advice\"}}"' || return 1
}

@test "the contract takes one JSON object and refuses two (#2697)" {
	local one
	one=$(jq -nc '{hookSpecificOutput: {hookEventName: "PostToolUse", additionalContext: "a"}}')
	status=0
	output="$one$one"
	! _meets_contract hooks/x.sh ls >/dev/null || return 1
	output=$one
	_meets_contract hooks/x.sh ls
}

@test "no hook reads tool_response's exit code (#2697)" {
	local found f bad=""
	found=$(_code_matches 'tool_response.*(exitCode|exit_code)') || return 1
	while IFS= read -r f; do
		[ -n "$f" ] || continue
		bad="$bad$f"$'\n'
	done <<<"$found"
	[ -z "$bad" ] || {
		echo "reads an exit code Claude Code's Bash payload never carries (a failed call is a PostToolUseFailure event):"
		printf '%s' "$bad"
		return 1
	}
}

@test "the hooks deleted for reading that exit code stay retired (#2697)" {
	# Deleting a hook leaves its launcher and its settings.json entries behind.
	# _lib/retired-hooks.sh is what clears them, so each name stays listed.
	local n retired
	retired=$(bash -c '. "$1/_lib/retired-hooks.sh" && retired_hooks' _ "$PLUGIN") || return 1
	for n in next-step-advisor.sh pr-close-prune.sh cr-pause-detector.sh pr-trigger.sh \
		phase1-post-commit-resume.sh phase0.5-post-commit-rerun.sh post-commit-template-lint.sh \
		post-tool-failure.sh task-issue-reconcile.sh; do
		printf '%s\n' "$retired" | grep -qxF "$n" || {
			echo "$n is missing from _lib/retired-hooks.sh"
			return 1
		}
		[ ! -e "$PLUGIN/hooks/$n" ] || {
			echo "$n is back in hooks/"
			return 1
		}
	done
}
