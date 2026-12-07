import HimalayaCore
import HimalayaDesign
import SwiftUI

// MARK: - Root Unified Concentric Leak Security Workbench

/// Tab 03 · Unified Concentric Leak Security Workbench.
/// Reads ONLY `sentinel.leakSecuritySnapshot` (equality-guarded in `ProxySentinelViewModel`) and
/// projects independent `Equatable` sub-snapshots to each tier and ledger row.
internal struct ProxyLeakSentinelCardView: View {
    @Bindable var sentinel: ProxySentinelViewModel
    let l10n: L10n

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var layoutState: LeakSecurityLayoutState = .unmeasured
    @State private var expandedRows: Set<LeakLedgerRowID> = []
    @State private var hasInitializedExpansion = false
    @State private var isDiagnosticsSheetPresented = false
    @State private var clockMinuteEpoch = Int(Date().timeIntervalSince1970 / 60)

    var body: some View {
        let snapshot = sentinel.leakSecuritySnapshot
        let sentinelVM = sentinel
        let currentL10n = l10n
        let layoutTier: LeakSecurityLayoutTier = switch layoutState {
        case .unmeasured: .narrow
        case .measured(let tier): tier
        }

        let sanctuaryData = LeakSanctuaryHeaderData(
            verdict: snapshot.verdict,
            auditPhase: snapshot.auditPhase,
            displayGeneration: snapshot.displayGeneration,
            isAuditRevealed: snapshot.isAuditRevealed,
            showAuditSpinner: snapshot.showAuditSpinner,
            isAuditConfirmed: snapshot.isAuditConfirmed && !snapshot.isAuditBusy,
            isCopyIPConfirmed: snapshot.isCopyIPConfirmed,
            countryCode: snapshot.lastEgress?.countryCode ?? "—",
            locationSummary: snapshot.lastEgress?.locationSummary ?? "",
            displayEgressIPText: snapshot.displayEgressIPText,
            isEgressIPRevealed: snapshot.isEgressIPRevealed,
            canRevealEgressIP: snapshot.canRevealEgressIP,
            lastDriftSummary: snapshot.lastDriftSummary,
            lastCheckedAt: snapshot.lastCheckedAt,
            eventCount: snapshot.events.count,
            layoutTier: layoutTier,
            l10n: currentL10n
        )

        let ledgerData = LeakQuietLedgerData(
            dualPath: LeakDualPathRowData(
                status: snapshot.leakSnapshot.dualPath,
                proxyMaskedIP: snapshot.lastEgress?.maskedIP,
                proxyCountryCode: snapshot.lastEgress?.countryCode,
                directMaskedIP: snapshot.leakSnapshot.directMaskedIP,
                isProbingRevealed: snapshot.isAuditing && snapshot.isAuditRevealed,
                isExpanded: expandedRows.contains(.dualPath),
                layoutTier: layoutTier,
                l10n: currentL10n
            ),
            ipv6: LeakIPv6RowData(
                status: snapshot.leakSnapshot.ipv6,
                isProbingRevealed: snapshot.isAuditing && snapshot.isAuditRevealed,
                isExpanded: expandedRows.contains(.ipv6),
                layoutTier: layoutTier,
                l10n: currentL10n
            ),
            policy: LeakPolicyRowData(
                policy: snapshot.leakSnapshot.policy,
                gates: snapshot.policyGates,
                isExpanded: expandedRows.contains(.policy),
                layoutTier: layoutTier,
                l10n: currentL10n
            ),
            timezone: LeakTimezoneRowData(
                report: snapshot.timezoneReport,
                clockMinuteEpoch: clockMinuteEpoch,
                alertOnTimezoneMismatch: snapshot.alertOnTimezoneMismatch,
                syncStatus: snapshot.timezoneSyncStatus,
                isExpanded: expandedRows.contains(.timezone),
                layoutTier: layoutTier,
                l10n: currentL10n
            ),
            layoutTier: layoutTier
        )

        ConcentricCard {
            VStack(alignment: .leading, spacing: 0) {
                // TIER 1 · Security Posture Hero (Inside Unified ConcentricCard)
                LeakSanctuaryHeaderView(
                    data: sanctuaryData,
                    onRunAudit: { sentinelVM.runActiveLeakAudit() },
                    onCancelAudit: { sentinelVM.cancelActiveLeakAudit() },
                    onCopyIP: { sentinelVM.copyEgressIP(l10n: currentL10n) },
                    onToggleRevealIP: { sentinelVM.toggleEgressIPMask() },
                    onRetryOfflineRecovery: { sentinelVM.retryOfflineProxyRecovery() },
                    onOpenDiagnostics: {
                        isDiagnosticsSheetPresented = true
                    }
                )
                .equatable()

                HimalayaRowDivider()
                    .padding(.top, 2)
                    .padding(.bottom, 6)

                // TIER 2 · Quiet Ledger Inspection Rows (Inside Same Unified ConcentricCard)
                LeakQuietLedgerSectionView(
                    data: ledgerData,
                    onToggleRow: toggleRow,
                    onToggleTimezoneAlert: { enabled in
                        sentinelVM.toggleTimezoneAlert(enabled)
                    }
                )
                .equatable()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            Color.clear.onGeometryChange(for: CGFloat.self) { @Sendable proxy in
                proxy.size.width
            } action: { width in
                layoutState.update(width: Double(width))
            }
        )
        .onAppear {
            refreshClockMinute()
            if !hasInitializedExpansion {
                hasInitializedExpansion = true
                expandedRows = snapshot.verdict.autoExpandRows
            }
        }
        .onChange(of: snapshot.lastCheckedAt) { _, _ in
            refreshClockMinute()
        }
        .onChange(of: snapshot.auditSettledSequence) { _, _ in
            refreshClockMinute()
            let keepTimezoneOpen = expandedRows.contains(.timezone)
            var nextExpanded = snapshot.verdict.autoExpandRows
            if keepTimezoneOpen {
                nextExpanded.insert(.timezone)
            }
            withAnimation(HimalayaMotion.standard(reduceMotion: reduceMotion)) {
                expandedRows = nextExpanded
            }
        }
        .onChange(of: snapshot.verdict.autoExpandRows) { oldValue, newValue in
            let newlyFaulted = newValue.subtracting(oldValue)
            guard !newlyFaulted.isEmpty else { return }
            withAnimation(HimalayaMotion.standard(reduceMotion: reduceMotion)) {
                expandedRows.formUnion(newlyFaulted)
            }
        }
        .sheet(isPresented: $isDiagnosticsSheetPresented) {
            LeakDiagnosticsSheetHostView(
                sentinel: sentinelVM,
                l10n: currentL10n,
                onClose: {
                    isDiagnosticsSheetPresented = false
                }
            )
        }
    }

    private func refreshClockMinute() {
        let minute = Int(Date().timeIntervalSince1970 / 60)
        if clockMinuteEpoch != minute {
            clockMinuteEpoch = minute
        }
    }

    private func toggleRow(_ rowID: LeakLedgerRowID) {
        HimalayaHaptics.snap()
        let willExpand = !expandedRows.contains(rowID)
        if rowID == .timezone && willExpand {
            refreshClockMinute()
        }
        withAnimation(HimalayaMotion.standard(reduceMotion: reduceMotion)) {
            if willExpand {
                expandedRows.insert(rowID)
            } else {
                expandedRows.remove(rowID)
            }
        }
    }
}

// MARK: - Tier 1 · Security Posture Hero (Equatable, Inner Concentric Ambient Wash)

private struct LeakSanctuaryHeaderData: Equatable, Sendable {
    let verdict: LeakPostureVerdict
    let auditPhase: LeakAuditTruthMachine.Phase
    let displayGeneration: UInt64
    let isAuditRevealed: Bool
    let showAuditSpinner: Bool
    let isAuditConfirmed: Bool
    let isCopyIPConfirmed: Bool
    let countryCode: String
    let locationSummary: String
    let displayEgressIPText: String
    let isEgressIPRevealed: Bool
    let canRevealEgressIP: Bool
    let lastDriftSummary: String?
    let lastCheckedAt: Date?
    let eventCount: Int
    let layoutTier: LeakSecurityLayoutTier
    let l10n: L10n

    var isAuditing: Bool {
        if case .auditing = auditPhase { return true }
        return false
    }

    var isCanceling: Bool {
        if case .canceling = auditPhase { return true }
        return false
    }

