#!/bin/bash
set -euo pipefail
# Introduced in #90 — producer-consumer hash-drift gate.
#
# Detects content drift between plugin-source files and their consumer-repo
# siblings. Covered set (#232):
#   - hooks/*.sh, _lib/*.sh — mirror at the consumer's .claude/hooks|_lib/.
#   - the .github "process templates" declared `hashed: true` in
#     scripts/bootstrap-manifest.yml (pull_request_template.md, commit-
#     template.yml, ISSUE_TEMPLATE/*) — byte-SSOT; these map VERBATIM to the
#     consumer repo root, NOT under .claude/. (labels/required-checks/labeler/
#     workflows are template-with-overrides and are NOT hashed here.)
#   - .semgrep/*.yml + *.yaml (#478) — the offline Phase-1 ruleset is plugin-SSOT config
#     a consumer copies VERBATIM to its repo-root .semgrep/ (NOT under .claude/),
#     so it CAN drift and is tracked. Maps to the consumer root like .github/*.
#   - scripts/*.sh + pre-commit-hooks/*.sh are NOT hashed (#247): consumers do
#     NOT byte-mirror them — the bootstrap consumer wrapper `exec`s the
#     orchestrator from the plugin cache by PIN ($PLUGIN_CACHE/$PIN/scripts/...)
#     and pre-commit-hooks run via the pinned `rev:` in .pre-commit-config.yaml,
#     so there is no consumer-side copy that could drift. (A stale .claude/
#     shadow of a helper is caught separately by pre-commit-hooks/
#     stale-shadow-guard.sh, not here.) Only mirrored files (hooks/_lib/
#     .semgrep/.github-hashed) are tracked.
#
# Two modes:
#   --generate (producer-side): compute SHA256 of each plugin source file
#       (hooks/ + _lib/ walked via find, plus the manifest's hashed:true
#       .github files) and write to .claude/.source-hashes.json. Committed
#       alongside source so consumers can verify against it after plugin
#       install.
#   --verify (consumer-side): for each entry in
#       <plugin-cache>/.claude/.source-hashes.json, compute the local
#       consumer-path hash (hooks/_lib → .claude/<path>; .github/* → <path>
#       verbatim) and warn on drift.
#
# Baseline (#2664): the manifest of the release the consumer last SYNCED —
# the version its .pre-commit-config.yaml pins. Run by pre-commit, this script
# IS that release (pre-commit's clone of the pinned `rev:`), so its own
# manifest is used; otherwise the installed cache of the pinned version. Only
# when neither exists does it fall back to the newest installed cache, with a
# NOTE. That fallback used to be the common case — the Desktop plugin cache
# auto-updates and prunes the old version — and it reported every mirror as
# drifted against a release the consumer never synced.
#
# --gate (with --verify; what pre-commit-hooks/hash-drift-verify.sh runs):
#   blocks (exit 1) only on drift in a plugin-managed path the change touches
#   — a staged path at pre-commit, a path in PRE_COMMIT_FROM_REF...
#   PRE_COMMIT_TO_REF at pre-push — checking the staged (or pushed) content.
#   A change to the plugin `rev:` or to .claude/local-overrides.yml
#   re-baselines every managed path, so then all of them are checked. Drift
#   in untouched paths is printed as an advisory with the refresh command and
#   exits 0: an unrelated commit is never blocked by mirrors it did not touch.
#
# Override list: .claude/local-overrides.yml at consumer repo root.
# STRUCTURED schema (v0.34.29 #2224) — canonical shape in
# templates/local-overrides.yml.tpl, schema-gated by
# pre-commit-hooks/local-overrides-schema-check.sh:
#   overrides:
#     - path: <consumer-relpath>
#       category: <domain-extension|superset|temp-divergence|legacy>
#       reason: <text>
#       added: <YYYY-MM-DD>
# Parsed via `yq '.overrides[].path'` (see consumer-verify block below) — only
# the `path` of each entry is treated as an override; the sibling metadata keys
# (schema_version/category/reason/added) are NOT mistaken for override paths.
# Files whose consumer path matches an `overrides[].path` are skipped from
# drift checks.
#
# Usage:
#   scripts/hash-drift.sh --generate         # producer mode
#   scripts/hash-drift.sh --verify           # consumer mode (default)
#   scripts/hash-drift.sh --verify --gate    # commit/push gate (see above)
#   scripts/hash-drift.sh --verify --plugin-cache <path>
#                                            # explicit cache dir
#
# Exit codes:
#   0 — no drift / clean (--gate: or drift only in untouched paths)
#   1 — drift detected (caller decides whether to block)
#   2 — precondition error (jq missing, files unreadable, etc.)

MODE="verify"
PLUGIN_CACHE=""
GATE=0
while [ "$#" -gt 0 ]; do
	case "$1" in
	--generate)
		MODE="generate"
		shift
		;;
	--verify)
		MODE="verify"
		shift
		;;
	--gate)
		GATE=1
		shift
		;;
	--plugin-cache)
		[ -n "${2:-}" ] || {
			echo "hash-drift: --plugin-cache requires arg" >&2
			exit 2
		}
		PLUGIN_CACHE=$2
		shift 2
		;;
	--help | -h)
		grep -E '^# ' "$0" | sed 's/^# //'
		exit 0
		;;
	*)
		echo "hash-drift: unknown arg: $1" >&2
		exit 2
		;;
	esac
