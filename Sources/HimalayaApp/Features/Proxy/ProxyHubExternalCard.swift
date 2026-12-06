import HimalayaCore
import HimalayaDesign
import HimalayaInfra
import SwiftUI

public struct ProxyHubExternalCard: View {
    @Bindable public var viewModel: ProxyHubViewModel
    public let l10n: L10n
    private let validationPulse: Int

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.himalayaTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var isAdvancedExpanded = false
    @State private var channelSelectionPulse = 0
    @State private var channelGridWidthState: WidthHysteresisState = .unmeasured

    public init(viewModel: ProxyHubViewModel, l10n: L10n) {
        self.viewModel = viewModel
        self.l10n = l10n
        self.validationPulse = 0
    }

    internal init(viewModel: ProxyHubViewModel, l10n: L10n, validationPulse: Int) {
        self.viewModel = viewModel
        self.l10n = l10n
        self.validationPulse = validationPulse
    }

    public var body: some View {
        let isDark = colorScheme == .dark
        let accentColor = theme.accent
        let isAnyJobActive = viewModel.activeJob != nil
        let channels = viewModel.discoveredChannels
        let activeConfig = viewModel.config
        let effectiveTwoColumns = !channelGridWidthState.isCompact && channels.count >= 2
        let onSelectChannel: @MainActor @Sendable (DiscoveredProxyChannel) -> Void = { channel in
            channelSelectionPulse &+= 1
            viewModel.applyDiscoveredChannel(channel)
        }

        VStack(alignment: .leading, spacing: 14) {
            // 1. Auto-Discovered Channels (adaptive 1/2-column grid + Scan)
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Text(l10n.proxyDiscoveredSection)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(HimalayaColor.textSecondary(isDark))
                        .lineLimit(1)
                        .padding(.leading, 4)

                    Spacer(minLength: 8)

                    ChannelScanActionButton(
                        title: l10n.proxyScanShort,
                        helpText: l10n.proxyScanHelp,
                        isScanning: viewModel.isScanningChannels
                    ) {
                        viewModel.refreshDiscoveredChannels()
                    }
                }

                if channels.isEmpty {
                    let emptyShape = RoundedRectangle(cornerRadius: HimalayaRadius.control, style: .continuous)
                    Text(viewModel.isScanningChannels ? l10n.statusProbing : l10n.proxyNoChannelsFound)
                        .font(.system(size: 12))
                        .foregroundStyle(HimalayaColor.textTertiary(isDark))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                        .background(HimalayaColor.segmentedTrack(isDark), in: emptyShape)
                        .overlay(emptyShape.strokeBorder(HimalayaColor.borderSubtle(isDark), lineWidth: 1))
                } else {
                    let columns = effectiveTwoColumns
                        ? [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)]
                        : [GridItem(.flexible(), spacing: 8)]
                    LazyVGrid(columns: columns, spacing: 8) {
                        ForEach(channels) { @Sendable channel in
                            DiscoveredChannelCardButton(
                                channel: channel,
                                isSelected: Self.isChannelActive(channel, config: activeConfig),
                                isDark: isDark,
                                accent: accentColor,
                                l10n: l10n,
                                onSelect: onSelectChannel
                            )
                        }
                    }
                }
            }

            // 2. Mode + Smart Endpoint + Full-Row Clickable Advanced Drawer
            ConcentricCard {
                LabeledRow(l10n.proxyModeLabel) {
                    HimalayaSegmentedControl(
                        options: [
                            HimalayaSegmentedOption(.externalProxy, title: l10n.proxyModePort),
                            HimalayaSegmentedOption(.direct, title: l10n.proxyModeTransparent)
                        ],
                        selection: $viewModel.routingMode
                    )
                    .disabled(isAnyJobActive)
                }

                if viewModel.routingMode == .externalProxy {
                    HimalayaRowDivider()
                    ExternalSmartEndpointSectionView(
                        viewModel: viewModel,
                        l10n: l10n,
                        isDisabled: isAnyJobActive,
                        isDark: isDark,
                        validationPulse: validationPulse,
                        channelSelectionPulse: channelSelectionPulse
                    )
                }

                HimalayaRowDivider()

                AdvancedSectionToggleRow(
                    title: l10n.proxyAdvancedSection,
                    isExpanded: isAdvancedExpanded,
                    isDark: isDark
                ) {
                    withAnimation(HimalayaMotion.fast(reduceMotion: reduceMotion)) {
                        isAdvancedExpanded.toggle()
                    }
                }

                if isAdvancedExpanded {
                    VStack(alignment: .leading, spacing: 0) {
                        if viewModel.routingMode == .externalProxy {
                            HimalayaRowDivider()

                            ExternalPortModeRowView(
                                viewModel: viewModel,
                                l10n: l10n,
                                isDisabled: isAnyJobActive
                            )

                            HimalayaRowDivider()

                            ExternalPortSectionView(viewModel: viewModel, l10n: l10n)

                            HimalayaRowDivider()

                            ExternalNoProxyRowView(viewModel: viewModel, l10n: l10n)
                        }

                        HimalayaRowDivider()

                        HimalayaToggleRow(
                            l10n.proxyBlockUDPLabel,
                            isOn: $viewModel.blockUDP
                        )
                    }
                }
            }

            if let errorMessage = viewModel.externalErrorMessage {
                HimalayaErrorCardView(
                    summary: errorMessage,
                    showDetailsLabel: l10n.showDetails,
                    hideDetailsLabel: l10n.hideDetails,
                    copyHelpText: l10n.copyAction,
                    retryTitle: l10n.retryAction,
                    isRetrying: viewModel.isProbing,
                    onRetry: {
                        viewModel.testProxy(l10n: l10n)
                    }
                )
            }
        }
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.width
        } action: { width in
            _ = channelGridWidthState.update(width: Double(width), breakpoint: 440)
        }
    }

    private nonisolated static func isChannelActive(_ channel: DiscoveredProxyChannel, config: ProxyConfig) -> Bool {
        switch channel.kind {
        case .externalProxy(let host, let port, _, _, _, _, _):
            return config.routingMode == .externalProxy
                && config.normalizedHost == host
                && config.effectiveSocksPort == port
        case .transparentTUN, .transparentGateway:
            return config.routingMode == .direct
        }
    }
}

