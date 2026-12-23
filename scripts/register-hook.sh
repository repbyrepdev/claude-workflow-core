#!/bin/bash
set -euo pipefail
# v0.9.5 (#68 + #69) — register/unregister hooks in ~/.claude/settings.json.
#
# Idempotently writes hook entries into the user-scope settings.json so
# the plugin's hooks/X.sh files actually fire. The plugin can ship a
# hook (and consumers can pull it via `git clone $TAG`), but until that
# hook is referenced in settings.json it never runs. Today every plugin
# version bump that adds a new hook requires hand-editing — fragile,
# drift-prone, and the auto-mode classifier hard-blocks programmatic
# edits (see #72 for classifier-exemption strategy).
#
# Hook discovery (#69 — manifest baked into hooks themselves):
#   # event: <EventName>             — required (first 15 lines of the .sh)
#   # matcher: <pattern>             — optional (PreToolUse etc.)
#   # auto-register: true            — optional sentinel for --all-auto
#   # timeout: / # on-failure:       — optional limits (_lib/hook-limits.sh)
#
# Usage:
#   register-hook.sh <hook-path>...        # register specific hooks
#   register-hook.sh --all-auto-register   # all hooks/*.sh with the sentinel
#   register-hook.sh --unregister <path>   # remove an entry (idempotent)
#   register-hook.sh --check               # parity: settings refs ↔ hook files
#   register-hook.sh --check-permissions   # (#72) classifier-allowlist readiness
#   register-hook.sh --dry-run <args>      # print plan, no settings.json write
#   register-hook.sh --help
#
# Exit codes:
#   0 — registration/check succeeded (or --dry-run shows clean plan)
#   1 — --check found drift (orphan ref or unregistered hook)
#   2 — usage / precondition error
#   3 — settings.json malformed / jq failure / write failure
#
# Classifier note: writing to ~/.claude/settings.json is classifier-
# blocked by default. To authorize autonomous invocation by the agent
# or plugin install/upgrade flows, the operator runs the sibling
# `install-register-hook-permissions.sh` once at machine bootstrap and
# pastes its output into permissions.allow. Then this script runs
# without classifier prompts. Use `--check-permissions` to verify the
# allowlist is in place before relying on autonomous invocation.

DRY_RUN=0
CHECK=0
CHECK_PERMS=0
UNREGISTER=""
ALL_AUTO=0
HOOK_PATHS=()

while [ "$#" -gt 0 ]; do
	case "$1" in
	--dry-run)
		DRY_RUN=1
		shift
		;;
	--check)
		CHECK=1
		shift
		;;
	--check-permissions)
		# Delegates to install-register-hook-permissions.sh (sibling
		# script). #72 sanctioned wrapper path — operators run this
		# once at machine bootstrap to verify ~/.claude/settings.json
		# permissions.allow contains the classifier-exemption patterns
		# that authorize autonomous register-hook.sh invocation.
		CHECK_PERMS=1
		shift
		;;
	--all-auto-register)
		ALL_AUTO=1
		shift
		;;
	--unregister)
		if [ -z "${2:-}" ] || [[ ${2:-} == -* ]]; then
			echo "register-hook.sh: --unregister requires a hook path" >&2
			exit 2
		fi
		UNREGISTER=$2
		shift 2
		;;
	-h | --help)
		awk '
			NR == 1 { next }                              # shebang
			/^set / { next }                              # set -euo pipefail
			/^#/ { in_header = 1; sub(/^# ?/, ""); print; next }
			NF == 0 && in_header { print; next }
			in_header { exit }
		' "$0"
		exit 0
		;;
	-*)
		echo "register-hook.sh: unknown flag '$1'" >&2
		exit 2
		;;
	*)
		HOOK_PATHS+=("$1")
		shift
		;;
	esac
done

