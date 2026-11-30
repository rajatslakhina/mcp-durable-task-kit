import Foundation

/// Something the registry did, kept in a bounded log for diagnostics and for the demo's timeline.
public struct RegistryEvent: Sendable, Equatable, Identifiable {
    public enum Kind: Sendable, Equatable {
        case restored(count: Int)
        case storeUnreadable(String)
        case persistedBeforeSubmit
        case acknowledged(taskId: String)
        case phaseChanged(from: TaskPhase, to: TaskPhase)
        case staleResponseDropped
        /// A status poll, lookup by key or answer delivery failed.
        case pollFailed(consecutiveFailures: Int)
        /// A submit (or resubmit) got no response. It may have landed; the next poll asks by key.
        case submitFailed(consecutiveFailures: Int)
        case adoptedByKey(taskId: String)
        case orphaned
        case resubmitted
        case pushHint
        case answerQueued(requestId: String)
        case answerDelivered(requestId: String)
        case answerRejected(requestId: String)
        case persistenceFailed
        case pruned
    }

    public let sequence: UInt64
    public let atMs: Int64
    /// Empty for registry-wide events (`restored`, `storeUnreadable`, `persistenceFailed`).
    public let localId: String
    public let kind: Kind

    public var id: UInt64 { sequence }
}

/// Whether the registry may write its store.
public enum StoreStatus: Equatable, Sendable {
    /// `restore()` has not run yet. The first call that needs the store runs it.
    case notRestored
    case ready
    /// The last `restore()` could not read the store (a newer build's file, an I/O error such
    /// as reading before the first unlock after a reboot, or a corrupt file that could not be
    /// moved aside). Writes are refused until a later `restore()` succeeds.
    case unavailable(String)
}

public enum RegistryError: Error, Equatable, Sendable {
    /// The write-ahead record could not be saved, so nothing was sent.
    case persistenceUnavailable
    case capacityExceeded(Int)
    case duplicateLocalId
    case unknownTask
    /// The server has not acknowledged the submit yet, so there is no task id to act on.
    case notAcknowledged
    case notAwaitingInput
    /// The policy refused this request, so only `decline` or `cancel` can be sent, or the
    /// accepted values do not satisfy the form.
    case answerNotAllowed
    case alreadyFinished
    case transport(TransportError)
}

