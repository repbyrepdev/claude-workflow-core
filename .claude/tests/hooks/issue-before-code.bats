#!/usr/bin/env bats
# covers: hooks/issue-before-code.sh
#
# #2416 creation-time branch-convention + issue-lineage gate. PreToolUse Bash
# hook that refuses `git checkout -b|-B` / `git switch -c|-C|--create` for
# malformed work-branch names (ALL types now, not just feat/) and for valid
# names whose issue doesn't exist or isn't assigned to the operator. Convention
# is sourced from the SSOT (_lib/branch-convention.sh); the missing-vs-transient
# gh classification from _lib/gh-issue-classify.sh. These tests lock the
# decision matrix end-to-end:
#   malformed (chore/labels/2289-x; old dash form; force-create verbs)  → deny
#   scratch (no <type>/ prefix) / non-branch command                    → allow
#   inline ISSUE_BEFORE_CODE_SKIP sentinel                              → allow (bypass)
#   valid + issue missing on GitHub                                     → deny (not found)
#   valid + issue exists + assigned @me                                → allow
#   valid + issue exists but NOT assigned                              → deny
#   valid + transient gh failure (incl DNS-host) / gh absent / jq fail → allow (fail-open)
#
# Hermetic: a stub `gh` on PATH drives the gh-dependent outcomes. The REAL hook
# runs so its `../_lib/*.sh` resolves the real SSOTs + deny/sentinel libs
# (exercising the real permissionDecision:deny path). EVERY test asserts
# `$status -eq 0` (the hook always exits 0 — deny is signalled via JSON, not a
# non-zero rc), so a crash that merely fails to print the deny JSON, or one that
# crashes after printing it, can't pass spuriously (repo memory: the bats
# negative-assertion trap).

setup() {
	HOOK="${BATS_TEST_DIRNAME}/../../../hooks/issue-before-code.sh"
	[ -f "$HOOK" ] || return 1
	TEST_TMP=$(mktemp -d -t ibc.XXXXXX) || return 1
	mkdir -p "$TEST_TMP/bin"
	export PATH="$TEST_TMP/bin:$PATH"
	# Default gh poison: any gh call fails loudly so decisions made BEFORE gh
	# (malformed/scratch/bypass) can't silently depend on the network. gh-path
	# tests override via _stub_gh.
	cat >"$TEST_TMP/bin/gh" <<'POISON'
#!/bin/bash
echo "ibc-test: gh called unexpectedly: $*" >&2
exit 97
POISON
	chmod +x "$TEST_TMP/bin/gh"
}

teardown() {
	[ -n "${TEST_TMP:-}" ] && [ -d "$TEST_TMP" ] && [[ $TEST_TMP == */ibc.* ]] && rm -rf "$TEST_TMP"
	return 0
}

# Install a gh stub. $1 = mode controlling the `issue view` + `api user` arms.
# Both arms match BOTH argv positions (api user / issue view) to mirror the
# exact calls the hook makes and to catch an arg-shape regression in the stub.
_stub_gh() {
	local mode="$1"
	cat >"$TEST_TMP/bin/gh" <<EOF
#!/bin/bash
if [ "\$1" = "api" ] && [ "\$2" = "user" ]; then
	case "$mode" in
	apifail) echo "gh: HTTP 401 auth error" >&2; exit 1 ;;
	emptylogin) printf '' ; exit 0 ;;
	*) echo "me"; exit 0 ;;
	esac
fi
if [ "\$1" = "issue" ] && [ "\$2" = "view" ]; then
	case "$mode" in
	assigned) printf '%s' '{"assignees":[{"login":"me"}]}'; exit 0 ;;
	unassigned) printf '%s' '{"assignees":[]}'; exit 0 ;;
	notfound) echo "GraphQL: Could not resolve to an issue or pull request with the number" >&2; exit 1 ;;
	dnshost) echo "fatal: unable to access: Could not resolve host: api.github.com" >&2; exit 1 ;;
	transient) echo "error connecting to api.github.com port 443: Connection refused" >&2; exit 1 ;;
	badjson) printf '%s' 'NOT VALID JSON'; exit 0 ;;
	*) printf '%s' '{"assignees":[{"login":"me"}]}'; exit 0 ;;
	esac
