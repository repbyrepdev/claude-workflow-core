#!/bin/bash
set -euo pipefail
# event: PreToolUse
# matcher: Bash
# on-failure: block
# v4.17.A/B/I #501/#502/#509 — PreToolUse/Bash guard that catches raw
# gh-CLI invocations for PR/issue/release create + PR merge, redirects
# Claude to the correct skill instead of letting Claude bypass template
# + board-sync + skill logic.
#
# WHY: observed 2026-04-20 during v4.15 ship — Claude used:
#   - gh pr create (should be github-pr-creation skill — template,
#     labels, issue link, area detection, milestone attach)
#   - gh issue create × N (should be github-issue-creation skill —
#     template match, the issue's labels (label rules, or the triage replica), project-board-sync)
#   - gh pr merge (should be github-pr-merge skill — pre-merge checks,
#     user-confirmation gate, post-merge pull + verify-specifics + tag
#     eligibility)
#   - gh release create (should be covered by github-pr-merge Step X
#     after tag; invokes .claude/local-backups/run-workflow.sh release
#     during cap-deferral)
# Each bypass loses template compliance + local-replica firing +
# post-create automation.
#
# HOW: on every Bash tool call, inspect .tool_input.command. If it
# matches one of the bypass patterns, emit a JSON hookSpecificOutput
# with permissionDecision="deny" telling Claude to invoke the proper
# skill, then exit 0 (v4.17.R migration from exit 2 — see below).
#
# BLOCKING MECHANISM (v4.17.R, PR #511 CR): this hook previously used
# `exit 2` to block. Per CR research + anthropics/claude-code issues #24327,
# #26923, #13756, #40580, exit 2 is unreliable for Bash tool blocking in
# Claude Code — it often reports the error but lets the command run
# anyway. The documented reliable path is exit 0 + JSON:
#   {"hookSpecificOutput":{"hookEventName":"PreToolUse",
#    "permissionDecision":"deny","permissionDecisionReason":"..."}}
# All block sites in this hook use the `deny()` helper to emit that
# structure + stderr audit log + exit 0.
#
# ESCAPE HATCH: GH_SKILL_BYPASS_SKIP=1, checked in TWO places (v4.17.O): the
# process environment (preferred — `export X=1` before Claude starts) AND the
# command-string prefix (`X=1 gh pr ...`). The inline-prefix path exists
# because PreToolUse runs before `bash` interprets the command — the var isn't
# in the hook's env yet, so we grep the command string. Both paths log a
# stderr audit trail. Use it for meta-PRs that MUST shell out raw gh (the PR
# that adds/edits this hook, skill-internal tooling that wraps gh for its own
# purpose, etc.).

# v4.17.S: jq is load-bearing for the deny path. Check at startup so
# a missing binary surfaces immediately (exit 2 is acceptable here —
# it's a tool-missing error, not a block decision).
command -v jq >/dev/null 2>&1 || {
	echo "skill-bypass-guard: jq not found — cannot emit deny JSON, exiting" >&2
	exit 2
}

# v4.17.R: emit JSON permissionDecision=deny + stderr log + exit 0.
# Replaces previous `exit 2` pattern (unreliable blocking).
# v4.17.S: capture jq output to a variable first. errexit is suspended
# when deny() is called via `|| deny "..."`, so a runtime jq failure
# would otherwise let `exit 0` run with no JSON emitted = silent pass-
# through. The `|| exit 2` fallback is safer than that (even if exit 2
# is unreliable, it's strictly better than empty-stdout + exit 0).
deny() {
	local reason="$1" json
	echo "skill-bypass-guard: $reason" >&2
	json=$(jq -nc --arg r "$reason" '{hookSpecificOutput:{hookEventName:"PreToolUse",permissionDecision:"deny",permissionDecisionReason:$r}}') || {
		echo "skill-bypass-guard: jq emit failed — falling back to exit 2" >&2
		exit 2
	}
	printf '%s\n' "$json"
	exit 0
}

# v4.17.K (CR #500): fail-closed on stdin/jq parse — prior `|| exit 0`
# silently disabled the guard on any malformed payload.
# v4.17.AA: `if !` form instead of `|| deny` for clarity (CR #511 Phase 2).
if ! PAYLOAD=$(cat); then
	deny "stdin read failed — failing closed"
