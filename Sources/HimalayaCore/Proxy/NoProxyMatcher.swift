import Foundation
import Darwin

/// Deterministic routing & Chromium `--host-resolver-rules` evaluation verdict for a single host.
public struct NoProxyRouteVerdict: Sendable, Equatable, Hashable {
    public let normalizedHost: String
    public let matchedBypassRule: String?
    public let matchedResolverExcludePattern: String?

    public var isDirect: Bool {
        matchedBypassRule != nil
    }

    public init(
        normalizedHost: String,
        matchedBypassRule: String?,
        matchedResolverExcludePattern: String?
    ) {
        self.normalizedHost = normalizedHost
        self.matchedBypassRule = matchedBypassRule
        self.matchedResolverExcludePattern = matchedResolverExcludePattern
    }
}

public struct NoProxyMatcher: Sendable, Equatable {
    public let rules: [String]

    /// Maximum number of exact entries emitted when expanding a single non-octet-aligned IPv4 CIDR.
    private static let maxNonAlignedCIDRExpansion = 32
    /// Hard upper bound on total `EXCLUDE` patterns emitted for Chromium `--host-resolver-rules`
    /// so pathological/huge `NO_PROXY` strings cannot exhaust memory, freeze Chromium startup,
    /// or exceed macOS `execve` `ARG_MAX`.
    public static let maxHostResolverExcludePatterns = 256

    private struct IPv6Address128: Sendable, Equatable {
        let hi: UInt64
        let lo: UInt64

        @inline(__always)
        var ipv4Mapped: UInt32? {
            guard hi == 0, (lo >> 32) == 0x0000_FFFF else { return nil }
            return UInt32(truncatingIfNeeded: lo)
        }
    }

    private struct CompiledIPv4CIDR: Sendable {
        let ruleIndex: Int
        let network: UInt32
        let mask: UInt32

        @inline(__always)
        func matches(_ ip: UInt32) -> Bool {
            (ip & mask) == network
        }
    }

    private struct CompiledIPv6CIDR: Sendable {
        let ruleIndex: Int
        let netHi: UInt64
        let netLo: UInt64
        let maskHi: UInt64
        let maskLo: UInt64

        @inline(__always)
        func matches(_ ip: IPv6Address128) -> Bool {
            ((ip.hi & maskHi) == netHi) && ((ip.lo & maskLo) == netLo)
        }
    }

    private struct CompiledHostSuffix: Sendable {
        let ruleIndex: Int
        let lowerSuffix: String

        @inline(__always)
        func matches(normalizedHost: String) -> Bool {
            let hostBytes = normalizedHost.utf8
            let suffixBytes = lowerSuffix.utf8
            let hCount = hostBytes.count
            let sCount = suffixBytes.count
            if hCount == sCount {
                return normalizedHost == lowerSuffix
            }
            guard hCount > sCount else { return false }
            let dotPos = hostBytes.index(hostBytes.endIndex, offsetBy: -(sCount + 1))
            guard hostBytes[dotPos] == 0x2E else { return false } // '.'
            var hi = hostBytes.index(after: dotPos)
            var si = suffixBytes.startIndex
            while si < suffixBytes.endIndex {
                if hostBytes[hi] != suffixBytes[si] { return false }
                hostBytes.formIndex(after: &hi)
                suffixBytes.formIndex(after: &si)
            }
            return true
        }
    }

    private struct CompiledHostGlob: Sendable {
        let ruleIndex: Int
        let lowerPattern: String

        @inline(__always)
        func matches(normalizedHost: String) -> Bool {
            NoProxyMatcher.matchesHostResolverPattern(lowerPattern, host: normalizedHost)
        }
    }

    private let compiledIPv4: [CompiledIPv4CIDR]
    private let compiledIPv6: [CompiledIPv6CIDR]
    private let compiledHosts: [CompiledHostSuffix]
    private let compiledHostGlobs: [CompiledHostGlob]
    private let wildcardAllRuleIndex: Int?
    /// First catch-all `/0` IPv4 or IPv6 CIDR rule (including non-zero-host forms like `192.0.2.1/0` or `fe80::/0`).
    public let firstCatchAllCIDRRule: String?
    /// First disallowed Chromium glob wildcard rule (`?`, `**`, `*.*`, `*google*`, `*.google.*`, `googleapis.*`, `google?.com`).
    public let firstDisallowedWildcardRule: String?
    /// First malformed rule containing internal whitespace or control characters (e.g. `MAP * 192.0.2.9`, `foo\u{001B}bar`).
    public let firstMalformedRule: String?
    /// True when the raw `NO_PROXY` input contained ASCII control chars (`< 0x20` except `\t`, or `0x7F`) or non-ASCII whitespace.
    public let hasForbiddenControlScalars: Bool
    /// Pre-compiled, sanitized, deduplicated `NO_PROXY`-derived `EXCLUDE` patterns and atomic group sizes.
    private let compiledNoProxyExcludePatterns: [String]
    private let compiledNoProxyExcludeGroupSizes: [UInt8]

    public var hasWildcardAll: Bool {
        wildcardAllRuleIndex != nil
    }

    public var hasCatchAllCIDR: Bool {
        firstCatchAllCIDRRule != nil
    }

    public static func == (lhs: NoProxyMatcher, rhs: NoProxyMatcher) -> Bool {
        lhs.rules == rhs.rules
    }

