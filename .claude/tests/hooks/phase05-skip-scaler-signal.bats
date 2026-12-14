#!/usr/bin/env bats
# covers: hooks/phase0.5-copilot-prefilter.sh hooks/phase0.5-codex-prefilter.sh hooks/phase0.5-gemini-prefilter.sh hooks/phase1-scaler.sh
# #2259: (1) the phase0.5 graceful-skip 3-way contract (absent -> skip,
# present-but-broken -> hard-fail, oversized diff -> skip) was dogfood-proven
# but unit-untested; (2) phase1-scaler treated a skip as "ran clean" (a
# skipped-* entry yielded p05_count=0, lowering rounds as if the pre-filter
# vouched for the diff); (3) codex/gemini hard-failed on absent CLI while
# copilot skipped. The resolver roots itself at the tree containing _lib/,
# so a scratch copy of the plugin tree controls every path without mocking.

load ../review-base-fixture

setup() {
	REPO_ROOT="${BATS_TEST_DIRNAME}/../../.."
	TEST_TMP=$(mktemp -d -t phase05-skip.XXXXXX) || {
		echo "FATAL: mktemp failed" >&2
		return 1
	}
	TREE="$TEST_TMP/tree" # scratch plugin tree (hooks/ + _lib/)
	WORK="$TEST_TMP/work" # scratch consumer git repo
	BIN="$TEST_TMP/bin"   # controlled PATH (jq/yq present; codex/gemini absent)
	_mk_fixture || {
		echo "FATAL: fixture build failed" >&2
		return 1
	}
}

teardown() {
	cd /tmp || return 0
	if [ -n "${TEST_TMP:-}" ] && [ -d "$TEST_TMP" ] && [[ $TEST_TMP == */phase05-skip.* ]]; then
		rm -rf "$TEST_TMP"
	fi
}

_mk_fixture() {
	mkdir -p "$TREE/hooks" "$TREE/_lib" "$WORK/.claude" "$BIN" || return 1
	# Real hook + lib copies — the resolver's plugin root becomes $TREE.
	cp "$REPO_ROOT/hooks/phase0.5-copilot-prefilter.sh" "$TREE/hooks/" || return 1
	cp "$REPO_ROOT/hooks/phase0.5-codex-prefilter.sh" "$TREE/hooks/" || return 1
	cp "$REPO_ROOT/hooks/phase0.5-gemini-prefilter.sh" "$TREE/hooks/" || return 1
	cp "$REPO_ROOT/_lib/resolve-plugin-helper.sh" "$TREE/_lib/" || return 1
	cp "$REPO_ROOT/_lib/phase05-dedupe.sh" "$TREE/_lib/" || return 1
	# (#2665) the review-base SSOT the prefilters scope their diff with.
	cp "$REPO_ROOT/_lib/review-base.sh" "$TREE/_lib/" || return 1
	# Sourced at end-of-run by the gemini happy path (CR r4 --policy test).
	cp "$REPO_ROOT/_lib/phase05-auth-summary.sh" "$TREE/_lib/" || return 1
	# Sibling helpers the hooks preflight (stubs; never invoked on skip paths).
	printf '#!/bin/bash\ncat\n' >"$TREE/hooks/phase1-dedup.sh" || return 1
	printf '#!/bin/bash\ncat\n' >"$TREE/hooks/phase0.5-dedupe-against-audit.sh" || return 1
	chmod +x "$TREE/hooks/phase1-dedup.sh" "$TREE/hooks/phase0.5-dedupe-against-audit.sh" || return 1
	# Consumer repo: main + feature branch with a real diff. -b main pins
	# the branch name so the hooks' default --base main is host-independent
	# (init.defaultBranch varies).
	(cd "$WORK" &&
		git init -q -b main &&
		git config user.email t@t.t &&
		git config user.name t &&
		printf 'base\n' >f.txt &&
		git add -A && git commit -qm base &&
		git checkout -qb feat/test &&
		printf 'base\nchanged line for the diff\n' >f.txt &&
		git add -A && git commit -qm change) || return 1
	cp "$REPO_ROOT/.claude/review-config.yml" "$WORK/.claude/review-config.yml" || return 1
	# Controlled PATH: coreutils from /usr/bin:/bin, jq/yq symlinked in,
	# codex/gemini deliberately ABSENT regardless of host installs.
	ln -sf "$(command -v jq)" "$BIN/jq" || return 1
	ln -sf "$(command -v yq)" "$BIN/yq" || return 1
	ln -sf "$(command -v git)" "$BIN/git" || return 1
	# CR r6: /usr/bin:/bin stay on PATH for coreutils (shimming ~15 of
	# them is fragile), so the absent-CLI contract holds only while no
	# host ships codex/gemini THERE (brew -> /opt/homebrew, npm ->
	# /usr/local|~). Fail LOUD if an exotic host breaks that assumption
	# instead of letting absent-CLI tests silently test the wrong thing.
	for _cli in codex gemini; do
		if [ -x "/usr/bin/$_cli" ] || [ -x "/bin/$_cli" ]; then
			echo "FATAL: host has $_cli in /usr/bin or /bin - fixture PATH isolation broken" >&2
			return 1
		fi
	done
	return 0
}

