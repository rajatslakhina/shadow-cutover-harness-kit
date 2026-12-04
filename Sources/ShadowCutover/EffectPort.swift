import Foundation

/// The only way either implementation may touch the outside world.
///
/// This is the design constraint the whole harness rests on: if the candidate can
/// reach the database, the network or the clock directly, shadowing it is not safe.
/// Both implementations take an `EffectPort`, and the harness decides what is behind
/// it on each run:
///
/// | Role                          | Port            | Reads             | Writes                         |
/// |-------------------------------|-----------------|-------------------|--------------------------------|
/// | legacy, serving               | `RecordingPort` | live, recorded    | live, recorded                 |
/// | candidate, serving (canary,   | `StagingPort`   | live, recorded    | buffered, committed on success |
/// |   primary)                    |                 |                   |                                |
/// | candidate, `candidateOnly`    | the live port   | live              | live (no fallback to protect)  |
/// | either side, shadow           | `ReplayPort`    | replayed record   | captured, never reach live     |
public protocol EffectPort: Sendable {
    /// Reads a value (a row, a cached response, a remote-config entry, the time).
    func read(_ key: String) async throws -> Data?
    /// Writes a value.
    func write(_ key: String, _ value: Data) async throws
}

/// A read observed on the serving side, replayed into the shadow side. A read that
/// threw is recorded too (`threw == true`), and replays as a thrown
/// `ShadowError.replayedReadFailure`, so a shadow that handles the error the way the
/// serving side did is not mistaken for one that read an unrecorded key.
public struct RecordedRead: Sendable, Hashable, Codable {
    public let key: String
    public let value: Data?
    public let threw: Bool

    public init(key: String, value: Data?, threw: Bool = false) {
        self.key = key
        self.value = value
        self.threw = threw
    }

    private enum CodingKeys: String, CodingKey { case key, value, threw }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        key = try container.decode(String.self, forKey: .key)
        value = try container.decodeIfPresent(Data.self, forKey: .value)
        threw = try container.decodeIfPresent(Bool.self, forKey: .threw) ?? false
    }
}

/// A write, as observed (serving side) or captured (shadow side).
public struct EffectWrite: Sendable, Hashable, Codable {
    public let key: String
    public let value: Data

    public init(key: String, value: Data) {
        self.key = key
        self.value = value
    }
}

/// What a port saw during one run.
public struct EffectLog: Sendable, Hashable {
    public let reads: [RecordedRead]
    public let writes: [EffectWrite]
    /// True when the run produced more events than the recording budget; the run is
    /// still served normally, but it is not compared.
    public let overflowed: Bool
}

/// Errors the harness raises inside a shadow run.
public enum ShadowError: Error, Sendable, Equatable {
    /// The shadow side read a key the serving side never read, so there is no recorded
    /// value to replay. Reading live instead would break isolation, so the run fails.
    case unrecordedRead
    /// The shadow side wrote more than `ShadowBudget.maxShadowWrites` times.
    case writeBudgetExceeded
    /// Replay of a read that threw on the serving side. An implementation may catch it,
    /// as the serving side may have; if it escapes, the run counts as a plain failure
    /// (compared like any thrown error), not as a harness failure.
    case replayedReadFailure
}

/// Serving-side port for the legacy path: forwards to the live port, records what
/// it saw. Recording stops (and `overflowed` is set) past `maxEvents`; forwarding
/// never stops, because the user's request must not depend on the harness's budget.
public actor RecordingPort: EffectPort {
    private let base: any EffectPort
    private let maxEvents: Int
    private var reads: [RecordedRead] = []
    private var writes: [EffectWrite] = []
    private var overflowed = false

    public init(base: any EffectPort, maxEvents: Int) {
        self.base = base
        self.maxEvents = max(0, maxEvents)
    }

    public func read(_ key: String) async throws -> Data? {
        let value: Data?
        do {
            value = try await base.read(key)
        } catch {
            record { reads.append(RecordedRead(key: key, value: nil, threw: true)) }
            throw error
        }
        // Recorded after the await: actor re-entrancy may interleave two reads from a
        // candidate that reads concurrently, so the log is in completion order. Replay is
        // keyed per key, so cross-key order does not matter.
        record { reads.append(RecordedRead(key: key, value: value)) }
        return value
    }

    public func write(_ key: String, _ value: Data) async throws {
        try await base.write(key, value)
        record { writes.append(EffectWrite(key: key, value: value)) }
    }

    public func log() -> EffectLog {
        EffectLog(reads: reads, writes: writes, overflowed: overflowed)
    }

    private func record(_ append: () -> Void) {
        if reads.count + writes.count < maxEvents {
            append()
        } else {
            overflowed = true
        }
    }
}

