import Foundation

/// Where task records live between launches. The registry writes the whole set when a record
/// changes. The set is capped by `PollPolicy.maxRecords`, and the server-supplied text inside
/// each record (summary, question, choices) is capped too, so a write stays bounded.
public protocol TaskStore: Sendable {
    func load() throws -> [TaskRecord]
    func save(_ records: [TaskRecord]) throws
}

public enum StoreError: Error, Equatable, Sendable {
    /// The file could not be decoded. It was moved aside (to the path given, when the move
    /// worked) so the next save does not overwrite the evidence.
    case corrupt(quarantinedTo: String?)
    /// The file was written by a newer build with a schema this build does not know. It is
    /// left untouched, so downgrading and upgrading again loses nothing.
    case unsupportedSchema(Int)
    /// Injected by `InMemoryTaskStore.failNextSaves`.
    case injectedFailure
}

/// A JSON file written atomically. On iOS it uses
/// `completeFileProtectionUntilFirstUserAuthentication`, so a push or background refresh
/// can read it while the device is locked, but not before the first unlock after a boot.
public struct FileTaskStore: TaskStore {
    public static let schemaVersion = 1

    public let url: URL

    public init(url: URL) {
        self.url = url
    }

    struct Envelope: Codable {
        var schemaVersion: Int
        var records: [TaskRecord]
    }

    struct VersionProbe: Decodable {
        var schemaVersion: Int
    }

    public func load() throws -> [TaskRecord] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        let data = try Data(contentsOf: url)
        if let probe = try? JSONDecoder().decode(VersionProbe.self, from: data),
           probe.schemaVersion > Self.schemaVersion {
            throw StoreError.unsupportedSchema(probe.schemaVersion)
        }
        do {
            return try JSONDecoder().decode(Envelope.self, from: data).records
        } catch {
            throw StoreError.corrupt(quarantinedTo: quarantine())
        }
    }

    public func save(_ records: [TaskRecord]) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(Envelope(schemaVersion: Self.schemaVersion, records: records))
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        #if os(iOS)
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try data.write(to: url, options: [.atomic])
        #endif
    }

    private func quarantine() -> String? {
        let destination = url.appendingPathExtension("corrupt-\(UUID().uuidString)")
        do {
            try FileManager.default.moveItem(at: url, to: destination)
            return destination.path
        } catch {
            return nil
        }
    }
}

/// An in-memory store for tests and previews. "Killing the app" is creating a new
/// `TaskRegistry` over the same instance.
public final class InMemoryTaskStore: TaskStore, @unchecked Sendable {
    // @unchecked Sendable: every stored property is read and written only while `lock` is held.
    private let lock = NSLock()
    private var stored: [TaskRecord]
    private var failuresToInject = 0
    private var saves = 0

    public init(records: [TaskRecord] = []) {
        self.stored = records
    }

    public func load() throws -> [TaskRecord] {
        lock.withLock { stored }
    }

    public func save(_ records: [TaskRecord]) throws {
        try lock.withLock {
            if failuresToInject > 0 {
                failuresToInject -= 1
                throw StoreError.injectedFailure
            }
            saves = Saturating.increment(saves)
            stored = records
        }
    }

    /// Makes the next `count` saves throw.
    public func failNextSaves(_ count: Int) {
        lock.withLock { failuresToInject = max(0, count) }
    }

    public var saveCount: Int {
        lock.withLock { saves }
    }

    public var records: [TaskRecord] {
        lock.withLock { stored }
    }
}