_run_hook() { # $1 = hook basename, extra env via leading VAR=val words
	run bash -c "cd '$WORK' && PATH='$BIN:/usr/bin:/bin' $2 bash '$TREE/hooks/$1'"
}

# Assert a log entry with BOTH the status and the per-cli attribution
# on the same log line (CR r3: centralizes the repeated two-grep pattern;
# CR r5: status-neutral name - it asserts skipped-* AND ok entries).
_assert_status_logged() { # $1 = status string, $2 = cli name
	grep "\"$1\"" "$WORK/.claude/logs/phase0.5-run.jsonl" | grep -q "\"cli\":\"$2\""
}

@test "copilot: helper ABSENT from tree+repo -> graceful skip rc=0, [], logged" {
	_run_hook phase0.5-copilot-prefilter.sh ""
	[ "$status" -eq 0 ]
	[[ $output == *"[]"* ]] || return 1
	grep -q '"status":"skipped-no-copilot-helper"' "$WORK/.claude/logs/phase0.5-run.jsonl"
}

@test "copilot: helper present but NOT executable -> hard-fail rc=1" {
	mkdir -p "$WORK/.claude/scripts/copilot"
	printf '#!/bin/bash\nexit 0\n' >"$WORK/.claude/scripts/copilot/try-free.sh"
	# deliberately not chmod +x
	_run_hook phase0.5-copilot-prefilter.sh ""
	[ "$status" -eq 1 ]
	[[ $output == *"NOT executable"* ]]
}

@test "copilot: oversized diff -> skip rc=0 with skipped-diff-too-large logged" {
	mkdir -p "$WORK/.claude/scripts/copilot"
	printf '#!/bin/bash\necho "[]"\n' >"$WORK/.claude/scripts/copilot/try-free.sh"
	chmod +x "$WORK/.claude/scripts/copilot/try-free.sh"
	_run_hook phase0.5-copilot-prefilter.sh "PHASE05_DIFF_MAX_BYTES=10"
	[ "$status" -eq 0 ]
	[[ $output == *"[]"* ]] || return 1
	grep -q '"status":"skipped-diff-too-large"' "$WORK/.claude/logs/phase0.5-run.jsonl"
}

@test "codex: CLI absent -> graceful skip rc=0, [], logged with cli field (#2259 parity)" {
	_run_hook phase0.5-codex-prefilter.sh ""
	[ "$status" -eq 0 ]
	[[ $output == *"[]"* ]] || return 1
	grep -q '"status":"skipped-no-codex-cli"' "$WORK/.claude/logs/phase0.5-run.jsonl"
	# per-cli attribution: the skip entry carries cli:"codex" like every
	# other codex log line
	_assert_status_logged skipped-no-codex-cli codex
}

@test "gemini: CLI absent -> graceful skip rc=0, [], logged with cli field (#2259 parity)" {
	_run_hook phase0.5-gemini-prefilter.sh ""
	[ "$status" -eq 0 ]
	[[ $output == *"[]"* ]] || return 1
	grep -q '"status":"skipped-no-gemini-cli"' "$WORK/.claude/logs/phase0.5-run.jsonl"
	_assert_status_logged skipped-no-gemini-cli gemini
}

@test "codex: CLI present but repo config BROKEN -> hard-fail rc=1 (no silent skip)" {
	printf '#!/bin/sh\nexit 0\n' >"$BIN/codex"
	chmod +x "$BIN/codex"
	# no .codex/ dir in the work repo — present-but-broken must stay loud
	_run_hook phase0.5-codex-prefilter.sh ""
	[ "$status" -eq 1 ]
	[[ $output == *".codex"* ]]
}

