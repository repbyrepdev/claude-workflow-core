#!/bin/bash
set -euo pipefail
# (#87) Pre-commit gate: hook add must bump plugin.json version.
#
# Plugin-cache directory selection on consumer machines is keyed on
# .claude-plugin/plugin.json.version. Without a bump, new hooks ship
# in source but never reach consumer environments.
#
# Fires on ANY staged change (add/modify/rename) to hook files in
# either layout:
#   - `hooks/*.sh` (plugin source-tree, single-level)
#   - `.claude/hooks/*.sh` (consumer layout — also plugin-shipped per
#     plugin.json description)
# No content-aware filtering — comment-only or whitespace-only edits
# also require a bump. Use PLUGIN_VERSION_BUMP_SKIP=1 for genuinely
# no-op edits (audit-logged to stderr — ephemeral, not persistent).
#
# THE BASELINE (#2697) is the latest release: the highest strict `vX.Y.Z`
# tag reachable from HEAD. The version the commit will carry (plugin.json in
# the index, which is the committed copy when it is not staged) must be
# newer than it, so one bump covers a whole unreleased branch. The gate used
# to compare with HEAD: a branch that had already bumped to an unreleased
# version was refused again on its second hook change, and paid for each one
# with a pointless extra bump or a PLUGIN_VERSION_BUMP_SKIP.
#   - Reachable from HEAD: a release cut on main after this branch forked
#     counts once the branch is rebased onto it (release.sh refuses to tag a
#     version older than any existing tag either way).
#   - Strict `vX.Y.Z` only: release.sh tags `v<plugin.json version>`, and a
#     pre-release tag (`v1.0.0-rc1`) is no release that consumers pin.
#
# FALLBACK, when no release tag is reachable (a fresh repo, a clone without
# tags): the rule this gate always had, and it says so on stderr. plugin.json
# must be staged with a version that differs from HEAD's, so every commit
# that changes a hook bumps again.
#
# Downgrade catch (#74-adjacent): a version below the latest release fails,
# and so does a staged version below HEAD's, with or without a release tag.
# Either breaks consumer pins. Compared via `sort -V` so semver-aware
# (0.10.0 > 0.2.0).
#
# Exit codes:
#   0 — passed (no hook changes staged, or the version is newer than the
#       baseline, or bypass via env, or plugin.json absent (not in plugin
#       repo))
#   1 — failed (hooks staged without a version newer than the baseline, or
#       plugin.json downgrade)
#   2 — precondition error (jq missing, plugin.json malformed, staged
#       plugin.json has no .version, not in git repo)

if [ "${PLUGIN_VERSION_BUMP_SKIP:-0}" = "1" ]; then
	echo "plugin-version-bump-gate: PLUGIN_VERSION_BUMP_SKIP=1 — passing through (audit logged)" >&2
	exit 0
fi

if ! command -v jq >/dev/null 2>&1; then
	echo "plugin-version-bump-gate: jq required but not installed" >&2
	exit 2
fi

REPO_ROOT=$(git rev-parse --show-toplevel 2>/dev/null) || {
	echo "plugin-version-bump-gate: not in a git repo" >&2
	exit 2
}
cd "$REPO_ROOT"

PLUGIN_JSON=".claude-plugin/plugin.json"
if [ ! -f "$PLUGIN_JSON" ]; then
	echo "plugin-version-bump-gate: $PLUGIN_JSON not found (not in plugin repo?) — passing through" >&2
	exit 0
fi
if ! jq empty "$PLUGIN_JSON" 2>/dev/null; then
	echo "plugin-version-bump-gate: $PLUGIN_JSON is malformed JSON" >&2
	exit 2
fi

# Find staged hook files. Matches both layouts (single-level only —
# nested subdirs are out of scope; plugin runtime only loads top-
# level files). Uses --name-only (correct rename handling — unlike
# --name-status whose 3-column rename format would trap awk-on-$2).
# Pathspec `*` in git is path-recursive by default, so we filter
# afterwards with grep for the single-level glob shape.
hooks_staged=$(git diff --cached --name-only --diff-filter=ACMR -- \
	'hooks/' '.claude/hooks/' 2>/dev/null |
	grep -E '^(\.claude/)?hooks/[^/]+\.sh$' || true)
if [ -z "$hooks_staged" ]; then
	# No hook changes staged → gate doesn't fire
	exit 0
fi

_list_hooks() { printf '%s\n' "$hooks_staged" | sed 's/^/  /' >&2; }

