#!/usr/bin/env bats
# covers: _lib/branch-review.sh
# (#2717) Where a branch's one local review is kept, and what it still covers.

load ../assert
load ../review-base-fixture
load ../branch-review-fixture

setup() {
	branch_review_setup
}

check() {
	run branch_review_check . feat/b HEAD
}

# --- what the check answers ---------------------------------------------

@test "a branch nobody reviewed may not be pushed" {
	check
	[ "$status" -eq 1 ]
	assert_output_contains "feat/b has not been reviewed"
	assert_output_contains "skills/ship-pr-cycle/run.sh start"
}

@test "a review that was asked for and not reported does not count" {
	mkdir -p "$(branch_review_dir . feat/b)"
	echo '{}' >"$(branch_review_dir . feat/b)/request.json"
	check
	[ "$status" -eq 1 ]
	assert_output_contains "no report has come back"
}

@test "a reviewed branch may be pushed" {
	branch_review_reviewed
	check
	[ "$status" -eq 0 ]
	assert_output_contains "new since: 0 of 100 allowed"
}

@test "an open blocker refuses, and names itself" {
	branch_review_reviewed '[{"n": 1, "level": "blocker", "path": "b.sh", "line": 3, "text": "breaks", "state": "open"}]'
	check
	[ "$status" -eq 1 ]
	assert_output_contains "1  b.sh:3  breaks"
}

@test "a settled blocker and an open note do not refuse" {
	branch_review_reviewed '[
		{"n": 1, "level": "blocker", "path": "b.sh", "line": 3, "text": "breaks", "state": "fixed"},
		{"n": 2, "level": "note", "path": "b.sh", "line": 4, "text": "odd", "state": "open"}]'
	check
	[ "$status" -eq 0 ]
}

@test "a damaged record cannot be told apart from a bad one, so it refuses" {
	local dir
	branch_review_reviewed
	dir=$(branch_review_dir . feat/b)
	cp "$dir/record.json" "$BATS_TEST_TMPDIR/good"

	echo '{"findings": [' >"$dir/record.json"
	check
	[ "$status" -eq 2 ]
	assert_output_contains "damaged"

	echo '{"room": 100}' >"$dir/record.json" # no findings is not "none"
	check
	[ "$status" -eq 2 ]

	echo '{"findings": []}' >"$dir/record.json"
	check
	[ "$status" -eq 2 ]

	cp "$BATS_TEST_TMPDIR/good" "$dir/record.json"
	rm "$dir/seen.patch"
	check
	[ "$status" -eq 2 ]
}

@test "without a common commit with the default branch it refuses" {
	branch_review_reviewed
	git checkout -q --orphan feat/alone
	branch_review_commit alone
	run branch_review_check . feat/alone HEAD
	[ "$status" -eq 2 ]
	assert_output_contains "git fetch origin"
}

# --- what a review still covers -----------------------------------------

@test "an amend, a squash and a new message keep the review" {
	echo 'echo more' >c.sh
	branch_review_commit
	branch_review_reviewed
	git commit -q --amend -m 'another message'
	check
	[ "$status" -eq 0 ]
	assert_output_contains "new since: 0 of"
	git reset -q --soft origin/main
	git commit -q -m squashed
	check
	[ "$status" -eq 0 ]
	assert_output_contains "new since: 0 of"
}

@test "a rebase onto a base that moved keeps the review" {
	branch_review_reviewed
	git checkout -q --detach origin/main
	seq 1 300 >main.txt
	branch_review_commit 'main moves on'
	git push -q origin HEAD:main
	git fetch -q origin
	git checkout -q feat/b
	git rebase -q origin/main
	check
	[ "$status" -eq 0 ]
	assert_output_contains "new since: 0 of"
}

@test "code moved to another file has been read" {
	branch_review_reviewed
	git mv b.sh d.sh
	branch_review_commit moved
	check
	[ "$status" -eq 0 ]
	assert_output_contains "new since: 0 of"
}

@test "a small fix needs no second review, and growth past the limit does" {
	branch_review_reviewed
	seq 1 100 | sed 's/^/new /' >c.sh
	branch_review_commit
	check
	[ "$status" -eq 0 ]
	assert_output_contains "new since: 100 of 100 allowed"
	echo 'new 101' >>c.sh
	branch_review_commit
	check
	[ "$status" -eq 1 ]
	assert_output_contains "outgrown its review"
	assert_output_contains "new since: 101, and 100 are allowed"
}

@test "a large review leaves a quarter of its size" {
	seq 1 1000 | sed 's/^/big /' >big.sh
	branch_review_commit
	branch_review_reviewed
	check
	assert_output_contains "0 of 260 allowed" # 40 lines of b.sh, 1000 of big.sh
}

