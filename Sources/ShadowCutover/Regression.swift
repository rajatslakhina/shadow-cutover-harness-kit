import Foundation

/// A recorded divergence that can be replayed, offline, against a candidate.
///
/// It holds the encoded input, the reads the serving side saw, and legacy's
/// observation document (un-normalised, so a later change to the normalisation rules
/// applies at replay time). **It contains user data**: capture it only in internal
/// builds, and treat an exported corpus like a production database dump.
public struct RegressionCase: Sendable, Hashable, Codable {
    public let feature: String
    public let candidateRevision: String
    public let fingerprintID: UInt64
    public let signature: [String]
    public let input: Data
    public let reads: [RecordedRead]
    public let expected: CanonicalValue

    public init(
        feature: String,
        candidateRevision: String,
        fingerprintID: UInt64,
        signature: [String],
        input: Data,
        reads: [RecordedRead],
        expected: CanonicalValue
    ) {
        self.feature = feature
        self.candidateRevision = candidateRevision
        self.fingerprintID = fingerprintID
        self.signature = signature
        self.input = input
        self.reads = reads
        self.expected = expected
    }
}

/// Keeps one regression case per fingerprint, at most `capacity` in total. When full,
/// new fingerprints are not captured (the first examples of each bug are kept rather
/// than churned).
public actor RegressionCorpus {
    public nonisolated let capacity: Int
    private var cases: [RegressionCase] = []
    private var seen: Set<UInt64> = []

    public init(capacity: Int = 50) {
        self.capacity = max(1, capacity)
    }

    @discardableResult
    public func capture(_ regression: RegressionCase) -> Bool {
        guard !seen.contains(regression.fingerprintID), cases.count < capacity else { return false }
        seen.insert(regression.fingerprintID)
        cases.append(regression)
        return true
    }

    public func all() -> [RegressionCase] { cases }

    /// JSON for a test fixture file, sorted keys so diffs of the fixture are stable.
    public func exportJSON() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        return try encoder.encode(cases)
    }
}

/// Replays recorded divergences against a candidate. This is the loop a coding agent
/// is given: "make every case in this corpus pass without editing the expected
/// observations".
public enum RegressionReplayer {
    public enum Verdict: Sendable, Equatable {
        case passes
        /// Divergences with full concrete paths (local use only, never uploaded).
        case stillDiverges([String])
        case shadowFailed(ShadowFailure)
        case inputUndecodable
    }

    public static func replay<Input: Sendable, Output: Encodable & Sendable>(
        _ regression: RegressionCase,
        decode: @Sendable (Data) throws -> Input,
        candidate: @escaping @Sendable (Input, any EffectPort) async throws -> Output,
        normalizer: Normalizer,
        budget: ShadowBudget = ShadowBudget(timeout: .seconds(5))
    ) async -> Verdict {
        guard let input = try? decode(regression.input) else { return .inputUndecodable }
        let replay = ReplayPort(reads: regression.reads, maxWrites: budget.maxShadowWrites)
        let race = await Deadline.race(timeout: budget.timeout) {
            try await candidate(input, replay)
        }
        let observed: Observed<Output>
        switch race {
        case .value(let value):
            observed = .value(value)
        case .timedOut:
            return .shadowFailed(.timedOut)
        case .threw(let error):
            switch error as? ShadowError {
            case .unrecordedRead?: return .shadowFailed(.unrecordedRead)
            case .writeBudgetExceeded?: return .shadowFailed(.writeBudgetExceeded)
            case .replayedReadFailure?, nil: observed = .failed
            }
        }
        guard let actual = ObservationDocument.make(observed, writes: await replay.capturedWrites()) else {
            return .shadowFailed(.encodingFailed)
        }
        let diff = Differ(maxDivergences: budget.maxDivergencesPerComparison).diff(
            legacy: normalizer.normalize(regression.expected),
            candidate: normalizer.normalize(actual),
            normalizer: normalizer
        )
        return diff.isMatch ? .passes : .stillDiverges(diff.divergences.map(\.description))
    }
}
