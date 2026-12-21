#!/bin/bash
set -u
# event: PostToolUseFailure
# matcher: Bash
# enforcement: inform — bookkeeping: spends the skip approval of a call that ran and failed; it decides no call, so it must never block one
# auto-register: true
#
# (#2697) The PostToolUseFailure half of skip-env-approval-spend.sh. A Bash
# call that RAN and failed (an exit code other than 0, a timeout) fires
# PostToolUseFailure, not PostToolUse, and its approval is spent just the same:
# the owner approved one run, and that run happened. A hook file declares one
# event, so this file registers the event and runs the shared hook, whose
# payload's hook_event_name says which event fired.
#
# Claude Code never fires PostToolUseFailure for a call blocked before it ran
# (a hook or a permission denial), which is what lets such a call's approval
# serve its retry.

HOOK_DIR=$(CDPATH='' cd -- "$(dirname "${BASH_SOURCE[0]}")" && pwd) || exit 0
[ -f "$HOOK_DIR/skip-env-approval-spend.sh" ] || {
	echo "skip-env-approval-spend-failure: skip-env-approval-spend.sh missing beside it — approvals are not spent here" >&2
	exit 0
}
exec bash "$HOOK_DIR/skip-env-approval-spend.sh"
