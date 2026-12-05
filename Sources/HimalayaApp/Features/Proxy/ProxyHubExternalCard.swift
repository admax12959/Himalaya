import SwiftUI
import HimalayaCore
import HimalayaDesign
import HimalayaInfra

public struct ProxyHubExternalCard: View {
    @Bindable public var viewModel: ProxyHubViewModel
    public let l10n: L10n

    public init(viewModel: ProxyHubViewModel, l10n: L10n) {
        self.viewModel = viewModel
        self.l10n = l10n
    }

    public var body: some View {
        let isAnyJobActive = viewModel.activeJob != nil

        VStack(alignment: .leading, spacing: 0) {
            HimalayaSectionHeader(l10n.sectionExternalProxy)

            ConcentricCard {
                LabeledRow(l10n.routingModeLabel, helpText: l10n.routingModeDirectHint) {
                    HimalayaSegmentedControl(
                        options: [
                            HimalayaSegmentedOption(.externalProxy, title: l10n.routingModeExternal),
                            HimalayaSegmentedOption(.direct, title: l10n.routingModeDirect)
                        ],
                        selection: $viewModel.routingMode
                    )
                    .disabled(isAnyJobActive)
                }

                if viewModel.routingMode == .externalProxy {
                    HimalayaRowDivider()

                    ExternalQuickFillRowView(viewModel: viewModel, l10n: l10n)

                    HimalayaRowDivider()

                    ExternalPresetRowView(viewModel: viewModel, l10n: l10n)

                    HimalayaRowDivider()

                    ExternalPortModeRowView(viewModel: viewModel, l10n: l10n, isDisabled: isAnyJobActive)

                    HimalayaRowDivider()

                    ExternalHostRowView(viewModel: viewModel, l10n: l10n)

                    HimalayaRowDivider()

                    ExternalPortSectionView(viewModel: viewModel, l10n: l10n)

                    HimalayaRowDivider()

                    ExternalNoProxyRowView(viewModel: viewModel, l10n: l10n)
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
                .padding(.top, 12)
            }
        }
    }
}

// MARK: - Quick Fill Row (Mutually Exclusive L2 Jobs, 0.48 Disabled Opacity)

private struct ExternalQuickFillRowView: View {
    @Bindable var viewModel: ProxyHubViewModel
    let l10n: L10n

    var body: some View {
        let activeJob = viewModel.activeJob

        LabeledRow(l10n.proxyQuickFillLabel) {
            HStack(spacing: 8) {
                QuickFillPillButton(
                    l10n.systemProxy,
                    confirmedLabel: viewModel.confirmedSystemProxyBadgeText,
                    systemImage: "network",
                    isLoading: activeJob == .readingSystemProxy,
                    isConfirmed: viewModel.isSystemProxyConfirmed,
                    isDisabled: activeJob != nil && activeJob != .readingSystemProxy
                ) {
                    viewModel.importFromSystemProxy(l10n: l10n)
                }

                QuickFillPillButton(
                    l10n.autoScan,
                    confirmedLabel: viewModel.confirmedAutoScanBadgeText,
                    systemImage: "dot.radiowaves.left.and.right",
                    isLoading: activeJob == .scanningExternal,
                    isConfirmed: viewModel.isAutoScanConfirmed,
                    isDisabled: activeJob != nil && activeJob != .scanningExternal
                ) {
                    viewModel.runAutoScan(l10n: l10n)
                }
                .popover(isPresented: $viewModel.candidatePickerState.isPresented, arrowEdge: .bottom) {
                    DetectedCandidatesPopoverView(
                        title: l10n.chooseDetectedProxy,
                        candidates: viewModel.candidatePickerState.candidates,
                        l10n: l10n
                    ) { candidate in
                        viewModel.applyDetectedCandidate(candidate)
                    }
                }
            }
            .frame(maxWidth: 320, alignment: .trailing)
        }
    }
}

private struct DetectedCandidatesPopoverView: View {
    let title: String
    let candidates: [DetectedProxyCandidate]
    let l10n: L10n
    let onSelect: @MainActor @Sendable (DetectedProxyCandidate) -> Void

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let isDark = colorScheme == .dark
        let selectHandler = onSelect
        let popoverL10n = l10n

        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(HimalayaColor.textSecondary(isDark))
                .padding(.horizontal, 8)
                .padding(.top, 4)
                .padding(.bottom, 2)

            ForEach(candidates) { @Sendable candidate in
                DetectedCandidateRowButton(
                    candidate: candidate,
                    title: PresetMenuOption.title(for: candidate.preset, l10n: popoverL10n),
                    isDark: isDark,
                    onSelect: selectHandler
                )
            }
        }
        .padding(8)
        .frame(minWidth: 240)
    }
}

