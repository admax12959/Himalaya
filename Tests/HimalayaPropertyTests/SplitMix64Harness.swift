import Foundation

/// Deterministic SplitMix64 PRNG with automatic counterexample shrinking for Property-Based Testing.
public struct SplitMix64: RandomNumberGenerator, Sendable {
    private var state: UInt64

    public init(seed: UInt64) {
        self.state = seed
    }

    public mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    public mutating func nextInt(in range: ClosedRange<Int>) -> Int {
        let span = UInt64(range.upperBound - range.lowerBound) + 1
        return range.lowerBound + Int(next() % span)
    }

    public mutating func nextBool() -> Bool {
        (next() & 1) == 1
    }

    public mutating func pick<T>(from array: [T]) -> T {
        let idx = Int(next() % UInt64(array.count))
        return array[idx]
    }

    public mutating func alphaNumString(length: Int) -> String {
        let chars = Array("abcdefghijklmnopqrstuvwxyz0123456789")
        return String((0..<length).map { _ in pick(from: chars) })
    }

    public mutating func hexString(bytes count: Int) -> String {
        let hex = Array("0123456789abcdef")
        return String((0..<(count * 2)).map { _ in pick(from: hex) })
    }

    public mutating func randomBytes(count: Int) -> [UInt8] {
        (0..<count).map { _ in UInt8(next() & 0xFF) }
    }
}

public enum PropertyShrinking {
    /// Repeatedly shrinks a failing integer counterexample toward 0.
    public static func shrinkInt(_ failing: Int, fails: (Int) -> Bool) -> Int {
        var current = failing
        var step = abs(current) / 2
        while step > 0 {
            let candidate = current > 0 ? current - step : current + step
            if fails(candidate) {
                current = candidate
            }
            step /= 2
        }
        return current
    }

    /// Repeatedly shrinks a failing string counterexample toward shorter prefixes.
    public static func shrinkString(_ failing: String, fails: (String) -> Bool) -> String {
        var current = failing
        while current.count > 1 {
            let half = String(current.prefix(current.count / 2))
            if fails(half) {
                current = half
            } else {
                let dropLast = String(current.dropLast())
                if fails(dropLast) {
                    current = dropLast
                } else {
                    break
                }
            }
        }
        return current
    }
}