    var activeAuditGeneration: UInt64 {
        auditPhase.activeGeneration
    }
}

private struct LeakSanctuaryHeaderView: View, Equatable {
    let data: LeakSanctuaryHeaderData
    let onRunAudit: @MainActor @Sendable () -> Void
    let onCancelAudit: @MainActor @Sendable () -> Void
    let onCopyIP: @MainActor @Sendable () -> Void
    let onToggleRevealIP: @MainActor @Sendable () -> Void
    let onRetryOfflineRecovery: @MainActor @Sendable () -> Void
    let onOpenDiagnostics: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.himalayaTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.data == rhs.data
    }

    var body: some View {
        let isDark = colorScheme == .dark
        let visuals = resolvedPostureVisuals(isDark: isDark)
        let isNarrow = data.layoutTier == .narrow
        let isCompactOrNarrow = data.layoutTier != .wide
        let freshnessText = resolvedFreshnessText()
        let offlineChip = SanctuaryOfflineInlineChip(
            label: data.l10n.sentinelOfflineChipLabel,
            retryLabel: data.l10n.sentinelOfflineChipRetry,
            action: onRetryOfflineRecovery
        )

        VStack(alignment: .leading, spacing: 16) {
            // Verdict-First Headline Block
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 8) {
                    HimalayaIcon(visuals.symbol, size: 17)
                        .foregroundStyle(visuals.tint)
                        .accessibilityHidden(true)

                    Text(data.l10n.sentinelSanctuaryKicker)
                        .font(.system(size: 12, weight: .medium))
                        .tracking(0.3)
                        .foregroundStyle(HimalayaColor.textSecondary(isDark))
                        .lineLimit(1)

                    if data.verdict.proxyOffline && !isNarrow {
                        offlineChip
                    }
                }

                if data.verdict.proxyOffline && isNarrow {
                    offlineChip
                }

                Text(data.l10n.sentinelSanctuaryVerdictTitle(data.verdict.kind))
                    .font(.system(size: 24, weight: .semibold))
                    .tracking(-0.6)
                    .foregroundStyle(HimalayaColor.textPrimary(isDark))
                    .fixedSize(horizontal: false, vertical: true)

                HStack(alignment: .center, spacing: 4) {
                    Text(data.l10n.sentinelSanctuaryVerdictSubtitle(data.verdict.kind))
                        .font(.system(size: 13.5))
                        .foregroundStyle(HimalayaColor.textSecondary(isDark))
                        .fixedSize(horizontal: false, vertical: true)

                    HimalayaHelpPopoverTrigger(
                        accessibilityLabel: data.l10n.sentinelSanctuaryHelpAccessibilityLabel,
                        helpText: data.l10n.sentinelSanctuaryHelpTitle,
                        arrowEdge: .bottom
                    ) {
                        SanctuaryFailClosedHelpPopoverContent(
                            title: data.l10n.sentinelSanctuaryHelpTitle,
                            bodyText: data.l10n.sentinelSanctuaryHelpBody
                        )
                    }
                }
            }

            // Borderless Mono Egress Identity Line (0.28 resting actions + 180ms Coyote hover linger)
            SanctuaryEgressIdentityLine(
                countryCode: data.countryCode,
                locationSummary: data.locationSummary,
                displayIP: data.displayEgressIPText,
                isRevealed: data.isEgressIPRevealed,
                canReveal: data.canRevealEgressIP,
                isCopyConfirmed: data.isCopyIPConfirmed,
                isOfflineDimmed: data.verdict.proxyOffline,
                driftSummary: data.lastDriftSummary,
                layoutTier: data.layoutTier,
                l10n: data.l10n,
                onCopyIP: onCopyIP,
                onToggleRevealIP: onToggleRevealIP
            )
            .equatable()

            // Single Primary CTA Anchored on the Left Reading Spine + Quiet Inline Diagnostics Trigger
            sanctuaryActionRow(freshnessText: freshnessText, isDark: isDark)
                .padding(.top, 2)
        }
        .padding(.top, isNarrow ? 10 : 12)
        .padding(.bottom, isNarrow ? 14 : 18)
        .padding(.horizontal, isCompactOrNarrow ? 8 : 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            // Subtle inner posture ambient wash contained cleanly inside the ConcentricCard header
            RoundedRectangle(cornerRadius: HimalayaRadius.cardInner, style: .continuous)
                .fill(
                    RadialGradient(
                        stops: [
                            .init(color: visuals.aura.opacity(isDark ? 0.13 : 0.08), location: 0.0),
                            .init(color: visuals.aura.opacity(isDark ? 0.05 : 0.03), location: 0.48),
                            .init(color: .clear, location: 0.85)
                        ],
                        center: UnitPoint(x: 0.10, y: 0.22),
                        startRadius: 4,
                        endRadius: 220
                    )
                )
                .allowsHitTesting(false)
                .accessibilityHidden(true)
                .animation(HimalayaMotion.standard(reduceMotion: reduceMotion), value: data.verdict.tone)
        }
    }

    @ViewBuilder
    private func sanctuaryActionRow(freshnessText: String, isDark: Bool) -> some View {
        switch data.layoutTier {
        case .wide:
            HStack(alignment: .center, spacing: 14) {
                primaryAuditButton
                freshnessLabel(text: freshnessText, isDark: isDark)
                if data.eventCount > 0 {
                    Spacer(minLength: 8)
                    diagnosticsLinkButton
                }
            }
        case .compact:
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .center, spacing: 12) {
                    primaryAuditButton
                    if data.eventCount > 0 {
                        Spacer(minLength: 8)
                        diagnosticsLinkButton
                    }
                }
                freshnessLabel(text: freshnessText, isDark: isDark)
            }
        case .narrow:
            VStack(alignment: .leading, spacing: 8) {
                primaryAuditButton
                freshnessLabel(text: freshnessText, isDark: isDark)
                if data.eventCount > 0 {
                    diagnosticsLinkButton
                }
            }
        }
    }

    private var diagnosticsLinkButton: some View {
        SanctuaryDiagnosticsLinkButton(
            label: data.l10n.sentinelWhisperViewRecords(count: data.eventCount),
            helpText: data.l10n.sentinelDiagnosticsSheetTitle,
            action: onOpenDiagnostics
        )
    }

    private var primaryAuditButton: some View {
        let isAuditing = data.isAuditing
        let isCanceling = data.isCanceling
        let isAuditRevealed = data.isAuditRevealed
        let runAction = onRunAudit
        let cancelAction = onCancelAudit

        return SanctuaryPrimaryAuditButton(
            idleLabel: data.l10n.sentinelActiveLeakButton,
            cancelLabel: data.l10n.sentinelAuditCancelAction,
            cancelingLabel: data.l10n.sentinelAuditCancelingAction,
            confirmedLabel: data.l10n.sentinelLeakAuditCompletedShort,
            helpText: data.l10n.sentinelActiveLeakHelp,
            isAuditing: isAuditing,
            isCanceling: isCanceling,
            isAuditRevealed: isAuditRevealed,
            showAuditSpinner: data.showAuditSpinner,
            isConfirmed: data.isAuditConfirmed,
            onTrigger: {
                if isAuditing && isAuditRevealed {
                    cancelAction()
                } else if !isAuditing && !isCanceling {
                    runAction()
                }
            }
        )
    }

    private func freshnessLabel(text: String, isDark: Bool) -> some View {
        Text(verbatim: text)
            .font(.system(size: 12, design: .monospaced))
            .monospacedDigit()
            .foregroundStyle(HimalayaColor.textTertiary(isDark))
            .lineLimit(1)
            .truncationMode(.tail)
    }

    private func resolvedFreshnessText() -> String {
        if data.isAuditing && data.isAuditRevealed {
            return data.l10n.sentinelAuditProbingGen(generation: data.activeAuditGeneration)
        }
        if let checkedAt = data.lastCheckedAt {
            let formatted = ProxyHubViewModel.formatProbeTimestamp(checkedAt)
            return data.l10n.sentinelAuditFreshness(timeText: formatted, generation: data.displayGeneration)
        }
        return data.l10n.sentinelAuditNeverChecked
    }

    private func resolvedPostureVisuals(isDark: Bool) -> (aura: Color, symbol: String, tint: Color) {
        switch data.verdict.tone {
        case .neutral:
            return (theme.accent, "shield", HimalayaColor.textSecondary(isDark))
        case .green:
            let green = HimalayaColor.statusGreen(isDark)
            return (green, "checkmark.shield", green)
        case .amber:
            let amber = HimalayaColor.statusAmber(isDark)
            return (amber, "exclamationmark.shield", amber)
        case .red:
            let red = HimalayaColor.statusRed(isDark)
            return (red, "exclamationmark.shield", red)
        }
    }
}

