#!/usr/bin/env bats
# covers: _lib/label-rules.sh scripts/labels/check-label-rules.sh pre-commit-hooks/label-rules-check.sh
# (#2737, #2738) A repository's own rules for the labels of an issue: what a
# set of labels breaks, what the rule file and the label list disagree about,
# and which open issues break the rules. A repository without the rule file
# has none.

load ../assert
load ../gh-stub

setup() {
	PLUGIN=$(cd "$BATS_TEST_DIRNAME/../../.." && pwd)
	LIB="$PLUGIN/_lib/label-rules.sh"
	CLI="$PLUGIN/scripts/labels/check-label-rules.sh"
	GATE="$PLUGIN/pre-commit-hooks/label-rules-check.sh"
	REPO="$BATS_TEST_TMPDIR/repo"
	mkdir -p "$REPO/.github"
	cd "$REPO" || return 1
	git init -q
	git -c user.email=t@t -c user.name=t commit --allow-empty -q -m init
	rules
	labels bug enhancement task documentation epic area:infrastructure area:streaming \
		priority:p1 priority:p2 dashboard auto:renovate plan-me
}

# The rule file of the tests. A test that wants another one writes it itself.
rules() {
	cat >"$REPO/.github/label-rules.yml" <<'EOF'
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
  docs: documentation
  epic: enhancement
automatic: [dashboard, "auto:renovate"]
other: [epic, plan-me]
EOF
}

# labels NAME... writes the repository's label list.
labels() {
	local name
	: >"$REPO/.github/labels.yml"
	for name in "$@"; do
		printf -- '- name: "%s"\n  color: "ffffff"\n' "$name" >>"$REPO/.github/labels.yml"
	done
}

# lib FUNCTION ARG... runs one function of the library with the rules loaded.
lib() {
	run bash -c 'set -euo pipefail; . "$1"; lr_load "$2" || exit "$((90 + $?))"; shift 2; "$@"' _ "$LIB" "$REPO" "$@"
}

@test "a repository without the rule file has no rules" {
	rm "$REPO/.github/label-rules.yml"
	lib lr_check bug
	[ "$status" -eq 91 ] || return 1
	[ -z "$output" ] || return 1
	run "$CLI" --config
	[ "$status" -eq 0 ] && [ -z "$output" ] || return 1
	run "$CLI" --open-issues --issues-json - <<<'[{"number": 7, "labels": []}]'
	[ "$status" -eq 0 ] && [ -z "$output" ] || return 1
	git add -A
	run "$GATE"
	[ "$status" -eq 0 ] && [ -z "$output" ] || return 1
}

@test "one label of each group keeps the rules; a group without one or with two is named" {
	lib lr_check enhancement area:streaming priority:p2
	[ "$status" -eq 0 ] && [ -z "$output" ] || return 1
	# The same label twice is one label.
	lib lr_check enhancement enhancement area:streaming priority:p2
	[ "$status" -eq 0 ] || return 1
	lib lr_check bug enhancement area:streaming
	[ "$status" -eq 1 ] || return 1
	assert_output_contains "more than one type label: bug, enhancement"
	assert_output_contains "no priority label: give one of priority:p1, priority:p2"
	assert_output_lacks "area label"
	# A label that no rule is about changes nothing.
	lib lr_check task area:infrastructure priority:p1 epic plan-me
	[ "$status" -eq 0 ] && [ -z "$output" ] || return 1
}

@test "an issue with an automatic label is outside the rules, unless the caller is strict" {
	lib lr_check dashboard
	[ "$status" -eq 0 ] && [ -z "$output" ] || return 1
	lib lr_check auto:renovate bug enhancement
	[ "$status" -eq 0 ] && [ -z "$output" ] || return 1
	# The tools that create issues: one label takes no refusal away.
	lib lr_check --strict dashboard
	[ "$status" -eq 1 ] || return 1
	[ "${#lines[@]}" -eq 3 ] || return 1
	assert_output_contains "no type label"
	lib lr_check --strict auto:renovate bug enhancement area:streaming priority:p1
	[ "$status" -eq 1 ] || return 1
	[ "$output" = "more than one type label: bug, enhancement" ] || return 1
	lib lr_check --strict dashboard task area:streaming priority:p1
	[ "$status" -eq 0 ] && [ -z "$output" ] || return 1
}