# --check-permissions short-circuits before any of register-hook.sh's
# own preconditions (jq, git-repo, settings.json). Operators at machine
# bootstrap legitimately run this from $HOME (no git repo) — the
# delegated installer has its own jq + settings checks with clearer
# diagnostics, so we don't gate on ours first.
if [ "$CHECK_PERMS" = "1" ]; then
	# --check-permissions is an exclusive mode. If callers combine it
	# with action flags or hook paths, those args would be silently
	# discarded by the exec — making a bad invocation look successful
	# even though nothing was registered/unregistered.
	if [ "$DRY_RUN" = "1" ] || [ "$CHECK" = "1" ] || [ "$ALL_AUTO" = "1" ] ||
		[ -n "$UNREGISTER" ] || [ "${#HOOK_PATHS[@]}" -gt 0 ]; then
		echo "register-hook.sh: --check-permissions is exclusive — cannot combine with other flags or paths" >&2
		exit 2
	fi
	installer="$(dirname "$0")/install-register-hook-permissions.sh"
	if [ ! -x "$installer" ]; then
		echo "register-hook.sh: sibling installer not found or not executable: $installer" >&2
		echo "  Reinstall the plugin or check file mode (chmod +x)." >&2
		exit 2
	fi
	exec "$installer" --check
fi

if ! command -v jq >/dev/null 2>&1; then
	echo "register-hook.sh: jq required but not installed" >&2
	exit 2
fi

REPO_ROOT=$(git rev-parse --show-toplevel 2>/dev/null) || {
	echo "register-hook.sh: not in a git repo" >&2
	exit 2
}
# What counts as OURS (#2659): a launcher, a version-pinned cache path, or a ref
# into a directory whose manifest names this plugin (pcr_owned_jq,
# pcr_checkout_refs_json). Never "whatever repo the caller is in": run from a
# CONSUMER, that made the consumer's own hooks/ look like ours, so an unregister
# could delete the consumer's same-basename registration (CR-in-CI #2540). A
# consumer has no plugin manifest, so it cannot pass that test.
SETTINGS="${CLAUDE_SETTINGS_FILE:-$HOME/.claude/settings.json}"

# (#2536, #2659) The launcher + ownership SSOT. REQUIRED: from the plugin's own
# checkout every registration goes through a launcher, and --unregister and
# the stale-matcher prune decide what is "ours" with the lib's one definition;
# without it, the only fallback left would be the checkout path #2659 removed,
# or a destructive edit judged by a local copy that can drift. A broken install
# is refused here, once, instead of behaving differently at each call site.
# Resolved from THIS script's real location (BASH_SOURCE), not $0 — a
# `bash register-hook.sh` invocation or a symlink makes $0 unreliable.
_RH_LIB="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../_lib/plugin-cache-resolve.sh"
if [ ! -r "$_RH_LIB" ]; then
	echo "register-hook.sh: $_RH_LIB is missing — reinstall the plugin" >&2
	exit 2
fi
# shellcheck source=../_lib/plugin-cache-resolve.sh
if ! . "$_RH_LIB"; then
	echo "register-hook.sh: $_RH_LIB failed to load — reinstall the plugin" >&2
	exit 2
fi
# (#2720) What a hook's header says of its limits. A registration without them
# would let the call through when the guard needs a second too long.
_RH_LIMITS="${_RH_LIB%/*}/hook-limits.sh"
if [ ! -r "$_RH_LIMITS" ]; then
	echo "register-hook.sh: $_RH_LIMITS is missing — reinstall the plugin" >&2
	exit 2
fi
# shellcheck source=../_lib/hook-limits.sh
. "$_RH_LIMITS"

# --- Frontmatter parsing ---------------------------------------------