private struct SanctuaryFailClosedHelpPopoverContent: View {
    let title: String
    let bodyText: String

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let isDark = colorScheme == .dark
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(HimalayaColor.textPrimary(isDark))
            LeakEvidenceText(text: bodyText, color: HimalayaColor.textSecondary(isDark))
        }
        .padding(14)
        .frame(width: 284, alignment: .leading)
    }
}

private struct SanctuaryOfflineInlineChip: View {
    let label: String
    let retryLabel: String
    let action: @MainActor @Sendable () -> Void

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let isDark = colorScheme == .dark
        let amber = HimalayaColor.statusAmber(isDark)
        let label = label
        let retryLabel = retryLabel

        HimalayaInteractiveButton(
            shape: Capsule(style: .circular),
            visualHeight: 24,
            minHitHeight: HimalayaHitTarget.minimum,
            horizontalPadding: 9,
            alignment: .center,
            background: { hovered in
                amber.opacity(hovered ? (isDark ? 0.20 : 0.16) : (isDark ? 0.14 : 0.10))
            },
            action: action
        ) { _ in
            HStack(spacing: 5) {
                Text(label)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(amber)
                    .lineLimit(1)
                Text(retryLabel)
                    .font(.system(size: 11.5, weight: .semibold))
                    .underline()
                    .foregroundStyle(amber)
                    .lineLimit(1)
            }
        }
        .help("\(label) · \(retryLabel)")
        .accessibilityLabel("\(label) \(retryLabel)")
    }
}

// MARK: - Borderless Egress Identity Line (0.28 Resting Scent + 180ms Coyote Linger)

private struct SanctuaryEgressIdentityLine: View, Equatable {
    let countryCode: String
    let locationSummary: String
    let displayIP: String
    let isRevealed: Bool
    let canReveal: Bool
    let isCopyConfirmed: Bool
    let isOfflineDimmed: Bool
    let driftSummary: String?
    let layoutTier: LeakSecurityLayoutTier
    let l10n: L10n
    let onCopyIP: @MainActor @Sendable () -> Void
    let onToggleRevealIP: @MainActor @Sendable () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var isHoverEngaged = false
    @State private var focusedActionID: String?
    @State private var hoverLingerTask: Task<Void, Never>?
    @State private var hoverGeneration: UInt64 = 0

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.countryCode == rhs.countryCode
            && lhs.locationSummary == rhs.locationSummary
            && lhs.displayIP == rhs.displayIP
            && lhs.isRevealed == rhs.isRevealed
            && lhs.canReveal == rhs.canReveal
            && lhs.isCopyConfirmed == rhs.isCopyConfirmed
            && lhs.isOfflineDimmed == rhs.isOfflineDimmed
            && lhs.driftSummary == rhs.driftSummary
            && lhs.layoutTier == rhs.layoutTier
            && lhs.l10n == rhs.l10n
    }

    var body: some View {
        let isDark = colorScheme == .dark
        let shouldWrap = layoutTier != .wide
        let hasValidIP = !displayIP.isEmpty && displayIP != "—"
        let actionsOpacity: Double = (isHoverEngaged || focusedActionID != nil || isCopyConfirmed) ? 1.0 : 0.28

        let locationBlock = HStack(spacing: 8) {
            Text(verbatim: countryCode)
                .font(.system(size: 12.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(HimalayaColor.textPrimary(isDark))
                .lineLimit(1)

            if !locationSummary.isEmpty {
                Text(verbatim: locationSummary)
                    .font(.system(size: 12.5))
                    .foregroundStyle(HimalayaColor.textSecondary(isDark))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

            if let drift = driftSummary, !drift.isEmpty {
                Text(verbatim: "· \(drift)")
                    .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(HimalayaColor.statusAmber(isDark))
                    .lineLimit(1)
            }
        }

        let ipCluster = HStack(spacing: 6) {
            Text(verbatim: displayIP)
                .font(.system(size: 12.5, weight: .medium, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(HimalayaColor.textPrimary(isDark))
                .opacity(isOfflineDimmed ? 0.60 : 1.0)
                .lineLimit(1)

            if hasValidIP {
                HStack(spacing: 2) {
                    SanctuaryGhostIconButton(
                        systemImage: "doc.on.doc",
                        helpText: l10n.sentinelEgressCopyIPHelp,
                        accessibilityLabelText: l10n.sentinelEgressCopyIPHelp,
                        isConfirmed: isCopyConfirmed,
                        onFocusChanged: { focused in
                            handleChildFocusChanged(id: "copy", focused: focused)
                        },
                        action: onCopyIP
                    )

                    if canReveal {
                        let revealHelp = isRevealed
                            ? l10n.sentinelEgressHideIPHelp
                            : l10n.sentinelEgressRevealIPHelp
                        SanctuaryGhostIconButton(
                            systemImage: isRevealed ? "eye.slash" : "eye",
                            helpText: revealHelp,
                            accessibilityLabelText: revealHelp,
                            isConfirmed: false,
                            onFocusChanged: { focused in
                                handleChildFocusChanged(id: "reveal", focused: focused)
                            },
                            action: onToggleRevealIP
                        )
                    }
                }
                .opacity(actionsOpacity)
                .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: actionsOpacity)
            }
        }
        .onHover(perform: handleClusterHover)
        .onDisappear {
            hoverLingerTask?.cancel()
            hoverLingerTask = nil
            isHoverEngaged = false
            focusedActionID = nil
        }

        if shouldWrap {
            VStack(alignment: .leading, spacing: 6) {
                locationBlock
                ipCluster
            }
        } else {
            HStack(alignment: .center, spacing: 18) {
                locationBlock
                ipCluster
                    .layoutPriority(1)
            }
        }
    }

    private func handleClusterHover(_ hovering: Bool) {
        hoverGeneration &+= 1
        let gen = hoverGeneration
        hoverLingerTask?.cancel()
        hoverLingerTask = nil

        if hovering {
            isHoverEngaged = true
        } else {
            hoverLingerTask = Task { @MainActor in
                do {
                    try await Task.sleep(for: .milliseconds(180))
                } catch {
                    return
                }
                guard !Task.isCancelled, hoverGeneration == gen else { return }
                isHoverEngaged = false
            }
        }
    }

    private func handleChildFocusChanged(id: String, focused: Bool) {
        if focused {
            focusedActionID = id
        } else if focusedActionID == id {
            focusedActionID = nil
        }
    }
}

private struct SanctuaryGhostIconButton: View {
    let systemImage: String
    let helpText: String
    let accessibilityLabelText: String
    let isConfirmed: Bool
    let onFocusChanged: @MainActor @Sendable (Bool) -> Void
    let action: @MainActor @Sendable () -> Void

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let isDark = colorScheme == .dark
        let green = HimalayaColor.statusGreen(isDark)
        let systemImage = systemImage
        let isConfirmed = isConfirmed

        HimalayaInteractiveButton(
            shape: RoundedRectangle(cornerRadius: 6, style: .continuous),
            alignment: .center,
            background: { hovered in
                hovered ? HimalayaColor.hoverNeutral(isDark) : Color.clear
            },
            onFocusChanged: onFocusChanged,
            action: action
        ) { _ in
            LeadingIndicatorSlot(
                idleContent: .symbol(
                    name: systemImage,
                    size: 12,
                    color: HimalayaColor.textPrimary(isDark)
                ),
                isLoading: false,
                isConfirmed: isConfirmed,
                checkmarkSize: 12,
                checkmarkColor: green,
                trailingSpacing: 0
            )
            .frame(width: 28, height: 28)
        }
        .help(helpText)
        .accessibilityLabel(accessibilityLabelText)
    }
}

// MARK: - Sanctuary Single Primary CTA (Single 150ms VM Gate, 900ms Non-Blocking Hitstop)

private struct SanctuaryPrimaryAuditButton: View {
    let idleLabel: String
    let cancelLabel: String
    let cancelingLabel: String
    let confirmedLabel: String
    let helpText: String
    let isAuditing: Bool
    let isCanceling: Bool
    let isAuditRevealed: Bool
    let showAuditSpinner: Bool
    let isConfirmed: Bool
    let onTrigger: @MainActor @Sendable () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.himalayaTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let isDark = colorScheme == .dark
        let increasedContrast = colorSchemeContrast == .increased
        let red = HimalayaColor.statusRed(isDark)
        let green = HimalayaColor.statusGreen(isDark)
        let accent = theme.accent
        let accentForeground = theme.accentForeground

        let showingCancel = isAuditing && isAuditRevealed && !isCanceling
        let isWaitingReveal = isAuditing && !isAuditRevealed && !isCanceling
        let showingConfirmed = isConfirmed && !isAuditing && !isCanceling
        let isCancelingState = isCanceling
        let showSpinner = showAuditSpinner
        let trigger = onTrigger
        let effectiveHelpText = showingCancel ? cancelLabel : (isCanceling ? cancelingLabel : helpText)

        let activeLabel: String = if isCanceling {
            cancelingLabel
        } else if showingCancel {
            cancelLabel
        } else if showingConfirmed {
            confirmedLabel
        } else {
            idleLabel
        }
        let candidates = [idleLabel, cancelLabel, cancelingLabel, confirmedLabel]

        let fgColor: Color = if isCanceling {
            HimalayaColor.textSecondary(isDark)
        } else if showingCancel || showingConfirmed {
            Color.white
        } else {
            accentForeground
        }

        let strokeColor: Color = if isCanceling {
            HimalayaColor.borderControl(isDark, increasedContrast: increasedContrast)
        } else {
            Color.white.opacity(isDark ? 0.14 : 0.22)
        }

        HimalayaInteractiveButton(
            shape: RoundedRectangle(cornerRadius: 10, style: .continuous),
            visualHeight: 36,
            minHitHeight: HimalayaHitTarget.minimum,
            horizontalPadding: 16,
            alignment: .center,
            haptic: .none,
            isDisabled: isCancelingState,
            isSolidSurface: !isCancelingState,
            background: { hovered in
                if isCancelingState {
                    return HimalayaColor.controlSurface(isDark)
                } else if showingCancel {
                    return red.opacity(hovered ? 0.90 : 1.0)
                } else if showingConfirmed {
                    return green.opacity(hovered ? 0.92 : 1.0)
                } else {
                    return accent.opacity(hovered ? 0.90 : 1.0)
                }
            },
            border: { _ in strokeColor },
            action: {
                guard !isWaitingReveal else { return }
                HimalayaHaptics.tap()
                trigger()
            }
        ) { _ in
            HStack(spacing: 0) {
                // Single 150ms VM gate: render immediate spinner once VM gate opens,
                // never stacking LeadingIndicatorSlot's internal 150ms sleep.
                if showSpinner {
                    ProgressView()
                        .controlSize(.small)
                        .scaleEffect(0.76)
                        .tint(fgColor)
                        .frame(width: LeadingIndicatorSlot.slotSize, height: LeadingIndicatorSlot.slotSize)
                        .padding(.trailing, 7)
                } else {
                    LeadingIndicatorSlot(
                        idleContent: .symbol(name: "shield.lefthalf.filled", size: 12.5, color: fgColor),
                        isLoading: false,
                        isConfirmed: showingConfirmed,
                        checkmarkSize: 12.5,
                        checkmarkColor: Color.white,
                        spinnerTint: fgColor,
                        trailingSpacing: 7
                    )
                }

                LeakZeroShiftLabel(
                    candidates: candidates,
                    active: activeLabel,
                    font: .system(size: 13, weight: .semibold),
                    foreground: fgColor
                )
            }
        }
        .help(effectiveHelpText)
        .accessibilityLabel(activeLabel)
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: showingCancel)
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: isCanceling)
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: showingConfirmed)
    }
}

