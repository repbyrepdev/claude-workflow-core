#!/bin/bash
# set-u: opt-out — sourced library; inherits the caller's set -u/-e options.
# (#2720) How long a hook may take, and what happens to the call when it fails.
#
# Claude Code runs the call when a guard runs out of time. The writers of
# settings.json gave a hook 5 seconds, or no limit at all, and never touched an
# entry again: 166 guard runs were cut off in ten days on one busy machine, and
# each of those edits and commands went ahead unchecked.
#
# So a hook says it in its own header, which _lib/event-frontmatter.sh reads:
#
#   # timeout: 120           seconds; without the line it has 30
#   # on-failure: block      a crash or a timeout refuses the call. Only for a
#                            guard that exits 0 or 2: any other code counts as
#                            a crash. Claude Code before 2.1.295 ignores this
#                            without a word, and the call goes ahead.
#
# and every writer of settings.json (scripts/register-hook.sh,
# hooks/install-hooks.sh, scripts/install-hook-launchers.sh) sets both on every
# registration of that hook, old ones too.
#
#   hook_limits_of <hook file>
#       its limits as JSON: {"timeout":30} or {"timeout":30,"onFailure":"block"}
#   hook_limits_json <hooks dir>
#       {"name.sh": <limits>, ...} for every hook that names an event
#   hook_limits_set <limits> [<commands>]
#       settings.json on stdin, the same with the limits set on stdout
#   hook_limits_diff <limits> [<commands>]
#       settings.json on stdin, one line for each registration that differs
#
# <commands> is a JSON array of the exact commands to look at. Without it these
# are the plugin's own registrations (pcr_owned_jq).
#
# All return 1 when they cannot tell, with the reason on stderr. What is on
# stdout is then no answer.

_HOOK_LIMITS_LIB=$(CDPATH='' cd -- "$(dirname "${BASH_SOURCE[0]}")" && pwd)
if ! declare -F event_frontmatter_timeout_valid >/dev/null 2>&1; then
	# shellcheck source=event-frontmatter.sh
	. "$_HOOK_LIMITS_LIB/event-frontmatter.sh"
fi
if ! declare -F pcr_owned_jq >/dev/null 2>&1; then
	# shellcheck source=plugin-cache-resolve.sh
	. "$_HOOK_LIMITS_LIB/plugin-cache-resolve.sh"
fi

hook_limits_of() {
	local file="$1" parsed="" event="" timeout="" on_failure=""
	if ! parsed=$(event_frontmatter_parse "$file"); then
		echo "hook-limits: cannot read the header of $file" >&2
		return 1
	fi
	{
		read -r event
		read -r _
		read -r _
		read -r _
		read -r timeout
		read -r on_failure
	} <<<"$parsed"
	timeout=${timeout:-$EVENT_FRONTMATTER_DEFAULT_TIMEOUT}
	if ! event_frontmatter_timeout_valid "$timeout"; then
		echo "hook-limits: $file: '# timeout: $timeout' is not a number of seconds from 1 to 600" >&2
		return 1
	fi
	if [ -n "$on_failure" ] && ! event_frontmatter_on_failure_valid "$on_failure" "$event"; then
		echo "hook-limits: $file: '# on-failure: $on_failure' has to be 'block', on an event that can be blocked (this is ${event:-none})" >&2
		return 1
	fi
	jq -nc --argjson t "$timeout" --arg f "$on_failure" \
		'{timeout: $t} + (if $f == "" then {} else {onFailure: $f} end)'
}

hook_limits_json() {
	local dir="$1" file="" parsed="" one="" rows=""
	if [ ! -d "$dir" ] || [ ! -r "$dir" ]; then
		echo "hook-limits: $dir is not a directory that can be read" >&2
		return 1
	fi
	for file in "$dir"/*.sh; do
		[ -f "$file" ] || continue
		event_frontmatter_skip_basename "${file##*/}" && continue
		if ! parsed=$(event_frontmatter_parse "$file"); then
			echo "hook-limits: cannot read the header of $file" >&2
			return 1
		fi
		[ -n "${parsed%%$'\n'*}" ] || continue # it names no event
		one=$(hook_limits_of "$file") || return 1
		rows="$rows${file##*/}"$'\t'"$one"$'\n'
	done
	printf '%s' "$rows" | jq -Rnc '[inputs | split("\t") | {(.[0]): (.[1] | fromjson)}] | add // {}'
}

# The jq both share. `wanted` is the limits a registration should have, and
# null for one that is not ours to set.
_hook_limits_jq() {
	pcr_progtoken_jq
	pcr_owned_jq
	cat <<'JQ'
  def wanted:
    (.command // null) as $c
    | if ($c | type) != "string" then null
      elif (if $commands == null then ($c | owned($ld; $refs)) else ($commands | any(. == $c)) end)
      then $limits[$c | progbasename]
      else null end;
  def differs($w): $w != null and (.timeout != $w.timeout or .onFailure != $w.onFailure);
JQ
}

# Runs the filter $1 with those definitions on the settings $2.
_hook_limits_run() {
	local filter="$1" settings="$2" limits="$3" commands="${4:-null}" refs=""
	if [ "$commands" != null ]; then
		refs='[]'
	elif ! refs=$(printf '%s' "$settings" | pcr_checkout_refs_json); then
		echo "hook-limits: cannot tell which registrations run from a plugin checkout" >&2
		return 1
	fi
	printf '%s' "$settings" | jq -r --argjson limits "$limits" --argjson commands "$commands" \
		--arg ld "$(pcr_launcher_dir)" --argjson refs "$refs" "$(_hook_limits_jq)$filter"
}

hook_limits_set() {
	local settings=""
	settings=$(cat) || return 1
	# shellcheck disable=SC2016  # jq's variables, not the shell's
	_hook_limits_run '
		if (.hooks | type) != "object" then . else
			.hooks |= map_values(if type != "array" then . else map(
				if type != "object" or (.hooks | type) != "array" then . else
					.hooks |= map(if type != "object" then . else
						wanted as $w | if differs($w) then del(.onFailure) + $w else . end
					end)
				end) end)
		end' "$settings" "$@"
}

hook_limits_diff() {
	local settings=""
	settings=$(cat) || return 1
	# shellcheck disable=SC2016  # jq's variables, not the shell's
	_hook_limits_run '
		def said: "\(if .timeout then "\(.timeout) s" else "no limit" end)\(if .onFailure then ", on failure \(.onFailure)" else "" end)";
		.hooks // {} | to_entries[] | .key as $event | .value | arrays | .[] | objects
			| (if .matcher then " \(.matcher)" else "" end) as $matcher
			| .hooks | arrays | .[] | objects | wanted as $w | select(differs($w))
			| "\(.command | progbasename) (\($event)\($matcher)): has \(said), should have \($w | said)"
	' "$settings" "$@"
}
