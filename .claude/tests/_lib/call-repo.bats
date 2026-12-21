#!/usr/bin/env bats
# covers: _lib/call-repo.sh
#
# (#2668) The one place a hook turns its payload's `.cwd` into "the repo this
# call works in", and remembers where the session started for the state that
# belongs to the session.

load ../assert

setup() {
	LIB="${BATS_TEST_DIRNAME}/../../../_lib/call-repo.sh"
	[ -f "$LIB" ] || return 1
	TEST_TMP=$(mktemp -d -t callrepolib.XXXXXX) || return 1
	TEST_TMP=$(cd "$TEST_TMP" && pwd -P) || return 1
	A="$TEST_TMP/a"
	B="$TEST_TMP/b"
	mkdir -p "$A" "$B/sub"
	git -C "$A" init -q
	git -C "$B" init -q
}

teardown() {
	case "${TEST_TMP:-}" in
	*/callrepolib.*) rm -rf "$TEST_TMP" ;;
	esac
}

# Run $2 (a shell snippet) with the lib loaded, from directory $1.
_in() {
	run bash -c 'cd "$1" || exit 99; . "$2"; eval "$3"' _ "$1" "$LIB" "$2"
}

@test "call_repo_dir is the payload's cwd when it names a directory" {
	_in "$A" "call_repo_dir '{\"cwd\":\"$B/sub\"}'"
	[ "$status" -eq 0 ] || return 1
	[ "$output" = "$B/sub" ]
}

@test "call_repo_dir falls back to the hook's own directory: no payload, no cwd, a gone dir, a non-string" {
	local p
	for p in '' '{"session_id":"s"}' "{\"cwd\":\"$TEST_TMP/gone\"}" '{"cwd":42}' 'not json'; do
		run bash -c 'cd "$1" || exit 99; . "$2"; call_repo_dir "$3"' _ "$A" "$LIB" "$p"
		[ "$status" -eq 0 ] || {
			echo "rc $status for payload: $p"
			return 1
		}
		[ "$output" = "$A" ] || {
			echo "'$output' for payload: $p"
			return 1
		}
	done
}

@test 'a cwd holding a newline is refused, even a trailing one $( ) would drop' {
	mkdir -p "$TEST_TMP/x"$'\n'
	local p
	p=$(jq -nc --arg c "$TEST_TMP/x"$'\n' '{cwd:$c}')
	run bash -c 'cd "$1" || exit 99; . "$2"; call_repo_dir "$3"' _ "$A" "$LIB" "$p"
	[ "$status" -eq 0 ] || return 1
	[ "$output" = "$A" ]
}

@test "call_repo_enter moves into the call's directory and records where it started" {
	_in "$A" "call_repo_enter '{\"cwd\":\"$B/sub\"}' && printf '%s|%s' \"\$PWD\" \"\$CALL_REPO_START_DIR\""
	[ "$status" -eq 0 ] || return 1
	[ "$output" = "$B/sub|$A" ]
}

@test "a second call_repo_enter does not overwrite the start directory" {
	_in "$A" "call_repo_enter '{\"cwd\":\"$B\"}' && call_repo_enter '{\"cwd\":\"$B/sub\"}' && printf '%s' \"\$CALL_REPO_START_DIR\""
	[ "$status" -eq 0 ] || return 1
	[ "$output" = "$A" ]
}

@test "call_repo_enter that cannot enter says why, stays put, and returns 1" {
	mkdir -p "$TEST_TMP/locked"
	chmod 000 "$TEST_TMP/locked"
	_in "$A" "call_repo_enter '{\"cwd\":\"$TEST_TMP/locked\"}'; rc=\$?; printf '|%s|%s' \"\$rc\" \"\$PWD\""
	chmod 755 "$TEST_TMP/locked"
	assert_output_contains "|1|$A" || return 1
	assert_output_contains "cannot enter the call's directory"
}

@test "call_repo_root is the call's repo top level, rc 1 outside a repo" {
	_in "$A" "call_repo_root '{\"cwd\":\"$B/sub\"}'"
	[ "$status" -eq 0 ] || return 1
	[ "$output" = "$B" ] || return 1
	mkdir -p "$TEST_TMP/norepo"
	_in "$A" "call_repo_root '{\"cwd\":\"$TEST_TMP/norepo\"}'"
	[ "$status" -ne 0 ] || return 1
	[ -z "$output" ]
}

@test "an inherited GIT_DIR cannot keep lookups on the start repo once the call's directory is entered (#2668)" {
	# Git reads GIT_DIR before the working directory, so without the clear
	# `git rev-parse` would still answer A after the move into B.
	_in "$A" "export GIT_DIR='$A/.git' GIT_WORK_TREE='$A'; call_repo_enter '{\"cwd\":\"$B/sub\"}' && git rev-parse --show-toplevel && echo \"GIT_DIR=\${GIT_DIR:-unset}\""
	[ "$status" -eq 0 ] || return 1
	[ "$output" = "$B"$'\n'"GIT_DIR=unset" ]
}

