#!/usr/bin/env bash
set -u
# NB: sourced lib → `set -u` (nounset) ONLY, intentionally NOT `set -euo
# pipefail`. -e/-o pipefail would mutate the CALLERS' errexit. Matches the
# sourced-lib convention of _lib/cr-phase2-coverage.sh.
#
# v0.34.122 (#2536): SSOT for resolving the plugin cache, and for the
# VERSION-AGNOSTIC hook-launcher layout that replaces version-pinned absolute
# paths in the operator's global settings.json.
#
# THE BUG THIS KILLS
#   register-hook.sh + hooks/install-hooks.sh both baked an ABSOLUTE,
#   version-pinned path into ~/.claude/settings.json
#   (.../claude-workflow-core/0.34.83/hooks/foo.sh). When the cache advanced
#   and GC pruned the old version dir, all 58 registered hooks 404'd — and
#   before that they silently ran a stale copy. Observed live on 2026-08-22:
#   58 refs pinned to 0.34.108 while the repo was 0.34.121, which is what made
#   the phase-1 guard execute a build predating its own escape hatches (#2531).
#
# WHY NOT ${CLAUDE_PLUGIN_ROOT}
#   It is NOT expanded in settings.json — it HARD-THROWS. Verified in the
#   Claude Code 2.1.239 binary, whose own error text reads: "This variable is
#   only available in hooks defined in a plugin's hooks/hooks.json file, not in
#   settings.json." It works only in a plugin manifest, never here.
#
# WHY NOT A BARE `current` SYMLINK
#   It still dangles. GC prunes version DIRS; a symlink pointing into a pruned
#   dir survives as a broken link, and because the self-healer would itself be
#   registered THROUGH that symlink, the healer could never run to repair it.
#   That is the bootstrap paradox that sank the reverted first attempt.
#
# THE MECHANISM
#   A stable launcher dir OUTSIDE the versioned cache holds one tiny forwarder
#   per hook. Each forwarder re-resolves, AT RUN TIME, the newest cache version
#   that actually contains ITS OWN hook file, then execs it. Nothing is pinned,
#   so nothing can dangle; a `/reload` "feeds everywhere" with no migration. A
#   half-populated new version cannot break a hook it does not yet ship —
#   resolution simply falls back to the newest version that has it.

# Root of the versioned plugin cache. Env override exists for tests.
# SSOT NOTE: the generated launcher (pcr_launcher_body, line ~141) is standalone
# — it cannot source this lib — so it MUST repeat this exact default. The two
# literals are drift-guarded by cache-root-default-parity.bats, which greps both
# and asserts equality (CR-in-CI #2540). Change one → change the other.
pcr_cache_root() {
	printf '%s' "${PLUGIN_CACHE_ROOT:-$HOME/.claude/plugins/cache/claude-workflow-core/claude-workflow-core}"
}

# Stable, version-agnostic launcher dir. Deliberately OUTSIDE the plugin cache:
# Claude Code owns the cache and may prune or repopulate it wholesale, and
# anything we write inside it is subject to that GC. This path is ours.
pcr_launcher_dir() {
	printf '%s' "${PLUGIN_LAUNCHER_DIR:-$HOME/.claude/plugin-hooks/claude-workflow-core}"
}

# pcr_progtoken_jq — ONE SSOT for the jq that splits a hook COMMAND string into
# its program token, its argument tail, and the program basename. Reused by
# install-hook-launchers.sh (the migrate probe + rewrite) AND register-hook.sh
# (--check's settings_refs + --unregister), so the rule can NEVER diverge across
# the three sites (CR-in-CI #2540 — it had drifted into three inconsistent
# copies). Echo it and inject with `jq "$(pcr_progtoken_jq)" '…use progtoken…'`.
#
#   progtoken   — first whitespace-delimited token AFTER the first `/hooks/`
#                 segment (or the whole first token when there is no `/hooks/`).
#   progargs    — the verbatim remainder after that token.
#   progbasename— progtoken reduced to its final path component; this is the
#                 launcher-dir-agnostic key both a `…/hooks/foo.sh` and a
#                 `<launcher-dir>/foo.sh` registration share.
#
# `_tail` splits on the FIRST `/hooks/`, not the last (`.[1:] | join`), so an
# argument that itself contains `/hooks/` (e.g. `--path /x/hooks/y`) is preserved
# rather than truncated to its tail.
pcr_progtoken_jq() {
	cat <<'JQ'
  def progpath: split(" ")[0];
  def _tail: (split("/hooks/") | (if length > 1 then (.[1:] | join("/hooks/")) else .[0] end));
  def progtoken: _tail | split(" ")[0];
  def progargs:  _tail | (split(" ")[1:] | join(" "));
  def progbasename: progtoken | (split("/") | .[-1]);
JQ
}