fi
if ! CMD=$(printf '%s' "$PAYLOAD" | jq -r '.tool_input.command // ""'); then
	deny "payload unparseable — failing closed"
fi
# v4.17.S: legitimate-empty exit path (non-Bash PreToolUse, or Bash
# with empty command string). Logged so drift in payload shape surfaces.
if [ -z "$CMD" ]; then
	echo "skill-bypass-guard: empty command — passing through (non-Bash payload or blank command)" >&2
	exit 0
fi

# v4.28-W4 (#677): canonical command-anchor regex shared across hooks.
# CMD_SEGMENT_ANCHOR / CMD_SEGMENT_END are interpolated into the
# `grep -qE` patterns below.
# shellcheck source=../_lib/cmd-anchor.sh
source "$(dirname "${BASH_SOURCE[0]}")/../_lib/cmd-anchor.sh"

# (#2697) _lib/call-repo.sh walks git's global options the way git reads them
# (call_repo_git_subcommand), for every gate that matches a git subcommand.
# The git checks below read each segment through it as well as through their
# own patterns, so `git -c k=v commit` and `git -C <dir> commit` are commits
# here too: the patterns alone saw a commit only right after `git `. Without
# the lib, the patterns are all there is, as before.
_SBG_LIB_CALL_REPO="$(dirname "${BASH_SOURCE[0]}")/../_lib/call-repo.sh"
if [ -f "$_SBG_LIB_CALL_REPO" ]; then
	# shellcheck source=../_lib/call-repo.sh
	source "$_SBG_LIB_CALL_REPO"
fi

# _sbg_runs_git <subcommand> <command>: does a segment of the command, split
# where CMD_SEGMENT_ANCHOR splits it (at ; & | and newlines), run that git
# subcommand? Only segments that name git are read.
_sbg_runs_git() {
	local want=$1 seg sub
	declare -f call_repo_git_subcommand >/dev/null 2>&1 || return 1
	while IFS= read -r seg; do
		case $seg in
		*git*)
			if sub=$(call_repo_git_subcommand "$seg") && [[ $sub =~ ^$want([[:space:]]|$) ]]; then
				return 0
			fi
			;;
		esac
	done <<<"$(tr ';&|' '[\n*]' <<<"$2")"
	return 1
}

# (#2717) A push that runs no pre-push hook: hooks/pre-push-pipeline-gate.sh
# would never be asked, and no log would say so. The command is read by the
# lexer of _lib/shell-write-targets.sh, so a wrapper, a subshell, a string that
# a shell runs or quotes around the option hide nothing, and text about such a
# push is no push. What cannot be read counts as one. git takes the option
# shortened as well: --no-veri.
#
# Asked before the markers below, because any caller can set SKILL_WRAPPER
# (#2548) and no wrapper pushes this way. GH_SKILL_BYPASS_SKIP in front of the
# push itself lets it through: the owner is asked for that one each time.
_SBG_LIB_LEXER="$(dirname "${BASH_SOURCE[0]}")/../_lib/shell-write-targets.sh"
if [ -f "$_SBG_LIB_LEXER" ]; then
	# shellcheck source=../_lib/shell-write-targets.sh
	source "$_SBG_LIB_LEXER"
