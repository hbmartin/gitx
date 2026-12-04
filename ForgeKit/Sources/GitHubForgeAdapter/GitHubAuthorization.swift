import ForgeKit
import Foundation

struct GitHubHTTPHeaders: Equatable, Sendable {
    private let values: [String: String]

    init(_ values: [String: String]) {
        self.values = values.sorted { $0.key < $1.key }.reduce(into: [:]) {
            $0[$1.key.lowercased()] = $1.value
        }
    }

    subscript(_ name: String) -> String? {
        values[name.lowercased()]
    }
}

public enum GitHubRESTAuthorizationFailure: Equatable, Sendable, CustomStringConvertible,
    CustomDebugStringConvertible, CustomReflectable
{
    case badCredentials
    case authorizationDenied
    case samlAuthorizationRequired(authorizeURL: URL)
    case installationConfigurationRequired(configurationURL: URL)

    public var description: String {
        switch self {
        case .badCredentials: "GitHub authorization failed: bad Credential."
        case .authorizationDenied: "GitHub authorization was denied."
        case .samlAuthorizationRequired: "GitHub organization authorization is required (URL redacted)."
        case .installationConfigurationRequired: "GitHub App repository access configuration is required (URL redacted)."
        }
    }

    public var debugDescription: String {
        description
    }

    public var customMirror: Mirror {
        Mirror(self, children: [:])
    }
}

public enum GitHubRESTAuthorizationParser {
    public static func parse(
        statusCode: Int,
        headers: [String: String],
        body: Data,
        installationConfigurationURL: URL?
    ) -> GitHubRESTAuthorizationFailure? {
        let isAuthorizationStatus = statusCode == 401 || statusCode == 403 || statusCode == 404
        guard isAuthorizationStatus || (200 ... 299).contains(statusCode) else { return nil }
        let metadata = responseMetadata(
            statusCode: statusCode,
            headers: headers,
            body: body,
            installationConfigurationURL: installationConfigurationURL
        )
        if let authorizeURL = metadata.saml?.authorizationURL {
            return .samlAuthorizationRequired(authorizeURL: authorizeURL)
        }
        if statusCode == 401 {
            return .badCredentials
        }
        if let configurationURL = metadata.installation?.configurationURL {
            return .installationConfigurationRequired(configurationURL: configurationURL)
        }
        guard isAuthorizationStatus else { return nil }
        return .authorizationDenied
    }

    static func responseMetadata(
        statusCode: Int,
        headers: [String: String],
        body: Data,
        installationConfigurationURL: URL?
    ) -> GitHubAuthorizationResponseMetadata {
        let headers = GitHubHTTPHeaders(headers)
        let messages = authorizationMessages(in: body)
        let isAuthorizationStatus = statusCode == 401 || statusCode == 403 || statusCode == 404
        let mayContainGraphQLErrors = (200 ... 299).contains(statusCode)
        guard isAuthorizationStatus || mayContainGraphQLErrors else {
            return GitHubAuthorizationResponseMetadata(saml: nil, installation: nil)
        }

        let samlBodySignal = messages.contains(where: isSAMLResponse)
        let authorizeURL = headers["x-github-sso"].flatMap { samlURL(from: $0) }
        let saml = (samlBodySignal || (isAuthorizationStatus && authorizeURL != nil))
            ? GitHubSAMLMetadata(authorizationURL: authorizeURL)
            : nil

        let installation = statusCode != 401 && messages.contains(where: isMissingInstallationResponse)
            ? GitHubInstallationMetadata(
                configurationURL: installationConfigurationURL.flatMap {
                    isInstallationConfigurationURL($0) ? $0 : nil
                }
            )
            : nil
        return GitHubAuthorizationResponseMetadata(saml: saml, installation: installation)
    }

    private static func samlURL(from header: String) -> URL? {
        let candidate = header
            .split(separator: ";")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { $0.lowercased().hasPrefix("url=") }?
            .dropFirst(4)
        guard let candidate, let url = URL(string: String(candidate)), isSAMLURL(url) else { return nil }
        return url
    }

