"""Validate the narrow exception that carries test evidence across evidence commits."""

from __future__ import annotations

import json
import math
import os
import pathlib
import plistlib
import re
import subprocess
import sys

import workflow_session as session


COVERAGE_POLICY = "scripts/coverage-baseline.json"
CARRIED_CHECKS = {"correctness", "core", "forgekit", "address-undefined", "thread-sanitizer", "ui", "performance", "analyze"}
EVIDENCE_PATH = re.compile(r"(?:CONTEXT\.md|docs/adr/\d{4}-[a-z0-9-]+\.md|docs/diagnostics/[a-zA-Z0-9._-]+\.json|scripts/coverage-baseline\.json)\Z")


def git(root, *args):
    process = subprocess.run(["git", "-C", str(root), *args], env=session.git_environment(),
                             capture_output=True, timeout=30, check=False)
    if process.returncode:
        raise ValueError(process.stderr.decode(errors="replace").strip() or "Cannot validate Git evidence lineage")
    return process.stdout


def validate_floors(old, new):
    def floor(value):
        if type(value) not in (float, int) or not math.isfinite(value) or not 0 <= value <= 1:
            raise ValueError("Coverage floors must be finite fractions")
        return value

    def monotone(previous, current):
        if floor(current) < floor(previous):
            raise ValueError("Coverage floors cannot be lowered")

    if set(old) - {"version", "target", "minimumLineCoverage", "files", "groups"} or set(new) - {
            "version", "target", "minimumLineCoverage", "files", "groups"}:
        raise ValueError("Unrecognized coverage policy fields")
    if old["version"] != 1 or new["version"] != 1 or old["target"] != new["target"]:
        raise ValueError("Coverage target or policy version changed")
    monotone(old["minimumLineCoverage"], new["minimumLineCoverage"])
    if new.get("files", {}).keys() - old.get("files", {}).keys():
        raise ValueError("Coverage file membership changed")
    for name, value in old.get("files", {}).items():
        if name not in new.get("files", {}):
            raise ValueError("An existing coverage floor was removed")
        monotone(value, new["files"][name])
    for value in new.get("files", {}).values():
        floor(value)
    if old.get("groups", {}).keys() != new.get("groups", {}).keys():
        raise ValueError("Coverage groups changed")
    for name, previous in old.get("groups", {}).items():
        current = new["groups"][name]
        if set(current) != {"minimumLineCoverage", "files"} or previous["files"] != current["files"]:
            raise ValueError("Coverage group membership changed")
        monotone(previous["minimumLineCoverage"], current["minimumLineCoverage"])


def checkout_blockers(root, current):
    """Fail closed even when the input collector could not enumerate a path."""
    blockers = []
    if git(root, "diff", "HEAD", "--binary", "--ignore-submodules=none"):
        blockers.append("Reuse requires a clean tracked checkout")
    tracked = set(os.fsdecode(path) for path in git(root, "ls-files", "-z").split(b"\0") if path)
    unknown = {os.fsdecode(path) for path in git(root, "ls-files", "--others", "--exclude-standard", "-z").split(b"\0")
               if path and session.build_input_path(os.fsdecode(path))}
    unknown.update(set(current["files"]) - tracked)
    blockers.extend("Reuse cannot include untracked build inputs: " + name for name in sorted(unknown))
    if not tracked or tracked - set(current["files"]) != {p for p in tracked if session.generated_input_path(p)}:
        blockers.append("Tracked input inventory is incomplete")
    if current["head"] != git(root, "rev-parse", "HEAD").decode().strip():
        blockers.append("Checkout changed during inspection")
    for row in git(root, "submodule", "status", "--recursive").splitlines():
        if not row.startswith(b" "):
            blockers.append("Dependency is missing or at the wrong commit: " + os.fsdecode(row))
    return blockers