@test "gemini: CLI present but policy.toml MISSING -> hard-fail rc=1 (#643 stays loud)" {
	printf '#!/bin/sh\nexit 0\n' >"$BIN/gemini"
	chmod +x "$BIN/gemini"
	_run_hook phase0.5-gemini-prefilter.sh ""
	[ "$status" -eq 1 ]
	[[ $output == *"policy.toml"* ]]
}

@test "gemini: happy path passes --policy <policy.toml> at invocation (#643 end-to-end)" {
	# CR r4: the deny-block flag was only preflight-checked ([ -f ] on the
	# file); an arg-capturing stub proves the CLI is actually INVOKED with
	# --policy. Stub records "$@" one-arg-per-line, then emits [].
	printf '#!/bin/sh\nprintf "%%s\\n" "$@" >"%s/gemini-args.txt"\necho "[]"\n' "$TEST_TMP" >"$BIN/gemini"
	chmod +x "$BIN/gemini"
	# macOS ships no `timeout`; shim drops the duration arg and execs the
	# command so the hook's wrapped invocation runs unmodified on any host.
	printf '#!/bin/sh\nshift\nexec "$@"\n' >"$BIN/timeout"
	chmod +x "$BIN/timeout"
	mkdir -p "$WORK/.gemini"
	printf '[deny]\n' >"$WORK/.gemini/policy.toml"
	# One gemini-callable agent so the per-agent loop actually invokes the CLI.
	printf '#!/bin/sh\necho code-reviewer\n' >"$TREE/hooks/list-phase1-agents.sh"
	chmod +x "$TREE/hooks/list-phase1-agents.sh"
	_run_hook phase0.5-gemini-prefilter.sh ""
	[ "$status" -eq 0 ]
	[[ $output == *"[]"* ]] || return 1
	[ -f "$TEST_TMP/gemini-args.txt" ]
	grep -qx -- "--policy" "$TEST_TMP/gemini-args.txt"
	grep -q "policy.toml" "$TEST_TMP/gemini-args.txt"
	_assert_status_logged ok gemini
}

@test "codex: oversized diff -> skip rc=0 with skipped-diff-too-large logged" {
	printf '#!/bin/sh\nexit 0\n' >"$BIN/codex"
	chmod +x "$BIN/codex"
	mkdir -p "$WORK/.codex"
	printf '# stub codex config\n' >"$WORK/.codex/config.toml"
	_run_hook phase0.5-codex-prefilter.sh "PHASE05_DIFF_MAX_BYTES=10"
	[ "$status" -eq 0 ]
	[[ $output == *"[]"* ]] || return 1
	_assert_status_logged skipped-diff-too-large codex
}

@test "gemini: oversized diff -> skip rc=0 with skipped-diff-too-large logged" {
	printf '#!/bin/sh\nexit 0\n' >"$BIN/gemini"
	chmod +x "$BIN/gemini"
	mkdir -p "$WORK/.gemini"
	printf '# stub deny policy\n' >"$WORK/.gemini/policy.toml"
	_run_hook phase0.5-gemini-prefilter.sh "PHASE05_DIFF_MAX_BYTES=10"
	[ "$status" -eq 0 ]
	[[ $output == *"[]"* ]] || return 1
	_assert_status_logged skipped-diff-too-large gemini
}

# ---- #2665: a skip row is written only AFTER the emit succeeded ----
# phase0.5-before-cr.sh and phase0.5-before-phase1.sh accept a run-level
# skipped-* row as proof that the prefilter ran. The no-reviewable-agents
# backfill was appended BEFORE phase05_emit_findings_logged, so when the
# emit failed both gates still accepted the sha: an errored-emit row sat
# next to a skip row that vouched for a run nobody received.

# Make <cli> runnable: present CLI stub, its repo config, and an agent list
# that matches only security-review (which every prefilter skips, so
# ATTEMPTED stays 0 and the backfill fires).
_arm_cli() { # $1 = copilot|codex|gemini
	case "$1" in
	copilot)
		mkdir -p "$WORK/.claude/scripts/copilot"
		printf '#!/bin/bash\necho "[]"\n' >"$WORK/.claude/scripts/copilot/try-free.sh"
		chmod +x "$WORK/.claude/scripts/copilot/try-free.sh"
		;;
	codex)
		printf '#!/bin/sh\nexit 0\n' >"$BIN/codex"
		chmod +x "$BIN/codex"
		mkdir -p "$WORK/.codex"
		printf '# stub codex config\n' >"$WORK/.codex/config.toml"
		;;
	gemini)
		printf '#!/bin/sh\nexit 0\n' >"$BIN/gemini"
		chmod +x "$BIN/gemini"
		mkdir -p "$WORK/.gemini"
		printf '# stub deny policy\n' >"$WORK/.gemini/policy.toml"
		;;
	esac
	printf '#!/bin/sh\necho security-review\n' >"$TREE/hooks/list-phase1-agents.sh"
	chmod +x "$TREE/hooks/list-phase1-agents.sh"
}

