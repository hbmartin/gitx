import AppKit
@testable import GitX
import XCTest

/// Both consumers see the very same tree. Build it through the index because
/// a macOS working directory cannot hold both spellings of café.swift.
nonisolated enum CommittedFileFixture {
    struct Entry: Sendable {
        let path: String
        let text: String

        var bytes: Data { Data(text.utf8) }
    }

    static let range = Entry(path: "New..swift", text: "let value = 2\n")
    static let ordinary = [
        Entry(path: "\u{FEFF}Plain.swift", text: "// leading BOM\n"),
        Entry(path: "Plain.swift", text: "let plain = true\n"),
        Entry(path: "caf\u{E9}.swift", text: "// composed\n"),
        Entry(path: "cafe\u{301}.swift", text: "// decomposed\n"),
        Entry(path: "a[1].swift", text: "// literal\n"),
        Entry(path: "a1.swift", text: "// decoy\n"),
        Entry(path: "Empty.swift", text: ""),
        Entry(path: "Binary.swift", text: "a\0b\n"),
    ]

    static func install(in directory: URL) throws {
        func commit(_ entries: [Entry], _ message: String) throws {
            var index = Data()
            for entry in entries {
                let blob = try GitXTestGitFixture.run(["hash-object", "-w", "--stdin"], in: directory, standardInput: entry.bytes)
                let oid = blob.standardOutput.trimmingCharacters(in: .newlines)
                index.append(contentsOf: "100644 \(oid)\t\(entry.path)\0".utf8)
            }
            try GitXTestGitFixture.run(["update-index", "-z", "--index-info"], in: directory, standardInput: index)
            try GitXTestGitFixture.run(["commit", "-q", "-m", message], in: directory)
        }

        try GitXTestGitFixture.run(["config", "core.precomposeUnicode", "true"], in: directory)
        try commit([
            Entry(path: "New/Inside.swift", text: "let folder = 1\n"),
            Entry(path: range.path, text: "let value = 1\n"),
        ], "base")
        try GitXTestGitFixture.run(["branch", "swift"], in: directory)
        try commit(ordinary + [range], "target")
    }
}

