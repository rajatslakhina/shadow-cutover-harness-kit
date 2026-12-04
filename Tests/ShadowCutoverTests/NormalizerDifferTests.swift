import Foundation
import XCTest
@testable import ShadowCutover

final class CanonicalValueTests: XCTestCase {
    func testDecodingKeepsBoolsIntegersAndDoublesApart() throws {
        XCTAssertEqual(try CanonicalValue(json: bytes("true")), .bool(true))
        XCTAssertEqual(try CanonicalValue(json: bytes("1")), .integer(1))
        XCTAssertEqual(try CanonicalValue(json: bytes("1.5")), .number(1.5))
        XCTAssertEqual(try CanonicalValue(json: bytes("null")), .null)
    }

    func testIntegersBeyondDoublePrecisionStayDistinct() throws {
        // 2^53 + 1 and 2^53 are the same Double; through `.number` they would compare equal.
        let a = try CanonicalValue(json: bytes("9007199254740993"))
        let b = try CanonicalValue(json: bytes("9007199254740992"))
        XCTAssertEqual(a, .integer(9_007_199_254_740_993))
        let diff = Differ().diff(legacy: a, candidate: b, normalizer: Normalizer())
        XCTAssertEqual(diff.divergences.map(\.kind), [.valueMismatch])
    }

