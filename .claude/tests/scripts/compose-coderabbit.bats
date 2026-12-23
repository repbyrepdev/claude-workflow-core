#!/usr/bin/env bats
# covers: scripts/compose-coderabbit.sh
#
# #234 (Wave H): compose .coderabbit.yaml = base [*+ overlay]. Merge semantics
# must be: overlay SCALARS win, overlay ARRAYS append to base, base-only keys
# preserved; no overlay ⇒ base verbatim (comments kept). Fail-closed on yq
# missing / base missing / base-not-a-map / overlay-unparseable.

setup() {
	SCRIPT="${BATS_TEST_DIRNAME}/../../../scripts/compose-coderabbit.sh"
	[ -x "$SCRIPT" ]
	command -v yq >/dev/null
	TMP=$(mktemp -d -t composecr.XXXXXX) || return 1
	BASE="$TMP/base.yaml"
	cat >"$BASE" <<'EOF'
# header comment
language: en-US
reviews:
  profile: assertive
  labeling_instructions:
    - label: area:hooks
    - label: area:infrastructure
  auto_review:
    base_branches:
      - main
EOF
	# #2427: neutralize the _lib per-file enumeration by default so the existing
	# hook-exclusion tests' exact counts aren't perturbed by the REAL plugin _lib
	# dir (resolved via SCRIPT_DIR/../_lib when COMPOSE_CR_LIB_DIR is unset). The
	# dedicated _lib test below overrides this with a fixture dir.
	# #2449: use a real EMPTY dir (not a nonexistent path) — a DECLARED-but-missing
	# canonical dir now fails closed (exit 2); an empty dir yields no enumeration
	# (same net effect: no exclusions) while still existing.
	mkdir -p "$TMP/empty-hooks" "$TMP/empty-lib"
	export COMPOSE_CR_LIB_DIR="$TMP/empty-lib"
	# The consumer's folders default to .claude/hooks and .claude/_lib of the
	# checkout the suite runs in. Those are untracked, so a fresh clone or a
	# worktree has none, and the NOTE about it would land in $output (#2719).
	export COMPOSE_CR_CONSUMER_HOOKS_DIR="$TMP/empty-hooks" COMPOSE_CR_CONSUMER_LIB_DIR="$TMP/empty-lib"
}

teardown() {
	[ -n "${TMP:-}" ] && [ -d "$TMP" ] && [[ $TMP == */composecr.* ]] && rm -rf "$TMP"
	return 0
}

@test "no overlay (+ no hooks dir) → base emitted verbatim (comments preserved) (#234)" {
	# #2254: point the hook-exclusion enumerator at a nonexistent dir so the
	# CR-in-CI mirror-hook injection is skipped — isolating the base-verbatim
	# merge behavior this test covers. (Injection is covered separately below.)
	run env COMPOSE_CR_HOOKS_DIR="$TMP/empty-hooks" "$SCRIPT" --base "$BASE"
	[ "$status" -eq 0 ]
	[[ $output == *"# header comment"* ]] || return 1
	# Byte-identical to base.
	printf '%s\n' "$output" >"$TMP/out.yaml"
	diff "$BASE" "$TMP/out.yaml"
}

@test "overlay scalar WINS over base (#234)" {
	cat >"$TMP/ovl.yaml" <<'EOF'
reviews:
  profile: chill
EOF
	run "$SCRIPT" --base "$BASE" --overlay "$TMP/ovl.yaml"
	[ "$status" -eq 0 ]
	printf '%s\n' "$output" >"$TMP/out.yaml"
	[ "$(yq -r '.reviews.profile' "$TMP/out.yaml")" = "chill" ]
}

@test "overlay arrays APPEND to base arrays (#234)" {
	cat >"$TMP/ovl.yaml" <<'EOF'
reviews:
  labeling_instructions:
    - label: area:coalesce
EOF
	run "$SCRIPT" --base "$BASE" --overlay "$TMP/ovl.yaml"
	[ "$status" -eq 0 ]
	printf '%s\n' "$output" >"$TMP/out.yaml"
	# base 2 + overlay 1 = 3, appended last.
	[ "$(yq -r '.reviews.labeling_instructions | length' "$TMP/out.yaml")" -eq 3 ]
	[ "$(yq -r '.reviews.labeling_instructions[-1].label' "$TMP/out.yaml")" = "area:coalesce" ]
}

@test "base-only keys preserved through merge (#234)" {
	cat >"$TMP/ovl.yaml" <<'EOF'
reviews:
  profile: chill
EOF
	run "$SCRIPT" --base "$BASE" --overlay "$TMP/ovl.yaml"
	[ "$status" -eq 0 ]
	printf '%s\n' "$output" >"$TMP/out.yaml"
	[ "$(yq -r '.language' "$TMP/out.yaml")" = "en-US" ]
	[ "$(yq -r '.reviews.auto_review.base_branches[0]' "$TMP/out.yaml")" = "main" ]
}

