import Foundation

/// The comparison the Flow tab represents, and whether loading it failed.
///
/// The tab loads a selection only when it differs from the one it shows, so
/// a reload of the same commit is not repeated. A failed load stays
/// represented, so that selecting it again retries, and an index refresh
/// retries a failed review of uncommitted changes, whose cause the refresh
/// may have fixed.
public struct HistoryFlowRequestState: Equatable, Sendable {
    public private(set) var request: HistoryFlowRevisionRequest?
    public private(set) var hasFailed = false

    public init() {}

    /// Whether `request` needs loading: it is not the one represented, or
    /// loading that one failed. It becomes the represented request.
    public mutating func admit(_ request: HistoryFlowRevisionRequest) -> Bool {
        guard request != self.request || hasFailed else { return false }
        self.request = request
        hasFailed = false
        return true
    }

    /// Notes that loading the represented request failed.
    public mutating func noteFailure() {
        hasFailed = request != nil
    }

    /// Represents nothing, as when the Flow tab is hidden or shows a message.
    public mutating func clear() {
        self = HistoryFlowRequestState()
    }

    /// The request an index refresh reloads: the represented review of
    /// uncommitted changes, whether it loaded or failed.
    public var requestReloadedByIndexRefresh: HistoryFlowRevisionRequest? {
        request?.isUncommitted == true ? request : nil
    }
}
