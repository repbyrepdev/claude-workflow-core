#!/usr/bin/env bats
# covers: hooks/session-start-report.sh
# A new session is told what the push gate will ask for, by the gate's own
# function (#2717), what failed, and what is new (#2726).

load ../assert
load ../gh-stub
load ../review-base-fixture
load ../branch-review-fixture

setup() {
	branch_review_setup
	git branch -qD feat/a # a leftover is reported
	HOOK=$(cd "$BATS_TEST_DIRNAME/../../../hooks" && pwd)/session-start-report.sh
	SEEN=.claude/.session-state/start-notes
	mkdir .claude
	# GitHub answers with what a test puts into these files, and not without.
	export ISSUES="$BATS_TEST_TMPDIR/issues.json" WORKFLOWS="$BATS_TEST_TMPDIR/workflows.json"
	gh_stub "$BATS_TEST_TMPDIR" <<'SH'
case "$1 $2" in
"issue list") [ ! -e "$ISSUES" ] || say "$(cat "$ISSUES")" ;;
"workflow list") [ ! -e "$WORKFLOWS" ] || say "$(cat "$WORKFLOWS")" ;;
esac
SH
	unset MEMORY_DIR
}

# The text the session is given. $1 is the hook to run; the default is the
# plugin's.
report() {
	run bash -c 'set -o pipefail; bash "$1" </dev/null 2>/dev/null | jq -r .hookSpecificOutput.additionalContext' _ "${1:-$HOOK}"
	[ "$status" -eq 0 ]
	# It got as far as saying something, so silence about the branch means that.
	assert_output_contains "Meta-learning status"
}

# Wants each text at two starts in a row. A note is left out of the second one,
# so this holds only for an alert.
assert_at_every_start() {
	local text
	for _ in 1 2; do
		report
		for text in "$@"; do assert_output_contains "$text"; done
	done
}

# A branch that may be pushed, and a GitHub without issues: nothing to say.
all_well() {
	branch_review_reviewed
	echo '[]' >"$ISSUES"
	silent
}

silent() {
	run bash "$HOOK" </dev/null
	[ "$status" -eq 0 ] && [ -z "$output" ]
}

# Makes the file so many minutes old.
aged() {
	touch -t "$(date -v-"$2"M +%Y%m%d%H%M 2>/dev/null || date -d "$2 minutes ago" +%Y%m%d%H%M)" "$1"
}

@test "an unreviewed branch is named, with the command that comes next" {
	assert_at_every_start "Before the next push: feat/b has not been reviewed. Run: bash " \
		"/skills/ship-pr-cycle/run.sh start"
}

@test "open blockers are listed" {
	branch_review_reviewed '[{"n": 1, "level": "blocker", "path": "b.sh", "line": "3", "text": "It breaks.", "state": "open"}]'
	report
	assert_output_contains "Before the next push: The review of feat/b has open blockers:"
	assert_output_contains "1  b.sh:3  It breaks."
}

@test "a branch that may be pushed is not mentioned" {
	branch_review_reviewed
	report
	assert_output_lacks "Before the next push"
}

@test "main and a detached HEAD are not asked about" {
	git checkout -q --detach
	report
	assert_output_lacks "Before the next push"
	git checkout -q main
	report
	assert_output_lacks "Before the next push"
}

@test "a consumer's copy, started by a relative path from a folder below, finds its library" {
	mkdir -p .claude/hooks sub
	cp "$HOOK" "${HOOK%/*}/_lib.sh" .claude/hooks/
	cp -R "$BATS_TEST_DIRNAME/../../../_lib" .claude/_lib
	cd sub
	report ../.claude/hooks/session-start-report.sh
	assert_output_contains "Before the next push: feat/b has not been reviewed."
}

@test "skips that have become the routine are counted by gate" {
	branch_review_reviewed
	mkdir -p .claude/logs
	local i ts
	ts=$(date -u +%Y-%m-%dT%H:%M:%SZ)
	for i in pre-push pre-push approval pre-push; do
		printf '{"ts":"%s","gate":"%s"}\n' "$ts" "$i" >>.claude/logs/pipeline-skip.jsonl
	done
	assert_at_every_start "PIPELINE_GATE_SKIP used 4 time(s) today (approval=1, pre-push=3)" \
		"Find out why the gate keeps refusing"
}