    public init(raw: String) {
        let rawHasControl = raw.unicodeScalars.contains { scalar in
            (scalar.value < 0x20 && scalar != "\t")
                || scalar.value == 0x7F
                || (scalar.properties.isWhitespace && scalar != " " && scalar != "\t")
        }
        let parsedRules = raw
            .split { $0 == "," || $0 == ";" }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        self.rules = parsedRules

        var v4Rules: [CompiledIPv4CIDR] = []
        var v6Rules: [CompiledIPv6CIDR] = []
        var hostRules: [CompiledHostSuffix] = []
        var globRules: [CompiledHostGlob] = []
        var wildcardIdx: Int?
        var catchAllRule: String?
        var disallowedWildcard: String?
        var malformedRule: String?

        let excludeCap = Self.maxHostResolverExcludePatterns
        var excludePatterns: [String] = []
        excludePatterns.reserveCapacity(min(parsedRules.count * 2, excludeCap))
        var excludeGroupSizes: [UInt8] = []
        var seenExcludes = Set<String>(minimumCapacity: min(parsedRules.count * 2, excludeCap))

        for (index, rule) in parsedRules.enumerated() {
            if rule == "*" || rule.unicodeScalars.allSatisfy({ $0 == "*" }) {
                if wildcardIdx == nil {
                    wildcardIdx = index
                }
                if disallowedWildcard == nil && rule != "*" {
                    disallowedWildcard = rule
                }
                continue
            }

            guard !Self.containsForbiddenRuleScalars(rule) else {
                if malformedRule == nil {
                    malformedRule = rule
                }
                continue
            }

            if let v4 = Self.compileIPv4Rule(rule, ruleIndex: index) {
                v4Rules.append(v4)
                if v4.mask == 0 && catchAllRule == nil {
                    catchAllRule = rule
                }
            } else if let v6 = Self.compileIPv6Rule(rule, ruleIndex: index) {
                v6Rules.append(v6)
                if v6.maskHi == 0 && v6.maskLo == 0 && catchAllRule == nil {
                    catchAllRule = rule
                }
            } else if let hostOrGlob = Self.compileHostnameOrGlobRule(rule, ruleIndex: index) {
                switch hostOrGlob {
                case .suffix(let suffixRule):
                    hostRules.append(suffixRule)
                case .glob(let globRule):
                    globRules.append(globRule)
                    if disallowedWildcard == nil {
                        disallowedWildcard = rule
                    }
                }
            }

            if disallowedWildcard == nil && Self.isDisallowedWildcardRule(rule) {
                disallowedWildcard = rule
            }

            if excludePatterns.count < excludeCap {
                let candidates = Self.expandNoProxyRuleToExcludePatterns(rule)
                if !candidates.isEmpty,
                   candidates.allSatisfy({
                       Self.isSafeHostResolverExcludePattern($0) && !Self.matchesProtectedNoProxyHost($0)
                   })
                {
                    var fresh: [String] = []
                    fresh.reserveCapacity(candidates.count)
                    for candidate in candidates where !seenExcludes.contains(candidate) && !fresh.contains(candidate) {
                        fresh.append(candidate)
                    }
                    if !fresh.isEmpty && excludePatterns.count + fresh.count <= excludeCap {
                        for candidate in fresh {
                            seenExcludes.insert(candidate)
                            excludePatterns.append(candidate)
                        }
                        excludeGroupSizes.append(UInt8(fresh.count))
                    }
                }
            }
        }

        self.compiledIPv4 = v4Rules
        self.compiledIPv6 = v6Rules
        self.compiledHosts = hostRules
        self.compiledHostGlobs = globRules
        self.wildcardAllRuleIndex = wildcardIdx
        self.firstCatchAllCIDRRule = catchAllRule
        self.firstDisallowedWildcardRule = disallowedWildcard
        self.firstMalformedRule = malformedRule
        self.hasForbiddenControlScalars = rawHasControl
        self.compiledNoProxyExcludePatterns = excludePatterns
        self.compiledNoProxyExcludeGroupSizes = excludeGroupSizes
    }

    public func matches(host: String) -> Bool {
        guard let normalized = Self.normalizeTargetHost(host) else {
            return false
        }
        return firstMatchingBypassRule(forNormalizedHost: normalized) != nil
    }

    /// Returns all rules in this matcher that match `host`, using pre-compiled tables with zero
    /// per-rule `NoProxyMatcher` reconstructions.
    public func matchingRules(for host: String) -> [String] {
        guard let normalized = Self.normalizeTargetHost(host) else {
            return []
        }

        let directV4 = Self.parseIPv4(normalized)
        let targetV6 = directV4 == nil ? Self.parseIPv6Bits(normalized) : nil
        let targetV4 = directV4 ?? targetV6?.ipv4Mapped

        var matchedIndices: [Int] = []
        if let wildcardIdx = wildcardAllRuleIndex {
            matchedIndices.append(wildcardIdx)
        }
        if let v4 = targetV4 {
            for cidr in compiledIPv4 where cidr.matches(v4) {
                matchedIndices.append(cidr.ruleIndex)
            }
        }
        if let v6 = targetV6 {
            for cidr in compiledIPv6 where cidr.matches(v6) {
                matchedIndices.append(cidr.ruleIndex)
            }
        }
        if targetV4 == nil && targetV6 == nil {
            for hostRule in compiledHosts where hostRule.matches(normalizedHost: normalized) {
                matchedIndices.append(hostRule.ruleIndex)
            }
        }
        for globRule in compiledHostGlobs where globRule.matches(normalizedHost: normalized) {
            matchedIndices.append(globRule.ruleIndex)
        }

        if matchedIndices.count > 1 {
            matchedIndices.sort()
        }
        return matchedIndices.map { rules[$0] }
    }

