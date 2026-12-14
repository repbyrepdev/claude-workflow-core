#!/usr/bin/env bats
# covers: hooks/ship-cycle-director-gate.sh _lib/hook-inline-sentinel.sh
#
# Two kinds of test. The first exercise the _cmd_starts_with regex
# (v0.27.0 #173 Layer 4) through a local copy of the function. The rest
# (#2659) run the real gate end to end, including the inline-bypass parse in
# _lib/hook-inline-sentinel.sh that it shares with three other gates.

setup() {
	HOOK="${BATS_TEST_DIRNAME}/../../../hooks/ship-cycle-director-gate.sh"
	[ -f "$HOOK" ]
}

_cmd_starts_with() {
	local cmd=$1 needle=$2
	[[ $cmd =~ ^([A-Z_][A-Z0-9_]*=[^[:space:]]*[[:space:]]+)*$needle ]]
}

@test "matches bare needle at command start" {
	run _cmd_starts_with "gh pr merge 164" "gh pr merge"
	[ "$status" -eq 0 ]
}

@test "matches with env-var prefix" {
	run _cmd_starts_with "APPROVE=1 gh pr merge 164" "gh pr merge"
	[ "$status" -eq 0 ]
}

@test "REGRESSION: heredoc with interior needle does NOT match" {
	# v0.27.1 #173 Phase 1 r1 caught this: grep -qE ^ matches start-of-LINE,
	# letting `cat <<EOF...gh pr merge...EOF` trip the gate as a false
	# positive. Bash [[ =~ ]] uses string-anchor and rejects the case.
	cmd=$'cat <<EOF\ngh pr merge 164\nEOF'
	run _cmd_starts_with "$cmd" "gh pr merge"
	[ "$status" -ne 0 ]
}

@test "echo-content does NOT match" {
	run _cmd_starts_with "echo 'gh pr merge 164'" "gh pr merge"
	[ "$status" -ne 0 ]
}

@test "grep alternation does NOT match" {
	run _cmd_starts_with "grep -E 'X|gh pr merge' somefile" "gh pr merge"
	[ "$status" -ne 0 ]
}

@test "different command does NOT match" {
	run _cmd_starts_with "git push origin main" "gh pr merge"
	[ "$status" -ne 0 ]
}

@test "REGRESSION (#224): deny message does not advertise SKILL_WRAPPER as a bypass" {
	# v0.31 guard-self-defeat: the model-facing deny block must not teach
	# `SKILL_WRAPPER=1 <cmd>` as an escape (it trains the exact bypass the gate
	# exists to block). The SKILL_WRAPPER *exemption* logic + maintainer header
	# stay; only the advertisement in the deny text is removed. SHIP_CYCLE_GATE_SKIP
	# remains the one documented, audit-logged bypass.
	# r2 (pr-test-analyzer): match the advert by SHAPE, not one exact string, so a
	# rephrased re-introduction (`SKILL_WRAPPER=1 <command>` / `<x>` / no space)
	# can't false-green. `SKILL_WRAPPER=1` followed by an arg placeholder `<` is
	# the advert; the maintainer header uses an em-dash, not `<`, so it's safe.
	run grep -qE 'SKILL_WRAPPER=1[[:space:]]*<' "$HOOK"
	[ "$status" -ne 0 ]
	run grep -qF 'SHIP_CYCLE_GATE_SKIP=1 <cmd>' "$HOOK"
	[ "$status" -eq 0 ]
}

# --- the SHIP_CYCLE_GATE_SKIP bypass, end to end (#2659) -----------------------
#
# The bypass is passed the usual way, as the command's own leading assignment.
# A PreToolUse hook never sees that in its environment, so the gate has to read
# it from the command: until #2659 it only checked its environment, the
# documented bypass never worked, and an owner-approved push was refused.

