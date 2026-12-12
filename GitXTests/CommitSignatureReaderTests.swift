@testable import GitX
import XCTest

@MainActor
final class CommitSignatureReaderTests: XCTestCase {
    func testStructuredStatusesAndTrustAreIndependentOfLocalizedGitOutput() throws {
        let id = String(repeating: "b", count: 40)
        let config = try XCTUnwrap(CommitSignatureConfiguration(gitOutput: Data(
            "global\0gpg.mintrustlevel\nfully\0local\0gpg.mintrustlevel\nundefined\0".utf8
        )))
        func parse(_ code: String, trust: String = "fully", sha: String? = nil) -> CommitSignatureResult? {
            let record = [sha ?? id, code, "Key\nOwner", "SHA256:fingerprint", "key-id", trust, ""].joined(separator: "\0")
            return CommitSignatureReader.parseVerification(Data(record.utf8), id: id, configuration: config)
        }
        for (raw, status): (String, CommitSignatureStatus) in [
            ("G", .verified), ("U", .untrusted), ("B", .invalid), ("X", .expired),
            ("Y", .expiredKey), ("R", .revokedKey), ("E", .unavailable), ("N", .unavailable),
        ] {
            XCTAssertEqual(parse(raw)?.status, status)
        }
        XCTAssertEqual(parse("G", trust: "marginal")?.status, .untrusted)
        XCTAssertEqual(parse("G")?.signer, "Key Owner")
        XCTAssertEqual(parse("G")?.key, "SHA256:fingerprint")
        XCTAssertNil(parse("G", sha: String(repeating: "a", count: 40)))
        XCTAssertNil(parse("?"))
        XCTAssertNil(CommitSignatureReader.parseVerification(Data("truncated".utf8), id: id, configuration: config))
        XCTAssertNil(CommitSignatureConfiguration(gitOutput: Data("global\0broken\0".utf8)))
        XCTAssertFalse(CommitSignatureReader.isObjectID(String(repeating: "０", count: 40)))
        XCTAssertTrue(CommitSignatureReader.isObjectID(String(repeating: "0", count: 64)))
    }

    func testHidingColumnAndReplacingSelectionDiscardsLateResult() {
        let visibleID = String(repeating: "a", count: 40)
        let selectedID = String(repeating: "b", count: 40)
        let started = expectation(description: "The visible commit read started")
        let completed = expectation(description: "The selected commit result arrived")
        let releaseVisibleRead = DispatchSemaphore(value: 0)
        let context = PBTaskExecutionContext(launchPath: "/usr/bin/true", arguments: [], environment: [:], workingDirectory: nil)
        let session = HistoryCommitSignatures(context: { context }, read: { _, ids, _ in
            if ids == [visibleID] {
                started.fulfill()
                _ = releaseVisibleRead.wait(timeout: .now() + 10)
                return [visibleID: CommitSignatureResult(status: .verified)]
            }
            return [selectedID: CommitSignatureResult(status: .unsigned)]
        })
        session.detailsChanged = { [weak session] in
            if session?.result(for: selectedID)?.status == .unsigned {
                completed.fulfill()
            }
        }

        session.setVisible([visibleID])
        wait(for: [started], timeout: 5)
        session.setVisible([])
        session.select(selectedID)
        releaseVisibleRead.signal()
        wait(for: [completed], timeout: 5)
        XCTAssertNil(session.result(for: visibleID))
        XCTAssertEqual(session.result(for: selectedID)?.status, .unsigned)

        session.detailsChanged = nil
        session.refresh()
        XCTAssertNil(session.result(for: selectedID))
        session.close()
        XCTAssertNil(session.result(for: selectedID))
    }

    func testSSHUsesOnlyUserTrustAndRejectsTamperedCommit() throws {
        let directory = GitXTestGitEnvironment.temporaryDirectory.appendingPathComponent("Signatures-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let environment = GitXTestGitEnvironment.isolated()
        @discardableResult
        func git(_ arguments: [String], input: Data? = nil) throws -> String {
            try GitXTestGitFixture.run(arguments, in: directory, inheritedEnvironment: environment, standardInput: input)
                .standardOutput.trimmingCharacters(in: .newlines)
        }

        try git(["init", "-q"])
        try git(["commit", "--allow-empty", "-qm", "Unsigned"])

        let unsigned = try git(["rev-parse", "HEAD"])
        let key = directory.appendingPathComponent("signing-key")
        let keygen = PBTask(launchPath: "/usr/bin/ssh-keygen", arguments: ["-q", "-t", "ed25519", "-N", "", "-f", key.path],
                            inDirectory: directory.path)
        try keygen.launch()
        try git(["-c", "gpg.format=ssh", "-c", "user.signingkey=\(key.path)", "commit", "-S", "--allow-empty", "-qm", "Signed"])
        let signed = try git(["rev-parse", "HEAD"])
        let original = try git(["cat-file", "commit", signed])
        let altered = original.replacingOccurrences(of: "\n\nSigned", with: "\n\nTampered") + "\n"
        XCTAssertNotEqual(original + "\n", altered)
        let tampered = try git(["hash-object", "-t", "commit", "-w", "--stdin"], input: Data(altered.utf8))

        let allowed = directory.appendingPathComponent("allowed")
        let systemConfig = directory.appendingPathComponent("global")
        let publicKey = try String(contentsOf: key.appendingPathExtension("pub"), encoding: .utf8)
        try "gitx-tests@example.invalid \(publicKey)".write(to: allowed, atomically: true, encoding: .utf8)
        try "[gpg \"ssh\"]\n    allowedSignersFile = \(allowed.path)\n".write(to: systemConfig, atomically: true, encoding: .utf8)
        try git(["config", "gpg.ssh.allowedSignersFile", allowed.path])
        try git(["config", "gpg.ssh.program", "/usr/bin/false"])

        func reader(global: String) -> CommitSignatureReader {
            var overridden = environment
            overridden["GIT_CONFIG_GLOBAL"] = global
            return CommitSignatureReader(context: PBTaskExecutionContext(
                launchPath: "/usr/bin/git", arguments: [], environment: overridden, workingDirectory: directory.path
            ))
        }
        let missing = String(repeating: "f", count: 40)
        let trusted = reader(global: systemConfig.path).read([unsigned, signed, tampered, missing], cancelled: { false })
        XCTAssertEqual(trusted[unsigned]?.status, .unsigned)
        XCTAssertEqual(trusted[signed]?.status, .verified)
        XCTAssertEqual(trusted[signed]?.signer, "gitx-tests@example.invalid")
        XCTAssertTrue(trusted[signed]?.key?.hasPrefix("SHA256:") == true)
        XCTAssertEqual(trusted[tampered]?.status, .invalid)
        XCTAssertEqual(trusted[missing]?.status, .unavailable)

        let repoOnly = reader(global: "/dev/null").read([signed], cancelled: { false })
        XCTAssertEqual(repoOnly[signed]?.status, .unavailable)
        XCTAssertEqual(repoOnly[signed]?.missingSSHTrust, true)

        try "".write(to: allowed, atomically: true, encoding: .utf8)
        let untrusted = reader(global: systemConfig.path).read([signed], cancelled: { false })
        XCTAssertEqual(untrusted[signed]?.status, .untrusted)
        XCTAssertTrue(reader(global: systemConfig.path).read([signed], cancelled: { true }).isEmpty)
    }
}