done

command -v jq >/dev/null 2>&1 || {
	echo "hash-drift: jq required" >&2
	exit 2
}

# Portable SHA256: prefer sha256sum (Linux/coreutils); fall back to
# shasum (macOS). CR PR #90 r1 HIGH: capture rc + assert non-empty so
# I/O failures don't silently produce empty hashes (would emit phantom
# drift on the consumer side).
_hash_file() {
	local f=$1 out
	if command -v sha256sum >/dev/null 2>&1; then
		out=$(sha256sum "$f" 2>&1) || {
			echo "hash-drift: sha256sum failed on $f: $out" >&2
			return 2
		}
	else
		out=$(shasum -a 256 "$f" 2>&1) || {
			echo "hash-drift: shasum -a 256 failed on $f: $out" >&2
			return 2
		}
	fi
	local hex
	hex=$(printf '%s\n' "$out" | awk '{print $1}')
	[ -n "$hex" ] || {
		echo "hash-drift: hash extraction empty for $f" >&2
		return 2
	}
	printf '%s\n' "$hex"
}

# Hash $1 and emit one JSON `  "path": "hash"` entry to stdout, prefixing a
# comma after the first entry. Reads + mutates the generate-scoped globals
# `first`, `tmp`, `entries_tmp`. A file that can't be hashed (or yields a
# non-sha256 string) is a HARD error: clean the temps and exit 2 — never a
# silent omission, which would punch a coverage hole in the consumer drift
# gate. Only called inside the generate `{ }` redirect block.
_emit_hashed_entry() {
	local f=$1 hash
	hash=$(_hash_file "$f") || {
		echo "hash-drift: failed to hash $f" >&2
		rm -f "$tmp" "$entries_tmp"
		exit 2
	}
	# Hash-format validation: refuse anything that's not 64-char lowercase
	# hex (sha256). Catches silently-broken _hash_file output before ship.
	if ! [[ $hash =~ ^[0-9a-f]{64}$ ]]; then
		echo "hash-drift: invalid hash for $f: '$hash' (expected 64-char lowercase sha256 hex)" >&2
		rm -f "$tmp" "$entries_tmp"
		exit 2
	fi
	if [ "$first" -eq 1 ]; then first=0; else printf ',\n'; fi
	printf '  %s: %s' \
		"$(jq -Rn --arg p "$f" '$p')" \
		"$(jq -Rn --arg h "$hash" '$h')"
}

