#!/usr/bin/env python3
"""Break each guarantee on purpose and require that a test notices.

For every mutant: apply it to the library, require that the package still compiles, run the
test class that claims to guard it, and require that the run FAILS. A mutant that survives is
a guarantee no test is actually checking.

Run from the package root:  python3 Scripts/mutation_check.py
"""
import pathlib
import subprocess
import sys

REGISTRY = "Sources/DurableTasks/TaskRegistry.swift"
POLICY = "Sources/DurableTasks/PollPolicy.swift"
ELICITATION = "Sources/DurableTasks/Elicitation.swift"
STORE = "Sources/DurableTasks/TaskStore.swift"
TRANSPORT = "Sources/DurableTasks/Transport.swift"
MODEL = "Sources/DurableTasks/TaskModel.swift"

# (guarantee, file, original text, mutant text, test class that must fail)
MUTANTS = [
    ("nothing is sent when the write-ahead save fails",
     REGISTRY, "let durable = persist()", "let durable = persist() || true", "DurabilityTests"),
    ("the record is saved before the submit goes out",
     REGISTRY, "        records[localId] = created\n        let durable = persist()",
     "        let durable = persist()\n        records[localId] = created", "DurabilityTests"),
    ("an unacknowledged task is looked up by key, never submitted again",
     REGISTRY,
     "guard let found = try await transport.find(idempotencyKey: record.localId) else { return .orphaned }",
     "guard let found = Optional(try await transport.submit(tool: record.toolName, arguments: record.arguments, "
     "idempotencyKey: UUID().uuidString)) else { return .orphaned }",
     "DurabilityTests"),
    ("orphans are lost unless the policy allows a resubmit",
     REGISTRY, "let mayResubmit = policy.resubmitOrphans &&", "let mayResubmit = true &&", "DurabilityTests"),
    ("a resubmit is attempted at most maxResubmits times",
     REGISTRY, "current.resubmits < PollPolicy.maxResubmits", "true", "DurabilityTests"),
    ("a queued answer is delivered on the next poll (outbox)",
     REGISTRY, "if let pending = record.pendingAnswer {", "if let pending = Optional<PendingAnswer>.none {",
     "DurabilityTests"),
    ("a response older than the last one applied is dropped",
     REGISTRY, "if let last = lastAppliedIssue[localId], issue <= last {", "if false {", "OrderingTests"),
    ("final phases are never left",
     REGISTRY, "        guard !current.phase.isTerminal else {\n            emit(.staleResponseDropped, localId)",
     "        guard true else {\n            emit(.staleResponseDropped, localId)", "OrderingTests"),
    ("an answered question does not come back",
     REGISTRY, "!current.answeredRequestIds.contains(request.requestId)", "true", "OrderingTests"),
    ("silence past the threshold marks the outcome unknown",
     REGISTRY, "if silentForMs >= policy.outcomeUnknownAfterMs {", "if silentForMs >= Int64.max {",
     "LifecycleTests"),
    ("the TTL expires a task on the client clock",
     REGISTRY, "let expiresAt = current.expiresAtMs, now >= expiresAt", "let expiresAt = current.expiresAtMs, now >= Int64.max",
     "LifecycleTests"),
    ("a push hint makes the task due now",
     REGISTRY, "        dueAtMs[match.localId] = clock.nowMs()", "        _ = clock.nowMs()", "LifecycleTests"),
    ("the event log is bounded",
     REGISTRY, "if overflow > 0 { eventLog.removeFirst(overflow) }", "if false { eventLog.removeFirst(overflow) }",
     "LifecycleTests"),
    ("an unreadable store is never overwritten",
     REGISTRY, "let writable = false", "let writable = true", "RobustnessTests"),
    ("an answer is on disk before it is sent",
     REGISTRY, "let queuedDurably = persist()", "let queuedDurably = persist() || true", "RobustnessTests"),
    ("restore clamps a persisted poll interval",
     REGISTRY, "record.pollIntervalMs = PollPolicy.clampInterval(record.pollIntervalMs)", "_ = record", "RobustnessTests"),
    ("restore prunes finished tasks to the cap",
     REGISTRY, "pruneTerminalRecords(keepingRoomForNew: false)", "_ = 0", "RobustnessTests"),
    ("contact-only responses are not written every poll",
     REGISTRY, "if ignoringContact != original || contactAge >= Self.contactPersistIntervalMs {", "if true {",
     "RobustnessTests"),
    ("a resubmitted task gets a fresh TTL",
     REGISTRY, "        current.ttlAnchorMs = nil\n", "", "RobustnessTests"),
    ("a resubmit that cannot be saved is undone",
     REGISTRY, "            records[localId] = before\n            dueAtMs[localId] = Saturating.add(now,",
     "            dueAtMs[localId] = Saturating.add(now,", "RobustnessTests"),
    ("a task with an exchange in flight is not reported as due",
     REGISTRY, "where !record.phase.isTerminal && !inFlight.contains(record.localId) {", "where !record.phase.isTerminal {",
     "RobustnessTests"),
    ("a corrupt store that could not be moved aside is not overwritten",
     REGISTRY, "let movedAside = quarantinedTo != nil", "let movedAside = true", "RobustnessTests"),
    ("the first write restores first",
     REGISTRY, "let needed = !hasRestored", "let needed = false", "RobustnessTests"),
    ("overlapping poll calls re-check what is due",
     REGISTRY, "let stillDue = (dueAtMs[localId] ?? clock.nowMs()) <= clock.nowMs()", "let stillDue = true",
     "RobustnessTests"),
    ("a lost submit response is logged as such, not as a poll",
     REGISTRY, "let failed: RegistryEvent.Kind = duringSubmit", "let failed: RegistryEvent.Kind = false", "DurabilityTests"),
    ("a question stays answerable while the outcome is unknown",
     REGISTRY, "let answerablePhase = current.phase == .remote(.inputRequired) || current.phase == .outcomeUnknown",
     "let answerablePhase = current.phase == .remote(.inputRequired)", "RobustnessTests"),
    ("the quarantined store's path is reported",
     REGISTRY, "            quarantinedPath = quarantinedTo\n", "", "RobustnessTests"),
    ("an oversized request id is not stored",
     REGISTRY, "request.requestId.count <= ElicitationRequest.maxRequestIdLength", "true", "RobustnessTests"),
    ("a dismissal that cannot be saved is undone",
     REGISTRY, "            records[localId] = current\n            return false", "            return false",
     "RobustnessTests"),
    ("a prune that cannot be saved is undone",
     REGISTRY, "for record in removed { records[record.localId] = record }", "_ = removed", "RobustnessTests"),
    ("an unusable task id is never stored",
     REGISTRY, "let usableTaskId = !snapshot.taskId.isEmpty && snapshot.taskId.count <= PushHint.maxTaskIdLength",
     "let usableTaskId = true", "RobustnessTests"),
    ("restore drops a task whose id cannot be sent back",
     REGISTRY, "                record.phase = .lost\n", "", "RobustnessTests"),
    ("stored links keep the configured limit",
     REGISTRY, "let urlLimit = Saturating.increment(elicitationPolicy.maxURLLength)", "let urlLimit = 4_001",
     "RobustnessTests"),
    ("server summaries are cleaned before they are shown",
     MODEL, "String(ElicitationPolicy.clean(text).prefix(summaryLimit))", "String(text.prefix(summaryLimit))",
     "RobustnessTests"),
    ("an untrackable task is lost, not reported as a server failure",
     REGISTRY, "            current.summary = TaskRecord.unusableTaskIdSummary\n            records[localId] = current\n            transition(localId, to: .lost)",
     "            handleFailure(TransportError.rejected(\"unusable task id\"), for: localId, duringSubmit: current.taskId == nil)",
     "RobustnessTests"),
    ("a prune that cannot be saved is reported as a store failure",
     REGISTRY, "guard prunedDurably else { throw RegistryError.persistenceUnavailable }", "_ = prunedDurably",
     "RobustnessTests"),
    ("an answer queued during an in-flight poll is sent right after it",
     REGISTRY, "        } else if current.pendingAnswer != nil {", "        } else if false {", "RobustnessTests"),
    ("capacity is enforced",
     REGISTRY, "guard records.count < policy.maxRecords else", "guard true else", "LifecycleTests"),
    ("a refused prompt can only be declined",
     REGISTRY, "let allowed = Self.permits(answer, under: elicitationPolicy.evaluate(request, requestingServer: current.serverName))",
     "let allowed = true",
     "AnswerTests"),
    ("a rejected answer is forgotten so the question can be asked again",
     REGISTRY, "current.answeredRequestIds.removeAll { $0 == pending.requestId }", "_ = pending", "AnswerTests"),
    ("backoff grows with consecutive failures",
     POLICY, "let exponent = min(consecutiveFailures, 30)", "let exponent = 0", "PollPolicyTests"),
    ("the server's interval is clamped",
     POLICY, "return min(max(suggestedMs, minimumIntervalMs), maximumIntervalMs)", "return suggestedMs",
     "PollPolicyTests"),
    ("a password-format field is refused",
     ELICITATION, "let isPasswordFormat = field.format?.lowercased() == \"password\"", "let isPasswordFormat = false",
     "ElicitationPolicyTests"),
    ("single credential words are refused",
     ELICITATION, "if credentialWords.contains(word) || credentialWords.contains(singular(word)) { return true }",
     "if credentialWords.contains(singular(word)) { return true }", "ElicitationPolicyTests"),
    ("plural short words are refused (pins, otps)",
     ELICITATION, "if credentialWords.contains(word) || credentialWords.contains(singular(word)) { return true }",
     "if credentialWords.contains(word) { return true }", "ElicitationPolicyTests"),
    ("an acronym's plural s stays with it (PINs)",
     ELICITATION, "(previous.isUppercase && nextIsLower && !nextIsPluralS))", "(previous.isUppercase && nextIsLower))",
     "ElicitationPolicyTests"),
    ("a message asking for a credential refuses free-text fields",
     ELICITATION, "let messageAsksForCredential = Self.looksLikeCredential(request.message)",
     "let messageAsksForCredential = false", "ElicitationPolicyTests"),
    ("field names with control characters are refused",
     ELICITATION, "guard clean(field.name) == field.name else", "guard true else", "ElicitationPolicyTests"),
    ("phrases and long terms count inside a word (apikey, newpassword)",
     ELICITATION, "if containedCredentialTerms.contains(where: { joined.contains($0) }) { return true }", "_ = joined",
     "ElicitationPolicyTests"),
    ("2FA in capitals is refused",
     ELICITATION, "\"onetimepassword\", \"2fa\",", "\"onetimepassword\",", "ElicitationPolicyTests"),
    ("invisible characters are removed before words are matched",
     ELICITATION, "let cleaned = clean(text)", "let cleaned = text", "ElicitationPolicyTests"),
    ("default-ignorable characters (CGJ, variation selectors, fillers) are removed",
     ELICITATION, "if scalar.properties.isDefaultIgnorableCodePoint { continue }", "", "ElicitationPolicyTests"),
    ("full-width and mathematical letters are folded before matching",
     ELICITATION, "let prepared = cleaned.precomposedStringWithCompatibilityMapping", "let prepared = cleaned",
     "ElicitationPolicyTests"),
    ("the number of choices is capped",
     ELICITATION, "guard values.count <= FormSchema.maxEnumValues else", "guard true else", "ElicitationPolicyTests"),
    ("choice length is capped",
     ELICITATION, "guard values.allSatisfy({ $0.count <= FormSchema.maxEnumValueLength }) else", "guard true else",
     "ElicitationPolicyTests"),
    ("titles are length-capped",
     ELICITATION, "if let title = field.title, title.count > FormSchema.maxTitleLength {", "if false {",
     "ElicitationPolicyTests"),
    ("stored questions are bounded",
     ELICITATION, "copy.message = String(message.prefix(max(0, messageLimit)))", "copy.message = message",
     "ElicitationPolicyTests"),
    ("link hosts must be plain ASCII",
     ELICITATION, "host.unicodeScalars.allSatisfy(Self.isPlainHostScalar)", "true", "ElicitationPolicyTests"),
    ("phrases across words are refused (api + key, API keys)",
     ELICITATION, "for length in 1...3 where", "for length in 1...1 where", "ElicitationPolicyTests"),
    ("three-word credential names (one + time + code) are refused",
     ELICITATION, "for length in 1...3 where", "for length in 1...2 where", "ElicitationPolicyTests"),
    ("digits after letters split words (cvv2)",
     ELICITATION, "let letterToDigit = character.isNumber && previous.isLetter", "let letterToDigit = false",
     "ElicitationPolicyTests"),
    ("forms are held to the schema limits however they were built",
     ELICITATION, "if let problem = Self.structuralProblem(schema) { return .refused([.malformedForm(problem)]) }", "",
     "ElicitationPolicyTests"),
    ("bidi overrides are stripped from what is shown",
     ELICITATION, "case .control, .format: continue", "case .control: continue", "ElicitationPolicyTests"),
    ("the server the client chose is the one shown",
     ELICITATION, "return evaluateForm(schema, request: request, requestingServer: requestingServer ?? request.serverName)",
     "return evaluateForm(schema, request: request, requestingServer: request.serverName)", "ElicitationPolicyTests"),
    ("acronym boundaries split words (OTPCode)",
     ELICITATION, "|| (previous.isUppercase && nextIsLower && !nextIsPluralS))", "|| false)", "ElicitationPolicyTests"),
    ("links must be https",
     ELICITATION, "guard scheme == \"https\" else", "guard !scheme.isEmpty else", "ElicitationPolicyTests"),
    ("links may not embed credentials",
     ELICITATION, "guard components.user == nil, components.password == nil else", "guard true else",
     "ElicitationPolicyTests"),
    ("links are length-capped",
     ELICITATION, "guard raw.count <= maxURLLength else", "guard true else", "ElicitationPolicyTests"),
    ("enum membership is validated",
     ELICITATION, "if let allowed = field.enumValues, !allowed.contains(text) {", "if false {", "FormValidationTests"),
    ("a newer build's store file is never quarantined",
     STORE, "probe.schemaVersion > Self.schemaVersion", "false", "FileTaskStoreTests"),
    ("tasks need a new-enough revision",
     TRANSPORT, "if best >= tasksMinimumVersion, serverAdvertisesTasks {", "if serverAdvertisesTasks {",
     "ProtocolNegotiationTests"),
    ("malformed revisions are ignored",
     TRANSPORT, "guard bytes.count == 10 else { return false }", "guard true else { return false }",
     "ProtocolNegotiationTests"),
]


def run(args):
    return subprocess.run(args, capture_output=True, text=True)


def main() -> int:
    survivors = []
    for name, path, old, new, test in MUTANTS:
        file = pathlib.Path(path)
        original = file.read_text()
        if original.count(old) != 1:
            print(f"BROKEN MUTANT (pattern not found exactly once): {name}")
            return 2
        file.write_text(original.replace(old, new, 1))
        try:
            # A mutant that does not compile proves nothing about the tests.
            build = run(["swift", "build", "--build-tests"])
            if build.returncode != 0:
                print(f"BROKEN MUTANT (does not compile): {name}\n{build.stdout[-2000:]}{build.stderr[-2000:]}")
                return 2
            result = run(["swift", "test", "--skip-build", "--filter", test])
        finally:
            file.write_text(original)
        killed = result.returncode != 0
        print(f"{'KILLED  ' if killed else 'SURVIVED'}  {name}  ({test})", flush=True)
        if not killed:
            survivors.append(name)
    print(f"\n{len(MUTANTS) - len(survivors)}/{len(MUTANTS)} mutants killed")
    return 1 if survivors else 0


if __name__ == "__main__":
    sys.exit(main())
