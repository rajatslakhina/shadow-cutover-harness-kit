import Foundation
import ShadowCutover
import XCTest
@testable import ShadowCutoverUI

/// The same compiled-in configuration the demo app uses.
private let demoConfiguration = LabConfiguration(
    cutover: CutoverConfig(
        version: 1,
        samplingRate: 1.0,
        canaryPercent: 25,
        budget: DivergenceBudget(
            minComparisons: 50,
            minRollbackEvidence: 20,
            maxDivergenceRate: 0.01,
            maxCandidateFailureRate: 0.01,
            minimumDwellSeconds: 0
        ),
        maxStage: .primaryWithFallback
    ),
    windowCapacity: 100,
    trafficSeed: 2026
)

@MainActor
final class LabScenarioTests: XCTestCase {
    func testHeldScenarioKeepsV1InShadowAndNamesBothBugs() async {
        let lab = CutoverLab(configuration: demoConfiguration)
        await lab.play(.held)
        XCTAssertEqual(lab.stage, .shadow)
        XCTAssertNil(lab.configurationNote)
        XCTAssertGreaterThan(lab.stats.divergences, 0)
        // The READMEs say "about a third".
        XCTAssertTrue((0.25...0.45).contains(lab.stats.divergenceRate), "\(lab.stats.divergenceRate)")
        let signatures = Set(lab.fingerprints.flatMap(\.fingerprint.signature))
        for path in ["output.lineCount", "output.totalMinor", "writes.*.value.lineCount", "writes.*.value.totalMinor"] {
            XCTAssertTrue(signatures.contains("valueMismatch@\(path)"), path)
        }
        // The normaliser absorbed the three harmless differences.
        XCTAssertFalse(signatures.contains { $0.contains("tags") || $0.contains("receiptID") || $0.contains("parsedAt") })
    }

    func testPromotedScenarioTakesV2ToPrimaryWithFallback() async {
        let lab = CutoverLab(configuration: demoConfiguration)
        await lab.play(.promoted)
        XCTAssertEqual(lab.revisionName, "v2")
        XCTAssertEqual(lab.stage, .primaryWithFallback)
        XCTAssertTrue(lab.fingerprints.isEmpty)
        XCTAssertGreaterThan(lab.counters.servedByCandidate, 0)
        XCTAssertTrue(lab.events.contains { $0.text.contains("canary → primary + fallback") })
        // v1's recorded divergences were replayed against v2 before it served, and all pass.
        guard let replay = lab.lastReplay else { return XCTFail("expected a replay of v1's cases") }
        XCTAssertTrue(replay.hasSuffix("against v2: 3 pass, 0 still diverge."), replay)
    }

    func testRollbackScenarioFallsBackThenRollsV2BackToShadow() async {
        let lab = CutoverLab(configuration: demoConfiguration)
        await lab.play(.rollback)
        XCTAssertEqual(lab.stage, .shadow)
        XCTAssertGreaterThan(lab.counters.fallbacks, 0)
        XCTAssertTrue(lab.events.contains { $0.text.contains("failure budget exceeded") })
        // Back in shadow, a GBP order shows up as legacy succeeding where v2 throws.
        let signatures = Set(lab.fingerprints.flatMap(\.fingerprint.signature))
        XCTAssertTrue(signatures.contains("valueMismatch@outcome"))
        XCTAssertGreaterThan(lab.regressionCases, 0, "the GBP divergence was captured for replay")
    }

    func testTimelineKeepsLoggingAfterTheControllerLogIsFull() {
        XCTAssertEqual(CutoverLab.freshTransitions(total: 40, seen: 32, logCount: 32), 8)
        XCTAssertEqual(CutoverLab.freshTransitions(total: 33, seen: 32, logCount: 32), 1)
        XCTAssertEqual(CutoverLab.freshTransitions(total: 100, seen: 0, logCount: 32), 32)
        XCTAssertEqual(CutoverLab.freshTransitions(total: 5, seen: 5, logCount: 5), 0)
    }

    func testDefaultStateShowsTheRealWindowSize() {
        let lab = CutoverLab(configuration: demoConfiguration)
        XCTAssertEqual(lab.stats.capacity, 100)
        XCTAssertEqual(lab.events.count, 1)
    }

