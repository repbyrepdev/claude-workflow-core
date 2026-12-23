#!/bin/bash
set -u
# v4.24-O (#601) — shared helpers for lint-run.jsonl log append + walk.
# Mirrors the bats-run.jsonl contract (.claude/logs/bats-run.jsonl) so the
# lint family and bats family share one pattern.
#
# Schema per entry:
#   {ts: "...", content_hash: "<sha256 of file content>", file: "<path>",
#    linter: "shellcheck|shfmt|yamllint|actionlint",
#    tool: "<the program and its options>",
#    issues: <int>, status: "pass|fail", detail: "<short summary>"}
#
# A verdict counts for the tool that gave it (#2720): the next version, or other
# options, may judge the same content differently, so the file is linted again.
#
# v0.30.G (#194): the hash field is `content_hash`, NOT `sha`. It is a
# sha256 of FILE CONTENT, not a git commit sha, which other logs keep
# under `sha`.
#
# Consumers:
#   - hooks/lint-dispatch.sh (writer, after each edit)
#   - _lib/lint-gate-core.sh (reader, and writer for a file without an entry):
#     pre-commit-hooks/lint-gate.sh and hooks/lint-gate-bash.sh
#
# Nothing here is lint-specific beyond the `linter` field; adding new
# linters is just another write-site + another matcher in the gate.

if ! declare -F lint_tool >/dev/null && [ -r "${BASH_SOURCE[0]%/*}/lint-tool.sh" ]; then
	# shellcheck source=lint-tool.sh
	. "${BASH_SOURCE[0]%/*}/lint-tool.sh"
fi

# Sets LINT_LOG_TOOL to what lints a file now: the program with its options, and
# where the program is a link, its target. Homebrew's links stay the same from
# one version to the next. Empty without such a tool.
_lint_log_tool() { # <linter>
	local LINT_TOOL=() IFS=' '
	LINT_LOG_TOOL=""
	if declare -F lint_tool >/dev/null && lint_tool "$1"; then
		LINT_LOG_TOOL="${LINT_TOOL[*]}"
		if [ -L "${LINT_TOOL[0]}" ]; then LINT_LOG_TOOL="$LINT_LOG_TOOL ($(readlink "${LINT_TOOL[0]}"))"; fi
	fi
}

# sha256 helper — GNU sha256sum or BSD shasum. Uses stdin.
_lint_sha256_stdin() {
	if command -v sha256sum >/dev/null 2>&1; then
		sha256sum | awk '{print $1}'
	elif command -v shasum >/dev/null 2>&1; then
		shasum -a 256 | awk '{print $1}'
	else
		echo "lint-log: missing sha256sum/shasum; gate will re-lint everything" >&2
		echo "no-hash-tool"
	fi
}

# sha256 of a file. Prints hash or empty.
lint_sha256_file() {
	local path=$1
	[ -f "$path" ] || {
		echo ""
		return 1
	}
	_lint_sha256_stdin <"$path"
}

# Append one entry, as in the schema above.
# Args: $1=path $2=linter $3=lint_status (pass|fail) $4=issues_count $5=detail
# (zsh reserves `status` as a read-only $? mirror — avoid that local name.)
lint_log_append() {
	local lpath=$1 llinter=$2 lstatus=$3 lissues=$4 ldetail=$5
	local repo_root log hash ts
	repo_root=$(git rev-parse --show-toplevel 2>/dev/null || pwd)
	log="$repo_root/.claude/logs/lint-run.jsonl"
	mkdir -p "$repo_root/.claude/logs" 2>/dev/null || true
	hash=$(lint_sha256_file "$lpath")
	[ -n "$hash" ] || hash="unknown"
	ts=$(date -u +%Y-%m-%dT%H:%M:%SZ)
	_lint_log_tool "$llinter"
	# Use jq for safe JSON encoding (handles quotes/newlines in $ldetail).
	# Visible stderr on failure (disk full, permissions, jq crash): the
	# gate walks this log and falls back to "unknown" if the entry is
	# missing, triggering _lint_run_on_miss to re-run forever. A silent
	# append failure looks like a slow gate rather than a broken log.
	# NOTE: no `2>/dev/null` on jq — if it fails, jq's own error message
	# ends up on stderr alongside our diagnostic, surfacing useful detail.
	if ! jq -nc \
		--arg ts "$ts" --arg content_hash "$hash" --arg file "$lpath" \
		--arg linter "$llinter" --arg tool "$LINT_LOG_TOOL" --arg status "$lstatus" \
		--argjson issues "${lissues:-0}" \
		--arg detail "$ldetail" \
		'{ts:$ts, content_hash:$content_hash, file:$file, linter:$linter, tool:$tool, status:$status, issues:$issues, detail:$detail}' \
		>>"$log"; then
		echo "lint-log: append failed for $lpath ($llinter) — check disk/permissions on $log" >&2
		return 1
	fi
}

# Walk the log for the LATEST entry matching (file, current-content-hash,
# linter, tool). Returns:
#   0 + echoes "pass" if most recent matching entry is pass
#   1 + echoes "fail" if most recent matching entry is fail (also echoes detail on stderr)
#   2 + echoes "unknown" if there is no such entry
# Args: $1=file $2=linter
lint_log_verdict() {
	local lpath=$1 llinter=$2
	local repo_root log hash
	repo_root=$(git rev-parse --show-toplevel 2>/dev/null || pwd)
	log="$repo_root/.claude/logs/lint-run.jsonl"
	if [ ! -f "$log" ]; then
		echo "unknown"
		return 2
	fi
	hash=$(lint_sha256_file "$lpath")
	if [ -z "$hash" ] || [ "$hash" = "no-hash-tool" ]; then
		echo "unknown"
		return 2
	fi
	local last
	_lint_log_tool "$llinter"
	last=$(jq -c --arg f "$lpath" --arg h "$hash" --arg l "$llinter" --arg t "$LINT_LOG_TOOL" \
		'select(.file==$f and .content_hash==$h and .linter==$l and .tool==$t)' "$log" 2>/dev/null | tail -1)
	if [ -z "$last" ]; then
		echo "unknown"
		return 2
	fi
	local lstatus ldetail
	lstatus=$(printf '%s' "$last" | jq -r '.status')
	ldetail=$(printf '%s' "$last" | jq -r '.detail')
	if [ "$lstatus" = "pass" ]; then
		echo "pass"
		return 0
	fi
	echo "fail"
	[ -n "$ldetail" ] && echo "  $llinter: $ldetail" >&2
	return 1
}

# (#2706) Of the repo-relative paths on stdin, prints the ones that are
# unchanged copies of the plugin's own files, one "<path><TAB><plugin
# path><TAB><version>" line each: byte-identical to the release this repo
# pins, by that release's .claude/.source-hashes.json. The plugin's lint, with
# the shellcheck it pins, judged them where they are written; a consumer
# machine's newer shellcheck must not refuse them here. scripts/hash-drift.sh
# does the matching, with the same path mapping and pin resolution as
# --verify. Prints nothing in the plugin repo itself, and nothing when the
# pinned release's manifest cannot be found or read: then every file is
# linted as before.
lint_plugin_copies() {
	local root drift out
	root=$(git rev-parse --show-toplevel 2>/dev/null) || return 0
	[ ! -f "$root/.claude-plugin/plugin.json" ] || return 0
	drift="$(dirname "${BASH_SOURCE[0]}")/../scripts/hash-drift.sh"
	[ -f "$drift" ] || return 0
	out=$(cd "$root" && bash "$drift" --unchanged-copies 2>/dev/null) || return 0
	[ -z "$out" ] || printf '%s\n' "$out"
}