fi
# _sbg_unmarked_runs <program> <marker>...: the simple commands that run the
# program without one of the markers in front of it, a line each, as shell_runs
# prints them. Behind the program a marker is an argument, and nobody was asked
# about that. rc 1 when the text cannot be read. (awk, because bash 3.2 needs
# minutes for a long command.)
_sbg_unmarked_runs() {
	local prog=$1 runs=""
	shift
	declare -F shell_runs >/dev/null 2>&1 || return 1
	runs=$(printf '%s' "$CMD" | shell_runs "$prog") || return 1
	LC_ALL=C awk -v prog="$prog" -v markers="$*" '
		BEGIN { FS = "\035"; for (i = split(markers, list, " "); i; i--) marker[list[i]] }
		{
			for (i = 1; i < NF && $i != prog && substr($i, length($i) - length(prog)) != "/" prog; i++)
				if ($i in marker) next
			if (NF) print
		}' <<<"$runs"
}
_sbg_unseen_push() {
	local plain="" runs="" run="" sep=$'\035'
	# Nearly every command ends here, before the lexer. Quotes and backslashes
	# can split a word, so the second look goes without them. Text in $'...' can
	# be written in codes, which only the lexer reads.
	case "$CMD" in
	*"\$'"*) ;;
	*)
		case "$CMD" in *p*u*s*h*) ;; *) return 1 ;; esac
		plain=$(printf '%s' "$CMD" | tr -d "\"'\\\\\n\$" | tr '[:upper:]' '[:lower:]')
		case "$plain" in *push*) ;; *) return 1 ;; esac
		case "$plain" in *--no-veri* | *core.hookspath*) ;; *) return 1 ;; esac
		;;
	esac
	# Without words to read, a skip in the text may be in front of anything.
	runs=$(_sbg_unmarked_runs git GH_SKILL_BYPASS_SKIP=1) || return 0
	while IFS= read -r run; do
		run=$sep$run
		case "$run" in *"${sep}push$sep"*) ;; *) continue ;; esac
		case "$run" in *"${sep}--no-veri$sep"* | *"${sep}--no-verif$sep"* | *"${sep}--no-verify$sep"*) return 0 ;; esac
		case "$run" in *[Cc][Oo][Rr][Ee].[Hh][Oo][Oo][Kk][Ss][Pp][Aa][Tt][Hh]*) return 0 ;; esac
	done <<<"$runs"
	return 1
}
if [ "${GH_SKILL_BYPASS_SKIP:-0}" != "1" ] && _sbg_unseen_push; then
	deny "BLOCKED: this push would run without the pre-push gate, and nothing would record it.
Command: ${CMD:0:120}...
Push without --no-verify or core.hooksPath. If the gate refuses, it says what is missing: usually the branch's one review (the ship-pr-cycle skill) or a test run (scripts/test-touched.sh).
If the owner wants this push anyway, the gate has a skip of its own, PIPELINE_GATE_SKIP, which is logged and needs their approval each time."
fi

# Env override — check process env first, then command-string prefix
# (v4.17.O). Both return the same exit-0 bypass; the bypass_var tag
# records which path matched for the audit log.
#
# v4.20 (#504): SKILL_WRAPPER=1 is a sanctioned-path marker to be set by
# future skill wrapper scripts (deferred to #519 skill-as-script track)
# when they need to invoke gh CLI internally. Hook lands ahead of the
# wrappers so the guard is ready when they ship. Distinct from the
# emergency GH_SKILL_BYPASS_SKIP path because the intent is "this IS
# the sanctioned skill flow" rather than "override for a meta-PR".
#
# (#2720) In the command's text, a marker counts for the command it stands in
# front of and for no other. It used to count anywhere, so one in a comment let
# the command before it through; and the gate that asks the owner about
# GH_SKILL_BYPASS_SKIP reads no comments, so nobody was asked. The commands
# without a marker are judged below, a line each. When the text cannot be read,
# no marker counts.
_sbg_unmarked() {
	local prog="" runs=""
	for prog in gh git bats; do
		runs=$(_sbg_unmarked_runs "$prog" SKILL_WRAPPER=1 GH_SKILL_BYPASS_SKIP=1) || return 1
		# The quotes are gone: what they held must not split a word or a line.
		# And a line from each word on that can be the program: the patterns below
		# do not know everything that may stand in front of it, `time -p` or `{`.
		LC_ALL=C tr -c 'A-Za-z0-9_=,.:/@%+\n\035-' . <<<"$runs" | LC_ALL=C awk -v prog="$prog" '
			BEGIN { FS = "\035" }
			{
				for (i = 1; i < NF; i++) {
					if ($i != prog) continue
					printf "%s", $i
					for (j = i + 1; j < NF; j++) printf " %s", $j
					print ""
				}
			}'
	done
}
bypass_var=""
if [ "${SKILL_WRAPPER:-0}" = "1" ]; then
	bypass_var="SKILL_WRAPPER(env)"
elif [ "${GH_SKILL_BYPASS_SKIP:-0}" = "1" ]; then
	bypass_var="GH_SKILL_BYPASS_SKIP(env)"