# pcr_newest_complete <cache_root> [probe_rel_path ...]
#   Echo the newest semver version dir under <cache_root> that contains EVERY
#   probe path. With no probes, "contains" degrades to "is a semver dir".
#   rc 1 (and no output) when nothing qualifies.
#
# The probe list is the completeness guard #2536 asks for: never resolve to a
# cache dir that does not actually hold the file we are about to run. Sorting
# is `sort -V` so 0.10.0 correctly beats 0.9.5 (a lexical sort inverts them).
pcr_newest_complete() {
	local root=$1
	shift
	[ -d "$root" ] || return 1
	local candidates name probe ok
	# Newest first; take the first that passes every probe.
	candidates=$(
		for entry in "$root"/*; do
			name=${entry##*/}
			[ -d "$entry" ] || continue
			[[ $name =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || continue
			printf '%s\n' "$name"
		done 2>/dev/null | sort -V -r
	)
	[ -n "$candidates" ] || return 1
	while IFS= read -r name; do
		[ -n "$name" ] || continue
		ok=1
		for probe in "$@"; do
			# -x, not -e: every caller probes a hook it intends to EXECUTE, and
			# `-e` is satisfied by a directory or a non-executable file. Keeping
			# this in step with the generated launcher's own probe matters —
			# otherwise --verify can report a version the launcher would skip.
			# -f AS WELL: -x alone still passes a directory (its search bit),
			# so a dir named like the hook stopped the search on a version
			# whose exec then failed 126.
			if ! { [ -f "$root/$name/$probe" ] && [ -x "$root/$name/$probe" ]; }; then
				ok=0
				break
			fi
		done
		if [ "$ok" -eq 1 ]; then
			printf '%s' "$root/$name"
			return 0
		fi
	done <<<"$candidates"
	return 1
}

# pcr_launcher_path <hook_basename>  → absolute path of that hook's launcher.
pcr_launcher_path() {
	printf '%s/%s' "$(pcr_launcher_dir)" "$1"
}

# pcr_launcher_body <hook_basename>
#   Emit the forwarder script for one hook on stdout.
#
# Contract the body must honour:
#   - resolve at RUN TIME (never bake a version)
#   - probe for its OWN hook file so a partial cache version is skipped
#   - forward argv AND stdin untouched (hooks are fed a JSON payload on stdin)
#   - forward the real hook's exit status verbatim — hook protocol encodes
#     deny/allow in the status and stdout, so swallowing either breaks gating
#   - fail OPEN (rc 0, warn on stderr) when no version can be resolved: a hook
#     that cannot be found must not wedge the session. This mirrors every other
#     "can't resolve" path in this plugin, which allows the call and warns.
pcr_launcher_body() {
	local base=$1
	# VALIDATE before substitution. @@HOOK@@ is replaced into a script that is
	# then written to disk and exec'd, and it lands inside DOUBLE quotes
	# (`exec "$_best/hooks/@@HOOK@@"`) — so a basename carrying a quote, `$`,
	# backtick, `;`, or newline would break out of that string and inject code
	# into every generated launcher (CR-in-CI #2540). Accept only a real hook
	# basename: alnum/dot/underscore/dash, ending .sh, no path separators, no
	# leading dash (which would parse as a flag). Fail CLOSED — emitting nothing
	# is strictly safer than emitting an injectable launcher.
	case "$base" in
	*[!A-Za-z0-9._-]* | -* | */* | "" | *..*)
		echo "pcr_launcher_body: refusing unsafe hook basename: $base" >&2
		return 2
		;;
	*.sh) ;;
	*)
		echo "pcr_launcher_body: hook basename must end in .sh: $base" >&2
		return 2
		;;
	esac
	# QUOTED heredoc + @@HOOK@@ placeholder: the body is emitted verbatim with
	# zero shell expansion, so none of the launcher's own $-syntax needs
	# escaping. (An unquoted heredoc here needed four levels of backslash
	# nesting and was a latent corruption bug.)
	local tmpl
	tmpl=$(
		cat <<'LAUNCHER'
#!/usr/bin/env bash
set -uo pipefail
# GENERATED by scripts/install-hook-launchers.sh (#2536) — DO NOT EDIT.
# Version-agnostic launcher for hooks/@@HOOK@@.
#
# Resolves, AT RUN TIME, the newest plugin-cache version that actually contains
# this hook, then execs it. No version is baked in, so a cache bump + GC can
# never leave this dangling — which is exactly what made the old version-pinned
# settings.json entries 404 en masse (#2536).
# This default MUST byte-match pcr_cache_root() in the lib above — a standalone
# launcher can't source it. cache-root-default-parity.bats fails if they drift.
_root="${PLUGIN_CACHE_ROOT:-$HOME/.claude/plugins/cache/claude-workflow-core/claude-workflow-core}"
_best=""
if [ -d "$_root" ]; then
	# Newest-first; take the first version that actually ships this hook, so a
	# half-populated new cache dir cannot break a hook it does not yet contain.
	# sort -V so 0.10.0 beats 0.9.5 (a lexical sort inverts that).
	_vers=$(
		for _d in "$_root"/*/; do
			_n=${_d%/}
			_n=${_n##*/}
			# The leading `(` is REQUIRED, not style: bash 3.2 (which macOS
			# still ships as /bin/bash) mis-parses a paren-less case pattern
			# inside $( ) and dies with "syntax error near unexpected token
			# ';;'". shellcheck does NOT catch this. Balanced form parses on
			# 3.2 and 5.x alike.
			# Reject arms constrain the accepted set to strict X.Y.Z so it
			# matches pcr_newest_complete's `^[0-9]+(\.[0-9]+){2}$` — not the
			# loose final glob alone, which admitted `9 rm.0.0`, `1.2.3-rc1`
			# (non-[0-9.]), AND — because `*` also matches `.` — `0.34.121.1`,
			# `1.2.3.` and `1..2.3` (CR-in-CI #2540: launcher glob must not
			# resolve a version the resolver regex rejects). Dotfiles can't
			# reach here: `"$_root"/*/` never enumerates a leading-dot dir.
			case "$_n" in
			([0-9]*[!0-9.]*) ;; # a non-[0-9.] char (1.2.3-rc1)
			(*.*.*.*) ;;        # 4+ components — not X.Y.Z (0.34.121.1)
			(*..*) ;;           # empty component (1..2.3)
			(*.) ;;             # trailing dot (1.2.3.)
			([0-9]*.[0-9]*.[0-9]*) printf '%s\n' "$_n" ;;
			esac
		done 2>/dev/null | sort -V -r
	)
	# QUOTED read loop, not `for _v in $_vers`: an unquoted expansion word-splits
	# on IFS and glob-expands, so a version dir containing a space or `*` is
	# split into bogus candidates or matched against the cwd.
	while IFS= read -r _v; do
		[ -n "$_v" ] || continue
		# -x, NOT -f ALONE: this path is about to be exec'd. `-f` passes for a
		# non-executable file, which halts the search on a version that cannot
		# run, skips the fail-open branch below, and makes exec die with 126 —
		# the exact opposite of the fail-open contract documented above. A cache
		# copy that drops the exec bit is a real case; install-hook-launchers.sh
		# has to chmod 755 its own launchers for the same reason. And -x ALONE
		# passes a DIRECTORY (its search bit), with the same 126 — so both.
		if [ -f "$_root/$_v/hooks/@@HOOK@@" ] && [ -x "$_root/$_v/hooks/@@HOOK@@" ]; then
			_best="$_root/$_v"
			break
		fi
	done <<VERS
$_vers
VERS
fi
if [ -z "$_best" ]; then
	# Fail OPEN: a hook we cannot locate must never wedge the session. Mirrors
	# every other unresolvable path in this plugin (warn on stderr, allow).
	echo "@@HOOK@@: no plugin-cache version under $_root contains hooks/@@HOOK@@ — allowing call (fail-open)" >&2
	exit 0
fi
# stdin is inherited (hooks read a JSON payload from it) and exec preserves the
# real hook's exit status verbatim — the hook protocol encodes deny/allow in
# status + stdout, so neither may be swallowed.
# ${1+"$@"}, not "$@": hooks are invoked with NO argv (payload is on stdin), and
# an empty "$@" under `set -u` aborts as an unbound variable on bash < 4.4 —
# incl. the 3.2 macOS ships as /bin/bash — so the launcher would exit before
# exec and every hook would silently no-op (CR-in-CI #2540). ${1+…} expands to
# nothing when unset, so it is safe empty and forwards args verbatim when present.
exec "$_best/hooks/@@HOOK@@" ${1+"$@"}
LAUNCHER
	)
	printf '%s\n' "${tmpl//@@HOOK@@/$base}"
}

