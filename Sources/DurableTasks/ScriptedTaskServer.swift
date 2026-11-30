import Foundation

/// An in-process server that follows a script, with the faults you need to test a durable
/// client: going unreachable, losing a response after the request landed, and forgetting a
/// task. Used by the tests and by the demo app. It is not an MCP implementation.
///
/// Each `status` call on a `working` task consumes the next step of its tool's script. A task
/// that asks for input stays `input_required` until `respond` is called with that request's id.
public actor ScriptedTaskServer: TaskTransport {
    public enum Step: Sendable, Equatable {
        case working(String)
        case needsInput(ElicitationRequest)
        case complete(String)
        case fail(String)
    }

    private struct HostedTask {
        let id: String
        let key: String
        var steps: [Step]
        var cursor: Int
        var status: RemoteTaskStatus
        var request: ElicitationRequest?
        var summary: String?
    }

    public let ttlMs: Int64?
    public let pollIntervalMs: Int64?

    private let scripts: [String: [Step]]
    private var tasks: [String: HostedTask] = [:]
    private var taskIdByKey: [String: String] = [:]
    private var nextNumber = 1
    private var reachable = true
    private var loseResponses = false

    /// Tasks created (a deduplicated submit does not count).
    public private(set) var tasksCreated = 0
    /// Every `submit` call that reached the server, deduplicated or not.
    public private(set) var submitCalls = 0
    /// Every answer the server accepted, in order.
    public private(set) var acceptedAnswers: [ElicitationAnswer] = []

    public init(scripts: [String: [Step]], ttlMs: Int64? = nil, pollIntervalMs: Int64? = nil) {
        self.scripts = scripts
        self.ttlMs = ttlMs
        self.pollIntervalMs = pollIntervalMs
    }

    // MARK: Fault injection

    /// When false, every call throws `.unreachable` without touching server state.
    public func setReachable(_ value: Bool) {
        reachable = value
    }

    /// When true, requests are processed but their responses are lost (`.unreachable`):
    /// the case where a submit lands and the client never hears back.
    public func setLosesResponses(_ value: Bool) {
        loseResponses = value
    }

    /// Drops a task and its key, as a server that restarted without durable storage would.
    public func forget(taskId: String) {
        guard let task = tasks.removeValue(forKey: taskId) else { return }
        taskIdByKey[task.key] = nil
    }

    public func forgetAll() {
        tasks.removeAll()
        taskIdByKey.removeAll()
    }

    public func status(of taskId: String) -> RemoteTaskStatus? {
        tasks[taskId]?.status
    }

    // MARK: TaskTransport

    public func submit(tool: String, arguments: [String: String], idempotencyKey: String) async throws -> ServerTaskSnapshot {
        try ensureReachable()
        submitCalls = Saturating.increment(submitCalls)
        let taskId: String
        if let existing = taskIdByKey[idempotencyKey] {
            taskId = existing
        } else {
            taskId = String(format: "task-%04d", nextNumber)
            nextNumber = Saturating.increment(nextNumber)
            tasksCreated = Saturating.increment(tasksCreated)
            tasks[taskId] = HostedTask(
                id: taskId, key: idempotencyKey, steps: scripts[tool] ?? [], cursor: 0,
                status: .working, request: nil, summary: "accepted")
            taskIdByKey[idempotencyKey] = taskId
        }
        return try deliver(taskId)
    }

    public func status(taskId: String) async throws -> ServerTaskSnapshot {
        try ensureReachable()
        guard var task = tasks[taskId] else { throw TransportError.notFound }
        if task.status == .working {
            advance(&task)
            tasks[taskId] = task
        }
        return try deliver(taskId)
    }

    public func find(idempotencyKey: String) async throws -> ServerTaskSnapshot? {
        try ensureReachable()
        guard let taskId = taskIdByKey[idempotencyKey] else {
            if loseResponses { throw TransportError.unreachable }
            return nil
        }
        return try deliver(taskId)
    }

    public func respond(taskId: String, requestId: String, answer: ElicitationAnswer) async throws -> ServerTaskSnapshot {
        try ensureReachable()
        guard var task = tasks[taskId] else { throw TransportError.notFound }
        guard task.status == .inputRequired, task.request?.requestId == requestId else {
            throw TransportError.rejected("no open request \(requestId)")
        }
        acceptedAnswers.append(answer)
        task.request = nil
        switch answer {
        case .accept:
            task.status = .working
            task.summary = "answer received"
        case .decline, .cancel:
            task.status = .cancelled
            task.summary = "the user declined"
        }
        tasks[taskId] = task
        return try deliver(taskId)
    }

    public func cancel(taskId: String) async throws -> ServerTaskSnapshot {
        try ensureReachable()
        guard var task = tasks[taskId] else { throw TransportError.notFound }
        if !task.status.isTerminal {
            task.status = .cancelled
            task.request = nil
            task.summary = "cancelled by the client"
            tasks[taskId] = task
        }
        return try deliver(taskId)
    }

    // MARK: Internals

    private func ensureReachable() throws {
        guard reachable else { throw TransportError.unreachable }
    }

    private func advance(_ task: inout HostedTask) {
        guard task.cursor < task.steps.count else { return }
        let step = task.steps[task.cursor]
        task.cursor += 1
        switch step {
        case let .working(text):
            task.status = .working
            task.summary = text
        case let .needsInput(request):
            task.status = .inputRequired
            task.request = request
            task.summary = "waiting for the user"
        case let .complete(text):
            task.status = .completed
            task.summary = text
        case let .fail(text):
            task.status = .failed
            task.summary = text
        }
    }

    private func deliver(_ taskId: String) throws -> ServerTaskSnapshot {
        guard let task = tasks[taskId] else { throw TransportError.notFound }
        if loseResponses { throw TransportError.unreachable }
        return ServerTaskSnapshot(
            taskId: task.id, status: task.status, ttlMs: ttlMs, pollIntervalMs: pollIntervalMs,
            inputRequest: task.status == .inputRequired ? task.request : nil, summary: task.summary)
    }
}
