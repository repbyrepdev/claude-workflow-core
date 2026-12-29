#!/bin/bash
set -euo pipefail
# v4.28-W5 (#712): cr-plan skill wrapper.
# Drives CodeRabbit Issue Planner → epic + sub-issues automation.
#
# Subcommands:
#   trigger <issue-num>    Apply plan-me label + post @coderabbitai plan comment.
#   parse <issue-num>      Read CR plan comment, extract Implementation Steps
#                          (or older Phases form), invoke github-epic-creation
#                          skill to create epic+subs with GraphQL sub-issue
#                          linkage. (#788: dual-heading support after dogfood
#                          showed CR emits Implementation Steps, not Phases.)
#
# Why a separate skill: CR Issue Planner generates plans (AI, posts as
# comment) but does NOT create sub-issues or link them. Our existing
# github-epic-creation skill creates parent + N subs + links via
# `addSubIssue` GraphQL mutation. cr-plan parse stitches them together.
#
# Required env:
#   APPROVE=1              (parse subcommand only — non-interactive guard,
#                          mirrors github-issue-creation skill)
#
# Required tools:
#   gh (authed), jq, .claude/skills/github-epic-creation/run.sh

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
# v0.6.7 (#15): REPO_ROOT via git rev-parse (consumer or plugin-cache OK).
REPO_ROOT=$(git rev-parse --show-toplevel 2>/dev/null || { cd "$SCRIPT_DIR/../../.." && pwd; })
# EPIC_SKILL: prefer consumer copy, fall back to sibling in plugin cache.
# Both layouts colocate this skill under <root>/skills/github-epic-creation/.
if [ -n "${EPIC_SKILL:-}" ]; then
	: # env override (bats stub) wins
elif [ -x "$REPO_ROOT/.claude/skills/github-epic-creation/run.sh" ]; then
	EPIC_SKILL="$REPO_ROOT/.claude/skills/github-epic-creation/run.sh"
elif [ -x "$SCRIPT_DIR/../github-epic-creation/run.sh" ]; then
	EPIC_SKILL="$SCRIPT_DIR/../github-epic-creation/run.sh"
else
	echo "cr-plan: github-epic-creation/run.sh not found (consumer .claude/ or plugin sibling)" >&2
	exit 2
fi

# SKILL_WRAPPER=1 lets nested gh/git calls pass skill-bypass-guard.sh.
export SKILL_WRAPPER=1

# (#2737) A repository's own label rules, when it has them. A consumer copy
# of this skill from before v0.38.0 has no such library beside it.
if [ -r "$SCRIPT_DIR/../../_lib/label-rules.sh" ]; then
	# shellcheck source=../../_lib/label-rules.sh
	source "$SCRIPT_DIR/../../_lib/label-rules.sh"
fi

usage() {
	cat <<'EOF'
Usage:
  cr-plan trigger <issue-num>
  cr-plan parse <issue-num>

Subcommands:
  trigger    Apply plan-me label + post @coderabbitai plan when needed.
             Safe to retry: skips the comment if plan-me is already
             present (label add is naturally idempotent).
  parse      Read CR plan comment from issue, extract Implementation
             Steps (or older Phases) section, create epic + sub-issues
             via github-epic-creation skill.
             Requires APPROVE=1 (non-interactive guard).

Env:
  APPROVE=1  Required for `parse` (mirrors github-issue-creation).
EOF
}

cmd="${1:-}"
issue="${2:-}"

if [ "$cmd" = "--help" ] || [ "$cmd" = "-h" ]; then
	usage
	exit 0
fi

if [ -z "$cmd" ] || [ -z "$issue" ] || ! [[ $issue =~ ^[1-9][0-9]*$ ]]; then
	usage >&2
	exit 2
fi

command -v gh >/dev/null 2>&1 || {
	echo "cr-plan: ERROR: gh CLI not on PATH" >&2
	exit 2
}
command -v jq >/dev/null 2>&1 || {
	echo "cr-plan: ERROR: jq not on PATH" >&2
	exit 2
}

