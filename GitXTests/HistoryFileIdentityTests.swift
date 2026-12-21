import AppKit
import CryptoKit
@testable import GitX
import XCTest

/// One source of expected bytes for History, Flow, Quick Look and file promises.
/// Install through the index because a macOS checkout cannot hold both spellings of café.swift.
nonisolated enum FilePreparationFixture {
    struct Entry: Sendable {
        let path: String
        let text: String

        var rawPath: Data { Data(path.utf8) }
        var bytes: Data { Data(text.utf8) }
        var displayText: String { text.hasSuffix("\n") ? String(text.dropLast()) : text }
    }

    // "New" is also a directory and "swift" is a branch. Use the same
    // ambiguous path for all four versions so a wrong source cannot pass.
    static let prior = Entry(path: "New..swift", text: "let value = 1\n")
    static let range = Entry(path: prior.path, text: "let value = 2\n")
    static let staged = Entry(path: prior.path, text: "staged only\0\n")
    static let checkout = Entry(path: prior.path, text: "let value = 4\n")
    static let committed = [
        Entry(path: "\u{FEFF}Plain.swift", text: "// leading BOM\n"),
        Entry(path: "Plain.swift", text: "let plain = true\n"),
        Entry(path: "caf\u{E9}.swift", text: "// composed\n"),
        Entry(path: "cafe\u{301}.swift", text: "// decomposed\n"),
        Entry(path: "a[1].swift", text: "// literal\n"),
        Entry(path: "a1.swift", text: "// decoy\n"),
        Entry(path: "Empty.swift", text: ""),
        Entry(path: "Binary.swift", text: "a\0b\n"),
        Entry(path: "-Leading.swift", text: "// no final newline"),
        range,
    ]

    static func blob(_ contents: String, directory: URL) throws -> String {
        try GitXTestGitFixture.run(["hash-object", "-w", "--stdin"], in: directory, standardInput: Data(contents.utf8)).standardOutput.trimmingCharacters(in: .newlines)
    }

    static func put(_ entries: [(Data, String)], directory: URL) throws {
        var input = Data()
        for (path, oid) in entries {
            input.append(Data("100644 \(oid)\t".utf8)); input.append(path); input.append(0)
        }
        try GitXTestGitFixture.run(["update-index", "-z", "--index-info"], in: directory, standardInput: input)
    }

    static func stage(_ entries: [Entry], in directory: URL) throws {
        try put(entries.map { try ($0.rawPath, blob($0.text, directory: directory)) }, directory: directory)
    }

    static func install(in directory: URL, withCheckout: Bool = true) throws {
        try GitXTestGitFixture.run(["config", "core.precomposeUnicode", "true"], in: directory)
        try stage([Entry(path: "New/Inside.swift", text: "let folder = 1\n"), prior], in: directory)
        try GitXTestGitFixture.run(["commit", "-q", "-m", "base"], in: directory)
        try GitXTestGitFixture.run(["branch", "swift"], in: directory)
        try stage(committed, in: directory)
        try GitXTestGitFixture.run(["commit", "-q", "-m", "target"], in: directory)
        try stage([staged], in: directory)
        if withCheckout {
            try checkout.bytes.write(to: directory.appendingPathComponent(checkout.path))
        }
    }

    /// Writes the local object and returns the exact Git LFS pointer stored in Git.
    static func storeLFS(_ content: Data, in directory: URL) throws -> String {
        let oid = SHA256.hash(data: content).map { String(format: "%02x", $0) }.joined()
        let objects = directory.appendingPathComponent(".git/lfs/objects/\(oid.prefix(2))/\(oid.dropFirst(2).prefix(2))", isDirectory: true)
        try FileManager.default.createDirectory(at: objects, withIntermediateDirectories: true)
        try content.write(to: objects.appendingPathComponent(oid))
        return "version https://git-lfs.github.com/spec/v1\noid sha256:\(oid)\nsize \(content.count)\n"
    }

    static let missingPointer = "version https://git-lfs.github.com/spec/v1\noid sha256:28720365c5e7476a011e4f43ac003ee5f16247a263b9d623aa85ed311d73bf39\nsize 12400000\n"
}

