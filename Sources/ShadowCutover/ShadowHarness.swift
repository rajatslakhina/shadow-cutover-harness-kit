import Foundation

/// Limits on what a shadow run may cost. None of them can affect the request being
/// served: they bound only the comparison work.
///
/// The fields are immutable, so the clamping `init` applies is the only way to set them.
public struct ShadowBudget: Sendable {
    /// Wall-clock limit for the shadow side, clamped to `timeoutRange` by `init`. A
    /// candidate shadow that exceeds it is a candidate failure; a legacy shadow that
    /// exceeds it is skipped.
    public let timeout: Duration
    /// 1 ms to 60 s. A zero or negative timeout would fail every candidate shadow; a
    /// huge one could overflow the sleep deadline.
    public static let timeoutRange: ClosedRange<Duration> = .milliseconds(1) ... .seconds(60)
    /// Admitted requests allowed to hold a slot at once. A slot is held from admission,
    /// through the serving call, until the request's shadow evidence is recorded.
    /// Past this, new requests are not admitted (`.saturated`): they are served but
    /// produce no evidence, rather than queueing work behind the user. `candidateOnly`
    /// has no shadow and takes no slot.
    public let maxConcurrentShadows: Int
    /// Writes a shadow run may capture before it is stopped.
    public let maxShadowWrites: Int
    /// Reads + writes recorded on the serving side; past this the request is still
    /// served but not compared (`.recordingOverflow`).
    public let maxRecordedEvents: Int
    /// Divergences kept per comparison; the fingerprint is marked truncated past this.
    public let maxDivergencesPerComparison: Int
    /// Priority of the detached shadow task.
    public let priority: TaskPriority

    public init(
        timeout: Duration = .milliseconds(250),
        maxConcurrentShadows: Int = 2,
        maxShadowWrites: Int = 64,
        maxRecordedEvents: Int = 256,
        maxDivergencesPerComparison: Int = 32,
        priority: TaskPriority = .background
    ) {
        self.timeout = min(max(timeout, Self.timeoutRange.lowerBound), Self.timeoutRange.upperBound)
        self.maxConcurrentShadows = max(1, maxConcurrentShadows)
        self.maxShadowWrites = max(0, maxShadowWrites)
        self.maxRecordedEvents = max(0, maxRecordedEvents)
        self.maxDivergencesPerComparison = max(1, maxDivergencesPerComparison)
        self.priority = priority
    }
}

/// Why a request produced no comparison.
public enum SkipReason: String, Sendable, Hashable, CaseIterable {
    case notSampled
    case saturated
    case recordingOverflow
    case noShadowAtStage
    case candidateFellBack
    case encodingFailed
    case legacyShadowFailed
}

public enum ComparisonOutcome: Sendable, Hashable {
    case match
    case diverged(DivergenceFingerprint)
    /// The candidate failed in a way that leaves nothing to compare: as the shadow it
    /// timed out, read a key legacy never read or exceeded its write budget; on either
    /// side its output could not be encoded. Counts as a candidate failure.
    case shadowFailed(DivergenceFingerprint)
    case skipped(SkipReason)
}

/// The comparison attached to a served request.
public enum ShadowStatus: Sendable {
    case scheduled(Task<ComparisonOutcome, Never>)
    case skipped(SkipReason)

    /// Waits for the comparison, if one was scheduled. Never needed on the serving
    /// path; tests and dashboards use it.
    public var outcome: ComparisonOutcome {
        get async {
            switch self {
            case .scheduled(let task): return await task.value
            case .skipped(let reason): return .skipped(reason)
            }
        }
    }
}

/// A served response and how it was produced.
public struct Served<Output: Sendable>: Sendable {
    public let value: Output
    public let servedBy: Side
    /// True when the candidate threw while serving and legacy produced `value`.
    public let fellBack: Bool
    public let shadow: ShadowStatus
}

/// Running totals for one harness.
public struct HarnessCounters: Sendable, Hashable {
    public internal(set) var servedByLegacy = 0
    public internal(set) var servedByCandidate = 0
    public internal(set) var fallbacks = 0
    public internal(set) var matches = 0
    public internal(set) var divergences = 0
    public internal(set) var shadowFailures = 0
    /// Admitted requests where the candidate threw while serving and legacy then handled
    /// the input, or (in `candidateOnly`) any candidate error the caller did not cause by
    /// cancelling.
    public internal(set) var servingFailures = 0
    /// Requests per reason. Not exclusive: a request that was not sampled and ran in a
    /// stage with no shadow counts under both `notSampled` and `noShadowAtStage`.
    public internal(set) var skipped: [SkipReason: Int] = [:]