issue_err=$(mktemp -t cr-plan-issue-err.XXXXXX) || {
	echo "cr-plan: ERROR: mktemp failed while preparing gh stderr capture" >&2
	exit 2
}
# Single combined EXIT trap covers both issue_err (set now) and tmpdir
# (set later in parse path, empty otherwise). Both cleanups must run on
# every exit path so a subsequent trap below would replace this one and
# leak issue_err — instead, both targets share this trap from the start.
tmpdir=""
trap '[ -n "${tmpdir:-}" ] && rm -rf "${tmpdir}"; rm -f "${issue_err:-}"' EXIT
issue_json=$(gh issue view "$issue" --json number,labels,title,state,body 2>"$issue_err") || {
	echo "cr-plan: ERROR: cannot resolve issue #$issue (doesn't exist or auth issue):" >&2
	cat "$issue_err" >&2
	exit 2
}

# Never plan or decompose a sub-issue: its epic is the plan it belongs to, so a
# plan of its own makes an epic under an epic (#2719).
# (`gh issue view` knows a parent only since 2.94.0; the API always does.)
parent=$(gh api "repos/{owner}/{repo}/issues/$issue" --jq '.parent_issue_url // empty' 2>"$issue_err") || {
	echo "cr-plan: ERROR: cannot tell whether issue #$issue is a sub-issue:" >&2
	cat "$issue_err" >&2
	exit 2
}
if [ -n "$parent" ]; then
	echo "cr-plan: ERROR: issue #$issue is a sub-issue — its epic is the plan, so it gets none of its own (#2719)" >&2
	exit 2
fi

case "$cmd" in
trigger)
	# Skip only on operator opt-out (no-plan). plan-me being already present is
	# the common ai-triage auto-applied path — still apply the label idempotently,
	# but ONLY post the @coderabbitai plan comment when plan-me was newly added
	# (retry-safety: re-running trigger on already-planned issues would otherwise
	# spam duplicate planner runs).
	if echo "$issue_json" | jq -e '.labels[] | select(.name == "no-plan")' >/dev/null 2>&1; then
		echo "cr-plan: issue #$issue has no-plan label — operator opted out, skipping" >&2
		exit 2
	fi
	had_plan_me=0
	if echo "$issue_json" | jq -e '.labels[] | select(.name == "plan-me")' >/dev/null 2>&1; then
		had_plan_me=1
	fi
	# Idempotent label add — gh issue edit --add-label is a no-op if already present.
	gh issue edit "$issue" --add-label "plan-me" >/dev/null || {
		echo "cr-plan: ERROR: gh issue edit --add-label plan-me failed for #$issue" >&2
		exit 2
	}
	comment_status="skipped (plan-me already present; CR planner already triggered)"
	if [ "$had_plan_me" -eq 0 ]; then
		gh issue comment "$issue" --body "@coderabbitai plan" >/dev/null || {
			echo "cr-plan: ERROR: gh issue comment failed for #$issue" >&2
			exit 2
		}
		comment_status="@coderabbitai plan posted"
	fi
	cat <<EOF
✓ cr-plan trigger applied to issue #$issue
  - Label: plan-me added (or already present)
  - Comment: $comment_status

CR will post a structured plan comment in 5-10 min. When ready:
  - Review plan: gh issue view $issue --comments
  - Auto-create epic+subs: APPROVE=1 .claude/skills/cr-plan/run.sh parse $issue
EOF
	;;
