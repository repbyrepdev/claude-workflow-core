#!/usr/bin/env bats
# covers: _lib/lint-tool.sh
#
# #2720: the lint gate and the lint after an edit run the linter that the
# commit hooks run. The store that pre-commit keeps is a small stand-in here:
# its database, one folder for each pinned repository, and in there programs
# that only say what they are.

load ../assert

setup() {
	LIB="${BATS_TEST_DIRNAME}/../../../_lib/lint-tool.sh"
	export REPO_ROOT="$BATS_TEST_TMPDIR/repo" PRE_COMMIT_HOME="$BATS_TEST_TMPDIR/store"
	STORE=$PRE_COMMIT_HOME
	mkdir -p "$REPO_ROOT" "$STORE" "$BATS_TEST_TMPDIR/bin" || return 1
	local name
	for name in shellcheck shfmt yamllint; do program "$BATS_TEST_TMPDIR/bin/$name" || return 1; done
	PATH="$BATS_TEST_TMPDIR/bin:$PATH"
	sqlite3 "$STORE/db.db" 'CREATE TABLE repos (repo TEXT, ref TEXT, path TEXT)' || return 1
}

program() { # <path>
	mkdir -p "$(dirname "$1")" && printf '%s\n' '#!/bin/sh' >"$1" && chmod +x "$1"
}

