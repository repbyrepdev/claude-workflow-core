#!/bin/bash
set -euo pipefail
# (#2548, #2718) A pull request's open CodeRabbit threads: list them, answer
# one with evidence, and close it.
#
# A finding is fixed in the code, or it is answered here as one of these:
#
#   verified-fixed      The fix is in the commit under review. Needs --path, and
#                       `git show HEAD:<path>` must work: a commit message once
#                       claimed a fix that the tree did not have (#2540).
#   false-positive      The finding is wrong. Show what disproves it.
#   rejected-by-design  The finding is right and stays as it is. Say why.
#
# The answer closes the thread too (#2718). CodeRabbit writes back but leaves a
# declined finding open, and it approves a commit only once every thread on the
# pull request is closed. It may still object after that. What it wrote last in
# a thread that it did not close itself is listed under "answers", because
# nothing else reads a closed thread.
#
# Whether a thread has an answer is read from GitHub each time, never from a
# local log, so it survives a session and cannot drift from the pull request.
#
# Usage:
#   thread-reply.sh PR [--list | --count | --json]
#   thread-reply.sh PR --thread ID --class CLASS --body TEXT [--path FILE]
#                      [--keep-open] [--dry-run]
#   thread-reply.sh PR --thread ID --resolve [--dry-run]
#                      Closes a thread that has an answer, or that is outdated.
#                      Outdated says that its line changed, not that the finding
#                      is fixed: check that first.
#
# Exit: 0 done, 2 wrong use or GitHub could not be read, 3 refused because the
# evidence is missing.

SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname "$0")" && pwd)
# Both sources are guarded: an absent lib would leave the predicate variables
# empty, and `select( == 0)` is a jq syntax error at runtime, a confusing crash
# in place of a clear refusal.
for _dep in "$SCRIPT_DIR/../_common.sh" "$SCRIPT_DIR/../../_lib/cr-thread-state.sh"; do
	if [ ! -r "$_dep" ]; then
		echo "thread-reply: required lib not readable: $_dep" >&2
		exit 2
	fi
done
# shellcheck source=../_common.sh
source "$SCRIPT_DIR/../_common.sh"
# (#2548) How a thread reads, shared with hooks/_pr-cr-findings.sh so that this
# list and the merge gate cannot disagree.
# shellcheck source=../../_lib/cr-thread-state.sh
source "$SCRIPT_DIR/../../_lib/cr-thread-state.sh"

# skill-bypass-guard permits the gh api calls below for a skill wrapper.
export SKILL_WRAPPER=1

PR=""
MODE="list"
DRY_RUN=0
THREAD_ID=""
CLASS=""
BODY=""
SUBJECT_PATH=""
KEEP_OPEN=0
RESOLVE_ONLY=0

while [ "$#" -gt 0 ]; do
	case "$1" in
	--list)
		MODE="list"
		shift
		;;
	--count)
		MODE="count"
		shift
		;;
	--json)
		MODE="json"
		shift
		;;
	--dry-run)
		DRY_RUN=1
		shift
		;;
	--thread)
		[ -n "${2:-}" ] || scm_fail "--thread requires a review-thread node id"
		THREAD_ID="$2"
		MODE="reply"
		shift 2
		;;
	--class)
		[ -n "${2:-}" ] || scm_fail "--class requires a value"
		CLASS="$2"
		shift 2
		;;
	--body)
		[ -n "${2:-}" ] || scm_fail "--body requires text"
		BODY="$2"
		shift 2
		;;
	--path)
		[ -n "${2:-}" ] || scm_fail "--path requires a repo-relative path"
		SUBJECT_PATH="$2"
		shift 2
		;;
	--keep-open)
		KEEP_OPEN=1
		shift
		;;
	--resolve)
		RESOLVE_ONLY=1
		shift
		;;
	-h | --help)
		grep '^#' "$0" | sed 's/^# \?//'
		exit 0
		;;
	-*)
		scm_fail "unknown flag: $1"
		;;
	*)
		if [ -z "$PR" ] && [[ $1 =~ ^[0-9]+$ ]]; then
			PR="$1"
		else
			scm_fail "unknown or invalid arg: $1"
		fi
		shift
		;;
	esac
