import HimalayaCore
import HimalayaDesign
import SwiftUI

private enum ProxySubheaderLayoutTier: Equatable, Sendable {
    case wide
    case compact
    case stacked

    static let wideBreakpoint: CGFloat = 620
    static let compactBreakpoint: CGFloat = 470
    static let hysteresisHalfBand: CGFloat = 7

    static func classify(width: CGFloat) -> ProxySubheaderLayoutTier {
        if width >= wideBreakpoint { return .wide }
        if width >= compactBreakpoint { return .compact }
        return .stacked
    }

    static func classify(width: CGFloat, current: ProxySubheaderLayoutTier) -> ProxySubheaderLayoutTier {
        switch current {
        case .wide:
            if width < compactBreakpoint - hysteresisHalfBand { return .stacked }
            if width < wideBreakpoint - hysteresisHalfBand { return .compact }
            return .wide
        case .compact:
            if width >= wideBreakpoint + hysteresisHalfBand { return .wide }
            if width < compactBreakpoint - hysteresisHalfBand { return .stacked }
            return .compact
        case .stacked:
            if width >= wideBreakpoint + hysteresisHalfBand { return .wide }
            if width >= compactBreakpoint + hysteresisHalfBand { return .compact }
            return .stacked
        }
    }
}

public struct ProxyHubModuleView: View {
    @Bindable public var viewModel: ProxyHubViewModel
    @Bindable public var sentinel: ProxySentinelViewModel
    public let l10n: L10n

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var sweepRevealPhase: ProbingRevealPhase = .hidden
    @State private var routeRevealPhase: ProbingRevealPhase = .hidden

    public init(
        viewModel: ProxyHubViewModel,
        sentinel: ProxySentinelViewModel,
        l10n: L10n = L10n(.system)
    ) {
        self.viewModel = viewModel
        self.sentinel = sentinel
        self.l10n = l10n
    }

    public init(viewModel: ProxyHubViewModel, l10n: L10n = L10n(.system)) {
        self.viewModel = viewModel
        self.sentinel = ProxySentinelViewModel(
            proxyHub: viewModel,
            preferencesController: AppPreferencesController(enableDiskPersistence: false),
            enableIO: false,
            autoStartTasks: false
        )
        self.l10n = l10n
    }