@test "call_repo_root ignores an inherited GIT_DIR too, and leaves the caller's environment alone (#2668)" {
	_in "$A" "export GIT_DIR='$A/.git'; call_repo_root '{\"cwd\":\"$B/sub\"}' && echo \"GIT_DIR=\$GIT_DIR\""
	[ "$status" -eq 0 ] || return 1
	[ "$output" = "$B"$'\n'"GIT_DIR=$A/.git" ]
}

@test "after entering, the session root is still the one the session's git environment gives (#2668)" {
	# The readers of session state never enter the call's repo, so they keep
	# an inherited GIT_DIR. A hook that entered and cleared it must find the
	# session root where they do, or one session's queue splits in two.
	git init -q "$TEST_TMP/c" || return 1
	_in "$A" "export GIT_DIR='$TEST_TMP/c/.git' GIT_WORK_TREE='$TEST_TMP/c'; before=\$(call_repo_session_root); call_repo_enter '{\"cwd\":\"$B/sub\"}' && echo \"\$before|\$(call_repo_session_root)\""
	[ "$status" -eq 0 ] || return 1
	[ "$output" = "$TEST_TMP/c|$TEST_TMP/c" ]
}

@test "in the start directory an inherited GIT_DIR is the session's own, and stays (#2668)" {
	_in "$A" "export GIT_DIR='$B/.git'; call_repo_enter '{\"cwd\":\"$A\"}' && echo \"GIT_DIR=\${GIT_DIR:-unset}\""
	[ "$status" -eq 0 ] || return 1
	[ "$output" = "GIT_DIR=$B/.git" ]
}

@test "call_repo_session_root is the START repo, before and after entering the call's" {
	_in "$A" "call_repo_session_root"
	[ "$status" -eq 0 ] || return 1
	[ "$output" = "$A" ] || return 1
	_in "$A" "call_repo_enter '{\"cwd\":\"$B/sub\"}' && call_repo_session_root"
	[ "$status" -eq 0 ] || return 1
	[ "$output" = "$A" ]
}

# --- the command names a directory of its own (#2697) --------------------------
#
# `git -C <dir> push` and `cd <dir> && git push` work in <dir> whatever `.cwd`
# says. The session started in A and the call's cwd is A; every command below
# names B (or a directory under it), or tries to.

# Run lib function $1 on a Bash payload whose cwd is $2 and command $3, from A.
_on() {
	local p
	p=$(jq -nc --arg d "$2" --arg c "$3" '{cwd:$d, tool_name:"Bash", tool_input:{command:$c}}')
	run bash -c 'cd "$1" || exit 99; . "$2"; "$3" "$4"' _ "$A" "$LIB" "$1" "$p"
}

@test "call_repo_dir follows a leading cd and git -C, chained and relative (#2697)" {
	local line c want
	while IFS= read -r line; do
		[ -n "$line" ] || continue
		c=${line%%@@*}
		want=${line#*@@}
		_on call_repo_dir "$A" "$c"
		[ "$status" -eq 0 ] || return 1
		[ "$output" = "$want" ] || {
			echo "for: $c"
			echo "got: $output, want: $want"
			return 1
		}
	done <<EOF
git -C $B push -u origin HEAD@@$B
git -C $B -C sub status@@$B/sub
GIT_SSH_COMMAND="ssh -v" git -c core.x=y -C $B --no-pager log@@$B
cd $B && git push@@$B
cd "$B" && git push@@$B
cd '$B'; cd sub && make@@$B/sub
(cd $B && git push)@@$B
{ cd $B && git push; }@@$B
cd $B/sub && git -C .. status@@$B
cd $B || exit 1@@$B
cd -P $B && ls@@$B
pushd $B && ls@@$B
cd $B&&git push@@$B
git -c a=b -C $B push@@$B
git --config-env x=HOME --namespace n --exec-path=/x -C $B push@@$B
git --frob -C $B push@@$B
EOF
	# Relative to the call's own cwd, not to where the hook runs.
	_on call_repo_dir "$B" "cd sub && ls"
	[ "$output" = "$B/sub" ] || return 1
	# A leading ~ or \$HOME is the home directory.
	run env HOME="$B" bash -c 'cd "$1" || exit 99; . "$2"; call_repo_dir "$3"' _ "$A" "$LIB" \
		"$(jq -nc --arg d "$A" '{cwd:$d, tool_input:{command:"cd ~/sub && ls"}}')"
	[ "$output" = "$B/sub" ] || return 1
	run env HOME="$B" bash -c 'cd "$1" || exit 99; . "$2"; call_repo_dir "$3"' _ "$A" "$LIB" \
		"$(jq -nc --arg d "$A" '{cwd:$d, tool_input:{command:"git -C \"$HOME/sub\" status"}}')"
	[ "$output" = "$B/sub" ]
}

