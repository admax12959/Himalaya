import AppKit
import HimalayaCore
import HimalayaDesign
import SwiftUI

/// Tab 02 · Full-Width 2D Vector Route Map + Metro Route-Spine Waterfall Hop Table
/// + Compact Conditional Fake-IP / Direct Proxy-Host Trace Bar.
internal struct ProxyRoutePathView: View {
    @Bindable var sentinel: ProxySentinelViewModel
    let l10n: L10n

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.himalayaTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var tableLayout: RouteTableLayoutTier = .wideTable
    @State private var hasMeasuredWidth = false
    @State private var expandPrivateHops = false
    @State private var expandSilentHops = false
    @State private var expandedHopNumbers: Set<Int> = []
    @State private var focusedHopNumber: Int? = nil
    @State private var hoveredPublicHopNumber: Int? = nil
    @State private var showHostValidationError = false
    @State private var hostValidationTask: Task<Void, Never>? = nil
    @FocusState private var isProxyHostFieldFocused: Bool

    var body: some View {
        let isDark = colorScheme == .dark
        let accentColor = theme.accent
        let report = sentinel.routeReport
        let snapshot = sentinel.lastRoutePath
        let egress = sentinel.lastEgress
        let isNarrow = (tableLayout == .narrowRows)
        let isProxyHostTarget: Bool = {
            if case .proxyHost = sentinel.routeTargetKind { return true }
            return false
        }()
        let isFakeIPOrTUNStopped = (report?.earlyStoppedReason == .fakeIPHop)
            || (report?.verdict.status == .tunEncapsulated)

        let mapNodes = RoutePathPresentationBuilder.buildMapNodes(
            report: report, snapshot: snapshot, egress: egress, l10n: l10n
        )
        let mapTone = RoutePathPresentationBuilder.resolvedMapTone(report: report, snapshot: snapshot)
        let mapHeadline = RoutePathPresentationBuilder.resolvedMapHeadline(
            report: report, snapshot: snapshot, isTracing: sentinel.isProbingRoute, l10n: l10n
        )
        let mapMetrics = RoutePathPresentationBuilder.resolvedMapMetrics(report: report, snapshot: snapshot)

        VStack(alignment: .leading, spacing: 12) {
            if isProxyHostTarget || isFakeIPOrTUNStopped {
                compactDirectTraceBar(
                    isFakeIPTrigger: isFakeIPOrTUNStopped,
                    isNarrow: isNarrow,
                    isDark: isDark
                )
            }

            // Full-width 2D Web Mercator Vector Route Map (Hero)
            RouteMapView(
                nodes: mapNodes,
                verdictHeadline: mapHeadline,
                metricSummary: mapMetrics,
                tone: mapTone,
                focusedHopNumber: focusedHopNumber,
                hoveredHopNumber: hoveredPublicHopNumber,
                isNarrow: isNarrow,
                isTracing: sentinel.isProbingRoute,
                l10n: l10n,
                onSelectNode: { node in
                    withAnimation(HimalayaMotion.fast(reduceMotion: reduceMotion)) {
                        focusedHopNumber = node.hopNumber
                        if let hopNum = node.hopNumber {
                            expandedHopNumbers.insert(hopNum)
                        }
                    }
                }
            )

            // Metro Route-Spine Waterfall Hop Table (Never hidden just for TUN topology)
            if let report, !report.hops.isEmpty {
                waterfallHopsCard(
                    report: report,
                    snapshot: snapshot,
                    isNarrow: isNarrow,
                    isDark: isDark,
                    accentColor: accentColor
                )
            } else if let snapshot, !snapshot.hops.isEmpty {
                anchorTopologyFallbackCard(snapshot: snapshot, isDark: isDark)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: CGFloat.self) { @Sendable proxy in
            proxy.size.width
        } action: { width in
            guard width > 0 else { return }
            let next: RouteTableLayoutTier
            if hasMeasuredWidth {
                next = RouteTableLayoutTier.classify(width: width, current: tableLayout)
            } else {
                hasMeasuredWidth = true
                next = RouteTableLayoutTier.classify(width: width)
            }
            if tableLayout != next { tableLayout = next }
        }
        .onDisappear {
            hostValidationTask?.cancel()
            hostValidationTask = nil
        }
        .onChange(of: sentinel.routeReport?.capturedAt) { _, _ in
            hoveredPublicHopNumber = nil
            expandPrivateHops = false
            expandSilentHops = false
            expandedHopNumbers.removeAll()
            focusedHopNumber = nil
        }
    }

    // MARK: - Single-Line Fake-IP / Direct Proxy-Host Trace Bar (350ms Coyote Validation)

    @ViewBuilder
    private func compactDirectTraceBar(
        isFakeIPTrigger: Bool,
        isNarrow: Bool,
        isDark: Bool
    ) -> some View {
        let trimmed = sentinel.customProxyHostText.trimmingCharacters(in: .whitespacesAndNewlines)
        let isValidHost = !trimmed.isEmpty && OfflineCarrierClassifier.validateTracerouteTargetHost(trimmed) != nil
        let showError = showHostValidationError && !trimmed.isEmpty && !isValidHost

        let leadingTitle = Group {
            if isFakeIPTrigger {
                HimalayaBadge(l10n.routeFakeIPTag, tone: .amber, monospaced: true)
            } else {
                Text(l10n.sentinelRouteTargetProxyHost)
                    .font(.system(size: isNarrow ? 12 : 12.5, weight: isNarrow ? .semibold : .medium))
                    .foregroundStyle(HimalayaColor.textPrimary(isDark))
                    .lineLimit(1)
            }
        }

        let hostField = TextField(l10n.sentinelRouteProxyHostPlaceholder, text: $sentinel.customProxyHostText)
            .autocorrectionDisabled(true)
            .font(.system(size: 12.5, design: .monospaced))
            .himalayaInputChrome(isError: showError, isWarning: false)
            .focused($isProxyHostFieldFocused)
            .accessibilityLabel(l10n.sentinelRouteTargetProxyHost)
            .onSubmit { submitDirectTrace(trimmed: trimmed, isValidHost: isValidHost) }

        let traceButton = HimalayaSecondaryButton(
            l10n.routeDirectTraceAction,
            systemImage: "point.topleft.down.curvedto.point.bottomright.up",
            isDisabled: !isValidHost || sentinel.isProbingRoute
        ) {
            submitDirectTrace(trimmed: trimmed, isValidHost: isValidHost)
        }

        ConcentricCard {
            if isNarrow {
                VStack(alignment: .leading, spacing: 8) {
                    leadingTitle
                    HStack(spacing: 8) {
                        hostField.frame(maxWidth: .infinity)
                        traceButton
                    }
                }
                .padding(.horizontal, 4)
            } else {
                HStack(spacing: 10) {
                    leadingTitle
                    hostField.frame(minWidth: 200, maxWidth: 320)
                    traceButton
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 4)
            }
        }
        .onChange(of: sentinel.customProxyHostText) { _, newValue in
            let nextTrimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if case .proxyHost = sentinel.routeTargetKind {
                sentinel.routeTargetKind = .proxyHost(nextTrimmed)
            }
            showHostValidationError = false
            hostValidationTask?.cancel()
            guard !nextTrimmed.isEmpty else { return }
            hostValidationTask = Task { @MainActor in
                do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
                guard !Task.isCancelled else { return }
                showHostValidationError = true
            }
        }
        .onChange(of: isProxyHostFieldFocused) { _, focused in
            if !focused && !trimmed.isEmpty { showHostValidationError = true }
        }
    }

    private func submitDirectTrace(trimmed: String, isValidHost: Bool) {
        showHostValidationError = true
        guard isValidHost else { return }
        sentinel.startRouteTrace(target: .proxyHost(trimmed))
    }

    // MARK: - Metro Route-Spine Waterfall ΔRTT Hop Table

    @ViewBuilder
    private func waterfallHopsCard(
        report: RouteTraceReport,
        snapshot: ProxyRoutePathSnapshot?,
        isNarrow: Bool,
        isDark: Bool,
        accentColor: Color
    ) -> some View {
        let displayEntries = RoutePathPresentationBuilder.buildDisplayEntries(
            report: report, expandPrivate: expandPrivateHops, expandSilent: expandSilentHops
        )
        let targetHeaderMeta = RoutePathPresentationBuilder.targetHeaderMeta(report: report, snapshot: snapshot)
        let cardL10n = l10n
        let rowContext = HopRowContext(
            isNarrow: isNarrow,
            maxRttMs: max(100.0, report.hops.compactMap(\.rttMs).max() ?? 100.0),
            focusedHopNumber: focusedHopNumber,
            expandedHopNumbers: expandedHopNumbers,
            l10n: cardL10n,
            isDark: isDark,
            accentColor: accentColor,
            onTogglePrivate: {
                withAnimation(HimalayaMotion.fast(reduceMotion: reduceMotion)) { expandPrivateHops.toggle() }
            },
            onToggleSilent: {
                withAnimation(HimalayaMotion.fast(reduceMotion: reduceMotion)) { expandSilentHops.toggle() }
            },
            onCopyIP: { ip in
                let pb = NSPasteboard.general
                pb.clearContents()
                pb.setString(ip, forType: .string)
                HimalayaToastCenter.shared.show(
                    "\(cardL10n.sentinelRouteCopiedIPToast): \(ip)",
                    tone: .success,
                    deduplicationKey: "proxy.route.copy.ip"
                )
            },
            onSelectRow: { hopNum in
                withAnimation(HimalayaMotion.fast(reduceMotion: reduceMotion)) {
                    focusedHopNumber = hopNum
                    if expandedHopNumbers.contains(hopNum) {
                        expandedHopNumbers.remove(hopNum)
                    } else {
                        expandedHopNumbers.insert(hopNum)
                    }
                }
            },
            onHoverPublicHop: { hopNum, hovering in
                if hovering {
                    if hoveredPublicHopNumber != hopNum { hoveredPublicHopNumber = hopNum }
                } else if hoveredPublicHopNumber == hopNum {
                    hoveredPublicHopNumber = nil
                }
            }
        )

        ConcentricCard {
            VStack(alignment: .leading, spacing: 8) {
                if !targetHeaderMeta.isEmpty || sentinel.isProbingRoute {
                    HStack(spacing: 8) {
                        if !targetHeaderMeta.isEmpty {
                            Text(verbatim: targetHeaderMeta)
                                .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                                .monospacedDigit()
                                .foregroundStyle(HimalayaColor.textSecondary(isDark))
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        Spacer(minLength: 8)
                        if sentinel.isProbingRoute {
                            HimalayaBadge(
                                "\(l10n.sentinelRouteTracingShort) #\(report.hops.count)",
                                tone: .accent,
                                monospaced: true
                            )
                        }
                    }
                    .padding(.horizontal, 6)
                    .padding(.top, 2)
                }

                if !isNarrow {
                    wideFiveColumnHeader(isDark: isDark)
                }
                HimalayaRowDivider()

                VStack(spacing: 0) {
                    ForEach(displayEntries) { @Sendable entry in
                        RouteHopDisplayItemView(entry: entry, ctx: rowContext)
                    }
                }
            }
            .padding(2)
        }
    }

    private func wideFiveColumnHeader(isDark: Bool) -> some View {
        HStack(spacing: 8) {
            Color.clear.frame(width: 16, height: 1)
            Text("#").frame(width: 24, alignment: .leading)
            Text(l10n.routeTableColIPShort).frame(width: 126, alignment: .leading)
            Text(l10n.routeTableColLocation).frame(maxWidth: .infinity, alignment: .leading)
            Text(l10n.routeTableColLineShort).frame(width: 112, alignment: .leading)
            Text("\(l10n.sentinelRouteTableColDelta) / \(l10n.sentinelRouteTableColRTT)")
                .frame(width: 184, alignment: .trailing)
        }
        .font(.system(size: 11, weight: .medium))
        .foregroundStyle(HimalayaColor.textTertiary(isDark))
        .padding(.horizontal, 6)
        .padding(.top, 2)
    }

    // MARK: - Compact Logical Anchor Fallback (Before First Traceroute)

    @ViewBuilder
    private func anchorTopologyFallbackCard(snapshot: ProxyRoutePathSnapshot, isDark: Bool) -> some View {
        let hops = snapshot.hops
        ConcentricCard {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    HimalayaBadge(l10n.sentinelTopologyTitle(snapshot.topology), tone: .neutral, leading: .dot(.green))
                    Spacer(minLength: 8)
                    if let colo = snapshot.edgeColoCode {
                        HimalayaBadge("POP \(colo)", tone: .neutral, monospaced: true)
                    }
                    if let tls = snapshot.tlsVersion {
                        HimalayaBadge(tls, tone: .neutral, monospaced: true)
                    }
                }
                .padding(.horizontal, 4)

                HimalayaRowDivider()

                VStack(spacing: 4) {
                    ForEach(hops) { @Sendable hop in
                        LogicalAnchorHopRow(hop: hop, isDark: isDark)
                    }
                }
            }
            .padding(2)
        }
    }
}

