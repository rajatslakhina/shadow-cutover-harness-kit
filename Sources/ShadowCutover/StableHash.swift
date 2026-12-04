/// FNV-1a, 64-bit, over UTF-8 bytes.
///
/// Swift's `Hasher` is seeded per process, so a fingerprint or a canary bucket
/// computed with it would change on every launch: the same divergence would upload
/// as a new fingerprint each time, and users would hop in and out of the canary.
/// Everything that must be stable across launches and devices goes through this.
public enum StableHash {
    public static let offsetBasis: UInt64 = 0xcbf2_9ce4_8422_2325
    public static let prime: UInt64 = 0x0000_0100_0000_01b3

    public static func fnv1a64(_ string: String) -> UInt64 {
        var hash = offsetBasis
        for byte in string.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* prime // wrapping multiply is the algorithm, not an overflow bug
        }
        return hash
    }
}

/// Deterministic assignment of a subject (user, device, install) to one of 10,000
/// buckets per feature. Used for canary membership: a user in the canary stays there
/// across launches, so their experience does not flip between implementations.
public enum StableBucket {
    public static let count = 10_000

    public static func bucket(subject: String, salt: String) -> Int {
        // U+001F (unit separator) keeps ("ab", "c") and ("a", "bc") apart.
        let hash = StableHash.fnv1a64(salt + "\u{1F}" + subject)
        // `count` is a non-zero constant and the remainder is < 10,000, so the
        // conversion to Int is exact on 32- and 64-bit platforms.
        return Int(hash % UInt64(count))
    }

    /// True when `bucket` falls inside the first `percent`% of buckets.
    /// `percent` is clamped to 0...100.
    public static func isInside(bucket: Int, percent: Int) -> Bool {
        let clamped = min(max(percent, 0), 100)
        return bucket < clamped * (count / 100)
    }
}

/// Per-request sampling decisions from a seedable SplitMix64 stream.
///
/// Sampling is per request, not per subject: per-subject sampling would compare the
/// same users forever and never see the others' inputs. The seed is injectable so
/// tests and the demo are reproducible.
public struct SplitMix64: Sendable {
    private var state: UInt64

    public init(seed: UInt64) {
        state = seed
    }

    public mutating func next() -> UInt64 {
        state = state &+ 0x9e37_79b9_7f4a_7c15
        var z = state
        z = (z ^ (z >> 30)) &* 0xbf58_476d_1ce4_e5b9
        z = (z ^ (z >> 27)) &* 0x94d0_49bb_1331_11eb
        return z ^ (z >> 31)
    }

    /// A uniform Double in [0, 1).
    public mutating func nextUnit() -> Double {
        Double(next() >> 11) * 0x1p-53
    }
}
