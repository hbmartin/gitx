import json
import tempfile
import unittest
from pathlib import Path

from support import ROOT
import dev_workflow as workflow
import workflow_session as session


class WorkflowTimingTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name).resolve()
        (self.root / "scripts").mkdir()
        config = "scripts/verification-config.json"
        (self.root / config).write_bytes((ROOT / config).read_bytes())
        self.path = self.root / "artifacts/verification/run/workflow.json"
        self.path.parent.mkdir(parents=True)
        self.clock = "2026-01-01T00:00:"
        self.steps = [dict(name=name, status="passed", startedAt=self.clock + start + "Z",
                           finishedAt=self.clock + end + "Z", durationSeconds=10)
                      for name, start, end in (("static", "00", "10"), ("interop", "04", "14"))]
        self.run = dict(runId="run", startedAt=self.clock + "00Z", finishedAt=self.clock + "18Z",
                        status="failed", executedChecks=["static", "interop"], steps=self.steps)
        self.path.write_text(json.dumps(self.run))

    def test_current_reader_exposes_selected_steps_and_rejects_unowned_children(self):
        self.assertEqual(session.active_workflow_steps(self.run | {"selectedChecks": ["interop"]}), self.steps[1:])
        with self.assertRaises(ValueError):
            session.workflow_receipt_path(self.root, self.root / "other/receipt.json")
        self.assertEqual(len(workflow.full_profile(ROOT)), 16)

    def test_overlap_and_unknown_child_are_read_only(self):
        import workflow_timing as timing
        self.steps[0]["receipt"] = str(self.root / "other/receipt.json")
        self.path.write_text(json.dumps(self.run))
        before = self.path.read_bytes()
        report = timing.report(self.root, self.path)
        self.assertEqual(report["wallSeconds"], 18)
        attempt = report["attempts"][0]
        self.assertEqual(attempt["busySeconds"], 14)
        self.assertEqual(attempt["overlapSeconds"], 6)
        self.assertEqual(attempt["checks"][0]["childStatus"], "unknown")
        self.assertEqual(self.path.read_bytes(), before)
        self.assertFalse(report["deliveryEligible"])

    def test_resume_keeps_prior_failure_and_omits_reused_time(self):
        import workflow_timing as timing
        snapshot = timing.snapshot(self.run)
        self.run.update(attemptHistory=[snapshot], status="passed", executedChecks=[], reusedChecks=["static", "interop"])
        self.path.write_text(json.dumps(self.run))
        report = timing.report(self.root, self.path)
        self.assertEqual([a["status"] for a in report["attempts"]], ["failed", "passed"])
        self.assertEqual(report["attempts"][-1]["busySeconds"], 0)
        self.assertEqual(report["attempts"][0]["busySeconds"], 14)

    def test_bad_time_cannot_become_a_zero_second_speedup(self):
        import workflow_timing as timing
        self.steps[1]["startedAt"] = "not a date"
        self.path.write_text(json.dumps(self.run))
        result = timing.report(self.root, self.path)
        self.assertIsNone(result["attempts"][0]["busySeconds"])
        self.assertIsNone(timing.samples([2, 1, 4])["p95"])
        self.assertEqual(timing.samples(range(1, 21))["p95"], 19)

    def test_running_and_unrecorded_intervals_are_not_zero_work(self):
        import workflow_timing as timing
        for state in ("running", "interrupted", "cancelled"):
            result = timing.attempt(self.root, self.run | {"status": state}, False)
            self.assertIsNone(result["busySeconds"])
            self.assertIsNone(result["overlapSeconds"])
        result = timing.attempt(self.root, self.run | {"pendingChecks": {"other": {"name": "other"}}}, False)
        self.assertIsNone(result["busySeconds"])

    def test_lease_time_is_not_execution_and_whitespace_can_use_monotonic_duration(self):
        import workflow_timing as timing
        self.steps[1].update(resourceWaitSeconds=6)
        report = timing.attempt(self.root, self.run, False)
        self.assertEqual((report["busySeconds"], report["overlapSeconds"]), (14, 0))
        self.steps[0].update(name="whitespace", startedAt=None)
        self.run["executedChecks"][0] = "whitespace"
        self.assertEqual(timing.attempt(self.root, self.run, False)["busySeconds"], 14)

    def test_pending_snapshot_does_not_extend_the_measured_command(self):
        from unittest import mock
        run = {"executedChecks": [], "steps": []}
        with mock.patch.object(workflow.time, "monotonic", side_effect=[10, 30, 330]), \
                mock.patch.object(workflow.records, "now", side_effect=["start", "exit", "publication"]):
            start = workflow.admit_check(self.path, run, "whitespace", "child")
            workflow.observed_exit(run, "whitespace", start, 0)
            _, step = workflow.record_check(self.root, self.path, run, "whitespace", ["echo"], {}, "fixture",
                                            "requested", "child", start, 0, after={})
        self.assertEqual((step["startedAt"], step["finishedAt"], step["durationSeconds"]), ("start", "exit", 20))

    def child(self, name, **fields):
        path = self.path.parent.parent / name / "receipt.json"
        session.atomic_json(path, dict(runId=name, status="passed", **fields))
        return str(path)

    def test_missing_bundle_keeps_available_phases_and_toolchain(self):
        import workflow_timing as timing
        path = self.child("suite", toolchain="Xcode", steps=[dict(name="test", xcresult="missing.xcresult")])
        report = timing.child_data(self.root, {"receipt": path}, True)
        self.assertEqual(report["childStatus"], "passed")
        self.assertEqual(report["toolchain"], "Xcode")
        self.assertEqual(report["phases"][0]["name"], "test")
        self.assertEqual(report["phases"][0]["testEvidence"], "unavailable")

    def test_fixture_repetitions_are_visible_individually(self):
        import workflow_timing as timing
        runs = []
        for index in range(1, 4):
            name = f"fixture-correctness-{index}"
            self.child(name, steps=[dict(name="phase", durationSeconds=index)])
            runs.append({"runId": name, "preset": "correctness"})
        parent = self.child("fixture", fixtureOutcome="passed", fixtureRuns=runs)
        report = timing.child_data(self.root, {"name": "fixture-stability", "receipt": parent}, True)
        self.assertEqual([r["phases"][0]["seconds"] for r in report["repetitions"]], [1, 2, 3])
        self.assertEqual(report["fixtureOutcome"], "passed")

    def test_ownership_retains_history_and_reports_missing_and_relocated_children(self):
        from unittest import mock
        import workflow_timing as timing
        cache = str(self.root / "DerivedData")
        paths = {"derivedData": cache, "swiftPM": str(self.root / "SwiftPM"),
                 "sourcePackages": str(self.root / "Packages")}
        def build(name, where, time):
            return self.child(name, invocation={"preset": "build"}, buildPaths={"derivedData": where},
                              finishedAt=self.clock + time + "Z", evidence={"products": {}})
        old = build("early", cache, "01")
        current = build("current", cache, "03")
        other = build("override", str(self.root / "other"), "02")
        missing = str(self.path.parent.parent / "expired/receipt.json")
        prior = {"steps": [{"name": "early", "receipt": old}], "status": "failed"}
        self.run.update(attemptHistory=[prior], steps=[{"name": name, "receipt": path} for name, path in (
            ("current", current), ("override", other), ("expired", missing))])
        self.path.write_text(json.dumps(self.run))
        with mock.patch.object(session, "cache_paths", return_value=paths), \
                mock.patch.object(session, "product_identity", return_value={}) as inspected:
            rows = timing.report(self.root, self.path, ownership=True)["currentOwnership"]
            inspected.assert_called_once_with(cache)
        valid = next(row for row in rows if row.get("path") == cache)
        self.assertEqual({w["check"] for w in valid["writers"]}, {"current", "early"})
        self.assertEqual(valid["latest"], ["current"])
        self.assertIn("configured", next(row["reason"] for row in rows if row.get("check") == "override"))
        self.assertIn(missing, str(rows))

    def test_interrupted_writers_and_failed_fixture_repetitions_remain_observable(self):
        from unittest import mock
        import workflow_timing as timing
        paths = {k: str(self.root / k) for k in ("derivedData", "swiftPM", "sourcePackages")}
        path = self.child("fixture-correctness-1", invocation={"preset": "test:correctness"},
                          finishedAt=self.clock + "01Z", buildPaths=paths, evidence={"products": {}})
        dead = self.child("killed", invocation={"preset": "build"}, buildPaths=paths, evidence={})
        session.atomic_json(Path(dead), json.loads(Path(dead).read_text()) | {"status": "running"})
        self.run.update(steps=[{"name": "fixture-stability", "status": "failed", "runId": "fixture"}],
                        executedChecks=["fixture-stability"],
                        interruption={"unrecordedChecks": [{"name": "build", "runId": "killed", "status": "interrupted"}]})
        self.path.write_text(json.dumps(self.run))
        with mock.patch.object(session, "cache_paths", return_value=paths):
            report = timing.report(self.root, self.path, ownership=True)
        rows = report["currentOwnership"]
        row = next(row for row in rows if row.get("path") == paths["derivedData"])
        self.assertEqual(row["state"], "uncertain")
        self.assertFalse(row.get("latest"))
        self.assertIn(path, str(row["writers"]))
        self.assertIn("killed", str(row["writers"]))
        self.assertFalse(any(row.get("kind") == "packages" for row in rows))
        self.assertEqual(len(report["attempts"][0]["checks"][0]["repetitions"]), 1)

    def test_bad_native_receipt_keeps_coordination_paths_and_other_writers(self):
        import workflow_timing as timing
        native = Path(self.child("killed"))
        native.write_text("{")
        wrapper = self.path.parent.parent / "Coordination/killed.json"
        session.atomic_json(wrapper, {"status": "running", "runId": "killed", "paths": {"derivedData": "/cache"}})
        self.run.update(steps=[{"name": "test-build", "receipt": str(native), "runId": "killed",
                                "checkpoint": {"writes": None}}])
        self.path.write_text(json.dumps(self.run))
        rows = timing.report(self.root, self.path, ownership=True)["currentOwnership"]
        self.assertTrue(any(row.get("receipt") == str(native) and row["state"] == "unknown" for row in rows))
        self.assertTrue(any(row.get("path") == "/cache" and row["state"] == "uncertain" for row in rows))
