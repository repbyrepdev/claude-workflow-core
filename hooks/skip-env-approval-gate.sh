#!/bin/bash
set -euo pipefail
# Fail CLOSED on anything unexpected (#2686): without the on-failure header
# below, Claude Code blocks a tool call only on exit 2 and runs it after any
# other failure. An error that set -e turns into an exit, such as a pipe writer
# killed by SIGPIPE (rc 141) on a command larger than the pipe buffer, would
# then let the command run. The header also covers a hook that is cut off.
trap 'exit 2' ERR
# event: PreToolUse
# matcher: Bash
# on-failure: block
# auto-register: true
# v0.28.0 (#178) — mechanical per-call user-approval gate for ALL
# `*_SKIP=1`-style workflow bypass env vars.
#
# WHY: workflow gates (LINT_GATE_SKIP, TEST_GATE_SKIP, PIPELINE_GATE_SKIP,
# MEMORY_DRIFT_GATE_SKIP, HOOK_ACK_CLEAR, etc.) exist because they paper over enforcement
# gaps when the underlying fix is too invasive in-the-moment. The intent
# is "operator-authorized escape hatch with audit log". In practice
# Claude-driven sessions slip skips through without the operator
# noticing — the post-PR cleanup work then accumulates as the "stuff
# that was skipped." User feedback 2026-05-28: every use must require
# explicit per-call approval, not session-wide grant.
#
# This hook fires on PreToolUse Bash. If the command sets one or more
# `*_SKIP=N` (`*_BYPASS=N` / `HOOK_ACK_CLEAR=N` / `TEST_GATE_WEAKEN_OK=N`)
# env vars where a command
# can start — the start of any line, after `;` `&` `|`, inside `( )` or
# `{ }`, or behind wrappers, shell keywords, `export` and other assignments
# (see SKIP_PATTERN below) — the hook refuses with a structured deny message
# that explains what skip was attempted and prompts the operator to
# authorize via a popup (AskUserQuestion). Approval is keyed to the exact
# command and spent by the one run it allows, so the operator can't
# accidentally grant a session-wide bypass.
#
# Approval state: $REPO_ROOT/.claude/.session-state/skip-approvals/${HASH}.txt
#   HASH = sha256(skip_var_name + "|" + full_cmd)
#   File is a sentinel (empty); presence == approval granted.
#   (#2697) The gate CLAIMS it for the call it lets start, keyed to that
#   call's tool_use_id; skip-env-approval-spend.sh (PostToolUse) and
#   skip-env-approval-spend-failure.sh (PostToolUseFailure) spend it once the
#   command has RUN, whether it succeeded or failed. A call stopped before it
#   runs keeps it for the identical retry, within limits. It used to be spent
#   when the call started, so a call that a later hook, a permission check or
#   auto mode stopped lost the owner's approval without running.
#   _lib/skip-approval.sh owns the lifecycle and its limits.
#
# Audit log: $REPO_ROOT/.claude/logs/skip-approvals.jsonl
#   Every refusal, claim, carry-over, expiry and use is logged.
#
# Bypass-the-gate (operator-only, audit-logged):
#   SKIP_ENV_APPROVAL_BYPASS=1 <cmd>  — itself a SKIP, so it's recursively
#   intercepted unless the recursion-guard env SKIP_APPROVAL_GATE_RECURSED=1
#   is set (operator-only, not for Claude to set).

# Recursion guard — operator-set ONLY.
if [ "${SKIP_APPROVAL_GATE_RECURSED:-0}" = "1" ]; then
	exit 0
fi

# Resolve payload from $CLAUDE_PROJECT_DIR-style stdin if present.
PAYLOAD=""
if [ ! -t 0 ]; then
	PAYLOAD=$(cat 2>/dev/null || true)
fi
if [ -z "$PAYLOAD" ]; then
	# Nothing to evaluate — let it through.
	exit 0
