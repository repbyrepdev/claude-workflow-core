#!/bin/bash
set -euo pipefail
# unused-scripts — refuse a commit that leaves a shell script nothing uses
# (#2720). When the old review phases went (#2719), so did some fifty scripts,
# and a few libraries turned out to have had no caller for months: each with a
# suite to run, a hash to keep and a copy in every consumer.
#
# In the staged tree, a script is in use when
#   - a line of code in a file that is itself in use names it. A comment is no
#     use, and neither is a test, a document or a list of files. In the
#     instructions of a skill, a command or an agent every line counts, because
#     that is how they run their scripts;
#   - it is a hook with an `# event:` header: Claude Code runs it;
#   - its header says who uses it, for one that is run by hand or by another
#     repository:
#         # used-by: a maintainer, by hand, when a release is missing its tag
#
# The whole tree is checked, not the diff: the commit that removes the last
# caller is the one that leaves a script unused.
#
# For this repository only. In a consumer, the plugin's own copies would be
# reported too.
#
# Exit codes: 0 every script is in use · 1 some are not · 2 it could not look

fail() {
	echo "unused-scripts: $1" >&2
	exit 2
}

cd "$(git rev-parse --show-toplevel)" || fail "not in a git repository"
git() { command git -c core.quotePath=false -c grep.fullName=true -c grep.column=false -c color.ui=false "$@"; }

scripts=$(git ls-files -- '*.sh' ':(exclude).claude/tests') || fail "git ls-files failed"
[ -n "$scripts" ] || exit 0

# git grep ends in 1 when it finds nothing.
search() { git grep --cached -I "$@" || [ $? -eq 1 ]; }

declared=$(search -lE '^# used-by: +[^ ]' -- '*.sh') || fail "git grep failed"
hooks=$(search -lE '^# event: +[A-Z]' -- 'hooks/*.sh') || fail "git grep failed"
mentions=$(search -nF -e .sh -- . \
	':(exclude).claude/tests' ':(exclude)_lib/retired-hooks.sh' \
	':(exclude).claude/.source-hashes.json' ':(exclude)scripts/bootstrap-manifest.yml' \
	':(exclude).coderabbit.yaml' ':(exclude).coderabbit.overlay.yaml') || fail "git grep failed"

unused=$(LC_ALL=C awk '
	FILENAME == ARGV[1] {
		script[$0] = 1
		order[++total] = $0
		parts = split($0, part, "/")
		by_name[part[parts]] = by_name[part[parts]] "\n" $0
		# Two folders can hold a script of one name.
		if (parts > 1) by_name[part[parts - 1] "/" part[parts]] = by_name[part[parts - 1] "/" part[parts]] "\n" $0
		next
	}
	FILENAME == ARGV[2] { if ($0 != "") start($0); next }
	{
		# path:line number:text
		at = index($0, ":")
		file = substr($0, 1, at - 1)
		text = substr($0, at + 1)
		text = substr(text, index(text, ":") + 1)
		if (file ~ /\.md$/) {
			if (file !~ /(^|\/)(skills|commands|agents)\//) next
		} else if (text ~ /^[[:space:]]*#/) next
		else sub(/[[:space:]]#[^"\047]*$/, "", text) # with a quote behind it, it may be inside quotes
		if (!(file in script)) start(file)
		while (match(text, /[A-Za-z0-9_.\/-]+\.sh/)) {
			name = substr(text, RSTART, RLENGTH)
			text = substr(text, RSTART + RLENGTH)
			if (text ~ /^[A-Za-z0-9_-]/) continue
			parts = split(name, part, "/")
			name = part[parts]
			if (parts > 1 && (part[parts - 1] "/" name) in by_name) name = part[parts - 1] "/" name
			if (name in by_name) names[file] = names[file] by_name[name]
		}
	}
	function start(path) { if (!(path in used)) { used[path] = 1; queue[++last] = path } }
	END {
		for (first = 1; first <= last; first++) {
			found = split(names[queue[first]], path, "\n")
			for (i = 1; i <= found; i++) if (path[i] != "") start(path[i])
		}
		for (i = 1; i <= total; i++) if (!(order[i] in used)) print order[i]
	}
' <(printf '%s\n' "$scripts") <(printf '%s\n' "$declared" "$hooks") - <<<"$mentions") || fail "awk failed"
[ -n "$unused" ] || exit 0

{
	echo "✗ Nothing uses these scripts (unused-scripts):"
	while IFS= read -r path; do echo "    $path"; done <<<"$unused"
	echo "  Delete each with its tests, or call it. One that is run by hand or by another"
	echo "  repository says so in its header:  # used-by: who, and what for"
} >&2
exit 1
