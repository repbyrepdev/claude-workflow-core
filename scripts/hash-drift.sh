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
# the one the checked snapshot's .pre-commit-config.yaml pins (the pushed
# commit's for a push check, the staged one for a commit check, the working
# tree's otherwise). Run by pre-commit, this script IS that release
# (pre-commit's clone of the pinned `rev:` — matched by version, or exactly by
# commit for a frozen SHA pin), so its own manifest is used; otherwise the
# installed cache of the pinned version. Only when neither exists does it fall
# back to the newest installed cache, with a NOTE. That fallback used to be
# the common case — the Desktop plugin cache auto-updates and prunes the old
# version — and it reported every mirror as drifted against a release the
# consumer never synced.
#
# --gate (with --verify; what pre-commit-hooks/hash-drift-verify.sh runs):
#   blocks (exit 1) only on drift in a plugin-managed path the change touches
#   — a staged path at pre-commit, a path in PRE_COMMIT_FROM_REF...
#   PRE_COMMIT_TO_REF at pre-push — checking the staged (or pushed) content.
#   During a commit (git exports GIT_INDEX_FILE) the staged paths are always
#   checked: inherited PRE_COMMIT_*_REF values only add their range. Content
#   and overrides both come from the snapshot checked — a blob, never the
#   working copy, and an override only if that snapshot declares it. A
#   change to the plugin `rev:` or to .claude/local-overrides.yml
#   re-baselines every managed path, so then all of them are checked. Drift
#   in untouched paths is printed as an advisory with the refresh command and
#   exits 0: an unrelated commit is never blocked by mirrors it did not touch.
#   A change git cannot list or read exits 2.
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
#   scripts/hash-drift.sh --unchanged-copies < paths
#       (#2706) Of the consumer paths on stdin, prints each one whose working
#       copy is byte-identical to the release the consumer PINS, as
#       "<consumer path><TAB><plugin path><TAB><version>": the lint gate skips
#       those, since the plugin's own lint judged them. Exits 2, printing
#       nothing, when that release's manifest cannot be found or read: no
#       newest-release fallback, a copy is only ever matched against its pin.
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
	--unchanged-copies)
		MODE="unchanged"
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

