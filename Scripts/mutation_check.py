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
    ("capacity is enforced",
     REGISTRY, "guard records.count < policy.maxRecords else", "guard true else", "LifecycleTests"),
    ("a refused prompt can only be declined",
     REGISTRY, "let allowed = Self.permits(answer, under: elicitationPolicy.evaluate(request))", "let allowed = true",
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
    ("compound credential names (api + key) are refused",
     ELICITATION, "zip(words, words.dropFirst())", "zip(words, [String]())", "ElicitationPolicyTests"),
    ("acronym boundaries split words (OTPCode)",
     ELICITATION, "(previous.isUppercase && nextIsLower)", "false", "ElicitationPolicyTests"),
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