/// The single source of truth for long-running agent tasks.
///
/// **Driven, not self-driving.** The registry owns no timer. The app calls `pollDueTasks()`
/// from whatever the OS lets it run: a foreground timer, a `BGAppRefreshTask`, a push handler
/// (after `handleWake(_:)`), or launch (after `restore()`). `nextPollDecision(...)` says when
/// to call it next. Scheduling stays with the code that knows the app's lifecycle.
///
/// **Guarantees** (each has a test, and each test has a mutant in `Scripts/mutation_check.py`
/// that it must catch):
/// - *Write-ahead.* A task is in the store before its submit is sent. If the save fails,
///   nothing is sent.
/// - *No blind resubmits.* A task whose submit was never acknowledged (including one
///   restored after a crash) is looked up by its idempotency key, never submitted again.
/// - *Ordering.* A response is applied only if its request was sent after the request of the
///   last response applied for that task; final statuses are never left.
/// - *Answers survive.* An answer is written to an outbox before it is sent and retried
///   until the server acknowledges or rejects it; an answered question does not reappear.
/// - *Push is a hint.* A push only makes a task due now; the poll decides its state.
/// - *Bounded.* At most `policy.maxRecords` records and `eventLogCapacity` events. (One
///   exception: if a build lowers `maxRecords`, `restore()` keeps unfinished tasks above the
///   new cap rather than drop live work, and `start` refuses new tasks until they finish.)
/// - *The store is never overwritten blind.* The first call that needs the store runs
///   `restore()` if the app has not, so nothing is written over records that were never
///   loaded. If `restore()` cannot read the store (a newer build's file, an I/O error, a
///   corrupt file that could not be moved aside), the registry refuses to write it, and
///   `start` throws `.persistenceUnavailable`, until a later `restore()` succeeds. Check
///   `storeStatus()`; on iOS, call `restore()` again when protected data becomes available.
///
/// At most one exchange per task is in flight. Each `pollDueTasks()` call polls its due tasks
/// one after another; two overlapping calls (a timer and a push handler) can run exchanges for
/// *different* tasks at the same time. `cancel(_:)` is sent immediately even if a poll for the
/// same task is in flight; the ordering rule keeps the slower poll from overwriting its result.
///
/// Store writes are synchronous on the actor. The whole set (at most `maxRecords` records) is
/// written when a record changes; a response that changes nothing but the last-contact time
/// is written at most once a minute per task.
public actor TaskRegistry {
    public static let eventLogCapacity = 200

    public let policy: PollPolicy
    public let elicitationPolicy: ElicitationPolicy

    private let transport: any TaskTransport
    private let store: any TaskStore
    private let clock: any TaskClock
    private let jitter: @Sendable () -> Double
    private let makeLocalId: @Sendable () -> String

    private var records: [String: TaskRecord] = [:]
    private var dueAtMs: [String: Int64] = [:]
    /// Per process: issue numbers restart at launch, so they are never persisted.
    private var lastAppliedIssue: [String: UInt64] = [:]
    private var issueCounter: UInt64 = 0
    private var inFlight: Set<String> = []
    private var eventLog: [RegistryEvent] = []
    private var eventCounter: UInt64 = 0
    /// False after a `restore()` that could not read the store; writes are refused until a
    /// later `restore()` succeeds, so an unreadable or newer file is never overwritten.
    private var storeWritable = true
    private var hasRestored = false
    private var quarantinedPath: String?
    private var unavailableReason: String?
    /// Last-contact time as of the last write, per task, to throttle contact-only writes.
    private var persistedContactMs: [String: Int64] = [:]
    static let contactPersistIntervalMs: Int64 = 60_000

    public init(
        transport: any TaskTransport,
        store: any TaskStore,
        clock: any TaskClock = SystemTaskClock(),
        policy: PollPolicy = PollPolicy(),
        elicitationPolicy: ElicitationPolicy = ElicitationPolicy(),
        jitter: @escaping @Sendable () -> Double = { Double.random(in: 0...1) },
        makeLocalId: @escaping @Sendable () -> String = { UUID().uuidString }
    ) {
        self.transport = transport
        self.store = store
        self.clock = clock
        self.policy = policy
        self.elicitationPolicy = elicitationPolicy
        self.jitter = jitter
        self.makeLocalId = makeLocalId
    }

    // MARK: - Lifecycle

    /// Loads persisted records (call once at launch). Every unfinished task becomes due
    /// immediately, so the next `pollDueTasks()` resumes it: a status poll for an
    /// acknowledged task, a lookup by key for one that never was, delivery of a queued answer.
    /// - Returns: how many records were restored.
    @discardableResult
    public func restore() -> Int {
        hasRestored = true
        let loaded: [TaskRecord]
        do {
            loaded = try store.load()
        } catch StoreError.corrupt(let quarantinedTo) {
            // Writing a fresh store is safe only if the unreadable file was moved aside.
            let movedAside = quarantinedTo != nil
            storeWritable = movedAside
            quarantinedPath = quarantinedTo
            unavailableReason = movedAside ? nil : "corrupt store could not be moved aside"
            emit(.storeUnreadable("corrupt; moved to \(quarantinedTo ?? "nowhere")"), "")
            return 0
        } catch {
            // A newer build's file or an I/O error: keep the file exactly as it is.
            let writable = false
            storeWritable = writable
            unavailableReason = String(describing: error)
            emit(.storeUnreadable(String(describing: error)), "")
            return 0
        }
        storeWritable = true
        unavailableReason = nil
        let now = clock.nowMs()
        var count = 0
        for loadedRecord in loaded where records[loadedRecord.localId] == nil {
            var record = loadedRecord
            // The file may come from an older build or have been edited: re-establish the
            // invariants the rest of the registry relies on.
            record.pollIntervalMs = PollPolicy.clampInterval(record.pollIntervalMs)
            record.consecutiveFailures = max(0, record.consecutiveFailures)
            record.resubmits = max(0, record.resubmits)
            // An edited or older file gets the same caps as live responses.
            if let summary = record.summary { record.summary = TaskRecord.displaySummary(summary) }
            if let question = record.pendingInput {
                record.pendingInput = question.requestId.count <= ElicitationRequest.maxRequestIdLength
                    ? boundedQuestion(question) : nil
            }
            if let taskId = record.taskId, taskId.isEmpty || taskId.count > PushHint.maxTaskIdLength {
                record.summary = TaskRecord.unusableTaskIdSummary
                record.phase = .lost
                record.pendingInput = nil
                record.pendingAnswer = nil
            }
            let overflow = record.answeredRequestIds.count - TaskRecord.answeredHistoryLimit
            if overflow > 0 { record.answeredRequestIds.removeFirst(overflow) }
            records[record.localId] = record
            persistedContactMs[record.localId] = record.lastContactMs
            if !record.phase.isTerminal { dueAtMs[record.localId] = now }
            count += 1
        }
        pruneTerminalRecords(keepingRoomForNew: false)
        emit(.restored(count: count), "")
        return count
    }

    /// Where a `restore()` in this process last moved a corrupt store, if one did (a later
    /// successful `restore()` does not clear it). The tasks in that file are
    /// not resumed: their server jobs may still be running. An app that cares can read the
    /// file and reconcile each task by its `localId` (the idempotency key) with `find`.
    public func quarantinedStorePath() -> String? {
        quarantinedPath
    }

    /// A question capped for storage, with limits one past what the policy accepts, so an
    /// oversized request is still refused rather than cut down to something acceptable.
    private func boundedQuestion(_ request: ElicitationRequest) -> ElicitationRequest {
        let urlLimit = Saturating.increment(elicitationPolicy.maxURLLength)
        let messageLimit = max(ElicitationRequest.storedMessageLimit, Saturating.increment(elicitationPolicy.maxMessageLength))
        return request.boundedForStorage(urlLimit: urlLimit, messageLimit: messageLimit)
    }

    /// Whether the registry may write its store.
    public func storeStatus() -> StoreStatus {
        guard hasRestored else { return .notRestored }
        if storeWritable { return .ready }
        return .unavailable(unavailableReason ?? "unreadable store")
    }

    /// Runs `restore()` once if the app has not, so the first write never replaces records
    /// that were never loaded.
    private func restoreIfNeeded() {
        let needed = !hasRestored
        if needed { restore() }
    }

    /// Starts a long-running tool call.
    ///
    /// The record is saved *before* the submit is sent. If the submit fails or its response
    /// is lost, the task stays `.submitting` and the next poll asks the server by key.
    public func start(tool: String, arguments: [String: String] = [:], serverName: String) async throws -> TaskRecord {
        restoreIfNeeded()
        let prunedDurably = pruneTerminalRecords()
        // If making room failed only because the store could not be written, say so: "too many
        // tasks" would send the user looking for the wrong problem.
        guard prunedDurably else { throw RegistryError.persistenceUnavailable }
        guard records.count < policy.maxRecords else { throw RegistryError.capacityExceeded(policy.maxRecords) }
        let localId = makeLocalId()
        guard records[localId] == nil else { throw RegistryError.duplicateLocalId }
        let created = TaskRecord(
            localId: localId, serverName: serverName, toolName: tool, arguments: arguments, nowMs: clock.nowMs())
        records[localId] = created
        let durable = persist()
        guard durable else {
            records[localId] = nil
            throw RegistryError.persistenceUnavailable
        }
        emit(.persistedBeforeSubmit, localId)

        let issue = nextIssue()
        inFlight.insert(localId)
        let result: Result<ServerTaskSnapshot, Error>
        do {
            result = .success(try await transport.submit(tool: tool, arguments: arguments, idempotencyKey: localId))
        } catch {
            result = .failure(error)
        }
        inFlight.remove(localId)
        switch result {
        case let .success(snapshot): apply(snapshot, issue: issue, to: localId)
        case let .failure(error): handleFailure(error, for: localId, duringSubmit: true)
        }
        return records[localId] ?? created
    }

    /// Polls every unfinished task that is due, oldest first, one at a time, and expires
    /// tasks whose TTL has passed.
    public func pollDueTasks() async {
        restoreIfNeeded()
        let now = clock.nowMs()
        for localId in Array(records.keys) {
            expireIfOverdue(localId, now: now)
        }
        let due = records.values
            .filter { !$0.phase.isTerminal && !inFlight.contains($0.localId) && (dueAtMs[$0.localId] ?? now) <= now }
            .sorted { ($0.createdAtMs, $0.localId) < ($1.createdAtMs, $1.localId) }
            .map(\.localId)
        for localId in due {
            // An overlapping call may have polled this task while we were suspended.
            let stillDue = (dueAtMs[localId] ?? clock.nowMs()) <= clock.nowMs()
            if stillDue { await poll(localId) }
        }
    }

    /// A push said this task changed. Makes it due now; does not change its state.
    /// - Returns: whether a matching unfinished task was found.
    @discardableResult
    public func handleWake(_ hint: PushHint) -> Bool {
        restoreIfNeeded()
        guard let match = records.values.first(where: { $0.taskId == hint.taskId && !$0.phase.isTerminal }) else {
            return false
        }
        dueAtMs[match.localId] = clock.nowMs()
        emit(.pushHint, match.localId)
        return true
    }

    /// Answers the question a task is waiting on.
    ///
    /// `decline` and `cancel` are always allowed. `accept` is allowed only when the policy
    /// renders the request and the values satisfy the form (or, for a link, carry no values).
    /// The answer goes into the record's outbox and is saved before it is sent.
    public func answer(_ localId: String, with answer: ElicitationAnswer) async throws {
        guard var current = records[localId] else { throw RegistryError.unknownTask }
        // A question stays answerable while the task is `.outcomeUnknown` (offline past the
        // threshold): that is exactly when the outbox earns its keep.
        let answerablePhase = current.phase == .remote(.inputRequired) || current.phase == .outcomeUnknown
        guard answerablePhase, let request = current.pendingInput, current.taskId != nil else {
            throw RegistryError.notAwaitingInput
        }
        let allowed = Self.permits(answer, under: elicitationPolicy.evaluate(request, requestingServer: current.serverName))
        guard allowed else { throw RegistryError.answerNotAllowed }

        let before = current
        current.pendingAnswer = PendingAnswer(requestId: request.requestId, answer: answer)
        current.rememberAnswered(request.requestId)
        current.pendingInput = nil
        let old = current.phase
        if old == .remote(.inputRequired) { current.phase = .remote(.working) }
        records[localId] = current
        // Outbox: the answer is on disk before it is sent. If it cannot be saved, nothing is
        // sent and the question stays on screen.
        let queuedDurably = persist()
        guard queuedDurably else {
            records[localId] = before
            throw RegistryError.persistenceUnavailable
        }
        emit(.answerQueued(requestId: request.requestId), localId)
        if old != current.phase { emit(.phaseChanged(from: old, to: current.phase), localId) }
        dueAtMs[localId] = clock.nowMs()
        await poll(localId)
    }

    /// Asks the server to cancel. Sent immediately, even if a poll for the task is in flight.
    @discardableResult
    public func cancel(_ localId: String) async throws -> TaskRecord {
        guard let current = records[localId] else { throw RegistryError.unknownTask }
        guard !current.phase.isTerminal else { throw RegistryError.alreadyFinished }
        guard let taskId = current.taskId else { throw RegistryError.notAcknowledged }
        let issue = nextIssue()
        do {
            let snapshot = try await transport.cancel(taskId: taskId)
            apply(snapshot, issue: issue, to: localId)
        } catch let error as TransportError {
            throw RegistryError.transport(error)
        } catch {
            throw RegistryError.transport(.unreachable)
        }
        return records[localId] ?? current
    }

    /// Removes a finished task. Unfinished tasks cannot be dismissed.
    @discardableResult
    public func dismiss(_ localId: String) -> Bool {
        guard let current = records[localId], current.phase.isTerminal else { return false }
        forget(localId)
        let saved = persist()
        guard saved else {
            // Keep memory and disk in agreement: a dismissal that is not on disk would undo
            // itself at the next launch.
            records[localId] = current
            return false
        }
        return true
    }

    // MARK: - Reading

    public func record(_ localId: String) -> TaskRecord? {
        records[localId]
    }

    /// All records, oldest first.
    public func allRecords() -> [TaskRecord] {
        records.values.sorted { ($0.createdAtMs, $0.localId) < ($1.createdAtMs, $1.localId) }
    }

    public func events() -> [RegistryEvent] {
        eventLog
    }

    /// What the policy says about the question a task is waiting on, if any.
    /// Evaluated against the server name the client started the task with, not the name the
    /// request claims for itself.
    public func verdict(for localId: String) -> ElicitationVerdict? {
        guard let record = records[localId], let request = record.pendingInput else { return nil }
        return elicitationPolicy.evaluate(request, requestingServer: record.serverName)
    }

    /// Everything the UI needs to show the question a task is waiting on, if any.
    public func prompt(for localId: String) -> ElicitationPrompt? {
        guard let record = records[localId], let request = record.pendingInput else { return nil }
        return elicitationPolicy.prompt(for: request, requestingServer: record.serverName)
    }

    /// Milliseconds until the next poll or expiry is due (0 if overdue), or `nil` when nothing
    /// needs scheduling now. Tasks with an exchange in flight are skipped, so ask again
    /// (`nextPollDecision`) after any registry call returns: `start`, `answer`, `cancel` and
    /// `pollDueTasks` all change what is due.
    public func nextDueInMs() -> Int64? {
        let now = clock.nowMs()
        var earliest: Int64?
        for record in records.values where !record.phase.isTerminal && !inFlight.contains(record.localId) {
            var due = dueAtMs[record.localId] ?? now
            if let expiresAt = record.expiresAtMs { due = min(due, expiresAt) }
            earliest = min(earliest ?? due, due)
        }
        return earliest.map { max(0, Saturating.subtract($0, now)) }
    }

    /// When to call `pollDueTasks()` next, or `.deferToPush` when that would fall after the
    /// remaining background time. `nil` when nothing needs scheduling.
    public func nextPollDecision(backgroundRemainingMs: Int64?) -> PollDecision? {
        guard let delay = nextDueInMs() else { return nil }
        return policy.decide(delayMs: delay, backgroundRemainingMs: backgroundRemainingMs)
    }

    // MARK: - Polling

    private enum Outcome {
        case delivered(PendingAnswer, ServerTaskSnapshot)
        case answerRejected(PendingAnswer)
        case snapshot(ServerTaskSnapshot, adoptedByKey: Bool)
        case orphaned
        case failed(Error)
    }

    private func poll(_ localId: String) async {
        guard let before = records[localId], !before.phase.isTerminal, !inFlight.contains(localId) else { return }
        if expireIfOverdue(localId, now: clock.nowMs()) { return }
        let issue = nextIssue()
        inFlight.insert(localId)
        let outcome = await exchange(for: before)
        inFlight.remove(localId)
        // This runs after a suspension point. The record may have been answered, cancelled,
        // expired or dismissed in the meantime, so everything below re-reads it.
        guard records[localId] != nil else { return }
        switch outcome {
        case let .delivered(pending, snapshot):
            settle(pending, accepted: true, localId)
            apply(snapshot, issue: issue, to: localId)
        case let .answerRejected(pending):
            settle(pending, accepted: false, localId)
        case let .snapshot(snapshot, adoptedByKey):
            if adoptedByKey { emit(.adoptedByKey(taskId: snapshot.taskId), localId) }
            apply(snapshot, issue: issue, to: localId)
        case .orphaned:
            await handleOrphan(localId)
        case let .failed(error):
            handleFailure(error, for: localId, duringSubmit: false)
        }
    }

    private func exchange(for record: TaskRecord) async -> Outcome {
        do {
            guard let taskId = record.taskId else {
                // Never acknowledged: the submit may have landed. Ask by key, never submit again.
                guard let found = try await transport.find(idempotencyKey: record.localId) else { return .orphaned }
                return .snapshot(found, adoptedByKey: true)
            }
            if let pending = record.pendingAnswer {
                do {
                    let snapshot = try await transport.respond(
                        taskId: taskId, requestId: pending.requestId, answer: pending.answer)
                    return .delivered(pending, snapshot)
                } catch TransportError.rejected(_) {
                    return .answerRejected(pending)
                }
            }
            return .snapshot(try await transport.status(taskId: taskId), adoptedByKey: false)
        } catch TransportError.notFound {
            return .orphaned
        } catch {
            return .failed(error)
        }
    }

    /// The server has no record of the task. Submit again only if the policy allows it and
    /// the resubmit budget is not spent; otherwise the task is `.lost`.
    private func handleOrphan(_ localId: String) async {
        guard var current = records[localId], !current.phase.isTerminal else { return }
        emit(.orphaned, localId)
        let mayResubmit = policy.resubmitOrphans && current.resubmits < PollPolicy.maxResubmits
        guard mayResubmit else {
            transition(localId, to: .lost)
            return
        }
        let before = current
        let now = clock.nowMs()
        current.resubmits = Saturating.increment(current.resubmits)
        current.taskId = nil
        current.phase = .submitting
        current.pendingInput = nil
        current.pendingAnswer = nil
        // A new server task gets a new TTL; the old anchor would expire it early.
        current.ttlMs = nil
        current.ttlAnchorMs = nil
        current.lastContactMs = now
        records[localId] = current
        // Write-ahead again: the spent resubmit is on disk before the submit goes out. If it
        // cannot be saved, undo it and try again on a later poll.
        guard persist() else {
            records[localId] = before
            dueAtMs[localId] = Saturating.add(now, PollPolicy.clampInterval(before.pollIntervalMs))
            return
        }
        lastAppliedIssue[localId] = nil
        emit(.phaseChanged(from: before.phase, to: current.phase), localId)
        emit(.resubmitted, localId)
        let issue = nextIssue()
        inFlight.insert(localId)
        let result: Result<ServerTaskSnapshot, Error>
        do {
            result = .success(try await transport.submit(
                tool: current.toolName, arguments: current.arguments, idempotencyKey: localId))
        } catch {
            result = .failure(error)
        }
        inFlight.remove(localId)
        guard records[localId] != nil else { return }
        switch result {
        case let .success(snapshot): apply(snapshot, issue: issue, to: localId)
        case let .failure(error): handleFailure(error, for: localId, duringSubmit: true)
        }
    }

    private func handleFailure(_ error: Error, for localId: String, duringSubmit: Bool) {
        guard var current = records[localId], !current.phase.isTerminal else { return }
        let now = clock.nowMs()
        if duringSubmit, case let .rejected(reason)? = error as? TransportError {
            // The server refused the submit itself, so there is no task to wait for.
            current.summary = TaskRecord.displaySummary("rejected: \(reason)")
            records[localId] = current
            transition(localId, to: .remote(.failed))
            return
        }
        current.consecutiveFailures = Saturating.increment(current.consecutiveFailures)
        let old = current.phase
        let silentForMs = Saturating.subtract(now, current.lastContactMs)
        if silentForMs >= policy.outcomeUnknownAfterMs {
            current.phase = .outcomeUnknown
        }
        records[localId] = current
        if old != current.phase { emit(.phaseChanged(from: old, to: current.phase), localId) }
        let failed: RegistryEvent.Kind = duringSubmit
            ? .submitFailed(consecutiveFailures: current.consecutiveFailures)
            : .pollFailed(consecutiveFailures: current.consecutiveFailures)
        emit(failed, localId)
        let delay = policy.nextDelayMs(
            intervalMs: current.pollIntervalMs, consecutiveFailures: current.consecutiveFailures, jitter: jitter())
        dueAtMs[localId] = Saturating.add(now, delay)
        _ = persist()
    }

    /// Applies one server response, if it is newer than the last one applied.
    private func apply(_ snapshot: ServerTaskSnapshot, issue: UInt64, to localId: String) {
        guard var current = records[localId] else { return }
        let original = current
        if let last = lastAppliedIssue[localId], issue <= last {
            emit(.staleResponseDropped, localId)
            return
        }
        guard !current.phase.isTerminal else {
            emit(.staleResponseDropped, localId)
            return
        }
        if let known = current.taskId, known != snapshot.taskId {
            // A response about some other task: not ours to apply.
            emit(.staleResponseDropped, localId)
            return
        }
        // The id is stored, sent back on every call and must fit a push hint; an empty or
        // oversized one is treated as a bad exchange rather than stored.
        let usableTaskId = !snapshot.taskId.isEmpty && snapshot.taskId.count <= PushHint.maxTaskIdLength
        guard usableTaskId else {
            // The server accepted the job, but this client cannot track it. That is a client-side
            // dead end (`.lost`), not a server failure: the job may well still be running.
            current.summary = TaskRecord.unusableTaskIdSummary
            records[localId] = current
            transition(localId, to: .lost)
            return
        }
        lastAppliedIssue[localId] = issue
        let now = clock.nowMs()
        if current.taskId == nil {
            current.taskId = snapshot.taskId
            emit(.acknowledged(taskId: snapshot.taskId), localId)
        }
        if let ttl = snapshot.ttlMs {
            current.ttlMs = max(0, ttl)
            if current.ttlAnchorMs == nil { current.ttlAnchorMs = now }
        }
        if let suggested = snapshot.pollIntervalMs {
            current.pollIntervalMs = PollPolicy.clampInterval(suggested)
        }
        current.lastContactMs = now
        current.consecutiveFailures = 0
        if let summary = snapshot.summary {
            current.summary = TaskRecord.displaySummary(summary)
        }

        var next = TaskPhase.remote(snapshot.status)
        var question: ElicitationRequest?
        if snapshot.status == .inputRequired {
            if let request = snapshot.inputRequest, !current.answeredRequestIds.contains(request.requestId),
               request.requestId.count <= ElicitationRequest.maxRequestIdLength {
                question = boundedQuestion(request)
            } else {
                // Already answered (the server has not caught up yet), nothing attached to ask,
                // or a request id too long to store and send back: keep waiting rather than
                // put an old or unusable question on screen.
                next = .remote(.working)
            }
        }
        current.pendingInput = question
        if next.isTerminal { current.pendingAnswer = nil }
        let old = current.phase
        current.phase = next
        records[localId] = current
        if old != next { emit(.phaseChanged(from: old, to: next), localId) }
        if next.isTerminal {
            dueAtMs[localId] = nil
        } else if current.pendingAnswer != nil {
            // An answer is waiting in the outbox (given while this exchange was in flight):
            // send it now rather than a full interval later.
            dueAtMs[localId] = now
        } else {
            dueAtMs[localId] = Saturating.add(now, PollPolicy.clampInterval(current.pollIntervalMs))
        }
        var ignoringContact = current
        ignoringContact.lastContactMs = original.lastContactMs
        let contactAge = Saturating.subtract(now, persistedContactMs[localId] ?? .min)
        if ignoringContact != original || contactAge >= Self.contactPersistIntervalMs {
            _ = persist()
        }
    }

    private func settle(_ pending: PendingAnswer, accepted: Bool, _ localId: String) {
        guard var current = records[localId], current.pendingAnswer == pending else { return }
        current.pendingAnswer = nil
        if accepted {
            emit(.answerDelivered(requestId: pending.requestId), localId)
        } else {
            // Rejected: forget it was answered, so the server's next response can ask again.
            current.answeredRequestIds.removeAll { $0 == pending.requestId }
            dueAtMs[localId] = clock.nowMs()
            emit(.answerRejected(requestId: pending.requestId), localId)
        }
        records[localId] = current
        _ = persist()
    }

    @discardableResult
    private func expireIfOverdue(_ localId: String, now: Int64) -> Bool {
        guard let current = records[localId], !current.phase.isTerminal,
              let expiresAt = current.expiresAtMs, now >= expiresAt
        else { return false }
        transition(localId, to: .expired)
        return true
    }

    private func transition(_ localId: String, to phase: TaskPhase) {
        guard var current = records[localId], current.phase != phase else { return }
        let old = current.phase
        current.phase = phase
        if phase.isTerminal {
            current.pendingInput = nil
            current.pendingAnswer = nil
            dueAtMs[localId] = nil
        }
        records[localId] = current
        emit(.phaseChanged(from: old, to: phase), localId)
        _ = persist()
    }

    // MARK: - Housekeeping

    /// Drops the oldest finished records until the set fits the cap (with room for one more
    /// when `keepingRoomForNew`).
    /// - Returns: false only when finished records had to be pruned and that could not be
    ///   saved (they are put back); true otherwise, including when nothing needed pruning.
    @discardableResult
    private func pruneTerminalRecords(keepingRoomForNew: Bool = true) -> Bool {
        var excess = records.count - policy.maxRecords + (keepingRoomForNew ? 1 : 0)
        guard excess > 0 else { return true }
        let finished = records.values
            .filter { $0.phase.isTerminal }
            .sorted { ($0.createdAtMs, $0.localId) < ($1.createdAtMs, $1.localId) }
        var removed: [TaskRecord] = []
        for record in finished where excess > 0 {
            forget(record.localId)
            removed.append(record)
            excess -= 1
        }
        guard !removed.isEmpty else { return true }
        let saved = persist()
        guard saved else {
            // Put them back: pruning that is not on disk would undo itself at the next launch.
            for record in removed { records[record.localId] = record }
            return false
        }
        for record in removed { emit(.pruned, record.localId) }
        return true
    }

    private func forget(_ localId: String) {
        records[localId] = nil
        dueAtMs[localId] = nil
        lastAppliedIssue[localId] = nil
        persistedContactMs[localId] = nil
    }

    private func persist() -> Bool {
        guard storeWritable else {
            emit(.persistenceFailed, "")
            return false
        }
        do {
            let snapshot = allRecords()
            try store.save(snapshot)
            for record in snapshot { persistedContactMs[record.localId] = record.lastContactMs }
            return true
        } catch {
            emit(.persistenceFailed, "")
            return false
        }
    }

    private func nextIssue() -> UInt64 {
        if issueCounter < .max { issueCounter += 1 }
        return issueCounter
    }

    private func emit(_ kind: RegistryEvent.Kind, _ localId: String) {
        if eventCounter < .max { eventCounter += 1 }
        eventLog.append(RegistryEvent(sequence: eventCounter, atMs: clock.nowMs(), localId: localId, kind: kind))
        let overflow = eventLog.count - Self.eventLogCapacity
        if overflow > 0 { eventLog.removeFirst(overflow) }
    }

    static func permits(_ answer: ElicitationAnswer, under verdict: ElicitationVerdict) -> Bool {
        switch (answer, verdict) {
        case (.decline, _), (.cancel, _):
            return true
        case let (.accept(values), .form(spec)):
            return spec.check(values).isEmpty
        case let (.accept(values), .link):
            return values.isEmpty
        case (.accept, .refused):
            return false
        }
    }
}
