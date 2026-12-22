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


def child_data(root, step, tests):
    child = {}
    data = {"childStatus": "unknown", "receipt": step.get("receipt")}
    try:
        path, child = read_diagnostic(root, step)
        invocation = child.get("invocation", {})
        products = child.get("evidence", {}).get("products")
        phases, outcomes = [], []
        data.update(childStatus=child.get("status", "unknown"), phases=phases, receipt=str(path),
                    toolchain=child.get("toolchain"), host=child.get("host"),
                    productFiles=sum(v.get("files", 1) for v in products.values()) if isinstance(products, dict) else None,
                    invocation={k: invocation.get(k) for k in (
                        "preset", "configuration", "compilationCache", "signingMode", "coverageGate", "destination")})
        for phase in child.get("steps", []):
            entry = {"name": phase.get("name"), "seconds": seconds(phase.get("durationSeconds")),
                     "status": phase.get("status"), "counts": phase.get("testCounts")}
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


def unpublished_writes(root, step, child):
    """Use path hints only for uncertainty. Never inspect an unvalidated cache."""
    checkpoint = step.get("checkpoint")
    writes = checkpoint.get("writes") if isinstance(checkpoint, dict) else None
    for item in writes if isinstance(writes, list) else ():
        if isinstance(item, dict) and isinstance(item.get("kind"), str) and isinstance(item.get("path"), str):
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
        if preset != "analyze" and step.get("name") != "analyze" and isinstance(paths.get("derivedData"), str):
            yield "products", paths["derivedData"]
        package = preset in ("test:core", "test:forgekit") or step.get("name") in ("core", "forgekit")
        if package and isinstance(paths.get("swiftPM"), str):
            yield "packages", paths["swiftPM"]


def ownership_rows(root, attempts):
    """Read every accessible writer without granting it any reuse authority."""
    groups, uncertain, errors, seen = {}, {}, [], set()

    def inspect(step, toolchain):
        name = step.get("name", "unknown")
        child, path = {}, step.get("receipt")
        try:
            path, child = read_diagnostic(root, step)
            if path in seen:
                return
            seen.add(path)
            session.validate_evidence_paths(root, path, child, step.get("toolchain") or toolchain)
            stamp = instant(child.get("finishedAt") or step.get("finishedAt"))
            writes = list(session.cache_writes(child, root))
            for kind, cache, value in writes:
                when = stamp if stamp is not None else float("-inf")
                groups.setdefault((kind, cache), []).append((when, value, name, str(path)))
            # A killed wrapper may leave only a running receipt, with its
            # resolved paths but without a published product snapshot.
            if child.get("status") != "passed" or step.get("status") in {"failed", "interrupted", "running"}:
                for kind, cache in sorted(set(unpublished_writes(root, step, child))):
                    if not any(k == kind for k, _, _ in writes):
                        uncertain.setdefault((kind, cache), []).append(
                            {"check": name, "receipt": str(path), "completed": stamp, "state": "incomplete"})
        except READ_ERRORS as error:
            errors.append({"state": "unknown", "check": name, "receipt": str(path or step.get("runId", "")),
                           "reason": str(error), "recordedPaths": child.get("buildPaths", {})})
            for key in sorted(set(unpublished_writes(root, step, child))):
                uncertain.setdefault(key, []).append(
                    {"check": name, "receipt": str(path), "completed": instant(step.get("finishedAt")),
                     "state": "unavailable"})
        if name == "fixture-stability":
            try:
                for leaf in fixture_children(root, step, child):
                    inspect(leaf, toolchain)
            except READ_ERRORS as error:
                errors.append({"state": "unknown", "check": name, "receipt": str(path), "reason": str(error)})

    for run in attempts:
        toolchain = (run.get("selection") or {}).get("toolchain")
        for step in [*session.active_workflow_steps(run), *unfinished(run)]:
            if step.get("receipt") or step.get("runId"):
                inspect(step, toolchain)
    rows = session.cache_trace({}, root, observations=groups)
    by_key = {(row["kind"], row["path"]): row for row in rows}
    for key, writers in uncertain.items():
        row = by_key.get(key)
        if row is None:
            row = {"kind": key[0], "path": key[1], "writers": []}
            rows.append(row)
        latest = max((item["completed"] for item in row["writers"] if item["completed"] is not None), default=None)
        if latest is None or any(item["completed"] is None or item["completed"] >= latest for item in writers):
            row.update(state="uncertain", latest=[], reason="Writer did not publish a complete product snapshot")
        row["writers"].extend(writers)
    return rows + errors


def attempt(root, run, tests):
    intervals, checks = [], []
    executed = run.get("executedChecks")
    known = isinstance(executed, list)
    for step in session.active_workflow_steps(run):
        name = step.get("name")
        reused = name in (run.get("reusedChecks") or [])
        if not reused and known and name not in executed:
            continue
        checks.append({"name": name, "status": step.get("status"), "action": "reused" if reused else "executed",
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
        if None not in (start, end, wait) and end >= start + wait:
            intervals.append((start + wait, end))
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
    complete = (known and len(intervals) == len(executed) and not pending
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
