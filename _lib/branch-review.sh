#!/bin/bash
# set-u: opt-out — SOURCED library; every expansion is guarded, and shell options are the caller's business.
# auto-register: false
#
# (#2717) One local review per branch: where it is kept, and whether it still
# covers the branch.
#
# THE FLOW. `skills/ship-pr-cycle/run.sh start` writes a brief for one fresh
# reviewer. hooks/branch-review-record.sh (SubagentStop) records what that
# reviewer reports, so the session that wrote the code never reports on
# itself. hooks/pre-push-pipeline-gate.sh and `run.sh status` ask
# branch_review_check below whether the branch may be pushed. After the push
# CodeRabbit reviews the pull request, and fixes for it go straight back to it.
#
# WHAT "COVERS" MEANS. The record keeps the changed lines the reviewer was
# given (seen.patch). A branch stays covered while its diff holds few lines
# that are not among them. So an amend, a squash, or a rebase onto a moved
# base keeps the review, a small fix does not ask for another one, and a
# branch that keeps growing does. Lines are matched by their text, wherever
# they sit: code moved to another file has been read. A renamed file is one
# removed and one added. A mode change has no lines, so it needs a review but
# never outgrows one. Lines of a file that needs no review count on neither
# side: nobody was asked to read them.
#
# WHERE. $HOME/.claude/branch-review/<repo>/<branch>/, keyed by the
# repository's common git directory, so every worktree of a repository finds
# the same record, and nothing lands in a working tree.
#   request.json  a review that has been asked for and not yet reported
#   request.<id>.patch  the changed lines that review was given
#   brief.md      what the reviewer reads
#   record.json   the result: when, by whom, and each finding with its state
#   seen.patch    the changed lines the record covers
#   not-recorded  why the report that came back last was not recorded
#
# API (<repo> is any directory inside the repository):
#   branch_review_dir <repo> <branch>         the branch's directory
#   branch_review_base <repo> <head>          where the branch starts
#   branch_review_names <repo> <base> <head> [--diff-filter=...]
#                                             changed files, one per line
#   branch_review_files <repo> <base> <head>  those of them that need a review
#   branch_review_patch <repo> <base> <head> <files>
#                                             every changed line of <files>, one
#                                             record each: <path> TAB <+|-><text>
#   branch_review_unseen <seen> <patch>       <count> TAB <path>, per file with
#                                             lines not in <seen>
#   branch_review_room <patch>                how many changed lines may follow
#                                             a review of <patch>
#   branch_review_open <record>               the open blockers, one per line
#   branch_review_has_record <repo> <branch> <base> <head>
#                                             is there a record, and is it this
#                                             branch's?
#   branch_review_plugin_root <repo> <head>   the plugin release that a consumer
#                                             pins, in the plugin cache
#   branch_review_is_copy <repo> <head> <path> <plugin root>
#                                             is the file a byte copy of one in
#                                             that release?
#   branch_review_check <repo> <branch> <head>
#       rc 0  the branch may be pushed
#       rc 1  it may not: not reviewed, a blocker is open, or it has outgrown
#             its review
#       rc 2  could not tell; callers refuse
#     and one or more lines on stdout that say why and what to run next.

# After the review a branch may gain this many changed lines, or this share of
# the lines the review added up to, whichever is more. Constants, not
# settings: a limit read from the environment or from the branch itself would
# let a branch widen its own gate.
BRANCH_REVIEW_FREE_LINES=100
BRANCH_REVIEW_FREE_PERCENT=25

_BRANCH_REVIEW_LIB=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" 2>/dev/null && pwd) || _BRANCH_REVIEW_LIB=""
if [ -r "$_BRANCH_REVIEW_LIB/review-base.sh" ]; then
	# shellcheck source=./review-base.sh
	. "$_BRANCH_REVIEW_LIB/review-base.sh"
fi
# These two only tell a consumer's copies of plugin files apart from its own
# files. Without them every file is reviewed.
if [ -r "$_BRANCH_REVIEW_LIB/resolve-plugin-pin.sh" ] && [ -r "$_BRANCH_REVIEW_LIB/plugin-cache-resolve.sh" ]; then
	# shellcheck source=./resolve-plugin-pin.sh
	. "$_BRANCH_REVIEW_LIB/resolve-plugin-pin.sh"
	# shellcheck source=./plugin-cache-resolve.sh
	. "$_BRANCH_REVIEW_LIB/plugin-cache-resolve.sh"
fi