@test "--out writes the composed file atomically (#234)" {
	cat >"$TMP/ovl.yaml" <<'EOF'
reviews:
  profile: chill
EOF
	run "$SCRIPT" --base "$BASE" --overlay "$TMP/ovl.yaml" --out "$TMP/.coderabbit.yaml"
	[ "$status" -eq 0 ]
	[ -f "$TMP/.coderabbit.yaml" ]
	[ "$(yq -r '.reviews.profile' "$TMP/.coderabbit.yaml")" = "chill" ]
	# No leftover temp.
	run bash -c "ls $TMP/.coderabbit.yaml.* 2>/dev/null | wc -l | tr -d ' '"
	[ "$output" = "0" ]
}

@test "empty/comment-only overlay (+ no hooks dir) → base verbatim + NOTE (#234)" {
	printf '# only a comment\n' >"$TMP/ovl.yaml"
	# #2254: skip the hook-exclusion injection (see above) to isolate verbatim.
	run env COMPOSE_CR_HOOKS_DIR="$TMP/empty-hooks" "$SCRIPT" --base "$BASE" --overlay "$TMP/ovl.yaml"
	[ "$status" -eq 0 ]
	[[ $output == *"# header comment"* ]] || return 1 # base verbatim
	[[ $output == *"no mapping content"* ]]           # NOTE on stderr (captured by run)
}

@test "missing --base → exit 2 (#234)" {
	run "$SCRIPT" --overlay "$TMP/whatever.yaml"
	[ "$status" -eq 2 ]
	[[ $output == *"--base is required"* ]]
}

@test "nonexistent base path → exit 2 (#234)" {
	run "$SCRIPT" --base "$TMP/nope.yaml"
	[ "$status" -eq 2 ]
	[[ $output == *"base not found"* ]]
}

@test "base that is not a YAML mapping → exit 2 (#234)" {
	printf -- '- just\n- a\n- list\n' >"$TMP/notmap.yaml"
	run "$SCRIPT" --base "$TMP/notmap.yaml"
	[ "$status" -eq 2 ]
	[[ $output == *"not a valid YAML mapping"* ]]
}

@test "unknown arg → exit 2 (#234)" {
	run "$SCRIPT" --base "$BASE" --bogus
	[ "$status" -eq 2 ]
	[[ $output == *"unknown arg"* ]]
}

@test "fail-closed when overlay clobbers a base mapping-key with a scalar (#234 r1)" {
	# silent-failure-hunter r1: `reviews: "x"` would, under `*+`, let the scalar
	# win and silently gut the base reviews map. The type-clobber guard must
	# reject it (exit 2), naming the offending key.
	cat >"$TMP/ovl.yaml" <<'EOF'
reviews: "gut-the-map"
EOF
	run "$SCRIPT" --base "$BASE" --overlay "$TMP/ovl.yaml"
	[ "$status" -eq 2 ]
	[[ $output == *"non-mapping"* ]] || return 1
	[[ $output == *"reviews"* ]]
}

@test "fail-closed on a NESTED clobber (overlay sets reviews.auto_review scalar) (#234 r2)" {
	# CR r2 MAJOR: the guard must catch clobbers at ANY depth, not just the top
	# level. base has reviews.auto_review as a map; overlay scalars it.
	cat >"$TMP/ovl.yaml" <<'EOF'
reviews:
  auto_review: "boom"
EOF
	run "$SCRIPT" --base "$BASE" --overlay "$TMP/ovl.yaml"
	[ "$status" -eq 2 ]
	[[ $output == *"non-mapping"* ]] || return 1
	[[ $output == *"reviews.auto_review"* ]]
}

@test "overlay that only ADDS to a base map (no clobber) is allowed (#234 r1)" {
	# Guard must NOT false-positive: adding a key under reviews keeps it a map.
	cat >"$TMP/ovl.yaml" <<'EOF'
reviews:
  poem: true
EOF
	run "$SCRIPT" --base "$BASE" --overlay "$TMP/ovl.yaml"
	[ "$status" -eq 0 ]
	printf '%s\n' "$output" >"$TMP/out.yaml"
	[ "$(yq -r '.reviews.poem' "$TMP/out.yaml")" = "true" ]
	[ "$(yq -r '.reviews.profile' "$TMP/out.yaml")" = "assertive" ]
}

@test "fail-closed when yq is missing (#234 r1)" {
	# pr-test-analyzer r1: the `command -v yq || exit 2` branch is otherwise
	# untestable (setup requires yq). Run bash with an empty PATH so the yq
	# lookup fails at the first precondition check, before any external tool.
	run env PATH=/var/empty "$(command -v bash)" "$SCRIPT" --base "$BASE"
	[ "$status" -eq 2 ]
	[[ $output == *"yq required"* ]]
}

