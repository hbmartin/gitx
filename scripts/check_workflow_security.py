#!/usr/bin/env python3
"""Enforce GitX's GitHub Actions trust and credential boundaries."""

from __future__ import annotations

import argparse
import json
import re
import subprocess
import sys
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
# GitHub runs workflows with either extension, and only those directly in .github/workflows.
WORKFLOW_SUFFIXES = (".yml", ".yaml")
PINNED_ACTION = re.compile(r"^[0-9a-f]{40}$")
# verify_static.sh already parses every workflow with Ruby's YAML; reading the parsed document finds a step in any
# YAML style, and never takes text inside a run script for a step.
PARSE_WORKFLOW = "puts JSON.dump(YAML.safe_load($stdin.read, aliases: true))"


class WorkflowParseError(ValueError):
    """A workflow Ruby's YAML cannot read."""


def parse_workflow(contents: str) -> object:
    """The workflow as JSON-compatible data."""
    try:
        result = subprocess.run(
            ["ruby", "-ryaml", "-rjson", "-e", PARSE_WORKFLOW], input=contents, capture_output=True, text=True
        )
    except FileNotFoundError as error:
        raise WorkflowParseError("reading workflows needs Ruby") from error
    if result.returncode != 0:
        raise WorkflowParseError(result.stderr.strip())
    return json.loads(result.stdout)


def _steps(workflow: object) -> list[dict]:
    jobs = workflow.get("jobs") if isinstance(workflow, dict) else None
    steps: list[dict] = []
    for job in jobs.values() if isinstance(jobs, dict) else []:
        if isinstance(job, dict) and isinstance(job.get("steps"), list):
            steps.extend(step for step in job["steps"] if isinstance(step, dict))
    return steps


def workflow_uses(workflow: object) -> list[str]:
    """Each action a step uses and each reusable workflow a job calls, in document order."""
    jobs = workflow.get("jobs") if isinstance(workflow, dict) else None
    uses: list[str] = []
    for job in jobs.values() if isinstance(jobs, dict) else []:
        if not isinstance(job, dict):
            continue
        if isinstance(job.get("uses"), str):
            uses.append(job["uses"])
        for step in job.get("steps") if isinstance(job.get("steps"), list) else []:
            if isinstance(step, dict) and isinstance(step.get("uses"), str):
                uses.append(step["uses"])
    return uses


def _top_level_block(contents: str, key: str) -> list[str]:
    lines = contents.splitlines()
    start = next(
        (index for index, line in enumerate(lines) if line.rstrip() == f"{key}:"),
        None,
    )
    if start is None:
        return []

    block: list[str] = []
    for line in lines[start + 1 :]:
        if line and not line[0].isspace():
            break
        block.append(line)
    return block


def _job_blocks(contents: str) -> dict[str, list[str]]:
    jobs = _top_level_block(contents, "jobs")
    result: dict[str, list[str]] = {}
    current_name: str | None = None
    for line in jobs:
        match = re.match(r"^  ([A-Za-z0-9_-]+):\s*$", line)
        if match:
            current_name = match.group(1)
            result[current_name] = []
        elif current_name is not None:
            result[current_name].append(line)
    return result


def _has_pull_request_trigger(contents: str) -> bool:
    return any(
        re.match(r"^\s{2}pull_request(?:_target)?:", line)
        for line in _top_level_block(contents, "on")
    )


def _trusted_self_hosted_condition(job: list[str]) -> bool:
    condition = " ".join(
        line.strip()[3:].strip()
        for line in job
        if line.lstrip().startswith("if:")
    )
    if not condition or "pull_request" in condition:
        return False
    return "github.event_name == 'schedule'" in condition or (
        "github.event_name == 'workflow_dispatch'" in condition
    )


def check_workflow(contents: str, display_path: str = "workflow") -> list[str]:
    failures: list[str] = []
    if not re.search(r"(?m)^permissions:\s*(?:\{\})?\s*$", contents):
        failures.append(f"{display_path}: missing explicit top-level permissions")

    pull_request_enabled = _has_pull_request_trigger(contents)
    if pull_request_enabled:
        for name, job in _job_blocks(contents).items():
            if any("self-hosted" in line for line in job) and not _trusted_self_hosted_condition(job):
                failures.append(
                    f"{display_path}: pull-request workflow job '{name}' uses an untrusted self-hosted runner"
                )

    try:
        workflow = parse_workflow(contents)
    except WorkflowParseError:
        return [*failures, f"{display_path}: not a YAML workflow"]

    for action in workflow_uses(workflow):
        if action.startswith("./") or action.startswith("docker://"):
            continue
        reference = action.rsplit("@", 1)[-1]
        if not PINNED_ACTION.fullmatch(reference):
            failures.append(f"{display_path}: action is not pinned to a full commit SHA: {action}")

    for step in _steps(workflow):
        if not str(step.get("uses", "")).startswith("actions/checkout@"):
            continue
        options = step.get("with") if isinstance(step.get("with"), dict) else {}
        if options.get("persist-credentials") not in (False, "false"):
            failures.append(f"{display_path}: checkout persists Git credentials")

    return failures


def workflow_paths(root: Path = ROOT) -> list[Path]:
    """Every workflow GitHub runs in the repository at `root`."""
    folder = root / ".github" / "workflows"
    if not folder.is_dir():
        return []
    return sorted(path for path in folder.iterdir() if path.suffix in WORKFLOW_SUFFIXES and path.is_file())


def check_paths(paths: list[Path]) -> list[str]:
    failures: list[str] = []
    for path in paths:
        failures.extend(check_workflow(path.read_text(), str(path)))
    return failures


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("paths", nargs="*", type=Path, help="workflows to check; every workflow by default")
    parser.add_argument("--root", type=Path, default=ROOT, help="the repository whose workflows to check")
    args = parser.parse_args(argv)
    paths = args.paths or workflow_paths(args.root)
    failures = check_paths(paths)
    if failures:
        print("\n".join(failures), file=sys.stderr)
        return 1
    print(f"Workflow security policy passed for {len(paths)} file(s).")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
