#!/bin/bash
set -u
# v4.28 (#638) — SSOT for hook frontmatter parsing.
#
# Sourced by BOTH:
#   - .claude/hooks/install-hooks.sh         (registers hooks per frontmatter)
#   - .claude/pre-commit-hooks/event-frontmatter-check.sh (validates new hooks)
#
# Mirrors the bash-safety-write-guard.sh / bash-safety.sh precedent: one rule,
# multiple gates, single source. Adding a 7th event, changing the helper-prefix
# convention, or widening the scan window is a one-file edit.
#
# This is a sourced library — uses `set -u` only (NOT -e/-o pipefail, which
# would propagate to the sourcing script's flow control unexpectedly).
#
# Public API:
#   $EVENT_FRONTMATTER_VALID_EVENTS  — pipe-separated regex alternation
#   event_frontmatter_skip_basename <basename>  — exit 0 if hook is a helper
#   event_frontmatter_parse <hook_path>  — emit 6 lines: event\nmatcher\n
#       auto_register\nenforcement\ntimeout\non_failure (the last three raw;
#       empty when absent — #2547, #2720)
#   event_frontmatter_event_valid <event>  — exit 0 if event in valid set
#   event_frontmatter_timeout_valid <value>  — exit 0 if a number of seconds
#       a hook may ask for (1 to 600)
#   event_frontmatter_on_failure_valid <value> <event>  — exit 0 if `block`,
#       and the event's hooks can block when they fail
#   event_frontmatter_scan_window  — number of header lines to scan (30)
#   event_frontmatter_enforcement_required <event>  — exit 0 if the event's
#       hooks must classify ($EVENT_FRONTMATTER_ENFORCEMENT_REQUIRED_EVENTS)
#   event_frontmatter_enforcement_valid <value>  — exit 0 iff enforce|inform
#   event_frontmatter_enforcement <hook_path>  — validated value in one call
#       (rc 1 absent/invalid — policy; rc 2 parse/I-O failure — loud)
#   event_frontmatter_hook_routes <hook_path>  — exit 0 iff a non-comment
#       blocking call exists (the MEANING of enforce — #2547)
#   event_frontmatter_registered_hooks <dir>  — registered universe, one
#       path<TAB>event<TAB>enforcement record per hook; LOUD rc 1 on an
#       unusable dir, an unstattable name, or a parse failure. (The emitter
#       has no policy verdicts, so rc 1 is unambiguous; the accessor above
#       reserves rc 2 for I/O precisely because ITS rc 1 is a verdict.)

# Pipe-alternation, single source of truth for both internal `[[ =~ ]]` matching
# AND consumer interpolation (event-frontmatter-check.sh's error-message hint).
# PostToolUseFailure (#2697): fires instead of PostToolUse for a tool call that
# started and failed (a Bash exit code other than 0).
# SubagentStop (#2717): a subagent finished; its last message is in the input.
EVENT_FRONTMATTER_VALID_EVENTS="PreToolUse|PostToolUse|PostToolUseFailure|SessionStart|PreCompact|Stop|SubagentStop|UserPromptSubmit"

# (#2720) Seconds a hook may take when its header has no `# timeout:` line.
# shellcheck disable=SC2034  # read by _lib/hook-limits.sh
EVENT_FRONTMATTER_DEFAULT_TIMEOUT=30

# Frontmatter scan window — lines from the top of each hook file.
event_frontmatter_scan_window() { printf '30'; }

# Returns 0 (skip) for helper / installer filenames, 1 (process) otherwise.
# Same convention as install-hooks.sh: `_*` for helpers, `install-*` for installers.
event_frontmatter_skip_basename() {
	local base="$1"
	case "$base" in
	_* | install-*) return 0 ;;
	*) return 1 ;;
	esac
}