fi
HOOK_DIR=$(CDPATH='' cd -- "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# (#2668) Judge the repo this CALL works in — the payload's cwd — not the
# directory the session started in (_lib/call-repo.sh says why). Without the
# lib, or when that directory cannot be entered, the hook stays where it was
# started, as it always did, and says so.
LIB_CALL_REPO="$HOOK_DIR/../_lib/call-repo.sh"
if [ -f "$LIB_CALL_REPO" ]; then
	# shellcheck source=../_lib/call-repo.sh
	source "$LIB_CALL_REPO"
	call_repo_enter "$PAYLOAD" || true # it says why on stderr
else
	echo "skip-env-approval-gate: _lib/call-repo.sh missing — judging '$PWD', which may not be the repo this call works in" >&2
fi

# Extract the Bash command. CR fix #2: jq missing must FAIL-CLOSED (not
# fail-open) to match the user's "every use requires approval" contract.
if ! command -v jq >/dev/null 2>&1; then
	echo "skip-env-approval-gate: ERROR jq missing — refusing skip (gate cannot evaluate payload)" >&2
	exit 2
fi
# CR fix #6: jq exit status checked explicitly; on parse failure fail-CLOSED.
_jq_err=$(mktemp)
_jq_rc=0
CMD=$(printf '%s' "$PAYLOAD" | jq -r '.tool_input.command // ""' 2>"$_jq_err") || _jq_rc=$?
if [ "$_jq_rc" -ne 0 ]; then
	echo "skip-env-approval-gate: ERROR jq failed to parse PAYLOAD (rc=$_jq_rc): $(head -c 200 "$_jq_err") — refusing skip" >&2
	rm -f "$_jq_err"
	exit 2
fi
rm -f "$_jq_err"
[ -z "$CMD" ] && exit 0

# Skip detection (#2685). A skip assignment counts wherever a command can
# start, not only at the very start of the payload. The previous matcher was
# bash `=~` against the WHOLE command, anchored at `^`: anything in front of
# the skip — a `cd <dir> || exit 1` line, `x && `, `x; `, `( `, `env ` — let it
# through with no refusal and no audit entry (live on 2026-12-16).
#
# The command-start grammar is the shared one in _lib/cmd-anchor.sh (#677,
# #2396), which the sibling gates already use:
#   - grep reads the command line by line, so every line start is an anchor;
#   - CMD_SEGMENT_ANCHOR adds the separators `;` `&` `|` (so `&&`, `||`, pipes);
#   - CMD_HARDENED_PREFIX lets grouping openers `(` `{`, the wrappers (env,
#     sudo, command, exec, nohup, nice, time, stdbuf) and other assignments
#     sit in front, with quote-aware assignment values (CR fix #7, #224).
# This gate adds, in any order with those, the `export`-style builtins (#224)
# and the shell keywords a command can follow (`if then do else elif while
# until !`). The skip variable's own value must be non-empty: an empty
# `*_SKIP=` is not a truthy bypass.
#
# Bounds: a skip variable only MENTIONED inside quotes or a comment stays
# ungated (T16, T28, T31), unless the command can run quoted text as code or
# uses quoting the reader below doesn't model: then any mention is refused.
# Over-refusal is accepted: such a mention, a heredoc line that starts with a
# skip assignment, and a line of a quoted string that spans lines when the
# line starts with one (T35) each cost one approval; no skip gets through.
LIB_CMD_ANCHOR="$HOOK_DIR/../_lib/cmd-anchor.sh"
# TEST_GATE_WEAKEN_OK lets bats-gate accept removed or weakened test
# assertions, so it is a skip too, whatever its name ends in (#2692).
SKIP_NAME_RE='(HOOK_ACK_CLEAR|TEST_GATE_WEAKEN_OK|[A-Z_][A-Z0-9_]*_SKIP|[A-Z_][A-Z0-9_]*_BYPASS)'
SKIP_LEAD_ALT='(if|then|do|else|elif|while|until|!)[[:space:]]+|(export|declare|typeset|readonly|local)([[:space:]]+-[^[:space:]]+)*[[:space:]]+'
SKIP_PATTERN=""
if [ -f "$LIB_CMD_ANCHOR" ]; then
	# shellcheck source=../_lib/cmd-anchor.sh
	source "$LIB_CMD_ANCHOR"
	# The shared prefix is one `( … )*` group; its alternatives join this
	# gate's inside a single repeated group, so they combine in any order.
	case "${CMD_HARDENED_PREFIX:-}" in
	'('*')*')
		if [ -n "${CMD_SEGMENT_ANCHOR:-}" ]; then
			SKIP_PATTERN="${CMD_SEGMENT_ANCHOR}[[:space:]]*(${SKIP_LEAD_ALT}|${CMD_HARDENED_PREFIX%\*})*${SKIP_NAME_RE}=[^[:space:]]"
		fi
		;;
	esac
