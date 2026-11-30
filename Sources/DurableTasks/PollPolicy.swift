/// How often to poll, when to give up hope, and how much to keep.
///
/// Pure value logic with no clock and no randomness of its own (jitter is passed in), so
/// every number it produces is testable exactly.
public struct PollPolicy: Sendable, Equatable {
    /// A server may suggest any interval; the client never polls faster than this...
    public static let minimumIntervalMs: Int64 = 250
    /// ...or, while healthy, slower than this.
    public static let maximumIntervalMs: Int64 = 30_000
    /// Used until the server suggests an interval.
    public static let defaultIntervalMs: Int64 = 1_000
    /// A task the server forgot is submitted again at most this many times
    /// (only when `resubmitOrphans` is on).
    public static let maxResubmits = 1

    /// No successful exchange for this long marks a task `.outcomeUnknown`.
    /// Default five minutes, the threshold launch coverage reports for Claude Code's own client.
    public let outcomeUnknownAfterMs: Int64
    /// The ceiling for the failure backoff. Never below the healthy interval.
    public let maxBackoffMs: Int64
    /// Hard cap on records kept (terminal ones are pruned oldest-first to make room).
    public let maxRecords: Int
    /// Whether a task the server has no record of may be submitted again under the same
    /// idempotency key. Off by default: it is only safe when the server deduplicates by key
    /// and the tool is safe to run twice if it does not.
    public let resubmitOrphans: Bool

    public init(
        outcomeUnknownAfterMs: Int64 = 300_000,
        maxBackoffMs: Int64 = 60_000,
        maxRecords: Int = 64,
        resubmitOrphans: Bool = false
    ) {
        self.outcomeUnknownAfterMs = max(0, outcomeUnknownAfterMs)
        self.maxBackoffMs = max(Self.minimumIntervalMs, maxBackoffMs)
        self.maxRecords = max(1, maxRecords)
        self.resubmitOrphans = resubmitOrphans
    }

    /// The server's suggestion, clamped to `minimumIntervalMs ... maximumIntervalMs`.
    public static func clampInterval(_ suggestedMs: Int64?) -> Int64 {
        guard let suggestedMs else { return defaultIntervalMs }
        return min(max(suggestedMs, minimumIntervalMs), maximumIntervalMs)
    }

    /// The delay before the next poll.
    ///
    /// Healthy: the (clamped) interval. After `n` consecutive failures: `interval × 2ⁿ`,
    /// capped at `maxBackoffMs`, then scaled by jitter into the top half of that window
    /// (`[50%, 100%]`), so clients that lost the network together do not come back together.
    /// - Parameter jitter: a value in `0...1`. Anything else (including NaN) counts as `1`.
    public func nextDelayMs(intervalMs: Int64, consecutiveFailures: Int, jitter: Double) -> Int64 {
        let base = Self.clampInterval(intervalMs)
        guard consecutiveFailures > 0 else { return base }
        let exponent = min(consecutiveFailures, 30)
        let raw = Saturating.multiply(base, Int64(1) << Int64(exponent))
        let capped = min(raw, max(maxBackoffMs, base))
        let unit = (jitter.isFinite && jitter >= 0 && jitter <= 1) ? jitter : 1
        let half = capped / 2
        // `half` is at most Int64.max / 2, so `Double(half) * unit` stays well inside
        // Int64's range and the conversion below cannot trap.
        let spread = Int64((Double(half) * unit).rounded(.down))
        return max(base, min(capped, Saturating.add(capped - half, spread)))
    }

    /// Whether to keep polling or hand over to push, given how much background execution
    /// time the app has left. `nil` means the app is in the foreground.
    public func decide(delayMs: Int64, backgroundRemainingMs: Int64?) -> PollDecision {
        guard let backgroundRemainingMs else { return .pollAfter(ms: max(0, delayMs)) }
        return delayMs < backgroundRemainingMs ? .pollAfter(ms: max(0, delayMs)) : .deferToPush
    }
}

public enum PollDecision: Equatable, Sendable {
    /// Schedule the next `pollDueTasks()` this far from now.
    case pollAfter(ms: Int64)
    /// The next poll would land after the background budget runs out: stop and let a push
    /// (or the next launch, which calls `restore()`) wake the work.
    case deferToPush
}