@test "a label that the repository doesn't have is named" {
	lib lr_unknown bug priority:banana area:streaming nope
	[ "$status" -eq 0 ] || return 1
	[ "$output" = "nope"$'\n'"priority:banana" ] || return 1
	# Without a label list nothing can be unknown.
	rm "$REPO/.github/labels.yml"
	lib lr_unknown priority:banana
	[ "$status" -eq 0 ] && [ -z "$output" ] || return 1
	# A list without a label is a list: no label is on it.
	echo '[]' >"$REPO/.github/labels.yml"
	lib lr_unknown bug
	[ "$status" -eq 0 ] || return 1
	[ "$output" = "bug" ] || return 1
	run "$CLI" --config
	[ "$status" -eq 1 ] || return 1
	assert_output_contains "bug is named in the rule file and is not in .github/labels.yml"
}

@test "the labels of a group, and the others, come back in the order given" {
	lib lr_in_group type epic bug area:streaming enhancement
	[ "$status" -eq 0 ] || return 1
	[ "$output" = "bug"$'\n'"enhancement" ] || return 1
	lib lr_not_in_group type epic bug area:streaming enhancement
	[ "$status" -eq 0 ] || return 1
	[ "$output" = "epic"$'\n'"area:streaming" ] || return 1
	lib lr_in_group priority priority:p2 bug
	[ "$status" -eq 0 ] || return 1
	[ "$output" = "priority:p2" ] || return 1
	lib lr_groups
	[ "$status" -eq 0 ] || return 1
	[ "$output" = "type"$'\n'"area"$'\n'"priority" ] || return 1
}

@test "a label that starts with a dash is a label, and no option of jq" {
	sed -i.bak 's/^    labels: \[bug, enhancement, task, documentation\]/    labels: [bug, enhancement, task, documentation, "-s"]/' "$REPO/.github/label-rules.yml"
	labels bug enhancement task documentation epic area:infrastructure area:streaming \
		priority:p1 priority:p2 dashboard auto:renovate plan-me -s
	run "$CLI" --config
	[ "$status" -eq 0 ] || return 1
	lib lr_check bug -s area:streaming priority:p1
	[ "$status" -eq 1 ] || return 1
	[ "$output" = "more than one type label: -s, bug" ] || return 1
	lib lr_in_group type -s epic bug
	[ "$status" -eq 0 ] || return 1
	[ "$output" = "-s"$'\n'"bug" ] || return 1
	lib lr_not_in_group type -s epic
	[ "$status" -eq 0 ] || return 1
	[ "$output" = "epic" ] || return 1
	# A dash label that is outside the group comes back, and is no option either.
	lib lr_not_in_group type -x epic bug
	[ "$status" -eq 0 ] || return 1
	[ "$output" = "-x"$'\n'"epic" ] || return 1
	lib lr_unknown -x bug
	[ "$status" -eq 0 ] || return 1
	[ "$output" = "-x" ] || return 1
}

@test "the kind of issue names its type, and a type names its first kind" {
	lib lr_type_for_kind feature
	[ "$status" -eq 0 ] && [ "$output" = "enhancement" ] || return 1
	lib lr_type_for_kind nope
	[ "$status" -eq 1 ] && [ -z "$output" ] || return 1
	lib lr_kinds
	[ "$status" -eq 0 ] || return 1
	[ "$output" = "bug, feature, task, docs, epic" ] || return 1
	# feature comes before epic in the file, and both name enhancement.
	lib lr_kind_for_label enhancement
	[ "$status" -eq 0 ] && [ "$output" = "feature" ] || return 1
	lib lr_kind_for_label epic
	[ "$status" -eq 1 ] && [ -z "$output" ] || return 1
}