// MARK: - Nonisolated Vertical Route Spine Shapes (Zero Canvas, DisplayLink-Safe)

private struct RouteSpineConnectorShape: Shape {
    let hasTop: Bool
    let hasBottom: Bool
    let nodeCenterY: CGFloat
    let dotClearance: CGFloat

    nonisolated func path(in rect: CGRect) -> Path {
        var path = Path()
        let x = rect.midX
        let cy = min(max(6, nodeCenterY), max(6, rect.height - 6))
        if hasTop, cy - dotClearance > rect.minY {
            path.move(to: CGPoint(x: x, y: rect.minY))
            path.addLine(to: CGPoint(x: x, y: cy - dotClearance))
        }
        if hasBottom, rect.maxY > cy + dotClearance {
            path.move(to: CGPoint(x: x, y: cy + dotClearance))
            path.addLine(to: CGPoint(x: x, y: rect.maxY))
        }
        return path
    }
}

private struct RouteSpineRailView: View {
    let style: RouteSpineStyle
    let isFirst: Bool
    let isLast: Bool
    let isFocused: Bool
    let nodeCenterY: CGFloat
    let isDark: Bool
    let accentColor: Color

    var body: some View {
        let (dotColor, connectorColor) = resolvedSpineColors()
        let isSilent = (style == .silent)
        let isDestination: Bool = {
            if case .destination = style { return true }
            return false
        }()

        ZStack(alignment: .top) {
            RouteSpineConnectorShape(
                hasTop: !isFirst,
                hasBottom: !isLast,
                nodeCenterY: nodeCenterY,
                dotClearance: isDestination ? 6.5 : 4.5
            )
            .stroke(
                connectorColor,
                style: StrokeStyle(lineWidth: 1.5, lineCap: .round, dash: isSilent ? [2.5, 2.5] : [])
            )

            // Semantic node dot centered at nodeCenterY
            ZStack {
                if isDestination {
                    Circle().strokeBorder(dotColor, lineWidth: 1.6).frame(width: 12, height: 12)
                    Circle().fill(dotColor).frame(width: 5.5, height: 5.5)
                } else if isSilent {
                    Circle().strokeBorder(dotColor, lineWidth: 1.3).frame(width: 6, height: 6)
                } else {
                    if isFocused {
                        Circle().fill(accentColor.opacity(0.24)).frame(width: 13, height: 13)
                    }
                    let size: CGFloat = style == .localAccess ? 6 : 7
                    Circle().fill(isFocused ? accentColor : dotColor).frame(width: size, height: size)
                }
            }
            .frame(width: 16, height: 16)
            .position(x: 8, y: nodeCenterY)
        }
        .frame(width: 16)
        .frame(maxHeight: .infinity)
        .allowsHitTesting(false)
    }

