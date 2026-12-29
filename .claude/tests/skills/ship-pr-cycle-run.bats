#!/usr/bin/env bats
# covers: skills/ship-pr-cycle/run.sh
# (#2717) The command around a branch's one local review: start, status, settle.

load ../assert
load ../review-base-fixture
load ../branch-review-fixture

setup() {
	branch_review_setup
	RUN="$BATS_TEST_DIRNAME/../../../skills/ship-pr-cycle/run.sh"
	DIR=$(branch_review_dir . feat/b)
}

BLOCKER='[{"n": 1, "level": "blocker", "path": "b.sh", "line": 3, "text": "breaks", "state": "open", "evidence": null},
	{"n": 2, "level": "note", "path": "b.sh", "line": 4, "text": "odd", "state": "open", "evidence": null}]'

state() {
	jq -r --argjson n "$1" '.findings[] | select(.n == $n) | .state' "$DIR/record.json"
}

# --- the command line ---------------------------------------------------

@test "--help works outside a repository, and an unknown command is refused" {
	cd "$BATS_TEST_TMPDIR"
	run bash "$RUN" --help
	[ "$status" -eq 0 ]
	assert_output_contains "settle N wrong"
	run bash "$RUN" status
	[ "$status" -eq 2 ]
	assert_output_contains "inside the repository"
	cd "$RB_REPO"
	run bash "$RUN"
	[ "$status" -eq 2 ]
	run bash "$RUN" next
	[ "$status" -eq 2 ]
	assert_output_contains "no such command: next"
}

@test "a detached HEAD has no branch to review" {
	git checkout -q --detach
	run bash "$RUN" start
	[ "$status" -eq 2 ]
	assert_output_contains "no branch is checked out"
}

# A consumer keeps the skill and the lib under .claude/, at the same distance.
@test "a consumer's copy of the skill works from its own .claude/" {
	mkdir -p .claude/skills/ship-pr-cycle .claude/_lib
	cp "$RUN" .claude/skills/ship-pr-cycle/run.sh
	cp "$BATS_TEST_DIRNAME"/../../../_lib/{branch-review,review-base}.sh .claude/_lib/
	branch_review_commit
	run bash .claude/skills/ship-pr-cycle/run.sh status
	[ "$status" -eq 1 ]
	assert_output_contains "has not been reviewed"
	assert_output_contains "/repo/.claude/skills/ship-pr-cycle/run.sh start"
	rm .claude/_lib/branch-review.sh
	run bash .claude/skills/ship-pr-cycle/run.sh status
	[ "$status" -eq 2 ]
	assert_output_contains "Fix the plugin install"
}

# --- start --------------------------------------------------------------

@test "pr hands over to the plugin's pr-review.sh, from any branch or none" {
	git checkout -q --detach
	run "$RUN" pr --help
	[ "$status" -eq 0 ]
	assert_output_contains "pr-review.sh wait [PR]"
	run "$RUN" pr look
	[ "$status" -eq 2 ]
	assert_output_contains "say status or wait"
}

@test "a consumer runs the pr-review.sh of the release it pins, with its exit code" {
	local copy=.claude/skills/ship-pr-cycle/run.sh cache="$HOME/.claude/plugins/cache/claude-workflow-core/claude-workflow-core/9.9.9"
	mkdir -p "$(dirname "$copy")" .claude/_lib
	cp "$RUN" "$copy"
	cp "$BATS_TEST_DIRNAME/../../../_lib/"{branch-review,review-base,resolve-plugin-pin,plugin-cache-resolve}.sh .claude/_lib/
	run bash "$copy" pr status 7
	[ "$status" -eq 2 ]
	assert_output_contains "not in the plugin cache"
	printf 'repos:\n  - repo: https://github.com/repbyrepdev/claude-workflow-core\n    rev: v9.9.9\n    hooks: []\n' >.pre-commit-config.yaml
	branch_review_commit
	mkdir -p "$cache/.claude-plugin" "$cache/scripts/cr"
	echo '{}' >"$cache/.claude-plugin/plugin.json"
	run bash "$copy" pr status 7
	[ "$status" -eq 2 ]
	assert_output_contains "too old to have scripts/cr/pr-review.sh"
	printf 'echo "asked for: $*"\nexit 3\n' >"$cache/scripts/cr/pr-review.sh"
	run bash "$copy" pr status 7
	[ "$status" -eq 3 ]
	[ "$output" = "asked for: status 7" ]
}

