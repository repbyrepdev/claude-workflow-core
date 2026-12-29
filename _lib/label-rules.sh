#!/bin/bash
# set-u: opt-out — sourced library; inherits the caller's set -u/-e options.
# (#2737) A repository's own rules for the labels of an issue.
#
# A repository that has .github/label-rules.yml says there which labels an
# issue carries: exactly one of each group. The tools that create issues hold
# to it, so nothing has to label an issue afterwards. A repository without the
# file has no such rules: lr_load fails with 1, and a caller keeps the path it
# had before.
#
#   schema_version: 1
#   groups:                   an issue carries exactly one label of each group
#     type:
#       labels: [bug, enhancement, task]
#     area:
#       prefix: "area:"       every label that starts with this
#   kinds:                    the kind of issue names its label of the group `type`
#     bug: bug                (github-issue-creation --template, and
#     feature: enhancement    github-epic-creation --sub-type, which needs a
#     epic: enhancement       kind for every sub-issue; `epic` is the epic itself)
#   automatic: [dashboard]    an issue with one of these was filed by a script,
#                             with labels of its own: a report of the issues
#                             that break the rules leaves it out. The tools
#                             that create issues take no such exemption.
#   other: [epic, plan-me]    labels that no rule is about
#   filers:                   (#2740) the issue that one of the plugin's own
#     settings-check:         scripts files in this repository, and the labels
#       [task, "area:ci"]     that it carries here (_LR_FILERS has the names).
#                             Without an entry the script files as it does in
#                             a repository without rules.
#
# Every label of .github/labels.yml has exactly one place in the file: a group,
# `automatic` or `other` (lr_check_config), so a new label says what it is.
#
# Needs yq (mikefarah) and jq.

# The rules as one line of JSON, the names in .github/labels.yml as a JSON
# list, and whether the repository has that file at all (true or false): a
# list without a label is a list, and no label is on it. Set by lr_load.
LR_RULES=""
LR_LABELS="[]"
LR_LISTED=false
# The folder that lr_load read them in: lr_check_config looks there for the
# workflows of the plugin's own filers.
LR_ROOT=""

# (#2740) The plugin's own scripts that file an issue in the repository they
# run in, each as "name|the workflow that runs it there". The rule file's
# `filers` gives such an issue its labels. The cascade's issue is not here: it
# is filed from the plugin's release, with a label of its own.
_LR_FILERS="settings-check|.github/workflows/settings-check.yml"

# lr_file [ROOT]
#   Prints the rule file's path. Fails when the repository has none.
lr_file() {
	local root=${1:-}
	[ -n "$root" ] || root=$(git rev-parse --show-toplevel 2>/dev/null) || return 1
	[ -f "$root/.github/label-rules.yml" ] || return 1
	printf '%s\n' "$root/.github/label-rules.yml"
}

