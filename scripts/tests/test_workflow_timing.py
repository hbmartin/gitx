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
        measured = timing.attempt(self.root, self.run, False)
        self.assertEqual((measured["busySeconds"], measured["overlapSeconds"]), (14, 6))
        self.steps[0]["receipt"] = str(self.root / "other/receipt.json")
        self.path.write_text(json.dumps(self.run))
        before = self.path.read_bytes()
        report = timing.report(self.root, self.path)
        self.assertEqual(report["wallSeconds"], 18)
        attempt = report["attempts"][0]
        self.assertIsNone(attempt["busySeconds"])
        self.assertIsNone(attempt["overlapSeconds"])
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

    def test_fixture_writers_use_parent_check_and_failed_interop_never_claims_products(self):
        from unittest import mock
        import workflow_timing as timing
        cache = str(self.root / "DerivedData")
        paths = {"derivedData": cache, "swiftPM": str(self.root / "SwiftPM"),
                 "sourcePackages": str(self.root / "Packages")}
        parent = self.child("fixture", fixtureRuns=[{"runId": "fixture-correctness-1"}])
        leaf = self.child("fixture-correctness-1", invocation={"preset": "test:correctness"},
                          buildPaths=paths, finishedAt=self.clock + "01Z", evidence={"products": {}})
        interop = self.path.parent.parent / "Coordination/interop.json"
        session.atomic_json(interop, {"status": "failed", "paths": paths})
        steps = [{"name": "fixture-stability", "receipt": parent},
                 {"name": "interop", "receipt": str(interop), "status": "failed"}]
        with mock.patch.object(session, "cache_paths", return_value=paths), \
                mock.patch.object(session, "product_identity", return_value={}):
            rows = timing.ownership_rows(self.root, [{"steps": steps}])
        row, = rows
        self.assertEqual(row["latest"], ["fixture-stability"])
        self.assertEqual([writer["receipt"] for writer in row["writers"]], [leaf])

    def test_killed_writer_is_superseded_only_by_a_later_fresh_build(self):
        from unittest import mock
        import workflow_timing as timing
        paths = {k: str(self.root / k) for k in ("derivedData", "swiftPM", "sourcePackages")}
        dead = self.child("dead", invocation={"preset": "build"}, buildPaths=paths)
        session.atomic_json(Path(dead), json.loads(Path(dead).read_text()) | {"status": "running"})
        prior = {"pendingChecks": {"build": {"name": "build", "runId": "dead", "status": "running"}}}
        fresh = self.child("rebuild", invocation={"preset": "build"}, buildPaths=paths,
                           finishedAt=self.clock + "11Z", evidence={"products": {}})
        later = {"steps": [{"name": "debug-test-build", "receipt": fresh}]}
        with mock.patch.object(session, "cache_paths", return_value=paths), \
                mock.patch.object(session, "product_identity", return_value={}):
            row, = timing.ownership_rows(self.root, [prior, later])
            self.assertEqual(row["state"], "matched")
            self.assertEqual(row["latest"], ["debug-test-build"])
            self.assertEqual(len(row["writers"]), 2)
            for attempts in ([later, prior], [prior, later | {"reusedChecks": ["debug-test-build"]}]):
                row, = timing.ownership_rows(self.root, attempts)
                self.assertEqual(row["state"], "uncertain")
                self.assertFalse(row["latest"])

    def test_build_wait_inside_the_check_splits_busy_and_overlapping_work(self):
        import workflow_timing as timing
        phase = dict(name="build", sharedBuildWait={"startedAt": self.clock + "02Z", "durationSeconds": 6})
        self.steps[0].update(name="debug-test-build", receipt=self.child("build", steps=[phase]))
        self.run["executedChecks"][0] = "debug-test-build"
        result = timing.attempt(self.root, self.run, False)
        self.assertEqual((result["busySeconds"], result["overlapSeconds"]), (12, 2))
        self.assertEqual(result["checks"][0]["waitSeconds"], 6)

    def test_fixture_waits_are_excluded_where_they_occur_and_unavailable_timing_is_unknown(self):
        import workflow_timing as timing
        run_id = "fixture-correctness-1"
        phase = dict(name="build", sharedBuildWait={"startedAt": self.clock + "08Z", "durationSeconds": 4})
        self.child(run_id, steps=[phase])
        parent = self.child("fixture", fixtureRuns=[{"runId": run_id}])
        self.steps[1].update(name="fixture-stability", receipt=parent)
        self.run["executedChecks"][1] = "fixture-stability"
        self.assertIsNone(timing.attempt(self.root, self.run, False)["busySeconds"])
        wrapper = self.path.parent.parent / "Coordination" / (run_id + ".json")
        session.atomic_json(wrapper, {"runId": run_id, "startedAt": self.clock + "05Z", "resourceWaitSeconds": 2})
        result = timing.attempt(self.root, self.run, False)
        self.assertEqual((result["busySeconds"], result["overlapSeconds"]), (12, 2))
        self.assertEqual(result["checks"][1]["waitSeconds"], 6)
        self.assertEqual(result["checks"][1]["repetitions"][0]["waitSeconds"], 6)

    def test_reused_analysis_does_not_subtract_another_attempts_build_wait(self):
        import workflow_timing as timing
        phase = dict(name="analyze", reusedFrom="prior/receipt.json", durationSeconds=0,
                     supervisorCommand=["run", "--xcode-build"],
                     sharedBuildWait={"startedAt": "2025-12-31T23:00:00Z", "durationSeconds": 6})
        fresh = dict(name="swiftlint-analyze", durationSeconds=7)
        self.steps[0].update(name="analyze", receipt=self.child("analyze", steps=[phase, fresh]))
        self.run["executedChecks"][0] = "analyze"
        result = timing.attempt(self.root, self.run, False)
        self.assertEqual((result["busySeconds"], result["overlapSeconds"]), (14, 6))
        self.assertEqual(result["checks"][0]["waitSeconds"], 0)

    def test_swift_package_checks_do_not_rebuild_or_claim_interrupted_xcode_products(self):
        from unittest import mock
        import workflow_timing as timing
        paths = {k: str(self.root / k) for k in ("derivedData", "swiftPM", "sourcePackages")}
        dead = self.child("dead-ui", invocation={"preset": "test:ui"}, buildPaths=paths)
        session.atomic_json(Path(dead), json.loads(Path(dead).read_text()) | {"status": "running"})
        prior = {"pendingChecks": {"ui": {"name": "ui", "runId": "dead-ui", "status": "running"}}}
        for name in ("core", "forgekit"):
            with self.subTest(name=name), mock.patch.object(session, "cache_paths", return_value=paths), \
                    mock.patch.object(session, "package_products", return_value={}), \
                    mock.patch.object(session, "product_identity") as product:
                child = self.child(name, invocation={"preset": "test:" + name}, buildPaths=paths,
                                   finishedAt=self.clock + "11Z", evidence={"products": {}, "packageProducts": {}})
                later = {"steps": [{"name": name, "receipt": child}]}
                rows = {row["kind"]: row for row in timing.ownership_rows(self.root, [prior, later])}
                self.assertEqual(rows["products"]["state"], "uncertain")
                self.assertEqual([item["check"] for item in rows["products"]["writers"]], ["ui"])
                self.assertEqual(rows["packages"]["latest"], [name])
                product.assert_not_called()

    def test_unknown_waits_for_expired_malformed_or_unfinished_child_never_look_busy(self):
        import workflow_timing as timing
        step = self.steps[0]
        child = Path(self.child("build", steps=[{"name": "compile", "sharedBuildWait": {
            "startedAt": self.clock + "02Z", "durationSeconds": 6}}]))
        step.update(name="debug-test-build", receipt=str(child))
        run = self.run | {"steps": [step], "executedChecks": ["debug-test-build"]}
        measured = timing.attempt(self.root, run, False)
        self.assertEqual((measured["busySeconds"], measured["checks"][0]["waitSeconds"]), (4, 6))
        child.unlink()
        for value in (None, "{", "{}", '{"status":[]}', '{"status":"running"}', '{"status":"interrupted"}',
                      '{"status":"failed","exitCode":124}', '{"status":"failed","steps":[{"exitCode":124}]}'):
            with self.subTest(receipt=value):
                if value is not None:
                    child.write_text(value)
                result = timing.attempt(self.root, run, False)
                self.assertIsNone(result["busySeconds"])
                self.assertIsNone(result["overlapSeconds"])
                self.assertIsNone(result["checks"][0]["waitSeconds"])

    def test_queue_timeout_without_a_published_phase_does_not_count_as_execution(self):
        import workflow_timing as timing
        self.steps[0].update(receipt=self.child("queued"), status="failed", exitCode=124,
                             finishedAt=self.clock + "40Z", durationSeconds=40)
        run = self.run | {"finishedAt": self.clock + "40Z", "executedChecks": ["static"], "steps": self.steps[:1]}
        result = timing.attempt(self.root, run, False)
        self.assertEqual(result["checks"][0]["durationSeconds"], 40)
        self.assertIsNone(result["busySeconds"])
        self.assertIsNone(result["overlapSeconds"])
        self.assertIsNone(result["checks"][0]["waitSeconds"])
