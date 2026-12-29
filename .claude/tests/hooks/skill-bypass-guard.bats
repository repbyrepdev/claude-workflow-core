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
	unset SKILL_WRAPPER GH_SKILL_BYPASS_SKIP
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

@test "gh's other name for each create command is refused like it, by the same skill (#2744)" {
	_run_guard "gh issue new --title x"
	[ "$status" -eq 0 ]
	[[ $output == *'"permissionDecision":"deny"'* ]] || return 1
	[[ $output == *'github-issue-creation'* ]] || return 1
	_run_guard "gh pr new --title x"
	[ "$status" -eq 0 ]
	[[ $output == *'"permissionDecision":"deny"'* ]] || return 1
	[[ $output == *'github-pr-creation'* ]] || return 1
	_run_guard "{ gh release new v1.0.0; }"
	[ "$status" -eq 0 ]
	[[ $output == *'"permissionDecision":"deny"'* ]] || return 1
	[[ $output == *'github-pr-merge'* ]]
}

@test "every name that gh's own help lists for a guarded command is refused (#2744)" {
	# gh has to be there: this is the one test that holds the guard to gh's own
	# list of names, and a skip would pass it without that.
	command -v gh >/dev/null || {
		echo "gh is not installed, so the guard cannot be held to its list of names" >&2
		return 1
	}
	local cmd="" group="" verb="" name="" listed=0
	for cmd in "issue create" "pr create" "pr merge" "release create"; do
		read -r group verb <<<"$cmd"
		# The block under ALIASES in the help: "  gh issue new", several with commas.
		while IFS= read -r name; do
			[ -n "$name" ] || continue
			listed=$((listed + 1))
			_run_guard "$name --title x"
			[ "$status" -eq 0 ] || return 1
			[[ $output == *'"permissionDecision":"deny"'* ]] || {
				echo "gh lists '$name' as another name for 'gh $cmd', and the guard lets it through" >&2
				return 1
			}
		done < <(gh "$group" "$verb" --help 2>/dev/null |
			awk '/^ALIASES/ { on = 1; next } on && /^[A-Z]/ { on = 0 } on { gsub(/,[[:space:]]*/, "\n"); print }' |
			sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//')
	done
	# gh 2.108 lists three. None at all means that the help has changed its form,
	# and then this test would check nothing.
	[ "$listed" -ge 3 ]
}

@test "quoted text that only names the other spelling is let through (#2744)" {
	_run_guard 'git log --grep "gh issue new" --oneline'
	[ "$status" -eq 0 ]
	[[ $output != *'"permissionDecision":"deny"'* ]]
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

@test "a push that skips the pre-push hook is refused, however it is written (#2717)" {
	local c
	for c in "git push --no-verify" "git push --no-verify origin feat/x" "git push origin feat/x --no-verify" \
		"git -C /tmp/x push -u --no-verify origin feat/x" "cd /tmp && git push --no-verify" \
		"git push --no-verify; echo done" "bash -lc 'git push --no-verify origin x'" \
		"git -c core.hooksPath=/dev/null push origin feat/x" "git -c CORE.HOOKSPATH=/x push" \
		"(cd /tmp && git push --no-verify)" "git push --no-verify>/tmp/log" "git push origin x 2>&1 --no-verify" \
		'out=$(git push --no-verify 2>&1)' 'echo "$(git push --no-verify)"' "if git push --no-verify; then :; fi" \
		"time git push --no-verify" "command git push --no-verify" "env X=1 git push --no-verify" \
		"sudo -u me git push --no-verify" "nohup git push --no-verify &" "timeout 600 git push --no-verify" \
		"caffeinate -i git push --no-verify" "eval git push --no-verify" "/usr/bin/git push --no-verify" \
		'git push "--no-verify"' "git push --no-verif" "git push --no-veri origin x" 'git -C "$REPO" push --no-verify' \
		'git push --no-$"verify"' "git push --no-\$'ver\\x69fy' origin x" "git \$'pus\\x68' --no-verify" \
		'git push --no-"veri"fy' 'git push --no\-verify' "git -c core.'hooksPath'=/x push" "git p'ush' --no-verify" \
		'git -C "$REPO" -c core.hooksPath=/dev/null push' "git -c 'core.hooksPath=/a b' push" \
		"GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.hooksPath GIT_CONFIG_VALUE_0=/x git push" \
		$'git push \\\n  --no-verify origin x' $'bash <<EOF\ngit push --no-verify\nEOF'; do
		_assert_denied "$c" || return 1
	done
	# It names the way through: the gate's own skip, with the owner's approval.
	_run_guard "git push --no-verify origin feat/x"
	case "$output" in
	*PIPELINE_GATE_SKIP*approval*) ;;
	*) return 1 ;;
	esac
}

