from __future__ import annotations

import pathlib
import subprocess
import sys
import tempfile
import unittest

from support import ROOT, fixture_git_environment
import swift_format_inputs as inputs


class SwiftFormatInputsTests(unittest.TestCase):
    TRACKED = [
        "Classes/Old.swift",
        "GitXUITests/Journey.swift",
        "ForgeKit/Sources/GitHubForgeAdapter/Generated/Schema.graphql.swift",
        "External/Sparkle/Tool.swift",
        "README.md",
    ]

    def test_a_change_checks_only_its_own_first_party_swift_files(self) -> None:
        changed = [
            "Classes/New.swift",
            "GitXCore/Sources/GitXCore/Core.swift",
            "ForgeKit/Sources/GitHubForgeAdapter/Generated/Query.graphql.swift",
            "External/objective-git/Thing.swift",
            "scripts/verify_static.sh",
            "Classes/Header.h",
        ]

        self.assertEqual(
            inputs.select(changed, self.TRACKED), ["Classes/New.swift", "GitXCore/Sources/GitXCore/Core.swift"]
        )

    def test_a_formatter_change_checks_every_first_party_swift_file(self) -> None:
        # SwiftFormat reads a .swiftformat and a .swift-version in any folder above a file it formats.
        formatter_inputs = [
            "Mintfile",
            "scripts/run_pinned_tool.sh",
            ".swiftformat",
            "Classes/.swiftformat",
            "GitXCore/Sources/GitXCore/.swiftformat",
            ".swift-version",
            "Classes/.swift-version",
        ]
        for formatter_input in formatter_inputs:
            with self.subTest(formatter_input):
                self.assertEqual(
                    inputs.select([formatter_input, "Classes/New.swift"], self.TRACKED),
                    ["Classes/New.swift", "Classes/Old.swift", "GitXUITests/Journey.swift"],
                )

    def test_generated_graphql_is_never_format_checked(self) -> None:
        generated = "ForgeKit/Sources/GitHubForgeAdapter/Generated/Schema.graphql.swift"

        self.assertFalse(inputs.is_first_party_swift(generated))
        self.assertNotIn(generated, inputs.select([".swiftformat"], [generated]))

    def test_command_reads_the_change_from_git(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = pathlib.Path(directory)
            environment = fixture_git_environment()

            def git(*arguments: str) -> None:
                subprocess.run(["git", "-C", directory, *arguments], check=True, capture_output=True, env=environment)

            def write(name: str, text: str) -> None:
                path = root / name
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text(text)

            def run() -> subprocess.CompletedProcess[str]:
                command = [sys.executable, str(ROOT / "scripts" / "swift_format_inputs.py"), "HEAD", "--root", directory]
                return subprocess.run(command, capture_output=True, text=True, env=environment)

            git("init", "-q")
            git("config", "user.name", "Fixture")
            git("config", "user.email", "fixture@example.invalid")
            for name in ("Classes/Old one.swift", "Classes/Removed.swift", "GitXCore/Core.swift", ".swiftformat"):
                write(name, "let value = 1\n")
            git("add", ".")
            git("commit", "-qm", "Fixture")

            write("Classes/Old one.swift", "let value = 2\n")
            (root / "Classes/Removed.swift").unlink()
            write("GitXTests/New.swift", "let value = 3\n")
            result = run()
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(result.stdout.splitlines(), ["Classes/Old one.swift", "GitXTests/New.swift"])
            self.assertEqual(result.stderr, "")

            write(".swiftformat", "--indent 4\n")
            result = run()
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(
                result.stdout.splitlines(), ["Classes/Old one.swift", "GitXCore/Core.swift", "GitXTests/New.swift"]
            )
            self.assertIn("checking every first-party Swift file", result.stderr)


    def test_command_sees_nested_deleted_and_retyped_configuration(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = pathlib.Path(directory)
            environment = fixture_git_environment()

            def git(*arguments: str) -> None:
                subprocess.run(["git", "-C", directory, *arguments], check=True, capture_output=True, env=environment)

            def write(name: str, text: str) -> None:
                path = root / name
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text(text)

            def listed() -> list[str]:
                command = [sys.executable, str(ROOT / "scripts" / "swift_format_inputs.py"), "HEAD", "--root", directory]
                result = subprocess.run(command, capture_output=True, text=True, env=environment)
                self.assertEqual(result.returncode, 0, result.stderr)
                return result.stdout.splitlines()

            def commit() -> None:
                git("add", "-A")
                git("commit", "-qm", "Fixture")

            git("init", "-q")
            git("config", "user.name", "Fixture")
            git("config", "user.email", "fixture@example.invalid")
            for name in ("Classes/A.swift", "GitXCore/B.swift", "Classes/Gone.swift", ".swiftformat"):
                write(name, "let value = 1\n")
            write("Classes/.swift-version", "6.2\n")
            commit()
            everything = ["Classes/A.swift", "Classes/Gone.swift", "GitXCore/B.swift"]

            write("Classes/.swiftformat", "--indent 2\n")
            self.assertEqual(listed(), everything, "an added nested .swiftformat changes the rules")
            commit()

            (root / "Classes/.swiftformat").unlink()
            self.assertEqual(listed(), everything, "a deleted nested .swiftformat changes the rules")
            git("checkout", "--", "Classes/.swiftformat")

            write("Classes/.swift-version", "5.10\n")
            self.assertEqual(listed(), everything)
            git("checkout", "--", "Classes/.swift-version")

            (root / ".swiftformat").rename(root / "shared.swiftformat")
            (root / ".swiftformat").symlink_to("shared.swiftformat")
            (root / "Classes/Gone.swift").unlink()
            self.assertEqual(
                listed(),
                ["Classes/A.swift", "GitXCore/B.swift"],
                "a root configuration that became a symlink changes the rules; a deleted Swift file is not listed",
            )

    def test_null_output_keeps_a_name_holding_a_newline_whole(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = pathlib.Path(directory)
            environment = fixture_git_environment()

            def git(*arguments: str) -> None:
                subprocess.run(["git", "-C", directory, *arguments], check=True, capture_output=True, env=environment)

            name = "Classes/Two\nlines.swift"
            (root / "Classes").mkdir()
            (root / name).write_text("let value = 1\n")
            git("init", "-q")
            git("config", "user.name", "Fixture")
            git("config", "user.email", "fixture@example.invalid")
            git("add", ".")
            git("commit", "-qm", "Fixture")
            (root / name).write_text("let value = 2\n")

            command = [sys.executable, str(ROOT / "scripts" / "swift_format_inputs.py"), "-z", "HEAD", "--root", directory]
            result = subprocess.run(command, capture_output=True, env=environment)

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, name.encode() + b"\0")

    def test_static_verification_keeps_the_selected_paths_null_delimited(self) -> None:
        # The shell reads the selection as NUL-delimited names, as feedback passes them, so the two agree.
        script = (ROOT / "scripts" / "verify_static.sh").read_text()

        self.assertIn('python3 scripts/swift_format_inputs.py -z "$merge_base" >', script)
        self.assertIn("while IFS= read -r -d '' file; do", script)
        self.assertNotIn('swift_list=$(python3 scripts/swift_format_inputs.py', script)


if __name__ == "__main__":
    unittest.main()
