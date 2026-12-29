#!/usr/bin/env bats
# covers: skills/github-epic-creation/run.sh _lib/label-rules.sh
# (#2737) In a repository that has .github/label-rules.yml the epic tool holds
# to it: the epic needs an area and a priority, every sub-issue names its kind
# and gets the type of that kind with the epic's area and priority, and a call
# that breaks the rules creates nothing. Without the file every sub-issue gets
# the caller's labels, as before. Drives the real tool with a `gh` that logs
# every call.
# shellcheck disable=SC2030,SC2031

load ../assert

setup() {
	PLUGIN=$(cd "$BATS_TEST_DIRNAME/../../.." && pwd)
	SKILL="$PLUGIN/skills/github-epic-creation/run.sh"
	[ -x "$SKILL" ]
	REPO="$BATS_TEST_TMPDIR/repo"
	BIN="$BATS_TEST_TMPDIR/bin"
	export GH_LOG="$BATS_TEST_TMPDIR/gh.log" GH_COUNT="$BATS_TEST_TMPDIR/count"
	mkdir -p "$REPO/.github" "$BIN"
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
	for name in bug enhancement task epic area:infrastructure area:streaming priority:p1 priority:p2 dashboard; do
		printf -- '- name: "%s"\n  color: "ffffff"\n' "$name" >>.github/labels.yml
	done
	cat >"$BIN/gh" <<'EOF'
#!/usr/bin/env bash
echo "$*" >>"$GH_LOG"
case "$1 $2" in
"issue create")
	n=$(cat "$GH_COUNT" 2>/dev/null || echo 100)
	n=$((n + 1))
	echo "$n" >"$GH_COUNT"
	echo "https://github.com/stub/stub/issues/$n"
	;;
"repo view") echo "stub/stub" ;;
"api graphql")
	case "$*" in
	*addSubIssue*) echo '{"data":{"addSubIssue":{"issue":{"number":101}}}}' ;;
	*totalCount*) echo "3" ;;
	*) echo "NODEID" ;;
	esac
	;;
esac
exit 0
EOF
	chmod +x "$BIN/gh"
	printf 'x\n\n## Area\n\na\n\n## Goal\n\ng\n\n## Scope\n\ns\n\n## Sub-issues\n\nn\n\n## Acceptance criteria\n\nc\n\n## Rollout plan\n\nr\n\n## Rollback plan\n\nb\n' >"$BATS_TEST_TMPDIR/epic.md"
	printf 'A sub.\n\n## Area\n\na\n\n## Description\n\nd\n' >"$BATS_TEST_TMPDIR/sub.md"
}

# epic ARG... runs the tool with the arguments after the epic's title and body.
epic() {
	run env PATH="$BIN:$PATH" "$SKILL" --title "EPIC: the epic" --body-file "$BATS_TEST_TMPDIR/epic.md" --yes "$@"
}

created() { # the `issue create` call whose title is $1
	grep -- "^issue create --title $1 " "$GH_LOG"
}

nothing_created() {
	if [ -e "$GH_LOG" ] && grep -q '^issue create' "$GH_LOG"; then
		return 1
	fi
}

@test "every sub-issue gets the epic's area and priority, and the type of its own kind" {
	epic --label area:streaming --label priority:p2 \
		--sub-title "sub one" --sub-body-file "$BATS_TEST_TMPDIR/sub.md" --sub-type bug \
		--sub-title "sub two" --sub-type feature --sub-body-file "$BATS_TEST_TMPDIR/sub.md" \
		--sub-title "sub three" --sub-body-file "$BATS_TEST_TMPDIR/sub.md" --sub-type task
	[ "$status" -eq 0 ] || return 1
	[ "$(grep -c '^issue create' "$GH_LOG")" -eq 4 ] || return 1
	[[ $(created "EPIC: the epic") == *"--label area:streaming --label priority:p2 --label epic --label enhancement" ]] || return 1
	[[ $(created "sub one") == *"--body-file $BATS_TEST_TMPDIR/sub.md --label area:streaming --label priority:p2 --label bug" ]] || return 1
	[[ $(created "sub two") == *"--label area:streaming --label priority:p2 --label enhancement" ]] || return 1
	[[ $(created "sub three") == *"--label area:streaming --label priority:p2 --label task" ]] || return 1
	# No sub-issue is an epic.
	[[ $(created "sub one") != *"--label epic"* ]] || return 1
	# What will be created is said before it is.
	assert_output_contains "- sub one [bug]"
	assert_output_contains "- sub three [task]"
}

