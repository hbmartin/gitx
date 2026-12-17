#!/usr/bin/env python3
"""List the first-party Swift files a change must format-check.

A change checks the Swift files it adds or modifies. A change to the
formatter's pin or configuration checks every first-party Swift file, because
a new SwiftFormat version or rule can flag files the change does not touch.
"""

from __future__ import annotations

import argparse
import os
import pathlib
import subprocess
import sys
from collections.abc import Iterable

# Mintfile pins SwiftFormat, .swiftformat configures it and the wrapper runs it.
FORMATTER_INPUTS = frozenset({"Mintfile", ".swiftformat", "scripts/run_pinned_tool.sh"})
FIRST_PARTY = ("Classes/", "GitXTests/", "GitXUITests/", "GitXCore/", "ForgeKit/")
GENERATED = "ForgeKit/Sources/GitHubForgeAdapter/Generated/"


def is_first_party_swift(path: str) -> bool:
    return path.endswith(".swift") and path.startswith(FIRST_PARTY) and not path.startswith(GENERATED)


def formatter_changed(changed: Iterable[str]) -> bool:
    return not FORMATTER_INPUTS.isdisjoint(changed)


def select(changed: Iterable[str], tracked: Iterable[str] = ()) -> list[str]:
    """The first-party Swift paths among `changed`, and among `tracked` when the formatter changed."""
    changed = set(changed)
    candidates = changed | set(tracked) if formatter_changed(changed) else changed
    return sorted(path for path in candidates if is_first_party_swift(path))


def _git_paths(root: pathlib.Path, *arguments: str) -> list[str]:
    output = subprocess.run(["git", "-C", str(root), *arguments], check=True, capture_output=True).stdout
    return [os.fsdecode(name) for name in output.split(b"\0") if name]


def tracked_paths(root: pathlib.Path) -> list[str]:
    return _git_paths(root, "ls-files", "-z")


def changed_paths(root: pathlib.Path, base: str) -> list[str]:
    """The paths the change from `base` to the working tree adds or modifies, untracked files included."""
    changed = _git_paths(root, "diff", "--diff-filter=ACMR", "--name-only", "--no-renames", "-z", base, "--")
    return changed + _git_paths(root, "ls-files", "--others", "--exclude-standard", "-z")


def paths(root: pathlib.Path, base: str) -> list[str]:
    """The Swift files to format-check for the change from `base` to the working tree."""
    changed = changed_paths(root, base)
    tracked = tracked_paths(root) if formatter_changed(changed) else []
    return [path for path in select(changed, tracked) if (root / path).is_file()]


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("base", help="the commit the change starts from")
    parser.add_argument("--root", type=pathlib.Path, default=pathlib.Path(__file__).resolve().parents[1])
    args = parser.parse_args(argv)
    if formatter_changed(changed_paths(args.root, args.base)):
        print("The formatter's pin or configuration changed: checking every first-party Swift file", file=sys.stderr)
    for path in paths(args.root, args.base):
        print(path)
    return 0


if __name__ == "__main__":
    sys.exit(main())