@test "a note is shown once, and again when it changes or after a week (#2726)" {
	all_well
	mkdir .claude/retro-drafts
	touch .claude/retro-drafts/one.md
	report
	assert_output_contains "• 1 unfollowed /retro draft"
	report
	[ "$output" = "📊 Meta-learning status: nothing new. As before: retro drafts. In full: bash $HOOK --all" ]
	touch .claude/retro-drafts/two.md
	report
	assert_output_contains "• 2 unfollowed /retro draft"
	awk -F '\t' -v OFS='\t' '{ $1 -= 604801; print }' "$SEEN" >aged && mv aged "$SEEN"
	report
	assert_output_contains "• 2 unfollowed /retro draft"
	# The old entries went.
	[ "$(wc -l <"$SEEN")" -eq 1 ]
}

@test "beside something new, what is as before is named in one line (#2726)" {
	all_well
	mkdir .claude/retro-drafts scripts
	touch .claude/retro-drafts/one.md
	report
	printf '#!/bin/sh\necho "one consumer is behind"\nexit 1\n' >scripts/cascade-status.sh
	chmod +x scripts/cascade-status.sh
	report
	assert_output_contains "• one consumer is behind"
	assert_output_contains "• As before: retro drafts. In full:"
	assert_output_lacks "unfollowed"
}

@test "--all shows every note as text, and leaves the memory alone (#2726)" {
	all_well
	mkdir .claude/retro-drafts
	touch .claude/retro-drafts/one.md
	run bash "$HOOK" --all
	[ "$status" -eq 0 ]
	[ "$output" = "• 1 unfollowed /retro draft(s) in .claude/retro-drafts/" ]
	[ ! -e "$SEEN" ]
	report
	run bash "$HOOK" --all
	[ "$status" -eq 0 ]
	assert_output_contains "unfollowed"
}

@test "a worktree is not told again what the main checkout was told (#2726)" {
	all_well
	echo '[{"number": 5, "title": "x", "labels": [{"name": "bug"}], "body": ""},
		{"number": 6, "title": "y", "labels": [{"name": "priority:p1"}], "body": ""}]' >"$ISSUES"
	report
	assert_output_contains "• Open issues without a priority label: 5"
	git worktree add -q --detach "$BATS_TEST_TMPDIR/wt"
	mkdir "$BATS_TEST_TMPDIR/wt/.claude"
	cd "$BATS_TEST_TMPDIR/wt"
	report
	assert_output_contains "nothing new. As before: issues without a priority."
	[ ! -e .claude/.session-state ]
}

@test "what failed is shown at every start (#2726)" {
	all_well
	local i
	for i in 1 0 0 0 0 0 0 0 0 0; do
		printf '{"hook": "guard.sh", "exit": %s}\n{"hook": "bad.sh", "exit": 1}\n' "$i" >>.claude/hook-runs.jsonl
	done
	mkdir .claude/hooks
	printf '#!/bin/sh\necho "• 2 containers drifted"\nexit "$DRIFT"\n' >.claude/hooks/check-deploy-drift.sh
	chmod +x .claude/hooks/check-deploy-drift.sh
	rm "$ISSUES"
	export DRIFT=1
	assert_at_every_start "of their last runs: bad.sh 10/10" "• 2 containers drifted" \
		"GitHub did not answer: open issues"
	assert_output_lacks "guard.sh"
	DRIFT=2 assert_at_every_start "Deploy drift is unchecked"
	DRIFT=137 assert_at_every_start "crashed (rc=137): • 2 containers drifted"
	rm .claude/hook-runs.jsonl
	echo '[]' >"$ISSUES"
	DRIFT=0
	silent
}

@test "the nightly run is judged by its own log (#2726)" {
	all_well
	mkdir maintain-logs
	# Of another job, and newer than all below.
	echo 'nothing to do' >maintain-logs/other.log
	touch -t 209901010000 maintain-logs/other.log
	assert_at_every_start "no log of a nightly run"
	cat >maintain-logs/launchd.out.log <<-'EOF'
		=== PHASE 1: BACKUP ===
		[Tue] Maintenance complete with 3 ERRORS
		=== PHASE 1: BACKUP ===
		[Wed] Maintenance complete — no changes
	EOF
	silent
	printf '=== PHASE 1: BACKUP ===\n[Thu] Maintenance complete with 2 ERRORS\n===\n' >>maintain-logs/launchd.out.log
	assert_at_every_start "The last nightly run: Maintenance complete with 2 ERRORS ("
	# At work, and then stopped half way.
	echo '=== PHASE 1: BACKUP ===' >>maintain-logs/launchd.out.log
	silent
	aged maintain-logs/launchd.out.log 90
	assert_at_every_start "The last nightly run stopped before its end"
	aged maintain-logs/launchd.out.log 3000
	assert_at_every_start "wrote nothing for more than 48 hours"
	# The newest log is the one that counts.
	echo '[Fri] Maintenance complete — no changes' >maintain-logs/2026-01-02.log
	silent
}

