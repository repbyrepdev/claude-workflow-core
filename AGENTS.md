# AGENTS.md

Single source of truth for **non-Claude CLI agents** working in this repo
(GitHub Copilot, Gemini CLI, OpenAI Codex). Claude Code itself is configured
separately via `CLAUDE.md` plus the plugin's own skills and hooks.

## Repo purpose

`claude-workflow-core` is dual-purpose:

- A **Claude Code plugin** — portable workflow skills + session-resilience
  hooks shared across consumer repos (media-server, pricing-team-toolkit).
- A **pre-commit hooks repo** (`pre-commit-hooks/`) those consumers install.

It is its own first consumer — it dogfoods every skill, hook, and gate it
ships. See `README.md` for the inventory and `CLAUDE.md` for the full
workflow contract.

## Reviewer contract

When invoked as a **code reviewer**, you are READ-ONLY — do **not** modify
files; return findings only.

The output contract is defined by the reviewer definitions under `agents/`
(each `*-readonly.md`) — they are canonical, so follow them exactly rather
than the summary here. Emit a JSON array of findings (empty `[]` if clean),
each of the shape:

```
{severity: high|medium|low, file: <path>, line: <number|null>, category: <string>, description: <1-2 sentences; fold any suggested change into this field>, confidence: 0-10}
```

`line` is the single source line for the finding, or `null` when it does not
map to one line (a missing file, or a structural / whole-file issue).

Review only the diff on the current branch (`git diff main...HEAD`), not
pre-existing code. The per-agent lenses:

| Agent | Lens |
| --- | --- |
| `code-reviewer-readonly.md` | Correctness, project-guideline adherence |
| `code-simplifier-readonly.md` | Clarity, dead code, redundancy |
| `comment-analyzer-readonly.md` | Comment accuracy vs code |
| `pr-test-analyzer-readonly.md` | Test coverage + edge-case gaps |
| `security-review-readonly.md` | High-confidence vulnerabilities only |
| `silent-failure-hunter-readonly.md` | Swallowed errors / bad fallbacks |

## Per-CLI invocation context

| CLI | Config | Notes |
| --- | --- | --- |
| **GitHub Copilot** | `.github/copilot-instructions.md` | Delegates here; see the Phase 0.5 section below |
| **Gemini CLI** | `.gemini/policy.toml`, `.gemini/settings.json` | Free-tier review lane |
| **OpenAI Codex** | `.codex/config.toml` | Scoped for a future Phase 0.7 — **not yet wired**; ChatGPT-Plus auth, gpt-5.x review models |

All three default to their best free / already-paid tier — never a paid API
key unless the operator opts in explicitly.

### When invoked as Copilot (Phase 0.5)

Phase 0.5 is the cheap pre-screen that runs BEFORE the Claude Phase 1 review
agents. As Copilot you:

- Draft commit / PR / issue bodies on request (0x premium-multiplier models).
- Flag only obvious, high-signal issues — Phase 1 does the deep pass.
- Never push, merge, or open / close issues; the operator drives those
  through the plugin skills.

## Conventions

Reference the SSOT rather than restating it here:

- Commits: `.github/commit-template.yml`
- Labels: `.github/labels.yml`
- Required checks: `.github/required-checks-list.yml`
- PR body: `.github/pull_request_template.md`
- Review pipeline: `skills/ship-pr-cycle/SKILL.md`

### The async Phase-1 panel hooks are REMOVED — do not reintroduce naively (#2564)

Four hook registrations (`phase1-log-pending-gate`,
`phase1-directive-pending-guard`, `phase1-post-agent-nudge`,
`phase1-launch-completeness-gate`) were deleted from operator settings on
2026-08-24. They assumed the `Agent` tool returned synchronously; the harness
runs agents asynchronously now, so the nudge fired at *launch*, the gate
demanded findings from agents that had not read a file yet, and the pair
stacked into a deadlock whose only exit pressured the operator into
fabricating review records — the exact dishonesty the gate exists to prevent.
The full post-mortem lives at the top of
`hooks/phase1-directive-pending-guard.sh` (pinned `auto-register: false` so
`register-hook.sh --all-auto-register` cannot silently reinstate it). If a
panel is ever rebuilt: key pending-state on agent **completion**, never let a
guard block the command that clears it, and keep `Read` available to
subagents.