    /// Evaluates whether `host` matches a `NO_PROXY` bypass rule and whether it is matched by any
    /// generated Chromium `--host-resolver-rules` `EXCLUDE` pattern for `proxyHost`.
    /// Returns `nil` when `host` is empty or cannot be normalized into a host token.
    /// Operates directly over pre-compiled tables with zero per-lookup array allocations.
    public func evaluateRoute(host: String, proxyHost: String) -> NoProxyRouteVerdict? {
        guard let normalized = Self.normalizeTargetHost(host) else {
            return nil
        }
        let matchedBypassRule = firstMatchingBypassRule(forNormalizedHost: normalized)
        let matchedExclude = firstMatchingResolverExcludePattern(
            forNormalizedHost: normalized,
            proxyHost: proxyHost
        )
        return NoProxyRouteVerdict(
            normalizedHost: normalized,
            matchedBypassRule: matchedBypassRule,
            matchedResolverExcludePattern: matchedExclude
        )
    }

    /// Chromium `base::MatchPattern`-compatible case-insensitive `*` and `?` glob matcher.
    /// Zero-allocation iterative two-pointer UTF-8 scan: O(m+n) typical, O(m*n) worst-case bounded,
    /// zero recursion backtracking, zero `NSRegularExpression`, immune to `***a***b***` star-bombs.
    public static func matchesHostResolverPattern(_ pattern: String, host: String) -> Bool {
        let p = pattern.utf8
        let s = host.utf8
        var pi = p.startIndex
        let pEnd = p.endIndex
        var si = s.startIndex
        let sEnd = s.endIndex
        guard pi < pEnd, si < sEnd else { return false }

        var starPatternNext: String.UTF8View.Index?
        var starHostIndex = si

        while si < sEnd {
            if pi < pEnd {
                let pb = p[pi]
                if pb == 0x2A { // '*'
                    repeat {
                        p.formIndex(after: &pi)
                    } while pi < pEnd && p[pi] == 0x2A
                    if pi == pEnd {
                        return true
                    }
                    starPatternNext = pi
                    starHostIndex = si
                    continue
                }
                if pb == 0x3F { // '?'
                    p.formIndex(after: &pi)
                    s.formIndex(after: &si)
                    while si < sEnd && (s[si] & 0xC0) == 0x80 {
                        s.formIndex(after: &si)
                    }
                    continue
                }
                if asciiLower(pb) == asciiLower(s[si]) {
                    p.formIndex(after: &pi)
                    s.formIndex(after: &si)
                    continue
                }
            }

            if let nextPattern = starPatternNext {
                s.formIndex(after: &starHostIndex)
                while starHostIndex < sEnd && (s[starHostIndex] & 0xC0) == 0x80 {
                    s.formIndex(after: &starHostIndex)
                }
                si = starHostIndex
                pi = nextPattern
            } else {
                return false
            }
        }

        while pi < pEnd && p[pi] == 0x2A {
            p.formIndex(after: &pi)
        }
        return pi == pEnd
    }

    @inline(__always)
    private static func asciiLower(_ byte: UInt8) -> UInt8 {
        (byte >= 0x41 && byte <= 0x5A) ? (byte | 0x20) : byte
    }

    /// Converts `proxyHost` and this matcher's pre-compiled `NO_PROXY` rules into sanitized,
    /// deduplicated, deterministic Chromium `HostMappingRules` `EXCLUDE` patterns
    /// (bounded by `maxHostResolverExcludePatterns`).
    public func hostResolverExcludePatterns(proxyHost: String) -> [String] {
        let cap = Self.maxHostResolverExcludePatterns
        let proxyPair = Self.resolveProxyHostPatterns(proxyHost)
        let proxyPrimary = proxyPair?.primary
        let proxySecondary = proxyPair?.secondary

        var result: [String] = []
        result.reserveCapacity(min(compiledNoProxyExcludePatterns.count + 2, cap))

        if let proxyPrimary {
            result.append(proxyPrimary)
        }
        if let proxySecondary, proxySecondary != proxyPrimary, result.count < cap {
            result.append(proxySecondary)
        }

        // Admit pre-compiled rule groups atomically while skipping any pattern already emitted for proxyHost.
        var offset = 0
        for groupSizeU8 in compiledNoProxyExcludeGroupSizes {
            let groupSize = Int(groupSizeU8)
            let end = offset + groupSize
            defer { offset = end }

            var needed = 0
            for idx in offset..<end {
                let pat = compiledNoProxyExcludePatterns[idx]
                if pat != proxyPrimary && pat != proxySecondary {
                    needed += 1
                }
            }
            guard needed > 0 else { continue }
            guard result.count + needed <= cap else { continue }
            for idx in offset..<end {
                let pat = compiledNoProxyExcludePatterns[idx]
                if pat != proxyPrimary && pat != proxySecondary {
                    result.append(pat)
                }
            }
            if result.count >= cap {
                break
            }
        }

        return result
    }

    public static func hostResolverExcludePatterns(proxyHost: String, noProxy: String) -> [String] {
        NoProxyMatcher(raw: noProxy).hostResolverExcludePatterns(proxyHost: proxyHost)
    }

