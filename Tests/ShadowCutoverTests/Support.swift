import Foundation
import XCTest
@testable import ShadowCutover

enum TestError: Error, Equatable {
    case boom
}

/// A live store that records every read and write it receives.
actor MemoryStore: EffectPort {
    private(set) var values: [String: Data]
    private(set) var readKeys: [String] = []
    private(set) var writes: [EffectWrite] = []

    init(_ values: [String: Data] = [:]) {
        self.values = values
    }

    func read(_ key: String) async throws -> Data? {
        readKeys.append(key)
        return values[key]
    }

    func write(_ key: String, _ value: Data) async throws {
        values[key] = value
        writes.append(EffectWrite(key: key, value: value))
    }
}

/// A live store whose writes always fail (to make `StagingPort.commit()` throw).
struct FailingWrites: EffectPort {
    func read(_ key: String) async throws -> Data? { bytes("2") }
    func write(_ key: String, _ value: Data) async throws { throw TestError.boom }
}

/// Holds callers until `open()`; `waiting` lets a test see that a caller is parked.
actor Gate {
    private var continuations: [CheckedContinuation<Void, Never>] = []
    private var isOpen = false
    var waiting: Int { continuations.count }

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { continuations.append($0) }
    }

    func open() {
        isOpen = true
        let parked = continuations
        continuations.removeAll()
        for continuation in parked { continuation.resume() }
    }
}

/// Counts calls from concurrent closures.
actor CallCounter {
    private(set) var count = 0
    func hit() { count += 1 }
}

struct Doubled: Codable, Sendable, Equatable {
    let value: Int
    let note: String
}

func bytes(_ string: String) -> Data { Data(string.utf8) }

/// Reads `base`, returns `input * base`, writes the result to `out/<input>`.
@Sendable func legacyImpl(_ input: Int, _ effects: any EffectPort) async throws -> Doubled {
    if input < 0 { throw TestError.boom }
    let base = try await effects.read("base").flatMap { Int(String(decoding: $0, as: UTF8.self)) } ?? 1
    let result = input * base
    try await effects.write("out/\(input)", bytes("\(result)"))
    return Doubled(value: result, note: "ok")
}

/// Behaviourally identical to `legacyImpl`.
@Sendable func goodCandidate(_ input: Int, _ effects: any EffectPort) async throws -> Doubled {
    try await legacyImpl(input, effects)
}

/// Off by one for odd inputs, in both the output and the write.
@Sendable func buggyCandidate(_ input: Int, _ effects: any EffectPort) async throws -> Doubled {
    if input < 0 { throw TestError.boom }
    let base = try await effects.read("base").flatMap { Int(String(decoding: $0, as: UTF8.self)) } ?? 1
    let result = input * base + (input % 2 == 0 ? 0 : 1)
    try await effects.write("out/\(input)", bytes("\(result)"))
    return Doubled(value: result, note: "ok")
}

func testConfig(
    version: Int = 1,
    samplingRate: Double = 1,
    canaryPercent: Int = 50,
    minComparisons: Int = 5,
    minRollbackEvidence: Int = 3,
    maxDivergenceRate: Double = 0,
    maxCandidateFailureRate: Double = 0,
    minimumDwellSeconds: Double = 0,
    maxStage: CutoverStage = .primaryWithFallback
) -> CutoverConfig {
    CutoverConfig(
        version: version,
        samplingRate: samplingRate,
        canaryPercent: canaryPercent,
        budget: DivergenceBudget(
            minComparisons: minComparisons,
            minRollbackEvidence: minRollbackEvidence,
            maxDivergenceRate: maxDivergenceRate,
            maxCandidateFailureRate: maxCandidateFailureRate,
            minimumDwellSeconds: minimumDwellSeconds
        ),
        maxStage: maxStage
    )
}

func makeHarness(
    config: CutoverConfig = testConfig(),
    initialStage: CutoverStage = .shadow,
    legacy: @escaping ShadowHarness<Int, Doubled>.Implementation = legacyImpl,
    candidate: @escaping ShadowHarness<Int, Doubled>.Implementation = goodCandidate,
    normalizer: Normalizer = Normalizer(),
    budget: ShadowBudget = ShadowBudget(timeout: .seconds(2)),
    reporter: FingerprintReporter? = nil,
    capture: RegressionCapture<Int>? = nil
) throws -> ShadowHarness<Int, Doubled> {
    let controller = try CutoverController(
        feature: "doubler",
        candidateRevision: "r1",
        config: config,
        initialStage: initialStage,
        windowCapacity: 100
    )
    return ShadowHarness(
        controller: controller,
        legacy: legacy,
        candidate: candidate,
        normalizer: normalizer,
        budget: budget,
        reporter: reporter,
        capture: capture,
        samplingSeed: 42
    )
}

/// A manually advanced clock for dwell tests.
final class ManualClock: @unchecked Sendable {
    private let lock = NSLock()
    private let base = ContinuousClock.now
    private var offset: Duration = .zero

    func now() -> ContinuousClock.Instant {
        lock.lock()
        defer { lock.unlock() }
        return base + offset
    }

    func advance(_ duration: Duration) {
        lock.lock()
        offset += duration
        lock.unlock()
    }
}
