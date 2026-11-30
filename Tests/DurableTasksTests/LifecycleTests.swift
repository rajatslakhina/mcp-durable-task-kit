import XCTest
@testable import DurableTasks

final class LifecycleTests: XCTestCase {
    func testAHealthyTaskRunsToCompletionAtTheServersPace() async throws {
        let server = ScriptedTaskServer(
            scripts: ["migrate": [.working("copying"), .working("verifying"), .complete("migrated 1,204 rows")]],
            ttlMs: 600_000, pollIntervalMs: 2_000)
        let harness = Harness(transport: server)
        let started = try await harness.registry.start(tool: "migrate", serverName: "build-agent")
        XCTAssertEqual(started.taskId, "task-0001")
        XCTAssertEqual(started.pollIntervalMs, 2_000)
        let firstDue = await harness.registry.nextDueInMs()
        XCTAssertEqual(firstDue, 2_000)

        // Not due yet: nothing is sent.
        await harness.tick(1_000)
        let early = await harness.registry.record(started.localId)
        XCTAssertEqual(early?.summary, "accepted")

        for _ in 0..<4 { await harness.tick(2_000) }
        let record = await harness.registry.record(started.localId)
        XCTAssertEqual(record?.phase, .remote(.completed))
        XCTAssertEqual(record?.summary, "migrated 1,204 rows")
        let due = await harness.registry.nextDueInMs()
        XCTAssertNil(due, "a finished task must not keep the app polling")
    }

    func testLosingContactPastTheThresholdMarksTheOutcomeUnknownUntilTheServerAnswers() async throws {
        let server = ScriptedTaskServer(scripts: ["migrate": [.working("1"), .working("2")]])
        let harness = Harness(transport: server, policy: PollPolicy(outcomeUnknownAfterMs: 300_000))
        let started = try await harness.registry.start(tool: "migrate", serverName: "build-agent")
        await server.setReachable(false)

        for _ in 0..<4 { await harness.tick(60_000) }   // 240 s of silence
        let before = await harness.registry.record(started.localId)
        XCTAssertEqual(before?.phase, .remote(.working))
        XCTAssertEqual(before?.consecutiveFailures, 4)

        await harness.tick(60_000)                        // 300 s
        let unknown = await harness.registry.record(started.localId)
        XCTAssertEqual(unknown?.phase, .outcomeUnknown)
        XCTAssertEqual(unknown?.phase.isTerminal, false)

        await server.setReachable(true)
        await harness.tick(60_000)
        let recovered = await harness.registry.record(started.localId)
        XCTAssertEqual(recovered?.phase, .remote(.working))
        XCTAssertEqual(recovered?.consecutiveFailures, 0)
    }

    func testTheTTLExpiresTheTaskOnTheClientClock() async throws {
        let server = ScriptedTaskServer(scripts: ["migrate": []], ttlMs: 5_000, pollIntervalMs: 30_000)
        let harness = Harness(transport: server)
        let started = try await harness.registry.start(tool: "migrate", serverName: "build-agent")
        let due = await harness.registry.nextDueInMs()
        XCTAssertEqual(due, 5_000, "the next wake-up must be the expiry, not the 30 s poll")

        await harness.tick(4_999)
        let alive = await harness.registry.record(started.localId)
        XCTAssertEqual(alive?.phase, .remote(.working))

        await harness.tick(1)
        let expired = await harness.registry.record(started.localId)
        XCTAssertEqual(expired?.phase, .expired)
        let after = await harness.registry.nextDueInMs()
        XCTAssertNil(after)
    }

    func testAPushHintMakesTheTaskDueNowWithoutChangingItsState() async throws {
        let server = ScriptedTaskServer(scripts: ["migrate": [.complete("done")]], pollIntervalMs: 30_000)
        let harness = Harness(transport: server)
        let started = try await harness.registry.start(tool: "migrate", serverName: "build-agent")
        let before = await harness.registry.nextDueInMs()
        XCTAssertEqual(before, 30_000)

        // The payload claims "completed"; the hint parser ignores that on purpose.
        let hint = try XCTUnwrap(PushHint.parse(["mcpTask": ["taskId": "task-0001", "status": "completed"]]))
        let matched = await harness.registry.handleWake(hint)
        XCTAssertTrue(matched)
        let due = await harness.registry.nextDueInMs()
        XCTAssertEqual(due, 0)
        let untouched = await harness.registry.record(started.localId)
        XCTAssertEqual(untouched?.phase, .remote(.working), "a push must never set state")

        await harness.registry.pollDueTasks()
        let confirmed = await harness.registry.record(started.localId)
        XCTAssertEqual(confirmed?.phase, .remote(.completed))

        let stranger = await harness.registry.handleWake(PushHint(taskId: "task-9999"))
        XCTAssertFalse(stranger)
    }

