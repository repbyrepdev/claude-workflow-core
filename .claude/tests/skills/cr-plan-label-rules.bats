#!/usr/bin/env bats
# covers: skills/cr-plan/run.sh _lib/label-rules.sh
# (#2737) In a repository that has .github/label-rules.yml, `cr-plan parse`
# hands the source issue's labels to the epic tool, one of every group, its
# type among them, and the kind of the source issue for every sub-issue:
# without them that tool would refuse the epic. A source issue that breaks the rules itself is refused
# before the epic tool runs. Without the rule file the call is as it was.
# Drives the real skill with a `gh` that answers for the source issue and an
# epic tool that writes down what it was called with.
# shellcheck disable=SC2030,SC2031

load ../assert

setup() {
	PLUGIN=$(cd "$BATS_TEST_DIRNAME/../../.." && pwd)
	SKILL="$PLUGIN/skills/cr-plan/run.sh"
	[ -x "$SKILL" ]
	REPO="$BATS_TEST_TMPDIR/repo"
	BIN="$BATS_TEST_TMPDIR/bin"
	export ARGS="$BATS_TEST_TMPDIR/epic-args" BODIES="$BATS_TEST_TMPDIR/bodies"
	mkdir -p "$REPO/.github" "$BIN" "$BODIES"
	cd "$REPO" || return 1
	git init -q
	git -c user.email=t@t -c user.name=t commit --allow-empty -q -m init
	cat >.github/label-rules.yml <<'EOF'
schema_version: 1
groups:
  type:
    labels: [bug, enhancement, task, documentation]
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
other: [epic, plan-me]
EOF
	local name
	for name in bug enhancement task documentation epic plan-me area:infrastructure area:streaming priority:p1 priority:p2 dashboard; do
		printf -- '- name: "%s"\n  color: "ffffff"\n' "$name" >>.github/labels.yml
	done
	# gh: the plan comment for the comments fetch, the source issue otherwise.
	cat >"$BIN/gh" <<'EOF'
#!/usr/bin/env bash
if [ "$1" = "issue" ] && [ "$2" = "view" ]; then
	case "$*" in
	*"--json comments"*)
		printf '%s' "$GH_PLAN_BODY"
		exit 0
		;;
	esac
	jq -nc --arg labels "$GH_LABELS" '{number: 999, state: "OPEN", title: "feat: the thing", body: "an ordinary issue body",
		labels: ($labels | split(",") | map(select(length > 0) | {name: .}))}'
	exit 0
fi
exit 0
EOF
	# The epic tool: its arguments, a line each, and a copy of each sub-issue's body.
	cat >"$BIN/epic-stub" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$@" >"$ARGS"
n=0
while [ "$#" -gt 0 ]; do
	if [ "$1" = "--sub-body-file" ]; then
		n=$((n + 1))
		cp "$2" "$BODIES/$n.md"
	fi
	shift
done
exit 0
EOF
	chmod +x "$BIN/gh" "$BIN/epic-stub"
	PLAN=$'Here is the plan.\n\n## Implementation Steps\n\n### Phase 1: The library\n\n1. Write the parser.\n\n### Phase 2: The wiring\n\n1. Wire it.\n\n## Risks\n\nNone.\n'
}

# parse LABELS runs `cr-plan parse 999` for a source issue with these labels.
parse() {
	run env PATH="$BIN:$PATH" APPROVE=1 EPIC_SKILL="$BIN/epic-stub" GH_PLAN_BODY="$PLAN" GH_LABELS="$1" "$SKILL" parse 999
}

# The epic tool's arguments on one line, a space between them.
args() {
	paste -sd' ' - <"$ARGS"
}