@test "no marker lets such a push through but the owner's skip in front of it (#2717, #2548)" {
	# Any caller can set SKILL_WRAPPER, and nobody would be asked.
	_assert_denied "SKILL_WRAPPER=1 git push --no-verify origin feat/x" || return 1
	_assert_denied "git push --no-verify origin feat/x # SKILL_WRAPPER=1" || return 1
	export SKILL_WRAPPER=1
	_assert_denied "git push --no-verify origin feat/x" || return 1
	unset SKILL_WRAPPER
	# The gate that asks the owner reads no comment, so this one asks nobody.
	_assert_denied "git push --no-verify origin feat/x # GH_SKILL_BYPASS_SKIP=1" || return 1
	# Nor does one in front of another command, where the lexer gives up.
	_assert_denied ": GH_SKILL_BYPASS_SKIP=1; eval eval eval eval git push --no-verify" || return 1
	_assert_allowed "GH_SKILL_BYPASS_SKIP=1 git push --no-verify origin feat/x" || return 1
	_assert_allowed "cd /tmp && GH_SKILL_BYPASS_SKIP=1 git push --no-verify" || return 1
	export GH_SKILL_BYPASS_SKIP=1
	_assert_allowed "git push --no-verify"
}

@test "a marker lets through the command it stands in front of, and no other (#2720)" {
	local c
	# In a comment, in quotes or behind the command, nobody is asked about it.
	for c in "gh pr merge 5 # GH_SKILL_BYPASS_SKIP=1" "gh pr merge 5 # SKILL_WRAPPER=1" \
		"gh pr merge 5 --subject 'x GH_SKILL_BYPASS_SKIP=1 y'" "gh pr merge 5 --subject 'GH_SKILL_BYPASS_SKIP=1'" \
		"SKILL_WRAPPER=1 gh issue create --title x && gh pr merge 5" "SKILL_WRAPPER=1 true; git commit -m x" \
		"SKILL_WRAPPER=1 gh pr view 5 && bash -c 'gh pr merge 5'" "echo SKILL_WRAPPER=1 && bats x.bats" \
		$'# SKILL_WRAPPER=1\ngit -C "/a b" -c user.name="O\'Neil" commit -m x' \
		"{ git commit -m x; } # GH_SKILL_BYPASS_SKIP=1" $'{ gh pr merge 5; }\n# SKILL_WRAPPER=1' \
		"[ -d x ] && { bats x.bats; } # SKILL_WRAPPER=1" "{ { gh pr create --title x; }; } # SKILL_WRAPPER=1" \
		"time { git commit -m x; } # SKILL_WRAPPER=1" "time -p git commit -m x # GH_SKILL_BYPASS_SKIP=1" \
		"/usr/bin/time -l gh pr merge 5 # SKILL_WRAPPER=1" "builtin command bats x.bats # SKILL_WRAPPER=1" \
		"SKILL_WRAPPER=1 true; { git commit -m x; }" \
		"git push --no-verify origin 'GH_SKILL_BYPASS_SKIP=1'" \
		"/usr/bin/git push --no-verify origin 'GH_SKILL_BYPASS_SKIP=1'"; do
		_assert_denied "$c" || return 1
	done
	for c in "cd /tmp && SKILL_WRAPPER=1 gh pr create --title 'a; gh pr merge 5'" \
		"{ SKILL_WRAPPER=1 git commit -m x; }" "SKILL_WRAPPER=1 time -p git commit -m x" \
		"env GH_SKILL_BYPASS_SKIP=1 /usr/bin/git commit -m x" "(SKILL_WRAPPER=1 FOO= bats x.bats)" \
		"SKILL_WRAPPER=1 gh pr create --title x && gh pr view --json number" \
		"SKILL_WRAPPER=1 git commit -m x && git log --grep '; git commit'" \
		$'cat >notes.md <<\'EOF\'\ngh pr merge 5\nSKILL_WRAPPER=1 goes in front.\nEOF'; do
		_assert_allowed "$c" || return 1
	done
	# Text that cannot be read to its end does not say where the marker stands.
	_assert_denied "SKILL_WRAPPER=1 gh pr merge 5 --body 'open"
}

