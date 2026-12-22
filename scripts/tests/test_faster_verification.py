from __future__ import annotations

import copy
import errno
import json
import os
import pathlib
import plistlib
import signal
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from types import SimpleNamespace
from unittest import mock

from support import ROOT, fixture_git_environment
import check_fixture_stability as fixtures
import dev_workflow as workflow
import workflow_evidence_reuse as reuse
import workflow_feedback as feedback
import workflow_session as session


class EvidenceLineageTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = pathlib.Path(temp.name).resolve()
        self.git("init", "-q")
        self.git("config", "user.name", "Fixture")
        self.git("config", "user.email", "fixture@example.invalid")
        self.write("Classes/Example.swift", "enum Example {}\n")
        self.write("CONTEXT.md", "Original\n")
        self.commit()
        self.before = session.inputs(self.root)

    def git(self, *args):
        return subprocess.run(["git", *args], cwd=self.root, env=fixture_git_environment(), capture_output=True, check=True).stdout

    def write(self, name, content):
        path = self.root / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(content)

    def commit(self):
        self.git("add", ".")
        self.git("commit", "-qm", "Fixture")

    def test_forecast_calls_out_nested_checkout_without_discarding_it(self):
        nested = self.root / "External/Nested"
        nested.mkdir(parents=True)
        self.git("init", "-q", str(nested))
        self.write("External/Nested/dirty.swift", "private edit")
        report = reuse.forecast(self.root)
        self.assertFalse(report["eligible"])
        self.assertIn("External/Nested/", str(report["blockers"]))
        self.assertEqual((nested / "dirty.swift").read_text(), "private edit")

    def test_isolation_clones_only_the_committed_source_and_refuses_existing_destinations(self):
        self.write("Classes/Untracked.swift", "local edit")
        with tempfile.TemporaryDirectory() as directory:
            target = pathlib.Path(directory).resolve() / "clean"
            reuse.clean_checkout(self.root, target)
            self.assertEqual(session.inputs(target)["head"], self.before["head"])
            self.assertTrue(reuse.forecast(target)["eligible"])
            self.assertFalse((target / "Classes/Untracked.swift").exists())
            with self.assertRaises(ValueError):
                reuse.clean_checkout(self.root, target)
        self.assertTrue((self.root / "Classes/Untracked.swift").exists())

    def test_clean_checkout_initializes_the_recorded_gitlink_without_network(self):
        with tempfile.TemporaryDirectory() as directory:
            dependency = pathlib.Path(directory).resolve() / "dependency"
            self.git("init", "-q", str(dependency))
            (dependency / "input").write_text("pinned")
            # Sparkle tracks an empty .gitmodules file without nested gitlinks.
            (dependency / ".gitmodules").touch()
            self.git("-C", str(dependency), "add", "input", ".gitmodules")
            self.git("-C", str(dependency), "-c", "user.name=Fixture", "-c", "user.email=test@example.com",
                     "commit", "-qm", "input")
            self.git("-c", "protocol.file.allow=always", "submodule", "add", "-q", str(dependency), "External/Pin")
            self.commit()
            alias = dependency.parent / "alias"
            alias.symlink_to(dependency.parent, target_is_directory=True)
            target = alias / "clean"
            reuse.clean_checkout(self.root, target)
            self.assertEqual((target / "External/Pin/input").read_text(), "pinned")
            (target / "External/Pin/input").write_text("different")
            self.assertFalse(reuse.forecast(target)["eligible"])

    def test_isolation_keeps_fork_remote_and_remote_tracking_base_without_local_master(self):
        self.git("branch", "-M", "topic")
        self.git("remote", "add", "origin", "https://example.invalid/owner/project.git")
        self.git("remote", "set-url", "--push", "origin", "git@example.invalid:owner/project.git")
        self.git("update-ref", "refs/remotes/origin/master", "HEAD")
        self.write("Classes/Change.swift", "enum New {}")
        self.commit()
        with tempfile.TemporaryDirectory() as directory:
            target = pathlib.Path(directory).resolve() / "isolated"
            reuse.clean_checkout(self.root, target)
            for args in (("remote", "get-url", "origin"), ("remote", "get-url", "--push", "origin"),
                         ("rev-parse", "origin/master"), ("rev-parse", "HEAD")):
                self.assertEqual(self.git(*args), self.git("-C", str(target), *args))
            self.assertNotEqual(self.git("rev-parse", "HEAD"), self.git("rev-parse", "origin/master"))
            self.assertNotIn(b"origin/topic", self.git("-C", str(target), "branch", "-r"))

    def test_checkout_explicitly_uses_origin_with_custom_clone_default(self):
        self.git("remote", "add", "origin", "https://example.invalid/owner/project.git")
        self.git("update-ref", "refs/remotes/origin/master", "HEAD")
        with tempfile.TemporaryDirectory() as directory, mock.patch.dict(os.environ, {
                "GIT_CONFIG_COUNT": "1", "GIT_CONFIG_KEY_0": "clone.defaultRemoteName", "GIT_CONFIG_VALUE_0": "local"}):
            target = pathlib.Path(directory) / "isolated"
            reuse.clean_checkout(self.root, target)
            self.assertEqual(self.git("-C", str(target), "remote"), b"origin\n")
            self.assertEqual(self.git("-C", str(target), "remote", "get-url", "origin"),
                             self.git("remote", "get-url", "origin"))

    def test_isolation_rejects_missing_remote_base_before_creating_a_directory(self):
        self.git("remote", "add", "origin", "https://example.invalid/owner/project.git")
        with tempfile.TemporaryDirectory() as directory:
            target = pathlib.Path(directory).resolve() / "new"
            with self.assertRaisesRegex(ValueError, "origin/master"):
                reuse.clean_checkout(self.root, target)
            self.assertFalse(target.exists())

    def test_unlisted_measured_source_cannot_supply_a_passing_ratchet(self):
        import check_coverage as checker
        policy = checker.CoveragePolicy("App", .95, {}, {})
        failures = checker.evaluate_coverage(policy, target_coverage=1, file_coverage={"Classes/New.swift": 1})
        self.assertIn("Coverage policy is missing Classes/New.swift", failures)

    def test_dirty_or_uninspected_checkout_cannot_be_forecast_as_clean(self):
        self.assertTrue(reuse.forecast(self.root)["eligible"])
        self.write("Classes/Example.swift", "changed")
        self.assertFalse(reuse.forecast(self.root)["eligible"])
        with mock.patch.object(reuse, "git", side_effect=OSError("unavailable")):
            self.assertFalse(reuse.forecast(self.root)["eligible"])

    def test_clean_evidence_child_accepts_only_its_committed_paths(self):
        self.write("CONTEXT.md", "New definition\n")
        self.write("docs/diagnostics/measurement.json", '{"time": 42}')
        self.commit()
        self.assertEqual(reuse.lineage(self.root, self.before, session.inputs(self.root)),
                         ["CONTEXT.md", "docs/diagnostics/measurement.json"])
        self.write("Classes/New.swift", "Untracked\n")
        with self.assertRaisesRegex(ValueError, "untracked"):
            reuse.lineage(self.root, self.before, session.inputs(self.root))

    def test_reverted_executable_edit_still_rejects_reuse(self):
        self.write("Classes/Example.swift", "enum Different {}\n")
        self.commit()
        self.write("Classes/Example.swift", "enum Example {}\n")
        self.write("CONTEXT.md", "New definition\n")
        self.commit()
        with self.assertRaisesRegex(ValueError, "Classes/Example.swift"):
            reuse.lineage(self.root, self.before, session.inputs(self.root))

    def test_dirty_source_receipt_cannot_authorize_reuse(self):
        self.write("CONTEXT.md", "Version present only during original run\n")
        dirty = session.inputs(self.root)
        self.write("CONTEXT.md", "Actually committed evidence\n")
        self.commit()
        with self.assertRaisesRegex(ValueError, "recorded commit"):
            reuse.lineage(self.root, dirty, session.inputs(self.root))

    def test_path_mode_change_does_not_qualify(self):
        (self.root / "CONTEXT.md").chmod(0o755)
        self.commit()
        with self.assertRaisesRegex(ValueError, "CONTEXT.md"):
            reuse.lineage(self.root, self.before, session.inputs(self.root))

    def test_staged_bundle_must_use_current_commit_version(self):
        self.write("CONTEXT.md", "New definition\n")
        self.commit()
        head = self.git("rev-parse", "HEAD").decode().strip()
        info = self.root / "build/GitX.app/Contents/Info.plist"
        info.parent.mkdir(parents=True)
        tag = self.git("describe", "--tags", "--always").decode().strip()
        branch = self.git("rev-parse", "--abbrev-ref", "HEAD").decode().strip()
        info.write_bytes(plistlib.dumps({"CFBundleBuildVersion": f"{tag}-{branch}", "CFBundleVersion": "0.0.2 [arm]"}))
        reuse.verify_staged_version(self.root, head)
        info.write_bytes(plistlib.dumps({"CFBundleBuildVersion": f"{tag}-{branch}", "CFBundleVersion": "0.0.1 [arm]"}))
        with self.assertRaisesRegex(ValueError, "version"):
            reuse.verify_staged_version(self.root, head)

    def test_floor_transaction_rejects_mixed_commits_and_new_membership(self):
        policy = dict(version=1, target="App", minimumLineCoverage=.96, files={"A": .98}, groups={})
        with self.assertRaisesRegex(ValueError, "membership"):
            reuse.validate_floors(policy, policy | {"files": {"A": .98, "B": .97}})
        self.write(reuse.COVERAGE_POLICY, json.dumps(policy))
        self.commit()
        source = session.inputs(self.root)
        self.write(reuse.COVERAGE_POLICY, json.dumps(policy | {"minimumLineCoverage": .97}))
        self.commit()
        self.assertEqual(reuse.lineage(self.root, source, session.inputs(self.root)), [reuse.COVERAGE_POLICY])
        self.write("CONTEXT.md", "mixed")
        self.commit()
        with self.assertRaisesRegex(ValueError, "isolated"):
            reuse.lineage(self.root, source, session.inputs(self.root))

    def test_strict_recheck_runs_the_checker_on_the_original_bundle_and_keeps_failures(self):
        result = self.root / "Results/Original.xcresult"
        log = self.root / "coverage.log"
        with mock.patch.object(reuse.subprocess, "run", side_effect=subprocess.CalledProcessError(1, "checker")) as call:
            with self.assertRaises(subprocess.CalledProcessError):
                reuse.recheck(self.root, result, log)
        self.assertEqual(call.call_args.args[0], [sys.executable, str(self.root / "scripts/check_coverage.py"), str(result)])
        self.assertTrue(call.call_args.kwargs["check"])
        self.assertTrue(log.is_file())
        with self.assertRaises(FileExistsError):
            reuse.recheck(self.root, result, log)

    def test_all_and_only_the_eight_checks_must_be_bound_once(self):
        names = {"correctness", "core", "forgekit", "address-undefined", "thread-sanitizer", "ui", "performance", "analyze"}
        steps = [{"name": n, "reusedFrom": "original"} for n in names]
        reuse.require_carried(steps)
        for bad in [steps[1:], steps + steps[:1], steps + [{"name": "static", "reusedFrom": "original"}]]:
            with self.assertRaises(ValueError):
                reuse.require_carried(bad)

    def test_original_null_directory_cannot_disappear_from_the_reuse_comparison(self):
        self.before["files"]["External/Untracked/"] = None
        self.write("CONTEXT.md", "updated")
        self.commit()
        with self.assertRaisesRegex(ValueError, "untracked"):
            reuse.lineage(self.root, self.before, session.inputs(self.root))

    def test_full_profile_proof_includes_the_eight_fresh_checks(self):
        commands = dict(workflow.full_profile(self.root))
        steps = [dict(name=name, status="passed", evidenceStatus="valid", toolchain="Xcode",
                      command=command, commandIdentity=session.command_identity(command),
                      inputsBefore=self.before, inputsAfter=self.before) for name, command in commands.items()]
        original = dict(selectedChecks=list(commands), steps=steps, inputsAfter=self.before,
                        finalCacheProducts={"products": {}, "packages": {}})
        checks = reuse.source_steps(original, commands, "Xcode")
        self.assertEqual(set(checks) - reuse.CARRIED_CHECKS, {
            "static", "interop", "debug-test-build", "release-test-build", "fixture-stability",
            "release-contracts", "version-contract", "stage-debug"})
        for bad in (steps + steps[:1], steps[:-1], [steps[0] | {"status": "failed"}, *steps[1:]]):
            with self.assertRaises(ValueError):
                reuse.source_steps(original | {"steps": bad}, commands, "Xcode")

    def test_coverage_ratchet_keeps_file_and_group_floors(self):
        original = {"version": 1, "target": "GitX", "minimumLineCoverage": .94, "files": {"file": .9},
                    "groups": {"group": {"minimumLineCoverage": .8, "files": ["file"]}}}
        candidate = copy.deepcopy(original)
        candidate["files"]["file"] += .01
        reuse.validate_floors(original, candidate)
        candidate["groups"]["group"]["minimumLineCoverage"] -= .01
        with self.assertRaisesRegex(ValueError, "lowered"):
            reuse.validate_floors(original, candidate)
        candidate = copy.deepcopy(original)
        candidate["files"].pop("file")
        with self.assertRaisesRegex(ValueError, "removed"):
            reuse.validate_floors(original, candidate)


