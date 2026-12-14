#!/usr/bin/env bats
# covers: hooks/list-phase1-agents.sh hooks/list-agent-files.sh hooks/_phase1-collect-logs.sh hooks/lint-gate-bash.sh hooks/phase1-scaler.sh _lib/review-base.sh
#
# (#2665) The Phase 1 scope helpers took a base NAME (default `main`) and
# diffed against the local tip of it. After a squash merge + rebase onto
# origin/main, local main is stale, so each of them pulled the merged PR's
# files into this branch's scope:
#   list-phase1-agents.sh   expected agents for files the branch never touched
#   list-agent-files.sh     per-agent file lists (cache keys) likewise
#   _phase1-collect-logs.sh review logs of commits that are already on main
#   lint-gate-bash.sh       refused commits over lint in already-merged files
#   phase1-scaler.sh        raised the sensitive-path floor for a merged PR's
#                           compose file
# They now resolve the base through _lib/review-base.sh (SSOT): the merge-base
# with origin/<base> when it exists.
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
