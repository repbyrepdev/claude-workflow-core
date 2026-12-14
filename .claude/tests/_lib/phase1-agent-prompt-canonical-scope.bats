#!/usr/bin/env bats
# covers: _lib/phase1-agent-prompt.sh
# shellcheck disable=SC2030,SC2031  # bats @test bodies run in subshells; per-test cd is intentional + isolated
#
# #2240 canonical-review-exclusion, phase1 integration: phase1_agent_prompt
# narrows the emitted prompt to consumer-authored files in a CONSUMER, and is a
# no-op (full diff, no stray blank line) in the PLUGIN. Synthetic <plugin>/_lib
# holds phase1-agent-prompt.sh + canonical-review-exclude.sh + canonical-
# consumer-skip.sh so the lib's BASH_SOURCE-relative sourcing + plugin-root
# resolution land on the fixture, not the real repo.

load ../review-base-fixture

setup() {
	P1_SRC="${BATS_TEST_DIRNAME}/../../../_lib/phase1-agent-prompt.sh"
	REVEX_SRC="${BATS_TEST_DIRNAME}/../../../_lib/canonical-review-exclude.sh"
	SKIP_SRC="${BATS_TEST_DIRNAME}/../../../_lib/canonical-consumer-skip.sh"
	RB_SRC="${BATS_TEST_DIRNAME}/../../../_lib/review-base.sh"
	[ -f "$P1_SRC" ] && [ -f "$REVEX_SRC" ] && [ -f "$SKIP_SRC" ] && [ -f "$RB_SRC" ]
	TEST_TMP=$(mktemp -d -t p1cs.XXXXXX) || return 1
	PLUGIN="$TEST_TMP/plugin"
	REPO="$TEST_TMP/repo"
	mkdir -p "$PLUGIN/_lib" "$PLUGIN/hooks" "$PLUGIN/.claude-plugin" "$REPO/.claude/hooks"
	cp "$P1_SRC" "$PLUGIN/_lib/phase1-agent-prompt.sh"
	cp "$REVEX_SRC" "$PLUGIN/_lib/canonical-review-exclude.sh"
	cp "$SKIP_SRC" "$PLUGIN/_lib/canonical-consumer-skip.sh"
	cp "$RB_SRC" "$PLUGIN/_lib/review-base.sh"
	LIB="$PLUGIN/_lib/phase1-agent-prompt.sh"
	printf '{"name":"x"}\n' >"$PLUGIN/.claude-plugin/plugin.json"
	printf 'canonical body\n' >"$PLUGIN/hooks/foo.sh"
	(cd "$PLUGIN" && git init -q && git config user.email t@t && git config user.name t && git add -A && git commit -qm x && git branch -M main) || return 1
	(cd "$REPO" && git init -q && git config user.email t@t && git config user.name t) || return 1
}

teardown() {
	[ -n "${TEST_TMP:-}" ] && [ -d "$TEST_TMP" ] && [[ $TEST_TMP == */p1cs.* ]] && rm -rf "$TEST_TMP"
	return 0
}

@test "plugin: no CANONICAL-EXCLUSION clause + no stray double-blank line" {
	cd "$PLUGIN"
	git checkout -q -b feat
	printf 'new body\n' >"hooks/bar.sh"
	git add -A && git commit -qm add-bar
	# shellcheck source=../../../_lib/phase1-agent-prompt.sh
	. "$LIB"
	run phase1_agent_prompt code-reviewer "$PLUGIN" abc1234 1
	[ "$status" -eq 0 ]
	[[ $output != *"CANONICAL-EXCLUSION"* ]] || return 1
	# #3 fix: scope_clause empty must NOT leave consecutive blank lines anywhere.
	consec=$(printf '%s\n' "$output" | awk 'prev==""&&$0==""{c++} {prev=$0} END{print c+0}')
	[ "$consec" -eq 0 ]
}

@test "consumer: emits CANONICAL-EXCLUSION listing consumer-authored, not the mirror" {
	cd "$REPO"
	printf 'readme\n' >README.md
	git add -A && git commit -qm base
	git branch -M main
	git checkout -q -b feat
	# Byte-identical canonical mirror → excluded from the review scope.
	cp "$PLUGIN/hooks/foo.sh" ".claude/hooks/foo.sh"
	# Consumer-authored change (the pin) → in scope.
	printf 'repos: []\n' >".pre-commit-config.yaml"
	git add -A && git commit -qm changes
	# shellcheck source=../../../_lib/phase1-agent-prompt.sh
	. "$LIB"
	run phase1_agent_prompt code-reviewer "$REPO" abc1234 1
	[ "$status" -eq 0 ]
	[[ $output == *"CANONICAL-EXCLUSION: review ONLY"* ]] || return 1
	[[ $output == *"  - .pre-commit-config.yaml"* ]] || return 1
	[[ $output != *".claude/hooks/foo.sh"* ]] || return 1
	# #2240 r1 pr-test-analyzer: exactly ONE listed file (the consumer pin) —
	# guards a filter regression that spills extra entries.
	listed=$(printf '%s\n' "$output" | grep -c '^  - ')
	[ "$listed" -eq 1 ]
	# blank-line hygiene on the CONSUMER path too (scope_clause injects newlines).
	consec=$(printf '%s\n' "$output" | awk 'prev==""&&$0==""{c++} {prev=$0} END{print c+0}')
	[ "$consec" -eq 0 ]
}

