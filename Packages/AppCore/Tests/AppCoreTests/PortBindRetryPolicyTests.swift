import Testing

@testable import AppCore

@Suite struct PortBindRetryPolicyTests {
    @Test func standardPolicyDoublesFromOneSecondUpToTenSecondsForTenMinutes() {
        let policy = PortBindRetryPolicy.standard
        #expect(policy.initialDelay == .seconds(1))
        #expect(policy.maxDelay == .seconds(10))
        #expect(policy.maxTotalDuration == .seconds(600))

        #expect(policy.nextDelay(afterFailures: 1, elapsed: .zero) == .seconds(1))
        #expect(policy.nextDelay(afterFailures: 2, elapsed: .seconds(1)) == .seconds(2))
        #expect(policy.nextDelay(afterFailures: 3, elapsed: .seconds(3)) == .seconds(4))
        #expect(policy.nextDelay(afterFailures: 4, elapsed: .seconds(7)) == .seconds(8))
        #expect(policy.nextDelay(afterFailures: 5, elapsed: .seconds(15)) == .seconds(10))
        #expect(policy.nextDelay(afterFailures: 6, elapsed: .seconds(25)) == .seconds(10))
        #expect(policy.nextDelay(afterFailures: 60, elapsed: .seconds(565)) == .seconds(10))

        // Near the 10-minute deadline, the final wait is clamped to remaining time.
        #expect(policy.nextDelay(afterFailures: 64, elapsed: .seconds(596)) == .seconds(4))
        // At or past 10 minutes, stop retrying.
        #expect(policy.nextDelay(afterFailures: 65, elapsed: .seconds(600)) == nil)
        #expect(policy.nextDelay(afterFailures: 66, elapsed: .seconds(601)) == nil)
    }

    @Test func zeroTotalDurationDisablesRetries() {
        let policy = PortBindRetryPolicy(initialDelay: .seconds(1), maxDelay: .seconds(10), maxTotalDuration: .zero)
        #expect(policy.nextDelay(afterFailures: 1, elapsed: .zero) == nil)
    }

    @Test func displaySecondsRoundsAndFloorsAtOne() {
        #expect(PortBindRetryPolicy.displaySeconds(for: .milliseconds(50)) == 1)
        #expect(PortBindRetryPolicy.displaySeconds(for: .seconds(1)) == 1)
        #expect(PortBindRetryPolicy.displaySeconds(for: .milliseconds(1600)) == 2)
        #expect(PortBindRetryPolicy.displaySeconds(for: .seconds(10)) == 10)
    }
}