    func testASubmitTheServerRejectsFailsAtOnce() async throws {
        let transport = QueueTransport()
        await transport.queue(submits: [.failure(.rejected("quota exceeded"))])
        let harness = Harness(transport: transport)

        let record = try await harness.registry.start(tool: "migrate", serverName: "build-agent")

        XCTAssertEqual(record.phase, .remote(.failed))
        XCTAssertEqual(record.summary, "rejected: quota exceeded")
    }

    func testCapacityIsEnforcedAndFinishedTasksArePrunedOldestFirst() async throws {
        let transport = QueueTransport()
        await transport.queue(submits: [
            .success(ServerTaskSnapshot(taskId: "A", status: .working)),
            .success(ServerTaskSnapshot(taskId: "B", status: .completed)),
            .success(ServerTaskSnapshot(taskId: "C", status: .working)),
        ])
        let harness = Harness(transport: transport, policy: PollPolicy(maxRecords: 2))

        _ = try await harness.registry.start(tool: "t", serverName: "s")
        harness.clock.advance(byMs: 1)
        _ = try await harness.registry.start(tool: "t", serverName: "s")
        harness.clock.advance(byMs: 1)
        _ = try await harness.registry.start(tool: "t", serverName: "s")

        let kept = await harness.registry.allRecords().map(\.taskId)
        XCTAssertEqual(kept, ["A", "C"], "the finished task should make room")
        do {
            _ = try await harness.registry.start(tool: "t", serverName: "s")
            XCTFail("two unfinished tasks fill a capacity of two")
        } catch {
            XCTAssertEqual(error as? RegistryError, .capacityExceeded(2))
        }
        let stored = harness.store.records.count
        XCTAssertEqual(stored, 2)
    }

    func testCancellingBeforeTheServerAcknowledgedIsRefused() async throws {
        let transport = QueueTransport()
        let harness = Harness(transport: transport)
        let started = try await harness.registry.start(tool: "migrate", serverName: "build-agent")
        XCTAssertEqual(started.phase, .submitting)

        do {
            try await harness.registry.cancel(started.localId)
            XCTFail("there is no task id to cancel yet")
        } catch {
            XCTAssertEqual(error as? RegistryError, .notAcknowledged)
        }
    }

    func testOnlyFinishedTasksCanBeDismissed() async throws {
        let transport = QueueTransport()
        await transport.queue(
            submits: [.success(ServerTaskSnapshot(taskId: "T1", status: .working))],
            cancels: [.success(ServerTaskSnapshot(taskId: "T1", status: .cancelled))])
        let harness = Harness(transport: transport)
        let started = try await harness.registry.start(tool: "migrate", serverName: "build-agent")

        let early = await harness.registry.dismiss(started.localId)
        XCTAssertFalse(early)
        try await harness.registry.cancel(started.localId)
        let dismissed = await harness.registry.dismiss(started.localId)
        XCTAssertTrue(dismissed)
        let remaining = await harness.registry.allRecords()
        XCTAssertTrue(remaining.isEmpty)
        XCTAssertTrue(harness.store.records.isEmpty)
    }

    func testTheEventLogIsBounded() async throws {
        let transport = QueueTransport()
        await transport.queue(submits: [.success(ServerTaskSnapshot(taskId: "T1", status: .working))])
        let harness = Harness(transport: transport, policy: PollPolicy(maxBackoffMs: 1_000))
        _ = try await harness.registry.start(tool: "migrate", serverName: "build-agent")

        // Every poll fails (the status queue is empty), and every failure is logged.
        for _ in 0..<300 { await harness.tick(1_000) }

        let events = await harness.registry.events()
        XCTAssertEqual(events.count, TaskRegistry.eventLogCapacity)
        let sequences = events.map(\.sequence)
        XCTAssertEqual(sequences, sequences.sorted())
        XCTAssertGreaterThan(sequences.last ?? 0, UInt64(TaskRegistry.eventLogCapacity))
    }

    func testTheNextPollDecisionHandsOverToPushWhenBackgroundTimeRunsOut() async throws {
        let server = ScriptedTaskServer(scripts: ["migrate": []], pollIntervalMs: 10_000)
        let harness = Harness(transport: server)
        _ = try await harness.registry.start(tool: "migrate", serverName: "build-agent")

        let foreground = await harness.registry.nextPollDecision(backgroundRemainingMs: nil)
        XCTAssertEqual(foreground, .pollAfter(ms: 10_000))
        let background = await harness.registry.nextPollDecision(backgroundRemainingMs: 3_000)
        XCTAssertEqual(background, .deferToPush)
    }
}