    private static func isSAMLURL(_ url: URL) -> Bool {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return false }
        let path = components.path.split(separator: "/", omittingEmptySubsequences: true)
        return components.scheme == "https" &&
            components.host?.lowercased() == "github.com" &&
            components.user == nil &&
            components.password == nil &&
            components.port == nil &&
            path.count == 3 &&
            path[0] == "orgs" &&
            isGitHubPathIdentifier(path[1]) &&
            path[2] == "sso" &&
            components.fragment == nil
    }

    private static func isInstallationConfigurationURL(_ url: URL) -> Bool {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme == "https",
              components.host?.lowercased() == "github.com",
              components.user == nil,
              components.password == nil,
              components.port == nil,
              components.query == nil,
              components.fragment == nil
        else { return false }
        let path = components.path.split(separator: "/", omittingEmptySubsequences: true)
        if path.count == 3,
           path[0] == "settings",
           path[1] == "installations",
           UInt64(path[2]) != nil
        {
            return true
        }
        if path.count == 5,
           path[0] == "organizations",
           isGitHubPathIdentifier(path[1]),
           path[2] == "settings",
           path[3] == "installations",
           UInt64(path[4]) != nil
        {
            return true
        }
        return path.count == 4 &&
            path[0] == "apps" &&
            isGitHubAppSlug(path[1]) &&
            path[2] == "installations" &&
            path[3] == "new"
    }

    private static func authorizationMessages(in body: Data) -> [String] {
        struct Payload: Decodable {
            struct Problem: Decodable { let message: String? }

            let message: String?
            let errors: [Problem]?
        }
        guard let payload = try? JSONDecoder().decode(Payload.self, from: body) else { return [] }
        return ([payload.message] + (payload.errors ?? []).map(\.message)).compactMap { $0 }
    }

    private static func isSAMLResponse(_ rawMessage: String) -> Bool {
        let message = rawMessage.lowercased()
        return message.contains("saml") &&
            (message.contains("enforcement") ||
                message.contains("sso") ||
                message.contains("authorize") ||
                message.contains("authorization") ||
                message.contains("protected"))
    }

    private static func isMissingInstallationResponse(_ rawMessage: String) -> Bool {
        let message = rawMessage.lowercased()
        return message.contains("resource not accessible by integration") ||
            message.contains("repository is not accessible by this app") ||
            message.contains("installation not found")
    }

    private static func isGitHubPathIdentifier(_ value: Substring) -> Bool {
        guard let first = value.utf8.first,
              let last = value.utf8.last,
              first != 45,
              last != 45,
              !value.isEmpty
        else { return false }
        return value.utf8.allSatisfy {
            ($0 >= 48 && $0 <= 57) || ($0 >= 65 && $0 <= 90) || ($0 >= 97 && $0 <= 122) || $0 == 45
        }
    }

    private static func isGitHubAppSlug(_ value: Substring) -> Bool {
        isGitHubPathIdentifier(value) && value.utf8.allSatisfy {
            ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 122) || $0 == 45
        }
    }
}

struct GitHubAuthorizationResponseMetadata: Equatable, Sendable {
    let saml: GitHubSAMLMetadata?
    let installation: GitHubInstallationMetadata?
}

enum GitHubAuthorizationRecoveryPolicy {
    enum Recovery: Equatable, Sendable {
        case saml(GitHubSAMLMetadata)
        case installation(GitHubInstallationMetadata)
    }

    static func recovery(
        from response: GitHubResponseMetadata,
        credentialSource: ForgeCredentialSource
    ) -> Recovery? {
        if let saml = response.saml,
           credentialSource == .classicPersonalAccessToken || credentialSource == .commandLineBroker
        {
            return .saml(saml)
        }
        if let installation = response.installation,
           credentialSource == .forgeApplicationDeviceFlow
        {
            return .installation(installation)
        }
        return nil
    }
}

public enum GitHubThrottleDisposition: Equatable, Sendable {
    case notThrottled
    case retryAvailable
    case cooldown(until: Date)

    public var deadline: Date? {
        guard case let .cooldown(until) = self else { return nil }
        return until
    }
}

enum GitHubThrottleEvidence: Equatable, Sendable {
    case headers
    case graphQL
    case secondary
}

public struct GitHubRateLimitMetadata: Equatable, Sendable {
    public let limit: Int?
    public let remaining: Int?
    public let used: Int?
    public let resetAt: Date?
    public let retryAt: Date?
    public let resource: String?
    var observedAt: Date? = nil
    var throttleEvidence: GitHubThrottleEvidence = .headers

