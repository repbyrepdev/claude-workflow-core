#!/usr/bin/env bats
# covers: skills/cr-plan/run.sh skills/cr-resolve-conflict/run.sh skills/github-epic-creation/run.sh skills/github-pr-creation/run.sh skills/prove-yourself-audit/run.sh skills/bootstrap-repo/run.sh skills/_lib/skill-common.sh
#
# v0.30.H (#196 slice 2): bats coverage for the 6 highest-risk untested skill
# wrappers (they invoke gh/git and write to disk). Two contracts are locked:
#   1. Each wrapper `export SKILL_WRAPPER=1` — the whole reason these run.sh
#      files exist (so their nested gh/git calls pass skill-bypass-guard). A
#      dropped export silently re-breaks every restricted call the skill makes.
#   2. Arg-validation fails CLOSED (exit 2) on missing/bad args — these paths
#      run BEFORE any gh/network call, so they're testable without mocking gh.
#
# Scope note: the wrappers' happy paths make live gh/git calls (PR/issue
# creation, CR polling) that need a real GitHub remote + auth, so they are out
# of scope for a unit test; the SKILL_WRAPPER contract + the fail-closed
# arg-validation are the high-value, hermetically-testable surface.

setup() {
	REPO="$(cd "${BATS_TEST_DIRNAME}/../../.." && pwd)"
	[ -d "$REPO/skills" ]
}

_wrapper() { echo "$REPO/skills/$1/run.sh"; }

@test "all 6 high-risk skill wrappers export SKILL_WRAPPER=1 (bypass-guard contract)" {
	local s r
	for s in cr-plan cr-resolve-conflict github-epic-creation github-pr-creation prove-yourself-audit bootstrap-repo; do
		r=$(_wrapper "$s")
		[ -f "$r" ] || {
			echo "missing wrapper: $r" >&2
			return 1
		}
		grep -qE '^[[:space:]]*export SKILL_WRAPPER=1[[:space:]]*$' "$r" || {
			echo "$s/run.sh does not 'export SKILL_WRAPPER=1'" >&2
			return 1
		}
	done
}

@test "bootstrap-repo: missing target dir exits 2 with usage (behavior, not grep)" {
	# CR #223: the SKILL_WRAPPER grep above is a source-presence check; pair it
	# with an EXECUTED behavior assertion for the new bootstrap-repo wrapper.
	# Run from a throwaway cwd (the wrapper execs scripts/bootstrap-repo.sh,
	# which exits 2 BEFORE any gh/network call when no <target-dir> is given).
	local tmp
	tmp=$(mktemp -d -t bsr-wrap.XXXXXX) || return 1
	run bash -c "cd '$tmp' && bash '$(_wrapper bootstrap-repo)'"
	# Assert FIRST, clean up AFTER — and make cleanup non-fatal so a failed rm
	# (or an already-removed dir) can't mask the assertions below (CR-CLI r6).
	[ "$status" -eq 2 ]
	# Pin the missing-target arg-guard specifically (the usage line + the error).
	[[ $output == *"missing target directory"* ]] || return 1
	[[ $output == *"usage"* ]] || return 1
	if [ -d "$tmp" ] && [[ $tmp == */bsr-wrap.* ]]; then rm -rf "$tmp"; fi
}

@test "cr-plan: --help exits 0 with usage" {
	run bash "$(_wrapper cr-plan)" --help
	[ "$status" -eq 0 ]
	[[ $output == *"Usage"* ]] || [[ $output == *"usage"* ]]
}

@test "cr-plan: invalid/missing issue arg exits 2 with usage" {
	# A single non-flag token leaves issue="${2:-}" empty, so the missing-args
	# guard (run.sh ~L74) fires the Usage exit-2 path. (The unknown-subcommand
	# *) branch needs a valid issue number, which pulls in gh — not hermetically
	# testable, so this locks the missing/invalid-issue-arg guard it actually
	# reaches, pinned by the Usage message.)
	run bash "$(_wrapper cr-plan)" definitely-not-a-real-subcommand
	[ "$status" -eq 2 ]
	[[ $output == *"Usage"* ]] || [[ $output == *"usage"* ]]
}

@test "cr-resolve-conflict: --pr with no value exits 2" {
	run bash -c "cd '$REPO' && bash '$(_wrapper cr-resolve-conflict)' --pr"
	[ "$status" -eq 2 ]
	[[ $output == *"--pr"* ]]
}

