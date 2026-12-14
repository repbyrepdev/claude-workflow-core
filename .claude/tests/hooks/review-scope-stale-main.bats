#!/usr/bin/env bats
# covers: hooks/list-phase1-agents.sh hooks/list-agent-files.sh hooks/_phase1-collect-logs.sh hooks/lint-gate-bash.sh hooks/phase1-scaler.sh _lib/review-base.sh hooks/phase0.5-copilot-prefilter.sh hooks/phase0.5-codex-prefilter.sh hooks/phase0.5-gemini-prefilter.sh scripts/test-touched.sh scripts/ship-pr-cycle.sh _lib/cr-phase2-coverage.sh
#
# (#2665) The review-scope readers took a base NAME (default `main`) and
# diffed or counted against the local tip of it. After a squash merge +
# rebase onto origin/main, local main is stale, so each of them pulled the
# merged PR's files or commits into this branch's scope:
#   list-phase1-agents.sh   expected agents for files the branch never touched
#   list-agent-files.sh     per-agent file lists (cache keys) likewise
#   _phase1-collect-logs.sh review logs of commits that are already on main
#   lint-gate-bash.sh       refused commits over lint in already-merged files
#   phase1-scaler.sh        raised the sensitive-path floor for a merged PR's
#                           compose file
#   phase0.5-*-prefilter.sh sent the merged PR's files for review
#   test-touched.sh         routed the merged PR's suites
#   ship-pr-cycle.sh        spent the merged PR's CR-CLI runs from this
#                           branch's phase-2 cap
#   cr-phase2-coverage.sh   graduated an unreviewed branch on the merged PR's
#                           review
# They now resolve the base through _lib/review-base.sh (SSOT): the merge-base
# with origin/<base> when it exists. This is the cross-reader suite for that
# contract.
#
# The hooks run from a plugin-shaped copy (hooks/ + _lib/) so each resolves
# its own _lib/ siblings exactly as installed.

load ../review-base-fixture

setup() {
	REPO_ROOT=$(cd "${BATS_TEST_DIRNAME}/../../.." && pwd)
	TEST_TMP=$(mktemp -d -t review-scope.XXXXXX) || return 1
	TREE="$TEST_TMP/tree"
	mkdir -p "$TREE/hooks" "$TREE/_lib" "$TEST_TMP/rb" || return 1
	local f
	for f in list-phase1-agents.sh list-agent-files.sh _phase1-collect-logs.sh lint-gate-bash.sh; do
		cp "$REPO_ROOT/hooks/$f" "$TREE/hooks/" || return 1
	done
	for f in review-base.sh resolve-plugin-helper.sh hook-deny.sh hook-inline-sentinel.sh lint-gate-core.sh lint-log.sh; do
		cp "$REPO_ROOT/_lib/$f" "$TREE/_lib/" || return 1
	done
}

teardown() {
	case "${TEST_TMP:-}" in
	*/review-scope.*) rm -rf "$TEST_TMP" ;;
	esac
	return 0
}

# Agents keyed on exactly one of the two files, so the output names which
# file each helper put in scope.
_config() {
	mkdir -p "$RB_REPO/.claude"
	cat >"$RB_REPO/.claude/review-config.yml" <<'YML'
agents:
  merged-pr-only:
    required_paths: [a.txt]
  this-branch-only:
    required_paths: [b.txt]
  any-txt:
    required_extensions: [.txt]
YML
}

@test "list-phase1-agents: no agent is expected for an already-merged PR's file" {
	review_base_fixture "$TEST_TMP/rb" || return 1
	_config
	run bash -c "cd '$RB_REPO' && bash '$TREE/hooks/list-phase1-agents.sh' main"
	[ "$status" -eq 0 ] || {
		echo "list-phase1-agents failed: $output"
		return 1
	}
	case "$output" in *this-branch-only*) ;; *)
		echo "this branch's agent is missing: $output"
		return 1
		;;
	esac
	case "$output" in *merged-pr-only*)
		echo "an agent was expected for a.txt, already squash-merged on origin/main: $output"
		return 1
		;;
	esac
}

@test "list-agent-files: an agent's files are this branch's only" {
	review_base_fixture "$TEST_TMP/rb" || return 1
	_config
	run bash -c "cd '$RB_REPO' && bash '$TREE/hooks/list-agent-files.sh' any-txt main"
	[ "$status" -eq 0 ] || {
		echo "list-agent-files failed: $output"
		return 1
	}
	[ "$output" = "b.txt" ] || {
		echo "expected exactly b.txt, got: $output"
		return 1
	}
}

