#!/bin/bash
set -euo pipefail
# label-rules-check — pre-commit gate (#2738).
#
# A repository that has .github/label-rules.yml says there which labels an
# issue carries (_lib/label-rules.sh). This gate keeps that file and
# .github/labels.yml in step: every label of the list has exactly one place in
# the rules (a group, `automatic` or `other`), and every label that the rules
# name is in the list. So a new label can't be added without saying what it is.
#
# It runs when a commit changes one of the two files, and then reads both as
# they are STAGED, whole. A commit that touches neither is not held up by a
# disagreement that was there before. It passes when the rule file is not in
# the index: a repository without one has no such rules.
#
# Wiring: .pre-commit-hooks.yaml (id: label-rules-check), on those two files,
# pass_filenames:false.
#
# Exit: 0  the two files agree, or there is no rule file
#       1  they disagree: a line each
#       2  the check could not be made

HOOK_DIR=$(CDPATH='' cd -- "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../_lib/label-rules.sh
. "$HOOK_DIR/../_lib/label-rules.sh"

# From the top of the repository, wherever the check was started: the two
# paths below are read from there.
top=$(git rev-parse --show-toplevel 2>/dev/null) || exit 0
cd "$top" || {
	echo "label-rules-check: can't go to $top" >&2
	exit 2
}
changed=$(git diff --cached --name-only -- .github/label-rules.yml .github/labels.yml 2>&1) || {
	echo "label-rules-check: git could not say what is staged: $changed" >&2
	exit 2
}
[ -n "$changed" ] || exit 0
git cat-file -e ":.github/label-rules.yml" 2>/dev/null || exit 0

staged=$(mktemp -d -t label-rules.XXXXXX) || {
	echo "label-rules-check: mktemp failed" >&2
	exit 2
}
trap 'rm -rf "${staged:-}"' EXIT
mkdir -p "$staged/.github"
git show ":.github/label-rules.yml" >"$staged/.github/label-rules.yml" || {
	echo "label-rules-check: the staged .github/label-rules.yml can't be read" >&2
	exit 2
}
if git cat-file -e ":.github/labels.yml" 2>/dev/null; then
	git show ":.github/labels.yml" >"$staged/.github/labels.yml" || {
		echo "label-rules-check: the staged .github/labels.yml can't be read" >&2
		exit 2
	}
fi

lr_load "$staged" || exit 2
rc=0
problems=$(lr_check_config) || rc=$?
case "$rc" in
0) exit 0 ;;
1)
	echo "label-rules-check: .github/label-rules.yml and .github/labels.yml disagree:" >&2
	printf '%s\n' "$problems" | sed 's/^/  - /' >&2
	echo "Every label has one place in the rule file: a group, automatic or other." >&2
	exit 1
	;;
*)
	echo "label-rules-check: the two files could not be compared" >&2
	exit 2
	;;
esac
