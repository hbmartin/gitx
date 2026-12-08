import ForgeKit
import Foundation
import OSLog // swiftlint:disable:this unused_import

// MARK: - Provider-neutral mutation seam

nonisolated enum RepositoryPushEvent: Hashable, Sendable {
    case began(createPullRequestSelected: Bool)
    case succeeded
    case failed
    case cancelled

    var isTerminal: Bool {
        switch self {
        case .began: false
        case .succeeded, .failed, .cancelled: true
        }
    }
}

nonisolated enum RepositoryPostPushBrowserSuggestionPolicy {
    static func shouldOpen(
        nativeCreationWasAvailable: Bool,
        explicitlySuppressed: Bool
    ) -> Bool {
        !nativeCreationWasAvailable && !explicitlySuppressed
    }
}

nonisolated struct RepositoryPullRequestPushOption {
    let preparation: RepositoryPullRequestCreationPreparation
    let intent: ForgePushPullRequestIntent
    let initiallySelected: Bool

    init(
        preparation: RepositoryPullRequestCreationPreparation,
        initialForm: ForgePullRequestCreationForm,
        initiallySelected: Bool
    ) throws {
        self.preparation = preparation
        intent = try ForgePushPullRequestIntent(
            form: initialForm,
            draftIdentity: RepositoryPullRequestDraftPolicy.identity(preparation: preparation)
        )
        self.initiallySelected = initiallySelected
    }
}

@MainActor
final class RepositoryPullRequestPushOffer {
    let initiallySelected: Bool
    private(set) var presentation: ForgeMutationControlPresentation
    var onPresentationChange: ((ForgeMutationControlPresentation) -> Void)? {
        didSet { onPresentationChange?(presentation) }
    }

    init(
        initiallySelected: Bool,
        presentation: ForgeMutationControlPresentation = .checking(
            action: "create a Pull Request after pushing"
        )
    ) {
        self.initiallySelected = initiallySelected
        self.presentation = presentation
    }

    func update(_ presentation: ForgeMutationControlPresentation) {
        self.presentation = presentation
        onPresentationChange?(presentation)
    }
}

@MainActor
protocol RepositoryRemoteActionCoordinating: AnyObject {
    func performPush(
        branch: PBGitRef?,
        remote: PBGitRef?,
        requiresConfirmation: Bool,
        pullRequestOption: RepositoryPullRequestPushOption?,
        pullRequestOffer: RepositoryPullRequestPushOffer?,
        suppressesPostPushBrowserSuggestion: Bool,
        completion: ((RepositoryPushEvent) -> Void)?
    )
}

nonisolated enum RepositoryPushProgressStartPolicy {
    static func rejectedEvents(createPullRequestSelected: Bool) -> [RepositoryPushEvent] {
        [
            .began(createPullRequestSelected: createPullRequestSelected),
            .failed,
        ]
    }

    static func terminalEvent(didStart: Bool) -> RepositoryPushEvent? {
        didStart ? nil : .failed
    }
}

nonisolated enum WindowDialogPresentationPolicy {
    static func cancelWithoutPresentation(onCancel: (() -> Void)?) -> Bool {
        onCancel?()
        return false
    }
}

nonisolated enum RepositoryPullRequestPushRemotePolicy {
    static func effectiveRemoteName(
        requestedRemoteName: String?,
        branchPushRemoteName: String?,
        defaultPushRemoteName: String?,
        trackingRemoteName: String?,
        boundRemoteName: String
    ) -> String? {
        if let requestedRemoteName, !requestedRemoteName.isEmpty {
            return requestedRemoteName
        }
        if let branchPushRemoteName, !branchPushRemoteName.isEmpty {
            return branchPushRemoteName
        }
        if let defaultPushRemoteName, !defaultPushRemoteName.isEmpty {
            return defaultPushRemoteName
        }
        if let trackingRemoteName, !trackingRemoteName.isEmpty {
            return trackingRemoteName
        }
        return boundRemoteName.isEmpty ? nil : boundRemoteName
    }

    static func pushURLArguments(remoteName: String) -> [String] {
        ["remote", "get-url", "--push", "--all", remoteName]
    }

    static func pushRepository(rawURLs: String) -> ForgeRepositoryIdentity? {
        let urls = rawURLs
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !urls.isEmpty else { return nil }

        let repositories = urls.compactMap { rawURL in
            try? ForgeRemoteParser.parse(rawURL).repository
        }
        guard repositories.count == urls.count,
              let repository = repositories.first,
              repositories.dropFirst().allSatisfy({ $0 == repository })
        else { return nil }
        return repository
    }
}

/// Exact local and Forge state needed to present the Create Pull Request flow.
/// The concrete GitHub adapter remains behind `RepositoryPullRequestMutationServing`.
nonisolated struct RepositoryPullRequestCreationPreparation: Hashable, Sendable {
    let accountID: ForgeAccountID
    let repository: ForgeRepositoryIdentity
    let base: ForgeBranchReference
    let head: ForgeBranchReference
    let branchAlreadyPushed: Bool
    let templates: [ForgePullRequestTemplate]
    let commitsOldestFirst: [ForgePullRequestCommitSummary]

    init(
        accountID: ForgeAccountID,
        repository: ForgeRepositoryIdentity,
        base: ForgeBranchReference,
        head: ForgeBranchReference,
        branchAlreadyPushed: Bool,
        templates: [ForgePullRequestTemplate] = [],
        commitsOldestFirst: [ForgePullRequestCommitSummary] = []
    ) throws {
        guard accountID.forge == repository.forge,
              base.repository == repository,
              head.repository.forge == repository.forge
        else {
            throw ForgePullRequestWorkflowError.mismatchedRepository
        }
        self.accountID = accountID
        self.repository = repository
        self.base = base
        self.head = head
        self.branchAlreadyPushed = branchAlreadyPushed
        self.templates = templates
        self.commitsOldestFirst = commitsOldestFirst
    }

    func initialForms() throws -> RepositoryPullRequestInitialForms {
        let selection = try ForgePullRequestInitialContentPolicy.selectTemplate(templates)
        switch selection {
        case .none:
            return try RepositoryPullRequestInitialForms(
                forms: [form(template: nil)],
                selectedTemplateIndex: nil
            )
        case let .selected(template):
            return try RepositoryPullRequestInitialForms(
                forms: [form(template: template)],
                selectedTemplateIndex: 0
            )
        case let .requiresChoice(templates):
            return try RepositoryPullRequestInitialForms(
                forms: templates.map { try form(template: $0) },
                selectedTemplateIndex: 0,
                templateNames: templates.map(\.displayName)
            )
        }
    }

    private func form(template: ForgePullRequestTemplate?) throws -> ForgePullRequestCreationForm {
        let content = ForgePullRequestInitialContentPolicy.content(
            branch: head.name,
            commitsOldestFirst: commitsOldestFirst,
            template: template
        )
        return try ForgePullRequestCreationForm(
            repository: repository,
            base: base,
            head: head,
            title: content.title,
            bodyMarkdown: content.bodyMarkdown,
            isDraft: false
        )
    }
}