def forecast(root):
    try:
        current = session.inputs(root)
        blockers = checkout_blockers(root, current)
        head = current["head"]
    except (OSError, ValueError, KeyError, RuntimeError, subprocess.SubprocessError):
        blockers, head = ["Cannot inspect checkout or dependencies"], None
    return {"eligible": not blockers, "stage": "forecast", "head": head, "blockers": blockers,
            "deliveryEligible": False, "next": "Prepare a separate committed checkout or run fresh" if blockers else
            "Run the full profile here, then check the actual descendant with --explain-reuse --reuse-evidence RUN-ID"}


def clean_checkout(root, destination):
    """Clone only committed trees. Source submodule objects are the only allowed transport."""
    root = pathlib.Path(root).resolve()
    destination = pathlib.Path(destination).absolute()
    if destination.exists() or destination.is_symlink() or destination.resolve().is_relative_to(root):
        raise ValueError("Specify a new directory outside the source checkout")
    destination = destination.resolve()
    origin = b"origin" in git(root, "remote").splitlines()
    if origin:
        base = git(root, "for-each-ref", "--format=%(objectname)", "refs/remotes/origin/master").strip()
        if not re.fullmatch(rb"[0-9a-f]{40,64}", base):
            raise ValueError("Fetch origin/master in the source checkout before preparing verification")
        fetch_url = os.fsdecode(git(root, "remote", "get-url", "origin").rstrip(b"\n"))
        push_urls = git(root, "remote", "get-url", "--push", "--all", "origin").splitlines()
    revision = git(root, "rev-parse", "HEAD").decode().strip()
    if not re.fullmatch(r"[0-9a-f]{40,64}", revision):
        raise ValueError("Cannot determine committed source")
    env = session.git_environment() | {"GIT_ALLOW_PROTOCOL": "file", "GIT_TERMINAL_PROMPT": "0"}

    def local(*args):
        subprocess.run(["git", *args], env=env, check=True, stdout=subprocess.DEVNULL)

    def populate(source, target):
        # The tree determines whether recursion is required. Some leaves
        # keep a zero-byte .gitmodules file after dropping their last pin.
        if not any(row.startswith(b"160000 ") for row in git(target, "ls-files", "--stage", "-z").split(b"\0")):
            return
        if not (target / ".gitmodules").is_file():
            raise ValueError("Missing configuration for a committed gitlink")
        entries = git(target, "config", "-z", "--file", ".gitmodules", "--get-regexp", r"^submodule\..*\.path$")
        for entry in entries.rstrip(b"\0").split(b"\0"):
            key, name = os.fsdecode(entry).split("\n", 1)
            path = source / name
            if (not name or path.resolve() != path or not path.is_relative_to(source)
                    or not (path / ".git").exists() or not (target / name).resolve().is_relative_to(target)):
                raise ValueError("Missing or redirected local dependency: " + name)
            local("-C", target, "submodule", "init", "--", name)
            local("-C", target, "-c", key[:-4] + "url=" + str(path), "submodule", "update",
                  "--checkout", "--no-fetch", "--", name)
            populate(path, target / name)

    destination.mkdir()
    local("clone", "--quiet", "--no-local", "--no-checkout", "--origin", "origin", "--", root, destination)
    local("-C", destination, "checkout", "--quiet", "--detach", revision)
    # A local clone manufactures origin/* from local heads. Replace those
    # with the fork's actual tracking refs without contacting the network.
    local("-C", destination, "remote", "remove", "origin")
    if origin:
        local("-C", destination, "remote", "add", "origin", fetch_url)
        for url in push_urls:
            if len(push_urls) != 1 or os.fsdecode(url) != fetch_url:
                local("-C", destination, "remote", "set-url", "--add", "--push", "origin", os.fsdecode(url))
        local("-C", destination, "fetch", "--quiet", "--no-tags", "--no-recurse-submodules",
              str(root), "+refs/remotes/origin/*:refs/remotes/origin/*")
        if git(destination, "rev-parse", "refs/remotes/origin/master").strip() != base:
            raise ValueError("Prepared origin/master does not match the source checkout")
    populate(root, destination)
    result = forecast(destination.resolve())
    if not result["eligible"] or result["head"] != revision:
        raise ValueError("Isolated checkout failed validation: " + str(result["blockers"]))
    return result | {"checkout": str(destination.resolve()),
                     "next": "Prepare locked dependencies here and rerun --explain-reuse before the source run"}

