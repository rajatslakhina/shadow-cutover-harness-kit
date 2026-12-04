/// Which implementation ran in which role.
public enum Side: String, Sendable, Hashable, Codable {
    case legacy
    case candidate
}

/// Decides which object keys may appear verbatim in a fingerprint.
///
/// Keys are data too: a dictionary keyed by e-mail address or order number would
/// leak through a path like `byCustomer.jane@example.com.total`. With an allowlist,
/// only listed keys survive; without one, a key survives only if it looks like a
/// field name (ASCII letter first, then letters, digits or `_`, at most 40 characters).
/// Everything else becomes `<key>`. Array indices always become `*`.
public struct RedactionPolicy: Sendable, Hashable {
    public let allowedKeys: Set<String>?

    public init(allowedKeys: Set<String>? = nil) {
        self.allowedKeys = allowedKeys
    }

    public static let fieldNamesOnly = RedactionPolicy()

    public func redact(_ key: String) -> String {
        if let allowedKeys {
            return allowedKeys.contains(key) ? key : "<key>"
        }
        return Self.looksLikeFieldName(key) ? key : "<key>"
    }

    public func shape(of path: [PathStep]) -> String {
        if path.isEmpty { return "$" }
        return path.map { step -> String in
            switch step {
            case .key(let key): return redact(key)
            case .index: return "*"
            }
        }.joined(separator: ".")
    }

    static func looksLikeFieldName(_ key: String) -> Bool {
        let scalars = Array(key.unicodeScalars)
        guard let first = scalars.first, scalars.count <= 40 else { return false }
        func isASCIILetter(_ s: Unicode.Scalar) -> Bool {
            (s >= "a" && s <= "z") || (s >= "A" && s <= "Z")
        }
        guard isASCIILetter(first) else { return false }
        return scalars.allSatisfy { isASCIILetter($0) || ($0 >= "0" && $0 <= "9") || $0 == "_" }
    }
}

/// Why a comparison could not be made because of the candidate (it counts as a
/// candidate failure).
public enum ShadowFailure: String, Sendable, Hashable, Codable {
    case timedOut
    case unrecordedRead
    case writeBudgetExceeded
    /// The candidate's output could not be encoded (e.g. a non-finite Double).
    case encodingFailed
}

/// The only thing about a divergence that leaves the device.
///
/// It names the feature, the candidate revision and a sorted set of
/// `kind@path-shape` entries. It never contains input, output or written values,
/// and path shapes are redacted by `RedactionPolicy`. Its `id` is a stable FNV-1a hash
/// of feature, revision and signature, so the same bug on a million devices collapses
/// to one row, and its value is the same on every launch.
public struct DivergenceFingerprint: Sendable, Hashable, Codable {
    public let feature: String
    public let candidateRevision: String
    /// The stage when it was observed. Informational: not part of `id`, so the same
    /// bug seen in shadow and in canary is one fingerprint.
    public let stage: CutoverStage
    /// Which side ran as the shadow.
    public let shadowSide: Side
    /// Sorted, de-duplicated `kind@path-shape` entries.
    public let signature: [String]
    /// True when the differ hit its divergence cap; the signature is a prefix.
    public let truncated: Bool
    public let id: UInt64

    public init(
        feature: String,
        candidateRevision: String,
        stage: CutoverStage,
        shadowSide: Side,
        signature: [String],
        truncated: Bool
    ) {
        let sorted = Array(Set(signature)).sorted()
        self.feature = feature
        self.candidateRevision = candidateRevision
        self.stage = stage
        self.shadowSide = shadowSide
        self.signature = sorted
        self.truncated = truncated
        self.id = StableHash.fnv1a64(
            ([feature, candidateRevision] + sorted + [truncated ? "truncated" : "complete"]).joined(separator: "\u{1F}")
        )
    }

    /// Builds a fingerprint from a diff, redacting every path.
    public init(
        feature: String,
        candidateRevision: String,
        stage: CutoverStage,
        shadowSide: Side,
        diff: DiffResult,
        redaction: RedactionPolicy
    ) {
        self.init(
            feature: feature,
            candidateRevision: candidateRevision,
            stage: stage,
            shadowSide: shadowSide,
            signature: diff.divergences.map { "\($0.kind.rawValue)@\(redaction.shape(of: $0.path))" },
            truncated: diff.truncated
        )
    }

    /// A fingerprint for a shadow run that failed before it could be compared.
    public init(feature: String, candidateRevision: String, stage: CutoverStage, shadowSide: Side, failure: ShadowFailure) {
        self.init(
            feature: feature,
            candidateRevision: candidateRevision,
            stage: stage,
            shadowSide: shadowSide,
            signature: ["shadowFailed@\(failure.rawValue)"],
            truncated: false
        )
    }
}
