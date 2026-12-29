#!/usr/bin/env bats
# covers: hooks/pre-push-pipeline-gate.sh
# The git pre-push hook: a branch needs its one review (#2717) and tested
# scripts, a release tag needs its deploy (#521), and what cannot be checked is
# refused.

load ../assert
load ../review-base-fixture
load ../branch-review-fixture

setup() {
	branch_review_setup
	HOOK="$BATS_TEST_DIRNAME/../../../hooks/pre-push-pipeline-gate.sh"
	# shellcheck source=../../../_lib/semantic-hash.sh
	. "$BATS_TEST_DIRNAME/../../../_lib/semantic-hash.sh"
	unset PIPELINE_GATE_SKIP PIPELINE_GATE_SKIP_REASON SKIP_LOG BATS_SCOPE_DIRS
}

ZERO40="0000000000000000000000000000000000000000"

# Runs the hook as git does, for `push origin feat/b`, or for the ref lines given.
gate() {
	local lines="${1:-refs/heads/feat/b $(git rev-parse HEAD) refs/heads/feat/b $ZERO40}"
	run bash -c 'printf "%s\n" "$1" | bash "$2" origin url 2>&1' _ "$lines" "${GATE:-$HOOK}"
}

# A row of scripts/test.sh's log: .claude/tests/<suite>.bats ran <path> at its
# content in HEAD, <seconds> ago, under bash <major>.
tested() {
	local path="$1" ago="${2:-60}" status="${3:-pass}" suite="${4:-x}" major="${5:-5}" hash
	hash=$(compute_semantic_hash_blob "HEAD:$path")
	mkdir -p .claude/logs
	jq -nc --arg path "$path" --arg hash "$hash" --arg status "$status" --argjson ago "$ago" \
		--arg suite ".claude/tests/$suite.bats" --argjson major "$major" --arg own "$(compute_semantic_hash_blob "HEAD:.claude/tests/$suite.bats")" \
		'{ts: (now - $ago | todateiso8601), file: $suite, file_hash: $own, status: $status, shell_major: $major,
			tested_files: [{path: $path, hash: $hash}]}' \
		>>.claude/logs/bats-run.jsonl
}

# A change to a script in test scope, reviewed. The default branch has its two
# suites, unless the test wrote them.
script_change() {
	if [ ! -e .claude/tests/x.bats ]; then
		git checkout -q --detach origin/main
		mkdir -p .claude/tests
		touch .claude/tests/x.bats .claude/tests/y.bats
		branch_review_commit suites
		git push -q origin HEAD:main
		git fetch -q origin
		git checkout -q feat/b
		git rebase -q origin/main
	fi
	mkdir -p hooks
	printf '#!/bin/bash\n%s\n' "${1:-echo hi}" >hooks/x.sh
	branch_review_commit
	branch_review_reviewed
}

# --- the review ---------------------------------------------------------

@test "a branch without its review is refused, and told what to run" {
	gate
	[ "$status" -eq 1 ]
	assert_output_contains "feat/b has not been reviewed"
	assert_output_contains "run.sh start"
	assert_output_contains "Push refused"
}

@test "a reviewed branch is pushed" {
	branch_review_reviewed
	gate
	[ "$status" -eq 0 ]
	[ -z "$output" ]
}

@test "an open blocker is refused" {
	branch_review_reviewed '[{"n": 1, "level": "blocker", "path": "b.sh", "line": 3, "text": "breaks", "state": "open"}]'
	gate
	[ "$status" -eq 1 ]
	assert_output_contains "1  b.sh:3  breaks"
}

@test "a record that cannot be read is refused" {
	branch_review_reviewed
	echo '{' >"$(branch_review_dir . feat/b)/record.json"
	gate
	[ "$status" -eq 1 ]
	assert_output_contains "damaged"
}