    public init() {}
}

/// Opt-in capture of full regression cases (input + recorded reads + legacy
/// observation) for divergences. **These contain user data.** Enable only in internal
/// or dogfood builds; production builds ship fingerprints only.
public struct RegressionCapture<Input: Sendable>: Sendable {
    public let corpus: RegressionCorpus
    public let encode: @Sendable (Input) -> Data?

    public init(corpus: RegressionCorpus, encode: @escaping @Sendable (Input) -> Data?) {
        self.corpus = corpus
        self.encode = encode
    }
}

/// Runs a legacy implementation and an agent-written candidate side by side, serves
/// one of them according to the controller's stage, and compares the two off the
/// serving path.
///
/// Guarantees:
/// - **The served result never waits on the comparison.** The shadow side runs in a
///   detached task after the serving side has returned.
/// - **The shadow side cannot cause side effects.** It runs against a `ReplayPort`
///   that serves the serving side's recorded reads and captures its writes.
/// - **In `canary` and `primaryWithFallback`, a candidate that throws while serving has
///   caused no side effects** (its writes were staged) and legacy serves the request
///   instead. In `candidateOnly` it writes live and its error is thrown.
/// - **Comparison work is bounded** by `ShadowBudget`.
/// - **Only fingerprints leave the device** unless `RegressionCapture` is configured.
public actor ShadowHarness<Input: Sendable, Output: Encodable & Sendable> {
    public typealias Implementation = @Sendable (Input, any EffectPort) async throws -> Output

    public nonisolated let controller: CutoverController
    private let legacy: Implementation
    private let candidate: Implementation
    private let normalizer: Normalizer
    private let redaction: RedactionPolicy
    private let budget: ShadowBudget
    private let reporter: FingerprintReporter?
    private let capture: RegressionCapture<Input>?
    private var sampler: SplitMix64
    private var inFlight: [UInt64: Task<ComparisonOutcome, Never>] = [:]
    private var reserved: Set<UInt64> = []
    /// Test seam: awaited in `finishShadow` between recording and reporting.
    private var afterRecordHook: (@Sendable () async -> Void)?

    func setAfterRecordHook(_ hook: (@Sendable () async -> Void)?) {
        afterRecordHook = hook
    }
    private var nextShadowID: UInt64 = 0
    private var tally = HarnessCounters()

    public init(
        controller: CutoverController,
        legacy: @escaping Implementation,
        candidate: @escaping Implementation,
        normalizer: Normalizer = Normalizer(),
        redaction: RedactionPolicy = .fieldNamesOnly,
        budget: ShadowBudget = ShadowBudget(),
        reporter: FingerprintReporter? = nil,
        capture: RegressionCapture<Input>? = nil,
        samplingSeed: UInt64 = UInt64.random(in: UInt64.min...UInt64.max)
    ) {
        self.controller = controller
        self.legacy = legacy
        self.candidate = candidate
        self.normalizer = normalizer
        self.redaction = redaction
        self.budget = budget
        self.reporter = reporter
        self.capture = capture
        self.sampler = SplitMix64(seed: samplingSeed)
    }

    public var counters: HarnessCounters { tally }
    public var shadowsInFlight: Int { inFlight.count }

    /// Serves one request.
    ///
    /// - Parameters:
    ///   - subject: a stable, non-secret identifier (install ID, hashed user ID) used
    ///     only for canary bucketing. It is hashed locally and never reported.
    ///   - live: the real effects: database, network, clock.
    /// - Throws: whatever the serving implementation throws. In stages with a
    ///   fallback, a candidate error is not thrown; legacy's result (or error) is. If the
    ///   caller's task is cancelled, the error is rethrown as is, with no fallback and no
    ///   evidence recorded.
    public func execute(_ input: Input, subject: String, live: any EffectPort) async throws -> Served<Output> {
        // One snapshot per request: actor re-entrancy means the stage may change while
        // this request awaits, and every decision below must use the same routing.
        let snapshot = await controller.snapshot()
        // One admission decision per request, made before anything runs. Every sample
        // the controller sees (success or failure, from the serving side or the
        // shadow) comes from an admitted request, so the failure rate is not skewed by
        // sampling or by saturation dropping only the successes.
        // `candidateOnly` has no shadow, so it needs no slot: admission is sampling alone.
        let admission = admit(samplingRate: snapshot.samplingRate, needsSlot: snapshot.stage != .candidateOnly)
        do {
            let served = try await route(input, subject: subject, live: live, snapshot: snapshot, admission: admission)
            release(admission)
            return served
        } catch {
            release(admission)
            throw error
        }
    }

    /// Waits until every shadow scheduled so far has finished and been recorded.
    public func waitForShadows() async {
        while !inFlight.isEmpty {
            for task in Array(inFlight.values) {
                _ = await task.value
            }
        }
    }

    // MARK: - Admission

    /// Whether a request may produce evidence, and the shadow slot reserved for it.
    enum Admission: Sendable {
        case admitted(UInt64)
        case skipped(SkipReason)
    }

    private func admit(samplingRate: Double, needsSlot: Bool) -> Admission {
        guard sampler.nextUnit() < samplingRate else { return notAdmitted(.notSampled) }
        let id = nextShadowID
        nextShadowID &+= 1
        guard needsSlot else { return .admitted(id) }
        // Reserved slots count towards the cap, so an admitted request is guaranteed
        // a slot for its shadow when the serving side finishes. The slot is held from
        // here, through the serving call, until the shadow's evidence is recorded.
        guard inFlight.count + reserved.count < budget.maxConcurrentShadows else { return notAdmitted(.saturated) }
        reserved.insert(id)
        return .admitted(id)
    }

    /// Tallied here, once per request, on every path.
    private func notAdmitted(_ reason: SkipReason) -> Admission {
        tally.skipped[reason, default: 0].saturatingIncrement()
        return .skipped(reason)
    }

    /// Admitted requests currently holding a slot: reserved (serving) or running a shadow.
    public var admittedInFlight: Int { inFlight.count + reserved.count }

    /// Returns an unused reservation. Idempotent: a reservation already turned into a
    /// running shadow is no longer in `reserved`.
    private func release(_ admission: Admission) {
        if case .admitted(let id) = admission { reserved.remove(id) }
    }

    /// Records a serving-side sample, only for admitted requests.
    private func recordServingSample(_ sample: Sample, admission: Admission, epoch: UInt64) async {
        guard case .admitted = admission else { return }
        switch sample {
        case .match: tally.matches.saturatingIncrement()
        case .candidateFailure: tally.servingFailures.saturatingIncrement()
        case .divergence: tally.divergences.saturatingIncrement()
        }
        await controller.record(sample, epoch: epoch)
    }

    // MARK: - Serving paths

    private func route(
        _ input: Input,
        subject: String,
        live: any EffectPort,
        snapshot: CutoverSnapshot,
        admission: Admission
    ) async throws -> Served<Output> {
        let bucket = StableBucket.bucket(subject: subject, salt: controller.feature)
        switch snapshot.stage {
        case .shadow:
            return try await legacyServes(input, live: live, snapshot: snapshot, admission: admission)
        case .canary:
            if StableBucket.isInside(bucket: bucket, percent: snapshot.canaryPercent) {
                return try await candidateServes(input, live: live, snapshot: snapshot, admission: admission)
            }
            return try await legacyServes(input, live: live, snapshot: snapshot, admission: admission)
        case .primaryWithFallback:
            return try await candidateServes(input, live: live, snapshot: snapshot, admission: admission)
        case .candidateOnly:
            // No shadow and no fallback. Admitted requests still feed the window, both
            // ways: a served request is a match (there is nothing to diverge from), a
            // thrown one a failure. Recording only failures would make any failure 100%.
            do {
                let value = try await candidate(input, live)
                tally.servedByCandidate.saturatingIncrement()
                await recordServingSample(.match, admission: admission, epoch: snapshot.epoch)
                return Served(value: value, servedBy: .candidate, fellBack: false, shadow: skip(.noShadowAtStage))
            } catch {
                if !Self.isCancellation(error) {
                    await recordServingSample(.candidateFailure, admission: admission, epoch: snapshot.epoch)
                }
                throw error
            }
        }
    }

    private func legacyServes(
        _ input: Input,
        live: any EffectPort,
        snapshot: CutoverSnapshot,
        admission: Admission
    ) async throws -> Served<Output> {
        let recorder = RecordingPort(base: live, maxEvents: budget.maxRecordedEvents)
        let result: Result<Output, any Error>
        do {
            result = .success(try await legacy(input, recorder))
        } catch {
            result = .failure(error)
        }
        tally.servedByLegacy.saturatingIncrement()

        let observed: Observed<Output>
        switch result {
        case .success(let value):
            observed = .value(value)
        case .failure(let error):
            if Self.isCancellation(error) { throw error }
            observed = .failed
        }
        let log = await recorder.log()
        let status = scheduleShadow(of: .candidate, input: input, primary: observed, log: log, snapshot: snapshot, admission: admission)
        // A legacy error is rethrown unchanged (behaviour must not change in shadow),
        // but the comparison still runs: error parity is part of equivalence.
        let value = try result.get()
        return Served(value: value, servedBy: .legacy, fellBack: false, shadow: status)
    }

    private func candidateServes(
        _ input: Input,
        live: any EffectPort,
        snapshot: CutoverSnapshot,
        admission: Admission
    ) async throws -> Served<Output> {
        let staging = StagingPort(base: live, maxEvents: budget.maxRecordedEvents)
        let value: Output
        do {
            value = try await candidate(input, staging)
        } catch {
            if Self.isCancellation(error) { throw error }
            // Nothing the candidate wrote has reached `live`, so legacy can serve from scratch.
            tally.fallbacks.saturatingIncrement()
            let fallback: Output
            do {
                fallback = try await legacy(input, live)
            } catch {
                if Self.isCancellation(error) { throw error }
                // Both sides rejected the input (a malformed payload, say). That is the
                // "both failed" equivalence the shadow comparison uses, so it is evidence
                // *for* the candidate, not against it. Legacy's error reaches the caller.
                tally.servedByLegacy.saturatingIncrement()
                await recordServingSample(.match, admission: admission, epoch: snapshot.epoch)
                throw error
            }
            tally.servedByLegacy.saturatingIncrement()
            // Only now is it a candidate failure: legacy handled what the candidate could not.
            await recordServingSample(.candidateFailure, admission: admission, epoch: snapshot.epoch)
            return Served(value: fallback, servedBy: .legacy, fellBack: true, shadow: skip(.candidateFellBack))
        }
        // A commit failure is the live store failing, not the candidate: it is thrown,
        // not retried through legacy, which could re-apply the writes that did land.
        try await staging.commit()
        tally.servedByCandidate.saturatingIncrement()
        let log = await staging.log()
        let status = scheduleShadow(of: .legacy, input: input, primary: .value(value), log: log, snapshot: snapshot, admission: admission)
        return Served(value: value, servedBy: .candidate, fellBack: false, shadow: status)
    }

    // MARK: - Shadow

    private func scheduleShadow(
        of shadowSide: Side,
        input: Input,
        primary: Observed<Output>,
        log: EffectLog,
        snapshot: CutoverSnapshot,
        admission: Admission
    ) -> ShadowStatus {
        let id: UInt64
        switch admission {
        case .skipped(let reason):
            return .skipped(reason) // already tallied at admission
        case .admitted(let reservation):
            id = reservation
        }
        // Turn the reservation into a running shadow (or give it back).
        reserved.remove(id)
        if log.overflowed { return skip(.recordingOverflow) }

        let job = ShadowJob(
            feature: controller.feature,
            candidateRevision: controller.candidateRevision,
            stage: snapshot.stage,
            shadowSide: shadowSide,
            implementation: shadowSide == .candidate ? candidate : legacy,
            normalizer: normalizer,
            redaction: redaction,
            budget: budget,
            encodeInput: capture?.encode
        )
        let epoch = snapshot.epoch
        // Detached so the shadow neither inherits this actor (it would serialise every
        // comparison behind the harness) nor the caller's priority.
        let task = Task.detached(priority: budget.priority) { [job] in
            let result = await job.run(input: input, primary: primary, log: log)
            await self.finishShadow(id: id, result: result, epoch: epoch)
            return result.outcome
        }
        // `finishShadow` is isolated to this actor, so it cannot run before this line.
        inFlight[id] = task
        return .scheduled(task)
    }

    private func finishShadow(id: UInt64, result: ShadowJobResult, epoch: UInt64) async {
        // The slot is released only at the end, after the evidence has landed, so
        // `waitForShadows()` cannot return while a record or ingest is still pending,
        // and the slot stays counted until its work is really done.
        defer { inFlight[id] = nil }
        let sample: Sample?
        switch result.outcome {
        case .match:
            tally.matches.saturatingIncrement()
            sample = .match
        case .diverged:
            tally.divergences.saturatingIncrement()
            sample = .divergence
        case .shadowFailed:
            tally.shadowFailures.saturatingIncrement()
            sample = .candidateFailure
        case .skipped(let reason):
            tally.skipped[reason, default: 0].saturatingIncrement()
            sample = nil
        }
        // All counters above are updated before the first suspension point below.
        if let sample {
            await controller.record(sample, epoch: epoch)
        }
        if let afterRecordHook { await afterRecordHook() }
        switch result.outcome {
        case .diverged(let fingerprint), .shadowFailed(let fingerprint):
            if let reporter { await reporter.ingest(fingerprint) }
        case .match, .skipped:
            break
        }
        if let regression = result.regression, let capture {
            await capture.corpus.capture(regression)
        }
    }

    private func skip(_ reason: SkipReason) -> ShadowStatus {
        tally.skipped[reason, default: 0].saturatingIncrement()
        return .skipped(reason)
    }

    /// True when the *caller's* task was cancelled, whatever error that surfaced as
    /// (`CancellationError`, `URLError(.cancelled)`, …): the request is abandoned, so it
    /// is neither served by a fallback nor counted. A `CancellationError` an
    /// implementation throws on its own, with no caller cancellation (say, after
    /// cancelling its own task group), is an ordinary failure.
    static func isCancellation(_ error: any Error) -> Bool {
        Task.isCancelled
    }
}

