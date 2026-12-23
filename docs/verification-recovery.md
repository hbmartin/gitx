# Measuring GitX verification

Run `python3 scripts/dev_workflow.py timing RUN-ID` in the checkout that produced the receipt. Add `--tests` to enumerate XCTest outcomes from retained result bundles. The report is read-only, never authorizes delivery, and omits raw command lines and environment variables. Save JSON separately from the receipts under the ignored artifacts directory.

Read `wallSeconds` for elapsed time including interruptions. Busy time is the union of execution intervals after subtracting each child's lease wait. Overlap is the sum of those intervals less their union. Reuse and time spent waiting to publish an observed exit contribute no execution time. The report splits a check around each wait for the shared Xcode build lease, including waits inside fixture repetitions. Each check's `waitSeconds` includes its nested waits. A resumed analyzer counts only fresh work. The compiler phase's original wait stays with the earlier attempt.

Running and interrupted attempts retain their checks with unknown busy and overlap totals. An unavailable child receipt, missing build wait, missing repetition's Coordination receipt or queue timeout (exit 124) also leaves these totals unknown. The report preserves measured elapsed time and any available phase details. A legacy whitespace check can recover its start from its duration and finish time.

Fixture stability lists individual repetitions, including retained runs from a failed sequence. With `--tests`, a missing or unreadable result bundle marks that phase's `testEvidence` as unavailable. The check's status, toolchain, other phases and readable outcomes remain visible.

## Repeatable comparisons

Use isolated checkouts of the reference and candidate commits, on the same machine, SDK, configuration, signing mode and job count. Use one native owner. Keep scenario changes identical. Record the commands, edits, run IDs, measured disk use, background contention and CI queue time. Run short scenarios five times per variant and full scenarios at least three times per variant, alternating order. Include matching required integration runs. Keep failed samples in the report and investigate each exclusion. Only compare p95 with at least 20 comparable successful samples.

| Scenario | Procedure |
|---|---|
| cold, warm | Give each checkout its own new cache root. Time the first build, then repeat unchanged in that partition. Never purge a shared cache. |
| test-edit, source-edit | Repeat the same focused selector after changing one test body or one implementation in an isolated checkout. Confirm the intended file actually recompiles. |
| header, dependency, plan | Apply the same shared-input change on both sides, one kind per run. Check the expanded feedback selection and both build configurations. |
| coverage-only | Compare a fresh full run and a carried run on identical raised floors, including the final staged app. Record checkout setup separately. |
| late-failure, interrupted-analysis | Use the scheduler failure fixtures first. In a controlled run, interrupt only the owned command after the target phase starts. Resume explicitly. Compare the total and resumed work against a clean restart. |

Supply actual run IDs in execution order. For example, `python3 scripts/dev_workflow.py timing --scenario warm ref1 candidate1 candidate2 ref2` compares alternating pairs in one checkout. For independent roots, run reports in each root and compare corresponding JSON records. Confirm equivalent workloads and results manually before interpreting a difference. The tool excludes failed pairs and mismatched selections, retains their reports and never enables a faster mode.

## Before a coverage ratchet

1. Run `python3 scripts/dev_workflow.py verify --explain-reuse` on the committed source. An ineligible preview exits 76 and lists blockers. A clean preview cannot predict later product changes, resource contention or higher coverage floors.
2. When an unrelated nested checkout blocks reuse, `python3 scripts/dev_workflow.py prepare-checkout /absolute/new/directory` creates a detached clone of committed HEAD using recursive local Git dependencies. Supply a new path outside the source checkout. Parent symlinks such as macOS `/tmp` are supported. The destination itself must be absent. Fetch the fork's `origin/master` in the source checkout first. Preparation preserves the fork's tracking refs and fetch and push URLs without contacting GitHub. The command never copies untracked files, caches, edits or receipts. It leaves a partial destination for inspection if preparation fails.
3. Prepare ObjectiveGit using the usual bootstrap and update_libgit2 scripts in the clone. Keep locked package versions. Confirm the clone has the correct signing setup and enough space. Recheck eligibility. Use the same checkout for the source full run, reviewed floor commit, descendant verification and delivery. Use ordinary full verification when the original directory is required.
4. After committing the floor changes, run `python3 scripts/dev_workflow.py verify --explain-reuse --reuse-evidence SOURCE-ID`. This previews the actual lineage, check identities, product ownership and retained results. A successful preview is advisory. Execution repeats validation under leases.

