#!/usr/bin/env bats
# covers: pre-commit-hooks/bash-safety.sh _lib/bash-safety-check.sh
# audits: hooks/*.sh _lib/*.sh pre-commit-hooks/*.sh scripts/*.sh skills/*.sh
#
# (#2666) Every .sh this plugin ships must pass bash-safety AS A CONSUMER RUNS
# IT. A consumer vendors the scripts under .claude/ and runs the gate from its
# pinned pre-commit clone, and the gate checks every newly ADDED .sh.
#
# Two things hid the failures until a consumer refresh hit them:
#
#   1. This repo's own gate is `--diff-filter=A`, so it checks a file once,
#      when the file is added. Nine of the ten failing scripts predate the
#      plugin's own pre-commit wiring (v0.9.1), and _lib/bats-scope.sh lost
#      its `set -u` in a later MODIFY commit. None was ever checked again
#      here, but every consumer refresh that adds one checks it.
#   2. In a consumer, _lib/canonical-consumer-skip.sh skips a file that is
#      byte-identical to the same file in the pinned clone ("validated
#      upstream"). That only holds while the pin and the vendored files are
#      the same release. The v0.34.307 refresh (consumer PR #1200) vendored
#      the new files while the pin was still v0.34.108, nothing matched, and
#      the commit needed SKIP=bash-safety.
#
# So this suite must not let the skip fire: the pinned clone below is a
# DIFFERENT release from the vendored files (its machinery copies carry an
# extra line), which is the #1200 condition. A pin that matched the vendored
# files would skip every shipped script and this audit would pass vacuously.
#
# The planted canary proves the sweep is live in the fixture: it must be the
# ONLY file the gate reports.

setup() {
	REPO=$(cd "${BATS_TEST_DIRNAME}/../../.." && pwd)
	[ -f "$REPO/pre-commit-hooks/bash-safety.sh" ] || return 1
	TEST_TMP=$(mktemp -d -t bash-safety-audit.XXXXXX) || return 1
}

teardown() {
	cd /tmp 2>/dev/null || true
	if [ -n "${TEST_TMP:-}" ] && [ -d "$TEST_TMP" ] && [[ $TEST_TMP == */bash-safety-audit.* ]]; then
		rm -rf "$TEST_TMP"
	fi
}

# The pinned pre-commit clone, reduced to what the gate loads. Each copied
# script gets one extra comment line, so no vendored file is byte-identical
# to its pinned twin and canonical_consumer_skip has nothing to match.
_stale_pin() {
	local pin="$TEST_TMP/pin" f
	mkdir -p "$pin/.claude-plugin" "$pin/pre-commit-hooks" "$pin/_lib" || return 1
	cp "$REPO/.claude-plugin/plugin.json" "$pin/.claude-plugin/" || return 1
	for f in pre-commit-hooks/bash-safety.sh _lib/bash-safety-check.sh _lib/canonical-consumer-skip.sh; do
		cp "$REPO/$f" "$pin/$f" || return 1
		printf '# pinned release: not the vendored one (#2666)\n' >>"$pin/$f" || return 1
	done
	printf '%s' "$pin"
}

# A consumer repo with every shipped .sh vendored under .claude/ and staged
# as a NEW file, the way a refresh lands them. Prints the number vendored.
_consumer() {
	local c="$TEST_TMP/consumer" p n=0
	mkdir -p "$c" || return 1
	git -C "$c" init -q || return 1
	while IFS= read -r -d '' p; do
		case "$p" in
		hooks/* | _lib/* | pre-commit-hooks/* | scripts/* | skills/*) ;;
		*) continue ;;
		esac
		mkdir -p "$c/.claude/$(dirname "$p")" || return 1
		cp "$REPO/$p" "$c/.claude/$p" || return 1
		n=$((n + 1))
	done < <(git -C "$REPO" ls-files -z -- '*.sh')
	printf '#!/bin/bash\necho canary\n' >"$c/.claude/hooks/zz-bash-safety-canary.sh" || return 1
	git -C "$c" add -A || return 1
	printf '%s' "$n"
}

@test "every shipped .sh passes bash-safety in the consumer layout with a stale pin (#2666)" {
	local pin shipped staged blocks
	pin=$(_stale_pin) || return 1
	shipped=$(_consumer) || return 1
	# An empty or broken ls-files would make this audit vacuous.
	[ "$shipped" -gt 0 ] || return 1
	staged=$(git -C "$TEST_TMP/consumer" diff --cached --name-only --diff-filter=A | grep -c '\.sh$')
	[ "$staged" -eq "$((shipped + 1))" ] || {
		echo "staged $staged new .sh files, expected $shipped shipped + 1 canary"
		return 1
	}
	# Structural proof that the canonical skip cannot fire for the machinery.
	if cmp -s "$pin/_lib/bash-safety-check.sh" "$TEST_TMP/consumer/.claude/_lib/bash-safety-check.sh"; then
		echo "pinned machinery is byte-identical to the vendored copy; the skip would hide it"
		return 1
	fi

	cd "$TEST_TMP/consumer" || return 1
	run "$pin/pre-commit-hooks/bash-safety.sh"

	blocks=$(printf '%s\n' "$output" | grep '^BLOCK: ' | sed 's/ — .*//')
	[ "$blocks" = "BLOCK: .claude/hooks/zz-bash-safety-canary.sh" ] || {
		echo "shipped scripts that fail bash-safety in a consumer:"
		printf '%s\n' "$blocks" | grep -v 'zz-bash-safety-canary'
		return 1
	}
	# The canary alone fails the gate, so the gate's verdict is still live.
	[ "$status" -eq 1 ]
}
