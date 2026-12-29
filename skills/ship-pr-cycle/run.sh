#!/bin/bash
set -euo pipefail
# auto-register: false
# (#2717) One local review per branch, then CodeRabbit on the pull request.
# SKILL.md describes the flow; _lib/branch-review.sh holds the rules both push
# gates share. This file is the same in the plugin (skills/ship-pr-cycle/) and
# in a consumer (.claude/skills/ship-pr-cycle/): _lib/ is two levels up in both.

usage() {
	cat <<'EOF'
Usage: run.sh <command>

  status        Where this branch stands, and what to do next. Exit 0 when it
                may be pushed, 1 when it may not, 2 when that cannot be told.

  start [--again]
                Write the brief for the branch's one reviewer, and print the
                prompt to start it with. After a review, only a branch that has
                outgrown it gets another, of the new part. --again forgets the
                earlier review and has the whole branch read.

  settle N fixed [--in PATH]
                Blocker N is fixed. Its file, or PATH, must have changed since
                the review, in a commit.

  settle N wrong "EVIDENCE"
                Blocker N is wrong. Say why, naming a path:line, or a command
                in backquotes and what it printed.

  pr status [PR]
  pr wait [PR] [--timeout MINUTES]
                CodeRabbit on the pull request: its verdict, what is open, and
                what to do next. wait returns once there is something to do;
                run it in the background.
EOF
}

die() {
	echo "ship-pr-cycle: $*" >&2
	exit 2
}

case "${1:-}" in
-h | --help | help)
	usage
	exit 0
	;;
'')
	usage >&2
	exit 2
	;;
esac

LIB="$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)/_lib"
[ -r "$LIB/branch-review.sh" ] || die "$LIB/branch-review.sh is missing. Fix the plugin install."
# shellcheck source=../../_lib/branch-review.sh
. "$LIB/branch-review.sh"

command -v jq >/dev/null 2>&1 || die "jq is not installed."
REPO=$(git rev-parse --show-toplevel 2>/dev/null) || die "run this inside the repository."

# CodeRabbit's side is (#2718) scripts/cr/pr-review.sh. Only the plugin has
# scripts/cr/, so a consumer runs the one in the release it pins.
if [ "$1" = "pr" ]; then
	shift
	root=$(cd -- "$LIB/.." && pwd)
	if [ ! -f "$root/scripts/cr/pr-review.sh" ]; then
		root=$(branch_review_plugin_root "$REPO" HEAD) ||
			die "the plugin release this repository pins is not in the plugin cache."
		[ -f "$root/scripts/cr/pr-review.sh" ] || die "$root is too old to have scripts/cr/pr-review.sh."
	fi
	exec bash "$root/scripts/cr/pr-review.sh" "$@"
fi

BRANCH=$(git -C "$REPO" symbolic-ref --quiet --short HEAD) || die "no branch is checked out here."
HEAD_SHA=$(git -C "$REPO" rev-parse HEAD) || die "this branch has no commit."
DIR=$(branch_review_dir "$REPO" "$BRANCH") || die "cannot name the directory for this branch's review."
RECORD="$DIR/record.json"
CMD="bash ${BASH_SOURCE[0]}"

base_or_die() {
	branch_review_base "$REPO" "$HEAD_SHA" ||
		die "no common commit with the default branch. Run: git fetch origin"
}

need_commits() {
	[ -z "$(git -C "$REPO" status --porcelain --untracked-files=no)" ] ||
		die "commit your changes first: $1"
}

# As in branch_review_check: an earlier branch of this name left no record here.
has_record() {
	local base
	base=$(branch_review_base "$REPO" "$HEAD_SHA") &&
		branch_review_has_record "$REPO" "$BRANCH" "$base" "$HEAD_SHA"
}