### `# audits:` header for repo-wide meta-lint suites (#2572 — LIVE)

A bats file that POLICY-AUDITS many files (a repo-wide meta-lint) must not
claim `# covers:` on them — that hands out false behavioral-test credit in
`test.sh --coverage` and the mirror-drift gate (`test-touched.sh` only ROUTES;
it grants no credit). Declare `# audits: <paths…>`
instead. Both headers are per-file and space-separated, and all four consumers
read only the FIRST line of each (`grep -m1`) — a second `covers:` line is
ignored, not merged. `test.sh --coverage` used to read every line, so a path
on a second line earned coverage credit while never routing or satisfying the
commit gate; it now reads the first, like everything else.

```bash
# covers: _lib/event-frontmatter.sh    ← what this file EXECUTES
# audits: hooks/*.sh                   ← what it SWEEPS but never runs
```

The two headers answer different questions, and the four consumers read
them differently:

| consumer | `covers:` | `audits:` |
|---|---|---|
| `test-touched.sh` (routing) | re-run | **re-run** |
| `test.sh --coverage` (credit) | counts | ignored |
| `refresh-from-source.sh` drift gate (credit) | accepts as the verifying test | ignored |
| `pre-commit-hooks/bats-gate.sh` (commit gate) | satisfies it | ignored |

Routing on both is the point: an audit must re-run when something it
polices changes. Crediting only `covers:` is equally the point: an audit
that swept 40 mirror hooks without executing one of them would otherwise
tell the drift gate they were all verified.

**Before migrating a suite off `covers:`**, note the fourth row: `bats-gate.sh`
refuses to commit a touched `.sh` that no suite *covers*. Moving 40 hook
paths from `covers:` to `audits:` strips them of their only claim and blocks
every commit that touches them. Migrate only paths that another suite
already covers, or that carry `# bats-required: 0`.

`audits:` entries are globs (`hooks/*.sh`). `covers:` entries are exact
paths, matched literally by all four consumers. A file may carry both, one,
or neither — a suite with only `audits:` routes correctly and simply
contributes no coverage, which is accurate.

First user: `.claude/tests/_lib/event-frontmatter-audit.bats`.

### Assertions must fail on every bash (#2631)

bats reports a failed test through an `ERR` trap. On **bash 3.2** — the 2007
build macOS ships at `/bin/bash`, frozen because bash 4.0 relicensed to
GPLv3 — a failing bare `[[ ]]` fires neither that trap nor `set -e`, so the
test PASSES anyway:

```bash
/bin/bash -c 'set -eET; trap "echo TRAP" ERR; [[ a == b ]]; echo REACHED'
# → REACHED          (bash 5 prints TRAP and stops)
```

A bare `[[ ]]` therefore only fails a test when it happens to be the block's
**last command**. An assertion whose enforcement depends on its position is
not an assertion — 749 such no-ops existed across 96 files when this was
found, and 8 of them were hiding something false.

Write assertions in a form that fails everywhere:

```bash
[ "$status" -eq 0 ]                       # single-bracket builtin
[[ $output == *x* ]] || return 1          # the `||` supplies the failure
case "$output" in *x*) ;; *) return 1 ;; esac
assert_output_contains "x"                # helper returning non-zero
```

`&&` is **not** one of them. In `[[ a == b ]] && cmd` the failing `[[ ]]` is
a non-last member of an AND-list, so it fires neither the trap nor `set -e`
— on *any* bash, 3.2 through 5. It reads like a guard and is not one.

Put the guard in **command position**, before any trailing comment:

```bash
[[ $output == *x* ]] || return 1   # what this checks     ← guard runs
[[ $output == *x* ]]   # what this checks || return 1     ← guard is a COMMENT
```

31 assertions shipped in the second shape. It is self-concealing: the `||`
inside the comment also satisfied a detector that scanned the whole line, so
the audit reported them clean.

`&&` counts only when its right-hand side is control flow (`&& return`,
`&& break`). `|| return 0` does **not** count: the fallback fires exactly
when the condition failed, and hands back success.

### The boundary this stops at

