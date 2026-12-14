#!/bin/bash
set -u
# v4.24-Q (#604) — shared inline-sentinel bypass helper for PreToolUse
# Bash hooks. PreToolUse hooks inherit Claude's session env, NOT the
# command's env — so `FOO_SKIP=1 git commit …` sets FOO_SKIP for git's
# subshell but is invisible to the hook. This helper reads the command's
# LEADING assignments for `<prefix>=1` and an optional
# `<prefix>_REASON="..."`, writes an audit-log entry, and returns 0 if the
# bypass applies (caller should then `exit 0`).
#
# Usage:
#   source .claude/_lib/hook-inline-sentinel.sh
#   if hook_inline_sentinel_check "LINT_GATE_SKIP" "$CMD" "lint-gate (bash)"; then
#     exit 0  # bypass fired
#   fi
#
# Args:
#   $1 = prefix (e.g. LINT_GATE_SKIP, ISSUE_BEFORE_CODE_SKIP)
#   $2 = full command string ($CMD)
#   $3 = label for the audit log and stderr message
# Log path: .claude/logs/<lowercase-prefix>.jsonl
# Returns 0 if sentinel detected (caller should exit 0), 1 otherwise.

hook_inline_sentinel_check() {
	# Split local declarations — `local a=$1 b=${2:-$a}` evaluates right-
	# side while `a` is still "declaring" under `set -u`, tripping an
	# unbound-variable error on some bash versions.
	local prefix="${1:-}"
	local cmd="${2:-}"
	local label="${3:-$prefix}"
	[ -n "$prefix" ] && [ -n "$cmd" ] || return 1
	# Only the LEADING assignments count (v4.24-Q2): a glob over the whole
	# command let `git commit -m "LINT_GATE_SKIP=1"` bypass the gate through
	# the message text. The bypass needs one assignment named exactly
	# <prefix> whose value is exactly 1.
	#
	# The walk accepts exactly the leading assignments skip-env-approval-gate
	# asks the owner to approve (its SKIP_RE): after an optional `export`, each
	# word is NAME=VALUE followed by whitespace, VALUE being "…", '…' or a run
	# with no whitespace or quote. So no token that gate never asked about is a
	# bypass here (#2659). The walk ends at the first word that is not an
	# assignment, so a token after a command never counts, even past `;` or a
	# newline (`git push; X_SKIP=1 true`). One after nothing but assignments
	# still does (`A=1; X_SKIP=1 git push`): the approval gate reads it as
	# leading and asks for it, and refusing it here would spend the owner's
	# approval and still block the call. The hand-rolled parse this replaces
	# honoured `git push origin X_SKIP=1`, a token after a command and `;` or
	# a newline, and one inside a quoted value, and looped forever on an
	# unclosed quote: a hook that times out does not block the call. Each match
	# consumes at least `X= `, so this walk always ends.
	#
	# The skip itself is read the way SKIP_RE reads its token, which need not
	# be followed by whitespace: at the start of a leading word, <prefix>=
	# then 1, "1" or '1', the word ending at whitespace, the end, or a shell
	# operator. So an approved `X_SKIP=1;git push` or `X_SKIP="1"; git push` is
	# honoured, not spent and then refused. Only the skip word may end at an
	# operator: the walk never splits a word there, so in
	# `A=1;X_SKIP=1 git push`, which SKIP_RE does not ask about, the token
	# stays inside A's value and counts for nothing.
	[[ $prefix =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || return 1
	local assign_re='^([A-Za-z_][A-Za-z0-9_]*)=("[^"]*"|'\''[^'\'']*'\''|[^[:space:]"'\'']*)[[:space:]]+'
	local skip_re="^${prefix}=(1|\"1\"|'1')([[:space:];&|<>()]|\$)"
	local found=0 reason="" rest ident value
	rest="${cmd#"${cmd%%[![:space:]]*}"}"
	if [[ $rest =~ ^export[[:space:]]+ ]]; then
		rest=${rest:${#BASH_REMATCH[0]}}
	fi
	while :; do
		if [[ $rest =~ $skip_re ]]; then
			found=1
		fi
		[[ $rest =~ $assign_re ]] || break
		ident=${BASH_REMATCH[1]}
		value=${BASH_REMATCH[2]}
		rest=${rest:${#BASH_REMATCH[0]}}
		if [ "$ident" = "${prefix}_REASON" ]; then
			case "$value" in
			\"*\" | \'*\') value=${value:1:${#value}-2} ;;
			*) value=${value%;} ;;
			esac
			reason=$value
		fi
	done
	[ "$found" = "1" ] || return 1
	local repo_root log
	repo_root=$(git rev-parse --show-toplevel 2>/dev/null || echo "")
	if [ -n "$repo_root" ] && command -v jq >/dev/null 2>&1; then
		# Derive log filename from prefix — lowercase + _skip → -skip.jsonl
		log_name=$(printf '%s' "$prefix" | tr '[:upper:]_' '[:lower:]-')
		log="$repo_root/.claude/logs/${log_name}.jsonl"
		mkdir -p "$(dirname "$log")" 2>/dev/null || true
		jq -nc --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
			--arg cmd "${cmd:0:200}" \
			--arg reason "${reason:-<no reason>}" \
			--arg label "$label" \
			'{ts:$ts, label:$label, reason:$reason, cmd_preview:$cmd}' \
			>>"$log" 2>/dev/null || true
	fi
	echo "$label: inline $prefix=1 — bypassing (reason: ${reason:-<none>})" >&2
	return 0
}
