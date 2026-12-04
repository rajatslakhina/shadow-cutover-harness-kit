/// De-duplicates fingerprints and queues each for upload at most once while it is
/// tracked.
///
/// The reporter never awaits anything: the app drains `drainPending()` on its own
/// schedule and uploads the batch, so there is no re-entrancy window between "seen"
/// and "queued". Memory is fixed: at most `capacity` distinct fingerprints are
/// tracked (least recently seen is evicted, and queued again if it comes back) and at
/// most `maxPending` wait for upload. A fingerprint seen while the queue is full is
/// counted in `droppedPending` and stays tracked as not yet queued; `drainPending()`
/// refills the queue from those (most recently seen first), so it is still uploaded
/// unless it is evicted from tracking first.
public actor FingerprintReporter {
    public struct Entry: Sendable, Hashable {
        public let fingerprint: DivergenceFingerprint
        public let count: Int
    }

    public nonisolated let capacity: Int
    public nonisolated let maxPending: Int
    private var entries: [UInt64: (fingerprint: DivergenceFingerprint, count: Int, lastSeen: UInt64, queued: Bool)] = [:]
    private var pending: [DivergenceFingerprint] = []
    private var pendingIDs: Set<UInt64> = []
    private var tick: UInt64 = 0
    public private(set) var droppedPending = 0

    public init(capacity: Int = 256, maxPending: Int = 64) {
        self.capacity = max(1, capacity)
        self.maxPending = max(1, maxPending)
    }

    /// Returns true when this call queued the fingerprint for upload.
    @discardableResult
    public func ingest(_ fingerprint: DivergenceFingerprint) -> Bool {
        tick &+= 1
        let existing = entries[fingerprint.id]
        let count = existing.map { $0.count < Int.max ? $0.count + 1 : Int.max } ?? 1
        var queued = existing?.queued ?? false
        var queuedNow = false
        if pendingIDs.contains(fingerprint.id) {
            // Evicted from tracking and back before a drain: already queued.
            queued = true
        } else if !queued {
            if pending.count < maxPending {
                pending.append(fingerprint)
                pendingIDs.insert(fingerprint.id)
                queued = true
                queuedNow = true
            } else {
                droppedPending.saturatingIncrement()
            }
        }
        entries[fingerprint.id] = (existing?.fingerprint ?? fingerprint, count, tick, queued)
        if entries.count > capacity, let oldest = entries.min(by: { $0.value.lastSeen < $1.value.lastSeen })?.key {
            entries[oldest] = nil
        }
        return queuedNow
    }

    /// Hands over every queued fingerprint, then refills the queue with tracked
    /// fingerprints that were seen while it was full (for the next drain).
    public func drainPending() -> [DivergenceFingerprint] {
        let batch = pending
        pending.removeAll()
        pendingIDs.removeAll()
        let waiting = entries
            .filter { !$0.value.queued }
            .sorted { $0.value.lastSeen > $1.value.lastSeen }
            .prefix(maxPending)
        for (id, entry) in waiting {
            entries[id] = (entry.fingerprint, entry.count, entry.lastSeen, true)
            pending.append(entry.fingerprint)
            pendingIDs.insert(id)
        }
        return batch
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