@test "every pushed branch is asked, and one refusal refuses the push" {
	branch_review_reviewed
	git branch feat/c
	gate "refs/heads/feat/b $(git rev-parse HEAD) refs/heads/feat/b $ZERO40
refs/heads/feat/c $(git rev-parse HEAD) refs/heads/feat/c $ZERO40"
	[ "$status" -eq 1 ]
	assert_output_contains "feat/c has not been reviewed"
	assert_output_lacks "feat/b has not"
}

@test "a push of HEAD, or of a commit, is judged by the branch it goes to" {
	branch_review_reviewed
	gate "HEAD $(git rev-parse HEAD) refs/heads/feat/b $ZERO40"
	[ "$status" -eq 0 ]
	gate "$(git rev-parse HEAD) $(git rev-parse HEAD) refs/heads/feat/other $ZERO40"
	[ "$status" -eq 1 ]
	assert_output_contains "feat/other has not been reviewed"
}

@test "a real push from a worktree, through a symlinked hook, is judged by its own branch" {
	git checkout -q --detach
	git worktree add -q "$BATS_TEST_TMPDIR/wt" feat/b
	ln -s "$HOOK" .git/hooks/pre-push
	cd "$BATS_TEST_TMPDIR/wt"
	run git push origin feat/b
	[ "$status" -ne 0 ]
	assert_output_contains "feat/b has not been reviewed"
	branch_review_reviewed
	run git push origin feat/b
	[ "$status" -eq 0 ]
	run git push origin :feat/b
	[ "$status" -eq 0 ]
}

# --- the tests ----------------------------------------------------------

@test "a changed script without a test pass is refused, and named" {
	script_change
	gate
	[ "$status" -eq 1 ]
	assert_output_contains "no test pass at the content being pushed"
	assert_output_contains "  hooks/x.sh"
	assert_output_contains "scripts/test-touched.sh"
	assert_output_lacks "b.sh" # at the root, so out of test scope
}

@test "a pass is found in the log that scripts/test.sh writes" {
	mkdir -p _lib .claude/tests
	cp "$BATS_TEST_DIRNAME/../../../_lib/semantic-hash.sh" _lib/
	echo _lib/ >>.git/info/exclude
	cat >.claude/tests/x.bats <<-'EOF'
		#!/usr/bin/env bats
		# covers: hooks/x.sh
		@test "it runs" {
			bash hooks/x.sh
		}
	EOF
	script_change
	TEST_REPO_ROOT="$PWD" bash "$BATS_TEST_DIRNAME/../../../scripts/test.sh" "$PWD/.claude/tests/x.bats"
	gate
	[ "$status" -eq 0 ]
	# That was a pass of the suite as it was then.
	echo '@test "it does more" { false; }' >>.claude/tests/x.bats
	branch_review_commit
	gate
	[ "$status" -eq 1 ]
	assert_output_contains "  hooks/x.sh"
	assert_output_contains "  .claude/tests/x.bats"
}

@test "a pass at the pushed content counts for a day" {
	script_change
	tested hooks/x.sh 80000
	gate
	[ "$status" -eq 0 ]
	rm .claude/logs/bats-run.jsonl
	tested hooks/x.sh 90000
	gate
	[ "$status" -eq 1 ]
}

@test "a pass at other content, or a failure, does not count" {
	script_change
	tested hooks/x.sh
	script_change 'echo changed'
	gate
	[ "$status" -eq 1 ]
	assert_output_contains "  hooks/x.sh"
	tested hooks/x.sh 60 fail
	gate
	[ "$status" -eq 1 ]
}

@test "a suite's last result decides: a failure after a pass is refused" {
	script_change
	tested hooks/x.sh 18000 pass
	tested hooks/x.sh 300 fail
	gate
	[ "$status" -eq 1 ]
	assert_output_contains "  hooks/x.sh; failed last: scripts/test.sh .claude/tests/x.bats (bash 5)"
	# Another suite's pass does not make up for it.
	tested hooks/x.sh 200 pass y
	gate
	[ "$status" -eq 1 ]
	tested hooks/x.sh 100 pass
	gate
	[ "$status" -eq 0 ]
}

