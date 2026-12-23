#!/usr/bin/env bats
# covers: .github/workflows/settings-check.yml
#
# (#2720) The weekly run's own script, as GitHub would run it: in the plugin,
# which has the check beside it, and in a consumer, which gets it from the
# plugin release that it is pinned to.

load ../assert

setup() {
	WORKFLOW="$BATS_TEST_DIRNAME/../../../.github/workflows/settings-check.yml"
	yq -r '.jobs.required-checks.steps[] | select(.run) | .run' "$WORKFLOW" >"$BATS_TEST_TMPDIR/step.sh"
	export RUNNER_TEMP="$BATS_TEST_TMPDIR/temp" PLUGIN="$BATS_TEST_TMPDIR/claude-workflow-core"
	mkdir -p "$RUNNER_TEMP" "$PLUGIN/scripts" "$BATS_TEST_TMPDIR/consumer"
	cd "$PLUGIN" || return 1
	git init -q .
	release v1
	release v2
	release v3
}

# A release of the plugin, whose check says which one it is.
release() {
	echo "echo \"check of $1 in \$PWD: \$*\"" >scripts/apply-branch-protection.sh
	git add -A
	git -c user.name=t -c user.email=t@t -c commit.gpgsign=false commit -qm "$1"
	git tag "$1"
}

@test "in the plugin it runs the check of this commit" {
	run bash "$BATS_TEST_TMPDIR/step.sh"
	[ "$status" -eq 0 ]
	[ "$output" = "check of v3 in $PWD: --check --issue" ]
}

@test "in a consumer it runs the check of the pinned release, there" {
	cd "$BATS_TEST_TMPDIR/consumer" || return 1
	cat >.pre-commit-config.yaml <<-EOF
		repos:
		  - repo: https://github.com/koalaman/shellcheck-precommit
		    rev: v9
		  - repo: $PLUGIN
		    rev: v2
	EOF
	run bash "$BATS_TEST_TMPDIR/step.sh"
	[ "$status" -eq 0 ]
	assert_output_contains "check of v2 in $PWD: --check --issue"
	# By commit, and with .git behind the name.
	rm -rf "$RUNNER_TEMP/plugin"
	printf 'repos:\n  - repo: %s.git\n    rev: %s\n' "$PLUGIN" "$(git -C "$PLUGIN" rev-parse v1)" >.pre-commit-config.yaml
	run bash "$BATS_TEST_TMPDIR/step.sh"
	assert_output_contains "check of v1 in $PWD: --check --issue"
}

@test "a pin it cannot find fails the run" {
	cd "$BATS_TEST_TMPDIR/consumer" || return 1
	echo 'repos: []' >.pre-commit-config.yaml
	run bash "$BATS_TEST_TMPDIR/step.sh"
	[ "$status" -ne 0 ]
	assert_output_lacks "check of"
}

@test "it runs every week, and may write issues and nothing else" {
	[ "$(yq -r '.on.schedule[].cron' "$WORKFLOW")" = "20 10 * * 1" ]
	[ "$(yq -o=json -I=0 .permissions "$WORKFLOW")" = '{"contents":"read","issues":"write"}' ]
	[ "$(yq '.jobs[] | has("permissions")' "$WORKFLOW")" = "false" ]
}
