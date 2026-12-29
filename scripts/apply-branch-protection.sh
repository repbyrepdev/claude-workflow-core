#!/bin/bash
set -euo pipefail
# v0.29.0 (#172): apply-branch-protection — SSOT → GitHub branch-protection
# applicator + drift detector.
#
# Reads `.github/required-checks-list.yml` (the canonical list of required
# status checks for `main`) of the repository it is run in, and either:
#   - applies the list to GitHub via PUT on the branch-protection API
#   - prints the planned PUT body (--dry-run)
#   - detects drift between SSOT and GitHub (--check)
#
# Closes the last manual SSOT-application gap. Today the YAML is READ by
# the pr-merge skill + run-required-checks.sh, but APPLYING it to
# GitHub's branch-protection settings is a manual `gh api PUT` step
# that operators have to remember. This script makes the round-trip
# mechanical.
#
# (#2720) A check that is on the list and not enforced lets a pull request
# merge while it fails, and nothing says so: `verify` was on the list for six
# months before anybody saw that GitHub did not require it.
# .github/workflows/settings-check.yml runs `--check --issue` every week.
#
# Usage:
#   scripts/apply-branch-protection.sh             # apply YAML → GitHub
#   scripts/apply-branch-protection.sh --dry-run   # print planned PUT body
#   scripts/apply-branch-protection.sh --check     # exit 1 if drift
#   scripts/apply-branch-protection.sh --check --issue
#                                  # and keep one issue open while they differ
#   scripts/apply-branch-protection.sh --help
#
# Exit codes:
#   0 — applied OK / --check clean / --dry-run printed
#   1 — --check detected drift (set differs from SSOT)
#   2 — usage error / missing dependency / SSOT parse failure
#   3 — gh API call failed, or --issue could not write the issue: GitHub
#       refused it, or the repository's label rules can't be loaded or are
#       broken by the labels they name for it
#
# (#2740) The issue's labels are the repository's own where it has label rules
# (.github/label-rules.yml, `filers.settings-check`): the script files with
# those and creates no label. Without that entry, and in a repository without
# rules, the issue carries no-plan as before.
#
# Requires: yq, jq, gh. --check needs no more than read access, --issue the
# right to write issues, and the others a user with admin on the repo.

usage() {
	cat <<'EOF'
Usage: scripts/apply-branch-protection.sh [--dry-run|--check [--issue]|--help]

Applies the required-checks list from `.github/required-checks-list.yml`
to GitHub branch protection on `main`. Idempotent. Run it in the repository
it is about.

Options:
  --dry-run    Print planned PUT body; change nothing.
  --check      Compare what GitHub enforces, by branch protection or by a
               ruleset, against SSOT; exit 1 on drift, 0 on match.
  --issue      With --check: open an issue on drift, or bring the open one up
               to date, and close it on a match.
  --help       Show this help.

Exit codes:
  0  apply succeeded / dry-run printed / --check found no drift
  1  --check detected drift (current set ≠ SSOT)
  2  usage error, missing dependency, or SSOT parse failure
  3  gh API call failed (auth, network, permissions), or --issue could not
     write the issue (GitHub refused it, or the label rules are no help)
EOF
}

MODE="apply"
ISSUE=0

while [ "$#" -gt 0 ]; do
	case "$1" in
	--dry-run)
		MODE="dry-run"
		shift
		;;
	--check)
		MODE="check"
		shift
		;;
	--issue)
		ISSUE=1
		shift
		;;
	-h | --help)
		usage
		exit 0
		;;
	*)
		echo "apply-branch-protection: unknown arg: $1" >&2
		usage
		exit 2
		;;
	esac
done
if [ "$ISSUE" -eq 1 ] && [ "$MODE" != "check" ]; then
	echo "apply-branch-protection: --issue goes with --check" >&2
	exit 2
fi

for bin in yq jq gh; do
	if ! command -v "$bin" >/dev/null 2>&1; then
		echo "apply-branch-protection: ERROR $bin not in PATH" >&2
		exit 2
	fi
