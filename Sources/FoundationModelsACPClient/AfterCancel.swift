import Dispatch

/// Runs the work that an `onTermination` handler of a stream must not do on its
/// own thread.
///
/// `Task.cancel()` holds the lock of the task while it runs the
/// `onTermination` of the stream that the task reads. A handler that resumes or
/// cancels another task there takes the lock of that task too. Two such
/// cancels at the same time can wait for each other for ever. Thus the handler
/// gives that work to a scheduler, which runs it on another thread.
typealias AfterCancelScheduler = @Sendable (_ work: @escaping @Sendable () -> Void) -> Void

/// The scheduler of production code: it runs the work on a dispatch queue.
///
/// The queue, and not a new Swift task, because the teardown of an agent blocks
/// its thread until the reap ends, and the clock of the reap needs a thread of
/// the cooperative pool.
let runAfterCancel: AfterCancelScheduler = { work in
    DispatchQueue.global().async { work() }
}
