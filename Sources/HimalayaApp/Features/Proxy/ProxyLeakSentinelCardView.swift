import HimalayaCore
import HimalayaDesign
import SwiftUI

// MARK: - Root Open Sanctuary Leak Security Workbench

/// Tab 03 · Open Sanctuary Leak Security Workbench (v2 Spatial Calm).
/// - Tier 1: Borderless Open Sanctuary directly on canvas with subtle radial posture glow,
///   24pt Fail-Closed verdict, Coyote Time help popover, borderless egress identity with 0.28 resting
///   actions + 180ms hover linger, and the single primary CTA anchored on the left reading spine.
/// - Tier 2: Single elevated Quiet Ledger card with 4 spacious single-line rows, 52pt inset dividers,
///   hollow-ring Fail-Closed indicators, and borderless progressive-disclosure evidence cavities.
/// - Tier 3: Borderless Whisper Footer opening a `HimalayaSheetChrome` Diagnostics Sheet with
///   full untruncated event details, per-event Hitstop copy, and pessimistic 2-step Clear History.
///
/// Performance & Concurrency Isolation:
/// Reads ONLY `sentinel.leakSecuritySnapshot` (equality-guarded in `ProxySentinelViewModel`) and
/// projects independent `Equatable` sub-snapshots to each tier and ledger row so unrelated telemetry
/// updates, copy hitstops, timezone toggles, or sheet arming never trigger broad SwiftUI invalidation.
internal struct ProxyLeakSentinelCardView: View {
    @Bindable var sentinel: ProxySentinelViewModel
    let l10n: L10n

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var layoutTier: LeakSecurityLayoutTier = .wide
    @State private var hasMeasuredWidth = false
    @State private var expandedRows: Set<LeakLedgerRowID> = []
    @State private var hasInitializedExpansion = false
    @State private var isDiagnosticsSheetPresented = false
    @State private var clockMinuteEpoch = Int(Date().timeIntervalSince1970 / 60)

    var body: some View {
        let snapshot = sentinel.leakSecuritySnapshot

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
            layoutTier: layoutTier,
            l10n: l10n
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
                l10n: l10n
            ),
            ipv6: LeakIPv6RowData(
                status: snapshot.leakSnapshot.ipv6,
                isProbingRevealed: snapshot.isAuditing && snapshot.isAuditRevealed,
                isExpanded: expandedRows.contains(.ipv6),
                layoutTier: layoutTier,
                l10n: l10n
            ),
            policy: LeakPolicyRowData(
                policy: snapshot.leakSnapshot.policy,
                gates: snapshot.policyGates,
                isExpanded: expandedRows.contains(.policy),
                layoutTier: layoutTier,
                l10n: l10n
            ),
            timezone: LeakTimezoneRowData(
                report: snapshot.timezoneReport,
                clockMinuteEpoch: clockMinuteEpoch,
                alertOnTimezoneMismatch: snapshot.alertOnTimezoneMismatch,
                syncStatus: snapshot.timezoneSyncStatus,
                isExpanded: expandedRows.contains(.timezone),
                layoutTier: layoutTier,
                l10n: l10n
            ),
            layoutTier: layoutTier
        )

        let latestEvent = snapshot.events.first
        let footerData = LeakWhisperFooterData(
            latestSeverity: latestEvent?.severity,
            latestTimeText: latestEvent.map { ProxyHubViewModel.formatProbeTimestamp($0.timestamp) } ?? "",
            latestTitle: latestEvent.map { l10n.sentinelEventTitle(for: $0.kind) } ?? l10n.sentinelWhisperEmpty,
            eventCount: snapshot.events.count,
            l10n: l10n
        )

        VStack(alignment: .leading, spacing: 0) {
            // TIER 1 · Open Sanctuary (Borderless on Canvas)
            LeakSanctuaryHeaderView(
                data: sanctuaryData,
                onRunAudit: { sentinel.runActiveLeakAudit() },
                onCancelAudit: { sentinel.cancelActiveLeakAudit() },
                onCopyIP: { sentinel.copyEgressIP(l10n: l10n) },
                onToggleRevealIP: { sentinel.toggleEgressIPMask() },
                onRetryOfflineRecovery: { sentinel.retryOfflineProxyRecovery() }
            )
            .equatable()

            // TIER 2 · Single Elevated Quiet Ledger
            LeakQuietLedgerCardView(
                data: ledgerData,
                onToggleRow: toggleRow,
                onToggleTimezoneAlert: { enabled in
                    sentinel.toggleTimezoneAlert(enabled)
                }
            )
            .equatable()

            // TIER 3 · Borderless Whisper Footer
            LeakWhisperFooterView(
                data: footerData,
                onOpenDiagnostics: {
                    isDiagnosticsSheetPresented = true
                }
            )
            .equatable()
            .padding(.top, 16)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.width
        } action: { width in
            guard width > 0 else { return }
            let next: LeakSecurityLayoutTier
            if hasMeasuredWidth {
                next = LeakSecurityLayoutTier.classify(width: Double(width), current: layoutTier)
            } else {
                hasMeasuredWidth = true
                next = LeakSecurityLayoutTier.classify(width: Double(width))
            }
            if layoutTier != next {
                layoutTier = next
            }
        }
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
                sentinel: sentinel,
                l10n: l10n,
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

