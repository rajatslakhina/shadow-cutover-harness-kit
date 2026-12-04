/// How a part of an observation is made comparable before diffing.
///
/// The rules exist for nondeterminism the harness cannot remove. The better fix,
/// where you own the code, is to route the nondeterministic source (clock, UUID,
/// random) through the `EffectPort`: reads are recorded on the serving side and
/// replayed into the shadow, so both sides see the same value and no rule is needed.
public enum NormalizationRule: Sendable, Hashable {
    /// Drop the member or element at this path from both sides (e.g. `parsedAt`).
    case ignore(FieldPath)
    /// Compare the array at this path as a multiset: elements are sorted by their
    /// canonical serialisation before diffing.
    case unordered(FieldPath)
    /// Replace the value with a placeholder that keeps only its JSON type, so a
    /// freshly minted UUID on each side compares equal while "string vs null" still
    /// diverges. Reuse of the *same* identifier across fields is not checked.
    case opaqueIdentifier(FieldPath)
    /// Numbers at this path match when `|legacy - candidate| <= absolute`.
    case tolerance(FieldPath, absolute: Double)
}

/// Applies `NormalizationRule`s to a `CanonicalValue`. Pure and `Sendable`, so the
/// harness runs it off the serving path.
public struct Normalizer: Sendable {
    public let rules: [NormalizationRule]
    /// Tolerance for numbers no `.tolerance` rule covers. Non-finite or negative
    /// values are treated as `0` (exact match).
    public let defaultTolerance: Double
    /// Subtrees deeper than this are returned unnormalised; the `Differ` reports
    /// `depthExceeded` for them. Keeps recursion bounded for hostile inputs.
    public let maxDepth: Int

    public init(rules: [NormalizationRule] = [], defaultTolerance: Double = 0, maxDepth: Int = 128) {
        self.rules = rules
        self.defaultTolerance = Self.sanitize(defaultTolerance)
        self.maxDepth = max(1, maxDepth)
    }

    public func normalize(_ value: CanonicalValue) -> CanonicalValue {
        var path: [PathStep] = []
        return normalize(value, path: &path)
    }

    /// The absolute tolerance that applies to a number at `path`.
    public func tolerance(at path: [PathStep]) -> Double {
        for rule in rules {
            if case .tolerance(let pattern, let absolute) = rule, pattern.matches(path) {
                return Self.sanitize(absolute)
            }
        }
        return defaultTolerance
    }

    private func normalize(_ value: CanonicalValue, path: inout [PathStep]) -> CanonicalValue {
        if path.count > maxDepth { return value }
        if isOpaque(path) {
            return .string("<opaque:\(value.typeName)>")
        }
        switch value {
        case .object(let members):
            var out: [String: CanonicalValue] = [:]
            for key in members.keys.sorted() {
                guard let member = members[key] else { continue }
                path.append(.key(key))
                defer { path.removeLast() }
                if isIgnored(path) { continue }
                out[key] = normalize(member, path: &path)
            }
            return .object(out)
        case .array(let items):
            var out: [CanonicalValue] = []
            out.reserveCapacity(items.count)
            for (index, item) in items.enumerated() {
                path.append(.index(index))
                defer { path.removeLast() }
                if isIgnored(path) { continue }
                out.append(normalize(item, path: &path))
            }
            if isUnordered(path) {
                // Serialise each element once, not once per comparison.
                out = out.map { ($0.canonicalString, $0) }.sorted { $0.0 < $1.0 }.map(\.1)
            }
            return .array(out)
        case .null, .bool, .integer, .number, .string:
            return value
        }
    }

    private func isIgnored(_ path: [PathStep]) -> Bool {
        rules.contains { rule in
            if case .ignore(let pattern) = rule { return pattern.matches(path) }
            return false
        }
    }

    private func isUnordered(_ path: [PathStep]) -> Bool {
        rules.contains { rule in
            if case .unordered(let pattern) = rule { return pattern.matches(path) }
            return false
        }
    }

    private func isOpaque(_ path: [PathStep]) -> Bool {
        rules.contains { rule in
            if case .opaqueIdentifier(let pattern) = rule { return pattern.matches(path) }
            return false
        }
    }

    private static func sanitize(_ tolerance: Double) -> Double {
        tolerance.isFinite && tolerance >= 0 ? tolerance : 0
    }
}
