#!/bin/bash
# set-u: opt-out — sourced library; inherits the caller's set -u/-e options.
# auto-register: false
#
# (#2667) SSOT for "which directory does git run this repository's hooks
# from, and may an installer write a hook there?"
#
# WHERE. `<toplevel>/.git/hooks` is wrong twice. In a linked worktree `.git`
# is a FILE and git reads hooks from the common dir, and core.hooksPath moves
# them anywhere. `git rev-parse --git-path hooks` answers both, relative to
# the -C dir when the answer is not absolute. scripts/meta-bootstrap.sh,
# scripts/install-plugin-git-hooks.sh and scripts/ship-pr-cycle.sh
# (install-hook) each spelled that out; this is the one copy.
#
# WHETHER. --git-path hooks also returns a GLOBAL or SYSTEM core.hooksPath,
# a dir every repository on the machine uses. The wrappers those installers
# write run a script from whichever repository git is working in
# (post-merge: hooks/post-merge-release-fire.sh; post-commit:
# .claude/hooks/post-commit-ship-cycle.sh). Written into a shared dir, the
# wrapper replaces that dir's own hook, and `git pull` or `git commit` in
# ANY repository that ships an executable at that path runs it. So a hooks
# dir outside this repository gets its own return code, and callers refuse.
#
# "Inside this repository" means under its git common dir (.git/hooks, which
# linked worktrees share) or under its working tree (a repo-local
# core.hooksPath such as .githooks). Both sides are compared with symlinks
# resolved, so a .git/hooks that links to a shared dir is outside.
#
# API:
#   git_hooks_dir <dir>
#     stdout  the absolute hooks dir of the repository holding <dir>
#     rc 0    that dir is inside the repository
#     rc 1    git could not resolve it; stdout is empty. git's stderr is
#             left alone for the caller to capture or discard.
#     rc 2    that dir is outside the repository, or cannot be shown to be
#             inside it. stdout still names it, for the caller's message.
#             Never write a hook there.

git_hooks_dir() {
	local dir="${1:-}" hooks="" phys="" common="" top="" real=""
	[ -n "$dir" ] || return 1
	case "$dir" in
	/*) ;;
	*) dir=$(CDPATH='' cd -- "$dir" 2>/dev/null && pwd) || return 1 ;;
	esac
	hooks=$(git -C "$dir" rev-parse --git-path hooks) || return 1
	[ -n "$hooks" ] || return 1
	case "$hooks" in
	/*) ;;
	*) hooks="$dir/$hooks" ;;
	esac
	printf '%s\n' "$hooks"

	phys=$(_git_hooks_dir_physical "$hooks") || return 2
	common=$(git -C "$dir" rev-parse --git-common-dir 2>/dev/null) || common=""
	if [ -n "$common" ]; then
		case "$common" in
		/*) ;;
		*) common="$dir/$common" ;;
		esac
		real=$(cd -P "$common" 2>/dev/null && pwd -P) || real=""
		_git_hooks_dir_under "$phys" "$real" && return 0
	fi
	# A bare repository has no working tree, and --show-toplevel fails.
	top=$(git -C "$dir" rev-parse --show-toplevel 2>/dev/null) || top=""
	if [ -n "$top" ]; then
		real=$(cd -P "$top" 2>/dev/null && pwd -P) || real=""
		_git_hooks_dir_under "$phys" "$real" && return 0
	fi
	return 2
}

# _git_hooks_dir_under <path> <dir>: rc 0 when <path> is <dir> or below it.
# An empty <dir> contains nothing.
_git_hooks_dir_under() {
	[ -n "${2:-}" ] || return 1
	case "${1:-}/" in
	"$2"/*) return 0 ;;
	esac
	return 1
}

# _git_hooks_dir_physical <absolute path>
# The path with every symlink resolved, for a dir that may not exist yet:
# core.hooksPath can name one nobody has created, and the installers mkdir
# it. The deepest existing ancestor is resolved with `cd -P` and the missing
# rest is appended as written. rc 1, rather than a guess, when the missing
# rest holds `.` or `..`, or a component is a symlink that does not lead to
# a directory.
_git_hooks_dir_physical() {
	local p="${1:-}" rest="" base=""
	case "$p" in
	/*) ;;
	*) return 1 ;;
	esac
	while [ ! -d "$p" ]; do
		[ ! -L "$p" ] || return 1
		base=${p##*/}
		p=${p%/*}
		[ -n "$p" ] || p=/
		case "$base" in
		'') ;;
		. | ..) return 1 ;;
		*) rest="/$base$rest" ;;
		esac
	done
	p=$(cd -P "$p" 2>/dev/null && pwd -P) || return 1
	if [ -z "$rest" ]; then
		printf '%s\n' "$p"
	elif [ "$p" = / ]; then
		printf '%s\n' "$rest"
	else
		printf '%s%s\n' "$p" "$rest"
	fi
}