# Drop the directories of branches this repository no longer has.
prune() {
	local d f b
	for d in "$(dirname "$DIR")"/*/; do
		b=""
		for f in "$d"record.json "$d"request.json; do
			[ -n "$b" ] || [ ! -r "$f" ] || b=$(jq -r '.branch // empty' "$f" 2>/dev/null) || b=""
		done
		[ -n "$b" ] || continue
		git -C "$REPO" show-ref --verify --quiet "refs/heads/$b" && continue
		chmod -R u+rwX "${d:?}" 2>/dev/null || true
		rm -rf "${d:?}" || true
	done
}

# The files of the brief with their size, for the reviewer to plan by. $3 is the
# patch. For a second review, $2 is what branch_review_unseen printed.
list_files() {
	if [ -n "$2" ]; then
		awk -F '\t' 'FNR == NR { new[$2] = $1; next } $0 != "" { printf "- %s (%d new lines)\n", $0, new[$0] }' \
			<(printf '%s\n' "$2") <(printf '%s\n' "$1")
	else
		LC_ALL=C awk -F '\t' '
			FNR == NR { if (substr($0, length($1) + 2, 1) == "+") plus[$1]++; else minus[$1]++; next }
			$0 != "" { printf "- %s (+%d -%d)\n", $0, plus[$0], minus[$0] }
		' "$3" <(printf '%s\n' "$1")
	fi
}

write_brief() {
	local id="$1" base="$2" files="$3" since="$4" unseen="$5" deleted="" gone="" here=""
	deleted=$(branch_review_names "$REPO" "$base" "$HEAD_SHA" --diff-filter=D) || return 1
	if [ -n "$deleted" ]; then
		gone=$(grep -Fx -f <(printf '%s\n' "$deleted") <<<"$files" || true)
		here=$(grep -Fxv -f <(printf '%s\n' "$deleted") <<<"$files" || true)
	else
		here=$files
	fi
	cat <<EOF
# Review $id

You are the only local reviewer of this branch, and you did not write it. Read
it once and report what is wrong. Change nothing: no edits, no commits, no
comments anywhere. Do the reading yourself; do not hand it to other agents.

- Your work folder: $DIR/work.$id
- Repository: $REPO
- Branch: $BRANCH, commit $HEAD_SHA
- Read a file as reviewed with: git -C "$REPO" show $HEAD_SHA:PATH
EOF
	if [ -n "$since" ]; then
		cat <<EOF
- The change: git -C "$REPO" diff -M --text $since $HEAD_SHA -- PATH

An earlier review covered this branch up to $since. Report only on what is
new since then.
EOF
	else
		cat <<EOF
- The change: git -C "$REPO" diff -M --text $base $HEAD_SHA -- PATH
EOF
	fi
	cat <<EOF

## What it is meant to do

The commits, oldest first. Their messages say more, and so do the issues they
name (gh issue view N):

    git -C "$REPO" log --reverse $base..$HEAD_SHA

EOF
	git -C "$REPO" log --reverse --format='- %h %s' "$base..$HEAD_SHA"
	if [ -n "$here" ]; then
		printf '\n## Files to read\n\n'
		list_files "$here" "$unseen" "$DIR/request.$id.patch"
	fi
	if [ -n "$gone" ]; then
		cat <<EOF

## Deleted files

You need not read these. Check that nothing still uses them. A file that moved
is here under its old name: with both names as PATH, the command above shows
only what changed in it.

EOF
		awk '{ print "- " $0 }' <<<"$gone"
	fi
	cat <<EOF

## What to look for

- Input or state for which the code does the wrong thing. Give the case.
- Failures nobody would see: an error dropped, a check that passes when it
  could not run, a message that claims what did not happen.
- Security: untrusted text run as code, secrets shown or stored, a permission
  or a gate made weaker.
- Tests that would still pass with the change taken out, and new behaviour
  with no test.
- Something renamed, moved or removed that is still used under its old name.
- Comments, documents and messages that the code contradicts.
- The repository's own rules (CLAUDE.md, AGENTS.md).

Check each suspicion before you report it: run the code on a small case in
your work folder, or read the lines that settle it. Leave out matters of
taste, and anything you could not back up.

Your work folder is new, empty and yours alone. Build every test case in it,
and write, move and delete nothing outside it. A temporary or scratch folder
that your session gives you holds other work's files too, whatever they are
called: leave them as they are. If you cannot write to your work folder, make
one new folder with mktemp -d and keep to that one.

A finding is a BLOCKER when the change should not go out with it: it breaks
something, loses data, leaks a secret, weakens a check, or makes something the
branch promises untrue. Everything else is a NOTE, and ten notes are enough.

## Your report

End with exactly this as your final message, one line per finding:

BRANCH-REVIEW $id
path/to/file:LINE - [BLOCKER] What is wrong, and the case that shows it.
path/to/file:LINE - [NOTE] What is wrong.
FINDINGS: 2

The number counts the lines above it; with nothing to report it is
"FINDINGS: 0". For a finding about a whole file use line 1. A program reads
this report and sends it back if it is not in this form.
EOF
}

cmd_start() {
	local again=0 asked="" base="" files="" open="" since="" unseen="" id="" patch="" prompt="" room=""
	case "${1:-}" in
	'') ;;
	--again) again=1 ;;
	*) die "start takes --again or nothing, not '$1'." ;;
	esac
	need_commits "the reviewer reads commits."
	base=$(base_or_die)
	files=$(branch_review_files "$REPO" "$base" "$HEAD_SHA") || die "git could not list what $BRANCH changes."
	if [ -z "$files" ] || { [ "$again" -eq 0 ] && branch_review_check "$REPO" "$BRANCH" "$HEAD_SHA" >/dev/null; }; then
		branch_review_check "$REPO" "$BRANCH" "$HEAD_SHA"
		return 0
	fi
	mkdir -p "$DIR"
	chmod 700 "$HOME/.claude/branch-review" "$DIR"
	prune
	if [ "$again" -eq 0 ] && asked=$(jq -er --arg base "$base" --arg head "$HEAD_SHA" \
		'select(.base == $base and .head == $head) | .prompt' "$DIR/request.json" 2>/dev/null); then
		echo "This review has been asked for already, and no report is recorded."
		rm -f "$DIR/not-recorded"
		say_prompt "$asked"
		return 0
	fi
	if [ "$again" -eq 1 ] || ! has_record; then
		rm -f "$RECORD" "$DIR/seen.patch"
	elif ! open=$(branch_review_open "$RECORD"); then
		die "$RECORD is damaged. Run: $CMD start --again"
	elif [ -n "$open" ]; then
		branch_review_check "$REPO" "$BRANCH" "$HEAD_SHA" || true
		die "settle the open blockers first. The next reviewer then reads the fixes too."
	fi
	# From here on an earlier request counts for nothing. Its patch goes too: a
	# recorder that is about to store its report then finds none, and does not
	# store it as a review of this commit.
	rm -f "$DIR"/request.* "$DIR/not-recorded" "$DIR"/rejected.*
	# (#2745) So does the folder that the earlier reviewer worked in. One that
	# holds a read-only directory must not stop this start.
	chmod -R u+rwX "${DIR:?}"/work.* 2>/dev/null || true
	rm -rf "${DIR:?}"/work.* || echo "warning: the earlier reviewer's work folder under $DIR could not be removed." >&2
	id=$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n')
	# The reviewer builds its test cases here, and nowhere else: the brief names
	# this folder. A scratch folder of its session holds other work's files.
	mkdir -m 700 "$DIR/work.$id" || die "cannot make the reviewer's work folder $DIR/work.$id."
	patch="$DIR/request.$id.patch"
	branch_review_patch "$REPO" "$base" "$HEAD_SHA" "$files" >"$patch" || die "git could not diff $BRANCH."
	room=$(branch_review_room "$patch")
	if [ -e "$RECORD" ]; then
		since=$(jq -er '.head | strings' "$RECORD") || die "$RECORD is damaged. Run: $CMD start --again"
		unseen=$(branch_review_unseen "$DIR/seen.patch" "$patch") ||
			die "$DIR/seen.patch is damaged. Run: $CMD start --again"
		files=$(cut -f2- <<<"$unseen")
	fi
	write_brief "$id" "$base" "$files" "$since" "$unseen" >"$DIR/brief.md" || die "git could not list what $BRANCH deletes."
	prompt="Read $DIR/brief.md (review $id) and do exactly what it says."
	jq -n --arg id "$id" --arg branch "$BRANCH" --arg base "$base" --arg head "$HEAD_SHA" \
		--arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg prompt "$prompt" --argjson room "$room" \
		'{id: $id, branch: $branch, base: $base, head: $head, at: $at, prompt: $prompt, room: $room}' \
		>"$DIR/request.json.tmp"
	mv -f "$DIR/request.json.tmp" "$DIR/request.json"
	echo "The brief is written. Files to review: $(grep -c . <<<"$files")${since:+, and in them only what is new since the last review}."
	say_prompt "$prompt"
}

say_prompt() {
	cat <<EOF

Start one fresh agent with exactly this prompt, and add nothing to it. Any
general-purpose or reviewer type will do, but not a fork: a fork already
believes what you believe.

  $1

Its report is recorded when it finishes. Then run: $CMD status
EOF
}

cmd_status() {
	local rc=0 notes=""
	branch_review_check "$REPO" "$BRANCH" "$HEAD_SHA" || rc=$?
	if has_record; then
		notes=$(jq -r '.findings[]? | select(.level == "note") | "  \(.n)  \(.path):\(.line)  \(.text)"' "$RECORD" 2>/dev/null) || notes=""
		[ -z "$notes" ] || printf 'Notes, which do not block:\n%s\n' "$notes"
	fi
	if [ "$rc" -eq 0 ]; then
		if [ "$(git -C "$REPO" rev-parse --verify --quiet "refs/remotes/origin/$BRANCH")" = "$HEAD_SHA" ]; then
			echo "It is pushed. Next: $CMD pr status"
		else
			echo "Next: git push -u origin $BRANCH. A branch without a pull request gets one from the github-pr-creation skill."
		fi
	fi
	return "$rc"
}

cmd_settle() {
	local n="${1:-}" how="${2:-}" path="" base="" before="" now="" evidence="" state=""
	case "$n" in '' | *[!0-9]*) die "settle needs the number of a blocker: $CMD status" ;; esac
	has_record || die "there is no review of $BRANCH to settle. Run: $CMD start"
	path=$(jq -er --argjson n "$n" '.findings[] | select(.n == $n and .level == "blocker") | .path' "$RECORD") ||
		die "the review has no blocker $n. Run: $CMD status"
	shift 2 2>/dev/null || die "say how blocker $n was settled: fixed, or wrong \"EVIDENCE\"."
	case "$how" in
	fixed)
		if [ "${1:-}" = "--in" ]; then
			[ -n "${2:-}" ] || die "--in needs the path of the file that holds the fix."
			path=$2
			shift 2
		fi
		[ $# -eq 0 ] || die "settle $n fixed takes --in PATH or nothing."
		need_commits "a fix counts once it is committed."
		base=$(base_or_die)
		# From git, not from seen.patch: that has no lines of an exempt file, and
		# the fix may be in one.
		before=$(branch_review_patch "$REPO" "$(jq -r .base "$RECORD")" "$(jq -r .head "$RECORD")" "$path") ||
			die "git could not diff what was reviewed. Run: $CMD start --again"
		now=$(branch_review_patch "$REPO" "$base" "$HEAD_SHA" "$path") || die "git could not diff $BRANCH."
		if [ "$before" = "$now" ]; then
			die "$path has not changed since the review. If the fix is in another file: $CMD settle $n fixed --in PATH"
		fi
		state=fixed
		evidence="$path changed, commit $HEAD_SHA"
		;;
	wrong)
		[ $# -eq 1 ] || die "settle $n wrong takes one argument, the evidence, in quotes."
		evidence=$1
		if [ "${#evidence}" -lt 24 ] || ! grep -qE '[^[:space:]]+:[0-9]+|`[^`]+`' <<<"$evidence"; then
			die "that does not show why blocker $n is wrong. Name a path:line, or a command in backquotes and what it printed."
		fi
		state=wrong
		;;
	*) die "blocker $n is settled as 'fixed' or 'wrong', not '$how'." ;;
	esac
	jq --argjson n "$n" --arg state "$state" --arg evidence "$evidence" \
		'(.findings[] | select(.n == $n)) |= (.state = $state | .evidence = $evidence)' \
		"$RECORD" >"$RECORD.tmp"
	mv -f "$RECORD.tmp" "$RECORD"
	echo "Blocker $n is settled as $state."
	branch_review_check "$REPO" "$BRANCH" "$HEAD_SHA" || true
}

command=$1
shift
case "$command" in
status) cmd_status "$@" ;;
start) cmd_start "$@" ;;
settle) cmd_settle "$@" ;;
*)
	usage >&2
	die "no such command: $command"
	;;
esac