@test "a rule file out of shape is refused, with what is wrong" {
	printf 'schema_version: 2\ngroups:\n  type:\n    labels: [bug]\n' >"$REPO/.github/label-rules.yml"
	lib lr_check bug
	[ "$status" -eq 92 ] || return 1
	assert_output_contains "schema_version is not 1"
	printf 'schema_version: 1\ngroups:\n  type: {}\n' >"$REPO/.github/label-rules.yml"
	lib lr_check bug
	[ "$status" -eq 92 ] || return 1
	assert_output_contains "group type has neither labels nor a prefix"
	printf 'schema_version: 1\ngroups:\n  area:\n    prefix: "area:"\nkinds:\n  bug: bug\n' >"$REPO/.github/label-rules.yml"
	lib lr_check bug
	[ "$status" -eq 92 ] || return 1
	assert_output_contains "kinds needs a group named type"
	printf 'schema_version: 1\ngroups:\n  type:\n    labels: [bug]\nautomatic: dashboard\n' >"$REPO/.github/label-rules.yml"
	lib lr_check bug
	[ "$status" -eq 92 ] || return 1
	assert_output_contains "automatic is not a list of names"
	printf 'not: [valid\n' >"$REPO/.github/label-rules.yml"
	lib lr_check bug
	[ "$status" -eq 92 ] || return 1
	assert_output_contains "can't be read"
	# The command says so too, and doesn't pass.
	run "$CLI" --config
	[ "$status" -eq 2 ] || return 1
}

@test "--config: every label of the list has exactly one place in the rule file" {
	run "$CLI" --config
	[ "$status" -eq 0 ] && [ -z "$output" ] || return 1
	# A label with no place.
	labels bug enhancement task documentation epic area:infrastructure priority:p1 dashboard auto:renovate plan-me orphan
	run "$CLI" --config
	[ "$status" -eq 1 ] || return 1
	assert_output_contains "orphan is in .github/labels.yml and has no place in the rule file"
	# A label with two places: a group by its prefix, and the other labels.
	sed -i.bak 's/^other: .*/other: [epic, plan-me, "priority:p1"]/' "$REPO/.github/label-rules.yml"
	labels bug enhancement task documentation epic area:infrastructure priority:p1 dashboard auto:renovate plan-me
	run "$CLI" --config
	[ "$status" -eq 1 ] || return 1
	assert_output_contains "priority:p1 has more than one place in the rule file: group priority, other"
}

@test "--config: a label that the rules name is in the list, and a kind names a type" {
	labels bug enhancement task epic area:infrastructure priority:p1 dashboard auto:renovate plan-me
	run "$CLI" --config
	[ "$status" -eq 1 ] || return 1
	assert_output_contains "documentation is named in the rule file and is not in .github/labels.yml"
	rules
	labels bug enhancement task documentation epic area:infrastructure priority:p1 dashboard auto:renovate plan-me
	printf 'kinds:\n  bug: bug\n  odd: epic\n' >"$BATS_TEST_TMPDIR/kinds"
	sed -e '/^kinds:/,/^automatic:/{/^automatic:/!d;}' "$REPO/.github/label-rules.yml" >"$BATS_TEST_TMPDIR/rules"
	cat "$BATS_TEST_TMPDIR/kinds" "$BATS_TEST_TMPDIR/rules" >"$REPO/.github/label-rules.yml"
	run "$CLI" --config
	[ "$status" -eq 1 ] || return 1
	assert_output_contains "kind odd names epic, which is not a label of the group type"
}