    private func firstMatchingResolverExcludePattern(
        forNormalizedHost normalized: String,
        proxyHost: String
    ) -> String? {
        let cap = Self.maxHostResolverExcludePatterns
        let proxyPair = Self.resolveProxyHostPatterns(proxyHost)
        let proxyPrimary = proxyPair?.primary
        let proxySecondary = proxyPair?.secondary

        var emittedCount = 0
        if let proxyPrimary {
            emittedCount += 1
            if Self.matchesHostResolverPattern(proxyPrimary, host: normalized) {
                return proxyPrimary
            }
        }
        if let proxySecondary, proxySecondary != proxyPrimary, emittedCount < cap {
            emittedCount += 1
            if Self.matchesHostResolverPattern(proxySecondary, host: normalized) {
                return proxySecondary
            }
        }

        var offset = 0
        for groupSizeU8 in compiledNoProxyExcludeGroupSizes {
            let groupSize = Int(groupSizeU8)
            let end = offset + groupSize
            defer { offset = end }

            var needed = 0
            for idx in offset..<end {
                let pat = compiledNoProxyExcludePatterns[idx]
                if pat != proxyPrimary && pat != proxySecondary {
                    needed += 1
                }
            }
            guard needed > 0 else { continue }
            guard emittedCount + needed <= cap else { continue }
            for idx in offset..<end {
                let pat = compiledNoProxyExcludePatterns[idx]
                if pat != proxyPrimary && pat != proxySecondary {
                    emittedCount += 1
                    if Self.matchesHostResolverPattern(pat, host: normalized) {
                        return pat
                    }
                }
            }
            if emittedCount >= cap {
                break
            }
        }

        return nil
    }

    private func firstMatchingBypassRule(forNormalizedHost normalized: String) -> String? {
        let directV4 = Self.parseIPv4(normalized)
        let targetV6 = directV4 == nil ? Self.parseIPv6Bits(normalized) : nil
        let targetV4 = directV4 ?? targetV6?.ipv4Mapped

        var bestIndex = wildcardAllRuleIndex ?? Int.max

        if let v4 = targetV4 {
            for cidr in compiledIPv4 {
                if cidr.ruleIndex >= bestIndex { break }
                if cidr.matches(v4) {
                    bestIndex = cidr.ruleIndex
                    break
                }
            }
        }
        if let v6 = targetV6 {
            for cidr in compiledIPv6 {
                if cidr.ruleIndex >= bestIndex { break }
                if cidr.matches(v6) {
                    bestIndex = cidr.ruleIndex
                    break
                }
            }
        }
        if targetV4 == nil && targetV6 == nil {
            for hostRule in compiledHosts {
                if hostRule.ruleIndex >= bestIndex { break }
                if hostRule.matches(normalizedHost: normalized) {
                    bestIndex = hostRule.ruleIndex
                    break
                }
            }
        }
        for globRule in compiledHostGlobs {
            if globRule.ruleIndex >= bestIndex { break }
            if globRule.matches(normalizedHost: normalized) {
                bestIndex = globRule.ruleIndex
                break
            }
        }

        if bestIndex < rules.count {
            return rules[bestIndex]
        }
        if normalized == "localhost" {
            return "localhost"
        }
        return nil
    }

    private static func normalizeTargetHost(_ rawHost: String) -> String? {
        let utf8 = rawHost.utf8
        guard !utf8.isEmpty else { return nil }

        // Zero-allocation fast path for already-normalized lowercase ASCII hostnames & IPv4 literals.
        var needsSlowPath = false
        var lastByte: UInt8 = 0
        for b in utf8 {
            lastByte = b
            if (b >= 0x61 && b <= 0x7A) // 'a'...'z'
                || (b >= 0x30 && b <= 0x39) // '0'...'9'
                || b == 0x2E // '.'
                || b == 0x2D // '-'
                || b == 0x5F // '_'
            {
                continue
            }
            needsSlowPath = true
            break
        }
        if !needsSlowPath && lastByte != 0x2E {
            return rawHost
        }

        let trimmed = rawHost.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !containsForbiddenControlOrWhitespace(trimmed) else {
            return nil
        }

        var candidate = trimmed
        if candidate.contains("://") {
            guard let url = URL(string: candidate), let extracted = url.host, !extracted.isEmpty else {
                return nil
            }
            candidate = extracted
        } else if candidate.hasPrefix("[") {
            guard let closeIdx = candidate.firstIndex(of: "]") else {
                return nil
            }
            let inner = String(candidate[candidate.index(after: candidate.startIndex)..<closeIdx])
            let after = candidate[candidate.index(after: closeIdx)...]
            if after.isEmpty {
                candidate = inner
            } else if after.hasPrefix(":"), isValidPortDigits(after.dropFirst()) {
                candidate = inner
            } else {
                return nil
            }
        } else if !candidate.contains("/") {
            if let colon = candidate.firstIndex(of: ":"), candidate.lastIndex(of: ":") == colon {
                let portSlice = candidate[candidate.index(after: colon)...]
                if isValidPortDigits(portSlice) {
                    candidate = String(candidate[..<colon])
                }
            }
        }

        candidate = candidate.lowercased()
        if candidate.hasPrefix("[") && candidate.hasSuffix("]") && candidate.count > 2 {
            candidate = String(candidate.dropFirst().dropLast())
        }
        if candidate.hasSuffix(".") && candidate.count > 1 {
            candidate.removeLast()
        }
        guard !candidate.isEmpty, !containsForbiddenControlOrWhitespace(candidate) else {
            return nil
        }
        return candidate
    }

