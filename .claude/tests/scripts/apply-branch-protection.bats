#!/usr/bin/env bats
# covers: scripts/apply-branch-protection.sh _lib/label-rules.sh
#
# Tests for the SSOT → GitHub branch-protection applicator (#172) and for the
# weekly check of it (#2720). gh is a stub that answers from files in $GH, and
# writes down what it was asked. The script runs in a repository that is not
# the plugin's, as it does for a consumer.

load ../assert

setup() {
	SCRIPT="$BATS_TEST_DIRNAME/../../../scripts/apply-branch-protection.sh"
	export GH="$BATS_TEST_TMPDIR/gh"
	mkdir -p "$GH" "$BATS_TEST_TMPDIR/bin" "$BATS_TEST_TMPDIR/repo/.github"
	cd "$BATS_TEST_TMPDIR/repo" || return 1
	git init -q .
	cat >"$BATS_TEST_TMPDIR/bin/gh" <<-'EOF'
		#!/bin/bash
		echo "$*" >>"$GH/calls"
		answer() { cat "$GH/$1" 2>/dev/null || { cat "$GH/error" >&2 && exit 1; }; }
		case "$*" in
		*"--jq .owner.login") echo testowner ;;
		*"--jq .name") echo testrepo ;;
		"api --method PUT "*) cat >"$GH/put" && [ ! -e "$GH/error" ] || answer none ;;
		"api repos/testowner/testrepo/branches/main") answer branch ;;
		"api --paginate repos/testowner/testrepo/rules/branches/main"*) answer rules ;;
		"api repos/testowner/testrepo/branches/main/protection") answer protection ;;
		"issue list "*) answer issues ;;
		"label create no-plan") : >"$GH/label" ;;
		"issue create "*"--label no-plan "*) [ -e "$GH/label" ] && cat >"$GH/text" ;;
		"issue create "*) cat >"$GH/text" ;;
		"issue edit "*) cat >"$GH/text" ;;
		"issue close "*) ;;
		*) exit 99 ;;
		esac
	EOF
	chmod +x "$BATS_TEST_TMPDIR/bin/gh"
	PATH="$BATS_TEST_TMPDIR/bin:$PATH"
	listed CodeRabbit gitleaks
	enforced CodeRabbit -- gitleaks
	echo '[]' >"$GH/issues"
}

# The list of the repository.
listed() {
	printf '%s\n' "$@" | jq -Rn '{required: [inputs | {check_name: .}]}' >.github/required-checks-list.yml
}

# What GitHub requires: by branch protection, and behind -- by two rulesets,
# which the answer holds on a page each.
enforced() {
	local by_branch=()
	while [ "$#" -gt 0 ] && [ "$1" != "--" ]; do
		by_branch+=("$1")
		shift
	done
	[ "$#" -eq 0 ] || shift
	jq -n '{protected: true, protection: {required_status_checks: {contexts: $ARGS.positional}}}' \
		--args ${by_branch[@]+"${by_branch[@]}"} >"$GH/branch"
	{
		echo '[{"type": "pull_request"}]'
		jq -n '[{type: "required_status_checks", parameters: {required_status_checks: [$ARGS.positional[] | {context: .}]}}]' --args "$@"
	} >"$GH/rules"
}

# rules [LINE...]: the repository's own label rules, with the lines that are added to them.
rules() {
	cat >.github/label-rules.yml <<-'EOF'
		schema_version: 1
		groups:
		  type:
		    labels: [bug, task]
		  area:
		    prefix: "area:"
		  priority:
		    prefix: "priority:"
		kinds:
		  bug: bug
		  task: task
	EOF
	[ "$#" -eq 0 ] || printf '%s\n' "$@" >>.github/label-rules.yml
}

apply() { run bash "$SCRIPT" "$@"; }
wrote() { grep -E '^(issue (create|edit|close)|api --method)' "$GH/calls" || true; }

@test "exits 0 when --help" {
	apply --help
	[ "$status" -eq 0 ]
	assert_output_contains "Applies the required-checks list"
}

@test "exits 2 on an unknown argument, and on --issue without --check" {
	apply --bogus
	[ "$status" -eq 2 ]
	assert_output_contains "unknown arg: --bogus"
	apply --issue
	[ "$status" -eq 2 ]
	assert_output_contains "--issue goes with --check"
	[ ! -e "$GH/calls" ]
}

@test "exits 2 without a list, with an empty one and with a double name" {
	listed gitleaks gitleaks
	apply --check
	[ "$status" -eq 2 ]
	assert_output_contains "duplicate check_names"
	echo 'required: []' >.github/required-checks-list.yml
	apply --check
	[ "$status" -eq 2 ]
	assert_output_contains ".required[] is empty"
	rm .github/required-checks-list.yml
	apply --check
	[ "$status" -eq 2 ]
	assert_output_contains "SSOT missing at"
	cd "$BATS_TEST_TMPDIR"
	apply --check
	[ "$status" -eq 2 ]
	assert_output_contains "not in a git repository"
}

