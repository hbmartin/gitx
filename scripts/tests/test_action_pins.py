from __future__ import annotations

import http.server
import io
import pathlib
import tempfile
import threading
import unittest
import urllib.error
import urllib.request
from contextlib import redirect_stderr, redirect_stdout

import support  # noqa: F401  Puts scripts/ on the import path.
import check_action_pins as pins

CHECKOUT = "3d3c42e5aac5ba805825da76410c181273ba90b1"
CODEQL = "0123456789abcdef0123456789abcdef01234567"
SETUP_PYTHON = "fedcba9876543210fedcba9876543210fedcba98"
REUSABLE = "00112233445566778899aabbccddeeff00112233"
NOT_A_STEP = "ffffffffffffffffffffffffffffffffffffffff"
# The action-gh-release pin GitX's release job once named, which GitHub cannot find.
MISSING = "c12583777ecdfd3be55c69cf75464299dc01057e"

WORKFLOW = f"""\
jobs:
  build:
    steps:
      - uses: actions/checkout@{CHECKOUT} # v7.0.1
      - uses: ./.github/actions/local
      - uses: docker://alpine:3
      - uses: actions/cache@v6
      - name: Upload
        uses: github/codeql-action/upload-sarif@{CODEQL} # v4
      - uses: actions/checkout@{CHECKOUT} # v7
      - {{ uses: "actions/setup-python@{SETUP_PYTHON}" }}
      - run: |
          cat <<'EXAMPLE'
          - uses: example/not-a-step@{NOT_A_STEP}
          EXAMPLE
  reuse:
    uses: octo/workflows/.github/workflows/build.yml@{REUSABLE}
"""


class Response:
    def __init__(self, status: int) -> None:
        self.status = status

    def __enter__(self) -> "Response":
        return self

    def __exit__(self, *_: object) -> None:
        return None


