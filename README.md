# DurableTasks

**Agent jobs that outlive the app's process: an iOS client for long-running MCP tool calls and elicitation that survives suspension, process death, lost responses and a server pausing to ask the user something.**

[![CI](https://github.com/rajatslakhina/mcp-durable-task-kit/actions/workflows/ci.yml/badge.svg)](https://github.com/rajatslakhina/mcp-durable-task-kit/actions/workflows/ci.yml)
![Swift 6](https://img.shields.io/badge/Swift-6-orange) ![iOS 17+ · macOS 14+](https://img.shields.io/badge/platforms-iOS%2017%2B%20%C2%B7%20macOS%2014%2B-blue) ![License: MIT](https://img.shields.io/badge/license-MIT-lightgrey)

A synchronous `tools/call` has roughly 30 to 60 seconds before something times out. Agent work now runs for minutes or hours, so with MCP Tasks and Elicitation, which Anthropic [made generally available on 24 Nov 2026](https://claude.com/resources/articles/skills-over-mcp-tasks-and-more) (MCP revision 2026-07-28; elicitation has existed since 2025-06-18 and tasks were experimental in 2025-11-25), a server can return a **task handle** instead (`taskId`, a status of `working` / `input_required` / `completed` / `failed` / `cancelled`, a TTL and a suggested poll interval) and pause the task to **ask the user** for structured input (elicitation).

On a desktop, the hard part is polling. On a phone, it's everything else: iOS suspends the app mid-task, kills it under memory pressure, drops the network in a lift, and wakes it later with a push that may be stale. The questions a lead has to answer before shipping this are system questions:

- The app died between sending the submit and hearing back. **Did the job start? Do we send it again?**
- The phone has been offline for six minutes. **Has the job failed, or do we just not know?**
- The user answered the agent's question, then the app was killed. **Did the answer arrive?**
- The agent asks for "your production API key". **Do we render that form?**

This package answers each of them in code. Each guarantee has a test, and CI runs a mutation check that breaks each guarantee in at least one place and requires its test to fail.

<p align="center"><img src="https://raw.githubusercontent.com/rajatslakhina/mcp-durable-task-demo-app/main/Demo/Screenshots/1-crash-recovery.png" width="300" alt="The demo after a simulated crash: the submit landed but its response was lost, the app was killed, and on relaunch the task was found by its idempotency key instead of being submitted again"></p>

Demo app: (added after the companion repo is pushed)

## Why this matters

Long-running agent work turns an AI feature into a distributed system with a phone as one of its nodes. The common client is a `while` loop around `tools/call` held in a view model. It works in the simulator and fails in the field in four ways, each of which is a support ticket:

| Failure | What the naive client does | What this package does |
|---|---|---|
| App killed after the submit lands, before the ack | Forgets the job, or resubmits it on relaunch (two migrations, two charges) | Saves the task **before** sending; on relaunch asks the server **by idempotency key** and adopts the job it finds |
| Long silence (tunnel, flight mode) | Shows "failed" (wrong) or spins forever | Backs off with jitter; after 5 minutes of silence marks it **`outcomeUnknown`**, which is not terminal and resolves on the next successful poll |
| Answer given, app killed before it was sent | Answer lost; job waits for input until its TTL | Answer goes to an **outbox** saved before sending, retried until the server accepts or rejects it |
| Server asks for a credential, or pretends to be someone else | Renders whatever schema arrives, under whatever name the server gives itself | An **elicitation policy** refuses credential-looking fields, insecure links and links with embedded credentials (the user can only decline), and the card names the server *the app* started the task with, flagging a request that calls itself something else |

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
| `TaskRegistry` | Actor that owns every record. Write-ahead submits, lookup-by-key reconciliation, per-task single-flight polling, ordering of responses, TTL expiry, the answer outbox, capacity and pruning, a bounded event log, and a refusal to overwrite a store it could not read. |
| `TaskRecord`, `TaskPhase` | What survives the process. `TaskPhase` adds four client-side states the server never sends: `submitting`, `outcomeUnknown`, `expired`, `lost`. |
| `TaskTransport` | The port to the server: `submit`, `status`, `find(idempotencyKey:)`, `respond`, `cancel`. Its doc comment states the three server guarantees the client relies on, and that the adapter must time out every call. |
| `PollPolicy` | Clamps the server's interval to 250 ms … 30 s, doubles it per consecutive failure (capped, jittered into the top half of the window), sets the 5-minute unknown threshold, and hands over to push when the background budget would run out. Pure and exactly testable. |
| `ElicitationPolicy`, `ElicitationPrompt`, `FormSchema`, `FormSpec` | Decodes the flat JSON Schema elicitation uses (nested objects and arrays are rejected, not half-rendered) and re-checks those limits on any form however it was built, refuses credential prompts and unsafe links, strips control and bidi-override characters from what is shown, names the server the client started the task with (and flags a request claiming another name), and validates answers (types, enums, lengths, ranges, required fields). |
| `TaskStore`, `FileTaskStore` | Atomic JSON writes with `completeFileProtectionUntilFirstUserAuthentication` on iOS, so a background wake can read the store while the device is locked. A corrupt file is moved aside, not overwritten. A file from a newer build (or one that cannot be read) is left untouched: after such a `restore()`, `storeStatus()` is `.unavailable`, the registry refuses to write and `start` throws until a later `restore()` succeeds. |
| `PushHint` | Parses a task-changed push. Takes only the task id: any status in the payload is ignored. |
| `ProtocolNegotiator` | Picks the newest common `YYYY-MM-DD` revision (malformed ones are ignored, not string-compared) and says whether durable tasks are on. A synchronous-only server, or by default one that only has 2025-11-25's experimental tasks, gets `.synchronousOnly`, so the feature knows it must not promise durability. |
| `ScriptedTaskServer` | An in-process scripted server with fault injection (unreachable, response lost after the request landed, server forgets the task). Not an MCP implementation. |

## Design decisions (and what was rejected)

**1. Write-ahead, then ask by key. Never blind-resubmit.** The record is saved before the submit leaves the device, and if that save fails nothing is sent. A task that was never acknowledged (including one restored after a crash) is looked up with `find(idempotencyKey:)`. *Rejected:* resubmitting on relaunch. It turns every crash in the ack window into a duplicate job, and for a migration or a payment that is the worst outcome available. *Trade-off:* the server must support lookup by key and deduplicate submits by key. That is a requirement on the server team, and the `TaskTransport` docs say so.

**2. "Outcome unknown" is a state, not an error.** After `outcomeUnknownAfterMs` (default 5 minutes, the threshold launch coverage reports for Claude Code's own client) without a successful exchange, the task becomes `.outcomeUnknown`. It is deliberately not terminal: the next successful poll replaces it with whatever the server says. *Rejected:* timing out to `failed`. The job may well have finished, and telling the user it failed invites them to run it again.

**3. Order by when the request was sent, not when the response arrived.** Every exchange takes a per-process issue number; a response is applied only if its request was sent after the request of the last response applied. Final phases are never left. `cancel` is sent immediately even while a poll is in flight, and this rule is what stops the slower poll from undoing it (`testALateResponseSentBeforeACancelDoesNotPutTheFormBack`). *Trade-off:* this relies on the server answering a later request with state at least as new as an earlier one (linearizable per task), which is stated on `TaskTransport`.

**4. An answer is a durable message, not a function call.** `answer(_:with:)` writes the answer to the record's outbox, marks the request as answered, and only then sends it; if the write fails, nothing is sent and the question stays on screen. If a poll for the task is already in flight, the answer goes out as soon as that exchange returns (one exchange per task at a time). Delivery is retried on every poll until the server acknowledges or rejects it; a rejected answer is forgotten, so the server's next response can ask again. A response that still shows an answered question (the server has not caught up) does not put the form back on screen. *Trade-off:* delivery is at-least-once, so the server must treat a repeated answer to the same request id as a no-op or reject it.

**5. Push is a hint.** APNs payloads are not authenticated end to end and can arrive late or out of order. `handleWake(_:)` makes the task due for a poll now and changes nothing else; the poll's answer is what changes state (`testAPushHintMakesTheTaskDueNowWithoutChangingItsState`). *Rejected:* trusting a "completed" in the payload. A replayed or forged push would close a job that is still running.

**6. The server decides what to ask; the app decides what it will show.** `ElicitationPolicy` fails closed. It removes invisible characters (control, format and other default-ignorable code points), folds full-width and mathematical letters to plain Latin (`ＰＩＮ` → `PIN`), then splits field names, titles and the message into words (`apiKey`, `API-Key`, `OTPCode` → `otp`, `code`, `cvv2` → `cvv`, `2`) and refuses a field when a word is on a list (`password`, `pwd`, `pass`, `passcode`, `pin`, `secret`, `token`, `otp`, `mfa`, `2fa`, `credential`, `cvv`, `cvc`, `ssn`, `seed`, `mnemonic`, `passkey`, …) or two or three adjacent words form a listed phrase (`apiKey`, `accessKey`, `privateKey`, `licenseKey`, `smsCode`, `securityCode`, `verificationCode`, `oneTimeCode`, `cardNumber`, `creditCard`, `socialSecurityNumber`, `recoveryPhrase`, …), plus any `format: "password"`. Run-together and plural spellings count too (`apikey`, `apiKeys`, "API keys", `backupCodes`, `PINs`): long, specific terms (`password`, `secret`, `token`, `credential`, every listed phrase) count anywhere inside a word or a run of two or three adjacent words (`newpassword`), and short words (`pin`, `pass`, `otp`) count on their own or with a plural `s`, so `spinner` and `passport` pass. Field names can be innocent while the message asks for the secret ("I need your production API key" over a field called `value`), so when the *message* reads like a credential request, every free-text field (strings without an `enum`, numbers, integers) is refused too; choices and toggles stay. The card names the server the *client* started the task with; the name inside the request is the server's own claim, so a mismatch is surfaced as a warning rather than shown as the asker. Invisible and bidi-override characters are stripped from the message, titles, refusal text and task summaries; a field name or `enum` value containing them is refused, because those strings go back to the server as typed and cannot be cleaned. Links must be plain `https`, must not embed a user name or password, are capped at 4,000 characters, and can be restricted to an allow-list; the host is shown as it goes on the wire: a non-ASCII host is either refused or shown in punycode (`xn--…`), never as Unicode that could pass for Latin, and a percent-encoded host is refused. Server-supplied text is capped before it is stored or shown (titles and choices at 200 characters, 100 choices, the message at 4,000 stored and 1,000 shown). A refused request can only be declined, and the registry enforces that, not just the UI. *Trade-off:* false positives. `tokenCount` and `tokenizer` are refused, and because the message is scanned too, a message that merely mentions "tokens" or a "secretary" refuses every free-text field in that form (tested, so it stays a deliberate choice). For a prompt an agent wrote, a false positive costs one decline; a false negative costs a credential.

**7. Driven, not self-driving.** The registry owns no timer. The app calls `pollDueTasks()` from what iOS actually lets it run (a foreground timer, a `BGAppRefreshTask`, a push handler, launch), and `nextPollDecision(backgroundRemainingMs:)` returns either the next delay or `.deferToPush` when the background budget would run out first. *Rejected:* an internal `Task` loop. It hides the scheduling decision from the code that knows the app's lifecycle, and iOS will suspend it at an arbitrary point anyway.

**8. A store it can't read is a store it doesn't write.** The first call that needs the store (`start`, `pollDueTasks`, `handleWake`) runs `restore()` if the app has not, so a forgotten `restore()` cannot replace records that were never loaded. A failed `restore()` (a newer build's file, an I/O error such as a background launch before the first unlock after a reboot, or a corrupt file that could not be moved aside) puts the registry into a no-write state reported by `storeStatus()`, because the next save would replace data this build cannot see. A corrupt file that *was* moved aside is different: writing a fresh store overwrites nothing, but the tasks in the corrupt file are not resumed, and their server jobs may still be running. `quarantinedStorePath()` says where the file went, so an app that cares can read it and reconcile each task by its key. *Trade-off:* in the no-write state new tasks are refused; on iOS, call `restore()` again on `UIApplication.protectedDataDidBecomeAvailableNotification`.

**9. A wall clock, guarded where it can be.** Tasks outlive the process and can outlive a reboot, and monotonic clocks restart at boot, so timestamps are wall-clock milliseconds. Every sum and difference saturates (no arithmetic reachable from the public API can trap) and elapsed time is never treated as negative. The TTL is measured from the first response that carried it, on the client's clock. *Trade-off:* a clock jump moves deadlines. A backward jump delays the unknown threshold and expiry; a forward jump (the user changing the date) can expire a live task early, and `.expired` is final.

## Using it

```swift
import DurableTasks

let registry = TaskRegistry(
    transport: MyMCPTaskTransport(session: mcpSession),   // your adapter for the TaskTransport port
    store: FileTaskStore(url: appSupport.appendingPathComponent("agent-tasks.json")))

// At launch, before anything else: resume everything that was in flight when the app last died.
await registry.restore()
if case .unavailable = await registry.storeStatus() {
    // e.g. a background launch before first unlock: retry on protectedDataDidBecomeAvailable.
}
if let quarantined = await registry.quarantinedStorePath() {
    // A corrupt store was moved aside. Its tasks are not resumed: read the file and reconcile
    // each one by its localId with your transport's find(idempotencyKey:).
}
await registry.pollDueTasks()

// Start a job, then ask again when to poll (every registry call can change the answer).
let task = try await registry.start(tool: "migrate-db", arguments: ["table": "orders"], serverName: "build-agent")
reschedule(await registry.nextPollDecision(backgroundRemainingMs: nil))

// From a timer, BGAppRefreshTask or push handler:
if let hint = PushHint.parse(notification.request.content.userInfo) { await registry.handleWake(hint) }
await registry.pollDueTasks()
reschedule(await registry.nextPollDecision(backgroundRemainingMs: remainingBackgroundMs))

func reschedule(_ decision: PollDecision?) {
    switch decision {
    case let .pollAfter(ms)?: schedulePoll(in: ms)
    case .deferToPush?, nil: break                   // a push or the next launch resumes it
    }
}

// When a task is waiting for the user:
if let prompt = await registry.prompt(for: task.localId) {
    // Show prompt.requestingServer (and warn if prompt.claimedServerName != nil) and prompt.message.
    if case let .form(spec) = prompt.verdict {
        let values = try spec.validate(textFieldValues).get()
        try await registry.answer(task.localId, with: .accept(values))
        reschedule(await registry.nextPollDecision(backgroundRemainingMs: nil))
    }
}
```

Add it with Swift Package Manager:

```swift
.package(url: "https://github.com/rajatslakhina/mcp-durable-task-kit.git", from: "2.1.4")
```

## Verification

What was actually run, and where:

- **Locally (macOS, Swift 6.4.2):** `swift build -Xswiftc -warnings-as-errors` from an empty `.build`, then `swift test`: **92 tests, 0 failures**.
- **[CI](https://github.com/rajatslakhina/mcp-durable-task-kit/actions/workflows/ci.yml) on `macos-15`**, on pushes to `main`, `v*` tags and pull requests, three jobs:
  - *Build + test*: the same build and test commands, warnings as errors.
  - *iOS Simulator build*: `xcodebuild build -scheme DurableTasks -destination 'generic/platform=iOS Simulator'`, warnings as errors.
  - *Mutation check*: `python3 Scripts/mutation_check.py` applies **72 mutants**, each breaking one guarantee in one place: write-ahead and its ordering, restore-before-first-write, lost-submit logging, reporting the quarantined store, dismissals and prunes undone when unsaved (and an unsaved prune reported as a store failure), an answer queued during an in-flight poll sent right after it, questions answerable while the outcome is unknown, oversized request ids and unusable task ids not stored, restore's caps on edited files, stored links keeping the configured limit, lookup by key instead of resubmitting, the resubmit flag, budget, fresh TTL and undo-on-failed-save, the answer outbox and its save-before-send, response ordering, final phases, the answered-question guard, the unknown threshold, TTL expiry, push as a hint, in-flight tasks not reported as due, overlapping poll calls re-checking what is due, capacity, the event-log cap, the no-write state after an unreadable store (and after a corrupt one that could not be moved aside), restore's clamping and pruning, contact-only write throttling, backoff, interval clamping, each elicitation rule (credential words, phrases, word splitting, password format, the credential-message rule, phrases and long terms inside a word or across adjacent words, plurals (including an acronym's plural `s`), 2FA in capitals, invisible-character removal (format and default-ignorable), compatibility folding, summary cleaning, untrackable task ids marked lost, schema re-checks including control characters in names and caps on titles and choices, bounded storage, plain-ASCII link hosts, character stripping, the server name shown, https, embedded credentials, link length, enums), store downgrade safety and protocol negotiation. Each mutant must still compile and must make its test class fail. All 72 are killed. A mutant per guarantee is a sample of ways to break it, not a proof that no other break exists.
- **On a Simulator:** the [demo app](https://github.com/rajatslakhina/mcp-durable-task-demo-app) resolved this package from GitHub at 2.1.4 and ran on an iOS 27.2 Simulator (iPhone 17 Pro) through seven launches (six scenarios and the empty default state), staying alive after each; its README has the screenshots.
- **Not run:** anything on a physical device, a real MCP server, real APNs delivery, or background execution limits.

## Honest limits

- **Not an MCP implementation.** The package defines the client-side state machine and a `TaskTransport` port. Mapping that port onto a real MCP session (JSON-RPC framing, streamable HTTP, auth) is your adapter's job, and no adapter ships here. `ScriptedTaskServer` is a test double.
- **It relies on three server properties it cannot enforce:** idempotent submits with lookup by key, per-task linearizable responses, and idempotent answers by request id (answer delivery is at-least-once). Against a server without them, "no duplicate jobs", "late responses are dropped" and "each answer counts once" do not hold.
- **Your adapter must time out every call.** The registry sets no deadline, and polls within one `pollDueTasks()` call run one after another, so one hung call holds up every task behind it.
- **The 2026-07-28 revision and the 5-minute threshold come from Anthropic's 24 Nov announcement and launch coverage**, not from a spec this package was tested against. Both are parameters (`negotiate(..., tasksMinimumVersion:)` and `PollPolicy.outcomeUnknownAfterMs`).
- **The credential filter is a word list over four inputs:** field names, field titles, `format`, and the message. It catches the spellings listed above and is tested against them; it will not catch `q7` titled in another language, or a credential word it has never seen. Treat it as a floor, with a server allow-list on top. The server name the user sees is only as trustworthy as the name your app gave `start(...)`.
- **A wall-clock jump moves deadlines.** A forward jump can expire a live task early; `.expired` is final, so such a task is not polled again even if its server job is still running.
- **Tasks in a corrupt store are not resumed.** The file is moved aside (`quarantinedStorePath()`), not deleted; reconciling its tasks by key is left to the app.
- **Lookalike hosts are exposed, not blocked.** A non-ASCII host is refused or displayed in punycode (which one depends on Foundation's URL parsing); punycode exposes a lookalike but is not a refusal, so use `allowedURLHosts` for anything sensitive.
- **Letters split by spaces or punctuation are not caught** ("P I N", "p-a-s-s-w-o-r-d" become separate one-letter words).
- **Lookalike letters defeat the word list.** Full-width and mathematical letters are folded to Latin, but letters from another script that look Latin (Cyrillic `а` in "Раssword") are not, so such a title reads as a credential word without matching. The filter is not a Unicode confusables check.
- **Task ids are limited to 128 characters** (the push-hint limit). A server that returns a longer id gets its task marked `.lost` on the client, with a note that the job may still be running.
- **Arguments are persisted in the clear** (under file protection) so a forgotten task can be resubmitted. Do not pass secrets as tool arguments.
- **No real device runs.** Background execution, APNs delivery and file protection while locked were not exercised on hardware. The demo app ran on an iOS Simulator (see Verification), and everything in the test suite runs on macOS.
- **Polls within one `pollDueTasks()` call are sequential.** Overlapping calls (a timer and a push handler) can poll different tasks at once, but one call never runs exchanges in parallel; a client with hundreds of concurrent tasks would want bounded parallelism.
- **Store writes are synchronous on the registry's actor** and rewrite the whole set (at most `maxRecords` records) when a record changes; a response that changes only the last-contact time is written at most once a minute per task.
- **Restoring after `maxRecords` was lowered** keeps unfinished tasks above the new cap rather than drop live work; `start` refuses new tasks until they finish.

## License

MIT