@test "--config: a kind's label is in the list too, and a type group has kinds" {
	# A type group by prefix: the kind's label is of the group, and yet no label.
	cat >"$REPO/.github/label-rules.yml" <<'EOF'
schema_version: 1
groups:
  type:
    prefix: "type:"
kinds:
  task: "type:chore"
EOF
	labels type:bug
	run "$CLI" --config
	[ "$status" -eq 1 ] || return 1
	[ "$output" = "type:chore is named in the rule file and is not in .github/labels.yml" ] || return 1
	labels type:bug type:chore
	run "$CLI" --config
	[ "$status" -eq 0 ] && [ -z "$output" ] || return 1
	# Without a kind no sub-issue of an epic can be given its type.
	printf 'schema_version: 1\ngroups:\n  type:\n    prefix: "type:"\n' >"$REPO/.github/label-rules.yml"
	run "$CLI" --config
	[ "$status" -eq 1 ] || return 1
	assert_output_contains "kinds names no kind"
	# Groups without a type need none.
	printf 'schema_version: 1\ngroups:\n  area:\n    prefix: "type:"\n' >"$REPO/.github/label-rules.yml"
	run "$CLI" --config
	[ "$status" -eq 0 ] && [ -z "$output" ] || return 1
}

@test "issues that are no list are not 'none broken': empty input, an object, a file without content" {
	run "$CLI" --open-issues --issues-json - <<<""
	[ "$status" -eq 2 ] || return 1
	assert_output_contains "they have to be one JSON list of issues"
	: >"$BATS_TEST_TMPDIR/empty.json"
	run "$CLI" --open-issues --issues-json "$BATS_TEST_TMPDIR/empty.json"
	[ "$status" -eq 2 ] || return 1
	run "$CLI" --open-issues --issues-json - <<<'{"message": "Bad credentials"}'
	[ "$status" -eq 2 ] || return 1
	run "$CLI" --open-issues --issues-json - <<<'{}'
	[ "$status" -eq 2 ] || return 1
	# Blanks alone are no list, and neither are two lists.
	run "$CLI" --open-issues --issues-json - <<<"   "
	[ "$status" -eq 2 ] || return 1
	run "$CLI" --open-issues --issues-json - <<<'[] []'
	[ "$status" -eq 2 ] || return 1
	# An issue without its labels is no answer either, nor one without its
	# number, nor a label without its name.
	run "$CLI" --open-issues --issues-json - <<<'[{"number": 7}]'
	[ "$status" -eq 2 ] || return 1
	run "$CLI" --open-issues --issues-json - <<<'[{"labels": []}]'
	[ "$status" -eq 2 ] || return 1
	assert_output_lacks "#null"
	run "$CLI" --open-issues --issues-json - <<<'[{"number": "7", "labels": []}]'
	[ "$status" -eq 2 ] || return 1
	run "$CLI" --open-issues --issues-json - <<<'[{"number": 7, "labels": [{"color": "ffffff"}]}]'
	[ "$status" -eq 2 ] || return 1
	# An empty list is an answer: no open issue, none broken.
	run "$CLI" --open-issues --issues-json - <<<'[]'
	[ "$status" -eq 0 ] && [ -z "$output" ] || return 1
}

@test "the short form names each broken issue in a few words" {
	run bash -c 'set -euo pipefail; . "$1"; lr_load "$2"; lr_check_issues --brief' _ "$LIB" "$REPO" <<<'[
		{"number": 24, "labels": [{"name": "dashboard"}]},
		{"number": 7, "labels": [{"name": "bug"}, {"name": "enhancement"}, {"name": "area:streaming"}]},
		{"number": 9, "labels": []}]'
	[ "$status" -eq 1 ] || return 1
	[ "${lines[0]}" = "#7 (2 type labels, no priority)" ] || return 1
	[ "${lines[1]}" = "#9 (no type, no area, no priority)" ] || return 1
	[ "${#lines[@]}" -eq 2 ] || return 1
}

