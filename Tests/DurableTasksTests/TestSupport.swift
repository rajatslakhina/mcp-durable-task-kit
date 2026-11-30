import Foundation
import XCTest
@testable import DurableTasks

/// A form with one innocent field, used wherever a test needs the server to ask something.
func approvalRequest(_ id: String = "req-1") -> ElicitationRequest {
    ElicitationRequest(
        requestId: id,
        serverName: "build-agent",
        message: "Which environment should the migration run against?",
        mode: .form(FormSchema(
            fields: [FieldSchema(name: "environment", type: .string, enumValues: ["staging", "production"])],
            required: ["environment"])))
}

/// Deterministic local ids: task-a, task-b, ...
final class SequentialIds: @unchecked Sendable {
    // @unchecked Sendable: `next` is only touched while `lock` is held.
    private let lock = NSLock()
    private var next = 0

    func make() -> String {
        lock.withLock {
            let letters = Array("abcdefghijklmnopqrstuvwxyz")
            let id = "local-\(letters[next % letters.count])\(next / letters.count)"
            next += 1
            return id
        }
    }
}

struct Harness {
    let clock: ManualTaskClock
    let store: InMemoryTaskStore
    let registry: TaskRegistry

    init(
        transport: any TaskTransport,
        store: InMemoryTaskStore = InMemoryTaskStore(),
        policy: PollPolicy = PollPolicy(),
        elicitationPolicy: ElicitationPolicy = ElicitationPolicy(),
        clock: ManualTaskClock = ManualTaskClock(),
        ids: SequentialIds = SequentialIds()
    ) {
        self.clock = clock
        self.store = store
        self.registry = TaskRegistry(
            transport: transport, store: store, clock: clock, policy: policy,
            elicitationPolicy: elicitationPolicy, jitter: { 1 }, makeLocalId: { ids.make() })
    }

    /// Advances the clock and polls whatever is due.
    func tick(_ ms: Int64 = 1_000) async {
        clock.advance(byMs: ms)
        await registry.pollDueTasks()
    }
}

/// A transport whose every response is queued by the test, so a test can produce exactly
/// the sequence of server answers it needs (including ones no well-behaved server sends).
actor QueueTransport: TaskTransport {
    var submits: [Result<ServerTaskSnapshot, TransportError>] = []
    var statuses: [Result<ServerTaskSnapshot, TransportError>] = []
    var finds: [Result<ServerTaskSnapshot?, TransportError>] = []
    var responds: [Result<ServerTaskSnapshot, TransportError>] = []
    var cancels: [Result<ServerTaskSnapshot, TransportError>] = []
    private(set) var calls: [String] = []
    /// When set, `respond` records whether the store already held the queued answer.
    let probeStore: InMemoryTaskStore?
    private(set) var answerStoredAtRespond: [Bool] = []

    init(probeStore: InMemoryTaskStore? = nil) {
        self.probeStore = probeStore
    }

    func queue(
        submits: [Result<ServerTaskSnapshot, TransportError>] = [],
        statuses: [Result<ServerTaskSnapshot, TransportError>] = [],
        finds: [Result<ServerTaskSnapshot?, TransportError>] = [],
        responds: [Result<ServerTaskSnapshot, TransportError>] = [],
        cancels: [Result<ServerTaskSnapshot, TransportError>] = []
    ) {
        self.submits += submits
        self.statuses += statuses
        self.finds += finds
        self.responds += responds
        self.cancels += cancels
    }

    private func pop<T>(_ list: inout [Result<T, TransportError>], _ name: String) throws -> T {
        calls.append(name)
        guard !list.isEmpty else { throw TransportError.unreachable }
        return try list.removeFirst().get()
    }

    func submit(tool: String, arguments: [String: String], idempotencyKey: String) async throws -> ServerTaskSnapshot {
        try pop(&submits, "submit")
    }

    func status(taskId: String) async throws -> ServerTaskSnapshot {
        try pop(&statuses, "status")
    }

    func find(idempotencyKey: String) async throws -> ServerTaskSnapshot? {
        try pop(&finds, "find")
    }

    func respond(taskId: String, requestId: String, answer: ElicitationAnswer) async throws -> ServerTaskSnapshot {
        if let probeStore {
            answerStoredAtRespond.append(probeStore.records.contains { $0.pendingAnswer?.requestId == requestId })
        }
        return try pop(&responds, "respond")
    }

    func cancel(taskId: String) async throws -> ServerTaskSnapshot {
        try pop(&cancels, "cancel")
    }
}

/// A transport whose `status` call parks until the test releases it, so a test can run other
/// registry calls while a poll is suspended mid-flight.
actor GatedTransport: TaskTransport {
    private let submitResponse: ServerTaskSnapshot
    private let parkedStatus: ServerTaskSnapshot
    private let cancelResponse: ServerTaskSnapshot
    private var waiter: CheckedContinuation<Void, Never>?

    init(
        submitResponse: ServerTaskSnapshot = ServerTaskSnapshot(taskId: "T1", status: .working),
        parkedStatus: ServerTaskSnapshot,
        cancelResponse: ServerTaskSnapshot
    ) {
        self.submitResponse = submitResponse
        self.parkedStatus = parkedStatus
        self.cancelResponse = cancelResponse
    }

    /// Spins (yielding) until a `status` call is parked. Fails the test if it never is.
    func waitUntilParked(file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<100_000 {
            if waiter != nil { return }
            await Task.yield()
        }
        XCTFail("the poll never reached the transport", file: file, line: line)
    }

    var isParked: Bool { waiter != nil }

    func release() {
        waiter?.resume()
        waiter = nil
    }

    func submit(tool: String, arguments: [String: String], idempotencyKey: String) async throws -> ServerTaskSnapshot {
        submitResponse
    }

    func status(taskId: String) async throws -> ServerTaskSnapshot {
        await withCheckedContinuation { waiter = $0 }
        return parkedStatus
    }

    func find(idempotencyKey: String) async throws -> ServerTaskSnapshot? { nil }

    func respond(taskId: String, requestId: String, answer: ElicitationAnswer) async throws -> ServerTaskSnapshot {
        throw TransportError.rejected("not used")
    }

    func cancel(taskId: String) async throws -> ServerTaskSnapshot {
        cancelResponse
    }
}

