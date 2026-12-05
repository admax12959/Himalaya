import AppKit
import HimalayaCore
import HimalayaDesign
import HimalayaInfra
import SwiftUI

private enum DiagnosticsCopyConfirmation: Equatable, Sendable {
    case none
    case summary
    case egressIP
    case details
}

private enum DiagnosticsRowActionKind: Equatable, Sendable {
    case openProxy
    case openDetails
    case recheck
}

/// Dedicated in-place Launch Check Details subpage navigated from the Antigravity cockpit's
/// bottom progressive-disclosure diagnostics capsule.
public struct AntigravityDiagnosticsDetailView: View {
    @Bindable public var viewModel: AntigravityViewModel
    public let l10n: L10n
    public let onNavigateToProxy: (() -> Void)?

    public init(
        viewModel: AntigravityViewModel,
        l10n: L10n,
        onNavigateToProxy: (() -> Void)? = nil
    ) {
        self.viewModel = viewModel
        self.l10n = l10n
        self.onNavigateToProxy = onNavigateToProxy
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            AntigravityNetworkCheckCard(
                viewModel: viewModel,
                l10n: l10n,
                onNavigateToProxy: onNavigateToProxy,
                showSectionHeader: false
            )

            if let errorSummary = activeErrorSummary {
                HimalayaErrorCardView(
                    summary: errorSummary,
                    details: viewModel.hasTechnicalDetails ? viewModel.formattedTechnicalDetails() : nil,
                    showDetailsLabel: l10n.showDetails,
                    hideDetailsLabel: l10n.hideDetails,
                    copyHelpText: l10n.copyError,
                    retryTitle: l10n.diagRecheck,
                    isRetrying: viewModel.diagnosticsMachine.isBusy,
                    onRetry: {
                        viewModel.runNetworkDiagnostics(l10n: l10n)
                    }
                )
            }
        }
    }

    private var activeErrorSummary: String? {
        if let selectedErr = viewModel.errorMessage(for: viewModel.selectedTarget), !selectedErr.isEmpty {
            return selectedErr
        }
        if case .blocked(let reason) = viewModel.diagnosticsMachine.verdict {
            return l10n.gateBlockedReason(
                reason,
                host: viewModel.proxyHub.config.formattedHostForURL,
                port: viewModel.proxyHub.config.effectiveSocksPort
            )
        }
        return nil
    }
}

public struct AntigravityNetworkCheckCard: View {
    @Bindable public var viewModel: AntigravityViewModel
    public let l10n: L10n
    public let onNavigateToProxy: (() -> Void)?
    public let showSectionHeader: Bool

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var copyConfirmation: DiagnosticsCopyConfirmation = .none
    @State private var copyResetTask: Task<Void, Never>?
    @State private var revealPhase: ProbingRevealPhase = .hidden

    public init(
        viewModel: AntigravityViewModel,
        l10n: L10n,
        onNavigateToProxy: (() -> Void)? = nil,
        showSectionHeader: Bool = true
    ) {
        self.viewModel = viewModel
        self.l10n = l10n
        self.onNavigateToProxy = onNavigateToProxy
        self.showSectionHeader = showSectionHeader
    }

