from __future__ import annotations

import argparse
import json
import os
import pathlib
import subprocess
import tempfile
import unittest
from unittest import mock

from support import ROOT, load_script, fixture_git_environment


verification = load_script("verification_support.py")


class SwiftLintProfileTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = pathlib.Path(directory.name).resolve()
        self.output = self.root / "artifacts/verification/profile/rule"
        self.arguments = argparse.Namespace(rule="unused_import", output=self.output,
                                            compiler_log=self.root / "compiler.log")
        leases = mock.MagicMock()
        leases.__enter__.return_value.environment.return_value = dict(os.environ)
        for patch in (mock.patch.object(verification, "ROOT", self.root),
                      mock.patch.object(verification.session, "Leases", return_value=leases),
                      mock.patch.object(verification.session, "verification_artifact_root",
                                        return_value=self.root / "artifacts/verification")):
            patch.start()
            self.addCleanup(patch.stop)

    def write_reports(self):
        for kind in ("files", "rules"):
            (self.root / f"benchmark_{kind}_2026_10_11_01_02_03.txt").write_text(kind)

    def test_refuses_existing_root_files_directories_and_symlinks(self):
        path = self.root / "benchmark_existing.txt"
        with mock.patch.object(verification.session, "supervise") as supervise:
            for kind in ("file", "directory", "symlink"):
                with self.subTest(kind=kind):
                    if kind == "file": path.write_text("existing")
                    elif kind == "directory": path.mkdir()
                    else: path.symlink_to(self.root / "missing")
                    with self.assertRaisesRegex(ValueError, "must be moved"):
                        verification.command_swiftlint_profile(self.arguments)
                    self.assertTrue(path.exists() or path.is_symlink())
                    if kind == "directory": path.rmdir()
                    else: path.unlink()
            supervise.assert_not_called()

    def test_collects_reports_after_failure_and_interruption_from_checkout(self):
        for interrupted in (False, True):
            with self.subTest(interrupted=interrupted):
                def run(command, **options):
                    self.assertEqual(options["cwd"], self.root)
                    self.assertNotIn("--working-directory", command)
                    self.write_reports()
                    if interrupted: raise KeyboardInterrupt
                    return 9
                with mock.patch.object(verification.session, "supervise", side_effect=run):
                    if interrupted:
                        with self.assertRaises(KeyboardInterrupt):
                            verification.command_swiftlint_profile(self.arguments)
                    else:
                        self.assertEqual(verification.command_swiftlint_profile(self.arguments), 9)
                self.assertEqual(len(list(self.output.glob("benchmark_*.txt"))), 2)
                self.assertEqual(list(self.root.glob("benchmark_*.txt")), [])
                for path in self.output.glob("benchmark_*.txt"): path.unlink()

    def test_leaves_relayed_output_to_drain_after_the_profile_lease(self):
        events = []
        entered = verification.session.Leases.return_value.__enter__.return_value

        class Recorded:
            def __enter__(self):
                return entered

            def __exit__(self, *_):
                events.append("release")

        def run(*_, **__):
            self.write_reports()
            return 0

        with mock.patch.object(verification.session, "Leases", side_effect=lambda *_, **__: Recorded()), \
                mock.patch.object(verification.session, "drain_console_relay", side_effect=lambda: events.append("drain")), \
                mock.patch.object(verification.session, "supervise", side_effect=run):
            self.assertEqual(verification.command_swiftlint_profile(self.arguments), 0)
        self.assertIn("release", events)
        self.assertNotIn("drain", events[:events.index("release")])

    def test_preserves_a_colliding_destination(self):
        self.output.mkdir(parents=True)
        destination = self.output / "benchmark_files_2026_10_11_01_02_03.txt"
        destination.write_text("existing destination")
        def run(*args, **kwargs):
            self.write_reports()
            return 0
        with mock.patch.object(verification.session, "supervise", side_effect=run):
            self.assertEqual(verification.command_swiftlint_profile(self.arguments), 2)
        self.assertEqual(destination.read_text(), "existing destination")
        self.assertEqual((self.root / destination.name).read_text(), "files")

    def test_missing_reports_are_reported_after_releasing_the_profile_lease(self):
        lease = verification.session.Leases.return_value
        stderr = mock.Mock()

        def write(message):
            self.assertTrue(lease.__exit__.called, message)
            return len(message)

        stderr.write.side_effect = write
        with mock.patch.object(verification.sys, "stderr", stderr), \
                mock.patch.object(verification.session, "supervise", return_value=0):
            self.assertEqual(verification.command_swiftlint_profile(self.arguments), 2)
        stderr.write.assert_any_call("SwiftLint profiling did not produce both benchmark reports.")