@test "--check: branch protection and the rulesets count together" {
	apply --check
	[ "$status" -eq 0 ]
	assert_output_contains "GitHub enforces every check of the list on testowner/testrepo:main, and no other"
	mkdir deeper
	cd deeper
	apply --check
	[ "$status" -eq 0 ]
	# The same check by both is one check.
	enforced CodeRabbit gitleaks -- gitleaks
	apply --check
	[ "$status" -eq 0 ]
	# Without --issue, it has nothing to do with issues.
	[ "$(grep -c '^issue' "$GH/calls")" -eq 0 ]
}

@test "--check: an entry that is not enforced on purpose is no drift, until GitHub requires it" {
	jq '.required += [{check_name: "validate", enforced: false}]' .github/required-checks-list.yml >"$GH/list"
	cp "$GH/list" .github/required-checks-list.yml
	apply --check
	[ "$status" -eq 0 ]
	enforced CodeRabbit validate -- gitleaks
	apply --check
	[ "$status" -eq 1 ]
	assert_output_contains "not on the list: validate"
}

@test "--check names what is not enforced, and what is not on the list" {
	listed CodeRabbit "lint" verify
	enforced CodeRabbit "lint (mac)" -- gitleaks
	apply --check
	[ "$status" -eq 1 ]
	assert_output_contains "DRIFT on testowner/testrepo:main"
	assert_output_contains "GitHub does not require it to pass: lint, verify"
	assert_output_contains "not on the list: gitleaks, lint (mac)"
	[ -z "$(wrote)" ]
}

@test "--check: a branch without any rule enforces nothing" {
	enforced --
	echo '[]' >"$GH/rules"
	apply --check
	[ "$status" -eq 1 ]
	assert_output_contains "GitHub does not require it to pass: CodeRabbit, gitleaks"
	assert_output_lacks "not on the list"
}

@test "--check: an answer it cannot read is neither a match nor a drift" {
	echo '{"message": "moved"}' >"$GH/branch"
	apply --check --issue
	[ "$status" -eq 3 ]
	assert_output_contains "cannot read what GitHub enforces"
	enforced CodeRabbit
	rm "$GH/rules"
	echo "HTTP 403: rate limited" >"$GH/error"
	apply --check --issue
	[ "$status" -eq 3 ]
	assert_output_contains "cannot read what GitHub enforces: HTTP 403"
	assert_output_lacks "DRIFT"
	[ -z "$(wrote)" ]
}

@test "--check --issue opens one issue, brings it up to date, and closes it" {
	local title="GitHub does not enforce exactly the checks in .github/required-checks-list.yml"
	listed CodeRabbit gitleaks verify
	echo '[{"number": 4, "title": "GitHub does not enforce something else"}]' >"$GH/issues"
	apply --check --issue
	[ "$status" -eq 1 ]
	[ "$(wrote)" = "issue create --title $title --label no-plan --body-file -" ]
	grep -q 'does not require it to pass: verify$' "$GH/text"

	jq -n --arg t "$title" '[{number: 4, title: "x"}, {number: 5, title: $t}]' >"$GH/issues"
	rm "$GH/calls"
	listed CodeRabbit gitleaks verify pr-lint
	apply --check --issue
	[ "$status" -eq 1 ]
	[ "$(wrote)" = "issue edit 5 --body-file -" ]
	grep -q 'does not require it to pass: verify, pr-lint$' "$GH/text"

	rm "$GH/calls"
	listed CodeRabbit gitleaks
	apply --check --issue
	[ "$status" -eq 0 ]
	[ "$(wrote)" = "issue close 5 --comment They match again." ]

	# Nothing open, nothing to close.
	echo '[]' >"$GH/issues"
	rm "$GH/calls"
	apply --check --issue
	[ "$status" -eq 0 ]
	[ -z "$(wrote)" ]
}

@test "--check --issue: with label rules the issue carries the labels they name, and no label is made (#2740)" {
	local title="GitHub does not enforce exactly the checks in .github/required-checks-list.yml"
	rules 'filers:' '  settings-check: [task, "area:infrastructure", "priority:p1"]'
	listed CodeRabbit gitleaks verify
	apply --check --issue
	[ "$status" -eq 1 ] || return 1
	[ "$(wrote)" = "issue create --title $title --label task --label area:infrastructure --label priority:p1 --body-file -" ] || return 1
	[ "$(grep -c '^label create' "$GH/calls")" = "0" ] || return 1
	[ "$(grep -c 'does not require it to pass: verify$' "$GH/text")" = "1" ] || return 1
	assert_output_lacks "no-plan"
}