# Ask the real downstream gate whether it accepts this HEAD. Prints the
# gate's stdout: deny JSON when it refuses, nothing when it allows.
_gate_before_phase1() {
	(cd "$WORK" &&
		printf '%s' '{"tool_input":{"command":".claude/hooks/phase1-launcher.sh 1"}}' |
		bash "$REPO_ROOT/hooks/phase0.5-before-phase1.sh" 2>/dev/null)
}

_assert_emit_failure_leaves_no_skip_row() { # $1 = cli
	local cli="$1" log="$WORK/.claude/logs/phase0.5-run.jsonl" rc=0 err gate
	# stdout CLOSED: the emit cannot deliver its array, so it fails.
	err=$(cd "$WORK" && PATH="$BIN:/usr/bin:/bin" bash "$TREE/hooks/phase0.5-$cli-prefilter.sh" 2>&1 >&-) || rc=$?
	[ "$rc" -eq 1 ] || {
		echo "$cli: emit failure exited $rc, not the documented 1: $err"
		return 1
	}
	grep -q '"status":"errored-emit"' "$log" || {
		echo "$cli: the emit failure was not logged:"
		cat "$log"
		return 1
	}
	# The consequence first, then the mechanism.
	gate=$(_gate_before_phase1) || {
		echo "$cli: the gate itself failed"
		return 1
	}
	case "$gate" in
	*'"permissionDecision":"deny"'*) ;;
	*)
		echo "$cli: phase0.5-before-phase1 ACCEPTED a sha whose prefilter emit failed (gate stdout: '$gate'); log:"
		cat "$log"
		return 1
		;;
	esac
	if grep -q '"status":"skipped-no-reviewable-agents"' "$log"; then
		echo "$cli: a skip row was written for a run whose emit FAILED:"
		cat "$log"
		return 1
	fi
}

@test "#2665 codex: no-reviewable-agents skip row only after a SUCCESSFUL emit" {
	_arm_cli codex
	_assert_emit_failure_leaves_no_skip_row codex
}

@test "#2665 gemini: no-reviewable-agents skip row only after a SUCCESSFUL emit" {
	_arm_cli gemini
	_assert_emit_failure_leaves_no_skip_row gemini
}

@test "#2665 copilot: no-reviewable-agents skip row only after a SUCCESSFUL emit" {
	_arm_cli copilot
	_assert_emit_failure_leaves_no_skip_row copilot
}

@test "#2665: the size-guard skip row is likewise written only after its [] is emitted" {
	local cli log="$WORK/.claude/logs/phase0.5-run.jsonl"
	for cli in copilot codex gemini; do
		_arm_cli "$cli"
		rm -f "$log"
		run bash -c "cd '$WORK' && PATH='$BIN:/usr/bin:/bin' PHASE05_DIFF_MAX_BYTES=10 bash '$TREE/hooks/phase0.5-$cli-prefilter.sh' >&-"
		[ "$status" -ne 0 ] || {
			echo "$cli: a skip whose [] could not be written exited 0"
			return 1
		}
		if [ -f "$log" ] && grep -q '"status":"skipped-diff-too-large"' "$log"; then
			echo "$cli: skipped-diff-too-large was logged although its [] was never emitted:"
			cat "$log"
			return 1
		fi
	done
}

@test "#2665: the absent-CLI skip row is likewise written only after its [] is emitted" {
	# _lib/phase05-dedupe.sh::phase05_emit_skip_and_exit, the shared
	# absent-CLI exit. codex/gemini are absent from $BIN.
	local cli log="$WORK/.claude/logs/phase0.5-run.jsonl"
	for cli in codex gemini; do
		rm -f "$log"
		run bash -c "cd '$WORK' && PATH='$BIN:/usr/bin:/bin' bash '$TREE/hooks/phase0.5-$cli-prefilter.sh' >&-"
		[ "$status" -ne 0 ] || {
			echo "$cli: an absent-CLI skip whose [] could not be written exited 0"
			return 1
		}
		if [ -f "$log" ] && grep -q "\"status\":\"skipped-no-$cli-cli\"" "$log"; then
			echo "$cli: skipped-no-$cli-cli was logged although its [] was never emitted:"
			cat "$log"
			return 1
		fi
	done
}

