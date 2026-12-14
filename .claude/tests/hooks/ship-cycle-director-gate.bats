#!/usr/bin/env bats
# covers: hooks/ship-cycle-director-gate.sh
#
# Tests for _cmd_starts_with regex (v0.27.0 #173 Layer 4).
# Exercises the bash-regex helper directly via a local copy of the
# function definition.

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

_gate_repo() { # a repo on a pipeline branch with no cycle state: push is refused
	G="$BATS_TEST_TMPDIR/repo"
	mkdir -p "$G"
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
	# env -u: an override in the environment running the suite must not leak in
	run bash -c 'cd "$1" && env -u SHIP_CYCLE_GATE_SKIP -u SKILL_WRAPPER $2 bash "$3" <<<"$4"' \
		_ "$G" "${2:-}" "$HOOK" "$p"
}

@test "baseline: a push with no bypass is refused here (#2659)" {
	_gate_repo
	_gate "git push -u origin fix/v0.0.1/1-x"
	[ "$status" -eq 2 ]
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
	_gate_repo
	# a push whose ARGUMENTS carry the token: not a leading assignment
	_gate "git push -u origin fix/v0.0.1/1-x -o SHIP_CYCLE_GATE_SKIP=1"
	[ "$status" -eq 2 ] || return 1
	[ ! -e "$G/.claude/logs/ship-cycle-gate-skip.jsonl" ]
}
