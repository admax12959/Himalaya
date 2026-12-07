import Foundation
import HimalayaCore
import HimalayaInfra

// MARK: - Launch Arguments Sheet Domain & Pure Validation Models

internal enum LaunchParametersTab: String, CaseIterable, Sendable, Equatable, Hashable, Identifiable {
    case routing
    case runtime
    case effectiveCommands

    var id: String { rawValue }
}

internal enum RoutingStrategyPreset: String, Sendable, Equatable {
    case lanDirect
    case proxyManaged

    static let proxyManagedNoProxy = "localhost,127.0.0.1,::1"
    static let lanDirectNormalizedRules: [String] = NoProxyMatcher(raw: ProxyConfig.defaultNoProxy)
        .rules
        .map { $0.lowercased() }
    static let proxyManagedNormalizedRules: [String] = NoProxyMatcher(raw: proxyManagedNoProxy)
        .rules
        .map { $0.lowercased() }

    var rawNoProxy: String {
        switch self {
        case .lanDirect: ProxyConfig.defaultNoProxy
        case .proxyManaged: Self.proxyManagedNoProxy
        }
    }

    static func detect(from rules: [String]) -> RoutingStrategyPreset? {
        let matches: ([String]) -> Bool = { expected in
            rules.count == expected.count
                && zip(rules, expected).allSatisfy { $0.lowercased() == $1 }
        }
        if matches(lanDirectNormalizedRules) { return .lanDirect }
        if matches(proxyManagedNormalizedRules) { return .proxyManaged }
        return nil
    }
}

internal struct LaunchParametersDraft: Equatable, Sendable {
    var selectedSourceAppPath: String?
    var blockUDP: Bool
    var noProxy: String
    var customAgyPath: String
    var agyTerminalApp: AgyTerminalPreference
    var customAppArguments: [String]
    var customEnvironment: [String: String]
    var customAgyArgumentsText: String

    static var defaults: LaunchParametersDraft {
        LaunchParametersDraft(
            selectedSourceAppPath: nil,
            blockUDP: true,
            noProxy: ProxyConfig.defaultNoProxy,
            customAgyPath: "",
            agyTerminalApp: .systemDefault,
            customAppArguments: [],
            customEnvironment: [:],
            customAgyArgumentsText: ""
        )
    }

    func parsedCLIArguments() -> [String] {
        Self.splitCLIArguments(customAgyArgumentsText)
    }

    func toLaunchOverrides() -> AntigravityLaunchOverrides {
        AntigravityLaunchOverrides(
            customAppArguments: customAppArguments,
            customEnvironment: customEnvironment,
            customAgyPath: customAgyPath.trimmingCharacters(in: .whitespacesAndNewlines),
            agyTerminalApp: agyTerminalApp,
            customAgyArguments: parsedCLIArguments()
        )
    }

    func materializedConfig(base: ProxyConfig) -> ProxyConfig {
        var copy = base
        copy.selectedSourceAppPath = selectedSourceAppPath
        copy.blockUDP = blockUDP
        copy.noProxy = noProxy.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? ProxyConfig.defaultNoProxy
            : noProxy
        copy.launchOverrides = toLaunchOverrides()
        return copy
    }

    static func splitCLIArguments(_ raw: String) -> [String] {
        var result: [String] = []
        var current = ""
        var quote: Character? = nil

        for ch in raw {
            if let activeQuote = quote {
                if ch == activeQuote {
                    quote = nil
                } else {
                    current.append(ch)
                }
            } else if ch == "\"" || ch == "'" {
                quote = ch
            } else if ch.isWhitespace {
                if !current.isEmpty {
                    result.append(current)
                    current.removeAll(keepingCapacity: true)
                }
            } else {
                current.append(ch)
            }
        }
        if !current.isEmpty {
            result.append(current)
        }
        return result
    }
}

extension LaunchParametersDraft {
    init(from config: ProxyConfig) {
        self.init(
            selectedSourceAppPath: config.selectedSourceAppPath,
            blockUDP: config.blockUDP,
            noProxy: config.noProxy,
            customAgyPath: config.launchOverrides.customAgyPath,
            agyTerminalApp: config.launchOverrides.agyTerminalApp,
            customAppArguments: config.launchOverrides.customAppArguments,
            customEnvironment: config.launchOverrides.customEnvironment,
            customAgyArgumentsText: config.launchOverrides.customAgyArguments.joined(separator: " ")
        )
    }
}

internal struct BypassRuleChipItem: Identifiable, Equatable, Sendable {
    let id: String
    let rule: String
    let isLoopback: Bool
}

internal struct CustomEnvEntry: Identifiable, Equatable, Sendable {
    let key: String
    let value: String
    var id: String { key }
}

internal struct CustomFlagChipItem: Identifiable, Equatable, Sendable {
    let flag: String
    var id: String { flag }
}

internal struct RouteSampleItem: Identifiable, Equatable, Sendable {
    let host: String
    var id: String { host }
}

