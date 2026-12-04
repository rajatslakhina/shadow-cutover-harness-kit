import Foundation
import Observation
import ShadowCutover

/// What the host app compiles in: the cutover config the lab runs under. The app
/// owns it (not the library) so a team can see exactly which budget their build uses.
public struct LabConfiguration: Sendable {
    public var cutover: CutoverConfig
    public var windowCapacity: Int
    public var trafficSeed: UInt64

    public init(cutover: CutoverConfig, windowCapacity: Int, trafficSeed: UInt64) {
        self.cutover = cutover
        self.windowCapacity = windowCapacity
        self.trafficSeed = trafficSeed
    }
}

/// Scripted runs, used for screenshots and by the tests that check the demo does
/// what the README says.
public enum LabScenario: String, CaseIterable, Sendable {
    /// v1 in shadow: the evidence keeps it there, and the fingerprints name the bugs.
    case held
    /// v1 held, then v2 shipped: shadow → canary → primary + fallback.
    case promoted
    /// v2 at primary, then GBP orders arrive: v2 throws, legacy serves, and the
    /// failure budget rolls v2 back to shadow.
    case rollback
}

/// One line of the lab's timeline, across candidate revisions.
public struct LabEvent: Sendable, Hashable, Identifiable {
    public let id: Int
    public let text: String
}

/// Drives a real `ShadowHarness` and `CutoverController` with synthetic traffic and
/// exposes their state to SwiftUI.
@MainActor
@Observable
public final class CutoverLab {
    public static let feature = "order-parser"

    public private(set) var revisionName: String
    public private(set) var revisionSummary: String
    public private(set) var hasNextRevision: Bool
    public private(set) var stage: CutoverStage = .shadow
    public private(set) var stats = WindowStats(matches: 0, divergences: 0, candidateFailures: 0, capacity: 1)
    public private(set) var counters = HarnessCounters()
    public private(set) var fingerprints: [FingerprintReporter.Entry] = []
    public private(set) var events: [LabEvent] = []
    public private(set) var unknownCurrencyTraffic = false
    /// GBP orders sent so far (all revisions).
    public private(set) var unknownCurrencyRequests = 0
    /// Regression cases captured for the current revision. The lab captures them
    /// because it plays an internal build; production builds ship fingerprints only.
    public private(set) var regressionCases = 0
    /// The result of replaying the previous revision's cases against this one.
    public private(set) var lastReplay: String?
    public private(set) var isRunning = false
    public private(set) var configurationNote: String?
    public let budget: DivergenceBudget
    public let canaryPercent: Int
    public let maxStage: CutoverStage

    /// The same test the controller applies, for display.
    public var isOverBudget: Bool {
        Double(stats.divergences) > budget.maxDivergenceRate * Double(stats.comparisons)
            || Double(stats.candidateFailures) > budget.maxCandidateFailureRate * Double(stats.total)
    }

    private let configuration: LabConfiguration
    private var revision: CandidateRevision
    private var controller: CutoverController
    private var harness: ShadowHarness<OrderPayload, OrderSummary>
    private var reporter: FingerprintReporter
    private var corpus: RegressionCorpus
    private var traffic: TrafficGenerator
    private let store = DemoStore()
    private var seenTransitions = 0
    private var eventCounter = 0

    public init(configuration: LabConfiguration) {
        self.configuration = configuration
        let revision = CandidateRevision.v1
        let made = Self.makeController(configuration: configuration, revision: revision)
        self.revision = revision
        self.revisionName = revision.rawValue
        self.revisionSummary = revision.summary
        self.hasNextRevision = revision.next != nil
        self.controller = made.controller
        self.configurationNote = made.note
        self.budget = made.config.budget
        self.canaryPercent = made.config.canaryPercent
        self.maxStage = made.config.maxStage
        self.stats = WindowStats(matches: 0, divergences: 0, candidateFailures: 0, capacity: made.controller.windowCapacity)
        let reporter = FingerprintReporter()
        let corpus = RegressionCorpus()
        self.reporter = reporter
        self.corpus = corpus
        self.harness = Self.makeHarness(
            controller: made.controller, revision: revision, reporter: reporter, corpus: corpus, seed: configuration.trafficSeed
        )
        self.traffic = TrafficGenerator(seed: configuration.trafficSeed)
        log("Candidate \(revision.rawValue) shipped behind the harness: \(revision.summary)")
    }

    /// Sends `count` synthetic requests through the harness, one at a time, waiting
    /// for each comparison so the run is reproducible.
    public func run(requests count: Int) async {
        guard !isRunning, count > 0 else { return }
        isRunning = true
        defer { isRunning = false }
        for _ in 0..<count {
            let next = traffic.next()
            if let served = try? await harness.execute(next.payload, subject: next.subject, live: store) {
                _ = await served.shadow.outcome
            }
            await refresh()
        }
    }