else
	case "$CMD" in
	*SKILL_WRAPPER=1* | *GH_SKILL_BYPASS_SKIP=1*)
		if ! unmarked=$(_sbg_unmarked); then
			echo "skill-bypass-guard: cannot tell which command the marker stands in front of, so it counts for none" >&2
		elif [ -n "$unmarked" ]; then
			CMD=$unmarked
		else
			bypass_var="a marker in front of each command"
		fi
		;;
	esac
fi
if [ -n "$bypass_var" ]; then
	echo "skill-bypass-guard: ${bypass_var} — bypassing skill guard for: $(printf '%s' "$CMD" | head -c 80)" >&2
	exit 0
fi

# v4.28-W3-C (#659) + r1 follow-up: test-fixture heuristic. A command
# that includes `mktemp -d` AND `git init` AND `git commit` — all three
# anchored to command-start (^) or shell separator ([;&|]) — is
# overwhelmingly a test-isolation pattern. The tempdir setup used by
# ~50 bats tests in this repo. Allow the `git commit` in that context
# without forcing the /git-commit skill (which would refuse a temp repo).
#
# Anchor contract (3 conditions, ALL required):
#   1. `mktemp -d` (optionally inside `tmp=$(...)`) at segment-start
#   2. `git init` at segment-start
#   3. `git commit` at segment-start
# Each condition uses `grep -qE` with `(^|[;&|][[:space:]]*)` segment-
# start anchor — substring inside echo/cat arg won't fire.
#
# Why the 3rd anchor (`git commit`): without it, raw `git commit` could
# evade the gate by appending `mktemp -d ...` and `git init ...` strings
# anywhere in the command. The 3-anchor form requires the actual fixture
# pattern (all three real commands present) to match.
#
# r2 CR MAJOR fix: previously this set exit 0 unconditionally on the
# 3-anchor match, which let a mixed command like
# `mktemp -d ... && git init && gh pr merge 123 && git commit ...`
# slip through the dispatcher entirely. Now: set a context flag that
# narrowly bypasses ONLY the git-commit dispatcher below; gh/bats and
# all other blocked verbs in the same command are still enforced.
fixture_git_commit_context=0
if grep -qE '(^|[;&|][[:space:]]*)(tmp=\$\()?[[:space:]]*mktemp[[:space:]]+-d([[:space:]]|\)|$)' <<<"$CMD" &&
	{ grep -qE '(^|[;&|][[:space:]]*)git[[:space:]]+init([[:space:]]|$)' <<<"$CMD" || _sbg_runs_git init "$CMD"; } &&
	{ grep -qE '(^|[;&|][[:space:]]*)git[[:space:]]+commit([[:space:]]|$)' <<<"$CMD" || _sbg_runs_git commit "$CMD"; }; then
	fixture_git_commit_context=1
fi

# Patterns: anchored to command-start (^) OR shell separator ([;&|]) —
# so raw `gh` inside a --notes/--body quoted string doesn't fire. Each entry: "subcmd|skill|reason".
# The `\$` in the grep -E below is a literal `$` passed to regex
# (bash double-quote escape); regex `([[:space:]]|$)` = space or EOL.
# (#2744) A subcmd that ends in "create" also holds for gh's other name for it,
# "new" (gh issue new, gh pr new, gh release new): the loop below adds it. An
# entry itself cannot hold a `|`, which separates its three fields.
GH_RULES=(
	"pr[[:space:]]+create|github-pr-creation|PR creation needs template compliance (Summary/Changes/Testing/Encryption/Pre-merge/Rollback), label application, issue linking, active-milestone attach."
	"issue[[:space:]]+create|github-issue-creation|Issue creation needs template match, the issue's labels (the repository's own rules where it has .github/label-rules.yml, else its triage replica during cap-deferral) + board Type pill, project-board-sync Step 9 for Status/Priority/Area field dual-write."
	"pr[[:space:]]+merge|github-pr-merge|PR merge needs pre-merge check validation (all required passing), explicit user-confirmation gate, post-merge pull + deploy-verify (if compose/config touched) + tag-eligibility. Raw merge skips all of that."
	"release[[:space:]]+create|github-pr-merge|Release create should fire via post-merge step (invokes .claude/local-backups/run-workflow.sh release during cap-deferral). Raw gh release create skips the workflow replica + auto-changelog + asset attach logic."
)

