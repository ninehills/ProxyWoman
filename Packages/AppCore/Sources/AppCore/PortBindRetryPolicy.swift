import Foundation

/// Exponential-backoff schedule for retrying proxy listener startup when the configured port
/// (or spool directory lock during an app restart) is temporarily unavailable.
///
/// Default schedule: starts at 1 second, doubles after each failure (`1s, 2s, 4s, 8s, 10s, 10s, ...`),
/// caps at 10 seconds, and gives up after 10 minutes total elapsed time.
public struct PortBindRetryPolicy: Sendable, Equatable {
    public static let standard = PortBindRetryPolicy(
        initialDelay: .seconds(1),
        maxDelay: .seconds(10),
        maxTotalDuration: .seconds(600))

    public let initialDelay: Duration
    public let maxDelay: Duration
    public let maxTotalDuration: Duration

    public init(initialDelay: Duration, maxDelay: Duration, maxTotalDuration: Duration) {
        self.initialDelay = max(.zero, initialDelay)
        self.maxDelay = max(self.initialDelay, maxDelay)
        self.maxTotalDuration = max(.zero, maxTotalDuration)
    }

    /// Delay before the next retry after `failures` consecutive failures (1-based) and `elapsed`
    /// time since the first attempt started. Returns `nil` once `maxTotalDuration` has elapsed.
    public func nextDelay(afterFailures failures: Int, elapsed: Duration) -> Duration? {
        guard failures >= 1, elapsed < maxTotalDuration else { return nil }
        let remaining = maxTotalDuration - elapsed
        let raw = exponentialDelay(step: failures - 1)
        return min(min(raw, maxDelay), remaining)
    }

    /// Whole seconds rounded to the nearest integer (minimum 1) for user-facing retry notices.
    public static func displaySeconds(for delay: Duration) -> Int {
        let whole = delay.components.seconds
        let rounded = delay.components.attoseconds >= 500_000_000_000_000_000 ? whole + 1 : whole
        return max(1, Int(rounded))
    }

    private func exponentialDelay(step: Int) -> Duration {
        guard initialDelay > .zero else { return .zero }
        var delay = initialDelay
        for _ in 0..<step {
            if delay >= maxDelay { return maxDelay }
            let doubled = delay + delay
            if doubled >= maxDelay { return maxDelay }
            delay = doubled
        }
        return delay
    }
}
