#!/bin/bash
# set-u: opt-out — sourced library; it must not change its caller's options.
#
# _lib/lint-tool.sh — the linter that the commit hooks run, for whoever lints
# outside a commit (#2720).
#
# pre-commit runs each linter at the version that .pre-commit-config.yaml pins.
# The lint gate and the lint after an edit took the one on PATH, which Homebrew
# moves on by itself, and gave it options of their own. So what one accepted
# the other refused, and some lines pleased neither shfmt.
#
#   lint_tool <shellcheck|shfmt|yamllint|actionlint>
#
# puts the command in the array LINT_TOOL: the program, and the options that
# the commit hook gives it. shfmt's come without those that say what to do with
# the file (-w, -l, -d): that is for the caller to add. Of actionlint's options
# only those that leave something out are taken: -shellcheck and -pyflakes name
# a program that it runs, and the lint after an edit reads the configuration of
# any folder a session works in, before anybody has chosen to run its hooks.
# Returns 1 when there is no such tool.
#
# The program comes from the store in which pre-commit keeps what it installed.
# A repository that pins no such tool, or whose pin is not installed yet, gets
# the one on PATH. REPO_ROOT names the repository; the current folder without.

lint_tool() { # <name>
	local found=_lint_tool_$1 word
	# Looked up once for each process: a gate asks for every file.
	[ -n "${!found:-}" ] || printf -v "$found" '%s' "$(_lint_tool_find "$1")"
	[ -n "${!found}" ] || return 1
	LINT_TOOL=()
	while IFS= read -r word; do LINT_TOOL+=("$word"); done <<<"${!found}"
}

_lint_tool_find() { # <name>: the words of the command, one to a line
	local name=$1 config=${REPO_ROOT:-.}/.pre-commit-config.yaml store pin="" repo rev own options home="" env program=""
	store=${PRE_COMMIT_HOME:-${XDG_CACHE_HOME:-$HOME/.cache}/pre-commit}
	if [ -f "$config" ] && [ -f "$store/db.db" ]; then
		pin=$(NAME=$name yq -r '[.repos[] | select(.hooks[].id == strenv(NAME))][0]
			| (([.repo, (.hooks[] | select(.id == strenv(NAME)) | .additional_dependencies | select(length > 0) | join(","))] | join(":")),
				.rev, (.hooks[] | select(.id == strenv(NAME)) | (has("args"), .args[])))' "$config" 2>/dev/null) || pin=""
	fi
	if [ -n "$pin" ]; then
		{
			IFS= read -r repo
			IFS= read -r rev
			IFS= read -r own
			options=$(cat)
		} <<<"$pin"
		home=$(sqlite3 -readonly "$store/db.db" \
			"SELECT path FROM repos WHERE repo = '${repo//\'/\'\'}' AND ref = '${rev//\'/\'\'}'" 2>/dev/null) || home=""
	fi
	if [ -n "$home" ]; then
		# One environment for each version of the language it was installed
		# with; pre-commit uses the last.
		for env in "$home"/*env-*; do
			[ -x "$env/bin/$name" ] || continue
			if [ -z "$program" ] || [ "$env" -nt "${program%/bin/*}" ]; then program=$env/bin/$name; fi
		done
	fi
	if [ -n "$program" ]; then
		[ "$own" = true ] ||
			options=$(NAME=$name yq -r '.[] | select(.id == strenv(NAME)) | .args[]' "$home/.pre-commit-hooks.yaml" 2>/dev/null) || options=""
		case "$name" in
		shfmt) options=$(grep -vxE -e '(-[wld]|--(write|list|diff))(=.*)?' <<<"$options") || options="" ;;
		actionlint) # -ignore, with its value in the same word or the next, and the two switched off
			options=$(awk 'value { print; value = 0; next }
				/^--?ignore(=|$)/ { print; value = !/=/ }
				/^--?(shellcheck|pyflakes)=$/' <<<"$options") || options=""
			;;
		esac
	else
		program=$(command -v "$name") || return 0
		options=""
		[ "$name" != shellcheck ] || options=$'-S\nwarning'
	fi
	printf '%s\n' "$program"
	[ -z "$options" ] || printf '%s\n' "$options"
}