@test "--check --issue: rules with no entry for this script file as before, and say so (#2740)" {
	local title="GitHub does not enforce exactly the checks in .github/required-checks-list.yml"
	rules
	listed CodeRabbit gitleaks verify
	apply --check --issue
	[ "$status" -eq 1 ] || return 1
	[ "$(wrote)" = "issue create --title $title --label no-plan --body-file -" ] || return 1
	[ "$(grep -c '^label create no-plan$' "$GH/calls")" = "1" ] || return 1
	assert_output_contains "names no labels for this issue (filers.settings-check): it is filed with no-plan"
	# An entry for another script is none for this one.
	rm "$GH/calls" "$GH/label"
	rules 'filers:' '  another: [task]'
	apply --check --issue
	[ "$status" -eq 1 ] || return 1
	[ "$(wrote)" = "issue create --title $title --label no-plan --body-file -" ] || return 1
}

@test "--check --issue: rules that can't be read file nothing (#2740)" {
	echo 'schema_version: 7' >.github/label-rules.yml
	listed CodeRabbit gitleaks verify
	apply --check --issue
	[ "$status" -eq 3 ] || return 1
	assert_output_contains "schema_version is not 1"
	assert_output_contains "could not write the issue"
	[ -z "$(wrote)" ] || return 1
	[ "$(grep -c '^label create' "$GH/calls")" = "0" ] || return 1
	# The check itself, without --issue, needs no rules.
	apply --check
	[ "$status" -eq 1 ] || return 1
	assert_output_contains "DRIFT"
}

@test "--check --issue: an entry that breaks the rules, or a label list that can't be read, files nothing (#2740)" {
	# The commit check holds an entry to the rules, but only where a repository lists it.
	rules 'filers:' '  settings-check: [task]'
	listed CodeRabbit gitleaks verify
	apply --check --issue
	[ "$status" -eq 3 ] || return 1
	assert_output_contains "(filers.settings-check: task) break its own rules"
	assert_output_contains "no area label"
	assert_output_contains "no priority label"
	[ -z "$(wrote)" ] || return 1
	[ "$(grep -c '^label create' "$GH/calls")" = "0" ] || return 1
	# A label that the repository's list lacks.
	printf -- '- name: "%s"\n' task area:infrastructure >.github/labels.yml
	rules 'filers:' '  settings-check: [task, "area:infrastructure", "priority:p1"]'
	apply --check --issue
	[ "$status" -eq 3 ] || return 1
	assert_output_contains "not a label of .github/labels.yml: priority:p1"
	[ -z "$(wrote)" ] || return 1
	# A label list that can't be read: the run names that file, and not the rules.
	echo '[{"color": "ffffff"}]' >.github/labels.yml
	apply --check --issue
	[ "$status" -eq 3 ] || return 1
	assert_output_contains "labels.yml is not a list of labels that each have a name"
	assert_output_contains "label rules could not be loaded"
	assert_output_lacks "label-rules.yml could not be read"
	[ -z "$(wrote)" ] || return 1
}

@test "--check --issue: an open issue that breaks the rules takes what it lacks of the entry's labels (#2740)" {
	local title="GitHub does not enforce exactly the checks in .github/required-checks-list.yml"
	local all="--add-label task --add-label area:infrastructure --add-label priority:p1"
	rules 'filers:' '  settings-check: [task, "area:infrastructure", "priority:p1"]'
	listed CodeRabbit gitleaks verify
	# open_with LABEL...: the issue is open with these labels, and the check runs.
	open_with() {
		jq -n --arg t "$title" '[{number: 5, title: $t, labels: [$ARGS.positional[] | {name: .}]}]' --args "$@" >"$GH/issues"
		rm -f "$GH/calls"
		apply --check --issue
	}
	# From before the entry: with no-plan, or with no label once a label sync took that away.
	open_with no-plan
	[ "$status" -eq 1 ] || return 1
	[ "$(wrote)" = "issue edit 5 --body-file - $all" ] || return 1
	[ "$(grep -c 'does not require it to pass: verify$' "$GH/text")" = "1" ] || return 1
	open_with
	[ "$(wrote)" = "issue edit 5 --body-file - $all" ] || return 1
	# A label that somebody gave stands: its group gets no second one, and nothing is taken off.
	open_with no-plan priority:p0
	[ "$(wrote)" = "issue edit 5 --body-file - --add-label task --add-label area:infrastructure" ] || return 1
	# One that keeps the rules is only brought up to date, whatever else it carries.
	open_with task area:infrastructure priority:p0 no-plan
	[ "$(wrote)" = "issue edit 5 --body-file -" ] || return 1
	# Without an entry, and with rules that can't be loaded, its labels are left and its text is written.
	rules
	open_with no-plan
	[ "$status" -eq 1 ] || return 1
	[ "$(wrote)" = "issue edit 5 --body-file -" ] || return 1
	assert_output_lacks "it is filed with no-plan"
	echo 'schema_version: 7' >.github/label-rules.yml
	open_with no-plan
	[ "$status" -eq 1 ] || return 1
	[ "$(wrote)" = "issue edit 5 --body-file -" ] || return 1
	assert_output_contains "schema_version is not 1"
	rules 'filers:' '  settings-check: [task]'
	open_with no-plan
	[ "$status" -eq 1 ] || return 1
	[ "$(wrote)" = "issue edit 5 --body-file -" ] || return 1
	assert_output_contains "break its own rules"
}

