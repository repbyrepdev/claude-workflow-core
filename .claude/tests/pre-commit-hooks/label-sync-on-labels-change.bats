#!/usr/bin/env bats
# covers: pre-commit-hooks/label-sync-on-labels-change.sh
#
# #2711: the hook previews the consumer's label sync when a commit stages
# .github/labels.yml. pre-commit runs a remote repo's hooks from its own cache,
# with the consumer's checkout as the working directory, so these tests run a
# copy of the hook from a folder outside the fixture repo, laid out as that
# cache is: it must check the repo it runs in, not the one it is installed in.
# The consumer's replica is a stub that records its arguments.

setup() {
	SRC="${BATS_TEST_DIRNAME}/../../../pre-commit-hooks/label-sync-on-labels-change.sh"
	PLUGIN="${BATS_TEST_DIRNAME}/../../.."
	[ -f "$SRC" ]
	T=$(mktemp -d -t label-sync-preview.XXXXXX) || return 1
	mkdir -p "$T/cache/repo1234/pre-commit-hooks"
	cp "$SRC" "$T/cache/repo1234/pre-commit-hooks/"
	HOOK="$T/cache/repo1234/pre-commit-hooks/label-sync-on-labels-change.sh"
	R="$T/consumer"
	mkdir -p "$R/.claude/local-backups" "$R/.claude/hooks" "$R/.github" "$R/docs"
	git -C "$R" init -q
	# git reports the repo by its real path (macOS's /var is /private/var).
	RR=$(cd "$R" && pwd -P)
	cat >"$R/.claude/local-backups/label-sync.sh" <<'STUB'
#!/bin/bash
echo "$*" >>"$CALLS"
echo "stub sync $*"
exit "${STUB_RC:-0}"
STUB
	chmod +x "$R/.claude/local-backups/label-sync.sh"
	export CALLS="$T/calls"
	: >"$CALLS"
}

teardown() {
	if [ -n "${T:-}" ]; then rm -rf "${T:?}"; fi
}

@test "previews the repo it runs in, not the one it is installed in" {
	cd "$R"
	run "$HOOK"
	[ "$status" -eq 0 ]
	[[ $output == *"=== labels.yml changed — running label-sync --dry-run ==="* ]] || return 1
	[[ $output == *"stub sync --dry-run"* ]] || return 1
	[ "$(cat "$CALLS")" = "--dry-run" ]
}

@test "finds the repo from a subfolder of it" {
	cd "$R/docs"
	run "$HOOK"
	[ "$status" -eq 0 ]
	[[ $output == *"=== labels.yml changed — running label-sync --dry-run ==="* ]] || return 1
	[[ $output == *"stub sync --dry-run"* ]] || return 1
	[ "$(cat "$CALLS")" = "--dry-run" ]
}

@test "ACTIONS_MODE=remote: the workflow syncs, so there is no preview" {
	printf '#!/bin/bash\necho remote\n' >"$R/.claude/hooks/_read-actions-mode.sh"
	chmod +x "$R/.claude/hooks/_read-actions-mode.sh"
	cd "$R"
	run "$HOOK"
	[ "$status" -eq 0 ]
	# Silent: no preview header, no replica output, no warning.
	[ -z "$output" ]
	[ ! -s "$CALLS" ]
}

@test "a missing replica warns, naming where it looked, and never blocks the commit" {
	rm "$R/.claude/local-backups/label-sync.sh"
	cd "$R"
	run "$HOOK"
	[ "$status" -eq 0 ]
	[[ $output == *"label-sync replica missing at $RR/.claude/local-backups/label-sync.sh — skipping"* ]] || return 1
}

@test "a failed preview warns with its exit code and never blocks the commit" {
	export STUB_RC=3
	cd "$R"
	run "$HOOK"
	[ "$status" -eq 0 ]
	[[ $output == *"label-sync --dry-run exited 3 — review output above before pushing"* ]] || return 1
}

@test "outside a git repo it refuses and says why" {
	mkdir -p "$T/plain"
	cd "$T/plain"
	# GIT_CEILING_DIRECTORIES stops git's upward repo discovery at $T.
	run env GIT_CEILING_DIRECTORIES="$(cd "$T" && pwd -P)" "$HOOK"
	[ "$status" -eq 2 ]
	[[ $output == *"label-sync-on-labels-change: not in a git repo — refusing to preview"* ]] || return 1
	[ ! -s "$CALLS" ]
}

@test "pre-commit runs it only for .github/labels.yml, in the published and the dogfood definitions" {
	# A skip would pass the suite without checking the trigger, so a missing
	# yq fails the test instead.
	command -v yq >/dev/null 2>&1 || {
		echo "yq (mikefarah/yq v4+) is required to check the hook's trigger: brew install yq" >&2
		return 1
	}
	published=$(yq -r '.[] | select(.id == "label-sync-on-labels-change") | .files' "$PLUGIN/.pre-commit-hooks.yaml")
	dogfood=$(yq -r '.repos[].hooks[] | select(.id == "label-sync-on-labels-change") | .files' "$PLUGIN/.pre-commit-config.yaml")
	[ "$published" = '^\.github/labels\.yml$' ]
	[ "$dogfood" = "$published" ]
	# pre-commit matches `files` with Python's re.search against each staged path.
	python3 - "$published" <<'PY'
import re, sys
pattern = sys.argv[1]
assert re.search(pattern, ".github/labels.yml")
for path in ("SETUP.md", ".github/labeler.yml", ".github/labels.yml.bak", "docs/.github/labels.yml"):
    assert not re.search(pattern, path), path
PY
}
