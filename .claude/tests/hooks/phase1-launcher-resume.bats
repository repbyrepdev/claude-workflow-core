#!/usr/bin/env bats
# covers: hooks/phase1-launcher.sh
#
# v0.30.F (#193): integration coverage for the launcher's SendMessage-resume
# wiring in its `*)` agent case. The launcher had NO direct bats before this.
#
# Fixture: an isolated temp repo with `main` + a `feat` branch carrying one
# .sh change (so `git diff main..HEAD` is non-empty + agent-relevant), and a
# stub `.claude/hooks/list-phase1-agents.sh` (resolve_plugin_helper checks
# $REPO_ROOT/.claude/hooks first) that returns exactly one resumable agent.
# We run the REAL launcher with cwd in the temp repo; $0 still points at the
# real hooks dir, so phase1-agent-id.sh + phase1-resume-message.sh resolve to
# the real helpers (which compute REPO_ROOT = the temp repo). The seeded
# agentId record therefore lives in the temp repo's .session-state.
#
# The two load-bearing assertions:
#   * FLAG OFF → fresh `Agent subagent_type=` line, NO [RESUME] (byte-identical
#     to pre-#193 — the whole safety contract).
#   * FLAG ON + eligible record → [RESUME] + a SendMessage body.

load ../review-base-fixture

setup() {
	REPO="$(cd "${BATS_TEST_DIRNAME}/../../.." && pwd)"
	LAUNCHER="$REPO/hooks/phase1-launcher.sh"
	[ -x "$LAUNCHER" ]

	TMP="$(mktemp -d -t p1lr.XXXXXX)"
	cd "$TMP" || return 1
	git init -q -b main 2>/dev/null || {
		git init -q
		git symbolic-ref HEAD refs/heads/main
	}
	git config user.email t@t.t
	git config user.name t
	git commit -q --allow-empty -m base
	BASE_SHA="$(git rev-parse HEAD)"
	git checkout -q -b feat
	printf '#!/bin/bash\necho hi\n' >foo.sh
	git add foo.sh
	git commit -q -m "feat: add foo.sh"

	# Stub the agent list — exactly one resumable (pr-review-toolkit) agent.
	mkdir -p "$TMP/.claude/hooks"
	cat >"$TMP/.claude/hooks/list-phase1-agents.sh" <<'STUB'
#!/bin/bash
echo code-reviewer
STUB
	chmod +x "$TMP/.claude/hooks/list-phase1-agents.sh"

	STORE="$TMP/.claude/.session-state/phase1-agent-ids"
	AGENTID="a872508899e04c95a"
}

teardown() {
	[ -n "${TMP:-}" ] && rm -rf "$TMP"
}

_seed_record() {
	# Seed an eligible record: last_sha = BASE (≠ HEAD) so round 2 has a delta.
	mkdir -p "$STORE"
	printf '{"agent":"code-reviewer","agentId":"%s","sha":"%s","last_sha":"%s","resume_count":0,"first_recorded":1}\n' \
		"$AGENTID" "$BASE_SHA" "$BASE_SHA" >"$STORE/code-reviewer.json"
}

_seed_rejection() {
	# $1=stem  $2=finding_text  $3=branch literal to stamp on .branch (#220).
	local dir="$TMP/.claude/.session-state/prove-yourself"
	mkdir -p "$dir"
	jq -n --arg ft "$2" --arg br "$3" \
		'{kind:"rejection", source:"phase1", confidence:4, finding_text:$ft, branch:$br,
		  decision_data:{reason:"r", dogfood_cmd:"grep x y", dogfood_output:"rc=0", dogfood_rc:0}}' \
		>"$dir/$1.json"
}

@test "FLAG OFF round 2: fresh Agent line, NO [RESUME] (byte-identical fallback)" {
	_seed_record
	CLAUDE_CODE_EXPERIMENTAL_AGENT_TEAMS=0 run bash "$LAUNCHER" 2
	[ "$status" -eq 0 ]
	[[ $output == *"Agent subagent_type=pr-review-toolkit:code-reviewer"* ]] || return 1
	[[ $output != *"[RESUME]"* ]] || return 1
	[[ $output != *"SendMessage to="* ]]
}

