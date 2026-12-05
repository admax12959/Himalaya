import AppKit
import HimalayaCore
import HimalayaDesign
import HimalayaInfra
import SwiftUI

private enum LaunchParametersTab: String, CaseIterable, Sendable, Equatable, Hashable {
    case basic
    case flagsAndEnv
    case effectiveCommands
}

private enum ArgumentsCopyTarget: Equatable, Sendable {
    case none
    case appCommand
    case cliCommand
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

private struct CustomEnvEntry: Identifiable, Equatable, Sendable {
    let key: String
    let value: String
    var id: String { key }
}

private struct CustomFlagChipItem: Identifiable, Equatable, Sendable {
    let flag: String
    var id: String { flag }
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

    @State private var activeTab: LaunchParametersTab = .basic
    @State private var draft: LaunchParametersDraft
    @State private var newFlagInput: String = ""
    @State private var flagWarning: AntigravityLaunchOverrideValidationError?
    @State private var newEnvKeyInput: String = ""
    @State private var newEnvValueInput: String = ""
    @State private var envWarning: AntigravityLaunchOverrideValidationError?
    @State private var copiedTarget: ArgumentsCopyTarget = .none
    @State private var copyResetTask: Task<Void, Never>?

    private static let quickAppFlags: [String] = [
        "--new-window",
        "--disable-gpu",
        "--disable-extensions"
    ]

    public init(
        viewModel: AntigravityViewModel,
        l10n: L10n,
        onClose: @escaping () -> Void
    ) {
        let cfg = viewModel.proxyHub.config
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
        self._draft = State(initialValue: LaunchParametersDraft(from: cfg))
    }

    public init(
        config: ProxyConfig,
        sourceAppPath: String,
        agyCLIPath: String? = nil,
        l10n: L10n,
        onClose: @escaping () -> Void
    ) {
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
        self._draft = State(initialValue: LaunchParametersDraft(from: config))
    }