    private func resolvedSpineColors() -> (dot: Color, connector: Color) {
        switch style {
        case .localAccess:
            return (HimalayaColor.textTertiary(isDark), HimalayaColor.borderControl(isDark))
        case .silent:
            let c = HimalayaColor.textTertiary(isDark)
            return (c.opacity(0.65), c.opacity(0.45))
        case .premiumBackbone:
            let c = HimalayaColor.statusGreen(isDark)
            return (c, c.opacity(isDark ? 0.36 : 0.30))
        case .highLatency:
            let c = HimalayaColor.statusAmber(isDark)
            return (c, c.opacity(isDark ? 0.40 : 0.34))
        case .detour:
            let c = HimalayaColor.statusRed(isDark)
            return (c, c.opacity(isDark ? 0.42 : 0.34))
        case .destination(let isDetour):
            let c = isDetour ? HimalayaColor.statusRed(isDark) : HimalayaColor.statusGreen(isDark)
            return (c, c.opacity(isDark ? 0.42 : 0.34))
        case .standard:
            return (isFocused ? accentColor : HimalayaColor.textSecondary(isDark), HimalayaColor.borderControl(isDark))
        }
    }
}

// MARK: - Compact 1-2 Char Milestone Tag

private struct RouteMilestoneTag: View {
    let text: String
    let color: Color
    let isDark: Bool