@test "#2254: canonical hooks → per-file !.claude/hooks exclusions appended" {
	# Fake canonical hooks/ set: 2 plugin hooks. A consumer-authored hook is NOT
	# in this set, so it must NOT be excluded (CR keeps reviewing it).
	mkdir -p "$TMP/hooks"
	printf '#!/bin/bash\n' >"$TMP/hooks/alpha.sh"
	printf '#!/bin/bash\n' >"$TMP/hooks/beta.sh"
	run env COMPOSE_CR_HOOKS_DIR="$TMP/hooks" COMPOSE_CR_CONSUMER_HOOKS_DIR="$TMP/hooks" "$SCRIPT" --base "$BASE" --out "$TMP/.coderabbit.yaml"
	[ "$status" -eq 0 ]
	[ "$(yq -r '.reviews.path_filters[] | select(. == "!.claude/hooks/alpha.sh")' "$TMP/.coderabbit.yaml")" = "!.claude/hooks/alpha.sh" ]
	[ "$(yq -r '.reviews.path_filters[] | select(. == "!.claude/hooks/beta.sh")' "$TMP/.coderabbit.yaml")" = "!.claude/hooks/beta.sh" ]
	# Exactly the canonical set is excluded — $BASE had no path_filters, so a
	# count of 2 proves no extra/leaked entries (a consumer-authored hook not in
	# COMPOSE_CR_HOOKS_DIR is never enumerated, hence never excluded).
	[ "$(yq -r '.reviews.path_filters | length' "$TMP/.coderabbit.yaml")" -eq 2 ]
	# base content survives the injection.
	[ "$(yq -r '.reviews.auto_review.base_branches[0]' "$TMP/.coderabbit.yaml")" = "main" ]
}

@test "#2254: hook-exclusion injection is idempotent (recomposed from base)" {
	mkdir -p "$TMP/hooks"
	printf '#!/bin/bash\n' >"$TMP/hooks/alpha.sh"
	run env COMPOSE_CR_HOOKS_DIR="$TMP/hooks" COMPOSE_CR_CONSUMER_HOOKS_DIR="$TMP/hooks" "$SCRIPT" --base "$BASE" --out "$TMP/.coderabbit.yaml"
	[ "$status" -eq 0 ]
	n1=$(yq -r '[.reviews.path_filters[] | select(. == "!.claude/hooks/alpha.sh")] | length' "$TMP/.coderabbit.yaml")
	run env COMPOSE_CR_HOOKS_DIR="$TMP/hooks" COMPOSE_CR_CONSUMER_HOOKS_DIR="$TMP/hooks" "$SCRIPT" --base "$BASE" --out "$TMP/.coderabbit.yaml"
	[ "$status" -eq 0 ]
	n2=$(yq -r '[.reviews.path_filters[] | select(. == "!.claude/hooks/alpha.sh")] | length' "$TMP/.coderabbit.yaml")
	# Exactly one occurrence each run (not doubled) — result recomputed from base.
	[ "$n1" -eq 1 ]
	[ "$n2" -eq 1 ]
}

