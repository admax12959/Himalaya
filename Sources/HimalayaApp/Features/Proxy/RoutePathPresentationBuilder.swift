import HimalayaCore
import HimalayaDesign
import SwiftUI

internal enum RouteTableLayoutTier: Equatable, Sendable {
    case wideTable
    case narrowRows

    static let breakpoint: CGFloat = 680
    static let hysteresisHalfBand: CGFloat = 7

    static func classify(width: CGFloat) -> RouteTableLayoutTier {
        width < breakpoint ? .narrowRows : .wideTable
    }

    static func classify(width: CGFloat, current: RouteTableLayoutTier) -> RouteTableLayoutTier {
        switch current {
        case .wideTable: width < (breakpoint - hysteresisHalfBand) ? .narrowRows : .wideTable
        case .narrowRows: width >= (breakpoint + hysteresisHalfBand) ? .wideTable : .narrowRows
        }
    }
}

internal enum RouteSpineStyle: Sendable, Equatable {
    case localAccess, silent, premiumBackbone, highLatency, detour
    case destination(isDetour: Bool)
    case standard
}

internal struct RouteHopMilestones: Sendable, Equatable {
    let isExit: Bool
    let isBottleneck: Bool
    let isDetour: Bool
    let isDestination: Bool
}

internal enum HopDisplayKind: Sendable, Equatable {
    case hop(
        hop: TracerouteHop,
        milestones: RouteHopMilestones,
        coordinate: GlobeCoordinate?,
        distanceFromPrevPublicKm: Double?
    )
    case privateGroup(fromHop: Int, toHop: Int, count: Int, rttMs: Int?, expanded: Bool)
    case foldedSilent(fromHop: Int, toHop: Int, count: Int)
}

internal struct HopDisplayEntry: Identifiable, Sendable, Equatable {
    let id: String
    let kind: HopDisplayKind
    let spineStyle: RouteSpineStyle
    let isFirst: Bool
    let isLast: Bool
}

internal struct RouteMilestoneBadgeSpec: Identifiable, Sendable {
    let id: String
    let text: String
    let color: Color
}

/// Pure non-View presentation builders for `ProxyRoutePathView`.
internal enum RoutePathPresentationBuilder {
    private static let mergeProximityDegrees: Double = 0.6

    private struct ResolvedHopGeo {
        let coordinate: GlobeCoordinate
        let localizedLabel: String
        let airportCode: String?
        let countryCode: String?
    }

    private struct RawMapNode {
        var id: String
        var hopNumber: Int? = nil
        var representedHopNumbers: [Int] = []
        var coordinate: GlobeCoordinate
        var label: String
        var airportCode: String? = nil
        var countryCode: String? = nil
        var carrierTag: String? = nil
        var asnOrg: String? = nil
        var deltaRttMs: Double? = nil
        var rttMs: Double? = nil
        var isDetour: Bool = false
        var isBottleneck: Bool = false

        mutating func merge(hop: TracerouteHop, geo: ResolvedHopGeo, orgSummary: String) {
            id = "hop-\(hop.hop)"
            hopNumber = hop.hop
            if !representedHopNumbers.contains(hop.hop) { representedHopNumbers.append(hop.hop) }
            coordinate = geo.coordinate
            label = geo.localizedLabel
            airportCode = geo.airportCode ?? airportCode
            countryCode = geo.countryCode ?? countryCode
            carrierTag = hop.carrierTag ?? carrierTag
            if !orgSummary.isEmpty { asnOrg = orgSummary }
            if deltaRttMs != nil || hop.deltaRttMs != nil {
                deltaRttMs = (deltaRttMs ?? 0) + (hop.deltaRttMs ?? 0)
            }
            rttMs = hop.rttMs ?? rttMs
            isDetour = isDetour || hop.isDetour
            isBottleneck = isBottleneck || hop.isBottleneck
        }

        func makeRouteMapNode(distanceFromPrevKm: Double?, isOrigin: Bool, isDestination: Bool) -> RouteMapNode {
            RouteMapNode(
                id: id, hopNumber: hopNumber, representedHopNumbers: representedHopNumbers,
                coordinate: coordinate, label: label, airportCode: airportCode,
                countryCode: countryCode, carrierTag: carrierTag, asnOrg: asnOrg,
                deltaRttMs: deltaRttMs, rttMs: rttMs, distanceFromPrevKm: distanceFromPrevKm,
                isOrigin: isOrigin, isDestination: isDestination,
                isDetour: isDetour, isBottleneck: isBottleneck
            )
        }
    }

