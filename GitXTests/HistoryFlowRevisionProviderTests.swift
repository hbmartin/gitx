import CryptoKit
import Darwin
import FlowDeltaAnalysis
import FlowDeltaCore
import Foundation
import GitXCore
import XCTest

// swift6-safety-justification: XCTest owns the case lifetime; cross-task result state lives in the locked ResultBox.
final class HistoryFlowRevisionProviderTests: XCTestCase, @unchecked Sendable {
    override func setUpWithError() throws {
        try super.setUpWithError()
        #if !DEBUG
            throw XCTSkip("The revision-provider harness is compiled into the Debug app only.")
        #endif
    }

    private enum InvocationResult {
        case success(RevisionComparison)
        case failure(String)
    }

    // swift6-safety-justification: NSLock protects every read and mutation of the result and continuation.
    private final class ResultBox: @unchecked Sendable {
        private let lock = NSLock()
        private var result: InvocationResult?
        private var continuation: CheckedContinuation<InvocationResult, Never>?
        let completed = XCTestExpectation(description: "Flow provider completed")

        var completedResult: InvocationResult? {
            lock.lock()
            defer { lock.unlock() }
            return result
        }

        func complete(_ result: InvocationResult) {
            lock.lock()
            self.result = result
            if let continuation {
                self.continuation = nil
                lock.unlock()
                continuation.resume(returning: result)
            } else {
                lock.unlock()
            }
            completed.fulfill()
        }

        func value() async -> InvocationResult {
            await withCheckedContinuation { continuation in
                lock.lock()
                if let result {
                    lock.unlock()
                    continuation.resume(returning: result)
                } else {
                    self.continuation = continuation
                    lock.unlock()
                }
            }
        }
    }

    private final class RepositoryFixture {
        let url: URL
        private let inheritedEnvironment: [String: String]

        init(
            name: String = "gitx-history-flow-provider-\(UUID().uuidString)",
            inheritedEnvironment: [String: String] = ProcessInfo.processInfo.environment
        ) throws {
            self.inheritedEnvironment = inheritedEnvironment
            url = GitXTestGitEnvironment.temporaryDirectory.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            _ = try git(["init", "-q"])
            _ = try git(["config", "user.name", "GitX Tests"])
            _ = try git(["config", "user.email", "gitx-tests@example.invalid"])
        }

        func remove() {
            try? FileManager.default.removeItem(at: url)
        }

        func write(_ contents: String, to path: String) throws {
            let destination = url.appendingPathComponent(path)
            try FileManager.default.createDirectory(
                at: destination.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try contents.write(to: destination, atomically: true, encoding: .utf8)
        }

        /// Puts `contents` on the index at `path` without writing it to the working tree, which may not hold two
        /// paths that differ only in case or in the spelling of a name. The path goes to Git on standard input,
        /// because `Process` decomposes the arguments it passes.
        func stage(_ contents: String, at path: String) throws {
            let file = url.appendingPathComponent(".git/staged-\(UUID().uuidString)")
            try contents.write(to: file, atomically: false, encoding: .utf8)
            defer { try? FileManager.default.removeItem(at: file) }
            let blob = try git(["hash-object", "-w", file.path]).trimmingCharacters(in: .whitespacesAndNewlines)
            try "100644 \(blob)\t\(path)\n".write(to: file, atomically: false, encoding: .utf8)
            try git(["update-index", "--index-info"], standardInput: file)
        }

        /// Drops `path` from the index without touching the working tree, naming it on standard input as `stage` does.
        func unstage(_ path: String) throws {
            try updateIndex("0 \(String(repeating: "0", count: 40))\t\(path)\n")
        }

        /// Replaces the index entry at `path` with the three stages of an unresolved conflict.
        func conflict(at path: String) throws {
            var entries = "0 \(String(repeating: "0", count: 40))\t\(path)\n"
            for stage in 1 ... 3 {
                let file = url.appendingPathComponent(".git/conflict-\(UUID().uuidString)")
                try "let side = \(stage)\n".write(to: file, atomically: false, encoding: .utf8)
                defer { try? FileManager.default.removeItem(at: file) }
                let blob = try git(["hash-object", "-w", file.path]).trimmingCharacters(in: .whitespacesAndNewlines)
                entries += "100644 \(blob) \(stage)\t\(path)\n"
            }
            try updateIndex(entries)
        }

        private func updateIndex(_ entries: String) throws {
            let file = url.appendingPathComponent(".git/index-info-\(UUID().uuidString)")
            try entries.write(to: file, atomically: false, encoding: .utf8)
            defer { try? FileManager.default.removeItem(at: file) }
            try git(["update-index", "--index-info"], standardInput: file)
        }

        @discardableResult
        func commit(_ message: String) throws -> String {
            _ = try git(["add", "-A"])
            _ = try git(["commit", "-q", "-m", message])
            return try git(["rev-parse", "HEAD"]).trimmingCharacters(in: .whitespacesAndNewlines)
        }

        @discardableResult
        func git(_ arguments: [String], standardInput: URL? = nil) throws -> String {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            let input = try standardInput.map { try FileHandle(forReadingFrom: $0) }
            defer { try? input?.close() }
            if let input {
                process.standardInput = input
            }
            process.arguments = [
                "-C", url.path,
                "-c", "commit.gpgsign=false",
                "-c", "core.hooksPath=/dev/null",
            ] + arguments
            var environment = inheritedEnvironment.filter { !$0.key.hasPrefix("GIT_") }
            environment["GIT_CONFIG_GLOBAL"] = "/dev/null"
            environment["GIT_CONFIG_NOSYSTEM"] = "1"
            process.environment = environment
            let output = Pipe()
            process.standardOutput = output
            process.standardError = output
            try process.run()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            let text = String(decoding: data, as: UTF8.self)
            guard process.terminationStatus == 0 else {
                throw NSError(
                    domain: "HistoryFlowRevisionProviderTests.Git",
                    code: Int(process.terminationStatus),
                    userInfo: [NSLocalizedDescriptionKey: text]
                )
            }
            return text
        }
    }

    func testFixtureGitIgnoresInheritedRepositorySelectors() throws {
        var environment = ProcessInfo.processInfo.environment
        environment["GIT_DIR"] = "/nonexistent/gitx-fixture-git-dir"
        environment["GIT_WORK_TREE"] = "/nonexistent/gitx-fixture-work-tree"
        environment["GIT_INDEX_FILE"] = "/nonexistent/gitx-fixture-index"
        let fixture = try RepositoryFixture(inheritedEnvironment: environment)
        defer { fixture.remove() }

        try fixture.write("fixture\n", to: "File.txt")
        XCTAssertFalse(try fixture.commit("Commit under poisoned repository environment").isEmpty)
    }