@test "FLAG ON round 2 + eligible record: emits [RESUME] + SendMessage body" {
	_seed_record
	CLAUDE_CODE_EXPERIMENTAL_AGENT_TEAMS=1 run bash "$LAUNCHER" 2
	[ "$status" -eq 0 ]
	[[ $output == *"[RESUME]"* ]] || return 1
	[[ $output == *"SendMessage to=$AGENTID"* ]] || return 1
	# the peer-review message body markers
	[[ $output == *"DELTA REVIEW"* ]] || return 1
	[[ $output == *"new_findings"* ]]
}

@test "FLAG ON round 2, NO record: falls back to fresh Agent (no resume directive)" {
	# no _seed_record — directive returns empty (no record) → fresh line.
	# Assert on `SendMessage to=` (the ACTUAL directive marker) rather than
	# the substring "[RESUME]", which also appears in the flag-gated footer
	# prose ("After a SUCCESSFUL [RESUME]…") and would false-positive.
	CLAUDE_CODE_EXPERIMENTAL_AGENT_TEAMS=1 run bash "$LAUNCHER" 2
	[ "$status" -eq 0 ]
	[[ $output == *"Agent subagent_type=pr-review-toolkit:code-reviewer"* ]] || return 1
	[[ $output != *"SendMessage to="* ]]
}

@test "FLAG ON round 1: always fresh (no resume directive) even with a record" {
	_seed_record
	CLAUDE_CODE_EXPERIMENTAL_AGENT_TEAMS=1 run bash "$LAUNCHER" 1
	[ "$status" -eq 0 ]
	[[ $output == *"Agent subagent_type=pr-review-toolkit:code-reviewer"* ]] || return 1
	[[ $output != *"SendMessage to="* ]]
}

@test "resume bookkeeping footer is flag-gated (present ON, absent OFF)" {
	_seed_record
	CLAUDE_CODE_EXPERIMENTAL_AGENT_TEAMS=1 run bash "$LAUNCHER" 2
	[[ $output == *"resume bookkeeping"* ]] || return 1
	CLAUDE_CODE_EXPERIMENTAL_AGENT_TEAMS=0 run bash "$LAUNCHER" 2
	[[ $output != *"resume bookkeeping"* ]]
}