@test "status names the next step once the branch may be pushed" {
	branch_review_reviewed
	run "$RUN" status
	[ "$status" -eq 0 ]
	assert_output_contains "Next: git push -u origin feat/b"
	git update-ref refs/remotes/origin/feat/b HEAD
	run "$RUN" status
	[ "$status" -eq 0 ]
	assert_output_contains "It is pushed. Next: "
	assert_output_contains "pr status"
	echo x >c.sh
	branch_review_commit
	run "$RUN" status
	[ "$status" -eq 0 ]
	assert_output_contains "Next: git push -u origin feat/b"
}

@test "start writes the brief, the request, and one prompt that carries the review's id" {
	local id
	echo 'a document' >README.md
	branch_review_commit
	run bash "$RUN" start
	[ "$status" -eq 0 ]
	assert_output_contains "Files to review: 1."
	id=$(jq -r .id "$DIR/request.json")
	assert_output_contains "Read $DIR/brief.md (review $id) and do exactly what it says."
	[ "$(jq -r .prompt "$DIR/request.json")" = "Read $DIR/brief.md (review $id) and do exactly what it says." ]
	[ "$(jq -r .head "$DIR/request.json")" = "$(git rev-parse HEAD)" ]
	[ "$(jq -r .branch "$DIR/request.json")" = "feat/b" ]
	[ "$(jq -r .room "$DIR/request.json")" -eq 100 ]
	# The lines the reviewer is given: those of b.sh, not of the document.
	[ "$(cut -f1 "$DIR/request.$id.patch" | sort | uniq -c | tr -s ' ')" = " 40 b.sh" ]
	run cat "$DIR/brief.md"
	assert_output_contains "BRANCH-REVIEW $id"
	assert_output_contains "- b.sh (+40 -0)"
	assert_output_contains "$(git log -1 --format='- %h %s')"
	assert_output_contains "diff -M --text $RB_MB $(git rev-parse HEAD) -- PATH"
	run bash "$RUN" status
	[ "$status" -eq 1 ]
}

@test "the review's files are for the owner's eyes only" {
	bash "$RUN" start
	# shellcheck disable=SC2012  # the mode column is what is read
	[ "$(ls -ld "$DIR" | cut -c1-10)" = "drwx------" ]
}

@test "start makes the reviewer a folder of its own, and the brief keeps it there (#2745)" {
	local id
	bash "$RUN" start
	id=$(jq -r .id "$DIR/request.json")
	[ -d "$DIR/work.$id" ]
	# shellcheck disable=SC2012  # the mode column is what is read
	[ "$(ls -ld "$DIR/work.$id" | cut -c1-10)" = "drwx------" ]
	[ -z "$(ls -A "$DIR/work.$id")" ]
	run cat "$DIR/brief.md"
	assert_output_contains "- Your work folder: $DIR/work.$id"
	assert_output_contains "on a small case in"
	assert_output_contains "and write, move and delete nothing outside it."
	assert_output_contains "leave them as they are."
	[[ $output != *"temporary directory"* ]]
}

@test "a new review takes the earlier reviewer's folder away, the same review keeps it (#2745)" {
	local first second
	bash "$RUN" start
	first=$(jq -r .id "$DIR/request.json")
	echo case >"$DIR/work.$first/fixture"
	# A read-only directory in it, as a reviewer's own test case may leave one.
	mkdir -p "$DIR/work.$first/ro/in" && chmod 555 "$DIR/work.$first/ro"
	bash "$RUN" start
	[ -e "$DIR/work.$first/fixture" ]
	echo x >c.sh
	branch_review_commit
	bash "$RUN" start
	second=$(jq -r .id "$DIR/request.json")
	[ "$second" != "$first" ]
	[ ! -e "$DIR/work.$first" ]
	[ -d "$DIR/work.$second" ]
	[ "$(find "$DIR" -maxdepth 1 -name 'work.*' | wc -l | tr -d ' ')" = "1" ]
}

@test "deleted and moved files are listed apart, to be checked and not read" {
	git mv base.txt moved.txt
	branch_review_commit
	bash "$RUN" start
	run sed -n '/^## Files to read/,/^## What to look for/p' "$DIR/brief.md"
	assert_output_contains "- b.sh (+40 -0)"
	assert_output_contains "## Deleted files"
	assert_output_contains "- base.txt"
	assert_output_lacks "- base.txt ("
	assert_output_contains "- moved.txt (+"
	assert_output_contains "here under its old name"
}

@test "uncommitted changes stop it: the reviewer reads commits" {
	echo x >>b.sh
	run bash "$RUN" start
	[ "$status" -eq 2 ]
	assert_output_contains "commit your changes first"
	[ ! -e "$DIR/request.json" ]
}