# pcr_launcher_current <hook_basename>
#   rc 0 when <launcher-dir>/<base> exists, is an executable regular file, and
#   holds exactly the body pcr_launcher_body emits today. rc 1 when it is
#   missing, stale or not executable; rc 2 for a basename pcr_launcher_body
#   refuses. The SAME comparison install-hook-launchers.sh --generate uses
#   (both sides lose their trailing newline to $( )), so the two can never
#   disagree about whether a launcher needs rewriting.
pcr_launcher_current() {
	local base=$1 want target
	want=$(pcr_launcher_body "$base") || return 2
	target=$(pcr_launcher_path "$base")
	[ -f "$target" ] && [ -x "$target" ] || return 1
	[ "$(cat "$target" 2>/dev/null)" = "$want" ]
}

# pcr_write_launcher <hook_basename>
#   (Re)write that hook's launcher: the body goes to a mktemp file INSIDE the
#   launcher dir (same filesystem, so the rename is atomic), is chmod'ed 755 and
#   only then renamed over the target, so a hook firing mid-write runs the old
#   launcher or the new one, never half of either. Prints nothing (callers go
#   through pcr_ensure_launcher, which prints the path).
#   rc 0 ok · 2 unsafe basename · 3 the dir, the temp file, the body write, the
#   chmod or the rename failed (the target is untouched and no temp file is
#   left behind).
pcr_write_launcher() {
	local base=$1 want dir target tmp
	want=$(pcr_launcher_body "$base") || return 2
	dir=$(pcr_launcher_dir)
	target="$dir/$base"
	mkdir -p "$dir" 2>/dev/null || {
		echo "pcr_write_launcher: cannot create $dir" >&2
		return 3
	}
	tmp=$(mktemp "$dir/.${base}.XXXXXX") || {
		echo "pcr_write_launcher: mktemp failed in $dir" >&2
		return 3
	}
	if ! printf '%s\n' "$want" >"$tmp"; then
		rm -f "$tmp"
		echo "pcr_write_launcher: write failed for $target" >&2
		return 3
	fi
	if ! chmod 755 "$tmp"; then
		rm -f "$tmp"
		echo "pcr_write_launcher: chmod failed for $target" >&2
		return 3
	fi
	if ! mv -f "$tmp" "$target"; then
		rm -f "$tmp"
		echo "pcr_write_launcher: rename failed for $target" >&2
		return 3
	fi
}