@test "--open-issues names the issues that break the rules, from a file or from GitHub" {
	local issues='[{"number": 24, "labels": [{"name": "dashboard"}]},
		{"number": 7, "labels": [{"name": "bug"}, {"name": "enhancement"}, {"name": "area:streaming"}]},
		{"number": 8, "labels": [{"name": "task"}, {"name": "area:infrastructure"}, {"name": "priority:p2"}]},
		{"number": 9, "labels": []}]'
	run "$CLI" --open-issues --issues-json - <<<"$issues"
	[ "$status" -eq 1 ] || return 1
	[ "${lines[0]}" = "#7: more than one type label: bug, enhancement; no priority label: give one of priority:p1, priority:p2" ] || return 1
	[[ ${lines[1]} == "#9: no type label: "*"; no area label: "*"; no priority label: "* ]] || return 1
	[ "${#lines[@]}" -eq 2 ] || return 1
	printf '%s' "$issues" >"$BATS_TEST_TMPDIR/issues.json"
	run "$CLI" --open-issues --issues-json "$BATS_TEST_TMPDIR/issues.json"
	[ "$status" -eq 1 ] && [ "${#lines[@]}" -eq 2 ] || return 1
	# From GitHub, when no file is named.
	export ISSUES="$issues"
	gh_stub "$BATS_TEST_TMPDIR" <<'SH'
case "$1 $2" in
"issue list") say "$ISSUES" ;;
"issue view") say '{"number": 8, "labels": [{"name": "task"}, {"name": "area:infrastructure"}]}' ;;
esac
SH
	run "$CLI" --open-issues
	[ "$status" -eq 1 ] || return 1
	assert_output_contains "#7: more than one type label"
	assert_output_lacks "#24"
	assert_output_lacks "#8"
	# None broken: nothing is said.
	run "$CLI" --open-issues --issues-json - <<<'[{"number": 8, "labels": [{"name": "task"}, {"name": "area:infrastructure"}, {"name": "priority:p2"}]}]'
	[ "$status" -eq 0 ] && [ -z "$output" ] || return 1
	# One issue.
	run "$CLI" --issue 8
	[ "$status" -eq 1 ] || return 1
	[[ $output == "#8: no priority label: give one of priority:p1, priority:p2" ]] || return 1
}

@test "the command says when it can't check" {
	run "$CLI" --help
	[ "$status" -eq 0 ] || return 1
	assert_output_contains "check-label-rules.sh --config"
	assert_output_contains "2  the check could not be made"
	assert_output_lacks "SCRIPT_DIR"
	run "$CLI"
	[ "$status" -eq 2 ] || return 1
	assert_output_contains "give --config, --open-issues or --issue N"
	run "$CLI" --issue seven
	[ "$status" -eq 2 ] || return 1
	run "$CLI" --config --issues-json x
	[ "$status" -eq 2 ] || return 1
	run "$CLI" --open-issues --issues-json "$BATS_TEST_TMPDIR/not-there.json"
	[ "$status" -eq 2 ] || return 1
	gh_stub "$BATS_TEST_TMPDIR" <<'SH'
case "$1 $2" in
"issue list") fail 1 "HTTP 502" ;;
esac
SH
	run "$CLI" --open-issues
	[ "$status" -eq 2 ] || return 1
	assert_output_contains "GitHub did not give the open issues"
	# As many issues as were asked for means that some may be unread: gh stops
	# at its limit without a word.
	gh_stub "$BATS_TEST_TMPDIR" <<'SH'
case "$1 $2" in
"issue list") say '[{"number": 1, "labels": []}, {"number": 2, "labels": []}, {"number": 3, "labels": []}]' ;;
esac
SH
	LABEL_RULES_ISSUE_LIMIT=3 run "$CLI" --open-issues
	[ "$status" -eq 2 ] || return 1
	assert_output_contains "no more than 3 were read: the check is incomplete"
	assert_output_lacks "#1"
	LABEL_RULES_ISSUE_LIMIT=4 run "$CLI" --open-issues
	[ "$status" -eq 1 ] || return 1
	assert_output_contains "#3: no type label"
	grep -q -- '--limit 4 ' "$BATS_TEST_TMPDIR/gh.log" || return 1
}

