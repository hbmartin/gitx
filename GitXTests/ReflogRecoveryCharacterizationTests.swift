@testable import GitX
import XCTest

final class ReflogRecoveryCharacterizationTests: XCTestCase {
    func testReflogUsesEventTimeAndRetainsReplacedCommit() throws {
        let fixture = try ReflogGitFixture()
        defer { fixture.remove() }
        let original = try fixture.git(["rev-parse", "HEAD"])
        try fixture.git(["commit", "--amend", "--no-edit", "--date=2001-01-01T00:00:00Z"])
        let current = try fixture.git(["rev-parse", "HEAD"])
        XCTAssertNotEqual(original, current)
        let output = try fixture.git(["reflog", "show", "--date=iso-strict", "--format=%H%x00%gD%x00%gs", "HEAD"])
        XCTAssertTrue(output.contains(original))
        XCTAssertTrue(output.contains("commit (amend)"))
        XCTAssertFalse(output.contains("HEAD@{2001-01-01"))
        XCTAssertEqual(try fixture.git(["show", "--format=%s", "--no-patch", original]), "initial")
    }

    func testResetModesSeparateHeadIndexAndWorkingCopy() throws {
        for mode in ["--soft", "--mixed", "--hard"] {
            let fixture = try ReflogGitFixture()
            defer { fixture.remove() }
            let target = try fixture.git(["rev-parse", "HEAD"])
            try fixture.write("tracked.txt", "second\n")
            try fixture.git(["commit", "-am", "second"])
            let previous = try fixture.git(["rev-parse", "HEAD"])
            try fixture.write("tracked.txt", "staged\n")
            try fixture.git(["add", "tracked.txt"])
            try fixture.write("tracked.txt", "working\n")
            try fixture.git(["branch", "recovery/before-reset", previous])
            try fixture.git(["reset", mode, "--no-recurse-submodules", target])
            XCTAssertEqual(try fixture.git(["rev-parse", "HEAD"]), target)
            XCTAssertEqual(try fixture.git(["rev-parse", "recovery/before-reset"]), previous)
            XCTAssertEqual(try fixture.git(["show", ":tracked.txt"]), mode == "--soft" ? "staged" : "initial")
            XCTAssertEqual(try String(contentsOf: fixture.url.appendingPathComponent("tracked.txt"), encoding: .utf8), mode == "--hard" ? "initial\n" : "working\n")
        }
    }

    func testHardResetRemovesObstructingIgnoredDirectoryButLeavesUnrelatedFiles() throws {
        let fixture = try ReflogGitFixture()
        defer { fixture.remove() }
        try fixture.write("obstruction", "tracked target\n")
        try fixture.git(["add", "obstruction"])
        try fixture.git(["commit", "-m", "add target"])
        let target = try fixture.git(["rev-parse", "HEAD"])
        try fixture.git(["rm", "obstruction"])
        try fixture.git(["commit", "-m", "remove target"])
        try fixture.write(".git/info/exclude", "obstruction/\n")
        try fixture.write("obstruction/ignored.txt", "local content\n")
        try fixture.write("unrelated.txt", "keep\n")
        try fixture.git(["reset", "--hard", target])
        XCTAssertEqual(try String(contentsOf: fixture.url.appendingPathComponent("obstruction"), encoding: .utf8), "tracked target\n")
        XCTAssertEqual(try String(contentsOf: fixture.url.appendingPathComponent("unrelated.txt"), encoding: .utf8), "keep\n")
    }

    func testHeadReflogsAreLocalToEachWorktreeAndBranchReflogsAreShared() throws {
        let fixture = try ReflogGitFixture()
        defer { fixture.remove() }
        let linked = fixture.url.appendingPathComponent("linked")
        try fixture.git(["worktree", "add", "-b", "topic", linked.path])
        try fixture.git(["-C", linked.path, "commit", "--allow-empty", "-m", "linked-only"])
        let linkedHead = try fixture.git(["-C", linked.path, "rev-parse", "HEAD"])
        XCTAssertFalse(try fixture.git(["reflog", "--format=%H", "HEAD"]).contains(linkedHead))
        XCTAssertTrue(try fixture.git(["-C", linked.path, "reflog", "--format=%H", "HEAD"]).contains(linkedHead))
        XCTAssertTrue(try fixture.git(["reflog", "--format=%H", "refs/heads/topic"]).contains(linkedHead))
    }

