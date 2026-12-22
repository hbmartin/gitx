"""Read-only reports. These projections never supply verification evidence."""
from __future__ import annotations

import datetime as dt
import json
import math
import os
import platform
import shutil
import statistics
import subprocess

import workflow_session as session


def context(root):
    try:
        free = shutil.disk_usage(root).free
    except OSError:
        free = None
    try:
        sdk = subprocess.check_output(["xcrun", "--sdk", "macosx", "--show-sdk-build-version"],
                                      stderr=subprocess.DEVNULL, timeout=5, text=True).strip()
    except (OSError, subprocess.SubprocessError):
        sdk = None
    return {"freeBytes": free, "architecture": platform.machine(), "sdkBuild": sdk,
            "runner": "actions" if os.getenv("GITHUB_ACTIONS") else "local"}


def snapshot(run):
    """Project the previous attempt before the coordinator replaces any step."""
    result = {key: run.get(key) for key in (
        "runId", "attemptId", "attemptStartedAt", "startedAt", "finishedAt", "attemptDurationSeconds",
        "resourceWaitSeconds", "executedChecks", "reusedChecks", "selectedChecks", "selection",
        "status", "firstFailureAt", "exitCode", "interruption", "category", "timingContext")}
    result["pendingChecks"] = dict(run.get("pendingChecks", {}))
    result["steps"] = [{key: step[key] for key in (
        "name", "runId", "toolchain", "startedAt", "finishedAt", "durationSeconds", "status", "resourceWaitSeconds",
        "exitCode", "receipt", "lastAttempt", "executionReason", "evidenceStatus", "checkpoint",
        "commandIdentity", "evidenceProblems", "outputs", "fixtureReceiptIdentity") if key in step}
        for step in session.active_workflow_steps(run)]
    return result


def instant(value):
    try:
        date = dt.datetime.fromisoformat(value.replace("Z", "+00:00"))
        if date.tzinfo:
            return date.timestamp()
    except (AttributeError, ValueError, TypeError, OverflowError, OSError):
        pass
    return None


def seconds(value):
    return round(value, 3) if type(value) in (int, float) and math.isfinite(value) and value >= 0 else None


READ_ERRORS = (OSError, ValueError, AttributeError, KeyError, TypeError, RuntimeError, subprocess.SubprocessError)


def diagnostic_paths(root, step):
    """Only look under the managed run ID, including exits without a final receipt."""
    if step.get("receipt"):
        yield session.workflow_receipt_path(root, step["receipt"])
        return
    run_id = step.get("runId")
    if session.valid_run_id(run_id):
        base = session.verification_artifact_root(root)
        for path in (base / run_id / "receipt.json", base / "Coordination" / (run_id + ".json")):
            yield session.workflow_receipt_path(root, path)


def fixture_children(root, step, manifest):
    if step.get("name") != "fixture-stability":
        return
    parent = step.get("runId") or manifest.get("runId")
    if not session.valid_run_id(parent):
        return
    listed = {item.get("runId") for item in manifest.get("fixtureRuns", []) if isinstance(item, dict)}
    for preset in session.FIXTURE_PRESETS:
        for number in session.FIXTURE_REPETITIONS:
            run_id = f"{parent}-{preset}-{number}"
            item = {"runId": run_id, "name": preset, "repetition": number}
            if run_id in listed or any(path.is_file() for path in diagnostic_paths(root, item)):
                yield item


def read_diagnostic(root, step):
    last = None
    for path in diagnostic_paths(root, step):
        last = path
        if path.is_file():
            child = json.loads(path.read_text())
            if not isinstance(child, dict):
                raise ValueError("Malformed child receipt")
            return path, child
    raise ValueError("Missing receipt: " + str(step.get("receipt") or last))


XCODE_CHECKS = {"debug-test-build", "release-test-build", "release-contracts", "correctness", "core",
                "forgekit", "address-undefined", "thread-sanitizer", "ui", "performance", "analyze",
                "version-contract", "stage-debug"}