# Parse frontmatter from a hook file's first $window lines. Emits SIX lines
# (one per field) to stdout: event, matcher, auto_register, enforcement,
# timeout, on_failure. Empty event = no frontmatter / treat as helper. The
# last three are the RAW first word after their directive (empty when absent),
# each judged by its own event_frontmatter_*_valid, mirroring the event/matcher
# split (#2547 phase1 r3). A new field goes LAST: consumers read by position,
# via:
#
#   _parsed=()
#   while IFS= read -r _line; do _parsed+=("$_line"); done < <(event_frontmatter_parse "$hook")
#   event="${_parsed[0]:-}"
#
# Why one-per-line not TSV: bash `read -r e m a` with IFS=$'\t' COLLAPSES
# leading empty fields (e.g. tab-tab-true is read as e=true / m="" / a="").
# One line per field preserves empties at the cost of a 6-element array.
event_frontmatter_parse() {
	local hook="$1" event="" matcher="" auto_register="true" enforcement="" timeout="" on_failure=""
	# Fail-closed: capture `head`'s output + rc explicitly before parsing.
	# Prior form `done < <(head ... "$hook")` had two problems: (a) the
	# preflight `[ -f ] && [ -r ]` check has a TOCTOU race with `head` —
	# file could disappear in between, and process-substitution swallows
	# `head`'s rc=1; (b) the caller would silently see empty fields and
	# treat them as "no frontmatter" instead of "couldn't read." Capturing
	# into a variable + checking rc collapses both checks into one and
	# eliminates the race.
	local window _header
	window=$(event_frontmatter_scan_window)
	if ! _header=$(head -n "$window" "$hook" 2>/dev/null); then
		return 1
	fi
	# Use bash parameter expansion instead of `echo|sed` subshells: each sed
	# invocation forks a new process, so the original ran 3-N forks per hook
	# scan. Param expansion is in-shell + faster + sufficient for these prefixes.
	# Inline-comment strip: `# event: PreToolUse # explanation` should yield
	# event="PreToolUse", not "PreToolUse # explanation". Strip from first
	# unquoted `#` onward (after the directive prefix already consumed).
	local val
	while IFS= read -r line; do
		case "$line" in
		"# event:"*)
			val="${line#"# event:"}"
			val="${val#"${val%%[![:space:]]*}"}" # ltrim
			val="${val%%#*}"                     # strip inline comment
			val="${val%"${val##*[![:space:]]}"}" # rtrim (post-strip)
			event="$val"
			;;
		"# matcher:"*)
			val="${line#"# matcher:"}"
			val="${val#"${val%%[![:space:]]*}"}"
			val="${val%%#*}" # strip inline comment
			val="${val%"${val##*[![:space:]]}"}"
			val="${val#\"}"
			val="${val%\"}"
			matcher="$val"
			;;
		"# auto-register:"*)
			val="${line#"# auto-register:"}"
			val="${val#"${val%%[![:space:]]*}"}"
			val="${val%%#*}" # strip inline comment
			val="${val%"${val##*[![:space:]]}"}"
			auto_register="$val"
			;;
		"# enforcement:"*)
			val="${line#"# enforcement:"}"
			val="${val#"${val%%[![:space:]]*}"}" # ltrim
			val="${val%%[[:space:]]*}"           # first word; the — reason is prose
			enforcement="$val"
			;;
		"# timeout:"* | "# on-failure:"*)
			val="${line#*:}"
			val="${val#"${val%%[![:space:]]*}"}" # ltrim
			val="${val%%[[:space:]]*}"           # first word, as above
			val="${val:-(nothing)}"              # or it would read as absent
			case "$line" in
			"# timeout:"*) timeout="$val" ;;
			*) on_failure="$val" ;;
			esac
			;;
		esac
	done <<<"$_header"
	printf '%s\n' "$event" "$matcher" "$auto_register" "$enforcement" "$timeout" "$on_failure"
}

# Validate event is one of the known values. Returns 0 if valid, 1 if not.
# Reads from $EVENT_FRONTMATTER_VALID_EVENTS so adding a 7th event only
# requires editing the variable above (single source of truth).
event_frontmatter_event_valid() {
	local event="$1"
	[[ "|$EVENT_FRONTMATTER_VALID_EVENTS|" == *"|$event|"* ]]
}

# (#2720) `# timeout:` is whole seconds, no more than Claude Code's own default
# of 600: a hook holds up the call, the prompt or the end of the turn.
event_frontmatter_timeout_valid() {
	case "$1" in
	"" | 0* | *[!0-9]* | ????*) return 1 ;;
	esac
	[ "$1" -le 600 ]
}

# (#2720) `# on-failure:` knows one word. Without the line a hook that crashes or
# runs out of time lets the call through. After Stop and SubagentStop there is
# nothing to block, and Claude Code ignores the setting there.
event_frontmatter_on_failure_valid() {
	[ "$1" = "block" ] || return 1
	case "$2" in Stop | SubagentStop) return 1 ;; esac
}

