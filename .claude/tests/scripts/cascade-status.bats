#!/usr/bin/env bats
# covers: scripts/cascade-status.sh

setup() {
	REPO_ROOT=$(cd "${BATS_TEST_DIRNAME}/../../.." 2>&1 && pwd) || {
		echo "FATAL: cd failed: $REPO_ROOT" >&2
		return 1
	}
	SCRIPT="${REPO_ROOT}/scripts/cascade-status.sh"
	TEST_TMP=$(mktemp -d -t cstatus.XXXXXX) || {
		echo "FATAL: mktemp failed" >&2
		return 1
	}

	(
		set -e
		PLUGIN="$TEST_TMP/plugin"
		mkdir -p "$PLUGIN/scripts" "$PLUGIN/.github" "$PLUGIN/.claude-plugin"
		cp "$SCRIPT" "$PLUGIN/scripts/cascade-status.sh"
		chmod +x "$PLUGIN/scripts/cascade-status.sh"
		# (#2708) the one reader of a consumer's pin.
		mkdir -p "$PLUGIN/_lib"
		cp "$REPO_ROOT/_lib/resolve-plugin-pin.sh" "$PLUGIN/_lib/resolve-plugin-pin.sh"

		cat >"$PLUGIN/.claude-plugin/plugin.json" <<'JSON'
{"name":"test","version":"2.0.0"}
JSON
		cat >"$PLUGIN/.github/consumers.yml" <<'YAML'
schema_version: 1
consumers:
  - name: alpha
    repo: org/alpha
    local_path: /tmp/alpha
    overrides_file: .claude/local-overrides.yml
    bootstrap_date: 2026-01-15
    contact: "@dev"
    notes: "behind"
  - name: beta
    repo: org/beta
    local_path: /tmp/beta
    overrides_file: .claude/local-overrides.yml
    bootstrap_date: 2026-02-20
    contact: "@dev"
    notes: "current"
YAML
		# Stub gh — emit empty JSON array for issue list calls so the
		# downstream `| jq -r '.[0].number // empty'` parses cleanly.
		mkdir -p "$TEST_TMP/bin"
		cat >"$TEST_TMP/bin/gh" <<'GHSCRIPT'
#!/usr/bin/env bash
case "$1" in
  api)
    # (#2708) a consumer's .pre-commit-config.yaml on its default branch;
    # GH_STUB_PIN_<repo>=<X.Y.Z>|missing scripts it.
    target=""
    for a in "$@"; do
      case "$a" in repos/*) target=$a ;; esac
    done
    r=${target#repos/}
    r=${r%/contents/*}
    pin=$(printenv "GH_STUB_PIN_$(printf '%s' "$r" | tr '/-' '__')" 2>/dev/null || echo "")
    case "$pin" in
      "" | missing) echo "gh: Not Found (HTTP 404)" >&2; exit 1 ;;
      *) printf 'repos:\n  - repo: https://github.com/repbyrepdev/claude-workflow-core\n    rev: v%s\n' "$pin" ;;
    esac
    exit 0
    ;;
  issue)
    case "$2" in
      list) printf '[]\n'; exit 0 ;;
    esac
    ;;
esac
exit 0
GHSCRIPT
		chmod +x "$TEST_TMP/bin/gh"
	) || {
		echo "FATAL: fixture init failed" >&2
		return 1
	}
	export PATH="$TEST_TMP/bin:$PATH"
	# (#2708) Each consumer's real pin, as its default branch has it.
	export GH_STUB_PIN_org_alpha=1.0.0
	export GH_STUB_PIN_org_beta=2.0.0
}

teardown() {
	# shellcheck disable=SC2164
	cd /tmp 2>/dev/null || cd "${BATS_TEST_DIRNAME:-/}" 2>/dev/null || true
	if [ -n "${TEST_TMP:-}" ] && [ -d "$TEST_TMP" ] && [[ $TEST_TMP == */cstatus.* ]]; then
		rm -rf "$TEST_TMP"
	fi
}

@test "--help emits usage" {
	run "$SCRIPT" --help
	[ "$status" -eq 0 ]
	[[ $output == *"cascade-status snapshot"* ]]
}

@test "--help does not leak loader frontmatter" {
	run "$SCRIPT" --help
	[ "$status" -eq 0 ]
	[[ $output != *"event: none"* ]] || return 1
	[[ $output != *"auto-register: false"* ]]
}

@test "--quiet --json mutex exits 2" {
	cd "$TEST_TMP/plugin" || return 1
	run scripts/cascade-status.sh --quiet --json
	[ "$status" -eq 2 ]
	[[ $output == *"mutually exclusive"* ]]
}

@test "text default lists both consumers + counts behind" {
	cd "$TEST_TMP/plugin" || return 1
	run scripts/cascade-status.sh
	[ "$status" -eq 0 ]
	[[ $output == *"alpha"* ]] || return 1
	[[ $output == *"beta"* ]] || return 1
	[[ $output == *"1 consumer(s) behind"* ]]
}