// MARK: - Isolated Smart Single-Line Endpoint Row (350ms Coyote Debounce + 1-Line Echo)

private struct ExternalSmartEndpointSectionView: View {
    @Bindable var viewModel: ProxyHubViewModel
    let l10n: L10n
    let isDisabled: Bool
    let isDark: Bool
    let validationPulse: Int
    let channelSelectionPulse: Int

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var draftMachine = SmartEndpointDraftMachine()
    @State private var smartEndpointCommitTask: Task<Void, Never>? = nil

    var body: some View {
        let report = viewModel.probeState.displayReport
        let isSmartEndpointInvalid = draftMachine.isInvalid
        let isProtocolWarning = !isSmartEndpointInvalid && (report.map { !$0.isHealthy } ?? false)
        let echo = resolvedEndpointStatusEcho(isDark: isDark)

        VStack(alignment: .leading, spacing: 4) {
            LabeledRow(l10n.proxyEndpointLabel) {
                TextField("127.0.0.1:7897", text: $viewModel.smartEndpointText)
                    .accessibilityLabel(l10n.proxyEndpointLabel)
                    .autocorrectionDisabled(true)
                    .font(.system(size: 13, design: .monospaced))
                    .monospacedDigit()
                    .himalayaInputChrome(isError: isSmartEndpointInvalid, isWarning: isProtocolWarning)
                    .frame(minWidth: HimalayaFieldWidth.host, maxWidth: .infinity)
                    .disabled(isDisabled)
                    .onChange(of: viewModel.smartEndpointText) { _, newValue in
                        handleSmartEndpointTextEdited(newValue)
                    }
                    .onSubmit {
                        handleSmartEndpointSubmit()
                    }
            }

            HStack(spacing: 6) {
                Circle()
                    .fill(echo.dotColor)
                    .frame(width: 6.5, height: 6.5)
                Text(verbatim: echo.text)
                    .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(echo.textColor)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 4)
            .padding(.bottom, 8)
        }
        .onChange(of: channelSelectionPulse) { _, _ in
            applyDraftEffects(draftMachine.transition(.channelSelected), rawSnapshot: viewModel.smartEndpointText)
        }
        .onChange(of: viewModel.routingMode) { _, mode in
            applyDraftEffects(
                draftMachine.transition(.routingModeChanged(isExternalProxy: mode == .externalProxy)),
                rawSnapshot: viewModel.smartEndpointText
            )
        }
        .onChange(of: validationPulse) { _, _ in
            let raw = viewModel.smartEndpointText
            let isExternal = viewModel.routingMode == .externalProxy
            let isValid = isExternal ? isSmartEndpointSyntacticallyValid(raw) : false
            withAnimation(HimalayaMotion.fast(reduceMotion: reduceMotion)) {
                applyDraftEffects(
                    draftMachine.transition(.validationPulse(isExternalProxy: isExternal, isValid: isValid)),
                    rawSnapshot: raw
                )
            }
        }
        .onDisappear {
            applyDraftEffects(draftMachine.transition(.disappear), rawSnapshot: viewModel.smartEndpointText)
        }
    }

