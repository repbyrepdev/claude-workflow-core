#!/usr/bin/env bats
# covers: scripts/try-check-tools.sh scripts/bootstrap-repo.sh
#
# A check tool's new version is tried on every file before it goes in (#2750).
# A stand-in for pre-commit keeps what the tools would get to see.

load ../assert

setup() {
	REPO_ROOT=$(cd "$BATS_TEST_DIRNAME/../../.." && pwd)
	SCRIPT="$REPO_ROOT/scripts/try-check-tools.sh"
	# Inside `git commit`, a hook's GIT_DIR would point these git calls at the
	# real repository.
	local git_env
	git_env=$(git rev-parse --local-env-vars) || return 1
	[ -n "$git_env" ] || return 1
	# shellcheck disable=SC2086 # one variable name per word
	unset $git_env SKIP TRY_WITH GITHUB_ACTIONS
	export PRE_COMMIT=1 # pre-commit sets it for every hook that it runs
	export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t

	export SEEN="$BATS_TEST_TMPDIR/seen"
	mkdir -p "$SEEN" "$BATS_TEST_TMPDIR/bin" "$BATS_TEST_TMPDIR/repo"
	cat >"$BATS_TEST_TMPDIR/bin/pre-commit" <<-'EOF'
		#!/bin/bash
		set -u
		echo "$*" >>"$SEEN/calls"
		if [ "$1" = validate-config ]; then exit "${CONFIG_RC:-0}"; fi
		git diff --cached --name-only >"$SEEN/staged"
		echo "${SKIP-none}" >"$SEEN/skip"
		[ -z "${WRITES:-}" ] || echo formatted >>"$WRITES"
		for last; do :; done
		cp "$last" "$SEEN/config"
		exit "${TOOL_RC:-0}"
	EOF
	chmod +x "$BATS_TEST_TMPDIR/bin/pre-commit"
	PATH="$BATS_TEST_TMPDIR/bin:$PATH"

	cd "$BATS_TEST_TMPDIR/repo" || return 1
	git init -q -b main
	git config commit.gpgsign false
	git config core.hooksPath /dev/null
	git config core.excludesFile /dev/null
	cat >.pre-commit-config.yaml <<-'EOF'
		exclude: ^vendor/
		repos:
		  - repo: https://github.com/example/lint
		    rev: v1
		    hooks:
		      - id: lint
		  - repo: https://github.com/example/format
		    rev: v1
		    hooks:
		      - id: format
		        args: [-d]
		  - repo: https://github.com/repbyrepdev/claude-workflow-core
		    rev: v0.1.0
		    hooks:
		      - id: bash-safety
		  - repo: local
		    hooks:
		      - id: own
		        entry: own.sh
	EOF
	mkdir sub
	echo one >a.sh
	echo two >sub/b.sh
	echo /kept >.gitignore
	echo three >kept
	git add -Af && git commit -qm first
}

# sed on the config, in place, as a commit of its own.
change() {
	sed "$1" .pre-commit-config.yaml >"$BATS_TEST_TMPDIR/new"
	! cmp -s "$BATS_TEST_TMPDIR/new" .pre-commit-config.yaml || return 1
	cp "$BATS_TEST_TMPDIR/new" .pre-commit-config.yaml
	git commit -qam "${2:-change}"
}

# The hooks that were tried, in one line.
tried() {
	[ -f "$SEEN/config" ] || return 0
	jq -r '[.repos[].hooks[].id] | join(" ")' "$SEEN/config"
}

is() { # $1 = got, $2 = wanted
	[ "$1" = "$2" ] && return 0
	printf 'got:    %s\nwanted: %s\n' "$1" "$2"
	return 1
}

@test "no tool changed: none runs, and pre-commit still reads the config" {
	echo more >>a.sh
	git commit -qam second
	run "$SCRIPT"
	[ "$status" -eq 0 ] || return 1
	assert_output_contains "no check tool changed since HEAD^1, nothing to try" || return 1
	is "$(cat "$SEEN/calls")" "validate-config .pre-commit-config.yaml"
}

@test "a new version is tried alone, on a copy where every file is staged" {
	change '/example\/lint/{n;s/v1/v2/;}'
	run "$SCRIPT"
	[ "$status" -eq 0 ] || return 1
	assert_output_contains "https://github.com/example/lint v2: lint" || return 1
	assert_output_contains "every file passes" || return 1
	is "$(tried)" lint || return 1
	# The config's own settings hold for the trial too.
	is "$(jq -r .exclude "$SEEN/config")" '^vendor/' || return 1
	# `kept` is tracked though .gitignore names it.
	is "$(sort "$SEEN/staged" | tr '\n' ' ')" ".gitignore .pre-commit-config.yaml a.sh kept sub/b.sh "
}

@test "a changed argument counts like a new version" {
	change 's/\[-d\]/[-d, -s]/'
	run "$SCRIPT"
	[ "$status" -eq 0 ] || return 1
	is "$(tried)" format
}