@test "_phase1-collect-logs: a commit already on origin/main is not this branch's round" {
	review_base_fixture "$TEST_TMP/rb" || return 1
	local head
	head=$(git -C "$RB_REPO" rev-parse HEAD)
	mkdir -p "$RB_REPO/.claude/review-log"
	printf '{"sha":"%s","phase":1,"round":1,"agent":"code-reviewer","findings":4,"status":"ok"}\n' "$RB_MB" \
		>"$RB_REPO/.claude/review-log/$RB_MB.jsonl"
	printf '{"sha":"%s","phase":1,"round":1,"agent":"code-reviewer","findings":0,"status":"ok"}\n' "$head" \
		>"$RB_REPO/.claude/review-log/$head.jsonl"
	run bash -c "cd '$RB_REPO' && bash '$TREE/hooks/_phase1-collect-logs.sh' main 2>/dev/null"
	[ "$status" -eq 0 ] || return 1
	case "$output" in *"$RB_MB"*)
		echo "the merged PR's squash commit was collected as a round on this branch: $output"
		return 1
		;;
	esac
	case "$output" in *"$head"*) ;; *)
		echo "this branch's own round is missing: $output"
		return 1
		;;
	esac
}

@test "lint-gate-bash: lint in an already-merged file does not refuse this branch's commit" {
	# a.sh, merged upstream, does not parse; b.sh, this branch's, is clean.
	review_base_fixture "$TEST_TMP/rb" a.sh b.sh 'if then' "$(printf '#!/bin/bash\necho hi')" || return 1
	run bash -c "cd '$RB_REPO' && printf '%s' '{\"tool_input\":{\"command\":\"git commit -m x\"}}' | bash '$TREE/hooks/lint-gate-bash.sh'"
	[ "$status" -eq 0 ] || return 1
	case "$output" in *'"permissionDecision":"deny"'* | *a.sh*)
		echo "the commit was refused over a file this branch did not touch: $output"
		return 1
		;;
	esac
}

@test "lint-gate-bash: lint in this branch's own file still refuses the commit" {
	# The control: scoping must not switch the gate off.
	review_base_fixture "$TEST_TMP/rb" a.sh b.sh "$(printf '#!/bin/bash\necho hi')" 'if then' || return 1
	run bash -c "cd '$RB_REPO' && printf '%s' '{\"tool_input\":{\"command\":\"git commit -m x\"}}' | bash '$TREE/hooks/lint-gate-bash.sh'"
	[ "$status" -eq 0 ] || return 1
	case "$output" in *'"permissionDecision":"deny"'*) ;; *)
		echo "broken lint in this branch's own b.sh was let through: $output"
		return 1
		;;
	esac
	case "$output" in *b.sh*) ;; *)
		echo "the refusal does not name b.sh: $output"
		return 1
		;;
	esac
}

# The scaler runs from the plugin itself: it sources more of _lib/ than the
# copied tree carries, and resolves each library next to its own hooks/ dir.
_scaler() { # $1 = repo → --explain output
	run bash -c 'cd "$1" && PHASE1_SCALER_PIN_DIR="$2" bash "$3" --explain --base main' _ "$1" "$TEST_TMP/pins" "$REPO_ROOT/hooks/phase1-scaler.sh"
}

@test "phase1-scaler: an already-merged PR's compose file does not raise the sensitive floor" {
	review_base_fixture "$TEST_TMP/rb" stacks/x/compose.yaml b.txt || return 1
	_scaler "$RB_REPO"
	[ "$status" -eq 0 ] || {
		echo "phase1-scaler failed: $output"
		return 1
	}
	case "$output" in *"sensitive=0"*) ;; *)
		echo "stacks/x/compose.yaml, already squash-merged on origin/main, made this branch sensitive: $output"
		return 1
		;;
	esac
}

@test "phase1-scaler: this branch's own compose file still raises the sensitive floor" {
	# The control: scoping must not switch the floor off.
	review_base_fixture "$TEST_TMP/rb" a.txt stacks/y/compose.yaml || return 1
	_scaler "$RB_REPO"
	[ "$status" -eq 0 ] || {
		echo "phase1-scaler failed: $output"
		return 1
	}
	case "$output" in *"sensitive=1"*) ;; *)
		echo "this branch's own stacks/y/compose.yaml was not seen as sensitive: $output"
		return 1
		;;
	esac
}

# Phase 2 reads "this branch's commits" twice: the CR-CLI run count behind the
# phase-2 cap (ship-pr-cycle.sh) and the review that may graduate an
# unreviewed fix HEAD (cr-phase2-coverage.sh). Both read the same commit set
# as the phase-1 cap.
_cr_row() { # $1 = repo, $2 = commit, $3 = findings — a complete CR-CLI row
	mkdir -p "$1/.claude/logs"
	printf '{"ts":"2026-01-01T10:00:00Z","sha":"%s","findings":%s,"complete":true}\n' \
		"$(git -C "$1" rev-parse --short "$2")" "$3" >>"$1/.claude/logs/cr-local-review.jsonl"
}