@test "what waits for a yes is read from Renovate's dashboard, by its title (#2726)" {
	all_well
	dashboard() {
		jq -n --arg title "$1" --arg body "$2" '[{number: 24, title: $title, labels: [{name: "priority:p2"}], body: $body}]' >"$ISSUES"
	}
	local rest=$'\n\n## Open\n\n - [ ] <!-- rebase-branch=b -->two\n'
	dashboard "Dependency Dashboard" "It lists updates.$rest"
	silent
	dashboard "Another issue" $'## Pending Approval\n\n - [ ] one'
	silent
	dashboard "Dependency Dashboard" $'It lists updates.\n\n## Pending Approval\n\n - [ ] <!-- approve-branch=a -->one'"$rest"
	report
	assert_output_contains "• Updates that wait for a yes: 1 on #24, the Dependency Dashboard"
	report
	assert_output_contains "nothing new. As before: updates to approve."
	# The same number of them, and yet news.
	dashboard "Dependency Dashboard" $'It lists updates.\n\n## Pending Approval\n\n - [ ] <!-- approve-branch=c -->three'"$rest"
	report
	assert_output_contains "• Updates that wait for a yes: 1 on #24"
}

@test "with the repository's own label rules, what breaks them is said, and an automatic issue is left out (#2738)" {
	all_well
	mkdir -p .github
	cat >.github/label-rules.yml <<'EOF'
schema_version: 1
groups:
  type:
    labels: [bug, enhancement]
  priority:
    prefix: "priority:"
automatic: [dashboard]
EOF
	# The dashboard has no priority and never will; #7 keeps the rules.
	local rest='{"number": 24, "title": "A dashboard", "labels": [{"name": "dashboard"}], "body": ""},
		{"number": 7, "title": "z", "labels": [{"name": "bug"}, {"name": "priority:p1"}], "body": ""}'
	echo "[$rest]" >"$ISSUES"
	silent
	echo "[$rest,"'{"number": 5, "title": "x", "labels": [{"name": "bug"}], "body": ""},
		{"number": 6, "title": "y", "labels": [{"name": "bug"}, {"name": "enhancement"}, {"name": "priority:p1"}], "body": ""}]' >"$ISSUES"
	report
	assert_output_contains "• Open issues that break .github/label-rules.yml: #5 (no priority), #6 (2 type labels)"
	assert_output_lacks "#24"
	assert_output_lacks "#7"
	assert_output_lacks "without a priority"
	report
	assert_output_contains "nothing new. As before: label rules."
	# One issue fewer is news.
	echo "[$rest,"'{"number": 5, "title": "x", "labels": [{"name": "bug"}], "body": ""}]' >"$ISSUES"
	report
	assert_output_contains "• Open issues that break .github/label-rules.yml: #5 (no priority)"
	assert_output_lacks "#6"
}

@test "the note of the label rules names ten issues and counts the rest (#2738)" {
	# A hook's text is cut off past 10,000 characters, and a repository can
	# have hundreds of open issues.
	all_well
	mkdir -p .github
	printf 'schema_version: 1\ngroups:\n  priority:\n    prefix: "priority:"\n' >.github/label-rules.yml
	jq -n '[range(1; 301) | {number: ., title: "t", labels: [], body: ""}]' >"$ISSUES"
	report
	assert_output_contains "• Open issues that break .github/label-rules.yml: #1 (no priority), #2 (no priority), "
	assert_output_contains "#10 (no priority), and 290 more"
	assert_output_lacks "#11 "
	[ "${#output}" -lt 3000 ]
}