# Portable SHA256 of file $1 (`-` = stdin): prefer sha256sum (Linux/
# coreutils); fall back to shasum (macOS). CR PR #90 r1 HIGH: capture rc so
# I/O failures don't silently produce empty hashes (would emit phantom drift
# on the consumer side), and refuse anything but 64-char lowercase hex — a
# broken hasher must not ship a bad manifest or read as drift.
_hash_file() {
	local f=$1 out hex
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
	hex=$(printf '%s\n' "$out" | awk '{print $1}')
	[[ $hex =~ ^[0-9a-f]{64}$ ]] || {
		echo "hash-drift: invalid hash for $f: '$hex' (expected 64-char lowercase sha256 hex)" >&2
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
		# The ship-pr-cycle skill (#2237, #2717): its command shares
		# _lib/branch-review.sh with the push gate, so it has to be the one of
		# the same release, and its text describes that command. No other skill
		# is mirrored: a consumer runs those from the plugin cache.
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
		if [ -f skills/ship-pr-cycle/SKILL.md ]; then
			_emit_hashed_entry skills/ship-pr-cycle/SKILL.md
		elif [ -f .claude-plugin/plugin.json ]; then
			echo "hash-drift: skills/ship-pr-cycle/SKILL.md missing in plugin — refusing a coverage hole (#2717)" >&2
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

# (#2664) This script's own plugin root. Run by pre-commit, it is pre-commit's
# clone of the consumer's pinned `rev:` — immutable release data, carrying the
# manifest of exactly the release the consumer synced.
SELF_ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." 2>/dev/null && pwd) || SELF_ROOT=""

# (#2664) The plugin pin is read by _lib/resolve-plugin-pin.sh's
# plugin_pin_locate — the reader refresh-from-source.sh rewrites the pin
# with and the staleness hooks check it with — never by a parser of this
# script's own, so a pin one of them understands is never invisible here.
PIN_LIB="$SELF_ROOT/_lib/resolve-plugin-pin.sh"
if [ -z "$SELF_ROOT" ] || [ ! -r "$PIN_LIB" ]; then
	echo "hash-drift: $PIN_LIB missing — this plugin install is incomplete (reinstall it)" >&2
	exit 2
fi
# shellcheck source=../_lib/resolve-plugin-pin.sh
. "$PIN_LIB"

# The version plugin root $1's plugin.json records: empty when it has no
# plugin.json or no version there; rc 2 (diagnostic printed) when that file
# does not parse — a broken release is not one of unknown version.
_plugin_version() {
	[ -n "$1" ] && [ -f "$1/.claude-plugin/plugin.json" ] || return 0
	jq -r '.version // empty' "$1/.claude-plugin/plugin.json" 2>/dev/null || {
		echo "hash-drift: $1/.claude-plugin/plugin.json does not parse" >&2
		return 2
	}
}
SELF_VER=$(_plugin_version "$SELF_ROOT") || exit 2

# The commit plugin clone $1 has checked out; nothing when $1 is not the top
# of a git work tree. git's repository-local variables (GIT_DIR,
# GIT_INDEX_FILE, ...) are cleared first: in a hook they name the consumer's
# repository, and git would answer for it instead of the clone.
_clone_head() {
	(
		# shellcheck disable=SC2046 # one variable name per word
		unset $(git rev-parse --local-env-vars 2>/dev/null)
		top=$(git -C "$1" rev-parse --show-toplevel 2>/dev/null) || exit 0
		[ "$(cd "$top" && pwd -P)" = "$(cd "$1" && pwd -P)" ] || exit 0
		git -C "$1" rev-parse --verify --quiet HEAD 2>/dev/null
	) || true
}

# sha256 of a git blob ($1 = object spec, ":path" or "<rev>:path") — what is
# being committed or pushed, rather than the working copy. pipefail makes a
# failed read fail the pipeline, whatever the hasher made of the empty input.
_hash_blob() {
	git cat-file blob "$1" | _hash_file - || {
		echo "hash-drift: could not hash $1" >&2
		return 2
	}
}

# 0 when snapshot $1 ("" = the index, else a commit) has path $2; 1 when git
# looked and found no such entry; 2 (diagnostic printed) when git could not
# look. Presence comes from the index or tree listing: a lookup that FAILS
# (a damaged index, a missing object) is no proof the file is absent.
_snapshot_has() {
	local out
	if [ -z "$1" ]; then
		out=$(git --literal-pathspecs ls-files -- "$2") || {
			echo "hash-drift: git could not read the index for $2" >&2
			return 2
		}
	else
		out=$(git --literal-pathspecs ls-tree --name-only "$1" -- "$2") || {
			echo "hash-drift: git could not list $2 in $1" >&2
			return 2
		}
	fi
	[ -n "$out" ]
}

# The plugin rev the .pre-commit-config.yaml of snapshot $1 ("" = the index,
# else a commit) pins: nothing when the snapshot has no such file or it pins
# no plugin. When it names the plugin but its rev: cannot be located, a value
# unique to the snapshot, so the caller treats the pin as moved — the safe
# reading. rc 2 (diagnostic printed) when git cannot list or read the file:
# that is not "no pin", which would pick some other release as the baseline.
_pin_in() {
	local has=0 text loc rc=0
	_snapshot_has "$1" .pre-commit-config.yaml || has=$?
	[ "$has" -ne 1 ] || return 0
	[ "$has" -eq 0 ] || return 2
	text=$(git cat-file blob "$1:.pre-commit-config.yaml") || {
		echo "hash-drift: git could not read .pre-commit-config.yaml in ${1:-the index}" >&2
		return 2
	}
	loc=$(printf '%s\n' "$text" | plugin_pin_locate -) || rc=$?
	case "$rc" in
	0) printf '%s' "${loc#*$'\t'}" ;;
	1) ;;
	3) printf 'unreadable:%s' "${1:-index}" ;;
	*) return 2 ;;
	esac
}

_in() { # $1 = newline-framed list, $2 = path
	case "$1" in
	*$'\n'"$2"$'\n'*) return 0 ;;
	esac
	return 1
}

