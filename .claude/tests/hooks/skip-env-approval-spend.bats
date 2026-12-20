#!/usr/bin/env bats
# covers: _lib/skip-approval.sh hooks/skip-env-approval-spend.sh hooks/skip-env-approval-spend-failure.sh hooks/skip-env-approval-gate.sh
# shellcheck disable=SC2154  # $stderr/$output/$status are assigned by bats `run --separate-stderr`
#
# (#2697) A skip approval is spent when its command RUNS, not when the gate
# lets the call start. Each test drives the real hooks with the payloads
# Claude Code sends: skip-env-approval-gate.sh on PreToolUse,
# skip-env-approval-spend.sh on PostToolUse (the call ran and succeeded) and
# skip-env-approval-spend-failure.sh on PostToolUseFailure (it ran and
# failed). A call that something stopped before it ran gets no Post event at
# all, which is how these tests stage one.
#
# The four properties the fix must hold:
#   (a) a call blocked before it ran keeps the approval for the identical retry
#   (b) a call that ran spends it, whether it succeeded or failed
#   (c) a different command never matches
#   (d) an expired claim no longer counts

bats_require_minimum_version 1.5.0
load ../assert

CMD='PIPELINE_GATE_SKIP=1 git push -u origin HEAD'

setup() {
	PLUGIN=$(cd "${BATS_TEST_DIRNAME}/../../.." && pwd -P)
	TEST_TMP=$(mktemp -d -t skip-spend.XXXXXX) || return 1
	TEST_TMP=$(cd "$TEST_TMP" && pwd -P) || return 1
	REPO="$TEST_TMP/repo"
	mkdir -p "$REPO/.claude" "$REPO/sub" "$TEST_TMP/home" || return 1
	git -C "$REPO" init -q || return 1
	CLAIMS="$REPO/.claude/.session-state/skip-approval-calls"
	LOG="$REPO/.claude/logs/skip-approvals.jsonl"
	# The session's transcript, where Claude Code records each call's
	# tool_result. A test writes into it what the holder of a claim became.
	TRANSCRIPT="$TEST_TMP/transcript.jsonl"
	: >"$TRANSCRIPT"
}

teardown() {
	case "${TEST_TMP:-}" in
	*/skip-spend.*) rm -rf "$TEST_TMP" ;;
	esac
}

# The payload Claude Code sends for Bash call $3 running command $2, at event
# $1. $4 = prompt id (default prompt-1; '' for none), $5 = agent id (none by
# default: the main agent), $6 = the call's cwd (default the repo).
_payload() {
	jq -nc --arg e "$1" --arg c "$2" --arg id "$3" --arg p "${4-prompt-1}" --arg a "${5:-}" \
		--arg cwd "${6:-$REPO}" --arg tr "$TRANSCRIPT" '
		{session_id:"sess-1", transcript_path:$tr, cwd:$cwd, permission_mode:"default",
		 hook_event_name:$e, tool_name:"Bash", tool_input:{command:$c, description:"t"}, tool_use_id:$id}
		+ (if $p == "" then {} else {prompt_id:$p} end)
		+ (if $a == "" then {} else {agent_id:$a} end)'
}

# Run hooks/$1 on payload $2 as Claude Code does: from the session's start
# directory (the repo), payload on stdin, nothing inherited from this suite.
_hook() {
	run --separate-stderr env -i HOME="$TEST_TMP/home" PATH="$PATH" TMPDIR="${TMPDIR:-/tmp}" \
		bash -c 'cd "$1" && bash "$2" <<<"$3"' _ "$REPO" "$PLUGIN/hooks/$1" "$2"
}

_gate() { # $1 command, $2 call id, [$3 prompt id], [$4 agent id]
	_hook skip-env-approval-gate.sh "$(_payload PreToolUse "$1" "$2" "${3-prompt-1}" "${4:-}")"
}

_ran() { # $1 command, $2 call id, [$3 the cwd after the command]: ran and succeeded
	_hook skip-env-approval-spend.sh "$(_payload PostToolUse "$1" "$2" prompt-1 "" "${3:-$REPO}" |
		jq -c '. + {tool_response:{stdout:"", stderr:"", interrupted:false, isImage:false, noOutputExpected:false}, duration_ms:5}')"
}