@test "this plugin's pin and a repository's own hooks are not tried" {
	change 's/v0\.1\.0/v0.2.0/; s/own\.sh/other.sh/'
	run "$SCRIPT"
	[ "$status" -eq 0 ] || return 1
	assert_output_contains "nothing to try" || return 1
	is "$(tried)" ""
}

@test "a tool that flags a file fails the check, and the checkout stays as it was" {
	change '/example\/format/{n;s/v1/v2/;}'
	TOOL_RC=1 WRITES=a.sh run "$SCRIPT"
	[ "$status" -eq 1 ] || return 1
	assert_output_contains "flags files as they are" || return 1
	assert_output_lacks "::error::" || return 1
	assert_output_lacks "every file passes" || return 1
	is "$(git status --porcelain)" "" || return 1
	GITHUB_ACTIONS=true TOOL_RC=1 run "$SCRIPT"
	[ "$status" -eq 1 ] || return 1
	assert_output_contains "::error::"
}

@test "--all tries each tool of another project, changed or not" {
	run "$SCRIPT" --all
	[ "$status" -eq 0 ] || return 1
	is "$(tried)" "lint format"
}

@test "a tool that is kept for another stage is tried too" {
	# pre-commit would pass over it, and end as if it had run.
	change 's/- id: lint/- {id: lint, stages: [manual]}/; s/^exclude:.*/default_stages: [pre-push]/'
	run "$SCRIPT" --all
	[ "$status" -eq 0 ] || return 1
	is "$(jq -c '[.repos[].hooks[] | [.id, .stages]]' "$SEEN/config")" '[["lint",["pre-commit"]],["format",["pre-commit"]]]'
}

@test "a repository with hooks of its own only has nothing to try" {
	printf 'repos:\n  - repo: local\n    hooks: [{id: own, entry: own.sh}]\n' >.pre-commit-config.yaml
	git commit -qam own
	run "$SCRIPT" --all
	[ "$status" -eq 0 ] || return 1
	assert_output_contains "no check tool here, nothing to try"
}

@test "a tool that is new is tried, and so is each in a config that is new" {
	git rm -q --cached .pre-commit-config.yaml
	git commit -qm "no config"
	git add -f .pre-commit-config.yaml
	git commit -qm "config again"
	run "$SCRIPT"
	[ "$status" -eq 0 ] || return 1
	is "$(tried)" "lint format" || return 1
	printf '  - repo: https://github.com/example/new\n    rev: v1\n    hooks: [{id: new}]\n' >>.pre-commit-config.yaml
	git commit -qam "one more"
	run "$SCRIPT"
	[ "$status" -eq 0 ] || return 1
	is "$(tried)" new
}

@test "on GitHub's merge commit it compares with the main that a pull request goes into" {
	git switch -qc update
	change '/example\/lint/{n;s/v1/v2/;}'
	git switch -q main
	change '/example\/format/{n;s/v1/v3/;}' # main moved on meanwhile
	git merge -q --no-edit update
	run "$SCRIPT"
	[ "$status" -eq 0 ] || return 1
	is "$(tried)" lint || return 1
	# By hand, on the branch itself, with a commit after the tool's.
	git switch -q update
	echo more >>a.sh
	git commit -qam more
	run "$SCRIPT" --base main~2
	[ "$status" -eq 0 ] || return 1
	is "$(tried)" lint
}

@test "it fails when it can't tell" {
	run "$SCRIPT" # one commit, as in a checkout without fetch-depth: 2
	[ "$status" -eq 2 ] || return 1
	assert_output_contains "fetch-depth: 2" || return 1
	run "$SCRIPT" --base
	[ "$status" -eq 2 ] || return 1
	run "$SCRIPT" --alll
	[ "$status" -eq 2 ] || return 1
	CONFIG_RC=1 run "$SCRIPT" --all
	[ "$status" -eq 2 ] || return 1
	assert_output_contains "pre-commit can't read" || return 1
	local text
	for text in '' 'repos: [' 'exclude: x'; do
		printf '%s\n' "$text" >.pre-commit-config.yaml
		git commit -qam broken
		run "$SCRIPT" --all
		[ "$status" -eq 2 ] || { echo "passes with: $text" && return 1; }
	done
	git revert --no-edit HEAD~3..HEAD >/dev/null
	run "$SCRIPT" --base HEAD~1
	[ "$status" -eq 2 ] || return 1
	assert_output_contains "at HEAD~1" || return 1
	git rm -q .pre-commit-config.yaml
	run "$SCRIPT" --all
	[ "$status" -eq 2 ] || return 1
	cd "$BATS_TEST_TMPDIR" || return 1
	run "$SCRIPT" --all
	[ "$status" -eq 2 ] || return 1
	[ ! -f "$SEEN/config" ]
}

@test "no tool is left out because SKIP names it" {
	SKIP=lint run "$SCRIPT" --all
	[ "$status" -eq 0 ] || return 1
	is "$(cat "$SEEN/skip")" none
}