@test "#2254: hook exclusions APPEND to a base that already has path_filters" {
	# Production shape: a base WITH a pre-existing path_filters array. Proves the
	# `(existing // []) + new` merge preserves the base entries (a regression to
	# `= new` would silently wipe them and pass the empty-base tests).
	cat >"$TMP/pf-base.yaml" <<'EOF'
reviews:
  path_filters:
    - "!**/*.md"
    - "!LICENSE"
EOF
	mkdir -p "$TMP/hooks"
	printf '#!/bin/bash\n' >"$TMP/hooks/alpha.sh"
	run env COMPOSE_CR_HOOKS_DIR="$TMP/hooks" COMPOSE_CR_CONSUMER_HOOKS_DIR="$TMP/hooks" "$SCRIPT" --base "$TMP/pf-base.yaml" --out "$TMP/.coderabbit.yaml"
	[ "$status" -eq 0 ]
	# Pre-existing filters SURVIVE (appended-to, not replaced).
	[ "$(yq -r '.reviews.path_filters[] | select(. == "!**/*.md")' "$TMP/.coderabbit.yaml")" = "!**/*.md" ]
	[ "$(yq -r '.reviews.path_filters[] | select(. == "!LICENSE")' "$TMP/.coderabbit.yaml")" = "!LICENSE" ]
	# New hook exclusion appended after them; total = 2 existing + 1 hook.
	[ "$(yq -r '.reviews.path_filters[] | select(. == "!.claude/hooks/alpha.sh")' "$TMP/.coderabbit.yaml")" = "!.claude/hooks/alpha.sh" ]
	[ "$(yq -r '.reviews.path_filters | length' "$TMP/.coderabbit.yaml")" -eq 3 ]
}

@test "#2254: existing-but-empty hooks dir → no exclusions appended" {
	mkdir -p "$TMP/emptyhooks"
	run env COMPOSE_CR_HOOKS_DIR="$TMP/emptyhooks" "$SCRIPT" --base "$BASE"
	[ "$status" -eq 0 ]
	# Dir exists but has no *.sh → injection is a no-op, no hook exclusions.
	[[ $output != *"!.claude/hooks/"* ]]
}

@test "#2257: consumer-OVERRIDDEN hook stays reviewed; byte-identical mirror excluded + annotated" {
	# Canonical set alpha+beta. Consumer mirror: alpha byte-identical, beta
	# OVERRIDDEN (differs). Only alpha is excluded; beta stays reviewed —
	# excluding a consumer-authored override would be a CR-in-CI blind spot.
	mkdir -p "$TMP/hooks" "$TMP/consumer-hooks"
	printf '#!/bin/bash\necho canonical\n' >"$TMP/hooks/alpha.sh"
	printf '#!/bin/bash\necho canonical\n' >"$TMP/hooks/beta.sh"
	cp "$TMP/hooks/alpha.sh" "$TMP/consumer-hooks/alpha.sh"
	printf '#!/bin/bash\necho CONSUMER OVERRIDE\n' >"$TMP/consumer-hooks/beta.sh"
	run env COMPOSE_CR_HOOKS_DIR="$TMP/hooks" COMPOSE_CR_CONSUMER_HOOKS_DIR="$TMP/consumer-hooks" \
		"$SCRIPT" --base "$BASE" --out "$TMP/.coderabbit.yaml"
	[ "$status" -eq 0 ]
	[ "$(yq -r '.reviews.path_filters[] | select(. == "!.claude/hooks/alpha.sh")' "$TMP/.coderabbit.yaml")" = "!.claude/hooks/alpha.sh" ]
	[ -z "$(yq -r '.reviews.path_filters[] | select(. == "!.claude/hooks/beta.sh")' "$TMP/.coderabbit.yaml")" ]
	[ "$(yq -r '.reviews.path_filters | length' "$TMP/.coderabbit.yaml")" -eq 1 ]
	# part 2: the appended exclusions are annotated. The comment renders directly
	# under `path_filters:` (above the entries); grep is robust (yq head_comment
	# read-back is finicky). Matches the reworded annotation.
	# #2427: head_comment reworded ("canonical-mirror" — no longer "-hook" since it
	# now covers !.claude/_lib/<name> too).
	grep -q 'canonical-mirror exclusions auto-appended' "$TMP/.coderabbit.yaml"
}

@test "#2257: absent consumer mirror → excluded (byte-identical assumed = prior behavior)" {
	# When the consumer dir lacks the hook entirely, default to excluding (the
	# pre-#2257 behavior) — there is nothing consumer-authored to review.
	mkdir -p "$TMP/hooks" "$TMP/consumer-hooks"
	printf '#!/bin/bash\n' >"$TMP/hooks/alpha.sh"
	run env COMPOSE_CR_HOOKS_DIR="$TMP/hooks" COMPOSE_CR_CONSUMER_HOOKS_DIR="$TMP/consumer-hooks" \
		"$SCRIPT" --base "$BASE" --out "$TMP/.coderabbit.yaml"
	[ "$status" -eq 0 ]
	[ "$(yq -r '.reviews.path_filters[] | select(. == "!.claude/hooks/alpha.sh")' "$TMP/.coderabbit.yaml")" = "!.claude/hooks/alpha.sh" ]
	# exactly one exclusion — pin the count so a stray/duplicate entry can't slip.
	[ "$(yq -r '.reviews.path_filters | length' "$TMP/.coderabbit.yaml")" -eq 1 ]
}

@test "#2257: cmp ERROR (consumer mirror unreadable) → kept REVIEWED + WARNING, not silently excluded" {
	# A consumer mirror path that EXISTS but cmp cannot byte-compare: a directory
	# named like the hook forces `cmp -s file dir` → rc 2 deterministically (no
	# root-bypass concern, unlike chmod 000). The hook must stay REVIEWED (fail
	# safe toward more review, never a blind spot) AND a WARNING must be emitted.
	mkdir -p "$TMP/hooks" "$TMP/consumer-hooks/alpha.sh"
	printf '#!/bin/bash\n' >"$TMP/hooks/alpha.sh"
	run env COMPOSE_CR_HOOKS_DIR="$TMP/hooks" COMPOSE_CR_CONSUMER_HOOKS_DIR="$TMP/consumer-hooks" \
		"$SCRIPT" --base "$BASE" --out "$TMP/.coderabbit.yaml"
	[ "$status" -eq 0 ]
	# kept REVIEWED (NOT excluded)
	[ -z "$(yq -r '.reviews.path_filters[] | select(. == "!.claude/hooks/alpha.sh")' "$TMP/.coderabbit.yaml")" ]
	# WARNING emitted (not silent). #2427: the message now carries the full
	# canonical path (dir-disambiguated for hooks vs _lib), so match loosely.
	[[ $output == *"cmp failed comparing canonical"* ]] || return 1
	[[ $output == *"alpha.sh"* ]]
}

# A consumer with the plugin's hooks alpha and beta and a config that excludes
# them, and an open branch. _compose_in_consumer composes there as a refresh does.
_consumer_repo() {
	mkdir -p "$TMP/hooks" "$TMP/lib"
	printf 'echo alpha\n' >"$TMP/hooks/alpha.sh"
	printf 'echo beta\n' >"$TMP/hooks/beta.sh"
	git init -q -b main "$TMP/repo"
	cd "$TMP/repo" || return 1
	git config user.email t@t
	git config user.name t
	mkdir -p .claude/hooks .claude/_lib
	cp "$TMP/hooks/"*.sh .claude/hooks/
	_compose_in_consumer
	_commit main
	git checkout -qb feat/x
}
_commit() { git add -A && git commit -qm "$1"; }
_compose_in_consumer() {
	env -u COMPOSE_CR_CONSUMER_HOOKS_DIR -u COMPOSE_CR_CONSUMER_LIB_DIR \
		COMPOSE_CR_HOOKS_DIR="$TMP/hooks" COMPOSE_CR_LIB_DIR="$TMP/lib" \
		"$SCRIPT" --base "$BASE" --out .coderabbit.yaml 2>"$TMP/notes" || return 1
	EXCLUDED=$(yq -r '.reviews.path_filters[]' .coderabbit.yaml | tr '\n' ' ')
}

@test "#2725: a plugin file that the branch brings is readable in its pull request and excluded in the next" {
	_consumer_repo
	[ "$EXCLUDED" = "!.claude/hooks/alpha.sh !.claude/hooks/beta.sh " ]
	# A refresh: alpha changed, new.sh and a library are new.
	printf 'echo alpha 2\n' >"$TMP/hooks/alpha.sh"
	printf 'echo new\n' >"$TMP/hooks/new.sh"
	printf 'echo lib\n' >"$TMP/lib/helper.sh"
	cp "$TMP/hooks/"*.sh .claude/hooks/
	cp "$TMP/lib/"*.sh .claude/_lib/
	_compose_in_consumer
	[ "$EXCLUDED" = "!.claude/hooks/alpha.sh !.claude/hooks/beta.sh " ]
	grep -qF ".claude/hooks/new.sh, so CodeRabbit reads it this once" "$TMP/notes"
	grep -qF ".claude/_lib/helper.sh, so CodeRabbit reads it this once" "$TMP/notes"
	[ "$(grep -c 'this once' "$TMP/notes")" = 2 ]
	# The same when the folders are named, with a slash at the end (#2728).
	COMPOSE_CR_HOOKS_DIR="$TMP/hooks" COMPOSE_CR_LIB_DIR="$TMP/lib" COMPOSE_CR_CONSUMER_HOOKS_DIR="$PWD/.claude/hooks/" \
		COMPOSE_CR_CONSUMER_LIB_DIR="$PWD/.claude/_lib/" "$SCRIPT" --base "$BASE" --out "$TMP/named.yaml" 2>/dev/null
	cmp "$TMP/named.yaml" .coderabbit.yaml
	# Committed, it is still this branch that brings them.
	_commit refresh
	_compose_in_consumer
	[ "$EXCLUDED" = "!.claude/hooks/alpha.sh !.claude/hooks/beta.sh " ]
	git diff --quiet
	# The next branch, with nothing new.
	git checkout -q main
	git merge -q feat/x
	git checkout -qb feat/y
	_compose_in_consumer
	[ "$EXCLUDED" = "!.claude/hooks/alpha.sh !.claude/hooks/beta.sh !.claude/hooks/new.sh !.claude/_lib/helper.sh " ]
	run grep -c 'this once' "$TMP/notes"
	[ "$output" = 0 ]
}

@test "#2725: a consumer's own hook that the plugin's copy replaces, or that goes, is readable too" {
	_consumer_repo
	git checkout -q main
	printf 'echo my own beta\n' >.claude/hooks/beta.sh
	_compose_in_consumer
	[ "$EXCLUDED" = "!.claude/hooks/alpha.sh " ]
	_commit own
	git checkout -qB feat/x
	cp "$TMP/hooks/beta.sh" .claude/hooks/
	_compose_in_consumer
	[ "$EXCLUDED" = "!.claude/hooks/alpha.sh " ]
	git rm -qf .claude/hooks/beta.sh
	_compose_in_consumer
	[ "$EXCLUDED" = "!.claude/hooks/alpha.sh " ]
}

@test "#2725: a first config leaves what the branch brings readable: the target excludes nothing" {
	_consumer_repo
	git checkout -q main
	git rm -q --cached .coderabbit.yaml
	mv .coderabbit.yaml "$TMP/"
	_commit "no config"
	git checkout -qB feat/x
	printf 'echo alpha 2\n' >"$TMP/hooks/alpha.sh"
	cp "$TMP/hooks/alpha.sh" .claude/hooks/
	_compose_in_consumer
	[ "$EXCLUDED" = "!.claude/hooks/beta.sh " ]
}

@test "#2725: without its library it stops, and writes no config" {
	mkdir "$TMP/scripts"
	cp "$SCRIPT" "$TMP/scripts/"
	run "$TMP/scripts/compose-coderabbit.sh" --base "$BASE" --out "$TMP/out.yaml"
	[ "$status" -eq 2 ]
	[[ $output == *"_lib/review-base.sh is missing"* ]] || return 1
	[ ! -e "$TMP/out.yaml" ]
}

@test "#2427: canonical _lib → per-file !.claude/_lib exclusions; consumer-overridden _lib stays reviewed" {
	# Canonical _lib set: gamma (byte-identical mirror) + delta (consumer override).
	# #2241: per-file because CR-in-CI drops the !.claude/_lib/** dir-glob.
	mkdir -p "$TMP/lib" "$TMP/consumer-lib"
	printf 'echo gamma\n' >"$TMP/lib/gamma.sh"
	printf 'echo delta\n' >"$TMP/lib/delta.sh"
	cp "$TMP/lib/gamma.sh" "$TMP/consumer-lib/gamma.sh"            # byte-identical → excluded
	printf 'echo delta OVERRIDDEN\n' >"$TMP/consumer-lib/delta.sh" # differs → reviewed
	# Neutralize hooks so the count isolates the _lib enumeration.
	run env COMPOSE_CR_HOOKS_DIR="$TMP/empty-hooks" COMPOSE_CR_LIB_DIR="$TMP/lib" COMPOSE_CR_CONSUMER_LIB_DIR="$TMP/consumer-lib" \
		"$SCRIPT" --base "$BASE" --out "$TMP/.coderabbit.yaml"
	[ "$status" -eq 0 ]
	# byte-identical mirror → excluded per-file.
	[ "$(yq -r '.reviews.path_filters[] | select(. == "!.claude/_lib/gamma.sh")' "$TMP/.coderabbit.yaml")" = "!.claude/_lib/gamma.sh" ]
	# consumer-overridden → NOT excluded (stays reviewed).
	[ -z "$(yq -r '.reviews.path_filters[] | select(. == "!.claude/_lib/delta.sh")' "$TMP/.coderabbit.yaml")" ]
	# exactly the one byte-identical _lib mirror excluded ($BASE had no path_filters).
	[ "$(yq -r '.reviews.path_filters | length' "$TMP/.coderabbit.yaml")" -eq 1 ]
}

@test "#2427: BOTH canonical hooks AND _lib populated → exclusions from both, joined (the _all_excl accumulation path)" {
	# The realistic consumer shape: byte-identical hook mirrors AND _lib mirrors
	# coexist. Every other test populates only ONE of the two canonical dirs, so
	# the script's _all_excl accumulation+join (hooks list + _lib list → one yq
	# append) is never exercised with both halves non-empty. A regression in the
	# join (dropped newline merging two entries, one list clobbering the other,
	# wrong ordering) would pass every single-dir test. This locks both lists.
	mkdir -p "$TMP/hooks" "$TMP/consumer-hooks" "$TMP/lib" "$TMP/consumer-lib"
	printf '#!/bin/bash\n' >"$TMP/hooks/alpha.sh"
	printf 'echo gamma\n' >"$TMP/lib/gamma.sh"
	cp "$TMP/hooks/alpha.sh" "$TMP/consumer-hooks/alpha.sh" # byte-identical → excluded
	cp "$TMP/lib/gamma.sh" "$TMP/consumer-lib/gamma.sh"     # byte-identical → excluded
	run env COMPOSE_CR_HOOKS_DIR="$TMP/hooks" COMPOSE_CR_CONSUMER_HOOKS_DIR="$TMP/consumer-hooks" \
		COMPOSE_CR_LIB_DIR="$TMP/lib" COMPOSE_CR_CONSUMER_LIB_DIR="$TMP/consumer-lib" \
		"$SCRIPT" --base "$BASE" --out "$TMP/.coderabbit.yaml"
	[ "$status" -eq 0 ]
	# BOTH the hook AND the _lib mirror exclusions are present.
	[ "$(yq -r '.reviews.path_filters[] | select(. == "!.claude/hooks/alpha.sh")' "$TMP/.coderabbit.yaml")" = "!.claude/hooks/alpha.sh" ]
	[ "$(yq -r '.reviews.path_filters[] | select(. == "!.claude/_lib/gamma.sh")' "$TMP/.coderabbit.yaml")" = "!.claude/_lib/gamma.sh" ]
	# exactly two exclusions, no dropped/merged/duplicated entry ($BASE had none).
	[ "$(yq -r '.reviews.path_filters | length' "$TMP/.coderabbit.yaml")" -eq 2 ]
}

@test "#2449: declared canonical HOOKS dir that is MISSING aborts (exit 2) — fail-closed, no silent skip" {
	# Project guideline (propagation scripts): a DECLARED (non-empty) SSOT input
	# that is missing must ABORT (exit 2), never silently skip — a silent skip is
	# a coverage hole that disables the consumer drift gate. An explicitly-set
	# COMPOSE_CR_HOOKS_DIR pointing at a nonexistent dir is "declared but missing".
	run env COMPOSE_CR_HOOKS_DIR="$TMP/genuinely-absent-hooks" "$SCRIPT" --base "$BASE"
	[ "$status" -eq 2 ]
	[[ $output == *"canonical hooks dir is missing"* ]]
}

@test "#2449: declared canonical _LIB dir that is MISSING aborts (exit 2) — fail-closed" {
	# Same guideline for the _lib mirror. Neutralize hooks with the empty dir so
	# the abort is unambiguously the _lib check.
	run env COMPOSE_CR_HOOKS_DIR="$TMP/empty-hooks" COMPOSE_CR_LIB_DIR="$TMP/genuinely-absent-lib" "$SCRIPT" --base "$BASE"
	[ "$status" -eq 2 ]
	[[ $output == *"canonical _lib dir is missing"* ]]
}

@test "#2708: an overlay's path_filters under auto_review are emitted at reviews.path_filters" {
	# CodeRabbit reads reviews.path_filters only; under reviews.auto_review
	# the key is unrecognized and the filters are ignored. An overlay written
	# for the old location must keep its filters, after the base's.
	cat >"$TMP/pf-base.yaml" <<'EOF'
reviews:
  path_filters:
    - "!**/*.md"
  auto_review:
    enabled: true
EOF
	cat >"$TMP/pf-overlay.yaml" <<'EOF'
reviews:
  auto_review:
    path_filters:
      - "!vendor/**"
      - "!dist/**"
EOF
	mkdir -p "$TMP/emptyhooks"
	run env COMPOSE_CR_HOOKS_DIR="$TMP/emptyhooks" "$SCRIPT" --base "$TMP/pf-base.yaml" --overlay "$TMP/pf-overlay.yaml" --out "$TMP/.coderabbit.yaml"
	[ "$status" -eq 0 ] || {
		echo "compose failed: $output"
		return 1
	}
	case "$output" in
	*"reviews.auto_review.path_filters is not a CodeRabbit key"*) ;;
	*)
		echo "the move was not reported: $output"
		return 1
		;;
	esac
	[ "$(yq -r '.reviews.path_filters | join(",")' "$TMP/.coderabbit.yaml")" = '!**/*.md,!vendor/**,!dist/**' ] || {
		echo "path_filters: $(yq -r '.reviews.path_filters' "$TMP/.coderabbit.yaml")"
		return 1
	}
	[ "$(yq -r '.reviews.auto_review | has("path_filters")' "$TMP/.coderabbit.yaml")" = false ] || return 1
	[ "$(yq -r '.reviews.auto_review.enabled' "$TMP/.coderabbit.yaml")" = true ] || return 1
}

