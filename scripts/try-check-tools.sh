#!/bin/bash
set -euo pipefail
# try-check-tools.sh: try a check tool's new version on every file (#2750).
#
# A commit hook looks at the files of its commit only. So a new version of a
# linter that finds fault with files nobody touches goes in unseen, and refuses
# a later commit that has nothing to do with it. This runs each tool whose
# entry in .pre-commit-config.yaml changed over all files. A required check
# calls it, here and in consumers: an update of a tool that Renovate proposes
# then merges by itself only when no file gets flagged.
#
# It tries the tools of other projects. Hooks of `repo: local` and of this
# plugin are our own code, and have tests.
#
# The tools run in a copy of the repository where every file is staged, as the
# index has it. gitleaks reads what is staged, whatever files it is given, and
# a formatter writes into the files it finds fault with.
#
# Usage: try-check-tools.sh [--base COMMIT | --all]
#   --base COMMIT  the tools whose entry differs from the one at COMMIT
#                  (default: HEAD^1. GitHub checks a pull request on a merge
#                  commit, and that is the main it would go into. By hand, on
#                  a branch: origin/main)
#   --all          every tool, changed or not
#
# TRY_WITH says how to start pre-commit (default: pre-commit). It reads the
# config each time, so that its own new version is tried too.
#
# Exit: 0 every file passes, or no tool changed
#       1 a tool flags a file, or doesn't run
#       2 can't tell: no such commit, a config that can't be read, bad usage

CONFIG=.pre-commit-config.yaml

fail() {
	echo "try-check-tools: $*" >&2
	exit 2
}

# A config on stdin, out as JSON with the tools of other projects only.
outside_tools() {
	yq -o=json '.' | jq -ce '.repos |= map(select(
		.repo != "local" and .repo != "meta"
		and (.repo | test("/claude-workflow-core(\\.git)?/?$") | not)))'
}

base='HEAD^1'
while [ "$#" -gt 0 ]; do
	case "$1" in
	--base)
		base="${2:-}"
		[ -n "$base" ] || fail "--base wants a commit"
		shift 2
		;;
	--all)
		base=""
		shift
		;;
	-h | --help)
		awk 'NR > 2 && !/^#/ { exit } NR > 2 { sub(/^# ?/, ""); print }' "$0"
		exit 0
		;;
	*) fail "unknown argument: $1" ;;
	esac
done

top=$(git rev-parse --show-toplevel 2>/dev/null) || fail "not in a git repository"
cd "$top"
was='{"repos": []}'
if [ -n "$base" ]; then
	git rev-parse -q --verify "$base^{commit}" >/dev/null ||
		fail "no commit $base to compare with (in a workflow, HEAD^1 needs a checkout with fetch-depth: 2)"
	if git cat-file -e "$base:$CONFIG" 2>/dev/null; then
		was=$(git show "$base:$CONFIG" | outside_tools) || fail "can't read $CONFIG at $base"
	fi
fi

work=$(mktemp -d "${TMPDIR:-/tmp}/try-check-tools.XXXXXX")
trap 'rm -rf "$work"' EXIT
git checkout-index --all --ignore-skip-worktree-bits --prefix="$work/files/" # a sparse checkout lacks some
# shellcheck disable=SC2046 # a list of names. In a git hook they are set, and
# would lead the copy's git back here.
unset $(git rev-parse --local-env-vars)
cd "$work/files"
[ -f "$CONFIG" ] || fail "no $CONFIG in $top"

read -ra pre_commit <<<"${TRY_WITH:-pre-commit}"
"${pre_commit[@]}" validate-config "$CONFIG" || fail "pre-commit can't read $CONFIG"
now=$(outside_tools <"$CONFIG") || fail "can't read $CONFIG"
# The stage, because pre-commit passes over a hook that is kept for another one
# (pre-push, manual), and ends as if it had run.
jq --argjson was "$was" '.repos -= $was.repos | .repos[].hooks[].stages = ["pre-commit"]' <<<"$now" >"$work/tools.json"
tools=$(jq -r '.repos[] | "  \(.repo) \(.rev): \([.hooks[].id] | join(", "))"' "$work/tools.json")
if [ -z "$tools" ]; then
	echo "try-check-tools: no check tool ${base:+changed since }${base:-here}, nothing to try"
	exit 0
fi

git init --quiet
git add --all --force
printf 'try-check-tools: on all %d files\n%s\n' "$(git ls-files | wc -l)" "$tools"
unset SKIP # pre-commit leaves out each hook that it names
if ! "${pre_commit[@]}" run --all-files --show-diff-on-failure --color never --config "$work/tools.json"; then
	echo "try-check-tools: a check tool flags files as they are, or doesn't run" >&2
	[ -z "${GITHUB_ACTIONS:-}" ] ||
		echo "::error::A check tool's new version flags files as they are, or doesn't run. Tidy the files on this branch, or leave the update open."
	exit 1
fi
echo "try-check-tools: every file passes"
