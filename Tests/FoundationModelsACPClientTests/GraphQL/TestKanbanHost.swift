import FolderWatch
import FoundationModelsKanban

/// The one kanban host of the test process.
///
/// FoundationModelsKanban has no shared host: the host package of a process
/// makes one `KanbanHost` with the one `FolderWatcher` of the process, and
/// gives it to each user. The tests are that host package here. They make
/// one watcher and one host, one time, so that the process has one FSEvents
/// stream and each board loads one time. The host lives until the process
/// ends, the same as the host of an agent process.
enum TestKanbanHost {
    /// The one folder watcher of the test process.
    static let folderWatcher = FolderWatcher()

    /// The one kanban host of the test process, over ``folderWatcher``.
    static let host = KanbanHost(watchingWith: folderWatcher)
}
