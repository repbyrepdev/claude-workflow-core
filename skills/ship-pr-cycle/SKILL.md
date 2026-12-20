---
name: ship-pr-cycle
description: Drive the local PR review pipeline (Phase 0.5 → Phase 1 → Phase 2 → push → CR-in-CI → merge-gate) as a state machine. Use when user says "ship", "advance the cycle", "ship this PR", "what's next on the pipeline", or after `git commit` to auto-progress. Maintains per-HEAD state at .claude/.session-state/ship-cycle/<sha>.json.
---

# ship-pr-cycle

Mechanical driver for the staged local PR review pipeline. Operator interaction goal: AT MOST ONE gate (approve-to-ship at merge time) — and none at all when `MERGE_GATE_AUTO=1` and the PR is provably green (#2549). Everything else autonomous.

Consumer repos that need domain-specific overlays (e.g. deferring a stage until a dependency lands; adding a post-merge deploy step) declare them in `.claude/skills/ship-pr-cycle/domain-extension.md` next to their `local-overrides.yml`. The plugin's SKILL.md is the SSOT for everything not consumer-specific.

## Quick start

```bash
# Initialize state for current HEAD
.claude/skills/ship-pr-cycle/run.sh start

# Check current stage
.claude/skills/ship-pr-cycle/run.sh status

# Advance one stage (idempotent, gate-checked)
.claude/skills/ship-pr-cycle/run.sh next

# Auto-detect + advance once (post-commit cascade entry-point)
.claude/skills/ship-pr-cycle/run.sh resume
```

## State machine

```text
[branch-ready]    fresh branch, ≥1 commit ahead of base. First pass per
                  branch emits the one-time APPROACH-REVIEW directive
                  (#2651): confirm the approach against alternatives
                  (upstream already publishes it? in-repo prior art?
                  smaller shape satisfies the issue?) BEFORE any code
                  review; honors an optional consumer review-config.yml
                  top-level `approach:` brief. Once the branch-keyed
                  marker persists it never re-blocks after
                  acknowledgement (a failed marker write warns and may
                  re-emit on the next commit).
    ↓ next
[phase0.5]        copilot prefilter logged for HEAD
    ↓ next (gate-checked: phase0.5-run.jsonl entry exists for sha)
[phase1]          claude review-log convergence (cap = scaler tier)
    ↓ next (gate-checked: EXIT CONTRACT #2570 — see below)
[phase2]          local CR-CLI invocation
    ↓ next (gate-checked: 0 findings; >0 emits operator directive)
[push]            git push -u origin <branch>
    ↓ next
[cr-in-ci-wait]   gh pr list + watch-until-done.sh. A paused review gets
                  `@coderabbitai resume` (and `review` only under the #2571
                  rule); a rate-limited head holds here (rc 1) with the
                  stated wait and the next step (#2700)
    ↓ next (gate-checked: CR-in-CI terminal state)
[auto-triage]     classify CR threads via scripts/cr/auto-triage.sh (#733); routes by unresolved count
    ↓ next
[cr-thread-reply]  reply-with-evidence to verified-fixed / false-positive / rejected threads (#2548);
                   UNADDRESSED and STRANDED threads block — `replied-awaiting-CR` passes through.
                   Stranded (unresolved + outdated) is NOT repliable: resolve it via
                   scripts/cr/resolve-stranded.sh. This stage does not see the merge gate's
                   other sources (walkthrough pre-merge failures, outside-diff findings), so a
                   clean pass here is not a promise that merge-gate will be clean.
    ↓ next (gate-checked: unaddressed == 0 AND stranded == 0)
[cr-conflict-check] route a DIRTY PR through CR's resolver (#190); CLEAN passes straight through
    ↓ next
[merge-gate]      OPERATOR APPROVES HERE — unless MERGE_GATE_AUTO=1 and the PR is
                  provably green (#2549), in which case native auto-merge is armed
    ↓ next (after explicit user "go", or automatically when armed)
[merged]          terminal
```

## Env

- `BASE_BRANCH` — comparison branch for "commits on branch" check (default: `main`)
- `SHIP_CYCLE_POST_COMMIT_SKIP=1` — disables the post-commit auto-fire (operator toggle)

## Phase 1 firing — operator-driven

When state advances to `phase1`, neither exit-contract door is open, AND the branch round count is under the cap (or the audited override is set), `next` prints a DIRECTIVE FOR OPERATOR block; at the cap it refuses instead (rc 2, no directive). Phase 1's `security-review` MUST be fired in a separate Claude turn from the 5 parallel Agent calls — the pending-file gate kills the Skill when bundled. The directive layout:

1. Block A: 5 parallel Agent calls (code-reviewer, code-simplifier, comment-analyzer, pr-test-analyzer, silent-failure-hunter)
2. Barrier: log all 5 via `.claude/hooks/review-log.sh phase1 <round> <agent> <findings-count> ok`
3. Run semgrep against the PR diff and log: invoke the `semgrep:semgrep_scan` MCP tool against the changed files (auto-config), then log via `.claude/hooks/review-log.sh phase1 <round> semgrep <findings-count> ok`. (The MCP tool is the canonical entry — direct CLI invocation works too but bypasses the MCP-side rate budgeting.)
4. Fire `Skill(security-review)` SEPARATELY (NOT in same parallel block — pending-file gate kills the Skill)
5. Log security-review: `.claude/hooks/review-log.sh phase1 <round> security-review <findings-count> ok`
6. Re-run `next` — the orchestrator advances to phase2 through one of the
   exit-contract doors below

**Why operator-driven:** bash can't fire Claude agents. A future enhancement (#732) would wire a UserPromptSubmit hook that emits the directive into Claude's context after a post-commit cascade; until then, the operator runs the agent calls.

## Phase 1 EXIT CONTRACT (#2570, enforced by #2575)

Phase 1 ends through exactly TWO doors — this section is the SSOT (the
old "2-clean-streak" wording described only door 1 with a hardcoded 2;
the cap comes from the scaler tier, and door 2 is how real branches
with findings converge without treadmilling):

1. **Clean convergence:** `clean_streak >= cap` — consecutive TRAILING
   rounds with zero findings and all expected agents logged, read from
   the CURRENT HEAD's review log only (clean rounds on earlier fix-
   commit shas count toward the cap, never toward the streak).
