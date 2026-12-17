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
        for formatter_input in sorted(inputs.FORMATTER_INPUTS):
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


if __name__ == "__main__":
    unittest.main()
