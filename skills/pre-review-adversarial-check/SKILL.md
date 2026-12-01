---
name: pre-review-adversarial-check
description: >-
  Pre-review invariant design and adversarial boundary verification for stateful automation (CI/infra, daemon, scheduler, lock/lease, alert, or migration state-machine changes). Use when live triage expands to 3+ files or crosses hosts/processes, before Round 1 review on stateful automation, or when a review loop hits 2 automatic fix rounds.
---

# Pre-Review Adversarial Check

Compress multi-round review loops into 1-2 clean rounds by locking down applicable invariants and running adversarial counterexamples **before** Round 1 review.

## 1. Triage-to-CL Escalation & Atomicity
Activate whenever live triage reaches **3+ files** or spans **multiple hosts/processes**, before Round 1 on stateful automation (e.g., CI/infra, daemon, scheduler, lock/lease, alert, migration state-machine changes, or stateful hooks/telemetry readers with checkpoints or log parsers), or when a review loop reaches **two automatic fix rounds** (at most two repair passes after Round 1):
1. **Split unrelated deliverables** into separate CLs/PRs unless runtime coupling requires one atomic changeset.
2. **Design applicable invariants before edits:** Complete Section 2 below and run an upfront read-only planning pass before continuing implementation.
3. **Hard stop after two automatic fix rounds:** Stop automatic edits after two automatic fix rounds; update the applicable Section 2 invariants first, report remaining blockers, and await explicit user direction before any further host edits, re-planning repair, or `workspace-write` delegation.

## 2. Four-Category Invariant Checklist (Apply Relevant Categories Only)
Evaluate **each category touched by the change** and explicitly record non-applicable categories as `N/A`:

1. **Mutual Exclusion & Second-Actor Ordering** *(locks, leases, pid/sentinel files, drain loops)*
   - List every actor sharing the resource (e.g., pollers, sleep tasks, manual builders, crash-recovery writers).
   - Verify both overlap orders (`A holds -> B arrives` and `B acquires during A's drain wait`) plus mid-wait mutations (such as `.pending` journals or recovery fences re-checked *under* the held OS lock).
   - Distinguish an *admitted* peer holding an OS lock from a *waiting* peer blocked on another pause sentinel so waiters do not deadlock each other.

2. **Alert / Latch State Transitions** *(health collectors, hysteresis, cooldowns, recovery retries)*
   - Trace transitions across: active outage -> monitoring gap (e.g., `maint` / `unknown`) -> healthy, partial streaks across gaps, notifier failure & retry, relapse before/after cooldown while recovery retry is queued, legacy scoreboard migration, and orphan cleanup on partial fetches.
   - Advance delivery/cooldown latches **only after** the notifier confirms its documented success contract (e.g., process `exit 0` or HTTP 2xx receipt); track queued retries separately and retire stale episode latches cleanly on relapse.

3. **Time-Window, Rollover & External Scheduler Bounds** *(quiet windows, tick math, wake timers)*
   - Compute window duration *before* subtracting margins; apply rollover arithmetic (`+ 24h`) for supported overnight schedules while rejecting invalid boundaries (e.g., zero-length `Start == End`, `window <= margin`, negative margins, degenerate boundary collisions such as `WakeTime == Start`, wrap-order errors, and future clock skew beyond tolerance). Retain at least one valid overnight boundary probe when overnight schedules are supported.
   - When an external OS scheduler executes wake/timer work, verify live enabled task state (e.g., `Enabled`, `WakeToRun`, enabled triggers) and enforce that `NextRunTime` falls within tolerance of configured time and `<=` window end; pair disable steps across dependent tasks/monitors.

4. **Fail-Closed & Side-Effect Isolation** *(telemetry parsers, status writers, dry-run/drill modes)*
   - Fail closed on payloads or states violating the project schema or trust model (e.g., missing/corrupt files, `{}`, `null`, unexpected field types, unknown active sessions, or unattributed events matching substring prefixes instead of exact qualified task identity).
   - Isolate diagnostic/drill modes (such as `-DryRun` or wake drills) so expected refusals or drill failures never overwrite production health counters; validate optional embedded telemetry independently so malformed sub-payloads do not blank unrelated components.
   - Define and test one complete record-schema contract before Round 1 for any line-delimited log or telemetry parser: blank lines vs. malformed JSON/framing, non-object roots, missing `type`/required keys, empty `{}` sub-objects, wrong value types, and cumulative/monotonic counter bounds. Close the whole input class at once rather than patching single counterexamples after review.

## 3. Adversarial Pre-Check & Dual-Layer Reviewer Parity
Before dispatching Round 1 review:
1. Run targeted **adversarial counterexample probes** within authorized scope (e.g., AST-extracted harnesses or strict `bash` `set -euo pipefail` fixtures) covering every applicable category in Section 2—never rely on happy-path syntax checks or `-DryRun` alone. Missing reproducible read-only boundary checks block dispatch; if an environment/permission limit prevents a live hardware or external-host check (e.g., physical RTC wake or remote push), record the gap explicitly for post-review/operator verification rather than skipping silently.
2. When dispatching a **Host Review subagent** on a Dual-Layer route, instruct it to:
   - Execute applicable adversarial boundary probes within its authorized read-only scope (recording any probe that cannot run in sandboxed/read-only execution and how that affects the verdict);
   - Verify material doc claims (thresholds, rollbacks, opt-outs, exact conditions) directly against branch code.