# #2547: events whose hooks must carry the enforce-vs-inform
# classification. Same pipe-alternation idiom as the sibling constants —
# extending the requirement to another event is a one-file edit here, not
# a string-literal hunt across gate + audit (phase1 r3 code-reviewer).
# Named as a REQUIREMENT, not a state (phase1 r4: "classified" read as
# "has been classified", pre-empting the per-hook predicate's name).
# PostToolUseFailure (#2697) runs after the call just as PostToolUse does, so
# its hooks can block nothing either and classify the same way.
EVENT_FRONTMATTER_ENFORCEMENT_REQUIRED_EVENTS="PostToolUse|PostToolUseFailure"

event_frontmatter_enforcement_required() {
	local event="$1"
	# Guard the argument DOMAIN (phase1 r9 code-reviewer): three siblings
	# share the enforcement prefix with three argument kinds, and a
	# mis-wired hook-path argument would return a quiet permissive "not
	# required". A non-event is a caller bug — loud, not no.
	if ! event_frontmatter_event_valid "$event"; then
		echo "event_frontmatter_enforcement_required: not an event name: '$event' (caller bug — expected one of $EVENT_FRONTMATTER_VALID_EVENTS)" >&2
		return 1
	fi
	[[ "|$EVENT_FRONTMATTER_ENFORCEMENT_REQUIRED_EVENTS|" == *"|$event|"* ]]
}

# #2547: validate a raw enforcement value against the CLOSED vocabulary —
# a typo like "advisory" must read as unclassified, never silently pass
# (phase1 r2 pr-test-analyzer). Mirrors event_frontmatter_event_valid:
# parse extracts raw, a predicate judges (phase1 r3 code-reviewer — the
# accessor previously fused extract+judge, so no caller could distinguish
# "invalid value" from "missing").
event_frontmatter_enforcement_valid() {
	case "$1" in
	enforce | inform) return 0 ;;
	*) return 1 ;;
	esac
}

# #2547: the MEANING half of the enforce label — which mechanisms count as
# "routes its failures". A hook routes iff a NON-comment line invokes
# hook_ack_append (the universal sentinel) or emits a decision:block JSON
# response. Lives in the lib (phase1 r5 code-reviewer: the vocabulary's
# label half was SSOT here while its meaning sat in a test regex with a
# prose mirror in the gate's error text — nothing caught divergence).
# Known limitation, deliberate: the call must be visible in the hook file
# itself; hoisting an ack wrapper into _lib later turns the audit RED
# loudly, and the contract gets taught the new shape in the same PR.
event_frontmatter_hook_routes() {
	grep -qE '^[^#]*(hook_ack_append|"decision"[[:space:]]*:[[:space:]]*"block")' "$1"
}

# Convenience composition for callers wanting the validated value in one
# call (today: the by-name pin test; the intended #2566 installer-migration
# consumers): emits enforce|inform. Failure modes (phase1 r8: enumerate
# them ALL, and split policy from I/O per the repo's rc-1-vs-2 lib
# convention — resolve-plugin-helper.sh's "hard error must not mask as
# benign not-found"):
#   rc 1 — directive absent OR value out of vocabulary (policy verdict)
#   rc 2 — parse/I-O failure, named loudly on stderr (NOT a verdict)
# Callers already holding parse output should read its 4th line + the
# predicate instead of re-reading the header. Reads parse output
# line-by-line per the header contract.
event_frontmatter_enforcement() {
	local hook="$1" _parse_out val
	_parse_out=$(event_frontmatter_parse "$hook") || {
		# phase1 r7 silent-failure-hunter: a bare rc laundered an I/O
		# failure into an "unclassified" policy verdict. Loud + rc 2 —
		# every classification-pipeline consumer is loud (the SessionStart
		# wiring checker's 2>/dev/null skip is its documented fail-soft
		# advisory exception, phase1 r8 comment-analyzer).
		echo "event_frontmatter_enforcement: PARSE FAILURE: $hook (unreadable?)" >&2
		return 2
	}
	{
		read -r _
		read -r _
		read -r _
		read -r val
	} <<<"$_parse_out"
	event_frontmatter_enforcement_valid "$val" || return 1
	printf '%s\n' "$val"
}

