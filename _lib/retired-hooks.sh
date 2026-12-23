#!/bin/bash
set -u
# (#2697) SSOT: the hooks this plugin has retired.
#
# Deleting a hook from hooks/ does not stop it from running. The operator's
# settings.json still names its launcher, and a launcher runs the newest
# plugin-cache version that STILL ships the hook, so an older cached release
# keeps it alive. Once no cached version has it, the launcher allows every
# call and prints a fail-open warning on each one instead. So a retired hook
# goes in this list, and scripts/install-hook-launchers.sh reads it:
#   --generate  deletes the hook's launcher
#   --migrate   removes the hook's registrations from settings.json, the
#               plugin-owned ones only (register-hook.sh --unregister's rule)
#   --check, --dry-run and --verify report either as drift
# .claude/tests/scripts/install-hook-launchers.bats checks that none of these
# is back in hooks/ under the same name.
#
# The list, with the issue that retired each hook:
#   next-step-advisor.sh   #2698  never delivered advice: it gated on an exit
#                                 code Bash payloads do not carry and printed
#                                 a context field Claude Code drops
#   pr-close-prune.sh      #2699  never ran; skills/github-pr-merge/run.sh
#                                 prunes after every merge now
#   cr-pause-detector.sh   #2700  never ran; scripts/cr/pr-review.sh handles
#                                 paused reviews now
#   pr-trigger.sh, phase1-post-commit-resume.sh, phase0.5-post-commit-rerun.sh,
#   post-commit-template-lint.sh, post-tool-failure.sh, task-issue-reconcile.sh
#                          #2697  never ran either: each waited for the same
#                                 exit code. ship-pr-cycle has the review and
#                                 the wait on the PR, the git-commit wrapper checks
#                                 each message (scripts/commit/validate-
#                                 message.sh), Claude Code's transcripts keep
#                                 every failed call, and the task-issue nudge,
#                                 awake, would block the call after nearly
#                                 every commit in a session that keeps its
#                                 tasks outside TaskUpdate
#   phase0.5-before-cr.sh, phase0.5-before-phase1.sh, phase1-before-cr.sh,
#   ship-cycle-director-gate.sh, ship-cycle-guard.sh,
#   phase1-agent-ids-session-clear.sh
#                          #2717  they held each stage of the old review
#                                 pipeline until the one before it had run.
#                                 A branch has one review now, which the
#                                 pre-push gate asks for itself
#                                 (_lib/branch-review.sh)
#   agent-relevant-files.sh to session-start-stale-marker-sweep.sh
#                          #2719  the old pipeline's own stages: the free
#                                 first pass, the panel of agents, their
#                                 logs, markers and reminders
#   security-reminder.sh   #2720  the security-guidance plugin registers its
#                                 own hooks now; this ran it once more before
#                                 each edit, and Claude Code threw the answer
#                                 away because it named another event
#
# Sourced library — `set -u` only, so the caller's errexit/pipefail stay its own.
#
# Public API:
#   retired_hooks   print each retired hook's basename, one per line. Each is
#                   a bare <name>.sh, the launcher dir's own charset.

retired_hooks() {
	cat <<'EOF'
next-step-advisor.sh
pr-close-prune.sh
cr-pause-detector.sh
pr-trigger.sh
phase1-post-commit-resume.sh
phase0.5-post-commit-rerun.sh
post-commit-template-lint.sh
post-tool-failure.sh
task-issue-reconcile.sh
phase0.5-before-cr.sh
phase0.5-before-phase1.sh
phase1-before-cr.sh
ship-cycle-director-gate.sh
ship-cycle-guard.sh
phase1-agent-ids-session-clear.sh
agent-relevant-files.sh
cr-budget-check.sh
cr-log-invocation.sh
list-agent-files.sh
list-phase1-agents.sh
migrate-review-log-on-amend.sh
phase-log-carry-forward.sh
phase0.5-codex-prefilter.sh
phase0.5-copilot-prefilter.sh
phase0.5-dedupe-against-audit.sh
phase0.5-gemini-prefilter.sh
phase0.5-launchers-all.sh
phase1-agent-id.sh
phase1-dashboard.sh
phase1-dedup.sh
phase1-directive-emit.sh
phase1-directive-pending-guard.sh
phase1-launch-completeness-gate.sh
phase1-launcher.sh
phase1-log-pending-gate.sh
phase1-post-agent-nudge.sh
phase1-resume-message.sh
phase1-scaler.sh
post-commit-ship-cycle.sh
post-merge-clean-phase1-markers.sh
review-log.sh
session-start-stale-marker-sweep.sh
security-reminder.sh
EOF
}
