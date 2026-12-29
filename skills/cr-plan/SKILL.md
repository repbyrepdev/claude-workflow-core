---
name: cr-plan
description: Trigger CodeRabbit Issue Planner on a GitHub issue OR parse a CR-generated plan and auto-create epic+sub-issues. Use when an issue needs structured implementation planning before work begins.
---

# CodeRabbit Plan Skill

Drives the issue → plan → epic+subs flow programmatically using CodeRabbit's Issue Planner + our `github-epic-creation` skill for the linkage CR doesn't natively do.

## Two subcommands

### `trigger <issue-num>`

Apply `plan-me` label + post `@coderabbitai plan` comment on the issue. CR posts a structured plan comment within 5-10 min. Label add is idempotent; comment is skipped when `plan-me` already present (retry-safe — prevents duplicate planner runs). An issue with `no-plan`, and one that has a parent, is refused: a sub-issue's epic is its plan.

```bash
.claude/skills/cr-plan/run.sh trigger 712
```

### `parse <issue-num>`

Read the CR plan comment from the issue, extract the `## Phases` OR `## Implementation Steps` section (CR's actual emitted format uses `Implementation Steps`; the older `Phases` form is also accepted for backward compatibility — see #788), invoke `github-epic-creation` skill to create epic + sub-issues per phase. Sub-issues are linked via GraphQL `addSubIssue` (CR doesn't do this — fills the gap). After parse, GitHub shows progress bar on the parent epic.

```bash
APPROVE=1 .claude/skills/cr-plan/run.sh parse 712
```

`APPROVE=1` is required (mirrors github-issue-creation skill's non-interactive guard).

## Flow

1. Operator (or ai-triage / CR Enrichment) labels issue `plan-me`
2. CR Issue Planner auto-plans → posts plan comment with `Implementation Steps` (or `Phases`) section
3. Operator runs `cr-plan parse <N>` → reads plan → creates epic + sub-issues with GraphQL linkage
4. GitHub native sub-issue progress bar appears on parent epic
5. Operator works subs → each merge closes sub → `auto-close-parent.yml` closes epic when all subs close

In a repository that has `.github/label-rules.yml` (v0.38.0 #2737), `parse`
hands the source issue's labels on to the epic, one of every group, its type
among them, and the kind that names that type to every sub-issue: the epic
tool needs them there. An epic that `parse` makes therefore has its source
issue's type, not the one of the kind `epic`. A source issue that breaks those
rules itself is refused, so label it first.

## Defensive fallback

CR's plan markdown structure isn't formally spec'd in their docs. The parser accepts either `## Implementation Steps` (CR's current emitted form) or `## Phases` (older form) as the section heading, with `### Phase N:` / `**Phase N:**` entries as the primary form and a numbered-list (`1. ...`) fallback. If structure differs from expectation:
- Skill prints the full plan
- Surfaces "operator: copy phase headings + invoke github-epic-creation manually"
- Exits rc=2 (fail loud, no half-baked epic created)

## Why not let CR do it all?

CR provides the AI plan generation — strong context awareness via issue history, related items, web search. CR does NOT do GitHub sub-issue linkage (`addSubIssue` GraphQL mutation). Our `github-epic-creation` skill fills that gap. Combined: AI planning from CR + structural linkage from us = full automation.

## Required tools

- `gh` (GitHub CLI) — authed
- `jq` — JSON parsing
- `.claude/skills/github-epic-creation/run.sh` — for the actual epic+subs creation

## Relationship to ship-pr-cycle (#24)

The two do not call each other. cr-plan turns an issue into an epic with subs,
before there is a branch; ship-pr-cycle takes a finished branch to its merge.
Starting cr-plan stays a decision of the operator (v0.8.6 #24): labels, boards
and conventions differ between repositories, and ship-pr-cycle has no use for
the plan.

1. Issue filed (operator OR ai-triage) → optionally `plan-me` labeled.
2. CR Issue Planner posts a plan comment (~5-10min after the label).
3. **Operator runs `cr-plan parse <N>`** → epic + subs created.
4. Operator picks a sub, runs `gh issue edit <sub> --add-assignee @me`, and
   branches off `feat/v0.X/<sub>-…`.
5. Work is committed → ship-pr-cycle takes over.

## Auto-continue

- **`trigger` applied plan-me** → wait ~5-10min for the CR Issue Planner to post its plan comment; do not parse before it lands.
- **`parse` created the epic + subs** → report the new numbers; do NOT auto-start work. Operator picks a sub, assigns `@me`, branches `feat/vX.Y/<sub>-…` → ship-pr-cycle takes over once the work is committed.
- **`parse` hit malformed plan markdown (rc=2)** → surface the defensive-fallback reason; re-run `trigger` or clean up the plan comment.