@test "a failure under one bash is not made up for by the other, or by the baseline" {
	local major row
	script_change
	tested hooks/x.sh 300 fail x 3
	tested hooks/x.sh 200 pass x 5
	for major in 3 5; do
		tested hooks/x.sh 400 pass y "$major"
		row=$(tail -n 1 .claude/logs/bats-run.jsonl)
		jq -c '. + {baseline: true}' <<<"$row" >>.claude/logs/bats-run.jsonl
	done
	gate
	[ "$status" -eq 1 ]
	assert_output_contains "failed last: scripts/test.sh --shell /bin/bash .claude/tests/x.bats"
	tested hooks/x.sh 100 pass x 3
	gate
	[ "$status" -eq 0 ]
	# Two modern ones do not stand in for each other either.
	tested hooks/x.sh 90 fail x 4
	tested hooks/x.sh 80 pass x 5
	gate
	[ "$status" -eq 1 ]
	assert_output_contains "failed last: scripts/test.sh .claude/tests/x.bats (bash 4)"
}

@test "a changed suite needs a pass of its own (#2726)" {
	script_change
	tested hooks/x.sh 60 pass y
	gate
	[ "$status" -eq 0 ]
	echo '# more' >>.claude/tests/x.bats
	branch_review_commit
	gate
	[ "$status" -eq 1 ]
	assert_output_contains "  .claude/tests/x.bats"
	assert_output_contains "scripts/test-touched.sh"
	assert_output_lacks "  hooks/x.sh"
	tested hooks/x.sh 60 fail x 3
	gate
	[ "$status" -eq 1 ]
	assert_output_contains "  .claude/tests/x.bats; failed last: scripts/test.sh --shell /bin/bash .claude/tests/x.bats (bash 3)"
	tested hooks/x.sh 50 pass x 3
	gate
	[ "$status" -eq 0 ]
}

@test "the failure of a suite that is gone does not count, and is no pass" {
	script_change
	tested hooks/x.sh 300 fail
	git rm -q .claude/tests/x.bats
	branch_review_commit
	gate
	[ "$status" -eq 1 ]
	assert_output_lacks "failed last"
	tested hooks/x.sh 400 pass y
	gate
	[ "$status" -eq 0 ]
}

@test "the weekly baseline counts, once it passed under both kinds of bash" {
	local row
	script_change
	tested hooks/x.sh 300000
	row=$(cat .claude/logs/bats-run.jsonl)
	jq -c '. + {baseline: true, shell_major: 3}' <<<"$row" >.claude/logs/bats-run.jsonl
	gate
	[ "$status" -eq 1 ]
	jq -c '. + {baseline: true, shell_major: 5}' <<<"$row" >>.claude/logs/bats-run.jsonl
	gate
	[ "$status" -eq 0 ]
}

# --- every suite that names the script (#2743) ---------------------------

# The default branch has two suites that name hooks/x.sh and, when one is given,
# a .claude/test-gate.yml of that text. The branch changes the script.
two_suites_name_it() {
	git checkout -q --detach origin/main
	mkdir -p .claude/tests
	printf '# covers: hooks/x.sh\n' >.claude/tests/x.bats
	printf '# covers: hooks/x.sh\n' >.claude/tests/y.bats
	[ -z "${1:-}" ] || printf '%s\n' "$1" >.claude/test-gate.yml
	branch_review_commit suites
	git push -q origin HEAD:main
	git fetch -q origin
	git checkout -q feat/b
	git rebase -q origin/main
	script_change
}

@test "without the setting one passing suite is enough, as before (#2743)" {
	two_suites_name_it
	tested hooks/x.sh
	gate
	[ "$status" -eq 0 ]
	[ -z "$output" ]
}

