import FoundationModelsACP

/// The agent does not have a session that a call of the session Trash names:
/// the ACP `-32002` resource-not-found error with the session id in `data`.
///
/// ``ConnectionModel/trashSession(_:)``, ``ConnectionModel/putBackSession(_:)``
/// and ``ConnectionModel/emptyTrash(_:)`` throw it, for example when another
/// client emptied the Trash. A UI can show that the session is gone.
public struct SessionNotFoundError: Error, Hashable, Sendable {
    /// The session that the agent does not have.
    public let sessionId: SessionId

    /// Makes the error.
    ///
    /// - Parameter sessionId: The session that the agent does not have.
    public init(sessionId: SessionId) {
        self.sessionId = sessionId
    }

    /// The member of `data` that names the session: the `sessionId` of a
    /// `SessionNotFoundErrorData`.
    static let sessionIdMember = "sessionId"

    /// Reads the error from a JSON-RPC error of the agent.
    ///
    /// - Parameter error: The error of the agent.
    /// - Returns: `nil` when the code is not `-32002`, or when `data` names
    ///   no session.
    init?(_ error: RequestError) {
        guard
            error.code == .resourceNotFound,
            let sessionId = ExtensionMeta.payload(SessionId.self, in: error.data, member: Self.sessionIdMember)
        else {
            return nil
        }
        self.init(sessionId: sessionId)
    }
}