@test "#2708: path_filters under auto_review that are not a list of strings fail the compose closed" {
	cat >"$TMP/pf-overlay.yaml" <<'EOF'
reviews:
  auto_review:
    path_filters: "src/**"
EOF
	mkdir -p "$TMP/emptyhooks"
	run env COMPOSE_CR_HOOKS_DIR="$TMP/emptyhooks" "$SCRIPT" --base "$BASE" --overlay "$TMP/pf-overlay.yaml" --out "$TMP/.coderabbit.yaml"
	[ "$status" -eq 2 ] || {
		echo "a non-list old-location path_filters gave $status: $output"
		return 1
	}
	[ ! -e "$TMP/.coderabbit.yaml" ] || return 1
}

# _includes <file> — the include patterns (no leading "!") in its path_filters.
_includes() {
	yq -r '[(.reviews.path_filters, .reviews.auto_review.path_filters) | select(tag == "!!seq") | .[] | select(tag == "!!str") | select(test("^!") | not)] | join(" ")' "$1"
}

@test "#2708: the repo's base and composed config hold no include pattern" {
	# Any include turns path_filters into an allowlist; beside !**/*.md, four
	# of them turned CodeRabbit's review off for this repository.
	local root="${BATS_TEST_DIRNAME}/../../.."
	local f inc
	for f in .coderabbit.base.yaml .coderabbit.yaml; do
		inc=$(_includes "$root/$f") || return 1
		[ -z "$inc" ] || {
			echo "$f has include pattern(s): $inc"
			return 1
		}
	done
	[ "$(yq -r '.reviews.path_filters | length' "$root/.coderabbit.yaml")" -gt 0 ] || return 1
}