    func testV2RecordedGBPDivergencesPassWhenReplayedAgainstV3() async {
        let lab = CutoverLab(configuration: demoConfiguration)
        await lab.shipNextRevision() // v2
        lab.setUnknownCurrencyTraffic(true)
        await lab.run(requests: 60)  // v2 in shadow: GBP orders diverge and are captured
        XCTAssertGreaterThan(lab.regressionCases, 0)
        await lab.shipNextRevision() // v3
        guard let replay = lab.lastReplay else { return XCTFail("expected a replay of v2's cases") }
        XCTAssertTrue(replay.contains("against v3:") && replay.hasSuffix(" 0 still diverge."), replay)
    }

    func testV3MatchesLegacyOnUnknownCurrencyTraffic() async throws {
        let lab = CutoverLab(configuration: demoConfiguration)
        await lab.shipNextRevision()
        await lab.shipNextRevision()
        lab.setUnknownCurrencyTraffic(true)
        await lab.run(requests: 200)
        XCTAssertGreaterThan(lab.unknownCurrencyRequests, 0, "the toggle must actually send GBP orders")
        XCTAssertEqual(lab.revisionName, "v3")
        XCTAssertEqual(lab.stats.divergences + lab.counters.divergences, 0)
        XCTAssertEqual(lab.stage, .primaryWithFallback)
    }

    func testAnInvalidCompiledInConfigFallsBackToTheConservativeDefault() {
        var broken = demoConfiguration
        broken.cutover.samplingRate = .nan
        let lab = CutoverLab(configuration: broken)
        XCTAssertNotNil(lab.configurationNote)
        XCTAssertEqual(lab.budget, CutoverConfig.conservativeDefault.budget)
    }
}

final class OrderParserTests: XCTestCase {
    private func payload(_ json: String) -> OrderPayload { OrderPayload(data: Data(json.utf8)) }

    private func both(_ json: String, revision: CandidateRevision) async throws -> (OrderSummary, OrderSummary) {
        let store = DemoStore()
        let legacy = try await LegacyOrderParser.parse(payload(json), effects: store)
        let candidate = try await CandidateOrderParser.parse(payload(json), revision: revision, effects: store)
        return (legacy, candidate)
    }

    func testV1DropsZeroQuantityLines() async throws {
        let json = #"{"id":"o1","customer":"A","currency":"USD","lines":[{"qty":0,"priceMinor":100},{"qty":1,"priceMinor":100}],"tags":[]}"#
        let (legacy, v1) = try await both(json, revision: .v1)
        XCTAssertEqual(legacy.lineCount, 2)
        XCTAssertEqual(v1.lineCount, 1)
        let (_, v2) = try await both(json, revision: .v2)
        XCTAssertEqual(v2.lineCount, 2)
    }

    func testV1RoundsHalvesToEven() async throws {
        // 3 minor units at EUR 1.5 = 4.5: legacy rounds away from zero (5), v1 to even (4).
        let json = #"{"id":"o2","customer":"A","currency":"EUR","lines":[{"qty":1,"priceMinor":3}]}"#
        let (legacy, v1) = try await both(json, revision: .v1)
        XCTAssertEqual(legacy.totalMinor, 5)
        XCTAssertEqual(v1.totalMinor, 4)
    }

    func testUnknownCurrencyIsParForLegacyAndV3ButThrowsInV2() async throws {
        let json = #"{"id":"o3","customer":"A","currency":"GBP","lines":[{"qty":2,"priceMinor":250}]}"#
        let (legacy, v3) = try await both(json, revision: .v3)
        XCTAssertEqual(legacy.totalMinor, 500)
        XCTAssertEqual(v3.totalMinor, 500)
        do {
            _ = try await CandidateOrderParser.parse(payload(json), revision: .v2, effects: DemoStore())
            XCTFail("v2 should throw")
        } catch {
            XCTAssertEqual(error as? OrderParseError, .unknownCurrency)
        }
    }

    func testMinorUnitsRefusesValuesThatWouldTrap() {
        for bad in [Double.nan, .infinity, -.infinity, 9.3e18, -9.3e18] {
            XCTAssertThrowsError(try minorUnits(bad))
        }
        XCTAssertEqual(try minorUnits(42), 42)
    }

    func testMalformedPayloadIsAnErrorForBoth() async {
        let store = DemoStore()
        await XCTAssertThrowsErrorAsync { _ = try await LegacyOrderParser.parse(self.payload("[1]"), effects: store) }
        await XCTAssertThrowsErrorAsync {
            _ = try await CandidateOrderParser.parse(self.payload("{}"), revision: .v3, effects: store)
        }
    }

    private func XCTAssertThrowsErrorAsync(_ body: () async throws -> Void, file: StaticString = #filePath, line: UInt = #line) async {
        do {
            try await body()
            XCTFail("expected an error", file: file, line: line)
        } catch {}
    }
}