    private func isSmartEndpointSyntacticallyValid(_ raw: String) -> Bool {
        guard let parsed = ProxyURLParser.parse(raw),
              ProxyHubViewModel.isValidHostText(parsed.host),
              (1...65535).contains(parsed.port)
        else {
            return false
        }
        return true
    }

    private func handleSmartEndpointTextEdited(_ raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let committedEndpoint = ProxyHubViewModel.formatSmartEndpoint(for: viewModel.config)
        let matchesCommitted = (trimmed == committedEndpoint)
        withAnimation(HimalayaMotion.fast(reduceMotion: reduceMotion)) {
            applyDraftEffects(
                draftMachine.transition(.textEdited(matchesCommitted: matchesCommitted)),
                rawSnapshot: raw
            )
        }
    }

    private func handleSmartEndpointSubmit() {
        let raw = viewModel.smartEndpointText
        let isValid = isSmartEndpointSyntacticallyValid(raw)
        withAnimation(HimalayaMotion.fast(reduceMotion: reduceMotion)) {
            applyDraftEffects(
                draftMachine.transition(.submitRequested(isValid: isValid)),
                rawSnapshot: raw
            )
        }
    }

    private func applyDraftEffects(_ effects: [SmartEndpointDraftMachine.Effect], rawSnapshot: String) {
        for effect in effects {
            switch effect {
            case .cancelDebounce:
                smartEndpointCommitTask?.cancel()
                smartEndpointCommitTask = nil

            case .scheduleDebounce(let generation):
                smartEndpointCommitTask = Task { @MainActor in
                    do {
                        try await Task.sleep(for: .milliseconds(ProxyHubViewModel.fieldEditDebounceMs))
                    } catch {
                        return
                    }
                    guard !Task.isCancelled else { return }
                    smartEndpointCommitTask = nil
                    let isValid = isSmartEndpointSyntacticallyValid(rawSnapshot)
                    withAnimation(HimalayaMotion.fast(reduceMotion: reduceMotion)) {
                        applyDraftEffects(
                            draftMachine.transition(.debounceFired(generation: generation, isValid: isValid)),
                            rawSnapshot: rawSnapshot
                        )
                    }
                }

            case .commitEndpoint(let runProbe):
                let ok = viewModel.commitSmartEndpoint(rawSnapshot, probeDelayMs: 0)
                if !ok {
                    _ = draftMachine.transition(.submitRequested(isValid: false))
                } else if runProbe {
                    viewModel.testProxy(l10n: l10n)
                }

            case .reportInvalid:
                viewModel.markProbeStale()
            }
        }
    }