@test "#2708: compose refuses an include pattern in the base" {
	cat >"$TMP/inc-base.yaml" <<'EOF'
reviews:
  path_filters:
    - "!LICENSE"
    - "src/**"
EOF
	mkdir -p "$TMP/emptyhooks"
	run env COMPOSE_CR_HOOKS_DIR="$TMP/emptyhooks" "$SCRIPT" --base "$TMP/inc-base.yaml" --out "$TMP/.coderabbit.yaml"
	[ "$status" -eq 2 ] || {
		echo "a base include gave $status: $output"
		return 1
	}
	case "$output" in
	*'include pattern(s) in path_filters: ["src/**"]'*allowlist*) ;;
	*)
		echo "the refusal did not name the include and the rule: $output"
		return 1
		;;
	esac
	[ ! -e "$TMP/.coderabbit.yaml" ] || return 1
}

@test "#2708: compose refuses an overlay include without the opt-in, at either location" {
	mkdir -p "$TMP/emptyhooks"
	local loc
	for loc in new old; do
		if [ "$loc" = new ]; then
			printf 'reviews:\n  path_filters:\n    - "src/**"\n' >"$TMP/inc-overlay.yaml"
		else
			printf 'reviews:\n  auto_review:\n    path_filters:\n      - "src/**"\n' >"$TMP/inc-overlay.yaml"
		fi
		run env COMPOSE_CR_HOOKS_DIR="$TMP/emptyhooks" "$SCRIPT" --base "$BASE" --overlay "$TMP/inc-overlay.yaml" --out "$TMP/.coderabbit.yaml"
		[ "$status" -eq 2 ] || {
			echo "an overlay include ($loc location) gave $status: $output"
			return 1
		}
		case "$output" in
		*"x-allowlist-intended: true"*) ;;
		*)
			echo "the refusal did not name the opt-in: $output"
			return 1
			;;
		esac
		[ ! -e "$TMP/.coderabbit.yaml" ] || return 1
	done
}

