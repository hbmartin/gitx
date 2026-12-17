#if DEBUG
    import ForgeKit
    import Foundation
    import GitHubForgeAdapter

    /// App-target coverage bridge for deterministic Milestone 2 composition
    /// branches which do not require a GitHub Credential or network request.
    @MainActor
    @objc(PBMilestone2CompositionCoverageHarness)
    // swiftlint:disable:next type_body_length unused_declaration
    final class Milestone2CompositionCoverageHarness: NSObject {
        @objc static func synchronousProof() -> UInt64 {
            do {
                let fixture = try CompositionCoverageFixture()
                return try bitProof([
                    errorDescriptionProof(),
                    authorizationProof(fixture),
                    classicScopeProof(),
                ])
            } catch {
                NSLog("[M2CompositionCoverage] synchronous setup/proof failed: %@", error.localizedDescription)
                return 0
            }
        }

        /// Objective-C's generated completion-handler bridge creates the task
        /// which executes this app-target proof, preserving Swift task-stack
        /// ownership through the asynchronous XCTest boundary.
        @objc
        static func asynchronousProof() async -> UInt64 {
            do {
                let fixture = try CompositionCoverageFixture()
                let environment = try await CompositionCoverageEnvironment.make(fixture: fixture)
                let state = await loggedProof("mutation-state") {
                    try await mutationStateProof(fixture)
                }
                let provider = await loggedProof("pull-request-provider") {
                    try await dependencyProviderProof(fixture, environment: environment)
                }
                let loader = await loggedProof("clone-loader") {
                    try await cloneLoaderProof(fixture, environment: environment)
                }
                let service = await loggedProof("clone-service") {
                    try await cloneServiceProof(fixture, environment: environment)
                }
                let classic = await loggedProof("classic-credential") {
                    try await classicCredentialProof(fixture, environment: environment)
                }
                let scopeRetry = await loggedProof("classic-credential-scope-retry") {
                    try await classicCredentialScopeRetryProof(fixture, environment: environment)
                }
                let cancelledQuota = await loggedProof("cancelled-clone-response-quota") {
                    try await cancelledCloneResponseQuotaProof(fixture, environment: environment)
                }
                let pageFailures = await loggedProof("clone-page-failure-causes") {
                    try await clonePageFailureCauseProof(fixture, environment: environment)
                }
                let keychainRecheck = await loggedProof("clone-keychain-recheck") {
                    try await cloneKeychainRecheckProof(fixture, environment: environment)
                }
                let offlineOverlay = await loggedProof("offline-overlay-cooldown") {
                    try await offlineOverlayCooldownProof(fixture, environment: environment)
                }
                await environment.cleanup()
                return bitProof([
                    state, provider, loader, service, classic, scopeRetry, cancelledQuota, keychainRecheck, pageFailures,
                    offlineOverlay,
                ])
            } catch {
                NSLog("[M2CompositionCoverage] setup failed: %@", error.localizedDescription)
                return 0
            }
        }

        @objc
        static func removedCloneCredentialProof() async -> Bool {
            do {
                let fixture = try CompositionCoverageFixture()
                let environment = try await CompositionCoverageEnvironment.make(fixture: fixture)
                let result = await loggedProof("removed-clone-credential") {
                    let store = environment.services.accountStore
                    let entry = try RepositoryForgeCloneCatalog.Entry(repository: fixture.repository, relationship: .owned)
                    let service = RepositoryForgeCloneProductionService(loader: environment.loader, loaderFactory: { _ in
                        CompositionCloneCatalogLoader { account in
                            try await store.removeAccount(account.id)
                            return ForgeGitHubCloneCatalogLoad(entries: [entry], completeness: .complete)
                        }
                    })
                    do {
                        _ = try await service.cloneCatalogs()
                        return false
                    } catch let error as RepositoryForgeCloneCatalogUnavailable {
                        return error.catalogs.map(\.accountID) == [fixture.accountID]
                            && error.catalogs.allSatisfy { $0.repositories.isEmpty }
                            && error.catalogs.first?.completeness == .credentialRemoved
                            && error.catalogs.first.map(RepositoryForgeCloneCatalogPresenter.accountTitle)?.hasSuffix(" (Credential Removed)") == true
                            && error.recoverySuggestion?.contains("was removed") == true
                    }
                }
                await environment.cleanup()
                return result
            } catch {
                NSLog("[M2CompositionCoverage] clone credential setup failed: %@", error.localizedDescription)
                return false
            }
        }

        static func failedCloneCredentialProof() async -> UInt64 {
            let removed = await loggedProof("empty-clone-credential-removed") {
                try await failedCloneCredentialCase(changing: .credentialRemoved)
            }
            let replaced = await loggedProof("empty-clone-credential-replaced") {
                try await failedCloneCredentialCase(changing: .credentialChanged)
            }
            let rejected = await loggedProof("empty-clone-credential-rejected") {
                try await failedCloneCredentialCase(changing: .accessRejected)
            }
            return bitProof([removed, replaced, rejected])
        }

        private static func failedCloneCredentialCase(changing expected: RepositoryForgeCloneCatalog.Completeness) async throws -> Bool {
            let fixture = try CompositionCoverageFixture()
            let environment = try await CompositionCoverageEnvironment.make(fixture: fixture)
            let store = environment.services.accountStore
            let pausedID = try ForgeAccountID(forge: fixture.accountID.forge, value: "paused-account")
            let deadline = fixture.now.addingTimeInterval(60)
            let result = await loggedProof("empty-clone-catalog-revalidation") {
                try await store.addPersonalAccessToken(
                    accountID: pausedID, login: fixture.account.login, credentialID: ForgeCredentialID("paused-credential"),
                    kind: .fineGrained, token: Data("paused-test-token".utf8), expiresAt: nil
                )
                let service = RepositoryForgeCloneProductionService(loader: environment.loader, loaderFactory: { services in
                    let realLoader = ForgeGitHubCloneCatalogLoader(adapterFactory: services.githubReadAdapterFactory, now: { fixture.now }) { _, request in
                        guard let url = request.url,
                              let response = HTTPURLResponse(url: url, statusCode: 401, httpVersion: nil, headerFields: nil)
                        else { throw CompositionCoverageError.expected }
                        return (Data(), response)
                    }
                    return CompositionCloneCatalogLoader { account in
                        if account.id == pausedID {
                            return ForgeGitHubCloneCatalogLoad(entries: [], completeness: .offline, retryNotBefore: deadline)
                        }
                        if expected == .credentialRemoved {
                            try await store.removeAccount(account.id)
                        } else if expected == .credentialChanged {
                            try await store.replaceCredential(
                                expectedReference: fixture.credential, credentialID: ForgeCredentialID("new-clone-credential"),
                                source: .classicPersonalAccessToken, expiresAt: nil,
                                secrets: ForgeCredentialSecretMaterial(accessToken: Data("new-clone-token".utf8))
                            )
                        }
                        return try await realLoader.repositories(account: account, credential: account.currentCredential.reference)
                    }
                }, now: { fixture.now })
                do {
                    _ = try await service.cloneCatalogs()
                    return false
                } catch let error as RepositoryForgeCloneCatalogUnavailable {
                    let changed = error.catalogs.first { $0.accountID == fixture.accountID }
                    let paused = error.catalogs.first { $0.accountID == pausedID }
                    let expectedSource = expected == .accessRejected ? fixture.account.currentCredential.source : nil
                    return changed?.completeness == expected && changed?.knownCredentialSource == expectedSource
                        && changed?.retryNotBefore == nil && paused?.retryNotBefore == deadline
                }
            }
            await environment.cleanup()
            return result
        }

        /// Runs the Milestone 3 read context in its own task frame. Xcode's
        /// optimized async code generator requires returned existential
        /// contexts to be released before the mutation-context proof begins.
        @objc
        static func reviewReadProof() async -> UInt64 {
            do {
                let fixture = try CompositionCoverageFixture()
                let environment = try await CompositionCoverageEnvironment.make(fixture: fixture)
                let provider: any ForgeGitHubPullRequestReviewDependencyProviding =
                    ForgeGitHubPullRequestDependencyProvider(
                        loader: environment.loader,
                        now: { fixture.now },
                        sessionConfiguration: { CompositionCoverageURLProtocol.configuration() }
                    )
                let read = await loggedProof("pull-request-review-read-provider") {
                    try await reviewReadDependencyProviderProof(fixture, provider: provider)
                }
                await environment.cleanup()
                return read ? 1 : 0
            } catch {
                NSLog("[M3CompositionCoverage] read setup failed: %@", error.localizedDescription)
                return 0
            }
        }

        @objc(reviewApplicationProofWithRepository:)
        // Referenced through the generated Objective-C interface by WindowControllerTests.
        // swiftlint:disable:next unused_declaration
        static func reviewApplicationProof(repository: PBGitRepository) -> Bool {
            do {
                return try reviewApplicationFactoryProof(
                    CompositionCoverageFixture(),
                    repository: repository
                )
            } catch {
                NSLog("[M3CompositionCoverage] application setup failed: %@", error.localizedDescription)
                return false
            }
        }

        /// Proves that the shipped remote review service revalidates the
        /// repository binding before resolving any network dependencies.
        @objc
        static func reviewApplicationRemoteBindingProof(repository: PBGitRepository) async -> UInt64 {
            do {
                let fixture = try CompositionCoverageFixture()
                let suiteName = "GitX-M3-RemoteReviewBinding-\(UUID().uuidString)"
                guard let defaults = UserDefaults(suiteName: suiteName) else {
                    throw CompositionCoverageError.expected
                }
                defer { defaults.removePersistentDomain(forName: suiteName) }
                let composition = ApplicationComposition(
                    userDefaults: defaults,
                    automaticallyStartsForgeServices: false
                )
                let settings = RepositoryUISettings(
                    repository: repository,
                    preferences: composition.applicationPreferences
                )
                settings.forgeRepositoryBinding = try ForgeRepositoryBinding(
                    localRemoteName: "origin",
                    primaryRepository: fixture.repository,
                    preferredAccount: fixture.accountID
                )
                let service: any RepositoryPullRequestReviewMutationServing = composition
                    .forgePullRequestReviewServices.session(for: repository).service
                let identity = try RepositoryPullRequestReviewIdentity(
                    accountID: fixture.accountID,
                    repository: fixture.repository,
                    number: ForgeItemNumber(42)
                )

                settings.forgeRepositoryBinding = nil
                do {
                    _ = try await service.loadWorkspace(identity: identity)
                    return 0
                } catch {
                    return error as? RepositoryPullRequestReviewServiceError == .invalidWorkspace ? 1 : 0
                }
            } catch {
                NSLog("[M3CompositionCoverage] remote-binding setup failed: %@", error.localizedDescription)
                return 0
            }
        }

        /// Runs the local review service's binding check in a distinct task
        /// frame from the remote service proof. This mirrors the shipped
        /// services' independent asynchronous I/O boundaries.
        @objc
        static func reviewApplicationLocalBindingProof(repository: PBGitRepository) async -> UInt64 {
            do {
                let fixture = try CompositionCoverageFixture()
                let suiteName = "GitX-M3-LocalReviewBinding-\(UUID().uuidString)"
                guard let defaults = UserDefaults(suiteName: suiteName) else {
                    throw CompositionCoverageError.expected
                }
                defer { defaults.removePersistentDomain(forName: suiteName) }
                let composition = ApplicationComposition(
                    userDefaults: defaults,
                    automaticallyStartsForgeServices: false
                )
                let settings = RepositoryUISettings(
                    repository: repository,
                    preferences: composition.applicationPreferences
                )
                settings.forgeRepositoryBinding = try ForgeRepositoryBinding(
                    localRemoteName: "origin",
                    primaryRepository: fixture.repository,
                    preferredAccount: fixture.accountID
                )
                let service: any RepositoryPullRequestLocalReviewServing = composition
                    .forgePullRequestReviewServices.session(for: repository).localService
                let base = try ForgeBranchReference(
                    repository: fixture.repository,
                    name: ForgeRefName("main"),
                    commit: ForgeCommitID(String(repeating: "b", count: 40))
                )

                settings.forgeRepositoryBinding = nil
                do {
                    try await service.fetchBase(base)
                    return 0
                } catch {
                    return error as? RepositoryPullRequestReviewServiceError == .invalidWorkspace ? 1 : 0
                }
            } catch {
                NSLog("[M3CompositionCoverage] local-binding setup failed: %@", error.localizedDescription)
                return 0
            }
        }

        /// Runs the Milestone 3 mutation context and authorization feedback in
        /// a distinct task frame from the read-context proof.
        @objc
        static func reviewMutationProof() async -> UInt64 {
            do {
                let fixture = try CompositionCoverageFixture()
                let environment = try await CompositionCoverageEnvironment.make(fixture: fixture)
                let provider: any ForgeGitHubPullRequestReviewDependencyProviding =
                    ForgeGitHubPullRequestDependencyProvider(
                        loader: environment.loader,
                        now: { fixture.now },
                        sessionConfiguration: { CompositionCoverageURLProtocol.configuration() }
                    )
                let mutation = await loggedProof("pull-request-review-mutation-provider") {
                    try await reviewMutationDependencyProviderProof(
                        fixture,
                        services: environment.services,
                        provider: provider
                    )
                }
                await environment.cleanup()
                return mutation ? 1 : 0
            } catch {
                NSLog("[M3CompositionCoverage] mutation setup failed: %@", error.localizedDescription)
                return 0
            }
        }

        private static func loggedProof(
            _ name: String,
            operation: () async throws -> Bool
        ) async -> Bool {
            do {
                let result = try await operation()
                NSLog("[M2CompositionCoverage] %@=%d", name, result)
                return result
            } catch {
                NSLog("[M2CompositionCoverage] %@ failed: %@", name, error.localizedDescription)
                return false
            }
        }

        // MARK: Synchronous policy and diagnostics

        private static func errorDescriptionProof() -> Bool {
            let until = Date(timeIntervalSince1970: 2000)
            let errors: [ForgeGitHubPullRequestCompositionError] = [
                .exactAccountRequired,
                .accountMismatch,
                .currentCredentialRequired,
                .authorizationEvidenceUnavailable,
                .capabilityUnavailable(.createPullRequest),
                .explicitConfirmationRequired(.editPullRequest),
                .offline,
                .rateLimited(until: until),
                .authoritative("Authoritative rejection"),
                .outcomeUnknown,
                .malformedCloneCatalog,
            ]
            return errors.allSatisfy { !($0.errorDescription ?? "").isEmpty }
                && ForgeGitHubPullRequestCompositionError.authoritative("Authoritative rejection")
                .errorDescription == "Authoritative rejection"
        }

        private static func authorizationProof(_ fixture: CompositionCoverageFixture) throws -> Bool {
            let (key, capability, attempt) = try fixture.unverifiedCapability(operation: .createPullRequest)
            let confirmationRequired = throwsComposition(
                .explicitConfirmationRequired(.createPullRequest)
            ) {
                _ = try ForgeGitHubPullRequestDependencyProvider.authorization(
                    key: key,
                    capability: capability,
                    operationWasConfirmed: false
                )
            }
            let confirmed = try ForgeGitHubPullRequestDependencyProvider.authorization(
                key: key,
                capability: capability,
                operationWasConfirmed: true
            )
            let verified = try ForgeGitHubPullRequestDependencyProvider.authorization(
                key: key,
                capability: .verified(.knownAuthority),
                operationWasConfirmed: false
            )
            let unavailable = throwsComposition(.capabilityUnavailable(.createPullRequest)) {
                _ = try ForgeGitHubPullRequestDependencyProvider.authorization(
                    key: key,
                    capability: .unavailable(.credentialUnavailable),
                    operationWasConfirmed: true
                )
            }
            return confirmationRequired
                && confirmed.explicitConfirmation?.attempt == attempt
                && verified.explicitConfirmation == nil
                && unavailable
        }

        private static func classicScopeProof() -> Bool {
            let repoAuthorities = Dictionary(uniqueKeysWithValues: ForgeRepositoryPermission.allCases.map {
                ($0, GitHubCapabilityMapper.classicAuthority(permission: $0, scopes: ["RePo"], repositoryIsPublic: false))
            })
            let publicWrite = GitHubCapabilityMapper.classicAuthority(
                permission: .contents,
                scopes: ["PUBLIC_REPO"],
                repositoryIsPublic: true
            ) == .known(.write)
            let statuses = GitHubCapabilityMapper.classicAuthority(
                permission: .commitStatuses,
                scopes: ["repo:status"],
                repositoryIsPublic: false
            ) == .known(.write)
            let publicRead = GitHubCapabilityMapper.classicAuthority(
                permission: .checks,
                scopes: [],
                repositoryIsPublic: true
            ) == .known(.read)
            let privateUnknown = GitHubCapabilityMapper.classicAuthority(
                permission: .contents,
                scopes: ["public_repo"],
                repositoryIsPublic: false
            ) == .unknown
            return repoAuthorities == [
                .metadata: .known(.read),
                .contents: .known(.write),
                .pullRequests: .known(.write),
                .issues: .known(.write),
                .checks: .known(.read),
                .commitStatuses: .known(.write),
                .actions: .known(.read),
            ] && publicWrite && statuses && publicRead && privateUnknown
        }

        // MARK: Mutation state

        // swiftlint:disable:next function_body_length
        private static func mutationStateProof(_ fixture: CompositionCoverageFixture) async throws -> Bool {
            let store = ForgeGitHubMutationStateStore()
            let now = fixture.now
            let availableInitially = await store.environment(for: fixture.credential, now: now) == .available

            await store.sessionGate.setOffline(true)
            let offline = await store.environment(for: fixture.credential, now: now) == .offline
            await store.sessionGate.setOffline(false)

            let deadline = now.addingTimeInterval(60)
            let throttled = metadata(
                statusCode: 429,
                headers: ["retry-after": "60"],
                receivedAt: now
            )
            await store.record(response: throttled, credential: fixture.credential, now: now)
            let rateLimited = await store.environment(for: fixture.credential, now: now)
                == .rateLimited(until: deadline)
            let cooldownExpired = await store.environment(for: fixture.credential, now: deadline) == .available

            let (_, _, attempt) = try fixture.unverifiedCapability(operation: .createPullRequest)
            let confirmation = ForgeExplicitCapabilityConfirmation(
                attempt: attempt,
                identifier: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
            )
            let authorization = try GitHubMutationAuthorization(
                key: attempt.key,
                capability: .unverifiedWrite(attempt),
                explicitConfirmation: confirmation
            )
            let success = metadata(statusCode: 200, receivedAt: now)
            await store.recordSuccess(
                response: success,
                credential: fixture.credential,
                confirmation: confirmation,
                now: now
            )
            let promoted = await store.promotionLedger(for: fixture.account).contains(attempt.key)

            await store.recordFailure(
                .outcomeUnknown(nil),
                credential: fixture.credential,
                authorization: authorization,
                now: now
            )
            let unknownRetained = await store.promotionLedger(for: fixture.account).contains(attempt.key)
            await store.recordFailure(
                .transportFailure,
                credential: fixture.credential,
                authorization: authorization,
                now: now
            )
            let transportRetained = await store.promotionLedger(for: fixture.account).contains(attempt.key)
            await store.recordFailure(
                .permissionDenied(success),
                credential: fixture.credential,
                authorization: authorization,
                now: now
            )
            let permissionDenied = !(await store.promotionLedger(for: fixture.account).contains(attempt.key))

            await store.recordSuccess(
                response: success,
                credential: fixture.credential,
                confirmation: confirmation,
                now: now
            )
            await store.recordFailure(
                .capabilityUnavailable,
                credential: fixture.credential,
                authorization: authorization,
                now: now
            )
            let unavailableDenied = !(await store.promotionLedger(for: fixture.account).contains(attempt.key))

            await store.recordSuccess(
                response: success,
                credential: fixture.credential,
                confirmation: confirmation,
                now: now
            )
            await store.recordAuthoritativeDenial(for: attempt.key)
            let explicitDenial = !(await store.promotionLedger(for: fixture.account).contains(attempt.key))

            await store.recordSuccess(
                response: success,
                credential: fixture.credential,
                confirmation: confirmation,
                now: now
            )
            let rotated = try fixture.account(generation: 2)
            let oldCredentialPruned = !(await store.promotionLedger(for: rotated).contains(attempt.key))

            await store.recordFailure(
                .outcomeUnknown(throttled),
                credential: fixture.credential,
                authorization: authorization,
                now: now
            )
            let unknownResponseRecorded = await store.environment(for: fixture.credential, now: now)
                == .rateLimited(until: deadline)

            return availableInitially && offline && rateLimited && cooldownExpired
                && promoted && unknownRetained && transportRetained && permissionDenied
                && unavailableDenied && explicitDenial && oldCredentialPruned && unknownResponseRecorded
        }

        // MARK: Pull Request dependency provider

        /// A classic token's stored scopes resolve to known permissions, so creating a pull request is not refused.
        private static func classicCredentialProof(
            _ fixture: CompositionCoverageFixture,
            environment: CompositionCoverageEnvironment
        ) async throws -> Bool {
            let accountID = try ForgeAccountID(forge: fixture.repository.forge, value: "composition-classic")
            _ = try await environment.services.accountStore.addPersonalAccessToken(
                accountID: accountID,
                login: "octocat",
                credentialID: ForgeCredentialID("composition-classic"),
                kind: .classic,
                token: Data("local-classic-token".utf8),
                expiresAt: nil,
                authorizationEvidence: .githubClassicScopes(["repo"])
            )
            try CompositionCoverageURLProtocol.setHTTP(
                statusCode: 200,
                headers: ["x-github-request-id": "classic-capability-proof"],
                body: repositoryFactsBody()
            )
            let provider = ForgeGitHubPullRequestDependencyProvider(
                loader: environment.loader,
                now: { fixture.now },
                sessionConfiguration: { CompositionCoverageURLProtocol.configuration() }
            )
            let capabilities = try await provider.operationCapabilities(
                accountID: accountID,
                repository: fixture.repository,
                operations: [.createPullRequest]
            )
            try await environment.services.accountStore.removeAccount(accountID)
            return capabilities[.createPullRequest] == .verified(.knownAuthority)
        }

        private static func classicCredentialScopeRetryProof(
            _ fixture: CompositionCoverageFixture,
            environment: CompositionCoverageEnvironment
        ) async throws -> Bool {
            let services = environment.services
            let accountID = try ForgeAccountID(forge: fixture.repository.forge, value: "composition-classic-retry")
            let account = try await services.accountStore.addPersonalAccessToken(
                accountID: accountID,
                login: "octocat",
                credentialID: ForgeCredentialID("composition-classic-retry"),
                kind: .classic,
                token: Data("local-classic-retry-token".utf8),
                expiresAt: nil
            )
            let credential = account.currentCredential.reference
            let provider = ForgeGitHubPullRequestDependencyProvider(
                loader: environment.loader,
                now: { fixture.now },
                sessionConfiguration: { CompositionCoverageURLProtocol.configuration() }
            )
            let facts = try repositoryFactsBody()
            let cases: [(Int, [String: String], ForgeGitHubPullRequestCompositionError?)] = [
                (403, ["X-RateLimit-Remaining": "5", "X-RateLimit-Reset": "4000"], .authorizationEvidenceUnavailable),
                (403, ["X-RateLimit-Remaining": "5", "X-RateLimit-Reset": "4000", "Retry-After": "0"], .rateLimitedRetryAvailable),
                (200, ["X-OAuth-Scopes": "repo", "X-RateLimit-Remaining": "0", "X-RateLimit-Reset": "4000"], nil),
            ]
            defer { CompositionCoverageURLProtocol.setHandler(nil) }
            for (status, headers, expected) in cases {
                CompositionCoverageURLProtocol.setHandler { request in
                    guard let url = request.url else { throw CompositionCoverageError.expected }
                    let isScopeLookup = url.path == "/user"
                    guard let response = HTTPURLResponse(
                        url: url, statusCode: isScopeLookup ? status : 200, httpVersion: "HTTP/1.1",
                        headerFields: isScopeLookup ? headers : [:]
                    ) else { throw CompositionCoverageError.expected }
                    return (isScopeLookup ? Data("{}".utf8) : facts, response)
                }
                if let expected {
                    let matches = await throwsCompositionAsync(expected) {
                        _ = try await provider.operationCapabilities(accountID: accountID, repository: fixture.repository, operations: [.createPullRequest])
                    }
                    guard matches, await services.githubMutationState.sessionGate.retainedCooldownDeadline(for: credential) == nil else {
                        return false
                    }
                } else {
                    let capabilities = try await provider.operationCapabilities(
                        accountID: accountID, repository: fixture.repository, operations: [.createPullRequest]
                    )
                    let stored = try await services.accountStore.credential(for: accountID)
                    let deadline = await services.githubMutationState.sessionGate.retainedCooldownDeadline(for: credential)
                    guard capabilities[.createPullRequest] == .verified(.knownAuthority),
                          stored?.authorizationEvidence == .githubClassicScopes(["repo"]),
                          deadline == Date(timeIntervalSince1970: 4000)
                    else { return false }
                    let nextWritePaused = await throwsCompositionAsync(.rateLimited(until: Date(timeIntervalSince1970: 4000))) {
                        _ = try await provider.mutationContext(
                            accountID: accountID, repository: fixture.repository, operation: .createPullRequest
                        )
                    }
                    guard nextWritePaused else { return false }
                }
            }
            try await services.accountStore.removeAccount(accountID)
            return true
        }

        // swiftlint:disable:next function_body_length
        private static func dependencyProviderProof(
            _ fixture: CompositionCoverageFixture,
            environment: CompositionCoverageEnvironment
        ) async throws -> Bool {
            let drafts = ForgeLazySQLitePullRequestDraftStore(loader: environment.loader)
            let draftIdentity = try ForgeDraftIdentity(accountID: fixture.accountID, destination: .pullRequest(repository: fixture.repository, number: ForgeItemNumber(42)))
            let draftContent = ForgeDraftContent(title: "Explicit discard", body: "Remove this local draft")
            try await drafts.save(identity: draftIdentity, content: draftContent, at: fixture.now)
            let savedDraft = try await drafts.load(identity: draftIdentity)
            let exact = try await drafts.saveSnapshot(identity: draftIdentity, content: draftContent, at: fixture.now)
            let conditional = try await drafts.saveSnapshot(identity: draftIdentity, content: draftContent, at: fixture.now, matching: exact)
            try await drafts.delete(identity: draftIdentity)
            let removedDraft = try await drafts.load(identity: draftIdentity)
            let explicitDiscard = savedDraft?.content == draftContent && exact == savedDraft && conditional == savedDraft && removedDraft == nil
            let services = environment.services
            let accounts = ForgeAccountsService(services: services, configuration: nil)
            let unstartedPoll: Bool
            do {
                _ = try await accounts.pollDeviceFlow(receivedAt: fixture.now)
                unstartedPoll = false
            } catch {
                unstartedPoll = error as? ForgeAccountsError == .deviceFlowNotStarted
            }
            let provider = ForgeGitHubPullRequestDependencyProvider(
                loader: environment.loader,
                now: { fixture.now },
                sessionConfiguration: { CompositionCoverageURLProtocol.configuration() }
            )
            let missingAccount = try ForgeAccountID(
                forge: fixture.repository.forge,
                value: "missing-composition-account"
            )
            let missing = await throwsCompositionAsync(.currentCredentialRequired) {
                _ = try await provider.mutationContext(
                    accountID: missingAccount,
                    repository: fixture.repository,
                    operation: .createPullRequest
                )
            }
            let otherForge = try ForgeIdentity(kind: .gitLab, origin: ForgeOrigin(host: "gitlab.example"))
            let otherRepository = try ForgeRepositoryIdentity(
                forge: otherForge,
                owner: "gitx",
                name: "gitx"
            )
            let mismatch = await throwsCompositionAsync(.accountMismatch) {
                _ = try await provider.preparationContext(
                    accountID: fixture.accountID,
                    repository: otherRepository
                )
            }

            try CompositionCoverageURLProtocol.setHTTP(
                statusCode: 200,
                headers: ["x-github-request-id": "capability-proof"],
                body: repositoryFactsBody()
            )
            let preparation = try await provider.preparationContext(accountID: fixture.accountID, repository: fixture.repository)
            let validPreparation = preparation.account.id == fixture.accountID && preparation.facts.repository == fixture.repository
            let requestedOperations: Set<ForgeOperation> = [.createPullRequest, .syncFork]
            let rawCapabilities = try await provider.operationCapabilities(
                accountID: fixture.accountID,
                repository: fixture.repository,
                operations: requestedOperations
            )
            guard case let .unverifiedWrite(createAttempt) = rawCapabilities[.createPullRequest],
                  case let .unverifiedWrite(syncAttempt) = rawCapabilities[.syncFork]
            else {
                return false
            }
            let capabilityIdentity = rawCapabilities.count == requestedOperations.count
                && createAttempt.key.credential == fixture.credential
                && createAttempt.key.repository == fixture.repository
                && createAttempt.key.operation == .createPullRequest
                && syncAttempt.key.credential == fixture.credential
                && syncAttempt.key.repository == fixture.repository
                && syncAttempt.key.operation == .syncFork
            let eligibilityLedger = await services.githubMutationState
                .promotionLedger(for: fixture.account)
            let eligibilityDidNotPromote = !eligibilityLedger.contains(createAttempt.key)
                && !eligibilityLedger.contains(syncAttempt.key)
            let submittedContext = try await provider.mutationContext(
                accountID: fixture.accountID,
                repository: fixture.repository,
                operation: .createPullRequest
            )
            let submittedAuthorization = submittedContext.authorization.key.operation == .createPullRequest
                && submittedContext.authorization.explicitConfirmation?.attempt == createAttempt

            let rotationRejected = try await credentialRotationFreshnessProof(
                fixture,
                services: services,
                provider: provider
            )
            let removalRejected = try await credentialRemovalFreshnessProof(
                fixture,
                services: services,
                provider: provider
            )

            await services.githubMutationState.sessionGate.setOffline(true)
            let offline = await throwsCompositionAsync(.offline) {
                _ = try await provider.mutationContext(
                    accountID: fixture.accountID,
                    repository: fixture.repository,
                    operation: .createPullRequest
                )
            }
            await services.githubMutationState.sessionGate.setOffline(false)

            let deadline = fixture.now.addingTimeInterval(60)
            await services.githubMutationState.record(
                response: metadata(
                    statusCode: 429,
                    headers: ["retry-after": "60"],
                    receivedAt: fixture.now
                ),
                credential: fixture.credential,
                now: fixture.now
            )
            let limited = await throwsCompositionAsync(.rateLimited(until: deadline)) {
                _ = try await provider.mutationContext(
                    accountID: fixture.accountID,
                    repository: fixture.repository,
                    operation: .editPullRequest
                )
            }
            await services.githubMutationState.sessionGate.recordCooldown(
                for: fixture.credential,
                until: nil
            )

            let (_, capability, _) = try fixture.unverifiedCapability(operation: .createPullRequest)
            let authorization = try ForgeGitHubPullRequestDependencyProvider.authorization(
                key: ForgeCapabilityKey(
                    credential: fixture.credential,
                    repository: fixture.repository,
                    operation: .createPullRequest
                ),
                capability: capability,
                operationWasConfirmed: true
            )
            let readAdapter = try services.githubReadAdapterFactory.makeAdapter(
                for: fixture.credential,
                sessionConfiguration: CompositionCoverageURLProtocol.configuration()
            )
            let mutationAdapter = try services.githubReadAdapterFactory.makeMutationAdapter(
                for: fixture.credential,
                sessionGate: services.githubMutationState.sessionGate,
                sessionConfiguration: CompositionCoverageURLProtocol.configuration()
            )
            let context = ForgeGitHubPullRequestMutationContext(
                account: fixture.account,
                credential: fixture.credential,
                authorization: authorization,
                readAdapter: readAdapter,
                mutationAdapter: mutationAdapter,
                sessionGate: services.githubMutationState.sessionGate
            )
            let success = metadata(statusCode: 200, receivedAt: fixture.now)
            await provider.recordSuccess(success, context: context)
            let promoted = await services.githubMutationState
                .promotionLedger(for: fixture.account)
                .contains(authorization.key)
            await provider.recordFailure(.transportFailure, context: context)
            let nonAuthorizationFailureRetained = await services.githubMutationState
                .promotionLedger(for: fixture.account)
                .contains(authorization.key)
            await provider.recordFailure(.permissionDenied(success), context: context)
            let denied = !(await services.githubMutationState
                .promotionLedger(for: fixture.account)
                .contains(authorization.key))
            let evidenceCleared = try await services.accountStore
                .credential(for: fixture.accountID)?.authorizationEvidence == nil
            let wrongReference = try ForgeCredentialReference(
                accountID: fixture.accountID,
                credentialID: ForgeCredentialID("wrong-composition-credential"),
                generation: fixture.credential.generation
            )
            let evidenceMismatch = await throwsAnyAsync {
                try await services.accountStore.updateAuthorizationEvidence(
                    .githubFineGrainedNotIntrospectable,
                    for: wrongReference
                )
            }
            let clearEvidenceMismatch = await throwsAnyAsync {
                try await services.accountStore.clearAuthorizationEvidence(for: wrongReference)
            }

            let failedLoader = ForgeApplicationServiceLoader {
                throw CompositionCoverageError.expected
            }
            let failedProvider = ForgeGitHubPullRequestDependencyProvider(loader: failedLoader)
            let loaderFailure = await throwsAnyAsync {
                _ = try await failedProvider.preparationContext(
                    accountID: fixture.accountID,
                    repository: fixture.repository
                )
            }

            var preauthorized = URLRequest(url: URL(string: "https://api.github.com/user")!)
            preauthorized.setValue("Bearer existing", forHTTPHeaderField: "Authorization")
            let rejectedRequest = await throwsAnyAsync {
                _ = try await services.githubReadAdapterFactory.authorizedRequest(
                    preauthorized,
                    for: fixture.credential
                )
            }
            let gitLab = try ForgeIdentity(
                kind: .gitLab,
                origin: ForgeOrigin(host: "gitlab.example")
            )
            let gitLabCredential = try ForgeCredentialReference(
                accountID: ForgeAccountID(forge: gitLab, value: "m2-gitlab"),
                credentialID: ForgeCredentialID("m2-gitlab-token"),
                generation: ForgeCredentialGeneration(1)
            )
            let rejectedMutationAdapter = throwsAny {
                _ = try services.githubReadAdapterFactory.makeMutationAdapter(
                    for: gitLabCredential,
                    sessionGate: services.githubMutationState.sessionGate
                )
            }

            return explicitDiscard && unstartedPoll && validPreparation && missing && mismatch && capabilityIdentity && eligibilityDidNotPromote
                && submittedAuthorization && rotationRejected && removalRejected
                && offline && limited && promoted
                && nonAuthorizationFailureRetained && denied && evidenceCleared && loaderFailure
                && rejectedRequest && rejectedMutationAdapter && evidenceMismatch && clearEvidenceMismatch
        }

        private static func reviewApplicationFactoryProof(
            _ fixture: CompositionCoverageFixture,
            repository: PBGitRepository
        ) throws -> Bool {
            let suiteName = "GitX-M3-ReviewComposition-\(UUID().uuidString)"
            guard let defaults = UserDefaults(suiteName: suiteName) else {
                throw CompositionCoverageError.expected
            }
            defer { defaults.removePersistentDomain(forName: suiteName) }
            NSLog("[M3CompositionCoverage] application factory composition begin")
            let composition = ApplicationComposition(
                userDefaults: defaults,
                automaticallyStartsForgeServices: false
            )
            NSLog("[M3CompositionCoverage] application factory composition end")
            let settings = RepositoryUISettings(
                repository: repository,
                preferences: composition.applicationPreferences
            )
            NSLog("[M3CompositionCoverage] application factory settings created")
            let unbound = composition.forgePullRequestReviewServices.session(for: repository)
            NSLog("[M3CompositionCoverage] application factory unbound session created")
            let unboundProof = unbound.service is UnavailableRepositoryPullRequestReviewMutationService
                && unbound.localService is UnavailableRepositoryPullRequestLocalReviewService
                && unbound.drafts is ForgeLazySQLitePullRequestDraftStore
                && unbound.preferences is NullRepositoryPullRequestMutationPreferenceStore

            let gitLab = try ForgeIdentity(kind: .gitLab, origin: ForgeOrigin(host: "gitlab.example"))
            settings.forgeRepositoryBinding = try ForgeRepositoryBinding(
                localRemoteName: "origin",
                primaryRepository: ForgeRepositoryIdentity(forge: gitLab, owner: "gitx", name: "gitx")
            )
            let unsupported = composition.forgePullRequestReviewServices.session(for: repository)
            let unsupportedProof = unsupported.service is UnavailableRepositoryPullRequestReviewMutationService
                && unsupported.localService is UnavailableRepositoryPullRequestLocalReviewService
                && unsupported.preferences is NullRepositoryPullRequestMutationPreferenceStore

            settings.forgeRepositoryBinding = try ForgeRepositoryBinding(
                localRemoteName: "origin",
                primaryRepository: fixture.repository,
                preferredAccount: fixture.accountID
            )
            let bound = composition.forgePullRequestReviewServices.session(for: repository)
            let boundProof = bound.service is RepositoryPullRequestReviewProductionService
                && bound.localService is RepositoryPullRequestLocalReviewService
                && bound.drafts is ForgeLazySQLitePullRequestDraftStore
                && bound.preferences is RepositoryPullRequestMutationPreferenceStore
            return unboundProof && unsupportedProof && boundProof
        }

        private static func reviewReadDependencyProviderProof(
            _ fixture: CompositionCoverageFixture,
            provider: any ForgeGitHubPullRequestReviewDependencyProviding
        ) async throws -> Bool {
            try CompositionCoverageURLProtocol.setHTTP(
                statusCode: 200,
                headers: ["x-github-request-id": "review-read-proof"],
                body: repositoryFactsBody()
            )
            let requestedOperations: Set<ForgeOperation> = [
                .publishInlineReviewComment,
                .submitApproveReview,
                .mergePullRequest,
            ]
            let readContext = try await provider.reviewReadContext(
                accountID: fixture.accountID,
                repository: fixture.repository,
                operations: requestedOperations
            )
            return readContext.account.id == fixture.accountID
                && readContext.credential == fixture.credential
                && readContext.environment == .available
                && readContext.allowedOperations == requestedOperations
                && readContext.readAdapter is GitHubReadAdapter
        }

        private static func reviewMutationDependencyProviderProof(
            _ fixture: CompositionCoverageFixture,
            services: ForgeApplicationServices,
            provider: any ForgeGitHubPullRequestReviewDependencyProviding
        ) async throws -> Bool {
            try CompositionCoverageURLProtocol.setHTTP(
                statusCode: 200,
                headers: ["x-github-request-id": "review-mutation-proof"],
                body: repositoryFactsBody()
            )
            let mutationContext = try await provider.reviewMutationContext(
                accountID: fixture.accountID,
                repository: fixture.repository,
                operation: .publishInlineReviewComment
            )
            let authorization = mutationContext.authorization
            let mutationContextIsExact = mutationContext.account.id == fixture.accountID
                && mutationContext.credential == fixture.credential
                && authorization.key.credential == fixture.credential
                && authorization.key.repository == fixture.repository
                && authorization.key.operation == .publishInlineReviewComment
                && authorization.explicitConfirmation != nil
                && mutationContext.readAdapter is GitHubReadAdapter
                && mutationContext.mutationAdapter is GitHubMutationAdapter
                && mutationContext.sessionGate === services.githubMutationState.sessionGate

            let success = metadata(statusCode: 200, receivedAt: fixture.now)
            guard try await reviewMutationFailuresArePreserved(context: mutationContext, at: fixture.now) else { return false }
            await provider.recordSuccess(success, context: mutationContext)
            let promotionLedger = await services.githubMutationState
                .promotionLedger(for: fixture.account)
            let promoted = promotionLedger.contains(authorization.key)
            await provider.recordFailure(.transportFailure, context: mutationContext)
            let retainedLedger = await services.githubMutationState
                .promotionLedger(for: fixture.account)
            let nonAuthorizationFailureRetained = retainedLedger.contains(authorization.key)
            await provider.recordFailure(.permissionDenied(success), context: mutationContext)
            let deniedLedger = await services.githubMutationState
                .promotionLedger(for: fixture.account)
            let denied = !deniedLedger.contains(authorization.key)
            let currentCredential = try await services.accountStore
                .credential(for: fixture.accountID)
            let evidenceCleared = currentCredential?.authorizationEvidence == nil

            return mutationContextIsExact && promoted
                && nonAuthorizationFailureRetained && denied && evidenceCleared
        }

        private static func credentialRotationFreshnessProof(
            _ fixture: CompositionCoverageFixture,
            services: ForgeApplicationServices,
            provider: ForgeGitHubPullRequestDependencyProvider
        ) async throws -> Bool {
            let accountID = try ForgeAccountID(
                forge: fixture.repository.forge,
                value: "composition-rotation"
            )
            let account = try await services.accountStore.addPersonalAccessToken(
                accountID: accountID,
                login: "rotation",
                credentialID: ForgeCredentialID("composition-rotation-original"),
                kind: .fineGrained,
                token: Data("composition-rotation-token".utf8),
                expiresAt: nil,
                authorizationEvidence: .githubFineGrainedNotIntrospectable
            )
            let responseGate = try CompositionCoverageHTTPResponseGate(body: repositoryFactsBody())
            CompositionCoverageURLProtocol.setHandler { request in
                try responseGate.response(for: request)
            }
            let capabilityTask = Task {
                await throwsCompositionAsync(.currentCredentialRequired) {
                    _ = try await provider.operationCapabilities(
                        accountID: accountID,
                        repository: fixture.repository,
                        operations: [.createPullRequest]
                    )
                }
            }
            guard await responseGate.waitUntilStarted() else {
                responseGate.release()
                capabilityTask.cancel()
                return false
            }
            _ = try await services.accountStore.replaceCredential(
                expectedReference: account.currentCredential.reference,
                credentialID: ForgeCredentialID("composition-rotation-replacement"),
                source: .fineGrainedPersonalAccessToken,
                expiresAt: nil,
                secrets: ForgeCredentialSecretMaterial(
                    accessToken: Data("composition-replacement-token".utf8)
                ),
                authorizationEvidence: .githubFineGrainedNotIntrospectable
            )
            responseGate.release()
            let rejected = await capabilityTask.value
            try await services.accountStore.removeAccount(accountID)
            return rejected
        }

        private static func credentialRemovalFreshnessProof(
            _ fixture: CompositionCoverageFixture,
            services: ForgeApplicationServices,
            provider: ForgeGitHubPullRequestDependencyProvider
        ) async throws -> Bool {
            let accountID = try ForgeAccountID(
                forge: fixture.repository.forge,
                value: "composition-removal"
            )
            _ = try await services.accountStore.addPersonalAccessToken(
                accountID: accountID,
                login: "removal",
                credentialID: ForgeCredentialID("composition-removal-original"),
                kind: .fineGrained,
                token: Data("composition-removal-token".utf8),
                expiresAt: nil,
                authorizationEvidence: .githubFineGrainedNotIntrospectable
            )
            let responseGate = try CompositionCoverageHTTPResponseGate(body: repositoryFactsBody())
            CompositionCoverageURLProtocol.setHandler { request in
                try responseGate.response(for: request)
            }
            let mutationTask = Task {
                await throwsCompositionAsync(.currentCredentialRequired) {
                    _ = try await provider.mutationContext(
                        accountID: accountID,
                        repository: fixture.repository,
                        operation: .editPullRequest
                    )
                }
            }
            guard await responseGate.waitUntilStarted() else {
                responseGate.release()
                mutationTask.cancel()
                return false
            }
            try await services.accountStore.removeAccount(accountID)
            responseGate.release()
            return await mutationTask.value
        }

        // MARK: Clone catalog loader and production service

        // swiftlint:disable:next function_body_length
        private static func cloneLoaderProof(
            _ fixture: CompositionCoverageFixture,
            environment: CompositionCoverageEnvironment
        ) async throws -> Bool {
            let factory = environment.services.githubReadAdapterFactory
            CompositionCoverageURLProtocol.setHTTP(
                statusCode: 200,
                headers: [
                    "x-github-request-id": "composition-proof",
                    "x-ratelimit-limit": "5000",
                    "x-ratelimit-remaining": "4999",
                ],
                body: Data("""
                [
                  {"name":"gitx","owner":{"login":"hbmartin","type":"User"}},
                  {"name":"infra","owner":{"login":"acme","type":"Organization"}},
                  {"name":"gitx","owner":{"login":"hbmartin","type":"User"}}
                ]
                """.utf8)
            )
            let normal = try await ForgeGitHubCloneCatalogLoader(
                adapterFactory: factory,
                sessionConfiguration: CompositionCoverageURLProtocol.configuration()
            ).repositories(account: fixture.account, credential: fixture.credential)
            let relationships = Set(normal.entries.map(\.relationship))
            let completed = normal.completeness == .complete

            let replacement = try ForgeCredentialReference(
                accountID: fixture.accountID,
                credentialID: ForgeCredentialID("replacement"),
                generation: ForgeCredentialGeneration(2)
            )
            let wrongCredential = await throwsCompositionAsync(.currentCredentialRequired) {
                _ = try await ForgeGitHubCloneCatalogLoader(
                    adapterFactory: factory,
                    sessionConfiguration: CompositionCoverageURLProtocol.configuration()
                ).repositories(account: fixture.account, credential: replacement)
            }

            CompositionCoverageURLProtocol.setHTTP(statusCode: 503, body: Data("[]".utf8))
            let unavailable = try await ForgeGitHubCloneCatalogLoader(
                adapterFactory: factory,
                sessionConfiguration: CompositionCoverageURLProtocol.configuration()
            ).repositories(account: fixture.account, credential: fixture.credential)

            CompositionCoverageURLProtocol.setHTTP(
                statusCode: 200,
                body: Data("[{\"name\":\"bad\",\"owner\":{\"login\":\"bot\",\"type\":\"Bot\"}}]".utf8)
            )
            let badOwner = try await ForgeGitHubCloneCatalogLoader(
                adapterFactory: factory,
                sessionConfiguration: CompositionCoverageURLProtocol.configuration()
            ).repositories(account: fixture.account, credential: fixture.credential)

            CompositionCoverageURLProtocol.setNonHTTP(body: Data("[]".utf8))
            let nonHTTP = try await ForgeGitHubCloneCatalogLoader(
                adapterFactory: factory,
                sessionConfiguration: CompositionCoverageURLProtocol.configuration()
            ).repositories(account: fixture.account, credential: fixture.credential)

            CompositionCoverageURLProtocol.setHTTP(
                statusCode: 429,
                headers: ["retry-after": "60"],
                body: Data("[]".utf8)
            )
            let rateLimited = try await ForgeGitHubCloneCatalogLoader(
                adapterFactory: factory,
                sessionConfiguration: CompositionCoverageURLProtocol.configuration(),
                now: { fixture.now }
            ).repositories(account: fixture.account, credential: fixture.credential)
            await factory.sessionGate.recordCooldown(for: fixture.credential, until: nil)
            return normal.entries.count == 2 && relationships == [.owned, .organization]
                && completed && wrongCredential
                && [unavailable, badOwner, nonHTTP].allSatisfy { $0.entries.isEmpty && $0.completeness == .loadFailed }
                && rateLimited.entries.isEmpty
                && rateLimited.completeness == .rateLimited(until: fixture.now.addingTimeInterval(60))
        }

        // swiftlint:disable:next function_body_length
        private static func cloneServiceProof(
            _ fixture: CompositionCoverageFixture,
            environment: CompositionCoverageEnvironment
        ) async throws -> Bool {
            let services = environment.services
            await services.githubMutationState.sessionGate.setOffline(false)
            await services.githubMutationState.sessionGate.recordCooldown(for: fixture.credential, until: nil)
            CompositionCoverageURLProtocol.setHTTP(
                statusCode: 200,
                headers: ["x-github-request-id": "service-proof"],
                body: Data("[{\"name\":\"gitx\",\"owner\":{\"login\":\"hbmartin\",\"type\":\"User\"}}]".utf8)
            )
            let normalService = RepositoryForgeCloneProductionService(
                loader: environment.loader,
                loaderFactory: { services in
                    ForgeGitHubCloneCatalogLoader(
                        adapterFactory: services.githubReadAdapterFactory,
                        sessionConfiguration: CompositionCoverageURLProtocol.configuration()
                    )
                }
            )
            let catalogs = try await normalService.cloneCatalogs()
            let normal = catalogs.count == 1
                && catalogs[0].accountID == fixture.accountID
                && catalogs[0].repositories.map(\.relationship) == [.owned]
            NSLog(
                "[M2CompositionCoverage] clone-service catalogs=%llu accounts=%@ relationships=%@",
                catalogs.count,
                catalogs.map { String(describing: $0.accountID) }.joined(separator: ","),
                catalogs.flatMap { $0.repositories.map { String(describing: $0.relationship) } }.joined(separator: ",")
            )

            CompositionCoverageURLProtocol.setHTTP(
                statusCode: 403, headers: ["Retry-After": "0"], body: Data("{}".utf8)
            )
            let fallback = await unavailableCloneCatalog(normalService) == [.rateLimited(until: nil)]

            CompositionCoverageURLProtocol.setHTTP(
                statusCode: 429,
                headers: ["retry-after": "60"],
                body: Data("[]".utf8)
            )
            let rateService = RepositoryForgeCloneProductionService(
                loader: environment.loader,
                loaderFactory: { services in
                    ForgeGitHubCloneCatalogLoader(
                        adapterFactory: services.githubReadAdapterFactory,
                        sessionConfiguration: CompositionCoverageURLProtocol.configuration()
                    )
                }
            )
            let rateFailure = await unavailableCloneCatalog(rateService)
            let preflightRateLimit = await unavailableCloneCatalog(rateService)
            let ratePaused = rateFailure == preflightRateLimit && rateFailure?.count == 1 &&
                rateFailure?.first.map {
                    if case .rateLimited(.some) = $0 {
                        true
                    } else {
                        false
                    }
                } == true

            await services.githubMutationState.sessionGate.recordCooldown(for: fixture.credential, until: nil)
            await services.githubMutationState.sessionGate.setOffline(true)
            let offline = await unavailableCloneCatalog(normalService) == [.offline]
            await services.githubMutationState.sessionGate.setOffline(false)
            CompositionCoverageURLProtocol.setHTTP(
                statusCode: 403,
                headers: ["X-RateLimit-Remaining": "5"],
                body: Data(#"{"message":"You have exceeded a secondary rate limit."}"#.utf8)
            )
            let bodyThrottle = await unavailableCloneCatalog(rateService)?.first.map {
                if case .rateLimited(.some) = $0 {
                    true
                } else {
                    false
                }
            } == true
            await services.githubMutationState.sessionGate.recordCooldown(for: fixture.credential, until: nil)
            let terminalPage = (1 ... 100).map { index in
                #"{"name":"repo-\#(index)","owner":{"login":"hbmartin","type":"User"}}"#
            }.joined(separator: ",")
            CompositionCoverageURLProtocol.setHTTP(
                statusCode: 200,
                headers: ["X-RateLimit-Remaining": "0", "X-RateLimit-Reset": "4100000000"],
                body: Data("[\(terminalPage)]".utf8)
            )
            let lastPage = try await normalService.cloneCatalogs()
            let acceptedLastPage = lastPage.first?.repositories.count == 100 && lastPage.first?.completeness == .complete
            await services.githubMutationState.sessionGate.recordCooldown(for: fixture.credential, until: nil)
            CompositionCoverageURLProtocol.setHandler(nil)
            NSLog(
                "[M2CompositionCoverage] clone-service normal=%d fallback=%d ratePaused=%d offline=%d",
                normal,
                fallback,
                ratePaused,
                offline
            )
            let partial = try await partialCloneCatalogProof(fixture, environment: environment)
            return normal && fallback && ratePaused && offline && bodyThrottle && acceptedLastPage && partial
        }

        private static func unavailableCloneCatalog(
            _ service: RepositoryForgeCloneProductionService
        ) async -> [RepositoryForgeCloneCatalog.Completeness]? {
            do {
                _ = try await service.cloneCatalogs()
                return nil
            } catch let error as RepositoryForgeCloneCatalogUnavailable {
                return error.catalogs.map(\.completeness)
            } catch {
                return nil
            }
        }

        private static func partialCloneCatalogProof(
            _ fixture: CompositionCoverageFixture,
            environment: CompositionCoverageEnvironment
        ) async throws -> Bool {
            let services = environment.services
            let otherID = try ForgeAccountID(forge: fixture.repository.forge, value: "clone-other-account")
            let otherAccount = try await services.accountStore.addPersonalAccessToken(
                accountID: otherID,
                login: "another-user",
                credentialID: ForgeCredentialID("clone-other-credential"),
                kind: .classic,
                token: Data("clone-other-token".utf8),
                expiresAt: nil
            )
            let passed: Bool
            do {
                passed = try await verifyPartialCloneCatalogs(fixture, environment: environment, otherAccount: otherAccount)
            } catch {
                try await services.accountStore.removeAccount(otherID)
                throw error
            }
            try await services.accountStore.removeAccount(otherID)
            return passed
        }

        private static func verifyPartialCloneCatalogs(
            _ fixture: CompositionCoverageFixture,
            environment: CompositionCoverageEnvironment,
            otherAccount: ForgeAccount
        ) async throws -> Bool {
            let services = environment.services
            let otherID = otherAccount.id
            let reset = fixture.now.addingTimeInterval(60)
            let next = #"<https://api.github.com/user/repos?page=2>; rel="next""#
            defer { CompositionCoverageURLProtocol.setHandler(nil) }

            func service(at date: Date) -> RepositoryForgeCloneProductionService {
                RepositoryForgeCloneProductionService(
                    loader: environment.loader,
                    loaderFactory: { services in
                        ForgeGitHubCloneCatalogLoader(
                            adapterFactory: services.githubReadAdapterFactory,
                            sessionConfiguration: CompositionCoverageURLProtocol.configuration(),
                            now: { date }
                        )
                    },
                    now: { date }
                )
            }
            func installPages(allowSecondPage: Bool) {
                CompositionCoverageURLProtocol.setHandler { request in
                    guard let url = request.url,
                          let page = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                              .queryItems?.first(where: { $0.name == "page" })?.value
                    else { throw CompositionCoverageError.expected }
                    let other = request.value(forHTTPHeaderField: "Authorization") == "Bearer clone-other-token"
                    guard page == "1" || (allowSecondPage && !other && page == "2") else {
                        throw CompositionCoverageError.expected
                    }
                    let hasNextPage = !other && page == "1"
                    let name = other ? "unpaused" : "page-\(page)"
                    let headers = hasNextPage ? [
                        "Link": next,
                        "X-RateLimit-Remaining": "0",
                        "X-RateLimit-Reset": "1060",
                    ] : [:]
                    guard let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers)
                    else { throw CompositionCoverageError.expected }
                    let body = Data(#"[{"name":"\#(name)","owner":{"login":"octocat","type":"User"}}]"#.utf8)
                    return (body, response)
                }
            }

            installPages(allowSecondPage: false)
            let partial = try await service(at: fixture.now).cloneCatalogs()
            let limited = partial.first { $0.accountID == fixture.accountID }
            let independent = partial.first { $0.accountID == otherID }
            let otherGate = await services.githubMutationState.sessionGate.retainedCooldownDeadline(for: otherAccount.currentCredential.reference)
            guard limited?.repositories.map(\.repository.name) == ["page-1"],
                  limited?.completeness == .rateLimited(until: reset),
                  independent?.repositories.map(\.repository.name) == ["unpaused"],
                  independent?.completeness == .complete,
                  otherGate == nil
            else { return false }

            installPages(allowSecondPage: true)
            let reopened = try await service(at: reset).cloneCatalogs()
            let complete = reopened.first { $0.accountID == fixture.accountID }
            let retained = await services.githubMutationState.sessionGate.retainedCooldownDeadline(for: fixture.credential)
            let fullCatalog = complete?.repositories.map(\.repository.name) == ["page-1", "page-2"]
                && complete?.completeness == .complete
                && retained == nil
            let failures = try await verifyFailedClonePages(
                service: service(at: reset), fixture: fixture, otherID: otherID
            )
            let isolated = try await verifyCloneCatalogAccountFailures(
                fixture: fixture, environment: environment, otherID: otherID
            )
            return fullCatalog && failures && isolated
        }

        private static func verifyFailedClonePages(
            service: RepositoryForgeCloneProductionService,
            fixture: CompositionCoverageFixture,
            otherID: ForgeAccountID
        ) async throws -> Bool {
            let next = #"<https://api.github.com/user/repos?page=2>; rel="next""#
            let repository = Data(#"[{"name":"retained","owner":{"login":"octocat","type":"User"}}]"#.utf8)
            let failures: [(Int?, RepositoryForgeCloneCatalog.Completeness)] = [
                (503, RepositoryForgeCloneCatalog.Completeness.loadFailed),
                (200, .loadFailed),
                (401, .accessRejected),
                (nil, .offline),
            ]
            for (status, expected) in failures {
                CompositionCoverageURLProtocol.setHandler { request in
                    guard let url = request.url,
                          let page = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                              .queryItems?.first(where: { $0.name == "page" })?.value
                    else { throw CompositionCoverageError.expected }
                    let independent = request.value(forHTTPHeaderField: "Authorization") == "Bearer clone-other-token"
                    let failed = !independent && page == "2"
                    if failed && status == nil {
                        throw URLError(.notConnectedToInternet)
                    }
                    let headers = !failed && !independent ? ["Link": next] : [:]
                    guard let response = HTTPURLResponse(
                        url: url, statusCode: failed ? status ?? 200 : 200, httpVersion: "HTTP/1.1", headerFields: headers
                    ) else { throw CompositionCoverageError.expected }
                    return (failed ? Data("malformed response".utf8) : repository, response)
                }
                let catalogs = try await service.cloneCatalogs()
                let affected = catalogs.first { $0.accountID == fixture.accountID }
                let independent = catalogs.first { $0.accountID == otherID }
                guard affected?.completeness == expected,
                      affected?.repositories.map(\.repository.name) == (status == 401 ? [] : ["retained"]),
                      independent?.completeness == .complete,
                      independent?.repositories.map(\.repository.name) == ["retained"]
                else { return false }
            }
            return true
        }

        private static func verifyCloneCatalogAccountFailures(
            fixture: CompositionCoverageFixture,
            environment: CompositionCoverageEnvironment,
            otherID: ForgeAccountID
        ) async throws -> Bool {
            let entry = try RepositoryForgeCloneCatalog.Entry(repository: fixture.repository, relationship: .owned)
            let isolated = RepositoryForgeCloneProductionService(loader: environment.loader, loaderFactory: { _ in
                CompositionCloneCatalogLoader { account in
                    guard account.id == otherID else { throw URLError(.timedOut) }
                    return ForgeGitHubCloneCatalogLoad(entries: [entry], completeness: .complete)
                }
            })
            let catalogs = try await isolated.cloneCatalogs()
            guard catalogs.first(where: { $0.accountID == fixture.accountID })?.completeness == .loadFailed,
                  catalogs.first(where: { $0.accountID == otherID })?.repositories == [entry]
            else { return false }

            let cancelled = RepositoryForgeCloneProductionService(loader: environment.loader, loaderFactory: { _ in
                CompositionCloneCatalogLoader { _ in throw CancellationError() }
            })
            do {
                _ = try await cancelled.cloneCatalogs()
                return false
            } catch is CancellationError {
                return true
            }
        }

        // MARK: Proof helpers

        private static func reviewMutationFailuresArePreserved(
            context: ForgeGitHubPullRequestReviewMutationContext,
            at date: Date
        ) async throws -> Bool {
            let response = metadata(statusCode: 422, receivedAt: date)
            let rejected = GitHubMutationError.authoritative(
                [GitHubMutationProblem(authoritativeMessage: "Review is no longer actionable")], response
            )
            let missingProblem = GitHubMutationError.authoritative([], response)
            let immediateRetry = metadata(statusCode: 429, headers: ["Retry-After": "0"], receivedAt: date)
            let cases: [(GitHubMutationError, RepositoryPullRequestReviewServiceError)] = [
                (rejected, .authoritative("Review is no longer actionable")),
                (missingProblem, .authoritative(missingProblem.localizedDescription)),
                (.rateLimited(immediateRetry), .rateLimitedRetryAvailable),
                (.authorizationMismatch, .stalePullRequest),
                (.capabilityUnavailable, .unavailable),
                (.transportFailure, .authoritative(GitHubMutationError.transportFailure.localizedDescription)),
            ]
            for (error, expected) in cases {
                let mapped = await RepositoryPullRequestReviewProductionService.mutationFailure(error, context: context, at: date)
                guard mapped as? RepositoryPullRequestReviewServiceError == expected else { return false }
            }
            let otherCredential = try ForgeCredentialReference(
                accountID: ForgeAccountID(forge: context.account.id.forge, value: "unrelated-review-account"),
                credentialID: context.credential.credentialID,
                generation: context.credential.generation
            )
            let refusalDeadline = date.addingTimeInterval(60)
            let sharedDeadline = date.addingTimeInterval(600)
            let refusal = GitHubMutationError.cooldown(until: refusalDeadline)
            let gate = context.sessionGate
            await gate.recordCooldown(for: otherCredential, until: sharedDeadline.addingTimeInterval(60))
            let isolatedRefusal = await RepositoryPullRequestReviewProductionService.mutationFailure(refusal, context: context, at: date)
            await gate.recordCooldown(for: context.credential, until: sharedDeadline)
            await gate.setOffline(true)
            let sharedRefusal = await RepositoryPullRequestReviewProductionService.mutationFailure(refusal, context: context, at: date)
            await gate.setOffline(false)
            await gate.recordCooldown(for: context.credential, until: nil)
            await gate.recordCooldown(for: otherCredential, until: nil)
            return isolatedRefusal as? RepositoryPullRequestReviewServiceError == .rateLimited(until: refusalDeadline)
                && sharedRefusal as? RepositoryPullRequestReviewServiceError == .rateLimited(until: sharedDeadline)
        }

        private static func cancelledCloneResponseQuotaProof(
            _ fixture: CompositionCoverageFixture,
            environment: CompositionCoverageEnvironment
        ) async throws -> Bool {
            let factory = isolatedCloneAdapterFactory(fixture: fixture, environment: environment)
            let loader = ForgeGitHubCloneCatalogLoader(adapterFactory: factory, now: { fixture.now }) { _, request in
                guard let url = request.url,
                      let response = HTTPURLResponse(url: url, statusCode: 429, httpVersion: nil, headerFields: ["Retry-After": "60"])
                else { throw CompositionCoverageError.expected }
                withUnsafeCurrentTask { $0?.cancel() }
                return (Data(), response)
            }
            let task = Task { try await loader.repositories(account: fixture.account, credential: fixture.credential) }
            do {
                _ = try await task.value
                return false
            } catch is CancellationError {
                let retry = ForgeGitHubCloneCatalogLoader(adapterFactory: factory, now: { fixture.now }) { _, _ in
                    throw CompositionCoverageError.expected
                }
                let load = try await retry.repositories(account: fixture.account, credential: fixture.credential)
                guard load.entries.isEmpty, load.completeness == .rateLimited(until: fixture.now.addingTimeInterval(60)) else {
                    return false
                }
                return try await cancelledSuccessfulClonePages(fixture: fixture, environment: environment)
            }
        }

        private static func isolatedCloneAdapterFactory(
            fixture: CompositionCoverageFixture, environment: CompositionCoverageEnvironment
        ) -> ForgeGitHubReadAdapterFactory {
            ForgeGitHubReadAdapterFactory(credentialAuthority: ForgeGitHubReadCredentialAuthority(
                accountStore: environment.services.accountStore,
                now: { fixture.now }
            ))
        }

        private static func cancelledSuccessfulClonePages(
            fixture: CompositionCoverageFixture, environment: CompositionCoverageEnvironment
        ) async throws -> Bool {
            let expired = fixture.now
            let newer = expired.addingTimeInterval(90)
            let cases: [(Bool, Date?, Date?)] = [
                (true, nil, nil),
                (false, nil, expired),
                (true, newer, newer),
            ]
            for (validPage, newDeadline, expected) in cases {
                let factory = isolatedCloneAdapterFactory(fixture: fixture, environment: environment)
                let gate = factory.sessionGate
                await gate.recordCooldown(for: fixture.credential, until: expired)
                let loader = ForgeGitHubCloneCatalogLoader(adapterFactory: factory, now: { fixture.now }) { _, request in
                    guard let url = request.url,
                          let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)
                    else { throw CompositionCoverageError.expected }
                    if let newDeadline {
                        await gate.recordCooldown(for: fixture.credential, until: newDeadline)
                    }
                    withUnsafeCurrentTask { $0?.cancel() }
                    return (Data((validPage ? "[]" : "malformed page").utf8), response)
                }
                let task = Task { try await loader.repositories(account: fixture.account, credential: fixture.credential) }
                do {
                    _ = try await task.value
                    return false
                } catch is CancellationError {
                    let retained = await gate.retainedCooldownDeadline(for: fixture.credential)
                    guard retained == expected else { return false }
                }
            }
            return true
        }

        private static func cloneKeychainRecheckProof(
            _ fixture: CompositionCoverageFixture,
            environment: CompositionCoverageEnvironment
        ) async throws -> Bool {
            let entry = try RepositoryForgeCloneCatalog.Entry(repository: fixture.repository, relationship: .owned)
            do {
                let alternateForge = try ForgeIdentity(kind: .gitLab, origin: ForgeOrigin(host: "gitlab.example"))
                let unrelatedID = try ForgeAccountID(forge: alternateForge, value: "unrelated")
                _ = try RepositoryForgeCloneCatalog(
                    accountID: unrelatedID, accountDisplayName: "Unrelated", credentialSource: .fineGrainedPersonalAccessToken, repositories: [entry],
                    credentialReadFailure: .interactionNotAllowed(operation: .read)
                )
                return false
            } catch ForgePullRequestWorkflowError.mismatchedForge {
                // Read-only display still requires the catalog and its rows to belong to the same Forge.
            }
            let store = environment.services.accountStore
            let otherID = try ForgeAccountID(forge: fixture.accountID.forge, value: "unaffected-keychain-account")
            let deadline = fixture.now.addingTimeInterval(60)
            try await store.addPersonalAccessToken(
                accountID: otherID, login: "other", credentialID: ForgeCredentialID("other-keychain-account"),
                kind: .fineGrained, token: Data("other-test-token".utf8), expiresAt: nil
            )
            guard try await verifyReadOnlyCloneRechecks(
                fixture: fixture, environment: environment, entry: entry, otherID: otherID, deadline: deadline
            )
            else { return false }

            let recoveredService = RepositoryForgeCloneProductionService(loader: environment.loader, loaderFactory: { _ in
                CompositionCloneCatalogLoader { _ in ForgeGitHubCloneCatalogLoad(entries: [entry], completeness: .complete) }
            })
            let recovered = try await recoveredService.cloneCatalogs().first { $0.accountID == fixture.accountID }
            guard recovered?.repositories == [entry], recovered?.requiresCredentialVerification == false else { return false }
            let rejectedInvalid = try await cloneInvalidStoredCredentialProof(
                fixture: fixture, environment: environment, entry: entry, otherID: otherID
            )

            let replacedService = RepositoryForgeCloneProductionService(loader: environment.loader, loaderFactory: { _ in
                CompositionCloneCatalogLoader { account in
                    if account.id == fixture.accountID {
                        try await store.replaceCredential(
                            expectedReference: fixture.credential, credentialID: ForgeCredentialID("replacement-keychain-token"),
                            source: .fineGrainedPersonalAccessToken, expiresAt: nil,
                            secrets: ForgeCredentialSecretMaterial(accessToken: Data("replacement-token".utf8))
                        )
                    }
                    return ForgeGitHubCloneCatalogLoad(entries: [entry], completeness: .complete)
                }
            })
            let replaced = try await replacedService.cloneCatalogs().first { $0.accountID == fixture.accountID }
            return rejectedInvalid && replaced?.repositories == [] && replaced?.completeness == .credentialChanged
        }

        private static func verifyReadOnlyCloneRechecks(
            fixture: CompositionCoverageFixture, environment: CompositionCoverageEnvironment,
            entry: RepositoryForgeCloneCatalog.Entry, otherID: ForgeAccountID, deadline: Date
        ) async throws -> Bool {
            let keychain = environment.keychain
            defer { keychain.setUnavailableRead(for: nil) }
            let unexpected = ForgeKeychainError.unexpectedStatus(operation: .read, status: -1)
            let cases: [(ForgeKeychainError, RepositoryForgeCloneCatalog.Completeness, String?)] = [
                (.interactionNotAllowed(operation: .read), .rateLimited(until: deadline), "full repository list"),
                (.authorizationFailed(operation: .read), .connectionLost, "connection was lost"),
                (unexpected, .offline, "GitX is offline"),
                (unexpected, .loadFailed, "couldn’t load the full repository list"),
                (unexpected, .complete, nil),
            ]
            for (failure, completeness, failureMessage) in cases {
                let service = RepositoryForgeCloneProductionService(loader: environment.loader, loaderFactory: { _ in
                    CompositionCloneCatalogLoader { account in
                        if account.id == fixture.accountID {
                            keychain.setUnavailableRead(for: fixture.accountID, failure: failure)
                            return ForgeGitHubCloneCatalogLoad(
                                entries: [entry], completeness: completeness,
                                retryNotBefore: completeness == .complete ? nil : deadline
                            )
                        }
                        return ForgeGitHubCloneCatalogLoad(entries: [entry], completeness: .complete)
                    }
                })
                let catalogs = try await service.cloneCatalogs()
                let independent = catalogs.first { $0.accountID == otherID }
                guard let affected = catalogs.first(where: { $0.accountID == fixture.accountID }),
                      affected.repositories == [entry], affected.credentialReadFailure == failure,
                      independent?.repositories == [entry], independent?.requiresCredentialVerification == false,
                      let notice = RepositoryForgeCloneCatalogPresenter.notice(for: affected, at: fixture.now),
                      notice.contains("Keychain"),
                      notice.contains("Reopen the clone picker after") == (completeness != .complete),
                      failureMessage.map({ notice.contains($0) }) ?? !notice.contains("repository list"),
                      notice.contains("Unlock Keychain") == (failure == .interactionNotAllowed(operation: .read))
                else { return false }
            }
            return true
        }

        private static func cloneInvalidStoredCredentialProof(
            fixture: CompositionCoverageFixture, environment: CompositionCoverageEnvironment,
            entry: RepositoryForgeCloneCatalog.Entry, otherID: ForgeAccountID
        ) async throws -> Bool {
            let keychain = environment.keychain
            let key = try ForgeAccountStore.keychainAccountKey(for: fixture.accountID)
            let otherKey = try ForgeAccountStore.keychainAccountKey(for: otherID)
            guard let original = try keychain.data(for: key),
                  let otherAccount = try keychain.data(for: otherKey)
            else { return false }
            defer { try? keychain.replace(original, for: key) }
            for badRecord in [Data("malformed credential".utf8), otherAccount] {
                try keychain.replace(original, for: key)
                let service = RepositoryForgeCloneProductionService(loader: environment.loader, loaderFactory: { _ in
                    CompositionCloneCatalogLoader { account in
                        if account.id == fixture.accountID {
                            try keychain.replace(badRecord, for: key)
                        }
                        return ForgeGitHubCloneCatalogLoad(entries: [entry], completeness: .complete)
                    }
                })
                let catalogs = try await service.cloneCatalogs()
                let affected = catalogs.first { $0.accountID == fixture.accountID }
                let independent = catalogs.first { $0.accountID == otherID }
                guard let affected, affected.repositories.isEmpty, !affected.requiresCredentialVerification,
                      affected.completeness == .invalidStoredCredential,
                      independent?.repositories == [entry], independent?.requiresCredentialVerification == false,
                      RepositoryForgeCloneCatalogPresenter.accountTitle(for: affected).hasSuffix(" (Invalid Credential)"),
                      let notice = RepositoryForgeCloneCatalogPresenter.notice(for: affected, at: fixture.now),
                      notice.contains("stored Credential is invalid"), notice.contains("Settings")
                else { return false }
            }
            return true
        }

        private static func clonePageFailureCauseProof(
            _ fixture: CompositionCoverageFixture,
            environment: CompositionCoverageEnvironment
        ) async throws -> Bool {
            let factory = isolatedCloneAdapterFactory(fixture: fixture, environment: environment)
            let gate = factory.sessionGate
            let deadline = fixture.now.addingTimeInterval(60)
            let exhausted = ForgeGitHubCloneCatalogLoader(adapterFactory: factory, now: { fixture.now }) { _, request in
                guard let url = request.url else { throw CompositionCoverageError.expected }
                let isFirstPage = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.contains {
                    $0.name == "page" && $0.value == "1"
                } == true
                let headers = isFirstPage ? ["Link": #"<https://api.github.com/user/repos?page=2>; rel="next""#] : [
                    "X-RateLimit-Remaining": "0", "X-RateLimit-Reset": String(Int(deadline.timeIntervalSince1970)),
                ]
                guard let response = HTTPURLResponse(url: url, statusCode: isFirstPage ? 200 : 503, httpVersion: nil, headerFields: headers)
                else { throw CompositionCoverageError.expected }
                let rows = isFirstPage ? Data(#"[{"name":"kept","owner":{"login":"octocat","type":"User"}}]"#.utf8) : Data()
                return (rows, response)
            }
            let limited = try await exhausted.repositories(account: fixture.account, credential: fixture.credential)
            let recorded = await gate.retainedCooldownDeadline(for: fixture.credential)
            await gate.recordCooldown(for: fixture.credential, until: nil)
            guard limited.entries.map(\.repository.name) == ["kept"], limited.completeness == .loadFailed,
                  limited.retryNotBefore == deadline, recorded == deadline
            else { return false }

            let networkLoss = ForgeGitHubCloneCatalogLoader(adapterFactory: factory, now: { fixture.now }) { _, _ in
                await gate.recordCooldown(for: fixture.credential, until: deadline)
                throw URLError(.networkConnectionLost)
            }
            let lost = try await networkLoss.repositories(account: fixture.account, credential: fixture.credential)
            await gate.recordCooldown(for: fixture.credential, until: nil)
            let malformed = ForgeGitHubCloneCatalogLoader(adapterFactory: factory, now: { fixture.now }) { _, request in
                guard let url = request.url,
                      let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: [
                          "X-RateLimit-Remaining": "0", "X-RateLimit-Reset": String(Int(deadline.timeIntervalSince1970)),
                      ])
                else { throw CompositionCoverageError.expected }
                await gate.setOffline(true)
                return (Data("malformed catalog".utf8), response)
            }
            let failed = try await malformed.repositories(account: fixture.account, credential: fixture.credential)
            let offline = try await malformed.repositories(account: fixture.account, credential: fixture.credential)
            let offlineNotice = RepositoryForgeCloneCatalogPresenter.notice(
                for: offline.completeness, retryNotBefore: offline.retryNotBefore, at: fixture.now
            )
            let lostNotice = RepositoryForgeCloneCatalogPresenter.notice(
                for: lost.completeness, retryNotBefore: lost.retryNotBefore, at: fixture.now
            )
            return lost.completeness == .connectionLost && lost.retryNotBefore == deadline
                && failed.completeness == .loadFailed && failed.retryNotBefore == deadline
                && offline.completeness == .offline && offline.retryNotBefore == deadline
                && offlineNotice?.contains("Reconnect, then reopen the clone picker after") == true
                && lostNotice?.contains("Check your connection, then reopen the clone picker after") == true
                && cloneCatalogNoticeVariants(at: fixture.now, deadline: deadline)
        }

        private static func cloneCatalogNoticeVariants(at now: Date, deadline: Date) -> Bool {
            let cases: [(RepositoryForgeCloneCatalog.Completeness, String?)] = [
                (.complete, nil),
                (.rateLimited(until: deadline), "Reopen the clone picker after"),
                (.rateLimited(until: now), "Reopen the clone picker to try again."),
                (.offline, "Reconnect, then reopen the clone picker after"),
                (.connectionLost, "Check your connection, then reopen the clone picker after"),
                (.loadFailed, "couldn’t load the full repository list"),
                (.accessRejected, "repository access in Settings"),
                (.credentialChanged, "Credential changed"),
                (.credentialRemoved, "Credential was removed"),
                (.invalidStoredCredential, "stored Credential is invalid"),
            ]
            return cases.allSatisfy { completeness, expected in
                let notice = RepositoryForgeCloneCatalogPresenter.notice(
                    for: completeness, retryNotBefore: deadline, at: now
                )
                guard let expected else { return notice == nil }
                return notice?.contains(expected) == true
            }
        }

        private static func offlineOverlayCooldownProof(
            _ fixture: CompositionCoverageFixture, environment: CompositionCoverageEnvironment
        ) async throws -> Bool {
            guard let database = environment.services.database,
                  let account = try await environment.services.accountStore.credential(for: fixture.accountID)?.account
            else { return false }
            let credential = account.currentCredential.reference
            let factory = isolatedCloneAdapterFactory(fixture: fixture, environment: environment)
            let gate = factory.sessionGate
            let deadline = fixture.now.addingTimeInterval(60)
            await gate.recordCooldown(for: credential, until: deadline)
            await gate.setOffline(true)
            let adapter = try factory.makeAdapter(
                for: credential, sessionConfiguration: CompositionCoverageURLProtocol.configuration()
            )
            let partition = try ForgeRepositoryPartitionKey(
                cachePartition: .account(fixture.accountID), repository: fixture.repository
            )
            let context = RepositoryForgeOverlayContext(
                access: .account(login: account.login),
                authentication: .credential(credential),
                reader: GitHubRepositoryForgeOverlayReader(repository: fixture.repository, adapter: adapter, now: { deadline }),
                cache: SQLiteRepositoryForgeOverlayCache(database: database, partition: partition),
                cooldowns: ForgeCredentialCooldownRegistry(sessionGate: gate)
            )
            let bootstrap = RepositoryForgeOverlayBootstrap.ready(fixture.repository, context)
            let paused = RepositoryForgeOverlayLoader(bootstrap: bootstrap, now: { fixture.now })
            let request = RepositoryForgeOverlayRemoteRequest(reason: .manual, cycle: 1)
            do {
                _ = try await paused.refreshRepositoryFacts(request: request)
                return false
            } catch RepositoryForgeOverlayLoadError.rateLimited(until: deadline) {}

            let expired = RepositoryForgeOverlayLoader(bootstrap: bootstrap, now: { deadline })
            do {
                _ = try await expired.refreshRepositoryFacts(request: request)
                return false
            } catch GitHubReadError.transportFailure {}

            defer { CompositionCoverageURLProtocol.setHandler(nil) }
            try CompositionCoverageURLProtocol.setHTTP(statusCode: 200, body: repositoryFactsBody())
            await gate.setOffline(false)
            let refreshed = try await expired.refreshRepositoryFacts(
                request: RepositoryForgeOverlayRemoteRequest(reason: .manual, cycle: 2)
            )
            let retained = await gate.retainedCooldownDeadline(for: credential)
            let cached = try await expired.cachedRepositoryFacts()
            return refreshed.value.description == .available("GitX")
                && cached?.value == refreshed.value && retained == nil
        }

        private static func metadata(
            statusCode: Int,
            headers: [String: String] = [:],
            receivedAt: Date
        ) -> GitHubResponseMetadata {
            GitHubResponseMetadata(
                statusCode: statusCode,
                requestID: headers["x-github-request-id"],
                rateLimit: GitHubRateLimitParser.parse(
                    statusCode: statusCode,
                    headers: headers,
                    receivedAt: receivedAt
                )
            )
        }

        private static func repositoryFactsBody() throws -> Data {
            try JSONSerialization.data(withJSONObject: [
                "data": [
                    "repository": [
                        "__typename": "Repository",
                        "id": "composition-repository",
                        "name": "gitx",
                        "nameWithOwner": "hbmartin/gitx",
                        "owner": ["__typename": "User", "login": "hbmartin"],
                        "defaultBranchRef": ["__typename": "Ref", "name": "main"],
                        "description": "GitX",
                        "repositoryTopics": [
                            "__typename": "RepositoryTopicConnection",
                            "totalCount": 0,
                            "pageInfo": [
                                "__typename": "PageInfo",
                                "hasPreviousPage": false,
                                "startCursor": NSNull(),
                                "hasNextPage": false,
                                "endCursor": NSNull(),
                            ],
                            "nodes": [],
                        ],
                        "visibility": "PUBLIC",
                        "isArchived": false,
                        "isFork": false,
                        "viewerPermission": "WRITE",
                        "viewerCanAdminister": false,
                        "viewerCanCreateIssues": true,
                        "viewerCanUpdateTopics": false,
                        "parent": NSNull(),
                    ],
                ],
            ])
        }

        private static func bitProof(_ conditions: [Bool]) -> UInt64 {
            conditions.enumerated().reduce(into: UInt64(0)) { proof, condition in
                if condition.element {
                    proof |= UInt64(1) << UInt64(condition.offset)
                }
            }
        }

        private static func throwsComposition(
            _ expected: ForgeGitHubPullRequestCompositionError,
            operation: () throws -> Void
        ) -> Bool {
            do {
                try operation()
                return false
            } catch {
                return error as? ForgeGitHubPullRequestCompositionError == expected
            }
        }

        private static func throwsCompositionAsync(
            _ expected: ForgeGitHubPullRequestCompositionError,
            operation: () async throws -> Void
        ) async -> Bool {
            do {
                try await operation()
                return false
            } catch {
                return error as? ForgeGitHubPullRequestCompositionError == expected
            }
        }

        private static func throwsAnyAsync(operation: () async throws -> Void) async -> Bool {
            do {
                try await operation()
                return false
            } catch {
                return true
            }
        }

        private static func throwsAny(operation: () throws -> Void) -> Bool {
            do {
                try operation()
                return false
            } catch {
                return true
            }
        }
    }

    private nonisolated struct CompositionCoverageFixture: Sendable {
        let now = Date(timeIntervalSince1970: 1000)
        let repository: ForgeRepositoryIdentity
        let accountID: ForgeAccountID
        let credential: ForgeCredentialReference
        let account: ForgeAccount

        init() throws {
            let forge = try ForgeIdentity(kind: .github, origin: ForgeOrigin(host: "github.com"))
            repository = try ForgeRepositoryIdentity(forge: forge, owner: "hbmartin", name: "gitx")
            accountID = try ForgeAccountID(forge: forge, value: "composition-coverage")
            credential = try ForgeCredentialReference(
                accountID: accountID,
                credentialID: ForgeCredentialID("composition-fine-grained"),
                generation: ForgeCredentialGeneration(1)
            )
            account = try ForgeAccount(
                id: accountID,
                login: "octocat",
                currentCredential: ForgeCredentialMetadata(
                    reference: credential,
                    source: .fineGrainedPersonalAccessToken
                )
            )
        }

        func account(generation: UInt64) throws -> ForgeAccount {
            let reference = try ForgeCredentialReference(
                accountID: accountID,
                credentialID: ForgeCredentialID("composition-rotated"),
                generation: ForgeCredentialGeneration(generation)
            )
            return try ForgeAccount(
                id: accountID,
                login: account.login,
                currentCredential: ForgeCredentialMetadata(
                    reference: reference,
                    source: .fineGrainedPersonalAccessToken
                )
            )
        }

        func unverifiedCapability(
            operation: ForgeOperation
        ) throws -> (ForgeCapabilityKey, ForgeOperationCapability, ForgeUnverifiedWriteAttempt) {
            let permissions = try ForgePermissionEvidence(
                credential: credential,
                repository: repository,
                freshness: .current,
                grants: ForgeRepositoryPermission.allCases.map {
                    ForgePermissionGrant(permission: $0, authority: .unknown)
                }
            )
            let access = ForgeRepositoryAccessEvidence(
                credential: credential,
                repository: repository,
                freshness: .current,
                status: .granted,
                role: .known(.write)
            )
            let capability = ForgeCapabilityEvaluator.capability(
                account: account,
                repository: repository,
                operation: operation,
                operationSupported: true,
                credentialAvailability: .available,
                now: now,
                permissionEvidence: permissions,
                accessEvidence: access,
                promotions: ForgeCapabilityPromotionLedger()
            )
            guard case let .unverifiedWrite(attempt) = capability else {
                throw CompositionCoverageError.expected
            }
            return (attempt.key, capability, attempt)
        }
    }

    private struct CompositionCoverageEnvironment {
        let services: ForgeApplicationServices
        let loader: ForgeApplicationServiceLoader
        let keychain: CompositionCoverageKeychain
        let root: URL
        let defaultsSuite: String

        static func make(fixture: CompositionCoverageFixture) async throws -> Self {
            let root = GitXTestGitEnvironment.temporaryDirectory
                .appendingPathComponent("GitX-M2-Composition-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let defaultsSuite = "GitX-M2-Composition-\(UUID().uuidString)"
            guard let defaults = UserDefaults(suiteName: defaultsSuite) else {
                throw CompositionCoverageError.expected
            }
            let keychain = CompositionCoverageKeychain()
            let accountStore = ForgeAccountStore(keychain: keychain)
            _ = try await accountStore.addPersonalAccessToken(
                accountID: fixture.accountID,
                login: fixture.account.login,
                credentialID: fixture.credential.credentialID,
                kind: .fineGrained,
                token: Data("local-composition-token".utf8),
                expiresAt: nil,
                authorizationEvidence: .githubFineGrainedNotIntrospectable
            )
            let otherForge = try ForgeIdentity(kind: .gitLab, origin: ForgeOrigin(host: "gitlab.example"))
            let otherAccount = try ForgeAccountID(forge: otherForge, value: "filtered-account")
            _ = try await accountStore.addPersonalAccessToken(
                accountID: otherAccount,
                login: "filtered",
                credentialID: ForgeCredentialID("filtered-token"),
                kind: .fineGrained,
                token: Data("filtered-local-token".utf8),
                expiresAt: nil
            )
            let removedAccount = try ForgeAccountID(forge: otherForge, value: "removed-account")
            _ = try await accountStore.addPersonalAccessToken(
                accountID: removedAccount,
                login: "removed",
                credentialID: ForgeCredentialID("removed-token"),
                kind: .fineGrained,
                token: Data("removed-local-token".utf8),
                expiresAt: nil
            )
            try await accountStore.removeAccount(removedAccount)

            let database = try ForgeSQLiteStore(configuration: ForgeSQLiteConfiguration(
                databaseURL: root.appendingPathComponent("Forge.sqlite3"),
                recoveryDirectoryURL: root.appendingPathComponent("Recovery", isDirectory: true)
            ))
            let cleaner = ForgeRepositoryBindingAccountCleaner(userDefaults: defaults)
            let deferred = ForgeDeferredAccountCleanupStore(forgeDirectory: root)
            let add = ForgeAddAccountCoordinator(
                accountStore: accountStore,
                cliBroker: GitHubCLIAccountBroker(runner: SystemForgeCLICommandRunner())
            )
            let removal = ForgeAccountRemovalCoordinator(
                accountStore: accountStore,
                persistenceCleaner: database,
                bindingCleaner: cleaner,
                avatarCleaner: PreservingSharedForgeAvatarCleaner()
            )
            let sessionGate = GitHubMutationSessionGate()
            let adapterFactory = ForgeGitHubReadAdapterFactory(
                credentialAuthority: ForgeGitHubReadCredentialAuthority(
                    accountStore: accountStore,
                    now: { fixture.now }
                ),
                sessionGate: sessionGate
            )
            let services = ForgeApplicationServices(
                dataAvailability: .available(database),
                accountStore: accountStore,
                addAccountCoordinator: add,
                removalCoordinator: removal,
                githubReadAdapterFactory: adapterFactory,
                githubMutationState: ForgeGitHubMutationStateStore(sessionGate: sessionGate),
                githubMutationNetworkMonitor: nil,
                refreshCoordinator: nil,
                deferredAccountCleanup: deferred
            )
            return Self(
                services: services,
                loader: ForgeApplicationServiceLoader { services },
                keychain: keychain,
                root: root,
                defaultsSuite: defaultsSuite
            )
        }

        func cleanup() async {
            await services.database?.close()
            UserDefaults.standard.removePersistentDomain(forName: defaultsSuite)
            try? FileManager.default.removeItem(at: root)
            CompositionCoverageURLProtocol.setHandler(nil)
        }
    }

    private nonisolated enum CompositionCoverageError: Error {
        case expected
    }

    private nonisolated struct CompositionCloneCatalogLoader: ForgeGitHubCloneCatalogLoading {
        let load: @Sendable (ForgeAccount) async throws -> ForgeGitHubCloneCatalogLoad

        func repositories(
            account: ForgeAccount,
            credential _: ForgeCredentialReference
        ) async throws -> ForgeGitHubCloneCatalogLoad {
            try await load(account)
        }
    }

    // swift6-safety-justification: The lock serializes every in-memory fake Keychain operation.
    private final nonisolated class CompositionCoverageKeychain: ForgeCredentialKeychain, @unchecked Sendable {
        private let lock = NSLock()
        private var storage: [String: Data] = [:]
        private var unavailableRead: (key: String, failure: ForgeKeychainError)?

        func setUnavailableRead(for accountID: ForgeAccountID?, failure: ForgeKeychainError = .authorizationFailed(operation: .read)) {
            lock.lock()
            defer { lock.unlock() }
            unavailableRead = accountID.flatMap { try? ForgeAccountStore.keychainAccountKey(for: $0) }
                .map { ($0, failure) }
        }

        func data(for accountKey: String) throws -> Data? {
            lock.lock()
            defer { lock.unlock() }
            if let unavailableRead, unavailableRead.key == accountKey {
                throw unavailableRead.failure
            }
            return storage[accountKey]
        }

        func allItems() throws -> [ForgeKeychainItem] {
            lock.lock()
            defer { lock.unlock() }
            return storage.map(ForgeKeychainItem.init(accountKey:data:))
        }

        func replace(_ data: Data, for accountKey: String) throws {
            lock.lock()
            defer { lock.unlock() }
            storage[accountKey] = data
        }

        func remove(accountKey: String) throws {
            lock.lock()
            defer { lock.unlock() }
            storage[accountKey] = nil
        }
    }

    // swift6-safety-justification: URLProtocol callbacks read one handler protected by the static lock.
    private final nonisolated class CompositionCoverageURLProtocol: URLProtocol, @unchecked Sendable {
        typealias Handler = @Sendable (URLRequest) throws -> (Data, URLResponse)

        private static let lock = NSLock()
        // swift6-safety-justification: Every read and write of the shared handler is serialized by lock.
        private nonisolated(unsafe) static var handler: Handler?

        static func configuration() -> URLSessionConfiguration {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [CompositionCoverageURLProtocol.self]
            configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
            configuration.urlCache = nil
            return configuration
        }

        static func setHTTP(
            statusCode: Int,
            headers: [String: String] = [:],
            body: Data
        ) {
            setHandler { request in
                guard let url = request.url,
                      let response = HTTPURLResponse(
                          url: url,
                          statusCode: statusCode,
                          httpVersion: "HTTP/1.1",
                          headerFields: headers
                      )
                else {
                    throw CompositionCoverageError.expected
                }
                return (body, response)
            }
        }

        static func setNonHTTP(body: Data) {
            setHandler { request in
                guard let url = request.url else {
                    throw CompositionCoverageError.expected
                }
                return (body, URLResponse(
                    url: url,
                    mimeType: "application/json",
                    expectedContentLength: body.count,
                    textEncodingName: "utf-8"
                ))
            }
        }

        static func setHandler(_ value: Handler?) {
            lock.lock()
            defer { lock.unlock() }
            handler = value
        }

        override class func canInit(with request: URLRequest) -> Bool {
            request.url?.host?.lowercased() == "api.github.com"
        }

        override class func canonicalRequest(for request: URLRequest) -> URLRequest {
            request
        }

        override func startLoading() {
            Self.lock.lock()
            let handler = Self.handler
            Self.lock.unlock()
            guard let handler else {
                client?.urlProtocol(self, didFailWithError: CompositionCoverageError.expected)
                return
            }
            do {
                let (data, response) = try handler(request)
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: data)
                client?.urlProtocolDidFinishLoading(self)
            } catch {
                client?.urlProtocol(self, didFailWithError: error)
            }
        }

        override func stopLoading() {}
    }

    // swift6-safety-justification: The semaphores serialize the deterministic request rendezvous.
    private final nonisolated class CompositionCoverageHTTPResponseGate: @unchecked Sendable {
        private let body: Data
        private let started = DispatchSemaphore(value: 0)
        private let released = DispatchSemaphore(value: 0)

        init(body: Data) {
            self.body = body
        }

        func waitUntilStarted() async -> Bool {
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async { [started] in
                    continuation.resume(returning: started.wait(timeout: .now() + 5) == .success)
                }
            }
        }

        func release() {
            released.signal()
        }

        func response(for request: URLRequest) throws -> (Data, URLResponse) {
            guard let url = request.url,
                  let response = HTTPURLResponse(
                      url: url,
                      statusCode: 200,
                      httpVersion: "HTTP/1.1",
                      headerFields: ["x-github-request-id": "credential-freshness-proof"]
                  )
            else {
                throw CompositionCoverageError.expected
            }
            started.signal()
            guard released.wait(timeout: .now() + 5) == .success else {
                throw CompositionCoverageError.expected
            }
            return (body, response)
        }
    }
#endif
