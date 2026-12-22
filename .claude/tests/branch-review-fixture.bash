# Shared fixture for (#2717): a branch to review, in a clone and a HOME of its
# own. Load it after ../review-base-fixture, whose clone it builds on.
#
# branch_review_setup
#   Makes the clone in $BATS_TEST_TMPDIR, checks out feat/b, whose change is
#   b.sh with 40 lines, and changes into it. Sources _lib/branch-review.sh.
# branch_review_reviewed [<findings>]
#   Stores a finished review of HEAD, in the form hooks/branch-review-record.sh
#   writes. <findings> is a JSON array; the default is none.
# branch_review_commit [<message>]
#   Commits everything in the working tree.

branch_review_setup() {
	export HOME="$BATS_TEST_TMPDIR/home"
	mkdir -p "$HOME"
	review_base_fixture "$BATS_TEST_TMPDIR" a.txt b.sh a "$(seq 1 40 | sed 's/^/echo /')" || return 1
	cd "$RB_REPO" || return 1
	git remote set-head origin main || return 1
	# shellcheck source=../../_lib/branch-review.sh
	. "$BATS_TEST_DIRNAME/../../../_lib/branch-review.sh"
}

branch_review_commit() {
	git add -A && git commit -q -m "${1:-more}"
}

branch_review_reviewed() {
	local branch dir base files
	branch=$(git symbolic-ref --short HEAD) || return 1
	dir=$(branch_review_dir . "$branch") || return 1
	base=$(branch_review_base . HEAD) || return 1
	files=$(branch_review_files . "$base" HEAD) || return 1
	mkdir -p "$dir"
	branch_review_patch . "$base" HEAD >"$dir/seen.patch" || return 1
	jq -n --arg branch "$branch" --arg base "$base" --arg head "$(git rev-parse HEAD)" \
		--argjson room "$(branch_review_room "$dir/seen.patch" "$files")" --argjson findings "${1:-[]}" \
		'{branch: $branch, base: $base, head: $head, room: $room, reviews: [], findings: $findings}' \
		>"$dir/record.json"
}
