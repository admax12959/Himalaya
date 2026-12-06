import AppKit
import HimalayaCore
import HimalayaDesign
import HimalayaInfra
import SwiftUI

private enum LaunchParametersTab: String, CaseIterable, Sendable, Equatable, Hashable, Identifiable {
    case routing
    case runtime
    case effectiveCommands

    var id: String { rawValue }
}

private enum RoutingStrategyPreset: String, Sendable, Equatable {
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
        case .lanDirect:
            return ProxyConfig.defaultNoProxy
        case .proxyManaged:
            return Self.proxyManagedNoProxy
        }
    }

    static func detect(from rules: [String]) -> RoutingStrategyPreset? {
        if rules.count == lanDirectNormalizedRules.count,
           zip(rules, lanDirectNormalizedRules).allSatisfy({ $0.lowercased() == $1 })
        {
            return .lanDirect
        }
        if rules.count == proxyManagedNormalizedRules.count,
           zip(rules, proxyManagedNormalizedRules).allSatisfy({ $0.lowercased() == $1 })
        {
            return .proxyManaged
        }
        return nil
    }
}

private struct LaunchParametersDraft: Equatable, Sendable {
    var selectedSourceAppPath: String?
    var blockUDP: Bool
    var noProxy: String
    var customAgyPath: String
    var agyTerminalApp: AgyTerminalPreference
    var customAppArguments: [String]
    var customEnvironment: [String: String]
    var customAgyArgumentsText: String

    init(from config: ProxyConfig) {
        self.selectedSourceAppPath = config.selectedSourceAppPath
        self.blockUDP = config.blockUDP
        self.noProxy = config.noProxy
        self.customAgyPath = config.launchOverrides.customAgyPath
        self.agyTerminalApp = config.launchOverrides.agyTerminalApp
        self.customAppArguments = config.launchOverrides.customAppArguments
        self.customEnvironment = config.launchOverrides.customEnvironment
        self.customAgyArgumentsText = config.launchOverrides.customAgyArguments.joined(separator: " ")
    }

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

    init(
        selectedSourceAppPath: String?,
        blockUDP: Bool,
        noProxy: String,
        customAgyPath: String,
        agyTerminalApp: AgyTerminalPreference,
        customAppArguments: [String],
        customEnvironment: [String: String],
        customAgyArgumentsText: String
    ) {
        self.selectedSourceAppPath = selectedSourceAppPath
        self.blockUDP = blockUDP
        self.noProxy = noProxy
        self.customAgyPath = customAgyPath
        self.agyTerminalApp = agyTerminalApp
        self.customAppArguments = customAppArguments
        self.customEnvironment = customEnvironment
        self.customAgyArgumentsText = customAgyArgumentsText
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

private struct BypassRuleChipItem: Identifiable, Equatable, Sendable {
    let id: String
    let rule: String
    let isLoopback: Bool
}

private struct CustomEnvEntry: Identifiable, Equatable, Sendable {
    let key: String
    let value: String
    var id: String { key }
}

private struct CustomFlagChipItem: Identifiable, Equatable, Sendable {
    let flag: String
    var id: String { flag }
}

private struct RouteSampleItem: Identifiable, Equatable, Sendable {
    let host: String
    var id: String { host }
}

private enum RouteVerdictTone: Equatable, Sendable {
    case neutral
    case direct
    case warning
    case proxied
}

private struct RouteWhisperPresentation: Equatable, Sendable {
    let tone: RouteVerdictTone
    let text: String
}

private enum NoProxyRuleValidator {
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
}

/// Immutable pre-compiled `NO_PROXY` snapshot built ONCE per `draft.noProxy` mutation
/// so unrelated UI updates (tab switches, keystrokes in route probe / rule input / Tab 2)
/// never reconstruct `NoProxyMatcher` or re-expand CIDR exclude lists.
private struct NoProxyCompiledState: Equatable, Sendable {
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
        if let syntaxError {
            return syntaxError
        }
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
        let activePreset = RoutingStrategyPreset.detect(from: displayRules)
        let excludeCount = matcher.hostResolverExcludePatterns(proxyHost: proxyHost).count
        let syntaxError = NoProxyRuleValidator.validateRawSyntax(raw, l10n: l10n)
        let protectedViolation = DirectOriginalEngine.firstProtectedNoProxyViolation(matcher: matcher)

        return NoProxyCompiledState(
            rawNoProxy: raw,
            isRawEmpty: isRawEmpty,
            matcher: matcher,
            chipItems: chipItems,
            activePreset: activePreset,
            excludeCount: excludeCount,
            syntaxError: syntaxError,
            protectedViolation: protectedViolation
        )
    }
}

public struct LaunchArgumentsSheet: View {
    public let baseConfig: ProxyConfig
    public let discoveredApps: [DiscoveredApp]
    public let discoveredAgyCLIPath: String?
    public let l10n: L10n
    public let onSave: (@MainActor (String?, Bool, String, AntigravityLaunchOverrides) -> Void)?
    public let onResetDefaults: (@MainActor () -> Void)?
    public let onClose: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.himalayaTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @Namespace private var tabIndicatorNamespace

    @State private var activeTab: LaunchParametersTab = .routing
    @State private var draft: LaunchParametersDraft
    @State private var compiledNoProxy: NoProxyCompiledState
    @State private var noProxyEditorMachine: NoProxyEditorMachine = NoProxyEditorMachine()
    @State private var rawNoProxyText: String
    @State private var rawNoProxyDebounceTask: Task<Void, Never>?
    @State private var ruleInputResetToken: UInt64 = 0
    @State private var isAdvancedOverridesExpanded: Bool = false
    @State private var resolvedExecPaths: [String: String] = [:]

    private let initialDraft: LaunchParametersDraft

    public init(
        viewModel: AntigravityViewModel,
        l10n: L10n,
        onClose: @escaping () -> Void
    ) {
        let cfg = viewModel.proxyHub.config
        let initial = LaunchParametersDraft(from: cfg)
        self.baseConfig = cfg
        self.discoveredApps = viewModel.discoveredApps
        self.discoveredAgyCLIPath = viewModel.discoveredAgyCLI?.path
        self.l10n = l10n
        self.onSave = { selectedAppPath, blockUDP, noProxy, overrides in
            viewModel.applyAntigravityLaunchSettings(
                selectedSourceAppPath: selectedAppPath,
                blockUDP: blockUDP,
                noProxy: noProxy,
                launchOverrides: overrides,
                l10n: l10n
            )
        }
        self.onResetDefaults = {
            viewModel.resetAntigravityLaunchDefaults(l10n: l10n)
        }
        self.onClose = onClose
        self.initialDraft = initial
        self._draft = State(initialValue: initial)
        self._rawNoProxyText = State(initialValue: cfg.noProxy)
        self._compiledNoProxy = State(
            initialValue: NoProxyCompiledState.compile(
                raw: cfg.noProxy,
                proxyHost: cfg.normalizedHost,
                l10n: l10n
            )
        )
    }

    public init(
        config: ProxyConfig,
        sourceAppPath: String,
        agyCLIPath: String? = nil,
        l10n: L10n,
        onClose: @escaping () -> Void
    ) {
        let initial = LaunchParametersDraft(from: config)
        self.baseConfig = config
        self.discoveredApps = [
            DiscoveredApp(
                name: "Antigravity",
                path: sourceAppPath,
                bundleIdentifier: "com.google.antigravity",
                version: nil
            )
        ]
        self.discoveredAgyCLIPath = agyCLIPath
        self.l10n = l10n
        self.onSave = nil
        self.onResetDefaults = nil
        self.onClose = onClose
        self.initialDraft = initial
        self._draft = State(initialValue: initial)
        self._rawNoProxyText = State(initialValue: config.noProxy)
        self._compiledNoProxy = State(
            initialValue: NoProxyCompiledState.compile(
                raw: config.noProxy,
                proxyHost: config.normalizedHost,
                l10n: l10n
            )
        )
    }

    public var body: some View {
        let isDark = colorScheme == .dark
        let increasedContrast = colorSchemeContrast == .increased
        let overrideIssues = draft.toLaunchOverrides().validationIssues()
        let hasRoutingError = compiledNoProxy.hasBlockingError
        let hasRuntimeError = !overrideIssues.isEmpty
        let hasUnsyncedRawText = noProxyEditorMachine.isRawMode && rawNoProxyText != draft.noProxy
        let isDirty = draft != initialDraft || noProxyEditorMachine.isPendingSync || hasUnsyncedRawText
        let isEditable = onSave != nil
        let hasBlockingIssues = hasRoutingError || hasRuntimeError

        HimalayaSheetChrome(
            title: l10n.agParamsSheetTitle,
            systemImage: "slider.horizontal.3",
            iconTone: .accent,
            size: .editor,
            cancelTitle: isEditable ? l10n.cancel : l10n.close,
            closeHelpText: l10n.close,
            onClose: onClose,
            leadingFooter: {
                if onResetDefaults != nil {
                    HimalayaDestructiveButton(
                        l10n.agParamsResetDefaults,
                        systemImage: "arrow.counterclockwise",
                        prominence: .subtle
                    ) {
                        draft = .defaults
                        updateCompiledNoProxy(ProxyConfig.defaultNoProxy, syncRawText: false)
                        applyNoProxyEditorEffects(noProxyEditorMachine.transition(.resetToDefaults))
                        ruleInputResetToken &+= 1
                        onResetDefaults?()
                    }
                }
            },
            primaryFooter: {
                if let onSave {
                    HimalayaPrimaryButton(
                        l10n.save,
                        isDisabled: hasBlockingIssues || !isDirty
                    ) {
                        handleSaveRequested(onSave: onSave)
                    }
                }
            }
        ) {
            VStack(alignment: .leading, spacing: 24) {
                sheetSubheader(
                    isDark: isDark,
                    isDirty: isDirty,
                    hasRoutingError: hasRoutingError,
                    hasRuntimeError: hasRuntimeError
                )

                switch activeTab {
                case .routing:
                    routingTabContent(
                        isDark: isDark,
                        increasedContrast: increasedContrast,
                        isEditable: isEditable
                    )
                case .runtime:
                    runtimeTabContent(
                        isDark: isDark,
                        increasedContrast: increasedContrast,
                        overrideIssues: overrideIssues
                    )
                case .effectiveCommands:
                    effectiveCommandsTabContent(
                        previewConfig: draft.materializedConfig(base: baseConfig),
                        isDark: isDark,
                        increasedContrast: increasedContrast
                    )
                }
            }
            .padding(.horizontal, 4)
            .padding(.bottom, 6)
            .background(alignment: .top) {
                if activeTab == .routing {
                    RadialGradient(
                        colors: [
                            theme.accent.opacity(isDark ? 0.075 : 0.045),
                            Color.clear
                        ],
                        center: UnitPoint(x: 0.5, y: 0.0),
                        startRadius: 8,
                        endRadius: 240
                    )
                    .frame(height: 180)
                    .allowsHitTesting(false)
                }
            }
        }
        .onDisappear {
            applyNoProxyEditorEffects(noProxyEditorMachine.transition(.disappear))
        }
    }

