#!/usr/bin/env bats
# covers: _lib/board-paginate.sh scripts/_common.sh scripts/board/_board-lib.sh scripts/board/assign-self.sh scripts/board/audit.sh scripts/board/list-non-done.sh scripts/board/set-field.sh scripts/cr/resolve-stranded.sh scripts/labels/apply-area.sh scripts/labels/validate.sh skills/_lib/skill-common.sh
#
# (#2725) Every script that uses an answer of gh, against a gh that prints a
# hint beside each one (../gh-stub.bash). Each used to read the hint as data.

load ../gh-stub

setup() {
	PLUGIN=$(cd "$BATS_TEST_DIRNAME/../../.." && pwd)
	mkdir -p "$BATS_TEST_TMPDIR/repo/.github" || return 1
	cd "$BATS_TEST_TMPDIR/repo" || return 1
	git init -q
	gh_stub "$BATS_TEST_TMPDIR" <<'SH'
FIELDS='[{"id": "F1", "name": "Status", "options": [{"id": "98236657", "name": "Done"}]},
	{"id": "F2", "name": "Type", "options": []}, {"id": "F3", "name": "Area", "options": []},
	{"id": "F4", "name": "Priority", "options": []}]'
case "$*" in
"api user"*) say '{"login": "me"}' ;;
"repo view"*) say '{"nameWithOwner": "o/r"}' ;;
"issue view 7 "*) say '{"assignees": [{"login": "me"}]}' ;;
"issue list"*) say '[{"number": 7, "title": "t", "labels": [{"name": "bug"}, {"name": "area:x"}]}]' ;;
"pr diff 7 "*) printf 'src/a.sh\n'; exit 0 ;;
*updateProjectV2ItemFieldValue*) say '{"data": {"updateProjectV2ItemFieldValue": {"projectV2Item": {"id": "I1"}}}}' ;;
*resolveReviewThread*) say '{"data": {"resolveReviewThread": {"thread": {"isResolved": true}}}}' ;;
*reviewThreads*) say '{"data": {"repository": {"pullRequest": {"reviewThreads": {"pageInfo": {"hasNextPage": false},
	"nodes": [{"id": "T1", "isResolved": false, "isOutdated": true, "comments": {"nodes": []}}]}}}}}' ;;
*addSubIssue*) say '{"data": {"addSubIssue": {"issue": {"number": 6}}}}' ;;
*projectItems*) say '{"data": {"repository": {"issue": {"projectItems": {"nodes": [{"id": "I1", "project": {"number": 2}}]}}}}}' ;;
*"issue(number: "*) say '{"data": {"repository": {"issue": {"id": "N1"}}}}' ;;
*items\(first*) say '{"data": {"viewer": {"projectV2": {"items": {"pageInfo": {"hasNextPage": false},
	"nodes": [{"id": "I1", "content": {"number": 7, "title": "t"}, "status": {"name": "Ready"},
		"fieldValues": {"nodes": [{"field": {"name": "Status"}, "name": "Ready"}]}}]}}}}}' ;;
*milestones*) say '[{"title": "v0.35"}, {"title": "v0.36"}]' ;;
*fields\(first*) say "{\"data\": {\"viewer\": {\"projectV2\": {\"id\": \"P1\", \"fields\": {\"nodes\": $FIELDS}}}}}" ;;
esac
SH
}

@test "assign-self sees that the issue is mine already" {
	run bash "$PLUGIN/scripts/board/assign-self.sh" 7 --dry-run
	[ "$status" -eq 0 ]
	[ "${lines[0]}" = "ℹ #7 already assigned to me (idempotent skip)" ]
	[ "${lines[1]}" = "[dry-run] no-op (already assigned)" ]
}

@test "set-field finds the board, the item and the option, and moves it" {
	run bash "$PLUGIN/scripts/board/set-field.sh" 7 Status Done
	[ "$status" -eq 0 ]
	[ "$output" = "✓ #7 Board.Status='Done'" ]
	grep -qF -- '-f project=P1 -f item=I1 -f field=F1 -f option=98236657' "$BATS_TEST_TMPDIR/gh.log"
}

@test "the board audit counts the item without triage fields" {
	run bash "$PLUGIN/scripts/board/audit.sh" --count
	[ "$status" -eq 0 ]
	[ "$output" = 1 ]
}

@test "the board list shows the item that is not done" {
	run bash "$PLUGIN/scripts/board/list-non-done.sh"
	[ "$status" -eq 0 ]
	[ "$output" = "  [Ready       ] [—     ] #7 t" ]
}

@test "a milestone is its title alone, for a caller that reads both streams too" {
	run bash -c 'source "$1/skills/_lib/skill-common.sh" && skc_match_milestone v0.36' _ "$PLUGIN"
	[ "$status" -eq 0 ]
	[ "$output" = "v0.36" ]
}

@test "resolve-stranded finds and closes the thread" {
	run bash "$PLUGIN/scripts/cr/resolve-stranded.sh" 7 --count
	[ "$status" -eq 0 ]
	[ "$output" = 1 ]
	run bash "$PLUGIN/scripts/cr/resolve-stranded.sh" 7
	[ "$status" -eq 0 ]
	[ "${lines[$((${#lines[@]} - 1))]}" = "✓ resolved 1/1 thread(s)" ]
}

@test "apply-area labels the changed files, and nothing that gh said beside them" {
	printf '%s\n' 'area:src:' '  - changed-files:' '      - any-glob-to-any-file: ["src/**"]' \
		'area:root:' '  - changed-files:' '      - any-glob-to-any-file: ["*"]' >.github/labeler.yml
	run bash "$PLUGIN/scripts/labels/apply-area.sh" 7
	[ "$status" -eq 0 ]
	[ "$output" = "area:src" ]
}

@test "label validation reads the open issues" {
	run bash "$PLUGIN/scripts/labels/validate.sh"
	[ "$status" -eq 0 ]
	[ "$output" = "✓ label validation clean — all open issues have type + area labels" ]
}

@test "linking a sub-issue recognises that it worked" {
	run bash -c 'source "$1/skills/_lib/skill-common.sh" && skc_graphql_add_sub_issue 7 6 && echo linked' _ "$PLUGIN"
	[ "$status" -eq 0 ]
	[ "$output" = linked ]
}