    private func resolvedEndpointStatusEcho(isDark: Bool) -> (dotColor: Color, textColor: Color, text: String) {
        if draftMachine.isInvalid {
            let red = HimalayaColor.statusRed(isDark)
            return (red, red, l10n.proxyHostInvalidShort)
        }
        let modeText: String = switch viewModel.portMode {
        case .mixed: l10n.proxyEndpointStatusMixed
        case .socks5Only: l10n.proxyEndpointStatusSocks5Only
        case .split: l10n.proxyEndpointStatusSplit
        }
        if let report = viewModel.probeState.displayReport {
            if report.isHealthy {
                let green = HimalayaColor.statusGreen(isDark)
                let latencyStr = report.latencyMs.map { HimalayaLatencyCapsule.formatLatencyMs($0) } ?? "<1 ms"
                return (green, HimalayaColor.textSecondary(isDark), "\(modeText) · \(latencyStr)")
            }
            if report.httpOnlyDetected {
                let amber = HimalayaColor.statusAmber(isDark)
                return (amber, amber, "\(modeText) · \(l10n.statusHTTPOnly)")
            }
            let red = HimalayaColor.statusRed(isDark)
            return (red, red, "\(modeText) · \(l10n.statusOffline)")
        }
        if viewModel.isProbing {
            return (HimalayaColor.statusAmber(isDark), HimalayaColor.textSecondary(isDark), "\(modeText) · \(l10n.statusProbing)")
        }
        return (HimalayaColor.textTertiary(isDark), HimalayaColor.textTertiary(isDark), "\(modeText) · \(l10n.statusPendingProbe)")
    }
}

// MARK: - Full-Row Clickable Advanced Drawer Toggle (Replaces Non-Clickable macOS DisclosureGroup Label)

private struct AdvancedSectionToggleRow: View {
    let title: String
    let isExpanded: Bool
    let isDark: Bool
    let onToggle: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false
    @State private var isKeyboardFocused = false
    @FocusState private var isFocused: Bool

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: HimalayaRadius.control, style: .continuous)

        Button {
            HimalayaHaptics.tap()
            onToggle()
        } label: {
            HStack(spacing: 8) {
                Text(title)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(
                        (isHovered || isExpanded)
                            ? HimalayaColor.textPrimary(isDark)
                            : HimalayaColor.textSecondary(isDark)
                    )
                    .lineLimit(1)

                Spacer(minLength: 8)

                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(HimalayaColor.textTertiary(isDark))
                    .rotationEffect(.degrees(isExpanded ? 90 : 0))
                    .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: isExpanded)
            }
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
            .background(
                isHovered ? HimalayaColor.hoverNeutral(isDark) : Color.clear,
                in: shape
            )
            .overlay(
                HimalayaFocusRing(shape: shape, isVisible: isKeyboardFocused)
            )
            .frame(minHeight: HimalayaControlHeight.rowMin)
            .contentShape(Rectangle())
        }
        .buttonStyle(HimalayaPressButtonStyle())
        .focusEffectDisabled()
        .focused($isFocused)
        .accessibilityLabel(title)
        .accessibilityAddTraits(.isButton)
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: isHovered)
        .onHover { isHovered = $0 }
        .onChange(of: isFocused) { _, focused in
            isKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
        }
    }
}

// MARK: - Discovered Channel Cards & Compact Scan Button

internal struct ChannelScanActionButton: View {
    let title: String
    let helpText: String
    let isScanning: Bool
    let action: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false
    @State private var isKeyboardFocused = false
    @FocusState private var isFocused: Bool