private struct SanctuaryDiagnosticsLinkButton: View {
    let label: String
    let helpText: String
    let action: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var isHovered = false
    @State private var isKeyboardFocused = false
    @FocusState private var isFocused: Bool

    var body: some View {
        let isDark = colorScheme == .dark
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)

        Button {
            HimalayaHaptics.tap()
            action()
        } label: {
            HStack(spacing: 5) {
                HimalayaIcon("list.bullet.rectangle.portrait", size: 11.5)
                    .foregroundStyle(isHovered ? HimalayaColor.textPrimary(isDark) : HimalayaColor.textTertiary(isDark))
                    .accessibilityHidden(true)

                Text(label)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(isHovered ? HimalayaColor.textPrimary(isDark) : HimalayaColor.textSecondary(isDark))
                    .lineLimit(1)

                HimalayaIcon("chevron.right", size: 9.5)
                    .foregroundStyle(HimalayaColor.textTertiary(isDark))
                    .accessibilityHidden(true)
            }
            .fixedSize(horizontal: true, vertical: false)
            .padding(.horizontal, 9)
            .frame(height: 28)
            .background(isHovered ? HimalayaColor.hoverNeutral(isDark) : Color.clear, in: shape)
            .overlay(HimalayaFocusRing(shape: shape, isVisible: isKeyboardFocused))
            .frame(minHeight: HimalayaHitTarget.minimum)
            .contentShape(Rectangle())
        }
        .buttonStyle(HimalayaPressButtonStyle())
        .focusEffectDisabled()
        .focused($isFocused)
        .help(helpText)
        .accessibilityLabel(label)
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: isHovered)
        .onHover { isHovered = $0 }
        .onChange(of: isFocused) { _, focused in
            isKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
        }
    }
}

// MARK: - Tier 2 · Quiet Ledger Inspection Rows (Inside Unified ConcentricCard)

private struct LeakQuietLedgerData: Equatable, Sendable {
    let dualPath: LeakDualPathRowData
    let ipv6: LeakIPv6RowData
    let policy: LeakPolicyRowData
    let timezone: LeakTimezoneRowData
    let layoutTier: LeakSecurityLayoutTier
}

