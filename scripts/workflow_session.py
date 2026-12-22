#!/usr/bin/env python3
"""Process-held resource leases, immutable evidence, and bounded local commands.

Only the standard library is used. Lock files are never unlinked: their inode
is the coordination point. A private local broker authenticates nested owners;
lock descriptors never escape into external tools or their persistent daemons.
"""
from __future__ import annotations

import argparse
import atexit
import contextlib
import copy
import ctypes
import errno
import io
import datetime as dt
import dataclasses
import fcntl
import hashlib
import json
import os
import pathlib
import platform
import plistlib
import re
import selectors
import shutil
import signal
import socket
import stat
import subprocess
import sys
import tempfile
import time
import math
import threading
import uuid

ROOT = pathlib.Path(__file__).resolve().parent.parent
LOCK_ROOT = pathlib.Path.home() / "Library/Caches/GitX/Verification/Locks"
RUN_ID = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]*$")
PRODUCER_START_FORMAT = "ps-lstart-utc-c-v1"
BLOCKED_RECEIPT_CATEGORIES = {75: {"resource-busy"},
                              2: {"resource-definition-unavailable", "resource-definition-changed"}}


def valid_run_id(value):
    return isinstance(value, str) and RUN_ID.fullmatch(value) is not None


def atomic_json(path, value):
    path = pathlib.Path(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, temporary = tempfile.mkstemp(prefix=f".{path.name}.", dir=path.parent)
    try:
        with os.fdopen(fd, "w") as stream:
            json.dump(value, stream, indent=2, sort_keys=True)
            stream.write("\n")
            stream.flush()
            os.fsync(stream.fileno())
        os.replace(temporary, path)
    finally:
        if os.path.exists(temporary):
            os.unlink(temporary)


def digest(value):
    return hashlib.sha256(value).hexdigest()


def git_environment(environment=None):
    """Inspect the requested checkout while retaining caller configuration."""
    selectors = {"GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_COMMON_DIR", "GIT_OBJECT_DIRECTORY",
                 "GIT_ALTERNATE_OBJECT_DIRECTORIES", "GIT_QUARANTINE_PATH", "GIT_NAMESPACE"}
    return {key: value for key, value in (os.environ if environment is None else environment).items() if key not in selectors}


def git(root, *args):
    result = subprocess.run(["git", "-C", str(root), *args], capture_output=True, env=git_environment())
    return result.stdout.decode(errors="replace").strip() if result.returncode == 0 else ""


def file_identity(path):
    path = pathlib.Path(path)
    if path.is_symlink():
        return {"link": os.readlink(path)}
    if not path.is_file():
        return None
    info = path.stat()
    hasher = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            hasher.update(block)
    checksum = hasher.hexdigest()
    return {"sha256": checksum, "size": info.st_size, "mode": info.st_mode & 0o777,
            "modifiedNs": info.st_mtime_ns, "inode": info.st_ino}


def tree_identity(path):
    path = pathlib.Path(path)
    if path.is_file() or path.is_symlink():
        return file_identity(path)
    if not path.is_dir():
        return None
    files = {str(p.relative_to(path)): file_identity(p)
             for p in sorted(path.rglob("*")) if p.is_file() or p.is_symlink()}
    return {"sha256": digest(json.dumps(files, sort_keys=True).encode()), "files": len(files)}


def shared_xcode_build_resource(root):
    return str(pathlib.Path(root).resolve() / "build/.shared-xcode-build")


def inputs(root=ROOT):
    """Identity of source and policy, including tracked and new source files.

    Unrelated untracked research and generated caches are not build inputs.
    Gitlink commits and dirty dependency sources are recorded independently.
    """
    root = pathlib.Path(root).resolve()
    names = git(root, "ls-files", "-z").split("\0")
    new = git(root, "ls-files", "--others", "--exclude-standard", "-z").split("\0")
    names += [p for p in new if build_input_path(p)]
    files = {name: file_identity(root / name) for name in sorted(set(names)) if name and not generated_input_path(name)}
    # The canonical sdp phase regenerates this checked-in bridge header when a
    # new configuration is built. Byte-identical output is still the same
    # compiler input; content and mode changes remain invalidating.
    generated = files.get("Resources/GitX.h")
    if generated:
        generated.pop("modifiedNs", None)
        generated.pop("inode", None)
    dependencies = git(root, "submodule", "status", "--recursive")
    # Include edits in initialized dependencies; gitlinks alone miss dirty source.
    dependency_diffs = []
    for line in dependencies.splitlines():
        fields = line.split()
        if len(fields) > 1 and (root / fields[1]).is_dir():
            dependency_diffs.append([fields[1], git(root / fields[1], "diff", "HEAD", "--binary")])
    plans = {name: value for name, value in files.items()
             if name.endswith((".xctestplan", ".xcscheme", "Package.resolved", "Package.swift"))}
    return {"version": 1, "root": str(root), "head": git(root, "rev-parse", "HEAD"),
            "source": digest(json.dumps(files, sort_keys=True).encode()),
            "dependencies": digest(json.dumps([dependencies, dependency_diffs]).encode()),
            "plans": digest(json.dumps(plans, sort_keys=True).encode()), "files": files}


def generated_input_path(name):
    parts = pathlib.PurePosixPath(name).parts
    return (len(parts) > 1 and parts[0] in {"GitXCore", "ForgeKit"} and
            (parts[1] == ".build" or parts[1:4] == (".swiftpm", "xcode", "xcuserdata")))


def build_input_path(name):
    return not generated_input_path(name) and (name.startswith(("Classes/", "GitXTests/", "GitXUITests/",
        "GitXCore/", "ForgeKit/", "Resources/", "External/", "scripts/", ".agents/skills/", ".github/",
        "GitX.xcodeproj/", "GitX.xcworkspace/")) or name in {"AGENTS.md", "Mintfile", ".gitmodules",
        ".swiftlint.yml", ".swiftformat", ".swift-version"} or name.endswith((".xcconfig", ".entitlements")))


def command_identity(command):
    """Known Python scripts depend on their runtime, not its installation path."""
    if len(command) >= 2 and pathlib.Path(command[1]).name in {"check_test_build_contracts.py", "check_fixture_stability.py"}:
        return {"entry": str(pathlib.Path(command[1]).resolve()), "arguments": command[2:],
                "python": [platform.python_implementation(), *sys.version_info[:2]]}
    return {"command": command}


def command_matches(step, command):
    recorded = step.get("command", [])
    expected = command_identity(command)
    identity = step.get("commandIdentity")
    if identity is not None:
        return identity == expected
    # Legacy receipts did not record Python versions. Recognize a relocated
    # interpreter only when it is this runtime (including filesystem aliases).
    if recorded == command:
        return True
    if len(recorded) >= 2 and "python" in expected and recorded[1:] == command[1:]:
        try:
            return os.path.samefile(recorded[0], command[0])
        except OSError:
            return False
    return False


def receipt_artifact_problems(payload, root=ROOT, mutable_caches=None, identity=None):
    """Validate immutable artifacts independently of the final mutable cache owner."""
    root = pathlib.Path(root)
    readers = {"results": tree_identity, "products": product_identity,
               "packages": package_products, "dependencies": dependency_products}
    identity = identity or (lambda kind, path: readers[kind](path))
    evidence, paths = payload.get("evidence", {}), payload.get("buildPaths", {})
    problems = []
    def absolute(value):
        path = pathlib.Path(value)
        return path if path.is_absolute() else root / path
    results = evidence.get("results", {})
    required = {step["xcresult"] for step in payload.get("steps", []) if step.get("xcresult")}
    for value in required | set(results):
        expected = results.get(value)
        if expected is None or expected != identity("results", absolute(value)):
            problems.append("Result artifact missing or changed: " + value)
    analysis = payload.get("invocation", {}).get("preset") == "analyze"
    artifacts = evidence.get("analysisArtifacts", {})
    required_analysis = {step["log"] for step in payload.get("steps", []) if analysis and step.get("log")}
    if analysis and not artifacts:
        problems.append("Durable analyzer diagnostics are missing")
    for value in required_analysis | set(artifacts):
        expected = artifacts.get(value)
        if expected is None or expected != identity("results", absolute(value)):
            problems.append("Analysis artifact missing or changed: " + value)
    if ("invocation" in payload or "dependencyProducts" in evidence) and ("dependencyProducts" not in evidence or (str(root) not in (mutable_caches or {}).get("dependencies", {}) and evidence["dependencyProducts"] != identity("dependencies", root))):
        problems.append("Dependency products are missing or changed")
    package_check = payload.get("invocation", {}).get("preset") in {"test:core", "test:forgekit"}
    if package_check and not paths.get("swiftPM"):
        problems.append("Package products are missing or changed")
    for kind, field, path in (("products", "products", paths.get("derivedData")),
                              ("packages", "packageProducts", paths.get("swiftPM"))):
        if kind == "packages" and not package_check and field not in evidence:
            continue
        if path and (kind != "products" or not analysis):
            if field not in evidence or (path not in (mutable_caches or {}).get(kind, {}) and
                                        evidence[field] != identity(kind, path)):
                problems.append("Build products are missing or changed" if kind == "products" else "Package products are missing or changed")
    return problems


def active_workflow_steps(payload, *, require_selected_checks=False):
    """Retain historical evidence, but validate only the current attempt's checks."""
    selected = payload.get("selectedChecks")
    if require_selected_checks and selected is None:
        raise ValueError("Explicit selected checks required")
    steps = payload.get("steps", [])
    if not isinstance(steps, list) or any(not isinstance(step, dict) for step in steps):
        raise ValueError("Malformed workflow steps")
    if selected is not None and (not isinstance(selected, list) or any(not isinstance(name, str) for name in selected)):
        raise ValueError("Malformed selected checks")
    if selected is not None and any(not isinstance(step.get("name"), str) for step in steps):
        raise ValueError("Malformed workflow step names")
    return [step for step in steps
            if selected is None or step.get("name") in selected]


FIXTURE_PRESETS = ("correctness", "address-undefined", "thread-sanitizer", "ui")
FIXTURE_REPETITIONS = range(1, 4)
ARTIFACT_PROOF_VERSION = 2


def managed_path(root, value, *, exact=None, within=None):
    """Resolve only paths in a caller-supplied managed location."""
    root = pathlib.Path(root).resolve()
    path = pathlib.Path(value)
    path = path if path.is_absolute() else root / path
    if (".." in path.parts or (exact is not None and path != exact)
            or (within is not None and (path == within or not path.is_relative_to(within)))):
        raise ValueError("Evidence path is outside its managed location")
    try:
        if not path.is_relative_to(root) and path.resolve() != path:
            raise ValueError("Evidence path is redirected")
        # lstat checks the lexical components even when a non-strict resolve
        # leaves a symlink loop unchanged. Missing output paths are allowed.
        start = root if path.is_relative_to(root) else pathlib.Path(path.anchor)
        for component in path.relative_to(start).parts:
            start /= component
            if start.is_symlink():
                raise ValueError("Evidence path is redirected")
    except (OSError, RuntimeError) as error:
        raise ValueError("Evidence path cannot be resolved safely") from error
    return path


def workflow_receipt_path(root, value, *, workflow=False):
    root = pathlib.Path(root).resolve()
    artifact_root = verification_artifact_root(root)
    path = pathlib.Path(value)
    path = path if path.is_absolute() else root / path
    if not artifact_root.is_relative_to(root) or artifact_root == root or ".." in path.parts:
        raise ValueError("Evidence receipt is outside the checkout")
    if not path.is_relative_to(artifact_root):
        # Accept a user-facing spelling of the checkout itself. Keep every
        # component below that root lexical so managed_path can reject redirects.
        relative_artifacts = artifact_root.relative_to(root).parts
        for index in range(len(path.parts) - len(relative_artifacts) - 1, 0, -1):
            if path.parts[index:index + len(relative_artifacts)] != relative_artifacts:
                continue
            try:
                same_checkout = pathlib.Path(*path.parts[:index]).resolve(strict=True) == root
            except (OSError, RuntimeError):
                same_checkout = False
            if same_checkout:
                path = root.joinpath(*path.parts[index:])
                break
        else:
            raise ValueError("Evidence receipt is outside the checkout")
    parts = path.relative_to(artifact_root).parts
    if len(parts) != 2 or not valid_run_id(parts[0]):
        raise ValueError("Evidence receipt has no managed run ID")
    if workflow:
        if parts[0] == "Coordination" or parts[1] != "workflow.json":
            raise ValueError("Expected a managed workflow receipt")
    elif parts[0] == "Coordination":
        if path.suffix != ".json" or not valid_run_id(path.stem):
            raise ValueError("Expected a managed coordination receipt")
    elif parts[1] != "receipt.json":
        raise ValueError("Expected a managed child receipt")
    return managed_path(root, path, within=artifact_root)


def workflow_blocker_name(run_id, nonce):
    if not valid_run_id(run_id) or not re.fullmatch(r"[0-9a-f]{8}", nonce):
        raise ValueError("Invalid workflow admission blocker identity")
    return run_id + "-" + nonce + ".json"


def matches_workflow_blocker(path, run_id):
    if not valid_run_id(run_id):
        return False
    nonce = path.stem[-8:]
    return re.fullmatch(r"[0-9a-f]{8}", nonce) is not None and path.name == workflow_blocker_name(run_id, nonce)


def has_artifact_proof(payload):
    return (isinstance(payload, dict) and type(payload.get("schemaVersion")) is int
            and payload["schemaVersion"] == 2 and type(payload.get("artifactProofVersion")) is int
            and payload["artifactProofVersion"] == ARTIFACT_PROOF_VERSION)


def require_current_workflow(root, path, payload):
    path = workflow_receipt_path(root, path, workflow=True)
    if not has_artifact_proof(payload):
        raise ValueError("Historical workflow receipt is for audit only")
    if payload.get("runId") != path.parent.name:
        raise ValueError("Workflow receipt does not own its run")
    return path


def workflow_outputs(root, step):
    outputs = step.get("outputs", {})
    expected = pathlib.Path(root).resolve() / "build/GitX.app"
    if not isinstance(outputs, dict) or (outputs and
            (step.get("name") != "stage-debug" or set(outputs) != {str(expected)})):
        raise ValueError("Unexpected verification output path")
    return [(managed_path(root, path, exact=expected), identity) for path, identity in outputs.items()]


def owned_result_path(root, receipt, value):
    receipt = workflow_receipt_path(root, receipt)
    if receipt.name != "receipt.json":
        raise ValueError("Results require an owning run")
    path = managed_path(root, value, within=receipt.parent / "Results")
    if path.suffix != ".xcresult":
        raise ValueError("Expected an XCTest result bundle")
    return path


def validate_evidence_paths(root, path, child, toolchain):
    """Check receipt-derived paths before opening results or inspecting caches."""
    if not isinstance(child, dict):
        raise ValueError("Child receipt must be an object")
    path = workflow_receipt_path(root, path)
    evidence = child.get("evidence", {})
    build = child.get("buildPaths", {})
    steps = child.get("steps", [])
    if (not isinstance(evidence, dict) or not isinstance(build, dict) or not isinstance(steps, list)
            or any(not isinstance(step, dict) for step in steps)
            or any(not isinstance(evidence.get(field, {}), dict) for field in ("results", "analysisArtifacts"))):
        raise ValueError("Malformed child evidence")
    result_paths = [step["xcresult"] for step in steps if step.get("xcresult") is not None]
    if any(not isinstance(value, str) or not value for value in result_paths):
        raise ValueError("Malformed result path")
    if "invocation" not in child:
        if (build or result_paths or any(field in evidence for field in
                ("results", "analysisArtifacts", "products", "packageProducts", "dependencyProducts", "stagedApp", "analyzerScratch"))):
            raise ValueError("Coordination receipt cannot own Xcode artifacts")
        return
    invocation = child["invocation"]
    if not isinstance(invocation, dict) or child.get("runId") != path.parent.name or path.name != "receipt.json":
        raise ValueError("Child receipt does not own its run")
    package_report = {"test:core": "GitXCoreCoverage.json",
                      "test:forgekit": "ForgeKitCombinedCoverage.json"}.get(invocation.get("preset"))
    for value in set(evidence.get("results", {})) | set(result_paths):
        if package_report:
            managed_path(root, value, exact=path.parent / "Results" / package_report)
        else:
            owned_result_path(root, path, value)
    analysis_paths = list(evidence.get("analysisArtifacts", {}))
    if invocation.get("preset") == "analyze":
        analysis_paths.extend(step["log"] for step in steps if step.get("log"))
    for value in set(analysis_paths):
        item = pathlib.Path(value)
        item = item if item.is_absolute() else pathlib.Path(root) / item
        location = next((location for location in (path.parent / "Logs", path.parent / "Results")
                         if item.is_relative_to(location)), None)
        if location is None:
            raise ValueError("Analysis evidence is outside its owning run")
        managed_path(root, item, within=location)
    if not build:
        return
    allowed = {field: set() for field in ("derivedData", "swiftPM", "sourcePackages")}
    for configuration in ("Debug", "Release"):
        for instrumentation in ("plain", "correctness", "address-undefined", "thread-sanitizer",
                                "performance", "analysis", "packages", "version-contract"):
            paths = cache_paths(root, configuration=configuration, instrumentation=instrumentation, toolchain=toolchain)
            for field in allowed:
                allowed[field].add(pathlib.Path(paths[field]))
    packages = allowed["sourcePackages"]
    packages.update(path.with_name(path.name + "-" + lane) for path in tuple(packages) for lane in ("analysis", "packages"))
    for field, candidates in allowed.items():
        if field not in build:
            continue
        actual = pathlib.Path(build[field])
        analyzer_scratch = (field == "derivedData" and child.get("invocation", {}).get("preset") == "analyze"
                            and re.fullmatch(r"AnalyzerDerivedData\.[a-zA-Z0-9]+", actual.name)
                            and any(actual.parent == path.parent for path in candidates))
        if actual not in candidates and not analyzer_scratch:
            raise ValueError("Evidence cache is outside its configured partitions")
        managed_path(root, actual, exact=actual)


def fixture_receipt_paths(root, manifest_path, manifest):
    manifest_path = workflow_receipt_path(root, manifest_path)
    parent = manifest_path.parent.name
    selected = manifest.get("selectedFixtures")
    runs = manifest.get("fixtureRuns")
    if (manifest.get("runId") != parent or manifest.get("entry") != str(pathlib.Path(root) / "scripts/check_fixture_stability.py")
            or not isinstance(selected, dict) or not isinstance(runs, list) or set(selected) - set(FIXTURE_PRESETS)
            or any(not isinstance(values, list) or not values or
                   any(not isinstance(value, str) or not re.fullmatch(r"GitX(?:UI)?Tests/\w+(?:/\w+)?", value)
                       for value in values) or values != sorted(set(values)) for values in selected.values())):
        raise ValueError("Malformed fixture receipt manifest")
    if manifest.get("fixtureOutcome") != ("passed" if selected else "no-fixtures-selected"):
        raise ValueError("Fixture manifest outcome does not match its selection")
    expected = [(preset, sequence) for preset in FIXTURE_PRESETS if preset in selected for sequence in FIXTURE_REPETITIONS]
    if len(runs) != len(expected):
        raise ValueError("Fixture repetitions are incomplete")
    for run, (preset, sequence) in zip(runs, expected, strict=True):
        run_id = f"{parent}-{preset}-{sequence}"
        if (not isinstance(run, dict) or run.get("preset") != preset or run.get("runId") != run_id
                or run.get("selectors") != selected[preset] or not run.get("receiptIdentity")):
            raise ValueError("Fixture receipt does not match its preset and repetition")
        child = workflow_receipt_path(root, verification_artifact_root(root) / run_id / "receipt.json")
        yield child, run


def workflow_child_receipts(payload, root, receipt_reader=None):
    version = payload.get("artifactProofVersion")
    if type(version) is not int or version != ARTIFACT_PROOF_VERSION:
        raise ValueError("Historical workflow receipt is for audit only")

    def read(path):
        return receipt_reader(path) if receipt_reader else json.loads(path.read_text())

    for step in active_workflow_steps(payload):
        fixture_pass = step.get("name") == "fixture-stability" and step.get("status") == "passed"
        require_checkpoint = payload.get("checkpointVersion") == 1 and step.get("status") == "passed"
        if not step.get("receipt"):
            if require_checkpoint or step.get("checkpoint"):
                validate_checkpoint(root, step, {})
            if fixture_pass:
                raise ValueError("Fixture manifest is missing")
            command = step.get("command", [])
            if step.get("status") == "passed" and command and pathlib.Path(command[0]).name == "xcodebuild.sh":
                raise ValueError("Passed Xcode check lacks a child receipt")
            continue
        path = workflow_receipt_path(root, step["receipt"])
        child = read(path)
        validate_evidence_paths(root, path, child, step.get("toolchain"))
        if require_checkpoint or step.get("checkpoint"):
            validate_checkpoint(root, step, child, partial=payload.get("scope") == "partial")
        if step.get("status") == "passed" and (child.get("status") != "passed" or child.get("evidence", {}).get("status") != "valid"):
            raise ValueError("Child receipt does not prove a passed check")
        yield step, path, child
        if not fixture_pass:
            continue
        if (path.name != "receipt.json" or not step.get("fixtureReceiptIdentity")
                or file_identity(path) != step["fixtureReceiptIdentity"]):
            raise ValueError("Fixture manifest is missing or changed")
        source = child.get("evidence", {}).get("inputsAfter", {})
        for path, run in fixture_receipt_paths(root, path, child):
            if file_identity(path) != run["receiptIdentity"]:
                raise ValueError("Fixture child receipt changed")
            leaf = read(path)
            validate_evidence_paths(root, path, leaf, step.get("toolchain"))
            evidence, invocation = leaf["evidence"], leaf["invocation"]
            preset = "test:" + run["preset"]
            arguments = [run["preset"], *["-only-testing:" + selector for selector in run["selectors"]]]
            if run["preset"] == "correctness":
                arguments += ["OTHER_SWIFT_FLAGS=$(inherited) -Xllvm -instrprof-atomic-counter-update-all",
                              "OTHER_CFLAGS=$(inherited) -fprofile-update=atomic"]
            tests = [test for test in leaf["steps"] if test["name"] == preset]
            if (leaf.get("status") != "passed" or leaf.get("exitCode") != 0 or evidence.get("status") != "valid"
                    or invocation.get("preset") != preset or invocation.get("configuration") != "Debug"
                    or invocation.get("arguments") != arguments or len(tests) != 1
                    or tests[0].get("status") != "passed" or not tests[0].get("xcresult") or not leaf.get("finishedAt")
                    or any(changed_inputs(source, evidence[key]) for key in ("inputsBefore", "inputsAfter"))):
                raise ValueError("Fixture repetition did not prove its selected test run")
            yield step, path, leaf


def cache_writes(child, root):
    paths, evidence = child.get("buildPaths", {}), child.get("evidence", {})
    if not isinstance(paths, dict) or not isinstance(evidence, dict) or not isinstance(child.get("invocation", {}), dict):
        raise ValueError("Child cache and invocation metadata must be objects")
    for kind, field, cache in (("products", "products", paths.get("derivedData")),
                               ("packages", "packageProducts", paths.get("swiftPM")),
                               ("dependencies", "dependencyProducts", str(pathlib.Path(root)))):
        if kind == "products" and child.get("invocation", {}).get("preset") == "analyze":
            continue
        if cache and field in evidence:
            yield kind, cache, evidence[field]


def cache_writers(payload, root, receipt_reader=None):
    groups = {}
    for step, path, child in workflow_child_receipts(payload, root, receipt_reader):
        if not isinstance(child, dict):
            raise ValueError("Child receipt must be an object: " + str(path))
        stamp = child.get("finishedAt") or step.get("finishedAt") or ""
        try:
            instant = dt.datetime.fromisoformat(stamp.replace("Z", "+00:00"))
            if instant.tzinfo is None:
                raise ValueError("Completion time lacks a timezone")
            when = instant.timestamp()
        except (ValueError, TypeError, AttributeError, OSError, OverflowError):
            when = float("-inf")
        for kind, cache, value in cache_writes(child, root):
            groups.setdefault((kind, cache), []).append((when, value, step.get("name"), str(path)))
    return groups


def cache_winner(cache, owners):
    """An unknown completion time cannot order two different snapshots."""
    latest = max(owner[0] for owner in owners)
    values = {json.dumps(value, sort_keys=True) for _, value, _, _ in owners}
    winners = [owner for owner in owners if owner[0] == latest]
    if len(values) > 1 and (any(item[0] == float("-inf") for item in owners)
                           or len({json.dumps(item[1], sort_keys=True) for item in winners}) != 1):
        raise ValueError("Final cache ownership is ambiguous: " + cache)
    return winners[0][1], winners


def workflow_cache_snapshots(payload, root=ROOT, receipt_reader=None):
    """Use completion provenance, never array position, to select each cache owner."""
    snapshots = {"products": {}, "packages": {}}
    for (kind, cache), owners in cache_writers(payload, root, receipt_reader).items():
        snapshots.setdefault(kind, {})[cache] = cache_winner(cache, owners)[0]
    return snapshots


def cache_identity(kind, path):
    return {"products": product_identity, "packages": package_products, "dependencies": dependency_products}[kind](path)


def cache_trace(payload, root, identity=cache_identity, *, observations=None):
    """Advisory only. Never infer a historical disk state from the current one."""
    rows = []
    groups = observations if observations is not None else cache_writers(payload, root)
    for (kind, cache), owners in groups.items():
        row = {"kind": kind, "path": cache, "writers": [
            {"check": name, "receipt": path, "completed": None if stamp == float("-inf") else stamp}
            for stamp, _, name, path in owners]}
        rows.append(row)
        try:
            expected, winners = cache_winner(cache, owners)
        except ValueError:
            row["state"] = "ambiguous"
            continue
        row["latest"] = sorted({item[2] for item in winners})
        row["superseded"] = sorted({name for _, value, name, _ in owners if value != expected})
        try:
            actual = identity(kind, cache)
            row["state"] = "matched" if expected is not None and actual == expected else "changed"
            if isinstance(expected, dict) and isinstance(actual, dict):
                row["differences"] = sorted(key for key in actual.keys() | expected.keys()
                                            if actual.get(key) != expected.get(key) or key not in actual or key not in expected)
        except (OSError, ValueError, RuntimeError):
            row["state"] = "unavailable"
    return rows


def signing_context():
    return digest(json.dumps([os.getenv(key, "") for key in (
        "GITX_LOCAL_SIGNING_IDENTITY", "GITX_LOCAL_SIGNING_TEAM")]).encode())


def validate_checkpoint(root, step, child, *, partial=False, for_reuse=False):
    """Require the original completed step, its receipt and its before/after context."""
    checkpoint = step.get("checkpoint")
    if (not isinstance(checkpoint, dict) or checkpoint.get("version") != 1 or not checkpoint.get("attempt")
            or step.get("status") != "passed" or step.get("exitCode") != 0 or step.get("evidenceStatus") != "valid"
            or changed_inputs(step["inputsBefore"], step["inputsAfter"])
            or not re.fullmatch(r"[a-f0-9]{64}", str(checkpoint.get("signingContext", "")))
            or (for_reuse and checkpoint["signingContext"] != signing_context())
            or checkpoint != check_checkpoint(root, step, checkpoint["attempt"], child,
                                              recorded_signing=checkpoint["signingContext"])):
        raise ValueError("Incomplete or changed checkpoint: " + str(step.get("name")))
    if child or step.get("receipt"):
        evidence = child.get("evidence", {})
        if (child.get("status") != "passed" or child.get("exitCode", 0) != 0 or evidence.get("status") != "valid"
                or any(not isinstance(evidence.get(key), dict) or changed_inputs(evidence[key], step["inputsAfter"])
                       for key in ("inputsBefore", "inputsAfter"))):
            raise ValueError("Child and checkpoint inputs disagree: " + str(step.get("name")))


def check_checkpoint(root, step, attempt, child, *, recorded_signing=None):
    """Content-bound after process exit, log drain and coherent input capture."""
    inputs = {key: step["inputsAfter"].get(key) for key in ("root", "head", "source", "plans", "dependencies")}
    receipt = step.get("receipt")
    identity = file_identity(workflow_receipt_path(root, receipt)) if receipt else None
    if receipt and not identity:
        raise ValueError("Missing verification checkpoint receipt")
    writes = [{"kind": kind, "path": path, "digest": digest(json.dumps(value, sort_keys=True).encode())}
              for kind, path, value in cache_writes(child, root)]
    return {"version": 1, "attempt": attempt, "receiptIdentity": identity, "inputs": inputs,
            "signingContext": recorded_signing or signing_context(), "name": step["name"], "receipt": receipt,
            "commandIdentity": step["commandIdentity"], "toolchain": step["toolchain"],
            "finishedAt": step["finishedAt"], "writes": writes, "buildPaths": child.get("buildPaths", {}),
            "outputs": step["outputs"], "results": sorted(child.get("evidence", {}).get("results", {})),
            "signingMode": child.get("invocation", {}).get("signingMode")}


def final_cache_problems(payload, root=ROOT, *, derived=None, identity=None):
    try:
        if derived is None:
            derived = workflow_cache_snapshots(payload, root)
    except (OSError, ValueError, TypeError, KeyError) as error:
        return ["Final cache ownership cannot be validated: " + str(error)]
    snapshots = payload.get("finalCacheProducts", derived)
    if not isinstance(snapshots, dict) or snapshots != derived:
        return ["Final cache ownership is incomplete or ambiguous"]
    problems = []
    readers = {"products": product_identity, "packages": package_products, "dependencies": dependency_products}
    identity = identity or (lambda kind, path: readers[kind](path))
    for kind in readers:
        if not isinstance(snapshots.get(kind, {}), dict):
            return ["Final cache ownership is incomplete or ambiguous"]
        for path, expected in snapshots.get(kind, {}).items():
            if expected is None or identity(kind, path) != expected:
                problems.append("Final cache products changed: " + path)
    return problems


def process_started(pid):
    environment = dict(os.environ) | {"LC_ALL": "C", "LANG": "C", "TZ": "UTC"}
    try:
        result = subprocess.run(["ps", "-p", str(pid), "-o", "lstart="], capture_output=True,
                                text=True, env=environment, timeout=5)
    except (OSError, subprocess.SubprocessError):
        return None
    return result.stdout.strip() if result.returncode == 0 else None


def producer_identity():
    return {"pid": os.getpid(), "started": process_started(os.getpid()), "startedFormat": PRODUCER_START_FORMAT}


def producer_state(producer):
    if not isinstance(producer, dict) or type(producer.get("pid")) is not int or producer["pid"] <= 0 or \
            not isinstance(producer.get("started"), str) or not producer["started"]:
        return "uncertain"
    try:
        os.kill(producer["pid"], 0)
    except ProcessLookupError:
        return "abandoned"
    except (PermissionError, OSError):
        return "uncertain"
    if producer.get("startedFormat") != PRODUCER_START_FORMAT:
        # Legacy lstart strings contain no timezone. A live PID alone cannot
        # establish either ownership or abandonment across caller environments.
        return "uncertain"
    current = process_started(producer["pid"])
    return "uncertain" if not current else "live" if current == producer["started"] else "abandoned"


def changed_inputs(before, after):
    return [key for key in ("head", "source", "dependencies", "plans")
            if before.get(key) != after.get(key)]


def product_identity(derived_data):
    base = pathlib.Path(derived_data) / "Build/Products"
    # Include bundles, test-run descriptions, signatures, and dylibs; do not hash
    # intermediates which Xcode may legitimately update during result collection.
    return {str(p.relative_to(base)): tree_identity(p) for p in sorted(base.glob("**/*"))
            if (p.suffix in {".app", ".xctest", ".framework", ".xctestrun", ".dylib"})
            and not any(parent.suffix in {".app", ".framework", ".xctest"}
                        for parent in p.relative_to(base).parents)}


def dependency_products(root=ROOT):
    base = pathlib.Path(root) / "External/objective-git/External"
    return {str(path): file_identity(path) for name in ("libgit2.a", "libssh2.a", "libcrypto.a", "build/lib/libgit2.a")
            if (path := base / name).exists()}


def package_products(scratch):
    base = pathlib.Path(scratch)
    return {str(path): tree_identity(path) for path in sorted(base.glob("**/*"))
            if path.suffix in {".xctest", ".dylib"} and not any(p.suffix == ".xctest" for p in path.relative_to(base).parents)}


def verification_cache_root(root=ROOT):
    root = pathlib.Path(root).resolve()
    storage = read_local_verification_storage(root)
    if storage:
        return storage.cache_root
    base = pathlib.Path(os.environ.get("GITX_VERIFICATION_CACHE_ROOT") or default_verification_cache_root()).expanduser()
    return (base if base.is_absolute() else root / base).resolve()


def default_verification_cache_root():
    return pathlib.Path.home().resolve() / "Library/Caches/GitX/Verification"


def native_fallback_root(root=ROOT):
    root = pathlib.Path(root).resolve()
    storage = read_local_verification_storage(root)
    if storage is not None:
        return storage.native_fallback
    fallback = native_fallback_in(default_verification_cache_root(), root)
    try:
        if fallback.is_symlink():
            raise StorageConfigurationError(f"Native diagnostic fallback is a symbolic link: {fallback}")
        # A linked cache folder such as ~/Library/Caches/GitX stays usable. The sandbox
        # grant names the real location, and the fallback directory itself is never a link.
        return fallback.parent.resolve() / fallback.name
    except (OSError, RuntimeError) as error:
        raise StorageConfigurationError(f"Cannot resolve native diagnostic fallback {fallback}: {error}") from error


def native_fallback_in(cache_root, checkout):
    return cache_root / digest(str(checkout).encode())[:16] / "NativeFallback"


def verification_artifact_root(root=ROOT):
    root = pathlib.Path(root).resolve()
    config = json.loads((root / "scripts/verification-config.json").read_text())
    return root / config["artifactRoot"]


@dataclasses.dataclass(frozen=True)
class LocalVerificationStorage:
    root: pathlib.Path
    volume: pathlib.Path
    device: int

    def path(self, value):
        try:
            path = (self.root / pathlib.Path(value).expanduser()).resolve()
            if path.is_relative_to(self.volume) and self.volume.is_mount():
                existing = next(candidate for candidate in (path, *path.parents) if candidate.exists())
                if existing.stat().st_dev == self.device:
                    return path
        except (OSError, RuntimeError, ValueError) as error:
            raise StorageConfigurationError(f"Cannot resolve GitX verification path {value}: {error}") from error
        raise StorageConfigurationError(f"GitX verification path {path} must be on {self.volume}.")

    @property
    def cache_root(self):
        return self.path(os.environ.get("GITX_VERIFICATION_CACHE_ROOT") or self.volume / "Caches/GitX/Verification")

    @property
    def fixture_root(self):
        return self.path(self.volume / "Caches/GitX/TestScratch")

    @property
    def native_fallback(self):
        return self.path(native_fallback_in(self.cache_root, self.root))

    def xcode_arguments(self, arguments):
        return xcode_storage_arguments(arguments, self.root, self)


XCODE_WRAPPER_VALUES = {"--configuration", "-configuration", "--destination", "-destination",
                        "--developer-dir", "--run-id", "--compilation-cache", "--resume-analysis"}
XCODE_WRAPPER_SWITCHES = {"--stage-app", "--profile-rules", "--fresh-on-stale-analysis", "--raw", "--raw-output"}
RAW_STORAGE_FLAGS = {"-derivedDataPath", "-clonedSourcePackagesDirPath", "-resultBundlePath", "-archivePath",
                     "-resultStreamPath", "-exportPath", "-testProductsPath", "-packageCachePath",
                     "-test-enumeration-output-path"}
# "-" asks Xcode to print the enumeration instead of writing a file.
STANDARD_OUTPUT_FLAGS = {"-test-enumeration-output-path"}
PROFILED_PACKAGE_PATH_FLAGS = {"--scratch-path", "--build-path", "--cache-path", "--package-path",
                               "--config-path", "--security-path"}
PROFILED_PACKAGE_OUTPUT_FLAGS = {"--xunit-output", "--attachments-path", "--experimental-codesize-profile-output-dir",
                                 "--event-stream-output-path", "--experimental-trace-events-file", "--trace-events-file"}
PROFILED_XCODE_REDIRECTIONS = {
    "-xcconfig", "-output", "-localizationPath", "-codesizeProfileOutputDir", "XCODE_XCCONFIG_FILE",
    "SYMROOT", "OBJROOT", "DSTROOT", "BUILD_DIR", "BUILD_ROOT", "BUILT_PRODUCTS_DIR",
    "CONFIGURATION_BUILD_DIR", "TARGET_BUILD_DIR", "PROJECT_TEMP_DIR", "CONFIGURATION_TEMP_DIR",
    "TARGET_TEMP_DIR", "TEMP_DIR", "DERIVED_FILE_DIR", "SHARED_PRECOMPS_DIR", "CACHE_ROOT",
    "CLANG_MODULE_CACHE_PATH", "MODULE_CACHE_DIR", "INDEX_DATA_STORE_DIR", "CLANG_ANALYZER_OUTPUT_DIR",
}
MANAGED_XCODE_DIAGNOSTIC_SETTINGS = {"GITX_TEST_NATIVE_STORAGE_ROOT", "GITX_TEST_NATIVE_FALLBACK_ROOT",
                                     "GITX_TEST_FIXTURE_STORAGE_ROOT"}


def build_setting_name(argument):
    """The option or build setting an argument names, without a NAME[condition]=value condition."""
    return argument.partition("=")[0].partition("[")[0]


def xcode_command_index(arguments):
    index = 0
    while index < len(arguments) and arguments[index].startswith("-"):
        index += 2 if arguments[index] in XCODE_WRAPPER_VALUES else 1
    return index


def xcode_preset_arguments(arguments):
    # The shell wrapper accepts its options on either side of the command.
    values = iter(arguments)
    for argument in values:
        if argument in XCODE_WRAPPER_VALUES:
            next(values, None)
        elif argument not in XCODE_WRAPPER_SWITCHES:
            yield argument


def raw_xcode_arguments(arguments):
    remaining = iter(arguments)
    for argument in remaining:
        option, separator, value = argument.partition("=")
        if option not in RAW_STORAGE_FLAGS:
            yield argument, None, None
            continue
        value = value if separator else next(remaining, "")
        if option in STANDARD_OUTPUT_FLAGS and value == "-":
            yield argument, None, None
            if not separator:
                yield value, None, None
            continue
        if not value or (not separator and value.startswith("-")):
            raise StorageConfigurationError(f"{option} requires a path.")
        yield option, separator, value


def xcode_storage_arguments(arguments, root, storage=None):
    root = pathlib.Path(root).resolve()
    if any(build_setting_name(arg) in MANAGED_XCODE_DIAGNOSTIC_SETTINGS and "=" in arg for arg in arguments):
        raise StorageConfigurationError("Native diagnostic sandbox paths are managed by scripts/xcodebuild.sh.")
    if storage and os.environ.get("XCODE_XCCONFIG_FILE"):
        raise StorageConfigurationError("XCODE_XCCONFIG_FILE can redirect profiled Xcode output.")
    command = xcode_command_index(arguments)
    rest = arguments[command + 1:]
    if arguments[command:command + 1] == ["raw"]:
        normalized, seen = list(arguments[:command + 1]), set()
        for option, separator, value in raw_xcode_arguments(rest):
            if value is None:
                if storage and build_setting_name(option) in PROFILED_XCODE_REDIRECTIONS:
                    raise StorageConfigurationError(f"{build_setting_name(option)} can redirect profiled Xcode output.")
                normalized.append(option)
                continue
            if storage and option in seen:
                raise StorageConfigurationError(f"Specify {option} only once.")
            seen.add(option)
            try:
                path = storage.path(value) if storage else (root / pathlib.Path(value).expanduser()).resolve()
            except StorageConfigurationError:
                raise
            except (OSError, RuntimeError, ValueError) as error:
                raise StorageConfigurationError(f"Cannot resolve {option} path {value}: {error}") from error
            normalized.extend([f"{option}={path}"] if separator else [option, str(path)])
        return normalized

    if storage is not None:
        passthrough = list(xcode_preset_arguments(rest))
        if arguments[command:command + 1] == ["test"] and passthrough[:1] in (["core"], ["forgekit"]):
            for argument in passthrough[1:]:
                option = argument.partition("=")[0]
                if option in PROFILED_PACKAGE_PATH_FLAGS:
                    raise StorageConfigurationError(f"{option} is managed by the profile. Use GITX_SWIFTPM_BUILD_ROOT for package storage.")
                if option in PROFILED_PACKAGE_OUTPUT_FLAGS:
                    raise StorageConfigurationError(f"{option} can write outside the profiled volume. Remove it from profiled package tests.")
        else:
            for argument in passthrough:
                option = build_setting_name(argument)
                if option in PROFILED_XCODE_REDIRECTIONS:
                    raise StorageConfigurationError(f"{option} can redirect profiled Xcode output.")
                if option in RAW_STORAGE_FLAGS:
                    raise StorageConfigurationError(f"{option} is managed by the wrapper. Use the raw command to set it.")
    return arguments


def read_local_verification_storage(root=ROOT):
    root = pathlib.Path(root).resolve()
    profile = root / "artifacts/verification.local.json"
    if not profile.is_file():
        return None

    try:
        settings = json.loads(profile.read_text())
    except (OSError, ValueError) as error:
        raise StorageConfigurationError(f"Cannot read {profile}: {error}") from error
    configured = settings.get("volume") if isinstance(settings, dict) else None
    if not isinstance(configured, str) or not pathlib.Path(configured).is_absolute():
        raise StorageConfigurationError(f"Set an absolute volume path in {profile}.")
    try:
        volume = pathlib.Path(configured).resolve()
        if volume.is_mount():
            return LocalVerificationStorage(root, volume, volume.stat().st_dev)
    except (OSError, RuntimeError, ValueError) as error:
        raise StorageConfigurationError(f"Cannot validate verification volume {configured}: {error}") from error
    raise StorageConfigurationError(f"Mount {configured} before running GitX verification.")


def profiled_environment(storage):
    environment = {"GITX_VERIFICATION_CACHE_ROOT": str(storage.cache_root)}
    for path in (storage.root, verification_artifact_root(storage.root), storage.root / "build",
                 storage.fixture_root, storage.volume / "Caches/GitX/tmp"):
        storage.path(path)
    for variable in ("GITX_DERIVED_DATA", "GITX_SWIFTPM_BUILD_ROOT", "GITX_SOURCE_PACKAGE_CACHE",
                     "GITX_UITEST_FORGE_STORAGE_ROOT", "TEST_RUNNER_GITX_UITEST_FORGE_STORAGE_ROOT"):
        if os.environ.get(variable):
            environment[variable] = str(storage.path(os.environ[variable]))
    return environment


def verification_scratch_roots(storage):
    return storage.path(storage.volume / "Caches/GitX/tmp"), storage.fixture_root


SCRATCH_DIRECTORY_FLAGS = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC
RUNTIME_SCRATCH_PREFIX = "gitx-run-app-home."


@dataclasses.dataclass(frozen=True)
class OwnedScratchDirectory:
    path: pathlib.Path
    parent_identity: tuple[int, int]
    identity: tuple[int, int]

    @staticmethod
    def directory_identity(info):
        return (info.st_dev, info.st_ino)

    @classmethod
    def allocate(cls, parent, prefix, *, device=None):
        parent = parent.resolve()
        parent.mkdir(parents=True, exist_ok=True)
        with contextlib.ExitStack() as handles:
            descriptor = os.open(parent, SCRATCH_DIRECTORY_FLAGS)
            handles.callback(os.close, descriptor)
            parent_info = os.fstat(descriptor)
            if device is not None and parent_info.st_dev != device:
                raise OSError(errno.EXDEV, "Scratch parent moved off the configured volume", parent)
            name = prefix + uuid.uuid4().hex
            os.mkdir(name, mode=0o700, dir_fd=descriptor)
            try:
                info = os.stat(name, dir_fd=descriptor, follow_symlinks=False)
                native_directory_stat_identity(info)
            except OSError as error:
                print(f"Left GitX verification scratch {parent / name}: {error}", file=sys.stderr, flush=True)
                raise
            return cls(parent / name, cls.directory_identity(parent_info), cls.directory_identity(info))

    def remove(self, retirement=None, *, save_retirement=None, on_failure=None):
        """Return the retained location, or None after removal or verified absence.

        on_failure receives the error that retained the location.
        """
        location = self.path
        try:
            with contextlib.ExitStack() as handles:
                parent = os.open(location.parent, SCRATCH_DIRECTORY_FLAGS)
                handles.callback(os.close, parent)
                if self.directory_identity(os.fstat(parent)) != self.parent_identity:
                    raise ValueError("scratch parent identity changed")

                def open_directory(name, directory):
                    try:
                        descriptor = os.open(name, SCRATCH_DIRECTORY_FLAGS, dir_fd=directory)
                    except FileNotFoundError:
                        return None
                    handles.callback(os.close, descriptor)
                    return descriptor

                quarantine = None
                if retirement is not None:
                    quarantine_name = retirement["name"]
                    quarantine_identity = retirement["identity"]
                    quarantine = open_directory(quarantine_name, parent)
                    if quarantine is not None:
                        native_directory_stat_identity(os.fstat(quarantine), expected=quarantine_identity)
                        location = self.path.parent / quarantine_name / "scratch"

                claimed = open_directory("scratch", quarantine) if quarantine is not None else None
                source = None
                if claimed is None:
                    location = self.path
                    source = open_directory(self.path.name, parent)
                    if source is None and quarantine is None:
                        return None
                    if source is not None:
                        native_directory_stat_identity(os.fstat(source), expected=self.identity)
                    if quarantine is None:
                        quarantine_name = ".retire-scratch." + uuid.uuid4().hex
                        os.mkdir(quarantine_name, mode=0o700, dir_fd=parent)
                        quarantine = os.open(quarantine_name, SCRATCH_DIRECTORY_FLAGS, dir_fd=parent)
                        handles.callback(os.close, quarantine)
                        quarantine_identity = native_directory_stat_identity(os.fstat(quarantine))
                try:
                    if self.directory_identity(self.path.parent.lstat()) != self.parent_identity:
                        raise ValueError("scratch parent moved before retirement")
                    native_directory_stat_identity(
                        os.stat(quarantine_name, dir_fd=parent, follow_symlinks=False), expected=quarantine_identity
                    )
                    if claimed is None and source is not None:
                        if save_retirement is not None:
                            save_retirement({"name": quarantine_name, "identity": quarantine_identity})
                        native_exclusive_rename(parent, self.path.name, quarantine, "scratch")
                        claimed = source
                        location = self.path.parent / quarantine_name / "scratch"
                    if claimed is not None:
                        native_directory_stat_identity(os.fstat(claimed), expected=self.identity)
                        native_directory_stat_identity(
                            os.stat("scratch", dir_fd=quarantine, follow_symlinks=False), expected=self.identity
                        )
                        remove_scratch_contents(claimed, self.identity[0])
                        native_directory_stat_identity(
                            os.stat("scratch", dir_fd=quarantine, follow_symlinks=False), expected=self.identity
                        )
                        os.rmdir("scratch", dir_fd=quarantine)
                finally:
                    # Retain any recoverable contents after an incomplete claim or removal.
                    with contextlib.suppress(OSError):
                        native_directory_stat_identity(
                            os.stat(quarantine_name, dir_fd=parent, follow_symlinks=False), expected=quarantine_identity
                        )
                        os.rmdir(quarantine_name, dir_fd=parent)
        except (OSError, ValueError) as error:
            print(f"Left GitX verification scratch {location}: {error}", file=sys.stderr, flush=True)
            if on_failure is not None:
                on_failure(error)
            return location
        return None


# Scratch that is no longer provably ours: a moved or replaced parent or entry,
# a link, or contents on another volume. Retrying cannot resolve these.
SCRATCH_CONFLICT_ERRNOS = frozenset({errno.EXDEV, errno.ELOOP, errno.ENOTDIR})


def retained_scratch_failure(errors):
    """Describe why scratch was retained, and whether removing it again may succeed."""
    if not errors:
        return {"type": None, "errno": None}, False
    error = errors[-1]
    code = getattr(error, "errno", None)
    conflict = isinstance(error, (ValueError, NativeEvidenceError)) or code in SCRATCH_CONFLICT_ERRNOS
    return {"type": type(error).__name__, "errno": code}, not conflict


def remove_scratch_contents(directory, device):
    for name in os.listdir(directory):
        metadata = os.stat(name, dir_fd=directory, follow_symlinks=False)
        if metadata.st_dev != device:
            raise OSError(errno.EXDEV, "Scratch entry is on another volume", name)
        if stat.S_ISDIR(metadata.st_mode):
            child = os.open(name, SCRATCH_DIRECTORY_FLAGS, dir_fd=directory)
            try:
                identity = OwnedScratchDirectory.directory_identity(metadata)
                native_directory_stat_identity(os.fstat(child), expected=identity)
                remove_scratch_contents(child, device)
                native_directory_stat_identity(
                    os.stat(name, dir_fd=directory, follow_symlinks=False), expected=identity
                )
                os.rmdir(name, dir_fd=directory)
            finally:
                os.close(child)
        else:
            os.unlink(name, dir_fd=directory)


@contextlib.contextmanager
def verification_scratch(storage):
    """Own tool and fixture scratch immediately, including during partial setup."""
    with contextlib.ExitStack() as scratch:
        try:
            tools, fixtures = (
                allocate_run_scratch(scratch, parent, storage.device)
                for parent in verification_scratch_roots(storage)
            )
        except OSError as error:
            raise StorageConfigurationError(f"Cannot prepare profiled GitX scratch: {error}") from error
        print(f"GitX verification scratch is on {storage.volume}. XCTest fixtures are in "
              f"{fixtures}", file=sys.stderr, flush=True)
        yield {"TMPDIR": tools, "GITX_TEST_SCRATCH_ROOT": fixtures, "TEST_RUNNER_GITX_TEST_SCRATCH_ROOT": fixtures}


def allocate_run_scratch(stack, parent, device):
    scratch = OwnedScratchDirectory.allocate(parent, "v.", device=device)
    stack.callback(scratch.remove)
    return str(scratch.path) + "/"


def runtime_scratch(operation, *, verified=False, log_stopped=False):
    record = ROOT / "build/Logs/run-app/runtime-scratch.json"
    if operation == "create":
        if record.exists() or record.is_symlink():
            raise ValueError("A previous runtime scratch record needs reconciliation")
        storage = read_local_verification_storage()
        parent = verification_scratch_roots(storage)[0] if storage else pathlib.Path(os.environ.get("TMPDIR") or "/tmp")
        scratch = OwnedScratchDirectory.allocate(parent, RUNTIME_SCRATCH_PREFIX, device=storage.device if storage else None)
        try:
            # The launcher leads its own process group (the guard starts it in a
            # new session), and every child it forks stays in that group until
            # it execs. Recovery without process records waits for the group.
            atomic_json(record, {"checkout": str(ROOT), "phase": "prepared", "path": str(scratch.path),
                                 "parentIdentity": scratch.parent_identity, "identity": scratch.identity,
                                 "launcherProcessGroup": os.getpgrp()})
        except (OSError, ValueError):
            scratch.remove()
            raise
        print(scratch.path)
        return
    if operation == "retry-retained":
        retry_retained_runtime_scratch(record.parent)
        return
    if not record.exists() and not record.is_symlink() and operation == "retire":
        return
    descriptor, _ = open_owned_regular(record, maximum=4096)
    with os.fdopen(descriptor) as stream:
        ownership = json.load(stream)
    if not isinstance(ownership, dict) or ownership.get("checkout") != str(ROOT):
        raise ValueError("Invalid runtime scratch owner")
    phase = ownership.get("phase")
    if operation == "launch-group":
        group = ownership.get("launcherProcessGroup")
        if group is None:
            return  # Recorded before launches kept their process group.
        if type(group) is not int or group <= 1:
            raise ValueError("Invalid runtime scratch launch process group")
        print(group)
        return
    if operation in ("arm", "arm-app"):
        expected, next_phase = (("prepared", "launching-log") if operation == "arm"
                                else ("launching-log", "launching-app"))
        if phase != expected:
            raise ValueError("Invalid runtime scratch handoff")
        atomic_json(record, ownership | {"phase": next_phase})
        return
    if phase not in ("prepared", "launching", "launching-log", "launching-app", "stopped"):
        raise ValueError("Invalid runtime scratch phase")
    if not (verified or phase in ("prepared", "stopped") or phase == "launching-log" and log_stopped):
        raise ValueError(f"Cannot verify that the runtime scratch at {ownership.get('path')} is no longer in use "
                         f"(launch phase {phase})")
    scratch, retirement = runtime_scratch_owner(ownership, phase)
    if phase != "stopped":
        ownership = ownership | {"phase": "stopped"}
        atomic_json(record, ownership)

    def checkpoint(value):
        nonlocal ownership
        updated = ownership | {"retirement": value}
        atomic_json(record, updated)
        ownership = updated

    errors = []
    retained = scratch.remove(retirement, save_retirement=checkpoint, on_failure=errors.append)
    if retained:
        # Archive, rather than keep, the active record: a launch must not wait
        # on scratch that is no longer in use. A retryable failure is retried
        # by the next stop, which every launch also runs first.
        details, retryable = retained_scratch_failure(errors)
        archived = record.with_name("retained-" + scratch.path.name + ".json")
        atomic_json(archived, ownership | {"retainedPath": str(retained), "retainedError": details,
                                           "retryable": retryable})
        print(f"Archived the retained runtime scratch record at {archived}; "
              + ("the next stop or launch retries its removal." if retryable else
                 "its ownership changed, so remove it by hand after checking it."), file=sys.stderr, flush=True)
    record.unlink()


def runtime_scratch_owner(ownership, phase):
    """Return the owned scratch a runtime record names, and its retirement checkpoint."""
    path = pathlib.Path(ownership.get("path", ""))
    parent_identity, identity = ownership.get("parentIdentity"), ownership.get("identity")
    if (not path.is_absolute() or not re.fullmatch(re.escape(RUNTIME_SCRATCH_PREFIX) + r"[a-f0-9]{32}", path.name)
            or not native_identity_shape(parent_identity) or not native_identity_shape(identity)):
        raise ValueError("Invalid runtime scratch identity")
    retirement = ownership.get("retirement")
    if retirement is not None and (phase != "stopped" or not isinstance(retirement, dict)
                                  or not isinstance(retirement.get("name"), str)
                                  or not re.fullmatch(r"\.retire-scratch\.[a-f0-9]{32}", retirement["name"])
                                  or not native_identity_shape(retirement.get("identity"))):
        raise ValueError("Invalid runtime scratch retirement location")
    return OwnedScratchDirectory(path, tuple(parent_identity), tuple(identity)), retirement


def retry_retained_runtime_scratch(directory):
    """Retry removing archived runtime scratch whose failure may have been transient. Never raises."""
    for archived in sorted(directory.glob("retained-" + RUNTIME_SCRATCH_PREFIX + "*.json")):
        try:
            descriptor, _ = open_owned_regular(archived, maximum=8192)
            with os.fdopen(descriptor) as stream:
                ownership = json.load(stream)
            if not isinstance(ownership, dict) or ownership.get("checkout") != str(ROOT):
                raise ValueError("Invalid runtime scratch owner")
            if "retryable" not in ownership:
                print(f"Retained runtime scratch archive {archived} has no retry classification; inspect it manually.",
                      file=sys.stderr, flush=True)
                continue
            if ownership.get("retryable") is not True:
                continue
            scratch, retirement = runtime_scratch_owner(ownership, ownership.get("phase"))

            def checkpoint(value, archived=archived):
                nonlocal ownership
                ownership = ownership | {"retirement": value}
                atomic_json(archived, ownership)

            errors = []
            retained = scratch.remove(retirement, save_retirement=checkpoint, on_failure=errors.append)
            if retained is None:
                archived.unlink()
                print(f"Retired retained runtime scratch {scratch.path}", file=sys.stderr, flush=True)
            else:
                details, retryable = retained_scratch_failure(errors)
                atomic_json(archived, ownership | {"retainedPath": str(retained), "retainedError": details,
                                                   "retryable": retryable})
        except (OSError, ValueError) as error:
            print(f"Cannot retry retained runtime scratch {archived}: {error}", file=sys.stderr, flush=True)


@contextlib.contextmanager
def local_verification_storage(root=ROOT, *, scratch=True):
    if "GITX_TEST_FIXTURE_STORAGE_ROOT" in os.environ:
        raise StorageConfigurationError("Native diagnostic sandbox paths are managed by scripts/xcodebuild.sh.")
    storage = read_local_verification_storage(root)
    if storage is None:
        yield None
        return

    try:
        environment = profiled_environment(storage)
    except OSError as error:
        raise StorageConfigurationError(f"Cannot prepare profiled GitX storage: {error}") from error
    with contextlib.ExitStack() as stack:
        if scratch:
            environment.update(stack.enter_context(verification_scratch(storage)))
        with applied_environment(environment):
            yield storage


@contextlib.contextmanager
def applied_environment(environment):
    previous = {key: os.environ.get(key) for key in environment}
    previous_tempdir = tempfile.tempdir
    os.environ.update(environment)
    if "TMPDIR" in environment:
        tempfile.tempdir = environment["TMPDIR"]
    try:
        yield
    finally:
        tempfile.tempdir = previous_tempdir
        for key, value in previous.items():
            if value is None:
                os.environ.pop(key, None)
            else:
                os.environ[key] = value


class ResourceDefinitionError(ValueError):
    def __init__(self, message, category="resource-definition-unavailable"):
        self.category = category
        super().__init__(message)


class StorageConfigurationError(ResourceDefinitionError):
    """Verification cannot safely use the requested local storage."""


def toolchain_identity(developer=None):
    developer = developer or os.environ.get("GITX_DEVELOPER_DIR") or os.environ.get("DEVELOPER_DIR") or "/Applications/Xcode.app/Contents/Developer"
    try:
        value = subprocess.check_output([str(pathlib.Path(developer) / "usr/bin/xcodebuild"), "-version"], timeout=15).decode().strip()
        match = re.fullmatch(r"Xcode [0-9]+(?:\.[0-9]+)*\nBuild version ([A-Za-z0-9]+)", value)
        if match is None or match[1].lower() == "unknown":
            raise ValueError("Incomplete or malformed Xcode version output")
        return value
    except (OSError, subprocess.SubprocessError, ValueError) as error:
        raise ResourceDefinitionError("Cannot determine verification toolchain: " + str(error)) from error


def cache_paths(root=ROOT, configuration="Debug", instrumentation="plain", developer=None, toolchain=None):
    root = pathlib.Path(root).resolve()
    storage = read_local_verification_storage(root)
    developer = developer or os.environ.get("GITX_DEVELOPER_DIR") or os.environ.get("DEVELOPER_DIR")
    developer = developer or "/Applications/Xcode.app/Contents/Developer"
    if toolchain is None:
        try:
            toolchain = toolchain_identity(developer)
        except ResourceDefinitionError:
            toolchain = str(developer)
    base = verification_cache_root(root)
    base = base / digest(str(root).encode())[:16] / digest(toolchain.encode())[:16]
    # Counter updates are part of instrumentation identity. Never reuse the
    # products previously compiled with racing, non-atomic coverage counters.
    partition = base / configuration / ("correctness-atomic" if instrumentation == "correctness" else instrumentation)
    resolve = storage.path if storage else lambda path: pathlib.Path(path).expanduser().resolve()
    derived_override = os.environ.get("GITX_DERIVED_DATA")
    derived = resolve(derived_override or partition / "DerivedData")
    if instrumentation == "version-contract" and derived_override:
        # Never rebuild an explicitly supplied correctness product directory.
        derived = resolve(derived.with_name(derived.name + "-version-contract"))
    swift_pm = resolve(os.environ.get("GITX_SWIFTPM_BUILD_ROOT") or partition / "SwiftPM")
    if storage:
        for package in ("GitXCore", "ForgeKit"):
            storage.path(swift_pm / package)
    paths = {"derivedData": str(derived),
             "swiftPM": str(swift_pm),
             "sourcePackages": str(resolve(os.environ.get("GITX_SOURCE_PACKAGE_CACHE") or base / "SourcePackages")),
             "toolchain": toolchain}
    if storage:
        paths["swiftPMCache"] = str(storage.path(swift_pm / "SharedCache"))
    return paths


class ResourceBusy(RuntimeError):
    def __init__(self, resource, owner):
        self.resource, self.owner = resource, owner
        super().__init__(f"Resource busy: {resource}; owning run {owner.get('runId', 'unknown')}; "
                         f"PID {owner.get('pid', 'unknown')}; receipt {owner.get('receipt', 'unknown')}. "
                         "Wait for that run to finish or interrupt its owning session.")


def resource_failure_fields(error):
    """Shared blocked outcome; callers retain their own receipt ownership and context."""
    busy = isinstance(error, ResourceBusy)
    fields = {"status": "blocked", "exitCode": 75 if busy else 2,
              "category": "resource-busy" if busy else error.category,
              "problem": str(error), "deliveryEligible": False,
              "finishedAt": dt.datetime.now(dt.timezone.utc).isoformat()}
    if busy:
        fields.update(owner=error.owner, resource=error.resource)
    return fields


def canonical_resource(resource):
    return resource if resource.startswith("desktop:") else str(pathlib.Path(resource).expanduser().resolve())


class Leases:
    def __init__(self, resources, owner, lock_root=LOCK_ROOT, inherited=None, wait_seconds=0):
        if not math.isfinite(wait_seconds) or wait_seconds < 0:
            raise ValueError("Resource wait must be finite and nonnegative")
        self.wait_limit = wait_seconds
        self.wait_seconds = 0.0
        self.resources = sorted({canonical_resource(r) for r in resources})
        self.owner, self.lock_root = owner, pathlib.Path(lock_root)
        self.inherited = inherited if inherited is not None else json.loads(os.environ.get("GITX_RESOURCE_LEASES", "{}"))
        self.held, self.opened = {}, []
        self.broker = None
        self.broker_thread = None
        self.broker_directory = None

    @staticmethod
    def authenticated(resource, prior):
        try:
            with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as client:
                client.settimeout(1)
                client.connect(prior["socket"])
                client.sendall(json.dumps({"resource": digest(resource.encode()), "token": prior["token"]}).encode() + b"\n")
                reply = b""
                while len(reply) < 128:
                    data = client.recv(128 - len(reply))
                    if not data:
                        return reply == b"owned"
                    reply += data
                    if b"\n" in reply:
                        return reply == b"owned\n"
                return False
        except (OSError, KeyError, ValueError):
            return False

    def start_broker(self):
        # External macOS tools spawn persistent daemons. Passing lock FDs to a
        # shell leaks leases into those daemons, even after the shell exits.
        # Only this Python owner holds lock FDs; nested commands authenticate
        # over a private local socket while that owner is alive.
        if not self.opened:
            return
        self.broker_directory = tempfile.TemporaryDirectory(prefix="gitx-lease-")
        path = str(pathlib.Path(self.broker_directory.name) / "s")
        if len(os.fsencode(path)) >= 104:
            # Darwin limits Unix socket addresses to 104 bytes, including NUL.
            self.broker_directory.cleanup()
            self.broker_directory = tempfile.TemporaryDirectory(prefix="gitx-lease-", dir="/tmp")
            path = str(pathlib.Path(self.broker_directory.name) / "s")
        self.broker = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.broker.bind(path)
        self.broker.listen(16)
        self.broker.settimeout(.2)
        for value in self.held.values():
            if "socket" not in value:
                value["socket"] = path
        tokens = {digest(resource.encode()): value["token"] for resource, value in self.held.items() if value["socket"] == path}
        broker = self.broker
        def serve():
            while True:
                try:
                    connection, _ = broker.accept()
                except socket.timeout:
                    continue
                except OSError:
                    return
                with connection:
                    try:
                        connection.settimeout(1)
                        data = b""
                        while b"\n" not in data and len(data) <= 4096:
                            chunk = connection.recv(min(4097 - len(data), 4096))
                            if not chunk:
                                break
                            data += chunk
                        if len(data) > 4096:
                            continue
                        request = json.loads(data)
                        owned = tokens.get(request.get("resource")) == request.get("token") and request.get("resource") in tokens
                        connection.sendall(b"owned\n" if owned else b"denied\n")
                    except (OSError, ValueError):
                        pass
        self.broker_thread = threading.Thread(target=serve, daemon=True)
        self.broker_thread.start()

    def __enter__(self):
        started = time.monotonic()
        last_owner = None
        while True:
            try:
                result = self.acquire()
                self.wait_seconds = time.monotonic() - started
                return result
            except ResourceBusy as error:
                elapsed = time.monotonic() - started
                if elapsed >= self.wait_limit:
                    self.wait_seconds = elapsed
                    raise
                notice = (error.resource, error.owner.get("runId"), error.owner.get("pid"))
                if notice != last_owner:
                    print(f"Waiting up to {self.wait_limit:g}s: {error}", file=sys.stderr, flush=True)
                    last_owner = notice
                time.sleep(min(.2, self.wait_limit - elapsed))

    def acquire(self):
        self.held = {}
        self.lock_root.mkdir(parents=True, exist_ok=True)
        try:
            for resource in self.resources:
                path = self.lock_root / (digest(resource.encode()) + ".lock")
                prior = self.inherited.get(resource)
                if prior and self.authenticated(resource, prior):
                    self.held[resource] = prior
                    continue
                stream = path.open("a+")
                try:
                    fcntl.flock(stream, fcntl.LOCK_EX | fcntl.LOCK_NB)
                except BlockingIOError:
                    stream.seek(0)
                    try:
                        owner = json.load(stream)
                    except ValueError:
                        owner = {}
                    stream.close()
                    raise ResourceBusy(resource, owner)
                self.opened.append(stream)
                token = uuid.uuid4().hex
                stream.seek(0)
                stream.truncate()
                json.dump(self.owner | {"token": token, "resource": resource}, stream)
                stream.flush()
                os.set_inheritable(stream.fileno(), False)
                self.held[resource] = {"token": token}
            self.start_broker()
        except BaseException:
            self.__exit__(None, None, None)
            raise
        return self

    def environment(self):
        return os.environ | {"GITX_RESOURCE_LEASES": json.dumps(self.inherited | self.held),
                             "GITX_VERIFICATION_PRODUCER": json.dumps(self.owner.get("producer")),
                             "GITX_SESSION_ID": os.environ.get("GITX_SESSION_ID", self.owner["runId"])}

    def descriptors(self):
        return ()

    def __exit__(self, *_):
        try:
            if self.broker:
                self.broker.close()
                if self.broker_thread:
                    self.broker_thread.join(timeout=2)
                self.broker = None
            if self.broker_directory:
                self.broker_directory.cleanup()
                self.broker_directory = None
        finally:
            # Descriptor ownership ends even if broker-directory cleanup fails.
            # Inherited parent leases are never unlocked here.
            for stream in self.opened:
                stream.close()
            self.opened.clear()


def inherited_ownership():
    """Receipt helpers inherit their long-lived owner's authenticated holdings."""
    try:
        holdings = json.loads(os.environ.get("GITX_RESOURCE_LEASES", "{}"))
        producer = json.loads(os.environ.get("GITX_VERIFICATION_PRODUCER", "null"))
    except (ValueError, TypeError):
        return None, []
    if not isinstance(holdings, dict):
        return None, []
    resources = sorted(resource for resource, prior in holdings.items()
                       if isinstance(resource, str) and isinstance(prior, dict) and Leases.authenticated(resource, prior))
    if (not resources or not isinstance(producer, dict) or type(producer.get("pid")) is not int or
            producer["pid"] <= 0 or not isinstance(producer.get("started"), str) or not producer["started"]):
        producer = None
    return producer, resources


def desktop_checks():
    if platform.system() != "Darwin":
        return [{"name": "desktop-unavailable", "status": "failed", "detail": "App-host tests require a local macOS console session."}]
    result = subprocess.run(["/usr/sbin/scutil"], input="show State:/Users/ConsoleUser\n", text=True, capture_output=True)
    output = result.stdout
    console = "Name :" in output and "Name : loginwindow" not in output and f"UID : {os.getuid()}" in output
    display = subprocess.run(["/usr/sbin/ioreg", "-n", "IODisplayWrangler", "-r"], text=True, capture_output=True)
    lock_properties = subprocess.run(
        ["/usr/sbin/ioreg", "-a", "-n", "Root", "-d", "1"], capture_output=True).stdout
    locked = console_session_locked(lock_properties, os.getuid())
    checks = [{"name": "console-session", "status": "passed" if console else "failed",
               "detail": "Active local console user." if console else "Switch to this user's macOS desktop before retrying."},
              {"name": "display", "status": "passed" if display.stdout and not locked else "failed",
               "detail": "Display available." if display.stdout and not locked else "Wake and unlock the local display, then retry."}]
    pids = subprocess.run(["pgrep", "-x", "GitX"], capture_output=True, text=True).stdout.split()
    checks.append({"name": "competing-gitx", "status": "failed" if pids else "passed",
                   "detail": f"Close competing GitX processes {', '.join(pids)} and retry." if pids else "No competing GitX process."})
    return checks


def console_session_locked(properties, uid):
    try:
        tree = plistlib.loads(properties.encode() if isinstance(properties, str) else properties)
    except (ValueError, plistlib.InvalidFileException):
        return True
    sessions = []
    def visit(value, registry_locked=False):
        if isinstance(value, dict):
            registry_locked = value.get("IOConsoleLocked", registry_locked)
            if value.get("CGSSessionUserID", value.get("kCGSSessionUserIDKey")) == uid and value.get("CGSSessionOnConsole", value.get("kCGSSessionOnConsoleKey")) is True:
                sessions.append((value, registry_locked))
            for child in value.values():
                visit(child, registry_locked)
        elif isinstance(value, list):
            for child in value:
                visit(child, registry_locked)
    visit(tree)
    if len(sessions) != 1:
        return True
    value, registry_locked = sessions[0]
    locked = value.get("CGSSessionScreenIsLocked", value.get("kCGSSessionScreenIsLockedKey", False))
    return registry_locked is not False or locked is not False


def verify_signatures(derived_data):
    products = pathlib.Path(derived_data) / "Build/Products"
    bundles = [p for p in products.glob("**/*") if p.suffix in {".app", ".framework", ".xctest"}]
    if not bundles:
        raise ValueError("signature: no built app or test products found; run build-for-testing first")
    for bundle in bundles:
        result = subprocess.run(["/usr/bin/codesign", "--verify", "--deep", "--strict", str(bundle)], capture_output=True, text=True)
        if result.returncode:
            raise ValueError(f"signature: {bundle}: {result.stderr.strip()}; rebuild with the suite's signing and instrumentation")
        if bundle.suffix == ".app" and any(bundle.glob("Contents/Frameworks/*.framework")):
            metadata = subprocess.run(["/usr/bin/codesign", "-dv", "--verbose=4", str(bundle)], capture_output=True, text=True)
            description = metadata.stdout + metadata.stderr
            if "runtime)" in description and "TeamIdentifier=not set" in description:
                entitlements = subprocess.run(["/usr/bin/codesign", "-d", "--entitlements", "-", "--xml", str(bundle)], capture_output=True)
                try:
                    allows_foreign = plistlib.loads(entitlements.stdout).get("com.apple.security.cs.disable-library-validation", False)
                except (ValueError, plistlib.InvalidFileException):
                    allows_foreign = False
                if not allows_foreign:
                    raise ValueError(f"signature-incompatible: {bundle}: an ad hoc hardened host cannot load non-platform frameworks with library validation. Use the canonical local test action (ENABLE_HARDENED_RUNTIME=NO); preserve ordinary Release build settings.")
    return [str(p) for p in bundles]


def owned_processes(group):
    result = subprocess.run(["ps", "-axo", "pid=,pgid=,comm="], capture_output=True, text=True)
    return [line.strip() for line in result.stdout.splitlines()
            if len(line.split()) > 1 and line.split()[1] == str(group)]


def descendant_processes(parent):
    """Snapshot actual descendants, including nested supervisors' new groups."""
    result = subprocess.run(["ps", "-axo", "pid=,ppid=,pgid=,comm="], capture_output=True, text=True)
    table = {}
    for line in result.stdout.splitlines():
        fields = line.split(maxsplit=3)
        if len(fields) == 4:
            table[int(fields[0])] = (int(fields[1]), fields[2], fields[3])
    descendants = {parent}
    while True:
        found = {pid for pid, (ppid, _, _) in table.items() if ppid in descendants}
        if found <= descendants:
            break
        descendants.update(found)
    records = []
    for pid in descendants:
        if pid not in table:
            continue
        started = subprocess.run(["ps", "-p", str(pid), "-o", "lstart="], capture_output=True, text=True).stdout.strip()
        if started:
            _, group, command = table[pid]
            records.append({"pid": pid, "started": started, "process": f"{pid} {group} {command}"})
    return records


def detached_owned_processes(tag, existing):
    """Require an inherited session marker for hosts outside the process group.

    Never attribute another app by name or a new PID alone. Environment values
    are inspected only in memory and never copied into diagnostic artifacts.
    """
    result = subprocess.run(["ps", "-axo", "pid=,pgid=,comm="], capture_output=True, text=True)
    owned = []
    for line in result.stdout.splitlines():
        fields = line.split(maxsplit=2)
        if len(fields) < 3 or fields[0] in existing or pathlib.Path(fields[2]).name not in {"GitX", "GitXUITests-Runner"}:
            continue
        pid = fields[0]
        environment = subprocess.run(["ps", "eww", "-p", pid, "-o", "command="], capture_output=True, text=True).stdout
        if re.search(r"(?:^| )GITX_VERIFICATION_SESSION=" + re.escape(tag) + r"(?: |$)", environment):
            started = subprocess.run(["ps", "-p", pid, "-o", "lstart="], capture_output=True, text=True).stdout.strip()
            owned.append({"pid": int(pid), "started": started, "process": line.strip()})
    return owned


def stop_detached(processes, signal_number=signal.SIGTERM):
    for process in processes:
        pid = process["pid"]
        current = subprocess.run(["ps", "-p", str(pid), "-o", "lstart="], capture_output=True, text=True).stdout.strip()
        if current and current == process["started"]:
            with contextlib.suppress(ProcessLookupError):
                os.kill(pid, signal_number)


def diagnostics(directory, group, category, detached=()):
    directory = pathlib.Path(directory)
    directory.mkdir(parents=True, exist_ok=True)
    processes = list({line.split()[0]: line for line in
                      owned_processes(group) + [process["process"] for process in detached]}.values())
    atomic_json(directory / "blocker.json", {"category": category, "ownedProcessGroup": group,
                "processes": processes, "nextAction": "Inspect retained logs and samples; retry after resolving the reported blocker."})
    for line in processes:
        pid = line.split()[0]
        if platform.system() == "Darwin" and category != "interrupted":
            subprocess.run(["/usr/bin/sample", pid, "1", "1", "-file", str(directory / f"sample-{pid}.txt")], capture_output=True, timeout=10)
            if pathlib.Path(line.split(maxsplit=2)[-1]).name == "GitX":
                log = subprocess.run(["/usr/bin/log", "show", "--last", "5m", "--style", "compact", "--predicate", f"processIdentifier == {pid}"], capture_output=True, timeout=15)
                (directory / f"gitx-{pid}.log").write_bytes(log.stdout + log.stderr)
                if shutil.which("peekaboo"):
                    capture = subprocess.run(["peekaboo", "image", "--pid", pid, "--path", str(directory / f"gitx-{pid}.png")], capture_output=True, timeout=15)
                    (directory / f"capture-{pid}.log").write_bytes(capture.stdout + capture.stderr)


class CapturedConsole:
    """Keep the full log on disk; a slow console must never stall the producer."""

    def __init__(self, path):
        candidate = pathlib.Path(path)
        if candidate.is_symlink():
            raise ValueError("Refusing symlink command output")
        self.path = candidate.resolve()
        if not self.path.is_relative_to(verification_artifact_root(ROOT).resolve()):
            raise ValueError("Command output must stay inside the configured verification artifact directory")
        descriptor = os.open(self.path, os.O_WRONLY | os.O_CREAT | os.O_NOFOLLOW | os.O_NONBLOCK, 0o600)
        try:
            if not stat.S_ISREG(os.fstat(descriptor).st_mode):
                raise ValueError("Command output must be a regular file")
            os.ftruncate(descriptor, 0)
            self.stream = os.fdopen(descriptor, 'wb', buffering=0)
        except BaseException:
            os.close(descriptor)
            raise
        self.ready = threading.Event()
        self.finished = threading.Event()
        self.captured_bytes = 0
        self.mirrored_bytes = 0
        self.console_error = None
        self.console = sys.stdout.fileno()
        self.reader = self.path.open('rb', buffering=0)
        self.worker = threading.Thread(target=self.mirror, daemon=True, name='verification-console')
        self.worker.start()

    def mirror(self):
        try:
            with self.reader:
                while True:
                    self.ready.clear()
                    data = self.reader.read(65536)
                    if data:
                        remaining = memoryview(data)
                        while remaining:
                            written = os.write(self.console, remaining)
                            self.mirrored_bytes += written
                            remaining = remaining[written:]
                    elif self.finished.is_set():
                        return
                    else:
                        self.ready.wait()
        except OSError as error:
            self.console_error = type(error).__name__

    def write(self, data):
        remaining = memoryview(data)
        while remaining:
            written = self.stream.write(remaining)
            self.captured_bytes += written
            remaining = remaining[written:]
        self.ready.set()

    def close(self):
        flush_error, close_error = None, None
        try:
            os.fsync(self.stream.fileno())
        except OSError as error:
            flush_error = type(error).__name__
        finally:
            try:
                self.stream.close()
            except OSError as error:
                close_error = type(error).__name__
            self.finished.set()
            self.ready.set()
            # The mirror may be blocked inside the caller's console pipe. Its
            # daemon cannot delay the watchdog, child completion, or CLI exit.
            self.worker.join(timeout=1)
        return {"path": str(self.path), "capturedBytes": self.captured_bytes,
                "mirroredBytes": self.mirrored_bytes, "consoleError": self.console_error,
                "flushError": flush_error, "closeError": close_error,
                "consoleComplete": not self.worker.is_alive() and self.mirrored_bytes == self.captured_bytes}



class ConsoleRelay:
    """Relay command output to stdout without ever blocking the supervisor.

    Output is spooled to an unlinked file and one daemon thread writes it to
    stdout, so a reader that stops reading cannot hold up the watchdog,
    interruption or process cleanup. Nothing is dropped: callers drain once
    they hold no shared resources, and process exit drains as a backstop.
    """

    def __init__(self, spool_directory, console):
        descriptor, name = tempfile.mkstemp(prefix=".console-relay-", dir=spool_directory)
        os.unlink(name)
        self.spool = descriptor
        self.console = console
        self.condition = threading.Condition()
        self.spooled = 0
        self.mirrored = 0
        self.console_error = None
        self.worker = threading.Thread(target=self.mirror, daemon=True, name="verification-relay")
        self.worker.start()

    def write(self, data):
        with self.condition:
            if self.console_error is not None:
                return  # The reader is gone; there is nowhere left to deliver output.
            view = memoryview(data)
            try:
                while view:
                    written = os.pwrite(self.spool, view, self.spooled)
                    self.spooled += written
                    view = view[written:]
            finally:
                # Mirror whatever was spooled, even when a later write failed,
                # so drain never waits on bytes the worker was not woken for.
                self.condition.notify_all()

    def mirror(self):
        while True:
            with self.condition:
                while self.mirrored == self.spooled:
                    if self.spooled:
                        # Caught up: reclaim the spool before waiting.
                        os.ftruncate(self.spool, 0)
                        self.spooled = self.mirrored = 0
                    self.condition.wait()
                offset, size = self.mirrored, min(65536, self.spooled - self.mirrored)
            try:
                data = os.pread(self.spool, size, offset)
                written = os.write(self.console, data)
            except OSError as error:
                with self.condition:
                    self.console_error = error
                    self.condition.notify_all()
                return
            with self.condition:
                self.mirrored += written
                self.condition.notify_all()

    def drain(self):
        """Wait until every relayed byte reached stdout or stdout failed."""
        with self.condition:
            while self.mirrored != self.spooled and self.console_error is None and self.worker.is_alive():
                self.condition.wait(timeout=1)
            return self.console_error


@dataclasses.dataclass
class RequiredStdout:
    """Report delivery separately from the result that the owned command produced."""

    output: tuple[ConsoleRelay, pathlib.Path] | None = None

    def finish(self, status):
        # Call after the command has finalized its receipts and released its resources.
        if self.output is None:
            return status
        relay, directory = self.output
        error = relay.drain()
        if error is None:
            return status
        report = directory / "stdout-delivery.json"
        try:
            atomic_json(report, {"category": "stdout-delivery-failed", "errno": error.errno, "commandExitCode": status})
        except OSError as diagnostic_error:
            with contextlib.suppress(OSError):
                print(f"Cannot write stdout delivery diagnostics: {diagnostic_error}", file=sys.stderr)
        with contextlib.suppress(OSError):
            print(f"Verification blocker: stdout-delivery-failed ({error}). Diagnostics: {report}", file=sys.stderr)
        return status or 74


CONSOLE_RELAYS = {}
CONSOLE_RELAY_LOCK = threading.Lock()


def console_relay(spool_directory, console=1):
    """The process's one relay for a console stream, so successive output stays in order."""
    with CONSOLE_RELAY_LOCK:
        relay = CONSOLE_RELAYS.get(console)
        if relay is None:
            relay = CONSOLE_RELAYS[console] = ConsoleRelay(spool_directory, console)
            atexit.register(relay.drain)
        return relay


def drain_console_relay():
    """Deliver relayed output. Call only once shared resources are released: the reader sets the pace."""
    with CONSOLE_RELAY_LOCK:
        relays = list(CONSOLE_RELAYS.values())
    for relay in relays:
        relay.drain()


class RelayedText(io.TextIOBase):
    """A text console that hands everything to a ConsoleRelay, so writing never blocks."""

    def __init__(self, relay):
        super().__init__()
        self.relay = relay

    @property
    def encoding(self):
        return "utf-8"

    def writable(self):
        return True

    def write(self, text):
        self.relay.write(text.encode("utf-8", "backslashreplace"))
        return len(text)


@contextlib.contextmanager
def relayed_console(spool_directory):
    """Relay this process's own stdout and stderr while it holds shared resources.

    Enter it before acquiring leases: leaving it restores the streams and only
    then drains, after every inner context has released what it held. A stream
    a caller already redirected into its own file stays as it is.
    """
    spool = pathlib.Path(spool_directory)
    spool.mkdir(parents=True, exist_ok=True)
    with contextlib.ExitStack() as stack:
        for name, descriptor, redirect in (("stdout", 1, contextlib.redirect_stdout), ("stderr", 2, contextlib.redirect_stderr)):
            stream = getattr(sys, name)
            if stream is not getattr(sys, "__" + name + "__"):
                continue
            with contextlib.suppress(OSError, ValueError):
                stream.flush()  # Earlier output precedes everything relayed.
            stack.enter_context(redirect(RelayedText(console_relay(spool, descriptor))))
        try:
            yield
        finally:
            stack.close()
            drain_console_relay()


def forward_console(descriptor, relay, failure):
    """Copy a child's console pipe into a relay, retaining the first read or spool error."""
    try:
        while data := os.read(descriptor, 65536):
            if not failure:
                try:
                    relay.write(data)
                except OSError as error:
                    # Keep reading so the child never blocks on its console.
                    failure.update(operation="spool", errno=error.errno)
    except OSError as error:
        if not failure:
            failure.update(operation="read", errno=error.errno)
    finally:
        os.close(descriptor)


def test_output_started(data):
    return any(marker in data for marker in (b"Test Suite ", b"Test Case ", b"Test case '"))


NATIVE_RECORD_NAME = re.compile(r'(startup|capture)-[0-9]+-[A-Fa-f0-9-]+\.json')
NATIVE_STDERR_NAME = re.compile(r'GitX-[0-9]+-[A-Fa-f0-9-]+\.stderr\.log')
NATIVE_CAPTURE_RECORD_NAME = re.compile(r'capture-[0-9]+-[A-Fa-f0-9-]+\.json')
NATIVE_RETIRED_NAME = re.compile(r'\.gitx-native-retired-[0-9a-f]{32}')


class NativeEvidenceError(OSError):
    """An inspected identity is invalid, rather than merely inaccessible."""

    def __init__(self, message, *, detail=None, error_number=errno.EPERM, entry=None):
        self.detail, self.entry = detail, entry
        super().__init__(error_number, message)


class NativeInvalidControlError(NativeEvidenceError):
    """An invalid persistent control is report-only, regardless of its detail."""


def open_owned_regular(path, *, directory=None, maximum=None, identity=None, flags=os.O_RDONLY):
    """Return an owned regular descriptor without following a final symlink."""
    descriptor = os.open(path, flags | os.O_NOFOLLOW | os.O_CLOEXEC | os.O_NONBLOCK, dir_fd=directory)
    try:
        info = os.fstat(descriptor)
        if (not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid() or
                (maximum is not None and info.st_size > maximum) or
                (identity is not None and (info.st_dev, info.st_ino) != identity)):
            raise NativeEvidenceError('Native file identity is not valid')
        return descriptor, info
    except BaseException:
        os.close(descriptor)
        raise


class ExclusiveRenameUnavailable(OSError):
    """The platform provides no exclusive rename syscall."""


def exclusive_native_rename(source, destination, *, sync_parent=False):
    directory = -2 if sys.platform == 'darwin' else -100  # AT_FDCWD differs on Darwin.
    native_exclusive_rename(directory, source, directory, destination)
    if sync_parent:
        parents = dict.fromkeys((pathlib.Path(source).parent, pathlib.Path(destination).parent))
        for parent in parents:
            sync_native_directory(parent)


def native_exclusive_rename(source_directory, source, destination_directory, destination):
    """One platform dispatch for both publication paths and pinned directory names."""
    library = ctypes.CDLL(None, use_errno=True)
    if sys.platform == 'darwin' and hasattr(library, 'renameatx_np'):
        rename, flags = library.renameatx_np, 4  # RENAME_EXCL
    elif hasattr(library, 'renameat2'):
        rename, flags = library.renameat2, 1  # RENAME_NOREPLACE
    else:
        raise ExclusiveRenameUnavailable(errno.ENOTSUP, 'Exclusive native publication is unavailable')
    rename.argtypes = (ctypes.c_int, ctypes.c_char_p, ctypes.c_int, ctypes.c_char_p, ctypes.c_uint)
    rename.restype = ctypes.c_int
    if rename(source_directory, os.fsencode(source), destination_directory, os.fsencode(destination), flags) != 0:
        code = ctypes.get_errno()
        raise OSError(code, os.strerror(code), str(destination))


def native_relative_name(name):
    if not isinstance(name, str) or not name or name in ('.', '..') or '/' in name or '\x00' in name:
        raise NativeEvidenceError('Invalid native relative name')
    return name


def exclusive_native_rename_at(directory, source, destination):
    """Claim a name within the approved parent; there is no path fallback."""
    source, destination = native_relative_name(source), native_relative_name(destination)
    native_exclusive_rename(directory, source, directory, destination)


def read_native_record(directory, name, invocation, session):
    """Read one complete owned record; substituted files remain untrusted."""
    if not NATIVE_RECORD_NAME.fullmatch(name):
        return None
    try:
        descriptor, _ = open_owned_regular(name, directory=directory, maximum=65536)
        with os.fdopen(descriptor, 'rb') as stream:
            record = json.loads(stream.read(65537))
        if (not isinstance(record, dict) or type(record.get('schemaVersion')) is not int or
                record['schemaVersion'] != 1 or record.get('invocationID') != invocation or
                record.get('verificationSession') != session or type(record.get('pid')) is not int or record['pid'] <= 0):
            return None
        expected_event = 'bundle-start' if name.startswith('startup-') else 'capture'
        if record.get('event') != expected_event or int(name.split('-')[1]) != record['pid']:
            return None
        failure = record.get('publicationError')
        if failure is not None:
            operations = {'validate-record', 'open-directory', 'inspect-directory', 'validate-directory',
                          'create-record', 'encode-record', 'write-record', 'flush-record', 'publish-record'}
            if (not isinstance(failure, dict) or failure.get('operation') not in operations or
                    failure.get('category') not in {'system', 'configuration', 'ownership', 'serialization', 'unexpected'} or
                    (failure.get('errno') is not None and (type(failure['errno']) is not int or not 0 < failure['errno'] < 65536))):
                return None
        return record
    except (OSError, ValueError, UnicodeError):
        return None


class NativeTestProgress:
    """Cache immutable accepted records; only bundle records can establish startup."""

    def __init__(self, directory, invocation, session, bundles):
        descriptor = os.open(directory, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC)
        try:
            if os.fstat(descriptor).st_uid != os.getuid():
                raise OSError(errno.EPERM, 'Progress directory has a different owner')
        except BaseException:
            os.close(descriptor)
            raise
        self.descriptor = descriptor
        self.invocation, self.session, self.bundles = invocation, session, set(bundles)
        self.accepted = {}
        self.started = False

    def records(self):
        for name in os.listdir(self.descriptor):
            if name not in self.accepted:
                record = read_native_record(self.descriptor, name, self.invocation, self.session)
                if record is not None:
                    self.accepted[name] = record
        return list(self.accepted.values())

    def observed(self):
        if not self.started:
            self.started = any(record.get('event') == 'bundle-start' and record.get('bundleID') in self.bundles
                               for record in self.records())
        return self.started

    def close(self):
        os.close(self.descriptor)


class NativeProgressSetupError(OSError):
    def __init__(self, operation, cause):
        self.operation = operation
        super().__init__(getattr(cause, 'errno', None) or errno.EIO, 'Required native progress setup failed')


def native_directory_identity(path, *, expected=None):
    info = pathlib.Path(path).lstat()
    return native_directory_stat_identity(info, expected=expected)


def native_directory_stat_identity(info, *, expected=None):
    if (not stat.S_ISDIR(info.st_mode) or info.st_uid != os.getuid() or
            expected is not None and tuple(expected) != (info.st_dev, info.st_ino)):
        raise NativeEvidenceError('Invalid native directory identity')
    return [info.st_dev, info.st_ino]


def descriptor_digest(descriptor):
    hasher = hashlib.sha256()
    offset = 0
    while data := os.pread(descriptor, 1024 * 1024, offset):
        hasher.update(data)
        offset += len(data)
    return hasher.hexdigest()


def sync_native_directory(path):
    descriptor = os.open(path, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC)
    try:
        os.fsync(descriptor)
    finally:
        os.close(descriptor)


class NativeRegistrationChanged(OSError):
    def __init__(self):
        super().__init__(errno.EAGAIN, 'Native registration advanced or changed')


class NativeControlLease:
    """Validate and own one persistent nonblocking lock inode, without a ledger."""

    def __init__(self, path, *, create_parent=False, boundary=contextlib.nullcontext):
        self.path = pathlib.Path(path)
        self.create_parent = create_parent
        self.boundary = boundary
        self.directory = self.lock = None

    def __enter__(self):
        with self.boundary():
            return self.acquire()

    def acquire(self):
        try:
            if self.create_parent:
                self.path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
            self.identity = native_directory_identity(self.path.parent)
            self.directory = os.open(self.path.parent, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC)
            info = os.fstat(self.directory)
            if [info.st_dev, info.st_ino] != self.identity or info.st_uid != os.getuid():
                raise NativeEvidenceError('Native control directory changed')
            try:
                existing = os.stat(self.path.name, dir_fd=self.directory, follow_symlinks=False)
            except FileNotFoundError:
                existing = None
            if existing is not None:
                self.validate_control(existing)
            self.lock = os.open(self.path.name, os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_CLOEXEC,
                                0o600, dir_fd=self.directory)
            info = os.fstat(self.lock)
            self.validate_control(info)
            fcntl.flock(self.lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            return self
        except BaseException:
            self.__exit__(None, None, None)
            raise

    @staticmethod
    def validate_control(info):
        detail = ('control-type' if not stat.S_ISREG(info.st_mode) else
                  'control-owner' if info.st_uid != os.getuid() else
                  'control-links' if info.st_nlink != 1 else
                  'control-mode' if info.st_mode & 0o077 else None)
        if detail:
            raise NativeInvalidControlError('Invalid native invocation control', detail=detail)

    def __exit__(self, *_):
        lock, directory = self.lock, self.directory
        self.lock = self.directory = None
        try:
            if lock is not None:
                os.close(lock)
        finally:
            if directory is not None:
                os.close(directory)


class NativeRegistration:
    """Coordinate one invocation's publishers without holding shared build proofs."""

    def __init__(self, path, *, create=False, retry_retained=False):
        self.path = pathlib.Path(path)
        self.create, self.retry_retained = create, retry_retained
        self.directory = self.lock = self.control = None
        self.current = None

    def __enter__(self):
        try:
            if not self.create:
                descriptor, _ = open_owned_regular(self.path, maximum=1024 * 1024)
                os.close(descriptor)
            self.control = NativeControlLease(self.path.with_name(self.path.name + '.lock'), create_parent=self.create)
            self.control.__enter__()
            self.identity, self.directory, self.lock = self.control.identity, self.control.directory, self.control.lock
            self.current = self.read()
            return self
        except BaseException:
            self.__exit__(None, None, None)
            raise

    def read_bytes(self):
        try:
            descriptor, _ = open_owned_regular(self.path.name, directory=self.directory, maximum=1024 * 1024)
        except FileNotFoundError:
            if self.create:
                return None
            raise
        with os.fdopen(descriptor, 'rb') as stream:
            return stream.read(1024 * 1024 + 1)

    def read(self):
        self.serialized = self.read_bytes()
        if self.serialized is None:
            return None
        value = json.loads(self.serialized)
        if not isinstance(value, dict):
            raise ValueError('Invalid native registration')
        return value

    def publish(self, value):
        prior = self.current
        if self.read_bytes() != self.serialized or native_directory_identity(self.path.parent) != self.identity:
            raise NativeRegistrationChanged()
        if prior:
            phases = {None: 0, 'prepared': 1, 'deleting': 2, 'retired': 3}
            if (any(prior.get(key) != value.get(key) for key in NATIVE_OWNER_IDENTITY) or
                    (prior.get('retirementState') == 'retired' and prior != value) or
                    (prior.get('retirementState') == 'retained' and value.get('retirementState') != 'retained' and not self.retry_retained) or
                    phases.get(prior.get('retirementPhase'), 0) > phases.get(value.get('retirementPhase'), 0) or
                    (prior.get('collectionComplete') and not value.get('collectionComplete')) or
                    (prior.get('status') != 'running' and value.get('status') == 'running')):
                raise NativeRegistrationChanged()
            fields = [field for field in ('retirementValidation', 'retirementCompletion', 'retirementContents') if field in prior]
            if fields and native_retirement_checkpoint(prior) != native_retirement_checkpoint(value):
                raise NativeRegistrationChanged()
            for field in fields:
                if prior[field] != value.get(field):
                    raise NativeRegistrationChanged()
        atomic_json(self.path, value)
        sync_native_directory(self.path.parent)
        self.current = copy.deepcopy(value)
        self.serialized = (json.dumps(value, indent=2, sort_keys=True) + '\n').encode()

    def __exit__(self, *_):
        if self.control is not None:
            self.control.__exit__(None, None, None)
        self.control = self.directory = self.lock = None


class NativeRegistrationSnapshot:
    """A captured version; each comparison/publication owns only a short transaction."""

    def __init__(self, path, *, retry_retained=False):
        self.path = pathlib.Path(path)
        self.retry_retained = retry_retained
        with NativeRegistration(path, retry_retained=retry_retained) as transaction:
            self.identity = transaction.identity
            self.current = transaction.current

    def publish(self, value):
        with NativeRegistration(self.path, retry_retained=self.retry_retained) as transaction:
            if transaction.identity != self.identity or transaction.current != self.current:
                raise NativeRegistrationChanged()
            transaction.publish(value)
            self.current = transaction.current


def persist_native_registration(path, value):
    with NativeRegistration(path, create=True) as registration:
        registration.publish(value)


def native_path_absent(path):
    try:
        pathlib.Path(path).lstat()
        return False
    except FileNotFoundError:
        return True


@dataclasses.dataclass(frozen=True)
class NativeRetirementOutcome:
    state: str
    reason: str | None = None
    origin: str = 'retirement'
    operation: str | None = None
    error_number: int | None = None
    report_only: bool = False
    validation_detail: str | None = None
    entry: str | None = None

    def metadata(self):
        result = {'state': self.state, 'reason': self.reason, 'origin': self.origin,
                  'operation': self.operation, 'errno': self.error_number}
        if self.report_only:
            result.update(reportOnly=True, validationDetail=self.validation_detail)
        if self.entry is not None:
            result['entry'] = self.entry
        return result


class NativeRetirementFault(Exception):
    def __init__(self, outcome):
        self.outcome = outcome
        super().__init__(outcome.reason)


def native_evidence_failure_state(origin):
    """Retryability does not determine whether an outcome may be persisted."""
    return 'deferred' if origin in {'authorization', 'registration', 'durability'} else 'retained'


def native_outcome_is_publishable(outcome):
    return not outcome.report_only and not (outcome.state == 'deferred' and
                                           outcome.origin in {'authorization', 'registration', 'producer'})


@contextlib.contextmanager
def native_retirement_boundary(origin, operation, *, evidence=False):
    """Classify at the failing boundary, independently of mutable control flow."""
    try:
        yield
    except NativeRetirementFault:
        raise
    except ResourceBusy as error:
        raise NativeRetirementFault(NativeRetirementOutcome('deferred', 'retirement-proof-held', 'authorization', operation)) from error
    except NativeRetirementDeferred as error:
        raise NativeRetirementFault(NativeRetirementOutcome('deferred', str(error), 'authorization', operation)) from error
    except BlockingIOError as error:
        reason = 'producer-lease-held' if origin in {'source', 'producer'} else origin + '-busy'
        raise NativeRetirementFault(NativeRetirementOutcome('deferred', reason, origin, operation, error.errno)) from error
    except NativeEvidenceError as error:
        report_only = isinstance(error, NativeInvalidControlError)
        state = 'retained' if report_only else native_evidence_failure_state(origin)
        raise NativeRetirementFault(NativeRetirementOutcome(state, origin + '-invalid', origin, operation, error.errno,
                                                          report_only, error.detail, error.entry)) from error
    except OSError as error:
        suffix = ('missing' if error.errno in {errno.ENOENT, errno.ENOTDIR} else
                  'invalid' if error.errno == errno.ELOOP else
                  'unavailable' if error.errno in {errno.EACCES, errno.EPERM} else 'unproven')
        state = 'retained' if (evidence and suffix != 'unproven' or origin == 'deletion' and error.errno in {errno.EACCES, errno.EPERM}) else 'deferred'
        raise NativeRetirementFault(NativeRetirementOutcome(state, origin + '-' + suffix, origin, operation, error.errno)) from error
    except (ValueError, TypeError, KeyError) as error:
        raise NativeRetirementFault(NativeRetirementOutcome('retained' if evidence else 'deferred',
                                    origin + '-invalid', origin, operation)) from error


@contextlib.contextmanager
def native_retirement_authorization(authorize):
    with native_retirement_boundary('authorization', 'authorize'):
        with (authorize or contextlib.nullcontext)():
            yield


def validate_native_archive(owner, checkout, *, snapshots=None):
    declared_archive = pathlib.Path(owner['artifactDirectory'])
    archive = declared_archive.resolve()
    if (not native_owner_matches(owner, checkout) or not owner.get('collectionComplete') or
            not declared_archive.is_absolute() or declared_archive.is_symlink() or
            not archive.is_relative_to(verification_artifact_root(checkout).resolve())):
        raise ValueError('Invalid native archive registration')
    identity = native_directory_identity(archive)
    if owner.get('archiveDirectoryIdentity', identity) != identity:
        raise ValueError('Native archive directory was replaced')
    if snapshots is not None:
        snapshots[''] = identity  # The empty name binds the archive directory itself.
    names = set()
    for item in owner['files']:
        name = item['name']
        if (item['folder'] not in ('Progress', 'Stderr') or name in names or
                not (NATIVE_RECORD_NAME.fullmatch(name) or NATIVE_STDERR_NAME.fullmatch(name))):
            raise ValueError('Invalid native archive manifest')
        names.add(name)
        descriptor, info = open_owned_regular(archive / name, identity=tuple(item['archiveIdentity']))
        try:
            if (info.st_size != item['bytes'] or descriptor_digest(descriptor) != item['sha256'] or
                    native_stat_snapshot(os.fstat(descriptor)) != native_stat_snapshot(info)):
                raise ValueError('Native archive changed')
            if snapshots is not None:
                snapshots[name] = native_stat_snapshot(info)
        finally:
            os.close(descriptor)
    return archive


def native_stat_snapshot(info):
    return [info.st_dev, info.st_ino, stat.S_IFMT(info.st_mode), info.st_uid, info.st_size, info.st_mtime_ns]


def locked_native_file_info(path, descriptor):
    """Snapshot only after exclusion, binding the open file to its current name."""
    info = os.fstat(descriptor)
    if (not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid() or
            native_stat_snapshot(pathlib.Path(path).lstat()) != native_stat_snapshot(info)):
        raise NativeEvidenceError('Owned source changed')
    return info


def native_deletion_proof(root, owner, *, parent_identity=None, expected=None, directories=None, prior=None):
    """Capture every approved entry before deletion; directories may shrink on resume."""
    if directories is not None:
        entries = directories.inventory(expected)
    else:
        entries = {str(path.relative_to(root)): native_stat_snapshot(path.lstat()) for path in root.rglob('*')}
    if expected is not None and entries.keys() != expected:
        raise NativeRetirementFault(NativeRetirementOutcome('retained', 'unexpected-source-content', 'source'))
    if any(item[3] != os.getuid() or item[2] not in (stat.S_IFREG, stat.S_IFDIR) for item in entries.values()):
        raise ValueError('Invalid deletion entry')
    if prior is not None:
        previous = native_deletion_entries(prior, parent_identity, owner['directoryIdentity'])
        if entries.keys() != previous.keys():
            raise NativeEvidenceError('Legacy quarantine content changed')
        for relative, snapshot in entries.items():
            NativeRetirementDirectories.validate_snapshot(snapshot, previous[relative], entry=relative)
    return {'schemaVersion': 1, 'rootIdentity': owner['directoryIdentity'],
            'parentIdentity': list(parent_identity) if parent_identity is not None else native_directory_identity(root.parent), 'entries': entries}


def native_identity_shape(identity):
    return isinstance(identity, (list, tuple)) and len(identity) == 2 and all(type(value) is int and value > 0 for value in identity)


def native_owner_matches(owner, checkout):
    return (owner.get('kind') == 'gitx-native-invocation' and type(owner.get('schemaVersion')) is int and
            owner['schemaVersion'] == 1 and owner.get('checkout') == str(checkout.resolve()))


def native_retirement_path_matches(original, prepared):
    return prepared.parent == original.parent and NATIVE_RETIRED_NAME.fullmatch(prepared.name) is not None


def native_retirement_checkpoint(owner):
    fields = NATIVE_OWNER_IDENTITY + NATIVE_FINAL_FIELDS + ('retirementPath', 'retirementParentIdentity', 'deletionProof')
    encoded = json.dumps({key: owner.get(key) for key in fields}, sort_keys=True, separators=(',', ':')).encode()
    return {'schemaVersion': 1, 'evidenceSHA256': digest(encoded)}


def validate_native_checkpoint(owner, field):
    checkpoint = owner.get(field)
    if (not isinstance(checkpoint, dict) or type(checkpoint.get('schemaVersion')) is not int or
            checkpoint != native_retirement_checkpoint(owner)):
        raise NativeEvidenceError('Native retirement checkpoint is missing or changed')


def validate_native_contents(owner):
    """Content certification does not claim that its container was removed."""
    original = pathlib.Path(owner['sourceDirectory'])
    prepared = pathlib.Path(owner.get('retirementPath', str(original)))
    if (not original.is_absolute() or not native_retirement_path_matches(original, prepared) or
            owner.get('retirementPhase') not in ('deleting', 'retired')):
        raise NativeEvidenceError('Invalid content retirement location')
    native_deletion_entries(owner, owner.get('retirementParentIdentity'), owner.get('directoryIdentity'))
    validate_native_checkpoint(owner, 'retirementValidation')
    validate_native_checkpoint(owner, 'retirementContents')


def native_deletion_entries(owner, parent_identity, root_identity):
    proof = owner.get('deletionProof')
    for identity in (parent_identity, root_identity):
        if not native_identity_shape(identity):
            raise NativeEvidenceError('Invalid deletion directory identity')
    if (not isinstance(proof, dict) or type(proof.get('schemaVersion')) is not int or proof['schemaVersion'] != 1 or
            proof.get('rootIdentity') != list(root_identity) or proof.get('parentIdentity') != list(parent_identity) or
            not isinstance(proof.get('entries'), dict)):
        raise NativeEvidenceError('Invalid deletion proof')
    for relative, expected in proof['entries'].items():
        if not isinstance(relative, str):
            raise NativeEvidenceError('Invalid deletion entry name')
        for component in relative.split('/'):
            native_relative_name(component)
        if (not isinstance(expected, list) or len(expected) != 6 or any(type(value) is not int for value in expected) or
                expected[2] not in (stat.S_IFREG, stat.S_IFDIR) or expected[3] != os.getuid()):
            raise NativeEvidenceError('Invalid deletion entry snapshot')
    return proof['entries']


def validate_native_deletion(owner, *, allow_missing, operation, directories):
    """Reject the complete invalid inventory before any per-entry deletion."""
    entries = native_deletion_entries(owner, directories.location.parent_identity, directories.location.root_identity)
    directories.verify()
    remaining = set()
    def inspect(directory, prefix=''):
        for name in os.listdir(directory):
            native_relative_name(name)
            relative = prefix + name
            try:
                info = os.stat(name, dir_fd=directory, follow_symlinks=False)
            except FileNotFoundError:
                if allow_missing and relative in entries:
                    continue
                raise
            try:
                directories.validate_entry(info, entries.get(relative))
            except NativeEvidenceError as error:
                raise NativeRetirementFault(NativeRetirementOutcome('retained', 'source-changed-during-retirement', 'source', operation)) from error
            remaining.add(relative)
            if stat.S_ISDIR(info.st_mode):
                try:
                    child = directories.open_child(directory, name, entries[relative])
                except FileNotFoundError:
                    if allow_missing:
                        continue
                    raise
                try:
                    inspect(child, relative + '/')
                finally:
                    os.close(child)
    inspect(directories.root)
    if not allow_missing and remaining != entries.keys():
        raise NativeEvidenceError('Quarantine content changed')


class NativeRetirementDirectories:
    """Own approved parent/root descriptors for every quarantine mutation."""

    def __init__(self, location):
        self.location, self.name = location, native_relative_name(location.root.name)
        self.parent = self.root = None
        self.contents_removed = False
        self.removed = False

    def __enter__(self):
        flags = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC
        try:
            self.parent = os.open(self.location.original.parent, flags)
            native_directory_stat_identity(os.fstat(self.parent), expected=self.location.parent_identity)
            self.root = os.open(self.name, flags, dir_fd=self.parent)
            native_directory_stat_identity(os.fstat(self.root), expected=self.location.root_identity)
            self.verify()
            return self
        except BaseException:
            self.__exit__()
            raise

    def verify(self):
        native_directory_identity(self.location.original.parent, expected=self.location.parent_identity)
        native_directory_stat_identity(os.fstat(self.parent), expected=self.location.parent_identity)
        native_directory_stat_identity(os.fstat(self.root), expected=self.location.root_identity)
        native_directory_stat_identity(os.stat(self.name, dir_fd=self.parent, follow_symlinks=False),
                                       expected=self.location.root_identity)
        if self.name != self.location.original.name:
            try:
                os.stat(self.location.original.name, dir_fd=self.parent, follow_symlinks=False)
            except FileNotFoundError:
                pass
            else:
                raise NativeEvidenceError('Native original path reappeared')

    def rename(self, destination):
        self.verify()
        exclusive_native_rename_at(self.parent, self.name, destination.name)
        self.name = destination.name
        # A competing rename can substitute the entry inside the syscall window.
        # Never traverse or blindly roll back a claim that is not our open root.
        self.verify()
        os.fsync(self.parent)

    @staticmethod
    def validate_snapshot(actual, expected, *, entry=None):
        if (not expected or actual[3] != os.getuid() or actual != expected and
                not (actual[2] == stat.S_IFDIR and actual[:4] == expected[:4])):
            raise NativeEvidenceError('Native quarantine entry changed', entry=entry)

    @classmethod
    def validate_entry(cls, info, expected, *, entry=None):
        cls.validate_snapshot(native_stat_snapshot(info), expected, entry=entry)

    def inventory(self, expected):
        self.verify()
        entries = {}
        def inspect(directory, prefix=''):
            for name in os.listdir(directory):
                native_relative_name(name)
                relative = prefix + name
                if expected is not None and relative not in expected:
                    raise NativeRetirementFault(NativeRetirementOutcome('retained', 'unexpected-source-content', 'source', entry=relative))
                info = os.stat(name, dir_fd=directory, follow_symlinks=False)
                entries[relative] = native_stat_snapshot(info)
                if stat.S_ISDIR(info.st_mode):
                    child = self.open_child(directory, name, entries[relative])
                    try:
                        inspect(child, relative + '/')
                    finally:
                        os.close(child)
        inspect(self.root)
        return entries

    @classmethod
    def open_child(cls, parent, name, expected):
        child = os.open(name, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC, dir_fd=parent)
        try:
            cls.validate_entry(os.fstat(child), expected)
            cls.validate_entry(os.stat(name, dir_fd=parent, follow_symlinks=False), expected)
            return child
        except BaseException:
            os.close(child)
            raise

    def remove(self, owner):
        """Drain approved descendants, leaving the linked root as a crash witness."""
        entries = native_deletion_entries(owner, self.location.parent_identity, self.location.root_identity)
        self.verify()
        def remove_contents(directory, prefix=''):
            try:
                names = os.listdir(directory)
            except FileNotFoundError:
                if prefix:
                    return  # Only an approved descendant may already be unlinked.
                raise
            for name in names:
                native_relative_name(name)
                relative = prefix + name
                expected = entries.get(relative)
                if expected is None:
                    raise NativeEvidenceError('Native quarantine has an unapproved entry', entry=relative)
                try:
                    info = os.stat(name, dir_fd=directory, follow_symlinks=False)
                except FileNotFoundError:
                    continue  # A certified approved descendant may disappear.
                self.validate_entry(info, expected, entry=relative)
                if stat.S_ISDIR(info.st_mode):
                    try:
                        child = self.open_child(directory, name, expected)
                    except FileNotFoundError:
                        continue
                    try:
                        remove_contents(child, relative + '/')
                        try:
                            remaining = os.stat(name, dir_fd=directory, follow_symlinks=False)
                        except FileNotFoundError:
                            continue
                        self.validate_entry(remaining, expected, entry=relative)
                        try:
                            self.remove_directory_entry(directory, name, entry=relative)
                        except FileNotFoundError:
                            pass
                    finally:
                        os.close(child)
                else:
                    try:
                        os.unlink(name, dir_fd=directory)
                    except FileNotFoundError:
                        pass
        remove_contents(self.root)
        self.verify_empty()
        self.contents_removed = True

    def verify_empty(self):
        self.verify()
        remaining = os.listdir(self.root)
        if remaining:
            raise NativeEvidenceError('Native quarantine is not empty', error_number=errno.ENOTEMPTY, entry=remaining[0])

    def remove_empty(self):
        self.verify_empty()
        self.remove_directory_entry(self.parent, self.name, entry='.')
        # A last-instruction substitution can make rmdir consume an empty
        # replacement. Do not certify a still-linked approved root elsewhere.
        native_directory_stat_identity(os.fstat(self.root))
        try:
            actual_parent = os.open('..', os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC, dir_fd=self.root)
        except FileNotFoundError:
            actual_parent = None  # Some kernels no longer resolve an unlinked root's parent.
        if actual_parent is not None:
            try:
                native_directory_stat_identity(os.fstat(actual_parent), expected=self.location.parent_identity)
                for name in os.listdir(actual_parent):
                    try:
                        info = os.stat(name, dir_fd=actual_parent, follow_symlinks=False)
                    except FileNotFoundError:
                        continue
                    if (info.st_dev, info.st_ino) == self.location.root_identity:
                        raise NativeEvidenceError('Approved quarantine remains linked after removal')
                native_directory_stat_identity(os.stat('..', dir_fd=self.root), expected=self.location.parent_identity)
            finally:
                os.close(actual_parent)
        self.removed = True

    @staticmethod
    def remove_directory_entry(parent, name, *, entry=None):
        try:
            os.rmdir(name, dir_fd=parent)
        except OSError as error:
            if error.errno in {errno.ENOTEMPTY, errno.ENOTDIR, errno.EEXIST}:
                raise NativeEvidenceError('Native quarantine entry changed', error_number=error.errno, entry=entry) from error
            raise

    def __exit__(self, *_):
        for field in ('root', 'parent'):
            descriptor = getattr(self, field)
            setattr(self, field, None)
            if descriptor is not None:
                os.close(descriptor)


def remove_native_quarantine(root, owner, *, directories):
    # Kept as the mutation fault-injection seam; the descriptor owns the path.
    if pathlib.Path(root).name != directories.name:
        raise NativeEvidenceError('Quarantine name does not match approved descriptor')
    directories.remove(owner)


def complete_native_deletion(owner, directories, persist, archive, snapshots):
    # Certify durable content removal while the approved, empty root is linked.
    # Every failure before publication leaves that root available for recovery.
    if not directories.contents_removed:
        with native_retirement_boundary('durability', 'sync-retirement-root'):
            raise NativeEvidenceError('Quarantine content removal was not confirmed')
    with native_retirement_boundary('source', 'validate-empty-root', evidence=True):
        directories.verify_empty()
    with native_retirement_boundary('durability', 'sync-retirement-root'):
        os.fsync(directories.root)
    with native_retirement_boundary('source', 'validate-empty-root', evidence=True):
        directories.verify_empty()
    with native_retirement_boundary('archive', 'recheck-archive', evidence=True):
        recheck_native_archive(archive, snapshots)
    owner['retirementContents'] = native_retirement_checkpoint(owner)
    with native_retirement_boundary('registration', 'publish-retirement-contents'):
        persist(owner)
    print(f"Native contents retired: {owner['invocationID']}", file=sys.stderr)


def recheck_native_archive(archive, snapshots):
    if archive.resolve() != archive:
        raise NativeEvidenceError('Native archive path was redirected')
    for name, expected in snapshots.items():
        current = native_stat_snapshot((archive / name).lstat()) if name else native_directory_identity(archive)
        if current != expected:
            raise ValueError('Archive changed at retirement boundary')


@dataclasses.dataclass(frozen=True)
class NativeRetirementLocation:
    original: pathlib.Path
    root: pathlib.Path
    parent_identity: tuple
    phase: str | None
    absent: bool = False
    root_identity: tuple = ()
    prepared: pathlib.Path | None = None
    contents_retired: bool = False

    @property
    def recovering(self):
        return self.root != self.original or self.phase in {'prepared', 'deleting', 'retired'}


def validate_native_absence(location, owner):
    """Only a completed, durable deletion can explain absent source names."""
    prepared = pathlib.Path(owner.get('retirementPath', str(location.original)))
    if (owner.get('retirementPhase') not in ('deleting', 'retired') or
            not native_retirement_path_matches(location.original, prepared) or
            owner.get('retirementParentIdentity') != list(location.parent_identity)):
        raise NativeEvidenceError('Absent sources have no completed deletion proof')
    native_deletion_entries(owner, location.parent_identity, location.root_identity)
    validate_native_checkpoint(owner, 'retirementValidation')
    if 'retirementCompletion' not in owner:
        raise NativeRetirementFault(NativeRetirementOutcome('retained', 'retirement-reconciliation-required', 'source',
                                                          'inspect-retirement-absence'))
    validate_native_checkpoint(owner, 'retirementCompletion')
    # Access uncertainty must not become sticky invalid source evidence.
    try:
        if location.original.resolve() != location.original or prepared.resolve() != prepared:
            raise NativeEvidenceError('Native retirement path was redirected')
        if not native_path_absent(location.original) or not native_path_absent(prepared):
            raise NativeEvidenceError('Native retirement paths reappeared')
        try:
            native_directory_identity(location.original.parent)
        except FileNotFoundError:
            pass
    except NativeEvidenceError:
        raise
    except RuntimeError as error:
        raise NativeEvidenceError('Native retirement path was redirected', error_number=errno.ELOOP) from error
    except OSError as error:
        if error.errno in (errno.ENOTDIR, errno.ELOOP):
            raise NativeEvidenceError('Native retirement parent was replaced', error_number=error.errno) from error
        raise NativeRetirementFault(NativeRetirementOutcome('deferred', 'durability-unproven', 'durability',
                                                          'inspect-retirement-absence', error.errno)) from error


def sync_native_absence(location, owner, *, validated=False):
    """Flush the directory establishing absence, never a refreshed source proof."""
    if not validated:
        validate_native_absence(location, owner)
    ancestor = location.original.parent
    missing = None
    while native_path_absent(ancestor):
        missing, ancestor = ancestor, ancestor.parent
    flags = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC
    descriptor = os.open(ancestor, flags)
    try:
        info = os.fstat(descriptor)
        identity = (info.st_dev, info.st_ino)
        current = ancestor.lstat()
        with native_retirement_boundary('source', 'validate-retirement-ancestor', evidence=True):
            if (not stat.S_ISDIR(info.st_mode) or info.st_uid not in (0, os.getuid()) or
                    native_stat_snapshot(current)[:4] != native_stat_snapshot(info)[:4]):
                raise NativeEvidenceError('Native durability ancestor changed')
        names = (missing.name,) if missing is not None else (location.original.name, pathlib.Path(owner['retirementPath']).name)
        for name in names:
            try:
                os.stat(name, dir_fd=descriptor, follow_symlinks=False)
            except FileNotFoundError:
                continue
            with native_retirement_boundary('source', 'validate-retirement-ancestor', evidence=True):
                raise NativeEvidenceError('Native retirement paths reappeared')
        os.fsync(descriptor)
        current = ancestor.lstat()
        with native_retirement_boundary('source', 'validate-retirement-ancestor', evidence=True):
            if (current.st_dev, current.st_ino) != identity or not stat.S_ISDIR(current.st_mode):
                raise NativeEvidenceError('Native durability ancestor changed')
        validate_native_absence(location, owner)
    finally:
        os.close(descriptor)


def native_retirement_location(owner, checkout, *, retry_retained=False):
    with native_retirement_boundary('source', 'inspect-root', evidence=True):
        if not native_owner_matches(owner, checkout):
            raise NativeEvidenceError('Invalid native source ownership')
        legacy_recovery = owner.get('retirementState') in {'prepared', 'deferred'} or (
            retry_retained and owner.get('retirementState') == 'retained')
        original = pathlib.Path(owner['sourceDirectory'])
        root = original
        prepared = pathlib.Path(owner.get('retirementPath', str(original)))
        if (not original.is_absolute() or 'retirementCompletion' not in owner and
                'retirementContents' not in owner and
                (original.resolve() != original or original.is_symlink())):
            raise NativeRetirementFault(NativeRetirementOutcome('retained', 'invalid-source-path', 'source'))
        if prepared != original and not native_retirement_path_matches(original, prepared):
            raise NativeRetirementFault(NativeRetirementOutcome('retained', 'invalid-retirement-path', 'source'))
        if 'retirementContents' in owner:
            validate_native_contents(owner)
            return NativeRetirementLocation(original, prepared, tuple(owner['retirementParentIdentity']),
                                            owner['retirementPhase'], False, tuple(owner['directoryIdentity']), prepared, True)
        if ('retirementCompletion' in owner or
                prepared != original and native_path_absent(original) and native_path_absent(prepared)):
            parent_identity = owner.get('retirementParentIdentity')
            if not native_identity_shape(parent_identity) or not native_identity_shape(owner.get('directoryIdentity')):
                raise NativeEvidenceError('Absent sources have no identity proof')
            location = NativeRetirementLocation(original, prepared, tuple(parent_identity), owner.get('retirementPhase'),
                                                True, tuple(owner['directoryIdentity']), prepared)
            validate_native_absence(location, owner)
            return location
        parent_identity = native_directory_identity(original.parent)
        if owner.get('retirementParentIdentity', parent_identity) != parent_identity:
            raise NativeRetirementFault(NativeRetirementOutcome('retained', 'retirement-parent-changed', 'source'))
        if prepared != original:
            if native_path_absent(original):
                root = prepared
            elif not native_path_absent(prepared):
                raise NativeRetirementFault(NativeRetirementOutcome('retained', 'conflicting-retirement-paths', 'source'))
        if (root.is_symlink() or root.resolve() != root or native_directory_identity(root) != owner['directoryIdentity']):
            raise NativeRetirementFault(NativeRetirementOutcome('retained', 'source-invalid', 'source'))

    phase = owner.get('retirementPhase')
    if root != original and phase is None and legacy_recovery:
        # Legacy records enter the strict re-admission path; surviving controls
        # alone cannot certify an already-shrinking inventory.
        phase = 'deleting'
    return NativeRetirementLocation(original, root, tuple(parent_identity), phase, False, tuple(owner['directoryIdentity']), prepared)


def validate_native_location(location, *, root=None, absent=None, owner=None, operation='revalidate-location'):
    """Recheck one approved location; never refresh its expected identities."""
    with native_retirement_boundary('source', operation, evidence=True):
        selected = pathlib.Path(root) if root is not None else location.root
        missing = location.absent if absent is None else absent
        if missing and owner is not None:
            validate_native_absence(location, owner)
            return
        native_directory_identity(location.original.parent, expected=location.parent_identity)
        if (location.original.resolve() != location.original or selected.resolve() != selected or
                selected.parent != location.original.parent):
            raise NativeEvidenceError('Native retirement parent or canonical path changed')
        if missing:
            if not native_path_absent(location.original) or not native_path_absent(selected):
                raise NativeEvidenceError('Native retirement paths reappeared')
        else:
            native_directory_identity(selected, expected=location.root_identity)
            if selected != location.original and not native_path_absent(location.original):
                raise NativeEvidenceError('Native retirement root changed')
            if (selected == location.original and location.prepared is not None and
                    location.prepared != selected and not native_path_absent(location.prepared)):
                raise NativeEvidenceError('Native retirement paths conflict')


def retire_native_sources(owner, *, checkout=None, persist=None, authorize=None, source_owned=False, evidence=None, location=None):
    """Return a classified outcome; only mutation boundaries acquire cleanup proof."""
    descriptors = []
    directory_stack = contextlib.ExitStack()
    evidence = evidence if evidence is not None else {}
    try:
        checkout = pathlib.Path(checkout or ROOT)
        location = location if location is not None else native_retirement_location(owner, checkout)
        original, root, parent_identity = location.original, location.root, list(location.parent_identity)
        if location.absent or location.contents_retired:
            archive_snapshots = {}
            with native_retirement_boundary('archive', 'validate-archive', evidence=True):
                archive = validate_native_archive(owner, checkout, snapshots=archive_snapshots)
            evidence.update(archive=archive, archiveSnapshots=archive_snapshots)
            with native_retirement_authorization(authorize):
                if location.contents_retired:
                    with native_retirement_boundary('source', 'validate-retirement-contents', evidence=True):
                        validate_native_contents(owner)
                else:
                    validate_native_location(location, owner=owner, operation='complete-absent-recovery')
                with native_retirement_boundary('archive', 'recheck-archive', evidence=True):
                    recheck_native_archive(archive, archive_snapshots)
            return NativeRetirementOutcome('retired', 'registered-contents-already-retired' if location.contents_retired else
                                           'registered-sources-already-absent')
        with native_retirement_boundary('source', 'open-retirement-directories', evidence=True):
            directories = directory_stack.enter_context(NativeRetirementDirectories(location))
        if location.phase is not None:
            owner['retirementPhase'] = location.phase

        legacy_admission = root != original and owner.get('retirementPhase') == 'deleting' and 'retirementValidation' not in owner
        # Only a certified full inventory can permit a shrinking tree on resume.
        if root != original and owner.get('retirementPhase') == 'deleting':
            with native_retirement_boundary('source', 'upgrade-legacy-deletion-proof', evidence=True):
                if 'retirementValidation' in owner:
                    validate_native_checkpoint(owner, 'retirementValidation')
                else:
                    # Legacy partial trees cannot establish when entries vanished.
                    # Re-admit only intact controls, directories and declared files.
                    native_directory_identity(root / 'Progress')
            if 'retirementValidation' in owner:
                archive_snapshots = {}
                with native_retirement_boundary('archive', 'validate-archive', evidence=True):
                    archive = validate_native_archive(owner, checkout, snapshots=archive_snapshots)
                evidence.update(archive=archive, archiveSnapshots=archive_snapshots)
                if persist is None:
                    return NativeRetirementOutcome('deferred', 'retirement-registration-required', 'registration')
                with native_retirement_authorization(authorize):
                    validate_native_location(location, operation='resume-deletion')
                    with native_retirement_boundary('archive', 'recheck-archive', evidence=True):
                        recheck_native_archive(archive, archive_snapshots)
                    with native_retirement_boundary('source', 'resume-deletion', evidence=True):
                        validate_native_deletion(owner, allow_missing=True, operation='resume-deletion', directories=directories)
                    with native_retirement_boundary('deletion', 'remove-quarantine', evidence=True):
                        remove_native_quarantine(root, owner, directories=directories)
                    complete_native_deletion(owner, directories, persist, archive, archive_snapshots)
                return NativeRetirementOutcome('retired')

        if not source_owned:
            with native_retirement_boundary('source', 'upgrade-legacy-deletion-proof' if legacy_admission else 'acquire-lease', evidence=True):
                lease, _ = open_owned_regular(root / 'invocation.lease')
                descriptors.append(lease)
                fcntl.flock(lease, fcntl.LOCK_EX | fcntl.LOCK_NB)
        archive_snapshots = {}
        with native_retirement_boundary('archive', 'validate-archive', evidence=True):
            if not owner.get('collectionComplete'):
                return NativeRetirementOutcome('retained', 'archive-incomplete', 'archive')
            if 'archive' in evidence:
                archive, archive_snapshots = evidence['archive'], evidence['archiveSnapshots']
                recheck_native_archive(archive, archive_snapshots)
            else:
                archive = validate_native_archive(owner, checkout, snapshots=archive_snapshots)
        evidence.update(archive=archive, archiveSnapshots=archive_snapshots)
        with native_retirement_boundary('source', 'upgrade-legacy-deletion-proof' if legacy_admission else 'validate-inventory', evidence=True):
            manifest, _ = open_owned_regular(root / 'native-owner.json', maximum=1024 * 1024)
            descriptors.append(manifest)
            current = json.loads(os.read(manifest, 1024 * 1024))
            if not isinstance(current, dict):
                raise ValueError('Invalid native owner')
            if any(current.get(key) != owner.get(key) for key in ('invocationID', 'checkout', 'directoryIdentity', 'files', 'collectionComplete')):
                return NativeRetirementOutcome('retained', 'owner-changed', 'source')
            expected = {'native-owner.json', 'invocation.lease'}
            source_directories = {}
            for folder in ('Progress', 'Stderr'):
                path = root / folder
                if path.exists() or path.is_symlink():
                    source_directories[folder] = native_directory_identity(path)
            for item in owner['files']:
                relative = item['folder'] + '/' + item['name']
                expected.add(relative)
                source, info = native_source_file(root, relative, evidence, descriptors)
                if not source_owned:
                    fcntl.flock(source, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    info = locked_native_file_info(root / relative, source)
                if [info.st_dev, info.st_ino] != item['identity']:
                    raise NativeEvidenceError('Native source identity changed')
                validated = evidence.get('sourceSnapshots', {}).get(relative) == native_stat_snapshot(info)
                if (info.st_size != item['bytes'] or not validated and descriptor_digest(source) != item['sha256'] or
                        native_stat_snapshot(os.fstat(source)) != native_stat_snapshot(info)):
                    return NativeRetirementOutcome('retained', 'source-or-archive-changed', 'source')
            proof = native_deletion_proof(root, owner, parent_identity=location.parent_identity,
                                          expected=expected | source_directories.keys(), directories=directories,
                                          prior=owner if legacy_admission and 'deletionProof' in owner else None)
            validate_native_location(location, operation='prepare-deletion-proof')
        if persist is None:
            return NativeRetirementOutcome('deferred', 'retirement-registration-required', 'registration')
        quarantine = root if root != original else root.with_name('.gitx-native-retired-' + uuid.uuid4().hex)
        if root == original:
            with native_retirement_authorization(authorize):
                validate_native_location(location, operation='publish-prepared')
                # No preparation fields escape a refused authorization.
                owner.update(retirementPath=str(quarantine), retirementState='prepared', retirementPhase='prepared',
                             retirementParentIdentity=parent_identity)
                with native_retirement_boundary('registration', 'publish-prepared'):
                    persist(owner)
                with native_retirement_boundary('source', 'rename-quarantine', evidence=True):
                    validate_native_location(location, operation='rename-quarantine')
                    directories.rename(quarantine)
        owner['deletionProof'] = proof
        owner['retirementParentIdentity'] = parent_identity
        with native_retirement_authorization(authorize):
            validate_native_location(location, root=quarantine, operation='delete-quarantine')
            with native_retirement_boundary('archive', 'recheck-archive', evidence=True):
                recheck_native_archive(archive, archive_snapshots)
            with native_retirement_boundary('source', 'validate-quarantine', evidence=True):
                validate_native_deletion(owner, allow_missing=False, operation='validate-quarantine', directories=directories)
            owner['retirementValidation'] = native_retirement_checkpoint(owner)
            owner['retirementPhase'] = 'deleting'
            with native_retirement_boundary('registration', 'publish-deleting'):
                persist(owner)
            validate_native_location(location, root=quarantine, operation='remove-quarantine')
            with native_retirement_boundary('source', 'validate-quarantine', evidence=True):
                validate_native_deletion(owner, allow_missing=True, operation='validate-quarantine', directories=directories)
            with native_retirement_boundary('deletion', 'remove-quarantine', evidence=True):
                remove_native_quarantine(quarantine, owner, directories=directories)
            complete_native_deletion(owner, directories, persist, archive, archive_snapshots)
        return NativeRetirementOutcome('retired')
    except NativeRetirementFault as error:
        return error.outcome
    finally:
        directory_stack.close()
        for descriptor in descriptors:
            os.close(descriptor)


class NativeRetirementDeferred(RuntimeError):
    pass


def native_completion_path(registration):
    return pathlib.Path(registration).parent / 'Completions' / pathlib.Path(registration).name


def publish_native_completion(registration, owner):
    """A lock-independent, immutable handoff survives a busy registration publisher."""
    path = native_completion_path(registration)
    path.parent.mkdir(mode=0o700, exist_ok=True)
    native_directory_identity(path.parent)
    temporary = path.with_name('.pending-' + uuid.uuid4().hex)
    try:
        atomic_json(temporary, {'schemaVersion': 1, 'kind': 'gitx-native-completion', 'owner': owner})
        exclusive_native_rename(temporary, path, sync_parent=True)
    finally:
        with contextlib.suppress(FileNotFoundError):
            temporary.unlink()


NATIVE_OWNER_IDENTITY = ('kind', 'schemaVersion', 'invocationID', 'checkout', 'sourceDirectory', 'directoryIdentity', 'artifactDirectory')
NATIVE_FINAL_FIELDS = ('status', 'files', 'collectionComplete', 'finishedAt', 'archiveDirectoryIdentity')


def read_native_object(path):
    descriptor, _ = open_owned_regular(path, maximum=1024 * 1024)
    with os.fdopen(descriptor, 'rb') as stream:
        value = json.load(stream)
    if not isinstance(value, dict):
        raise ValueError('Invalid native object')
    return value


class NativeSourceOwnership:
    def __init__(self, root):
        self.root = root
        self.files = {}

    def inspect(self, root, relative):
        if root != self.root or relative not in self.files:
            raise NativeEvidenceError('Source was not owned at admission')
        descriptor, snapshot = self.files[relative]
        info = os.fstat(descriptor)
        if (native_stat_snapshot(info) != snapshot or
                native_stat_snapshot((root / relative).lstat()) != snapshot):
            raise NativeEvidenceError('Owned source changed')
        return descriptor, info


def native_source_file(root, relative, evidence, descriptors):
    if ownership := evidence.get('sourceOwnership'):
        return ownership.inspect(root, relative)
    descriptor, info = open_owned_regular(root / relative)
    descriptors.append(descriptor)
    return descriptor, info


@contextlib.contextmanager
def native_source_ownership(owner):
    """Keep root and inherited file writers excluded through metadata recovery."""
    descriptors = []
    try:
        with native_retirement_boundary('source', 'inspect-writer-root', evidence=True):
            root = pathlib.Path(owner['sourceDirectory'])
            if root.is_symlink() or root.resolve() != root or native_directory_identity(root) != owner['directoryIdentity']:
                raise ValueError('Native source ownership changed')
            ownership = NativeSourceOwnership(root)
        with native_retirement_boundary('producer', 'acquire-invocation-lease'):
            lease, _ = open_owned_regular(root / 'invocation.lease')
            descriptors.append(lease)
            fcntl.flock(lease, fcntl.LOCK_EX | fcntl.LOCK_NB)
        for folder in ('Stderr', 'Progress'):
            path = root / folder
            with native_retirement_boundary('producer', 'inspect-writer-directory'):
                if native_path_absent(path):
                    continue
                native_directory_identity(path)
                entries = list(path.iterdir())
            for entry in entries:
                with native_retirement_boundary('source', 'inspect-writer-file', evidence=True):
                    try:
                        descriptor, info = open_owned_regular(entry)
                    except NativeEvidenceError:
                        raise
                    except OSError as error:
                        if error.errno in {errno.EACCES, errno.EPERM}:
                            raise NativeRetirementFault(NativeRetirementOutcome('deferred', 'producer-lease-unproven',
                                                        'producer', 'inspect-writer-file', error.errno)) from error
                        raise
                    descriptors.append(descriptor)
                with native_retirement_boundary('producer', 'acquire-file-lease'):
                    fcntl.flock(descriptor, fcntl.LOCK_EX | fcntl.LOCK_NB)
                with native_retirement_boundary('source', 'snapshot-owned-writer', evidence=True):
                    locked = locked_native_file_info(entry, descriptor)
                    relative = str(entry.relative_to(root))
                    ownership.files[relative] = descriptor, native_stat_snapshot(locked)
        yield ownership
    finally:
        for descriptor in descriptors:
            os.close(descriptor)


def validate_native_completion_files(final, checkout, evidence):
    snapshots = {}
    with native_retirement_boundary('archive', 'validate-completion-archive', evidence=True):
        evidence['archive'] = validate_native_archive(final, checkout, snapshots=snapshots)
        evidence['archiveSnapshots'] = snapshots
    snapshots, descriptors = {}, []
    try:
        with native_retirement_boundary('source', 'validate-completion-source', evidence=True):
            root = pathlib.Path(final['sourceDirectory'])
            for item in final['files']:
                relative = item['folder'] + '/' + item['name']
                descriptor, info = native_source_file(root, relative, evidence, descriptors)
                if ([info.st_dev, info.st_ino] != item['identity'] or info.st_size != item['bytes'] or
                        descriptor_digest(descriptor) != item['sha256'] or
                        native_stat_snapshot(info) != native_stat_snapshot(os.fstat(descriptor))):
                    raise ValueError('Native completion source changed')
                snapshots[relative] = native_stat_snapshot(info)
            evidence['sourceSnapshots'] = snapshots
    finally:
        for descriptor in descriptors:
            os.close(descriptor)


def promote_native_completion(registration, *, checkout, authorize, evidence):
    """Reconcile either checkpoint order, after proving all writers quiescent."""
    prior = registration.current
    root = pathlib.Path(prior['sourceDirectory'])
    source_fault = None
    try:
        with native_retirement_boundary('completion', 'read-source-checkpoint', evidence=True):
            try:
                source_owner = read_native_object(root / 'native-owner.json')
            except FileNotFoundError:
                source_owner = None
            if source_owner and any(source_owner.get(key) != prior.get(key) for key in NATIVE_OWNER_IDENTITY):
                raise ValueError('Native source checkpoint identity changed')
    except NativeRetirementFault as error:
        source_owner, source_fault = None, error
    if source_owner and source_owner.get('status') != 'running' and prior.get('status') != 'running':
        if any(source_owner.get(key) != prior.get(key) for key in NATIVE_FINAL_FIELDS):
            raise NativeRetirementFault(NativeRetirementOutcome('retained', 'completion-conflict', 'completion', 'compare-completed-checkpoints'))
        # Matching completed counterparts do not depend on an unused handoff.
        return
    with native_retirement_boundary('completion', 'validate-completion', evidence=True):
        path = native_completion_path(registration.path)
        try:
            native_directory_identity(path.parent)
            completion = read_native_object(path)
        except FileNotFoundError:
            completion = None
        if completion is None:
            if producer_state(prior.get('producer')) != 'abandoned':
                raise NativeRetirementFault(NativeRetirementOutcome('deferred', 'live native producer', 'producer', 'await-completion'))
            return
        final = completion.get('owner')
        if (completion.get('schemaVersion') != 1 or completion.get('kind') != 'gitx-native-completion' or
                not isinstance(final, dict) or any(prior.get(key) != final.get(key) for key in NATIVE_OWNER_IDENTITY) or
                final.get('status') not in {'passed', 'failed'}):
            raise ValueError('Invalid native finalization identity')
        for counterpart in (prior, source_owner):
            if counterpart and counterpart.get('status') != 'running' and any(counterpart.get(key) != final.get(key) for key in NATIVE_FINAL_FIELDS):
                raise ValueError('Conflicting completed evidence')
        if native_directory_identity(root) != final['directoryIdentity']:
            raise ValueError('Native finalization source changed')
        if 'archiveDirectoryIdentity' in final and native_directory_identity(final['artifactDirectory']) != final['archiveDirectoryIdentity']:
            raise ValueError('Native finalization archive changed')
    evidence['logicalCompletion'] = True
    if source_fault:
        raise source_fault
    if final.get('collectionComplete'):
        validate_native_completion_files(final, checkout, evidence)
    promoted = dict(prior)
    promoted.update({key: final[key] for key in NATIVE_FINAL_FIELDS if key in final})
    if promoted != prior:
        with native_retirement_authorization(authorize):
            validate_native_location(evidence['location'], operation='promote-completion')
            with native_retirement_boundary('registration', 'promote-completion'):
                registration.publish(promoted)
    # A publication failure after the authoritative ledger update is recoverable:
    # keep the immutable handoff until both checkpoints agree or retirement ends.
    if source_owner is None or source_owner == {} or source_owner.get('status') == 'running':
        with native_retirement_authorization(authorize):
            validate_native_location(evidence['location'], operation='repair-source-checkpoint')
            with native_retirement_boundary('completion', 'repair-source-checkpoint'):
                if native_directory_identity(root) != final['directoryIdentity']:
                    raise ValueError('Native source replaced before repair')
                try:
                    current = read_native_object(root / 'native-owner.json')
                except FileNotFoundError:
                    current = None
                if current != source_owner:
                    raise NativeRegistrationChanged()
                atomic_json(root / 'native-owner.json', final)
                sync_native_directory(root)


def publish_native_retirement_outcome(registration, outcome, authorize, *, location=None, evidence=None):
    owner = dict(registration.current)
    # Authorization and uncertain publications are diagnostic only. Never turn
    # them into sticky evidence or overwrite a record advanced by another writer.
    if not native_outcome_is_publishable(outcome):
        return dict(owner, retirementOutcome=outcome.metadata())
    with native_retirement_authorization(authorize):
        if outcome.state == 'retired' and location is not None:
            if 'retirementContents' in owner:
                with native_retirement_boundary('source', 'publish-retired', evidence=True):
                    validate_native_contents(owner)
            else:
                validate_native_location(location, root=owner.get('retirementPath', location.root), absent=True,
                                         owner=owner, operation='publish-retired')
                with native_retirement_boundary('durability', 'sync-retirement-absence'):
                    sync_native_absence(location, owner, validated=True)
        if outcome.state == 'retired' and evidence is not None:
            with native_retirement_boundary('archive', 'recheck-archive', evidence=True):
                recheck_native_archive(evidence['archive'], evidence['archiveSnapshots'])
        owner.update(retirementState=outcome.state, retirementReason=outcome.reason, retirementOutcome=outcome.metadata())
        if outcome.state == 'retired':
            owner['retirementPhase'] = 'retired'
        with native_retirement_boundary('registration', 'publish-retirement-outcome'):
            registration.publish(owner)
    return owner


def cleanup_native_completion(path, owner, *, authorize=None):
    """Remove only a proven duplicate; its outcome never changes source status."""
    completion = native_completion_path(path)
    directory = descriptor = None
    try:
        with native_retirement_boundary('handoff', 'validate-redundant-handoff', evidence=True):
            if owner.get('retirementState') != 'retired' or not owner.get('collectionComplete'):
                return NativeRetirementOutcome('retained', 'handoff-unresolved', 'handoff')
            try:
                identity = native_directory_identity(completion.parent)
                directory = os.open(completion.parent, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC)
                info = os.fstat(directory)
                if [info.st_dev, info.st_ino] != identity or info.st_uid != os.getuid():
                    raise ValueError('Completion directory changed')
                descriptor, info = open_owned_regular(completion.name, directory=directory, maximum=1024 * 1024)
            except FileNotFoundError:
                return NativeRetirementOutcome('absent', origin='handoff')
            snapshot = native_stat_snapshot(info)
            completion_owner = json.loads(os.read(descriptor, 1024 * 1024))
            if (not isinstance(completion_owner, dict) or completion_owner.get('schemaVersion') != 1 or
                    completion_owner.get('kind') != 'gitx-native-completion' or not isinstance(completion_owner.get('owner'), dict) or
                    any(completion_owner['owner'].get(key) != owner.get(key) for key in NATIVE_OWNER_IDENTITY + NATIVE_FINAL_FIELDS)):
                raise ValueError('Completion does not match retired registration')
        with native_retirement_authorization(authorize), native_retirement_boundary('handoff', 'remove-redundant-handoff', evidence=True):
            # Only a short metadata transaction; no hashing or recursive work.
            with NativeRegistration(path) as transaction:
                if transaction.current != owner:
                    raise NativeRegistrationChanged()
                if 'retirementContents' in owner:
                    validate_native_contents(owner)
                elif (not native_path_absent(owner['sourceDirectory']) or
                      not native_path_absent(owner.get('retirementPath', owner['sourceDirectory']))):
                    return NativeRetirementOutcome('retained', 'handoff-sources-present', 'handoff', 'remove-redundant-handoff')
                if (native_directory_identity(completion.parent) != identity or
                        native_stat_snapshot(os.stat(completion.name, dir_fd=directory, follow_symlinks=False)) != snapshot):
                    raise NativeRegistrationChanged()
                os.unlink(completion.name, dir_fd=directory)
                os.fsync(directory)
        return NativeRetirementOutcome('removed', origin='handoff', operation='remove-redundant-handoff')
    except NativeRetirementFault as error:
        return error.outcome
    finally:
        if descriptor is not None:
            os.close(descriptor)
        if directory is not None:
            os.close(directory)


def native_container_path(registration):
    path = pathlib.Path(registration)
    return path.parent / 'Containers' / path.name


class NativeContainerJournal:
    """Small mutable outcome, serialized by the invocation's retirement lease."""

    def __init__(self, registration, owner):
        self.path = native_container_path(registration)
        self.binding = self.binding_for(owner)
        self.directory = None

    @staticmethod
    def binding_for(owner):
        return {'schemaVersion': 1, 'kind': 'gitx-native-container-cleanup',
                'invocationID': owner['invocationID'], 'evidenceSHA256': owner['retirementContents']['evidenceSHA256']}

    def read_bytes(self):
        try:
            descriptor, _ = open_owned_regular(self.path.name, directory=self.directory, maximum=1024 * 1024)
        except FileNotFoundError:
            return None
        except OSError as error:
            if error.errno == errno.ELOOP:
                raise NativeEvidenceError('Native container journal was redirected', error_number=error.errno) from error
            raise
        with os.fdopen(descriptor, 'rb') as stream:
            return stream.read(1024 * 1024 + 1)

    @staticmethod
    def outcome(value, binding):
        if (not isinstance(value, dict) or any(value.get(key) != item for key, item in binding.items()) or
                type(value.get('schemaVersion')) is not int or not isinstance(value.get('outcome'), dict)):
            raise NativeEvidenceError('Invalid native container journal')
        item = value['outcome']
        if (item.get('state') not in {'removed', 'retained', 'deferred'} or item.get('origin') != 'container' or
                not isinstance(item.get('operation'), str) or
                item.get('reason') is not None and not isinstance(item['reason'], str) or
                item.get('errno') is not None and type(item['errno']) is not int or
                item.get('entry') is not None and not isinstance(item['entry'], str)):
            raise NativeEvidenceError('Invalid native container outcome')
        return NativeRetirementOutcome(item['state'], item.get('reason'), 'container', item['operation'],
                                       item.get('errno'), entry=item.get('entry'))

    def __enter__(self):
        try:
            try:
                self.identity = native_directory_identity(self.path.parent)
            except FileNotFoundError:
                self.path.parent.mkdir(mode=0o700, exist_ok=True)
                self.identity = native_directory_identity(self.path.parent)
            self.directory = os.open(self.path.parent, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC)
            native_directory_stat_identity(os.fstat(self.directory), expected=self.identity)
            self.serialized = self.read_bytes()
            try:
                self.current = self.outcome(json.loads(self.serialized), self.binding) if self.serialized is not None else None
            except (ValueError, UnicodeError) as error:
                raise NativeEvidenceError('Malformed native container journal') from error
            return self
        except BaseException:
            self.__exit__()
            raise

    def publish(self, outcome):
        if self.read_bytes() != self.serialized or native_directory_identity(self.path.parent) != self.identity:
            raise NativeRegistrationChanged()
        value = self.binding | {'outcome': outcome.metadata()}
        atomic_json(self.path, value)
        os.fsync(self.directory)
        sync_native_directory(self.path.parent.parent)  # Persist the Containers directory entry too.
        if native_directory_identity(self.path.parent) != self.identity:
            raise NativeRegistrationChanged()
        self.serialized = (json.dumps(value, indent=2, sort_keys=True) + '\n').encode()
        self.current = outcome
        print(f"Native container cleanup: {self.binding['invocationID']} {outcome.state}", file=sys.stderr)

    def __exit__(self, *_):
        if self.directory is not None:
            os.close(self.directory)
            self.directory = None


def cleanup_native_container(path, owner, *, authorize=None, retry_retained=False):
    """Never infer physical removal from a content certificate or absent names."""
    try:
        with native_retirement_boundary('container', 'validate-container-certificate'):
            if owner.get('retirementState') != 'retired' or not owner.get('collectionComplete'):
                raise NativeEvidenceError('Native contents are not retired')
            validate_native_contents(owner)
        with native_retirement_authorization(authorize), native_retirement_boundary('container', 'inspect-container-journal'):
            with NativeContainerJournal(path, owner) as journal:
                if journal.current and (journal.current.state == 'removed' or journal.current.state == 'retained' and not retry_retained):
                    return journal.current
                try:
                    with native_retirement_boundary('container', 'remove-empty-container'):
                        original, root = pathlib.Path(owner['sourceDirectory']), pathlib.Path(owner['retirementPath'])
                        try:
                            original_absent, root_absent = native_path_absent(original), native_path_absent(root)
                        except OSError as error:
                            if error.errno in (errno.ENOTDIR, errno.ELOOP):
                                raise NativeEvidenceError('Native container parent was replaced', error_number=error.errno) from error
                            raise
                        if not original_absent:
                            raise NativeEvidenceError('Native original path reappeared', entry='.')
                        if root_absent:
                            outcome = NativeRetirementOutcome('retained', 'empty-container-location-unproven', 'container', 'remove-empty-container')
                        else:
                            try:
                                if root.resolve() != root or original.parent.resolve() != original.parent:
                                    raise NativeEvidenceError('Native container path was redirected')
                            except RuntimeError as error:
                                raise NativeEvidenceError('Native container path was redirected', error_number=errno.ELOOP) from error
                            native_directory_identity(root, expected=owner['directoryIdentity'])
                            location = NativeRetirementLocation(original, root, tuple(owner['retirementParentIdentity']),
                                                                'retired', False, tuple(owner['directoryIdentity']), root)
                            with NativeRetirementDirectories(location) as directories:
                                directories.remove_empty()
                                with native_retirement_boundary('container', 'sync-container-parent'):
                                    os.fsync(directories.parent)
                                with native_retirement_boundary('container', 'recheck-container-parent'):
                                    try:
                                        native_directory_identity(original.parent, expected=owner['retirementParentIdentity'])
                                    except FileNotFoundError:
                                        pass  # The pinned parent was flushed even if its name vanished.
                            outcome = NativeRetirementOutcome('removed', origin='container', operation='remove-empty-container')
                except NativeRetirementFault as error:
                    outcome = error.outcome
                with native_retirement_boundary('registration', 'publish-container-outcome'):
                    journal.publish(outcome)
                return outcome
    except NativeRetirementFault as error:
        return error.outcome


def native_retirement_result(path, owner, *, authorize=None, retry_retained=False):
    state, reason = owner['retirementState'], owner.get('retirementReason')
    if state == 'retired':
        owner = dict(owner, handoffCleanup=cleanup_native_completion(path, owner, authorize=authorize).metadata())
        if 'retirementContents' in owner:
            owner['containerCleanup'] = cleanup_native_container(path, owner, authorize=authorize, retry_retained=retry_retained).metadata()
    return state, reason, owner


def retire_registered_native_sources(path, *, checkout=None, authorize=None, admit=None, retry_retained=False):
    """Keep the public three-value wrapper; internal outcomes use named fields."""
    owner = None
    try:
        checkout = pathlib.Path(checkout or ROOT)
        with native_retirement_boundary('registration', 'inspect-registration'):
            owner = read_native_object(path)
        retirement_path = pathlib.Path(path).with_name(pathlib.Path(path).name + '.retirement.lock')
        with NativeControlLease(retirement_path, boundary=lambda: native_retirement_boundary('registration', 'acquire-retirement-lease')):
            with native_retirement_boundary('registration', 'open-registration-transaction'):
                registration = NativeRegistrationSnapshot(path, retry_retained=retry_retained)
            owner = dict(registration.current)
            with native_retirement_boundary('registration', 'inspect-registration'):
                if owner.get('invocationID') != pathlib.Path(path).stem or owner.get('checkout') != str(checkout.resolve()):
                    raise ValueError('Native registration ownership changed')
            if owner.get('retirementState') == 'retained' and not retry_retained:
                return owner['retirementState'], owner.get('retirementReason'), owner
            if admit:
                with native_retirement_boundary('authorization', 'admit-native-retirement'):
                    if reason := admit():
                        raise NativeRetirementDeferred(reason)
            if owner.get('retirementState') == 'retired':
                return native_retirement_result(path, owner, authorize=authorize, retry_retained=retry_retained)
            # A prepared/deleting quarantine already has published completed
            # evidence; its durable proof deliberately permits missing controls.
            try:
                location = native_retirement_location(owner, checkout, retry_retained=retry_retained)
                recovering = location.recovering
                with (contextlib.nullcontext() if recovering else native_source_ownership(owner)) as ownership:
                    if not recovering:
                        validate_native_location(location, operation='owned-location')
                    evidence = {'sourceOwnership': ownership} if ownership else {}
                    evidence['location'] = location
                    try:
                        if not recovering:
                            promote_native_completion(registration, checkout=checkout, authorize=authorize, evidence=evidence)
                            validate_native_location(location, operation='post-promotion-location')
                        owner = dict(registration.current)
                        outcome = retire_native_sources(owner, checkout=checkout, persist=registration.publish,
                                                        authorize=authorize, source_owned=not recovering, evidence=evidence, location=location)
                    except NativeRetirementFault as error:
                        outcome = error.outcome
                        # Quiescent descriptors alone do not prove logical completion
                        # of a live supervisor lacking a usable final handoff.
                        if (registration.current.get('status') == 'running' and
                                producer_state(registration.current.get('producer')) != 'abandoned' and
                                outcome.origin not in {'authorization', 'registration'} and not evidence.get('logicalCompletion')):
                            outcome = NativeRetirementOutcome('deferred', 'completion-unconfirmed', 'producer', outcome.operation, outcome.error_number)
                    owner = publish_native_retirement_outcome(registration, outcome, authorize, location=location, evidence=evidence)
                    if outcome.state == 'retired':
                        return native_retirement_result(path, owner, authorize=authorize, retry_retained=retry_retained)
                    return outcome.state, outcome.reason, owner
            except NativeRetirementFault as error:
                # Completed registrations can record protected missing/invalid
                # evidence. A running or uncertain writer remains untouched.
                if error.outcome.state == 'retained' and registration.current.get('status') != 'running':
                    owner = publish_native_retirement_outcome(registration, error.outcome, authorize)
                    return error.outcome.state, error.outcome.reason, owner
                if (error.outcome.state == 'retained' and registration.current.get('status') == 'running' and
                        producer_state(registration.current.get('producer')) != 'abandoned'):
                    raise NativeRetirementFault(NativeRetirementOutcome('deferred', 'producer-lease-unproven',
                                                'producer', error.outcome.operation, error.outcome.error_number)) from error
                raise
    except NativeRetirementFault as error:
        return error.outcome.state, error.outcome.reason, dict(owner or {}, retirementOutcome=error.outcome.metadata())
    except (OSError, ValueError, TypeError, KeyError) as error:
        # Unexpected infrastructure failures have no proven publication boundary.
        # Keep registration bytes untouched; never label them as a held writer.
        outcome = NativeRetirementOutcome('deferred', 'retirement-unproven', 'retirement',
                                          'retire-registered-sources', getattr(error, 'errno', None))
        return outcome.state, outcome.reason, dict(owner or {}, retirementOutcome=outcome.metadata())


def read_native_registration(path, root):
    owner = read_native_object(path)
    if (owner.get('kind') != 'gitx-native-invocation' or owner.get('schemaVersion') != 1 or
            owner.get('checkout') != str(pathlib.Path(root).resolve()) or pathlib.Path(path).stem != owner.get('invocationID')):
        return None
    return owner


@contextlib.contextmanager
def native_discovery_boundary(path, operation):
    try:
        yield
    except OSError as error:
        error.native_discovery_path = str(path)
        error.native_discovery_operation = operation
        raise


def native_discovery_directory(path):
    with native_discovery_boundary(path, 'inspect-native-directory'):
        return native_directory_identity(path)


def native_discovery_entries(path):
    with native_discovery_boundary(path, 'enumerate-native-directory'):
        return list(path.iterdir())


def registered_native_sources(root=ROOT):
    """Discover only explicit registrations; never adopt historical fixture directories."""
    directory = verification_artifact_root(root) / 'NativeSources'
    try:
        native_discovery_directory(directory)
    except FileNotFoundError:
        return []
    result = []
    for path in native_discovery_entries(directory):
        if path.suffix != '.json':
            continue
        try:
            if (owner := read_native_registration(path, root)) and owner.get('retirementState') != 'retired':
                result.append((path, owner))
        except (OSError, ValueError):
            continue
    return result


def registered_native_completions(root=ROOT):
    """Only explicit retired audit records can identify older duplicate handoffs."""
    directory = verification_artifact_root(root) / 'NativeSources'
    try:
        native_discovery_directory(directory)
        native_discovery_directory(directory / 'Completions')
    except FileNotFoundError:
        return []
    result = []
    for completion in native_discovery_entries(directory / 'Completions'):
        if completion.suffix != '.json':
            continue
        path = directory / completion.name
        try:
            if (owner := read_native_registration(path, root)) and owner.get('retirementState') == 'retired':
                result.append((path, owner))
        except (OSError, ValueError):
            continue
    return result


def registered_native_containers(root=ROOT):
    """Content-certified audits remain discoverable after their handoff is gone."""
    directory = verification_artifact_root(root) / 'NativeSources'
    try:
        native_discovery_directory(directory)
    except FileNotFoundError:
        return []
    result = []
    for path in native_discovery_entries(directory):
        if path.suffix != '.json':
            continue
        try:
            owner = read_native_registration(path, root)
        except (OSError, ValueError):
            continue
        if not owner or owner.get('retirementState') != 'retired' or 'retirementContents' not in owner:
            continue
        try:
            validate_native_contents(owner)
            native_directory_identity(native_container_path(path).parent)
            value = read_native_object(native_container_path(path))
            if NativeContainerJournal.outcome(value, NativeContainerJournal.binding_for(owner)).state == 'removed':
                continue
        except (OSError, ValueError, TypeError, KeyError):
            pass  # Missing or invalid journals must reach the protected cleanup path.
        result.append((path, owner))
    return result


class NativeTestDiagnostics:
    """Own cache sources, incremental archives and one canonical console sink."""

    def __init__(self, root, artifact_directory, session, bundles, capture_stderr, fallback=None):
        self.invocation, self.session = uuid.uuid4().hex, session
        self.requested = capture_stderr
        self.warnings = set()
        self.archive = pathlib.Path(artifact_directory) / self.invocation
        self.registration = verification_artifact_root(ROOT) / 'NativeSources' / (self.invocation + '.json')
        self.output = lambda data: None
        self.sources, self.cursor = {}, 0
        self.archive_identity = None
        self.emitted_bytes = 0
        self.root = self.lease = self.progress = None
        self.closed, self.archive_ready = False, False
        self.next_discovery = 0
        self.owner = {'schemaVersion': 1, 'kind': 'gitx-native-invocation', 'checkout': str(ROOT.resolve()),
                      'invocationID': self.invocation, 'verificationSession': session, 'status': 'running',
                      'producer': producer_identity(), 'startedAt': dt.datetime.now(dt.timezone.utc).isoformat(),
                      'artifactDirectory': str(self.archive), 'collectionComplete': False, 'retirementState': 'pending'}
        operation = 'create-directory'
        for use_fallback in (False, True):
            try:
                selected = native_fallback_root(ROOT) if use_fallback else pathlib.Path(root)
                if use_fallback and fallback is not None and selected != pathlib.Path(fallback):
                    raise OSError(errno.EINVAL, 'Native diagnostic fallback changed after signing')
                if not selected.is_absolute() or selected.is_symlink():
                    raise OSError(errno.EINVAL, 'Invalid native diagnostic root')
                selected.mkdir(parents=True, exist_ok=True, mode=0o700)
                self.root = pathlib.Path(tempfile.mkdtemp(prefix='invocation-', dir=selected.resolve()))
                self.progress_directory = self.root / 'Progress'
                self.progress_directory.mkdir(mode=0o700)
                operation = 'probe-publication'
                pending, published = self.progress_directory / '.probe-pending', self.progress_directory / '.probe-complete'
                with pending.open('xb') as stream:
                    stream.write(b'{}')
                    stream.flush()
                    os.fsync(stream.fileno())
                exclusive_native_rename(pending, published)
                published.unlink()
                operation = 'open-lease'
                self.lease = os.open(self.root / 'invocation.lease', os.O_RDWR | os.O_CREAT | os.O_EXCL | os.O_CLOEXEC, 0o600)
                fcntl.flock(self.lease, fcntl.LOCK_SH | fcntl.LOCK_NB)
                operation = 'open-progress'
                self.progress = NativeTestProgress(self.progress_directory, self.invocation, session, bundles)
                self.owner.update(sourceDirectory=str(self.root), directoryIdentity=native_directory_identity(self.root))
                operation = 'publish-owner'
                atomic_json(self.root / 'native-owner.json', self.owner)
                break
            except (OSError, ValueError) as error:
                if self.progress is not None:
                    self.progress.close()
                    self.progress = None
                if self.lease is not None:
                    os.close(self.lease)
                    self.lease = None
                if self.root is not None:
                    with contextlib.suppress(OSError):
                        shutil.rmtree(self.root)
                    self.root = None
                if use_fallback or fallback == "":
                    raise NativeProgressSetupError(operation, error) from error
                self.warnings.add('cache-directory')
                capture_stderr = False
                operation = 'create-directory'
        self.stderr_directory = self.root / 'Stderr'
        self.capture_enabled = capture_stderr
        if capture_stderr:
            try:
                self.stderr_directory.mkdir(mode=0o700)
            except OSError:
                self.capture_enabled = False
                self.warnings.add('capture-directory')
        try:
            if (self.archive.parent.is_symlink() or
                    not self.archive.resolve().is_relative_to(verification_artifact_root(ROOT).resolve())):
                raise ValueError('Invalid native artifact directory')
            self.archive.mkdir(parents=True, mode=0o700)
            self.archive_identity = native_directory_identity(self.archive)
            self.owner['archiveDirectoryIdentity'] = self.archive_identity
            self.archive_ready = True
        except (OSError, ValueError):
            self.warnings.add('collection-incomplete')
        self._checkpoint()

    def _checkpoint(self):
        for path in (self.root / 'native-owner.json', self.registration):
            try:
                if path == self.root / 'native-owner.json' and native_directory_identity(self.root) != self.owner['directoryIdentity']:
                    raise OSError(errno.EPERM, 'Native source root changed')
                if path.parent.is_symlink():
                    raise OSError(errno.EPERM, 'Native metadata directory changed')
                if path == self.registration:
                    persist_native_registration(path, self.owner)
                else:
                    atomic_json(path, self.owner)
            except (OSError, ValueError):
                self.warnings.add('metadata-retention')
        if self.archive_ready:
            try:
                if native_directory_identity(self.archive) != self.archive_identity:
                    raise OSError(errno.EPERM, 'Native archive changed')
                atomic_json(self.archive / 'native-diagnostics.json', self.owner | {'warnings': sorted(self.warnings)})
            except OSError:
                self.warnings.add('metadata-retention')

    def configure(self, environment):
        values = {'GITX_TEST_PROGRESS_DIRECTORY': str(self.progress_directory),
                  'GITX_TEST_INVOCATION_ID': self.invocation, 'GITX_VERIFICATION_SESSION': self.session,
                  'GITX_TEST_STDERR_DIRECTORY': str(self.stderr_directory) if self.capture_enabled else ''}
        for key, value in values.items():
            environment[key] = value
            environment['TEST_RUNNER_' + key] = value

    def _discover(self):
        for folder in ('Progress', 'Stderr'):
            directory = self.root / folder
            if folder == 'Stderr' and not self.capture_enabled:
                continue
            try:
                native_directory_identity(directory)
                for source in directory.iterdir():
                    allowed = NATIVE_RECORD_NAME.fullmatch(source.name) if folder == 'Progress' else (
                        NATIVE_STDERR_NAME.fullmatch(source.name) or NATIVE_CAPTURE_RECORD_NAME.fullmatch(source.name))
                    if not allowed or (folder, source.name) in self.sources:
                        continue
                    descriptor, info = open_owned_regular(source)
                    os.close(descriptor)
                    self.sources[(folder, source.name)] = {'identity': (info.st_dev, info.st_ino), 'archived': 0,
                                                          'mirrored': 0, 'output': None, 'archiveIdentity': None}
            except OSError:
                self.warnings.add('capture-read' if folder == 'Stderr' else 'progress-read')

    def _archive_chunk(self, source, state, limit):
        if not self.archive_ready:
            return
        try:
            if native_directory_identity(self.archive) != self.archive_identity:
                raise OSError(errno.EPERM, 'Native archive changed')
            if state['output'] is None:
                descriptor = os.open(self.archive / source.name, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_CLOEXEC, 0o600)
                state['output'] = descriptor
                info = os.fstat(descriptor)
                state['archiveIdentity'] = (info.st_dev, info.st_ino)
            descriptor, info = open_owned_regular(source, identity=state['identity'])
            with os.fdopen(descriptor, 'rb') as stream:
                if info.st_size < state['archived']:
                    raise OSError(errno.EIO, 'Native source was truncated')
                stream.seek(state['archived'])
                data = stream.read(limit)
            remaining = memoryview(data)
            while remaining:
                count = os.write(state['output'], remaining)
                if count <= 0:
                    raise OSError(errno.EIO, 'Native archive write made no progress')
                state['archived'] += count
                remaining = remaining[count:]
        except OSError:
            self.warnings.add('collection-incomplete')

    def _mirror_chunk(self, source, state, limit):
        try:
            descriptor, info = open_owned_regular(source, identity=state['identity'])
            with os.fdopen(descriptor, 'rb') as stream:
                if info.st_size < state['mirrored']:
                    raise OSError(errno.EIO, 'Native source was truncated')
                stream.seek(state['mirrored'])
                data = stream.read(limit)
        except OSError:
            self.warnings.add('capture-read')
            return
        if data:
            self.output(data)
            state['mirrored'] += len(data)
            self.emitted_bytes += len(data)

    def poll(self):
        now = time.monotonic()
        if now >= self.next_discovery:
            self._discover()
            self.next_discovery = now + .2
        items = list(self.sources.items())
        if items:
            # Rotate rather than repeatedly favoring the first launches.
            for index in range(min(16, len(items))):
                (folder, name), state = items[(self.cursor + index) % len(items)]
                source = self.root / folder / name
                self._archive_chunk(source, state, 65536)
                if folder == 'Stderr' and NATIVE_STDERR_NAME.fullmatch(name):
                    self._mirror_chunk(source, state, 65536)
            self.cursor = (self.cursor + 16) % len(items)
        try:
            return self.progress.observed()
        except OSError as error:
            raise NativeProgressSetupError('read-progress', error) from error

    def close(self):
        if self.closed:
            return self.result
        self.result = {'invocationID': self.invocation, 'sourceDirectory': str(self.root),
                       'artifactDirectory': str(self.archive), 'captureRequested': self.requested,
                       'captures': [], 'files': [], 'warnings': [], 'collectionComplete': False}
        try:
            self._finish()
        finally:
            for state in self.sources.values():
                if state['output'] is not None:
                    try:
                        os.close(state['output'])
                    except OSError:
                        self.warnings.add('collection-close')
            self.owner.update(status='passed' if self.result['collectionComplete'] else 'failed',
                              files=self.result['files'], collectionComplete=self.result['collectionComplete'],
                              finishedAt=dt.datetime.now(dt.timezone.utc).isoformat())
            try:
                publish_native_completion(self.registration, self.owner)
            except (OSError, ValueError):
                self.warnings.add('completion-publication')
            self._checkpoint()
            try:
                self.progress.close()
            finally:
                os.close(self.lease)
            self.closed = True
            state, reason, registered = retire_registered_native_sources(self.registration)
            if registered and 'handoffCleanup' in registered:
                self.result['handoffCleanup'] = registered['handoffCleanup']
            if registered and 'containerCleanup' in registered:
                self.result['containerCleanup'] = registered['containerCleanup']
            if registered:
                self.owner.update({key: registered[key] for key in ('retirementPath', 'retirementParentIdentity', 'retirementPhase') if key in registered})
            self.owner.update(retirementState=state, retirementReason=reason)
            self.result.update(retirementState=state, retirementReason=reason, warnings=sorted(self.warnings))
            if self.archive_ready:
                with contextlib.suppress(OSError):
                    atomic_json(self.archive / 'native-diagnostics.json', self.result)
        return self.result

    def _fallback_capture_records(self):
        if not self.capture_enabled:
            return []
        descriptor = os.open(self.stderr_directory, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC)
        try:
            if os.fstat(descriptor).st_uid != os.getuid():
                raise OSError(errno.EPERM, 'Capture record directory owner changed')
            return [record for folder, name in self.sources if folder == 'Stderr' and NATIVE_CAPTURE_RECORD_NAME.fullmatch(name)
                    if (record := read_native_record(descriptor, name, self.invocation, self.session)) is not None
                    and record.get('event') == 'capture']
        finally:
            os.close(descriptor)

    def _finish(self):
        self._discover()
        captures, metadata_complete = [], True
        for channel, read in (('primary', self.progress.records), ('fallback', self._fallback_capture_records)):
            try:
                captures.extend(record for record in read() if record.get('event') == 'capture')
            except OSError:
                metadata_complete = False
                self.warnings.add('capture-record-' + channel)
        if any(record.get('publicationError') for record in captures):
            self.warnings.add('capture-publication')
        if self.requested:
            represented = {record.get('filename') for record in captures}
            if not captures or any(folder == 'Stderr' and NATIVE_STDERR_NAME.fullmatch(name) and name not in represented
                                   for folder, name in self.sources):
                self.warnings.add('capture-unconfirmed')
            if any(record.get('state') == 'unavailable' for record in captures):
                self.warnings.add('capture-unavailable')
        collected, complete, forwarded = [], self.archive_ready, True
        for (folder, name), state in self.sources.items():
            source = self.root / folder / name
            try:
                descriptor, info = open_owned_regular(source, identity=state['identity'])
                with os.fdopen(descriptor, 'rb') as stream:
                    target = info.st_size  # Final drainage cannot chase a live writer indefinitely.
                    if state['output'] is None:
                        self._archive_chunk(source, state, 0)
                    while state['archived'] < target:
                        previous = state['archived']
                        self._archive_chunk(source, state, min(65536, target - previous))
                        if state['archived'] == previous:
                            break
                    if folder == 'Stderr' and NATIVE_STDERR_NAME.fullmatch(name):
                        while state['mirrored'] < target:
                            previous = state['mirrored']
                            self._mirror_chunk(source, state, min(65536, target - previous))
                            if state['mirrored'] == previous:
                                break
                        forwarded &= state['mirrored'] == target
                    if state['output'] is not None:
                        os.fsync(state['output'])
                    digest_value = descriptor_digest(stream.fileno())
                    complete &= state['archived'] == target and os.fstat(stream.fileno()).st_size == target
                    copied, copied_info = open_owned_regular(self.archive / name, identity=state['archiveIdentity'])
                    with os.fdopen(copied, 'rb') as copy:
                        complete &= copied_info.st_size == target and descriptor_digest(copy.fileno()) == digest_value
                    collected.append({'folder': folder, 'name': name, 'identity': list(state['identity']),
                                      'archiveIdentity': list(state['archiveIdentity']) if state['archiveIdentity'] else [],
                                      'bytes': target, 'sha256': digest_value})
            except OSError:
                complete = False
                self.warnings.add('collection-incomplete')
        complete &= not self.warnings.intersection({'capture-read', 'progress-read'})
        self.result.update(captures=captures, captureMetadataComplete=metadata_complete, files=collected, collectionComplete=bool(complete),
                           collectionScope='observed-files-at-command-completion', nativeForwardComplete=forwarded,
                           mirroredBytes=self.emitted_bytes)
        if not complete:
            self.warnings.add('collection-incomplete')
        if self.warnings:
            message = ('Native diagnostics warning: ' + ', '.join(sorted(self.warnings)) + '\n').encode()
            self.output(message)
            if self.archive_ready:
                with contextlib.suppress(OSError):
                    (self.archive / 'warnings.log').write_bytes(message)


def supervise(command, timeout=7200, startup_timeout=None, desktop=False, directory=None, env=None, pass_fds=(), merge_stderr=True, cwd=None, output_log=None, native_test_root=None, native_artifact_directory=None,
              native_test_bundles=None, capture_native_stderr=False, native_test_fallback=None, *, stdout_delivery=None, shared_build_wait=None):
    """Bound a process group, retaining diagnostics and settling its children."""
    interruption = [None]

    def interrupt(signum, _frame):
        interruption[0] = signum

    previous = {sig: signal.signal(sig, interrupt) for sig in (signal.SIGTERM, signal.SIGINT)}
    try:
        return supervise_command(command, timeout, startup_timeout, desktop, directory, env, pass_fds, merge_stderr, cwd,
                                 output_log, native_test_root, native_artifact_directory, native_test_bundles,
                                 capture_native_stderr, interruption, native_test_fallback, stdout_delivery, shared_build_wait)
    finally:
        for sig, handler in previous.items():
            signal.signal(sig, handler)


def supervise_command(command, timeout, startup_timeout, desktop, directory, env, pass_fds, merge_stderr, cwd,
                      output_log, native_test_root, native_artifact_directory, native_test_bundles,
                      capture_native_stderr, interruption, native_test_fallback=None, stdout_delivery=None, shared_build_wait=None):
    directory = pathlib.Path(directory) if directory is not None else verification_artifact_root(ROOT) / "diagnostics" / ("owned-" + uuid.uuid4().hex)
    keeper = None
    child_env = dict(env or os.environ)
    tag = child_env.get("GITX_SESSION_ID", uuid.uuid4().hex)
    existing = set(subprocess.run(["ps", "-axo", "pid="], capture_output=True, text=True).stdout.split()) if desktop else set()
    if desktop:
        child_env["GITX_VERIFICATION_SESSION"] = tag
        child_env["TEST_RUNNER_GITX_VERIFICATION_SESSION"] = tag
    directory.mkdir(parents=True, exist_ok=True)
    manifest = directory / "diagnostic-owner.json"
    if directory.is_symlink() or manifest.is_symlink():
        raise ValueError("Refusing symlink diagnostic output")
    previous_owner = None
    try:
        previous_owner = json.loads(manifest.read_text()) if manifest.is_file() else None
    except (OSError, ValueError):
        pass
    owned = (isinstance(previous_owner, dict) and previous_owner.get("kind") == "gitx-diagnostics" and
             previous_owner.get("schemaVersion") == 1 and previous_owner.get("checkout") == str(ROOT.resolve()))
    if any(directory.iterdir()) and not owned:
        directory = directory / ("owned-" + uuid.uuid4().hex)
        directory.mkdir()
        manifest = directory / "diagnostic-owner.json"
    ownership = {"schemaVersion": 1, "kind": "gitx-diagnostics", "checkout": str(ROOT.resolve()),
                 "runId": tag, "producer": producer_identity(), "resources": [str(directory)],
                 "status": "running", "startedAt": dt.datetime.now(dt.timezone.utc).isoformat()}
    if shared_build_wait is not None:
        ownership["sharedBuildWait"] = shared_build_wait
    atomic_json(manifest, ownership)
    capture, native_diagnostics = None, None
    try:
        if native_test_root is not None:
            native_diagnostics = NativeTestDiagnostics(
                native_test_root, native_artifact_directory or directory / 'Native', tag,
                native_test_bundles or ['net.phere.GitXTests', 'net.phere.GitXUITests'], capture_native_stderr, native_test_fallback)
            native_diagnostics.configure(child_env)
            ownership['nativeDiagnostics'] = {'invocationID': native_diagnostics.invocation,
                'sourceDirectory': str(native_diagnostics.root), 'progressDirectory': str(native_diagnostics.progress_directory)}
            atomic_json(manifest, ownership)
            output_log = output_log or directory / 'command.log'
        capture = CapturedConsole(output_log) if output_log else None
        relay = None
        if capture is None and isinstance(sys.stdout, RelayedText):
            # A workflow already relays its own console; share that relay so
            # output stays in order.
            relay = sys.stdout.relay
        elif capture is None and sys.stdout is sys.__stdout__:
            # Only the process's own stdout can have a reader that stops
            # reading. An in-process caller that redirected stdout into its own
            # file (benchmark logs) keeps synchronous writes to that file.
            relay = console_relay(directory)
            sys.stdout.flush()  # Earlier prints precede the command's relayed output.
        if relay is not None and stdout_delivery is not None:
            stdout_delivery.output = relay, directory
        if native_diagnostics:
            native_diagnostics.output = capture.write
        if interruption[0]:
            if native_diagnostics:
                ownership['nativeDiagnostics'] = native_diagnostics.close()
            if capture:
                ownership['outputCapture'] = capture.close()
            atomic_json(manifest, ownership | {"status": "failed", "category": "interrupted",
                        "finishedAt": dt.datetime.now(dt.timezone.utc).isoformat()})
            return 130
        child = subprocess.Popen(command, stdout=subprocess.PIPE, stderr=subprocess.STDOUT if merge_stderr else None,
                                 start_new_session=True, env=child_env, pass_fds=pass_fds, cwd=cwd)
    except BaseException as error:
        if native_diagnostics:
            ownership['nativeDiagnostics'] = native_diagnostics.close()
        if capture:
            ownership['outputCapture'] = capture.close()
        category = 'native-progress-setup-failed' if isinstance(error, NativeProgressSetupError) else 'command-start-failed'
        details = {'operation': error.operation, 'errno': error.errno} if isinstance(error, NativeProgressSetupError) else {}
        atomic_json(manifest, ownership | {'status': 'failed', 'category': category, 'infrastructureError': details})
        if isinstance(error, NativeProgressSetupError):
            return 2
        raise
    started, host_started = time.monotonic(), False

    def host_startup(source):
        ownership['hostStartup'] = {"source": source, "observedAt": dt.datetime.now(dt.timezone.utc).isoformat()}
        with contextlib.suppress(OSError, ValueError):
            atomic_json(manifest, ownership)

    selector = None
    buffered = b""
    category = None
    status = None
    blocker_message = None
    try:
        if desktop and platform.system() == "Darwin" and not interruption[0]:
            keeper = subprocess.Popen(["/usr/bin/caffeinate", "-di", "-w", str(child.pid)],
                                      stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        selector = selectors.DefaultSelector()
        selector.register(child.stdout, selectors.EVENT_READ)
        while interruption[0] or child.poll() is None or selector.get_map():
            elapsed = time.monotonic() - started
            if interruption[0]:
                category = "interrupted"
                break
            if elapsed > timeout:
                category = "command-timeout"
                break
            try:
                native_started = native_diagnostics.poll() if native_diagnostics else False
            except NativeProgressSetupError as error:
                ownership['infrastructureError'] = {'operation': error.operation, 'errno': error.errno}
                category = 'native-progress-unavailable'
                break
            except OSError:
                category = "output-capture-failed"
                break
            if not host_started and native_started:
                host_started = True
                host_startup("xctest-observer")
            if startup_timeout and not host_started and elapsed > startup_timeout:
                category = "unknown-host-startup-timeout"
                break
            for key, _ in selector.select(.2):
                data = os.read(key.fd, 65536)
                if not data:
                    selector.unregister(key.fileobj)
                    continue
                if capture:
                    try:
                        capture.write(data)
                    except OSError:
                        category = "output-capture-failed"
                        break
                elif relay is not None:
                    try:
                        relay.write(data)
                    except OSError:
                        category = "output-capture-failed"
                        break
                else:
                    sys.stdout.buffer.write(data)
                    sys.stdout.buffer.flush()
                buffered = (buffered + data)[-65536:]
                if native_diagnostics:
                    failure = re.search(rb'GitXNativeStartupFailure invocation=' + native_diagnostics.invocation.encode() +
                                        rb' operation=([a-z-]+) category=([a-z-]+) errno=([0-9]+|none)', buffered)
                    if failure:
                        ownership['infrastructureError'] = {'operation': failure[1].decode(), 'category': failure[2].decode(),
                                                            'errno': None if failure[3] == b'none' else int(failure[3])}
                        category = 'native-startup-publication-failed'
                        break
                if not native_diagnostics and not host_started and test_output_started(buffered):
                    host_started = True
                    host_startup("command-output")
            if category:
                break
        if category:
            ownership['childExitCodeAtFailure'] = child.poll()
            detached = detached_owned_processes(tag, existing) if desktop else []
            # Every nested supervisor starts its own process group. A group
            # signal alone would orphan its compiler and release the outer
            # lease while that compiler still writes shared products.
            descendants = descendant_processes(child.pid)
            with contextlib.suppress(OSError, subprocess.SubprocessError):
                diagnostics(directory, child.pid, category, detached + descendants)
            blocker_message = f"\nVerification blocker: {category}. Diagnostics: {directory}\n"
            if capture:
                with contextlib.suppress(OSError):
                    capture.write(blocker_message.encode())
            # Diagnostic collection can outlast a natural command failure. Sample
            # again before any owned process receives a termination signal.
            exited_before_stop = child.poll()
            ownership['childExitCodeBeforeStop'] = exited_before_stop
            if interruption[0]:
                # Give a shell harness its EXIT trap before terminating owned
                # children; simultaneous termination races PID verification and
                # can strand otherwise safely removable fixture homes.
                with contextlib.suppress(ProcessLookupError):
                    child.send_signal(signal.SIGTERM)
                with contextlib.suppress(subprocess.TimeoutExpired):
                    child.wait(timeout=3)
            stop_detached(descendants + detached)
            try:
                child.wait(timeout=5)
            except subprocess.TimeoutExpired:
                stop_detached(descendants, signal.SIGKILL)
                child.wait()
            if descendants or detached:
                # Identity is checked again before escalation; PID reuse never
                # grants ownership of a replacement process.
                stop_detached(descendants + detached, signal.SIGKILL)
            status = (130 if interruption[0] else 74 if category == "output-capture-failed" else
                      2 if category in {'native-progress-unavailable', 'native-startup-publication-failed'} else 124)
            if (category in {'native-progress-unavailable', 'native-startup-publication-failed'} and
                    exited_before_stop is not None and exited_before_stop > 0):
                status = exited_before_stop
        else:
            status = child.wait()
            if native_diagnostics:
                try:
                    if native_diagnostics.poll():
                        if not host_started:
                            host_started = True
                            host_startup("xctest-observer")
                    elif status == 0:
                        category, status = "native-startup-unconfirmed", 2
                except NativeProgressSetupError as error:
                    ownership['infrastructureError'] = {'operation': error.operation, 'errno': error.errno}
                    category = 'native-progress-unavailable'
                    if status == 0:
                        status = 2
    finally:
        if child.poll() is None:
            # Selector/capture setup can fail after Popen returned a live child.
            descendants = []
            with contextlib.suppress(OSError, subprocess.SubprocessError):
                descendants = descendant_processes(child.pid)
                stop_detached(descendants)
            with contextlib.suppress(ProcessLookupError):
                child.terminate()
            try:
                child.wait(timeout=3)
            except subprocess.TimeoutExpired:
                child.kill()
                child.wait()
            with contextlib.suppress(OSError, subprocess.SubprocessError):
                stop_detached(descendants, signal.SIGKILL)
        try:
            if native_diagnostics:
                try:
                    ownership['nativeDiagnostics'] = native_diagnostics.close()
                except OSError:
                    ownership['nativeDiagnostics'] = native_diagnostics.result
                    category = category or 'output-capture-failed'
                    if status in (None, 0):
                        status = 74
            if capture:
                metrics = capture.close()
                if (metrics['flushError'] or metrics['closeError']) and not category:
                    category = 'output-capture-failed'
                    status = 74
                metrics['captureComplete'] = category is None
                # This sidecar is uploaded with Logs. Never synchronously write
                # a truncation notice to stderr: run_step merges it with the
                # same potentially blocked console pipe.
                try:
                    atomic_json(capture.path.with_name(capture.path.name + '.capture.json'), metrics)
                except OSError as error:
                    metrics['metadataError'] = type(error).__name__
                    metrics['captureComplete'] = False
                    if not category:
                        category = 'output-capture-failed'
                        status = 74
                ownership['outputCapture'] = metrics
        finally:
            if interruption[0] and status == 0 and not category:
                category = "interrupted"
                status = 130
            ownership['childExitCode'] = child.returncode
            if category:
                ownership['category'] = category
            with contextlib.suppress(OSError, ValueError):
                atomic_json(manifest, ownership | {"status": "failed" if category or child.returncode else "passed",
                            "finishedAt": dt.datetime.now(dt.timezone.utc).isoformat()})
            if selector is not None:
                selector.close()
            child.stdout.close()
            if native_diagnostics and 'files' in ownership.get('nativeDiagnostics', {}):
                result = ownership['nativeDiagnostics']
                result['consoleComplete'] = (ownership.get('outputCapture', {}).get('consoleComplete', False) and
                                             result.get('nativeForwardComplete', False))
                if not result['consoleComplete']:
                    result['warnings'] = sorted(set(result['warnings']) | {'console-incomplete'})
                with contextlib.suppress(OSError, ValueError):
                    atomic_json(native_diagnostics.archive / 'native-diagnostics.json', result)
                    atomic_json(manifest, ownership | {"status": "failed" if category or child.returncode else "passed",
                                "finishedAt": dt.datetime.now(dt.timezone.utc).isoformat()})
            if keeper:
                keeper.terminate()
                keeper.wait()
    if blocker_message is not None and capture is None:
        # The owned process and its receipt have settled. Never flush the
        # process stderr here: a pending fragment may share a full pipe.
        with contextlib.suppress(OSError, ValueError):
            if isinstance(sys.stderr, RelayedText):
                sys.stderr.write(blocker_message)
            elif sys.stderr is not sys.__stderr__:
                print(blocker_message, end='', file=sys.stderr, flush=True)
            elif relay is not None:
                # Stdout may be a machine-readable listing.
                console_relay(directory, 2).write(blocker_message.encode())
            else:
                # A caller's redirected stdout log keeps its blocker beside the output.
                print(blocker_message, end='', flush=True)
    return status


def uses_atomic_coverage(arguments):
    if "raw" in arguments:
        arguments = arguments[arguments.index("raw") + 1:]
        plan = "GitX"
        for index, argument in enumerate(arguments):
            if argument == "-testPlan" and index + 1 < len(arguments):
                plan = arguments[index + 1]
            elif argument.startswith("-testPlan="):
                plan = argument.partition("=")[2]
        return plan == "GitX" and any(action in arguments for action in ("test", "test-without-building", "build-for-testing"))
    if "build-tests" in arguments:
        return True
    if "test" not in arguments:
        return False
    arguments = arguments[arguments.index("test") + 1:]
    return arguments[:1] == ["correctness"] or arguments[:2] == ["-testPlan", "GitX"]


def entry_resources(entry, arguments, root=ROOT, toolchain=None):
    if arguments in (["--help"], ["-h"], ["--version"]):
        return [], {}
    if entry in {"verify_static.sh", "check_fixture_stability.py"} and toolchain is None:
        return [], {}
    if entry == "observe_app.sh" or (entry == "run_app.sh" and any(value in arguments for value in ("--no-build", "--stop"))):
        return [str(pathlib.Path(root) / "build/GitX.app"), f"desktop:{os.getuid()}"], {}
    raw = None
    if entry == "xcodebuild.sh":
        arguments = xcode_storage_arguments(arguments, root, read_local_verification_storage(root))
        command = xcode_command_index(arguments)
        if arguments[command:command + 1] == ["raw"]:
            raw = arguments[command + 1:]
    configuration = "Release" if "archive" in arguments and "raw" not in arguments else "Debug"
    for index, value in enumerate(arguments[:-1]):
        if value in {"--configuration", "-configuration"}:
            configuration = arguments[index + 1]
    for value in arguments:
        if value.startswith("-configuration="):
            configuration = value.partition("=")[2]
    instrumentation = next((v for v in ("address-undefined", "thread-sanitizer", "correctness", "performance", "version-contract") if v in arguments), "plain")
    if "build-tests" in arguments:
        instrumentation = "correctness"
    plan_instrumentation = {"GitX": "correctness", "GitXAddressUndefined": "address-undefined",
                            "GitXThreadSanitizer": "thread-sanitizer", "GitXPerformance": "performance"}
    for index, value in enumerate(arguments[:-1]):
        if value == "-testPlan":
            instrumentation = plan_instrumentation.get(arguments[index + 1], "plain")
        if value in {"-enableAddressSanitizer", "-enableThreadSanitizer", "-enableCodeCoverage"} and arguments[index + 1] == "YES":
            instrumentation = {"-enableAddressSanitizer": "address-undefined", "-enableThreadSanitizer": "thread-sanitizer", "-enableCodeCoverage": "correctness"}[value]
    if entry == "xcodebuild.sh" and uses_atomic_coverage(arguments):
        instrumentation = "correctness"
    developer = None
    for index, value in enumerate(arguments[:-1]):
        if value == "--developer-dir":
            developer = arguments[index + 1]
            if pathlib.Path(developer).suffix.lower() == ".app":
                developer = str(pathlib.Path(developer) / "Contents/Developer")
    toolchain = toolchain if toolchain is not None else toolchain_identity(developer)
    paths = cache_paths(root, configuration, instrumentation, developer, toolchain=toolchain)
    resources = [] if entry == "verify_static.sh" else [paths["derivedData"], paths["swiftPM"], paths["sourcePackages"]]
    if entry == "check_test_build_contracts.py":
        for config in ("Debug", "Release"):
            probe_paths = cache_paths(root, config, developer=developer, toolchain=toolchain)
            resources.extend(probe_paths[key] for key in ("derivedData", "sourcePackages"))
    for index, arg in enumerate(arguments[:-1]):
        if arg == "--resume-analysis":
            value = arguments[index + 1]
            if not valid_run_id(value):
                raise ValueError("Invalid prior analyzer run ID")
            resources.append(str(verification_artifact_root(root) / value))
            receipt = verification_artifact_root(root) / value / "receipt.json"
            if receipt.is_file():
                try:
                    prior = json.loads(receipt.read_text())
                    evidence = prior.get("evidence", {}) if isinstance(prior, dict) else {}
                    scratch = evidence.get("analyzerScratch", {}) if isinstance(evidence, dict) else {}
                    scratch = scratch.get("path") if isinstance(scratch, dict) else None
                except (OSError, ValueError):
                    scratch = None
                if isinstance(scratch, str) and scratch:
                    try:
                        pathlib.Path(scratch).expanduser().resolve(strict=True)
                        canonical_resource(scratch)
                    except (OSError, ValueError, RuntimeError):
                        # Admission must reach the wrapper's fresh fallback
                        # even when prior provenance names an invalid path.
                        pass
                    else:
                        resources.append(scratch)
        if raw is None and arg == "--scratch-path":
            resources.append(str(pathlib.Path(root) / arguments[index + 1]))
    if raw is not None:
        cache_keys = {"-derivedDataPath": "derivedData", "-clonedSourcePackagesDirPath": "sourcePackages"}
        for option, _, value in raw_xcode_arguments(raw):
            if value is None:
                continue
            resources.append(value)
            if option in cache_keys:
                paths[cache_keys[option]] = value
    if entry == "run_app.sh" or "--stage-app" in arguments:
        resources.append(str(pathlib.Path(root) / "build/GitX.app"))
    if entry == "xcodebuild.sh" and "--profile-rules" in arguments:
        resources.append(str(pathlib.Path(root).resolve() / "artifacts/verification/.swiftlint-profile-output"))
    enumeration = raw is not None and "-enumerate-tests" in raw
    native_test = (not enumeration and any(v in arguments for v in ("test", "test-without-building"))
                   and not any(v in arguments for v in ("core", "forgekit")))
    if entry == "run_app.sh" or native_test:
        resources.append(f"desktop:{os.getuid()}")
    return resources, paths


def xcode_listing_uses_stdout(entry, arguments):
    if entry.name != "xcodebuild.sh":
        return False
    command = xcode_command_index(arguments)
    tail = arguments[command:]
    if tail[:1] != ["raw"] or "-enumerate-tests" not in tail:
        return False
    destination = "-"
    for option, _, value in raw_xcode_arguments(tail[1:]):
        if option.partition("=")[0] == "-test-enumeration-output-path":
            destination = value or "-"
    return destination == "-"


def guard(entry, arguments):
    entry_path = pathlib.Path(entry).resolve()
    root = entry_path.parent.parent
    run_id = os.environ.get("GITX_SESSION_ID") or "session-" + uuid.uuid4().hex[:12]
    for index, arg in enumerate(arguments[:-1]):
        if arg == "--run-id":
            run_id = arguments[index + 1]
    if not valid_run_id(run_id):
        print("Run IDs may contain only letters, numbers, dots, underscores, and hyphens.", file=sys.stderr)
        return 2
    receipt = verification_artifact_root(root) / "Coordination" / f"{run_id}.json"
    if receipt.exists():
        receipt = receipt.with_name(f"{run_id}-{uuid.uuid4().hex[:8]}.json")
    owner = {"runId": run_id, "pid": os.getpid(), "receipt": str(receipt), "entry": str(entry), "schemaVersion": 2, "artifactProofVersion": ARTIFACT_PROOF_VERSION,
             "producer": producer_identity(), "startedAt": dt.datetime.now(dt.timezone.utc).isoformat()}
    try:
        help_only = arguments in (["--help"], ["-h"], ["--version"])
        with local_verification_storage(root, scratch=False) if not help_only else contextlib.nullcontext() as storage:
            if entry_path.name == "xcodebuild.sh" and not help_only:
                arguments = xcode_storage_arguments(arguments, root, storage)
            # Leases are released inside run_guarded, before the run's scratch is removed.
            scratch_scope = verification_scratch(storage) if storage and entry_path.name != "run_app.sh" else contextlib.nullcontext({})
            with scratch_scope as scratch, \
                    applied_environment(scratch):
                delivery = RequiredStdout() if xcode_listing_uses_stdout(entry_path, arguments) else None
                status = run_guarded(entry_path, arguments, root, run_id, receipt, owner, storage, stdout_delivery=delivery)
        return delivery.finish(status) if delivery is not None else status
    except (ResourceBusy, ResourceDefinitionError) as error:
        failure = resource_failure_fields(error)
        print(error, file=sys.stderr)
        write_blocker_receipt(root, receipt, owner | failure)
        return failure["exitCode"]


def write_blocker_receipt(root, path, payload):
    try:
        path = workflow_receipt_path(root, path)
        storage = read_local_verification_storage(root)
        if storage:
            storage.path(path.parent)
        atomic_json(path, payload)
    except (OSError, ValueError, RuntimeError) as error:
        print(f"Blocker receipt not written: {error}", file=sys.stderr, flush=True)
        return False
    return True


def run_guarded(entry, arguments, root, run_id, receipt, owner, storage, *, stdout_delivery=None):
    wait = float(os.environ.get("GITX_RESOURCE_WAIT_SECONDS", "0"))
    if not math.isfinite(wait) or wait < 0:
        raise ValueError("Resource wait must be finite and nonnegative")
    deadline = time.monotonic() + wait
    while True:
        resources, paths = guarded_resources(entry.name, arguments, root, run_id, storage)
        with Leases(resources, owner, wait_seconds=max(0, deadline - time.monotonic())) as leases:
            refreshed_resources, refreshed_paths = guarded_resources(entry.name, arguments, root, run_id, storage)
            changed = ({canonical_resource(value) for value in refreshed_resources} != set(leases.held) or
                       paths.get("toolchain") != refreshed_paths.get("toolchain"))
            if not changed:
                return execute_guarded(entry, arguments, root, receipt, owner, resources, refreshed_paths, leases,
                                       stdout_delivery=stdout_delivery)
            if time.monotonic() >= deadline:
                raise ResourceDefinitionError("Required resources changed while waiting; retry with stable inputs",
                                              "resource-definition-changed")
        time.sleep(min(.2, max(0, deadline - time.monotonic())))


def guarded_resources(entry, arguments, root, run_id, storage):
    if entry == "xcodebuild.sh" and xcode_storage_arguments(arguments, root, storage) != arguments:
        raise ResourceDefinitionError("Xcode storage paths changed before execution; retry with stable inputs",
                                      "resource-definition-changed")
    resources, paths = entry_resources(entry, arguments, root)
    if entry in {"xcodebuild.sh", "check_fixture_stability.py"}:
        resources.append(str(verification_artifact_root(root) / run_id))
    if storage and "derivedData" in paths:
        build_partition = storage.path(paths["derivedData"]).parent
        storage.path(build_partition / "NativeDiagnostics")
        storage.path(build_partition / "Fixtures" / run_id / "Forge")
    return resources, paths


def execute_guarded(entry, arguments, root, receipt, owner, resources, paths, leases, *, stdout_delivery=None):
    # Keep execution inside the acquired context; its return releases all
    # leases only after final evidence has been published.
    env = leases.environment() | {"GITX_GUARDED_ENTRY": str(pathlib.Path(entry).resolve()),
          "GITX_MANAGED_SWIFTPM_CACHE": paths.get("swiftPMCache", ""),
          **{variable: paths[key] for variable, key in (("GITX_DERIVED_DATA", "derivedData"),
             ("GITX_SWIFTPM_BUILD_ROOT", "swiftPM"), ("GITX_SOURCE_PACKAGE_CACHE", "sourcePackages")) if key in paths}}
    if pathlib.Path(entry).name == "check_test_build_contracts.py":
        # This command probes two configurations. Preserve explicit
        # overrides, but do not turn its Debug default into a Release
        # override for the second probe.
        for variable in ("GITX_DERIVED_DATA", "GITX_SWIFTPM_BUILD_ROOT", "GITX_SOURCE_PACKAGE_CACHE"):
            if not os.environ.get(variable):
                env.pop(variable, None)
    before = inputs(root)
    atomic_json(receipt, owner | {"status": "running", "resources": resources, "paths": paths,
                                 "resourceWaitSeconds": round(leases.wait_seconds, 3), "deliveryEligible": False,
                                 "evidence": {"status": "pending", "inputsBefore": before}})
    interpreter = sys.executable if pathlib.Path(entry).suffix == ".py" else "bash"
    status = supervise([interpreter, str(pathlib.Path(entry).resolve()), *arguments], env=env, desktop=pathlib.Path(entry).name == "run_app.sh",
                       pass_fds=leases.descriptors(), timeout=float(os.environ.get("GITX_COMMAND_TIMEOUT", "7200")),
                       directory=receipt.parent / "Diagnostics" / receipt.stem, merge_stderr=False, stdout_delivery=stdout_delivery)
    after = inputs(root)
    changed = changed_inputs(before, after)
    if changed and status == 0:
        status = 76
    atomic_json(receipt, owner | {"status": "invalid" if changed else "passed" if status == 0 else "failed", "exitCode": status, "resources": resources, "paths": paths, "resourceWaitSeconds": round(leases.wait_seconds, 3), "deliveryEligible": False, "finishedAt": dt.datetime.now(dt.timezone.utc).isoformat(),
        "evidence": {"status": "invalid" if changed else "valid", "inputsBefore": before, "inputsAfter": after, "changedInputs": changed}})
    return status


def run_supervisor_cli(args):
    command = args.arguments[1:] if args.arguments[:1] == ["--"] else args.arguments
    owner = {"runId": os.environ.get("GITX_SESSION_ID", "command"), "pid": os.getpid(),
             "producer": producer_identity()}
    delivery = RequiredStdout()
    if args.xcode_build:
        shared = Leases([shared_xcode_build_resource(ROOT)], owner, wait_seconds=args.timeout)
        began = dt.datetime.now(dt.timezone.utc).isoformat()
        try:
            with shared as leases:
                status = supervise(command, args.timeout, args.startup_timeout, args.desktop, args.diagnostics,
                                   env=leases.environment(), pass_fds=leases.descriptors(), output_log=args.output_log,
                                   stdout_delivery=delivery,
                                   shared_build_wait={"startedAt": began, "durationSeconds": leases.wait_seconds})
        except ResourceBusy as error:
            fields = resource_failure_fields(error)
            fields.update(runId=owner["runId"], sharedBuildWait={"startedAt": began, "durationSeconds": shared.wait_seconds})
            print(f"Verification blocker: {fields['category']}. {error}", file=sys.stderr)
            if args.diagnostics is not None:
                try:
                    atomic_json(args.diagnostics / "blocker.json", fields)
                except (OSError, ValueError) as diagnostic_error:
                    print(f"Cannot write blocker diagnostics: {diagnostic_error}", file=sys.stderr)
            return fields["exitCode"]
    else:
        inherited = Leases([], owner)
        status = supervise(command, args.timeout, args.startup_timeout, args.desktop, args.diagnostics,
                           pass_fds=inherited.descriptors(), output_log=args.output_log,
                           native_test_root=args.native_test_root, native_artifact_directory=args.native_artifact_directory,
                           native_test_bundles=args.native_test_bundle, capture_native_stderr=args.capture_native_stderr,
                           native_test_fallback=args.native_test_fallback, stdout_delivery=delivery)
    return delivery.finish(status)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="command", required=True)
    guarded = sub.add_parser("guard")
    guarded.add_argument("entry")
    guarded.add_argument("arguments", nargs=argparse.REMAINDER)
    bounded = sub.add_parser("run")
    bounded.add_argument("--timeout", type=float, default=float(os.environ.get("GITX_COMMAND_TIMEOUT", "7200")))
    bounded.add_argument("--startup-timeout", type=float)
    bounded.add_argument("--desktop", action="store_true")
    bounded.add_argument("--xcode-build", action="store_true")
    bounded.add_argument("--diagnostics", type=pathlib.Path)
    bounded.add_argument("--output-log", type=pathlib.Path)
    bounded.add_argument("--native-test-root", type=pathlib.Path)
    bounded.add_argument("--native-test-fallback")
    bounded.add_argument("--native-artifact-directory", type=pathlib.Path)
    bounded.add_argument("--native-test-bundle", action="append")
    bounded.add_argument("--capture-native-stderr", action="store_true")
    bounded.add_argument("arguments", nargs=argparse.REMAINDER)
    paths = sub.add_parser("paths")
    paths.add_argument("--configuration", default="Debug")
    paths.add_argument("--instrumentation", default="plain")
    native_storage = sub.add_parser("native-storage")
    native_storage.add_argument("directory", choices=("fallback", "fixtures"))
    runtime = sub.add_parser("runtime-scratch")
    runtime.add_argument("operation", choices=("create", "arm", "arm-app", "launch-group", "retire", "retry-retained"))
    runtime.add_argument("--verified", action="store_true")
    runtime.add_argument("--log-stopped", action="store_true")
    counters = sub.add_parser("coverage-mode")
    counters.add_argument("arguments", nargs=argparse.REMAINDER)
    signature = sub.add_parser("signatures")
    signature.add_argument("derived_data")
    sub.add_parser("desktop")
    evidence = sub.add_parser("snapshot")
    evidence.add_argument("path", type=pathlib.Path)
    evidence.add_argument("--products")
    validate = sub.add_parser("validate")
    validate.add_argument("path", type=pathlib.Path)
    args = parser.parse_args()
    try:
        if args.command == "guard":
            return guard(args.entry, args.arguments)
        if args.command == "paths":
            with local_verification_storage(scratch=False):
                print(json.dumps(cache_paths(configuration=args.configuration, instrumentation=args.instrumentation)))
        if args.command == "native-storage":
            if args.directory == "fallback":
                print(native_fallback_root())
            elif storage := read_local_verification_storage():
                print(storage.fixture_root)
        if args.command == "runtime-scratch":
            runtime_scratch(args.operation, verified=args.verified, log_stopped=args.log_stopped)
        if args.command == "coverage-mode":
            print("atomic" if uses_atomic_coverage(args.arguments) else "unchanged")
        if args.command == "run":
            return run_supervisor_cli(args)
        if args.command == "signatures":
            print(json.dumps(verify_signatures(args.derived_data)))
        if args.command == "desktop":
            checks = desktop_checks()
            print(json.dumps(checks, indent=2))
            return 1 if any(c["status"] == "failed" for c in checks) else 0
        if args.command == "snapshot":
            value = {"inputs": inputs(), "dependencyProducts": dependency_products()}
            if args.products:
                value.update(products=product_identity(args.products), productPath=args.products)
            atomic_json(args.path, value)
        if args.command == "validate":
            value = json.loads(args.path.read_text())
            changed = changed_inputs(value["inputs"], inputs())
            if value.get("dependencyProducts") != dependency_products():
                changed.append("dependency-products")
            if "products" in value and value["products"] != product_identity(value["productPath"]):
                changed.append("products")
            if changed:
                print("Invalid verification evidence: changed " + ", ".join(changed), file=sys.stderr)
                return 76
        return 0
    except (OSError, ValueError) as error:
        if args.command == "signatures":
            category = "signature-incompatible" if str(error).startswith("signature-incompatible:") else "signature-invalid"
            print(f"Verification blocker: {category}.", file=sys.stderr)
        print(error, file=sys.stderr)
        return 2
    finally:
        # Every command has released its leases and scratch by now, so a slow
        # reader of relayed output delays only this process.
        drain_console_relay()


if __name__ == "__main__":
    raise SystemExit(main())
