#!/bin/bash
set -u
# v4.30.B #802: semantic content hash, the one that scripts/test.sh logs for
# each file it tested. Whoever reads that log compares with this hash too:
# bats-gate, pre-push-pipeline-gate, and dogfood-gate for its own log.
#
# Normalize shell scripts via `shfmt -mn` (minify mode — strips comments
# + collapses whitespace, preserves AST) before hashing. Comment-only +
# whitespace-only edits produce identical normalized output → identical
# hash → recent-pass log entry still matches → re-run skipped. Behavior-
# changing edits produce different normalized output → different hash →
# re-run required (safe).
#
# A hook's header lines (_lib/event-frontmatter.sh) are comments to shfmt, and
# still code: they say when the hook runs, for how long, and whether its failure
# refuses the call. So they count (#2720).
#
# Fallbacks: if shfmt is unavailable OR rejects the input (e.g. yaml,
# non-shell file), fall back to byte-exact hash so the gate degrades to
# pre-v4.30.B behavior rather than skipping the check entirely.

# Compute the semantic hash of stdin. Outputs the 64-char sha256 on
# stdout. Caller pipes content in. Internal-fail returns 1.
_compute_hash_from_stdin() {
	if command -v sha256sum >/dev/null 2>&1; then
		sha256sum | awk '{print $1}'
	elif command -v shasum >/dev/null 2>&1; then
		shasum -a 256 | awk '{print $1}'
	else
		echo "_compute_hash_from_stdin: no sha256sum or shasum available" >&2
		return 1
	fi
}

# Compute the semantic hash of a file's CONTENT. For shell scripts
# (.sh/.bash extension OR identifiable shebang), pipe through `shfmt -mn`
# first; fall back to byte-exact otherwise.
compute_semantic_hash() {
	local path=${1:-}
	if [ -z "$path" ]; then
		_compute_hash_from_stdin
		return $?
	fi
	if [ ! -r "$path" ]; then
		echo "compute_semantic_hash: cannot read $path" >&2
		return 1
	fi
	local is_shell=0
	case "$path" in
	*.sh | *.bash) is_shell=1 ;;
	esac
	if [ "$is_shell" = "0" ]; then
		case "$(head -n 1 "$path" 2>/dev/null)" in
		'#!/bin/bash' | '#!/bin/sh' | '#!/usr/bin/env bash' | '#!/usr/bin/env sh') is_shell=1 ;;
		esac
	fi
	if [ "$is_shell" = "1" ] && command -v shfmt >/dev/null 2>&1; then
		local normalized header
		# CR PR #803 r2 MINOR: empty normalized output is still a valid
		# semantic hash (whitespace-only file → minified empty → hash of
		# empty string). Don't fall through to byte-exact in that case.
		if normalized=$(shfmt -mn <"$path" 2>/dev/null); then
			if header=$(head -n 30 "$path" |
				grep -E '^# (event|matcher|auto-register|enforcement|timeout|on-failure):'); then
				normalized=$header$'\n'$normalized
			fi
			printf '%s' "$normalized" | _compute_hash_from_stdin
			return $?
		fi
	fi
	_compute_hash_from_stdin <"$path"
}

# Variant: hash a git blob, not the worktree: ":PATH" is the file as staged,
# "COMMIT:PATH" the file as committed.
compute_semantic_hash_blob() {
	local blob=${1:-} path tmp rc=0
	path=${blob#*:}
	if [ -z "$path" ] || [ "$path" = "$blob" ]; then
		echo "compute_semantic_hash_blob: usage: compute_semantic_hash_blob [COMMIT]:PATH" >&2
		return 1
	fi
	tmp=$(mktemp -d "${TMPDIR:-/tmp}/sem-hash.XXXXXX") || {
		echo "compute_semantic_hash_blob: mktemp failed" >&2
		return 1
	}
	# The copy keeps the file's name, whose extension says that it is shell.
	if git show "$blob" >"$tmp/${path##*/}" 2>/dev/null; then
		compute_semantic_hash "$tmp/${path##*/}" || rc=$?
	else
		echo "compute_semantic_hash_blob: git show $blob failed" >&2
		rc=1
	fi
	rm -rf "${tmp:?}"
	return "$rc"
}

compute_semantic_hash_staged() {
	compute_semantic_hash_blob ":${1:-}"
}