private struct LeakQuietLedgerSectionView: View, Equatable {
    let data: LeakQuietLedgerData
    let onToggleRow: (LeakLedgerRowID) -> Void
    let onToggleTimezoneAlert: (Bool) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.data == rhs.data
    }

    var body: some View {
        let isDark = colorScheme == .dark
        let increasedContrast = colorSchemeContrast == .increased
        let isCompactOrNarrow = data.layoutTier != .wide

        VStack(alignment: .leading, spacing: 0) {
            LeakDualPathLedgerRow(data: data.dualPath) {
                onToggleRow(.dualPath)
            }
            .equatable()

            insetLedgerDivider(isDark: isDark, increasedContrast: increasedContrast, isCompactOrNarrow: isCompactOrNarrow)

            LeakIPv6LedgerRow(data: data.ipv6) {
                onToggleRow(.ipv6)
            }
            .equatable()

            insetLedgerDivider(isDark: isDark, increasedContrast: increasedContrast, isCompactOrNarrow: isCompactOrNarrow)

            LeakPolicyLedgerRow(data: data.policy) {
                onToggleRow(.policy)
            }
            .equatable()

            insetLedgerDivider(isDark: isDark, increasedContrast: increasedContrast, isCompactOrNarrow: isCompactOrNarrow)

            LeakTimezoneLedgerRow(
                data: data.timezone,
                onToggleExpand: { onToggleRow(.timezone) },
                onToggleAlert: onToggleTimezoneAlert
            )
            .equatable()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func insetLedgerDivider(isDark: Bool, increasedContrast: Bool, isCompactOrNarrow: Bool) -> some View {
        Rectangle()
            .fill(HimalayaColor.borderSubtle(isDark, increasedContrast: increasedContrast))
            .frame(height: 1)
            .padding(.leading, isCompactOrNarrow ? 38 : 40)
            .padding(.trailing, isCompactOrNarrow ? 8 : 10)
    }
}

// MARK: - Quiet Ledger Row Indicators & Shared Spacious Shell

private enum QuietLedgerIndicator: Equatable, Sendable {
    case spinner
    case hollowRing
    case solidDot(Color)
}

private struct LeakLedgerRowShell<EvidenceContent: View>: View {
    let title: String
    let readout: String
    let readoutColor: Color
    let readoutMonospaced: Bool
    let indicator: QuietLedgerIndicator
    let isExpanded: Bool
    let layoutTier: LeakSecurityLayoutTier
    let expandHelpText: String
    let onToggle: () -> Void
    private let evidence: EvidenceContent

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var isHovered = false
    @State private var isKeyboardFocused = false
    @FocusState private var isFocused: Bool

    init(
        title: String,
        readout: String,
        readoutColor: Color,
        readoutMonospaced: Bool = true,
        indicator: QuietLedgerIndicator,
        isExpanded: Bool,
        layoutTier: LeakSecurityLayoutTier,
        expandHelpText: String,
        onToggle: @escaping () -> Void,
        @ViewBuilder evidence: () -> EvidenceContent
    ) {
        self.title = title
        self.readout = readout
        self.readoutColor = readoutColor
        self.readoutMonospaced = readoutMonospaced
        self.indicator = indicator
        self.isExpanded = isExpanded
        self.layoutTier = layoutTier
        self.expandHelpText = expandHelpText
        self.onToggle = onToggle
        self.evidence = evidence()
    }

    var body: some View {
        let isDark = colorScheme == .dark
        let isNarrow = layoutTier == .narrow
        let isCompactOrNarrow = layoutTier != .wide
        let rowShape = RoundedRectangle(cornerRadius: HimalayaRadius.cardInner, style: .continuous)

        VStack(alignment: .leading, spacing: 0) {
            Button(action: onToggle) {
                rowHeaderContent(isNarrow: isNarrow, isDark: isDark)
                    .padding(.horizontal, isCompactOrNarrow ? 8 : 10)
                    .padding(.vertical, isCompactOrNarrow ? 12 : 14)
                    .frame(maxWidth: .infinity, minHeight: isCompactOrNarrow ? 48 : 52, alignment: .leading)
                    .background(isHovered ? HimalayaColor.hoverNeutral(isDark) : Color.clear, in: rowShape)
                    .overlay(HimalayaFocusRing(shape: rowShape, isVisible: isKeyboardFocused))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .focused($isFocused)
            .accessibilityLabel("\(title), \(readout)")
            .accessibilityHint(expandHelpText)
            .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: isHovered)
            .onHover { isHovered = $0 }
            .onChange(of: isFocused) { _, focused in
                isKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
            }

            if isExpanded {
                VStack(alignment: .leading, spacing: 0) {
                    evidence
                }
                .padding(.leading, isCompactOrNarrow ? 38 : 40)
                .padding(.trailing, isCompactOrNarrow ? 8 : 12)
                .padding(.top, 2)
                .padding(.bottom, isCompactOrNarrow ? 14 : 16)
                .frame(maxWidth: .infinity, alignment: .leading)
                .transition(.opacity)
            }
        }
    }

    @ViewBuilder
    private func rowHeaderContent(isNarrow: Bool, isDark: Bool) -> some View {
        if isNarrow {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 16) {
                    indicatorView(isDark: isDark)
                    titleText(isDark: isDark)
                    Spacer(minLength: 8)
                }
                HStack(spacing: 10) {
                    readoutText
                    Spacer(minLength: 8)
                    chevronView(isDark: isDark)
                }
                .padding(.leading, 30)
            }
        } else {
            HStack(spacing: 16) {
                HStack(spacing: 16) {
                    indicatorView(isDark: isDark)
                    titleText(isDark: isDark)
                }
                .layoutPriority(1)

                Spacer(minLength: 12)

                HStack(spacing: 12) {
                    readoutText
                    chevronView(isDark: isDark)
                }
            }
        }
    }

    private func titleText(isDark: Bool) -> some View {
        Text(title)
            .font(.system(size: 13.5, weight: .medium))
            .foregroundStyle(HimalayaColor.textPrimary(isDark))
            .lineLimit(1)
            .truncationMode(.tail)
    }

    private var readoutText: some View {
        Text(verbatim: readout)
            .font(readoutMonospaced ? .system(size: 12, design: .monospaced) : .system(size: 12))
            .monospacedDigit()
            .foregroundStyle(readoutColor)
            .lineLimit(1)
            .truncationMode(.middle)
    }

    private func chevronView(isDark: Bool) -> some View {
        HimalayaIcon("chevron.right", size: 11)
            .foregroundStyle(HimalayaColor.textSecondary(isDark))
            .opacity((isHovered || isExpanded) ? 0.85 : 0.42)
            .rotationEffect(.degrees(isExpanded ? 90 : 0))
            .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: isExpanded)
            .accessibilityHidden(true)
    }

    private func indicatorView(isDark: Bool) -> some View {
        ZStack {
            switch indicator {
            case .spinner:
                ProgressView()
                    .controlSize(.small)
                    .scaleEffect(0.72)
            case .hollowRing:
                Circle()
                    .strokeBorder(HimalayaColor.textTertiary(isDark).opacity(0.85), lineWidth: 1.75)
                    .frame(width: 10, height: 10)
            case .solidDot(let color):
                Circle()
                    .fill(color)
                    .frame(width: 8, height: 8)
            }
        }
        .frame(width: LeadingIndicatorSlot.slotSize, height: LeadingIndicatorSlot.slotSize)
        .accessibilityHidden(true)
    }
}

// MARK: - Row 1 · Dual-Path IP Isolation

private struct LeakDualPathRowData: Equatable, Sendable {
    let status: DualPathLeakStatus
    let proxyMaskedIP: String?
    let proxyCountryCode: String?
    let directMaskedIP: String?
    let isProbingRevealed: Bool
    let isExpanded: Bool
    let layoutTier: LeakSecurityLayoutTier
    let l10n: L10n
}