# Only suggest a concrete bump when the version is a 3-part semver we can
# safely increment. Non-semver schemes get a generic message.
_suggest_bump() { # $1 = the version to bump past
	if [[ $1 =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
		echo "Bump the patch version (e.g. $1 → $(printf '%s' "$1" | awk -F. '{printf "%s.%s.%d\n", $1, $2, $3+1}'))." >&2
	else
		echo "Bump the version per your versioning scheme." >&2
	fi
}

_newer() { # is $1 newer than $2? sort -V, so 0.10.0 beats 0.9.0
	[ "$1" != "$2" ] && [ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -1)" = "$1" ]
}

plugin_staged=$(git diff --cached --name-only | grep -Fx "$PLUGIN_JSON" || true)
# Symmetric || printf '' fallbacks — set -euo pipefail would otherwise abort
# here when git show fails (the blob missing from the index, no HEAD yet).
# An empty version gets its own message below.
staged_ver=$(git show ":$PLUGIN_JSON" 2>/dev/null | jq -r '.version // ""' || printf '')
head_ver=$(git show "HEAD:$PLUGIN_JSON" 2>/dev/null | jq -r '.version // ""' || printf '')

# The latest release. git sorts by version itself (-v:refname: v0.10.0 before
# v0.9.0), and the read loop takes the first strict vX.Y.Z with no pipe that
# SIGPIPE could break under pipefail. No HEAD yet, or no tag: no release.
release_tag=""
if tag_list=$(git tag --list 'v*' --merged HEAD --sort=-v:refname 2>/dev/null); then
	while IFS= read -r t; do
		if [[ $t =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
			release_tag=$t
			break
		fi
	done <<<"$tag_list"
fi

if [ -n "$release_tag" ]; then
	release_ver=${release_tag#v}
	if [ -z "$staged_ver" ]; then
		echo "plugin-version-bump-gate: $PLUGIN_JSON in the index has no .version field" >&2
		exit 2
	fi
	if [ "$staged_ver" = "$release_ver" ]; then
		echo "plugin-version-bump-gate: FAIL — staged hook(s) without a plugin.json version newer than the last release:" >&2
		_list_hooks
		echo "" >&2
		echo "$PLUGIN_JSON is still at $staged_ver, the version $release_tag released." >&2
		echo "Plugin-cache directory selection on consumer machines is keyed" >&2
		echo "on .claude-plugin/plugin.json.version, so a hook changed under a" >&2
		echo "released version never reaches consumer environments." >&2
		echo "" >&2
		_suggest_bump "$release_ver"
		echo "Stage $PLUGIN_JSON with this commit. One bump covers every later hook" >&2
		echo "change on this branch until the next release." >&2
		echo "Bypass (sparingly, audit-logged): PLUGIN_VERSION_BUMP_SKIP=1 git commit ..." >&2
		exit 1
	fi
	if ! _newer "$staged_ver" "$release_ver"; then
		echo "plugin-version-bump-gate: FAIL — $PLUGIN_JSON version $staged_ver is older than the latest release tag $release_tag" >&2
		echo "Downgrades break plugin-cache pinning on consumer machines." >&2
		_suggest_bump "$release_ver"
		exit 1
	fi
	# Newer than the release. Going back below HEAD inside the branch is still
	# a downgrade: a bad merge resolution, a reverted bump.
	if [ -n "$plugin_staged" ] && [ -n "$head_ver" ] && _newer "$head_ver" "$staged_ver"; then
		echo "plugin-version-bump-gate: FAIL — staged plugin.json downgrades version: $head_ver → $staged_ver" >&2
		echo "Downgrades break plugin-cache pinning on consumer machines." >&2
		exit 1
	fi
	exit 0
fi

# --- fallback: no release tag reachable from HEAD -------------------------
echo "plugin-version-bump-gate: no vX.Y.Z release tag is reachable from HEAD — comparing with HEAD instead, so every commit that changes a hook needs its own bump (fetch the tags to compare with the last release)" >&2

if [ -z "$plugin_staged" ]; then
	echo "plugin-version-bump-gate: FAIL — staged hook(s) without plugin.json bump:" >&2
	_list_hooks
	echo "" >&2
	echo "Plugin-cache directory selection on consumer machines is keyed" >&2
	echo "on .claude-plugin/plugin.json.version. Without a bump, this new" >&2
	echo "hook ships in source but never reaches consumer environments." >&2
	echo "" >&2
	echo "Fix: bump the patch in $PLUGIN_JSON and stage it with this commit." >&2
	echo "Bypass (sparingly, audit-logged): PLUGIN_VERSION_BUMP_SKIP=1 git commit ..." >&2
	exit 1
fi

if [ -z "$staged_ver" ]; then
	echo "plugin-version-bump-gate: staged $PLUGIN_JSON has no .version field" >&2
	exit 2
fi

if [ "$staged_ver" = "$head_ver" ]; then
	echo "plugin-version-bump-gate: FAIL — staged hook(s) without plugin.json version BUMP:" >&2
	_list_hooks
	echo "" >&2
	echo "Plugin.json IS staged but .version is still '$head_ver' (unchanged from HEAD)." >&2
	_suggest_bump "$head_ver"
	exit 1
fi

# Downgrade catch: the staged version must not sort below HEAD's.
if [ -n "$head_ver" ] && _newer "$head_ver" "$staged_ver"; then
	echo "plugin-version-bump-gate: FAIL — staged plugin.json downgrades version: $head_ver → $staged_ver" >&2
	echo "Downgrades break plugin-cache pinning on consumer machines." >&2
	exit 1
fi

# All good
exit 0