    nonisolated init(_ text: String, color: Color, isDark: Bool) {
        self.text = text
        self.color = color
        self.isDark = isDark
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 4, style: .continuous)
        Text(verbatim: text)
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(color)
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .padding(.horizontal, 5)
            .frame(height: 17)
            .background(color.opacity(isDark ? 0.16 : 0.11), in: shape)
            .overlay(shape.strokeBorder(color.opacity(isDark ? 0.34 : 0.26), lineWidth: 0.75))
    }
}

// MARK: - Hop Display Row (Unified Route Spine Shell + Wide 5-Col / Narrow 2-Line + Telemetry Drawer)

private struct HopRowContext: Sendable {
    let isNarrow: Bool
    let maxRttMs: Double
    let focusedHopNumber: Int?
    let expandedHopNumbers: Set<Int>
    let l10n: L10n
    let isDark: Bool
    let accentColor: Color
    let onTogglePrivate: @MainActor @Sendable () -> Void
    let onToggleSilent: @MainActor @Sendable () -> Void
    let onCopyIP: @MainActor @Sendable (String) -> Void
    let onSelectRow: @MainActor @Sendable (Int) -> Void
    let onHoverPublicHop: @MainActor @Sendable (Int, Bool) -> Void
}

private struct RouteHopDisplayItemView: View {
    let entry: HopDisplayEntry
    let ctx: HopRowContext