@test "github-pr-creation: --title with no value exits 2" {
	run bash -c "cd '$REPO' && bash '$(_wrapper github-pr-creation)' --title"
	[ "$status" -eq 2 ]
	[[ $output == *"--title"* ]]
}

@test "github-epic-creation: --title with no value exits 2" {
	run bash -c "cd '$REPO' && bash '$(_wrapper github-epic-creation)' --title"
	[ "$status" -eq 2 ]
	# Pin the --title arg-guard specifically (a downstream empty-TITLE check
	# also exits 2, so without this the test would pass even if the guard went).
	[[ $output == *"--title"* ]]
}

@test "prove-yourself-audit: --help exits 0" {
	run bash "$(_wrapper prove-yourself-audit)" --help
	[ "$status" -eq 0 ]
}

@test "prove-yourself-audit: unknown action exits 2" {
	run bash -c "cd '$REPO' && bash '$(_wrapper prove-yourself-audit)' not-a-real-action"
	[ "$status" -eq 2 ]
	# Pin the unknown-action *) branch (distinct from the missing-jq exit 2).
	[[ $output == *"unknown subcommand"* ]]
}

@test "prove-yourself-audit: record-fix --covers-count N writes covers_count:N to the audit log (#238)" {
	# #238 (pr-test-analyzer r1, crit-8): _append_tracked_audit must PERSIST
	# covers_count so the pre-push-gate's CR-coverage sum honors `--covers-count N`
	# (was always null → defaulted to 1, silently dropping multi-finding coverage).
	# Functional WRITER test — proves the producer (run.sh) writes the field the
	# consumer (cr_phase2_clean_for_sha) reads; would FAIL if the run.sh fix were
	# reverted (the prior bats hand-wrote the audit, so the writer was untested).
	# Fail CLOSED, not skip-as-pass: a skipped test counts as a bats "pass", so
	# skipping on missing jq would silently neuter this writer-coverage contract.
	# [#238 phase2 r1, CR major]
	command -v jq >/dev/null 2>&1 || {
		echo "jq required for the prove-yourself-audit covers_count contract test" >&2
		return 1
	}
	local repo audit
	repo=$(mktemp -d -t pycovers.XXXXXX)
	(cd "$repo" && git init -q && git config user.email t@t.t && git config user.name t && git commit -q --allow-empty -m init)
	run bash -c "cd '$repo' && bash '$(_wrapper prove-yourself-audit)' record-fix --source cr --severity minor --covers-count 3 --finding-id t238 --finding-text x --fix-summary y --retest-cmd true --retest-rc 0"
	[ "$status" -eq 0 ]
	# CLI success-message contract — not just exit status + audit side-effect
	# (#238 phase2 r2/3, CR minor). Asserted on this first `run` before the jq
	# `run` below overwrites $output.
	[[ $output == *"Recorded fix"* ]] || return 1
	audit="$repo/.claude/audit/prove-yourself.jsonl"
	[ -f "$audit" ]
	run jq -rs '[.[] | select(.finding_id=="t238")] | last | .covers_count' "$audit"
	[ "$status" -eq 0 ]
	[ "$output" = "3" ]
	[ -d "$repo" ] && [[ $repo == */pycovers.* ]] && rm -rf "$repo"
}

@test "skill-common: inherited SKC_ASSUME_YES=1 cannot auto-approve (#2544 env-bypass)" {
	# A parent exporting SKC_ASSUME_YES=1 auto-approved every wrapper with no
	# --yes typed (and the log line even claimed "via --yes"). The lib unsets
	# it at source time; wrappers assign it AFTER parsing argv, so the real
	# --yes path is untouched — both directions pinned here.
	run env SKC_ASSUME_YES=1 bash -c "echo '' | { source '$REPO/skills/_lib/skill-common.sh' && skc_approve_or_exit 'x'; }"
	[ "$status" -eq 2 ] || {
		echo "inherited env SKC_ASSUME_YES bypassed approval (rc=$status). output: $output"
		return 1
	}
	[[ $output == *"non-interactive run without --yes"* ]] || {
		echo "expected the non-interactive refusal, got: '$output'"
		return 1
	}
	# regression: wrapper-local assignment AFTER source still approves
	run bash -c "echo '' | { source '$REPO/skills/_lib/skill-common.sh' && SKC_ASSUME_YES=1 && skc_approve_or_exit 'x'; }"
	[ "$status" -eq 0 ] || {
		echo "wrapper-local SKC_ASSUME_YES=1 no longer approves (rc=$status). output: $output"
		return 1
	}
	[[ $output == *"auto-approved via --yes"* ]] || {
		echo "expected the --yes approval line, got: '$output'"
		return 1
	}
}