@test "a consumer's copy finds the label rules through the library beside it, with no scripts folder (#2738)" {
	# A consumer has .claude/hooks and .claude/_lib, and none of the plugin's
	# scripts/. The rules must be read there too, or the old note comes back
	# and names the dashboard at every start.
	all_well
	mkdir -p .claude/hooks .github
	cp "$HOOK" "${HOOK%/*}/_lib.sh" .claude/hooks/
	cp -R "$BATS_TEST_DIRNAME/../../../_lib" .claude/_lib
	printf 'schema_version: 1\ngroups:\n  priority:\n    prefix: "priority:"\nautomatic: [dashboard]\n' >.github/label-rules.yml
	echo '[{"number": 24, "title": "A dashboard", "labels": [{"name": "dashboard"}], "body": ""},
		{"number": 5, "title": "x", "labels": [{"name": "bug"}], "body": ""}]' >"$ISSUES"
	report .claude/hooks/session-start-report.sh
	assert_output_contains "• Open issues that break .github/label-rules.yml: #5 (no priority)"
	assert_output_lacks "#24"
	assert_output_lacks "without a priority"
}

@test "a rule file that can't be read is said at every start, and the priority note is not used in its place (#2738)" {
	all_well
	mkdir -p .github
	printf 'schema_version: 7\n' >.github/label-rules.yml
	echo '[{"number": 5, "title": "x", "labels": [{"name": "bug"}], "body": ""}]' >"$ISSUES"
	assert_at_every_start "The open issues could not be checked against .github/label-rules.yml: "
	# With the file, and what is wrong in it.
	assert_output_contains ".github/label-rules.yml: schema_version is not 1"
	assert_output_lacks "without a priority"
	# A label list that is none is said as that, and not as GitHub's doing.
	printf 'schema_version: 1\ngroups:\n  priority:\n    prefix: "priority:"\n' >.github/label-rules.yml
	echo '[{"color": "ffffff"}]' >.github/labels.yml
	report
	assert_output_contains ".github/labels.yml is not a list of labels that each have a name"
	assert_output_lacks "GitHub's list"
	# And GitHub's list, when that is what can't be read: an issue without its
	# number. (An answer that is no list at all is "GitHub did not answer".)
	rm .github/labels.yml
	echo '[{"title": "x", "labels": [], "body": ""}]' >"$ISSUES"
	report
	assert_output_contains "GitHub's list of the open issues is not one that the check can read"
}

@test "a job that is off on GitHub is overdue once it had no good run in time (#2726)" {
	all_well
	local job last=.claude/local-backups/.last-run
	mkdir -p .github/workflows "$last"
	for job in 'daily:0 5 * * *' 'weekly:0 5 * * 0' 'monthly:0 5 1 * *' 'quarterly:0 5 1 1,4,7,10 *' \
		'steps:0 5 1 */3 *' 'hostile:0 5 1 */x[$(touch${IFS}ran)] *' 'on-github:0 5 * * *'; do
		printf 'on:\n  schedule:\n    - cron: "%s"\n' "${job#*:}" >".github/workflows/${job%%:*}.yml"
	done
	echo 'on: push' >.github/workflows/push.yml
	printf '{"path": ".github/workflows/%s.yml", "state": "%s"}\n' daily disabled_manually weekly disabled_manually \
		monthly disabled_manually quarterly disabled_manually steps disabled_manually push disabled_manually \
		gone disabled_manually hostile disabled_manually on-github active |
		jq -s . >"$WORKFLOWS"
	touch "$last/daily.ts" "$last/weekly.ts" "$last/monthly.ts" "$last/quarterly.ts" "$last/steps.ts" "$last/hostile.ts"
	aged "$last/daily.ts" 1500
	aged "$last/weekly.ts" $((7 * 1440))
	aged "$last/monthly.ts" $((31 * 1440))
	aged "$last/quarterly.ts" $((92 * 1440))
	aged "$last/steps.ts" $((92 * 1440))
	silent
	[ ! -e ran ]
	aged "$last/steps.ts" $((94 * 1440))
	aged "$last/weekly.ts" $((8 * 1440))
	rm "$last/daily.ts"
	report
	assert_output_contains "without a good run in time: daily (never), weekly ($(date -r "$last/weekly.ts" +%F)), steps ("
	echo 'on: [' >.github/workflows/push.yml
	assert_at_every_start "yq could not read the schedule in: .github/workflows/push.yml"
	# None is off, or nobody can tell.
	echo '[]' >"$WORKFLOWS"
	silent
	rm "$WORKFLOWS"
	assert_at_every_start "GitHub did not answer: the scheduled jobs of this machine are unchecked"
}