    public var body: some View {
        let modeBadge = resolvedConnectionModeBadge()
        let crossTabAlert = resolvedCrossTabAlert()
        let activeSweepRunID = sentinel.activeSweepRunID
        let activeRouteRunID = sentinel.routeTraceState.activeGeneration

        let sectionOptions: [HimalayaSegmentedOption<ProxyWorkspaceSection>] = [
            HimalayaSegmentedOption(.connectivity, title: l10n.sentinelTabConnectivity),
            HimalayaSegmentedOption(.routePath, title: l10n.sentinelTabRoutePath),
            HimalayaSegmentedOption(.leakAudit, title: l10n.sentinelTabLeakAudit)
        ]

        HimalayaPageScaffold(
            moduleKey: WorkspaceModuleID.proxy.rawValue,
            title: l10n.moduleProxy,
            widthPolicy: .workbench
        ) {
            WorkspaceModuleIconView(moduleID: .proxy, size: 20)
        } pinnedSubheader: {
            ProxyWorkspaceSubheaderBar(
                activeSection: $sentinel.activeSection,
                sectionOptions: sectionOptions,
                sentinel: sentinel,
                l10n: l10n,
                showSweepCancel: sweepRevealPhase.isRevealed(for: activeSweepRunID),
                showRouteCancel: routeRevealPhase.isRevealed(for: activeRouteRunID)
            )
        } content: {
            VStack(alignment: .leading, spacing: 14) {
                if !viewModel.hasExplicitConfig {
                    ProxyFirstSetupCardView(
                        viewModel: viewModel,
                        l10n: l10n,
                        onChannelApplied: {
                            sentinel.runConcurrentSweep(trigger: .manual)
                        },
                        onSelectTransparent: {
                            viewModel.setRoutingMode(.direct)
                            sentinel.runConcurrentSweep(trigger: .manual)
                        },
                        onOpenManualConfig: {
                            sentinel.openConfigSheet()
                        }
                    )
                } else if sentinel.activeSection != .leakAudit,
                          let offlineBanner = resolvedOfflineQuickConfigureBanner() {
                    ProxyOfflineQuickConfigureBar(
                        title: offlineBanner.title,
                        endpoint: offlineBanner.endpoint,
                        isWarning: offlineBanner.isWarning,
                        configureTitle: l10n.sentinelConfigureProxy,
                        onConfigure: {
                            sentinel.openConfigSheet()
                        }
                    )
                }

                if sentinel.activeSection != .leakAudit,
                   let errorSummary = resolvedActiveFailureBanner() {
                    HimalayaErrorCardView(
                        summary: errorSummary,
                        showDetailsLabel: l10n.showDetails,
                        hideDetailsLabel: l10n.hideDetails,
                        copyHelpText: l10n.copyAction,
                        retryTitle: l10n.retryAction,
                        isRetrying: isCurrentSectionBusy,
                        onRetry: retryCurrentSection
                    )
                }

                switch sentinel.activeSection {
                case .connectivity:
                    ProxyAIServicesCardView(sentinel: sentinel, l10n: l10n)
                case .routePath:
                    ProxyRoutePathView(sentinel: sentinel, l10n: l10n)
                case .leakAudit:
                    ProxyLeakSentinelCardView(sentinel: sentinel, l10n: l10n)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityIdentifier("proxy.a3.body.right")
        }
        .headerBadge {
            HStack(spacing: 6) {
                HimalayaBadge(
                    modeBadge.text,
                    tone: modeBadge.tone,
                    leading: .dot(modeBadge.dot),
                    isLoading: false,
                    monospaced: true
                )

                if let alert = crossTabAlert {
                    CrossTabAlertCapsuleButton(
                        title: alert.title,
                        tone: alert.tone,
                        helpText: alert.title
                    ) {
                        withAnimation(HimalayaMotion.fast(reduceMotion: reduceMotion)) {
                            sentinel.activeSection = alert.targetSection
                        }
                    }
                }
            }
        }
        .headerSecondary {
            HStack(spacing: 8) {
                if viewModel.profiles.count >= 2 {
                    ProxyHeaderProfileMenuButton(
                        viewModel: viewModel,
                        l10n: l10n
                    )
                }

                HimalayaSecondaryButton(
                    l10n.sentinelConfigureProxy,
                    systemImage: "slider.horizontal.3"
                ) {
                    sentinel.openConfigSheet()
                }
                .help(l10n.sentinelConfigureProxyHelp)
                .accessibilityIdentifier("proxy.a3.header.right")
            }
        }
        .headerOverflowMenu(helpText: l10n.moreActions) {
            let overflowProfiles = viewModel.profiles
            let overflowSelectedID = viewModel.matchedProfile?.id ?? viewModel.activeProfile?.id
            let hubVM = viewModel
            let currentL10n = l10n
            let onSelectProfile: @MainActor @Sendable (UUID) -> Void = { profileID in
                if let switched = hubVM.selectProfile(id: profileID) {
                    HimalayaHaptics.snap()
                    HimalayaToastCenter.shared.show(
                        currentL10n.proxyProfileSwitchedToast(switched.name),
                        tone: .success,
                        deduplicationKey: "proxy.profile.switched"
                    )
                }
            }

            Button(l10n.sentinelConfigureProxy) {
                sentinel.openConfigSheet()
            }

            if overflowProfiles.count >= 2 {
                Divider()
                ForEach(overflowProfiles) { @Sendable profile in
                    ProxyHeaderProfileOptionButton(
                        profile: profile,
                        isSelected: profile.id == overflowSelectedID,
                        onSelect: onSelectProfile
                    )
                }
            }
        }
        .sheet(isPresented: $sentinel.configSheetPhase.isPresented) {
            ProxyConfigSheet(
                proxyHub: viewModel,
                preferencesController: sentinel.preferencesController,
                l10n: l10n
            ) { shouldProbe in
                sentinel.closeConfigSheet(triggerProbe: shouldProbe)
            }
        }
        .sheet(isPresented: $sentinel.targetCatalogSheetPhase.isPresented) {
            ProbeTargetCatalogSheet(sentinel: sentinel, l10n: l10n) {
                sentinel.closeTargetCatalogSheet()
            }
        }
        .task(id: viewModel.hasExplicitConfig) {
            guard !viewModel.hasExplicitConfig,
                  viewModel.discoveredChannels.isEmpty,
                  !viewModel.isScanningChannels else {
                return
            }
            viewModel.refreshDiscoveredChannels()
        }
        .task(id: activeSweepRunID) {
            await updateRevealPhase(
                for: activeSweepRunID,
                currentActiveID: { sentinel.activeSweepRunID },
                assign: { sweepRevealPhase = $0 }
            )
        }
        .task(id: activeRouteRunID) {
            await updateRevealPhase(
                for: activeRouteRunID,
                currentActiveID: { sentinel.routeTraceState.activeGeneration },
                assign: { routeRevealPhase = $0 }
            )
        }
        .onChange(of: viewModel.probeState) { _, _ in
            sentinel.syncLeakSecuritySnapshot()
        }
        .onChange(of: viewModel.hasExplicitConfig) { _, _ in
            sentinel.syncLeakSecuritySnapshot()
        }
    }

    private var isCurrentSectionBusy: Bool {
        switch sentinel.activeSection {
        case .connectivity: return sentinel.isSweeping
        case .routePath: return sentinel.isProbingRoute
        case .leakAudit: return sentinel.isRunningLeakAudit
        }
    }

    private func retryCurrentSection() {
        switch sentinel.activeSection {
        case .connectivity:
            sentinel.runConcurrentSweep(trigger: .manual)
        case .routePath:
            sentinel.startRouteTrace()
        case .leakAudit:
            sentinel.runActiveLeakAudit()
        }
    }

    private func resolvedConnectionModeBadge() -> (text: String, tone: HimalayaBadgeTone, dot: StatusDotTone) {
        if !viewModel.hasExplicitConfig {
            return (l10n.proxySetupBadgeUnconfigured, .neutral, .neutral)
        }
        let label: String = if viewModel.config.routingMode == .direct {
            l10n.routingModeDirectShort
        } else {
            viewModel.endpointDisplayString()
        }

        switch sentinel.alertSnapshot.severity {
        case .critical:
            return (label, .red, .red)
        case .warning:
            return (label, .amber, .amber)
        case .healthy:
            return (label, .green, .green)
        case .neutral:
            if viewModel.config.routingMode == .direct {
                return (label, .neutral, .neutral)
            }
            if let report = viewModel.probeState.displayReport {
                return report.isHealthy ? (label, .green, .green) : (label, .red, .red)
            }
            return (label, .neutral, .neutral)
        }
    }

    private struct OfflineQuickConfigureBanner {
        let title: String
        let endpoint: String
        let isWarning: Bool
    }

    private func resolvedOfflineQuickConfigureBanner() -> OfflineQuickConfigureBanner? {
        guard viewModel.hasExplicitConfig, viewModel.config.routingMode == .externalProxy else {
            return nil
        }
        let endpoint = viewModel.endpointDisplayString()
        if sentinel.alertSnapshot.primaryCause == .proxyHTTPOnly {
            return OfflineQuickConfigureBanner(
                title: l10n.proxyHTTPOnlyBannerTitle,
                endpoint: endpoint,
                isWarning: true
            )
        }
        if sentinel.alertSnapshot.primaryCause == .proxyUnreachable {
            return OfflineQuickConfigureBanner(
                title: l10n.proxyOfflineBannerTitle,
                endpoint: endpoint,
                isWarning: false
            )
        }
        if let report = viewModel.probeState.displayReport, !report.isHealthy {
            return OfflineQuickConfigureBanner(
                title: report.httpOnlyDetected ? l10n.proxyHTTPOnlyBannerTitle : l10n.proxyOfflineBannerTitle,
                endpoint: endpoint,
                isWarning: report.httpOnlyDetected
            )
        }
        return nil
    }

    private struct CrossTabAlertDescriptor {
        let title: String
        let tone: HimalayaBadgeTone
        let targetSection: ProxyWorkspaceSection
    }

    private func resolvedCrossTabAlert() -> CrossTabAlertDescriptor? {
        let snap = sentinel.alertSnapshot
        if let cause = snap.primaryCause, snap.severity == .critical || snap.severity == .warning {
            let tone: HimalayaBadgeTone = snap.severity == .critical ? .red : .amber
            let section: ProxyWorkspaceSection = switch cause {
            case .ipv6Leak, .dualPathLeak, .egressBlockedRegion, .timezoneMismatch:
                .leakAudit
            case .egressRestrictedRegion:
                .routePath
            case .proxyUnreachable, .proxyHTTPOnly, .serviceOutage, .serviceRestricted, .highLatency:
                .connectivity
            }
            // Deduplicated: Ridgeline Open Sanctuary Hero already surfaces the single authoritative
            // posture headline on Tab 01; keep cross-tab alert pill strictly for navigating across tabs.
            if section == .connectivity && sentinel.activeSection == .connectivity {
                return nil
            }
            return CrossTabAlertDescriptor(
                title: l10n.sentinelAlertBannerTitle(for: cause),
                tone: tone,
                targetSection: section
            )
        }

        if let routeReport = sentinel.routeReport, routeReport.verdict.status == .detourDetected {
            return CrossTabAlertDescriptor(
                title: l10n.sentinelRouteVerdictTitle(.detourDetected),
                tone: .amber,
                targetSection: .routePath
            )
        }

        return nil
    }

    private func resolvedActiveFailureBanner() -> String? {
        guard sentinel.lastErrorMessage != nil else { return nil }
        for event in sentinel.events.prefix(3) {
            switch event.kind {
            case .sweepFailed, .routeTraceFailed, .leakAuditFailed:
                return l10n.sentinelEventMessage(for: event.kind)
            default:
                continue
            }
        }
        return nil
    }

    private func updateRevealPhase(
        for runID: UInt64,
        currentActiveID: @MainActor () -> UInt64,
        assign: @MainActor (ProbingRevealPhase) -> Void
    ) async {
        guard runID != 0 else {
            assign(.hidden)
            return
        }
        assign(.waiting(taskID: runID))
        do {
            try await Task.sleep(for: .milliseconds(150))
        } catch {
            return
        }
        if !Task.isCancelled && currentActiveID() == runID {
            assign(.revealed(taskID: runID))
        }
    }
}

// MARK: - Pinned Subheader (Pure Static Tabs + Tab-Scoped Width-Locked Primary CTA)

private struct ProxyWorkspaceSubheaderBar: View {
    @Binding var activeSection: ProxyWorkspaceSection
    let sectionOptions: [HimalayaSegmentedOption<ProxyWorkspaceSection>]
    @Bindable var sentinel: ProxySentinelViewModel
    let l10n: L10n
    let showSweepCancel: Bool
    let showRouteCancel: Bool

    @Environment(\.colorScheme) private var colorScheme
    @State private var layoutTier: ProxySubheaderLayoutTier = .wide
    @State private var hasMeasuredWidth = false

    var body: some View {
        let isDark = colorScheme == .dark
        let hasTrailingControls = activeSection != .leakAudit
        let useStackedLayout = hasTrailingControls && (
            (layoutTier == .stacked)
                || (layoutTier == .compact && activeSection != .connectivity)
        )

        ZStack(alignment: .leading) {
            if useStackedLayout {
                VStack(alignment: .leading, spacing: 8) {
                    HimalayaSegmentedControl(
                        options: sectionOptions,
                        selection: $activeSection
                    )
                    HStack(spacing: 8) {
                        Spacer(minLength: 0)
                        trailingSectionControls(isDark: isDark, isWide: false)
                    }
                    .frame(maxWidth: .infinity, alignment: .trailing)
                }
            } else {
                HStack(spacing: 10) {
                    HimalayaSegmentedControl(
                        options: sectionOptions,
                        selection: $activeSection
                    )

                    Spacer(minLength: 8)

                    trailingSectionControls(isDark: isDark, isWide: layoutTier == .wide)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.width
        } action: { width in
            guard width > 0 else { return }
            let next: ProxySubheaderLayoutTier
            if hasMeasuredWidth {
                next = ProxySubheaderLayoutTier.classify(width: width, current: layoutTier)
            } else {
                hasMeasuredWidth = true
                next = ProxySubheaderLayoutTier.classify(width: width)
            }
            if layoutTier != next {
                layoutTier = next
            }
        }
    }

    @ViewBuilder
    private func trailingSectionControls(isDark: Bool, isWide: Bool) -> some View {
        switch activeSection {
        case .connectivity:
            HStack(spacing: 10) {
                if isWide, let metaText = resolvedSweepMetaText() {
                    Text(verbatim: metaText)
                        .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(HimalayaColor.textTertiary(isDark))
                        .lineLimit(1)
                }

                SentinelSweepActionButton(
                    idleLabel: l10n.sentinelRunSweep,
                    cancelLabel: l10n.sentinelCancelAction,
                    confirmedLabel: l10n.sentinelSweepCompletedShort,
                    idleIcon: "bolt.horizontal.fill",
                    isBusy: sentinel.isSweeping,
                    isCancelingMode: showSweepCancel,
                    isConfirmed: sentinel.confirmBadge == .sweep && !sentinel.isSweeping
                ) {
                    sentinel.toggleSweep(l10n: l10n)
                }
                .help(l10n.sentinelRunSweepHelp)
                .accessibilityIdentifier("proxy.a3.subheader.right")
            }

        case .routePath:
            HStack(spacing: 8) {
                ProxyRouteTargetMenuButton(
                    sentinel: sentinel,
                    l10n: l10n,
                    maxWidth: isWide ? 220 : 152
                )

                SentinelSweepActionButton(
                    idleLabel: l10n.sentinelRouteRefreshButton,
                    cancelLabel: l10n.sentinelCancelAction,
                    confirmedLabel: l10n.sentinelRouteCompletedShort,
                    idleIcon: "point.topleft.down.curvedto.point.bottomright.up",
                    isBusy: sentinel.isProbingRoute,
                    isCancelingMode: showRouteCancel,
                    isConfirmed: sentinel.confirmBadge == .routeTrace && !sentinel.isProbingRoute
                ) {
                    sentinel.inspectRoutePath()
                }
                .help(l10n.sentinelRouteStartTrace)
                .accessibilityIdentifier("proxy.a3.subheader.right")
            }

        case .leakAudit:
            // Deduplicated: Open Sanctuary anchors the single primary CTA on its left reading spine.
            EmptyView()
        }
    }

    private func resolvedSweepMetaText() -> String? {
        if showSweepCancel && sentinel.isSweeping {
            let total = sentinel.enabledTargets.count
            let remaining = sentinel.probingTargetIDs.count
            let done = max(0, total - remaining)
            if total > 0 {
                return "\(l10n.sentinelSweepingShort) (\(done)/\(total))"
            }
            return l10n.sentinelSweepingShort
        }
        guard let settledAt = sentinel.lastSweepSettledAt else { return nil }
        let checkedStr = ProxyHubViewModel.formatProbeTimestamp(settledAt)
        return checkedStr.isEmpty ? nil : l10n.sentinelLastSettledLabel(checkedStr)
    }
}

// MARK: - Progressive-Disclosure Header Profile Switcher (Shown Only When >= 2 Profiles)

private struct ProxyHeaderProfileOptionButton: View {
    let profile: ProxyProfile
    let isSelected: Bool
    let onSelect: @MainActor @Sendable (UUID) -> Void

    nonisolated init(
        profile: ProxyProfile,
        isSelected: Bool,
        onSelect: @escaping @MainActor @Sendable (UUID) -> Void
    ) {
        self.profile = profile
        self.isSelected = isSelected
        self.onSelect = onSelect
    }

    var body: some View {
        Button {
            onSelect(profile.id)
        } label: {
            if isSelected {
                Label(profile.name, systemImage: "checkmark")
            } else {
                Text(verbatim: profile.name)
            }
        }
    }
}

private struct ProxyHeaderProfileMenuButton: View {
    @Bindable var viewModel: ProxyHubViewModel
    let l10n: L10n

    var body: some View {
        let profiles = viewModel.profiles
        let selectedID = viewModel.matchedProfile?.id ?? viewModel.activeProfile?.id
        let currentTitle = viewModel.matchedProfile?.name
            ?? viewModel.activeProfile?.name
            ?? l10n.proxyProfileUnsaved
        let hubVM = viewModel
        let currentL10n = l10n
        let onSelect: @MainActor @Sendable (UUID) -> Void = { profileID in
            guard let switched = hubVM.selectProfile(id: profileID) else { return }
            HimalayaHaptics.snap()
            HimalayaToastCenter.shared.show(
                currentL10n.proxyProfileSwitchedToast(switched.name),
                tone: .success,
                deduplicationKey: "proxy.profile.switched"
            )
        }

        HimalayaMenuButton(currentTitle, truncationMode: .tail, isDisabled: viewModel.activeJob != nil) {
            ForEach(profiles) { @Sendable profile in
                ProxyHeaderProfileOptionButton(
                    profile: profile,
                    isSelected: profile.id == selectedID,
                    onSelect: onSelect
                )
            }
        }
        .frame(minWidth: 108, maxWidth: 168)
        .help(l10n.proxyProfileSwitchHelp)
        .accessibilityLabel(l10n.proxyProfileSwitchHelp)
    }
}

// MARK: - Route Target Selector Menu (VPN Egress / Proxy Host / AI Endpoint)

private struct ProxyRouteTargetMenuItem: Identifiable, Sendable, Equatable {
    let id: String
    let title: String
    let targetKind: RouteTraceTargetKind

    nonisolated init(id: String, title: String, targetKind: RouteTraceTargetKind) {
        self.id = id
        self.title = title
        self.targetKind = targetKind
    }
}

private struct ProxyRouteTargetOptionButton: View {
    let item: ProxyRouteTargetMenuItem
    let onSelect: @MainActor @Sendable (RouteTraceTargetKind) -> Void

    nonisolated init(
        item: ProxyRouteTargetMenuItem,
        onSelect: @escaping @MainActor @Sendable (RouteTraceTargetKind) -> Void
    ) {
        self.item = item
        self.onSelect = onSelect
    }

    var body: some View {
        Button(item.title) {
            onSelect(item.targetKind)
        }
    }
}

private struct ProxyRouteTargetMenuButton: View {
    @Bindable var sentinel: ProxySentinelViewModel
    let l10n: L10n
    let maxWidth: CGFloat

    var body: some View {
        let egressSuffix = sentinel.lastEgress.map { " (\($0.maskedIP))" } ?? ""
        let proxyHostTitle = l10n.sentinelRouteTargetProxyHost
        let customHost = sentinel.customProxyHostText.trimmingCharacters(in: .whitespacesAndNewlines)

        let aiTargets = Array(sentinel.enabledTargets.prefix(5))
        var items: [ProxyRouteTargetMenuItem] = [
            ProxyRouteTargetMenuItem(
                id: "vpn_egress",
                title: "\(l10n.sentinelRouteTargetVPNEgress)\(egressSuffix)",
                targetKind: .vpnEgress
            ),
            ProxyRouteTargetMenuItem(
                id: "proxy_host",
                title: proxyHostTitle,
                targetKind: .proxyHost(customHost)
            )
        ]
        for target in aiTargets {
            items.append(
                ProxyRouteTargetMenuItem(
                    id: "target.\(target.id)",
                    title: "\(l10n.sentinelRouteTargetProbeEndpoint): \(target.hostLabel)",
                    targetKind: .probeTarget(target.urlString)
                )
            )
        }

        let currentTitle = resolvedCurrentTitle(egressSuffix: egressSuffix)
        let onSelect: @MainActor @Sendable (RouteTraceTargetKind) -> Void = { kind in
            sentinel.routeTargetKind = kind
        }

        return HimalayaMenuButton(currentTitle, truncationMode: .tail) {
            ForEach(items) { @Sendable item in
                ProxyRouteTargetOptionButton(item: item, onSelect: onSelect)
            }
        }
        .frame(minWidth: min(132, maxWidth), maxWidth: maxWidth)
        .help(l10n.sentinelRouteTargetLabel)
    }

    private func resolvedCurrentTitle(egressSuffix: String) -> String {
        switch sentinel.routeTargetKind {
        case .vpnEgress:
            return "\(l10n.sentinelRouteTargetVPNEgress)\(egressSuffix)"
        case .proxyHost(let host):
            let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? l10n.sentinelRouteTargetProxyHost : trimmed
        case .probeTarget(let spec):
            return URL(string: spec)?.host ?? spec
        }
    }
}

// MARK: - Clickable Cross-Tab Alert Capsule

private struct CrossTabAlertCapsuleButton: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let title: String
    let tone: HimalayaBadgeTone
    let helpText: String
    let action: () -> Void

    @State private var isHovered = false
    @State private var isKeyboardFocused = false
    @FocusState private var isFocused: Bool

    var body: some View {
        let isDark = colorScheme == .dark
        let increasedContrast = colorSchemeContrast == .increased
        let shape = Capsule(style: .circular)
        let tint: Color = switch tone {
        case .red: HimalayaColor.statusRed(isDark)
        case .amber: HimalayaColor.statusAmber(isDark)
        case .green: HimalayaColor.statusGreen(isDark)
        case .accent, .neutral: HimalayaColor.textSecondary(isDark)
        }
        let bgOpacity: Double = isHovered ? (isDark ? 0.22 : 0.16) : (isDark ? 0.15 : 0.10)
        let strokeOpacity: Double = increasedContrast ? 0.55 : (isDark ? 0.36 : 0.28)

        Button {
            HimalayaHaptics.snap()
            action()
        } label: {
            HStack(spacing: 4) {
                Text(title)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(tint)
                    .lineLimit(1)
                    .truncationMode(.tail)
                HimalayaIcon("arrow.up.right", size: 9.5)
                    .foregroundStyle(tint)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 9)
            .frame(height: HimalayaControlHeight.badge)
            .background(tint.opacity(bgOpacity), in: shape)
            .overlay(
                ZStack {
                    shape.strokeBorder(tint.opacity(strokeOpacity), lineWidth: 1)
                    HimalayaFocusRing(shape: shape, isVisible: isKeyboardFocused)
                }
            )
            .frame(minHeight: HimalayaHitTarget.minimum)
            .contentShape(Rectangle())
        }
        .buttonStyle(HimalayaPressButtonStyle())
        .focusEffectDisabled()
        .focused($isFocused)
        .help(helpText)
        .accessibilityLabel(title)
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: isHovered)
        .onHover { isHovered = $0 }
        .onChange(of: isFocused) { _, focused in
            isKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
        }
    }
}

// MARK: - First-Time Setup Card & Offline Quick-Configure Bar

private struct ProxyFirstSetupCardView: View {
    @Bindable var viewModel: ProxyHubViewModel
    let l10n: L10n
    let onChannelApplied: () -> Void
    let onSelectTransparent: () -> Void
    let onOpenManualConfig: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.himalayaTheme) private var theme
    @State private var useTwoColumns = true

    var body: some View {
        let isDark = colorScheme == .dark
        let accent = theme.accent
        let channels = viewModel.discoveredChannels
        let effectiveTwoColumns = useTwoColumns && channels.count >= 2
        let onSelectChannel: @MainActor @Sendable (DiscoveredProxyChannel) -> Void = { channel in
            viewModel.applyDiscoveredChannel(channel)
            onChannelApplied()
        }

        ConcentricCard {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: "slider.horizontal.3")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(accent)

                    Text(l10n.proxySetupCardTitle)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(HimalayaColor.textPrimary(isDark))
                        .lineLimit(1)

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
                    HStack(spacing: 8) {
                        if viewModel.isScanningChannels {
                            Text(l10n.statusProbing)
                                .font(.system(size: 12))
                                .foregroundStyle(HimalayaColor.textTertiary(isDark))
                                .lineLimit(1)
                            Spacer(minLength: 0)
                        } else {
                            HimalayaPrimaryButton(
                                l10n.proxySetupManualAction,
                                systemImage: "slider.horizontal.3"
                            ) {
                                onOpenManualConfig()
                            }

                            HimalayaSecondaryButton(
                                l10n.proxyModeTransparent
                            ) {
                                onSelectTransparent()
                            }

                            Spacer(minLength: 0)
                        }
                    }
                } else {
                    let columns = effectiveTwoColumns
                        ? [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)]
                        : [GridItem(.flexible(), spacing: 8)]
                    LazyVGrid(columns: columns, spacing: 8) {
                        ForEach(channels) { @Sendable channel in
                            DiscoveredChannelCardButton(
                                channel: channel,
                                isSelected: false,
                                isDark: isDark,
                                accent: accent,
                                l10n: l10n,
                                onSelect: onSelectChannel
                            )
                        }
                    }

                    HStack {
                        Spacer(minLength: 0)
                        HimalayaSecondaryButton(
                            l10n.proxySetupManualAction,
                            systemImage: "slider.horizontal.3"
                        ) {
                            onOpenManualConfig()
                        }
                    }
                }
            }
            .padding(.horizontal, 4)
            .padding(.vertical, 2)
        }
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.width
        } action: { width in
            guard width > 0 else { return }
            if useTwoColumns && width < 473 {
                useTwoColumns = false
            } else if !useTwoColumns && width >= 487 {
                useTwoColumns = true
            }
        }
    }
}