done

SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname "${BASH_SOURCE[0]}")" && pwd)

# gh answers for the repository of the current directory, so the list has to be
# that one's too. A consumer runs this script from the plugin's own folder.
REPO_ROOT=$(git rev-parse --show-toplevel 2>/dev/null) || {
	echo "apply-branch-protection: ERROR not in a git repository" >&2
	exit 2
}
SSOT="$REPO_ROOT/.github/required-checks-list.yml"

if [ ! -f "$SSOT" ]; then
	echo "apply-branch-protection: ERROR SSOT missing at $SSOT" >&2
	exit 2
fi

# Extract required check names from SSOT. Each entry has `check_name:`. One
# with `enforced: false` is wanted, and cannot be required yet.
REQUIRED_NAMES=$(yq -r '.required[] | select(.enforced != false) | .check_name' "$SSOT") || {
	echo "apply-branch-protection: ERROR yq failed to parse $SSOT" >&2
	exit 2
}
if [ -z "$REQUIRED_NAMES" ]; then
	echo "apply-branch-protection: ERROR SSOT .required[] is empty" >&2
	exit 2
fi

# Resolve owner/repo from current remote.
OWNER=$(gh repo view --json owner --jq '.owner.login') || {
	echo "apply-branch-protection: ERROR cannot resolve owner via gh repo view" >&2
	exit 3
}
REPO=$(gh repo view --json name --jq '.name') || {
	echo "apply-branch-protection: ERROR cannot resolve repo via gh repo view" >&2
	exit 3
}
BRANCH="main"

# Tempfile cleanup via single trap (avoids leak on signal / future exit
# paths). All temp files live under $WORK.
WORK=$(mktemp -d -t apply-branch-protection.XXXXXX) || {
	echo "apply-branch-protection: ERROR mktemp -d failed" >&2
	exit 2
}
trap 'rm -rf "$WORK"' EXIT INT TERM
current_err="$WORK/current.err"

# Validate REQUIRED_NAMES: no empty entries, no whitespace-only, no
# duplicates. Whitespace-only/empty would silently register an
# unsatisfiable required check; duplicates create false-positive drift.
clean_names=$(printf '%s\n' "$REQUIRED_NAMES" | awk 'NF>0 && !seen[$0]++')
if [ -z "$clean_names" ]; then
	echo "apply-branch-protection: ERROR SSOT .required[] yielded no usable check_names after trim" >&2
	exit 2
fi
if [ "$(printf '%s\n' "$REQUIRED_NAMES" | awk 'NF>0' | wc -l)" != "$(printf '%s\n' "$clean_names" | wc -l)" ]; then
	echo "apply-branch-protection: ERROR SSOT .required[] contains duplicate check_names" >&2
	exit 2
fi
REQUIRED_NAMES="$clean_names"