The gate exempts the **last command** of a block, because bats takes the
block's final exit status — so a bare `[[ ]]` there does fail (verified on
3.2 and 5). It is still position-dependent: add one line after it and the
assertion silently dies. By the rule above, that is not an assertion.

Closing it means appending `|| return 1` to **927** last-position assertions
(measured), and would let the detector drop its command-position bookkeeping
entirely — the rule collapses to "a bare `[[ ]]` is never acceptable". That
is the right end state and a purely mechanical follow-up; it was kept out of
the PR that established the rule so the rule would not be buried under its
own migration. Reasoning also recorded in `_lib/bats-assertion-check.sh`.

Enforced mechanically, in layers:

1. **`pre-commit-hooks/bats-assertion-gate.sh`** refuses *any* such
   assertion in a staged `.bats` file. The invariant is absolute — zero,
   everywhere — so there is no baseline file and nothing to launder. It
   scans the staged blob, not the worktree.
2. **`bats-assertion-gate.sh --all`** sweeps the whole suite; a test asserts
   the repo-wide count is 0.
3. **`scripts/test.sh --shell <bash>`** runs the suite under a chosen shell,
   after verifying that shell actually took effect (bats re-execs
   `#!/usr/bin/env bash` helpers, so PATH — not the invocation — decides what
   interprets an assertion):

   ```bash
   TEST_SH_FULL_OK=1 scripts/test.sh --shell /bin/bash              # 3.2
   TEST_SH_FULL_OK=1 scripts/test.sh --shell "$(brew --prefix)/bin/bash"
   ```

   **Neither run implies the other — they check different things.** Run both.

   | | what a green run proves | what it cannot prove |
   |---|---|---|
   | bash 3.2 | no bash-4-only syntax anywhere | that the assertions bite — the no-op forms pass here |
   | bash 5 | every assertion can actually fail | that the suite parses on 3.2 |

   The earlier claim "green on 3.2 implies green on 4, 5 and GitHub runners"
   was backwards for assertion enforcement, since 3.2 is the more *permissive*
   harness for that property. But simply reversing it is also wrong: bash-4
   syntax (`declare -A`, `${v^^}`, `&>>`) parses on 5 and dies on 3.2, so
   green on 5 implies nothing about 3.2 either. Two shells, two properties.

### Every bash file runs on bash 3.2 (#2645)

Consumers run these scripts on stock macOS, where **both** `/bin/bash` and
`#!/usr/bin/env bash` are bash 3.2 (`env` resolves through `PATH`). A shebang
is therefore no promise about which bash runs a file, and it buys no
exemption: `_lib/bash4-features-check.sh`, which both the commit gate and the
PreToolUse write guard use, refuses a bash 4.0+ feature in **any** bash file,
whatever its shebang. That includes a `.sh` file with no shebang at all: a
sourced helper runs under whichever bash sources it. Only a file whose
shebang names another interpreter (`sh`, `bats`, `python3`) is out of scope.

The one way to use bash 4 is to say so and to stop older shells before they
parse the code:

```bash
#!/usr/bin/env bash
# bash4-required: associative arrays index the cache by key
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/../_lib/require-bash4.sh"
```

The declaration needs a reason, and `_lib/require-bash4.sh` must be the
file's first command (only `set` lines may come before it). Under bash < 4 it
exits non-zero with "needs bash 4+ … brew install bash". The gates refuse a
declaration without that guard, and a guard without the declaration does
not allow bash 4. The per-feature `# bash4-waiver: <key> <reason>` stays for
a single guarded use that has a 3.2 fallback.

The weekly baseline proves it by running (#2645 item 4). The scheduler that
`scripts/install-bats-baseline-scheduler.sh --install` writes runs the whole
suite twice, through `scripts/test.sh --baseline --shell`: under `/bin/bash`
(3.2) and under Homebrew's bash. Every row of `.claude/logs/bats-run.jsonl`
records the bash it ran under (`shell`, `shell_major`), and the push gate's
7-day baseline arm (`_lib/bats-baseline.sh`) counts a file only when the
latest bash-3.2 row AND the latest modern-bash row at its content both
passed: one shell's pass can never mask the other's failure. Bats does not
run in GitHub Actions (owner decision, #2642), so this local run is the
backstop.