_branch_review_hash() {
	printf '%s' "$1" | git hash-object --stdin | cut -c1-8
}

# A readable name plus a hash, so two branches never share a directory.
_branch_review_slug() {
	printf '%s-%s\n' "$(printf '%s' "$1" | tr -c 'A-Za-z0-9._-' '_' | cut -c1-60)" "$(_branch_review_hash "$2")"
}

branch_review_dir() {
	local repo="${1:-.}" branch="${2:-}" common=""
	[ -n "$branch" ] && [ -n "${HOME:-}" ] || return 1
	common=$(git -C "$repo" rev-parse --git-common-dir 2>/dev/null) || return 1
	# Relative answers are relative to <repo>.
	common=$(cd -- "$repo" 2>/dev/null && cd -- "$common" 2>/dev/null && pwd -P) || return 1
	printf '%s/.claude/branch-review/%s/%s\n' "$HOME" \
		"$(_branch_review_slug "$(basename "$(dirname "$common")")" "$common")" \
		"$(_branch_review_slug "$branch" "$branch")"
}

branch_review_base() {
	local repo="${1:-.}" head="${2:-HEAD}" name=""
	name=$(git -C "$repo" symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null) || name=""
	name=${name#origin/}
	review_base_sha "${name:-main}" "$repo" "$head"
}

# The plugin release that <repo> pins at <head>, in the plugin cache. Read
# from the pin, not from where this file sits, so the plugin's copy of this
# lib and a consumer's own copy agree on what is a copy. Prints nothing, rc 1,
# for the plugin itself, without a pin, and for a release not in the cache.
branch_review_plugin_root() {
	local repo="$1" head="$2" loc="" pin="" root=""
	[ "$(type -t plugin_pin_locate 2>/dev/null)" = "function" ] || return 1
	[ "$(type -t pcr_cache_root 2>/dev/null)" = "function" ] || return 1
	if git -C "$repo" cat-file -e "$head:.claude-plugin/plugin.json" 2>/dev/null; then
		return 1
	fi
	loc=$(git -C "$repo" show "$head:.pre-commit-config.yaml" 2>/dev/null | plugin_pin_locate - 2>/dev/null) || return 1
	pin=${loc#*$'\t'}
	pin=${pin#v}
	case "$pin" in
	'' | .* | *[!A-Za-z0-9._-]*) return 1 ;;
	esac
	root="$(pcr_cache_root)/$pin"
	[ -f "$root/.claude-plugin/plugin.json" ] || return 1
	printf '%s\n' "$root"
}

# A consumer's byte copy of a plugin file was reviewed and tested in the plugin.
branch_review_is_copy() {
	local repo="$1" head="$2" path="$3" plugin="$4" oid="" copy=""
	[ -n "$plugin" ] || return 1
	oid=$(git -C "$repo" rev-parse --verify --quiet "$head:$path") || return 1
	for copy in "$plugin/${path#.claude/}" "$plugin/$path"; do
		[ -f "$copy" ] && [ "$oid" = "$(git hash-object --no-filters -- "$copy")" ] && return 0
	done
	return 1
}

# Prose, pictures and generated files: nothing in them can break a push.
# Agent instructions (CLAUDE.md, AGENTS.md, SKILL.md) do change behaviour, so
# they are not on the list.
_branch_review_exempt() {
	local repo="$1" head="$2" path="$3" plugin="$4"
	case "$path" in
	CLAUDE.md | */CLAUDE.md | AGENTS.md | */AGENTS.md | SKILL.md | */SKILL.md) ;;
	openwiki/* | docs/*.md | README*.md | */README*.md | CHANGELOG*.md | LICENSE*) return 0 ;;
	*.png | *.jpg | *.jpeg | *.gif | *.svg | *.webp | *.ico | *.pdf) return 0 ;;
	.claude/.source-hashes.json | package-lock.json | */package-lock.json) return 0 ;;
	.coderabbit.yaml)
		# Composed from the base and the overlay, which are reviewed.
		git -C "$repo" cat-file -e "$head:.coderabbit.base.yaml" 2>/dev/null && return 0
		;;
	esac
	branch_review_is_copy "$repo" "$head" "$path" "$plugin"
}

# Git puts quotes around a name with a tab, a quote or a backslash in it. They
# are dropped here and in branch_review_patch, so that both give one name. A
# file that moved is listed under both of its names: a hook moved into docs/ is
# a hook that is gone.
branch_review_names() {
	local names=""
	names=$(git -C "${1:-.}" -c core.quotePath=false diff --name-only --no-renames ${4:+"$4"} "$2" "$3" --) || return 1
	[ -z "$names" ] || printf '%s\n' "$names" | sed -e 's/^"//' -e 's/"$//'
}

