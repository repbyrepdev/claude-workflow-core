#!/usr/bin/env bats
# covers: scripts/maintain/log-retention.sh
#
# What is older than its days goes, and nothing else does.

load ../assert

setup() {
	SCRIPT=$(cd "$BATS_TEST_DIRNAME/../../.." && pwd)/scripts/maintain/log-retention.sh
	# Inside `git commit`, a hook's GIT_DIR would name the real repository, and
	# its logs would be pruned.
	local git_env
	git_env=$(git rev-parse --local-env-vars) || return 1
	[ -n "$git_env" ] || return 1
	# shellcheck disable=SC2086 # one variable name per word
	unset $git_env
	LOG=.claude/logs/a.jsonl
	RUNS=.claude/logs/runs
	mkdir -p "$BATS_TEST_TMPDIR/repo/$RUNS"
	cd "$BATS_TEST_TMPDIR/repo" || return 1
	git init -q
	cat >.claude/log-retention.yml <<-EOF
		retention:
		  - path: $LOG
		    format: jsonl
		    retention_days: 30
		  - path: $RUNS
		    format: json
		    retention_days: 30
	EOF
	local old=2001-01-01T00:00:00Z new
	new=$(date -u +%Y-%m-%dT%H:%M:%SZ)
	printf '{"ts":"%s","n":1}\n{"ts":"%s","n":2}\n' "$old" "$new" >"$LOG"
	echo "{\"ts\":\"$old\"}" >"$RUNS/old.json"
	echo "{\"ts\":\"$new\"}" >"$RUNS/new.json"
	echo '{}' >"$RUNS/undated.json"
}

@test "old entries go; young ones and files without a date stay" {
	run "$SCRIPT"
	[ "$status" -eq 0 ] || return 1
	assert_output_contains "$LOG: 2 → 1 (1 pruned)" || return 1
	assert_output_contains "$RUNS: 1 kept, 1 pruned, 1 skipped (no-ts)" || return 1
	assert_output_lacks "(dry-run)" || return 1
	[ "$(jq -c .n "$LOG")" = 2 ] || return 1
	[ "$(ls "$RUNS")" = "new.json
undated.json" ]
}

@test "--dry-run counts them and changes nothing" {
	run "$SCRIPT" --dry-run
	[ "$status" -eq 0 ] || return 1
	assert_output_contains "2 → 1 (1 pruned)" || return 1
	assert_output_contains "1 kept, 1 pruned, 1 skipped (no-ts) (dry-run)" || return 1
	[ "$(wc -l <"$LOG")" -eq 2 ] || return 1
	[ -f "$RUNS/old.json" ]
}

@test "without a date to compare with nothing goes, and the run fails" {
	mkdir "$BATS_TEST_TMPDIR/bin"
	printf '#!/bin/bash\nexit 1\n' >"$BATS_TEST_TMPDIR/bin/date"
	chmod +x "$BATS_TEST_TMPDIR/bin/date"
	PATH="$BATS_TEST_TMPDIR/bin:$PATH" run "$SCRIPT"
	[ "$status" -eq 1 ] || return 1
	assert_output_contains "/$LOG (date tool variant?)" || return 1
	assert_output_contains "/$RUNS (date tool variant?)" || return 1
	[ "$(wc -l <"$LOG")" -eq 2 ] || return 1
	[ -f "$RUNS/old.json" ]
}

@test "a log with a broken line stays whole, and the next entry is still pruned" {
	echo 'not json' >>"$LOG"
	run "$SCRIPT"
	[ "$status" -eq 1 ] || return 1
	assert_output_contains "jq prune failed for" || return 1
	[ "$(wc -l <"$LOG")" -eq 3 ] || return 1
	[ ! -e "$RUNS/old.json" ]
}
