import Foundation
import XCTest
@testable import ShadowCutover

final class ShadowHarnessTests: XCTestCase {
    private let base = ["base": bytes("2")]

    func testShadowServesLegacyAndAnEquivalentCandidateMatches() async throws {
        let live = MemoryStore(base)
        let harness = try makeHarness(config: testConfig(maxStage: .shadow))
        let served = try await harness.execute(3, subject: "u", live: live)
        XCTAssertEqual(served.value, Doubled(value: 6, note: "ok"))
        XCTAssertEqual(served.servedBy, .legacy)
        let outcome = await served.shadow.outcome
        XCTAssertEqual(outcome, .match)
        let writes = await live.writes
        XCTAssertEqual(writes, [EffectWrite(key: "out/3", value: bytes("6"))], "only the serving side wrote")
    }

    func testABuggyCandidateIsCaughtInOutputAndWrites() async throws {
        let harness = try makeHarness(config: testConfig(maxStage: .shadow), candidate: buggyCandidate)
        let served = try await harness.execute(3, subject: "u", live: MemoryStore(base))
        guard case .diverged(let fp) = await served.shadow.outcome else {
            return XCTFail("expected a divergence")
        }
        XCTAssertEqual(fp.signature, ["valueMismatch@output.value", "valueMismatch@writes.*.value"])
        XCTAssertEqual(fp.shadowSide, .candidate)
    }

    func testShadowCandidateWritesNeverReachLiveAndExtraWritesAreDivergences() async throws {
        let sneaky: ShadowHarness<Int, Doubled>.Implementation = { input, effects in
            try await effects.write("analytics/event", bytes("{}"))
            return try await legacyImpl(input, effects)
        }
        let live = MemoryStore(base)
        let harness = try makeHarness(config: testConfig(maxStage: .shadow), candidate: sneaky)
        let served = try await harness.execute(4, subject: "u", live: live)
        guard case .diverged(let fp) = await served.shadow.outcome else {
            return XCTFail("an extra write is a behaviour change")
        }
        XCTAssertTrue(fp.signature.contains("countMismatch@writes"))
        let values = await live.values
        XCTAssertNil(values["analytics/event"], "the shadow write must not reach the live store")
    }

    func testShadowReadOfAKeyLegacyNeverReadFailsInsteadOfReadingLive() async throws {
        let curious: ShadowHarness<Int, Doubled>.Implementation = { input, effects in
            _ = try await effects.read("secret/other")
            return try await legacyImpl(input, effects)
        }
        let live = MemoryStore(base)
        let harness = try makeHarness(config: testConfig(maxStage: .shadow), candidate: curious)
        let served = try await harness.execute(1, subject: "u", live: live)
        guard case .shadowFailed(let fp) = await served.shadow.outcome else {
            return XCTFail("expected shadowFailed")
        }
        XCTAssertEqual(fp.signature, ["shadowFailed@unrecordedRead"])
        let reads = await live.readKeys
        XCTAssertEqual(reads, ["base"])
        let stats = await harness.controller.stats
        XCTAssertEqual(stats.candidateFailures, 1)
    }

    func testFingerprintCarriesNoInputOutputOrWrittenValues() async throws {
        let leaky: ShadowHarness<Int, Doubled>.Implementation = { input, effects in
            let real = try await legacyImpl(input, effects)
            return Doubled(value: real.value, note: "jane.doe@example.com")
        }
        let harness = try makeHarness(config: testConfig(maxStage: .shadow), candidate: leaky)
        let served = try await harness.execute(777, subject: "u", live: MemoryStore(base))
        guard case .diverged(let fp) = await served.shadow.outcome else { return XCTFail("expected divergence") }
        XCTAssertEqual(fp.signature, ["valueMismatch@output.note"])
        // No digits anywhere in the signature, so neither the input (777) nor the
        // output (1554) can be in it; and the encoded fingerprint has no note text.
        XCTAssertFalse(fp.signature.joined().contains { $0.isNumber })
        let uploaded = String(decoding: try JSONEncoder().encode(fp), as: UTF8.self)
        for secret in ["jane", "example.com", "\"ok\""] {
            XCTAssertFalse(uploaded.contains(secret), "fingerprint leaked \(secret)")
        }
    }