class ActionPinTests(unittest.TestCase):
    def test_each_pinned_repository_and_commit_is_listed_once(self) -> None:
        self.assertEqual(
            pins.pinned_actions(WORKFLOW),
            [
                ("actions/checkout", CHECKOUT),
                ("github/codeql-action", CODEQL),
                ("actions/setup-python", SETUP_PYTHON),
                ("octo/workflows", REUSABLE),
            ],
        )

    def test_a_pin_github_cannot_find_fails_each_workflow_that_names_it(self) -> None:
        calls: list[tuple[str, str]] = []

        def resolve(repository: str, commit: str) -> bool:
            calls.append((repository, commit))
            return commit != MISSING

        with tempfile.TemporaryDirectory() as directory:
            release = f"  release:\n    steps:\n      - uses: softprops/action-gh-release@{MISSING} # v3\n"
            paths = []
            for name in ("Verify.yml", "BuildPR.yml"):
                path = pathlib.Path(directory, name)
                path.write_text(WORKFLOW + release)
                paths.append(path)

            failures = pins.check_paths(paths, resolve)

        self.assertEqual(
            failures,
            [f"{path}: softprops/action-gh-release@{MISSING} names no commit GitHub can find in "
             "softprops/action-gh-release" for path in paths],
        )
        self.assertEqual(sorted(calls), sorted(set(calls)), "each pin is looked up once")
        self.assertEqual(len(calls), 5)

    def test_github_answers_found_missing_or_an_error(self) -> None:
        requests: list[urllib.request.Request] = []

        def answering(status: int):
            def opener(request: urllib.request.Request, timeout: float) -> Response:
                requests.append(request)
                self.assertEqual(timeout, 30)
                if status == 200:
                    return Response(200)
                raise urllib.error.HTTPError(request.full_url, status, "answer", {}, io.BytesIO())

            return opener

        self.assertTrue(pins.github_resolver("token", answering(200))("actions/checkout", CHECKOUT))
        self.assertEqual(requests[-1].full_url, f"https://api.github.com/repos/actions/checkout/commits/{CHECKOUT}")
        self.assertEqual(requests[-1].get_header("Authorization"), "Bearer token")
        self.assertFalse(pins.github_resolver(None, answering(422))("softprops/action-gh-release", MISSING))
        self.assertIsNone(requests[-1].get_header("Authorization"))
        self.assertFalse(pins.github_resolver(None, answering(404))("gone/action", CHECKOUT))
        with self.assertRaises(urllib.error.HTTPError):
            pins.github_resolver(None, answering(403))("actions/checkout", CHECKOUT)

    def test_a_redirected_repository_fails_because_actions_will_not_follow_it(self) -> None:
        # The REST API redirects a renamed repository; GitHub Actions refuses to.
        moved_to = "https://api.github.com/repositories/42/commits/" + CHECKOUT

        def opener(request: urllib.request.Request, timeout: float) -> Response:
            raise urllib.error.HTTPError(request.full_url, 301, "Moved Permanently", {"Location": moved_to}, io.BytesIO())

        lookup = pins.github_resolver(None, opener)("old-owner/checkout", CHECKOUT)
        self.assertEqual(lookup, pins.Moved(moved_to))

        with tempfile.TemporaryDirectory() as directory:
            path = pathlib.Path(directory, "Verify.yml")
            path.write_text(f"jobs:\n  build:\n    steps:\n      - uses: old-owner/checkout@{CHECKOUT}\n")
            failures = pins.check_paths([path], lambda repository, commit: pins.Moved(moved_to))

        self.assertEqual(
            failures,
            [f"{path}: old-owner/checkout@{CHECKOUT}: GitHub redirects old-owner/checkout to {moved_to}, and "
             "Actions does not follow repository redirects; name the repository where it is now"],
        )

    def test_the_default_opener_does_not_follow_redirects(self) -> None:
        class Handler(http.server.BaseHTTPRequestHandler):
            def do_GET(self) -> None:
                if self.path.startswith("/repos/"):
                    self.send_response(301)
                    self.send_header("Location", "/repositories/42/commits/" + CHECKOUT)
                else:
                    self.send_response(200)
                self.send_header("Content-Length", "0")
                self.end_headers()

            def log_message(self, *_: object) -> None:
                return None

        server = http.server.HTTPServer(("127.0.0.1", 0), Handler)
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            api = f"http://127.0.0.1:{server.server_address[1]}"
            lookup = pins.github_resolver(None, api=api)("old-owner/checkout", CHECKOUT)
        finally:
            server.shutdown()
            server.server_close()
            thread.join()

        self.assertEqual(lookup, pins.Moved(f"{api}/repositories/42/commits/{CHECKOUT}"))

    def test_an_unreachable_api_is_an_error_not_a_pass(self) -> None:
        def unreachable(repository: str, commit: str) -> bool:
            raise urllib.error.URLError("offline")

        with tempfile.TemporaryDirectory() as directory:
            path = pathlib.Path(directory, "Verify.yml")
            path.write_text(WORKFLOW)
            stderr = io.StringIO()
            with redirect_stderr(stderr):
                status = pins.main([str(path)], resolve=unreachable)

        self.assertEqual(status, 2)
        self.assertIn("Could not ask GitHub about pinned actions", stderr.getvalue())

    def test_main_reads_yml_and_yaml_workflows_by_default(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            workflows = pathlib.Path(directory, ".github", "workflows")
            workflows.mkdir(parents=True)
            (workflows / "Verify.yml").write_text(WORKFLOW)
            (workflows / "Release.yaml").write_text(
                f"jobs:\n  release:\n    steps:\n      - uses: softprops/action-gh-release@{MISSING} # v3\n"
            )
            stderr = io.StringIO()
            with redirect_stderr(stderr):
                status = pins.main(["--root", directory], resolve=lambda repository, commit: commit != MISSING)

        self.assertEqual(status, 1)
        self.assertIn(f"Release.yaml: softprops/action-gh-release@{MISSING}", stderr.getvalue())

    def test_main_fails_on_a_missing_pin_and_passes_when_every_pin_resolves(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            path = pathlib.Path(directory, "Verify.yml")
            path.write_text(WORKFLOW)
            with redirect_stderr(io.StringIO()):
                self.assertEqual(pins.main([str(path)], resolve=lambda repository, commit: commit != CODEQL), 1)
            with redirect_stdout(io.StringIO()):
                self.assertEqual(pins.main([str(path)], resolve=lambda repository, commit: True), 0)


if __name__ == "__main__":
    unittest.main()
