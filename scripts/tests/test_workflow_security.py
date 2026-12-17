from __future__ import annotations

import io
import tempfile
import unittest
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path

from support import ROOT, load_script


PIN = "0123456789abcdef0123456789abcdef01234567"


class WorkflowSecurityTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.module = load_script("check_workflow_security.py")

    def test_accepts_hosted_pull_request_with_minimal_permissions(self) -> None:
        workflow = f"""
name: verify
on:
  pull_request:
permissions:
  contents: read
jobs:
  test:
    runs-on: macos-26
    steps:
      - uses: actions/checkout@{PIN}
        with:
          persist-credentials: false
"""

        self.assertEqual(self.module.check_workflow(workflow), [])

    def test_accepts_explicitly_trusted_self_hosted_job(self) -> None:
        workflow = f"""
name: verify
on:
  pull_request:
  schedule:
    - cron: '0 0 * * *'
permissions: {{}}
jobs:
  sanitizer:
    if: github.event_name == 'schedule' || github.event_name == 'workflow_dispatch'
    runs-on: [self-hosted, macOS, ARM64]
    steps:
      - uses: actions/checkout@{PIN}
        with:
          persist-credentials: false
"""

        self.assertEqual(self.module.check_workflow(workflow), [])

    def test_rejects_untrusted_self_hosted_pull_request_job(self) -> None:
        workflow = f"""
name: verify
on:
  pull_request:
permissions: {{}}
jobs:
  test:
    runs-on: [self-hosted, macOS, ARM64]
    steps:
      - uses: actions/checkout@{PIN}
        with:
          persist-credentials: false
"""

        failures = self.module.check_workflow(workflow)

        self.assertTrue(any("untrusted self-hosted" in failure for failure in failures))

    def test_rejects_implicit_permissions_mutable_actions_and_credentials(self) -> None:
        workflow = """
name: verify
on:
  push:
jobs:
  test:
    runs-on: macos-26
    steps:
      - uses: actions/checkout@v7
"""

        failures = self.module.check_workflow(workflow)

        self.assertTrue(any("permissions" in failure for failure in failures))
        self.assertTrue(any("full commit SHA" in failure for failure in failures))
        self.assertTrue(any("persists Git credentials" in failure for failure in failures))

    def test_steps_are_read_from_the_parsed_workflow(self) -> None:
        # A flow-style step is a step; a uses: line inside a run script is shell text, not a step.
        workflow = f"""
permissions: {{}}
jobs:
  test:
    steps:
      - {{ uses: actions/checkout@v7 }}
      - {{ uses: actions/checkout@{PIN}, with: {{ persist-credentials: false }} }}
      - run: |
          cat <<'EXAMPLE'
          - uses: actions/cache@v6
          EXAMPLE
  reuse:
    uses: octo/workflows/.github/workflows/build.yml@main
"""

        self.assertEqual(
            self.module.workflow_uses(self.module.parse_workflow(workflow)),
            [
                "actions/checkout@v7",
                f"actions/checkout@{PIN}",
                "octo/workflows/.github/workflows/build.yml@main",
            ],
        )
        self.assertEqual(
            self.module.check_workflow(workflow),
            [
                "workflow: action is not pinned to a full commit SHA: actions/checkout@v7",
                "workflow: action is not pinned to a full commit SHA: octo/workflows/.github/workflows/build.yml@main",
                "workflow: checkout persists Git credentials",
            ],
        )

    def test_a_workflow_that_is_not_yaml_fails_the_policy(self) -> None:
        self.assertEqual(
            self.module.check_workflow("permissions: {}\njobs: [unclosed\n", "Broken.yml"),
            ["Broken.yml: not a YAML workflow"],
        )

    def test_repository_workflows_satisfy_security_policy(self) -> None:
        workflow_paths = self.module.workflow_paths(ROOT)

        self.assertIn(ROOT / ".github" / "workflows" / "Verify.yml", workflow_paths)
        self.assertEqual(self.module.check_paths(workflow_paths), [])

    def test_yaml_workflows_are_checked_like_yml_workflows(self) -> None:
        # GitHub runs both extensions, so a .yaml workflow must not escape the policy.
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            workflows = root / ".github" / "workflows"
            (workflows / "nested").mkdir(parents=True)
            pinned = f"""permissions: {{}}
jobs:
  test:
    steps:
      - uses: actions/checkout@{PIN}
        with:
          persist-credentials: false
"""
            (workflows / "Verify.yml").write_text(pinned)
            (workflows / "Release.yaml").write_text(pinned.replace(f"@{PIN}", "@v7"))
            (workflows / "notes.md").write_text("uses: actions/checkout@v7\n")
            (workflows / "nested" / "Ignored.yml").write_text("uses: actions/checkout@v7\n")

            paths = self.module.workflow_paths(root)
            self.assertEqual(paths, [workflows / "Release.yaml", workflows / "Verify.yml"])
            self.assertEqual(
                self.module.check_paths(paths),
                [f"{workflows / 'Release.yaml'}: action is not pinned to a full commit SHA: actions/checkout@v7"],
            )
            stderr = io.StringIO()
            with redirect_stderr(stderr), redirect_stdout(io.StringIO()):
                self.assertEqual(self.module.main(["--root", directory]), 1)
            self.assertIn("Release.yaml", stderr.getvalue())


if __name__ == "__main__":
    unittest.main()
