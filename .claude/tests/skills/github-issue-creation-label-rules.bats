#!/usr/bin/env bats
# covers: skills/github-issue-creation/run.sh _lib/label-rules.sh
# (#2737) In a repository that has .github/label-rules.yml the issue tool holds
# to it: the kind of issue names its type, every group needs exactly one
# label, nothing is filled in, and no triage script labels the issue
# afterwards. Without the file the tool is as it was: it fills in a missing
# priority and area and calls the triage script. Drives the real tool with a
# `gh` that logs every call.
# shellcheck disable=SC2030,SC2031

load ../assert

setup() {
	PLUGIN=$(cd "$BATS_TEST_DIRNAME/../../.." && pwd)
	SKILL="$PLUGIN/skills/github-issue-creation/run.sh"
	[ -x "$SKILL" ]
	REPO="$BATS_TEST_TMPDIR/repo"
	BIN="$BATS_TEST_TMPDIR/bin"
	export GH_LOG="$BATS_TEST_TMPDIR/gh.log" SIDE_LOG="$BATS_TEST_TMPDIR/side.log"
	mkdir -p "$REPO/.github" "$REPO/.claude/hooks" "$REPO/.claude/local-backups" "$BIN"
	cd "$REPO" || return 1
	git init -q
	git -c user.email=t@t -c user.name=t commit --allow-empty -q -m init
	cat >.github/label-rules.yml <<'EOF'
schema_version: 1
groups:
  type:
    labels: [bug, enhancement, task]
  area:
    prefix: "area:"
  priority:
    prefix: "priority:"
kinds:
  bug: bug
  feature: enhancement
  task: task
  epic: enhancement
automatic: [dashboard]
other: [epic]
EOF
	local name
	for name in bug enhancement task epic area:infrastructure area:streaming priority:p1 priority:p2 priority:needs-triage dashboard; do
		printf -- '- name: "%s"\n  color: "ffffff"\n' "$name" >>.github/labels.yml
	done
	# Workflows are off here, so the tool does itself what they would.
	printf '#!/bin/bash\nexit 1\n' >.claude/hooks/detect-actions-cap.sh
	printf '#!/bin/bash\necho "triage $*" >>"$SIDE_LOG"\n' >.claude/local-backups/ai-triage.sh
	printf '#!/bin/bash\necho "board $*" >>"$SIDE_LOG"\n' >.claude/local-backups/project-board-sync.sh
	chmod +x .claude/hooks/detect-actions-cap.sh .claude/local-backups/ai-triage.sh .claude/local-backups/project-board-sync.sh
	cat >"$BIN/gh" <<'EOF'
#!/usr/bin/env bash
echo "$*" >>"$GH_LOG"
case "$1 $2" in
"issue create") echo "https://github.com/stub/stub/issues/101" ;;
"repo view") echo "stub/stub" ;;
"api graphql")
	case "$*" in
	*addSubIssue*) echo '{"data":{"addSubIssue":{"issue":{"number":7}}}}' ;;
	*) echo "NODEID" ;;
	esac
	;;
"issue view") echo "#101 stub" ;;
esac
exit 0
EOF
	# No Docker for the old path's choice of a triage mode.
	printf '#!/bin/bash\nexit 1\n' >"$BIN/docker"
	chmod +x "$BIN/gh" "$BIN/docker"
	printf 'A task.\n\n## Area\n\narea:infrastructure\n\n## What needs to be done\n\nThe thing.\n' >"$BATS_TEST_TMPDIR/task.md"
	printf 'A bug.\n\n## Area\n\narea:infrastructure\n\n## What'"'"'s happening?\n\nIt breaks.\n' >"$BATS_TEST_TMPDIR/bug.md"
}

# create TEMPLATE BODY ARG... runs the tool for a sub-issue of #7.
create() {
	local template=$1 body=$2
	shift 2
	run env PATH="$BIN:$PATH" "$SKILL" --template "$template" --title "the title" \
		--body-file "$BATS_TEST_TMPDIR/$body" --parent 7 --yes "$@"
}

created_with() { # the line of the one `issue create` call
	grep -c '^issue create ' "$GH_LOG" | grep -qx 1 || return 1
	grep '^issue create ' "$GH_LOG"
}

@test "the kind of issue names its type; no triage script is called, and the board follows" {
	create task task.md --label area:streaming --label priority:p2
	[ "$status" -eq 0 ] || return 1
	local call
	call=$(created_with) || return 1
	[[ $call == *"--label area:streaming --label priority:p2 --label task"* ]] || return 1
	[[ $call != *"needs-triage"* ]] || return 1
	[[ $call != *"area:infrastructure"* ]] || return 1
	[ "$(cat "$SIDE_LOG")" = "board 101" ] || return 1
}

@test "bug and feature name their types too, and an epic carries epic" {
	create bug bug.md --label area:streaming --label priority:p1
	[ "$status" -eq 0 ] || return 1
	[[ $(created_with) == *"--label priority:p1 --label bug" ]] || return 1
	: >"$GH_LOG"
	printf 'A feature.\n\n## Area\n\narea:infrastructure\n\n## What do you want?\n\nMore.\n' >"$BATS_TEST_TMPDIR/feature.md"
	create feature feature.md --label area:streaming --label priority:p1
	[ "$status" -eq 0 ] || return 1
	[[ $(created_with) == *"--label priority:p1 --label enhancement" ]] || return 1
	: >"$GH_LOG"
	printf 'x\n\n## Area\n\na\n\n## Goal\n\ng\n\n## Scope\n\ns\n\n## Sub-issues\n\nn\n\n## Acceptance criteria\n\nc\n\n## Rollout plan\n\nr\n\n## Rollback plan\n\nb\n' >"$BATS_TEST_TMPDIR/epic.md"
	run env PATH="$BIN:$PATH" "$SKILL" --template epic --title "EPIC: e" --body-file "$BATS_TEST_TMPDIR/epic.md" \
		--yes --label area:streaming --label priority:p2
	[ "$status" -eq 0 ] || return 1
	[[ $(created_with) == *"--label area:streaming --label priority:p2 --label enhancement --label epic" ]] || return 1
}