_gate_repo() { # a repo with no cycle state, so the gate refuses a push
	G="$BATS_TEST_TMPDIR/repo"
	mkdir -p "$G"
	# The gate reads _lib/phase-graduation.sh from the repo, else from a plugin
	# cache; link this tree's _lib so the test needs no cache on the machine.
	ln -s "$(cd "${BATS_TEST_DIRNAME}/../../../_lib" && pwd)" "$G/_lib"
	git -C "$G" init -q
	git -C "$G" config user.email t@t
	git -C "$G" config user.name t
	: >"$G/f"
	git -C "$G" add f
	git -C "$G" commit -qm init
	git -C "$G" checkout -qb fix/v0.0.1/1-x
}

_gate() { # $1 = command, [$2 = env assignments for the HOOK's own environment]
	local p
	p=$(jq -nc --arg c "$1" '{tool_name:"Bash", tool_input:{command:$c}}')
	# env -u: an override in the environment running the suite must not leak in.
	# perl's alarm: a gate that hangs is a FAILED test (rc 142), not a stuck run
	# — and in production a hook that times out does not block the call.
	run bash -c 'cd "$1" && env -u SHIP_CYCLE_GATE_SKIP -u SKILL_WRAPPER $2 perl -e "alarm 20; exec @ARGV" bash "$3" <<<"$4"' \
		_ "$G" "${2:-}" "$HOOK" "$p"
}

# $1 = status, $2 = output. The gate's own refusal is exit 2 AND its message:
# bash also exits 2 on a syntax error, which must not pass for a refusal.
_refused() {
	[ "$1" -eq 2 ] || return 1
	[[ $2 == *"BLOCKED by ship-cycle-director-gate"* ]] || return 1
}

@test "baseline: a push with no bypass is refused here (#2659)" {
	_gate_repo
	_gate "git push -u origin fix/v0.0.1/1-x"
	_refused "$status" "$output"
}

@test "an INLINE SHIP_CYCLE_GATE_SKIP=1 prefix is honoured and audited (#2659)" {
	_gate_repo
	# the dependency session's exact shape: two overrides as leading assignments
	_gate "PIPELINE_GATE_SKIP=1 SHIP_CYCLE_GATE_SKIP=1 SHIP_CYCLE_GATE_SKIP_REASON=approved git push -u origin fix/v0.0.1/1-x"
	[ "$status" -eq 0 ] || return 1
	run jq -r '.reason' "$G/.claude/logs/ship-cycle-gate-skip.jsonl"
	[ "$output" = "approved" ]
}

@test "the environment form still works, and still writes its own row (#2659)" {
	_gate_repo
	_gate "git push -u origin fix/v0.0.1/1-x" "SHIP_CYCLE_GATE_SKIP=1"
	[ "$status" -eq 0 ] || return 1
	run jq -r '.event' "$G/.claude/logs/ship-cycle-gate-skip.jsonl"
	[ "$output" = "SHIP_CYCLE_GATE_SKIP" ]
}

@test "the token anywhere but the leading assignments is NOT a bypass (#2659)" {
	# skip-env-approval-gate asks for the owner's approval only for a LEADING
	# assignment, so a token honoured anywhere else would skip the gate with no
	# approval. The old parse took each of these as a bypass.
	_gate_repo
	local c
	for c in \
		"git push -u origin fix/v0.0.1/1-x -o SHIP_CYCLE_GATE_SKIP=1" \
		"git push origin SHIP_CYCLE_GATE_SKIP=1" \
		"git push origin fix/v0.0.1/1-x; SHIP_CYCLE_GATE_SKIP=1 true" \
		"git push origin fix/v0.0.1/1-x"$'\n'"SHIP_CYCLE_GATE_SKIP=1" \
		'FOO="x SHIP_CYCLE_GATE_SKIP=1" git push origin fix/v0.0.1/1-x' \
		'A=x"Y SHIP_CYCLE_GATE_SKIP=1 B=" git push origin fix/v0.0.1/1-x' \
		"FOO=1;SHIP_CYCLE_GATE_SKIP=1 git push origin fix/v0.0.1/1-x" \
		"SHIP_CYCLE_GATE_SKIP=10 git push origin fix/v0.0.1/1-x" \
		'gh pr merge 5 --squash --body="SHIP_CYCLE_GATE_SKIP=1"'; do
		_gate "$c"
		_refused "$status" "$output" || {
			echo "not refused by the gate (rc=$status): $c"
			echo "$output"
			return 1
		}
	done
	[ ! -e "$G/.claude/logs/ship-cycle-gate-skip.jsonl" ]
}

