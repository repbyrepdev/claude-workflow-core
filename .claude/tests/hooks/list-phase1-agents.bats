#!/usr/bin/env bats
# covers: hooks/list-phase1-agents.sh
#
# list-phase1-agents.sh turns .claude/review-config.yml into the Phase 1 agent
# list for the current diff (`<base>..HEAD`), or every agent with `--all`.
# The rc contract its header documents is what callers gate on:
#   0 — listed 1+ agents
#   1 — listed 0 agents (legitimate empty match) OR review-config.yml missing
#   2 — yq missing, or the base ref does not exist (tooling broken)
#
# Hermetic: a throwaway git repo with its own review-config.yml. The REAL
# hook runs, so its config resolution (consumer copy wins) is exercised too.

setup() {
	HOOK="${BATS_TEST_DIRNAME}/../../../hooks/list-phase1-agents.sh"
	[ -f "$HOOK" ] || return 1
	# A hard dependency of the hook (rc 2 without it), so a precondition here
	# rather than a skip that would read as a pass.
	command -v yq >/dev/null || return 1
	TEST_TMP=$(mktemp -d -t list-p1-agents.XXXXXX) || return 1
	W="$TEST_TMP/repo"
	mkdir -p "$W/.claude" || return 1
	cat >"$W/.claude/review-config.yml" <<'YAML'
agents:
  shell-agent:
    required_extensions: [.sh]
  py-agent:
    required_extensions: [.py]
  docs-agent:
    required_paths: ["docs/*"]
YAML
	(
		cd "$W" || exit 1
		git init -q -b main
		git config user.email t@t
		git config user.name t
		git add -A
		git commit -q -m base
	) || return 1
}

teardown() {
	cd /tmp 2>/dev/null || true
	if [ -n "${TEST_TMP:-}" ] && [ -d "$TEST_TMP" ] && [[ $TEST_TMP == */list-p1-agents.* ]]; then
		rm -rf "$TEST_TMP"
	fi
}

_commit_on_branch() { # $@ = paths to create and commit on a work branch
	(
		cd "$W" || exit 1
		git checkout -q -b work
		for p in "$@"; do
			mkdir -p "$(dirname "$p")"
			echo x >"$p"
		done
		git add -A
		git commit -q -m change
	)
}

@test "--all lists every configured agent (rc 0)" {
	cd "$W" || return 1
	run "$HOOK" --all
	[ "$status" -eq 0 ] || return 1
	[ "$(printf '%s\n' "$output" | sort | tr '\n' ' ')" = "docs-agent py-agent shell-agent " ]
}

@test "diff filter: only agents whose extensions or paths match the diff are listed" {
	_commit_on_branch tool.sh docs/guide.md || return 1
	cd "$W" || return 1
	run "$HOOK" main
	[ "$status" -eq 0 ] || return 1
	[ "$(printf '%s\n' "$output" | sort | tr '\n' ' ')" = "docs-agent shell-agent " ]
}

@test "an extension matches as a literal suffix (.sh does not match foosh)" {
	_commit_on_branch foosh || return 1
	cd "$W" || return 1
	run "$HOOK" main
	# No agent matches, which is the legitimate empty result.
	[ "$status" -eq 1 ]
}

@test "empty diff → rc 1 (no agents, not a tooling failure)" {
	cd "$W" || return 1
	run "$HOOK" main
	[ "$status" -eq 1 ]
}

@test "unknown base ref → rc 2 (not a silent empty list)" {
	cd "$W" || return 1
	run "$HOOK" no-such-base
	[ "$status" -eq 2 ] || return 1
	[[ $output == *"base ref 'no-such-base' does not exist"* ]]
}

@test "missing review-config.yml → rc 1 with the path named" {
	cd "$W" || return 1
	rm .claude/review-config.yml
	run "$HOOK" --all
	[ "$status" -eq 1 ] || return 1
	[[ $output == *"review-config.yml missing"* ]]
}