@test "#2665: every prefilter diffs from the merge-base, not a stale local main" {
	# After a squash merge + rebase onto origin/main, `main..HEAD` carried
	# the merged PR's a.txt into the prompt alongside this branch's b.txt.
	mkdir -p "$TEST_TMP/rb"
	review_base_fixture "$TEST_TMP/rb" || return 1
	local w="$RB_REPO"
	mkdir -p "$w/.claude" "$w/.codex" "$w/.gemini" "$w/.claude/scripts/copilot"
	cp "$REPO_ROOT/.claude/review-config.yml" "$w/.claude/review-config.yml"
	printf '# stub codex config\n' >"$w/.codex/config.toml"
	printf '# stub deny policy\n' >"$w/.gemini/policy.toml"
	# Each CLI stub records the prompt it was handed, then answers [].
	cat >"$BIN/codex" <<EOF
#!/bin/sh
out=""
while [ "\$#" -gt 0 ]; do
	case "\$1" in
	--output-last-message) out="\$2"; shift 2 ;;
	--) printf '%s' "\$2" >"$TEST_TMP/prompt-codex.txt"; shift 2 ;;
	*) shift ;;
	esac
done
[ -n "\$out" ] && echo "[]" >"\$out"
exit 0
EOF
	cat >"$BIN/gemini" <<EOF
#!/bin/sh
printf '%s\n' "\$@" >"$TEST_TMP/prompt-gemini.txt"
echo "[]"
EOF
	cat >"$w/.claude/scripts/copilot/try-free.sh" <<EOF
#!/bin/bash
printf '%s' "\$1" >"$TEST_TMP/prompt-copilot.txt"
echo "[]"
EOF
	# macOS ships no `timeout`; drop the duration and exec the command.
	printf '#!/bin/sh\nshift\nexec "$@"\n' >"$BIN/timeout"
	chmod +x "$BIN/codex" "$BIN/gemini" "$BIN/timeout" "$w/.claude/scripts/copilot/try-free.sh"
	printf '#!/bin/sh\necho code-reviewer\n' >"$TREE/hooks/list-phase1-agents.sh"
	chmod +x "$TREE/hooks/list-phase1-agents.sh"
	local cli prompt
	for cli in copilot codex gemini; do
		run bash -c "cd '$w' && PATH='$BIN:/usr/bin:/bin' bash '$TREE/hooks/phase0.5-$cli-prefilter.sh'"
		[ "$status" -eq 0 ] || {
			echo "$cli prefilter failed: $output"
			return 1
		}
		prompt=$(cat "$TEST_TMP/prompt-$cli.txt") || return 1
		case "$prompt" in
		*b.txt*) ;;
		*)
			echo "$cli: this branch's b.txt is missing from the prompt"
			return 1
			;;
		esac
		case "$prompt" in
		*a.txt*)
			echo "$cli: a.txt, already squash-merged on origin/main, was sent for review"
			return 1
			;;
		esac
	done
}

@test "#2665: a successful no-reviewable-agents run still logs both terminal rows" {
	# The control: reordering must not lose the skip row on the happy path
	# (the scaler reads it as "prefilter did not run").
	local log="$WORK/.claude/logs/phase0.5-run.jsonl"
	_arm_cli codex
	_run_hook phase0.5-codex-prefilter.sh ""
	[ "$status" -eq 0 ] || return 1
	[[ $output == *"[]"* ]] || return 1
	_assert_status_logged skipped-no-reviewable-agents codex
	grep -q '"status":"emitted"' "$log"
	local gate
	gate=$(_gate_before_phase1) || return 1
	[ -z "$gate" ] || {
		echo "the gate refused a sha whose prefilter emitted cleanly: $gate"
		return 1
	}
}

# ---- phase1-scaler signal tiers (#2259 item 2) ----

_scaler() {
	run bash -c "cd '$WORK' && bash '$REPO_ROOT/hooks/phase1-scaler.sh' --explain --base main"
}