done

[ -n "$PR" ] || scm_fail "usage: $0 <pr-num> [--list|--count|--json] [--thread ID --class C --body TEXT]"

# Reply-only options in a read mode are a MISTAKE, not a no-op. `--class
# verified-fixed --body "..."` without `--thread` silently printed the list
# and exited 0, which reads as "the reply was posted" — the one outcome this
# script must never fake. Refuse instead, naming the missing flag.
if [ "$MODE" != "reply" ]; then
	_stray=""
	[ "$DRY_RUN" = "1" ] && _stray="$_stray --dry-run"
	[ -n "$CLASS" ] && _stray="$_stray --class"
	[ -n "$BODY" ] && _stray="$_stray --body"
	[ -n "$SUBJECT_PATH" ] && _stray="$_stray --path"
	[ "$KEEP_OPEN" = "1" ] && _stray="$_stray --keep-open"
	[ "$RESOLVE_ONLY" = "1" ] && _stray="$_stray --resolve"
	[ -z "$_stray" ] ||
		scm_fail "reply-only option(s)$_stray given in --$MODE mode; add --thread <id> to post a reply, or drop them to read"
fi

# --- wrong use, before any network call -----------------------------------
if [ "$MODE" = "reply" ] && [ "$RESOLVE_ONLY" = "1" ]; then
	if [ -n "$CLASS$BODY$SUBJECT_PATH" ] || [ "$KEEP_OPEN" = "1" ]; then
		scm_fail "--resolve closes a thread as it is; to answer it, use --class and --body instead"
	fi
elif [ "$MODE" = "reply" ]; then
	[ -n "$CLASS" ] || scm_fail "--thread requires --class"
	[ -n "$BODY" ] || scm_fail "--thread requires --body"
	case "$CLASS" in
	actionable)
		# An actionable finding is closed by CHANGING THE CODE. An answer here
		# would let a real defect leave with prose attached.
		echo "thread-reply: class 'actionable' is not repliable — fix it in the code instead." >&2
		echo "  Commit the fix and push it together with the others of this round; the" >&2
		echo "  next review confirms it. The reply classes are for findings that need" >&2
		echo "  EVIDENCE, not a code change." >&2
		exit 2
		;;
	verified-fixed)
		[ -n "$SUBJECT_PATH" ] || scm_fail "--class verified-fixed requires --path (the file whose fix is being claimed)"
		;;
	false-positive | rejected-by-design) ;;
	*)
		scm_fail "--class must be one of: actionable | verified-fixed | false-positive | rejected-by-design"
		;;
	esac
fi

# Separate stderr so a warning on the success path cannot pollute the value.
TMPERR=$(mktemp) || scm_fail "mktemp failed"
trap 'rm -f "$TMPERR"' EXIT

if [ "$CLASS" = "verified-fixed" ] && ! git show "HEAD:$SUBJECT_PATH" >/dev/null 2>"$TMPERR"; then
	echo "thread-reply: REFUSING the verified-fixed reply." >&2
	echo "  git show HEAD:$SUBJECT_PATH failed — that path is not in the" >&2
	echo "  committed tree at HEAD, so the fix being claimed is not there." >&2
	echo "  $(head -c 300 "$TMPERR" 2>/dev/null || echo "")" >&2
	exit 3
fi

if ! OWNER_REPO=$(gh repo view --json nameWithOwner --jq .nameWithOwner 2>"$TMPERR"); then
	scm_fail "gh repo view failed: $(cat "$TMPERR" 2>/dev/null || echo "")"
fi
OWNER="${OWNER_REPO%/*}"
REPO="${OWNER_REPO#*/}"