nonisolated struct RepositoryPullRequestInitialForms: Hashable, Sendable {
    let forms: [ForgePullRequestCreationForm]
    let selectedTemplateIndex: Int?
    let templateNames: [String]

    init(
        forms: [ForgePullRequestCreationForm],
        selectedTemplateIndex: Int?,
        templateNames: [String] = []
    ) {
        precondition(!forms.isEmpty)
        precondition(templateNames.isEmpty || templateNames.count == forms.count)
        self.forms = forms
        self.selectedTemplateIndex = selectedTemplateIndex
        self.templateNames = templateNames
    }
}

nonisolated enum RepositoryPullRequestCreationOutcome: Hashable, Sendable {
    case created(ForgeDestination)
    case existing(ForgeDestination)
}

nonisolated struct RepositoryPullRequestEditOutcome: Hashable, Sendable {
    let snapshot: ForgePullRequestEditableSnapshot
    let destination: ForgeDestination
}

/// Exact local and Forge identity captured by one background preparation. A
/// cache hit is valid only while every value still describes the push the user
/// is about to perform.
nonisolated struct RepositoryPullRequestPreparationCacheKey: Hashable, Sendable {
    let binding: ForgeRepositoryBinding
    let preferredAccount: ForgeAccountID
    let branch: ForgeRefName
    let localHead: ForgeCommitID
    let effectiveRemoteName: String
    let effectiveRemoteRepository: ForgeRepositoryIdentity

    init?(
        binding: ForgeRepositoryBinding,
        branch: ForgeRefName,
        localHead: ForgeCommitID,
        effectiveRemoteName: String,
        effectiveRemoteRepository: ForgeRepositoryIdentity
    ) {
        guard let preferredAccount = binding.preferredAccount,
              preferredAccount.forge == binding.primaryRepository.forge,
              !effectiveRemoteName.isEmpty,
              effectiveRemoteRepository.forge == binding.primaryRepository.forge
        else { return nil }
        self.binding = binding
        self.preferredAccount = preferredAccount
        self.branch = branch
        self.localHead = localHead
        self.effectiveRemoteName = effectiveRemoteName
        self.effectiveRemoteRepository = effectiveRemoteRepository
    }
}

nonisolated struct RepositoryPullRequestPreparationCache: Hashable, Sendable {
    let key: RepositoryPullRequestPreparationCacheKey
    let preparation: RepositoryPullRequestCreationPreparation
    let initialForm: ForgePullRequestCreationForm
    let expiresAt: Date

    func isExact(
        for currentKey: RepositoryPullRequestPreparationCacheKey,
        now: Date
    ) -> Bool {
        key == currentKey &&
            now < expiresAt &&
            preparation.accountID == key.preferredAccount &&
            preparation.repository == key.binding.primaryRepository &&
            preparation.head.name == key.branch &&
            preparation.head.commit == key.localHead &&
            preparation.head.repository == key.effectiveRemoteRepository &&
            initialForm.repository == preparation.repository &&
            initialForm.base == preparation.base &&
            initialForm.head == preparation.head
    }
}

/// Loads one exact ordinary-push preparation without owning controller state.
/// Cancellation checks after both dependency awaits reject late results from
/// providers or draft stores that do not cooperate with task cancellation.
nonisolated struct RepositoryPullRequestPreparationCacheLoader: Sendable {
    func load(
        key: RepositoryPullRequestPreparationCacheKey,
        service: any RepositoryPullRequestMutationServing,
        drafts: any RepositoryPullRequestDraftPersisting,
        expiresAfter lifetime: TimeInterval,
        now: @Sendable () -> Date
    ) async throws -> RepositoryPullRequestPreparationCache {
        let preparation = try await service.prepareCreation(
            repository: key.binding.primaryRepository,
            localBranch: key.branch,
            localHead: key.localHead
        )
        try Task.checkCancellation()
        let forms = try preparation.initialForms()
        let identity = try RepositoryPullRequestDraftPolicy.identity(preparation: preparation)
        let draft = try await drafts.load(identity: identity)
        try Task.checkCancellation()
        let initial = try RepositoryPullRequestDraftPolicy.restoredForm(
            preparation: preparation,
            initial: forms.forms[forms.selectedTemplateIndex ?? 0],
            draft: draft
        )
        let loadedAt = now()
        return RepositoryPullRequestPreparationCache(
            key: key,
            preparation: preparation,
            initialForm: initial,
            expiresAt: loadedAt.addingTimeInterval(lifetime)
        )
    }
}

nonisolated struct RepositoryPullRequestPreparationCacheStore: Hashable, Sendable {
    private var cache: RepositoryPullRequestPreparationCache?

    mutating func replace(with cache: RepositoryPullRequestPreparationCache?) {
        self.cache = cache
    }

    mutating func takeExact(
        for key: RepositoryPullRequestPreparationCacheKey,
        now: Date
    ) -> RepositoryPullRequestPreparationCache? {
        defer { cache = nil }
        guard let cache, cache.isExact(for: key, now: now) else { return nil }
        return cache
    }
}

/// Re-evaluates the exact write capability immediately before a prepared Push
/// offer can become actionable. Preparation caches deliberately contain no
/// authorization evidence: credentials can be removed or rotated while a
/// locally prepared form is still fresh.
nonisolated struct RepositoryPullRequestPushCapabilityRecheck: Sendable {
    func capability(
        for key: RepositoryPullRequestPreparationCacheKey,
        service: any RepositoryPullRequestMutationServing
    ) async throws -> ForgeOperationCapability {
        let capabilities = try await service.capabilities(
            accountID: key.preferredAccount,
            repository: key.binding.primaryRepository,
            operations: [.createPullRequest]
        )
        try Task.checkCancellation()
        return capabilities[.createPullRequest] ?? .unavailable(.authorizationEvidenceUnavailable)
    }
}

/// Application-owned adapter around ForgeKit's exact-intent push state machine.
/// Controllers retain AppKit and local-Git wiring while this value guarantees
/// that a successful push can open only the form and draft identity that were
/// confirmed before that push began.
nonisolated struct RepositoryPullRequestPushFlow: Hashable, Sendable {
    private(set) var state: ForgePushPullRequestState = .idle

    mutating func beginNewPullRequest(
        branchAlreadyPushed: Bool,
        intent: ForgePushPullRequestIntent
    ) throws {
        guard !isActive else {
            throw ForgePullRequestWorkflowError.invalidTransition
        }
        if try reopenPreservedDraftIfEligible(
            branchAlreadyPushed: branchAlreadyPushed,
            intent: intent
        ) {
            return
        }
        state = .idle
        state = try state.applying(.newPullRequest(
            branchAlreadyPushed: branchAlreadyPushed,
            intent: intent
        ))
    }

    mutating func beginOrdinaryPush(intent: ForgePushPullRequestIntent?) throws {
        guard !isActive else {
            throw ForgePullRequestWorkflowError.invalidTransition
        }
        state = .idle
        state = try state.applying(.ordinaryPush(intent: intent))
    }

    mutating func pushBegan(createPullRequestSelected: Bool) throws {
        state = try state.applying(.beginPush(
            createPullRequestSelected: createPullRequestSelected
        ))
    }

    mutating func pushSucceeded() throws {
        state = try state.applying(.pushSucceeded)
    }

    mutating func pushFailed() throws {
        state = try state.applying(.pushFailed)
    }

    mutating func pushCancelled() throws {
        state = try state.applying(.cancel)
    }

    mutating func createSheetCancelled() throws {
        state = try state.applying(.cancel)
    }

    mutating func creationFailed() throws {
        state = try state.applying(.creationFailed)
    }

    mutating func creationSucceeded(_ destination: ForgeDestination) throws {
        state = try state.applying(.creationSucceeded(destination))
    }

    mutating func existingPullRequest(_ destination: ForgeDestination) throws {
        state = try state.applying(.existingPullRequest(destination))
    }

    var createSheetIntent: ForgePushPullRequestIntent? {
        guard case let .createSheet(intent) = state else { return nil }
        return intent
    }

    var preservedIntent: ForgePushPullRequestIntent? {
        guard case let .draftPreserved(intent) = state else { return nil }
        return intent
    }

    var isActive: Bool {
        switch state {
        case .pushSheet, .pushing, .createSheet:
            true
        case .idle, .draftPreserved, .completed:
            false
        }
    }

    private mutating func reopenPreservedDraftIfEligible(
        branchAlreadyPushed: Bool,
        intent: ForgePushPullRequestIntent
    ) throws -> Bool {
        // Reopening a preserved draft is valid only after the branch is known to
        // be pushed. A failed pre-push attempt must return through a fresh push
        // confirmation while retaining the exact durable draft identity.
        guard branchAlreadyPushed,
              case let .draftPreserved(preserved) = state,
              preserved == intent
        else { return false }
        state = try state.applying(.reopenDraft)
        return true
    }
}

