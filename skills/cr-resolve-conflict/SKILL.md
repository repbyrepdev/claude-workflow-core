---
name: cr-resolve-conflict
description: Trigger CodeRabbit's resolve-merge-conflict feature on a PR and poll for the outcome. Use when a pull request conflicts with its base branch (`run.sh pr status` of ship-pr-cycle says so) and CR should try to resolve it before a manual merge or rebase.
---

# CR Resolve Conflict

Wraps CodeRabbit's [resolve-merge-conflict](https://docs.coderabbit.ai/finishing-touches/resolve-merge-conflict) feature.

## What it does

1. Pre-check: fetch PR state. If `mergeStateStatus != DIRTY` and `mergeable != CONFLICTING`, exit 0 (idempotent — nothing to resolve).
2. Capture `head_before` SHA + post `@coderabbitai resolve merge conflict` comment.
3. Poll loop (default 600s, configurable via `CR_RESOLVE_TIMEOUT_SEC`):
   - Watch for `head_after != head_before` (CR pushed a resolution commit) → success, exit 0
   - Watch (only for comments posted **after** the trigger timestamp) for CR reply containing phrase-anchored decline markers (`unable to resolve`, `declined to resolve`, `ambiguous conflict`, `security-critical`, `requires manual (rebase|resolution|intervention|review)`, `cannot automatically (resolve|merge)`) → fall back, exit 2
   - On timeout: exit 2 (treat as decline; operator does manual rebase)
4. Append JSONL entry to `.claude/logs/cr-resolve-conflict.jsonl`.

## Usage

```bash
.claude/skills/cr-resolve-conflict/run.sh --pr 70
.claude/skills/cr-resolve-conflict/run.sh --pr 70 --timeout 300
```

## When this fires

- **After `run.sh pr status` of the `ship-pr-cycle` skill reports a conflict**, and the conflict looks mechanical.
- **Operator manual** — `@coderabbitai resolve merge conflict` is also commentable directly on the PR; this skill is the programmatic equivalent + telemetry.

## Why this exists

Per `feedback_check_existing_test_patterns.md` style — discover existing infra before reinventing. CodeRabbit's resolver:

- Simulates the merge in a sandbox
- Analyzes intent of each conflicting change via AI agent
- Validates resolution by checking conflict markers cleared + running build/lint
- Declines on ambiguous / security-critical (auth, crypto, access-control)

Many conflicts are mechanical (parallel pin bumps, formatting drift, etc.), and CR resolves these cleanly without a manual rebase.

## Safety

- Idempotent: re-run if outcome unknown; pre-check skips when no conflict
- Declines surfaced + logged + propagated as rc=2 (operator still in the loop for ambiguous cases)
- Never auto-merges; only resolves the conflict — the merge gate still requires CR-clean + operator approval

## Opt-out

`CR_RESOLVE_CONFLICT_DISABLED=1` → emits one-line stderr warning + telemetry event with `outcome=disabled` + exits rc=0. The warning makes the no-op visible to callers, so disabled state isn't mistaken for a successful resolution.

## References

- [CodeRabbit docs — Resolve merge conflicts](https://docs.coderabbit.ai/finishing-touches/resolve-merge-conflict)
- Related: `cr-plan` (parallel pattern — CR feature wrapped as plugin skill with poll + log)
- Issue: #44 epic, #45 this skill

## Auto-continue

- **rc=0, conflict resolved by CR** → pull the commit CR pushed, then `run.sh pr wait` of the `ship-pr-cycle` skill for its review.
- **rc=0, no conflict (idempotent pre-check)** → proceed to the merge gate; nothing to resolve.
- **rc=2, CR declined / timed out** → operator rebases manually (conflict is ambiguous or security-critical by CR's judgment).
- **rc=3, prereqs missing** → fix gh auth / jq, then re-run; do not assume the conflict was touched.