## Coverage-only delivery

Use `verify --profile full --run-id source` to establish a complete passing workflow. From its full Debug correctness child, review `python3 scripts/check_coverage.py RESULT --receipt CHILD --propose-improvements REPORT`, record genuine improvements with `--record-improvements` and run the plain checker again. Commit only `scripts/coverage-baseline.json`. File or group membership changes and mixed evidence commits require fresh verification.

Run `python3 scripts/dev_workflow.py verify --explain-reuse --reuse-evidence source` to test the retained bundle against current policy, then `python3 scripts/dev_workflow.py verify --profile full --reuse-evidence source --run-id raised`. Use unique IDs. Both paths run the ordinary coverage checker. The delivery path retains its log and requires current static checks, interop, Debug and Release test builds, fixture stability, Release contracts, version verification and Debug staging. A missing original or changed product requires fresh verification. A missed floor is a failure to resolve before delivery.

## Inspecting a failed workflow

Use `python3 scripts/dev_workflow.py timing RUN-ID --ownership` before starting another build. Each partition lists its writers, completion times, current differences and the earlier snapshots that the final writer superseded. Equal wall times with different values are ambiguous. A later build can change the current comparison. An unavailable or expired receipt cannot establish what was on disk at the time of failure.

Ownership includes earlier attempts and interrupted checks. Repetitions belong to `fixture-stability`, with a separate receipt for each native run. A killed writer without a completion time leaves ownership uncertain until a later attempt rebuilds that partition and records a successful snapshot. Reusing an older result does not resolve the uncertainty. GitXCore and ForgeKit tests build SwiftPM products. Their snapshots of Xcode's DerivedData cannot establish a new writer for that partition. A missing receipt or mismatched cache override produces a diagnostic identifying the affected check. Restore the original cache settings to inspect that partition. Historical signing settings are unnecessary for reading checkpoints. Reusing them requires a matching signing context.

A successful step records a versioned checkpoint with the receipt identity, source, command, toolchain, completion, product manifest digests, result paths and staged outputs. The coordinator stores the checkpoint together with the step in its atomic workflow update. Failed steps and buffered exits without a coherent snapshot do not earn one. The history retains earlier references for diagnostics. The report has no authority to reuse results.

## Opt-in same-commit recovery

After inspecting a failed or interrupted full run, use `python3 scripts/dev_workflow.py verify --profile full --resume RUN-ID --selective-resume --cleanup-mode preview`. Match the original signing environment. Use `--jobs 2` for the parallel scheduler. Omit `--selective-resume` for the original conservative cache policy. Both schedulers validate checkpoints, inputs, child artifacts, fixture manifests and current products again before publication.

Interrupting a resume during receipt loading leaves the prior file intact. Unfinished checks retain only an existing native or Coordination receipt. Blocked checks and interrupted checks remain ineligible for reuse without triggering fixture reruns for a native test failure.

The opt-in path rechecks products at the point of reuse. A changed cache invalidates all its writers, including those connected through other shared product roots. Overlapping roots invalidate both groups. Launching a replacement retires the prior pass even if the new check cannot publish its final input snapshot. A failed check receives no checkpoint. A failed native plan still triggers fixture selection and a complete rerun of the affected plan. Uncertain scope, an untracked nested checkout, an invalid receipt or a changed dependency falls back to fresh execution. Check `recovery.rejected`, `lastAttempt` and the attempt history for the decision. If any decision is suspect, keep the evidence and start a new full workflow under a new run ID.
