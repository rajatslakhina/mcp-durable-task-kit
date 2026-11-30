# DurableTasks

**Agent jobs that outlive the app's process: an iOS client for long-running MCP tool calls and elicitation that survives suspension, process death, lost responses and a server pausing to ask the user something.**

[![CI](https://github.com/rajatslakhina/mcp-durable-task-kit/actions/workflows/ci.yml/badge.svg)](https://github.com/rajatslakhina/mcp-durable-task-kit/actions/workflows/ci.yml)
![Swift 6](https://img.shields.io/badge/Swift-6-orange) ![iOS 17+ · macOS 14+](https://img.shields.io/badge/platforms-iOS%2017%2B%20%C2%B7%20macOS%2014%2B-blue) ![License: MIT](https://img.shields.io/badge/license-MIT-lightgrey)

A synchronous `tools/call` has roughly 30 to 60 seconds before something times out. Agent work now runs for minutes or hours, so the MCP Tasks and Elicitation features Anthropic made generally available on 24 Nov 2026 (MCP revision 2026-07-28) let a server return a **task handle** instead (`taskId`, a status of `working` / `input_required` / `completed` / `failed` / `cancelled`, a TTL and a suggested poll interval) and pause the task to **ask the user** for structured input (elicitation).

On a desktop, the hard part is polling. On a phone, it's everything else: iOS suspends the app mid-task, kills it under memory pressure, drops the network in a lift, and wakes it later with a push that may be stale. The questions a lead has to answer before shipping this are system questions:

- The app died between sending the submit and hearing back. **Did the job start? Do we send it again?**
- The phone has been offline for six minutes. **Has the job failed, or do we just not know?**
- The user answered the agent's question, then the app was killed. **Did the answer arrive?**
- The agent asks for "your production API key". **Do we render that form?**

This package answers each of them in code, and each answer has a test that fails if the code is broken (enforced by a mutation check in CI).

<p align="center"><img src="https://raw.githubusercontent.com/rajatslakhina/mcp-durable-task-demo-app/main/Demo/Screenshots/1-crash-recovery.png" width="300" alt="The demo after a simulated crash: the submit landed but its response was lost, the app was killed, and on relaunch the task was found by its idempotency key instead of being submitted again"></p>

Demo app: (added after the companion repo is pushed — see below)

## Why this matters

Long-running agent work turns an AI feature into a distributed system with a phone as one of its nodes. The common client is a `while` loop around `tools/call` held in a view model. It works in the simulator and fails in the field in four ways, each of which is a support ticket:

| Failure | What the naive client does | What this package does |
|---|---|---|
| App killed after the submit lands, before the ack | Forgets the job, or resubmits it on relaunch (two migrations, two charges) | Saves the task **before** sending; on relaunch asks the server **by idempotency key** and adopts the job it finds |
| Long silence (tunnel, flight mode) | Shows "failed" (wrong) or spins forever | Backs off with jitter; after 5 minutes of silence marks it **`outcomeUnknown`**, which is not terminal and resolves on the next successful poll |
| Answer given, app killed before it was sent | Answer lost; job waits for input until its TTL | Answer goes to an **outbox** saved before sending, retried until the server accepts or rejects it |
| Server asks for a credential | Renders whatever schema arrives | An **elicitation policy** refuses credential-looking fields, insecure links and links with embedded credentials; the user can only decline |

## Architecture

```
 Feature UI ──► TaskRegistry (actor, single source of truth)
                  │   write-ahead ─► TaskStore ── FileTaskStore (atomic JSON, file protection)
                  │                             └ InMemoryTaskStore (tests)
                  │   transport  ─► TaskTransport (port) ── your MCP adapter
                  │                                     └ ScriptedTaskServer (tests, demo)
                  │   policy     ─► PollPolicy (intervals, backoff, unknown threshold, caps)
                  │                ElicitationPolicy ─► FormSpec (render + validate)
                  ▲
   app lifecycle: restore() at launch · pollDueTasks() from timer / BGAppRefreshTask / push
                  handleWake(PushHint) on push · nextPollDecision(backgroundRemainingMs:)
```

| Type | Job |
|---|---|
| `TaskRegistry` | Actor that owns every record. Write-ahead submits, lookup-by-key reconciliation, per-task single-flight polling, ordering of responses, TTL expiry, the answer outbox, capacity and pruning, a bounded event log. |
| `TaskRecord`, `TaskPhase` | What survives the process. `TaskPhase` adds four client-side states the server never sends: `submitting`, `outcomeUnknown`, `expired`, `lost`. |
| `TaskTransport` | The port to the server: `submit`, `status`, `find(idempotencyKey:)`, `respond`, `cancel`. Its doc comment states the two server guarantees the client relies on. |
| `PollPolicy` | Clamps the server's interval to 250 ms … 30 s, doubles it per consecutive failure (capped, jittered into the top half of the window), sets the 5-minute unknown threshold, and hands over to push when the background budget would run out. Pure and exactly testable. |
| `ElicitationPolicy`, `FormSchema`, `FormSpec` | Decodes the flat JSON Schema elicitation uses (nested objects and arrays are rejected, not half-rendered), refuses credential prompts and unsafe links, names the server that is asking, and validates answers (types, enums, lengths, ranges, required fields). |
| `TaskStore`, `FileTaskStore` | Atomic JSON writes with `completeFileProtectionUntilFirstUserAuthentication` on iOS, so a background wake can read the store while the device is locked. A corrupt file is moved aside, not overwritten; a file from a newer build is left untouched. |
| `PushHint` | Parses a task-changed push. Takes only the task id: any status in the payload is ignored. |
| `ProtocolNegotiator` | Picks the newest common `YYYY-MM-DD` revision (malformed ones are ignored, not string-compared) and says whether durable tasks are on. A synchronous-only server gets `.synchronousOnly`, so the feature knows it must not promise durability. |
| `ScriptedTaskServer` | An in-process scripted server with fault injection (unreachable, response lost after the request landed, server forgets the task). Not an MCP implementation. |

## Design decisions (and what was rejected)

**1. Write-ahead, then ask by key. Never blind-resubmit.** The record is saved before the submit leaves the device, and if that save fails nothing is sent. A task that was never acknowledged (including one restored after a crash) is looked up with `find(idempotencyKey:)`. *Rejected:* resubmitting on relaunch. It turns every crash in the ack window into a duplicate job, and for a migration or a payment that is the worst outcome available. *Trade-off:* the server must support lookup by key and deduplicate submits by key. That is a requirement on the server team, and the `TaskTransport` docs say so.

**2. "Outcome unknown" is a state, not an error.** After `outcomeUnknownAfterMs` (default 5 minutes, the threshold launch coverage reports for Claude Code's own client) without a successful exchange, the task becomes `.outcomeUnknown`. It is deliberately not terminal: the next successful poll replaces it with whatever the server says. *Rejected:* timing out to `failed`. The job may well have finished, and telling the user it failed invites them to run it again.

**3. Order by when the request was sent, not when the response arrived.** Every exchange takes a per-process issue number; a response is applied only if its request was sent after the request of the last response applied. Final phases are never left. `cancel` is sent immediately even while a poll is in flight, and this rule is what stops the slower poll from undoing it (`testALateResponseSentBeforeACancelDoesNotPutTheFormBack`). *Trade-off:* this relies on the server answering a later request with state at least as new as an earlier one (linearizable per task), which is stated on `TaskTransport`.

**4. An answer is a durable message, not a function call.** `answer(_:with:)` writes the answer to the record's outbox, marks the request as answered, and only then sends it. Delivery is retried on every poll until the server acknowledges or rejects it; a rejected answer is forgotten, so the server's next response can ask again. A response that still shows an answered question (the server has not caught up) does not put the form back on screen.

**5. Push is a hint.** APNs payloads are not authenticated end to end and can arrive late or out of order. `handleWake(_:)` makes the task due for a poll now and changes nothing else; the poll's answer is what changes state (`testAPushHintMakesTheTaskDueNowWithoutChangingItsState`). *Rejected:* trusting a "completed" in the payload. A replayed or forged push would close a job that is still running.

**6. The server decides what to ask; the app decides what it will show.** `ElicitationPolicy` fails closed. It splits field names and titles into words (`apiKey`, `API-Key`, `OTPCode` → `otp`, `code`) and refuses any field that looks like a password, token, key, PIN, secret, one-time code, card security code or seed phrase, plus `format: "password"`. Links must be plain `https`, must not embed a user name or password, are capped at 4,000 characters, and can be restricted to an allow-list. A refused request can only be declined, and the registry enforces that, not just the UI. *Trade-off:* false positives (`tokenCount` is refused). For a prompt an agent wrote, a false positive costs one decline; a false negative costs a credential.

**7. Driven, not self-driving.** The registry owns no timer. The app calls `pollDueTasks()` from what iOS actually lets it run (a foreground timer, a `BGAppRefreshTask`, a push handler, launch), and `nextPollDecision(backgroundRemainingMs:)` returns either the next delay or `.deferToPush` when the background budget would run out first. *Rejected:* an internal `Task` loop. It hides the scheduling decision from the code that knows the app's lifecycle, and iOS will suspend it at an arbitrary point anyway.

**8. A wall clock, guarded.** Tasks outlive the process and can outlive a reboot, and monotonic clocks restart at boot, so timestamps are wall-clock milliseconds. Every sum and difference saturates (no arithmetic reachable from the public API can trap), elapsed time is never treated as negative, and the TTL is measured from the first response that carried it, on the client's clock.

## Using it

```swift
import DurableTasks

let registry = TaskRegistry(
    transport: MyMCPTaskTransport(session: mcpSession),   // your adapter for the TaskTransport port
    store: FileTaskStore(url: appSupport.appendingPathComponent("agent-tasks.json")))

// At launch: resume everything that was in flight when the app last died.
await registry.restore()
await registry.pollDueTasks()

// Start a job.
let task = try await registry.start(tool: "migrate-db", arguments: ["table": "orders"], serverName: "build-agent")

// From a timer, BGAppRefreshTask or push handler:
if let hint = PushHint.parse(notification.request.content.userInfo) { await registry.handleWake(hint) }
await registry.pollDueTasks()
switch await registry.nextPollDecision(backgroundRemainingMs: remainingBackgroundMs) {
case let .pollAfter(ms)?: schedulePoll(in: ms)
case .deferToPush?, nil: break                       // a push or the next launch resumes it
}

// When a task is waiting for the user:
if case let .form(spec)? = await registry.verdict(for: task.localId) {
    let values = try spec.validate(textFieldValues).get()
    try await registry.answer(task.localId, with: .accept(values))
}
```

Add it with Swift Package Manager:

```swift
.package(url: "https://github.com/rajatslakhina/mcp-durable-task-kit.git", from: "1.0.0")
```

## Verification

(Written after CI reports — see below.)

## Honest limits

- **Not an MCP implementation.** The package defines the client-side state machine and a `TaskTransport` port. Mapping that port onto a real MCP session (JSON-RPC framing, streamable HTTP, auth) is your adapter's job, and no adapter ships here. `ScriptedTaskServer` is a test double.
- **It relies on two server properties it cannot enforce:** idempotent submits with lookup by key, and per-task linearizable responses. Against a server without them, "no duplicate jobs" and "late responses are dropped" do not hold.
- **The 2026-07-28 revision and the 5-minute threshold come from Anthropic's 24 Nov announcement and launch coverage**, not from a spec this package was tested against. Both are parameters (`ProtocolNegotiator.tasksMinimumVersion` is a constant you can compare against your own; `outcomeUnknownAfterMs` is configurable).
- **The credential filter is a word list.** It catches the common spellings and is tested against them; it will not catch a field called `q7` titled in another language. Treat it as a floor, with a server allow-list on top.
- **Arguments are persisted in the clear** (under file protection) so a forgotten task can be resubmitted. Do not pass secrets as tool arguments.
- **No real device runs.** Background execution, APNs delivery and file protection while locked were not exercised on hardware. The demo app ran on an iOS Simulator (see Verification), and everything in the test suite runs on macOS.
- **Polls run one at a time per registry.** That keeps the ordering reasoning simple; a client with hundreds of concurrent tasks would want bounded parallelism.

## License

MIT