private struct DetectedCandidateRowButton: View {
    let candidate: DetectedProxyCandidate
    let title: String
    let isDark: Bool
    let onSelect: @MainActor @Sendable (DetectedProxyCandidate) -> Void

    @State private var isHovered = false
    @State private var isKeyboardFocused = false
    @FocusState private var isFocused: Bool

    nonisolated init(
        candidate: DetectedProxyCandidate,
        title: String,
        isDark: Bool,
        onSelect: @escaping @MainActor @Sendable (DetectedProxyCandidate) -> Void
    ) {
        self.candidate = candidate
        self.title = title
        self.isDark = isDark
        self.onSelect = onSelect
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: HimalayaRadius.control, style: .continuous)

        Button(action: triggerSelection) {
            HStack(spacing: 10) {
                Text(title)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(HimalayaColor.textPrimary(isDark))
                    .lineLimit(1)
                Spacer(minLength: 8)
                Text(verbatim: ":\(candidate.socksPort) · \(candidate.latencyMs) ms")
                    .font(.system(size: 12, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(HimalayaColor.textSecondary(isDark))
            }
            .padding(.horizontal, 10)
            .frame(height: HimalayaControlHeight.standard)
            .background(
                isHovered ? HimalayaColor.controlSurfaceHover(isDark) : Color.clear,
                in: shape
            )
            .overlay(
                ZStack {
                    shape.strokeBorder(
                        isHovered ? HimalayaColor.borderControl(isDark) : Color.clear,
                        lineWidth: 1
                    )
                    HimalayaFocusRing(shape: shape, isVisible: isKeyboardFocused)
                }
            )
            .frame(minHeight: HimalayaHitTarget.minimum)
            .contentShape(Rectangle())
        }
        .buttonStyle(HimalayaPressButtonStyle())
        .focusEffectDisabled()
        .focused($isFocused)
        .onHover { isHovered = $0 }
        .onChange(of: isFocused) { _, focused in
            isKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
        }
    }

    private func triggerSelection() {
        HimalayaHaptics.tap()
        onSelect(candidate)
    }
}

// MARK: - Client Preset Menu Row

private struct PresetMenuOption: Identifiable, Sendable, Equatable {
    let id: ProxyPreset
    let title: String

    nonisolated static func title(for preset: ProxyPreset, l10n: L10n) -> String {
        switch preset {
        case .singBox:
            return l10n.presetSingBoxExternal
        case .custom:
            return l10n.presetCustom
        case .clashVerge, .mihomo, .surge, .v2ray:
            return preset.displayName
        }
    }

    nonisolated static func allOptions(l10n: L10n) -> [PresetMenuOption] {
        var result: [PresetMenuOption] = []
        result.reserveCapacity(ProxyPreset.allCases.count)
        for preset in ProxyPreset.allCases {
            result.append(PresetMenuOption(id: preset, title: title(for: preset, l10n: l10n)))
        }
        return result
    }
}

private struct ExternalPresetRowView: View {
    let viewModel: ProxyHubViewModel
    let l10n: L10n

    var body: some View {
        let currentTitle = PresetMenuOption.title(for: viewModel.config.preset, l10n: l10n)
        let options = PresetMenuOption.allOptions(l10n: l10n)
        let isBusy = viewModel.activeJob != nil
        let onSelect: @MainActor @Sendable (ProxyPreset) -> Void = { preset in
            viewModel.selectExternalPreset(preset)
        }

        LabeledRow(l10n.presetLabel) {
            HimalayaMenuButton(currentTitle, isDisabled: isBusy) {
                ForEach(options) { @Sendable option in
                    PresetMenuItemButton(option: option, onSelect: onSelect)
                }
            }
            .frame(minWidth: 184, maxWidth: 224)
        }
    }
}

private struct PresetMenuItemButton: View {
    let option: PresetMenuOption
    let onSelect: @MainActor @Sendable (ProxyPreset) -> Void

    nonisolated init(
        option: PresetMenuOption,
        onSelect: @escaping @MainActor @Sendable (ProxyPreset) -> Void
    ) {
        self.option = option
        self.onSelect = onSelect
    }

    var body: some View {
        Button(option.title) {
            onSelect(option.id)
        }
    }
}

// MARK: - Strict Single-Line 48pt Host, Port & NO_PROXY Rows (Zero Subtitle, Zero Shift Validation)

private struct ExternalHostRowView: View {
    @Bindable var viewModel: ProxyHubViewModel
    let l10n: L10n

