/// One piece of evidence about the candidate.
public enum Sample: Sendable, Hashable {
    case match
    case divergence
    case candidateFailure
}

/// Counts over the evidence window.
public struct WindowStats: Sendable, Hashable {
    public let matches: Int
    public let divergences: Int
    public let candidateFailures: Int
    public let capacity: Int

    public init(matches: Int, divergences: Int, candidateFailures: Int, capacity: Int) {
        self.matches = matches
        self.divergences = divergences
        self.candidateFailures = candidateFailures
        self.capacity = capacity
    }

    /// Matches + divergences: the denominator of the divergence rate. Saturating, so
    /// values passed to the public initialiser cannot make it trap.
    public var comparisons: Int { Self.saturatingSum(matches, divergences) }
    /// Every sample in the window: the denominator of the failure rate.
    public var total: Int { Self.saturatingSum(comparisons, candidateFailures) }

    private static func saturatingSum(_ a: Int, _ b: Int) -> Int {
        let (sum, overflow) = a.addingReportingOverflow(b)
        guard overflow else { return sum }
        return b > 0 ? Int.max : Int.min
    }

    /// Divergences / comparisons, or 0 with no comparisons. For display only; the
    /// controller compares counts, so it never divides.
    public var divergenceRate: Double { comparisons == 0 ? 0 : Double(divergences) / Double(comparisons) }
    public var failureRate: Double { total == 0 ? 0 : Double(candidateFailures) / Double(total) }
}

/// The last `capacity` samples, with counts maintained incrementally. Fixed memory:
/// old evidence ages out instead of accumulating for the life of the process.
struct EvidenceWindow: Sendable {
    let capacity: Int
    private var slots: [Sample?]
    private var head = 0
    private var matches = 0
    private var divergences = 0
    private var failures = 0

    init(capacity: Int) {
        self.capacity = max(1, capacity)
        self.slots = Array(repeating: nil, count: self.capacity)
    }

    mutating func push(_ sample: Sample) {
        // `head` is always in 0..<capacity and `slots.count == capacity`.
        if let evicted = slots[head] { adjust(evicted, by: -1) }
        slots[head] = sample
        adjust(sample, by: 1)
        head = (head + 1) % capacity
    }

    mutating func reset() {
        slots = Array(repeating: nil, count: capacity)
        head = 0
        matches = 0
        divergences = 0
        failures = 0
    }

    var stats: WindowStats {
        WindowStats(matches: matches, divergences: divergences, candidateFailures: failures, capacity: capacity)
    }

    private mutating func adjust(_ sample: Sample, by delta: Int) {
        // Counts are bounded by `capacity`, so these never overflow.
        switch sample {
        case .match: matches += delta
        case .divergence: divergences += delta
        case .candidateFailure: failures += delta
        }
    }
}

/// What the controller hands the harness at the start of a request.
public struct CutoverSnapshot: Sendable, Hashable {
    public let stage: CutoverStage
    /// Changes on every stage transition. Evidence recorded with an old epoch is
    /// dropped, so a slow shadow that started in `canary` cannot count towards the
    /// `shadow` stage it finishes in.
    public let epoch: UInt64
    public let samplingRate: Double
    public let canaryPercent: Int
}

public enum TransitionReason: String, Sendable, Hashable, Codable {
    case promoted
    case divergenceBudgetExceeded
    case failureBudgetExceeded
    case killSwitch
    case manualRollback
}

public struct Transition: Sendable, Hashable {
    public let from: CutoverStage
    public let to: CutoverStage
    public let reason: TransitionReason
    /// The window as it stood when the decision was made (the window is then reset).
    public let evidence: WindowStats
}

public enum HoldReason: String, Sendable, Hashable {
    case insufficientEvidence
    case overBudget
    case atMaxStage
    case dwellNotElapsed
    case staleSample
}

public enum CutoverDecision: Sendable, Hashable {
    case hold(HoldReason)
    case promoted(to: CutoverStage)
    case rolledBack(to: CutoverStage, reason: TransitionReason)
}