@test "where the repository asks for every suite, each one that names the script has to have passed (#2743)" {
	two_suites_name_it 'push_needs: every-suite'
	# Nothing ran: each suite is named. One failed: it is named as that, the other as not run.
	gate
	assert_output_contains "  hooks/x.sh; no pass yet: scripts/test.sh .claude/tests/x.bats; no pass yet: scripts/test.sh .claude/tests/y.bats"
	tested hooks/x.sh 120 fail
	gate
	assert_output_contains "  hooks/x.sh; failed last: scripts/test.sh .claude/tests/x.bats (bash 5); no pass yet: scripts/test.sh .claude/tests/y.bats"
	tested hooks/x.sh
	gate
	[ "$status" -eq 1 ]
	assert_output_contains "these have no test pass at the content being pushed"
	assert_output_contains "  hooks/x.sh; no pass yet: scripts/test.sh .claude/tests/y.bats"
	assert_output_lacks "scripts/test.sh .claude/tests/x.bats"
	assert_output_contains "Run their suites: scripts/test-touched.sh"
	tested hooks/x.sh 60 pass y
	gate
	[ "$status" -eq 0 ]
	[ -z "$output" ]
}

@test "a branch cannot switch the rule off for its own push, and can switch it on (#2743)" {
	two_suites_name_it 'push_needs: every-suite'
	git rm -q .claude/test-gate.yml
	branch_review_commit
	branch_review_reviewed
	tested hooks/x.sh
	gate
	[ "$status" -eq 1 ]
	assert_output_contains "no pass yet: scripts/test.sh .claude/tests/y.bats"
	echo 'push_needs: one-suite' >.claude/test-gate.yml
	branch_review_commit
	branch_review_reviewed
	gate
	[ "$status" -eq 1 ]
	assert_output_contains "no pass yet: scripts/test.sh .claude/tests/y.bats"
}

@test "a branch that brings the setting is held to it (#2743)" {
	two_suites_name_it
	echo 'push_needs: every-suite   # all of them' >.claude/test-gate.yml
	branch_review_commit
	branch_review_reviewed
	tested hooks/x.sh
	gate
	[ "$status" -eq 1 ]
	assert_output_contains "no pass yet: scripts/test.sh .claude/tests/y.bats"
}

@test "a word that the gate does not know is refused, not read as the default (#2743)" {
	two_suites_name_it 'push_needs: all'
	tested hooks/x.sh
	tested hooks/x.sh 60 pass y
	gate
	[ "$status" -eq 1 ]
	assert_output_contains ".claude/test-gate.yml of the pushed commit could not be read as, beside comments, the one line"
	assert_output_contains "cannot tell what in feat/b was tested"
	echo 'push_needs: "every-suite"' >.claude/test-gate.yml
	branch_review_commit
	branch_review_reviewed
	gate
	[ "$status" -eq 1 ]
	assert_output_contains "of the pushed commit could not be read as"
	# The push that corrects the file is not held to the base's, which says a word no gate
	# knows. With one-suite in the pushed commit the base's file is the one that is asked.
	echo 'push_needs: one-suite' >.claude/test-gate.yml
	branch_review_commit
	branch_review_reviewed
	gate
	[ "$status" -eq 0 ]
}

@test "a file that is not the one line beside comments is refused, so no typo switches the rule off (#2743)" {
	two_suites_name_it "$(printf '# push_needs: every-suite\n\npush_needs: one-suite   # the default\n')"
	tested hooks/x.sh
	gate
	[ "$status" -eq 0 ]
	[ -z "$output" ]
	local bad
	for bad in 'push_need: every-suite' 'push_needs : every-suite' '  push_needs: every-suite' '"push_needs": every-suite' $'push_needs:\n  every-suite' $'other: 1\npush_needs: every-suite' '# only a comment'; do
		printf '%s\n' "$bad" >.claude/test-gate.yml
		branch_review_commit
		branch_review_reviewed
		gate
		[ "$status" -eq 1 ] || return 1
		assert_output_contains "of the pushed commit could not be read as" || return 1
	done
}

@test "a changed suite needs its own pass and no other suite's, also where every suite is asked for (#2743)" {
	two_suites_name_it 'push_needs: every-suite'
	tested hooks/x.sh
	tested hooks/x.sh 60 pass y
	echo '# more' >>.claude/tests/y.bats
	branch_review_commit
	branch_review_reviewed
	gate
	[ "$status" -eq 1 ]
	assert_output_contains "  .claude/tests/y.bats"
	tested hooks/x.sh 60 pass y
	gate
	[ "$status" -eq 0 ]
}

