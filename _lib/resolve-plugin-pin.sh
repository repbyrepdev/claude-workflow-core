#!/bin/bash
# set-u: opt-out — sourced library; inherits the caller's set -u/-e options.
# v0.7.1 (#23): shared library to resolve the claude-workflow-core plugin pin
# from a consumer's .pre-commit-config.yaml. Replaces byte-identical awk
# parsers previously duplicated across:
#   - .claude/hooks/review-log.sh (FCP shim)
#   - .claude/skills/ship-pr-cycle/run.sh (FCP wrapper)
#
# (#2664) It is the ONE reader of that pin. scripts/refresh-from-source.sh
# (which rewrites it), scripts/hash-drift.sh, hooks/session-start-consumer-
# pin-staleness.sh and hooks/consumer-pin-staleness-prompt.sh all go through
# plugin_pin_locate, so they cannot disagree about which `repo:` entry is the
# plugin or where its `rev:` is. They used to: three parsers accepted three
# different sets of repo URLs, and a refresh copied the files of a consumer
# pinning `...claude-workflow-core.git` without moving its pin.
#
# Sourcing contract:
#   source "$(_shipcycle_resolve _lib/resolve-plugin-pin.sh)"
# OR direct (when invoked from plugin cache):
#   source "$(dirname "${BASH_SOURCE[0]}")/../_lib/resolve-plugin-pin.sh"
#
# Functions exported:
#   plugin_pin_locate <config>   (<config> may be `-` for stdin)
#     Prints "<line number><TAB><rev value>" for the plugin entry's own `rev:`
#     line — the value as written, without quotes or a trailing comment.
#     Returns 0 when found; 1 when the config names no plugin repo; 3 when a
#     `repo:` names the plugin but its `rev:` line cannot be located (a flow
#     mapping, `rev:` before `repo:`, no or an empty `rev:`) — callers must
#     report that, never read it as "not pinned"; 2 on a missing argument or
#     unreadable file.
#   plugin_pin_names <repo-url>
#     Returns 0 when that URL names the plugin (the same test), else 1.
#   resolve_plugin_pin <config-path>
#     Echoes the pin (numeric e.g. "0.7.1") on stdout.
#     Exits 0 on success.
#     Returns 1 if config missing / no claude-workflow-core block / no rev.
#     Returns 2 if pin format invalid (defense-in-depth path-traversal block).

# shellcheck disable=SC2034  # function consumed by callers

# The plugin's owner/repo. resolve-plugin-identity.sh derives it from
# plugin.json, which sits beside this lib's directory in a plugin checkout,
# cache or pre-commit clone; a caller that sourced that lib already has it.
# A consumer's mirrored copy (.claude/_lib/) has no plugin.json beside it, so
# there it is the repository this plugin is published from. The identity lib
# runs in a subshell: its exports and its missing-manifest message stay there.
_RPP_SLUG=${PLUGIN_REPO_SHORT:-}
if [ -z "$_RPP_SLUG" ]; then
	_RPP_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd) || _RPP_DIR=""
	if [ -n "$_RPP_DIR" ] && [ -r "$_RPP_DIR/resolve-plugin-identity.sh" ]; then
		# shellcheck source=resolve-plugin-identity.sh
		_RPP_SLUG=$(. "$_RPP_DIR/resolve-plugin-identity.sh" 2>/dev/null && printf '%s' "${PLUGIN_REPO_SHORT:-}") || _RPP_SLUG=""
	fi
fi
_RPP_SLUG=${_RPP_SLUG:-repbyrepdev/claude-workflow-core}

