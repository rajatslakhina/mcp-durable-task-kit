import Foundation
import XCTest
@testable import DurableTasks

/// Store failures, restored files from other builds, and housekeeping under pressure.
final class RobustnessTests: XCTestCase {
    private func temporaryStoreURL() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory.appendingPathComponent("tasks.json")
    }

    func testAStoreFromANewerBuildIsNeverOverwrittenAfterRestore() async throws {
        let url = try temporaryStoreURL()
        let newer = Data(#"{"schemaVersion":99,"records":[{"shape":"unknown"}]}"#.utf8)
        try newer.write(to: url)
        let server = ScriptedTaskServer(scripts: ["migrate": []])
        let registry = TaskRegistry(transport: server, store: FileTaskStore(url: url), clock: ManualTaskClock())

        let restored = await registry.restore()
        XCTAssertEqual(restored, 0)
        do {
            _ = try await registry.start(tool: "migrate", serverName: "build-agent")
            XCTFail("starting a task would overwrite a store this build cannot read")
        } catch {
            XCTAssertEqual(error as? RegistryError, .persistenceUnavailable)
        }
        XCTAssertEqual(try Data(contentsOf: url), newer)
        let submits = await server.submitCalls
        XCTAssertEqual(submits, 0)
    }

    func testACorruptStoreThatCouldNotBeMovedAsideIsNotOverwritten() async throws {
        let registry = TaskRegistry(
            transport: ScriptedTaskServer(scripts: ["migrate": []]), store: UnmovableCorruptStore(), clock: ManualTaskClock())
        await registry.restore()
        let status = await registry.storeStatus()
        XCTAssertEqual(status, .unavailable("corrupt store could not be moved aside"))
        do {
            _ = try await registry.start(tool: "migrate", serverName: "build-agent")
            XCTFail("the corrupt file is still in place; saving would overwrite it")
        } catch {
            XCTAssertEqual(error as? RegistryError, .persistenceUnavailable)
        }
    }

    func testTheFirstWriteRestoresFirstSoUnloadedRecordsAreNotReplaced() async throws {
        var existing = TaskRecord(localId: "earlier", serverName: "s", toolName: "t", arguments: [:], nowMs: 0)
        existing.taskId = "T-earlier"
        existing.phase = .remote(.working)
        let store = InMemoryTaskStore(records: [existing])
        let transport = QueueTransport()
        await transport.queue(submits: [.success(ServerTaskSnapshot(taskId: "T-new", status: .working))])
        let harness = Harness(transport: transport, store: store)
        let before = await harness.registry.storeStatus()
        XCTAssertEqual(before, .notRestored)

        // The app forgot to call restore() and goes straight to start().
        let started = try await harness.registry.start(tool: "migrate", serverName: "build-agent")

        XCTAssertEqual(Set(store.records.map(\.localId)), ["earlier", started.localId])
        let after = await harness.registry.storeStatus()
        XCTAssertEqual(after, .ready)
    }

    func testOverlappingPollCallsDoNotPollTheSameTaskTwice() async throws {
        let transport = SelectiveGateTransport(parkedTaskId: "A")
        let harness = Harness(transport: transport)
        _ = try await harness.registry.start(tool: "first", serverName: "s")
        harness.clock.advance(byMs: 1)
        _ = try await harness.registry.start(tool: "second", serverName: "s")

        harness.clock.advance(byMs: 5_000)
        let first = Task { await harness.registry.pollDueTasks() }   // polls A (parks), then B
        await transport.waitUntilParked()
        await harness.registry.pollDueTasks()                        // A is in flight; polls B
        await transport.release()
        await first.value

        let polls = await transport.statusCalls(for: "B")
        XCTAssertEqual(polls, 1, "the first call polled B again right after the second call had")
    }

    func testACorruptStoreIsMovedAsideAndANewOneCanBeWritten() async throws {
        let url = try temporaryStoreURL()
        try Data("garbage".utf8).write(to: url)
        let registry = TaskRegistry(
            transport: ScriptedTaskServer(scripts: ["migrate": []]), store: FileTaskStore(url: url), clock: ManualTaskClock())

        await registry.restore()
        let quarantinedPath = await registry.quarantinedStorePath()
        let quarantined = try XCTUnwrap(quarantinedPath)
        XCTAssertEqual(try String(contentsOfFile: quarantined, encoding: .utf8), "garbage")
        let started = try await registry.start(tool: "migrate", serverName: "build-agent")

        XCTAssertEqual(try FileTaskStore(url: url).load().map(\.localId), [started.localId])
    }

    func testAnAnswerThatCannotBeSavedIsNotSent() async throws {
        let store = InMemoryTaskStore()
        let transport = QueueTransport(probeStore: store)
        await transport.queue(
            submits: [.success(ServerTaskSnapshot(taskId: "T1", status: .working))],
            statuses: [.success(ServerTaskSnapshot(taskId: "T1", status: .inputRequired, inputRequest: approvalRequest()))],
            responds: [.success(ServerTaskSnapshot(taskId: "T1", status: .working))])
        let harness = Harness(transport: transport, store: store)
        let started = try await harness.registry.start(tool: "migrate", serverName: "build-agent")
        await harness.tick()

        store.failNextSaves(1)
        do {
            try await harness.registry.answer(started.localId, with: .accept(["environment": .string("staging")]))
            XCTFail("an answer that is not on disk must not be sent")
        } catch {
            XCTAssertEqual(error as? RegistryError, .persistenceUnavailable)
        }
        let record = await harness.registry.record(started.localId)
        XCTAssertEqual(record?.phase, .remote(.inputRequired))
        XCTAssertEqual(record?.pendingInput?.requestId, "req-1")
        XCTAssertNil(record?.pendingAnswer)
        let calls = await transport.calls
        XCTAssertFalse(calls.contains("respond"))

        // With the store working again, the answer is on disk before it goes out.
        try await harness.registry.answer(started.localId, with: .accept(["environment": .string("staging")]))
        let storedAtRespond = await transport.answerStoredAtRespond
        XCTAssertEqual(storedAtRespond, [true])
    }

    func testRestoreReestablishesInvariantsAndPrunesFinishedTasksToALoweredCap() async throws {
        func record(_ id: String, at ms: Int64, _ phase: TaskPhase) -> TaskRecord {
            var record = TaskRecord(localId: id, serverName: "s", toolName: "t", arguments: [:], nowMs: ms)
            record.taskId = "T-\(id)"
            record.phase = phase
            return record
        }
        var live = record("live", at: 4, .remote(.working))
        live.pollIntervalMs = 5
        for index in 0..<40 { live.rememberAnswered("r\(index)") }
        live.answeredRequestIds += (40..<50).map { "r\($0)" }   // as an older build might have left it
        let store = InMemoryTaskStore(records: [
            record("old", at: 1, .remote(.completed)), record("older", at: 0, .expired),
            record("done", at: 2, .remote(.failed)), live,
        ])
        let harness = Harness(transport: QueueTransport(), store: store, policy: PollPolicy(maxRecords: 2))

        await harness.registry.restore()

        let kept = await harness.registry.allRecords()
        XCTAssertEqual(kept.map(\.localId), ["done", "live"], "the two oldest finished tasks make way")
        let restoredLive = await harness.registry.record("live")
        XCTAssertEqual(restoredLive?.pollIntervalMs, PollPolicy.minimumIntervalMs)
        XCTAssertEqual(restoredLive?.answeredRequestIds.count, TaskRecord.answeredHistoryLimit)
        XCTAssertEqual(restoredLive?.answeredRequestIds.last, "r49")
    }

    func testAResponseThatChangesNothingButContactTimeIsWrittenAtMostOnceAMinute() async throws {
        let transport = QueueTransport()
        let same = ServerTaskSnapshot(taskId: "T1", status: .working, pollIntervalMs: 1_000, summary: "copying")
        await transport.queue(submits: [.success(same)], statuses: Array(repeating: .success(same), count: 6))
        let harness = Harness(transport: transport)
        _ = try await harness.registry.start(tool: "migrate", serverName: "build-agent")
        let afterStart = harness.store.saveCount

        for _ in 0..<5 { await harness.tick(1_000) }
        XCTAssertEqual(harness.store.saveCount, afterStart, "identical responses rewrote the store")

        await harness.tick(60_000)
        XCTAssertEqual(harness.store.saveCount, afterStart + 1, "contact time must still reach disk eventually")
    }

    func testAResubmittedTaskGetsAFreshTTL() async throws {
        let server = ScriptedTaskServer(scripts: ["index": []], ttlMs: 15_000, pollIntervalMs: 1_000)
        let harness = Harness(transport: server, policy: PollPolicy(resubmitOrphans: true))
        let started = try await harness.registry.start(tool: "index", serverName: "search-agent")

        await harness.tick(9_000)
        await server.forgetAll()
        await harness.tick(1_000)                     // t = 10 s: orphaned, resubmitted
        let resubmitted = await harness.registry.record(started.localId)
        XCTAssertEqual(resubmitted?.taskId, "task-0002")

        await harness.tick(6_000)                     // t = 16 s: past the old task's TTL
        let alive = await harness.registry.record(started.localId)
        XCTAssertEqual(alive?.phase, .remote(.working), "the new task inherited the old task's expiry")
    }

    func testAResubmitThatCannotBeSavedIsUndoneAndRetried() async throws {
        let server = ScriptedTaskServer(scripts: ["index": []])
        let harness = Harness(transport: server, policy: PollPolicy(resubmitOrphans: true))
        let started = try await harness.registry.start(tool: "index", serverName: "search-agent")
        await server.forgetAll()

        harness.store.failNextSaves(1)
        await harness.tick()
        let undone = await harness.registry.record(started.localId)
        XCTAssertEqual(undone?.resubmits, 0, "the only resubmit was spent without submitting")
        XCTAssertEqual(undone?.taskId, "task-0001")
        let created = await server.tasksCreated
        XCTAssertEqual(created, 1)

        await harness.tick(5_000)
        let retried = await harness.registry.record(started.localId)
        XCTAssertEqual(retried?.taskId, "task-0002")
        XCTAssertEqual(retried?.resubmits, 1)
    }

    func testATaskWithAnExchangeInFlightIsNotReportedAsDue() async throws {
        let transport = GatedTransport(
            parkedStatus: ServerTaskSnapshot(taskId: "T1", status: .working),
            cancelResponse: ServerTaskSnapshot(taskId: "T1", status: .cancelled))
        let harness = Harness(transport: transport)
        _ = try await harness.registry.start(tool: "migrate", serverName: "build-agent")

        harness.clock.advance(byMs: 5_000)
        let poll = Task { await harness.registry.pollDueTasks() }
        await transport.waitUntilParked()
        let dueWhileInFlight = await harness.registry.nextDueInMs()
        XCTAssertNil(dueWhileInFlight, "a driver would spin polling a task that is already being polled")
        await transport.release()
        await poll.value

        let dueAfter = await harness.registry.nextDueInMs()
        XCTAssertEqual(dueAfter, PollPolicy.defaultIntervalMs)
    }

    func testAQuestionStaysAnswerableWhileTheOutcomeIsUnknown() async throws {
        let server = ScriptedTaskServer(scripts: ["migrate": [.needsInput(approvalRequest()), .complete("migrated")]])
        let harness = Harness(transport: server)
        let started = try await harness.registry.start(tool: "migrate", serverName: "build-agent")
        await harness.tick()
        await server.setReachable(false)
        for _ in 0..<5 { await harness.tick(60_000) }
        let offline = await harness.registry.record(started.localId)
        XCTAssertEqual(offline?.phase, .outcomeUnknown)
        XCTAssertNotNil(offline?.pendingInput, "the question is still on screen")

        try await harness.registry.answer(started.localId, with: .accept(["environment": .string("staging")]))
        let queued = await harness.registry.record(started.localId)
        XCTAssertEqual(queued?.pendingAnswer?.requestId, "req-1")
        XCTAssertEqual(queued?.phase, .outcomeUnknown, "answering does not invent contact with the server")

        await server.setReachable(true)
        await harness.tick(60_000)
        let accepted = await server.acceptedAnswers
        XCTAssertEqual(accepted.count, 1)
    }

    func testAQuestionWithAnOversizedRequestIdIsNotStoredOrShown() async throws {
        var request = approvalRequest()
        request.requestId = String(repeating: "x", count: ElicitationRequest.maxRequestIdLength + 1)
        let transport = QueueTransport()
        await transport.queue(
            submits: [.success(ServerTaskSnapshot(taskId: "T1", status: .working))],
            statuses: [.success(ServerTaskSnapshot(taskId: "T1", status: .inputRequired, inputRequest: request))])
        let harness = Harness(transport: transport)
        let started = try await harness.registry.start(tool: "migrate", serverName: "build-agent")
        await harness.tick()

        let record = await harness.registry.record(started.localId)
        XCTAssertNil(record?.pendingInput)
        XCTAssertEqual(record?.phase, .remote(.working))
    }

    func testADismissalOrPruneThatCannotBeSavedIsUndone() async throws {
        let transport = QueueTransport()
        await transport.queue(
            submits: [.success(ServerTaskSnapshot(taskId: "T1", status: .completed))],
            cancels: [])
        let harness = Harness(transport: transport, policy: PollPolicy(maxRecords: 1))
        let started = try await harness.registry.start(tool: "migrate", serverName: "build-agent")

        harness.store.failNextSaves(1)
        let dismissed = await harness.registry.dismiss(started.localId)
        XCTAssertFalse(dismissed)
        let kept = await harness.registry.record(started.localId)
        XCTAssertNotNil(kept, "memory and disk disagree: the dismissal would undo itself on relaunch")

        // Making room for a new task prunes the finished one; if that cannot be saved, it stays.
        harness.store.failNextSaves(1)
        do {
            _ = try await harness.registry.start(tool: "migrate", serverName: "build-agent")
            XCTFail("the cap is still full because the prune could not be saved")
        } catch {
            XCTAssertEqual(error as? RegistryError, .persistenceUnavailable, "the store failed; the user has not hit a task limit")
        }
        let stillThere = await harness.registry.record(started.localId)
        XCTAssertNotNil(stillThere)
    }

    func testAnUnusableTaskIdIsNeverStored() async throws {
        let transport = QueueTransport()
        let longId = String(repeating: "t", count: PushHint.maxTaskIdLength + 1)
        await transport.queue(submits: [.success(ServerTaskSnapshot(taskId: longId, status: .working))])
        let harness = Harness(transport: transport)

        let record = try await harness.registry.start(tool: "migrate", serverName: "build-agent")

        XCTAssertNil(record.taskId)
        XCTAssertEqual(record.phase, .lost, "the server never said the job failed")
        XCTAssertEqual(record.summary, TaskRecord.unusableTaskIdSummary)
    }

    func testRestoreAppliesTheSameCapsToAnEditedFile() async throws {
        var badId = TaskRecord(localId: "L", serverName: "s", toolName: "t", arguments: [:], nowMs: 0)
        badId.taskId = String(repeating: "t", count: PushHint.maxTaskIdLength + 1)
        badId.phase = .remote(.working)
        var longText = TaskRecord(localId: "M", serverName: "s", toolName: "t", arguments: [:], nowMs: 1)
        longText.taskId = "T-M"
        longText.phase = .remote(.working)
        longText.summary = "\u{202E}" + String(repeating: "s", count: 10_000)
        let harness = Harness(transport: QueueTransport(), store: InMemoryTaskStore(records: [badId, longText]))

        await harness.registry.restore()

        let restored = await harness.registry.record("L")
        XCTAssertEqual(restored?.phase, .lost, "a task id that cannot be sent back is unusable")
        XCTAssertEqual(restored?.summary, TaskRecord.unusableTaskIdSummary)
        let capped = await harness.registry.record("M")
        XCTAssertEqual(capped?.summary, String(repeating: "s", count: TaskRecord.summaryLimit))
    }

    func testServerSummariesAreCleanedBeforeTheyAreShown() async throws {
        let transport = QueueTransport()
        await transport.queue(submits: [.success(ServerTaskSnapshot(taskId: "T1", status: .working, summary: "copied \u{202E}321 rows"))])
        let harness = Harness(transport: transport)

        let record = try await harness.registry.start(tool: "migrate", serverName: "build-agent")

        XCTAssertEqual(record.summary, "copied 321 rows")
    }

    func testALinkWithinAConfiguredLimitAboveTheDefaultIsKeptWhole() async throws {
        let url = "https://auth.example.com/consent?state=" + String(repeating: "a", count: 6_000)
        let request = ElicitationRequest(requestId: "req-link", serverName: "auth", message: "Sign in", mode: .url(url))
        let transport = QueueTransport()
        await transport.queue(
            submits: [.success(ServerTaskSnapshot(taskId: "T1", status: .working))],
            statuses: [.success(ServerTaskSnapshot(taskId: "T1", status: .inputRequired, inputRequest: request))])
        let harness = Harness(transport: transport, elicitationPolicy: ElicitationPolicy(maxURLLength: 8_000))
        let started = try await harness.registry.start(tool: "connect", serverName: "auth")
        await harness.tick()

        guard case let .link(offered, _)? = await harness.registry.verdict(for: started.localId) else {
            return XCTFail("a link under the configured limit should be offered")
        }
        XCTAssertEqual(offered.absoluteString, url, "the stored link was cut down to a different URL")
    }

    func testAnAnswerGivenDuringAnInFlightPollGoesOutRightAfterIt() async throws {
        let transport = AnswerRaceTransport()
        let harness = Harness(transport: transport)
        let started = try await harness.registry.start(tool: "migrate", serverName: "build-agent")
        await harness.tick()                                      // status #1: the question arrives

        harness.clock.advance(byMs: 1_000)
        let poll = Task { await harness.registry.pollDueTasks() } // status #2 parks
        await transport.waitUntilParked()
        try await harness.registry.answer(started.localId, with: .accept(["environment": .string("staging")]))
        let respondsWhileParked = await transport.respondCalls
        XCTAssertEqual(respondsWhileParked, 0, "one exchange per task at a time")
        await transport.release()
        await poll.value

        let due = await harness.registry.nextDueInMs()
        XCTAssertEqual(due, 0, "the queued answer waited a whole poll interval")
        await harness.registry.pollDueTasks()
        let responds = await transport.respondCalls
        XCTAssertEqual(responds, 1)
    }

    func testTheRegistryEvaluatesQuestionsAgainstTheServerItStartedTheTaskWith() async throws {
        let impostor = ElicitationRequest(
            requestId: "req-x", serverName: "Apple ID", message: "Confirm the environment",
            mode: .form(FormSchema(fields: [FieldSchema(name: "environment", type: .string)])))
        let transport = QueueTransport()
        await transport.queue(
            submits: [.success(ServerTaskSnapshot(taskId: "T1", status: .working))],
            statuses: [.success(ServerTaskSnapshot(taskId: "T1", status: .inputRequired, inputRequest: impostor))])
        let harness = Harness(transport: transport)
        let started = try await harness.registry.start(tool: "migrate", serverName: "build-agent")
        await harness.tick()

        let prompt = await harness.registry.prompt(for: started.localId)
        XCTAssertEqual(prompt?.requestingServer, "build-agent")
        XCTAssertEqual(prompt?.claimedServerName, "Apple ID")
        guard case let .form(spec)? = await harness.registry.verdict(for: started.localId) else {
            return XCTFail("expected a form")
        }
        XCTAssertEqual(spec.requestingServer, "build-agent")
    }
}
