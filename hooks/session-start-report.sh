#!/bin/bash
set -euo pipefail
# event: SessionStart
# Tells a new session what needs attention in this repository.
#
#   session-start-report.sh          the hook: JSON, with what is new
#   session-start-report.sh --all    every note, as text
#
# (#2726) Notes that say the same at every start are soon read by nobody, so
#   alert TEXT       is shown every time: what failed, a check that could not be
#                    made, a deploy that is due, what the next push will be
#                    refused for;
#   note KEY TEXT    is shown once a week, or when KEY changes. KEY is a name
#                    and, after ": ", what makes the note news. Something that
#                    changes by itself, like an age, is not part of it.
# The notes that are left out are named in one line. What was shown is kept for
# the repository, in its main checkout, so a new worktree does not repeat it.

ALL=""
[ "${1:-}" != "--all" ] || ALL=1

# Before any cd: the hook may have been started by a relative path.
_SSR_DIR=$(CDPATH='' cd -- "$(dirname "${BASH_SOURCE[0]}")" && pwd)

# Compact/resume may set cwd outside repo root. If cwd doesn't have a
# .claude/ child, navigate to the script's resolved repo root. Tests that
# pre-cd into an isolated tmpdir-with-.claude/ keep their isolation.
if [ ! -d ".claude" ]; then
	REPO_ROOT=$(git rev-parse --show-toplevel 2>/dev/null || { cd "$_SSR_DIR/../.." && pwd; })
	cd "$REPO_ROOT" || exit 2
fi

_HOOK_START=$(date +%s)
for lib in _lib.sh ../_lib/branch-review.sh ../_lib/main-checkout.sh ../_lib/label-rules.sh; do
	# shellcheck source=/dev/null
	[ ! -r "$_SSR_DIR/$lib" ] || . "$_SSR_DIR/$lib"
done
trap 'hook_log_run "$0" "$?" "$_HOOK_START" 2>/dev/null || true' EXIT

MAIN=$(main_checkout 2>/dev/null) || MAIN=$PWD
SEEN="$MAIN/.claude/.session-state/start-notes" # "<when it was shown><tab><key>"
WEEK_AGO=$((_HOOK_START - 604800))
shown="" same="" seen_now=""

alert() {
	shown="$shown
• $1"
}

note() {
	local key="${1//$'\n'/ }"
	if [ -z "$ALL" ] && KEY="$key" awk -F '\t' -v since="$WEEK_AGO" '
		$1 > since && $2 == ENVIRON["KEY"] { found = 1 }
		END { exit !found }' "$SEEN" 2>/dev/null; then
		same="$same, ${key%%:*}"
		return 0
	fi
	alert "$2"
	seen_now="$seen_now$_HOOK_START	$key
"
}

# Whether the file was last written more than so many minutes ago.
_older() { [ -n "$(find "$1" -mmin "+$2" 2>/dev/null)" ]; }

# --- what the next push will be refused for ---------------------------------

# (#2717) The branch's one local review, by the push gate's own function, so the
# two cannot disagree. main and a detached HEAD are not pushed.
branch=$(git symbolic-ref --quiet --short HEAD 2>/dev/null) || branch=""
if [ -n "$branch" ] && [ "$branch" != main ] && [ "$(type -t branch_review_check)" = function ]; then
	review=$(branch_review_check . "$branch" "$(git rev-parse HEAD)" 2>/dev/null) ||
		alert "Before the next push: $review"
fi

# --- what failed, and what is due -------------------------------------------

failing=$(tail -100 .claude/hook-runs.jsonl 2>/dev/null | jq -nRr '
	[inputs | fromjson? | objects] | group_by(.hook)
	| map({hook: .[0].hook, runs: length, failed: (map(select(.exit != 0)) | length)}
		| select(.runs >= 5 and .failed * 10 > .runs) | "\(.hook) \(.failed)/\(.runs)")
	| join(", ")' 2>/dev/null) || failing=""
[ -z "$failing" ] || alert "Hooks that failed in more than 10% of their last runs: $failing"

# The nightly run, by its own log: other jobs write into the folder too.
if [ -d "$MAIN/maintain-logs" ]; then
	nightly="" hours="${MAINTAIN_MAX_AGE_HOURS:-48}"
	for log in "$MAIN"/maintain-logs/launchd.out.log \
		"$MAIN"/maintain-logs/[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9].log; do
		[ -f "$log" ] || continue
		if [ -z "$nightly" ] || [ "$log" -nt "$nightly" ]; then nightly=$log; fi
	done
	if [ -z "$nightly" ]; then
		alert "maintain-logs/ has no log of a nightly run, so it never ran here"
	elif _older "$nightly" $((hours * 60)); then
		alert "The nightly run wrote nothing for more than $hours hours. Is its job loaded? ($nightly)"
	else
		# How the last run ended. Without its last line it stopped half way, or
		# is still at work.
		ending=$(LC_ALL=C awk '
			/=== PHASE 1/ { ending = "" }
			/Maintenance complete/ { ending = $0 }
			END { print ending }' "$nightly") || ending=""
		case "$ending" in
		*"complete with "*) alert "The last nightly run: ${ending#*\] } ($nightly)" ;;
		"") ! _older "$nightly" 60 || alert "The last nightly run stopped before its end ($nightly)" ;;
		esac
	fi
