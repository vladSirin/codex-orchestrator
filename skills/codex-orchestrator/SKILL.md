---
name: codex-orchestrator
description: >-
  Coordinate non-trivial planning, spec-driven implementation, deep research, and
  tiered Two-Axis review with Codex CLI. Use structured review output and resume
  bounded review and fix loops by workspace and role.
---

# Codex Orchestrator

Antigravity owns routing, workspace preparation, independent verification, and human handback. Codex runs one bounded planning, implementation, research, or review job at a time through [codex-dispatch.ps1](./scripts/codex-dispatch.ps1).

## Route the job

Handle quick factual questions and small local changes in the host. Delegate spec or ticket implementation, core or invariant changes, multi-file features and refactors, complex debugging, substantial helper/tooling work, and deep research. If a one- or two-file script or source change takes **more than two edit/test cycles**, hand the edit loop to a `workspace-write` Codex session and resume that session for subsequent work. Honor explicit user routing.

Use the active repository's `AGENTS.md` / `CLAUDE.md` and any active workflow plugin for invariant path lists, spec and ticket gates, coding rules, preflight validators, and review-evidence formats. Complete any required gate before dispatching implementation. Keep stateful or interactive GUI and hardware MCP servers host-owned by default. This includes IDEs, engine editors, and browser automation. Delegate access only when explicitly configured.

| Job | Mode and role | Reasoning effort |
| --- | --- | --- |
| Independent planning | `read-only`, `plan` | `high` with `-Model latest-astra` |
| Core code or invariant implementation | `workspace-write`, `implement` | `xhigh` |
| Non-invariant docs and cleanups, helper scripts, tooling | `workspace-write`, `implement` | `high`, or `medium` for simple single-script tweaks |
| Deep research or quick lookup | `read-only`, `research` | `high` for deep research, `medium` for quick lookups |
| Review, delta review, or docs alignment | `read-only`, `review` | `xhigh` |

The dispatcher inherits Codex settings when `-ReasoningEffort` is absent. Pass the effort explicitly if the installed default differs from the job tier. Fresh `workspace-write` runs use `--approve-for-me`. Add `-StrictSandbox` to select `-s workspace-write`.

## 1. Plan and prepare

For a non-trivial plan, launch a fresh Codex planning job first. Give it the user's verbatim request, neutral workspace and spec pointers, and a request for decisions, scope, risks, and verification commands. Draft the host plan independently. On successful completion, assess the differences using project evidence and merge the plans. In Plan Mode, put the dispatcher command in the execution plan so the execution turn uses the same routing.

Choose the active VCS from the project instructions and workspace evidence. Use authorized project commands to prepare the work.

| VCS | Prepare and verify |
| --- | --- |
| Git (`git`) | Use a named branch. Capture `git status --short` and `git diff`. Include `git diff --cached` and the contents of in-scope untracked files as applicable. Keep push, merge, and PR creation human-gated. |
| Perforce (`p4`) | Use a named pending changelist. Inspect `p4 opened` and pre-open in-scope files in the target CL as needed. Capture `p4 diff -du` and the contents of new files. After dispatch, move verified in-scope files opened in the default CL with `p4 reopen -c <CL> <file>` and add verified new files with `p4 add -c <CL> <file>`. Preserve unrelated opens. Keep `p4 submit` human-gated. |
| None (`none`) | Use a bounded non-VCS directory. Record the in-scope file list and a baseline before edits. Compare files directly and run the applicable checks before handback. |

The dispatcher checks the Perforce client root first. A nested `.git` directory or worktree file below that root gives Git priority only if the Git probe confirms a working tree. If that probe fails inside a matching Perforce root, the dispatcher uses Perforce. If neither VCS is detected, it reports `none`. Git probes disable optional locks. Check `vcs_delta.snapshot_ok` before using the delta. When a capture fails, `before_ok` and `after_ok` identify the failed capture and the delta contains no additions or removals. Verify actual content separately, including files that were already open or modified. Use an existing workspace unless the user authorizes a new client, worktree, or checkout.

## 2. Dispatch one job

Use a pointer-first brief with the user's goal, specific paths and symbols, acceptance criteria, and allowed commands. Store the brief outside the change. Use one job per call. Send a review, its fixes, and separate docs changes as distinct jobs. A docs alignment check can be part of a review.

```xml
<task>State the single job and intended outcome.</task>
<scope>Provide workspace, target files and symbols, and spec or ticket pointers.</scope>
<constraints>Set permissions, project rules, and scope limits.</constraints>
<verification_loop>List exact checks and a Standards/Spec self-check for implementation.</verification_loop>
<grounding_rules>Use observed evidence. Label inferences and verification gaps.</grounding_rules>
<structured_output_contract>State the requested format and required report fields.</structured_output_contract>
```

Use `-PromptFile` or `-Prompt`. For implementation, require the changed files, check results, assumptions, and blockers in the final report. Keep workspace edits serialized while Codex runs. When the host backgrounds the dispatch, wait for its completion notification.

## 3. Verify the result

Read the emitted summary and the full final message from `artifacts.last_message`, or from `artifacts.events` if the final-message file is absent. When a run fails (`ok: false`):