@test "call_repo_dir stays at the cwd when the command's directory cannot be read for certain, or is in no repo (#2697)" {
	# Each of these may work somewhere this lib cannot tell, or nowhere, or
	# outside every repo: the answer stays the one every hook gave before #2697.
	local c
	mkdir -p "$TEST_TMP/norepo"
	while IFS= read -r c; do
		[ -n "$c" ] || continue
		_on call_repo_dir "$A" "$c"
		[ "$status" -eq 0 ] || return 1
		[ "$output" = "$A" ] || {
			echo "moved to '$output' for: $c"
			return 1
		}
	done <<EOF
cd "\$X" && git push
cd \$(git rev-parse --show-toplevel) && git push
cd - && git push
pushd && git push
pushd -n $B && git push
cd $B > /dev/null && git push
cd $B | cat
git --git-dir=$B/.git push
git --work-tree $B status
GIT_DIR=$B/.git git -C $B push
git -c a=b --git-dir $B/.git -C $B push
git --bare -C $B status
cd $B && git --git-dir=.git push
git -C "\$B" push
cd $B/* && ls
cd $TEST_TMP/gone && git push
cd $TEST_TMP/norepo && ls
git -C $TEST_TMP/norepo init
echo cd $B
true && cd $B
x=1 cd $B && git push
EOF
}

@test "call_repo_cwd is where the call starts, whatever its command names (#2697)" {
	_on call_repo_cwd "$A" "cd $B && git -C sub push"
	[ "$status" -eq 0 ] || return 1
	[ "$output" = "$A" ] || return 1
	_on call_repo_cwd "$B/sub" "git -C $A push"
	[ "$output" = "$B/sub" ]
}

@test "call_repo_root and call_repo_enter follow the command's directory; call_repo_enter_cwd does not (#2697)" {
	local p
	_on call_repo_root "$A" "git -C $B/sub status"
	[ "$status" -eq 0 ] || return 1
	[ "$output" = "$B" ] || return 1
	p=$(jq -nc --arg d "$A" --arg c "cd $B/sub && make" '{cwd:$d, tool_input:{command:$c}}')
	run bash -c 'cd "$1" || exit 99; . "$2"; call_repo_enter "$3" && printf "%s|%s" "$PWD" "$CALL_REPO_START_DIR"' _ "$A" "$LIB" "$p"
	[ "$status" -eq 0 ] || return 1
	[ "$output" = "$B/sub|$A" ] || return 1
	run bash -c 'cd "$1" || exit 99; . "$2"; call_repo_enter_cwd "$3" && printf "%s" "$PWD"' _ "$A" "$LIB" "$p"
	[ "$status" -eq 0 ] || return 1
	[ "$output" = "$A" ]
}

@test "call_repo_toplevel is any directory's repo, outside the caller's git environment (#2697)" {
	run bash -c 'cd "$1" || exit 99; . "$2"; export GIT_DIR="$1/.git"; call_repo_toplevel "$3" && echo "GIT_DIR=$GIT_DIR"' _ "$A" "$LIB" "$B/sub"
	[ "$status" -eq 0 ] || return 1
	[ "$output" = "$B"$'\n'"GIT_DIR=$A/.git" ]
}

@test "call_repo_cmd_rest takes off the directory changes, and leaves a command it cannot read as written (#2697)" {
	local line c want got
	while IFS= read -r line; do
		[ -n "$line" ] || continue
		c=${line%%@@*}
		want=${line#*@@}
		got=$(bash -c '. "$1"; call_repo_cmd_rest "$2"' _ "$LIB" "$c")
		[ "$got" = "$want" ] || {
			echo "for: $c"
			echo "got: [$got], want: [$want]"
			return 1
		}
	done <<'EOF'
git -C /r push -u origin HEAD@@git push -u origin HEAD
cd /r && git push@@git push
(cd /r && git push)@@git push)
cd /r && A=1 B="x y" git -C sub -c k=v push@@A=1 B="x y" git push
X=1 git --no-pager -C /r push@@X=1 git push
git --help push@@git --help push
git -C /r --help push@@git --help push
git -C /r --version@@git --version
git -C /r -C sub push@@git push
cd "$X" && git push@@cd "$X" && git push
git -C "$R" push@@git -C "$R" push
echo git -C /r push@@echo git -C /r push
gh pr merge 5@@gh pr merge 5
EOF
}

@test "git's global options are walked as git reads them: the subcommand, or none (#2697)" {
	# One row per form: the command, what call_repo_git_subcommand prints (or
	# - when no subcommand runs), and what call_repo_cmd_rest prints. Every
	# gate that knows a push, a commit or a branch create by how it starts
	# reads the rest, so a `-c k=v` in front no longer hides one.
	local line c rest want_sub want_rest got rc
	while IFS= read -r line; do
		[ -n "$line" ] || continue
		c=${line%%@@*}
		rest=${line#*@@}
		want_sub=${rest%%@@*}
		want_rest=${rest#*@@}
		rc=0
		got=$(bash -c '. "$1"; call_repo_git_subcommand "$2"' _ "$LIB" "$c") || rc=$?
		if [ "$want_sub" = "-" ]; then
			[ "$rc" -eq 1 ] && [ -z "$got" ] || {
				echo "for: $c"
				echo "a subcommand where none runs: rc=$rc [$got]"
				return 1
			}
		else
			[ "$rc" -eq 0 ] && [ "$got" = "$want_sub" ] || {
				echo "for: $c"
				echo "got: rc=$rc [$got], want: [$want_sub]"
				return 1
			}
		fi
		got=$(bash -c '. "$1"; call_repo_cmd_rest "$2"' _ "$LIB" "$c")
		[ "$got" = "$want_rest" ] || {
			echo "for: $c"
			echo "rest: [$got], want: [$want_rest]"
			return 1
		}
	done <<'EOF'
git -c a=b push@@push@@git push
git -C x -c a=b --no-pager push@@push@@git push
git --git-dir=.git --work-tree=. push@@push@@git push
git --git-dir .git push@@push@@git push
git --help push@@-@@git --help push
git -c a=b --version@@-@@git -c a=b --version
git -c a=b push -u origin HEAD@@push -u origin HEAD@@git push -u origin HEAD
git --config-env=x=HOME --config-env y=HOME push@@push@@git push
git --namespace=n --namespace n --attr-source HEAD --attr-source=HEAD push@@push@@git push
git --work-tree . --exec-path=/x --shallow-file f commit -m x@@commit -m x@@git commit -m x
git -p --paginate -P --no-pager --bare --no-replace-objects --no-lazy-fetch push@@push@@git push
git --no-optional-locks --no-advice --literal-pathspecs --no-literal-pathspecs push@@push@@git push
git --glob-pathspecs --noglob-pathspecs --icase-pathspecs checkout -b x@@checkout -b x@@git checkout -b x
git "-c" a=b 'push' origin@@push origin@@git push origin
A=1 git -c a=b switch -c x@@switch -c x@@A=1 git switch -c x
git --frob push@@push@@git push
git -cfoo=bar push@@push@@git push
git -h push@@-@@git -h push
git -v@@-@@git -v
git -c a=b --html-path@@-@@git -c a=b --html-path
git --man-path@@-@@git --man-path
git --info-path@@-@@git --info-path
git --exec-path@@-@@git --exec-path
git --exec-path push@@-@@git --exec-path push
git --list-cmds=main,others@@-@@git --list-cmds=main,others
git -c a=b@@-@@git -c a=b
git@@-@@git
git -C "$R" -c a=b push@@-@@git -C "$R" -c a=b push
echo git -c a=b push@@-@@echo git -c a=b push
gh issue list@@-@@gh issue list
EOF
	# A newline ends git's words: `git -c a=b` then `push` runs no push.
	run bash -c '. "$1"; call_repo_git_subcommand "$2"' _ "$LIB" "git -c a=b"$'\n'"push"
	[ "$status" -eq 1 ] && [ -z "$output" ] || {
		echo "a push across a newline: rc=$status [$output]"
		return 1
	}
	run bash -c '. "$1"; call_repo_git_subcommand "$2"' _ "$LIB" "git"$'\n'"push"
	[ "$status" -eq 1 ] && [ -z "$output" ] || {
		echo "a push after a bare git: rc=$status [$output]"
		return 1
	}
}

@test "cd -P and git -C resolve a symlink before .. as the shell and git do; a plain cd does not (CR #2702)" {
	# A/link -> B/sub. Physically A/link/.. is B; logically it is A.
	ln -s "$B/sub" "$A/link" || return 1
	local line c want
	while IFS= read -r line; do
		[ -n "$line" ] || continue
		c=${line%%@@*}
		want=${line#*@@}
		_on call_repo_dir "$A" "$c"
		[ "$status" -eq 0 ] || return 1
		[ "$output" = "$want" ] || {
			echo "for: $c"
			echo "got: $output, want: $want"
			return 1
		}
	done <<EOF
cd -P $A/link/.. && git push@@$B
cd $A/link/.. && git push@@$A
cd -L $A/link/.. && git push@@$A
cd -LP $A/link/.. && git push@@$B
cd -PL $A/link/.. && git push@@$A
git -C $A/link/.. status@@$B
cd $A && git -C link/.. status@@$B
EOF
}