nonisolated struct RepositorySyncForkOutcome: Hashable, Sendable {
    let plan: ForgeSyncForkPlan
    let serverSummary: String
}

/// Application-facing contract implemented by the exact-account GitHub mutation wrapper.
/// Every implementation must re-evaluate live capability and repository ownership before
/// a write; cached read models are never authorization evidence.
nonisolated protocol RepositoryPullRequestMutationServing: Sendable {
    func capabilities(
        accountID: ForgeAccountID,
        repository: ForgeRepositoryIdentity,
        operations: Set<ForgeOperation>
    ) async throws -> [ForgeOperation: ForgeOperationCapability]

    func prepareCreation(
        repository: ForgeRepositoryIdentity,
        localBranch: ForgeRefName,
        localHead: ForgeCommitID
    ) async throws -> RepositoryPullRequestCreationPreparation

    func createPullRequest(
        accountID: ForgeAccountID,
        form: ForgePullRequestCreationForm
    ) async throws -> RepositoryPullRequestCreationOutcome

    func editPullRequest(
        accountID: ForgeAccountID,
        edit: ForgePullRequestEdit
    ) async throws -> RepositoryPullRequestEditOutcome

    func syncFork(
        accountID: ForgeAccountID,
        plan: ForgeSyncForkPlan,
        onAdmission: @Sendable () -> Void
    ) async throws -> RepositorySyncForkOutcome
}

nonisolated extension RepositoryPullRequestMutationServing {
    func syncFork(accountID: ForgeAccountID, plan: ForgeSyncForkPlan) async throws -> RepositorySyncForkOutcome {
        try await syncFork(accountID: accountID, plan: plan, onAdmission: {})
    }
}

nonisolated enum RepositoryPullRequestServiceError: Error, Equatable, LocalizedError, Sendable {
    case nativeCreationUnavailable
    case repositoryUnavailable
    case noLocalBranch
    case invalidLocalHead
    case draftUnavailable
    case localDiffUnavailable
    case checkoutVerificationFailed
    case deepLinkUnavailable

    var errorDescription: String? {
        switch self {
        case .nativeCreationUnavailable:
            "Native Pull Request creation is unavailable for this repository and account."
        case .repositoryUnavailable:
            "The Primary Forge Repository is unavailable."
        case .noLocalBranch:
            "Check out a local branch before creating a Pull Request."
        case .invalidLocalHead:
            "Half Dark could not resolve the checked-out branch head."
        case .draftUnavailable:
            "The Pull Request draft could not be loaded or saved."
        case .localDiffUnavailable:
            "The local Pull Request comparison is unavailable."
        case .checkoutVerificationFailed:
            "The fetched Pull Request head did not match the expected commit."
        case .deepLinkUnavailable:
            "The Half Dark deep link does not match an open checkout."
        }
    }
}

nonisolated struct UnavailableRepositoryPullRequestMutationService: RepositoryPullRequestMutationServing {
    func capabilities(
        accountID _: ForgeAccountID,
        repository _: ForgeRepositoryIdentity,
        operations: Set<ForgeOperation>
    ) async throws -> [ForgeOperation: ForgeOperationCapability] {
        Dictionary(uniqueKeysWithValues: operations.map {
            ($0, .unavailable(.unsupportedProviderOperation))
        })
    }

    func prepareCreation(
        repository _: ForgeRepositoryIdentity,
        localBranch _: ForgeRefName,
        localHead _: ForgeCommitID
    ) async throws -> RepositoryPullRequestCreationPreparation {
        throw RepositoryPullRequestServiceError.nativeCreationUnavailable
    }

    func createPullRequest(
        accountID _: ForgeAccountID,
        form _: ForgePullRequestCreationForm
    ) async throws -> RepositoryPullRequestCreationOutcome {
        throw RepositoryPullRequestServiceError.nativeCreationUnavailable
    }

    func editPullRequest(
        accountID _: ForgeAccountID,
        edit _: ForgePullRequestEdit
    ) async throws -> RepositoryPullRequestEditOutcome {
        throw RepositoryPullRequestServiceError.nativeCreationUnavailable
    }

    func syncFork(
        accountID _: ForgeAccountID,
        plan _: ForgeSyncForkPlan,
        onAdmission _: @Sendable () -> Void
    ) async throws -> RepositorySyncForkOutcome {
        throw RepositoryPullRequestServiceError.nativeCreationUnavailable
    }
}

@MainActor
struct RepositoryPullRequestApplicationSession {
    let service: any RepositoryPullRequestMutationServing
    let drafts: any RepositoryPullRequestDraftPersisting

    init(
        service: any RepositoryPullRequestMutationServing,
        drafts: any RepositoryPullRequestDraftPersisting = NullRepositoryPullRequestDraftStore()
    ) {
        self.service = service
        self.drafts = drafts
    }
}

/// Narrow composition-root hook. Production supplies an exact-account GitHub
/// mutation wrapper here; tests inject deterministic fakes without introducing
/// application-wide dependency injection.
final nonisolated class RepositoryPullRequestServiceResolver: Sendable {
    typealias Factory = @MainActor @Sendable (PBGitRepository) -> RepositoryPullRequestApplicationSession

    private let factory: Factory

    init(factory: @escaping Factory = { _ in
        RepositoryPullRequestApplicationSession(service: UnavailableRepositoryPullRequestMutationService())
    }) {
        self.factory = factory
    }

    @MainActor
    func session(for repository: PBGitRepository) -> RepositoryPullRequestApplicationSession {
        factory(repository)
    }
}

// MARK: - Durable create-Pull-Request drafts

nonisolated protocol RepositoryPullRequestDraftPersisting: Sendable {
    func load(identity: ForgeDraftIdentity) async throws -> ForgeDraft?
    func save(identity: ForgeDraftIdentity, content: ForgeDraftContent, at date: Date) async throws
    func saveSnapshot(identity: ForgeDraftIdentity, content: ForgeDraftContent, at date: Date) async throws -> ForgeDraft?
    func saveSnapshot(identity: ForgeDraftIdentity, content: ForgeDraftContent, at date: Date, matching snapshot: ForgeDraft?) async throws -> ForgeDraft?
    func delete(identity: ForgeDraftIdentity) async throws
    func delete(identity: ForgeDraftIdentity, matching snapshot: ForgeDraft) async throws -> Bool
}