fi
if [ -z "$SKIP_PATTERN" ]; then
	# Fail CLOSED: without the shared grammar, a skip assignment anywhere is a
	# skip. That over-refuses quoted mentions; it never lets a skip through.
	echo "skip-env-approval-gate: _lib/cmd-anchor.sh missing or reshaped — treating a skip assignment anywhere as a skip" >&2
	SKIP_PATTERN="(^|[^A-Za-z0-9_])${SKIP_NAME_RE}=[^[:space:]]"
fi
# A quoted value can span lines (#2686 review): after FOO="a<newline>b" the
# skip assignment sits on a line that starts inside the quotes, where no line
# start reaches it. So a second copy of the command, with each newline inside
# quotes turned into a space, is searched as well. Searching both only adds
# refusals: the line-by-line reading of the original still runs, so an
# unbalanced quote (an apostrophe in a heredoc body) can't hide a later skip
# line. A backslash at the end of a line outside single quotes joins the
# next line with nothing between, as bash does (T39). A `#` starts a comment
# only where bash would: at the start of a command line, or after an
# unescaped delimiter in the joined text. Its characters (an apostrophe in
# "don't") track no quote (T33). After an escaped delimiter (`a\ #`, T37) or
# a continued line that ended mid-word (`a\` then `#`, T38), the `#` is
# mid-word. A failed join refuses, as a failed grep does.
# The same reader also writes a skeleton of the command: every quoted
# character (quotes included) becomes `.`, a non-word character, so a match
# next to quoted text still names the variable exactly (T49). Comments are
# dropped, and continued
# lines are joined. A skip assignment ANYWHERE in the skeleton is a skip
# (#2686 backup review): wherever a command can start, after a case pattern's
# `)`, a keyword, a wrapper or a separator, it stands outside quotes, so no
# list of command starts has to be complete (T41, T42). Mentions inside
# quotes or comments stay ungated (T16, T28, T31). Where the quote reading
# can't be trusted, a skip assignment anywhere in the command itself counts:
# text that can run as code ($( ), backticks, eval, -c and -e strings, also
# clustered or attached as in -lc and -c'...', heredocs and here-strings),
# commands that take a quoted NAME=value as an assignment (env, export,
# declare, typeset, readonly, local, sudo), $'...' strings the reader doesn't
# model, or a command it leaves inside an open quote (T43-T48).
JOIN_AWK='
	function emit(s, quoted,  k, r) {
		if (mode == "skeleton" && quoted) { r = ""; for (k = 1; k <= length(s); k++) r = r "."; s = r }
		out = out s
	}
	{
		line = $0; n = length(line)
		for (i = 1; i <= n; i++) {
			c = substr(line, i, 1); inq = (q != "")
			if (q == "") {
				if (c == "\\") {
					if (i == n) { cont = 1; break }
					emit(c substr(line, i + 1, 1), 0); i++; esc = length(out); continue
				}
				if (c == "#" && (out == "" || (esc != length(out) && substr(out, length(out), 1) ~ /[[:space:];&|()<>]/))) {
					if (mode != "skeleton") out = out substr(line, i)
					break
				}
				if (c == "\047" || c == "\"") q = c
			} else if (q == "\"") {
				if (c == "\\") {
					if (i == n) { cont = 1; break }
					emit(c substr(line, i + 1, 1), 1); i++; continue
				}
				if (c == "\"") q = ""
			} else if (c == "\047") {
				q = ""
			}
			emit(c, inq || q != "")
		}
		if (cont) { cont = 0; next }
		if (q == "") { print out; out = ""; esc = 0 } else emit(" ", 1)
	}
	END {
		if (out != "") print out
		if (mode == "skeleton") print (q == "" ? "BALANCED" : "OPEN")
	}'
if ! CMD_JOINED=$(printf '%s\n' "$CMD" | awk -v mode=join "$JOIN_AWK") ||
	! CMD_SKELETON=$(printf '%s\n' "$CMD" | awk -v mode=skeleton "$JOIN_AWK"); then
	echo "skip-env-approval-gate: ERROR reading the command's quotes failed — refusing" >&2
	exit 2
