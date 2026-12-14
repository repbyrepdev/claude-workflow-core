# Shared fixture for (#2665): a repo whose LOCAL main is stale after a
# squash merge. `load ../review-base-fixture` from any suite one level
# below .claude/tests.
#
# review_base_fixture <dir> [merged-file [branch-file [merged-body [branch-body]]]]
#   Builds <dir>/origin.git (bare) and <dir>/repo, a clone-shaped repo:
#     1. main = "base" (base.txt), pushed with upstream origin/main.
#     2. feat/a adds <merged-file> (default a.txt); it is squash-merged ON
#        THE REMOTE as one commit "feat a (#1)". Local main is never
#        pulled, so it stays at "base".
#     3. feat/b, the checked-out branch, is cut from origin/main (the same
#        tree a rebase onto origin/main produces) and adds <branch-file>
#        (default b.txt).
#   So `git diff main..HEAD` reports BOTH files, while this branch's own
#   change is <branch-file> alone. Nothing here touches the network:
#   "origin" is a local bare repository.
#   Sets RB_REPO (the repo) and RB_MB (origin/main, the true merge-base).
review_base_fixture() {
	local root="$1" fa="${2:-a.txt}" fb="${3:-b.txt}" ba="${4:-a}" bb="${5:-b}"
	git init -q --bare "$root/origin.git" || return 1
	git init -q -b main "$root/repo" || return 1
	(
		set -e
		cd "$root/repo"
		git config user.email t@t
		git config user.name t
		git remote add origin "$root/origin.git"
		printf 'base\n' >base.txt
		git add -A
		git commit -qm base
		git push -q -u origin main
		git checkout -q -b feat/a
		mkdir -p "$(dirname "$fa")"
		printf '%s\n' "$ba" >"$fa"
		git add -A
		git commit -qm 'feat a'
		git checkout -q --detach main
		git merge -q --squash feat/a >/dev/null
		git commit -qm 'feat a (#1)'
		git push -q origin HEAD:main
		git fetch -q origin
		git checkout -q -b feat/b origin/main
		mkdir -p "$(dirname "$fb")"
		printf '%s\n' "$bb" >"$fb"
		git add -A
		git commit -qm 'feat b'
	) || return 1
	RB_REPO="$root/repo"
	# shellcheck disable=SC2034  # read by the suites that load this file
	RB_MB=$(git -C "$RB_REPO" rev-parse origin/main) || return 1
	# Self-check: the fixture is only useful while it actually reproduces
	# the stale-main condition.
	[ "$(git -C "$RB_REPO" diff --name-only main..HEAD | sort | tr '\n' ' ')" = "$(printf '%s\n%s\n' "$fa" "$fb" | sort | tr '\n' ' ')" ] || {
		echo "review_base_fixture: local main is not stale as intended" >&2
		return 1
	}
}