parse)
	if [ "${APPROVE:-0}" != "1" ]; then
		echo "cr-plan: parse refuses without APPROVE=1 (non-interactive guard)" >&2
		echo "  Re-run: APPROVE=1 cr-plan parse $issue" >&2
		exit 2
	fi
	if ! echo "$issue_json" | jq -e '.labels[] | select(.name == "plan-me")' >/dev/null 2>&1; then
		echo "cr-plan: ERROR: issue #$issue lacks plan-me label" >&2
		echo "  Run: cr-plan trigger $issue first" >&2
		exit 2
	fi
	# (2026-08-25 board explosion, p1r1 code-reviewer): these guards
	# must live HERE — the real choke point every entrypoint funnels
	# through (auto-parse-plans poll and the documented direct
	# `APPROVE=1 run.sh parse <N>`). The poll wrapper
	# carries copies as a cheap early skip, but a caller-side-only guard
	# leaves the other door open to the exact recursion this fixes.
	#
	# Never decompose a parse OUTPUT: epics/subs this skill created carry
	# the auto-created markers in their generated bodies (the heredocs
	# ~150 lines below in THIS file — wording drift breaks the drift test
	# in cr-auto-parse-plans.bats). Three levels of scaffolding-of-
	# scaffolding (~30 issues) came through unguarded entrypoints.
	if echo "$issue_json" | jq -e '.body | test("auto-created from CodeRabbit plan|Auto-generated by `?cr-plan parse")' >/dev/null 2>&1; then
		echo "cr-plan: ERROR: issue #$issue is cr-plan SCAFFOLDING (its body carries the auto-created markers) — parse outputs are never parse inputs (2026-08-25 recursion guard)" >&2
		exit 2
	fi
	# Never decompose a non-OPEN source: scaffolding for closed work is
	# work-tracking for work that is already done (#2578 → #2623-#2625).
	if ! echo "$issue_json" | jq -e '.state == "OPEN"' >/dev/null 2>&1; then
		echo "cr-plan: ERROR: issue #$issue is not OPEN — closed/merged sources are never decomposed (2026-08-25 state guard)" >&2
		exit 2
	fi
	if [ ! -x "$EPIC_SKILL" ]; then
		echo "cr-plan: ERROR: github-epic-creation skill missing/not executable: $EPIC_SKILL" >&2
		exit 2
	fi
	# Anchored regex prevents impostor logins (e.g. "not-coderabbit-user") from
	# matching. Accepts: coderabbit, coderabbitai, coderabbit[bot], coderabbitai[bot].
	# NOTE: jq filter intentionally does NOT pre-filter on the plan-section
	# heading (`## Phases` OR `## Implementation Steps`) — that would make
	# the downstream shell validation + diagnostic dump (lines below)
	# unreachable. Filter ONLY by author; let shell validate the section
	# AND emit the full body for troubleshooting if the format drifts.
	# Guard the gh call with stderr capture (same pattern as the issue_json fetch).
	comments_err=$(mktemp -t cr-plan-comments-err.XXXXXX) || {
		echo "cr-plan: ERROR: mktemp failed while preparing comments stderr capture" >&2
		exit 2
	}
	# Extend the combined EXIT trap to also clean up $comments_err.
	# shellcheck disable=SC2064
	trap '[ -n "${tmpdir:-}" ] && rm -rf "${tmpdir}"; rm -f "${issue_err:-}" "${comments_err:-}"' EXIT
	if ! plan_body=$(gh issue view "$issue" --json comments --jq \
		'[.comments[] | select(.author.login | test("^coderabbit(ai)?(\\[bot\\])?$"))] | last.body // empty' \
		2>"$comments_err"); then
		echo "cr-plan: ERROR: failed to fetch CR comments for #$issue:" >&2
		cat "$comments_err" >&2
		exit 2
	fi
	if [ -z "$plan_body" ] || [ "$plan_body" = "null" ]; then
		echo "cr-plan: ERROR: no CR comment found on issue #$issue" >&2
		echo "  Did you run: cr-plan trigger $issue ?" >&2
		echo "  Wait 5-10 min for CR to post the plan." >&2
		exit 2
	fi
	issue_title=$(echo "$issue_json" | jq -r '.title')
	# (#2737) With the repository's own label rules the epic tool needs one
	# label of every group for the epic, and a kind for every sub-issue. They
	# are the source issue's: its labels, and the kind that names its type. A
	# source issue that breaks the rules itself is refused here, before
	# anything is created; one that a script filed (an `automatic` label) is
	# no exception, since its epic would be a piece of work like any other.
	rules_args=()
	rules_sub_kind=""
	epic_area_line="area:infrastructure (default; operator: adjust if scope spans different area — not auto-inherited from source issue #$issue because per-phase scope can diverge from the parent's area label)"
	sub_area_line="area:infrastructure (default; operator: adjust if scope differs — not auto-inherited from source issue #$issue because per-phase scope can diverge from the parent's area label)"
	_lr_rc=1
	if command -v lr_load >/dev/null 2>&1; then
		_lr_rc=0
		lr_load "$REPO_ROOT" || _lr_rc=$?
	fi
	[ "$_lr_rc" -le 1 ] || exit 2
	if [ "$_lr_rc" = "0" ]; then
		src_labels=()
		while IFS= read -r _l; do
			[ -z "$_l" ] || src_labels+=("$_l")
		done < <(echo "$issue_json" | jq -r '.labels[].name')
		_lr_rc=0
		_problems=$(lr_check --strict "${src_labels[@]+"${src_labels[@]}"}") || _lr_rc=$?
		if [ "$_lr_rc" -gt 1 ]; then
			echo "cr-plan: ERROR: .github/label-rules.yml could not be applied to the labels of #$issue" >&2
			exit 2
		fi
		if [ -n "$_problems" ]; then
			echo "cr-plan: ERROR: issue #$issue breaks .github/label-rules.yml itself. Label it first:" >&2
			printf '%s\n' "$_problems" | sed 's/^/  - /' >&2
			exit 2
		fi
		while IFS= read -r _group; do
			[ -n "$_group" ] || continue
			_l=$(lr_in_group "$_group" "${src_labels[@]+"${src_labels[@]}"}" | head -1)
			if [ -z "$_l" ]; then
				echo "cr-plan: ERROR: issue #$issue has no $_group label, so its epic can't get one. Label it first." >&2
				exit 2
			fi
			# The epic gets the label itself, its type too: the epic tool
			# would otherwise take the type from a kind named `epic`, which a
			# rule file need not have.
			rules_args+=(--label "$_l")
			if [ "$_group" = "type" ]; then
				if ! rules_sub_kind=$(lr_kind_for_label "$_l"); then
					echo "cr-plan: ERROR: no kind of .github/label-rules.yml names the type $_l of #$issue (kinds: $(lr_kinds))" >&2
					exit 2
				fi
			fi
			[ "$_group" != "area" ] || epic_area_line="$_l (the area of the source issue #$issue)"
		done < <(lr_groups)
		sub_area_line=$epic_area_line
	fi
	# Accept both '## Phases' and '## Implementation Steps' as the section
	# heading. Discovered via 2026-05-11 dogfood on #781: CR's actual plan
	# format uses 'Implementation Steps'. Keep both for forward-compat.
	if ! grep -qE '^## (Phases|Implementation Steps)[[:space:]]*$' <<<"$plan_body"; then
		echo "cr-plan: ERROR: plan comment on issue #$issue doesn't have a '## Phases' or '## Implementation Steps' section" >&2
		echo "  CR plan structure differs from expected. Full plan body follows:" >&2
		echo "" >&2
		echo "$plan_body" | head -200 >&2
		echo "" >&2
		echo "  Action: copy phase headings manually + invoke github-epic-creation skill directly." >&2
		exit 2
	fi
	# Extract Phases section: enter on FIRST `## Phases` OR `## Implementation
	# Steps`, exit on the next level-1 OR level-2 heading. `### Phase N: …`
	# sub-headings inside the section are kept (level-3 doesn't match the exit
	# patterns). The `done` flag prevents re-entry on duplicate section headings
	# (CR plan comments often embed the raw plan in a metadata chunk at the
	# bottom, producing a second '## Implementation Steps' that would otherwise
	# cause duplicate phase extraction). `next` after entry skips the entry line.
	phases_section=$(echo "$plan_body" | awk '
		/^## (Phases|Implementation Steps)[[:space:]]*$/ && !done { in_phases=1; done=1; next }
		in_phases && /^# / { in_phases=0 }
		in_phases && /^## / { in_phases=0 }
		in_phases { print }
	')
	if [ -z "$phases_section" ]; then
		echo "cr-plan: ERROR: '## Phases' / '## Implementation Steps' section was empty on issue #$issue" >&2
		exit 2
	fi
	# Primary: `### Phase N: …` / `**Phase N: …**` form. `|| true` keeps
	# pipefail/set-e from aborting on the no-match case so the fallback runs.
	# raw_count below detects oversized plans; truncation to PHASE_MAX is
	# applied unconditionally and warns when the raw count exceeds it.
	PHASE_MAX="${PHASE_MAX:-10}"
	# `phase_form` records WHICH heading shape matched, so the body splitter
	# below can use the same one. Applying both unconditionally split on
	# numbered lines INSIDE a phase body — a plan whose tasks read "1. Run
	# …" produced phantom phases after the real ones.
	phase_form="heading"
	# The strip below uses `[:[:space:]]*` — a RUN of colons and spaces, not
	# `:?[[:space:]]*`. With the single optional colon, `### Phase 1: :`
	# reduced to a title of ":" — non-empty, so the loop advanced its index —
	# while the awk splitter refused the line outright. Desync again, one
	# character wide. The two sides now agree that a heading whose title is
	# nothing but punctuation is not a phase.
	phase_titles_raw=$({ echo "$phases_section" | grep -oE '^(###+|[*]{2})[[:space:]]*Phase[[:space:]]+[0-9]+:?[[:space:]]*[^*#]+' |
		sed -E 's/^[#*[:space:]]+Phase[[:space:]]+[0-9]+[:[:space:]]*//' |
		sed -E 's/[*[:space:]]+$//'; } || true)
	if [ -z "$phase_titles_raw" ]; then
		# Fallback: `1. Foo\n2. Bar` numbered-list form.
		phase_form="numbered"
		phase_titles_raw=$({ echo "$phases_section" | grep -oE '^[0-9]+\.[[:space:]]+[^[:space:]].*' |
			sed -E 's/^[0-9]+\.[[:space:]]+//'; } || true)
	fi
	if [ -z "$phase_titles_raw" ]; then
		echo "cr-plan: ERROR: couldn't extract phase titles from Phases / Implementation Steps section on #$issue" >&2
		echo "  Section content (first 50 lines):" >&2
		echo "$phases_section" | head -50 >&2
		echo "" >&2
		echo "  Action: copy phase headings manually + invoke github-epic-creation skill directly." >&2
		exit 2
	fi
	raw_count=$(echo "$phase_titles_raw" | wc -l | tr -d ' ')
	phase_titles=$(echo "$phase_titles_raw" | head -n "$PHASE_MAX")

	# The phase BODY, not just its heading (#2556). Every sub-issue used to
	# carry only the phase title plus "see the parent's CR plan comment" —
	# so #2556 was titled "Registration, operator toggle, tests, and docs",
	# four deliverables, and its body described none of them. A tracker entry
	# you cannot work from, review for completeness, or judge done against
	# without opening a different issue's comment thread.
	#
	# The CR plan comment stays the authority and is still cited; this copies
	# the per-phase task list ALONGSIDE that citation so the sub-issue stands
	# on its own. Written to a temp dir, one file per phase, indexed to match
	# the title order.
	phase_bodies_dir=$(mktemp -d -t cr-plan-bodies.XXXXXX) || {
		echo "cr-plan: ERROR: mktemp for phase bodies failed" >&2
		exit 2
	}
	# Join the combined EXIT trap. Left out, every parse leaves the extracted
	# plan text in /tmp indefinitely — user-private at 0700, but unbounded.
	trap '[ -n "${tmpdir:-}" ] && rm -rf "${tmpdir}"; [ -n "${phase_bodies_dir:-}" ] && rm -rf "${phase_bodies_dir}"; rm -f "${issue_err:-}" "${comments_err:-}"' EXIT
	printf '%s\n' "$phases_section" | awk -v outdir="$phase_bodies_dir" -v form="$phase_form" '
		# Splits on the SAME heading shape the titles came from. Matching both
		# forms at once split on numbered lines INSIDE a phase body, inventing
		# phases after the real ones — verified against the #2551 plan, whose
		# task lists contain numbered steps.
		# The heading test must accept EXACTLY what the title grep above
		# accepted. It used to be looser — it took a bare `### Phase 2`
		# where the grep requires trailing title text (`[^*#]+`) — so on a
		# plan containing one untitled phase the awk index advanced where
		# the title list did not, and EVERY LATER BODY was copied into the
		# wrong sub-issue. Not an empty body: the WRONG phase body, under a
		# title that does not describe it. Two regexes that must agree, in
		# two languages, is the standing hazard here.
		# The trailing class excludes the COLON as well as * and #. The first
		# attempt at this fix used [^*#[:space:]] and was still wrong, because
		# `:?` can match nothing and let the colon ITSELF satisfy the class —
		# so `### Phase 1: **Library**` counted as a heading here while the
		# title side reduced it to an empty string and skipped it. One
		# untitled bold phase and every later body shifted by one. Found by
		# the test, not by reading the regex.
		# (No apostrophes in this block: it lives inside a single-quoted
		# awk program, and one would terminate it.)
		{
			is_head = (form == "heading") \
				? ($0 ~ /^(###+|\*\*)[[:space:]]*Phase[[:space:]]+[0-9]+[:[:space:]]*[^*#:[:space:]]/) \
				: ($0 ~ /^[0-9]+\.[[:space:]]+[^[:space:]]/)
		}
		is_head { idx++; file = sprintf("%s/%02d.md", outdir, idx); next }
		# A Phase marker the heading test REJECTED still ends the phase above
		# it. Leaving file unchanged meant an untitled `### Phase 2` and every
		# task under it were appended to Phase 1 — so the first sub-issue
		# carried a stray heading and a second phase worth of tasks, which is
		# the same misattribution as the index desync wearing a different hat.
		# Clearing file drops that span instead: it belongs to a phase with no
		# title, and there is no sub-issue for it to go to.
		# GATED ON form == "heading". Unqualified, this rule also ran for
		# numbered-form plans, where a literal `### Phase 2` inside a task
		# body is just text — it would clear file and silently drop the rest
		# of that body until the next numbered item. The reset only makes
		# sense for the form whose phases these markers actually delimit.
		form == "heading" && /^(###+|\*\*)[[:space:]]*Phase[[:space:]]+[0-9]+/ { file = ""; next }
		idx > 0 && file != "" { print >> file }
	' 2>/dev/null || true
	if [ "$raw_count" -gt "$PHASE_MAX" ]; then
		echo "cr-plan: WARN: CR plan has $raw_count phase(s); truncated to first $PHASE_MAX." >&2
		echo "  Manually split the epic into multiple sets if needed (phases ${PHASE_MAX}+ dropped)." >&2
	fi
	echo "cr-plan: parsed $(echo "$phase_titles" | wc -l | tr -d ' ') phase(s) from CR plan on #$issue:"
	# shellcheck disable=SC2001  # per-LINE prefix on a multiline var — parameter expansion cannot do this cleanly
	echo "$phase_titles" | sed 's/^/  - /'
	echo ""
	tmpdir=$(mktemp -d -t cr-plan.XXXXXX) || {
		echo "cr-plan: ERROR: mktemp -d failed (TMPDIR unwritable?)" >&2
		exit 2
	}
	# tmpdir cleanup is handled by the combined EXIT trap set near the top
	# (which also removes $issue_err); no separate trap here would only
	# overwrite that trap and leak issue_err.
	epic_body_file="$tmpdir/epic-body.md"
	# Epic body must satisfy .github/ISSUE_TEMPLATE/epic.yml (7 required
	# sections: Area, Goal, Scope, Sub-issues, Acceptance criteria,
	# Rollout plan, Rollback plan). Sections are populated with concrete
	# context derived from the source issue + CR plan; operator can edit
	# post-creation to refine wording.
	cat >"$epic_body_file" <<EOF
Epic auto-created from CodeRabbit plan on issue #$issue.

## Area

$epic_area_line

## Goal

Implement the CodeRabbit plan for #$issue by decomposing the work into linked sub-issues. See parent issue + CR plan comment for the WHY and acceptance specifics.

## Scope

In-scope: each phase below becomes a tracked sub-issue with its own implementation + tests.
Out of scope: anything not enumerated in the CR plan's phases (file follow-up issues if discovered mid-implementation).

## Sub-issues

(GitHub renders the sub-issue checklist + progress bar from the addSubIssue GraphQL linkage that github-epic-creation establishes; no body-side checklist is generated by this skill — \`gh issue view\` will show the sub-issues panel automatically)

## Acceptance criteria

- Each sub-issue completes its phase per the CR plan + lands a merged PR
- This epic auto-closes when all sub-issues close (via auto-close-parent.yml)
- Source issue #$issue closes when the implementation lands

## Rollout plan

Sequential per phase order — phase N+1 depends on phase N. Each sub-issue follows the standard ship-pr-cycle (branch → build → test → CR review → merge).

## Rollback plan

Each phase merges as an independent commit. \`git revert <sha>\` per phase. The CR plan + this epic body remain as the design record.

## Phases (from CR plan)

$phases_section

---

Original issue: #$issue
CR plan comment: \`gh issue view $issue --comments\`
EOF
	# v4.30 (#779 PR1): pass --parent $issue so the created epic is linked
	# AS A SUB-ISSUE of the source issue. Without this, the source-issue →
	# epic edge is text-only ("auto-created from CodeRabbit plan on issue
	# #$issue") and auto-close-parent.sh can't cascade source closure when
	# the epic closes — see #807 + #785/#781 retrofit precedent.
	# (2026-08-25 upstream trim): stamp every output with auto:cr-plan —
	# ai-triage's existing "skip any auto:* label" rule then mechanically
	# excludes scaffolding from plan-me labeling (and CR from spending a
	# plan comment on it) before the parse guards would refuse it anyway.
	skill_args=(--title "EPIC: $issue_title (#$issue)" --body-file "$epic_body_file" --parent "$issue" --ensure-label "auto:cr-plan" "${rules_args[@]+"${rules_args[@]}"}")
	idx=0
	while IFS= read -r ptitle; do
		[ -z "$ptitle" ] && continue
		idx=$((idx + 1))
		# Index prefix prevents silent overwrite when two phases share the first
		# 40 normalized chars (head -c truncation) and would collide on filename.
		sub_slug=$(echo "$ptitle" | tr -c 'A-Za-z0-9' '-' | sed -E 's/-+/-/g;s/^-|-$//g' | head -c 40)
		sub_body_file="$tmpdir/sub-$(printf '%02d' "$idx")-${sub_slug}.md"
		# Sub-issue body covers Area + Description + Context. The task
		# template requires Parent epic; github-epic-creation establishes
		# the parent linkage via the addSubIssue GraphQL mutation, so the
		# body-side `## Parent epic` section is satisfied by that linkage
		# (gh issue view shows the parent regardless of body markdown).
		cat >"$sub_body_file" <<SUBEOF
Sub-issue auto-created from CodeRabbit plan on epic for #$issue.

## Area

$sub_area_line

## Description

Phase: **$ptitle**

Implements this phase of the CodeRabbit plan for #$issue.

$(
			_pb="$phase_bodies_dir/$(printf '%02d' "$idx").md"
			if [ -s "$_pb" ]; then
				printf '### Tasks (copied from the CR plan)\n\n'
				# `@name` is wrapped in backticks on the way through. The
				# plan is CR-authored but CR generates it FROM the source
				# issue text, so an @mention written by whoever filed that
				# issue would otherwise be replayed here — notifying that
				# person once per sub-issue this skill creates, from an
				# issue they never opened. Backticks keep the text readable
				# and stop GitHub resolving it. No shell risk either way:
				# bash does not re-scan substitution output (verified), so
				# this is about GitHub's parser, not the shell.
				sed -E 's/(^|[^A-Za-z0-9`_-])@([A-Za-z0-9][A-Za-z0-9-]*)/\1`@\2`/g' "$_pb"
				printf '\nThe CR plan comment on #%s remains the authority — `gh issue view %s --comments`. This copy exists so the sub-issue can be worked from, reviewed for completeness, and judged done without opening another thread.\n' "$issue" "$issue"
			else
				printf 'See parent epic + CR plan comment (`gh issue view %s --comments`) for the WHY and acceptance specifics.\n\n_(The per-phase task list could not be extracted from the plan; the comment is the only source.)_\n' "$issue"
			fi
		)

## Context

Auto-generated by \`cr-plan parse $issue\`. Refer to parent epic for sequencing.
SUBEOF
		skill_args+=(--sub-title "$ptitle" --sub-body-file "$sub_body_file")
		[ -z "$rules_sub_kind" ] || skill_args+=(--sub-type "$rules_sub_kind")
	done <<<"$phase_titles"
	echo "cr-plan: invoking github-epic-creation skill..."
	APPROVE=1 "$EPIC_SKILL" "${skill_args[@]}"
	;;
*)
	echo "cr-plan: ERROR: unknown subcommand '$cmd'" >&2
	usage >&2
	exit 2
	;;
esac