    // MARK: - Quiet Subheader (Endpoint Whisper + Underline Tab Navigation)

    @ViewBuilder
    private func sheetSubheader(
        isDark: Bool,
        isDirty: Bool,
        hasRoutingError: Bool,
        hasRuntimeError: Bool
    ) -> some View {
        let endpointText: String = switch baseConfig.routingMode {
        case .direct:
            l10n.agParamsEndpointDirect
        case .externalProxy:
            "socks5://\(baseConfig.formattedHostForURL):\(baseConfig.effectiveSocksPort)"
        }
        let currentTab = activeTab
        let indicatorNamespace = tabIndicatorNamespace
        let onSelectTab: @MainActor @Sendable (LaunchParametersTab) -> Void = { newTab in
            guard activeTab != newTab else { return }
            flushRawNoProxyIfPending()
            HimalayaHaptics.snap()
            withAnimation(HimalayaMotion.standard(reduceMotion: reduceMotion)) {
                activeTab = newTab
            }
        }
        let tabItems: [(tab: LaunchParametersTab, title: String, hasIssue: Bool)] = [
            (.routing, l10n.agParamsTabRouting, hasRoutingError),
            (.runtime, l10n.agParamsTabRuntime, hasRuntimeError),
            (.effectiveCommands, l10n.agParamsTabCommand, false)
        ]

        HStack(alignment: .center, spacing: 12) {
            HStack(spacing: 8) {
                Text(verbatim: endpointText)
                    .font(.system(size: 11.5, weight: .regular, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(HimalayaColor.textTertiary(isDark))
                    .lineLimit(1)
                    .truncationMode(.middle)

                if isDirty {
                    HStack(spacing: 5) {
                        Circle()
                            .fill(theme.accent)
                            .frame(width: 5, height: 5)
                            .accessibilityHidden(true)
                        Text(l10n.agParamsModifiedBadge)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(theme.accent)
                            .lineLimit(1)
                    }
                }
            }

            Spacer(minLength: 12)

            HStack(spacing: 22) {
                ForEach(tabItems, id: \.tab) { @Sendable item in
                    SpatialUnderlineTabButton(
                        tab: item.tab,
                        title: item.title,
                        isSelected: currentTab == item.tab,
                        hasIssue: item.hasIssue,
                        isDark: isDark,
                        namespace: indicatorNamespace,
                        onSelect: onSelectTab
                    )
                }
            }
        }
        .padding(.bottom, 2)
    }

    // MARK: - Tab 1: Routing (Airy, Zero Nested Cards, Strictly Isolated Subviews)

    @ViewBuilder
    private func routingTabContent(
        isDark: Bool,
        increasedContrast: Bool,
        isEditable: Bool
    ) -> some View {
        let noProxyErrorMessage = compiledNoProxy.errorMessage(l10n: l10n)

        VStack(alignment: .leading, spacing: 28) {
            // 1. Two-Way Sculptural Strategy Selector (Equatable isolation)
            RoutingModeSelectorView(
                activePreset: compiledNoProxy.activePreset,
                isEditable: isEditable,
                l10n: l10n,
                isDark: isDark,
                increasedContrast: increasedContrast,
                onSelectPreset: { preset in
                    applyRoutingPreset(preset)
                }
            )
            .equatable()

            // 2. Open Floating Bypass Rules (NO_PROXY) — Zero Inner Card Border
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(l10n.agParamsBypassListLabel)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(HimalayaColor.textSecondary(isDark))

                    Text(verbatim: "\(compiledNoProxy.chipItems.count)")
                        .font(.system(size: 11.5, weight: .regular, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(HimalayaColor.textTertiary(isDark))

                    Spacer(minLength: 8)

                    if isEditable {
                        QuietTextActionButton(
                            title: noProxyEditorMachine.isRawMode ? l10n.agParamsViewChips : l10n.agParamsEditRawText,
                            isAccent: false,
                            isDark: isDark
                        ) {
                            toggleRawNoProxyMode()
                        }
                    }
                }

                if !noProxyEditorMachine.isRawMode {
                    VStack(alignment: .leading, spacing: 16) {
                        BypassRulesCloudView(
                            chipItems: compiledNoProxy.chipItems,
                            isEditable: isEditable,
                            l10n: l10n,
                            isDark: isDark,
                            increasedContrast: increasedContrast,
                            onRemoveByID: { itemID in
                                removeBypassRule(withID: itemID)
                            },
                            onRestoreDefaults: {
                                applyRoutingPreset(.lanDirect)
                            },
                            onOpenRawText: {
                                enterRawNoProxyMode()
                            }
                        )
                        .equatable()

                        if isEditable {
                            RuleInputRowView(
                                placeholder: l10n.agParamsAddRulePlaceholder,
                                addLabel: l10n.agParamsAddButton,
                                externalError: noProxyErrorMessage,
                                resetToken: ruleInputResetToken,
                                isDark: isDark,
                                increasedContrast: increasedContrast
                            ) { rawTokens in
                                addBypassRuleTokens(rawTokens)
                            }
                        } else if let noProxyErrorMessage {
                            Text(noProxyErrorMessage)
                                .font(.system(size: 11.5))
                                .foregroundStyle(HimalayaColor.statusRed(isDark))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                } else {
                    VStack(alignment: .leading, spacing: 10) {
                        RawNoProxyEditorBox(
                            text: $rawNoProxyText,
                            placeholder: ProxyConfig.defaultNoProxy,
                            accessibilityLabel: l10n.agParamsNoProxyLabel,
                            hasError: noProxyErrorMessage != nil,
                            isDark: isDark,
                            increasedContrast: increasedContrast
                        )
                        .onChange(of: rawNoProxyText) { _, updated in
                            scheduleRawNoProxySync(updated)
                        }

                        HStack(alignment: .center, spacing: 12) {
                            Text(verbatim: noProxyErrorMessage ?? " ")
                                .font(.system(size: 11.5))
                                .foregroundStyle(HimalayaColor.statusRed(isDark))
                                .lineLimit(2)
                                .opacity(noProxyErrorMessage == nil ? 0 : 1)
                                .frame(minHeight: 16, alignment: .leading)
                                .accessibilityHidden(noProxyErrorMessage == nil)

                            Spacer(minLength: 8)

                            QuietTextActionButton(
                                title: l10n.agParamsDoneEditing,
                                isAccent: true,
                                isDark: isDark
                            ) {
                                finishRawNoProxyEditing()
                            }
                        }
                    }
                }
            }

            // 3. Single Atmospheric Live Route Whisper (Strictly isolated O(1) keystrokes)
            LiveRouteWhisperView(
                matcher: compiledNoProxy.matcher,
                proxyHost: baseConfig.normalizedHost,
                socksPort: baseConfig.effectiveSocksPort,
                isDirectMode: baseConfig.routingMode == .direct,
                excludeCount: compiledNoProxy.excludeCount,
                l10n: l10n,
                isDark: isDark,
                increasedContrast: increasedContrast
            ) {
                flushRawNoProxyIfPending()
                HimalayaHaptics.snap()
                withAnimation(HimalayaMotion.standard(reduceMotion: reduceMotion)) {
                    activeTab = .effectiveCommands
                }
            }
        }
    }

    // MARK: - Tab 2: Launch (Clean Architectural Rows + Progressive Disclosure)

    @ViewBuilder
    private func runtimeTabContent(
        isDark: Bool,
        increasedContrast: Bool,
        overrideIssues: [AntigravityLaunchOverrideValidationError]
    ) -> some View {
        let onSelectAppPath: @MainActor @Sendable (String?) -> Void = { path in
            draft.selectedSourceAppPath = path
        }
        let onSelectTerminal: @MainActor @Sendable (AgyTerminalPreference) -> Void = { pref in
            draft.agyTerminalApp = pref
        }
        let activeAppLabel: String = draft.selectedSourceAppPath
            ?? discoveredApps.first?.path
            ?? l10n.agParamsAutoDetect
        let cliPlaceholder: String = discoveredAgyCLIPath ?? l10n.agParamsCliPathPlaceholder
        let cliPathIssue = firstCLIPathIssue(in: overrideIssues)
        let appFlagIssue = firstAppFlagIssue(in: overrideIssues)
        let cliArgIssue = firstCLIArgIssue(in: overrideIssues)
        let envIssue = firstEnvIssue(in: overrideIssues)
        let sheetL10n = l10n
        let apps = discoveredApps

        let hasAdvancedError = appFlagIssue != nil || cliArgIssue != nil || envIssue != nil
        let advancedExpanded = isAdvancedOverridesExpanded || hasAdvancedError
        let configuredOverridesCount = draft.customAppArguments.count
            + draft.parsedCLIArguments().count
            + draft.customEnvironment.count

        VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 2) {
                HimalayaToggleRow(l10n.blockUDP, isOn: $draft.blockUDP, helpText: l10n.blockUDPDemo)

                HimalayaRowDivider()

                LabeledRow(l10n.agParamsAppPathLabel) {
                    HimalayaMenuButton(activeAppLabel, truncationMode: .middle) {
                        Button(sheetL10n.agParamsAutoDetect) {
                            onSelectAppPath(nil)
                        }
                        ForEach(apps) { @Sendable app in
                            AppPathMenuOption(path: app.path, onSelect: onSelectAppPath)
                        }
                    }
                    .frame(maxWidth: 320)
                }

                HimalayaRowDivider()

                LabeledRow(l10n.agParamsCliTerminalLabel) {
                    HimalayaMenuButton(sheetL10n.agParamsTerminalName(draft.agyTerminalApp)) {
                        ForEach(AgyTerminalPreference.allCases) { @Sendable pref in
                            TerminalPreferenceMenuOption(
                                preference: pref,
                                title: sheetL10n.agParamsTerminalName(pref),
                                onSelect: onSelectTerminal
                            )
                        }
                    }
                    .frame(maxWidth: 240)
                }

                HimalayaRowDivider()

                VStack(alignment: .leading, spacing: 4) {
                    LabeledRow(l10n.agParamsCliPathLabel) {
                        TextField(cliPlaceholder, text: $draft.customAgyPath)
                            .font(.system(size: 12, design: .monospaced))
                            .himalayaInputChrome(isError: cliPathIssue != nil)
                            .frame(maxWidth: 320)
                            .accessibilityLabel(l10n.agParamsCliPathLabel)
                    }

                    if let cliPathIssue {
                        Text(l10n.agParamsOverrideValidationMessage(cliPathIssue))
                            .font(.system(size: 11.5))
                            .foregroundStyle(HimalayaColor.statusRed(isDark))
                            .padding(.horizontal, 4)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }

            // Progressive Disclosure: Advanced App Flags, CLI Arguments, and Custom ENV
            VStack(alignment: .leading, spacing: 14) {
                AdvancedOverridesDisclosureRow(
                    title: l10n.agParamsAdvancedOverridesTitle,
                    badgeText: configuredOverridesCount > 0
                        ? l10n.agParamsAdvancedOverridesCount(configuredOverridesCount)
                        : nil,
                    hasIssue: hasAdvancedError,
                    isExpanded: advancedExpanded,
                    isDark: isDark,
                    increasedContrast: increasedContrast
                ) {
                    HimalayaHaptics.snap()
                    withAnimation(HimalayaMotion.standard(reduceMotion: reduceMotion)) {
                        isAdvancedOverridesExpanded.toggle()
                    }
                }

                if advancedExpanded {
                    AdvancedOverridesSection(
                        customAppArguments: $draft.customAppArguments,
                        customAgyArgumentsText: $draft.customAgyArgumentsText,
                        customEnvironment: $draft.customEnvironment,
                        appFlagIssue: appFlagIssue,
                        cliArgIssue: cliArgIssue,
                        envIssue: envIssue,
                        resetToken: ruleInputResetToken,
                        l10n: l10n,
                        isDark: isDark,
                        increasedContrast: increasedContrast
                    )
                    .padding(.top, 4)
                    .transition(.opacity)
                }
            }
        }
    }

    // MARK: - Tab 3: Effective Commands (Computed lazily ONLY when Tab 3 is active)

    @ViewBuilder
    private func effectiveCommandsTabContent(
        previewConfig: ProxyConfig,
        isDark: Bool,
        increasedContrast: Bool
    ) -> some View {
        let displayAppPath = draft.selectedSourceAppPath
            ?? discoveredApps.first?.path
            ?? "/Applications/Antigravity.app"
        let execPath = resolvedExecPaths[displayAppPath] ?? "\(displayAppPath)/Contents/MacOS/Antigravity"
        let preview = buildEffectiveCommandPreview(for: previewConfig, execPath: execPath)

        VStack(alignment: .leading, spacing: 22) {
            switch preview {
            case .failed(let message):
                HimalayaErrorCardView(
                    summary: message,
                    showDetailsLabel: l10n.showDetails,
                    hideDetailsLabel: l10n.hideDetails,
                    copyHelpText: l10n.copyAction
                )

            case .ready(let payload):
                CopyableCommandBlockView(
                    title: l10n.agParamsEffectiveAppCmd,
                    code: payload.appCommand,
                    copyHelpText: l10n.agParamsCopyAppCmdHelp,
                    copiedToast: l10n.copiedToast,
                    isDark: isDark,
                    increasedContrast: increasedContrast
                )

                CopyableCommandBlockView(
                    title: l10n.agParamsEffectiveCliCmd,
                    code: payload.cliCommand,
                    copyHelpText: l10n.agAgyCopyCommandHelp,
                    copiedToast: l10n.copiedToast,
                    isDark: isDark,
                    increasedContrast: increasedContrast
                )

                VStack(alignment: .leading, spacing: 10) {
                    Text(l10n.agParamsResolverSyncNotice)
                        .font(.system(size: 11.5))
                        .foregroundStyle(HimalayaColor.textTertiary(isDark))
                        .lineSpacing(3)
                        .fixedSize(horizontal: false, vertical: true)

                    HStack(alignment: .top, spacing: 8) {
                        HimalayaIcon("checkmark.shield.fill", size: 12.5)
                            .foregroundStyle(HimalayaColor.statusGreen(isDark))
                            .padding(.top, 1)
                            .accessibilityHidden(true)

                        Text(l10n.argsComplianceNotice(displayAppPath))
                            .font(.system(size: 11.5))
                            .foregroundStyle(HimalayaColor.textSecondary(isDark))
                            .lineSpacing(2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
        .task(id: displayAppPath) {
            guard resolvedExecPaths[displayAppPath] == nil else { return }
            let targetPath = displayAppPath
            let resolved = await Task.detached(priority: .utility) {
                Self.resolveExecutablePathOffMain(for: targetPath)
            }.value
            guard !Task.isCancelled else { return }
            resolvedExecPaths[targetPath] = resolved
        }
    }

    // MARK: - Routing State Transitions (NoProxyEditorMachine: Single Compile + Monotonic Debounce)

    private func cancelRawNoProxyDebounce() {
        rawNoProxyDebounceTask?.cancel()
        rawNoProxyDebounceTask = nil
    }

    private func applyNoProxyEditorEffects(
        _ effects: [NoProxyEditorMachine.Effect],
        onSave: (@MainActor (String?, Bool, String, AntigravityLaunchOverrides) -> Void)? = nil
    ) {
        for effect in effects {
            switch effect {
            case .cancelDebounce:
                cancelRawNoProxyDebounce()

            case .scheduleDebounce(let generation):
                rawNoProxyDebounceTask = Task { @MainActor in
                    do {
                        try await Task.sleep(for: .milliseconds(NoProxyEditorMachine.debounceMs))
                    } catch {
                        return
                    }
                    guard !Task.isCancelled else { return }
                    rawNoProxyDebounceTask = nil
                    applyNoProxyEditorEffects(
                        noProxyEditorMachine.transition(.debounceFired(generation: generation))
                    )
                }

            case .syncRawFromDraft:
                if rawNoProxyText != draft.noProxy {
                    rawNoProxyText = draft.noProxy
                }

            case .flushRawToDraftAndCompile:
                if rawNoProxyText != draft.noProxy || rawNoProxyText != compiledNoProxy.rawNoProxy {
                    draft.noProxy = rawNoProxyText
                    updateCompiledNoProxy(rawNoProxyText, syncRawText: false)
                }

            case .normalizeAndCommitToChips:
                let tokens = deduplicatedTokens(from: compiledNoProxy.isRawEmpty ? [] : compiledNoProxy.matcher.rules)
                let normalized = tokens.joined(separator: ",")
                if normalized != draft.noProxy {
                    draft.noProxy = normalized
                    updateCompiledNoProxy(normalized, syncRawText: true)
                } else if rawNoProxyText != normalized {
                    rawNoProxyText = normalized
                }

            case .proceedSave:
                if let onSave {
                    onSave(
                        draft.selectedSourceAppPath,
                        draft.blockUDP,
                        draft.noProxy,
                        draft.toLaunchOverrides()
                    )
                    onClose()
                }
            }
        }
    }

    private func flushRawNoProxyIfPending() {
        applyNoProxyEditorEffects(noProxyEditorMachine.transition(.flushRequested))
    }

    private func scheduleRawNoProxySync(_ updated: String) {
        guard noProxyEditorMachine.isRawMode else { return }
        if !noProxyEditorMachine.isPendingSync && updated == draft.noProxy && updated == compiledNoProxy.rawNoProxy {
            return
        }
        applyNoProxyEditorEffects(noProxyEditorMachine.transition(.rawTextEdited))
    }

    private func handleSaveRequested(
        onSave: @escaping @MainActor (String?, Bool, String, AntigravityLaunchOverrides) -> Void
    ) {
        // Synchronously evaluate raw NO_PROXY edits before saving so no valid edit is dropped
        // and no invalid raw text can slip past the fail-closed gate during the 150ms debounce window.
        let effectiveCompiled: NoProxyCompiledState
        if noProxyEditorMachine.isRawMode && rawNoProxyText != compiledNoProxy.rawNoProxy {
            effectiveCompiled = NoProxyCompiledState.compile(
                raw: rawNoProxyText,
                proxyHost: baseConfig.normalizedHost,
                l10n: l10n
            )
        } else {
            effectiveCompiled = compiledNoProxy
        }
        let hasBlockingAfterFlush = effectiveCompiled.hasBlockingError || !draft.toLaunchOverrides().validationIssues().isEmpty
        applyNoProxyEditorEffects(
            noProxyEditorMachine.transition(.saveRequested(hasBlockingErrorAfterFlush: hasBlockingAfterFlush)),
            onSave: onSave
        )
    }

    private func updateCompiledNoProxy(_ raw: String, syncRawText: Bool) {
        if syncRawText && rawNoProxyText != raw {
            rawNoProxyText = raw
        }
        guard raw != compiledNoProxy.rawNoProxy else { return }
        compiledNoProxy = NoProxyCompiledState.compile(
            raw: raw,
            proxyHost: baseConfig.normalizedHost,
            l10n: l10n
        )
    }

    private func applyRoutingPreset(_ preset: RoutingStrategyPreset) {
        HimalayaHaptics.snap()
        withAnimation(HimalayaMotion.fast(reduceMotion: reduceMotion)) {
            draft.noProxy = preset.rawNoProxy
            updateCompiledNoProxy(preset.rawNoProxy, syncRawText: false)
            applyNoProxyEditorEffects(noProxyEditorMachine.transition(.applyExternalMutation))
            ruleInputResetToken &+= 1
        }
    }

    private func enterRawNoProxyMode() {
        HimalayaHaptics.tap()
        withAnimation(HimalayaMotion.fast(reduceMotion: reduceMotion)) {
            applyNoProxyEditorEffects(noProxyEditorMachine.transition(.enterRawMode))
        }
    }

    private func toggleRawNoProxyMode() {
        if noProxyEditorMachine.isRawMode {
            HimalayaHaptics.tap()
            finishRawNoProxyEditing()
        } else {
            enterRawNoProxyMode()
        }
    }

    private func finishRawNoProxyEditing() {
        let effectiveCompiled: NoProxyCompiledState
        if rawNoProxyText != compiledNoProxy.rawNoProxy {
            effectiveCompiled = NoProxyCompiledState.compile(
                raw: rawNoProxyText,
                proxyHost: baseConfig.normalizedHost,
                l10n: l10n
            )
        } else {
            effectiveCompiled = compiledNoProxy
        }
        withAnimation(HimalayaMotion.fast(reduceMotion: reduceMotion)) {
            applyNoProxyEditorEffects(
                noProxyEditorMachine.transition(
                    .exitRawModeRequested(hasBlockingErrorAfterFlush: effectiveCompiled.hasBlockingError)
                )
            )
        }
    }

    private func removeBypassRule(withID id: String) {
        guard let targetIndex = compiledNoProxy.chipItems.firstIndex(where: { $0.id == id }) else {
            return
        }
        var rules = compiledNoProxy.chipItems.map(\.rule)
        HimalayaHaptics.tap()
        rules.remove(at: targetIndex)
        let updated = rules.joined(separator: ",")
        withAnimation(HimalayaMotion.fast(reduceMotion: reduceMotion)) {
            draft.noProxy = updated
            updateCompiledNoProxy(updated, syncRawText: true)
        }
    }

    private func addBypassRuleTokens(_ rawTokens: [String]) -> String? {
        if let err = NoProxyRuleValidator.validateAddedTokens(rawTokens, l10n: l10n) {
            return err
        }

        var existing = compiledNoProxy.chipItems.map(\.rule)
        var seenLower = Set(existing.map { $0.lowercased() })
        for token in rawTokens {
            if seenLower.insert(token.lowercased()).inserted {
                existing.append(token)
            }
        }

        HimalayaHaptics.tap()
        let updated = existing.joined(separator: ",")
        withAnimation(HimalayaMotion.fast(reduceMotion: reduceMotion)) {
            draft.noProxy = updated
            updateCompiledNoProxy(updated, syncRawText: true)
        }
        return nil
    }

    private func deduplicatedTokens(from rules: [String]) -> [String] {
        var result: [String] = []
        result.reserveCapacity(rules.count)
        var seenLower = Set<String>()
        for token in rules {
            if seenLower.insert(token.lowercased()).inserted {
                result.append(token)
            }
        }
        return result
    }

    private func firstCLIPathIssue(in issues: [AntigravityLaunchOverrideValidationError]) -> AntigravityLaunchOverrideValidationError? {
        issues.first {
            if case .invalidCustomAgyPath = $0 { return true }
            return false
        }
    }

    private func firstAppFlagIssue(in issues: [AntigravityLaunchOverrideValidationError]) -> AntigravityLaunchOverrideValidationError? {
        issues.first {
            switch $0 {
            case .protectedAppFlag, .invalidAppArgument: return true
            default: return false
            }
        }
    }

    private func firstCLIArgIssue(in issues: [AntigravityLaunchOverrideValidationError]) -> AntigravityLaunchOverrideValidationError? {
        issues.first {
            if case .invalidAgyArgument = $0 { return true }
            return false
        }
    }

    private func firstEnvIssue(in issues: [AntigravityLaunchOverrideValidationError]) -> AntigravityLaunchOverrideValidationError? {
        issues.first {
            switch $0 {
            case .protectedEnvironmentKey, .invalidEnvironmentKey, .invalidEnvironmentValue: return true
            default: return false
            }
        }
    }

    private struct EffectiveCommandPayload {
        let appCommand: String
        let cliCommand: String
    }

    private enum EffectiveCommandPreviewState {
        case ready(EffectiveCommandPayload)
        case failed(String)
    }

    private func buildEffectiveCommandPreview(
        for config: ProxyConfig,
        execPath: String
    ) -> EffectiveCommandPreviewState {
        do {
            let params = try DirectOriginalEngine.buildLaunchParameters(config: config)
            let quotedExec = AgyCLILauncher.shellQuote(execPath)
            let quotedArgs = params.arguments.map(AgyCLILauncher.shellQuote)
            let argvText = ([quotedExec] + quotedArgs).joined(separator: " \\\n  ")

            let sortedEnv = params.environment.sorted { lhs, rhs in
                let ci = lhs.key.localizedCaseInsensitiveCompare(rhs.key)
                if ci != .orderedSame { return ci == .orderedAscending }
                return lhs.key < rhs.key
            }
            let envLines = sortedEnv.map { "\($0.key)=\(AgyCLILauncher.shellQuote($0.value))" }
            let unsetKeys: [String] = switch config.routingMode {
            case .direct:
                DirectOriginalEngine.managedProxyEnvironmentKeys
            case .externalProxy:
                config.supportsHTTPProxy ? [] : DirectOriginalEngine.httpOnlyProxyEnvironmentKeys
            }
            let envPrefixItems = unsetKeys.map { "-u \($0)" } + envLines
            let appCommand: String = if envPrefixItems.isEmpty {
                argvText
            } else {
                "env \\\n  \(envPrefixItems.joined(separator: " \\\n  ")) \\\n  \(argvText)"
            }

            let cliExec = (try? AgyCLILauncher.resolveEffectiveExecutablePath(
                discoveredPath: discoveredAgyCLIPath,
                config: config
            )) ?? "agy"
            let agyPlan = try AgyCLILauncher.buildLaunchPlan(
                executablePath: cliExec,
                config: config
            )

            return .ready(
                EffectiveCommandPayload(
                    appCommand: appCommand,
                    cliCommand: agyPlan.shellCommand
                )
            )
        } catch let overrideError as AntigravityLaunchOverrideValidationError {
            return .failed(l10n.agParamsOverrideValidationMessage(overrideError))
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    private nonisolated static func resolveExecutablePathOffMain(for appPath: String) -> String {
        let appURL = URL(fileURLWithPath: appPath, isDirectory: true)
        if let execURL = Bundle(url: appURL)?.executableURL {
            return execURL.standardizedFileURL.path
        }
        return "\(appPath)/Contents/MacOS/Antigravity"
    }
}

// MARK: - Spatial Flow Layout (Pure, Cached, Deterministic, Finite/Overflow-Guarded)

private struct SpatialFlowLayoutCache: Sendable {
    var measuredSizes: [CGSize] = []
}

private struct SpatialFlowLayout: Layout, Sendable {
    let horizontalSpacing: CGFloat
    let verticalSpacing: CGFloat

    nonisolated init(horizontalSpacing: CGFloat = 8, verticalSpacing: CGFloat = 8) {
        self.horizontalSpacing = max(0, horizontalSpacing.isFinite ? horizontalSpacing : 8)
        self.verticalSpacing = max(0, verticalSpacing.isFinite ? verticalSpacing : 8)
    }

    nonisolated func makeCache(subviews: Subviews) -> SpatialFlowLayoutCache {
        SpatialFlowLayoutCache(
            measuredSizes: subviews.map { Self.sanitizeRawSize($0.sizeThatFits(.unspecified)) }
        )
    }

    nonisolated func updateCache(_ cache: inout SpatialFlowLayoutCache, subviews: Subviews) {
        cache.measuredSizes = subviews.map { Self.sanitizeRawSize($0.sizeThatFits(.unspecified)) }
    }

    nonisolated private static func sanitizeWidth(_ width: CGFloat?) -> CGFloat? {
        guard let width, width.isFinite, width > 0 else { return nil }
        return width
    }

    nonisolated private static func sanitizeRawSize(_ raw: CGSize) -> CGSize {
        CGSize(
            width: raw.width.isFinite ? max(0, raw.width) : 0,
            height: raw.height.isFinite ? max(0, raw.height) : 0
        )
    }

    nonisolated private static func clampedSize(_ raw: CGSize, maxWidth: CGFloat?) -> CGSize {
        if let maxWidth {
            return CGSize(width: min(raw.width, maxWidth), height: raw.height)
        }
        return raw
    }

    nonisolated func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout SpatialFlowLayoutCache
    ) -> CGSize {
        guard !subviews.isEmpty else {
            return CGSize(width: Self.sanitizeWidth(proposal.width) ?? 0, height: 0)
        }

        if cache.measuredSizes.count != subviews.count {
            updateCache(&cache, subviews: subviews)
        }

        let boundedWidth = Self.sanitizeWidth(proposal.width)
        let wrapLimit = boundedWidth ?? .infinity
        var currentX: CGFloat = 0
        var currentY: CGFloat = 0
        var rowHeight: CGFloat = 0
        var maxRowWidth: CGFloat = 0

        for rawSize in cache.measuredSizes {
            let size = Self.clampedSize(rawSize, maxWidth: boundedWidth)
            if currentX > 0 && currentX + size.width > wrapLimit {
                currentY += rowHeight + verticalSpacing
                currentX = 0
                rowHeight = 0
            }
            rowHeight = max(rowHeight, size.height)
            currentX += size.width + horizontalSpacing
            maxRowWidth = max(maxRowWidth, currentX - horizontalSpacing)
        }

        let totalHeight = currentY + rowHeight
        return CGSize(
            width: boundedWidth ?? maxRowWidth,
            height: totalHeight.isFinite ? max(0, totalHeight) : 0
        )
    }

    nonisolated func placeSubviews(
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout SpatialFlowLayoutCache
    ) {
        guard !subviews.isEmpty,
              bounds.minX.isFinite,
              bounds.minY.isFinite
        else { return }

        if cache.measuredSizes.count != subviews.count {
            updateCache(&cache, subviews: subviews)
        }

        let boundedWidth = Self.sanitizeWidth(bounds.width)
        let maxX = boundedWidth.map { bounds.minX + $0 } ?? .infinity
        var currentX = bounds.minX
        var currentY = bounds.minY
        var rowHeight: CGFloat = 0

        for (index, subview) in subviews.enumerated() {
            let size = Self.clampedSize(cache.measuredSizes[index], maxWidth: boundedWidth)
            if currentX > bounds.minX && currentX + size.width > maxX {
                currentY += rowHeight + verticalSpacing
                currentX = bounds.minX
                rowHeight = 0
            }
            subview.place(
                at: CGPoint(x: currentX, y: currentY),
                anchor: .topLeading,
                proposal: ProposedViewSize(width: size.width, height: size.height)
            )
            rowHeight = max(rowHeight, size.height)
            currentX += size.width + horizontalSpacing
        }
    }
}

// MARK: - Tab 1 Strictly Isolated Child Views (Equatable Boundaries & O(1) Keystrokes)

private struct RoutingModeSelectorView: View, Equatable {
    let activePreset: RoutingStrategyPreset?
    let isEditable: Bool
    let l10n: L10n
    let isDark: Bool
    let increasedContrast: Bool
    let onSelectPreset: @MainActor (RoutingStrategyPreset) -> Void

    nonisolated static func == (lhs: RoutingModeSelectorView, rhs: RoutingModeSelectorView) -> Bool {
        lhs.activePreset == rhs.activePreset
            && lhs.isEditable == rhs.isEditable
            && lhs.l10n == rhs.l10n
            && lhs.isDark == rhs.isDark
            && lhs.increasedContrast == rhs.increasedContrast
    }

    var body: some View {
        HStack(spacing: 14) {
            SpatialStrategyModeCard(
                title: l10n.agParamsStrategyLanTitle,
                caption: l10n.agParamsStrategyLanCaption,
                isActive: activePreset == .lanDirect,
                isDisabled: !isEditable,
                isDark: isDark,
                increasedContrast: increasedContrast
            ) {
                onSelectPreset(.lanDirect)
            }

            SpatialStrategyModeCard(
                title: l10n.agParamsStrategyProxyTitle,
                caption: l10n.agParamsStrategyProxyCaption,
                isActive: activePreset == .proxyManaged,
                isDisabled: !isEditable,
                isDark: isDark,
                increasedContrast: increasedContrast
            ) {
                onSelectPreset(.proxyManaged)
            }
        }
    }
}

private struct BypassRulesCloudView: View, Equatable {
    /// Hard inline render cap so pasting 100+ or 1,000+ rules never stalls `SpatialFlowLayout`.
    static let maxInlineVisibleChips = 48

    let chipItems: [BypassRuleChipItem]
    let isEditable: Bool
    let l10n: L10n
    let isDark: Bool
    let increasedContrast: Bool
    let onRemoveByID: @MainActor @Sendable (String) -> Void
    let onRestoreDefaults: @MainActor () -> Void
    let onOpenRawText: @MainActor () -> Void

    nonisolated static func == (lhs: BypassRulesCloudView, rhs: BypassRulesCloudView) -> Bool {
        lhs.chipItems == rhs.chipItems
            && lhs.isEditable == rhs.isEditable
            && lhs.l10n == rhs.l10n
            && lhs.isDark == rhs.isDark
            && lhs.increasedContrast == rhs.increasedContrast
    }

    var body: some View {
        if chipItems.isEmpty {
            HStack(spacing: 10) {
                Text(l10n.agParamsEmptyRulesHint)
                    .font(.system(size: 12))
                    .foregroundStyle(HimalayaColor.textTertiary(isDark))
                if isEditable {
                    QuietTextActionButton(
                        title: l10n.agParamsRestoreLanPreset,
                        isAccent: true,
                        isDark: isDark,
                        action: onRestoreDefaults
                    )
                }
            }
            .padding(.vertical, 4)
        } else {
            let visibleItems = chipItems.count > Self.maxInlineVisibleChips
                ? Array(chipItems.prefix(Self.maxInlineVisibleChips))
                : chipItems
            let hiddenCount = max(0, chipItems.count - visibleItems.count)
            let sheetL10n = l10n
            let removeHandler = onRemoveByID
            let editable = isEditable
            let dark = isDark
            let contrast = increasedContrast

            SpatialFlowLayout(horizontalSpacing: 8, verticalSpacing: 8) {
                ForEach(visibleItems) { @Sendable item in
                    BypassRuleTokenChip(
                        rule: item.rule,
                        isLoopback: item.isLoopback,
                        isEditable: editable,
                        removeHelpText: sheetL10n.agParamsRemoveRuleHelp(item.rule),
                        isDark: dark,
                        increasedContrast: contrast
                    ) {
                        removeHandler(item.id)
                    }
                }

                if hiddenCount > 0 {
                    OverflowRulesPillButton(
                        title: sheetL10n.agParamsMoreRulesOverflow(hiddenCount),
                        isEditable: editable,
                        isDark: dark,
                        increasedContrast: contrast,
                        action: onOpenRawText
                    )
                }
            }
        }
    }
}

private struct RuleInputRowView: View {
    @Environment(\.himalayaTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let placeholder: String
    let addLabel: String
    let externalError: String?
    let resetToken: UInt64
    let isDark: Bool
    let increasedContrast: Bool
    let onCommitTokens: @MainActor ([String]) -> String?

    @State private var text: String = ""
    @State private var localError: String?
    @State private var isKeyboardFocused: Bool = false
    @FocusState private var isFieldFocused: Bool

    var body: some View {
        let activeError = localError ?? externalError
        let hasError = activeError != nil
        let hairlineColor: Color = if hasError {
            HimalayaColor.statusRed(isDark)
        } else if isFieldFocused {
            theme.accent
        } else {
            HimalayaColor.borderSubtle(isDark, increasedContrast: increasedContrast)
        }
        let fieldFocusShape = RoundedRectangle(cornerRadius: 6, style: .continuous)

        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 10) {
                VStack(alignment: .leading, spacing: 7) {
                    TextField(placeholder, text: $text)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12, weight: .regular, design: .monospaced))
                        .foregroundStyle(HimalayaColor.textPrimary(isDark))
                        .focused($isFieldFocused)
                        .focusEffectDisabled()
                        .accessibilityLabel(placeholder)
                        .onSubmit {
                            guard HimalayaKeyboardSafety.canHandleCustomKeyEvent() else { return }
                            submit()
                        }
                        .padding(.vertical, 2)
                        .overlay(
                            HimalayaFocusRing(
                                shape: fieldFocusShape,
                                isVisible: isKeyboardFocused
                            )
                        )

                    Rectangle()
                        .fill(hairlineColor)
                        .frame(height: isFieldFocused ? 1.5 : 1)
                        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: isFieldFocused)
                }

                QuietTextActionButton(
                    title: addLabel,
                    isAccent: !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                    isDark: isDark,
                    action: submit
                )
            }

            Text(verbatim: activeError ?? " ")
                .font(.system(size: 11.5))
                .foregroundStyle(HimalayaColor.statusRed(isDark))
                .lineLimit(2)
                .opacity(hasError ? 1 : 0)
                .frame(minHeight: 16, alignment: .leading)
                .accessibilityHidden(!hasError)
        }
        .onChange(of: text) { _, _ in
            if localError != nil {
                localError = nil
            }
        }
        .onChange(of: resetToken) { _, _ in
            text = ""
            localError = nil
        }
        .onChange(of: isFieldFocused) { _, focused in
            isKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
        }
    }

    private func submit() {
        let tokens = text
            .split { $0 == "," || $0 == ";" }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !tokens.isEmpty else { return }
        if let err = onCommitTokens(tokens) {
            localError = err
            return
        }
        text = ""
        localError = nil
    }
}

private struct LiveRouteWhisperView: View {
    @Environment(\.himalayaTheme) private var theme

    let matcher: NoProxyMatcher
    let proxyHost: String
    let socksPort: Int
    let isDirectMode: Bool
    let excludeCount: Int
    let l10n: L10n
    let isDark: Bool
    let increasedContrast: Bool
    let onJumpToCommands: () -> Void

    @State private var probeHostInput: String = "nas.local"
    @FocusState private var isFocused: Bool

    private static let sampleProbeHosts: [RouteSampleItem] = [
        RouteSampleItem(host: "nas.local"),
        RouteSampleItem(host: "127.0.0.1"),
        RouteSampleItem(host: "198.51.100.10"),
        RouteSampleItem(host: "googleapis.com")
    ]

    var body: some View {
        let verdict = evaluateVerdict()
        let activeSample = probeHostInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let barShape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        let barFill = isDark
            ? Color.white.opacity(0.036)
            : Color.black.opacity(0.028)
        let dotColor: Color = switch verdict.tone {
        case .neutral:
            HimalayaColor.textTertiary(isDark)
        case .direct:
            HimalayaColor.statusGreen(isDark)
        case .warning:
            HimalayaColor.statusAmber(isDark)
        case .proxied:
            theme.accent
        }
        let onSelectSample: @MainActor @Sendable (String) -> Void = { host in
            HimalayaHaptics.tap()
            probeHostInput = host
        }

        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 12) {
                HStack(spacing: 10) {
                    Circle()
                        .fill(dotColor)
                        .frame(width: 7, height: 7)
                        .accessibilityHidden(true)

                    TextField("nas.local", text: $probeHostInput)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12, weight: .regular, design: .monospaced))
                        .foregroundStyle(HimalayaColor.textPrimary(isDark))
                        .focused($isFocused)
                        .focusEffectDisabled()
                        .accessibilityLabel(l10n.agParamsProbeInputLabel)
                        .frame(minWidth: 120)
                }

                Spacer(minLength: 10)

                Text(verbatim: verdict.text)
                    .font(.system(size: 11.5, weight: .regular, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(
                        verdict.tone == .warning
                            ? HimalayaColor.statusAmber(isDark)
                            : HimalayaColor.textSecondary(isDark)
                    )
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .padding(.horizontal, 16)
            .frame(height: 44)
            .background(barFill, in: barShape)
            .overlay(
                ZStack {
                    barShape.strokeBorder(
                        isFocused
                            ? theme.accent.opacity(0.45)
                            : (increasedContrast
                                ? HimalayaColor.borderSubtle(isDark, increasedContrast: true)
                                : Color.clear),
                        lineWidth: 1
                    )
                    HimalayaFocusRing(shape: barShape, isVisible: isFocused)
                }
            )

            HStack(alignment: .top, spacing: 10) {
                SpatialFlowLayout(horizontalSpacing: 10, verticalSpacing: 4) {
                    ForEach(Self.sampleProbeHosts) { @Sendable sample in
                        RouteSampleLinkButton(
                            host: sample.host,
                            isActive: activeSample == sample.host,
                            isDark: isDark,
                            onSelect: onSelectSample
                        )
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                SyncedExcludesJumpButton(
                    title: l10n.agParamsSyncedExcludesLink(excludeCount),
                    helpText: l10n.agParamsSyncedExcludesHelp,
                    isDark: isDark,
                    action: onJumpToCommands
                )
                .fixedSize(horizontal: true, vertical: false)
                .layoutPriority(1)
            }
            .padding(.horizontal, 4)
        }
    }

    private func evaluateVerdict() -> RouteWhisperPresentation {
        let trimmedHost = probeHostInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedHost.isEmpty else {
            return RouteWhisperPresentation(tone: .neutral, text: l10n.agParamsProbeEmptyPrompt)
        }

        if isDirectMode {
            return RouteWhisperPresentation(tone: .direct, text: l10n.agParamsProbeDirectMode)
        }

        guard let verdict = matcher.evaluateRoute(host: trimmedHost, proxyHost: proxyHost) else {
            return RouteWhisperPresentation(tone: .neutral, text: l10n.agParamsProbeEmptyPrompt)
        }

        if verdict.isDirect {
            if let excludePattern = verdict.matchedResolverExcludePattern {
                return RouteWhisperPresentation(
                    tone: .direct,
                    text: l10n.agParamsProbeDirectExcluded(excludePattern)
                )
            }
            return RouteWhisperPresentation(
                tone: .warning,
                text: l10n.agParamsProbeDirectUnexcluded
            )
        }

        return RouteWhisperPresentation(
            tone: .proxied,
            text: l10n.agParamsProbeProxied(socksPort)
        )
    }
}

// MARK: - Tab 3 State-Isolated Copyable Command Canvas (Zero Root Re-Eval on Copy Hitstop)

private struct CopyableCommandBlockView: View {
    let title: String
    let code: String
    let copyHelpText: String
    let copiedToast: String
    let isDark: Bool
    let increasedContrast: Bool

    @State private var isCopied: Bool = false
    @State private var copyResetTask: Task<Void, Never>?

    var body: some View {
        let codeShape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        let tonalFill = isDark
            ? Color.white.opacity(0.036)
            : Color.black.opacity(0.028)

        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(title)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(HimalayaColor.textSecondary(isDark))
                    .lineLimit(1)

                Spacer(minLength: 8)

                HimalayaIconButton(
                    systemImage: "doc.on.doc",
                    helpText: copyHelpText,
                    isConfirmed: isCopied
                ) {
                    copyToPasteboard()
                }
            }

            HimalayaScrollView(.horizontal, indicators: .overlay) {
                Text(verbatim: code)
                    .font(.system(size: 11.5, weight: .regular, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(HimalayaColor.textPrimary(isDark))
                    .textSelection(.enabled)
                    .lineSpacing(3.5)
                    .padding(16)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .background(tonalFill, in: codeShape)
            .overlay(
                codeShape.strokeBorder(
                    increasedContrast
                        ? HimalayaColor.borderSubtle(isDark, increasedContrast: true)
                        : Color.clear,
                    lineWidth: 1
                )
            )
        }
        .onDisappear {
            copyResetTask?.cancel()
            copyResetTask = nil
        }
    }

    private func copyToPasteboard() {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(code, forType: .string)

        isCopied = true
        HimalayaToastCenter.shared.show(
            copiedToast,
            tone: .success,
            deduplicationKey: "antigravity.args.copied"
        )

        copyResetTask?.cancel()
        copyResetTask = Task { @MainActor in
            do {
                try await Task.sleep(for: .milliseconds(1200))
            } catch {
                return
            }
            if !Task.isCancelled {
                isCopied = false
            }
        }
    }
}

// MARK: - Tab 2 State-Isolated Advanced Overrides Section

private struct AdvancedOverridesSection: View {
    @Binding var customAppArguments: [String]
    @Binding var customAgyArgumentsText: String
    @Binding var customEnvironment: [String: String]

    let appFlagIssue: AntigravityLaunchOverrideValidationError?
    let cliArgIssue: AntigravityLaunchOverrideValidationError?
    let envIssue: AntigravityLaunchOverrideValidationError?
    let resetToken: UInt64
    let l10n: L10n
    let isDark: Bool
    let increasedContrast: Bool

    @State private var newFlagInput: String = ""
    @State private var flagWarning: AntigravityLaunchOverrideValidationError?
    @State private var newEnvKeyInput: String = ""
    @State private var newEnvValueInput: String = ""
    @State private var envWarning: AntigravityLaunchOverrideValidationError?

    private static let quickAppFlags: [String] = [
        "--new-window",
        "--disable-gpu",
        "--disable-extensions"
    ]

    var body: some View {
        let flagItems = customAppArguments.map { CustomFlagChipItem(flag: $0) }
        let addedFlags = Set(customAppArguments)
        let removeHelpText = l10n.agParamsRemoveItemHelp
        let envEntries = customEnvironment
            .sorted { $0.key.localizedCaseInsensitiveCompare($1.key) == .orderedAscending }
            .map { CustomEnvEntry(key: $0.key, value: $0.value) }
        let onAddQuickFlag: @MainActor @Sendable (String) -> Void = { flag in
            addCustomAppFlag(flag)
        }
        let onRemoveFlag: @MainActor @Sendable (String) -> Void = { flag in
            customAppArguments.removeAll { $0 == flag }
            flagWarning = nil
        }
        let onRemoveEnv: @MainActor @Sendable (String) -> Void = { key in
            customEnvironment.removeValue(forKey: key)
            envWarning = nil
        }

        VStack(alignment: .leading, spacing: 20) {
            // 1. Custom App Flags
            VStack(alignment: .leading, spacing: 10) {
                Text(l10n.agParamsCustomAppArgsLabel)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(HimalayaColor.textSecondary(isDark))

                HStack(spacing: 8) {
                    ForEach(Self.quickAppFlags, id: \.self) { @Sendable flag in
                        QuickAppFlagChip(
                            flag: flag,
                            isAdded: addedFlags.contains(flag),
                            onTap: onAddQuickFlag
                        )
                    }
                }

                HStack(spacing: 8) {
                    TextField(l10n.agParamsCustomAppArgsPlaceholder, text: $newFlagInput)
                        .font(.system(size: 12, design: .monospaced))
                        .himalayaInputChrome(isWarning: flagWarning != nil)
                        .accessibilityLabel(l10n.agParamsCustomAppArgsLabel)
                        .onSubmit {
                            guard HimalayaKeyboardSafety.canHandleCustomKeyEvent() else { return }
                            addCustomAppFlag(newFlagInput)
                        }

                    HimalayaSecondaryButton(l10n.agParamsAddButton) {
                        addCustomAppFlag(newFlagInput)
                    }
                }

                if let activeFlagWarning = flagWarning ?? appFlagIssue {
                    Text(l10n.agParamsOverrideValidationMessage(activeFlagWarning))
                        .font(.system(size: 11.5))
                        .foregroundStyle(HimalayaColor.statusAmber(isDark))
                        .fixedSize(horizontal: false, vertical: true)
                }

                if flagItems.isEmpty {
                    Text(l10n.agParamsNoCustomFlags)
                        .font(.system(size: 11.5))
                        .foregroundStyle(HimalayaColor.textTertiary(isDark))
                } else {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(flagItems) { @Sendable item in
                            RemovableKeyValueRow(
                                text: item.flag,
                                removeHelpText: removeHelpText,
                                isDark: isDark,
                                increasedContrast: increasedContrast
                            ) {
                                onRemoveFlag(item.flag)
                            }
                        }
                    }
                }
            }

            HimalayaRowDivider()

            // 2. Custom CLI Arguments
            VStack(alignment: .leading, spacing: 8) {
                Text(l10n.agParamsCustomCliArgsLabel)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(HimalayaColor.textSecondary(isDark))

                TextField(l10n.agParamsCustomCliArgsPlaceholder, text: $customAgyArgumentsText)
                    .font(.system(size: 12, design: .monospaced))
                    .himalayaInputChrome(isError: cliArgIssue != nil)
                    .accessibilityLabel(l10n.agParamsCustomCliArgsLabel)

                if let cliArgIssue {
                    Text(l10n.agParamsOverrideValidationMessage(cliArgIssue))
                        .font(.system(size: 11.5))
                        .foregroundStyle(HimalayaColor.statusRed(isDark))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            HimalayaRowDivider()

            // 3. Custom Environment Variables
            VStack(alignment: .leading, spacing: 10) {
                Text(l10n.agParamsCustomEnvLabel)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(HimalayaColor.textSecondary(isDark))

                HStack(spacing: 8) {
                    TextField(l10n.agParamsEnvKeyPlaceholder, text: $newEnvKeyInput)
                        .font(.system(size: 12, design: .monospaced))
                        .himalayaInputChrome(isWarning: envWarning != nil)
                        .frame(width: 156)
                        .accessibilityLabel(l10n.agParamsEnvKeyPlaceholder)

                    TextField(l10n.agParamsEnvValuePlaceholder, text: $newEnvValueInput)
                        .font(.system(size: 12, design: .monospaced))
                        .himalayaInputChrome()
                        .accessibilityLabel(l10n.agParamsEnvValuePlaceholder)
                        .onSubmit {
                            guard HimalayaKeyboardSafety.canHandleCustomKeyEvent() else { return }
                            addCustomEnvEntry()
                        }

                    HimalayaSecondaryButton(l10n.agParamsAddButton) {
                        addCustomEnvEntry()
                    }
                }

                if let activeEnvWarning = envWarning ?? envIssue {
                    Text(l10n.agParamsOverrideValidationMessage(activeEnvWarning))
                        .font(.system(size: 11.5))
                        .foregroundStyle(HimalayaColor.statusAmber(isDark))
                        .fixedSize(horizontal: false, vertical: true)
                }

                if envEntries.isEmpty {
                    Text(l10n.agParamsNoCustomEnv)
                        .font(.system(size: 11.5))
                        .foregroundStyle(HimalayaColor.textTertiary(isDark))
                } else {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(envEntries) { @Sendable entry in
                            RemovableKeyValueRow(
                                text: "\(entry.key)=\(entry.value)",
                                removeHelpText: removeHelpText,
                                isDark: isDark,
                                increasedContrast: increasedContrast
                            ) {
                                onRemoveEnv(entry.key)
                            }
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 4)
        .onChange(of: resetToken) { _, _ in
            newFlagInput = ""
            flagWarning = nil
            newEnvKeyInput = ""
            newEnvValueInput = ""
            envWarning = nil
        }
    }

    private func addCustomAppFlag(_ raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if trimmed.unicodeScalars.contains(where: { $0 == "\0" || $0 == "\r" || $0 == "\n" }) {
            flagWarning = .invalidAppArgument(trimmed)
            return
        }
        if AntigravityLaunchOverrides.isProtectedAppFlag(trimmed) {
            flagWarning = .protectedAppFlag(trimmed)
            return
        }
        flagWarning = nil
        if !customAppArguments.contains(trimmed) {
            customAppArguments.append(trimmed)
        }
        if raw == newFlagInput {
            newFlagInput = ""
        }
    }

    private func addCustomEnvEntry() {
        let trimmedKey = newEnvKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let value = newEnvValueInput
        guard !trimmedKey.isEmpty else { return }
        if !AntigravityLaunchOverrides.isValidEnvironmentKey(trimmedKey) {
            envWarning = .invalidEnvironmentKey(trimmedKey)
            return
        }
        if AntigravityLaunchOverrides.isProtectedEnvironmentKey(trimmedKey) {
            envWarning = .protectedEnvironmentKey(trimmedKey)
            return
        }
        if value.unicodeScalars.contains(where: { $0 == "\0" || $0 == "\r" || $0 == "\n" }) {
            envWarning = .invalidEnvironmentValue(key: trimmedKey)
            return
        }
        envWarning = nil
        customEnvironment[trimmedKey] = value
        newEnvKeyInput = ""
        newEnvValueInput = ""
    }
}

// MARK: - Spatial Minimalist Subviews (DisplayLink-Safe, Focus-Ring Paired)

private struct SpatialUnderlineTabButton: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let tab: LaunchParametersTab
    let title: String
    let isSelected: Bool
    let hasIssue: Bool
    let isDark: Bool
    let namespace: Namespace.ID
    let onSelect: @MainActor @Sendable (LaunchParametersTab) -> Void

    @State private var isHovered = false
    @State private var isKeyboardFocused = false
    @FocusState private var isFocused: Bool

    nonisolated init(
        tab: LaunchParametersTab,
        title: String,
        isSelected: Bool,
        hasIssue: Bool,
        isDark: Bool,
        namespace: Namespace.ID,
        onSelect: @escaping @MainActor @Sendable (LaunchParametersTab) -> Void
    ) {
        self.tab = tab
        self.title = title
        self.isSelected = isSelected
        self.hasIssue = hasIssue
        self.isDark = isDark
        self.namespace = namespace
        self.onSelect = onSelect
    }

    var body: some View {
        let focusShape = RoundedRectangle(cornerRadius: 6, style: .continuous)

        Button {
            onSelect(tab)
        } label: {
            VStack(spacing: 6) {
                HStack(spacing: 4) {
                    Text(title)
                        .font(.system(size: 12.5, weight: isSelected ? .semibold : .medium))
                        .foregroundStyle(
                            (isSelected || isHovered)
                                ? HimalayaColor.textPrimary(isDark)
                                : HimalayaColor.textSecondary(isDark)
                        )
                        .fixedSize(horizontal: true, vertical: false)

                    if hasIssue {
                        Circle()
                            .fill(HimalayaColor.statusRed(isDark))
                            .frame(width: 5, height: 5)
                            .accessibilityHidden(true)
                    }
                }

                ZStack {
                    Color.clear.frame(height: 1.5)
                    if isSelected {
                        Capsule(style: .circular)
                            .fill(HimalayaColor.textPrimary(isDark))
                            .frame(height: 1.5)
                            .matchedGeometryEffect(id: "spatialLaunchTabUnderline", in: namespace)
                    }
                }
            }
            .padding(.horizontal, 4)
            .padding(.top, 4)
            .overlay(
                HimalayaFocusRing(shape: focusShape, isVisible: isKeyboardFocused)
            )
            .frame(minHeight: 32)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .focused($isFocused)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: isHovered)
        .onHover { hovering in
            isHovered = hovering
        }
        .onChange(of: isFocused) { _, focused in
            isKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
        }
    }
}

private struct SpatialStrategyModeCard: View {
    @Environment(\.himalayaTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let title: String
    let caption: String
    let isActive: Bool
    let isDisabled: Bool
    let isDark: Bool
    let increasedContrast: Bool
    let action: () -> Void

    @State private var isHovered = false
    @State private var isKeyboardFocused = false
    @FocusState private var isFocused: Bool

    var body: some View {
        let cardShape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        let effectiveHovered = isHovered && !isDisabled
        let inactiveFill = isDark
            ? Color.white.opacity(effectiveHovered ? 0.048 : 0.026)
            : Color.black.opacity(effectiveHovered ? 0.042 : 0.022)
        let activeBaseFill = theme.accent.opacity(isDark ? 0.095 : 0.055)
        let auraColor = theme.accent.opacity(isDark ? 0.17 : 0.13)
        let borderColor: Color = if isActive {
            theme.accent.opacity(increasedContrast ? 0.70 : 0.44)
        } else {
            HimalayaColor.borderSubtle(isDark, increasedContrast: increasedContrast)
                .opacity(increasedContrast ? 1.0 : 0.72)
        }

        Button(action: action) {
            VStack(alignment: .leading, spacing: 7) {
                HStack(alignment: .center, spacing: 8) {
                    Text(title)
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(HimalayaColor.textPrimary(isDark))
                        .lineLimit(1)

                    Spacer(minLength: 6)

                    Circle()
                        .fill(isActive ? theme.accent : Color.clear)
                        .frame(width: 7, height: 7)
                        .accessibilityHidden(true)
                }

                Text(caption)
                    .font(.system(size: 11.5, weight: .regular))
                    .foregroundStyle(HimalayaColor.textSecondary(isDark))
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                ZStack {
                    cardShape.fill(isActive ? activeBaseFill : inactiveFill)
                    if isActive {
                        cardShape.fill(
                            RadialGradient(
                                colors: [auraColor, Color.clear],
                                center: UnitPoint(x: 0.18, y: 0.0),
                                startRadius: 6,
                                endRadius: 165
                            )
                        )
                    }
                }
            )
            .overlay(
                ZStack {
                    cardShape.strokeBorder(borderColor, lineWidth: 1)
                    HimalayaFocusRing(shape: cardShape, isVisible: isKeyboardFocused)
                }
            )
            .contentShape(cardShape)
        }
        .buttonStyle(HimalayaPressButtonStyle())
        .focusEffectDisabled()
        .focused($isFocused)
        .disabled(isDisabled)
        .opacity(isDisabled ? HimalayaOpacity.disabled : 1.0)
        .accessibilityAddTraits(isActive ? .isSelected : [])
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: effectiveHovered)
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: isActive)
        .onHover { hovering in
            isHovered = hovering && !isDisabled
        }
        .onChange(of: isFocused) { _, focused in
            isKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
        }
    }
}

private struct BypassRuleTokenChip: View {
    @Environment(\.himalayaTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let rule: String
    let isLoopback: Bool
    let isEditable: Bool
    let removeHelpText: String
    let isDark: Bool
    let increasedContrast: Bool
    let onRemove: @MainActor @Sendable () -> Void

    @State private var isHovered = false
    @State private var isRemoveHovered = false
    @State private var isKeyboardFocused = false
    @FocusState private var isFocused: Bool

    nonisolated init(
        rule: String,
        isLoopback: Bool,
        isEditable: Bool,
        removeHelpText: String,
        isDark: Bool,
        increasedContrast: Bool,
        onRemove: @escaping @MainActor @Sendable () -> Void
    ) {
        self.rule = rule
        self.isLoopback = isLoopback
        self.isEditable = isEditable
        self.removeHelpText = removeHelpText
        self.isDark = isDark
        self.increasedContrast = increasedContrast
        self.onRemove = onRemove
    }

    var body: some View {
        let capsule = Capsule(style: .circular)
        let fill: Color = if isLoopback {
            isDark
                ? Color.white.opacity(isHovered ? 0.095 : 0.055)
                : Color.black.opacity(isHovered ? 0.075 : 0.042)
        } else {
            theme.accent.opacity(
                isDark
                    ? (isHovered ? 0.19 : 0.125)
                    : (isHovered ? 0.135 : 0.085)
            )
        }

        HStack(spacing: 6) {
            Text(verbatim: rule)
                .font(.system(size: 11.5, weight: .regular, design: .monospaced))
                .foregroundStyle(HimalayaColor.textPrimary(isDark))
                .lineLimit(1)
                .truncationMode(.middle)

            if isEditable {
                Button {
                    onRemove()
                } label: {
                    HimalayaIcon("xmark", size: 8.5)
                        .foregroundStyle(
                            isRemoveHovered
                                ? HimalayaColor.textPrimary(isDark)
                                : HimalayaColor.textTertiary(isDark)
                        )
                        .frame(width: 16, height: 16)
                        .overlay(
                            HimalayaFocusRing(shape: Circle(), isVisible: isKeyboardFocused)
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
                .focused($isFocused)
                .accessibilityLabel(removeHelpText)
                .help(removeHelpText)
                .onHover { hovering in
                    isRemoveHovered = hovering
                }
                .onChange(of: isFocused) { _, focused in
                    isKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
                }
            }
        }
        .padding(.leading, 11)
        .padding(.trailing, isEditable ? 6 : 11)
        .frame(height: 27)
        .background(fill, in: capsule)
        .overlay(
            capsule.strokeBorder(
                increasedContrast
                    ? HimalayaColor.borderSubtle(isDark, increasedContrast: true)
                    : Color.clear,
                lineWidth: 1
            )
        )
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: isHovered)
        .onHover { hovering in
            isHovered = hovering
        }
    }
}

private struct OverflowRulesPillButton: View {
    @Environment(\.himalayaTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let title: String
    let isEditable: Bool
    let isDark: Bool
    let increasedContrast: Bool
    let action: () -> Void

    @State private var isHovered = false
    @State private var isKeyboardFocused = false
    @FocusState private var isFocused: Bool

    var body: some View {
        let capsule = Capsule(style: .circular)
        let effectiveHovered = isHovered && isEditable
        let fill = isDark
            ? Color.white.opacity(effectiveHovered ? 0.11 : 0.065)
            : Color.black.opacity(effectiveHovered ? 0.085 : 0.05)

        Button(action: action) {
            Text(title)
                .font(.system(size: 11.5, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(isEditable ? theme.accent : HimalayaColor.textSecondary(isDark))
                .lineLimit(1)
                .padding(.horizontal, 11)
                .frame(height: 27)
                .background(fill, in: capsule)
                .overlay(
                    ZStack {
                        capsule.strokeBorder(
                            increasedContrast
                                ? HimalayaColor.borderSubtle(isDark, increasedContrast: true)
                                : Color.clear,
                            lineWidth: 1
                        )
                        HimalayaFocusRing(shape: capsule, isVisible: isKeyboardFocused)
                    }
                )
                .contentShape(capsule)
        }
        .buttonStyle(HimalayaPressButtonStyle())
        .focusEffectDisabled()
        .focused($isFocused)
        .disabled(!isEditable)
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: effectiveHovered)
        .onHover { hovering in
            isHovered = hovering && isEditable
        }
        .onChange(of: isFocused) { _, focused in
            isKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
        }
    }
}

private struct RawNoProxyEditorBox: View {
    @Environment(\.himalayaTheme) private var theme

    @Binding var text: String
    let placeholder: String
    let accessibilityLabel: String
    let hasError: Bool
    let isDark: Bool
    let increasedContrast: Bool

    @FocusState private var isFocused: Bool

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        let fill = isDark ? Color.white.opacity(0.036) : Color.black.opacity(0.028)
        let strokeColor: Color = if hasError {
            HimalayaColor.statusRed(isDark).opacity(0.75)
        } else if isFocused {
            theme.accent.opacity(0.65)
        } else {
            HimalayaColor.borderSubtle(isDark, increasedContrast: increasedContrast)
        }

        TextField(placeholder, text: $text, axis: .vertical)
            .textFieldStyle(.plain)
            .font(.system(size: 12, weight: .regular, design: .monospaced))
            .foregroundStyle(HimalayaColor.textPrimary(isDark))
            .lineLimit(3...6)
            .focused($isFocused)
            .focusEffectDisabled()
            .accessibilityLabel(accessibilityLabel)
            .padding(14)
            .background(fill, in: shape)
            .overlay(
                ZStack {
                    shape.strokeBorder(strokeColor, lineWidth: 1)
                    HimalayaFocusRing(shape: shape, isVisible: isFocused)
                }
            )
    }
}

private struct RouteSampleLinkButton: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let host: String
    let isActive: Bool
    let isDark: Bool
    let onSelect: @MainActor @Sendable (String) -> Void

    @State private var isHovered = false
    @State private var isKeyboardFocused = false
    @FocusState private var isFocused: Bool

    nonisolated init(
        host: String,
        isActive: Bool,
        isDark: Bool,
        onSelect: @escaping @MainActor @Sendable (String) -> Void
    ) {
        self.host = host
        self.isActive = isActive
        self.isDark = isDark
        self.onSelect = onSelect
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 5, style: .continuous)

        Button {
            onSelect(host)
        } label: {
            Text(verbatim: host)
                .font(.system(size: 11, weight: .regular, design: .monospaced))
                .foregroundStyle(
                    (isActive || isHovered)
                        ? HimalayaColor.textPrimary(isDark)
                        : HimalayaColor.textTertiary(isDark)
                )
                .underline(isActive, color: HimalayaColor.textSecondary(isDark))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .padding(.vertical, 3)
                .padding(.horizontal, 2)
                .overlay(
                    HimalayaFocusRing(shape: shape, isVisible: isKeyboardFocused)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .focused($isFocused)
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: isHovered)
        .onHover { hovering in
            isHovered = hovering
        }
        .onChange(of: isFocused) { _, focused in
            isKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
        }
    }
}

private struct SyncedExcludesJumpButton: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let title: String
    let helpText: String
    let isDark: Bool
    let action: () -> Void

    @State private var isHovered = false
    @State private var isKeyboardFocused = false
    @FocusState private var isFocused: Bool

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)

        Button(action: action) {
            HStack(spacing: 4) {
                Text(title)
                    .font(.system(size: 11.5, weight: .regular))
                    .monospacedDigit()
                    .lineLimit(1)
                HimalayaIcon("arrow.up.right", size: 9.5)
                    .accessibilityHidden(true)
            }
            .foregroundStyle(
                isHovered
                    ? HimalayaColor.textPrimary(isDark)
                    : HimalayaColor.textTertiary(isDark)
            )
            .padding(.horizontal, 4)
            .padding(.vertical, 3)
            .overlay(
                HimalayaFocusRing(shape: shape, isVisible: isKeyboardFocused)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(HimalayaPressButtonStyle())
        .focusEffectDisabled()
        .focused($isFocused)
        .help(helpText)
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: isHovered)
        .onHover { hovering in
            isHovered = hovering
        }
        .onChange(of: isFocused) { _, focused in
            isKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
        }
    }
}

private struct QuietTextActionButton: View {
    @Environment(\.himalayaTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let title: String
    let isAccent: Bool
    let isDark: Bool
    let action: () -> Void

    @State private var isHovered = false
    @State private var isKeyboardFocused = false
    @FocusState private var isFocused: Bool

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
        let fgColor: Color = if isAccent {
            theme.accent.opacity(isHovered ? 0.82 : 1.0)
        } else if isHovered {
            HimalayaColor.textPrimary(isDark)
        } else {
            HimalayaColor.textSecondary(isDark)
        }

        Button(action: action) {
            Text(title)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(fgColor)
                .fixedSize(horizontal: true, vertical: false)
                .padding(.horizontal, 6)
                .padding(.vertical, 4)
                .overlay(
                    HimalayaFocusRing(shape: shape, isVisible: isKeyboardFocused)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(HimalayaPressButtonStyle())
        .focusEffectDisabled()
        .focused($isFocused)
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: isHovered)
        .onHover { hovering in
            isHovered = hovering
        }
        .onChange(of: isFocused) { _, focused in
            isKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
        }
    }
}

private struct AdvancedOverridesDisclosureRow: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let title: String
    let badgeText: String?
    let hasIssue: Bool
    let isExpanded: Bool
    let isDark: Bool
    let increasedContrast: Bool
    let action: () -> Void

    @State private var isHovered = false
    @State private var isKeyboardFocused = false
    @FocusState private var isFocused: Bool

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        let bgFill = isDark
            ? Color.white.opacity(isHovered ? 0.055 : 0.03)
            : Color.black.opacity(isHovered ? 0.045 : 0.024)

        Button(action: action) {
            HStack(spacing: 10) {
                HimalayaIcon("chevron.right", size: 10.5)
                    .foregroundStyle(HimalayaColor.textTertiary(isDark))
                    .rotationEffect(.degrees(isExpanded ? 90 : 0))
                    .animation(HimalayaMotion.standard(reduceMotion: reduceMotion), value: isExpanded)
                    .accessibilityHidden(true)

                Text(title)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(HimalayaColor.textPrimary(isDark))
                    .lineLimit(1)

                if hasIssue {
                    Circle()
                        .fill(HimalayaColor.statusRed(isDark))
                        .frame(width: 6, height: 6)
                        .accessibilityHidden(true)
                }

                Spacer(minLength: 8)

                if let badgeText {
                    Text(badgeText)
                        .font(.system(size: 11.5, weight: .regular, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(HimalayaColor.textSecondary(isDark))
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 14)
            .frame(minHeight: 44)
            .background(bgFill, in: shape)
            .overlay(
                ZStack {
                    shape.strokeBorder(
                        increasedContrast
                            ? HimalayaColor.borderSubtle(isDark, increasedContrast: true)
                            : Color.clear,
                        lineWidth: 1
                    )
                    HimalayaFocusRing(shape: shape, isVisible: isKeyboardFocused)
                }
            )
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .focused($isFocused)
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: isHovered)
        .onHover { hovering in
            isHovered = hovering
        }
        .onChange(of: isFocused) { _, focused in
            isKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
        }
    }
}

// MARK: - DisplayLink-Safe Supporting Row Views

private struct AppPathMenuOption: View {
    let path: String
    let onSelect: @MainActor @Sendable (String?) -> Void

    nonisolated init(path: String, onSelect: @escaping @MainActor @Sendable (String?) -> Void) {
        self.path = path
        self.onSelect = onSelect
    }

    var body: some View {
        Button(path) {
            onSelect(path)
        }
    }
}

private struct TerminalPreferenceMenuOption: View {
    let preference: AgyTerminalPreference
    let title: String
    let onSelect: @MainActor @Sendable (AgyTerminalPreference) -> Void

    nonisolated init(
        preference: AgyTerminalPreference,
        title: String,
        onSelect: @escaping @MainActor @Sendable (AgyTerminalPreference) -> Void
    ) {
        self.preference = preference
        self.title = title
        self.onSelect = onSelect
    }

    var body: some View {
        Button(title) {
            onSelect(preference)
        }
    }
}

private struct QuickAppFlagChip: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let flag: String
    let isAdded: Bool
    let onTap: @MainActor @Sendable (String) -> Void

    @State private var isHovered = false
    @State private var isKeyboardFocused = false
    @FocusState private var isFocused: Bool

    nonisolated init(
        flag: String,
        isAdded: Bool,
        onTap: @escaping @MainActor @Sendable (String) -> Void
    ) {
        self.flag = flag
        self.isAdded = isAdded
        self.onTap = onTap
    }

    var body: some View {
        let isDark = colorScheme == .dark
        let increasedContrast = colorSchemeContrast == .increased
        let shape = Capsule(style: .circular)
        let effectiveHovered = isHovered && !isAdded
        let fill = isDark
            ? Color.white.opacity(effectiveHovered ? 0.095 : 0.055)
            : Color.black.opacity(effectiveHovered ? 0.075 : 0.042)

        Button {
            HimalayaHaptics.tap()
            onTap(flag)
        } label: {
            Text(verbatim: isAdded ? "✓ \(flag)" : "+ \(flag)")
                .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                .foregroundStyle(isAdded ? HimalayaColor.statusGreen(isDark) : HimalayaColor.textPrimary(isDark))
                .padding(.horizontal, 10)
                .frame(height: 26)
                .background(fill, in: shape)
                .overlay(
                    ZStack {
                        shape.strokeBorder(
                            increasedContrast
                                ? HimalayaColor.borderControl(isDark, increasedContrast: true)
                                : Color.clear,
                            lineWidth: 1
                        )
                        HimalayaFocusRing(shape: shape, isVisible: isKeyboardFocused)
                    }
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(HimalayaPressButtonStyle())
        .focusEffectDisabled()
        .focused($isFocused)
        .disabled(isAdded)
        .opacity(isAdded ? 0.72 : 1.0)
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: effectiveHovered)
        .onHover { hovering in
            isHovered = hovering && !isAdded
        }
        .onChange(of: isFocused) { _, focused in
            isKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
        }
    }
}

private struct RemovableKeyValueRow: View {
    let text: String
    let removeHelpText: String
    let isDark: Bool
    let increasedContrast: Bool
    let onRemove: @MainActor @Sendable () -> Void

    nonisolated init(
        text: String,
        removeHelpText: String,
        isDark: Bool,
        increasedContrast: Bool,
        onRemove: @escaping @MainActor @Sendable () -> Void
    ) {
        self.text = text
        self.removeHelpText = removeHelpText
        self.isDark = isDark
        self.increasedContrast = increasedContrast
        self.onRemove = onRemove
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        let fill = isDark ? Color.white.opacity(0.036) : Color.black.opacity(0.028)

        HStack(spacing: 8) {
            Text(verbatim: text)
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(HimalayaColor.textPrimary(isDark))
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)

            HimalayaIconButton(
                systemImage: "xmark",
                helpText: removeHelpText,
                action: onRemove
            )
        }
        .padding(.leading, 12)
        .padding(.trailing, 4)
        .frame(height: 36)
        .background(fill, in: shape)
        .overlay(
            shape.strokeBorder(
                increasedContrast
                    ? HimalayaColor.borderSubtle(isDark, increasedContrast: true)
                    : Color.clear,
                lineWidth: 1
            )
        )
    }
}