fi
echo "ibc-stub: unexpected gh \$*" >&2
exit 1
EOF
	chmod +x "$TEST_TMP/bin/gh"
}

# Run the hook with a tool_input.command payload built safely via jq.
_run_hook() {
	local cmd="$1" payload
	payload=$(jq -nc --arg c "$cmd" '{tool_input: {command: $c}}')
	run bash -c 'printf "%s" "$1" | "$2" 2>&1' _ "$payload" "$HOOK"
}

# A git repo of its own, printed physically. A bypass logs its audit row in
# the repo the CALL works in (#2668), so a test that bypasses passes this as
# the call's cwd: otherwise the row lands in the tree the suite runs from, as
# a record of a bypass nobody made.
_call_repo() {
	local repo="$BATS_TEST_TMPDIR/call-repo"
	git init -q "$repo" && (cd "$repo" && pwd -P)
}

# --- malformed work branch → deny (hook still exits 0; deny is via JSON) ---

@test "REGRESSION #2289: chore/labels/2289-x denied at creation" {
	_run_hook "git checkout -b chore/labels/2289-area-infra-normalize"
	[ "$status" -eq 0 ]
	[[ $output == *'"permissionDecision":"deny"'* ]]
}

@test "old dash version form (feat/v0.34-W/...) denied (converged out)" {
	_run_hook "git checkout -b feat/v0.34-W/708-x"
	[ "$status" -eq 0 ]
	[[ $output == *'"permissionDecision":"deny"'* ]]
}

@test "git switch -c malformed work branch also denied" {
	_run_hook "git switch -c fix/badversion/5-x"
	[ "$status" -eq 0 ]
	[[ $output == *'"permissionDecision":"deny"'* ]]
}

@test "git checkout -B (force-create) malformed denied" {
	_run_hook "git checkout -B chore/labels/2289-x"
	[ "$status" -eq 0 ]
	[[ $output == *'"permissionDecision":"deny"'* ]]
}

@test "git switch --create malformed denied" {
	_run_hook "git switch --create fix/badversion/5-x"
	[ "$status" -eq 0 ]
	[[ $output == *'"permissionDecision":"deny"'* ]]
}

@test "git switch -C (force-create short form) malformed denied" {
	_run_hook "git switch -C fix/badversion/5-x"
	[ "$status" -eq 0 ]
	[[ $output == *'"permissionDecision":"deny"'* ]]
}

@test "git switch --create=<name> (equals form) malformed denied" {
	_run_hook "git switch --create=chore/labels/2289-x"
	[ "$status" -eq 0 ]
	[[ $output == *'"permissionDecision":"deny"'* ]]
}

@test "git checkout --orphan malformed denied" {
	_run_hook "git checkout --orphan chore/labels/2289-x"
	[ "$status" -eq 0 ]
	[[ $output == *'"permissionDecision":"deny"'* ]]
}

@test "git switch --orphan malformed denied" {
	_run_hook "git switch --orphan fix/badversion/5-x"
	[ "$status" -eq 0 ]
	[[ $output == *'"permissionDecision":"deny"'* ]]
}

@test "trailing-dash slug denied (kebab-case violation)" {
	_run_hook "git checkout -b feat/v1.2.3/5-foo-"
	[ "$status" -eq 0 ]
	[[ $output == *'"permissionDecision":"deny"'* ]]
}

@test "no-issue shape (<type>/vX.Y.Z/<slug>) denied, and the deny names the scratch path (#2667)" {
	# A consumer's PR #1226 branch: no issue number, so it is malformed. The
	# operator doing no-issue work needs to hear where that work goes.
	_run_hook "git checkout -b chore/v4.33.0/statusline-payload-tap"
	[ "$status" -eq 0 ] || return 1
	[[ $output == *'"permissionDecision":"deny"'* ]] || return 1
	[[ $output == *'scratch branch (no <type>/ prefix)'* ]] || return 1
	[[ $output == *'[no-issue: <reason>]'* ]]
}

# --- scratch / non-branch → allow ---