// MARK: - Tier 1 · Open Sanctuary (Equatable, Zero Box Cage, Ambient Radial Glow)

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
    let onRunAudit: () -> Void
    let onCancelAudit: () -> Void
    let onCopyIP: () -> Void
    let onToggleRevealIP: () -> Void
    let onRetryOfflineRecovery: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.himalayaTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.data == rhs.data
    }

    var body: some View {
        let isDark = colorScheme == .dark
        let auraColor = resolvedAuraColor(isDark: isDark)
        let shieldSpec = resolvedShieldSpec(isDark: isDark)
        let isNarrow = data.layoutTier == .narrow
        let freshnessText = resolvedFreshnessText()

        VStack(alignment: .leading, spacing: 18) {
            // Verdict-First Headline Block
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 8) {
                    HimalayaIcon(shieldSpec.symbol, size: 17)
                        .foregroundStyle(shieldSpec.tint)
                        .accessibilityHidden(true)

                    Text(data.l10n.sentinelSanctuaryKicker)
                        .font(.system(size: 12, weight: .medium))
                        .tracking(0.3)
                        .foregroundStyle(HimalayaColor.textSecondary(isDark))
                        .lineLimit(1)

                    if data.verdict.proxyOffline && !isNarrow {
                        SanctuaryOfflineInlineChip(
                            label: data.l10n.sentinelOfflineChipLabel,
                            retryLabel: data.l10n.sentinelOfflineChipRetry,
                            action: onRetryOfflineRecovery
                        )
                    }
                }

                if data.verdict.proxyOffline && isNarrow {
                    SanctuaryOfflineInlineChip(
                        label: data.l10n.sentinelOfflineChipLabel,
                        retryLabel: data.l10n.sentinelOfflineChipRetry,
                        action: onRetryOfflineRecovery
                    )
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

            // Single Primary CTA Anchored Directly on the Left Reading Spine
            sanctuaryActionRow(isNarrow: isNarrow, freshnessText: freshnessText, isDark: isDark)
                .padding(.top, 2)
        }
        .padding(.top, isNarrow ? 22 : 30)
        .padding(.bottom, isNarrow ? 20 : 28)
        .padding(.horizontal, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(alignment: .topLeading) {
            // Subtle 4-6% atmospheric posture wash directly on canvas (zero box cage, zero Canvas)
            Ellipse()
                .fill(
                    RadialGradient(
                        stops: [
                            .init(color: auraColor.opacity(isDark ? 0.13 : 0.08), location: 0.0),
                            .init(color: auraColor.opacity(isDark ? 0.05 : 0.03), location: 0.46),
                            .init(color: .clear, location: 0.78)
                        ],
                        center: .center,
                        startRadius: 4,
                        endRadius: 170
                    )
                )
                .frame(width: 340, height: 220)
                .offset(x: -32, y: 0)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
                .animation(HimalayaMotion.standard(reduceMotion: reduceMotion), value: data.verdict.tone)
        }
    }

    @ViewBuilder
    private func sanctuaryActionRow(isNarrow: Bool, freshnessText: String, isDark: Bool) -> some View {
        if isNarrow {
            VStack(alignment: .leading, spacing: 8) {
                primaryAuditButton
                freshnessLabel(text: freshnessText, isDark: isDark)
            }
        } else {
            HStack(alignment: .center, spacing: 14) {
                primaryAuditButton
                freshnessLabel(text: freshnessText, isDark: isDark)
            }
        }
    }

    private var primaryAuditButton: some View {
        SanctuaryPrimaryAuditButton(
            idleLabel: data.l10n.sentinelActiveLeakButton,
            cancelLabel: data.l10n.sentinelAuditCancelAction,
            cancelingLabel: data.l10n.sentinelAuditCancelingAction,
            confirmedLabel: data.l10n.sentinelLeakAuditCompletedShort,
            helpText: data.l10n.sentinelActiveLeakHelp,
            isAuditing: data.isAuditing,
            isCanceling: data.isCanceling,
            isAuditRevealed: data.isAuditRevealed,
            showAuditSpinner: data.showAuditSpinner,
            isConfirmed: data.isAuditConfirmed,
            onTrigger: {
                if data.isAuditing && data.isAuditRevealed {
                    onCancelAudit()
                } else if !data.isAuditing && !data.isCanceling {
                    onRunAudit()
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

    private func resolvedAuraColor(isDark: Bool) -> Color {
        switch data.verdict.tone {
        case .neutral: return theme.accent
        case .green: return HimalayaColor.statusGreen(isDark)
        case .amber: return HimalayaColor.statusAmber(isDark)
        case .red: return HimalayaColor.statusRed(isDark)
        }
    }

    private func resolvedShieldSpec(isDark: Bool) -> (symbol: String, tint: Color) {
        switch data.verdict.tone {
        case .neutral:
            return ("shield", HimalayaColor.textSecondary(isDark))
        case .green:
            return ("checkmark.shield", HimalayaColor.statusGreen(isDark))
        case .amber:
            return ("exclamationmark.shield", HimalayaColor.statusAmber(isDark))
        case .red:
            return ("exclamationmark.shield", HimalayaColor.statusRed(isDark))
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
            Text(bodyText)
                .font(.system(size: 12))
                .foregroundStyle(HimalayaColor.textSecondary(isDark))
                .lineSpacing(2)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .frame(width: 284, alignment: .leading)
    }
}

private struct SanctuaryOfflineInlineChip: View {
    let label: String
    let retryLabel: String
    let action: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var isHovered = false
    @State private var isKeyboardFocused = false
    @FocusState private var isFocused: Bool

    var body: some View {
        let isDark = colorScheme == .dark
        let amber = HimalayaColor.statusAmber(isDark)
        let shape = Capsule(style: .circular)

        Button {
            HimalayaHaptics.tap()
            action()
        } label: {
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
            .padding(.horizontal, 9)
            .frame(height: 24)
            .background(amber.opacity(isHovered ? (isDark ? 0.20 : 0.16) : (isDark ? 0.14 : 0.10)), in: shape)
            .overlay(
                HimalayaFocusRing(shape: shape, isVisible: isKeyboardFocused)
            )
            .frame(minHeight: HimalayaHitTarget.minimum)
            .contentShape(Rectangle())
        }
        .buttonStyle(HimalayaPressButtonStyle())
        .focusEffectDisabled()
        .focused($isFocused)
        .help("\(label) · \(retryLabel)")
        .accessibilityLabel("\(label) \(retryLabel)")
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: isHovered)
        .onHover { isHovered = $0 }
        .onChange(of: isFocused) { _, focused in
            isKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
        }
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
    let onCopyIP: () -> Void
    let onToggleRevealIP: () -> Void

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
                        SanctuaryGhostIconButton(
                            systemImage: isRevealed ? "eye.slash" : "eye",
                            helpText: isRevealed
                                ? l10n.sentinelEgressHideIPHelp
                                : l10n.sentinelEgressRevealIPHelp,
                            accessibilityLabelText: isRevealed
                                ? l10n.sentinelEgressHideIPHelp
                                : l10n.sentinelEgressRevealIPHelp,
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
    let onFocusChanged: (Bool) -> Void
    let action: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var isHovered = false
    @State private var isKeyboardFocused = false
    @FocusState private var isFocused: Bool

    var body: some View {
        let isDark = colorScheme == .dark
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
        let green = HimalayaColor.statusGreen(isDark)

        Button {
            HimalayaHaptics.tap()
            action()
        } label: {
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
            .background(
                isHovered ? HimalayaColor.hoverNeutral(isDark) : Color.clear,
                in: shape
            )
            .overlay(
                HimalayaFocusRing(shape: shape, isVisible: isKeyboardFocused)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(HimalayaPressButtonStyle())
        .focusEffectDisabled()
        .focused($isFocused)
        .help(helpText)
        .accessibilityLabel(accessibilityLabelText)
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: isHovered)
        .onHover { isHovered = $0 }
        .onChange(of: isFocused) { _, focused in
            isKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
            onFocusChanged(focused)
        }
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
    let onTrigger: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.himalayaTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var isHovered = false
    @State private var isKeyboardFocused = false
    @FocusState private var isFocused: Bool

    var body: some View {
        let isDark = colorScheme == .dark
        let increasedContrast = colorSchemeContrast == .increased
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        let red = HimalayaColor.statusRed(isDark)
        let green = HimalayaColor.statusGreen(isDark)

        let showingCancel = isAuditing && isAuditRevealed && !isCanceling
        let isWaitingReveal = isAuditing && !isAuditRevealed && !isCanceling
        let showingConfirmed = isConfirmed && !isAuditing && !isCanceling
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

        let fillColor: Color = if isCanceling {
            HimalayaColor.controlSurface(isDark)
        } else if showingCancel {
            red.opacity(isHovered ? 0.90 : 1.0)
        } else if showingConfirmed {
            green.opacity(isHovered ? 0.92 : 1.0)
        } else {
            theme.accent.opacity(isHovered ? 0.90 : 1.0)
        }

        let fgColor: Color = if isCanceling {
            HimalayaColor.textSecondary(isDark)
        } else if showingCancel || showingConfirmed {
            Color.white
        } else {
            theme.accentForeground
        }

        let strokeColor: Color = if isCanceling {
            HimalayaColor.borderControl(isDark, increasedContrast: increasedContrast)
        } else {
            Color.white.opacity(isDark ? 0.14 : 0.22)
        }

        Button {
            guard !isWaitingReveal else { return }
            HimalayaHaptics.tap()
            onTrigger()
        } label: {
            HStack(spacing: 0) {
                // Single 150ms VM gate: render immediate spinner once VM gate opens,
                // never stacking LeadingIndicatorSlot's internal 150ms sleep.
                if showAuditSpinner {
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

                ZStack {
                    Text(idleLabel)
                        .font(.system(size: 13, weight: .semibold))
                        .fixedSize(horizontal: true, vertical: false)
                        .hidden()
                    Text(cancelLabel)
                        .font(.system(size: 13, weight: .semibold))
                        .fixedSize(horizontal: true, vertical: false)
                        .hidden()
                    Text(cancelingLabel)
                        .font(.system(size: 13, weight: .semibold))
                        .fixedSize(horizontal: true, vertical: false)
                        .hidden()
                    Text(confirmedLabel)
                        .font(.system(size: 13, weight: .semibold))
                        .fixedSize(horizontal: true, vertical: false)
                        .hidden()

                    Text(activeLabel)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(fgColor)
                        .fixedSize(horizontal: true, vertical: false)
                }
            }
            .padding(.horizontal, 16)
            .frame(height: 36)
            .background(fillColor, in: shape)
            .overlay(
                ZStack {
                    shape.strokeBorder(strokeColor, lineWidth: 1)
                    HimalayaFocusRing(
                        shape: shape,
                        isVisible: isKeyboardFocused,
                        isSolidSurface: !isCanceling
                    )
                }
            )
            .frame(minHeight: HimalayaHitTarget.minimum)
            .contentShape(Rectangle())
        }
        .buttonStyle(HimalayaPressButtonStyle())
        .focusEffectDisabled()
        .focused($isFocused)
        .disabled(isCanceling)
        .opacity(isCanceling ? HimalayaOpacity.disabled : 1.0)
        .help(effectiveHelpText)
        .accessibilityLabel(activeLabel)
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: isHovered)
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: showingCancel)
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: isCanceling)
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: showingConfirmed)
        .onHover { hovering in
            guard !isCanceling else {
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

// MARK: - Tier 2 · Single Elevated Quiet Ledger (1 Card, 4 Spacious Rows, 52pt Inset Dividers)

private struct LeakQuietLedgerData: Equatable, Sendable {
    let dualPath: LeakDualPathRowData
    let ipv6: LeakIPv6RowData
    let policy: LeakPolicyRowData
    let timezone: LeakTimezoneRowData
    let layoutTier: LeakSecurityLayoutTier
}

private struct LeakQuietLedgerCardView: View, Equatable {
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
        let cardShape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        let isCompactOrNarrow = data.layoutTier != .wide

        VStack(alignment: .leading, spacing: 0) {
            // Row 1: Dual-Path IP Isolation
            LeakDualPathLedgerRow(data: data.dualPath) {
                onToggleRow(.dualPath)
            }
            .equatable()

            insetLedgerDivider(isDark: isDark, increasedContrast: increasedContrast, isCompactOrNarrow: isCompactOrNarrow)

            // Row 2: IPv6 Bypass Guard
            LeakIPv6LedgerRow(data: data.ipv6) {
                onToggleRow(.ipv6)
            }
            .equatable()

            insetLedgerDivider(isDark: isDark, increasedContrast: increasedContrast, isCompactOrNarrow: isCompactOrNarrow)

            // Row 3: DNS / QUIC / WebRTC Policy
            LeakPolicyLedgerRow(data: data.policy) {
                onToggleRow(.policy)
            }
            .equatable()

            insetLedgerDivider(isDark: isDark, increasedContrast: increasedContrast, isCompactOrNarrow: isCompactOrNarrow)

            // Row 4: Timezone Fingerprint Alignment
            LeakTimezoneLedgerRow(
                data: data.timezone,
                onToggleExpand: { onToggleRow(.timezone) },
                onToggleAlert: onToggleTimezoneAlert
            )
            .equatable()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(HimalayaColor.cardSurface(isDark), in: cardShape)
        .clipShape(cardShape)
        .overlay(
            cardShape.strokeBorder(
                HimalayaColor.borderSubtle(isDark, increasedContrast: increasedContrast),
                lineWidth: 1
            )
        )
        .overlay(alignment: .top) {
            Rectangle()
                .fill(HimalayaColor.topSpecular(isDark))
                .frame(height: 1)
                .padding(.horizontal, 16)
                .allowsHitTesting(false)
        }
        .shadow(
            color: Color.black.opacity(isDark ? 0.24 : 0.05),
            radius: isDark ? 10 : 8,
            x: 0,
            y: isDark ? 4 : 3
        )
    }

    private func insetLedgerDivider(isDark: Bool, increasedContrast: Bool, isCompactOrNarrow: Bool) -> some View {
        Rectangle()
            .fill(HimalayaColor.borderSubtle(isDark, increasedContrast: increasedContrast))
            .frame(height: 1)
            .padding(.leading, isCompactOrNarrow ? 48 : 52)
            .padding(.trailing, isCompactOrNarrow ? 18 : 20)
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
        let focusShape = RoundedRectangle(cornerRadius: 8, style: .continuous)

        VStack(alignment: .leading, spacing: 0) {
            Button(action: onToggle) {
                rowHeaderContent(isNarrow: isNarrow, isDark: isDark)
                    .padding(.horizontal, isCompactOrNarrow ? 18 : 22)
                    .padding(.vertical, isCompactOrNarrow ? 15 : 17)
                    .frame(maxWidth: .infinity, minHeight: isCompactOrNarrow ? 52 : 56, alignment: .leading)
                    .background(isHovered ? HimalayaColor.hoverNeutral(isDark) : Color.clear)
                    .overlay(
                        HimalayaFocusRing(shape: focusShape, isVisible: isKeyboardFocused)
                            .padding(3)
                    )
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
                .padding(.leading, isCompactOrNarrow ? 48 : 52)
                .padding(.trailing, isCompactOrNarrow ? 18 : 24)
                .padding(.top, 2)
                .padding(.bottom, isCompactOrNarrow ? 18 : 20)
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
            .font(
                readoutMonospaced
                    ? .system(size: 12, design: .monospaced)
                    : .system(size: 12)
            )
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
        let indicator: QuietLedgerIndicator = if data.isProbingRevealed {
            .spinner
        } else {
            switch data.status {
            case .untested, .gatewayManaged:
                .hollowRing
            case .isolated:
                .solidDot(HimalayaColor.statusGreen(isDark))
            case .leaked:
                .solidDot(HimalayaColor.statusRed(isDark))
            case .inconclusive:
                .solidDot(HimalayaColor.statusAmber(isDark))
            }
        }

        let readout = data.isProbingRevealed
            ? data.l10n.sentinelLeakRowProbing
            : data.l10n.sentinelLeakDualPathReadout(data.status)

        let readoutColor: Color = if data.isProbingRevealed {
            HimalayaColor.textSecondary(isDark)
        } else {
            switch data.status {
            case .untested, .gatewayManaged:
                HimalayaColor.textSecondary(isDark)
            case .isolated:
                HimalayaColor.textPrimary(isDark)
            case .leaked:
                HimalayaColor.statusRed(isDark)
            case .inconclusive:
                HimalayaColor.statusAmber(isDark)
            }
        }

        let proxyDisplay: String = if let ip = data.proxyMaskedIP, !ip.isEmpty {
            if let cc = data.proxyCountryCode, !cc.isEmpty {
                "\(ip) (\(cc))"
            } else {
                ip
            }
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
            if let directIP = data.directMaskedIP, !directIP.isEmpty {
                directIP
            } else {
                data.l10n.sentinelLeakDualPathEvidenceNotAcquired
            }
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
                    evidenceColumn(
                        label: data.l10n.sentinelLeakEvidenceProxyIP,
                        value: proxyDisplay,
                        isDark: isDark
                    )
                } trailing: {
                    evidenceColumn(
                        label: data.l10n.sentinelLeakEvidenceDirectIP,
                        value: directDisplay,
                        isDark: isDark
                    )
                }

                if case .leaked = data.status {
                    Text("\(data.l10n.sentinelLeakEvidenceRemediation): \(data.l10n.sentinelLeakDualPathRemediation)")
                        .font(.system(size: 12))
                        .foregroundStyle(HimalayaColor.statusRed(isDark))
                        .lineSpacing(2)
                        .fixedSize(horizontal: false, vertical: true)
                } else if case .inconclusive(let reason) = data.status, !reason.isEmpty {
                    Text(verbatim: reason)
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(HimalayaColor.textSecondary(isDark))
                        .fixedSize(horizontal: false, vertical: true)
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
        let indicator: QuietLedgerIndicator = if data.isProbingRevealed {
            .spinner
        } else {
            switch data.status {
            case .untested, .passiveNoLocalIPv6:
                .hollowRing
            case .verifiedClean:
                .solidDot(HimalayaColor.statusGreen(isDark))
            case .localInterfaceExposed, .inconclusive:
                .solidDot(HimalayaColor.statusAmber(isDark))
            case .leaked:
                .solidDot(HimalayaColor.statusRed(isDark))
            case .unavailable:
                .solidDot(HimalayaColor.textTertiary(isDark))
            }
        }

        let readout = data.isProbingRevealed
            ? data.l10n.sentinelLeakRowProbing
            : data.l10n.sentinelLeakIPv6Readout(data.status)

        let readoutColor: Color = if data.isProbingRevealed {
            HimalayaColor.textSecondary(isDark)
        } else {
            switch data.status {
            case .untested, .passiveNoLocalIPv6, .unavailable:
                HimalayaColor.textSecondary(isDark)
            case .verifiedClean:
                HimalayaColor.statusGreen(isDark)
            case .localInterfaceExposed, .inconclusive:
                HimalayaColor.statusAmber(isDark)
            case .leaked:
                HimalayaColor.statusRed(isDark)
            }
        }

        let isMonoReadout: Bool = if case .leaked = data.status { true } else { false }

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
                    Text(data.l10n.sentinelLeakIPv6PassiveEvidence)
                        .font(.system(size: 12))
                        .foregroundStyle(HimalayaColor.textSecondary(isDark))
                        .lineSpacing(2)
                        .fixedSize(horizontal: false, vertical: true)

                case .verifiedClean:
                    Text(data.l10n.sentinelIPv6CleanDetail)
                        .font(.system(size: 12))
                        .foregroundStyle(HimalayaColor.textSecondary(isDark))
                        .lineSpacing(2)
                        .fixedSize(horizontal: false, vertical: true)

                case .localInterfaceExposed:
                    Text(data.l10n.sentinelIPv6LocalExposedDetail)
                        .font(.system(size: 12))
                        .foregroundStyle(HimalayaColor.textSecondary(isDark))
                        .lineSpacing(2)
                        .fixedSize(horizontal: false, vertical: true)
                    Text("\(data.l10n.sentinelLeakEvidenceRemediation): \(data.l10n.sentinelLeakIPv6Remediation)")
                        .font(.system(size: 12))
                        .foregroundStyle(HimalayaColor.statusAmber(isDark))
                        .lineSpacing(2)
                        .fixedSize(horizontal: false, vertical: true)

                case .leaked(let maskedV6):
                    Text(verbatim: "\(data.l10n.sentinelLeakIPv6EscapedPrefix) \(maskedV6)")
                        .font(.system(size: 12, weight: .semibold, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(HimalayaColor.statusRed(isDark))
                        .fixedSize(horizontal: false, vertical: true)
                    Text("\(data.l10n.sentinelLeakEvidenceRemediation): \(data.l10n.sentinelLeakIPv6Remediation)")
                        .font(.system(size: 12))
                        .foregroundStyle(HimalayaColor.textSecondary(isDark))
                        .lineSpacing(2)
                        .fixedSize(horizontal: false, vertical: true)

                case .inconclusive(let reason):
                    Text(verbatim: reason.isEmpty ? data.l10n.sentinelLeakInconclusiveNote : reason)
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(HimalayaColor.textSecondary(isDark))
                        .lineSpacing(2)
                        .fixedSize(horizontal: false, vertical: true)

                case .unavailable:
                    Text(data.l10n.sentinelIPv6UnavailableDetail)
                        .font(.system(size: 12))
                        .foregroundStyle(HimalayaColor.textSecondary(isDark))
                        .lineSpacing(2)
                        .fixedSize(horizontal: false, vertical: true)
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

        let indicator: QuietLedgerIndicator = if data.policy == nil {
            .hollowRing
        } else if isAllPassed {
            .solidDot(HimalayaColor.statusGreen(isDark))
        } else {
            .solidDot(HimalayaColor.statusAmber(isDark))
        }

        let readout = data.l10n.sentinelLeakPolicyReadout(data.policy)
        let readoutColor: Color = if data.policy == nil {
            HimalayaColor.textSecondary(isDark)
        } else if isAllPassed {
            HimalayaColor.textPrimary(isDark)
        } else {
            HimalayaColor.statusAmber(isDark)
        }

        let gates = data.gates

        LeakLedgerRowShell(
            title: data.l10n.sentinelLeakRowPolicyTitle,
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
                if !gates.isEmpty {
                    LeakPolicyGateFlowLayout(horizontalSpacing: 18, verticalSpacing: 8) {
                        ForEach(gates) { @Sendable gate in
                            LeakPolicyGateInlineItemView(gate: gate, isDark: isDark)
                        }
                    }
                } else {
                    Text(data.l10n.sentinelLeakPolicyPendingEvidence)
                        .font(.system(size: 12))
                        .foregroundStyle(HimalayaColor.textSecondary(isDark))
                        .lineSpacing(2)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if hasIssues {
                    Text("\(data.l10n.sentinelLeakEvidenceRemediation): \(data.l10n.sentinelLeakPolicyRemediation)")
                        .font(.system(size: 12))
                        .foregroundStyle(HimalayaColor.statusAmber(isDark))
                        .lineSpacing(2)
                        .fixedSize(horizontal: false, vertical: true)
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
        let markColor = gate.passed
            ? HimalayaColor.statusGreen(isDark)
            : HimalayaColor.statusRed(isDark)
        let labelColor = gate.passed
            ? HimalayaColor.textPrimary(isDark)
            : HimalayaColor.statusRed(isDark)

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

        let indicator: QuietLedgerIndicator = switch status {
        case .untested:
            .hollowRing
        case .unavailable:
            .solidDot(HimalayaColor.textTertiary(isDark))
        case .aligned:
            .solidDot(HimalayaColor.statusGreen(isDark))
        case .mismatched:
            .solidDot(
                data.alertOnTimezoneMismatch
                    ? HimalayaColor.statusAmber(isDark)
                    : HimalayaColor.textTertiary(isDark)
            )
        }

        let readout = data.l10n.sentinelLeakTimezoneReadout(
            status: status,
            egressClock: egressClock
        )
        let readoutColor: Color = switch status {
        case .mismatched where data.alertOnTimezoneMismatch:
            HimalayaColor.statusAmber(isDark)
        default:
            HimalayaColor.textSecondary(isDark)
        }

        let isRolledBack: Bool = {
            if case .rolledBack = data.syncStatus { return true }
            return false
        }()

        let localMeta = "\(localUTC) · \(data.report.localTimezoneID)"
        let egressMeta: String = if let egressIANA = data.report.egressTimezoneID, !egressIANA.isEmpty {
            "\(egressUTC) · \(egressIANA)"
        } else {
            egressUTC
        }

        LeakLedgerRowShell(
            title: data.l10n.sentinelLeakRowTimezoneTitle,
            readout: readout,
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
                            .foregroundStyle(
                                isRolledBack
                                    ? HimalayaColor.statusAmber(isDark)
                                    : HimalayaColor.textSecondary(isDark)
                            )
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

// MARK: - Tier 3 · Borderless Whisper Footer

private struct LeakWhisperFooterData: Equatable, Sendable {
    let latestSeverity: ProxySentinelSeverity?
    let latestTimeText: String
    let latestTitle: String
    let eventCount: Int
    let l10n: L10n
}

private struct LeakWhisperFooterView: View, Equatable {
    let data: LeakWhisperFooterData
    let onOpenDiagnostics: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var isHovered = false
    @State private var isKeyboardFocused = false
    @FocusState private var isFocused: Bool

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.data == rhs.data
    }

    var body: some View {
        let isDark = colorScheme == .dark
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        let dotColor = resolvedSeverityColor(data.latestSeverity, isDark: isDark)
        let recordsLabel = data.l10n.sentinelWhisperViewRecords(count: data.eventCount)

        Button {
            HimalayaHaptics.tap()
            onOpenDiagnostics()
        } label: {
            HStack(spacing: 12) {
                HStack(spacing: 9) {
                    Circle()
                        .fill(dotColor)
                        .frame(width: 6, height: 6)
                        .accessibilityHidden(true)

                    if !data.latestTimeText.isEmpty {
                        Text(verbatim: data.latestTimeText)
                            .font(.system(size: 12, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(HimalayaColor.textTertiary(isDark))
                            .lineLimit(1)
                    }

                    Text(verbatim: data.latestTitle)
                        .font(.system(size: 12))
                        .foregroundStyle(HimalayaColor.textSecondary(isDark))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                HStack(spacing: 4) {
                    Text(recordsLabel)
                        .font(.system(size: 12))
                        .foregroundStyle(
                            isHovered
                                ? HimalayaColor.textPrimary(isDark)
                                : HimalayaColor.textSecondary(isDark)
                        )
                        .lineLimit(1)

                    HimalayaIcon("chevron.right", size: 10.5)
                        .foregroundStyle(HimalayaColor.textTertiary(isDark))
                        .accessibilityHidden(true)
                }
                .fixedSize(horizontal: true, vertical: false)
            }
            .padding(.horizontal, 12)
            .frame(minHeight: HimalayaHitTarget.minimum)
            .background(isHovered ? HimalayaColor.hoverNeutral(isDark) : Color.clear, in: shape)
            .overlay(
                HimalayaFocusRing(shape: shape, isVisible: isKeyboardFocused)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(HimalayaPressButtonStyle())
        .focusEffectDisabled()
        .focused($isFocused)
        .help(recordsLabel)
        .accessibilityLabel("\(data.latestTitle) · \(recordsLabel)")
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: isHovered)
        .onHover { isHovered = $0 }
        .onChange(of: isFocused) { _, focused in
            isKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
        }
    }

    private func resolvedSeverityColor(_ severity: ProxySentinelSeverity?, isDark: Bool) -> Color {
        guard let severity else {
            return HimalayaColor.textTertiary(isDark).opacity(0.6)
        }
        switch severity {
        case .healthy: return HimalayaColor.statusGreen(isDark)
        case .warning: return HimalayaColor.statusAmber(isDark)
        case .critical: return HimalayaColor.statusRed(isDark)
        case .neutral: return HimalayaColor.textTertiary(isDark)
        }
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
        let total = snapshot.events.count
        let rows = snapshot.events.enumerated().map { index, event in
            LeakDiagnosticsEventRowData(
                id: event.id,
                event: event,
                timeText: ProxyHubViewModel.formatProbeTimestamp(event.timestamp),
                title: l10n.sentinelEventTitle(for: event.kind),
                detail: l10n.sentinelEventDetail(for: event.kind),
                isCopiedConfirmed: snapshot.isCopyEventConfirmed(event.id),
                isLast: index == total - 1,
                copyLabel: l10n.sentinelCopyEventDetailAction,
                copiedLabel: l10n.sentinelCopiedShort
            )
        }

        let data = LeakDiagnosticsSheetData(
            rows: rows,
            clearHistoryPhase: snapshot.clearHistoryPhase,
            clearHistoryFailure: snapshot.clearHistoryFailure,
            l10n: l10n
        )

        LeakDiagnosticsSheetView(
            data: data,
            onArmClear: { sentinel.armClearHistory() },
            onCancelClear: { sentinel.cancelClearHistory() },
            onConfirmClear: { sentinel.confirmClearHistory() },
            onCopyDetail: { event, text in
                sentinel.copySentinelEventDetail(event, text: text, l10n: l10n)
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
                        onCopyDetail(row.event, detail)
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
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
        let green = HimalayaColor.statusGreen(isDark)

        Button {
            HimalayaHaptics.tap()
            action()
        } label: {
            HStack(spacing: 0) {
                LeadingIndicatorSlot(
                    idleContent: .symbol(
                        name: "doc.on.doc",
                        size: 11,
                        color: HimalayaColor.textSecondary(isDark)
                    ),
                    isLoading: false,
                    isConfirmed: isConfirmed,
                    checkmarkSize: 11,
                    checkmarkColor: green,
                    trailingSpacing: 5
                )

                ZStack {
                    Text(copyLabel)
                        .font(.system(size: 11.5, weight: .medium))
                        .fixedSize(horizontal: true, vertical: false)
                        .hidden()
                    Text(copiedLabel)
                        .font(.system(size: 11.5, weight: .medium))
                        .fixedSize(horizontal: true, vertical: false)
                        .hidden()

                    Text(isConfirmed ? copiedLabel : copyLabel)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(isConfirmed ? green : HimalayaColor.textPrimary(isDark))
                        .fixedSize(horizontal: true, vertical: false)
                }
            }
            .padding(.horizontal, 9)
            .frame(height: 26)
            .background(
                isHovered ? HimalayaColor.controlSurfaceHover(isDark) : HimalayaColor.controlSurface(isDark),
                in: shape
            )
            .overlay(
                ZStack {
                    shape.strokeBorder(
                        isConfirmed
                            ? green.opacity(0.60)
                            : HimalayaColor.borderControl(isDark, increasedContrast: increasedContrast),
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
        .help(copyLabel)
        .accessibilityLabel(isConfirmed ? copiedLabel : copyLabel)
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: isHovered)
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: isConfirmed)
        .onHover { isHovered = $0 }
        .onChange(of: isFocused) { _, focused in
            isKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
        }
    }
}

// MARK: - Adaptive Evidence Grid & Pure DisplayLink-Safe Flow Layout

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

private struct LeakPolicyGateFlowLayout: Layout {
    let horizontalSpacing: CGFloat
    let verticalSpacing: CGFloat

    nonisolated init(horizontalSpacing: CGFloat = 16, verticalSpacing: CGFloat = 8) {
        self.horizontalSpacing = horizontalSpacing
        self.verticalSpacing = verticalSpacing
    }

    nonisolated func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var curX: CGFloat = 0
        var curY: CGFloat = 0
        var rowHeight: CGFloat = 0
        var totalWidth: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if curX > 0 && curX + size.width > maxWidth {
                curY += rowHeight + verticalSpacing
                curX = 0
                rowHeight = 0
            }
            curX += size.width + horizontalSpacing
            totalWidth = max(totalWidth, curX - horizontalSpacing)
            rowHeight = max(rowHeight, size.height)
        }
        return CGSize(width: min(maxWidth, totalWidth), height: curY + rowHeight)
    }

    nonisolated func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var curX = bounds.minX
        var curY = bounds.minY
        var rowHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if curX > bounds.minX && curX + size.width > bounds.maxX {
                curY += rowHeight + verticalSpacing
                curX = bounds.minX
                rowHeight = 0
            }
            subview.place(at: CGPoint(x: curX, y: curY), proposal: ProposedViewSize(size))
            curX += size.width + horizontalSpacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}