2. **Covered at cap:** the branch has spent `>= cap` rounds AND EVERY
   findings-bearing branch sha has its findings covered by
   prove-yourself records (cumulative covers >= cumulative findings,
   PER SHA — a fresh 0-finding commit cannot wash out older uncovered
   findings), with at least ONE findings-bearing sha as positive
   evidence (all-zero rounds at the cap mean errored/partial panels,
   not cleanliness). `next` then GRADUATES to phase2 without arming
   another round. The refusal clears the directive marker, so Edit/
   Write stay available for the record-fix/record-rejection remedies.

Anything else at the cap is a REFUSAL (`_phase1_cap_gate`, rc 2,
hook-ack routed): cover the findings, then re-run `next`. A deliberate
extra round past the cap requires the audited escape —
`PIPELINE_GATE_SKIP=1 PIPELINE_GATE_SKIP_REASON="why"` — which refuses
to proceed unless the audit row is durably written (same posture as the
phase-2 cap, #2545). Branch-level graduation (`phase-graduation.sh`)
still short-circuits phase 1 entirely once the branch converged on any
earlier sha (#63/#792).

## Phase 1 SendMessage resume — agent-team peer review (#193)

Requires `CLAUDE_CODE_EXPERIMENTAL_AGENT_TEAMS=1` (the env that exposes the `SendMessage` tool). **Flag off → none of this fires; the launcher prints the normal fresh-Agent lines, byte-identical to pre-#193.** Mechanics live in the `phase1-*` hook family — `phase1-agent-id.sh` (agentId registry + read-only `directive` decision + `resumed` commit), `phase1-resume-message.sh` (peer-review message body), `phase1-agent-ids-session-clear.sh` (SessionStart staleness wipe).

On round N>1 the launcher's agent line becomes `[RESUME] SendMessage to=<agentId> …` instead of a fresh `Agent`. The point: the resumed teammate keeps its prior file reads in context, so it re-reviews only the delta — and it argues back instead of one-way emitting. The main-loop protocol per round:

1. **Fresh spawn (round 1, or any fall-through):** after the `Agent` returns, capture `agentId` from its result JSON and record it:
   `.claude/hooks/phase1-agent-id.sh record <agent> <agentId> $SHA`
2. **Resume (round N>1, `[RESUME]` line shown):** send the launcher-emitted message body VERBATIM as the `SendMessage` `message` (it already contains the delta scope + dismissed-findings-with-dogfood-evidence + the response contract). The teammate replies with a single JSON object:
   - `new_findings` — issues in the delta only. `review-log` findings-count = `len(new_findings)`; triage each (apply-fix or prove-yourself reject) exactly as a fresh finding.
   - `refutations` — dismissed findings it still believes, each with `counter_evidence` (a concrete repro the rejection's dogfood missed). For EACH: **re-dogfood against the counter-evidence.** If it reproduces → the finding is real: reopen it (fix in-PR + `prove-yourself-audit record-fix`). If the original rejection still holds → `prove-yourself-audit record-rejection` again with the counter-evidence addressed in `decision_data` (so the audit trail shows the dispute was weighed, not ignored). Either way, surface the refutation to the operator — never silently absorb it.
   - `accepted_rejections` — dismissed findings whose evidence the teammate now accepts (the resume message asks it to list these so they're "retired from future rounds"). No operator action: they're already covered by the existing rejection record; the teammate is just confirming it won't re-raise them.
   Then commit the resume event: `.claude/hooks/phase1-agent-id.sh resumed <agent> $SHA`
3. **Resume failure** (SendMessage errors — teammate reaped / not resumable): fall back to a fresh `Agent`, then `.claude/hooks/phase1-agent-id.sh clear <agent>` so the next round records a new agentId.

**Cap:** `PHASE1_RESUME_CAP` (default 3) consecutive resumes per agent, then the launcher forces a fresh spawn (bounds subagent context growth). **Staleness:** the SessionStart hook wipes the agentId registry every session — in-process teammates don't survive a restart, so a resume never targets a dead teammate from a prior session. **Round is clean** iff every agent's `new_findings` is empty (refutations/accepted_rejections don't change convergence — they route through prove-yourself, not review-log). Schema is prompt-format JSON (same as fresh Phase 1 agents — no StructuredOutput regression).

## Auto-fire after commit

**Prerequisite:** the post-commit dispatcher must exist at `.claude/hooks/post-commit-ship-cycle.sh` in the consuming repo. The canonical implementation lives in the plugin at `hooks/post-commit-ship-cycle.sh`; consumer repos either:

- Install a shim via `scripts/bootstrap-repo.sh` (current shim coverage is partial — Sub 13 #151 expands the bootstrap to install this dispatcher).
- Or symlink / copy the plugin's `hooks/post-commit-ship-cycle.sh` to `.claude/hooks/post-commit-ship-cycle.sh` manually.

Once that's in place, wire the git post-commit hook one-time per clone with the installer:

```bash
.claude/skills/ship-pr-cycle/run.sh install-hook
```

It asks git where this clone's hooks live (`_lib/git-hooks-dir.sh`: a linked worktree's are in the common dir, and `core.hooksPath` moves them, #2667) and REFUSES a directory outside the repository. A global or system `core.hooksPath` is one: every repo on the machine runs its hooks from there, so a hook written into it would fire `.claude/hooks/post-commit-ship-cycle.sh` in whichever repo commits. The installer is idempotent and keeps an existing hook: the wiring is appended (before the hook's `exit 0` when it has one), and a symlinked hook is wrapped so its target still runs. A hook with more than one `exit 0` is refused rather than guessed at; add this block to that file by hand, ahead of the `exit 0` that should end it:

```bash
# ship-pr-cycle: post-commit-ship-cycle.sh wiring (#735)
SHIP_CYCLE_HOOK="$(git rev-parse --show-toplevel)/.claude/hooks/post-commit-ship-cycle.sh"
[ -x "$SHIP_CYCLE_HOOK" ] && "$SHIP_CYCLE_HOOK" || true
```

Keep the marker comment and the `"$SHIP_CYCLE_HOOK"` call: they are what `install-hook` checks, so a later run never adds a second copy.

Either way the wiring no-ops when the dispatcher is absent — so the git post-commit hook is safe to install even before the dispatcher shim lands. Once the shim is in place, every `git commit` fires `ship-pr-cycle.sh resume` detached. Logs to `.claude/logs/ship-cycle-resume.jsonl` + `.claude/logs/ship-cycle-resume-<sha-prefix-8>.log` (SHA truncated to 8 chars via `head -c 8` in post-commit-ship-cycle.sh — chosen for log-filename brevity, not the `--short` default of 7).

## Convergence cap

`phase1-scaler.sh --explain` resolves the per-tier `ROUNDS=N` cap. Honored as ceiling on Phase 1 + Phase 2 iteration. Scaler error → falls back to 2 rounds with `scm_warn`.

**The tier is PINNED per branch (#2544).** The tier tables are a pure function of the current finding count, so re-resolving on every call let the cap grow as the rounds it bounds found things — cap 3 became cap 5 because the round that hit 3/3 returned 13 findings, and "3/3 ENFORCED" turned into "4/5". It could only rise, since unattributable CR rows are combined with a MAX. Both phases read this one number, so it was never phase-2-specific.

The pin is **CR-anchored**: taken on the first resolve that has heard from CR, and deferred before that. CR is the dominant signal — Phase 0.5 is a prefilter — and `cr-local-review.jsonl` is written only from the `phase2` stage, while `_scaler_rounds` is also called from the `phase1` handler, which runs earlier. Pinning there froze the whole budget (both phases read the same pin) from prefilter data alone: a clean prefilter pinned `all-clean rounds=1`, and CR returning 13 findings afterwards found the Phase-2 cap already spent. A genuine 0-finding CR round **is** informed and does pin.

- `--repin` — deliberately re-resolve a pinned branch from the current signals. Audit-logged to `.claude/logs/pipeline-skip.jsonl` (gate `phase1-scaler-repin`) alongside the other audited escapes; set `PHASE1_REPIN_REASON="..."` to record why. Nothing is removed up front: the replacement pin is STAGED in a temp file beside the old one, the audit row is appended, and only then does one rename SWAP it in. Each outcome shows on the REASON line:
  - **CR has not reported** for this branch (`cr_ran=0`: no complete review of a branch commit in the last 50 rows of `cr-local-review.jsonl`, which a busy shared log can roll a branch out of) — refused, `pin=repin-deferred-no-cr`. The pin is untouched and nothing is logged.
  - **The replacement cannot be staged** (pin dir unwritable) — `pin=repin-failed`. The pin is untouched and nothing is logged.
  - **The audit row cannot be appended** — refused, `pin=repin-audit-failed`: an unlogged cap change is what audit-logging rules out. The staged pin is discarded; the cap is unchanged.
  - **The rename fails after the row was appended** (e.g. a shared `PHASE1_SCALER_PIN_DIR` where another user owns the old pin) — `pin=repin-failed`. The cap is UNCHANGED, but the logged row overstates: it records a re-pin that did not happen. This is the one window left; swapping before logging would trade it for an unlogged change instead.
  - **Success** — `repinned=1`, and the new pin is what every later call reads.
- `PHASE1_REPIN_REASON` — the rationale recorded by `--repin` (defaults to `unstated`).
- `PHASE1_SCALER_PIN_DIR` — relocate pin state (shared checkout, read-only tree). Defaults to `.claude/.session-state/phase1-scaler/`.
- `PHASE1_ROUNDS` still overrides everything; `PHASE1_MIN_ROUNDS` and the sensitive-path floor still apply **upward** over a pin — it bounds growth, it does not grant permission to review less.

Pin state rides the `--explain` REASON line (`pinned=`, `pinned_at=`, `pin=<state>`), because every consumer discards stderr.

## Out of scope (separate sub-issues)

- Phase 1 actual agent firing from bash (#732 — Claude-side directive hand-off)
- Auto-triage classifier for CR-in-CI findings (#733)
- Cross-PR orchestration (one PR at a time)

## Rules

### Two failure modes that look identical (#2549)

A merge that does not happen has two very different causes, and they are worth
telling apart before debugging:

1. **A repo/cycle gate refused** — `merge-gate` held, the CR gate denied, the
   branch ruleset blocked. The remedy is in this repo: address the signal it
   named.
2. **The harness permission layer refused** — the Claude Code auto-mode
   classifier declined the invocation shape (e.g. `APPROVE=1 <script>`, or a
   repo-settings `PATCH`). Nothing in this plugin can fix that; it needs a
   Bash permission rule in the operator's settings.

From the cycle's point of view both look like "merge did not happen". Native
auto-merge also requires `allow_auto_merge` on the repository — if it is off,
`--auto` fails with `enablePullRequestAutoMerge` and the gate holds.


- **NEVER** bypass the convergence gate without auditing — `PIPELINE_GATE_SKIP=1` bypasses the gate (audit-logged); set `PIPELINE_GATE_SKIP_REASON=...` to record the rationale in the bypass log.
- **ALWAYS** run `phase1-scaler.sh --explain` at start of a long PR cycle; iterate to ROUNDS=N target. Burning 17 rounds when the scaler said 2 is the explicit anti-pattern this orchestrator addresses.
- **NEVER** advance phase2 → push when CR-CLI returned a malformed `complete` event. The orchestrator now hard-fails this case (return 2) — do not work around.

## Related skills

- `cr-plan` (plan-me trigger) — issue planning before this skill starts at branch-ready.
- `git-commit` — standardized commit message format; this skill resumes from post-commit hooks.
- `github-pr-creation` — invoked at the `push` → PR-open transition.
- `github-pr-merge` — invoked at the `merge-gate` → merged transition after operator approval.
- `coderabbit:autofix` — invoked from `cr-in-ci-wait` when CR posts findings.

## Auto-continue

- **`next` advanced a stage** → re-run `next` to continue; the state machine drives branch-ready → phase0.5 → phase1 → phase2 → push → cr-in-ci-wait → auto-triage → (cr-autofix) → cr-thread-reply → cr-conflict-check → merge-gate.
- **phase1 directive emitted** → fire the 5 parallel review agents + semgrep + security-review, log each via `review-log.sh`, then re-run `next`.
- **phase2 / CR findings** → apply or reject-with-prove-yourself in-PR, commit, let post-commit resume re-fire; do not advance with open findings.
- **cr-thread-reply reached** → classify each UNADDRESSED thread and reply with evidence via `scripts/cr/thread-reply.sh`. Never resolve a thread by hand — the reply is the action, CR resolving is the outcome. `verified-fixed` is gated on `git show HEAD:<path>`; `actionable` is not repliable and goes back to autofix.
- **merge-gate reached** → operator approval point by default. Auto-merge is **OPT-IN**: with `MERGE_GATE_AUTO=1`, and only if the PR is provably green (every required check green AND `hooks/_pr-cr-findings.sh` clean across all four of its sources AND `mergeStateStatus == CLEAN`), the stage arms GitHub native auto-merge and returns. Otherwise it holds for operator approval. A `needs-operator` label forces the human gate regardless, and drafts are never auto-merged. Fails closed: a signal that cannot be READ holds the gate, and a check that passed WITHOUT running (CR "rate limited" / "review paused", or a SKIPPED required check) is not green. It ships opt-in because the first review of that predicate found four independent ways it returned "green" on a PR that should have held — see `_lib/merge-auto-ok.sh`.
- **`resume`** → auto-advances until it hits phase1 (needs agents), merge-gate (needs operator), or a terminal state.

## Task-queue nudges are NOT this pipeline (#2551)

`hooks/next-task-stop-nudge.sh`, the staleness check in
`hooks/task-queue-track.sh`, and `hooks/task-issue-reconcile.sh` advance the
WORK QUEUE. This skill advances the PIPELINE. They are separate mechanisms and
the stall #2551 records happens in the gap between them: `next` mechanically
moves a PR from stage to stage, and nothing mechanically moved the agent from
one sub-task to the next — so it finished an item, wrote a status report, and
waited to be told "continue".

Both now enforce the same way: a hook-ack sentinel that denies the next tool
call until the diagnostic is Read. `TASK_NUDGE_SKIP=1` disables the task-queue
family only; it has no effect on this pipeline's gates.
