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