class VersionTests(unittest.TestCase):
    def test_minimum_version_accepts_patch_and_newer_major_versions(self) -> None:
        self.assertTrue(verification.version_at_least("26.6", "26.6"))
        self.assertTrue(verification.version_at_least("26.6.1", "26.6"))
        self.assertTrue(verification.version_at_least("27.0 beta", "26.6"))

    def test_minimum_version_rejects_older_versions(self) -> None:
        self.assertFalse(verification.version_at_least("26.5", "26.6"))
        self.assertFalse(verification.version_at_least("25.4.1", "26.6"))

    def test_run_ids_reject_path_components(self) -> None:
        arguments = argparse.Namespace(value="../shared")

        self.assertEqual(verification.command_run_id(arguments), 2)

    def test_default_developer_directory_ignores_xcode_select_and_beta(self) -> None:
        config = {"defaultDeveloperDirectory": "/Applications/Xcode.app/Contents/Developer"}
        with mock.patch.dict(verification.os.environ, {}, clear=True):
            candidates = verification.developer_dir_candidates(config)

        self.assertEqual(candidates, [pathlib.Path(config["defaultDeveloperDirectory"])])

    def test_explicit_developer_directory_is_authoritative(self) -> None:
        config = {"defaultDeveloperDirectory": "/Applications/Xcode.app/Contents/Developer"}
        environment = {
            "GITX_DEVELOPER_DIR": "/Applications/Explicit.app/Contents/Developer",
            "DEVELOPER_DIR": "/Applications/SelectedBeta.app/Contents/Developer",
        }
        with mock.patch.dict(verification.os.environ, environment, clear=True):
            candidates = verification.developer_dir_candidates(config)

        self.assertEqual(candidates, [pathlib.Path(environment["GITX_DEVELOPER_DIR"])])

    def test_standard_developer_directory_is_authoritative_without_explicit_pin(self) -> None:
        config = {"defaultDeveloperDirectory": "/Applications/Xcode.app/Contents/Developer"}
        environment = {"DEVELOPER_DIR": "/Volumes/Tools/Xcode.app/Contents/Developer"}
        with mock.patch.dict(verification.os.environ, environment, clear=True):
            candidates = verification.developer_dir_candidates(config)

        self.assertEqual(candidates, [pathlib.Path(environment["DEVELOPER_DIR"])])

    def test_xcode_application_bundle_paths_are_normalized_to_developer_directories(self) -> None:
        config = {"defaultDeveloperDirectory": "/Applications/Xcode.app"}
        with mock.patch.dict(
            verification.os.environ,
            {"DEVELOPER_DIR": "/Volumes/Tools/Xcode Beta.app"},
            clear=True,
        ):
            standard = verification.developer_dir_candidates(config)
        with mock.patch.dict(verification.os.environ, {}, clear=True):
            configured = verification.developer_dir_candidates(config)

        self.assertEqual(
            standard,
            [pathlib.Path("/Volumes/Tools/Xcode Beta.app/Contents/Developer")],
        )
        self.assertEqual(
            configured,
            [pathlib.Path("/Applications/Xcode.app/Contents/Developer")],
        )

    def test_xcode_application_bundle_suffix_is_case_insensitive(self) -> None:
        self.assertEqual(
            verification.normalize_developer_directory("/Applications/Xcode.BETA.APP"),
            pathlib.Path("/Applications/Xcode.BETA.APP/Contents/Developer"),
        )

    def test_unusable_explicit_developer_directory_does_not_fall_back(self) -> None:
        config = {
            "defaultDeveloperDirectory": "/Applications/Xcode.app/Contents/Developer",
            "minimumXcodeVersion": "26.6",
        }
        explicit = pathlib.Path("/Applications/Broken.app/Contents/Developer")
        environment = {
            "GITX_DEVELOPER_DIR": str(explicit),
            "DEVELOPER_DIR": "/Applications/Usable.app/Contents/Developer",
        }
        with mock.patch.dict(verification.os.environ, environment, clear=True), mock.patch.object(
            verification, "xcode_version", return_value=None
        ) as version:
            selected = verification.resolve_developer_dir(config)

        self.assertIsNone(selected)
        version.assert_called_once_with(explicit)


