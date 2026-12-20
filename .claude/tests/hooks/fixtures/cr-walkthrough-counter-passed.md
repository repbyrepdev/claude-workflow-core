<!-- coderabbit-ai-generated:v1 -->

<!-- This is an auto-generated comment: summarize by coderabbit.ai -->
<!-- review_stack_entry_start -->

<a href="https://app.coderabbit.ai/change-stack/example-org/example-repo/pull/101?scope=REDACTED&amp;cs_source=review_comment"><picture><source media="(prefers-color-scheme: dark)" srcset="https://storage.googleapis.com/coderabbit_public_assets/review-stack-buttons-v1/explain-change-dark.svg"><source media="(prefers-color-scheme: light)" srcset="https://storage.googleapis.com/coderabbit_public_assets/review-stack-buttons-v1/explain-change.svg"><img src="https://storage.googleapis.com/coderabbit_public_assets/review-stack-buttons-v1/explain-change.svg" alt="Explain Change →" height="32"></picture></a>

<!-- review_stack_entry_end -->
<!-- This is an auto-generated comment: rate limited by coderabbit.ai -->

> [!WARNING]
> ## Review limit reached
> 
> Enable **[usage-based reviews](https://app.coderabbit.ai/settings/billing/usage?orgId=00000000-0000-0000-0000-000000000000)** in Billing to review now. Otherwise, wait until the next included review is available.
> You're only billed for reviews past your plan's rate limits ($0.25/file).
> 
> **Next included review available in 42 minutes.**
> 
> [Check out review usage here](https://app.coderabbit.ai/dashboard/review-capacity?orgId=00000000-0000-0000-0000-000000000000).
> 
> <details>
> <summary><strong>View limit details</strong></summary>
> <dl>
> <dd>
> <br>
> 
> **Limit details:** You’ve used the included review currently available. Your 100 included PR review attempts over the past 7 days set your current allowance at 1 review per hour.
> 
> [Learn how review limits work](https://docs.coderabbit.ai/management/rate-limits).
> 
> **Review configuration:**
> 
> <details>
> <summary><strong><picture><source media="(prefers-color-scheme: dark)" srcset="https://storage.googleapis.com/coderabbit_public_assets/review-comment-icons-v1/cog-dark.svg"><img src="https://storage.googleapis.com/coderabbit_public_assets/review-comment-icons-v1/cog.svg" width="16" height="16" align="absmiddle" alt=""></picture> Run configuration</strong></summary>
> <dl>
> <dd>
> <br>
> 
> - **Source mode**: Auto
> - **Repository**: [example-org/example-repo](<https://github.com/example-org/example-repo>)
> - **Branch**: [fix/example-branch](<https://github.com/example-org/example-repo/tree/fix%2Fexample-branch>)
> - **File**: [.coderabbit.yaml](<https://github.com/example-org/example-repo/blob/2222222222222222222222222222222222222222/.coderabbit.yaml>)
> - **Commit**: [2222222](<https://github.com/example-org/example-repo/commit/2222222222222222222222222222222222222222>)
> - **Layers**: Repository YAML
> - **Review profile**: ASSERTIVE
> - **Plan**: Team
> - **Run ID**: `00000000-0000-0000-0000-000000000000`
> 
> </dd>
> </dl>
> </details>
> 
> <details>
> <summary><strong><picture><source media="(prefers-color-scheme: dark)" srcset="https://storage.googleapis.com/coderabbit_public_assets/review-comment-icons-v1/git-commit-horizontal-dark.svg"><img src="https://storage.googleapis.com/coderabbit_public_assets/review-comment-icons-v1/git-commit-horizontal.svg" width="16" height="16" align="absmiddle" alt=""></picture> Commits</strong></summary>
> <dl>
> <dd>
> <br>
> 
> Reviewing files that changed from the base of the PR and between 1111111111111111111111111111111111111111 and 2222222222222222222222222222222222222222.
> 
> </dd>
> </dl>
> </details>
> 
> <details>
> <summary><strong><picture><source media="(prefers-color-scheme: dark)" srcset="https://storage.googleapis.com/coderabbit_public_assets/review-comment-icons-v1/file-plus-corner-dark.svg"><img src="https://storage.googleapis.com/coderabbit_public_assets/review-comment-icons-v1/file-plus-corner.svg" width="16" height="16" align="absmiddle" alt=""></picture> Files selected for processing: 4</strong></summary>
> <dl>
> <dd>
> <br>
> 
> * `src/feature.sh`
> * `tests/feature.bats`
> * `config/app.yml`
> * `docs/feature.md`
> 
> </dd>
> </dl>
> </details>
> 
> </dd>
> </dl>
> </details>

<!-- end of auto-generated comment: rate limited by coderabbit.ai -->

<strong>Merge Risk:</strong> <strong><picture><img src="https://storage.googleapis.com/coderabbit_public_assets/review-comment-icons-v1/risk-low-16.svg" width="16" height="16" align="absmiddle" alt=""></picture> Low</strong> · previous review <code>11111</code>

<!-- final_review_risk_start -->
<!-- final_review_risk_label
**Merge Risk:** **🔵 Low** · up to `11111`
-->
<!-- final_review_risk_coverage:{"sourceCommitId":"1111111111111111111111111111111111111111","coveredCommitId":"1111111111111111111111111111111111111111","kind":"reviewed"} -->

A request with an unusual path would be refused and need a retry. Other paths behave as intended.

[View Merge Risk details in Change Stack](https://app.coderabbit.ai/change-stack/example-org/example-repo/pull/101/overview?scope=REDACTED)
<!-- final_review_risk_end -->
<!-- walkthrough_start -->

<details>
<summary><strong>Walkthrough</strong></summary>
<dl>
<dd>
<br>

The change narrows which requests the feature accepts and adds tests for the allowed and refused cases.

**Changes: example feature**

|Layer / File(s)|Summary|
|:---|:---|
|**Narrow the feature and test it** <br> `src/feature.sh`, `config/app.yml`, `tests/feature.bats`, `docs/feature.md`|The feature now accepts only the listed request shapes and refuses the rest. Tests cover the allowed and refused cases.|

<!-- change_assessment_start -->






**Estimated code review effort:** 3 (Moderate) | ~20 minutes

<!-- change_assessment_commit:"1111111111111111111111111111111111111111" -->
<!-- change_assessment_priority:{"version":1,"urgency":"p1","manual":false} -->
**Change:** Bug fix · **Severity of issue fixed:** High
<!-- change_assessment_end -->

**Possibly related issues**
- Epic 99 covers this change and separate work that this PR does not change.

**Suggested labels:** `area:security`

</dd>
</dl>
</details>

<!-- walkthrough_end -->
<!-- pre_merge_checks_walkthrough_start -->

<details>
<summary><strong>Pre-merge checks: <sup><picture><img src="https://storage.googleapis.com/coderabbit_public_assets/pre-merge-checks-counter-passed-14-v2.svg" width="14" height="14" align="middle" alt="Passed" title="Passed"></picture></sup> 4</strong></summary>
<dl>
<dd>
<br>

| Check | Explanation |
| :- | :- |
| ![Passed](https://storage.googleapis.com/coderabbit_public_assets/pre-merge-checks-passed.svg)&nbsp;Title check | The title names the primary change and matches the changeset. It is specific. The version… |
| ![Passed](https://storage.googleapis.com/coderabbit_public_assets/pre-merge-checks-passed.svg)&nbsp;Linked Issues check | [`#100`] Requirements and the head code match:<br>1. The feature accepts only the listed request shapes. The rule in config/app.yml sets `methods: ['GET', 'HEAD']`. It c… |
| ![Passed](https://storage.googleapis.com/coderabbit_public_assets/pre-merge-checks-passed.svg)&nbsp;Out of Scope Changes check | The reviewed changes fall within `#100`. The diff touches two product files and their tests:<br>- `config/app.yml`: the feature rule only (`#100` core fix).<br>- `src/feature.sh`: one… |
| ![Passed](https://storage.googleapis.com/coderabbit_public_assets/pre-merge-checks-passed.svg)&nbsp;Description check | The description is thorough and follows the repository template. It has Summary, Approach (chosen and rejected alternatives), Changes, Test plan, Pre-merge, and Rollback sections, plus a closing issue… |

<details>
<summary><strong>Full details: Title check</strong></summary>
<dl>
<dd>
<br>

**Explanation**

The title names the primary change and matches the changeset. It is specific. The version label and issue number are extra noise but do not make it misleading.

</dd>
</dl>
</details>

<details>
<summary><strong>Full details: Linked Issues check</strong></summary>
<dl>
<dd>
<br>

**Explanation**

[`#100`] Requirements and the head code match:
1. The feature accepts only the listed request shapes. The rule in config/app.yml sets `methods: ['GET', 'HEAD']` and covers two resource shapes.
2. Everything else is refused. A second rule with no method or resource filter catches all other requests.
3. Unused options are disabled in `config/app.yml`.
4. Guard test. The issue asks for a test against widening the rule. The PR adds `tests/feature.bats`. I did not open this test file. Its content and pass results come from the PR summary and description, so they are not independently verified.

Parent epic `#99` is context only and needs no separate work.

</dd>
</dl>
</details>

<details>
<summary><strong>Full details: Out of Scope Changes check</strong></summary>
<dl>
<dd>
<br>

**Explanation**

The reviewed changes fall within `#100`. The diff touches two product files and their tests:
- `config/app.yml`: the feature rule only (`#100` core fix).
- `src/feature.sh`: one setting line and a comment explaining it (`#100`).
- `tests/feature.bats` (new): regression tests for the rule. These support the objective.

No unrelated code change appears in the reviewed diff. The PR description's process notes are not code changes and do not affect scope.

</dd>
</dl>
</details>

<details>
<summary><strong>Full details: Description check</strong></summary>
<dl>
<dd>
<br>

**Explanation**

The description is thorough and follows the repository template. It has Summary, Approach (chosen and rejected alternatives), Changes, Test plan, Pre-merge, and Rollback sections, plus a closing issue reference (Closes `#100`). The Test plan lists concrete commands and results. The template's Pre-merge checkboxes are left unchecked, which is expected because those items are still pending.

</dd>
</dl>
</details>

</dd>
</dl>
</details>

<!-- pre_merge_checks_walkthrough_end -->
<!-- finishing_touch_checkbox_start -->

<details>
<summary><strong>Finishing Touches</strong></summary>
<dl>
<dd>
<br>

<details open>
<summary><strong>Generate unit tests</strong></summary>
<dl>
<dd>
<br>

- [ ] <!-- {"checkboxId": "6ba7b810-9dad-11d1-80b4-00c04fd430c8", "radioGroupId": "utg-output-choice-group-7890738608"} --> Commit to this branch
- [ ] <!-- {"checkboxId": "f47ac10b-58cc-4372-a567-0e02b2c3d479", "radioGroupId": "utg-output-choice-group-7890738608"} --> Create a new PR

</dd>
</dl>
</details>

</dd>
</dl>
</details>

<!-- finishing_touch_checkbox_end -->

<!-- autopilot:start -->
- [ ] <!-- {"checkboxId":"2708ad07-9f24-4260-9c11-7dc76a49f2e3"} --> <strong title="Keep fixing CodeRabbit findings and required CI, and resolving merge conflicts">Autofix</strong> · Keep fixing CodeRabbit findings and required CI, and resolving merge conflicts
<!-- autopilot:end -->

<!-- verify_invitation_start -->
### CodeRabbit Verify

- [ ] <!-- {"checkboxId":"run-qa-agent"} --> Set up Verify and test this PR
<!-- verify_invitation_end -->