fi
SKELETON_STATE=${CMD_SKELETON##*$'\n'}
CMD_SKELETON=${CMD_SKELETON%"$SKELETON_STATE"}
SKIP_PATTERN_ANY="(^|[^A-Za-z0-9_])${SKIP_NAME_RE}=[^[:space:]]"
UNMODELLED=0
[ "$SKELETON_STATE" = BALANCED ] || UNMODELLED=1
# Glob, not regex: -[A-Za-z]*[ce] is a letter, then anything, then c or e, so
# the bare -c and -e forms need their own patterns.
case "$CMD" in
*'$('* | *'`'* | *'<<'* | *"\$'"* | *eval* | *--command* | \
	*-[ce][[:space:]]* | *-[ce]\"* | *-[ce]\'* | \
	*-[A-Za-z]*[ce][[:space:]]* | *-[A-Za-z]*[ce]\"* | *-[A-Za-z]*[ce]\'* | \
	*env[[:space:]]* | *export[[:space:]]* | *declare[[:space:]]* | *typeset[[:space:]]* | \
	*readonly[[:space:]]* | *local[[:space:]]* | *sudo[[:space:]]*) UNMODELLED=1 ;;
esac
# grep exits 0 on a match, 1 on none, 2+ on an error. An error must refuse.
# Its input comes from a here-string, not a pipe: with pipefail, grep -m1
# stopping early on a command larger than the pipe buffer would leave the
# writer killed by SIGPIPE (rc 141), refusing an approved command (T34).
SKIP_MATCH=""
_skip_scan() { # PATTERN TEXT: keeps the first match of the scans run so far
	local found rc=0
	[ -z "$SKIP_MATCH" ] || return 0
	found=$(grep -m1 -oE -- "$1" <<<"$2") || rc=$?
	if [ "$rc" -gt 1 ]; then
		echo "skip-env-approval-gate: ERROR skip detection failed (grep rc=$rc) — refusing" >&2
		exit 2
	fi
	SKIP_MATCH=$found
}
_skip_scan "$SKIP_PATTERN" "$CMD"$'\n'"$CMD_JOINED"
_skip_scan "$SKIP_PATTERN_ANY" "$CMD_SKELETON"
[ "$UNMODELLED" = 0 ] || _skip_scan "$SKIP_PATTERN_ANY" "$CMD"
SKIP_VAR=""
if [ -n "$SKIP_MATCH" ]; then
	# The first match ends with the skip variable's `NAME=` and one value
	# character: drop those two, then keep the trailing name.
	SKIP_MATCH=${SKIP_MATCH%%$'\n'*}
	SKIP_MATCH=${SKIP_MATCH%?}
	SKIP_MATCH=${SKIP_MATCH%=}
	SKIP_VAR=${SKIP_MATCH##*[!A-Za-z0-9_]}
	# A detected skip must never turn into a pass through a parse slip.
	[ -n "$SKIP_VAR" ] || SKIP_VAR="UNPARSED_SKIP"
fi

# No skip detected — let it through.
[ -z "$SKIP_VAR" ] && exit 0

# Approval-state machinery. CR fix #3: fail-CLOSED when REPO_ROOT can't
# be resolved via git. Falling back to $PWD writes approval state to an
# arbitrary cwd — could be a peer repo or non-repo entirely, breaking
# the "per-call approval, consumed-on-use" contract.
if ! REPO_ROOT=$(git rev-parse --show-toplevel 2>/dev/null) || [ -z "$REPO_ROOT" ]; then
	echo "skip-env-approval-gate: ERROR cannot resolve REPO_ROOT (not in a git work tree) — refusing skip rather than write approval state to ambiguous location" >&2
	exit 2
fi
# (#2697) Where approvals live and when one is spent: _lib/skip-approval.sh,
# shared with the spend hooks. Without it no approval can be read: refuse.
LIB_SKIP_APPROVAL="$HOOK_DIR/../_lib/skip-approval.sh"
if [ ! -f "$LIB_SKIP_APPROVAL" ]; then
	echo "skip-env-approval-gate: ERROR _lib/skip-approval.sh missing — cannot read the owner's approvals; refusing $SKIP_VAR (reinstall the plugin)" >&2
	exit 2
fi
# shellcheck source=../_lib/skip-approval.sh
source "$LIB_SKIP_APPROVAL"
if ! skip_approval_call "$PAYLOAD"; then
	echo "skip-env-approval-gate: ERROR cannot read the call's identity from the payload — refusing skip" >&2
	exit 2
fi
APPROVAL_DIR=$(skip_approval_dir "$REPO_ROOT")
LOG_FILE=$(skip_approval_log_file "$REPO_ROOT")
LOG_DIR=$(dirname "$LOG_FILE")
# CR fix #8: fail-closed when approval/log directories can't be created.
# Silent degradation here would tell the operator to `touch` a file in a
# location that doesn't exist + lose the audit log silently.
if ! mkdir -p "$APPROVAL_DIR" "$LOG_DIR" 2>/dev/null; then
	echo "skip-env-approval-gate: ERROR cannot create approval/log directories under $REPO_ROOT — refusing skip" >&2
	exit 2
fi

# CR fix #4: hash the FULL CMD (not just first 50 chars). Prior 50-char
# preview window let two commands sharing a prefix collide on the same
# approval file — approving X granted approval for Y. CMD_PREVIEW stays
# for logging/display only.
# A substring, not `printf | head -c 50`: head closing the pipe early would
# kill the writer with SIGPIPE on a large command (T34).
CMD_PREVIEW=${CMD:0:50}
HASH_INPUT="${SKIP_VAR}|${CMD}"
if command -v sha256sum >/dev/null 2>&1; then
	HASH=$(printf '%s' "$HASH_INPUT" | sha256sum | awk '{print $1}')
elif command -v shasum >/dev/null 2>&1; then
	HASH=$(printf '%s' "$HASH_INPUT" | shasum -a 256 | awk '{print $1}')
else
	# No hash binary — fall back to refusing rather than fail-open.
	echo "skip-env-approval-gate: ERROR sha256sum/shasum missing — refusing skip" >&2
	exit 2
fi
APPROVAL_FILE="$APPROVAL_DIR/$HASH.txt"

# (#2697) Let the call START on an approval, spending it only once the command
# has RUN (the spend hooks do that). Every move is an atomic rename, so two
# concurrent fires can never both take one approval (CR fix #5's rule, kept).
_take_rc=0
skip_approval_take "$REPO_ROOT" "$HASH" "$SKIP_VAR" "$CMD_PREVIEW" || _take_rc=$?
case "$_take_rc" in
0)
	case "${SA_TAKEN:-}" in
	spent-at-start) echo "skip-env-approval-gate: approval consumed for $SKIP_VAR (spent as the command starts: ${SA_WHY:-})" >&2 ;;
	reclaimed) echo "skip-env-approval-gate: approval for $SKIP_VAR carried over from an earlier attempt that never ran — spent once this command has run" >&2 ;;
	*) echo "skip-env-approval-gate: approval claimed for $SKIP_VAR — spent once the command has run" >&2 ;;
	esac
	exit 0
	;;
