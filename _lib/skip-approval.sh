#!/bin/bash
# set-u: opt-out — SOURCED library; every expansion is guarded, and shell options are the caller's business.
# auto-register: false
# shellcheck disable=SC2034  # the SA_* globals are this lib's outputs: its callers read them
#
# (#2697) SSOT for the owner's per-call skip approvals: where they live, and
# when one is spent. hooks/skip-env-approval-gate.sh (PreToolUse) lets a call
# START on an approval; hooks/skip-env-approval-spend.sh (PostToolUse) and
# hooks/skip-env-approval-spend-failure.sh (PostToolUseFailure) spend it once
# the command has RUN.
#
# WHY. The owner approves each *_SKIP / *_BYPASS / HOOK_ACK_CLEAR /
# TEST_GATE_WEAKEN_OK use through AskUserQuestion: "I only want you to be able
# to skip if I approve, and I have to approve every single time." The gate used
# to delete the approval the moment it let a call start. Anything after it can
# still stop the call: another PreToolUse hook (the hooks of one event run in
# parallel, so none can know the others' verdicts), a permission rule or
# prompt, the auto mode classifier. The command then never ran, but its
# approval was gone. Three approvals were lost that way on 2026-12-20, each to
# auto mode's "Repeat the identical Bash call once now".
#
# THE LIFECYCLE of one approval, HASH = sha256(skip_var|command) as before:
#   granted   <call repo>/.claude/.session-state/skip-approvals/HASH.txt, the
#             owner-approved `touch`. Unchanged, and still the only way in.
#   claimed   the gate let call ID (its tool_use_id) start on it: the grant is
#             gone and <claims>/claim.HASH.ID holds a one-line JSON record
#             (skip_approval_record below). <claims> is
#             <session root>/.claude/.session-state/skip-approval-calls: a claim
#             is SESSION state, kept where the session started
#             (call_repo_session_root), like the hook-ack and task queues. The
#             call's own repo can change under the call (`cd x && …`, and the
#             PostToolUse payload's cwd is the directory AFTER the command), so
#             the spend hooks could not count on finding it there.
#   spent     the call RAN, and succeeded or failed: PostToolUse or
#             PostToolUseFailure, with the same tool_use_id, removed the claim.
# A call that something stopped before it ran fires neither Post event, so its
# claim stays. The IDENTICAL command (same hash, same call repo) may then take
# it over for its own call, if all of these hold:
#   - the same session and the same agent (agent_id), during the same user
#     prompt (prompt_id): an interrupt (Esc) or a rejected permission prompt
#     ends the turn, and with it every claim made in it. A call with no
#     prompt_id has no turn to match, so its claim never carries over;
#   - the first claim is younger than SKIP_APPROVAL_INFLIGHT_TTL;
#   - the latest claim is at least SKIP_APPROVAL_SETTLE old;
#   - the spend hooks have run in this session (skip_approval_spend_alive);
#   - and, the one that makes it safe, the transcript says the holder was
#     stopped BEFORE it ran (_sa_holder_outcome). No time or liveness signal
#     can tell a call that was stopped from one that is still running, so one
#     approval could otherwise serve two runs. A stopped call already has its
#     tool_result in the transcript when the retry comes, and its text is one
#     that only a call that never ran gets: `PreToolUse:<tool> hook error:`,
#     a permission or auto mode denial, a rejected prompt. A call still running
#     has no tool_result yet: its retry is told to repeat the call in a few
#     seconds, with no new approval asked. A call that ran has its output there
#     (or `Exit code N`): its claim is spent then and there.
# Otherwise the claim counts for nothing. Past the TTL it is removed. Anything
# the transcript cannot show for certain (it is missing, unreadable, too far
# behind, or holds a text this lib does not know) refuses the takeover.
#
# SPENT AT START, the old way and still one run per approval, when a call
# cannot be tracked to its run: no tool_use_id or session_id in the payload; a
# tool other than Bash (the gate's Bash matcher also covers Monitor, and a
# Bash PostToolUse hook never runs for Monitor); a Bash call with
# run_in_background; no `.claude` directory at the session root to keep claims
# in; or no sign of the spend hooks in this session. So a gate that runs before
# the spend hooks are registered behaves exactly as it always did.
#
# Field names checked against the hooks documentation (code.claude.com/docs/
# en/hooks) and the input Claude Code 2.1.258 builds: PreToolUse, PostToolUse
# and PostToolUseFailure all carry tool_use_id, the same value for one call;
# PostToolUseFailure fires for a tool that started and failed (a Bash exit code
# other than 0), never for a call blocked before it ran; session_id, prompt_id
# and agent_id are common fields (agent_id only inside a subagent), and so is
# transcript_path. The never-ran texts _sa_holder_outcome accepts are the ones
# that binary writes for a blocked call (`PreToolUse:<tool> hook error:`,
# `Permission to use … has been denied`, `Permission for this action was
# denied by the Claude Code auto mode classifier`, `The user doesn't want to
# proceed with this tool use`), plus the two auto mode's server returns when
# it gives no verdict; a call that ran and failed reads `Exit code N`.
#
# API — skip_approval_call fills SA_* first; the others read them:
#   skip_approval_call <payload>     the call's identity into SA_CALL_ID (the
#                                    tool_use_id, empty unless it is a safe
#                                    file-name token), SA_TOOL, SA_SESSION,
#                                    SA_AGENT, SA_PROMPT, SA_BACKGROUND and
#                                    SA_EVENT (hook_event_name). rc 1 when the
#                                    payload cannot be read.
#   skip_approval_dir <repo_root>    where that repo's grants live
#   skip_approval_log_file <repo_root>   its audit log (one JSON row per event)
#   skip_approval_log <log> <event> <skip_var> <cmd_preview> [<json object>]
#                                    append an audit row; never fails the call
#   skip_approval_take <repo_root> <hash> <skip_var> <cmd_preview>
#                                    let THIS call start on an approval:
#                                      rc 0  allowed; SA_TAKEN says how (claimed,
#                                            reclaimed, held — this call holds it
#                                            already — or spent-at-start, with
#                                            SA_WHY)
#                                      rc 1  nothing this call may use; SA_NOTE
#                                            may say why an earlier claim did
#                                            not count
#                                      rc 3  an earlier claim that is too fresh
#                                            to take over (SA_HELD_FOR seconds)
#   skip_approval_spend <hook_event> the call SA_CALL_ID ran: spend its claim.
#                                    rc 0 spent, 1 it held none.
#   skip_approval_mark_alive         the spend hooks: "we run in this session"
#   skip_approval_spend_alive        rc 0 when they have, recently
#
# Requires jq, which both hooks check first.