# Shared log-fixture writers (CR r6): the mkdir + rev-parse + printf JSONL
# construction was repeated in every scaler case. Appends are safe - each
# test gets a fresh TEST_TMP from setup().
_log_p05() { # $1=git rev (HEAD/HEAD~1)  $2=agent  $3=findings (raw JSON)  $4=status  [$5=ts]
	local _sha
	_sha=$(cd "$WORK" && git rev-parse "$1") || return 1
	mkdir -p "$WORK/.claude/logs"
	printf '{"ts":"%s","sha":"%s","phase":"0.5","agent":"%s","findings":%s,"status":"%s"}\n' \
		"${5:-2026-07-08T00:00:00Z}" "$_sha" "$2" "$3" "$4" >>"$WORK/.claude/logs/phase0.5-run.jsonl"
}
_log_cr() { # $1=findings count for the latest CR entry
	mkdir -p "$WORK/.claude/logs"
	printf '{"ts":"2026-07-08T00:00:00Z","findings":%s}\n' "$1" \
		>>"$WORK/.claude/logs/cr-local-review.jsonl"
}

@test "scaler: skipped-* entry is NO SIGNAL -> rounds=2, not all-clean" {
	_log_p05 HEAD "<all>" 0 skipped-no-copilot-helper
	_scaler
	[ "$status" -eq 0 ]
	[[ $output == *"ROUNDS=2"* ]] || return 1
	[[ $output == *"tier=no-prefilter-signal"* ]]
}

@test "scaler: ok entry with 0 findings IS a clean signal -> rounds=1 all-clean" {
	_log_p05 HEAD "<all>" 0 ok
	_scaler
	[ "$status" -eq 0 ]
	[[ $output == *"ROUNDS=1"* ]] || return 1
	[[ $output == *"tier=all-clean"* ]]
}

@test "scaler: no phase0.5 log at all -> no signal -> rounds=2" {
	_scaler
	[ "$status" -eq 0 ]
	[[ $output == *"ROUNDS=2"* ]] || return 1
	[[ $output == *"tier=no-prefilter-signal"* ]]
}

@test "scaler: multi-agent same-ts run SUMS findings (larger entry first)" {
	# One prefilter run logs one entry PER AGENT sharing a single ts. The
	# old single max_by returned the LAST tie's findings (0 here) ->
	# false all-clean; the summed aggregation must yield 4 -> moderate.
	# Larger entry FIRST so the old code provably fails this test.
	_log_p05 HEAD pr-test-analyzer 4 ok
	_log_p05 HEAD comment-analyzer 0 ok
	_scaler
	[ "$status" -eq 0 ]
	[[ $output == *"phase0.5=4"* ]] || return 1
	[[ $output == *"ROUNDS=3"* ]] || return 1
	[[ $output == *"tier=moderate"* ]]
}

@test "scaler: a skip entry alongside ok entries neither erases signal nor count" {
	_log_p05 HEAD code-reviewer 2 ok
	# cli-tagged skip line (unique shape: cli field + later ts) stays inline.
	sha=$(cd "$WORK" && git rev-parse HEAD)
	printf '{"ts":"2026-07-08T00:00:01Z","sha":"%s","phase":"0.5","cli":"codex","agent":"<all>","findings":0,"status":"skipped-no-codex-cli"}\n' "$sha" \
		>>"$WORK/.claude/logs/phase0.5-run.jsonl"
	_scaler
	[ "$status" -eq 0 ]
	[[ $output == *"phase0.5=2"* ]] || return 1
	[[ $output == *"p05_ran=1"* ]]
}

@test "scaler: entries for an OLDER sha do not vouch for HEAD (stale-sha)" {
	# ok entries exist ONLY for the parent commit; HEAD has no signal ->
	# must floor at no-prefilter-signal, not inherit the old all-clean.
	_log_p05 HEAD~1 "<all>" 0 ok
	_scaler
	[ "$status" -eq 0 ]
	[[ $output == *"ROUNDS=2"* ]] || return 1
	[[ $output == *"tier=no-prefilter-signal"* ]]
}

@test "scaler: prefilter skip + CR findings keep the normal high tier" {
	# A skip must not cap rounds while CR is screaming: total>0 keeps the
	# finding-count tiers (15 -> high/5), the no-signal floor only applies
	# at total==0.
	_log_p05 HEAD "<all>" 0 skipped-no-copilot-helper
	_log_cr 15
	_scaler
	[ "$status" -eq 0 ]
	[[ $output == *"ROUNDS=5"* ]] || return 1
	[[ $output == *"tier=high"* ]]
}

