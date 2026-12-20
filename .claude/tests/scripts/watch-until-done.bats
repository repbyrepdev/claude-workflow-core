#!/usr/bin/env bats
# covers: scripts/cr/watch-until-done.sh
# shellcheck disable=SC2030,SC2031
#
# #2332: the CR-in-CI watcher must treat a path-filtered PR (CodeRabbit posts
# no check) as TERMINAL (exit 3) instead of polling to the timeout — but ONLY
# when CR is definitely NOT a required check AND every other check is terminal.
# It must keep waiting (never prematurely exit 3) when CR IS required, when a
# non-CR check is still pending, while the CR row is present, or when the
# CR-required state is indeterminate (fail CLOSED).
#
# #2700: it must also recognize CodeRabbit's paused and rate-limited states
# (see the second half of this file).

load ../assert

setup() {
	SCRIPT="${BATS_TEST_DIRNAME}/../../../scripts/cr/watch-until-done.sh"
	TEST_TMP=$(mktemp -d -t watchdone.XXXXXX) || {
		echo "FATAL: mktemp failed" >&2
		return 1
	}
	mkdir -p "$TEST_TMP/fakebin"
}

teardown() {
	cd /tmp || return
	if [ -n "${TEST_TMP:-}" ] && [ -d "$TEST_TMP" ] && [[ $TEST_TMP == */watchdone.* ]]; then
		rm -rf "$TEST_TMP"
	fi
}