# #2547: ONE definition of "the registered hooks of a directory" — skip
# helper basenames, parse, honor the auto-register:false opt-out. Emits
# one TAB-separated record per hook: path<TAB>event<TAB>enforcement(raw)
# — carrying the parsed fields so consumers do not re-parse per hook
# (phase1 r4: the audit paid three parses per hook, and its re-parse
# guard was dead — a pipeline swallowed the rc, the exact silent shrink
# this emitter's contract forbids). install-hooks.sh and
# check-hook-ack-wiring.sh still carry sibling copies with
# installer-specific extras (executable preflight) — migrating them onto
# this emitter is tracked in epic #2566 rather than risked mid-PR. A
# parse failure is LOUD + rc 1: a shrunken universe must never read as a
# clean one (phase1 r2/r3).
# RECORD CONTRACT (phase1 r6 code-reviewer): tab-separated deliberately —
# the parse function's one-line-per-field rationale (leading-empty
# collapse under IFS=tab) is dodged here by POSITION, not by luck: path
# is never empty and event is [ -n ]-guarded, so ONLY the trailing field
# may be empty. Any new field MUST be appended LAST; inserting one
# mid-record silently shifts every consumer's columns.
event_frontmatter_registered_hooks() {
	local dir="$1" f base _parse_out event auto enforcement
	if [ ! -d "$dir" ] || [ ! -r "$dir" ] || [ ! -x "$dir" ]; then
		# phase1 r6+r7+r8 (each verified): missing, unreadable, and
		# unsearchable dirs each read as rc 0 + empty — the maximal
		# shrunken universe passing as clean. The attribute list kept
		# accreting one axis per round (r8 code-reviewer), so the
		# STRUCTURAL closure lives below: a glob-expanded name that cannot
		# be stat'd refuses loudly, whatever the cause. This preflight
		# remains for the clearer early message.
		echo "event_frontmatter_registered_hooks: NOT A READABLE DIRECTORY: $dir — refusing an empty universe" >&2
		return 1
	fi
	for f in "$dir"/*.sh; do
		if [ ! -e "$f" ]; then
			# The one benign case: an empty dir leaves the glob literal.
			# Anything else — a dangling symlink, a name stat blocked by a
			# permission axis the preflight missed — is a per-file shrink
			# and refuses loudly (phase1 r8: '[ -e ] || continue' carried
			# two incompatible meanings; SFH reproduced a dangling *.sh
			# symlink silently vanishing from the honesty audits).
			[ "$f" = "$dir/*.sh" ] && continue
			echo "event_frontmatter_registered_hooks: CANNOT STAT: $f (dangling symlink? blocked axis?) — refusing a shrunken universe" >&2
			return 1
		fi
		event_frontmatter_skip_basename "${f##*/}" && continue # param expansion per the no-fork convention
		if ! _parse_out=$(event_frontmatter_parse "$f"); then
			echo "event_frontmatter_registered_hooks: PARSE FAILURE: $f (unreadable?) — refusing a shrunken universe" >&2
			return 1
		fi
		{
			read -r event
			read -r _
			read -r auto
			read -r enforcement
		} <<<"$_parse_out"
		[ "$auto" = "false" ] && continue
		[ -n "$event" ] && printf '%s\t%s\t%s\n' "$f" "$event" "$enforcement"
	done
	return 0
}

# Events that don't accept a matcher per Claude Code spec — passing a matcher
# anyway gets silently ignored, masking typos. Listed here so the validator
# can enforce "empty matcher" for these. Other events (PreToolUse, etc.)
# require a non-empty matcher; specific-value validation (Bash vs Bas) defers
# to Claude Code itself since the valid set is tool-namespace-extensible.
EVENT_FRONTMATTER_MATCHERLESS_EVENTS="UserPromptSubmit|Stop|PostToolBatch"

# Validate matcher is appropriate for the event. Returns 0 if OK, 1 if not.
#   - Matcherless events (UserPromptSubmit, Stop): matcher MUST be empty.
#     Setting one is a typo that Claude Code silently ignores.
#   - Matcher-supporting events: matcher MAY be empty (= match all per
#     Claude Code spec) or specific. Specific-value validation (Bash vs
#     Bas) defers to Claude Code itself since the valid set is
#     tool-namespace-extensible.
event_frontmatter_matcher_valid() {
	local event="$1" matcher="$2"
	if [[ "|$EVENT_FRONTMATTER_MATCHERLESS_EVENTS|" == *"|$event|"* ]]; then
		[ -z "$matcher" ]
	else
		return 0 # liberal — Claude Code's matcher syntax is the SSOT
	fi
}
