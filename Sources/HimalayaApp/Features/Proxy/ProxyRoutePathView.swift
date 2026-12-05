import AppKit
import HimalayaCore
import HimalayaDesign
import SwiftUI

private enum RouteTableLayoutTier: Equatable, Sendable {
    case wideTable
    case narrowRows

    static let breakpoint: CGFloat = 680
    static let hysteresisHalfBand: CGFloat = 7

    static func classify(width: CGFloat) -> RouteTableLayoutTier {
        width < breakpoint ? .narrowRows : .wideTable
    }

    static func classify(width: CGFloat, current: RouteTableLayoutTier) -> RouteTableLayoutTier {
        switch current {
        case .wideTable:
            return width < (breakpoint - hysteresisHalfBand) ? .narrowRows : .wideTable
        case .narrowRows:
            return width >= (breakpoint + hysteresisHalfBand) ? .wideTable : .narrowRows
        }
    }
}

private enum RouteSpineStyle: Sendable, Equatable {
    case localAccess
    case silent
    case premiumBackbone
    case highLatency
    case detour
    case destination(isDetour: Bool)
    case standard
}

private struct RouteHopMilestones: Sendable, Equatable {
    let isExit: Bool
    let isBottleneck: Bool
    let isDetour: Bool
    let isDestination: Bool

    nonisolated static let none = RouteHopMilestones(
        isExit: false,
        isBottleneck: false,
        isDetour: false,
        isDestination: false
    )

    nonisolated init(
        isExit: Bool,
        isBottleneck: Bool,
        isDetour: Bool,
        isDestination: Bool
    ) {
        self.isExit = isExit
        self.isBottleneck = isBottleneck
        self.isDetour = isDetour
        self.isDestination = isDestination
    }
}

private enum HopDisplayKind: Sendable, Equatable {
    case hop(
        hop: TracerouteHop,
        milestones: RouteHopMilestones,
        coordinate: GlobeCoordinate?,
        distanceFromPrevPublicKm: Double?
    )
    case foldedPrivate(fromHop: Int, toHop: Int, count: Int, rttMs: Int?)
    case expandedPrivateHeader(fromHop: Int, toHop: Int, count: Int, rttMs: Int?)
    case foldedSilent(fromHop: Int, toHop: Int, count: Int)
}

private struct HopDisplayEntry: Identifiable, Sendable, Equatable {
    let id: String
    let kind: HopDisplayKind
    let spineStyle: RouteSpineStyle
    let isFirst: Bool
    let isLast: Bool

    nonisolated init(
        id: String,
        kind: HopDisplayKind,
        spineStyle: RouteSpineStyle,
        isFirst: Bool,
        isLast: Bool
    ) {
        self.id = id
        self.kind = kind
        self.spineStyle = spineStyle
        self.isFirst = isFirst
        self.isLast = isLast
    }
}

