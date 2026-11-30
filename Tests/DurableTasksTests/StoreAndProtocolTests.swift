import Foundation
import XCTest
@testable import DurableTasks

final class FileTaskStoreTests: XCTestCase {
    private var directory = FileManager.default.temporaryDirectory
    private var url: URL { directory.appendingPathComponent("tasks.json") }

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func sampleRecord() -> TaskRecord {
        var record = TaskRecord(localId: "L1", serverName: "s", toolName: "t", arguments: ["k": "v"], nowMs: 42)
        record.taskId = "T1"
        record.phase = .remote(.inputRequired)
        record.pendingInput = approvalRequest()
        record.pendingAnswer = PendingAnswer(requestId: "req-0", answer: .accept(["n": .integer(3)]))
        record.rememberAnswered("req-0")
        return record
    }

    func testRecordsRoundTripIncludingQuestionsAndQueuedAnswers() throws {
        let store = FileTaskStore(url: url)
        XCTAssertEqual(try store.load(), [], "a missing file is an empty store")
        try store.save([sampleRecord()])
        XCTAssertEqual(try store.load(), [sampleRecord()])
    }

    func testACorruptFileIsMovedAsideNotOverwritten() throws {
        try Data("garbage".utf8).write(to: url)
        let store = FileTaskStore(url: url)
        XCTAssertThrowsError(try store.load()) { error in
            guard case let .corrupt(quarantinedTo)? = error as? StoreError, let path = quarantinedTo else {
                return XCTFail("expected a quarantined corrupt file, got \(error)")
            }
            XCTAssertEqual(try? String(contentsOfFile: path, encoding: .utf8), "garbage")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testAFileFromANewerBuildIsLeftUntouched() throws {
        let newer = Data(#"{"schemaVersion":99,"records":[{"shape":"unknown"}]}"#.utf8)
        try newer.write(to: url)
        let store = FileTaskStore(url: url)
        XCTAssertThrowsError(try store.load()) {
            XCTAssertEqual($0 as? StoreError, .unsupportedSchema(99))
        }
        XCTAssertEqual(try Data(contentsOf: url), newer, "a downgrade must not destroy a newer build's data")
    }

    func testTheInMemoryStoreCanBeMadeToFail() throws {
        let store = InMemoryTaskStore()
        store.failNextSaves(1)
        XCTAssertThrowsError(try store.save([sampleRecord()]))
        try store.save([sampleRecord()])
        XCTAssertEqual(store.records.count, 1)
        XCTAssertEqual(store.saveCount, 1)
    }

    func testTheAnsweredHistoryIsBounded() {
        var record = sampleRecord()
        for index in 0..<40 { record.rememberAnswered("r\(index)") }
        XCTAssertEqual(record.answeredRequestIds.count, TaskRecord.answeredHistoryLimit)
        XCTAssertEqual(record.answeredRequestIds.last, "r39")
    }

    func testExpiryNeverOverflows() {
        var record = sampleRecord()
        record.ttlAnchorMs = .max - 1
        record.ttlMs = .max
        XCTAssertEqual(record.expiresAtMs, .max)
    }
}

final class ProtocolNegotiationTests: XCTestCase {
    func testTheNewestCommonRevisionWinsAndEnablesTasksWhenAdvertised() {
        XCTAssertEqual(
            ProtocolNegotiator.negotiate(
                clientVersions: ["2025-06-18", "2026-07-28"], serverVersions: ["2026-07-28", "2025-06-18"],
                serverAdvertisesTasks: true),
            .durableTasks(protocolVersion: "2026-07-28"))
    }

    func testAnOlderCommonRevisionOrNoAdvertisementMeansSynchronousOnly() {
        XCTAssertEqual(
            ProtocolNegotiator.negotiate(
                clientVersions: ["2025-06-18", "2026-07-28"], serverVersions: ["2025-06-18"],
                serverAdvertisesTasks: true),
            .synchronousOnly(protocolVersion: "2025-06-18"))
        XCTAssertEqual(
            ProtocolNegotiator.negotiate(
                clientVersions: ["2026-07-28"], serverVersions: ["2026-07-28"], serverAdvertisesTasks: false),
            .synchronousOnly(protocolVersion: "2026-07-28"))
    }

    func testMalformedRevisionsAreIgnoredRatherThanCompared() {
        // "9999" would sort after every real date if it were compared as a string.
        XCTAssertEqual(
            ProtocolNegotiator.negotiate(
                clientVersions: ["9999", "2026-07-28", "2026-7-28x"], serverVersions: ["9999", "2026-07-28"],
                serverAdvertisesTasks: true),
            .durableTasks(protocolVersion: "2026-07-28"))
        XCTAssertEqual(
            ProtocolNegotiator.negotiate(clientVersions: ["9999"], serverVersions: ["9999"], serverAdvertisesTasks: true),
            .incompatible)
        XCTAssertFalse(ProtocolNegotiator.isRevision("2026/07/28"))
        XCTAssertFalse(ProtocolNegotiator.isRevision("２０２６-07-28"))
    }
}

final class PushHintTests: XCTestCase {
    func testTheHintCarriesOnlyTheTaskId() {
        XCTAssertEqual(
            PushHint.parse(["mcpTask": ["taskId": "task-0001", "status": "completed"]]),
            PushHint(taskId: "task-0001"))
    }

    func testMalformedOrOversizedPayloadsAreIgnored() {
        XCTAssertNil(PushHint.parse([:]))
        XCTAssertNil(PushHint.parse(["mcpTask": "task-0001"]))
        XCTAssertNil(PushHint.parse(["mcpTask": ["taskId": ""]]))
        XCTAssertNil(PushHint.parse(["mcpTask": ["taskId": 7]]))
        XCTAssertNil(PushHint.parse(["mcpTask": ["taskId": String(repeating: "x", count: 129)]]))
        XCTAssertNotNil(PushHint.parse(["mcpTask": ["taskId": String(repeating: "x", count: 128)]]))
    }
}

final class SaturatingTests: XCTestCase {
    func testArithmeticSaturatesInsteadOfTrapping() {
        XCTAssertEqual(Saturating.add(.max, 1), .max)
        XCTAssertEqual(Saturating.add(.min, -1), .min)
        XCTAssertEqual(Saturating.subtract(.min, 1), .min)
        XCTAssertEqual(Saturating.subtract(.max, -1), .max)
        XCTAssertEqual(Saturating.multiply(.max, 2), .max)
        XCTAssertEqual(Saturating.multiply(.max, -2), .min)
        XCTAssertEqual(Saturating.multiply(.min, -1), .max)
        XCTAssertEqual(Saturating.increment(.max), .max)
        XCTAssertEqual(Saturating.add(2, 3), 5)
    }
}