@MainActor
final class HistoryFileIdentityTests: XCTestCase {
    private func fixture(_ body: (URL) throws -> Void) throws {
        let directory = GitXTestGitEnvironment.temporaryDirectory.appendingPathComponent("GitXHistoryIdentity-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try GitXTestGitFixture.run(["init", "-q", "-b", "main"], in: directory)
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

    private func blob(_ contents: String, directory: URL) throws -> String {
        try GitXTestGitFixture.run(["hash-object", "-w", "--stdin"], in: directory, standardInput: Data(contents.utf8)).standardOutput.trimmingCharacters(in: .newlines)
    }

    private func put(_ entries: [(Data, String)], directory: URL) throws {
        var input = Data()
        for (path, oid) in entries {
            input.append(Data("100644 \(oid)\t".utf8)); input.append(path); input.append(0)
        }
        try GitXTestGitFixture.run(["update-index", "-z", "--index-info"], in: directory, standardInput: input)
    }

    func testChangedFileDisplayAndPreparedBytesMatchCommittedFiles() throws {
        try fixture { directory in
            try CommittedFileFixture.install(in: directory)
            let repository = try XCTUnwrap(GitXTestGitRepository(url: directory))
            defer { repository.revisionList?.cleanup() }
            let commit = try headCommit(in: repository)
            let root = PBHistoryTreePresentation(repository: repository).tree(for: commit)
            let nodes = try XCTUnwrap(root.children as? [PBGitTree])
            for entry in CommittedFileFixture.ordinary + [CommittedFileFixture.range] {
                let node = try XCTUnwrap(nodes.first { $0.fullPath.utf8.elementsEqual(entry.path.utf8) })
                XCTAssertEqual(node.fileSize(), Int64(entry.bytes.count), entry.path)
                XCTAssertEqual(node.contents, String(entry.text.dropLast()), entry.path)
                let file = try XCTUnwrap(node.tmpFileNameForContents())
                defer { try? FileManager.default.removeItem(at: URL(fileURLWithPath: file).deletingLastPathComponent()) }
                XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: file)), entry.bytes, entry.path)
            }

            let fullTree = try XCTUnwrap(commit.tree)
            defer { withExtendedLifetime(fullTree) {} }
            let children = try XCTUnwrap(fullTree.children as? [PBGitTree])
            let leaf = try XCTUnwrap(children.first { $0.path == "Plain.swift" })
            XCTAssertEqual(leaf.contents, "let plain = true")
            XCTAssertEqual(leaf.fileSize(), Int64("let plain = true\n".utf8.count))
            let preview = try XCTUnwrap(leaf.tmpFileNameForContents())
            XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: preview)), Data("let plain = true\n".utf8))
        }
    }

    func testMissingWorkingFilePreviewUsesTheExactStagedBlob() throws {
        try fixture { directory in
            try CommittedFileFixture.install(in: directory)
            let path = CommittedFileFixture.range.path
            let staged = "staged only\0\n"
            try put([(Data(path.utf8), blob(staged, directory: directory))], directory: directory)
            XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent(path).path))
            let repository = try XCTUnwrap(GitXTestGitRepository(url: directory))
            defer { repository.revisionList?.cleanup() }
            let root = PBWorkingTree.root(for: repository)
            let children = try XCTUnwrap(root.children as? [PBWorkingTree])
            let file = try XCTUnwrap(children.first { $0.rawPath == Data(path.utf8) })
            let preview = try XCTUnwrap(file.tmpFileNameForContents())
            XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: preview)), Data(staged.utf8))
        }
    }

    func testFullTreeReadsTheFileNamedLikeARevisionRange() throws {
        try fixture { directory in
            try CommittedFileFixture.install(in: directory)
            let repository = try XCTUnwrap(GitXTestGitRepository(url: directory))
            defer { repository.revisionList?.cleanup() }
            let commit = try headCommit(in: repository)
            let root = try XCTUnwrap(commit.tree)
            defer { withExtendedLifetime(root) {} }
            let children = try XCTUnwrap(root.children as? [PBGitTree])
            let entry = CommittedFileFixture.range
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
        let directory = GitXTestGitEnvironment.temporaryDirectory.appendingPathComponent("GitXCommittedExports-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try GitXTestGitFixture.run(["init", "-q", "-b", "main"], in: directory)
        try CommittedFileFixture.install(in: directory)
        let repository = try XCTUnwrap(GitXTestGitRepository(url: directory))
        defer { repository.revisionList?.cleanup() }
        let commit = try headCommit(in: repository)
        let root = try XCTUnwrap(commit.tree)
        defer { withExtendedLifetime(root) {} }
        let children = try XCTUnwrap(root.children as? [PBGitTree])
        let worker = GitX.HistoryExternalPreviewWorker()
        let exporter = GitX.QuickLookFilePromiseExporter()
        for entry in CommittedFileFixture.ordinary + [CommittedFileFixture.range] {
            let leaf = try XCTUnwrap(children.first { $0.path.utf8.elementsEqual(entry.path.utf8) }, entry.path)
            let request = try GitX.HistoryFilePreview.externalRequest(for: leaf)
            XCTAssertEqual(request.rawPath, Data(entry.path.utf8))
            let prepared = try await worker.prepare(request, cancellation: GitX.StagingReadCancellation())
            XCTAssertEqual(try Data(contentsOf: prepared.url), entry.bytes, entry.path)
            let destination = directory.appendingPathComponent(UUID().uuidString)
            let descriptor = GitX.QuickLookExportDescriptor.make(tree: leaf)
            try exporter.export(descriptor, to: destination)
            XCTAssertEqual(try Data(contentsOf: destination), entry.bytes, entry.path)
        }
    }

    func testCommittedPathspecMetacharactersKeepTheirOwnHistoryAndObjectContents() throws {
        try fixture { directory in
            let decoy = try blob("decoy\n", directory: directory)
            try put([(Data("a1.txt".utf8), decoy), (Data("decoy.txt".utf8), decoy)], directory: directory)
            try GitXTestGitFixture.run(["commit", "-q", "-m", "decoy history"], in: directory)
            let literal = try blob("literal contents\n", directory: directory)
            let paths = ["a[1].txt", "*.txt", ":(glob)*.txt"]
            try put(paths.map { (Data($0.utf8), literal) }, directory: directory)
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
            let old = try blob("old NFC\n", directory: directory)
            try put([(nfc, old)], directory: directory)
            try GitXTestGitFixture.run(["commit", "-q", "-m", "initial NFC"], in: directory)
            let changed = try blob("changed NFC\n", directory: directory)
            let added = try blob("added NFD\n", directory: directory)
            try put([(nfc, changed), (nfd, added)], directory: directory)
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
            let blobs = try names.map { try blob($0, directory: directory) }
            try put(Array(zip(paths, blobs)), directory: directory)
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
            let contents = try blob("renamed contents\n", directory: directory)
            try put([(Data("old.txt".utf8), contents)], directory: directory)
            try GitXTestGitFixture.run(["commit", "-q", "-m", "original path"], in: directory)
            let added = try blob("added contents\n", directory: directory)
            try put([(Data("folder/new.txt".utf8), contents), (Data("file10.txt".utf8), added),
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
            let contents = try blob("literal contents\n", directory: directory)
            try put([(invalid, contents), (literal, contents)], directory: directory)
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
            let ordinary = try blob("plain\n", directory: directory)
            let binary = try blob("a\0b\n", directory: directory)
            let large = try blob(String(repeating: "x", count: 52_428_801), directory: directory)
            let entries = [("ordinary.txt", ordinary), ("image.png", ordinary), (".png", ordinary), ("forced.txt", ordinary),
                           ("text.png", ordinary), ("nul.txt", binary), ("large.txt", large)]
            try put(entries.map { (Data($0.0.utf8), $0.1) }, directory: directory)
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