# A crash would refuse the call, and a timeout too (# on-failure: block).
@test "a long command is judged in seconds, and like a short one (#2720)" {
	local long
	long=$(awk 'BEGIN { for (i = 0; i < 1500; i++) printf "bash -c '\''echo %d, a harmless line that makes it long'\''\n", i }')
	SECONDS=0
	_assert_allowed "$long" || return 1
	_assert_denied "$long"$'\nbash -c \'gh pr merge 5\'' || return 1
	# With a marker in it, every command is taken apart.
	_assert_allowed "$long"$'\n: SKILL_WRAPPER=1' || return 1
	_assert_denied "$long"$'\ngh pr merge 5 # SKILL_WRAPPER=1' || return 1
	_assert_allowed "SKILL_WRAPPER=1 git commit -m '$(tr "'" ' ' <<<"$long")'" || return 1
	[ "$SECONDS" -lt 60 ]
}

@test "it is there for every Bash call, and refuses the call when it fails (#2720)" {
	[ "$(. "$BATS_TEST_DIRNAME/../../../_lib/event-frontmatter.sh" && event_frontmatter_parse "$GUARD" | sed -n '1,2p;6p')" = "PreToolUse
Bash
block" ]
}

@test "a push the lexer cannot read, or no lexer, is refused when it names the option (#2717)" {
	_assert_denied "git push --no-verify 'origin" || return 1
	_assert_allowed "git push 'origin" || return 1
	mkdir -p "$TEST_TMP/tree/hooks" "$TEST_TMP/tree/_lib"
	cp "$GUARD" "$TEST_TMP/tree/hooks/"
	cp "${BATS_TEST_DIRNAME}/../../../_lib/cmd-anchor.sh" "$TEST_TMP/tree/_lib/"
	GUARD="$TEST_TMP/tree/hooks/skill-bypass-guard.sh"
	_assert_denied "git push --no-verify origin x" || return 1
	_assert_allowed "git push origin x" || return 1
	# Nobody can say what the skip stands in front of, so it has to be exported.
	_assert_denied "GH_SKILL_BYPASS_SKIP=1 git push --no-verify origin x" || return 1
	export GH_SKILL_BYPASS_SKIP=1
	_assert_allowed "git push --no-verify origin x"
}

@test "any other push, and talk of one, is not this guard's business (#2717)" {
	_assert_allowed "git push origin feat/x" || return 1
	_assert_allowed "git push -n origin feat/x" || return 1 # a dry run
	_assert_allowed "git push origin feat/no-verify" || return 1
	_assert_allowed "git log --grep 'push --no-verify'" || return 1
	_assert_allowed "echo 'git push --no-verify'" || return 1
	_assert_allowed "echo git push --no-verify" || return 1
	_assert_allowed 'gh pr comment 5 --body "Please never run git push --no-verify here."' || return 1
	_assert_allowed "git push origin feat/x # not with --no-verify" || return 1
	_assert_allowed $'cat >notes.md <<\'EOF\'\nDon\'t run git push --no-verify.\nEOF\ngit push origin feat/x' || return 1
	_assert_allowed "printf \$'say\\tno-verify\\n' && git push origin feat/x" || return 1
	_assert_allowed "git config --get core.hooksPath && git push origin feat/x"
}