@test "the commit check reads the staged files, not the folder" {
	git add -A
	run "$GATE"
	[ "$status" -eq 0 ] && [ -z "$output" ] || return 1
	# A staged label without a place is refused, even when the folder is right again.
	cp "$REPO/.github/labels.yml" "$BATS_TEST_TMPDIR/good"
	printf -- '- name: "orphan"\n  color: "ffffff"\n' >>"$REPO/.github/labels.yml"
	git add -A
	cp "$BATS_TEST_TMPDIR/good" "$REPO/.github/labels.yml"
	run "$GATE"
	[ "$status" -eq 1 ] || return 1
	assert_output_contains "orphan is in .github/labels.yml and has no place in the rule file"
	# The folder wrong and the index right: it passes.
	git add -A
	printf -- '- name: "orphan"\n  color: "ffffff"\n' >>"$REPO/.github/labels.yml"
	run "$GATE"
	[ "$status" -eq 0 ] || return 1
	# A staged rule file out of shape can't be checked.
	printf 'schema_version: 3\n' >"$REPO/.github/label-rules.yml"
	git add -A
	run "$GATE"
	[ "$status" -eq 2 ] || return 1
}

@test "the commit check holds up only a commit that changes one of the two files" {
	# A disagreement that is in the repository already.
	printf -- '- name: "orphan"\n  color: "ffffff"\n' >>"$REPO/.github/labels.yml"
	git add -A
	git -c user.email=t@t -c user.name=t commit -q -m "a label without a place"
	# A commit that touches neither file goes through.
	echo x >"$REPO/other.txt"
	git add -A
	run "$GATE"
	[ "$status" -eq 0 ] && [ -z "$output" ] || return 1
	# One that touches the list is held to both files, whole.
	printf -- '- name: "another"\n  color: "ffffff"\n' >>"$REPO/.github/labels.yml"
	git add -A
	run "$GATE"
	[ "$status" -eq 1 ] || return 1
	assert_output_contains "orphan is in .github/labels.yml and has no place in the rule file"
	assert_output_contains "another is in .github/labels.yml and has no place in the rule file"
	# And so is one that touches the rules.
	git -c user.email=t@t -c user.name=t commit -q -m "one more"
	sed -i.bak 's/^other: .*/other: [epic, plan-me, another]/' "$REPO/.github/label-rules.yml"
	rm "$REPO/.github/label-rules.yml.bak"
	git add -A
	run "$GATE"
	[ "$status" -eq 1 ] || return 1
	assert_output_contains "orphan is in .github/labels.yml"
	assert_output_lacks "another is in"
}

@test "a label without its name is no answer, whatever the groups are" {
	# With groups by prefix such a label fails anyway; with groups by list it
	# would count as a label that belongs to none.
	printf 'schema_version: 1\ngroups:\n  type:\n    labels: [bug]\nkinds:\n  bug: bug\n' >"$REPO/.github/label-rules.yml"
	run "$CLI" --open-issues --issues-json - <<<'[{"number": 7, "labels": [{"color": "ffffff"}]}]'
	[ "$status" -eq 2 ] || return 1
	assert_output_lacks "#7"
	run "$CLI" --open-issues --issues-json - <<<'[{"number": 7, "labels": [{"name": "bug"}]}]'
	[ "$status" -eq 0 ] && [ -z "$output" ] || return 1
}