# pcr_ensure_launcher <hook_basename> [--plan]
#   Print the hook's launcher path, writing the launcher first when it is
#   missing or stale. With --plan nothing is written, and rc 1 (the path is
#   still printed) says it WOULD be. The one dispatch every launcher writer uses
#   — register-hook.sh, hooks/install-hooks.sh and install-hook-launchers.sh
#   --generate — so they cannot disagree about whether a launcher is current.
#   (#2659: a plugin hook registered while it had no launcher used to be written
#   into settings.json by its CHECKOUT path, so every session on the machine
#   ran whatever branch that working copy had checked out.)
#   rc 0 current or written · 1 would write (--plan) · 2 unsafe basename ·
#   3 write failed. Nothing is printed for 2 or 3.
pcr_ensure_launcher() {
	local base=$1 rc=0
	pcr_launcher_current "$base" || rc=$?
	case "$rc" in
	0) ;;
	1)
		if [ "${2:-}" = "--plan" ]; then
			pcr_launcher_path "$base"
			printf '\n'
			return 1
		fi
		pcr_write_launcher "$base" || return $?
		;;
	*) return "$rc" ;;
	esac
	pcr_launcher_path "$base"
	printf '\n'
}

# pcr_plugin_name — this plugin's name: from the manifest beside this lib (the
# source checkout and every cache copy carry one), else the name pcr_cache_root
# hard-codes (a consumer's vendored copy of this lib has no manifest next to it).
_PCR_LIB_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd -P) || _PCR_LIB_DIR=""
pcr_plugin_name() {
	local n=""
	if [ -n "$_PCR_LIB_DIR" ] && [ -f "$_PCR_LIB_DIR/../.claude-plugin/plugin.json" ]; then
		n=$(jq -r '.name // empty' "$_PCR_LIB_DIR/../.claude-plugin/plugin.json" 2>/dev/null) || n=""
	fi
	printf '%s' "${n:-claude-workflow-core}"
}