@test "scaler: ALL-malformed findings batch clears the vouch -> no-prefilter-signal" {
	# CR r8 Major (spec change from the earlier drop-and-vouch behavior):
	# an ok batch where EVERY findings value is non-numeric proves nothing
	# - a count built from zero readable values must clear the ran-signal
	# instead of landing in the 1-round all-clean tier.
	_log_p05 HEAD "<all>" null ok
	_scaler
	[ "$status" -eq 0 ]
	[[ $output == *"no numeric findings values"* ]] || return 1
	[[ $output == *"ROUNDS=2"* ]] || return 1
	[[ $output == *"tier=no-prefilter-signal"* ]]
}

@test "scaler: later 0-finding CLI batch does not hide an earlier CLI's findings" {
	# CR-in-CI #2524 Major: copilot logs 5 findings, a LATER gemini run
	# logs 0 for the same sha. The old single global max_by(.ts) took only
	# the newest bucket -> 0 -> false all-clean. Per-cli latest + sum
	# across CLIs must keep the 5 -> moderate tier.
	_log_p05 HEAD code-reviewer 5 ok
	sha=$(cd "$WORK" && git rev-parse HEAD)
	printf '{"ts":"2026-07-08T00:00:10Z","sha":"%s","phase":"0.5","cli":"gemini","agent":"code-reviewer","findings":0,"status":"ok"}\n' "$sha" \
		>>"$WORK/.claude/logs/phase0.5-run.jsonl"
	_scaler
	[ "$status" -eq 0 ]
	[[ $output == *"phase0.5=5"* ]] || return 1
	[[ $output == *"ROUNDS=3"* ]] || return 1
	[[ $output == *"tier=moderate"* ]]
}

@test "scaler: same-CLI re-run takes only its LATEST batch (no double-count)" {
	# Re-running one prefilter on the same sha (amend / post-commit rerun)
	# must supersede its earlier batch, not sum both: copilot 3 at
	# 00:00:00 then copilot 1 at 00:00:20 -> count 1 (minimal), not 4.
	_log_p05 HEAD code-reviewer 3 ok
	_log_p05 HEAD code-reviewer 1 ok "2026-07-08T00:00:20Z"
	_scaler
	[ "$status" -eq 0 ]
	[[ $output == *"phase0.5=1"* ]] || return 1
	[[ $output == *"tier=minimal"* ]]
}

@test "#2523 scaler: a CR entry on THIS branch's lineage still escalates" {
	# Baseline for the scoping tests below: an entry whose sha IS an ancestor of
	# HEAD must be read exactly as before the branch-scoping change.
	# Use a STRICT ancestor (main's tip, one commit behind feat/test) rather than
	# HEAD itself — HEAD would pass under a naive sha-equality check too, so it
	# cannot distinguish real ancestry validation from equality (CR).
	sha=$(cd "$WORK" && git rev-parse main)
	mkdir -p "$WORK/.claude/logs"
	# #2568: current-writer shape (complete stamped since #2544). The field is
	# not load-bearing for the count asserted here — an incomplete row floors
	# at the same value — but it is what lets the scaler treat a row as this
	# branch's CR report (#1199), so the fixture models the writer that exists.
	printf '{"sha":"%s","findings":4,"complete":true}\n' "$sha" >>"$WORK/.claude/logs/cr-local-review.jsonl"
	_scaler
	[ "$status" -eq 0 ]
	[[ $output == *"cr=4"* ]]
}

@test "#2523 scaler: a CR entry from a SIBLING branch is ignored (not an ancestor)" {
	# The log is append-only and shared across branches, so a bare `tail -1`
	# could read a sibling's entry and over-escalate this branch's tier. A
	# commit on an unmerged sibling is NOT an ancestor of HEAD, so it is skipped.
	other=$(cd "$WORK" && git checkout -q -b sibling/other main &&
		printf 'sibling\n' >s.txt && git add -A && git commit -qm sibling &&
		git rev-parse HEAD)
	(cd "$WORK" && git checkout -q feat/test)
	mkdir -p "$WORK/.claude/logs"
	printf '{"sha":"%s","findings":9,"complete":true}\n' "$other" >>"$WORK/.claude/logs/cr-local-review.jsonl" # #2568: current-writer shape
	_scaler
	[ "$status" -eq 0 ]
	# 9 findings from the sibling must NOT leak in.
	[[ $output != *"cr=9"* ]] || return 1
	[[ $output == *"cr=0"* ]]
}