    nonisolated init(entry: HopDisplayEntry, ctx: HopRowContext) {
        self.entry = entry
        self.ctx = ctx
    }

    var body: some View {
        VStack(spacing: 0) {
            if !entry.isFirst {
                HimalayaRowDivider().padding(.leading, 26)
            }

            switch entry.kind {
            case .privateGroup(let fromHop, let toHop, let count, let rttMs, let expanded):
                collapsedGroupRow(
                    rangeText: String(format: "%02d-%02d", fromHop, toHop),
                    summaryText: ctx.l10n.routePrivateGroupSummary(count: count, rttMs: rttMs),
                    chevronName: expanded ? "chevron.up" : "chevron.down",
                    helpText: ctx.l10n.routePrivateGroupToggleHelp,
                    action: ctx.onTogglePrivate
                )

            case .foldedSilent(let fromHop, let toHop, let count):
                let summary = ctx.l10n.sentinelRouteSilentHopsCollapsed(count: count)
                collapsedGroupRow(
                    rangeText: String(format: "%02d-%02d", fromHop, toHop),
                    summaryText: summary,
                    chevronName: "chevron.down",
                    helpText: summary,
                    action: ctx.onToggleSilent
                )

            case .hop(let hop, let milestones, let coordinate, let distanceKm):
                hopRow(
                    hop: hop,
                    milestones: milestones,
                    coordinate: coordinate,
                    distanceKm: distanceKm,
                    isFocused: ctx.focusedHopNumber == hop.hop,
                    isExpanded: ctx.expandedHopNumbers.contains(hop.hop)
                )
            }
        }
    }