    func testFixtureGitIgnoresInheritedSigningAndHooks() throws {
        let root = GitXTestGitEnvironment.temporaryDirectory
            .appendingPathComponent("gitx-history-flow-poison-\(UUID().uuidString)", isDirectory: true)
        let hooks = root.appendingPathComponent("hooks", isDirectory: true)
        try FileManager.default.createDirectory(at: hooks, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let hook = hooks.appendingPathComponent("pre-commit")
        try "#!/bin/sh\nexit 55\n".write(to: hook, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hook.path)
        let globalConfig = root.appendingPathComponent("config")
        try "[commit]\n\tgpgsign = true\n[core]\n\thooksPath = \(hooks.path)\n"
            .write(to: globalConfig, atomically: true, encoding: .utf8)
        var environment = ProcessInfo.processInfo.environment
        environment["GIT_CONFIG_GLOBAL"] = globalConfig.path
        let fixture = try RepositoryFixture(inheritedEnvironment: environment)
        defer { fixture.remove() }

        try fixture.write("fixture\n", to: "File.txt")
        XCTAssertFalse(try fixture.commit("Commit without inherited signing or hooks").isEmpty)
    }

    func testRealRepositoryComparisonLoadsAddedDeletedModifiedAndRenamedFiles() async throws {
        let fixture = try RepositoryFixture()
        defer { fixture.remove() }
        try fixture.write("let modified = 1\n", to: "Modified.swift")
        try fixture.write("let deleted = true\n", to: "Deleted.swift")
        try fixture.write("let renamed = true\n", to: "Before.swift")
        let base = try fixture.commit("base")
        try fixture.write("let modified = 2\n", to: "Modified.swift")
        try FileManager.default.removeItem(at: fixture.url.appendingPathComponent("Deleted.swift"))
        _ = try fixture.git(["mv", "Before.swift", "After.swift"])
        try fixture.write("let added = true\n", to: "Added.swift")
        let target = try fixture.commit("target")

        let comparison = try await successfulComparison(repositoryURL: fixture.url, base: base, target: target)
        let files = Dictionary(uniqueKeysWithValues: comparison.files.map { ($0.path, $0) })

        XCTAssertEqual(comparison.base.value, base)
        XCTAssertEqual(comparison.target.value, target)
        XCTAssertEqual(Set(files.keys), ["Added.swift", "After.swift", "Deleted.swift", "Modified.swift"])
        XCTAssertNil(files["Added.swift"]?.old)
        XCTAssertEqual(files["Added.swift"]?.new?.text, "let added = true\n")
        XCTAssertEqual(files["Deleted.swift"]?.old?.text, "let deleted = true\n")
        XCTAssertNil(files["Deleted.swift"]?.new)
        XCTAssertEqual(files["After.swift"]?.old?.path, "Before.swift")
        XCTAssertEqual(files["After.swift"]?.new?.path, "After.swift")
        XCTAssertEqual(files["Modified.swift"]?.old?.text, "let modified = 1\n")
        XCTAssertEqual(files["Modified.swift"]?.new?.text, "let modified = 2\n")
    }

    /// Each file carries its `git diff -U0`, so the source gutter marks
    /// changes outside any function, such as an import, and where lines were
    /// deleted, which the function deltas alone cannot show.
    func testTheSourceGutterMarksChangesOutsideFunctionsAndDeletedLines() async throws {
        let fixture = try RepositoryFixture()
        defer { fixture.remove() }
        let function = "func shippingTotal() -> Int {\n    return 1\n}\n"
        try fixture.write("import Foundation\n// Shipping\n\n" + function + "\nlet removedA = 1\nlet removedB = 2\n", to: "Shipping.swift")
        let base = try fixture.commit("base")
        try fixture.write("import AppKit\n// Shipping\n\n" + function, to: "Shipping.swift")
        let target = try fixture.commit("target")

        let comparison = try await successfulComparison(repositoryURL: fixture.url, base: base, target: target)
        let report = try FlowDeltaAnalyzer().analyze(comparison)
        let file = try XCTUnwrap(report.files.first)
        let marks = try XCTUnwrap(FlowSourceMarks(file: file, side: .target)).marks

        XCTAssertTrue(file.comparison.unifiedDiff?.contains("@@ -1 +1 @@") == true, file.comparison.unifiedDiff ?? "no diff")
        XCTAssertTrue(marks.contains(FlowSourceMark(kind: .modified, line: 0)), "The changed import is marked: \(marks)")
        XCTAssertTrue(marks.contains(FlowSourceMark(kind: .removed, line: 6, isBetweenLines: true)),
                      "The deleted lines are marked where they were cut: \(marks)")
        let baseMarks = try XCTUnwrap(FlowSourceMarks(file: file, side: .base)).marks
        XCTAssertEqual(baseMarks.filter { $0.kind == .removed }.map(\.line), [6, 7, 8], "The base side marks each deleted line")
    }

    /// The gutter marks the working tree text Flow shows. Git diffs a working
    /// tree file after its clean filter, which here drops a header line, so
    /// Git's own diff would put the change a line too high.
    func testTheGutterMarksTheTextShownWhenACleanFilterChangesIt() async throws {
        let fixture = try RepositoryFixture()
        defer { fixture.remove() }
        try fixture.git(["config", "filter.strip.clean", "sed 1d"])
        try fixture.git(["config", "filter.strip.smudge", "cat"])
        try fixture.write("*.swift filter=strip\n", to: ".gitattributes")
        let body = "import Foundation\nfunc total() -> Int {\n    return 1\n}\n"
        try fixture.write("// generated\n" + body, to: "Total.swift")
        try fixture.commit("base")
        try fixture.write("// generated\n" + body.replacingOccurrences(of: "return 1", with: "return 2"), to: "Total.swift")

        let loaded = try await uncommittedComparison(repositoryURL: fixture.url, base: "HEAD", target: "WORKTREE")
        let report = try FlowDeltaAnalyzer().analyze(loaded.comparison)
        let file = try XCTUnwrap(report.files.first)
        let marks = try XCTUnwrap(FlowSourceMarks(file: file, side: .target)).marks

        XCTAssertEqual(file.comparison.old?.text, body, "Git stores the filtered text")
        XCTAssertTrue(marks.contains(FlowSourceMark(kind: .added, line: 0)), "The header is new to the text shown: \(marks)")
        XCTAssertTrue(marks.contains(FlowSourceMark(kind: .modified, line: 3)), "return 2 is on line 4 of the text shown: \(marks)")
        XCTAssertFalse(marks.contains(FlowSourceMark(kind: .modified, line: 2)), "Git's filtered diff names line 3: \(marks)")
    }

    /// A CRLF file's patch keeps each hunk, so the gutter marks every change.
    func testTheGutterMarksEveryHunkOfCRLFSource() async throws {
        let fixture = try RepositoryFixture()
        defer { fixture.remove() }
        let source = "func total() -> Int {\r\n    return 1\r\n}\r\n\r\nlet x = 1\r\nlet y = 2\r\n"
        try fixture.write(source, to: "Total.swift")
        let base = try fixture.commit("base")
        let changed = source.replacingOccurrences(of: "return 1", with: "return 2").replacingOccurrences(of: "y = 2", with: "y = 3")
        try fixture.write(changed, to: "Total.swift")
        let target = try fixture.commit("target")

        let comparison = try await successfulComparison(repositoryURL: fixture.url, base: base, target: target)
        let report = try FlowDeltaAnalyzer().analyze(comparison)
        let marks = try XCTUnwrap(FlowSourceMarks(file: XCTUnwrap(report.files.first), side: .target)).marks

        XCTAssertTrue(marks.contains(FlowSourceMark(kind: .modified, line: 1)), "\(marks)")
        XCTAssertTrue(marks.contains(FlowSourceMark(kind: .modified, line: 5)), "The second hunk is kept: \(marks)")
    }

    /// The gutter reads every line of a hunk as changed, so a file's patch has
    /// no context lines whatever Git's settings: `diff.interHunkContext` would
    /// join nearby hunks with the lines between them, and `GIT_DIFF_OPTS`
    /// would override `-U0`. A relative `diff.orderFile` names a file the
    /// patch's temporary folder lacks, which would leave no patch at all.
    func testTheGutterPatchHasNoContextWhateverGitsSettings() async throws {
        let fixture = try RepositoryFixture()
        defer { fixture.remove() }
        try fixture.write("let a = 1\nlet b = 2\nlet c = 3\nlet d = 4\nlet e = 5\n", to: "Values.swift")
        let base = try fixture.commit("base")
        try fixture.write("let a = 10\nlet b = 2\nlet c = 30\nlet d = 4\nlet e = 5\n", to: "Values.swift")
        let target = try fixture.commit("target")
        // The order file exists at the top of the working tree, where Git reads a relative one for the repository.
        try fixture.write("*.swift\n", to: ".diff-order")
        let settings = [
            ["GIT_CONFIG_COUNT": "1", "GIT_CONFIG_KEY_0": "diff.interHunkContext", "GIT_CONFIG_VALUE_0": "10"],
            ["GIT_DIFF_OPTS": "--unified=3"],
            ["GIT_CONFIG_COUNT": "1", "GIT_CONFIG_KEY_0": "diff.orderFile", "GIT_CONFIG_VALUE_0": ".diff-order"],
        ]

        for environment in settings {
            let comparison = try await withEnvironment(environment) {
                try await successfulComparison(repositoryURL: fixture.url, base: base, target: target)
            }

            let diff = try XCTUnwrap(comparison.files.first?.unifiedDiff, "\(environment)")
            let lines = diff.split(separator: "\n")
            let hunks = lines.filter { $0.hasPrefix("@@ ") }
            XCTAssertEqual(hunks.count, 2, "\(environment): \(diff)")
            XCTAssertTrue(hunks.first?.hasPrefix("@@ -1 +1 @@") == true, "\(environment): \(diff)")
            XCTAssertTrue(hunks.last?.hasPrefix("@@ -3 +3 @@") == true, "\(environment): \(diff)")
            XCTAssertFalse(lines.contains { $0.hasPrefix(" ") }, "\(environment): \(diff)")
        }
    }

    /// A file's diff only adds gutter marks: when Git cannot produce it, the
    /// file is still compared, and the gutter marks what the function deltas show.
    func testAFailedUnifiedDiffLeavesTheFileComparedWithoutOne() async throws {
        let fixture = try RepositoryFixture()
        defer { fixture.remove() }
        try fixture.write("let value = 1\n", to: "Value.swift")
        let base = try fixture.commit("base")
        try fixture.write("let value = 2\n", to: "Value.swift")
        let target = try fixture.commit("target")
        let executable = try makeExecutableScript(in: fixture, name: "git-no-unified-diff", body: """
        case " $* " in
          *" -U0 "*) echo "fatal: forced unified diff failure" >&2; exit 128 ;;
        esac
        exec /usr/bin/git "$@"
        """)

        let comparison = try await successfulComparison(
            repositoryURL: fixture.url, gitExecutableURL: executable, base: base, target: target
        )

        XCTAssertEqual(comparison.files.map(\.path), ["Value.swift"])
        XCTAssertEqual(comparison.files.first?.new?.text, "let value = 2\n")
        XCTAssertNil(comparison.files.first?.unifiedDiff)
    }

    // MARK: Uncommitted changes

    /// The three scopes of the Uncommitted Changes row compare HEAD, the
    /// index and the working tree: untracked files count only against a commit.
    func testUncommittedScopesCompareTheSidesTheyName() async throws {
        let fixture = try RepositoryFixture()
        defer { fixture.remove() }
        try fixture.write("let a = 1\n", to: "A.swift")
        try fixture.write("let b = 1\n", to: "B.swift")
        let head = try fixture.commit("base")
        try fixture.write("let a = 2\n", to: "A.swift")
        try fixture.git(["add", "A.swift"])
        try fixture.write("let a = 3\n", to: "A.swift")
        try fixture.write("let b = 2\n", to: "B.swift")
        try fixture.write("let c = 1\n", to: "C.swift")

        let all = try await uncommittedComparison(repositoryURL: fixture.url, base: "HEAD", target: "WORKTREE")
        let staged = try await uncommittedComparison(repositoryURL: fixture.url, base: "HEAD", target: "INDEX")
        let unstaged = try await uncommittedComparison(repositoryURL: fixture.url, base: "INDEX", target: "WORKTREE")

        XCTAssertEqual(all.comparison.base.value, head)
        XCTAssertEqual(all.comparison.target, .workingTree)
        XCTAssertEqual(texts(all.comparison), [
            "A.swift": ["let a = 1\n", "let a = 3\n"],
            "B.swift": ["let b = 1\n", "let b = 2\n"],
            "C.swift": [nil, "let c = 1\n"],
        ])
        XCTAssertEqual(staged.comparison.target, .index)
        XCTAssertEqual(texts(staged.comparison), ["A.swift": ["let a = 1\n", "let a = 2\n"]])
        XCTAssertEqual(unstaged.comparison.base, .index)
        XCTAssertEqual(texts(unstaged.comparison), [
            "A.swift": ["let a = 2\n", "let a = 3\n"],
            "B.swift": ["let b = 1\n", "let b = 2\n"],
        ], "Untracked files are not unstaged changes")
        let diffs = Dictionary(uniqueKeysWithValues: all.comparison.files.map { ($0.path, $0.unifiedDiff ?? "") })
        XCTAssertTrue(diffs["A.swift"]?.contains("+let a = 3") == true, diffs["A.swift"] ?? "")
        XCTAssertTrue(diffs["C.swift"]?.contains("+let c = 1") == true, "An untracked file diffs against nothing")
        XCTAssertTrue(
            unstaged.comparison.files.first { $0.path == "A.swift" }?.unifiedDiff?.contains("-let a = 2") == true,
            "The unstaged diff starts from the index"
        )
        XCTAssertEqual(all.diagnostics, [])
    }

    /// Paths are relative to the top level whichever folder of the working
    /// tree the window opened, as Git lists them.
    func testUncommittedChangesAreReadFromTheTopLevel() async throws {
        let fixture = try RepositoryFixture()
        defer { fixture.remove() }
        try fixture.write("let a = 1\n", to: "Sources/A.swift")
        try fixture.commit("base")
        try fixture.write("let a = 2\n", to: "Sources/A.swift")
        try fixture.write("let b = 1\n", to: "Root.swift")

        let loaded = try await uncommittedComparison(
            repositoryURL: fixture.url.appendingPathComponent("Sources", isDirectory: true), base: "HEAD", target: "WORKTREE"
        )

        XCTAssertEqual(Set(loaded.comparison.files.map(\.path)), ["Sources/A.swift", "Root.swift"])
    }

    /// A file the index stopped tracking but that is still on disk is
    /// compared with its committed text, as FlowDelta's reader does, rather
    /// than reported deleted and added.
    func testAnUntrackedFileOverAStagedDeletionIsAModification() async throws {
        let fixture = try RepositoryFixture()
        defer { fixture.remove() }
        try fixture.write("let d = 1\n", to: "D.swift")
        try fixture.commit("base")
        try fixture.git(["rm", "-q", "--cached", "D.swift"])
        try fixture.write("let d = 2\n", to: "D.swift")

        let loaded = try await uncommittedComparison(repositoryURL: fixture.url, base: "HEAD", target: "WORKTREE")

        XCTAssertEqual(texts(loaded.comparison), ["D.swift": ["let d = 1\n", "let d = 2\n"]])
        XCTAssertEqual(loaded.comparison.files.first?.old?.path, "D.swift")
    }

    /// Git stores a symbolic link as its target path, so the working tree
    /// side reads the link rather than the file it points to.
    func testAWorkingTreeSymbolicLinkIsReadAsItsTargetPath() async throws {
        let fixture = try RepositoryFixture()
        defer { fixture.remove() }
        try fixture.write("let old = 1\n", to: "Old.swift")
        try fixture.write("let new = 1\n", to: "New.swift")
        try FileManager.default.createSymbolicLink(
            atPath: fixture.url.appendingPathComponent("Link.swift").path, withDestinationPath: "Old.swift"
        )
        try fixture.commit("base")
        try FileManager.default.removeItem(at: fixture.url.appendingPathComponent("Link.swift"))
        try FileManager.default.createSymbolicLink(
            atPath: fixture.url.appendingPathComponent("Link.swift").path, withDestinationPath: "New.swift"
        )

        let loaded = try await uncommittedComparison(repositoryURL: fixture.url, base: "HEAD", target: "WORKTREE")

        XCTAssertEqual(texts(loaded.comparison), ["Link.swift": ["Old.swift", "New.swift"]])
    }

    /// Git reports a file that became a symbolic link, or a link that became
    /// a file, as a type change (T): one path, compared on both sides, in
    /// every scope and between commits.
    func testTypeChangesAreComparedInEveryScopeAndBetweenCommits() async throws {
        let fixture = try RepositoryFixture()
        defer { fixture.remove() }
        try fixture.write("let config = 1\n", to: "Config.swift")
        try fixture.write("let other = 1\n", to: "Other.swift")
        let link = fixture.url.appendingPathComponent("Link.swift")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "Config.swift")
        let base = try fixture.commit("base")
        // A file becomes a link, staged; a link becomes a file, not staged.
        try FileManager.default.removeItem(at: fixture.url.appendingPathComponent("Config.swift"))
        try FileManager.default.createSymbolicLink(
            atPath: fixture.url.appendingPathComponent("Config.swift").path, withDestinationPath: "Other.swift"
        )
        try fixture.git(["add", "Config.swift"])
        try FileManager.default.removeItem(at: link)
        try fixture.write("let link = 1\n", to: "Link.swift")

        let all = try await uncommittedComparison(repositoryURL: fixture.url, base: "HEAD", target: "WORKTREE")
        let staged = try await uncommittedComparison(repositoryURL: fixture.url, base: "HEAD", target: "INDEX")
        let unstaged = try await uncommittedComparison(repositoryURL: fixture.url, base: "INDEX", target: "WORKTREE")

        let fileToLink = ["let config = 1\n", "Other.swift"]
        let linkToFile = ["Config.swift", "let link = 1\n"]
        XCTAssertEqual(texts(all.comparison), ["Config.swift": fileToLink, "Link.swift": linkToFile])
        XCTAssertEqual(texts(staged.comparison), ["Config.swift": fileToLink])
        XCTAssertEqual(texts(unstaged.comparison), ["Link.swift": linkToFile])

        try fixture.git(["add", "Link.swift"])
        let target = try fixture.commit("change types")
        let commits = try await uncommittedComparison(repositoryURL: fixture.url, base: base, target: target)
        XCTAssertEqual(texts(commits.comparison), ["Config.swift": fileToLink, "Link.swift": linkToFile])
    }

