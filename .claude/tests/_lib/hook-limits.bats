#!/usr/bin/env bats
# covers: _lib/hook-limits.sh _lib/event-frontmatter.sh
# (#2720) What a hook's header says of its limits, and setting them on the
# registrations in settings.json: ours, whatever shape they have, and no others.

load ../assert

setup() {
	cd "$BATS_TEST_TMPDIR" || return 1
	export PLUGIN_LAUNCHER_DIR="$PWD/launchers"
	REPO="$BATS_TEST_DIRNAME/../../.."
	# shellcheck source=../../../_lib/hook-limits.sh
	. "$REPO/_lib/hook-limits.sh"
	mkdir hooks
}

# A hook that names <event>, with the header lines given after it.
hook() {
	local name="$1" event="$2"
	shift 2
	{
		printf '#!/bin/bash\nset -u\n# event: %s\n' "$event"
		[ "$#" -eq 0 ] || printf '%s\n' "$@"
		echo 'exit 0'
	} >"hooks/$name.sh"
}

# settings.json with one PreToolUse registration for each JSON object given.
settings() {
	printf '%s\n' "$@" | jq -sc '{permissions: {allow: ["x"]}, hooks: {PreToolUse: [{matcher: "Bash", hooks: .}]}}'
}

command_of() { jq -nc --arg c "$1" '{type: "command", command: $c}'; }

# --- the header ---------------------------------------------------------

@test "without a word about it a hook has 30 seconds, and a crash lets the call through" {
	hook plain PreToolUse '# matcher: Bash'
	run hook_limits_of hooks/plain.sh
	[ "$status" -eq 0 ]
	[ "$output" = '{"timeout":30}' ]
}

@test "the header's limits are read, with a reason behind them or not" {
	hook guard PreToolUse '# matcher: Bash' '# timeout: 120' '# on-failure: block'
	run hook_limits_of hooks/guard.sh
	[ "$status" -eq 0 ]
	[ "$output" = '{"timeout":120,"onFailure":"block"}' ]
	hook guard PreToolUse '# timeout: 600 (it calls GitHub)' '# on-failure: block (a merge cannot be taken back)'
	run hook_limits_of hooks/guard.sh
	[ "$status" -eq 0 ]
	[ "$output" = '{"timeout":600,"onFailure":"block"}' ]
}

@test "a limit that cannot be meant is refused, and named" {
	local bad
	for bad in "" 0 601 1000 030 -5 5s 1.5 ten 99999999999999999999; do
		hook odd PreToolUse "# timeout: $bad"
		run hook_limits_of hooks/odd.sh
		[ "$status" -eq 1 ] || return 1
		assert_output_contains "hooks/odd.sh: '# timeout: ${bad:-(nothing)}'" || return 1
	done
}

@test "on-failure knows one word, and only events that can be blocked" {
	hook odd PreToolUse '# on-failure: warn'
	run hook_limits_of hooks/odd.sh
	[ "$status" -eq 1 ]
	assert_output_contains "'# on-failure: warn' has to be 'block'"
	for event in Stop SubagentStop; do
		hook odd "$event" '# on-failure: block'
		run hook_limits_of hooks/odd.sh
		[ "$status" -eq 1 ] || return 1
		assert_output_contains "(this is $event)" || return 1
	done
	hook fine UserPromptSubmit '# on-failure: block'
	run hook_limits_of hooks/fine.sh
	[ "$status" -eq 0 ]
}