# CR #634 finding 136: env-assignment matcher must accept lowercase names
# AND quoted/spaced values. Original `[A-Z_][A-Z0-9_]*=[^[:space:]]*[[:space:]]+`
# missed `foo=1 git commit ...` and `X="a b" bats ...`.
#
# v4.28-W5 #858 fix: the third alternation MUST exclude leading quotes.
# Prior: `[^[:space:]]+` matched `"Updated` (the literal opening-quote +
# content of an unclosed quoted value), so the regex engine treated
# `CMD="Updated bats test 6"` as `CMD="Updated bats...` — env-prefix
# accepting `"Updated` as unquoted value + space + bats as verb. Result:
# any --fix-summary / commit-message arg containing "bats" tripped the
# guard. Fix: require unquoted env-values to NOT start with `"` or `'`,
# forcing the quoted alternations to handle quoted values exclusively.
#
# #2396: the prefix now comes from _lib/cmd-anchor.sh's CMD_HARDENED_PREFIX,
# which supersets the old inline env-assignment prefix with command-wrapper
# (`command`/`builtin`/`sudo -E`/`env X=1`) and grouping (`{ v; }`/`( v )`)
# detection — `{ gh pr merge 5; }` and `sudo -E git commit` no longer slip
# the guard. The explicit else-branch keeps the old env-only prefix if the
# sourced lib predates #2396 (mixed-version tree mid-re-pin) — degraded
# coverage there, never a set -u abort inside a PreToolUse guard.
if [ -n "${CMD_HARDENED_PREFIX:-}" ]; then
	ENV_PREFIX="$CMD_HARDENED_PREFIX"
else
	ENV_PREFIX='([A-Za-z_][A-Za-z0-9_]*=('"'"'[^'"'"']*'"'"'|"[^"]*"|[^"'"'"'[:space:]][^[:space:]]*)[[:space:]]+)*'
fi

# CR #634 finding 177: also extract the inner command from shell-wrapper
# invocations like `bash -lc 'git commit ...'` or `sh -c 'bats foo.bats'`.
# Strip the wrapper to get the inner command, then match against the same
# regexes. WRAPPED_CMD has a line for each line of CMD with a wrapper, and is ""
# without one. All of them, and no `| head -1` (#2720): head stopped the sed of a
# long command, and pipefail made that a crash of the guard.
WRAPPED_CMD=$(sed -nE "s|.*(bash\|sh\|zsh\|/bin/bash\|/bin/sh\|/bin/zsh)[[:space:]]+(-[a-zA-Z]+[[:space:]]+)*['\"]([^'\"]+)['\"].*|\3|p" <<<"$CMD")

SKILL=""
REASON=""
for rule in "${GH_RULES[@]}"; do
	IFS='|' read -r subcmd skill reason <<<"$rule"
	subcmd="${subcmd/%create/(create|new)}"
	pattern="${CMD_SEGMENT_ANCHOR}${ENV_PREFIX}gh[[:space:]]+${subcmd}${CMD_SEGMENT_END}"
	matched=0
	if grep -qE "$pattern" <<<"$CMD"; then
		matched=1
	elif [ -n "$WRAPPED_CMD" ] && grep -qE "$pattern" <<<"$WRAPPED_CMD"; then
		matched=1
	fi
	if [ "$matched" = "1" ]; then
		SKILL="$skill"
		REASON="$reason"
		break
	fi
done

# v4.27 (#632): extend bypass coverage beyond gh-CLI to raw git commit and
# raw bats invocations. Both bypass critical workflow infrastructure:
#   - `git commit` skips Conventional Commits validation, Copilot draft,
#     and the SKILL_WRAPPER=1 audit trail the /git-commit skill provides.
#   - `bats` skips the .claude/logs/bats-run.jsonl content-hash log that
#     bats-gate.sh (pre-commit) requires; next commit then fails bats-gate.
# Anchor: command-start or shell separator (same as gh rules) so quoted
# strings inside `gh pr comment --body "use git commit"` don't false-fire.