def child_data(root, step, tests):
    child = {}
    data = {"childStatus": "unknown", "receipt": step.get("receipt")}
    native = step.get("name") in XCODE_CHECKS or step.get("repetition") is not None
    if not data["receipt"] and step.get("name") == "whitespace":
        return data
    if not native and not step.get("runId") and not data["receipt"] and step.get("name") != "fixture-stability":
        # Older inline checks have only a workflow interval.
        return data
    try:
        path, child = read_diagnostic(root, step)
        if native and path.name != "receipt.json":
            data["problem"] = "Coordination metadata lacks native build wait records"
        invocation = child.get("invocation", {})
        products = child.get("evidence", {}).get("products")
        phases, outcomes = [], []
        data.update(childStatus=child.get("status", "unknown"), childExitCode=child.get("exitCode"),
                    phases=phases, receipt=str(path),
                    toolchain=child.get("toolchain"), host=child.get("host"),
                    productFiles=sum(v.get("files", 1) for v in products.values()) if isinstance(products, dict) else None,
                    invocation={k: invocation.get(k) for k in (
                        "preset", "configuration", "compilationCache", "signingMode", "coverageGate", "destination")})
        for phase in child.get("steps", []):
            entry = {"name": phase.get("name"), "seconds": seconds(phase.get("durationSeconds")),
                     "status": phase.get("status"), "exitCode": phase.get("exitCode"), "counts": phase.get("testCounts")}
            supervisor = phase.get("supervisorCommand") or []
            if phase.get("reusedFrom"):
                # Older analyzer receipts copied the original command and lease.
                entry["reused"] = True
            elif "sharedBuildWait" in phase or "--xcode-build" in supervisor:
                wait = phase.get("sharedBuildWait")
                entry["sharedBuildWait"] = ({"startedAt": wait.get("startedAt"), "durationSeconds": seconds(wait.get("durationSeconds"))}
                                            if isinstance(wait, dict) else None)
            phases.append(entry)
            if tests and phase.get("xcresult"):
                import regression_guardrails as guard
                try:
                    result = session.owned_result_path(root, path, phase["xcresult"])
                    if not result.is_dir():
                        raise ValueError("Result bundle unavailable")
                    cases = guard.collect_test_outcomes(guard.report_xcresult.run_xcresulttool(result, "tests"))
                    outcomes.extend(cases)
                    entry["testEvidence"] = "read" if cases else "empty"
                except READ_ERRORS:
                    entry.update(testEvidence="unavailable", result=phase.get("xcresult"))
        data["executions"] = outcomes or None
    except READ_ERRORS:
        data["problem"] = "Child receipt missing, malformed or outside its managed root"
    if step.get("repetition") is not None:
        data["leaseWait"] = None
        try:
            wrapper = session.verification_artifact_root(root) / "Coordination" / (step["runId"] + ".json")
            _, record = read_diagnostic(root, {"receipt": str(wrapper)})
            if record.get("runId") == step["runId"]:
                data["leaseWait"] = {"startedAt": record.get("startedAt"),
                                     "durationSeconds": seconds(record.get("resourceWaitSeconds"))}
        except READ_ERRORS:
            pass
    if step.get("name") == "fixture-stability":
        data["fixtureOutcome"] = child.get("fixtureOutcome", "incomplete")
        try:
            data["repetitions"] = [item | child_data(root, item, tests)
                                   for item in fixture_children(root, step, child)]
        except READ_ERRORS:
            data.update(repetitions=[], fixtureOutcome="unavailable")
    return data


def unfinished(run):
    pending = dict(run.get("pendingChecks", {}))
    for item in (run.get("interruption") or {}).get("unrecordedChecks", []):
        pending[item["name"]] = pending.get(item["name"], {}) | item
    return list(pending.values())


def builds_xcode_products(step, child):
    """A SwiftPM test snapshots DerivedData but cannot have rebuilt it."""
    invocation = child.get("invocation")
    preset = invocation.get("preset") if isinstance(invocation, dict) else None
    if preset is None:
        return step.get("name") not in {"core", "forgekit", "analyze", "interop", "static", "whitespace", "fixture-stability"}
    return preset in ("build", "build-tests", "archive", "smoke", "test:host-preflight", "test:correctness",
                      "test:ui", "test:performance", "test:address-undefined", "test:thread-sanitizer",
                      "test:version-contract")


