import Foundation
import XCTest
@testable import ShadowCutover

final class StableHashTests: XCTestCase {
    func testFNV1aMatchesPublishedVectors() {
        XCTAssertEqual(StableHash.fnv1a64(""), 0xcbf2_9ce4_8422_2325)
        XCTAssertEqual(StableHash.fnv1a64("a"), 0xaf63_dc4c_8601_ec8c)
        XCTAssertEqual(StableHash.fnv1a64("foobar"), 0x8594_4171_f739_67e8)
    }

    func testSplitMix64MatchesReferenceOutput() {
        var rng = SplitMix64(seed: 0)
        XCTAssertEqual(rng.next(), 0xe220_a839_7b1d_cdaf)
        var unit = SplitMix64(seed: 7)
        for _ in 0..<1_000 {
            let u = unit.nextUnit()
            XCTAssertGreaterThanOrEqual(u, 0)
            XCTAssertLessThan(u, 1)
        }
    }

    func testBucketIsAPinnedValueNotAProcessSeededHash() {
        // A literal, so a switch to `Hasher` (seeded per process) fails here even though
        // two calls in one process would agree.
        XCTAssertEqual(StableBucket.bucket(subject: "install-1", salt: "order-parser"), Self.pinnedBucket)
        for index in 0..<500 {
            let bucket = StableBucket.bucket(subject: "s\(index)", salt: "f")
            XCTAssertTrue((0..<StableBucket.count).contains(bucket))
        }
    }

    func testCanaryMembershipClampsPercent() {
        XCTAssertFalse(StableBucket.isInside(bucket: 0, percent: 0))
        XCTAssertFalse(StableBucket.isInside(bucket: 0, percent: -5))
        XCTAssertTrue(StableBucket.isInside(bucket: 9_999, percent: 100))
        XCTAssertTrue(StableBucket.isInside(bucket: 9_999, percent: 500))
        XCTAssertTrue(StableBucket.isInside(bucket: 2_499, percent: 25))
        XCTAssertFalse(StableBucket.isInside(bucket: 2_500, percent: 25))
    }

    /// FNV-1a64("order-parser\u{1F}install-1") % 10,000, computed independently.
    static let pinnedBucket = 367
}

final class FingerprintTests: XCTestCase {
    private func fingerprint(_ paths: [[PathStep]], stage: CutoverStage = .shadow, redaction: RedactionPolicy = .fieldNamesOnly) -> DivergenceFingerprint {
        DivergenceFingerprint(
            feature: "order-parser",
            candidateRevision: "v1",
            stage: stage,
            shadowSide: .candidate,
            diff: DiffResult(divergences: paths.map { Divergence(path: $0, kind: .valueMismatch) }, truncated: false),
            redaction: redaction
        )
    }

    func testIDIsAPinnedLiteral() {
        let fp = fingerprint([[.key("output"), .key("totalMinor")]])
        XCTAssertEqual(fp.signature, ["valueMismatch@output.totalMinor"])
        XCTAssertEqual(fp.id, Self.pinnedID)
    }

    func testSameBugAtDifferentIndicesOrStagesIsOneFingerprint() {
        let a = fingerprint([[.key("lines"), .index(0), .key("qty")]], stage: .shadow)
        let b = fingerprint([[.key("lines"), .index(7), .key("qty")]], stage: .canary)
        XCTAssertEqual(a.signature, ["valueMismatch@lines.*.qty"])
        XCTAssertEqual(a.id, b.id)
        let other = fingerprint([[.key("lines"), .index(0), .key("price")]])
        XCTAssertNotEqual(a.id, other.id)
    }

    func testKeysThatLookLikeDataAreRedacted() {
        let fp = fingerprint([[.key("byCustomer"), .key("jane@example.com"), .key("total")]])
        XCTAssertEqual(fp.signature, ["valueMismatch@byCustomer.<key>.total"])
        let allowlisted = fingerprint([[.key("byCustomer"), .key("total")]], redaction: RedactionPolicy(allowedKeys: ["total"]))
        XCTAssertEqual(allowlisted.signature, ["valueMismatch@<key>.total"])
        XCTAssertFalse(RedactionPolicy.looksLikeFieldName("orders/ord-17"))
        XCTAssertFalse(RedactionPolicy.looksLikeFieldName(String(repeating: "a", count: 41)))
        XCTAssertFalse(RedactionPolicy.looksLikeFieldName("1abc"))
        XCTAssertFalse(RedactionPolicy.looksLikeFieldName(""))
        XCTAssertTrue(RedactionPolicy.looksLikeFieldName("total_minor2"))
    }

    func testFailureFingerprintNamesTheFailure() {
        let fp = DivergenceFingerprint(feature: "f", candidateRevision: "r", stage: .shadow, shadowSide: .candidate, failure: .timedOut)
        XCTAssertEqual(fp.signature, ["shadowFailed@timedOut"])
    }

    /// FNV-1a64 of "order-parser␟v1␟valueMismatch@output.totalMinor␟complete" (␟ = U+001F), computed independently.
    static let pinnedID: UInt64 = 0x0c0f_9ae9_0179_5daf
}