# pcr_is_plugin_checkout <dir> — is <dir> a checkout (or cache copy) of THIS
#   plugin? The ONE test for it (#2659), used to decide where registration may
#   point and which settings refs are ours. <dir> is resolved PHYSICALLY first,
#   so a path through a symlink (`<repo>/.claude/scripts/..`, the
#   `.claude/hooks -> ../hooks` link) lands on the checkout itself, and the test
#   is the manifest's NAME, not which copy of a script happens to be running.
#   rc 0 yes · 1 no (or <dir> does not exist) · 2 a manifest is there but cannot
#   be read: a caller that verifies must fail closed on 2.
pcr_is_plugin_checkout() {
	local d n
	d=$(cd -P "$1" 2>/dev/null && pwd -P) || return 1
	[ -f "$d/.claude-plugin/plugin.json" ] || return 1
	n=$(jq -r '.name // empty' "$d/.claude-plugin/plugin.json" 2>/dev/null) || return 2
	[ -n "$n" ] || return 2
	[ "$n" = "$(pcr_plugin_name)" ]
}

# pcr_checkout_refs_json — settings JSON on stdin → a JSON array of every hook
#   command that runs straight from a CHECKOUT of this plugin: its program is
#   <dir>/hooks/<name>.sh and <dir>, resolved physically, passes
#   pcr_is_plugin_checkout. A ref through the `.claude/hooks` link counts; a
#   version-pinned cache path does not (it has its own migration). register-
#   hook.sh wrote such refs whenever a hook had no launcher yet (#2659).
#   rc 1 when the settings cannot be parsed or a matching ref's manifest cannot
#   be read — never a quietly shorter list.
pcr_checkout_refs_json() {
	local cmds c p root rc list=""
	cmds=$(jq -r '[.hooks // {} | .. | objects | .command? // empty | strings] | unique | .[]') || return 1
	while IFS= read -r c; do
		[ -n "$c" ] || continue
		p=${c%% *} # the program token, as progpath splits it
		case "$p" in */hooks/*.sh) ;; *) continue ;; esac
		if [[ $p =~ claude-workflow-core/claude-workflow-core/[0-9]+\.[0-9]+\.[0-9]+/hooks/ ]]; then
			continue
		fi
		root="${p%/*}/.."
		rc=0
		pcr_is_plugin_checkout "$root" || rc=$?
		case "$rc" in
		0) list="$list$c"$'\n' ;;
		1) ;;
		*)
			echo "pcr_checkout_refs_json: cannot read the manifest of $(cd -P "$root" 2>/dev/null && pwd -P) (for $p)" >&2
			return 1
			;;
		esac
	done <<EOF
$cmds
EOF
	printf '%s' "$list" | jq -Rsc 'split("\n") | map(select(length > 0))'
}

# pcr_owned_jq — the jq def `owned($ld; $refs)`: is this hook command one of
# the plugin's own registrations? Use with pcr_progtoken_jq (it calls progpath).
# Three shapes qualify, and nothing else: a bare basename match would also hit
# an operator's own ~/tool/hooks/<same name>.sh (CR-in-CI #2540).
#   1. under the version-agnostic launcher dir ($ld)
#   2. a version-pinned plugin-cache path
#      …/claude-workflow-core/claude-workflow-core/<semver>/hooks/<name>.sh
#   3. one of $refs: the refs pcr_checkout_refs_json found running straight
#      from a checkout of this plugin (the shape #2659 removes)
# Shared by register-hook.sh (--unregister) and pcr_prune_stale_matchers, so
# what counts as "ours" cannot drift between them.
pcr_owned_jq() {
	cat <<'JQ'
  def owned($ld; $refs):
    (type == "string")
    and (. as $c
         | progpath as $p
         | (($ld != "") and ($p | startswith($ld + "/")))
           or ($p | test("/claude-workflow-core/claude-workflow-core/[0-9]+\\.[0-9]+\\.[0-9]+/hooks/[^/]+$"))
           or ($refs | any(. == $c)));
JQ
}

# The jq behind pcr_prune_stale_matchers. Private: the function is the one entry
# point, so its arguments and the defs it needs cannot be got wrong by a caller.
_pcr_prune_stale_matchers_jq() {
	cat <<'JQ'
  if ($cmd | owned($ld; $refs)) then
    ($cmd | progbasename) as $base
    | if ((.hooks // {}) | has($ev)) and ((.hooks[$ev] | type) == "array") then
        .hooks[$ev] |= (
          map(
            if type == "object" and (.hooks | type) == "array" and ((.matcher // "") != $mt)
            then (.hooks | length) as $n
                 | .hooks |= map(
                     select((((.command // null) | owned($ld; $refs))
                             and ((.command | progbasename) == $base)) | not))
                 # drop a group only when THIS prune emptied it; one that was
                 # already empty is somebody else's and stays as it was
                 | if $n > 0 and (.hooks | length) == 0 then empty else . end
            else . end))
      else . end
  else . end
JQ
}

# pcr_prune_stale_matchers <event> <matcher> <command>
#   settings JSON on stdin → the same JSON on stdout without <command>'s hook's
#   own entries filed in <event> under a matcher other than <matcher>, when
#   <command> is plugin-owned (otherwise unchanged).
#
#   Why (#2659): both writers upsert by (event, matcher, command). When a release
#   changes a hook's `# matcher:` frontmatter, re-registering it ADDED an entry
#   under the new matcher and kept the old one, so the hook ran twice and still
#   fired on the tools the new matcher drops: #2660 gave symlink-write-guard a
#   matcher, and its old matcher-less registration kept it running on every
#   Read. Other events are left alone (a hook registered under a second event
#   was put there on purpose), and so is everything that is not ours.
#
#   Only for a PLUGIN hook being registered: callers do not call this for a
#   consumer's own hook. The ONE call both writers make (register-hook.sh,
#   hooks/install-hooks.sh). rc non-zero: stdout is not a settings file.
pcr_prune_stale_matchers() {
	local settings refs
	settings=$(cat) || return 1
	refs=$(printf '%s' "$settings" | pcr_checkout_refs_json) || return 1
	printf '%s' "$settings" | jq --arg ev "$1" --arg mt "$2" --arg cmd "$3" \
		--arg ld "$(pcr_launcher_dir)" --argjson refs "$refs" \
		"$(pcr_progtoken_jq)$(pcr_owned_jq)$(_pcr_prune_stale_matchers_jq)"
}
