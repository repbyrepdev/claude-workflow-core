#!/bin/bash
set -euo pipefail
# v0.34.160 (#2567): approving-review merge gate.
#
# Refuses the merge unless a policy-listed bot (CodeRabbit / Copilot) has
# an APPROVED review record ON the final HEAD. CodeRabbit's record
# behavior is inconsistent (evidence in .github/approval-policy.yml): it
# sometimes converges — zero unresolved threads, final HEAD reviewed
# clean — without ever posting the APPROVED record, or leaves a stale
# CHANGES_REQUESTED standing. When convergence is VERIFIED, this gate
# posts the policy nudge (`@coderabbitai approve`) and waits for the
# real record; the weirdness becomes a nudge, not a bypass. When
# convergence is NOT verified, it refuses WITHOUT nudging — commanding
# an approval onto an unreviewed or findings-bearing head would launder
# the exact state the gate exists to block.
#
# The policy is read from the repo's DEFAULT BRANCH via the GitHub
# contents API — NOT the working tree, and deliberately not a PR's
# base ref (a release-branch PR still answers to the default branch's
# policy). A PR branch must not be able to neuter its own merge gate by
# editing the policy file on that branch (Phase 1 security finding,
# 2026-08-24).
#
# Usage: _approval-gate.sh --pr <num> --head <sha40> --owner-name <owner/name>
#
# Exit codes:
#   0 — gate satisfied (APPROVED record at head, possibly after nudge),
#       or gate disabled by policy (no policy on the default branch /
#       require:false), or audited APPROVAL_GATE_SKIP.
#   2 — refused: no record and not verifiably converged; CodeRabbit says why
#       it withholds its approval; nudge timed out; policy/tooling/query
#       unusable (fail-closed).
#
# Test seams (bats only — production callers set none of these):
# APPROVAL_GATE_POLICY (local policy file, bypasses the default-branch
# read), APPROVAL_GATE_FINDINGS_BIN (convergence checker), and
# APPROVAL_GATE_POLL_SECONDS (nudge poll interval, default 10).

# Everything this gate resolves locally (findings helper, pipeline-skip
# lib) anchors to SCRIPT_DIR — never a cwd-derived repo root, which
# would resolve a DIFFERENT repo's files when invoked from an unrelated
# cwd. The POLICY comes from the default branch via the API (see header).
SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname "$0")" && pwd)

usage() {
	echo "Usage: $0 --pr <num> --head <40-hex sha> --owner-name <owner/name>" >&2
	exit 2
}

PR=""
HEAD_SHA=""
OWNER_NAME=""
while [ $# -gt 0 ]; do
	case "$1" in
	--pr)
		[ $# -ge 2 ] || usage
		PR="$2"
		shift 2
		;;
	--head)
		[ $# -ge 2 ] || usage
		HEAD_SHA="$2"
		shift 2
		;;
	--owner-name)
		[ $# -ge 2 ] || usage
		OWNER_NAME="$2"
		shift 2
		;;
	*)
		echo "approval-gate: unknown arg: $1" >&2
		usage
		;;
	esac
