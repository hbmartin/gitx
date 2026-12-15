import Foundation
import OSLog // swiftlint:disable:this unused_import -- Logger requires OSLog.
import Synchronization

/// The variables that tell Git which repository to use. GitX inherits them
/// when it starts from a shell or a Git hook inside a repository, and they
/// would make `git clone` write there instead of the destination.
/// scripts/run_app.sh clears the same list.
nonisolated enum GitRepositoryEnvironment {
    static let selectorKeys = [
        "GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_COMMON_DIR", "GIT_OBJECT_DIRECTORY",
        "GIT_ALTERNATE_OBJECT_DIRECTORIES", "GIT_QUARANTINE_PATH", "GIT_NAMESPACE",
    ]
}

/// What the Clone panel asks Git to clone, and where.
nonisolated struct RepositoryCloneRequest: Equatable, Sendable {
    /// What Git clones: an address as typed, or a local folder's absolute path.
    let source: String
    /// The source as typed, for messages: without surrounding whitespace, and
    /// with any user name and password in an address redacted.
    let displaySource: String
    let destination: URL
    let bare: Bool

    /// Relative paths name folders in the home folder, for the source and the
    /// destination alike.
    init(source typed: String, destinationPath: String, bare: Bool) {
        let home = NSHomeDirectory()
        source = Self.resolvedSource(typed, home: home)
        displaySource = PBTaskDiagnosticRedactor.redacted(typed.trimmingCharacters(in: .whitespacesAndNewlines))
        destination = URL(fileURLWithPath: Self.absolutePath(destinationPath, home: home)).standardizedFileURL
        self.bare = bare
    }

    /// A source that names an existing file or folder is kept exactly, so a
    /// browsed folder whose name ends in a space is cloned, not a sibling
    /// without the space. Anything else loses surrounding whitespace, then a
    /// local path, by Git's own rule (no "://", and no ":" before the first
    /// "/"), becomes absolute. Git would read a relative path from the folder
    /// it runs in, which depends on the destination. scp-style addresses and
    /// URLs reach Git as typed.
    static func resolvedSource(_ typed: String, home: String) -> String {
        if !typed.isEmpty {
            let exact = absolutePath(typed, home: home)
            if FileManager.default.fileExists(atPath: exact) {
                return exact
            }
        }
        let trimmed = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, isLocalPath(trimmed) else { return trimmed }
        return URL(fileURLWithPath: absolutePath(trimmed, home: home)).standardizedFileURL.path
    }

    /// Git's `url_is_local_not_ssh`, for sources that are not URLs.
    static func isLocalPath(_ source: String) -> Bool {
        guard !source.contains("://") else { return false }
        guard let colon = source.firstIndex(of: ":") else { return true }
        guard let slash = source.firstIndex(of: "/") else { return false }
        return slash < colon
    }

    private static func absolutePath(_ path: String, home: String) -> String {
        let expanded = (path as NSString).expandingTildeInPath
        return expanded.hasPrefix("/") ? expanded : (home as NSString).appendingPathComponent(expanded)
    }

    /// Git reports progress only to a terminal unless `--progress` asks for it.
    var arguments: [String] {
        ["clone", "--progress"] + (bare ? ["--bare"] : []) + ["--", source, destination.path]
    }

    /// The closest existing folder above the destination, for Git to run in.
    /// Git creates any missing folders itself.
    var workingDirectory: URL {
        var candidate = destination.deletingLastPathComponent()
        var isDirectory: ObjCBool = false
        while !(FileManager.default.fileExists(atPath: candidate.path, isDirectory: &isDirectory) && isDirectory.boolValue) {
            let parent = candidate.deletingLastPathComponent()
            guard parent.path != candidate.path else { break }
            candidate = parent
        }
        return candidate
    }
}

/// One line of `git clone --progress` output worth showing.
nonisolated struct GitCloneProgress: Equatable, Sendable {
    let text: String
    /// The current phase's completion, or nil while Git reports no percentage.
    let fraction: Double?
}