3)
	skip_approval_log "$LOG_FILE" approval-held "$SKIP_VAR" "$CMD_PREVIEW" \
		"$(jq -nc --arg c "${SA_CALL_ID:-}" --argjson s "${SA_HELD_FOR:-0}" '{tool_use_id:$c, held_for_s:$s}')"
	cat >&2 <<HELD
BLOCKED by skip-env-approval-gate: the approval for this exact command was
claimed ${SA_HELD_FOR:-0}s ago by another call, which may still be running.
  skip_var:    $SKIP_VAR
  cmd_preview: $CMD_PREVIEW

If that call was stopped before it ran, repeat the identical command in a few
seconds: its approval carries over, and no new approval is needed. Two runs
never share one approval.
HELD
	exit 2
	;;
esac

# No approval — refuse with a structured deny so the operator sees what
# was attempted + can grant per-call approval via the AskUserQuestion
# flow the assistant should now invoke.
skip_approval_log "$LOG_FILE" refused "$SKIP_VAR" "$CMD_PREVIEW" "$(jq -nc --arg h "$HASH" '{approval_hash:$h}')"
_note=""
[ -z "${SA_NOTE:-}" ] || _note="
An earlier approval of this command does not carry over: ${SA_NOTE}."

cat >&2 <<DENY
BLOCKED by skip-env-approval-gate: command uses workflow-skip env var.
  skip_var:    $SKIP_VAR
  cmd_preview: $CMD_PREVIEW
  approval-state path: $APPROVAL_FILE

ALL *_SKIP / *_BYPASS / HOOK_ACK_CLEAR env vars require explicit per-call
user approval. Memory rule: "feedback_use_skills_no_bypass" + user
directive 2026-05-28: "i only want you to be able to skip if i approve and
i have to approve every single time".

To grant approval for THIS exact command + skip var, ask the user via
AskUserQuestion, then on their YES write:
  touch "$APPROVAL_FILE"
and retry the command. The approval is spent once the command has run,
whether it succeeds or fails. A call stopped before it runs keeps it for
the identical retry, during the same prompt, for $((SKIP_APPROVAL_INFLIGHT_TTL / 60)) minutes.${_note}

Audit log: $LOG_FILE
DENY

exit 2