branch_review_files() {
	local repo="${1:-.}" base="$2" head="$3" all="" path="" plugin=""
	all=$(branch_review_names "$repo" "$base" "$head") || return 1
	plugin=$(branch_review_plugin_root "$repo" "$head") || plugin=""
	while IFS= read -r path; do
		[ -n "$path" ] || continue
		_branch_review_exempt "$repo" "$head" "$path" "$plugin" || printf '%s\n' "$path"
	done <<<"$all"
}

branch_review_patch() (
	set -o pipefail
	# Every option that a user's git config could change is given. --text: a
	# line in .gitattributes, or one NUL byte in a script, would else hide what
	# the branch changes in it.
	#
	# Hunk headers carry the line counts, so an added line that itself reads
	# "+++ b/x" is never taken for a file header.
	#
	# The list goes in through a file: Linux takes 128 KB in a variable.
	git -C "${1:-.}" -c core.quotePath=false diff --no-renames --text -U0 --inter-hunk-context=0 \
		--no-color --no-ext-diff --no-textconv --submodule=short --diff-algorithm=myers \
		--src-prefix=a/ --dst-prefix=b/ "$2" "$3" -- | LC_ALL=C tr -d '\000' | LC_ALL=C awk '
		function name(s) { sub(/\t$/, "", s); sub(/^"/, "", s); sub(/"$/, "", s); return substr(s, 3) }
		function count(s,  a) { return split(s, a, ",") > 1 ? a[2] + 0 : 1 }
		FILENAME == ARGV[1] { want[$0] = 1; next }
		/^\\/ { next }
		left > 0 { left--; if (path in want) print path "\t" $0; next }
		/^--- / { old = substr($0, 5); next }
		/^\+\+\+ / { new = substr($0, 5); path = name(new == "/dev/null" ? old : new); next }
		/^@@ / { left = count($2) + count($3); next }
	' <(printf '%s\n' "$4") -
)

# Blank lines are left out here and below: they match anything and say nothing.
branch_review_unseen() {
	LC_ALL=C awk -F '\t' '
		{ line = substr($0, length($1) + 2) }
		substr(line, 2) ~ /^[[:space:]]*$/ { next }
		FILENAME == ARGV[1] { seen[line]++; next }
		seen[line] > 0 { seen[line]--; next }
		{ if (!($1 in new)) order[++n] = $1; new[$1]++ }
		END { for (i = 1; i <= n; i++) print new[order[i]] "\t" order[i] }
	' "$1" "$2"
}

# The lines of a binary file have control characters in them. Nobody read those,
# so they earn no room.
branch_review_room() {
	LC_ALL=C awk -F '\t' -v floor="$BRANCH_REVIEW_FREE_LINES" -v pct="$BRANCH_REVIEW_FREE_PERCENT" '
		{ line = substr($0, length($1) + 2) }
		line ~ /[\001-\010\016-\037]/ { next }
		line ~ /^\+/ && substr(line, 2) !~ /^[[:space:]]*$/ { added++ }
		END { a = int(added * pct / 100); print (a > floor ? a : floor) }
	' "$1"
}

# Fails for findings that no program here wrote: a level or a state that nobody
# knows could hide a blocker.
branch_review_open() {
	jq -r '
		if (.findings | type) == "array"
			and all(.findings[]; (.level | IN("blocker", "note")) and (.state | IN("open", "fixed", "wrong")))
		then .findings[] else error("damaged") end
		| select(.level == "blocker" and .state == "open")
		| "  \(.n)  \(.path):\(.line)  \(.text)"
	' "$1" 2>/dev/null
}

# A branch that takes the name of a merged or deleted one finds that one's
# record. The commit that was reviewed tells them apart: a branch has it in its
# history, past its base, or in its reflog, where an amend and a rebase leave
# what they replace.
branch_review_has_record() {
	local repo="${1:-.}" branch="$2" base="$3" head="$4" rec="" was="" log=""
	rec=$(branch_review_dir "$repo" "$branch")/record.json || return 1
	[ -e "$rec" ] || return 1
	# A damaged one is there, and the caller has to say that it is damaged.
	was=$(jq -er '.head | strings' "$rec" 2>/dev/null) || return 0
	if git -C "$repo" merge-base --is-ancestor "$was" "$base" 2>/dev/null; then
		return 1
	fi
	if git -C "$repo" merge-base --is-ancestor "$was" "$head" 2>/dev/null; then
		return 0
	fi
	log=$(git -C "$repo" reflog show --format=%H "refs/heads/$branch" -- 2>/dev/null) || return 1
	grep -qx -- "$was" <<<"$log"
}

