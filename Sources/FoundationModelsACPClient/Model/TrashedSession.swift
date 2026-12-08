import Foundation
import FoundationModelsACP

/// One session in the Trash of the agent, for a Trash view.
///
/// ``ConnectionModel/trashedSessions`` holds one item for each trashed
/// session that `session/list` gives with the filter `_meta.sah.trash =
/// "only"`. A SwiftUI `ForEach` can key on ``id``.
public struct TrashedSession: Identifiable, Hashable, Sendable {
    /// The session information that the agent listed.
    public let info: SessionInfo

    /// The time of the move to the Trash, from `_meta.sah.trashed.at` of
    /// ``info``, or `nil` when the agent sent no valid time.
    public let trashedAt: Date?

    /// The id of the session.
    public var id: SessionId {
        info.sessionId
    }

    /// Makes the item of a listed session, and reads its trash time from
    /// `_meta.sah.trashed` of the session information.
    ///
    /// - Parameter info: The session information that the agent listed.
    public init(info: SessionInfo) {
        self.info = info
        trashedAt = SAH.Trashed.extract(from: info.meta)?.at
    }
}
