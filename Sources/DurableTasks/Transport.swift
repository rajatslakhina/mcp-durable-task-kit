import Foundation

/// The port the registry talks to. An adapter maps it onto a real MCP connection
/// (streamable HTTP, or whatever the server negotiated); tests and the demo use
/// `ScriptedTaskServer`.
///
/// The registry relies on three properties of the server, and they are requirements a lead
/// puts on the server team, not things the client can enforce:
/// 1. **Submits are idempotent by key.** A second `submit` with the same `idempotencyKey`
///    returns the existing task instead of starting another one.
/// 2. **Responses are linearizable per task.** A request sent later reflects server state at
///    least as new as one sent earlier. The registry uses this to drop late responses.
/// 3. **Answers are idempotent by request id.** Answer delivery is at-least-once: after a lost
///    acknowledgement the outbox sends the same `respond` again, so the server must accept a
///    repeat as a no-op or reject it.
///
/// And one requirement on the adapter: **every call must time out.** The registry sets no
/// deadline of its own, and polls within one `pollDueTasks()` call run one after another, so a
/// call that hangs holds up every task queued behind it.
public protocol TaskTransport: Sendable {
    func submit(tool: String, arguments: [String: String], idempotencyKey: String) async throws -> ServerTaskSnapshot
    func status(taskId: String) async throws -> ServerTaskSnapshot
    /// Looks a task up by the idempotency key it was submitted with. `nil` means the server
    /// has no task for that key.
    func find(idempotencyKey: String) async throws -> ServerTaskSnapshot?
    func respond(taskId: String, requestId: String, answer: ElicitationAnswer) async throws -> ServerTaskSnapshot
    func cancel(taskId: String) async throws -> ServerTaskSnapshot
}

public enum TransportError: Error, Equatable, Sendable {
    /// The request may or may not have reached the server.
    case unreachable
    /// The server has no task with that id.
    case notFound
    /// The server understood the request and refused it.
    case rejected(String)
}

/// The outcome of protocol negotiation.
public enum TransportMode: Equatable, Sendable {
    /// Both sides speak a revision with durable tasks and the server advertises them.
    case durableTasks(protocolVersion: String)
    /// A common revision exists, but without durable tasks. Calls are synchronous and die
    /// with the process: the feature must not promise the user that work survives.
    case synchronousOnly(protocolVersion: String)
    case incompatible
}

/// Picks the newest protocol revision both sides support, and whether tasks are on.
public enum ProtocolNegotiator {
    /// The revision this kit treats as the first with durable tasks (the MCP revision named in
    /// Anthropic's 24 Nov 2026 Tasks and Elicitation announcement).
    public static let tasksMinimumVersion = "2026-07-28"

    ///
    /// Elicitation has been in MCP since the 2025-06-18 revision, and tasks first appeared, as
    /// an experimental feature, in 2025-11-25. This client only treats the GA shape as durable,
    /// so by default an older server that advertises experimental tasks is `.synchronousOnly`.
    /// Pass an earlier `tasksMinimumVersion` if you have verified that server's task semantics.
    public static func negotiate(
        clientVersions: [String],
        serverVersions: [String],
        serverAdvertisesTasks: Bool,
        tasksMinimumVersion: String = ProtocolNegotiator.tasksMinimumVersion
    ) -> TransportMode {
        let client = Set(clientVersions.filter(isRevision))
        let server = Set(serverVersions.filter(isRevision))
        // Revisions are YYYY-MM-DD, so string order is date order.
        guard let best = client.intersection(server).max() else { return .incompatible }
        if best >= tasksMinimumVersion, serverAdvertisesTasks {
            return .durableTasks(protocolVersion: best)
        }
        return .synchronousOnly(protocolVersion: best)
    }

    /// `YYYY-MM-DD`, digits only. Anything else is ignored rather than compared.
    static func isRevision(_ text: String) -> Bool {
        let bytes = Array(text.utf8)
        guard bytes.count == 10 else { return false }
        for (index, byte) in bytes.enumerated() {
            let isDash = byte == UInt8(ascii: "-")
            let isDigit = byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9")
            if index == 4 || index == 7 {
                if !isDash { return false }
            } else if !isDigit {
                return false
            }
        }
        return true
    }
}

/// A push notification that says "task X changed".
///
/// It is only a hint. The payload is not authenticated end to end and can be stale or
/// reordered by APNs, so the registry never takes a status from it. It only makes that task
/// due for a poll now, and the poll's answer is what changes state.
public struct PushHint: Equatable, Sendable {
    public static let maxTaskIdLength = 128

    public let taskId: String

    /// Reads `{"mcpTask": {"taskId": "..."}}` from a notification's `userInfo`.
    /// Any status in the payload is ignored on purpose.
    public static func parse(_ userInfo: [AnyHashable: Any]) -> PushHint? {
        guard let block = userInfo["mcpTask"] as? [String: Any],
              let taskId = block["taskId"] as? String,
              !taskId.isEmpty, taskId.count <= maxTaskIdLength
        else { return nil }
        return PushHint(taskId: taskId)
    }
}

/// Milliseconds since 1970. A wall clock, on purpose: a task outlives the process and can
/// outlive a reboot, and a monotonic clock restarts at boot. The cost: a jump moves the
/// registry's deadlines. Jumping backwards delays the unknown threshold and TTL expiry by the
/// size of the jump (elapsed time never goes negative, so nothing traps); jumping forwards,
/// such as the user changing the date, can expire live tasks early.
public protocol TaskClock: Sendable {
    func nowMs() -> Int64
}

public struct SystemTaskClock: TaskClock {
    public init() {}

    public func nowMs() -> Int64 {
        // A real date is about 1.8e12 ms, far inside Int64's range, so this cannot trap.
        Int64((Date().timeIntervalSince1970 * 1_000).rounded(.down))
    }
}

/// A clock that moves only when told to. Used by tests and by the demo's time controls.
public final class ManualTaskClock: TaskClock, @unchecked Sendable {
    // @unchecked Sendable: `current` is read and written only while `lock` is held.
    private let lock = NSLock()
    private var current: Int64

    public init(startMs: Int64 = 1_800_000_000_000) {
        self.current = startMs
    }

    public func nowMs() -> Int64 {
        lock.withLock { current }
    }

    public func advance(byMs delta: Int64) {
        lock.withLock { current = Saturating.add(current, delta) }
    }

    public func set(_ ms: Int64) {
        lock.withLock { current = ms }
    }
}
