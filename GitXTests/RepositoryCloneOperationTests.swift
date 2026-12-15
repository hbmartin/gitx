import Foundation
@testable import GitX
import Synchronization
import XCTest

final class RepositoryCloneOperationTests: XCTestCase {
    private var scratch: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        scratch = GitXTestGitEnvironment.temporaryDirectory.appendingPathComponent("GitXCloneOperation-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let scratch {
            try? FileManager.default.removeItem(at: scratch)
        }
        try super.tearDownWithError()
    }

    // MARK: - Progress parsing

    /// The Clone panel asks for the address first, then the destination;
    /// anything else typed is left for Git to judge.
    func testTheClonePanelNeedsAnAddressAndADestination() {
        XCTAssertEqual(ClonePanelInput(source: "", destination: "/tmp/clone").problem, "Repository URL is required")
        XCTAssertEqual(ClonePanelInput(source: "", destination: "").problem, "Repository URL is required")
        XCTAssertEqual(ClonePanelInput(source: "https://example.invalid/repo.git", destination: "").problem, "Destination path is required")
        XCTAssertNil(ClonePanelInput(source: "https://example.invalid/repo.git", destination: "/tmp/clone").problem)
        XCTAssertNil(ClonePanelInput(source: " ", destination: " ").problem)
    }

    func testCarriageReturnsSeparateEachRewriteOfAProgressLine() {
        var parser = GitCloneProgressParser()

        let updates = parser.consume(Data("Receiving objects:  45% (45/100)\rReceiving objects:  46% (46/100)\r".utf8))

        XCTAssertEqual(updates, [
            GitCloneProgress(text: "Receiving objects:  45% (45/100)", fraction: 0.45),
            GitCloneProgress(text: "Receiving objects:  46% (46/100)", fraction: 0.46),
        ])
    }

    func testRemoteLinesLoseTheirPrefixAndLinesWithoutAPercentageHaveNoFraction() {
        var parser = GitCloneProgressParser()

        let updates = parser.consume(Data(
            "Cloning into 'x'...\nremote: Enumerating objects: 3, done.\nremote: Counting objects: 100% (3/3), done.\n".utf8
        ))

        XCTAssertEqual(updates, [
            GitCloneProgress(text: "Cloning into 'x'...", fraction: nil),
            GitCloneProgress(text: "Enumerating objects: 3, done.", fraction: nil),
            GitCloneProgress(text: "Counting objects: 100% (3/3), done.", fraction: 1),
        ])
    }

    func testALineSplitAcrossChunksIsReadOnceWhole() {
        var parser = GitCloneProgressParser()

        XCTAssertEqual(parser.consume(Data("Resolving del".utf8)), [])
        XCTAssertEqual(
            parser.consume(Data("tas:  50% (1/2)\r".utf8)),
            [GitCloneProgress(text: "Resolving deltas:  50% (1/2)", fraction: 0.5)]
        )
    }

    func testFinishReadsALineGitDidNotEnd() {
        var parser = GitCloneProgressParser()

        XCTAssertEqual(parser.consume(Data("Updating files: 100% (2/2), done.".utf8)), [])
        XCTAssertEqual(parser.finish(), [GitCloneProgress(text: "Updating files: 100% (2/2), done.", fraction: 1)])
        XCTAssertEqual(parser.finish(), [])
    }

    func testHintsAndWarningsAreNotShownButAreKeptForTheFailure() {
        var parser = GitCloneProgressParser()

        let updates = parser.consume(Data("""
        fatal: destination path 'x' already exists and is not an empty directory.
        remote: error: denied
        hint: try again
        warning: careful
        remote: warning: careful too

        """.utf8))

        XCTAssertEqual(updates, [])
        XCTAssertEqual(parser.diagnostics, [
            "fatal: destination path 'x' already exists and is not an empty directory.",
            "remote: error: denied",
            "hint: try again",
            "warning: careful",
            "remote: warning: careful too",
        ])
    }

    /// A remote can end its lines with CRLF. That ends a line as LF does,
    /// even when a chunk ends between the two, while a carriage return alone
    /// still only rewrites a progress line.
    func testLinesEndedWithCRLFAreKeptForTheFailure() {
        var parser = GitCloneProgressParser()

        let updates = parser.consume(Data("Receiving objects:  50% (1/2)\rremote: fatal: no such repository\r\nschwerwiegend: Ende\r\n".utf8))

        XCTAssertEqual(updates.first, GitCloneProgress(text: "Receiving objects:  50% (1/2)", fraction: 0.5))
        XCTAssertEqual(parser.diagnostics, ["remote: fatal: no such repository", "schwerwiegend: Ende"])

        var split = GitCloneProgressParser()
        _ = split.consume(Data("remote: fatal: no such repository\r".utf8))
        _ = split.consume(Data("\nfatal: Could not read from remote repository.\r".utf8))
        _ = split.consume(Data("\n".utf8))
        _ = split.consume(Data("Receiving objects:  50% (1/2)\r".utf8))
        _ = split.consume(Data("Receiving objects: 100% (2/2)\r".utf8))

        XCTAssertEqual(split.diagnostics, ["remote: fatal: no such repository", "fatal: Could not read from remote repository."])
    }

    /// Where a chunk splits Git's output must not change what a failure
    /// shows: a CRLF split between two chunks ends its line just as a CRLF
    /// in one chunk does, including the counters Git wrapped below a phase
    /// title, which belong to that title and are never a diagnostic.
    func testDiagnosticsAreTheSameWhereverAChunkSplitsTheOutput() {
        let output = Data((
            "remote: Counting objects:\r\nremote: 1234, done.\r\nReceiving objects:\r\n 45% (45/100)\r 100% (100/100), done.\r\n"
                + "remote: fatal: no such repository\r\nfatal: Could not read from remote repository.\r\n"
        ).utf8)
        var whole = GitCloneProgressParser()
        let wholeUpdates = whole.consume(output) + whole.finish()
        XCTAssertEqual(whole.diagnostics, [
            "remote: fatal: no such repository",
            "fatal: Could not read from remote repository.",
        ])
        for split in 1 ..< output.count {
            var parser = GitCloneProgressParser()
            let updates = parser.consume(output.prefix(split)) + parser.consume(output.dropFirst(split)) + parser.finish()
            XCTAssertEqual(parser.diagnostics, whole.diagnostics, "Split after byte \(split)")
            XCTAssertEqual(updates, wholeUpdates, "Split after byte \(split)")
        }
        var bytewise = GitCloneProgressParser()
        var bytewiseUpdates: [GitCloneProgress] = []
        for byte in output {
            bytewiseUpdates += bytewise.consume(Data([byte]))
        }
        bytewiseUpdates += bytewise.finish()
        XCTAssertEqual(bytewise.diagnostics, whole.diagnostics)
        XCTAssertEqual(bytewiseUpdates, wholeUpdates)
    }

    func testOnlyTheLastFewDiagnosticsAreKept() {
        var parser = GitCloneProgressParser()

        _ = parser.consume(Data((1 ... 10).map { "error: \($0)\n" }.joined().utf8))

        XCTAssertEqual(parser.diagnostics, (3 ... 10).map { "error: \($0)" })
    }

    /// Git translates "fatal:", and a failed checkout explains itself in
    /// lines with no prefix at all, so every line Git ends with a newline
    /// counts, whatever its language.
    func testGitsLastLinesAreKeptInAnyLanguage() {
        var parser = GitCloneProgressParser()

        _ = parser.consume(Data("Klone nach '/tmp/x' ...\nSchwerwiegend: Repository 'https://example.com/r.git/' nicht gefunden\n".utf8))

        XCTAssertEqual(parser.diagnostics, [
            "Klone nach '/tmp/x' ...",
            "Schwerwiegend: Repository 'https://example.com/r.git/' nicht gefunden",
        ])
    }

    func testProgressLinesAreNotPartOfTheExplanation() {
        var parser = GitCloneProgressParser()

        _ = parser.consume(Data("Receiving objects:  45% (45/100)\rReceiving objects: 100% (100/100), done.\nfatal: early EOF\n".utf8))

        XCTAssertEqual(parser.diagnostics, ["fatal: early EOF"])
    }

    /// Past 80 columns Git ends a phase's title with a newline and prints only
    /// the counters after it, both for its own phases and behind "remote: ".
    func testAPhaseGitSplitsOverTwoLinesIsReadAsOne() {
        var parser = GitCloneProgressParser()
        let stream = "remote: Compressing objects:" + String(repeating: " ", count: 20) + "\n"
            + "remote:   50% (1/2)" + String(repeating: " ", count: 10) + "\r"
            + "remote:  100% (2/2), done.     \n"
            + "Receiving objects:     \n  45% (45/100), 1.00 MiB | 2.00 MiB/s   \r"
            + "  100% (100/100), 2.00 MiB | 2.00 MiB/s, done.\n"

        XCTAssertEqual(parser.consume(Data(stream.utf8)), [
            GitCloneProgress(text: "Compressing objects: 50% (1/2)", fraction: 0.5),
            GitCloneProgress(text: "Compressing objects: 100% (2/2), done.", fraction: 1),
            GitCloneProgress(text: "Receiving objects: 45% (45/100), 1.00 MiB | 2.00 MiB/s", fraction: 0.45),
            GitCloneProgress(text: "Receiving objects: 100% (100/100), 2.00 MiB | 2.00 MiB/s, done.", fraction: 1),
        ])
        XCTAssertEqual(parser.diagnostics, [], "A title waiting for its counters is not Git explaining a failure")
    }

    func testAPercentageCountsOnlyInGitsPhaseShape() {
        XCTAssertNil(GitCloneProgressParser.progress(forLine: "Note: 50% of nothing")?.fraction)
        XCTAssertNil(GitCloneProgressParser.progress(forLine: "Receiving objects: 101% (1/1)")?.fraction)
        XCTAssertNil(GitCloneProgressParser.progress(forLine: "Receiving objects 45% (1/1)")?.fraction)
        XCTAssertEqual(GitCloneProgressParser.progress(forLine: "Réception d'objets:  45% (45/100)")?.fraction, 0.45)
        XCTAssertNil(GitCloneProgressParser.progress(forLine: "remote: "))
    }

    func testProgressNeverShowsCredentials() {
        XCTAssertEqual(
            GitCloneProgressParser.progress(forLine: "remote: Mirroring https://user:secret@example.com/r.git")?.text,
            "Mirroring https://[redacted]@example.com/r.git"
        )
        var parser = GitCloneProgressParser()
        _ = parser.consume(Data("fatal: unable to access 'https://user:secret@example.com/r.git/'\n".utf8))
        XCTAssertEqual(parser.diagnostics, ["fatal: unable to access 'https://[redacted]@example.com/r.git/'"])
    }

    func testOnlyGitsOwnPhaseNamesAreLogged() {
        XCTAssertEqual(GitCloneProgressParser.loggablePhase(of: "Receiving objects:  45% (45/100)"), "Receiving objects")
        XCTAssertNil(GitCloneProgressParser.loggablePhase(of: "Cloning into '/Users/someone/secret-project'..."))
        XCTAssertNil(GitCloneProgressParser.loggablePhase(of: "Mirroring https://[redacted]@example.com/r.git"))
    }

    // MARK: - Request

    func testATypedAddressLosesSurroundingWhitespaceAndStaysBehindTheOptionSeparator() {
        let request = RepositoryCloneRequest(source: "  https://example.com/r.git \n", destinationPath: "/tmp/a b/c", bare: false)

        XCTAssertEqual(request.arguments, ["clone", "--progress", "--", "https://example.com/r.git", "/tmp/a b/c"])
    }

    /// Something that looks like an option is a folder name to Git after
    /// "--", and like any relative path it names a folder in the home folder.
    func testASourceThatLooksLikeAnOptionIsAPathBehindTheOptionSeparator() {
        let request = RepositoryCloneRequest(source: "  -uploadpack=evil \n", destinationPath: "/tmp/a b/c", bare: false)

        XCTAssertEqual(request.arguments, ["clone", "--progress", "--", NSHomeDirectory() + "/-uploadpack=evil", "/tmp/a b/c"])
    }

    /// A browsed folder whose name ends in a space is cloned, not a sibling
    /// that lacks the space.
    func testAnExistingSourceFolderIsKeptExactlyAsNamed() throws {
        let spaced = scratch.appendingPathComponent("repo ")
        try FileManager.default.createDirectory(at: spaced, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: scratch.appendingPathComponent("repo"), withIntermediateDirectories: true)

        let request = RepositoryCloneRequest(source: spaced.path, destinationPath: "/tmp/x", bare: false)

        XCTAssertEqual(request.source, spaced.path)
    }

    /// Git would read a relative path from the folder it runs in, the
    /// destination's closest existing folder, so the same text could name
    /// different repositories. It names one in the home folder instead.
    func testALocalSourceResolvesAgainstTheHomeFolder() {
        let home = NSHomeDirectory()
        for (typed, expected) in [
            ("Projects/repo", home + "/Projects/repo"),
            ("~/Projects/repo", home + "/Projects/repo"),
            ("./repo", home + "/repo"),
            ("/srv/../srv/repo", "/srv/repo"),
        ] {
            XCTAssertEqual(RepositoryCloneRequest(source: typed, destinationPath: "/tmp/x", bare: false).source, expected, typed)
        }
    }

    func testAddressesReachGitAsTyped() {
        for address in [
            "git@example.com:owner/repo.git", "host:repo", "https://example.com/r.git",
            "file:///tmp/r", "ssh://git@example.com/r.git",
        ] {
            XCTAssertEqual(RepositoryCloneRequest(source: address, destinationPath: "/tmp/x", bare: false).source, address)
        }
    }

    func testAnScpStyleSourceReachesGitUnchangedForABareClone() {
        let request = RepositoryCloneRequest(source: "git@example.com:owner/repo.git", destinationPath: "/tmp/repo.git", bare: true)

        XCTAssertEqual(
            request.arguments,
            ["clone", "--progress", "--bare", "--", "git@example.com:owner/repo.git", "/tmp/repo.git"]
        )
    }

    func testTheDestinationExpandsTheHomeFolderAndIsStandardized() {
        let request = RepositoryCloneRequest(source: "x", destinationPath: "~/Projects/../Code/x", bare: false)

        XCTAssertEqual(request.destination.path, NSHomeDirectory() + "/Code/x")
    }

    func testARelativeDestinationResolvesAgainstTheHomeFolder() {
        let request = RepositoryCloneRequest(source: "x", destinationPath: "Clones/r", bare: false)

        XCTAssertEqual(request.destination.path, NSHomeDirectory() + "/Clones/r")
    }

    func testGitRunsInTheClosestFolderThatExists() {
        let request = RepositoryCloneRequest(
            source: "x",
            destinationPath: scratch.appendingPathComponent("a/b/clone").path,
            bare: false
        )

        XCTAssertEqual(request.workingDirectory.standardizedFileURL.path, scratch.standardizedFileURL.path)
    }

    // MARK: - Operation

    func testTheCloneTaskUsesTheSelectedGitWithoutATimeout() throws {
        let operation = RepositoryCloneOperation(
            request: RepositoryCloneRequest(source: "x", destinationPath: scratch.appendingPathComponent("y").path, bare: false),
            gitPath: { "/usr/bin/true" }
        )

        let task = try XCTUnwrap(operation.makeTask())

        XCTAssertEqual(task.timeout, 0, "A clone may take as long as it needs; a timeout would kill it")
        XCTAssertFalse(task.capturesStandardOutput)
        XCTAssertEqual(task.additionalEnvironment?["GIT_TERMINAL_PROMPT"] as? String, "0")
        XCTAssertEqual(Set(task.removedEnvironmentKeys ?? []), [
            "GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_COMMON_DIR", "GIT_OBJECT_DIRECTORY",
            "GIT_ALTERNATE_OBJECT_DIRECTORIES", "GIT_QUARANTINE_PATH", "GIT_NAMESPACE",
        ])
    }

    func testWithoutASelectedGitTheCloneFailsBeforeRunning() {
        let destination = scratch.appendingPathComponent("y")
        let operation = RepositoryCloneOperation(
            request: RepositoryCloneRequest(source: "x", destinationPath: destination.path, bare: false),
            gitPath: { nil }
        )

        XCTAssertNil(operation.makeTask())
        XCTAssertThrowsError(try operation.run(progress: { _ in })) { error in
            XCTAssertEqual((error as NSError).localizedDescription, "Couldn’t clone x")
            XCTAssertTrue((error as NSError).localizedRecoverySuggestion?.contains("Settings") == true)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }

    func testTheSelectedGitRunsWithTheCloneArgumentsAndItsProgressIsDelivered() throws {
        let git = try fakeGit("""
        printf '%s\\n' "$@" > "$0.arguments"
        printf "Cloning into 'y'...\\n" >&2
        printf 'Receiving objects:  50%% (1/2)\\rReceiving objects: 100%% (2/2), done.\\n' >&2
        exit 0
        """)
        let destination = scratch.appendingPathComponent("y")
        let collected = Collected()
        let queue = DispatchQueue(label: "clone-progress-test")
        let operation = RepositoryCloneOperation(
            request: RepositoryCloneRequest(source: "git@example.com:o/r.git", destinationPath: destination.path, bare: false),
            gitPath: { git.path },
            deliveryQueue: queue
        )

        try operation.run(progress: { collected.append($0) })
        queue.sync {}

        let arguments = try String(contentsOfFile: git.path + ".arguments", encoding: .utf8)
        XCTAssertEqual(arguments, (["clone", "--progress", "--", "git@example.com:o/r.git", destination.path] + [""]).joined(separator: "\n"))
        // Only the newest line of each chunk of output is shown.
        XCTAssertEqual(collected.items.last, GitCloneProgress(text: "Receiving objects: 100% (2/2), done.", fraction: 1))
    }

    func testAFailedCloneExplainsWithGitsOwnMessage() throws {
        let git = try fakeGit("""
        printf "fatal: repository 'https://example.com/r.git/' not found\\n" >&2
        exit 128
        """)
        let operation = RepositoryCloneOperation(
            request: RepositoryCloneRequest(source: "https://example.com/r.git", destinationPath: scratch.appendingPathComponent("y").path, bare: false),
            gitPath: { git.path }
        )

        XCTAssertThrowsError(try operation.run(progress: { _ in })) { error in
            let error = error as NSError
            XCTAssertEqual(error.localizedDescription, "Couldn’t clone https://example.com/r.git")
            XCTAssertEqual(
                error.localizedRecoverySuggestion,
                "fatal: repository 'https://example.com/r.git/' not found"
            )
            XCTAssertEqual(error.localizedFailureReason, error.localizedRecoverySuggestion)
            XCTAssertNotNil(error.userInfo[NSUnderlyingErrorKey])
        }
    }

    func testAFailedCloneNeverShowsCredentials() throws {
        let git = try fakeGit("""
        printf "fatal: unable to access 'https://user:secret@example.com/r.git/': Could not resolve host: example.com\\n" >&2
        exit 128
        """)
        let operation = RepositoryCloneOperation(
            request: RepositoryCloneRequest(
                source: "https://user:secret@example.com/r.git",
                destinationPath: scratch.appendingPathComponent("y").path,
                bare: false
            ),
            gitPath: { git.path }
        )

        XCTAssertThrowsError(try operation.run(progress: { _ in })) { error in
            let error = error as NSError
            XCTAssertEqual(error.localizedDescription, "Couldn’t clone https://[redacted]@example.com/r.git")
            XCTAssertEqual(
                error.localizedRecoverySuggestion,
                "fatal: unable to access 'https://[redacted]@example.com/r.git/': Could not resolve host: example.com"
            )
            XCTAssertEqual(error.localizedFailureReason, error.localizedRecoverySuggestion)
        }
    }

    func testAGitThatCannotRunIsNamedInTheFailure() {
        let missing = scratch.appendingPathComponent("no-such-git").path
        let operation = RepositoryCloneOperation(
            request: RepositoryCloneRequest(source: "x", destinationPath: scratch.appendingPathComponent("y").path, bare: false),
            gitPath: { missing }
        )

        XCTAssertThrowsError(try operation.run(progress: { _ in })) { error in
            let reason = (error as NSError).localizedRecoverySuggestion ?? ""
            XCTAssertTrue(reason.contains("couldn’t run Git at \(missing)"), reason)
        }
    }

    func testAGitThatExitsSilentlyIsReportedWithItsStatus() throws {
        let git = try fakeGit("exit 3")
        let operation = RepositoryCloneOperation(
            request: RepositoryCloneRequest(source: "x", destinationPath: scratch.appendingPathComponent("y").path, bare: false),
            gitPath: { git.path }
        )

        XCTAssertThrowsError(try operation.run(progress: { _ in })) { error in
            XCTAssertEqual((error as NSError).localizedRecoverySuggestion, "Git exited with status 3 without explaining why.")
        }
    }

    func testAGitStoppedByASignalSaysSo() throws {
        let git = try fakeGit("kill -KILL $$")
        let operation = RepositoryCloneOperation(
            request: RepositoryCloneRequest(source: "x", destinationPath: scratch.appendingPathComponent("y").path, bare: false),
            gitPath: { git.path }
        )

        XCTAssertThrowsError(try operation.run(progress: { _ in })) { error in
            XCTAssertEqual((error as NSError).localizedRecoverySuggestion, "Git was stopped before it finished.")
        }
    }

    // MARK: - Real Git

    /// GitX can inherit GIT_DIR or GIT_WORK_TREE, as when it is started from
    /// a shell inside a repository. The clone must still land where the
    /// panel says.
    func testInheritedRepositorySelectorsDoNotRedirectTheClone() throws {
        let source = try makeSource()
        defer { source.remove() }
        let decoy = scratch.appendingPathComponent("decoy")
        try FileManager.default.createDirectory(at: decoy, withIntermediateDirectories: true)
        let destination = scratch.appendingPathComponent("clone")

        try withEnvironment(["GIT_DIR": decoy.appendingPathComponent(".git").path, "GIT_WORK_TREE": decoy.path]) {
            try realOperation(source: source.url.path, destination: destination, bare: false).run(progress: { _ in })
        }

        XCTAssertTrue(FileManager.default.fileExists(atPath: destination.appendingPathComponent(".git").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: destination.appendingPathComponent("file-1.txt").path))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: decoy.path), [])
    }

    /// A clone whose checkout fails ends Git's explanation with advice in
    /// lines that have no "fatal:" prefix.
    func testAFailedCheckoutKeepsGitsAdvice() throws {
        let source = try makeSource()
        defer { source.remove() }
        try source.write(".gitattributes", "* filter=gitxfail\n")
        try source.git(["add", "."])
        try source.git(["commit", "--quiet", "-m", "filtered"])
        let destination = scratch.appendingPathComponent("clone")

        try withEnvironment([
            "GIT_CONFIG_COUNT": "2",
            "GIT_CONFIG_KEY_0": "filter.gitxfail.smudge", "GIT_CONFIG_VALUE_0": "false",
            "GIT_CONFIG_KEY_1": "filter.gitxfail.required", "GIT_CONFIG_VALUE_1": "true",
        ]) {
            XCTAssertThrowsError(try realOperation(source: source.url.path, destination: destination, bare: false).run(progress: { _ in })) { error in
                let reason = (error as NSError).localizedRecoverySuggestion ?? ""
                XCTAssertTrue(reason.contains("Clone succeeded, but checkout failed."), reason)
                XCTAssertTrue(reason.contains("git restore --source=HEAD :/"), reason)
            }
        }
    }

    func testCloningOverTheFileTransportReportsGitsProgress() throws {
        let source = try makeSource()
        defer { source.remove() }
        let destination = scratch.appendingPathComponent("clone")
        let collected = Collected()
        let queue = DispatchQueue(label: "clone-progress-test")
        let operation = realOperation(source: "file://" + source.url.path, destination: destination, bare: false, queue: queue)

        try operation.run(progress: { collected.append($0) })
        queue.sync {}

        XCTAssertEqual(try git(["rev-parse", "HEAD"], in: destination), try source.git(["rev-parse", "HEAD"]))
        XCTAssertTrue(collected.items.contains { $0.fraction != nil }, "\(collected.items)")
    }

    func testABareCloneHasNoWorkingTree() throws {
        let source = try makeSource()
        defer { source.remove() }
        let destination = scratch.appendingPathComponent("bare.git")

        try realOperation(source: source.url.path, destination: destination, bare: true).run(progress: { _ in })

        XCTAssertEqual(try git(["rev-parse", "--is-bare-repository"], in: destination), "true")
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.appendingPathComponent("tracked.txt").path))
    }

    func testANonEmptyDestinationFailsWithGitsExplanationAndIsLeftAlone() throws {
        let source = try makeSource()
        defer { source.remove() }
        let destination = scratch.appendingPathComponent("occupied")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        try "keep\n".write(to: destination.appendingPathComponent("keep.txt"), atomically: true, encoding: .utf8)

        XCTAssertThrowsError(try realOperation(source: source.url.path, destination: destination, bare: false).run(progress: { _ in })) { error in
            XCTAssertTrue(
                (error as NSError).localizedRecoverySuggestion?.contains("already exists and is not an empty directory") == true,
                "\(error)"
            )
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: destination.path), ["keep.txt"])
    }

    func testASourcePathWithSpacesClones() throws {
        let source = try makeSource()
        defer { source.remove() }
        let spaced = scratch.appendingPathComponent("source repo")
        try FileManager.default.copyItem(at: source.url, to: spaced)
        let destination = scratch.appendingPathComponent("clone of spaced")

        try realOperation(source: spaced.path, destination: destination, bare: false).run(progress: { _ in })

        XCTAssertEqual(try git(["rev-parse", "HEAD"], in: destination), try source.git(["rev-parse", "HEAD"]))
    }

    // MARK: - Helpers

    private final class Collected: Sendable {
        private let storage = Mutex<[GitCloneProgress]>([])

        var items: [GitCloneProgress] {
            storage.withLock { $0 }
        }

        func append(_ progress: GitCloneProgress) {
            storage.withLock { $0.append(progress) }
        }
    }

    private func makeSource() throws -> ReflogGitFixture {
        let source = try ReflogGitFixture()
        for index in 1 ... 3 {
            try source.write("file-\(index).txt", String(repeating: "line \(index)\n", count: 200))
            try source.git(["add", "."])
            try source.git(["commit", "--quiet", "-m", "commit \(index)"])
        }
        return source
    }

    private func realOperation(
        source: String,
        destination: URL,
        bare: Bool,
        queue: DispatchQueue = DispatchQueue(label: "clone-progress-test")
    ) -> RepositoryCloneOperation {
        // The same Git the fixtures use.
        RepositoryCloneOperation(
            request: RepositoryCloneRequest(source: source, destinationPath: destination.path, bare: bare),
            gitPath: { "/usr/bin/git" },
            deliveryQueue: queue
        )
    }

    /// Sets process environment variables around `body`, restoring them after.
    private func withEnvironment(_ values: [String: String], _ body: () throws -> Void) throws {
        let saved = values.keys.map { ($0, getenv($0).map { String(cString: $0) }) }
        defer {
            for (name, value) in saved {
                if let value {
                    setenv(name, value, 1)
                } else {
                    unsetenv(name)
                }
            }
        }
        for (name, value) in values {
            setenv(name, value, 1)
        }
        try body()
    }

    private func fakeGit(_ body: String) throws -> URL {
        let url = scratch.appendingPathComponent("fake-git-\(UUID().uuidString)")
        try ("#!/bin/sh\n" + body + "\n").write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }

    private func git(_ arguments: [String], in directory: URL) throws -> String {
        try GitXTestGitFixture.run(arguments, in: directory).standardOutput.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