- **If `failure_kind == "quota_exhausted"` (`quota_exhausted: true`):** Do not ask — **warn the user prominently** that Codex quota is exhausted (quoting `quota_detail` verbatim and reporting `quota_resets_at` when present), inspect workspace/VCS state for any partial edits Codex may have left behind, and **take over and continue the work directly in the host** until `quota_resets_at` (or 60 minutes after `completed_at` if `quota_resets_at` is empty). Once current local time passes that point, **automatically resume dispatching Codex** on the next delegatable task (while honoring any explicit user request to retry Codex earlier or keep skipping it). Preserve all active repository rules, checks, and human-gated publication.
- **For all other failures (`dispatch_failed`, `validation_failed`, missing or malformed output):** Report the process code, relevant entries from `summary.errors`, and actionable lines from `artifacts.stderr` or the dispatcher's stderr. Stop the job and await direction. Do not fall back to host implementation or repair malformed output into a verdict.

On success, verify the actual diff or file comparison and run the active project's preflight checks. Batch independent diff and check commands in one host call where practical. Preserve Codex evidence verbatim, including quotes, anchors, and observation and inference labels. Give any independent host verification its own attribution.

## 4. Review the pinned change

Capture the exact diff or file comparison once. Include new file contents, the target revision or baseline, and the acceptance source. Give reviewers the same pinned input. If using host review subagents, pass them that input directly.

| Round 1 scope | Review |
| --- | --- |
| Source code or governance/invariant files | **Dual-Layer.** Run a fresh read-only Codex review and an independent host Standards and Spec review. This includes `AGENTS.md`, `CLAUDE.md`, CI and validation scripts, build and project manifests, and all additional paths marked invariant by the repository. |
| Non-invariant docs, scratch and spec cleanups, routine Markdown, and standalone helper or automation scripts | **Codex-Only.** Use one fresh read-only Codex review at `xhigh`. A source or invariant change in the same scope takes the Dual-Layer route. |

Start fresh in Round 1 with `-Mode read-only -Role review`. On the Dual-Layer route, complete the host review in parallel before reading Codex's verdicts. Keep the returned review session ID. Use [adversarial-review.md](./prompts/adversarial-review.md) for a focused challenge review. Replace `{{TARGET_LABEL}}`, `{{USER_FOCUS}}`, and `{{CONTEXT_AND_DIFF}}` with the target, user focus, and pinned evidence. The template supports Markdown and the [Two-Axis review schema](./schemas/two-axis-review.schema.json).

Report separate **Standards** and **Spec** verdicts and attribute each review to its source. Check BLOCKING findings against the pinned diff and observed evidence before acting. Route docs alignment to read-only Codex when the workflow requires it. Include it in a docs-only review or run a dedicated check against the final pinned change for a mixed change.

## 5. Resume targeted work and hand back

Resume implementation for confirmed blockers, with a maximum of two automatic fix rounds. Independently verify each fix. Resume the original read-only reviewer for the affected axes with the pinned delta, dispositions, and new evidence. For the host layer, resume the reviewer for an axis where it raised a BLOCKING finding. Re-engage the host if a fix adds source files or changes public signatures or architecture. Report any blockers that remain after two rounds.

Hand back the verified changes, independent check results, separate Standards and Spec evidence in the project's format, and the final branch, CL, or directory status. Leave publication to the human approval step.

## Dispatcher recipes

Run these from the skill directory, or use absolute paths.

```powershell
# Fresh Two-Axis review with structured output.
pwsh -NoProfile -File ./scripts/codex-dispatch.ps1 `
  -WorkDir 'C:\work\project' -Mode read-only -Role review -ReasoningEffort xhigh `
  -PromptFile 'C:\Temp\review.md' -OutputSchema ./schemas/two-axis-review.schema.json

# Resume the latest successful review for the same workspace and role.
pwsh -NoProfile -File ./scripts/codex-dispatch.ps1 `
  -WorkDir 'C:\work\project' -Mode read-only -Role review -ReasoningEffort xhigh -ResumeLast `
  -PromptFile 'C:\Temp\review-delta.md' -OutputSchema ./schemas/two-axis-review.schema.json
```

- **`-OutputSchema <file>`** passes an object-root JSON Schema to Codex. The dispatcher checks shape, required fields, and non-empty review text for the bundled schema. It compares numeric bounds exactly and requires numbers to fit a signed 64-bit integer or decimal without precision loss. Check any additional constraints when using a custom schema. On validation failure, `structured_output` is null, `ok` is false, and `errors` gives the reason. The dispatcher skips the session-state update and returns 1 if Codex's native `exit_code` was 0. Use `artifacts` to read the current run. A reused `-OutDir` with existing artifacts gets a unique child directory.
- **`-ResumeLast -Role <role>`** selects the last successful session for the normalized `-WorkDir`, trimmed `-Changelist` (or `-`), and role. Roles are `implement`, `review`, `plan`, and `research`. The default is `implement` for `workspace-write` and `review` for `read-only`. Pass the same changelist on both runs if you used one. Use either `-ResumeLast` or `-SessionId <uuid>`. `-SessionId` and `-ResumeLast` require a verified session UUID. Preflight converts it to lowercase hyphenated format and rejects `--last` and arbitrary thread names with process code 1. Every successful Codex run requires `turn.completed`. It also requires a non-blank final message. Every resumed run requires a matching `observed_session_id` from `thread.started`. State updates require a successful run with an observed UUID.
- **`-StateFile <file>`** overrides the default `%TEMP%\codex-orchestrator\state.json`. The key uses the exact workspace directory and excludes the Git branch. Use an explicit session ID or a separate state file if work on different branches or jobs shares the same key. Keep an explicit review ID if a separate docs check runs under the same role.
- **`-DryRun`** prints the exact argument list and resolved metadata without calling Codex or updating session state. A dry run with `-ResumeLast` still requires a saved session. Summary metadata includes `failure_kind`, `quota_exhausted`, `quota_detail`, `quota_resets_at`, `completed_at`, `output_schema`, `role`, `state_key`, and `resumed_from_last`.