    func testCandidateThatThrowsWhileServingFallsBackWithNoSideEffects() async throws {
        let halfDone: ShadowHarness<Int, Doubled>.Implementation = { _, effects in
            try await effects.write("partial", bytes("1"))
            throw TestError.boom
        }
        let live = MemoryStore(base)
        let harness = try makeHarness(initialStage: .primaryWithFallback, candidate: halfDone)
        let served = try await harness.execute(5, subject: "u", live: live)
        XCTAssertEqual(served.servedBy, .legacy)
        XCTAssertTrue(served.fellBack)
        XCTAssertEqual(served.value.value, 10)
        let values = await live.values
        XCTAssertNil(values["partial"], "a failed candidate's staged writes are discarded")
        let stats = await harness.controller.stats
        XCTAssertEqual(stats.candidateFailures, 1)
        let counters = await harness.counters
        XCTAssertEqual(counters.fallbacks, 1)
    }

    func testAnInputBothSidesRejectIsNotACandidateFailureWhileServing() async throws {
        // -1 makes both `legacyImpl` and `goodCandidate` throw.
        let harness = try makeHarness(initialStage: .primaryWithFallback)
        do {
            _ = try await harness.execute(-1, subject: "u", live: MemoryStore(base))
            XCTFail("legacy's error must reach the caller")
        } catch {
            XCTAssertEqual(error as? TestError, .boom)
        }
        let stats = await harness.controller.stats
        XCTAssertEqual(stats.candidateFailures, 0)
        XCTAssertEqual(stats.matches, 1, "both failed: the same equivalence the shadow comparison uses")
        let stage = await harness.controller.currentStage
        XCTAssertEqual(stage, .primaryWithFallback)
    }

    func testAShadowThatFinishesAfterARollbackDoesNotCountInTheNewStage() async throws {
        let slow: ShadowHarness<Int, Doubled>.Implementation = { input, effects in
            try await Task.sleep(for: .milliseconds(200))
            return try await legacyImpl(input, effects)
        }
        // Canary at 0%: every subject is served by legacy and shadowed by the slow candidate.
        let harness = try makeHarness(config: testConfig(canaryPercent: 0), initialStage: .canary, candidate: slow)
        let served = try await harness.execute(1, subject: "u", live: MemoryStore(base))
        await harness.controller.forceRollback()
        let outcome = await served.shadow.outcome
        XCTAssertEqual(outcome, .match)
        let stats = await harness.controller.stats
        XCTAssertEqual(stats.total, 0, "a comparison from the canary epoch must not count in shadow")
    }

    func testSamplingDoesNotInflateTheServingFailureRate() async throws {
        // The candidate fails on 1 input in 400 (0.25%), the budget is 2%, and only 10%
        // of requests are sampled. If serving failures were recorded on every request
        // while successes were sampled, the measured rate would be ~2.4% and roll back.
        let rare: ShadowHarness<Int, Doubled>.Implementation = { input, effects in
            if input % 400 == 0 { throw TestError.boom }
            return try await legacyImpl(input, effects)
        }
        let harness = try makeHarness(
            config: testConfig(samplingRate: 0.1, minComparisons: 50, minRollbackEvidence: 20, maxCandidateFailureRate: 0.02),
            initialStage: .primaryWithFallback,
            candidate: rare
        )
        for input in 1...4_000 {
            _ = try await harness.execute(input, subject: "u", live: MemoryStore(base))
            await harness.waitForShadows()
        }
        let stage = await harness.controller.currentStage
        XCTAssertEqual(stage, .primaryWithFallback)
        let counters = await harness.counters
        XCTAssertEqual(counters.fallbacks, 10, "every failure still falls back")
        XCTAssertLessThan(counters.servingFailures, 10, "but only admitted ones are evidence")
    }