extension RepositoryPullRequestDraftPersisting {
    func save(identity: ForgeDraftIdentity, content: ForgeDraftContent, at date: Date) async throws {
        _ = try await saveSnapshot(identity: identity, content: content, at: date)
    }
}

nonisolated struct NullRepositoryPullRequestDraftStore: RepositoryPullRequestDraftPersisting {
    func load(identity _: ForgeDraftIdentity) async throws -> ForgeDraft? {
        nil
    }

    func save(identity _: ForgeDraftIdentity, content _: ForgeDraftContent, at _: Date) async throws {}
    func saveSnapshot(identity _: ForgeDraftIdentity, content _: ForgeDraftContent, at _: Date) async throws -> ForgeDraft? {
        nil
    }

    func saveSnapshot(identity _: ForgeDraftIdentity, content _: ForgeDraftContent, at _: Date, matching _: ForgeDraft?) async throws -> ForgeDraft? {
        nil
    }

    func delete(identity _: ForgeDraftIdentity) async throws {}
    func delete(identity _: ForgeDraftIdentity, matching _: ForgeDraft) async throws -> Bool {
        false
    }
}

nonisolated struct ForgeSQLitePullRequestDraftStore: RepositoryPullRequestDraftPersisting {
    private let database: ForgeSQLiteStore

    init(database: ForgeSQLiteStore) {
        self.database = database
    }

    func load(identity: ForgeDraftIdentity) async throws -> ForgeDraft? {
        let key = try ForgeSQLiteStore.encodedKey(identity)
        guard let record = try await database.durableRecord(
            kind: .draft,
            accountID: identity.accountID,
            repository: identity.destination.repository,
            key: key
        ) else { return nil }
        let draft = try JSONDecoder().decode(ForgeDraft.self, from: record.payload)
        guard draft.identity == identity else {
            throw RepositoryPullRequestServiceError.draftUnavailable
        }
        return draft
    }

    func saveSnapshot(identity: ForgeDraftIdentity, content: ForgeDraftContent, at date: Date) async throws -> ForgeDraft? {
        let existing = try await load(identity: identity)
        let draft = try makeDraft(identity: identity, content: content, at: date, previous: existing)
        try await database.saveDurableRecord(record(for: draft))
        return draft
    }

    func saveSnapshot(identity: ForgeDraftIdentity, content: ForgeDraftContent, at date: Date, matching snapshot: ForgeDraft?) async throws -> ForgeDraft? {
        guard snapshot == nil || snapshot?.identity == identity else { return nil }
        let key = try ForgeSQLiteStore.encodedKey(identity)
        let current = try await database.durableRecord(kind: .draft, accountID: identity.accountID, repository: identity.destination.repository, key: key)
        let decoded = try current.map { try JSONDecoder().decode(ForgeDraft.self, from: $0.payload) }
        guard decoded == snapshot else { return nil }
        let draft = try makeDraft(identity: identity, content: content, at: date, previous: snapshot)
        let saved = try await database.saveDurableRecord(record(for: draft), matchingPayload: current?.payload)
        return saved ? draft : nil
    }

    private func makeDraft(identity: ForgeDraftIdentity, content: ForgeDraftContent, at date: Date, previous: ForgeDraft?) throws -> ForgeDraft {
        if let previous {
            return try previous.editing(content, at: max(date, previous.lastActivityAt))
        }
        return try ForgeDraft(identity: identity, content: content, createdAt: date, lastActivityAt: date)
    }

    private func record(for draft: ForgeDraft) throws -> ForgeSQLiteDurableRecord {
        let identity = draft.identity
        return try ForgeSQLiteDurableRecord(
            kind: .draft,
            accountID: identity.accountID,
            repository: identity.destination.repository,
            key: ForgeSQLiteStore.encodedKey(identity),
            payload: JSONEncoder().encode(draft),
            lastActivityAt: draft.lastActivityAt,
            expiresAt: draft.lastActivityAt.addingTimeInterval(ForgePolicyConstants.durableRecordExpiration)
        )
    }

    func delete(identity: ForgeDraftIdentity, matching snapshot: ForgeDraft) async throws -> Bool {
        guard snapshot.identity == identity else { return false }
        let key = try ForgeSQLiteStore.encodedKey(identity)
        guard let record = try await database.durableRecord(kind: .draft, accountID: identity.accountID,
                                                            repository: identity.destination.repository, key: key) else { return false }
        let current = try JSONDecoder().decode(ForgeDraft.self, from: record.payload)
        guard current.identity == identity else { throw RepositoryPullRequestServiceError.draftUnavailable }
        guard current == snapshot else { return false }
        return try await database.deleteDurableRecord(kind: .draft, accountID: identity.accountID,
                                                      repository: identity.destination.repository, key: key, matchingPayload: record.payload)
    }

    func delete(identity: ForgeDraftIdentity) async throws {
        let key = try ForgeSQLiteStore.encodedKey(identity)
        _ = try await database.deleteDurableRecord(
            kind: .draft,
            accountID: identity.accountID,
            repository: identity.destination.repository,
            key: key
        )
    }
}

nonisolated enum RepositoryDraftSubmissionSave: Sendable {
    case saved(ForgeDraft)
    case conflict
    case unavailable

    var snapshot: ForgeDraft? {
        guard case let .saved(snapshot) = self else { return nil }
        return snapshot
    }
}

/// Each editor remembers only evidence it loaded or wrote itself. Ordinary
/// autosaves retain their existing last-writer-wins policy; final saves do not.
@MainActor
final class RepositoryEditDraftSession {
    // Nil is verified absence from the editor's load, not unavailable evidence.
    private var lastVerifiedSnapshot: ForgeDraft?
    let identity: ForgeDraftIdentity
    private static let logger = Logger(subsystem: "com.gitx.gitx", category: "EditDraftSession")

    init(identity: ForgeDraftIdentity, observed: ForgeDraft?) {
        self.identity = identity
        lastVerifiedSnapshot = observed
    }

    func autosave(_ content: ForgeDraftContent, drafts: any RepositoryPullRequestDraftPersisting, at date: Date) async {
        do {
            if let saved = try await drafts.saveSnapshot(identity: identity, content: content, at: date) {
                lastVerifiedSnapshot = saved
            }
        } catch {
            Self.logger.error("Edit autosave unavailable; retaining the last verified conditional-save expectation")
        }
    }

    func saveSubmissionResult(_ content: ForgeDraftContent, drafts: any RepositoryPullRequestDraftPersisting, at date: Date) async -> RepositoryDraftSubmissionSave {
        do {
            let saved = try await drafts.saveSnapshot(identity: identity, content: content, at: date, matching: lastVerifiedSnapshot)
            if let saved {
                lastVerifiedSnapshot = saved
                Self.logger.notice("Saved the verified final edit snapshot; remote submission continues")
                return .saved(saved)
            }
            Self.logger.notice("Final edit snapshot conflicted; preserve the stored draft and continue remote submission")
            return .conflict
        } catch {
            Self.logger.error("Final edit save failed; publishing without draft cleanup, code=\((error as NSError).code)")
            return .unavailable
        }
    }
}