if [ "$MODE" = "generate" ]; then
	# Producer mode: walk hooks/ and _lib/, plus the manifest's hashed:true
	# .github files (#232), relative to the current repo.
	REPO_ROOT=$(git rev-parse --show-toplevel 2>/dev/null) || {
		echo "hash-drift: not in a git repo" >&2
		exit 2
	}
	cd "$REPO_ROOT"
	OUT=".claude/.source-hashes.json"
	mkdir -p .claude
	# v0.18.1 (#140) schema-wrap — type-design-analyzer caught that a bare
	# {path: hash} map is non-versionable: any future metadata key (e.g.
	# schema_version, algorithm) would collide with a real path. Wrapping
	# entries under `files: {...}` reserves the top-level namespace for
	# metadata. Bare-map format was never released; this is the canonical
	# initial shape.
	tmp=$(mktemp "$OUT.XXXXXX") || {
		echo "hash-drift: mktemp failed" >&2
		exit 2
	}
	# Build entries first as a JSON object, then wrap with metadata.
	# mktemp at a path OUTSIDE the OUT prefix so shellcheck SC2094 doesn't
	# confuse it with the OUT.XXXXXX tmp above.
	# shellcheck disable=SC2094  # entries_tmp + tmp are distinct files
	entries_tmp=$(mktemp "${OUT%/*}/.source-hashes.entries.XXXXXX") || {
		echo "hash-drift: mktemp entries failed" >&2
		rm -f "$tmp"
		exit 2
	}
	# .github byte-SSOT coverage: read the files declared `hashed: true` in
	# the bootstrap manifest — the single SSOT for what is byte-identical
	# across repos. Producer-only; requires yq. Materialize the list NOW (and
	# verify each declared file exists) so a yq parse failure or a missing
	# declared file fails CLOSED before we emit a partial manifest. A silent
	# coverage hole would disable the consumer drift gate for those files.
	MANIFEST="scripts/bootstrap-manifest.yml"
	GH_HASHED=""
	if [ -f "$MANIFEST" ]; then
		command -v yq >/dev/null 2>&1 || {
			echo "hash-drift: yq required to read hashed paths from $MANIFEST" >&2
			rm -f "$tmp" "$entries_tmp"
			exit 2
		}
		# Guard a malformed `hashed:` VALUE (e.g. a typo'd `ture`, or `yes`)
		# from silently dropping coverage: yq's `== true` selector skips any
		# non-`true` value, so a typo would exclude the file with NO signal
		# (#232 silent-failure-hunter). Every declared `hashed` must be a real
		# boolean — fail CLOSED on anything else.
		bad_hashed=$(yq -r '.files[] | select(.hashed != null) | select((.hashed | tag) != "!!bool") | .path' "$MANIFEST") || {
			echo "hash-drift: yq failed validating hashed: values in $MANIFEST" >&2
			rm -f "$tmp" "$entries_tmp"
			exit 2
		}
		[ -z "$bad_hashed" ] || {
			echo "hash-drift: non-boolean hashed: value(s) in $MANIFEST (typo? must be true/false):" >&2
			printf '  %s\n' "$bad_hashed" >&2
			rm -f "$tmp" "$entries_tmp"
			exit 2
		}
		GH_HASHED=$(yq -r '.files[] | select(.hashed == true) | .path' "$MANIFEST" | sort) || {
			echo "hash-drift: yq failed enumerating hashed paths in $MANIFEST" >&2
			rm -f "$tmp" "$entries_tmp"
			exit 2
		}
		while IFS= read -r ghf; do
			[ -n "$ghf" ] || continue
			[ -f "$ghf" ] || {
				echo "hash-drift: manifest declares hashed file '$ghf' but it is missing under $REPO_ROOT — refusing a coverage hole" >&2
				rm -f "$tmp" "$entries_tmp"
				exit 2
			}
		done <<<"$GH_HASHED"
	else
		# Manifest absent — a generic (non-plugin) repo, OR the plugin's own
		# manifest was moved/deleted. hooks/_lib still hash, but NO .github
		# byte-SSOT coverage is produced. Emit a NOTE so a missing manifest
		# can't silently drop .github coverage in a repo that expected it
		# (#232 silent-failure-hunter).
		echo "hash-drift: NOTE: $MANIFEST absent — hashing hooks/_lib only, no .github byte-SSOT coverage" >&2
	fi
	# shellcheck disable=SC2094  # tmp + entries_tmp are distinct files; rm -f below
	{
		printf '{\n'
		first=1
		for dir in hooks _lib; do
			[ -d "$dir" ] || continue
			while IFS= read -r f; do
				[ -f "$f" ] || continue
				_emit_hashed_entry "$f"
			done < <(find "$dir" -name '*.sh' -type f | sort)
		done
		# .semgrep/*.yml byte-SSOT (#478): the offline Phase-1 ruleset is a
		# plugin-SSOT config a consumer copies VERBATIM to its repo-root
		# .semgrep/ (NOT under .claude/), so the default verify path-mapping
		# (anything not hooks/_lib → verbatim) resolves it correctly. Unlike
		# scripts/*.sh (#247, NOT hashed — consumers exec the orchestrator from
		# the plugin cache by PIN, so no consumer copy can drift), the ruleset
		# IS a mirrored file that can drift, so it belongs in the covered set.
		if [ -d .semgrep ]; then
			while IFS= read -r f; do
				[ -f "$f" ] || continue
				_emit_hashed_entry "$f"
			done < <(find .semgrep \( -name '*.yml' -o -name '*.yaml' \) -type f | sort)
		fi
		# skills/ship-pr-cycle/run.sh byte-SSOT (#2237): the consumer wrapper is
		# the ONE skill file that must stay in lockstep with the reader — it
		# resolves the pinned-cache driver, so a stale wrapper would reintroduce
		# the desync. Hashed so refresh + the drift gate keep it current; other
		# skill wrappers are NOT hashed (no machine-reader coupling).
		if [ -f skills/ship-pr-cycle/run.sh ]; then
			_emit_hashed_entry skills/ship-pr-cycle/run.sh
		elif [ -f .claude-plugin/plugin.json ]; then
			# v0.34.32 (#2238 CR): in the real plugin this coupled wrapper MUST
			# exist; silently skipping it would drop drift coverage for the
			# cache-driver resolver. Refuse (mirrors the .github coverage-hole
			# guard above). Minimal/test producers (no plugin.json) legitimately
			# lack it → fall through + skip without aborting.
			echo "hash-drift: skills/ship-pr-cycle/run.sh missing in plugin — refusing a coverage hole for the coupled wrapper (#2237)" >&2
			rm -f "$tmp" "$entries_tmp"
			exit 2
		fi
		# .github byte-SSOT files (manifest `hashed: true`), validated above.
		# Iterate the materialized list; emit alongside hooks/_lib so the
		# producer-relative path (e.g. .github/commit-template.yml) lands in
		# the same `files` map. --verify + refresh map it back to repo-root.
		while IFS= read -r ghf; do
			[ -n "$ghf" ] || continue
			_emit_hashed_entry "$ghf"
		done <<<"$GH_HASHED"
		printf '\n}\n'
	} >"$entries_tmp"
	# Validate entries before wrapping.
	if ! jq empty "$entries_tmp" 2>/dev/null; then
		echo "hash-drift: generated entries JSON is invalid (refusing to overwrite $OUT)" >&2
		rm -f "$tmp" "$entries_tmp"
		exit 2
	fi
	# Wrap with metadata: schema_version, algorithm, producer_root,
	# then files. NOTE: deliberately NO `generated_at` field — including
	# a timestamp would break byte-equality of regenerations of the same
	# content, defeating the pre-commit + release-time idempotency check.
	if ! jq -S \
		--arg algo "sha256" \
		--arg producer_root "." \
		--argjson schema 1 \
		'{schema_version: $schema, algorithm: $algo, producer_root: $producer_root, files: .}' \
		"$entries_tmp" >"$tmp" 2>/dev/null; then
		echo "hash-drift: failed to wrap entries with schema metadata" >&2
		rm -f "$tmp" "$entries_tmp"
		exit 2
	fi
	rm -f "$entries_tmp"
	mv "$tmp" "$OUT"
	count=$(jq '.files | length' "$OUT") || {
		echo "hash-drift: failed to count entries in $OUT" >&2
		exit 2
	}
	# CR PR #90 r1: refuse empty manifest — likely 'wrong directory'
	# misuse (neither hooks/ nor _lib/ present). Don't ship a no-op
	# manifest that silently disables the consumer drift gate.
	if [ "$count" -eq 0 ]; then
		echo "hash-drift: manifest empty (no .sh files in hooks/ or _lib/ under $REPO_ROOT) — refusing to ship a no-op manifest" >&2
		rm -f "$OUT"
		exit 2
	fi
	echo "hash-drift: wrote $count entries to $OUT"
	exit 0