/// Serving-side port for the candidate path: reads are live (and see the run's own
/// buffered writes), writes are buffered and only reach the live port on `commit()`.
/// If the candidate throws, nothing it wrote has happened, so falling back to legacy
/// does not double-apply side effects.
///
/// `commit()` is ordered, not atomic: if the live port fails on the third of five
/// writes, the first two have happened. That is the same guarantee the legacy path,
/// which writes directly, already gave.
public actor StagingPort: EffectPort {
    private let base: any EffectPort
    private let maxEvents: Int
    private var reads: [RecordedRead] = []
    private var buffered: [EffectWrite] = []
    private var overflowed = false
    private var committed = false

    public init(base: any EffectPort, maxEvents: Int) {
        self.base = base
        self.maxEvents = max(0, maxEvents)
    }

    public func read(_ key: String) async throws -> Data? {
        if let own = buffered.last(where: { $0.key == key }) {
            return own.value
        }
        let value: Data?
        do {
            value = try await base.read(key)
        } catch {
            append(RecordedRead(key: key, value: nil, threw: true))
            throw error
        }
        append(RecordedRead(key: key, value: value))
        return value
    }

    private func append(_ read: RecordedRead) {
        if reads.count + buffered.count < maxEvents {
            reads.append(read)
        } else {
            overflowed = true
        }
    }

    public func write(_ key: String, _ value: Data) async throws {
        // Every write is buffered regardless of the recording budget: dropping one would
        // lose a side effect the user asked for. Only the comparison is skipped.
        buffered.append(EffectWrite(key: key, value: value))
        if reads.count + buffered.count > maxEvents { overflowed = true }
    }

    /// Applies buffered writes to the live port, in order, once.
    public func commit() async throws {
        guard !committed else { return }
        committed = true
        for write in buffered {
            try await base.write(write.key, write.value)
        }
    }

    public func log() -> EffectLog {
        EffectLog(reads: reads, writes: buffered, overflowed: overflowed)
    }
}

/// Shadow-side port: serves the serving side's recorded reads, captures writes, and
/// never touches anything live.
///
/// A key the run has written is read back from its own captured writes. Otherwise,
/// reads of one key are served in the order they were recorded; extra reads of the
/// same key get the last recorded value (a candidate that reads a key twice where legacy
/// read it once is a caching difference, not a behaviour difference).
public actor ReplayPort: EffectPort {
    private var queues: [String: [RecordedRead]]
    private var cursors: [String: Int] = [:]
    private let maxWrites: Int
    private var writes: [EffectWrite] = []

    public init(reads: [RecordedRead], maxWrites: Int) {
        var queues: [String: [RecordedRead]] = [:]
        for read in reads {
            queues[read.key, default: []].append(read)
        }
        self.queues = queues
        self.maxWrites = max(0, maxWrites)
    }

    public func read(_ key: String) async throws -> Data? {
        // Read-your-writes, like the serving ports: a run that writes a key and reads it
        // back sees its own captured value.
        if let own = writes.last(where: { $0.key == key }) {
            return own.value
        }
        guard let queue = queues[key], let last = queue.last else {
            throw ShadowError.unrecordedRead
        }
        let cursor = cursors[key, default: 0]
        let read: RecordedRead
        if cursor < queue.count {
            cursors[key] = cursor + 1
            read = queue[cursor]
        } else {
            read = last
        }
        if read.threw { throw ShadowError.replayedReadFailure }
        return read.value
    }

    public func write(_ key: String, _ value: Data) async throws {
        guard writes.count < maxWrites else { throw ShadowError.writeBudgetExceeded }
        writes.append(EffectWrite(key: key, value: value))
    }

    public func capturedWrites() -> [EffectWrite] { writes }
}
