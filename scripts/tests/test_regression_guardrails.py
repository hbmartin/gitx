from __future__ import annotations

import copy
import argparse
import contextlib
import io
import json
import pathlib
import shutil
import subprocess
import tempfile
import unittest
from unittest import mock

from support import ROOT
import regression_guardrails as guard
import workflow_session as session


def test_tree(result="Passed", configuration=None, repetitions=()):
    case = {"nodeType": "Test Case", "nodeIdentifier": "ContractTests/testNormal()", "result": result,
            "children": [{"nodeType": "Repetition", "result": value} for value in repetitions]}
    bundle = {"nodeType": "Unit test bundle", "name": "GitXTests", "children": [case]}
    return {"testNodes": [bundle if configuration is None else {
        "nodeType": "Test Plan Configuration", "name": configuration, "children": [bundle]}]}


class Context:
    def __init__(self, root):
        self.root = root
        self.inputs = session.inputs(root)
        self.toolchain = "Xcode test"
        self.version = ("test", "build")

    def identity(self, kind, path):
        return {"results": session.tree_identity, "products": session.product_identity,
                "dependencies": session.dependency_products, "packages": session.package_products}[kind](path)

    def tests(self, path):
        return guard.collect_test_outcomes(json.loads((path / "tests.json").read_text()))