@test "a line that is added twice was read once" {
	branch_review_reviewed
	printf 'echo 1\necho 1\n' >c.sh
	branch_review_commit
	check
	assert_output_contains "new since: 2 of"
}

@test "a removed line counts like an added one" {
	seq 1 200 | sed 's/^/old /' >old.sh
	branch_review_commit
	git push -q origin HEAD:main
	git fetch -q origin
	echo 'echo x' >x.sh
	branch_review_commit
	branch_review_reviewed
	git rm -q old.sh
	branch_review_commit
	check
	[ "$status" -eq 1 ]
	assert_output_contains "new since: 200, and"
}

@test "a line that was removed does not vouch for the same line added" {
	echo 'echo old' >old.sh
	branch_review_commit
	git push -q origin HEAD:main
	git fetch -q origin
	git mv old.sh kept.sh
	echo 'echo new' >kept.sh
	branch_review_commit
	branch_review_reviewed
	git checkout -q origin/main -- old.sh
	echo 'echo old' >kept.sh
	branch_review_commit
	check
	assert_output_contains "new since: 1 of"
}

@test "blank lines and exempt files do not use up the limit" {
	branch_review_reviewed
	yes '' | head -200 >blank.sh
	mkdir docs
	seq 1 200 >docs/guide.md
	branch_review_commit
	check
	[ "$status" -eq 0 ]
	assert_output_contains "new since: 0 of"
}

# --- which files need a review ------------------------------------------

@test "a branch of prose, pictures and generated files needs no review" {
	git rm -q b.sh
	mkdir -p docs openwiki .claude
	echo x >docs/a.md
	echo x >openwiki/page.md
	echo x >README.md
	echo x >logo.png
	echo x >.claude/.source-hashes.json
	branch_review_commit prose
	check
	[ "$status" -eq 0 ]
	assert_output_contains "needs no review"
}