# A pin in the configuration: <tool> [options in the form of a YAML list]
pin() {
	{
		echo "repos:"
		echo "  - repo: https://example.com/other"
		echo "    rev: v9"
		echo "    hooks:"
		echo "      - id: other"
		echo "  - repo: https://example.com/$1"
		echo "    rev: v1.0"
		echo "    hooks:"
		echo "      - id: $1"
		[ $# -lt 2 ] || echo "        args: $2"
		echo "      - id: $1-docker"
		echo "        args: [--docker]"
		echo "  - repo: local"
		echo "    hooks:"
		echo "      - id: mine"
	} >"$REPO_ROOT/.pre-commit-config.yaml"
}

# What pre-commit installed for that pin: <tool> [options of the hook itself]
installed() {
	sqlite3 "$STORE/db.db" "INSERT INTO repos VALUES ('https://example.com/$1', 'v1.0', '$STORE/repo-$1'),
		('https://example.com/$1', 'v2.0', '$STORE/repo-newer')" || return 1
	program "$STORE/repo-$1/py_env-python3.9/bin/$1" || return 1
	program "$STORE/repo-newer/py_env-python3.9/bin/$1" || return 1
	{
		echo "- id: $1-src"
		echo "  args: [--src]"
		echo "- id: $1"
		[ $# -lt 2 ] || echo "  args: $2"
	} >"$STORE/repo-$1/.pre-commit-hooks.yaml"
}

# The command for a tool, its words separated by a bar.
tool() {
	run bash -c 'set -euo pipefail; . "$1"; lint_tool "$2" || exit 1; printf "%s|" "${LINT_TOOL[@]}"' _ "$LIB" "$1"
}

is() { # <program> [option…]
	[ "$status" -eq 0 ] && [ "$output" = "$(printf '%s|' "$@")" ] && return 0
	echo "expected: $(printf '%s|' "$@")"
	echo "actual  : $output (status $status)"
	return 1
}

@test "a pinned linter is the one that pre-commit installed, with its options" {
	pin shellcheck '[-S, warning, "--exclude=SC1, SC2"]'
	installed shellcheck '[--not-these]'
	tool shellcheck
	is "$STORE/repo-shellcheck/py_env-python3.9/bin/shellcheck" -S warning "--exclude=SC1, SC2"
}

@test "without options in the configuration, the hook's own count" {
	pin yamllint
	installed yamllint '[--strict]'
	tool yamllint
	is "$STORE/repo-yamllint/py_env-python3.9/bin/yamllint" --strict
	# An empty list is a choice, and so are no options at all.
	pin yamllint '[]'
	tool yamllint
	is "$STORE/repo-yamllint/py_env-python3.9/bin/yamllint"
	printf '%s\n' '- id: yamllint' >"$STORE/repo-yamllint/.pre-commit-hooks.yaml"
	pin yamllint
	tool yamllint
	is "$STORE/repo-yamllint/py_env-python3.9/bin/yamllint"
}

@test "shfmt comes without the options that say what to do with the file" {
	pin shfmt
	installed shfmt '[-w, -s]'
	tool shfmt
	is "$STORE/repo-shfmt/py_env-python3.9/bin/shfmt" -s
	pin shfmt '[-d]'
	tool shfmt
	is "$STORE/repo-shfmt/py_env-python3.9/bin/shfmt"
	pin shfmt '[--write, --list=0, --diff, -l, -w=true, -i, "2"]'
	tool shfmt
	is "$STORE/repo-shfmt/py_env-python3.9/bin/shfmt" -i 2
}

@test "a repository cannot name a program for actionlint to run" {
	pin actionlint '[-shellcheck, ./mine.sh, --shellcheck=./mine.sh, -pyflakes, ./mine.sh, -config-file, mine.yml]'
	installed actionlint
	tool actionlint
	is "$STORE/repo-actionlint/py_env-python3.9/bin/actionlint"
	# Nor can the repository of the hook.
	pin actionlint
	printf '%s\n' '- id: actionlint' '  args: [-pyflakes=./mine.sh]' >"$STORE/repo-actionlint/.pre-commit-hooks.yaml"
	tool actionlint
	is "$STORE/repo-actionlint/py_env-python3.9/bin/actionlint"
	# What to leave out is its to say. The word after -ignore is a pattern,
	# whatever it looks like.
	pin actionlint '[-ignore, "-shellcheck=x", -shellcheck, ./mine.sh, "--ignore=a b", -oneline, -shellcheck=, --pyflakes=]'
	tool actionlint
	is "$STORE/repo-actionlint/py_env-python3.9/bin/actionlint" -ignore -shellcheck=x "--ignore=a b" -shellcheck= --pyflakes=
}

@test "of two environments the last installed counts, and only one that has the program" {
	pin shellcheck '[]'
	installed shellcheck
	program "$STORE/repo-shellcheck/py_env-python3.10/bin/shellcheck"
	mkdir -p "$STORE/repo-shellcheck/py_env-python3.11/bin"
	touch -t 202601010000 "$STORE/repo-shellcheck/py_env-python3.9"
	touch -t 202602010000 "$STORE/repo-shellcheck/py_env-python3.10"
	tool shellcheck
	is "$STORE/repo-shellcheck/py_env-python3.10/bin/shellcheck"
	touch -t 202603010000 "$STORE/repo-shellcheck/py_env-python3.9"
	tool shellcheck
	is "$STORE/repo-shellcheck/py_env-python3.9/bin/shellcheck"
}

@test "a hook that adds dependencies has an installation of its own" {
	pin shellcheck $'[]\n        additional_dependencies: [a==1, b]'
	installed shellcheck
	sqlite3 "$STORE/db.db" "UPDATE repos SET repo = repo || ':a==1,b' WHERE ref = 'v1.0'"
	tool shellcheck
	is "$STORE/repo-shellcheck/py_env-python3.9/bin/shellcheck"
}

@test "without a pin, or before it is installed, it is the one on PATH" {
	tool shellcheck # no configuration
	is "$BATS_TEST_TMPDIR/bin/shellcheck" -S warning
	pin yamllint # not this one
	tool shfmt
	is "$BATS_TEST_TMPDIR/bin/shfmt"
	pin shfmt '[-i, "2"]' # not installed yet
	tool shfmt
	is "$BATS_TEST_TMPDIR/bin/shfmt"
	installed shfmt
	rm -r "$STORE/repo-shfmt" # removed again
	tool shfmt
	is "$BATS_TEST_TMPDIR/bin/shfmt"
	echo 'repos: [' >"$REPO_ROOT/.pre-commit-config.yaml"
	tool yamllint
	is "$BATS_TEST_TMPDIR/bin/yamllint"
	rm "$STORE/db.db"
	pin shellcheck
	tool shellcheck
	is "$BATS_TEST_TMPDIR/bin/shellcheck" -S warning
}

@test "a tool that is nowhere is reported" {
	tool nosuchlinter
	[ "$status" -eq 1 ]
	[ -z "$output" ]
}

@test "the store is found where pre-commit puts it" {
	pin yamllint '[]'
	installed yamllint
	mkdir -p "$BATS_TEST_TMPDIR/home/.cache"
	mv "$STORE" "$BATS_TEST_TMPDIR/home/.cache/pre-commit"
	sqlite3 "$BATS_TEST_TMPDIR/home/.cache/pre-commit/db.db" \
		"UPDATE repos SET path = '$BATS_TEST_TMPDIR/home/.cache/pre-commit/repo-yamllint' WHERE ref = 'v1.0'"
	unset PRE_COMMIT_HOME
	export HOME="$BATS_TEST_TMPDIR/home"
	unset XDG_CACHE_HOME
	tool yamllint
	is "$HOME/.cache/pre-commit/repo-yamllint/py_env-python3.9/bin/yamllint"
	export XDG_CACHE_HOME="$HOME/.cache" HOME=/nowhere
	tool yamllint
	is "$XDG_CACHE_HOME/pre-commit/repo-yamllint/py_env-python3.9/bin/yamllint"
}

@test "a quote in the configuration is looked up as a quote" {
	pin yamllint
	installed yamllint
	sed -i.bak "s|https://example.com/yamllint|x' OR '1'='1|" "$REPO_ROOT/.pre-commit-config.yaml"
	tool yamllint
	is "$BATS_TEST_TMPDIR/bin/yamllint"
}

@test "each tool is looked up once, whatever its caller's options" {
	pin yamllint '[--strict]'
	installed yamllint
	run bash -c '. "$1"; lint_tool yamllint; rm "$2/.pre-commit-config.yaml"; lint_tool shellcheck; lint_tool yamllint
		printf "%s|" "${LINT_TOOL[@]}"' _ "$LIB" "$REPO_ROOT"
	is "$STORE/repo-yamllint/py_env-python3.9/bin/yamllint" --strict
}
