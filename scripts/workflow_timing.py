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
    result["steps"] = [{key: step[key] for key in (
        "name", "startedAt", "finishedAt", "durationSeconds", "status", "resourceWaitSeconds",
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


def child_data(root, step, tests):
    if not step.get("receipt"):
        return {"childStatus": "unknown"}
    try:
        path = session.workflow_receipt_path(root, step["receipt"])
        child = json.loads(path.read_text())
        invocation = child.get("invocation", {})
        phases, outcomes = [], []
        for phase in child.get("steps", []):
            phases.append({"name": phase.get("name"), "seconds": seconds(phase.get("durationSeconds")),
                           "status": phase.get("status"), "counts": phase.get("testCounts")})
            if tests and phase.get("xcresult"):
                import regression_guardrails as guard
                result = session.owned_result_path(root, path, phase["xcresult"])
                outcomes.extend(guard.collect_test_outcomes(guard.report_xcresult.run_xcresulttool(result, "tests")))
        products = child.get("evidence", {}).get("products")
        return {"childStatus": child.get("status", "unknown"), "phases": phases, "receipt": str(path),
                "toolchain": child.get("toolchain"), "host": child.get("host"),
                "productFiles": sum(v.get("files", 1) for v in products.values()) if isinstance(products, dict) else None,
                "invocation": {k: invocation.get(k) for k in (
                    "preset", "configuration", "compilationCache", "signingMode", "coverageGate", "destination")},
                "executions": outcomes or None}
    except (OSError, ValueError, AttributeError, KeyError, TypeError, RuntimeError, subprocess.SubprocessError):
        return {"childStatus": "unknown"}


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
        if start is not None and end is not None and end >= start:
            intervals.append((start, end))
    busy = overlap = 0
    last = float("-inf")
    for start, end in sorted(intervals):
        busy += max(0, end - max(last, start))
        overlap += max(0, min(last, end) - start)
        last = max(last, end)
    complete = known and len(intervals) == len(executed)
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
    trace = None
    if ownership:
        try:
            trace = session.cache_trace(run, root)
        except (OSError, ValueError, AttributeError, TypeError, KeyError, RuntimeError):
            trace = [{"state": "unknown"}]
    identifiers = {t["identifier"] for a in attempts for c in a["checks"]
                   if c["action"] == "executed" for t in c.get("executions") or []}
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