    /// The changed-file list is read in Git's raw format, which names both sides' objects. GitX asks for them
    /// abbreviated whatever the repository's `core.abbrev` says, which leaves room for a comparison with tens of
    /// thousands of changes outside the analyzed languages: here, full object names would push the list past its
    /// limit before the one source file among them was reached.
    func testAComparisonWithManyChangesOutsideTheAnalyzedLanguagesReachesItsSourceFile() async throws {
        let fixture = try RepositoryFixture()
        defer { fixture.remove() }
        try fixture.git(["config", "core.abbrev", "no"])
        // Paths of 251 bytes, in a component short enough for any file system.
        let records = (0 ..< 75000).map {
            String(format: "data/generated/fixtures/records/batch-%02d/record-%06d-", $0 % 100, $0)
                + String(repeating: "n", count: 189) + ".json"
        }
        func blob(_ mark: Int, _ text: String) -> String {
            "blob\nmark :\(mark)\ndata \(text.utf8.count)\n\(text)\n"
        }
        func commit(_ mark: Int, parent: Int?, record: Int, source: Int) -> String {
            let message = "commit \(mark)"
            return "commit refs/heads/flow-many-files\nmark :\(mark)\n"
                + "committer GitX Tests <gitx-tests@example.invalid> 1700000000 +0000\n"
                + "data \(message.utf8.count)\n\(message)\n"
                + (parent.map { "from :\($0)\n" } ?? "")
                + records.map { "M 100644 :\(record) \($0)\n" }.joined()
                + "M 100644 :\(source) Sources/Only.swift\n"
        }
        let stream = blob(1, "{\"v\":1}\n") + blob(2, "{\"v\":2}\n") + blob(3, "let only = 1\n") + blob(4, "let only = 2\n")
            + commit(10, parent: nil, record: 1, source: 3) + commit(11, parent: 10, record: 2, source: 4)
        let input = GitXTestGitEnvironment.temporaryDirectory.appendingPathComponent("fast-import-\(UUID().uuidString)")
        try Data(stream.utf8).write(to: input)
        defer { try? FileManager.default.removeItem(at: input) }
        try fixture.git(["fast-import", "--quiet"], standardInput: input)
        let base = try fixture.git(["rev-parse", "flow-many-files~1"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let target = try fixture.git(["rev-parse", "flow-many-files"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let fullList = try fixture.git(["diff", "--raw", "-z", base, target])
        // `HistoryFlowRevisionProvider.maximumRawDiffOutputBytes`: full object names do not fit.
        XCTAssertGreaterThan(fullList.utf8.count, 24 * 1024 * 1024)

        let comparison = try await successfulComparison(repositoryURL: fixture.url, base: base, target: target)

        XCTAssertEqual(texts(comparison), ["Sources/Only.swift": ["let only = 1\n", "let only = 2\n"]])
    }

    /// A file that became a submodule is compared as deleted: the submodule's
    /// commit is not among the repository's objects, and reading it as a
    /// file would end the review of every other file.
    func testAFileThatBecameASubmoduleIsComparedAsDeleted() async throws {
        let fixture = try RepositoryFixture()
        defer { fixture.remove() }
        try fixture.write("let library = 1\n", to: "Library.swift")
        try fixture.write("let other = 1\n", to: "Other.swift")
        let base = try fixture.commit("base")
        try fixture.git(["rm", "-q", "Library.swift"])
        // A commit of another repository, which this one does not have.
        let submoduleCommit = String(repeating: "1", count: 40)
        try fixture.git(["update-index", "--add", "--cacheinfo", "160000,\(submoduleCommit),Library.swift"])
        try fixture.write("let other = 2\n", to: "Other.swift")
        try fixture.git(["add", "Other.swift"])

        let staged = try await uncommittedComparison(repositoryURL: fixture.url, base: "HEAD", target: "INDEX")
        // Commit the index as it is: `git add -A` would unstage the gitlink, which has no folder on disk.
        try fixture.git(["commit", "-q", "-m", "vendor the library"])
        let target = try fixture.git(["rev-parse", "HEAD"]).trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertTrue(
            try fixture.git(["ls-tree", target, "--", "Library.swift"]).hasPrefix("160000 commit \(submoduleCommit)"),
            "The commit records Library.swift as a submodule"
        )
        let commits = try await uncommittedComparison(repositoryURL: fixture.url, base: base, target: target)

        let expected: [String: [String?]] = [
            "Library.swift": ["let library = 1\n", nil],
            "Other.swift": ["let other = 1\n", "let other = 2\n"],
        ]
        XCTAssertEqual(texts(staged.comparison), expected)
        XCTAssertEqual(texts(commits.comparison), expected)
    }

    /// A staged rename whose source is back on disk is, in the working tree,
    /// a new file beside its unchanged or edited source: the source keeps its
    /// committed text as the baseline.
    func testARestoredRenameSourceIsComparedWithItsFileOnDisk() async throws {
        let fixture = try RepositoryFixture()
        defer { fixture.remove() }
        try fixture.write("let order = 1\n", to: "Old.swift")
        try fixture.commit("base")
        try fixture.git(["mv", "Old.swift", "New.swift"])
        try fixture.write("let order = 1\n", to: "Old.swift")

        let unchanged = try await uncommittedComparison(repositoryURL: fixture.url, base: "HEAD", target: "WORKTREE")
        XCTAssertEqual(texts(unchanged.comparison), ["New.swift": [nil, "let order = 1\n"]])

        try fixture.write("let order = 2\n", to: "Old.swift")
        let edited = try await uncommittedComparison(repositoryURL: fixture.url, base: "HEAD", target: "WORKTREE")
        XCTAssertEqual(texts(edited.comparison), [
            "New.swift": [nil, "let order = 1\n"],
            "Old.swift": ["let order = 1\n", "let order = 2\n"],
        ])

        let staged = try await uncommittedComparison(repositoryURL: fixture.url, base: "HEAD", target: "INDEX")
        XCTAssertEqual(staged.comparison.files.map(\.old?.path), ["Old.swift"], "The index still holds the rename")
        XCTAssertEqual(texts(staged.comparison), ["New.swift": ["let order = 1\n", "let order = 1\n"]])
    }

    /// Text that differs only in its Unicode normalization is still a change,
    /// though Swift compares the two as equal: a restored source is left out
    /// only when its bytes are identical.
    func testARestoredRenameSourceThatDiffersOnlyInNormalizationIsCompared() async throws {
        let fixture = try RepositoryFixture()
        defer { fixture.remove() }
        let composed = "let name = \"caf\u{E9}\"\n"
        let decomposed = "let name = \"cafe\u{301}\"\n"
        XCTAssertEqual(composed, decomposed, "Swift's String equality")
        try fixture.write(composed, to: "Old.swift")
        try fixture.commit("base")
        try fixture.git(["mv", "Old.swift", "New.swift"])
        try fixture.write(decomposed, to: "Old.swift")

        let loaded = try await uncommittedComparison(repositoryURL: fixture.url, base: "HEAD", target: "WORKTREE")

        let restored = try XCTUnwrap(
            loaded.comparison.files.first { $0.new?.path == "Old.swift" }, "\(texts(loaded.comparison))"
        )
        XCTAssertEqual(restored.old.map { Array($0.text.utf8) }, Array(composed.utf8))
        XCTAssertEqual(restored.new.map { Array($0.text.utf8) }, Array(decomposed.utf8))
    }

    /// Git ends --show-toplevel with one LF, and only that is removed: a
    /// folder's own name may end in a newline.
    func testATopLevelWhoseNameEndsInANewlineIsKept() async throws {
        let fixture = try RepositoryFixture(name: "gitx-history-flow-provider-\(UUID().uuidString)\n")
        defer { fixture.remove() }
        try fixture.write("let a = 1\n", to: "A.swift")
        try fixture.commit("base")
        try fixture.write("let a = 2\n", to: "A.swift")

        let loaded = try await uncommittedComparison(repositoryURL: fixture.url, base: "HEAD", target: "WORKTREE")

        XCTAssertEqual(texts(loaded.comparison), ["A.swift": ["let a = 1\n", "let a = 2\n"]])
    }

    /// A git killed by a signal fails, even when the signal's number is a
    /// status the command accepts: SIGHUP is 1, which `--quiet` uses for an
    /// unborn HEAD.
    func testAGitTerminatedBySignalFailsRatherThanReadingAsAStatus() async throws {
        let fixture = try RepositoryFixture()
        defer { fixture.remove() }
        try fixture.write("let a = 1\n", to: "A.swift")
        try fixture.commit("base")
        try fixture.write("let a = 2\n", to: "A.swift")
        let shim = try makeExecutableScript(in: fixture, body: """
        if [ "$3" = rev-parse ] && [ "$4" = --verify ]; then kill -HUP $$; fi
        exec /usr/bin/git "$@"
        """)
        try fixture.write("git-shim\n", to: ".gitignore")

        let (data, _, error) = await compareEndpoints(
            repositoryURL: fixture.url, gitExecutableURL: shim, base: "HEAD", target: "WORKTREE",
            maximumBlobBytes: 1024
        )

        XCTAssertNil(data, "HEAD is not unborn because git was killed while reading it")
        XCTAssertTrue(error?.contains("terminated by signal 1") == true, error ?? "")
    }

    /// A working tree file over the blob limit fails the comparison as an
    /// oversized blob does, before it is read.
    func testAnOversizedWorkingTreeFileExceedsTheBlobLimit() async throws {
        let fixture = try RepositoryFixture()
        defer { fixture.remove() }
        try fixture.write("let a = 1\n", to: "A.swift")
        try fixture.commit("base")
        try fixture.write("let a = 1\n" + String(repeating: "// padding\n", count: 20), to: "A.swift")

        let message = await failedUncommittedComparison(
            repositoryURL: fixture.url, base: "INDEX", target: "WORKTREE", maximumBlobBytes: 64
        )

        XCTAssertTrue(message.contains("Blob A.swift is 230 bytes, exceeding the limit of 64"), message)
    }

    /// A file that stops being a regular file between Git's listing and the
    /// read is left out with a warning rather than failing the comparison.
    func testAWorkingTreePathThatIsNoLongerAFileIsLeftOutWithAWarning() async throws {
        let fixture = try RepositoryFixture()
        defer { fixture.remove() }
        try fixture.write("let a = 1\n", to: "A.swift")
        try fixture.write("let b = 1\n", to: "B.swift")
        try fixture.commit("base")
        try fixture.write("let a = 2\n", to: "A.swift")
        try fixture.write("let b = 2\n", to: "B.swift")
        let replaced = fixture.url.appendingPathComponent("A.swift").path
        // Swaps A.swift for a folder once Git has listed the changes.
        let executable = try makeExecutableScript(in: fixture, name: "git-swap-after-listing", body: """
        status=0
        /usr/bin/git "$@" || status=$?
        case " $* " in
          *" --raw "*) rm -f '\(replaced)'; mkdir '\(replaced)' ;;
        esac
        exit $status
        """)

        let loaded = try await uncommittedComparison(
            repositoryURL: fixture.url, gitExecutableURL: executable, base: "INDEX", target: "WORKTREE"
        )

        XCTAssertEqual(texts(loaded.comparison), ["B.swift": ["let b = 1\n", "let b = 2\n"]])
        XCTAssertEqual(
            loaded.diagnostics,
            ["A.swift: Could not read it from the working tree: Expected a regular file or symbolic link."]
        )
    }

    /// A file with unresolved conflicts has no single side to compare; the
    /// rest of the working tree still is.
    func testUnmergedPathsAreLeftOutWithAWarning() async throws {
        let fixture = try RepositoryFixture()
        defer { fixture.remove() }
        try fixture.write("let a = 0\n", to: "A.swift")
        try fixture.write("let b = 0\n", to: "B.swift")
        try fixture.commit("base")
        try fixture.git(["checkout", "-q", "-b", "side"])
        try fixture.write("let a = 1\n", to: "A.swift")
        try fixture.commit("side")
        try fixture.git(["checkout", "-q", "-"])
        try fixture.write("let a = 2\n", to: "A.swift")
        try fixture.commit("main")
        XCTAssertThrowsError(try fixture.git(["merge", "-q", "side"]), "The merge conflicts")
        try fixture.write("let b = 2\n", to: "B.swift")

        let loaded = try await uncommittedComparison(repositoryURL: fixture.url, base: "HEAD", target: "WORKTREE")

        XCTAssertEqual(texts(loaded.comparison), ["B.swift": ["let b = 0\n", "let b = 2\n"]])
        XCTAssertEqual(loaded.diagnostics, ["A.swift: Resolve this file’s merge conflict to review its flow."])
    }

    /// Before the first commit, HEAD is the empty tree, so everything staged
    /// or on disk is new.
    func testAnUnbornHeadComparesWithTheEmptyTree() async throws {
        let fixture = try RepositoryFixture()
        defer { fixture.remove() }
        try fixture.write("let a = 1\n", to: "A.swift")
        try fixture.git(["add", "A.swift"])
        try fixture.write("let b = 1\n", to: "B.swift")

        let staged = try await uncommittedComparison(repositoryURL: fixture.url, base: "HEAD", target: "INDEX")
        let all = try await uncommittedComparison(repositoryURL: fixture.url, base: "HEAD", target: "WORKTREE")
        let unborn = try await headCommit(in: fixture.url)

        XCTAssertEqual(staged.comparison.base.value, "4b825dc642cb6eb9a060e54bf8d69288fbee4904")
        XCTAssertEqual(texts(staged.comparison), ["A.swift": [nil, "let a = 1\n"]])
        XCTAssertEqual(texts(all.comparison), ["A.swift": [nil, "let a = 1\n"], "B.swift": [nil, "let b = 1\n"]])
        XCTAssertNil(unborn)
        let head = try fixture.commit("first")
        let born = try await headCommit(in: fixture.url)
        XCTAssertEqual(born, head)
    }

    /// Go files in the index and the working tree take their import path
    /// from the go.mod on the same side.
    func testUncommittedGoFilesUseTheModuleOnTheirSide() async throws {
        let fixture = try RepositoryFixture()
        defer { fixture.remove() }
        try fixture.write("module example.com/old\n", to: "go.mod")
        try fixture.write("package pkg\n", to: "pkg/a.go")
        try fixture.commit("base")
        try fixture.write("module example.com/staged\n", to: "go.mod")
        try fixture.write("package pkg\nfunc A() {}\n", to: "pkg/a.go")
        try fixture.git(["add", "-A"])
        try fixture.write("module example.com/disk\n", to: "go.mod")
        try fixture.write("package pkg\nfunc A() { _ = 1 }\n", to: "pkg/a.go")

        let staged = try await uncommittedComparison(repositoryURL: fixture.url, base: "HEAD", target: "INDEX")
        let unstaged = try await uncommittedComparison(repositoryURL: fixture.url, base: "INDEX", target: "WORKTREE")

        XCTAssertEqual(staged.comparison.files.first?.old?.goPackageImportPath, "example.com/old/pkg")
        XCTAssertEqual(staged.comparison.files.first?.new?.goPackageImportPath, "example.com/staged/pkg")
        XCTAssertEqual(unstaged.comparison.files.first?.old?.goPackageImportPath, "example.com/staged/pkg")
        XCTAssertEqual(unstaged.comparison.files.first?.new?.goPackageImportPath, "example.com/disk/pkg")
    }

    /// A working tree go.mod that is a symbolic link to itself is no go.mod, as
    /// for the Go command, so the go.mod above names its folder's package. One
    /// that links into a folder GitX cannot search may be one, so its folder's
    /// package is unknown.
    func testAWorkingTreeGoModLinkThatLoopsIsNoneButOneThatCannotBeFollowedHidesTheModule() async throws {
        let fixture = try RepositoryFixture()
        defer { fixture.remove() }
        let locked = GitXTestGitEnvironment.temporaryDirectory
            .appendingPathComponent("gitx-locked-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true)
        try "module example.com/locked\n".write(to: locked.appendingPathComponent("go.mod"), atomically: false, encoding: .utf8)
        defer {
            chmod(locked.path, 0o755)
            try? FileManager.default.removeItem(at: locked)
        }
        try fixture.write("module example.com/outer\n", to: "go.mod")
        try fixture.write("package loop\n", to: "loop/a.go")
        try fixture.write("package denied\n", to: "denied/a.go")
        try FileManager.default.createSymbolicLink(
            atPath: fixture.url.appendingPathComponent("loop/go.mod").path, withDestinationPath: "go.mod"
        )
        try FileManager.default.createSymbolicLink(
            atPath: fixture.url.appendingPathComponent("denied/go.mod").path,
            withDestinationPath: locked.appendingPathComponent("go.mod").path
        )
        try fixture.commit("base")
        XCTAssertEqual(chmod(locked.path, 0), 0)
        try fixture.write("package loop\nfunc A() {}\n", to: "loop/a.go")
        try fixture.write("package denied\nfunc A() {}\n", to: "denied/a.go")

        let unstaged = try await uncommittedComparison(repositoryURL: fixture.url, base: "INDEX", target: "WORKTREE")
        let files = Dictionary(uniqueKeysWithValues: unstaged.comparison.files.map { ($0.path, $0) })

        XCTAssertEqual(files["loop/a.go"]?.new?.goPackageImportPath, "example.com/outer/loop")
        XCTAssertEqual(files["denied/a.go"]?.new?.text, "package denied\nfunc A() {}\n")
        XCTAssertNil(files["denied/a.go"]?.new?.goPackageImportPath, "denied/go.mod may declare another module")
    }

    /// Git stores a symbolic link as the text of its target, so on a commit or
    /// the index a go.mod that is a link declares no module GitX can read,
    /// whatever that text says, and its folder's package is unknown.
    func testAGoModLinkOnACommitOrTheIndexDeclaresNoModule() async throws {
        let fixture = try RepositoryFixture()
        defer { fixture.remove() }
        try fixture.write("module example.com/outer\n", to: "go.mod")
        try fixture.write("package link\n", to: "link/a.go")
        try FileManager.default.createSymbolicLink(
            atPath: fixture.url.appendingPathComponent("link/go.mod").path,
            withDestinationPath: "module example.com/evil"
        )
        let base = try fixture.commit("base")
        try fixture.write("package link\nfunc A() {}\n", to: "link/a.go")
        let target = try fixture.commit("target")
        try fixture.write("package link\nfunc A() { _ = 1 }\n", to: "link/a.go")
        try fixture.git(["add", "link/a.go"])

        let committed = try await successfulComparison(repositoryURL: fixture.url, base: base, target: target)
        let staged = try await uncommittedComparison(repositoryURL: fixture.url, base: "HEAD", target: "INDEX")

        XCTAssertEqual(committed.files.map(\.path), ["link/a.go"])
        XCTAssertNil(committed.files.first?.old?.goPackageImportPath)
        XCTAssertNil(committed.files.first?.new?.goPackageImportPath)
        XCTAssertEqual(staged.comparison.files.map(\.path), ["link/a.go"])
        XCTAssertNil(staged.comparison.files.first?.new?.goPackageImportPath)
    }

    /// A submodule named go.mod is a folder, which the Go command passes over,
    /// so the go.mod above names its neighbors' package, on the index as on a
    /// commit.
    func testASubmoduleNamedGoModIsNoGoModOnTheIndexOrACommit() async throws {
        let fixture = try RepositoryFixture()
        defer { fixture.remove() }
        try fixture.write("module example.com/outer\n", to: "go.mod")
        try fixture.write("package sub\n", to: "sub/a.go")
        let base = try fixture.commit("base")
        try fixture.git(["update-index", "--add", "--cacheinfo", "160000,\(base),sub/go.mod"])
        try fixture.write("package sub\nfunc A() {}\n", to: "sub/a.go")
        try fixture.git(["add", "sub/a.go"])

        let staged = try await uncommittedComparison(repositoryURL: fixture.url, base: "HEAD", target: "INDEX")
        try fixture.git(["commit", "-q", "-m", "target"])
        let committed = try await successfulComparison(repositoryURL: fixture.url, base: base, target: "HEAD")

        XCTAssertEqual(
            staged.comparison.files.first { $0.path == "sub/a.go" }?.new?.goPackageImportPath, "example.com/outer/sub"
        )
        XCTAssertEqual(committed.files.first { $0.path == "sub/a.go" }?.new?.goPackageImportPath, "example.com/outer/sub")
    }

    /// Only coverage needs the path a go.mod above one whose presence is
    /// unknown would give that one's files, so comparing commits or the index
    /// does not read the go.mod above: in a partial clone, reading it could
    /// fetch it from the remote for nothing.
    func testComparingRevisionsDoesNotReadAGoModOnlyCoverageNeeds() async throws {
        let fixture = try RepositoryFixture()
        defer { fixture.remove() }
        try fixture.write("module example.com/outer\n", to: "outer/go.mod")
        try fixture.write("package inner\n", to: "outer/inner/app.go")
        try FileManager.default.createSymbolicLink(
            atPath: fixture.url.appendingPathComponent("outer/inner/go.mod").path,
            withDestinationPath: "../go.mod"
        )
        let base = try fixture.commit("base")
        try fixture.write("package inner\nfunc A() {}\n", to: "outer/inner/app.go")
        let target = try fixture.commit("target")
        try fixture.write("package inner\nfunc A() { _ = 1 }\n", to: "outer/inner/app.go")
        try fixture.git(["add", "outer/inner/app.go"])
        let reads = fixture.url.appendingPathComponent(".git/outer-go-mod-reads")
        let executable = try makeExecutableScript(in: fixture, name: "git-outer-go-mod-reads", body: """
        case " $* " in
          *" cat-file blob "*"outer/go.mod "*) echo "$*" >> '\(reads.path)' ;;
        esac
        exec /usr/bin/git "$@"
        """)

        let committed = try await successfulComparison(
            repositoryURL: fixture.url, gitExecutableURL: executable, base: base, target: target
        )
        let staged = try await uncommittedComparison(
            repositoryURL: fixture.url, gitExecutableURL: executable, base: "HEAD", target: "INDEX"
        )

        XCTAssertEqual(committed.files.map(\.path), ["outer/inner/app.go"])
        XCTAssertNil(committed.files.first?.new?.goPackageImportPath)
        XCTAssertEqual(staged.comparison.files.map(\.path), ["outer/inner/app.go"])
        XCTAssertNil(staged.comparison.files.first?.new?.goPackageImportPath)
        XCTAssertFalse(FileManager.default.fileExists(atPath: reads.path), (try? String(contentsOf: reads, encoding: .utf8)) ?? "")
    }

    /// Git matches a pathspec that names a folder to every index entry below
    /// it, so a folder named go.mod with many entries could take the go.mod
    /// listing past its output limit and cost every file on the index its
    /// import path. The lookup lists only the entry itself.
    func testAFolderNamedGoModOnTheIndexListsNothingBelowIt() async throws {
        let fixture = try RepositoryFixture()
        defer { fixture.remove() }
        try fixture.write("module example.com/root\n", to: "go.mod")
        try fixture.write("package pkg\n", to: "pkg/a.go")
        try fixture.write("filler\n", to: "filler.txt")
        try fixture.commit("base")
        let blob = try fixture.git(["rev-parse", "HEAD:filler.txt"]).trimmingCharacters(in: .whitespacesAndNewlines)
        // `ls-files --stage` lists each entry in about 260 bytes, so 40,000 of them pass the 8 MiB limit.
        let name = String(repeating: "n", count: 190)
        let entries = fixture.url.appendingPathComponent(".git/entries-below-pkg-go-mod")
        try (0 ..< 40000).map { "100644 \(blob)\tpkg/go.mod/\(name)-\($0)\n" }.joined()
            .write(to: entries, atomically: false, encoding: .utf8)
        try fixture.git(["update-index", "--index-info"], standardInput: entries)
        try fixture.git(["commit", "-q", "-m", "entries below pkg/go.mod"])
        try fixture.write("package pkg\nfunc A() {}\n", to: "pkg/a.go")
        try fixture.git(["add", "pkg/a.go"])

        let staged = try await uncommittedComparison(repositoryURL: fixture.url, base: "HEAD", target: "INDEX")

        XCTAssertEqual(staged.comparison.files.map(\.path), ["pkg/a.go"])
        XCTAssertEqual(staged.comparison.files.first?.new?.goPackageImportPath, "example.com/root/pkg")
    }

    /// A go.mod below a folder named go.mod names its package on the index,
    /// though the lookup leaves out what lies below each go.mod it lists.
    func testAGoModBelowAFolderNamedGoModNamesItsPackageOnTheIndex() async throws {
        let fixture = try RepositoryFixture()
        defer { fixture.remove() }
        try fixture.write("module example.com/root\n", to: "go.mod")
        try fixture.write("module example.com/deep\n", to: "deep/go.mod/b/go.mod")
        try fixture.write("package b\n", to: "deep/go.mod/b/c.go")
        try fixture.write("package deep\n", to: "deep/a.go")
        try fixture.commit("base")
        try fixture.write("package b\nfunc C() {}\n", to: "deep/go.mod/b/c.go")
        try fixture.write("package deep\nfunc A() {}\n", to: "deep/a.go")
        try fixture.git(["add", "-A"])

        let staged = try await uncommittedComparison(repositoryURL: fixture.url, base: "HEAD", target: "INDEX")
        let files = Dictionary(uniqueKeysWithValues: staged.comparison.files.map { ($0.path, $0) })

        XCTAssertEqual(files.keys.sorted(), ["deep/a.go", "deep/go.mod/b/c.go"])
        XCTAssertEqual(files["deep/go.mod/b/c.go"]?.new?.goPackageImportPath, "example.com/deep")
        XCTAssertEqual(files["deep/a.go"]?.new?.goPackageImportPath, "example.com/root/deep")
    }

    /// Git tells two spellings of one name apart, as a precomposed and a
    /// decomposed é, though Swift takes them for one string. A go.mod in a
    /// folder spelled one way names the package of the files beside it,
    /// though a folder spelled the other way holds a folder named go.mod, and
    /// owns nothing below that folder, nor a file of the same name beside it.
    func testAGoModOwnsOnlyTheFilesBelowItsOwnSpellingOfAFolder() async throws {
        let fixture = try RepositoryFixture()
        defer { fixture.remove() }
        // Git reads each spelling as written only without precomposing.
        try fixture.git(["config", "core.precomposeUnicode", "false"])
        let decomposed = "cafe\u{301}"
        let precomposed = "caf\u{e9}"
        try fixture.stage("module example.com/cafe\n", at: "\(decomposed)/go.mod")
        try fixture.stage("package cafe\n", at: "\(decomposed)/a.go")
        try fixture.stage("package other\n", at: "\(precomposed)/a.go")
        try fixture.stage("package nested\n", at: "\(precomposed)/go.mod/nested/b.go")
        try fixture.git(["commit", "-q", "-m", "base"])
        try fixture.stage("package cafe\nfunc A() {}\n", at: "\(decomposed)/a.go")
        try fixture.stage("package other\nfunc A() {}\n", at: "\(precomposed)/a.go")
        try fixture.stage("package nested\nfunc B() {}\n", at: "\(precomposed)/go.mod/nested/b.go")
        try fixture.git(["commit", "-q", "-m", "target"])

        let comparison = try await successfulComparison(repositoryURL: fixture.url)
        let expected: [(label: String, path: String, importPath: String?)] = [
            ("decomposed a.go", "\(decomposed)/a.go", "example.com/cafe"),
            ("precomposed a.go", "\(precomposed)/a.go", nil),
            ("precomposed b.go", "\(precomposed)/go.mod/nested/b.go", nil),
        ]

        XCTAssertEqual(comparison.files.map { Array($0.path.utf8) }, expected.map { Array($0.path.utf8) })
        for (label, path, importPath) in expected {
            let file = comparison.files.first { $0.path.utf8.elementsEqual(path.utf8) }
            XCTAssertNotNil(file, label)
            XCTAssertEqual(file?.old?.goPackageImportPath, importPath, "\(label), base")
            XCTAssertEqual(file?.new?.goPackageImportPath, importPath, "\(label), target")
        }
    }

    func testReaderReturnsTheRawCommittedBytesEvenWhenTheWorkingTreeDiffers() async throws {
        let fixture = try RepositoryFixture()
        defer { fixture.remove() }
        try CommittedFileFixture.install(in: fixture.url)
        let id = try fixture.git(["rev-parse", "HEAD"]).trimmingCharacters(in: .newlines)
        try fixture.write("decoy\n", to: CommittedFileFixture.range.path)

        for entry in CommittedFileFixture.ordinary + [CommittedFileFixture.range] {
            let reader = try XCTUnwrap(GitBlobReader(source: .commit(id), path: GitPath(entry.path)))
            let bytes = try await reader.read(maximumBytes: entry.bytes.count) { _, arguments, _ in
                let task = PBTask(launchPath: "/usr/bin/git", arguments: arguments, inDirectory: fixture.url.path)
                GitXTestGitFixture.prepare(task)
                task.separatesStandardError = true
                try task.launch()
                return task.standardOutputData
            }
            XCTAssertEqual(bytes, entry.bytes, entry.path)
        }
    }

    func testInvalidObjectPathDoesNotFallBackToTheCheckout() async throws {
        let fixture = try RepositoryFixture()
        defer { fixture.remove() }
        try fixture.write("let decoy = true\n", to: "File.swift")
        let executable = try makeGitShim(in: fixture, diffCommand: Self.rawDiff("A", "./File.swift"))
        let failure = await failedComparison(repositoryURL: fixture.url, gitExecutableURL: executable)
        XCTAssertEqual(failure, "Git returned a malformed changed-file list.")
    }

    func testCommittedSourceBytesMatchTheHistoryFixture() async throws {
        let fixture = try RepositoryFixture()
        defer { fixture.remove() }
        try CommittedFileFixture.install(in: fixture.url)

        let comparison = try await successfulComparison(repositoryURL: fixture.url)
        let entries = CommittedFileFixture.ordinary + [CommittedFileFixture.range]
        XCTAssertEqual(comparison.files.count, entries.count)
        for entry in entries {
            let file = try XCTUnwrap(comparison.files.first { $0.path.utf8.elementsEqual(entry.path.utf8) })
            XCTAssertEqual(try Data(XCTUnwrap(file.new).text.utf8), entry.bytes, entry.path)
        }
    }

    /// A path with two dots in a row names a file, not a range of
    /// revisions, though the part before the dots names a folder and the
    /// part after them a branch.
    func testAPathWithTwoDotsIsReadAsAPathNotARange() async throws {
        let fixture = try RepositoryFixture()
        defer { fixture.remove() }
        try fixture.write("let folder = 1\n", to: "New/Inside.swift")
        try fixture.write("let value = 1\n", to: "New..swift")
        try fixture.commit("base")
        try fixture.git(["branch", "swift"])
        try fixture.write("let value = 2\n", to: "New..swift")
        try fixture.commit("target")

        let comparison = try await successfulComparison(repositoryURL: fixture.url)
        let file = try XCTUnwrap(comparison.files.first { $0.path == "New..swift" })

        XCTAssertEqual(file.old?.text, "let value = 1\n")
        XCTAssertEqual(file.new?.text, "let value = 2\n")
    }

    /// Where Git precomposes the paths it is given, as `git init` sets it to
    /// on macOS, a path committed with its accent decomposed is still read as
    /// it is written: its text on a commit and on the index, and the go.mod
    /// that names its package.
    func testAPathCommittedDecomposedIsReadWhereGitPrecomposesPaths() async throws {
        let fixture = try RepositoryFixture()
        defer { fixture.remove() }
        try fixture.git(["config", "core.precomposeUnicode", "true"])
        let folder = "cafe\u{301}"
        try fixture.stage("module example.com/cafe\n", at: "\(folder)/go.mod")
        try fixture.stage("package cafe\n", at: "\(folder)/a.go")
        try fixture.git(["commit", "-q", "-m", "base"])
        try fixture.stage("package cafe\nfunc A() {}\n", at: "\(folder)/a.go")
        try fixture.git(["commit", "-q", "-m", "target"])
        try fixture.stage("package cafe\nfunc A() { println(1) }\n", at: "\(folder)/a.go")

        let committed = try await successfulComparison(repositoryURL: fixture.url)
        let staged = try await uncommittedComparison(repositoryURL: fixture.url, base: "HEAD", target: "INDEX").comparison
        let sides = [
            ("commit", committed, "package cafe\n", "package cafe\nfunc A() {}\n"),
            ("index", staged, "package cafe\nfunc A() {}\n", "package cafe\nfunc A() { println(1) }\n"),
        ]

        for (label, comparison, old, new) in sides {
            XCTAssertEqual(comparison.files.map { Array($0.path.utf8) }, [Array("\(folder)/a.go".utf8)], label)
            let file = comparison.files.first
            XCTAssertEqual(file?.old?.text, old, "\(label), base")
            XCTAssertEqual(file?.new?.text, new, "\(label), target")
            XCTAssertEqual(file?.old?.goPackageImportPath, "example.com/cafe", "\(label), base")
            XCTAssertEqual(file?.new?.goPackageImportPath, "example.com/cafe", "\(label), target")
        }
    }

    /// An untracked file is a file of its own, though Swift spells its path
    /// as it does a file the index no longer has: Git, not precomposing,
    /// tells the two spellings apart, and the deleted file stays deleted.
    func testAnUntrackedFileIsNotTakenForADeletedFileOfTheOtherSpelling() async throws {
        let fixture = try RepositoryFixture()
        defer { fixture.remove() }
        try fixture.git(["config", "core.precomposeUnicode", "false"])
        let precomposed = "caf\u{e9}.swift"
        let decomposed = "cafe\u{301}.swift"
        try fixture.stage("let tracked = 1\n", at: precomposed)
        try fixture.git(["commit", "-q", "-m", "base"])
        try fixture.unstage(precomposed)
        try fixture.write("let untracked = 1\n", to: decomposed)

        let comparison = try await uncommittedComparison(repositoryURL: fixture.url, base: "HEAD", target: "WORKTREE")
            .comparison

        // RevisionComparison breaks string-equivalent ties by raw bytes.
        // The decomposed name has 0x65 where the composed one has 0xC3.
        XCTAssertEqual(
            comparison.files.map { [$0.old.map { Array($0.path.utf8) }, $0.new.map { Array($0.path.utf8) }] },
            [[nil, Array(decomposed.utf8)], [Array(precomposed.utf8), nil]]
        )
        XCTAssertEqual(comparison.files.map { $0.old?.text ?? $0.new?.text }, ["let untracked = 1\n", "let tracked = 1\n"])
    }

    /// A file with unresolved conflicts is left out alone. A file whose path
    /// is spelled otherwise is still compared, though Swift takes the two
    /// paths for one.
    func testAConflictLeavesOutOnlyItsOwnSpellingOfAPath() async throws {
        let fixture = try RepositoryFixture()
        defer { fixture.remove() }
        try fixture.git(["config", "core.precomposeUnicode", "false"])
        let precomposed = "caf\u{e9}.swift"
        let decomposed = "cafe\u{301}.swift"
        try fixture.stage("let conflicted = 1\n", at: precomposed)
        try fixture.stage("let staged = 1\n", at: decomposed)
        try fixture.git(["commit", "-q", "-m", "base"])
        try fixture.stage("let staged = 2\n", at: decomposed)
        try fixture.conflict(at: precomposed)

        let loaded = try await uncommittedComparison(repositoryURL: fixture.url, base: "HEAD", target: "INDEX")

        XCTAssertEqual(loaded.comparison.files.map { Array($0.path.utf8) }, [Array(decomposed.utf8)])
        XCTAssertEqual(loaded.comparison.files.first?.new?.text, "let staged = 2\n")
        XCTAssertEqual(loaded.diagnostics.count, 1, "The conflicted file is reported: \(loaded.diagnostics)")
    }

    /// Flow's analysis tells the two spellings of a folder apart too. Each
    /// spelling's a.go is a file of its own in the report, and a call
    /// through the package that the go.mod in one spelling declares reaches
    /// the function in that folder, and not the function of the same name in
    /// the other spelling, which no module owns.
    func testACallThroughAGoPackageReachesOnlyItsOwnSpellingOfAFolder() async throws {
        let fixture = try RepositoryFixture()
        defer { fixture.remove() }
        // Git reads each spelling as written only without precomposing.
        try fixture.git(["config", "core.precomposeUnicode", "false"])
        let decomposed = "cafe\u{301}"
        let precomposed = "caf\u{e9}"
        try fixture.stage("module example.com/cafe\n", at: "\(decomposed)/go.mod")
        try fixture.stage("package cafe\nfunc A() {}\n", at: "\(decomposed)/a.go")
        try fixture.stage("package other\nfunc A() {}\n", at: "\(precomposed)/a.go")
        try fixture.stage("package main\nfunc Run() {}\n", at: "main.go")
        try fixture.git(["commit", "-q", "-m", "base"])
        try fixture.stage("package cafe\nfunc A() { println(1) }\n", at: "\(decomposed)/a.go")
        try fixture.stage("package other\nfunc A() { println(2) }\n", at: "\(precomposed)/a.go")
        try fixture.stage("package main\nimport \"example.com/cafe\"\nfunc Run() { cafe.A() }\n", at: "main.go")
        try fixture.git(["commit", "-q", "-m", "target"])

        let comparison = try await successfulComparison(repositoryURL: fixture.url)
        let report = try FlowDeltaAnalyzer().analyze(comparison)
        let graph = try XCTUnwrap(report.callGraph)
        let nodes = Dictionary(graph.nodes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let callees = graph.edges.compactMap { edge -> [UInt8]? in
            guard nodes[edge.caller]?.name.hasPrefix("Run") == true else { return nil }
            return nodes[edge.callee]?.path.map { Array($0.utf8) }
        }

        XCTAssertEqual(
            Set(report.files.compactMap { $0.comparison.new.map { Array($0.path.utf8) } }),
            Set(["\(decomposed)/a.go", "\(precomposed)/a.go", "main.go"].map { Array($0.utf8) }),
            "Each spelling's a.go is a file of the report"
        )
        XCTAssertEqual(
            report.files.map { $0.functionDeltas.count }, [1, 1, 1],
            "Each file's changed function has its delta"
        )
        XCTAssertEqual(callees, [Array("\(decomposed)/a.go".utf8)], "Run calls the A of the imported package")
    }

    /// Inherited pathspec settings do not change which go.mod files a side
    /// has: Git refuses the literal pathspecs of a commit's lookup with icase
    /// or glob, and with icase the index lookup's exclusion of what lies
    /// below x/go.mod would also drop X/go.mod/nested/go.mod.
    func testInheritedPathspecSettingsDoNotChangeTheGoModsFound() async throws {
        let fixture = try RepositoryFixture()
        defer { fixture.remove() }
        // Git keeps x and X apart on the index only when it does not ignore case.
        try fixture.git(["config", "core.ignorecase", "false"])
        try fixture.stage("module example.com/root\n", at: "go.mod")
        try fixture.stage("package x\n", at: "x/a.go")
        try fixture.stage("module example.com/nested\n", at: "X/go.mod/nested/go.mod")
        try fixture.stage("package nested\n", at: "X/go.mod/nested/c.go")
        try fixture.git(["commit", "-q", "-m", "base"])
        try fixture.stage("package x\nfunc A() {}\n", at: "x/a.go")
        try fixture.stage("package nested\nfunc C() {}\n", at: "X/go.mod/nested/c.go")
        try fixture.git(["commit", "-q", "-m", "target"])
        try fixture.stage("package x\nfunc A() int { return 1 }\n", at: "x/a.go")
        try fixture.stage("package nested\nfunc C() int { return 1 }\n", at: "X/go.mod/nested/c.go")

        let (committed, staged) = try await withEnvironment(["GIT_ICASE_PATHSPECS": "1", "GIT_GLOB_PATHSPECS": "1"]) {
            let committed = try await successfulComparison(repositoryURL: fixture.url)
            let staged = try await uncommittedComparison(repositoryURL: fixture.url, base: "HEAD", target: "INDEX")
            return (committed, staged.comparison)
        }

        for (side, comparison) in [("commit", committed), ("index", staged)] {
            let files = Dictionary(uniqueKeysWithValues: comparison.files.map { ($0.path, $0) })
            XCTAssertEqual(files.keys.sorted(), ["X/go.mod/nested/c.go", "x/a.go"], side)
            XCTAssertEqual(files["X/go.mod/nested/c.go"]?.new?.goPackageImportPath, "example.com/nested", side)
            XCTAssertEqual(files["x/a.go"]?.new?.goPackageImportPath, "example.com/root/x", side)
        }
    }

    /// Go files carry their package's import path, from the nearest go.mod at
    /// each side's revision, so FlowDelta can resolve calls between packages.
    func testGoFilesCarryTheImportPathOfTheirPackageAtEachRevision() async throws {
        let fixture = try RepositoryFixture()
        defer { fixture.remove() }
        try fixture.write("module example.com/old\n", to: "go.mod")
        try fixture.write("package util\nfunc A() int { return 1 }\n", to: "pkg/util/a.go")
        try fixture.write("package main\nfunc main() {}\n", to: "main.go")
        try fixture.write("go 1.22\n", to: "nomodule/go.mod")
        try fixture.write("module example.com/folder\n", to: "folder/go.mod/README")
        try fixture.write("package folder\nfunc F() {}\n", to: "folder/f.go")
        try fixture.write("package x\nfunc X() {}\n", to: "nomodule/x.go")
        try fixture.write("package swift\n", to: "App.swift")
        let base = try fixture.commit("base")
        try fixture.write("// comment\nmodule \"example.com/new\"\n", to: "go.mod")
        try fixture.write("package util\nfunc A() int { return 2 }\n", to: "pkg/util/a.go")
        try fixture.write("package main\nfunc main() { _ = 1 }\n", to: "main.go")
        try fixture.write("package x\nfunc X() { _ = 1 }\n", to: "nomodule/x.go")
        try fixture.write("package folder\nfunc F() { _ = 1 }\n", to: "folder/f.go")
        try fixture.write("module tools\n", to: "tools/go.mod")
        try fixture.write("package gen\nfunc Gen() {}\n", to: "tools/gen/gen.go")
        try fixture.write("package swift // changed\n", to: "App.swift")
        let target = try fixture.commit("target")

        let comparison = try await successfulComparison(repositoryURL: fixture.url, base: base, target: target)
        let files = Dictionary(uniqueKeysWithValues: comparison.files.map { ($0.path, $0) })

        XCTAssertEqual(files["pkg/util/a.go"]?.old?.goPackageImportPath, "example.com/old/pkg/util")
        XCTAssertEqual(files["pkg/util/a.go"]?.new?.goPackageImportPath, "example.com/new/pkg/util")
        XCTAssertEqual(files["main.go"]?.old?.goPackageImportPath, "example.com/old")
        XCTAssertEqual(files["main.go"]?.new?.goPackageImportPath, "example.com/new")
        XCTAssertNil(files["nomodule/x.go"]?.new?.goPackageImportPath, "The nearest go.mod declares no module")
        XCTAssertEqual(files["tools/gen/gen.go"]?.new?.goPackageImportPath, "tools/gen")
        XCTAssertEqual(
            files["folder/f.go"]?.new?.goPackageImportPath,
            "example.com/new/folder",
            "A folder named go.mod declares no module"
        )
        XCTAssertNil(files["App.swift"]?.new?.goPackageImportPath)
    }

    /// A go.mod over the blob limit is skipped like an oversized source file.
    func testAnOversizedGoModuleGivesItsFilesNoImportPath() async throws {
        let fixture = try RepositoryFixture()
        defer { fixture.remove() }
        try fixture.write("module example.com/m\n" + String(repeating: "// padding\n", count: 20), to: "go.mod")
        try fixture.write("package main\n", to: "main.go")
        try fixture.commit("base")
        try fixture.write("package main\nfunc main() {}\n", to: "main.go")
        try fixture.commit("target")

        let comparison = try await successfulComparison(repositoryURL: fixture.url, maximumBlobBytes: 64)

        XCTAssertEqual(comparison.files.map(\.path), ["main.go"])
        XCTAssertNil(comparison.files.first?.new?.goPackageImportPath)
    }

    /// A go.mod Git lists but cannot read, as in a partial clone whose remote
    /// is unavailable, is missing package metadata, not a failed comparison:
    /// the source files are present, so they are still compared.
    func testAnUnreadableGoModuleGivesItsFilesNoImportPath() async throws {
        let fixture = try RepositoryFixture()
        defer { fixture.remove() }
        try fixture.write("module example.com/m\n", to: "go.mod")
        try fixture.write("package main\n", to: "main.go")
        try fixture.commit("base")
        try fixture.write("package main\nfunc main() {}\n", to: "main.go")
        try fixture.commit("target")
        let executable = try makeExecutableScript(in: fixture, name: "git-go-mod-unreadable", body: """
        case " $* " in
          *" cat-file blob "*":go.mod "*) echo "fatal: could not fetch go.mod from promisor remote" >&2; exit 128 ;;
        esac
        exec /usr/bin/git "$@"
        """)

        let comparison = try await successfulComparison(repositoryURL: fixture.url, gitExecutableURL: executable)

        XCTAssertEqual(comparison.files.map(\.path), ["main.go"])
        XCTAssertNotNil(comparison.files.first?.new)
        XCTAssertNil(comparison.files.first?.new?.goPackageImportPath)
    }

    /// The go.mod files that could own 500 deeply nested Go files would make
    /// one `ls-tree` argument list larger than macOS allows, so the lookup
    /// runs in batches.
    func testManyDeeplyNestedGoFilesStayWithinTheArgumentLimit() async throws {
        let fixture = try RepositoryFixture()
        defer { fixture.remove() }
        try fixture.write("module example.com/m\n", to: "go.mod")
        try fixture.write("package root\n", to: "root.go")
        try fixture.commit("base")
        let level = String(repeating: "n", count: 60)
        for index in 0 ..< 499 {
            let folder = (["p\(index)"] + Array(repeating: level, count: 9)).joined(separator: "/")
            try fixture.write("package n\n", to: folder + "/f.go")
        }
        try fixture.write("package root\nfunc Root() {}\n", to: "root.go")
        try fixture.commit("target")

        let comparison = try await successfulComparison(repositoryURL: fixture.url)

        XCTAssertEqual(comparison.files.count, 500)
        let nested = (["p498"] + Array(repeating: level, count: 9)).joined(separator: "/")
        XCTAssertEqual(
            comparison.files.first { $0.path == nested + "/f.go" }?.new?.goPackageImportPath,
            "example.com/m/" + nested
        )
    }

    func testLFSTrackedSourceIsAnalyzedFromItsStoredObjectAndSkippedWithoutOne() async throws {
        let fixture = try RepositoryFixture()
        defer { fixture.remove() }
        func pointer(_ digit: Character) -> String {
            "version https://git-lfs.github.com/spec/v1\noid sha256:\(String(repeating: digit, count: 64))\nsize 4096\n"
        }
        func store(_ source: String) throws -> String {
            let content = Data(source.utf8)
            let oid = SHA256.hash(data: content).map { String(format: "%02x", $0) }.joined()
            let objects = fixture.url
                .appendingPathComponent(".git/lfs/objects/\(oid.prefix(2))/\(oid.dropFirst(2).prefix(2))", isDirectory: true)
            try FileManager.default.createDirectory(at: objects, withIntermediateDirectories: true)
            try content.write(to: objects.appendingPathComponent(oid))
            return "version https://git-lfs.github.com/spec/v1\noid sha256:\(oid)\nsize \(content.count)\n"
        }
        try fixture.write("*.swift filter=lfs diff=lfs merge=lfs -text\n", to: ".gitattributes")
        try fixture.write(pointer("a"), to: "Generated.swift")
        try fixture.write(store("func stored() -> Int { 1 }\n"), to: "Stored.swift")
        let base = try fixture.commit("base")
        try fixture.write(pointer("b"), to: "Generated.swift")
        try fixture.write(store("func stored() -> Int { 2 }\n"), to: "Stored.swift")
        let target = try fixture.commit("target")

        let comparison = try await successfulComparison(repositoryURL: fixture.url, base: base, target: target)

        XCTAssertEqual(comparison.files.map(\.path), ["Stored.swift"], "Generated.swift has no stored object, so Flow skips it")
        XCTAssertEqual(comparison.files.first?.old?.text, "func stored() -> Int { 1 }\n")
        XCTAssertEqual(comparison.files.first?.new?.text, "func stored() -> Int { 2 }\n")
        // The diff compares the stored sources shown, not the pointers Git holds.
        let diff = comparison.files.first?.unifiedDiff ?? ""
        XCTAssertTrue(diff.contains("+func stored() -> Int { 2 }"), diff)
        XCTAssertFalse(diff.contains("oid sha256"), diff)
    }

    func testPointerTextGitLFSDoesNotTrackIsSourceAndAnOversizedObjectIsOmitted() async throws {
        let fixture = try RepositoryFixture()
        defer { fixture.remove() }
        let pointer = "version https://git-lfs.github.com/spec/v1\noid sha256:\(String(repeating: "a", count: 64))\nsize 4096\n"
        try fixture.write("let notes = 1\n", to: "Notes.swift")
        let base = try fixture.commit("base")
        try fixture.write(pointer, to: "Notes.swift")
        let untracked = try fixture.commit("pointer text")

        let ordinary = try await successfulComparison(repositoryURL: fixture.url, base: base, target: untracked)
        XCTAssertEqual(ordinary.files.first?.new?.text, pointer, "Without the lfs filter attribute the blob is source")

        let content = Data(String(repeating: "let large = 1\n", count: 32).utf8)
        let oid = SHA256.hash(data: content).map { String(format: "%02x", $0) }.joined()
        let objects = fixture.url
            .appendingPathComponent(".git/lfs/objects/\(oid.prefix(2))/\(oid.dropFirst(2).prefix(2))", isDirectory: true)
        try FileManager.default.createDirectory(at: objects, withIntermediateDirectories: true)
        try content.write(to: objects.appendingPathComponent(oid))
        try fixture.write("*.swift filter=lfs diff=lfs merge=lfs -text\n", to: ".gitattributes")
        try fixture.write("version https://git-lfs.github.com/spec/v1\noid sha256:\(oid)\nsize \(content.count)\n", to: "Notes.swift")
        let stored = try fixture.commit("stored object")

        let oversized = try await successfulComparison(repositoryURL: fixture.url, base: base, target: stored, maximumBlobBytes: 256)
        XCTAssertTrue(oversized.files.isEmpty)
    }

    func testMissingRepositoryIsRejectedBeforeLaunchingGit() async {
        let repositoryURL = GitXTestGitEnvironment.temporaryDirectory
            .appendingPathComponent("gitx-missing-history-flow-repository-\(UUID().uuidString)")

        let message = await failedComparison(repositoryURL: repositoryURL)

        XCTAssertEqual(message, "Git repository not found at \(repositoryURL.path).")
    }

    func testMissingGitExecutableReportsLaunchFailure() async throws {
        let fixture = try RepositoryFixture()
        defer { fixture.remove() }
        let message = await failedComparison(
            repositoryURL: fixture.url,
            gitExecutableURL: fixture.url.appendingPathComponent("missing-git")
        )

        XCTAssertTrue(message.contains("Could not run"), message)
        XCTAssertTrue(message.contains("missing-git"), message)
    }

    func testGitFailureIncludesStatusArgumentsAndStderr() async throws {
        let fixture = try RepositoryFixture()
        defer { fixture.remove() }
        let executable = try makeExecutableScript(
            in: fixture,
            body: "printf 'forced git failure' >&2\nexit 7"
        )

        let message = await failedComparison(repositoryURL: fixture.url, gitExecutableURL: executable)

        XCTAssertTrue(message.contains("rev-parse --verify HEAD~1^{commit}"), message)
        XCTAssertTrue(message.contains("status 7"), message)
        XCTAssertTrue(message.contains("forced git failure"), message)
    }

    /// The changed-file list is read in Git's raw format, so a malformed one is named for what it is.
    func testAMalformedChangedFileListIsRejected() async throws {
        let fixture = try RepositoryFixture()
        defer { fixture.remove() }
        let executable = try makeGitShim(
            in: fixture,
            diffCommand: Self.rawDiff("R100", "Old.swift")
        )

        let message = await failedComparison(repositoryURL: fixture.url, gitExecutableURL: executable)

        XCTAssertEqual(message, "Git returned a malformed changed-file list.")
    }

    func testANonUTF8ChangedFileListIsRejected() async throws {
        let fixture = try RepositoryFixture()
        defer { fixture.remove() }
        let executable = try makeGitShim(
            in: fixture,
            diffCommand: Self.rawDiff("M", "\\377")
        )

        let message = await failedComparison(repositoryURL: fixture.url, gitExecutableURL: executable)

        XCTAssertEqual(message, "Git returned non-UTF-8 data for changed-file list.")
    }

    func testNonUTF8RevisionAndBlobSizeMetadataAreRejected() async throws {
        let fixture = try RepositoryFixture()
        defer { fixture.remove() }
        let invalidRevision = try makeExecutableScript(in: fixture, body: "printf '\\377'")
        let revisionMessage = await failedComparison(repositoryURL: fixture.url, gitExecutableURL: invalidRevision)
        XCTAssertEqual(revisionMessage, "Git returned non-UTF-8 data for base revision.")

        let invalidBlobSize = try makeGitShim(
            in: fixture, name: "invalid-blob-size-git", diffCommand: Self.rawDiff("M", "File.swift"),
            sizeCommand: "printf '\\377'"
        )
        let sizeMessage = await failedComparison(repositoryURL: fixture.url, gitExecutableURL: invalidBlobSize)
        XCTAssertEqual(sizeMessage, "Git returned non-UTF-8 data for blob size for File.swift.")
    }

    /// HEAD, the top level, the empty tree and the untracked-file list are each read as UTF-8; a reply that is not
    /// fails the comparison and names what Git was asked for.
    func testNonUTF8RepliesForUncommittedSidesAreRejected() async throws {
        let fixture = try RepositoryFixture()
        defer { fixture.remove() }
        try fixture.write("let a = 1\n", to: "A.swift")
        try fixture.git(["add", "A.swift"])
        func shim(_ name: String, replacing pattern: String) throws -> URL {
            try makeExecutableScript(in: fixture, name: name, body: """
            case " $* " in
              \(pattern)) printf '\\377' ;;
              *) exec /usr/bin/git "$@" ;;
            esac
            """)
        }

        let emptyTree = try await failedUncommittedComparison(
            repositoryURL: fixture.url, gitExecutableURL: shim("git-bad-empty-tree", replacing: "*\" hash-object \"*"),
            base: "HEAD", target: "INDEX"
        )
        try fixture.commit("base")
        try fixture.write("let b = 1\n", to: "B.swift")
        let head = try await failedUncommittedComparison(
            repositoryURL: fixture.url, gitExecutableURL: shim("git-bad-head", replacing: "*\"HEAD^{commit}\"*"),
            base: "HEAD", target: "INDEX"
        )
        let topLevel = try await failedUncommittedComparison(
            repositoryURL: fixture.url, gitExecutableURL: shim("git-bad-top-level", replacing: "*\" --show-toplevel \"*"),
            base: "INDEX", target: "WORKTREE"
        )
        let untracked = try await failedUncommittedComparison(
            repositoryURL: fixture.url, gitExecutableURL: shim("git-bad-untracked", replacing: "*\" --others \"*"),
            base: "HEAD", target: "WORKTREE"
        )

        XCTAssertTrue(emptyTree.contains("non-UTF-8 data for empty tree"), emptyTree)
        XCTAssertTrue(head.contains("non-UTF-8 data for HEAD"), head)
        XCTAssertTrue(topLevel.contains("non-UTF-8 data for working tree"), topLevel)
        XCTAssertTrue(untracked.contains("non-UTF-8 data for untracked-file list"), untracked)
    }

    /// A failure whose message is not UTF-8 still fails, as an unknown error.
    func testAGitFailureWithANonUTF8MessageIsAnUnknownError() async throws {
        let fixture = try RepositoryFixture()
        defer { fixture.remove() }
        let executable = try makeExecutableScript(in: fixture, body: "printf 'fatal: \\377\\n' >&2\nexit 128")

        let message = await failedComparison(repositoryURL: fixture.url, gitExecutableURL: executable)

        XCTAssertTrue(message.contains("unknown error"), message)
    }

    /// A patch Git writes in another encoding leaves the file compared without a gutter patch.
    func testANonUTF8UnifiedDiffLeavesTheFileComparedWithoutOne() async throws {
        let fixture = try RepositoryFixture()
        defer { fixture.remove() }
        try fixture.write("let value = 1\n", to: "Value.swift")
        let base = try fixture.commit("base")
        try fixture.write("let value = 2\n", to: "Value.swift")
        let target = try fixture.commit("target")
        let executable = try makeExecutableScript(in: fixture, name: "git-non-utf8-diff", body: """
        case " $* " in
          *" --no-index "*) printf '\\377'; exit 1 ;;
        esac
        exec /usr/bin/git "$@"
        """)

        let comparison = try await successfulComparison(
            repositoryURL: fixture.url, gitExecutableURL: executable, base: base, target: target
        )

        XCTAssertEqual(comparison.files.map(\.path), ["Value.swift"])
        XCTAssertEqual(comparison.files.first?.new?.text, "let value = 2\n")
        XCTAssertNil(comparison.files.first?.unifiedDiff)
    }

    /// The gutter patch's Git ignores system attributes even when the environment GitX inherited allows them.
    func testTheGutterPatchIgnoresSystemAttributesWhateverTheEnvironment() async throws {
        let fixture = try RepositoryFixture()
        defer { fixture.remove() }
        try fixture.write("let value = 1\n", to: "Value.swift")
        let base = try fixture.commit("base")
        try fixture.write("let value = 2\n", to: "Value.swift")
        let target = try fixture.commit("target")
        let record = fixture.url.appendingPathComponent("attr-nosystem")
        let executable = try makeExecutableScript(in: fixture, name: "git-record-attributes", body: """
        case " $* " in
          *" --no-index "*) printf '%s' "${GIT_ATTR_NOSYSTEM-unset}" > '\(record.path)' ;;
        esac
        exec /usr/bin/git "$@"
        """)

        let comparison = try await withEnvironment(["GIT_ATTR_NOSYSTEM": "0"]) {
            try await successfulComparison(repositoryURL: fixture.url, gitExecutableURL: executable, base: base, target: target)
        }

        XCTAssertNotNil(comparison.files.first?.unifiedDiff)
        XCTAssertEqual(try String(contentsOf: record, encoding: .utf8), "1")
    }

    /// Go files whose modules Git cannot list are still compared, without import paths.
    func testGoFilesWhoseModulesCannotBeListedHaveNoImportPath() async throws {
        let fixture = try RepositoryFixture()
        defer { fixture.remove() }
        try fixture.write("module example.com/m\n", to: "go.mod")
        try fixture.write("package main\n", to: "main.go")
        try fixture.commit("base")
        try fixture.write("package main\nfunc main() {}\n", to: "main.go")
        try fixture.commit("target")
        let executable = try makeExecutableScript(in: fixture, name: "git-no-module-list", body: """
        case " $* " in
          *" ls-tree "*) echo "fatal: forced module list failure" >&2; exit 128 ;;
        esac
        exec /usr/bin/git "$@"
        """)

        let listed = try await successfulComparison(repositoryURL: fixture.url)
        let unlisted = try await successfulComparison(repositoryURL: fixture.url, gitExecutableURL: executable)

        XCTAssertEqual(listed.files.first?.new?.goPackageImportPath, "example.com/m")
        XCTAssertEqual(unlisted.files.map(\.path), ["main.go"])
        XCTAssertEqual(unlisted.files.first?.new?.text, "package main\nfunc main() {}\n")
        XCTAssertNil(unlisted.files.first?.new?.goPackageImportPath)
    }

    /// HEAD Git cannot read, as in a folder whose .git names a missing directory, fails rather than reading as
    /// unborn.
    func testAHeadGitCannotReadFailsRatherThanReadingAsUnborn() async throws {
        let fixture = try RepositoryFixture()
        defer { fixture.remove() }
        let folder = fixture.url.appendingPathComponent("broken", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try "gitdir: \(folder.path)/missing\n".write(to: folder.appendingPathComponent(".git"), atomically: true, encoding: .utf8)

        do {
            let head = try await headCommit(in: folder)
            XCTFail("Expected a failure, read \(String(describing: head))")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("not a git repository"), error.localizedDescription)
        }
    }

    /// A file emptied on disk is compared as empty text.
    func testAnEmptiedWorkingTreeFileIsComparedAsEmptyText() async throws {
        let fixture = try RepositoryFixture()
        defer { fixture.remove() }
        try fixture.write("let a = 1\n", to: "A.swift")
        try fixture.commit("base")
        try fixture.write("", to: "A.swift")

        let result = try await uncommittedComparison(repositoryURL: fixture.url, base: "INDEX", target: "WORKTREE")

        XCTAssertEqual(texts(result.comparison), ["A.swift": ["let a = 1\n", ""]])
    }

    // The private pipe-drain harness is compiled only into Debug app builds.
    #if DEBUG
        func testUnsupportedSourceErrorPreservesTheExactPath() {
            XCTAssertEqual(PBHistoryFlowRevisionProviderTestHarness.unsupportedPathDescription("folder/密碼.txt"),
                           "folder/密碼.txt is not in a language Flow can analyze.")
        }

        func testPipeDescriptorFailuresRetainNoDataAndRequestOneProcessStop() throws {
            let writeOnly = open("/dev/null", O_WRONLY | O_CLOEXEC)
            XCTAssertGreaterThanOrEqual(writeOnly, 0)
            defer {
                if writeOnly >= 0 {
                    Darwin.close(writeOnly)
                }
            }
            for descriptor in [-1, writeOnly] {
                let result = PBHistoryFlowRevisionProviderTestHarness.drainPipe(fileDescriptor: descriptor)
                XCTAssertEqual(result["data"] as? Data, Data())
                XCTAssertEqual(result["didExceedLimit"] as? Bool, false)
                XCTAssertEqual(result["stopCount"] as? Int, 1)
                let message = try XCTUnwrap(result["failure"] as? String)
                XCTAssertEqual(message, "Could not read git output: \(String(cString: strerror(EBADF)))")
            }
            XCTAssertGreaterThanOrEqual(fcntl(writeOnly, F_GETFD), 0, "The runner retains descriptor closure ownership")
        }

        func testPollFailureReportsTheErrorAndRequestsOneStopWithoutClosingTheDescriptor() throws {
            let source = Pipe()
            defer { try? source.fileHandleForReading.close(); try? source.fileHandleForWriting.close() }
            let descriptor = source.fileHandleForReading.fileDescriptor
            let result = PBHistoryFlowRevisionProviderTestHarness.drainPipe(fileDescriptor: descriptor, pollError: EIO)
            XCTAssertEqual(result["data"] as? Data, Data())
            XCTAssertEqual(result["didExceedLimit"] as? Bool, false)
            XCTAssertEqual(result["stopCount"] as? Int, 1)
            XCTAssertEqual(result["failure"] as? String, "Could not read git output: \(String(cString: strerror(EIO)))")
            XCTAssertGreaterThanOrEqual(fcntl(descriptor, F_GETFD), 0)
            let bytes = Data("descriptor still belongs to caller".utf8)
            try source.fileHandleForWriting.write(contentsOf: bytes)
            XCTAssertEqual(try source.fileHandleForReading.read(upToCount: bytes.count), bytes)
        }

        func testBufferedPipeEOFAndOutputBoundariesPreserveBytesAndDescriptorOwnership() throws {
            for byteCount in [0, 1024, 1025] {
                let source = Pipe()
                defer { try? source.fileHandleForReading.close() }
                let bytes = Data((0 ..< byteCount).map { UInt8($0 % 251) })
                try source.fileHandleForWriting.write(contentsOf: bytes)
                try source.fileHandleForWriting.close()

                let descriptor = source.fileHandleForReading.fileDescriptor
                let result = PBHistoryFlowRevisionProviderTestHarness.drainPipe(fileDescriptor: descriptor)

                XCTAssertEqual(result["data"] as? Data, Data(bytes.prefix(1024)))
                XCTAssertEqual(result["didExceedLimit"] as? Bool, byteCount > 1024)
                XCTAssertEqual(result["stopCount"] as? Int, byteCount > 1024 ? 1 : 0)
                XCTAssertEqual(result["failure"] as? String, "")
                XCTAssertGreaterThanOrEqual(fcntl(descriptor, F_GETFD), 0, "The runner retains descriptor closure ownership")
            }
        }

    #endif

    func testChangedFileAndBlobLimitsAreEnforced() async throws {
        let fixture = try RepositoryFixture()
        defer { fixture.remove() }
        try fixture.write("let value = 1\n", to: "Limit.swift")
        let base = try fixture.commit("base")
        try fixture.write("let value = 2\n", to: "Limit.swift")
        let target = try fixture.commit("target")

        let changedFileMessage = await failedComparison(
            repositoryURL: fixture.url,
            base: base,
            target: target,
            maximumChangedFiles: 0
        )
        let blobMessage = await failedComparison(
            repositoryURL: fixture.url,
            base: base,
            target: target,
            maximumBlobBytes: 1
        )

        XCTAssertEqual(changedFileMessage, "Revision changes 1 files, exceeding the limit of 0.")
        XCTAssertTrue(blobMessage.contains("Blob Limit.swift is"), blobMessage)
        XCTAssertTrue(blobMessage.contains("exceeding the limit of 1"), blobMessage)
    }

    func testInvalidBlobSizeAndNonUTF8BlobAreRejected() async throws {
        let fixture = try RepositoryFixture()
        defer { fixture.remove() }
        let invalidSizeGit = try makeGitShim(
            in: fixture,
            diffCommand: Self.rawDiff("M", "File.swift"),
            sizeCommand: "printf 'not-a-size\\n'"
        )
        let invalidBlobGit = try makeGitShim(
            in: fixture,
            name: "invalid-blob-git",
            diffCommand: Self.rawDiff("M", "File.swift"),
            sizeCommand: "printf '1\\n'",
            blobCommand: "printf '\\377'"
        )

        let invalidSizeMessage = await failedComparison(
            repositoryURL: fixture.url,
            gitExecutableURL: invalidSizeGit
        )
        let invalidBlobMessage = await failedComparison(
            repositoryURL: fixture.url,
            gitExecutableURL: invalidBlobGit
        )

        XCTAssertEqual(invalidSizeMessage, "Git returned an invalid size for File.swift: not-a-size")
        XCTAssertEqual(invalidBlobMessage, "Git returned non-UTF-8 data for File.swift.")
    }

    func testBlobOutputLimitMapsToBlobLimitError() async throws {
        let fixture = try RepositoryFixture()
        defer { fixture.remove() }
        let executable = try makeGitShim(
            in: fixture,
            diffCommand: Self.rawDiff("M", "File.swift"),
            sizeCommand: "printf '1\\n'",
            blobCommand: "printf 'too-large'"
        )

        let message = await failedComparison(
            repositoryURL: fixture.url,
            gitExecutableURL: executable,
            maximumBlobBytes: 2
        )

        XCTAssertEqual(message, "Blob File.swift is 3 bytes, exceeding the limit of 2.")
    }

    func testExcessiveStandardErrorDoesNotBecomeBlobLimitError() async throws {
        let fixture = try RepositoryFixture()
        defer { fixture.remove() }
        let executable = try makeGitShim(
            in: fixture,
            diffCommand: Self.rawDiff("M", "File.swift"),
            sizeCommand: "printf '1\\n'",
            blobCommand: "/usr/bin/head -c 65537 /dev/zero >&2"
        )

        let message = await failedComparison(
            repositoryURL: fixture.url,
            gitExecutableURL: executable,
            maximumBlobBytes: 2
        )

        XCTAssertEqual(message, "Git returned more than 65536 bytes of error output for blob File.swift.")
        XCTAssertFalse(message.contains("Blob File.swift is"))
    }

    func testCancellationTerminatesTheRunningGitProcess() async throws {
        let fixture = try RepositoryFixture()
        defer { fixture.remove() }
        let started = fixture.url.appendingPathComponent("started")
        let terminated = fixture.url.appendingPathComponent("helper's termination")
        let markTermination = "printf terminated > \(PBTerminalUtil.shellQuote(terminated.path)); exit 143"
        let record = fixture.url.appendingPathComponent("cancellation-pid")
        let executable = try makeExecutableScript(
            in: fixture,
            body: """
            trap \(PBTerminalUtil.shellQuote(markTermination)) TERM
            printf '%s\\n' "$$" > \(PBTerminalUtil.shellQuote(record.path))
            : > \(PBTerminalUtil.shellQuote(started.path))
            while :; do :; done
            """
        )
        defer { terminateRecordedProcesses(at: record) }
        let invocation = startComparison(repositoryURL: fixture.url, gitExecutableURL: executable)
        defer { invocation.operation.cancel() }
        try await waitForFile(started)
        let identifiers = try recordedProcessIdentifiers(at: record)
        XCTAssertEqual(identifiers.count, 1)

        invocation.operation.cancel()
        let result = try await boundedResult(of: invocation.result)

        guard case let .failure(message) = result else {
            return XCTFail("Expected cancellation, received \(result)")
        }
        XCTAssertTrue(message.contains("CancellationError"), message)
        try await waitForFile(terminated)
        XCTAssertEqual(try String(contentsOf: terminated, encoding: .utf8), "terminated")
        try await waitForTerminatedProcesses(identifiers)
    }

    func testOutputLimitsIncludeTheBoundaryAndDrainBufferedEOFData() async throws {
        let fixture = try RepositoryFixture()
        defer { fixture.remove() }
        for byteCount in [0, 128 * 1024] {
            let executable = try makeGitShim(
                in: fixture,
                name: "boundary-git-\(byteCount)",
                diffCommand: Self.rawDiff("M", "File.swift"),
                sizeCommand: "printf '\(byteCount + 4)\\n'",
                blobCommand: """
                /usr/bin/head -c 65536 /dev/zero >&2 &
                errorProducer=$!
                \(byteCount == 0 ? ":" : "/usr/bin/head -c \(byteCount) /dev/zero")
                printf tail
                wait "$errorProducer"
                """
            )

            let comparison = try await successfulComparison(
                repositoryURL: fixture.url,
                gitExecutableURL: executable,
                maximumBlobBytes: byteCount + 4
            )

            XCTAssertEqual(comparison.files.first?.new?.text, String(repeating: "\0", count: byteCount) + "tail")
        }
    }

    func testRevisionOutputLimitReportsTheRevisionContext() async throws {
        let fixture = try RepositoryFixture()
        defer { fixture.remove() }
        let executable = try makeExecutableScript(
            in: fixture,
            body: "exec /usr/bin/head -c 4097 /dev/zero"
        )

        let message = await failedComparison(repositoryURL: fixture.url, gitExecutableURL: executable)

        XCTAssertEqual(message, "Git returned more than 4096 bytes for base revision.")
    }

    func testStderrAtItsLimitPreservesTheGitFailureDiagnostic() async throws {
        let fixture = try RepositoryFixture()
        defer { fixture.remove() }
        let executable = try makeExecutableScript(
            in: fixture,
            body: "/usr/bin/head -c 65529 /dev/zero >&2\nprintf failure >&2\nexit 7"
        )

        let message = await failedComparison(repositoryURL: fixture.url, gitExecutableURL: executable)

        XCTAssertTrue(message.contains("status 7"))
        XCTAssertTrue(message.hasSuffix("failure"))
        XCTAssertFalse(message.contains("more than"))
    }

    func testCancellationKillsATermResistantLeaderAndDescendant() async throws {
        try await assertCancellationCleansUpProcessGroup(leaderExitsFirst: false)
    }

    func testCancellationBeforeLaunchNeverRunsTheConfiguredExecutable() async throws {
        let fixture = try RepositoryFixture()
        defer { fixture.remove() }
        let started = fixture.url.appendingPathComponent("unexpected-launch")
        let executable = try makeExecutableScript(in: fixture, body: "touch \(PBTerminalUtil.shellQuote(started.path))")
        let result = ResultBox()
        #if DEBUG
            let operation = PBHistoryFlowRevisionProviderTestHarness.cancelledBeforeLaunch(
                gitExecutableURL: executable
            ) { message in
                result.complete(.failure(message ?? "Unexpected launch success"))
            }
            defer { operation.cancel() }
        #endif

        guard case let .failure(message) = try await boundedResult(of: result) else {
            return XCTFail("Expected cancellation before launch")
        }
        XCTAssertTrue(message.contains("CancellationError"), message)
        XCTAssertFalse(FileManager.default.fileExists(atPath: started.path))
    }

    func testCancellationAfterLeaderExitKillsTheInheritedPipeHolder() async throws {
        try await assertCancellationCleansUpProcessGroup(leaderExitsFirst: true)
    }

    func testRepeatedOutputOverflowKillsTheWholeProducerGroup() async throws {
        let fixture = try RepositoryFixture()
        defer { fixture.remove() }
        for iteration in 0 ..< 3 {
            let record = fixture.url.appendingPathComponent("producer-pids-\(iteration)")
            let release = fixture.url.appendingPathComponent("producer's release-\(iteration)")
            let executable = try makeGitShim(
                in: fixture,
                name: "overflow-git-\(iteration)",
                diffCommand: """
                trap '' TERM
                (
                    trap '' TERM
                    while [ ! -f \(PBTerminalUtil.shellQuote(release.path)) ]; do /bin/sleep 0.01; done
                    exec /usr/bin/yes
                ) &
                producer=$!
                printf '%s\\n%s\\n' "$$" "$producer" > \(PBTerminalUtil.shellQuote(record.path))
                touch \(PBTerminalUtil.shellQuote(release.path))
                wait "$producer"
                """
            )
            defer { terminateRecordedProcesses(at: record) }
            let invocation = startComparison(repositoryURL: fixture.url, gitExecutableURL: executable)
            defer { invocation.operation.cancel() }

            guard case let .failure(message) = try await boundedResult(of: invocation.result) else {
                return XCTFail("Expected changed-file output overflow")
            }
            XCTAssertEqual(message, "Git returned more than 25165824 bytes for changed-file list.")
            let identifiers = try recordedProcessIdentifiers(at: record)
            XCTAssertEqual(identifiers.count, 2)
            try await waitForTerminatedProcesses(identifiers)
        }
    }

    private func assertCancellationCleansUpProcessGroup(leaderExitsFirst: Bool) async throws {
        let fixture = try RepositoryFixture()
        defer { fixture.remove() }
        let record = fixture.url.appendingPathComponent("child group's pids")
        let descendantReady = fixture.url.appendingPathComponent("descendant-ready")
        let ready = fixture.url.appendingPathComponent("cancellation-ready")
        let executable = try makeExecutableScript(
            in: fixture,
            body: """
            trap '' TERM
            (
                trap '' TERM
                touch \(PBTerminalUtil.shellQuote(descendantReady.path))
                exec /bin/sleep 60
            ) &
            child=$!
            printf '%s\\n%s\\n' "$$" "$child" > \(PBTerminalUtil.shellQuote(record.path))
            while [ ! -f \(PBTerminalUtil.shellQuote(descendantReady.path)) ]; do /bin/sleep 0.01; done
            touch \(PBTerminalUtil.shellQuote(ready.path))
            \(leaderExitsFirst ? "exit 0" : "wait \"$child\"")
            """
        )
        defer { terminateRecordedProcesses(at: record) }
        let invocation = startComparison(repositoryURL: fixture.url, gitExecutableURL: executable)
        defer { invocation.operation.cancel() }
        try await waitForFile(ready)
        let identifiers = try recordedProcessIdentifiers(at: record)
        XCTAssertEqual(identifiers.count, 2)
        if leaderExitsFirst {
            let leader = try XCTUnwrap(identifiers.first)
            try await waitForCondition("leader exit while descendant retains pipes") { self.isZombie(leader) }
        }

        invocation.operation.cancel()
        invocation.operation.cancel()
        guard case let .failure(message) = try await boundedResult(of: invocation.result) else {
            return XCTFail("Expected process-group cancellation")
        }
        XCTAssertTrue(message.contains("CancellationError"), message)
        try await waitForTerminatedProcesses(identifiers)
    }

    private func boundedResult(of box: ResultBox) async throws -> InvocationResult {
        await fulfillment(of: [box.completed], timeout: 5)
        return try XCTUnwrap(box.completedResult)
    }

    private func recordedProcessIdentifiers(at record: URL) throws -> [pid_t] {
        try String(contentsOf: record, encoding: .utf8)
            .split(whereSeparator: \.isNewline)
            .compactMap { pid_t($0) }
    }

    private func terminateRecordedProcesses(at record: URL) {
        for identifier in (try? recordedProcessIdentifiers(at: record)) ?? [] where identifier > 1 {
            kill(identifier, SIGKILL)
        }
    }

    private func isZombie(_ identifier: pid_t) -> Bool {
        // libproc may refuse information for zombies. waitid observes our
        // direct child without reaping the identity held by the supervisor.
        var status = siginfo_t()
        if waitid(P_PID, id_t(identifier), &status, WEXITED | WNOHANG | WNOWAIT) == 0,
           status.si_pid == identifier
        {
            return [CLD_EXITED, CLD_KILLED, CLD_DUMPED].contains(status.si_code)
        }
        var information = proc_bsdinfo()
        let size = MemoryLayout<proc_bsdinfo>.size
        let count = proc_pidinfo(identifier, PROC_PIDTBSDINFO, 0, &information, Int32(size))
        return count == size && information.pbi_status == UInt32(SZOMB)
    }

    private func waitForTerminatedProcesses(_ identifiers: [pid_t]) async throws {
        try await waitForCondition("recorded git process group to terminate") {
            identifiers.allSatisfy { kill($0, 0) != 0 || self.isZombie($0) }
        }
        // The supervised leader must be reaped, not merely stopped as a zombie.
        if let leader = identifiers.first {
            XCTAssertNotEqual(kill(leader, 0), 0)
        }
    }

    private func waitForCondition(_ description: String, condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !condition() {
            guard ContinuousClock.now < deadline else {
                throw NSError(
                    domain: "HistoryFlowRevisionProviderTests",
                    code: 3,
                    userInfo: [NSLocalizedDescriptionKey: "Timed out waiting for \(description)"]
                )
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    /// Runs `body` with `environment` set in this process, which the
    /// provider's git inherits, and restores each variable afterwards.
    private func withEnvironment<T>(_ environment: [String: String], _ body: () async throws -> T) async rethrows -> T {
        let previous = environment.keys.map { key in (key, getenv(key).map { String(cString: $0) }) }
        for (key, value) in environment {
            setenv(key, value, 1)
        }
        defer {
            for (key, value) in previous {
                if let value {
                    setenv(key, value, 1)
                } else {
                    unsetenv(key)
                }
            }
        }
        return try await body()
    }

    private func successfulComparison(
        repositoryURL: URL,
        gitExecutableURL: URL = URL(fileURLWithPath: "/usr/bin/git"),
        base: String = "HEAD~1",
        target: String = "HEAD",
        maximumChangedFiles: Int = 500,
        maximumBlobBytes: Int = 2 * 1024 * 1024
    ) async throws -> RevisionComparison {
        let result = await startComparison(
            repositoryURL: repositoryURL,
            gitExecutableURL: gitExecutableURL,
            base: base,
            target: target,
            maximumChangedFiles: maximumChangedFiles,
            maximumBlobBytes: maximumBlobBytes
        ).result.value()
        switch result {
        case let .success(comparison):
            return comparison
        case let .failure(message):
            throw NSError(
                domain: "HistoryFlowRevisionProviderTests",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: message]
            )
        }
    }

    private func failedComparison(
        repositoryURL: URL,
        gitExecutableURL: URL = URL(fileURLWithPath: "/usr/bin/git"),
        base: String = "HEAD~1",
        target: String = "HEAD",
        maximumChangedFiles: Int = 500,
        maximumBlobBytes: Int = 2 * 1024 * 1024
    ) async -> String {
        let result = await startComparison(
            repositoryURL: repositoryURL,
            gitExecutableURL: gitExecutableURL,
            base: base,
            target: target,
            maximumChangedFiles: maximumChangedFiles,
            maximumBlobBytes: maximumBlobBytes
        ).result.value()
        switch result {
        case let .failure(message):
            return message
        case let .success(comparison):
            XCTFail("Expected failure, received \(comparison)")
            return ""
        }
    }

    private func startComparison(
        repositoryURL: URL,
        gitExecutableURL: URL,
        base: String = "HEAD~1",
        target: String = "HEAD",
        maximumChangedFiles: Int = 500,
        maximumBlobBytes: Int = 2 * 1024 * 1024
    ) -> (operation: PBHistoryFlowRevisionProviderTestOperation, result: ResultBox) {
        #if DEBUG
            let result = ResultBox()
            let operation = PBHistoryFlowRevisionProviderTestHarness.compareRepository(
                at: repositoryURL,
                gitExecutableURL: gitExecutableURL,
                base: base,
                target: target,
                maximumChangedFiles: maximumChangedFiles,
                maximumBlobBytes: maximumBlobBytes
            ) { data, errorDescription in
                do {
                    if let data {
                        let comparison = try JSONDecoder().decode(RevisionComparison.self, from: data)
                        result.complete(.success(comparison))
                    } else {
                        result.complete(.failure(errorDescription ?? "Unknown provider failure"))
                    }
                } catch {
                    result.complete(.failure("Could not decode provider result: \(error)"))
                }
            }
            return (operation, result)
        #else
            preconditionFailure("setUpWithError skips this Debug-only harness in Release.")
        #endif
    }

    private struct UncommittedResult {
        let comparison: RevisionComparison
        let diagnostics: [String]
    }

    /// Compares endpoints the harness names "HEAD", "INDEX" or "WORKTREE", or else a commit.
    private func uncommittedComparison(
        repositoryURL: URL,
        gitExecutableURL: URL = URL(fileURLWithPath: "/usr/bin/git"),
        base: String,
        target: String,
        maximumBlobBytes: Int = 2 * 1024 * 1024
    ) async throws -> UncommittedResult {
        let (data, diagnostics, error) = await compareEndpoints(
            repositoryURL: repositoryURL, gitExecutableURL: gitExecutableURL, base: base, target: target,
            maximumBlobBytes: maximumBlobBytes
        )
        guard let data else {
            throw NSError(
                domain: "HistoryFlowRevisionProviderTests",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: error ?? "Unknown provider failure"]
            )
        }
        return try UncommittedResult(comparison: JSONDecoder().decode(RevisionComparison.self, from: data), diagnostics: diagnostics)
    }

    private func failedUncommittedComparison(
        repositoryURL: URL,
        gitExecutableURL: URL = URL(fileURLWithPath: "/usr/bin/git"),
        base: String,
        target: String,
        maximumBlobBytes: Int = 2 * 1024 * 1024
    ) async -> String {
        let (data, _, error) = await compareEndpoints(
            repositoryURL: repositoryURL, gitExecutableURL: gitExecutableURL, base: base, target: target,
            maximumBlobBytes: maximumBlobBytes
        )
        XCTAssertNil(data, "Expected the comparison to fail")
        return error ?? ""
    }

    private func compareEndpoints(
        repositoryURL: URL,
        gitExecutableURL: URL,
        base: String,
        target: String,
        maximumBlobBytes: Int
    ) async -> (Data?, [String], String?) {
        #if DEBUG
            await withCheckedContinuation { continuation in
                _ = PBHistoryFlowRevisionProviderTestHarness.compareRepository(
                    at: repositoryURL,
                    gitExecutableURL: gitExecutableURL,
                    baseEndpoint: base,
                    targetEndpoint: target,
                    maximumChangedFiles: 500,
                    maximumBlobBytes: maximumBlobBytes
                ) { data, diagnostics, error in
                    continuation.resume(returning: (data, diagnostics, error))
                }
            }
        #else
            preconditionFailure("setUpWithError skips this Debug-only harness in Release.")
        #endif
    }

    private func headCommit(in repositoryURL: URL) async throws -> String? {
        #if DEBUG
            let (head, error): (String?, String?) = await withCheckedContinuation { continuation in
                PBHistoryFlowRevisionProviderTestHarness.headCommitInRepository(
                    at: repositoryURL, gitExecutableURL: URL(fileURLWithPath: "/usr/bin/git")
                ) { head, error in
                    continuation.resume(returning: (head, error))
                }
            }
            if let error {
                throw NSError(domain: "HistoryFlowRevisionProviderTests", code: 1, userInfo: [NSLocalizedDescriptionKey: error])
            }
            return head
        #else
            preconditionFailure("setUpWithError skips this Debug-only harness in Release.")
        #endif
    }

    /// Each file's old and new text, by path.
    private func texts(_ comparison: RevisionComparison) -> [String: [String?]] {
        Dictionary(uniqueKeysWithValues: comparison.files.map { ($0.path, [$0.old?.text, $0.new?.text]) })
    }

    private func makeGitShim(
        in fixture: RepositoryFixture,
        name: String = "git-shim",
        diffCommand: String,
        sizeCommand: String = "printf '0\\n'",
        blobCommand: String = "printf ''"
    ) throws -> URL {
        // The command follows `-C <path>`, and one `-c <setting>` when the provider names a path.
        try makeExecutableScript(
            in: fixture,
            name: name,
            body: """
            command=$3
            detail=${4-}
            if [ "$3" = -c ]; then command=$5; detail=${6-}; fi
            case "$command" in
              rev-parse) printf '1111111111111111111111111111111111111111\\n' ;;
              diff) \(diffCommand) ;;
              cat-file) if [ "$detail" = blob ]; then \(blobCommand); else \(sizeCommand); fi ;;
              *) printf 'unexpected command: %s\\n' "$*" >&2; exit 9 ;;
            esac
            """
        )
    }

    /// A shim's `printf` of `git diff --raw -z` output: one record of two regular files, then its `paths`.
    private static func rawDiff(_ status: String, _ paths: String...) -> String {
        let header = ":100644 100644 \(String(repeating: "1", count: 40)) \(String(repeating: "2", count: 40)) \(status)"
        return "printf '" + ([header] + paths).map { $0 + "\\0" }.joined() + "'"
    }

    private func makeExecutableScript(
        in fixture: RepositoryFixture,
        name: String = "git-shim",
        body: String
    ) throws -> URL {
        let path = fixture.url.appendingPathComponent(name)
        try "#!/bin/sh\nset -eu\n\(body)\n".write(to: path, atomically: true, encoding: .utf8)
        guard chmod(path.path, 0o700) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        return path
    }

    private func waitForFile(_ url: URL) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !FileManager.default.fileExists(atPath: url.path) {
            guard ContinuousClock.now < deadline else {
                throw NSError(
                    domain: "HistoryFlowRevisionProviderTests",
                    code: 2,
                    userInfo: [NSLocalizedDescriptionKey: "Timed out waiting for \(url.path)"]
                )
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}