done
# HEAD_SHA must be a full 40-hex sha: it is compared against commit_id
# and grepped as a witness needle — a short/degenerate value ("null"
# from a failed jq upstream) would false-match inside prose. The refusal
# echoes the received values so a caller's data bug (jq null, empty
# slug) is diagnosable and not misread as a policy refusal.
if [ -z "$PR" ] || ! [[ $PR =~ ^[0-9]+$ ]] || ! [[ $HEAD_SHA =~ ^[0-9a-f]{40}$ ]] || [ -z "$OWNER_NAME" ] || [[ $OWNER_NAME != */* ]]; then
	echo "approval-gate: bad args — got --pr '$PR' --head '$HEAD_SHA' --owner-name '$OWNER_NAME'" >&2
	usage
fi

# Scratch dir for query payloads/stderr (payloads and diagnostics are
# kept SEPARATE — merging stderr into a payload corrupts the parse).
AG_TMP=$(mktemp -d "${TMPDIR:-/tmp}/approval-gate.XXXXXX") || {
	echo "approval-gate: ERROR — mktemp failed; refusing (fail-closed)" >&2
	exit 2
}
trap 'rm -rf "$AG_TMP"' EXIT

# ---- Policy acquisition (default branch, not working tree) -----------
POLICY="${APPROVAL_GATE_POLICY:-}"
if [ -z "$POLICY" ]; then
	if ! default_branch=$(gh api "repos/$OWNER_NAME" --jq '.default_branch' 2>"$AG_TMP/err"); then
		echo "approval-gate: ERROR — cannot resolve default branch for $OWNER_NAME: $(cat "$AG_TMP/err")" >&2
		echo "  Refusing (fail-closed) — the policy must be read from the default branch." >&2
		exit 2
	fi
	if content=$(gh api "repos/$OWNER_NAME/contents/.github/approval-policy.yml?ref=$default_branch" --jq '.content' 2>"$AG_TMP/err"); then
		if ! printf '%s' "$content" | base64 --decode >"$AG_TMP/policy.yml" 2>"$AG_TMP/err"; then
			echo "approval-gate: ERROR — policy content on $default_branch is not decodable ($(cat "$AG_TMP/err")); refusing (fail-closed)" >&2
			exit 2
		fi
		POLICY="$AG_TMP/policy.yml"
	elif grep -qF "Not Found (HTTP 404)" "$AG_TMP/err"; then
		# gh's CANONICAL missing-resource string, matched exactly: this is
		# the gate's only fail-open branch, and a loose "not found" prose
		# match was proxy-spoofable (r2 critical — an intermediary's "404
		# page not found" body would silently disable the gate). The
		# ref-miss shape ("No commit found for the ref …") stays fail-
		# closed, as does every other error text.
		echo "approval-gate: ⚠ no .github/approval-policy.yml on $OWNER_NAME@$default_branch — approving-review gate DISABLED (adopt via #2567)" >&2
		exit 0
	else
		echo "approval-gate: ERROR — policy fetch from $default_branch failed: $(cat "$AG_TMP/err")" >&2
		echo "  Refusing (fail-closed) — cannot distinguish 'not adopted' from an outage." >&2
		exit 2
	fi
elif [ ! -f "$POLICY" ]; then
	# A seam pointing nowhere is a CONFIG ERROR, not the not-adopted
	# shape: only the default-branch 404 arm above may fail open, because
	# no caller can forge it. Failing open here would let any caller
	# disable the gate with one env var and no audit row — unlike
	# APPROVAL_GATE_SKIP, which spends only after the audit write.
	echo "approval-gate: ERROR — APPROVAL_GATE_POLICY points at '$POLICY', which does not exist; refusing (fail-closed). Unset it to read the default-branch policy, or use the audited APPROVAL_GATE_SKIP=1." >&2
	exit 2
fi

# ---- Policy parse (single-pass awk per key: first match wins, no
# SIGPIPE, duplicates ignored deliberately; contract in the policy
# header). CRLF policies are accepted (trailing \r stripped — a consumer
# repo with core.autocrlf would otherwise fail-close on an invisible
# character). Fail CLOSED on an unparseable adopted policy. ------------
_policy_scalar() {
	awk -v k="$1" 'index($0, k ":") == 1 { sub("^" k ":[ \t]*", ""); sub(/[ \t\r]+$/, ""); print; exit }' "$POLICY"
}

require=$(_policy_scalar require_approving_review)
case "$require" in
false)
	echo "approval-gate: policy sets require_approving_review: false — gate disabled"
	exit 0
	;;
true) ;;
*)
	echo "approval-gate: ERROR — require_approving_review is '$require' (want true|false) in the default-branch policy; refusing (fail-closed)" >&2
	exit 2
	;;
esac

# approvers block: `  - login` lines; blank and full-line-comment lines
# INSIDE the block are skipped (not list-terminating); anything else
# ends the block.
APPROVERS=$(awk '
	/^approvers:/ { grab = 1; next }
	grab && /^  - / { sub(/^  - /, ""); sub(/[ \t\r]+$/, ""); print; next }
	grab && (/^[ \t]*#/ || /^[ \t\r]*$/) { next }
	grab { exit }' "$POLICY")
if [ -z "$APPROVERS" ]; then
	echo "approval-gate: ERROR — no approvers parsed from the default-branch policy; refusing (fail-closed)" >&2
	exit 2
fi
NUDGE_COMMENT=$(_policy_scalar nudge_comment | sed 's/^"\(.*\)"$/\1/')
if [ -z "$NUDGE_COMMENT" ]; then
	# The built-in default addresses CodeRabbit, so it is only meaningful
	# when coderabbitai[bot] is a policy approver. For a policy without it
	# (e.g. copilot-only), leave NUDGE_COMMENT empty: the APPROVED fast
	# path still works, and the NUDGE site refuses-before-posting instead
	# of leaving a no-op public comment and timing out (r2 finding).
	if grep -qxF "coderabbitai[bot]" <<<"$APPROVERS"; then
		NUDGE_COMMENT="@coderabbitai approve"
		echo "approval-gate: NOTE — nudge_comment absent from policy; using built-in default '$NUDGE_COMMENT'"
	fi
fi
NUDGE_TIMEOUT=$(_policy_scalar nudge_timeout_seconds)
[ -n "$NUDGE_TIMEOUT" ] || NUDGE_TIMEOUT=180
if ! [[ $NUDGE_TIMEOUT =~ ^[0-9]+$ ]]; then
	echo "approval-gate: ERROR — nudge_timeout_seconds is '$NUDGE_TIMEOUT' (want integer) in the default-branch policy; refusing (fail-closed)" >&2
	exit 2
fi
POLL="${APPROVAL_GATE_POLL_SECONDS:-10}"
# A non-positive poll interval + nonzero timeout would spin forever
# (waited never advances). Positive integer or fail closed.
if ! [[ $POLL =~ ^[0-9]+$ ]] || [ "$POLL" -lt 1 ]; then
	echo "approval-gate: ERROR — poll interval '$POLL' (want positive integer); refusing (fail-closed)" >&2
	exit 2
fi

# ---- Audited escape — fail-closed like the phase2 round-cap override
# (and, since the #2567-r2 hardening, like the pre-push gate too — all
# three bypass writers refuse UNLOGGED): the skip spends ONLY after the
# audit row is durably written. ---------------------------------------
if [ "${APPROVAL_GATE_SKIP:-0}" = "1" ]; then
	_ag_skip_lib="$SCRIPT_DIR/../../_lib/pipeline-skip.sh"
	_ag_logged=0
	# shellcheck source=../../_lib/pipeline-skip.sh
	if [ -f "$_ag_skip_lib" ] && source "$_ag_skip_lib" 2>"$AG_TMP/err" &&
		command -v pipeline_skip_log >/dev/null 2>&1 && pipeline_skip_log "approval-gate"; then
		_ag_logged=1
	fi
	if [ "$_ag_logged" != "1" ]; then
		echo "approval-gate: ERROR — APPROVAL_GATE_SKIP=1 but the skip could not be audit-logged (lib: $_ag_skip_lib); refusing (fail-closed)" >&2
		if [ -s "$AG_TMP/err" ]; then
			echo "  lib source stderr: $(cat "$AG_TMP/err")" >&2
		fi
		exit 2
	fi
	echo "approval-gate: ⚠ SKIPPED via APPROVAL_GATE_SKIP=1 (audit-logged) — merging WITHOUT an approving bot review" >&2
	exit 0
fi

# jq array of approver logins, for exact user.login matching.
APPROVERS_JSON=$(printf '%s\n' "$APPROVERS" | jq -R . | jq -cs .)

# Each policy approver's latest decision, from the reviews payload. What counts
# as one is shared with scripts/cr/pr-review.sh (#2718), so the two cannot
# answer differently about the same reviews.
# shellcheck source=../../_lib/cr-thread-state.sh
if ! source "$SCRIPT_DIR/../../_lib/cr-thread-state.sh" 2>"$AG_TMP/err"; then
	echo "approval-gate: ERROR — _lib/cr-thread-state.sh cannot be read ($(cat "$AG_TMP/err")); refusing (fail-closed)" >&2
	exit 2
fi
_AG_JQ_LATEST='add // [] | map(select(.user.login as $l | $bots | index($l))) | '"$PR_LATEST_DECISIONS_JQ"

# Fetches the reviews payload into $AG_TMP/reviews.json (shared with the
# witness — one round-trip per attempt) and answers: does any policy
# approver's LATEST decisive review read APPROVED at the final head?
# "Decisive" = APPROVED/CHANGES_REQUESTED/DISMISSED — COMMENTED is
# ignored, matching GitHub's own review-decision semantics (CodeRabbit
# posts COMMENTED records for every thread-reply batch; those must not
# displace a genuine approval). Latest-per-reviewer is the axis: an
# APPROVED superseded by a later CHANGES_REQUESTED must not pass, and a
# stale APPROVED on an earlier commit must not cover a new head.
# jq -s + add normalizes BOTH payload shapes gh emits (one array for a
# single page — the common case; concatenated arrays across --paginate
# pages — gh only merges them under --slurp).
_approved_at_head() {
	local rc=0
	gh api "repos/$OWNER_NAME/pulls/$PR/reviews" --paginate >"$AG_TMP/reviews.json" 2>"$AG_TMP/err" || rc=$?
	if [ "$rc" -ne 0 ]; then
		echo "approval-gate: ERROR — reviews query failed (rc=$rc): $(cat "$AG_TMP/err")" >&2
		return 2
	fi
	local ok
	ok=$(jq -rs --argjson bots "$APPROVERS_JSON" --arg head "$HEAD_SHA" "$_AG_JQ_LATEST"'
		| any(.state == "APPROVED" and .commit_id == $head)' "$AG_TMP/reviews.json" 2>"$AG_TMP/err") || {
		echo "approval-gate: ERROR — reviews payload unparseable: $(cat "$AG_TMP/err")" >&2
		echo "  Payload head: $(head -c 300 "$AG_TMP/reviews.json")" >&2
		return 2
	}
	# A blocking review ON THE CURRENT HEAD is terminal REGARDLESS of `ok`,
	# so this is asked before the approval question and not behind it.
	#
	# The backup reviewer found that the standing-review check sat behind
	# `[ "$ok" = "true" ] || return 1` and therefore ran only on the
	# already-approved fast path: with no APPROVED at head yet and a policy
	# approver blocking, the function returned the ordinary "no record yet"
	# rc 1 and the caller went on to nudge.
	#
	# But the fix cannot be "compute blocking unconditionally and always
	# return 3" — that breaks what this gate is FOR. The header is explicit
	# that CodeRabbit sometimes "leaves a stale CHANGES_REQUESTED standing"
	# on a head that is otherwise converged, and that nudging is the designed
	# remedy for exactly that. Making every standing request terminal failed
	# 15 existing tests, all of them encoding that design.
	#
	# The line that actually matters is WHICH COMMIT the request sits on:
	#
	#   at the CURRENT head  — never nudge. Asking a reviewer to approve the
	#                          very commit it just rejected is the laundering
	#                          the header forbids, converged or not.
	#   on an OLDER commit   — the stale-record case. Convergence is verified
	#                          two ways downstream before anything is posted,
	#                          and that is the gate working as designed.
	local blocking_at_head
	blocking_at_head=$(jq -rs --argjson bots "$APPROVERS_JSON" --arg head "$HEAD_SHA" "$_AG_JQ_LATEST"'
		| map(select(.state == "CHANGES_REQUESTED" and .commit_id == $head)
			| .user.login)
		| join(", ")' "$AG_TMP/reviews.json" 2>"$AG_TMP/err") || {
		echo "approval-gate: ERROR — reviews payload unparseable on the at-head blocking pass: $(cat "$AG_TMP/err")" >&2
		return 2
	}
	if [ -n "$blocking_at_head" ]; then
		echo "approval-gate: REFUSING — a policy approver has requested changes ON THIS HEAD ($HEAD_SHA): $blocking_at_head" >&2
		echo "  Not nudgeable: asking a reviewer to approve the commit it just rejected is the" >&2
		echo "  laundering this gate exists to prevent. Fix the findings, or answer them with" >&2
		echo "  evidence: once every thread is closed the reviewer clears its own request." >&2
		echo "  What is left, and how to answer: scripts/cr/pr-review.sh status $PR" >&2
		return 3
	fi

	[ "$ok" = "true" ] || return 1

	# ANY(APPROVED) IS NOT WHAT GITHUB ASKS, and this gate printed
	# "✓ APPROVED" on PR #2638 moments before `gh pr merge` refused it with
	# "the base branch policy prohibits the merge".
	#
	# The check above is per-reviewer-latest, which is right, but it then
	# passes as soon as ONE policy approver approves — so a second approver
	# whose latest decisive review is CHANGES_REQUESTED was invisible to it.
	# GitHub does not average reviewers: a standing CHANGES_REQUESTED from
	# ANY of them blocks, and a later COMMENTED review does not clear it —
	# only a subsequent APPROVED or an explicit dismissal does.
	#
	# So the gate has to answer BOTH questions. Reporting green on a PR that
	# cannot merge is the worst failure available to a merge gate: it sends
	# the operator to debug `gh` when the answer was already in the review
	# list, and it is precisely the "mechanically enforced signal that does
	# not match reality" this repo exists to eliminate.
	local blocking
	blocking=$(jq -rs --argjson bots "$APPROVERS_JSON" "$_AG_JQ_LATEST"'
		| map(select(.state == "CHANGES_REQUESTED")
			| "\(.user.login) at \(.commit_id[0:8])")
		| join(", ")' "$AG_TMP/reviews.json" 2>"$AG_TMP/err") || {
		echo "approval-gate: ERROR — reviews payload unparseable on the blocking-review pass: $(cat "$AG_TMP/err")" >&2
		return 2
	}
	if [ -n "$blocking" ]; then
		echo "approval-gate: an APPROVED record is at head, but a policy approver still has a" >&2
		echo "  STANDING CHANGES_REQUESTED on an EARLIER commit: $blocking" >&2
		echo "  GitHub will refuse the merge on that alone — an APPROVED from a different" >&2
		echo "  approver does not override it, and neither does a later COMMENTED review; the" >&2
		echo "  request stays in force until that same reviewer APPROVES or it is dismissed." >&2
		echo "" >&2
		echo "  So this is NOT exit 0. But it is also not terminal: a stale request on an" >&2
		echo "  otherwise-converged head is the case the policy nudge exists for (see the file" >&2
		echo "  header). Falling through to the convergence-verified nudge lets the reviewer" >&2
		echo "  clear its OWN block, which is the process fix — dismissing the review would" >&2
		echo "  clear the signal without clearing the cause." >&2
		echo "    - CodeRabbit runs with request_changes_workflow: true, so it posts APPROVED" >&2
		echo "      on a clean re-review, once every thread is closed, or in answer to the" >&2
		echo "      nudge. What is left: scripts/cr/pr-review.sh status $PR" >&2
		echo "    - hooks/_pr-cr-findings.sh reading zero is NOT the same signal: it counts" >&2
		echo "      THREADS, and the block lives at REVIEW level." >&2
		# rc 1 — the nudge path — and NOT rc 3.
		#
		# This branch returned 3 (terminal) for one commit, and dogfooding
		# PR #2638 showed that to be a dead end: with an APPROVED at head
		# from one approver and a STALE request from another, the gate
		# refused accurately and offered no remedy, so the PR could only be
		# unstuck by dismissing a review — the bypass this whole block
		# argues against.
		#
		# The laundering hazard is handled ABOVE, by the at-head check: an
		# approver that requested changes on THIS commit is never nudged.
		# What is left here is precisely the stale-record case the file
		# header names as the nudge's purpose, and the nudge path still
		# verifies convergence two ways before it posts anything.
		#
		# What must NOT happen is returning 0, which is the original bug —
		# claiming "✓ APPROVED" while GitHub goes on to refuse the merge.
		return 1
	fi
	return 0
}

_ah_rc=0
_approved_at_head || _ah_rc=$?
if [ "$_ah_rc" -eq 0 ]; then
	echo "approval-gate: ✓ APPROVED bot review at final head $HEAD_SHA"
	exit 0
elif [ "$_ah_rc" -eq 2 ]; then
	exit 2 # query failure — cannot verify, fail closed (reason already printed)
elif [ "$_ah_rc" -eq 3 ]; then
	# TERMINAL: a policy approver has a standing CHANGES_REQUESTED. Never
	# fall through to the nudge — see the return-3 site for why asking for
	# an approval here would launder the state the gate exists to block.
	exit 2
fi

# No record. Nudge ONLY if convergence is verified two ways:
#   (a) zero findings across all four _pr-cr-findings.sh buckets
#       (NOTE: that helper re-resolves the PR's LIVE head itself — a
#       push racing this gate makes (a) evaluate a newer head than the
#       pinned one; the record/witness legs still pin $HEAD_SHA, so the
#       drift is refusal-side only), and
#   (b) a positive review signal for the pinned head — see _head_witness.
# The CodeRabbit CHECK alone is fail-open ("Review rate limited" still
# flips it green), so it is deliberately NOT accepted as the witness.
# Anchored to SCRIPT_DIR, not a cwd-derived repo root: `git rev-parse`
# from an unrelated cwd would resolve a DIFFERENT repo's helper. The
# same relative path lands on the bundled copy in BOTH layouts (plugin:
# skills/<name>/ → <root>/hooks/; consumer: .claude/skills/<name>/ →
# .claude/hooks/). NOTE: hooks/pre-merge-cr-comments-gate.sh resolves
# the same helper with consumer-override-first semantics; here the
# bundled copy is deliberate — this wrapper's contract is pinned to the
# helper version it ships with.
FINDINGS_BIN="${APPROVAL_GATE_FINDINGS_BIN:-$SCRIPT_DIR/../../hooks/_pr-cr-findings.sh}"
if [ ! -x "$FINDINGS_BIN" ]; then
	echo "approval-gate: ERROR — no APPROVED bot review at head and the findings helper is not executable at $FINDINGS_BIN; cannot verify convergence, refusing (fail-closed)" >&2
	exit 2
fi

if ! "$FINDINGS_BIN" "$PR"; then
	echo "approval-gate: REFUSING — no APPROVED bot review at final head $HEAD_SHA and CR findings are NOT verified clean (findings present, or the findings query itself failed — see output above)." >&2
	echo "  If findings are listed: address them — do NOT nudge an approval onto a findings-bearing head. If the query failed: re-run." >&2
	exit 2
fi

# CodeRabbit stamps its rate-limit notices with "rate limited by
# coderabbit.ai" HTML comments. The notice quotes the head sha while
# announcing the review did NOT run (Phase 1 critical finding): matching
# it would nudge-approve an unreviewed head — the exact laundering the
# witness exists to prevent. Single point of drift: if CodeRabbit
# rewords those markers, the notice becomes a false witness again —
# keep the strings in strip_rl in sync with their auto-generated
# comment.
#
# Rate-limit exclusion is BLOCK-scoped, not whole-body (live dogfood on
# PR #2600, the gate's first production refusal): CR EDITS its summary
# comment in place, and a past rate-limit episode leaves a DELIMITED
# block — "<!-- This is an auto-generated comment: <marker> -->" through
# "<!-- end of auto-generated comment: <marker> -->" — inside the same
# 10KB body whose walkthrough carries the genuine reviewed-range
# witness. Dropping the whole body threw away the only witness and
# refused a fully-reviewed head. Rules, fail-toward-no-witness:
#   * start AND end markers present → strip the block(s), judge the rest
#   * start marker only (the standalone notice shape) → whole body drops
# jq def shared by both legs; [\s\S]*? crosses newlines flag-free.
# CI r2 hardening: after the block gsub, ANY surviving marker means the
# delimiters were unmatched/interleaved (end-before-start, a trailing
# unmatched start) — content after an unmatched marker could smuggle a
# notice-quoted sha past the witness. Malformed → whole body drops.
_AG_JQ_STRIP_RL='def strip_rl:
	if contains("<!-- This is an auto-generated comment: rate limited by coderabbit.ai -->")
	then
		if contains("<!-- end of auto-generated comment: rate limited by coderabbit.ai -->")
		then (gsub("<!-- This is an auto-generated comment: rate limited by coderabbit\\.ai -->[\\s\\S]*?<!-- end of auto-generated comment: rate limited by coderabbit\\.ai -->"; "")
			| if contains("rate limited by coderabbit.ai") then "" else . end)
		else ""
		end
	else . end;'

# Positive review signal for the pinned head, two accepted forms — BOTH
# exclude rate-limit content (r2: the structural leg initially didn't,
# reopening the r1 critical through the leg that runs first):
#   1. STRUCTURED: a policy-bot review record whose commit_id == head,
#      from the payload _approved_at_head fetched. Any decisive-or-
#      COMMENTED state counts as "reviewed" — including a findings-clean
#      CHANGES_REQUESTED at head, which is exactly the stale-verdict
#      shape the nudge exists to remediate (all four findings buckets
#      already read clean by this point).
#   2. TEXT: the head sha inside a policy-bot comment body, after
#      rate-limit blocks are stripped (see strip_rl above).
_head_witness() {
	local pinned rc=0
	gh api "repos/$OWNER_NAME/issues/$PR/comments" --paginate >"$AG_TMP/comments.json" 2>"$AG_TMP/err" || rc=$?
	if [ "$rc" -ne 0 ]; then
		echo "approval-gate: ERROR — comments query failed (rc=$rc): $(cat "$AG_TMP/err")" >&2
		return 2
	fi
	if ! pinned=$(jq -rs --argjson bots "$APPROVERS_JSON" --arg head "$HEAD_SHA" "$_AG_JQ_STRIP_RL"'
		add // [] | [.[] | select(.user.login as $l | $bots | index($l))
			| select(.commit_id == $head)
			# An EMPTY body is a normal review record (counts); a non-empty
			# body counts only if non-whitespace content survives the
			# rate-limit strip (a pure notice must not witness).
			| select(((.body // "") == "")
				or ((((.body // "") | strip_rl) | gsub("^\\s+|\\s+$"; "")) != ""))] | length' \
		"$AG_TMP/reviews.json" 2>"$AG_TMP/err"); then
		echo "approval-gate: ERROR — witness parse of reviews payload failed: $(cat "$AG_TMP/err")" >&2
		return 2
	fi
	if ! [[ $pinned =~ ^[0-9]+$ ]]; then
		echo "approval-gate: ERROR — structured-witness count is '$pinned' (jq contract break); refusing (fail-closed)" >&2
		return 2
	fi
	if [ "$pinned" -gt 0 ]; then
		return 0
	fi
	# .body // "" — a null body (deleted/edited-away) must not error the
	# whole parse and permanently block on a "re-run when the API
	# recovers" that will never come (r2); it just contributes nothing.
	if ! jq -rs --argjson bots "$APPROVERS_JSON" "$_AG_JQ_STRIP_RL"'
		add // [] | .[] | select(.user.login as $l | $bots | index($l))
		| (.body // "") | strip_rl' \
		"$AG_TMP/comments.json" >"$AG_TMP/witness-bodies.txt" 2>"$AG_TMP/err"; then
		echo "approval-gate: ERROR — witness parse of comments payload failed: $(cat "$AG_TMP/err")" >&2
		return 2
	fi
	grep -qF "$HEAD_SHA" "$AG_TMP/witness-bodies.txt"
}

_hw_rc=0
_head_witness || _hw_rc=$?
if [ "$_hw_rc" -eq 2 ]; then
	echo "approval-gate: REFUSING — witness query failed; cannot verify the final head was reviewed (fail-closed). No nudge was posted; re-run when the API recovers." >&2
	exit 2
elif [ "$_hw_rc" -ne 0 ]; then
	echo "approval-gate: REFUSING — CR findings are clean but the final head $HEAD_SHA appears in NO policy-bot review record or non-rate-limited comment: the final head is not verifiably reviewed." >&2
	echo "  Wait for CR-in-CI to review the head (its summary shows the reviewed range), then re-run. NOT nudging — '@coderabbitai approve' on an unreviewed head would launder it." >&2
	exit 2
fi

# CodeRabbit can say itself why it withholds its approval, for example because
# it was told not to read some of the files (#2725). A nudge would get past that
# reason without removing it. Open threads are not among these reasons: the
# findings check above has counted them.
if ! withheld=$(jq -rs --argjson bots "$APPROVERS_JSON" --arg head "$HEAD_SHA" "$CR_DEFS_JQ"'
	[add // [] | .[] | select(.user.login as $l | $bots | index($l)) | cr_withheld
		| select(.commit as $about | $head | startswith($about)) | .reason] | last // ""' \
	"$AG_TMP/comments.json" 2>"$AG_TMP/err"); then
	echo "approval-gate: ERROR — cannot tell whether an approver withholds its approval: $(cat "$AG_TMP/err"); refusing (fail-closed). No nudge was posted." >&2
	exit 2
fi
if [ -n "$withheld" ]; then
	echo "approval-gate: REFUSING — CodeRabbit withholds its approval of $HEAD_SHA: $withheld" >&2
	echo "  Remove that reason and push. NOT nudging: it would stand all the same." >&2
	exit 2
fi

# Empty NUDGE_COMMENT = policy without coderabbitai[bot] and without an
# explicit nudge_comment: nothing meaningful to post — refuse BEFORE the
# public write instead of leaving a no-op comment and timing out.
if [ -z "$NUDGE_COMMENT" ]; then
	echo "approval-gate: REFUSING — converged-but-unrecorded, but the policy has no usable nudge_comment and no EXACT coderabbitai[bot] approver line (the built-in default's target; check for whitespace/padding in the policy). Set nudge_comment in the policy, or wait for an approver record." >&2
	exit 2
fi
echo "approval-gate: converged-but-unrecorded (findings clean + head $HEAD_SHA reviewed) — posting nudge and waiting for the APPROVED record (timeout ${NUDGE_TIMEOUT}s)"
if ! gh pr comment "$PR" -R "$OWNER_NAME" --body "$NUDGE_COMMENT"; then
	echo "approval-gate: ERROR — failed to post nudge comment; refusing" >&2
	exit 2
fi
waited=0
while :; do
	_ah_rc=0
	_approved_at_head || _ah_rc=$?
	if [ "$_ah_rc" -eq 0 ]; then
		echo "approval-gate: ✓ APPROVED record landed at head $HEAD_SHA (after ${waited}s)"
		exit 0
	elif [ "$_ah_rc" -eq 2 ]; then
		echo "approval-gate: REFUSING — mid-poll query failure (fail-closed). NOTE: the nudge WAS already posted; the record may land on its own — re-run to pick it up." >&2
		exit 2
	elif [ "$_ah_rc" -eq 3 ]; then
		# TERMINAL here too, and this arm was missing. rc 3 fell through to
		# "still waiting", so the loop polled to NUDGE_TIMEOUT and then
		# reported "no APPROVED record within Ns" — factually wrong when a
		# record DID land mid-poll and a different approver is the one
		# blocking, and it sends the operator after a rate-limit that is not
		# happening. Same "rc 3 not handled at a call site" mistake as the
		# first call site, one loop further in. The diagnostic has already
		# been printed by _approved_at_head.
		echo "approval-gate: REFUSING mid-poll — see the CHANGES_REQUESTED diagnostic above. This is NOT a nudge timeout; the block is at review level." >&2
		exit 2
	fi
	if [ "$waited" -ge "$NUDGE_TIMEOUT" ]; then
		echo "approval-gate: REFUSING — nudge posted but no APPROVED record within ${NUDGE_TIMEOUT}s. Check the PR (bot may be rate-limited); re-run when the record lands." >&2
		exit 2
	fi
	sleep "$POLL"
	waited=$((waited + POLL))
done
