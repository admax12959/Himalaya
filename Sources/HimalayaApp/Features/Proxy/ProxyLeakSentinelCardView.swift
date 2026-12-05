import HimalayaCore
import HimalayaDesign
import SwiftUI

private enum LeakWorkbenchLayoutTier: Equatable, Sendable {
    case split6238
    case stacked

    static let breakpoint: CGFloat = 680
    static let hysteresisHalfBand: CGFloat = 7

    static func classify(width: CGFloat) -> LeakWorkbenchLayoutTier {
        width < breakpoint ? .stacked : .split6238
    }

    static func classify(width: CGFloat, current: LeakWorkbenchLayoutTier) -> LeakWorkbenchLayoutTier {
        switch current {
        case .split6238:
            return width < (breakpoint - hysteresisHalfBand) ? .stacked : .split6238
        case .stacked:
            return width >= (breakpoint + hysteresisHalfBand) ? .split6238 : .stacked
        }
    }
}

private enum PostureBannerLayoutTier: Equatable, Sendable {
    case inline
    case wrapped

    static let breakpoint: CGFloat = 540
    static let hysteresisHalfBand: CGFloat = 7

    static func classify(width: CGFloat) -> PostureBannerLayoutTier {
        width < breakpoint ? .wrapped : .inline
    }

    static func classify(width: CGFloat, current: PostureBannerLayoutTier) -> PostureBannerLayoutTier {
        switch current {
        case .inline:
            return width < (breakpoint - hysteresisHalfBand) ? .wrapped : .inline
        case .wrapped:
            return width >= (breakpoint + hysteresisHalfBand) ? .inline : .wrapped
        }
    }
}

private enum LedgerRowKey: String, Hashable, Sendable {
    case dualPath
    case ipv6
    case policy
}

private enum LedgerIndicatorStyle: Equatable, Sendable {
    case solidDot(Color)
    case pendingRing
}

private struct PolicyGatePillItem: Identifiable, Sendable, Equatable {
    let id: String
    let label: String
    let passed: Bool
}

/// Tab 03 · Verdict-First Leak Security Workbench (ISO-2 Capsule, Zero Emoji, Zero Vacuous Green,
/// 62/38 Balanced Split: Expandable 3-Row Ledger + Dual Full-IANA Timezone Passport & Localized Event Stream).
internal struct ProxyLeakSentinelCardView: View {
    @Bindable var sentinel: ProxySentinelViewModel
    let l10n: L10n

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.himalayaTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var splitLayout: LeakWorkbenchLayoutTier = .split6238
    @State private var measuredWidth: CGFloat = 860
    @State private var hasMeasuredWidth = false
    @State private var bannerLayout: PostureBannerLayoutTier = .inline
    @State private var hasMeasuredBannerWidth = false
    @State private var manuallyExpandedRows: Set<LedgerRowKey> = []
    @State private var alertTimezoneLocalToggle: Bool = false