@test "--check --issue: the library is found under .claude where the script is the repository's own, and its absence files nothing (#2740)" {
	local title="GitHub does not enforce exactly the checks in .github/required-checks-list.yml"
	mkdir -p scripts .claude/_lib
	cp "$SCRIPT" scripts/apply-branch-protection.sh
	rules 'filers:' '  settings-check: [task, "area:infrastructure", "priority:p1"]'
	listed CodeRabbit gitleaks verify
	# Rules, and no library to read them with: the issue's labels are not known.
	run bash scripts/apply-branch-protection.sh --check --issue
	[ "$status" -eq 3 ] || return 1
	assert_output_contains "the library that reads it (_lib/label-rules.sh) is not with this script"
	[ -z "$(wrote)" ] || return 1
	cp "$BATS_TEST_DIRNAME/../../../_lib/label-rules.sh" .claude/_lib/
	run bash scripts/apply-branch-protection.sh --check --issue
	[ "$status" -eq 1 ] || return 1
	[ "$(wrote)" = "issue create --title $title --label task --label area:infrastructure --label priority:p1 --body-file -" ] || return 1
}

@test "--check --issue: issues that cannot be read fail the run" {
	rm "$GH/issues"
	echo "HTTP 403: no access to issues" >"$GH/error"
	apply --check --issue
	[ "$status" -eq 3 ]
	assert_output_contains "could not look for an open issue"
	listed CodeRabbit
	apply --check --issue
	[ "$status" -eq 3 ]
	assert_output_contains "DRIFT"
	assert_output_contains "could not write the issue"
	[ -z "$(wrote)" ]
}

@test "--dry-run prints checks-array body, for a branch that is not protected yet" {
	echo "gh: Branch not protected (HTTP 404)" >"$GH/error"
	apply --dry-run
	[ "$status" -eq 0 ]
	assert_output_contains "DRY RUN"
	[ "$(sed '/^#/d' <<<"$output" | jq -c .required_status_checks)" = \
		'{"strict":true,"checks":[{"context":"CodeRabbit","app_id":-1},{"context":"gitleaks","app_id":-1}]}' ]
	[ -z "$(wrote)" ]
}

@test "applying the list changes the checks and nothing else" {
	# `strict` off stays off, and a check stays with the app that reports it.
	echo '{"required_status_checks": {"strict": false, "checks": [{"context": "gitleaks", "app_id": 15368}, {"context": "old", "app_id": 1}]},
		"enforce_admins": {"enabled": true}, "required_conversation_resolution": {"enabled": true},
		"required_pull_request_reviews": {"required_approving_review_count": 1}}' >"$GH/protection"
	apply
	[ "$status" -eq 0 ]
	assert_output_contains "updated to match SSOT (2 required checks)"
	[ "$(wrote)" = "api --method PUT repos/testowner/testrepo/branches/main/protection --input -" ]
	[ "$(jq -c .required_status_checks "$GH/put")" = \
		'{"strict":false,"checks":[{"context":"CodeRabbit","app_id":-1},{"context":"gitleaks","app_id":15368}]}' ]
	[ "$(jq -c '[.enforce_admins, .required_conversation_resolution, .allow_deletions, .required_pull_request_reviews]' "$GH/put")" = \
		'[true,true,false,{"required_approving_review_count":1}]' ]
}

@test "a refused read or write of the settings exits 3 with GitHub's words" {
	echo '{"message": "Must have admin rights"}' >"$GH/error"
	apply
	[ "$status" -eq 3 ]
	assert_output_contains "Must have admin rights"
	[ -z "$(wrote)" ]
	echo '{}' >"$GH/protection"
	apply
	[ "$status" -eq 3 ]
	assert_output_contains "PUT failed"
	assert_output_contains "Must have admin rights"
}
