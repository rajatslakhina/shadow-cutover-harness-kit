/// De-duplicates fingerprints and queues each new one once for upload.
///
/// The reporter never awaits anything: the app drains `drainPending()` on its own
/// schedule and uploads the batch, so there is no re-entrancy window between "seen"
/// and "queued". Memory is fixed: at most `capacity` distinct fingerprints are
/// tracked (least recently seen is evicted) and at most `maxPending` wait for upload
/// (further new ones are counted in `droppedPending`, not queued).
public actor FingerprintReporter {
    public struct Entry: Sendable, Hashable {
        public let fingerprint: DivergenceFingerprint
        public let count: Int
    }

    public nonisolated let capacity: Int
    public nonisolated let maxPending: Int
    private var entries: [UInt64: (fingerprint: DivergenceFingerprint, count: Int, lastSeen: UInt64)] = [:]
    private var pending: [DivergenceFingerprint] = []
    private var tick: UInt64 = 0
    public private(set) var droppedPending = 0

    public init(capacity: Int = 256, maxPending: Int = 64) {
        self.capacity = max(1, capacity)
        self.maxPending = max(1, maxPending)
    }

    /// Returns true when the fingerprint was not being tracked and was queued.
    @discardableResult
    public func ingest(_ fingerprint: DivergenceFingerprint) -> Bool {
        tick &+= 1
        if let existing = entries[fingerprint.id] {
            let count = existing.count < Int.max ? existing.count + 1 : Int.max
            entries[fingerprint.id] = (existing.fingerprint, count, tick)
            return false
        }
        entries[fingerprint.id] = (fingerprint, 1, tick)
        if entries.count > capacity, let oldest = entries.min(by: { $0.value.lastSeen < $1.value.lastSeen })?.key {
            entries[oldest] = nil
        }
        if pending.count < maxPending {
            pending.append(fingerprint)
            return true
        }
        droppedPending.saturatingIncrement()
        return false
    }

    /// Hands over every queued fingerprint and empties the queue.
    public func drainPending() -> [DivergenceFingerprint] {
        defer { pending.removeAll() }
        return pending
    }

    /// The `limit` most frequent fingerprints, most frequent first (ties by id).
    public func top(_ limit: Int) -> [Entry] {
        guard limit > 0 else { return [] }
        return entries.values
            .sorted { $0.count != $1.count ? $0.count > $1.count : $0.fingerprint.id < $1.fingerprint.id }
            .prefix(limit)
            .map { Entry(fingerprint: $0.fingerprint, count: $0.count) }
    }
}