SKIP_APPROVAL_INFLIGHT_TTL=300   # seconds an unspent claim may serve its retry
SKIP_APPROVAL_SETTLE=3           # seconds before another call may take it over
SKIP_APPROVAL_ALIVE_MAX_AGE=3600 # seconds a sign of the spend hooks stays good

skip_approval_dir() {
	printf '%s/.claude/.session-state/skip-approvals\n' "$1"
}

skip_approval_log_file() {
	printf '%s/.claude/logs/skip-approvals.jsonl\n' "$1"
}

skip_approval_call() {
	local line
	SA_CALL_ID="" SA_TOOL="" SA_SESSION="" SA_AGENT="" SA_PROMPT="" SA_BACKGROUND="" SA_EVENT="" SA_TRANSCRIPT=""
	# One jq for all eight: the spend hook runs after every Bash call. \u001f
	# separates them, as a whitespace IFS would merge an empty field into its
	# neighbour, and an empty agent_id is the normal case.
	line=$(printf '%s' "${1:-}" | jq -r '[.tool_use_id, .tool_name, .session_id, .agent_id, .prompt_id,
		(.tool_input.run_in_background // false), .hook_event_name, .transcript_path]
		| map(if . == null then "" else tostring | gsub("[\u001f\n\r]"; " ") end) | join("\u001f")' 2>/dev/null) || return 1
	IFS=$'\037' read -r SA_CALL_ID SA_TOOL SA_SESSION SA_AGENT SA_PROMPT SA_BACKGROUND SA_EVENT SA_TRANSCRIPT <<<"$line"
	# The call id and session id name files: anything but a plain token is
	# treated as absent, and the call is then spent at start.
	[[ $SA_CALL_ID =~ ^[A-Za-z0-9_-]{1,128}$ ]] || SA_CALL_ID=""
	[[ $SA_SESSION =~ ^[A-Za-z0-9_-]{1,128}$ ]] || SA_SESSION=""
	return 0
}

skip_approval_log() {
	local log=$1 extra=${5:-}
	[ -n "$extra" ] || extra='{}'
	mkdir -p "$(dirname "$log")" 2>/dev/null || return 0
	jq -nc --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg event "$2" --arg var "$3" --arg cmd "$4" \
		--argjson extra "$extra" '{ts:$ts, event:$event, skip_var:$var, cmd_preview:$cmd} + $extra' \
		>>"$log" 2>/dev/null || true
	return 0
}

# The session's claims dir into SA_CLAIMS_DIR, resolved once per process and
# left empty when this session has nowhere to keep claims (no `.claude` at its
# root: a session started outside any project). Called in the current shell,
# never in $( ), so the one git lookup is shared by every caller after it.
_sa_init_claims_dir() {
	local root
	[ -z "${_SA_CLAIMS_DIR_DONE:-}" ] || return 0
	_SA_CLAIMS_DIR_DONE=1
	SA_CLAIMS_DIR=""
	if declare -f call_repo_session_root >/dev/null 2>&1; then
		root=$(call_repo_session_root) || root=""
	else
		root=$(git rev-parse --show-toplevel 2>/dev/null) || root=$PWD
	fi
	if [ -n "$root" ] && [ -d "$root/.claude" ]; then
		SA_CLAIMS_DIR="$root/.claude/.session-state/skip-approval-calls"
	fi
	return 0
}

skip_approval_mark_alive() {
	[ -n "${SA_SESSION:-}" ] || return 0
	_sa_init_claims_dir
	[ -n "$SA_CLAIMS_DIR" ] || return 0
	mkdir -p "$SA_CLAIMS_DIR" 2>/dev/null || return 0
	date +%s >"$SA_CLAIMS_DIR/alive.$SA_SESSION" 2>/dev/null || true
	return 0
}

skip_approval_spend_alive() {
	local d t now
	[ -n "${SA_SESSION:-}" ] || return 1
	_sa_init_claims_dir
	d=$SA_CLAIMS_DIR
	[ -n "$d" ] || return 1
	[ -f "$d/alive.$SA_SESSION" ] || return 1
	t=$(cat "$d/alive.$SA_SESSION" 2>/dev/null) || return 1
	[[ $t =~ ^[0-9]+$ ]] || return 1
	now=$(date +%s)
	[ $((now - t)) -lt "$SKIP_APPROVAL_ALIVE_MAX_AGE" ]
}

# skip_approval_record <first_claimed_at> <held_since> <repo_root> <skip_var> <cmd_preview>
# The claim's record: whose call holds it, since when, and where its grant
# came from (a retry in another repo, with the same command text, is a
# different approval).
skip_approval_record() {
	jq -nc --argjson first "$1" --argjson held "$2" --arg repo "$3" --arg var "$4" --arg cmd "$5" \
		--arg call "$SA_CALL_ID" --arg session "$SA_SESSION" --arg agent "$SA_AGENT" --arg prompt "$SA_PROMPT" \
		--arg transcript "${SA_TRANSCRIPT:-}" \
		'{tool_use_id:$call, session_id:$session, agent_id:$agent, prompt_id:$prompt, transcript_path:$transcript,
		  first_claimed_at:$first, held_since:$held, repo_root:$repo, skip_var:$var, cmd_preview:$cmd}'
}

# _sa_holder_outcome <transcript> <tool_use_id>: what became of the call that
# holds a claim, as its transcript records it. Prints one word:
#   never-ran  its tool_result is an error that Claude Code (or the auto mode
#              server) writes only for a call stopped BEFORE it ran: a
#              PreToolUse hook blocked it, a permission rule or auto mode
#              denied it, the user rejected its prompt;
#   ran        its tool_result is anything else: the command's own output, an
#              `Exit code N` failure, or a text this lib does not know;
#   none       no tool_result for it yet: the call may still be running, or
#              the transcript, which Claude Code writes asynchronously, has
#              not caught up.
# Only the last 8 MiB are read: the call holding a claim is at most
# SKIP_APPROVAL_INFLIGHT_TTL old, and a record further back is none, which is
# refused like a call still running.
_sa_holder_outcome() {
	local tr=$1 id=$2 rec err text
	if [ -z "$tr" ] || [ ! -f "$tr" ] || [ -z "$id" ]; then
		printf 'none'
		return 0
	fi
	rec=$(tail -c 8388608 "$tr" 2>/dev/null | grep -F "\"tool_use_id\":\"$id\"" | jq -r --arg id "$id" '
		select(.type == "user") | .message.content[]? | select(.type == "tool_result" and .tool_use_id == $id) |
		[(.is_error // false | tostring),
		 ((.content // "") | if type == "array" then map(.text // "") | join("") else tostring end | .[0:200] | gsub("[\u001f\n\r]"; " "))]
		| join("\u001f")' 2>/dev/null | tail -n 1) || rec=""
	if [ -z "$rec" ]; then
		printf 'none'
		return 0
	fi
	err=${rec%%$'\037'*}
	text=${rec#*$'\037'}
	if [ "$err" = true ]; then
		case $text in
		"PreToolUse:"*" hook error:"* | "Permission to use "*" has been denied"* | \
			"Permission for this action was denied"* | "The user doesn't want to proceed with this tool use"* | \
			"This is not a judgement against"* | "The server-side auto mode classifier gave no verdict"*)
			printf 'never-ran'
			return 0
			;;
		esac
	fi
	printf 'ran'
}

# _sa_move <from> <to> <record file>: take <from> atomically, then publish the
# record as <to>. The rename of <from> to a private name is the one step that
# two concurrent callers cannot both win; <to> appears only once its record
# is complete, so no reader ever sees a claim without one. rc 0 published,
# 1 someone else took <from> first, 2 the record could not be published (the
# approval is then used up, never doubled).
_sa_move() {
	local from=$1 to=$2 rec=$3 priv
	priv="$(dirname "$from")/.taking.$SA_CALL_ID.$$.${from##*/}"
	if ! mv "$from" "$priv" 2>/dev/null; then
		rm -f "$rec" 2>/dev/null
		return 1
	fi
	if ! mv -f "$rec" "$to" 2>/dev/null; then
		rm -f "$rec" "$priv" 2>/dev/null
		return 2
	fi
	rm -f "$priv" 2>/dev/null || true
	return 0
}

# Why this call cannot be tracked to its run, or rc 1 when it can.
_sa_untracked_why() {
	if [ -z "${SA_CALL_ID:-}" ] || [ -z "${SA_SESSION:-}" ]; then
		printf 'the call has no tool_use_id or session_id to key a claim to'
	elif [ "${SA_TOOL:-}" != "Bash" ]; then
		printf 'a %s call fires no Bash PostToolUse hook' "${SA_TOOL:-tool}"
	elif [ "${SA_BACKGROUND:-}" = "true" ]; then
		printf 'it runs in the background'
	elif [ -z "${SA_CLAIMS_DIR:-}" ]; then
		printf 'the session root has no .claude directory to keep claims in'
	elif ! skip_approval_spend_alive; then
		printf 'the spend hooks have not run in this session (scripts/register-hook.sh --all-auto-register)'
	else
		return 1
	fi
}

skip_approval_take() {
	local repo=$1 hash=$2 var=$3 cmd=$4 dir grant log claims own now tmp f rec rc=1 mrc
	local first="" held="" session="" agent="" prompt="" from="" transcript=""
	SA_TAKEN="" SA_WHY="" SA_NOTE="" SA_HELD_FOR=""
	dir=$(skip_approval_dir "$repo")
	log=$(skip_approval_log_file "$repo")
	grant="$dir/$hash.txt"
	now=$(date +%s)
	# Here, not inside the $( ) below, so the lookup is made once and kept.
	_sa_init_claims_dir

	if SA_WHY=$(_sa_untracked_why); then
		# Spent at start: the rename either wins (gone) or someone else won.
		[ -f "$grant" ] || return 1
		mv "$grant" "$dir/.spent.$$.$hash" 2>/dev/null || return 1
		rm -f "$dir/.spent.$$.$hash" 2>/dev/null || true
		SA_TAKEN="spent-at-start"
		skip_approval_log "$log" approval-used "$var" "$cmd" \
			"$(jq -nc --arg why "$SA_WHY" '{spent:"at-start", why:$why}')"
		return 0
	fi
	SA_WHY=""
	claims=$SA_CLAIMS_DIR
	mkdir -p "$claims" 2>/dev/null || return 1
	own="$claims/claim.$hash.$SA_CALL_ID"
	tmp="$claims/.record.$SA_CALL_ID.$$"

	# A grant nobody has used yet.
	if [ ! -f "$own" ] && [ -f "$grant" ] &&
		skip_approval_record "$now" "$now" "$repo" "$var" "$cmd" >"$tmp" 2>/dev/null; then
		mrc=0
		_sa_move "$grant" "$own" "$tmp" || mrc=$?
		case $mrc in
		0)
			SA_TAKEN=claimed
			skip_approval_log "$log" approval-claimed "$var" "$cmd" \
				"$(jq -nc --arg c "$SA_CALL_ID" '{tool_use_id:$c}')"
			return 0
			;;
		2)
			SA_TAKEN="spent-at-start"
			SA_WHY="its claim could not be recorded"
			skip_approval_log "$log" approval-used "$var" "$cmd" \
				"$(jq -nc --arg why "$SA_WHY" '{spent:"at-start", why:$why}')"
			return 0
			;;
		esac
	fi
	rm -f "$tmp" 2>/dev/null
	# This call holds it already: the gate ran twice for one call, and the
	# other run won the grant (or held it before this run started).
	if [ -f "$own" ]; then
		SA_TAKEN=held
		return 0
	fi

	# The claim of an earlier attempt that never ran.
	for f in "$claims/claim.$hash".*; do
		if [ ! -f "$f" ] || [ "$f" = "$own" ]; then
			continue
		fi
		rec=$(jq -r '[.first_claimed_at, .held_since, .session_id, .agent_id, .prompt_id, .repo_root, .transcript_path]
			| map(if . == null then "" else tostring end) | join("\u001f")' "$f" 2>/dev/null) || rec=""
		IFS=$'\037' read -r first held session agent prompt from transcript <<<"$rec"
		if ! [[ ${first:-} =~ ^[0-9]+$ && ${held:-} =~ ^[0-9]+$ ]]; then
			SA_NOTE="an earlier claim's record cannot be read"
			continue
		fi
		if [ $((now - first)) -ge "$SKIP_APPROVAL_INFLIGHT_TTL" ]; then
			if rm -f "$f" 2>/dev/null; then
				skip_approval_log "$log" approval-expired "$var" "$cmd" \
					"$(jq -nc --arg c "${f##*.}" --argjson age $((now - first)) '{tool_use_id:$c, age_s:$age}')"
			fi
			SA_NOTE="the earlier attempt's approval expired after ${SKIP_APPROVAL_INFLIGHT_TTL}s"
			continue
		fi
		if [ "$from" != "$repo" ]; then
			SA_NOTE="the earlier claim is for the same command in another repo"
			continue
		fi
		if [ "$session" != "$SA_SESSION" ] || [ "$agent" != "$SA_AGENT" ]; then
			SA_NOTE="the earlier claim belongs to another session or agent"
			continue
		fi
		if [ -z "$prompt" ] || [ "$prompt" != "$SA_PROMPT" ]; then
			SA_NOTE="the earlier claim was made for an earlier prompt"
			continue
		fi
		if [ $((now - held)) -lt "$SKIP_APPROVAL_SETTLE" ]; then
			SA_HELD_FOR=$((now - held))
			rc=3
			continue
		fi
		# One approval, one run: elapsed time proves nothing, since the call
		# holding the claim may still be running. It changes hands only on the
		# transcript's word that the holder was stopped before it ran.
		case $(_sa_holder_outcome "${transcript:-${SA_TRANSCRIPT:-}}" "${f##*.}") in
		never-ran) ;;
		ran)
			# It ran, and its spend never came: spent now, as it should have been.
			if mv "$f" "$claims/.spent.$$.${f##*/}" 2>/dev/null; then
				rm -f "$claims/.spent.$$.${f##*/}" 2>/dev/null || true
				skip_approval_log "$log" approval-used "$var" "$cmd" \
					"$(jq -nc --arg c "${f##*.}" '{spent:"after-run", via:"transcript", tool_use_id:$c}')"
			fi
			SA_NOTE="the earlier attempt ran"
			continue
			;;
		*)
			# No result yet: it may still be running. Wait, never share.
			SA_HELD_FOR=$((now - held))
			rc=3
			continue
			;;
		esac
		skip_approval_record "$first" "$now" "$repo" "$var" "$cmd" >"$tmp" 2>/dev/null || {
			rm -f "$tmp" 2>/dev/null
			continue
		}
		mrc=0
		_sa_move "$f" "$own" "$tmp" || mrc=$?
		case $mrc in
		0)
			SA_TAKEN=reclaimed
			skip_approval_log "$log" approval-reclaimed "$var" "$cmd" \
				"$(jq -nc --arg c "$SA_CALL_ID" --arg was "${f##*.}" '{tool_use_id:$c, from_tool_use_id:$was}')"
			return 0
			;;
		2)
			SA_TAKEN="spent-at-start"
			SA_WHY="its claim could not be recorded"
			skip_approval_log "$log" approval-used "$var" "$cmd" \
				"$(jq -nc --arg why "$SA_WHY" '{spent:"at-start", why:$why}')"
			return 0
			;;
		esac
	done
	return "$rc"
}

skip_approval_spend() {
	local event=$1 claims f rec repo="" var="" cmd="" priv spent=1
	[ -n "${SA_CALL_ID:-}" ] || return 1
	_sa_init_claims_dir
	claims=$SA_CLAIMS_DIR
	[ -n "$claims" ] || return 1
	for f in "$claims"/claim.*."$SA_CALL_ID"; do
		[ -f "$f" ] || continue
		rec=$(jq -r '[.repo_root, .skip_var, .cmd_preview] | map(if . == null then "" else tostring end)
			| join("\u001f")' "$f" 2>/dev/null) || rec=""
		IFS=$'\037' read -r repo var cmd <<<"$rec"
		# A rename first: a retry taking the claim over and this spend cannot
		# both win.
		priv="$claims/.spent.$$.${f##*/}"
		if ! mv "$f" "$priv" 2>/dev/null; then
			echo "skip-approval: could not spend ${f##*/} — a retry of the same command may still use it" >&2
			continue
		fi
		rm -f "$priv" 2>/dev/null || true
		spent=0
		[ -n "$repo" ] || continue
		skip_approval_log "$(skip_approval_log_file "$repo")" approval-used "$var" "$cmd" \
			"$(jq -nc --arg e "$event" --arg c "$SA_CALL_ID" '{spent:"after-run", hook_event:$e, tool_use_id:$c}')"
	done
	return "$spent"
}
