import Foundation

/// How hard to try again when a transfer falls over.
///
/// Networks drop connections for reasons that have nothing to do with the file:
/// a server closes an idle control channel, a router forgets a NAT entry, a
/// wireless link stutters. "FTP error: Failed sending data to the peer" is that
/// kind of failure, and the right answer to it is almost always to pick up and
/// carry on — which is what this describes, and what nobody should have to do
/// by hand for the one file in two hundred that got unlucky.
///
/// Only transient failures are retried. A refusal is an answer, and repeating
/// the question doesn't change it.
public struct RetryPolicy: Sendable, Equatable {
    /// Total attempts, including the first. 1 disables retrying.
    public var maxAttempts: Int
    /// How long to wait before the second attempt.
    public var initialDelay: TimeInterval
    /// Multiplier applied to the delay after each further failure, so a server
    /// that's genuinely down isn't hammered.
    public var backoff: Double
    /// Ceiling on the delay, so a long run of failures doesn't end up waiting
    /// minutes between attempts.
    public var maximumDelay: TimeInterval

    public init(
        maxAttempts: Int = 3,
        initialDelay: TimeInterval = 1,
        backoff: Double = 2,
        maximumDelay: TimeInterval = 15
    ) {
        self.maxAttempts = max(1, maxAttempts)
        self.initialDelay = max(0, initialDelay)
        self.backoff = max(1, backoff)
        self.maximumDelay = max(0, maximumDelay)
    }

    public static let `default` = RetryPolicy()
    public static let none = RetryPolicy(maxAttempts: 1)

    /// How long to wait before attempt number `attempt` (2 being the first
    /// retry). Jittered by ±20% so several files failing together don't all
    /// come back at the same instant and knock the server over again.
    public func delay(beforeAttempt attempt: Int) -> TimeInterval {
        guard attempt > 1 else { return 0 }
        let raw = initialDelay * pow(backoff, Double(attempt - 2))
        let capped = min(raw, maximumDelay)
        return capped * Double.random(in: 0.8...1.2)
    }
}

/// What happened on a failed attempt, for whoever is showing progress.
public struct RetryNotice: Sendable {
    /// The attempt that just failed, counting from 1.
    public let attempt: Int
    public let of: Int
    public let error: Error
    /// How long before the next one starts.
    public let waiting: TimeInterval
}

/// Runs `work`, trying again after transient failures.
///
/// `recover` runs between attempts, before the wait — the place to throw away a
/// connection that's just been shown to be dead.
func withRetries<T>(
    _ policy: RetryPolicy,
    onRetry: (@Sendable (RetryNotice) async -> Void)? = nil,
    recover: (@Sendable (Error) async -> Void)? = nil,
    work: () async throws -> T
) async throws -> T {
    var attempt = 1
    while true {
        do {
            return try await work()
        } catch {
            // Cancellation and refusals go straight back to the caller.
            guard attempt < policy.maxAttempts, error.isTransientTransferFailure else {
                throw error
            }
            let wait = policy.delay(beforeAttempt: attempt + 1)
            await onRetry?(RetryNotice(
                attempt: attempt, of: policy.maxAttempts, error: error, waiting: wait
            ))
            await recover?(error)
            if wait > 0 { try await Task.sleep(for: .seconds(wait)) }
            attempt += 1
        }
    }
}