# Reads first 15 lines of $1 and prints `event=X matcher=Y` (matcher
# empty if absent). Returns 1 if event missing.
_parse_frontmatter() {
	local path=$1 event="" matcher=""
	if [ ! -f "$path" ]; then
		echo "register-hook.sh: hook file not found: $path" >&2
		return 1
	fi
	# event and matcher may appear in either order; for each key the
	# first occurrence wins (subsequent duplicates ignored). Strip CR
	# (windows endings) and trailing whitespace so silent-mismatch
	# bugs ('SessionStart\r' or 'SessionStart ') can't happen.
	while IFS= read -r line; do
		line=${line%$'\r'}
		case "$line" in
		'# event:'*)
			[ -z "$event" ] && event=$(printf '%s' "$line" | sed -E 's/^# event:[[:space:]]*//; s/[[:space:]]+$//')
			;;
		'# matcher:'*)
			[ -z "$matcher" ] && matcher=$(printf '%s' "$line" | sed -E 's/^# matcher:[[:space:]]*//; s/[[:space:]]+$//')
			;;
		esac
	done <"$path"
	if [ -z "$event" ]; then
		echo "register-hook.sh: $path has no '# event:' frontmatter line" >&2
		return 1
	fi
	# A hook may pack its matcher into the event line ("PreToolUse Bash").
	# Split on whitespace.
	if [ -z "$matcher" ] && [[ $event =~ [[:space:]] ]]; then
		matcher="${event#* }"
		event="${event%% *}"
	fi
	echo "event=$event"
	echo "matcher=$matcher"
}

# Is the repo we register FROM a checkout of this plugin? Decided by REPO_ROOT's
# own manifest (pcr_is_plugin_checkout), NOT by which copy of this script runs:
# the cache's copy, main's copy run against a worktree, and this copy reached as
# .claude/scripts/register-hook.sh (whose logical `..` is <checkout>/.claude)
# all register the same checkout, and all must get launchers (#2659).
# rc as pcr_is_plugin_checkout (2: its manifest cannot be read).
_is_plugin_checkout() {
	pcr_is_plugin_checkout "$REPO_ROOT"
}

_resolve_hook_command() {
	# The command string baked into settings.json for this hook.
	#
	# (#2536) A version-agnostic launcher re-resolves the newest cache version
	# containing the hook at RUN TIME, so a cache bump plus GC has nothing to
	# dangle; an absolute path pinned to one version 404'd after GC (51 refs
	# once) and silently ran a stale build before it.
	local path=$1
	# Separate `local`: a same-statement `base=${path##*/}` reads the OUTER
	# `path`, not the one being assigned beside it (SC2318).
	local base=${path##*/}
	local launcher rc=0
	_is_plugin_checkout || rc=$?
	if [ "$rc" -ge 2 ]; then
		echo "register-hook.sh: cannot read $REPO_ROOT/.claude-plugin/plugin.json — refusing to guess whether $path is a plugin hook" >&2
		return 3
	fi
	if [ "$rc" -eq 0 ]; then
		# (#2659) A hook of THIS plugin always goes through its launcher, written
		# here when it is missing or stale. Registering "$REPO_ROOT/hooks/<name>.sh"
		# instead made every session on the machine run whatever branch that
		# working copy had checked out — symlink-write-guard, task-queue-track,
		# task-issue-reconcile and next-task-stop-nudge were all registered so.
		if [ "$DRY_RUN" = "1" ]; then
			launcher=$(pcr_ensure_launcher "$base" --plan) || rc=$?
			case "$rc" in
			0) ;;
			1) echo "  [dry-run] would write launcher $launcher" >&2 ;;
			*)
				echo "register-hook.sh: no launcher can be generated for '$base' — refusing to register it" >&2
				return 2
				;;
			esac
		else
			launcher=$(pcr_ensure_launcher "$base") || rc=$?
			case "$rc" in
			0) ;;
			2)
				echo "register-hook.sh: no launcher can be generated for '$base' — refusing to register it" >&2
				return 2
				;;
			*)
				echo "register-hook.sh: could not write the launcher for $base — refusing to register its checkout path instead" >&2
				return 3
				;;
			esac
		fi
		# The launcher runs the newest INSTALLED version that ships the hook, and
		# allows every call while none does — say so now, not on each call's
		# stderr, which Claude Code does not show for a hook that exits 0.
		pcr_newest_complete "$(pcr_cache_root)" "hooks/$base" >/dev/null ||
			echo "register-hook.sh: WARN: no installed plugin version ships hooks/$base yet — its launcher allows every call until a release that contains it reaches $(pcr_cache_root)" >&2
		printf '%s' "$launcher"
		return 0
	fi
	# Not a checkout of this plugin (a consumer's own hook, or a test repo): keep
	# an existing launcher of that basename, else the hook's own path.
	launcher=$(pcr_launcher_path "$base")
	if [ -x "$launcher" ]; then
		printf '%s' "$launcher"
		return 0
	fi
	# Uses $PLUGIN_CACHE_DIR env if set (test mode); otherwise the hook's own
	# path in the repo it was registered from.
	if [ -n "${PLUGIN_CACHE_DIR:-}" ]; then
		echo "$PLUGIN_CACHE_DIR/$path"
	else
		echo "$REPO_ROOT/$path"
	fi
}

