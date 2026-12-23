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

# The changed lines of the files that need a review.
lines() {
	run branch_review_patch . origin/main HEAD "$(branch_review_files . origin/main HEAD)"
	[ "$status" -eq 0 ]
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

@test "why a report was not recorded is said, before a first review and after one" {
	local dir
	dir=$(branch_review_dir . feat/b)
	mkdir -p "$dir"
	echo '{}' >"$dir/request.json"
	echo 'it was told more' >"$dir/not-recorded"
	check
	[ "$status" -eq 1 ]
	assert_output_contains "its report was not recorded: it was told more"
	assert_output_contains "run.sh start"
	branch_review_reviewed
	check
	[ "$status" -eq 0 ]
	seq 1 150 >c.sh
	branch_review_commit
	check
	[ "$status" -eq 1 ]
	assert_output_contains "outgrown its review"
	assert_output_contains "was not recorded: it was told more"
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
	assert_output_contains "no blocker is open"
}

@test "a damaged record cannot be told apart from a bad one, so it refuses" {
	local dir change
	branch_review_reviewed
	dir=$(branch_review_dir . feat/b)
	cp "$dir/record.json" "$BATS_TEST_TMPDIR/good"

	echo '{"findings": [' >"$dir/record.json"
	check
	[ "$status" -eq 2 ]
	assert_output_contains "damaged"

	# No findings is not "none", and a level or a state that nobody knows could
	# be an open blocker.
	for change in 'del(.findings)' '.findings = [1]' '.findings = [{level: "blocker", state: "opened"}]' \
		'.findings = [{level: "BLOCKER", state: "open"}]' 'del(.head)' '.head = "HEAD"' \
		'del(.room)' '.room = 0.5' '.room = -1' '.room = "100"'; do
		jq "$change" "$BATS_TEST_TMPDIR/good" >"$dir/record.json"
		check
		[ "$status" -eq 2 ] || {
			echo "not refused: $change"
			return 1
		}
		assert_output_contains "is damaged"
	done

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

# --- whose record it is --------------------------------------------------

@test "a new branch with the name of a merged and deleted one is not reviewed" {
	branch_review_reviewed
	git checkout -q --detach origin/main
	git merge -q --squash feat/b
	git commit -q -m 'b, squashed'
	git push -q origin HEAD:main
	git fetch -q origin
	git branch -q -D feat/b
	git checkout -q --no-track -b feat/b origin/main
	echo 'echo nobody read this' >c.sh
	branch_review_commit
	check
	[ "$status" -eq 1 ]
	assert_output_contains "feat/b has not been reviewed"
}

@test "a branch that goes on after its merge is not reviewed" {
	branch_review_reviewed
	git push -q origin HEAD:main # no squash: the reviewed commit is in main now
	git fetch -q origin
	echo 'echo nobody read this' >c.sh
	branch_review_commit
	check
	[ "$status" -eq 1 ]
	assert_output_contains "feat/b has not been reviewed"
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
	[ "$status" -eq 0 ]
	assert_output_contains "0 of 260 allowed" # 40 lines of b.sh, 1000 of big.sh
}

@test "a line that is added twice was read once" {
	branch_review_reviewed
	printf 'echo 1\necho 1\n' >c.sh
	branch_review_commit
	check
	[ "$status" -eq 0 ]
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
	[ "$status" -eq 0 ]
	assert_output_contains "new since: 1 of"
}

@test "neither .gitattributes nor a NUL byte hides changed lines" {
	branch_review_reviewed
	seq 1 200 | sed 's/^/echo more /' >>b.sh
	echo '*.sh -diff' >.gitattributes
	branch_review_commit
	check
	[ "$status" -eq 1 ]
	assert_output_contains "new since: 201, and 100"
	git rm -q .gitattributes
	cp b.sh "$BATS_TEST_TMPDIR/plain"
	printf '# \0one\n' >>b.sh
	branch_review_commit
	check
	[ "$status" -eq 1 ]
	assert_output_contains "new since: 201, and 100"
	# Nor does it hide a change in the rest of its line.
	branch_review_reviewed
	{
		cat "$BATS_TEST_TMPDIR/plain"
		printf '# \0two\n'
	} >b.sh
	branch_review_commit
	check
	[ "$status" -eq 0 ]
	assert_output_contains "new since: 1 of"
}

@test "a diff that git cannot make is a failure, not an empty change" {
	run branch_review_patch . 0123456789012345678901234567890123456789 HEAD b.sh
	[ "$status" -ne 0 ]
}

@test "a list of files that no environment could hold is read all the same (#2720)" {
	local many
	many=$(awk 'BEGIN { for (i = 0; i < 20000; i++) printf "a/folder/with/a/rather/long/name/for/a/file/number-%d.sh\n", i }')
	run branch_review_patch . origin/main HEAD "$many"$'\n'"b.sh"
	[ "$status" -eq 0 ]
	[ "$(grep -c '^b\.sh	+echo ' <<<"$output")" -eq 40 ]
}

@test "a binary file earns no room, since nobody read it" {
	LC_ALL=C awk 'BEGIN { for (i = 0; i < 2000; i++) printf "\001\002 %d\n", i }' >data.bin
	branch_review_commit
	branch_review_reviewed
	check
	[ "$status" -eq 0 ]
	assert_output_contains "0 of 100 allowed"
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

@test "nobody read an exempt file, so its lines vouch for nothing and use up nothing" {
	mkdir docs
	seq 1 150 | sed 's/^/echo doc /' >docs/guide.md
	branch_review_commit
	branch_review_reviewed
	cp docs/guide.md c.sh
	branch_review_commit
	check
	[ "$status" -eq 1 ]
	assert_output_contains "new since: 150, and 100"
	# b.sh was read, also when a document in front of it quotes all of it.
	git rm -q c.sh
	cp b.sh README.md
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
	mkdir -p skills/x docs/y
	echo x >CLAUDE.md
	echo x >AGENTS.md
	echo x >skills/x/SKILL.md
	echo x >docs/AGENTS.md
	echo x >docs/y/CLAUDE.md
	branch_review_commit rules
	run branch_review_files . origin/main HEAD
	[ "$status" -eq 0 ]
	[ "$output" = "AGENTS.md
CLAUDE.md
docs/AGENTS.md
docs/y/CLAUDE.md
skills/x/SKILL.md" ]
}

@test "a hook that moves to an exempt name needs a review, and is counted" {
	git rm -q b.sh
	mkdir -p hooks docs
	seq 1 150 | sed 's/^/echo /' >hooks/gate.sh
	branch_review_commit
	git push -q origin HEAD:main
	git fetch -q origin
	git mv hooks/gate.sh docs/gate.md
	branch_review_commit
	run branch_review_files . origin/main HEAD
	[ "$status" -eq 0 ]
	[ "$output" = "hooks/gate.sh" ]
	git reset -q --hard origin/main
	echo x >c.sh
	branch_review_commit
	branch_review_reviewed
	mkdir -p docs
	git mv hooks/gate.sh docs/gate.md
	branch_review_commit
	check
	[ "$status" -eq 1 ]
	assert_output_contains "new since: 150, and 100"
}

@test "a composed .coderabbit.yaml is exempt only where its base is kept" {
	git rm -q b.sh
	echo x >.coderabbit.yaml
	branch_review_commit
	run branch_review_files . origin/main HEAD
	[ "$status" -eq 0 ]
	[ "$output" = ".coderabbit.yaml" ]
	echo x >.coderabbit.base.yaml
	branch_review_commit
	run branch_review_files . origin/main HEAD
	[ "$status" -eq 0 ]
	[ "$output" = ".coderabbit.base.yaml" ]
}

@test "a consumer's byte copy of a pinned plugin file is exempt, an edited one is not" {
	branch_review_consumer
	run branch_review_files . origin/main HEAD
	[ "$status" -eq 0 ]
	[ "$output" = ".pre-commit-config.yaml
b.sh" ]
	echo 'echo changed here' >>.claude/hooks/x.sh
	branch_review_commit
	run branch_review_files . origin/main HEAD
	[ "$status" -eq 0 ]
	assert_output_contains ".claude/hooks/x.sh"
}

@test "without that release in the cache, a copy is reviewed like any file" {
	branch_review_consumer
	rm -r "$HOME/.claude/plugins"
	run branch_review_files . origin/main HEAD
	[ "$status" -eq 0 ]
	assert_output_contains ".claude/hooks/x.sh"
}

# --- the changed lines --------------------------------------------------

@test "lines that look like diff headers are taken for lines" {
	printf '%s\n' '+++ b/evil.sh' '--- a/evil.sh' '@@ -1 +1 @@' 'last' >c.sh
	branch_review_commit
	lines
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
	lines
	[ "$output" = "c.sh	--- a/evil.sh
c.sh	+new" ]
}

@test "a deleted file keeps its name, and one that moved has both of its names" {
	echo gone >gone.sh
	echo keep >keep.sh
	branch_review_commit
	git push -q origin HEAD:main
	git fetch -q origin
	git rm -q gone.sh
	git mv keep.sh "kept here.sh"
	branch_review_commit
	lines
	[ "$output" = "gone.sh	-gone
keep.sh	-keep
kept here.sh	+keep" ]
	run branch_review_files . origin/main HEAD
	[ "$status" -eq 0 ]
	[ "$output" = "gone.sh
keep.sh
kept here.sh" ]
}

@test "no newline at the end, and bytes that are not UTF-8, are lines like any other" {
	printf 'one\n\377\376 two' >c.sh
	branch_review_commit
	branch_review_reviewed
	check
	[ "$status" -eq 0 ]
	assert_output_contains "new since: 0 of"
	lines
	[ "$(printf '%s\n' "$output" | LC_ALL=C grep -c '^c\.sh')" -eq 2 ]
}

@test "the note about a missing newline is not taken for a line" {
	printf 'one\ntwo' >c.sh
	branch_review_commit
	git push -q origin HEAD:main
	git fetch -q origin
	printf 'one\nthree\nfour\n' >c.sh
	branch_review_commit
	lines
	[ "$output" = "c.sh	-two
c.sh	+three
c.sh	+four" ]
}

@test "a name that git puts in quotes is the same in the list and in the lines" {
	echo x >'odd"name.sh'
	branch_review_commit
	run branch_review_files . origin/main HEAD
	[ "$status" -eq 0 ]
	assert_output_contains 'odd\"name.sh'
	assert_output_lacks '"odd'
	lines
	assert_output_contains 'odd\"name.sh	+x'
}

@test "a user's diff settings change nothing" {
	local plain files=$'base.txt\nmoved.txt'
	git mv base.txt moved.txt
	branch_review_commit
	plain=$(branch_review_patch . origin/main HEAD "$files" && branch_review_names . origin/main HEAD)
	git config diff.renames copies
	git config diff.noprefix true
	git config diff.mnemonicPrefix true
	git config diff.context 9
	git config diff.interHunkContext 9
	git config color.diff always
	git config diff.external false
	[ "$(branch_review_patch . origin/main HEAD "$files" && branch_review_names . origin/main HEAD)" = "$plain" ]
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