# --- read: every review thread, paginated ---------------------------------
#
# Paginated, because the merge depends on it: a PR whose 101st thread is
# unaddressed must not read as clean. Truncation here would be a fail-open.
_fetch_threads() {
	local cursor="" page all="[]" has_next page_n=0
	while :; do
		page_n=$((page_n + 1))
		local args=(-f "owner=$OWNER" -f "repo=$REPO" -F "pr=$PR")
		[ -n "$cursor" ] && args+=(-f "cursor=$cursor")
		if ! page=$(gh api graphql "${args[@]}" -f query='
query($owner: String!, $repo: String!, $pr: Int!, $cursor: String) {
  repository(owner: $owner, name: $repo) {
    pullRequest(number: $pr) {
      reviewThreads(first: 100, after: $cursor) {
        pageInfo { hasNextPage endCursor }
        nodes {
          id
          isResolved
          isOutdated
          resolvedBy { login }
          path
          line
          originalLine
          comments(first: 100) {
            nodes { author { login } body }
          }
        }
      }
    }
  }
}' 2>"$TMPERR"); then
			scm_fail "gh graphql reviewThreads failed: $(cat "$TMPERR" 2>/dev/null || echo "")"
		fi
		if printf '%s' "$page" | jq -e '(.errors // []) | length > 0' >/dev/null 2>&1; then
			scm_fail "graphql returned .errors: $(printf '%s' "$page" | jq -c .errors)"
		fi
		# The node list must BE an array before it is merged. A structurally
		# valid but empty response — `{}` — passes the .errors check above,
		# and then `$a + null` in jq is the IDENTITY, not an error: the page
		# merges cleanly, `hasNextPage` reads as null so pagination stops, and
		# on page 1 the whole function returns []: nothing to answer, said of
		# a pull request that was never read.
		printf '%s' "$page" |
			jq -e '(.data.repository.pullRequest.reviewThreads.nodes | type) == "array"' >/dev/null 2>&1 ||
			scm_fail "reviewThreads page $page_n has no .data.repository.pullRequest.reviewThreads.nodes ARRAY — refusing to read that as zero threads"
		# hasNextPage must be a BOOLEAN, checked here and not merely compared
		# below. A page whose nodes ARE an array but whose pageInfo is missing
		# yields null, `[ null = true ]` is false, pagination stops, and an
		# INCOMPLETE thread set is returned as if it were the whole PR — the
		# same fail-open as the nodes case, one field over.
		printf '%s' "$page" |
			jq -e '(.data.repository.pullRequest.reviewThreads.pageInfo.hasNextPage | type) == "boolean"' >/dev/null 2>&1 ||
			scm_fail "reviewThreads page $page_n has no boolean pageInfo.hasNextPage — refusing to end pagination on an unreadable page"
		all=$(jq -c -n --argjson a "$all" --argjson p "$page" \
			'$a + $p.data.repository.pullRequest.reviewThreads.nodes') ||
			scm_fail "jq failed merging a reviewThreads page"
		has_next=$(printf '%s' "$page" | jq -r '.data.repository.pullRequest.reviewThreads.pageInfo.hasNextPage')
		[ "$has_next" = "true" ] || break
		cursor=$(printf '%s' "$page" | jq -r '.data.repository.pullRequest.reviewThreads.pageInfo.endCursor')
		if [ -z "$cursor" ] || [ "$cursor" = "null" ]; then
			scm_fail "hasNextPage=true but endCursor is empty — refusing a partial thread read"
		fi
	done
	printf '%s' "$all"
}

# The open threads that CodeRabbit began, worst first, each with its state:
#
#   unaddressed          only CodeRabbit has spoken, or it spoke last
#   replied-awaiting-CR  answered, and still open
#   stranded             open, but the code it was about has changed, which
#                        does not mean that the finding is fixed. It counts at
#                        the merge gate too. It is not part of `unaddressed`:
#                        once the fix is checked it needs closing, no answer.
#
# `answered` says for each of them whether somebody else spoke last.
#
# CodeRabbit's own threads only, by the same shared test as the merge gate: a
# person's thread is not a finding to answer with evidence.
_classify() {
	jq -c "$CR_DEFS_JQ"'
	  [ .[]
	    | select(.isResolved == false)
	    | select( '"$CR_THREAD_IS_CR_AUTHORED_JQ"' )
	    | . as $t
	    | ( '"$CR_THREAD_HUMAN_REPLY_COUNT_JQ"' ) as $human
	    | {
		id: $t.id,
		path: ($t.path // "?"),
		line: ($t.line // $t.originalLine // 0),
		outdated: $t.isOutdated,
		answered: ($human > 0),
		reply_state: (
		  if $t.isOutdated then "stranded"
		  elif $human > 0 then "replied-awaiting-CR"
		  else "unaddressed" end)
	      } + ($t.comments.nodes[0].body | cr_finding)
	  ]
	  | sort_by({critical: 0, major: 1, unknown: 2, minor: 3}[.severity] // 4)'
}

# What CodeRabbit wrote last in the threads somebody else closed.
_answers() {
	jq -c "$CR_DEFS_JQ"'
	  [ .[]
	    | select(.isResolved == true)
	    | select(.resolvedBy.login | cr_login | not)
	    | select( '"$CR_THREAD_IS_CR_AUTHORED_JQ"' )
	    | select((.comments.nodes | length) > 2)
	    | select( '"$CR_THREAD_HUMAN_REPLY_COUNT_JQ"' == 0 )
	    | {id, path: (.path // "?"), line: (.line // .originalLine // 0),
	       text: (.comments.nodes | last | .body | cr_lines | join(" ") | .[0:300])}
	  ]'
}

if [ "$MODE" != "reply" ]; then
	THREADS=$(_fetch_threads)
	RECORDS=$(printf '%s' "$THREADS" | _classify) || scm_fail "jq could not read the threads"
	ANSWERS=$(printf '%s' "$THREADS" | _answers) || scm_fail "jq could not read the closed threads"
	UNADDRESSED=$(printf '%s' "$RECORDS" | jq '[.[] | select(.reply_state == "unaddressed")] | length')
	REPLIED=$(printf '%s' "$RECORDS" | jq '[.[] | select(.reply_state == "replied-awaiting-CR")] | length')
	STRANDED=$(printf '%s' "$RECORDS" | jq '[.[] | select(.reply_state == "stranded")] | length')
	TOTAL=$(printf '%s' "$RECORDS" | jq 'length')

	case "$MODE" in
	count)
		printf '%s\n' "$UNADDRESSED"
		;;
	json)
		jq -n --argjson pr "$PR" --argjson u "$UNADDRESSED" --argjson r "$REPLIED" \
			--argjson s "$STRANDED" --argjson t "$TOTAL" --argjson recs "$RECORDS" --argjson answers "$ANSWERS" \
			'{pr: $pr, unresolved: $t, unaddressed: $u, replied_awaiting_cr: $r, stranded: $s, threads: $recs, answers: $answers}'
		;;
	list)
		if [ "$TOTAL" = "0" ]; then
			echo "✓ PR #$PR: no unresolved review threads"
			exit 0
		fi
		echo "PR #$PR — $TOTAL unresolved: $UNADDRESSED unaddressed, $REPLIED replied-awaiting-CR, $STRANDED stranded"
		printf '%s\n' "$RECORDS" | jq -r '.[] | "\n[\(.severity)] \(.path):\(.line)  \(.title)\n  \(.id)  \(.reply_state)"'
		echo ""
		echo "Answer one, which also closes it:"
		echo "  $0 $PR --thread <id> --class verified-fixed --path <p> --body '...'"
		echo "  $0 $PR --thread <id> --class false-positive --body '...'"
		echo "  $0 $PR --thread <id> --class rejected-by-design --body '...'"
		if [ "$STRANDED" -gt 0 ]; then
			echo "Stranded: the code changed since. Check that the finding is fixed. To close them"
			echo "all without an answer: $SCRIPT_DIR/resolve-stranded.sh $PR"
		fi
		;;
	esac
	exit 0
fi

# --- answer and close -----------------------------------------------------
THREADS=$(_fetch_threads)
STATE=$(printf '%s' "$THREADS" | _classify | jq -r --arg id "$THREAD_ID" '.[] | select(.id == $id) | .reply_state') ||
	scm_fail "jq could not read the threads"
[ -n "$STATE" ] || scm_fail "$THREAD_ID is not an open CodeRabbit thread on PR #$PR; list them with: $0 $PR"
if [ "$RESOLVE_ONLY" = "1" ] && [ "$STATE" = "unaddressed" ]; then
	echo "thread-reply: REFUSING to close a thread nobody has answered. Answer it with --class and --body." >&2
	exit 3
fi

if [ "$DRY_RUN" = "1" ]; then
	if [ "$RESOLVE_ONLY" = "1" ]; then
		echo "[dry-run] would close thread $THREAD_ID on PR #$PR"
	else
		echo "[dry-run] would reply to thread $THREAD_ID (class=$CLASS) on PR #$PR:"
		printf '%s\n' "$BODY" | sed 's/^/    /'
	fi
	exit 0
fi

URL=""
if [ "$RESOLVE_ONLY" = "0" ]; then
	if ! REPLY=$(gh api graphql -f "threadId=$THREAD_ID" -f "body=$BODY" -f query='
mutation($threadId: ID!, $body: String!) {
  addPullRequestReviewThreadReply(input: {pullRequestReviewThreadId: $threadId, body: $body}) {
    comment { id url }
  }
}' 2>"$TMPERR"); then
		scm_fail "addPullRequestReviewThreadReply failed: $(head -c 400 "$TMPERR" 2>/dev/null || echo "")"
	fi
	if printf '%s' "$REPLY" | jq -e '(.errors // []) | length > 0' >/dev/null 2>&1; then
		scm_fail "reply mutation returned .errors: $(printf '%s' "$REPLY" | jq -c .errors)"
	fi
	URL=$(printf '%s' "$REPLY" | jq -r '.data.addPullRequestReviewThreadReply.comment.url // "?"')
	echo "✓ replied to thread ($CLASS): $URL"
fi

CLOSED=false
if [ "$KEEP_OPEN" = "0" ]; then
	if gh api graphql -f "threadId=$THREAD_ID" -f query='
mutation($threadId: ID!) {
  resolveReviewThread(input: {threadId: $threadId}) { thread { isResolved } }
}' 2>"$TMPERR" | jq -e '.data.resolveReviewThread.thread.isResolved == true' >/dev/null 2>&1; then
		CLOSED=true
		echo "✓ closed thread $THREAD_ID"
	fi
fi

SHA=$(git rev-parse HEAD 2>/dev/null || echo unknown)
scm_log cr-thread-reply "$(jq -nc --arg pr "$PR" --arg sha "$SHA" --arg tid "$THREAD_ID" \
	--arg cls "$CLASS" --arg url "$URL" --argjson closed "$CLOSED" \
	'{pr: $pr, sha: $sha, thread_id: $tid, class: $cls, url: $url, closed: $closed}')"

if [ "$KEEP_OPEN" = "0" ] && [ "$CLOSED" = "false" ]; then
	echo "thread-reply: thread $THREAD_ID is still open: $(head -c 300 "$TMPERR" 2>/dev/null || echo "")" >&2
	if [ "$RESOLVE_ONLY" = "0" ]; then
		echo "  Its answer is posted, so do not post it again. Close it with:" >&2
		echo "  $0 $PR --thread $THREAD_ID --resolve" >&2
	fi
	exit 2
fi