/// Turns Git's progress stream into lines to show and keeps Git's last
/// lines to explain a failure. Git rewrites a progress line in place with
/// carriage returns, so both CR and LF end a line, and CRLF ends one as LF does.
nonisolated struct GitCloneProgressParser: Sendable {
    /// How many of Git's last lines a failure shows. A failed checkout takes
    /// eight, from "Cloning into" to Git's advice on retrying.
    static let diagnosticLimit = 8

    private var pending = Data()
    /// A phase title that Git split from its counters, and the line it came on.
    private var splitTitle: (text: String, line: String)?
    /// Git's last lines that ended with a newline and reported no percentage,
    /// whatever their language: Git translates "fatal:", and explains a failed
    /// checkout in lines with no prefix.
    private(set) var diagnostics: [String] = []
    /// The last line, when a carriage return ended it at the end of a chunk:
    /// a newline that starts the next chunk makes it a line Git ended.
    private var lineBeforeCarriageReturn: String?

    mutating func consume(_ chunk: Data) -> [GitCloneProgress] {
        pending.append(chunk)
        if let line = lineBeforeCarriageReturn, pending.first == 0x0A {
            // CRLF, split between two chunks.
            pending.removeFirst()
            if let diagnostic = Self.diagnostic(line) {
                keep(diagnostic)
            }
        }
        lineBeforeCarriageReturn = nil
        var updates: [GitCloneProgress] = []
        while let end = pending.firstIndex(where: { $0 == 0x0A || $0 == 0x0D }) {
            let line = String(decoding: pending[pending.startIndex ..< end], as: UTF8.self)
            let next = pending.index(after: end)
            let crlf = pending[end] == 0x0D && next < pending.endIndex && pending[next] == 0x0A
            let endsWithNewline = pending[end] == 0x0A || crlf
            let endsChunk = !endsWithNewline && next == pending.endIndex
            pending.removeSubrange(pending.startIndex ..< (crlf ? pending.index(after: next) : next))
            if let update = handle(line, endsWithNewline: endsWithNewline) {
                updates.append(update)
            }
            if endsChunk {
                lineBeforeCarriageReturn = line
            }
        }
        return updates
    }

    /// `rawLine` as a diagnostic, had Git ended it with a newline: redacted
    /// and trimmed, unless it is empty or reports a percentage.
    private static func diagnostic(_ rawLine: String) -> String? {
        let line = PBTaskDiagnosticRedactor.redacted(rawLine).trimmingCharacters(in: .whitespaces)
        guard !line.isEmpty else { return nil }
        let progress = isEnglishError(line) ? nil : progress(forLine: line)
        return progress?.fraction == nil ? line : nil
    }

    /// Handles a final line that Git did not end.
    mutating func finish() -> [GitCloneProgress] {
        guard !pending.isEmpty else { return [] }
        let line = String(decoding: pending, as: UTF8.self)
        pending.removeAll()
        return handle(line, endsWithNewline: true).map { [$0] } ?? []
    }

    private mutating func handle(_ rawLine: String, endsWithNewline: Bool) -> GitCloneProgress? {
        // An address Git repeats can carry a user name and password.
        let line = PBTaskDiagnosticRedactor.redacted(rawLine).trimmingCharacters(in: .whitespaces)
        guard !line.isEmpty else { return nil }
        // Errors Git reports in English are not shown as progress.
        let progress = Self.isEnglishError(line) ? nil : Self.progress(forLine: line)
        // Past the terminal's width (80 columns without one), Git ends a
        // phase's title with a newline and prints only the counters after it:
        // "Receiving objects:" then "  45% (45/100)…", each behind "remote: "
        // for the remote's phases. The counters always start with a digit.
        if let title = splitTitle, let counters = progress?.text, counters.first?.isASCII == true, counters.first?.isNumber == true {
            if diagnostics.last == title.line {
                diagnostics.removeLast()
            }
            let text = title.text + " " + counters
            return GitCloneProgress(text: text, fraction: Self.percentage(in: text).map { Double($0) / 100 })
        }
        splitTitle = nil
        if let text = progress?.text, text.hasSuffix(":") {
            splitTitle = (text, line)
            if endsWithNewline {
                keep(line)
            }
            return nil
        }
        if endsWithNewline, progress?.fraction == nil {
            keep(line)
        }
        return progress
    }

    private mutating func keep(_ line: String) {
        diagnostics.append(line)
        if diagnostics.count > Self.diagnosticLimit {
            diagnostics.removeFirst(diagnostics.count - Self.diagnosticLimit)
        }
    }

    private static func isEnglishError(_ line: String) -> Bool {
        ["fatal:", "error:", "remote: fatal:", "remote: error:"].contains { line.hasPrefix($0) }
    }

    /// "Receiving objects:  45% (556/1234), 1.20 MiB | 2.00 MiB/s" has a
    /// fraction; "Cloning into 'x'..." does not. A remote's own lines lose
    /// their "remote: " prefix. Hints and warnings are not progress.
    static func progress(forLine line: String) -> GitCloneProgress? {
        var text = PBTaskDiagnosticRedactor.redacted(line)
        if text.hasPrefix("remote: ") {
            text = String(text.dropFirst("remote: ".count)).trimmingCharacters(in: .whitespaces)
        }
        guard !text.isEmpty, !text.hasPrefix("hint:"), !text.hasPrefix("warning:") else { return nil }
        return GitCloneProgress(text: text, fraction: percentage(in: text).map { Double($0) / 100 })
    }

    /// Git's own names for the phases of a clone. They carry nothing private,
    /// so the log shows them; any other line is logged privately.
    static let knownPhases: Set<String> = [
        "Enumerating objects", "Counting objects", "Compressing objects", "Receiving objects",
        "Resolving deltas", "Unpacking objects", "Checking connectivity", "Updating files", "Filtering content",
    ]

    /// The phase of a progress line, when it is one of Git's own.
    static func loggablePhase(of text: String) -> String? {
        let phase = text.split(separator: ":", maxSplits: 1).first.map(String.init) ?? text
        return knownPhases.contains(phase) ? phase : nil
    }

    /// The percentage in "<phase>: NN% (a/b)", the shape Git uses for every
    /// phase in every language.
    private static func percentage(in text: String) -> Int? {
        guard let colon = text.firstIndex(of: ":") else { return nil }
        let rest = text[text.index(after: colon)...].drop(while: { $0 == " " })
        let digits = rest.prefix(while: { $0.isASCII && $0.isNumber })
        guard !digits.isEmpty, digits.count <= 3 else { return nil }
        let afterDigits = rest.dropFirst(digits.count)
        guard afterDigits.hasPrefix("% ("), let value = Int(digits), value <= 100 else { return nil }
        return value
    }
}

