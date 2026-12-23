#!/bin/bash
set -u
# event: PreToolUse
# matcher: Bash
# timeout: 60
# v4.24-L (#577) · #2416 — PreToolUse Bash: refuses branch-creation
# (`git checkout -b <name>` / `git switch -c <name>`) for ALL work-branch
# types unless the name follows the canonical convention AND embeds a linked
# issue that exists and is assigned to the current user.
#
# The convention is the SSOT in _lib/branch-convention.sh — the SAME definition
# the PR-time verify (scripts/meta-bootstrap.sh feature-branch) uses. There is
# NO inline branch regex here, so the creation-time gate and the PR-time verify
# can never drift (#2416). Before #2416 this gate was feat/-only, which let a
# mis-named `chore/labels/2289-...` branch slip past creation and only fail at
# PR time.
#
# Decision (per branch_convention_validate):
#   scratch   (no <type>/ prefix)            → allow (casual local branches, and
#                                              where `[no-issue: …]` work lives)
#   valid     (<type>/vX.Y.Z/<issue>-<slug>) → require issue exists + @me-assigned
#   malformed (claims <type>/ but no match)  → DENY with convention guidance
#                                              + the no-issue path (#2667)
#
# There is no no-issue work-branch form: a PR always needs an issue, so the
# PR-time verify refuses a scratch branch until it is renamed. The rule and
# its guidance text live in _lib/branch-convention.sh.
#
# Issue resolution: branch_convention_extract_issue (path-segment NNN, or an
# explicit #NNN). `gh issue view NNN` must succeed (issue exists) and list @me
# as an assignee. Transient gh failures (auth/network/5xx) fail-open; only a
# genuine "not found" denies. Prevents the "coding without a tracking issue"
# class of slip-ups flagged in #201 + memory feedback_batch_related_subissues.
#
# Emergency bypass: inline `ISSUE_BEFORE_CODE_SKIP=1 git checkout -b …`
# sentinel in the command string (PreToolUse hooks don't see the env).
# Logged to .claude/logs/issue-before-code-skip.jsonl for audit.
#
# Registered via ~/.claude/settings.json hooks.PreToolUse matcher=Bash.

PAYLOAD=$(cat 2>/dev/null || echo "{}")
CMD=$(printf '%s' "$PAYLOAD" | jq -r '.tool_input.command // ""' 2>/dev/null || echo "")
[ -z "$CMD" ] && exit 0

# Cheap pre-filter (no lib sourcing on the hot path — this hook fires on every
# Bash command): is this a branch-creation command at all? Anchored match
# tolerates a leading `VAR=val ` env prefix. Covers every create verb —
# `checkout -b`/`-B`/`--orphan`, `switch -c`/`-C`/`--orphan`, and `switch
# --create` in both `--create <name>` and `--create=<name>` forms — so a
# malformed force/orphan-create (`git checkout --orphan chore/labels/2289-x`)
# can't slip the gate. The separator is embedded per-verb (space for short
# opts and --orphan, space-or-`=` for `--create`).
# Type-agnostic — the precise convention check happens only after the SSOT loads.
# A prefix value may be quoted, spaces and all: an unquoted-only pattern let
# `FOO="a b" git checkout -b <anything>` skip the gate entirely, and skipped
# the documented bypass too whenever its _REASON had a space in it, so that
# bypass was never logged.
_q="'"
_ibc_re="^([[:space:]]*[A-Za-z_][A-Za-z_0-9]*=(\"[^\"]*\"|${_q}[^${_q}]*${_q}|[^[:space:]\"${_q}])*[[:space:]]+)*git[[:space:]]+(checkout[[:space:]]+(-[bB]|--orphan)[[:space:]]+|switch[[:space:]]+(-[cC]|--create|--orphan)[[:space:]]+|switch[[:space:]]+--create=)[^[:space:]]"
# v4.24-Q (#604) — shared sentinel + deny libs. Resolve via the hook's own
# install dir (not `git rev-parse`) so the hook works when invoked from an
# unrelated cwd (test harness tmpdir, arbitrary git repo under the session).
# #2450: use ${BASH_SOURCE[0]} (the hook's own path), not $0 — $0 is the
# caller (the shell/wrapper) when the hook is sourced or invoked via a
# wrapper, which would misresolve ../_lib. Matches every other hook.
HOOK_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
LIB_CALL_REPO="$HOOK_DIR/../_lib/call-repo.sh"
# (#2697) The command as it reads once the directory changes it makes first are
# taken off: `git -C <dir> checkout -b …` and `cd <dir> && git switch -c …`
# create a branch in <dir>, and the pre-filter knows a command by how it
# starts. _lib/call-repo.sh reads those changes; one it cannot read for certain
# stays as written, and so is no branch creation here, as before. The lib is
# loaded only for a command that mentions a create verb at all, which keeps it
# off the hot path.
CMD_NORM=$CMD
if [[ ! $CMD =~ $_ibc_re ]]; then
	case "$CMD" in
	*checkout* | *switch*) ;;
	*) exit 0 ;;
	esac
	[ -f "$LIB_CALL_REPO" ] || exit 0
	# shellcheck source=../_lib/call-repo.sh
	source "$LIB_CALL_REPO"
	CMD_NORM=$(call_repo_cmd_rest "$CMD")
	[[ $CMD_NORM =~ $_ibc_re ]] || exit 0