@test "asking twice gives the same review, asking after a commit gives a new one" {
	local first
	bash "$RUN" start
	first=$(jq -r .id "$DIR/request.json")
	echo 'it was told more' >"$DIR/not-recorded"
	run bash "$RUN" start
	[ "$status" -eq 0 ]
	assert_output_contains "asked for already"
	assert_output_contains "(review $first)"
	[ ! -e "$DIR/not-recorded" ]
	[ "$(jq -r .id "$DIR/request.json")" = "$first" ]
	echo x >c.sh
	branch_review_commit
	echo 'it was told more' >"$DIR/not-recorded"
	run bash "$RUN" start
	[ "$status" -eq 0 ]
	assert_output_contains "Files to review: 2."
	[ "$(jq -r .id "$DIR/request.json")" != "$first" ]
	[ ! -e "$DIR/not-recorded" ]
}

@test "a branch that needs no review, or still has one, gets no brief" {
	branch_review_reviewed
	run bash "$RUN" start
	[ "$status" -eq 0 ]
	assert_output_contains "is reviewed"
	[ ! -e "$DIR/request.json" ]
	git rm -q b.sh
	echo x >README.md
	branch_review_commit
	run bash "$RUN" start
	[ "$status" -eq 0 ]
	assert_output_contains "needs no review"
	[ ! -e "$DIR/request.json" ]
}

@test "a second review reads only the files with new lines, since the first" {
	local first
	branch_review_reviewed
	first=$(git rev-parse HEAD)
	seq 1 150 >c.sh
	branch_review_commit
	run bash "$RUN" start
	[ "$status" -eq 0 ]
	assert_output_contains "Files to review: 1, and in them only what is new"
	run cat "$DIR/brief.md"
	assert_output_contains "diff -M --text $first $(git rev-parse HEAD) -- PATH"
	assert_output_contains "- c.sh (150 new lines)"
	assert_output_lacks "- b.sh"
}

@test "an earlier branch of the same name left nothing: no notes, no blockers, no head start" {
	branch_review_reviewed "$BLOCKER"
	git checkout -q --detach
	git branch -q -D feat/b
	git checkout -q --no-track -b feat/b origin/main
	seq 1 50 >c.sh
	branch_review_commit
	run bash "$RUN" status
	[ "$status" -eq 1 ]
	assert_output_contains "feat/b has not been reviewed"
	assert_output_lacks "b.sh:"
	run bash "$RUN" settle 1 wrong "b.sh:12 already handles this case"
	[ "$status" -eq 2 ]
	assert_output_contains "no review of feat/b to settle"
	run bash "$RUN" start
	[ "$status" -eq 0 ]
	assert_output_contains "Files to review: 1."
	[ ! -e "$DIR/record.json" ]
	run cat "$DIR/brief.md"
	assert_output_contains "- c.sh (+50 -0)"
	assert_output_contains "diff -M --text $RB_MB $(git rev-parse HEAD) -- PATH"
}

@test "open blockers come before a second review" {
	branch_review_reviewed "$BLOCKER"
	seq 1 150 >c.sh
	branch_review_commit
	run bash "$RUN" start
	[ "$status" -eq 2 ]
	assert_output_contains "settle the open blockers first"
	[ ! -e "$DIR/request.json" ]
}

@test "a damaged record is said to be damaged, and no second review is asked for (#2720)" {
	branch_review_reviewed "$BLOCKER"
	jq '.findings[0].state = "opened"' "$DIR/record.json" >"$DIR/bad" && mv "$DIR/bad" "$DIR/record.json"
	seq 1 150 >c.sh
	branch_review_commit
	run bash "$RUN" start
	[ "$status" -eq 2 ]
	assert_output_contains "record.json is damaged. Run: "
	assert_output_contains " start --again"
	[ ! -e "$DIR/request.json" ]
	[ -e "$DIR/seen.patch" ]
}

@test "--again forgets the earlier review and has everything read" {
	branch_review_reviewed "$BLOCKER"
	run bash "$RUN" start --again
	[ "$status" -eq 0 ]
	[ ! -e "$DIR/record.json" ]
	[ ! -e "$DIR/seen.patch" ]
	run cat "$DIR/brief.md"
	assert_output_contains "- b.sh (+40 -0)"
	run bash "$RUN" start --agian
	[ "$status" -eq 2 ]
}

@test "start drops the records of branches that are gone, and keeps the rest" {
	local gone kept
	git checkout -q -b feat/gone
	branch_review_reviewed
	gone=$(branch_review_dir . feat/gone)
	mkdir -p "$gone/work.x/ro/in" && chmod 555 "$gone/work.x/ro"
	git checkout -q -b feat/kept
	branch_review_reviewed
	kept=$(branch_review_dir . feat/kept)
	git checkout -q feat/b
	git branch -q -D feat/gone
	bash "$RUN" start
	[ ! -e "$gone" ]
	[ -e "$kept/record.json" ]
}