# git commit → /git-commit skill (uses .claude/skills/git-commit/run.sh)
if [ -z "$SKILL" ]; then
	gc_pattern="${CMD_SEGMENT_ANCHOR}${ENV_PREFIX}git[[:space:]]+commit${CMD_SEGMENT_END}"
	gc_matched=0
	if grep -qE "$gc_pattern" <<<"$CMD"; then
		gc_matched=1
	elif [ -n "$WRAPPED_CMD" ] && grep -qE "$gc_pattern" <<<"$WRAPPED_CMD"; then
		gc_matched=1
	elif _sbg_runs_git commit "$CMD"; then
		gc_matched=1
	elif [ -n "$WRAPPED_CMD" ] && _sbg_runs_git commit "$WRAPPED_CMD"; then
		gc_matched=1
	fi
	if [ "$gc_matched" = "1" ]; then
		# r2 CR fix: bypass git-commit dispatcher ONLY in fixture context
		# (mktemp -d + git init + git commit). Mixed commands carrying gh
		# or other blocked verbs are still caught by the dispatchers above
		# — SKILL is non-empty by this point if any of them matched.
		if [ "${fixture_git_commit_context:-0}" = "1" ]; then
			echo "skill-bypass-guard: test-fixture pattern (mktemp -d + git init + git commit) — bypassing git-commit dispatcher for: $(printf '%s' "$CMD" | head -c 80)" >&2
			exit 0
		fi
		SKILL="git-commit"
		REASON="git commit needs Conventional Commits format (.github/commit-template.yml SSOT), Co-Authored-By trailer, optional Copilot draft, post-commit template lint. The /git-commit skill (run.sh wrapper) sets SKILL_WRAPPER=1 to satisfy this guard + handles all of that."
	fi
fi

# Emit gh/git-commit directive if any matched.
if [ -n "$SKILL" ]; then
	# v4.17.R: emit the full directive as the permissionDecisionReason so
	# Claude reads it via the JSON deny structure (not relying on stderr).
	DIRECTIVE="BLOCKED: raw command invocation detected — use skill instead.
Command: ${CMD:0:120}...
Required skill: ${SKILL}
Why: ${REASON}
To proceed: invoke the ${SKILL} skill (natural-language trigger like \"create an issue\" / \"open a PR\" / \"merge it\" / \"commit\", OR via the Skill tool with skill=\"${SKILL}\"). The skill handles template/labels/board-sync/post-action automation that raw command bypasses.
Emergency override (skill broken / meta-PR touching skill itself): GH_SKILL_BYPASS_SKIP=1 <your-command> (bypass logged to stderr with source tag)."
	deny "$DIRECTIVE"
fi

# bats → scripts/test-touched.sh (or scripts/test.sh for explicit cases).
# Different directive template: target is a script, not a skill.
bats_pattern="${CMD_SEGMENT_ANCHOR}${ENV_PREFIX}bats${CMD_SEGMENT_END}"
bats_matched=0
if grep -qE "$bats_pattern" <<<"$CMD"; then
	bats_matched=1
elif [ -n "$WRAPPED_CMD" ] && grep -qE "$bats_pattern" <<<"$WRAPPED_CMD"; then
	bats_matched=1
fi
if [ "$bats_matched" = "1" ]; then
	BATS_DIRECTIVE="BLOCKED: raw bats invocation — bypasses bats-run.jsonl content-hash log.
Command: ${CMD:0:120}...
Why blocked: bats-gate.sh (pre-commit) reads .claude/logs/bats-run.jsonl to verify that the tests of touched .sh files passed at their content. Raw \`bats <file>\` skips the log entirely → next git commit fails bats-gate.

To proceed (in order of preference):
  1. scripts/test-touched.sh
       Iteration loop, scoped to touched .sh + .bats via # covers: headers.
       Routes through scripts/test.sh internally (logs each run with hash).
  2. scripts/test.sh path/to/file.bats
       Single .bats file, hash-recorded.
  3. scripts/test.sh
       Full suite: the weekly baseline run.

Emergency override (user-facing — audit-logged): GH_SKILL_BYPASS_SKIP=1 bats <file>"
	deny "$BATS_DIRECTIVE"
fi

exit 0