@test "a sub-issue without its kind refuses the whole call: nothing is created" {
	epic --label area:streaming --label priority:p2 \
		--sub-title "sub one" --sub-body-file "$BATS_TEST_TMPDIR/sub.md" --sub-type bug \
		--sub-title "sub two" --sub-body-file "$BATS_TEST_TMPDIR/sub.md"
	[ "$status" -eq 2 ] || return 1
	assert_output_contains "these labels break .github/label-rules.yml; nothing was created"
	assert_output_contains "sub-issue 2 (sub two): no --sub-type; give one of bug, feature, task, epic"
	assert_output_lacks "sub-issue 1"
	nothing_created || return 1
}

@test "a kind that the rules don't know is refused" {
	epic --label area:streaming --label priority:p2 \
		--sub-title "sub one" --sub-body-file "$BATS_TEST_TMPDIR/sub.md" --sub-type chore
	[ "$status" -eq 2 ] || return 1
	assert_output_contains "sub-issue 1 (sub one): --sub-type chore is not a kind of .github/label-rules.yml"
	nothing_created || return 1
}

@test "an epic without a priority is refused, for itself and for each sub-issue" {
	epic --label area:streaming \
		--sub-title "sub one" --sub-body-file "$BATS_TEST_TMPDIR/sub.md" --sub-type bug
	[ "$status" -eq 2 ] || return 1
	assert_output_contains "the epic: no priority label: give one of priority:p1, priority:p2"
	assert_output_contains "sub-issue 1: no priority label"
	nothing_created || return 1
	# Two areas are as wrong as none.
	epic --label area:streaming --label area:infrastructure --label priority:p1 \
		--sub-title "sub one" --sub-body-file "$BATS_TEST_TMPDIR/sub.md" --sub-type bug
	[ "$status" -eq 2 ] || return 1
	assert_output_contains "the epic: more than one area label: area:infrastructure, area:streaming"
	nothing_created || return 1
}

@test "a type that the caller gives is the epic's alone" {
	epic --label bug --label area:streaming --label priority:p1 \
		--sub-title "sub one" --sub-body-file "$BATS_TEST_TMPDIR/sub.md" --sub-type task
	[ "$status" -eq 0 ] || return 1
	[[ $(created "EPIC: the epic") == *"--label bug --label area:streaming --label priority:p1 --label epic" ]] || return 1
	[[ $(created "sub one") == *"--label area:streaming --label priority:p1 --label task" ]] || return 1
	[[ $(created "sub one") != *"--label bug"* ]] || return 1
}

@test "a label that the call creates first needs no place in the list; any other unknown one is refused" {
	epic --label area:streaming --label priority:p2 --ensure-label "auto:cr-plan" \
		--sub-title "sub one" --sub-body-file "$BATS_TEST_TMPDIR/sub.md" --sub-type task
	[ "$status" -eq 0 ] || return 1
	[[ $(created "sub one") == *"--label auto:cr-plan --label task" ]] || return 1
	: >"$GH_LOG"
	epic --label area:streaming --label priority:p2 --label typo \
		--sub-title "sub one" --sub-body-file "$BATS_TEST_TMPDIR/sub.md" --sub-type task
	[ "$status" -eq 2 ] || return 1
	assert_output_contains "not a label of this repository: typo"
	nothing_created || return 1
}

@test "without the rule file every sub-issue gets the caller's labels, as before" {
	rm .github/label-rules.yml
	epic --label area:streaming \
		--sub-title "sub one" --sub-body-file "$BATS_TEST_TMPDIR/sub.md" \
		--sub-title "sub two" --sub-body-file "$BATS_TEST_TMPDIR/sub.md"
	[ "$status" -eq 0 ] || return 1
	[[ $(created "EPIC: the epic") == *"--label area:streaming --label epic --label enhancement" ]] || return 1
	[[ $(created "sub one") == *"--body-file $BATS_TEST_TMPDIR/sub.md --label area:streaming" ]] || return 1
	[[ $(created "sub two") == *"--body-file $BATS_TEST_TMPDIR/sub.md --label area:streaming" ]] || return 1
	assert_output_contains "- sub one ← "
	# A kind means nothing here, and saying one is refused before anything is created.
	: >"$GH_LOG"
	epic --label area:streaming \
		--sub-title "sub one" --sub-body-file "$BATS_TEST_TMPDIR/sub.md" --sub-type bug
	[ "$status" -eq 2 ] || return 1
	assert_output_contains "--sub-type needs .github/label-rules.yml"
	nothing_created || return 1
}