_failed() { # $1 command, $2 call id: ran and failed
	_hook skip-env-approval-spend-failure.sh "$(_payload PostToolUseFailure "$1" "$2" |
		jq -c '. + {error:"Exit code 1\nrejected", is_interrupt:false, duration_ms:5}')"
}

# The owner approves command $1: the refusal names the approval file, and the
# approval is that file's `touch`.
_grant() {
	local f
	_gate "$1" toolu_ask
	[ "$status" -eq 2 ] || {
		echo "expected a refusal asking for approval, got $status: $stderr"
		return 1
	}
	f=$(printf '%s\n' "$stderr" | sed -nE 's/^[[:space:]]*approval-state path:[[:space:]]*//p' | head -1)
	[ -n "$f" ] || return 1
	touch "$f"
	GRANT=$f
}

# Some Bash call ran in this session, so the spend hooks are known to run.
_warm() {
	_ran "echo warm" toolu_warm
}

# Call $1's tool_result, $2, as Claude Code writes it to the transcript; $3 is
# its is_error (default true).
_result() {
	jq -nc --arg id "$1" --arg t "$2" --argjson e "${3:-true}" '{type:"user",
		message:{role:"user", content:[{type:"tool_result", tool_use_id:$id, content:$t, is_error:$e}]},
		toolUseResult:(if $e then "Error: " + $t else {stdout:$t, stderr:"", interrupted:false} end)}' >>"$TRANSCRIPT"
}

# Call $1 was stopped before it ran: another PreToolUse hook blocked it.
_stopped() {
	_result "$1" "PreToolUse:Bash hook error: [command hook 9]: BLOCKED by another gate"
}

_claim_of() { # $1 call id → the claim file it holds, or nothing
	local f
	for f in "$CLAIMS"/claim.*."$1"; do
		[ -f "$f" ] && printf '%s\n' "$f"
	done
	return 0
}

# Move the claim call $1 holds $2 seconds into the past.
_backdate() {
	local f
	f=$(_claim_of "$1")
	[ -n "$f" ] || {
		echo "no claim held by $1"
		return 1
	}
	jq -c --argjson d "$2" '.first_claimed_at -= $d | .held_since -= $d' "$f" >"$TEST_TMP/rec" &&
		mv "$TEST_TMP/rec" "$f"
}

_refused_for_approval() { # the last gate run asked for a NEW approval
	[ "$status" -eq 2 ] || {
		echo "expected a refusal, got $status: $stderr"
		return 1
	}
	case "$stderr" in
	*"BLOCKED by skip-env-approval-gate: command uses workflow-skip env var"*) return 0 ;;
	esac
	echo "not the refusal that asks for approval: $stderr"
	return 1
}

@test "(a) a call stopped before it ran keeps the approval, and the identical retry runs on it (#2697)" {
	_warm
	_grant "$CMD" || return 1
	_gate "$CMD" toolu_1
	[ "$status" -eq 0 ] || {
		echo "the approved call was refused: $stderr"
		return 1
	}
	# Held for the call, not spent: the grant became toolu_1's claim.
	[ ! -e "$GRANT" ] || return 1
	[ -n "$(_claim_of toolu_1)" ] || {
		echo "the approval was spent as the call started"
		return 1
	}
	# toolu_1 never ran (another hook, or auto mode, stopped it), so no Post
	# event came, and the transcript holds its denial. The retry comes a few
	# seconds later.
	_stopped toolu_1
	_backdate toolu_1 10 || return 1
	_gate "$CMD" toolu_2
	[ "$status" -eq 0 ] || {
		echo "the retry was refused: $stderr"
		return 1
	}
	[[ $stderr == *"carried over from an earlier attempt that never ran"* ]] || return 1
	[ -n "$(_claim_of toolu_2)" ] || return 1
	[ -z "$(_claim_of toolu_1)" ] || return 1
	# The retry ran: now it is spent, and the next run needs a new approval.
	_ran "$CMD" toolu_2
	[ "$status" -eq 0 ] || return 1
	_gate "$CMD" toolu_3
	_refused_for_approval
}