    // MARK: - 2D Map Nodes & Header Summaries

    static func buildMapNodes(
        report: RouteTraceReport?,
        snapshot: ProxyRoutePathSnapshot?,
        egress: ProxyEgressIdentity?,
        l10n: L10n
    ) -> [RouteMapNode] {
        let preferCN = l10n.prefersChineseCities
        var rawPoints: [RawMapNode] = []

        if let report {
            for hop in report.hops where !hop.isSilent && !hop.isPrivateOrFakeIP {
                guard let resolved = resolveHopGeo(hop, preferChinese: preferCN) else { continue }
                let orgSummary = formattedASNOrg(hop: hop)
                if let last = rawPoints.last, isNear(last.coordinate, resolved.coordinate) {
                    rawPoints[rawPoints.count - 1].merge(hop: hop, geo: resolved, orgSummary: orgSummary)
                } else {
                    var node = RawMapNode(id: "hop-\(hop.hop)", coordinate: resolved.coordinate, label: resolved.localizedLabel)
                    node.merge(hop: hop, geo: resolved, orgSummary: orgSummary)
                    rawPoints.append(node)
                }
            }
        }

        // Offline 0ms POP / City coordinate fallback so the 2D route map immediately renders real coordinates
        if rawPoints.count < 2 {
            appendFallbackPOP(
                id: "fallback-egress",
                query: snapshot?.egressCity ?? egress?.city,
                preferChinese: preferCN,
                asnOrg: snapshot?.egressASNOrg ?? egress?.organization,
                rttMs: egress?.latencyMs.map(Double.init) ?? snapshot?.edgeLatencyMs.map(Double.init),
                preferQueryCode: false,
                into: &rawPoints
            )
            if let colo = snapshot?.edgeColoCode, !colo.isEmpty {
                appendFallbackPOP(
                    id: "fallback-pop-\(colo)",
                    query: colo,
                    preferChinese: preferCN,
                    rttMs: snapshot?.edgeLatencyMs.map(Double.init),
                    preferQueryCode: true,
                    into: &rawPoints
                )
            }
        }

        guard !rawPoints.isEmpty else { return [] }
        let capped = Array(rawPoints.prefix(7))
        return capped.enumerated().map { idx, item in
            let distanceKm = idx > 0
                ? GlobeProjection.greatCircleDistanceKm(from: capped[idx - 1].coordinate, to: item.coordinate)
                : nil
            return item.makeRouteMapNode(
                distanceFromPrevKm: distanceKm,
                isOrigin: idx == 0,
                isDestination: capped.count >= 2 && idx == capped.count - 1
            )
        }
    }

    static func resolvedMapTone(report: RouteTraceReport?, snapshot: ProxyRoutePathSnapshot?) -> RouteMapTone {
        guard let status = report?.verdict.status else {
            return snapshot != nil ? .healthy : .neutral
        }
        switch status {
        case .directOptimal, .directStandard: return .healthy
        case .detourDetected, .egressRestricted, .failed: return .detour
        case .blocked, .inconclusive, .tunEncapsulated: return .warning
        }
    }

    static func resolvedMapHeadline(
        report: RouteTraceReport?,
        snapshot: ProxyRoutePathSnapshot?,
        isTracing: Bool,
        l10n: L10n
    ) -> String {
        if let report {
            let base = l10n.sentinelRouteVerdictTitle(report.verdict.status)
            if let ratio = report.verdict.detourRatio, ratio >= 1.15 {
                return "\(base) · \(String(format: "%.1f×", ratio))"
            }
            return base
        }
        if isTracing { return l10n.sentinelRouteTracingShort }
        if let snapshot { return l10n.sentinelTopologyTitle(snapshot.topology) }
        return l10n.sentinelStatusUntested
    }