plugin_pin_locate() {
	local config="${1:-}"
	if [ -z "$config" ]; then
		echo "plugin_pin_locate: missing config-path argument" >&2
		return 2
	fi
	if [ "$config" != "-" ] && [ ! -r "$config" ]; then
		echo "plugin_pin_locate: cannot read $config" >&2
		return 2
	fi
	# Block style only, and by indentation: the entry's keys sit at the
	# column of its `repo` key, so its `rev:` is the first line at that
	# column after `repo:`, and a line less indented ends the entry. A
	# `repo:` naming the plugin anywhere else on a line (a flow mapping) is
	# remembered, so it is reported as unlocatable rather than as no pin.
	awk -v slug="$_RPP_SLUG" '
		function value(s) {
			sub(/[[:space:]]+#.*$/, "", s)
			sub(/[[:space:]]+$/, "", s)
			gsub(/^["\047]|["\047]$/, "", s)
			return s
		}
		# 1 when URL u names the plugin: owner/repo at its end, after a "/"
		# or ":" (https, ssh://, scp-style git@host:), on any host, with or
		# without ".git" — GitHub names are case-insensitive.
		function names_plugin(u,   n, m) {
			u = tolower(u)
			sub(/\/+$/, "", u)
			sub(/\.git$/, "", u)
			n = length(u)
			m = length(slug)
			return n > m && substr(u, n - m + 1) == slug && substr(u, n - m, 1) ~ /[\/:]/
		}
		BEGIN { slug = tolower(slug) }
		/^[[:space:]]*(#|$)/ { next }
		{ indent = match($0, /[^ ]/) - 1 }
		state == 1 {
			if (indent < col) { state = 2; exit }
			if (indent == col && $0 ~ /^[[:space:]]*rev:/) {
				v = $0
				sub(/^[[:space:]]*rev:[[:space:]]*/, "", v)
				v = value(v)
				if (v == "") { state = 2; exit }
				printf "%d\t%s\n", NR, v
				state = 3
				exit
			}
			next
		}
		match($0, /^ *(- +)?repo:/) {
			col = RLENGTH - 5
			v = substr($0, RLENGTH + 1)
			sub(/^[[:space:]]*/, "", v)
			if (names_plugin(value(v))) state = 1
			next
		}
		/repo:/ {
			s = $0
			sub(/[[:space:]]+#.*$/, "", s)
			while (match(s, /repo:[[:space:]]*["\047]?[^"\047,}[:space:]]+/)) {
				v = substr(s, RSTART, RLENGTH)
				sub(/^repo:[[:space:]]*["\047]?/, "", v)
				if (names_plugin(v)) named = 1
				s = substr(s, RSTART + RLENGTH)
			}
		}
		END {
			if (state == 3) exit 0
			if (state || named) exit 3
			exit 1
		}
	' "$config"
}

# 0 when repo URL $1 names the plugin, by plugin_pin_locate's own test — for a
# value read some other way (refresh-from-source.sh checks the YAML parser's
# view of a rewritten entry with it), so no second matcher exists.
plugin_pin_names() {
	printf 'repos:\n  - repo: %s\n    rev: x\n' "$1" | plugin_pin_locate - >/dev/null 2>&1
}

resolve_plugin_pin() {
	local config="$1"
	local pin loc rc=0

	if [ -z "$config" ]; then
		echo "resolve_plugin_pin: missing config-path argument" >&2
		return 2
	fi
	if [ ! -f "$config" ]; then
		echo "resolve_plugin_pin: config not found at $config" >&2
		return 1
	fi

	# Parser invariants (plugin_pin_locate):
	# - The plugin is matched by owner/repo at the END of the repo: URL, after
	#   a "/" or ":" — so a fork (other owner) or a `-fork` suffix is not it.
	# - Quoted values and trailing comments are read as YAML reads them.
	# - The rev: is the plugin entry's own; another repo's is never taken.
	# - v? : a leading `v` is optional (pre-commit accepts both `rev: v0.7.0`
	#   and `rev: 0.7.0`; SHA pins land here too).
	loc=$(plugin_pin_locate "$config") || rc=$?
	case "$rc" in
	0) ;;
	3)
		echo "resolve_plugin_pin: $config names claude-workflow-core but its rev: line could not be located — give that entry block-style repo:/rev: lines" >&2
		return 1
		;;
	*)
		echo "resolve_plugin_pin: no claude-workflow-core rev: found in $config" >&2
		return 1
		;;
	esac
	pin=${loc#*$'\t'}
	pin=${pin#v}

	if [ -z "$pin" ]; then
		echo "resolve_plugin_pin: no claude-workflow-core rev: found in $config" >&2
		return 1
	fi

	# Defense-in-depth: reject PIN values that could traverse the plugin
	# cache root. Must start with alphanumeric (rejects standalone `.`,
	# `..`, `...`, leading-dot values) AND match the conservative char
	# class (no `/` path separators).
	if ! printf '%s' "$pin" | grep -qE '^[A-Za-z0-9][A-Za-z0-9._-]*$'; then
		echo "resolve_plugin_pin: invalid PIN value '$pin' — must start with alphanumeric + match [A-Za-z0-9._-]+" >&2
		return 2
	fi

	printf '%s\n' "$pin"
}

# (#2708) The pin consumer repository $1 (owner/name) has on its DEFAULT
# branch: the rev: its own .pre-commit-config.yaml gives this plugin, fetched
# through the GitHub API and read by plugin_pin_locate, so there is still one
# reader. That file is the one source of a consumer's pin; consumers.yml no
# longer carries a copy (its pinned_version went stale: written at bootstrap,
# never moved).
# Sets PLUGIN_PIN_REMOTE to the rev as written, without a leading `v`, and
# prints nothing: call it directly, not in $(...), so the reason survives.
# On failure PLUGIN_PIN_REMOTE is empty and PLUGIN_PIN_REMOTE_WHY says why:
# rc 2 when the file cannot be fetched (no such file, no access, no
# network), 1 when it names no plugin entry, 3 when its rev: cannot be
# located.
PLUGIN_PIN_REMOTE=""
PLUGIN_PIN_REMOTE_WHY=""
plugin_pin_remote() {
	local repo="${1:-}" cfg err loc rc=0
	PLUGIN_PIN_REMOTE=""
	PLUGIN_PIN_REMOTE_WHY=""
	if [ -z "$repo" ]; then
		PLUGIN_PIN_REMOTE_WHY="no repository given"
		return 2
	fi
	err=$(mktemp -t plugin-pin-remote.XXXXXX) || {
		PLUGIN_PIN_REMOTE_WHY="mktemp failed"
		return 2
	}
	if ! cfg=$(gh api -H 'Accept: application/vnd.github.raw' "repos/$repo/contents/.pre-commit-config.yaml" 2>"$err"); then
		PLUGIN_PIN_REMOTE_WHY="could not fetch its .pre-commit-config.yaml: $(head -c 200 "$err" | tr '\n' ' ')"
		rm -f "$err"
		return 2
	fi
	rm -f "$err"
	loc=$(printf '%s\n' "$cfg" | plugin_pin_locate - 2>/dev/null) || rc=$?
	case "$rc" in
	0) ;;
	3)
		PLUGIN_PIN_REMOTE_WHY="its .pre-commit-config.yaml names the plugin, but the rev: line could not be located"
		return 3
		;;
	*)
		PLUGIN_PIN_REMOTE_WHY="its .pre-commit-config.yaml does not pin the plugin"
		return 1
		;;
	esac
	loc=${loc#*$'\t'}
	PLUGIN_PIN_REMOTE=${loc#v}
}
