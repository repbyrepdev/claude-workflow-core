---
name: github-pr-creation
description: Creates GitHub Pull Requests with automated validation and task tracking. Use when user wants to create PR, open pull request, submit for review, or check if ready for PR. Analyzes commits, validates task completion, generates Conventional Commits title and description, suggests labels. NOTE - for merging existing PRs, use github-pr-merge instead.
---

# GitHub PR creation

Creates Pull Requests with task validation, test execution, and Conventional Commits formatting.

## Preferred entry point (v4.20 #519): `run.sh` wrapper

Invoke `.claude/skills/github-pr-creation/run.sh` for the full flow
(body-template + auto-milestone + area-label passthrough + `gh pr create`)
in one call. Sets `SKILL_WRAPPER=1` so skill-bypass-guard allows the call.

```bash
# v4.28-W3-CD #745: Copilot-default — body-file is optional now.
.claude/skills/github-pr-creation/run.sh \
  --title "…" \
  [--body-file /tmp/pr-body.md] \
  [--label …] [--milestone vX.Y] [--base main] [--draft] \
  [--no-copilot]
```

### Copilot-default body (v4.28-W3-CD #745)

When `--body-file` is omitted, the wrapper auto-drafts the PR body via
Copilot free-tier (gpt-4.1 / gpt-5-mini / gpt-4o, 0× premium multiplier
on Enterprise seats). Mirrors the pattern from `git-commit` (#743).

```bash
# Default — wrapper auto-drafts body from branch diff:
.claude/skills/github-pr-creation/run.sh --title "feat(scope): subject"

# Explicit body overrides the draft:
.claude/skills/github-pr-creation/run.sh --title "…" --body-file body.md

# Opt-out per-invocation (must supply --body-file):
.claude/skills/github-pr-creation/run.sh --title "…" --no-copilot --body-file body.md

# Opt-out via env (useful for trusted-edit flows):
COPILOT_DRAFT_OFF=1 .claude/skills/github-pr-creation/run.sh --title "…" --body-file body.md
```

**Behavior:**
- Default (no `--body-file` + Copilot helper present): wrapper drafts body, runs `pr-lint-check.sh` preflight, then asks for create approval
- Explicit `--body-file`: precedence over draft, no Copilot call
- `--no-copilot` or `COPILOT_DRAFT_OFF=1` + no body-file: refuses with rc=2
- Copilot helper missing or returns empty: refuses with rc=3 (distinct from rc=2)
- Copilot draft fails pr-lint preflight: refuses with rc=4 (operator-supplied bodies stay rc=2 — same UX as before)

The pre-create lint runs BEFORE the approval prompt so a broken body
refuses upfront without bothering the operator.

The inline flow below is the **pre-v4.20 manual path**, preserved as a
fallback when the wrapper doesn't fit the use case. Prefer the wrapper.

## Current state

!`git rev-parse --abbrev-ref HEAD 2>/dev/null`
!`git log @{u}..HEAD --oneline 2>/dev/null || echo "(no upstream tracking)"`

## Core workflow

### Pipeline awareness

When you push and create a PR, this automated pipeline fires:
1. **Pre-commit framework** (local, before commit): yamllint, shellcheck, shfmt, gitleaks, actionlint, hadolint — configured in `.pre-commit-config.yaml`
2. **Claude Code hooks** (local, after edits): auto-lint yaml/shell/actions — configured in `.claude/settings.json`
3. **GitHub Actions** (server, on PR push):
   - `validate` — compose/YAML/script syntax check (REQUIRED for merge)
   - `gitleaks` — secret scan with `.gitleaks.toml` allowlist (REQUIRED)
   - `pr-lint` — single job (v4.3.E consolidation) with 3 sequential steps: area label present · `Closes #N` body ref · all 6 template section headings present (Summary/Changes/Testing/Encryption/Pre-merge/Rollback). REQUIRED.
   - `scan-images` — container CVE scan (from trivy workflow, only on compose changes, advisory only)
   - `project-automation` — board transitions (assign→In Progress, PR→Review)
   - `auto-close-parent` — closes parent when all sub-issues done
4. **CodeRabbit** (server, on PR push): AI review with assertive profile, shellcheck, yamllint, actionlint, hadolint, gitleaks, checkov. Skips markdown/templates. v4.1: REQUIRED status check.
5. **Branch protection** (v4.3.E, was v4.1): 4 required checks must all pass — `validate`, `gitleaks`, `pr-lint`, `CodeRabbit`. Any failure blocks merge. (Was 6 before v4.3.E consolidated the 3 pr-lint jobs into 1.)

The PR creation skill must ensure the PR will pass all of these before pushing.

### 0. The branch's one review comes first

The push gate refuses a branch without a recorded review, so run the
`ship-pr-cycle` skill before this one: `run.sh start`, one fresh agent, then
`run.sh status` until it says the branch may be pushed. CodeRabbit reviews the
pull request once it is open.

With several sub-issues on one branch, commit each of them and have the
complete branch reviewed once. Before that, read the whole diff against the
base from top to bottom: code of one sub-issue that contradicts another's shows
only there.

Never commit a secret in plain text; it belongs in the repository's secrets
store. Look at `git status` before you push.

### 1. Confirm target branch

**Target is always `main` in this repo.** No develop branch.

```
Creating PR from [current-branch] to main. Correct?
```

### 2. Search for task documentation

Look for task/spec files that describe what this PR should accomplish. Common locations by tool:

| Tool/Convention | Path |
|-----------------|------|
| Spec2Ship (s2s) | `.s2s/plans/*.md` (look for active plan matching branch name or commits) |
| AWS Kiro | `.kiro/specs/*/tasks.md` |
| Cursor | `.cursor/rules/*.md`, `.cursorrules` |
| Trae | `.trae/rules/*.md` |
| GitHub Issues | `gh issue list --assignee @me --state open` |
| Generic | `docs/specs/`, `specs/`, `tasks.md`, `TODO.md` |

Extract task IDs, titles, descriptions, and requirements references when found.

### 3. Analyze commits

For each commit on this branch, identify type, scope, task references, and breaking changes. Map commits to documented tasks when task files exist.

### 4. Verify task completion

If task documentation exists:

1. Identify main task from branch name (e.g., `feature/task-2-*` -> Task 2)
2. Find all sub-tasks (e.g., Task 2.1, 2.2, 2.3)
3. Check which sub-tasks are referenced in commits
4. Report missing sub-tasks

**If tasks incomplete**, STOP and show status:
```
Task 2 INCOMPLETE: 1/3 sub-tasks missing
- Task 2.1: done
- Task 2.2: done
- Task 2.3: MISSING
```

Ask user whether to complete missing tasks or proceed anyway.

### 5. Run tests

Run the project test suite. Tests **MUST** pass before creating PR.

### 6. Determine PR type and generate title

| Branch flow | Title prefix |
|-------------|-------------|
| feature/* -> main | `feat(scope):` |
| fix/* -> main | `fix(scope):` |
| hotfix/* -> main | `hotfix(scope):` |
| release/* -> main | `release:` |
| refactor/* -> main | `refactor(scope):` |
| chore/* -> main | `chore(scope):` |
| ci/* -> main | `ci(scope):` |
| docs/* -> main | `docs(scope):` |

**Title format**: `<type>(<scope>): <description>`
- Type: dominant commit type from analysis (feat > fix > refactor > ci > chore)
- Scope: most common scope from commits (kebab-case)
- Description: imperative, lowercase, no period, max 50 chars

**Breaking changes**: if any commit contains `BREAKING CHANGE:` or `!` after type, include a `## Breaking changes` section in the PR body.

### 7. Generate PR body

Use the appropriate template from `references/pr_templates.md` based on PR type and populate with gathered data.

### 8. Labels — applied post-create by `pr-labeler.sh`

**v4.7.C (#410):** `pr-labeler.sh` replaces the v4.3 `derive-area-label.sh`
and the v3.23.D `pr-labeler.yml` action. Reads the same `.github/labeler.yml`
SSOT; matches actions/labeler@v5 glob semantics (no star-crosses-slash
false positives); implements `sync-labels: true` (removes stale managed
labels when paths no longer match). Runs on every push via the flow in
step 10; no-ops under `ACTIONS_MODE=remote`.

Don't pass `--label` to `gh pr create` — pr-labeler.sh applies the right
set of area:* + documentation labels from the diff. One source, one
application path, no drift.

Verify after opening:
```bash
gh pr view "$PR" --json labels --jq '[.labels[].name]'
```

### 9. Determine milestone

The `run.sh` wrapper auto-resolves the milestone from the branch's `vX.Y` prefix (or the PR title) and attaches via `gh pr edit --milestone`. Implementation lives in `skc_resolve_milestone_from_branch()` (see the wrapper source).

**Rules (v4.18 #508 + v4.20 #515):**
- If a milestone whose title contains the PR's version prefix is open → attach.
- If only stale milestones are open (no version-prefix match) → SKIP. Don't attach stale.
- If the PR has no detectable version prefix AND multiple milestones are open → ask user.
- Match anchors on word boundaries with full regex-meta escape (titles like `v1.0 (beta)` are safe).
- API/parse failures are surfaced via `Warning: ...` and tracked separately from legitimate no-match (so the "skip" message tells you which case you're in).
- Never create a milestone automatically. User creates first; you attach on next create.

### 9b. Batch related sub-issues into one pull request

CodeRabbit gives an organization only a few reviews an hour, and every push to
an open pull request costs one. So when an epic has 3+ sub-issues that share
scope (same stack, same area, same kind of change), build them on ONE branch
and open ONE PR with multiple `Closes #N` lines. Each sub-issue auto-closes on
merge; the parent closes with the last of them.

| DO batch | DON'T batch |
|---|---|
| All blackbox config: deploy + scrape + alerts + dashboard | Sub-issues touching different stacks |
| Same commit-scope makes sense (`feat(monitoring): complete blackbox exporter`) | Need independent revertability |
| Later work doesn't depend on earlier sub-issue's MERGE (only on code present on branch) | Different reviewers / release cadences |

Commit each sub-issue on the branch, have the complete branch reviewed (step 0),
and push once.

### 10. Create PR — pr-labeler first, then pr-lint-check

**v4.3.A (#368) / v4.7.B+C (#409, #410):** local gate runs the same 3
checks `pr-lint.yml` enforces (area label, `Closes #N`, template
sections). Uses `pr-lint-check.sh` + `pr-labeler.sh` which match the
action semantics exactly and respect `ACTIONS_MODE=remote` to avoid
dual-fire with CI.

Ordering: PR must exist before `pr-labeler.sh` reads its diff, and labels must be applied before `pr-lint-check.sh` validates them. The wrapper handles the full sequence:

1. Pre-create body validation (skip-label-check)
2. User-approval gate (title/body/milestone)
3. `gh pr create` (with conditional `--milestone`, args-array safe for spaces)
4. `pr-labeler.sh` derives `area:*` from the diff via `.github/labeler.yml`
5. Full `pr-lint-check.sh` on the now-labeled PR

Pre-v4.3.A relied on `pr-labeler.yml` server-side; the wrapper now derives the same label from the same SSOT + applies it explicitly. The workflow re-fires post-restore and is idempotent.

Use `--draft` if the PR is not ready for merge review yet (work in progress,
awaiting CI, or created only to trigger AI bot review on the branch).

### 10b. Post-create board sync (v4.5.D / v4.7.C) — MANDATORY during Actions cap

When `project-automation.yml` is disabled, the PR's Status doesn't auto-
transition to Review. Step 10 already ran `pr-labeler.sh` which applied
the correct area:* (including removing stale ones via sync-labels: true).
Just fire the board sync against the now-correct labels:

```bash
PR_NUMBER=$(gh pr view --json number -q .number)
.claude/local-backups/project-board-sync.sh --on-pr-open "$PR_NUMBER"
```

No re-derive / remove-loop needed — `pr-labeler.sh` in Step 10 handles
the label state, then `project-board-sync.sh` reads the final labels
and dual-writes to the board's Area/Type fields.

### 11. Wait for the checks and for CodeRabbit

Run the waiter of the `ship-pr-cycle` skill, in the background (Bash with
`run_in_background`):

```bash
.claude/skills/ship-pr-cycle/run.sh pr wait "$(gh pr view --json number -q .number)"
```

It returns when there is something to do: a failed check, findings to fix or
answer, or an approved pull request. Do not watch the checks instead (`gh pr
checks --watch`): CodeRabbit's check also counts as passed when it skipped the
review or had none left.

If a check failed, read its log (`gh run view RUN_ID --log-failed`), fix,
commit, push, and wait again.

## Project-specific rules (homelab)

**Required labels — pr-lint blocks merge without these:**
- One AREA label is REQUIRED: `monitoring`, `infrastructure`, `security`, or `performance`
- Type labels (`enhancement`, `bug`) are auto-applied by issue templates but add manually if creating from CLI

**Target branch:** Always `main` (no develop branch in this repo)

**Issue link:** REQUIRED. Every PR must have `Closes #N` in the body. pr-lint blocks merge without it.

**PR template — how to use it correctly:**
1. **Read `.github/pull_request_template.md` first** with the Read tool — see its structure (5-step health check, encryption, pre-merge sections).
2. **Follow the template's formatting EXACTLY** in your HEREDOC `--body` content — same headings, same checklist items, same order.
3. **DO NOT** use `--body-file .github/pull_request_template.md` — that pushes the raw template with empty checkboxes. The CLI does not auto-fill templates.
4. **DO NOT** combine `--template` with `--body` — `--template` is ignored when `--body`/`--body-file` is present.
5. Fill every checkbox with real state (`[x]` done / `[ ]` pending) based on what you actually did.

**Reviews:** one local review before the push (step 0), then CodeRabbit on the pull request, which is a required check. Show everything for approval ONCE, push ONCE.

## General rules

- **ALWAYS** show PR content for approval before creating
- **ALWAYS** use HEREDOC for body to preserve formatting
- **ALWAYS** check for open milestones and assign if one is active
- **ALWAYS** include `Closes #N` linking to the issue being worked on (one per line)
- **Labels** — do NOT pass `--label` to `gh pr create`. `pr-labeler.sh` (v4.7.C) applies area:* + documentation from the diff after PR creation, reading `.github/labeler.yml` SSOT. Single source; sync-labels semantic. See Step 10.
- **NEVER** create PR without user confirmation
- **NEVER** modify repository files (read-only analysis)
- **NEVER** create a milestone automatically

## Auto-continue

- **After `gh pr create` returns** → step 11: `run.sh pr wait` in the background, then do what it prints. Fix CodeRabbit's real findings in one commit and push once.
- **All checks green + CR addressed** → the `github-pr-merge` skill. Its Step 5 is the user's confirmation, which only the repository's own rules can waive.
- **Any check red** → auto-fetch failing run logs via `gh run view --log-failed`, diagnose, fix, new commit, push once.
- **`run.sh pr wait` ends with exit 4** → GATE: no review will come by itself. Flag it to the user and ask how to proceed.

## References

- `references/pr_templates.md` - PR body templates for all types (feature, release, bugfix, hotfix, refactoring, docs, CI/CD)