    public var body: some View {
        let isDark = colorScheme == .dark
        let increasedContrast = colorSchemeContrast == .increased
        let activeRunID = viewModel.diagnosticsMachine.activeRunID
        let isRunningRevealed = revealPhase.isRevealed(for: activeRunID)
        let displayRows = viewModel.diagnosticsMachine.displayRows
        let endpoint = viewModel.proxyHub.endpointDisplayString()
        let isIPRevealed = viewModel.egressIPMaskState.isRevealed
        let isIPCopyConfirmed = copyConfirmation == .egressIP
        let isBusy = viewModel.isBusy
        let cardL10n = l10n
        let onToggleIPMask: @MainActor @Sendable () -> Void = {
            viewModel.toggleEgressIPMask()
        }
        let onCopyIP: @MainActor @Sendable (String) -> Void = { text in
            copyText(text, target: .egressIP)
        }
        let onContextAction: @MainActor @Sendable (DiagnosticsRowActionKind) -> Void = { actionKind in
            handleRowContextAction(actionKind)
        }

        VStack(alignment: .leading, spacing: 0) {
            if showSectionHeader {
                HimalayaSectionHeader(l10n.sectionNetworkDiagnostics)
            }

            ConcentricCard {
                verdictSummaryRow(isDark: isDark, isRunningRevealed: isRunningRevealed)

                ForEach(DiagnosticProbeID.allCases) { @Sendable probe in
                    DiagnosticChecklistRowItem(
                        probe: probe,
                        phase: displayRows[probe.rawValue],
                        endpoint: endpoint,
                        isIPRevealed: isIPRevealed,
                        isIPCopyConfirmed: isIPCopyConfirmed,
                        isBusy: isBusy,
                        l10n: cardL10n,
                        onToggleIPMask: onToggleIPMask,
                        onCopyIP: onCopyIP,
                        onContextAction: onContextAction
                    )
                }

                HimalayaRowDivider()

                footerActionsRow(isDark: isDark)

                if viewModel.detailsDisclosure == .expanded && viewModel.hasTechnicalDetails {
                    technicalDetailsSection(isDark: isDark, increasedContrast: increasedContrast)
                        .transition(.opacity)
                }
            }
            .animation(
                HimalayaMotion.standard(reduceMotion: reduceMotion),
                value: viewModel.detailsDisclosure
            )
        }
        .task(id: activeRunID) {
            await updateRevealPhase(for: activeRunID)
        }
        .onDisappear {
            copyResetTask?.cancel()
            copyResetTask = nil
            revealPhase = .hidden
        }
    }

    // MARK: - Top Verdict & Trigger Row