public enum ConfigDecision: Sendable, Hashable {
    case applied
    case appliedAndDemoted(to: CutoverStage)
    case unchanged
    case rejectedStale
    case rejectedInvalid(CutoverConfig.ValidationError)
}

/// The per-feature cutover state machine.
///
/// Promotion is slow and evidence-gated: at least `minComparisons` comparisons in the
/// window, both rates inside budget, the minimum dwell elapsed, and never past
/// `config.maxStage`. Rollback is
/// fast: it needs only `minRollbackEvidence` samples and always goes straight back
/// to `shadow`, not one stage down. Every transition starts a new epoch with an empty
/// window, because evidence gathered under one routing does not describe another. For
/// the same reason, a config that changes `canaryPercent` while in `canary` also starts
/// a new epoch.
///
/// The controller lives in memory: its window, epoch and dwell clock start again on
/// every launch. Pass `initialStage` from persisted or remote state, or a long
/// `minimumDwellSeconds` will never elapse inside one process.
///
/// Key a controller by feature *and* candidate revision: a new build of the
/// candidate is a different implementation and starts again in `shadow`.
public actor CutoverController {
    public nonisolated let feature: String
    public nonisolated let candidateRevision: String
    public nonisolated let windowCapacity: Int

    private var config: CutoverConfig
    private var stage: CutoverStage
    private var epoch: UInt64 = 0
    private var window: EvidenceWindow
    private var stageEnteredAt: ContinuousClock.Instant
    private var log: [Transition] = []
    private let now: @Sendable () -> ContinuousClock.Instant

    /// Upper bound for `windowCapacity` (the window is preallocated); larger values
    /// are clamped to it.
    public static let maxWindowCapacity = 100_000

    /// Transitions kept for display/diagnostics; older ones are dropped.
    public static let transitionLogCapacity = 32

    /// Validates `config` against `windowCapacity` (clamped to 1...`maxWindowCapacity`) and throws
    /// `CutoverConfig.ValidationError` if it is unusable. `initialStage` is capped at
    /// `config.maxStage`.
    public init(
        feature: String,
        candidateRevision: String,
        config: CutoverConfig,
        initialStage: CutoverStage = .shadow,
        windowCapacity: Int = 1_000,
        now: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now }
    ) throws {
        let capacity = min(max(1, windowCapacity), Self.maxWindowCapacity)
        let valid = try config.validated(windowCapacity: capacity)
        self.init(
            feature: feature,
            candidateRevision: candidateRevision,
            validatedConfig: valid,
            initialStage: initialStage,
            capacity: capacity,
            now: now
        )
    }

    /// A controller on `CutoverConfig.conservativeDefault` with a 1,000-sample window:
    /// shadow only. Cannot fail (a test pins that the default validates at this size),
    /// so it is the cold-start fallback when remote config is missing or invalid.
    public static func conservative(feature: String, candidateRevision: String) -> CutoverController {
        CutoverController(
            feature: feature,
            candidateRevision: candidateRevision,
            validatedConfig: .conservativeDefault,
            initialStage: .shadow,
            capacity: 1_000,
            now: { ContinuousClock.now }
        )
    }

    private init(
        feature: String,
        candidateRevision: String,
        validatedConfig: CutoverConfig,
        initialStage: CutoverStage,
        capacity: Int,
        now: @escaping @Sendable () -> ContinuousClock.Instant
    ) {
        self.feature = feature
        self.candidateRevision = candidateRevision
        self.windowCapacity = capacity
        self.config = validatedConfig
        self.stage = min(initialStage, validatedConfig.maxStage)
        self.window = EvidenceWindow(capacity: capacity)
        self.now = now
        self.stageEnteredAt = now()
    }

    public func snapshot() -> CutoverSnapshot {
        CutoverSnapshot(stage: stage, epoch: epoch, samplingRate: config.samplingRate, canaryPercent: config.canaryPercent)
    }

    public var currentStage: CutoverStage { stage }
    public var currentConfig: CutoverConfig { config }
    public var stats: WindowStats { window.stats }
    public var transitions: [Transition] { log }
    /// Transitions since creation; unlike `transitions.count`, it keeps growing after the
    /// log is full, so a viewer can tell how many entries are new.
    public private(set) var transitionCount = 0

    /// Records one sample and immediately evaluates promotion/rollback.
    @discardableResult
    public func record(_ sample: Sample, epoch sampleEpoch: UInt64) -> CutoverDecision {
        guard sampleEpoch == epoch else { return .hold(.staleSample) }
        window.push(sample)
        return evaluate()
    }

    /// Applies a new remote config. Invalid and stale configs are rejected and the
    /// one in force is kept. Lowering `maxStage` below the current stage demotes now.
    @discardableResult
    public func apply(_ newConfig: CutoverConfig) -> ConfigDecision {
        let valid: CutoverConfig
        do {
            valid = try newConfig.validated(windowCapacity: windowCapacity)
        } catch {
            return .rejectedInvalid(error)
        }
        if valid == config { return .unchanged }
        guard valid.version > config.version else { return .rejectedStale }
        let previous = config
        config = valid
        if stage > valid.maxStage {
            transition(to: valid.maxStage, reason: .killSwitch)
            return .appliedAndDemoted(to: valid.maxStage)
        }
        if stage == .canary, valid.canaryPercent != previous.canaryPercent {
            // Different users are now on each side: start the evidence again.
            newEpoch()
        }
        return .applied
    }

    /// Operator override: back to `shadow` now.
    @discardableResult
    public func forceRollback() -> Bool {
        guard stage > .shadow else { return false }
        transition(to: .shadow, reason: .manualRollback)
        return true
    }

    private func evaluate() -> CutoverDecision {
        let s = window.stats
        let budget = config.budget

        if stage > .shadow, s.total >= budget.minRollbackEvidence {
            if exceedsFailureBudget(s) {
                transition(to: .shadow, reason: .failureBudgetExceeded)
                return .rolledBack(to: .shadow, reason: .failureBudgetExceeded)
            }
            if s.comparisons >= budget.minRollbackEvidence, exceedsDivergenceBudget(s) {
                transition(to: .shadow, reason: .divergenceBudgetExceeded)
                return .rolledBack(to: .shadow, reason: .divergenceBudgetExceeded)
            }
        }

        guard s.comparisons >= budget.minComparisons else { return .hold(.insufficientEvidence) }
        if exceedsDivergenceBudget(s) || exceedsFailureBudget(s) { return .hold(.overBudget) }
        guard let next = stage.next, next <= config.maxStage else { return .hold(.atMaxStage) }
        // `minimumDwellSeconds` is validated finite and within 0...30 days, so this
        // conversion cannot trap.
        guard now() - stageEnteredAt >= .seconds(budget.minimumDwellSeconds) else { return .hold(.dwellNotElapsed) }
        transition(to: next, reason: .promoted)
        return .promoted(to: next)
    }

    // Counts are compared as `count > rate * denominator` so nothing ever divides.
    private func exceedsDivergenceBudget(_ s: WindowStats) -> Bool {
        Double(s.divergences) > config.budget.maxDivergenceRate * Double(s.comparisons)
    }

    private func exceedsFailureBudget(_ s: WindowStats) -> Bool {
        Double(s.candidateFailures) > config.budget.maxCandidateFailureRate * Double(s.total)
    }

    private func transition(to newStage: CutoverStage, reason: TransitionReason) {
        log.append(Transition(from: stage, to: newStage, reason: reason, evidence: window.stats))
        transitionCount &+= 1
        if log.count > Self.transitionLogCapacity {
            log.removeFirst(log.count - Self.transitionLogCapacity)
        }
        stage = newStage
        newEpoch()
    }

    private func newEpoch() {
        epoch &+= 1 // wraps after 2^64 transitions; equality is all the epoch is used for
        window.reset()
        stageEnteredAt = now()
    }
}