@test "FLAG OFF round 2: output is BYTE-IDENTICAL to the pre-#193 launcher (safety contract)" {
	# Phase 1 r1 (pr-test-analyzer HIGH): the whole #193 safety contract is
	# "flag off ⇒ byte-identical to pre-#193". Prove it by EQUALITY, not just
	# substring-absence: run the main-branch launcher and the HEAD launcher in
	# the SAME fixture with the flag off and diff. To make the comparison fair
	# both must resolve the same sibling hooks + _lib, so copy the whole HEAD
	# hooks/ + _lib into the fixture and drop the pre-#193 launcher beside them.
	_seed_record
	cp -R "$REPO/hooks" "$TMP/hooks-copy"
	cp -R "$REPO/_lib" "$TMP/_lib"
	# `_lib` must sit at <launcher-dir>/../_lib for both launchers' source line.
	mkdir -p "$TMP/run/hooks"
	cp -R "$TMP/_lib" "$TMP/run/_lib"
	cp "$TMP"/hooks-copy/*.sh "$TMP/run/hooks/" 2>/dev/null
	git -C "$REPO" show main:hooks/phase1-launcher.sh >"$TMP/run/hooks/main-launcher.sh" 2>/dev/null ||
		skip "#193 cannot read main:hooks/phase1-launcher.sh (shallow clone?)"
	chmod +x "$TMP/run/hooks/main-launcher.sh" "$TMP/run/hooks/phase1-launcher.sh"
	out_main=$(CLAUDE_CODE_EXPERIMENTAL_AGENT_TEAMS=0 bash "$TMP/run/hooks/main-launcher.sh" 2 2>/dev/null)
	out_head=$(CLAUDE_CODE_EXPERIMENTAL_AGENT_TEAMS=0 bash "$TMP/run/hooks/phase1-launcher.sh" 2 2>/dev/null)
	[ -n "$out_main" ]
	[ "$out_main" = "$out_head" ]
}

# ---------------- #220: launcher rejection block is branch-scoped ----------------

@test "round 2 DO-NOT-RE-FLAG block is scoped to the current cycle branch (#220)" {
	# pr-test-analyzer flagged the launcher's branch filter was untested (only
	# phase1-resume-message.sh's twin filter had coverage). The one-way block
	# (round>1, fresh agent) must list ONLY this branch's rejections — an
	# other-branch record is a stale cross-PR dismissal and must not leak in.
	# Flag OFF keeps the agent fresh (AGENT_RESUMED=0) so the block emits.
	local cur
	cur=$(git -C "$TMP" symbolic-ref --short HEAD)
	_seed_rejection cur "current-cycle finding ABC123" "$cur"
	_seed_rejection oth "other-cycle finding XYZ789" "some-other-pr-branch"
	CLAUDE_CODE_EXPERIMENTAL_AGENT_TEAMS=0 run bash "$LAUNCHER" 2
	[ "$status" -eq 0 ]
	[[ $output == *"DO NOT RE-FLAG"* ]] || return 1
	[[ $output == *"current-cycle finding ABC123"* ]] || return 1
	[[ $output != *"other-cycle finding XYZ789"* ]]
}

@test "round 2 DO-NOT-RE-FLAG: detached HEAD (undeterminable branch) includes ALL (#220 fallback)" {
	# The include-all fallback arm ($br == ""): on a detached HEAD the launcher
	# can't determine the cycle branch, so it must NOT silently drop records —
	# it falls back to showing every rejection (pre-#220 behavior).
	_seed_rejection oth "other-cycle finding XYZ789" "some-other-pr-branch"
	git -C "$TMP" checkout -q --detach
	CLAUDE_CODE_EXPERIMENTAL_AGENT_TEAMS=0 run bash "$LAUNCHER" 2
	[ "$status" -eq 0 ]
	[[ $output == *"DO NOT RE-FLAG"* ]] || return 1
	[[ $output == *"other-cycle finding XYZ789"* ]]
}

# ---------------- #2665: the review scope is not a stale local main ----------------

@test "#2665: round 1 scopes from the merge-base with origin/main, not a stale local main" {
	# After a squash merge + rebase onto origin/main, local main predates the
	# squash commit; `git diff main..HEAD` then put the merged PR's a.txt in
	# front of every agent along with this branch's b.txt.
	review_base_fixture "$TMP/rb" || return 1
	mkdir -p "$RB_REPO/.claude/hooks"
	cp "$TMP/.claude/hooks/list-phase1-agents.sh" "$RB_REPO/.claude/hooks/"
	cd "$RB_REPO" || return 1
	CLAUDE_CODE_EXPERIMENTAL_AGENT_TEAMS=0 run bash "$LAUNCHER" 1
	[ "$status" -eq 0 ] || {
		echo "launcher failed: $output"
		return 1
	}
	[[ $output == *"review-scope: git diff $RB_MB..HEAD"* ]] || {
		echo "the round-1 scope does not start at the merge-base $RB_MB: $output"
		return 1
	}
	[[ $output != *"a.txt"* ]] || {
		echo "a.txt, already squash-merged on origin/main, is in this branch's review: $output"
		return 1
	}
	[[ $output == *"b.txt"* ]]
}

@test "#2665: with local main current the launcher still prints main..HEAD" {
	# The control: wherever `main` already names the right range the output
	# is unchanged, which is also what keeps the byte-identity test above valid.
	review_base_fixture "$TMP/rb" || return 1
	git -C "$RB_REPO" branch -q -f main origin/main
	mkdir -p "$RB_REPO/.claude/hooks"
	cp "$TMP/.claude/hooks/list-phase1-agents.sh" "$RB_REPO/.claude/hooks/"
	cd "$RB_REPO" || return 1
	CLAUDE_CODE_EXPERIMENTAL_AGENT_TEAMS=0 run bash "$LAUNCHER" 1
	[ "$status" -eq 0 ]
	[[ $output == *"review-scope: git diff main..HEAD"* ]]
}