@test "scratch name (no <type>/ prefix) allowed" {
	_run_hook "git checkout -b myquickfix"
	[ "$status" -eq 0 ]
	[[ $output != *'"permissionDecision":"deny"'* ]]
}

@test "non-branch-creation command allowed (no false positive)" {
	_run_hook "ls -la"
	[ "$status" -eq 0 ]
	[[ $output != *'"permissionDecision":"deny"'* ]]
}

# --- bypass sentinel → allow ---

@test "inline ISSUE_BEFORE_CODE_SKIP bypasses a malformed name" {
	local repo
	repo=$(_call_repo)
	_run_hook_in 'ISSUE_BEFORE_CODE_SKIP=1 ISSUE_BEFORE_CODE_SKIP_REASON="test" git checkout -b chore/labels/2289-x' "$repo"
	[ "$status" -eq 0 ]
	[[ $output != *'"permissionDecision":"deny"'* ]] || return 1
	[ -s "$repo/.claude/logs/issue-before-code-skip.jsonl" ]
}

# --- valid branch → issue existence + assignment via stub gh ---

@test "valid branch + issue exists + assigned @me → allow" {
	_stub_gh assigned
	_run_hook "git checkout -b feat/v0.34.73/2416-branch-convention-ssot"
	[ "$status" -eq 0 ]
	[[ $output != *'"permissionDecision":"deny"'* ]]
}

@test "valid branch + issue missing on GitHub → deny (and names the extracted issue)" {
	_stub_gh notfound
	_run_hook "git checkout -b feat/v0.34.73/12345-phantom"
	[ "$status" -eq 0 ]
	[[ $output == *'"permissionDecision":"deny"'* ]] || return 1
	# proves branch_convention_extract_issue fed the right number through
	[[ $output == *'12345'* ]]
}

@test "valid branch + issue exists but NOT assigned → deny" {
	_stub_gh unassigned
	_run_hook "git checkout -b feat/v0.34.73/2416-x"
	[ "$status" -eq 0 ]
	[[ $output == *'"permissionDecision":"deny"'* ]]
}

# --- fail-open paths (all must ALLOW, and exit 0) ---

@test "valid + transient gh failure → allow (fail-open)" {
	_stub_gh transient
	_run_hook "git checkout -b feat/v0.34.73/2416-x"
	[ "$status" -eq 0 ]
	[[ $output != *'"permissionDecision":"deny"'* ]]
}

@test "REGRESSION: valid + DNS-host gh error → allow (NOT false not-found deny)" {
	# The pre-#2416-r2 classifier matched 'Could not resolve' and would deny a
	# DNS blip as 'issue not found'. The shared classifier must skip it.
	_stub_gh dnshost
	_run_hook "git checkout -b feat/v0.34.73/2416-x"
	[ "$status" -eq 0 ]
	[[ $output != *'"permissionDecision":"deny"'* ]]
}

@test "valid + gh api user fails → allow (fail-open)" {
	_stub_gh apifail
	_run_hook "git checkout -b feat/v0.34.73/2416-x"
	[ "$status" -eq 0 ]
	[[ $output != *'"permissionDecision":"deny"'* ]]
}

@test "valid + gh api user returns empty login → allow (fail-open)" {
	_stub_gh emptylogin
	_run_hook "git checkout -b feat/v0.34.73/2416-x"
	[ "$status" -eq 0 ]
	[[ $output != *'"permissionDecision":"deny"'* ]]
}

@test "valid + malformed assignees JSON (jq fails) → allow (fail-open)" {
	_stub_gh badjson
	_run_hook "git checkout -b feat/v0.34.73/2416-x"
	[ "$status" -eq 0 ]
	[[ $output != *'"permissionDecision":"deny"'* ]]
}

