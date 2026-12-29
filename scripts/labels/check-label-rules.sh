#!/bin/bash
set -euo pipefail
# (#2738) A repository's label rules, checked.
#
#   check-label-rules.sh --config        the rule file against .github/labels.yml:
#                                        every label has exactly one place
#   check-label-rules.sh --open-issues   every open issue against the rules
#                                        (up to 1000; with more, the check says
#                                        that it is incomplete and fails)
#   check-label-rules.sh --issue N       one issue
#
#   --issues-json FILE   with --open-issues: take the issues from FILE ("-" is
#                        standard input) and don't ask GitHub. A JSON list of
#                        issues with number and labels[].name.
#
# The rules are the repository's own: .github/label-rules.yml, read by
# _lib/label-rules.sh. A repository without that file has nothing to check.
#
# Exit: 0  nothing is broken, or there is no rule file
#       1  something is broken: a line each on standard output
#       2  the check could not be made. Issues that are not a JSON list count
#          as that, and so does an empty file: a command that failed and
#          printed nothing has not said that no issue is broken.

SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../_lib/label-rules.sh
. "$SCRIPT_DIR/../../_lib/label-rules.sh"
# shellcheck source=../../_lib/gh-read.sh
. "$SCRIPT_DIR/../../_lib/gh-read.sh"

mode=""
issue=""
json_file=""
while [ $# -gt 0 ]; do
	case "$1" in
	--config | --open-issues)
		mode=$1
		shift
		;;
	--issue)
		[ $# -ge 2 ] || {
			echo "check-label-rules: --issue needs a number" >&2
			exit 2
		}
		mode=$1
		issue=$2
		shift 2
		;;
	--issues-json)
		[ $# -ge 2 ] || {
			echo "check-label-rules: --issues-json needs a file" >&2
			exit 2
		}
		json_file=$2
		shift 2
		;;
	-h | --help)
		# The header, whatever its length: from line 3 to the first line that is no comment.
		awk 'NR >= 3 { if ($0 !~ /^#/) exit; sub(/^# ?/, ""); print }' "$0"
		exit 0
		;;
	*)
		echo "check-label-rules: unknown argument: $1" >&2
		exit 2
		;;
	esac
done
if [ -z "$mode" ]; then
	echo "check-label-rules: give --config, --open-issues or --issue N" >&2
	exit 2
fi
if [ "$mode" = "--issue" ] && ! [[ $issue =~ ^[1-9][0-9]*$ ]]; then
	echo "check-label-rules: --issue needs a number (got: $issue)" >&2
	exit 2
fi
if [ -n "$json_file" ] && [ "$mode" != "--open-issues" ]; then
	echo "check-label-rules: --issues-json goes with --open-issues" >&2
	exit 2
fi

root=$(git rev-parse --show-toplevel 2>/dev/null) || {
	echo "check-label-rules: not in a git repository" >&2
	exit 2
}
rc=0
lr_load "$root" || rc=$?
case "$rc" in
0) ;;
1) exit 0 ;;
*) exit 2 ;;
esac

case "$mode" in
--config)
	rc=0
	lr_check_config || rc=$?
	exit "$rc"
	;;
--open-issues)
	if [ "$json_file" = "-" ]; then
		issues=$(cat)
	elif [ -n "$json_file" ]; then
		issues=$(cat "$json_file") || {
			echo "check-label-rules: can't read $json_file" >&2
			exit 2
		}
	else
		# gh gives no more issues than --limit says, and doesn't say that it
		# stopped there: as many as the limit means that some may be unread.
		limit=${LABEL_RULES_ISSUE_LIMIT:-1000}
		issues=$(gh_read issue list --state open --limit "$limit" --json number,labels) || {
			echo "check-label-rules: GitHub did not give the open issues" >&2
			exit 2
		}
		if ! read_n=$(jq 'length' <<<"$issues" 2>/dev/null) || [ "$read_n" -ge "$limit" ]; then
			echo "check-label-rules: this repository has $limit open issues or more, and no more than $limit were read: the check is incomplete" >&2
			exit 2
		fi
	fi
	;;
--issue)
	issues=$(gh_read issue view "$issue" --json number,labels) || {
		echo "check-label-rules: GitHub did not give issue #$issue" >&2
		exit 2
	}
	issues="[$issues]"
	;;
esac
rc=0
lr_check_issues <<<"$issues" || rc=$?
[ "$rc" -le 1 ] || echo "check-label-rules: the issues could not be checked: they have to be one JSON list of issues, each with its number and labels" >&2
exit "$rc"