# lr_load [ROOT]
#   Reads the rule file and the label list. Returns 1 when the repository has
#   no rule file, and 2 with a message when a file can't be read or the rule
#   file isn't in the shape above.
lr_load() {
	local root=${1:-} file json said
	[ -n "$root" ] || root=$(git rev-parse --show-toplevel 2>/dev/null) || return 1
	file=$(lr_file "$root") || return 1
	if ! json=$(yq -o=json -I=0 '.' "$file" 2>&1); then
		echo "label rules: $file can't be read: $json" >&2
		return 2
	fi
	if ! said=$(jq -r '
		def strings_only: type == "array" and all(.[]; type == "string" and . != "");
		[ (if .schema_version != 1 then "schema_version is not 1" else empty end),
		  (if (.groups | type) != "object" or (.groups | length) == 0 then "there is no group" else
		     (.groups | to_entries[]
		      | if (.value | type) != "object" then "group \(.key) is not a mapping"
		        elif ((.value.labels // []) | strings_only | not) then "the labels of group \(.key) are not a list of names"
		        elif ((.value.prefix // "") | type) != "string" then "the prefix of group \(.key) is not text"
		        elif ((.value.labels // []) | length) == 0 and (.value.prefix // "") == "" then "group \(.key) has neither labels nor a prefix"
		        else empty end)
		   end),
		  (if ((.kinds // {}) | type) != "object" or any((.kinds // {})[]?; type != "string" or . == "") then "kinds is not a mapping from a kind to a label" else empty end),
		  (if ((.kinds // {}) | type) == "object" and ((.kinds // {}) | length) > 0 and ((.groups | type) != "object" or (.groups | has("type") | not)) then "kinds needs a group named type" else empty end),
		  (if ((.automatic // []) | strings_only | not) then "automatic is not a list of names" else empty end),
		  (if ((.other // []) | strings_only | not) then "other is not a list of names" else empty end),
		  (if ((.filers // {}) | type) != "object" or any((.filers // {})[]?; (strings_only | not) or length == 0) then "filers is not a mapping from a script\u0027s name to the labels of its issue" else empty end)
		] | join("; ")' <<<"$json" 2>&1); then
		echo "label rules: $file can't be checked: $said" >&2
		return 2
	fi
	if [ -n "$said" ]; then
		echo "label rules: $file: $said" >&2
		return 2
	fi
	LR_RULES=$json
	LR_ROOT=$root
	LR_LABELS="[]"
	LR_LISTED=false
	if [ -f "$root/.github/labels.yml" ]; then
		if ! LR_LABELS=$(yq -o=json -I=0 '[.[].name]' "$root/.github/labels.yml" 2>&1); then
			echo "label rules: $root/.github/labels.yml can't be read: $LR_LABELS" >&2
			LR_LABELS="[]"
			return 2
		fi
		# A name that YAML reads as a number (2026) is a label's name all the
		# same, and every comparison below is one of text.
		if ! LR_LABELS=$(jq -c 'if all(.[]; type == "string" or type == "number") then map(tostring) else error("a label without a name") end' <<<"$LR_LABELS" 2>/dev/null); then
			echo "label rules: $root/.github/labels.yml is not a list of labels that each have a name" >&2
			LR_LABELS="[]"
			return 2
		fi
		LR_LISTED=true
	fi
	return 0
}

# The jq definitions that the functions below share: whether a label belongs
# to a group, how a group's labels are named in a message, and what a set of
# labels breaks.
_LR_JQ='
def of_group($d; $x): any(($d.labels // [])[]; . == $x) or (($d.prefix // "") as $p | $p != "" and ($x | startswith($p)));
def choices($d): ([($d.labels // [])[], ($have[] | select(($d.prefix // "") as $p | $p != "" and startswith($p)))] | unique) as $c
	| if ($c | length) > 0 then "one of \($c | join(", "))" else "one that starts with \($d.prefix)" end;
def automatic($l): any($l[]; . as $x | any(($r.automatic // [])[]; . == $x));
def in_groups($l): $r.groups | to_entries[] | . as $g
	| {name: $g.key, d: $g.value, has: [$l[] | select(. as $x | of_group($g.value; $x))]};
def problems($l; $strict):
	if ($strict | not) and automatic($l) then empty
	else in_groups($l)
		| if (.has | length) == 0 then "no \(.name) label: give \(choices(.d))"
		  elif (.has | length) > 1 then "more than one \(.name) label: \(.has | join(", "))"
		  else empty end
	end;
def brief($l):
	if automatic($l) then empty
	else in_groups($l)
		| if (.has | length) == 0 then "no \(.name)"
		  elif (.has | length) > 1 then "\(.has | length) \(.name) labels"
		  else empty end
	end;
'

# lr_check [--strict] LABEL...
#   Prints what the labels break, a line each: a group without a label, or with
#   more than one. Returns 0 when they break nothing, 1 otherwise.
#   An issue with an `automatic` label is outside the rules: a script filed it,
#   with labels of its own. --strict leaves that out and checks every set. The
#   tools that create issues give it: what they create is never such an issue,
#   and one label must not take their refusal away.
lr_check() {
	local out strict=false
	if [ "${1:-}" = "--strict" ]; then
		strict=true
		shift
	fi
	out=$(jq -rn --argjson r "$LR_RULES" --argjson have "$LR_LABELS" --argjson strict "$strict" "$_LR_JQ"'
		problems($ARGS.positional | unique; $strict)' --args -- "$@") || return 2
	[ -n "$out" ] || return 0
	printf '%s\n' "$out"
	return 1
}

# lr_check_issues [--brief]
#   Reads a JSON list of issues on standard input (number, labels[].name, as
#   `gh issue list --json number,labels` gives it) and prints a line for each
#   that breaks the rules:
#     #12: no priority label: give one of ...; more than one type label: bug, enhancement
#   or, with --brief, for a note that names many issues:
#     #12 (no priority, 2 type labels)
#   Returns 0 when none does, 1 when some do, and 2 when the input is not such
#   a list: anything but one JSON list of issues that each have a number and
#   labels with names. Empty input, or blanks alone, is not one: a command
#   that failed printed nothing. jq's own words about it go to the error
#   stream, so a caller that shows them shows why.
lr_check_issues() {
	local out input brief=false
	if [ "${1:-}" = "--brief" ]; then
		brief=true
		shift
	fi
	input=$(cat)
	out=$(jq -rs --argjson r "$LR_RULES" --argjson have "$LR_LABELS" --argjson brief "$brief" "$_LR_JQ"'
		if length != 1 or (.[0] | type) != "array" then error("not one list") else .[0] end
		| if all(.[]; type == "object" and (.number | type) == "number" and (.labels | type) == "array"
				and all(.labels[]; type == "object" and (.name | type) == "string"))
		  then .[] else error("an issue without its number or its labels") end
		| . as $i | ([$i.labels[].name] | unique) as $l
		| if $brief then [brief($l)] | select(length > 0) | "#\($i.number) (\(join(", ")))"
		  else [problems($l; false)] | select(length > 0) | "#\($i.number): \(join("; "))" end' <<<"$input") || return 2
	[ -n "$out" ] || return 0
	printf '%s\n' "$out"
	return 1
}

# lr_unknown LABEL...
#   Prints the labels that .github/labels.yml doesn't have, a line each.
#   Nothing when the repository has no such file; with a file that lists no
#   label, every label is one it doesn't have.
lr_unknown() {
	jq -rn --argjson have "$LR_LABELS" --argjson listed "$LR_LISTED" '
		$ARGS.positional | unique | .[]
		| select(. as $x | $listed and (any($have[]; . == $x) | not))' --args -- "$@"
}

# lr_in_group GROUP LABEL...      the labels that belong to the group
# lr_not_in_group GROUP LABEL...  the others
#   A line each, in the order given.
lr_in_group() {
	local group=$1
	shift
	jq -rn --argjson r "$LR_RULES" --argjson have "$LR_LABELS" --arg g "$group" "$_LR_JQ"'
		($r.groups[$g] // {}) as $d | $ARGS.positional[] | select(. as $x | of_group($d; $x))' --args -- "$@"
}

lr_not_in_group() {
	local group=$1
	shift
	jq -rn --argjson r "$LR_RULES" --argjson have "$LR_LABELS" --arg g "$group" "$_LR_JQ"'
		($r.groups[$g] // {}) as $d | $ARGS.positional[] | select(. as $x | of_group($d; $x) | not)' --args -- "$@"
}

# lr_groups
#   Prints the names of the groups, a line each, in the file's order.
lr_groups() {
	jq -rn --argjson r "$LR_RULES" '$r.groups | keys_unsorted[]'
}

# lr_has_group NAME
#   Succeeds when the rules have a group of that name. Without a group `type`
#   an issue has no type to be given, and kinds mean nothing.
lr_has_group() {
	jq -en --argjson r "$LR_RULES" --arg g "$1" '$r.groups | has($g)' >/dev/null
}

# lr_type_for_kind KIND
#   Prints the label that the kind names. Fails when the rules have no such kind.
lr_type_for_kind() {
	local label
	label=$(jq -rn --argjson r "$LR_RULES" --arg k "$1" '($r.kinds // {})[$k] // ""') || return 1
	[ -n "$label" ] || return 1
	printf '%s\n' "$label"
}

# lr_kinds
#   Prints the kinds that the rules know, as "bug, feature, task".
lr_kinds() {
	jq -rn --argjson r "$LR_RULES" '($r.kinds // {}) | keys_unsorted | join(", ")'
}

# lr_kind_for_label LABEL
#   Prints the first kind that names this label. Fails when none does.
lr_kind_for_label() {
	local kind
	kind=$(jq -rn --argjson r "$LR_RULES" --arg l "$1" '[($r.kinds // {}) | to_entries[] | select(.value == $l) | .key][0] // ""') || return 1
	[ -n "$kind" ] || return 1
	printf '%s\n' "$kind"
}

# lr_filer_labels NAME
#   Prints the labels that the rules give the issue of one of the plugin's own
#   filers (_LR_FILERS), a line each. Fails when the rules name none for it:
#   the script then files as it does in a repository without rules.
lr_filer_labels() {
	local out
	out=$(jq -rn --argjson r "$LR_RULES" --arg n "$1" '(($r.filers // {})[$n] // [])[]') || return 1
	[ -n "$out" ] || return 1
	printf '%s\n' "$out"
}

# lr_check_config
#   Prints what the rule file and .github/labels.yml disagree about, a line
#   each: a label of the list with no place or with two, a label that the rules
#   name (in a group, under automatic or other, as a kind's, or as a filer's)
#   and the list lacks, a kind whose label is not of the group `type`, and a
#   group `type` with no kind at all. Of `filers` it prints a name that is no
#   filer of the plugin, labels that break the rules (an `automatic` label
#   puts them outside, as it does an issue), and a filer whose workflow is in
#   the folder that lr_load read while the rules name no labels for its issue.
#   Returns 0 when they agree, 1 otherwise.
lr_check_config() {
	local out entry known="[]" here="[]"
	for entry in $_LR_FILERS; do
		known=$(jq -c --arg n "${entry%%|*}" '. + [$n]' <<<"$known") || return 2
		[ ! -f "$LR_ROOT/${entry#*|}" ] ||
			here=$(jq -c --arg n "${entry%%|*}" --arg p "${entry#*|}" '. + [{name: $n, path: $p}]' <<<"$here") || return 2
	done
	out=$(jq -rn --argjson r "$LR_RULES" --argjson have "$LR_LABELS" --argjson listed "$LR_LISTED" \
		--argjson known "$known" --argjson here "$here" "$_LR_JQ"'
		def places($x): [
			($r.groups | to_entries[] | select(. as $g | of_group($g.value; $x)) | "group \(.key)"),
			(if any(($r.automatic // [])[]; . == $x) then "automatic" else empty end),
			(if any(($r.other // [])[]; . == $x) then "other" else empty end)];
		[($r.groups[] | (.labels // [])[]), ($r.automatic // [])[], ($r.other // [])[]] as $placed
		| ($placed + [($r.kinds // {})[]] + [($r.filers // {})[][]]) as $named
		| ( $have[] | . as $x | places($x) as $p
			| if ($p | length) == 0 then "\($x) is in .github/labels.yml and has no place in the rule file: put it in a group, under automatic or under other"
			  elif ($p | length) > 1 then "\($x) has more than one place in the rule file: \($p | join(", "))"
			  else empty end ),
		  ( $placed | group_by(.)[] | select(length > 1) | .[0] as $x
			| select(any($have[]; . == $x) | not)
			| "\($x) is named \(length) times in the rule file" ),
		  ( $named | unique[] | . as $x
			| select($listed and (any($have[]; . == $x) | not))
			| "\($x) is named in the rule file and is not in .github/labels.yml" ),
		  ( ($r.kinds // {}) | to_entries[] | . as $k
			| select(of_group($r.groups.type // {}; $k.value) | not)
			| "kind \($k.key) names \($k.value), which is not a label of the group type" ),
		  ( if ($r.groups | has("type")) and ((($r.kinds // {}) | length) == 0)
			then "kinds names no kind: an issue\u0027s kind names its type, and github-epic-creation needs one for every sub-issue (--sub-type)"
			else empty end ),
		  ( ($r.filers // {}) | to_entries[] | . as $f
			| if (any($known[]; . == $f.key) | not)
			  then "filers names \($f.key), and the plugin has no script of that name that files an issue (it has: \($known | join(", ")))"
			  else [problems($f.value | unique; false)] | select(length > 0)
				| "the labels of filers.\($f.key) break the rules: \(join("; "))" end ),
		  ( $here[] | . as $w | select(($r.filers // {}) | has($w.name) | not)
			| "\($w.path) is here, and the rule file names no labels for the issue that it files: add filers.\($w.name)" )') || return 2
	[ -n "$out" ] || return 0
	printf '%s\n' "$out"
	return 1
}