private struct LeakDualPathLedgerRow: View, Equatable {
    let data: LeakDualPathRowData
    let onToggle: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.data == rhs.data
    }

    var body: some View {
        let isDark = colorScheme == .dark
        let (indicator, readoutColor): (QuietLedgerIndicator, Color) = if data.isProbingRevealed {
            (.spinner, HimalayaColor.textSecondary(isDark))
        } else {
            switch data.status {
            case .untested, .gatewayManaged:
                (.hollowRing, HimalayaColor.textSecondary(isDark))
            case .isolated:
                (.solidDot(HimalayaColor.statusGreen(isDark)), HimalayaColor.textPrimary(isDark))
            case .leaked:
                (.solidDot(HimalayaColor.statusRed(isDark)), HimalayaColor.statusRed(isDark))
            case .inconclusive:
                (.solidDot(HimalayaColor.statusAmber(isDark)), HimalayaColor.statusAmber(isDark))
            }
        }

        let readout = data.isProbingRevealed
            ? data.l10n.sentinelLeakRowProbing
            : data.l10n.sentinelLeakDualPathReadout(data.status)

        let proxyDisplay: String = if let ip = data.proxyMaskedIP, !ip.isEmpty {
            if let cc = data.proxyCountryCode, !cc.isEmpty { "\(ip) (\(cc))" } else { ip }
        } else {
            "—"
        }

        let directDisplay: String = switch data.status {
        case .isolated(_, let directCC):
            if let directIP = data.directMaskedIP, !directIP.isEmpty {
                directCC.map { "\(directIP) (\($0))" } ?? directIP
            } else {
                data.l10n.sentinelLeakDualPathEvidenceNotAcquired
            }
        case .leaked(let shared):
            "\(shared) (\(data.l10n.sentinelLeakDualPathEvidenceSameAsProxy))"
        case .untested, .gatewayManaged, .inconclusive:
            (data.directMaskedIP?.isEmpty == false)
                ? data.directMaskedIP!
                : data.l10n.sentinelLeakDualPathEvidenceNotAcquired
        }

        LeakLedgerRowShell(
            title: data.l10n.sentinelLeakRowDualPathTitle,
            readout: readout,
            readoutColor: readoutColor,
            readoutMonospaced: true,
            indicator: indicator,
            isExpanded: data.isExpanded,
            layoutTier: data.layoutTier,
            expandHelpText: data.isExpanded ? data.l10n.hideDetails : data.l10n.showDetails,
            onToggle: onToggle
        ) {
            VStack(alignment: .leading, spacing: 12) {
                AdaptiveEvidenceTwoColumn(isNarrow: data.layoutTier == .narrow) {
                    evidenceColumn(label: data.l10n.sentinelLeakEvidenceProxyIP, value: proxyDisplay, isDark: isDark)
                } trailing: {
                    evidenceColumn(label: data.l10n.sentinelLeakEvidenceDirectIP, value: directDisplay, isDark: isDark)
                }

                if case .leaked = data.status {
                    LeakEvidenceText(
                        text: "\(data.l10n.sentinelLeakEvidenceRemediation): \(data.l10n.sentinelLeakDualPathRemediation)",
                        color: HimalayaColor.statusRed(isDark)
                    )
                } else if case .inconclusive(let reason) = data.status, !reason.isEmpty {
                    LeakEvidenceText(
                        text: reason,
                        verbatim: true,
                        color: HimalayaColor.textSecondary(isDark),
                        monospaced: true,
                        size: 11.5
                    )
                }
            }
        }
    }

    private func evidenceColumn(label: String, value: String, isDark: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label)
                .font(.system(size: 11.5))
                .foregroundStyle(HimalayaColor.textSecondary(isDark))
            Text(verbatim: value)
                .font(.system(size: 12, weight: .medium, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(HimalayaColor.textPrimary(isDark))
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Row 2 · IPv6 Bypass Guard (Zero Duplicate Inline CTA)

private struct LeakIPv6RowData: Equatable, Sendable {
    let status: IPv6LeakStatus
    let isProbingRevealed: Bool
    let isExpanded: Bool
    let layoutTier: LeakSecurityLayoutTier
    let l10n: L10n
}

private struct LeakIPv6LedgerRow: View, Equatable {
    let data: LeakIPv6RowData
    let onToggle: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.data == rhs.data
    }

    var body: some View {
        let isDark = colorScheme == .dark
        let (indicator, readoutColor): (QuietLedgerIndicator, Color) = if data.isProbingRevealed {
            (.spinner, HimalayaColor.textSecondary(isDark))
        } else {
            switch data.status {
            case .untested, .passiveNoLocalIPv6:
                (.hollowRing, HimalayaColor.textSecondary(isDark))
            case .verifiedClean:
                (.solidDot(HimalayaColor.statusGreen(isDark)), HimalayaColor.statusGreen(isDark))
            case .localInterfaceExposed, .inconclusive:
                (.solidDot(HimalayaColor.statusAmber(isDark)), HimalayaColor.statusAmber(isDark))
            case .leaked:
                (.solidDot(HimalayaColor.statusRed(isDark)), HimalayaColor.statusRed(isDark))
            case .unavailable:
                (.solidDot(HimalayaColor.textTertiary(isDark)), HimalayaColor.textSecondary(isDark))
            }
        }

        let readout = data.isProbingRevealed
            ? data.l10n.sentinelLeakRowProbing
            : data.l10n.sentinelLeakIPv6Readout(data.status)
        let isMonoReadout: Bool = if case .leaked = data.status { true } else { false }
        let secondary = HimalayaColor.textSecondary(isDark)

        LeakLedgerRowShell(
            title: data.l10n.sentinelLeakRowIPv6Title,
            readout: readout,
            readoutColor: readoutColor,
            readoutMonospaced: isMonoReadout,
            indicator: indicator,
            isExpanded: data.isExpanded,
            layoutTier: data.layoutTier,
            expandHelpText: data.isExpanded ? data.l10n.hideDetails : data.l10n.showDetails,
            onToggle: onToggle
        ) {
            VStack(alignment: .leading, spacing: 8) {
                switch data.status {
                case .passiveNoLocalIPv6, .untested:
                    LeakEvidenceText(text: data.l10n.sentinelLeakIPv6PassiveEvidence, color: secondary)

                case .verifiedClean:
                    LeakEvidenceText(text: data.l10n.sentinelIPv6CleanDetail, color: secondary)

                case .localInterfaceExposed:
                    LeakEvidenceText(text: data.l10n.sentinelIPv6LocalExposedDetail, color: secondary)
                    LeakEvidenceText(
                        text: "\(data.l10n.sentinelLeakEvidenceRemediation): \(data.l10n.sentinelLeakIPv6Remediation)",
                        color: HimalayaColor.statusAmber(isDark)
                    )

                case .leaked(let maskedV6):
                    LeakEvidenceText(
                        text: "\(data.l10n.sentinelLeakIPv6EscapedPrefix) \(maskedV6)",
                        verbatim: true,
                        color: HimalayaColor.statusRed(isDark),
                        monospaced: true,
                        weight: .semibold
                    )
                    LeakEvidenceText(
                        text: "\(data.l10n.sentinelLeakEvidenceRemediation): \(data.l10n.sentinelLeakIPv6Remediation)",
                        color: secondary
                    )

                case .inconclusive(let reason):
                    LeakEvidenceText(
                        text: reason.isEmpty ? data.l10n.sentinelLeakInconclusiveNote : reason,
                        verbatim: true,
                        color: secondary,
                        monospaced: true,
                        size: 11.5
                    )

                case .unavailable:
                    LeakEvidenceText(text: data.l10n.sentinelIPv6UnavailableDetail, color: secondary)
                }
            }
        }
    }
}

// MARK: - Row 3 · DNS / QUIC / WebRTC Policy Gates

private struct LeakPolicyRowData: Equatable, Sendable {
    let policy: ProxyPolicyCheckSnapshot?
    let gates: [LeakPolicyGateItem]
    let isExpanded: Bool
    let layoutTier: LeakSecurityLayoutTier
    let l10n: L10n
}

private struct LeakPolicyLedgerRow: View, Equatable {
    let data: LeakPolicyRowData
    let onToggle: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.data == rhs.data
    }

    var body: some View {
        let isDark = colorScheme == .dark
        let isAllPassed = data.policy?.isAllPassed ?? false
        let hasIssues = (data.policy != nil) && !isAllPassed
        let (indicator, readoutColor): (QuietLedgerIndicator, Color) = if data.policy == nil {
            (.hollowRing, HimalayaColor.textSecondary(isDark))
        } else if isAllPassed {
            (.solidDot(HimalayaColor.statusGreen(isDark)), HimalayaColor.textPrimary(isDark))
        } else {
            (.solidDot(HimalayaColor.statusAmber(isDark)), HimalayaColor.statusAmber(isDark))
        }
        let gates = data.gates

        LeakLedgerRowShell(
            title: data.l10n.sentinelLeakRowPolicyTitle,
            readout: data.l10n.sentinelLeakPolicyReadout(data.policy),
            readoutColor: readoutColor,
            readoutMonospaced: true,
            indicator: indicator,
            isExpanded: data.isExpanded,
            layoutTier: data.layoutTier,
            expandHelpText: data.isExpanded ? data.l10n.hideDetails : data.l10n.showDetails,
            onToggle: onToggle
        ) {
            VStack(alignment: .leading, spacing: 12) {
                if !gates.isEmpty {
                    HimalayaFlowLayout(horizontalSpacing: 18, verticalSpacing: 8) {
                        ForEach(gates) { @Sendable gate in
                            LeakPolicyGateInlineItemView(gate: gate, isDark: isDark)
                        }
                    }
                } else {
                    LeakEvidenceText(
                        text: data.l10n.sentinelLeakPolicyPendingEvidence,
                        color: HimalayaColor.textSecondary(isDark)
                    )
                }

                if hasIssues {
                    LeakEvidenceText(
                        text: "\(data.l10n.sentinelLeakEvidenceRemediation): \(data.l10n.sentinelLeakPolicyRemediation)",
                        color: HimalayaColor.statusAmber(isDark)
                    )
                }
            }
        }
    }
}

private struct LeakPolicyGateInlineItemView: View {
    let gate: LeakPolicyGateItem
    let isDark: Bool

    nonisolated init(gate: LeakPolicyGateItem, isDark: Bool) {
        self.gate = gate
        self.isDark = isDark
    }

    var body: some View {
        let markColor = gate.passed ? HimalayaColor.statusGreen(isDark) : HimalayaColor.statusRed(isDark)
        let labelColor = gate.passed ? HimalayaColor.textPrimary(isDark) : HimalayaColor.statusRed(isDark)

        HStack(spacing: 5) {
            Text(verbatim: gate.passed ? "✓" : "✕")
                .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(markColor)
            Text(verbatim: gate.label)
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(labelColor)
        }
        .fixedSize(horizontal: true, vertical: false)
    }
}

// MARK: - Row 4 · Timezone Fingerprint Alignment (16pt Calm Clocks + Optimistic Toggle)

private struct LeakTimezoneRowData: Equatable, Sendable {
    let report: TimezoneAlignmentReport
    let clockMinuteEpoch: Int
    let alertOnTimezoneMismatch: Bool
    let syncStatus: LeakTimezoneAlertOptimisticMachine.SyncStatus
    let isExpanded: Bool
    let layoutTier: LeakSecurityLayoutTier
    let l10n: L10n
}

