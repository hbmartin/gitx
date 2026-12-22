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
