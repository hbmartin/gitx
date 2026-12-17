from __future__ import annotations

import json
import re
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

from support import ROOT


class PinnedToolsTests(unittest.TestCase):
    def test_mintfile_pins_swiftlint_and_swiftformat(self) -> None:
        entries = {
            line.strip()
            for line in (ROOT / "Mintfile").read_text().splitlines()
            if line.strip() and not line.lstrip().startswith("#")
        }

        self.assertIn("realm/SwiftLint@0.65.1", entries)
        self.assertIn("nicklockwood/SwiftFormat@0.64.8", entries)

    def test_wrapper_without_mint_runs_only_the_version_mintfile_pins(self) -> None:
        mintfile = (ROOT / "Mintfile").read_text()
        versions = {}
        for line in mintfile.splitlines():
            package, _, version = line.strip().partition("@")
            if version and not line.lstrip().startswith("#"):
                versions[package.rsplit("/", 1)[-1].lower()] = version
        self.assertEqual(set(versions), {"swiftformat", "swiftlint"})
        self.assertFalse(any(Path(folder, "mint").exists() for folder in ("/usr/bin", "/bin")))

        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "scripts").mkdir()
            shutil.copy2(ROOT / "scripts" / "run_pinned_tool.sh", root / "scripts" / "run_pinned_tool.sh")
            tools = root / "bin"
            tools.mkdir()
            for tool, version_argument in (("swiftformat", "--version"), ("swiftlint", "version")):
                fake = tools / tool
                fake.write_text(
                    f'#!/bin/bash\nif [[ "$*" == "{version_argument}" ]]; then echo "$FAKE_VERSION"; '
                    'else echo "ran $*"; fi\n'
                )
                fake.chmod(0o755)

            def run(tool: str, installed: str, pins: str) -> subprocess.CompletedProcess[str]:
                (root / "Mintfile").write_text(pins)
                return subprocess.run(
                    ["/bin/bash", str(root / "scripts" / "run_pinned_tool.sh"), tool, "--lint", "a.swift"],
                    capture_output=True,
                    text=True,
                    env={"PATH": f"{tools}:/usr/bin:/bin", "FAKE_VERSION": installed},
                )

            for tool, version in versions.items():
                with self.subTest(tool=tool):
                    result = run(tool, version, mintfile)
                    self.assertEqual((result.returncode, result.stdout), (0, "ran --lint a.swift\n"), result.stderr)
                    result = run(tool, "0.1.0", mintfile)
                    self.assertEqual(result.returncode, 1)
                    self.assertIn(f"{tool} 0.1.0 is installed, but GitX pins {version}", result.stderr)
                    # The wrapper reads the pin from Mintfile, so the two cannot drift apart.
                    moved = run(tool, "9.9.9", mintfile.replace(f"@{version}", "@9.9.9"))
                    self.assertEqual((moved.returncode, moved.stdout), (0, "ran --lint a.swift\n"), moved.stderr)

    def test_wrapper_reads_mintfile_as_mint_does_on_both_paths(self) -> None:
        # Mint ignores comments and indentation, so the wrapper must read the same pin, and it must refuse a
        # Mintfile that leaves Mint free to choose a version.
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "scripts").mkdir()
            shutil.copy2(ROOT / "scripts" / "run_pinned_tool.sh", root / "scripts" / "run_pinned_tool.sh")
            with_mint = root / "with-mint"
            without_mint = root / "without-mint"
            for folder in (with_mint, without_mint):
                folder.mkdir()
                fake = folder / "swiftformat"
                fake.write_text('#!/bin/bash\nif [[ "$*" == "--version" ]]; then echo 0.64.8; else echo "ran $*"; fi\n')
                fake.chmod(0o755)
            mint = with_mint / "mint"
            mint.write_text('#!/bin/bash\necho "mint $*"\n')
            mint.chmod(0o755)

            def run(pins: str, tools: Path) -> subprocess.CompletedProcess[str]:
                (root / "Mintfile").write_text(pins)
                return subprocess.run(
                    ["/bin/bash", str(root / "scripts" / "run_pinned_tool.sh"), "swiftformat", "--lint", "a.swift"],
                    capture_output=True,
                    text=True,
                    env={"PATH": f"{tools}:/usr/bin:/bin"},
                )

            accepted = {
                "plain": "nicklockwood/SwiftFormat@0.64.8\n",
                "inline comment": "# Formatter\nnicklockwood/SwiftFormat@0.64.8 # pinned for CI\n",
                "indented": "  nicklockwood/SwiftFormat@0.64.8\t\n",
                "other case": "NickLockwood/swiftformat@0.64.8\n",
            }
            for name, pins in accepted.items():
                with self.subTest(name, path="mint"):
                    result = run(pins, with_mint)
                    self.assertEqual((result.returncode, result.stdout), (0, "mint run --silent swiftformat --lint a.swift\n"), result.stderr)
                with self.subTest(name, path="no mint"):
                    result = run(pins, without_mint)
                    self.assertEqual((result.returncode, result.stdout), (0, "ran --lint a.swift\n"), result.stderr)

            refused = {
                "empty version and a comment": "nicklockwood/SwiftFormat@ # latest\n",
                "no version": "nicklockwood/SwiftFormat\n",
                "a branch": "nicklockwood/SwiftFormat@main\n",
                "two pins": "nicklockwood/SwiftFormat@0.64.8\nnicklockwood/SwiftFormat@0.64.6\n",
                "commented out": "# nicklockwood/SwiftFormat@0.64.8\n",
            }
            for name, pins in refused.items():
                for path, tools in (("mint", with_mint), ("no mint", without_mint)):
                    with self.subTest(name, path=path):
                        result = run(pins, tools)
                        self.assertEqual(result.returncode, 2, result.stdout + result.stderr)
                        self.assertEqual(result.stdout, "", "neither Mint nor the tool runs")
                        self.assertIn("Mintfile must pin one numeric version of nicklockwood/SwiftFormat", result.stderr)

    def test_swiftformat_rejects_older_binaries(self) -> None:
        configuration = (ROOT / ".swiftformat").read_text()

        self.assertIn("--minversion 0.64.8", configuration)

    def test_swiftformat_keeps_one_condition_per_guard(self) -> None:
        disabled = {
            rule
            for line in (ROOT / ".swiftformat").read_text().splitlines()
            if line.startswith("--disable ")
            for rule in line.removeprefix("--disable ").split(",")
        }

        self.assertIn("repeatedGuard", disabled)

    def test_swiftlint_configuration_keeps_analyzer_rules_in_ci(self) -> None:
        configuration = (ROOT / ".swiftlint.yml").read_text()

        self.assertIn("analyzer_rules:", configuration)
        self.assertIn("unused_declaration", configuration)

    def test_app_and_unit_tests_use_swift_6_complete_concurrency(self) -> None:
        project = (ROOT / "GitX.xcodeproj" / "project.pbxproj").read_text()

        self.assertNotIn("SWIFT_VERSION = 5.0", project)
        self.assertEqual(project.count("SWIFT_VERSION = 6.0"), 6)
        self.assertEqual(project.count("SWIFT_STRICT_CONCURRENCY = complete"), 6)
        self.assertEqual(project.count("SWIFT_TREAT_WARNINGS_AS_ERRORS = YES"), 6)
        self.assertEqual(project.count("SWIFT_APPROACHABLE_CONCURRENCY = YES"), 6)
        self.assertEqual(project.count("SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor"), 2)
        self.assertEqual(project.count("-enable-actor-data-race-checks"), 2)
        self.assertEqual(project.count("-Wno-error=incomplete-umbrella"), 4)
        self.assertNotIn("-Wno-error=quoted-include-in-framework-header", project)

    def test_ci_pins_the_swift_6_3_toolchain_and_documents_the_xcode_floor(self) -> None:
        build_workflow = (ROOT / ".github" / "workflows" / "BuildPR.yml").read_text()
        verify_workflow = (ROOT / ".github" / "workflows" / "Verify.yml").read_text()
        readme = (ROOT / "README.markdown").read_text()
        configuration = json.loads((ROOT / "scripts" / "verification-config.json").read_text())

        self.assertNotIn("26.2", build_workflow + verify_workflow)
        self.assertEqual(build_workflow.count("xcode: 26.6"), 1)
        self.assertEqual(build_workflow.count('xcode-version: "26.6"'), 1)
        self.assertEqual(verify_workflow.count('xcode-version: "26.6"'), 10)
        self.assertIn("Xcode 26.6 or newer is required", readme)
        self.assertEqual(configuration['minimumXcodeVersion'], '26.6')

    def test_build_workflow_uses_canonical_ui_preset(self) -> None:
        build_workflow = (ROOT / ".github" / "workflows" / "BuildPR.yml").read_text()

        self.assertIn('scripts/xcodebuild.sh --run-id "$UI_RUN_ID" test ui', build_workflow)
        self.assertNotIn("-only-testing:GitXUITests", build_workflow)

    def test_build_workflow_groups_superseded_runs_by_ref_not_run_id(self) -> None:
        build_workflow = (ROOT / ".github" / "workflows" / "BuildPR.yml").read_text()

        self.assertIn(
            "${{ github.workflow }}-${{ github.event.pull_request.number || github.ref }}",
            build_workflow,
        )
        self.assertNotIn("github.event.pull_request.number || github.run_id", build_workflow)

    def test_build_workflow_archives_unsigned_when_signing_secrets_are_unavailable(self) -> None:
        build_workflow = (ROOT / ".github" / "workflows" / "BuildPR.yml").read_text()
        build_step = build_workflow.split(
            "      - name: Build project\n", maxsplit=1
        )[1].split("      - name: Verify archived bundle identifiers\n", maxsplit=1)[0]

        self.assertIn('if [[ -z "$variableSet" ]]', build_step)
        self.assertIn("CODE_SIGNING_ALLOWED=NO", build_step)
        self.assertIn("CODE_SIGNING_REQUIRED=NO", build_step)
        self.assertIn('CODE_SIGN_IDENTITY=""', build_step)
        self.assertIn('"${signing_settings[@]}"', build_step)
        self.assertIn('scripts/xcodebuild.sh --run-id "$ARCHIVE_RUN_ID" archive', build_step)
        self.assertNotIn("-archivePath", build_step)
        guarded_branch = build_step.split('if [[ -z "$variableSet" ]]; then', maxsplit=1)[1].split(
            "          fi", maxsplit=1
        )[0]
        for setting in (
            "CODE_SIGNING_ALLOWED=NO",
            "CODE_SIGNING_REQUIRED=NO",
            'CODE_SIGN_IDENTITY=""',
        ):
            self.assertIn(setting, guarded_branch)
            self.assertNotIn(setting, build_step.split('if [[ -z "$variableSet" ]]; then', maxsplit=1)[0])

    def test_fork_tag_cannot_publish_unsigned_ci_artifacts(self) -> None:
        build_workflow = (ROOT / ".github" / "workflows" / "BuildPR.yml").read_text()
        release_job = build_workflow.split("\n  release:\n", maxsplit=1)[1]

        self.assertIn("github.repository == 'gitx/gitx'", release_job.split("\n    needs:", maxsplit=1)[0])

    def test_verify_workflow_pins_actions_and_does_not_persist_checkout_credentials(self) -> None:
        verify_workflow = (ROOT / ".github" / "workflows" / "Verify.yml").read_text()
        pinned_actions = {
            "actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1": 10,
            "maxim-lobanov/setup-xcode@ed7a3b1fda3918c0306d1b724322adc0b8cc0a90": 10,
            "actions/cache@55cc8345863c7cc4c66a329aec7e433d2d1c52a9": 4,
            "actions/upload-artifact@cf430e030ddbb5b0abf93d22962f4752f3646cd9": 9,
        }

        for action, expected_count in pinned_actions.items():
            self.assertEqual(verify_workflow.count(action), expected_count)
        self.assertEqual(verify_workflow.count("persist-credentials: false"), 10)
        for mutable_tag in [
            "actions/checkout@v7",
            "maxim-lobanov/setup-xcode@v1",
            "actions/cache@v6",
            "actions/upload-artifact@v7",
        ]:
            self.assertNotIn(mutable_tag, verify_workflow)

    def test_workflow_action_pins_name_their_release(self) -> None:
        # check_workflow_security.py requires a full commit SHA and check_action_pins.py that GitHub can find it.
        # Dependabot rewrites the comment to the most specific tag of the SHA it pins, so v7, v7.0 and v7.0.1 all
        # name a release.
        for name in ("Verify.yml", "BuildPR.yml"):
            workflow = (ROOT / ".github" / "workflows" / name).read_text()
            actions = [
                line.split("uses:", maxsplit=1)[1].strip()
                for line in workflow.splitlines()
                if line.lstrip().startswith(("uses:", "- uses:"))
            ]
            self.assertTrue(actions, name)
            for action in actions:
                with self.subTest(workflow=name, action=action):
                    _, separator, comment = action.partition(" # ")
                    self.assertTrue(separator, "the pin names its release in a comment")
                    self.assertRegex(comment, r"^v[0-9]+(\.[0-9]+){0,2}$")

    def test_static_ci_resolves_every_pinned_action(self) -> None:
        verify_workflow = (ROOT / ".github" / "workflows" / "Verify.yml").read_text()
        static_job = verify_workflow.split(
            "\n  static:\n", maxsplit=1
        )[1].split("\n  worktree-contracts:\n", maxsplit=1)[0]

        # With no paths, the resolver reads every .yml and .yaml workflow.
        self.assertIn("run: python3 scripts/check_action_pins.py\n", static_job)
        self.assertIn("GH_TOKEN: ${{ github.token }}", static_job)

    def test_performance_suite_keeps_trusted_scheduled_and_manual_execution(self) -> None:
        verify_workflow = (ROOT / ".github" / "workflows" / "Verify.yml").read_text()
        performance_job = verify_workflow.split("\n  performance:\n", maxsplit=1)[1]
        condition = next(
            line.strip()
            for line in performance_job.splitlines()
            if line.lstrip().startswith("if:")
        )

        self.assertIn("github.event_name == 'schedule'", condition)
        self.assertIn("github.event_name == 'workflow_dispatch'", condition)
        self.assertIn("runs-on: [self-hosted, macOS, ARM64]", performance_job)
        self.assertIn("test performance", performance_job)

    def test_app_build_jobs_fetch_tags_for_version_generation(self) -> None:
        build_workflow = (ROOT / ".github" / "workflows" / "BuildPR.yml").read_text()
        verify_workflow = (ROOT / ".github" / "workflows" / "Verify.yml").read_text()
        for job, following_job in (
            ("ui", "sanitizers"),
            ("sanitizers", "performance"),
        ):
            job_text = verify_workflow.split(
                f"\n  {job}:\n", maxsplit=1
            )[1].split(f"\n  {following_job}:\n", maxsplit=1)[0]
            self.assertIn("fetch-depth: 0", job_text)
            self.assertIn("fetch-tags: true", job_text)

        performance_job = verify_workflow.split("\n  performance:\n", maxsplit=1)[1]
        self.assertIn("fetch-depth: 0", performance_job)
        self.assertIn("fetch-tags: true", performance_job)

        for job, following_job in (("unit-tests", "analyzer"), ("analyzer", "ui")):
            job_text = verify_workflow.split(f"\n  {job}:\n", maxsplit=1)[1].split(
                f"\n  {following_job}:\n", maxsplit=1
            )[0]
            self.assertIn("fetch-depth: 0", job_text)
            self.assertIn("fetch-tags: true", job_text)

        build_job = build_workflow.split(
            "\n  build-gitx:\n", maxsplit=1
        )[1].split("\n  release:\n", maxsplit=1)[0]
        self.assertIn("fetch-depth: 0", build_job)
        self.assertIn("fetch-tags: true", build_job)

    def test_forgekit_hostless_ci_runs_tests_and_coverage_gate(self) -> None:
        verify_workflow = (ROOT / ".github" / "workflows" / "Verify.yml").read_text()
        forgekit_job = verify_workflow.split(
            "\n  forgekit:\n", maxsplit=1
        )[1].split("\n  static:\n", maxsplit=1)[0]

        self.assertIn("scripts/xcodebuild.sh", forgekit_job)
        self.assertIn("test forgekit", forgekit_job)
        self.assertIn("artifacts/verification/verify-forgekit-", forgekit_job)
        self.assertIn('fetch-depth: 0', forgekit_job)

    def test_all_ci_build_test_analyze_and_archive_actions_use_the_wrapper(self) -> None:
        workflows = [
            (ROOT / ".github" / "workflows" / name).read_text()
            for name in ("BuildPR.yml", "Verify.yml")
        ]

        for workflow in workflows:
            self.assertNotIn("xcodebuild test", workflow)
            self.assertNotIn("xcodebuild archive", workflow)
            self.assertNotIn("xcodebuild analyze", workflow)
            self.assertNotIn("xcodebuild build", workflow)
        self.assertIn("scripts/xcodebuild.sh", "".join(workflows))

    def test_expensive_ci_lanes_depend_on_toolchain_smoke(self) -> None:
        verify_workflow = (ROOT / ".github" / "workflows" / "Verify.yml").read_text()
        build_workflow = (ROOT / ".github" / "workflows" / "BuildPR.yml").read_text()

        self.assertIn("\n  toolchain-smoke:\n", verify_workflow)
        self.assertIn("\n  toolchain-smoke:\n", build_workflow)
        jobs = dict(re.findall(r"^  ([a-z][a-z0-9-]*):\n(.*?)(?=^  [a-z][a-z0-9-]*:|\Z)",
                               verify_workflow.split("\njobs:\n", 1)[1], re.MULTILINE | re.DOTALL))
        for name in ("core", "forgekit", "worktree-contracts", "unit-tests", "analyzer", "ui", "sanitizers", "performance"):
            with self.subTest(job=name):
                self.assertIn(name, jobs)
                self.assertRegex(jobs[name], r"(?m)^    needs: toolchain-smoke$")
        self.assertIn("needs: [unit-tests, analyzer, worktree-contracts]", jobs["unit-and-analyze"])
        self.assertIn("needs: toolchain-smoke", build_workflow)
        self.assertIn("artifacts/verification", verify_workflow + build_workflow)

    def test_static_ci_pins_apollo_cli_for_offline_codegen(self) -> None:
        verify_workflow = (ROOT / ".github" / "workflows" / "Verify.yml").read_text()
        static_job = verify_workflow.split(
            "\n  static:\n", maxsplit=1
        )[1].split("\n  worktree-contracts:\n", maxsplit=1)[0]

        self.assertIn(
            "https://github.com/apollographql/apollo-ios/releases/download/"
            "2.6.0/apollo-ios-cli.tar.gz",
            static_job,
        )
        self.assertIn(
            "b545c83f1fd606fa4e74e45bc243fbb82f31b05bc583ddf7000a287be9062f90",
            static_job,
        )
        self.assertIn('apollo-ios-cli" --version)" = "2.6.0"', static_job)
        self.assertIn("APOLLO_IOS_CLI:", static_job)
        self.assertIn("scripts/verify_static.sh", static_job)

    def test_performance_suite_rejects_pull_requests_on_self_hosted_runner(self) -> None:
        verify_workflow = (ROOT / ".github" / "workflows" / "Verify.yml").read_text()
        performance_job = verify_workflow.split("\n  performance:\n", maxsplit=1)[1]
        condition = next(
            line.strip()
            for line in performance_job.splitlines()
            if line.lstrip().startswith("if:")
        )

        self.assertNotIn("github.event_name == 'pull_request'", condition)

    def test_milestone_2_mutation_harness_is_debug_only(self) -> None:
        window_controller = (
            ROOT / "Classes" / "Controllers" / "PBGitWindowController.swift"
        ).read_text()
        pull_request_controller = (
            ROOT / "Classes" / "Controllers" / "RepositoryPullRequestUIController.swift"
        ).read_text()
        harness = (
            ROOT / "Classes" / "Controllers" / "Milestone2UITestHarness.swift"
        ).read_text()

        self.assertIn("#if DEBUG\n        private var milestone2UITestHarness", window_controller)
        suppression = window_controller.split(
            "private final var suppressesRepositoryForgeSession: Bool {", 1
        )[1].split("private func reconcileForgePresentation", 1)[0]
        self.assertIn(
            '#if DEBUG\n            ProcessInfo.processInfo.environment["GITX_M2_UITEST"] == "1"',
            suppression,
        )
        self.assertIn("#else\n            false", suppression)
        for signature, admission in (
            ("final func installRepositoryForgeOverlaySession() {", "_ = forgeCoordinator"),
            (
                "private func installRepositoryForgeOverlaySession(resolution:",
                "let session = RepositoryForgeOverlaySession(",
            ),
        ):
            implementation = window_controller.split(signature, 1)[1]
            self.assertLess(
                implementation.index("guard !suppressesRepositoryForgeSession"),
                implementation.index(admission),
            )
        self.assertIn("#if DEBUG\n        /// Environment-gated UI-test entrypoint", pull_request_controller)
        self.assertIn("#if DEBUG\n    /// Deterministic launch-only journeys", harness)
        self.assertTrue(harness.rstrip().endswith("#endif"))


if __name__ == "__main__":
    unittest.main()