@MainActor
final class HistoryFileIdentityTests: XCTestCase {
    private func makeRepository() throws -> URL {
        let directory = GitXTestGitEnvironment.temporaryDirectory.appendingPathComponent("GitXHistoryIdentity-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        try GitXTestGitFixture.run(["init", "-q", "-b", "main"], in: directory)
        return directory
    }

    private func fixture(_ body: (URL) throws -> Void) throws {
        let directory = try makeRepository()
        let previousOnly = PBApplicationSettings.changedFilesOnly
        let previousSort = PBApplicationSettings.changedFilesSort
        PBApplicationSettings.changedFilesOnly = true
        defer { PBApplicationSettings.changedFilesOnly = previousOnly; PBApplicationSettings.changedFilesSort = previousSort }
        try body(directory)
    }

    private func headCommit(in repository: PBGitRepository) throws -> PBGitCommit {
        let gitRepository = try XCTUnwrap(repository.gtRepo)
        let object = try XCTUnwrap(try gitRepository.lookUpObject(byRevParse: "HEAD") as? GTCommit)
        return PBGitCommit(repository: repository, andCommit: object)
    }

    private func committedTrees(_ repository: PBGitRepository) throws -> [PBGitTree] {
        let commit = try headCommit(in: repository)
        let previous = PBApplicationSettings.changedFilesOnly
        PBApplicationSettings.changedFilesOnly = true
        defer { PBApplicationSettings.changedFilesOnly = previous }
        let changed = PBHistoryTreePresentation(repository: repository).tree(for: commit)
        return try [changed, XCTUnwrap(commit.tree)]
    }

    private func committedLeaves(in root: PBGitTree) throws -> [(FilePreparationFixture.Entry, PBGitTree)] {
        let nodes = try XCTUnwrap(root.children as? [PBGitTree])
        return try FilePreparationFixture.committed.map { entry in
            let node = try XCTUnwrap(nodes.first { $0.fullPath.utf8.elementsEqual(entry.path.utf8) }, entry.path)
            return (entry, node)
        }
    }

    func testChangedFileDisplayAndPreparedBytesMatchCommittedFiles() throws {
        let directory = try makeRepository()
        try FilePreparationFixture.install(in: directory)
        let repository = try XCTUnwrap(GitXTestGitRepository(url: directory))
        defer { repository.revisionList?.cleanup() }
        for root in try committedTrees(repository) {
            defer { withExtendedLifetime(root) {} }
            for (entry, node) in try committedLeaves(in: root) {
                XCTAssertEqual(node.fileSize(), Int64(entry.bytes.count), entry.path)
                XCTAssertEqual(node.contents, entry.displayText, entry.path)
                let display = entry.bytes.contains(0) ? "\(entry.path) appears to be a binary file of \(entry.bytes.count) bytes" : entry.displayText
                XCTAssertEqual(node.textContents(), display, entry.path)
                let preview = try XCTUnwrap(PBHistoryFilePreview.url(for: node), entry.path)
                defer { try? FileManager.default.removeItem(at: preview.deletingLastPathComponent()) }
                XCTAssertEqual(try Data(contentsOf: preview), entry.bytes, entry.path)
            }
        }
    }

    private func assertPromise(_ node: PBGitTree, matches entry: FilePreparationFixture.Entry, in directory: URL) throws {
        let destination = directory.appendingPathComponent(UUID().uuidString)
        let descriptor = GitX.QuickLookExportDescriptor.make(tree: node)
        try GitX.QuickLookFilePromiseExporter().export(descriptor, to: destination)
        XCTAssertEqual(try Data(contentsOf: destination), entry.bytes, entry.path)
    }

    private func workingFixture(
        withCheckout: Bool, _ body: (URL, PBWorkingTree, FilePreparationFixture.Entry) throws -> Void
    ) throws {
        let directory = try makeRepository()
        try FilePreparationFixture.install(in: directory, withCheckout: withCheckout)
        let expected = withCheckout ? FilePreparationFixture.checkout : FilePreparationFixture.staged
        let path = directory.appendingPathComponent(expected.path)
        XCTAssertEqual(FileManager.default.fileExists(atPath: path.path), withCheckout)
        let repository = try XCTUnwrap(GitXTestGitRepository(url: directory))
        defer { repository.revisionList?.cleanup() }
        let root = PBWorkingTree.root(for: repository)
        defer { withExtendedLifetime(root) {} }
        let children = try XCTUnwrap(root.children as? [PBWorkingTree])
        let file = try XCTUnwrap(children.first { $0.rawPath == expected.rawPath })
        try body(directory, file, expected)
        XCTAssertEqual(FileManager.default.fileExists(atPath: path.path), withCheckout)
        if withCheckout {
            XCTAssertEqual(try Data(contentsOf: path), expected.bytes)
        }
    }

    private func assertWorkingPreparation(withCheckout: Bool) throws {
        try workingFixture(withCheckout: withCheckout) { directory, file, expected in
            let previews = GitX.HistoryExternalPreviews()
            defer { previews.close() }
            previews.updateSelection([file], reload: nil)
            let preview = try XCTUnwrap(previews.previewItem(at: 0)?.previewItemURL)
            XCTAssertEqual(try Data(contentsOf: preview), expected.bytes)
            XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: XCTUnwrap(file.tmpFileNameForContents()))), expected.bytes)
            try assertPromise(file, matches: expected, in: directory)
        }
    }

    func testMissingWorkingFilePreviewUsesTheExactStagedBlob() throws {
        try assertWorkingPreparation(withCheckout: false)
    }

    func testWorkingPreviewAndPromisePreferCheckoutOverStageZero() throws {
        try assertWorkingPreparation(withCheckout: true)
    }

    func testWorkingPreparationCannotSubstituteHEADAfterLosingBothSources() throws {
        try workingFixture(withCheckout: false) { directory, file, entry in
            let descriptor = GitX.QuickLookExportDescriptor.make(tree: file)
            let previews = GitX.HistoryExternalPreviews()
            defer { previews.close() }
            previews.updateSelection([file], reload: nil)

            // Lose stage zero after selection but before either reader starts.
            try GitXTestGitFixture.run(["update-index", "--force-remove", "--", entry.path], in: directory)
            XCTAssertNil(previews.previewItem(at: 0))
            XCTAssertNil(PBHistoryFilePreview.url(for: file))
            let destination = directory.appendingPathComponent("export")
            XCTAssertThrowsError(try GitX.QuickLookFilePromiseExporter().export(descriptor, to: destination)) { error in
                guard case let GitX.QuickLookExportError.filesystem(path, code) = error else {
                    return XCTFail("Expected a missing working file, got \(error)")
                }
                XCTAssertEqual(path, entry.path)
                XCTAssertEqual(code, ENOENT)
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
            XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: directory.path).contains { $0.hasPrefix(".gitx-file-promise-") })
        }
    }

    func testFullTreeReadsTheFileNamedLikeARevisionRange() throws {
        try fixture { directory in
            try FilePreparationFixture.install(in: directory)
            let repository = try XCTUnwrap(GitXTestGitRepository(url: directory))
            defer { repository.revisionList?.cleanup() }
            let commit = try headCommit(in: repository)
            let root = try XCTUnwrap(commit.tree)
            defer { withExtendedLifetime(root) {} }
            let children = try XCTUnwrap(root.children as? [PBGitTree])
            let entry = FilePreparationFixture.range
            let file = try XCTUnwrap(children.first { $0.path == entry.path })
            XCTAssertEqual(file.contents, "let value = 2")
            XCTAssertEqual(file.fileSize(), Int64(entry.bytes.count))
            let preview = try XCTUnwrap(file.tmpFileNameForContents())
            XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: preview)), entry.bytes)
            let export = try XCTUnwrap(root.tmpFileNameForContents())
            XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: export).appendingPathComponent(entry.path)), entry.bytes)
        }
    }

    func testExternalPreviewAndFilePromiseReadEachExactCommittedPath() async throws {
        let directory = try makeRepository()
        try FilePreparationFixture.install(in: directory)
        let repository = try XCTUnwrap(GitXTestGitRepository(url: directory))
        defer { repository.revisionList?.cleanup() }
        let worker = GitX.HistoryExternalPreviewWorker()
        for root in try committedTrees(repository) {
            defer { withExtendedLifetime(root) {} }
            for (entry, leaf) in try committedLeaves(in: root) {
                let request = try GitX.HistoryFilePreview.externalRequest(for: leaf)
                XCTAssertEqual(request.rawPath, entry.rawPath)
                let prepared = try await worker.prepare(request, cancellation: GitX.StagingReadCancellation())
                XCTAssertEqual(try Data(contentsOf: prepared.url), entry.bytes, entry.path)
                let item = prepared.quickLookItem()
                let preview = try XCTUnwrap(item.previewItemURL)
                XCTAssertEqual(try Data(contentsOf: preview), entry.bytes, entry.path)
                try assertPromise(leaf, matches: entry, in: directory)
            }
        }
    }

    func testCommittedPathspecMetacharactersKeepTheirOwnHistoryAndObjectContents() throws {
        try fixture { directory in
            let decoy = try FilePreparationFixture.blob("decoy\n", directory: directory)
            try FilePreparationFixture.put([(Data("a1.txt".utf8), decoy), (Data("decoy.txt".utf8), decoy)], directory: directory)
            try GitXTestGitFixture.run(["commit", "-q", "-m", "decoy history"], in: directory)
            let literal = try FilePreparationFixture.blob("literal contents\n", directory: directory)
            let paths = ["a[1].txt", "*.txt", ":(glob)*.txt"]
            try FilePreparationFixture.put(paths.map { (Data($0.utf8), literal) }, directory: directory)
            try GitXTestGitFixture.run(["commit", "-q", "-m", "literal history"], in: directory)
            let repository = try XCTUnwrap(GitXTestGitRepository(url: directory))
            defer { repository.revisionList?.cleanup() }
            let nodes = try XCTUnwrap(PBHistoryTreePresentation(repository: repository).tree(for: headCommit(in: repository)).children as? [PBGitTree])
            for path in paths {
                let node = try XCTUnwrap(nodes.first { $0.path == path })
                XCTAssertEqual(node.log("%s").trimmingCharacters(in: .newlines), "literal history", path)
                XCTAssertTrue(node.blame().contains("literal contents"), path)
                XCTAssertEqual(node.textContents(), "literal contents")
                XCTAssertEqual(node.fileSize(), Int64("literal contents\n".utf8.count))
                XCTAssertEqual(try String(contentsOfFile: XCTUnwrap(node.tmpFileNameForContents()), encoding: .utf8), "literal contents\n")
            }
        }
    }

    func testCanonicallyEquivalentCommittedPathsKeepDistinctIdentityMetadataAndOrdering() throws {
        try fixture { directory in
            let nfc = Data("caf\u{00E9}.txt".utf8)
            let nfd = Data("cafe\u{0301}.txt".utf8)
            XCTAssertNotEqual(nfc, nfd)
            let old = try FilePreparationFixture.blob("old NFC\n", directory: directory)
            try FilePreparationFixture.put([(nfc, old)], directory: directory)
            try GitXTestGitFixture.run(["commit", "-q", "-m", "initial NFC"], in: directory)
            let changed = try FilePreparationFixture.blob("changed NFC\n", directory: directory)
            let added = try FilePreparationFixture.blob("added NFD\n", directory: directory)
            try FilePreparationFixture.put([(nfc, changed), (nfd, added)], directory: directory)
            try GitXTestGitFixture.run(["commit", "-q", "-m", "distinct canonical paths"], in: directory)
            let repository = try XCTUnwrap(GitXTestGitRepository(url: directory))
            defer { repository.revisionList?.cleanup() }
            let commit = try headCommit(in: repository)
            let presentation = PBHistoryTreePresentation(repository: repository)
            for sort in [PBChangedFilesSortMode.alphabetical, .status, .gitOrder] {
                PBApplicationSettings.changedFilesSort = sort
                let tree = presentation.tree(for: commit)
                let nodes = try XCTUnwrap(tree.children as? [PBGitTree])
                XCTAssertEqual(nodes.count, 2)
                let byPath = try Dictionary(uniqueKeysWithValues: nodes.map { try (XCTUnwrap($0.value(forKey: "rawPath") as? Data), $0) })
                XCTAssertEqual(Set(byPath.keys), Set([nfc, nfd]))
                let nfcNode = try XCTUnwrap(byPath[nfc])
                let nfdNode = try XCTUnwrap(byPath[nfd])
                XCTAssertTrue(presentation.displayTitle(for: nfcNode).hasPrefix("M  "))
                XCTAssertTrue(presentation.displayTitle(for: nfdNode).hasPrefix("A  "))
                XCTAssertEqual(Data(nfcNode.fullPath.utf8), nfc)
                XCTAssertEqual(Data(nfdNode.fullPath.utf8), nfd)
                XCTAssertEqual(nfcNode.contents, "changed NFC")
                XCTAssertEqual(nfdNode.contents, "added NFD")
                XCTAssertEqual(nfdNode.fileSize(), Int64("added NFD\n".utf8.count))
                XCTAssertTrue(nfdNode.blame().contains("added NFD"))
                XCTAssertEqual(try String(contentsOfFile: XCTUnwrap(nfdNode.tmpFileNameForContents()), encoding: .utf8), "added NFD\n")
                XCTAssertEqual(try nodes.map { try XCTUnwrap($0.value(forKey: "rawPath") as? Data) }, [nfd, nfc])
            }
        }
    }

    func testFullTreeExternalPreviewKeepsByteDistinctNestedNames() throws {
        try fixture { directory in
            PBApplicationSettings.changedFilesOnly = false
            let names = ["folder/caf\u{00E9}.txt", "folder/cafe\u{0301}.txt"]
            let paths = names.map { Data($0.utf8) }
            let blobs = try names.map { try FilePreparationFixture.blob($0, directory: directory) }
            try FilePreparationFixture.put(Array(zip(paths, blobs)), directory: directory)
            try GitXTestGitFixture.run(["commit", "-q", "-m", "byte-distinct nested paths"], in: directory)
            let repository = try XCTUnwrap(GitXTestGitRepository(url: directory))
            defer { repository.revisionList?.cleanup() }
            let presentation = PBHistoryTreePresentation(repository: repository)
            let root = try presentation.tree(for: headCommit(in: repository))
            let folders = try XCTUnwrap(root.children as? [PBGitTree])
            let folder = try XCTUnwrap(folders.first)
            let leaves = try XCTUnwrap(folder.children as? [PBGitTree])
            XCTAssertEqual(leaves.count, 2)
            let previews = GitX.HistoryExternalPreviews()
            defer { previews.close() }
            previews.updateSelection(leaves, reload: nil)
            XCTAssertEqual((0 ..< leaves.count).map { previews.previewItem(at: $0)?.previewItemTitle }, leaves.map {
                "Loading \($0.path ?? "")…"
            })
            var received: [Data] = []
            for leaf in leaves {
                let handled = previews.open(tree: leaf, opener: { url in
                    do { try received.append(Data(contentsOf: url)) } catch { XCTFail(error.localizedDescription) }
                    return false
                }, onError: { _ in })
                XCTAssertTrue(handled)
                if !handled {
                    return
                }
            }
            let deadline = Date().addingTimeInterval(5)
            while received.count != 2, Date() < deadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            }
            XCTAssertEqual(Set(received), Set(paths))
            withExtendedLifetime(root) {}
        }
    }

    func testRenamedCommittedFilesRetainTheirOriginAndStatusSortOrdersCurrentPaths() throws {
        try fixture { directory in
            let contents = try FilePreparationFixture.blob("renamed contents\n", directory: directory)
            try FilePreparationFixture.put([(Data("old.txt".utf8), contents)], directory: directory)
            try GitXTestGitFixture.run(["commit", "-q", "-m", "original path"], in: directory)
            let added = try FilePreparationFixture.blob("added contents\n", directory: directory)
            try FilePreparationFixture.put([(Data("folder/new.txt".utf8), contents), (Data("file10.txt".utf8), added),
                                            (Data("file2.txt".utf8), added)], directory: directory)
            try GitXTestGitFixture.run(["update-index", "--force-remove", "--", "old.txt"], in: directory)
            try GitXTestGitFixture.run(["commit", "-q", "-m", "rename and additions"], in: directory)
            let repository = try XCTUnwrap(GitXTestGitRepository(url: directory))
            defer { repository.revisionList?.cleanup() }
            PBApplicationSettings.changedFilesSort = .status
            let presentation = PBHistoryTreePresentation(repository: repository)
            let tree = try presentation.tree(for: headCommit(in: repository))
            let nodes = try XCTUnwrap(tree.children as? [PBGitTree])
            XCTAssertEqual(tree.fullPath, "", "The flattened root keeps children relative to the repository")
            XCTAssertEqual(nodes.map(\.fullPath), ["file2.txt", "file10.txt", "folder/new.txt"])
            XCTAssertEqual(nodes.prefix(2).map { presentation.displayTitle(for: $0) }, ["A  file2.txt", "A  file10.txt"])
            let renamed = try XCTUnwrap(nodes.last)
            XCTAssertEqual(presentation.displayTitle(for: renamed), "R  folder/new.txt  ←  old.txt")
            XCTAssertEqual(presentation.toolTip(for: renamed), "folder/new.txt\nRenamed from old.txt")
            XCTAssertEqual(renamed.contents, "renamed contents")
            XCTAssertEqual(try String(contentsOfFile: XCTUnwrap(renamed.tmpFileNameForContents()), encoding: .utf8), "renamed contents\n")
        }
    }

    func testInvalidCommittedBytesRemainDistinctFromTheirDisplaySpellingAndCannotPreview() throws {
        try fixture { directory in
            let invalid = Data([0x66, 0xFF])
            let literal = Data("f\\xFF".utf8)
            let contents = try FilePreparationFixture.blob("literal contents\n", directory: directory)
            try FilePreparationFixture.put([(invalid, contents), (literal, contents)], directory: directory)
            try GitXTestGitFixture.run(["commit", "-q", "-m", "raw display collision"], in: directory)
            let repository = try XCTUnwrap(GitXTestGitRepository(url: directory))
            defer { repository.revisionList?.cleanup() }
            let presentation = PBHistoryTreePresentation(repository: repository)
            let nodes = try XCTUnwrap(try presentation.tree(for: headCommit(in: repository)).children as? [PBGitTree])
            XCTAssertEqual(nodes.count, 2)
            let unsafe = try XCTUnwrap(nodes.first { ($0.value(forKey: "rawPath") as? Data) == invalid })
            let safe = try XCTUnwrap(nodes.first { ($0.value(forKey: "rawPath") as? Data) == literal })
            let fullTree = try XCTUnwrap(headCommit(in: repository).tree)
            let children = try XCTUnwrap(fullTree.children as? [PBGitTree])
            XCTAssertEqual(children.map { Data($0.path.utf8) }, [literal])
            XCTAssertTrue(unsafe.contents.contains("cannot be represented"))
            XCTAssertEqual(unsafe.textContents(), unsafe.contents)
            XCTAssertEqual(unsafe.blame(), unsafe.contents)
            XCTAssertEqual(unsafe.log("%s"), unsafe.contents)
            XCTAssertEqual(unsafe.fileSize(), 0)
            XCTAssertNil(unsafe.perform(NSSelectorFromString("tmpFileNameForContents")))
            let promise = GitX.QuickLookExportDescriptor.make(tree: unsafe)
            guard case .unavailable = promise.source else {
                return XCTFail("The escaped diagnostic name must never select the literal file for export")
            }
            XCTAssertNil(PBHistoryFilePreview.url(for: unsafe))
            XCTAssertFalse(PBHistoryFileOpening.open(tree: unsafe, outline: nil, item: nil, opener: { _ in XCTFail("Unsafe leaf reached opener"); return true }))
            let previews = GitX.HistoryExternalPreviews { _, _ in
                XCTFail("An unsupported filename must never reach the worker")
                throw CancellationError()
            }
            defer { previews.close() }
            previews.updateSelection([unsafe], reload: nil)
            XCTAssertEqual(previews.previewItem(at: 0)?.previewItemTitle, "Couldn’t preview f\\xFF")
            var error: Error?
            XCTAssertTrue(previews.open(tree: unsafe, opener: { _ in
                XCTFail("An unsupported filename must never reach the opener")
                return false
            }, onError: { error = $0 }))
            XCTAssertEqual(error?.localizedDescription, "The selected file could not be located in this revision.")
            XCTAssertEqual(safe.contents, "literal contents")
            XCTAssertEqual(safe.textContents(), "literal contents")
            XCTAssertFalse(safe.blame().isEmpty)
            XCTAssertFalse(safe.log("%s").isEmpty)
            XCTAssertGreaterThan(safe.fileSize(), 0)
            XCTAssertNotNil(safe.tmpFileNameForContents())
            XCTAssertNotNil(PBHistoryFilePreview.url(for: safe))
        }
    }

    func testCommittedPreviewPreservesBinarySizeAndFailedReadDiagnostics() throws {
        try fixture { directory in
            let ordinary = try FilePreparationFixture.blob("plain\n", directory: directory)
            let binary = try FilePreparationFixture.blob("a\0b\n", directory: directory)
            let large = try FilePreparationFixture.blob(String(repeating: "x", count: 52_428_801), directory: directory)
            let entries = [("ordinary.txt", ordinary), ("image.png", ordinary), (".png", ordinary), ("forced.txt", ordinary),
                           ("text.png", ordinary), ("nul.txt", binary), ("large.txt", large)]
            try FilePreparationFixture.put(entries.map { (Data($0.0.utf8), $0.1) }, directory: directory)
            try "forced.txt binary\ntext.png -binary\n".write(to: directory.appendingPathComponent(".gitattributes"), atomically: true, encoding: .utf8)
            try GitXTestGitFixture.run(["commit", "-q", "-m", "preview decisions"], in: directory)
            let repository = try XCTUnwrap(GitXTestGitRepository(url: directory))
            defer { repository.revisionList?.cleanup() }
            let nodes = try XCTUnwrap(PBHistoryTreePresentation(repository: repository).tree(for: headCommit(in: repository)).children as? [PBGitTree])
            for path in ["image.png", ".png", "forced.txt", "nul.txt"] {
                let node = try XCTUnwrap(nodes.first { $0.path == path })
                XCTAssertTrue(node.textContents().contains("binary file"), path)
                XCTAssertTrue(node.blame().contains("binary file"), path)
                if path != "nul.txt" {
                    XCTAssertTrue(node.log("%s").contains("binary file"), path)
                }
            }
            let text = try XCTUnwrap(nodes.first { $0.path == "text.png" })
            XCTAssertEqual(text.textContents(), "plain")
            let oversized = try XCTUnwrap(nodes.first { $0.path == "large.txt" })
            XCTAssertTrue(oversized.textContents().contains("too big"))
            XCTAssertTrue(oversized.blame().contains("too big"))
            XCTAssertTrue(oversized.log("%s").contains("too big"))
            let normal = try XCTUnwrap(nodes.first { $0.path == "ordinary.txt" })
            let preview = try XCTUnwrap(normal.tmpFileNameForContents())
            XCTAssertEqual(normal.tmpFileNameForContents(), preview)
            try FileManager.default.removeItem(atPath: preview)
            XCTAssertEqual(normal.tmpFileNameForContents(), preview)
            XCTAssertEqual(normal.contents, "plain\n")
            try "edited preview\n".write(toFile: preview, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(10)], ofItemAtPath: preview)
            XCTAssertEqual(normal.contents, "plain")
            XCTAssertEqual(normal.tmpFileNameForContents(), preview)
            XCTAssertEqual(try String(contentsOfFile: preview, encoding: .utf8), "plain\n")
            try FileManager.default.removeItem(atPath: XCTUnwrap(normal.tmpFileNameForContents()))
            normal.sha = String(repeating: "f", count: 40)
            XCTAssertTrue(normal.contents.contains("fatal"))
            XCTAssertEqual(normal.fileSize(), -1)
            XCTAssertNil(normal.perform(NSSelectorFromString("tmpFileNameForContents")))
            normal.sha = "HEAD"
            XCTAssertNil(normal.contents, "A moving ref cannot replace the selected commit")
            XCTAssertEqual(normal.fileSize(), -1)
            XCTAssertNil(normal.tmpFileNameForContents())
        }
    }

    private final class OutlineSource: NSObject, NSOutlineViewDataSource {
        let root: PBGitTree
        init(root: PBGitTree) {
            self.root = root
        }

        func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
            ((item as? PBGitTree) ?? root).children.count
        }

        func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
            ((item as? PBGitTree) ?? root).children[index]
        }

        func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
            (item as? PBGitTree)?.leaf == false
        }
    }

    func testOpeningDirectoriesTogglesTheOutlineAndOnlyLeavesReachTheInjectedOpener() throws {
        try fixture { directory in
            try FileManager.default.createDirectory(at: directory.appendingPathComponent("folder"), withIntermediateDirectories: true)
            try "leaf contents\n".write(to: directory.appendingPathComponent("folder/leaf.txt"), atomically: true, encoding: .utf8)
            try GitXTestGitFixture.run(["add", "."], in: directory)
            try GitXTestGitFixture.run(["commit", "-q", "-m", "outline fixture"], in: directory)
            let repository = try XCTUnwrap(GitXTestGitRepository(url: directory))
            defer { repository.revisionList?.cleanup() }
            let root = try headCommit(in: repository).tree
            let folder = try XCTUnwrap(root.children.first as? PBGitTree)
            let leaf = try XCTUnwrap(folder.children.first as? PBGitTree)
            let outline = NSOutlineView(frame: NSRect(x: 0, y: 0, width: 420, height: 240))
            outline.addTableColumn(NSTableColumn(identifier: NSUserInterfaceItemIdentifier("file")))
            let source = OutlineSource(root: root)
            outline.dataSource = source
            outline.reloadData()
            var opens = 0
            let opener: (URL) -> Bool = { url in
                opens += 1
                XCTAssertEqual(try? String(contentsOf: url, encoding: .utf8), "leaf contents\n")
                return true
            }
            XCTAssertFalse(PBHistoryFileOpening.open(tree: folder, outline: nil, item: folder, opener: opener))
            XCTAssertFalse(PBHistoryFileOpening.open(tree: folder, outline: outline, item: nil, opener: opener))
            XCTAssertFalse(outline.isItemExpanded(folder))
            XCTAssertTrue(PBHistoryFileOpening.open(tree: folder, outline: outline, item: folder, opener: opener))
            XCTAssertTrue(outline.isItemExpanded(folder))
            XCTAssertEqual(opens, 0)
            try attachScreenshot(of: outline, named: "History-Directory-Expanded-Without-Opening")
            XCTAssertTrue(PBHistoryFileOpening.open(tree: folder, outline: outline, item: folder, opener: opener))
            XCTAssertFalse(outline.isItemExpanded(folder))
            XCTAssertEqual(opens, 0)
            XCTAssertTrue(PBHistoryFileOpening.open(tree: leaf, outline: outline, item: leaf, opener: opener))
            XCTAssertEqual(opens, 1)
            XCTAssertFalse(PBHistoryFileOpening.open(tree: leaf, outline: outline, item: leaf, opener: { _ in false }))
            withExtendedLifetime(source) {}
        }
    }
}