/// Tab 02 · Full-Width 3D Vector Route Globe + Metro Route-Spine Waterfall Hop Table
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
    @State private var hoverFocusTask: Task<Void, Never>? = nil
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
        let showDirectTraceBar = isProxyHostTarget || isFakeIPOrTUNStopped

        let globeNodes = Self.buildGlobeNodes(
            report: report,
            snapshot: snapshot,
            egress: egress,
            l10n: l10n
        )
        let globeTone = Self.resolvedGlobeTone(report: report, snapshot: snapshot)
        let globeHeadline = Self.resolvedGlobeHeadline(
            report: report,
            snapshot: snapshot,
            isTracing: sentinel.isProbingRoute,
            l10n: l10n
        )
        let globeMetrics = Self.resolvedGlobeMetrics(report: report, snapshot: snapshot)

        let onSelectGlobeNode: @MainActor @Sendable (RouteGlobeNode) -> Void = { node in
            withAnimation(HimalayaMotion.fast(reduceMotion: reduceMotion)) {
                focusedHopNumber = node.hopNumber
                if let hopNum = node.hopNumber {
                    expandedHopNumbers.insert(hopNum)
                }
            }
        }

        VStack(alignment: .leading, spacing: 12) {
            if showDirectTraceBar {
                compactDirectTraceBar(
                    isFakeIPTrigger: isFakeIPOrTUNStopped,
                    isNarrow: isNarrow,
                    isDark: isDark
                )
            }

            // Full-width 3D Orthographic Aviation Vector Globe (Hero)
            RouteGlobeView(
                nodes: globeNodes,
                verdictHeadline: globeHeadline,
                metricSummary: globeMetrics,
                tone: globeTone,
                focusedHopNumber: focusedHopNumber,
                isNarrow: isNarrow,
                isTracing: sentinel.isProbingRoute,
                l10n: l10n,
                onSelectNode: onSelectGlobeNode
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
        .onGeometryChange(for: CGFloat.self) { proxy in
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
            if tableLayout != next {
                tableLayout = next
            }
        }
        .onDisappear {
            hostValidationTask?.cancel()
            hostValidationTask = nil
            hoverFocusTask?.cancel()
            hoverFocusTask = nil
        }
        .onChange(of: sentinel.routeReport?.capturedAt) { _, _ in
            hoverFocusTask?.cancel()
            hoverFocusTask = nil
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

        ConcentricCard {
            if isNarrow {
                VStack(alignment: .leading, spacing: 8) {
                    if isFakeIPTrigger {
                        HimalayaBadge(l10n.routeFakeIPTag, tone: .amber, monospaced: true)
                    } else {
                        Text(l10n.sentinelRouteTargetProxyHost)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(HimalayaColor.textPrimary(isDark))
                            .lineLimit(1)
                    }

                    HStack(spacing: 8) {
                        TextField(l10n.sentinelRouteProxyHostPlaceholder, text: $sentinel.customProxyHostText)
                            .autocorrectionDisabled(true)
                            .font(.system(size: 12.5, design: .monospaced))
                            .himalayaInputChrome(isError: showError, isWarning: false)
                            .focused($isProxyHostFieldFocused)
                            .frame(maxWidth: .infinity)
                            .accessibilityLabel(l10n.sentinelRouteTargetProxyHost)
                            .onSubmit {
                                showHostValidationError = true
                                guard isValidHost else { return }
                                sentinel.startRouteTrace(target: .proxyHost(trimmed))
                            }

                        HimalayaSecondaryButton(
                            l10n.routeDirectTraceAction,
                            systemImage: "point.topleft.down.curvedto.point.bottomright.up",
                            isDisabled: !isValidHost || sentinel.isProbingRoute
                        ) {
                            showHostValidationError = true
                            guard isValidHost else { return }
                            sentinel.startRouteTrace(target: .proxyHost(trimmed))
                        }
                    }
                }
                .padding(.horizontal, 4)
            } else {
                HStack(spacing: 10) {
                    if isFakeIPTrigger {
                        HimalayaBadge(l10n.routeFakeIPTag, tone: .amber, monospaced: true)
                    } else {
                        Text(l10n.sentinelRouteTargetProxyHost)
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(HimalayaColor.textPrimary(isDark))
                            .lineLimit(1)
                    }

                    TextField(l10n.sentinelRouteProxyHostPlaceholder, text: $sentinel.customProxyHostText)
                        .autocorrectionDisabled(true)
                        .font(.system(size: 12.5, design: .monospaced))
                        .himalayaInputChrome(isError: showError, isWarning: false)
                        .focused($isProxyHostFieldFocused)
                        .frame(minWidth: 200, maxWidth: 320)
                        .accessibilityLabel(l10n.sentinelRouteTargetProxyHost)
                        .onSubmit {
                            showHostValidationError = true
                            guard isValidHost else { return }
                            sentinel.startRouteTrace(target: .proxyHost(trimmed))
                        }

                    HimalayaSecondaryButton(
                        l10n.routeDirectTraceAction,
                        systemImage: "point.topleft.down.curvedto.point.bottomright.up",
                        isDisabled: !isValidHost || sentinel.isProbingRoute
                    ) {
                        showHostValidationError = true
                        guard isValidHost else { return }
                        sentinel.startRouteTrace(target: .proxyHost(trimmed))
                    }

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
                do {
                    try await Task.sleep(for: .milliseconds(350))
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }
                showHostValidationError = true
            }
        }
        .onChange(of: isProxyHostFieldFocused) { _, focused in
            if !focused && !trimmed.isEmpty {
                showHostValidationError = true
            }
        }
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
        let displayEntries = Self.buildDisplayEntries(
            report: report,
            expandPrivate: expandPrivateHops,
            expandSilent: expandSilentHops
        )
        let maxRttMs = max(100.0, report.hops.compactMap(\.rttMs).max() ?? 100.0)
        let targetHeaderMeta: String = {
            var parts: [String] = []
            if !report.targetDisplay.isEmpty {
                parts.append(report.targetDisplay)
            }
            if let colo = snapshot?.edgeColoCode, !colo.isEmpty {
                parts.append("POP \(colo)")
            }
            if let tls = snapshot?.tlsVersion, !tls.isEmpty {
                if let proto = snapshot?.httpProtocol, !proto.isEmpty {
                    parts.append("\(tls) / \(proto)")
                } else {
                    parts.append(tls)
                }
            }
            return parts.joined(separator: " · ")
        }()
        let cardL10n = l10n
        let currentExpandedHops = expandedHopNumbers
        let currentFocusedHop = focusedHopNumber

        let onTogglePrivate: @MainActor @Sendable () -> Void = {
            withAnimation(HimalayaMotion.fast(reduceMotion: reduceMotion)) {
                expandPrivateHops.toggle()
            }
        }
        let onToggleSilent: @MainActor @Sendable () -> Void = {
            withAnimation(HimalayaMotion.fast(reduceMotion: reduceMotion)) {
                expandSilentHops.toggle()
            }
        }
        let onCopyIP: @MainActor @Sendable (String) -> Void = { ip in
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.setString(ip, forType: .string)
            HimalayaToastCenter.shared.show(
                "\(cardL10n.sentinelRouteCopiedIPToast): \(ip)",
                tone: .success,
                deduplicationKey: "proxy.route.copy.ip"
            )
        }
        let onSelectRow: @MainActor @Sendable (Int) -> Void = { hopNum in
            hoverFocusTask?.cancel()
            hoverFocusTask = nil
            withAnimation(HimalayaMotion.fast(reduceMotion: reduceMotion)) {
                focusedHopNumber = hopNum
                if expandedHopNumbers.contains(hopNum) {
                    expandedHopNumbers.remove(hopNum)
                } else {
                    expandedHopNumbers.insert(hopNum)
                }
            }
        }
        let onHoverPublicHop: @MainActor @Sendable (Int, Bool) -> Void = { hopNum, hovering in
            if hovering {
                hoveredPublicHopNumber = hopNum
                hoverFocusTask?.cancel()
                hoverFocusTask = Task { @MainActor in
                    do {
                        try await Task.sleep(for: .milliseconds(120))
                    } catch {
                        return
                    }
                    guard !Task.isCancelled, hoveredPublicHopNumber == hopNum else { return }
                    if focusedHopNumber != hopNum {
                        focusedHopNumber = hopNum
                    }
                }
            } else if hoveredPublicHopNumber == hopNum {
                hoveredPublicHopNumber = nil
                hoverFocusTask?.cancel()
                hoverFocusTask = nil
            }
        }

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
                        RouteHopDisplayItemView(
                            entry: entry,
                            isNarrow: isNarrow,
                            maxRttMs: maxRttMs,
                            focusedHopNumber: currentFocusedHop,
                            expandedHopNumbers: currentExpandedHops,
                            l10n: cardL10n,
                            isDark: isDark,
                            accentColor: accentColor,
                            onTogglePrivate: onTogglePrivate,
                            onToggleSilent: onToggleSilent,
                            onCopyIP: onCopyIP,
                            onSelectRow: onSelectRow,
                            onHoverPublicHop: onHoverPublicHop
                        )
                    }
                }
            }
            .padding(2)
        }
    }

    private func wideFiveColumnHeader(isDark: Bool) -> some View {
        HStack(spacing: 8) {
            Color.clear
                .frame(width: 16, height: 1)
            Text("#")
                .frame(width: 24, alignment: .leading)
            Text(l10n.routeTableColIPShort)
                .frame(width: 126, alignment: .leading)
            Text(l10n.routeTableColLocation)
                .frame(maxWidth: .infinity, alignment: .leading)
            Text(l10n.routeTableColLineShort)
                .frame(width: 112, alignment: .leading)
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
    private func anchorTopologyFallbackCard(
        snapshot: ProxyRoutePathSnapshot,
        isDark: Bool
    ) -> some View {
        let hops = snapshot.hops
        ConcentricCard {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    HimalayaBadge(
                        l10n.sentinelTopologyTitle(snapshot.topology),
                        tone: .neutral,
                        leading: .dot(.green)
                    )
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

    // MARK: - Pure Globe & Display Data Builders

    private static func buildGlobeNodes(
        report: RouteTraceReport?,
        snapshot: ProxyRoutePathSnapshot?,
        egress: ProxyEgressIdentity?,
        l10n: L10n
    ) -> [RouteGlobeNode] {
        let preferCN = l10n.prefersChineseCities
        var rawPoints: [RouteGlobeNode] = []

        if let report {
            for hop in report.hops where !hop.isSilent && !hop.isPrivateOrFakeIP {
                guard let resolved = resolveHopGeo(hop, preferChinese: preferCN) else { continue }
                let orgSummary = formattedASNOrg(hop: hop)
                if let last = rawPoints.last,
                   abs(last.coordinate.lat - resolved.coordinate.lat) < 0.6
                   && abs(last.coordinate.lon - resolved.coordinate.lon) < 0.6
                {
                    let combinedDelta: Double? = {
                        switch (last.deltaRttMs, hop.deltaRttMs) {
                        case (let a?, let b?): return a + b
                        case (let a?, nil): return a
                        case (nil, let b?): return b
                        case (nil, nil): return nil
                        }
                    }()
                    var mergedHops = last.representedHopNumbers
                    if !mergedHops.contains(hop.hop) {
                        mergedHops.append(hop.hop)
                    }
                    rawPoints[rawPoints.count - 1] = RouteGlobeNode(
                        id: "hop-\(hop.hop)",
                        hopNumber: hop.hop,
                        representedHopNumbers: mergedHops,
                        coordinate: resolved.coordinate,
                        label: resolved.localizedLabel,
                        airportCode: resolved.airportCode ?? last.airportCode,
                        countryCode: resolved.countryCode ?? last.countryCode,
                        carrierTag: hop.carrierTag ?? last.carrierTag,
                        asnOrg: !orgSummary.isEmpty ? orgSummary : last.asnOrg,
                        deltaRttMs: combinedDelta,
                        rttMs: hop.rttMs ?? last.rttMs,
                        distanceFromPrevKm: nil,
                        isOrigin: last.isOrigin,
                        isDestination: false,
                        isDetour: last.isDetour || hop.isDetour,
                        isBottleneck: last.isBottleneck || hop.isBottleneck
                    )
                } else {
                    rawPoints.append(
                        RouteGlobeNode(
                            id: "hop-\(hop.hop)",
                            hopNumber: hop.hop,
                            representedHopNumbers: [hop.hop],
                            coordinate: resolved.coordinate,
                            label: resolved.localizedLabel,
                            airportCode: resolved.airportCode,
                            countryCode: resolved.countryCode,
                            carrierTag: hop.carrierTag,
                            asnOrg: orgSummary.isEmpty ? nil : orgSummary,
                            deltaRttMs: hop.deltaRttMs,
                            rttMs: hop.rttMs,
                            distanceFromPrevKm: nil,
                            isOrigin: rawPoints.isEmpty,
                            isDestination: false,
                            isDetour: hop.isDetour,
                            isBottleneck: hop.isBottleneck
                        )
                    )
                }
            }
        }

        // Offline 0ms POP / City coordinate fallback so the 3D globe immediately renders real coordinates
        if rawPoints.count < 2 {
            let egressCity = snapshot?.egressCity ?? egress?.city
            if let egressCity, !egressCity.isEmpty,
               let pop = OfflineCarrierClassifier.lookupPOPCoordinate(coloOrCity: egressCity)
            {
                let coord = GlobeCoordinate(lon: pop.longitude, lat: pop.latitude)
                if !rawPoints.contains(where: {
                    abs($0.coordinate.lat - coord.lat) < 0.6 && abs($0.coordinate.lon - coord.lon) < 0.6
                }) {
                    let rawCity = shortCityLabel(pop.location)
                    rawPoints.append(
                        RouteGlobeNode(
                            id: "fallback-egress",
                            hopNumber: nil,
                            coordinate: coord,
                            label: GlobeProjection.localizedCityName(rawCity, preferChinese: preferCN),
                            airportCode: GlobeProjection.airportCode(forCityOrPOP: rawCity)
                                ?? GlobeProjection.airportCode(forCityOrPOP: egressCity),
                            countryCode: pop.countryCode,
                            asnOrg: snapshot?.egressASNOrg ?? egress?.organization,
                            rttMs: egress?.latencyMs.map(Double.init) ?? snapshot?.edgeLatencyMs.map(Double.init),
                            isOrigin: rawPoints.isEmpty,
                            isDestination: false
                        )
                    )
                }
            }

            if let colo = snapshot?.edgeColoCode, !colo.isEmpty,
               let pop = OfflineCarrierClassifier.lookupPOPCoordinate(coloOrCity: colo)
            {
                let coord = GlobeCoordinate(lon: pop.longitude, lat: pop.latitude)
                if !rawPoints.contains(where: {
                    abs($0.coordinate.lat - coord.lat) < 0.6 && abs($0.coordinate.lon - coord.lon) < 0.6
                }) {
                    let rawCity = shortCityLabel(pop.location)
                    let code = GlobeProjection.airportCode(forCityOrPOP: colo)
                        ?? GlobeProjection.airportCode(forCityOrPOP: rawCity)
                        ?? (colo.count == 3 ? colo.uppercased() : nil)
                    rawPoints.append(
                        RouteGlobeNode(
                            id: "fallback-pop-\(colo)",
                            hopNumber: nil,
                            coordinate: coord,
                            label: GlobeProjection.localizedCityName(rawCity, preferChinese: preferCN),
                            airportCode: code,
                            countryCode: pop.countryCode,
                            rttMs: snapshot?.edgeLatencyMs.map(Double.init),
                            isOrigin: rawPoints.isEmpty,
                            isDestination: false
                        )
                    )
                }
            }
        }

        guard !rawPoints.isEmpty else { return [] }
        let capped = Array(rawPoints.prefix(7))
        return capped.enumerated().map { idx, item in
            let distanceKm: Double? = idx > 0
                ? GlobeProjection.greatCircleDistanceKm(
                    from: capped[idx - 1].coordinate,
                    to: item.coordinate
                )
                : nil
            return RouteGlobeNode(
                id: item.id,
                hopNumber: item.hopNumber,
                representedHopNumbers: item.representedHopNumbers,
                coordinate: item.coordinate,
                label: item.label,
                airportCode: item.airportCode,
                countryCode: item.countryCode,
                carrierTag: item.carrierTag,
                asnOrg: item.asnOrg,
                deltaRttMs: item.deltaRttMs,
                rttMs: item.rttMs,
                distanceFromPrevKm: distanceKm,
                isOrigin: idx == 0,
                isDestination: capped.count >= 2 && idx == capped.count - 1,
                isDetour: item.isDetour,
                isBottleneck: item.isBottleneck
            )
        }
    }

    private static func resolveHopGeo(
        _ hop: TracerouteHop,
        preferChinese: Bool
    ) -> (coordinate: GlobeCoordinate, localizedLabel: String, airportCode: String?, countryCode: String?)? {
        if let lat = hop.latitude, let lon = hop.longitude, lat.isFinite, lon.isFinite {
            let rawCity: String? = (hop.location?.isEmpty == false) ? shortCityLabel(hop.location ?? "") : nil
            let localizedLabel: String = {
                if let rawCity, !rawCity.isEmpty {
                    return GlobeProjection.localizedCityName(rawCity, preferChinese: preferChinese)
                }
                if let cc = hop.countryCode, !cc.isEmpty {
                    return cc
                }
                return "#\(hop.hop)"
            }()
            let code = rawCity.flatMap { GlobeProjection.airportCode(forCityOrPOP: $0) }
            return (
                GlobeCoordinate(lon: lon, lat: lat),
                localizedLabel,
                code,
                hop.countryCode
            )
        }
        if let loc = hop.location, !loc.isEmpty,
           let pop = OfflineCarrierClassifier.lookupPOPCoordinate(coloOrCity: loc)
        {
            let rawCity = shortCityLabel(pop.location)
            let code = GlobeProjection.airportCode(forCityOrPOP: rawCity)
                ?? GlobeProjection.airportCode(forCityOrPOP: loc)
            return (
                GlobeCoordinate(lon: pop.longitude, lat: pop.latitude),
                GlobeProjection.localizedCityName(rawCity, preferChinese: preferChinese),
                code,
                hop.countryCode ?? pop.countryCode
            )
        }
        return nil
    }

    private static func resolveHopCoordinateOnly(_ hop: TracerouteHop) -> GlobeCoordinate? {
        if let lat = hop.latitude, let lon = hop.longitude, lat.isFinite, lon.isFinite {
            return GlobeCoordinate(lon: lon, lat: lat)
        }
        if let loc = hop.location, !loc.isEmpty,
           let pop = OfflineCarrierClassifier.lookupPOPCoordinate(coloOrCity: loc)
        {
            return GlobeCoordinate(lon: pop.longitude, lat: pop.latitude)
        }
        return nil
    }

    private static func shortCityLabel(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let comma = trimmed.firstIndex(of: ",") {
            let head = trimmed[..<comma].trimmingCharacters(in: .whitespacesAndNewlines)
            if !head.isEmpty {
                return head
            }
        }
        return trimmed
    }

    private static func formattedASNOrg(hop: TracerouteHop) -> String {
        [hop.asn, hop.org].compactMap { val -> String? in
            guard let val, !val.isEmpty else { return nil }
            return val
        }.joined(separator: " ")
    }

    private static func isPrivateLANHop(_ hop: TracerouteHop) -> Bool {
        guard hop.isPrivateOrFakeIP, !hop.isSilent else { return false }
        let isFakeIP = hop.ip.map(OfflineCarrierClassifier.isFakeIP) ?? false
        return !isFakeIP
    }

    private static func isPremiumCarrier(_ hop: TracerouteHop) -> Bool {
        guard let tag = hop.carrierTag, !tag.isEmpty else { return false }
        return tag.contains("CN2") || tag.contains("9929") || tag.contains("CMIN2")
    }

    private static func resolvedGlobeTone(
        report: RouteTraceReport?,
        snapshot: ProxyRoutePathSnapshot?
    ) -> RouteGlobeTone {
        if let status = report?.verdict.status {
            switch status {
            case .directOptimal, .directStandard:
                return .healthy
            case .detourDetected, .egressRestricted, .failed:
                return .detour
            case .blocked, .inconclusive, .tunEncapsulated:
                return .warning
            }
        }
        return snapshot != nil ? .healthy : .neutral
    }

    private static func resolvedGlobeHeadline(
        report: RouteTraceReport?,
        snapshot: ProxyRoutePathSnapshot?,
        isTracing: Bool,
        l10n: L10n
    ) -> String {
        if let report {
            let verdict = report.verdict
            let base = l10n.sentinelRouteVerdictTitle(verdict.status)
            if let ratio = verdict.detourRatio, ratio >= 1.15 {
                return "\(base) · \(String(format: "%.1f×", ratio))"
            }
            return base
        }
        if isTracing {
            return l10n.sentinelRouteTracingShort
        }
        if let snapshot {
            return l10n.sentinelTopologyTitle(snapshot.topology)
        }
        return l10n.sentinelStatusUntested
    }

    private static func resolvedGlobeMetrics(
        report: RouteTraceReport?,
        snapshot: ProxyRoutePathSnapshot?
    ) -> String? {
        var parts: [String] = []
        if let rtt = report?.hops.last(where: { $0.rttMs != nil })?.rttMs {
            parts.append("\(Int(rtt.rounded())) ms")
        } else if let edgeMs = snapshot?.edgeLatencyMs {
            parts.append("\(edgeMs) ms")
        }
        if let km = report?.verdict.pathKm ?? report?.verdict.directKm, km > 10 {
            parts.append("\(formatKilometers(km)) km")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private static func formatKilometers(_ km: Double) -> String {
        let value = max(0, Int(km.rounded()))
        guard value >= 1_000 else { return "\(value)" }
        let thousands = value / 1_000
        let remainder = value % 1_000
        return String(format: "%d,%03d", thousands, remainder)
    }

    private static func buildDisplayEntries(
        report: RouteTraceReport,
        expandPrivate: Bool,
        expandSilent: Bool
    ) -> [HopDisplayEntry] {
        let hops = report.hops
        guard !hops.isEmpty else { return [] }

        // 1. Identify milestone hop numbers across the full trace
        let publicHops = hops.filter { !$0.isSilent && !$0.isPrivateOrFakeIP }
        let responsiveCount = hops.filter { !$0.isSilent }.count

        let destinationHopNum: Int? = {
            guard responsiveCount >= 2 || report.earlyStoppedReason == .targetReached else { return nil }
            return publicHops.last?.hop ?? hops.last(where: { !$0.isSilent })?.hop
        }()

        // Cross-border exit: last mainland CN public hop right before the first non-CN public hop
        let exitHopNum: Int? = {
            let ccHops = publicHops.compactMap { hop -> (hop: Int, cc: String)? in
                guard let cc = hop.countryCode?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased(),
                      !cc.isEmpty
                else {
                    return nil
                }
                return (hop.hop, cc)
            }
            for idx in 0..<max(0, ccHops.count - 1) {
                if ccHops[idx].cc == "CN" && ccHops[idx + 1].cc != "CN" {
                    return ccHops[idx].hop
                }
            }
            return nil
        }()

        // Bottleneck: explicit bottleneck flag or largest public delta >= 20ms
        let bottleneckHopNum: Int? = {
            if let flagged = publicHops.first(where: \.isBottleneck)?.hop {
                return flagged
            }
            let peak = publicHops
                .compactMap { hop -> (hop: Int, delta: Double)? in
                    guard let d = hop.deltaRttMs, d >= 20 else { return nil }
                    return (hop.hop, d)
                }
                .max { $0.delta < $1.delta }
            return peak?.hop
        }()

        // 2. Precompute per-hop coordinates & distance from previous public hop
        var coordByHop: [Int: GlobeCoordinate] = [:]
        var distanceFromPrevByHop: [Int: Double] = [:]
        var lastPublicCoord: GlobeCoordinate? = nil
        for hop in hops where !hop.isSilent && !hop.isPrivateOrFakeIP {
            if let coord = resolveHopCoordinateOnly(hop) {
                coordByHop[hop.hop] = coord
                if let prev = lastPublicCoord {
                    let km = GlobeProjection.greatCircleDistanceKm(from: prev, to: coord)
                    if km >= 1.0 {
                        distanceFromPrevByHop[hop.hop] = km
                    }
                }
                lastPublicCoord = coord
            }
        }

        // 3. Assemble display rows with leading private-hop folding & consecutive silent-hop folding
        var rawItems: [(id: String, kind: HopDisplayKind, spine: RouteSpineStyle)] = []

        var leadingPrivateEnd = 0
        while leadingPrivateEnd < hops.count && isPrivateLANHop(hops[leadingPrivateEnd]) {
            leadingPrivateEnd += 1
        }

        var cursor = 0
        if leadingPrivateEnd >= 2 {
            let groupSlice = hops[0..<leadingPrivateEnd]
            let groupRttMs = groupSlice.compactMap(\.rttMs).last.map { max(0, Int($0.rounded())) }
            let fromHop = hops[0].hop
            let toHop = hops[leadingPrivateEnd - 1].hop
            if !expandPrivate {
                rawItems.append((
                    id: "private-\(fromHop)-\(toHop)",
                    kind: .foldedPrivate(fromHop: fromHop, toHop: toHop, count: leadingPrivateEnd, rttMs: groupRttMs),
                    spine: .localAccess
                ))
                cursor = leadingPrivateEnd
            } else {
                rawItems.append((
                    id: "private-open-\(fromHop)-\(toHop)",
                    kind: .expandedPrivateHeader(fromHop: fromHop, toHop: toHop, count: leadingPrivateEnd, rttMs: groupRttMs),
                    spine: .localAccess
                ))
            }
        }

        while cursor < hops.count {
            if hops[cursor].isSilent && !expandSilent {
                var j = cursor
                while j < hops.count && hops[j].isSilent {
                    j += 1
                }
                if j - cursor >= 2 {
                    let fromHop = hops[cursor].hop
                    let toHop = hops[j - 1].hop
                    rawItems.append((
                        id: "silent-\(fromHop)-\(toHop)",
                        kind: .foldedSilent(fromHop: fromHop, toHop: toHop, count: j - cursor),
                        spine: .silent
                    ))
                    cursor = j
                    continue
                }
            }

            let hop = hops[cursor]
            let isDest = (hop.hop == destinationHopNum)
            let milestones = RouteHopMilestones(
                isExit: hop.hop == exitHopNum,
                isBottleneck: hop.hop == bottleneckHopNum,
                isDetour: hop.isDetour,
                isDestination: isDest
            )
            let spineStyle: RouteSpineStyle = {
                if isDest {
                    return .destination(isDetour: hop.isDetour)
                }
                if hop.isSilent {
                    return .silent
                }
                if hop.isDetour {
                    return .detour
                }
                if milestones.isBottleneck || (hop.deltaRttMs ?? 0) >= 60 {
                    return .highLatency
                }
                if hop.isPrivateOrFakeIP {
                    return .localAccess
                }
                if isPremiumCarrier(hop) || (hop.deltaRttMs ?? 0) < 35 {
                    return .premiumBackbone
                }
                return .standard
            }()

            rawItems.append((
                id: "hop-\(hop.hop)",
                kind: .hop(
                    hop: hop,
                    milestones: milestones,
                    coordinate: coordByHop[hop.hop],
                    distanceFromPrevPublicKm: distanceFromPrevByHop[hop.hop]
                ),
                spine: spineStyle
            ))
            cursor += 1
        }

        let totalCount = rawItems.count
        return rawItems.enumerated().map { idx, item in
            HopDisplayEntry(
                id: item.id,
                kind: item.kind,
                spineStyle: item.spine,
                isFirst: idx == 0,
                isLast: idx == totalCount - 1
            )
        }
    }
}

// MARK: - Nonisolated Vertical Route Spine Shapes (Zero Canvas, DisplayLink-Safe)

private struct RouteSpineConnectorShape: Shape {
    let hasTop: Bool
    let hasBottom: Bool
    let nodeCenterY: CGFloat
    let dotClearance: CGFloat

    nonisolated init(
        hasTop: Bool,
        hasBottom: Bool,
        nodeCenterY: CGFloat,
        dotClearance: CGFloat
    ) {
        self.hasTop = hasTop
        self.hasBottom = hasBottom
        self.nodeCenterY = nodeCenterY
        self.dotClearance = dotClearance
    }

    nonisolated func path(in rect: CGRect) -> Path {
        var path = Path()
        let x = rect.midX
        let cy = min(max(6, nodeCenterY), max(6, rect.height - 6))
        if hasTop {
            let topEnd = cy - dotClearance
            if topEnd > rect.minY {
                path.move(to: CGPoint(x: x, y: rect.minY))
                path.addLine(to: CGPoint(x: x, y: topEnd))
            }
        }
        if hasBottom {
            let bottomStart = cy + dotClearance
            if rect.maxY > bottomStart {
                path.move(to: CGPoint(x: x, y: bottomStart))
                path.addLine(to: CGPoint(x: x, y: rect.maxY))
            }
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

    nonisolated init(
        style: RouteSpineStyle,
        isFirst: Bool,
        isLast: Bool,
        isFocused: Bool,
        nodeCenterY: CGFloat,
        isDark: Bool,
        accentColor: Color
    ) {
        self.style = style
        self.isFirst = isFirst
        self.isLast = isLast
        self.isFocused = isFocused
        self.nodeCenterY = nodeCenterY
        self.isDark = isDark
        self.accentColor = accentColor
    }

    var body: some View {
        let dotColor: Color = switch style {
        case .localAccess:
            HimalayaColor.textTertiary(isDark)
        case .silent:
            HimalayaColor.textTertiary(isDark).opacity(0.65)
        case .premiumBackbone:
            HimalayaColor.statusGreen(isDark)
        case .highLatency:
            HimalayaColor.statusAmber(isDark)
        case .detour:
            HimalayaColor.statusRed(isDark)
        case .destination(let isDetour):
            isDetour ? HimalayaColor.statusRed(isDark) : HimalayaColor.statusGreen(isDark)
        case .standard:
            isFocused ? accentColor : HimalayaColor.textSecondary(isDark)
        }

        let connectorColor: Color = switch style {
        case .localAccess, .standard:
            HimalayaColor.borderControl(isDark)
        case .silent:
            HimalayaColor.textTertiary(isDark).opacity(0.45)
        case .premiumBackbone:
            HimalayaColor.statusGreen(isDark).opacity(isDark ? 0.36 : 0.30)
        case .highLatency:
            HimalayaColor.statusAmber(isDark).opacity(isDark ? 0.40 : 0.34)
        case .detour:
            HimalayaColor.statusRed(isDark).opacity(isDark ? 0.42 : 0.34)
        case .destination(let isDetour):
            (isDetour ? HimalayaColor.statusRed(isDark) : HimalayaColor.statusGreen(isDark))
                .opacity(isDark ? 0.42 : 0.34)
        }

        let isSilent = (style == .silent)
        let isDestination: Bool = {
            if case .destination = style { return true }
            return false
        }()
        let clearance: CGFloat = isDestination ? 6.5 : 4.5

        ZStack(alignment: .top) {
            RouteSpineConnectorShape(
                hasTop: !isFirst,
                hasBottom: !isLast,
                nodeCenterY: nodeCenterY,
                dotClearance: clearance
            )
            .stroke(
                connectorColor,
                style: StrokeStyle(
                    lineWidth: 1.5,
                    lineCap: .round,
                    dash: isSilent ? [2.5, 2.5] : []
                )
            )

            // Semantic node dot centered at nodeCenterY
            ZStack {
                if isDestination {
                    Circle()
                        .strokeBorder(dotColor, lineWidth: 1.6)
                        .frame(width: 12, height: 12)
                    Circle()
                        .fill(dotColor)
                        .frame(width: 5.5, height: 5.5)
                } else if isSilent {
                    Circle()
                        .strokeBorder(dotColor, lineWidth: 1.3)
                        .frame(width: 6, height: 6)
                } else {
                    if isFocused {
                        Circle()
                            .fill(accentColor.opacity(0.24))
                            .frame(width: 13, height: 13)
                    }
                    Circle()
                        .fill(isFocused ? accentColor : dotColor)
                        .frame(width: style == .localAccess ? 6 : 7, height: style == .localAccess ? 6 : 7)
                }
            }
            .frame(width: 16, height: 16)
            .position(x: 8, y: nodeCenterY)
        }
        .frame(width: 16)
        .frame(maxHeight: .infinity)
        .allowsHitTesting(false)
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

// MARK: - Hop Display Row (Route Spine + 5-Column Wide Waterfall + Narrow 2-Line Rows + Telemetry Drawer)

private struct RouteHopDisplayItemView: View {
    let entry: HopDisplayEntry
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

    nonisolated init(
        entry: HopDisplayEntry,
        isNarrow: Bool,
        maxRttMs: Double,
        focusedHopNumber: Int?,
        expandedHopNumbers: Set<Int>,
        l10n: L10n,
        isDark: Bool,
        accentColor: Color,
        onTogglePrivate: @escaping @MainActor @Sendable () -> Void,
        onToggleSilent: @escaping @MainActor @Sendable () -> Void,
        onCopyIP: @escaping @MainActor @Sendable (String) -> Void,
        onSelectRow: @escaping @MainActor @Sendable (Int) -> Void,
        onHoverPublicHop: @escaping @MainActor @Sendable (Int, Bool) -> Void
    ) {
        self.entry = entry
        self.isNarrow = isNarrow
        self.maxRttMs = maxRttMs
        self.focusedHopNumber = focusedHopNumber
        self.expandedHopNumbers = expandedHopNumbers
        self.l10n = l10n
        self.isDark = isDark
        self.accentColor = accentColor
        self.onTogglePrivate = onTogglePrivate
        self.onToggleSilent = onToggleSilent
        self.onCopyIP = onCopyIP
        self.onSelectRow = onSelectRow
        self.onHoverPublicHop = onHoverPublicHop
    }

    var body: some View {
        VStack(spacing: 0) {
            if !entry.isFirst {
                HimalayaRowDivider()
                    .padding(.leading, 26)
            }

            switch entry.kind {
            case .foldedPrivate(let fromHop, let toHop, let count, let rttMs):
                collapsedGroupRow(
                    rangeText: String(format: "%02d-%02d", fromHop, toHop),
                    summaryText: l10n.routePrivateGroupSummary(count: count, rttMs: rttMs),
                    chevronName: "chevron.down",
                    helpText: l10n.routePrivateGroupToggleHelp,
                    action: onTogglePrivate
                )

            case .expandedPrivateHeader(let fromHop, let toHop, let count, let rttMs):
                collapsedGroupRow(
                    rangeText: String(format: "%02d-%02d", fromHop, toHop),
                    summaryText: l10n.routePrivateGroupSummary(count: count, rttMs: rttMs),
                    chevronName: "chevron.up",
                    helpText: l10n.routePrivateGroupToggleHelp,
                    action: onTogglePrivate
                )

            case .foldedSilent(let fromHop, let toHop, let count):
                collapsedGroupRow(
                    rangeText: String(format: "%02d-%02d", fromHop, toHop),
                    summaryText: l10n.sentinelRouteSilentHopsCollapsed(count: count),
                    chevronName: "chevron.down",
                    helpText: l10n.sentinelRouteSilentHopsCollapsed(count: count),
                    action: onToggleSilent
                )

            case .hop(let hop, let milestones, let coordinate, let distanceKm):
                let isExpanded = expandedHopNumbers.contains(hop.hop)
                let isFocused = (focusedHopNumber == hop.hop)
                if isNarrow {
                    narrowHopRow(
                        hop: hop,
                        milestones: milestones,
                        coordinate: coordinate,
                        distanceKm: distanceKm,
                        isFocused: isFocused,
                        isExpanded: isExpanded
                    )
                } else {
                    wideFiveColumnRow(
                        hop: hop,
                        milestones: milestones,
                        coordinate: coordinate,
                        distanceKm: distanceKm,
                        isFocused: isFocused,
                        isExpanded: isExpanded
                    )
                }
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
                    isDark: isDark,
                    accentColor: accentColor
                )

                Text(verbatim: rangeText)
                    .font(.system(size: 11.5, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(HimalayaColor.textTertiary(isDark))
                    .frame(width: 44, alignment: .leading)

                Text(verbatim: summaryText)
                    .font(.system(size: 11.5, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(HimalayaColor.textSecondary(isDark))
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer(minLength: 6)

                HimalayaIcon(chevronName, size: 10.5)
                    .foregroundStyle(HimalayaColor.textTertiary(isDark))
            }
            .padding(.horizontal, 6)
            .frame(minHeight: 34)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(helpText)
    }

    @ViewBuilder
    private func wideFiveColumnRow(
        hop: TracerouteHop,
        milestones: RouteHopMilestones,
        coordinate: GlobeCoordinate?,
        distanceKm: Double?,
        isFocused: Bool,
        isExpanded: Bool
    ) -> some View {
        let ipText = hop.isSilent ? "* * *" : (hop.ip ?? "* * *")
        let locationAndASN = Self.formattedLocationAndASN(hop: hop, l10n: l10n)
        let tagBadgeTone = Self.carrierBadgeTone(hop: hop)
        let rttInt = hop.rttMs.map { Int($0.rounded()) }
        let deltaInt = hop.deltaRttMs.map { max(0, Int($0.rounded())) }
        let prevFrac: CGFloat = {
            guard let rtt = hop.rttMs else { return 0 }
            let prev = max(0, rtt - (hop.deltaRttMs ?? 0))
            return CGFloat(min(1.0, max(0.0, prev / maxRttMs)))
        }()
        let deltaFrac: CGFloat = {
            guard let delta = hop.deltaRttMs else { return 0 }
            return CGFloat(min(1.0 - Double(prevFrac), max(0.04, delta / maxRttMs)))
        }()
        let barColor: Color = if hop.isDetour {
            HimalayaColor.statusRed(isDark)
        } else if milestones.isBottleneck || hop.isBottleneck {
            HimalayaColor.statusAmber(isDark)
        } else {
            HimalayaColor.statusGreen(isDark)
        }
        let rowBg: Color = if isFocused {
            accentColor.opacity(isDark ? 0.12 : 0.07)
        } else if hop.isDetour {
            HimalayaColor.statusRed(isDark).opacity(isDark ? 0.10 : 0.05)
        } else {
            Color.clear
        }
        let isPublicHop = !hop.isSilent && !hop.isPrivateOrFakeIP
        let milestoneBadges = Self.resolvedMilestoneTags(
            milestones: milestones,
            l10n: l10n,
            isDark: isDark,
            accentColor: accentColor
        )

        HStack(alignment: .top, spacing: 8) {
            RouteSpineRailView(
                style: entry.spineStyle,
                isFirst: entry.isFirst,
                isLast: entry.isLast,
                isFocused: isFocused,
                nodeCenterY: 18,
                isDark: isDark,
                accentColor: accentColor
            )

            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 8) {
                    // Col 1: #
                    Text(verbatim: String(format: "%02d", hop.hop))
                        .font(.system(size: 11.5, weight: isFocused ? .semibold : .regular, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(isFocused ? accentColor : HimalayaColor.textTertiary(isDark))
                        .frame(width: 24, alignment: .leading)

                    // Col 2: IP
                    if let ip = hop.ip, !hop.isSilent {
                        Button {
                            HimalayaHaptics.tap()
                            onCopyIP(ip)
                        } label: {
                            Text(verbatim: ip)
                                .font(.system(size: 12, weight: .medium, design: .monospaced))
                                .monospacedDigit()
                                .foregroundStyle(HimalayaColor.textPrimary(isDark))
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        .buttonStyle(.plain)
                        .help(l10n.sentinelRouteCopyIPHelp)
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
                            .foregroundStyle(
                                locationAndASN.isEmpty
                                    ? HimalayaColor.textTertiary(isDark)
                                    : HimalayaColor.textSecondary(isDark)
                            )
                            .lineLimit(1)
                            .truncationMode(.tail)

                        if !milestoneBadges.isEmpty {
                            HStack(spacing: 4) {
                                ForEach(milestoneBadges) { @Sendable badge in
                                    RouteMilestoneTag(badge.text, color: badge.color, isDark: isDark)
                                }
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    // Col 4: Carrier Line
                    HStack(spacing: 4) {
                        if let tag = hop.carrierTag, !tag.isEmpty {
                            HimalayaBadge(tag, tone: tagBadgeTone)
                        }
                        if hop.lossPercent > 0 && !hop.isSilent {
                            HimalayaBadge("\(hop.lossPercent)%", tone: .amber, monospaced: true)
                        }
                    }
                    .frame(width: 112, alignment: .leading)

                    // Col 5: ΔRTT / Cumulative RTT Waterfall
                    if let rttInt {
                        HStack(spacing: 6) {
                            WaterfallDeltaBar(
                                prevFraction: prevFrac,
                                deltaFraction: deltaFrac,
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
                .padding(.vertical, 8)
                .contentShape(Rectangle())
                .onTapGesture {
                    guard !hop.isSilent else { return }
                    HimalayaHaptics.snap()
                    onSelectRow(hop.hop)
                }
                .help(hop.isSilent ? "" : l10n.sentinelRouteExpandRDNSHelp)

                if isExpanded && !hop.isSilent {
                    hopDetailDrawer(
                        hop: hop,
                        coordinate: coordinate,
                        distanceKm: distanceKm,
                        isNarrow: false
                    )
                    .padding(.bottom, 6)
                }
            }
        }
        .padding(.horizontal, 6)
        .background(rowBg)
        .onHover { hovering in
            guard isPublicHop else { return }
            onHoverPublicHop(hop.hop, hovering)
        }
    }

    @ViewBuilder
    private func narrowHopRow(
        hop: TracerouteHop,
        milestones: RouteHopMilestones,
        coordinate: GlobeCoordinate?,
        distanceKm: Double?,
        isFocused: Bool,
        isExpanded: Bool
    ) -> some View {
        let ipText = hop.isSilent ? "* * *" : (hop.ip ?? "* * *")
        let localizedLoc = Self.localizedHopLocation(hop: hop, l10n: l10n)
        let rttSummary: String = {
            guard let rtt = hop.rttMs else { return "* * *" }
            let r = Int(rtt.rounded())
            if let d = hop.deltaRttMs {
                return "+\(max(0, Int(d.rounded())))ms / \(r)ms"
            }
            return "\(r)ms"
        }()
        let rowBg: Color = if isFocused {
            accentColor.opacity(isDark ? 0.12 : 0.07)
        } else if hop.isDetour {
            HimalayaColor.statusRed(isDark).opacity(isDark ? 0.10 : 0.05)
        } else {
            Color.clear
        }
        let isPublicHop = !hop.isSilent && !hop.isPrivateOrFakeIP
        let milestoneBadges = Self.resolvedMilestoneTags(
            milestones: milestones,
            l10n: l10n,
            isDark: isDark,
            accentColor: accentColor
        )

        HStack(alignment: .top, spacing: 6) {
            RouteSpineRailView(
                style: entry.spineStyle,
                isFirst: entry.isFirst,
                isLast: entry.isLast,
                isFocused: isFocused,
                nodeCenterY: 18,
                isDark: isDark,
                accentColor: accentColor
            )

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(verbatim: String(format: "%02d", hop.hop))
                        .font(.system(size: 11, weight: isFocused ? .semibold : .regular, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(isFocused ? accentColor : HimalayaColor.textTertiary(isDark))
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
                    Text(verbatim: rttSummary)
                        .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(hop.isDetour ? HimalayaColor.statusRed(isDark) : HimalayaColor.textPrimary(isDark))
                        .lineLimit(1)
                }

                HStack(spacing: 5) {
                    let asnOrg = Self.formattedASNOrg(hop: hop)
                    if !asnOrg.isEmpty {
                        Text(verbatim: asnOrg)
                            .font(.system(size: 11))
                            .foregroundStyle(HimalayaColor.textTertiary(isDark))
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    ForEach(milestoneBadges) { @Sendable badge in
                        RouteMilestoneTag(badge.text, color: badge.color, isDark: isDark)
                    }
                    if let tag = hop.carrierTag, !tag.isEmpty {
                        HimalayaBadge(tag, tone: Self.carrierBadgeTone(hop: hop))
                    }
                    if hop.lossPercent > 0 && !hop.isSilent {
                        HimalayaBadge("\(hop.lossPercent)%", tone: .amber, monospaced: true)
                    }
                    Spacer(minLength: 0)
                }

                if isExpanded && !hop.isSilent {
                    hopDetailDrawer(
                        hop: hop,
                        coordinate: coordinate,
                        distanceKm: distanceKm,
                        isNarrow: true
                    )
                    .padding(.top, 2)
                }
            }
            .padding(.vertical, 8)
            .contentShape(Rectangle())
            .onTapGesture {
                guard !hop.isSilent else { return }
                HimalayaHaptics.snap()
                onSelectRow(hop.hop)
            }
        }
        .padding(.horizontal, 6)
        .background(rowBg)
        .onHover { hovering in
            guard isPublicHop else { return }
            onHoverPublicHop(hop.hop, hovering)
        }
    }

    @ViewBuilder
    private func hopDetailDrawer(
        hop: TracerouteHop,
        coordinate: GlobeCoordinate?,
        distanceKm: Double?,
        isNarrow: Bool
    ) -> some View {
        let coordText: String? = coordinate.map { Self.formattedCoordinate($0) }
        let spanText: String? = distanceKm.flatMap { km in
            km >= 1.0 ? "\(l10n.routeDrawerSpanLabel): \(Self.formatKilometers(km)) km" : nil
        }
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)

        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text(verbatim: "rDNS: \(hop.rdns ?? "—")")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(HimalayaColor.textSecondary(isDark))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)

                if !isNarrow {
                    if let coordText {
                        Text(verbatim: "\(l10n.routeDrawerCoordLabel): \(coordText)")
                            .font(.system(size: 11, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(HimalayaColor.textTertiary(isDark))
                            .lineLimit(1)
                    }
                    if let spanText {
                        Text(verbatim: spanText)
                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(HimalayaColor.textSecondary(isDark))
                            .lineLimit(1)
                    }
                }

                if let ip = hop.ip {
                    HimalayaIconButton(
                        systemImage: "doc.on.doc",
                        helpText: l10n.sentinelRouteCopyIPHelp
                    ) {
                        onCopyIP(ip)
                    }
                }
            }

            if isNarrow && (coordText != nil || spanText != nil) {
                HStack(spacing: 10) {
                    if let coordText {
                        Text(verbatim: "\(l10n.routeDrawerCoordLabel): \(coordText)")
                            .font(.system(size: 10.5, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(HimalayaColor.textTertiary(isDark))
                            .lineLimit(1)
                    }
                    if let spanText {
                        Text(verbatim: spanText)
                            .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(HimalayaColor.textSecondary(isDark))
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(HimalayaColor.segmentedTrack(isDark), in: shape)
    }

    private struct MilestoneBadgeSpec: Identifiable, Sendable {
        let id: String
        let text: String
        let color: Color

        nonisolated init(id: String, text: String, color: Color) {
            self.id = id
            self.text = text
            self.color = color
        }
    }

    private static func resolvedMilestoneTags(
        milestones: RouteHopMilestones,
        l10n: L10n,
        isDark: Bool,
        accentColor: Color
    ) -> [MilestoneBadgeSpec] {
        var tags: [MilestoneBadgeSpec] = []
        if milestones.isDetour {
            tags.append(MilestoneBadgeSpec(id: "detour", text: l10n.routeMilestoneDetour, color: HimalayaColor.statusRed(isDark)))
        }
        if milestones.isDestination {
            tags.append(MilestoneBadgeSpec(id: "dest", text: l10n.routeMilestoneDest, color: HimalayaColor.statusGreen(isDark)))
        }
        if milestones.isExit {
            tags.append(MilestoneBadgeSpec(id: "exit", text: l10n.routeMilestoneExit, color: accentColor))
        }
        if milestones.isBottleneck {
            tags.append(MilestoneBadgeSpec(id: "bottleneck", text: l10n.routeMilestoneBottleneck, color: HimalayaColor.statusAmber(isDark)))
        }
        return Array(tags.prefix(2))
    }

    private static func localizedHopLocation(hop: TracerouteHop, l10n: L10n) -> String? {
        guard let loc = hop.location, !loc.isEmpty else { return nil }
        let trimmed = loc.trimmingCharacters(in: .whitespacesAndNewlines)
        if let comma = trimmed.firstIndex(of: ",") {
            let cityRaw = String(trimmed[..<comma]).trimmingCharacters(in: .whitespacesAndNewlines)
            let suffix = String(trimmed[trimmed.index(after: comma)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !cityRaw.isEmpty {
                let localizedCity = GlobeProjection.localizedCityName(cityRaw, preferChinese: l10n.prefersChineseCities)
                return suffix.isEmpty ? localizedCity : "\(localizedCity), \(suffix)"
            }
        }
        return GlobeProjection.localizedCityName(trimmed, preferChinese: l10n.prefersChineseCities)
    }

    private static func formattedLocationAndASN(hop: TracerouteHop, l10n: L10n) -> String {
        var parts: [String] = []
        if let loc = localizedHopLocation(hop: hop, l10n: l10n), !loc.isEmpty {
            parts.append(loc)
        } else if let cc = hop.countryCode, !cc.isEmpty {
            parts.append(cc)
        }
        let asnOrg = formattedASNOrg(hop: hop)
        if !asnOrg.isEmpty {
            parts.append(asnOrg)
        }
        return parts.joined(separator: " · ")
    }

    private static func formattedASNOrg(hop: TracerouteHop) -> String {
        [hop.asn, hop.org].compactMap { val -> String? in
            guard let val, !val.isEmpty else { return nil }
            return val
        }.joined(separator: " ")
    }

    private static func formattedCoordinate(_ coord: GlobeCoordinate) -> String {
        let latDir = coord.lat >= 0 ? "N" : "S"
        let lonDir = coord.lon >= 0 ? "E" : "W"
        return String(format: "%.2f°%@, %.2f°%@", abs(coord.lat), latDir, abs(coord.lon), lonDir)
    }

    private static func formatKilometers(_ km: Double) -> String {
        let value = max(0, Int(km.rounded()))
        guard value >= 1_000 else { return "\(value)" }
        let thousands = value / 1_000
        let remainder = value % 1_000
        return String(format: "%d,%03d", thousands, remainder)
    }

    private static func carrierBadgeTone(hop: TracerouteHop) -> HimalayaBadgeTone {
        if hop.isDetour { return .red }
        if let tag = hop.carrierTag, tag.contains("CN2") || tag.contains("9929") || tag.contains("CMIN2") {
            return .green
        }
        return .neutral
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