def lineage(root, original, current):
    old, new = original["head"], current["head"]
    if original["root"] != str(root) or current["root"] != str(root) or not all(
        re.fullmatch(r"[0-9a-f]{40,64}", sha) for sha in (old, new)
    ) or old == new:
        raise ValueError("Reuse requires a descendant in the original checkout")
    blockers = checkout_blockers(root, current)
    if blockers:
        raise ValueError(" | ".join(blockers))
    if any(original[key] != current[key] for key in ("dependencies", "plans")):
        raise ValueError("Dependencies or test plans changed")
    commits = git(root, "rev-list", "--reverse", "--ancestry-path", old + ".." + new).decode().splitlines()
    changed = set()
    parent = old
    for commit in commits:
        parents = git(root, "rev-list", "--parents", "-n", "1", commit).decode().split()
        if parents != [commit, parent]:
            raise ValueError("Evidence commits must form a linear chain")
        fields = git(root, "diff-tree", "-r", "--raw", "--no-commit-id", "--no-renames", "-z", parent, commit).split(b"\0")
        for header, raw in zip(fields[0:-1:2], fields[1:-1:2], strict=True):
            name = os.fsdecode(raw)
            old_mode, new_mode, _, _, change = header.decode("ascii")[1:].split()
            if not EVIDENCE_PATH.fullmatch(name) or new_mode != "100644" or not (
                    (change == "A" and old_mode == "000000") or (change == "M" and old_mode == new_mode)):
                raise ValueError("Change requires fresh verification: " + name)
            if name == COVERAGE_POLICY:
                validate_floors(json.loads(git(root, "show", parent + ":" + name)),
                                json.loads(git(root, "show", commit + ":" + name)))
            elif name.endswith(".json"):
                json.loads(git(root, "show", commit + ":" + name))
            changed.add(name)
        parent = commit
    if parent != new or not changed:
        raise ValueError("No admissible evidence-only ancestry")
    if COVERAGE_POLICY in changed and changed != {COVERAGE_POLICY}:
        raise ValueError("Coverage changes must be isolated from other evidence commits")
    before, after = original["files"], current["files"]
    if set(before) - set(after):
        raise ValueError("Original run contained missing or untracked build inputs")
    if any(before.get(name) != after.get(name) for name in (before.keys() | after.keys()) - changed):
        raise ValueError("Files outside the approved evidence diff changed")
    for name in changed:
        for inputs, sha in ((before, old), (after, new)):
            identity = inputs.get(name)
            if identity is None:
                if sha == new or git(root, "ls-tree", "-z", sha, "--", name):
                    raise ValueError("Evidence input identity is missing: " + name)
                continue
            if identity.get("sha256") != session.digest(git(root, "show", sha + ":" + name)) or identity.get("mode") != 0o644:
                raise ValueError("Evidence did not execute on the recorded commit: " + name)
    return sorted(changed)


def read_source(root, path, current):
    path = session.workflow_receipt_path(root, path, workflow=True)
    receipt = json.loads(path.read_text())
    session.require_current_workflow(root, path, receipt)
    if (receipt.get("status") != "passed" or receipt.get("profile") != "full"
            or receipt.get("scope") != "full" or receipt.get("evidenceStatus") != "valid" or not receipt.get("deliveryEligible")
            or receipt.get("evidenceReuse") or session.changed_inputs(receipt["inputsBefore"], receipt["inputsAfter"])):
        raise ValueError("Evidence reuse requires an original passing full workflow")
    paths = lineage(root, receipt["inputsAfter"], current)
    return receipt, paths