fi

# (#2668) Judge the repo this CALL works in — the payload's cwd, moved by the
# directory the command itself names (#2697) — not the directory the session
# started in (_lib/call-repo.sh says why). Without the lib, or when that
# directory cannot be entered, the hook stays where it was started, as it
# always did, and says so.
if [ -f "$LIB_CALL_REPO" ]; then
	# shellcheck source=../_lib/call-repo.sh
	source "$LIB_CALL_REPO"
	call_repo_enter "$PAYLOAD" || true # it says why on stderr
else
	echo "issue-before-code: _lib/call-repo.sh missing — judging '$PWD', which may not be the repo this call works in" >&2
fi
LIB_DENY="${HOOK_DIR}/../_lib/hook-deny.sh"
LIB_SENTINEL="${HOOK_DIR}/../_lib/hook-inline-sentinel.sh"
LIB_CONVENTION="${HOOK_DIR}/../_lib/branch-convention.sh"
if [ -f "$LIB_DENY" ]; then
	# shellcheck source=../_lib/hook-deny.sh
	source "$LIB_DENY"
else
	hook_deny() {
		echo "$1: $2" >&2
		exit 2
	}
fi
if [ -f "$LIB_SENTINEL" ]; then
	# shellcheck source=../_lib/hook-inline-sentinel.sh
	source "$LIB_SENTINEL"
else
	hook_inline_sentinel_check() { return 1; }
fi
# Inline-sentinel bypass — checked BEFORE the SSOT libs so an operator can still
# bypass even when a core lib is missing (the libs below fail CLOSED).
# (#2697) One behind a leading cd counts too (`cd <dir> &&
# ISSUE_BEFORE_CODE_SKIP=1 git checkout -b …`): skip-env-approval-gate asks the
# owner for it, so refusing it here would block a call the owner approved.
if hook_inline_sentinel_check "ISSUE_BEFORE_CODE_SKIP" "$CMD" "issue-before-code"; then
	exit 0
fi
if [ "$CMD_NORM" != "$CMD" ] &&
	hook_inline_sentinel_check "ISSUE_BEFORE_CODE_SKIP" "$CMD_NORM" "issue-before-code"; then
	exit 0
fi

# The branch-convention + gh-classifier SSOTs are REQUIRED dependencies of this
# policy gate. A missing core lib fails CLOSED (deny) rather than silently
# disabling malformed-branch / phantom-issue enforcement during packaging drift
# — a gate that quietly turns itself off is worse than no gate. The bypass above
# still lets an operator proceed in an emergency; the PR-time verify
# (meta-bootstrap) also fails closed on the same condition.
LIB_CLASSIFY="${HOOK_DIR}/../_lib/gh-issue-classify.sh"
if [ -f "$LIB_CONVENTION" ]; then
	# shellcheck source=../_lib/branch-convention.sh
	source "$LIB_CONVENTION"
else
	hook_deny "issue-before-code" \
		"missing required SSOT library: $LIB_CONVENTION — fix the install, or bypass: ISSUE_BEFORE_CODE_SKIP=1 ISSUE_BEFORE_CODE_SKIP_REASON=\"...\" <cmd>"
fi
if [ -f "$LIB_CLASSIFY" ]; then
	# shellcheck source=../_lib/gh-issue-classify.sh
	source "$LIB_CLASSIFY"
else
	hook_deny "issue-before-code" \
		"missing required SSOT library: $LIB_CLASSIFY — fix the install, or bypass: ISSUE_BEFORE_CODE_SKIP=1 ISSUE_BEFORE_CODE_SKIP_REASON=\"...\" <cmd>"
fi

# Extract the branch NAME: the first token after the create verb, up to
# whitespace or a shell separator. Type-agnostic (the convention check
# classifies it next).
# SYNC: the create-verb set here MUST stay in lockstep with the pre-filter
# regex above (checkout -[bB] | --orphan; switch -[cC] | --create | --orphan
# with a space; and switch --create=<name>). If a new create verb/flag is
# supported, update BOTH this grep and the pre-filter, or a command the
# pre-filter admits could fail extraction (and fail-open). The trailing sed
# strips whichever verb matched. Read from the command the pre-filter matched
# (#2697), where a `)` ends the name: `(cd <dir> && git checkout -b <name>)`.
BRANCH=$(printf '%s' "$CMD_NORM" | grep -oE '(checkout[[:space:]]+(-[bB]|--orphan)|switch[[:space:]]+(-[cC]|--create|--orphan))[[:space:]]+[^[:space:];&|)]+|switch[[:space:]]+--create=[^[:space:];&|)]+' | head -1 | sed -E 's/^(checkout|switch)[[:space:]]+(-[bBcC]|--create|--orphan)[[:space:]]+//; s/^switch[[:space:]]+--create=//')
if [ -z "$BRANCH" ]; then
	# Pre-filter matched but extraction failed (weird spacing) — fail-open
	# rather than block a legit command.
	exit 0