/// What the Clone panel's address and destination fields hold when a clone
/// starts, as typed.
nonisolated struct ClonePanelInput: Equatable, Sendable {
    let source: String
    let destination: String

    /// Why these fields can't start a clone, or nil when they can.
    var problem: String? {
        if source.isEmpty {
            return NSLocalizedString("Repository URL is required", comment: "Error message for missing source location when starting a clone operation")
        }
        if destination.isEmpty {
            return NSLocalizedString("Destination path is required", comment: "Error message for missing target location when starting a clone operation")
        }
        return nil
    }
}

/// Clones with the selected Git for the Clone panel, reporting Git's progress.
/// Runs to completion: there is no cancel, and no timeout, so GitX never
/// signals a clone. The app-modal progress window keeps Quit from running
/// meanwhile. If GitX exits anyway, Git loses the pipe its progress goes to
/// and stops at its next update, removing the partial clone as it does after
/// any failure (`git clone --progress … 2>&1 | head -c 200` shows this).
@objc(PBRepositoryCloneOperation)
final nonisolated class RepositoryCloneOperation: NSObject, Sendable {
    typealias ProgressHandler = @Sendable (GitCloneProgress) -> Void

    private static let logger = Logger(subsystem: "com.gitx.gitx", category: "Clone")

    let request: RepositoryCloneRequest
    private let gitPath: @Sendable () -> String?
    private let deliveryQueue: DispatchQueue

    @objc var destinationURL: URL {
        request.destination
    }

    /// Clones with `gitPath`, the Git that `resolveGit(discovery:completion:)` found.
    @objc convenience init(source: String, destinationPath: String, bare: Bool, gitPath: String) {
        self.init(request: RepositoryCloneRequest(source: source, destinationPath: destinationPath, bare: bare), gitPath: { gitPath })
    }

    init(
        request: RepositoryCloneRequest,
        gitPath: @escaping @Sendable () -> String?,
        deliveryQueue: DispatchQueue = .main
    ) {
        self.request = request
        self.gitPath = gitPath
        self.deliveryQueue = deliveryQueue
    }

    /// Calls back with the Git to clone with. When discovery already has one
    /// that happens at once, so a clone starts within the action that asked
    /// for it, as AppleScript expects. Right after launch discovery may still
    /// be running: the clone then waits for it and is called back on a later
    /// turn of the main run loop, with discovery's error if it found no Git.
    @MainActor
    @objc(resolveGitWithDiscovery:completion:)
    static func resolveGit(discovery: GitBinaryDiscovery, completion: @escaping @MainActor @Sendable (String?, NSError?) -> Void) {
        if let path = discovery.path, !path.isEmpty {
            completion(path, nil)
            return
        }
        logger.notice("Clone waits for Git discovery")
        discovery.start(retryingFailure: true)
        discovery.whenSelectionAvailable { selection, error in
            Self.logger.notice("Clone resumes after Git discovery found=\(selection != nil, privacy: .public)")
            // Discovery calls back from a main-queue job. The progress window
            // runs app-modal and learns from the main queue that Git finished,
            // which a modal loop entered inside such a job cannot run, so the
            // clone starts from the run loop instead.
            RunLoop.main.perform(inModes: [.common]) {
                // swift6-safety-justification: RunLoop.main performs its blocks on the main thread.
                MainActor.assumeIsolated { completion(selection?.path, error) }
            }
        }
    }

    /// Runs Git and waits for it; call it off the main thread. Progress goes to
    /// `progress` on the main queue as text and a fraction, negative while Git
    /// reports no percentage.
    @objc(runReportingProgress:error:)
    func run(reportingProgress progress: @escaping @Sendable (String, Double) -> Void) throws {
        try run(progress: { update in progress(update.text, update.fraction ?? -1) })
    }

    func run(progress: @escaping ProgressHandler) throws {
        guard let gitPath = gitPath(), !gitPath.isEmpty else {
            Self.logger.error("Clone could not start: no Git is selected")
            throw failure(
                reason: NSLocalizedString(
                    "Half Dark couldn’t find a Git to clone with. Choose one in Settings, then try again.",
                    comment: "Clone failure when no Git is selected"
                ),
                underlyingError: nil
            )
        }
        let task = makeTask(gitPath: gitPath)
        let bare = request.bare
        let source = request.displaySource
        Self.logger.notice("Clone started bare=\(bare, privacy: .public) source=\(source, privacy: .private(mask: .hash))")
        let inherited = GitRepositoryEnvironment.selectorKeys.filter { ProcessInfo.processInfo.environment[$0] != nil }
        if !inherited.isEmpty {
            Self.logger.notice("Clone leaves out inherited repository variables \(inherited.joined(separator: ","), privacy: .public)")
        }
        let output = CloneOutput(deliveryQueue: deliveryQueue, progress: progress)
        do {
            try task.launch(outputChunkHandler: { output.consume($0) })
        } catch {
            output.finish()
            let taskError = error as NSError
            let reason = Self.failureReason(for: taskError, diagnostics: output.diagnostics, gitPath: gitPath)
            let status = (taskError.userInfo[PBTaskTerminationStatusKey] as? NSNumber)?.intValue ?? -1
            Self.logger.error(
                "Clone failed domain=\(taskError.domain, privacy: .public) code=\(taskError.code, privacy: .public) status=\(status, privacy: .public) reason=\(reason, privacy: .private)"
            )
            throw failure(reason: reason, underlyingError: taskError)
        }
        output.finish()
        Self.logger.notice("Clone finished")
    }

    /// Git's own last lines when it wrote any. Otherwise what happened to it:
    /// it could not start, exited with a status, or was stopped by a signal.
    static func failureReason(for error: NSError, diagnostics: [String], gitPath: String) -> String {
        let taskError = error.domain == PBTaskErrorDomain ? UInt(exactly: error.code).flatMap(PBTaskErrorCode.init(rawValue:)) : nil
        if taskError == .launchError {
            return String(
                format: NSLocalizedString(
                    "Half Dark couldn’t run Git at %@. Choose another Git in Settings, then try again.",
                    comment: "Clone failure when the selected Git could not be started; the argument is its path"
                ),
                gitPath
            )
        }
        if !diagnostics.isEmpty {
            return diagnostics.joined(separator: "\n")
        }
        switch taskError {
        case .nonZeroExitCodeError:
            let status = (error.userInfo[PBTaskTerminationStatusKey] as? NSNumber)?.intValue ?? -1
            return String(
                format: NSLocalizedString("Git exited with status %ld without explaining why.", comment: "Clone failure without Git diagnostics"),
                status
            )
        case .caughtSignalError:
            return NSLocalizedString("Git was stopped before it finished.", comment: "Clone failure when Git was killed by a signal")
        default:
            return NSLocalizedString("Git stopped without explaining why.", comment: "Clone failure without Git diagnostics")
        }
    }

    /// The task that runs the clone, or nil when no Git is selected.
    func makeTask() -> PBTask? {
        guard let gitPath = gitPath(), !gitPath.isEmpty else { return nil }
        return makeTask(gitPath: gitPath)
    }

    private func makeTask(gitPath: String) -> PBTask {
        let task = PBTask(launchPath: gitPath, arguments: request.arguments, inDirectory: request.workingDirectory.path)
        task.timeout = 0
        task.capturesStandardOutput = false
        task.additionalEnvironment = ["GIT_TERMINAL_PROMPT": "0"]
        // Global configuration, GIT_CONFIG_*, SSH and credential settings still apply.
        task.removedEnvironmentKeys = GitRepositoryEnvironment.selectorKeys
        return task
    }

    private func failure(reason: String, underlyingError: NSError?) -> NSError {
        let description = String(
            format: NSLocalizedString("Couldn’t clone %@", comment: "Clone failure title; the argument is the repository's address"),
            request.displaySource
        )
        return NSError.pb_error(
            withDescription: description,
            failureReason: reason,
            underlyingError: underlyingError,
            userInfo: [NSLocalizedRecoverySuggestionErrorKey: reason]
        ) as NSError
    }
}

