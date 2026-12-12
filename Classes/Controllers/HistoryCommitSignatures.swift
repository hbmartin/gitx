import AppKit
import os
import OSLog

@MainActor
final class HistoryCommitSignatures {
    private static let logger = Logger(subsystem: "com.gitx.gitx", category: "HistoryCommitSignatures")
    typealias Read = @Sendable (PBTaskExecutionContext, [String], @Sendable () -> Bool) -> [String: CommitSignatureResult]
    private let context: @MainActor () -> PBTaskExecutionContext?
    private let read: Read
    private let queue = DispatchQueue(label: "com.gitx.commit-signatures", qos: .userInitiated)
    private var results: [String: CommitSignatureResult] = [:]
    private var visible: [String] = []
    private var selected: String?
    private var active: DispatchWorkItem?
    private var cancellation: OSAllocatedUnfairLock<Bool>?
    private var generation: UInt = 0

    var tableChanged: (@MainActor () -> Void)?
    var detailsChanged: (@MainActor () -> Void)?

    init(
        context: @escaping @MainActor () -> PBTaskExecutionContext?,
        read: @escaping Read = { CommitSignatureReader(context: $0).read($1, cancelled: $2) }
    ) {
        self.context = context
        self.read = read
    }

    func result(for id: String) -> CommitSignatureResult? {
        results[id]
    }

    func setVisible(_ ids: [String]) {
        let next = ids.filter(CommitSignatureReader.isObjectID)
        guard visible != next else { return }
        visible = next
        if selected == nil, visible.isEmpty {
            cancelWork()
        }
        load()
    }

    func select(_ id: String?) {
        let next = id.flatMap { CommitSignatureReader.isObjectID($0) ? $0 : nil }
        guard next != selected else { return }
        selected = next
        if let next, results[next] == nil {
            cancelWork()
        }
        if selected == nil, visible.isEmpty {
            cancelWork()
        }
        load()
    }

    func refresh() {
        reset()
        tableChanged?()
        detailsChanged?()
        load()
    }

    func close() {
        selected = nil
        visible = []
        tableChanged = nil
        detailsChanged = nil
        reset()
    }

    private func reset() {
        cancelWork()
        results.removeAll()
    }

    private func cancelWork() {
        generation &+= 1
        cancellation?.withLock { $0 = true }
        cancellation = nil
        active?.cancel()
        active = nil
    }

    private func load() {
        guard active == nil else { return }
        var seen = Set<String>()
        let requested = ([selected].compactMap(\.self) + visible).filter {
            results[$0] == nil && seen.insert($0).inserted
        }
        let ids = Array(requested.prefix(CommitSignatureReader.batchLimit))
        guard !ids.isEmpty else { return }
        guard let context = context() else {
            for id in requested {
                results[id] = CommitSignatureResult(status: .unavailable)
            }
            tableChanged?()
            detailsChanged?()
            return
        }
        let generation = generation
        let cancellation = OSAllocatedUnfairLock(initialState: false)
        self.cancellation = cancellation
        let work = DispatchWorkItem { @Sendable [weak self, read] in
            let loaded = read(context, ids) { cancellation.withLock { $0 } }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.generation == generation else { return }
                self.active = nil
                self.cancellation = nil
                self.results.merge(loaded, uniquingKeysWith: { _, new in new })
                self.tableChanged?()
                self.detailsChanged?()
                self.load()
            }
        }
        active = work
        queue.async(execute: work)
        Self.logger.debug("Scheduled signature status reads for \(ids.count) commits")
    }
}

@MainActor
@objc(PBHistorySignatureCellView)
final class HistorySignatureCellView: NSTableCellView {
    override var objectValue: Any? {
        didSet { refreshSignature() }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        refreshSignature()
    }

    func refreshSignature() {
        let id = (objectValue as? PBGitCommit)?.sha ?? objectValue as? String
        guard let id, CommitSignatureReader.isObjectID(id) else {
            textField?.stringValue = ""
            textField?.setAccessibilityLabel(nil)
            toolTip = nil
            return
        }
        let table = enclosingScrollView?.documentView as? PBCommitList
        let coordinator = table?.delegate as? HistoryTableInteractionCoordinator
        let status = coordinator?.signatureResult(for: id)
        let title = status?.status.title ?? String(localized: "Checking…")
        textField?.stringValue = title
        textField?.setAccessibilityIdentifier("GitX.History.Signature.\(id)")
        textField?.setAccessibilityLabel(title)
        toolTip = status?.details
    }
}