fi

# Classify against the SSOT convention. This hook has `set -u` only (no set -e),
# so the bare call's non-zero rc does not abort; `case $?` reads it directly.
branch_convention_validate "$BRANCH"
case $? in
0) : ;;      # valid work branch — fall through to issue existence + assignment
1) exit 0 ;; # scratch name (no <type>/ prefix) — allowed, no issue lineage
2)
	hook_deny "issue-before-code" \
		"branch '$BRANCH' is not per convention. Expected: $(branch_convention_expected). $(branch_convention_no_issue_hint) Or bypass: ISSUE_BEFORE_CODE_SKIP=1 ISSUE_BEFORE_CODE_SKIP_REASON=\"...\" <cmd>"
	;;
*) exit 0 ;; # unreachable (validate only returns 0/1/2) — fail-open defensively
esac

# Valid convention branch → resolve the embedded issue number via the SSOT.
ISSUE_NUM=$(branch_convention_extract_issue "$BRANCH")
if [ -z "$ISSUE_NUM" ]; then
	# Defensive: a valid branch always embeds an issue number; if extraction
	# somehow returns empty, fail-open rather than block.
	exit 0
fi

# Verify the issue EXISTS and is assigned to the current user. gh absent =
# can't verify; fail-open.
if ! command -v gh >/dev/null 2>&1; then
	exit 0
fi

# One gh call proves existence (success) + fetches the assignee list; the @me
# comparison needs the `gh api user` call below. Capture rc + stderr separately
# (this hook has set -u only, no pipefail) so the shared classifier can
# distinguish a genuine "not found" (deny) from transient auth/network (skip).
gh_err=$(mktemp)
gh_rc=0
# `gh issue view N` resolves the repo from its working directory. This hook
# runs in the SESSION's start directory, so a session that began in one repo
# and branched in another looked the issue up in the wrong one:
# claude-workflow-core#2659 "did not exist" because gh asked
# a consumer repo. The hook entered the call's directory above (#2668),
# so the working directory here IS where the command runs.
gh_out=$(gh issue view "$ISSUE_NUM" --json assignees 2>"$gh_err") || gh_rc=$?
if [ "$gh_rc" -ne 0 ]; then
	if gh_issue_view_missing "$gh_err"; then
		# Issue genuinely doesn't exist — the branch references a phantom issue.
		err_head=$(head -c 200 "$gh_err")
		rm -f "$gh_err"
		hook_deny "issue-before-code" \
			"branch '$BRANCH' references issue #$ISSUE_NUM but it does not exist on GitHub ($err_head). File the issue first (github-issue-creation skill) or bypass: ISSUE_BEFORE_CODE_SKIP=1 ISSUE_BEFORE_CODE_SKIP_REASON=\"...\" <cmd>"
	fi
	# Transient backend error — don't block on it.
	echo "issue-before-code: gh issue view #$ISSUE_NUM failed (rc=$gh_rc) — skipping verification ($(head -c 200 "$gh_err"))" >&2
	rm -f "$gh_err"
	exit 0
fi
rm -f "$gh_err"

# Resolve current login for the assignee comparison.
gh_err=$(mktemp)
gh_rc=0
ME=$(gh api user --jq .login 2>"$gh_err") || gh_rc=$?
if [ "$gh_rc" -ne 0 ]; then
	echo "issue-before-code: gh api user failed (rc=$gh_rc) — skipping assignee verification ($(head -c 200 "$gh_err"))" >&2
	rm -f "$gh_err"
	exit 0
fi
rm -f "$gh_err"
if [ -z "$ME" ]; then
	echo "issue-before-code: gh api user returned empty login — skipping assignee verification" >&2
	exit 0
fi

# Parse assignees (guard jq so a schema/truncation glitch can't trip set -u).
jq_err=$(mktemp)
jq_rc=0
ASSIGNED=$(printf '%s' "$gh_out" | jq -r --arg me "$ME" '[.assignees[].login] | any(. == $me)' 2>"$jq_err") || jq_rc=$?
if [ "$jq_rc" -ne 0 ]; then
	echo "issue-before-code: jq failed parsing assignees (rc=$jq_rc) — skipping verification ($(head -c 200 "$jq_err"))" >&2
	rm -f "$jq_err"
	exit 0
fi
rm -f "$jq_err"

if [ "$ASSIGNED" != "true" ]; then
	hook_deny "issue-before-code" \
		"#$ISSUE_NUM (resolved from '$BRANCH') is NOT assigned to $ME. Run .claude/scripts/board/assign-self.sh $ISSUE_NUM first OR bypass: ISSUE_BEFORE_CODE_SKIP=1 ISSUE_BEFORE_CODE_SKIP_REASON=\"...\" <cmd>"
fi

exit 0