@test "a directory gives the limits of every hook that names an event, and nothing else" {
	hook a PreToolUse '# timeout: 60'
	hook b Stop '# auto-register: false'
	hook _helper PreToolUse
	hook install-x PreToolUse
	printf '#!/bin/bash\n# timeout: 9\n' >hooks/library.sh
	run hook_limits_json hooks
	[ "$status" -eq 0 ]
	[ "$(jq -Sc . <<<"$output")" = '{"a.sh":{"timeout":60},"b.sh":{"timeout":30}}' ]
	rm hooks/*
	run hook_limits_json hooks
	[ "$status" -eq 0 ]
	[ "$output" = '{}' ]
}

@test "one header that cannot be read, or no directory, gives no answer at all" {
	hook a PreToolUse
	hook b PreToolUse '# timeout: soon'
	run hook_limits_json hooks
	[ "$status" -eq 1 ]
	assert_output_contains "hooks/b.sh"
	run hook_limits_json nowhere
	[ "$status" -eq 1 ]
	assert_output_contains "nowhere is not a directory"
}

@test "every hook of the plugin asks for limits that can be set" {
	run hook_limits_json "$REPO/hooks"
	[ "$status" -eq 0 ]
	[ "$(jq length <<<"$output")" -gt 20 ]
}

blocking() { # the hooks that refuse the call when they fail, one per line
	hook_limits_json "$REPO/hooks" | jq -r 'to_entries[] | select(.value.onFailure == "block") | .key'
}

# Any code but 0 and 2 is a crash to Claude Code, and would refuse a call that
# the guard meant to let through.
@test "a hook that blocks when it fails ends in 0 or 2, and nothing else" {
	local f guards
	guards=$(blocking)
	[ -n "$guards" ]
	while IFS= read -r f; do
		run grep -nE '^[^#]*\bexit ([13-9]|[0-9]{2,}|"?\$)' "$REPO/hooks/$f"
		[ "$status" -eq 1 ] || return 1
	done <<<"$guards"
}

# Longer than a pipe holds: `| head -1` and `| grep -q` stop what is still
# writing, and pipefail makes a crash of that.
@test "a long harmless command does not make such a hook crash" {
	local f
	git init -q .
	awk 'BEGIN { for (i = 0; i < 1500; i++) printf "bash -c '\''echo %d, a harmless line that makes it long'\''\n", i }' |
		jq -Rsc '{tool_name: "Bash", tool_input: {command: .}}' >call.json
	[ "$(wc -c <call.json)" -gt 80000 ]
	while IFS= read -r f; do
		run bash "$REPO/hooks/$f" <call.json
		[ "$status" -eq 0 ] || {
			echo "$f ends in $status"
			return 1
		}
		assert_output_lacks '"deny"' || return 1
	done < <(blocking)
}

# --- settings.json --------------------------------------------------------

@test "the limits are set on each shape of a registration of ours, old values and all" {
	local limits='{"x.sh":{"timeout":60,"onFailure":"block"}}' cache out
	cache="$HOME/.claude/plugins/cache/claude-workflow-core/claude-workflow-core/1.2.3/hooks/x.sh"
	mkdir -p checkout/.claude-plugin checkout/hooks
	echo '{"name": "claude-workflow-core"}' >checkout/.claude-plugin/plugin.json
	out=$(settings \
		"$(command_of "$PLUGIN_LAUNCHER_DIR/x.sh")" \
		"$(command_of "$PLUGIN_LAUNCHER_DIR/x.sh --strict" | jq -c '. + {timeout: 5, statusMessage: "x"}')" \
		"$(command_of "$cache")" \
		"$(command_of "$PWD/checkout/hooks/x.sh")" | hook_limits_set "$limits")
	[ "$(jq -c '[.hooks.PreToolUse[0].hooks[] | [.timeout, .onFailure]] | unique' <<<"$out")" = '[[60,"block"]]' ]
	[ "$(jq -r '.hooks.PreToolUse[0].hooks[1] | .command, .statusMessage' <<<"$out")" = "$PLUGIN_LAUNCHER_DIR/x.sh --strict
x" ]
	[ "$(jq -c .permissions <<<"$out")" = '{"allow":["x"]}' ]
}

@test "somebody else's hook of the same name, and a hook we know nothing of, stay as they are" {
	local before
	before=$(settings \
		"$(command_of /opt/other/hooks/x.sh | jq -c '. + {timeout: 5}')" \
		"$(command_of "$PLUGIN_LAUNCHER_DIR/gone.sh" | jq -c '. + {timeout: 5}')")
	run hook_limits_set '{"x.sh":{"timeout":60}}' <<<"$before"
	[ "$status" -eq 0 ]
	[ "$(jq -Sc . <<<"$output")" = "$(jq -Sc . <<<"$before")" ]
	run hook_limits_diff '{"x.sh":{"timeout":60}}' <<<"$before"
	[ "$status" -eq 0 ]
	[ -z "$output" ]
}

@test "a hook that no longer blocks when it fails loses the setting" {
	run hook_limits_set '{"x.sh":{"timeout":30}}' \
		<<<"$(settings "$(command_of "$PLUGIN_LAUNCHER_DIR/x.sh" | jq -c '. + {timeout: 30, onFailure: "block"}')")"
	[ "$status" -eq 0 ]
	[ "$(jq -c '.hooks.PreToolUse[0].hooks[0] | [.timeout, .onFailure]' <<<"$output")" = '[30,null]' ]
	[ "$(jq '.hooks.PreToolUse[0].hooks[0] | has("onFailure")' <<<"$output")" = false ]
}

@test "with commands given, exactly those are set" {
	local limits='{"x.sh":{"timeout":60}}' mine="$PWD/.claude/hooks/x.sh" out
	out=$(settings "$(command_of "$mine")" "$(command_of "$PLUGIN_LAUNCHER_DIR/x.sh")" |
		hook_limits_set "$limits" "$(jq -nc --arg c "$mine" '[$c]')")
	[ "$(jq -c '[.hooks.PreToolUse[0].hooks[].timeout]' <<<"$out")" = '[60,null]' ]
}

@test "the differences are listed with what is there and what should be" {
	run hook_limits_diff '{"x.sh":{"timeout":60,"onFailure":"block"},"y.sh":{"timeout":30}}' <<<"$(settings \
		"$(command_of "$PLUGIN_LAUNCHER_DIR/x.sh")" \
		"$(command_of "$PLUGIN_LAUNCHER_DIR/y.sh" | jq -c '. + {timeout: 5}')")"
	[ "$status" -eq 0 ]
	[ "$output" = "x.sh (PreToolUse Bash): has no limit, should have 60 s, on failure block
y.sh (PreToolUse Bash): has 5 s, should have 30 s" ]
	run hook_limits_diff '{"y.sh":{"timeout":30}}' \
		<<<"$(jq -nc --arg c "$PLUGIN_LAUNCHER_DIR/y.sh" '{hooks: {Stop: [{hooks: [{type: "command", command: $c, timeout: 5}]}]}}')"
	[ "$status" -eq 0 ]
	[ "$output" = "y.sh (Stop): has 5 s, should have 30 s" ]
}

@test "settings of another shape pass through, and ones that cannot be read are an error" {
	local odd
	for odd in '{}' '{"hooks":null}' '{"hooks":{"Stop":null}}' '{"hooks":{"Stop":[1,{"matcher":"x"},{"hooks":null},{"hooks":["x",{"type":"prompt"},{"command":7}]}]}}'; do
		run hook_limits_set '{"x.sh":{"timeout":60}}' <<<"$odd"
		[ "$status" -eq 0 ] || return 1
		[ "$(jq -Sc . <<<"$output")" = "$(jq -Sc . <<<"$odd")" ] || return 1
		run hook_limits_diff '{"x.sh":{"timeout":60}}' <<<"$odd"
		[ "$status" -eq 0 ] || return 1
		[ -z "$output" ] || return 1
	done
	run hook_limits_set '{"x.sh":{"timeout":60}}' <<<'{"hooks":'
	[ "$status" -ne 0 ]
	run hook_limits_diff '{"x.sh":{"timeout":60}}' <<<'{"hooks":'
	[ "$status" -ne 0 ]
}

@test "a registration that runs from a plugin nobody can name is an error too" {
	local odd
	mkdir -p odd/.claude-plugin odd/hooks
	echo '{"name":' >odd/.claude-plugin/plugin.json
	odd=$(settings "$(command_of "$PWD/odd/hooks/x.sh")")
	run hook_limits_set '{"x.sh":{"timeout":60}}' <<<"$odd"
	[ "$status" -eq 1 ]
	assert_output_contains "cannot tell which registrations run from a plugin checkout"
	run hook_limits_diff '{"x.sh":{"timeout":60}}' <<<"$odd"
	[ "$status" -eq 1 ]
}