@test "consumer all-canonical: emits 'return []' clause, not 'review ONLY'" {
	# #2240 r1 pr-test-analyzer: the verbatim-treadmill terminator — a consumer
	# whose whole diff is canonical mirrors must get the 'return []' message,
	# NOT a 'review ONLY' header with an empty list.
	cd "$REPO"
	printf 'readme\n' >README.md
	git add -A && git commit -qm base
	git branch -M main
	git checkout -q -b feat
	mkdir -p ".claude/_lib"
	cp "$PLUGIN/hooks/foo.sh" ".claude/hooks/foo.sh"
	cp "$PLUGIN/_lib/canonical-consumer-skip.sh" ".claude/_lib/canonical-consumer-skip.sh"
	git add -A && git commit -qm all-canonical
	# shellcheck source=../../../_lib/phase1-agent-prompt.sh
	. "$LIB"
	run phase1_agent_prompt code-reviewer "$REPO" abc1234 1
	[ "$status" -eq 0 ]
	[[ $output == *"return \`[]\`"* ]] || return 1
	[[ $output != *"review ONLY"* ]] || return 1
	consec=$(printf '%s\n' "$output" | awk 'prev==""&&$0==""{c++} {prev=$0} END{print c+0}')
	[ "$consec" -eq 0 ]
}

@test "consumer git-diff failure (no 'main' ref): no clause = full review (fail-safe)" {
	# #2240 r1 silent-failure-hunter: when the helper's git diff fails (base
	# 'main' absent), phase1 must fall through to NO exclusion clause = full
	# review, NOT emit a 'return []' that would skip the entire PR.
	cd "$REPO"
	printf 'readme\n' >README.md
	git add -A && git commit -qm base
	git branch -M work # deliberately NOT 'main'
	printf 'x\n' >consumer.txt
	git add -A && git commit -qm change
	# shellcheck source=../../../_lib/phase1-agent-prompt.sh
	. "$LIB"
	run phase1_agent_prompt code-reviewer "$REPO" abc1234 1
	[ "$status" -eq 0 ]
	[[ $output != *"CANONICAL-EXCLUSION"* ]]
}

# ---- #2665: the review scope starts at the merge-base, not a stale main ----
# After a squash merge + rebase onto origin/main, local main predates the
# squash commit, so `main..HEAD` hands the agents the merged PR's files too.

@test "#2665: the prompt's diff starts at the merge-base while local main is stale" {
	mkdir -p "$TEST_TMP/rb"
	review_base_fixture "$TEST_TMP/rb"
	cd "$RB_REPO"
	# shellcheck source=../../../_lib/phase1-agent-prompt.sh
	. "$LIB"
	run phase1_agent_prompt code-reviewer "$RB_REPO" abc1234 1
	[ "$status" -eq 0 ]
	[[ $output == *"git diff $RB_MB..HEAD"* ]] || {
		echo "the phase-1 prompt does not scope from the merge-base $RB_MB: $output"
		return 1
	}
	[[ $output != *"git diff main..HEAD"* ]] || return 1
	run phase05_agent_prompt code-reviewer "$RB_REPO" abc1234 copilot
	[ "$status" -eq 0 ]
	[[ $output == *"git diff $RB_MB..HEAD"* ]] || {
		echo "the phase-0.5 prompt does not scope from the merge-base: $output"
		return 1
	}
}

@test "#2665 consumer: the review list omits the already-merged PR's files" {
	mkdir -p "$TEST_TMP/rb"
	review_base_fixture "$TEST_TMP/rb"
	cd "$RB_REPO"
	# shellcheck source=../../../_lib/phase1-agent-prompt.sh
	. "$LIB"
	run phase1_agent_prompt code-reviewer "$RB_REPO" abc1234 1
	[ "$status" -eq 0 ]
	[[ $output == *"  - b.txt"* ]] || {
		echo "this branch's own file is not in the review list: $output"
		return 1
	}
	[[ $output != *"  - a.txt"* ]] || {
		echo "a.txt (already squash-merged on origin/main) leaked into the review list: $output"
		return 1
	}
}

@test "#2665: with local main current the prompt still reads main..HEAD" {
	# The control: the name stays wherever it already meant the right range.
	mkdir -p "$TEST_TMP/rb"
	review_base_fixture "$TEST_TMP/rb"
	git -C "$RB_REPO" branch -q -f main origin/main
	cd "$RB_REPO"
	# shellcheck source=../../../_lib/phase1-agent-prompt.sh
	. "$LIB"
	run phase1_agent_prompt code-reviewer "$RB_REPO" abc1234 1
	[ "$status" -eq 0 ]
	[[ $output == *"git diff main..HEAD"* ]]
}