@test "#2523 scaler: ALL-malformed CR rows force the minimal tier (never vouch clean)" {
	# Rows present but none yielding a usable count is an UNREADABLE log, not a
	# clean branch. Vouching cr=0 there would silently lower the round cap.
	sha=$(cd "$WORK" && git rev-parse main)
	mkdir -p "$WORK/.claude/logs"
	# The STRING "0" is the dangerous one: jq string-interpolation renders it
	# identically to the NUMBER 0, so without a type check it would pass the
	# canonical-decimal guard as a valid 0 and vouch a clean branch (CR-in-CI).
	# #2568: rows carry complete:true (current-writer shape) — the corrupt
	# part under test is the findings VALUE, and a writer that garbles the
	# count can garble it on an otherwise well-formed row.
	{
		printf '{"sha":"%s","findings":"abc","complete":true}\n' "$sha"
		printf '{"sha":"%s","findings":"008","complete":true}\n' "$sha"
		printf '{"sha":"%s","findings":"0","complete":true}\n' "$sha"
	} >>"$WORK/.claude/logs/cr-local-review.jsonl"
	_scaler
	[ "$status" -eq 0 ]
	[[ $output == *"no usable findings values"* ]] || return 1
	[[ $output == *"cr=1"* ]] || return 1
	[[ $output != *"cr=0"* ]]
}

@test "#2523 scaler: an unattributable row FLOORS a lower ancestor count" {
	# Unattributable rows (no resolvable sha) cannot be ordered against branch
	# rows, so they are tracked separately and combined by MAX. A higher
	# unattributable count must therefore raise the tier above a lower ancestor
	# one — admitting those rows may never LOWER cr_count.
	sha=$(cd "$WORK" && git rev-parse main)
	mkdir -p "$WORK/.claude/logs"
	printf '{"sha":"%s","findings":2,"complete":true}\n' "$sha" >>"$WORK/.claude/logs/cr-local-review.jsonl"
	_log_cr 9 # no .sha field → unattributable
	_scaler
	[ "$status" -eq 0 ]
	[[ $output == *"cr=9"* ]] || return 1
	[[ $output != *"cr=2"* ]]
}

@test "#2523 scaler: a malformed row alongside an ancestor 0 floors at cr=1" {
	# The other fail-closed shape: a usable value EXISTS (0, from a clean
	# ancestor) so the all-malformed branch does not fire, but a rejected row
	# means the log was not fully readable — vouching clean would lower the cap.
	sha=$(cd "$WORK" && git rev-parse main)
	mkdir -p "$WORK/.claude/logs"
	{
		printf '{"sha":"%s","findings":0,"complete":true}\n' "$sha"
		printf '{"sha":"%s","findings":"abc","complete":true}\n' "$sha"
	} >>"$WORK/.claude/logs/cr-local-review.jsonl"
	_scaler
	[ "$status" -eq 0 ]
	[[ $output == *"flooring at the minimal tier"* ]] || return 1
	[[ $output == *"cr=1"* ]] || return 1
	[[ $output != *"cr=0"* ]]
}

@test "#2523 scaler: newest ANCESTOR entry wins over an older ancestor entry" {
	# Forward walk keeps the LAST ancestor match, so a re-review on the same
	# branch supersedes its earlier entry rather than the file order deciding.
	sha=$(cd "$WORK" && git rev-parse HEAD)
	mkdir -p "$WORK/.claude/logs"
	printf '{"sha":"%s","findings":7,"complete":true}\n' "$sha" >>"$WORK/.claude/logs/cr-local-review.jsonl"
	printf '{"sha":"%s","findings":1,"complete":true}\n' "$sha" >>"$WORK/.claude/logs/cr-local-review.jsonl"
	_scaler
	[ "$status" -eq 0 ]
	[[ $output == *"cr=1"* ]]
}

@test "scaler: MIXED malformed batch still sums the readable values" {
	# The type filter stays defensive for partial corruption: one null +
	# one numeric 4 -> sum 4, signal intact -> moderate tier.
	_log_p05 HEAD comment-analyzer null ok
	_log_p05 HEAD pr-test-analyzer 4 ok
	_scaler
	[ "$status" -eq 0 ]
	[[ $output == *"phase0.5=4"* ]] || return 1
	[[ $output == *"ROUNDS=3"* ]] || return 1
	[[ $output == *"tier=moderate"* ]]
}