def unpublished_writes(root, step, child):
    """Use path hints only for uncertainty. Never inspect an unvalidated cache."""
    if step.get("name") in {"interop", "static", "whitespace", "fixture-stability"}:
        return
    checkpoint = step.get("checkpoint")
    writes = checkpoint.get("writes") if isinstance(checkpoint, dict) else None
    for item in writes if isinstance(writes, list) else ():
        if isinstance(item, dict) and isinstance(item.get("kind"), str) and isinstance(item.get("path"), str):
            if item["kind"] != "products" or builds_xcode_products(step, child):
                yield item["kind"], item["path"]
    paths = child.get("buildPaths") or child.get("paths")
    run_id = step.get("runId") or child.get("runId")
    if not paths and session.valid_run_id(run_id):
        try:
            coordination = session.verification_artifact_root(root) / "Coordination" / (run_id + ".json")
            _, owner = read_diagnostic(root, {"receipt": str(coordination)})
            if owner.get("runId") == run_id:
                paths = owner.get("paths")
        except READ_ERRORS:
            return
    if isinstance(paths, dict):
        invocation = child.get("invocation")
        preset = invocation.get("preset") if isinstance(invocation, dict) else None
        # Shared path configuration also lists caches this preset never writes.
        if builds_xcode_products(step, child) and isinstance(paths.get("derivedData"), str):
            yield "products", paths["derivedData"]
        package = preset in ("test:core", "test:forgekit") or step.get("name") in ("core", "forgekit")
        if package and isinstance(paths.get("swiftPM"), str):
            yield "packages", paths["swiftPM"]


def ownership_rows(root, attempts):
    """Read every accessible writer without granting it any reuse authority."""
    groups, uncertain, errors, seen = {}, {}, [], set()
    rebuilt = {}

    def inspect(step, toolchain, attempt_index, reused, owner=None):
        name = owner or step.get("name", "unknown")
        child, path = {}, step.get("receipt")
        try:
            path, child = read_diagnostic(root, step)
            if path in seen:
                return
            seen.add(path)
            session.validate_evidence_paths(root, path, child, step.get("toolchain") or toolchain)
            stamp = instant(child.get("finishedAt") or step.get("finishedAt"))
            writes = [(kind, cache, value) for kind, cache, value in session.cache_writes(child, root)
                      if kind != "products" or builds_xcode_products(step, child)]
            for kind, cache, value in writes:
                when = stamp if stamp is not None else float("-inf")
                groups.setdefault((kind, cache), []).append((when, value, name, str(path)))
                if not reused and stamp is not None and child.get("status") == "passed" and value is not None:
                    rebuilt[kind, cache] = attempt_index
            # A killed wrapper may leave only a running receipt, with its
            # resolved paths but without a published product snapshot.
            if child.get("status") != "passed" or step.get("status") in {"failed", "interrupted", "running"}:
                for kind, cache in sorted(set(unpublished_writes(root, step, child))):
                    if not any(k == kind for k, _, _ in writes):
                        uncertain.setdefault((kind, cache), []).append(
                            {"check": name, "receipt": str(path), "completed": stamp,
                             "attemptIndex": attempt_index, "state": "incomplete"})
        except READ_ERRORS as error:
            errors.append({"state": "unknown", "check": name, "receipt": str(path or step.get("runId", "")),
                           "reason": str(error), "recordedPaths": child.get("buildPaths", {})})
            for key in sorted(set(unpublished_writes(root, step, child))):
                uncertain.setdefault(key, []).append(
                    {"check": name, "receipt": str(path), "completed": instant(step.get("finishedAt")),
                     "attemptIndex": attempt_index, "state": "unavailable"})
        if step.get("name") == "fixture-stability":
            try:
                for leaf in fixture_children(root, step, child):
                    inspect(leaf, toolchain, attempt_index, reused, owner=name)
            except READ_ERRORS as error:
                errors.append({"state": "unknown", "check": name, "receipt": str(path), "reason": str(error)})

    for attempt_index, run in enumerate(attempts):
        toolchain = (run.get("selection") or {}).get("toolchain")
        for step in [*session.active_workflow_steps(run), *unfinished(run)]:
            if step.get("receipt") or step.get("runId"):
                reused = step.get("name") in (run.get("reusedChecks") or [])
                inspect(step, toolchain, attempt_index, reused)
    rows = session.cache_trace({}, root, observations=groups)
    by_key = {(row["kind"], row["path"]): row for row in rows}
    for key, writers in uncertain.items():
        row = by_key.get(key)
        if row is None:
            row = {"kind": key[0], "path": key[1], "writers": []}
            rows.append(row)
        latest = max((item["completed"] for item in row["writers"] if item["completed"] is not None), default=None)
        # No timestamp can order a killed process within its attempt. A fresh
        # snapshot in a subsequent attempt does bound it. Reuse does not.
        if latest is None or any(item["attemptIndex"] >= rebuilt.get(key, -1)
                                 and (item["completed"] is None or item["completed"] >= latest)
                                 for item in writers):
            row.update(state="uncertain", latest=[], reason="Writer did not publish a complete product snapshot")
        row["writers"].extend(writers)
    return rows + errors


