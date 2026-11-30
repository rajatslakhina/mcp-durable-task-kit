import XCTest
@testable import DurableTasks

/// What the registry lets the user send back.
final class AnswerTests: XCTestCase {
    private func credentialRequest() -> ElicitationRequest {
        ElicitationRequest(
            requestId: "req-key", serverName: "deploy-agent", message: "Paste your API key to continue",
            mode: .form(FormSchema(fields: [FieldSchema(name: "apiKey", type: .string)], required: ["apiKey"])))
    }

    private func harnessAsking(_ request: ElicitationRequest, responds: [Result<ServerTaskSnapshot, TransportError>] = [])
        async throws -> (Harness, String)
    {
        let transport = QueueTransport()
        await transport.queue(
            submits: [.success(ServerTaskSnapshot(taskId: "T1", status: .working))],
            statuses: [
                .success(ServerTaskSnapshot(taskId: "T1", status: .inputRequired, inputRequest: request)),
                .success(ServerTaskSnapshot(taskId: "T1", status: .inputRequired, inputRequest: request)),
            ],
            responds: responds)
        let harness = Harness(transport: transport)
        let started = try await harness.registry.start(tool: "deploy", serverName: "deploy-agent")
        await harness.tick()
        return (harness, started.localId)
    }

    func testARefusedCredentialPromptCanOnlyBeDeclined() async throws {
        let (harness, localId) = try await harnessAsking(
            credentialRequest(),
            responds: [.success(ServerTaskSnapshot(taskId: "T1", status: .cancelled, summary: "the user declined"))])
        let verdict = await harness.registry.verdict(for: localId)
        XCTAssertEqual(verdict, .refused([.credentialField("apiKey")]))

        do {
            try await harness.registry.answer(localId, with: .accept(["apiKey": .string("sk-live-123")]))
            XCTFail("a refused prompt must not accept values")
        } catch {
            XCTAssertEqual(error as? RegistryError, .answerNotAllowed)
        }
        let stillAsking = await harness.registry.record(localId)
        XCTAssertNil(stillAsking?.pendingAnswer, "nothing may be queued for a refused prompt")

        try await harness.registry.answer(localId, with: .decline)
        let record = await harness.registry.record(localId)
        XCTAssertEqual(record?.phase, .remote(.cancelled))
    }

    func testAcceptedValuesMustSatisfyTheForm() async throws {
        let (harness, localId) = try await harnessAsking(
            approvalRequest(),
            responds: [.success(ServerTaskSnapshot(taskId: "T1", status: .working, summary: "answer received"))])
        do {
            try await harness.registry.answer(localId, with: .accept(["environment": .string("qa")]))
            XCTFail("qa is not one of the allowed values")
        } catch {
            XCTAssertEqual(error as? RegistryError, .answerNotAllowed)
        }
        try await harness.registry.answer(localId, with: .accept(["environment": .string("staging")]))
        let record = await harness.registry.record(localId)
        XCTAssertEqual(record?.summary, "answer received")
    }

    func testARejectedAnswerPutsTheQuestionBackOnScreen() async throws {
        let (harness, localId) = try await harnessAsking(approvalRequest(), responds: [.failure(.rejected("stale request"))])
        try await harness.registry.answer(localId, with: .accept(["environment": .string("staging")]))
        let afterReject = await harness.registry.record(localId)
        XCTAssertNil(afterReject?.pendingAnswer)
        XCTAssertFalse(afterReject?.answeredRequestIds.contains("req-1") ?? true)

        await harness.registry.pollDueTasks()
        let asked = await harness.registry.record(localId)
        XCTAssertEqual(asked?.pendingInput?.requestId, "req-1")
        XCTAssertEqual(asked?.phase, .remote(.inputRequired))
    }

    func testAnsweringATaskThatIsNotAskingIsRefused() async throws {
        let transport = QueueTransport()
        await transport.queue(submits: [.success(ServerTaskSnapshot(taskId: "T1", status: .working))])
        let harness = Harness(transport: transport)
        let started = try await harness.registry.start(tool: "deploy", serverName: "deploy-agent")
        do {
            try await harness.registry.answer(started.localId, with: .decline)
            XCTFail("nothing is being asked")
        } catch {
            XCTAssertEqual(error as? RegistryError, .notAwaitingInput)
        }
        do {
            try await harness.registry.answer("nope", with: .decline)
            XCTFail("unknown task")
        } catch {
            XCTAssertEqual(error as? RegistryError, .unknownTask)
        }
    }

    func testALinkRequestIsAcceptedOnlyWithoutValues() {
        let link = ElicitationVerdict.link(URL(fileURLWithPath: "/"), host: "auth.example.com")
        XCTAssertTrue(TaskRegistry.permits(.accept([:]), under: link))
        XCTAssertFalse(TaskRegistry.permits(.accept(["code": .string("123")]), under: link))
        XCTAssertTrue(TaskRegistry.permits(.cancel, under: .refused([.emptyForm])))
    }
}