class VerificationSchedulingTests(unittest.TestCase):
    def test_independent_checks_overlap_while_native_check_owns_its_lane(self):
        overrides = ("GITX_DERIVED_DATA", "GITX_SWIFTPM_BUILD_ROOT", "GITX_SOURCE_PACKAGE_CACHE")
        clean_environment = {key: value for key, value in workflow.os.environ.items() if key not in overrides}
        with mock.patch.dict(workflow.os.environ, clean_environment, clear=True):
            self.assertTrue(workflow.permitted_check("analyze", {"correctness"}, {"analyze", "ui"}))
            self.assertFalse(workflow.permitted_check("ui", {"correctness"}, {"ui"}))
            self.assertFalse(workflow.permitted_check("analyze", {"debug-test-build"}, {"analyze"}))
            self.assertFalse(workflow.permitted_check("performance", {"analyze"}, {"performance", "stage-debug"}))
            self.assertFalse(workflow.permitted_check("stage-debug", set(), {"performance", "stage-debug"}))
            self.assertTrue(workflow.permitted_check("stage-debug", set(), {"stage-debug"}))
            for key in overrides:
                with self.subTest(override=key), mock.patch.dict(workflow.os.environ, {key: "/a/shared/path"}):
                    self.assertFalse(workflow.permitted_check("analyze", {"correctness"}, {"analyze"}))
                    self.assertFalse(workflow.permitted_check("analyze", set(), {"analyze", "correctness"}))
                    self.assertTrue(workflow.permitted_check("analyze", set(), {"analyze"}))

    def test_empty_cache_overrides_keep_partitioned_offscreen_builds(self):
        overrides = ("GITX_DERIVED_DATA", "GITX_SWIFTPM_BUILD_ROOT", "GITX_SOURCE_PACKAGE_CACHE")
        empty = {key: value for key, value in workflow.os.environ.items() if key not in overrides} | dict.fromkeys(overrides, "")
        with mock.patch.dict(workflow.os.environ, empty, clear=True), \
                mock.patch.object(workflow.session, "cache_paths", return_value={
                    "derivedData": "/cache/DerivedData", "swiftPM": "/cache/SwiftPM",
                    "sourcePackages": "/cache/SourcePackages"}):
            self.assertTrue(workflow.permitted_check("analyze", set(), {"analyze", "correctness"}))
            environment = workflow.offscreen_environment(pathlib.Path("/checkout"), "core", "toolchain")
        self.assertEqual(environment["GITX_SOURCE_PACKAGE_CACHE"], "/cache/SourcePackages-packages")

    def test_debug_staging_requires_matching_child_provenance(self):
        receipt = pathlib.Path("artifacts/verification/child/receipt.json")
        digest = {"sha256": "debug"}
        step = {"outputs": {"build/GitX.app": digest}}
        child = {"runId": "child", "status": "passed", "invocation": {"configuration": "Debug", "preset": "build"},
                 "evidence": {"stagedApp": digest}}
        self.assertTrue(workflow.staged_debug_matches(step, child, receipt))
        self.assertFalse(workflow.staged_debug_matches(step, child | {"runId": "other"}, receipt))
        self.assertFalse(workflow.staged_debug_matches(step, child | {
            "invocation": {"configuration": "Release", "preset": "build"}}, receipt))
        self.assertFalse(workflow.staged_debug_matches(step, child | {"evidence": {"stagedApp": {}}}, receipt))

    def test_supervisor_cancels_before_launch_and_reaps_a_started_child(self):
        original = signal.getsignal(signal.SIGTERM)

        def interrupt():
            handler = signal.getsignal(signal.SIGTERM)
            self.assertNotEqual(handler, original)
            handler(signal.SIGTERM, None)

        with tempfile.TemporaryDirectory() as directory:
            root = pathlib.Path(directory)
            with mock.patch.object(session, "producer_identity", side_effect=lambda: interrupt() or {}), \
                    mock.patch.object(session.subprocess, "Popen") as spawn:
                self.assertEqual(session.supervise(["/usr/bin/true"], directory=root / "before"), 130)
                spawn.assert_not_called()
            self.assertEqual(signal.getsignal(signal.SIGTERM), original)
            spawn = session.subprocess.Popen
            children = []

            def launch(*args, **kwargs):
                child = spawn(*args, **kwargs)
                if kwargs.get("start_new_session"):
                    children.append(child)
                    interrupt()
                return child

            with mock.patch.object(session.subprocess, "Popen", side_effect=launch):
                self.assertEqual(session.supervise([sys.executable, "-c", "import time; time.sleep(30)"],
                                                   timeout=5, directory=root / "after"), 130)
            self.assertEqual(len(children), 1)
            self.assertIsNotNone(children[0].returncode)
            self.assertEqual(signal.getsignal(signal.SIGTERM), original)

    def test_successful_shared_lease_records_timing_in_the_phase_receipt(self):
        import verification_support as verification
        with tempfile.TemporaryDirectory() as directory:
            root = pathlib.Path(directory).resolve()
            phase = root / "Diagnostics" / "build"
            argv = ["workflow_session", "run", "--diagnostics", str(phase), "--xcode-build", "--", "/usr/bin/true"]
            with mock.patch.object(sys, "argv", argv), mock.patch.object(session, "Leases") as leases, \
                    mock.patch.dict(os.environ, {"GITX_SESSION_ID": "test-build"}):
                lease = leases.return_value.__enter__.return_value
                lease.wait_seconds = 2.5
                lease.descriptors.return_value = ()
                lease.environment.return_value = dict(os.environ)
                self.assertEqual(session.main(), 0)
            path = root / "receipt.json"
            session.atomic_json(path, {"steps": [], "artifacts": [], "runId": "test-build"})
            args = SimpleNamespace(path=path, name="build", status="passed", exit_code=0, duration=10,
                                   command=["build"], supervisor_argument=argv, log=None, xcresult=None)
            self.assertEqual(verification.command_receipt_step(args), 0)
            timing = json.loads(path.read_text())["steps"][0]["sharedBuildWait"]
            self.assertEqual(timing["durationSeconds"], 2.5)
            self.assertTrue(timing["startedAt"])

    def test_contended_shared_build_lease_preserves_blocked_status(self):
        with tempfile.TemporaryDirectory() as directory:
            argv = ["workflow_session", "run", "--diagnostics", directory, "--timeout", "0", "--xcode-build",
                    "--", "/usr/bin/true"]
            with mock.patch.object(sys, "argv", argv), mock.patch.object(session, "supervise") as launch, \
                    mock.patch.object(session.Leases, "__enter__",
                                      side_effect=session.ResourceBusy("/fixture", {"runId": "holding"})):
                self.assertEqual(session.main(), 75)
                launch.assert_not_called()
            blocker = json.loads((pathlib.Path(directory) / "blocker.json").read_text())
            self.assertEqual(blocker["category"], "resource-busy")
            self.assertEqual(blocker["owner"]["runId"], "holding")
            self.assertIn("startedAt", blocker["sharedBuildWait"])
            self.assertGreaterEqual(blocker["sharedBuildWait"]["durationSeconds"], 0)

    def test_interruption_during_last_admission_stops_parallel_scheduler(self):
        current = {"head": "test"}
        root = pathlib.Path("/tmp")
        payload = {"runId": "test", "inputsBefore": current}
        def prepare(*_):
            signal.getsignal(signal.SIGINT)(signal.SIGINT, None)
            return ["true"], "child", None
        with mock.patch.object(workflow, "parallel_inputs", return_value=current), \
                mock.patch.object(workflow, "prepare_check", side_effect=prepare), \
                mock.patch.object(workflow.subprocess, "Popen") as launch:
            status, _ = workflow.execute_parallel(root, root / "workflow.json",
                payload, SimpleNamespace(timeout=1, resume=None),
                [("static", ["true"])], {"toolchain": "test"}, {}, {}, None)
        self.assertEqual(status, 130)
        launch.assert_not_called()
        self.assertEqual(payload["interruption"]["notStartedChecks"], ["static"])
        self.assertEqual(payload["interruption"]["unrecordedChecks"], [])

    def test_interruption_records_started_and_unstarted_checks_without_a_snapshot(self):
        current = {"head": "candidate"}
        root = pathlib.Path("/tmp")
        for signum in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
            with self.subTest(signal=signum):
                child = mock.Mock()
                child.wait.return_value = -signal.SIGTERM
                interrupted = False

                def poll():
                    nonlocal interrupted
                    if not interrupted:
                        signal.getsignal(signum)(signum, None)
                        interrupted = True
                    return None

                child.poll.side_effect = poll
                payload = {"runId": "reader", "inputsBefore": current, "selectedChecks": ["static", "stage-debug"]}
                with mock.patch.object(workflow.subprocess, "Popen", return_value=child), \
                        mock.patch.object(workflow, "parallel_inputs", return_value=current), \
                        mock.patch.object(workflow, "record_check") as record:
                    status, _ = workflow.execute_parallel(
                        root, root / "workflow.json", payload, SimpleNamespace(timeout=2, resume=None),
                        [("static", ["true"])], {"toolchain": "test"}, {}, {}, None)
                self.assertEqual(status, 128 + signum)
                child.terminate.assert_called_once()
                child.wait.assert_called_once()
                record.assert_not_called()
                self.assertEqual(payload["interruption"]["notStartedChecks"], ["stage-debug"])
                self.assertEqual(payload["interruption"]["unrecordedChecks"][0]["name"], "static")
                self.assertEqual(payload["interruption"]["unrecordedChecks"][0]["status"], "interrupted")

    def test_parallel_children_forward_their_console_into_the_parent_relays(self):
        current = {"head": "candidate"}
        root = pathlib.Path("/tmp")
        received = {"stdout": bytearray(), "stderr": bytearray()}

        class Collect:
            def __init__(self, name):
                self.name = name

            def write(self, data):
                received[self.name].extend(data)

        def launch(command, **options):
            # The child writes through the pipes it was given, never the console.
            os.write(options["stdout"], b"check output\n")
            os.write(options["stderr"], b"check diagnostics\n")
            child = mock.Mock()
            child.poll.return_value = 0
            child.wait.return_value = 0
            return child

        with mock.patch.object(sys, "stdout", session.RelayedText(Collect("stdout"))), \
                mock.patch.object(sys, "stderr", session.RelayedText(Collect("stderr"))), \
                mock.patch.object(workflow.subprocess, "Popen", side_effect=launch), \
                mock.patch.object(workflow, "parallel_inputs", return_value=current), \
                mock.patch.object(workflow, "prepare_check", return_value=(["true"], "child", None)), \
                mock.patch.object(workflow, "record_check", return_value=(0, {})):
            status, _ = workflow.execute_parallel(
                root, root / "workflow.json", {"runId": "reader", "inputsBefore": current},
                SimpleNamespace(timeout=2, resume=None), [("static", ["true"])], {"toolchain": "test"}, {}, {}, None)
        self.assertEqual(status, 0)
        self.assertEqual(bytes(received["stdout"]), b"check output\n")
        self.assertEqual(bytes(received["stderr"]), b"check diagnostics\n")

    def test_failed_parallel_launch_closes_its_pipes_and_never_leaves_a_child(self):
        real_pipe = os.pipe
        real_start = threading.Thread.start
        for failure_point in ("second pipe", "first thread", "second thread", "spawn"):
            with self.subTest(failure_point=failure_point):
                descriptors = []
                started = []

                def pipe():
                    if failure_point == "second pipe" and descriptors:
                        raise OSError(errno.EMFILE, "fixture pipe failure")
                    pair = real_pipe()
                    descriptors.extend(pair)
                    return pair

                def start(thread):
                    if failure_point == ("second thread" if started else "first thread"):
                        raise RuntimeError("fixture thread failure")
                    real_start(thread)
                    started.append(thread)

                try:
                    with mock.patch.object(sys, "stdout", session.RelayedText(mock.Mock())), \
                            mock.patch.object(sys, "stderr", session.RelayedText(mock.Mock())), \
                            mock.patch.object(workflow.os, "pipe", side_effect=pipe), \
                            mock.patch.object(workflow.threading.Thread, "start", start), \
                            mock.patch.object(workflow.subprocess, "Popen", side_effect=OSError(errno.EIO, "fixture spawn failure")) as spawn:
                        with self.assertRaisesRegex((RuntimeError, OSError), "fixture"):
                            workflow.launch_check(["check"], {}, ROOT)

                    self.assertEqual(spawn.call_count, int(failure_point == "spawn"))
                    self.assertTrue(all(not thread.is_alive() for thread in started))
                    for descriptor in descriptors:
                        with self.assertRaises(OSError) as caught:
                            os.fstat(descriptor)
                        self.assertEqual(caught.exception.errno, errno.EBADF)
                finally:
                    for descriptor in reversed(descriptors):
                        try:
                            os.close(descriptor)
                        except OSError as error:
                            if error.errno != errno.EBADF:
                                raise
                    for thread in started:
                        thread.join(timeout=5)

    def test_parallel_check_fails_when_its_parent_cannot_spool_complete_output(self):
        for child_status in (0, 7):
            with self.subTest(child_status=child_status), tempfile.TemporaryDirectory() as directory:
                root = pathlib.Path(directory)
                receipt = root / "workflow.json"
                marker = root / "child-finished"
                scripts = root / "scripts"
                scripts.mkdir()
                (scripts / "workflow_session.py").symlink_to(ROOT / "scripts/workflow_session.py")
                current = {"head": "candidate"}
                payload = {"runId": "relay-failure", "inputsBefore": current, "executedChecks": [], "steps": []}
                real_pwrite = os.pwrite

                class Discard:
                    def write(self, data):
                        pass

                def pwrite(descriptor, data, offset):
                    if offset == 0:
                        return real_pwrite(descriptor, data[:1], offset)
                    raise OSError(errno.ENOSPC, "fixture spool failure")

                command = [sys.executable, "-c",
                           f"import os, pathlib; os.write(1,b'x'*1048576); "
                           f"pathlib.Path({str(marker)!r}).touch(); raise SystemExit({child_status})"]
                # Leave no unread sink behind the relay. Only the injected spool error
                # can truncate output, and the child must finish despite that error.
                with open(os.devnull, "wb") as sink:
                    relay = session.ConsoleRelay(root, sink.fileno())
                    with mock.patch.object(sys, "stdout", session.RelayedText(relay)), \
                            mock.patch.object(sys, "stderr", session.RelayedText(Discard())), \
                            mock.patch.object(session.os, "pwrite", side_effect=pwrite), \
                            mock.patch.object(session, "verification_artifact_root", return_value=root), \
                            mock.patch.object(workflow, "parallel_inputs", return_value=current), \
                            mock.patch.object(workflow, "prepare_check", return_value=(command, "child", None)):
                        status, _ = workflow.execute_parallel(
                            root, receipt, payload, SimpleNamespace(timeout=2, resume=None),
                            [("static", ["true"])], {"toolchain": "test"}, {}, {}, None,
                        )
                    relay.drain()
                self.assertTrue(marker.is_file(), "The forwarder stopped reading after a spool error")
                self.assertEqual(status, child_status or 74)
                step, = json.loads(receipt.read_text())["steps"]
                self.assertEqual(step["status"], "failed")
                self.assertEqual(step["childExitCode"], child_status)
                self.assertEqual(step["category"], "output-capture-failed")
                self.assertEqual(step["outputFailure"], {"stream": "stdout", "operation": "spool", "errno": errno.ENOSPC})

    def test_interruption_records_a_buffered_success_without_publishing_proof(self):
        current = {"head": "candidate"}
        root = pathlib.Path("/tmp")
        child = mock.Mock()
        child.poll.return_value = 0

        def inputs(*_):
            if child.poll.called:
                signal.getsignal(signal.SIGINT)(signal.SIGINT, None)
                raise session.ResourceBusy("/fixture", {"runId": "holder"})
            return current

        payload = {"runId": "reader", "inputsBefore": current}
        with mock.patch.object(workflow.subprocess, "Popen", return_value=child), \
                mock.patch.object(workflow, "parallel_inputs", side_effect=inputs), \
                mock.patch.object(workflow, "record_check") as record:
            status, _ = workflow.execute_parallel(
                root, root / "workflow.json", payload, SimpleNamespace(timeout=2, resume=None),
                [("static", ["true"])], {"toolchain": "test"}, {}, {}, None)
        self.assertEqual(status, 130)
        record.assert_not_called()
        self.assertEqual(payload["interruption"]["notStartedChecks"], [])
        self.assertEqual([(check["name"], check["status"]) for check in payload["interruption"]["unrecordedChecks"]],
                         [("static", "passed")])

    def test_interrupt_during_completed_snapshot_terminates_live_peer_before_waiting(self):
        current = {"head": "candidate"}
        root = pathlib.Path("/tmp")
        for snapshot_is_busy in (False, True):
            with self.subTest(snapshot_is_busy=snapshot_is_busy):
                completed, peer = mock.Mock(), mock.Mock()
                completed.poll.return_value = 0
                peer.poll.return_value = None
                peer.wait.return_value = -signal.SIGTERM

                def inputs(*_):
                    if completed.poll.called:
                        signal.getsignal(signal.SIGINT)(signal.SIGINT, None)
                        if snapshot_is_busy:
                            raise session.ResourceBusy("/fixture", {"runId": "holder"})
                    return current

                payload = {"runId": "reader", "inputsBefore": current,
                           "selectedChecks": ["static", "core", "stage-debug"]}
                with mock.patch.object(workflow.subprocess, "Popen", side_effect=[completed, peer]), \
                        mock.patch.object(workflow, "permitted_check", return_value=True), \
                        mock.patch.object(workflow, "offscreen_environment", return_value={}), \
                        mock.patch.object(workflow, "parallel_inputs", side_effect=inputs), \
                        mock.patch.object(workflow, "record_check", return_value=(0, {})) as record, \
                        mock.patch.object(workflow.time, "sleep"):
                    status, _ = workflow.execute_parallel(
                        root, root / "workflow.json", payload, SimpleNamespace(timeout=2, resume=None),
                        [("static", ["true"]), ("core", ["true"]), ("stage-debug", ["true"])],
                        {"toolchain": "test"}, {}, {}, None)
                self.assertEqual(status, 130)
                self.assertEqual(
                    [call for call in peer.mock_calls if call in (mock.call.terminate(), mock.call.wait())],
                    [mock.call.terminate(), mock.call.wait()],
                )
                self.assertEqual(record.call_count, 0 if snapshot_is_busy else 1)
                interruption = payload["interruption"]
                self.assertEqual(interruption["notStartedChecks"], ["stage-debug"])
                recorded = [(check["name"], check["status"]) for check in interruption["unrecordedChecks"]]
                expected = [("static", "passed"), ("core", "interrupted")] if snapshot_is_busy else [("core", "interrupted")]
                self.assertEqual(recorded, expected)

    def test_interruption_during_output_close_is_recorded_before_publication(self):
        with tempfile.TemporaryDirectory() as directory:
            root = pathlib.Path(directory)
            capture = mock.Mock(path=root / "command.log")
            def close():
                signal.getsignal(signal.SIGINT)(signal.SIGINT, None)
                return {"flushError": False, "closeError": False}
            capture.close.side_effect = close
            with mock.patch.object(session, "CapturedConsole", return_value=capture), \
                    mock.patch.object(session, "producer_identity", return_value={}):
                self.assertEqual(session.supervise([sys.executable, "-c", "pass"],
                    directory=root, output_log=capture.path), 130)
            self.assertEqual(json.loads((root / "diagnostic-owner.json").read_text())["category"], "interrupted")

    def test_parallel_input_snapshot_waits_for_the_shared_writer(self):
        with tempfile.TemporaryDirectory() as directory:
            root = pathlib.Path(directory).resolve()
            resource = session.shared_xcode_build_resource(root)
            with mock.patch.object(session, "inputs", return_value={"source": "stable"}) as inputs:
                with session.Leases([resource], {"runId": "writer"}, inherited={}):
                    with self.assertRaises(session.ResourceBusy):
                        workflow.parallel_inputs(root, "reader", 0)
                    inputs.assert_not_called()
                self.assertEqual(workflow.parallel_inputs(root, "reader", 0), {"source": "stable"})
                inputs.assert_called_once_with(root)

    def test_interrupt_during_a_contended_parallel_snapshot(self):
        with tempfile.TemporaryDirectory() as directory:
            root = pathlib.Path(directory).resolve()
            resource = session.shared_xcode_build_resource(root)
            with session.Leases([resource], {"runId": "other-run"}, inherited={}):
                signal_sent = threading.Event()

                def send_interrupt():
                    os.kill(os.getpid(), signal.SIGINT)
                    signal_sent.set()

                with mock.patch.object(session, "producer_identity", return_value={}), \
                        mock.patch.object(workflow.subprocess, "Popen") as launch:
                    timer = threading.Timer(.1, send_interrupt)
                    timer.start()
                    began = time.monotonic()
                    try:
                        status, _ = workflow.execute_parallel(
                            root, root / "workflow.json", {"runId": "reader"},
                            SimpleNamespace(timeout=2, wait_for_resources=2, resume=None),
                            [("static", ["true"])], {}, {}, {}, None)
                    finally:
                        timer.cancel()
                        timer.join()
                    self.assertTrue(signal_sent.is_set())
                    self.assertEqual(status, 130)
                    self.assertLess(time.monotonic() - began, 1.5)
                    launch.assert_not_called()
                with self.assertRaises(session.ResourceBusy):
                    workflow.parallel_inputs(root, "another-reader", 0)

    def test_interrupt_while_snapshot_is_blocked_preserves_the_observed_failure(self):
        current = {"head": "candidate"}
        child = mock.Mock()
        child.poll.return_value = 9

        def inputs(*_):
            if child.poll.called:
                signal.getsignal(signal.SIGINT)(signal.SIGINT, None)
                raise session.ResourceBusy("/fixture", {"runId": "other"})
            return current

        root = pathlib.Path("/tmp")
        with mock.patch.object(workflow.subprocess, "Popen", return_value=child), \
                mock.patch.object(workflow, "parallel_inputs", side_effect=inputs), \
                mock.patch.object(workflow, "record_check") as record:
            status, failure = workflow.execute_parallel(
                root, root / "workflow.json", {"runId": "reader", "inputsBefore": current},
                SimpleNamespace(timeout=2, wait_for_resources=2, resume=None),
                [("static", ["true"])], {"toolchain": "test"}, {}, {}, None)
        self.assertEqual(status, 9)
        self.assertEqual(failure["name"], "static")
        record.assert_not_called()

    def test_shared_lease_still_reports_busy_when_diagnostics_cannot_be_written(self):
        with tempfile.TemporaryDirectory() as directory:
            argv = ["workflow_session", "run", "--diagnostics", directory, "--timeout", "0", "--xcode-build",
                    "--", "/usr/bin/true"]
            with mock.patch.object(sys, "argv", argv), mock.patch.object(session, "supervise") as launch, \
                    mock.patch.object(session, "producer_identity", return_value={}), \
                    mock.patch.object(session.Leases, "__enter__",
                                      side_effect=session.ResourceBusy("/fixture", {"runId": "holder"})), \
                    mock.patch.object(session, "atomic_json", side_effect=OSError("unwritable")):
                self.assertEqual(session.main(), 75)
                launch.assert_not_called()

    def test_failure_stops_admission_and_settles_running_peer(self):
        def job(exit_code, waits):
            child = mock.Mock()
            child.poll.side_effect = [None] * waits + [exit_code] * 3
            return child

        commands = [(name, [name]) for name in ("static", "interop", "correctness")]
        static_pass, interop_failure = job(0, 1), job(9, 0)
        record = mock.Mock(side_effect=lambda *args, **kwargs: (args[-1], {"name": args[3]}))
        inputs = {"head": "candidate", "source": "same"}
        run = {"runId": "fixture", "inputsBefore": inputs}
        with mock.patch.object(workflow.subprocess, "Popen", side_effect=[static_pass, interop_failure]) as launch, \
                mock.patch.object(workflow, "record_check", record), \
                mock.patch.object(workflow, "parallel_inputs", return_value=inputs), \
                mock.patch.object(workflow.time, "sleep"):
            status, failed = workflow.execute_parallel(pathlib.Path("/tmp"), pathlib.Path("/tmp/workflow.json"), run,
                                                       SimpleNamespace(timeout=1, resume=None), commands,
                                                       {"toolchain": "fixture"}, {}, {}, None)
        self.assertEqual((status, failed), (9, {"name": "interop"}))
        self.assertEqual(launch.call_count, 2)
        self.assertEqual([call.args[3] for call in record.call_args_list], ["interop", "static"])
        static_pass.terminate.assert_not_called()


