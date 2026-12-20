#!/usr/bin/env bats
# covers: scripts/ship-pr-cycle.sh
#
# (#2700) The cr-in-ci-wait stage maps watch-until-done.sh's exit codes onto
# the orchestrator's own (0 advanced · 1 gate refused · 2 could not proceed).
# The watcher's new rc 4 means CodeRabbit rate-limited the PR's head and will
# not review it, now or when its wait ends. The stage must hold there and say
# what comes next, not advance to auto-triage on a review that never ran, and
# not leak an rc outside its own contract.
#
# Drives `ship-pr-cycle.sh next` in a scratch repo with a PATH-stubbed gh. The
# watcher is a stub too: the repo's .claude/scripts/ copy is what
# _shipcycle_resolve picks first, so the stage runs it in place of the real one.
# shellcheck disable=SC2030,SC2031

load ../assert

setup() {
	REPO_ROOT="${BATS_TEST_DIRNAME}/../../.."
	SCRIPT="${REPO_ROOT}/scripts/ship-pr-cycle.sh"
	TEST_TMP=$(mktemp -d -t ship-crwait.XXXXXX) || return 1
	(
		set -e
		cd "$TEST_TMP"
		git init -q -b fix/v0.0.1/1-x
		git -c user.email=t@t -c user.name=t commit --allow-empty -q -m init
		mkdir -p .claude/scripts/cr bin
	) || return 1
	ROOT=$(cd "$TEST_TMP" && git rev-parse --show-toplevel)
	SHA=$(cd "$TEST_TMP" && git rev-parse HEAD)
	STATE_DIR="$ROOT/.claude/.session-state/ship-cycle"
	mkdir -p "$STATE_DIR"
	# The stage looks the PR up with `gh pr list --head <branch> --json number`.
	cat >"$TEST_TMP/bin/gh" <<'STUB'
#!/usr/bin/env bash
case "$1 $2" in
"pr list") printf '%s\n' '[{"number":123}]' ;;
*) exit 0 ;;
esac
STUB
	cat >"$TEST_TMP/.claude/scripts/cr/watch-until-done.sh" <<'STUB'
#!/usr/bin/env bash
echo "stub watcher for PR #$1"
exit "${STUB_WATCH_RC:-0}"
STUB
	chmod +x "$TEST_TMP/bin/gh" "$TEST_TMP/.claude/scripts/cr/watch-until-done.sh"
	export PATH="$TEST_TMP/bin:$PATH"
	printf '{"version":1,"stage":"cr-in-ci-wait","branch":"fix/v0.0.1/1-x","sha":"%s","history":[]}\n' \
		"$SHA" >"$STATE_DIR/$SHA.json"
}

teardown() {
	cd /tmp 2>/dev/null || true
	case "${TEST_TMP:-}" in
	*/ship-crwait.*) rm -rf "$TEST_TMP" ;;
	esac
	return 0
}

_cur_stage() { jq -r '.stage' "$STATE_DIR/$SHA.json"; }

@test "cr-in-ci-wait: a rate-limited head (watcher rc 4) holds the stage with the next step, rc 1 (#2700)" {
	cd "$TEST_TMP" || return 1
	STUB_WATCH_RC=4 run "$SCRIPT" next
	[ "$status" -eq 1 ] || {
		echo "status $status: $output"
		return 1
	}
	assert_output_contains "stub watcher for PR #123" || return 1
	assert_output_contains "CodeRabbit rate-limited PR #123's head; no review is coming for it" || return 1
	assert_output_contains "push the next commit" || return 1
	[ "$(_cur_stage)" = cr-in-ci-wait ]
}

@test "cr-in-ci-wait: a CodeRabbit pass (watcher rc 0) still advances to auto-triage" {
	cd "$TEST_TMP" || return 1
	STUB_WATCH_RC=0 run "$SCRIPT" next
	[ "$status" -eq 0 ] || {
		echo "status $status: $output"
		return 1
	}
	assert_output_contains "CR-in-CI passed; advanced to auto-triage" || return 1
	[ "$(_cur_stage)" = auto-triage ]
}

@test "cr-in-ci-wait: a watch timeout (watcher rc 2) still returns 2 and holds" {
	cd "$TEST_TMP" || return 1
	STUB_WATCH_RC=2 run "$SCRIPT" next
	[ "$status" -eq 2 ] || {
		echo "status $status: $output"
		return 1
	}
	# The watcher ran and its rc 2 is what held the stage, not an earlier failure.
	assert_output_contains "stub watcher for PR #123" || return 1
	assert_output_contains "watch-until-done.sh exited rc=2" || return 1
	[ "$(_cur_stage)" = cr-in-ci-wait ]
}
