# Codex Orchestrator Plugin

Codex Orchestrator connects Antigravity and Codex CLI for independent planning, bounded implementation, and evidence-based review. It works in Git, Perforce, and non-VCS directories.

## Install

```bash
agy plugin install https://github.com/vladSirin/codex-orchestrator
```

Requires `PowerShell 7+` (`pwsh`, cross-platform) or `Windows PowerShell 5.1`, plus an authenticated `codex` CLI on `PATH`.

## Components

- [Host routing rules](rules/AGENTS.md) and the [orchestration skill](skills/codex-orchestrator/SKILL.md)
- [PowerShell dispatcher](skills/codex-orchestrator/scripts/codex-dispatch.ps1) and [test suite](skills/codex-orchestrator/scripts/test-codex-dispatch.ps1)
- [Two-Axis review schema](skills/codex-orchestrator/schemas/two-axis-review.schema.json) and [adversarial review template](skills/codex-orchestrator/prompts/adversarial-review.md)

## Workflow

1. Read the active repository's `AGENTS.md` / `CLAUDE.md` and workflow plugin instructions. They define spec and ticket gates, invariant paths, coding rules, preflight validators, and review-evidence formats.
2. For a non-trivial plan, start a fresh `read-only` Codex job using `-Model latest-astra -ReasoningEffort high`, the user's verbatim request, and neutral context. Draft the host plan independently and compare both plans. The `latest-astra` alias resolves through the local Codex model cache.
3. Delegate one implementation, research, or review job per run. Use a brief with `<task>`, `<scope>`, `<constraints>`, `<verification_loop>`, `<grounding_rules>`, and `<structured_output_contract>`. Prefer exact paths, symbols, and commands over large pasted files. Delegate a one- or two-file script or source change after more than two edit/test cycles in the same session. Keep interactive GUI and hardware MCP servers host-owned unless explicitly configured otherwise.
4. Inspect the actual changes and run the project's checks independently. If `failure_kind == "quota_exhausted"`, warn the user prominently (quoting `quota_detail` verbatim and reporting `quota_resets_at` when present), inspect workspace/VCS state for any partial edits, and take over directly in the host until `quota_resets_at` (or 60 minutes after `completed_at` if empty), then automatically resume dispatching Codex once current local time passes that point (unless the user explicitly asks to retry earlier or keep skipping it). For all other dispatch or output failures, report the failure and actionable stderr, then stop without falling back to host implementation. Quote Codex's evidence verbatim and retain its observation and inference labels.
5. Start Round 1 with a fresh `read-only` Codex review at `xhigh`. Use **Dual-Layer** review for source code and governance or invariant files, including `AGENTS.md`, `CLAUDE.md`, CI/validation scripts, build/project manifests, and repository-defined invariant paths. Add independent host Standards and Spec review on the same pinned evidence. Use **Codex-Only** for non-invariant docs, scratch/spec cleanups, routine Markdown, and standalone helper/automation scripts. Run required docs alignment in read-only Codex.
6. Verify each BLOCKING finding before resuming implementation. Run at most two automatic fix rounds. Resume the original reviewer for affected axes. Include the originating host reviewer for host blockers, and re-engage the host if fixes add source files or change public signatures or architecture. Hand back separate Standards and Spec results and the verification evidence.

Use `xhigh` for core code and invariant implementation and all reviews, `high` for non-invariant docs and cleanups, helper scripts, tooling, and deep research, and `medium` for quick lookups and simple single-script tweaks. The dispatcher uses the configured Codex effort if you omit `-ReasoningEffort`. Fresh `workspace-write` uses `--approve-for-me` by default. Use `-StrictSandbox` for `-s workspace-write`.

## Workspace and VCS

| Workspace | Host preparation and verification |
| --- | --- |
| Git | Use a named branch. Inspect `git status --short`, `git diff`, and `git diff --cached` where relevant. Capture in-scope untracked files separately. Push, merge, and PR creation require human approval. |
| Perforce | Use a named pending CL. Inspect `p4 opened` and `p4 diff -du`. If needed and authorized, put in-scope files in the named CL with `p4 reopen -c <CL> <file>` or `p4 add -c <CL> <file>`. Submit requires human approval. |
| None | Record a baseline in the working directory, compare in-scope file contents, and run the applicable checks. |

The dispatcher checks the Perforce client root first. A nested `.git` directory or worktree file below that root gives Git priority only if the Git probe confirms a working tree. If that probe fails inside a matching Perforce root, the dispatcher uses Perforce. If neither VCS is detected, it reports `none`. Git probes use `--no-optional-locks` to avoid updating the index.

Check `vcs_delta.snapshot_ok` before using the status delta. If either snapshot failed, `before_ok` and `after_ok` show which capture failed and the delta contains no additions or removals. Use the content diff or file baseline to verify edits to files that were already modified.

## Script usage

Use PowerShell and a Codex CLI on `PATH`. Use a CLI version that supports `--output-schema` on `codex exec resume` if you need structured resume. Run these examples from the plugin root.