# --- Settings.json manipulation ---------------------------------------

# Adds or replaces the matcher-scoped hook entry. Schema follows the
# Claude Code settings.json convention from ~/.claude/settings.json:
#   {"hooks": {"<event>": [{"matcher": "<pat>", "hooks": [{"type":"command", "command":"<abs-path>"}]}]}}
_register_one() {
	local settings_json=$1 event=$2 matcher=$3 command=$4 plugin_hook=${5:-0}
	# Build the new hook object
	local new_hook
	new_hook=$(jq -n --arg cmd "$command" '{type:"command", command:$cmd}')
	# (#2659) A PLUGIN hook whose `# matcher:` changed must not keep its old
	# entry: drop its own registrations under a DIFFERENT matcher in the same
	# event first (pcr_prune_stale_matchers says why), then upsert as before.
	# Never for a consumer's own hook: it may be registered AS the plugin's
	# launcher of the same basename, and pruning then would evict the plugin's
	# entry under its own matcher.
	if [ "$plugin_hook" = "1" ]; then
		settings_json=$(printf '%s' "$settings_json" | pcr_prune_stale_matchers "$event" "$matcher" "$command") || {
			echo "register-hook.sh: pruning stale matchers for $command failed — refusing to write $SETTINGS" >&2
			exit 3
		}
	fi
	# Use jq to upsert: find existing matcher entry, append the hook
	# (de-duplicated by command); if no matcher entry exists, create one.
	printf '%s' "$settings_json" | jq \
		--arg ev "$event" --arg mt "$matcher" --argjson nh "$new_hook" '
		.hooks //= {} |
		.hooks[$ev] //= [] |
		# locate matcher entry by exact matcher string ("" === no matcher)
		(.hooks[$ev] | map(.matcher // "")) as $matchers |
		($matchers | index($mt)) as $idx |
		if $idx == null then
			# Omit "matcher" key when empty — keeps schema consistent
			# with hand-written settings entries that never carry
			# "matcher": "" on events like SessionStart.
			.hooks[$ev] += [(if $mt == "" then {hooks: [$nh]} else {matcher: $mt, hooks: [$nh]} end)]
		else
			.hooks[$ev][$idx].hooks |= (if any(.command == $nh.command) then . else . + [$nh] end)
		end
	'
}

_unregister_one() {
	# Match by hook BASENAME (program token), NOT a resolved command path.
	# _resolve_hook_command may return a different form than the one registered
	# (a launcher now, a pinned or checkout path written before), so a
	# path-equality match would silently no-op (CR-in-CI #2540). Take the
	# program token (a registration may carry args), then its basename, and
	# drop every entry whose basename equals the target AND whose path is
	# PLUGIN-OWNED — one of the three shapes pcr_owned_jq accepts. Basename alone
	# over-matches: an operator's own ~/my-hooks/lint-dispatch.sh would be deleted
	# from the global settings.json by an unregister aimed at ours.
	local settings_json=$1 base=$2 ldir refs
	ldir=$(pcr_launcher_dir)
	refs=$(printf '%s' "$settings_json" | pcr_checkout_refs_json) || {
		echo "register-hook.sh: could not tell which registrations run from a plugin checkout — refusing to unregister" >&2
		exit 3
	}
	printf '%s' "$settings_json" | jq --arg base "$base" --arg ld "$ldir" --argjson refs "$refs" "$(pcr_progtoken_jq)$(pcr_owned_jq)"'
		if (.hooks // {}) == {} then
			.
		else
			.hooks |= with_entries(
				.value |= map(
					# Shape-guard the nested iteration: an entry whose `hooks` is
					# missing/null or not an array must pass through UNCHANGED —
					# `null | map(...)` is a jq error that aborts the WHOLE rewrite
					# (and unregister then silently no-ops). Mirrors the defensive
					# object/has("hooks") check the migrate path uses (CR-in-CI #2540).
					if (type == "object" and (.hooks | type) == "array")
					then .hooks |= map(
						# Drop the entry when its basename is the target AND its
						# path is PLUGIN-OWNED: one of the three shapes `owned`
						# accepts (pcr_owned_jq in the lib lists them).
						# A bare `/hooks/` test is NOT sufficient (CR-in-CI #2540):
						# it matches any third-party layout that happens to use a
						# hooks/ dir — an operator'"'"'s own ~/their-tool/hooks/foo.sh
						# — and this is a DESTRUCTIVE edit to their global
						# settings.json.
						if ((.command // null) | owned($ld; $refs))
						   and ((.command | progbasename) == $base)
						then empty else . end
					)
					else . end
				)
				# Drop only entries we actually emptied; anything without a hooks
				# ARRAY is left alone rather than being pruned as "length 0".
				| .value |= map(select((.hooks | type) != "array" or (.hooks | length > 0)))
			)
		end
	'
}

# --- Main flows -------------------------------------------------------

_load_settings() {
	if [ ! -f "$SETTINGS" ]; then
		# Create with empty hooks object — safer than failing for
		# fresh-machine first-run.
		echo '{"hooks": {}}'
	else
		if ! jq empty "$SETTINGS" 2>/dev/null; then
			echo "register-hook.sh: $SETTINGS is malformed JSON" >&2
			exit 3
		fi
		cat "$SETTINGS"
	fi
}

_write_settings() {
	local new_json=$1
	if [ "$DRY_RUN" = "1" ]; then
		echo "  [dry-run] would write $SETTINGS:" >&2
		printf '%s\n' "$new_json" | jq . >&2
		return 0
	fi
	# Atomic write (tmp + rename) — prevents partial settings.json on
	# crash/SIGKILL mid-write. mkdir -p the parent so fresh-machine
	# first-run actually works (the _load_settings synthesis claim).
	local parent
	parent=$(dirname "$SETTINGS")
	if ! mkdir -p "$parent"; then
		echo "register-hook.sh: failed to create $parent — check permissions" >&2
		exit 3
	fi
	local tmp
	tmp=$(mktemp "$parent/.settings.XXXXXX") || {
		echo "register-hook.sh: cannot create tmp file in $parent — permission denied?" >&2
		exit 3
	}
	# Clean up tmp on any failure path (success after mv leaves nothing to clean).
	trap 'rm -f "$tmp"' EXIT
	if ! printf '%s\n' "$new_json" | jq . >"$tmp"; then
		echo "register-hook.sh: jq failed to format settings — refusing to overwrite $SETTINGS" >&2
		exit 3
	fi
	# Post-write validation: refuse to clobber settings.json with invalid JSON.
	if ! jq empty "$tmp" 2>/dev/null; then
		echo "register-hook.sh: post-write validation failed — refusing to overwrite $SETTINGS" >&2
		exit 3
	fi
	if ! mv "$tmp" "$SETTINGS"; then
		echo "register-hook.sh: mv failed ($tmp → $SETTINGS) — possibly cross-filesystem" >&2
		echo "  If you are invoking this script via the agent and see classifier blocks, run:" >&2
		echo "    $(dirname "$0")/install-register-hook-permissions.sh" >&2
		echo "  to print the one-time allowlist entries the operator adds to settings.json." >&2
		exit 3
	fi
	trap - EXIT
}

# Discover all auto-register hooks if --all-auto-register.
# Full-file scan (SSOT semantic shared with discover-orphan-hooks.sh +
# migrate-settings.sh as of v0.24.0 #150). Hooks with long license/
# provenance headers can push the directive past any line cap.
# Use while-read array build (portable across bash 3.2 + bash 4+); mapfile is bash 4+.
if [ "$ALL_AUTO" = "1" ]; then
	while IFS= read -r h; do
		[ -z "$h" ] && continue
		rel=${h#"$REPO_ROOT/"}
		HOOK_PATHS+=("$rel")
	done < <(
		for f in "$REPO_ROOT"/hooks/*.sh; do
			[ -f "$f" ] || continue
			# Full-file scan (SSOT semantic shared with discover-orphan-hooks.sh
			# + migrate-settings.sh). Hooks with long license/provenance
			# headers can push the directive past any line cap.
			grep -q '^# auto-register: true' "$f" && printf '%s\n' "$f"
		done
	)
fi

# --check mode: bidirectional drift between settings.json refs ↔ hook files
if [ "$CHECK" = "1" ]; then
	settings=$(_load_settings)
	# (#2536) A registration is now EITHER a legacy `…/hooks/<name>.sh` path or a
	# version-agnostic launcher `<launcher-dir>/<name>.sh`. The old pattern
	# required a literal `/hooks/` segment immediately before the filename, which
	# a launcher path does not have — so after the launcher migration --check saw
	# ZERO registrations and reported every auto-register hook as unregistered.
	# Accept both shapes and key on the basename, which is identical either way.
	_check_ld=$(pcr_launcher_dir)
	settings_refs=$(printf '%s' "$settings" | jq -r --arg ld "$_check_ld" "$(pcr_progtoken_jq)"'
		[.hooks // {} | to_entries[] |
		  .value[] | (.hooks // [])[] | .command |
		  select(type == "string") |
		  # Keep only hook refs — a legacy `…/hooks/foo.sh` path OR a
		  # version-agnostic `<launcher-dir>/foo.sh` one — testing the PROGRAM
		  # token (a registration may carry arguments like "… --strict", and the
		  # trailing-$ anchor would otherwise never match, so --check saw zero
		  # registrations for every arg-bearing hook and cried drift).
		  select(progpath | (test("/hooks/[^/]+\\.sh$") or (($ld != "") and startswith($ld + "/"))))
		  # Basename via the shared SSOT (progbasename) — identical for both the
		  # /hooks/ and launcher-dir shapes, and the SAME rule --unregister uses.
		  | progbasename
		] | unique | .[]
	')
	# Hooks on disk with frontmatter — separately track sentinel hooks
	# (those declaring `# auto-register: true`) so the reverse-direction
	# check only flags hooks that SHOULD be registered.
	# Full-file scan: SSOT semantic shared with discover-orphan-hooks.sh
	# + migrate-settings.sh (v0.24.0 #150). Prior head -15 cap could miss
	# directives placed after long license/provenance headers.
	hook_files=""
	sentinel_files=""
	if [ -d "$REPO_ROOT/hooks" ]; then
		for f in "$REPO_ROOT"/hooks/*.sh; do
			[ -f "$f" ] || continue
			bn=$(basename "$f")
			if grep -qE '^# event:' "$f"; then
				hook_files=$(printf '%s\n%s' "${hook_files}" "$bn")
			fi
			if grep -qE '^# auto-register: true' "$f"; then
				sentinel_files=$(printf '%s\n%s' "${sentinel_files}" "$bn")
			fi
		done
		hook_files=$(printf '%s' "$hook_files" | sed '/^$/d' | sort -u || true)
		sentinel_files=$(printf '%s' "$sentinel_files" | sed '/^$/d' | sort -u || true)
	fi
	drift=0
	# Direction 1: orphan refs (settings ref → hook file missing)
	while IFS= read -r r; do
		[ -z "$r" ] && continue
		if [ -z "$hook_files" ] || ! grep -qFx "$r" <<<"$hook_files"; then
			echo "  ✗ settings.json refs hooks/$r but file does not exist" >&2
			drift=1
		fi
	done <<<"$settings_refs"
	# Direction 2: unregistered sentinel hooks (file with auto-register → not in settings)
	while IFS= read -r h; do
		[ -z "$h" ] && continue
		if [ -z "$settings_refs" ] || ! grep -qFx "$h" <<<"$settings_refs"; then
			echo "  ✗ hooks/$h has '# auto-register: true' but is not in settings.json" >&2
			drift=1
		fi
	done <<<"$sentinel_files"
	echo "register-hook.sh: --check complete (drift=$drift)"
	exit "$drift"
fi

# --unregister mode: drop a specific hook from settings
if [ -n "$UNREGISTER" ]; then
	# Pass the BASENAME, not a resolved path — _unregister_one matches on it, so
	# a GC'd launcher no longer makes unregister a silent no-op (CR-in-CI #2540).
	unreg_base=${UNREGISTER##*/}
	settings=$(_load_settings)
	new=$(_unregister_one "$settings" "$unreg_base")
	if [ "$settings" = "$new" ]; then
		echo "  ✓ $UNREGISTER not referenced in $SETTINGS (no-op)"
	else
		_write_settings "$new"
		echo "  ✓ unregistered $UNREGISTER from $SETTINGS"
	fi
	exit 0
fi

# Register mode (default): each HOOK_PATHS entry gets registered
if [ "${#HOOK_PATHS[@]}" -eq 0 ]; then
	echo "register-hook.sh: no hook paths supplied (try --all-auto-register or pass hooks/X.sh)" >&2
	exit 2
fi

settings=$(_load_settings)
limits='{}' commands='[]'
for hook in "${HOOK_PATHS[@]}"; do
	# Normalize to repo-relative if user passed absolute
	rel=${hook#"$REPO_ROOT/"}
	abs="$REPO_ROOT/$rel"
	if [ ! -f "$abs" ]; then
		echo "register-hook.sh: hook file not found: $hook" >&2
		exit 2
	fi
	# Parse frontmatter
	fm=$(_parse_frontmatter "$abs") || exit 2
	event=$(printf '%s' "$fm" | grep '^event=' | sed 's/^event=//')
	matcher=$(printf '%s' "$fm" | grep '^matcher=' | sed 's/^matcher=//')
	command=$(_resolve_hook_command "$rel") || exit $?
	echo "  registering $rel → event=$event matcher=${matcher:-<none>} command=$command"
	_plugin_hook=0
	_is_plugin_checkout && _plugin_hook=1
	settings=$(_register_one "$settings" "$event" "$matcher" "$command" "$_plugin_hook")
	one=$(hook_limits_of "$abs") || exit 2
	limits=$(jq -c --arg n "${rel##*/}" --argjson l "$one" '.[$n] = $l' <<<"$limits") || exit 3
	commands=$(jq -c --arg c "$command" '. + [$c]' <<<"$commands") || exit 3
done
# (#2720) Old registrations too: their limits date from the day they were made.
settings=$(hook_limits_set "$limits" "$commands" <<<"$settings") || {
	echo "register-hook.sh: setting the hooks' limits failed — refusing to write $SETTINGS" >&2
	exit 3
}

_write_settings "$settings"
if [ "$DRY_RUN" != "1" ]; then
	echo "register-hook.sh: ${#HOOK_PATHS[@]} hook(s) registered in $SETTINGS"
fi
exit 0