    var body: some View {
        let isInvalid = !viewModel.isHostValid
        let isDisabled = viewModel.activeJob != nil
        let feedbackText: String? = isInvalid ? l10n.proxyHostInvalidShort : nil

        LabeledRow(l10n.hostLabel, helpText: l10n.proxyHostHint) {
            TextField("127.0.0.1", text: $viewModel.hostText)
                .autocorrectionDisabled(true)
                .himalayaInputChrome(isError: isInvalid, isWarning: false)
                .frame(width: HimalayaFieldWidth.host)
                .disabled(isDisabled)
                .optionalHelp(feedbackText)
                .accessibilityLabel(l10n.hostLabel)
                .accessibilityValue(feedbackText ?? viewModel.hostText)
                .onChange(of: viewModel.hostText) { oldVal, newVal in
                    viewModel.handleHostFieldChange(oldValue: oldVal, newValue: newVal, l10n: l10n)
                }
                .onSubmit {
                    viewModel.testProxy(l10n: l10n)
                }
        }
    }
}

private struct ExternalPortSectionView: View {
    @Bindable var viewModel: ProxyHubViewModel
    let l10n: L10n

    var body: some View {
        let report = viewModel.probeState.displayReport
        let isDisabled = viewModel.activeJob != nil

        if viewModel.portMode == .mixed {
            let isPortInvalid = !viewModel.isMixedPortValid
            let isProtocolWarning = !isPortInvalid && (report.map { !$0.isHealthy } ?? false)
            let warningHelp: String? = if isProtocolWarning {
                if report?.httpOnlyDetected == true {
                    l10n.httpOnlyWarning
                } else if report?.authRequired == true {
                    l10n.probeAuthRequired
                } else {
                    l10n.probeFailedUnreachable
                }
            } else {
                nil
            }
            let feedbackText: String? = isPortInvalid ? l10n.proxyPortInvalidShort : warningHelp

            LabeledRow(l10n.portLabel, helpText: l10n.proxyMixedPortHint) {
                TextField("7897", text: $viewModel.mixedPortText)
                    .monospacedDigit()
                    .himalayaInputChrome(isError: isPortInvalid, isWarning: isProtocolWarning)
                    .frame(width: HimalayaFieldWidth.port)
                    .disabled(isDisabled)
                    .optionalHelp(feedbackText)
                    .accessibilityLabel(l10n.portLabel)
                    .accessibilityValue(feedbackText ?? viewModel.mixedPortText)
                    .onChange(of: viewModel.mixedPortText) { _, newVal in
                        viewModel.commitMixedPort(newVal)
                    }
                    .onSubmit {
                        viewModel.testProxy(l10n: l10n)
                    }
            }
        } else if viewModel.portMode == .socks5Only {
            let socksWarning = viewModel.isSocksPortValid
                && (report.map { $0.httpOnlyDetected || $0.authRequired || !$0.socksReachable } ?? false)
            let socksWarningHelp: String? = if socksWarning {
                if report?.httpOnlyDetected == true {
                    l10n.httpOnlyWarning
                } else if report?.authRequired == true {
                    l10n.probeAuthRequired
                } else {
                    l10n.probeFailedUnreachable
                }
            } else {
                nil
            }

            SplitPortRowView(
                label: "SOCKS5",
                hint: l10n.proxySocksOnlyPortHint,
                invalidHint: l10n.proxyPortInvalidShort,
                warningHint: socksWarningHelp,
                placeholder: "1080",
                text: $viewModel.socksPortText,
                isPortInvalid: !viewModel.isSocksPortValid,
                isProtocolWarning: socksWarning,
                isDisabled: isDisabled,
                onCommit: { newVal in
                    viewModel.commitSocksOnlyPort(newVal)
                },
                onSubmit: {
                    viewModel.testProxy(l10n: l10n)
                }
            )
        } else {
            let socksWarning = viewModel.isSocksPortValid
                && (report.map { $0.httpOnlyDetected || $0.authRequired || !$0.socksReachable } ?? false)
            let socksWarningHelp: String? = if socksWarning {
                if report?.httpOnlyDetected == true {
                    l10n.httpOnlyWarning
                } else if report?.authRequired == true {
                    l10n.probeAuthRequired
                } else {
                    l10n.probeFailedUnreachable
                }
            } else {
                nil
            }

            SplitPortRowView(
                label: "SOCKS5",
                hint: l10n.proxySocksPortHint,
                invalidHint: l10n.proxyPortInvalidShort,
                warningHint: socksWarningHelp,
                placeholder: "7897",
                text: $viewModel.socksPortText,
                isPortInvalid: !viewModel.isSocksPortValid,
                isProtocolWarning: socksWarning,
                isDisabled: isDisabled,
                onCommit: { newVal in
                    viewModel.commitSplitPort(socks: newVal)
                },
                onSubmit: {
                    viewModel.testProxy(l10n: l10n)
                }
            )

            HimalayaRowDivider()

            let httpWarning = viewModel.isHttpPortValid && (report.map { !$0.httpReachable } ?? false)
            SplitPortRowView(
                label: "HTTP",
                hint: l10n.proxyHttpPortHint,
                invalidHint: l10n.proxyPortInvalidShort,
                warningHint: httpWarning ? l10n.probeFailedUnreachable : nil,
                placeholder: "7897",
                text: $viewModel.httpPortText,
                isPortInvalid: !viewModel.isHttpPortValid,
                isProtocolWarning: httpWarning,
                isDisabled: isDisabled,
                onCommit: { newVal in
                    viewModel.commitSplitPort(http: newVal)
                },
                onSubmit: {
                    viewModel.testProxy(l10n: l10n)
                }
            )

            HimalayaRowDivider()

            let httpsWarning = viewModel.isHttpsPortValid && (report.map { !$0.httpsReachable } ?? false)
            SplitPortRowView(
                label: "HTTPS",
                hint: l10n.proxyHttpsPortHint,
                invalidHint: l10n.proxyPortInvalidShort,
                warningHint: httpsWarning ? l10n.probeFailedUnreachable : nil,
                placeholder: "7897",
                text: $viewModel.httpsPortText,
                isPortInvalid: !viewModel.isHttpsPortValid,
                isProtocolWarning: httpsWarning,
                isDisabled: isDisabled,
                onCommit: { newVal in
                    viewModel.commitSplitPort(https: newVal)
                },
                onSubmit: {
                    viewModel.testProxy(l10n: l10n)
                }
            )
        }
    }
}

private struct SplitPortRowView: View {
    let label: String
    let hint: String
    let invalidHint: String
    let warningHint: String?
    let placeholder: String
    @Binding var text: String
    let isPortInvalid: Bool
    let isProtocolWarning: Bool
    let isDisabled: Bool
    let onCommit: (String) -> Void
    let onSubmit: () -> Void