```powershell
$skill = (Resolve-Path ./skills/codex-orchestrator).Path
$dispatch = Join-Path $skill 'scripts/codex-dispatch.ps1'
$schema = Join-Path $skill 'schemas/two-axis-review.schema.json'

# Git implementation on a prepared named branch.
pwsh -NoProfile -File $dispatch -WorkDir 'C:\work\git-project' `
  -Mode workspace-write -Role implement -ReasoningEffort xhigh -PromptFile 'C:\Temp\git-implementation.md'

# Perforce implementation in a prepared named pending changelist.
pwsh -NoProfile -File $dispatch -WorkDir 'C:\work\p4-project' `
  -Mode workspace-write -Role implement -ReasoningEffort xhigh -Changelist '4801' `
  -PromptFile 'C:\Temp\p4-implementation.md'

# Non-VCS research.
pwsh -NoProfile -File $dispatch -WorkDir 'C:\work\local-files' `
  -Mode read-only -Role research -ReasoningEffort high -PromptFile 'C:\Temp\research.md'

# Fresh structured review on the Git branch.
pwsh -NoProfile -File $dispatch -WorkDir 'C:\work\git-project' -Mode read-only `
  -Role review -ReasoningEffort xhigh -PromptFile 'C:\Temp\review.md' -OutputSchema $schema

# Resume that review with a targeted delta.
pwsh -NoProfile -File $dispatch -WorkDir 'C:\work\git-project' -Mode read-only `
  -Role review -ReasoningEffort xhigh -ResumeLast -PromptFile 'C:\Temp\review-delta.md' -OutputSchema $schema
```

For an adversarial review, copy the [prompt template](skills/codex-orchestrator/prompts/adversarial-review.md) into your brief. Fill `{{TARGET_LABEL}}`, `{{USER_FOCUS}}`, and `{{CONTEXT_AND_DIFF}}`. Use `-OutputSchema` for a structured review, or run it as a Markdown review.

- **`-OutputSchema <file>`** passes an object-root JSON Schema to Codex and checks the final response for the expected shape and required fields. The dispatcher checks non-empty review text for the bundled Two-Axis schema. It compares numeric bounds exactly and requires numbers to fit a signed 64-bit integer or decimal without precision loss. For custom schemas, check any additional constraints before using the result. Missing, malformed, or invalid output sets `ok` to false, leaves `structured_output` null, reports the cause in `errors`, and skips the session-state update. `exit_code` records Codex's native code. A validation failure returns process code 1 when Codex returned 0.
- **`-ResumeLast -Role <role>`** selects the last successful session for the same normalized workspace directory, changelist (if supplied), and role. Roles are `implement`, `review`, `plan`, and `research`. If omitted, the role defaults to `implement` in `workspace-write` and `review` in `read-only`. Use `-SessionId <uuid>` to select a specific session. `-SessionId` and `-ResumeLast` require a verified session UUID. Preflight converts it to lowercase hyphenated format and rejects `--last` and arbitrary thread names with process code 1. Every successful Codex run requires `turn.completed`. It also requires a non-blank final message. Every resumed run requires a matching `observed_session_id` from `thread.started`. State updates require a successful run with an observed UUID.
- **`-StateFile <file>`** overrides `%TEMP%\codex-orchestrator\state.json`. The state key excludes the Git branch. Use separate state files or explicit session IDs for concurrent jobs or branches that share a key.
- **`-DryRun`** reports the argument list, schema path, and resume metadata without calling Codex or updating the state file. The real run writes `prompt.md`, `events.jsonl`, `stderr.log`, the last message when available, and `summary.json` (including `failure_kind`, `quota_exhausted`, `quota_detail`, `quota_resets_at`, and `completed_at`). If `-OutDir` already contains run artifacts, the dispatcher creates a unique child directory. Read `out_dir` and `artifacts` to locate the current run.

Run the local tests with `pwsh -NoProfile -File skills/codex-orchestrator/scripts/test-codex-dispatch.ps1`.

## Managing the plugin

Open [Codex Orchestrator](customization://codex-orchestrator) in Antigravity Customizations to enable or disable it.

## Version Log

| Version | Date | Summary |
| --- | --- | --- |
| 1.5.0 | 2026-11-27 | Added quota reset timestamp parsing (`quota_resets_at`, `completed_at`) in `codex-dispatch.ps1` and replaced permanent session-long host takeover with reset-aware cooldown and automatic Codex resumption. |
| 1.4.0 | 2026-11-26 | Added `quota_exhausted` failure classification (`failure_kind`, `quota_exhausted`, `quota_detail`) in `codex-dispatch.ps1` and automatic host takeover with prominent user warning when Codex usage quota is exhausted. |
| 1.3.0 | 2026-11-25 | Made the workflow project-agnostic with Git, Perforce, and non-VCS recipes. Added structured review output, scoped resume, adversarial review, XML briefs, and host failure and evidence rules. |
| 1.2.0 | 2026-11-25 | Added tiered review, docs alignment, originating-reviewer rules, reasoning effort tiers, iterative escalation, and batched verification. |
| 1.1.2 | 2026-11-24 | Added targeted delta re-review on affected axes. |
| 1.1.1 | 2026-11-24 | Clarified planning triggers, execution handoff, and pinned-diff review. |
| 1.1.0 | 2026-11-24 | Added auto-routing, parallel planning, dual-layer review, model alias resolution, and `ultra` effort support. |
| 1.0.0 | 2026-11-23 | Released the orchestration skill, dispatcher, and tests. |