    private static func resolveProxyHostPatterns(_ rawProxyHost: String) -> (primary: String, secondary: String?)? {
        // Fast path for clean IPv4 loopback / numeric proxy hosts (zero intermediate allocations)
        if let v4 = parseIPv4(rawProxyHost) {
            let formatted = formatIPv4(v4)
            return isSafeHostResolverExcludePattern(formatted) ? (formatted, nil) : nil
        }

        let trimmed = rawProxyHost.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !containsForbiddenRuleScalars(trimmed) else {
            return nil
        }

        var normalized = trimmed
        if normalized.hasPrefix("[") && normalized.hasSuffix("]") && normalized.count > 2 {
            normalized = String(normalized.dropFirst().dropLast())
        }
        normalized = normalized.lowercased()
        if normalized.hasSuffix(".") && normalized.count > 1 {
            normalized.removeLast()
        }
        guard !normalized.isEmpty,
              !normalized.contains("*"),
              !normalized.contains("?"),
              !normalized.contains("/"),
              !normalized.contains("@"),
              !normalized.contains("\\")
        else {
            return nil
        }

        if let v4 = parseIPv4(normalized) {
            let formatted = formatIPv4(v4)
            return isSafeHostResolverExcludePattern(formatted) ? (formatted, nil) : nil
        }
        if let v6 = parseIPv6(normalized), let canonical = formatIPv6(v6) {
            let bracketed = "[\(canonical)]"
            guard isSafeHostResolverExcludePattern(canonical),
                  isSafeHostResolverExcludePattern(bracketed)
            else {
                return nil
            }
            return (canonical, bracketed)
        }
        if isValidHostnameSuffix(normalized), isSafeHostResolverExcludePattern(normalized) {
            return (normalized, nil)
        }
        return nil
    }

    private static func expandNoProxyRuleToExcludePatterns(_ rawRule: String) -> [String] {
        let trimmed = rawRule.trimmingCharacters(in: .whitespacesAndNewlines)
        // Fail-closed: reject empty tokens and any whitespace/control/directive-delimiter characters
        // BEFORE performing any port or prefix stripping.
        guard !trimmed.isEmpty,
              !containsForbiddenRuleScalars(trimmed),
              !trimmed.contains("@"),
              !trimmed.contains("\\")
        else {
            return []
        }

        // 1. Bracketed IPv6 literal, optional `/prefix`, or `[ipv6]:port`
        if trimmed.hasPrefix("[") {
            return expandIPv6RuleToExcludePatterns(trimmed)
        }

        // 2. CIDR rule (`ip/prefix`) — IPv4 or unbracketed IPv6
        if let slashIdx = trimmed.firstIndex(of: "/") {
            let ipPart = String(trimmed[..<slashIdx])
            let prefixPart = trimmed[trimmed.index(after: slashIdx)...]
            if let v4 = parseIPv4(ipPart) {
                guard let prefix = parseStrictNonNegativeInt(prefixPart, maxDigits: 3), (0...32).contains(prefix) else {
                    return []
                }
                return expandIPv4CIDR(network: v4, prefix: prefix)
            }
            if ipPart.contains(":") {
                return expandIPv6RuleToExcludePatterns(trimmed)
            }
            return []
        }

        // 3. Unbracketed IPv6 literal (contains at least two colons)
        if let firstColon = trimmed.firstIndex(of: ":"),
           let lastColon = trimmed.lastIndex(of: ":"),
           firstColon != lastColon
        {
            return expandIPv6RuleToExcludePatterns(trimmed)
        }

        // 4. Optional `:port` suffix for IPv4 or hostname rules
        var hostPart = trimmed
        if let colon = hostPart.firstIndex(of: ":") {
            let portSlice = hostPart[hostPart.index(after: colon)...]
            guard isValidPortDigits(portSlice) else {
                return []
            }
            hostPart = String(hostPart[..<colon])
        }

        let lower = hostPart.lowercased()
        guard !lower.isEmpty else { return [] }

        // 5. Exact IPv4 literal
        if let v4 = parseIPv4(lower) {
            return [formatIPv4(v4)]
        }

        // 6. Hostname or leading-wildcard/dot suffix rule
        var pattern = lower
        if pattern.hasSuffix(".") && pattern.count > 1 {
            pattern.removeLast()
        }
        guard !pattern.isEmpty else { return [] }

        if pattern.hasPrefix("*.") {
            let suffix = String(pattern.dropFirst(2))
            guard isValidHostnameSuffix(suffix) else { return [] }
            return ["*.\(suffix)"]
        }

        if pattern.hasPrefix(".") {
            let suffix = String(pattern.dropFirst(1))
            guard isValidHostnameSuffix(suffix) else { return [] }
            return [suffix, "*.\(suffix)"]
        }

        // Reject bare `*`, `?`, or arbitrary wildcards anywhere in a hostname token.
        guard isValidHostnameSuffix(pattern) else { return [] }
        if pattern == "localhost" {
            return ["localhost"]
        }
        return [pattern, "*.\(pattern)"]
    }