    func testCandidateOnlyFeedsSuccessesTooSoARareFailureIsNotAHundredPercent() async throws {
        let rare: ShadowHarness<Int, Doubled>.Implementation = { input, effects in
            if input % 100 == 0 { throw TestError.boom }
            return try await legacyImpl(input, effects)
        }
        let harness = try makeHarness(
            config: testConfig(minComparisons: 50, minRollbackEvidence: 20, maxCandidateFailureRate: 0.05, maxStage: .candidateOnly),
            initialStage: .candidateOnly,
            candidate: rare
        )
        for input in 1...300 {
            _ = try? await harness.execute(input, subject: "u", live: MemoryStore(base))
        }
        let stage = await harness.controller.currentStage
        XCTAssertEqual(stage, .candidateOnly, "1% failures against a 5% budget")
        let stats = await harness.controller.stats
        XCTAssertGreaterThan(stats.matches, 0)
    }

    func testAReadThatThrewOnTheServingSideReplaysAsTheSameFailure() async throws {
        struct Flaky: EffectPort {
            func read(_ key: String) async throws -> Data? {
                if key == "cache" { throw TestError.boom }
                return bytes("2")
            }
            func write(_ key: String, _ value: Data) async throws {}
        }
        // Both sides try the cache, swallow its error, then read the base value.
        let tolerant: ShadowHarness<Int, Doubled>.Implementation = { input, effects in
            _ = try? await effects.read("cache")
            return try await legacyImpl(input, effects)
        }
        let harness = try makeHarness(config: testConfig(maxStage: .shadow), legacy: tolerant, candidate: tolerant)
        let served = try await harness.execute(3, subject: "u", live: Flaky())
        let outcome = await served.shadow.outcome
        XCTAssertEqual(outcome, .match, "not an unrecordedRead failure")
    }

    func testACandidateOutputThatCannotBeEncodedIsACandidateFailure() async throws {
        struct Reading: Encodable, Sendable { let value: Double }
        let controller = try CutoverController(feature: "f", candidateRevision: "r", config: testConfig(maxStage: .shadow), windowCapacity: 100)
        let harness = ShadowHarness<Int, Reading>(
            controller: controller,
            legacy: { _, _ in Reading(value: 1) },
            candidate: { _, _ in Reading(value: .nan) },
            budget: ShadowBudget(timeout: .seconds(2)),
            samplingSeed: 1
        )
        let served = try await harness.execute(1, subject: "u", live: MemoryStore())
        guard case .shadowFailed(let fp) = await served.shadow.outcome else { return XCTFail("expected a candidate failure") }
        XCTAssertEqual(fp.signature, ["shadowFailed@encodingFailed"])
        let stats = await controller.stats
        XCTAssertEqual(stats.candidateFailures, 1)
    }

    func testAtPrimaryALegacyShadowNeedingAnExtraReadIsSkippedNotCounted() async throws {
        // The disclosed limit: legacy reads "audit", which the serving candidate never read.
        let auditingLegacy: ShadowHarness<Int, Doubled>.Implementation = { input, effects in
            _ = try await effects.read("audit")
            return try await legacyImpl(input, effects)
        }
        let harness = try makeHarness(initialStage: .primaryWithFallback, legacy: auditingLegacy)
        let served = try await harness.execute(2, subject: "u", live: MemoryStore(base))
        let outcome = await served.shadow.outcome
        XCTAssertEqual(outcome, .skipped(.legacyShadowFailed))
        let stats = await harness.controller.stats
        XCTAssertEqual(stats.total, 0)
    }

    func testWaitForShadowsBlocksWhileEvidenceIsStillBeingReported() async throws {
        actor Flag { var isSet = false; func set() { isSet = true } }
        let gate = Gate()
        let reporter = FingerprintReporter()
        let harness = try makeHarness(config: testConfig(maxStage: .shadow), candidate: buggyCandidate, reporter: reporter)
        // Park the shadow between recording to the controller and reporting the fingerprint.
        await harness.setAfterRecordHook { await gate.wait() }
        _ = try await harness.execute(1, subject: "u", live: MemoryStore(base))
        while await gate.waiting == 0 { await Task.yield() }
        let returned = Flag()
        let waiter = Task {
            await harness.waitForShadows()
            await returned.set()
        }
        // The invariant itself: the parked shadow still holds its slot...
        let inFlight = await harness.shadowsInFlight
        XCTAssertEqual(inFlight, 1)
        // ...so a waiter that has had time to run is still blocked.
        try await Task.sleep(for: .milliseconds(100))
        let early = await returned.isSet
        XCTAssertFalse(early, "waitForShadows must not return while the fingerprint is unreported")
        await gate.open()
        await waiter.value
        let top = await reporter.top(1)
        XCTAssertEqual(top.first?.count, 1)
    }