@test "a _lib/test-pass.sh that cannot name the suites, or cannot tell, refuses the push where every suite is asked for (#2743)" {
	install_copy
	two_suites_name_it 'push_needs: every-suite'
	tested hooks/x.sh
	tested hooks/x.sh 60 pass y
	GATE="$REAL/hooks/pre-push-pipeline-gate.sh"
	gate
	[ "$status" -eq 0 ]
	sed -i.bak 's/^test_pass_suites_missing() {/an_older_lib_has_none() {/' "$REAL/_lib/test-pass.sh"
	gate
	[ "$status" -eq 1 ]
	assert_output_contains "too old to say which ones"
	mv "$REAL/_lib/test-pass.sh.bak" "$REAL/_lib/test-pass.sh"
	echo 'test_pass_suites_missing() { return 2; }' >>"$REAL/_lib/test-pass.sh"
	gate
	[ "$status" -eq 1 ]
	assert_output_contains "cannot tell what in feat/b was tested"
}

@test "damaged lines in the test log are passed over" {
	script_change
	mkdir -p .claude/logs
	printf 'not json\n[1]\n{"status": "pass"}\n{"status": "pass", "tested_files": "x"}\n' >.claude/logs/bats-run.jsonl
	gate
	[ "$status" -eq 1 ]
	assert_output_contains "  hooks/x.sh"
	tested hooks/x.sh
	echo '{"cut off' >>.claude/logs/bats-run.jsonl
	gate
	[ "$status" -eq 0 ]
}

@test "a deleted script, one whose code is the same, and one that says it needs no tests, are not asked for" {
	mkdir -p hooks
	echo 'echo old' >hooks/old.sh
	echo 'echo same' >hooks/same.sh
	branch_review_commit
	git push -q origin HEAD:main
	git fetch -q origin
	git rm -q hooks/old.sh
	printf '# a comment\necho same\n' >hooks/same.sh
	printf '#!/bin/bash\n# bats-required: 0  # a wrapper\necho hi\n' >hooks/x.sh
	branch_review_commit
	branch_review_reviewed
	gate
	[ "$status" -eq 0 ]
}

@test "a consumer's byte copy of a pinned plugin script was tested there, an edited one was not" {
	branch_review_consumer
	branch_review_reviewed
	gate
	[ "$status" -eq 0 ]
	echo 'echo changed here' >>.claude/hooks/x.sh
	branch_review_commit
	gate
	[ "$status" -eq 1 ]
	assert_output_contains "  .claude/hooks/x.sh"
}

@test "a script whose name is not ASCII is asked for like any other" {
	mkdir -p hooks
	echo 'echo hi' >"hooks/prüfen.sh"
	branch_review_commit
	branch_review_reviewed
	gate
	[ "$status" -eq 1 ]
	assert_output_contains "  hooks/prüfen.sh"
}

@test "the default branch's own scripts are not this branch's to test (#2665)" {
	branch_review_reviewed
	git checkout -q --detach origin/main
	mkdir -p hooks
	echo 'echo main' >hooks/main.sh
	branch_review_commit 'main moves on'
	git push -q origin HEAD:main
	git fetch -q origin
	git checkout -q feat/b
	gate
	[ "$status" -eq 0 ]
}

@test "a test scope that names nothing is refused, not passed" {
	script_change
	tested hooks/x.sh
	BATS_SCOPE_DIRS="hoooks" gate
	[ "$status" -eq 1 ]
	assert_output_contains "BATS_SCOPE_DIRS names no directory"
	BATS_SCOPE_DIRS="" gate
	[ "$status" -eq 1 ]
}

# --- tags and deletions -------------------------------------------------