nonisolated enum RepositoryPullRequestDraftPolicy {
    static func identity(
        preparation: RepositoryPullRequestCreationPreparation
    ) throws -> ForgeDraftIdentity {
        try ForgeDraftIdentity(
            accountID: preparation.accountID,
            destination: .createPullRequest(
                repository: preparation.repository,
                base: preparation.base.name,
                head: preparation.head.name
            )
        )
    }

    static func restoredForm(
        preparation: RepositoryPullRequestCreationPreparation,
        initial: ForgePullRequestCreationForm,
        draft: ForgeDraft?
    ) throws -> ForgePullRequestCreationForm {
        guard let draft else { return initial }
        return try initial.editing(
            title: draft.content.title ?? initial.title,
            bodyMarkdown: draft.content.body,
            isDraft: false
        )
    }

    static func editIdentity(
        accountID: ForgeAccountID,
        snapshot: ForgePullRequestEditableSnapshot
    ) throws -> ForgeDraftIdentity {
        try ForgeDraftIdentity(
            accountID: accountID,
            destination: .pullRequest(repository: snapshot.repository, number: snapshot.number)
        )
    }

    static func restoredEditContent(
        snapshot: ForgePullRequestEditableSnapshot,
        draft: ForgeDraft?
    ) -> ForgeDraftContent {
        guard let draft else {
            return ForgeDraftContent(title: snapshot.title, body: snapshot.bodyMarkdown)
        }
        return ForgeDraftContent(
            title: draft.content.title ?? snapshot.title,
            body: draft.content.body
        )
    }
}

// MARK: - Explicit Forge clone catalog

nonisolated struct RepositoryForgeCloneCatalog: Hashable, Sendable {
    enum Completeness: Hashable, Sendable {
        case complete
        case rateLimited(until: Date?)
        case offline
        case connectionLost
        case loadFailed
        case accessRejected
        case credentialChanged
        case credentialRemoved
        case invalidStoredCredential
    }

    struct Entry: Hashable, Sendable {
        let repository: ForgeRepositoryIdentity
        let relationship: ForgeCloneRepositoryRelationship

        init(repository: ForgeRepositoryIdentity, relationship: ForgeCloneRepositoryRelationship) throws {
            guard relationship == .owned || relationship == .organization else {
                throw ForgePullRequestWorkflowError.unsupportedRepositoryRelationship
            }
            self.repository = repository
            self.relationship = relationship
        }
    }

    let accountID: ForgeAccountID
    let accountDisplayName: String
    private let credentialSource: ForgeCredentialSource?
    let repositories: [Entry]
    let completeness: Completeness
    let credentialReadFailure: ForgeKeychainError?
    let retryNotBefore: Date?

    var requiresCredentialVerification: Bool {
        credentialReadFailure != nil
    }

    init(
        accountID: ForgeAccountID,
        accountDisplayName: String,
        credentialSource: ForgeCredentialSource?,
        repositories: [Entry],
        completeness: Completeness = .complete,
        credentialReadFailure: ForgeKeychainError? = nil,
        retryNotBefore: Date? = nil
    ) throws {
        guard Self.isNonemptyPrintable(accountDisplayName),
              repositories.allSatisfy({ $0.repository.forge == accountID.forge })
        else {
            throw ForgePullRequestWorkflowError.mismatchedForge
        }
        self.accountID = accountID
        self.accountDisplayName = accountDisplayName
        self.credentialSource = credentialSource
        self.completeness = completeness
        self.credentialReadFailure = credentialReadFailure
        self.retryNotBefore = retryNotBefore
        self.repositories = repositories.sorted {
            let left = ($0.repository.ownerPathComponents + [$0.repository.name]).joined(separator: "/")
            let right = ($1.repository.ownerPathComponents + [$1.repository.name]).joined(separator: "/")
            return left.localizedStandardCompare(right) == .orderedAscending
        }
    }

    /// The Credential source that still describes the stored Credential. A load that
    /// found the Credential replaced or removed no longer knows the current source.
    var knownCredentialSource: ForgeCredentialSource? {
        guard !requiresCredentialVerification else { return nil }
        return switch completeness {
        case .credentialChanged, .credentialRemoved, .invalidStoredCredential: nil
        default: credentialSource
        }
    }

    private static func isNonemptyPrintable(_ value: String) -> Bool {
        !value.isEmpty && value.unicodeScalars.allSatisfy {
            !CharacterSet.controlCharacters.contains($0)
        }
    }
}

nonisolated struct RepositoryForgeCloneCatalogUnavailable: LocalizedError, Sendable {
    let catalogs: [RepositoryForgeCloneCatalog]
    let evaluatedAt: Date

    var errorDescription: String? {
        "No GitHub repositories are available to clone."
    }

    var recoverySuggestion: String? {
        let names = RepositoryForgeCloneCatalogPresenter.accountNames(in: catalogs)
        return zip(names, catalogs).compactMap { name, catalog in
            RepositoryForgeCloneCatalogPresenter.notice(for: catalog, at: evaluatedAt).map { "\(name) — \($0)" }
        }.joined(separator: "\n\n")
    }
}

/// Decides the clone picker's destination feedback and whether Clone is available.
nonisolated enum RepositoryForgeCloneDestinationPresenter {
    enum Phase: Equatable, Sendable {
        case editing
        case checking
        case confirming
        case finished
    }

    struct Presentation: Equatable, Sendable {
        let message: String
        let isCloneEnabled: Bool
    }

    static let checkingMessage = "Checking destination…"

    /// A refusal from the last check outranks progress and syntax feedback. An
    /// empty path shows the field's placeholder rather than an error.
    static func presentation(
        path: String,
        refusal: RepositoryForgeCloneError?,
        phase: Phase,
        hasSelectedRepository: Bool
    ) -> Presentation {
        let destination = Result { () throws(RepositoryForgeCloneError) in
            try RepositoryForgeClonePath(path)
        }
        let message = if let refusal {
            refusal.localizedDescription
        } else if phase == .checking {
            checkingMessage
        } else if case let .failure(error) = destination, !path.isEmpty {
            error.localizedDescription
        } else {
            ""
        }
        let isValid = (try? destination.get()) != nil
        return Presentation(message: message, isCloneEnabled: phase == .editing && hasSelectedRepository && isValid)
    }
}

/// Whether choosing Clone GitHub Repository again can focus the open picker. A picker
/// whose window, or the window it is attached to, left the screen without finishing is
/// stale, because focusing it would show a closed window again.
nonisolated enum RepositoryForgeClonePickerReuse: Equatable, Sendable {
    case focus
    case replace

    /// "On screen" includes minimized windows. `sheetParentIsOnScreen` is nil for a
    /// standalone picker.
    static func decision(isFinished: Bool, isOnScreen: Bool, sheetParentIsOnScreen: Bool?) -> Self {
        guard !isFinished else { return .replace }
        return sheetParentIsOnScreen ?? isOnScreen ? .focus : .replace
    }
}