    var body: some View {
        let feedbackText: String? = isPortInvalid ? invalidHint : warningHint

        LabeledRow(label, helpText: hint) {
            TextField(placeholder, text: $text)
                .monospacedDigit()
                .himalayaInputChrome(isError: isPortInvalid, isWarning: isProtocolWarning)
                .frame(width: HimalayaFieldWidth.port)
                .disabled(isDisabled)
                .optionalHelp(feedbackText)
                .accessibilityLabel(label)
                .accessibilityValue(feedbackText ?? text)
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
                    viewModel.commitNoProxy(newVal, normalizeFieldText: false)
                }
        }
        .padding(.horizontal, 4)
        .frame(minHeight: HimalayaControlHeight.rowMin)
    }
}

private extension View {
    @ViewBuilder
    func optionalHelp(_ text: String?) -> some View {
        if let text, !text.isEmpty {
            help(text)
        } else {
            self
        }
    }
}

// MARK: - Responsive Port Mode Row (< 400pt Deterministic Stack with Hysteresis)

private enum PortModeRowLayout: Equatable, Sendable {
    case inline
    case stacked

    static let breakpoint: CGFloat = 400
    static let hysteresisHalfBand: CGFloat = 7

    static func classify(width: CGFloat) -> PortModeRowLayout {
        width < breakpoint ? .stacked : .inline
    }

    static func classify(width: CGFloat, current: PortModeRowLayout) -> PortModeRowLayout {
        switch current {
        case .inline:
            return width < (breakpoint - hysteresisHalfBand) ? .stacked : .inline
        case .stacked:
            return width >= (breakpoint + hysteresisHalfBand) ? .inline : .stacked
        }
    }
}

private struct ExternalPortModeRowView: View {
    @Bindable var viewModel: ProxyHubViewModel
    let l10n: L10n
    let isDisabled: Bool

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var layout: PortModeRowLayout = .inline
    @State private var hasMeasured = false

    var body: some View {
        let isDark = colorScheme == .dark
        let increasedContrast = colorSchemeContrast == .increased
        let options: [HimalayaSegmentedOption<ProxyPortMode>] = [
            HimalayaSegmentedOption(.mixed, title: l10n.portModeMixed),
            HimalayaSegmentedOption(.split, title: l10n.portModeSplit),
            HimalayaSegmentedOption(.socks5Only, title: l10n.portModeSocks5Only)
        ]

        ZStack(alignment: .leading) {
            if layout == .stacked {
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
            guard width > 0 else { return }
            let next: PortModeRowLayout
            if hasMeasured {
                next = PortModeRowLayout.classify(width: width, current: layout)
            } else {
                hasMeasured = true
                next = PortModeRowLayout.classify(width: width)
            }
            if layout != next {
                layout = next
            }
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