    var body: some View {
        let isDark = colorScheme == .dark
        let increasedContrast = colorSchemeContrast == .increased
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
        let effectiveHovered = isHovered && !isScanning

        Button {
            HimalayaHaptics.tap()
            action()
        } label: {
            HStack(spacing: 4) {
                LeadingIndicatorSlot(
                    idleContent: .symbol(
                        name: "dot.radiowaves.left.and.right",
                        size: 11,
                        color: HimalayaColor.textSecondary(isDark)
                    ),
                    isLoading: isScanning,
                    isConfirmed: false,
                    checkmarkColor: HimalayaColor.statusGreen(isDark),
                    trailingSpacing: 2
                )
                Text(title)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(HimalayaColor.textPrimary(isDark))
                    .fixedSize(horizontal: true, vertical: false)
            }
            .padding(.horizontal, 9)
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
            .frame(minHeight: 34)
            .contentShape(Rectangle())
        }
        .buttonStyle(HimalayaPressButtonStyle())
        .focusEffectDisabled()
        .focused($isFocused)
        .disabled(isScanning)
        .help(helpText)
        .accessibilityLabel(helpText)
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: effectiveHovered)
        .onHover { isHovered = $0 }
        .onChange(of: isFocused) { _, focused in
            isKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
        }
    }
}

internal struct DiscoveredChannelCardButton: View {
    let channel: DiscoveredProxyChannel
    let isSelected: Bool
    let isDark: Bool
    let accent: Color
    let l10n: L10n
    let onSelect: @MainActor @Sendable (DiscoveredProxyChannel) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false
    @State private var isKeyboardFocused = false
    @FocusState private var isFocused: Bool

    nonisolated init(
        channel: DiscoveredProxyChannel,
        isSelected: Bool,
        isDark: Bool,
        accent: Color,
        l10n: L10n,
        onSelect: @escaping @MainActor @Sendable (DiscoveredProxyChannel) -> Void
    ) {
        self.channel = channel
        self.isSelected = isSelected
        self.isDark = isDark
        self.accent = accent
        self.l10n = l10n
        self.onSelect = onSelect
    }

    private var resolvedDisplay: (title: String, detail: String, tag: String) {
        switch channel.kind {
        case .externalProxy:
            return (channel.title, channel.detail, channel.protocolSummary)
        case .transparentTUN(let iface):
            return (l10n.proxyChannelTUNTitle, iface, "TUN")
        case .transparentGateway(let iface):
            return (l10n.proxyChannelGatewayTitle, "\(l10n.proxyChannelInterfacePrefix) \(iface)", l10n.proxyChannelGatewayTag)
        }
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        let dotColor: Color = isSelected ? HimalayaColor.statusGreen(isDark) : HimalayaColor.textTertiary(isDark)
        let display = resolvedDisplay

        Button {
            HimalayaHaptics.snap()
            onSelect(channel)
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(dotColor)
                        .frame(width: 6.5, height: 6.5)
                    Text(verbatim: display.title)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(HimalayaColor.textPrimary(isDark))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 4)
                    Text(verbatim: display.tag)
                        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(isSelected ? accent : HimalayaColor.textTertiary(isDark))
                        .lineLimit(1)
                }

                Text(verbatim: display.detail)
                    .font(.system(size: 11.5, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(HimalayaColor.textSecondary(isDark))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .padding(.leading, 12)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                isSelected
                    ? accent.opacity(isDark ? 0.14 : 0.08)
                    : (isHovered ? HimalayaColor.controlSurfaceHover(isDark) : HimalayaColor.controlSurface(isDark)),
                in: shape
            )
            .overlay(
                ZStack {
                    shape.strokeBorder(
                        isSelected ? accent.opacity(0.45) : HimalayaColor.borderControl(isDark),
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
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: isSelected)
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: isHovered)
        .onHover { isHovered = $0 }
        .onChange(of: isFocused) { _, focused in
            isKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
        }
    }
}

// MARK: - Advanced Port Section (Mixed / Split / SOCKS5-Only + NO_PROXY)

private struct ExternalPortSectionView: View {
    @Bindable var viewModel: ProxyHubViewModel
    let l10n: L10n

