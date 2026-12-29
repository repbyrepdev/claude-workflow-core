# Which labels an issue carries, and who decides them (#2737).
#
# Copy this file to .github/label-rules.yml and fit it to the repository's
# .github/labels.yml. From then on the tools that create issues hold to it:
# github-issue-creation and github-epic-creation refuse an issue, an epic or a
# sub-issue that breaks it, session start lists the open issues that do, and
# the commit check label-rules-check keeps this file and the label list in
# step. Nothing labels an issue afterwards. Without the file none of this
# applies.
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
# epic itself, which also carries the label `epic`.
kinds:
  bug: bug
  feature: enhancement
  task: task
  docs: documentation
  epic: enhancement

# An issue with one of these was filed by a script, with labels of its own.
# The rules leave it alone.
automatic:
  - "auto:renovate"

# Labels that no rule is about. Every label of .github/labels.yml is in a
# group above, under `automatic` or here.
other:
  - epic
  - brainstorm
  - plan-me
  - plan-parsed