# 0 when a change whose paths are list $1 re-checks every managed path: it
# edits the override list, or moves the plugin pin from what $2's
# .pre-commit-config.yaml says ($2 = "" for none) to what $3's says ($3 = ""
# for the index). Either changes what every mirror is compared with — that
# is how a pin bumped without refreshing the mirrors is caught. An edit to
# the config that leaves the plugin rev alone does not. 1 when it does not
# re-check them; 2 when a pin could not be read (_pin_in said why).
_rebaselines() {
	_in "$1" .claude/local-overrides.yml && return 0
	_in "$1" .pre-commit-config.yaml || return 1
	local old="" new
	if [ -n "$2" ]; then
		old=$(_pin_in "$2") || return 2
	fi
	new=$(_pin_in "$3") || return 2
	[ "$old" != "$new" ]
}

# Apply _rebaselines "$@": prints 1 when every managed path is re-checked, 0
# when not; rc 2 when it could not tell.
_rebaseline_all() {
	local rc=0
	_rebaselines "$@" || rc=$?
	case "$rc" in
	0) printf 1 ;;
	1) printf 0 ;;
	*) return 2 ;;
	esac
}

# The commit pre-commit names in variable $1 (value $2), as a full object
# name. `--end-of-options`: a value is never read as an option; rc 2 when it
# names no commit.
_gate_commit() {
	git rev-parse --verify --quiet --end-of-options "$2^{commit}" 2>/dev/null || {
		echo "hash-drift: $1='$2' does not name a commit here — refusing to guess what is being pushed" >&2
		return 2
	}
}

# (#2664) --gate scope: which managed paths can BLOCK, and in what content.
# Both sources are git's own record of a change:
#   the index  what `git commit` records (pre-commit has stashed unstaged
#              edits). Checked at commit time — whenever git exported
#              GIT_INDEX_FILE, which it does for every commit hook and a
#              commit cannot clear — and on a manual run with no push range.
#   the push   PRE_COMMIT_FROM_REF...PRE_COMMIT_TO_REF, which pre-commit
#              exports to pre-push hooks, checked in the pushed commit.
# pre-commit sets those two only at pre-push and never clears inherited
# values, so during a commit they only ADD a range to what is checked: they
# cannot take a staged path out of the gate (that was an unaudited bypass).
# A touched path is checked in that content, not the working copy, so
# restoring the working copy cannot hide a staged edit. A change git cannot
# list exits 2: "check everything" instead could pass (every path overridden).
GATE_IDX=0
GATE_PUSH=0
GATE_WHAT="this commit"
IDX_ALL=0
IDX_CHANGED=$'\n'
PUSH_ALL=0
PUSH_CHANGED=$'\n'
PUSH_REV=""
if [ "$GATE" -eq 1 ]; then
	if [ -n "${PRE_COMMIT_FROM_REF:-}" ] && [ -n "${PRE_COMMIT_TO_REF:-}" ]; then
		GATE_PUSH=1
		GATE_WHAT="this push"
		_from=$(_gate_commit PRE_COMMIT_FROM_REF "$PRE_COMMIT_FROM_REF") || exit 2
		PUSH_REV=$(_gate_commit PRE_COMMIT_TO_REF "$PRE_COMMIT_TO_REF") || exit 2
		# FROM...TO: the range pre-commit itself hands to pre-push hooks.
		# merge-base exits 1 for histories with no common ancestor — then
		# the range is diffed from FROM itself. Any other failure is git
		# unable to walk the history, which is no basis for a range.
		_mb_rc=0
		_push_old=$(git merge-base "$_from" "$PUSH_REV" 2>/dev/null) || _mb_rc=$?
		case "$_mb_rc" in
		0) ;;
		1) _push_old=$_from ;;
		*)
			echo "hash-drift: git merge-base could not walk the pushed range's history (rc $_mb_rc) — refusing to guess its base" >&2
			exit 2
			;;
		esac
		if ! _names=$(git diff --name-only --no-renames -z "$_push_old" "$PUSH_REV" | tr '\0' '\n'); then
			echo "hash-drift: git could not list the paths this push changes — refusing to guess its scope" >&2
			exit 2
		fi
		PUSH_CHANGED="$PUSH_CHANGED$_names"$'\n'
		PUSH_ALL=$(_rebaseline_all "$PUSH_CHANGED" "$_push_old" "$PUSH_REV") || exit 2
	fi
	if [ "$GATE_PUSH" -eq 0 ] || [ -n "${GIT_INDEX_FILE:-}" ]; then
		if [ "$GATE_PUSH" -eq 1 ]; then
			echo "hash-drift: NOTE PRE_COMMIT_FROM_REF/PRE_COMMIT_TO_REF are set during a commit (pre-commit sets them only at pre-push) — checking the staged paths as well as that range" >&2
		fi
		GATE_IDX=1
		GATE_WHAT="this commit"
		_idx_old=$(git rev-parse --verify --quiet HEAD 2>/dev/null) || _idx_old=""
		if ! _names=$(git diff --cached --name-only --no-renames -z | tr '\0' '\n'); then
			echo "hash-drift: git could not list the paths this commit changes — refusing to guess its scope" >&2
			exit 2
		fi
		IDX_CHANGED="$IDX_CHANGED$_names"$'\n'
		IDX_ALL=$(_rebaseline_all "$IDX_CHANGED" "$_idx_old" "") || exit 2
	fi
