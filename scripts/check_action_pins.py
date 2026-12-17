#!/usr/bin/env python3
"""Check that each action a workflow pins names a commit GitHub can find.

The workflow security policy requires every action to be pinned to a full
commit SHA, but a well-formed SHA can still name no commit. GitHub then fails
the job when it sets up, which for a release-only job means at release time.
This asks GitHub's API for each pinned commit, so a pull request finds out
first. GitHub Actions does not follow repository redirects, so a pin in a
renamed or transferred repository fails too, though the API would redirect to
it. It needs the network, so CI's static job runs it rather than
verify_static.sh; set GITHUB_TOKEN or GH_TOKEN to raise the API's rate limit.
"""

from __future__ import annotations

import argparse
import os
import sys
import urllib.error
import urllib.parse
import urllib.request
from collections.abc import Callable
from dataclasses import dataclass
from pathlib import Path

from check_workflow_security import PINNED_ACTION, ROOT, WorkflowParseError, parse_workflow, workflow_paths, workflow_uses

API = "https://api.github.com"
# GitHub answers 404 for a repository it cannot find and 422 for a commit it cannot find in one it can.
MISSING = frozenset({404, 422})
# GitHub redirects a renamed or transferred repository; Actions refuses to follow.
REDIRECTS = frozenset({301, 302, 303, 307, 308})


@dataclass(frozen=True)
class Moved:
    """GitHub redirects the repository to `location`."""

    location: str


# True when GitHub finds the commit, False when it does not, or where it redirects the repository.
Resolver = Callable[[str, str], "bool | Moved"]


class _NoRedirects(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *_: object) -> None:
        return None


def pinned_actions(contents: str) -> list[tuple[str, str]]:
    """Each repository and commit the workflow's actions and reusable workflows are pinned to, in order, once each.

    An action in a subfolder of its repository, such as `github/codeql-action/upload-sarif`, or a reusable
    workflow, such as `octo/workflows/.github/workflows/build.yml`, is looked up in that repository. Local and
    Docker actions, and actions not pinned to a full SHA, which the security policy reports, are skipped.
    """
    pins: list[tuple[str, str]] = []
    for action in workflow_uses(parse_workflow(contents)):
        if action.startswith(("./", "docker://")) or "@" not in action:
            continue
        path, reference = action.rsplit("@", 1)
        if not PINNED_ACTION.fullmatch(reference):
            continue
        pin = ("/".join(path.split("/")[:2]), reference)
        if pin not in pins:
            pins.append(pin)
    return pins


def github_resolver(
    token: str | None, opener: Callable[..., object] | None = None, api: str = API
) -> Resolver:
    """Asks GitHub whether `repository` has `commit`, without following a redirect. Raises on any other answer."""
    if opener is None:
        opener = urllib.request.build_opener(_NoRedirects).open

    def resolve(repository: str, commit: str) -> bool | Moved:
        headers = {"Accept": "application/vnd.github+json", "X-GitHub-Api-Version": "2022-11-28"}
        if token:
            headers["Authorization"] = f"Bearer {token}"
        request = urllib.request.Request(f"{api}/repos/{repository}/commits/{commit}", headers=headers)
        try:
            with opener(request, timeout=30) as response:
                return response.status == 200
        except urllib.error.HTTPError as error:
            error.close()
            if error.code in MISSING:
                return False
            if error.code in REDIRECTS:
                return Moved(urllib.parse.urljoin(request.full_url, error.headers.get("Location", "")))
            raise

    return resolve


def check_paths(paths: list[Path], resolve: Resolver) -> list[str]:
    failures: list[str] = []
    found: dict[tuple[str, str], bool | Moved] = {}
    for path in paths:
        try:
            workflow_pins = pinned_actions(path.read_text())
        except WorkflowParseError as error:
            failures.append(f"{path}: not a YAML workflow: {error}")
            continue
        for pin in workflow_pins:
            if pin not in found:
                found[pin] = resolve(*pin)
            repository, commit = pin
            if isinstance(found[pin], Moved):
                failures.append(
                    f"{path}: {repository}@{commit}: GitHub redirects {repository} to {found[pin].location}, and "
                    "Actions does not follow repository redirects; name the repository where it is now"
                )
            elif not found[pin]:
                failures.append(f"{path}: {repository}@{commit} names no commit GitHub can find in {repository}")
    return failures


def main(argv: list[str] | None = None, resolve: Resolver | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("paths", nargs="*", type=Path, help="workflows to check; every workflow by default")
    parser.add_argument("--root", type=Path, default=ROOT, help="the repository whose workflows to check")
    args = parser.parse_args(argv)
    paths = args.paths or workflow_paths(args.root)
    if resolve is None:
        resolve = github_resolver(os.environ.get("GITHUB_TOKEN") or os.environ.get("GH_TOKEN"))
    try:
        failures = check_paths(paths, resolve)
    except (urllib.error.URLError, OSError) as error:
        print(f"Could not ask GitHub about pinned actions: {error}", file=sys.stderr)
        return 2
    if failures:
        print("\n".join(failures), file=sys.stderr)
        return 1
    print(f"Every pinned action resolves, in {len(paths)} workflow(s).")
    return 0


if __name__ == "__main__":
    sys.exit(main())