nonisolated enum RepositoryForgeCloneCatalogPresenter {
    static func initialCatalogIndex(in catalogs: [RepositoryForgeCloneCatalog]) -> Int? {
        catalogs.firstIndex(where: { !$0.requiresCredentialVerification && !$0.repositories.isEmpty })
            ?? catalogs.firstIndex(where: { !$0.repositories.isEmpty })
    }

    /// A failure that discards the rows names the account; Read Only describes rows that remain.
    static func accountTitle(for catalog: RepositoryForgeCloneCatalog) -> String {
        let name = catalog.accountDisplayName
        switch catalog.completeness {
        case .accessRejected: return "\(name) (Access Denied)"
        case .credentialChanged: return "\(name) (Credential Changed)"
        case .credentialRemoved: return "\(name) (Credential Removed)"
        case .invalidStoredCredential: return "\(name) (Invalid Credential)"
        case .complete, .rateLimited, .offline, .connectionLost, .loadFailed:
            if catalog.requiresCredentialVerification {
                return "\(name) (Read Only)"
            }
            return catalog.completeness == .complete ? name : "\(name) (Incomplete)"
        }
    }

    static func accountTitles(in catalogs: [RepositoryForgeCloneCatalog]) -> [String] {
        disambiguated(catalogs.map(accountTitle), for: catalogs)
    }

    /// Account display names without catalog state, disambiguated like the popup titles.
    static func accountNames(in catalogs: [RepositoryForgeCloneCatalog]) -> [String] {
        disambiguated(catalogs.map(\.accountDisplayName), for: catalogs)
    }

    /// Adds the Credential source to colliding titles, then the stable account
    /// identifier to titles that still collide. A replaced or removed Credential's
    /// source is stale, so those titles use the account identifier directly.
    private static func disambiguated(_ titles: [String], for catalogs: [RepositoryForgeCloneCatalog]) -> [String] {
        let titleGroups = Dictionary(grouping: titles, by: { $0 })
        let sourceTitles = zip(catalogs, titles).map { catalog, title in
            guard let matches = titleGroups[title], matches.count > 1 else { return title }
            guard let source = catalog.knownCredentialSource else {
                return accountIDTitle(title, for: catalog)
            }
            return "\(title) — \(ForgeAccountPreferencesPresenter.credentialTitle(source))"
        }
        let sourceTitleGroups = Dictionary(grouping: sourceTitles, by: { $0 })
        return zip(catalogs, sourceTitles).map { catalog, title in
            guard let matches = sourceTitleGroups[title], matches.count > 1 else { return title }
            return accountIDTitle(title, for: catalog)
        }
    }

    private static func accountIDTitle(_ title: String, for catalog: RepositoryForgeCloneCatalog) -> String {
        "\(title) (account \(catalog.accountID.value))"
    }

    private static let accessRejectionExplanation =
        "GitX couldn’t access repositories for this account. Check its Credential and repository access in Settings"

    static func notice(for catalog: RepositoryForgeCloneCatalog, at date: Date) -> String? {
        if let failure = catalog.credentialReadFailure {
            let deadline: Date? = if case let .rateLimited(until) = catalog.completeness {
                until
            } else {
                catalog.retryNotBefore
            }
            let retry = reopenInstruction(until: deadline, at: date)
            let explanation = readFailureExplanation(failure)
            return [explanation, loadExplanation(catalog.completeness), "\(retry) to check the Credential again."]
                .compactMap { $0 }.joined(separator: " ")
        }
        return notice(for: catalog.completeness, retryNotBefore: catalog.retryNotBefore, at: date)
    }

    static func notice(
        for completeness: RepositoryForgeCloneCatalog.Completeness,
        retryNotBefore: Date? = nil,
        at date: Date
    ) -> String? {
        switch completeness {
        case .complete:
            return nil
        case let .rateLimited(until):
            if let until, until > date {
                let reset = until.formatted(date: .abbreviated, time: .shortened)
                return "Repository list incomplete. Reopen the clone picker after \(reset) to load the full list."
            }
            return "Repository list incomplete. Reopen the clone picker to try again."
        case .offline:
            let retry = reopenInstruction(until: retryNotBefore, at: date, verb: "reopen")
            return "GitX is offline. Reconnect, then \(retry) to load repositories."
        case .connectionLost:
            let retry = reopenInstruction(until: retryNotBefore, at: date, verb: "reopen")
            return "The connection was lost while loading repositories. Check your connection, then \(retry)."
        case .loadFailed:
            return "GitX couldn’t load the full repository list. \(reopenInstruction(until: retryNotBefore, at: date)) to try again."
        case .accessRejected:
            return "\(accessRejectionExplanation), then reopen the clone picker."
        case .credentialChanged:
            return "This account’s Credential changed while the repository list was loading. Reopen the clone picker for the current list."
        case .credentialRemoved:
            return "This account’s Credential was removed while the repository list was loading."
        case .invalidStoredCredential:
            return "This account’s stored Credential is invalid. Check the account in Settings before reopening the clone picker."
        }
    }

    private static func readFailureExplanation(_ failure: ForgeKeychainError) -> String {
        switch failure {
        case .interactionNotAllowed:
            "Cloning is disabled until GitX can verify the Credential. Unlock Keychain to continue."
        case .authorizationFailed:
            "Cloning is disabled because GitX could not read the Credential. Check GitX’s Keychain access."
        case .unexpectedStatus:
            "Cloning is disabled because GitX couldn’t verify the Credential in Keychain."
        }
    }

    /// Explains the load result alongside a Keychain read failure, which hides the
    /// catalog's own notice.
    private static func loadExplanation(_ completeness: RepositoryForgeCloneCatalog.Completeness) -> String? {
        switch completeness {
        case .rateLimited:
            "Loading paused because of the Credential’s GitHub rate limit. The full repository list is unavailable."
        case .offline:
            "GitX is offline and the repository list is incomplete."
        case .connectionLost:
            "The connection was lost before GitX loaded the full repository list."
        case .loadFailed:
            "GitX couldn’t load the full repository list."
        case .accessRejected:
            "\(accessRejectionExplanation)."
        case .complete, .credentialChanged, .credentialRemoved, .invalidStoredCredential:
            nil
        }
    }

    private static func reopenInstruction(until deadline: Date?, at date: Date, verb: String = "Reopen") -> String {
        guard let deadline, deadline > date else { return "\(verb) the clone picker" }
        return "\(verb) the clone picker after \(deadline.formatted(date: .abbreviated, time: .shortened))"
    }
}

nonisolated protocol RepositoryForgeCloneCatalogServing: Sendable {
    func cloneCatalogs() async throws -> [RepositoryForgeCloneCatalog]
}

nonisolated struct UnavailableRepositoryForgeCloneCatalogService: RepositoryForgeCloneCatalogServing {
    func cloneCatalogs() async throws -> [RepositoryForgeCloneCatalog] {
        throw RepositoryPullRequestServiceError.nativeCreationUnavailable
    }
}

final nonisolated class RepositoryForgeCloneServiceResolver: Sendable {
    typealias Factory = @MainActor @Sendable () -> any RepositoryForgeCloneCatalogServing

    private let factory: Factory

    init(factory: @escaping Factory = { UnavailableRepositoryForgeCloneCatalogService() }) {
        self.factory = factory
    }

    @MainActor
    func service() -> any RepositoryForgeCloneCatalogServing {
        factory()
    }
}