# --- status -------------------------------------------------------------

@test "status answers like the push gate, and adds the notes" {
	branch_review_reviewed "$BLOCKER"
	run bash "$RUN" status
	[ "$status" -eq 1 ]
	assert_output_contains "1  b.sh:3  breaks"
	assert_output_contains "Notes, which do not block"
	assert_output_contains "2  b.sh:4  odd"
	branch_review_reviewed
	run bash "$RUN" status
	[ "$status" -eq 0 ]
	assert_output_lacks "Notes"
}

# --- settle -------------------------------------------------------------

@test "a blocker is fixed only by a committed change to its file" {
	branch_review_reviewed "$BLOCKER"
	run bash "$RUN" settle 1 fixed
	[ "$status" -eq 2 ]
	assert_output_contains "b.sh has not changed since the review"

	sed -i.bak 's/^echo 3$/echo three/' b.sh && rm b.sh.bak
	run bash "$RUN" settle 1 fixed
	[ "$status" -eq 2 ]
	assert_output_contains "commit your changes first"
	[ "$(state 1)" = "open" ]

	branch_review_commit fix
	run bash "$RUN" settle 1 fixed
	[ "$status" -eq 0 ]
	assert_output_contains "Blocker 1 is settled as fixed"
	assert_output_contains "no blocker is open"
	[ "$(state 1)" = "fixed" ]
}

@test "an unrelated commit does not fix it, unless --in names the file that does" {
	branch_review_reviewed "$BLOCKER"
	echo x >c.sh
	branch_review_commit
	run bash "$RUN" settle 1 fixed
	[ "$status" -eq 2 ]
	run bash "$RUN" settle 1 fixed --in base.txt
	[ "$status" -eq 2 ]
	assert_output_contains "base.txt has not changed"
	run bash "$RUN" settle 1 fixed --in c.sh
	[ "$status" -eq 0 ]
	[ "$(jq -r '.findings[0].evidence' "$DIR/record.json")" = "c.sh changed, commit $(git rev-parse HEAD)" ]
}

@test "the fix can be in a document, which the review did not cover" {
	mkdir docs
	echo one >docs/a.md
	branch_review_commit
	branch_review_reviewed "$BLOCKER"
	run bash "$RUN" settle 1 fixed --in docs/a.md
	[ "$status" -eq 2 ]
	assert_output_contains "docs/a.md has not changed since the review"
	echo two >docs/a.md
	branch_review_commit
	run bash "$RUN" settle 1 fixed --in docs/a.md
	[ "$status" -eq 0 ]
	[ "$(state 1)" = "fixed" ]
}

@test "taking the change back out of the branch fixes it too" {
	branch_review_reviewed "$BLOCKER"
	echo 'echo x' >c.sh
	git rm -q b.sh
	branch_review_commit
	run bash "$RUN" settle 1 fixed
	[ "$status" -eq 0 ]
}

@test "a wrong blocker needs evidence that points somewhere" {
	local thin
	branch_review_reviewed "$BLOCKER"
	for thin in "" "no" "this is simply not true at all" "b.sh:3"; do
		run bash "$RUN" settle 1 wrong "$thin"
		[ "$status" -eq 2 ]
		[ "$(state 1)" = "open" ]
	done
	run bash "$RUN" settle 1 wrong "b.sh:12 already handles this case"
	[ "$status" -eq 0 ]
	[ "$(state 1)" = "wrong" ]
	[ "$(jq -r '.findings[0].evidence' "$DIR/record.json")" = "b.sh:12 already handles this case" ]
}

@test "a command and what it printed are evidence too" {
	branch_review_reviewed "$BLOCKER"
	# shellcheck disable=SC2016  # the backquotes are the evidence's own
	run bash "$RUN" settle 1 wrong 'ran `bash b.sh twice`, same output both times'
	[ "$status" -eq 0 ]
	[ "$(state 1)" = "wrong" ]
}

@test "only a blocker can be settled, by its number, as fixed or wrong" {
	run bash "$RUN" settle 1 fixed
	[ "$status" -eq 2 ]
	assert_output_contains "no review of feat/b"
	branch_review_reviewed "$BLOCKER"
	run bash "$RUN" settle 2 fixed # a note
	[ "$status" -eq 2 ]
	assert_output_contains "no blocker 2"
	run bash "$RUN" settle x fixed
	[ "$status" -eq 2 ]
	run bash "$RUN" settle 1
	[ "$status" -eq 2 ]
	run bash "$RUN" settle 1 ignored
	[ "$status" -eq 2 ]
	[ "$(state 1)" = "open" ]
}
