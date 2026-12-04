import Foundation
import XCTest
@testable import ShadowCutover

final class RegressionTests: XCTestCase {
    private func capturedCorpus() async throws -> [RegressionCase] {
        let corpus = RegressionCorpus()
        let capture = RegressionCapture<Int>(corpus: corpus) { input in try? JSONEncoder().encode(input) }
        let harness = try makeHarness(config: testConfig(maxStage: .shadow), candidate: buggyCandidate, capture: capture)
        for input in [2, 3, 4, 5] {
            _ = try await harness.execute(input, subject: "u", live: MemoryStore(["base": bytes("10")]))
            await harness.waitForShadows()
        }
        // Round-trip through the fixture format a team would commit.
        let fixture = try await corpus.exportJSON()
        return try JSONDecoder().decode([RegressionCase].self, from: fixture)
    }

    func testDivergencesAreCapturedOncePerFingerprintWithTheirReads() async throws {
        let cases = try await capturedCorpus()
        XCTAssertEqual(cases.count, 1, "3 and 5 diverge the same way; 2 and 4 match")
        guard let first = cases.first else { return }
        XCTAssertEqual(try JSONDecoder().decode(Int.self, from: first.input), 3)
        XCTAssertEqual(first.reads, [RecordedRead(key: "base", value: bytes("10"))])
    }

    func testReplayFailsForTheBuggyCandidateAndPassesForTheFix() async throws {
        let cases = try await capturedCorpus()
        guard let regression = cases.first else { return XCTFail("expected a captured case") }
        let decode: @Sendable (Data) throws -> Int = { try JSONDecoder().decode(Int.self, from: $0) }

        // The replayer has to be able to fail, or a green corpus proves nothing.
        let stillBroken = await RegressionReplayer.replay(regression, decode: decode, candidate: buggyCandidate, normalizer: Normalizer())
        XCTAssertEqual(stillBroken, .stillDiverges(["valueMismatch@output.value", "valueMismatch@writes.[0].value"]))

        let fixed = await RegressionReplayer.replay(regression, decode: decode, candidate: goodCandidate, normalizer: Normalizer())
        XCTAssertEqual(fixed, .passes)
    }

    func testReplayRefusesUnrecordedReadsAndUndecodableInput() async throws {
        let cases = try await capturedCorpus()
        guard let regression = cases.first else { return XCTFail("expected a captured case") }
        let wandering: @Sendable (Int, any EffectPort) async throws -> Doubled = { input, effects in
            _ = try await effects.read("somewhere/else")
            return try await legacyImpl(input, effects)
        }
        let verdict = await RegressionReplayer.replay(
            regression,
            decode: { try JSONDecoder().decode(Int.self, from: $0) },
            candidate: wandering,
            normalizer: Normalizer()
        )
        XCTAssertEqual(verdict, .shadowFailed(.unrecordedRead))
        let undecodable = await RegressionReplayer.replay(
            regression,
            decode: { _ in throw TestError.boom },
            candidate: goodCandidate,
            normalizer: Normalizer()
        )
        XCTAssertEqual(undecodable, .inputUndecodable)
    }
}