    public var body: some View {
        let isDark = colorScheme == .dark
        let increasedContrast = colorSchemeContrast == .increased
        let previewConfig = draft.materializedConfig(base: baseConfig)
        let validationIssues = validateDraft(previewConfig: previewConfig)
        let initialDraft = LaunchParametersDraft(from: baseConfig)
        let isDirty = draft != initialDraft
        let isEditable = onSave != nil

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
                        flagWarning = nil
                        envWarning = nil
                        onResetDefaults?()
                    }
                }
            },
            primaryFooter: {
                if let onSave {
                    HimalayaPrimaryButton(
                        l10n.save,
                        isDisabled: !validationIssues.isEmpty || !isDirty
                    ) {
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
        ) {
            HStack(spacing: 10) {
                HimalayaSegmentedControl(
                    options: [
                        HimalayaSegmentedOption(.basic, title: l10n.agParamsTabBasic),
                        HimalayaSegmentedOption(.flagsAndEnv, title: l10n.agParamsTabFlags),
                        HimalayaSegmentedOption(.effectiveCommands, title: l10n.agParamsTabPreview)
                    ],
                    selection: $activeTab
                )

                Spacer(minLength: 8)

                if isDirty {
                    HimalayaBadge(l10n.agParamsModifiedBadge, tone: .accent)
                }
            }

            switch activeTab {
            case .basic:
                basicTabContent(
                    isDark: isDark,
                    noProxyIssue: firstNoProxyIssue(in: validationIssues),
                    cliPathIssue: firstCLIPathIssue(in: validationIssues)
                )
            case .flagsAndEnv:
                flagsAndEnvTabContent(
                    isDark: isDark,
                    increasedContrast: increasedContrast,
                    validationIssues: validationIssues
                )
            case .effectiveCommands:
                effectiveCommandsTabContent(
                    previewConfig: previewConfig,
                    isDark: isDark,
                    increasedContrast: increasedContrast
                )
            }
        }
        .onDisappear {
            copyResetTask?.cancel()
            copyResetTask = nil
        }
    }

    // MARK: - Tab 1: Basic

    @ViewBuilder
    private func basicTabContent(
        isDark: Bool,
        noProxyIssue: AntigravityLaunchOverrideValidationError?,
        cliPathIssue: AntigravityLaunchOverrideValidationError?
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
        let sheetL10n = l10n
        let apps = discoveredApps

        ConcentricCard {
            VStack(alignment: .leading, spacing: 6) {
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
            }
        }

        ConcentricCard {
            VStack(alignment: .leading, spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(l10n.agParamsCliPathLabel)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(HimalayaColor.textSecondary(isDark))

                    TextField(cliPlaceholder, text: $draft.customAgyPath)
                        .font(.system(size: 12.5, design: .monospaced))
                        .himalayaInputChrome(isError: cliPathIssue != nil)
                        .accessibilityLabel(l10n.agParamsCliPathLabel)

                    if let cliPathIssue {
                        Text(l10n.agParamsOverrideValidationMessage(cliPathIssue))
                            .font(.system(size: 11.5))
                            .foregroundStyle(HimalayaColor.statusRed(isDark))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                HimalayaRowDivider()

                VStack(alignment: .leading, spacing: 4) {
                    Text(l10n.agParamsNoProxyLabel)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(HimalayaColor.textSecondary(isDark))

                    TextField(ProxyConfig.defaultNoProxy, text: $draft.noProxy)
                        .font(.system(size: 12.5, design: .monospaced))
                        .himalayaInputChrome(isError: noProxyIssue != nil)
                        .accessibilityLabel(l10n.agParamsNoProxyLabel)

                    if let noProxyIssue {
                        Text(l10n.agParamsOverrideValidationMessage(noProxyIssue))
                            .font(.system(size: 11.5))
                            .foregroundStyle(HimalayaColor.statusRed(isDark))
                            .fixedSize(horizontal: false, vertical: true)
                    } else {
                        Text(l10n.proxyNoProxyHint)
                            .font(.system(size: 11.5))
                            .foregroundStyle(HimalayaColor.textTertiary(isDark))
                            .lineLimit(1)
                    }
                }
            }
            .padding(.horizontal, 4)
            .padding(.vertical, 4)
        }
    }

    // MARK: - Tab 2: Flags & Env

    @ViewBuilder
    private func flagsAndEnvTabContent(
        isDark: Bool,
        increasedContrast: Bool,
        validationIssues: [AntigravityLaunchOverrideValidationError]
    ) -> some View {
        let flagItems = draft.customAppArguments.map { CustomFlagChipItem(flag: $0) }
        let addedFlags = Set(draft.customAppArguments)
        let removeHelpText = l10n.agParamsRemoveItemHelp
        let envEntries = draft.customEnvironment
            .sorted { $0.key.localizedCaseInsensitiveCompare($1.key) == .orderedAscending }
            .map { CustomEnvEntry(key: $0.key, value: $0.value) }
        let onAddQuickFlag: @MainActor @Sendable (String) -> Void = { flag in
            addCustomAppFlag(flag)
        }
        let onRemoveFlag: @MainActor @Sendable (String) -> Void = { flag in
            draft.customAppArguments.removeAll { $0 == flag }
            flagWarning = nil
        }
        let onRemoveEnv: @MainActor @Sendable (String) -> Void = { key in
            draft.customEnvironment.removeValue(forKey: key)
            envWarning = nil
        }

        // 1. Custom App Flags
        ConcentricCard {
            VStack(alignment: .leading, spacing: 10) {
                Text(l10n.agParamsCustomAppArgsLabel)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(HimalayaColor.textSecondary(isDark))

                HStack(spacing: 6) {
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
                        .font(.system(size: 12.5, design: .monospaced))
                        .himalayaInputChrome(isWarning: flagWarning != nil)
                        .accessibilityLabel(l10n.agParamsCustomAppArgsLabel)
                        .onSubmit {
                            addCustomAppFlag(newFlagInput)
                        }

                    HimalayaSecondaryButton(l10n.agParamsAddButton) {
                        addCustomAppFlag(newFlagInput)
                    }
                }

                if let activeFlagWarning = flagWarning ?? firstAppFlagIssue(in: validationIssues) {
                    Text(l10n.agParamsOverrideValidationMessage(activeFlagWarning))
                        .font(.system(size: 11.5))
                        .foregroundStyle(HimalayaColor.statusAmber(isDark))
                        .fixedSize(horizontal: false, vertical: true)
                }

                if flagItems.isEmpty {
                    Text(l10n.agParamsNoCustomFlags)
                        .font(.system(size: 12))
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
            .padding(.horizontal, 4)
            .padding(.vertical, 4)
        }

        // 2. Custom CLI Arguments
        ConcentricCard {
            VStack(alignment: .leading, spacing: 6) {
                Text(l10n.agParamsCustomCliArgsLabel)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(HimalayaColor.textSecondary(isDark))

                TextField(l10n.agParamsCustomCliArgsPlaceholder, text: $draft.customAgyArgumentsText)
                    .font(.system(size: 12.5, design: .monospaced))
                    .himalayaInputChrome(isError: firstCLIArgIssue(in: validationIssues) != nil)
                    .accessibilityLabel(l10n.agParamsCustomCliArgsLabel)

                if let cliArgIssue = firstCLIArgIssue(in: validationIssues) {
                    Text(l10n.agParamsOverrideValidationMessage(cliArgIssue))
                        .font(.system(size: 11.5))
                        .foregroundStyle(HimalayaColor.statusRed(isDark))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.horizontal, 4)
            .padding(.vertical, 4)
        }

        // 3. Custom Environment Variables
        ConcentricCard {
            VStack(alignment: .leading, spacing: 10) {
                Text(l10n.agParamsCustomEnvLabel)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(HimalayaColor.textSecondary(isDark))

                HStack(spacing: 8) {
                    TextField(l10n.agParamsEnvKeyPlaceholder, text: $newEnvKeyInput)
                        .font(.system(size: 12.5, design: .monospaced))
                        .himalayaInputChrome(isWarning: envWarning != nil)
                        .frame(width: 164)
                        .accessibilityLabel(l10n.agParamsEnvKeyPlaceholder)

                    TextField(l10n.agParamsEnvValuePlaceholder, text: $newEnvValueInput)
                        .font(.system(size: 12.5, design: .monospaced))
                        .himalayaInputChrome()
                        .accessibilityLabel(l10n.agParamsEnvValuePlaceholder)
                        .onSubmit {
                            addCustomEnvEntry()
                        }

                    HimalayaSecondaryButton(l10n.agParamsAddButton) {
                        addCustomEnvEntry()
                    }
                }

                if let activeEnvWarning = envWarning ?? firstEnvIssue(in: validationIssues) {
                    Text(l10n.agParamsOverrideValidationMessage(activeEnvWarning))
                        .font(.system(size: 11.5))
                        .foregroundStyle(HimalayaColor.statusAmber(isDark))
                        .fixedSize(horizontal: false, vertical: true)
                }

                if envEntries.isEmpty {
                    Text(l10n.agParamsNoCustomEnv)
                        .font(.system(size: 12))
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
            .padding(.horizontal, 4)
            .padding(.vertical, 4)
        }
    }

    // MARK: - Tab 3: Effective Command Preview

    @ViewBuilder
    private func effectiveCommandsTabContent(
        previewConfig: ProxyConfig,
        isDark: Bool,
        increasedContrast: Bool
    ) -> some View {
        let preview = buildEffectiveCommandPreview(for: previewConfig)
        let displayAppPath = draft.selectedSourceAppPath
            ?? discoveredApps.first?.path
            ?? "/Applications/Antigravity.app"

        switch preview {
        case .failed(let message):
            HimalayaErrorCardView(
                summary: message,
                showDetailsLabel: l10n.showDetails,
                hideDetailsLabel: l10n.hideDetails,
                copyHelpText: l10n.copyAction
            )

        case .ready(let payload):
            codeSection(
                title: l10n.agParamsEffectiveAppCmd,
                code: payload.appCommand,
                copyHelpText: l10n.agParamsCopyAppCmdHelp,
                target: .appCommand,
                isDark: isDark,
                increasedContrast: increasedContrast
            )

            codeSection(
                title: l10n.agParamsEffectiveCliCmd,
                code: payload.cliCommand,
                copyHelpText: l10n.agAgyCopyCommandHelp,
                target: .cliCommand,
                isDark: isDark,
                increasedContrast: increasedContrast
            )

            HStack(alignment: .top, spacing: 8) {
                HimalayaIcon("checkmark.shield.fill", size: 13)
                    .foregroundStyle(HimalayaColor.statusGreen(isDark))
                    .padding(.top, 1)
                    .accessibilityHidden(true)

                Text(l10n.argsComplianceNotice(displayAppPath))
                    .font(.system(size: 12))
                    .foregroundStyle(HimalayaColor.textSecondary(isDark))
                    .lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.top, 2)
        }
    }

    @ViewBuilder
    private func codeSection(
        title: String,
        code: String,
        copyHelpText: String,
        target: ArgumentsCopyTarget,
        isDark: Bool,
        increasedContrast: Bool
    ) -> some View {
        let codeShape = RoundedRectangle(cornerRadius: HimalayaRadius.cardInner, style: .continuous)

        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(HimalayaColor.textSecondary(isDark))
                    .lineLimit(1)

                Spacer(minLength: 8)

                HimalayaIconButton(
                    systemImage: "doc.on.doc",
                    helpText: copyHelpText,
                    isConfirmed: copiedTarget == target
                ) {
                    copyToPasteboard(code, target: target)
                }
            }

            HimalayaScrollView(.horizontal, indicators: .overlay) {
                Text(verbatim: code)
                    .font(.system(size: 11.5, weight: .regular, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(HimalayaColor.textPrimary(isDark))
                    .textSelection(.enabled)
                    .lineSpacing(3)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .background(HimalayaColor.inputSurface(isDark), in: codeShape)
            .overlay(
                codeShape.strokeBorder(
                    HimalayaColor.borderSubtle(isDark, increasedContrast: increasedContrast),
                    lineWidth: 1
                )
            )
        }
    }

    // MARK: - Actions & Validation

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
        if !draft.customAppArguments.contains(trimmed) {
            draft.customAppArguments.append(trimmed)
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
        draft.customEnvironment[trimmedKey] = value
        newEnvKeyInput = ""
        newEnvValueInput = ""
    }

    private func validateDraft(previewConfig: ProxyConfig) -> [AntigravityLaunchOverrideValidationError] {
        var issues = previewConfig.antigravityLaunchValidationIssues()
        let matcher = NoProxyMatcher(raw: previewConfig.noProxy)
        if let broadViolation = DirectOriginalEngine.firstProtectedNoProxyViolation(matcher: matcher) {
            let err = AntigravityLaunchOverrideValidationError.protectedNoProxyHost(broadViolation)
            if !issues.contains(err) {
                issues.insert(err, at: 0)
            }
        }
        return issues
    }

    private func firstNoProxyIssue(in issues: [AntigravityLaunchOverrideValidationError]) -> AntigravityLaunchOverrideValidationError? {
        issues.first {
            if case .protectedNoProxyHost = $0 { return true }
            return false
        }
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

    private func buildEffectiveCommandPreview(for config: ProxyConfig) -> EffectiveCommandPreviewState {
        do {
            let params = try DirectOriginalEngine.buildLaunchParameters(config: config)
            let appPath = draft.selectedSourceAppPath
                ?? discoveredApps.first?.path
                ?? "/Applications/Antigravity.app"
            let execPath = resolvedExecutablePath(for: appPath)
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

    private func resolvedExecutablePath(for appPath: String) -> String {
        let appURL = URL(fileURLWithPath: appPath, isDirectory: true)
        if let execURL = Bundle(url: appURL)?.executableURL {
            return execURL.standardizedFileURL.path
        }
        return "\(appPath)/Contents/MacOS/Antigravity"
    }

    private func copyToPasteboard(_ text: String, target: ArgumentsCopyTarget) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)

        copiedTarget = target
        HimalayaToastCenter.shared.show(
            l10n.copiedToast,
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
            if !Task.isCancelled && copiedTarget == target {
                copiedTarget = .none
            }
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
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
        let effectiveHovered = isHovered && !isAdded

        Button {
            HimalayaHaptics.tap()
            onTap(flag)
        } label: {
            Text(verbatim: isAdded ? "✓ \(flag)" : "+ \(flag)")
                .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                .foregroundStyle(isAdded ? HimalayaColor.statusGreen(isDark) : HimalayaColor.textPrimary(isDark))
                .padding(.horizontal, 8)
                .frame(height: 26)
                .background(
                    effectiveHovered
                        ? HimalayaColor.controlSurfaceHover(isDark)
                        : HimalayaColor.controlSurface(isDark),
                    in: shape
                )
                .overlay(
                    ZStack {
                        shape.strokeBorder(
                            HimalayaColor.borderControl(isDark, increasedContrast: increasedContrast),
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
        let shape = RoundedRectangle(cornerRadius: HimalayaRadius.cardInner, style: .continuous)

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
        .padding(.leading, 10)
        .padding(.trailing, 4)
        .frame(height: 36)
        .background(HimalayaColor.inputSurface(isDark), in: shape)
        .overlay(
            shape.strokeBorder(
                HimalayaColor.borderSubtle(isDark, increasedContrast: increasedContrast),
                lineWidth: 1
            )
        )
    }
}