# The labels of the issue, as arguments for gh, in ISSUE_LABELS: what the
# repository's own rules name for it (#2740). None for a repository without
# rules, or whose rules have no entry for this script. Fails, with a message,
# when the rules are there and can't be loaded, and when the entry's labels
# break them: an issue filed that way would break the rules at once. The
# commit check holds an entry to the rules as well, but it runs only where a
# repository lists it.
ISSUE_LABELS=()
_issue_labels() {
	local lib label rc=0 broken="" unknown="" labels=()
	ISSUE_LABELS=()
	[ -f "$REPO_ROOT/.github/label-rules.yml" ] || return 0
	# Beside this script: in the plugin, in a release of it that a workflow
	# fetched for one run, and in a copy of both under .claude. Under
	# .claude/_lib where a repository keeps this script in its own scripts/.
	lib="$SCRIPT_DIR/../_lib/label-rules.sh"
	[ -f "$lib" ] || lib="$REPO_ROOT/.claude/_lib/label-rules.sh"
	if [ ! -f "$lib" ]; then
		echo "apply-branch-protection: ERROR this repository has .github/label-rules.yml, and the library that reads it (_lib/label-rules.sh) is not with this script" >&2
		return 1
	fi
	# shellcheck source=../_lib/label-rules.sh
	. "$lib"
	# lr_load reads the label list too, and says on the line above which of
	# the two files it could not take.
	lr_load "$REPO_ROOT" || rc=$?
	if [ "$rc" -ne 0 ]; then
		echo "apply-branch-protection: ERROR the repository's label rules could not be loaded, so the issue's labels are not known" >&2
		return 1
	fi
	while IFS= read -r label; do
		[ -z "$label" ] || labels+=("$label")
	done < <(lr_filer_labels settings-check || true)
	[ "${#labels[@]}" -gt 0 ] || return 0
	rc=0
	broken=$(lr_check "${labels[@]}") || rc=$?
	if [ "$rc" -gt 1 ] || ! unknown=$(lr_unknown "${labels[@]}"); then
		echo "apply-branch-protection: ERROR the labels of filers.settings-check could not be held to .github/label-rules.yml" >&2
		return 1
	fi
	if [ -n "$broken" ] || [ -n "$unknown" ]; then
		echo "apply-branch-protection: ERROR the labels that .github/label-rules.yml names for this issue (filers.settings-check: ${labels[*]}) break its own rules:" >&2
		[ -z "$broken" ] || printf '%s\n' "$broken" | sed 's/^/  - /' >&2
		[ -z "$unknown" ] || printf '%s\n' "$unknown" | sed 's|^|  - not a label of .github/labels.yml: |' >&2
		return 1
	fi
	for label in "${labels[@]}"; do
		ISSUE_LABELS+=(--label "$label")
	done
}

# The issue that stands for the drift. $1: open or close. Its text on stdin.
ISSUE_TITLE="GitHub does not enforce exactly the checks in .github/required-checks-list.yml"
_track() {
	local n="" open="" label g group rc add=() have=()
	open=$(gh issue list --state open --limit 1000 --json number,title,labels </dev/null) || return 1
	n=$(jq -r --arg t "$ISSUE_TITLE" '[.[] | select(.title == $t)][0].number // empty' <<<"$open") || return 1
	case "$1:$n" in
	close:) ;;
	close:*) gh issue close "$n" --comment "They match again." ;;
	open:)
		_issue_labels </dev/null || return 1
		if [ "${#ISSUE_LABELS[@]}" -gt 0 ]; then
			gh issue create --title "$ISSUE_TITLE" "${ISSUE_LABELS[@]}" --body-file -
		else
			[ ! -f "$REPO_ROOT/.github/label-rules.yml" ] ||
				echo "apply-branch-protection: .github/label-rules.yml names no labels for this issue (filers.settings-check): it is filed with no-plan" >&2
			# no-plan: the parser of CodeRabbit's plans leaves it alone.
			gh label create no-plan >/dev/null 2>&1 </dev/null || true # a new repository does not have it yet
			gh issue create --title "$ISSUE_TITLE" --label no-plan --body-file -
		fi
		;;
	open:*)
		# An open issue that breaks the repository's label rules takes what it
		# lacks of the entry's labels: one from before the entry, which has
		# no-plan, or no label at all once a label sync took that away. A
		# label that it has stands, whoever gave it: its group gets no second
		# one, and nothing is taken off. Rules that can't be loaded, or that
		# the entry breaks, leave its labels alone; its text is written all
		# the same, and the lines above say what is wrong with the rules.
		if _issue_labels </dev/null && [ "${#ISSUE_LABELS[@]}" -gt 0 ]; then
			while IFS= read -r label; do
				[ -z "$label" ] || have+=("$label")
			done < <(jq -r --arg t "$ISSUE_TITLE" '[.[] | select(.title == $t)][0].labels[]?.name' <<<"$open")
			rc=0
			lr_check ${have[@]+"${have[@]}"} >/dev/null || rc=$?
			for label in "${ISSUE_LABELS[@]}"; do
				if [ "$rc" -ne 1 ] || [ "$label" = "--label" ]; then
					continue
				fi
				group=""
				for g in $(lr_groups); do
					[ -z "$(lr_in_group "$g" "$label")" ] || group=$g
				done
				if [ -n "$group" ]; then
					[ -n "$(lr_in_group "$group" ${have[@]+"${have[@]}"})" ] || add+=(--add-label "$label")
				else
					case $'\n'"$(printf '%s\n' ${have[@]+"${have[@]}"})"$'\n' in
					*$'\n'"$label"$'\n'*) ;;
					*) add+=(--add-label "$label") ;;
					esac
				fi
			done
		fi
		gh issue edit "$n" --body-file - ${add[@]+"${add[@]}"}
		;;
	esac
}