def incomplete_timing(item):
    """A supervisor timeout can preempt publication of its lease wait."""
    def unfinished_command(status, exit_code):
        return exit_code == 124 or status in ("running", "interrupted", "cancelled", "timed-out", "timeout")

    if item.get("problem") or item.get("fixtureOutcome") == "unavailable":
        return True
    if item.get("receipt") and item.get("childStatus") not in ("passed", "failed", "invalid", "blocked"):
        return True
    if unfinished_command(item.get("status"), item.get("exitCode")) or unfinished_command(
            item.get("childStatus"), item.get("childExitCode")):
        return True
    return any(unfinished_command(phase.get("status"), phase.get("exitCode"))
               for phase in item.get("phases", []) if not phase.get("reused"))


def execution_intervals(start, end, initial_wait, check):
    """Subtract waits on their actual timeline, including nested Xcode builds."""
    if None in (start, end, initial_wait) or end < start + initial_wait:
        return None
    waits = []
    for item in [check, *check.get("repetitions", [])]:
        if incomplete_timing(item):
            return None
        recorded = [p["sharedBuildWait"] for p in item.get("phases", []) if "sharedBuildWait" in p]
        if "leaseWait" in item:
            recorded.append(item["leaseWait"])
        total = 0
        for wait in recorded:
            if not wait:
                return None
            stamp, duration = instant(wait.get("startedAt")), seconds(wait.get("durationSeconds"))
            if stamp is None or duration is None or stamp < start or stamp + duration > end + .001:
                return None
            waits.append((stamp, min(end, stamp + duration)))
            total += duration
        if item is not check:
            item["waitSeconds"] = seconds(total)
    cursor, work = start + initial_wait, []
    for begin, finish in sorted(waits):
        if begin > cursor:
            work.append((cursor, begin))
        cursor = max(cursor, finish)
    if cursor < end:
        work.append((cursor, end))
    return work


def attempt(root, run, tests):
    intervals, checks = [], []
    measured = 0
    executed = run.get("executedChecks")
    known = isinstance(executed, list)
    for step in session.active_workflow_steps(run):
        name = step.get("name")
        reused = name in (run.get("reusedChecks") or [])
        if not reused and known and name not in executed:
            continue
        checks.append({"name": name, "status": step.get("status"), "exitCode": step.get("exitCode"),
                       "action": "reused" if reused else "executed",
                       "reason": (step.get("lastAttempt") or {}).get("reason", step.get("executionReason")),
                       "waitSeconds": seconds(step.get("resourceWaitSeconds")),
                       "durationSeconds": None if reused else seconds(step.get("durationSeconds")),
                       "start": step.get("startedAt"), "end": step.get("finishedAt"),
                       **child_data(root, step, tests)})
        if reused:
            continue
        start, end = instant(step.get("startedAt")), instant(step.get("finishedAt"))
        duration = seconds(step.get("durationSeconds"))
        wait = seconds(step.get("resourceWaitSeconds", 0))
        if start is None and not step.get("startedAt") and name == "whitespace" and end is not None and duration is not None:
            start = end - duration
        work = execution_intervals(start, end, wait, checks[-1])
        if work is not None:
            intervals.extend(work)
            measured += 1
            checks[-1]["waitSeconds"] = seconds(max(0, end - start - sum(b - a for a, b in work)))
        else:
            checks[-1]["waitSeconds"] = None
    busy = overlap = 0
    last = float("-inf")
    for start, end in sorted(intervals):
        busy += max(0, end - max(last, start))
        overlap += max(0, min(last, end) - start)
        last = max(last, end)
    pending = unfinished(run)
    for step in pending:
        checks.append({"name": step.get("name"), "action": "unrecorded", "status": step.get("status"),
                       **child_data(root, step, tests)})
    complete = (known and measured == len(executed) and not pending
                and run.get("status") in {"passed", "failed", "invalid"} and bool(run.get("finishedAt")))
    return {"id": run.get("attemptId"), "status": run.get("status", "unknown"),
            "startedAt": run.get("attemptStartedAt") or run.get("startedAt"), "finishedAt": run.get("finishedAt"),
            "waitSeconds": seconds(run.get("resourceWaitSeconds")), "durationSeconds": seconds(run.get("attemptDurationSeconds")),
            "busySeconds": seconds(busy) if complete else None, "overlapSeconds": seconds(overlap) if complete else None,
            "checks": checks, "context": run.get("timingContext"), "category": run.get("category")}