    @ViewBuilder
    private func collapsedGroupRow(
        rangeText: String,
        summaryText: String,
        chevronName: String,
        helpText: String,
        action: @escaping @MainActor @Sendable () -> Void
    ) -> some View {
        Button {
            HimalayaHaptics.snap()
            action()
        } label: {
            HStack(spacing: 8) {
                RouteSpineRailView(
                    style: entry.spineStyle,
                    isFirst: entry.isFirst,
                    isLast: entry.isLast,
                    isFocused: false,
                    nodeCenterY: 17,
                    isDark: ctx.isDark,
                    accentColor: ctx.accentColor
                )

                Text(verbatim: rangeText)
                    .font(.system(size: 11.5, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(HimalayaColor.textTertiary(ctx.isDark))
                    .frame(width: 44, alignment: .leading)

                Text(verbatim: summaryText)
                    .font(.system(size: 11.5, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(HimalayaColor.textSecondary(ctx.isDark))
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer(minLength: 6)

                HimalayaIcon(chevronName, size: 10.5)
                    .foregroundStyle(HimalayaColor.textTertiary(ctx.isDark))
            }
            .padding(.horizontal, 6)
            .frame(minHeight: 34)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(helpText)
    }

    @ViewBuilder
    private func hopRow(
        hop: TracerouteHop,
        milestones: RouteHopMilestones,
        coordinate: GlobeCoordinate?,
        distanceKm: Double?,
        isFocused: Bool,
        isExpanded: Bool
    ) -> some View {
        let ipText = hop.isSilent ? "* * *" : (hop.ip ?? "* * *")
        let isPublicHop = !hop.isSilent && !hop.isPrivateOrFakeIP
        let milestoneBadges = RoutePathPresentationBuilder.resolvedMilestoneTags(
            milestones: milestones, l10n: ctx.l10n, isDark: ctx.isDark, accentColor: ctx.accentColor
        )
        let rowBg: Color = if isFocused {
            ctx.accentColor.opacity(ctx.isDark ? 0.12 : 0.07)
        } else if hop.isDetour {
            HimalayaColor.statusRed(ctx.isDark).opacity(ctx.isDark ? 0.10 : 0.05)
        } else {
            Color.clear
        }

        HStack(alignment: .top, spacing: ctx.isNarrow ? 6 : 8) {
            RouteSpineRailView(
                style: entry.spineStyle,
                isFirst: entry.isFirst,
                isLast: entry.isLast,
                isFocused: isFocused,
                nodeCenterY: 18,
                isDark: ctx.isDark,
                accentColor: ctx.accentColor
            )

            VStack(alignment: .leading, spacing: 0) {
                Group {
                    if ctx.isNarrow {
                        narrowHopContent(
                            hop: hop, ipText: ipText, milestoneBadges: milestoneBadges, isFocused: isFocused
                        )
                    } else {
                        wideFiveColumnContent(
                            hop: hop, ipText: ipText, milestones: milestones,
                            milestoneBadges: milestoneBadges, isFocused: isFocused
                        )
                    }
                }
                .padding(.vertical, 8)
                .contentShape(Rectangle())
                .onTapGesture {
                    guard !hop.isSilent else { return }
                    HimalayaHaptics.snap()
                    ctx.onSelectRow(hop.hop)
                }
                .help(hop.isSilent ? "" : ctx.l10n.sentinelRouteExpandRDNSHelp)

                if isExpanded && !hop.isSilent {
                    hopDetailDrawer(hop: hop, coordinate: coordinate, distanceKm: distanceKm)
                        .padding(.bottom, 6)
                }
            }
        }
        .padding(.horizontal, 6)
        .background(rowBg)
        .onHover { hovering in
            guard isPublicHop else { return }
            ctx.onHoverPublicHop(hop.hop, hovering)
        }
    }

    @ViewBuilder
    private func wideFiveColumnContent(
        hop: TracerouteHop,
        ipText: String,
        milestones: RouteHopMilestones,
        milestoneBadges: [RouteMilestoneBadgeSpec],
        isFocused: Bool
    ) -> some View {
        let isDark = ctx.isDark
        let locationAndASN = RoutePathPresentationBuilder.formattedLocationAndASN(hop: hop, l10n: ctx.l10n)
        let rttInt = hop.rttMs.map { Int($0.rounded()) }
        let deltaInt = hop.deltaRttMs.map { max(0, Int($0.rounded())) }
        let fractions = RoutePathPresentationBuilder.waterfallFractions(hop: hop, maxRttMs: ctx.maxRttMs)
        let barColor: Color = hop.isDetour
            ? HimalayaColor.statusRed(isDark)
            : ((milestones.isBottleneck || hop.isBottleneck) ? HimalayaColor.statusAmber(isDark) : HimalayaColor.statusGreen(isDark))

        HStack(spacing: 8) {
            // Col 1: #
            Text(verbatim: String(format: "%02d", hop.hop))
                .font(.system(size: 11.5, weight: isFocused ? .semibold : .regular, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(isFocused ? ctx.accentColor : HimalayaColor.textTertiary(isDark))
                .frame(width: 24, alignment: .leading)

            // Col 2: IP
            if let ip = hop.ip, !hop.isSilent {
                Button {
                    HimalayaHaptics.tap()
                    ctx.onCopyIP(ip)
                } label: {
                    Text(verbatim: ip)
                        .font(.system(size: 12, weight: .medium, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(HimalayaColor.textPrimary(isDark))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .buttonStyle(.plain)
                .help(ctx.l10n.sentinelRouteCopyIPHelp)
                .frame(width: 126, alignment: .leading)
            } else {
                Text(verbatim: ipText)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(HimalayaColor.textTertiary(isDark))
                    .lineLimit(1)
                    .frame(width: 126, alignment: .leading)
            }

            // Col 3: Localized Location / ASN + Precision 1-2 Char Milestone Tags
            HStack(spacing: 5) {
                Text(verbatim: locationAndASN.isEmpty ? "—" : locationAndASN)
                    .font(.system(size: 11.5))
                    .foregroundStyle(locationAndASN.isEmpty ? HimalayaColor.textTertiary(isDark) : HimalayaColor.textSecondary(isDark))
                    .lineLimit(1)
                    .truncationMode(.tail)

                if !milestoneBadges.isEmpty {
                    HStack(spacing: 4) {
                        milestoneTagStrip(milestoneBadges)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            // Col 4: Carrier Line
            HStack(spacing: 4) {
                carrierAndLossBadges(for: hop)
            }
            .frame(width: 112, alignment: .leading)

            // Col 5: ΔRTT / Cumulative RTT Waterfall
            if let rttInt {
                HStack(spacing: 6) {
                    WaterfallDeltaBar(
                        prevFraction: fractions.prev,
                        deltaFraction: fractions.delta,
                        deltaColor: barColor,
                        isDark: isDark
                    )
                    .frame(width: 70, height: 7)

                    Text(verbatim: deltaInt.map { "+\($0)ms" } ?? "—")
                        .font(.system(size: 11, weight: (hop.isDetour || milestones.isBottleneck) ? .semibold : .regular, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(
                            hop.isDetour
                                ? HimalayaColor.statusRed(isDark)
                                : (milestones.isBottleneck ? HimalayaColor.statusAmber(isDark) : HimalayaColor.textSecondary(isDark))
                        )
                        .frame(width: 50, alignment: .trailing)

                    Text(verbatim: "\(rttInt)ms")
                        .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(HimalayaColor.textPrimary(isDark))
                        .frame(width: 48, alignment: .trailing)
                }
                .frame(width: 184, alignment: .trailing)
            } else {
                Text(verbatim: "* * *")
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(HimalayaColor.textTertiary(isDark))
                    .frame(width: 184, alignment: .trailing)
            }
        }
    }

    @ViewBuilder
    private func narrowHopContent(
        hop: TracerouteHop,
        ipText: String,
        milestoneBadges: [RouteMilestoneBadgeSpec],
        isFocused: Bool
    ) -> some View {
        let isDark = ctx.isDark
        let localizedLoc = RoutePathPresentationBuilder.localizedHopLocation(hop: hop, l10n: ctx.l10n)
        let asnOrg = RoutePathPresentationBuilder.formattedASNOrg(hop: hop)

        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(verbatim: String(format: "%02d", hop.hop))
                    .font(.system(size: 11, weight: isFocused ? .semibold : .regular, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(isFocused ? ctx.accentColor : HimalayaColor.textTertiary(isDark))
                if let localizedLoc, !localizedLoc.isEmpty {
                    Text(verbatim: localizedLoc)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(HimalayaColor.textPrimary(isDark))
                        .lineLimit(1)
                }
                Text(verbatim: ipText)
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(HimalayaColor.textSecondary(isDark))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 4)
                Text(verbatim: RoutePathPresentationBuilder.narrowRTTSummary(hop: hop))
                    .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(hop.isDetour ? HimalayaColor.statusRed(isDark) : HimalayaColor.textPrimary(isDark))
                    .lineLimit(1)
            }

            HStack(spacing: 5) {
                if !asnOrg.isEmpty {
                    Text(verbatim: asnOrg)
                        .font(.system(size: 11))
                        .foregroundStyle(HimalayaColor.textTertiary(isDark))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                milestoneTagStrip(milestoneBadges)
                carrierAndLossBadges(for: hop)
                Spacer(minLength: 0)
            }
        }
    }

    @ViewBuilder
    private func milestoneTagStrip(_ badges: [RouteMilestoneBadgeSpec]) -> some View {
        let dark = ctx.isDark
        ForEach(badges) { @Sendable badge in
            RouteMilestoneTag(badge.text, color: badge.color, isDark: dark)
        }
    }

    @ViewBuilder
    private func carrierAndLossBadges(for hop: TracerouteHop) -> some View {
        if let tag = hop.carrierTag, !tag.isEmpty {
            HimalayaBadge(tag, tone: RoutePathPresentationBuilder.carrierBadgeTone(hop: hop))
        }
        if hop.lossPercent > 0 && !hop.isSilent {
            HimalayaBadge("\(hop.lossPercent)%", tone: .amber, monospaced: true)
        }
    }

    @ViewBuilder
    private func hopDetailDrawer(
        hop: TracerouteHop,
        coordinate: GlobeCoordinate?,
        distanceKm: Double?
    ) -> some View {
        let isDark = ctx.isDark
        let coordText = coordinate.map { RoutePathPresentationBuilder.formattedCoordinate($0) }
        let spanText: String? = distanceKm.flatMap { km in
            km >= 1.0 ? "\(ctx.l10n.routeDrawerSpanLabel): \(RoutePathPresentationBuilder.formatKilometers(km)) km" : nil
        }

        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text(verbatim: "rDNS: \(hop.rdns ?? "—")")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(HimalayaColor.textSecondary(isDark))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)

                if !ctx.isNarrow {
                    drawerMetadataLabels(coordText: coordText, spanText: spanText, fontSize: 11)
                }

                if let ip = hop.ip {
                    HimalayaIconButton(systemImage: "doc.on.doc", helpText: ctx.l10n.sentinelRouteCopyIPHelp) {
                        ctx.onCopyIP(ip)
                    }
                }
            }

            if ctx.isNarrow && (coordText != nil || spanText != nil) {
                HStack(spacing: 10) {
                    drawerMetadataLabels(coordText: coordText, spanText: spanText, fontSize: 10.5)
                    Spacer(minLength: 0)
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(HimalayaColor.segmentedTrack(isDark), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
    }

    @ViewBuilder
    private func drawerMetadataLabels(coordText: String?, spanText: String?, fontSize: CGFloat) -> some View {
        if let coordText {
            Text(verbatim: "\(ctx.l10n.routeDrawerCoordLabel): \(coordText)")
                .font(.system(size: fontSize, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(HimalayaColor.textTertiary(ctx.isDark))
                .lineLimit(1)
        }
        if let spanText {
            Text(verbatim: spanText)
                .font(.system(size: fontSize, weight: .medium, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(HimalayaColor.textSecondary(ctx.isDark))
                .lineLimit(1)
        }
    }
}

/// Chrome DevTools-style cumulative latency waterfall bar with a crisp 50% midpoint reference tick.
private struct WaterfallDeltaBar: View {
    let prevFraction: CGFloat
    let deltaFraction: CGFloat
    let deltaColor: Color
    let isDark: Bool

    var body: some View {
        GeometryReader { proxy in
            let w = max(1, proxy.size.width)
            let h = max(1, proxy.size.height)
            let startW = w * prevFraction
            let deltaW = max(3, w * deltaFraction)

            ZStack(alignment: .leading) {
                Capsule(style: .circular)
                    .fill(HimalayaColor.segmentedTrack(isDark))

                // 50% midpoint reference tick for instant latency-spike perception
                Rectangle()
                    .fill(HimalayaColor.textPrimary(isDark).opacity(isDark ? 0.16 : 0.14))
                    .frame(width: 1, height: h)
                    .position(x: w * 0.5, y: h * 0.5)

                if startW > 0 {
                    Rectangle()
                        .fill(HimalayaColor.textPrimary(isDark).opacity(0.18))
                        .frame(width: startW, height: h)
                }

                Capsule(style: .circular)
                    .fill(deltaColor)
                    .frame(width: min(max(0, w - startW), deltaW), height: h)
                    .padding(.leading, startW)
            }
            .clipShape(Capsule(style: .circular))
        }
    }
}

private struct LogicalAnchorHopRow: View {
    let hop: RouteHopSnapshot
    let isDark: Bool

    nonisolated init(hop: RouteHopSnapshot, isDark: Bool) {
        self.hop = hop
        self.isDark = isDark
    }

    var body: some View {
        let dotColor: Color = switch hop.severity {
        case .healthy: HimalayaColor.statusGreen(isDark)
        case .warning: HimalayaColor.statusAmber(isDark)
        case .critical: HimalayaColor.statusRed(isDark)
        case .neutral: HimalayaColor.textTertiary(isDark)
        }

        HStack(spacing: 10) {
            Text(verbatim: String(format: "%02d", hop.index))
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(dotColor)
                .frame(width: 22, alignment: .leading)

            Text(verbatim: hop.role)
                .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(HimalayaColor.textTertiary(isDark))
                .frame(width: 48, alignment: .leading)

            Text(verbatim: hop.title)
                .font(.system(size: 12, weight: .medium, design: .monospaced))
                .foregroundStyle(HimalayaColor.textPrimary(isDark))
                .lineLimit(1)
                .truncationMode(.tail)

            Text(verbatim: hop.subtitle)
                .font(.system(size: 11.5))
                .foregroundStyle(HimalayaColor.textSecondary(isDark))
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)

            if let ms = hop.latencyMs {
                Text(verbatim: "\(ms) ms")
                    .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(dotColor)
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 5)
    }
}