if [ "$MODE" = "check" ]; then
	# What GitHub enforces: by branch protection, and by every active ruleset.
	# A read token gets both answers. The settings behind them need an admin.
	api="repos/$OWNER/$REPO"
	if ! gh api "$api/branches/$BRANCH" >"$WORK/branch.json" 2>"$current_err" ||
		! gh api --paginate "$api/rules/branches/$BRANCH?per_page=100" >"$WORK/rules.json" 2>"$current_err" ||
		! current_names=$(jq -rn --slurpfile branch "$WORK/branch.json" --slurpfile rules "$WORK/rules.json" '
			[$branch[0].protection.required_status_checks.contexts[],
			 ($rules[][] | select(.type == "required_status_checks") | .parameters.required_status_checks[].context)]
			| unique[]' 2>"$current_err"); then
		echo "apply-branch-protection: ERROR cannot read what GitHub enforces: $(head -c 200 "$current_err")" >&2
		exit 3
	fi
	# Whole lines, as fixed strings.
	missing=$(grep -vxF -e "$current_names" <<<"$REQUIRED_NAMES" || true)
	extra=$(grep -vxF -e "$REQUIRED_NAMES" <<<"$current_names" || true)
	if [ -z "$missing$extra" ]; then
		echo "apply-branch-protection: ✓ GitHub enforces every check of the list on $OWNER/$REPO:$BRANCH, and no other"
		if [ "$ISSUE" -eq 1 ] && ! _track close </dev/null; then
			echo "apply-branch-protection: ERROR could not look for an open issue, or close it" >&2
			exit 3
		fi
		exit 0
	fi
	drift="apply-branch-protection: DRIFT on $OWNER/$REPO:$BRANCH"
	[ -z "$missing" ] || drift="$drift
  On the list, but GitHub does not require it to pass: ${missing//$'\n'/, }
    To enforce the list: run claude-workflow-core's scripts/apply-branch-protection.sh in this repository."
	[ -z "$extra" ] || drift="$drift
  Required by GitHub, but not on the list: ${extra//$'\n'/, }
    Add it to .github/required-checks-list.yml, or take it out of GitHub's settings."
	printf '%s\n' "$drift" >&2
	if [ "$ISSUE" -eq 1 ] && ! printf '```text\n%s\n```\n' "$drift" | _track open; then
		echo "apply-branch-protection: ERROR could not write the issue" >&2
		exit 3
	fi
	exit 1
fi

# Fetch the current branch-protection state once; cope with the "branch
# not protected" 404 by using a sensible empty default, to build the initial
# PUT from.
current_payload=""
current_rc=0
current_payload=$(gh api "repos/$OWNER/$REPO/branches/$BRANCH/protection" 2>"$current_err") || current_rc=$?
if [ "$current_rc" -ne 0 ]; then
	if grep -q "Branch not protected" "$current_err" 2>/dev/null; then
		current_payload='{}'
	else
		echo "apply-branch-protection: ERROR gh api fetch failed (rc=$current_rc): $(head -c 200 "$current_err")" >&2
		exit 3
	fi
fi

# A check keeps the app that has to report it. A new one takes any (-1): only
# somebody who saw it run can say which app it is.
CHECKS_JSON=$(printf '%s\n' "$REQUIRED_NAMES" | jq -Rn --argjson now "$current_payload" '
	([$now.required_status_checks.checks[]? | {key: .context, value: .app_id}] | from_entries) as $app
	| [inputs | {context: ., app_id: ($app[.] // -1)}]')

# GitHub's PUT endpoint uses a restricted subset of fields; we explicitly
# construct each top-level key. Strict_status_checks is preserved: `//` would
# take its `false` for a missing value and turn it on.
STRICT=$(printf '%s' "$current_payload" | jq -r '.required_status_checks.strict | if . == null then true else . end')
ENFORCE_ADMINS=$(printf '%s' "$current_payload" | jq -r '.enforce_admins.enabled // false')
REQUIRED_LINEAR_HISTORY=$(printf '%s' "$current_payload" | jq -r '.required_linear_history.enabled // false')
ALLOW_FORCE_PUSHES=$(printf '%s' "$current_payload" | jq -r '.allow_force_pushes.enabled // false')
ALLOW_DELETIONS=$(printf '%s' "$current_payload" | jq -r '.allow_deletions.enabled // false')
REQUIRED_CONVERSATION_RESOLUTION=$(printf '%s' "$current_payload" | jq -r '.required_conversation_resolution.enabled // false')

# Preserve required_pull_request_reviews if present; otherwise null.
PR_REVIEWS=$(printf '%s' "$current_payload" | jq -c '.required_pull_request_reviews // null')

PUT_BODY=$(jq -n \
	--argjson checks "$CHECKS_JSON" \
	--argjson strict "$STRICT" \
	--argjson enforce_admins "$ENFORCE_ADMINS" \
	--argjson required_linear_history "$REQUIRED_LINEAR_HISTORY" \
	--argjson allow_force_pushes "$ALLOW_FORCE_PUSHES" \
	--argjson allow_deletions "$ALLOW_DELETIONS" \
	--argjson required_conversation_resolution "$REQUIRED_CONVERSATION_RESOLUTION" \
	--argjson pr_reviews "$PR_REVIEWS" \
	'{
		required_status_checks: {strict: $strict, checks: $checks},
		enforce_admins: $enforce_admins,
		required_pull_request_reviews: $pr_reviews,
		restrictions: null,
		required_linear_history: $required_linear_history,
		allow_force_pushes: $allow_force_pushes,
		allow_deletions: $allow_deletions,
		required_conversation_resolution: $required_conversation_resolution
	}')

if [ "$MODE" = "dry-run" ]; then
	echo "# apply-branch-protection: DRY RUN — would PUT repos/$OWNER/$REPO/branches/$BRANCH/protection"
	echo "# Body:"
	printf '%s\n' "$PUT_BODY" | jq .
	exit 0
fi

# Pre-validate PUT body before sending (defense against upstream
# breakage producing an empty/invalid body).
if [ -z "$PUT_BODY" ] || ! printf '%s' "$PUT_BODY" | jq -e '.required_status_checks.checks | length > 0' >/dev/null 2>&1; then
	echo "apply-branch-protection: ERROR PUT body invalid or has empty checks[] — refusing to apply" >&2
	exit 2
fi

# Apply.
apply_err="$WORK/apply.err"
if ! printf '%s' "$PUT_BODY" | gh api --method PUT "repos/$OWNER/$REPO/branches/$BRANCH/protection" --input - >/dev/null 2>"$apply_err"; then
	echo "apply-branch-protection: ERROR PUT failed:" >&2
	if jq -e . "$apply_err" >/dev/null 2>&1; then
		jq . "$apply_err" >&2
	else
		cat "$apply_err" >&2
	fi
	exit 3
fi
echo "apply-branch-protection: ✓ branch protection on $OWNER/$REPO:$BRANCH updated to match SSOT ($(printf '%s' "$CHECKS_JSON" | jq 'length') required checks)"
exit 0
