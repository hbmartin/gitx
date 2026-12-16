import Foundation

// SwiftLint analyze misclassifies this import; Logger requires it at compile time.
// swiftlint:disable:next unused_import
import OSLog

nonisolated enum CommitSignatureStatus: String, Sendable {
    case unsigned = "N"
    case verified = "G"
    case untrusted = "U"
    case invalid = "B"
    case expired = "X"
    case expiredKey = "Y"
    case revokedKey = "R"
    case unavailable = "E"

    var title: String {
        switch self {
        case .unsigned: String(localized: "Unsigned")
        case .verified: String(localized: "Verified")
        case .untrusted: String(localized: "Untrusted")
        case .invalid: String(localized: "Invalid")
        case .expired: String(localized: "Expired")
        case .expiredKey: String(localized: "Key expired")
        case .revokedKey: String(localized: "Key revoked")
        case .unavailable: String(localized: "Cannot verify")
        }
    }
}

nonisolated struct CommitSignatureResult: Equatable, Sendable {
    let status: CommitSignatureStatus
    var signer: String? = nil
    var key: String? = nil
    var missingSSHTrust = false

    var details: String {
        switch status {
        case .unsigned: return String(localized: "This commit has no signature.")
        case .untrusted: return String(localized: "The signature is valid. Git marks its signing key as untrusted.")
        case .unavailable:
            if missingSSHTrust {
                return String(localized: "Configure an absolute SSH allowed-signers file in your user or system Git settings.")
            }
            return String(localized: "Git could not verify this signature. The key or verifier may be unavailable.")
        default: return status.title
        }
    }
}

nonisolated enum CommitSignatureFormat: String, CaseIterable, Sendable {
    case openpgp, ssh, x509

    var program: String {
        switch self {
        case .openpgp: "gpg"
        case .ssh: "ssh-keygen"
        case .x509: "gpgsm"
        }
    }
}