def report(root, path, tests=False, ownership=False):
    path = session.workflow_receipt_path(root, path, workflow=True)
    run = json.loads(path.read_text())
    if not isinstance(run, dict) or run.get("runId") != path.parent.name:
        raise ValueError("Unknown workflow identity")
    start, end = instant(run.get("startedAt")), instant(run.get("finishedAt"))
    history = run.get("attemptHistory", [])
    selection = run.get("selection", {})
    inputs = run.get("inputsBefore", {})
    attempts = [attempt(root, item, tests) for item in [*history, run]]
    trace = ownership_rows(root, [*history, run]) if ownership else None
    identifiers = {t["identifier"] for a in attempts for c in a["checks"]
                   if c["action"] == "executed" for item in [c, *c.get("repetitions", [])]
                   for t in item.get("executions") or []}
    return {"schemaVersion": 1, "deliveryEligible": False, "run": run["runId"], "status": run.get("status"),
            "wallSeconds": seconds(end - start) if None not in (start, end) else None,
            "unknownPriorAttempts": max(0, len(run.get("resumeHistory", [])) - len(history)),
            "profile": run.get("profile"), "jobs": selection.get("jobs"), "checks": run.get("selectedChecks"),
            "selectors": selection.get("testSelectors"), "source": inputs.get("source"), "head": inputs.get("head"),
            "toolchain": selection.get("toolchain"), "distinctObservedTests": len(identifiers) or None,
            "attempts": attempts, "currentOwnership": trace, "problems": run.get("evidenceProblems", [])}


def samples(values):
    values = sorted(values)
    return {"seconds": values, "median": statistics.median(values) if values else None,
            "p95": values[math.ceil(.95 * len(values)) - 1] if len(values) >= 20 else None}


def command(args):
    reports = []
    for name in args.runs:
        if not session.valid_run_id(name):
            raise ValueError("Invalid workflow ID")
        path = session.verification_artifact_root() / name / "workflow.json"
        try:
            reports.append(report(session.ROOT, path, args.tests, args.ownership))
        except (OSError, ValueError, TypeError, KeyError, AttributeError, RuntimeError):
            reports.append({"run": name, "status": "unknown"})
    output = {"deliveryEligible": False, "reports": reports}
    if args.scenario:
        # Supplied in actual execution order, alternating AB and BA pairs.
        if len(reports) % 2 or len(set(args.runs)) != len(reports):
            raise ValueError("Supply whole reference/candidate pairs with distinct run IDs")
        left, right, excluded = [], [], []
        for index in range(0, len(reports), 2):
            a, b = reports[index:index + 2]
            if index % 4:
                a, b = b, a
            if (any(r.get("status") != "passed" or r.get("wallSeconds") is None for r in (a, b))
                    or any(a.get(k) != b.get(k) for k in ("checks", "profile", "jobs", "selectors", "toolchain"))):
                excluded.append([a["run"], b["run"]])
                continue
            left.append(a["wallSeconds"])
            right.append(b["wallSeconds"])
        output.update(scenario=args.scenario, reference=samples(left), candidate=samples(right), excludedPairs=excluded)
    print(json.dumps(output, indent=2, sort_keys=True))
    return 0