@test "an unclosed quote in a would-be assignment cannot hang the gate (#2659)" {
	# The parse never advanced past `x'="'` and looped until the hook timed out,
	# and a PreToolUse hook that times out does not block the call.
	_gate_repo
	_gate "git push origin fix/v0.0.1/1-x"$'\n'"true x'=\"'"
	_refused "$status" "$output" || return 1
	_gate 'SHIP_CYCLE_GATE_SKIP="unclosed git push'
	_refused "$status" "$output"
}

@test "an approved skip whose word ends at a shell operator is honoured (#2659)" {
	# SKIP_RE asks approval for `X_SKIP=1;git push` and `X_SKIP="1"; git push`
	# (its token need not be followed by whitespace). Refusing them would spend
	# that approval and still block the push.
	_gate_repo
	local c
	for c in \
		"SHIP_CYCLE_GATE_SKIP=1;git push origin fix/v0.0.1/1-x" \
		'SHIP_CYCLE_GATE_SKIP="1"; git push origin fix/v0.0.1/1-x' \
		"SHIP_CYCLE_GATE_SKIP='1'&&git push origin fix/v0.0.1/1-x"; do
		_gate "$c"
		[ "$status" -eq 0 ] || {
			echo "an approved skip was refused (rc=$status): $c"
			echo "$output"
			return 1
		}
	done
	run jq -s 'length' "$G/.claude/logs/ship-cycle-gate-skip.jsonl"
	[ "$output" = "3" ]
}

@test "a skip after nothing but assignments and a ; or newline is honoured (#2659)" {
	# `A=1; SHIP_CYCLE_GATE_SKIP=1 git push` puts the token on the push itself,
	# and skip-env-approval-gate asks the owner for it. Refusing it here would
	# spend that approval and still block the push: the bug this fixes.
	_gate_repo
	_gate "A=1; SHIP_CYCLE_GATE_SKIP=1 git push origin fix/v0.0.1/1-x"
	[ "$status" -eq 0 ] || return 1
	_gate "A=1"$'\n'"SHIP_CYCLE_GATE_SKIP=1 git push origin fix/v0.0.1/1-x"
	[ "$status" -eq 0 ] || return 1
	run jq -s 'length' "$G/.claude/logs/ship-cycle-gate-skip.jsonl"
	[ "$output" = "2" ]
}

@test "an approved bypass with a quoted, spaced reason is honoured with that reason (#2659)" {
	# The approval gate accepts '…' and "…" values in the leading assignments,
	# so a reason with spaces in either quote style must keep working, and
	# reach the audit row whole.
	_gate_repo
	_gate "SHIP_CYCLE_GATE_SKIP_REASON='owner approved' SHIP_CYCLE_GATE_SKIP=1 git push origin fix/v0.0.1/1-x"
	[ "$status" -eq 0 ] || return 1
	_gate 'export SHIP_CYCLE_GATE_SKIP=1 SHIP_CYCLE_GATE_SKIP_REASON="per call" && git push origin fix/v0.0.1/1-x'
	[ "$status" -eq 0 ] || return 1
	run jq -sr 'map(.reason) | join("|")' "$G/.claude/logs/ship-cycle-gate-skip.jsonl"
	[ "$output" = "owner approved|per call" ]
}