    var body: some View {
        let report = viewModel.probeState.displayReport
        let isDisabled = viewModel.activeJob != nil

        if viewModel.portMode == .mixed {
            let isPortInvalid = !viewModel.isMixedPortValid
            let isProtocolWarning = !isPortInvalid && (report.map { !$0.isHealthy } ?? false)

            LabeledRow(l10n.portLabel) {
                TextField("7897", text: $viewModel.mixedPortText)
                    .monospacedDigit()
                    .himalayaInputChrome(isError: isPortInvalid, isWarning: isProtocolWarning)
                    .frame(width: HimalayaFieldWidth.port)
                    .disabled(isDisabled)
                    .accessibilityLabel(l10n.portLabel)
                    .onChange(of: viewModel.mixedPortText) { _, newVal in
                        viewModel.scheduleMixedPortCommit(newVal)
                    }
                    .onSubmit {
                        viewModel.flushPendingPortCommit(probeDelayMs: 0)
                        viewModel.testProxy(l10n: l10n)
                    }
                    .onDisappear {
                        viewModel.flushPendingPortCommit(probeDelayMs: 0)
                    }
            }
        } else if viewModel.portMode == .socks5Only {
            let socksWarning = viewModel.isSocksPortValid
                && (report.map { $0.httpOnlyDetected || $0.authRequired || !$0.socksReachable } ?? false)

            SplitPortRowView(
                label: "SOCKS5",
                placeholder: "1080",
                text: $viewModel.socksPortText,
                isPortInvalid: !viewModel.isSocksPortValid,
                isProtocolWarning: socksWarning,
                isDisabled: isDisabled,
                onCommit: { newVal in
                    viewModel.scheduleSocksOnlyPortCommit(newVal)
                },
                onSubmit: {
                    viewModel.flushPendingPortCommit(probeDelayMs: 0)
                    viewModel.testProxy(l10n: l10n)
                }
            )
            .onDisappear {
                viewModel.flushPendingPortCommit(probeDelayMs: 0)
            }
        } else {
            let socksWarning = viewModel.isSocksPortValid
                && (report.map { $0.httpOnlyDetected || $0.authRequired || !$0.socksReachable } ?? false)

            SplitPortRowView(
                label: "SOCKS5",
                placeholder: "7897",
                text: $viewModel.socksPortText,
                isPortInvalid: !viewModel.isSocksPortValid,
                isProtocolWarning: socksWarning,
                isDisabled: isDisabled,
                onCommit: { newVal in
                    viewModel.scheduleSplitPortCommit(socks: newVal)
                },
                onSubmit: {
                    viewModel.flushPendingPortCommit(probeDelayMs: 0)
                    viewModel.testProxy(l10n: l10n)
                }
            )

            HimalayaRowDivider()

            let httpWarning = viewModel.isHttpPortValid && (report.map { !$0.httpReachable } ?? false)
            SplitPortRowView(
                label: "HTTP",
                placeholder: "7897",
                text: $viewModel.httpPortText,
                isPortInvalid: !viewModel.isHttpPortValid,
                isProtocolWarning: httpWarning,
                isDisabled: isDisabled,
                onCommit: { newVal in
                    viewModel.scheduleSplitPortCommit(http: newVal)
                },
                onSubmit: {
                    viewModel.flushPendingPortCommit(probeDelayMs: 0)
                    viewModel.testProxy(l10n: l10n)
                }
            )

            HimalayaRowDivider()

            let httpsWarning = viewModel.isHttpsPortValid && (report.map { !$0.httpsReachable } ?? false)
            SplitPortRowView(
                label: "HTTPS",
                placeholder: "7897",
                text: $viewModel.httpsPortText,
                isPortInvalid: !viewModel.isHttpsPortValid,
                isProtocolWarning: httpsWarning,
                isDisabled: isDisabled,
                onCommit: { newVal in
                    viewModel.scheduleSplitPortCommit(https: newVal)
                },
                onSubmit: {
                    viewModel.flushPendingPortCommit(probeDelayMs: 0)
                    viewModel.testProxy(l10n: l10n)
                }
            )
            .onDisappear {
                viewModel.flushPendingPortCommit(probeDelayMs: 0)
            }
        }
    }
}

private struct SplitPortRowView: View {
    let label: String
    let placeholder: String
    @Binding var text: String
    let isPortInvalid: Bool
    let isProtocolWarning: Bool
    let isDisabled: Bool
    let onCommit: (String) -> Void
    let onSubmit: () -> Void