private struct LeakTimezoneLedgerRow: View, Equatable {
    let data: LeakTimezoneRowData
    let onToggleExpand: () -> Void
    let onToggleAlert: (Bool) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    @State private var localAlertToggle = false

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.data == rhs.data
    }

    var body: some View {
        let isDark = colorScheme == .dark
        let increasedContrast = colorSchemeContrast == .increased
        let status = data.report.status
        let clockDate = Date(timeIntervalSince1970: TimeInterval(data.clockMinuteEpoch * 60))
        let localClock = TimezoneAlignmentReport.formatClockTime(
            offsetSeconds: data.report.localOffsetSeconds,
            at: clockDate
        )
        let localUTC = TimezoneAlignmentReport.formatUTCOffset(data.report.localOffsetSeconds)
        let egressClock = data.report.egressOffsetSeconds.map {
            TimezoneAlignmentReport.formatClockTime(offsetSeconds: $0, at: clockDate)
        } ?? "—"
        let egressUTC = data.report.egressOffsetSeconds.map {
            TimezoneAlignmentReport.formatUTCOffset($0)
        } ?? "—"

        let (indicator, readoutColor): (QuietLedgerIndicator, Color) = switch status {
        case .untested:
            (.hollowRing, HimalayaColor.textSecondary(isDark))
        case .unavailable:
            (.solidDot(HimalayaColor.textTertiary(isDark)), HimalayaColor.textSecondary(isDark))
        case .aligned:
            (.solidDot(HimalayaColor.statusGreen(isDark)), HimalayaColor.textSecondary(isDark))
        case .mismatched:
            data.alertOnTimezoneMismatch
                ? (.solidDot(HimalayaColor.statusAmber(isDark)), HimalayaColor.statusAmber(isDark))
                : (.solidDot(HimalayaColor.textTertiary(isDark)), HimalayaColor.textSecondary(isDark))
        }

        let isRolledBack: Bool = if case .rolledBack = data.syncStatus { true } else { false }
        let localMeta = "\(localUTC) · \(data.report.localTimezoneID)"
        let egressMeta: String = if let egressIANA = data.report.egressTimezoneID, !egressIANA.isEmpty {
            "\(egressUTC) · \(egressIANA)"
        } else {
            egressUTC
        }

        LeakLedgerRowShell(
            title: data.l10n.sentinelLeakRowTimezoneTitle,
            readout: data.l10n.sentinelLeakTimezoneReadout(status: status, egressClock: egressClock),
            readoutColor: readoutColor,
            readoutMonospaced: true,
            indicator: indicator,
            isExpanded: data.isExpanded,
            layoutTier: data.layoutTier,
            expandHelpText: data.isExpanded ? data.l10n.hideDetails : data.l10n.showDetails,
            onToggle: onToggleExpand
        ) {
            VStack(alignment: .leading, spacing: 16) {
                AdaptiveEvidenceTwoColumn(isNarrow: data.layoutTier == .narrow) {
                    timezoneClockBlock(
                        label: data.l10n.sentinelTimezoneLocalClockLabel,
                        clock: localClock,
                        meta: localMeta,
                        isDark: isDark
                    )
                } trailing: {
                    timezoneClockBlock(
                        label: data.l10n.sentinelTimezoneEgressClockLabel,
                        clock: egressClock,
                        meta: egressMeta,
                        isDark: isDark
                    )
                }

                Rectangle()
                    .fill(HimalayaColor.borderSubtle(isDark, increasedContrast: increasedContrast))
                    .frame(height: 1)

                HStack(alignment: .center, spacing: 12) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(data.l10n.sentinelTimezoneAlertToggle)
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(HimalayaColor.textPrimary(isDark))
                        Text(data.l10n.sentinelTimezoneSyncHint(data.syncStatus))
                            .font(.system(size: 11.5))
                            .foregroundStyle(isRolledBack ? HimalayaColor.statusAmber(isDark) : HimalayaColor.textSecondary(isDark))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    Toggle(data.l10n.sentinelTimezoneAlertToggle, isOn: $localAlertToggle)
                        .labelsHidden()
                        .toggleStyle(HimalayaSwitchToggleStyle())
                        .help(data.l10n.sentinelTimezoneAlertToggle)
                }
            }
        }
        .onAppear {
            localAlertToggle = data.alertOnTimezoneMismatch
        }
        .onChange(of: data.alertOnTimezoneMismatch) { _, newValue in
            if localAlertToggle != newValue {
                localAlertToggle = newValue
            }
        }
        .onChange(of: localAlertToggle) { _, newValue in
            if newValue != data.alertOnTimezoneMismatch {
                HimalayaHaptics.tap()
                onToggleAlert(newValue)
            }
        }
    }

    private func timezoneClockBlock(
        label: String,
        clock: String,
        meta: String,
        isDark: Bool
    ) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label)
                .font(.system(size: 11.5))
                .foregroundStyle(HimalayaColor.textSecondary(isDark))
            Text(verbatim: clock)
                .font(.system(size: 16, weight: .semibold, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(HimalayaColor.textPrimary(isDark))
                .lineLimit(1)
            Text(verbatim: meta)
                .font(.system(size: 11.5, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(HimalayaColor.textSecondary(isDark))
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Diagnostics Sheet (HimalayaSheetChrome, Untruncated Trail, Hitstop Copy, Pessimistic 2-Step Clear)

private struct LeakDiagnosticsEventRowData: Identifiable, Equatable, Sendable {
    let id: UUID
    let event: ProxySentinelEvent
    let timeText: String
    let title: String
    let detail: String?
    let isCopiedConfirmed: Bool
    let isLast: Bool
    let copyLabel: String
    let copiedLabel: String
}

private struct LeakDiagnosticsSheetData: Equatable, Sendable {
    let rows: [LeakDiagnosticsEventRowData]
    let clearHistoryPhase: LeakClearHistoryGate.Phase
    let clearHistoryFailure: String?
    let l10n: L10n
}

private struct LeakDiagnosticsSheetHostView: View {
    @Bindable var sentinel: ProxySentinelViewModel
    let l10n: L10n
    let onClose: () -> Void

    var body: some View {
        let snapshot = sentinel.leakSecuritySnapshot
        let sentinelVM = sentinel
        let currentL10n = l10n
        let total = snapshot.events.count
        let rows = snapshot.events.enumerated().map { index, event in
            LeakDiagnosticsEventRowData(
                id: event.id,
                event: event,
                timeText: ProxyHubViewModel.formatProbeTimestamp(event.timestamp),
                title: currentL10n.sentinelEventTitle(for: event.kind),
                detail: currentL10n.sentinelEventDetail(for: event.kind),
                isCopiedConfirmed: snapshot.isCopyEventConfirmed(event.id),
                isLast: index == total - 1,
                copyLabel: currentL10n.sentinelCopyEventDetailAction,
                copiedLabel: currentL10n.sentinelCopiedShort
            )
        }

        let data = LeakDiagnosticsSheetData(
            rows: rows,
            clearHistoryPhase: snapshot.clearHistoryPhase,
            clearHistoryFailure: snapshot.clearHistoryFailure,
            l10n: currentL10n
        )

        LeakDiagnosticsSheetView(
            data: data,
            onArmClear: { sentinelVM.armClearHistory() },
            onCancelClear: { sentinelVM.cancelClearHistory() },
            onConfirmClear: { sentinelVM.confirmClearHistory() },
            onCopyDetail: { event, text in
                sentinelVM.copySentinelEventDetail(event, text: text, l10n: currentL10n)
            },
            onClose: onClose
        )
        .equatable()
    }
}

private struct LeakDiagnosticsSheetView: View, Equatable {
    let data: LeakDiagnosticsSheetData
    let onArmClear: () -> Void
    let onCancelClear: () -> Void
    let onConfirmClear: () -> Void
    let onCopyDetail: @MainActor @Sendable (ProxySentinelEvent, String) -> Void
    let onClose: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.data == rhs.data
    }

    var body: some View {
        let isDark = colorScheme == .dark
        let rows = data.rows
        let copyAction = onCopyDetail

        HimalayaSheetChrome(
            title: data.l10n.sentinelDiagnosticsSheetTitle,
            systemImage: "list.bullet.rectangle.portrait",
            iconTone: .neutral,
            size: .standard,
            cancelTitle: data.l10n.close,
            closeHelpText: data.l10n.sentinelDiagnosticsCloseHelp,
            onClose: {
                onCancelClear()
                onClose()
            },
            leadingFooter: {
                clearHistoryControls
            },
            primaryFooter: {
                EmptyView()
            }
        ) {
            if let clearFailure = data.clearHistoryFailure, !clearFailure.isEmpty {
                Text(verbatim: clearFailure)
                    .font(.system(size: 12))
                    .foregroundStyle(HimalayaColor.statusRed(isDark))
                    .fixedSize(horizontal: false, vertical: true)
            }

            if rows.isEmpty {
                Text(data.l10n.sentinelDiagnosticsSheetEmpty)
                    .font(.system(size: 12.5))
                    .foregroundStyle(HimalayaColor.textSecondary(isDark))
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 32)
            } else {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(rows) { @Sendable row in
                        LeakDiagnosticsEventRowView(
                            row: row,
                            isDark: isDark,
                            onCopyDetail: copyAction
                        )
                        .equatable()
                    }
                }
            }
        }
        .onDisappear {
            onCancelClear()
        }
    }

    @ViewBuilder
    private var clearHistoryControls: some View {
        if !data.rows.isEmpty {
            switch data.clearHistoryPhase {
            case .idle:
                HimalayaSecondaryButton(data.l10n.sentinelClearHistoryArmAction) {
                    onArmClear()
                }
                .help(data.l10n.sentinelClearHistoryArmAction)

            case .armed:
                HStack(spacing: 8) {
                    HimalayaSecondaryButton(data.l10n.sentinelCancelAction) {
                        onCancelClear()
                    }
                    HimalayaDestructiveButton(
                        data.l10n.sentinelClearHistoryConfirmAction,
                        prominence: .subtle
                    ) {
                        onConfirmClear()
                    }
                    .help(data.l10n.sentinelClearHistoryConfirmAction)
                }

            case .clearing:
                HimalayaDestructiveButton(
                    data.l10n.sentinelClearHistoryClearing,
                    prominence: .subtle,
                    isLoading: true,
                    isDisabled: true
                ) {}
            }
        }
    }
}

private struct LeakDiagnosticsEventRowView: View, Equatable {
    let row: LeakDiagnosticsEventRowData
    let isDark: Bool
    let onCopyDetail: @MainActor @Sendable (ProxySentinelEvent, String) -> Void

    nonisolated init(
        row: LeakDiagnosticsEventRowData,
        isDark: Bool,
        onCopyDetail: @escaping @MainActor @Sendable (ProxySentinelEvent, String) -> Void
    ) {
        self.row = row
        self.isDark = isDark
        self.onCopyDetail = onCopyDetail
    }

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.row == rhs.row && lhs.isDark == rhs.isDark
    }

    var body: some View {
        let dotColor: Color = switch row.event.severity {
        case .healthy: HimalayaColor.statusGreen(isDark)
        case .warning: HimalayaColor.statusAmber(isDark)
        case .critical: HimalayaColor.statusRed(isDark)
        case .neutral: HimalayaColor.textTertiary(isDark)
        }
        let event = row.event
        let copyDetail = onCopyDetail

        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 12) {
                HStack(alignment: .top, spacing: 10) {
                    Circle()
                        .fill(dotColor)
                        .frame(width: 7, height: 7)
                        .padding(.top, 5)
                        .accessibilityHidden(true)

                    Text(verbatim: row.title)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(HimalayaColor.textPrimary(isDark))
                        .lineSpacing(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Text(verbatim: row.timeText)
                    .font(.system(size: 11.5, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(HimalayaColor.textTertiary(isDark))
                    .lineLimit(1)
            }

            if let detail = row.detail, !detail.isEmpty {
                HStack(alignment: .top, spacing: 12) {
                    Text(verbatim: detail)
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(HimalayaColor.textSecondary(isDark))
                        .lineSpacing(2)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    LeakEventCopyButton(
                        copyLabel: row.copyLabel,
                        copiedLabel: row.copiedLabel,
                        isConfirmed: row.isCopiedConfirmed
                    ) {
                        copyDetail(event, detail)
                    }
                }
                .padding(.leading, 17)
            }

            if !row.isLast {
                Rectangle()
                    .fill(HimalayaColor.borderSubtle(isDark))
                    .frame(height: 1)
                    .padding(.top, 6)
            }
        }
        .padding(.vertical, 8)
    }
}

private struct LeakEventCopyButton: View {
    let copyLabel: String
    let copiedLabel: String
    let isConfirmed: Bool
    let action: @MainActor @Sendable () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let isDark = colorScheme == .dark
        let increasedContrast = colorSchemeContrast == .increased
        let green = HimalayaColor.statusGreen(isDark)
        let copyLabel = copyLabel
        let copiedLabel = copiedLabel
        let isConfirmedState = isConfirmed

        HimalayaInteractiveButton(
            shape: RoundedRectangle(cornerRadius: 6, style: .continuous),
            visualHeight: 26,
            horizontalPadding: 9,
            alignment: .center,
            background: { hovered in
                hovered ? HimalayaColor.controlSurfaceHover(isDark) : HimalayaColor.controlSurface(isDark)
            },
            border: { _ in
                isConfirmedState
                    ? green.opacity(0.60)
                    : HimalayaColor.borderControl(isDark, increasedContrast: increasedContrast)
            },
            action: action
        ) { _ in
            HStack(spacing: 0) {
                LeadingIndicatorSlot(
                    idleContent: .symbol(
                        name: "doc.on.doc",
                        size: 11,
                        color: HimalayaColor.textSecondary(isDark)
                    ),
                    isLoading: false,
                    isConfirmed: isConfirmedState,
                    checkmarkSize: 11,
                    checkmarkColor: green,
                    trailingSpacing: 5
                )

                LeakZeroShiftLabel(
                    candidates: [copyLabel, copiedLabel],
                    active: isConfirmedState ? copiedLabel : copyLabel,
                    font: .system(size: 11.5, weight: .medium),
                    foreground: isConfirmedState ? green : HimalayaColor.textPrimary(isDark)
                )
            }
        }
        .help(copyLabel)
        .accessibilityLabel(isConfirmed ? copiedLabel : copyLabel)
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: isConfirmed)
    }
}