@test "the memory files of this repository are counted (#2726)" {
	all_well
	local i dir
	mkdir -p "$HOME/.claude/projects/-other/memory"
	dir="$HOME/.claude/projects/$(pwd -P | sed 's/[^A-Za-z0-9]/-/g')/memory"
	mkdir -p "$dir"
	for i in $(seq 1 26); do touch "$dir/$i.md" "$HOME/.claude/projects/-other/memory/$i.md"; done
	report
	assert_output_contains "• 26 memory files in $dir (threshold 25)"
	rm "$dir/26.md"
	silent
}

@test "leftovers of the main checkout: branches, tags and changes on main" {
	all_well
	git branch old/one
	git tag v0.0.1
	report
	assert_output_contains "• Local branches that no worktree uses: 1, 0 of them deleted on GitHub: old/one"
	assert_output_contains "• Tags that only this checkout or only GitHub has: v0.0.1"
	git push -q origin v0.0.1
	git branch -qD old/one
	silent
	echo .claude/ >>.git/info/exclude
	git checkout -q main
	git branch -qD feat/b
	silent
	touch left.txt
	report
	assert_output_contains "• Uncommitted changes on main: left.txt"
	git remote set-url origin "$BATS_TEST_TMPDIR/gone"
	assert_at_every_start "git got no answer from origin"
}

@test "a weekly test run that stopped coming is shown, and counted from the main checkout (#2726)" {
	all_well
	mkdir -p .claude/logs
	jq -nc '{ts: (now - 15 * 86400 | todateiso8601), baseline: true}, {ts: (now | todateiso8601), baseline: false}' \
		>.claude/logs/bats-run.jsonl
	git worktree add -q --detach "$BATS_TEST_TMPDIR/wt"
	mkdir "$BATS_TEST_TMPDIR/wt/.claude"
	cd "$BATS_TEST_TMPDIR/wt"
	assert_at_every_start "• The weekly run of all tests is 15 days old"
	jq -nc '{ts: (now - 13 * 86400 | todateiso8601), baseline: true}' >>"$RB_REPO/.claude/logs/bats-run.jsonl"
	silent
}

@test "a check of the consumers that failed is shown at every start, and what it found once (#2726)" {
	all_well
	mkdir scripts
	printf '#!/bin/sh\necho "one consumer could not be read: unreliable"\nexit "$ENDS"\n' >scripts/cascade-status.sh
	chmod +x scripts/cascade-status.sh
	export ENDS=2
	assert_at_every_start "• The check of the consumers failed (rc=2): one consumer could not be read"
	ENDS=1
	report
	assert_output_contains "• one consumer could not be read: unreliable"
	report
	assert_output_contains "nothing new. As before: consumers."
}

@test "the git hook that releases the plugin after a merge is checked by the main checkout's script (#2725)" {
	all_well
	mkdir scripts
	printf '#!/bin/sh\n[ "$*" = --check ] || exit 9\nexit "$GIT_HOOK"\n' >scripts/install-plugin-git-hooks.sh
	chmod +x scripts/install-plugin-git-hooks.sh
	export GIT_HOOK
	for GIT_HOOK in 1 2; do
		assert_at_every_start "• The git hook that releases this plugin after a merge is missing or out of date" \
			"Run $(pwd -P)/scripts/install-plugin-git-hooks.sh"
	done
	GIT_HOOK=0
	silent
	# A worktree can have another version of the script. It is not asked.
	git worktree add -q --detach "$BATS_TEST_TMPDIR/wt"
	mkdir "$BATS_TEST_TMPDIR/wt/.claude" "$BATS_TEST_TMPDIR/wt/scripts"
	cd "$BATS_TEST_TMPDIR/wt"
	printf '#!/bin/sh\nexit 1\n' >scripts/install-plugin-git-hooks.sh
	chmod +x scripts/install-plugin-git-hooks.sh
	silent
}

@test "damaged logs do not end the report" {
	branch_review_reviewed
	printf 'not json\n{"cut off' | tee .claude/session-log.jsonl .claude/hook-runs.jsonl >/dev/null
	mkdir .claude/logs
	cp .claude/session-log.jsonl .claude/logs/pipeline-skip.jsonl
	printf '{"baseline":true, cut\n' >.claude/logs/bats-run.jsonl
	echo '{"signal_type": "correction"}' >>.claude/session-log.jsonl
	echo 'not json' >"$ISSUES"
	report
	assert_output_contains "GitHub did not answer"
	assert_output_contains "No bats baseline run recorded yet"
}
