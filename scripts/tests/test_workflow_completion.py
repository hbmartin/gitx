"""Characterize verification completion before adding commit-triggered cleanup."""
from __future__ import annotations

import contextlib
import json
import os
import pathlib
import tempfile
import unittest
from unittest import mock

from support import ROOT
import dev_workflow as workflow
import workflow_session as session


class WorkflowCompletionTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = pathlib.Path(self.temporary.name).resolve()
        (self.root / "scripts").mkdir()
        (self.root / "scripts/verification-config.json").write_text('{"artifactRoot": "artifacts/verification"}')
        self.current = {"root": str(self.root), "head": "commit", "source": "source",
                        "dependencies": "dependencies", "plans": "plans"}
        self.commands = [("correctness", ["fixture-test"]), ("stage-debug", ["fixture-build"])]
        leases = mock.MagicMock()
        leases.__enter__.return_value.environment.return_value = os.environ.copy()
        leases.__enter__.return_value.descriptors.return_value = ()
        leases.__enter__.return_value.wait_seconds = 0
        for patch in (
            mock.patch.object(session, "ROOT", self.root),
            mock.patch.object(session, "inputs", return_value=self.current),
            mock.patch.object(session, "cache_paths", return_value={"toolchain": "fixture"}),
            mock.patch.object(session, "Leases", return_value=leases),
            mock.patch.object(workflow, "full_profile", return_value=self.commands),
        ):
            patch.start()
            self.addCleanup(patch.stop)

    def run_verification(self, statuses=(0, 0), checks=None):
        args = workflow.parser().parse_args(["verify", "--run-id", "fixture"] +
                                             (["--check", checks] if checks else []))
        with mock.patch.object(session, "supervise", side_effect=statuses) as execute:
            code = workflow.verify(args)
        receipt = json.loads((self.root / "artifacts/verification/fixture/workflow.json").read_text())
        return code, receipt, execute

    def test_verification_drains_relayed_output_only_after_releasing_its_leases(self):
        app = self.root / "build/GitX.app"
        app.mkdir(parents=True)
        (app / "binary").write_bytes(b"fixture")
        events = []
        entered = session.Leases.return_value.__enter__.return_value

        class Recorded:
            def __enter__(self):
                events.append("acquire")
                return entered

            def __exit__(self, *_):
                events.append("release")

        @contextlib.contextmanager
        def relayed(directory):
            events.append("relay")
            try:
                yield
            finally:
                events.append("restore")

        def check(command, **_):
            events.append("check")
            return 0

        args = workflow.parser().parse_args(["verify", "--run-id", "fixture", "--cleanup-mode", "preview"])
        with mock.patch.object(session, "Leases", side_effect=lambda *_, **__: Recorded()), \
                mock.patch.object(session, "relayed_console", side_effect=relayed, create=True), \
                mock.patch.object(session, "drain_console_relay", side_effect=lambda: events.append("drain")), \
                mock.patch.object(session, "supervise", side_effect=check), \
                mock.patch.object(workflow.cleanup, "preview", return_value={"status": "preview"}):
            self.assertEqual(workflow.verify(args), 0)
        # The relay wraps the whole leased scope, so its drain runs only after
        # every lease is released and a stalled reader holds nothing shared.
        self.assertEqual(events[0], "relay")
        self.assertEqual(events.count("check"), 2)
        first, last = events.index("acquire"), len(events) - 1 - events[::-1].index("release")
        self.assertNotIn("drain", events[first:last])
        self.assertLess(last, events.index("restore"))

    def test_full_success_records_valid_delivery_and_staged_product(self):
        app = self.root / "build/GitX.app"
        app.mkdir(parents=True)
        (app / "binary").write_bytes(b"fixture")
        code, receipt, execute = self.run_verification()
        self.assertEqual(code, 0)
        self.assertEqual(receipt["status"], "passed")
        self.assertEqual(receipt["evidenceStatus"], "valid")
        self.assertTrue(receipt["deliveryEligible"])
        self.assertEqual(receipt["scope"], "full")
        self.assertEqual(receipt["steps"][-1]["outputs"][str(app)], session.tree_identity(app))
        self.assertEqual(execute.call_count, 2)

    def test_parallel_stage_and_publication_run_under_the_same_proof_lease(self):
        app = self.root / "build/GitX.app"
        proof = session.Leases.return_value
        owned = False
        atomic_json = session.atomic_json

        def enter():
            nonlocal owned
            self.assertFalse(owned)
            owned = True
            return proof.__enter__.return_value

        def leave(*_):
            nonlocal owned
            self.assertTrue(owned)
            owned = False

        class Proof:
            __enter__ = mock.Mock(side_effect=enter)
            __exit__ = mock.Mock(side_effect=leave)

        def record(root, path, payload, args, work, selection, *_):
            self.assertFalse(owned)
            self.assertEqual(work, [("correctness", ["fixture-test"])])
            status, step = workflow.record_check(root, path, payload, "correctness", ["fixture-test"],
                                                 self.current, selection["toolchain"], None, "fake", workflow.time.monotonic(), 0)
            return status, step

        def stage(command, **kwargs):
            self.assertTrue(owned)
            self.assertEqual(command, ["fixture-build"])
            self.assertEqual(kwargs["env"]["GITX_RESOURCE_LEASES"], "proof-broker")
            app.mkdir(parents=True)
            (app / "binary").write_bytes(b"Debug")
            return 0

        def publish(path, payload):
            if payload["status"] == "passed":
                self.assertTrue(owned)
                self.assertEqual(payload["steps"][-1]["outputs"][str(app)], session.tree_identity(app))
            atomic_json(path, payload)

        args = workflow.parser().parse_args(["verify", "--jobs", "2", "--run-id", "parallel", "--cleanup-mode", "preview"])
        proof.__enter__.return_value.environment.side_effect = [os.environ.copy(), {"GITX_RESOURCE_LEASES": "proof-broker"}]
        with mock.patch.object(session, "Leases", side_effect=[proof, Proof()]), \
                mock.patch.object(workflow, "parallel_inputs", return_value=self.current), \
                mock.patch.object(workflow, "execute_parallel", side_effect=record), \
                mock.patch.object(session, "supervise", side_effect=stage), \
                mock.patch.object(session, "atomic_json", side_effect=publish), \
                mock.patch.object(workflow.cleanup, "preview", return_value={"status": "preview"}):
            self.assertEqual(workflow.verify(args), 0)
        self.assertFalse(owned)

    def test_failed_attempt_keeps_completed_checkpoint_but_never_certifies_failed_step(self):
        code, receipt, _ = self.run_verification((0, 1))
        self.assertEqual(code, 1)
        success, failure = receipt["steps"]
        self.assertEqual(success["checkpoint"]["attempt"], receipt["attemptId"])
        self.assertEqual(success["checkpoint"]["version"], 1)
        self.assertNotIn("checkpoint", failure)
        self.assertFalse(receipt["deliveryEligible"])

    def test_inventory_distinguishes_later_writer_from_current_disk_drift(self):
        cache = str(self.root / "DerivedData")
        def writer(name, at, value):
            child = {"finishedAt": at, "buildPaths": {"derivedData": cache},
                     "evidence": {"products": {"Example.app": value}}}
            return {"name": name}, self.root / name, child
        writes = [writer("suite", "2026-01-01T02:00:00Z", "new"),
                  writer("build", "2026-01-01T02:00:00+01:00", "old")]
        with mock.patch.object(session, "workflow_child_receipts", return_value=writes):
            trace = session.cache_trace({}, self.root, identity=lambda kind, path: {"Example.app": "new"})
            self.assertEqual(trace[0]["latest"], ["suite"])
            self.assertEqual(trace[0]["superseded"], ["build"])
            self.assertEqual(trace[0]["state"], "matched")
            changed = session.cache_trace({}, self.root, identity=lambda kind, path: {})
            self.assertEqual(changed[0]["state"], "changed")
            self.assertEqual(changed[0]["path"], cache)
            writes[1][2]["finishedAt"] = writes[0][2]["finishedAt"]
            self.assertEqual(session.cache_trace({}, self.root)[0]["state"], "ambiguous")

    def test_selective_resume_reruns_failed_check_and_keeps_independent_success(self):
        self.commands[:] = [("static", ["fixture-static"]), ("interop", ["fixture-interop"])]
        self.assertEqual(self.run_verification((0, 1))[0], 1)
        args = workflow.parser().parse_args(["verify", "--resume", "fixture", "--selective-resume",
                                             "--cleanup-mode", "preview"])
        with mock.patch.object(session, "supervise", return_value=0) as execute:
            self.assertEqual(workflow.verify(args), 0)
        self.assertEqual([call.args[0] for call in execute.call_args_list], [["fixture-interop"]])
        result = json.loads((self.root / "artifacts/verification/fixture/workflow.json").read_text())
        self.assertEqual(result["reusedChecks"], ["static"])
        self.assertEqual(result["attemptHistory"][0]["status"], "failed")

    def test_parallel_resume_retains_independent_results_after_an_earlier_rerun(self):
        self.commands[:] = [("static", ["fixture-static"]), ("interop", ["fixture-interop"])]
        _, receipt, _ = self.run_verification((0, 0))
        receipt["steps"][0].update(status="failed", exitCode=1)
        receipt["steps"][0].pop("checkpoint")
        receipt.update(status="failed", deliveryEligible=False)
        session.atomic_json(self.root / "artifacts/verification/fixture/workflow.json", receipt)
        args = workflow.parser().parse_args(["verify", "--resume", "fixture", "--selective-resume",
                                             "--jobs", "2", "--cleanup-mode", "preview"])
        process = mock.Mock()
        process.poll.return_value = 0
        with mock.patch.object(workflow, "launch_check", return_value=(process, ())) as launch:
            self.assertEqual(workflow.verify(args), 0)
        self.assertEqual(launch.call_count, 1)
        self.assertEqual(launch.call_args.args[0][-1], "fixture-static")
        result = json.loads((self.root / "artifacts/verification/fixture/workflow.json").read_text())
        self.assertEqual(result["reusedChecks"], ["interop"])

    def test_recovery_honors_the_final_writer_after_a_failed_peer(self):
        self.commands[:] = [("build", ["fixture-build"]), ("test", ["fixture-test"]), ("late", ["fixture-late"])]
        _, prior, _ = self.run_verification((0, 0, 1))
        cache = str(self.root / "product")
        writes = {("products", cache): [(1, {"app": "before"}, "build", "build.json"),
                                       (2, {"app": "after"}, "test", "test.json")]}
        with mock.patch.object(session, "cache_writers", return_value=writes), \
                mock.patch.object(session, "product_identity", return_value={"app": "after"}):
            plan = workflow.recovery_plan(prior, self.root, dict(self.commands), self.current, "not-required")
            self.assertEqual(plan.snapshots["products"][cache], {"app": "after"})
            self.assertEqual(plan.rejected, {})
            writes["products", cache].append((2, {"app": "conflict"}, "late", "late.json"))
            plan = workflow.recovery_plan(prior, self.root, dict(self.commands), self.current, "not-required")
            self.assertEqual(set(plan.rejected), {"build", "test", "late"})

    def test_missing_receipt_or_changed_signing_invalidates_checkpoint(self):
        self.commands[:] = [("static", ["fixture-static"]), ("interop", ["fixture-interop"])]
        _, prior, _ = self.run_verification((0, 1))
        with mock.patch.object(session, "signing_context", return_value="new"):
            plan = workflow.recovery_plan(prior, self.root, dict(self.commands), self.current, "not-required")
            self.assertIn("static", plan.rejected)
        prior["steps"][0]["receipt"] = str(self.root / "artifacts/verification/missing/receipt.json")
        plan = workflow.recovery_plan(prior, self.root, dict(self.commands), self.current, "not-required")
        self.assertIn("static", plan.rejected)

    def test_invalidated_checkpoint_cannot_authorize_a_resume(self):
        self.commands[:] = [("static", ["fixture-static"]), ("interop", ["fixture-interop"])]
        _, prior, _ = self.run_verification((0, 1))
        prior["steps"][0]["checkpoint"]["inputs"]["head"] = "other"
        session.atomic_json(self.root / "artifacts/verification/fixture/workflow.json", prior)
        args = workflow.parser().parse_args(["verify", "--resume", "fixture", "--selective-resume",
                                             "--cleanup-mode", "preview"])
        with mock.patch.object(session, "supervise", return_value=0) as execute:
            self.assertEqual(workflow.verify(args), 0)
        self.assertEqual(execute.call_count, 2)

    def test_selective_resume_is_unavailable_to_partial_or_different_profiles(self):
        with self.assertRaises(ValueError):
            workflow.verify(workflow.parser().parse_args(["verify", "--selective-resume"]))
        with self.assertRaises(ValueError):
            workflow.verify(workflow.parser().parse_args(["verify", "--check", "correctness", "--resume", "fixture",
                                                         "--selective-resume"]))

    def test_only_the_damaged_partition_and_its_shared_writers_are_invalidated(self):
        snapshots = {"products": {"/one": {"binary": 1}, "/two": {"binary": 2}}, "packages": {}}
        owners = {("products", "/one"): {"build", "test"}, ("products", "/two"): {"independent"}}
        problems = workflow.partition_problems(snapshots, owners, lambda _, path: {"binary": 2})
        self.assertEqual(set(problems), {"build", "test"})
        self.assertIn("/one", problems["test"])
        snapshots["packages"]["/two/nested"] = {}
        owners["packages", "/two/nested"] = {"nested"}
        problems = workflow.partition_problems(snapshots, owners, lambda kind, path: snapshots[kind][path])
        self.assertEqual(set(problems), {"independent", "nested"})

    def test_partial_exit_without_child_inputs_never_authorizes_reuse_or_delivery(self):
        child = {"status": "passed", "steps": [], "evidence": {"status": "valid"}}
        path = self.root / "artifacts/verification/short/receipt.json"
        session.atomic_json(path, child)
        command = ["fixture-test"]
        step = dict(name="correctness", status="passed", exitCode=0, evidenceStatus="valid",
                    receipt=str(path), command=command, commandIdentity=session.command_identity(command),
                    inputsBefore=self.current, inputsAfter=self.current, toolchain="fixture", outputs={},
                    finishedAt="2026-01-01T00:00:00Z")
        step["checkpoint"] = session.check_checkpoint(self.root, step, "attempt", child)
        with self.assertRaisesRegex(ValueError, "inputs disagree"):
            session.validate_checkpoint(self.root, step, child, partial=True)
        with self.assertRaisesRegex(ValueError, "inputs disagree"):
            session.validate_checkpoint(self.root, step, child)
        self.assertEqual(workflow.reuse_problem(step, self.current, command, toolchain="fixture"), "invalid-checkpoint")
        child["evidence"]["inputsBefore"] = self.current
        session.atomic_json(path, child)
        step["checkpoint"] = session.check_checkpoint(self.root, step, "attempt", child)
        with self.assertRaisesRegex(ValueError, "inputs disagree"):
            session.validate_checkpoint(self.root, step, child, partial=True)

    def test_checkpoint_readers_do_not_inherit_the_auditors_signing_environment(self):
        _, report, _ = self.run_verification((0,), "correctness")
        with mock.patch.object(session, "signing_context", return_value="different"):
            self.assertEqual(list(session.workflow_child_receipts(report, self.root)), [])
            self.assertIsNotNone(workflow.reuse_problem(report["steps"][0], self.current, ["fixture-test"],
                                                        toolchain="not-required"))

    def test_malformed_staging_output_cannot_be_read_as_a_bundle(self):
        for broken in (None, [], "app"):
            self.assertFalse(workflow.staged_debug_matches({"outputs": broken}, {}, self.root / "receipt.json"))

    def test_malformed_history_publishes_an_invalid_verdict(self):
        _, report, _ = self.run_verification((0,), "correctness")
        path = self.root / "artifacts/verification/fixture/workflow.json"
        for field, value in (("resumeHistory", None), ("attemptHistory", [None]), ("steps", [None])):
            session.atomic_json(path, report | {"deliveryEligible": True, field: value})
            args = workflow.parser().parse_args(["verify", "--resume", "fixture", "--check", "correctness"])
            with mock.patch.object(session, "supervise") as run:
                self.assertEqual(workflow.verify(args), 76)
            run.assert_not_called()
            self.assertFalse(json.loads(path.read_text())["deliveryEligible"])

    def test_partial_xcode_command_rejects_a_truncated_success_receipt(self):
        self.commands[:] = [("analyze", [str(self.root / "scripts/xcodebuild.sh"), "analyze"])]
        def incomplete(command, **kwargs):
            child_id = command[command.index("--run-id") + 1]
            session.atomic_json(self.root / "artifacts/verification" / child_id / "receipt.json",
                                {"status": "passed", "steps": [], "evidence": {"status": "valid"}})
            return 0
        with mock.patch.object(session, "entry_resources", return_value=([], {"toolchain": "fixture"})):
            code, report, _ = self.run_verification(incomplete, "analyze")
        self.assertEqual(code, 76)
        self.assertEqual(report["status"], "invalid")
        self.assertFalse(report["deliveryEligible"])

    def test_truncated_prior_json_is_retained_before_publishing_invalid(self):
        path = self.root / "artifacts/verification/fixture/workflow.json"
        path.parent.mkdir(parents=True)
        raw = b'{"status":"passed","deliveryEligible":true,'
        path.write_bytes(raw)
        with mock.patch.object(session, "supervise") as execute:
            self.assertEqual(workflow.main(["verify", "--resume", "fixture"]), 76)
        execute.assert_not_called()
        report = json.loads(path.read_text())
        self.assertFalse(report["deliveryEligible"])
        self.assertEqual(pathlib.Path(report["originalReceipt"]).read_bytes(), raw)

    def test_cache_replacement_after_planning_invalidates_transitive_writers(self):
        owners = {("products", "/two"): {"middle", "last"}, ("products", "/one"): {"first", "middle"}}
        snapshots = {"products": {"/one": {"app": 1}, "/two": {"app": 2}}}
        plan = workflow.Recovery(snapshots, {}, owners)
        with mock.patch.object(session, "product_identity", side_effect=lambda path: snapshots["products"][path]):
            self.assertIsNone(plan.rejection("first"))
        with mock.patch.object(session, "product_identity", return_value={"app": "new fixture build"}):
            self.assertIn("changed-products", plan.rejection("first"))
        self.assertEqual(set(plan.rejected), {"first", "middle", "last"})

    def test_interrupt_while_loading_a_resume_never_overwrites_the_prior_receipt(self):
        self.run_verification((0,), "correctness")
        path = self.root / "artifacts/verification/fixture/workflow.json"
        original = path.read_bytes()
        read = pathlib.Path.read_bytes

        def interrupt(target):
            if target == path:
                raise KeyboardInterrupt
            return read(target)

        args = workflow.parser().parse_args(["verify", "--resume", "fixture", "--check", "correctness"])
        with mock.patch.object(pathlib.Path, "read_bytes", interrupt):
            self.assertEqual(workflow.verify(args), 130)
        self.assertEqual(path.read_bytes(), original)
        with mock.patch.object(session, "supervise") as run:
            self.assertEqual(workflow.verify(args), 0)
            run.assert_not_called()

    def test_unfinished_checks_resolve_only_available_receipts_and_preserve_exit_kind(self):
        base = self.root / "artifacts/verification"
        for code, expected in ((75, "blocked"), (129, "interrupted"), (0, "interrupted"), (65, "failed")):
            for source in ("missing", "coordination", "native"):
                with self.subTest(code=code, source=source):
                    run_id = f"child-{code}-{source}"
                    entry = {"name": "correctness", "runId": run_id, "exitCode": code}
                    run = {"pendingChecks": {"correctness": entry}}
                    path = base / "Coordination" / (run_id + ".json")
                    if source != "missing":
                        session.atomic_json(path, {"runId": run_id})
                    if source == "native":
                        path = base / run_id / "receipt.json"
                        session.atomic_json(path, {"runId": run_id})
                    workflow.retain_unfinished(run)
                    step, = run["steps"]
                    self.assertEqual(step["status"], expected)
                    self.assertEqual(step["evidenceStatus"], "invalid")
                    self.assertEqual(step.get("receipt"), str(path) if source != "missing" else None)
                    run["artifactProofVersion"] = session.ARTIFACT_PROOF_VERSION
                    receipts = list(session.workflow_child_receipts(run, self.root))
                    self.assertEqual([child for _, child, _ in receipts], [path] if source != "missing" else [])
                    reason = workflow.check_reuse_reason("fixture-stability", None, {}, [], None, None,
                                                        {"correctness": step})
                    self.assertEqual(reason == "check-fixtures-after-native-failure", expected == "failed")

    def test_interrupted_exit_survives_another_resume_before_that_check(self):
        self.commands[:] = [("static", ["static"]), ("interop", ["interop"])]
        _, prior, _ = self.run_verification()
        prior["status"] = "interrupted"
        prior["interruption"] = {"unrecordedChecks": [{"name": "interop", "runId": "previous-interop",
                                                      "status": "failed", "exitCode": 9}]}
        prior["steps"][0]["status"] = "failed"
        path = self.root / "artifacts/verification/fixture/workflow.json"
        session.atomic_json(path, prior)
        args = workflow.parser().parse_args(["verify", "--resume", "fixture", "--cleanup-mode", "preview"])
        with mock.patch.object(session, "supervise", return_value=8):
            self.assertEqual(workflow.verify(args), 8)
        with mock.patch.object(session, "supervise", return_value=0) as execute:
            self.assertEqual(workflow.verify(args), 0)
        self.assertEqual([call.args[0] for call in execute.call_args_list], [["static"], ["interop"]])

    def test_failed_parallel_exit_without_snapshot_invalidates_older_pass(self):
        self.commands[:] = [("static", ["static"])]
        _, prior, _ = self.run_verification((0,))
        path = self.root / "artifacts/verification/fixture/workflow.json"
        process = mock.Mock()
        process.poll.return_value = 9
        args = workflow.parser().parse_args(["verify", "--resume", "fixture", "--jobs", "2"])
        with mock.patch.object(workflow, "launch_check", return_value=(process, ())), \
                mock.patch.object(workflow, "check_reuse_reason", return_value="forced-rerun"), \
                mock.patch.object(workflow, "parallel_inputs", side_effect=[
                    self.current, self.current, session.ResourceBusy("cache", {"runId": "other"})]):
            self.assertEqual(workflow.verify(args), 9)
        failed = json.loads(path.read_text())
        self.assertEqual(failed["pendingChecks"]["static"]["exitCode"], 9)
        self.assertFalse(any(step["status"] == "passed" for step in failed["steps"]))
        with mock.patch.object(session, "supervise", return_value=0) as execute:
            self.assertEqual(workflow.main(["verify", "--resume", "fixture", "--cleanup-mode", "preview"]), 0)
        execute.assert_called_once()

    def test_partial_success_is_not_delivery_eligible(self):
        code, receipt, execute = self.run_verification((0,), "correctness")
        self.assertEqual(code, 0)
        self.assertEqual(receipt["status"], "passed")
        self.assertFalse(receipt["deliveryEligible"])
        self.assertEqual(receipt["scope"], "partial")
        self.assertEqual(execute.call_count, 1)

    def test_resume_records_why_matching_checks_are_reused_without_execution(self):
        app = self.root / "build/GitX.app"
        app.mkdir(parents=True)
        (app / "binary").write_bytes(b"fixture")
        self.assertEqual(self.run_verification()[0], 0)
        args = workflow.parser().parse_args(["verify", "--resume", "fixture", "--cleanup-mode", "preview"])
        with mock.patch.object(session, "supervise") as execute:
            self.assertEqual(workflow.verify(args), 0)
        execute.assert_not_called()
        receipt = json.loads((self.root / "artifacts/verification/fixture/workflow.json").read_text())
        self.assertEqual(receipt["reusedChecks"], ["correctness", "stage-debug"])
        self.assertEqual(receipt["attemptHistory"][0]["executedChecks"], ["correctness", "stage-debug"])
        self.assertNotEqual(receipt["attemptId"], receipt["attemptHistory"][0]["attemptId"])
        self.assertEqual(receipt["attemptHistory"][0]["steps"][0]["lastAttempt"]["action"], "executed")
        for step in receipt["steps"]:
            self.assertEqual(step["lastAttempt"], {"action": "reused", "reason": "matching-passed-evidence"})

    def test_feedback_reports_selected_and_executed_checks_without_delivery(self):
        args = workflow.parser().parse_args(["verify", "--profile", "feedback", "--run-id", "fixture"])
        with mock.patch.object(workflow.feedback, "changed_paths", return_value=("base", ["Classes/View.swift"])), \
                mock.patch.object(session, "supervise", return_value=0):
            self.assertEqual(workflow.verify(args), 0)
        receipt = json.loads((self.root / "artifacts/verification/fixture/workflow.json").read_text())
        self.assertFalse(receipt["deliveryEligible"])
        self.assertEqual(receipt["scope"], "partial")
        self.assertEqual(receipt["selectedChecks"], ["correctness"])
        self.assertEqual(receipt["executedChecks"], ["correctness"])
        self.assertEqual(receipt["reusedChecks"], [])
        self.assertGreaterEqual(receipt["steps"][0]["durationSeconds"], 0)

    def test_failed_check_preserves_failure_and_stops_before_staging(self):
        code, receipt, execute = self.run_verification((9,))
        self.assertEqual(code, 9)
        self.assertEqual(receipt["status"], "failed")
        self.assertEqual(receipt["steps"][0]["exitCode"], 9)
        self.assertEqual(execute.call_count, 1)
        self.assertGreaterEqual(receipt["finishedAt"], receipt["firstFailureAt"])

    def test_commit_during_verification_invalidates_success(self):
        def statuses():
            self.current = self.current | {"head": "new-commit"}
            yield 0
        with mock.patch.object(session, "inputs", side_effect=lambda root: self.current):
            code, receipt, execute = self.run_verification(statuses())
        self.assertEqual(code, 76)
        self.assertEqual(receipt["steps"][0]["evidenceStatus"], "invalid")
        self.assertEqual(execute.call_count, 1)

    def test_cleanup_preview_interface_exists(self):
        args = workflow.parser().parse_args(["cleanup", "preview"])
        self.assertEqual(args.action, "preview")

    def test_cleanup_failure_does_not_change_successful_verification(self):
        app = self.root / "build/GitX.app"
        app.mkdir(parents=True)
        (app / "binary").write_bytes(b"fixture")
        with mock.patch.object(workflow.cleanup, "run_cleanup", side_effect=OSError("cleanup failed")):
            code, receipt, _ = self.run_verification()
        self.assertEqual(code, 0)
        self.assertEqual(receipt["status"], "passed")
        self.assertTrue(receipt["deliveryEligible"])

    def test_preview_mode_runs_after_verification_is_published_and_leases_are_released(self):
        app = self.root / "build/GitX.app"
        app.mkdir(parents=True)
        (app / "binary").write_bytes(b"fixture")
        args = workflow.parser().parse_args(["verify", "--run-id", "fixture", "--cleanup-mode", "preview"])
        lease = session.Leases.return_value
        def preview(root):
            value = json.loads((self.root / "artifacts/verification/fixture/workflow.json").read_text())
            self.assertEqual(value["status"], "passed")
            lease.__exit__.assert_called_once()
            return {"status": "preview"}
        with mock.patch.object(session, "supervise", return_value=0), \
                mock.patch.object(workflow.cleanup, "preview", side_effect=preview) as inspect, \
                mock.patch.object(workflow.cleanup, "run_cleanup") as remove:
            self.assertEqual(workflow.verify(args), 0)
        inspect.assert_called_once()
        remove.assert_not_called()

    def test_changed_immutable_result_invalidates_an_otherwise_successful_workflow(self):
        artifact = self.root / "artifacts/verification"
        result = artifact / "first/Results.xcresult"
        result.mkdir(parents=True)
        (result / "data").write_text("original")
        child = artifact / "first/receipt.json"
        child.write_text(json.dumps({"evidence": {"status": "valid", "results": {str(result): session.tree_identity(result)}}}))
        def execute(command, **kwargs):
            if command == ["fixture-test"]:
                child_id = kwargs["env"]["GITX_SESSION_ID"]
                path = artifact / child_id / "receipt.json"
                path.parent.mkdir()
                path.write_bytes(child.read_bytes())
            else:
                (result / "data").write_text("tampered")
            return 0
        args = workflow.parser().parse_args(["verify", "--run-id", "fixture"])
        with mock.patch.object(session, "supervise", side_effect=execute), mock.patch.object(workflow.cleanup, "run_cleanup") as prune:
            self.assertEqual(workflow.verify(args), 76)
        prune.assert_not_called()
        self.assertFalse(json.loads((artifact / "fixture/workflow.json").read_text())["deliveryEligible"])

    def test_partial_verification_does_not_invoke_cleanup(self):
        with mock.patch.object(workflow.cleanup, "run_cleanup") as prune:
            self.run_verification((0,), "correctness")
        prune.assert_not_called()


if __name__ == "__main__":
    unittest.main()