    @ViewBuilder
    private func verdictSummaryRow(isDark: Bool, isRunningRevealed: Bool) -> some View {
        let diagState = viewModel.diagnosticsMachine.state
        let badgeMeta = resolvedVerdictBadge(for: diagState, isRunningRevealed: isRunningRevealed)
        let subtitle = resolvedVerdictSubtitle(for: diagState, isRunningRevealed: isRunningRevealed)
        let isGateWithoutDiag = viewModel.launchGateMachine.state == .checkingConflict
            || viewModel.processState.isLaunching
        let isButtonDisabled = viewModel.diagnosticsMachine.isCanceling
            || viewModel.isInstallingHomebrew
            || isGateWithoutDiag

        HStack(spacing: 10) {
            HimalayaBadge(
                badgeMeta.title,
                tone: badgeMeta.tone,
                leading: badgeMeta.leading,
                isLoading: badgeMeta.isLoading
            )
            .frame(minWidth: 96, alignment: .leading)

            Text(verbatim: subtitle)
                .font(.system(size: 12))
                .monospacedDigit()
                .foregroundStyle(HimalayaColor.textSecondary(isDark))
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)

            FeatureDemoTrigger(
                kind: .networkDiagnosticsScope,
                title: l10n.sectionNetworkDiagnostics,
                subtitle: l10n.diagScopeDemo
            )

            DiagnosticsRunButton(
                runLabel: l10n.diagRecheck,
                cancelLabel: l10n.cancel,
                cancelingLabel: l10n.diagCanceling,
                state: diagState,
                isRunningRevealed: isRunningRevealed,
                isDisabled: isButtonDisabled
            ) {
                viewModel.toggleNetworkDiagnostics(l10n: l10n)
            }
            .accessibilityIdentifier("antigravity.diagnostics.detailRecheckButton")
        }
        .padding(.horizontal, 4)
        .frame(height: HimalayaControlHeight.rowMin)
    }

    // MARK: - Bottom Footer Actions Row

    @ViewBuilder
    private func footerActionsRow(isDark: Bool) -> some View {
        let hasResult = viewModel.diagnosticsMachine.latestResult != nil
        let hasDetails = viewModel.hasTechnicalDetails
        let isExpanded = viewModel.detailsDisclosure == .expanded

        HStack(spacing: 8) {
            Text(l10n.agDetailsParallelFooter)
                .font(.system(size: 11.5))
                .foregroundStyle(HimalayaColor.textTertiary(isDark))
                .lineLimit(1)
                .truncationMode(.tail)

            Spacer(minLength: 8)

            HimalayaSecondaryButton(
                l10n.diagCopySummary,
                systemImage: "doc.on.doc",
                isConfirmed: copyConfirmation == .summary,
                isDisabled: !hasResult || viewModel.diagnosticsMachine.isBusy
            ) {
                let text = viewModel.formattedDiagnosticSummary(l10n: l10n)
                copyText(text, target: .summary)
            }

            HimalayaSecondaryButton(
                isExpanded ? l10n.agDetailsRawHide : l10n.agDetailsRawShow,
                systemImage: isExpanded ? "chevron.up" : "chevron.down",
                isDisabled: !hasDetails || viewModel.diagnosticsMachine.isBusy
            ) {
                withAnimation(HimalayaMotion.standard(reduceMotion: reduceMotion)) {
                    viewModel.toggleTechnicalDetails()
                }
            }
        }
        .padding(.horizontal, 4)
        .frame(height: HimalayaControlHeight.rowMin)
    }

    // MARK: - Expandable Technical Details Block (Below Footer, Zero Upward Displacement)

    @ViewBuilder
    private func technicalDetailsSection(isDark: Bool, increasedContrast: Bool) -> some View {
        let detailsText = viewModel.formattedTechnicalDetails()
        let codeShape = RoundedRectangle(cornerRadius: HimalayaRadius.cardInner, style: .continuous)

        VStack(alignment: .leading, spacing: 8) {
            HimalayaRowDivider()

            HStack(spacing: 8) {
                Text(l10n.showDetails)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(HimalayaColor.textSecondary(isDark))

                Spacer(minLength: 8)

                HimalayaIconButton(
                    systemImage: "doc.on.doc",
                    helpText: l10n.diagCopyDetailsHelp,
                    isConfirmed: copyConfirmation == .details
                ) {
                    copyText(detailsText, target: .details)
                }
            }
            .padding(.horizontal, 4)

            HimalayaScrollView(.vertical, indicators: .overlay) {
                Text(verbatim: detailsText)
                    .font(.system(size: 11.5, weight: .regular, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(HimalayaColor.textPrimary(isDark))
                    .textSelection(.enabled)
                    .lineSpacing(3)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
            }
            .frame(maxHeight: 180)
            .background(HimalayaColor.inputSurface(isDark), in: codeShape)
            .overlay(
                codeShape.strokeBorder(
                    HimalayaColor.borderSubtle(isDark, increasedContrast: increasedContrast),
                    lineWidth: 1
                )
            )
            .padding(.horizontal, 4)
            .padding(.bottom, 4)
        }
    }

    // MARK: - Presentation Mapping

    private struct VerdictBadgeMeta {
        let title: String
        let tone: HimalayaBadgeTone
        let leading: HimalayaBadgeLeading
        let isLoading: Bool
    }

    private func resolvedVerdictBadge(
        for state: NetworkDiagnosticsMachine.State,
        isRunningRevealed: Bool
    ) -> VerdictBadgeMeta {
        switch state {
        case .untested:
            return VerdictBadgeMeta(
                title: l10n.diagVerdictUntested,
                tone: .neutral,
                leading: .dot(.neutral),
                isLoading: false
            )
        case .running(_, _, _, _, let previous):
            if isRunningRevealed {
                return VerdictBadgeMeta(
                    title: l10n.diagVerdictRunning,
                    tone: .accent,
                    leading: .dot(.neutral),
                    isLoading: true
                )
            }
            // During the initial 150ms anti-flicker window, preserve the baseline title/tone/dot while
            // binding `isLoading: true` directly to live state so `LeadingIndicatorSlot` executes its
            // single 150ms delay in sync with `ProbingRevealPhase` (zero 300ms double delay).
            let baseline = resolvedVerdictBadge(
                for: previous.map { .completed($0) } ?? .untested,
                isRunningRevealed: false
            )
            return VerdictBadgeMeta(
                title: baseline.title,
                tone: baseline.tone,
                leading: baseline.leading,
                isLoading: true
            )
        case .canceling:
            return VerdictBadgeMeta(
                title: l10n.diagVerdictCanceling,
                tone: .accent,
                leading: .dot(.neutral),
                isLoading: true
            )
        case .stale:
            return VerdictBadgeMeta(
                title: l10n.diagVerdictStale,
                tone: .amber,
                leading: .dot(.amber),
                isLoading: false
            )
        case .completed(let result):
            switch result.verdict {
            case .ready:
                return VerdictBadgeMeta(
                    title: l10n.diagVerdictReady,
                    tone: .green,
                    leading: .dot(.green),
                    isLoading: false
                )
            case .restricted:
                return VerdictBadgeMeta(
                    title: l10n.diagVerdictRestricted,
                    tone: .amber,
                    leading: .dot(.amber),
                    isLoading: false
                )
            case .blocked:
                return VerdictBadgeMeta(
                    title: l10n.diagVerdictBlocked,
                    tone: .red,
                    leading: .dot(.red),
                    isLoading: false
                )
            }
        }
    }

    private func resolvedVerdictSubtitle(
        for state: NetworkDiagnosticsMachine.State,
        isRunningRevealed: Bool
    ) -> String {
        switch state {
        case .untested:
            return l10n.diagSubUntested
        case .running(_, let trigger, _, _, let previous):
            if isRunningRevealed {
                return trigger == .preLaunchGate ? l10n.diagSubRunningGate : l10n.diagSubRunningManual
            }
            return resolvedVerdictSubtitle(
                for: previous.map { .completed($0) } ?? .untested,
                isRunningRevealed: false
            )
        case .canceling:
            return l10n.diagSubCanceling
        case .stale:
            return l10n.diagSubStale
        case .completed(let result):
            let timeStr = viewModel.lastDiagnosticsCompletedAt.map(ProxyHubViewModel.formatProbeTimestamp) ?? "—"
            let durationStr = AntigravityViewModel.formatDuration(result.elapsedMs)
            return l10n.diagLastChecked(
                time: timeStr,
                durationText: durationStr,
                fromGate: result.trigger == .preLaunchGate
            )
        }
    }

    private func updateRevealPhase(for runID: UInt64) async {
        guard runID != 0 else {
            revealPhase = .hidden
            return
        }
        revealPhase = .waiting(taskID: runID)
        do {
            try await Task.sleep(for: .milliseconds(150))
        } catch {
            return
        }
        if !Task.isCancelled && viewModel.diagnosticsMachine.activeRunID == runID {
            revealPhase = .revealed(taskID: runID)
        }
    }

    private func handleRowContextAction(_ action: DiagnosticsRowActionKind) {
        switch action {
        case .openProxy:
            onNavigateToProxy?()
        case .openDetails:
            withAnimation(HimalayaMotion.standard(reduceMotion: reduceMotion)) {
                viewModel.openTechnicalDetails()
            }
        case .recheck:
            viewModel.runNetworkDiagnostics(l10n: l10n)
        }
    }

    private func copyText(_ text: String, target: DiagnosticsCopyConfirmation) {
        guard !text.isEmpty else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)

        copyConfirmation = target
        HimalayaToastCenter.shared.show(
            l10n.copiedToast,
            tone: .success,
            deduplicationKey: "antigravity.diag.copied"
        )

        copyResetTask?.cancel()
        copyResetTask = Task { @MainActor in
            do {
                try await Task.sleep(for: .milliseconds(1200))
            } catch {
                return
            }
            if !Task.isCancelled && copyConfirmation == target {
                copyConfirmation = .none
            }
        }
    }
}