def correctness_result(root, step):
    path = session.workflow_receipt_path(root, step["receipt"])
    child = json.loads(path.read_text())
    session.validate_evidence_paths(root, path, child, step.get("toolchain"))
    runs = [item for item in child["steps"] if item["name"] == "test:correctness"]
    invocation = child["invocation"]
    if (child["status"] != "passed" or invocation.get("configuration") != "Debug"
            or invocation.get("preset") != "test:correctness" or invocation.get("analysisProfiling")
            or invocation.get("coverageGate") != "enforced" or len(runs) != 1
            or any(arg.startswith(("-only-testing", "-skip-testing")) for arg in invocation.get("arguments", ()))
            or not runs[0].get("testCounts", {}).get("total") or runs[0].get("status") != "passed"
            or runs[0]["testCounts"].get("failed") != 0):
        raise ValueError("Complete Debug correctness evidence is required")
    return session.owned_result_path(root, path, runs[0]["xcresult"])



def recheck(root, result, log):
    # The advisory preview uses the same checker, without publishing a log or receipt.
    with (log.open("x") if log else open(os.devnull, "w")) as stream:
        subprocess.run([sys.executable, str(root / "scripts/check_coverage.py"), str(result)],
                       cwd=root, stdout=stream, stderr=subprocess.STDOUT, check=True)


def require_carried(steps):
    names = [step["name"] for step in steps if step.get("reusedFrom")]
    if len(names) != len(CARRIED_CHECKS) or set(names) != CARRIED_CHECKS:
        raise ValueError("Incomplete, duplicate or unexpected carried checks")


def source_steps(original, commands, toolchain):
    active = session.active_workflow_steps(original, require_selected_checks=True)
    steps = {step["name"]: step for step in active}
    if (not original.get("finalCacheProducts") or set(steps) != set(commands) or len(active) != len(commands)
            or len(original["selectedChecks"]) != len(commands)
            or any(step.get("status") != "passed" or step.get("evidenceStatus") != "valid"
                   or step.get("toolchain") != toolchain or not session.command_matches(step, commands[name])
                   or step.get("reusedFrom") or any(session.changed_inputs(step[key], original["inputsAfter"])
                                                    for key in ("inputsBefore", "inputsAfter"))
                   for name, step in steps.items())):
        raise ValueError("Original workflow checks are incomplete or inconsistent")
    return steps


def prepare(root, original_path, current, output, commands, toolchain, caches):
    identity = session.file_identity(session.workflow_receipt_path(root, original_path, workflow=True))
    original, paths = read_source(root, original_path, current)
    source_inputs = original["inputsAfter"]
    steps = source_steps(original, commands, toolchain)
    if caches is None or not identity:
        raise ValueError("Original workflow is incomplete or its cache products changed")
    carried = []
    for name in sorted(CARRIED_CHECKS):
        step = steps[name]
        child_path = session.workflow_receipt_path(root, step["receipt"])
        child = json.loads(child_path.read_text())
        session.validate_evidence_paths(root, child_path, child, toolchain)
        evidence = child["evidence"]
        if original.get("checkpointVersion") == 1 or step.get("checkpoint"):
            session.validate_checkpoint(root, step, child, for_reuse=True)
        if name in {"correctness", "ui", "performance", "address-undefined", "thread-sanitizer"}:
            expected = "local-identity" if os.getenv("GITX_LOCAL_SIGNING_IDENTITY") else "ad-hoc"
            if child.get("invocation", {}).get("signingMode") != expected:
                raise ValueError("Signing mode changed for " + name)
        if (not session.command_matches(step, commands[name]) or step["toolchain"] != toolchain
                or step["status"] != "passed" or step["evidenceStatus"] != "valid"
                or child["status"] != "passed" or evidence["status"] != "valid"
                or any(session.changed_inputs(snapshot, source_inputs) for snapshot in
                       (step["inputsBefore"], step["inputsAfter"], evidence["inputsBefore"], evidence["inputsAfter"]))
                or session.receipt_artifact_problems(child, root, caches)):
            raise ValueError("Cannot carry verification evidence for " + name)
        carried.append({**step, "reusedFrom": str(original_path), "receiptIdentity": session.file_identity(child_path),
                        "lastAttempt": {"action": "reused", "reason": "evidence-only-descendant"}})
    result = correctness_result(root, steps["correctness"])
    require_carried(carried)
    if output is None:
        recheck(root, result, None)
        return carried, {"paths": paths, "coverageResult": str(result)}
    output_receipt = session.workflow_receipt_path(root, output / "workflow.json", workflow=True)
    log = session.managed_path(root, output_receipt.parent / "coverage-recheck.log", within=output_receipt.parent)
    log.parent.mkdir(parents=True, exist_ok=True)
    recheck(root, result, log)
    if session.file_identity(original_path) != identity or session.changed_inputs(current, session.inputs(root)):
        raise ValueError("Source receipt or verification inputs changed during coverage recheck")
    return carried, {"sourceReceipt": str(original_path), "sourceReceiptIdentity": identity,
                     "sourceHead": source_inputs["head"], "head": current["head"], "paths": paths,
                     "baseline": session.file_identity(root / COVERAGE_POLICY), "coverageResult": str(result),
                     "coverageLog": str(log), "coverageLogIdentity": session.file_identity(log)}