class RegressionGuardrailTests(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.addCleanup(self.directory.cleanup)
        self.root = pathlib.Path(self.directory.name).resolve()
        self.git("init", "-q")
        (self.root / "Classes").mkdir()
        (self.root / "Classes/Decision.swift").write_text("struct Decision {}\n")
        (self.root / "GitXTests").mkdir()
        (self.root / "GitXTests/ContractTests.swift").write_text(
            "class ContractTests { func testNormal() {} func testBoundary() {} }\n")
        (self.root / "scripts").mkdir()
        (self.root / "scripts/verification-config.json").write_text('{"artifactRoot":"artifacts/verification"}')
        cache = mock.patch.dict(guard.os.environ, {"GITX_VERIFICATION_CACHE_ROOT": str(self.root / "cache")})
        cache.start()
        self.addCleanup(cache.stop)
        self.git("add", ".")
        self.git("-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid", "commit", "-qm", "base")
        self.base = self.git("rev-parse", "HEAD").strip()
        self.catalogue = {"schemaVersion": 1, "contracts": [{
            "id": "STATE-001", "family": "State", "invariant": "Only current intent may publish",
            "rootCause": "Stale callbacks", "sourcePaths": ["Classes/Decision.swift"],
            "requiredChecks": ["correctness"], "tests": [{"source": "GitXTests/ContractTests.swift",
            "identifier": "GitXTests/ContractTests/testNormal", "role": "valid", "oracle": "Observe publication"}]}]}
        self.context = Context(self.root)

    def inspect_current(self, workflow):
        path = self.root / "artifacts/verification/fixture/workflow.json"
        return guard.inspect_workflow(path, {"runId": "fixture",
            "artifactProofVersion": session.ARTIFACT_PROOF_VERSION, **workflow}, self.context)

    def managed_child(self, name, payload):
        child = self.root / "artifacts/verification" / name / "receipt.json"
        derived = pathlib.Path(session.cache_paths(self.root, toolchain=self.context.toolchain)["derivedData"])
        prior = pathlib.Path(payload["buildPaths"]["derivedData"])
        shutil.copytree(prior, derived, dirs_exist_ok=True)
        payload["runId"] = name
        payload["buildPaths"]["derivedData"] = str(derived)
        payload["evidence"]["products"] = session.product_identity(derived)
        payload["evidence"]["results"] = {}
        for step in payload["steps"]:
            if step.get("xcresult"):
                old = pathlib.Path(step["xcresult"])
                result = child.parent / "Results" / old.name
                shutil.copytree(old, result)
                step["xcresult"] = str(result)
                payload["evidence"]["results"][str(result)] = session.tree_identity(result)
        return self.save(str(child.relative_to(self.root / "artifacts/verification")), payload)

    def test_task_changes_do_not_inherit_inspector_ui_requirements(self):
        catalogue = json.loads((ROOT / 'scripts/regression-contracts.json').read_text())['contracts']
        for path in ('Classes/Util/PBTask.m', 'GitXTests/InspectorActionGeometryTests.swift'):
            selected = guard.select_contracts(catalogue, [path])
            self.assertNotIn('ui', guard.required_checks([path], selected))
        selected = guard.select_contracts(catalogue, ['GitXUITests/InspectorActionViewport.swift'])
        self.assertEqual({item['id'] for item in selected}, {'GEOMETRY-001', 'INSPECTOR-001'})
        self.assertIn('ui', guard.required_checks(['GitXUITests/InspectorActionViewport.swift'], selected))

    def git(self, *arguments):
        return subprocess.check_output(["git", "-C", str(self.root), *arguments], text=True)

    def receipt(self, name="receipt.json", status="passed", result="Passed"):
        bundle = self.root / "artifacts/verification/result.xcresult"
        bundle.mkdir(parents=True, exist_ok=True)
        (bundle / "tests.json").write_text(json.dumps(test_tree(result)))
        derived = self.root / "artifacts/verification/products"
        (derived / "Build/Products/GitX.app").mkdir(parents=True, exist_ok=True)
        (derived / "Build/Products/GitX.app/binary").write_bytes(b"compiled app")
        evidence = {"status": "valid", "inputsBefore": self.context.inputs, "inputsAfter": self.context.inputs,
                    "dependencyProducts": {}, "products": session.product_identity(derived),
                    "results": {str(bundle): session.tree_identity(bundle)}}
        payload = {"schemaVersion": 2, "status": status, "exitCode": 0 if status == "passed" else 65,
                   "finishedAt": "2026-10-09T12:00:00Z", "evidence": evidence,
                   "invocation": {"preset": "test:correctness", "configuration": "Debug",
                                  "coverageGate": "enforced", "arguments": []},
                   "toolchain": {"xcodeVersion": "test", "xcodeBuild": "build"},
                   "buildPaths": {"derivedData": str(derived)},
                   "steps": [{"name": "test:correctness", "status": status, "exitCode": 0 if status == "passed" else 65,
                              "xcresult": str(bundle), "testCounts": {"failed": int(result == "Failed")}},
                             {"name": "coverage", "status": "passed"}]}
        return self.save(name, payload), payload

    def save(self, name, payload):
        path = self.root / "artifacts/verification" / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(json.dumps(payload))
        return path

    def test_checked_in_catalogue_references_real_tests(self):
        contracts, problems = guard.validate_catalogue(json.loads(guard.CATALOGUE.read_text()))
        self.assertGreaterEqual(len(contracts), 15)
        self.assertEqual(problems, [])

    def test_fixture_runtime_contract_requires_separate_debug_and_release_evidence(self):
        catalogue = json.loads(guard.CATALOGUE.read_text())
        contract = next(item for item in catalogue["contracts"] if item["id"] == "INTEROP-001")
        entries = [test for test in contract["tests"]
                   if test["identifier"].endswith("/testWorktreeFixtureProbesAreAvailableOnlyInDebug")]
        self.assertEqual({test.get("check", "correctness") for test in entries}, {"correctness", "release-contracts"})

    def test_debug_pass_and_unrelated_release_pass_do_not_prove_the_release_oracle(self):
        contract = copy.deepcopy(self.catalogue["contracts"][0])
        contract["requiredChecks"] = ["correctness", "release-contracts"]
        release = dict(contract["tests"][0], check="release-contracts")
        contract["tests"].append(release)
        records = [{"check": check, "validity": "valid", "status": "passed", "finishedAt": "2026-10-09T12:00:00Z",
                    "receipt": check, "tests": [{"identifier": identifier, "configuration": configuration, "result": "Passed"}]}
                   for check, configuration, identifier in [
                       ("correctness", "Debug", release["identifier"]),
                       ("release-contracts", "Release", "GitXTests/ContractTests/testBoundary")]]
        status, _, outcomes = guard.assess_checks(contract["requiredChecks"], [contract], records)
        self.assertEqual(status, "incomplete")
        self.assertEqual(next(test for test in outcomes if test["check"] == "release-contracts")["status"], "incomplete")
        records[1]["tests"][0]["identifier"] = release["identifier"]
        self.assertEqual(guard.assess_checks(contract["requiredChecks"], [contract], records)[0], "ready")

    def test_catalogue_errors_are_advisory_and_do_not_accept_broken_references(self):
        for change in ({"id": "../bad"}, {"sourcePaths": ["../outside"]}, {"requiredChecks": None},
                       {"tests": [{"identifier": [], "check": [], "source": "missing"}]}):
            payload = copy.deepcopy(self.catalogue)
            payload["contracts"][0].update(change)
            contracts, findings = guard.validate_catalogue(payload, self.root)
            self.assertEqual(contracts, [])
            self.assertTrue(findings)
        payload = copy.deepcopy(self.catalogue)
        payload["contracts"][0]["tests"][0]["identifier"] += "Missing"
        self.assertEqual(guard.validate_catalogue(payload, self.root)[1][0]["code"], "contract-test-missing")

    def test_lexical_reference_must_belong_to_the_named_class(self):
        source = 'class First { func testOne() {} } class Second { func testTwo() {} }'
        self.assertTrue(guard.contains_test(source, "Second", "testTwo"))
        self.assertFalse(guard.contains_test(source, "First", "testTwo"))
        self.assertFalse(guard.contains_test('class First { class Helper { func testOne() {} } }', "First", "testOne"))
        self.assertFalse(guard.contains_test('class First { /* func testOne() {} */ }', "First", "testOne"))

    def test_objective_c_implementation_reference_keeps_exception_tests_supported(self):
        source = '@implementation First\n- (void)testOne { }\n@end\n@implementation Second\n- (void)testTwo { }\n@end'
        self.assertTrue(guard.contains_test(source, "First", "testOne"))
        self.assertFalse(guard.contains_test(source, "First", "testTwo"))
        self.assertFalse(guard.contains_test('@interface First\n- (void)testOne;\n@end', "First", "testOne"))

    def test_untracked_resource_without_input_provenance_is_advisory_incomplete(self):
        resource = self.root / "Resources/New.xib"
        resource.parent.mkdir()
        resource.write_text("fixture")
        catalogue = self.save("catalogue.json", self.catalogue)
        output = self.root / "artifacts/verification/report.json"
        with mock.patch.object(guard, "ROOT", self.root), mock.patch.object(guard, "CATALOGUE", catalogue):
            with contextlib.redirect_stdout(io.StringIO()):
                self.assertEqual(guard.main(["check", "--base", self.base, "--output", str(output)]), 0)
        report = json.loads(output.read_text())
        self.assertEqual(report["status"], "incomplete")
        self.assertTrue(any(f["code"] == "unfingerprinted-source" for f in report["findings"]))

    def test_analyzer_receipt_finish_records_durable_log_and_diagnostic_identities(self):
        path, payload = self.receipt()
        payload.update(runId="unit-analysis", artifacts=[])
        payload["invocation"]["preset"] = "analyze"
        payload["toolchain"]["developerDir"] = "/test/Xcode"
        log = path.parent / "analysis.log"
        log.write_text("Verified analysis")
        diagnostics = path.parent / "Results/Analyzer"
        diagnostics.mkdir(parents=True)
        (diagnostics / "finding.plist").write_text("Retained diagnostic")
        payload["steps"] = [{"name": "analyze", "status": "passed", "exitCode": 0, "log": str(log)}]
        self.save(path.name, payload)
        with mock.patch.object(guard.verification, "ROOT", self.root), mock.patch.object(
                guard.verification, "xcode_version", return_value=self.context.version):
            self.assertEqual(guard.verification.command_receipt_finish(argparse.Namespace(path=path, status="passed", exit_code=0)), 0)
        artifacts = json.loads(path.read_text())["evidence"]["analysisArtifacts"]
        self.assertEqual(artifacts[str(log)], session.tree_identity(log))
        self.assertEqual(artifacts[str(diagnostics)], session.tree_identity(diagnostics))

    def test_git_scope_includes_old_and_new_rename_paths_and_untracked_source(self):
        self.git("mv", "Classes/Decision.swift", "Classes/Renamed.swift")
        (self.root / "Classes/New.swift").write_text("struct New {}")
        identities, paths = guard.changes(self.root, self.base)
        self.assertEqual(identities["base"], self.base)
        self.assertEqual(paths, ["Classes/Decision.swift", "Classes/New.swift", "Classes/Renamed.swift"])
        report = guard.build_report(self.root, self.base, self.catalogue)
        self.assertEqual([c["id"] for c in report["contracts"]], ["STATE-001"])
        self.assertTrue(any(f["code"] == "unmapped-source" for f in report["findings"]))
        self.assertIn("release-test-build", report["requiredChecks"])

    def test_test_source_and_catalogue_changes_select_contracts(self):
        contract = self.catalogue["contracts"][0]
        for path in ("GitXTests/ContractTests.swift", "scripts/regression-contracts.json"):
            self.assertEqual(len(guard.select_contracts([contract], [path])), 1)

    def test_package_changes_require_consumer_verification(self):
        for path, check in (("GitXCore/Sources/New.swift", "core"), ("ForgeKit/Package.swift", "forgekit")):
            requirements = guard.required_checks([path], [])
            self.assertIn(check, requirements)
            self.assertTrue(guard.GENERAL_APP_CHECKS <= set(requirements))

    def test_build_and_verification_policy_changes_require_full_profile(self):
        full = {name for name, _ in guard.dev_workflow.full_profile(self.root)}
        for path in ("GitX.xcconfig", "GitX.entitlements", "External/objective-git", "scripts/xcodebuild.sh", "scripts/check_coverage.py", "scripts/coverage-baseline.json"):
            self.assertEqual(set(guard.required_checks([path], [])), full, path)

    def test_generated_package_user_state_does_not_select_app_checks(self):
        path = self.root / "GitXCore/.swiftpm/xcode/xcuserdata/user.xcuserdatad/settings.plist"
        path.parent.mkdir(parents=True)
        path.write_text("generated")
        self.assertNotIn(str(path.relative_to(self.root)), guard.changes(self.root, self.base)[1])
        self.assertFalse(guard.required_checks([str(path.relative_to(self.root))], []))

    def test_missing_mapping_is_a_warning_without_overriding_readiness(self):
        (self.root / "Classes/New.swift").write_text("struct New {}")
        self.git("add", ".")
        report = guard.build_report(self.root, self.base, self.catalogue)
        self.assertEqual(report["status"], "ready")
        warning = next(f for f in report["findings"] if f["code"] == "unmapped-source")
        self.assertFalse(warning["affectsReadiness"])

    def test_result_walker_keeps_configuration_skip_and_failing_repetition(self):
        for result, repetitions, expected in [("Skipped", (), "Skipped"), ("Passed", ("Passed", "Failed"), "Failed"),
                                              ("Passed", ("Passed", "Skipped"), "Unknown")]:
            outcomes = guard.collect_test_outcomes(test_tree(result, "Release", repetitions))
            self.assertEqual(outcomes, [{"identifier": "GitXTests/ContractTests/testNormal",
                                        "configuration": "Release", "result": expected}])

    def test_full_current_evidence_can_satisfy_named_test(self):
        path, _ = self.receipt()
        record = guard.inspect_receipt(path, self.context)
        self.assertEqual(record["reasons"], [])
        self.assertEqual(guard.assess_checks(["correctness"], self.catalogue["contracts"], [record])[0], "ready")

    def test_workflow_accepts_final_cache_owner_but_checks_every_result(self):
        path, payload = self.receipt("correctness.json")
        first = copy.deepcopy(payload)
        first["invocation"]["preset"] = "build-tests"
        first["steps"] = []
        first["finishedAt"] = "2026-10-09T11:00:00Z"
        initial = self.managed_child("first", first)
        (path.parent / "products/Build/Products/GitX.app/binary").write_bytes(b"newest compilation")
        path = self.managed_child("correctness", payload)
        commands = dict(guard.dev_workflow.full_profile(self.root))
        steps = [{"name": name, "command": commands[name], "receipt": str(child), "status": "passed", "exitCode": 0,
                  "evidenceStatus": "valid", "inputsBefore": self.context.inputs, "inputsAfter": self.context.inputs,
                  "toolchain": self.context.toolchain} for name, child in [("debug-test-build", initial), ("correctness", path)]]
        workflow = {"schemaVersion": 2, "artifactProofVersion": session.ARTIFACT_PROOF_VERSION, "inputsBefore": self.context.inputs, "inputsAfter": self.context.inputs,
                    "evidenceStatus": "valid", "steps": steps}
        workflow["finalCacheProducts"] = session.workflow_cache_snapshots(workflow, self.root)
        records = self.inspect_current(workflow)
        self.assertTrue(all(r["validity"] == "valid" for r in records), records)
        workflow["steps"].reverse()
        records = self.inspect_current(workflow)
        self.assertTrue(all(r["validity"] == "valid" for r in records), records)
        (path.parent / "Results/result.xcresult/tests.json").write_text("changed result")
        records = self.inspect_current(workflow)
        self.assertEqual(next(r for r in records if r["check"] == "correctness")["validity"], "invalid")

    def test_historical_workflow_does_not_read_child_proof(self):
        child = mock.Mock(side_effect=AssertionError("Audit must not read child evidence"))
        workflow = {"steps": [{"receipt": "historic.json"}]}
        with self.assertRaisesRegex(ValueError, "audit only"):
            session.workflow_cache_snapshots(workflow, self.root, receipt_reader=child)
        child.assert_not_called()

    def test_missing_child_evidence_preserves_the_failed_observation(self):
        commands = dict(guard.dev_workflow.full_profile(self.root))
        workflow = {"schemaVersion": 2, "inputsBefore": self.context.inputs, "inputsAfter": self.context.inputs,
                    "evidenceStatus": "valid", "steps": [{"name": "correctness", "command": commands["correctness"],
                    "receipt": str(self.root / "missing.json"), "status": "failed", "exitCode": 65}]}
        records = self.inspect_current(workflow)
        self.assertEqual(records[0]["status"], "failed")
        self.assertEqual(records[0]["validity"], "invalid")

    def test_static_coordination_does_not_require_native_toolchain_discovery(self):
        payload = {"schemaVersion": 2, "entry": str(self.root / "scripts/verify_static.sh"),
                   "status": "passed", "exitCode": 0, "paths": {},
                   "evidence": {"status": "valid", "inputsBefore": self.context.inputs,
                                "inputsAfter": self.context.inputs}}
        path = self.save("static.json", payload)
        self.assertEqual(guard.inspect_receipt(path, self.context)["reasons"], [])
        payload["entry"] = str(self.root / "scripts/check_test_build_contracts.py")
        self.save(path.name, payload)
        self.assertIn("Coordination receipt lacks matching toolchain provenance",
                      guard.inspect_receipt(path, self.context)["reasons"])

    def test_workflow_stored_cache_snapshots_do_not_eagerly_evaluate_fallback(self):
        commands = dict(guard.dev_workflow.full_profile(self.root))
        workflow = {"schemaVersion": 2, "inputsBefore": self.context.inputs, "inputsAfter": self.context.inputs,
                    "evidenceStatus": "valid", "finalCacheProducts": {}, "steps": [
                        {"name": "static", "command": commands["static"], "status": "passed", "exitCode": 0,
                         "evidenceStatus": "valid", "inputsBefore": self.context.inputs,
                         "inputsAfter": self.context.inputs, "toolchain": "not-required"}]}
        with mock.patch.object(session, "final_cache_problems", return_value=[]), mock.patch.object(
                session, "workflow_cache_snapshots", side_effect=ValueError("ambiguous")) as fallback:
            records = self.inspect_current(workflow)
        fallback.assert_not_called()
        self.assertEqual(records[0]["reasons"], [])

    def test_cache_read_failures_preserve_current_checks_and_ignore_historical_checks(self):
        commands = dict(guard.dev_workflow.full_profile(self.root))
        workflow = {"schemaVersion": 2, "inputsBefore": self.context.inputs, "inputsAfter": self.context.inputs,
                    "selectedChecks": ["static", "interop"], "evidenceStatus": "valid", "steps": [
                        {"name": name, "command": commands[name], "status": "failed", "exitCode": 2}
                        for name in ("static", "interop", "correctness")]}
        with mock.patch.object(session, "final_cache_problems", side_effect=OSError("unreadable cache")):
            records = self.inspect_current(workflow)
        self.assertEqual([record["check"] for record in records], ["static", "interop"])
        for record in records:
            self.assertEqual(record["status"], "failed")
            self.assertEqual(record["validity"], "invalid")
            self.assertTrue(any("unreadable cache" in reason for reason in record["reasons"]))

    def test_known_python_command_identity_survives_interpreter_relocation(self):
        command = dict(guard.dev_workflow.full_profile(self.root))["interop"]
        step = {"command": ["/retired/python", *command[1:]], "commandIdentity": session.command_identity(command)}
        self.assertTrue(session.command_matches(step, command))
        step["commandIdentity"]["python"][2] += 1
        self.assertFalse(session.command_matches(step, command))

    def test_plan_configuration_is_distinct_from_build_configuration(self):
        path, payload = self.receipt()
        bundle = pathlib.Path(payload["steps"][0]["xcresult"])
        (bundle / "tests.json").write_text(json.dumps(test_tree(configuration="Default")))
        payload["evidence"]["results"][str(bundle)] = session.tree_identity(bundle)
        self.save(path.name, payload)
        record = guard.inspect_receipt(path, self.context)
        self.assertEqual(record["tests"][0]["planConfiguration"], "Default")
        self.assertEqual(record["tests"][0]["configuration"], "Debug")
        self.assertEqual(guard.assess_checks(["correctness"], self.catalogue["contracts"], [record])[0], "ready")

    def test_analyzer_cleanup_uses_durable_diagnostics_but_replaced_logs_are_invalid(self):
        path, payload = self.receipt()
        payload["invocation"]["preset"] = "analyze"
        payload["buildPaths"]["derivedData"] = str(path.parent / "AnalyzerDerivedData.removed")
        payload["evidence"]["products"] = {"temporary.app": "deleted intentionally"}
        payload["steps"] = []
        payload["evidence"]["analysisArtifacts"] = {}
        for name in ("analyze", "analyzer-policy", "swiftlint-analyze"):
            log = path.parent / (name + ".log")
            log.write_text("Diagnostic output")
            payload["steps"].append({"name": name, "status": "passed", "log": str(log)})
            payload["evidence"]["analysisArtifacts"][str(log)] = session.tree_identity(log)
        self.save(path.name, payload)
        self.assertEqual(guard.inspect_receipt(path, self.context)["reasons"], [])
        log.write_text("Replaced output")
        self.assertEqual(guard.inspect_receipt(path, self.context)["validity"], "invalid")

    def test_static_workflow_resource_collision_is_blocked(self):
        payload = {"schemaVersion": 2, "profile": "full", "status": "failed",
                   "updatedAt": "2026-10-09T12:00:00Z", "inputsBefore": self.context.inputs,
                   "inputsAfter": self.context.inputs, "steps": [{"name": "static", "status": "failed", "exitCode": 75,
                   "command": dict(guard.dev_workflow.full_profile(self.root))["static"], "evidenceStatus": "valid",
                   "inputsBefore": self.context.inputs, "inputsAfter": self.context.inputs, "toolchain": self.context.toolchain}]}
        record = self.inspect_current(payload)[0]
        self.assertEqual(record["reasons"], [])
        self.assertEqual(guard.assess_checks(["static"], [], [record])[0], "blocked")

    def test_blocked_resume_cannot_publish_a_historical_pass_as_current(self):
        payload = {"schemaVersion": 2, "status": "blocked", "category": "resource-busy", "exitCode": 75,
                   "finishedAt": "2026-10-11T12:00:00Z", "inputsBefore": self.context.inputs,
                   "inputsAfter": self.context.inputs, "evidenceStatus": "valid", "selectedChecks": ["static"],
                   "steps": [{"name": "static", "command": dict(guard.dev_workflow.full_profile(self.root))["static"],
                              "status": "passed", "exitCode": 0, "evidenceStatus": "valid",
                              "inputsBefore": self.context.inputs, "inputsAfter": self.context.inputs,
                              "toolchain": "not-required"}]}
        record = self.inspect_current(payload)[0]
        self.assertEqual(record["status"], "blocked")
        self.assertEqual(record["finishedAt"], guard.timestamp(payload))
        self.assertEqual(guard.assess_checks(["static"], [], [record])[0], "blocked")

    def test_managed_cache_rejects_two_conflicting_owners_without_ordering(self):
        _, first = self.receipt()
        _, second = self.receipt("second.json")
        first_path = self.managed_child("first", first)
        second_path = self.managed_child("second", second)
        second["evidence"]["products"] = {"different": "products"}
        second_path.write_text(json.dumps(second))
        payload = {"artifactProofVersion": session.ARTIFACT_PROOF_VERSION, "steps": [
            {"receipt": str(path), "toolchain": self.context.toolchain} for path in (first_path, second_path)]}
        with self.assertRaisesRegex(ValueError, "Final cache ownership is ambiguous"):
            session.workflow_cache_snapshots(payload, self.root)

    def test_failed_staging_does_not_discredit_a_passed_correctness_check(self):
        _, native = self.receipt()
        tested = self.managed_child("tested", native)
        _, failed = self.receipt("stage-seed.json", status="failed")
        failed["steps"] = []
        failed["finishedAt"] = "2026-10-09T12:05:00Z"
        failed["invocation"]["preset"] = "build"
        staged = self.managed_child("staged", failed)
        commands = dict(guard.dev_workflow.full_profile(self.root))
        inputs = self.context.inputs
        payload = {"schemaVersion": 2, "status": "failed", "evidenceStatus": "valid",
                   "inputsBefore": inputs, "inputsAfter": inputs,
                   "steps": [
                       {"name": name, "status": status, "command": commands[name], "receipt": str(path),
                        "exitCode": exit_code, "toolchain": self.context.toolchain, "evidenceStatus": "valid",
                        "inputsBefore": inputs, "inputsAfter": inputs}
                       for name, status, path, exit_code in (("correctness", "passed", tested, 0), ("stage-debug", "failed", staged, 65))
                   ]}
        records = {record["check"]: record for record in self.inspect_current(payload)}
        self.assertEqual(records["correctness"]["validity"], "valid", records["correctness"]["reasons"])
        self.assertEqual(records["stage-debug"]["status"], "failed")

    def test_invalid_step_checkpoint_does_not_invalidate_independent_correctness(self):
        _, native = self.receipt()
        tested = self.managed_child("tested", native)
        commands = dict(guard.dev_workflow.full_profile(self.root))
        inputs = self.context.inputs
        good = dict(name="correctness", status="passed", command=commands["correctness"],
                    receipt=str(tested), exitCode=0, toolchain=self.context.toolchain, evidenceStatus="valid",
                    inputsBefore=inputs, inputsAfter=inputs, outputs={}, finishedAt=native["finishedAt"],
                    commandIdentity=session.command_identity(commands["correctness"]))
        good["checkpoint"] = session.check_checkpoint(self.root, good, "attempt", native)
        for name in ("stage-debug", "interop"):
            with self.subTest(check=name):
                problems = [name + " evidence changed"]
                bad = dict(name=name, status="passed", command=commands[name], exitCode=0,
                           evidenceStatus="invalid", evidenceProblems=problems, inputsBefore=inputs, inputsAfter=inputs,
                           outputs=None if name == "stage-debug" else {})
                run = dict(schemaVersion=2, status="invalid", checkpointVersion=1, evidenceStatus="invalid",
                           evidenceProblems=problems, inputsBefore=inputs, inputsAfter=inputs, steps=[good, bad])
                records = {r["check"]: r for r in self.inspect_current(run)}
                self.assertEqual(records["correctness"]["validity"], "valid", records["correctness"]["reasons"])
                self.assertEqual(records[name]["validity"], "invalid")
                run["evidenceProblems"] = problems + ["workflow provenance lost"]
                self.assertTrue(all(r["validity"] == "invalid" for r in self.inspect_current(run)))

    def test_workflow_proof_requires_integer_versions(self):
        path, workflow, _, _ = self.workflow_admission_blocker()
        for field in ("schemaVersion", "artifactProofVersion"):
            with self.subTest(field=field), self.assertRaisesRegex(ValueError, "audit only"):
                session.require_current_workflow(self.root, path, workflow | {field: 2.0})

    def test_checkout_alias_does_not_allow_redirected_managed_descendants(self):
        path, _, _, _ = self.workflow_admission_blocker()
        alias = self.root / "alias"
        alias.symlink_to(self.root, target_is_directory=True)
        self.assertEqual(session.workflow_receipt_path(self.root, alias / path.relative_to(self.root), workflow=True), path)
        redirect = path.parent.with_name("redirect")
        redirect.symlink_to(path.parent, target_is_directory=True)
        with self.assertRaises(ValueError):
            session.workflow_receipt_path(self.root, alias / (redirect / path.name).relative_to(self.root), workflow=True)

    def workflow_admission_blocker(self):
        config = self.root / "scripts/verification-config.json"
        config.parent.mkdir(parents=True, exist_ok=True)
        config.write_text('{"artifactRoot":"artifacts/verification"}')
        workflow = {"schemaVersion": 2, "artifactProofVersion": session.ARTIFACT_PROOF_VERSION,
                    "runId": "fixture", "profile": "full", "status": "passed", "exitCode": 0,
                    "finishedAt": "2026-10-11T12:00:00Z", "inputsBefore": self.context.inputs,
                    "inputsAfter": self.context.inputs, "evidenceStatus": "valid", "selectedChecks": ["static"],
                    "steps": [{"name": "static", "command": dict(guard.dev_workflow.full_profile(self.root))["static"],
                               "status": "passed", "exitCode": 0, "evidenceStatus": "valid",
                               "inputsBefore": self.context.inputs, "inputsAfter": self.context.inputs,
                               "toolchain": "not-required"}]}
        workflow_path = self.save("fixture/workflow.json", workflow)
        path = self.root / "artifacts/verification/Coordination/fixture-1234abcd.json"
        payload = {"schemaVersion": 2, "runId": "fixture", "entry": str(self.root / "scripts/dev_workflow.py"),
                   "receipt": str(path), "workflowReceipt": str(workflow_path), "selectedChecks": ["static", "correctness"],
                   "status": "blocked", "exitCode": 75, "category": "resource-busy",
                   "startedAt": "2026-10-11T12:30:00Z", "finishedAt": "2026-10-11T13:00:00Z"}
        self.save("Coordination/fixture-1234abcd.json", payload)
        return workflow_path, workflow, path, payload

    def test_real_blocker_producer_matches_assessor(self):
        workflow_path, _, seed, _ = self.workflow_admission_blocker()
        seed.unlink()
        workflow = guard.dev_workflow
        args = workflow.parser().parse_args(["verify", "--resume", "fixture", "--check", "static"])
        failure = session.ResourceBusy("fixture", {"runId": "holding", "pid": 123})
        with mock.patch.object(session, "ROOT", self.root), mock.patch.object(workflow, "selected_leases", side_effect=failure):
            self.assertEqual(workflow.verify(args), 75)
        created, = seed.parent.glob("*.json")
        payload = json.loads(created.read_text())
        self.assertLessEqual(payload["startedAt"], payload["finishedAt"])
        self.assertEqual(payload["workflowReceipt"], str(workflow_path))
        records = guard.inspect_evidence([created], self.context)
        self.assertEqual([(record["check"], record["validity"], record["status"]) for record in records],
                         [("static", "valid", "blocked")])

    def test_separate_admission_blocker_supersedes_same_workflow_historical_pass(self):
        workflow_path, _, path, payload = self.workflow_admission_blocker()
        for status, category in ((75, "resource-busy"), (2, "resource-definition-unavailable"),
                                 (2, "resource-definition-changed")):
            with self.subTest(category=category):
                self.save("Coordination/fixture-1234abcd.json", dict(payload, exitCode=status, category=category))
                records = guard.inspect_evidence([workflow_path, path], self.context)
                blockers = [record for record in records if record["receipt"] == str(path)]
                self.assertEqual({record["check"] for record in blockers}, {"static", "correctness"})
                self.assertTrue(all(record["validity"] == "valid" and record["status"] == "blocked" for record in blockers))
                self.assertTrue(all(not record["tests"] for record in blockers))
                self.assertEqual(guard.assess_checks(["static", "correctness"], [], records)[0], "blocked")

    def test_prior_admission_blocker_cannot_hide_newer_workflow_success(self):
        workflow_path, workflow, path, _ = self.workflow_admission_blocker()
        workflow["finishedAt"] = "2026-10-11T14:00:00Z"
        self.save("fixture/workflow.json", workflow)
        records = guard.inspect_evidence([workflow_path, path], self.context)
        self.assertEqual(len(records), 1)
        self.assertEqual(guard.assess_checks(["static"], [], records)[0], "ready")

    def test_admission_blocker_cannot_create_current_proof_from_stale_workflow(self):
        workflow_path, workflow, path, _ = self.workflow_admission_blocker()
        workflow["inputsAfter"] = dict(self.context.inputs, source="stale")
        self.save("fixture/workflow.json", workflow)
        records = guard.inspect_evidence([workflow_path, path], self.context)
        blockers = [record for record in records if record["receipt"] == str(path)]
        self.assertTrue(all(record["validity"] == "invalid" for record in blockers))
        self.assertTrue(all(record["reasons"] for record in blockers))
        self.assertEqual(guard.assess_checks(["static"], [], records)[0], "incomplete")

    def test_admission_blocker_rejects_invalid_metadata_and_foreign_paths(self):
        workflow_path, _, path, payload = self.workflow_admission_blocker()
        mutations = ({"schemaVersion": 1}, {"schemaVersion": True}, {"runId": "foreign"},
                     {"receipt": str(self.root / "alias.json")}, {"entry": str(self.root / "scripts/other.py")},
                     {"workflowReceipt": str(self.root / "artifacts/verification/other/workflow.json")},
                     {"exitCode": 2}, {"exitCode": True}, {"selectedChecks": "static"},
                     {"selectedChecks": ["static", "static"]}, {"selectedChecks": ["foreign"]},
                     {"finishedAt": ""}, {"finishedAt": "2026-10-11T13:00:00"},
                     {"startedAt": "2026-10-11T14:00:00Z"})
        for change in mutations:
            with self.subTest(change=change):
                self.save("Coordination/fixture-1234abcd.json", dict(payload, **change))
                records = guard.inspect_evidence([workflow_path, path], self.context)
                self.assertFalse(any(record["validity"] == "valid" and record["status"] == "blocked" for record in records))
                self.assertEqual(guard.assess_checks(["static"], [], records)[0], "ready")
        self.save("Coordination/fixture-1234abcd.json", payload)
        alias = self.root / "alias.json"
        alias.symlink_to(path)
        records = guard.inspect_evidence([workflow_path, alias], self.context)
        self.assertEqual(guard.assess_checks(["static"], [], records)[0], "ready")
        foreign = self.save("fixture-1234abcd.json", dict(payload, receipt=str(path.parent.parent / path.name)))
        records = guard.inspect_evidence([workflow_path, foreign], self.context)
        self.assertEqual(guard.assess_checks(["static"], [], records)[0], "ready")

    def test_unselected_historical_blocker_does_not_override_current_partial_pass(self):
        payload = {"schemaVersion": 2, "status": "passed", "exitCode": 0,
                   "finishedAt": "2026-10-11T12:00:00Z", "inputsBefore": self.context.inputs,
                   "inputsAfter": self.context.inputs, "evidenceStatus": "valid", "selectedChecks": ["static"],
                   "steps": [{"name": "static", "command": dict(guard.dev_workflow.full_profile(self.root))["static"],
                              "status": "passed", "exitCode": 0, "evidenceStatus": "valid",
                              "inputsBefore": self.context.inputs, "inputsAfter": self.context.inputs,
                              "toolchain": "not-required"},
                             {"name": "ui", "status": "blocked", "failureCategory": "resource-busy"}]}
        records = self.inspect_current(payload)
        self.assertEqual(len(records), 1)
        self.assertEqual(records[0]["check"], "static")
        self.assertEqual(records[0]["status"], "passed")
        self.assertEqual(guard.assess_checks(["static"], [], records)[0], "ready")

    def test_changed_head_source_dependencies_plans_and_checkout_are_invalid(self):
        for key in ("head", "source", "dependencies", "plans", "root"):
            path, payload = self.receipt()
            payload["evidence"]["inputsAfter"] = dict(self.context.inputs, **{key: "different"})
            self.save(path.name, payload)
            record = guard.inspect_receipt(path, self.context)
            self.assertEqual(record["validity"], "invalid", key)

    def test_changed_products_and_result_bundle_are_invalid(self):
        path, payload = self.receipt()
        (path.parent / "products/Build/Products/GitX.app/binary").write_bytes(b"replaced")
        self.assertIn("Build products are missing or changed", guard.inspect_receipt(path, self.context)["reasons"])
        (path.parent / "result.xcresult/tests.json").write_text(json.dumps(test_tree("Skipped")))
        record = guard.inspect_receipt(path, self.context)
        self.assertTrue(any("Result artifact" in reason for reason in record["reasons"]))

    def test_historical_toolchain_and_schema_cannot_satisfy_completion(self):
        path, payload = self.receipt()
        payload["schemaVersion"] = 1
        payload["toolchain"]["xcodeBuild"] = "old"
        self.save(path.name, payload)
        record = guard.inspect_receipt(path, self.context)
        self.assertIn("Historical receipt schema", record["reasons"])
        self.assertTrue(any("Toolchain" in reason for reason in record["reasons"]))

    def test_focused_and_uncovered_correctness_never_satisfy_full_correctness(self):
        for invocation_change in ({"arguments": ["-only-testing:GitXTests/ContractTests"]}, {"coverageGate": "skipped"}):
            path, payload = self.receipt()
            payload["invocation"].update(invocation_change)
            self.save(path.name, payload)
            record = guard.inspect_receipt(path, self.context)
            self.assertEqual(record["validity"], "invalid")
            self.assertEqual(guard.assess_checks(["correctness"], self.catalogue["contracts"], [record])[0], "incomplete")

    def test_missing_skipped_and_release_only_execution_cannot_prove_debug_test(self):
        for tests in ([], [{"identifier": "GitXTests/ContractTests/testNormal", "configuration": "Debug", "result": "Skipped"}],
                      [{"identifier": "GitXTests/ContractTests/testNormal", "configuration": "Release", "result": "Passed"}]):
            record = {"check": "correctness", "validity": "valid", "status": "passed", "finishedAt": "2026-10-09T12:00:00Z", "receipt": "run", "tests": tests}
            self.assertEqual(guard.assess_checks(["correctness"], self.catalogue["contracts"], [record])[0], "incomplete")

    def test_latest_failure_wins_independent_of_receipt_order(self):
        first = {"check": "correctness", "validity": "valid", "status": "passed", "finishedAt": "2026-10-09T12:00:00Z", "receipt": "first", "tests": []}
        later = dict(first, status="failed", finishedAt="2026-10-09T13:00:00Z", receipt="later")
        for records in ([first, later], [later, first]):
            self.assertEqual(guard.assess_checks(["correctness"], [], records)[0], "failed")

    def test_resumed_workflow_failure_uses_its_latest_update_not_old_finish(self):
        payload = {"schemaVersion": 2, "profile": "full", "status": "failed", "evidenceStatus": "valid",
                   "finishedAt": "2026-10-09T12:00:00Z", "updatedAt": "2026-10-09T14:00:00Z",
                   "inputsBefore": self.context.inputs, "inputsAfter": self.context.inputs,
                   "steps": [{"name": "static", "status": "failed", "exitCode": 1,
                   "command": dict(guard.dev_workflow.full_profile(self.root))["static"], "evidenceStatus": "valid",
                   "inputsBefore": self.context.inputs, "inputsAfter": self.context.inputs, "toolchain": self.context.toolchain}]}
        failed = self.inspect_current(payload)[0]
        passed = {"check": "static", "validity": "valid", "status": "passed", "finishedAt": "2026-10-09T13:00:00+00:00", "receipt": "earlier", "tests": []}
        self.assertEqual(guard.assess_checks(["static"], [], [failed, passed])[0], "failed")

    def test_untimed_adverse_observation_cannot_be_hidden_by_a_timed_pass(self):
        passed = {"check": "static", "validity": "valid", "status": "passed", "finishedAt": "2026-10-09T13:00:00+00:00", "receipt": "passed", "tests": []}
        for status in ("failed", "blocked"):
            adverse = dict(passed, status=status, finishedAt="", receipt="untimed")
            self.assertEqual(guard.assess_checks(["static"], [], [passed, adverse])[0], status)

    def test_same_time_failure_takes_precedence_over_a_blocker(self):
        failed = {"check": "static", "validity": "valid", "status": "failed", "finishedAt": "2026-10-09T13:00:00+00:00", "receipt": "a", "tests": []}
        blocked = dict(failed, status="blocked", receipt="z")
        self.assertEqual(guard.assess_checks(["static"], [], [failed, blocked])[0], "failed")

    def test_performance_test_evidence_uses_the_canonical_release_configuration(self):
        contract = copy.deepcopy(self.catalogue["contracts"][0])
        contract["tests"][0]["check"] = "performance"
        record = {"check": "performance", "validity": "valid", "status": "passed", "finishedAt": "2026-10-09T13:00:00+00:00", "receipt": "performance",
                  "tests": [{"identifier": "GitXTests/ContractTests/testNormal", "configuration": "Release", "result": "Passed"}]}
        self.assertEqual(guard.assess_checks(["performance"], [contract], [record])[0], "ready")

    def test_real_assertions_remain_failed_even_with_infrastructure_category(self):
        path, payload = self.receipt(status="failed", result="Failed")
        payload["steps"][0]["failureCategory"] = "test-infrastructure"
        self.save(path.name, payload)
        record = guard.inspect_receipt(path, self.context)
        self.assertEqual(record["status"], "failed")
        self.assertEqual(guard.assess_checks(["correctness"], [], [record])[0], "failed")

    def test_infrastructure_blocker_is_distinct_from_missing_evidence(self):
        path, payload = self.receipt(status="failed", result="Skipped")
        payload["steps"][0]["failureCategory"] = "unknown-host-startup-timeout"
        self.save(path.name, payload)
        record = guard.inspect_receipt(path, self.context)
        self.assertEqual(record["status"], "blocked")
        self.assertEqual(guard.assess_checks(["correctness"], [], [record])[0], "blocked")
        self.assertEqual(guard.assess_checks(["correctness"], [], [])[0], "incomplete")

    def test_blocked_doctor_step_is_not_reported_as_a_product_failure(self):
        path, payload = self.receipt(status="failed", result="Skipped")
        payload["steps"] = [{"name": "doctor", "status": "blocked", "failureCategory": "command"}]
        self.save(path.name, payload)
        self.assertEqual(guard.inspect_receipt(path, self.context)["status"], "blocked")

    def test_workflow_cannot_relabel_a_wrong_child_receipt_as_a_pass(self):
        _, payload = self.receipt()
        path = self.managed_child("current-test", payload)
        workflow = {"schemaVersion": 2, "profile": "full", "status": "passed", "evidenceStatus": "valid",
                    "finishedAt": payload["finishedAt"], "inputsBefore": self.context.inputs, "inputsAfter": self.context.inputs,
                    "steps": [{"name": "release-test-build", "command": dict(guard.dev_workflow.full_profile(self.root))["release-test-build"],
                               "status": "passed", "exitCode": 0, "evidenceStatus": "valid", "inputsBefore": self.context.inputs,
                               "inputsAfter": self.context.inputs, "toolchain": self.context.toolchain, "receipt": str(path)}]}
        record = self.inspect_current(workflow)[0]
        self.assertIn("Child receipt does not match its workflow check", record["reasons"])
        self.assertEqual(record["validity"], "invalid")

    def test_workflow_inspection_rejects_copies_and_symlinks_before_reading_children(self):
        original, workflow, _, _ = self.workflow_admission_blocker()
        copied = self.save("copied/workflow.json", workflow)
        alias = copied.parent.parent / "alias/workflow.json"
        alias.parent.mkdir()
        alias.symlink_to(original)
        historical = self.save("historical/workflow.json", workflow | {"runId": "historical", "artifactProofVersion": 1})
        with mock.patch.object(session, "workflow_cache_snapshots", side_effect=AssertionError("Do not read child proof")):
            records = guard.inspect_evidence([copied, alias, historical], self.context)
        self.assertEqual([record["validity"] for record in records], ["invalid"] * 3)
        self.assertIn("does not own its run", records[0]["reasons"][0])
        self.assertIn("redirected", records[1]["reasons"][0])
        self.assertIn("audit only", records[2]["reasons"][0])

    def test_malformed_receipt_is_visible_and_does_not_crash_batch(self):
        path = self.save("broken.json", ["not an object"])
        records = guard.inspect_evidence([path, self.root / "absent.json"], self.context)
        self.assertEqual(len(records), 2)
        self.assertTrue(all(r["validity"] == "invalid" for r in records))

    def test_cli_findings_exit_zero_and_bad_base_is_operational_error(self):
        catalogue = self.save("catalogue.json", self.catalogue)
        output = self.root / "artifacts/verification/report.json"
        with mock.patch.object(guard, "ROOT", self.root), mock.patch.object(guard, "CATALOGUE", catalogue):
            with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
                self.assertEqual(guard.main(["assess", "--base", self.base, "--output", str(output)]), 0)
                self.assertEqual(guard.main(["check", "--base", "missing-base"]), 2)
                catalogue.write_text("{malformed")
                self.assertEqual(guard.main(["check", "--base", self.base, "--output", str(output)]), 0)
        self.assertEqual(json.loads(output.read_text())["findings"][0]["code"], "catalogue-invalid")

    def test_cli_never_overwrites_existing_verification_evidence(self):
        catalogue = self.save("catalogue.json", self.catalogue)
        receipt, _ = self.receipt()
        before = receipt.read_bytes()
        with mock.patch.object(guard, "ROOT", self.root), mock.patch.object(guard, "CATALOGUE", catalogue):
            with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
                self.assertEqual(guard.main(["check", "--base", self.base, "--output", str(receipt)]), 2)
        self.assertEqual(receipt.read_bytes(), before)


if __name__ == "__main__":
    unittest.main()
