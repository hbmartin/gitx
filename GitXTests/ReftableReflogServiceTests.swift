@testable import GitX
import GitXCore
import XCTest

/// Reftable repositories keep reflogs and root refs such as ORIG_HEAD,
/// CHERRY_PICK_HEAD and REVERT_HEAD in their table stacks, not in `logs/`
/// or loose files. Each test mirrors a files-backend case in ReflogServiceTests.
final class ReftableReflogServiceTests: XCTestCase {
    private func makeFixture(logsReferenceUpdates: Bool = true) throws -> ReflogGitFixture {
        try GitXTestGitCapabilities.requireReftable()
        return try ReflogGitFixture(refFormat: "reftable", logsReferenceUpdates: logsReferenceUpdates)
    }

    func testFixtureKeepsNoReflogOrRootRefFiles() throws {
        let fixture = try makeFixture()
        defer { fixture.remove() }
        try fixture.git(["commit", "--allow-empty", "-m", "second"])
        try fixture.git(["reset", "--soft", "HEAD~1"])
        XCTAssertEqual(try fixture.git(["rev-parse", "--show-ref-format"]), "reftable")
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.url.appendingPathComponent(".git/logs/HEAD").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.url.appendingPathComponent(".git/ORIG_HEAD").path))
        XCTAssertFalse(try fixture.git(["rev-parse", "--verify", "ORIG_HEAD"]).isEmpty)
    }

    func testHeadAndBranchPagesMatchGit() throws {
        let fixture = try makeFixture()
        defer { fixture.remove() }
        let original = try fixture.git(["rev-parse", "HEAD"])
        try fixture.write("tracked.txt", "new\n")
        try fixture.git(["commit", "--amend", "-am", "replacement"])
        try fixture.git(["branch", "topic"])
        let repository = try GitXTestGitRepository(url: fixture.url)
        let service = try RepositoryReflogService(repository: repository)

        let page = try service.page()
        XCTAssertEqual(page.entries.map(\.objectID), try fixture.git(["reflog", "show", "--format=%H", "HEAD"]).split(separator: "\n").map(String.init))
        XCTAssertEqual(page.entries.first?.subject, "replacement")
        XCTAssertTrue(page.entries.contains { $0.objectID == original })
        XCTAssertNotNil(page.fingerprint)
        XCTAssertFalse(page.hasMore)
        XCTAssertEqual(try service.page(reference: "refs/heads/topic").entries.map(\.objectID), try [fixture.git(["rev-parse", "topic"])])
        XCTAssertEqual(try service.branches(), ["refs/heads/main", "refs/heads/topic"])
    }

    func testReferenceWithoutAReflogHasAnEmptyPage() throws {
        let fixture = try makeFixture()
        defer { fixture.remove() }
        try fixture.git(["-c", "core.logAllRefUpdates=false", "branch", "unlogged"])
        XCTAssertThrowsError(try fixture.git(["reflog", "exists", "refs/heads/unlogged"]))
        let service = try RepositoryReflogService(repository: GitXTestGitRepository(url: fixture.url))

        let page = try service.page(reference: "refs/heads/unlogged")

        XCTAssertEqual(page.entries, [])
        XCTAssertNil(page.fingerprint)
        XCTAssertFalse(page.hasMore)
    }

    func testPaginationRejectsChangedEvidenceAndExpiredReflogIsEmpty() throws {
        let fixture = try makeFixture()
        defer { fixture.remove() }
        let repository = try GitXTestGitRepository(url: fixture.url)
        let service = try RepositoryReflogService(repository: repository)
        let first = try service.page()
        XCTAssertEqual(try service.page(offset: first.entries.count, expectedFingerprint: first.fingerprint).entries, [])
        try fixture.git(["commit", "--allow-empty", "-m", "new event"])
        XCTAssertThrowsError(try service.page(offset: first.entries.count, expectedFingerprint: first.fingerprint)) { error in
            guard case RepositoryReflogError.changed = error else { return XCTFail("Expected a changed-evidence refusal, got \(error)") }
        }
        try fixture.git(["reflog", "expire", "--expire=all", "--all"])
        XCTAssertEqual(try service.page().entries, [])
    }

    func testLinkedWorktreeHeadIsolation() throws {
        let fixture = try makeFixture()
        defer { fixture.remove() }
        let linkedURL = fixture.url.appendingPathComponent("linked")
        try fixture.git(["worktree", "add", "-b", "linked-topic", linkedURL.path])
        try fixture.git(["-C", linkedURL.path, "commit", "--allow-empty", "-m", "linked-only"])
        let linkedHead = try fixture.git(["-C", linkedURL.path, "rev-parse", "HEAD"])
        let service = try RepositoryReflogService(repository: GitXTestGitRepository(url: fixture.url))
        let linked = try RepositoryReflogService(repository: GitXTestGitRepository(url: linkedURL))

        XCTAssertFalse(try service.page().entries.contains { $0.objectID == linkedHead })
        XCTAssertEqual(try linked.page().entries.first?.objectID, linkedHead)
        XCTAssertEqual(try service.page(reference: "refs/heads/linked-topic").entries.first?.objectID, linkedHead)
        XCTAssertEqual(try linked.page(reference: "refs/heads/linked-topic").entries.first?.objectID, linkedHead)
    }

    func testEveryResetModeVerifiesItsOutcomeAndBacksUpPreviousHead() throws {
        for mode in ReflogResetMode.allCases {
            let fixture = try makeFixture()
            defer { fixture.remove() }
            let target = try fixture.git(["rev-parse", "HEAD"])
            try fixture.write("tracked.txt", "second\n")
            try fixture.git(["commit", "-am", "second"])
            let previous = try fixture.git(["rev-parse", "HEAD"])
            let service = try RepositoryReflogService(repository: GitXTestGitRepository(url: fixture.url))

            let backup = try service.reset(confirmed: service.preview(target: target, mode: mode), discardConfirmed: true)

            XCTAssertEqual(try fixture.git(["rev-parse", "HEAD"]), target, "\(mode)")
            XCTAssertEqual(try fixture.git(["rev-parse", "ORIG_HEAD"]), previous, "\(mode)")
            XCTAssertEqual(try fixture.git(["rev-parse", backup]), previous, "\(mode)")
        }
    }

    func testResetWithoutReflogsUsesTheActualOrigHeadEvidence() throws {
        let fixture = try makeFixture()
        defer { fixture.remove() }
        let target = try fixture.git(["rev-parse", "HEAD"])
        try fixture.git(["commit", "--allow-empty", "-m", "second"])
        let previous = try fixture.git(["rev-parse", "HEAD"])
        try fixture.git(["config", "core.logAllRefUpdates", "false"])
        try fixture.git(["reflog", "expire", "--expire=all", "--all"])
        let service = try RepositoryReflogService(repository: GitXTestGitRepository(url: fixture.url))
        XCTAssertEqual(try service.page().entries, [])

        let backup = try service.reset(confirmed: service.preview(target: target, mode: .soft), discardConfirmed: false)

        XCTAssertEqual(try fixture.git(["rev-parse", "HEAD"]), target)
        XCTAssertEqual(try fixture.git(["rev-parse", backup]), previous)
    }

    func testBranchesAndTagsNamedLikeOperationMarkersDoNotBlockThePreview() throws {
        let fixture = try makeFixture()
        defer { fixture.remove() }
        let target = try fixture.git(["rev-parse", "HEAD"])
        try fixture.git(["commit", "--allow-empty", "-m", "second"])
        try fixture.git(["branch", "CHERRY_PICK_HEAD", target])
        try fixture.git(["tag", "REVERT_HEAD", target])
        // rev-parse would resolve these ordinary refs by the marker names.
        XCTAssertEqual(try fixture.git(["rev-parse", "--verify", "CHERRY_PICK_HEAD"]), target)
        XCTAssertEqual(try fixture.git(["rev-parse", "--verify", "REVERT_HEAD"]), target)
        let service = try RepositoryReflogService(repository: GitXTestGitRepository(url: fixture.url))

        XCTAssertEqual(try service.preview(target: target, mode: .soft).target, target)
    }

    func testATagNamedOrigHeadIsNotResetEvidence() throws {
        // Without a HEAD reflog, and with reflogs off so that the reset
        // writes none, ORIG_HEAD is the only evidence left. (`reflog expire`
        // would keep an empty reflog, which the reset would then append to.)
        let fixture = try makeFixture(logsReferenceUpdates: false)
        defer { fixture.remove() }
        let target = try fixture.git(["rev-parse", "HEAD"])
        try fixture.git(["commit", "--allow-empty", "-m", "second"])
        let previous = try fixture.git(["rev-parse", "HEAD"])
        XCTAssertThrowsError(try fixture.git(["reflog", "exists", "HEAD"]))
        // The impersonator names the very commit a real ORIG_HEAD would.
        try fixture.git(["tag", "ORIG_HEAD", previous])
        let repository = try GitXTestGitRepository(url: fixture.url)
        let service = try RepositoryReflogService(repository: repository, context: origHeadDroppingContext(repository: repository, fixture: fixture))

        XCTAssertThrowsError(try service.reset(confirmed: service.preview(target: target, mode: .soft), discardConfirmed: false)) { error in
            guard case let RepositoryReflogError.resetFailed(_, reason) = error else {
                return XCTFail("Expected an unverified reset, got \(error)")
            }
            XCTAssertTrue(reason.contains("neither ORIG_HEAD nor the HEAD reflog provides a valid predecessor"), reason)
        }
        XCTAssertEqual(try fixture.git(["rev-parse", "HEAD"]), target)
        XCTAssertEqual(try fixture.git(["rev-parse", "refs/tags/ORIG_HEAD"]), previous)
    }

    func testUnreadableLinkedWorktreeReflogIsAnErrorNotAnEmptyPage() throws {
        let fixture = try makeFixture()
        defer { fixture.remove() }
        let linkedURL = fixture.url.appendingPathComponent("linked")
        try fixture.git(["worktree", "add", "-b", "linked-topic", linkedURL.path])
        try fixture.git(["-C", linkedURL.path, "commit", "--allow-empty", "-m", "linked-only"])
        let linked = try RepositoryReflogService(repository: GitXTestGitRepository(url: linkedURL))
        XCTAssertFalse(try linked.page().entries.isEmpty)
        let stack = fixture.url.appendingPathComponent(".git/worktrees/linked/reftable")
        let tables = try FileManager.default.contentsOfDirectory(atPath: stack.path).filter { $0.hasSuffix(".ref") }
        XCTAssertFalse(tables.isEmpty)
        for table in tables {
            try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: stack.appendingPathComponent(table).path)
        }
        defer {
            for table in tables {
                try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: stack.appendingPathComponent(table).path)
            }
        }

        XCTAssertThrowsError(try linked.page()) { error in
            guard case let RepositoryReflogError.unavailable(reason) = error else {
                return XCTFail("Expected an unreadable reflog, got \(error)")
            }
            XCTAssertTrue(reason.contains("could not read the reflog"), reason)
        }
    }

    /// An unborn HEAD fails `reflog show` just as an unreadable table does,
    /// but has nothing to read: its page is empty, not an error.
    func testUnbornHeadHasAnEmptyPage() throws {
        try GitXTestGitCapabilities.requireReftable()
        let directory = GitXTestGitEnvironment.temporaryDirectory.appendingPathComponent("GitXUnbornReftable-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try GitXTestGitFixture.run(["init", "--quiet", "--initial-branch=main", "--ref-format=reftable"], in: directory)
        let service = try RepositoryReflogService(repository: GitXTestGitRepository(url: directory))

        let page = try service.page()

        XCTAssertEqual(page.entries, [])
        XCTAssertNil(page.fingerprint)
        XCTAssertFalse(page.hasMore)
    }

    /// With no reflog of its own, `reflog show HEAD` lists the reflog of the
    /// branch HEAD names. That is not a write between the existence check and
    /// the read: HEAD keeps no reflog, so its page is empty.
    func testHeadWithoutItsOwnReflogIsEmptyWhileItsBranchKeepsOne() throws {
        let fixture = try makeFixture(logsReferenceUpdates: false)
        defer { fixture.remove() }
        // Only the branch gets a reflog: HEAD names another branch while it
        // is written, and pointing HEAD at it writes none with reflogs off.
        try fixture.git(["update-ref", "--create-reflog", "-m", "create", "refs/heads/logged", "HEAD"])
        try fixture.git(["symbolic-ref", "HEAD", "refs/heads/logged"])
        XCTAssertThrowsError(try fixture.git(["reflog", "exists", "HEAD"]))
        XCTAssertNoThrow(try fixture.git(["reflog", "exists", "refs/heads/logged"]))
        XCTAssertFalse(try fixture.git(["reflog", "show", "--max-count=1", "--format=%H", "HEAD", "--"]).isEmpty)
        let service = try RepositoryReflogService(repository: GitXTestGitRepository(url: fixture.url))

        let page = try service.page()

        XCTAssertEqual(page.entries, [])
        XCTAssertNil(page.fingerprint)
        XCTAssertFalse(page.hasMore)
        XCTAssertFalse(try service.page(reference: "refs/heads/logged").entries.isEmpty)
    }

    /// `reflog exists` said no, then the read found entries and the reflog
    /// exists: it was written between the queries, so the page is refused
    /// rather than reported as empty.
    func testAReflogWrittenBetweenTheExistenceCheckAndTheReadIsAChange() throws {
        let fixture = try makeFixture()
        defer { fixture.remove() }
        let repository = try GitXTestGitRepository(url: fixture.url)
        let service = try RepositoryReflogService(repository: repository, context: firstExistenceCheckMissesContext(repository: repository, fixture: fixture))

        XCTAssertThrowsError(try service.page()) { error in
            guard case RepositoryReflogError.changed = error else { return XCTFail("Expected a changed-evidence refusal, got \(error)") }
        }
    }

    /// A damaged log block reads as no reflog to both `reflog exists` and
    /// `reflog show`, which prints nothing and succeeds. The page must report
    /// it unreadable, not show an empty history.
    func testDamagedLogBlockIsAnErrorNotAnEmptyPage() throws {
        let fixture = try makeFixture()
        defer { fixture.remove() }
        try fixture.git(["commit", "--allow-empty", "-m", "second"])
        try damageFirstLogBlock(of: fixture)
        XCTAssertFalse(try fixture.git(["rev-parse", "HEAD"]).isEmpty, "References still read")
        XCTAssertThrowsError(try fixture.git(["reflog", "exists", "HEAD"]))
        XCTAssertEqual(try fixture.git(["reflog", "show", "--format=%H", "HEAD", "--"]), "")
        let service = try RepositoryReflogService(repository: GitXTestGitRepository(url: fixture.url))

        XCTAssertThrowsError(try service.page()) { error in
            guard case let RepositoryReflogError.unavailable(reason) = error else {
                return XCTFail("Expected an unreadable reflog, got \(error)")
            }
            XCTAssertTrue(reason.contains("could not read the reflog"), reason)
        }
    }

    /// Git lists no reflogs while any log in the stack is unreadable, so it
    /// cannot tell a reference without a reflog from one whose own log is
    /// damaged. A reset in a linked checkout that keeps no HEAD reflog is
    /// still verified by ORIG_HEAD when another reference's log is damaged.
    /// Its HEAD page stays unavailable, since Git cannot say which it is.
    func testAResetIsVerifiedByOrigHeadWhenAnotherReflogIsDamaged() throws {
        let fixture = try makeFixture()
        defer { fixture.remove() }
        try fixture.git(["commit", "--allow-empty", "-m", "second"])
        try fixture.git(["config", "core.logAllRefUpdates", "false"])
        let linkedURL = fixture.url.appendingPathComponent("linked")
        try fixture.git(["worktree", "add", "--detach", linkedURL.path])
        let target = try fixture.git(["-C", linkedURL.path, "rev-parse", "HEAD"])
        try fixture.git(["-C", linkedURL.path, "commit", "--allow-empty", "-m", "linked-only"])
        let previous = try fixture.git(["-C", linkedURL.path, "rev-parse", "HEAD"])
        try damageFirstLogBlock(of: fixture)
        XCTAssertThrowsError(try fixture.git(["-C", linkedURL.path, "reflog", "exists", "HEAD"]))
        XCTAssertThrowsError(try fixture.git(["-C", linkedURL.path, "reflog", "list"]), "The damaged log hides every reflog")
        let linked = try RepositoryReflogService(repository: GitXTestGitRepository(url: linkedURL))

        let backup = try linked.reset(confirmed: linked.preview(target: target, mode: .soft), discardConfirmed: false)

        XCTAssertEqual(try fixture.git(["-C", linkedURL.path, "rev-parse", "HEAD"]), target)
        XCTAssertEqual(try fixture.git(["rev-parse", backup]), previous)
        XCTAssertThrowsError(try linked.page()) { error in
            guard case let RepositoryReflogError.unavailable(reason) = error else {
                return XCTFail("Expected an unreadable reflog, got \(error)")
            }
            XCTAssertTrue(reason.contains("could not read the reflog"), reason)
        }
    }

    /// With every reflog unreadable, an ORIG_HEAD that already named the
    /// previewed commit cannot show that this reset replaced it, so the reset
    /// is reported unverified, with the backup kept.
    func testAStaleOrigHeadDoesNotVerifyAResetWhileReflogsAreUnreadable() throws {
        let fixture = try makeFixture()
        defer { fixture.remove() }
        try fixture.git(["commit", "--allow-empty", "-m", "second"])
        try fixture.git(["config", "core.logAllRefUpdates", "false"])
        let linkedURL = fixture.url.appendingPathComponent("linked")
        try fixture.git(["worktree", "add", "--detach", linkedURL.path])
        let target = try fixture.git(["-C", linkedURL.path, "rev-parse", "HEAD"])
        try fixture.git(["-C", linkedURL.path, "commit", "--allow-empty", "-m", "linked-only"])
        let previous = try fixture.git(["-C", linkedURL.path, "rev-parse", "HEAD"])
        try fixture.git(["-C", linkedURL.path, "update-ref", "ORIG_HEAD", previous])
        try damageFirstLogBlock(of: fixture)
        XCTAssertThrowsError(try fixture.git(["-C", linkedURL.path, "reflog", "list"]), "The damaged log hides every reflog")
        let linked = try RepositoryReflogService(repository: GitXTestGitRepository(url: linkedURL))

        XCTAssertThrowsError(try linked.reset(confirmed: linked.preview(target: target, mode: .soft), discardConfirmed: false)) { error in
            guard case let RepositoryReflogError.resetFailed(backup, reason) = error else {
                return XCTFail("Expected an unverified reset, got \(error)")
            }
            XCTAssertTrue(reason.contains("already named \(previous) before the reset"), reason)
            XCTAssertEqual(try? fixture.git(["rev-parse", backup]), previous)
        }
        XCTAssertEqual(try fixture.git(["-C", linkedURL.path, "rev-parse", "HEAD"]), target)
    }

    /// Git can fail to read ORIG_HEAD before the reset. That says nothing
    /// about what it held, so with the reflogs unreadable too an ORIG_HEAD
    /// naming the previewed commit afterwards cannot verify the reset: it
    /// may have held that commit all along. The reset is reported
    /// unverified, with the backup kept.
    func testAnOrigHeadUnreadableBeforeTheResetDoesNotVerifyItWhileReflogsAreUnreadable() throws {
        let fixture = try makeFixture()
        defer { fixture.remove() }
        try fixture.git(["commit", "--allow-empty", "-m", "second"])
        try fixture.git(["config", "core.logAllRefUpdates", "false"])
        let linkedURL = fixture.url.appendingPathComponent("linked")
        try fixture.git(["worktree", "add", "--detach", linkedURL.path])
        let target = try fixture.git(["-C", linkedURL.path, "rev-parse", "HEAD"])
        try fixture.git(["-C", linkedURL.path, "commit", "--allow-empty", "-m", "linked-only"])
        let previous = try fixture.git(["-C", linkedURL.path, "rev-parse", "HEAD"])
        try fixture.git(["-C", linkedURL.path, "update-ref", "ORIG_HEAD", previous])
        try damageFirstLogBlock(of: fixture)
        let repository = try GitXTestGitRepository(url: linkedURL)
        let linked = try RepositoryReflogService(repository: repository,
                                                 context: firstOrigHeadReadFailsContext(repository: repository, fixture: fixture))

        XCTAssertThrowsError(try linked.reset(confirmed: linked.preview(target: target, mode: .soft), discardConfirmed: false)) { error in
            guard case let RepositoryReflogError.resetFailed(backup, reason) = error else {
                return XCTFail("Expected an unverified reset, got \(error)")
            }
            XCTAssertTrue(reason.contains("could not read ORIG_HEAD before the reset"), reason)
            XCTAssertEqual(try? fixture.git(["rev-parse", backup]), previous)
        }
        XCTAssertEqual(try fixture.git(["-C", linkedURL.path, "rev-parse", "HEAD"]), target)
    }

    /// Runs the real Git, except that the first `show-ref --verify ORIG_HEAD`
    /// fails, as when Git cannot read it before a reset.
    private func firstOrigHeadReadFailsContext(repository: PBGitRepository, fixture: ReflogGitFixture) throws -> GitX.PBTaskExecutionContext {
        let original = try repository.task(withArguments: []).executionContext()
        let wrapper = fixture.url.appendingPathComponent(".git/gitx-first-orig-head-read-fails")
        let script = """
        #!/bin/sh
        case " $* " in
            *" show-ref --verify ORIG_HEAD "*)
                if [ ! -e "$0.failed" ]; then
                    : > "$0.failed"
                    echo "fatal: cannot read ORIG_HEAD" >&2
                    exit 128
                fi
                ;;
        esac
        exec "$GITX_REAL_GIT" "$@"
        """
        try Data(script.utf8).write(to: wrapper)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: wrapper.path)
        var environment = original.environment
        environment["GITX_REAL_GIT"] = original.launchPath
        return GitX.PBTaskExecutionContext(launchPath: wrapper.path, arguments: original.arguments,
                                           environment: environment, workingDirectory: original.workingDirectory)
    }

    /// Packs the common stack into one table and damages its first log block.
    private func damageFirstLogBlock(of fixture: ReflogGitFixture) throws {
        try fixture.git(["pack-refs", "--all"])
        let stack = fixture.url.appendingPathComponent(".git/reftable")
        let tables = try String(contentsOf: stack.appendingPathComponent("tables.list"), encoding: .utf8).split(separator: "\n")
        XCTAssertEqual(tables.count, 1, "pack-refs leaves one table")
        let table = try stack.appendingPathComponent(String(XCTUnwrap(tables.first)))
        var bytes = try Data(contentsOf: table)
        let offset = Self.logBlockOffset(bytes)
        XCTAssertEqual(bytes[offset], UInt8(ascii: "g"), "The log section starts with a log block")
        // Past the 4-byte block header and the 2-byte zlib header.
        for index in (offset + 6) ..< (offset + 14) {
            bytes[index] ^= 0xFF
        }
        try bytes.write(to: table)
    }

    /// A table's footer repeats its header (24 bytes in version 1, 28 in
    /// version 2), then holds five big-endian offsets; the fourth is the
    /// first log block's.
    private static func logBlockOffset(_ table: Data) -> Int {
        let headerLength = table[table.startIndex + 4] == 1 ? 24 : 28
        let footer = table.suffix(headerLength + 44)
        let start = footer.startIndex + headerLength + 24
        return Int(footer[start ..< start + 8].reduce(UInt64(0)) { $0 << 8 | UInt64($1) })
    }

    /// Cancel can land while the service checks that a reflog `reflog exists`
    /// denies is truly absent. The read then reports cancellation, not the
    /// failure of a command that cancellation cut short.
    @MainActor
    func testCancellingWhileAbsenceIsConfirmedReportsCancellation() async throws {
        let fixture = try makeFixture()
        defer { fixture.remove() }
        let repository = try GitXTestGitRepository(url: fixture.url)
        let (context, wrapper) = try absenceCheckPausingContext(repository: repository, fixture: fixture)
        let service = try RepositoryReflogService(repository: repository, context: context)
        let read = Task.detached { try service.page() }
        let started = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            FileManager.default.fileExists(atPath: wrapper.path + ".started")
        }, object: nil)
        await fulfillment(of: [started], timeout: 10)

        service.cancel()
        FileManager.default.createFile(atPath: wrapper.path + ".release", contents: nil)

        do {
            let page = try await read.value
            XCTFail("Expected cancellation, got a page of \(page.entries.count) entries")
        } catch {
            XCTAssertTrue(error is CancellationError, "Expected cancellation, got \(error)")
        }
    }

    /// Runs the real Git, except that HEAD's reflog reads as absent and
    /// unreadable, and that whatever the service then runs to confirm the
    /// absence (`reflog list`, or the `symbolic-ref` an unborn-HEAD check
    /// starts with) waits, ignoring termination, until the test releases it.
    private func absenceCheckPausingContext(repository: PBGitRepository, fixture: ReflogGitFixture) throws -> (GitX.PBTaskExecutionContext, URL) {
        let original = try repository.task(withArguments: []).executionContext()
        let wrapper = fixture.url.appendingPathComponent(".git/gitx-pause-absence-check")
        let script = """
        #!/bin/sh
        case " $* " in
            *" reflog exists "*) exit 1 ;;
            *" reflog show "*) echo "fatal: unreadable reflog" >&2; exit 128 ;;
            *" reflog list "*|*" symbolic-ref "*)
                trap '' TERM
                : > "$0.started"
                while [ ! -e "$0.release" ]; do sleep 0.05; done
                case " $* " in *" reflog list "*) echo "fatal: unreadable reflog" >&2; exit 128 ;; esac
                ;;
        esac
        exec "$GITX_REAL_GIT" "$@"
        """
        try Data(script.utf8).write(to: wrapper)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: wrapper.path)
        var environment = original.environment
        environment["GITX_REAL_GIT"] = original.launchPath
        return (GitX.PBTaskExecutionContext(launchPath: wrapper.path, arguments: original.arguments,
                                            environment: environment, workingDirectory: original.workingDirectory), wrapper)
    }

    /// Runs the real Git, except that the first `reflog exists` answers no,
    /// as when the reflog is written just after Git checked for it.
    private func firstExistenceCheckMissesContext(repository: PBGitRepository, fixture: ReflogGitFixture) throws -> GitX.PBTaskExecutionContext {
        let original = try repository.task(withArguments: []).executionContext()
        let wrapper = fixture.url.appendingPathComponent(".git/gitx-first-exists-misses")
        let script = """
        #!/bin/sh
        for argument in "$@"; do
            if [ "$argument" = "exists" ] && [ ! -e "$0.answered" ]; then
                : > "$0.answered"
                exit 1
            fi
        done
        exec "$GITX_REAL_GIT" "$@"
        """
        try Data(script.utf8).write(to: wrapper)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: wrapper.path)
        var environment = original.environment
        environment["GITX_REAL_GIT"] = original.launchPath
        return GitX.PBTaskExecutionContext(launchPath: wrapper.path, arguments: original.arguments,
                                           environment: environment, workingDirectory: original.workingDirectory)
    }

    /// Runs the real Git, except that a `reset` loses the ORIG_HEAD it wrote,
    /// as when Git moves HEAD but fails to record ORIG_HEAD. (Git 2.54 fails
    /// to write it anyway while a tag of that name exists.)
    private func origHeadDroppingContext(repository: PBGitRepository, fixture: ReflogGitFixture) throws -> GitX.PBTaskExecutionContext {
        let original = try repository.task(withArguments: []).executionContext()
        let wrapper = fixture.url.appendingPathComponent(".git/gitx-drop-orig-head")
        let script = """
        #!/bin/sh
        for argument in "$@"; do
            if [ "$argument" = "reset" ]; then
                "$GITX_REAL_GIT" "$@" || exit $?
                "$GITX_REAL_GIT" update-ref -d ORIG_HEAD 2>/dev/null
                exit 0
            fi
        done
        exec "$GITX_REAL_GIT" "$@"
        """
        try Data(script.utf8).write(to: wrapper)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: wrapper.path)
        var environment = original.environment
        environment["GITX_REAL_GIT"] = original.launchPath
        return GitX.PBTaskExecutionContext(launchPath: wrapper.path, arguments: original.arguments,
                                           environment: environment, workingDirectory: original.workingDirectory)
    }

    func testResolvedCherryPickAndRevertStillBlockThePreview() throws {
        for operation in ["cherry-pick", "revert"] {
            let fixture = try makeFixture()
            defer { fixture.remove() }
            let base = try fixture.git(["rev-parse", "HEAD"])
            try fixture.git(["switch", "--quiet", "-c", "side"])
            try fixture.write("tracked.txt", "side\n")
            try fixture.git(["commit", "--quiet", "-am", "side"])
            let side = try fixture.git(["rev-parse", "HEAD"])
            try fixture.git(["switch", "--quiet", "main"])
            if operation == "revert" {
                try fixture.git(["merge", "--quiet", "--ff-only", "side"])
            }
            try fixture.write("tracked.txt", "main\n")
            try fixture.git(["commit", "--quiet", "-am", "main"])
            // Conflict, then resolve: the marker ref outlives the unmerged index.
            XCTAssertThrowsError(try fixture.git([operation, side]))
            try fixture.write("tracked.txt", "resolved\n")
            try fixture.git(["add", "tracked.txt"])
            let marker = operation == "revert" ? "REVERT_HEAD" : "CHERRY_PICK_HEAD"
            XCTAssertEqual(try fixture.git(["ls-files", "--unmerged"]), "")
            XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.url.appendingPathComponent(".git/" + marker).path))
            XCTAssertEqual(try fixture.git(["rev-parse", "--verify", marker]), side)
            let service = try RepositoryReflogService(repository: GitXTestGitRepository(url: fixture.url))

            XCTAssertThrowsError(try service.preview(target: base, mode: .soft), operation) { error in
                XCTAssertEqual(error.localizedDescription, "Finish or abort the current Git operation before resetting.", operation)
            }
        }
    }
}