    private static func expandIPv4CIDR(network: UInt32, prefix: Int) -> [String] {
        guard prefix >= 8, prefix <= 32 else {
            // Never emit catch-all `/0` or super-`/8` (`/1..7`) prefixes.
            return []
        }

        let mask: UInt32 = (prefix == 32) ? UInt32.max : (UInt32.max << UInt32(32 - prefix))
        let masked = network & mask
        let o0 = Int((masked >> 24) & 0xFF)
        let o1 = Int((masked >> 16) & 0xFF)
        let o2 = Int((masked >> 8) & 0xFF)
        let o3 = Int(masked & 0xFF)

        switch prefix {
        case 32:
            return ["\(o0).\(o1).\(o2).\(o3)"]
        case 24:
            return ["\(o0).\(o1).\(o2).*"]
        case 16:
            return ["\(o0).\(o1).*"]
        case 8:
            return ["\(o0).*"]
        case 25...31:
            let count = 1 << (32 - prefix)
            guard count <= maxNonAlignedCIDRExpansion else { return [] }
            return (0..<count).map { "\(o0).\(o1).\(o2).\(o3 + $0)" }
        case 17...23:
            let count = 1 << (24 - prefix)
            guard count <= maxNonAlignedCIDRExpansion else { return [] }
            return (0..<count).map { "\(o0).\(o1).\(o2 + $0).*" }
        case 9...15:
            let count = 1 << (16 - prefix)
            guard count <= maxNonAlignedCIDRExpansion else { return [] }
            return (0..<count).map { "\(o0).\(o1 + $0).*" }
        default:
            return []
        }
    }

    private static func expandIPv6RuleToExcludePatterns(_ rule: String) -> [String] {
        let ipPart: String
        let prefix: Int

        if rule.hasPrefix("[") {
            guard let closeIdx = rule.firstIndex(of: "]") else { return [] }
            ipPart = String(rule[rule.index(after: rule.startIndex)..<closeIdx])
            let after = rule[rule.index(after: closeIdx)...]
            if after.isEmpty {
                prefix = 128
            } else if after.hasPrefix("/") {
                guard let parsed = parseStrictNonNegativeInt(after.dropFirst(), maxDigits: 3), (0...128).contains(parsed) else {
                    return []
                }
                prefix = parsed
            } else if after.hasPrefix(":"), isValidPortDigits(after.dropFirst()) {
                prefix = 128
            } else {
                return []
            }
        } else if let slashIdx = rule.firstIndex(of: "/") {
            ipPart = String(rule[..<slashIdx])
            guard let parsed = parseStrictNonNegativeInt(rule[rule.index(after: slashIdx)...], maxDigits: 3),
                  (0...128).contains(parsed)
            else {
                return []
            }
            prefix = parsed
        } else {
            ipPart = rule
            prefix = 128
        }

        // Only exact `/128` IPv6 literals are safely representable in Chromium `HostMappingRules`
        // without risking over-broad glob patterns that could match hostnames.
        guard prefix == 128,
              let bytes = parseIPv6(ipPart),
              let canonical = formatIPv6(bytes)
        else {
            return []
        }
        return [canonical, "[\(canonical)]"]
    }

    private static func isSafeHostResolverExcludePattern(_ pattern: String) -> Bool {
        guard !pattern.isEmpty,
              pattern != "*",
              pattern != "?",
              !containsForbiddenRuleScalars(pattern),
              !pattern.contains("/"),
              !pattern.contains("@"),
              !pattern.contains("\\")
        else {
            return false
        }
        // Require at least one ASCII alphanumeric scalar so patterns like `*.*`, `**`, `?.?` are rejected.
        var hasAlphaNum = false
        for byte in pattern.utf8 {
            let isLower = (byte >= 0x61 && byte <= 0x7A)
            let isDigit = (byte >= 0x30 && byte <= 0x39)
            if isLower || isDigit {
                hasAlphaNum = true
                continue
            }
            let isPunct = (byte == 0x2E || byte == 0x2D || byte == 0x5F || byte == 0x3A || byte == 0x5B || byte == 0x5D || byte == 0x2A)
            guard isPunct else { return false }
        }
        return hasAlphaNum
    }

    private static func matchesProtectedNoProxyHost(_ pattern: String) -> Bool {
        for protectedHost in AntigravityLaunchOverrides.protectedNoProxyHosts {
            if matchesHostResolverPattern(pattern, host: protectedHost) {
                return true
            }
            if matchesHostResolverPattern(pattern, host: "www.\(protectedHost)") {
                return true
            }
        }
        return false
    }