class PackageDoctorTests(unittest.TestCase):
    def test_hostless_packages_do_not_require_objectivegit_or_a_desktop(self):
        import check_test_build_contracts as contracts
        for scope, package in [("core", "GitXCore"), ("forgekit", "ForgeKit")]:
            with tempfile.TemporaryDirectory() as directory:
                root = pathlib.Path(directory)
                (root / package).mkdir()
                (root / package / "Package.swift").write_text("manifest")
                (root / package / "Package.resolved").write_text("{}")
                with mock.patch.object(verification, "ROOT", root), mock.patch.object(verification, "xcode_version", return_value=("27.0", "build")), mock.patch.object(contracts, "dependency_checks", side_effect=AssertionError("Hostless packages do not use ObjectiveGit")), mock.patch.object(verification.session, "desktop_checks", side_effect=AssertionError("Hostless tests do not own a desktop")):
                    checks, _ = verification.doctor_checks("test", pathlib.Path("/Xcode"), scope=scope)
                self.assertFalse(any(c["status"] == "failed" for c in checks), checks)
                self.assertFalse(any(c["name"] in {"workspace", "generated-libraries", "submodules"} for c in checks))



class ReceiptTests(unittest.TestCase):
    def test_malformed_recovery_paths_and_artifact_maps_fall_back_to_fresh_analysis(self):
        for field in ("scratchPath", "results", "analysisArtifacts", "buildPaths"):
            with self.subTest(field=field), tempfile.TemporaryDirectory() as directory:
                root = pathlib.Path(directory).resolve()
                scratch = root / "scratch"
                scratch.mkdir()
                inputs = {"root": str(root)}
                evidence = {"status": "valid", "inputsBefore": inputs, "inputsAfter": inputs,
                            "analyzerScratch": {"path": str(scratch), "identity": verification.session.tree_identity(scratch)},
                            "results": {}, "analysisArtifacts": {}}
                prior = {"schemaVersion": 2, "invocation": {"preset": "analyze"}, "buildPaths": {},
                         "steps": [{"name": "analyze", "status": "passed", "exitCode": 0, "log": "analyze.log"}],
                         "evidence": evidence}
                if field == "scratchPath": evidence["analyzerScratch"]["path"] = ["not-a-path"]
                elif field == "buildPaths": prior[field] = []
                else: evidence[field] = []
                prior_path, current_path = root / "prior.json", root / "current.json"
                prior_path.write_text(json.dumps(prior))
                current_path.write_text(json.dumps({"invocation": {"preset": "analyze"}}))
                with mock.patch.object(verification, "ROOT", root), mock.patch.object(verification.session, "inputs", return_value=inputs):
                    self.assertEqual(verification.command_resume_analyzer(argparse.Namespace(
                        prior=prior_path, current=current_path, allow_fresh=True)), 79)
                current = json.loads(current_path.read_text())
                self.assertEqual(current["analyzerRecovery"]["status"], "rejected")
                self.assertNotIn("reusedAnalyzerScratch", current)
                self.assertTrue(scratch.exists())

    def test_receipt_git_reads_use_selected_checkout_under_foreign_selectors(self):
        with tempfile.TemporaryDirectory() as directory:
            selected, foreign = [pathlib.Path(directory) / name for name in ("selected", "foreign")]
            for root in (selected, foreign):
                subprocess.run(["git", "init", "-q", "--initial-branch", root.name, root],
                               check=True, env=fixture_git_environment())
            raw = os.fsencode(selected) + "/untracked-λ\n.swift".encode()
            with open(raw, "wb") as handle:
                handle.write(b"selected bytes")
            expected = verification.untracked_content_fingerprint(selected)
            config = (foreign / ".git/config").read_bytes()
            with mock.patch.dict(os.environ, {"GIT_DIR": str(foreign / ".git"), "GIT_WORK_TREE": str(foreign),
                                              "GIT_INDEX_FILE": str(foreign / ".git/foreign-index")}):
                self.assertEqual(verification.git_output("symbolic-ref", "--short", "HEAD", cwd=selected), "selected")
                self.assertEqual(verification.untracked_content_fingerprint(selected), expected)
                with open(raw, "wb") as handle:
                    handle.write(b"changed selected bytes")
                self.assertNotEqual(verification.untracked_content_fingerprint(selected), expected)
            self.assertEqual((foreign / ".git/config").read_bytes(), config)
            self.assertFalse((foreign / ".git/foreign-index").exists())

    def test_failed_recovery_only_retains_unchanged_borrowed_scratch(self):
        for changed in (False, True):
            with self.subTest(changed=changed), tempfile.TemporaryDirectory() as directory:
                root = pathlib.Path(directory)
                scratch = root / "borrowed"
                scratch.mkdir()
                product = scratch / "compiler-product"
                product.write_text("admitted bytes")
                admitted = {"path": str(scratch), "identity": verification.session.tree_identity(scratch)}
                if changed:
                    product.write_text("changed bytes")
                log = root / "analyze.log"
                log.write_text("compiler diagnostics")
                path = root / "receipt.json"
                path.write_text(json.dumps({"runId": "recovery", "steps": [
                    {"name": "analyze", "status": "passed", "exitCode": 0, "log": str(log), "reusedFrom": "prior.json"}],
                    "artifacts": [], "toolchain": {"developerDir": "/Xcode", "xcodeVersion": "27", "xcodeBuild": "test"},
                    "invocation": {"preset": "analyze"}, "buildPaths": {"derivedData": str(scratch)},
                    "reusedAnalyzerScratch": admitted, "evidence": {"inputsBefore": {}}}))
                with mock.patch.object(verification, "ROOT", root), \
                        mock.patch.object(verification, "xcode_version", return_value=("27", "test")), \
                        mock.patch.object(verification.session, "inputs", return_value={}):
                    self.assertEqual(verification.command_receipt_finish(
                        argparse.Namespace(path=path, status="failed", exit_code=9)), 0)
                payload = json.loads(path.read_text())
                self.assertEqual(payload["exitCode"], 9)
                self.assertTrue(payload["finishedAt"])
                self.assertTrue(product.exists())
                if changed:
                    self.assertNotIn("analyzerScratch", payload["evidence"])
                    self.assertEqual(payload["analyzerRecovery"]["status"], "unavailable")
                else:
                    self.assertEqual(payload["evidence"]["analyzerScratch"], admitted)

    def test_finish_records_durable_analyzer_logs_and_diagnostics(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = pathlib.Path(directory)
            path = root / 'receipt.json'
            diagnostics = root / 'Results/Analyzer'
            diagnostics.mkdir(parents=True)
            (diagnostics / 'finding.plist').write_text('retained diagnostic')
            logs = []
            for name in ('analyze', 'analyzer-policy', 'swiftlint-analyze'):
                log = root / (name + '.log')
                log.write_text('passed analysis')
                logs.append({'name': name, 'status': 'passed', 'exitCode': 0, 'log': str(log)})
            path.write_text(json.dumps({'runId': 'analysis', 'steps': logs, 'artifacts': [],
                                       'toolchain': {'developerDir': '/Xcode', 'xcodeVersion': '27', 'xcodeBuild': 'test'},
                                       'invocation': {'preset': 'analyze'}, 'evidence': {'inputsBefore': {}}}))
            with mock.patch.object(verification, 'ROOT', root), \
                    mock.patch.object(verification, 'xcode_version', return_value=('27', 'test')), \
                    mock.patch.object(verification.session, 'inputs', return_value={}):
                self.assertEqual(verification.command_receipt_finish(argparse.Namespace(path=path, status='passed', exit_code=0)), 0)
            payload = json.loads(path.read_text())
            artifacts = payload['evidence']['analysisArtifacts']
            self.assertEqual(artifacts[str(diagnostics)], verification.session.tree_identity(diagnostics))
            self.assertEqual(verification.session.receipt_artifact_problems(payload, root), [])
            log.write_text('changed diagnostic')
            self.assertTrue(verification.session.receipt_artifact_problems(payload, root))

    def test_init_records_the_authenticated_long_lived_producer_and_resources(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = pathlib.Path(directory).resolve()
            path = root / "receipt.json"
            owner = {"runId": "owner", "pid": os.getpid(), "receipt": "outer.json",
                     "producer": verification.session.producer_identity()}
            resource = str(root / "products")
            with verification.session.Leases([resource], owner, root / "locks", inherited={}) as lease:
                with mock.patch.object(verification, "receipt_base", return_value={"status": "running"}), \
                        mock.patch.object(verification.session, "inputs", return_value={}), \
                        mock.patch.dict(os.environ, lease.environment(), clear=True):
                    verification.command_receipt_init(argparse.Namespace(path=path))
                payload = json.loads(path.read_text())
        self.assertEqual(payload["producer"], owner["producer"])
        self.assertEqual(payload["resources"], [resource])

    def test_init_keeps_unauthenticated_or_malformed_producer_ownership_uncertain(self) -> None:
        for ownership in ({"pid": 999999999, "started": "missing"}, ["invalid"], "malformed"):
            with self.subTest(ownership=ownership), tempfile.TemporaryDirectory() as directory:
                path = pathlib.Path(directory) / "receipt.json"
                environment = {"GITX_VERIFICATION_PRODUCER": json.dumps(ownership),
                               "GITX_RESOURCE_LEASES": json.dumps({"/products": {"socket": "/absent", "token": "forged"}})}
                with mock.patch.object(verification, "receipt_base", return_value={"status": "running"}), \
                        mock.patch.object(verification.session, "inputs", return_value={}), \
                        mock.patch.dict(os.environ, environment, clear=True):
                    verification.command_receipt_init(argparse.Namespace(path=path))
                payload = json.loads(path.read_text())
                self.assertIsNone(payload["producer"])
                self.assertEqual(payload["resources"], [])

    def test_init_preserves_running_status_input_evidence_and_build_paths(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            path = pathlib.Path(directory) / "receipt.json"
            environment = {"GITX_DERIVED_DATA": "/products", "GITX_SWIFTPM_BUILD_ROOT": "/packages",
                           "GITX_SOURCE_PACKAGE_CACHE": "/sources"}
            with mock.patch.object(verification, "receipt_base", return_value={"status": "running"}), \
                    mock.patch.object(verification.session, "inputs", return_value={"source": "before"}), \
                    mock.patch.dict(verification.os.environ, environment, clear=True):
                self.assertEqual(verification.command_receipt_init(argparse.Namespace(path=path)), 0)
            payload = json.loads(path.read_text())
        self.assertEqual(payload["schemaVersion"], 2)
        self.assertEqual(payload["artifactProofVersion"], verification.session.ARTIFACT_PROOF_VERSION)
        self.assertEqual(payload["status"], "running")
        self.assertEqual(payload["evidence"], {"status": "pending", "inputsBefore": {"source": "before"}})
        self.assertEqual(payload["buildPaths"], {"derivedData": "/products", "swiftPM": "/packages", "sourcePackages": "/sources"})

    def test_stage_disappearance_still_finalizes_receipt(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = pathlib.Path(directory).resolve()
            path = root / "artifacts/verification/stage/receipt.json"
            path.parent.mkdir(parents=True)
            original = {"runId": "stage", "status": "running", "steps": [],
                        "toolchain": {"developerDir": str(root), "xcodeVersion": "test", "xcodeBuild": "build"},
                        "invocation": {"preset": "build"},
                        "evidence": {"status": "pending", "inputsBefore": {}}}
            path.write_text(json.dumps(original))
            with mock.patch.object(verification, "ROOT", root), \
                    mock.patch.object(verification, "load_config", return_value={"artifactRoot": "artifacts/verification"}), \
                    mock.patch.object(verification, "xcode_version", return_value=("test", "build")), \
                    mock.patch.object(verification.session, "inputs", return_value={}):
                code = verification.command_receipt_finish(argparse.Namespace(path=path, status="passed", exit_code=0, record_staged_app=True))
            final = json.loads(path.read_text())
        self.assertEqual(code, 76)
        self.assertEqual(final["status"], "invalid")
        self.assertEqual(final["exitCode"], 76)
        self.assertTrue(final["finishedAt"])
        self.assertFalse(final["deliveryEligible"])

    def test_working_tree_fingerprint_includes_untracked_file_contents(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = pathlib.Path(directory)
            subprocess.run(["git", "init", "-q"], cwd=root, check=True)
            untracked = root / "untracked.txt"
            untracked.write_text("first contents\n")
            first = verification.working_tree_fingerprint(root)

            untracked.write_text("second contents\n")
            second = verification.working_tree_fingerprint(root)

        self.assertNotEqual(first, second)

    def test_secret_arguments_are_redacted_without_recording_the_environment(self) -> None:
        scrubbed = verification.scrub_arguments(
            ["build", "TOKEN=private", "--password", "also-private", "SAFE=value"]
        )

        self.assertEqual(
            scrubbed,
            ["build", "TOKEN=<redacted>", "--password", "<redacted>", "SAFE=value"],
        )

    def test_atomic_json_replaces_a_complete_document(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            path = pathlib.Path(directory) / "receipt.json"
            verification.atomic_json(path, {"schemaVersion": 1, "status": "running"})
            verification.atomic_json(path, {"schemaVersion": 1, "status": "passed"})

            payload = json.loads(path.read_text())

        self.assertEqual(payload, {"schemaVersion": 1, "status": "passed"})

    def test_artifacts_inside_the_repository_are_recorded_relatively(self) -> None:
        path = ROOT / "artifacts" / "verification" / "run" / "receipt.json"

        self.assertEqual(
            verification.relative_artifact(str(path)),
            "artifacts/verification/run/receipt.json",
        )

    def test_failed_command_step_has_machine_readable_failure_fields(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            path = pathlib.Path(directory) / "receipt.json"
            path.write_text('{"steps": [], "artifacts": []}')
            arguments = argparse.Namespace(
                path=path,
                name="smoke",
                status="failed",
                exit_code=65,
                duration=1.25,
                command=["xcodebuild", "build"],
                log=None,
                xcresult=None,
            )

            verification.command_receipt_step(arguments)
            step = json.loads(path.read_text())["steps"][0]

        self.assertEqual(step["failureCategory"], "command")
        self.assertIsNone(step["testCounts"])
        self.assertIsNone(step["coverage"])

    def test_receipt_step_preserves_missing_target_coverage_as_null(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = pathlib.Path(directory)
            receipt = root / "receipt.json"
            result = root / "result.xcresult"
            result.mkdir()
            receipt.write_text('{"steps": [], "artifacts": []}')
            arguments = argparse.Namespace(
                path=receipt,
                name="correctness",
                status="passed",
                exit_code=0,
                duration=2.5,
                command=["xcodebuild", "test"],
                log=None,
                xcresult=str(result),
            )
            summary = subprocess.CompletedProcess(
                [], 0, stdout='{"totalTestCount": 1, "passedTests": 1}', stderr=""
            )
            coverage = subprocess.CompletedProcess(
                [], 0, stdout='{"targets": [{"name": "Half Dark.app"}]}', stderr=""
            )

            with mock.patch.object(verification, "run", side_effect=[summary, coverage]):
                verification.command_receipt_step(arguments)
            step = json.loads(receipt.read_text())["steps"][0]

        self.assertEqual(step["coverage"], {"target": "Half Dark.app", "lineCoverage": None})

    def test_finish_discovers_durable_outputs_without_derived_data_internals(self) -> None:
        with tempfile.TemporaryDirectory(dir=ROOT) as directory:
            run_directory = pathlib.Path(directory)
            receipt = run_directory / "receipt.json"
            (run_directory / "Logs").mkdir()
            (run_directory / "Logs" / "build.log").write_text("log")
            (run_directory / "Results" / "test.xcresult" / "Data").mkdir(parents=True)
            (run_directory / "Results" / "test.xcresult" / "Data" / "payload").write_text("opaque")
            (run_directory / "DerivedData").mkdir()
            (run_directory / "DerivedData" / "object.o").write_text("opaque")
            (run_directory / "Products" / "GitXCoreBuild" / "out").mkdir(parents=True)
            (run_directory / "Products" / "GitXCoreBuild" / "out" / "object.o").write_text(
                "opaque"
            )
            (run_directory / "Products" / "GitX.xcarchive" / "Products").mkdir(parents=True)
            (run_directory / "Products" / "GitX.xcarchive" / "Info.plist").write_text("opaque")
            receipt.write_text(
                json.dumps(
                    {
                        "runId": "unit-test",
                        "_startedMonotonic": 0,
                        "artifacts": [],
                    }
                )
            )
            arguments = argparse.Namespace(
                path=receipt,
                status="passed",
                exit_code=0,
            )

            with mock.patch.object(verification, "ROOT", ROOT), mock.patch.object(
                verification, "load_config", return_value={"artifactRoot": "artifacts/verification"}
            ), mock.patch.object(verification, "atomic_json") as atomic_json:
                verification.command_receipt_finish(arguments)

            payload = atomic_json.call_args_list[0].args[1]

        self.assertTrue(any(path.endswith("/Logs/build.log") for path in payload["artifacts"]))
        self.assertTrue(any(path.endswith("/Results/test.xcresult") for path in payload["artifacts"]))
        self.assertTrue(any(path.endswith("/Products/GitX.xcarchive") for path in payload["artifacts"]))
        self.assertFalse(any("DerivedData" in path for path in payload["artifacts"]))
        self.assertFalse(any(path.endswith("/GitXCoreBuild/out/object.o") for path in payload["artifacts"]))
        self.assertFalse(any(path.endswith("/Data/payload") for path in payload["artifacts"]))


class DoctorTests(unittest.TestCase):
    def setUp(self) -> None:
        # Destination/toolchain fixtures must not require generated libraries
        # from a previous build of the real checkout.
        dependencies = mock.patch("check_test_build_contracts.dependency_checks", return_value=[])
        dependencies.start()
        self.addCleanup(dependencies.stop)

    def test_destination_matching_honors_every_requested_component(self) -> None:
        output = """
            { platform: macOS, arch: arm64, id: host, name: This Mac }
            { platform: macOS, arch: x86_64, id: translated, name: Rosetta }
        """

        self.assertTrue(
            verification.destination_is_available("platform=macOS,arch=arm64", output)
        )
        self.assertTrue(
            verification.destination_is_available("generic/platform=macOS", output)
        )
        self.assertFalse(
            verification.destination_is_available("platform=macOS,arch=arm64,name=Rosetta", output)
        )

    def test_destination_discovery_timeout_warns_for_build_mode(self) -> None:
        selected = pathlib.Path("/Applications/Xcode.app/Contents/Developer")
        disk_usage = mock.Mock(free=10_000_000_000)
        with mock.patch.object(verification, "xcode_version", return_value=("26.6", "Test")), mock.patch.object(
            verification.shutil, "which", return_value="/usr/bin/tool"
        ), mock.patch.object(verification.shutil, "disk_usage", return_value=disk_usage), mock.patch.object(
            verification, "git_output", return_value=""
        ), mock.patch.object(
            verification,
            "run",
            side_effect=subprocess.TimeoutExpired(["xcodebuild", "-showdestinations"], 90),
        ):
            payload = verification.doctor_payload(
                "build", selected, "platform=macOS,arch=arm64"
            )

        destination = next(check for check in payload["checks"] if check["name"] == "destination")
        self.assertEqual(destination["status"], "warning")
        self.assertEqual(payload["status"], "passed")

    def test_destination_mismatch_fails_for_build_mode(self) -> None:
        selected = pathlib.Path("/Applications/Xcode.app/Contents/Developer")
        disk_usage = mock.Mock(free=10_000_000_000)
        discovered = subprocess.CompletedProcess(
            [], 0, stdout="{ platform: macOS, arch: arm64 }", stderr=""
        )
        with mock.patch.object(verification, "xcode_version", return_value=("26.6", "Test")), mock.patch.object(
            verification.shutil, "which", return_value="/usr/bin/tool"
        ), mock.patch.object(verification.shutil, "disk_usage", return_value=disk_usage), mock.patch.object(
            verification, "git_output", return_value=""
        ), mock.patch.object(verification, "run", return_value=discovered):
            payload = verification.doctor_payload(
                "build", selected, "platform=macOS,arch=x86_64"
            )

        destination = next(check for check in payload["checks"] if check["name"] == "destination")
        self.assertEqual(destination["status"], "failed")
        self.assertEqual(payload["status"], "failed")

    def test_missing_supported_xcode_is_a_failed_check(self) -> None:
        with mock.patch.object(verification, "resolve_developer_dir", return_value=None), mock.patch.object(
            verification, "developer_dir_candidates", return_value=[]
        ), mock.patch.object(verification.shutil, "which", return_value="/usr/bin/tool"), mock.patch.object(
            verification, "git_output", return_value=""
        ):
            payload = verification.doctor_payload("build")

        self.assertEqual(payload["status"], "failed")
        self.assertEqual(payload["checks"][0]["name"], "xcode")
        self.assertEqual(payload["checks"][0]["status"], "failed")

    def test_config_names_every_shared_test_plan(self) -> None:
        plans = verification.load_config()["testPlans"]

        self.assertEqual(
            set(plans),
            {
                "correctness",
                "host-preflight",
                "ui-preflight",
                "ui",
                "address-undefined",
                "thread-sanitizer",
                "performance",
            },
        )


class WrapperContractTests(unittest.TestCase):
    def test_zero_test_execution_cannot_produce_passed_evidence(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            path = pathlib.Path(directory) / "receipt.json"
            result = pathlib.Path(directory) / "result.xcresult"
            result.mkdir()
            path.write_text(json.dumps({"steps": [], "artifacts": []}))
            arguments = argparse.Namespace(path=path, name="test:correctness", status="passed", exit_code=0,
                duration=.1, log=None, xcresult=str(result), command=["xcodebuild", "test-without-building"])
            def response(command, **kwargs):
                payload = {"totalTestCount": 0, "passedTests": 0, "failedTests": 0, "skippedTests": 0} if "summary" in command else {"targets": []}
                return subprocess.CompletedProcess(command, 0, json.dumps(payload), "")
            with mock.patch.object(verification, "run", side_effect=response):
                self.assertEqual(verification.command_receipt_step(arguments), 78)
            step = json.loads(path.read_text())["steps"][0]
            self.assertEqual(step["status"], "failed")
            self.assertEqual(step["failureCategory"], "test-selection-empty")

    def test_ui_preflight_selects_one_test_excluded_from_full_ui_plan(self) -> None:
        preflight = json.loads((ROOT / "GitXTests" / "GitXUIPreflight.xctestplan").read_text())
        full_ui = json.loads((ROOT / "GitXTests" / "GitXUI.xctestplan").read_text())
        scheme = (ROOT / "GitX.xcodeproj" / "xcshareddata" / "xcschemes" / "GitX.xcscheme").read_text()

        selected = preflight["testTargets"][0]["selectedTests"]
        skipped = full_ui["testTargets"][0]["skippedTests"]
        self.assertEqual(selected, ["GitXUIActivationPreflightTests/testRepositoryWindowActivates()"])
        self.assertEqual(skipped, selected)
        self.assertIn("container:GitXTests/GitXUIPreflight.xctestplan", scheme)

    def test_ui_wrapper_runs_preflight_before_full_plan(self) -> None:
        wrapper = (ROOT / "scripts" / "xcodebuild.sh").read_text()
        preflight = 'xcode_test ui-preflight "$preflight"'
        full_ui = 'xcode_test ui "$plan"'

        self.assertIn(preflight, wrapper)
        self.assertIn(full_ui, wrapper)
        self.assertLess(wrapper.index(preflight), wrapper.index(full_ui))
        self.assertIn("-maximum-test-execution-time-allowance 90", wrapper)

    def test_wrapper_owns_all_build_output_paths(self) -> None:
        wrapper = (ROOT / "scripts" / "xcodebuild.sh").read_text()

        self.assertIn('run_dir="$root/$artifact_root/$run_id"', wrapper)
        self.assertIn('-derivedDataPath "$derived_data"', wrapper)
        self.assertIn('-resultBundlePath "$result"', wrapper)
        self.assertIn("-clonedSourcePackagesDirPath", wrapper)
        self.assertIn("-archivePath", wrapper)
        self.assertIn("is managed by scripts/xcodebuild.sh", wrapper)

    def test_run_app_uses_the_named_build_preset(self) -> None:
        script = (ROOT / "scripts" / "run_app.sh").read_text()

        self.assertIn("xcodebuild.sh\" build --configuration Debug --stage-app", script)

    def test_run_app_isolates_forge_storage_with_the_harness_home(self) -> None:
        script = (ROOT / "scripts" / "run_app.sh").read_text()

        self.assertIn(
            '"GITX_UITEST_FORGE_STORAGE_ROOT=$isolated_home/Library/Application Support/GitX/Forge"',
            script,
        )

    def test_analyzer_receipt_finishes_before_temporary_derived_data_cleanup(self) -> None:
        wrapper = (ROOT / "scripts" / "xcodebuild.sh").read_text()
        finish_receipt = wrapper.split("finish_receipt() {", maxsplit=1)[1].split(
            "\n}\ntrap finish_receipt",
            maxsplit=1,
        )[0]

        self.assertLess(
            finish_receipt.index('receipt-finish "$receipt"'),
            finish_receipt.index('rm -rf -- "$analyzer_derived_data"'),
        )


if __name__ == "__main__":
    unittest.main()
