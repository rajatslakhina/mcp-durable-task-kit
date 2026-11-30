import XCTest
@testable import DurableTasks

final class PollPolicyTests: XCTestCase {
    func testServerIntervalIsClampedToTheAllowedWindow() {
        XCTAssertEqual(PollPolicy.clampInterval(nil), PollPolicy.defaultIntervalMs)
        XCTAssertEqual(PollPolicy.clampInterval(10), 250)
        XCTAssertEqual(PollPolicy.clampInterval(-5), 250)
        XCTAssertEqual(PollPolicy.clampInterval(2_000), 2_000)
        XCTAssertEqual(PollPolicy.clampInterval(120_000), 30_000)
        XCTAssertEqual(PollPolicy.clampInterval(.max), 30_000)
        XCTAssertEqual(PollPolicy.clampInterval(.min), 250)
    }

    func testHealthyDelayIsTheIntervalIgnoringJitter() {
        let policy = PollPolicy()
        XCTAssertEqual(policy.nextDelayMs(intervalMs: 2_000, consecutiveFailures: 0, jitter: 0), 2_000)
        XCTAssertEqual(policy.nextDelayMs(intervalMs: 2_000, consecutiveFailures: 0, jitter: 1), 2_000)
    }

    func testBackoffDoublesPerFailureWithFullJitterAtTheTopOfTheWindow() {
        let policy = PollPolicy(maxBackoffMs: 1_000_000)
        XCTAssertEqual(policy.nextDelayMs(intervalMs: 1_000, consecutiveFailures: 1, jitter: 1), 2_000)
        XCTAssertEqual(policy.nextDelayMs(intervalMs: 1_000, consecutiveFailures: 2, jitter: 1), 4_000)
        XCTAssertEqual(policy.nextDelayMs(intervalMs: 1_000, consecutiveFailures: 3, jitter: 1), 8_000)
    }

    func testZeroJitterLandsAtTheBottomOfTheWindowButNeverBelowTheInterval() {
        let policy = PollPolicy(maxBackoffMs: 1_000_000)
        XCTAssertEqual(policy.nextDelayMs(intervalMs: 1_000, consecutiveFailures: 3, jitter: 0), 4_000)
        // Window [1_000, 2_000] after one failure: the bottom is the interval itself.
        XCTAssertEqual(policy.nextDelayMs(intervalMs: 1_000, consecutiveFailures: 1, jitter: 0), 1_000)
    }

    func testBackoffIsCappedAtMaxBackoff() {
        let policy = PollPolicy(maxBackoffMs: 10_000)
        XCTAssertEqual(policy.nextDelayMs(intervalMs: 1_000, consecutiveFailures: 10, jitter: 1), 10_000)
    }

    func testExtremeInputsDoNotTrap() {
        let policy = PollPolicy(maxBackoffMs: .max)
        let huge = policy.nextDelayMs(intervalMs: .max, consecutiveFailures: .max, jitter: 1)
        // The interval is clamped to 30 s first and the exponent stops at 30.
        XCTAssertEqual(huge, Int64(30_000) << 30)
        for jitter in [Double.nan, .infinity, -.infinity, -3, 7] {
            // Anything outside 0...1 counts as 1, the top of the window.
            XCTAssertEqual(policy.nextDelayMs(intervalMs: 1_000, consecutiveFailures: 2, jitter: jitter), 4_000)
        }
        XCTAssertEqual(policy.nextDelayMs(intervalMs: .min, consecutiveFailures: -1, jitter: 0.5), 250)
    }

    func testPolicyInitializerSanitizesNonsense() {
        let policy = PollPolicy(outcomeUnknownAfterMs: -1, maxBackoffMs: 0, maxRecords: 0)
        XCTAssertEqual(policy.outcomeUnknownAfterMs, 0)
        XCTAssertEqual(policy.maxBackoffMs, PollPolicy.minimumIntervalMs)
        XCTAssertEqual(policy.maxRecords, 1)
    }

    func testBackgroundBudgetDefersToPushWhenTheNextPollWouldMissIt() {
        let policy = PollPolicy()
        XCTAssertEqual(policy.decide(delayMs: 5_000, backgroundRemainingMs: nil), .pollAfter(ms: 5_000))
        XCTAssertEqual(policy.decide(delayMs: 5_000, backgroundRemainingMs: 20_000), .pollAfter(ms: 5_000))
        XCTAssertEqual(policy.decide(delayMs: 5_000, backgroundRemainingMs: 5_000), .deferToPush)
        XCTAssertEqual(policy.decide(delayMs: 5_000, backgroundRemainingMs: 0), .deferToPush)
    }
}