    func testEachRoundsEvidenceIsVisibleAfterWaitForShadows() async throws {
        let reporter = FingerprintReporter()
        let harness = try makeHarness(config: testConfig(maxStage: .shadow), candidate: buggyCandidate, reporter: reporter)
        for round in 1...50 {
            _ = try await harness.execute(1, subject: "u", live: MemoryStore(base))
            await harness.waitForShadows()
            let top = await reporter.top(1)
            XCTAssertEqual(top.first?.count, round, "round \(round): ingest must land before waitForShadows returns")
            let stats = await harness.controller.stats
            XCTAssertEqual(stats.divergences, min(round, 100))
        }
    }

    func testEveryServingPathReturnsItsSlot() async throws {
        let budget = ShadowBudget(timeout: .seconds(2), maxConcurrentShadows: 1)
        let failing: ShadowHarness<Int, Doubled>.Implementation = { _, _ in throw TestError.boom }

        // Both sides reject, at primary: the error is thrown.
        let rejecting = try makeHarness(initialStage: .primaryWithFallback, budget: budget)
        _ = try? await rejecting.execute(-1, subject: "u", live: MemoryStore(base))
        // Candidate throws, legacy serves.
        let fallback = try makeHarness(initialStage: .primaryWithFallback, candidate: failing, budget: budget)
        _ = try await fallback.execute(1, subject: "u", live: MemoryStore(base))
        // The live store fails the commit.
        let commit = try makeHarness(initialStage: .primaryWithFallback, budget: budget)
        _ = try? await commit.execute(1, subject: "u", live: FailingWrites())
        // Legacy throws in shadow (a shadow is still scheduled, then finishes).
        let legacyThrows = try makeHarness(config: testConfig(maxStage: .shadow), budget: budget)
        _ = try? await legacyThrows.execute(-1, subject: "u", live: MemoryStore(base))

        for harness in [rejecting, fallback, commit, legacyThrows] {
            await harness.waitForShadows()
            let held = await harness.admittedInFlight
            XCTAssertEqual(held, 0, "a finished request must not keep its slot")
            // ...so the next request is admitted, not saturated.
            let next = try await harness.execute(2, subject: "u", live: MemoryStore(base))
            if case .skipped(.saturated) = next.shadow { XCTFail("slot leaked") }
            await harness.waitForShadows()
        }
    }

    func testCancelledRequestReturnsItsSlot() async throws {
        let gate = Gate()
        let parked: ShadowHarness<Int, Doubled>.Implementation = { input, effects in
            await gate.wait()
            try Task.checkCancellation()
            return try await legacyImpl(input, effects)
        }
        let harness = try makeHarness(
            config: testConfig(maxStage: .shadow),
            legacy: parked,
            budget: ShadowBudget(timeout: .seconds(2), maxConcurrentShadows: 1)
        )
        let base = self.base
        let request = Task { try await harness.execute(1, subject: "u", live: MemoryStore(base)) }
        while await gate.waiting == 0 { await Task.yield() }
        request.cancel()
        await gate.open()
        _ = await request.result
        let held = await harness.admittedInFlight
        XCTAssertEqual(held, 0)
    }

    func testAReservedSlotCountsTowardsTheCapWhileTheRequestIsServing() async throws {
        let gate = Gate()
        let parked: ShadowHarness<Int, Doubled>.Implementation = { input, effects in
            if input == 1 { await gate.wait() }
            return try await legacyImpl(input, effects)
        }
        let harness = try makeHarness(
            config: testConfig(maxStage: .shadow),
            legacy: parked,
            budget: ShadowBudget(timeout: .seconds(2), maxConcurrentShadows: 1)
        )
        let base = self.base
        let first = Task { try await harness.execute(1, subject: "u", live: MemoryStore(base)) }
        while await gate.waiting == 0 { await Task.yield() }
        // Request 1 is still serving: no shadow is running yet, but its slot is reserved.
        let second = try await harness.execute(2, subject: "u", live: MemoryStore(base))
        guard case .skipped(.saturated) = second.shadow else { return XCTFail("expected saturated") }
        await gate.open()
        let served = try await first.value
        guard case .scheduled = served.shadow else { return XCTFail("the first request kept its slot for its shadow") }
        await harness.waitForShadows()
        let skipped = await harness.counters.skipped[.saturated]
        XCTAssertEqual(skipped, 1)
    }