@test "--sub-type belongs to the sub-issue before it" {
	epic --label area:streaming --label priority:p2 --sub-type bug
	[ "$status" -eq 2 ] || return 1
	assert_output_contains "--sub-type requires a preceding --sub-title"
	nothing_created || return 1
}

@test "a kind whose label the repository lacks is refused before anything is created" {
	# gh refuses an unknown label when the sub-issue is created, and by then
	# the epic and the sub-issues before it exist.
	awk 'BEGIN { skip = 0 } /^- name: "task"$/ { skip = 2 } skip > 0 { skip--; next } { print }' .github/labels.yml >"$BATS_TEST_TMPDIR/labels"
	cp "$BATS_TEST_TMPDIR/labels" .github/labels.yml
	epic --label area:streaming --label priority:p2 \
		--sub-title "sub one" --sub-body-file "$BATS_TEST_TMPDIR/sub.md" --sub-type bug \
		--sub-title "sub two" --sub-body-file "$BATS_TEST_TMPDIR/sub.md" --sub-type task
	[ "$status" -eq 2 ] || return 1
	assert_output_contains "sub-issue 2 (sub two): --sub-type task names task, which is not a label of this repository"
	assert_output_lacks "sub-issue 1"
	nothing_created || return 1
}

@test "an epic label that the caller gives stays with the epic" {
	epic --label epic --label area:streaming --label priority:p2 \
		--sub-title "sub one" --sub-body-file "$BATS_TEST_TMPDIR/sub.md" --sub-type feature
	[ "$status" -eq 0 ] || return 1
	[[ $(created "EPIC: the epic") == *"--label epic --label area:streaming --label priority:p2 --label enhancement" ]] || return 1
	[[ $(created "sub one") == *"--body-file $BATS_TEST_TMPDIR/sub.md --label area:streaming --label priority:p2 --label enhancement" ]] || return 1
	[[ $(created "sub one") != *"--label epic"* ]] || return 1
}

@test "a label of an automatic issue takes no refusal away" {
	epic --label dashboard \
		--sub-title "sub one" --sub-body-file "$BATS_TEST_TMPDIR/sub.md" --sub-type bug
	[ "$status" -eq 2 ] || return 1
	assert_output_contains "the epic: no area label"
	assert_output_contains "sub-issue 1: no priority label"
	nothing_created || return 1
}

@test "a rule file without kinds can type no sub-issue, and says so" {
	sed -i.bak -e '/^kinds:/,/^automatic:/{/^automatic:/!d;}' .github/label-rules.yml
	epic --label enhancement --label area:streaming --label priority:p2 \
		--sub-title "sub one" --sub-body-file "$BATS_TEST_TMPDIR/sub.md" --sub-type bug
	[ "$status" -eq 2 ] || return 1
	assert_output_contains ".github/label-rules.yml names no kinds, so no sub-issue can be given its type"
	nothing_created || return 1
	# An epic without sub-issues needs none: its type is given with --label.
	epic --label enhancement --label area:streaming --label priority:p2
	[ "$status" -eq 0 ] || return 1
	[[ $(created "EPIC: the epic") == *"--label enhancement --label area:streaming --label priority:p2 --label epic" ]] || return 1
}

@test "a rule file without a group named type asks for no kind, and takes none" {
	printf 'schema_version: 1\ngroups:\n  area:\n    prefix: "area:"\n  priority:\n    prefix: "priority:"\n' >.github/label-rules.yml
	epic --label area:streaming --label priority:p2 \
		--sub-title "sub one" --sub-body-file "$BATS_TEST_TMPDIR/sub.md" \
		--sub-title "sub two" --sub-body-file "$BATS_TEST_TMPDIR/sub.md"
	[ "$status" -eq 0 ] || return 1
	[[ $(created "EPIC: the epic") == *"--label area:streaming --label priority:p2 --label epic" ]] || return 1
	[[ $(created "sub one") == *"--body-file $BATS_TEST_TMPDIR/sub.md --label area:streaming --label priority:p2" ]] || return 1
	: >"$GH_LOG"
	# The other groups are held all the same, and a kind is said to mean nothing.
	epic --label area:streaming \
		--sub-title "sub one" --sub-body-file "$BATS_TEST_TMPDIR/sub.md" --sub-type bug
	[ "$status" -eq 2 ] || return 1
	assert_output_contains "the epic: no priority label"
	assert_output_contains "sub-issue 1 (sub one): --sub-type bug means nothing here"
	assert_output_contains "sub-issue 1: no priority label"
	assert_output_lacks "names no kinds"
	nothing_created || return 1
}