    public func throttleDisposition(statusCode: Int, now: Date, confirmed: Bool = false) -> GitHubThrottleDisposition {
        guard GitHubCheckedTime.isFinite(now), statusCode != 401 else { return .notThrottled }
        let quotaEvidence = remaining == 0 || retryAt != nil
        let reportedThrottle = confirmed || throttleEvidence != .headers || statusCode == 429 || statusCode == 403 && quotaEvidence
        let successfulQuotaResponse = (200 ... 299).contains(statusCode) && quotaEvidence
        guard reportedThrottle || successfulQuotaResponse else { return .notThrottled }
        // An explicit Retry-After also covers an immediate retry. A GraphQL
        // reset is a fallback when the provider hasn't identified a secondary throttle.
        let useReset = remaining == 0 || throttleEvidence == .graphQL && retryAt == nil
        if let deadline = [retryAt, useReset ? resetAt : nil].compactMap({ $0 })
            .filter(GitHubCheckedTime.isFinite).max()
        {
            if deadline > now {
                return .cooldown(until: deadline)
            }
            return reportedThrottle ? .retryAvailable : .notThrottled
        }
        guard reportedThrottle else { return .notThrottled }
        let fallback = GitHubCheckedTime.adding(60, to: observedAt ?? now)
        guard let fallback, fallback > now else { return .retryAvailable }
        return .cooldown(until: fallback)
    }

    public func cooldownDeadline(statusCode: Int, now: Date, confirmed: Bool = false) -> Date? {
        if let deadline = throttleDisposition(statusCode: statusCode, now: now, confirmed: confirmed).deadline {
            return deadline
        }
        // Quota metadata governs the next request independently of this response's outcome.
        guard statusCode != 401, remaining == 0, GitHubCheckedTime.isFinite(now),
              let resetAt, GitHubCheckedTime.isFinite(resetAt), resetAt > now
        else { return nil }
        return resetAt
    }

    public func credentialCooldown(
        statusCode: Int,
        credential: ForgeCredentialReference,
        now: Date
    ) -> ForgeCredentialCooldown? {
        guard let deadline = cooldownDeadline(statusCode: statusCode, now: now) else { return nil }
        return ForgeCredentialCooldown(credential: credential, deadline: deadline)
    }
}

public enum GitHubRateLimitParser {
    public static func parse(
        statusCode: Int,
        headers values: [String: String],
        receivedAt: Date,
        body: Data = Data()
    ) -> GitHubRateLimitMetadata {
        let headers = GitHubHTTPHeaders(values)
        let limit = nonnegativeInteger(headers["x-ratelimit-limit"])
        let remaining = nonnegativeInteger(headers["x-ratelimit-remaining"])
        let used = nonnegativeInteger(headers["x-ratelimit-used"])
        let resetAt = epochDate(headers["x-ratelimit-reset"])
        let retryAt = retryDate(headers["retry-after"], receivedAt: receivedAt)
        let resource = safeResource(headers["x-ratelimit-resource"])
        return GitHubRateLimitMetadata(
            limit: limit,
            remaining: remaining.flatMap { value in
                guard let limit else { return value }
                return value <= limit ? value : nil
            },
            used: used.flatMap { value in
                guard let limit else { return value }
                return value <= limit ? value : nil
            },
            resetAt: resetAt,
            retryAt: retryAt,
            resource: resource,
            observedAt: receivedAt,
            throttleEvidence: (statusCode == 403 || statusCode == 429) && GitHubSecondaryRateLimitEvidence.detect(in: body) ? .secondary : .headers
        )
    }

    private static func nonnegativeInteger(_ value: String?) -> Int? {
        guard let value, let parsed = Int(value), parsed >= 0 else { return nil }
        return parsed
    }

    private static func epochDate(_ value: String?) -> Date? {
        guard let value, let seconds = TimeInterval(value), seconds.isFinite, seconds >= 0 else { return nil }
        let date = Date(timeIntervalSince1970: seconds)
        return GitHubCheckedTime.isFinite(date) ? date : nil
    }