@test "valid + gh absent on PATH → allow (fail-open)" {
	# Isolated bin containing EVERY executable on the current PATH EXCEPT gh, so
	# `command -v gh` fails and the gh-absent guard (not the transient path) is
	# exercised — without a hardcoded tool list to keep in sync as the hook's
	# dependencies change.
	local gobin="$TEST_TMP/nogh" d f b
	mkdir -p "$gobin"
	local _dirs
	IFS=: read -ra _dirs <<<"$PATH"
	for d in "${_dirs[@]}"; do
		[ "$d" = "$TEST_TMP/bin" ] && continue # skip our own poison-gh stub dir
		[ -d "$d" ] || continue
		for f in "$d"/*; do
			b=$(basename "$f")
			[ "$b" = gh ] && continue
			[ -x "$f" ] && [ ! -e "$gobin/$b" ] && ln -sf "$f" "$gobin/$b"
		done
	done
	local payload
	payload=$(jq -nc --arg c "git checkout -b feat/v0.34.73/2416-x" '{tool_input: {command: $c}}')
	# Invoke the hook directly (its #!/bin/bash shebang is absolute, so the
	# interpreter resolves regardless of PATH) with PATH scrubbed of gh; feed the
	# payload via herestring. A `bash -c` wrapper would itself need bash on PATH.
	run env PATH="$gobin" "$HOOK" <<<"$payload"
	[ "$status" -eq 0 ]
	[[ $output != *'"permissionDecision":"deny"'* ]]
}

# Build a hook layout under $TEST_TMP/repo with the deny + sentinel libs present
# but BOTH SSOT libs (branch-convention.sh AND gh-issue-classify.sh) ABSENT. The
# convention-missing fail-closed path fires first (before the classifier check),
# which is what these tests exercise. Echoes the path to the copied hook.
_hook_without_convention_lib() {
	local root="$TEST_TMP/repo"
	mkdir -p "$root/hooks" "$root/_lib"
	cp "$HOOK" "$root/hooks/issue-before-code.sh"
	local libdir="${BATS_TEST_DIRNAME}/../../../_lib"
	cp "$libdir/hook-deny.sh" "$libdir/hook-inline-sentinel.sh" "$libdir/call-repo.sh" "$root/_lib/"
	# deliberately NOT copying branch-convention.sh
	printf '%s' "$root/hooks/issue-before-code.sh"
}

@test "missing branch-convention SSOT lib → deny (fail-closed)" {
	local hook payload
	hook=$(_hook_without_convention_lib)
	payload=$(jq -nc --arg c "git checkout -b wip" '{tool_input: {command: $c}}')
	run bash -c 'printf "%s" "$1" | "$2" 2>&1' _ "$payload" "$hook"
	[ "$status" -eq 0 ]
	[[ $output == *'"permissionDecision":"deny"'* ]] || return 1
	[[ $output == *'missing required SSOT library'* ]]
}

@test "missing SSOT lib + ISSUE_BEFORE_CODE_SKIP → allow (bypass reachable before fail-closed)" {
	local hook repo
	hook=$(_hook_without_convention_lib)
	repo=$(_call_repo)
	_run_hook_in 'ISSUE_BEFORE_CODE_SKIP=1 ISSUE_BEFORE_CODE_SKIP_REASON="x" git checkout -b wip' "$repo" "$hook"
	[ "$status" -eq 0 ]
	[[ $output != *'"permissionDecision":"deny"'* ]] || return 1
	[ -s "$repo/.claude/logs/issue-before-code-skip.jsonl" ]
}

# --- the repo the command runs in, and quoted prefixes (#2659) --------------

# A gh that knows the issue ONLY when asked from $1: the shape of a session
# that started in one repo and branches in another.
_stub_gh_only_in() {
	local right
	right=$(cd "$1" && pwd -P) || return 1
	cat >"$TEST_TMP/bin/gh" <<EOF
#!/bin/bash
if [ "\$1" = "api" ] && [ "\$2" = "user" ]; then echo me; exit 0; fi
if [ "\$1" = "issue" ] && [ "\$2" = "view" ]; then
	if [ "\$(pwd -P)" = "$right" ]; then printf '%s' '{"assignees":[{"login":"me"}]}'; exit 0; fi
	echo "GraphQL: Could not resolve to an issue or pull request with the number of 2659. (repository.issue)" >&2
	exit 1
fi
exit 1
EOF
	chmod +x "$TEST_TMP/bin/gh"
}

_run_hook_in() { # $1 = command, $2 = payload cwd, [$3 = hook]; the hook itself runs from $TEST_TMP
	local payload
	payload=$(jq -nc --arg c "$1" --arg d "$2" '{tool_input: {command: $c}, cwd: $d}')
	run bash -c 'cd "$3" && printf "%s" "$1" | "$2" 2>&1' _ "$payload" "${3:-$HOOK}" "$TEST_TMP"
}

@test "the issue is looked up in the repo the command runs in, not the hook's own cwd" {
	mkdir -p "$TEST_TMP/plugin-repo"
	_stub_gh_only_in "$TEST_TMP/plugin-repo"
	_run_hook_in "git switch -c fix/v0.34.320/2659-x" "$TEST_TMP/plugin-repo"
	[ "$status" -eq 0 ]
	[[ $output != *'"permissionDecision":"deny"'* ]] || {
		echo "the issue was looked up outside the payload cwd: $output"
		return 1
	}
	# The control: the same issue from a repo that lacks it is still refused.
	mkdir -p "$TEST_TMP/other-repo"
	_run_hook_in "git switch -c fix/v0.34.320/2659-x" "$TEST_TMP/other-repo"
	[ "$status" -eq 0 ]
	[[ $output == *'"permissionDecision":"deny"'* ]] || {
		echo "a repo without the issue no longer refuses: $output"
		return 1
	}
}

@test "a quoted env prefix with spaces does not hide a branch creation" {
	# Both quote styles: the single-quoted alternative is spelled through
	# `_q` in the pattern, so a slip there would skip the gate for it alone.
	local cmd
	for cmd in \
		'FOO="two words" git checkout -b chore/labels/2289-x' \
		"FOO='two words' git checkout -b chore/labels/2289-x"; do
		_run_hook "$cmd"
		[ "$status" -eq 0 ] || return 1
		[[ $output == *'"permissionDecision":"deny"'* ]] || {
			echo "a malformed branch slipped past behind a quoted prefix ($cmd): $output"
			return 1
		}
	done
}

@test "the bypass is recognised (and logged) when its reason has spaces" {
	# (#2668) The row lands in the call's repo, and the bypass applies only
	# once it does.
	local repo
	repo=$(_call_repo)
	_run_hook_in 'ISSUE_BEFORE_CODE_SKIP=1 ISSUE_BEFORE_CODE_SKIP_REASON="two words" git checkout -b chore/labels/2289-x' "$repo"
	[ "$status" -eq 0 ]
	[[ $output != *'"permissionDecision":"deny"'* ]] || return 1
	[[ $output == *"bypassing (reason: two words; logged to $repo/.claude/logs/"* ]] || {
		echo "the bypass never ran, so it was never logged: $output"
		return 1
	}
	run jq -r .reason "$repo/.claude/logs/issue-before-code-skip.jsonl"
	[ "$output" = "two words" ]
}

# --- a branch created through git -C or behind a cd (#2697) --------------------

@test "a malformed branch created through git -C or behind a cd is denied too (#2697)" {
	local repo c
	repo=$(_call_repo)
	for c in "git -C $repo checkout -b chore/labels/2289-x" \
		"cd $repo && git switch -c fix/badversion/5-x" \
		"(cd \"$repo\" && git checkout -B chore/labels/2289-x)"; do
		_run_hook "$c"
		[ "$status" -eq 0 ] || return 1
		[[ $output == *'"permissionDecision":"deny"'* ]] || {
			echo "not denied: $c"
			echo "$output"
			return 1
		}
	done
}

@test "a branch name ends at the subshell's closing paren (#2697)" {
	# `(cd <dir> && git checkout -b <name>)`: the `)` is the shell's, not the
	# name's. Read as part of it, a valid name would be denied as malformed.
	_stub_gh notfound
	local repo
	repo=$(_call_repo)
	_run_hook "(cd $repo && git checkout -b fix/v0.0.2/2-y)"
	[ "$status" -eq 0 ] || return 1
	[[ $output == *"branch 'fix/v0.0.2/2-y' references issue #2 but it does not exist"* ]] || {
		echo "$output"
		return 1
	}
}
