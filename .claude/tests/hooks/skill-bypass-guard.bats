#!/usr/bin/env bats
# covers: hooks/skill-bypass-guard.sh
# shellcheck disable=SC2030,SC2031  # bats @test bodies run in subshells; _assert_denied reads the status/output of its own `run`
#
# v0.31 #224 (guard self-defeat): the guard's model-facing deny directives must
# NOT advertise SKILL_WRAPPER=1 as a typable bypass — doing so trains the exact
# escape the guard exists to block (empirically: a blocked model re-issues with
# the prefix and passes). These lock the advert removal from BOTH directives
# (skill + bats) while proving (a) the legitimate GH_SKILL_BYPASS_SKIP emergency
# escape is still offered and (b) the SKILL_WRAPPER matcher itself is untouched
# (wrappers + shared hooks depend on it).
#
# #2396: plus coverage that wrapper/grouping/env prefixes (CMD_HARDENED_PREFIX)
# no longer slip the guard, a quoted-mid-string no-false-fire regression, and
# the documented widened bound for quoted "separator + wrapper + verb" text.

setup() {
	GUARD="${BATS_TEST_DIRNAME}/../../../hooks/skill-bypass-guard.sh"
	[ -f "$GUARD" ]
	command -v jq >/dev/null
	TEST_TMP=$(mktemp -d -t skillguard.XXXXXX) || {
		echo "FATAL: mktemp failed" >&2
		return 1
	}
	# An inherited bypass env would short-circuit the guard before the deny path.
	unset SKILL_WRAPPER GH_SKILL_BYPASS_SKIP PHASE1_GATE_SKIP
}

teardown() {
	# shellcheck disable=SC2164
	cd /tmp 2>/dev/null || true
	if [ -n "${TEST_TMP:-}" ] && [ -d "$TEST_TMP" ] && [[ $TEST_TMP == */skillguard.* ]]; then
		rm -rf "$TEST_TMP"
	fi
}

# Feed a PreToolUse payload (JSON via stdin); command written to a file to avoid
# quoting hazards. cwd = tmp so any git resolution stays out of the plugin repo.
_run_guard() {
	jq -nc --arg c "$1" '{tool_input:{command:$c}}' >"$TEST_TMP/payload.json"
	run bash -c "cd '$TEST_TMP' && bash '$GUARD' < '$TEST_TMP/payload.json'"
}

@test "raw 'gh issue create' is blocked (deny emitted)" {
	_run_guard "gh issue create --title x"
	[ "$status" -eq 0 ]
	[[ $output == *'"permissionDecision":"deny"'* ]]
}

@test "skill deny directive does NOT advertise SKILL_WRAPPER bypass (#224)" {
	_run_guard "gh issue create --title x"
	# r2 (pr-test-analyzer): assert a real deny FIRST so the negative checks below
	# can't pass vacuously on an error path that emitted no directive.
	[ "$status" -eq 0 ]
	[[ $output == *'"permissionDecision":"deny"'* ]] || return 1
	[[ $output != *"Sanctioned skill-wrapper"* ]] || return 1
	[[ $output != *"SKILL_WRAPPER=1 <your-command>"* ]] || return 1
	# the legitimate emergency escape is still offered
	[[ $output == *"GH_SKILL_BYPASS_SKIP"* ]]
}

@test "bats deny directive does NOT advertise SKILL_WRAPPER bypass (#224)" {
	_run_guard "bats foo.bats"
	[ "$status" -eq 0 ]
	[[ $output == *'"permissionDecision":"deny"'* ]] || return 1
	[[ $output != *"Sanctioned wrapper path"* ]] || return 1
	[[ $output != *"SKILL_WRAPPER=1 bats"* ]] || return 1
	[[ $output == *"GH_SKILL_BYPASS_SKIP"* ]]
}

@test "SKILL_WRAPPER=1 prefix still bypasses the guard — matcher intact (#224)" {
	# The advert is removed but the MATCHER must stay: a SKILL_WRAPPER=1-prefixed
	# command passes through (exit 0, no deny) so wrappers + shared hooks keep working.
	_run_guard "SKILL_WRAPPER=1 gh issue create --title x"
	[ "$status" -eq 0 ]
	[[ $output != *'"permissionDecision":"deny"'* ]]
}

