# claude-workflow-core

Damien Adams' Claude Code plugin — **portable workflow skills + session-resilience hooks** shared across the repositories that consume it (`.github/consumers.yml` lists them).

**Marketplace + plugin in one repo** (per Claude Code's standard pattern, see `.claude-plugin/`).

## What's in the plugin

The current canonical version is the `version` field in `.claude-plugin/plugin.json` (SSOT — see GitHub Releases / CHANGELOG for per-version notes). The inventory below tracks the SHAPE of the plugin (skills + hooks), not version-specific deltas, so the document doesn't rot every release.

### Skills (18 total)

**Ship-PR workflow** — extracted from the repositories where the same skills were duplicated:

| Skill | Purpose |
| --- | --- |
| `git-commit` | Conventional Commits + project schema, Copilot-assisted draft |
| `github-issue-creation` | Read template + label + milestone + ai-triage + board-sync per repo |
| `github-epic-creation` | Parent epic + N sub-issues with `addSubIssue` GraphQL linkage |
| `github-pr-creation` | Branch + PR open + body-from-template + Copilot draft |
| `github-pr-review` | Work through the review comments on a pull request: sort by severity, fix, answer |
| `github-pr-merge` | Verifier + user gate + post-merge housekeeping |
| `session-start` | Memory check + board state + open PRs + Renovate dashboard + git state |
| `ship-pr-cycle` | From a finished branch to its merge: one local review by a fresh agent, then CodeRabbit on the pull request (#2716) |
| `cr-resolve-conflict` | Resolve PR merge conflicts against the base branch |

**Meta + workflow primitives (v0.2.0 baseline)**:

| Skill | Purpose |
| --- | --- |
| `ack` | Batch-acknowledge pending hook-ack entries |
| `brainstorm` | Structured Problem/Options/Tradeoffs/Recommendation discussion mode |
| `creating-skills` | Meta-skill: how to write SKILL.md (Anthropic-style) |
| `deep-audit` | N parallel agents + triple-check, fix-in-place |
| `memory-consolidate` | Dedupe + merge memory files |
| `retro` | Session retrospective from `.claude/session-log.jsonl` |
| `cr-plan` | CodeRabbit Issue Planner parser → epic + sub-issues |
| `openwiki-lane` | OpenWiki generated-docs lane — free in-chat MCP generation vs metered CI deltas, preflight refusals, the INSTRUCTIONS.md steering channel |
| `bootstrap-repo` | Seed a new or existing repo with the canonical SSOT (hooks, configs, templates) from the plugin |

### Session-resilience hooks (3)

| Hook | Event | Purpose |
| --- | --- | --- |
| `pre-compact-flush.sh` | `PreCompact` | Snapshot session log + state before `/compact` summarization |
| `persist-session-state.sh` | `PostToolUse` | Write current PR/branch/cmd to `.claude/.session-state/` |
| `restore-session-state.sh` | `SessionStart` | Name the branch's open pull request and the last workflow command from there |

All hooks use `git rev-parse --show-toplevel || pwd` so they work in any cwd.

### What a session is told at its start (#2726)

`session-start-report.sh` shows two kinds of notes. What failed, a deploy that is
due and what the next push will be refused for are shown at every start. All
others are shown when they are new or changed, and again after a week; in between,
one line names them. `bash hooks/session-start-report.sh --all` prints them all.

### What a hook's header sets

The installers read these lines from the first 30 of a hook, and
`install-hook-launchers.sh --check` names each registration that differs.

| Line | Meaning |
| --- | --- |
| `# event: PreToolUse` | when it runs; without it the file is no hook |
| `# matcher: Bash` | for which tools (optional) |
| `# auto-register: false` | installed by hand only |
| `# enforcement: enforce` or `inform` | whether an after-the-fact hook blocks or advises |
| `# timeout: 120` | seconds it may take, up to 600; 30 without the line |
| `# on-failure: block` | a crash or a timeout stops the call; without the line, or in Claude Code before 2.1.295, the call goes ahead unchecked |

## From a finished branch to its merge (#2716)

1. The `git-commit` skill commits, with the lint and the tests of the changed
   scripts.
2. One fresh agent reads the branch, once. `skills/ship-pr-cycle/run.sh start`
   writes its brief and makes it a work folder of its own, which the brief tells
   it to keep to. `hooks/branch-review-record.sh` records its report, and
   `run.sh status` lists what is left to settle. Only blockers have to be
   settled: fixed, or refuted with evidence.
3. The push. `hooks/pre-push-pipeline-gate.sh` lets a branch through once its
   review is recorded, no blocker is open, its changed scripts passed their
   tests, and its changed suites passed. For a script one passing suite is
   enough. A repository whose `.claude/test-gate.yml` says
   `push_needs: every-suite` asks for every suite that names the script on its
   `# covers:` line; `scripts/test-touched.sh` runs exactly those. Later fixes
   need no second review until the branch has outgrown the first
   (`_lib/branch-review.sh` holds the rule).
4. CodeRabbit reviews the pull request. `run.sh pr wait` is the one waiter:
   it returns with what to do next, and knows a real verdict from a check that
   passed because the review was skipped, paused or out of allowance.
   If CodeRabbit is down, `gh workflow run claude-review.yml -f pr=N` asks a
   fresh Claude in this repository's CI instead; its approval counts too.
5. The `github-pr-merge` skill merges.

`skills/ship-pr-cycle/SKILL.md` has the details. Before all this, `brainstorm`
→ `cr-plan` → `github-epic-creation` turn an idea into issues; the two chains do
not call each other.

## Local-mirror-of-pr-lint chain (#118)

Server-side workflow gates (`.github/workflows/pr-lint.yml`, `pr-labeler.yml`) have local mirrors that fire BEFORE the change reaches GitHub. The goal: when a PR lands in GitHub, the only remaining issues are CR findings — never label/body/branch-name regressions that should have been caught locally.

| Stage | Local mirror | Server-side workflow it mirrors |
| --- | --- | --- |
| Branch creation | `meta-bootstrap.sh --target feature-branch` | (none; manual) |
| Issue creation | `github-issue-creation/run.sh` (#120 `priority:*` + `area:*` required at create) | (none in this repo; server-side classification is consumer-specific) |
| PR creation | `github-pr-creation/run.sh` + `pr-lint-check.sh` (#119 body validation) | `pr-lint.yml` (Closes/headings/area:*) |
| PR creation | `github-pr-creation/run.sh` (#121 auto-create missing milestone) | (none; manual UI step) |
| PR creation | `github-pr-creation/run.sh` (#122 calls feature-branch verify) | (none; manual) |
| Pre-push | `hooks/pre-push-pipeline-gate.sh` (the branch's one review, the tests of changed scripts, the changed suites) | (none; local) |
| Turn end | `hooks/next-task-stop-nudge.sh` (#2555 next open task) | (none; session-local) |
| Every tool call | `hooks/task-queue-track.sh` (#2555 stale `in_progress` item) | (none; session-local) |

### Task-queue nudges (#2551)

Three hooks keep the task list honest, each routed through `hook-ack` so the
next tool call is denied until the diagnostic is Read — the same mechanism the
lint and pipeline gates use, rather than advisory output that scrolls past:

- **next open task** — a turn ended with work still open. Names the next
  actionable item, resuming an `in_progress` one before starting a `pending`.
- **stale item** — something has been `in_progress` for `TASK_STALE_AFTER_CALLS`
  tool calls (default 40) with no status update. Fires once per item and
  re-arms only after the next update.
- **commit vs task list** — a commit referencing `#NNN` landed and the open-item
  set is unchanged since the previous commit.

They never fire on a conversational turn, an empty queue, or a `blocked` item.
Detection fails open (a parse error is silent); enforcement is the shared gate
and fails closed.

**Override paths** (all `=1` to bypass; the first three are audit-logged to
`.claude/logs/dogfood-gate-skip.jsonl`):
- `ISSUE_LABELS_REQUIRED_SKIP=1`
- `PR_BRANCH_VERIFY_SKIP=1`
- `PR_MILESTONE_AUTO_CREATE_SKIP=1`
- `TASK_NUDGE_SKIP=1` — disables all three task-queue nudges above. **Not**
  written to that jsonl: each hook emits an audit line to **stderr** while it
  is set, so a toggle left on weeks ago still says why the nudges went quiet.

## Installation

```bash
# 1. Add the marketplace (one-time per machine)
/plugin marketplace add repbyrepdev/claude-workflow-core

# 2. Install the plugin
/plugin install claude-workflow-core@claude-workflow-core
```

After install, skills are available under the `claude-workflow-core:` namespace.

## Per-repo customization

Skills carry homelab-flavored notes in some areas (e.g. `github-pr-merge` Step 8-10 about Docker recreate / Fusion e2e tests). These are illustrative — adapt or skip per your repo:

- **homelab** (`repbyrepdev/plex_arr_media_stack`) — full chain including docker recreate, e2e, tag+release
- **a repository without containers** — skip the container steps of Step 8, and fit Steps 9-10 to how it deploys and releases

If divergence becomes problematic, future v0.x can split content into `recipes/<repo>.md` overlays.

### A repository's own label rules (#2737, #2738)

A repository may say in one file, `.github/label-rules.yml`, which labels an
issue carries: exactly one of each group (type, area, priority), given when the
issue is created. `templates/label-rules.yml.tpl` is the file to start from.
With it:

- `github-issue-creation` and `github-epic-creation` refuse an issue, an epic
  or a sub-issue that breaks the rules, fill in nothing, and call no triage
  script. Each sub-issue of an epic names its kind (`--sub-type`).
- Session start lists the open issues that break the rules, in place of
  "issues without a priority". An issue that a script files with labels of its
  own (the file's `automatic` labels) is left out.
- The commit check `label-rules-check` keeps the file and `.github/labels.yml`
  in step: every label has exactly one place in the rules, so a new label says
  what it is. It runs only where the repository's `.pre-commit-config.yaml`
  lists it (`- id: label-rules-check` under this plugin's hooks); nothing adds
  it there. `scripts/labels/check-label-rules.sh --config` is the same check by
  hand, and `--open-issues` lists the open issues that break the rules.
- The one issue that the plugin itself files in such a repository, the weekly
  settings check's (`settings-check.yml`), takes its labels from the file's
  `filers.settings-check` and creates no label (#2740). The commit check asks
  for that entry where the workflow is in the repository. Without it the
  script files with `no-plan`, as it does in a repository without rules.

A repository without the file has no such rules, and every tool is as before.

## Coming in v0.4 - v0.7

| Version | Content |
| --- | --- |
| v0.4 | 15 generic pre-commit-hooks + `.pre-commit-hooks.yaml` for gold-standard pre-commit `repo:` consumption |
| v0.5 | 18 `_lib/` helpers |
| v0.6 | ~40 generic `.claude/hooks/` (lint-gate, memory-guard, etc.) |
| v0.7 | Portable scripts (try-free.sh, board helpers); canonical version both consumers pin to |

## Versioning + rollback

Plugin versions are tagged: `v0.1.0`, `v0.2.0`, `v0.3.0`. See `ROLLBACK.md` for recovery if a release breaks a consumer.

## Release runbook (closes #77)

Cutting a new plugin release. Five mechanical gates from epic #86
enforce the version-bump discipline + drift surface — follow this
runbook and the gates do the rest:

### 1. Bump `.claude-plugin/plugin.json`

```bash
tmp=$(mktemp) && jq '.version = "X.Y.Z"' .claude-plugin/plugin.json > "$tmp" && mv "$tmp" .claude-plugin/plugin.json
```

The mechanical gates that fire on commit:

- **`commit-subject-version-gate`** (#74) — `commit-msg`-stage gate.
  If your commit subject uses `feat(vX.Y.Z): …` scope syntax, the
  X.Y.Z **must not exceed** `plugin.json.version`. Bump first, then
  commit. Bypass: `COMMIT_SUBJECT_VERSION_SKIP=1` (audit-trail
  stderr only).

- **`plugin-version-bump-gate`** (#87) — pre-commit gate. Any
  staged change under `hooks/` requires `plugin.json`'s version to be
  newer than the latest release (the highest `vX.Y.Z` tag reachable
  from HEAD), so one bump covers a whole unreleased branch (#2697).
  With no release tag reachable it compares with HEAD instead, and says
  so. Bypass: `PLUGIN_VERSION_BUMP_SKIP=1`.

### 2. Commit

Use the conventional-commits subject form. Squash-merge to main.

```bash
git commit -m "feat(vX.Y.Z): <one-line summary>"
```

The pre-commit hooks validate the subject + plugin.json + bats
coverage as one atomic step.

### 3. Cache packaging — auto on merge

Once the bump merges to main:

- **`scripts/post-merge-release-fire.sh`** (#88) — run by git's post-merge hook.
  Detects `plugin.json.version` change vs first-parent baseline.
  Auto-fires `scripts/release.sh` detached (setsid+nohup on Linux,
  nohup on macOS), logs to `.claude/logs/release-auto-fire.jsonl`
  with status (`fired` / `fired-first-introduction` /
  `no-version-change` / `missing-release-sh`).
  When `ACTIONS_MODE=remote` (configured in `.claude/mode.conf` —
  defaults to `local` if absent, set explicitly to opt out of the
  local hook), the hook no-ops; a `.github/workflows/release.yml`
  is **not yet implemented** (tracked as a follow-up under epic
  #86). Remote-mode operators today must use the manual fallback
  (step 6 below) until that workflow ships.

`scripts/install-plugin-git-hooks.sh`, which `scripts/install-machine.sh`
runs too, writes git's post-merge hook. Run it once per clone, and again
when `--check` says that the hook is an older one.

### 4. Verify cache populated

```bash
# Tail the audit log first — looks for a "fired" status on the merge SHA.
tail -1 .claude/logs/release-auto-fire.jsonl | jq .

# Then verify the cache dir appeared.
ls ~/.claude/plugins/cache/claude-workflow-core/claude-workflow-core/X.Y.Z/
```

Runtime depends on `scripts/release.sh` (tag creation + cache copy
+ optional GitHub release upload) — typically seconds to a minute,
but no SLA. If the cache dir is missing after a few minutes:

- Confirm a `fired` (or `fired-first-introduction`) JSONL entry
  exists for the merge SHA
- Check `.claude/logs/release-auto-fire-X.Y.Z.log` for the
  detached `scripts/release.sh` output

### 5. Session-start drift detector (#89)

After the cache update, your next Claude Code session triggers
`session-start-stale-pin.sh` if `~/.claude/settings.json` still
references the old version. Run the suggested
`scripts/migrate-settings.sh` to update settings to the new cache
dir.

### 6. Manual fallback

If the post-merge hook didn't fire (operator on a fresh clone
without `install-machine.sh` run yet):

```bash
scripts/release.sh
```

`scripts/release.sh` is idempotent — re-runs skip tag/cache/release
when each is already in place. See `scripts/release.sh --help`.

### Content-drift check (#90)

After ship, run on a consumer repo:

```bash
scripts/hash-drift.sh --verify
```

Compares `.claude/hooks/*.sh` + `.claude/_lib/*.sh` against the
plugin's `.source-hashes.json`. Drift → exit 1 with per-file
report + remediation pointer to refresh-from-source OR add to
`.claude/local-overrides.yml`.

## Verification

The plugin self-verifies through four layers:

| Layer | Mechanism | What it checks |
| --- | --- | --- |
| **Bootstrap parity** | `.github/workflows/plugin-self-bootstrap-verify.yml` | The plugin can bootstrap itself — generated artifacts match the committed ones |
| **Check tools** | `scripts/try-check-tools.sh`, in the required check `verify` | Every file passes with a check tool's new version (shellcheck, shfmt, ...) before that version goes in (#2750). A consumer can run it in a required check of its own, from the plugin release it pins |
| **Content drift** | `scripts/hash-drift.sh --verify` | Consumer `.claude/hooks/*.sh` + `.claude/_lib/*.sh` match the plugin's `.source-hashes.json` |
| **Claim drift** | `pre-commit-hooks/check-ssot-drift.sh` (active via `.claude/ssot-checks.yml`) | Numeric / list claims in prose match their SSOT file |

The `.bats` suite is the primary behavioral verification — run `scripts/test-touched.sh` for the iteration loop, `scripts/test.sh` for the full pass. A test may take 300 seconds (`TEST_TIME_LIMIT`); one that hangs fails there, and the rest still run. (No hardcoded file count: it would drift every time a test is added.)

There are 4 required status checks, declared with their names in `.github/required-checks-list.yml` (SSOT) and count-validated by the `required-checks-count` drift check above.

## Consumers

| Repo | Status |
| --- | --- |
| `repbyrepdev/plex_arr_media_stack` | Its pin is the `rev:` that its `.pre-commit-config.yaml` gives this plugin |

`.github/consumers.yml` is the list. A repository that is archived is no consumer (#2734).