@test "(a) a retry that comes at once is told to repeat the call shortly, not to ask again (#2697)" {
	# Two calls that start together (one batch) may both be running: the
	# second must never run on the first one's approval.
	_warm
	_grant "$CMD" || return 1
	_gate "$CMD" toolu_1
	[ "$status" -eq 0 ] || return 1
	_gate "$CMD" toolu_2
	[ "$status" -eq 2 ] || return 1
	[[ $stderr == *"repeat the identical command in a few"* ]] || {
		echo "stderr: $stderr"
		return 1
	}
	[[ $stderr != *"touch "* ]] || return 1
	# Still toolu_1's, untouched.
	[ -n "$(_claim_of toolu_1)" ] || return 1
	[ -z "$(_claim_of toolu_2)" ]
}

@test "(b) a call that ran and succeeded spends its approval (#2697)" {
	_warm
	_grant "$CMD" || return 1
	_gate "$CMD" toolu_1
	[ "$status" -eq 0 ] || return 1
	_ran "$CMD" toolu_1
	[ "$status" -eq 0 ] || return 1
	[ -z "$output" ] || {
		echo "a PostToolUse hook must print nothing on stdout: $output"
		return 1
	}
	[ -z "$(_claim_of toolu_1)" ] || return 1
	# Even long after, nothing is left for a retry to take.
	_gate "$CMD" toolu_2
	_refused_for_approval || return 1
	grep -q '"event":"approval-used","skip_var":"PIPELINE_GATE_SKIP".*"spent":"after-run","hook_event":"PostToolUse","tool_use_id":"toolu_1"' "$LOG"
}

@test "(b) a call that ran and FAILED spends its approval just the same (#2697)" {
	_warm
	_grant "$CMD" || return 1
	_gate "$CMD" toolu_1
	[ "$status" -eq 0 ] || return 1
	_failed "$CMD" toolu_1
	[ "$status" -eq 0 ] || return 1
	[ -z "$output" ] || return 1
	[ -z "$(_claim_of toolu_1)" ] || return 1
	_gate "$CMD" toolu_2
	_refused_for_approval || return 1
	grep -q '"spent":"after-run","hook_event":"PostToolUseFailure","tool_use_id":"toolu_1"' "$LOG"
}

@test "(c) a different command never takes another command's approval (#2697)" {
	local other='PIPELINE_GATE_SKIP=1 git push --force -u origin HEAD'
	_warm
	_grant "$CMD" || return 1
	_gate "$CMD" toolu_1
	[ "$status" -eq 0 ] || return 1
	_stopped toolu_1
	_backdate toolu_1 10 || return 1
	# Same skip variable, a different command: its own approval is needed.
	_gate "$other" toolu_2
	_refused_for_approval || return 1
	[[ $stderr != *"${GRANT##*/}"* ]] || return 1
	[ -z "$(_claim_of toolu_2)" ] || return 1
	# The approved command's claim was left alone, and its retry still runs.
	_gate "$CMD" toolu_3
	[ "$status" -eq 0 ] || {
		echo "the approved command's retry was refused: $stderr"
		return 1
	}
}

@test "(d) an expired claim no longer counts, and is removed (#2697)" {
	_warm
	_grant "$CMD" || return 1
	_gate "$CMD" toolu_1
	[ "$status" -eq 0 ] || return 1
	[ -n "$(_claim_of toolu_1)" ] || return 1
	# Past the TTL (300 s) since its first claim.
	_backdate toolu_1 301 || return 1
	_gate "$CMD" toolu_2
	_refused_for_approval || return 1
	[[ $stderr == *"expired"* ]] || return 1
	[ -z "$(_claim_of toolu_1)" ] || return 1
	[ -z "$(_claim_of toolu_2)" ] || return 1
	grep -q '"event":"approval-expired"' "$LOG"
}