@test "wrapper/grouping prefixes no longer slip the guard (#2396)" {
	# Pre-#2396 these all failed OPEN: the anchor accepted only the bare form
	# (plus env assignments), so grouping/wrapper prefixes hid the verb.
	_run_guard "{ gh issue create --title x; }"
	[ "$status" -eq 0 ]
	[[ $output == *'"permissionDecision":"deny"'* ]] || return 1
	_run_guard "(gh pr create --title x)"
	[ "$status" -eq 0 ]
	[[ $output == *'"permissionDecision":"deny"'* ]] || return 1
	_run_guard "command gh release create v1.0.0"
	[ "$status" -eq 0 ]
	[[ $output == *'"permissionDecision":"deny"'* ]] || return 1
	_run_guard "sudo -E gh pr merge 5"
	[ "$status" -eq 0 ]
	[[ $output == *'"permissionDecision":"deny"'* ]] || return 1
	_run_guard "env X=1 bats foo.bats"
	[ "$status" -eq 0 ]
	[[ $output == *'"permissionDecision":"deny"'* ]]
}

@test "quoted mid-string verbs still pass after #2396 (no new false fires)" {
	_run_guard 'git log --grep "gh issue create" --oneline'
	[ "$status" -eq 0 ]
	[[ $output != *'"permissionDecision":"deny"'* ]]
}