    func testCandidateOnlyTakesNoSlot() async throws {
        let gate = Gate()
        let parked: ShadowHarness<Int, Doubled>.Implementation = { input, effects in
            if input == 1 { await gate.wait() }
            return try await legacyImpl(input, effects)
        }
        let harness = try makeHarness(
            config: testConfig(maxStage: .candidateOnly),
            initialStage: .candidateOnly,
            candidate: parked,
            budget: ShadowBudget(timeout: .seconds(2), maxConcurrentShadows: 1)
        )
        let base = self.base
        let first = Task { try await harness.execute(1, subject: "u", live: MemoryStore(base)) }
        while await gate.waiting == 0 { await Task.yield() }
        _ = try await harness.execute(2, subject: "u", live: MemoryStore(base))
        let stats = await harness.controller.stats
        XCTAssertEqual(stats.matches, 1, "request 2 counted even while request 1 is serving")
        await gate.open()
        _ = try await first.value
        let saturated = await harness.counters.skipped[.saturated]
        XCTAssertNil(saturated)
    }

    func testCallerCancellationSurfacingAsAnotherErrorIsStillNotEvidence() async throws {
        let gate = Gate()
        // Like a URLSession call: once the caller is cancelled it throws URLError(.cancelled).
        let networked: ShadowHarness<Int, Doubled>.Implementation = { _, _ in
            await gate.wait()
            throw URLError(.cancelled)
        }
        let harness = try makeHarness(initialStage: .primaryWithFallback, candidate: networked)
        let base = self.base
        let request = Task { try await harness.execute(1, subject: "u", live: MemoryStore(base)) }
        while await gate.waiting == 0 { await Task.yield() }
        request.cancel()
        await gate.open()
        let result = await request.result
        XCTAssertThrowsError(try result.get()) { XCTAssertEqual(($0 as? URLError)?.code, .cancelled) }
        let stats = await harness.controller.stats
        XCTAssertEqual(stats.total, 0, "an abandoned request is neither a failure nor a match")
        let counters = await harness.counters
        XCTAssertEqual(counters.fallbacks, 0)
    }

    func testACandidateThrowingCancellationErrorItselfFallsBackAndCounts() async throws {
        let selfCancelling: ShadowHarness<Int, Doubled>.Implementation = { _, _ in throw CancellationError() }
        let serving = try makeHarness(initialStage: .primaryWithFallback, candidate: selfCancelling)
        let served = try await serving.execute(3, subject: "u", live: MemoryStore(base))
        XCTAssertTrue(served.fellBack, "the caller was not cancelled, so legacy must serve")
        XCTAssertEqual(served.value.value, 6)
        let stats = await serving.controller.stats
        XCTAssertEqual(stats.candidateFailures, 1)

        let shadowed = try makeHarness(config: testConfig(maxStage: .shadow), candidate: selfCancelling)
        let result = try await shadowed.execute(3, subject: "u", live: MemoryStore(base))
        guard case .diverged(let fp) = await result.shadow.outcome else { return XCTFail("expected a divergence, not a skip") }
        XCTAssertTrue(fp.signature.contains("valueMismatch@outcome"))
    }

    func testShadowTimeoutIsClampedToASaneRange() {
        XCTAssertEqual(ShadowBudget(timeout: .zero).timeout, .milliseconds(1))
        XCTAssertEqual(ShadowBudget(timeout: .seconds(-5)).timeout, .milliseconds(1))
        XCTAssertEqual(ShadowBudget(timeout: .seconds(Int64.max)).timeout, .seconds(60))
        XCTAssertEqual(ShadowBudget(timeout: .milliseconds(300)).timeout, .milliseconds(300))
    }