def validation_inputs(root, workflow, current):
    """Return source inputs only when this current workflow binds them to immutable evidence."""
    relation = workflow.get("evidenceReuse")
    if not relation:
        return {}
    path = session.workflow_receipt_path(root, relation["sourceReceipt"], workflow=True)
    run_id = workflow.get("runId")
    if not session.valid_run_id(run_id):
        raise ValueError("Coverage proof has no managed workflow ID")
    output = session.workflow_receipt_path(root, session.verification_artifact_root(root) / run_id / "workflow.json",
                                           workflow=True)
    coverage_log = session.managed_path(root, relation["coverageLog"], exact=output.parent / "coverage-recheck.log")
    original, paths = read_source(root, path, current)
    if (relation["sourceReceiptIdentity"] != session.file_identity(path) or relation["head"] != current["head"]
            or relation["sourceHead"] != original["inputsAfter"]["head"] or relation["paths"] != paths
            or relation["baseline"] != session.file_identity(root / COVERAGE_POLICY)
            or relation["coverageLogIdentity"] is None or relation["coverageLogIdentity"] != session.file_identity(coverage_log)):
        raise ValueError("Cross-commit verification evidence changed")
    original_steps = {step["name"]: step for step in session.active_workflow_steps(original, require_selected_checks=True)}
    require_carried(session.active_workflow_steps(workflow))
    inputs = original["inputsAfter"]
    eligible = {}
    for step in session.active_workflow_steps(workflow):
        name = step["name"]
        if not step.get("reusedFrom"):
            continue
        child_path = session.workflow_receipt_path(root, step["receipt"])
        if name not in CARRIED_CHECKS or step["reusedFrom"] != str(path) or step["receipt"] != original_steps[name]["receipt"] or (
                step["receiptIdentity"] is None or step["receiptIdentity"] != session.file_identity(child_path)):
            raise ValueError("Workflow step does not bind to the original receipt: " + name)
        eligible[name] = inputs
    if "correctness" not in eligible or relation["coverageResult"] != str(correctness_result(root, original_steps["correctness"])):
        raise ValueError("Coverage recheck does not bind the carried correctness result")
    return eligible


def verify_staged_version(root, head):
    """Evidence from a previous commit cannot authorize a bundle stamped for it."""
    if git(root, "rev-parse", "HEAD").decode().strip() != head:
        raise ValueError("The stage candidate changed")
    description = git(root, "describe", "--tags", "--always", "--dirty=-dirty").decode().strip()
    branch = git(root, "rev-parse", "--abbrev-ref", "HEAD").decode().strip()
    count = git(root, "rev-list", "--count", "HEAD").decode().strip()
    info = plistlib.loads((root / "build/GitX.app/Contents/Info.plist").read_bytes())
    if (info.get("CFBundleBuildVersion") != f"{description}-{branch}"
            or not re.search(r"\." + re.escape(count) + r" \[.+\]$", info.get("CFBundleVersion", ""))):
        raise ValueError("Staged Debug app version does not match the current commit")