# Fake `gh` serving canned responses for the calls the script makes. The script
# invokes gh with its built-in `--jq` flag (e.g. `gh api … --jq '.protected'`),
# so gh applies the filter itself and emits a SCALAR ("main", "true"/"false") —
# NOT raw JSON. This stub therefore prints those post-`--jq` scalars directly;
# returning JSON objects would NOT match real gh and would break the script's
# `[ "$protected" = false ]` / scalar comparisons. Scenario is passed per-run
# via env (no `export` — that trips SC2030/2031 in bats):
#   FAKE_CHECKS         `gh pr checks` output, tab-separated (name<TAB>bucket)
#   FAKE_CHECKS_RC      exit code for `gh pr checks` (default 0; gh overloads it:
#                       0=all pass, 8=>=1 pending, 1=>=1 failed/none/error) (#2352)
#   FAKE_CR_REQUIRED    yes|no — is CodeRabbit in the base branch's required set
#   FAKE_PROTECTED      true|false — is the base branch protected (default true)
#   FAKE_BRANCH_READ_FAIL  1 — make the branch-object read fail (gh error sim)
_make_fake_gh() {
	cat >"$TEST_TMP/fakebin/gh" <<'EOF'
#!/bin/bash
# Route on "$1 $2". For `gh api <path> ...` the path is $2; distinguish the
# branch-PROTECTION read (CR-required) from the branch-OBJECT read (.protected)
# by the path suffix.
case "$1 $2" in
"pr checks") printf '%s\n' "$FAKE_CHECKS"; exit "${FAKE_CHECKS_RC:-0}" ;;
"pr view") echo "main" ;;
"repo view") echo "owner/repo" ;;
"api "*)
	case "$2" in
	*/protection)
		if [ "${FAKE_CR_REQUIRED:-no}" = yes ]; then echo true; else echo false; fi
		;;
	*/issues/*/comments*)
		# #2700: the pause check reads the PR's comments while the CodeRabbit
		# row is absent. None here: these tests are about the checks alone.
		echo '[]'
		;;
	*)
		[ "${FAKE_BRANCH_READ_FAIL:-}" = 1 ] && exit 1
		echo "${FAKE_PROTECTED:-true}"
		;;
	esac
	;;
*)
	echo "fake-gh: unhandled: $*" >&2
	exit 1
	;;
esac
EOF
	chmod +x "$TEST_TMP/fakebin/gh"
}

# Timeout convention below: the exit-3 tests use --timeout 30 (well above the
# 3-consecutive-absent-poll threshold at --interval 1) so the watcher reaches
# exit 3 before timing out; the keep-waiting tests use --timeout 3 to hit the
# timeout fast (exit 2), proving they do NOT take the exit-3 path.
@test "path-filtered: CR absent + others terminal + not required → exit 3 (#2332)" {
	local checks=$'gitleaks\tpass\t2s\nlabel\tpass\t1s'
	_make_fake_gh
	run env FAKE_CHECKS="$checks" FAKE_CR_REQUIRED=no \
		PATH="$TEST_TMP/fakebin:$PATH" bash "$SCRIPT" 999 --interval 1 --timeout 30
	[ "$status" -eq 3 ]
	[[ $output == *"not applicable"* ]]
}

@test "unprotected base → CR not required → path-filtered exit 3 (plugin's own main) (#2332)" {
	# The plugin's main is unprotected: _cr_required_state must resolve 'no'
	# from the branch-object read alone (never reaching the protection read),
	# keeping the path-filtered PR exit-3 eligible.
	local checks=$'gitleaks\tpass\t2s\nlabel\tpass\t1s'
	_make_fake_gh
	run env FAKE_CHECKS="$checks" FAKE_PROTECTED=false \
		PATH="$TEST_TMP/fakebin:$PATH" bash "$SCRIPT" 999 --interval 1 --timeout 30
	[ "$status" -eq 3 ]
	[[ $output == *"not applicable"* ]]
}

@test "CR posts a passing check → exit 0" {
	local checks=$'CodeRabbit\tpass\t30s\ngitleaks\tpass\t2s'
	_make_fake_gh
	run env FAKE_CHECKS="$checks" FAKE_CR_REQUIRED=no \
		PATH="$TEST_TMP/fakebin:$PATH" bash "$SCRIPT" 999 --interval 1 --timeout 30
	[ "$status" -eq 0 ]
	[[ $output == *"CodeRabbit: pass"* ]]
}

@test "CR required + absent → keeps waiting (timeout exit 2), NOT premature exit 3 (#2332)" {
	# CR IS a required check, so even with CR absent + other checks terminal
	# the watcher must NOT exit 3 — it waits (and here times out → exit 2).
	local checks=$'gitleaks\tpass\t2s\nlabel\tpass\t1s'
	_make_fake_gh
	run env FAKE_CHECKS="$checks" FAKE_CR_REQUIRED=yes \
		PATH="$TEST_TMP/fakebin:$PATH" bash "$SCRIPT" 999 --interval 1 --timeout 3
	[ "$status" -eq 2 ]
	[[ $output == *"timeout reached"* ]]
}

@test "path-filtered but a NON-CR check still PENDING → keeps waiting (exit 2), not exit 3 (#2332)" {
	# CR absent + not required, BUT a non-CR check is still pending — the
	# watcher must NOT declare 'not applicable' (exit 3) while a real check is
	# mid-flight. It waits → times out → exit 2. This is the exact bug class
	# the _other_checks_terminal allowlist guards against.
	local checks=$'gitleaks\tpass\t2s\nlabel\tpending\t1s'
	_make_fake_gh
	run env FAKE_CHECKS="$checks" FAKE_CR_REQUIRED=no \
		PATH="$TEST_TMP/fakebin:$PATH" bash "$SCRIPT" 999 --interval 1 --timeout 3
	[ "$status" -eq 2 ]
	[[ $output == *"timeout reached"* ]]
}

@test "CR present-but-pending resets the absent counter → no premature exit 3 (#2332)" {
	# The CR row is present (pending), so ABSENT_WITH_OTHERS never reaches the
	# threshold — exit 3 can't fire even though CR is not required. Times out.
	local checks=$'CodeRabbit\tpending\t5s\ngitleaks\tpass\t2s'
	_make_fake_gh
	run env FAKE_CHECKS="$checks" FAKE_CR_REQUIRED=no \
		PATH="$TEST_TMP/fakebin:$PATH" bash "$SCRIPT" 999 --interval 1 --timeout 3
	[ "$status" -eq 2 ]
	[[ $output == *"timeout reached"* ]]
}

@test "indeterminate CR-required (gh branch read errors) → keeps waiting (exit 2), fail closed (#2332)" {
	# A transient gh/auth error resolving CR-required must NOT enable exit 3:
	# _cr_required_state returns 'unknown' → treated like 'yes' → keep waiting.
	local checks=$'gitleaks\tpass\t2s\nlabel\tpass\t1s'
	_make_fake_gh
	run env FAKE_CHECKS="$checks" FAKE_BRANCH_READ_FAIL=1 \
		PATH="$TEST_TMP/fakebin:$PATH" bash "$SCRIPT" 999 --interval 1 --timeout 3
	[ "$status" -eq 2 ]
	[[ $output == *"timeout reached"* ]]
}

@test "gh pr checks rc=8 (pending) tolerated — parses RAW, CR pass → exit 0 (#2352)" {
	# gh returns rc=8 when >=1 check is still pending (here a non-CR check) while
	# the CR row already passed. The old `if !` aborted on ANY non-zero rc; now
	# rc=8 falls through to the normal parse → CR pass → exit 0 (no scm_fail).
	local checks=$'CodeRabbit\tpass\t30s\nother\tpending\t1s'
	_make_fake_gh
	run env FAKE_CHECKS="$checks" FAKE_CHECKS_RC=8 FAKE_CR_REQUIRED=no \
		PATH="$TEST_TMP/fakebin:$PATH" bash "$SCRIPT" 999 --interval 1 --timeout 30
	[ "$status" -eq 0 ]
	[[ $output == *"CodeRabbit: pass"* ]] || return 1
	[[ $output != *"gh pr checks failed"* ]]
}

@test "gh pr checks rc=1 with a failed CR row → surfaces CR failure exit 1, not scm_fail (#2352)" {
	# rc=1 with a parseable table (CR row = fail) means gh RAN; the watcher must
	# surface the CR failure (exit 1), not the old generic invocation-error exit 2.
	local checks=$'CodeRabbit\tfail\t30s\ngitleaks\tpass\t2s'
	_make_fake_gh
	run env FAKE_CHECKS="$checks" FAKE_CHECKS_RC=1 FAKE_CR_REQUIRED=no \
		PATH="$TEST_TMP/fakebin:$PATH" bash "$SCRIPT" 999 --interval 1 --timeout 30
	[ "$status" -eq 1 ]
	[[ $output == *"CodeRabbit: fail"* ]] || return 1
	[[ $output != *"gh pr checks failed"* ]]
}

@test "gh pr checks rc=1 with EMPTY output → scm_fail exit 2, true invocation error (#2352)" {
	# rc=1 with no output at all is a genuine gh invocation error (auth/network)
	# — must still fail loud (exit 2), not silently poll through to the timeout.
	_make_fake_gh
	run env FAKE_CHECKS="" FAKE_CHECKS_RC=1 FAKE_CR_REQUIRED=no \
		PATH="$TEST_TMP/fakebin:$PATH" bash "$SCRIPT" 999 --interval 1 --timeout 30
	[ "$status" -eq 2 ]
	[[ $output == *"gh pr checks failed"* ]] || return 1
	[[ $output == *"no output"* ]]
}

@test "gh pr checks rc=1 with an ERROR message (no check rows) → scm_fail exit 2 (#2352)" {
	# A genuine invocation error (auth/network/unknown PR) prints a NON-empty
	# error line with no tab-separated check rows. The fragile empty-RAW proxy
	# would have let this fall through to the pending branch (silent failure,
	# polling to timeout — the phase0.5 prefilter caught it); the NF>=2 check-row
	# test fails loud instead, surfacing the real error.
	_make_fake_gh
	run env FAKE_CHECKS="error: could not resolve to a PullRequest with the number 999" \
		FAKE_CHECKS_RC=1 FAKE_CR_REQUIRED=no \
		PATH="$TEST_TMP/fakebin:$PATH" bash "$SCRIPT" 999 --interval 1 --timeout 30
	[ "$status" -eq 2 ]
	[[ $output == *"no parseable check rows"* ]]
}

@test "gh pr checks rc=1 with a failed NON-CR sibling → warns once, watch continues (#2352)" {
	# rc=1 from a failed non-CodeRabbit check (CR absent), CR required so no
	# exit-3: the watch must SURFACE the sibling failure (scm_warn) — not let the
	# eventual CR-timeout be the only signal — then keep polling (→ timeout exit 2).
	local checks=$'gitleaks\tfail\t2s\nlabel\tpass\t1s'
	_make_fake_gh
	run env FAKE_CHECKS="$checks" FAKE_CHECKS_RC=1 FAKE_CR_REQUIRED=yes \
		PATH="$TEST_TMP/fakebin:$PATH" bash "$SCRIPT" 999 --interval 1 --timeout 3
	[ "$status" -eq 2 ]
	[[ $output == *"timeout reached"* ]] || return 1
	# CR #2371: assert the warn fires EXACTLY once (the SIBLING_FAIL_WARNED
	# one-shot). Presence-only passed even when the warn was UNREACHABLE — the
	# count is the real contract. Kept LAST so bats enforces it.
	local warn_count
	warn_count=$(grep -c "non-CodeRabbit check has FAILED" <<<"$output" || true)
	[ "$warn_count" -eq 1 ]
}

@test "gh pr checks rc=2 (unexpected) → scm_fail exit 2 with rc in message (#2352)" {
	# Any rc outside {0,8,1} is a genuine invocation error → fail loud, surfacing
	# the actual rc. Guards the `*)` arm (distinct message from the rc=1 arm).
	_make_fake_gh
	run env FAKE_CHECKS="boom" FAKE_CHECKS_RC=2 FAKE_CR_REQUIRED=no \
		PATH="$TEST_TMP/fakebin:$PATH" bash "$SCRIPT" 999 --interval 1 --timeout 30
	[ "$status" -eq 2 ]
	[[ $output == *"(rc=2)"* ]]
}

@test "gh pr checks rc=8 with CR still pending → keeps polling to timeout, not abort (#2352)" {
	# rc=8 (pending) with the CR row itself pending must POLL — the keep-polling
	# half of the rc=8 contract the rc=8+CR-pass test does NOT exercise (that one
	# exits 0 on the first poll). Times out → exit 2, NOT scm_fail.
	local checks=$'CodeRabbit\tpending\t5s\nother\tpending\t1s'
	_make_fake_gh
	run env FAKE_CHECKS="$checks" FAKE_CHECKS_RC=8 FAKE_CR_REQUIRED=yes \
		PATH="$TEST_TMP/fakebin:$PATH" bash "$SCRIPT" 999 --interval 1 --timeout 3
	[ "$status" -eq 2 ]
	[[ $output == *"timeout reached"* ]] || return 1
	[[ $output != *"gh pr checks failed"* ]]
}

# ---- #2700: paused and rate-limited reviews ---------------------------------
#
# Both states are read from the PR, not from `gh pr checks`, so this fake
# serves REST-shaped JSON (comments as GitHub returns them, a check-runs
# payload, the PR head) and applies --jq itself, as gh does: the watcher's own
# filters are what runs. Every call goes to $FAKE_GH_LOG, and each comment the
# watcher posts goes to $FAKE_POSTS. The watcher runs inside a scratch repo, so
# its logs (cr-watch.jsonl, cr-resume-fired.jsonl) land there.
#
# The bodies below are excerpts of CodeRabbit's real ones (PR #2686's pause
# notice, PR #2691's rate-limit notice), login `coderabbitai[bot]` as REST
# reports it. The pause notice quotes `@coderabbitai resume` and
# `@coderabbitai review` itself, which the watcher must not read as a human
# resume or a queued review.
PAUSE_BODY='<!-- This is an auto-generated comment: summarize by coderabbit.ai -->
<!-- This is an auto-generated comment: review paused by coderabbit.ai -->

> [!NOTE]
> ## Reviews paused
>
> It looks like this branch is under active development. To avoid overwhelming you with review comments due to an influx of new commits, CodeRabbit has automatically paused this review.
>
> Use the following commands to manage reviews:
> - `@coderabbitai resume` to resume automatic reviews.
> - `@coderabbitai review` to trigger a single review.'
LIMIT_BODY='<!-- This is an auto-generated comment: summarize by coderabbit.ai -->
<!-- This is an auto-generated comment: rate limited by coderabbit.ai -->

> [!WARNING]
> ## Review limit reached
>
> Enable **usage-based reviews** in Billing to review now. Otherwise, wait until the next included review is available.
>
> **Next included review available in 10 minutes.**'

_make_fake_gh_cr() {
	cat >"$TEST_TMP/fakebin/gh" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >>"$FAKE_GH_LOG"
jqf="" prev=""
for a in "$@"; do
	[ "$prev" = --jq ] && jqf=$a
	prev=$a
done
_serve() { # $1 = JSON; --jq applied the way gh applies it
	if [ -n "$jqf" ]; then printf '%s' "$1" | jq -r "$jqf"; else printf '%s\n' "$1"; fi
}
case "$1 $2" in
"pr checks")
	printf '%s\n' "$FAKE_CHECKS"
	exit "${FAKE_CHECKS_RC:-0}"
	;;
"pr view") _serve "{\"baseRefName\":\"main\",\"headRefOid\":\"$FAKE_HEAD\",\"headRefName\":\"fix/v0.0.1/1-x\"}" ;;
"repo view") _serve '{"nameWithOwner":"owner/repo"}' ;;
"pr comment")
	body="" prev=""
	for a in "$@"; do
		[ "$prev" = --body ] && body=$a
		prev=$a
	done
	case "$body" in *review*) [ "${FAIL_REVIEW_POST:-0}" = 1 ] && exit 1 ;; esac
	printf '%s\n' "$body" >>"$FAKE_POSTS"
	;;
"api "*)
	case "$2" in
	*/branches/*/protection) _serve '{"required_status_checks":{"contexts":[],"checks":[]}}' ;;
	*/branches/*) _serve "{\"protected\":${FAKE_PROTECTED:-false}}" ;;
	*/issues/*/comments*)
		# The Nth comments read (this call is already in the log): reads after
		# FAKE_COMMENTS_FAIL_AFTER fail, and reads after the first serve
		# FAKE_COMMENTS_LATE when it is set.
		n=$(grep -c 'issues/.*/comments' "$FAKE_GH_LOG")
		[ "${FAKE_COMMENTS_FAIL_AFTER:-0}" -gt 0 ] && [ "$n" -gt "$FAKE_COMMENTS_FAIL_AFTER" ] && exit 1
		if [ -n "${FAKE_COMMENTS_LATE:-}" ] && [ "$n" -gt 1 ]; then cat "$FAKE_COMMENTS_LATE"; else cat "$FAKE_COMMENTS"; fi
		;;
	*/check-runs*)
		[ "${FAKE_RUNS_FAIL:-0}" = 1 ] && exit 1
		# Reads after the first serve FAKE_RUNS_LATE when it is set.
		n=$(grep -c 'check-runs' "$FAKE_GH_LOG")
		if [ -n "${FAKE_RUNS_LATE:-}" ] && [ "$n" -gt 1 ]; then _serve "$(cat "$FAKE_RUNS_LATE")"; else _serve "$(cat "$FAKE_RUNS")"; fi
		;;
	*/commits/*) _serve "{\"commit\":{\"committer\":{\"date\":\"$FAKE_HEAD_DATE\"}}}" ;;
	*)
		echo "fake-gh: unhandled api: $*" >&2
		exit 1
		;;
	esac
	;;
*)
	echo "fake-gh: unhandled: $*" >&2
	exit 1
	;;
esac
EOF
	chmod +x "$TEST_TMP/fakebin/gh"
}

# Fresh fixtures: no comments, no check runs, the CodeRabbit row ABSENT while
# the other checks have finished, CodeRabbit not required (the plugin's own
# main: the case where the old watch exited 3 on a paused PR).
_cr_fixture() {
	mkdir -p "$TEST_TMP/repo" && git -C "$TEST_TMP/repo" init -q || return 1
	FAKE_GH_LOG="$TEST_TMP/gh.log"
	FAKE_POSTS="$TEST_TMP/posts.log"
	FAKE_COMMENTS="$TEST_TMP/comments.json"
	FAKE_RUNS="$TEST_TMP/runs.json"
	AUDIT="$TEST_TMP/repo/.claude/logs/cr-resume-fired.jsonl"
	: >"$FAKE_GH_LOG"
	: >"$FAKE_POSTS"
	printf '[]\n' >"$FAKE_COMMENTS"
	printf '{"check_runs":[]}\n' >"$FAKE_RUNS"
	FAKE_HEAD=4347de63919dea77aaf4caf0dfacb4c3ddf7944f
	FAKE_HEAD_DATE=""
	FAKE_CHECKS=$'gitleaks\tpass\t7s\thttps://example.invalid/1\t\npr-lint\tpass\t5s\thttps://example.invalid/2\t'
	_make_fake_gh_cr
}

_watch() { # $1 = --timeout seconds
	run env FAKE_GH_LOG="$FAKE_GH_LOG" FAKE_POSTS="$FAKE_POSTS" FAKE_COMMENTS="$FAKE_COMMENTS" \
		FAKE_RUNS="$FAKE_RUNS" FAKE_HEAD="$FAKE_HEAD" FAKE_HEAD_DATE="$FAKE_HEAD_DATE" \
		FAKE_CHECKS="$FAKE_CHECKS" FAIL_REVIEW_POST="${FAIL_REVIEW_POST:-0}" \
		FAKE_RUNS_FAIL="${FAKE_RUNS_FAIL:-0}" FAKE_COMMENTS_LATE="${FAKE_COMMENTS_LATE:-}" \
		FAKE_COMMENTS_FAIL_AFTER="${FAKE_COMMENTS_FAIL_AFTER:-0}" FAKE_RUNS_LATE="${FAKE_RUNS_LATE:-}" \
		PATH="$TEST_TMP/fakebin:$PATH" \
		bash -c 'cd "$1" && shift && exec bash "$@"' _ "$TEST_TMP/repo" "$SCRIPT" 999 --interval 1 --timeout "$1"
}

_iso() { jq -nr --argjson d "$1" 'now + $d | floor | todateiso8601'; } # $1 = seconds from now

# One REST-shaped comment: $1 login, $2 created_at, $3 updated_at, $4 body.
_comment() {
	jq -nc --arg u "$1" --arg c "$2" --arg m "$3" --arg b "$4" \
		'{user: {login: $u}, created_at: $c, updated_at: $m, body: $b}'
}

_page() { jq -cs '.'; } # comment objects on stdin → one page (a JSON array)

_posts() { cat "$FAKE_POSTS"; }

# The watch ran to its timeout (exit 2), as it must while a paused PR waits.
_timed_out() {
	[ "$status" -eq 2 ] || {
		echo "status $status, want the timeout: $output"
		return 1
	}
	assert_output_contains "timeout reached"
}

@test "paused: a commit since the pause, nothing queued → resume AND review, once; no exit 3 (#2700, #2571)" {
	_cr_fixture || return 1
	_comment 'coderabbitai[bot]' "$(_iso -86400)" "$(_iso -600)" "$PAUSE_BODY" | _page >"$FAKE_COMMENTS"
	FAKE_HEAD_DATE=$(_iso -60)
	_watch 4
	# CodeRabbit is not required here and every other check has finished, so
	# the old watch exited 3 "path-filtered" on poll 3. A pause notice shows
	# CodeRabbit reviews this PR: it must wait instead (here, to the timeout).
	[ "$status" -eq 2 ] || {
		echo "status $status, want the timeout: $output"
		return 1
	}
	assert_output_lacks "not applicable" || return 1
	assert_output_contains "posted @coderabbitai resume and @coderabbitai review" || return 1
	# Two separate comments, in order, and only once across the four polls.
	[ "$(_posts)" = $'@coderabbitai resume\n@coderabbitai review' ] || {
		echo "posts: $(_posts)"
		return 1
	}
	grep -q '"review_posted":true' "$AUDIT" || return 1
	grep -q '"source":"watch-until-done"' "$AUDIT"
}

@test "paused after the first check: exit 3 reads again and waits (#2702)" {
	# The pause check runs on absent polls 1, 4, 7 and exit 3 is due on poll
	# 3, so a notice that appears after poll 1 must still be seen before it.
	_cr_fixture || return 1
	FAKE_COMMENTS_LATE="$TEST_TMP/comments-late.json"
	_comment 'coderabbitai[bot]' "$(_iso -86400)" "$(_iso -120)" "$PAUSE_BODY" | _page >"$FAKE_COMMENTS_LATE"
	FAKE_HEAD_DATE=$(_iso -600)
	_watch 5
	[ "$status" -eq 2 ] || {
		echo "status $status, want the timeout: $output"
		return 1
	}
	assert_output_lacks "not applicable" || return 1
	[ "$(_posts)" = '@coderabbitai resume' ] || {
		echo "posts: $(_posts)"
		return 1
	}
}

@test "a pause check that cannot read the comments never allows exit 3 (#2702)" {
	_cr_fixture || return 1
	FAKE_COMMENTS_FAIL_AFTER=1
	_watch 5
	[ "$status" -eq 2 ] || {
		echo "status $status, want the timeout: $output"
		return 1
	}
	assert_output_lacks "not applicable" || return 1
	assert_output_contains "its comments could not be read"
}

@test "paused: head committed before the pause → resume only, the banned review stays unposted (#2571)" {
	_cr_fixture || return 1
	# The GraphQL spelling of the bot's login is accepted too.
	_comment 'coderabbitai' "$(_iso -86400)" "$(_iso -600)" "$PAUSE_BODY" | _page >"$FAKE_COMMENTS"
	FAKE_HEAD_DATE=$(_iso -3600)
	_watch 2
	_timed_out || return 1
	assert_output_contains "posted @coderabbitai resume only" || return 1
	[ "$(_posts)" = "@coderabbitai resume" ] || {
		echo "posts: $(_posts)"
		return 1
	}
	grep -q '"review_posted":false' "$AUDIT"
}

@test "paused: the pause is dated by the summary's updated_at, not its created_at (#2700)" {
	# CodeRabbit edits the notice INTO the summary it wrote when the PR
	# opened. Dated by created_at, a head commit from before the pause would
	# look newer than it and earn a review request.
	_cr_fixture || return 1
	_comment 'coderabbitai[bot]' "$(_iso -86400)" "$(_iso -600)" "$PAUSE_BODY" | _page >"$FAKE_COMMENTS"
	FAKE_HEAD_DATE=$(_iso -7200)
	_watch 2
	_timed_out || return 1
	[ "$(_posts)" = "@coderabbitai resume" ] || {
		echo "posts: $(_posts)"
		return 1
	}
	grep -q '"review_posted":false' "$AUDIT"
}

@test "paused: CodeRabbit busy since the pause → resume only (#2571)" {
	_cr_fixture || return 1
	{
		_comment 'coderabbitai[bot]' "$(_iso -86400)" "$(_iso -600)" "$PAUSE_BODY"
		_comment 'coderabbitai[bot]' "$(_iso -300)" "$(_iso -300)" "Currently processing new changes in this PR."
	} | _page >"$FAKE_COMMENTS"
	FAKE_HEAD_DATE=$(_iso -60)
	_watch 2
	_timed_out || return 1
	[ "$(_posts)" = "@coderabbitai resume" ] || {
		echo "posts: $(_posts)"
		return 1
	}
	grep -q '"review_posted":false' "$AUDIT"
}

@test "paused: a review someone already requested since the pause → resume only (#2700)" {
	_cr_fixture || return 1
	{
		_comment 'coderabbitai[bot]' "$(_iso -86400)" "$(_iso -600)" "$PAUSE_BODY"
		_comment 'someone' "$(_iso -120)" "$(_iso -120)" "@coderabbitai review"
	} | _page >"$FAKE_COMMENTS"
	FAKE_HEAD_DATE=$(_iso -60)
	_watch 2
	_timed_out || return 1
	[ "$(_posts)" = "@coderabbitai resume" ] || {
		echo "posts: $(_posts)"
		return 1
	}
}

@test "paused but already resumed by someone → posts nothing, waits for the review" {
	_cr_fixture || return 1
	{
		_comment 'coderabbitai[bot]' "$(_iso -86400)" "$(_iso -600)" "$PAUSE_BODY"
		_comment 'someone' "$(_iso -300)" "$(_iso -300)" "@coderabbitai resume"
	} | _page >"$FAKE_COMMENTS"
	FAKE_HEAD_DATE=$(_iso -60)
	_watch 2
	_timed_out || return 1
	assert_output_contains "resumed at" || return 1
	[ ! -s "$FAKE_POSTS" ] || {
		echo "posted: $(_posts)"
		return 1
	}
	[ ! -e "$AUDIT" ]
}

@test "paused: comments over two pages are read as one list (#2700)" {
	# gh --paginate prints one array per page. Filtered page by page, the
	# resume on page 2 would never be weighed against the pause on page 1.
	_cr_fixture || return 1
	{
		_comment 'coderabbitai[bot]' "$(_iso -86400)" "$(_iso -600)" "$PAUSE_BODY" | _page
		_comment 'someone' "$(_iso -300)" "$(_iso -300)" "@coderabbitai resume" | _page
	} >"$FAKE_COMMENTS"
	FAKE_HEAD_DATE=$(_iso -60)
	_watch 2
	_timed_out || return 1
	[ ! -s "$FAKE_POSTS" ] || {
		echo "posted: $(_posts)"
		return 1
	}
}

@test "paused: head committed exactly at the pause → the review is posted (at-or-after boundary)" {
	_cr_fixture || return 1
	local at
	at=$(_iso -600)
	_comment 'coderabbitai[bot]' "$(_iso -86400)" "$at" "$PAUSE_BODY" | _page >"$FAKE_COMMENTS"
	FAKE_HEAD_DATE=$at
	_watch 2
	_timed_out || return 1
	[ "$(_posts)" = $'@coderabbitai resume\n@coderabbitai review' ] || {
		echo "posts: $(_posts)"
		return 1
	}
}

@test "paused: an unparseable pause time fails toward NOT posting the review (#2571)" {
	_cr_fixture || return 1
	_comment 'coderabbitai[bot]' "$(_iso -86400)" "garbage-not-a-date" "$PAUSE_BODY" | _page >"$FAKE_COMMENTS"
	FAKE_HEAD_DATE=$(_iso -60)
	_watch 2
	_timed_out || return 1
	assert_output_contains "does not parse" || return 1
	[ "$(_posts)" = "@coderabbitai resume" ] || {
		echo "posts: $(_posts)"
		return 1
	}
}

@test "paused: the review post fails after the resume succeeded → recorded, warned (#2571)" {
	_cr_fixture || return 1
	_comment 'coderabbitai[bot]' "$(_iso -86400)" "$(_iso -600)" "$PAUSE_BODY" | _page >"$FAKE_COMMENTS"
	FAKE_HEAD_DATE=$(_iso -60)
	FAIL_REVIEW_POST=1
	_watch 2
	_timed_out || return 1
	assert_output_contains "posting to it failed" || return 1
	[ "$(_posts)" = "@coderabbitai resume" ] || return 1
	grep -q '"status":"errored-review-post-failed"' "$AUDIT" || return 1
	grep -q '"review_posted":false' "$AUDIT"
}

@test "a new run on the same head is read again: a rate limit after a skip exits 4 (#2702)" {
	# The run used to be read once per head, so a review asked for again on the
	# same head kept the first run's "Review skipped" and polled on past a
	# rate limit whose row says nothing.
	_cr_fixture || return 1
	FAKE_CHECKS=$'CodeRabbit\tskipping\t0\thttps://coderabbit.ai?utm_source=cr_app&utm_medium=github\t\ngitleaks\tpass\t7s\thttps://example.invalid/1\t'
	jq -n '{check_runs: [{name: "CodeRabbit", app: {slug: "coderabbitai"}, status: "completed",
		conclusion: "neutral", started_at: "2026-12-18T18:00:00Z",
		output: {title: "Review skipped", summary: "Result: Skipped"}}]}' >"$FAKE_RUNS"
	FAKE_RUNS_LATE="$TEST_TMP/runs-late.json"
	jq '.check_runs += [{name: "CodeRabbit", app: {slug: "coderabbitai"}, status: "completed",
		conclusion: "neutral", started_at: "2026-12-18T19:00:00Z",
		output: {title: "Review rate limited", summary: "Result: Rate limited - Review rate limited"}}]' \
		"$FAKE_RUNS" >"$FAKE_RUNS_LATE"
	_watch 6
	[ "$status" -eq 4 ] || {
		echo "status $status, want the rate-limit exit: $output"
		return 1
	}
	assert_output_contains "Review skipped" || return 1
	assert_output_contains "Review rate limited"
}

@test "rate limited: exit 4 on the first poll, with the wait CodeRabbit states (#2700)" {
	_cr_fixture || return 1
	FAKE_CHECKS=$'CodeRabbit\tskipping\t0\thttps://coderabbit.ai?utm_source=cr_app&utm_medium=github\t\ngitleaks\tpass\t7s\thttps://example.invalid/1\t'
	jq -n '{check_runs: [
		{name: "gitleaks", app: {slug: "github-actions"}, status: "completed", conclusion: "success",
		 started_at: "2026-12-18T18:56:00Z", output: {title: null, summary: ""}},
		{name: "CodeRabbit", app: {slug: "coderabbitai"}, status: "completed", conclusion: "neutral",
		 started_at: "2026-12-18T18:56:00Z",
		 output: {title: "Review rate limited", summary: "Result: Rate limited - Review rate limited\nRun ID: `6cf1`"}}]}' >"$FAKE_RUNS"
	local wrote
	wrote=$(_iso -60)
	_comment 'coderabbitai[bot]' "$(_iso -86400)" "$wrote" "$LIMIT_BODY" | _page >"$FAKE_COMMENTS"
	_watch 60
	[ "$status" -eq 4 ] || {
		echo "status $status: $output"
		return 1
	}
	assert_output_contains "rate limited — it did not review head 4347de6 (Review rate limited — Result: Rate limited - Review rate limited)" || return 1
	assert_output_contains "Next included review: $(jq -nr --arg t "$wrote" '$t | fromdateiso8601 + 600 | todateiso8601') (in about 9 min)" || return 1
	assert_output_contains "push the next commit" || return 1
	# Exited on the first poll, not at the 60 s timeout.
	[ "$(grep -c '^pr checks' "$FAKE_GH_LOG")" -eq 1 ] || {
		echo "polled $(grep -c '^pr checks' "$FAKE_GH_LOG") times"
		return 1
	}
	grep -q '"outcome":"rate-limited"' "$TEST_TMP/repo/.claude/logs/cr-watch.jsonl"
}

@test "rate limited with no wait stated (the PR #2696 shape) → exit 4, says so (#2700)" {
	_cr_fixture || return 1
	FAKE_CHECKS=$'CodeRabbit\tskipping\t0\thttps://coderabbit.ai\t'
	jq -n '{check_runs: [{name: "CodeRabbit", app: {slug: "coderabbitai"}, conclusion: "neutral",
		started_at: "2026-12-18T18:56:00Z", output: {title: "Review rate limited", summary: ""}}]}' >"$FAKE_RUNS"
	_watch 30
	[ "$status" -eq 4 ] || {
		echo "status $status: $output"
		return 1
	}
	assert_output_contains "CodeRabbit did not say when its next included review is available"
}

@test "rate limited: the older 'Please wait **N minutes and M seconds**' notice is read (#2700)" {
	_cr_fixture || return 1
	FAKE_CHECKS=$'CodeRabbit\tskipping\t0\thttps://coderabbit.ai\t'
	jq -n '{check_runs: [{name: "CodeRabbit", app: {slug: "coderabbitai"}, conclusion: "neutral",
		started_at: "2026-12-18T18:56:00Z", output: {title: "Review rate limited", summary: ""}}]}' >"$FAKE_RUNS"
	local wrote
	wrote=$(_iso -30)
	_comment 'coderabbitai[bot]' "$wrote" "$wrote" '<!-- This is an auto-generated comment: rate limited by coderabbit.ai -->
> ## Rate limit exceeded
> Please wait **11 minutes and 47 seconds** before requesting another review.' | _page >"$FAKE_COMMENTS"
	_watch 30
	[ "$status" -eq 4 ] || return 1
	assert_output_contains "Next included review: $(jq -nr --arg t "$wrote" '$t | fromdateiso8601 + 707 | todateiso8601')"
}

@test "rate limited as a commit status (description column) → exit 4 without the check-run read (#2700)" {
	_cr_fixture || return 1
	FAKE_CHECKS=$'CodeRabbit\tskipping\t0\thttps://coderabbit.ai\tReview rate limited'
	FAKE_RUNS_FAIL=1
	_watch 30
	[ "$status" -eq 4 ] || {
		echo "status $status: $output"
		return 1
	}
	assert_output_contains "(Review rate limited)"
}

@test "a skipped CodeRabbit check that is not a rate limit keeps polling and names the reason" {
	_cr_fixture || return 1
	FAKE_CHECKS=$'CodeRabbit\tskipping\t0\thttps://coderabbit.ai\t'
	jq -n '{check_runs: [{name: "CodeRabbit", app: {slug: "coderabbitai"}, conclusion: "skipped",
		started_at: "2026-12-18T18:56:00Z", output: {title: "Review skipped", summary: "Draft pull request"}}]}' >"$FAKE_RUNS"
	_watch 3
	[ "$status" -eq 2 ] || {
		echo "status $status: $output"
		return 1
	}
	assert_output_contains "skipping (Review skipped — Draft pull request) (not a rate limit — polling)" || return 1
	# The run is read on every skipped poll, once each (#2702): a review asked
	# for again on the same head is a new run, which a per-head cache would miss.
	[ "$(grep -c 'check-runs' "$FAKE_GH_LOG")" -eq "$(grep -c '^pr checks' "$FAKE_GH_LOG")" ]
}

@test "a skipped check whose run cannot be read keeps polling and warns once (#2700)" {
	_cr_fixture || return 1
	FAKE_CHECKS=$'CodeRabbit\tskipping\t0\thttps://coderabbit.ai\t'
	FAKE_RUNS_FAIL=1
	_watch 3
	[ "$status" -eq 2 ] || {
		echo "status $status: $output"
		return 1
	}
	[ "$(grep -c "a rate limit there cannot be confirmed" <<<"$output")" -eq 1 ]
}