    func testCandidateServingCommitsItsWritesAndLegacyShadowsIt() async throws {
        let live = MemoryStore(base)
        let harness = try makeHarness(initialStage: .primaryWithFallback)
        let served = try await harness.execute(5, subject: "u", live: live)
        XCTAssertEqual(served.servedBy, .candidate)
        let outcome = await served.shadow.outcome
        XCTAssertEqual(outcome, .match)
        let writes = await live.writes
        XCTAssertEqual(writes, [EffectWrite(key: "out/5", value: bytes("10"))])
    }

    func testCanaryRoutesEachSubjectStably() async throws {
        let subjects = (0..<200).map { "install-\($0)" }
        guard
            let inside = subjects.first(where: { StableBucket.isInside(bucket: StableBucket.bucket(subject: $0, salt: "doubler"), percent: 50) }),
            let outside = subjects.first(where: { !StableBucket.isInside(bucket: StableBucket.bucket(subject: $0, salt: "doubler"), percent: 50) })
        else { return XCTFail("200 subjects should land on both sides of a 50% canary") }
        let harness = try makeHarness(config: testConfig(canaryPercent: 50), initialStage: .canary)
        for _ in 0..<3 {
            let a = try await harness.execute(1, subject: inside, live: MemoryStore(base))
            let b = try await harness.execute(1, subject: outside, live: MemoryStore(base))
            XCTAssertEqual(a.servedBy, .candidate)
            XCTAssertEqual(b.servedBy, .legacy)
            await harness.waitForShadows()
        }
    }

    func testSaturationSkipsComparisonInsteadOfQueueing() async throws {
        let slow: ShadowHarness<Int, Doubled>.Implementation = { input, effects in
            try await Task.sleep(for: .milliseconds(300))
            return try await legacyImpl(input, effects)
        }
        let harness = try makeHarness(
            config: testConfig(maxStage: .shadow),
            candidate: slow,
            budget: ShadowBudget(timeout: .seconds(5), maxConcurrentShadows: 1)
        )
        let first = try await harness.execute(1, subject: "u", live: MemoryStore(base))
        let second = try await harness.execute(2, subject: "u", live: MemoryStore(base))
        guard case .skipped(.saturated) = second.shadow else { return XCTFail("expected saturated skip") }
        let outcome = await first.shadow.outcome
        XCTAssertEqual(outcome, .match)
        let inFlight = await harness.shadowsInFlight
        XCTAssertEqual(inFlight, 0)
    }