// MARK: - Fixed 48pt Diagnostic Checklist Row (Zero Insertion / Zero Height Shift)

private struct DiagnosticChecklistRowItem: View {
    let probe: DiagnosticProbeID
    let phase: DiagnosticRowPhase
    let endpoint: String
    let isIPRevealed: Bool
    let isIPCopyConfirmed: Bool
    let isBusy: Bool
    let l10n: L10n
    let onToggleIPMask: @MainActor @Sendable () -> Void
    let onCopyIP: @MainActor @Sendable (String) -> Void
    let onContextAction: @MainActor @Sendable (DiagnosticsRowActionKind) -> Void

    nonisolated init(
        probe: DiagnosticProbeID,
        phase: DiagnosticRowPhase,
        endpoint: String,
        isIPRevealed: Bool,
        isIPCopyConfirmed: Bool,
        isBusy: Bool,
        l10n: L10n,
        onToggleIPMask: @escaping @MainActor @Sendable () -> Void,
        onCopyIP: @escaping @MainActor @Sendable (String) -> Void,
        onContextAction: @escaping @MainActor @Sendable (DiagnosticsRowActionKind) -> Void
    ) {
        self.probe = probe
        self.phase = phase
        self.endpoint = endpoint
        self.isIPRevealed = isIPRevealed
        self.isIPCopyConfirmed = isIPCopyConfirmed
        self.isBusy = isBusy
        self.l10n = l10n
        self.onToggleIPMask = onToggleIPMask
        self.onCopyIP = onCopyIP
        self.onContextAction = onContextAction
    }