@test "TRY_WITH says how to start pre-commit" {
	rm "$BATS_TEST_TMPDIR/bin/pre-commit"
	printf '#!/bin/bash\nset -u\necho "$*" >>"$SEEN/runner"\n' >"$BATS_TEST_TMPDIR/bin/runner"
	chmod +x "$BATS_TEST_TMPDIR/bin/runner"
	TRY_WITH="runner run pre-commit==1.2.3" run "$SCRIPT" --all
	[ "$status" -eq 0 ] || return 1
	is "$(head -1 "$SEEN/runner")" "run pre-commit==1.2.3 validate-config .pre-commit-config.yaml" || return 1
	TRY_WITH="no-such-program" run "$SCRIPT" --all
	[ "$status" -ne 0 ]
}

@test "inside a git hook the tools still see every file as staged" {
	GIT_DIR="$PWD/.git" GIT_INDEX_FILE="$PWD/.git/index" run "$SCRIPT" --all
	[ "$status" -eq 0 ] || return 1
	is "$(wc -l <"$SEEN/staged" | tr -d ' ')" 5 || return 1
	is "$(git status --porcelain)" ""
}

@test "a file that a sparse checkout leaves out is tried too" {
	git update-index --skip-worktree sub/b.sh
	rm sub/b.sh
	run "$SCRIPT" --all
	[ "$status" -eq 0 ] || return 1
	grep -qx sub/b.sh "$SEEN/staged"
}

@test "it leaves no copy behind" {
	export TMPDIR="$BATS_TEST_TMPDIR/tmp"
	mkdir "$TMPDIR"
	run "$SCRIPT" --all
	[ "$status" -eq 0 ] || return 1
	TOOL_RC=1 run "$SCRIPT" --all
	[ "$status" -eq 1 ] || return 1
	is "$(ls -A "$TMPDIR")" ""
}

@test "the required check verify runs it, and has the commit to compare with" {
	local file job
	for file in "$REPO_ROOT"/.github/workflows{,-source}/plugin-self-bootstrap-verify.yml; do
		job=$(yq -o=json '.jobs.verify' "$file") || return 1
		run jq -r '[.steps[].run // ""] | map(select(test("scripts/try-check-tools\\.sh\\s*$"))) | length' <<<"$job"
		is "$output" 1 || return 1
		run jq -r '.steps[] | select(.uses // "" | startswith("actions/checkout@")) | .with["fetch-depth"]' <<<"$job"
		is "$output" 2 || return 1
	done
}

@test "each version that a workflow pins has the line that Renovate reads" {
	# Without it nobody hears of a newer one: yq stood at 4.52.5 that way.
	local file at line before n=0
	local pin='_VERSION(=|: )["'"'"']?v?[0-9]' form='^ *[A-Z][A-Z0-9_]*_VERSION=[^ ]+$'
	local note='^ *# renovate: datasource=[^ ]+ depName=[^ ]+$'
	for file in "$REPO_ROOT"/.github/workflows{,-source}/*.yml; do
		before=""
		at=0
		while IFS= read -r line; do
			at=$((at + 1))
			if [[ $line =~ $pin ]]; then
				n=$((n + 1))
				[[ $before =~ $note && $line =~ $form ]] || {
					echo "$file:$at: no '# renovate: datasource=… depName=…' above, or not NAME_VERSION=…: $line"
					return 1
				}
			fi
			before=$line
		done <"$file"
	done
	[ "$n" -ge 6 ]
}

@test "a new repository gets the check tools of this one" {
	local new="$BATS_TEST_TMPDIR/new-repo" ours theirs
	mkdir "$new"
	git -C "$new" init -q
	run "$REPO_ROOT/scripts/bootstrap-repo.sh" "$new"
	[ "$status" -eq 0 ] || return 1
	ours=$(yq -o=json -I0 '[.repos[] | select(.repo != "local")]' "$REPO_ROOT/.pre-commit-config.yaml")
	theirs=$(yq -o=json -I0 '[.repos[] | select(.repo | test("claude-workflow-core") | not)]' "$new/.pre-commit-config.yaml")
	[ "$(jq length <<<"$ours")" -ge 4 ] || return 1
	is "$theirs" "$ours" || return 1
	# A copy of the plugin without that file must not write a config with none.
	mkdir -p "$BATS_TEST_TMPDIR/part/scripts"
	cp "$REPO_ROOT/scripts/bootstrap-repo.sh" "$BATS_TEST_TMPDIR/part/scripts/"
	run "$BATS_TEST_TMPDIR/part/scripts/bootstrap-repo.sh" "$BATS_TEST_TMPDIR/second" --tag v0.0.1
	[ "$status" -eq 2 ] || return 1
	[[ $output == *"no check tools found in this plugin's .pre-commit-config.yaml"* ]] || return 1
	[ ! -e "$BATS_TEST_TMPDIR/second/.pre-commit-config.yaml" ]
}
