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

Keep Antigravity light so it stays sharp on framing, verification, and quality gating. Handle quick factual questions and routine 1–2 file edits in the host. If any routine 1–2 file host edit takes **more than two edit/test cycles**, hand the edit loop to a `workspace-write` Codex session and resume that session for subsequent work. Delegate multi-file codebase exploration and log-heavy bug triage (`read-only`, `research`) returning a compact, anchor-cited dossier; delegate spec/ticket/doc first-pass drafting, test authoring, core or invariant changes, 3+ file features or refactors (plus 1–2 file changes requiring test authoring or spec/doc drafting), complex debugging, and substantial helper/tooling work (`workspace-write`, `implement`) where Codex runs linters, tests, and a Standards/Spec self-check before handback so the host verifies once cleanly. Route coding, debugging, and research work to Codex rather than spawning host coding or research subagents — reserve host subagents for clean, independent Dual-Layer Standards & Spec reviews and host-owned GUI/browser tasks. Load [pre-review-adversarial-check](../pre-review-adversarial-check/SKILL.md) when live triage expands to 3+ files or crosses hosts/processes, before Round 1 review on stateful automation (e.g., CI/infra, daemon, scheduler, lock/lease, alert, or migration state-machine changes), or when a review loop reaches two automatic fix rounds: pause, split unrelated quick fixes when feasible, draft applicable invariant checks, and run read-only Codex planning before more edits. Honor explicit user routing.

Use the active repository's `AGENTS.md` / `CLAUDE.md` and any active workflow plugin for invariant path lists, spec and ticket gates, coding rules, preflight validators, and review-evidence formats. Complete any required gate before dispatching implementation. Keep stateful or interactive GUI and hardware MCP servers host-owned by default. This includes IDEs, engine editors, and browser automation. Delegate access only when explicitly configured.

| Job | Mode and role | Reasoning effort and model |
| --- | --- | --- |
| Dual Planning (independent Codex pass) | `read-only`, `plan` | `-Model latest-astra -ReasoningEffort high` |
| Multi-file exploration or log-heavy bug triage | `read-only`, `research` | Inherit Codex defaults |
| Core, invariant, 3+ file, or test/spec/doc drafting implementation | `workspace-write`, `implement` | Inherit Codex defaults |
| Round 1 review, delta re-review, or docs alignment | `read-only`, `review` | Inherit Codex defaults |
| Chores (quick lookups, routine doc cleanups, simple script tweaks, tiny doc-only delta re-checks) | `read-only` (`research`/`review`) or `workspace-write` (`implement`) | `-ReasoningEffort medium` (model inherited) |

The dispatcher inherits Codex's configured defaults whenever `-Model` and `-ReasoningEffort` are omitted. Use `-Model latest-astra -ReasoningEffort high` for Dual Planning, pass `-ReasoningEffort medium` for chores, and omit both flags for all other substantive work unless the user requests an explicit override. Fresh `workspace-write` runs use `--approve-for-me`. Add `-StrictSandbox` to select `-s workspace-write`.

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

Use a pointer-first brief with the user's goal, specific paths and symbols, acceptance criteria, and allowed commands. Store the brief outside the change. Use one job per call. Send a review, its fixes, and separate docs changes as distinct jobs. A docs alignment check can be part of a review. Declare feature criticality and trust boundaries in the brief (e.g., informational UX telemetry over trusted local producer logs vs. billing/security/invariant state machine) so implementation guarantees and review severity stay proportionate.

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
- **For all other failures (`dispatch_failed`, `validation_failed`, missing or malformed output):** Report the process code, relevant entries from `summary.errors`, and actionable lines from `artifacts.stderr` or the dispatcher's stderr. If `artifacts.stderr` reports `already has an active writer` on a resumed thread, stop automatic recovery if the failed run reported a mismatched or conflicting thread; otherwise wait for the active writer to finish and retry with explicit `-SessionId` using the original requested or previously verified session UUID rather than `-ResumeLast`, or start a fresh session with a separate `-StateFile` only for `read-only` or isolated-workspace runs (keep same-workspace `workspace-write` edits serialized). Otherwise, stop the job and await direction. Do not fall back to host implementation or repair malformed output into a verdict.

On success, verify the actual diff or file comparison and run the active project's preflight checks. Batch independent diff and check commands in one host call where practical. Preserve Codex evidence verbatim, including quotes, anchors, and observation and inference labels. Give any independent host verification its own attribution.

## 4. Review the pinned change

Capture the exact diff or file comparison once. Include new file contents, the target revision or baseline, and the acceptance source. Give reviewers the same pinned input. If using host review subagents, pass them that input directly.

| Round 1 scope | Review |
| --- | --- |
| Source code or governance/invariant files | **Dual-Layer.** Run a fresh read-only Codex review and an independent host Standards and Spec review. This includes `AGENTS.md`, `CLAUDE.md`, CI and validation scripts, build and project manifests, and all additional paths marked invariant by the repository. |
| Non-invariant docs, scratch and spec cleanups, routine Markdown, and standalone helper or automation scripts | **Codex-Only.** Use one fresh read-only Codex review inheriting Codex defaults (reserve `-ReasoningEffort medium` for tiny doc-only delta re-checks). A source or invariant change in the same scope takes the Dual-Layer route. |