/// Collects Git's output on PBTask's reader and hands progress to the main queue.
private final nonisolated class CloneOutput: Sendable {
    private struct State {
        var parser = GitCloneProgressParser()
        var lastDelivered: GitCloneProgress?
        var lastLoggedPhase: String?
    }

    private static let logger = Logger(subsystem: "com.gitx.gitx", category: "Clone")

    private let state = Mutex(State())
    private let deliveryQueue: DispatchQueue
    private let progress: RepositoryCloneOperation.ProgressHandler

    init(deliveryQueue: DispatchQueue, progress: @escaping RepositoryCloneOperation.ProgressHandler) {
        self.deliveryQueue = deliveryQueue
        self.progress = progress
    }

    var diagnostics: [String] {
        state.withLock { $0.parser.diagnostics }
    }

    func consume(_ chunk: Data) {
        deliver(state.withLock { state in latest(state.parser.consume(chunk), in: &state) })
    }

    func finish() {
        deliver(state.withLock { state in latest(state.parser.finish(), in: &state) })
    }

    /// Only the newest update of a chunk is shown, and only when it changed.
    private func latest(_ updates: [GitCloneProgress], in state: inout State) -> GitCloneProgress? {
        for update in updates {
            let phase = update.text.split(separator: ":", maxSplits: 1).first.map(String.init) ?? update.text
            guard phase != state.lastLoggedPhase else { continue }
            state.lastLoggedPhase = phase
            if let known = GitCloneProgressParser.loggablePhase(of: update.text) {
                Self.logger.info("Clone phase \(known, privacy: .public)")
            } else {
                Self.logger.info("Clone phase other text=\(update.text, privacy: .private)")
            }
        }
        guard let newest = updates.last, newest != state.lastDelivered else { return nil }
        state.lastDelivered = newest
        return newest
    }

    private func deliver(_ update: GitCloneProgress?) {
        guard let update else { return }
        let progress = progress
        deliveryQueue.async { progress(update) }
    }
}
