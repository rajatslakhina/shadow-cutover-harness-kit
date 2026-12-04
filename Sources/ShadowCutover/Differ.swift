/// One place where the candidate's normalised observation differs from legacy's.
///
/// A `Divergence` carries the path and the kind of difference, never the values.
/// The values stay in the process that computed the diff.
public struct Divergence: Sendable, Hashable, CustomStringConvertible {
    public enum Kind: String, Sendable, Hashable, Codable, CaseIterable {
        /// Legacy has a member the candidate does not.
        case missing
        /// The candidate has a member legacy does not.
        case unexpected
        /// Same type, different value (numbers: outside tolerance).
        case valueMismatch
        /// Different JSON types at the same path.
        case typeMismatch
        /// Arrays of different lengths. The common prefix is still compared.
        case countMismatch
        /// The trees nest deeper than the differ's limit; the subtree was not compared.
        case depthExceeded
    }

    public let path: [PathStep]
    public let kind: Kind

    public init(path: [PathStep], kind: Kind) {
        self.path = path
        self.kind = kind
    }

    public var description: String {
        "\(kind.rawValue)@" + (path.isEmpty ? "$" : path.map(\.description).joined(separator: "."))
    }
}

/// The result of one comparison.
public struct DiffResult: Sendable, Equatable {
    public let divergences: [Divergence]
    /// True when more divergences existed than `Differ.maxDivergences` allowed.
    public let truncated: Bool

    public var isMatch: Bool { divergences.isEmpty && !truncated }
}

/// Structural diff between two normalised `CanonicalValue` trees.
///
/// Bounded in output (`maxDivergences`) and recursion depth (`maxDepth`), so a
/// pathological candidate output cannot turn the shadow comparison into unbounded
/// work or a stack overflow.
public struct Differ: Sendable {
    public let maxDivergences: Int
    public let maxDepth: Int

    public init(maxDivergences: Int = 32, maxDepth: Int = 128) {
        self.maxDivergences = max(1, maxDivergences)
        self.maxDepth = max(1, maxDepth)
    }

    /// Diffs `legacy` (the reference) against `candidate`. Both should already be
    /// normalised with `normalizer`; the normalizer is consulted here only for
    /// per-path numeric tolerance.
    public func diff(legacy: CanonicalValue, candidate: CanonicalValue, normalizer: Normalizer) -> DiffResult {
        var state = State(limit: maxDivergences)
        var path: [PathStep] = []
        compare(legacy, candidate, path: &path, normalizer: normalizer, state: &state)
        return DiffResult(divergences: state.found, truncated: state.truncated)
    }

    private struct State {
        let limit: Int
        var found: [Divergence] = []
        var truncated = false

        var isFull: Bool { found.count >= limit }

        mutating func add(_ divergence: Divergence) {
            if found.count < limit {
                found.append(divergence)
            } else {
                truncated = true
            }
        }
    }