    var body: some View {
        LabeledRow(label) {
            TextField(placeholder, text: $text)
                .monospacedDigit()
                .himalayaInputChrome(isError: isPortInvalid, isWarning: isProtocolWarning)
                .frame(width: HimalayaFieldWidth.port)
                .disabled(isDisabled)
                .accessibilityLabel(label)
                .onChange(of: text) { _, newVal in
                    onCommit(newVal)
                }
                .onSubmit(onSubmit)
        }
    }
}

private struct ExternalNoProxyRowView: View {
    @Bindable var viewModel: ProxyHubViewModel
    let l10n: L10n

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let isDark = colorScheme == .dark
        let isDisabled = viewModel.activeJob != nil

        HStack(spacing: 24) {
            Text("NO_PROXY")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(HimalayaColor.textPrimary(isDark))
                .lineLimit(1)
                .layoutPriority(1)
                .help(l10n.proxyNoProxyHint)

            TextField("localhost, 127.0.0.1, ::1", text: $viewModel.noProxyText)
                .autocorrectionDisabled(true)
                .himalayaInputChrome()
                .frame(maxWidth: .infinity)
                .disabled(isDisabled)
                .accessibilityLabel("NO_PROXY")
                .onSubmit {
                    viewModel.commitNoProxy(viewModel.noProxyText, normalizeFieldText: true)
                }
                .onChange(of: viewModel.noProxyText) { _, newVal in
                    viewModel.scheduleNoProxyCommit(newVal)
                }
                .onDisappear {
                    viewModel.flushPendingNoProxyCommit(normalizeFieldText: false)
                }
        }
        .padding(.horizontal, 4)
        .frame(minHeight: HimalayaControlHeight.rowMin)
    }
}

// MARK: - Responsive Port Mode Row (< 400pt Deterministic Stack with ±7pt WidthHysteresisState)

private struct ExternalPortModeRowView: View {
    @Bindable var viewModel: ProxyHubViewModel
    let l10n: L10n
    let isDisabled: Bool

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var widthState: WidthHysteresisState = .unmeasured

