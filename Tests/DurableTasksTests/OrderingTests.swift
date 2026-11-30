import XCTest
@testable import DurableTasks

/// Responses that arrive late, twice, or about the wrong task.
final class OrderingTests: XCTestCase {
    func testALateResponseSentBeforeACancelDoesNotPutTheFormBack() async throws {
        // The poll goes out, the user cancels while it is in flight, and the server answers
        // the cancel ("winding down", still working) before the slow poll returns with the
        // question it was asking at the time.
        let transport = GatedTransport(
            parkedStatus: ServerTaskSnapshot(taskId: "T1", status: .inputRequired, inputRequest: approvalRequest()),
            cancelResponse: ServerTaskSnapshot(taskId: "T1", status: .working, summary: "cancelling"))
        let harness = Harness(transport: transport)
        let started = try await harness.registry.start(tool: "migrate", serverName: "build-agent")

        harness.clock.advance(byMs: 1_000)
        let poll = Task { await harness.registry.pollDueTasks() }
        await transport.waitUntilParked()
        try await harness.registry.cancel(started.localId)
        await transport.release()
        await poll.value

        let record = await harness.registry.record(started.localId)
        XCTAssertEqual(record?.phase, .remote(.working))
        XCTAssertNil(record?.pendingInput, "a response older than the cancel brought the question back")
        XCTAssertEqual(record?.summary, "cancelling")
        let events = await harness.registry.events().map(\.kind)
        XCTAssertTrue(events.contains(.staleResponseDropped))
    }

    func testAResponseArrivingAfterTheTaskExpiredIsIgnored() async throws {
        let transport = GatedTransport(
            submitResponse: ServerTaskSnapshot(taskId: "T1", status: .working, ttlMs: 5_000),
            parkedStatus: ServerTaskSnapshot(taskId: "T1", status: .working, summary: "still going"),
            cancelResponse: ServerTaskSnapshot(taskId: "T1", status: .cancelled))
        let harness = Harness(transport: transport)
        let started = try await harness.registry.start(tool: "migrate", serverName: "build-agent")

        harness.clock.advance(byMs: 1_000)
        let poll = Task { await harness.registry.pollDueTasks() }
        await transport.waitUntilParked()
        // While that poll is in flight, the TTL runs out and a second sweep expires the task.
        harness.clock.advance(byMs: 10_000)
        await harness.registry.pollDueTasks()
        await transport.release()
        await poll.value

        let record = await harness.registry.record(started.localId)
        XCTAssertEqual(record?.phase, .expired, "a final phase was left because a late response arrived")
        XCTAssertNotEqual(record?.summary, "still going")
    }

    func testAnAnsweredQuestionDoesNotReappearWhileTheServerCatchesUp() async throws {
        let transport = QueueTransport()
        await transport.queue(
            submits: [.success(ServerTaskSnapshot(taskId: "T1", status: .working))],
            statuses: [
                .success(ServerTaskSnapshot(taskId: "T1", status: .inputRequired, inputRequest: approvalRequest("req-1"))),
                .success(ServerTaskSnapshot(taskId: "T1", status: .inputRequired, inputRequest: approvalRequest("req-2"))),
            ],
            responds: [
                // Acknowledged, but the server still reports the question it was just answered.
                .success(ServerTaskSnapshot(taskId: "T1", status: .inputRequired, inputRequest: approvalRequest("req-1"))),
            ])
        let harness = Harness(transport: transport)
        let started = try await harness.registry.start(tool: "migrate", serverName: "build-agent")
        await harness.tick()

        try await harness.registry.answer(started.localId, with: .accept(["environment": .string("staging")]))
        let afterAnswer = await harness.registry.record(started.localId)
        XCTAssertEqual(afterAnswer?.phase, .remote(.working))
        XCTAssertNil(afterAnswer?.pendingInput, "the answered question came back")
        XCTAssertNil(afterAnswer?.pendingAnswer)

        // A genuinely new question is still shown.
        await harness.tick()
        let followUp = await harness.registry.record(started.localId)
        XCTAssertEqual(followUp?.pendingInput?.requestId, "req-2")
    }

    func testAResponseAboutAnotherTaskIsIgnored() async throws {
        let transport = QueueTransport()
        await transport.queue(
            submits: [.success(ServerTaskSnapshot(taskId: "T1", status: .working))],
            statuses: [.success(ServerTaskSnapshot(taskId: "T9", status: .completed))])
        let harness = Harness(transport: transport)
        let started = try await harness.registry.start(tool: "migrate", serverName: "build-agent")
        await harness.tick()

        let record = await harness.registry.record(started.localId)
        XCTAssertEqual(record?.phase, .remote(.working))
        XCTAssertEqual(record?.taskId, "T1")
    }
}