/// An admitted server mutation owns its target and local cleanup independently
/// of the window which admitted it. Only its caller may publish presentation.
nonisolated struct RepositoryPullRequestMutationCompletion: Sendable {
    let service: any RepositoryPullRequestMutationServing
    let drafts: any RepositoryPullRequestDraftPersisting
    private static let logger = Logger(subsystem: "com.gitx.gitx", category: "PullRequestCompletion")

    func create(accountID: ForgeAccountID, form: ForgePullRequestCreationForm,
                preparation: RepositoryPullRequestCreationPreparation) async throws -> RepositoryPullRequestCreationOutcome
    {
        let identity = try RepositoryPullRequestDraftPolicy.identity(preparation: preparation)
        let snapshot = await submittedSnapshot(identity: identity, content: ForgeDraftContent(title: form.title, body: form.bodyMarkdown))
        try Task.checkCancellation()
        let outcome = try await service.createPullRequest(accountID: accountID, form: form)
        let destination: ForgeDestination
        switch outcome {
        case let .created(value), let .existing(value): destination = value
        }
        guard case .pullRequest = destination, destination.repository == preparation.repository else {
            throw ForgePullRequestWorkflowError.mismatchedRepository
        }
        await removePublishedSnapshot(snapshot)
        return outcome
    }

    func edit(accountID: ForgeAccountID, edit: ForgePullRequestEdit, destination: ForgeDestination,
              identity: ForgeDraftIdentity, submittedDraft: ForgeDraft?) async throws -> RepositoryPullRequestEditOutcome
    {
        try Task.checkCancellation()
        let outcome = try await service.editPullRequest(accountID: accountID, edit: edit)
        guard outcome.destination == destination else { throw ForgePullRequestWorkflowError.mismatchedRepository }
        if let submittedDraft, submittedDraft.identity == identity,
           submittedDraft.content == ForgeDraftContent(title: edit.title, body: edit.bodyMarkdown)
        {
            await removePublishedSnapshot(submittedDraft)
        }
        return outcome
    }

    private func submittedSnapshot(identity: ForgeDraftIdentity, content: ForgeDraftContent) async -> ForgeDraft? {
        do {
            guard let snapshot = try await drafts.load(identity: identity), snapshot.identity == identity, snapshot.content == content else {
                Self.logger.info("No matching submitted draft snapshot; later cleanup will preserve stored edits")
                return nil
            }
            return snapshot
        } catch {
            Self.logger.error("Cannot capture submitted draft; preserving local evidence, code=\((error as NSError).code)")
            return nil
        }
    }

    private func removePublishedSnapshot(_ snapshot: ForgeDraft?) async {
        guard let snapshot else { return }
        let drafts = drafts
        // Verified publication owns local completion even if its submitting task
        // was cancelled while the server response was in flight.
        await Task.detached(priority: .utility) {
            do {
                let removed = try await drafts.delete(identity: snapshot.identity, matching: snapshot)
                Self.logger.notice("Verified server success; submitted draft removed=\(removed, privacy: .public)")
            } catch {
                Self.logger.error("Server mutation succeeded but draft cleanup failed; no mutation retry, code=\((error as NSError).code)")
            }
        }.value
    }
}

/// Submission data outlives presentation supersession. Terminal recovery is
/// authorized by its owning window and this record, never the next mutation identity.
@MainActor
final class RepositoryEditSubmissionLifetime {
    enum Phase: Equatable { case persisting, cancelledBeforeAdmission, admitted, finished }
    enum Disposition: Equatable { case notSent(savedAsDraft: Bool), succeeded, rejected, uncertain }
    let draftIdentity: ForgeDraftIdentity
    let destination: ForgeDestination
    let expectedUpdatedAt: Date?
    private(set) var phase = Phase.persisting
    private(set) var disposition: Disposition?
    private(set) var failure: RepositoryOperationFailure?
    private(set) var saveResult: RepositoryDraftSubmissionSave?
    private(set) var superseded = false
    private(set) var outcome: RepositoryPullRequestEditOutcome?
    var recoveryContent: ForgeDraftContent
    private var savedRecoveryContent: ForgeDraftContent?
    var recoveryMessage: String?
    var recoveryQueued = false
    private(set) var resolved = false
    var task: Task<Void, Never>?

    init(identity: ForgeDraftIdentity, destination: ForgeDestination, content: ForgeDraftContent, expectedUpdatedAt: Date? = nil) {
        self.expectedUpdatedAt = expectedUpdatedAt
        draftIdentity = identity
        self.destination = destination
        recoveryContent = content
    }

    var needsCloseProtection: Bool {
        !resolved && outcome == nil && saveResult?.snapshot == nil
    }

    var needsRecovery: Bool {
        phase == .finished && needsCloseProtection
    }

    var canRetire: Bool {
        phase == .finished && !needsCloseProtection
    }

    var unsentNotice: String? {
        guard let disposition, case let .notSent(savedAsDraft) = disposition else { return nil }
        if superseded {
            return savedAsDraft ? "This edit was not sent because another action replaced it before submission. Your text is saved as a draft."
                : RepositoryPullRequestRecoveryReason.supersededBeforeAdmission
        }
        return savedAsDraft ? "This edit was not sent. Your text is saved as a draft."
            : "This edit was not sent. This recovered text has not been saved as a draft."
    }

    func supersede() {
        superseded = true
        if phase == .persisting {
            phase = .cancelledBeforeAdmission
        }
    }

    func persisted(_ result: RepositoryDraftSubmissionSave) {
        saveResult = result
    }

    func admit() -> Bool {
        guard phase == .persisting else { return false }
        phase = .admitted
        return true
    }

    @discardableResult
    func finish(_ outcome: RepositoryPullRequestEditOutcome? = nil, error: Error? = nil) -> Bool {
        guard phase != .finished else { return false }
        let admitted = phase == .admitted
        self.outcome = outcome
        phase = .finished
        if outcome != nil {
            disposition = .succeeded
        } else if !admitted || error.map(RepositoryOperationFailure.wasNotSent) == true {
            disposition = .notSent(savedAsDraft: saveResult?.snapshot != nil)
        } else if let error, case ForgePullRequestWorkflowError.editConflict = error {
            disposition = .rejected
        } else if let error, case ForgeGitHubPullRequestCompositionError.authoritative = error {
            disposition = .rejected
        } else {
            disposition = .uncertain
        }
        if let unsentNotice {
            recoveryMessage = unsentNotice
        } else if let error {
            recoveryMessage = RepositoryPullRequestRecoveryReason.message(for: error)
        }
        if outcome != nil {
            resolved = true
        }
        let diagnostic = error?.localizedDescription ?? recoveryMessage ?? "The remote outcome could not be confirmed."
        switch disposition {
        case .notSent: failure = RepositoryOperationFailure(operation: "Pull Request edit", disposition: .notSent, details: unsentNotice ?? "The edit was not sent.")
        case .rejected: failure = RepositoryOperationFailure(operation: "Pull Request edit", disposition: .rejected, details: diagnostic)
        case .uncertain: failure = RepositoryOperationFailure(operation: "Pull Request edit", disposition: .uncertain, details: diagnostic)
        case .succeeded, nil: failure = nil
        }
        return true
    }

    func updateRecoveryContent(_ content: ForgeDraftContent) {
        recoveryContent = content
        resolved = savedRecoveryContent == content
    }

    func markRecoverySaved(_ content: ForgeDraftContent) {
        savedRecoveryContent = content
        resolved = recoveryContent == content
    }

