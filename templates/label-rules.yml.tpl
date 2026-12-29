# Which labels an issue carries, and who decides them (#2737).
#
# Copy this file to .github/label-rules.yml and fit it to the repository's
# .github/labels.yml. From then on the tools that create issues hold to it:
# github-issue-creation and github-epic-creation refuse an issue, an epic or a
# sub-issue that breaks it, and session start lists the open issues that do.
# Nothing labels an issue afterwards. Without the file none of this applies.
#
# One more step keeps this file and the label list in step, so that a label
# can't be added without a place here: list the commit check in the
# repository's .pre-commit-config.yaml, under this plugin's hooks:
#       - id: label-rules-check
# Until then nothing compares the two; by hand it is
# scripts/labels/check-label-rules.sh --config.
schema_version: 1

# An issue carries exactly one label of each group, given when it is created.
groups:
  type:
    labels: [bug, enhancement, task, documentation, question]
  area:
    prefix: "area:"
  priority:
    prefix: "priority:"

# The kind of issue names its label of the group `type`: --template of
# github-issue-creation, --sub-type of github-epic-creation. `epic` is the
# epic itself, which also carries the label `epic`. A kind that has no
# template of its own, as `docs` here, is a sub-issue's kind (--sub-type
# docs); by itself such an issue is created with --template task and the
# kind's label (--label documentation).
kinds:
  bug: bug
  feature: enhancement
  task: task
  docs: documentation
  epic: enhancement

# An issue with one of these was filed by a script, with labels of its own.
# Session start and check-label-rules.sh --open-issues leave it out of what
# they report. The tools that create issues, and cr-plan parse, take no such
# exemption: what they create needs one label of each group all the same.
automatic:
  - "auto:renovate"

# The issue that one of the plugin's own scripts files in this repository
# takes its labels from here (#2740). `settings-check` is the weekly check of
# the required checks (.github/workflows/settings-check.yml). Where that
# workflow is in the repository, the commit check asks for this entry; without
# it the script files with the label no-plan, which it makes. The labels are
# held to the rules like any issue's: one of each group, or one of `automatic`.
# filers:
#   settings-check: [task, "area:infrastructure", "priority:p1"]

# Labels that no rule is about. Every label of .github/labels.yml is in a
# group above, under `automatic` or here.
other:
  - epic
  - brainstorm
  - plan-me
  - plan-parsed