@test "the caller's type stands, and the template adds none to it" {
	create task task.md --label bug --label area:streaming --label priority:p2
	[ "$status" -eq 0 ] || return 1
	local call
	call=$(created_with) || return 1
	[[ $call == *"--label bug --label area:streaming --label priority:p2" ]] || return 1
	[[ $call != *"--label task"* ]] || return 1
}

@test "a missing priority is refused: nothing is created and nothing is filled in" {
	create task task.md --label area:streaming
	[ "$status" -eq 2 ] || return 1
	assert_output_contains "the labels of this issue break .github/label-rules.yml"
	assert_output_contains "no priority label: give one of priority:needs-triage, priority:p1, priority:p2"
	assert_output_lacks "no type label"
	assert_output_lacks "no area label"
	# The hint names what --template takes, not the rule file's kinds, which
	# may be more than that.
	assert_output_contains "The type comes from --template where the rule file's kinds name it, or from --label."
	[ ! -e "$GH_LOG" ] || ! grep -q '^issue create' "$GH_LOG" || return 1
	[ ! -e "$SIDE_LOG" ] || return 1
}

@test "two labels of one group, and a label the repository lacks, are refused" {
	create task task.md --label bug --label enhancement --label area:streaming --label priority:p2
	[ "$status" -eq 2 ] || return 1
	assert_output_contains "more than one type label: bug, enhancement"
	create task task.md --label area:streaming --label priority:p2 --label priority:p1
	[ "$status" -eq 2 ] || return 1
	assert_output_contains "more than one priority label: priority:p1, priority:p2"
	create task task.md --label area:nowhere --label priority:p2
	[ "$status" -eq 2 ] || return 1
	assert_output_contains "not a label of this repository: area:nowhere"
	[ ! -e "$GH_LOG" ] || ! grep -q '^issue create' "$GH_LOG" || return 1
}

@test "a rule file out of shape stops the call before anything is created" {
	printf 'schema_version: 9\n' >.github/label-rules.yml
	create task task.md --label area:streaming --label priority:p2
	[ "$status" -eq 2 ] || return 1
	assert_output_contains "schema_version is not 1"
	[ ! -e "$GH_LOG" ] || ! grep -q '^issue create' "$GH_LOG" || return 1
}

@test "without the rule file the tool is as it was: it fills in, and the triage script runs" {
	rm .github/label-rules.yml
	create task task.md --label area:streaming
	[ "$status" -eq 0 ] || return 1
	local call
	call=$(created_with) || return 1
	[[ $call == *"--label area:streaming --label priority:needs-triage" ]] || return 1
	[[ $call != *"--label task"* ]] || return 1
	[ "$(sed -n 1p "$SIDE_LOG")" = "triage --apply-cli 101" ] || return 1
	[ "$(sed -n 2p "$SIDE_LOG")" = "board 101" ] || return 1
	# No label at all: both defaults.
	: >"$GH_LOG"
	create task task.md
	[ "$status" -eq 0 ] || return 1
	[[ $(created_with) == *"--label priority:needs-triage --label area:infrastructure" ]] || return 1
}

@test "a label of an automatic issue takes no refusal away" {
	# Session start leaves a dashboard alone; the tool that creates issues
	# does not create one without its area and priority because of that label.
	create task task.md --label dashboard
	[ "$status" -eq 2 ] || return 1
	assert_output_contains "no area label"
	assert_output_contains "no priority label"
	[ ! -e "$GH_LOG" ] || ! grep -q '^issue create' "$GH_LOG" || return 1
	# With one of each it may carry the label.
	create task task.md --label dashboard --label area:streaming --label priority:p2
	[ "$status" -eq 0 ] || return 1
	[[ $(created_with) == *"--label dashboard --label area:streaming --label priority:p2 --label task" ]] || return 1
}

@test "a kind of the rules that has no template says how its issue is created (#2740)" {
	# The rules of this suite have no such kind: the refusal says no more than before.
	create docs task.md --label area:streaming --label priority:p2
	[ "$status" -eq 2 ] || return 1
	assert_output_contains "--template must be one of: bug, feature, task, epic (got: docs)"
	assert_output_lacks "is a kind of"
	sed -i.bak -e 's/^    labels: \[bug, enhancement, task\]$/    labels: [bug, enhancement, task, documentation]/' \
		-e 's/^  task: task$/  task: task\n  docs: documentation/' .github/label-rules.yml
	[ "$(grep -c '^  docs: documentation$' .github/label-rules.yml)" = "1" ] || return 1
	create docs task.md --label area:streaming --label priority:p2
	[ "$status" -eq 2 ] || return 1
	assert_output_contains "--template must be one of: bug, feature, task, epic (got: docs)"
	assert_output_contains "docs is a kind of .github/label-rules.yml that has no template of its own: use --template task --label documentation"
	# A word that is no kind gets no such line.
	create chore task.md --label area:streaming --label priority:p2
	[ "$status" -eq 2 ] || return 1
	assert_output_lacks "is a kind of"
	[ ! -e "$GH_LOG" ] || [ "$(grep -c '^issue create' "$GH_LOG")" = "0" ] || return 1
}