For stateful automation changes, complete [pre-review-adversarial-check](../pre-review-adversarial-check/SKILL.md) (applicable invariants and boundary probes) before dispatching Round 1. Start fresh in Round 1 with `-Mode read-only -Role review`. Pass the declared criticality and trust model to reviewers so synthetic fault-injection on informational telemetry is not escalated past `WARNING`. On the Dual-Layer route, complete the host review in parallel before reading Codex's verdicts, and instruct the host reviewer to execute applicable adversarial boundary probes within authorized read-only scope (explicitly logging any probe that cannot run and how it affects confidence) and verify material doc claims against exact branch behavior rather than static diff reading alone. Keep the returned review session ID. Use [adversarial-review.md](./prompts/adversarial-review.md) for a focused challenge review. Replace `{{TARGET_LABEL}}`, `{{USER_FOCUS}}`, and `{{CONTEXT_AND_DIFF}}` with the target, user focus, and pinned evidence. The template supports Markdown and the [Two-Axis review schema](./schemas/two-axis-review.schema.json).

Report separate **Standards** and **Spec** verdicts and attribute each review to its source. Check BLOCKING findings against the pinned diff and observed evidence before acting. Route docs alignment to read-only Codex when the workflow requires it. Include it in a docs-only review or run a dedicated check against the final pinned change for a mixed change.

## 5. Resume targeted work and hand back

Resume implementation for confirmed blockers, with a maximum of **two automatic fix rounds** (at most two repair passes after Round 1, ending at Round 3). When fixing a parser or schema finding, harden the entire valid-record class (syntax, root shape, required keys, value types, and monotonic/bound invariants) in one pass instead of patching only the reported counterexample. Independently verify each fix. After two automatic fix rounds, stop automatic edits even if a blocker remains: update the applicable `pre-review-adversarial-check` invariant checks first, report the remaining blockers, and await explicit user direction before any further host edits, re-planning repair, or `workspace-write` delegation. Whenever the user authorizes continuing past the two-round automatic cap, bound that continuation to **one targeted fix plus one re-review pass** before stopping again with a clear fix-vs-defer recommendation. Resume the original read-only reviewer for the affected axes with the pinned delta, dispositions, and new evidence. For the host layer, resume the reviewer for an axis where it raised a BLOCKING finding or left an in-scope adversarial probe unverified, or when a fix adds source files, changes public signatures or architecture, or modifies docs/contracts it reviewed (do not re-engage a shell-less host reviewer solely for internal parser or runtime micro-fixes after it passed GREEN). Report any blockers that remain after two automatic fix rounds.

Hand back the verified changes, independent check results, separate Standards and Spec evidence in the project's format, and the final branch, CL, or directory status. Leave publication to the human approval step.

## Dispatcher recipes

The session usage hook shows tokens and estimated USD every five explicit user turns. For an on-demand report, run [session-usage.ps1](./scripts/session-usage.ps1) with `-ConversationId` and the direct `-TranscriptPath`.

Run these from the skill directory, or use absolute paths. Omit `-ReasoningEffort` and `-Model` to inherit Codex defaults; add `-ReasoningEffort medium` for chores.

```powershell
# Fresh Two-Axis review with structured output (inherits Codex defaults).
pwsh -NoProfile -File ./scripts/codex-dispatch.ps1 `
  -WorkDir 'C:\work\project' -Mode read-only -Role review `
  -PromptFile 'C:\Temp\review.md' -OutputSchema ./schemas/two-axis-review.schema.json

# Resume the latest successful review for the same workspace and role.
pwsh -NoProfile -File ./scripts/codex-dispatch.ps1 `
  -WorkDir 'C:\work\project' -Mode read-only -Role review -ResumeLast `
  -PromptFile 'C:\Temp\review-delta.md' -OutputSchema ./schemas/two-axis-review.schema.json

# Lightweight chore (quick read-only lookup or minor doc cleanup).
pwsh -NoProfile -File ./scripts/codex-dispatch.ps1 `
  -WorkDir 'C:\work\project' -Mode read-only -Role research -ReasoningEffort medium `
  -Prompt 'Locate callers of HandleTimeout and summarize'
```

- **`-OutputSchema <file>`** passes an object-root JSON Schema to Codex. The dispatcher checks shape, required fields, and non-empty review text for the bundled schema. It compares numeric bounds exactly and requires numbers to fit a signed 64-bit integer or decimal without precision loss. Check any additional constraints when using a custom schema. On validation failure, `structured_output` is null, `ok` is false, and `errors` gives the reason. The dispatcher skips the session-state update and returns 1 if Codex's native `exit_code` was 0. Use `artifacts` to read the current run. A reused `-OutDir` with existing artifacts gets a unique child directory.
- **`-ResumeLast -Role <role>`** selects the last successful session for the normalized `-WorkDir`, trimmed `-Changelist` (or `-`), and role. Roles are `implement`, `review`, `plan`, and `research`. The default is `implement` for `workspace-write` and `review` for `read-only`. Pass the same changelist on both runs if you used one. Use either `-ResumeLast` or `-SessionId <uuid>`. `-SessionId` and `-ResumeLast` require a verified session UUID. Preflight converts it to lowercase hyphenated format and rejects `--last` and arbitrary thread names with process code 1. Every successful Codex run requires `turn.completed`. It also requires a non-blank final message. Every resumed run requires a matching `observed_session_id` from `thread.started`. State updates require a successful run with an observed UUID.
- **`-StateFile <file>`** overrides the default `%TEMP%\codex-orchestrator\state.json`. The key uses the exact workspace directory and excludes the Git branch. Use an explicit session ID or a separate state file if work on different branches or jobs shares the same key. Keep an explicit review ID if a separate docs check runs under the same role.
- **`-DryRun`** prints the exact argument list and resolved metadata without calling Codex or updating session state. A dry run with `-ResumeLast` still requires a saved session. Summary metadata includes `failure_kind`, `quota_exhausted`, `quota_detail`, `quota_resets_at`, `completed_at`, `output_schema`, `role`, `state_key`, and `resumed_from_last`.