@test "the epic gets the source issue's type, area and priority, and every sub-issue its kind" {
	parse "plan-me,enhancement,area:streaming,priority:p1"
	[ "$status" -eq 0 ] || return 1
	local a
	a=$(args)
	[[ $a == *"--ensure-label auto:cr-plan --label enhancement --label area:streaming --label priority:p1 --sub-title The library --sub-body-file "* ]] || return 1
	[[ $a == *"--sub-title The library --sub-body-file "*" --sub-type feature --sub-title The wiring --sub-body-file "*" --sub-type feature" ]] || return 1
	# The sub-issue says whose area it has.
	grep -qx 'area:streaming (the area of the source issue #999)' "$BODIES/1.md" || return 1
	[ "$(grep -c 'area:infrastructure' "$BODIES/2.md")" -eq 0 ] || return 1
}

@test "the kind follows the source issue's type" {
	parse "plan-me,task,area:infrastructure,priority:p2"
	[ "$status" -eq 0 ] || return 1
	[[ $(args) == *"--label task --label area:infrastructure --label priority:p2 --sub-title The library --sub-body-file "*" --sub-type task --sub-title"* ]] || return 1
}

@test "a rule file with no kind named epic is enough: the epic's type is the source issue's" {
	sed -i.bak '/^  epic: enhancement$/d' .github/label-rules.yml
	parse "plan-me,enhancement,area:streaming,priority:p1"
	[ "$status" -eq 0 ] || return 1
	[[ $(args) == *"--ensure-label auto:cr-plan --label enhancement --label area:streaming --label priority:p1 --sub-title"* ]] || return 1
}

@test "a source issue that breaks the rules is refused before the epic tool runs" {
	parse "plan-me,enhancement,area:streaming"
	[ "$status" -eq 2 ] || return 1
	assert_output_contains "issue #999 breaks .github/label-rules.yml itself. Label it first"
	assert_output_contains "no priority label: give one of priority:p1, priority:p2"
	[ ! -e "$ARGS" ] || return 1
	parse "plan-me,bug,enhancement,area:streaming,priority:p1"
	[ "$status" -eq 2 ] || return 1
	assert_output_contains "more than one type label: bug, enhancement"
	[ ! -e "$ARGS" ] || return 1
}

@test "a type that no kind names is refused" {
	parse "plan-me,documentation,area:streaming,priority:p1"
	[ "$status" -eq 2 ] || return 1
	assert_output_contains "no kind of .github/label-rules.yml names the type documentation of #999"
	[ ! -e "$ARGS" ] || return 1
}

@test "an issue that a script filed is no exception: without its labels it is refused" {
	parse "plan-me,dashboard"
	[ "$status" -eq 2 ] || return 1
	assert_output_contains "issue #999 breaks .github/label-rules.yml itself. Label it first"
	assert_output_contains "no type label"
	[ ! -e "$ARGS" ] || return 1
	# With one label of each group it is a source like any other.
	parse "plan-me,dashboard,task,area:streaming,priority:p2"
	[ "$status" -eq 0 ] || return 1
	[[ $(args) == *"--label task --label area:streaming --label priority:p2 --sub-title"* ]] || return 1
}

@test "without the rule file the call is as it was" {
	rm .github/label-rules.yml
	parse "plan-me"
	[ "$status" -eq 0 ] || return 1
	local a
	a=$(args)
	[[ $a == *"--ensure-label auto:cr-plan --sub-title The library --sub-body-file "* ]] || return 1
	[[ $a != *"--sub-type"* ]] || return 1
	[[ $a != *"--label"* ]] || return 1
	grep -q '^area:infrastructure (default; operator: adjust if scope differs' "$BODIES/1.md"
}

@test "rules without a group named type: the epic gets the other labels, and no sub-issue a kind" {
	printf 'schema_version: 1\ngroups:\n  area:\n    prefix: "area:"\n  priority:\n    prefix: "priority:"\n' >.github/label-rules.yml
	parse "plan-me,enhancement,area:streaming,priority:p1"
	[ "$status" -eq 0 ] || return 1
	local a
	a=$(args)
	[[ $a == *"--ensure-label auto:cr-plan --label area:streaming --label priority:p1 --sub-title The library --sub-body-file "* ]] || return 1
	[[ $a != *"--sub-type"* ]] || return 1
	[[ $a != *"--label enhancement"* ]] || return 1
}