@test "an earlier prompt's claim, or another agent's, does not carry over (#2697)" {
	# An interrupt (Esc) or a rejected permission prompt ends the turn: a call
	# it stopped may have RUN partly, so the next prompt asks again.
	_warm
	_grant "$CMD" || return 1
	_gate "$CMD" toolu_1 prompt-1
	[ "$status" -eq 0 ] || return 1
	_stopped toolu_1
	_backdate toolu_1 10 || return 1
	_gate "$CMD" toolu_2 prompt-2
	_refused_for_approval || return 1
	[[ $stderr == *"earlier prompt"* ]] || return 1
	_gate "$CMD" toolu_3 prompt-1 agent-x
	_refused_for_approval || return 1
	[[ $stderr == *"another session or agent"* ]] || return 1
	_gate "$CMD" toolu_4 ""
	_refused_for_approval || return 1
	# The holder's own agent, in the same prompt, still may.
	_gate "$CMD" toolu_5 prompt-1
	[ "$status" -eq 0 ]
}

@test "until the spend hooks have run in this session, an approval is spent as its command starts (#2697)" {
	# A gate that ships before its spend hooks are registered must not let a
	# claim outlive a call that RAN: without them, run and stopped look alike.
	_grant "$CMD" || return 1
	_gate "$CMD" toolu_1
	[ "$status" -eq 0 ] || return 1
	[[ $stderr == *"spent as the command starts: the spend hooks have not run in this session"* ]] || {
		echo "stderr: $stderr"
		return 1
	}
	[ ! -e "$GRANT" ] || return 1
	[ -z "$(_claim_of toolu_1)" ] || return 1
	_gate "$CMD" toolu_2
	_refused_for_approval
}

@test "a Monitor call, a background Bash call and a call with no id are each spent as they start (#2697)" {
	# None of them can be tracked to its run: a Bash PostToolUse hook never
	# runs for Monitor, a backgrounded call is not waited for, and a claim
	# needs the call's id.
	local p variant
	_warm
	for variant in '.tool_name = "Monitor"' '.tool_input.run_in_background = true' 'del(.tool_use_id)'; do
		_grant "$CMD" || return 1
		p=$(_payload PreToolUse "$CMD" toolu_v | jq -c "$variant")
		_hook skip-env-approval-gate.sh "$p"
		[ "$status" -eq 0 ] || {
			echo "$variant: refused: $stderr"
			return 1
		}
		[[ $stderr == *"spent as the command starts"* ]] || {
			echo "$variant: not spent at start: $stderr"
			return 1
		}
		[ ! -e "$GRANT" ] || return 1
		[ -z "$(_claim_of toolu_v)" ] || return 1
	done
}

@test "the spend finds the claim after the command moved the call's directory (#2697)" {
	# The PostToolUse payload's cwd is the directory AFTER the command: claims
	# are kept with the session, so a `cd` cannot hide one from its spend.
	_warm
	_grant "$CMD" || return 1
	_gate "$CMD" toolu_1
	[ "$status" -eq 0 ] || return 1
	_ran "$CMD" toolu_1 "$REPO/sub"
	[ "$status" -eq 0 ] || return 1
	[ -z "$(_claim_of toolu_1)" ] || return 1
	grep -q '"spent":"after-run","hook_event":"PostToolUse","tool_use_id":"toolu_1"' "$LOG"
}

@test "the spend hooks never block a call and print nothing on stdout (#2697)" {
	local p h
	for h in skip-env-approval-spend.sh skip-env-approval-spend-failure.sh; do
		for p in '' 'not json' '{"hook_event_name":"PostToolUse","tool_name":"Bash"}' \
			'{"tool_use_id":"../../etc/x","session_id":"s","tool_name":"Bash"}' \
			"$(_payload PostToolUse 'echo hi' toolu_none)"; do
			_hook "$h" "$p"
			[ "$status" -eq 0 ] || {
				echo "$h exited $status on: $p ($stderr)"
				return 1
			}
			[ -z "$output" ] || {
				echo "$h printed on stdout for: $p"
				return 1
			}
		done
	done
	# An id that is not a plain token names no file anywhere.
	[ ! -e "$REPO/../etc" ]
}