// MARK: - Shared Evidence, Zero-Shift Label & Adaptive Layout Helpers

private struct LeakEvidenceText: View {
    let text: String
    let verbatim: Bool
    let color: Color
    let monospaced: Bool
    let size: CGFloat
    let weight: Font.Weight

    init(
        text: String,
        verbatim: Bool = false,
        color: Color,
        monospaced: Bool = false,
        size: CGFloat = 12,
        weight: Font.Weight = .regular
    ) {
        self.text = text
        self.verbatim = verbatim
        self.color = color
        self.monospaced = monospaced
        self.size = size
        self.weight = weight
    }

    var body: some View {
        let base = verbatim ? Text(verbatim: text) : Text(text)
        base
            .font(monospaced ? .system(size: size, weight: weight, design: .monospaced) : .system(size: size, weight: weight))
            .monospacedDigit()
            .foregroundStyle(color)
            .lineSpacing(2)
            .fixedSize(horizontal: false, vertical: true)
    }
}

private struct LeakHiddenCandidateText: View {
    let text: String
    let font: Font

    nonisolated init(text: String, font: Font) {
        self.text = text
        self.font = font
    }

    var body: some View {
        Text(text)
            .font(font)
            .fixedSize(horizontal: true, vertical: false)
            .hidden()
    }
}

private struct LeakZeroShiftLabel: View {
    let candidates: [String]
    let active: String
    let font: Font
    let foreground: Color

    var body: some View {
        let candidates = candidates
        let font = font
        ZStack {
            ForEach(candidates.indices, id: \.self) { @Sendable index in
                LeakHiddenCandidateText(text: candidates[index], font: font)
            }
            Text(active)
                .font(font)
                .foregroundStyle(foreground)
                .fixedSize(horizontal: true, vertical: false)
        }
    }
}

private struct AdaptiveEvidenceTwoColumn<Leading: View, Trailing: View>: View {
    let isNarrow: Bool
    private let leading: Leading
    private let trailing: Trailing

    init(
        isNarrow: Bool,
        @ViewBuilder leading: () -> Leading,
        @ViewBuilder trailing: () -> Trailing
    ) {
        self.isNarrow = isNarrow
        self.leading = leading()
        self.trailing = trailing()
    }

    var body: some View {
        if isNarrow {
            VStack(alignment: .leading, spacing: 12) {
                leading
                trailing
            }
        } else {
            HStack(alignment: .top, spacing: 20) {
                leading
                trailing
            }
        }
    }
}
