#!/usr/bin/env bats
# covers: hooks/check-gh-limits.sh hooks/context7-reminder.sh
#
# (#2697) Both PreToolUse hooks print advice meant for Claude, and both printed
# it as a TOP-LEVEL additionalContext, which Claude Code drops: the advice
# never arrived. It now sits under hookSpecificOutput (hookEventName
# PreToolUse) with no permissionDecision, so the call still goes through the
# normal permission flow, and stays silent when there is nothing to say.

setup() {
	HOOKS="${BATS_TEST_DIRNAME}/../../../hooks"
	[ -f "$HOOKS/check-gh-limits.sh" ] || return 1
	[ -f "$HOOKS/context7-reminder.sh" ] || return 1
}

_pre() { # $1 = tool, $2 = tool_input JSON
	jq -nc --arg t "$1" --argjson i "$2" '{hook_event_name: "PreToolUse", tool_name: $t, tool_input: $i}'
}

# stdout is one object: hookSpecificOutput with exactly hookEventName
# "PreToolUse" and the context, no decision of its own; the context holds $1.
_advice_shape() {
	printf '%s' "$output" | jq -se 'length == 1 and (.[0] | (keys == ["hookSpecificOutput"])
		and ((.hookSpecificOutput | keys) == ["additionalContext", "hookEventName"])
		and (.hookSpecificOutput.hookEventName == "PreToolUse"))' >/dev/null || {
		echo "not the hookSpecificOutput shape Claude Code reads: $output"
		return 1
	}
	case "$(printf '%s' "$output" | jq -r '.hookSpecificOutput.additionalContext')" in
	*"$1"*) ;;
	*)
		echo "the advice lacks '$1': $output"
		return 1
		;;
	esac
}

@test "the shape check refuses two objects, even two good ones (#2697)" {
	local one
	one=$(jq -nc '{hookSpecificOutput: {additionalContext: "advice", hookEventName: "PreToolUse"}}')
	output="$one$one"
	! _advice_shape advice >/dev/null || return 1
	output=$one
	_advice_shape advice
}

@test "check-gh-limits: a list without --limit warns Claude under hookSpecificOutput (#2697)" {
	run bash "$HOOKS/check-gh-limits.sh" <<<"$(_pre Bash '{"command":"gh pr list --state open"}')"
	[ "$status" -eq 0 ] || return 1
	_advice_shape "will return a truncated result"
}

@test "check-gh-limits: a list with --limit says nothing" {
	run bash "$HOOKS/check-gh-limits.sh" <<<"$(_pre Bash '{"command":"gh pr list --state open --limit 500"}')"
	[ "$status" -eq 0 ] || return 1
	[ -z "$output" ]
}

@test "context7-reminder: editing a known library config reminds Claude under hookSpecificOutput (#2697)" {
	run bash "$HOOKS/context7-reminder.sh" <<<"$(_pre Edit '{"file_path":"/repo/.pre-commit-config.yaml"}')"
	[ "$status" -eq 0 ] || return 1
	_advice_shape "context7"
}

@test "context7-reminder: editing an unknown file says nothing" {
	run bash "$HOOKS/context7-reminder.sh" <<<"$(_pre Edit '{"file_path":"/repo/notes.txt"}')"
	[ "$status" -eq 0 ] || return 1
	[ -z "$output" ]
}