@test "ship-pr-cycle: a CR-CLI run on an already-merged PR's commit is not this branch's phase-2 round" {
	review_base_fixture "$TEST_TMP/rb" || return 1
	local head
	head=$(git -C "$RB_REPO" rev-parse HEAD)
	mkdir -p "$RB_REPO/.claude/hooks" "$RB_REPO/.claude/.session-state/ship-cycle"
	# A fixed cap: the count is the subject.
	printf '#!/bin/sh\necho ROUNDS=3\n' >"$RB_REPO/.claude/hooks/phase1-scaler.sh"
	chmod +x "$RB_REPO/.claude/hooks/phase1-scaler.sh"
	printf '{"version":1,"stage":"phase2","branch":"feat/b","sha":"%s","history":[]}\n' "$head" \
		>"$RB_REPO/.claude/.session-state/ship-cycle/$head.json"
	_cr_row "$RB_REPO" "$RB_MB" 0
	_cr_row "$RB_REPO" HEAD 2
	run bash -c 'cd "$1" && bash "$2" status' _ "$RB_REPO" "$REPO_ROOT/scripts/ship-pr-cycle.sh"
	[ "$status" -eq 0 ] || {
		echo "ship-pr-cycle status failed: $output"
		return 1
	}
	case "$output" in *"P2 cap:      1/3"*) ;; *)
		echo "the merged PR's CR-CLI run was counted against this branch's phase-2 cap: $output"
		return 1
		;;
	esac
}

_clean_for_head() { # $1 = repo → cr_phase2_clean_for_sha on its HEAD, via the tree's lib
	run bash -c '. "$1" && cd "$2" && REPO_ROOT="$2" cr_phase2_clean_for_sha "$(git rev-parse HEAD)"' \
		_ "$TREE/_lib/cr-phase2-coverage.sh" "$1"
}

@test "cr-phase2-coverage: an already-merged PR's review cannot graduate this branch" {
	review_base_fixture "$TEST_TMP/rb" || return 1
	cp "$REPO_ROOT/_lib/cr-phase2-coverage.sh" "$TREE/_lib/" || return 1
	# HEAD has no review row of its own. The only complete one is on the
	# merged PR's squash commit, which a stale local main puts in range.
	_cr_row "$RB_REPO" "$RB_MB" 0
	_clean_for_head "$RB_REPO"
	[ "$status" -ne 0 ] || {
		echo "the merged PR's review graduated this unreviewed branch: $output"
		return 1
	}
	case "$output" in *GRADUATED*)
		echo "graduated via a commit that is not this branch's: $output"
		return 1
		;;
	esac
	# The control: a review of this branch's own commit still graduates the
	# fix commit on top of it.
	git -C "$RB_REPO" commit -q --allow-empty -m fix || return 1
	_cr_row "$RB_REPO" HEAD~1 0
	_clean_for_head "$RB_REPO"
	[ "$status" -eq 0 ] || {
		echo "this branch's own review no longer graduates its fix commit: $output"
		return 1
	}
	case "$output" in *"GRADUATED via branch ancestor"*) ;; *)
		echo "cleared without graduating: $output"
		return 1
		;;
	esac
}

@test "test-touched: the default base is the merge-base with origin/main, not a stale local main" {
	# After a squash merge + rebase onto origin/main, `main...HEAD` starts
	# at the stale local main and routes the suites of the merged PR's files.
	review_base_fixture "$TEST_TMP/rb" _lib/merged-lib.sh hooks/branch-hook.sh || return 1
	local w="$RB_REPO"
	# Test infrastructure stays UNTRACKED so it is never itself "touched".
	mkdir -p "$w/scripts" "$w/.claude/tests"
	cp "$REPO_ROOT/scripts/test-touched.sh" "$w/scripts/" || return 1
	cp "$REPO_ROOT/_lib/review-base.sh" "$w/_lib/" || return 1
	printf '#!/usr/bin/env bats\n# covers: _lib/merged-lib.sh\n@test "m" { true; }\n' >"$w/.claude/tests/merged.bats"
	printf '#!/usr/bin/env bats\n# covers: hooks/branch-hook.sh\n@test "b" { true; }\n' >"$w/.claude/tests/branch.bats"
	run env -u LIST_ONLY bash -c "cd '$w' && scripts/test-touched.sh --list"
	[ "$status" -eq 0 ] || {
		echo "test-touched failed: $output"
		return 1
	}
	case "$output" in
	*branch.bats*) ;;
	*)
		echo "this branch's suite did not route: $output"
		return 1
		;;
	esac
	case "$output" in
	*merged.bats*)
		echo "the suite of a file already squash-merged on origin/main routed: $output"
		return 1
		;;
	esac
}