nonisolated struct CommitSignatureConfiguration: Sendable {
    private static let scopes = ["system", "global"]
    private static let trustLevels = ["undefined", "never", "marginal", "fully", "ultimate"]
    private var values: [String: String] = [:]

    init?(gitOutput: Data) {
        let fields = gitOutput.split(separator: 0, omittingEmptySubsequences: false)
        guard fields.last?.isEmpty == true, fields.count % 2 == 1 else { return nil }
        for index in stride(from: 0, to: fields.count - 1, by: 2) {
            guard let scope = String(data: fields[index], encoding: .utf8) else { return nil }
            guard Self.scopes.contains(scope) else { continue }
            guard let separator = fields[index + 1].firstIndex(of: 10),
                  let key = String(data: fields[index + 1].prefix(upTo: separator), encoding: .utf8),
                  let value = String(data: fields[index + 1].suffix(from: separator + 1), encoding: .utf8)
            else { return nil }
            values[key == "gpg.program" ? "gpg.openpgp.program" : key] = value
        }
    }

    func canTrust(level: String) -> Bool {
        let minimum = values["gpg.mintrustlevel"]?.lowercased() ?? "undefined"
        guard let trustIndex = Self.trustLevels.firstIndex(of: level),
              let minimumIndex = Self.trustLevels.firstIndex(of: minimum)
        else { return false }
        return trustIndex >= max(2, minimumIndex)
    }

    func allowedSigners(home: String?) -> String? {
        regularFile(values["gpg.ssh.allowedsignersfile"], home: home)
    }

    func arguments(for format: CommitSignatureFormat, environment: [String: String]) -> [String]? {
        let home = environment["HOME"]
        let programs = Dictionary(uniqueKeysWithValues: CommitSignatureFormat.allCases.compactMap { format -> (CommitSignatureFormat, String)? in
            let name = values["gpg.\(format.rawValue).program"] ?? format.program
            return executable(name, environment: environment).map { (format, $0) }
        })
        guard programs[format] != nil else { return nil }
        let sshRevocation = values["gpg.ssh.revocationfile"]
        let revocations = regularFile(sshRevocation, home: home)
        if format == .ssh, sshRevocation != nil, revocations == nil {
            return nil
        }

        let openpgp = programs[.openpgp] ?? "/usr/bin/false"
        let ssh = programs[.ssh] ?? "/usr/bin/false"
        let x509 = programs[.x509] ?? "/usr/bin/false"
        return [
            "-c", "gpg.format=\(format.rawValue)",
            "-c", "gpg.minTrustLevel=undefined",
            "-c", "gpg.program=\(openpgp)",
            "-c", "gpg.openpgp.program=\(openpgp)",
            "-c", "gpg.ssh.program=\(ssh)",
            "-c", "gpg.x509.program=\(x509)",
            "-c", "gpg.ssh.allowedSignersFile=\(allowedSigners(home: home) ?? "/dev/null")",
            "-c", "gpg.ssh.revocationFile=\(revocations ?? "/dev/null")",
        ]
    }

    private func absolutePath(_ name: String, home: String?) -> String? {
        if name.hasPrefix("/") {
            return name
        }
        if let home, home.hasPrefix("/"), name.hasPrefix("~/") {
            return home + "/" + name.dropFirst(2)
        }
        return nil
    }

    private func executable(_ name: String, environment: [String: String]) -> String? {
        let candidates: [String]
        if let absolute = absolutePath(name, home: environment["HOME"]) {
            candidates = [absolute]
        } else {
            guard !name.isEmpty, !name.contains("/") else { return nil }
            let path = environment["PATH"] ?? "/usr/bin:/bin"
            candidates = path.split(separator: ":").filter { $0.hasPrefix("/") }.map { "\($0)/\(name)" }
        }
        return candidates.first(where: FileManager.default.isExecutableFile(atPath:))
    }

    private func regularFile(_ value: String?, home: String?) -> String? {
        guard let value, let path = absolutePath(value, home: home) else { return nil }
        let url = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        guard (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else { return nil }
        return url.path
    }
}

nonisolated struct CommitSignatureReader: Sendable {
    static let batchLimit = 16
    private static let maximumCommitSize = 1_048_576
    private static let logger = Logger(subsystem: "com.gitx.gitx", category: "CommitSignature")
    private let context: PBTaskExecutionContext

    init(context: PBTaskExecutionContext) {
        self.context = context
    }

    static func isObjectID(_ value: String) -> Bool {
        let bytes = value.utf8
        return (bytes.count == 40 || bytes.count == 64) && bytes.allSatisfy { (48 ... 57).contains($0) || (97 ... 102).contains($0) }
    }

    func read(_ ids: [String], cancelled: @Sendable () -> Bool) -> [String: CommitSignatureResult] {
        let requested = Array(ids.prefix(Self.batchLimit)).filter(Self.isObjectID)
        guard !requested.isEmpty, !cancelled() else { return [:] }
        var results = Dictionary(requested.map { ($0, CommitSignatureResult(status: .unavailable)) }, uniquingKeysWith: { first, _ in first })
        let sizes = sizedCommits(requested, cancelled: cancelled)
        guard !sizes.isEmpty,
              let contents = catFiles("--batch", ids: sizes.keys.sorted(), cancelled: cancelled)
        else { return results }
        let objects = Self.objects(contents, sizes: sizes)
        var signed: [(String, CommitSignatureFormat)] = []
        for (id, bytes) in objects {
            switch Self.signatureHeader(bytes, id: id) {
            case .unsigned: results[id] = CommitSignatureResult(status: .unsigned)
            case let .signed(format): signed.append((id, format))
            case .unsupported: break
            }
        }
        guard !signed.isEmpty, !cancelled(), let configuration = readConfiguration() else { return results }

        for id in requested {
            if cancelled() {
                break
            }
            guard let format = signed.first(where: { $0.0 == id })?.1 else { continue }
            results[id] = verify(id, format: format, configuration: configuration)
        }
        Self.logger.debug("Loaded status for \(results.count) commits, \(signed.count) with supported signature headers")
        return results
    }

    private func readConfiguration() -> CommitSignatureConfiguration? {
        let names = #"^gpg\.(program|(openpgp|ssh|x509)\.program|mintrustlevel|ssh\.(allowedsignersfile|revocationfile))$"#
        guard let data = git(["config", "--show-scope", "--null", "--get-regexp", names], allowsNoMatches: true).data else { return nil }
        return CommitSignatureConfiguration(gitOutput: data)
    }

    private func verify(_ id: String, format: CommitSignatureFormat, configuration: CommitSignatureConfiguration) -> CommitSignatureResult {
        if format == .ssh, configuration.allowedSigners(home: context.environment["HOME"]) == nil {
            return CommitSignatureResult(status: .unavailable, missingSSHTrust: true)
        }
        guard let options = configuration.arguments(for: format, environment: context.environment),
              let bytes = git(options + [
                  "log", "--no-walk=unsorted", "--no-patch", "--no-show-signature", "--no-notes", "--no-decorate",
                  "--no-color", "--no-follow", "--no-use-mailmap", "-z", "--format=%H%x00%G?%x00%GS%x00%GF%x00%GK%x00%GT", id, "--",
              ]).data,
              let result = Self.parseVerification(bytes, id: id, configuration: configuration)
        else { return CommitSignatureResult(status: .unavailable) }
        return result
    }

    static func parseVerification(_ bytes: Data, id: String, configuration: CommitSignatureConfiguration) -> CommitSignatureResult? {
        let fields = bytes.split(separator: 0, omittingEmptySubsequences: false)
        guard fields.count == 7, fields.last?.isEmpty == true,
              fields[0].elementsEqual(id.utf8),
              let status = CommitSignatureStatus(rawValue: String(decoding: fields[1], as: UTF8.self))
        else { return nil }
        if status == .unsigned {
            return CommitSignatureResult(status: .unavailable)
        }
        let trust = String(decoding: fields[5], as: UTF8.self).lowercased()
        let presented = status == .verified && !configuration.canTrust(level: trust) ? .untrusted : status
        return CommitSignatureResult(
            status: presented,
            signer: displayField(fields[2]),
            key: displayField(fields[3]) ?? displayField(fields[4])
        )
    }

    private static func displayField(_ field: Data) -> String? {
        let excluded = CharacterSet.controlCharacters.union(.illegalCharacters)
        let value = String(decoding: field.prefix(512), as: UTF8.self).components(separatedBy: excluded)
            .joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    private enum Header {
        case unsigned
        case signed(CommitSignatureFormat)
        case unsupported
    }

    private static func signatureHeader(_ bytes: Data, id: String) -> Header {
        // A dual-format object may carry two signatures. Git verifies the
        // header for the repository's native object format.
        let prefix = (id.utf8.count == 64 ? "gpgsig-sha256 " : "gpgsig ").utf8
        var hasAlternateSignature = false
        for line in bytes.split(separator: 10, omittingEmptySubsequences: false) {
            if line.isEmpty {
                return hasAlternateSignature ? .unsupported : .unsigned
            }
            if line.starts(with: prefix) {
                switch String(decoding: line.dropFirst(prefix.count), as: UTF8.self) {
                case "-----BEGIN SSH SIGNATURE-----": return .signed(.ssh)
                case "-----BEGIN PGP SIGNATURE-----", "-----BEGIN PGP MESSAGE-----": return .signed(.openpgp)
                case "-----BEGIN SIGNED MESSAGE-----": return .signed(.x509)
                default: return .unsupported
                }
            }
            if line.starts(with: "gpgsig ".utf8) || line.starts(with: "gpgsig-sha256 ".utf8) {
                hasAlternateSignature = true
            }
        }
        return .unsupported
    }

    private func objectInput(_ ids: [String]) -> Data {
        Data((ids.joined(separator: "\n") + "\n").utf8)
    }

    private func sizedCommits(_ ids: [String], cancelled: @Sendable () -> Bool) -> [String: Int] {
        let requested = Set(ids)
        guard let data = catFiles("--batch-check", ids: ids, cancelled: cancelled) else { return [:] }
        var sizes: [String: Int] = [:]
        for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
            let fields = line.split(separator: " ")
            guard fields.count == 3, fields[1] == "commit", let size = Int(fields[2]),
                  (1 ... Self.maximumCommitSize).contains(size), requested.contains(String(fields[0]))
            else { continue }
            sizes[String(fields[0])] = size
        }
        return sizes
    }

    private static func objects(_ data: Data, sizes: [String: Int]) -> [String: Data] {
        var objects: [String: Data] = [:]
        var offset = data.startIndex
        while offset < data.endIndex, let newline = data[offset...].firstIndex(of: 10) {
            let fields = String(decoding: data[offset ..< newline], as: UTF8.self).split(separator: " ")
            if fields.count == 2, fields[1] == "missing", sizes[String(fields[0])] != nil {
                offset = newline + 1
                continue
            }
            guard fields.count == 3, fields[1] == "commit", let size = Int(fields[2]), sizes[String(fields[0])] == size,
                  let end = data.index(newline + 1, offsetBy: size, limitedBy: data.endIndex),
                  end < data.endIndex, data[end] == 10
            else { break }
            objects[String(fields[0])] = data[(newline + 1) ..< end]
            offset = end + 1
        }
        return objects
    }

    private func catFiles(_ option: String, ids: [String], cancelled: @Sendable () -> Bool) -> Data? {
        guard !cancelled() else { return nil }
        let arguments = ["cat-file", option]
        let batch = git(arguments, input: objectInput(ids))
        guard case .exitedUnsuccessfully = batch, ids.count > 1 else { return batch.data }

        // Older Git can abort the whole batch when a promised object is absent.
        // Retry each object once to retain records already on disk.
        var recovered = Data()
        for id in ids {
            guard !cancelled() else { return nil }
            switch git(arguments, input: objectInput([id])) {
            case let .output(data): recovered.append(data)
            case .exitedUnsuccessfully: continue
            case .unavailable: return nil
            }
        }
        return recovered
    }

    private enum GitResult {
        case output(Data)
        case exitedUnsuccessfully
        case unavailable

        var data: Data? {
            guard case let .output(data) = self else { return nil }
            return data
        }
    }

    private func git(_ arguments: [String], input: Data? = nil, allowsNoMatches: Bool = false) -> GitResult {
        let task = PBTask(
            launchPath: context.launchPath,
            arguments: context.arguments + ["--no-replace-objects"] + arguments,
            inDirectory: context.workingDirectory
        )
        task.additionalEnvironment = context.environment.merging(
            // Git before 2.45 ignores GIT_NO_LAZY_FETCH. Deny every transport
            // even if the caller or repository normally permits one.
            ["GIT_NO_LAZY_FETCH": "1", "GIT_ALLOW_PROTOCOL": "", "GIT_TERMINAL_PROMPT": "0", "GIT_OPTIONAL_LOCKS": "0", "LC_ALL": "C"],
            uniquingKeysWith: { _, value in value }
        )
        task.separatesStandardError = true
        task.standardInputData = input
        task.timeout = 5
        do {
            try task.launch()
            return task.standardOutputTruncated ? .unavailable : .output(task.standardOutputData)
        } catch let error as NSError {
            if error.domain == PBTaskErrorDomain, error.code == Int(PBTaskErrorCode.nonZeroExitCodeError.rawValue) {
                if allowsNoMatches, (error.userInfo[PBTaskTerminationStatusKey] as? Int) == 1,
                   task.standardOutputData.isEmpty, task.standardErrorData.isEmpty
                {
                    return .output(Data())
                }
                if !task.standardOutputTruncated {
                    return .exitedUnsuccessfully
                }
            }
            Self.logger.debug("Commit signature Git read failed code=\(error.code)")
            return .unavailable
        }
    }
}
