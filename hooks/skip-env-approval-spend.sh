#!/bin/bash
set -u
# event: PostToolUse
# matcher: Bash
# enforcement: inform — bookkeeping: spends the skip approval of a call that ran; it decides no call, so it must never block one
# auto-register: true
#
# (#2697) The owner's approval for a skip command is spent when the command
# has RUN, not when skip-env-approval-gate.sh lets it start. Anything after the
# gate can still stop the call before it runs (another PreToolUse hook, a
# permission prompt, the auto mode classifier), and an approval spent then was
# lost: three were, on 2026-12-20.
#
# This hook runs after every Bash call that succeeded, and through its twin
# skip-env-approval-spend-failure.sh after every one that failed: a hook file
# declares one event. It spends the claim the call holds, found by the call's
# tool_use_id in the session's claims, and logs the use in the audit log of
# the repo the approval was granted in. _lib/skip-approval.sh has the whole
# lifecycle.
#
# It also records that the spend hooks run in this session. Only then does the
# gate let a stopped call's approval serve the identical retry: without them a
# call that RAN would look exactly like one that never did.
#
# Never blocks and never writes stdout (PostToolUse: nothing, or one JSON
# object). Every failure is a note on stderr and exit 0: a claim this hook
# cannot spend counts for nothing once it expires.

PAYLOAD=$(cat 2>/dev/null) || PAYLOAD=""
[ -n "$PAYLOAD" ] || exit 0
command -v jq >/dev/null 2>&1 || exit 0
HOOK_DIR=$(CDPATH='' cd -- "$(dirname "${BASH_SOURCE[0]}")" && pwd) || exit 0
for _lib in call-repo skip-approval; do
	if [ ! -f "$HOOK_DIR/../_lib/$_lib.sh" ]; then
		echo "skip-env-approval-spend: _lib/$_lib.sh missing — approvals are not spent here, so the gate spends each one as its command starts" >&2
		exit 0
	fi
	# shellcheck source=/dev/null
	. "$HOOK_DIR/../_lib/$_lib.sh"
done

skip_approval_call "$PAYLOAD" || exit 0
skip_approval_mark_alive
skip_approval_spend "${SA_EVENT:-PostToolUse}" || true
exit 0