    private static func retryDate(_ value: String?, receivedAt: Date) -> Date? {
        guard let value else { return nil }
        if let seconds = TimeInterval(value), seconds.isFinite, seconds >= 0 {
            return GitHubCheckedTime.adding(seconds, to: receivedAt)
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE',' dd MMM yyyy HH':'mm':'ss z"
        guard let date = formatter.date(from: value), GitHubCheckedTime.isFinite(date) else { return nil }
        return date
    }

    private static func safeResource(_ value: String?) -> String? {
        guard let value,
              !value.isEmpty,
              value.utf8.allSatisfy({
                  ($0 >= 48 && $0 <= 57) || ($0 >= 65 && $0 <= 90) || ($0 >= 97 && $0 <= 122) || $0 == 45 || $0 == 95
              })
        else { return nil }
        return value
    }
}

public enum GitHubPermissionAccess: String, CaseIterable, Hashable, Sendable {
    case none
    case read
    case write
    case admin

    var forgeAuthority: ForgePermissionAuthority {
        switch self {
        case .none: .known(.unavailable)
        case .read: .known(.read)
        case .write, .admin: .known(.write)
        }
    }
}

public struct GitHubPermissionSnapshot: Equatable, Sendable {
    public let permissions: [String: GitHubPermissionAccess]
    public let isComplete: Bool
}

public struct GitHubAppPermissionRequest: Equatable, Sendable {
    public let permissions: [String: GitHubPermissionAccess]

    fileprivate init(permissions: [String: GitHubPermissionAccess]) {
        self.permissions = permissions
    }
}

public enum GitHubCredentialAuthority: Equatable, Sendable {
    case appUserToken(
        credential: ForgeCredentialReference,
        repository: ForgeRepositoryIdentity,
        permissions: GitHubPermissionSnapshot
    )
    case classicPersonalAccessToken(
        credential: ForgeCredentialReference,
        repository: ForgeRepositoryIdentity,
        scopes: Set<String>,
        repositoryIsPublic: Bool
    )
    case fineGrainedPersonalAccessToken(
        credential: ForgeCredentialReference,
        repository: ForgeRepositoryIdentity,
        permissions: GitHubPermissionSnapshot
    )
    case commandLineBroker(
        credential: ForgeCredentialReference,
        repository: ForgeRepositoryIdentity,
        scopes: Set<String>,
        repositoryIsPublic: Bool
    )
}

public enum GitHubCapabilityMapper {
    private struct AuthorityBinding {
        let credential: ForgeCredentialReference
        let repository: ForgeRepositoryIdentity
        let source: ForgeCredentialSource
    }

    public static let milestone3AppPermissionRequest = GitHubAppPermissionRequest(
        permissions: [
            "metadata": .read,
            "contents": .write,
            "pull_requests": .write,
            "issues": .write,
            "checks": .read,
            "statuses": .read,
        ]
    )

    /// The permission ADR 0015 adds to the GitHub App registration so GitX can inspect workflow runs.
    public static let actionsInspectionAppPermissionRequest = GitHubAppPermissionRequest(
        permissions: ["actions": .read]
    )

    public static func permissionEvidence(
        credentialMetadata: ForgeCredentialMetadata,
        repository: ForgeRepositoryIdentity,
        authority: GitHubCredentialAuthority,
        freshness: ForgeAuthorizationEvidenceFreshness = .current
    ) throws -> ForgePermissionEvidence {
        try validate(credential: credentialMetadata.reference, repository: repository)
        let binding = binding(for: authority)
        guard binding.credential == credentialMetadata.reference,
              binding.repository == repository,
              binding.source == credentialMetadata.source
        else {
            throw GitHubAuthenticationError.mismatchedCredentialAuthority
        }
        return try ForgePermissionEvidence(
            credential: credentialMetadata.reference,
            repository: repository,
            freshness: freshness,
            grants: ForgeRepositoryPermission.allCases.map {
                ForgePermissionGrant(permission: $0, authority: permission($0, from: authority))
            }
        )
    }

    public static func repositoryAccessEvidence(
        credential: ForgeCredentialReference,
        repository: ForgeRepositoryIdentity,
        viewerPermission: String?,
        failure: GitHubRESTAuthorizationFailure? = nil,
        freshness: ForgeAuthorizationEvidenceFreshness = .current
    ) throws -> ForgeRepositoryAccessEvidence {
        try validate(credential: credential, repository: repository)
        let status: ForgeRepositoryAccessStatus
        switch failure {
        case .samlAuthorizationRequired:
            status = .samlAuthorizationRequired
        case .installationConfigurationRequired:
            status = .installationConfigurationRequired
        case .badCredentials, .authorizationDenied:
            status = .denied
        case .none:
            status = viewerPermission == nil ? .unknown : .granted
        }
        return ForgeRepositoryAccessEvidence(
            credential: credential,
            repository: repository,
            freshness: freshness,
            status: status,
            role: role(from: viewerPermission)
        )
    }