    private func compare(
        _ legacy: CanonicalValue,
        _ candidate: CanonicalValue,
        path: inout [PathStep],
        normalizer: Normalizer,
        state: inout State
    ) {
        if state.isFull {
            // Any further difference only flips `truncated`. The check is depth-bounded
            // like the rest of the diff; a subtree too deep to check counts as different.
            if !Self.boundedEqual(legacy, candidate, remainingDepth: maxDepth - path.count) {
                state.truncated = true
            }
            return
        }
        if path.count > maxDepth {
            // Not compared, so not claimed equal: deeper subtrees always report this.
            state.add(Divergence(path: path, kind: .depthExceeded))
            return
        }
        switch (legacy, candidate) {
        case (.null, .null):
            return
        case (.bool(let a), .bool(let b)):
            if a != b { state.add(Divergence(path: path, kind: .valueMismatch)) }
        case (.string(let a), .string(let b)):
            if a != b { state.add(Divergence(path: path, kind: .valueMismatch)) }
        case (.integer(let a), .integer(let b)):
            if a != b, !integersWithinTolerance(a, b, normalizer.tolerance(at: path)) {
                state.add(Divergence(path: path, kind: .valueMismatch))
            }
        case (.number(let a), .number(let b)):
            if !withinTolerance(a, b, normalizer.tolerance(at: path)) {
                state.add(Divergence(path: path, kind: .valueMismatch))
            }
        case (.integer(let a), .number(let b)):
            // JSONEncoder writes 2.0 as `2`, so a whole Double on one side decodes as an
            // integer. Compare numerically rather than calling that a type change.
            if !withinTolerance(Double(a), b, normalizer.tolerance(at: path)) {
                state.add(Divergence(path: path, kind: .valueMismatch))
            }
        case (.number(let a), .integer(let b)):
            if !withinTolerance(a, Double(b), normalizer.tolerance(at: path)) {
                state.add(Divergence(path: path, kind: .valueMismatch))
            }
        case (.array(let a), .array(let b)):
            if a.count != b.count { state.add(Divergence(path: path, kind: .countMismatch)) }
            for index in 0..<min(a.count, b.count) {
                path.append(.index(index))
                compare(a[index], b[index], path: &path, normalizer: normalizer, state: &state)
                path.removeLast()
            }
        case (.object(let a), .object(let b)):
            let keys = Set(a.keys).union(b.keys).sorted()
            for key in keys {
                path.append(.key(key))
                switch (a[key], b[key]) {
                case (.some(let x), .some(let y)):
                    compare(x, y, path: &path, normalizer: normalizer, state: &state)
                case (.some, .none):
                    state.add(Divergence(path: path, kind: .missing))
                case (.none, .some):
                    state.add(Divergence(path: path, kind: .unexpected))
                case (.none, .none):
                    break
                }
                path.removeLast()
            }
        default:
            state.add(Divergence(path: path, kind: .typeMismatch))
        }
    }

    /// Exact for integers: 2^53 + 1 and 2^53 are one Double apart by zero, so they are
    /// compared as Int64 and only the (exact) difference is widened for the tolerance.
    private func integersWithinTolerance(_ a: Int64, _ b: Int64, _ tolerance: Double) -> Bool {
        let (difference, overflow) = a.subtractingReportingOverflow(b)
        if overflow {
            // The gap exceeds Int64.max; only an enormous tolerance could cover it.
            return Double(a) - Double(b) <= tolerance && Double(b) - Double(a) <= tolerance
        }
        // `magnitude` is a UInt64, so this is safe even for Int64.min.
        return Double(difference.magnitude) <= tolerance
    }

    /// Structural equality that gives up (returns false) below `remainingDepth`, so it
    /// never recurses deeper than the diff itself. Exact: no tolerance is applied here,
    /// which can only over-report `truncated`, never hide a difference.
    static func boundedEqual(_ a: CanonicalValue, _ b: CanonicalValue, remainingDepth: Int) -> Bool {
        guard remainingDepth >= 0 else { return false }
        switch (a, b) {
        case (.array(let x), .array(let y)):
            guard x.count == y.count else { return false }
            return zip(x, y).allSatisfy { boundedEqual($0, $1, remainingDepth: remainingDepth - 1) }
        case (.object(let x), .object(let y)):
            guard x.count == y.count else { return false }
            return x.allSatisfy { key, value in
                guard let other = y[key] else { return false }
                return boundedEqual(value, other, remainingDepth: remainingDepth - 1)
            }
        case (.array, _), (.object, _), (_, .array), (_, .object):
            return false
        default:
            return a == b // scalars: no recursion
        }
    }

    private func withinTolerance(_ a: Double, _ b: Double, _ tolerance: Double) -> Bool {
        if a == b { return true }
        guard a.isFinite, b.isFinite else { return false }
        // Subtraction of two finite Doubles cannot trap; it can overflow to infinity,
        // which then correctly fails the comparison.
        return abs(a - b) <= tolerance
    }
}