    func testShadowTimeoutCountsAgainstTheCandidate() async throws {
        let stuck: ShadowHarness<Int, Doubled>.Implementation = { input, effects in
            try await Task.sleep(for: .seconds(30))
            return try await legacyImpl(input, effects)
        }
        let harness = try makeHarness(
            config: testConfig(maxStage: .shadow),
            candidate: stuck,
            budget: ShadowBudget(timeout: .milliseconds(50))
        )
        let started = ContinuousClock.now
        let served = try await harness.execute(1, subject: "u", live: MemoryStore(base))
        guard case .shadowFailed(let fp) = await served.shadow.outcome else { return XCTFail("expected timeout") }
        XCTAssertEqual(fp.signature, ["shadowFailed@timedOut"])
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(10), "a cooperative candidate is cancelled at the deadline")
        let stats = await harness.controller.stats
        XCTAssertEqual(stats.candidateFailures, 1)
    }

    func testLegacyErrorIsRethrownAndErrorParityIsCompared() async throws {
        let parity = try makeHarness(config: testConfig(maxStage: .shadow))
        do {
            _ = try await parity.execute(-1, subject: "u", live: MemoryStore(base))
            XCTFail("legacy's error must reach the caller")
        } catch {
            XCTAssertEqual(error as? TestError, .boom)
        }
        await parity.waitForShadows()
        let matched = await parity.counters.matches
        XCTAssertEqual(matched, 1, "both failed: a match")

        let lenient: ShadowHarness<Int, Doubled>.Implementation = { _, _ in Doubled(value: 0, note: "ok") }
        let mismatch = try makeHarness(config: testConfig(maxStage: .shadow), candidate: lenient)
        _ = try? await mismatch.execute(-1, subject: "u", live: MemoryStore(base))
        await mismatch.waitForShadows()
        let diverged = await mismatch.counters.divergences
        XCTAssertEqual(diverged, 1, "legacy failed, candidate succeeded: a divergence")
    }

    func testCandidateOnlyHasNoShadowAndNoFallback() async throws {
        let legacyCalls = CallCounter()
        let countingLegacy: ShadowHarness<Int, Doubled>.Implementation = { input, effects in
            await legacyCalls.hit()
            return try await legacyImpl(input, effects)
        }
        let failing: ShadowHarness<Int, Doubled>.Implementation = { _, _ in throw TestError.boom }
        let harness = try makeHarness(
            config: testConfig(maxStage: .candidateOnly),
            initialStage: .candidateOnly,
            legacy: countingLegacy,
            candidate: failing
        )
        do {
            _ = try await harness.execute(1, subject: "u", live: MemoryStore(base))
            XCTFail("no fallback in candidateOnly")
        } catch {
            XCTAssertEqual(error as? TestError, .boom)
        }
        let calls = await legacyCalls.count
        XCTAssertEqual(calls, 0)
    }

    func testCallerCancellationIsNotEvidenceAgainstEitherSide() async throws {
        let slowLegacy: ShadowHarness<Int, Doubled>.Implementation = { input, effects in
            try await Task.sleep(for: .seconds(30))
            return try await legacyImpl(input, effects)
        }
        let harness = try makeHarness(config: testConfig(maxStage: .shadow), legacy: slowLegacy)
        let base = self.base
        let request = Task { try await harness.execute(1, subject: "u", live: MemoryStore(base)) }
        try await Task.sleep(for: .milliseconds(50))
        request.cancel()
        let result = await request.result
        XCTAssertThrowsError(try result.get()) { XCTAssertTrue($0 is CancellationError) }
        await harness.waitForShadows() // a wrongly scheduled shadow would land here
        let stats = await harness.controller.stats
        XCTAssertEqual(stats.total, 0)
        let inFlight = await harness.shadowsInFlight
        XCTAssertEqual(inFlight, 0)
    }

    func testRecordingOverflowServesButDoesNotCompare() async throws {
        let harness = try makeHarness(config: testConfig(maxStage: .shadow), budget: ShadowBudget(maxRecordedEvents: 0))
        let served = try await harness.execute(1, subject: "u", live: MemoryStore(base))
        XCTAssertEqual(served.value.value, 2)
        guard case .skipped(.recordingOverflow) = served.shadow else { return XCTFail("expected overflow skip") }
    }

    func testZeroSamplingRateComparesNothing() async throws {
        let harness = try makeHarness(config: testConfig(samplingRate: 0, maxStage: .shadow))
        for input in 0..<20 {
            let served = try await harness.execute(input, subject: "u", live: MemoryStore(base))
            guard case .skipped(.notSampled) = served.shadow else { return XCTFail("expected notSampled") }
        }
    }

    func testEvidencePromotesThroughStagesAndDivergenceRollsBack() async throws {
        let good = try makeHarness()
        for input in 0..<20 {
            _ = try await good.execute(input, subject: "install-\(input)", live: MemoryStore(base))
            await good.waitForShadows()
        }
        let reached = await good.controller.currentStage
        XCTAssertEqual(reached, .primaryWithFallback)

        let bad = try makeHarness(initialStage: .primaryWithFallback, candidate: buggyCandidate)
        for input in [1, 3, 5] {
            _ = try await bad.execute(input, subject: "u", live: MemoryStore(base))
            await bad.waitForShadows()
        }
        let rolledBack = await bad.controller.currentStage
        XCTAssertEqual(rolledBack, .shadow)
        let transitions = await bad.controller.transitions
        XCTAssertEqual(transitions.last?.reason, .divergenceBudgetExceeded)
    }

    func testReporterReceivesEachDistinctFingerprintOnce() async throws {
        let reporter = FingerprintReporter()
        let harness = try makeHarness(config: testConfig(maxStage: .shadow), candidate: buggyCandidate, reporter: reporter)
        for input in [1, 3, 5, 7] {
            _ = try await harness.execute(input, subject: "u", live: MemoryStore(base))
            await harness.waitForShadows()
        }
        let pending = await reporter.drainPending()
        XCTAssertEqual(pending.count, 1)
        let top = await reporter.top(1)
        XCTAssertEqual(top.first?.count, 4)
    }
}