@test "a label whose name YAML reads as a number is a label like any other" {
	printf -- '- name: 2026\n  color: "ffffff"\n' >>"$REPO/.github/labels.yml"
	sed -i.bak 's/^other: .*/other: [epic, plan-me, "2026"]/' "$REPO/.github/label-rules.yml"
	run "$CLI" --config
	[ "$status" -eq 0 ] || return 1
	# An issue that lacks a label of a group by prefix: the choices are named, and it is no bad input.
	run "$CLI" --open-issues --issues-json - <<<'[{"number": 9, "labels": [{"name": "bug"}, {"name": "2026"}]}]'
	[ "$status" -eq 1 ] || return 1
	assert_output_contains "#9: no area label: give one of area:infrastructure, area:streaming"
	# A label list whose entries have no names is no list of labels.
	echo '[{"color": "ffffff"}]' >"$REPO/.github/labels.yml"
	run "$CLI" --config
	[ "$status" -eq 2 ] || return 1
	assert_output_contains "is not a list of labels that each have a name"
}

@test "rules without a group named type have no type to give" {
	printf 'schema_version: 1\ngroups:\n  area:\n    prefix: "area:"\n' >"$REPO/.github/label-rules.yml"
	lib lr_has_group area
	[ "$status" -eq 0 ] || return 1
	lib lr_has_group type
	[ "$status" -ne 0 ] || return 1
	lib lr_kinds
	[ "$status" -eq 0 ] && [ -z "$output" ] || return 1
}

@test "the commit check finds the two files from a folder below the top" {
	printf -- '- name: "orphan"\n  color: "ffffff"\n' >>"$REPO/.github/labels.yml"
	git add -A
	mkdir -p "$REPO/deep/down"
	cd "$REPO/deep/down" || return 1
	run "$GATE"
	[ "$status" -eq 1 ] || return 1
	assert_output_contains "orphan is in .github/labels.yml and has no place in the rule file"
}

# filer ENTRY: the test's rules, with this one entry under filers.
filer() {
	rules
	printf 'filers:\n  %s\n' "$1" >>"$REPO/.github/label-rules.yml"
}

@test "filers: the labels that the rules give the issue of one of the plugin's own scripts (#2740)" {
	lib lr_filer_labels settings-check
	[ "$status" -eq 1 ] && [ -z "$output" ] || return 1
	filer 'settings-check: [task, "area:infrastructure", "priority:p1"]'
	lib lr_filer_labels settings-check
	[ "$status" -eq 0 ] || return 1
	[ "$output" = "$(printf 'task\narea:infrastructure\npriority:p1')" ] || return 1
	lib lr_filer_labels another
	[ "$status" -eq 1 ] && [ -z "$output" ] || return 1
}

@test "--config holds a filer's entry to the rules: its name, its labels, and that it is there (#2740)" {
	# The filer's workflow is not in the repository: no entry is asked for.
	run "$CLI" --config
	[ "$status" -eq 0 ] && [ -z "$output" ] || return 1
	mkdir -p "$REPO/.github/workflows"
	: >"$REPO/.github/workflows/settings-check.yml"
	run "$CLI" --config
	[ "$status" -eq 1 ] || return 1
	[ "$output" = ".github/workflows/settings-check.yml is here, and the rule file names no labels for the issue that it files: add filers.settings-check" ] || return 1
	filer 'settings-check: [task, "area:infrastructure", "priority:p1"]'
	run "$CLI" --config
	[ "$status" -eq 0 ] && [ -z "$output" ] || return 1
	# A set that breaks the rules.
	filer 'settings-check: [task, "area:infrastructure"]'
	run "$CLI" --config
	[ "$status" -eq 1 ] || return 1
	assert_output_contains "the labels of filers.settings-check break the rules: no priority label"
	filer 'settings-check: [task, bug, "area:infrastructure", "priority:p1"]'
	run "$CLI" --config
	[ "$status" -eq 1 ] || return 1
	assert_output_contains "the labels of filers.settings-check break the rules: more than one type label: bug, task"
	# An automatic label puts the issue outside the rules, as it does any issue.
	filer 'settings-check: [dashboard]'
	run "$CLI" --config
	[ "$status" -eq 0 ] && [ -z "$output" ] || return 1
	# A label that the list lacks.
	filer 'settings-check: [task, "area:infrastructure", "priority:p9"]'
	run "$CLI" --config
	[ "$status" -eq 1 ] || return 1
	assert_output_contains "priority:p9 is named in the rule file and is not in .github/labels.yml"
	# A name that is no filer of the plugin: said, and the real one is still asked for.
	filer 'settings-chek: [task, "area:infrastructure", "priority:p1"]'
	run "$CLI" --config
	[ "$status" -eq 1 ] || return 1
	assert_output_contains "filers names settings-chek, and the plugin has no script of that name that files an issue (it has: settings-check)"
	assert_output_contains "add filers.settings-check"
	# Not a list of labels, or an empty one: the file is out of shape.
	filer 'settings-check: task'
	run "$CLI" --config
	[ "$status" -eq 2 ] || return 1
	assert_output_contains "filers is not a mapping from a script's name to the labels of its issue"
	filer 'settings-check: []'
	run "$CLI" --config
	[ "$status" -eq 2 ] || return 1
}

