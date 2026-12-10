import FoundationModelsACP

/// The session list that a ``ConnectionModel`` holds: how many pages of it
/// landed. A call of the session Trash, and a session change of the agent,
/// load the list again with as many pages, so that the list keeps its
/// length.
struct HeldSessionList: Hashable, Sendable {
    /// The number of pages that landed since the last refresh started.
    private(set) var loadedPageCount = 0

    /// The number of pages that a load of the list again sends: the number
    /// of loaded pages, and one page at least.
    var pagesToReload: Int {
        max(loadedPageCount, 1)
    }

    /// Counts one page that landed.
    ///
    /// - Parameter isFirstPage: Tells whether the page is the first page of
    ///   a refresh, which starts the count again.
    mutating func countPage(_ isFirstPage: Bool) {
        loadedPageCount = isFirstPage ? 1 : loadedPageCount + 1
    }
}

/// The one key of the queue that runs the loads of the held lists.
enum HeldListsTurn: Hashable, Sendable {
    /// A load of each list that the model holds.
    case allHeldLists
}

/// The query of the Trash list of a ``ConnectionModel``: what
/// ``ConnectionModel/refreshTrashedSessions(cwd:)`` asked for. Each call of
/// the session Trash loads the list again with it.
struct TrashListQuery: Hashable, Sendable {
    /// The working directory to filter the trashed sessions by, or `nil` for
    /// each trashed session.
    let workingDirectory: AbsolutePath?
}