@test "#2708: x-allowlist-intended lets an overlay add an include, and is dropped" {
	cat >"$TMP/inc-overlay.yaml" <<'EOF'
x-allowlist-intended: true
reviews:
  path_filters:
    - "src/**"
EOF
	mkdir -p "$TMP/emptyhooks"
	run env COMPOSE_CR_HOOKS_DIR="$TMP/emptyhooks" "$SCRIPT" --base "$BASE" --overlay "$TMP/inc-overlay.yaml" --out "$TMP/.coderabbit.yaml"
	[ "$status" -eq 0 ] || {
		echo "an opted-in overlay include gave $status: $output"
		return 1
	}
	[ "$(_includes "$TMP/.coderabbit.yaml")" = "src/**" ] || return 1
	[ "$(yq -r 'has("x-allowlist-intended")' "$TMP/.coderabbit.yaml")" = false ] || {
		echo "the opt-in key reached CodeRabbit's file: $(cat "$TMP/.coderabbit.yaml")"
		return 1
	}
}

@test "#2709: an empty include pattern in the base is refused" {
	# "" has no leading "!", so it is an include; joined text hid it.
	printf 'reviews:\n  path_filters:\n    - "!LICENSE"\n    - ""\n' >"$TMP/inc-base.yaml"
	mkdir -p "$TMP/emptyhooks"
	run env COMPOSE_CR_HOOKS_DIR="$TMP/emptyhooks" "$SCRIPT" --base "$TMP/inc-base.yaml" --out "$TMP/.coderabbit.yaml"
	[ "$status" -eq 2 ] || {
		echo "an empty base include gave $status: $output"
		return 1
	}
	case "$output" in
	*'1 include pattern(s) in path_filters: [""]'*) ;;
	*)
		echo "the refusal did not show the empty pattern: $output"
		return 1
		;;
	esac
	[ ! -e "$TMP/.coderabbit.yaml" ] || return 1
}