    func testHardResetReplacesStagedGitlinkEvenWithoutRecursiveSubmoduleReset() throws {
        let fixture = try ReflogGitFixture()
        let nested = try ReflogGitFixture()
        defer { fixture.remove(); nested.remove() }
        let head = try fixture.git(["rev-parse", "HEAD"])
        try fixture.stageNestedRepositoryOverTrackedFile(nested)
        XCTAssertTrue(try fixture.git(["ls-files", "--stage", "tracked.txt"]).hasPrefix("160000 "))
        XCTAssertTrue(try fixture.git(["diff", "--name-only", head, head]).isEmpty)
        try fixture.git(["reset", "--hard", "--no-recurse-submodules", head])
        XCTAssertEqual(try fixture.git(["rev-parse", "HEAD"]), head)
        XCTAssertEqual(try String(contentsOf: fixture.url.appendingPathComponent("tracked.txt"), encoding: .utf8), "initial\n")
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.url.appendingPathComponent("tracked.txt/untracked.txt").path))
    }

    func testNonrecursiveHardResetCreatesSubmoduleDirectoriesAndReplacesObstructions() throws {
        for obstruction in ["missing", "file", "symlink"] {
            let fixture = try ReflogGitFixture()
            let child = try ReflogGitFixture()
            defer { fixture.remove(); child.remove() }
            try fixture.git(["-c", "protocol.file.allow=always", "submodule", "add", child.url.path, "module"])
            try fixture.git(["commit", "-am", "add submodule"])
            let module = fixture.url.appendingPathComponent("module")
            try FileManager.default.removeItem(at: module)
            if obstruction == "file" {
                try fixture.write("module", "untracked obstruction\n")
            } else if obstruction == "symlink" {
                try FileManager.default.createSymbolicLink(at: module, withDestinationURL: child.url)
            }
            try fixture.git(["reset", "--hard", "--no-recurse-submodules", "HEAD"])
            let attributes = try FileManager.default.attributesOfItem(atPath: module.path)
            XCTAssertEqual(attributes[.type] as? FileAttributeType, .typeDirectory, obstruction)
            XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: module.path).isEmpty, obstruction)
            XCTAssertEqual(try String(contentsOf: child.url.appendingPathComponent("tracked.txt"), encoding: .utf8), "initial\n")
        }
    }
}

/// The external process waits for an explicit release token. XCTest observes
/// the started marker, changes Git through another process, then releases it.
final nonisolated class ReflogResetExecutionGate: Sendable {
    let context: GitX.PBTaskExecutionContext
    let started: URL
    private let release: URL

    init(repository: PBGitRepository, fixture: ReflogGitFixture, command: String = "reset") throws {
        let original = try repository.task(withArguments: []).executionContext()
        started = fixture.url.appendingPathComponent(".git/gitx-reset-started")
        release = fixture.url.appendingPathComponent(".git/gitx-reset-release")
        let wrapper = fixture.url.appendingPathComponent(".git/gitx-reset-wrapper")
        let script = """
        #!/bin/sh
        for argument in "$@"; do
            if [ "$argument" = "$GITX_GATE_COMMAND" ]; then
                /usr/bin/touch "$GITX_RESET_STARTED"
                while [ ! -f "$GITX_RESET_RELEASE" ]; do /bin/sleep 0.01; done
            fi
        done
        exec "$GITX_RESET_REAL_GIT" "$@"
        """
        try Data(script.utf8).write(to: wrapper)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: wrapper.path)
        var environment = original.environment
        environment["GITX_GATE_COMMAND"] = command
        environment["GITX_RESET_STARTED"] = started.path
        environment["GITX_RESET_RELEASE"] = release.path
        environment["GITX_RESET_REAL_GIT"] = original.launchPath
        context = GitX.PBTaskExecutionContext(launchPath: wrapper.path, arguments: original.arguments,
                                              environment: environment, workingDirectory: original.workingDirectory)
    }

    func open() throws {
        try Data("release\n".utf8).write(to: release)
    }
}

final class ReflogGitFixture {
    let url: URL

    /// `refFormat` selects Git's reference backend, such as "reftable"; nil
    /// keeps the test Git's default (the files backend). Without
    /// `logsReferenceUpdates`, reflogs are off from the first commit, so no
    /// reference has one; `reflog drop` would need Git 2.50.
    init(refFormat: String? = nil, logsReferenceUpdates: Bool = true) throws {
        url = GitXTestGitEnvironment.temporaryDirectory.appendingPathComponent("GitXReflog-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        do {
            try git(["init", "--quiet", "--initial-branch=main"] + (refFormat.map { ["--ref-format=\($0)"] } ?? []))
        } catch {
            remove()
            throw error
        }
        try git(["config", "user.name", "Reflog Tests"])
        try git(["config", "user.email", "reflog@example.invalid"])
        if !logsReferenceUpdates {
            try git(["config", "core.logAllRefUpdates", "false"])
        }
        try write("tracked.txt", "initial\n")
        try git(["add", "tracked.txt"])
        try git(["commit", "--quiet", "-m", "initial"])
    }

    func remove() {
        try? FileManager.default.removeItem(at: url)
    }

    func write(_ path: String, _ text: String) throws {
        let destination = url.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: destination, atomically: true, encoding: .utf8)
    }

    func stageNestedRepositoryOverTrackedFile(_ nested: ReflogGitFixture) throws {
        let destination = url.appendingPathComponent("tracked.txt")
        try FileManager.default.removeItem(at: destination)
        try FileManager.default.copyItem(at: nested.url, to: destination)
        try write("tracked.txt/untracked.txt", "preserve nested local content\n")
        try git(["add", "tracked.txt"])
    }

    @discardableResult
    func git(_ arguments: [String]) throws -> String {
        try GitXTestGitFixture.run(arguments, in: url).standardOutput.trimmingCharacters(in: .newlines)
    }
}
