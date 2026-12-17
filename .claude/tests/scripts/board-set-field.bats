#!/usr/bin/env bats
# covers: scripts/board/set-field.sh
#
# scripts/board/set-field.sh: argument checks, and the #2690 regression. The
# live GraphQL mutation is out of scope here (it needs the real board); what
# broke it is checked directly: gh api's -F turns an all-digit value into an
# Int, and the board's Done option ID is all digits, so GitHub refused the
# move ("Could not coerce value ... to String"). The IDs must go with -f.

setup() {
	SCRIPT="${BATS_TEST_DIRNAME}/../../../scripts/board/set-field.sh"
	[ -f "$SCRIPT" ]
}

@test "board/set-field rejects missing args" {
	run bash "$SCRIPT"
	[ "$status" -ne 0 ]
}

@test "board/set-field rejects a non-numeric issue" {
	run bash "$SCRIPT" abc Status Done
	[ "$status" -ne 0 ]
	[[ $output == *"numeric"* ]] || return 1
}

@test "board/set-field passes every ID to gh api as a string (-f), never -F (#2690)" {
	# The mutation's variables: project, item, field and option.
	run grep -cE -- '-f "(project|item|field|option)=' "$SCRIPT"
	[ "$output" -ge 1 ]
	for v in project item field option; do
		grep -qE -- "-f \"$v=" "$SCRIPT" || {
			echo "$v is not passed with -f"
			return 1
		}
	done
	run grep -cE -- '-F "(project|item|field|option)=' "$SCRIPT"
	[ "$output" = 0 ]
}