    var body: some View {
        VStack(spacing: 0) {
            HimalayaRowDivider()
            DiagnosticChecklistRowView(
                probe: probe,
                phase: phase,
                endpoint: endpoint,
                isIPRevealed: isIPRevealed,
                isIPCopyConfirmed: isIPCopyConfirmed,
                isBusy: isBusy,
                l10n: l10n,
                onToggleIPMask: onToggleIPMask,
                onCopyIP: onCopyIP,
                onContextAction: onContextAction
            )
        }
    }
}

private enum DiagnosticRowWidthTier: Equatable, Sendable {
    case wide
    case narrow

    static let breakpoint: CGFloat = 420
    static let hysteresisHalfBand: CGFloat = 7

    static func classify(width: CGFloat) -> DiagnosticRowWidthTier {
        width < breakpoint ? .narrow : .wide
    }

    static func classify(width: CGFloat, current: DiagnosticRowWidthTier) -> DiagnosticRowWidthTier {
        switch current {
        case .wide:
            return width < (breakpoint - hysteresisHalfBand) ? .narrow : .wide
        case .narrow:
            return width >= (breakpoint + hysteresisHalfBand) ? .wide : .narrow
        }
    }
}

private struct DiagnosticChecklistRowView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.himalayaTheme) private var theme

    let probe: DiagnosticProbeID
    let phase: DiagnosticRowPhase
    let endpoint: String
    let isIPRevealed: Bool
    let isIPCopyConfirmed: Bool
    let isBusy: Bool
    let l10n: L10n
    let onToggleIPMask: @MainActor @Sendable () -> Void
    let onCopyIP: @MainActor @Sendable (String) -> Void
    let onContextAction: @MainActor @Sendable (DiagnosticsRowActionKind) -> Void

    @State private var widthTier: DiagnosticRowWidthTier = .wide
    @State private var hasMeasuredWidth = false

    nonisolated init(
        probe: DiagnosticProbeID,
        phase: DiagnosticRowPhase,
        endpoint: String,
        isIPRevealed: Bool,
        isIPCopyConfirmed: Bool,
        isBusy: Bool,
        l10n: L10n,
        onToggleIPMask: @escaping @MainActor @Sendable () -> Void,
        onCopyIP: @escaping @MainActor @Sendable (String) -> Void,
        onContextAction: @escaping @MainActor @Sendable (DiagnosticsRowActionKind) -> Void
    ) {
        self.probe = probe
        self.phase = phase
        self.endpoint = endpoint
        self.isIPRevealed = isIPRevealed
        self.isIPCopyConfirmed = isIPCopyConfirmed
        self.isBusy = isBusy
        self.l10n = l10n
        self.onToggleIPMask = onToggleIPMask
        self.onCopyIP = onCopyIP
        self.onContextAction = onContextAction
    }

    var body: some View {
        let isDark = colorScheme == .dark
        let isNarrowEgressFailure: Bool = {
            guard widthTier == .narrow, probe == .egressGeo, case .finished(let result) = phase else {
                return false
            }
            return result.severity == .fail
        }()

        ZStack(alignment: .leading) {
            if isNarrowEgressFailure, case .finished(let result) = phase {
                DiagnosticNarrowEgressFailureRow(
                    title: l10n.diagProbeTitle(probe),
                    helpText: l10n.diagProbeIdleHint(probe, endpoint: endpoint),
                    result: result,
                    idleContent: idleIndicatorContent(isDark: isDark),
                    isIPRevealed: isIPRevealed,
                    isIPCopyConfirmed: isIPCopyConfirmed,
                    isBusy: isBusy,
                    isDark: isDark,
                    accentColor: theme.accent,
                    l10n: l10n,
                    onToggleIPMask: onToggleIPMask,
                    onCopyIP: onCopyIP,
                    onOpenDetails: { onContextAction(.openDetails) }
                )
            } else {
                HStack(spacing: 10) {
                    LeadingIndicatorSlot(
                        idleContent: idleIndicatorContent(isDark: isDark),
                        isLoading: phase == .running,
                        isConfirmed: false,
                        checkmarkSize: 12,
                        checkmarkColor: HimalayaColor.statusGreen(isDark),
                        spinnerTint: theme.accent,
                        trailingSpacing: 0
                    )

                    Text(l10n.diagProbeTitle(probe))
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(HimalayaColor.textPrimary(isDark))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .layoutPriority(1)
                        .help(l10n.diagProbeIdleHint(probe, endpoint: endpoint))

                    Spacer(minLength: 8)

                    trailingSlot(isDark: isDark)
                }
                .padding(.horizontal, 4)
                .frame(height: HimalayaControlHeight.rowMin)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.width
        } action: { width in
            guard width > 0 else { return }
            let next: DiagnosticRowWidthTier
            if hasMeasuredWidth {
                next = DiagnosticRowWidthTier.classify(width: width, current: widthTier)
            } else {
                hasMeasuredWidth = true
                next = DiagnosticRowWidthTier.classify(width: width)
            }
            if widthTier != next {
                widthTier = next
            }
        }
    }

    private func idleIndicatorContent(isDark: Bool) -> LeadingIndicatorIdleContent {
        switch phase {
        case .idle, .queued:
            return .symbol(name: "circle", size: 11, color: HimalayaColor.textTertiary(isDark).opacity(0.75))
        case .running:
            return .symbol(name: "circle", size: 11, color: theme.accent)
        case .finished(let result):
            switch result.severity {
            case .pass:
                return .symbol(name: "checkmark.circle.fill", size: 13, color: HimalayaColor.statusGreen(isDark))
            case .warn:
                return .symbol(name: "exclamationmark.triangle.fill", size: 12.5, color: HimalayaColor.statusAmber(isDark))
            case .fail:
                return .symbol(name: "xmark.circle.fill", size: 13, color: HimalayaColor.statusRed(isDark))
            case .skipped:
                return .symbol(name: "minus.circle", size: 12.5, color: HimalayaColor.textTertiary(isDark))
            }
        }
    }

    @ViewBuilder
    private func trailingSlot(isDark: Bool) -> some View {
        switch phase {
        case .idle, .queued:
            Text(verbatim: "—")
                .font(.system(size: 12, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(HimalayaColor.textTertiary(isDark))
                .lineLimit(1)

        case .running:
            Text(l10n.diagCheckingShort)
                .font(.system(size: 12, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(HimalayaColor.textTertiary(isDark))
                .lineLimit(1)

        case .finished(let result):
            if result.severity == .skipped {
                Text(l10n.diagRowSkipped)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(HimalayaColor.textTertiary(isDark))
                    .lineLimit(1)
                    .help(result.summary)
            } else if result.severity == .fail {
                HStack(spacing: 8) {
                    Text(verbatim: result.summary)
                        .font(.system(size: 12, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(HimalayaColor.statusRed(isDark))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .layoutPriority(1)
                        .help(result.summary)

                    if probe == .egressGeo, let rawIP = result.egressIP, !rawIP.isEmpty {
                        egressIPControls(rawIP: rawIP, isDark: isDark)
                            .fixedSize(horizontal: true, vertical: false)
                    }

                    failureActionButton(for: result)
                        .fixedSize(horizontal: true, vertical: false)
                }
            } else if probe == .egressGeo, let rawIP = result.egressIP, !rawIP.isEmpty {
                let geoLabel: String = if let code = result.egressCountryCode, !code.isEmpty {
                    result.severity == .warn
                        ? "\(code) · \(l10n.diagRegionRestrictedShort)"
                        : code
                } else {
                    result.summary
                }

                HStack(spacing: 6) {
                    Text(verbatim: geoLabel)
                        .font(.system(size: 12, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(
                            result.severity == .warn
                                ? HimalayaColor.statusAmber(isDark)
                                : HimalayaColor.textSecondary(isDark)
                        )
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(result.summary)

                    egressIPControls(rawIP: rawIP, isDark: isDark)
                        .fixedSize(horizontal: true, vertical: false)
                }
            } else {
                Text(verbatim: result.summary)
                    .font(.system(size: 12, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(
                        result.severity == .warn
                            ? HimalayaColor.statusAmber(isDark)
                            : HimalayaColor.textSecondary(isDark)
                    )
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(result.summary)
            }
        }
    }

    @ViewBuilder
    private func failureActionButton(for result: DiagnosticProbeResult) -> some View {
        switch probe {
        case .localProxyHandshake:
            HimalayaSecondaryButton(l10n.agGoToProxyHub, isDisabled: isBusy) {
                onContextAction(.openProxy)
            }
        case .singleInstance:
            HimalayaSecondaryButton(l10n.diagRecheck, isDisabled: isBusy) {
                onContextAction(.recheck)
            }
        case .egressGeo, .upstreamTLS, .dnsAndProtocolPolicy:
            HimalayaSecondaryButton(l10n.showDetails, isDisabled: isBusy) {
                onContextAction(.openDetails)
            }
        }
    }

    @ViewBuilder
    private func egressIPControls(rawIP: String, isDark: Bool) -> some View {
        let displayIP = isIPRevealed ? rawIP : NetworkDiagnosticsService.maskEgressIP(rawIP)

        HStack(spacing: 4) {
            EgressIPCopyButton(
                displayText: displayIP,
                helpText: l10n.diagCopyIPHelp,
                isConfirmed: isIPCopyConfirmed
            ) {
                onCopyIP(displayIP)
            }

            HimalayaIconButton(
                systemImage: isIPRevealed ? "eye.slash" : "eye",
                helpText: isIPRevealed ? l10n.diagMaskIPHelp : l10n.diagRevealIPHelp,
                action: onToggleIPMask
            )
        }
    }
}

// MARK: - Narrow-Viewport Egress Geo Failure Row (< 420pt Deterministic Wrap)

private struct DiagnosticNarrowEgressFailureRow: View {
    let title: String
    let helpText: String
    let result: DiagnosticProbeResult
    let idleContent: LeadingIndicatorIdleContent
    let isIPRevealed: Bool
    let isIPCopyConfirmed: Bool
    let isBusy: Bool
    let isDark: Bool
    let accentColor: Color
    let l10n: L10n
    let onToggleIPMask: @MainActor @Sendable () -> Void
    let onCopyIP: @MainActor @Sendable (String) -> Void
    let onOpenDetails: @MainActor () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                LeadingIndicatorSlot(
                    idleContent: idleContent,
                    isLoading: false,
                    isConfirmed: false,
                    checkmarkSize: 12,
                    checkmarkColor: HimalayaColor.statusGreen(isDark),
                    spinnerTint: accentColor,
                    trailingSpacing: 0
                )

                Text(title)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(HimalayaColor.textPrimary(isDark))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help(helpText)

                Spacer(minLength: 6)

                Text(verbatim: result.summary)
                    .font(.system(size: 12, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(HimalayaColor.statusRed(isDark))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(result.summary)
            }

            HStack(spacing: 8) {
                Spacer(minLength: 0)

                if let rawIP = result.egressIP, !rawIP.isEmpty {
                    let displayIP = isIPRevealed ? rawIP : NetworkDiagnosticsService.maskEgressIP(rawIP)
                    HStack(spacing: 4) {
                        EgressIPCopyButton(
                            displayText: displayIP,
                            helpText: l10n.diagCopyIPHelp,
                            isConfirmed: isIPCopyConfirmed
                        ) {
                            onCopyIP(displayIP)
                        }

                        HimalayaIconButton(
                            systemImage: isIPRevealed ? "eye.slash" : "eye",
                            helpText: isIPRevealed ? l10n.diagMaskIPHelp : l10n.diagRevealIPHelp,
                            action: onToggleIPMask
                        )
                    }
                }

                HimalayaSecondaryButton(l10n.showDetails, isDisabled: isBusy, action: onOpenDetails)
            }
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, minHeight: HimalayaControlHeight.rowMin, alignment: .leading)
    }
}

// MARK: - Inline Egress IP Copy Chip (5-Step Modifier Order + Focus Ring)

private struct EgressIPCopyButton: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let displayText: String
    let helpText: String
    let isConfirmed: Bool
    let action: () -> Void

    @State private var isHovered = false
    @State private var isKeyboardFocused = false
    @FocusState private var isFocused: Bool

    var body: some View {
        let isDark = colorScheme == .dark
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
        let green = HimalayaColor.statusGreen(isDark)

        Button(action: triggerAction) {
            HStack(spacing: 4) {
                Text(verbatim: displayText)
                    .font(.system(size: 12, weight: .regular, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(isHovered ? HimalayaColor.textPrimary(isDark) : HimalayaColor.textSecondary(isDark))
                    .lineLimit(1)

                LeadingIndicatorSlot(
                    idleContent: .symbol(name: "doc.on.doc", size: 11, color: HimalayaColor.textTertiary(isDark)),
                    isLoading: false,
                    isConfirmed: isConfirmed,
                    checkmarkSize: 11,
                    checkmarkColor: green,
                    trailingSpacing: 0
                )
            }
            .padding(.horizontal, 6)
            .frame(height: HimalayaControlHeight.badge)
            .background(isHovered ? HimalayaColor.controlSurfaceHover(isDark) : Color.clear, in: shape)
            .overlay(
                ZStack {
                    shape.strokeBorder(
                        isConfirmed ? green.opacity(0.55) : Color.clear,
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
        .accessibilityLabel(helpText)
        .help(helpText)
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: isHovered)
        .onHover { isHovered = $0 }
        .onChange(of: isFocused) { _, focused in
            isKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
        }
    }

    private func triggerAction() {
        HimalayaHaptics.tap()
        action()
    }
}

// MARK: - Width-Locked 34pt Diagnostics Run / Cancel / Canceling Button

private struct DiagnosticsRunButton: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let runLabel: String
    let cancelLabel: String
    let cancelingLabel: String
    let state: NetworkDiagnosticsMachine.State
    let isRunningRevealed: Bool
    let isDisabled: Bool
    let action: () -> Void

    @State private var isHovered = false
    @State private var isKeyboardFocused = false
    @FocusState private var isFocused: Bool

    var body: some View {
        let isDark = colorScheme == .dark
        let increasedContrast = colorSchemeContrast == .increased
        let shape = RoundedRectangle(cornerRadius: HimalayaRadius.control, style: .continuous)
        let isRunning = state.isRunning
        let isCanceling = state.isCanceling
        let showRunningChrome = isRunning && isRunningRevealed
        let effectiveDisabled = isDisabled || isCanceling
        let effectiveHovered = isHovered && !effectiveDisabled

        let currentLabel: String = if isCanceling {
            cancelingLabel
        } else if showRunningChrome {
            cancelLabel
        } else {
            runLabel
        }

        Button(action: triggerAction) {
            HStack(spacing: 0) {
                // Single 150ms anti-flicker gate inside LeadingIndicatorSlot (directly bound to live state)
                LeadingIndicatorSlot(
                    idleContent: .symbol(
                        name: showRunningChrome ? "xmark" : "waveform.path.ecg",
                        size: 12,
                        color: HimalayaColor.textSecondary(isDark)
                    ),
                    isLoading: isRunning || isCanceling,
                    isConfirmed: false,
                    checkmarkSize: 12,
                    checkmarkColor: HimalayaColor.statusGreen(isDark),
                    trailingSpacing: 6
                )

                ZStack {
                    Text(runLabel)
                        .font(.system(size: 13, weight: .medium))
                        .fixedSize(horizontal: true, vertical: false)
                        .hidden()
                    Text(cancelLabel)
                        .font(.system(size: 13, weight: .medium))
                        .fixedSize(horizontal: true, vertical: false)
                        .hidden()
                    Text(cancelingLabel)
                        .font(.system(size: 13, weight: .medium))
                        .fixedSize(horizontal: true, vertical: false)
                        .hidden()
                    Text(currentLabel)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(HimalayaColor.textPrimary(isDark))
                        .fixedSize(horizontal: true, vertical: false)
                }
            }
            .padding(.horizontal, 12)
            .frame(height: HimalayaControlHeight.standard)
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
            .frame(minHeight: HimalayaHitTarget.minimum)
            .contentShape(Rectangle())
        }
        .buttonStyle(HimalayaPressButtonStyle())
        .focusEffectDisabled()
        .focused($isFocused)
        .disabled(effectiveDisabled)
        .opacity(effectiveDisabled ? HimalayaOpacity.disabled : 1.0)
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: effectiveHovered)
        .onHover { hovering in
            guard !effectiveDisabled else {
                isHovered = false
                return
            }
            isHovered = hovering
        }
        .onChange(of: isFocused) { _, focused in
            isKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
        }
    }

    private func triggerAction() {
        HimalayaHaptics.tap()
        action()
    }
}
