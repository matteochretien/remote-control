import Foundation

/// A cancellation flag that a synchronous, queue-confined loop can read.
///
/// `Task.isCancelled` only answers inside a task. libssh2 and libcurl are not
/// thread-safe, so their transfers run their copy loops inside `queue.async`,
/// where there is no current task at all and that flag is permanently false —
/// which meant an abandoned download went on pulling the whole file down,
/// holding the connection for as long as it took. `withTaskCancellationHandler`
/// sets this from the task's side instead, and the loop checks it between
/// chunks.
///
/// Protocols whose transfers are async the whole way down (SMB, WebDAV) have no
/// use for this — they can check cancellation directly.
public final class CancellationSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    public init() {}

    public var isCancelled: Bool { lock.withLock { cancelled } }

    public func cancel() { lock.withLock { cancelled = true } }

    /// `Task.checkCancellation()`, for a loop that can't ask the task itself.
    public func check() throws {
        if isCancelled { throw CancellationError() }
    }
}