@test "#2709: an empty include pattern in an overlay is refused without the opt-in, at either location" {
	mkdir -p "$TMP/emptyhooks"
	local loc
	for loc in new old; do
		if [ "$loc" = new ]; then
			printf 'reviews:\n  path_filters:\n    - ""\n' >"$TMP/inc-overlay.yaml"
		else
			printf 'reviews:\n  auto_review:\n    path_filters:\n      - ""\n' >"$TMP/inc-overlay.yaml"
		fi
		run env COMPOSE_CR_HOOKS_DIR="$TMP/emptyhooks" "$SCRIPT" --base "$BASE" --overlay "$TMP/inc-overlay.yaml" --out "$TMP/.coderabbit.yaml"
		[ "$status" -eq 2 ] || {
			echo "an empty overlay include ($loc location) gave $status: $output"
			return 1
		}
		case "$output" in
		*'has 1 include pattern(s) in path_filters: [""]'*) ;;
		*)
			echo "the refusal ($loc location) does not list the empty include: $output"
			return 1
			;;
		esac
		case "$output" in
		*"x-allowlist-intended: true"*) ;;
		*)
			echo "the refusal ($loc location) does not name the opt-in: $output"
			return 1
			;;
		esac
		[ ! -e "$TMP/.coderabbit.yaml" ] || return 1
	done
}