@test "the commit check asks for a filer's labels once its workflow is staged (#2740)" {
	git add -A
	git -c user.email=t@t -c user.name=t commit -q -m "rules and labels"
	# The workflow in the folder and not in the index: nothing is staged that the check is about.
	mkdir -p "$REPO/.github/workflows"
	echo "name: settings-check" >"$REPO/.github/workflows/settings-check.yml"
	run "$GATE"
	[ "$status" -eq 0 ] && [ -z "$output" ] || return 1
	# A commit to the label list beside it: the workflow is in the folder and
	# not in the index, so it is no part of what is committed.
	printf -- '- name: "area:new"\n  color: "ffffff"\n' >>"$REPO/.github/labels.yml"
	git add .github/labels.yml
	run "$GATE"
	[ "$status" -eq 0 ] && [ -z "$output" ] || return 1
	git add -A
	run "$GATE"
	[ "$status" -eq 1 ] || return 1
	assert_output_contains "add filers.settings-check"
	# With the entry staged beside it the commit goes through.
	printf 'filers:\n  settings-check: [task, "area:infrastructure", "priority:p1"]\n' >>"$REPO/.github/label-rules.yml"
	git add -A
	run "$GATE"
	[ "$status" -eq 0 ] && [ -z "$output" ] || return 1
	# Once the workflow is in the repository, a later change of the rules is held to it.
	git -c user.email=t@t -c user.name=t commit -q -m "the workflow and its labels"
	rules
	git add -A
	run "$GATE"
	[ "$status" -eq 1 ] || return 1
	assert_output_contains "add filers.settings-check"
}

@test "the commit check's trigger names the two files and the workflow of every filer (#2740)" {
	# The trigger is what makes pre-commit run the check at all, and the
	# library has the list of the workflows: nothing else compares the two.
	local files entry paths=(.github/labels.yml .github/label-rules.yml)
	files=$(yq -r '.[] | select(.id == "label-rules-check") | .files' "$PLUGIN/.pre-commit-hooks.yaml")
	[ -n "$files" ] && [ "$files" != "null" ] || return 1
	for entry in $(bash -c '. "$1"; printf "%s\n" $_LR_FILERS' _ "$LIB"); do
		paths+=("${entry#*|}")
	done
	[ "${#paths[@]}" -ge 3 ] || return 1
	# pre-commit matches `files` with Python's re.search against each staged path.
	python3 - "$files" "${paths[@]}" <<'PY'
import re, sys
pattern = sys.argv[1]
for path in sys.argv[2:]:
    assert re.search(pattern, path), path
for path in ("SETUP.md", ".github/labeler.yml", ".github/workflows/other.yml", "docs/.github/labels.yml", ".github/workflows/settings-check.yml.bak"):
    assert not re.search(pattern, path), path
PY
}
