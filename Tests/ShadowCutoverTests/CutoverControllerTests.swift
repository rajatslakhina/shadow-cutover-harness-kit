import Foundation
import XCTest
@testable import ShadowCutover

final class CutoverConfigTests: XCTestCase {
    func testConservativeDefaultValidatesAtTheFallbackWindow() {
        // `CutoverController.conservative` skips validation on the strength of this test.
        XCTAssertNoThrow(try CutoverConfig.conservativeDefault.validated(windowCapacity: 1_000))
    }

    func testValidationRejectsValuesThatWouldTrapOrNeverResolve() {
        func rejects(_ config: CutoverConfig, _ expected: CutoverConfig.ValidationError, capacity: Int = 100) {
            XCTAssertThrowsError(try config.validated(windowCapacity: capacity)) { error in
                XCTAssertEqual(error as? CutoverConfig.ValidationError, expected)
            }
        }
        rejects(testConfig(version: -1), .negativeVersion)
        rejects(testConfig(samplingRate: .nan), .samplingRateOutOfRange)
        rejects(testConfig(samplingRate: 1.5), .samplingRateOutOfRange)
        rejects(testConfig(canaryPercent: 101), .canaryPercentOutOfRange)
        rejects(testConfig(minComparisons: 0), .minComparisonsOutOfRange)
        rejects(testConfig(minComparisons: 101), .minComparisonsOutOfRange)
        rejects(testConfig(minRollbackEvidence: 0), .minRollbackEvidenceOutOfRange)
        rejects(testConfig(minComparisons: 5, minRollbackEvidence: 6), .rollbackEvidenceExceedsPromotionEvidence)
        rejects(testConfig(maxDivergenceRate: .infinity), .rateOutOfRange)
        rejects(testConfig(maxCandidateFailureRate: -0.1), .rateOutOfRange)
        rejects(testConfig(minimumDwellSeconds: .nan), .dwellOutOfRange)
        rejects(testConfig(minimumDwellSeconds: 1e300), .dwellOutOfRange)
    }

