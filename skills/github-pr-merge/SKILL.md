---
name: github-pr-merge
description: Merges GitHub Pull Requests after CodeRabbit-clean check + unresolved-review-threads check + the user's confirmation, which only the repository's own rules can waive. Use when the user wants to merge / close / finalize / approve + merge / ship a PR. Trusts CI for gate rules (v3.23.H made branch protection authoritative on 5 required status checks; v4.1 promoted CodeRabbit to the 6th required check — don't re-enumerate them in this skill).
---

# github-pr-merge

## Preferred entry point (v4.20 #519): `run.sh` wrapper

Invoke `.claude/skills/github-pr-merge/run.sh` for the full flow
(mergeable + FAILED-check + stranded-thread validation → merge → post-merge
pull → optional tag + auto-release.sh invocation). Sets `SKILL_WRAPPER=1`
so skill-bypass-guard honors the internal `gh pr merge` call.

```bash
.claude/skills/github-pr-merge/run.sh --pr <num> \
  [--squash|--merge|--rebase] [--delete-branch|--no-delete-branch] \
  [--tag vX.Y.Z] [--auto]
```

A check that failed, required or not, stops the merge when nobody is asked
(`--yes`, or no terminal), and is a question otherwise, with `--auto` too (#2725).

**`--auto` is the required flag for agent-driven merges (#2487)** — note
it is OPT-IN: omitting it takes the immediate-merge path. It ARMS GitHub
native auto-merge; the platform merges when the branch ruleset is
satisfied, whatever it requires. **Two-party review is enforced only when
the target branch's ruleset requires an approving review** (CodeRabbit
satisfies it via `request_changes_workflow`, or the repin-auto-approve
byte-verify bot for consumer re-pins; GitHub blocks author
self-approval). On a repo without a review-required rule, `--auto` merges
on green required checks alone — verify the ruleset
(`gh api repos/:owner/:repo/rules/branches/main`) before relying on
arming for two-party enforcement. An agent must NEVER take the
immediate-merge path on its own PR — that is a two-party-review bypass:
skill-bypass-guard blocks raw `gh pr merge`, the wrapper's immediate path
requires an explicit human gate (do not satisfy it with `APPROVE=1` on
your own PR), and the harness auto-mode classifier will typically refuse
it too. Arm `--auto` and let the platform merge.

`--auto` behavior details: incompatible with `--tag` (tag after the
platform merges). Of the immediate path's pre-gates only the one for failed
checks runs (the ruleset blocks only REQUIRED checks, so any other red one
would ride through). gh's
clean-status fallback merges an already-green PR IMMEDIATELY instead of
arming; the wrapper verifies the outcome post-call and reports which
happened. Post-merge steps (checkout main, tag, the consumer's post-merge
hooks, auto-close-parent) run in neither case. `--delete-branch` only takes effect on an immediate
(fallback) merge; for a genuinely armed merge, branch deletion is governed
by the repo's delete-branch-on-merge setting (the wrapper reports which
applies). Arm-to-merge drift window: a push after arming re-verifies
checks but NOT stale approvals — enable "dismiss stale approvals on new
commits" (or "require approval of the most recent reviewable push") in the
ruleset to close it; the wrapper prints the armed head sha so drift is
observable.

The inline flow below is the **pre-v4.20 manual path**. Prefer the wrapper
for routine merges; fall back to inline steps only when debugging or when
the wrapper's options don't cover a specific case.

---

Verifier + user gate. Branch protection enforces the required status checks defined in `.github/required-checks-list.yml` (SSOT; v4.4.A — was previously restated inline here) — GitHub blocks merge itself if any fail. CodeRabbit is one of them. Exact GitHub check name: `CodeRabbit` (verified via `gh pr checks <PR> --json name` — capitalized, no namespace prefix).

This skill runs a presence + state sanity check (Step 2) as belt-and-suspenders — GitHub's gate is authoritative, but a transient `SKIPPED` or a missing required workflow can pass GitHub's MERGEABLE state while the gate wasn't really evaluated. The skill still only handles what CI can't gate: unresolved review threads and your explicit go-ahead.

## Current PR

Run on demand to surface PR state before invoking the wrapper:

```bash
gh pr view --json number,title,state,mergeStateStatus,mergeable
```

(Previously a `!`-prefix context-injection directive, but nested-quote jq filters trip the Skill-tool loader's eval — see #739.)

## Flow

### 1. Summary fetch

```bash
PR=$(gh pr view --json number -q '.number')
gh pr view "$PR" --json number,title,state,mergeable,reviewDecision,statusCheckRollup,mergeStateStatus
```

Confirm `state=OPEN`, `mergeable=MERGEABLE`, `mergeStateStatus=CLEAN`. If `BLOCKED`/`UNSTABLE`/`BEHIND`, report what's blocking and halt.

### 2. Required-check verification

Branch protection enforces these, but sanity-check before committing to merge — a transient `SKIPPED` on a required job leaves the PR mergeable to GitHub but is worth surfacing. v4.1 CR #359: must verify both state AND presence — if a required check never fired (missing from payload), GitHub may still show MERGEABLE, but the gate wasn't actually evaluated.

```bash
# v4.4.A: read the required-check names from the SSOT file, not hardcoded.
# `.github/required-checks-list.yml` is the single declaration consumed by
# this skill, the branch-protection restore command in issue #366, and
# `.claude/hooks/run-required-checks.sh`.
# One with `enforced: false` is wanted and not required, and may never report.
REQUIRED_CHECKS=$(yq -r '.required[] | select(.enforced != false) | .check_name' .github/required-checks-list.yml | tr '\n' ' ')
PAYLOAD=$(gh pr checks "$PR" --json name,state)

# Presence check first — every required name must exist in the payload
for name in $REQUIRED_CHECKS; do
  if ! echo "$PAYLOAD" | jq -e --arg n "$name" '.[] | select(.name == $n)' >/dev/null; then
    echo "HALT: required check \"$name\" missing from payload — workflow didn't fire" >&2
    exit 1
  fi
done

# State check — now safe to group, since all required names are known present.
# v4.4.A: jq filter is built at run-time from the required-checks list so no
# name is hardcoded here either.
NAME_FILTER=$(yq -r '.required[] | select(.enforced != false) | .check_name' .github/required-checks-list.yml | \
  awk '{printf "\"%s\",", $0}' | sed 's/,$//')
echo "$PAYLOAD" | jq "
  map(select(.name | IN(${NAME_FILTER})))
  | group_by(.state) | map({state: .[0].state, count: length})"
```

Halt if any required check is `FAILURE`, `CANCELLED`, or `SKIPPED`. A green `CodeRabbit` check is no verdict by itself: it also counts as passed when the review was skipped, paused, or had no allowance left. `run.sh pr status` of the `ship-pr-cycle` skill says which.

### 3. CodeRabbit cleanliness

The required check says that CodeRabbit finished, not that it found nothing.
This helper counts what is still open; the merge gate runs it as well:

```bash
.claude/hooks/_pr-cr-findings.sh "$PR"
```

Exit 0 means that all four counts are zero. Any other exit halts the merge.

- **Open threads** on the current commit: fix them, or answer them with
  evidence.
- **Stranded threads**, outdated but not resolved. GitHub calls a thread
  outdated once its line changed, which does not mean that the finding was
  fixed. Check the fix, then answer and close the thread.
- **Failed pre-merge checks** in CodeRabbit's summary comment. Warnings and
  inconclusive checks are listed for information and do not count, since
  CodeRabbit approves in spite of them.
- **Findings outside the diff**, which CodeRabbit writes into the review's text
  because it cannot attach them to a line.

`run.sh pr status` of the `ship-pr-cycle` skill lists the same items, each with
the command that answers it. Never close a thread without an answer.

### 4a. Change requests

`run.sh pr status` also lists the change requests that still stand. One stands
until that reviewer approves or the request is dismissed. Halt on any, and do
not dismiss one to get past it. The exception is CodeRabbit's own request on an
earlier commit, when it has read the last one and nothing is open: status names
it and still exits 0, because the gate below asks CodeRabbit for the approval
that takes it back.

### 4a+. The repository's own checks (#2733) — `.claude/hooks/*-pre-merge.sh`

Once the wrapper's own checks of the pull request have passed, and before the
approval gate below, which can post a comment, `run.sh` runs the repository's
own pre-merge hooks: every `.claude/hooks/*-pre-merge.sh`, in name order, on
both the immediate and the `--auto` path. Each gets two arguments: the pull
request's number and the head that the wrapper verified.

A hook that fails refuses the merge. Nothing is merged or armed, what the hook
printed is shown, and the wrapper exits 3 (its own refusals exit 2). A hook
file that can't run refuses as well (no executable bit, or a link to
nowhere): a check that can't run hasn't passed. A repository without such a
file merges as before.

The hooks that run are those of the checkout that the wrapper runs in. Run it
from a current checkout of the default branch: a checkout that is behind may
lack a hook that main has, and one that stands on the pull request's head is
refused, since the pull request would be judged by its own copy. With `--auto`
the hooks judge the head at the arming only. GitHub merges a later push
without them, and a pull request that was armed before stays armed when a
hook refuses: disarm it with `gh pr merge --disable-auto <number>`.

What a hook checks is the repository's own business, such as a generated wiki
that has to cover the code of the pull request. It should say what is wrong
and how to mend it, since its output is all that the person merging sees. The
post-merge hooks of step 8, `*-post-merge.sh`, can only warn, because by then
the merge has landed.

### 4b. Approving-review gate (#2567) — `_approval-gate.sh`

`run.sh` refuses (both immediate and `--auto` paths) unless a bot listed
in the SSOT policy `.github/approval-policy.yml` — **read from the repo's
default branch via the contents API, never the working tree** (a PR
branch cannot edit its own gate; a release-branch PR still answers to
the default branch's policy) — has an **APPROVED review
record on the final head** (latest *decisive* review per reviewer:
APPROVED/CHANGES_REQUESTED/DISMISSED; COMMENTED records are ignored per
GitHub's own semantics, commit-pinned — a stale APPROVED on an earlier
commit or one superseded by CHANGES_REQUESTED does not count).
CodeRabbit sometimes converges without posting the record (evidence
table in the policy file): when `_pr-cr-findings.sh` reports all four
buckets clean AND the pinned head carries a positive review signal —
a policy-bot review record on that exact sha, or the sha inside a
policy-bot comment, in NEITHER case carrying CodeRabbit's rate-limit
notice (that notice quotes the head sha while announcing the review
did NOT run — both legs exclude it since r2; the fail-open CodeRabbit
*check* is equally untrusted) — the gate
posts `@coderabbitai approve` and waits for the real record. It never
nudges a findings-bearing or unreviewed head — that would launder the
state it exists to block. NOTE: the nudge is a public PR comment posted
before the operator prompt (running the wrapper is merge intent). Both
merge calls pass `--match-head-commit` with the gate-verified sha: the
immediate merge is refused if the head moved since verification, and
the `--auto` arm validates the pin at the ARM call only — once armed,
post-arm drift is governed by the branch ruleset (see the drift note
near the top of this file).
Audited escape: `APPROVAL_GATE_SKIP=1` (fail-closed if the skip cannot
be audit-logged via `_lib/pipeline-skip.sh`).

**Ruleset flip (deferred activation):** once this wrapper flow has
proven itself over a few merges, mirror the policy platform-side —
branch ruleset on `main`: require 1 approving review (GitHub blocks
author self-approval; CodeRabbit satisfies it via
`request_changes_workflow: true`). The wrapper gate stays on afterwards:
it is what un-deadlocks the converged-but-unrecorded shape by nudging.

### 5. User confirmation GATE

Skip this where the repository's own rules (its CLAUDE.md, or the
`domain-extension.md` of its `ship-pr-cycle` skill) let you merge by yourself
once the review and the checks are in. Everywhere else, present a one-line
summary:

```
✓ all required checks green (per `.github/required-checks-list.yml`) · ✓ no unresolved threads · Ready to merge?
```

**Wait for the user to type `go` / `merge` / `ship it` / equivalent.** Silence is not consent; partial answers ("looks good") are not consent. Re-ask if ambiguous.

### 6. Merge

```bash
# v4.5.E: --delete-branch is NON-NEGOTIABLE. delete-branch-on-close.yml is
# disabled during the Actions cap (#366), so without this flag the remote
# branch lingers until someone remembers to `git push origin :branch-name`.
gh pr merge "$PR" --squash --delete-branch
```

### 7. Post-merge housekeeping

`run.sh` does this after every merge it makes:

```bash
git checkout main
git pull --ff-only
git fetch --prune origin
```

The prune drops the remote-tracking refs of branches GitHub deleted, this
PR's head among them, so `git branch -r` lists only live branches (#2699). A
failed prune warns and the wrapper goes on, since the merge has landed.

v4.5.E + v4.6.B: during the GitHub Actions cap (#366), ALL repo workflows are `disabled_manually` at the repo level (verify with `gh workflow list --all`) — this is the repo-state toggle, not an `if: false` guard inside the YAML. So `auto-close-parent.yml` and the Status=Done sync inside `project-automation.yml` don't fire on merge, even though their YAML jobs still have active `if:` conditions. Built-in Projects workflow usually handles Status=Done on close, BUT v4.0 memory says it's observed to miss issues closed via `Closes #N`. Fire BOTH explicitly for every closed sub-issue (v4.6.B belt-and-suspenders):

```bash
# Each `Closes #N` in the PR body became a closed issue on merge.
# Iterate them; fire Status=Done explicitly + fire auto-close-parent.
for n in $(gh pr view "$PR" --json closingIssuesReferences -q '.closingIssuesReferences[].number'); do
  .claude/local-backups/project-board-sync.sh --on-close "$n"  # v4.6.B
  .claude/hooks/auto-close-parent.sh "$n"
done
# Also fire --on-close on the PR itself (built-in usually does, belt+suspenders)
.claude/local-backups/project-board-sync.sh --on-close "$PR"
```

This mirrors `auto-close-parent.yml`'s behavior — epic auto-closes when its last sub-issue closes, Status=Done applied on the board. Idempotent: if the parent was already closed or still has open sub-issues, the helper no-ops.

### 8. Post-merge DEPLOY — merging is NOT deploying

**v4.0 lesson (2026-04-19):** I shipped v4.0 by merging + tagging + running the release workflow and declared it "done" while the running containers were still on pre-v4.0 compose pins (mem_limit=0, ports on `0.0.0.0`, an image on a moving `:main` tag, alert rules missing). Code on main ≠ changes on the box. Running system stays at the PRE-merge compose state until explicit recreate. Do not skip this step ever.

Classify the PR's diff to decide what to recreate:

```bash
# Resolve the exact merge commit SHA from the PR — deterministic regardless of
# other merges racing into main after yours. CR #357: `HEAD~1` on a busy main
# can point at someone ELSE's merge, diff-ing the wrong baseline and missing
# (or over-stating) the stacks that need a recreate.
MERGE_SHA=$(gh pr view "$PR" --json mergeCommit --jq '.mergeCommit.oid')
# Which stacks did this specific merge actually touch? (alphabetical set — dep order applied below)
TOUCHED=$(git diff "${MERGE_SHA}^" "$MERGE_SHA" --name-only -- 'stacks/*/compose.yaml' | awk -F/ '{print $2}' | sort -u)
# Compose + config + script changes that need a deploy (informational)
git diff "${MERGE_SHA}^" "$MERGE_SHA" --name-only -- 'stacks/**' 'config/**' 'scripts/maintain.sh' 'scripts/restore.sh'
```

If `TOUCHED` is non-empty (compose changed), recreate in dependency order. Don't just `for s in $TOUCHED` — that's alphabetical and breaks cross-stack deps (e.g. a reverse proxy must come up AFTER the auth service it fronts is healthy, or it serves 502s). The canonical order is the consumer's own restore order, for example a `STACKS=(auth proxy app-a app-b monitoring dashboards)` list in its restore script — iterate THAT list and skip anything not in `TOUCHED`.

**v4.7.D (#411) — the consumer's post-merge hooks.** The merge then runs the consumer's own post-merge hooks: every executable `.claude/hooks/*-post-merge.sh`, such as an image scan when a compose image changed. Each consumer decides what its hooks check and how they report; this skill runs each one, in name order, against the pre-merge SHA, and reports any non-zero exit without blocking the merge. `run.sh` does the same.

```bash
# Every consumer post-merge hook, given the pre-merge SHA:
for h in .claude/hooks/*-post-merge.sh; do
  [ -x "$h" ] || continue
  "$h" "${MERGE_SHA}^" || echo "⚠ ${h##*/} exited $? — not blocking the merge" >&2
done
```

```bash
# Pre-deploy snapshot — capture state BEFORE the recreate so the post-diff is meaningful
docker ps --format '{{.Names}} {{.Image}} {{.Status}}' | sort > /tmp/pre-deploy-ps.txt
docker stats --no-stream --format "{{.Name}}\t{{.CPUPerc}}\t{{.MemUsage}}" | sort > /tmp/pre-deploy-stats.txt

# Dependency-ordered recreate — the consumer's own restore order (an example)
DEPLOY_ORDER=(auth proxy app-a app-b monitoring dashboards)
for s in "${DEPLOY_ORDER[@]}"; do
  # Skip stacks not touched by this merge
  grep -qx "$s" <<<"$TOUCHED" || continue
  docker compose --env-file config.env -f "stacks/$s/compose.yaml" up -d --force-recreate
done

# Wait for health to settle (60-90s typical)
# Verify the SPECIFIC changes that shipped actually took effect — not just "healthy"
# Examples, adjust per PR scope:
#   * resource limits    → `docker inspect <c> --format '{{.HostConfig.Memory}}'` must be >0 for every container
#   * loopback bindings  → `lsof -iTCP:<port> -sTCP:LISTEN` should show `localhost:` not `*:`
#   * a digest pin       → `docker inspect <c> --format '{{.Config.Image}}'` should contain `@sha256:`
#   * new scrape targets → `curl /api/v1/targets | jq '.data.activeTargets | length'` matches expected
#   * new alert rules    → `curl /api/v1/rules` includes expected alert names
#   * a textfile metric  → `curl <node-exporter>/metrics | grep <metric_prefix>` appears after the job's first run
```

**v4.11 #452/#453 — run the drift detector AFTER recreates as the canonical "deploy matches main" assertion.** Per-change checks above prove individual features landed; the detector proves no stack was missed. Anchor case: a Renovate auto-merge once left a container on its old pin for 8 hours, until a manual recreate; the detector would have surfaced that at session start.

```bash
.claude/hooks/check-deploy-drift.sh
# Exit 0 = every running container matches its compose.yaml image pin.
# Exit 1 = drift listed — recreate the named stack(s) before declaring deploy done.
# Exit 2 = tooling unavailable (docker daemon down, yq/docker missing). Deploy
#         verification did NOT run — DO NOT declare deploy done. Investigate the
#         missing tool/daemon, restore it, re-run the hook. If blocked, mark
#         the deploy as requiring manual verification before proceeding.
```

If the change is config-only (a Prometheus or Alertmanager rules file, say), first bring the file on disk up to date: re-render any changed config the repo builds from its secrets store, with the repo's own tooling, and never write secrets into it by hand. Only then signal the services. CR #357: `/-/reload` re-reads the file on disk, so a reload before the re-render reloads the old file and the deploy is a no-op.

```bash
# Signal the running services to re-read the refreshed files.
# `-m 3` timeout so an unhealthy endpoint can't hang the runbook.
curl -fsS -m 3 -X POST http://127.0.0.1:9090/-/reload   # Prometheus
curl -fsS -m 3 -X POST http://127.0.0.1:9093/-/reload   # Alertmanager
# A service with no reload endpoint needs a recreate, through the consumer's own deploy tooling.
# Loki accepts SIGHUP — `docker kill --signal SIGHUP loki` if its config changed.
```

### 9. Post-deploy end-to-end verify — the consumer's real user path

Containers "healthy" per healthcheck ≠ the stack is doing its job. After any deploy that touches the consumer's user-facing path, run the consumer's own end-to-end check, which its CLAUDE.md names: a client probe, a scripted request, a smoke test. Prefer a scripted check to asking the user to try it by hand.

1. **Run the consumer's end-to-end check** and wait for its verdict.
2. Tail the recent logs of the services on that path, in a short window (the last 3-5 minutes):

```bash
# The services on the user-facing path, in request order (an example)
for c in proxy auth app-a app-b; do
  echo "=== $c ==="
  docker logs "$c" --since 3m 2>&1 | tail -15
done
```

1. Verify the expected shape: each service did its part of the request, and nothing alarming shows (5xx from the proxy, reconnect loops, OOM kills).
1. Some upstream noise is normal, such as a few timeouts from third-party sources. Flag only systemic failures: every source failing, an empty result, database reconnects, OOM kills.

Gate "deploy done" on a passing end-to-end check. Do NOT declare the PR shipped until this passes.

### 10. Tag + release (only after Step 9 passes)

If the milestone is now fully closed, prompt the user about tagging. Tagging before Step 9 ships broken user-facing state with a version stamp.

**10a. Tag eligibility check.** All three of the following must be true (no standalone `jq` needed — `gh --jq` uses embedded gojq):
- All sub-issues of the milestone closed — check with:

  ```bash
  # Capture command substitution + check exit separately — otherwise a
  # gh auth/network failure yields empty stdout and the `[ -eq 0 ]`
  # check emits a cryptic "integer expression expected" instead of the
  # clear "could not verify milestone state" message below.
  if ! OPEN_COUNT=$(gh issue list --milestone "vX.Y" --state open --json number --jq 'length'); then
      echo "gh issue list failed — cannot verify milestone; fix auth/network and retry" >&2
      exit 2
  fi
  [ "$OPEN_COUNT" -eq 0 ] || { echo "milestone has $OPEN_COUNT open subs" >&2; exit 2; }
  ```

- Step 8 deploy-verify passed — invoke the check directly and require exit 0:

  ```bash
  .claude/hooks/check-deploy-drift.sh || { echo "deploy-verify failed — run health-check + fix drift before tagging" >&2; exit 2; }
  ```

  (v4.22 will add a `.last-run/check-deploy-drift.ts` marker so session-start can surface staleness; until then the live invocation above is the source of truth.)
- Step 9's end-to-end check passed

**10b. Tag + push** (requires user confirmation at each step):

```bash
TAG="vX.Y.Z"
git tag -a "$TAG" -m "$TAG: <one-line summary>

<body from merge-commit message or hand-written>" || { echo "git tag $TAG failed — check: (a) tag already exists (git tag -l $TAG), (b) signing key available, (c) HEAD at intended commit" >&2; exit 2; }
git push origin "$TAG" || { echo "git push failed — tag not on origin; Step 10c will refuse" >&2; exit 2; }
```

(10c's `auto-release.sh` independently re-verifies tag presence on origin via `git ls-remote --tags` and exits 2 with a clear message if the push didn't land — so a silent push failure can't progress to release creation.)

**10c. Release creation — v4.20 (#506):**

When `ACTIONS_MODE=remote`, `.github/workflows/release.yml` fires automatically on tag push; skip this step. When `ACTIONS_MODE=local` (current cap-deferral default as of 2026-04; re-check posture after 2026-05-01 restore window), the workflow is disabled — the local replica must be invoked explicitly:

```bash
# Invokes gh release create with the tag's annotated message as body.
# Auto-no-ops if release already exists (idempotent).
# Auto-skips if ACTIONS_MODE=remote (release.yml is authoritative).
.claude/local-backups/auto-release.sh "$TAG"
```

Optional args:
- `--notes-file <path>` — custom release body (overrides the annotated tag message)
- `--title <string>` — release title (default: the tag name)

The replica's behavior mirrors `release.yml`:
- Verifies tag exists locally + on remote before running
- Defaults body to tag message body (falls back to commit message if the extracted tag body is empty — e.g. lightweight tag or annotated tag with subject only)
- Writes `.last-run/auto-release.ts` on both release-created and release-already-exists paths (not on `ACTIONS_MODE=remote` skip or on failure) — session-start uses this for staleness surfacing.

## What this skill does NOT do

- Define the required status checks (branch protection enforces; Step 2 does a presence+state sanity check against those names but does not re-implement the gate)
- Re-verify per-hook pre-commit state (local hooks already ran at commit-time)
- Merge without the user's confirmation, even a trivial PR, unless the repository's own rules waive it (Step 5)
- Force-push / amend published commits / rewrite history
- Review the code (the branch had its local review before the push, and CodeRabbit reviewed the pull request)

## When to override the halts

- Transient check failure (runner 504, rate-limit, flaky test): `gh run rerun <id>` then retry the skill
- CodeRabbit has no review left: `run.sh pr wait` of the `ship-pr-cycle` skill asks for it again once the allowance is back. Do not merge on the review of an earlier commit
- `CHANGES_REQUESTED` reviews from a human who has since resolved off-channel: ask them to either mark the review dismissed or resolve inline before proceeding

## Auto-continue

- **Merged** → `git checkout main && git pull --ff-only && git fetch --prune origin` (`run.sh` runs these); fire epic auto-close + (during Actions cap) board-sync for each `Closes #N`; if compose/config changed, run the post-merge deploy + verify before declaring done.
- **Merge blocked (BLOCKED / UNSTABLE / BEHIND)** → report the specific blocker; do NOT retry verbatim. Fix a failed required check on this branch.
- **Tag eligible (milestone closed + deploy verified)** → prompt the operator before tagging; never tag before post-deploy e2e passes.