/// Records whether the task was already in the store at the moment its submit was sent.
actor ProbeTransport: TaskTransport {
    let store: InMemoryTaskStore
    private(set) var storedAtSubmit: [TaskPhase?] = []
    private(set) var submitCount = 0

    init(store: InMemoryTaskStore) {
        self.store = store
    }

    func submit(tool: String, arguments: [String: String], idempotencyKey: String) async throws -> ServerTaskSnapshot {
        submitCount += 1
        storedAtSubmit.append(store.records.first { $0.localId == idempotencyKey }?.phase)
        return ServerTaskSnapshot(taskId: "T-\(idempotencyKey)", status: .working)
    }

    func status(taskId: String) async throws -> ServerTaskSnapshot { ServerTaskSnapshot(taskId: taskId, status: .working) }
    func find(idempotencyKey: String) async throws -> ServerTaskSnapshot? { nil }
    func respond(taskId: String, requestId: String, answer: ElicitationAnswer) async throws -> ServerTaskSnapshot {
        throw TransportError.rejected("not used")
    }
    func cancel(taskId: String) async throws -> ServerTaskSnapshot { ServerTaskSnapshot(taskId: taskId, status: .cancelled) }
}

/// A store whose file is corrupt and could not be moved aside.
struct UnmovableCorruptStore: TaskStore {
    func load() throws -> [TaskRecord] { throw StoreError.corrupt(quarantinedTo: nil) }
    func save(_ records: [TaskRecord]) throws {}
}

/// Submits return task ids "A", "B", ... in order; `status` parks only for one task id.
actor SelectiveGateTransport: TaskTransport {
    private let parkedTaskId: String
    private var waiter: CheckedContinuation<Void, Never>?
    private var submitted = 0
    private var calls: [String: Int] = [:]

    init(parkedTaskId: String) {
        self.parkedTaskId = parkedTaskId
    }

    func statusCalls(for taskId: String) -> Int { calls[taskId] ?? 0 }

    func waitUntilParked(file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<100_000 {
            if waiter != nil { return }
            await Task.yield()
        }
        XCTFail("the poll never reached the transport", file: file, line: line)
    }

    func release() {
        waiter?.resume()
        waiter = nil
    }

    func submit(tool: String, arguments: [String: String], idempotencyKey: String) async throws -> ServerTaskSnapshot {
        let letters = ["A", "B", "C", "D"]
        let id = submitted < letters.count ? letters[submitted] : "Z"
        submitted += 1
        return ServerTaskSnapshot(taskId: id, status: .working)
    }

    func status(taskId: String) async throws -> ServerTaskSnapshot {
        calls[taskId, default: 0] += 1
        if taskId == parkedTaskId { await withCheckedContinuation { waiter = $0 } }
        return ServerTaskSnapshot(taskId: taskId, status: .working)
    }

    func find(idempotencyKey: String) async throws -> ServerTaskSnapshot? { nil }
    func respond(taskId: String, requestId: String, answer: ElicitationAnswer) async throws -> ServerTaskSnapshot {
        throw TransportError.rejected("not used")
    }
    func cancel(taskId: String) async throws -> ServerTaskSnapshot { ServerTaskSnapshot(taskId: taskId, status: .cancelled) }
}

/// The first `status` asks a question; the second parks until released (still showing the
/// question); `respond` acknowledges. Used to answer while a poll is in flight.
actor AnswerRaceTransport: TaskTransport {
    private var statuses = 0
    private(set) var respondCalls = 0
    private var waiter: CheckedContinuation<Void, Never>?

    func waitUntilParked(file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<100_000 {
            if waiter != nil { return }
            await Task.yield()
        }
        XCTFail("the poll never reached the transport", file: file, line: line)
    }

    func release() {
        waiter?.resume()
        waiter = nil
    }

    func submit(tool: String, arguments: [String: String], idempotencyKey: String) async throws -> ServerTaskSnapshot {
        ServerTaskSnapshot(taskId: "T1", status: .working)
    }

    func status(taskId: String) async throws -> ServerTaskSnapshot {
        statuses += 1
        if statuses == 2 { await withCheckedContinuation { waiter = $0 } }
        return ServerTaskSnapshot(taskId: "T1", status: .inputRequired, inputRequest: approvalRequest())
    }

    func find(idempotencyKey: String) async throws -> ServerTaskSnapshot? { nil }

    func respond(taskId: String, requestId: String, answer: ElicitationAnswer) async throws -> ServerTaskSnapshot {
        respondCalls += 1
        return ServerTaskSnapshot(taskId: "T1", status: .working, summary: "answer received")
    }

    func cancel(taskId: String) async throws -> ServerTaskSnapshot { ServerTaskSnapshot(taskId: "T1", status: .cancelled) }
}