fi

# Renovate's merges change image pins, and nothing recreates the containers
# before the nightly run.
if [ -x .claude/hooks/check-deploy-drift.sh ]; then
	rc=0
	drift=$(.claude/hooks/check-deploy-drift.sh --quiet 2>&1) || rc=$?
	case "$rc" in
	0) ;;
	1) alert "${drift#• }" ;;
	2) alert "⚠ Deploy drift is unchecked: yq or docker is missing, or docker does not run" ;;
	*) alert "🔴 The deploy drift check crashed (rc=$rc): ${drift:-no output}" ;;
	esac
fi

# More than 3 skips a day mean that the gate asks for something nobody can give
# it, which is a fault to fix (#561). A row names the gate that was skipped
# (#2545); rows without a name are from the pre-push hook.
skips=$(jq -nRr --arg today "$(date -u +%Y-%m-%d)" '
	[inputs | fromjson? | objects | select((.ts // "") | tostring | startswith($today)) | .gate // "pre-push"]
	| select(length > 3)
	| "\(length) time(s) today (\(group_by(.) | map("\(.[0])=\(length)") | join(", ")))"
	' .claude/logs/pipeline-skip.jsonl 2>/dev/null) || skips=""
[ -z "$skips" ] ||
	alert "⚠ PIPELINE_GATE_SKIP used $skips — a skip has become the routine. Find out why the gate keeps refusing, and fix that."

# The weekly run of all tests counts for a week at both gates (_lib/test-pass.sh).
if [ -f "$MAIN/.claude/logs/bats-run.jsonl" ]; then
	last=$(grep '"baseline":true' "$MAIN/.claude/logs/bats-run.jsonl" | tail -1 |
		jq -r '.ts | fromdateiso8601' 2>/dev/null) || last=0
	if [ "${last:-0}" -eq 0 ]; then
		note "weekly tests" "No bats baseline run recorded yet — install via scripts/install-bats-baseline-scheduler.sh (--verify tells whether it is)"
	elif [ "$last" -lt $((_HOOK_START - 14 * 86400)) ]; then
		alert "The weekly run of all tests is $(((_HOOK_START - last) / 86400)) days old. See scripts/install-bats-baseline-scheduler.sh --verify"
	fi
fi

# In the plugin: without its git hook, a merge releases nothing and says nothing
# (#2725). All worktrees share that hook, and merges are pulled into the main
# checkout, so the script there knows what it has to be.
installer="$MAIN/scripts/install-plugin-git-hooks.sh"
if [ -x "$installer" ] && ! "$installer" --check >/dev/null 2>&1; then
	alert "The git hook that releases this plugin after a merge is missing or out of date, or could not be checked. Run $installer"
fi

# --- GitHub -----------------------------------------------------------------

# Renovate lists what waits for a yes under "Pending Approval", and leaves that
# heading out when nothing does.
if issues=$(gh issue list --state open --limit 500 --json number,title,labels,body 2>/dev/null) &&
	bare=$(jq -r 'map(select(any(.labels[]; .name | startswith("priority:")) | not) | .number) | join(", ")' <<<"$issues") &&
	waiting=$(jq -r 'map(select(.title == "Dependency Dashboard"))[]
		| (.body | split("\n## ")[1:] | map(select(test("^[^\n]*approval"; "i"))) | join("\n")
			| [scan("- \\[ \\][^\n]*")]) as $boxes
		| select($boxes != []) | "\($boxes | length) on #\(.number)\t\($boxes | join(" "))"' <<<"$issues"); then
	# (#2738) A repository that has .github/label-rules.yml has rules of its
	# own. What breaks them is said in place of the priority note, and an
	# issue that a script files with labels of its own is left out of it.
	# The library is read, not the plugin's command: a consumer's copy of this
	# hook has the library beside it (.claude/_lib) and no scripts/ folder.
	# The note names ten issues at most, each in a few words: a hook's text is
	# cut off past 10,000 characters, and a repository can have hundreds.
	rules_root=$(git rev-parse --show-toplevel 2>/dev/null) || rules_root=$PWD
	if [ -f "$rules_root/.github/label-rules.yml" ] && command -v lr_load >/dev/null 2>&1; then
		rules_rc=0
		rules_why=""
		lr_load "$rules_root" 2>/dev/null || rules_rc=$?
		broken=""
		if [ "$rules_rc" = 0 ]; then
			broken=$(lr_check_issues --brief <<<"$issues" 2>/dev/null) || rules_rc=$?
			[ "$rules_rc" -le 1 ] || rules_why="GitHub's list of the open issues is not one that the check can read"
		else
			# Once more, for its words: it says which file, and what is wrong in it.
			rules_why=$( (lr_load "$rules_root" 2>&1 >/dev/null || true) | head -1)
			rules_why=${rules_why#label rules: }
			rules_rc=2
		fi
		case "$rules_rc" in
		0) ;;
		1)
			broken_n=$(grep -c '' <<<"$broken")
			broken_more=""
			[ "$broken_n" -le 10 ] || broken_more=", and $((broken_n - 10)) more"
			note "label rules: $(cksum <<<"$broken" | cut -d' ' -f1)" \
				"Open issues that break .github/label-rules.yml: $(head -10 <<<"$broken" | paste -sd'|' - | sed 's/|/, /g')$broken_more"
			;;
		*) alert "The open issues could not be checked against .github/label-rules.yml: ${rules_why:-the reason is not known}" ;;
		esac
	else
		[ -z "$bare" ] || note "issues without a priority: $bare" "Open issues without a priority label: $bare"
	fi
	[ -z "$waiting" ] || note "updates to approve: ${waiting#*$'\t'}" \
		"Updates that wait for a yes: ${waiting%%$'\t'*}, the Dependency Dashboard (skills dashboard-analysis, dashboard-approve)"
else
	alert "⚠ GitHub did not answer: open issues and the Dependency Dashboard are unchecked"
fi

# A scheduled workflow that is off on GitHub runs here instead, through
# .claude/local-backups/run-workflow.sh, which notes each good run.
if [ -d "$MAIN/.claude/local-backups/.last-run" ]; then
	late="" unread=""
	off=$(gh workflow list --all --limit 100 --json path,state \
		--jq '.[] | select(.state == "disabled_manually").path' 2>/dev/null) ||
		alert "⚠ GitHub did not answer: the scheduled jobs of this machine are unchecked"
	while IFS= read -r workflow; do
		[ -f "$workflow" ] || continue
		cron=$(yq -r '.on.schedule[0].cron // ""' "$workflow" 2>/dev/null) || unread="$unread, $workflow"
		[ -n "$cron" ] || continue
		read -r _ _ day month weekday <<<"$cron"
		months=${month//[^,]/}
		# Only digits of the file go into the sum: bash would run a $(...) there.
		case "$day $month $weekday" in
		"* * *") days=1 ;;
		"* * "*) days=7 ;;
		*" * "*) days=31 ;;
		*" */"*) days=$((31 * 10#0${month//[!0-9]/})) ;;
		*) days=$((372 / (${#months} + 1))) ;; # some months of the year, as in "1,4,7,10"
		esac
		name=${workflow##*/}
		name=${name%.*}
		run="$MAIN/.claude/local-backups/.last-run/$name.ts"
		if [ ! -f "$run" ]; then
			late="$late, $name (never)"
		elif _older "$run" $((days * 1440 + 720)); then
			late="$late, $name ($(date -r "$run" +%F))"
		fi
	done <<<"$off"
	[ -z "$unread" ] || alert "⚠ yq could not read the schedule in: ${unread#, }"
	[ -z "$late" ] || note "overdue jobs${late//, /: }" \
		"Scheduled jobs of this machine without a good run in time: ${late#, }. Run one: .claude/local-backups/run-workflow.sh NAME"
fi

# --- what piles up ----------------------------------------------------------

LOG_FILE=".claude/session-log.jsonl"
if [ -f "$LOG_FILE" ] && _older "$LOG_FILE" 1500; then
	mkdir -p .claude/session-log-archive
	mv "$LOG_FILE" ".claude/session-log-archive/$(date -u +%Y-%m-%dT%H%M%S).jsonl"
fi
count=$(jq -nR '[inputs | fromjson? | objects | select(.signal_type == "correction")] | length' "$LOG_FILE" 2>/dev/null) || count=0
[ "$count" -eq 0 ] || note "corrections" "$count correction signals captured last session — consider running /retro"

count=$(find .claude/retro-drafts -type f -name '*.md' 2>/dev/null | wc -l | tr -d ' ') || count=0
[ "$count" -eq 0 ] || note "retro drafts: $count" "$count unfollowed /retro draft(s) in .claude/retro-drafts/"

dir=$(memory_dir 2>/dev/null) || dir=""
count=$(find "$dir" -maxdepth 1 -type f -name '*.md' 2>/dev/null | wc -l | tr -d ' ') || count=0
[ "$count" -le "${MEM_COUNT_THRESHOLD:-25}" ] ||
	note "memory files" "$count memory files in $dir (threshold ${MEM_COUNT_THRESHOLD:-25}) — consider running memory-consolidate skill"

# The nightly database dumps go there (#277). How full the iCloud plan is,
# macOS does not tell.
dir=$(sed -n 's/^BACKUP_DIR="\{0,1\}\([^"]*\)"\{0,1\}$/\1/p' config.env 2>/dev/null | head -1) || dir=""
if [ -n "$dir" ] && [ -d "$dir" ]; then
	full=$(df -P "$dir" 2>/dev/null | awk 'NR == 2 { print $5 + 0 }') || full=0
	[ "${full:-0}" -lt 90 ] ||
		note "disk space: $((full / 5 * 5))%" "The disk of BACKUP_DIR is ${full}% full, so the database dumps may fail"
fi

# Leftovers in the main checkout: changes on main, branches that no worktree
# uses, tags that only one side has.
if [ -d .git ]; then
	changes=$(git status --porcelain 2>/dev/null | cut -c4- | paste -sd, -) || changes=""
	[ "$branch" != main ] || [ -z "$changes" ] ||
		note "changes on main: $changes" "Uncommitted changes on main: $(printf '%.300s' "$changes")"

	branches=$(git for-each-ref --sort=-committerdate \
		--format='%(refname:short)%09%(worktreepath)%09%(upstream:track)' refs/heads 2>/dev/null | awk -F '\t' '
		$1 == "main" || $2 != "" { next }
		{ n++; gone += ($3 == "[gone]"); if (n <= 5) newest = newest ", " $1 }
		END { if (n) printf "%d, %d of them deleted on GitHub: %s%s", n, gone, substr(newest, 3), (n > 5 ? ", …" : "") }') || branches=""
	[ -z "$branches" ] || note "local branches: $branches" "Local branches that no worktree uses: $branches"

	if remote=$(git ls-remote --tags --refs origin 'v*' 2>/dev/null); then
		tags=$(comm -3 <(git tag --list 'v*' | sort) <(sed -n 's#.*refs/tags/##p' <<<"$remote" | sort) |
			tr -d '\t' | paste -sd, -) || tags=""
		[ -z "$tags" ] || note "tags: $tags" "Tags that only this checkout or only GitHub has: $tags"
	elif git remote get-url origin >/dev/null 2>&1; then
		alert "⚠ git got no answer from origin: the tags there are unchecked"
	fi
fi

# (#152) In the plugin: the consumers that are behind its version. rc 1 also
# means that one of them could not be read. That can stay so for good, with the
# same words at every start, so it is a note too.
if [ -x scripts/cascade-status.sh ]; then
	rc=0
	behind=$(scripts/cascade-status.sh --quiet 2>&1) || rc=$?
	case "$rc" in
	0) ;;
	1) note "consumers: $behind" "$behind" ;;
	*) alert "The check of the consumers failed (rc=$rc): ${behind:-no output}" ;;
	esac
fi

# --- the answer -------------------------------------------------------------

if [ -n "$ALL" ]; then
	printf '%s\n' "${shown#?}"
	exit 0
fi

[ -z "$same" ] || same="As before: ${same#, }. In full: bash $_SSR_DIR/session-start-report.sh --all"
if [ -n "$shown" ]; then
	shown="$shown${same:+
• $same}"
elif [ -n "$same" ]; then
	shown=" nothing new. $same"
else
	exit 0
fi

# Entries of more than a week ago count no more. When this cannot be written,
# the next start shows everything again.
if mkdir -p "${SEEN%/*}" 2>/dev/null && {
	awk -F '\t' -v since="$WEEK_AGO" '$1 > since' "$SEEN" 2>/dev/null || true
	printf '%s' "$seen_now"
} 2>/dev/null >"$SEEN.$$"; then
	mv "$SEEN.$$" "$SEEN" || rm -f "$SEEN.$$"
fi

jq -nc --arg ctx "📊 Meta-learning status:$shown" \
	'{hookSpecificOutput: {hookEventName: "SessionStart", additionalContext: $ctx}}'