    static func resolvedMapMetrics(report: RouteTraceReport?, snapshot: ProxyRoutePathSnapshot?) -> String? {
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

    static func targetHeaderMeta(report: RouteTraceReport, snapshot: ProxyRoutePathSnapshot?) -> String {
        var parts: [String] = []
        if !report.targetDisplay.isEmpty { parts.append(report.targetDisplay) }
        if let colo = snapshot?.edgeColoCode, !colo.isEmpty { parts.append("POP \(colo)") }
        if let tls = snapshot?.tlsVersion, !tls.isEmpty {
            if let proto = snapshot?.httpProtocol, !proto.isEmpty {
                parts.append("\(tls) / \(proto)")
            } else {
                parts.append(tls)
            }
        }
        return parts.joined(separator: " · ")
    }

    // MARK: - Waterfall Hop Entries

    static func buildDisplayEntries(
        report: RouteTraceReport,
        expandPrivate: Bool,
        expandSilent: Bool
    ) -> [HopDisplayEntry] {
        let hops = report.hops
        guard !hops.isEmpty else { return [] }

        // 1. Identify milestone hop numbers across the full trace
        let publicHops = hops.filter { !$0.isSilent && !$0.isPrivateOrFakeIP }
        let responsiveCount = hops.filter { !$0.isSilent }.count
        let destinationHopNum: Int? = (responsiveCount >= 2 || report.earlyStoppedReason == .targetReached)
            ? (publicHops.last?.hop ?? hops.last(where: { !$0.isSilent })?.hop)
            : nil

        // Cross-border exit: last mainland CN public hop right before the first non-CN public hop
        let ccHops = publicHops.compactMap { hop -> (hop: Int, cc: String)? in
            guard let cc = hop.countryCode?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased(),
                  !cc.isEmpty
            else { return nil }
            return (hop.hop, cc)
        }
        let exitHopNum = zip(ccHops, ccHops.dropFirst())
            .first { $0.0.cc == "CN" && $0.1.cc != "CN" }?.0.hop

        // Bottleneck: explicit bottleneck flag or largest public delta >= 20ms
        let bottleneckHopNum = publicHops.first(where: \.isBottleneck)?.hop
            ?? publicHops
                .compactMap { hop -> (hop: Int, delta: Double)? in
                    guard let d = hop.deltaRttMs, d >= 20 else { return nil }
                    return (hop.hop, d)
                }
                .max { $0.delta < $1.delta }?.hop

        // 2. Precompute per-hop coordinates & distance from previous public hop
        var coordByHop: [Int: GlobeCoordinate] = [:]
        var distanceFromPrevByHop: [Int: Double] = [:]
        var lastPublicCoord: GlobeCoordinate?
        for hop in publicHops {
            guard let coord = resolveHopCoordinate(hop)?.coord else { continue }
            coordByHop[hop.hop] = coord
            if let prev = lastPublicCoord {
                let km = GlobeProjection.greatCircleDistanceKm(from: prev, to: coord)
                if km >= 1.0 { distanceFromPrevByHop[hop.hop] = km }
            }
            lastPublicCoord = coord
        }

        // 3. Assemble display rows with leading private-hop folding & consecutive silent-hop folding
        var rawItems: [(id: String, kind: HopDisplayKind, spine: RouteSpineStyle)] = []
        var leadingPrivateEnd = 0
        while leadingPrivateEnd < hops.count && isPrivateLANHop(hops[leadingPrivateEnd]) {
            leadingPrivateEnd += 1
        }

        var cursor = 0
        if leadingPrivateEnd >= 2 {
            let groupRttMs = hops[0..<leadingPrivateEnd]
                .compactMap(\.rttMs).last.map { max(0, Int($0.rounded())) }
            let fromHop = hops[0].hop
            let toHop = hops[leadingPrivateEnd - 1].hop
            let idPrefix = expandPrivate ? "private-open" : "private"
            rawItems.append((
                id: "\(idPrefix)-\(fromHop)-\(toHop)",
                kind: .privateGroup(fromHop: fromHop, toHop: toHop, count: leadingPrivateEnd, rttMs: groupRttMs, expanded: expandPrivate),
                spine: .localAccess
            ))
            if !expandPrivate { cursor = leadingPrivateEnd }
        }

        while cursor < hops.count {
            if hops[cursor].isSilent && !expandSilent {
                var j = cursor
                while j < hops.count && hops[j].isSilent { j += 1 }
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
            rawItems.append((
                id: "hop-\(hop.hop)",
                kind: .hop(
                    hop: hop, milestones: milestones,
                    coordinate: coordByHop[hop.hop],
                    distanceFromPrevPublicKm: distanceFromPrevByHop[hop.hop]
                ),
                spine: spineStyle(for: hop, isDestination: isDest, isBottleneck: milestones.isBottleneck)
            ))
            cursor += 1
        }

        let lastIndex = rawItems.count - 1
        return rawItems.enumerated().map { idx, item in
            HopDisplayEntry(id: item.id, kind: item.kind, spineStyle: item.spine, isFirst: idx == 0, isLast: idx == lastIndex)
        }
    }

    // MARK: - Row Formatting Helpers

    static func resolvedMilestoneTags(
        milestones: RouteHopMilestones,
        l10n: L10n,
        isDark: Bool,
        accentColor: Color
    ) -> [RouteMilestoneBadgeSpec] {
        let candidates: [(active: Bool, id: String, text: String, color: Color)] = [
            (milestones.isDetour, "detour", l10n.routeMilestoneDetour, HimalayaColor.statusRed(isDark)),
            (milestones.isDestination, "dest", l10n.routeMilestoneDest, HimalayaColor.statusGreen(isDark)),
            (milestones.isExit, "exit", l10n.routeMilestoneExit, accentColor),
            (milestones.isBottleneck, "bottleneck", l10n.routeMilestoneBottleneck, HimalayaColor.statusAmber(isDark)),
        ]
        return Array(candidates.lazy.filter(\.active).prefix(2).map {
            RouteMilestoneBadgeSpec(id: $0.id, text: $0.text, color: $0.color)
        })
    }

    static func localizedHopLocation(hop: TracerouteHop, l10n: L10n) -> String? {
        guard let loc = hop.location, !loc.isEmpty else { return nil }
        let (city, suffix) = splitCityAndSuffix(loc)
        let localizedCity = GlobeProjection.localizedCityName(city, preferChinese: l10n.prefersChineseCities)
        return suffix.map { "\(localizedCity), \($0)" } ?? localizedCity
    }

    static func formattedLocationAndASN(hop: TracerouteHop, l10n: L10n) -> String {
        var parts: [String] = []
        if let loc = localizedHopLocation(hop: hop, l10n: l10n), !loc.isEmpty {
            parts.append(loc)
        } else if let cc = hop.countryCode, !cc.isEmpty {
            parts.append(cc)
        }
        let asnOrg = formattedASNOrg(hop: hop)
        if !asnOrg.isEmpty { parts.append(asnOrg) }
        return parts.joined(separator: " · ")
    }

    static func formattedASNOrg(hop: TracerouteHop) -> String {
        [hop.asn, hop.org].compactMap { $0?.isEmpty == false ? $0 : nil }.joined(separator: " ")
    }

    static func formattedCoordinate(_ coord: GlobeCoordinate) -> String {
        let latDir = coord.lat >= 0 ? "N" : "S"
        let lonDir = coord.lon >= 0 ? "E" : "W"
        return String(format: "%.2f°%@, %.2f°%@", abs(coord.lat), latDir, abs(coord.lon), lonDir)
    }

    static func formatKilometers(_ km: Double) -> String {
        let value = max(0, Int(km.rounded()))
        guard value >= 1_000 else { return "\(value)" }
        return String(format: "%d,%03d", value / 1_000, value % 1_000)
    }

    static func carrierBadgeTone(hop: TracerouteHop) -> HimalayaBadgeTone {
        if hop.isDetour { return .red }
        return isPremiumCarrier(hop) ? .green : .neutral
    }

    static func narrowRTTSummary(hop: TracerouteHop) -> String {
        guard let rtt = hop.rttMs else { return "* * *" }
        let r = Int(rtt.rounded())
        if let d = hop.deltaRttMs { return "+\(max(0, Int(d.rounded())))ms / \(r)ms" }
        return "\(r)ms"
    }

    static func waterfallFractions(hop: TracerouteHop, maxRttMs: Double) -> (prev: CGFloat, delta: CGFloat) {
        let prev: CGFloat = hop.rttMs.map { rtt in
            CGFloat(min(1.0, max(0.0, max(0, rtt - (hop.deltaRttMs ?? 0)) / maxRttMs)))
        } ?? 0
        let delta: CGFloat = hop.deltaRttMs.map { d in
            CGFloat(min(1.0 - Double(prev), max(0.04, d / maxRttMs)))
        } ?? 0
        return (prev, delta)
    }

    // MARK: - Private Geo & Classification Helpers

    private static func isNear(_ a: GlobeCoordinate, _ b: GlobeCoordinate) -> Bool {
        abs(a.lat - b.lat) < mergeProximityDegrees && abs(a.lon - b.lon) < mergeProximityDegrees
    }

    private static func resolveHopCoordinate(
        _ hop: TracerouteHop
    ) -> (coord: GlobeCoordinate, pop: (location: String, countryCode: String, query: String)?)? {
        if let lat = hop.latitude, let lon = hop.longitude, lat.isFinite, lon.isFinite {
            return (GlobeCoordinate(lon: lon, lat: lat), nil)
        }
        if let loc = hop.location, !loc.isEmpty,
           let pop = OfflineCarrierClassifier.lookupPOPCoordinate(coloOrCity: loc)
        {
            return (GlobeCoordinate(lon: pop.longitude, lat: pop.latitude), (pop.location, pop.countryCode, loc))
        }
        return nil
    }

    private static func resolveHopGeo(_ hop: TracerouteHop, preferChinese: Bool) -> ResolvedHopGeo? {
        guard let resolved = resolveHopCoordinate(hop) else { return nil }
        if let pop = resolved.pop {
            let rawCity = splitCityAndSuffix(pop.location).city
            return ResolvedHopGeo(
                coordinate: resolved.coord,
                localizedLabel: GlobeProjection.localizedCityName(rawCity, preferChinese: preferChinese),
                airportCode: GlobeProjection.airportCode(forCityOrPOP: rawCity)
                    ?? GlobeProjection.airportCode(forCityOrPOP: pop.query),
                countryCode: hop.countryCode ?? pop.countryCode
            )
        }
        let rawCity: String? = (hop.location?.isEmpty == false) ? splitCityAndSuffix(hop.location ?? "").city : nil
        let label = rawCity.flatMap { $0.isEmpty ? nil : GlobeProjection.localizedCityName($0, preferChinese: preferChinese) }
            ?? hop.countryCode.flatMap { $0.isEmpty ? nil : $0 }
            ?? "#\(hop.hop)"
        return ResolvedHopGeo(
            coordinate: resolved.coord,
            localizedLabel: label,
            airportCode: rawCity.flatMap { GlobeProjection.airportCode(forCityOrPOP: $0) },
            countryCode: hop.countryCode
        )
    }

    private static func appendFallbackPOP(
        id: String,
        query: String?,
        preferChinese: Bool,
        asnOrg: String? = nil,
        rttMs: Double? = nil,
        preferQueryCode: Bool,
        into nodes: inout [RawMapNode]
    ) {
        guard let query, !query.isEmpty,
              let pop = OfflineCarrierClassifier.lookupPOPCoordinate(coloOrCity: query)
        else { return }
        let coord = GlobeCoordinate(lon: pop.longitude, lat: pop.latitude)
        guard !nodes.contains(where: { isNear($0.coordinate, coord) }) else { return }
        let rawCity = splitCityAndSuffix(pop.location).city
        let code: String? = if preferQueryCode {
            GlobeProjection.airportCode(forCityOrPOP: query)
                ?? GlobeProjection.airportCode(forCityOrPOP: rawCity)
                ?? (query.count == 3 ? query.uppercased() : nil)
        } else {
            GlobeProjection.airportCode(forCityOrPOP: rawCity)
                ?? GlobeProjection.airportCode(forCityOrPOP: query)
        }
        nodes.append(
            RawMapNode(
                id: id, coordinate: coord,
                label: GlobeProjection.localizedCityName(rawCity, preferChinese: preferChinese),
                airportCode: code, countryCode: pop.countryCode, asnOrg: asnOrg, rttMs: rttMs
            )
        )
    }

    private static func splitCityAndSuffix(_ raw: String) -> (city: String, suffix: String?) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let comma = trimmed.firstIndex(of: ",") else { return (trimmed, nil) }
        let city = String(trimmed[..<comma]).trimmingCharacters(in: .whitespacesAndNewlines)
        let suffix = String(trimmed[trimmed.index(after: comma)...]).trimmingCharacters(in: .whitespacesAndNewlines)
        return city.isEmpty ? (trimmed, nil) : (city, suffix.isEmpty ? nil : suffix)
    }

    private static func isPrivateLANHop(_ hop: TracerouteHop) -> Bool {
        guard hop.isPrivateOrFakeIP, !hop.isSilent else { return false }
        return !(hop.ip.map(OfflineCarrierClassifier.isFakeIP) ?? false)
    }

    private static func isPremiumCarrier(_ hop: TracerouteHop) -> Bool {
        guard let tag = hop.carrierTag, !tag.isEmpty else { return false }
        return tag.contains("CN2") || tag.contains("9929") || tag.contains("CMIN2")
    }

    private static func spineStyle(for hop: TracerouteHop, isDestination: Bool, isBottleneck: Bool) -> RouteSpineStyle {
        if isDestination { return .destination(isDetour: hop.isDetour) }
        if hop.isSilent { return .silent }
        if hop.isDetour { return .detour }
        if isBottleneck || (hop.deltaRttMs ?? 0) >= 60 { return .highLatency }
        if hop.isPrivateOrFakeIP { return .localAccess }
        if isPremiumCarrier(hop) || (hop.deltaRttMs ?? 0) < 35 { return .premiumBackbone }
        return .standard
    }
}