@test "a release tag asks the repository's eligibility script" {
	local eligible=.claude/scripts/deploy/tag-eligibility.sh
	gate "refs/tags/v1.2.3 $(git rev-parse HEAD) refs/tags/v1.2.3 $ZERO40"
	[ "$status" -eq 0 ] # no such script here
	mkdir -p "$(dirname "$eligible")"
	printf '#!/bin/bash\necho "asked about $1"\nexit 1\n' >"$eligible"
	chmod +x "$eligible"
	gate "refs/tags/v1.2.3 $(git rev-parse HEAD) refs/tags/v1.2.3 $ZERO40"
	[ "$status" -eq 1 ]
	assert_output_contains "asked about v1.2.3"
	assert_output_contains "not eligible for release"
	gate "refs/tags/nightly $(git rev-parse HEAD) refs/tags/nightly $ZERO40"
	[ "$status" -eq 0 ]
	printf '#!/bin/bash\nexit 0\n' >"$eligible"
	gate "refs/tags/v1.2.3 $(git rev-parse HEAD) refs/tags/v1.2.3 $ZERO40"
	[ "$status" -eq 0 ]
}

@test "deleting a branch or a tag needs nothing" {
	gate "(delete) $ZERO40 refs/heads/feat/old $(git rev-parse HEAD)
(delete) $ZERO40 refs/tags/v1.0.0 $(git rev-parse HEAD)"
	[ "$status" -eq 0 ]
}

# --- how it is installed ------------------------------------------------

# .git/hooks/pre-push is a link to the hook, at another depth (#2252). Each of
# these installs is asked about an unreviewed branch: the answer shows that the
# libraries beside the real hook were found.
install_copy() {
	REAL="$BATS_TEST_TMPDIR/real"
	mkdir -p "$REAL/hooks" "$REAL/_lib" "$BATS_TEST_TMPDIR/link/deeper"
	cp "$HOOK" "$REAL/hooks/"
	cp "$BATS_TEST_DIRNAME"/../../../_lib/{branch-review,review-base,bats-scope,test-pass,semantic-hash,pipeline-skip}.sh "$REAL/_lib/"
	GATE="$BATS_TEST_TMPDIR/link/deeper/pre-push"
}

@test "installed as a relative, an absolute and a chained symlink, it finds its libraries (#2252)" {
	local n
	install_copy
	for n in 1 2 3; do
		rm -f "$GATE"
		case "$n" in
		1) ln -s ../../real/hooks/pre-push-pipeline-gate.sh "$GATE" ;;
		2) ln -s "$REAL/hooks/pre-push-pipeline-gate.sh" "$GATE" ;;
		3)
			mkdir -p "$BATS_TEST_TMPDIR/hop"
			ln -s ../real/hooks/pre-push-pipeline-gate.sh "$BATS_TEST_TMPDIR/hop/one"
			ln -s ../../hop/one "$GATE"
			;;
		esac
		gate
		[ "$status" -eq 1 ]
		assert_output_contains "feat/b has not been reviewed"
	done
}

@test "a library that is not there refuses the push (#2252)" {
	install_copy
	script_change
	tested hooks/x.sh
	GATE="$REAL/hooks/pre-push-pipeline-gate.sh"
	gate
	[ "$status" -eq 0 ]
	local lib
	for lib in bats-scope test-pass semantic-hash; do
		mv "$REAL/_lib/$lib.sh" "$REAL/"
		gate
		[ "$status" -eq 1 ]
		assert_output_contains "$lib.sh did not load"
		mv "$REAL/$lib.sh" "$REAL/_lib/"
	done
	rm "$REAL/_lib/review-base.sh"
	gate
	[ "$status" -eq 1 ]
	assert_output_contains "review-base.sh did not load"
	rm "$REAL/_lib/branch-review.sh"
	gate
	[ "$status" -eq 1 ]
	assert_output_contains "branch-review.sh did not load"
}