    func resolveRecovery() {
        resolved = true
    }
}

/// Contains only ordering decisions; controllers retain sheets and AppKit wiring.
nonisolated struct RepositoryPullRequestEditorQueue {
    private(set) var active: UUID?
    private(set) var waiting: [UUID] = []

    mutating func enqueue(_ id: UUID) {
        guard active != id, !waiting.contains(id) else { return }
        waiting.append(id)
    }

    mutating func takeNext(parentAvailable: Bool) -> UUID? {
        guard parentAvailable, active == nil, !waiting.isEmpty else { return nil }
        let id = waiting.removeFirst()
        active = id
        return id
    }

    mutating func finish(_ id: UUID) {
        if active == id {
            active = nil
        }
        waiting.removeAll { $0 == id }
    }

    mutating func invalidate() {
        active = nil; waiting.removeAll()
    }
}

@MainActor
final class RepositoryPullRequestMutationAdmission {
    private(set) var wasAdmitted = false
    private(set) var finished = false
    var superseded = false
    var task: Task<Void, Never>?
    var editSubmission: RepositoryEditSubmissionLifetime?

    func supersede() {
        superseded = true
        editSubmission?.supersede()
        if !wasAdmitted, !finished, editSubmission == nil {
            task?.cancel()
        }
    }

    func finish() {
        finished = true
        task = nil
        editSubmission = nil
    }

    func admit() -> Bool {
        guard !superseded, !finished else { return false }
        wasAdmitted = true
        return true
    }
}

/// Network dependencies are awaited before a ready editor enters the sheet queue.
/// Only durable operations occupy this chain; human consent never does.
@MainActor
final class RepositoryDraftOperationQueue {
    private let mutations: RepositoryLocalMutationRegistry
    init(mutations: RepositoryLocalMutationRegistry = .shared) {
        self.mutations = mutations
    }

    private(set) var tail: Task<Void, Never>?

    @discardableResult
    func enqueue<Value: Sendable>(_ work: @escaping @MainActor () async -> Value) -> Task<Value, Never> {
        let previous = tail
        let activity = mutations.trackContinuation()
        let task = Task {
            defer { mutations.finish(activity) }
            await previous?.value
            return await work()
        }
        tail = Task { _ = await task.value }
        return task
    }

    func enqueueThrowing<Value: Sendable>(writes: Bool = false, _ work: @escaping @MainActor () async throws -> Value) -> Task<Value, Error> {
        let previous = tail
        let admission: Result<RepositoryLocalMutationRegistry.Ticket?, Error> = Result {
            writes ? try mutations.admitContinuation() : nil
        }
        let task = Task {
            await previous?.value
            let activity = try admission.get()
            defer {
                if let activity {
                    mutations.finish(activity)
                }
            }
            return try await work()
        }
        tail = Task { _ = try? await task.value }
        return task
    }
}

nonisolated struct RepositoryEditConflictFreshness {
    private var rejectedUpdates: [ForgeDraftIdentity: Date] = [:]

    mutating func requireRefresh(identity: ForgeDraftIdentity, after updatedAt: Date) {
        rejectedUpdates[identity] = max(rejectedUpdates[identity] ?? updatedAt, updatedAt)
    }

    mutating func permits(identity: ForgeDraftIdentity, updatedAt: Date) -> Bool {
        guard let rejected = rejectedUpdates[identity] else { return true }
        guard updatedAt > rejected else { return false }
        rejectedUpdates[identity] = nil
        return true
    }
}

nonisolated struct RepositoryPullRequestActivity: Equatable {
    let identity: UUID
    let message: String
    let isBusy: Bool
}

nonisolated enum RepositoryPullRequestRecoveryReason {
    static let supersededBeforeAdmission = "This edit was not sent because another action replaced it before submission. This recovered text has not been saved as a draft."

    static func message(for error: Error) -> String {
        if case ForgePullRequestWorkflowError.editConflict = error {
            return "The Pull Request changed on the server. Copy or save this text, then refresh the Pull Request and open a new edit."
        }
        if error is CancellationError {
            return "The edit was interrupted before its remote outcome could be confirmed. This recovered text has not been saved as a draft."
        }
        if case let ForgeGitHubPullRequestCompositionError.authoritative(message) = error {
            return "GitHub rejected the edit: \(message) This recovered text has not been saved as a draft."
        }
        return "The remote edit could not be confirmed: \(error.localizedDescription) This recovered text has not been saved as a draft."
    }
}

@MainActor
enum RepositoryEditRecoveryOrder {
    static func preparationMessage(for submissions: [RepositoryEditSubmissionLifetime]) -> String {
        submissions.contains { $0.phase != .finished } ? "Waiting for the preceding Pull Request edit…" : "Loading Pull Request draft…"
    }

    static func ready(in submissions: [RepositoryEditSubmissionLifetime]) -> [RepositoryEditSubmissionLifetime] {
        var result: [RepositoryEditSubmissionLifetime] = []
        for submission in submissions {
            if submission.needsCloseProtection, submission.phase != .finished {
                break
            }
            if submission.needsRecovery, !submission.recoveryQueued {
                result.append(submission)
            }
        }
        return result
    }
}

/// A completed operation leaves an immutable result after its task and submission retire.
nonisolated struct RepositoryOperationFailure: Equatable, Identifiable {
    enum Disposition: Equatable { case notSent, rejected, uncertain }
    let id = UUID()
    let operation: String
    let disposition: Disposition
    let details: String

    var message: String {
        switch disposition {
        case .notSent: "\(operation) was not sent."
        case .rejected: "\(operation) was rejected."
        case .uncertain: "\(operation) could not be confirmed."
        }
    }

    static func checkout(_ error: Error) -> Self {
        let preflight = error is RepositoryPullRequestCheckoutPreflightError || (error as? ForgePullRequestWorkflowError) == .unsafeWorkingState
        let disposition = preflight ? .notSent : disposition(for: error)
        let details = disposition == .notSent ? error.localizedDescription
            : "The checkout did not finish safely. The repository may contain a fetched reference, a newly created branch, or an added contributor remote. Review its current state before trying again.\n\n" + error.localizedDescription
        return Self(operation: "Pull Request checkout", disposition: disposition, details: details)
    }

    static func wasNotSent(_ error: Error) -> Bool {
        if let error = error as? RepositoryLocalMutationError, error == .terminationPending {
            return true
        }
        if let error = error as? ForgeMutationQuitCoordinatorError, error == .terminationPending {
            return true
        }
        return false
    }

    static func disposition(for error: Error) -> Disposition {
        if wasNotSent(error) {
            return .notSent
        }
        if case ForgePullRequestWorkflowError.editConflict = error {
            return .rejected
        }
        if case ForgeGitHubPullRequestCompositionError.authoritative = error {
            return .rejected
        }
        return .uncertain
    }
}

nonisolated struct RepositoryOperationFailureQueue {
    private(set) var waiting: [RepositoryOperationFailure] = []
    var first: RepositoryOperationFailure? {
        waiting.first
    }

    mutating func append(_ failure: RepositoryOperationFailure) {
        waiting.append(failure)
    }

    @discardableResult mutating func dismiss(_ identity: UUID) -> Bool {
        guard first?.id == identity else { return false }
        waiting.removeFirst()
        return true
    }

    mutating func removeAll() {
        waiting.removeAll()
    }
}
