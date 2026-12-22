# Measuring GitX verification

Run `python3 scripts/dev_workflow.py timing RUN-ID` in the checkout that produced the receipt. Add `--tests` to enumerate XCTest outcomes from retained result bundles. The report is read-only, never authorizes delivery, and omits raw command lines and environment variables. Save JSON separately from the receipts under the ignored artifacts directory.

Read `wallSeconds` for elapsed time including interruptions. Each attempt has its own monotonic duration, wait, child phases and reasons. Busy time is the union of recorded execution intervals. Overlap is the sum of intervals less their union. Reuse contributes no execution time. A missing timestamp, expired bundle or legacy attempt without retained detail is unknown. A failed or interrupted run remains in the report.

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