    public static func role(from viewerPermission: String?) -> ForgeRepositoryRoleEvidence {
        switch viewerPermission?.uppercased() {
        case "NONE": .known(.none)
        case "READ": .known(.read)
        case "TRIAGE": .known(.triage)
        case "WRITE": .known(.write)
        case "MAINTAIN": .known(.maintain)
        case "ADMIN": .known(.admin)
        default: .unknown
        }
    }

    private static func validate(
        credential: ForgeCredentialReference,
        repository: ForgeRepositoryIdentity
    ) throws {
        guard credential.accountID.forge.kind == .github,
              repository.forge.kind == .github,
              credential.accountID.forge == repository.forge,
              repository.forge.origin.host == "github.com",
              repository.forge.origin.port == nil
        else {
            throw GitHubAuthenticationError.nonGitHubIdentity
        }
    }

    private static func binding(for authority: GitHubCredentialAuthority) -> AuthorityBinding {
        switch authority {
        case let .appUserToken(credential, repository, _):
            AuthorityBinding(
                credential: credential,
                repository: repository,
                source: .forgeApplicationDeviceFlow
            )
        case let .classicPersonalAccessToken(credential, repository, _, _):
            AuthorityBinding(
                credential: credential,
                repository: repository,
                source: .classicPersonalAccessToken
            )
        case let .fineGrainedPersonalAccessToken(credential, repository, _):
            AuthorityBinding(
                credential: credential,
                repository: repository,
                source: .fineGrainedPersonalAccessToken
            )
        case let .commandLineBroker(credential, repository, _, _):
            AuthorityBinding(
                credential: credential,
                repository: repository,
                source: .commandLineBroker
            )
        }
    }

    private static func permission(
        _ forgePermission: ForgeRepositoryPermission,
        from authority: GitHubCredentialAuthority
    ) -> ForgePermissionAuthority {
        switch authority {
        case let .appUserToken(_, _, snapshot), let .fineGrainedPersonalAccessToken(_, _, snapshot):
            return permission(forgePermission, from: snapshot)
        case let .classicPersonalAccessToken(_, _, scopes, repositoryIsPublic),
             let .commandLineBroker(_, _, scopes, repositoryIsPublic):
            return classicAuthority(permission: forgePermission, scopes: scopes, repositoryIsPublic: repositoryIsPublic)
        }
    }

    private static func permission(
        _ permission: ForgeRepositoryPermission,
        from snapshot: GitHubPermissionSnapshot
    ) -> ForgePermissionAuthority {
        let key: String
        switch permission {
        case .metadata: key = "metadata"
        case .contents: key = "contents"
        case .pullRequests: key = "pull_requests"
        case .issues: key = "issues"
        case .checks: key = "checks"
        case .commitStatuses: key = "statuses"
        case .actions: key = "actions"
        }
        if let access = snapshot.permissions[key] {
            return access.forgeAuthority
        }
        return snapshot.isComplete ? .known(.unavailable) : .unknown
    }

    /// The authority a classic personal access token's or the GitHub CLI's OAuth scopes give for one permission.
    /// Scopes do not name every permission, so anything they cannot establish is unknown, except that every
    /// credential can read a public repository.
    public static func classicAuthority(
        permission: ForgeRepositoryPermission,
        scopes originalScopes: Set<String>,
        repositoryIsPublic: Bool
    ) -> ForgePermissionAuthority {
        let scopes = Set(originalScopes.map { $0.lowercased() })
        let fullRepositoryAuthority = scopes.contains("repo") || (repositoryIsPublic && scopes.contains("public_repo"))
        if fullRepositoryAuthority {
            switch permission {
            case .metadata: return .known(.read)
            case .contents, .pullRequests, .issues: return .known(.write)
            case .checks: return .known(.read)
            case .commitStatuses: return .known(.write)
            case .actions: return .known(.read)
            }
        }
        if permission == .commitStatuses, scopes.contains("repo:status") {
            return .known(.write)
        }
        if repositoryIsPublic {
            return .known(.read)
        }
        return .unknown
    }
}