fi

# Consumer-verify mode.
CONSUMER_ROOT=$(git rev-parse --show-toplevel 2>/dev/null) || {
	echo "hash-drift: not in a git repo" >&2
	exit 2
}
cd "$CONSUMER_ROOT"

CONSUMER_ROOT_REAL=$(pwd -P)

# The `repo:` a consumer pins this plugin's pre-commit hooks under.
PLUGIN_REPO_URL="https://github.com/repbyrepdev/claude-workflow-core"

# (#2664) This script's own plugin root. Run by pre-commit, it is pre-commit's
# clone of the consumer's pinned `rev:` — immutable release data, carrying the
# manifest of exactly the release the consumer synced.
SELF_ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." 2>/dev/null && pwd) || SELF_ROOT=""

# The version a plugin root's plugin.json records; empty when it has none.
_plugin_version() {
	[ -n "$1" ] && [ -f "$1/.claude-plugin/plugin.json" ] || return 0
	jq -r '.version // empty' "$1/.claude-plugin/plugin.json" 2>/dev/null || true
}

# Discover the baseline if not provided.
pinned=""
if [ -z "$PLUGIN_CACHE" ]; then
	PLUGIN_CACHE_BASE="${HASH_DRIFT_PLUGIN_CACHE_BASE:-$HOME/.claude/plugins/cache/claude-workflow-core/claude-workflow-core}"
	# #2331 pin-aware resolution: verify against the plugin version the
	# consumer actually PINS (.pre-commit-config.yaml `rev:` for the
	# claude-workflow-core repo), NOT whatever happens to be the
	# highest-semver cache. Comparing mirrors against a different version
	# than the one pinned reports false "drift" (version skew). Fall back
	# to the highest-semver cache only when the pinned release is available
	# nowhere — and say so, so the NOTE isn't mistaken for real drift.
	if [ -f .pre-commit-config.yaml ] && command -v yq >/dev/null 2>&1; then
		# Fail closed on a GENUINE yq error (malformed config / yq bug) —
		# mirrors the repo convention (override-parse read below,
		# list-phase1-agents.sh). A VALID config that simply has no
		# claude-workflow-core entry yields empty output with rc 0, which
		# falls through to the highest-semver fallback (the correct,
		# pre-#2331 behavior) — only a real parse failure exits 2.
		_pin_err=$(mktemp) || {
			echo "hash-drift: mktemp failed for pin parse" >&2
			exit 2
		}
		if ! pinned=$(yq -r ".repos[] | select(.repo == \"$PLUGIN_REPO_URL\") | .rev" .pre-commit-config.yaml 2>"$_pin_err"); then
			echo "hash-drift: yq failed parsing .pre-commit-config.yaml for the plugin pin:" >&2
			cat "$_pin_err" >&2
			rm -f "$_pin_err"
			exit 2
		fi
		rm -f "$_pin_err"
		pinned=$(printf '%s\n' "$pinned" | head -1)
		pinned=${pinned#v}
	fi
	# A candidate counts only when it carries a manifest: a half-populated
	# cache dir would otherwise reach the "predates #90" no-op exit below.
	# This release itself comes first — the installed Desktop cache is
	# mutable (auto-update, GC), the release pre-commit cloned is not.
	if [[ $pinned =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
		if [ "$(_plugin_version "$SELF_ROOT")" = "$pinned" ] && [ -f "$SELF_ROOT/.claude/.source-hashes.json" ]; then
			PLUGIN_CACHE=$SELF_ROOT
		elif [ -f "$PLUGIN_CACHE_BASE/$pinned/.claude/.source-hashes.json" ]; then
			PLUGIN_CACHE="$PLUGIN_CACHE_BASE/$pinned"
		fi
	fi
	if [ -z "$PLUGIN_CACHE" ] && [ -d "$PLUGIN_CACHE_BASE" ]; then
		# Highest-semver installed release: a fallback, not the synced one.
		shopt -s nullglob
		cands=("$PLUGIN_CACHE_BASE"/*)
		shopt -u nullglob
		latest=""
		for c in "${cands[@]:-}"; do
			n=${c##*/}
			[[ $n =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || continue
			[ -f "$c/.claude/.source-hashes.json" ] || continue
			if [ -z "$latest" ]; then
				latest=$n
			else
				higher=$(printf '%s\n%s\n' "$latest" "$n" | sort -V | tail -1)
				latest=$higher
			fi
		done
		if [ -n "$latest" ]; then
			PLUGIN_CACHE="$PLUGIN_CACHE_BASE/$latest"
			if [ -n "$pinned" ] && [ "$pinned" != "$latest" ]; then
				echo "hash-drift: NOTE pinned plugin v$pinned has no installed cache; comparing against installed v$latest. Install the pinned version (e.g. bootstrap-machine.sh --tag v$pinned) to verify against exactly what you pin." >&2
			fi
		fi
	fi
fi

[ -n "$PLUGIN_CACHE" ] || {
	echo "hash-drift: no plugin cache found (set --plugin-cache or HASH_DRIFT_PLUGIN_CACHE_BASE)" >&2
	exit 2
}
[ -d "$PLUGIN_CACHE" ] || {
	echo "hash-drift: plugin cache dir not found: $PLUGIN_CACHE" >&2
	exit 2
}

SOURCE_HASHES="$PLUGIN_CACHE/.claude/.source-hashes.json"
[ -f "$SOURCE_HASHES" ] || {
	echo "hash-drift: $SOURCE_HASHES missing — plugin source predates #90 hash-drift (no-op)" >&2
	exit 0
}
jq empty "$SOURCE_HASHES" 2>/dev/null || {
	echo "hash-drift: $SOURCE_HASHES malformed JSON" >&2
	exit 2
}
BASELINE_VER=$(_plugin_version "$PLUGIN_CACHE")

# v0.18.1 (#140) — detect schema. Wrapped form has {schema_version, files: {...}};
# legacy bare-map form has {path: hash, path: hash, ...}. The bare-map form
# never shipped to consumers (pre-v0.18.1 manifest was never produced); supporting
# it here is defense against test fixtures that pre-date the schema-wrap.
SCHEMA_VERSION=$(jq -r '.schema_version // empty' "$SOURCE_HASHES" 2>/dev/null)
if [ -n "$SCHEMA_VERSION" ]; then
	# Wrapped schema. Validate schema_version is one we understand.
	if [ "$SCHEMA_VERSION" != "1" ]; then
		echo "hash-drift: $SOURCE_HASHES schema_version=$SCHEMA_VERSION not supported by this hash-drift.sh (expected 1)" >&2
		exit 2
	fi
	HASHES_QUERY='.files | to_entries[] | "\(.key)\t\(.value)"'
	HASHES_SIZE_QUERY='.files | length'
else
	# Legacy bare-map form (pre-v0.18.1; not in any released cache).
	HASHES_QUERY='to_entries[] | "\(.key)\t\(.value)"'
	HASHES_SIZE_QUERY='keys | length'
fi

# Load override list (optional). v0.34.29 (#2224, ptt-prep): read the STRUCTURED
# `overrides:` schema with yq — the SAME parse (`.overrides[].path`) used by the
# canonical template (templates/local-overrides.yml.tpl), the schema-check gate
# (pre-commit-hooks/local-overrides-schema-check.sh), and refresh-from-source.sh.
# The prior flat `grep|sed` extracted text-before-the-first-colon, which on the
# structured schema yields garbage keys (schema_version, overrides, category,
# reason, added, diff_allowed) and NEVER the override paths — so a legitimately-
# declared override was reported as drift. yq is required for --generate already;
# require it here too, but ONLY when the override file is present (a consumer
# with no overrides file still verifies with jq alone). The override file is
# itself schema-gated, so by the time one exists yq is in the toolchain.
OVERRIDE_PATHS=()
if [ -f .claude/local-overrides.yml ]; then
	command -v yq >/dev/null 2>&1 || {
		echo "hash-drift: yq required to read structured .claude/local-overrides.yml overrides" >&2
		exit 2
	}
	ov_err=$(mktemp) || {
		echo "hash-drift: mktemp failed for override parse" >&2
		exit 2
	}
	if ! _ov_paths=$(yq -r '.overrides // [] | .[].path' .claude/local-overrides.yml 2>"$ov_err"); then
		echo "hash-drift: yq failed parsing .claude/local-overrides.yml:" >&2
		cat "$ov_err" >&2
		rm -f "$ov_err"
		exit 2
	fi
	rm -f "$ov_err"
	while IFS= read -r ov; do
		[ -n "$ov" ] && [ "$ov" != "null" ] && OVERRIDE_PATHS+=("$ov")
	done <<<"$_ov_paths"
fi

_is_overridden() {
	local target=$1
	for ov in "${OVERRIDE_PATHS[@]:-}"; do
		[ "$ov" = "$target" ] && return 0
	done
	return 1
}

# sha256 of a git blob ($1 = object spec, ":path" or "<rev>:path") — what is
# being committed or pushed, rather than the working copy.
_hash_blob() {
	local out
	if command -v sha256sum >/dev/null 2>&1; then
		out=$(git cat-file blob "$1" | sha256sum) || {
			echo "hash-drift: could not hash $1" >&2
			return 2
		}
	else
		out=$(git cat-file blob "$1" | shasum -a 256) || {
			echo "hash-drift: could not hash $1" >&2
			return 2
		}
	fi
	out=${out%% *}
	[[ $out =~ ^[0-9a-f]{64}$ ]] || {
		echo "hash-drift: hash extraction empty for $1" >&2
		return 2
	}
	printf '%s\n' "$out"
}

# The plugin rev one version of .pre-commit-config.yaml pins ($1 = git object
# spec of it); nothing when that version does not exist. Without yq the pin
# cannot be read, so it prints a value unique to the spec and the caller
# treats the pin as moved — the safe reading.
_pin_in() {
	command -v yq >/dev/null 2>&1 || {
		printf 'unreadable:%s' "$1"
		return 0
	}
	git cat-file -e "$1" 2>/dev/null || return 0
	git cat-file blob "$1" 2>/dev/null |
		yq -r ".repos[] | select(.repo == \"$PLUGIN_REPO_URL\") | .rev" - 2>/dev/null | head -1 || true
}

# (#2664) --gate scope: which managed paths can BLOCK. Taken from git's record
# of the change itself — the index at pre-commit (pre-commit has stashed any
# unstaged edits), the pushed range at pre-push (pre-commit exports
# PRE_COMMIT_FROM_REF/PRE_COMMIT_TO_REF to pre-push hooks) — and a touched
# path is checked in the content being committed or pushed (GATE_REV: "" =
# the index), so restoring the working copy cannot hide a staged edit.
GATE_ALL=0
GATE_CHANGED=$'\n'
GATE_REV=""
GATE_WHAT="this commit"
if [ "$GATE" -eq 1 ]; then
	_gate_old=""
	_names=""
	if [ -n "${PRE_COMMIT_FROM_REF:-}" ] && [ -n "${PRE_COMMIT_TO_REF:-}" ]; then
		GATE_REV=$PRE_COMMIT_TO_REF
		GATE_WHAT="this push"
		# FROM...TO: the range pre-commit itself hands to pre-push hooks.
		_gate_old=$(git merge-base "$PRE_COMMIT_FROM_REF" "$PRE_COMMIT_TO_REF" 2>/dev/null) || _gate_old=$PRE_COMMIT_FROM_REF
		_names=$(git diff --name-only --no-renames -z "$_gate_old" "$PRE_COMMIT_TO_REF" | tr '\0' '\n') || GATE_ALL=1
	else
		_gate_old=$(git rev-parse --verify --quiet HEAD 2>/dev/null) || _gate_old=""
		_names=$(git diff --cached --name-only --no-renames -z | tr '\0' '\n') || GATE_ALL=1
	fi
	if [ "$GATE_ALL" -eq 1 ]; then
		echo "hash-drift: NOTE could not list the paths $GATE_WHAT changes — checking every managed path" >&2
	fi
	GATE_CHANGED="$GATE_CHANGED$_names"$'\n'
	# Sync metadata. A changed override list or a moved plugin pin changes
	# what every managed path is compared with, so all of them are checked —
	# that is how a pin bumped without refreshing the mirrors is caught. An
	# edit to .pre-commit-config.yaml that leaves the plugin rev alone is not.
	case "$GATE_CHANGED" in
	*$'\n'.claude/local-overrides.yml$'\n'*) GATE_ALL=1 ;;
	esac
	case "$GATE_CHANGED" in
	*$'\n'.pre-commit-config.yaml$'\n'*)
		_old_pin=""
		[ -z "$_gate_old" ] || _old_pin=$(_pin_in "$_gate_old:.pre-commit-config.yaml")
		[ "$_old_pin" = "$(_pin_in "$GATE_REV:.pre-commit-config.yaml")" ] || GATE_ALL=1
		;;
	esac
fi

_touched() { # $1 = consumer path
	[ "$GATE_ALL" -eq 1 ] && return 0
	case "$GATE_CHANGED" in
	*$'\n'"$1"$'\n'*) return 0 ;;
	esac
	return 1
}

# Producer-relative manifest path $1 → consumer location, in $consumer_path.
# hooks/, _lib/ and skills/ (#2237 coupled wrapper) mirror under the
# consumer's .claude/; .github/ files (and any other repo-root path) map
# VERBATIM to the consumer root. Before #232 this hardcoded `.claude/$1`,
# which mis-resolved .github/* entries to a nonexistent `.claude/.github/*` —
# a silent missing-file that was never gated.
_map_consumer_path() {
	case "$1" in
	hooks/* | _lib/* | skills/*) consumer_path=".claude/$1" ;;
	*) consumer_path="$1" ;;
	esac
}

# (#2664) For the touched managed paths, two git calls up front say which
# exist in what is committed/pushed (GATE_PRESENT) and which differ in the
# working copy from it (GATE_DIRTY). A touched path that is present and not
# dirty is hashed from the working copy, which git reports identical to it
# (under pre-commit, which stashes unstaged edits, that is every staged
# path); only a dirty one is read out of git. Per-path git reads cost two
# processes per file, ~10s when a moved pin makes all ~150 paths touched;
# they remain the fallback if either listing fails (GATE_BULK=0).
GATE_BULK=0
GATE_PRESENT=$'\n'
GATE_DIRTY=$'\n'
if [ "$GATE" -eq 1 ]; then
	_gate_paths=()
	while IFS=$'\t' read -r src_path _src_hash; do
		[ -n "$src_path" ] || continue
		_map_consumer_path "$src_path"
		if ! _is_overridden "$consumer_path" && _touched "$consumer_path"; then
			_gate_paths+=("$consumer_path")
		fi
	done < <(jq -r "$HASHES_QUERY" "$SOURCE_HASHES")
	if [ "${#_gate_paths[@]}" -gt 0 ]; then
		if [ -n "$GATE_REV" ]; then
			_present=$(git --literal-pathspecs ls-tree -r --name-only -z "$GATE_REV" -- "${_gate_paths[@]}" | tr '\0' '\n') &&
				_dirty=$(git --literal-pathspecs diff --name-only --no-renames -z "$GATE_REV" -- "${_gate_paths[@]}" | tr '\0' '\n') &&
				GATE_BULK=1
		else
			_present=$(git --literal-pathspecs ls-files -z -- "${_gate_paths[@]}" | tr '\0' '\n') &&
				_dirty=$(git --literal-pathspecs diff --name-only --no-renames -z -- "${_gate_paths[@]}" | tr '\0' '\n') &&
				GATE_BULK=1
		fi
		if [ "$GATE_BULK" -eq 1 ]; then
			GATE_PRESENT="$GATE_PRESENT$_present"$'\n'
			GATE_DIRTY="$GATE_DIRTY$_dirty"$'\n'
		fi
	fi
fi

# Single-quote $1 for a copy-pasteable command line.
_shq() {
	printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"
}

# (#2664) The exact command that resyncs this checkout's mirrors with the
# baseline release. refresh-from-source.sh copies the files of the checkout it
# runs from, so it is run from the baseline's own root. The consumer is named
# when its registry entry's local_path IS this checkout; any other checkout (a
# linked worktree, say) gets --consumer-path, because --consumer <name> would
# refresh the registered path instead.
_refresh_command() {
	local root="" r reg="" n lp name="" target
	if [ -x "$PLUGIN_CACHE/scripts/refresh-from-source.sh" ]; then
		root=$PLUGIN_CACHE
	elif [ -n "$SELF_ROOT" ] && [ -x "$SELF_ROOT/scripts/refresh-from-source.sh" ] &&
		{ [ -z "$BASELINE_VER" ] || [ "$(_plugin_version "$SELF_ROOT")" = "$BASELINE_VER" ]; }; then
		root=$SELF_ROOT
	fi
	for r in "$root" "$SELF_ROOT"; do
		if [ -n "$r" ] && [ -f "$r/.github/consumers.yml" ]; then
			reg="$r/.github/consumers.yml"
			break
		fi
	done
	if [ -n "$reg" ] && command -v yq >/dev/null 2>&1; then
		while IFS=$'\t' read -r n lp; do
			# shellcheck disable=SC2088 # a literal "~/" from the YAML, expanded by hand
			case "$lp" in
			"~/"*) lp="$HOME/${lp#"~/"}" ;;
			"~") lp=$HOME ;;
			esac
			if [ -n "$n" ] && [ -n "$lp" ] && [ -d "$lp" ] &&
				[ "$(cd "$lp" && pwd -P)" = "$CONSUMER_ROOT_REAL" ]; then
				name=$n
				break
			fi
		done <<<"$(yq -o=json '.consumers // []' "$reg" 2>/dev/null |
			jq -r '.[] | [.name // "", .local_path // ""] | @tsv' 2>/dev/null)"
	fi
	if [ -n "$name" ]; then
		target="--consumer $name"
	else
		target="--consumer-path $(_shq "$CONSUMER_ROOT")"
	fi
	if [ -n "$root" ]; then
		printf 'cd %s && scripts/refresh-from-source.sh %s' "$(_shq "$root")" "$target"
	else
		printf 'scripts/refresh-from-source.sh %s  (from a claude-workflow-core checkout at v%s)' \
			"$target" "${BASELINE_VER:-<the pinned version>}"
	fi
}

# For each entry in source-hashes, compare against the consumer-local copy.
# Path mapping: _map_consumer_path above (#232) — hooks/ and _lib/ mirror
# under .claude/<relpath>; .github/* (and any other repo-root path) map
# verbatim to the consumer root.
# CR PR #90 r1: track processed-rows count + assert against manifest
# size after the loop to catch partial jq-stream failures.
drift_count=0
missing_count=0
clean_count=0
overridden_count=0
processed_count=0
advisory_count=0
DRIFT_REPORT=""
ADVISORY_REPORT=""
while IFS=$'\t' read -r src_path src_hash; do
	if [ -z "$src_path" ] || [ -z "$src_hash" ]; then
		echo "hash-drift: malformed manifest row (empty path or hash)" >&2
		exit 2
	fi
	processed_count=$((processed_count + 1))
	_map_consumer_path "$src_path"
	if _is_overridden "$consumer_path"; then
		overridden_count=$((overridden_count + 1))
		continue
	fi
	# Plain --verify: every drift blocks. --gate: only a path the change
	# touches, read from the content being committed/pushed; drift anywhere
	# else is reported as an advisory.
	blocking=1
	if [ "$GATE" -eq 1 ] && _touched "$consumer_path"; then
		if [ "$GATE_BULK" -eq 1 ]; then
			case "$GATE_PRESENT" in
			*$'\n'"$consumer_path"$'\n'*) ;;
			*)
				# Not in what is committed/pushed (e.g. deleted) — not drift.
				missing_count=$((missing_count + 1))
				continue
				;;
			esac
			case "$GATE_DIRTY" in
			*$'\n'"$consumer_path"$'\n'*) local_hash=$(_hash_blob "$GATE_REV:$consumer_path") ;;
			*) local_hash=$(_hash_file "$consumer_path") ;;
			esac
		elif [ "$(git cat-file -t "$GATE_REV:$consumer_path" 2>/dev/null)" != "blob" ]; then
			missing_count=$((missing_count + 1))
			continue
		else
			local_hash=$(_hash_blob "$GATE_REV:$consumer_path")
		fi
	else
		if [ ! -f "$consumer_path" ]; then
			# Producer has file, consumer doesn't — not necessarily drift
			# (consumer may not need all plugin files). Skip silently.
			missing_count=$((missing_count + 1))
			continue
		fi
		local_hash=$(_hash_file "$consumer_path")
		[ "$GATE" -eq 0 ] || blocking=0
	fi
	if [ "$local_hash" = "$src_hash" ]; then
		clean_count=$((clean_count + 1))
	elif [ "$blocking" -eq 1 ]; then
		drift_count=$((drift_count + 1))
		DRIFT_REPORT+=$'  - '$consumer_path$'\n    plugin sha: '${src_hash:0:12}$'...\n    local sha:  '${local_hash:0:12}$'...\n'
	else
		advisory_count=$((advisory_count + 1))
		# The list can be long after a missed refresh; name the first ten.
		if [ "$advisory_count" -le 10 ]; then
			ADVISORY_REPORT+=$'  - '$consumer_path$'\n'
		fi
	fi
done < <(jq -r "$HASHES_QUERY" "$SOURCE_HASHES")

# CR PR #90 r1 HIGH: verify the loop processed every manifest entry.
# Process substitution doesn't propagate rc, so a mid-stream jq panic
# would silently truncate the comparison and we'd report ✓ clean on
# partial coverage. Cross-check row count against manifest size.
manifest_size=$(jq "$HASHES_SIZE_QUERY" "$SOURCE_HASHES" 2>/dev/null) || manifest_size=""
if [ -z "$manifest_size" ] || [ "$processed_count" -ne "$manifest_size" ]; then
	echo "hash-drift: ⚠ partial verification — processed $processed_count of $manifest_size manifest entries — refusing to report status" >&2
	exit 2
fi

# "synced" only when the baseline IS the pinned release, not a fallback.
_baseline="plugin source-of-truth"
if [ -n "$BASELINE_VER" ] && [ "$BASELINE_VER" = "$pinned" ]; then
	_baseline="the synced plugin v$BASELINE_VER"
elif [ -n "$BASELINE_VER" ]; then
	_baseline="plugin v$BASELINE_VER"
fi

if [ $drift_count -gt 0 ]; then
	_where=""
	[ "$GATE" -eq 0 ] || _where=" in paths $GATE_WHAT touches"
	cat >&2 <<EOF
hash-drift: ⚠ $drift_count file(s) drifted from plugin source-of-truth$_where
$DRIFT_REPORT
  Clean: $clean_count, missing: $missing_count, overridden: $overridden_count
  Plugin source: $PLUGIN_CACHE${BASELINE_VER:+ (v$BASELINE_VER)}
  Remediation: refresh the file from plugin source, OR add to
  .claude/local-overrides.yml if the local copy is intentional.
  Refresh: $(_refresh_command)
EOF
	exit 1
fi
if [ "$advisory_count" -gt 0 ]; then
	{
		echo "hash-drift: NOTE $advisory_count plugin-managed file(s) differ from $_baseline, but $GATE_WHAT does not touch them — not blocking:"
		printf '%s' "$ADVISORY_REPORT"
		[ "$advisory_count" -le 10 ] || echo "  ... and $((advisory_count - 10)) more"
		echo "  Resync: $(_refresh_command)"
	} >&2
	echo "hash-drift: ✓ $GATE_WHAT touches no drifted plugin-managed file ($clean_count files match; $overridden_count overridden; $missing_count not-installed; $advisory_count untouched drift)"
	exit 0
fi
echo "hash-drift: ✓ clean ($clean_count files match; $overridden_count overridden; $missing_count not-installed)"
exit 0