    func testCanonicalStringIgnoresKeyOrderButIsInjectiveOnStrings() throws {
        let a = try CanonicalValue(json: bytes(#"{"b":1,"a":2}"#))
        let b = try CanonicalValue(json: bytes(#"{"a":2,"b":1}"#))
        XCTAssertEqual(a.canonicalString, b.canonicalString)

        let joined = CanonicalValue.array([.string("a\",\"b")])
        let split = CanonicalValue.array([.string("a"), .string("b")])
        XCTAssertNotEqual(joined.canonicalString, split.canonicalString)
        XCTAssertNotEqual(CanonicalValue.integer(2).canonicalString, CanonicalValue.number(2).canonicalString)
    }
}

final class NormalizerDifferTests: XCTestCase {
    private func diff(_ legacy: String, _ candidate: String, _ normalizer: Normalizer = Normalizer()) throws -> DiffResult {
        let l = normalizer.normalize(try CanonicalValue(json: bytes(legacy)))
        let c = normalizer.normalize(try CanonicalValue(json: bytes(candidate)))
        return Differ().diff(legacy: l, candidate: c, normalizer: normalizer)
    }

    func testIdenticalDocumentsMatch() throws {
        XCTAssertTrue(try diff(#"{"a":[1,2],"b":"x"}"#, #"{"b":"x","a":[1,2]}"#).isMatch)
    }

    func testIgnoreRuleIsWhatMakesTimestampsMatch() throws {
        let legacy = #"{"total":5,"parsedAt":1000.5}"#
        let candidate = #"{"total":5,"parsedAt":1000.9}"#
        // Without the rule the timestamp diverges: proves the rule is load-bearing.
        XCTAssertEqual(try diff(legacy, candidate).divergences.map(\.description), ["valueMismatch@parsedAt"])
        XCTAssertTrue(try diff(legacy, candidate, Normalizer(rules: [.ignore(["parsedAt"])])).isMatch)
        // ...and it ignores only that field.
        let changedTotal = #"{"total":6,"parsedAt":1000.9}"#
        XCTAssertEqual(
            try diff(legacy, changedTotal, Normalizer(rules: [.ignore(["parsedAt"])])).divergences.map(\.description),
            ["valueMismatch@total"]
        )
    }

    func testUnorderedRuleComparesArraysAsMultisets() throws {
        let legacy = #"{"tags":["gift","promo","gift"]}"#
        let reordered = #"{"tags":["promo","gift","gift"]}"#
        XCTAssertFalse(try diff(legacy, reordered).isMatch)
        let rules = Normalizer(rules: [.unordered(["tags"])])
        XCTAssertTrue(try diff(legacy, reordered, rules).isMatch)
        // A multiset, not a set: a dropped duplicate still diverges.
        XCTAssertEqual(
            try diff(legacy, #"{"tags":["promo","gift"]}"#, rules).divergences.first?.kind,
            .countMismatch
        )
    }

    func testOpaqueIdentifierKeepsTypeButNotValue() throws {
        XCTAssertFalse(try diff(#"{"receiptID":"A-1"}"#, #"{"receiptID":"B-2"}"#).isMatch, "without the rule, fresh IDs diverge")
        let rules = Normalizer(rules: [.opaqueIdentifier(["receiptID"])])
        XCTAssertTrue(try diff(#"{"receiptID":"A-1"}"#, #"{"receiptID":"B-2"}"#, rules).isMatch)
        XCTAssertFalse(try diff(#"{"receiptID":"A-1"}"#, #"{"receiptID":null}"#, rules).isMatch)
    }

    func testToleranceAppliesOnlyWhereConfigured() throws {
        let rules = Normalizer(rules: [.tolerance(["rate"], absolute: 0.01)])
        XCTAssertTrue(try diff(#"{"rate":1.0}"#, #"{"rate":1.004}"#, rules).isMatch)
        XCTAssertFalse(try diff(#"{"rate":1.0}"#, #"{"rate":1.02}"#, rules).isMatch)
        XCTAssertFalse(try diff(#"{"other":1.0}"#, #"{"other":1.004}"#, rules).isMatch)
    }

    func testInvalidTolerancesBecomeExact() {
        XCTAssertEqual(Normalizer(defaultTolerance: .nan).defaultTolerance, 0)
        XCTAssertEqual(Normalizer(defaultTolerance: -1).defaultTolerance, 0)
        XCTAssertEqual(Normalizer(rules: [.tolerance(["x"], absolute: .infinity)]).tolerance(at: [.key("x")]), 0)
    }

    func testWholeDoubleEncodedAsIntegerStillComparesNumerically() {
        let result = Differ().diff(legacy: .integer(2), candidate: .number(2.0), normalizer: Normalizer())
        XCTAssertTrue(result.isMatch)
    }

    func testIntegerToleranceSurvivesASubtractionOverflow() {
        let wide = Normalizer(defaultTolerance: 1e300)
        XCTAssertTrue(Differ().diff(legacy: .integer(.max), candidate: .integer(-1), normalizer: wide).isMatch)
        XCTAssertFalse(Differ().diff(legacy: .integer(.max), candidate: .integer(-1), normalizer: Normalizer()).isMatch)
        XCTAssertFalse(Differ().diff(legacy: .integer(.min), candidate: .integer(1), normalizer: Normalizer(defaultTolerance: 5)).isMatch)
    }

    func testEachDivergenceKindIsReportedAtItsPath() throws {
        let result = try diff(
            #"{"gone":1,"list":[1,2],"kind":"a","n":{"x":1}}"#,
            #"{"new":1,"list":[1],"kind":3,"n":{"x":2}}"#
        )
        XCTAssertEqual(Set(result.divergences.map(\.description)), [
            "missing@gone",
            "unexpected@new",
            "countMismatch@list",
            "typeMismatch@kind",
            "valueMismatch@n.x",
        ])
    }

    func testDivergencesAreCappedAndMarkedTruncated() {
        let legacy = CanonicalValue.array((0..<100).map { .integer(Int64($0)) })
        let candidate = CanonicalValue.array((0..<100).map { .integer(Int64($0) + 1) })
        let result = Differ(maxDivergences: 5).diff(legacy: legacy, candidate: candidate, normalizer: Normalizer())
        XCTAssertEqual(result.divergences.count, 5)
        XCTAssertTrue(result.truncated)
        XCTAssertFalse(result.isMatch)
    }

    func testDeepTreesAreBoundedNotRecursedForever() {
        func nest(_ depth: Int, leaf: Int64) -> CanonicalValue {
            var value = CanonicalValue.integer(leaf)
            for _ in 0..<depth { value = .array([value]) }
            return value
        }
        let normalizer = Normalizer(maxDepth: 50)
        let legacy = normalizer.normalize(nest(5_000, leaf: 1))
        let candidate = normalizer.normalize(nest(5_000, leaf: 2))
        let result = Differ(maxDepth: 50).diff(legacy: legacy, candidate: candidate, normalizer: normalizer)
        XCTAssertEqual(result.divergences.map(\.kind), [.depthExceeded])
        // Identical deep trees are "not compared", never silently "equal".
        let same = Differ(maxDepth: 50).diff(legacy: legacy, candidate: legacy, normalizer: normalizer)
        XCTAssertFalse(same.isMatch)
    }

    func testBoundedEqualityGivesUpBelowItsDepth() {
        let deep = CanonicalValue.array([.array([.array([.integer(1)])])])
        XCTAssertTrue(Differ.boundedEqual(deep, deep, remainingDepth: 3))
        XCTAssertFalse(Differ.boundedEqual(deep, deep, remainingDepth: 2))
        XCTAssertFalse(Differ.boundedEqual(.object(["a": .integer(1)]), .object(["b": .integer(1)]), remainingDepth: 5))
    }

    func testCanonicalStringIsDepthBounded() {
        var deep = CanonicalValue.integer(1)
        for _ in 0..<10_000 { deep = .array([deep]) }
        let text = deep.canonicalString // must not overflow the stack
        XCTAssertTrue(text.contains("<deep>"))
        XCTAssertEqual(CanonicalValue.array([.integer(1)]).canonicalString, "[1]")
    }

    func testWildcardMatchesIndicesAndKeysButNotDepth() {
        let pattern: FieldPath = ["items", "*", "id"]
        XCTAssertTrue(pattern.matches([.key("items"), .index(3), .key("id")]))
        XCTAssertTrue(pattern.matches([.key("items"), .key("x"), .key("id")]))
        XCTAssertFalse(pattern.matches([.key("items"), .index(3)]))
        XCTAssertFalse(pattern.matches([.key("items"), .index(3), .key("name")]))
        XCTAssertTrue(FieldPath(components: [.key("*")]).matches([.key("*")]))
        XCTAssertFalse(FieldPath(components: [.key("*")]).matches([.key("a")]))
    }
}