# --- one approval, one run: the takeover needs the transcript's word (CR #2702) -

@test "the race: an identical call while the first is still running is refused, never run twice (#2697)" {
	# toolu_1 holds the claim and is RUNNING: it has no tool_result yet. Time
	# alone cannot tell it from a stopped call, so toolu_2 must not take over.
	_warm
	_grant "$CMD" || return 1
	_gate "$CMD" toolu_1
	[ "$status" -eq 0 ] || return 1
	_backdate toolu_1 60 || return 1
	_gate "$CMD" toolu_2
	[ "$status" -eq 2 ] || {
		echo "a second call ran on the first one's approval: $stderr"
		return 1
	}
	[[ $stderr == *"repeat the identical command in a few"* ]] || return 1
	[ -n "$(_claim_of toolu_1)" ] || return 1
	[ -z "$(_claim_of toolu_2)" ] || return 1
	# toolu_1 finishes: its run spends the approval, and nothing is left.
	_ran "$CMD" toolu_1
	[ "$status" -eq 0 ] || return 1
	_gate "$CMD" toolu_3
	_refused_for_approval
}

@test "denied, then retried: the retry runs once, on each text a call that never ran gets (#2697)" {
	local text n=0
	_warm
	while IFS= read -r text; do
		[ -n "$text" ] || continue
		n=$((n + 1))
		_grant "$CMD" || return 1
		_gate "$CMD" "toolu_h$n"
		[ "$status" -eq 0 ] || return 1
		_result "toolu_h$n" "$text"
		_backdate "toolu_h$n" 10 || return 1
		_gate "$CMD" "toolu_r$n"
		[ "$status" -eq 0 ] || {
			echo "not carried over after: $text"
			echo "$stderr"
			return 1
		}
		[[ $stderr == *"carried over from an earlier attempt that never ran"* ]] || return 1
		# Once: the retry ran, and a third attempt needs a new approval.
		_ran "$CMD" "toolu_r$n"
		_gate "$CMD" "toolu_x$n"
		_refused_for_approval || {
			echo "after: $text"
			return 1
		}
	done <<'EOF'
PreToolUse:Bash hook error: [command hook 15]: BLOCKED by ship-cycle-director-gate: git push requires a cycle
Permission to use Bash with command git push has been denied.
Permission for this action was denied by the Claude Code auto mode classifier.
The user doesn't want to proceed with this tool use. The tool use was rejected.
This is not a judgement against Bash. Repeat the identical Bash call once now.
The server-side auto mode classifier gave no verdict for Bash: a hook changed this call's input.
EOF
	[ "$n" -eq 6 ]
}

@test "a holder the transcript shows RAN is spent, not taken over, whatever its result (#2697)" {
	# Its spend never came (the hook failed, say). The transcript has its
	# output: an `Exit code N` failure, ordinary stdout, or a text this lib does
	# not know. None of them is a denial, so the claim is used up.
	local text e n=0
	_warm
	while IFS='|' read -r e text; do
		[ -n "$e" ] || continue
		n=$((n + 1))
		_grant "$CMD" || return 1
		_gate "$CMD" "toolu_h$n"
		[ "$status" -eq 0 ] || return 1
		_result "toolu_h$n" "$text" "$e"
		_backdate "toolu_h$n" 10 || return 1
		_gate "$CMD" "toolu_r$n"
		_refused_for_approval || {
			echo "taken over after: $text"
			return 1
		}
		[[ $stderr == *"the earlier attempt ran"* ]] || return 1
		[ -z "$(_claim_of "toolu_h$n")" ] || return 1
	done <<'EOF'
true|Exit code 1
true|Exit code 128 fatal: rejected
false|Everything up-to-date
true|Some new failure text nobody knows
false|PreToolUse:Bash hook error: printed by the command itself, not a denial
EOF
	[ "$n" -eq 5 ] || return 1
	grep -q '"spent":"after-run","via":"transcript"' "$LOG"
}