    var body: some View {
        let isDark = colorScheme == .dark
        let rightWidth = min(380, max(304, floor(measuredWidth * 0.40)))

        VStack(alignment: .leading, spacing: 14) {
            postureBannerCard(isDark: isDark)

            ZStack(alignment: .topLeading) {
                if splitLayout == .stacked {
                    VStack(alignment: .leading, spacing: 14) {
                        leakAuditLedgerCard(isDark: isDark)
                        rightInspectorColumn(isDark: isDark)
                    }
                } else {
                    HStack(alignment: .top, spacing: 14) {
                        leakAuditLedgerCard(isDark: isDark)
                            .frame(maxWidth: .infinity, alignment: .topLeading)

                        rightInspectorColumn(isDark: isDark)
                            .frame(width: rightWidth, alignment: .topLeading)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .onGeometryChange(for: CGFloat.self) { proxy in
                proxy.size.width
            } action: { width in
                guard width > 0 else { return }
                measuredWidth = width
                let next: LeakWorkbenchLayoutTier
                if hasMeasuredWidth {
                    next = LeakWorkbenchLayoutTier.classify(width: width, current: splitLayout)
                } else {
                    hasMeasuredWidth = true
                    next = LeakWorkbenchLayoutTier.classify(width: width)
                }
                if splitLayout != next {
                    splitLayout = next
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .onAppear {
            alertTimezoneLocalToggle = sentinel.alertOnTimezoneMismatch
        }
        .onChange(of: sentinel.alertOnTimezoneMismatch) { _, newVal in
            if alertTimezoneLocalToggle != newVal {
                alertTimezoneLocalToggle = newVal
            }
        }
        .onChange(of: alertTimezoneLocalToggle) { _, newVal in
            if sentinel.alertOnTimezoneMismatch != newVal {
                sentinel.toggleTimezoneAlert(newVal)
            }
        }
    }

    // MARK: - Top Verdict-First Egress Posture Banner (ISO-2 Capsule, Zero Emoji)

    @ViewBuilder
    private func postureBannerCard(isDark: Bool) -> some View {
        let posture = resolvedOverallPosture(isDark: isDark)
        let egress = sentinel.lastEgress
        let countryCode = egress?.countryCode ?? "—"
        let locationText = egress?.locationSummary ?? ""

        ConcentricCard {
            ZStack(alignment: .leading) {
                if bannerLayout == .wrapped {
                    VStack(alignment: .leading, spacing: 10) {
                        postureIdentityBlock(
                            posture: posture,
                            countryCode: countryCode,
                            locationText: locationText,
                            isDark: isDark
                        )
                        egressIPControls(isDark: isDark)
                    }
                } else {
                    HStack(alignment: .center, spacing: 14) {
                        postureIdentityBlock(
                            posture: posture,
                            countryCode: countryCode,
                            locationText: locationText,
                            isDark: isDark
                        )
                        Spacer(minLength: 8)
                        egressIPControls(isDark: isDark)
                    }
                }
            }
            .padding(4)
            .frame(maxWidth: .infinity, alignment: .leading)
            .onGeometryChange(for: CGFloat.self) { proxy in
                proxy.size.width
            } action: { width in
                guard width > 0 else { return }
                let next: PostureBannerLayoutTier
                if hasMeasuredBannerWidth {
                    next = PostureBannerLayoutTier.classify(width: width, current: bannerLayout)
                } else {
                    hasMeasuredBannerWidth = true
                    next = PostureBannerLayoutTier.classify(width: width)
                }
                if bannerLayout != next {
                    bannerLayout = next
                }
            }
        }
    }

    @ViewBuilder
    private func postureIdentityBlock(
        posture: (icon: String, tint: Color, title: String),
        countryCode: String,
        locationText: String,
        isDark: Bool
    ) -> some View {
        let iconBoxShape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        let ccShape = RoundedRectangle(cornerRadius: 5, style: .continuous)

        HStack(alignment: .top, spacing: 12) {
            ZStack {
                iconBoxShape
                    .fill(HimalayaColor.segmentedTrack(isDark))
                    .overlay(iconBoxShape.strokeBorder(HimalayaColor.borderSubtle(isDark), lineWidth: 1))
                HimalayaIcon(posture.icon, size: 16)
                    .foregroundStyle(posture.tint)
            }
            .frame(width: 36, height: 36)
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 5) {
                Text(verbatim: posture.title)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(posture.tint == HimalayaColor.textSecondary(isDark) ? HimalayaColor.textPrimary(isDark) : posture.tint)
                    .lineLimit(2)

                HStack(spacing: 7) {
                    Text(verbatim: countryCode)
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundStyle(HimalayaColor.textPrimary(isDark))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(HimalayaColor.segmentedTrack(isDark), in: ccShape)
                        .overlay(ccShape.strokeBorder(HimalayaColor.borderSubtle(isDark), lineWidth: 1))

                    if !locationText.isEmpty {
                        Text(verbatim: locationText)
                            .font(.system(size: 12))
                            .foregroundStyle(HimalayaColor.textSecondary(isDark))
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }

                    if let drift = sentinel.lastDriftSummary, !drift.isEmpty {
                        HimalayaBadge(drift, tone: .amber, leading: .dot(.amber), monospaced: true)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func egressIPControls(isDark: Bool) -> some View {
        let ipText = sentinel.displayEgressIPText
        let ipShape = RoundedRectangle(cornerRadius: 8, style: .continuous)

        HStack(spacing: 6) {
            Text(verbatim: ipText)
                .font(.system(size: 12, weight: .medium, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(HimalayaColor.textPrimary(isDark))
                .padding(.horizontal, 10)
                .frame(height: HimalayaControlHeight.standard)
                .background(HimalayaColor.segmentedTrack(isDark), in: ipShape)
                .overlay(ipShape.strokeBorder(HimalayaColor.borderSubtle(isDark), lineWidth: 1))
                .lineLimit(1)

            if ipText != "—" {
                HimalayaIconButton(
                    systemImage: "doc.on.doc",
                    helpText: l10n.sentinelEgressCopyIPHelp,
                    isConfirmed: sentinel.confirmBadge == .copiedIP
                ) {
                    sentinel.copyEgressIP(l10n: l10n)
                }

                if sentinel.canRevealEgressIP {
                    HimalayaIconButton(
                        systemImage: sentinel.egressMaskPhase.isRevealed ? "eye.slash" : "eye",
                        helpText: sentinel.egressMaskPhase.isRevealed
                            ? l10n.sentinelEgressHideIPHelp
                            : l10n.sentinelEgressRevealIPHelp
                    ) {
                        sentinel.toggleEgressIPMask()
                    }
                }
            }
        }
    }

    // MARK: - Left Column (62%): 3-Row Expandable Leak Audit Ledger (Zero Vacuous Green)

    @ViewBuilder
    private func leakAuditLedgerCard(isDark: Bool) -> some View {
        let leak = sentinel.leakTruthState

        ConcentricCard {
            VStack(alignment: .leading, spacing: 0) {
                dualPathLedgerRow(leak: leak, isDark: isDark)

                HimalayaRowDivider()

                ipv6LedgerRow(leak: leak, isDark: isDark)

                HimalayaRowDivider()

                policyLedgerRow(policy: leak.policy, isDark: isDark)
            }
        }
    }

    @ViewBuilder
    private func dualPathLedgerRow(leak: LeakAuditSnapshot, isDark: Bool) -> some View {
        let dual = leak.dualPath
        let isPending = (dual == .untested || dual.isGatewayManaged)
        let autoExpand: Bool = switch dual {
        case .leaked, .inconclusive: true
        case .untested, .isolated, .gatewayManaged: false
        }
        let isExpanded = autoExpand || manuallyExpandedRows.contains(.dualPath)
        let indicator: LedgerIndicatorStyle = switch dual {
        case .untested, .gatewayManaged: .pendingRing
        case .isolated: .solidDot(HimalayaColor.statusGreen(isDark))
        case .leaked: .solidDot(HimalayaColor.statusRed(isDark))
        case .inconclusive: .solidDot(HimalayaColor.statusAmber(isDark))
        }
        let badgeTone: HimalayaBadgeTone = switch dual {
        case .untested, .gatewayManaged: .accent
        case .isolated: .green
        case .leaked: .red
        case .inconclusive: .amber
        }
        let badgeText = sentinel.isRunningLeakAudit
            ? l10n.sentinelActiveLeakAuditing
            : (dual.isGatewayManaged ? l10n.sentinelStatusUntested : l10n.sentinelLeakDualPathStatusTitle(dual))
        let summaryText: String? = switch dual {
        case .untested, .gatewayManaged:
            nil
        case .isolated(let proxyCC, let directCC):
            "\(proxyCC ?? "—") <-> \(directCC ?? "—")"
        case .leaked(let shared):
            "\(l10n.sentinelDualPathLeaked) (\(shared))"
        case .inconclusive(let reason):
            reason.isEmpty ? nil : reason
        }

        ledgerRowShell(
            key: .dualPath,
            title: l10n.sentinelLeakLedgerDualPath,
            summary: summaryText,
            indicator: indicator,
            badgeText: badgeText,
            badgeTone: badgeTone,
            showInlineTestButton: isPending && !sentinel.isRunningLeakAudit,
            isExpanded: isExpanded,
            isDark: isDark
        ) {
            VStack(alignment: .leading, spacing: 8) {
                if sentinel.lastEgress != nil || leak.directMaskedIP != nil {
                    let proxyDisplay: String = if let egress = sentinel.lastEgress {
                        "\(egress.maskedIP)\(egress.countryCode.map { " (\($0))" } ?? "")"
                    } else {
                        "—"
                    }
                    let directDisplay: String = {
                        if let directIP = leak.directMaskedIP, !directIP.isEmpty {
                            if case .isolated(_, let directCC) = dual, let directCC {
                                return "\(directIP) (\(directCC))"
                            }
                            return directIP
                        }
                        if case .leaked(let shared) = dual {
                            return shared
                        }
                        return "—"
                    }()

                    HStack(spacing: 8) {
                        evidenceIPBox(label: l10n.sentinelLeakEvidenceProxyIP, value: proxyDisplay, isDark: isDark)
                        evidenceIPBox(label: l10n.sentinelLeakEvidenceDirectIP, value: directDisplay, isDark: isDark)
                    }
                } else {
                    Text(l10n.sentinelStatusUntested)
                        .font(.system(size: 11.5))
                        .foregroundStyle(HimalayaColor.textSecondary(isDark))
                }

                if case .leaked = dual {
                    remediationBlock(text: l10n.sentinelLeakDualPathRemediation, isCritical: true, isDark: isDark)
                } else if case .inconclusive(let reason) = dual, !reason.isEmpty {
                    Text(verbatim: reason)
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(HimalayaColor.textSecondary(isDark))
                }
            }
        }
    }

    @ViewBuilder
    private func ipv6LedgerRow(leak: LeakAuditSnapshot, isDark: Bool) -> some View {
        let ipv6 = leak.ipv6
        let isPending: Bool = switch ipv6 {
        case .untested, .passiveNoLocalIPv6, .localInterfaceExposed: true
        case .verifiedClean, .leaked, .inconclusive, .unavailable: false
        }
        let autoExpand: Bool = switch ipv6 {
        case .leaked, .localInterfaceExposed, .inconclusive: true
        case .untested, .passiveNoLocalIPv6, .verifiedClean, .unavailable: false
        }
        let isExpanded = autoExpand || manuallyExpandedRows.contains(.ipv6)
        let indicator: LedgerIndicatorStyle = switch ipv6 {
        case .untested, .passiveNoLocalIPv6: .pendingRing
        case .verifiedClean: .solidDot(HimalayaColor.statusGreen(isDark))
        case .localInterfaceExposed, .inconclusive: .solidDot(HimalayaColor.statusAmber(isDark))
        case .leaked: .solidDot(HimalayaColor.statusRed(isDark))
        case .unavailable: .solidDot(HimalayaColor.textTertiary(isDark))
        }
        let badgeTone: HimalayaBadgeTone = switch ipv6 {
        case .untested, .passiveNoLocalIPv6: .accent
        case .verifiedClean: .green
        case .localInterfaceExposed, .inconclusive: .amber
        case .leaked: .red
        case .unavailable: .neutral
        }
        let badgeText = sentinel.isRunningLeakAudit
            ? l10n.sentinelActiveLeakAuditing
            : l10n.sentinelLeakIPv6StatusTitle(ipv6)
        let summaryText: String? = switch ipv6 {
        case .untested, .passiveNoLocalIPv6, .verifiedClean:
            nil
        case .localInterfaceExposed:
            l10n.sentinelIPv6LocalExposed
        case .leaked(let maskedV6):
            maskedV6
        case .inconclusive(let reason):
            reason.isEmpty ? nil : reason
        case .unavailable:
            l10n.sentinelIPv6Unavailable
        }

        ledgerRowShell(
            key: .ipv6,
            title: l10n.sentinelLeakLedgerIPv6,
            summary: summaryText,
            indicator: indicator,
            badgeText: badgeText,
            badgeTone: badgeTone,
            showInlineTestButton: isPending && !sentinel.isRunningLeakAudit,
            isExpanded: isExpanded,
            isDark: isDark
        ) {
            VStack(alignment: .leading, spacing: 6) {
                switch ipv6 {
                case .leaked(let maskedV6):
                    Text(verbatim: maskedV6)
                        .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(HimalayaColor.statusRed(isDark))
                    remediationBlock(text: l10n.sentinelLeakIPv6Remediation, isCritical: true, isDark: isDark)

                case .localInterfaceExposed:
                    remediationBlock(text: l10n.sentinelLeakIPv6Remediation, isCritical: false, isDark: isDark)

                case .inconclusive(let reason):
                    Text(verbatim: reason.isEmpty ? l10n.sentinelLeakInconclusiveNote : reason)
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(HimalayaColor.textSecondary(isDark))

                case .verifiedClean:
                    Text(l10n.sentinelIPv6CleanDetail)
                        .font(.system(size: 11.5))
                        .foregroundStyle(HimalayaColor.textSecondary(isDark))

                case .unavailable:
                    Text(l10n.sentinelIPv6UnavailableDetail)
                        .font(.system(size: 11.5))
                        .foregroundStyle(HimalayaColor.textSecondary(isDark))

                case .passiveNoLocalIPv6, .untested:
                    Text(l10n.sentinelLeakIPv6StatusTitle(ipv6))
                        .font(.system(size: 11.5))
                        .foregroundStyle(HimalayaColor.textSecondary(isDark))
                }
            }
        }
    }

    @ViewBuilder
    private func policyLedgerRow(policy: ProxyPolicyCheckSnapshot?, isDark: Bool) -> some View {
        let isAllPassed = policy?.isAllPassed ?? false
        let hasIssues = (policy != nil) && !isAllPassed
        let isExpanded = hasIssues || manuallyExpandedRows.contains(.policy)
        let indicator: LedgerIndicatorStyle = if policy == nil {
            .pendingRing
        } else if isAllPassed {
            .solidDot(HimalayaColor.statusGreen(isDark))
        } else {
            .solidDot(HimalayaColor.statusAmber(isDark))
        }
        let badgeTone: HimalayaBadgeTone = if policy == nil {
            .neutral
        } else if isAllPassed {
            .green
        } else {
            .amber
        }
        let badgeText: String = if let policy {
            "\(policy.passedCount)/\(policy.totalCount)"
        } else {
            l10n.sentinelStatusUntested
        }
        let summaryText: String? = if let policy {
            if policy.isAllPassed {
                policy.totalCount == 2
                    ? "QUIC / WebRTC UDP · TUN / Gateway"
                    : "SOCKS5h · QUIC UDP · WebRTC · NO_PROXY"
            } else {
                policy.issues.joined(separator: " · ")
            }
        } else {
            nil
        }
        let gateItems = Self.buildPolicyGates(policy: policy)

        ledgerRowShell(
            key: .policy,
            title: l10n.sentinelLeakLedgerPolicy,
            summary: summaryText,
            indicator: indicator,
            badgeText: badgeText,
            badgeTone: badgeTone,
            showInlineTestButton: false,
            isExpanded: isExpanded,
            isDark: isDark
        ) {
            VStack(alignment: .leading, spacing: 8) {
                if !gateItems.isEmpty {
                    LeakPolicyGateFlowLayout(horizontalSpacing: 6, verticalSpacing: 6) {
                        ForEach(gateItems) { @Sendable gate in
                            PolicyGatePillView(gate: gate)
                        }
                    }
                } else {
                    Text(l10n.sentinelStatusUntested)
                        .font(.system(size: 11.5))
                        .foregroundStyle(HimalayaColor.textSecondary(isDark))
                }
                if hasIssues {
                    remediationBlock(text: l10n.sentinelLeakPolicyRemediation, isCritical: false, isDark: isDark)
                }
            }
        }
    }

    @ViewBuilder
    private func ledgerRowShell<EvidenceContent: View>(
        key: LedgerRowKey,
        title: String,
        summary: String?,
        indicator: LedgerIndicatorStyle,
        badgeText: String,
        badgeTone: HimalayaBadgeTone,
        showInlineTestButton: Bool,
        isExpanded: Bool,
        isDark: Bool,
        @ViewBuilder evidence: () -> EvidenceContent
    ) -> some View {
        let evidenceShape = RoundedRectangle(cornerRadius: 10, style: .continuous)

        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                HStack(spacing: 9) {
                    switch indicator {
                    case .solidDot(let color):
                        Circle()
                            .fill(color)
                            .frame(width: 9, height: 9)
                    case .pendingRing:
                        Circle()
                            .strokeBorder(theme.accent, lineWidth: 1.75)
                            .frame(width: 9, height: 9)
                    }

                    Text(title)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(HimalayaColor.textPrimary(isDark))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .onTapGesture {
                    toggleLedgerRow(key)
                }

                HStack(spacing: 6) {
                    if showInlineTestButton && measuredWidth >= 460 {
                        InlineTestNowButton(title: l10n.sentinelLeakRunNowInline) {
                            sentinel.runActiveLeakAudit()
                        }
                    }

                    HimalayaBadge(badgeText, tone: badgeTone)

                    Button {
                        toggleLedgerRow(key)
                    } label: {
                        HimalayaIcon(isExpanded ? "chevron.up" : "chevron.down", size: 11)
                            .foregroundStyle(HimalayaColor.textTertiary(isDark))
                            .frame(width: 24, height: 24)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(isExpanded ? l10n.hideDetails : l10n.showDetails)
                    .accessibilityLabel(isExpanded ? l10n.hideDetails : l10n.showDetails)
                }
            }

            if let summary, !summary.isEmpty {
                Text(verbatim: summary)
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(HimalayaColor.textSecondary(isDark))
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, 18)
            }

            if showInlineTestButton && measuredWidth < 460 {
                InlineTestNowButton(title: l10n.sentinelLeakRunNowInline) {
                    sentinel.runActiveLeakAudit()
                }
                .padding(.leading, 18)
            }

            if isExpanded {
                VStack(alignment: .leading, spacing: 8) {
                    evidence()
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(HimalayaColor.segmentedTrack(isDark), in: evidenceShape)
                .overlay(evidenceShape.strokeBorder(HimalayaColor.borderSubtle(isDark), lineWidth: 1))
                .padding(.leading, 18)
                .padding(.top, 2)
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 10)
    }

    private func evidenceIPBox(label: String, value: String, isDark: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
        return VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.system(size: 10.5))
                .foregroundStyle(HimalayaColor.textTertiary(isDark))
            Text(verbatim: value)
                .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(HimalayaColor.textPrimary(isDark))
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(HimalayaColor.cardSurface(isDark), in: shape)
        .overlay(shape.strokeBorder(HimalayaColor.borderSubtle(isDark), lineWidth: 1))
    }

    private func remediationBlock(text: String, isCritical: Bool, isDark: Bool) -> some View {
        let color = isCritical ? HimalayaColor.statusRed(isDark) : HimalayaColor.statusAmber(isDark)
        return Text("\(l10n.sentinelLeakEvidenceRemediation): \(text)")
            .font(.system(size: 11.5, weight: .medium))
            .foregroundStyle(color)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func toggleLedgerRow(_ key: LedgerRowKey) {
        HimalayaHaptics.snap()
        withAnimation(HimalayaMotion.fast(reduceMotion: reduceMotion)) {
            if manuallyExpandedRows.contains(key) {
                manuallyExpandedRows.remove(key)
            } else {
                manuallyExpandedRows.insert(key)
            }
        }
    }

    // MARK: - Right Column (38%): Dual Full-IANA Timezone Passport + Localized Event Stream

    @ViewBuilder
    private func rightInspectorColumn(isDark: Bool) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            timezonePassportCard(isDark: isDark)
            eventStreamCard(isDark: isDark)
        }
    }

    @ViewBuilder
    private func timezonePassportCard(isDark: Bool) -> some View {
        let tz = sentinel.timezoneReport
        let now = Date()
        let localClock = TimezoneAlignmentReport.formatClockTime(offsetSeconds: tz.localOffsetSeconds, at: now)
        let localUTC = TimezoneAlignmentReport.formatUTCOffset(tz.localOffsetSeconds)
        let egressClock = tz.egressOffsetSeconds.map { TimezoneAlignmentReport.formatClockTime(offsetSeconds: $0, at: now) } ?? "—"
        let egressUTC = tz.egressOffsetSeconds.map { TimezoneAlignmentReport.formatUTCOffset($0) } ?? "—"
        let egressIANA = tz.egressTimezoneID ?? "—"
        let tzBadge = resolvedTimezoneBadge(status: tz.status, alertEnabled: sentinel.alertOnTimezoneMismatch)

        ConcentricCard {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 6) {
                    HimalayaIcon("clock", size: 12.5)
                        .foregroundStyle(HimalayaColor.textTertiary(isDark))
                        .accessibilityHidden(true)
                    Text(l10n.sentinelTimezoneTileTitle)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(HimalayaColor.textPrimary(isDark))
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    HimalayaBadge(tzBadge.title, tone: tzBadge.tone)
                }

                HStack(alignment: .top, spacing: 0) {
                    timezoneSideColumn(
                        label: l10n.sentinelTimezoneLocalLabel,
                        clock: localClock,
                        utc: localUTC,
                        ianaID: tz.localTimezoneID,
                        isDark: isDark
                    )
                    .padding(.trailing, 10)

                    Rectangle()
                        .fill(HimalayaColor.borderSubtle(isDark))
                        .frame(width: 1, height: 64)

                    timezoneSideColumn(
                        label: l10n.sentinelTimezoneEgressLabel,
                        clock: egressClock,
                        utc: egressUTC,
                        ianaID: egressIANA,
                        isDark: isDark
                    )
                    .padding(.leading, 10)
                }
                .padding(.vertical, 4)

                HimalayaRowDivider()

                HStack(spacing: 8) {
                    Text(l10n.sentinelTimezoneAlertToggle)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(HimalayaColor.textSecondary(isDark))
                        .lineLimit(1)
                        .help(l10n.sentinelTimezoneInfoOnlyHint)
                    Spacer(minLength: 6)
                    Toggle(l10n.sentinelTimezoneAlertToggle, isOn: $alertTimezoneLocalToggle)
                        .labelsHidden()
                        .toggleStyle(HimalayaSwitchToggleStyle())
                        .help(l10n.sentinelTimezoneInfoOnlyHint)
                }
            }
            .padding(4)
        }
    }

    private func timezoneSideColumn(
        label: String,
        clock: String,
        utc: String,
        ianaID: String,
        isDark: Bool
    ) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.system(size: 11))
                .foregroundStyle(HimalayaColor.textTertiary(isDark))
                .lineLimit(1)
            Text(verbatim: clock)
                .font(.system(size: 18, weight: .semibold, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(HimalayaColor.textPrimary(isDark))
                .lineLimit(1)
            Text(verbatim: utc)
                .font(.system(size: 11, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(HimalayaColor.textTertiary(isDark))
                .lineLimit(1)
            Text(verbatim: ianaID)
                .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                .foregroundStyle(HimalayaColor.textSecondary(isDark))
                .lineLimit(1)
                .minimumScaleFactor(0.72)
                .allowsTightening(true)
                .help(ianaID)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func eventStreamCard(isDark: Bool) -> some View {
        let recentEvents = Array(sentinel.events.prefix(6))
        let cardL10n = l10n

        ConcentricCard {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 6) {
                    Text(l10n.sentinelEventsTileTitle)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(HimalayaColor.textPrimary(isDark))
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    if !sentinel.events.isEmpty {
                        Button {
                            HimalayaHaptics.tap()
                            sentinel.clearHistory()
                        } label: {
                            Text(l10n.sentinelClearHistory)
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(HimalayaColor.textTertiary(isDark))
                        }
                        .buttonStyle(.plain)
                    }
                }

                if recentEvents.isEmpty {
                    Text(l10n.sentinelEventsEmpty)
                        .font(.system(size: 12))
                        .foregroundStyle(HimalayaColor.textTertiary(isDark))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 8)
                } else {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(recentEvents) { @Sendable event in
                            LocalizedSentinelEventRow(
                                event: event,
                                message: cardL10n.sentinelEventMessage(for: event.kind),
                                isDark: isDark
                            )
                        }
                    }
                }
            }
            .padding(4)
        }
    }

    // MARK: - Presentation Mapping Helpers

    private func resolvedOverallPosture(isDark: Bool) -> (icon: String, tint: Color, title: String) {
        let leak = sentinel.leakTruthState
        if leak.dualPath.isLeaked {
            return ("exclamationmark.shield.fill", HimalayaColor.statusRed(isDark), l10n.sentinelAlertBannerTitle(for: .dualPathLeak))
        }
        if leak.ipv6.isLeaked {
            return ("exclamationmark.shield.fill", HimalayaColor.statusRed(isDark), l10n.sentinelAlertBannerTitle(for: .ipv6Leak))
        }
        if leak.isAllGreen {
            return ("checkmark.shield.fill", HimalayaColor.statusGreen(isDark), l10n.sentinelEventMessage(for: .activeLeakAuditPassed))
        }
        if case .inconclusive = leak.dualPath {
            return ("shield", HimalayaColor.statusAmber(isDark), l10n.sentinelLeakDualPathStatusTitle(leak.dualPath))
        }
        if case .inconclusive = leak.ipv6 {
            return ("shield", HimalayaColor.statusAmber(isDark), l10n.sentinelLeakIPv6StatusTitle(leak.ipv6))
        }
        if leak.ipv6 == .localInterfaceExposed {
            return ("shield", HimalayaColor.statusAmber(isDark), l10n.sentinelIPv6LocalExposed)
        }
        return ("shield", HimalayaColor.textSecondary(isDark), l10n.sentinelSectionLeakGuard)
    }

    private func resolvedTimezoneBadge(
        status: TimezoneAlignmentStatus,
        alertEnabled: Bool
    ) -> (title: String, tone: HimalayaBadgeTone) {
        switch status {
        case .untested:
            return (l10n.sentinelTimezoneUntested, .neutral)
        case .unavailable:
            return (l10n.sentinelTimezoneUnavailable, .neutral)
        case .aligned:
            return (l10n.sentinelTimezoneAligned, .green)
        case .mismatched(let hours):
            return (l10n.sentinelTimezoneDeltaBadge(hours: hours), alertEnabled ? .amber : .neutral)
        }
    }

    private static func buildPolicyGates(policy: ProxyPolicyCheckSnapshot?) -> [PolicyGatePillItem] {
        guard let policy else { return [] }
        let joined = policy.issues.joined(separator: " ").lowercased()
        if policy.totalCount == 2 {
            let udpOK = !joined.contains("quic") && !joined.contains("udp") && !joined.contains("webrtc")
            let gatewayOK = !joined.contains("gateway") && !joined.contains("tun")
                && policy.passedCount >= (udpOK ? 2 : 1)
            return [
                PolicyGatePillItem(id: "udp", label: "QUIC / WebRTC UDP", passed: udpOK),
                PolicyGatePillItem(id: "gateway", label: "TUN / Gateway", passed: gatewayOK)
            ]
        }
        let socksOK = !joined.contains("socks")
        let quicOK = !joined.contains("quic")
        let webrtcOK = !joined.contains("webrtc")
        let noProxyOK = !joined.contains("no_proxy")
        return [
            PolicyGatePillItem(id: "socks5h", label: "SOCKS5h", passed: socksOK),
            PolicyGatePillItem(id: "quic", label: "QUIC UDP", passed: quicOK),
            PolicyGatePillItem(id: "webrtc", label: "WebRTC", passed: webrtcOK),
            PolicyGatePillItem(id: "noproxy", label: "NO_PROXY", passed: noProxyOK)
        ]
    }
}

private struct InlineTestNowButton: View {
    let title: String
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
        let shape = RoundedRectangle(cornerRadius: 6.5, style: .continuous)

        Button {
            HimalayaHaptics.tap()
            action()
        } label: {
            Text(title)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(HimalayaColor.textPrimary(isDark))
                .fixedSize(horizontal: true, vertical: false)
                .padding(.horizontal, 9)
                .frame(height: 24)
                .background(
                    isHovered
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
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: isHovered)
        .onHover { isHovered = $0 }
        .onChange(of: isFocused) { _, focused in
            isKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
        }
    }
}

private struct PolicyGatePillView: View {
    let gate: PolicyGatePillItem

    nonisolated init(gate: PolicyGatePillItem) {
        self.gate = gate
    }

    var body: some View {
        HimalayaBadge(
            gate.label,
            tone: gate.passed ? .green : .red,
            leading: .symbol(gate.passed ? "checkmark" : "xmark"),
            monospaced: true
        )
    }
}

private struct LeakPolicyGateFlowLayout: Layout {
    let horizontalSpacing: CGFloat
    let verticalSpacing: CGFloat

    nonisolated init(horizontalSpacing: CGFloat = 6, verticalSpacing: CGFloat = 6) {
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

private struct LocalizedSentinelEventRow: View {
    let event: ProxySentinelEvent
    let message: String
    let isDark: Bool

    nonisolated init(event: ProxySentinelEvent, message: String, isDark: Bool) {
        self.event = event
        self.message = message
        self.isDark = isDark
    }

    var body: some View {
        let dotColor: Color = switch event.severity {
        case .healthy: HimalayaColor.statusGreen(isDark)
        case .warning: HimalayaColor.statusAmber(isDark)
        case .critical: HimalayaColor.statusRed(isDark)
        case .neutral: HimalayaColor.textTertiary(isDark)
        }

        HStack(alignment: .top, spacing: 7) {
            Circle()
                .fill(dotColor)
                .frame(width: 6, height: 6)
                .padding(.top, 5)

            Text(verbatim: message)
                .font(.system(size: 11.5))
                .foregroundStyle(HimalayaColor.textSecondary(isDark))
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)

            Text(verbatim: ProxyHubViewModel.formatProbeTimestamp(event.timestamp))
                .font(.system(size: 10.5, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(HimalayaColor.textTertiary(isDark))
                .lineLimit(1)
        }
    }
}