# The command to name in a message: the skill beside this lib, in the plugin
# and in a consumer's .claude/ alike.
_branch_review_cmd() {
	if [ -f "$_BRANCH_REVIEW_LIB/../skills/ship-pr-cycle/run.sh" ]; then
		printf 'bash %s/skills/ship-pr-cycle/run.sh\n' "$(cd -- "$_BRANCH_REVIEW_LIB/.." && pwd)"
	else
		printf 'ship-pr-cycle/run.sh\n'
	fi
}

branch_review_check() {
	local repo="${1:-.}" branch="${2:-}" head="${3:-HEAD}"
	local base="" files="" dir="" rec="" open="" room="" patch="" unseen="" cmd="" lost="" total=0
	cmd=$(_branch_review_cmd)
	if [ "$(type -t review_base_sha 2>/dev/null)" != "function" ]; then
		echo "Cannot check the review: _lib/review-base.sh did not load. Fix the plugin install."
		return 2
	fi
	command -v jq >/dev/null 2>&1 || {
		echo "Cannot check the review: jq is not installed."
		return 2
	}
	base=$(branch_review_base "$repo" "$head") || {
		echo "Cannot check the review: no common commit with the default branch. Run: git fetch origin"
		return 2
	}
	files=$(branch_review_files "$repo" "$base" "$head") || {
		echo "Cannot check the review: git could not list what $branch changes."
		return 2
	}
	if [ -z "$files" ]; then
		echo "$branch needs no review: it changes only prose, pictures, generated files or copies of plugin files."
		return 0
	fi
	dir=$(branch_review_dir "$repo" "$branch") || {
		echo "Cannot check the review: no place to look for its record."
		return 2
	}
	rec="$dir/record.json"
	[ ! -s "$dir/not-recorded" ] || lost=$(head -n 1 "$dir/not-recorded")
	if ! branch_review_has_record "$repo" "$branch" "$base" "$head"; then
		if [ -n "$lost" ]; then
			echo "The review of $branch has been asked for, and its report was not recorded: $lost"
			echo "Ask again, with a new agent: $cmd start"
		elif [ -e "$dir/request.json" ]; then
			echo "The review of $branch has been asked for, and no report has come back."
			echo "If its reviewer is not running, ask again: $cmd start"
		else
			echo "$branch has not been reviewed. Run: $cmd start"
		fi
		return 1
	fi
	if ! open=$(branch_review_open "$rec") || [ ! -r "$dir/seen.patch" ] ||
		! room=$(jq -er 'select(.head | test("^[0-9a-f]{40,64}$")) | .room | select(type == "number" and . >= 0 and . == floor)' "$rec" 2>/dev/null); then
		echo "Cannot check the review: its record in $dir is damaged. Have the branch reviewed again: $cmd start --again"
		return 2
	fi
	if [ -n "$open" ]; then
		echo "The review of $branch has open blockers:"
		printf '%s\n' "$open"
		echo "Fix each one, commit, and say so: $cmd settle N fixed"
		echo "If one is wrong, say why: $cmd settle N wrong \"path:line shows ...\""
		return 1
	fi
	patch=$(mktemp "${TMPDIR:-/tmp}/branch-review.XXXXXX") || {
		echo "Cannot check the review: no temporary file."
		return 2
	}
	if ! branch_review_patch "$repo" "$base" "$head" "$files" >"$patch" ||
		! unseen=$(branch_review_unseen "$dir/seen.patch" "$patch"); then
		rm -f "$patch"
		echo "Cannot check the review: comparing $branch with what was reviewed failed."
		return 2
	fi
	rm -f "$patch"
	total=$(printf '%s\n' "$unseen" | awk '{ t += $1 } END { print t + 0 }')
	if [ "$total" -gt "$room" ]; then
		echo "$branch has outgrown its review. Changed lines that are new since: $total, and $room are allowed."
		[ -z "$lost" ] || echo "The report on them was not recorded: $lost"
		echo "The next review reads only those. Run: $cmd start"
		return 1
	fi
	echo "$branch is reviewed, and no blocker is open. Changed lines that are new since: $total of $room allowed."
	return 0
}