struct ShadowJobResult: Sendable {
    let outcome: ComparisonOutcome
    let regression: RegressionCase?
}

/// Everything a shadow run needs, captured by value so it runs with no access to the
/// harness's state.
struct ShadowJob<Input: Sendable, Output: Encodable & Sendable>: Sendable {
    let feature: String
    let candidateRevision: String
    let stage: CutoverStage
    let shadowSide: Side
    let implementation: @Sendable (Input, any EffectPort) async throws -> Output
    let normalizer: Normalizer
    let redaction: RedactionPolicy
    let budget: ShadowBudget
    let encodeInput: (@Sendable (Input) -> Data?)?

    func run(input: Input, primary: Observed<Output>, log: EffectLog) async -> ShadowJobResult {
        let replay = ReplayPort(reads: log.reads, maxWrites: budget.maxShadowWrites)
        let implementation = self.implementation
        let race = await Deadline.race(timeout: budget.timeout) {
            try await implementation(input, replay)
        }

        let shadowObserved: Observed<Output>
        switch race {
        case .value(let value):
            shadowObserved = .value(value)
        case .timedOut:
            return failure(.timedOut)
        case .threw(let error):
            switch error as? ShadowError {
            case .unrecordedRead?: return failure(.unrecordedRead)
            case .writeBudgetExceeded?: return failure(.writeBudgetExceeded)
            case .replayedReadFailure?, nil: break
            }
            // Nobody cancels the detached shadow task (the deadline wins first), so any
            // other error, a `CancellationError` included, came from the implementation
            // and is compared like any thrown error.
            shadowObserved = .failed
        }

        let shadowWrites = await replay.capturedWrites()
        let primaryDocument = ObservationDocument.make(primary, writes: log.writes)
        let shadowDocument = ObservationDocument.make(shadowObserved, writes: shadowWrites)
        guard let legacyDocument = shadowSide == .candidate ? primaryDocument : shadowDocument else {
            // Legacy's output cannot be encoded: nothing to compare against.
            return ShadowJobResult(outcome: .skipped(.encodingFailed), regression: nil)
        }
        guard let candidateDocument = shadowSide == .candidate ? shadowDocument : primaryDocument else {
            // The candidate produced something legacy did not (e.g. a NaN): its fault.
            return candidateFailure(.encodingFailed)
        }

        let diff = Differ(maxDivergences: budget.maxDivergencesPerComparison).diff(
            legacy: normalizer.normalize(legacyDocument),
            candidate: normalizer.normalize(candidateDocument),
            normalizer: normalizer
        )
        if diff.isMatch {
            return ShadowJobResult(outcome: .match, regression: nil)
        }
        let fingerprint = DivergenceFingerprint(
            feature: feature,
            candidateRevision: candidateRevision,
            stage: stage,
            shadowSide: shadowSide,
            diff: diff,
            redaction: redaction
        )
        var regression: RegressionCase?
        if let encodeInput, let encoded = encodeInput(input) {
            regression = RegressionCase(
                feature: feature,
                candidateRevision: candidateRevision,
                fingerprintID: fingerprint.id,
                signature: fingerprint.signature,
                input: encoded,
                reads: log.reads,
                expected: legacyDocument
            )
        }
        return ShadowJobResult(outcome: .diverged(fingerprint), regression: regression)
    }

    private func failure(_ failure: ShadowFailure) -> ShadowJobResult {
        guard shadowSide == .candidate else {
            // Legacy failing in the shadow role says nothing about the candidate.
            return ShadowJobResult(outcome: .skipped(.legacyShadowFailed), regression: nil)
        }
        return candidateFailure(failure)
    }

    private func candidateFailure(_ failure: ShadowFailure) -> ShadowJobResult {
        let fingerprint = DivergenceFingerprint(
            feature: feature,
            candidateRevision: candidateRevision,
            stage: stage,
            shadowSide: shadowSide,
            failure: failure
        )
        return ShadowJobResult(outcome: .shadowFailed(fingerprint), regression: nil)
    }
}