@test "agent instructions need a review, though they are Markdown" {
	git rm -q b.sh
	mkdir -p skills/x
	echo x >CLAUDE.md
	echo x >AGENTS.md
	echo x >skills/x/SKILL.md
	branch_review_commit rules
	run branch_review_files . origin/main HEAD
	[ "$output" = "AGENTS.md
CLAUDE.md
skills/x/SKILL.md" ]
}

@test "a composed .coderabbit.yaml is exempt only where its base is kept" {
	git rm -q b.sh
	echo x >.coderabbit.yaml
	branch_review_commit
	run branch_review_files . origin/main HEAD
	[ "$output" = ".coderabbit.yaml" ]
	echo x >.coderabbit.base.yaml
	branch_review_commit
	run branch_review_files . origin/main HEAD
	[ "$output" = ".coderabbit.base.yaml" ]
}

# A consumer that pins plugin v9.9.9, with that release in the plugin cache.
consumer() {
	local root
	root="$HOME/.claude/plugins/cache/claude-workflow-core/claude-workflow-core/9.9.9"
	mkdir -p "$root/.claude-plugin" "$root/hooks" .claude/hooks
	echo '{"name": "claude-workflow-core", "version": "9.9.9"}' >"$root/.claude-plugin/plugin.json"
	echo 'echo from the plugin' >"$root/hooks/x.sh"
	cp "$root/hooks/x.sh" .claude/hooks/x.sh
	printf 'repos:\n  - repo: https://github.com/repbyrepdev/claude-workflow-core\n    rev: v9.9.9\n    hooks:\n      - id: lint-gate\n' \
		>.pre-commit-config.yaml
	branch_review_commit
}

@test "a consumer's byte copy of a pinned plugin file is exempt, an edited one is not" {
	consumer
	run branch_review_files . origin/main HEAD
	[ "$output" = ".pre-commit-config.yaml
b.sh" ]
	echo 'echo changed here' >>.claude/hooks/x.sh
	branch_review_commit
	run branch_review_files . origin/main HEAD
	assert_output_contains ".claude/hooks/x.sh"
}

@test "without that release in the cache, a copy is reviewed like any file" {
	consumer
	rm -r "$HOME/.claude/plugins"
	run branch_review_files . origin/main HEAD
	assert_output_contains ".claude/hooks/x.sh"
}

# --- the changed lines --------------------------------------------------

@test "lines that look like diff headers are taken for lines" {
	printf '%s\n' '+++ b/evil.sh' '--- a/evil.sh' '@@ -1 +1 @@' 'last' >c.sh
	branch_review_commit
	run branch_review_patch . origin/main HEAD
	assert_output_contains "c.sh	++++ b/evil.sh"
	assert_output_contains "c.sh	+--- a/evil.sh"
	assert_output_contains "c.sh	+@@ -1 +1 @@"
	assert_output_contains "c.sh	+last"
	assert_output_lacks "evil.sh	"
}

@test "a removed line that looks like a header is taken for a line" {
	echo '-- a/evil.sh' >c.sh
	branch_review_commit
	git push -q origin HEAD:main
	git fetch -q origin
	echo new >c.sh
	branch_review_commit
	run branch_review_patch . origin/main HEAD
	[ "$output" = "c.sh	--- a/evil.sh
c.sh	+new" ]
}

@test "a deleted file keeps its own name, and a renamed one has the new name" {
	seq 1 20 >keep.sh
	echo gone >gone.sh
	branch_review_commit
	git push -q origin HEAD:main
	git fetch -q origin
	git rm -q gone.sh
	git mv keep.sh "kept here.sh"
	echo 21 >>"kept here.sh"
	branch_review_commit
	run branch_review_patch . origin/main HEAD
	[ "$output" = "gone.sh	-gone
kept here.sh	+21" ]
	run branch_review_files . origin/main HEAD
	[ "$output" = "gone.sh
kept here.sh" ]
}

@test "no newline at the end, and bytes that are not UTF-8, are lines like any other" {
	printf 'one\n\377\376 two' >c.sh
	branch_review_commit
	branch_review_reviewed
	check
	[ "$status" -eq 0 ]
	assert_output_contains "new since: 0 of"
	run branch_review_patch . origin/main HEAD
	[ "$(printf '%s\n' "$output" | LC_ALL=C grep -c '^c\.sh')" -eq 2 ]
}

@test "the note about a missing newline is not taken for a line" {
	printf 'one\ntwo' >c.sh
	branch_review_commit
	git push -q origin HEAD:main
	git fetch -q origin
	printf 'one\nthree\nfour\n' >c.sh
	branch_review_commit
	run branch_review_patch . origin/main HEAD
	[ "$output" = "c.sh	-two
c.sh	+three
c.sh	+four" ]
}

@test "a name that git puts in quotes is the same in the list and in the lines" {
	echo x >'odd"name.sh'
	branch_review_commit
	run branch_review_files . origin/main HEAD
	assert_output_contains 'odd\"name.sh'
	assert_output_lacks '"odd'
	run branch_review_patch . origin/main HEAD
	assert_output_contains 'odd\"name.sh	+x'
}

@test "a user's diff settings change nothing" {
	local plain
	plain=$(branch_review_patch . origin/main HEAD)
	git config diff.noprefix true
	git config diff.mnemonicPrefix true
	git config diff.context 9
	git config diff.interHunkContext 9
	git config color.diff always
	git config diff.external false
	[ "$(branch_review_patch . origin/main HEAD)" = "$plain" ]
}

# --- where the record is ------------------------------------------------

@test "every worktree of a repository finds the same record" {
	local here
	here=$(branch_review_dir . feat/b)
	git worktree add -q "$BATS_TEST_TMPDIR/wt" -b feat/c
	[ "$(branch_review_dir "$BATS_TEST_TMPDIR/wt" feat/b)" = "$here" ]
	[ "$(cd "$BATS_TEST_TMPDIR/wt" && branch_review_dir . feat/b)" = "$here" ]
	mkdir -p sub
	[ "$(cd sub && branch_review_dir . feat/b)" = "$here" ]
}

@test "the check works with the GIT_DIR that git sets for a hook" {
	branch_review_reviewed
	git checkout -q --detach
	git worktree add -q "$BATS_TEST_TMPDIR/wt" feat/b
	cd "$BATS_TEST_TMPDIR/wt"
	GIT_DIR=$(git rev-parse --git-dir) run branch_review_check . feat/b HEAD
	[ "$status" -eq 0 ]
}

@test "branches with like names do not share a record" {
	[ "$(branch_review_dir . feat/x)" != "$(branch_review_dir . feat_x)" ]
	[ "$(branch_review_dir . feat/x)" = "$(branch_review_dir . feat/x)" ]
	run branch_review_dir . ''
	[ "$status" -eq 1 ]
}

@test "the base follows the remote's default branch" {
	git push -q origin origin/main:refs/heads/trunk
	git fetch -q origin
	git remote set-head origin trunk
	git push -q origin HEAD:main # main now holds this branch's change
	git fetch -q origin
	[ "$(branch_review_base . HEAD)" = "$(git rev-parse origin/trunk)" ]
}