class FeedbackAndFixtureSelectionTests(unittest.TestCase):
    def test_test_file_feedback_uses_discovered_classes_and_conservative_fallback(self):
        with tempfile.TemporaryDirectory() as directory:
            root = pathlib.Path(directory)
            path = root / "GitXTests/Fixture.swift"
            path.parent.mkdir()
            path.write_text("@MainActor\nfinal class FixtureTests: XCTestCase {}\n")
            self.assertEqual(feedback.test_file_selectors(root, ["GitXTests/Fixture.swift"]), ["GitXTests/FixtureTests"])
            self.assertEqual(feedback.test_file_selectors(root, ["GitXTests/Fixture.swift", "GitXTests/Removed.swift"]), [])

    def test_focused_feedback_discovers_same_line_actor_attributes(self):
        with tempfile.TemporaryDirectory() as directory:
            root = pathlib.Path(directory)
            path = root / "GitXTests/Mixed.swift"
            path.parent.mkdir()
            path.write_text("final class A: XCTestCase {}\n@MainActor final class B: XCTestCase {}\n")
            self.assertEqual(feedback.test_file_selectors(root, ["GitXTests/Mixed.swift"]),
                             ["GitXTests/A", "GitXTests/B"])
            path.write_text("final class A: XCTestCase {}\nfinal class B: SharedTestCase {}\n")
            args = workflow.parser().parse_args(["verify", "--profile", "feedback"])
            with mock.patch.object(feedback, "changed_paths", return_value=("base", ["GitXTests/Mixed.swift"])), \
                    mock.patch.object(feedback, "contract_selectors", return_value=["GitXTests/A"]):
                commands, selection = workflow.selected_commands(args, root)
            self.assertIn("correctness", dict(commands))
            self.assertEqual(selection["testSelectors"], [])

    def test_feedback_widens_for_shared_declarations_and_swift_regex_literals(self):
        with tempfile.TemporaryDirectory() as directory:
            root = pathlib.Path(directory)
            path = root / "GitXTests/Example.swift"
            path.parent.mkdir()
            for source in (
                'enum SharedFixture { case ready }\nfinal class A: XCTestCase {}\n',
                'final class A: XCTestCase { let regex = #/"([^"]*)"/# }\n'
                'final class B: XCTestCase { func testB() { XCTAssertEqual("x", "x") } }\n',
            ):
                with self.subTest(source=source):
                    path.write_text(source)
                    self.assertEqual(feedback.test_file_selectors(root, ["GitXTests/Example.swift"]), [])

    def test_feedback_checks_shared_python_infrastructure_beyond_its_namesake(self):
        with tempfile.TemporaryDirectory() as directory:
            root = pathlib.Path(directory)
            path = root / "scripts/tests/test_workflow_records.py"
            path.parent.mkdir(parents=True)
            path.touch()
            self.assertEqual(feedback.script_test_patterns(["scripts/workflow_records.py"], root), ["test*.py"])

    def test_fixture_command_identity_ignores_interpreter_install_path(self):
        script = pathlib.Path(__file__).resolve().parents[1] / "check_fixture_stability.py"
        previous = session.command_identity(["/old/python", str(script)])
        self.assertTrue(session.command_matches({"commandIdentity": previous}, ["/new/python", str(script)]))
        self.assertFalse(session.command_matches({"commandIdentity": previous}, ["/new/python", str(script), "--group", "quit"]))

    def test_deleted_script_test_uses_broad_discovery_even_after_rename(self):
        with tempfile.TemporaryDirectory() as directory:
            root = pathlib.Path(directory)
            path = root / "scripts/tests/test_destination.py"
            path.parent.mkdir(parents=True)
            path.touch()
            self.assertEqual(feedback.script_test_patterns(["scripts/tests/test_destination.py"], root),
                             ["test_destination.py"])
            self.assertEqual(feedback.script_test_patterns(
                ["scripts/tests/test_original.py", "scripts/tests/test_destination.py"], root), ["test*.py"])

    def test_shared_fixture_changes_cover_every_relevant_plan_but_ordinary_changes_do_not(self):
        self.assertEqual(fixtures.select(["Classes/Unrelated.swift"]), {})
        shared = fixtures.select(["GitXTests/GitXTestGitFixture.swift"])
        self.assertEqual(set(shared), {"correctness", "address-undefined", "thread-sanitizer", "ui"})
        self.assertTrue(fixtures.WORKTREE <= set(shared["thread-sanitizer"]))
        self.assertEqual(set(shared["ui"]), fixtures.QUIT_UI)

    def test_fixture_pass_requires_every_selected_test(self):
        with tempfile.TemporaryDirectory() as directory:
            root = pathlib.Path(directory).resolve()
            artifacts = root / "artifacts"
            path = artifacts / "fixture/receipt.json"
            path.parent.mkdir(parents=True)
            path.write_text(json.dumps({"status": "passed", "evidence": {"status": "valid"}}))
            with mock.patch.object(fixtures.session, "verification_artifact_root", return_value=artifacts), \
                    mock.patch.object(fixtures, "observed_tests", return_value=[("GitXTests/Case/testA", "passed")]):
                with self.assertRaisesRegex(ValueError, "testB"):
                    fixtures.verify_pass(root, "fixture", ["GitXTests/Case/testA", "GitXTests/Case/testB"])

    def test_broken_prior_receipt_does_not_hide_valid_failure_selection(self):
        with tempfile.TemporaryDirectory() as directory:
            root = pathlib.Path(directory).resolve()
            artifacts = root / "artifacts"
            bad = artifacts / "bad/receipt.json"
            good = artifacts / "good/receipt.json"
            workflow = artifacts / "prior/workflow.json"
            for path, contents in ((bad, "{"), (good, "{}"), (workflow, json.dumps({"steps": [
                    {"name": "correctness", "status": "failed", "receipt": str(bad)},
                    {"name": "thread-sanitizer", "status": "failed", "receipt": str(good)},
            ]}))):
                path.parent.mkdir(parents=True)
                path.write_text(contents)
            test = next(iter(fixtures.DISCOVERY))
            with mock.patch.object(session, "verification_artifact_root", return_value=artifacts), \
                    mock.patch.object(fixtures, "observed_tests", return_value=[(test, "failed")]) as observe:
                self.assertEqual(list(fixtures.failed_tests(root, workflow)), [test])
                observe.assert_called_once_with(root, {}, good)

    def test_fixture_subruns_own_rebuilt_cache_without_replacing_carried_test_results(self):
        with tempfile.TemporaryDirectory() as directory:
            root = pathlib.Path(directory).resolve()
            artifacts = root / "artifacts"
            source = {"head": "source"}
            current = {"head": "evidence-only-descendant"}
            cache = root / "DerivedData"
            inputs_for_cache = {"derivedData": str(cache), "swiftPM": str(root / "SwiftPM"),
                                "sourcePackages": str(root / "SourcePackages")}
            selector = "GitXTests/Fixtures/testWorktree"
            preset = "correctness"

            def leaf(run_id, stamp, inputs, arguments, products):
                path = artifacts / run_id / "receipt.json"
                result = path.parent / "Results/Run.xcresult"
                result.mkdir(parents=True)
                (result / "result").write_text(run_id)
                evidence = {"status": "valid", "inputsBefore": inputs, "inputsAfter": inputs, "products": products,
                            "dependencyProducts": {}, "results": {str(result): session.tree_identity(result)}}
                session.atomic_json(path, {"runId": run_id, "finishedAt": stamp, "status": "passed", "exitCode": 0,
                                    "invocation": {"configuration": "Debug", "preset": "test:" + preset, "arguments": arguments},
                                    "buildPaths": {"derivedData": str(cache)}, "steps": [
                                        {"name": "test:" + preset, "status": "passed", "xcresult": str(result)}],
                                    "evidence": evidence})
                return path, result

            original, original_result = leaf("original", "2026-11-18T00:00:00Z", source, [preset], {"old": {}})
            manifest = artifacts / "fixtures/receipt.json"
            runs = []
            for i in session.FIXTURE_REPETITIONS:
                run_id = f"fixtures-{preset}-{i}"
                path, _ = leaf(run_id, f"2026-11-19T00:00:0{i}Z", current, [preset, "-only-testing:" + selector,
                    "OTHER_SWIFT_FLAGS=$(inherited) -Xllvm -instrprof-atomic-counter-update-all",
                    "OTHER_CFLAGS=$(inherited) -fprofile-update=atomic"],
                               {"descendant": i})
                runs.append({"runId": run_id, "preset": preset, "selectors": [selector],
                             "receiptIdentity": session.file_identity(path)})
            session.atomic_json(manifest, {"runId": "fixtures", "status": "passed", "entry": str(root / "scripts/check_fixture_stability.py"),
                                "selectedFixtures": {preset: [selector]}, "fixtureRuns": runs, "fixtureOutcome": "passed",
                                "evidence": {"status": "valid", "inputsAfter": current}})
            workflow_receipt = {"artifactProofVersion": session.ARTIFACT_PROOF_VERSION, "steps": [
                {"name": preset, "status": "passed", "receipt": str(original), "toolchain": "fixture"},
                {"name": "fixture-stability", "status": "passed", "receipt": str(manifest), "toolchain": "fixture",
                 "fixtureReceiptIdentity": session.file_identity(manifest), "evidenceStatus": "valid",
                 "inputsAfter": current, "command": ["fixture"]},
            ]}
            with mock.patch.object(session, "verification_artifact_root", return_value=artifacts), \
                    mock.patch.object(session, "cache_paths", return_value=inputs_for_cache):
                receipts = list(session.workflow_child_receipts(workflow_receipt, root))
                self.assertEqual(len(receipts), 5)
                caches = session.workflow_cache_snapshots(workflow_receipt, root)
                self.assertEqual(caches["products"], {str(cache): {"descendant": 3}})
                original_child = receipts[0][2]
                self.assertEqual(session.receipt_artifact_problems(original_child, root, caches), [])
                (original_result / "result").write_text("unverified")
                self.assertTrue(session.receipt_artifact_problems(original_child, root, caches))
                fixture = workflow_receipt["steps"][1]
                with mock.patch.object(session, "ROOT", root):
                    self.assertIsNone(workflow.check_reuse_reason("fixture-stability", fixture, current,
                                                                 ["fixture"], caches, "fixture", {}))
                    (artifacts / "fixtures-correctness-3/receipt.json").unlink()
                    self.assertIsNotNone(workflow.check_reuse_reason("fixture-stability", fixture, current,
                                                                    ["fixture"], None, "fixture", {}))
                with self.assertRaisesRegex(ValueError, "Fixture child receipt changed"):
                    session.workflow_cache_snapshots(workflow_receipt, root)

    def test_managed_package_coverage_is_durable_run_evidence(self):
        with tempfile.TemporaryDirectory() as directory:
            root = pathlib.Path(directory).resolve()
            artifacts = root / "artifacts"
            with mock.patch.object(session, "verification_artifact_root", return_value=artifacts):
                for package, filename in (("core", "GitXCoreCoverage.json"), ("forgekit", "ForgeKitCombinedCoverage.json")):
                    with self.subTest(package=package):
                        receipt = artifacts / package / "receipt.json"
                        result = receipt.parent / "Results" / filename
                        child = {"runId": package, "invocation": {"preset": f"test:{package}"}, "steps": [
                            {"name": f"coverage:{package}", "xcresult": str(result)}],
                            "evidence": {"results": {str(result): {}}}}
                        session.validate_evidence_paths(root, receipt, child, "fixture")
                        child["steps"][0]["xcresult"] = str(root / "SwiftPM" / filename)
                        with self.assertRaises(ValueError):
                            session.validate_evidence_paths(root, receipt, child, "fixture")

    def test_nested_swift_comments_keep_the_full_test_plan(self):
        with tempfile.TemporaryDirectory() as directory:
            root = pathlib.Path(directory)
            path = root / "GitXTests/Nested.swift"
            path.parent.mkdir()
            path.write_text('final class A: XCTestCase {}\n/* outer /* inner */ "\n*/\n'
                            'final class B: XCTestCase { func testB() { XCTAssertEqual("b", "b") } }\n')
            self.assertEqual(feedback.test_file_selectors(root, ["GitXTests/Nested.swift"]), [])

    def test_empty_selection_publishes_an_explicit_manifest_without_running_xcode(self):
        with tempfile.TemporaryDirectory() as directory:
            root = pathlib.Path(directory).resolve()
            artifacts = root / "artifacts"
            entry = str(root / "scripts/check_fixture_stability.py")
            environment = {"GITX_GUARDED_ENTRY": entry, "GITX_SESSION_ID": "empty"}
            with mock.patch.object(session, "ROOT", root), \
                    mock.patch.object(session, "verification_artifact_root", return_value=artifacts), \
                    mock.patch.object(session, "inputs", return_value={}), \
                    mock.patch.object(session, "producer_identity", return_value={}), \
                    mock.patch.object(fixtures, "__file__", entry), \
                    mock.patch.object(sys, "argv", [entry]), \
                    mock.patch.dict(fixtures.os.environ, environment), \
                    mock.patch.object(feedback, "changed_paths", return_value=("master", [])), \
                    mock.patch.object(fixtures.subprocess, "run") as run:
                self.assertEqual(fixtures.main(), 0)
                run.assert_not_called()
                path = artifacts / "empty/receipt.json"
                receipt = json.loads(path.read_text())
                self.assertEqual(receipt["fixtureOutcome"], "no-fixtures-selected")
                self.assertEqual(list(session.fixture_receipt_paths(root, path, receipt)), [])
                with self.assertRaisesRegex(ValueError, "outcome"):
                    list(session.fixture_receipt_paths(root, path, receipt | {"fixtureOutcome": "passed"}))

    def test_fixture_proof_requires_a_manifest_even_without_a_receipt_reference(self):
        step = {"name": "fixture-stability", "status": "passed", "evidenceStatus": "valid", "toolchain": "fixture",
                "command": ["fixture"], "inputsAfter": {}, "fixtureReceiptIdentity": {"sha256": "former"}}
        payload = {"artifactProofVersion": session.ARTIFACT_PROOF_VERSION, "steps": [step]}
        with self.assertRaisesRegex(ValueError, "Fixture manifest"):
            list(session.workflow_child_receipts(payload, pathlib.Path("/tmp")))
        self.assertIsNotNone(workflow.check_reuse_reason("fixture-stability", step, {}, ["fixture"], None, "fixture", {}))

    def test_resume_rejects_malformed_result_and_coordination_artifact_fields(self):
        with tempfile.TemporaryDirectory() as directory:
            root = pathlib.Path(directory).resolve()
            artifacts = root / "artifacts"
            run = artifacts / "result/receipt.json"
            coord = artifacts / "Coordination/result.json"
            evidence = {"status": "valid"}
            session.atomic_json(run, {"status": "passed", "runId": "result", "invocation": {"preset": "test:correctness"},
                                     "steps": [{"xcresult": ["invalid"]}], "evidence": evidence})
            session.atomic_json(coord, {"status": "passed", "evidence": evidence | {"results": {"invalid": {}}}})
            with mock.patch.object(session, "ROOT", root), \
                    mock.patch.object(session, "verification_artifact_root", return_value=artifacts):
                for path in (run, coord):
                    with self.subTest(path=path):
                        step = {"receipt": str(path), "status": "passed", "evidenceStatus": "valid", "toolchain": "fixture",
                                "inputsAfter": {}, "command": ["check"]}
                        self.assertIsNotNone(workflow.reuse_problem(step, {}, ["check"], toolchain="fixture"))

    def test_receipts_and_results_are_fenced_before_content_is_accessed(self):
        with tempfile.TemporaryDirectory() as directory:
            root = pathlib.Path(directory).resolve()
            artifacts = root / "artifacts"
            artifacts.mkdir()
            (root / "other").mkdir()
            (artifacts / "redirected").symlink_to(root / "other")
            with mock.patch.object(session, "verification_artifact_root", return_value=artifacts):
                for path in (root / "other/receipt.json", artifacts / "redirected/receipt.json"):
                    with self.subTest(path=path), self.assertRaises(ValueError):
                        session.workflow_receipt_path(root, path)
                with self.assertRaises(ValueError):
                    session.owned_result_path(root, artifacts / "producer/receipt.json",
                                              artifacts / "sibling/Results/Result.xcresult")

    def test_discovery_failure_checks_neighboring_tests_too(self):
        selected = fixtures.select([], failed=fixtures.DISCOVERY)
        self.assertEqual(set(selected), {"correctness", "address-undefined", "thread-sanitizer"})
        self.assertTrue(all(selectors == ["GitXTests/GitBinaryReliabilityTests"] for selectors in selected.values()))


if __name__ == "__main__":
    unittest.main()