internal enum RouteVerdictTone: Equatable, Sendable {
    case neutral
    case direct
    case warning
    case proxied
}

internal struct RouteWhisperPresentation: Equatable, Sendable {
    let tone: RouteVerdictTone
    let text: String
}

internal struct LaunchOverrideIssueSummary: Equatable, Sendable {
    let cliPath: AntigravityLaunchOverrideValidationError?
    let appFlag: AntigravityLaunchOverrideValidationError?
    let cliArg: AntigravityLaunchOverrideValidationError?
    let env: AntigravityLaunchOverrideValidationError?

    var hasAdvancedError: Bool {
        appFlag != nil || cliArg != nil || env != nil
    }

    init(issues: [AntigravityLaunchOverrideValidationError]) {
        var cliPath: AntigravityLaunchOverrideValidationError?
        var appFlag: AntigravityLaunchOverrideValidationError?
        var cliArg: AntigravityLaunchOverrideValidationError?
        var env: AntigravityLaunchOverrideValidationError?

        for issue in issues {
            switch issue {
            case .invalidCustomAgyPath:
                cliPath = cliPath ?? issue
            case .protectedAppFlag, .invalidAppArgument:
                appFlag = appFlag ?? issue
            case .invalidAgyArgument:
                cliArg = cliArg ?? issue
            case .protectedEnvironmentKey, .invalidEnvironmentKey, .invalidEnvironmentValue:
                env = env ?? issue
            case .protectedNoProxyHost:
                break
            }
        }
        self.cliPath = cliPath
        self.appFlag = appFlag
        self.cliArg = cliArg
        self.env = env
    }
}

internal enum NoProxyRuleValidator {
    static let loopbackTokens: Set<String> = [
        "localhost",
        "127.0.0.1",
        "::1",
        "[::1]",
        "[::1]/128",
        "127.0.0.0/8"
    ]

    static let forbiddenCatchAllRules: Set<String> = [
        "*",
        "?",
        "0.0.0.0/0",
        "::/0",
        "[::]/0",
        "*.google",
        ".google",
        "google"
    ]

    /// Pure O(n) syntax & catch-all check for a single trimmed `NO_PROXY` token.
    static func validateSingleTokenSyntax(_ token: String, l10n: L10n) -> String? {
        guard !token.isEmpty else { return nil }
        if token.unicodeScalars.contains(where: {
            $0.properties.isWhitespace || $0 == "," || $0 == ";" || $0.value < 0x20 || $0.value == 0x7F
        }) {
            return l10n.agParamsRuleInvalidChars(token)
        }
        let lower = token.lowercased()
        let nonWildcardBody = lower.filter { $0 != "*" && $0 != "?" && $0 != "." }
        if forbiddenCatchAllRules.contains(lower)
            || lower.contains("?")
            || nonWildcardBody.isEmpty
            || lower.hasSuffix("/0")
        {
            return l10n.agParamsRuleWildcardBlocked(token)
        }
        return nil
    }