@test "--json emits valid array with is_behind flags" {
	cd "$TEST_TMP/plugin" || return 1
	run scripts/cascade-status.sh --json
	[ "$status" -eq 0 ]
	echo "$output" | jq -e 'type == "array"'
	echo "$output" | jq -e 'length == 2'
	echo "$output" | jq -e '.[] | select(.name == "alpha") | .is_behind == true'
	echo "$output" | jq -e '.[] | select(.name == "beta") | .is_behind == false'
}

@test "--quiet exits 1 when consumers behind + emits stderr summary" {
	cd "$TEST_TMP/plugin" || return 1
	run scripts/cascade-status.sh --quiet
	[ "$status" -eq 1 ]
	[[ $output == *"behind plugin v2.0.0"* ]]
}

@test "--quiet exits 0 + silent when all current" {
	cd "$TEST_TMP/plugin" || return 1
	cat >.github/consumers.yml <<'YAML'
schema_version: 1
consumers:
  - name: alpha
    repo: org/alpha
    local_path: /tmp/alpha
    overrides_file: .claude/local-overrides.yml
    bootstrap_date: 2026-01-15
    contact: "@dev"
    notes: "current"
YAML
	run env GH_STUB_PIN_org_alpha=2.0.0 scripts/cascade-status.sh --quiet
	[ "$status" -eq 0 ]
	[ -z "$output" ]
}

@test "missing plugin.json exits 2" {
	cd "$TEST_TMP/plugin" || return 1
	rm .claude-plugin/plugin.json
	run scripts/cascade-status.sh
	[ "$status" -eq 2 ]
	[[ $output == *"plugin.json missing"* ]]
}

@test "schema_version mismatch exits 2" {
	cd "$TEST_TMP/plugin" || return 1
	cat >.github/consumers.yml <<'YAML'
schema_version: 99
consumers:
  - name: alpha
    repo: org/alpha
    local_path: /tmp/alpha
    overrides_file: .claude/local-overrides.yml
    bootstrap_date: 2026-01-15
    contact: "@dev"
    notes: "first"
YAML
	run scripts/cascade-status.sh
	[ "$status" -eq 2 ]
	[[ $output == *"schema_version=99"* ]]
}

@test "zero consumers yields clean empty snapshot, not exit 2" {
	cd "$TEST_TMP/plugin" || return 1
	cat >.github/consumers.yml <<'YAML'
schema_version: 1
consumers:
YAML
	# r2 silent-failure-hunter LOW: empty registry is operationally valid.
	run scripts/cascade-status.sh
	[ "$status" -eq 0 ]
	[[ $output == *"no consumers registered"* ]] || return 1

	run scripts/cascade-status.sh --json
	[ "$status" -eq 0 ]
	echo "$output" | jq -e 'type == "array" and length == 0'

	run scripts/cascade-status.sh --quiet
	[ "$status" -eq 0 ]
}

# ---- the consumer's real pin (#2708) -------------------------------------------

@test "#2708: a consumer's pin is read from its default branch, not consumers.yml" {
	cd "$TEST_TMP/plugin" || return 1
	run env GH_STUB_PIN_org_alpha=1.5.0 scripts/cascade-status.sh --json
	[ "$status" -eq 0 ] || return 1
	[ "$(jq -r '.[] | select(.name == "alpha") | .pinned' <<<"$output")" = "1.5.0" ] || {
		echo "alpha's pin is not the one on its default branch: $output"
		return 1
	}
	[ "$(jq -r '.[] | select(.name == "beta") | .is_behind' <<<"$output")" = "false" ] || {
		echo "beta, pinned at the current version, reads as behind: $output"
		return 1
	}
}

@test "#2708: an unreadable pin is '?' and a detection failure, not a guess" {
	cd "$TEST_TMP/plugin" || return 1
	run env GH_STUB_PIN_org_alpha=missing scripts/cascade-status.sh --quiet
	[ "$status" -eq 1 ] || return 1
	case "$output" in
	*"alpha (org/alpha) — pin unknown"*) ;;
	*)
		echo "the unknown pin is not reported: $output"
		return 1
		;;
	esac
	case "$output" in
	*"detection failures"*) ;;
	*)
		echo "the unknown pin is not counted as a detection failure: $output"
		return 1
		;;
	esac
}

@test "#2709: an unknown pin is not counted behind and starts no issue query" {
	cd "$TEST_TMP/plugin" || return 1
	run bash -c 'GH_STUB_PIN_org_alpha=missing GH_STUB_PIN_org_beta=2.0.0 scripts/cascade-status.sh --json 2>/dev/null'
	[ "$status" -eq 0 ] || return 1
	[ "$(jq -r '.[] | select(.name == "alpha") | .is_behind' <<<"$output")" = "false" ] || {
		echo "an unknown pin was counted behind: $output"
		return 1
	}
	run bash -c 'GH_STUB_PIN_org_alpha=missing GH_STUB_PIN_org_beta=2.0.0 scripts/cascade-status.sh 2>/dev/null'
	case "$output" in
	*"? (pin unknown)"*) ;;
	*)
		echo "the text output does not show the unknown pin as unknown: $output"
		return 1
		;;
	esac
	case "$output" in
	*"0 consumer(s) behind."*) ;;
	*)
		echo "the unknown pin was counted behind: $output"
		return 1
		;;
	esac
}