# The three Phase 0.5 prefilters in the tree, with what they source, and a
# controlled PATH ($TEST_TMP/bin first) carrying jq, yq and git.
_prefilter_tree() {
	local f
	for f in phase0.5-copilot-prefilter.sh phase0.5-codex-prefilter.sh phase0.5-gemini-prefilter.sh; do
		cp "$REPO_ROOT/hooks/$f" "$TREE/hooks/" || return 1
	done
	for f in phase05-dedupe.sh phase05-auth-summary.sh; do
		cp "$REPO_ROOT/_lib/$f" "$TREE/_lib/" || return 1
	done
	# Sibling helpers the hooks preflight and pipe findings through.
	printf '#!/bin/bash\ncat\n' >"$TREE/hooks/phase1-dedup.sh" || return 1
	printf '#!/bin/bash\ncat\n' >"$TREE/hooks/phase0.5-dedupe-against-audit.sh" || return 1
	chmod +x "$TREE/hooks/phase1-dedup.sh" "$TREE/hooks/phase0.5-dedupe-against-audit.sh" || return 1
	mkdir -p "$TEST_TMP/bin" || return 1
	for f in jq yq git; do
		ln -sf "$(command -v "$f")" "$TEST_TMP/bin/$f" || return 1
	done
}

@test "phase0.5 prefilters: each diffs from the merge-base, not a stale local main" {
	# After a squash merge + rebase onto origin/main, `main..HEAD` carried
	# the merged PR's a.txt into the prompt alongside this branch's b.txt.
	review_base_fixture "$TEST_TMP/rb" || return 1
	_prefilter_tree || return 1
	local w="$RB_REPO" bin="$TEST_TMP/bin"
	mkdir -p "$w/.claude" "$w/.codex" "$w/.gemini" "$w/.claude/scripts/copilot"
	cp "$REPO_ROOT/.claude/review-config.yml" "$w/.claude/review-config.yml" || return 1
	printf '# stub codex config\n' >"$w/.codex/config.toml"
	printf '# stub deny policy\n' >"$w/.gemini/policy.toml"
	# Each CLI stub records the prompt it was handed, then answers [].
	cat >"$bin/codex" <<EOF
#!/bin/sh
out=""
while [ "\$#" -gt 0 ]; do
	case "\$1" in
	--output-last-message) out="\$2"; shift 2 ;;
	--) printf '%s' "\$2" >"$TEST_TMP/prompt-codex.txt"; shift 2 ;;
	*) shift ;;
	esac
done
[ -n "\$out" ] && echo "[]" >"\$out"
exit 0
EOF
	cat >"$bin/gemini" <<EOF
#!/bin/sh
printf '%s\n' "\$@" >"$TEST_TMP/prompt-gemini.txt"
echo "[]"
EOF
	cat >"$w/.claude/scripts/copilot/try-free.sh" <<EOF
#!/bin/bash
printf '%s' "\$1" >"$TEST_TMP/prompt-copilot.txt"
echo "[]"
EOF
	# macOS ships no `timeout`; drop the duration and exec the command.
	printf '#!/bin/sh\nshift\nexec "$@"\n' >"$bin/timeout"
	chmod +x "$bin/codex" "$bin/gemini" "$bin/timeout" "$w/.claude/scripts/copilot/try-free.sh"
	printf '#!/bin/sh\necho code-reviewer\n' >"$TREE/hooks/list-phase1-agents.sh"
	chmod +x "$TREE/hooks/list-phase1-agents.sh"
	local cli prompt
	for cli in copilot codex gemini; do
		run bash -c "cd '$w' && PATH='$bin:/usr/bin:/bin' bash '$TREE/hooks/phase0.5-$cli-prefilter.sh'"
		[ "$status" -eq 0 ] || {
			echo "$cli prefilter failed: $output"
			return 1
		}
		prompt=$(cat "$TEST_TMP/prompt-$cli.txt") || return 1
		case "$prompt" in
		*b.txt*) ;;
		*)
			echo "$cli: this branch's b.txt is missing from the prompt"
			return 1
			;;
		esac
		case "$prompt" in
		*a.txt*)
			echo "$cli: a.txt, already squash-merged on origin/main, was sent for review"
			return 1
			;;
		esac
	done
}