private struct ProxyOfflineQuickConfigureBar: View {
    let title: String
    let endpoint: String
    let isWarning: Bool
    let configureTitle: String
    let onConfigure: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let isDark = colorScheme == .dark
        let tint = isWarning ? HimalayaColor.statusAmber(isDark) : HimalayaColor.statusRed(isDark)
        let shape = RoundedRectangle(cornerRadius: HimalayaRadius.badge, style: .continuous)

        HStack(spacing: 10) {
            Circle()
                .fill(tint)
                .frame(width: 7, height: 7)

            Text(title)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(HimalayaColor.textPrimary(isDark))
                .lineLimit(1)

            Text(verbatim: endpoint)
                .font(.system(size: 12, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(HimalayaColor.textSecondary(isDark))
                .lineLimit(1)
                .truncationMode(.middle)

            Spacer(minLength: 8)

            HimalayaSecondaryButton(
                configureTitle,
                systemImage: "slider.horizontal.3"
            ) {
                onConfigure()
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(tint.opacity(isDark ? 0.12 : 0.06), in: shape)
        .overlay(shape.strokeBorder(tint.opacity(isDark ? 0.32 : 0.22), lineWidth: 1))
    }
}

// MARK: - Width-Locked 34pt Multi-State Action Button (0.0px Shift, 150ms Gate, ~1000ms Non-Blocking Hitstop)

private struct SentinelSweepActionButton: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.himalayaTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let idleLabel: String
    let cancelLabel: String
    let confirmedLabel: String
    let idleIcon: String
    let isBusy: Bool
    let isCancelingMode: Bool
    let isConfirmed: Bool
    let action: () -> Void

    @State private var isHovered = false
    @State private var isKeyboardFocused = false
    @FocusState private var isFocused: Bool

    var body: some View {
        let isDark = colorScheme == .dark
        let shape = RoundedRectangle(cornerRadius: HimalayaRadius.control, style: .continuous)
        let red = HimalayaColor.statusRed(isDark)
        let green = HimalayaColor.statusGreen(isDark)

        let activeLabel: String = if isCancelingMode {
            cancelLabel
        } else if isConfirmed && !isBusy {
            confirmedLabel
        } else {
            idleLabel
        }

        let fillColor: Color = if isCancelingMode {
            red.opacity(isHovered ? (isDark ? 0.22 : 0.15) : (isDark ? 0.14 : 0.10))
        } else if isConfirmed && !isBusy {
            green.opacity(isHovered ? 0.92 : 1.0)
        } else {
            theme.accent.opacity(isHovered ? 0.90 : 1.0)
        }

        let foregroundColor: Color = if isCancelingMode {
            red
        } else if isConfirmed && !isBusy {
            Color.white
        } else {
            theme.accentForeground
        }

        let strokeColor: Color = if isCancelingMode {
            red.opacity(isDark ? 0.38 : 0.30)
        } else {
            Color.white.opacity(isDark ? 0.14 : 0.22)
        }

        Button {
            HimalayaHaptics.tap()
            action()
        } label: {
            HStack(spacing: 0) {
                LeadingIndicatorSlot(
                    idleContent: .symbol(
                        name: isCancelingMode ? "xmark" : idleIcon,
                        size: 12,
                        color: foregroundColor
                    ),
                    isLoading: isBusy && !isCancelingMode,
                    isConfirmed: isConfirmed && !isBusy && !isCancelingMode,
                    checkmarkSize: 12,
                    checkmarkColor: Color.white,
                    spinnerTint: foregroundColor,
                    trailingSpacing: 6
                )

                ZStack {
                    Text(idleLabel)
                        .font(.system(size: 13, weight: .semibold))
                        .fixedSize(horizontal: true, vertical: false)
                        .hidden()
                    Text(cancelLabel)
                        .font(.system(size: 13, weight: .semibold))
                        .fixedSize(horizontal: true, vertical: false)
                        .hidden()
                    Text(confirmedLabel)
                        .font(.system(size: 13, weight: .semibold))
                        .fixedSize(horizontal: true, vertical: false)
                        .hidden()

                    Text(activeLabel)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(foregroundColor)
                        .fixedSize(horizontal: true, vertical: false)
                }
            }
            .padding(.horizontal, 13)
            .frame(height: HimalayaControlHeight.standard)
            .background(fillColor, in: shape)
            .overlay(
                ZStack {
                    shape.strokeBorder(strokeColor, lineWidth: 1)
                    HimalayaFocusRing(
                        shape: shape,
                        isVisible: isKeyboardFocused,
                        isSolidSurface: !isCancelingMode
                    )
                }
            )
            .frame(minHeight: HimalayaHitTarget.minimum)
            .contentShape(Rectangle())
        }
        .buttonStyle(HimalayaPressButtonStyle())
        .focusEffectDisabled()
        .focused($isFocused)
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: isHovered)
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: isCancelingMode)
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: isConfirmed)
        .onHover { isHovered = $0 }
        .onChange(of: isFocused) { _, focused in
            isKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
        }
    }
}
