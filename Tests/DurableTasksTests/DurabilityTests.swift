import Foundation
import XCTest
@testable import DurableTasks

/// Process death, lost acknowledgements and forgetful servers.
final class DurabilityTests: XCTestCase {
    func testTheTaskIsInTheStoreBeforeItsSubmitIsSent() async throws {
        let store = InMemoryTaskStore()
        let probe = ProbeTransport(store: store)
        let harness = Harness(transport: probe, store: store)

        _ = try await harness.registry.start(tool: "migrate", serverName: "build-agent")

        let seen = await probe.storedAtSubmit
        XCTAssertEqual(seen, [.submitting], "the submit went out before its record was saved")
    }

    func testAFailedWriteAheadSendsNothing() async {
        let store = InMemoryTaskStore()
        store.failNextSaves(1)
        let probe = ProbeTransport(store: store)
        let harness = Harness(transport: probe, store: store)

        do {
            _ = try await harness.registry.start(tool: "migrate", serverName: "build-agent")
            XCTFail("start should throw when the write-ahead save fails")
        } catch {
            XCTAssertEqual(error as? RegistryError, .persistenceUnavailable)
        }
        let submits = await probe.submitCount
        let records = await harness.registry.allRecords()
        XCTAssertEqual(submits, 0)
        XCTAssertTrue(records.isEmpty)
    }

    func testACrashBetweenSubmitAndAcknowledgementCreatesExactlyOneServerTask() async throws {
        let server = ScriptedTaskServer(scripts: ["migrate": [.working("copying rows"), .complete("migrated")]])
        let clock = ManualTaskClock()
        let first = Harness(transport: server, clock: clock)

        // The submit lands on the server, but its response is lost, and then the app dies.
        await server.setLosesResponses(true)
        let started = try await first.registry.start(tool: "migrate", serverName: "build-agent")
        XCTAssertEqual(started.phase, .submitting)
        XCTAssertNil(started.taskId)
        let beforeKill = await first.registry.events().map(\.kind)
        XCTAssertTrue(beforeKill.contains(.submitFailed(consecutiveFailures: 1)))
        XCTAssertFalse(beforeKill.contains(.pollFailed(consecutiveFailures: 1)), "no poll was sent")

        // Relaunch: a new registry over the same store.
        await server.setLosesResponses(false)
        let second = Harness(transport: server, store: first.store, clock: clock)
        let restored = await second.registry.restore()
        XCTAssertEqual(restored, 1)
        await second.registry.pollDueTasks()

        let adopted = await second.registry.record(started.localId)
        XCTAssertEqual(adopted?.taskId, "task-0001")
        let events = await second.registry.events().map(\.kind)
        XCTAssertTrue(events.contains(.adoptedByKey(taskId: "task-0001")))

        for _ in 0..<5 { await second.tick() }
        let finished = await second.registry.record(started.localId)
        XCTAssertEqual(finished?.phase, .remote(.completed))
        let created = await server.tasksCreated
        let submits = await server.submitCalls
        XCTAssertEqual(created, 1, "the relaunch must look the task up by key, not submit it again")
        XCTAssertEqual(submits, 1)
    }

    func testATaskTheServerNeverSawIsLostNotResubmittedByDefault() async throws {
        let server = ScriptedTaskServer(scripts: ["migrate": [.complete("migrated")]])
        let harness = Harness(transport: server)
        await server.setReachable(false)
        let started = try await harness.registry.start(tool: "migrate", serverName: "build-agent")
        XCTAssertEqual(started.phase, .submitting)

        await server.setReachable(true)
        await harness.tick(5_000)

        let record = await harness.registry.record(started.localId)
        XCTAssertEqual(record?.phase, .lost)
        let created = await server.tasksCreated
        XCTAssertEqual(created, 0)
    }

    func testResubmitOrphansSubmitsAgainUnderTheSameKeyAtMostOnce() async throws {
        let server = ScriptedTaskServer(scripts: ["index": [.working("1"), .working("2"), .working("3")]])
        let harness = Harness(transport: server, policy: PollPolicy(resubmitOrphans: true))
        let started = try await harness.registry.start(tool: "index", serverName: "search-agent")
        XCTAssertEqual(started.taskId, "task-0001")

        // The server restarts without durable storage and forgets the task.
        await server.forgetAll()
        await harness.tick()
        let resubmitted = await harness.registry.record(started.localId)
        XCTAssertEqual(resubmitted?.taskId, "task-0002")
        XCTAssertEqual(resubmitted?.resubmits, 1)
        XCTAssertEqual(resubmitted?.phase, .remote(.working))

        // It forgets again: the budget is spent, so the task is lost rather than looping.
        await server.forgetAll()
        for _ in 0..<5 { await harness.tick() }
        let lost = await harness.registry.record(started.localId)
        XCTAssertEqual(lost?.phase, .lost)
        let created = await server.tasksCreated
        XCTAssertEqual(created, 2)
    }

    func testAnAnswerGivenJustBeforeTheAppDiesIsDeliveredOnTheNextLaunch() async throws {
        let server = ScriptedTaskServer(scripts: ["migrate": [.needsInput(approvalRequest()), .complete("migrated")]])
        let clock = ManualTaskClock()
        let first = Harness(transport: server, clock: clock)
        let started = try await first.registry.start(tool: "migrate", serverName: "build-agent")
        await first.tick()
        let asking = await first.registry.record(started.localId)
        XCTAssertEqual(asking?.phase, .remote(.inputRequired))

        // The user answers while the network is gone, then the app is killed.
        await server.setReachable(false)
        try await first.registry.answer(started.localId, with: .accept(["environment": .string("staging")]))
        let queued = await first.registry.record(started.localId)
        XCTAssertEqual(queued?.pendingAnswer?.requestId, "req-1")
        let delivered = await server.acceptedAnswers
        XCTAssertTrue(delivered.isEmpty)

        await server.setReachable(true)
        let second = Harness(transport: server, store: first.store, clock: clock)
        await second.registry.restore()
        await second.registry.pollDueTasks()

        let accepted = await server.acceptedAnswers
        XCTAssertEqual(accepted, [.accept(["environment": .string("staging")])])
        await second.tick()
        let finished = await second.registry.record(started.localId)
        XCTAssertEqual(finished?.phase, .remote(.completed))
        XCTAssertNil(finished?.pendingAnswer)
    }

    func testRestoreFromAnUnreadableStoreStartsEmptyAndSaysSo() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("tasks.json")
        try Data("{ not json".utf8).write(to: url)

        let registry = TaskRegistry(
            transport: ScriptedTaskServer(scripts: [:]), store: FileTaskStore(url: url), clock: ManualTaskClock())
        let restored = await registry.restore()

        XCTAssertEqual(restored, 0)
        let events = await registry.events()
        guard let first = events.first else { return XCTFail("expected a storeUnreadable event") }
        guard case .storeUnreadable = first.kind else { return XCTFail("got \(first.kind)") }
    }
}
