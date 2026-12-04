/// The per-feature cutover stages, in order.
///
/// | Stage                 | Serves                                  | Shadow  | Fallback on candidate error |
/// |-----------------------|-----------------------------------------|---------|-----------------------------|
/// | `shadow`              | legacy                                  | candidate | —                         |
/// | `canary`              | candidate for `canaryPercent`% of subjects, legacy for the rest | the other side | legacy |
/// | `primaryWithFallback` | candidate                               | legacy  | legacy                      |
/// | `candidateOnly`       | candidate                               | none    | none                        |
///
/// `candidateOnly` is the "legacy can be deleted" stage. The controller never enters
/// it unless remote config raises `maxStage` to it: that is a human decision, made
/// with the evidence the earlier stages produced.
public enum CutoverStage: Int, Sendable, Hashable, Codable, Comparable, CaseIterable, CustomStringConvertible {
    case shadow = 0
    case canary = 1
    case primaryWithFallback = 2
    case candidateOnly = 3

    public static func < (lhs: CutoverStage, rhs: CutoverStage) -> Bool { lhs.rawValue < rhs.rawValue }

    public var next: CutoverStage? { CutoverStage(rawValue: rawValue + 1) }

    public var description: String {
        switch self {
        case .shadow: return "shadow"
        case .canary: return "canary"
        case .primaryWithFallback: return "primary + fallback"
        case .candidateOnly: return "candidate only"
        }
    }
}

/// How much disagreement a stage may show before it is held or rolled back.
public struct DivergenceBudget: Sendable, Hashable, Codable {
    /// Comparisons (matches + divergences) the window needs before a promotion.
    public var minComparisons: Int
    /// Samples the window needs before a rollback can fire. Must not exceed
    /// `minComparisons` (`validated()` enforces it): rolling back should never need
    /// more evidence than promoting.
    public var minRollbackEvidence: Int
    /// Highest acceptable divergences / comparisons, in 0...1.
    public var maxDivergenceRate: Double
    /// Highest acceptable candidate failures / all samples, in 0...1. A failure is a
    /// candidate that threw while serving on an input legacy then handled, or a shadow
    /// candidate that timed out, read an unrecorded key, exceeded its write budget, or
    /// produced output that could not be encoded (e.g. a NaN).
    /// An input both sides reject counts as a match. In `candidateOnly`, where there is
    /// no fallback, every error counts unless the caller cancelled the request.
    public var maxCandidateFailureRate: Double
    /// Minimum time in a stage before promoting out of it, in seconds (0...30 days).
    public var minimumDwellSeconds: Double

    public init(
        minComparisons: Int,
        minRollbackEvidence: Int,
        maxDivergenceRate: Double,
        maxCandidateFailureRate: Double,
        minimumDwellSeconds: Double
    ) {
        self.minComparisons = minComparisons
        self.minRollbackEvidence = minRollbackEvidence
        self.maxDivergenceRate = maxDivergenceRate
        self.maxCandidateFailureRate = maxCandidateFailureRate
        self.minimumDwellSeconds = minimumDwellSeconds
    }
}

/// Remote config for one feature's cutover. Untrusted input: decode it, then call
/// `validated()` (the controller does this in `apply(_:)`).
public struct CutoverConfig: Sendable, Hashable, Codable {
    /// Monotonic. A config with a lower version than the one in force is rejected, so
    /// a stale CDN copy cannot undo a kill switch.
    public var version: Int
    /// Fraction of eligible requests that are shadow-compared, in 0...1.
    public var samplingRate: Double
    /// Percentage of subjects served by the candidate during `canary`, in 0...100.
    public var canaryPercent: Int
    public var budget: DivergenceBudget
    /// The furthest stage the controller may reach. Lowering it below the current
    /// stage demotes immediately: this is the kill switch.
    public var maxStage: CutoverStage

    public init(version: Int, samplingRate: Double, canaryPercent: Int, budget: DivergenceBudget, maxStage: CutoverStage) {
        self.version = version
        self.samplingRate = samplingRate
        self.canaryPercent = canaryPercent
        self.budget = budget
        self.maxStage = maxStage
    }

    /// Compiled-in fallback for a cold start with no remote config: shadow only, 5%
    /// sampling, strict budget.
    public static let conservativeDefault = CutoverConfig(
        version: 0,
        samplingRate: 0.05,
        canaryPercent: 0,
        budget: DivergenceBudget(
            minComparisons: 500,
            minRollbackEvidence: 50,
            maxDivergenceRate: 0.001,
            maxCandidateFailureRate: 0.001,
            minimumDwellSeconds: 86_400
        ),
        maxStage: .shadow
    )

    public enum ValidationError: Error, Sendable, Equatable {
        case negativeVersion
        case samplingRateOutOfRange
        case canaryPercentOutOfRange
        case minComparisonsOutOfRange
        case minRollbackEvidenceOutOfRange
        case rollbackEvidenceExceedsPromotionEvidence
        case rateOutOfRange
        case dwellOutOfRange
    }

    /// Rejects values that would make the controller trap or behave nonsensically:
    /// NaN or out-of-range rates, zero comparison minimums, an unbounded dwell.
    /// `windowCapacity` is the controller's window size; a promotion minimum larger
    /// than the window could never be met.
    public func validated(windowCapacity: Int) throws(ValidationError) -> CutoverConfig {
        guard version >= 0 else { throw ValidationError.negativeVersion }
        guard samplingRate.isFinite, (0...1).contains(samplingRate) else { throw ValidationError.samplingRateOutOfRange }
        guard (0...100).contains(canaryPercent) else { throw ValidationError.canaryPercentOutOfRange }
        guard budget.minComparisons >= 1, budget.minComparisons <= windowCapacity else {
            throw ValidationError.minComparisonsOutOfRange
        }
        guard budget.minRollbackEvidence >= 1, budget.minRollbackEvidence <= windowCapacity else {
            throw ValidationError.minRollbackEvidenceOutOfRange
        }
        guard budget.minRollbackEvidence <= budget.minComparisons else {
            throw ValidationError.rollbackEvidenceExceedsPromotionEvidence
        }
        for rate in [budget.maxDivergenceRate, budget.maxCandidateFailureRate] {
            guard rate.isFinite, (0...1).contains(rate) else { throw ValidationError.rateOutOfRange }
        }
        guard budget.minimumDwellSeconds.isFinite, (0...2_592_000).contains(budget.minimumDwellSeconds) else {
            throw ValidationError.dwellOutOfRange
        }
        return self
    }
}
