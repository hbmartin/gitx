import Foundation
import OSLog // swiftlint:disable:this unused_import -- Logger requires OSLog.

/// Builds the error GitX presents when ObjectiveGit cannot open a repository.
/// PBGitRepository.m keeps the open itself and asks this type for the error.
@objc(PBRepositoryOpenFailure)
final nonisolated class RepositoryOpenFailure: NSObject {
    private static let logger = Logger(subsystem: "com.gitx.gitx", category: "RepositoryOpen")

    /// ObjectiveGit refuses SHA-256 repositories with libgit2's "not
    /// supported" code, which it uses for nothing else when opening.
    static let unsupportedFormatCode = Int(GIT_ENOTSUPPORTED.rawValue)

    @objc(errorForRepositoryURL:underlyingError:)
    static func error(for repositoryURL: URL, underlyingError: Error?) -> NSError {
        let description = NSLocalizedString("Repository initialization failed", comment: "")
        let underlying = underlyingError as NSError?
        guard let underlying, underlying.domain == GTGitErrorDomain, underlying.code == unsupportedFormatCode else {
            logger.notice(
                "Repository could not be opened domain=\(underlying?.domain ?? "none", privacy: .public) code=\(underlying?.code ?? 0, privacy: .public)"
            )
            return NSError.pb_error(
                withDescription: description,
                failureReason: String(
                    format: NSLocalizedString("%@ does not appear to be a git repository.", comment: ""),
                    repositoryURL.path
                ),
                underlyingError: underlying
            ) as NSError
        }

        logger.notice("Repository uses SHA-256 object IDs, which GitX cannot open yet")
        // NSApp.presentError shows only the description and the recovery
        // suggestion, so the suggestion carries the explanation as well.
        let suggestion = String(
            format: NSLocalizedString(
                "“%@” uses SHA-256 object IDs, which Half Dark doesn’t support yet. You can still work with it using Git in Terminal.",
                comment: "Recovery suggestion when opening a SHA-256 repository"
            ),
            repositoryURL.lastPathComponent
        )
        return NSError.pb_error(
            withDescription: description,
            failureReason: String(
                format: NSLocalizedString(
                    "%@ uses SHA-256 object IDs, which Half Dark doesn’t support yet.",
                    comment: "Failure reason when opening a SHA-256 repository"
                ),
                repositoryURL.path
            ),
            underlyingError: underlying,
            userInfo: [NSLocalizedRecoverySuggestionErrorKey: suggestion]
        ) as NSError
    }
}
