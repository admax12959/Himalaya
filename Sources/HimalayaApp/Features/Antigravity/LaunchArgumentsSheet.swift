import AppKit
import HimalayaCore
import HimalayaDesign
import HimalayaInfra
import SwiftUI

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

    private init(
        baseConfig: ProxyConfig,
        discoveredApps: [DiscoveredApp],
        discoveredAgyCLIPath: String?,
        l10n: L10n,
        onSave: (@MainActor (String?, Bool, String, AntigravityLaunchOverrides) -> Void)?,
        onResetDefaults: (@MainActor () -> Void)?,
        onClose: @escaping () -> Void
    ) {
        let initial = LaunchParametersDraft(from: baseConfig)
        self.baseConfig = baseConfig
        self.discoveredApps = discoveredApps
        self.discoveredAgyCLIPath = discoveredAgyCLIPath
        self.l10n = l10n
        self.onSave = onSave
        self.onResetDefaults = onResetDefaults
        self.onClose = onClose
        self.initialDraft = initial
        self._draft = State(initialValue: initial)
        self._rawNoProxyText = State(initialValue: baseConfig.noProxy)
        self._compiledNoProxy = State(
            initialValue: NoProxyCompiledState.compile(
                raw: baseConfig.noProxy,
                proxyHost: baseConfig.normalizedHost,
                l10n: l10n
            )
        )
    }

    public init(
        viewModel: AntigravityViewModel,
        l10n: L10n,
        onClose: @escaping () -> Void
    ) {
        self.init(
            baseConfig: viewModel.proxyHub.config,
            discoveredApps: viewModel.discoveredApps,
            discoveredAgyCLIPath: viewModel.discoveredAgyCLI?.path,
            l10n: l10n,
            onSave: { selectedAppPath, blockUDP, noProxy, overrides in
                viewModel.applyAntigravityLaunchSettings(
                    selectedSourceAppPath: selectedAppPath,
                    blockUDP: blockUDP,
                    noProxy: noProxy,
                    launchOverrides: overrides,
                    l10n: l10n
                )
            },
            onResetDefaults: {
                viewModel.resetAntigravityLaunchDefaults(l10n: l10n)
            },
            onClose: onClose
        )
    }

    public init(
        config: ProxyConfig,
        sourceAppPath: String,
        agyCLIPath: String? = nil,
        l10n: L10n,
        onClose: @escaping () -> Void
    ) {
        self.init(
            baseConfig: config,
            discoveredApps: [
                DiscoveredApp(
                    name: "Antigravity",
                    path: sourceAppPath,
                    bundleIdentifier: "com.google.antigravity",
                    version: nil
                )
            ],
            discoveredAgyCLIPath: agyCLIPath,
            l10n: l10n,
            onSave: nil,
            onResetDefaults: nil,
            onClose: onClose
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
            subheader: {
                sheetSubheader(
                    isDark: isDark,
                    isDirty: isDirty,
                    hasRoutingError: hasRoutingError,
                    hasRuntimeError: hasRuntimeError
                )
            },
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
            VStack(alignment: .leading, spacing: 20) {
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
        }
        .onChange(of: activeTab) { _, _ in
            flushRawNoProxyIfPending()
        }
        .onDisappear {
            applyNoProxyEditorEffects(noProxyEditorMachine.transition(.disappear))
        }
    }

    // MARK: - Pinned Subheader (Standard Segmented Control + Endpoint Whisper)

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
        let tabOptions: [HimalayaSegmentedOption<LaunchParametersTab>] = [
            HimalayaSegmentedOption(.routing, title: hasRoutingError ? "\(l10n.agParamsTabRouting) !" : l10n.agParamsTabRouting),
            HimalayaSegmentedOption(.runtime, title: hasRuntimeError ? "\(l10n.agParamsTabRuntime) !" : l10n.agParamsTabRuntime),
            HimalayaSegmentedOption(.effectiveCommands, title: l10n.agParamsTabCommand)
        ]

        HStack(alignment: .center, spacing: 12) {
            HimalayaSegmentedControl(options: tabOptions, selection: $activeTab)

            Spacer(minLength: 12)

            HStack(spacing: 8) {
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

                Text(verbatim: endpointText)
                    .font(.system(size: 11.5, weight: .regular, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(HimalayaColor.textTertiary(isDark))
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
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

            // Open Floating Bypass Rules (NO_PROXY) — Zero Inner Card Border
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
                activeTab = .effectiveCommands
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
        let issueSummary = LaunchOverrideIssueSummary(issues: overrideIssues)
        let sheetL10n = l10n
        let apps = discoveredApps
        let advancedExpanded = isAdvancedOverridesExpanded || issueSummary.hasAdvancedError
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
                            LaunchMenuOption(value: Optional(app.path), title: app.path, onSelect: onSelectAppPath)
                        }
                    }
                    .frame(maxWidth: 320)
                }

                HimalayaRowDivider()

                LabeledRow(l10n.agParamsCliTerminalLabel) {
                    HimalayaMenuButton(sheetL10n.agParamsTerminalName(draft.agyTerminalApp)) {
                        ForEach(AgyTerminalPreference.allCases) { @Sendable pref in
                            LaunchMenuOption(
                                value: pref,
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
                            .himalayaInputChrome(isError: issueSummary.cliPath != nil)
                            .frame(maxWidth: 320)
                            .accessibilityLabel(l10n.agParamsCliPathLabel)
                    }

                    if let cliPathIssue = issueSummary.cliPath {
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
                    hasIssue: issueSummary.hasAdvancedError,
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
                        appFlagIssue: issueSummary.appFlag,
                        cliArgIssue: issueSummary.cliArg,
                        envIssue: issueSummary.env,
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
        let preview = EffectiveCommandPreviewBuilder.build(
            for: previewConfig,
            execPath: execPath,
            discoveredAgyCLIPath: discoveredAgyCLIPath,
            l10n: l10n
        )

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
                EffectiveCommandPreviewBuilder.resolveExecutablePathOffMain(for: targetPath)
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

    private func evaluateCurrentNoProxyState(onlyIfRawMode: Bool) -> NoProxyCompiledState {
        let shouldRecompile = (!onlyIfRawMode || noProxyEditorMachine.isRawMode)
            && rawNoProxyText != compiledNoProxy.rawNoProxy
        guard shouldRecompile else { return compiledNoProxy }
        return NoProxyCompiledState.compile(
            raw: rawNoProxyText,
            proxyHost: baseConfig.normalizedHost,
            l10n: l10n
        )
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
                let tokens = NoProxyRuleValidator.deduplicatedTokens(
                    from: compiledNoProxy.isRawEmpty ? [] : compiledNoProxy.matcher.rules
                )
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
        let effectiveCompiled = evaluateCurrentNoProxyState(onlyIfRawMode: true)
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
        let effectiveCompiled = evaluateCurrentNoProxyState(onlyIfRawMode: false)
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

        let merged = NoProxyRuleValidator.deduplicatedTokens(
            from: compiledNoProxy.chipItems.map(\.rule) + rawTokens
        )
        HimalayaHaptics.tap()
        let updated = merged.joined(separator: ",")
        withAnimation(HimalayaMotion.fast(reduceMotion: reduceMotion)) {
            draft.noProxy = updated
            updateCompiledNoProxy(updated, syncRawText: true)
        }
        return nil
    }
}

// MARK: - Tab 1 Strictly Isolated Child Views (Equatable Boundaries & O(1) Keystrokes)

private struct RoutingModeSelectorView: View, Equatable {
    let activePreset: RoutingStrategyPreset?
    let isEditable: Bool
    let l10n: L10n
    let isDark: Bool
    let increasedContrast: Bool
    let onSelectPreset: @MainActor @Sendable (RoutingStrategyPreset) -> Void

    nonisolated static func == (lhs: RoutingModeSelectorView, rhs: RoutingModeSelectorView) -> Bool {
        lhs.activePreset == rhs.activePreset
            && lhs.isEditable == rhs.isEditable
            && lhs.l10n == rhs.l10n
            && lhs.isDark == rhs.isDark
            && lhs.increasedContrast == rhs.increasedContrast
    }

    var body: some View {
        let selectPreset = onSelectPreset
        HStack(spacing: 14) {
            SpatialStrategyModeCard(
                title: l10n.agParamsStrategyLanTitle,
                caption: l10n.agParamsStrategyLanCaption,
                isActive: activePreset == .lanDirect,
                isDisabled: !isEditable,
                isDark: isDark,
                increasedContrast: increasedContrast
            ) {
                selectPreset(.lanDirect)
            }

            SpatialStrategyModeCard(
                title: l10n.agParamsStrategyProxyTitle,
                caption: l10n.agParamsStrategyProxyCaption,
                isActive: activePreset == .proxyManaged,
                isDisabled: !isEditable,
                isDark: isDark,
                increasedContrast: increasedContrast
            ) {
                selectPreset(.proxyManaged)
            }
        }
    }
}

private struct BypassRulesCloudView: View, Equatable {
    /// Hard inline render cap so pasting 100+ or 1,000+ rules never stalls `HimalayaFlowLayout`.
    static let maxInlineVisibleChips = 48

    let chipItems: [BypassRuleChipItem]
    let isEditable: Bool
    let l10n: L10n
    let isDark: Bool
    let increasedContrast: Bool
    let onRemoveByID: @MainActor @Sendable (String) -> Void
    let onRestoreDefaults: @MainActor @Sendable () -> Void
    let onOpenRawText: @MainActor @Sendable () -> Void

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

            HimalayaFlowLayout(horizontalSpacing: 8, verticalSpacing: 8) {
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
                    isDark: isDark
                ) {
                    submit()
                }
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
            if localError != nil { localError = nil }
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
    let onJumpToCommands: @MainActor @Sendable () -> Void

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
        let barShape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        let dotColor: Color = switch verdict.tone {
        case .neutral: HimalayaColor.textTertiary(isDark)
        case .direct: HimalayaColor.statusGreen(isDark)
        case .warning: HimalayaColor.statusAmber(isDark)
        case .proxied: theme.accent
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
            .background(HimalayaColor.cardSurface(isDark), in: barShape)
            .overlay(
                ZStack {
                    barShape.strokeBorder(
                        isFocused
                            ? theme.accent.opacity(0.45)
                            : HimalayaColor.borderSubtle(isDark, increasedContrast: increasedContrast),
                        lineWidth: 1
                    )
                    HimalayaFocusRing(shape: barShape, isVisible: isFocused)
                }
            )

            HStack(alignment: .top, spacing: 10) {
                HimalayaFlowLayout(horizontalSpacing: 10, verticalSpacing: 4) {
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
                return RouteWhisperPresentation(tone: .direct, text: l10n.agParamsProbeDirectExcluded(excludePattern))
            }
            return RouteWhisperPresentation(tone: .warning, text: l10n.agParamsProbeDirectUnexcluded)
        }
        return RouteWhisperPresentation(tone: .proxied, text: l10n.agParamsProbeProxied(socksPort))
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
        let codeShape = RoundedRectangle(cornerRadius: 12, style: .continuous)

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
            .background(HimalayaColor.cardSurface(isDark), in: codeShape)
            .overlay(
                codeShape.strokeBorder(
                    HimalayaColor.borderSubtle(isDark, increasedContrast: increasedContrast),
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

// MARK: - Clean Surface Subviews (DisplayLink-Safe, Focus-Ring Paired)

private struct SpatialStrategyModeCard: View {
    @Environment(\.himalayaTheme) private var theme

    let title: String
    let caption: String
    let isActive: Bool
    let isDisabled: Bool
    let isDark: Bool
    let increasedContrast: Bool
    let action: @MainActor @Sendable () -> Void

    var body: some View {
        let title = title
        let caption = caption
        let isActive = isActive
        let isDark = isDark
        let increasedContrast = increasedContrast
        let accent = theme.accent
        let activeBaseFill = accent.opacity(isDark ? 0.14 : 0.08)
        let borderColor: Color = isActive
            ? accent.opacity(increasedContrast ? 0.72 : 0.45)
            : HimalayaColor.borderControl(isDark, increasedContrast: increasedContrast)

        HimalayaInteractiveButton(
            shape: RoundedRectangle(cornerRadius: 12, style: .continuous),
            horizontalPadding: 16,
            verticalPadding: 14,
            fillWidth: true,
            alignment: .leading,
            haptic: .none,
            isSelected: isActive,
            isDisabled: isDisabled,
            background: { hovered in
                isActive ? activeBaseFill : (hovered ? HimalayaColor.controlSurfaceHover(isDark) : HimalayaColor.cardSurface(isDark))
            },
            border: { _ in borderColor },
            action: action
        ) { _ in
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .center, spacing: 8) {
                    Text(title)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(HimalayaColor.textPrimary(isDark))
                        .lineLimit(1)

                    Spacer(minLength: 6)

                    Circle()
                        .fill(isActive ? accent : Color.clear)
                        .frame(width: 7, height: 7)
                        .accessibilityHidden(true)
                }

                Text(caption)
                    .font(.system(size: 11.5, weight: .regular))
                    .foregroundStyle(HimalayaColor.textSecondary(isDark))
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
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
            isHovered ? HimalayaColor.controlSurfaceHover(isDark) : HimalayaColor.controlSurface(isDark)
        } else {
            theme.accent.opacity(isDark ? (isHovered ? 0.19 : 0.13) : (isHovered ? 0.14 : 0.09))
        }
        let borderColor: Color = isLoopback
            ? HimalayaColor.borderSubtle(isDark, increasedContrast: increasedContrast)
            : theme.accent.opacity(increasedContrast ? 0.50 : 0.24)

        HStack(spacing: 6) {
            Text(verbatim: rule)
                .font(.system(size: 11.5, weight: .regular, design: .monospaced))
                .foregroundStyle(HimalayaColor.textPrimary(isDark))
                .lineLimit(1)
                .truncationMode(.middle)

            if isEditable {
                Button(action: onRemove) {
                    HimalayaIcon("xmark", size: 8.5)
                        .foregroundStyle(
                            isRemoveHovered
                                ? HimalayaColor.textPrimary(isDark)
                                : HimalayaColor.textTertiary(isDark)
                        )
                        .frame(width: 16, height: 16)
                        .overlay(HimalayaFocusRing(shape: Circle(), isVisible: isKeyboardFocused))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
                .focused($isFocused)
                .accessibilityLabel(removeHelpText)
                .help(removeHelpText)
                .onHover { isRemoveHovered = $0 }
                .onChange(of: isFocused) { _, focused in
                    isKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
                }
            }
        }
        .padding(.leading, 11)
        .padding(.trailing, isEditable ? 6 : 11)
        .frame(height: 27)
        .background(fill, in: capsule)
        .overlay(capsule.strokeBorder(borderColor, lineWidth: 1))
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: isHovered)
        .onHover { isHovered = $0 }
    }
}

private struct OverflowRulesPillButton: View {
    @Environment(\.himalayaTheme) private var theme

    let title: String
    let isEditable: Bool
    let isDark: Bool
    let increasedContrast: Bool
    let action: @MainActor @Sendable () -> Void

    var body: some View {
        let title = title
        let isEditable = isEditable
        let isDark = isDark
        let increasedContrast = increasedContrast
        let accent = theme.accent

        HimalayaInteractiveButton(
            shape: Capsule(style: .circular),
            visualHeight: 27,
            horizontalPadding: 11,
            alignment: .center,
            haptic: .none,
            isDisabled: !isEditable,
            background: { hovered in
                hovered ? HimalayaColor.controlSurfaceHover(isDark) : HimalayaColor.controlSurface(isDark)
            },
            border: { _ in
                HimalayaColor.borderControl(isDark, increasedContrast: increasedContrast)
            },
            action: action
        ) { _ in
            Text(title)
                .font(.system(size: 11.5, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(isEditable ? accent : HimalayaColor.textSecondary(isDark))
                .lineLimit(1)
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
            .background(HimalayaColor.inputSurface(isDark), in: shape)
            .overlay(
                ZStack {
                    shape.strokeBorder(strokeColor, lineWidth: 1)
                    HimalayaFocusRing(shape: shape, isVisible: isFocused)
                }
            )
    }
}

private struct RouteSampleLinkButton: View {
    let host: String
    let isActive: Bool
    let isDark: Bool
    let onSelect: @MainActor @Sendable (String) -> Void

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
        let host = host
        let isActive = isActive
        let isDark = isDark
        let select = onSelect

        HimalayaInteractiveButton(
            shape: RoundedRectangle(cornerRadius: 5, style: .continuous),
            horizontalPadding: 2,
            verticalPadding: 3,
            alignment: .center,
            haptic: .none,
            action: { select(host) }
        ) { hovered in
            Text(verbatim: host)
                .font(.system(size: 11, weight: .regular, design: .monospaced))
                .foregroundStyle((isActive || hovered) ? HimalayaColor.textPrimary(isDark) : HimalayaColor.textTertiary(isDark))
                .underline(isActive, color: HimalayaColor.textSecondary(isDark))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        }
    }
}

private struct SyncedExcludesJumpButton: View {
    let title: String
    let helpText: String
    let isDark: Bool
    let action: @MainActor @Sendable () -> Void

    var body: some View {
        let title = title
        let isDark = isDark

        HimalayaInteractiveButton(
            shape: RoundedRectangle(cornerRadius: 6, style: .continuous),
            horizontalPadding: 4,
            verticalPadding: 3,
            alignment: .center,
            haptic: .none,
            action: action
        ) { hovered in
            HStack(spacing: 4) {
                Text(title)
                    .font(.system(size: 11.5, weight: .regular))
                    .monospacedDigit()
                    .lineLimit(1)
                HimalayaIcon("arrow.up.right", size: 9.5)
                    .accessibilityHidden(true)
            }
            .foregroundStyle(hovered ? HimalayaColor.textPrimary(isDark) : HimalayaColor.textTertiary(isDark))
        }
        .help(helpText)
    }
}

private struct QuietTextActionButton: View {
    @Environment(\.himalayaTheme) private var theme

    let title: String
    let isAccent: Bool
    let isDark: Bool
    let action: @MainActor @Sendable () -> Void

    var body: some View {
        let title = title
        let isAccent = isAccent
        let isDark = isDark
        let accent = theme.accent

        HimalayaInteractiveButton(
            shape: RoundedRectangle(cornerRadius: 6, style: .continuous),
            horizontalPadding: 6,
            verticalPadding: 4,
            alignment: .center,
            haptic: .none,
            action: action
        ) { hovered in
            let fgColor: Color = if isAccent {
                accent.opacity(hovered ? 0.82 : 1.0)
            } else if hovered {
                HimalayaColor.textPrimary(isDark)
            } else {
                HimalayaColor.textSecondary(isDark)
            }

            Text(title)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(fgColor)
                .fixedSize(horizontal: true, vertical: false)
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
        let bgFill = isHovered ? HimalayaColor.controlSurfaceHover(isDark) : HimalayaColor.cardSurface(isDark)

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
                        HimalayaColor.borderSubtle(isDark, increasedContrast: increasedContrast),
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
        .onHover { isHovered = $0 }
        .onChange(of: isFocused) { _, focused in
            isKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
        }
    }
}

// MARK: - DisplayLink-Safe Supporting Row Views

private struct LaunchMenuOption<Value: Sendable>: View {
    let value: Value
    let title: String
    let onSelect: @MainActor @Sendable (Value) -> Void

    nonisolated init(
        value: Value,
        title: String,
        onSelect: @escaping @MainActor @Sendable (Value) -> Void
    ) {
        self.value = value
        self.title = title
        self.onSelect = onSelect
    }

    var body: some View {
        Button(title) {
            onSelect(value)
        }
    }
}

private struct QuickAppFlagChip: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    let flag: String
    let isAdded: Bool
    let onTap: @MainActor @Sendable (String) -> Void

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
        let flag = flag
        let isAdded = isAdded
        let tap = onTap

        HimalayaInteractiveButton(
            shape: Capsule(style: .circular),
            visualHeight: 26,
            horizontalPadding: 10,
            alignment: .center,
            isDisabled: isAdded,
            background: { hovered in
                hovered ? HimalayaColor.controlSurfaceHover(isDark) : HimalayaColor.controlSurface(isDark)
            },
            border: { _ in
                HimalayaColor.borderControl(isDark, increasedContrast: increasedContrast)
            },
            action: { tap(flag) }
        ) { _ in
            Text(verbatim: isAdded ? "✓ \(flag)" : "+ \(flag)")
                .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                .foregroundStyle(isAdded ? HimalayaColor.statusGreen(isDark) : HimalayaColor.textPrimary(isDark))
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
        .background(HimalayaColor.cardSurface(isDark), in: shape)
        .overlay(
            shape.strokeBorder(
                HimalayaColor.borderSubtle(isDark, increasedContrast: increasedContrast),
                lineWidth: 1
            )
        )
    }
}
