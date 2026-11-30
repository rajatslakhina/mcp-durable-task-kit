import Foundation

/// The status values a server reports for a task (the wire states).
public enum RemoteTaskStatus: String, Codable, Sendable, CaseIterable {
    case working
    case inputRequired = "input_required"
    case completed
    case failed
    case cancelled

    /// `completed`, `failed` and `cancelled` are final: no later response can move a task out of them.
    public var isTerminal: Bool {
        switch self {
        case .completed, .failed, .cancelled: return true
        case .working, .inputRequired: return false
        }
    }
}

/// Where a task is from the client's point of view.
///
/// It is a superset of `RemoteTaskStatus`: four of its cases describe things the server
/// never says, because they are facts about the client's knowledge rather than the task.
public enum TaskPhase: Codable, Sendable, Equatable {
    /// Written to the store; the submit has not been acknowledged. It may or may not have
    /// reached the server, which is why the next poll asks by idempotency key instead of
    /// submitting again.
    case submitting
    /// The latest status the server reported.
    case remote(RemoteTaskStatus)
    /// No successful exchange for longer than `PollPolicy.outcomeUnknownAfterMs`.
    /// Not terminal: the next successful poll replaces it with what the server says.
    case outcomeUnknown
    /// The task's TTL ran out on the client clock before a final status arrived. Terminal.
    case expired
    /// The server has no record of the task (or of its idempotency key) and the policy does
    /// not allow submitting it again. Terminal.
    case lost

    public var isTerminal: Bool {
        switch self {
        case let .remote(status): return status.isTerminal
        case .expired, .lost: return true
        case .submitting, .outcomeUnknown: return false
        }
    }

    /// A short human-readable label, for logs and UI.
    public var label: String {
        switch self {
        case .submitting: return "submitting"
        case let .remote(status): return status.rawValue
        case .outcomeUnknown: return "outcome unknown"
        case .expired: return "expired"
        case .lost: return "lost"
        }
    }
}

/// One response from the server about one task.
public struct ServerTaskSnapshot: Codable, Sendable, Equatable {
    public var taskId: String
    public var status: RemoteTaskStatus
    /// How long the server keeps the task, in milliseconds, measured by this client from the
    /// first response that carries it. `nil` means the server did not say.
    public var ttlMs: Int64?
    /// The server's suggested poll interval. The client clamps it to 250 ms ... 30 s.
    public var pollIntervalMs: Int64?
    /// Present when `status == .inputRequired`.
    public var inputRequest: ElicitationRequest?
    /// Optional progress or result text, shown to the user (cleaned of invisible and bidi
    /// characters, truncated to 500 characters).
    public var summary: String?

    public init(
        taskId: String,
        status: RemoteTaskStatus,
        ttlMs: Int64? = nil,
        pollIntervalMs: Int64? = nil,
        inputRequest: ElicitationRequest? = nil,
        summary: String? = nil
    ) {
        self.taskId = taskId
        self.status = status
        self.ttlMs = ttlMs
        self.pollIntervalMs = pollIntervalMs
        self.inputRequest = inputRequest
        self.summary = summary
    }
}

/// An answer the user gave that the server has not acknowledged yet (an outbox entry).
public struct PendingAnswer: Codable, Sendable, Equatable {
    public let requestId: String
    public let answer: ElicitationAnswer
}

/// Everything the client knows about one task. This is what the store persists, so it is
/// what survives the app being suspended, killed or rebooted.
public struct TaskRecord: Codable, Sendable, Equatable, Identifiable {
    public var id: String { localId }

    /// Generated on the client before anything is sent. It doubles as the idempotency key,
    /// so "did my submit land?" can be asked after a crash.
    public let localId: String
    public let serverName: String
    public let toolName: String
    /// Kept so the task can be resubmitted when `PollPolicy.resubmitOrphans` allows it.
    /// Stored in the clear (under file protection): do not pass secrets as arguments.
    public let arguments: [String: String]
    public let createdAtMs: Int64

    public internal(set) var taskId: String?
    public internal(set) var phase: TaskPhase
    public internal(set) var ttlMs: Int64?
    /// Client-clock time of the first response that carried a TTL.
    public internal(set) var ttlAnchorMs: Int64?
    /// Always within `PollPolicy.minimumIntervalMs ... PollPolicy.maximumIntervalMs`.
    public internal(set) var pollIntervalMs: Int64
    /// Client-clock time of the last successful exchange with the server.
    public internal(set) var lastContactMs: Int64
    public internal(set) var consecutiveFailures: Int
    /// The question currently waiting for the user, if any.
    public internal(set) var pendingInput: ElicitationRequest?
    /// The user's answer, until the server acknowledges it.
    public internal(set) var pendingAnswer: PendingAnswer?
    /// Request ids the user has already answered (the most recent 16), so a response that
    /// still shows an answered question does not put the form back on screen.
    public internal(set) var answeredRequestIds: [String]
    public internal(set) var resubmits: Int
    public internal(set) var summary: String?

    /// The client-clock time at which the task expires, or `nil` when the server sent no TTL.
    public var expiresAtMs: Int64? {
        guard let ttlMs, let ttlAnchorMs else { return nil }
        return Saturating.add(ttlAnchorMs, ttlMs)
    }

    static let answeredHistoryLimit = 16
    static let summaryLimit = 500
    static let unusableTaskIdSummary =
        "server task id is empty or longer than 128 characters; the job may still be running"

    /// Server text as it may be shown: invisible and bidi-override characters removed, capped.
    static func displaySummary(_ text: String) -> String {
        String(ElicitationPolicy.clean(text).prefix(summaryLimit))
    }

    init(localId: String, serverName: String, toolName: String, arguments: [String: String], nowMs: Int64) {
        self.localId = localId
        self.serverName = serverName
        self.toolName = toolName
        self.arguments = arguments
        self.createdAtMs = nowMs
        self.taskId = nil
        self.phase = .submitting
        self.ttlMs = nil
        self.ttlAnchorMs = nil
        self.pollIntervalMs = PollPolicy.defaultIntervalMs
        self.lastContactMs = nowMs
        self.consecutiveFailures = 0
        self.pendingInput = nil
        self.pendingAnswer = nil
        self.answeredRequestIds = []
        self.resubmits = 0
        self.summary = nil
    }

    mutating func rememberAnswered(_ requestId: String) {
        answeredRequestIds.removeAll { $0 == requestId }
        answeredRequestIds.append(requestId)
        let overflow = answeredRequestIds.count - Self.answeredHistoryLimit
        if overflow > 0 { answeredRequestIds.removeFirst(overflow) }
    }
}