@test "mixed-version degradation: pre-#2396 lib still DENIES bare + env-prefixed verbs (phase2 r2)" {
	# Sandbox layout: copy the guard into .claude/hooks + stub a pre-#2396
	# cmd-anchor (no CMD_HARDENED_PREFIX) into .claude/_lib, symlinking the
	# other real libs the guard sources. The else-branch ENV_PREFIX fallback
	# must keep the deny working (an aborting PreToolUse hook is non-blocking
	# = fail-open).
	local real_hooks real_libs
	real_hooks="${BATS_TEST_DIRNAME}/../../../hooks"
	real_libs="${BATS_TEST_DIRNAME}/../../../_lib"
	mkdir -p "$TEST_TMP/.claude/hooks" "$TEST_TMP/.claude/_lib"
	cp "$real_hooks/skill-bypass-guard.sh" "$TEST_TMP/.claude/hooks/"
	for lib in "$real_libs"/*.sh; do
		base=$(basename "$lib")
		[ "$base" = "cmd-anchor.sh" ] && continue
		ln -s "$lib" "$TEST_TMP/.claude/_lib/$base"
	done
	cat >"$TEST_TMP/.claude/_lib/cmd-anchor.sh" <<'EOF'
#!/bin/bash
CMD_SEGMENT_ANCHOR='(^|[;&|][[:space:]]*)'
CMD_SEGMENT_END='([[:space:]]|$)'
EOF
	jq -nc --arg c "gh issue create --title x" '{tool_input:{command:$c}}' >"$TEST_TMP/payload.json"
	run bash -c "cd '$TEST_TMP' && bash '$TEST_TMP/.claude/hooks/skill-bypass-guard.sh' < '$TEST_TMP/payload.json'"
	[ "$status" -eq 0 ]
	[[ $output == *'"permissionDecision":"deny"'* ]] || return 1
	jq -nc --arg c "FOO=bar gh pr merge 5" '{tool_input:{command:$c}}' >"$TEST_TMP/payload.json"
	run bash -c "cd '$TEST_TMP' && bash '$TEST_TMP/.claude/hooks/skill-bypass-guard.sh' < '$TEST_TMP/payload.json'"
	[ "$status" -eq 0 ]
	[[ $output == *'"permissionDecision":"deny"'* ]]
}

@test "documented bound: quoted 'separator + wrapper + verb' text false-fires by design (#2396)" {
	# The hardened prefix cannot see quote context, so a quoted string that
	# contains a separator followed by a grouping/wrapper token and a guarded
	# verb now DENIES even when the OUTER command is benign — an accepted
	# fail-toward-deny trade-off (pre-#2396 the `{ ` after the quoted `;`
	# broke the env-only prefix and it passed). Pinned so a future false-deny
	# report is triaged as known-bound, and a deliberate fix must consciously
	# rewrite this test.
	_run_guard 'echo "fix; { gh pr merge 1; } later"'
	[ "$status" -eq 0 ]
	[[ $output == *'"permissionDecision":"deny"'* ]]
}

@test "raw 'coderabbit review' is blocked (#2548)" {
	# This guard covered `git commit`, `gh pr create`, `gh pr merge` and `bats`
	# — and not `coderabbit`. Six Phase-2 reviews on PR #2635 were spent
	# outside the ledger because of it: the raw CLI writes neither
	# cr-local-review.jsonl (which pre-push-pipeline-gate reads) nor the
	# budget log (written only by the wrapper's cr-log-invocation call). You
	# get a review; it just does not count, and the spend is invisible.
	_run_guard "coderabbit review --agent -t committed --base main"
	[ "$status" -eq 0 ]
	[[ $output == *'"permissionDecision":"deny"'* ]] || return 1
	case "$output" in
	*"local-review.sh"*) ;;
	*)
		echo "expected the deny to name the wrapper; got: $output"
		return 1
		;;
	esac
	case "$output" in
	*ledger* | *"cr-local-review.jsonl"*) ;;
	*)
		echo "expected the deny to say WHY (the ledger); got: $output"
		return 1
		;;
	esac
}

@test "the local-review wrapper itself is NOT blocked (#2548)" {
	# The wrapper runs `coderabbit review` internally. If the guard matched
	# that, it would block the very command it redirects to — an infinite
	# redirect with no way through.
	_run_guard "scripts/cr/local-review.sh --base main"
	[ "$status" -eq 0 ]
	case "$output" in
	*'"permissionDecision":"deny"'*)
		echo "the wrapper was blocked; the guard would have no exit: $output"
		return 1
		;;
	esac
}

@test "SKILL_WRAPPER=1 does NOT exempt a raw coderabbit review (#2548 r1)" {
	# The marker is caller-settable, so treating it as proof of the sanctioned
	# path let any prompt re-open the exact hole this block closes: one prefix
	# and the raw CLI runs again with no ledger row and no budget entry.
	#
	# It also bought nothing. The real wrapper (scripts/cr/local-review.sh)
	# invokes the CLI as a SUBPROCESS, which no PreToolUse hook observes — so
	# the wrapper was never relying on this exemption to get through.
	_run_guard "SKILL_WRAPPER=1 coderabbit review --agent -t committed"
	[ "$status" -eq 0 ]
	[[ $output == *'"permissionDecision":"deny"'* ]] || {
		echo "a caller-supplied SKILL_WRAPPER=1 still exempted the raw CLI: $output"
		return 1
	}
	# And the exported form, which is the same claim by another route.
	run env SKILL_WRAPPER=1 bash -c "printf '%s' '$(jq -nc '{tool_name:"Bash",tool_input:{command:"coderabbit review --base main"}}')' | bash '$GUARD'"
	[ "$status" -eq 0 ]
	[[ $output == *'"permissionDecision":"deny"'* ]] || {
		echo "an exported SKILL_WRAPPER=1 still exempted the raw CLI: $output"
		return 1
	}
}

@test "SKILL_WRAPPER=1 does not exempt WRAPPED coderabbit forms (#2548 r2)" {
	# The classification ran on the OUTER command string, which contains no
	# bare `coderabbit` verb — so the bypass fired and the invocation never
	# reached the matcher that would have caught it. Both evasion shapes the
	# #2396 fix already closed for the other verbs.
	_run_guard "SKILL_WRAPPER=1 bash -lc 'coderabbit review --base main'"
	[ "$status" -eq 0 ]
	[[ $output == *'"permissionDecision":"deny"'* ]] || {
		echo "a bash -lc wrapped review took the SKILL_WRAPPER bypass: $output"
		return 1
	}
	_run_guard "SKILL_WRAPPER=1 command coderabbit review --base main"
	[ "$status" -eq 0 ]
	[[ $output == *'"permissionDecision":"deny"'* ]] || {
		echo "a command-prefixed review took the SKILL_WRAPPER bypass: $output"
		return 1
	}
	# Brace-grouped INSIDE the wrapper: WRAPPED_CMD then starts with `{`, and
	# a boundary matcher without it read the whole thing as "not a review".
	_run_guard "SKILL_WRAPPER=1 bash -lc '{ coderabbit review --base main; }'"
	[ "$status" -eq 0 ]
	[[ $output == *'"permissionDecision":"deny"'* ]] || {
		echo "a brace-grouped wrapped review took the SKILL_WRAPPER bypass: $output"
		return 1
	}
}

@test "SKILL_WRAPPER=1 still exempts the OTHER guarded verbs (#2548 r1)" {
	# The narrowing is scoped to coderabbit. Revoking the marker wholesale
	# would break every skill wrapper that legitimately shells out to gh.
	_run_guard "SKILL_WRAPPER=1 gh issue create --title x"
	[ "$status" -eq 0 ]
	case "$output" in
	*'"permissionDecision":"deny"'*)
		echo "the narrowing leaked past coderabbit and broke gh wrappers: $output"
		return 1
		;;
	esac
}

@test "GH_SKILL_BYPASS_SKIP remains the working escape for coderabbit (#2548 r1)" {
	# The deny text advertises this override. If tightening SKILL_WRAPPER also
	# killed the documented emergency path, the denial would print a remedy
	# that does not work.
	_run_guard "GH_SKILL_BYPASS_SKIP=1 coderabbit review --base main"
	[ "$status" -eq 0 ]
	case "$output" in
	*'"permissionDecision":"deny"'*)
		echo "the documented emergency override no longer works: $output"
		return 1
		;;
	esac
}

@test "read-only coderabbit subcommands stay free (#2548)" {
	# --version/auth spend no budget and write no ledger row, so blocking
	# them would be friction with no protective value.
	# Status FIRST, then the absence check. An allow test that only looks for
	# the absence of a deny string passes when the guard crashed and printed
	# nothing at all — it would report "read-only subcommands stay free" about
	# a hook that had stopped making any decision whatsoever.
	_run_guard "coderabbit --version"
	[ "$status" -eq 0 ] || {
		echo "guard exited $status on a read-only subcommand: $output"
		return 1
	}
	case "$output" in
	*'"permissionDecision":"deny"'*)
		echo "a read-only subcommand was blocked: $output"
		return 1
		;;
	esac
	_run_guard "coderabbit auth status"
	[ "$status" -eq 0 ] || {
		echo "guard exited $status on auth status: $output"
		return 1
	}
	case "$output" in
	*'"permissionDecision":"deny"'*)
		echo "auth status was blocked: $output"
		return 1
		;;
	esac
}

@test "a global flag before the subcommand does not slip the guard (#2548)" {
	# `coderabbit --plain review` spends exactly the same budget and writes
	# exactly the same absent ledger row. The pattern used to require `review`
	# immediately after the binary, so one flag walked past the guard that
	# exists because six reviews were already lost that way.
	_run_guard "coderabbit --plain review --base main"
	[ "$status" -eq 0 ]
	[[ $output == *'"permissionDecision":"deny"'* ]] || {
		echo "a flag-first invocation slipped the guard: $output"
		return 1
	}
	# Separated option argument: the value sits between the flag and `review`.
	_run_guard "coderabbit -c cfg.yaml review --base main"
	[ "$status" -eq 0 ]
	[[ $output == *'"permissionDecision":"deny"'* ]] || {
		echo "a separated option argument slipped the guard: $output"
		return 1
	}
	# Still names the ledger, so the operator knows which record went missing
	# rather than only that something was refused.
	[[ $output == *"cr-local-review.jsonl"* ]]
}

# _assert_denied <command> — the guard must emit a deny for it.
_assert_denied() {
	_run_guard "$1"
	[ "$status" -eq 0 ] || {
		echo "guard exited $status on: $1"
		return 1
	}
	case "$output" in
	*'"permissionDecision":"deny"'*) ;;
	*)
		echo "slipped the guard: $1"
		echo "output: $output"
		return 1
		;;
	esac
}

# _assert_allowed <command> — exit 0 and NO deny (status first, so a crash
# that printed nothing cannot pass as an allow).
_assert_allowed() {
	_run_guard "$1"
	[ "$status" -eq 0 ] || {
		echo "guard exited $status on: $1"
		return 1
	}
	case "$output" in
	*'"permissionDecision":"deny"'*)
		echo "falsely blocked: $1"
		return 1
		;;
	esac
}

@test "a QUOTED global-flag value does not slip the coderabbit guard (plex_arr_media_stack#1199)" {
	# The bare-value class between `coderabbit` and `review` excluded
	# quotes, so the quoted spelling of the separated-argument case the
	# #2548 test pins walked straight past the matcher.
	_assert_denied "coderabbit -c 'cfg.yaml' review" || return 1
	_assert_denied 'coderabbit -c "cfg.yaml" review --base main' || return 1
	_assert_denied 'coderabbit --config="my cfg.yaml" review' || return 1
	_assert_denied 'coderabbit -c "$HOME/cfg.yaml" review' || return 1
	_assert_denied 'coderabbit -c ~/cfg.yaml review'
}

@test "review GLUED to a separator is still a review: classifier and matcher (plex_arr_media_stack#1199)" {
	# `review;` failed both the SKILL_WRAPPER classifier and cr_pattern's
	# space-or-EOL end, so `coderabbit review; :` ran unblocked — with or
	# without the caller-settable marker. `coderabbit review` takes no
	# argument to be a full review, so the glued form is the whole command.
	_assert_denied 'coderabbit review; :' || return 1
	_assert_denied 'SKILL_WRAPPER=1 coderabbit review; :' || return 1
	_assert_denied 'coderabbit review&& echo done' || return 1
	_assert_denied 'coderabbit review|tee review.log' || return 1
	_assert_denied 'coderabbit review&' || return 1
	_assert_denied '(coderabbit review)' || return 1
	_assert_denied 'coderabbit review>review.log' || return 1
	_assert_denied "bash -lc 'coderabbit review;'" || return 1
	_assert_denied $'coderabbit review\n:'
}

@test "the widened coderabbit matcher stops at command boundaries: no new false blocks (plex_arr_media_stack#1199)" {
	# The word run may cross quotes now, but never a control operator: a
	# `review` that belongs to a DIFFERENT command stays free, as do
	# subcommands that merely start with the letters.
	_assert_allowed "coderabbit auth status && echo 'review later'" || return 1
	_assert_allowed 'coderabbit --version; echo review' || return 1
	_assert_allowed 'coderabbit --help | grep review' || return 1
	_assert_allowed 'coderabbit reviews' || return 1
	_assert_allowed 'git log --grep "coderabbit review;" --oneline'
}

@test "coderabbit deny survives wrapper and env prefixes (#2548)" {
	# Same evasion shapes the #2396 fix closed for the other verbs.
	_run_guard "{ coderabbit review --base main; }"
	[ "$status" -eq 0 ]
	[[ $output == *'"permissionDecision":"deny"'* ]] || {
		echo "brace-grouped invocation slipped the guard"
		return 1
	}
	_run_guard "bash -lc 'coderabbit review --base main'"
	[ "$status" -eq 0 ]
	[[ $output == *'"permissionDecision":"deny"'* ]] || {
		echo "bash -lc wrapped invocation slipped the guard"
		return 1
	}
}

@test "git -c k=v commit and git -C <dir> commit are commits too, git's options read as git reads them (#2697)" {
	# The pattern saw a commit only right after `git `, so any global option in
	# front let a raw commit past the git-commit skill. _lib/call-repo.sh walks
	# the options for every gate that matches a git subcommand.
	local c
	for c in "git -c a=b commit -m x" "git -C /tmp/x commit -m x" \
		"git --no-pager -c a=b commit -m x" "true && git -c a=b commit -m x" \
		"bash -lc 'git -c a=b commit -m x'"; do
		_assert_denied "$c" || return 1
	done
	# No commit runs here: an option that changes the operation, another
	# subcommand, and a test fixture, which commits freely as before.
	_assert_allowed "git -c a=b --help commit" || return 1
	_assert_allowed "git -c a=b log --grep commit" || return 1
	_assert_allowed 'tmp=$(mktemp -d) && cd "$tmp" && git -c init.defaultBranch=main init -q && git -c user.name=t -c user.email=t@t commit --allow-empty -qm x'
}