@test "github-pr-creation verifies the branch with ITS OWN meta-bootstrap, not the repo's stale copy (#2659)" {
	# Consumers do not mirror scripts/ (#247), so a consumer's
	# scripts/meta-bootstrap.sh is whatever it last copied: plex_arr_media_stack's
	# predated the worktree fix (#2667) and failed in every worktree.
	local t="$BATS_TEST_TMPDIR" plug cons
	plug="$t/plug"
	cons="$t/cons"
	mkdir -p "$plug/skills/github-pr-creation" "$plug/skills/_lib" "$plug/scripts" "$cons/scripts" "$t/bin"
	cp "$(_wrapper github-pr-creation)" "$plug/skills/github-pr-creation/run.sh"
	cp "$REPO/skills/_lib/skill-common.sh" "$plug/skills/_lib/"
	printf '#!/bin/bash\necho plugin >>"%s/which"\nexit 0\n' "$t" >"$plug/scripts/meta-bootstrap.sh"
	printf '#!/bin/bash\necho consumer >>"%s/which"\nexit 1\n' "$t" >"$cons/scripts/meta-bootstrap.sh"
	# no network: every gh call fails at once
	printf '#!/bin/bash\nexit 1\n' >"$t/bin/gh"
	chmod +x "$plug/scripts/meta-bootstrap.sh" "$cons/scripts/meta-bootstrap.sh" "$t/bin/gh"
	(cd "$cons" && git init -q && git checkout -qb fix/v0.0.1/1-x) || return 1
	printf 'body\n' >"$t/body.md"
	run bash -c 'cd "$1" && PATH="$2:$PATH" bash "$3" --title t --body-file "$4" --no-copilot' \
		_ "$cons" "$t/bin" "$plug/skills/github-pr-creation/run.sh" "$t/body.md"
	# The plugin's verifier passed, so the run went on past verification to
	# the PR summary, and stopped later, at the non-interactive approval.
	[ "$status" -eq 2 ] || return 1
	[[ $output == *"=== Creating PR ==="* ]] || return 1
	[[ $output == *"non-interactive run without --yes"* ]] || return 1
	[[ $output != *"SSOT verify failed"* ]] || return 1
	run cat "$t/which"
	[ "$output" = "plugin" ]
}

@test "github-pr-creation falls back to the repo's meta-bootstrap when none ships beside it (#2659)" {
	local t="$BATS_TEST_TMPDIR" plug cons
	plug="$t/plug"
	cons="$t/cons"
	mkdir -p "$plug/skills/github-pr-creation" "$plug/skills/_lib" "$cons/scripts" "$t/bin"
	cp "$(_wrapper github-pr-creation)" "$plug/skills/github-pr-creation/run.sh"
	cp "$REPO/skills/_lib/skill-common.sh" "$plug/skills/_lib/"
	printf '#!/bin/bash\necho consumer >>"%s/which"\nexit 1\n' "$t" >"$cons/scripts/meta-bootstrap.sh"
	printf '#!/bin/bash\nexit 1\n' >"$t/bin/gh"
	chmod +x "$cons/scripts/meta-bootstrap.sh" "$t/bin/gh"
	(cd "$cons" && git init -q && git checkout -qb fix/v0.0.1/1-x) || return 1
	printf 'body\n' >"$t/body.md"
	run bash -c 'cd "$1" && PATH="$2:$PATH" bash "$3" --title t --body-file "$4" --no-copilot' \
		_ "$cons" "$t/bin" "$plug/skills/github-pr-creation/run.sh" "$t/body.md"
	# the repo's copy ran, and its failure still refuses the PR
	[ "$status" -eq 2 ] || return 1
	[[ $output == *"feature-branch SSOT verify failed — refusing to open PR"* ]] || return 1
	[[ $output != *"=== Creating PR ==="* ]] || return 1
	run cat "$t/which"
	[ "$output" = "consumer" ]
}