    private static func containsForbiddenControlOrWhitespace(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            scalar.properties.isWhitespace || scalar.value < 0x20 || scalar.value == 0x7F
        }
    }

    private static func containsForbiddenRuleScalars(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            scalar.properties.isWhitespace
                || scalar.value < 0x20
                || scalar.value == 0x7F
                || scalar == ","
                || scalar == ";"
        }
    }

    private static func parseStrictNonNegativeInt<S: StringProtocol>(
        _ slice: S,
        maxDigits: Int = 5
    ) -> Int? {
        var value = 0
        var count = 0
        for byte in slice.utf8 {
            guard byte >= 0x30 && byte <= 0x39 else { return nil }
            count += 1
            guard count <= maxDigits else { return nil }
            value = value * 10 + Int(byte - 0x30)
        }
        return count > 0 ? value : nil
    }

    private static func isValidPortDigits<S: StringProtocol>(_ slice: S) -> Bool {
        guard let port = parseStrictNonNegativeInt(slice, maxDigits: 5) else { return false }
        return (1...65535).contains(port)
    }

    private static func isValidHostnameSuffix(_ domain: String) -> Bool {
        let byteCount = domain.utf8.count
        guard byteCount > 0,
              byteCount <= 253,
              !domain.hasPrefix("."),
              !domain.hasSuffix("."),
              !domain.contains("..")
        else {
            return false
        }
        var lastLabelHasLetter = false
        for byte in domain.utf8 {
            if byte == 0x2E { // '.'
                lastLabelHasLetter = false
            } else if byte >= 0x61 && byte <= 0x7A { // 'a'...'z'
                lastLabelHasLetter = true
            } else if (byte >= 0x30 && byte <= 0x39) || byte == 0x2D || byte == 0x5F {
                continue
            } else {
                return false
            }
        }
        // Reject malformed all-numeric IPv4-like strings (e.g. "999.999.999.999"):
        // valid DNS hostnames/TLDs never have an all-numeric final label.
        return lastLabelHasLetter
    }

    private static func formatIPv4(_ ip: UInt32) -> String {
        "\((ip >> 24) & 0xFF).\((ip >> 16) & 0xFF).\((ip >> 8) & 0xFF).\(ip & 0xFF)"
    }

    private static func formatIPv6(_ bytes: [UInt8]) -> String? {
        guard bytes.count == 16 else { return nil }
        var addr = in6_addr()
        withUnsafeMutableBytes(of: &addr) { dst in
            dst.copyBytes(from: bytes)
        }
        var buf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        guard inet_ntop(AF_INET6, &addr, &buf, socklen_t(buf.count)) != nil else {
            return nil
        }
        let length = buf.firstIndex(of: 0) ?? buf.count
        let utf8Bytes = buf.prefix(length).map { UInt8(bitPattern: $0) }
        return String(decoding: utf8Bytes, as: UTF8.self).lowercased()
    }

    private enum CompiledHostOrGlob {
        case suffix(CompiledHostSuffix)
        case glob(CompiledHostGlob)
    }

    private static func compileHostnameOrGlobRule(_ rule: String, ruleIndex: Int) -> CompiledHostOrGlob? {
        guard !rule.hasPrefix("["), !rule.contains("/") else { return nil }
        var pat = rule.lowercased()
        if let colon = pat.firstIndex(of: ":"), pat.lastIndex(of: ":") == colon {
            pat = String(pat[..<colon])
        }
        if pat.hasSuffix(".") && pat.count > 1 {
            pat.removeLast()
        }
        guard !pat.isEmpty else { return nil }

        let hasStar = pat.utf8.contains(0x2A) // '*'
        let hasQuestion = pat.utf8.contains(0x3F) // '?'
        if hasStar || hasQuestion {
            // Only clean leading `*.<literalSuffix>` (no `?`, no additional `*`, at least one alphanumeric)
            // uses the fast literal-suffix path; all other wildcard rules compile as Chromium globs.
            if !hasQuestion, pat.hasPrefix("*.") {
                let suffix = String(pat.dropFirst(2))
                if !suffix.isEmpty,
                   !suffix.utf8.contains(0x2A),
                   isValidHostnameSuffix(suffix)
                {
                    return .suffix(CompiledHostSuffix(ruleIndex: ruleIndex, lowerSuffix: suffix))
                }
            }
            return .glob(CompiledHostGlob(ruleIndex: ruleIndex, lowerPattern: pat))
        }

        if pat.hasPrefix(".") {
            pat = String(pat.dropFirst())
        }
        guard !pat.isEmpty else { return nil }
        return .suffix(CompiledHostSuffix(ruleIndex: ruleIndex, lowerSuffix: pat))
    }

    private static func isDisallowedWildcardRule(_ rule: String) -> Bool {
        let hasStar = rule.utf8.contains(0x2A)
        let hasQuestion = rule.utf8.contains(0x3F)
        guard hasStar || hasQuestion else { return false }
        if hasQuestion { return true }
        var pat = rule.lowercased()
        if !pat.hasPrefix("[") && !pat.contains("/") {
            if let colon = pat.firstIndex(of: ":"), pat.lastIndex(of: ":") == colon {
                pat = String(pat[..<colon])
            }
        }
        if pat.hasSuffix(".") && pat.count > 1 {
            pat.removeLast()
        }
        guard pat.hasPrefix("*.") else { return true }
        let suffix = String(pat.dropFirst(2))
        guard !suffix.utf8.contains(0x2A), isValidHostnameSuffix(suffix) else { return true }
        return false
    }

    private static func compileIPv4Rule(_ rule: String, ruleIndex: Int) -> CompiledIPv4CIDR? {
        let parts = rule.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
        var ipPart = String(parts[0])
        if parts.count == 1, let colon = ipPart.firstIndex(of: ":"), ipPart.lastIndex(of: ":") == colon {
            let portSlice = ipPart[ipPart.index(after: colon)...]
            guard isValidPortDigits(portSlice) else { return nil }
            ipPart = String(ipPart[..<colon])
        }
        guard let net = parseIPv4(ipPart) else { return nil }
        let prefix: Int
        if parts.count == 2 {
            guard let p = parseStrictNonNegativeInt(parts[1], maxDigits: 3), (0...32).contains(p) else { return nil }
            prefix = p
        } else {
            prefix = 32
        }
        let mask: UInt32 = (prefix == 0) ? 0 : (UInt32.max << UInt32(32 - prefix))
        return CompiledIPv4CIDR(ruleIndex: ruleIndex, network: net & mask, mask: mask)
    }

    private static func compileIPv6Rule(_ rule: String, ruleIndex: Int) -> CompiledIPv6CIDR? {
        guard rule.utf8.contains(0x3A) else { return nil }
        let ipPart: String
        var prefixStr: Substring?
        if rule.hasPrefix("[") {
            guard let closeIdx = rule.firstIndex(of: "]") else { return nil }
            ipPart = String(rule[rule.index(after: rule.startIndex)..<closeIdx])
            let after = rule[rule.index(after: closeIdx)...]
            if after.hasPrefix("/") {
                prefixStr = after.dropFirst()
            } else if after.hasPrefix(":"), isValidPortDigits(after.dropFirst()) {
                prefixStr = nil
            } else if !after.isEmpty {
                return nil
            }
        } else if let slashIdx = rule.firstIndex(of: "/") {
            ipPart = String(rule[..<slashIdx])
            prefixStr = rule[rule.index(after: slashIdx)...]
        } else {
            ipPart = rule
        }

        guard let net = parseIPv6Bits(ipPart) else { return nil }
        let prefix: Int
        if let prefixStr {
            guard let p = parseStrictNonNegativeInt(prefixStr, maxDigits: 3), (0...128).contains(p) else { return nil }
            prefix = p
        } else {
            prefix = 128
        }

        let mask = ipv6Mask(prefix: prefix)
        return CompiledIPv6CIDR(
            ruleIndex: ruleIndex,
            netHi: net.hi & mask.hi,
            netLo: net.lo & mask.lo,
            maskHi: mask.hi,
            maskLo: mask.lo
        )
    }

    private static func ipv6Mask(prefix: Int) -> (hi: UInt64, lo: UInt64) {
        if prefix == 0 {
            return (0, 0)
        } else if prefix <= 64 {
            let hiMask: UInt64 = (prefix == 64) ? UInt64.max : (UInt64.max << UInt64(64 - prefix))
            return (hiMask, 0)
        } else {
            let loBits = prefix - 64
            let loMask: UInt64 = (loBits == 64) ? UInt64.max : (UInt64.max << UInt64(64 - loBits))
            return (UInt64.max, loMask)
        }
    }

    private static func parseIPv6Bits(_ s: String) -> IPv6Address128? {
        guard s.utf8.contains(0x3A) else { return nil }
        var addr = in6_addr()
        guard s.withCString({ inet_pton(AF_INET6, $0, &addr) }) == 1 else {
            return nil
        }
        return withUnsafeBytes(of: &addr) { raw in
            var hi: UInt64 = 0
            var lo: UInt64 = 0
            for i in 0..<8 {
                hi = (hi << 8) | UInt64(raw[i])
            }
            for i in 8..<16 {
                lo = (lo << 8) | UInt64(raw[i])
            }
            return IPv6Address128(hi: hi, lo: lo)
        }
    }

    /// Strict zero-allocation RFC decimal IPv4 parser matching Darwin `inet_pton(AF_INET)` semantics
    /// (4 decimal octets `0...255`, rejects leading zeros, signs, whitespace, and trailing garbage).
    public static func parseIPv4(_ s: String) -> UInt32? {
        let bytes = s.utf8
        guard bytes.count >= 7, bytes.count <= 15 else { return nil }
        var result: UInt32 = 0
        var octet: UInt32 = 0
        var digitsInOctet = 0
        var octetCount = 0
        var leadingZero = false

        for b in bytes {
            if b == 0x2E { // '.'
                guard digitsInOctet > 0, octetCount < 3 else { return nil }
                result = (result << 8) | octet
                octet = 0
                digitsInOctet = 0
                leadingZero = false
                octetCount += 1
            } else if b >= 0x30 && b <= 0x39 { // '0'...'9'
                if digitsInOctet == 0 {
                    leadingZero = (b == 0x30)
                } else if leadingZero {
                    return nil
                }
                digitsInOctet += 1
                guard digitsInOctet <= 3 else { return nil }
                octet = octet * 10 + UInt32(b - 0x30)
                guard octet <= 255 else { return nil }
            } else {
                return nil
            }
        }
        guard octetCount == 3, digitsInOctet > 0 else { return nil }
        return (result << 8) | octet
    }

    public static func parseIPv6(_ s: String) -> [UInt8]? {
        guard s.utf8.contains(0x3A) else { return nil }
        var addr = in6_addr()
        guard s.withCString({ inet_pton(AF_INET6, $0, &addr) }) == 1 else {
            return nil
        }
        return withUnsafeBytes(of: &addr) { Array($0) }
    }

    /// Extracts the embedded IPv4 address from an RFC 4291 IPv4-mapped IPv6 address (`::ffff:0:0/96`).
    public static func unwrapIPv4MappedIPv6(_ bytes: [UInt8]) -> UInt32? {
        guard bytes.count == 16 else { return nil }
        for i in 0..<10 {
            if bytes[i] != 0 { return nil }
        }
        guard bytes[10] == 0xFF, bytes[11] == 0xFF else { return nil }
        return (UInt32(bytes[12]) << 24)
            | (UInt32(bytes[13]) << 16)
            | (UInt32(bytes[14]) << 8)
            | UInt32(bytes[15])
    }
}