    /// Ships the next candidate revision. A new revision is a new implementation, so
    /// it gets a new controller and starts again in shadow with an empty window. Before
    /// it serves anything, the previous revision's recorded divergences are replayed
    /// against it: the loop a coding agent would be asked to make pass.
    public func shipNextRevision() async {
        guard !isRunning, let next = revision.next else { return }
        isRunning = true
        defer { isRunning = false }
        let previous = revision
        let recorded = await corpus.all()
        revision = next
        let made = Self.makeController(configuration: configuration, revision: next)
        controller = made.controller
        reporter = FingerprintReporter()
        corpus = RegressionCorpus()
        harness = Self.makeHarness(
            controller: made.controller, revision: next, reporter: reporter, corpus: corpus, seed: configuration.trafficSeed
        )
        revisionName = next.rawValue
        revisionSummary = next.summary
        hasNextRevision = next.next != nil
        seenTransitions = 0
        log("Candidate \(next.rawValue) shipped: \(next.summary) Back to shadow with an empty window.")
        lastReplay = await Self.replay(recorded, from: previous, against: next)
        if let lastReplay { log(lastReplay) }
        await refresh()
    }

    private static func replay(_ cases: [RegressionCase], from previous: CandidateRevision, against next: CandidateRevision) async -> String? {
        guard !cases.isEmpty else { return nil }
        var passing = 0
        for regression in cases {
            let verdict = await RegressionReplayer.replay(
                regression,
                decode: { try JSONDecoder().decode(OrderPayload.self, from: $0) },
                candidate: { payload, effects in try await CandidateOrderParser.parse(payload, revision: next, effects: effects) },
                normalizer: orderNormalizer
            )
            if verdict == .passes { passing += 1 }
        }
        return "Replayed \(cases.count) recorded \(previous.rawValue) divergences against \(next.rawValue): \(passing) pass, \(cases.count - passing) still diverge."
    }

    public func setUnknownCurrencyTraffic(_ enabled: Bool) {
        guard enabled != unknownCurrencyTraffic else { return }
        unknownCurrencyTraffic = enabled
        traffic.includeUnknownCurrency = enabled
        log(enabled ? "GBP orders start arriving (no exchange rate on file)." : "GBP orders stop.")
    }

    public func play(_ scenario: LabScenario) async {
        switch scenario {
        case .held:
            await run(requests: 150)
        case .promoted:
            await run(requests: 150)
            await shipNextRevision()
            await run(requests: 300)
        case .rollback:
            await run(requests: 60)
            await shipNextRevision()
            await run(requests: 300)
            setUnknownCurrencyTraffic(true)
            await run(requests: 80)
        }
    }

    private func refresh() async {
        stage = await controller.currentStage
        stats = await controller.stats
        counters = await harness.counters
        fingerprints = await reporter.top(4)
        regressionCases = await corpus.all().count
        unknownCurrencyRequests = traffic.unknownCurrencyOrders
        let transitions = await controller.transitions
        let total = await controller.transitionCount
        // Diff on the controller's running count, not the (capped) log's length.
        let fresh = Self.freshTransitions(total: total, seen: seenTransitions, logCount: transitions.count)
        for transition in transitions.suffix(fresh) {
            log("\(revision.rawValue): \(transition.from) → \(transition.to) (\(Self.describe(transition)))")
        }
        seenTransitions = total
    }

    /// How many of the newest log entries the timeline has not shown yet. Uses the
    /// controller's running count, because the log itself stops growing at its cap.
    static func freshTransitions(total: Int, seen: Int, logCount: Int) -> Int {
        let (unseen, overflow) = total.subtractingReportingOverflow(seen)
        guard !overflow else { return logCount }
        return min(max(unseen, 0), logCount)
    }

    private func log(_ text: String) {
        eventCounter += 1
        events.append(LabEvent(id: eventCounter, text: text))
        if events.count > 40 { events.removeFirst(events.count - 40) }
    }

    private static func describe(_ transition: Transition) -> String {
        let e = transition.evidence
        switch transition.reason {
        case .promoted:
            return "evidence within budget: \(e.matches) of \(e.comparisons) comparisons matched"
        case .divergenceBudgetExceeded:
            return "divergence budget exceeded: \(e.divergences) of \(e.comparisons) comparisons diverged"
        case .failureBudgetExceeded:
            return "failure budget exceeded: \(e.candidateFailures) candidate failures in \(e.total) samples"
        case .killSwitch: return "kill switch"
        case .manualRollback: return "manual rollback"
        }
    }

    private static func makeController(
        configuration: LabConfiguration,
        revision: CandidateRevision
    ) -> (controller: CutoverController, config: CutoverConfig, note: String?) {
        do {
            let controller = try CutoverController(
                feature: feature,
                candidateRevision: revision.rawValue,
                config: configuration.cutover,
                windowCapacity: configuration.windowCapacity
            )
            return (controller, configuration.cutover, nil)
        } catch {
            let fallback = CutoverController.conservative(feature: feature, candidateRevision: revision.rawValue)
            return (fallback, .conservativeDefault, "Compiled-in config rejected (\(error)); running the conservative default.")
        }
    }

    private static func makeHarness(
        controller: CutoverController,
        revision: CandidateRevision,
        reporter: FingerprintReporter,
        corpus: RegressionCorpus,
        seed: UInt64
    ) -> ShadowHarness<OrderPayload, OrderSummary> {
        ShadowHarness(
            controller: controller,
            legacy: { payload, effects in try await LegacyOrderParser.parse(payload, effects: effects) },
            candidate: { payload, effects in
                try await CandidateOrderParser.parse(payload, revision: revision, effects: effects)
            },
            normalizer: orderNormalizer,
            budget: ShadowBudget(timeout: .seconds(2), maxConcurrentShadows: 1),
            reporter: reporter,
            capture: RegressionCapture(corpus: corpus) { payload in try? JSONEncoder().encode(payload) },
            samplingSeed: seed
        )
    }
}