    var body: some View {
        let isDark = colorScheme == .dark
        let increasedContrast = colorSchemeContrast == .increased
        let options: [HimalayaSegmentedOption<ProxyPortMode>] = [
            HimalayaSegmentedOption(.mixed, title: l10n.portModeMixed),
            HimalayaSegmentedOption(.split, title: l10n.portModeSplit),
            HimalayaSegmentedOption(.socks5Only, title: l10n.portModeSocks5Only)
        ]

        ZStack(alignment: .leading) {
            if widthState.isCompact {
                let trackShape = RoundedRectangle(cornerRadius: HimalayaRadius.control, style: .continuous)
                let selectedMode = viewModel.portMode
                let onSelect: @MainActor @Sendable (ProxyPortMode) -> Void = { mode in
                    guard !isDisabled, viewModel.portMode != mode else { return }
                    HimalayaHaptics.snap()
                    withAnimation(HimalayaMotion.standard(reduceMotion: reduceMotion)) {
                        viewModel.portMode = mode
                    }
                }

                VStack(alignment: .leading, spacing: 8) {
                    Text(l10n.portModeLabel)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(HimalayaColor.textPrimary(isDark))
                        .lineLimit(1)

                    VStack(spacing: 2) {
                        ForEach(options) { @Sendable option in
                            StackedPortModeSegmentButton(
                                option: option,
                                isSelected: selectedMode == option.id,
                                isDisabled: isDisabled,
                                isDark: isDark,
                                increasedContrast: increasedContrast,
                                onSelect: onSelect
                            )
                        }
                    }
                    .padding(2)
                    .background(HimalayaColor.segmentedTrack(isDark), in: trackShape)
                    .overlay(
                        trackShape.strokeBorder(
                            HimalayaColor.borderSubtle(isDark, increasedContrast: increasedContrast),
                            lineWidth: 1
                        )
                    )
                    .opacity(isDisabled ? HimalayaOpacity.disabled : 1.0)
                }
                .padding(.horizontal, 4)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                LabeledRow(l10n.portModeLabel) {
                    HimalayaSegmentedControl(
                        options: options,
                        selection: $viewModel.portMode
                    )
                    .disabled(isDisabled)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.width
        } action: { width in
            _ = widthState.update(width: Double(width), breakpoint: 400)
        }
    }
}

private struct StackedPortModeSegmentButton: View {
    let option: HimalayaSegmentedOption<ProxyPortMode>
    let isSelected: Bool
    let isDisabled: Bool
    let isDark: Bool
    let increasedContrast: Bool
    let onSelect: @MainActor @Sendable (ProxyPortMode) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false
    @State private var isKeyboardFocused = false
    @FocusState private var isFocused: Bool

    nonisolated init(
        option: HimalayaSegmentedOption<ProxyPortMode>,
        isSelected: Bool,
        isDisabled: Bool,
        isDark: Bool,
        increasedContrast: Bool,
        onSelect: @escaping @MainActor @Sendable (ProxyPortMode) -> Void
    ) {
        self.option = option
        self.isSelected = isSelected
        self.isDisabled = isDisabled
        self.isDark = isDark
        self.increasedContrast = increasedContrast
        self.onSelect = onSelect
    }

    var body: some View {
        let thumbShape = RoundedRectangle(cornerRadius: HimalayaRadius.segmentThumb, style: .continuous)
        let effectiveHovered = isHovered && !isDisabled && !isSelected

        Button {
            onSelect(option.id)
        } label: {
            Text(option.title)
                .font(.system(size: 12.5, weight: isSelected ? .semibold : .medium))
                .foregroundStyle(
                    (isSelected || effectiveHovered)
                        ? HimalayaColor.textPrimary(isDark)
                        : HimalayaColor.textSecondary(isDark)
                )
                .lineLimit(1)
                .truncationMode(.tail)
                .padding(.horizontal, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .frame(height: 28)
                .background(
                    isSelected
                        ? HimalayaColor.cardSurface(isDark)
                        : (effectiveHovered ? HimalayaColor.hoverNeutral(isDark) : Color.clear),
                    in: thumbShape
                )
                .overlay(
                    ZStack {
                        if isSelected {
                            thumbShape.strokeBorder(
                                HimalayaColor.borderSubtle(isDark, increasedContrast: increasedContrast),
                                lineWidth: 1
                            )
                        }
                        HimalayaFocusRing(shape: thumbShape, isVisible: isKeyboardFocused)
                    }
                )
                .frame(minHeight: HimalayaControlHeight.standard)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .focused($isFocused)
        .disabled(isDisabled)
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: effectiveHovered)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .onHover { hovering in
            guard !isDisabled && !isSelected else {
                isHovered = false
                return
            }
            isHovered = hovering
        }
        .onChange(of: isFocused) { _, focused in
            isKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
        }
    }
}