fi

# The plugin rev snapshot $1 ("" = the index, else a commit) pins, without a
# leading `v`; "?" when it names the plugin but its rev: cannot be read; rc 2
# when git could not read the snapshot (_pin_in said why).
_baseline_pin() {
	local p
	p=$(_pin_in "$1") || return 2
	case "$p" in
	unreadable:*) p="?" ;;
	esac
	printf '%s' "${p#v}"
}

# Discover the baseline if not provided: the release the CHECKED snapshot
# pins (#2664) — the pushed commit's .pre-commit-config.yaml for a push check,
# the staged one for a commit check, the working tree's for plain --verify. A
# pushed branch can pin a release other than the checkout running this.
pinned=""
BASELINE_SYNCED=0
if [ -z "$PLUGIN_CACHE" ]; then
	PLUGIN_CACHE_BASE="${HASH_DRIFT_PLUGIN_CACHE_BASE:-$HOME/.claude/plugins/cache/claude-workflow-core/claude-workflow-core}"
	_pin_where=".pre-commit-config.yaml"
	if [ "$GATE_PUSH" -eq 1 ]; then
		pinned=$(_baseline_pin "$PUSH_REV") || exit 2
		_pin_where="the pushed commit's .pre-commit-config.yaml"
		# Both checks run (refs inherited by a commit): one baseline judges
		# both only when both snapshots pin the same release.
		if [ "$GATE_IDX" -eq 1 ]; then
			_idx_pin=$(_baseline_pin "") || exit 2
			if [ "$_idx_pin" != "$pinned" ]; then
				echo "hash-drift: PRE_COMMIT_FROM_REF/PRE_COMMIT_TO_REF name a range whose commit pins the plugin at '${pinned:-nothing}', but this commit stages a different pin — one baseline cannot judge both. They were inherited (pre-commit sets them only at pre-push): unset them and commit again." >&2
				exit 2
			fi
		fi
	elif [ "$GATE_IDX" -eq 1 ]; then
		pinned=$(_baseline_pin "") || exit 2
		_pin_where="the staged .pre-commit-config.yaml"
	elif [ -f .pre-commit-config.yaml ]; then
		_pin_rc=0
		_pin_loc=$(plugin_pin_locate .pre-commit-config.yaml) || _pin_rc=$?
		case "$_pin_rc" in
		0)
			pinned=${_pin_loc#*$'\t'}
			pinned=${pinned#v}
			;;
		1) ;; # the config does not pin the plugin
		3) pinned="?" ;;
		*) exit 2 ;; # unreadable; plugin_pin_locate said why
		esac
	fi
	# (#2664) --gate judges a change only against the release it pins: an
	# unreadable pin, or one installed nowhere, exits 2 naming it (below)
	# rather than letting another release block or pass the change. Plain
	# --verify is advisory and falls back to the newest installed release.
	if [ "$pinned" = "?" ]; then
		if [ "$GATE" -eq 1 ]; then
			echo "hash-drift: $_pin_where names the plugin but its rev: could not be read — refusing to judge this change against any other release (give that entry block-style repo:/rev: lines)" >&2
			exit 2
		fi
		echo "hash-drift: NOTE $_pin_where names the plugin but its rev: could not be read (give that entry block-style repo:/rev: lines) — comparing against the newest installed release" >&2
		pinned=""
	fi
	# #2331 pin-aware resolution: verify against the plugin version the
	# consumer actually PINS, NOT whatever happens to be the highest-semver
	# cache — comparing mirrors against another version reports false "drift"
	# (version skew). A candidate counts only when it carries a manifest: a
	# half-populated cache dir would otherwise reach the "predates #90" no-op
	# exit below. This release itself comes first — the installed Desktop
	# cache is mutable (auto-update, GC), the release pre-commit cloned is not.
	if [[ $pinned =~ ^([0-9a-f]{40}|[0-9a-f]{64})$ ]]; then
		# A frozen pin (`pre-commit autoupdate --freeze`) names a commit, not
		# a version: only the clone pre-commit made of that very commit is it.
		if [ -f "$SELF_ROOT/.claude/.source-hashes.json" ] && [ "$(_clone_head "$SELF_ROOT")" = "$pinned" ]; then
			PLUGIN_CACHE=$SELF_ROOT
			BASELINE_SYNCED=1
		fi
	elif [[ $pinned =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
		if [ "$SELF_VER" = "$pinned" ] && [ -f "$SELF_ROOT/.claude/.source-hashes.json" ]; then
			PLUGIN_CACHE=$SELF_ROOT
			BASELINE_SYNCED=1
		elif [ -f "$PLUGIN_CACHE_BASE/$pinned/.claude/.source-hashes.json" ]; then
			PLUGIN_CACHE="$PLUGIN_CACHE_BASE/$pinned"
			BASELINE_SYNCED=1
		fi
	fi
	if [ -z "$PLUGIN_CACHE" ] && [ -n "$pinned" ] && [ "$GATE" -eq 1 ]; then
		if [[ $pinned =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
			echo "hash-drift: $_pin_where pins the plugin at v$pinned, and no installed release is v$pinned (nor is this script) — refusing to judge this change against another release. Install it (e.g. bootstrap-machine.sh --tag v$pinned) and retry." >&2
		else
			echo "hash-drift: $_pin_where pins the plugin at '$pinned', and this script is not running from that commit's clone — refusing to judge this change against another release." >&2
		fi
		exit 2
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
			if [[ $pinned =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] && [ "$pinned" != "$latest" ]; then
				echo "hash-drift: NOTE pinned plugin v$pinned has no installed cache; comparing against installed v$latest. Install the pinned version (e.g. bootstrap-machine.sh --tag v$pinned) to verify against exactly what you pin." >&2
			elif [ -n "$pinned" ] && [ "$pinned" != "$latest" ]; then
				echo "hash-drift: NOTE the plugin is pinned to $pinned, and this script is not running from that commit's clone; comparing against installed v$latest." >&2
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
BASELINE_VER=$(_plugin_version "$PLUGIN_CACHE") || exit 2

# v0.18.1 (#140) — detect schema. Wrapped form has {schema_version, files: {...}};
# legacy bare-map form has {path: hash, path: hash, ...}. The bare-map form
# never shipped to consumers (pre-v0.18.1 manifest was never produced); supporting
# it here is defense against test fixtures that pre-date the schema-wrap.
#
# (#2664) The row and size queries below agree only on an object: on
# `files: null` the row query fails unseen (it feeds a process substitution)
# while the size query says 0, so a manifest listing nothing passed as clean.
# Anything but an object is refused first.
jq -e 'type == "object"' "$SOURCE_HASHES" >/dev/null 2>&1 || {
	echo "hash-drift: $SOURCE_HASHES is not a JSON object — refusing to read it as a manifest" >&2
	exit 2
}
SCHEMA_VERSION=$(jq -r '.schema_version // empty' "$SOURCE_HASHES" 2>/dev/null)
if [ -n "$SCHEMA_VERSION" ]; then
	# Wrapped schema. Validate schema_version is one we understand.
	if [ "$SCHEMA_VERSION" != "1" ]; then
		echo "hash-drift: $SOURCE_HASHES schema_version=$SCHEMA_VERSION not supported by this hash-drift.sh (expected 1)" >&2
		exit 2
	fi
	jq -e '.files | type == "object"' "$SOURCE_HASHES" >/dev/null 2>&1 || {
		echo "hash-drift: $SOURCE_HASHES has no .files object — refusing to report a manifest that lists nothing as clean" >&2
		exit 2
	}
	HASHES_QUERY='.files | to_entries[] | "\(.key)\t\(.value)"'
	HASHES_SIZE_QUERY='.files | length'
else
	# Legacy bare-map form (pre-v0.18.1; not in any released cache).
	HASHES_QUERY='to_entries[] | "\(.key)\t\(.value)"'
	HASHES_SIZE_QUERY='keys | length'
fi

# Override lists. v0.34.29 (#2224, ptt-prep): read the STRUCTURED `overrides:`
# schema with yq — the SAME parse (`.overrides[].path`) used by the canonical
# template (templates/local-overrides.yml.tpl), the schema-check gate
# (pre-commit-hooks/local-overrides-schema-check.sh), and refresh-from-source.sh.
# The prior flat `grep|sed` extracted text-before-the-first-colon, which on the
# structured schema yields garbage keys (schema_version, overrides, category,
# reason, added, diff_allowed) and NEVER the override paths — so a legitimately-
# declared override was reported as drift. yq is required for --generate already;
# require it here too, but ONLY when an override file is present (a consumer
# with no overrides file still verifies with jq alone). The override file is
# itself schema-gated, so by the time one exists yq is in the toolchain.
#
# (#2664) An override exempts only the content it was declared with, so each
# check reads the list from the snapshot it hashes: the working tree for plain
# --verify and the advisory, the index for the commit check, the pushed commit
# for the push check. An override that exists only in the checkout (unstaged,
# or never committed) cannot exempt staged or pushed content.
_overrides_in() { # $1 = wt, "" (the index) or a commit → one path per line
	local text paths err where=".claude/local-overrides.yml" has=0
	if [ "$1" = wt ]; then
		[ -f .claude/local-overrides.yml ] || return 0
		text=$(cat .claude/local-overrides.yml) || return 2
	else
		# Absent only when git's listing says so; a lookup or read that fails
		# would otherwise drop every override the snapshot declares.
		where="$1:.claude/local-overrides.yml"
		_snapshot_has "$1" .claude/local-overrides.yml || has=$?
		[ "$has" -ne 1 ] || return 0
		[ "$has" -eq 0 ] || return 2
		text=$(git cat-file blob "$where") || {
			echo "hash-drift: git could not read .claude/local-overrides.yml in ${1:-the index}" >&2
			return 2
		}
	fi
	command -v yq >/dev/null 2>&1 || {
		echo "hash-drift: yq required to read structured .claude/local-overrides.yml overrides" >&2
		return 2
	}
	err=$(mktemp) || {
		echo "hash-drift: mktemp failed for override parse" >&2
		return 2
	}
	if ! paths=$(printf '%s\n' "$text" | yq -r '.overrides // [] | .[].path' - 2>"$err"); then
		echo "hash-drift: yq failed parsing $where:" >&2
		cat "$err" >&2
		rm -f "$err"
		return 2
	fi
	rm -f "$err"
	# A path-less entry reads as the literal "null"; it overrides nothing.
	printf '%s\n' "$paths" | grep -vx 'null' || true
}
# Newline-framed for _in; framed after the capture, which strips the last
# newline.
OV_WT=$(_overrides_in wt) || exit 2
OV_WT=$'\n'"$OV_WT"$'\n'
OV_IDX=$'\n'
OV_PUSH=$'\n'
if [ "$GATE_IDX" -eq 1 ]; then
	OV_IDX=$(_overrides_in "") || exit 2
	OV_IDX=$'\n'"$OV_IDX"$'\n'
fi
if [ "$GATE_PUSH" -eq 1 ]; then
	OV_PUSH=$(_overrides_in "$PUSH_REV") || exit 2
	OV_PUSH=$'\n'"$OV_PUSH"$'\n'
fi

# 0 when source $1 (idx | push) checks consumer path $2.
_gate_touches() {
	case "$1" in
	idx) [ "$GATE_IDX" -eq 1 ] && { [ "$IDX_ALL" -eq 1 ] || _in "$IDX_CHANGED" "$2"; } ;;
	*) [ "$GATE_PUSH" -eq 1 ] && { [ "$PUSH_ALL" -eq 1 ] || _in "$PUSH_CHANGED" "$2"; } ;;
	esac
}

# 0 when source $1's (idx | push) own override list exempts consumer path $2.
_gate_overridden() {
	case "$1" in
	idx) _in "$OV_IDX" "$2" ;;
	*) _in "$OV_PUSH" "$2" ;;
	esac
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

# (#2706) --unchanged-copies: see the usage above. Only the release the
# consumer pins counts (BASELINE_SYNCED); the rows are checked against the
# manifest size as the verify loop below checks them.
if [ "$MODE" = unchanged ]; then
	[ "$BASELINE_SYNCED" -eq 1 ] || {
		echo "hash-drift: --unchanged-copies needs the manifest of the release this repo pins, and none was found" >&2
		exit 2
	}
	_wanted=$'\n'$(cat)$'\n'
	_rows=0
	_out=""
	while IFS=$'\t' read -r src_path src_hash; do
		if [ -z "$src_path" ] || [ -z "$src_hash" ]; then
			echo "hash-drift: malformed manifest row (empty path or hash)" >&2
			exit 2
		fi
		_rows=$((_rows + 1))
		_map_consumer_path "$src_path"
		_in "$_wanted" "$consumer_path" || continue
		[ -f "$consumer_path" ] || continue
		local_hash=$(_hash_file "$consumer_path") || exit 2
		[ "$local_hash" = "$src_hash" ] || continue
		_out+="$consumer_path"$'\t'"$src_path"$'\t'"$BASELINE_VER"$'\n'
	done < <(jq -r "$HASHES_QUERY" "$SOURCE_HASHES")
	_size=$(jq "$HASHES_SIZE_QUERY" "$SOURCE_HASHES" 2>/dev/null) || _size=""
	if [ -z "$_size" ] || [ "$_rows" -ne "$_size" ]; then
		echo "hash-drift: read $_rows of ${_size:-?} manifest entries — refusing to name any copy unchanged" >&2
		exit 2
	fi
	printf '%s' "$_out"
	exit 0
fi

# (#2664) For the managed paths each source checks, one git call says which
# exist in that content (*_PRESENT): an absent one is a deletion, not drift.
# A present one is hashed from that content's own blob — never the working
# copy, whose bytes can differ from the staged ones (eol conversion, a save
# mid-run) even where git calls the two the same. A listing git cannot
# produce exits 2: reading each path from the same index or commit fails the
# same way, and an unread path must never count as "not installed".
IDX_PRESENT=$'\n'
PUSH_PRESENT=$'\n'
if [ "$GATE" -eq 1 ]; then
	_idx_paths=()
	_push_paths=()
	while IFS=$'\t' read -r src_path _src_hash; do
		[ -n "$src_path" ] || continue
		_map_consumer_path "$src_path"
		if _gate_touches idx "$consumer_path" && ! _gate_overridden idx "$consumer_path"; then
			_idx_paths+=("$consumer_path")
		fi
		if _gate_touches push "$consumer_path" && ! _gate_overridden push "$consumer_path"; then
			_push_paths+=("$consumer_path")
		fi
	done < <(jq -r "$HASHES_QUERY" "$SOURCE_HASHES")
	if [ "${#_idx_paths[@]}" -gt 0 ]; then
		if ! _present=$(git --literal-pathspecs ls-files -z -- "${_idx_paths[@]}" | tr '\0' '\n'); then
			echo "hash-drift: git could not read the index for the plugin-managed paths this commit touches — refusing to pass them unchecked" >&2
			exit 2
		fi
		IDX_PRESENT="$IDX_PRESENT$_present"$'\n'
	fi
	if [ "${#_push_paths[@]}" -gt 0 ]; then
		if ! _present=$(git --literal-pathspecs ls-tree -r --name-only -z "$PUSH_REV" -- "${_push_paths[@]}" | tr '\0' '\n'); then
			echo "hash-drift: git could not read $PUSH_REV for the plugin-managed paths this push touches — refusing to pass them unchecked" >&2
			exit 2
		fi
		PUSH_PRESENT="$PUSH_PRESENT$_present"$'\n'
	fi
fi

# Consumer path $1 as source $2 (idx | push) holds it, hashed from that
# content's blob into $gate_hash; rc 1 when that content does not have the
# path (a deletion). An unreadable blob exits 2.
_gate_hash() {
	local present spec
	if [ "$2" = idx ]; then
		present=$IDX_PRESENT spec=":$1"
	else
		present=$PUSH_PRESENT spec="$PUSH_REV:$1"
	fi
	_in "$present" "$1" || return 1
	gate_hash=$(_hash_blob "$spec") || exit 2
}

# Single-quote $1 for a copy-pasteable command line.
_shq() {
	printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"
}

# (#2664) The exact command that resyncs this checkout's mirrors with the
# baseline release. refresh-from-source.sh copies the files of the checkout
# it runs from, so it runs from the release that supplied the manifest: the
# baseline dir itself when it carries the script, else this script's own
# checkout only when both versions are known and equal. Otherwise the command
# names that release, or the manifest, for the operator to find. It points at
# this checkout by path: --consumer <name> only resolves a registered
# local_path, which is this checkout or a different one (a linked worktree).
_refresh_command() {
	local root=""
	if [ -x "$PLUGIN_CACHE/scripts/refresh-from-source.sh" ]; then
		root=$PLUGIN_CACHE
	elif [ -n "$BASELINE_VER" ] && [ "$SELF_VER" = "$BASELINE_VER" ] &&
		[ -x "$SELF_ROOT/scripts/refresh-from-source.sh" ]; then
		root=$SELF_ROOT
	fi
	if [ -n "$root" ]; then
		printf 'cd %s && scripts/refresh-from-source.sh --consumer-path %s' "$(_shq "$root")" "$(_shq "$CONSUMER_ROOT")"
	elif [ -n "$BASELINE_VER" ]; then
		printf 'scripts/refresh-from-source.sh --consumer-path %s  (from a claude-workflow-core checkout at v%s)' \
			"$(_shq "$CONSUMER_ROOT")" "$BASELINE_VER"
	else
		printf 'scripts/refresh-from-source.sh --consumer-path %s  (from the claude-workflow-core checkout that supplied %s)' \
			"$(_shq "$CONSUMER_ROOT")" "$SOURCE_HASHES"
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
	# --gate: each source that touches the path checks it in its own content,
	# under its own override list, and drift in any of them blocks. Anything
	# else is the working tree: blocking under plain --verify, advisory under
	# --gate.
	local_hash=""
	_gated=0
	_checked=0
	if [ "$GATE" -eq 1 ]; then
		for _src in idx push; do
			_gate_touches "$_src" "$consumer_path" || continue
			_gated=1
			if _gate_overridden "$_src" "$consumer_path"; then continue; fi
			_checked=1
			_gate_hash "$consumer_path" "$_src" || continue
			if [ -z "$local_hash" ] || [ "$gate_hash" != "$src_hash" ]; then
				local_hash=$gate_hash
			fi
		done
	fi
	if [ "$_gated" -eq 1 ]; then
		blocking=1
		if [ "$_checked" -eq 0 ]; then
			overridden_count=$((overridden_count + 1))
			continue
		fi
		if [ -z "$local_hash" ]; then
			# Not in what is committed/pushed (e.g. deleted) — not drift.
			missing_count=$((missing_count + 1))
			continue
		fi
	else
		if _in "$OV_WT" "$consumer_path"; then
			overridden_count=$((overridden_count + 1))
			continue
		fi
		if [ ! -f "$consumer_path" ]; then
			# Producer has file, consumer doesn't — not necessarily drift
			# (consumer may not need all plugin files). Skip silently.
			missing_count=$((missing_count + 1))
			continue
		fi
		local_hash=$(_hash_file "$consumer_path")
		blocking=$((1 - GATE))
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
if [ -n "$BASELINE_VER" ] && [ "$BASELINE_SYNCED" -eq 1 ]; then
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