    /// Validates an entire raw comma/semicolon-separated `NO_PROXY` string in a single linear pass.
    static func validateRawSyntax(_ raw: String, l10n: L10n) -> String? {
        if raw.unicodeScalars.contains(where: { ($0.value < 0x20 && $0 != "\t") || $0.value == 0x7F }) {
            return l10n.agParamsRuleInvalidChars(raw.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        for segment in raw.split(whereSeparator: { $0 == "," || $0 == ";" }) {
            let trimmed = segment.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if let error = validateSingleTokenSyntax(trimmed, l10n: l10n) {
                return error
            }
        }
        return nil
    }

    /// Full fail-closed validation for newly added tokens (syntax + protected Google/Antigravity hosts).
    static func validateAddedTokens(_ tokens: [String], l10n: L10n) -> String? {
        for token in tokens {
            if let syntaxError = validateSingleTokenSyntax(token, l10n: l10n) {
                return syntaxError
            }
        }
        let matcher = NoProxyMatcher(raw: tokens.joined(separator: ","))
        if let violation = DirectOriginalEngine.firstProtectedNoProxyViolation(matcher: matcher) {
            return l10n.agParamsOverrideValidationMessage(.protectedNoProxyHost(violation))
        }
        return nil
    }

    static func deduplicatedTokens(from rules: [String]) -> [String] {
        var result: [String] = []
        result.reserveCapacity(rules.count)
        var seenLower = Set<String>()
        for token in rules where seenLower.insert(token.lowercased()).inserted {
            result.append(token)
        }
        return result
    }
}

/// Immutable pre-compiled `NO_PROXY` snapshot built ONCE per `draft.noProxy` mutation
/// so unrelated UI updates never reconstruct `NoProxyMatcher` or re-expand CIDR exclude lists.
internal struct NoProxyCompiledState: Equatable, Sendable {
    let rawNoProxy: String
    let isRawEmpty: Bool
    let matcher: NoProxyMatcher
    let chipItems: [BypassRuleChipItem]
    let activePreset: RoutingStrategyPreset?
    let excludeCount: Int
    let syntaxError: String?
    let protectedViolation: String?

    var hasBlockingError: Bool {
        syntaxError != nil || protectedViolation != nil
    }

    func errorMessage(l10n: L10n) -> String? {
        if let syntaxError { return syntaxError }
        if let protectedViolation {
            return l10n.agParamsOverrideValidationMessage(.protectedNoProxyHost(protectedViolation))
        }
        return nil
    }

    static func compile(raw: String, proxyHost: String, l10n: L10n) -> NoProxyCompiledState {
        let isRawEmpty = raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let effectiveRaw = isRawEmpty ? ProxyConfig.defaultNoProxy : raw
        let matcher = NoProxyMatcher(raw: effectiveRaw)
        let displayRules: [String] = isRawEmpty ? [] : matcher.rules
        var occurrenceByLowerRule: [String: Int] = [:]
        occurrenceByLowerRule.reserveCapacity(displayRules.count)
        let chipItems: [BypassRuleChipItem] = displayRules.map { rule in
            let lower = rule.lowercased()
            let occurrence = occurrenceByLowerRule[lower, default: 0]
            occurrenceByLowerRule[lower] = occurrence + 1
            return BypassRuleChipItem(
                id: "\(lower)#\(occurrence)",
                rule: rule,
                isLoopback: NoProxyRuleValidator.loopbackTokens.contains(lower)
            )
        }

        return NoProxyCompiledState(
            rawNoProxy: raw,
            isRawEmpty: isRawEmpty,
            matcher: matcher,
            chipItems: chipItems,
            activePreset: RoutingStrategyPreset.detect(from: displayRules),
            excludeCount: matcher.hostResolverExcludePatterns(proxyHost: proxyHost).count,
            syntaxError: NoProxyRuleValidator.validateRawSyntax(raw, l10n: l10n),
            protectedViolation: DirectOriginalEngine.firstProtectedNoProxyViolation(matcher: matcher)
        )
    }
}

// MARK: - Effective Command Preview Builder

internal struct EffectiveCommandPayload: Equatable, Sendable {
    let appCommand: String
    let cliCommand: String
}

internal enum EffectiveCommandPreviewState: Equatable, Sendable {
    case ready(EffectiveCommandPayload)
    case failed(String)
}

internal enum EffectiveCommandPreviewBuilder {
    static func build(
        for config: ProxyConfig,
        execPath: String,
        discoveredAgyCLIPath: String?,
        l10n: L10n
    ) -> EffectiveCommandPreviewState {
        do {
            let params = try DirectOriginalEngine.buildLaunchParameters(config: config)
            let quotedExec = AgyCLILauncher.shellQuote(execPath)
            let quotedArgs = params.arguments.map(AgyCLILauncher.shellQuote)
            let argvText = ([quotedExec] + quotedArgs).joined(separator: " \\\n  ")

            let sortedEnv = params.environment.sorted { lhs, rhs in
                let ci = lhs.key.localizedCaseInsensitiveCompare(rhs.key)
                return ci != .orderedSame ? (ci == .orderedAscending) : (lhs.key < rhs.key)
            }
            let envLines = sortedEnv.map { "\($0.key)=\(AgyCLILauncher.shellQuote($0.value))" }
            let unsetKeys: [String] = switch config.routingMode {
            case .direct:
                DirectOriginalEngine.managedProxyEnvironmentKeys
            case .externalProxy:
                config.supportsHTTPProxy ? [] : DirectOriginalEngine.httpOnlyProxyEnvironmentKeys
            }
            let envPrefixItems = unsetKeys.map { "-u \($0)" } + envLines
            let appCommand: String = envPrefixItems.isEmpty
                ? argvText
                : "env \\\n  \(envPrefixItems.joined(separator: " \\\n  ")) \\\n  \(argvText)"

            let cliExec = (try? AgyCLILauncher.resolveEffectiveExecutablePath(
                discoveredPath: discoveredAgyCLIPath,
                config: config
            )) ?? "agy"
            let agyPlan = try AgyCLILauncher.buildLaunchPlan(executablePath: cliExec, config: config)

            return .ready(EffectiveCommandPayload(appCommand: appCommand, cliCommand: agyPlan.shellCommand))
        } catch let overrideError as AntigravityLaunchOverrideValidationError {
            return .failed(l10n.agParamsOverrideValidationMessage(overrideError))
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    nonisolated static func resolveExecutablePathOffMain(for appPath: String) -> String {
        let appURL = URL(fileURLWithPath: appPath, isDirectory: true)
        if let execURL = Bundle(url: appURL)?.executableURL {
            return execURL.standardizedFileURL.path
        }
        return "\(appPath)/Contents/MacOS/Antigravity"
    }
}