@test "links that lead back to themselves do not hang the push (#2252)" {
	install_copy
	ln -s ../../real/hooks/pre-push-pipeline-gate.sh "$BATS_TEST_TMPDIR/link/deeper/pre-push"
	# A readlink that names the link itself, up to its 100th call: without an
	# end of its own, the hook fails here and does not run for ever.
	mkdir "$BATS_TEST_TMPDIR/bin"
	cat >"$BATS_TEST_TMPDIR/bin/readlink" <<-EOF
		#!/bin/sh
		echo x >>"$BATS_TEST_TMPDIR/hops"
		[ "\$(wc -l <"$BATS_TEST_TMPDIR/hops")" -lt 100 ] && echo pre-push
	EOF
	chmod +x "$BATS_TEST_TMPDIR/bin/readlink"
	PATH="$BATS_TEST_TMPDIR/bin:$PATH" gate
	[ "$status" -eq 1 ]
	assert_output_contains "branch-review.sh did not load"
	[ "$(wc -l <"$BATS_TEST_TMPDIR/hops")" -eq 40 ]
}

@test "outside a work tree it refuses (#2263)" {
	cd "$BATS_TEST_TMPDIR"
	gate "refs/heads/x $ZERO40 refs/heads/x $ZERO40"
	[ "$status" -eq 1 ]
	assert_output_contains "cannot resolve the repository root"
}

# --- the owner's skip ---------------------------------------------------

@test "a skip is let through once it is in the log" {
	local log="$BATS_TEST_TMPDIR/skip.jsonl"
	PIPELINE_GATE_SKIP=1 PIPELINE_GATE_SKIP_REASON="CodeRabbit is down" SKIP_LOG="$log" gate
	[ "$status" -eq 0 ]
	assert_output_contains "skipped"
	[ "$(jq -r '.gate, .reason' "$log")" = "pre-push
CodeRabbit is down" ]
}

@test "a skip that cannot be logged is refused (#2567)" {
	# A file where the directory should be fails for every user, root too.
	: >"$BATS_TEST_TMPDIR/file"
	PIPELINE_GATE_SKIP=1 SKIP_LOG="$BATS_TEST_TMPDIR/file/skip.jsonl" gate
	[ "$status" -eq 1 ]
	assert_output_contains "could not be logged"
}

@test "without the log writer a skip is refused, and a program of its name does not stand in (#2567)" {
	install_copy
	rm "$REAL/_lib/pipeline-skip.sh"
	GATE="$REAL/hooks/pre-push-pipeline-gate.sh"
	mkdir "$BATS_TEST_TMPDIR/bin"
	printf '#!/bin/bash\nexit 0\n' >"$BATS_TEST_TMPDIR/bin/pipeline_skip_log"
	chmod +x "$BATS_TEST_TMPDIR/bin/pipeline_skip_log"
	PIPELINE_GATE_SKIP=1 PATH="$BATS_TEST_TMPDIR/bin:$PATH" gate
	[ "$status" -eq 1 ]
	assert_output_contains "cannot be logged"
}

# --- the wiring advisory (#228) -----------------------------------------

# scripts/discover-orphan-hooks.sh, that says so and exits <rc>.
detector() {
	mkdir -p scripts
	printf '#!/bin/bash\necho "STUB ORPHAN OUTPUT"\nexit %s\n' "$1" >scripts/discover-orphan-hooks.sh
	chmod +x scripts/discover-orphan-hooks.sh
}

@test "hooks that are not wired are reported, and do not refuse the push" {
	branch_review_reviewed
	detector 1
	gate
	[ "$status" -eq 0 ]
	assert_output_contains "hook-wiring drift"
	assert_output_contains "STUB ORPHAN OUTPUT"
	assert_output_contains "register-hook.sh --all-auto-register"
	ORPHAN_HOOK_CHECK_SKIP=1 gate
	[ "$status" -eq 0 ]
	[ -z "$output" ]
	detector 0
	gate
	[ "$status" -eq 0 ]
	[ -z "$output" ]
}

@test "a detector that cannot run is not reported as drift" {
	branch_review_reviewed
	detector 2
	gate
	[ "$status" -eq 0 ]
	assert_output_contains "could not run"
	assert_output_lacks "hook-wiring drift"
	assert_output_lacks "register-hook.sh"
}