    func testRemoteConfigDecodesFromJSON() throws {
        let json = #"""
        {"version":3,"samplingRate":0.1,"canaryPercent":5,"maxStage":1,
         "budget":{"minComparisons":10,"minRollbackEvidence":5,"maxDivergenceRate":0.01,
                   "maxCandidateFailureRate":0.02,"minimumDwellSeconds":3600}}
        """#
        let config = try JSONDecoder().decode(CutoverConfig.self, from: bytes(json))
        XCTAssertEqual(config.maxStage, .canary)
        XCTAssertNoThrow(try config.validated(windowCapacity: 100))
    }
}

final class CutoverControllerTests: XCTestCase {
    private func controller(
        _ config: CutoverConfig = testConfig(),
        stage: CutoverStage = .shadow,
        capacity: Int = 100,
        clock: ManualClock? = nil
    ) throws -> CutoverController {
        if let clock {
            return try CutoverController(
                feature: "f", candidateRevision: "r", config: config, initialStage: stage,
                windowCapacity: capacity, now: { clock.now() }
            )
        }
        return try CutoverController(feature: "f", candidateRevision: "r", config: config, initialStage: stage, windowCapacity: capacity)
    }

    func testPromotionNeedsMinComparisons() async throws {
        let c = try controller()
        for _ in 0..<4 {
            let decision = await c.record(.match, epoch: 0)
            XCTAssertEqual(decision, .hold(.insufficientEvidence))
        }
        let decision = await c.record(.match, epoch: 0)
        XCTAssertEqual(decision, .promoted(to: .canary))
        let stage = await c.currentStage
        XCTAssertEqual(stage, .canary)
    }

    func testOverBudgetHoldsInShadow() async throws {
        let c = try controller(testConfig(maxDivergenceRate: 0.1))
        await c.record(.divergence, epoch: 0)
        for _ in 0..<3 { await c.record(.match, epoch: 0) }
        // 1 of 5 = 20% > 10%.
        let decision = await c.record(.match, epoch: 0)
        XCTAssertEqual(decision, .hold(.overBudget))
        let stage = await c.currentStage
        XCTAssertEqual(stage, .shadow)
    }

    func testRollbackNeedsLessEvidenceThanPromotionAndGoesStraightToShadow() async throws {
        let c = try controller(testConfig(minComparisons: 10, minRollbackEvidence: 3), stage: .primaryWithFallback)
        await c.record(.match, epoch: 0)
        await c.record(.divergence, epoch: 0)
        let decision = await c.record(.match, epoch: 0)
        XCTAssertEqual(decision, .rolledBack(to: .shadow, reason: .divergenceBudgetExceeded))
        let transitions = await c.transitions
        XCTAssertEqual(transitions.count, 1)
        guard let only = transitions.first else { return }
        XCTAssertEqual([only.from, only.to], [.primaryWithFallback, .shadow])
        XCTAssertEqual(only.reason, .divergenceBudgetExceeded)
        XCTAssertEqual(only.evidence.divergences, 1, "the transition keeps the evidence it was decided on")
        XCTAssertEqual(only.evidence.total, 3)
    }

    func testCandidateFailuresRollBack() async throws {
        let c = try controller(testConfig(minRollbackEvidence: 2, maxCandidateFailureRate: 0.25), stage: .canary)
        await c.record(.match, epoch: 0)
        let decision = await c.record(.candidateFailure, epoch: 0)
        XCTAssertEqual(decision, .rolledBack(to: .shadow, reason: .failureBudgetExceeded))
    }

    func testMaxStageCapsPromotion() async throws {
        let c = try controller(testConfig(maxStage: .canary), stage: .canary)
        for _ in 0..<4 { await c.record(.match, epoch: 0) }
        let decision = await c.record(.match, epoch: 0)
        XCTAssertEqual(decision, .hold(.atMaxStage))
    }

    func testInitialStageIsCappedByMaxStage() async throws {
        let c = try controller(testConfig(maxStage: .shadow), stage: .candidateOnly)
        let stage = await c.currentStage
        XCTAssertEqual(stage, .shadow)
    }

    func testKillSwitchDemotesImmediatelyAndStaleConfigIsRejected() async throws {
        let c = try controller(testConfig(version: 2), stage: .primaryWithFallback)
        let stale = await c.apply(testConfig(version: 1, maxStage: .shadow))
        XCTAssertEqual(stale, .rejectedStale)
        let same = await c.apply(testConfig(version: 2))
        XCTAssertEqual(same, .unchanged)
        let invalid = await c.apply(testConfig(version: 9, samplingRate: .nan))
        XCTAssertEqual(invalid, .rejectedInvalid(.samplingRateOutOfRange))
        let kill = await c.apply(testConfig(version: 3, maxStage: .shadow))
        XCTAssertEqual(kill, .appliedAndDemoted(to: .shadow))
        let stage = await c.currentStage
        XCTAssertEqual(stage, .shadow)
    }

    func testEvidenceFromAnEarlierEpochIsDropped() async throws {
        let c = try controller(stage: .canary)
        let before = await c.snapshot()
        await c.forceRollback()
        let after = await c.snapshot()
        XCTAssertNotEqual(before.epoch, after.epoch)
        let decision = await c.record(.divergence, epoch: before.epoch)
        XCTAssertEqual(decision, .hold(.staleSample))
        let stats = await c.stats
        XCTAssertEqual(stats.total, 0)
    }

    func testOldEvidenceAgesOutOfTheWindow() async throws {
        let c = try controller(testConfig(minComparisons: 10, maxStage: .canary), capacity: 10)
        await c.record(.divergence, epoch: 0)
        var held = CutoverDecision.hold(.insufficientEvidence)
        for _ in 0..<9 { held = await c.record(.match, epoch: 0) }
        // Window full: 1 divergence + 9 matches, over a zero budget.
        XCTAssertEqual(held, .hold(.overBudget))
        // The 11th sample evicts the divergence: 10 matches, inside a zero budget.
        let decision = await c.record(.match, epoch: 0)
        XCTAssertEqual(decision, .promoted(to: .canary))
    }

    func testDwellGatesPromotion() async throws {
        let clock = ManualClock()
        let c = try controller(testConfig(minimumDwellSeconds: 60), clock: clock)
        for _ in 0..<4 { await c.record(.match, epoch: 0) }
        let early = await c.record(.match, epoch: 0)
        XCTAssertEqual(early, .hold(.dwellNotElapsed))
        clock.advance(.seconds(61))
        let later = await c.record(.match, epoch: 0)
        XCTAssertEqual(later, .promoted(to: .canary))
    }

    func testLoweringMaxStageOneStepDemotesToThatStage() async throws {
        let c = try controller(testConfig(version: 1), stage: .primaryWithFallback)
        let decision = await c.apply(testConfig(version: 2, maxStage: .canary))
        XCTAssertEqual(decision, .appliedAndDemoted(to: .canary))
        let transitions = await c.transitions
        XCTAssertEqual(transitions.last?.from, .primaryWithFallback)
        XCTAssertEqual(transitions.last?.to, .canary)
        XCTAssertEqual(transitions.last?.reason, .killSwitch)
    }

    func testChangingTheCanarySplitStartsANewEpoch() async throws {
        let c = try controller(testConfig(version: 1, canaryPercent: 10), stage: .canary)
        await c.record(.match, epoch: 0)
        let decision = await c.apply(testConfig(version: 2, canaryPercent: 50))
        XCTAssertEqual(decision, .applied)
        let snapshot = await c.snapshot()
        XCTAssertNotEqual(snapshot.epoch, 0, "evidence gathered under the 10% split must not count under 50%")
        let stats = await c.stats
        XCTAssertEqual(stats.total, 0)
        // A sampling-rate change does not move users between sides: same epoch.
        let before = snapshot.epoch
        await c.apply(testConfig(version: 3, samplingRate: 0.5, canaryPercent: 50))
        let after = await c.snapshot().epoch
        XCTAssertEqual(before, after)
    }

    func testWindowCapacityIsClampedSoItCannotTrapTheAllocation() throws {
        let huge = try CutoverController(feature: "f", candidateRevision: "r", config: testConfig(), windowCapacity: .max)
        XCTAssertEqual(huge.windowCapacity, CutoverController.maxWindowCapacity)
        let tiny = try CutoverController(feature: "f", candidateRevision: "r", config: testConfig(minComparisons: 1, minRollbackEvidence: 1), windowCapacity: -3)
        XCTAssertEqual(tiny.windowCapacity, 1)
    }

    func testWindowStatsArithmeticSaturatesInsteadOfTrapping() {
        let stats = WindowStats(matches: .max, divergences: 1, candidateFailures: 1, capacity: 1)
        XCTAssertEqual(stats.comparisons, .max)
        XCTAssertEqual(stats.total, .max)
    }

    func testTransitionLogIsBounded() async throws {
        let c = try controller(testConfig(minComparisons: 1, minRollbackEvidence: 1))
        for _ in 0..<40 {
            let epoch = await c.snapshot().epoch
            await c.record(.match, epoch: epoch) // promote
            await c.forceRollback()
        }
        let transitions = await c.transitions
        XCTAssertEqual(transitions.count, CutoverController.transitionLogCapacity)
        let total = await c.transitionCount
        XCTAssertEqual(total, 80, "the running count keeps going after the log is full")
    }
}
