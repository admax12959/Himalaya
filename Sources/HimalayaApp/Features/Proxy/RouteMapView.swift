import AppKit
import CoreText
import HimalayaCore
import HimalayaDesign
import Observation
import SwiftUI

// MARK: - Public Feature Model Types

internal struct RouteMapNode: Identifiable, Sendable, Equatable, Hashable {
    let id: String
    let hopNumber: Int?
    let representedHopNumbers: [Int]
    let coordinate: GlobeCoordinate
    let label: String
    let airportCode: String?
    let countryCode: String?
    let carrierTag: String?
    let asnOrg: String?
    let deltaRttMs: Double?
    let rttMs: Double?
    let distanceFromPrevKm: Double?
    let isOrigin: Bool
    let isDestination: Bool
    let isDetour: Bool
    let isBottleneck: Bool

    nonisolated init(
        id: String,
        hopNumber: Int?,
        representedHopNumbers: [Int]? = nil,
        coordinate: GlobeCoordinate,
        label: String,
        airportCode: String? = nil,
        countryCode: String? = nil,
        carrierTag: String? = nil,
        asnOrg: String? = nil,
        deltaRttMs: Double? = nil,
        rttMs: Double? = nil,
        distanceFromPrevKm: Double? = nil,
        isOrigin: Bool = false,
        isDestination: Bool = false,
        isDetour: Bool = false,
        isBottleneck: Bool = false
    ) {
        self.id = id
        self.hopNumber = hopNumber
        if let representedHopNumbers, !representedHopNumbers.isEmpty {
            self.representedHopNumbers = representedHopNumbers
        } else if let hopNumber {
            self.representedHopNumbers = [hopNumber]
        } else {
            self.representedHopNumbers = []
        }
        self.coordinate = coordinate
        self.label = label
        self.airportCode = airportCode
        self.countryCode = countryCode
        self.carrierTag = carrierTag
        self.asnOrg = asnOrg
        self.deltaRttMs = deltaRttMs
        self.rttMs = rttMs
        self.distanceFromPrevKm = distanceFromPrevKm
        self.isOrigin = isOrigin
        self.isDestination = isDestination
        self.isDetour = isDetour
        self.isBottleneck = isBottleneck
    }

    nonisolated var pinDisplayLabel: String {
        guard let code = airportCode, !code.isEmpty else {
            return label
        }
        if label.isEmpty || label.caseInsensitiveCompare(code) == .orderedSame {
            return code
        }
        return "\(code) \(label)"
    }

    nonisolated var shortCodeOrLabel: String {
        if let code = airportCode, !code.isEmpty {
            return code
        }
        return label
    }

    nonisolated var hasDistinctCityName: Bool {
        guard let code = airportCode, !code.isEmpty else { return false }
        return !label.isEmpty && label.caseInsensitiveCompare(code) != .orderedSame
    }

    nonisolated func matches(hopNumber targetHop: Int?) -> Bool {
        guard let targetHop else { return false }
        if hopNumber == targetHop {
            return true
        }
        return representedHopNumbers.contains(targetHop)
    }
}

internal enum RouteMapTone: Sendable, Equatable {
    case healthy
    case detour
    case warning
    case neutral
}

// MARK: - Scheme C Immutable Route Geometry & CoreText Measurements

private enum RouteMapSegmentSemantic: Sendable, Equatable {
    case accentHealthy
    case neutralHealthy
    case bottleneck
    case detour
}

private struct RouteMapSegment: Identifiable, Sendable, Equatable {
    let id: String
    let index: Int
    let totalCount: Int
    let fromNodeID: String
    let toNodeID: String
    let fromCode: String
    let toCode: String
    let carrierOrASN: String?
    let deltaRttMs: Double?
    let distanceKm: Double?
    let samples: [RouteMapMercatorPoint]
    let shadowSamples: [RouteMapMercatorPoint]
    let semantic: RouteMapSegmentSemantic

    nonisolated var isAnomaly: Bool {
        semantic == .bottleneck || semantic == .detour
    }

    nonisolated init(
        id: String,
        index: Int,
        totalCount: Int,
        fromNodeID: String,
        toNodeID: String,
        fromCode: String,
        toCode: String,
        carrierOrASN: String?,
        deltaRttMs: Double?,
        distanceKm: Double?,
        samples: [RouteMapMercatorPoint],
        shadowSamples: [RouteMapMercatorPoint],
        semantic: RouteMapSegmentSemantic
    ) {
        self.id = id
        self.index = index
        self.totalCount = totalCount
        self.fromNodeID = fromNodeID
        self.toNodeID = toNodeID
        self.fromCode = fromCode
        self.toCode = toCode
        self.carrierOrASN = carrierOrASN
        self.deltaRttMs = deltaRttMs
        self.distanceKm = distanceKm
        self.samples = samples
        self.shadowSamples = shadowSamples
        self.semantic = semantic
    }
}

@MainActor
private enum RouteMapTextMetrics {
    static func measure(_ text: String, font: NSFont, kern: CGFloat = 0) -> Double {
        guard !text.isEmpty else { return 0 }
        var attrs: [NSAttributedString.Key: Any] = [.font: font]
        if kern != 0 {
            attrs[.kern] = kern
        }
        let attr = NSAttributedString(string: text, attributes: attrs)
        let line = CTLineCreateWithAttributedString(attr)
        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        var leading: CGFloat = 0
        let width = CTLineGetTypographicBounds(line, &ascent, &descent, &leading)
        return width.isFinite ? max(0, Double(width)) : 0
    }

    static func measureNodeLabel(node: RouteMapNode) -> (fullWidth: Double, codeOnlyWidth: Double) {
        let codeFont = NSFont.systemFont(ofSize: 10.5, weight: .semibold)
        let cityFont = NSFont.systemFont(ofSize: 11.0, weight: .regular)
        let horizontalPad = 12.0 // 6pt each side for fog/pill breathing room

        if let code = node.airportCode, !code.isEmpty {
            let codeW = measure(code, font: codeFont, kern: 0.4)
            let codeOnly = ceil(codeW + horizontalPad)
            if node.hasDistinctCityName {
                let cityW = measure(node.label, font: cityFont)
                let full = ceil(codeW + 4.0 + cityW + horizontalPad)
                return (fullWidth: max(28.0, full), codeOnlyWidth: max(24.0, codeOnly))
            }
            return (fullWidth: max(24.0, codeOnly), codeOnlyWidth: max(24.0, codeOnly))
        } else {
            let labelW = ceil(measure(node.label, font: codeFont) + horizontalPad)
            return (fullWidth: max(26.0, labelW), codeOnlyWidth: max(26.0, labelW))
        }
    }

    static func measureDeltaPillText(deltaMs: Int) -> Double {
        let numFont = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .semibold)
        let unitFont = NSFont.systemFont(ofSize: 9.5, weight: .medium)
        let numW = measure("+\(deltaMs)", font: numFont)
        let unitW = measure("ms", font: unitFont)
        return ceil(numW + 2.5 + unitW)
    }
}

private struct RouteMapRoute: Sendable, Equatable {
    let revision: UInt64
    let nodes: [RouteMapNode]
    let tone: RouteMapTone
    let unwrappedMercatorNodes: [RouteMapMercatorPoint]
    let routeCenterU: Double
    let segments: [RouteMapSegment]
    let idealSamples: [RouteMapMercatorPoint]
    let hasAnyAnomaly: Bool
    let endpointLabelHalfWidth: Double
    let annotationNodes: [RouteMapAnnotationNodeInput]
    let annotationSegments: [RouteMapAnnotationSegmentInput]
    let incomingSemanticByNodeID: [String: RouteMapSegmentSemantic]

    nonisolated static let empty = RouteMapRoute(
        revision: 0,
        nodes: [],
        tone: .neutral,
        unwrappedMercatorNodes: [],
        routeCenterU: RouteMapProjection.mercatorU(lon: RouteMapProjection.defaultCamera.lon),
        segments: [],
        idealSamples: [],
        hasAnyAnomaly: false,
        endpointLabelHalfWidth: 40.0,
        annotationNodes: [],
        annotationSegments: [],
        incomingSemanticByNodeID: [:]
    )

    @MainActor
    static func build(
        revision: UInt64,
        nodes: [RouteMapNode],
        tone: RouteMapTone
    ) -> RouteMapRoute {
        let unwrappedCoords = RouteMapProjection.unwrapRouteCoordinates(nodes.map(\.coordinate))
        let mercatorNodes = unwrappedCoords.map(RouteMapProjection.projectMercator)

        let centerU: Double = {
            guard !mercatorNodes.isEmpty else {
                return RouteMapProjection.mercatorU(lon: RouteMapProjection.defaultCamera.lon)
            }
            var minU = Double.greatestFiniteMagnitude
            var maxU = -Double.greatestFiniteMagnitude
            for pt in mercatorNodes {
                if pt.u < minU { minU = pt.u }
                if pt.u > maxU { maxU = pt.u }
            }
            return (minU + maxU) * 0.5
        }()

        // Structural clash-elimination rule (§2.2):
        // If ANY anomaly exists in the route, healthy segments drop to neutral textSecondary so
        // theme.accent (e.g. Alpenglow amber) and semantic statusAmber/statusRed never share the screen.
        let hasAnyAnomaly = (tone == .detour)
            || nodes.contains(where: { $0.isDetour || $0.isBottleneck })

        var segs: [RouteMapSegment] = []
        var annSegs: [RouteMapAnnotationSegmentInput] = []
        var incomingByNode: [String: RouteMapSegmentSemantic] = [:]

        if nodes.count >= 2 && unwrappedCoords.count == nodes.count {
            let total = nodes.count - 1
            segs.reserveCapacity(total)
            annSegs.reserveCapacity(total)

            for idx in 0..<total {
                let from = nodes[idx]
                let to = nodes[idx + 1]
                let samples = RouteMapProjection.greatCircleMercatorSamples(
                    fromUnwrapped: unwrappedCoords[idx],
                    toUnwrapped: unwrappedCoords[idx + 1],
                    steps: 44,
                    ensureSubtleShortHopArch: true
                )
                let shadowSamples = RouteMapProjection.groundShadowMercatorSamples(forArcSamples: samples)

                let segSemantic: RouteMapSegmentSemantic = {
                    if to.isDetour || from.isDetour {
                        return .detour
                    }
                    if to.isBottleneck {
                        return .bottleneck
                    }
                    if tone == .neutral || hasAnyAnomaly {
                        return .neutralHealthy
                    }
                    return .accentHealthy
                }()

                // Compute segment delta RTT preserving negative ICMP artifacts (never clamped to +0)
                let deltaRtt: Double? = {
                    if let curRtt = from.rttMs, let nextRtt = to.rttMs, curRtt.isFinite, nextRtt.isFinite {
                        return nextRtt - curRtt
                    }
                    if let d = to.deltaRttMs, d.isFinite {
                        return d
                    }
                    return nil
                }()

                let segID = "seg-\(idx)-\(from.id)-\(to.id)"
                let carrierOrASN: String? = {
                    if let tag = to.carrierTag, !tag.isEmpty { return tag }
                    if let tag = from.carrierTag, !tag.isEmpty { return tag }
                    if let org = to.asnOrg, !org.isEmpty { return org }
                    return nil
                }()

                let seg = RouteMapSegment(
                    id: segID,
                    index: idx,
                    totalCount: total,
                    fromNodeID: from.id,
                    toNodeID: to.id,
                    fromCode: from.shortCodeOrLabel,
                    toCode: to.shortCodeOrLabel,
                    carrierOrASN: carrierOrASN,
                    deltaRttMs: deltaRtt,
                    distanceKm: to.distanceFromPrevKm,
                    samples: samples,
                    shadowSamples: shadowSamples,
                    semantic: segSemantic
                )
                segs.append(seg)
                incomingByNode[to.id] = segSemantic

                let pillTextWidth: Double = {
                    guard let deltaRtt, deltaRtt >= 1.0 else { return 0 }
                    return RouteMapTextMetrics.measureDeltaPillText(deltaMs: Int(deltaRtt.rounded()))
                }()
                annSegs.append(
                    RouteMapAnnotationSegmentInput(
                        id: segID,
                        index: idx,
                        samples: samples,
                        deltaRttMs: deltaRtt,
                        isAnomaly: seg.isAnomaly,
                        pillTextWidth: pillTextWidth
                    )
                )
            }
        }

        let ideal: [RouteMapMercatorPoint] = {
            guard unwrappedCoords.count >= 2,
                  let firstUnwrapped = unwrappedCoords.first,
                  let lastUnwrapped = unwrappedCoords.last
            else {
                return []
            }
            let shortestDeltaLon = GlobeProjection.normalizeLongitude(lastUnwrapped.lon - firstUnwrapped.lon)
            let directTarget = GlobeCoordinate(
                lon: firstUnwrapped.lon + shortestDeltaLon,
                lat: lastUnwrapped.lat
            )
            return RouteMapProjection.greatCircleMercatorSamples(
                fromUnwrapped: firstUnwrapped,
                toUnwrapped: directTarget,
                steps: 48,
                ensureSubtleShortHopArch: false
            )
        }()

        var annNodes: [RouteMapAnnotationNodeInput] = []
        annNodes.reserveCapacity(nodes.count)
        var maxEndpointHalfW = 40.0

        for (idx, node) in nodes.enumerated() {
            let measured = RouteMapTextMetrics.measureNodeLabel(node: node)
            if node.isOrigin || node.isDestination {
                maxEndpointHalfW = max(maxEndpointHalfW, measured.fullWidth * 0.5)
            }
            annNodes.append(
                RouteMapAnnotationNodeInput(
                    id: node.id,
                    index: idx,
                    mercator: mercatorNodes[idx],
                    isOrigin: node.isOrigin,
                    isDestination: node.isDestination,
                    isDetour: node.isDetour,
                    isBottleneck: node.isBottleneck,
                    fullLabelWidth: measured.fullWidth,
                    codeOnlyLabelWidth: measured.codeOnlyWidth,
                    hasDistinctCode: node.hasDistinctCityName
                )
            )
        }

        return RouteMapRoute(
            revision: revision,
            nodes: nodes,
            tone: tone,
            unwrappedMercatorNodes: mercatorNodes,
            routeCenterU: centerU,
            segments: segs,
            idealSamples: ideal,
            hasAnyAnomaly: hasAnyAnomaly,
            endpointLabelHalfWidth: maxEndpointHalfW,
            annotationNodes: annNodes,
            annotationSegments: annSegs,
            incomingSemanticByNodeID: incomingByNode
        )
    }
}

// MARK: - Process-Lifetime Vector Caches (Zero Per-Frame Polygon / Dot Loops)

private struct CachedDotTilePath: Sendable {
    let minU: Double
    let maxU: Double
    let minV: Double
    let maxV: Double
    let unitPath: Path
}

private enum RouteMapVectorCache {
    /// Near-zero Mercator segment length (`1e-5` -> `0.008pt` at 1x, `0.05pt` at 6.5x)
    /// so Metal float32 vertex shaders never collapse segments to degenerate zero-length,
    /// while `lineCap: .round` strokes render mathematically constant-diameter dots at all zooms.
    private nonisolated static let dotSegmentEpsilon: Double = 1e-5

    nonisolated static let unitLandPath: Path = {
        var path = Path()
        for polygon in RouteMapProjection.worldSmoothedCoastlinesMercator {
            let pts = polygon.points
            guard pts.count >= 4 else { continue }
            path.move(to: CGPoint(x: pts[0].u, y: pts[0].v))
            for idx in 1..<pts.count {
                path.addLine(to: CGPoint(x: pts[idx].u, y: pts[idx].v))
            }
            path.closeSubpath()
        }
        return path
    }()

    nonisolated static let dotMatrixTilePaths: [[CachedDotTilePath]] = {
        RouteMapDotMatrix.levels.map { tiles in
            tiles.map { tile in
                var path = Path()
                for pt in tile.points {
                    path.move(to: CGPoint(x: pt.u, y: pt.v))
                    path.addLine(to: CGPoint(x: pt.u + dotSegmentEpsilon, y: pt.v))
                }
                return CachedDotTilePath(
                    minU: tile.minU,
                    maxU: tile.maxU,
                    minV: tile.minV,
                    maxV: tile.maxV,
                    unitPath: path
                )
            }
        }
    }()
}

// MARK: - Scheme C Himalaya Edition Palette (Spec §2.2)

private struct RouteMapPalette: Sendable, Equatable {
    let isDark: Bool
    let increasedContrast: Bool
    let accent: Color

    var oceanCenter: Color {
        isDark
            ? Color(red: 0x1B / 255.0, green: 0x1E / 255.0, blue: 0x23 / 255.0) // #1B1E23
            : Color(red: 0xFC / 255.0, green: 0xFC / 255.0, blue: 0xFD / 255.0) // #FCFCFD
    }

    var oceanEdge: Color {
        isDark
            ? Color(red: 0x15 / 255.0, green: 0x17 / 255.0, blue: 0x1B / 255.0) // #15171B
            : Color(red: 0xF2 / 255.0, green: 0xF4 / 255.0, blue: 0xF7 / 255.0) // #F2F4F7
    }

    var landTint: Color {
        isDark
            ? Color(red: 0x20 / 255.0, green: 0x23 / 255.0, blue: 0x29 / 255.0) // #202329
            : Color(red: 0xEE / 255.0, green: 0xF1 / 255.0, blue: 0xF4 / 255.0) // #EEF1F4
    }

    var landDot: Color {
        if increasedContrast {
            return isDark
                ? Color(red: 0x4A / 255.0, green: 0x50 / 255.0, blue: 0x5A / 255.0) // #4A505A
                : Color(red: 0xB9 / 255.0, green: 0xC1 / 255.0, blue: 0xCC / 255.0) // #B9C1CC
        }
        return isDark
            ? Color(red: 0x3A / 255.0, green: 0x3F / 255.0, blue: 0x47 / 255.0) // #3A3F47
            : Color(red: 0xCD / 255.0, green: 0xD3 / 255.0, blue: 0xDB / 255.0) // #CDD3DB
    }

    var dotDiameter: CGFloat {
        isDark ? 1.6 : 1.5
    }

    var graticule: Color {
        isDark
            ? Color.white.opacity(0.028)
            : Color(red: 0x16 / 255.0, green: 0x1E / 255.0, blue: 0x2E / 255.0).opacity(0.03)
    }

    var routeNeutral: Color {
        HimalayaColor.textSecondary(isDark)
    }

    var routeCasing: Color {
        oceanCenter.opacity(increasedContrast ? 1.0 : 0.95)
    }

    var idealArcStroke: Color {
        isDark
            ? Color(red: 0x79 / 255.0, green: 0x82 / 255.0, blue: 0x93 / 255.0).opacity(0.85) // #798293
            : Color(red: 0x86 / 255.0, green: 0x90 / 255.0, blue: 0xA2 / 255.0).opacity(0.85) // #8690A2
    }

    var pinCollar: Color {
        HimalayaColor.cardSurface(isDark)
    }

    var labelFog: Color {
        oceanCenter.opacity(0.92)
    }

    var pillSurface: Color {
        oceanCenter.opacity(0.94)
    }

    var hudFill: Color {
        isDark
            ? Color(red: 0x27 / 255.0, green: 0x2A / 255.0, blue: 0x31 / 255.0).opacity(0.92) // #272A31
            : Color(red: 0xFB / 255.0, green: 0xFC / 255.0, blue: 0xFC / 255.0).opacity(0.92) // #FBFCFC
    }

    var hudFillHover: Color {
        HimalayaColor.controlSurfaceHover(isDark)
    }

    var hudStroke: Color {
        HimalayaColor.borderSubtle(isDark, increasedContrast: increasedContrast)
    }

    var hudDivider: Color {
        isDark ? Color.white.opacity(0.10) : Color.black.opacity(0.085)
    }

    var hudShadow: Color {
        isDark
            ? Color.black.opacity(0.32)
            : Color(red: 0x16 / 255.0, green: 0x1E / 255.0, blue: 0x2E / 255.0).opacity(0.065)
    }

    var badgeShadow: Color {
        isDark
            ? Color.black.opacity(0.42)
            : Color(red: 0x16 / 255.0, green: 0x1E / 255.0, blue: 0x2E / 255.0).opacity(0.09)
    }

    var textPrimary: Color { HimalayaColor.textPrimary(isDark) }
    var textSecondary: Color { HimalayaColor.textSecondary(isDark) }
    var textTertiary: Color { HimalayaColor.textTertiary(isDark) }

    nonisolated func segmentColor(_ semantic: RouteMapSegmentSemantic) -> Color {
        switch semantic {
        case .accentHealthy:
            return accent
        case .neutralHealthy:
            return HimalayaColor.textSecondary(isDark)
        case .bottleneck:
            return HimalayaColor.statusAmber(isDark)
        case .detour:
            return HimalayaColor.statusRed(isDark)
        }
    }

    nonisolated func groundShadowColor(opacityFactor: Double, dimmed: Bool) -> Color {
        let base = isDark ? 0.50 : 0.10
        let alpha = base * opacityFactor * (dimmed ? 0.40 : 1.0)
        if isDark {
            return Color.black.opacity(alpha)
        }
        return Color(red: 0x16 / 255.0, green: 0x1E / 255.0, blue: 0x2E / 255.0).opacity(alpha)
    }
}

// MARK: - Interactive Hover Target & Anchored Zoom State

private enum RouteMapHoverTarget: Sendable, Equatable {
    case node(String)
    case leg(Int)
}

private struct RouteMapAnchorZoomTransition: Sendable, Equatable {
    let screenX: Double
    let screenY: Double
    let geoAnchor: RouteMapMercatorPoint
}

// MARK: - @Observable RouteMapModel (Single Source of Truth, Isolated Observation)

@MainActor
@Observable
private final class RouteMapModel {
    var route: RouteMapRoute
    var cameraMachine: RouteMapCameraMachine
    var anchorZoomTransition: RouteMapAnchorZoomTransition? = nil
    var layout: RouteMapAnnotationLayout = .empty
    var hover: RouteMapHoverTarget? = nil
    var externalHoveredNodeID: String? = nil
    var focusedNodeID: String? = nil
    var showIdealArc: Bool = false
    var arcProgress: Double = 1.0
    var controlsVisible: Bool = false
    var isControlClusterFocused: Bool = false
    var scrollZoomHintActive: Bool = false
    var measuredSize: CGSize = .zero
    var displayScale: CGFloat = 2.0

    @ObservationIgnored private var nextRevision: UInt64 = 1
    @ObservationIgnored private var panStartCamera: RouteMapCamera? = nil
    @ObservationIgnored private var panStartViewport: RouteMapViewport? = nil
    @ObservationIgnored private var hasShownScrollZoomHint: Bool = false
    @ObservationIgnored private var isPointerInsideMap: Bool = false
    @ObservationIgnored private var rawHoverTarget: RouteMapHoverTarget? = nil

    @ObservationIgnored private var routeRefitTask: Task<Void, Never>? = nil
    @ObservationIgnored private var hoverTask: Task<Void, Never>? = nil
    @ObservationIgnored private var zoomSettleTask: Task<Void, Never>? = nil
    @ObservationIgnored private var animationSettleTask: Task<Void, Never>? = nil
    @ObservationIgnored private var controlsFadeTask: Task<Void, Never>? = nil
    @ObservationIgnored private var scrollHintTask: Task<Void, Never>? = nil
    @ObservationIgnored private var replayTask: Task<Void, Never>? = nil

    init(initialNodes: [RouteMapNode], initialTone: RouteMapTone) {
        self.route = RouteMapRoute.build(revision: 1, nodes: initialNodes, tone: initialTone)
        self.cameraMachine = RouteMapCameraMachine(initialMode: .awaitingGeometry)
        self.showIdealArc = (initialTone == .detour)
        self.controlsVisible = (initialTone == .detour)
    }

    var camera: RouteMapCamera { cameraMachine.camera }
    var isReady: Bool { cameraMachine.isReady }
    var showsResetButton: Bool { cameraMachine.showsResetButton }
    var isPanning: Bool { cameraMachine.isPanning }
    var isZooming: Bool { cameraMachine.isZooming }

    var canZoomOut: Bool {
        camera.zoom > RouteMapProjection.minZoom + 0.01
    }

    var canZoomIn: Bool {
        camera.zoom < RouteMapProjection.maxZoom - 0.01
    }

    var activeHighlightTarget: RouteMapHoverTarget? {
        if let hover { return hover }
        if let externalHoveredNodeID { return .node(externalHoveredNodeID) }
        if let focusedNodeID { return .node(focusedNodeID) }
        return nil
    }

    func teardown() {
        routeRefitTask?.cancel()
        routeRefitTask = nil
        hoverTask?.cancel()
        hoverTask = nil
        zoomSettleTask?.cancel()
        zoomSettleTask = nil
        animationSettleTask?.cancel()
        animationSettleTask = nil
        controlsFadeTask?.cancel()
        controlsFadeTask = nil
        scrollHintTask?.cancel()
        scrollHintTask = nil
        replayTask?.cancel()
        replayTask = nil
    }

    // MARK: - Geometry & Route Lifecycle

    func handleGeometryMeasured(_ size: CGSize, displayScale: CGFloat) {
        guard size.width > 40, size.height > 40 else { return }
        self.displayScale = max(1.0, displayScale)

        let sizeChanged = abs(measuredSize.width - size.width) >= 1.0
            || abs(measuredSize.height - size.height) >= 1.0
        guard !cameraMachine.isReady || sizeChanged else { return }
        measuredSize = size

        let fit = computeAutoFitCamera(for: route, size: size)
        let clampedLat = clampedCurrentLatitude(for: size)
        anchorZoomTransition = nil
        let transition = cameraMachine.send(
            .geometryMeasured(autoFitCamera: fit, clampedCurrentLat: clampedLat)
        )
        if transition.shouldSolveLayout {
            solveLayout(preserveHysteresis: true)
        }
    }

    func syncRoute(nodes: [RouteMapNode], tone: RouteMapTone, reduceMotion: Bool) {
        guard route.nodes != nodes || route.tone != tone else { return }
        nextRevision &+= 1
        let updated = RouteMapRoute.build(revision: nextRevision, nodes: nodes, tone: tone)
        route = updated

        if tone == .detour {
            showIdealArc = true
            controlsVisible = true
        } else if !isPointerInsideMap && !isControlClusterFocused {
            showIdealArc = false
            controlsVisible = false
        } else {
            showIdealArc = false
        }

        // Clear stale hover if node no longer exists
        if case .node(let id) = hover, !nodes.contains(where: { $0.id == id }) {
            hover = nil
            rawHoverTarget = nil
        }

        guard cameraMachine.isReady, measuredSize.width > 40, measuredSize.height > 40 else {
            return
        }

        // Coalesce rapid live-trace updates by 250ms; never refit if user owns camera (§3.2)
        routeRefitTask?.cancel()
        if cameraMachine.allowsAutoRefit {
            let expectedRevision = updated.revision
            routeRefitTask = Task { @MainActor [weak self] in
                do {
                    try await Task.sleep(for: .milliseconds(250))
                } catch {
                    return
                }
                guard let self, !Task.isCancelled, self.route.revision == expectedRevision else { return }
                let fit = self.computeAutoFitCamera(for: self.route, size: self.measuredSize)
                let continuousFit = self.continuousLongitudeCamera(toward: fit)
                self.anchorZoomTransition = nil
                let transition = self.cameraMachine.send(.routeRevisionChanged(autoFitCamera: continuousFit))
                if transition.shouldAnimate && !reduceMotion {
                    self.scheduleAnimationSettle(runID: transition.runID, durationMs: 240)
                } else {
                    _ = self.cameraMachine.send(.animationCompleted(runID: transition.runID))
                }
                if transition.shouldSolveLayout {
                    self.solveLayout(preserveHysteresis: false)
                }
            }
        } else {
            let transition = cameraMachine.send(
                .routeRevisionChanged(autoFitCamera: cameraMachine.camera)
            )
            if transition.shouldSolveLayout {
                solveLayout(preserveHysteresis: true)
            }
        }
    }

    func syncExternalHover(hopNumber: Int?) {
        let matched = hopNumber.flatMap { hop in
            route.nodes.first(where: { $0.matches(hopNumber: hop) })?.id
        }
        if externalHoveredNodeID != matched {
            externalHoveredNodeID = matched
        }
    }

    func syncFocusedHop(hopNumber: Int?, reduceMotion: Bool) {
        let matchedNode = hopNumber.flatMap { hop in
            route.nodes.first(where: { $0.matches(hopNumber: hop) })
        }
        focusedNodeID = matchedNode?.id

        // Clicking a table row only performs minimal pan if outside 48pt safe frame, zoom unchanged (§3.3)
        guard let targetNode = matchedNode,
              cameraMachine.isReady,
              measuredSize.width > 40,
              measuredSize.height > 40
        else {
            return
        }
        let vp = currentViewport()
        guard let panned = RouteMapProjection.ensureVisibleCamera(
            for: targetNode.coordinate,
            currentCamera: cameraMachine.camera,
            viewport: vp,
            safeInset: 48.0
        ) else {
            return
        }
        applyAnimatedCameraTransition(
            event: .ensureVisible(camera: panned),
            anchorTransition: nil,
            reduceMotion: reduceMotion
        )
    }

    func triggerSingleShotReplay(reduceMotion: Bool) {
        replayTask?.cancel()
        replayTask = nil
        guard !route.segments.isEmpty else {
            arcProgress = 1.0
            return
        }
        if reduceMotion {
            arcProgress = 1.0
            return
        }
        arcProgress = 0.0
        replayTask = Task { @MainActor [weak self] in
            await Task.yield()
            guard let self, !Task.isCancelled else { return }
            withAnimation(.easeInOut(duration: 0.84)) {
                self.arcProgress = 1.0
            }
        }
    }

    // MARK: - Unified Pointer Intents (From Single AppKit Router)

    func handlePanBegan() {
        guard cameraMachine.isReady else { return }
        routeRefitTask?.cancel()
        zoomSettleTask?.cancel()
        animationSettleTask?.cancel()
        anchorZoomTransition = nil

        panStartCamera = cameraMachine.camera
        panStartViewport = currentViewport()
        _ = cameraMachine.send(.panBegan)
    }

    func handlePanChanged(translation: CGSize) {
        guard let start = panStartCamera, let startVP = panStartViewport else { return }
        let panned = RouteMapProjection.pannedCamera(
            from: start,
            deltaX: Double(translation.width),
            deltaY: Double(translation.height),
            viewport: startVP
        )
        _ = cameraMachine.send(.panMoved(camera: panned))
    }

    func handlePanEnded(translation: CGSize, velocity: CGSize, reduceMotion: Bool) {
        let start = panStartCamera ?? cameraMachine.camera
        let startVP = panStartViewport ?? currentViewport()
        panStartCamera = nil
        panStartViewport = nil

        let velMag = hypot(Double(velocity.width), Double(velocity.height))
        if !reduceMotion && velMag > 90.0 {
            let coastTime = 0.14
            let rawExtraX = Double(velocity.width) * coastTime
            let rawExtraY = Double(velocity.height) * coastTime
            let extraMag = hypot(rawExtraX, rawExtraY)
            let clampScale = extraMag > 90.0 ? (90.0 / extraMag) : 1.0
            let coastDX = Double(translation.width) + rawExtraX * clampScale
            let coastDY = Double(translation.height) + rawExtraY * clampScale
            let target = RouteMapProjection.pannedCamera(
                from: start,
                deltaX: coastDX,
                deltaY: coastDY,
                viewport: startVP
            )
            let transition = cameraMachine.send(.panEnded(camera: target, animated: true))
            scheduleAnimationSettle(runID: transition.runID, durationMs: 220)
            solveLayout(preserveHysteresis: true)
        } else {
            let normalized = RouteMapCamera(
                lon: GlobeProjection.normalizeLongitude(cameraMachine.camera.lon),
                lat: cameraMachine.camera.lat,
                zoom: cameraMachine.camera.zoom
            )
            let transition = cameraMachine.send(.panEnded(camera: normalized, animated: false))
            if transition.shouldSolveLayout {
                solveLayout(preserveHysteresis: true)
            }
        }
    }

    func handleContinuousZoom(factor: Double, anchor: CGPoint, isEnded: Bool) {
        guard cameraMachine.isReady, measuredSize.width > 40, measuredSize.height > 40 else { return }
        routeRefitTask?.cancel()
        animationSettleTask?.cancel()
        anchorZoomTransition = nil

        let vp = currentViewport()
        let zoomed = RouteMapProjection.zoomedCamera(
            from: cameraMachine.camera,
            factor: factor,
            anchorX: Double(anchor.x),
            anchorY: Double(anchor.y),
            viewport: vp
        )
        if abs(zoomed.zoom - cameraMachine.camera.zoom) > 1e-5 {
            _ = cameraMachine.send(.zoomChanged(camera: zoomed))
        }

        zoomSettleTask?.cancel()
        if isEnded {
            let transition = cameraMachine.send(.zoomEnded)
            if transition.shouldSolveLayout {
                solveLayout(preserveHysteresis: true)
            }
        } else {
            zoomSettleTask = Task { @MainActor [weak self] in
                do {
                    try await Task.sleep(for: .milliseconds(180))
                } catch {
                    return
                }
                guard let self, !Task.isCancelled else { return }
                let transition = self.cameraMachine.send(.zoomEnded)
                if transition.shouldSolveLayout {
                    self.solveLayout(preserveHysteresis: true)
                }
            }
        }
    }

    func handleAnimatedZoom(factor: Double, anchor: CGPoint, reduceMotion: Bool) {
        guard cameraMachine.isReady, measuredSize.width > 40, measuredSize.height > 40 else { return }
        routeRefitTask?.cancel()
        zoomSettleTask?.cancel()

        let vp = currentViewport()
        let zoomed = RouteMapProjection.zoomedCamera(
            from: cameraMachine.camera,
            factor: factor,
            anchorX: Double(anchor.x),
            anchorY: Double(anchor.y),
            viewport: vp
        )
        guard abs(zoomed.zoom - cameraMachine.camera.zoom) > 1e-5 else { return }

        // Store exact (screenAnchor, geoAnchor) so every interpolated log2Zoom frame keeps cursor point 0px drift (§3.2)
        let offsetX = Double(anchor.x) - vp.width * 0.5
        let offsetY = Double(anchor.y) - vp.height * 0.5
        let geoAnchor = RouteMapMercatorPoint(
            u: vp.centerU + offsetX / vp.worldWidth,
            v: vp.centerV + offsetY / vp.worldWidth
        )
        let anchorTransition = RouteMapAnchorZoomTransition(
            screenX: Double(anchor.x),
            screenY: Double(anchor.y),
            geoAnchor: geoAnchor
        )

        applyAnimatedCameraTransition(
            event: .animatedZoom(camera: zoomed),
            anchorTransition: reduceMotion ? nil : anchorTransition,
            reduceMotion: reduceMotion
        )
    }

    func handleResetToAutoFit(reduceMotion: Bool) {
        guard cameraMachine.isReady, measuredSize.width > 40, measuredSize.height > 40 else { return }
        routeRefitTask?.cancel()
        zoomSettleTask?.cancel()
        let fit = computeAutoFitCamera(for: route, size: measuredSize)
        let continuousFit = continuousLongitudeCamera(toward: fit)
        // Reset is purely navigational — does NOT replay comet animation (§3.1 #12, §3.3)
        applyAnimatedCameraTransition(
            event: .resetToAutoFit(autoFitCamera: continuousFit),
            anchorTransition: nil,
            reduceMotion: reduceMotion
        )
    }

    func handleScrollPassThroughHint(reduceMotion: Bool) {
        guard !hasShownScrollZoomHint else { return }
        hasShownScrollZoomHint = true
        scrollHintTask?.cancel()
        if reduceMotion {
            scrollZoomHintActive = true
        } else {
            withAnimation(HimalayaMotion.fast(reduceMotion: false)) {
                scrollZoomHintActive = true
            }
        }
        scrollHintTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(1200))
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }
            if reduceMotion {
                self.scrollZoomHintActive = false
            } else {
                withAnimation(HimalayaMotion.fast(reduceMotion: false)) {
                    self.scrollZoomHintActive = false
                }
            }
        }
    }

    func handlePointerInsideChanged(_ inside: Bool, reduceMotion: Bool) {
        isPointerInsideMap = inside
        controlsFadeTask?.cancel()
        controlsFadeTask = nil

        if route.tone == .detour || isControlClusterFocused {
            controlsVisible = true
            return
        }

        if inside {
            if reduceMotion {
                controlsVisible = true
            } else {
                withAnimation(.easeOut(duration: 0.16)) {
                    controlsVisible = true
                }
            }
        } else {
            clearHoverWithCoyote(reduceMotion: reduceMotion)
            controlsFadeTask = Task { @MainActor [weak self] in
                do {
                    try await Task.sleep(for: .milliseconds(450))
                } catch {
                    return
                }
                guard let self, !Task.isCancelled, !self.isPointerInsideMap,
                      !self.isControlClusterFocused, self.route.tone != .detour
                else {
                    return
                }
                if reduceMotion {
                    self.controlsVisible = false
                } else {
                    withAnimation(.easeOut(duration: 0.30)) {
                        self.controlsVisible = false
                    }
                }
            }
        }
    }

    func handleControlClusterFocusChanged(_ focused: Bool, reduceMotion: Bool) {
        isControlClusterFocused = focused
        if focused {
            controlsFadeTask?.cancel()
            controlsVisible = true
        } else if !isPointerInsideMap && route.tone != .detour {
            handlePointerInsideChanged(false, reduceMotion: reduceMotion)
        }
    }

    /// Single-source pointer hit testing (node pin <= 14pt or label rect -> .node; Δ pill or arc <= 8pt -> .leg).
    /// Returns `true` when pointer is over an interactive node or Δ pill (for `.pointingHand` cursor).
    @discardableResult
    func handlePointerMoved(to localPoint: CGPoint, reduceMotion: Bool) -> Bool {
        guard cameraMachine.isReady, !isPanning, measuredSize.width > 40, measuredSize.height > 40 else {
            return false
        }
        // Ignore hover underneath top-left or bottom-right HUD rects
        let px = Double(localPoint.x)
        let py = Double(localPoint.y)
        for hud in hudObstacleRects(for: measuredSize) where hud.contains(x: px, y: py) {
            updateHoverTarget(nil, reduceMotion: reduceMotion)
            return false
        }

        let target = hitTest(point: localPoint)
        updateHoverTarget(target, reduceMotion: reduceMotion)
        return target != nil
    }

    func handleClick(
        at localPoint: CGPoint,
        clickCount: Int,
        optionHeld: Bool,
        reduceMotion: Bool,
        onSelectNode: @MainActor @Sendable (RouteMapNode) -> Void
    ) {
        guard cameraMachine.isReady, measuredSize.width > 40, measuredSize.height > 40 else { return }

        // Clicking a node or Δ pill immediately selects without waiting for double-click (§3.3)
        if let hit = hitTest(point: localPoint) {
            switch hit {
            case .node(let nodeID):
                if let node = route.nodes.first(where: { $0.id == nodeID }) {
                    HimalayaHaptics.snap()
                    focusedNodeID = node.id
                    onSelectNode(node)
                    return
                }
            case .leg(let segIdx):
                if segIdx >= 0 && segIdx < route.segments.count {
                    let seg = route.segments[segIdx]
                    if let targetNode = route.nodes.first(where: { $0.id == seg.toNodeID }) {
                        HimalayaHaptics.snap()
                        focusedNodeID = targetNode.id
                        onSelectNode(targetNode)
                        return
                    }
                }
            }
        }

        // Double-click on empty ocean/land zooms anchored on cursor (Option reverses)
        if clickCount == 2 {
            let factor = optionHeld ? (1.0 / 1.8) : 1.8
            handleAnimatedZoom(factor: factor, anchor: localPoint, reduceMotion: reduceMotion)
        }
    }

    // MARK: - Private Hit Testing, Hover Intent & Layout Solver

    private func hitTest(point: CGPoint) -> RouteMapHoverTarget? {
        let vp = currentViewport()
        let wrapShift = vp.nearestWrapShift(forU: route.routeCenterU)
        let px = Double(point.x)
        let py = Double(point.y)

        // 1. Node pins (<= 14pt) and borderless label bounds
        var bestNodeID: String? = nil
        var bestNodeDist = 14.01
        for (idx, node) in route.nodes.enumerated() where idx < route.unwrappedMercatorNodes.count {
            let pin = vp.screenPoint(for: route.unwrappedMercatorNodes[idx], wrapShift: wrapShift)
            let d = hypot(px - pin.x, py - pin.y)
            if d < bestNodeDist {
                bestNodeDist = d
                bestNodeID = node.id
            }
            if let placed = layout.labelsByNodeID[node.id] {
                let rect = RouteMapRect(
                    x: pin.x + placed.offsetDX - placed.width * 0.5 - 2.0,
                    y: pin.y + placed.offsetDY - placed.height * 0.5 - 2.0,
                    width: placed.width + 4.0,
                    height: placed.height + 4.0
                )
                if rect.contains(x: px, y: py) {
                    return .node(node.id)
                }
            }
        }
        if let bestNodeID {
            return .node(bestNodeID)
        }

        // 2. On-arc Δ pills
        for seg in route.segments {
            if let pill = layout.pillsBySegmentID[seg.id] {
                let pt = vp.screenPoint(for: pill.mercatorAnchor, wrapShift: wrapShift)
                let rect = RouteMapRect(
                    x: pt.x - pill.width * 0.5 - 3.0,
                    y: pt.y - pill.height * 0.5 - 3.0,
                    width: pill.width + 6.0,
                    height: pill.height + 6.0
                )
                if rect.contains(x: px, y: py) {
                    return .leg(seg.index)
                }
            }
        }

        // 3. Nearest route arc polyline (<= 8pt hit corridor)
        var bestSegIdx: Int? = nil
        var bestSegDist = 8.5
        for seg in route.segments where seg.samples.count >= 2 {
            var prev = vp.screenPoint(for: seg.samples[0], wrapShift: wrapShift)
            for i in 1..<seg.samples.count {
                let cur = vp.screenPoint(for: seg.samples[i], wrapShift: wrapShift)
                let dist = Self.distanceToSegment(px: px, py: py, x0: prev.x, y0: prev.y, x1: cur.x, y1: cur.y)
                if dist < bestSegDist {
                    bestSegDist = dist
                    bestSegIdx = seg.index
                }
                prev = cur
            }
        }
        if let bestSegIdx {
            return .leg(bestSegIdx)
        }
        return nil
    }

    private nonisolated static func distanceToSegment(
        px: Double,
        py: Double,
        x0: Double,
        y0: Double,
        x1: Double,
        y1: Double
    ) -> Double {
        let dx = x1 - x0
        let dy = y1 - y0
        let lenSq = dx * dx + dy * dy
        guard lenSq > 1e-6 else { return hypot(px - x0, py - y0) }
        let t = min(1.0, max(0.0, ((px - x0) * dx + (py - y0) * dy) / lenSq))
        return hypot(px - (x0 + t * dx), py - (y0 + t * dy))
    }

    private func updateHoverTarget(_ next: RouteMapHoverTarget?, reduceMotion: Bool) {
        guard next != rawHoverTarget else { return }
        rawHoverTarget = next
        hoverTask?.cancel()
        hoverTask = nil

        if let next {
            // 60ms intent delay before updating verdict slot (§2.1)
            hoverTask = Task { @MainActor [weak self] in
                do {
                    try await Task.sleep(for: .milliseconds(60))
                } catch {
                    return
                }
                guard let self, !Task.isCancelled, self.rawHoverTarget == next else { return }
                if reduceMotion {
                    self.hover = next
                } else {
                    withAnimation(HimalayaMotion.fast(reduceMotion: false)) {
                        self.hover = next
                    }
                }
            }
        } else {
            clearHoverWithCoyote(reduceMotion: reduceMotion)
        }
    }

    private func clearHoverWithCoyote(reduceMotion: Bool) {
        rawHoverTarget = nil
        hoverTask?.cancel()
        guard hover != nil else { return }
        // 120ms coyote exit before restoring verdict slot (§2.1)
        hoverTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(120))
            } catch {
                return
            }
            guard let self, !Task.isCancelled, self.rawHoverTarget == nil else { return }
            if reduceMotion {
                self.hover = nil
            } else {
                withAnimation(HimalayaMotion.fast(reduceMotion: false)) {
                    self.hover = nil
                }
            }
        }
    }

    private func applyAnimatedCameraTransition(
        event: RouteMapCameraMachine.Event,
        anchorTransition: RouteMapAnchorZoomTransition?,
        reduceMotion: Bool
    ) {
        animationSettleTask?.cancel()
        anchorZoomTransition = anchorTransition
        let transition = cameraMachine.send(event)
        if transition.shouldAnimate && !reduceMotion {
            scheduleAnimationSettle(runID: transition.runID, durationMs: 240)
        } else {
            anchorZoomTransition = nil
            _ = cameraMachine.send(.animationCompleted(runID: transition.runID))
        }
        if transition.shouldSolveLayout {
            solveLayout(preserveHysteresis: true)
        }
    }

    private func scheduleAnimationSettle(runID: UInt64, durationMs: Int) {
        animationSettleTask?.cancel()
        animationSettleTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(durationMs))
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }
            let completed = self.cameraMachine.send(.animationCompleted(runID: runID))
            if self.cameraMachine.runID == runID {
                self.anchorZoomTransition = nil
            }
            if completed.shouldSolveLayout {
                self.solveLayout(preserveHysteresis: true)
            }
        }
    }

    func solveLayout(preserveHysteresis: Bool) {
        guard measuredSize.width > 40, measuredSize.height > 40 else { return }
        let vp = currentViewport()
        let hudRects = hudObstacleRects(for: measuredSize)
        let previous = preserveHysteresis ? layout.slotMemory : [:]
        layout = RouteMapAnnotationSolver.solve(
            nodes: route.annotationNodes,
            segments: route.annotationSegments,
            viewport: vp,
            routeCenterU: route.routeCenterU,
            hudObstacles: hudRects,
            previousSlots: previous
        )
    }

    private func hudObstacleRects(for size: CGSize) -> [RouteMapRect] {
        let w = Double(size.width)
        let h = Double(size.height)
        let topLeftWidth = min(max(160.0, w - 24.0), 296.0)
        let topLeft = RouteMapRect(x: 8.0, y: 8.0, width: topLeftWidth, height: 36.0)

        let showIdeal = (route.tone == .detour) || showIdealArc
        let clusterW: Double = (showIdeal ? 156.0 : 64.0) + (showsResetButton ? 36.0 : 0.0)
        let bottomRight = RouteMapRect(
            x: max(12.0, w - clusterW - 16.0),
            y: max(48.0, h - 44.0),
            width: clusterW + 12.0,
            height: 36.0
        )
        return [topLeft, bottomRight]
    }

    private func currentViewport() -> RouteMapViewport {
        RouteMapProjection.resolveViewport(
            width: Double(measuredSize.width),
            height: Double(measuredSize.height),
            camera: cameraMachine.camera
        )
    }

    private func computeAutoFitCamera(for route: RouteMapRoute, size: CGSize) -> RouteMapCamera {
        RouteMapProjection.autoFitCamera(
            for: route.nodes.map(\.coordinate),
            viewportWidth: Double(size.width),
            viewportHeight: Double(size.height),
            endpointLabelHalfWidth: route.endpointLabelHalfWidth
        )
    }

    private func clampedCurrentLatitude(for size: CGSize) -> Double {
        let vp = RouteMapProjection.resolveViewport(
            width: Double(size.width),
            height: Double(size.height),
            camera: cameraMachine.camera
        )
        return RouteMapProjection.latitude(fromMercatorV: vp.centerV)
    }

    private func continuousLongitudeCamera(toward target: RouteMapCamera) -> RouteMapCamera {
        let deltaLon = GlobeProjection.normalizeLongitude(target.lon - cameraMachine.camera.lon)
        return RouteMapCamera(
            lon: cameraMachine.camera.lon + deltaLon,
            lat: target.lat,
            zoom: target.zoom
        )
    }
}

// MARK: - Root RouteMapView (Observes Only Route/Chrome, Never Camera)

/// Full-width pure SwiftUI 2D Web Mercator Vector Route Map — Scheme C · Himalaya Edition.
/// Features geographic-anchored 3-tier nested micro-dot matrix, physically-scaled ground-track
/// shadow, constant-width on-arc Δ latency pills, borderless fog-cleared typography, single
/// top-left Verdict Slot, unified AppKit Pointer Router, and synchronized Animatable stage.
internal struct RouteMapView: View {
    let nodes: [RouteMapNode]
    let verdictHeadline: String
    let metricSummary: String?
    let tone: RouteMapTone
    let focusedHopNumber: Int?
    let hoveredHopNumber: Int?
    let isNarrow: Bool
    let isTracing: Bool
    let l10n: L10n
    let onSelectNode: @MainActor @Sendable (RouteMapNode) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.himalayaTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.displayScale) private var displayScale

    @State private var model: RouteMapModel

    init(
        nodes: [RouteMapNode],
        verdictHeadline: String,
        metricSummary: String?,
        tone: RouteMapTone,
        focusedHopNumber: Int?,
        hoveredHopNumber: Int? = nil,
        isNarrow: Bool,
        isTracing: Bool,
        l10n: L10n,
        onSelectNode: @escaping @MainActor @Sendable (RouteMapNode) -> Void
    ) {
        self.nodes = nodes
        self.verdictHeadline = verdictHeadline
        self.metricSummary = metricSummary
        self.tone = tone
        self.focusedHopNumber = focusedHopNumber
        self.hoveredHopNumber = hoveredHopNumber
        self.isNarrow = isNarrow
        self.isTracing = isTracing
        self.l10n = l10n
        self.onSelectNode = onSelectNode
        _model = State(initialValue: RouteMapModel(initialNodes: nodes, initialTone: tone))
    }

    var body: some View {
        let isDark = (colorScheme == .dark)
        let increasedContrast = (colorSchemeContrast == .increased)
        let palette = RouteMapPalette(
            isDark: isDark,
            increasedContrast: increasedContrast,
            accent: theme.accent
        )
        let containerShape = RoundedRectangle(cornerRadius: HimalayaRadius.cardOuter, style: .continuous)
        let mapHeight: CGFloat = isNarrow ? 276 : 368
        let accessibilitySummary = Self.accessibilitySummary(
            nodes: nodes,
            metricSummary: metricSummary,
            l10n: l10n
        )

        ZStack {
            // 1. Synchronized Animatable Cartographic Stage (single viewport per frame for all layers)
            RouteMapStageContainer(
                model: model,
                palette: palette,
                reduceMotion: reduceMotion,
                displayScale: displayScale,
                onSelectNode: onSelectNode
            )

            // 2. Single Native AppKit Pointer Router (drag/click arbitration, pinch, scroll policy, single hover)
            RouteMapPointerRouter(
                model: model,
                reduceMotion: reduceMotion,
                onSelectNode: onSelectNode
            )

            // 3. Minimalist Two-Floating-Slot HUD: Top-Left Verdict Slot & Bottom-Right Control Cluster
            RouteMapHUDOverlay(
                model: model,
                verdictHeadline: verdictHeadline,
                metricSummary: metricSummary,
                tone: tone,
                isNarrow: isNarrow,
                palette: palette,
                l10n: l10n,
                reduceMotion: reduceMotion
            )
        }
        .frame(maxWidth: .infinity)
        .frame(height: mapHeight)
        .clipShape(containerShape)
        .overlay(
            containerShape
                .strokeBorder(
                    HimalayaColor.borderSubtle(isDark, increasedContrast: increasedContrast),
                    lineWidth: 1
                )
        )
        // Intentionally omits topSpecular hairline: full-bleed map is an inset viewport, not a raised bevel (§2.8)
        .shadow(
            color: Color.black.opacity(isDark ? 0.24 : 0.045),
            radius: isDark ? 8 : 6,
            x: 0,
            y: isDark ? 3 : 2
        )
        .accessibilityElement(children: .contain)
        .accessibilityLabel(accessibilitySummary)
        .onGeometryChange(for: CGSize.self) { proxy in
            proxy.size
        } action: { newSize in
            model.handleGeometryMeasured(newSize, displayScale: displayScale)
        }
        .onAppear {
            model.syncRoute(nodes: nodes, tone: tone, reduceMotion: reduceMotion)
            model.syncExternalHover(hopNumber: hoveredHopNumber)
        }
        .onDisappear {
            model.teardown()
        }
        .onChange(of: nodes) { _, newNodes in
            model.syncRoute(nodes: newNodes, tone: tone, reduceMotion: reduceMotion)
        }
        .onChange(of: tone) { _, newTone in
            model.syncRoute(nodes: nodes, tone: newTone, reduceMotion: reduceMotion)
        }
        .onChange(of: isTracing) { wasTracing, nowTracing in
            if wasTracing && !nowTracing && nodes.count >= 2 {
                model.triggerSingleShotReplay(reduceMotion: reduceMotion)
            }
        }
        .onChange(of: hoveredHopNumber) { _, newHovered in
            model.syncExternalHover(hopNumber: newHovered)
        }
        .onChange(of: focusedHopNumber) { _, newFocused in
            model.syncFocusedHop(hopNumber: newFocused, reduceMotion: reduceMotion)
        }
    }

    private static func accessibilitySummary(
        nodes: [RouteMapNode],
        metricSummary: String?,
        l10n: L10n
    ) -> String {
        guard !nodes.isEmpty else {
            return l10n.routeMapAccessibilityTitle
        }
        let pathText = nodes.map(\.label).joined(separator: " → ")
        if let metricSummary, !metricSummary.isEmpty {
            return "\(l10n.routeMapAccessibilityTitle)：\(pathText)，\(metricSummary)"
        }
        return "\(l10n.routeMapAccessibilityTitle)：\(pathText)"
    }
}

// MARK: - Synchronized Animatable Stage (Zero-Drift Camera + Unified Single-Viewport Distribution)

private struct RouteMapStageContainer: View {
    let model: RouteMapModel
    let palette: RouteMapPalette
    let reduceMotion: Bool
    let displayScale: CGFloat
    let onSelectNode: @MainActor @Sendable (RouteMapNode) -> Void

    var body: some View {
        let cam = model.camera
        let shouldAnimateCamera: Bool = {
            if reduceMotion { return false }
            if case .animating = model.cameraMachine.mode { return true }
            return false
        }()
        let quantizeDots = !model.isZooming && model.anchorZoomTransition == nil
            && {
                if case .animating = model.cameraMachine.mode { return false }
                return true
            }()

        RouteMapStage(
            cameraLon: cam.lon,
            cameraLat: cam.lat,
            log2Zoom: log2(RouteMapProjection.clampedZoom(cam.zoom)),
            arcProgress: model.arcProgress,
            anchorTransition: model.anchorZoomTransition,
            route: model.route,
            layout: model.layout,
            activeHighlight: model.activeHighlightTarget,
            showIdealArc: model.showIdealArc,
            isReady: model.isReady,
            quantizeDotTranslation: quantizeDots,
            displayScale: displayScale,
            palette: palette,
            reduceMotion: reduceMotion,
            onSelectNode: onSelectNode
        )
        .animation(
            shouldAnimateCamera ? HimalayaMotion.standard(reduceMotion: reduceMotion) : nil,
            value: cam
        )
    }
}

private struct RouteMapStage: View, Animatable {
    var cameraLon: Double
    var cameraLat: Double
    var log2Zoom: Double
    var arcProgress: Double

    let anchorTransition: RouteMapAnchorZoomTransition?
    let route: RouteMapRoute
    let layout: RouteMapAnnotationLayout
    let activeHighlight: RouteMapHoverTarget?
    let showIdealArc: Bool
    let isReady: Bool
    let quantizeDotTranslation: Bool
    let displayScale: CGFloat
    let palette: RouteMapPalette
    let reduceMotion: Bool
    let onSelectNode: @MainActor @Sendable (RouteMapNode) -> Void

    nonisolated var animatableData: AnimatablePair<AnimatablePair<Double, Double>, AnimatablePair<Double, Double>> {
        get {
            AnimatablePair(
                AnimatablePair(cameraLon, cameraLat),
                AnimatablePair(log2Zoom, arcProgress)
            )
        }
        set {
            cameraLon = newValue.first.first
            cameraLat = newValue.first.second
            log2Zoom = newValue.second.first
            arcProgress = newValue.second.second
        }
    }

    var body: some View {
        GeometryReader { proxy in
            let size = proxy.size
            let zoom = RouteMapProjection.clampedZoom(exp2(log2Zoom))
            let viewport: RouteMapViewport = {
                if let anchor = anchorTransition {
                    return RouteMapProjection.resolveAnchoredViewport(
                        width: Double(size.width),
                        height: Double(size.height),
                        zoom: zoom,
                        screenAnchorX: anchor.screenX,
                        screenAnchorY: anchor.screenY,
                        geoAnchor: anchor.geoAnchor
                    )
                }
                return RouteMapProjection.resolveViewport(
                    width: Double(size.width),
                    height: Double(size.height),
                    camera: RouteMapCamera(lon: cameraLon, lat: cameraLat, zoom: zoom)
                )
            }()

            ZStack {
                // L0..L5: Metal-composited opaque basemap, 3-tier dot matrix, ideal arc & merged ground shadow
                RouteMapBasemapLayer(
                    viewport: viewport,
                    route: route,
                    showIdealArc: showIdealArc,
                    activeHighlight: activeHighlight,
                    quantizeDotTranslation: quantizeDotTranslation,
                    displayScale: displayScale,
                    palette: palette
                )
                .allowsHitTesting(false)

                // L6: Semantic route arcs (Light casing / Dark glow) + single-shot replay comet
                RouteMapRouteLayer(
                    viewport: viewport,
                    route: route,
                    arcProgress: arcProgress,
                    activeHighlight: activeHighlight,
                    palette: palette
                )
                .opacity(isReady ? 1.0 : 0.0)
                .allowsHitTesting(false)

                // L7..L8: Constant-width on-arc Δ pills + pins & borderless fog-cleared city typography
                RouteMapAnnotationLayer(
                    viewport: viewport,
                    route: route,
                    layout: layout,
                    activeHighlight: activeHighlight,
                    displayScale: displayScale,
                    palette: palette,
                    reduceMotion: reduceMotion,
                    onSelectNode: onSelectNode
                )
                .opacity(isReady ? 1.0 : 0.0)
                .allowsHitTesting(false)
            }
        }
    }
}

// MARK: - L0..L5 Metal-Composited Basemap Layer

private struct RouteMapBasemapLayer: View {
    let viewport: RouteMapViewport
    let route: RouteMapRoute
    let showIdealArc: Bool
    let activeHighlight: RouteMapHoverTarget?
    let quantizeDotTranslation: Bool
    let displayScale: CGFloat
    let palette: RouteMapPalette

    var body: some View {
        let dotOpacities = RouteMapDotMatrix.levelOpacities(worldWidth: viewport.worldWidth)
        let wrapShift = viewport.nearestWrapShift(forU: route.routeCenterU)
        let shadowPlan = Self.buildShadowPlan(
            segments: route.segments,
            viewport: viewport,
            wrapShift: wrapShift,
            activeHighlight: activeHighlight
        )

        ZStack {
            // L0: Radial ocean gradient creating luminous center + atmospheric edge vignette
            RadialGradient(
                colors: [palette.oceanCenter, palette.oceanEdge],
                center: UnitPoint(x: 0.5, y: 0.45),
                startRadius: 0,
                endRadius: CGFloat(0.75 * max(viewport.width, viewport.height))
            )

            // L1: Ultra-subtle 30°/15° graticule (single Shape, zero tropics/antimeridian clutter)
            MapGraticuleShape(viewport: viewport)
                .stroke(palette.graticule, lineWidth: 0.5)

            // L2: Landmass soft tint fill (zero coastline stroke so dots form the crisp silhouette)
            MapLandFillShape(viewport: viewport)
                .fill(palette.landTint)

            // L3: Geographic-anchored 3-tier nested binary micro-dot matrix
            if dotOpacities[0] > 0.005 {
                MapDotMatrixLayerShape(
                    level: 0,
                    viewport: viewport,
                    quantizeTranslation: quantizeDotTranslation,
                    displayScale: Double(displayScale)
                )
                .stroke(
                    palette.landDot,
                    style: StrokeStyle(lineWidth: palette.dotDiameter, lineCap: .round)
                )
            }
            if dotOpacities[1] > 0.005 {
                MapDotMatrixLayerShape(
                    level: 1,
                    viewport: viewport,
                    quantizeTranslation: quantizeDotTranslation,
                    displayScale: Double(displayScale)
                )
                .stroke(
                    palette.landDot.opacity(dotOpacities[1]),
                    style: StrokeStyle(lineWidth: palette.dotDiameter, lineCap: .round)
                )
            }
            if dotOpacities[2] > 0.005 {
                MapDotMatrixLayerShape(
                    level: 2,
                    viewport: viewport,
                    quantizeTranslation: quantizeDotTranslation,
                    displayScale: Double(displayScale)
                )
                .stroke(
                    palette.landDot.opacity(dotOpacities[2]),
                    style: StrokeStyle(lineWidth: palette.dotDiameter, lineCap: .round)
                )
            }

            // L4: Optional ideal shortest great-circle reference path (detour mode)
            if showIdealArc && route.idealSamples.count >= 2 {
                MapRoutePolylineShape(
                    samples: route.idealSamples,
                    routeCenterU: route.routeCenterU,
                    viewport: viewport,
                    repeatAcrossWrap: true
                )
                .stroke(
                    palette.idealArcStroke,
                    style: StrokeStyle(lineWidth: 1.25, lineCap: .round, dash: [3, 4])
                )
            }

            // L5: Physically-scaled merged ground-track shadow (higher arch -> softer & fainter, <96pt omitted)
            if !shadowPlan.activeShadowPolylines.isEmpty {
                MapGroundShadowShape(
                    polylines: shadowPlan.activeShadowPolylines,
                    routeCenterU: route.routeCenterU,
                    viewport: viewport
                )
                .stroke(
                    palette.groundShadowColor(opacityFactor: shadowPlan.opacityFactor, dimmed: false),
                    style: StrokeStyle(lineWidth: 2.4, lineCap: .round, lineJoin: .round)
                )
                .blur(radius: shadowPlan.blurRadius)
            }

            if !shadowPlan.dimmedShadowPolylines.isEmpty {
                MapGroundShadowShape(
                    polylines: shadowPlan.dimmedShadowPolylines,
                    routeCenterU: route.routeCenterU,
                    viewport: viewport
                )
                .stroke(
                    palette.groundShadowColor(opacityFactor: shadowPlan.opacityFactor, dimmed: true),
                    style: StrokeStyle(lineWidth: 2.4, lineCap: .round, lineJoin: .round)
                )
                .blur(radius: shadowPlan.blurRadius)
            }
        }
        .drawingGroup(opaque: true)
    }

    private struct ShadowRenderPlan {
        let activeShadowPolylines: [[RouteMapMercatorPoint]]
        let dimmedShadowPolylines: [[RouteMapMercatorPoint]]
        let blurRadius: CGFloat
        let opacityFactor: Double
    }

    private static func buildShadowPlan(
        segments: [RouteMapSegment],
        viewport: RouteMapViewport,
        wrapShift: Int,
        activeHighlight: RouteMapHoverTarget?
    ) -> ShadowRenderPlan {
        guard !segments.isEmpty else {
            return ShadowRenderPlan(activeShadowPolylines: [], dimmedShadowPolylines: [], blurRadius: 1.2, opacityFactor: 1.0)
        }

        var activeLines: [[RouteMapMercatorPoint]] = []
        var dimmedLines: [[RouteMapMercatorPoint]] = []
        var maxArchHeight = 0.0

        for seg in segments where seg.samples.count >= 2 && seg.shadowSamples.count >= 2 {
            let p0 = viewport.screenPoint(for: seg.samples[0], wrapShift: wrapShift)
            let p1 = viewport.screenPoint(for: seg.samples[seg.samples.count - 1], wrapShift: wrapShift)
            let chordPx = hypot(p1.x - p0.x, p1.y - p0.y)
            // Omit ground shadow for short hops < 96pt (§2.5)
            guard chordPx >= 96.0 else { continue }

            // Measure arch height `h` from midpoint sample to chord
            let mid = viewport.screenPoint(for: seg.samples[seg.samples.count / 2], wrapShift: wrapShift)
            let cross = abs((mid.x - p0.x) * (p1.y - p0.y) - (mid.y - p0.y) * (p1.x - p0.x))
            let archH = cross / max(1.0, chordPx)
            if archH > maxArchHeight {
                maxArchHeight = archH
            }

            let isHighlighted = Self.isSegmentHighlighted(seg, activeHighlight: activeHighlight)
            let isDimmed = (activeHighlight != nil) && !isHighlighted
            if isDimmed {
                dimmedLines.append(seg.shadowSamples)
            } else {
                activeLines.append(seg.shadowSamples)
            }
        }

        let blurRadius = CGFloat(min(3.5, max(1.2, 0.035 * maxArchHeight)))
        let opacityFactor = min(1.0, max(0.6, 40.0 / max(1.0, maxArchHeight)))
        return ShadowRenderPlan(
            activeShadowPolylines: activeLines,
            dimmedShadowPolylines: dimmedLines,
            blurRadius: blurRadius,
            opacityFactor: opacityFactor
        )
    }

    private static func isSegmentHighlighted(
        _ seg: RouteMapSegment,
        activeHighlight: RouteMapHoverTarget?
    ) -> Bool {
        guard let activeHighlight else { return false }
        switch activeHighlight {
        case .node(let id):
            return seg.fromNodeID == id || seg.toNodeID == id
        case .leg(let idx):
            return seg.index == idx
        }
    }
}

// MARK: - L6 Semantic Route Arc Layer (No Chevrons, Dark Glow)

private struct RouteMapRouteLayer: View {
    let viewport: RouteMapViewport
    let route: RouteMapRoute
    let arcProgress: Double
    let activeHighlight: RouteMapHoverTarget?
    let palette: RouteMapPalette

    var body: some View {
        let segments = route.segments
        let routeCenterU = route.routeCenterU
        let highlight = activeHighlight

        ZStack {
            ForEach(segments) { @Sendable seg in
                MapRouteSegmentView(
                    segment: seg,
                    routeCenterU: routeCenterU,
                    viewport: viewport,
                    arcProgress: arcProgress,
                    activeHighlight: highlight,
                    palette: palette
                )
            }

            // Single-shot replay leading comet head dot (only active during 0.005 < progress < 0.995)
            if arcProgress > 0.005 && arcProgress < 0.995 && !segments.isEmpty {
                let cometColor = palette.segmentColor(segments.last?.semantic ?? .accentHealthy)
                MapRouteHeadDotShape(
                    segmentSamples: segments.map(\.samples),
                    routeCenterU: routeCenterU,
                    viewport: viewport,
                    progress: arcProgress,
                    dotRadius: 6.5
                )
                .fill(cometColor.opacity(palette.isDark ? 0.34 : 0.24))

                MapRouteHeadDotShape(
                    segmentSamples: segments.map(\.samples),
                    routeCenterU: routeCenterU,
                    viewport: viewport,
                    progress: arcProgress,
                    dotRadius: 3.0
                )
                .fill(palette.isDark ? Color.white.opacity(0.95) : cometColor)
            }
        }
    }
}

private struct MapRouteSegmentView: View {
    let segment: RouteMapSegment
    let routeCenterU: Double
    let viewport: RouteMapViewport
    let arcProgress: Double
    let activeHighlight: RouteMapHoverTarget?
    let palette: RouteMapPalette

    nonisolated init(
        segment: RouteMapSegment,
        routeCenterU: Double,
        viewport: RouteMapViewport,
        arcProgress: Double,
        activeHighlight: RouteMapHoverTarget?,
        palette: RouteMapPalette
    ) {
        self.segment = segment
        self.routeCenterU = routeCenterU
        self.viewport = viewport
        self.arcProgress = arcProgress
        self.activeHighlight = activeHighlight
        self.palette = palette
    }

    var body: some View {
        let total = max(1, segment.totalCount)
        let startFrac = Double(segment.index) / Double(total)
        let endFrac = Double(segment.index + 1) / Double(total)
        let localTrim = CGFloat(max(0.0, min(1.0, (arcProgress - startFrac) / max(0.0001, endFrac - startFrac))))
        let strokeColor = palette.segmentColor(segment.semantic)

        let isHighlighted: Bool = {
            guard let activeHighlight else { return false }
            switch activeHighlight {
            case .node(let id):
                return segment.fromNodeID == id || segment.toNodeID == id
            case .leg(let idx):
                return segment.index == idx
            }
        }()
        let isDimmed = (activeHighlight != nil) && !isHighlighted
        let coreWidth: CGFloat = isHighlighted ? 2.5 : 2.0
        let casingWidth: CGFloat = coreWidth + 3.0

        ZStack {
            // Ocean-matched cutout casing (width = core + 3pt) cleanly parts dot matrix beneath arc
            MapRoutePolylineShape(
                samples: segment.samples,
                routeCenterU: routeCenterU,
                viewport: viewport,
                repeatAcrossWrap: false
            )
            .trim(from: 0, to: localTrim)
            .stroke(
                palette.routeCasing.opacity(isDimmed ? 0.45 : 1.0),
                style: StrokeStyle(lineWidth: casingWidth, lineCap: .round, lineJoin: .round)
            )

            // Semantic core arc (Light uses ground shadow; Dark adds luminous glow via compositingGroup)
            if palette.isDark {
                MapRoutePolylineShape(
                    samples: segment.samples,
                    routeCenterU: routeCenterU,
                    viewport: viewport,
                    repeatAcrossWrap: false
                )
                .trim(from: 0, to: localTrim)
                .stroke(
                    strokeColor.opacity(isDimmed ? 0.32 : 1.0),
                    style: StrokeStyle(lineWidth: coreWidth, lineCap: .round, lineJoin: .round)
                )
                .compositingGroup()
                .shadow(
                    color: strokeColor.opacity(isDimmed ? 0.08 : 0.34),
                    radius: 2.4,
                    x: 0,
                    y: 0
                )
            } else {
                MapRoutePolylineShape(
                    samples: segment.samples,
                    routeCenterU: routeCenterU,
                    viewport: viewport,
                    repeatAcrossWrap: false
                )
                .trim(from: 0, to: localTrim)
                .stroke(
                    strokeColor.opacity(isDimmed ? 0.32 : 1.0),
                    style: StrokeStyle(lineWidth: coreWidth, lineCap: .round, lineJoin: .round)
                )
            }
        }
    }
}

// MARK: - L7..L8 On-Arc Constant-Width Δ Pills + Borderless Fog City Annotations

private struct ResolvedDeltaPillRenderItem: Identifiable, Sendable {
    let id: String
    let segmentIndex: Int
    let deltaMs: Int
    let semantic: RouteMapSegmentSemantic
    let isAnomaly: Bool
    let x: CGFloat
    let y: CGFloat
    let width: CGFloat
    let height: CGFloat

    nonisolated init(
        id: String,
        segmentIndex: Int,
        deltaMs: Int,
        semantic: RouteMapSegmentSemantic,
        isAnomaly: Bool,
        x: CGFloat,
        y: CGFloat,
        width: CGFloat,
        height: CGFloat
    ) {
        self.id = id
        self.segmentIndex = segmentIndex
        self.deltaMs = deltaMs
        self.semantic = semantic
        self.isAnomaly = isAnomaly
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }
}

private struct ResolvedNodeRenderItem: Identifiable, Sendable {
    let id: String
    let node: RouteMapNode
    let pinX: CGFloat
    let pinY: CGFloat
    let incomingSemantic: RouteMapSegmentSemantic
    let placedLabel: RouteMapPlacedLabel?
    let labelX: CGFloat
    let labelY: CGFloat
    let isActive: Bool
    let isDimmed: Bool
    let suppressDestinationHalo: Bool

    nonisolated init(
        id: String,
        node: RouteMapNode,
        pinX: CGFloat,
        pinY: CGFloat,
        incomingSemantic: RouteMapSegmentSemantic,
        placedLabel: RouteMapPlacedLabel?,
        labelX: CGFloat,
        labelY: CGFloat,
        isActive: Bool,
        isDimmed: Bool,
        suppressDestinationHalo: Bool
    ) {
        self.id = id
        self.node = node
        self.pinX = pinX
        self.pinY = pinY
        self.incomingSemantic = incomingSemantic
        self.placedLabel = placedLabel
        self.labelX = labelX
        self.labelY = labelY
        self.isActive = isActive
        self.isDimmed = isDimmed
        self.suppressDestinationHalo = suppressDestinationHalo
    }
}

private struct RouteMapAnnotationLayer: View {
    let viewport: RouteMapViewport
    let route: RouteMapRoute
    let layout: RouteMapAnnotationLayout
    let activeHighlight: RouteMapHoverTarget?
    let displayScale: CGFloat
    let palette: RouteMapPalette
    let reduceMotion: Bool
    let onSelectNode: @MainActor @Sendable (RouteMapNode) -> Void

    var body: some View {
        let scale = max(1.0, Double(displayScale))
        let wrapShift = viewport.nearestWrapShift(forU: route.routeCenterU)

        let pillItems: [ResolvedDeltaPillRenderItem] = route.segments.compactMap { seg in
            guard let placed = layout.pillsBySegmentID[seg.id],
                  let delta = seg.deltaRttMs,
                  delta >= 1.0
            else {
                return nil
            }
            let pt = viewport.screenPoint(for: placed.mercatorAnchor, wrapShift: wrapShift)
            guard pt.x >= -40, pt.x <= viewport.width + 40,
                  pt.y >= -20, pt.y <= viewport.height + 20
            else {
                return nil
            }
            let qx = CGFloat((pt.x * scale).rounded() / scale)
            let qy = CGFloat((pt.y * scale).rounded() / scale)
            return ResolvedDeltaPillRenderItem(
                id: seg.id,
                segmentIndex: seg.index,
                deltaMs: Int(delta.rounded()),
                semantic: seg.semantic,
                isAnomaly: seg.isAnomaly,
                x: qx,
                y: qy,
                width: CGFloat(placed.width),
                height: CGFloat(placed.height)
            )
        }

        let compactTwoNode: Bool = {
            guard route.unwrappedMercatorNodes.count == 2 else { return false }
            let a = viewport.screenPoint(for: route.unwrappedMercatorNodes[0], wrapShift: wrapShift)
            let b = viewport.screenPoint(for: route.unwrappedMercatorNodes[1], wrapShift: wrapShift)
            return hypot(a.x - b.x, a.y - b.y) < 26.0
        }()

        let nodeItems: [ResolvedNodeRenderItem] = {
            var items: [ResolvedNodeRenderItem] = []
            items.reserveCapacity(route.nodes.count)
            for (idx, node) in route.nodes.enumerated() where idx < route.unwrappedMercatorNodes.count {
                let pt = viewport.screenPoint(for: route.unwrappedMercatorNodes[idx], wrapShift: wrapShift)
                guard pt.x >= -24, pt.x <= viewport.width + 24,
                      pt.y >= -24, pt.y <= viewport.height + 24
                else {
                    continue
                }
                let qx = CGFloat((pt.x * scale).rounded() / scale)
                let qy = CGFloat((pt.y * scale).rounded() / scale)
                let placed = layout.labelsByNodeID[node.id]
                let lx = placed.map { CGFloat(((pt.x + $0.offsetDX) * scale).rounded() / scale) } ?? qx
                let ly = placed.map { CGFloat(((pt.y + $0.offsetDY) * scale).rounded() / scale) } ?? qy

                let isActive: Bool = {
                    guard let activeHighlight else { return false }
                    switch activeHighlight {
                    case .node(let id):
                        return id == node.id
                    case .leg(let segIdx):
                        guard segIdx >= 0 && segIdx < route.segments.count else { return false }
                        let seg = route.segments[segIdx]
                        return seg.fromNodeID == node.id || seg.toNodeID == node.id
                    }
                }()
                let isDimmed = (activeHighlight != nil) && !isActive
                let incomingSem: RouteMapSegmentSemantic = route.incomingSemanticByNodeID[node.id]
                    ?? (route.hasAnyAnomaly ? .neutralHealthy : .accentHealthy)

                items.append(
                    ResolvedNodeRenderItem(
                        id: node.id,
                        node: node,
                        pinX: qx,
                        pinY: qy,
                        incomingSemantic: incomingSem,
                        placedLabel: placed,
                        labelX: lx,
                        labelY: ly,
                        isActive: isActive,
                        isDimmed: isDimmed,
                        suppressDestinationHalo: compactTwoNode
                    )
                )
            }
            // Render active node last so solidified hover pill floats cleanly above neighbors
            return items.sorted { a, b in
                if a.isActive != b.isActive { return !a.isActive }
                return a.id < b.id
            }
        }()

        let currentHighlight = activeHighlight
        let selectAction = onSelectNode

        ZStack {
            // L7: Constant-width on-arc Δ pills
            ForEach(pillItems) { @Sendable item in
                MapDeltaPillView(
                    item: item,
                    activeHighlight: currentHighlight,
                    palette: palette
                )
            }

            // L8: Pins & borderless fog-cleared labels
            ForEach(nodeItems) { @Sendable item in
                MapNodeAnnotationView(
                    item: item,
                    palette: palette,
                    reduceMotion: reduceMotion,
                    onSelect: selectAction
                )
            }
        }
    }
}

private struct MapDeltaPillView: View {
    let item: ResolvedDeltaPillRenderItem
    let activeHighlight: RouteMapHoverTarget?
    let palette: RouteMapPalette

    nonisolated init(
        item: ResolvedDeltaPillRenderItem,
        activeHighlight: RouteMapHoverTarget?,
        palette: RouteMapPalette
    ) {
        self.item = item
        self.activeHighlight = activeHighlight
        self.palette = palette
    }

    var body: some View {
        let segColor = palette.segmentColor(item.semantic)
        let shape = Capsule(style: .circular)
        let isHighlighted: Bool = {
            if case .leg(let idx) = activeHighlight {
                return idx == item.segmentIndex
            }
            return false
        }()
        let isDimmed = (activeHighlight != nil) && !isHighlighted
        let borderOpacity: Double = isHighlighted ? 0.78 : (item.isAnomaly ? 0.50 : 0.32)

        HStack(spacing: 2.5) {
            Text(verbatim: "+\(item.deltaMs)")
                .font(.system(size: 10.5, weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(segColor)
                .lineLimit(1)

            Text(verbatim: "ms")
                .font(.system(size: 9.5, weight: .medium))
                .foregroundStyle(palette.textTertiary)
                .lineLimit(1)
        }
        .frame(width: item.width, height: item.height)
        .background(palette.pillSurface, in: shape)
        .overlay {
            if item.isAnomaly {
                shape.fill(segColor.opacity(palette.isDark ? 0.16 : 0.10))
            }
        }
        .overlay(
            shape.strokeBorder(segColor.opacity(borderOpacity), lineWidth: 0.5)
        )
        .opacity(isDimmed ? 0.32 : 1.0)
        .position(x: item.x, y: item.y)
    }
}

private struct MapNodeAnnotationView: View {
    let item: ResolvedNodeRenderItem
    let palette: RouteMapPalette
    let reduceMotion: Bool
    let onSelect: @MainActor @Sendable (RouteMapNode) -> Void

    nonisolated init(
        item: ResolvedNodeRenderItem,
        palette: RouteMapPalette,
        reduceMotion: Bool,
        onSelect: @escaping @MainActor @Sendable (RouteMapNode) -> Void
    ) {
        self.item = item
        self.palette = palette
        self.reduceMotion = reduceMotion
        self.onSelect = onSelect
    }

    var body: some View {
        let node = item.node
        let isDark = palette.isDark
        let pinColor = palette.segmentColor(item.incomingSemantic)
        let labelShape = Capsule(style: .circular)

        ZStack {
            // Node Pin (Origin hollow 9pt / Intermediate solid 6pt / Destination solid 9pt + 20pt static halo)
            ZStack {
                if node.isOrigin {
                    Circle()
                        .fill(palette.pinCollar)
                        .frame(width: 9, height: 9)
                        .overlay(
                            Circle()
                                .strokeBorder(palette.textPrimary, lineWidth: 2.0)
                        )
                } else if node.isDestination {
                    if !item.suppressDestinationHalo {
                        Circle()
                            .fill(pinColor.opacity(isDark ? 0.24 : 0.16))
                            .frame(width: 20, height: 20)
                    }
                    Circle()
                        .fill(pinColor)
                        .frame(width: 9, height: 9)
                        .overlay(
                            Circle()
                                .strokeBorder(palette.pinCollar, lineWidth: 1.5)
                        )
                } else {
                    Circle()
                        .fill(pinColor)
                        .frame(width: 6, height: 6)
                        .overlay(
                            Circle()
                                .strokeBorder(palette.pinCollar, lineWidth: 1.5)
                        )
                }
            }
            .scaleEffect(item.isActive ? 1.25 : 1.0)
            .opacity(item.isDimmed ? 0.42 : 1.0)
            .animation(HimalayaMotion.press(reduceMotion: reduceMotion), value: item.isActive)
            .position(x: item.pinX, y: item.pinY)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(node.pinDisplayLabel)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction {
                onSelect(node)
            }

            // Borderless Fog-Cleared Cartographic Typography (solidifies cleanly into card pill on hover/focus)
            if let placed = item.placedLabel {
                let showCity = (placed.displayMode == .full) && node.hasDistinctCityName
                let codeColor: Color = node.isDetour
                    ? HimalayaColor.statusRed(isDark)
                    : palette.textPrimary
                let cityColor: Color = item.isActive ? palette.textPrimary : palette.textSecondary

                HStack(spacing: 4) {
                    if let code = node.airportCode, !code.isEmpty {
                        Text(verbatim: code)
                            .font(.system(size: 10.5, weight: .semibold))
                            .tracking(0.4)
                            .foregroundStyle(codeColor)
                            .lineLimit(1)

                        if showCity {
                            Text(verbatim: node.label)
                                .font(.system(size: 11, weight: .regular))
                                .foregroundStyle(cityColor)
                                .lineLimit(1)
                        }
                    } else {
                        Text(verbatim: node.label)
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(codeColor)
                            .lineLimit(1)
                    }
                }
                .padding(.horizontal, 6)
                .frame(height: 18)
                .background {
                    ZStack {
                        // Resting fog halo clears dot matrix behind letters without hard chrome
                        labelShape
                            .fill(palette.labelFog)
                            .blur(radius: 2.6)
                            .opacity(item.isActive ? 0.0 : 1.0)

                        // Active hover/focus solidifies cleanly into a crisp elevated badge
                        labelShape
                            .fill(HimalayaColor.cardSurface(isDark))
                            .overlay(
                                labelShape.strokeBorder(
                                    HimalayaColor.borderControl(isDark),
                                    lineWidth: 1.0
                                )
                            )
                            .shadow(
                                color: palette.badgeShadow,
                                radius: isDark ? 8 : 5,
                                x: 0,
                                y: isDark ? 3 : 1.5
                            )
                            .opacity(item.isActive ? 1.0 : 0.0)
                    }
                }
                .opacity(item.isDimmed ? 0.36 : 1.0)
                .animation(
                    reduceMotion ? nil : .easeOut(duration: 0.16),
                    value: item.isActive
                )
                .position(x: item.labelX, y: item.labelY)
                .accessibilityHidden(true)
            }
        }
    }
}

// MARK: - Minimalist Two-Slot HUD Overlay (Top-Left Verdict Slot + Bottom-Right Control Cluster)

private struct RouteMapHUDOverlay: View {
    let model: RouteMapModel
    let verdictHeadline: String
    let metricSummary: String?
    let tone: RouteMapTone
    let isNarrow: Bool
    let palette: RouteMapPalette
    let l10n: L10n
    let reduceMotion: Bool

    var body: some View {
        let maxVerdictWidth = max(140.0, min(model.measuredSize.width > 40 ? model.measuredSize.width - 24.0 : 420.0, 420.0))

        VStack(spacing: 0) {
            // Top-Left Single Verdict Slot (in-place hover telemetry swap; zero extra floating pills)
            HStack(alignment: .top, spacing: 0) {
                RouteMapVerdictSlotView(
                    model: model,
                    verdictHeadline: verdictHeadline,
                    metricSummary: metricSummary,
                    tone: tone,
                    isNarrow: isNarrow,
                    maxWidth: maxVerdictWidth,
                    palette: palette,
                    l10n: l10n,
                    reduceMotion: reduceMotion
                )
                Spacer(minLength: 0)
            }
            .padding(.top, 12)
            .padding(.horizontal, 12)

            Spacer(minLength: 0)

            // Bottom-Right Control Cluster: [Ideal?] [- | +] [Reset?]
            HStack(alignment: .bottom, spacing: 0) {
                Spacer(minLength: 0)
                RouteMapControlClusterView(
                    model: model,
                    tone: tone,
                    isNarrow: isNarrow,
                    palette: palette,
                    l10n: l10n,
                    reduceMotion: reduceMotion
                )
            }
            .padding(.bottom, 12)
            .padding(.horizontal, 12)
        }
    }
}

private struct RouteMapVerdictSlotView: View {
    let model: RouteMapModel
    let verdictHeadline: String
    let metricSummary: String?
    let tone: RouteMapTone
    let isNarrow: Bool
    let maxWidth: CGFloat
    let palette: RouteMapPalette
    let l10n: L10n
    let reduceMotion: Bool

    var body: some View {
        let content = resolveContent()
        let shape = Capsule(style: .circular)

        HStack(spacing: 7) {
            Circle()
                .fill(content.dotColor)
                .frame(width: 7, height: 7)

            Text(verbatim: content.primary)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(palette.textPrimary)
                .lineLimit(1)
                .truncationMode(.tail)

            if let secondary = content.secondary, !secondary.isEmpty {
                Text(verbatim: secondary)
                    .font(.system(size: 11, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(palette.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
        .id(content.transitionID)
        .transition(.opacity)
        .padding(.horizontal, 11)
        .frame(height: 28)
        .background(palette.hudFill, in: shape)
        .overlay(shape.strokeBorder(palette.hudStroke, lineWidth: 1))
        .shadow(
            color: palette.hudShadow,
            radius: palette.isDark ? 10 : 8,
            x: 0,
            y: palette.isDark ? 3 : 2
        )
        .frame(maxWidth: maxWidth, alignment: .leading)
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: content.transitionID)
        .allowsHitTesting(false)
    }

    private struct SlotContent {
        let transitionID: String
        let dotColor: Color
        let primary: String
        let secondary: String?
    }

    private func resolveContent() -> SlotContent {
        if model.scrollZoomHintActive {
            return SlotContent(
                transitionID: "hint-scroll",
                dotColor: palette.textTertiary,
                primary: l10n.routeScrollZoomHint,
                secondary: nil
            )
        }

        let effectiveTarget: RouteMapHoverTarget? = model.hover
            ?? model.externalHoveredNodeID.map { .node($0) }

        if let target = effectiveTarget {
            switch target {
            case .leg(let idx):
                if idx >= 0 && idx < model.route.segments.count {
                    let seg = model.route.segments[idx]
                    var parts: [String] = []
                    if let carrier = seg.carrierOrASN, !carrier.isEmpty {
                        parts.append(carrier)
                    }
                    if let delta = seg.deltaRttMs, delta >= 1.0 {
                        parts.append("+\(Int(delta.rounded())) ms")
                    }
                    if let km = seg.distanceKm, km >= 1.0 {
                        parts.append("\(Self.formatKilometers(km)) km")
                    }
                    return SlotContent(
                        transitionID: "leg-\(seg.id)",
                        dotColor: palette.segmentColor(seg.semantic),
                        primary: "\(seg.fromCode) → \(seg.toCode)",
                        secondary: parts.isEmpty ? nil : parts.joined(separator: " · ")
                    )
                }

            case .node(let id):
                if let node = model.route.nodes.first(where: { $0.id == id }) {
                    var parts: [String] = []
                    if let tag = node.carrierTag, !tag.isEmpty {
                        parts.append(tag)
                    } else if let org = node.asnOrg, !org.isEmpty {
                        parts.append(org)
                    }
                    if let delta = node.deltaRttMs, delta >= 1.0 {
                        parts.append("+\(Int(delta.rounded())) ms")
                    } else if let rtt = node.rttMs, rtt >= 0 {
                        parts.append("\(Int(rtt.rounded())) ms")
                    }
                    if let km = node.distanceFromPrevKm, km >= 1.0 {
                        parts.append("\(Self.formatKilometers(km)) km")
                    }
                    let dotColor: Color = if node.isDetour {
                        HimalayaColor.statusRed(palette.isDark)
                    } else if node.isBottleneck {
                        HimalayaColor.statusAmber(palette.isDark)
                    } else if let sem = model.route.incomingSemanticByNodeID[node.id] {
                        palette.segmentColor(sem)
                    } else {
                        palette.textPrimary
                    }
                    return SlotContent(
                        transitionID: "node-\(node.id)",
                        dotColor: dotColor,
                        primary: node.pinDisplayLabel,
                        secondary: parts.isEmpty ? nil : parts.joined(separator: " · ")
                    )
                }
            }
        }

        let restingDot: Color = switch tone {
        case .healthy: HimalayaColor.statusGreen(palette.isDark)
        case .detour: HimalayaColor.statusRed(palette.isDark)
        case .warning: HimalayaColor.statusAmber(palette.isDark)
        case .neutral: palette.textSecondary
        }

        return SlotContent(
            transitionID: "resting-\(verdictHeadline)",
            dotColor: restingDot,
            primary: verdictHeadline,
            secondary: isNarrow ? nil : metricSummary
        )
    }

    private static func formatKilometers(_ km: Double) -> String {
        let value = max(0, Int(km.rounded()))
        guard value >= 1_000 else { return "\(value)" }
        let thousands = value / 1_000
        let remainder = value % 1_000
        return String(format: "%d,%03d", thousands, remainder)
    }
}

private struct RouteMapControlClusterView: View {
    let model: RouteMapModel
    let tone: RouteMapTone
    let isNarrow: Bool
    let palette: RouteMapPalette
    let l10n: L10n
    let reduceMotion: Bool

    var body: some View {
        let showIdealControl = (tone == .detour) || model.showIdealArc
        let visible = (tone == .detour) || model.controlsVisible || model.isControlClusterFocused

        HStack(spacing: 6) {
            if showIdealControl {
                MapControlButton(
                    title: isNarrow ? nil : l10n.globeIdealArcAction,
                    systemImage: "circle.dashed",
                    helpText: l10n.globeIdealArcHelp,
                    isActive: model.showIdealArc,
                    isDisabled: model.route.nodes.count < 2,
                    palette: palette,
                    onFocusChanged: { focused in
                        model.handleControlClusterFocusChanged(focused, reduceMotion: reduceMotion)
                    },
                    action: {
                        withAnimation(HimalayaMotion.fast(reduceMotion: reduceMotion)) {
                            model.showIdealArc.toggle()
                        }
                    }
                )
            }

            MapSegmentedZoomPill(
                canZoomOut: model.canZoomOut,
                canZoomIn: model.canZoomIn,
                zoomOutHelp: l10n.routeZoomOutHelp,
                zoomInHelp: l10n.routeZoomInHelp,
                palette: palette,
                onFocusChanged: { focused in
                    model.handleControlClusterFocusChanged(focused, reduceMotion: reduceMotion)
                },
                onStepFactor: { factor in
                    let center = CGPoint(
                        x: model.measuredSize.width * 0.5,
                        y: model.measuredSize.height * 0.5
                    )
                    model.handleAnimatedZoom(factor: factor, anchor: center, reduceMotion: reduceMotion)
                }
            )

            // Reset button only appears when user has moved away from auto-fit (§2.8)
            if model.showsResetButton {
                MapControlButton(
                    title: nil,
                    systemImage: "arrow.counterclockwise",
                    helpText: l10n.globeCenterHelp,
                    isActive: false,
                    isDisabled: false,
                    palette: palette,
                    onFocusChanged: { focused in
                        model.handleControlClusterFocusChanged(focused, reduceMotion: reduceMotion)
                    },
                    action: {
                        model.handleResetToAutoFit(reduceMotion: reduceMotion)
                    }
                )
                .transition(.opacity)
            }
        }
        .opacity(visible ? 1.0 : 0.0)
        .allowsHitTesting(visible)
        .onHover { hovering in
            if hovering {
                model.handlePointerInsideChanged(true, reduceMotion: reduceMotion)
            }
        }
    }
}

// MARK: - Unified AppKit Pointer Router (Single Event Entry: Drag/Click Arbitration, Scroll Policy, Hover, Cursor)

private struct RouteMapPointerRouter: NSViewRepresentable {
    let model: RouteMapModel
    let reduceMotion: Bool
    let onSelectNode: @MainActor @Sendable (RouteMapNode) -> Void

    func makeNSView(context: Context) -> RouteMapPointerNSView {
        let view = RouteMapPointerNSView()
        view.model = model
        view.reduceMotion = reduceMotion
        view.onSelectNode = onSelectNode
        return view
    }

    func updateNSView(_ nsView: RouteMapPointerNSView, context: Context) {
        nsView.model = model
        nsView.reduceMotion = reduceMotion
        nsView.onSelectNode = onSelectNode
    }

    static func dismantleNSView(_ nsView: RouteMapPointerNSView, coordinator: ()) {
        nsView.detachHandlers()
    }
}

@MainActor
private final class RouteMapPointerNSView: NSView {
    weak var model: RouteMapModel?
    var reduceMotion: Bool = false
    var onSelectNode: (@MainActor @Sendable (RouteMapNode) -> Void)?

    private var trackingArea: NSTrackingArea?
    private var mouseDownPoint: CGPoint?
    private var isDragging = false
    private var isHoveringInteractive = false
    private var recentDragSamples: [(point: CGPoint, time: TimeInterval)] = []

    override var isFlipped: Bool { true }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    func detachHandlers() {
        model = nil
        onSelectNode = nil
        if let existing = trackingArea {
            removeTrackingArea(existing)
            trackingArea = nil
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.activeInKeyWindow, .mouseMoved, .mouseEnteredAndExited, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        let cursor: NSCursor = if isDragging {
            .closedHand
        } else if isHoveringInteractive {
            .pointingHand
        } else {
            .openHand
        }
        addCursorRect(bounds, cursor: cursor)
    }

    private func refreshCursorIfNeeded(dragging: Bool, interactive: Bool) {
        if isDragging != dragging || isHoveringInteractive != interactive {
            isDragging = dragging
            isHoveringInteractive = interactive
            window?.invalidateCursorRects(for: self)
        }
    }

    override func mouseEntered(with event: NSEvent) {
        model?.handlePointerInsideChanged(true, reduceMotion: reduceMotion)
    }

    override func mouseExited(with event: NSEvent) {
        refreshCursorIfNeeded(dragging: isDragging, interactive: false)
        model?.handlePointerInsideChanged(false, reduceMotion: reduceMotion)
    }

    override func mouseMoved(with event: NSEvent) {
        guard !isDragging, let model else { return }
        let local = convert(event.locationInWindow, from: nil)
        let interactive = model.handlePointerMoved(to: local, reduceMotion: reduceMotion)
        refreshCursorIfNeeded(dragging: false, interactive: interactive)
    }

    override func mouseDown(with event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        mouseDownPoint = local
        recentDragSamples = [(local, event.timestamp)]
    }

    override func mouseDragged(with event: NSEvent) {
        guard let downPt = mouseDownPoint, let model else { return }
        let local = convert(event.locationInWindow, from: nil)
        let dx = local.x - downPt.x
        let dy = local.y - downPt.y

        if !isDragging {
            guard hypot(dx, dy) > 3.0 else { return }
            refreshCursorIfNeeded(dragging: true, interactive: false)
            model.handlePanBegan()
        }

        recentDragSamples.append((local, event.timestamp))
        if recentDragSamples.count > 5 {
            recentDragSamples.removeFirst(recentDragSamples.count - 5)
        }

        model.handlePanChanged(translation: CGSize(width: dx, height: dy))
    }

    override func mouseUp(with event: NSEvent) {
        guard let downPt = mouseDownPoint, let model else {
            mouseDownPoint = nil
            return
        }
        let local = convert(event.locationInWindow, from: nil)
        mouseDownPoint = nil

        if isDragging {
            let translation = CGSize(width: local.x - downPt.x, height: local.y - downPt.y)
            let velocity = computeDragVelocity()
            recentDragSamples.removeAll(keepingCapacity: true)
            let interactive = model.handlePointerMoved(to: local, reduceMotion: reduceMotion)
            refreshCursorIfNeeded(dragging: false, interactive: interactive)
            model.handlePanEnded(translation: translation, velocity: velocity, reduceMotion: reduceMotion)
        } else {
            recentDragSamples.removeAll(keepingCapacity: true)
            let optionHeld = event.modifierFlags.contains(.option)
            if let onSelectNode {
                model.handleClick(
                    at: local,
                    clickCount: event.clickCount,
                    optionHeld: optionHeld,
                    reduceMotion: reduceMotion,
                    onSelectNode: onSelectNode
                )
            }
        }
    }

    private func computeDragVelocity() -> CGSize {
        guard recentDragSamples.count >= 2,
              let first = recentDragSamples.first,
              let last = recentDragSamples.last
        else {
            return .zero
        }
        let dt = last.time - first.time
        guard dt > 0.004 && dt < 0.25 else { return .zero }
        return CGSize(
            width: (last.point.x - first.point.x) / dt,
            height: (last.point.y - first.point.y) / dt
        )
    }

    override func magnify(with event: NSEvent) {
        guard let model else { return }
        let local = convert(event.locationInWindow, from: nil)
        let factor = max(0.5, min(2.0, 1.0 + Double(event.magnification)))
        let isEnded = (event.phase == .ended || event.phase == .cancelled)
        guard isEnded || abs(factor - 1.0) > 1e-4 else { return }
        model.handleContinuousZoom(factor: factor, anchor: local, isEnded: isEnded)
    }

    override func scrollWheel(with event: NSEvent) {
        let modifiers = event.modifierFlags
        let action = RouteMapScrollPolicy.classify(
            deltaY: Double(event.scrollingDeltaY),
            hasPreciseDeltas: event.hasPreciseScrollingDeltas,
            commandPressed: modifiers.contains(.command),
            optionPressed: modifiers.contains(.option)
        )

        switch action {
        case .passThroughToPage(let showZoomHint):
            if showZoomHint {
                model?.handleScrollPassThroughHint(reduceMotion: reduceMotion)
            }
            // Always pass plain scroll & trackpad two-finger scroll straight through to outer HimalayaScrollView
            super.scrollWheel(with: event)

        case .zoom(let factor):
            let local = convert(event.locationInWindow, from: nil)
            let isEnded = (event.phase == .ended || event.momentumPhase == .ended)
            model?.handleContinuousZoom(factor: factor, anchor: local, isEnded: isEnded)
        }
    }
}

// MARK: - Nonisolated Vector Shapes (Zero Canvas, Zero Per-Shape Viewport Recomputation, DisplayLink-Safe)

/// Single-shape ultra-restrained 30° / 15° graticule (equator/tropics/antimeridian clutter removed per §2.2).
private struct MapGraticuleShape: Shape {
    let viewport: RouteMapViewport

    nonisolated init(viewport: RouteMapViewport) {
        self.viewport = viewport
    }

    nonisolated func path(in rect: CGRect) -> Path {
        var path = Path()
        guard rect.width > 20, rect.height > 20 else { return path }

        let vp = viewport
        let range = vp.visibleURange(paddingFraction: 0.02)
        let stepDeg: Double = (vp.zoom >= 2.2) ? 15.0 : 30.0

        var lat = -60.0
        while lat <= 75.0 {
            let v = RouteMapProjection.mercatorV(lat: lat)
            let y = vp.height * 0.5 + (v - vp.centerV) * vp.worldWidth
            if y >= -2 && y <= vp.height + 2 {
                path.move(to: CGPoint(x: 0, y: y))
                path.addLine(to: CGPoint(x: vp.width, y: y))
            }
            lat += stepDeg
        }

        let minLon = RouteMapProjection.longitude(fromMercatorU: range.minU)
        let maxLon = RouteMapProjection.longitude(fromMercatorU: range.maxU)
        let firstIdx = Int(floor(minLon / stepDeg))
        let lastIdx = Int(ceil(maxLon / stepDeg))
        if firstIdx <= lastIdx {
            for idx in firstIdx...lastIdx {
                let lon = Double(idx) * stepDeg
                let u = RouteMapProjection.mercatorU(lon: lon)
                let x = vp.width * 0.5 + (u - vp.centerU) * vp.worldWidth
                if x >= -2 && x <= vp.width + 2 {
                    path.move(to: CGPoint(x: x, y: 0))
                    path.addLine(to: CGPoint(x: x, y: vp.height))
                }
            }
        }
        return path
    }
}

/// C-level affine transform of pre-cached smoothed world landmass silhouette (fill only, zero stroke).
private struct MapLandFillShape: Shape {
    let viewport: RouteMapViewport

    nonisolated init(viewport: RouteMapViewport) {
        self.viewport = viewport
    }

    nonisolated func path(in rect: CGRect) -> Path {
        guard rect.width > 20, rect.height > 20 else { return Path() }
        let vp = viewport
        let uRange = vp.visibleURange(paddingFraction: 0.02)
        let startWrap = Int(floor(uRange.minU))
        let endWrap = Int(floor(uRange.maxU))
        guard startWrap <= endWrap else { return Path() }

        let unitPath = RouteMapVectorCache.unitLandPath
        var combined = Path()
        let scale = CGFloat(vp.worldWidth)
        let ty = CGFloat(vp.height * 0.5 - vp.centerV * vp.worldWidth)

        for wrap in startWrap...endWrap {
            let tx = CGFloat(vp.width * 0.5 + (Double(wrap) - vp.centerU) * vp.worldWidth)
            let transform = CGAffineTransform(a: scale, b: 0, c: 0, d: scale, tx: tx, ty: ty)
            combined.addPath(unitPath, transform: transform)
        }
        return combined
    }
}

/// Tile-culled, geographic-anchored micro-dot matrix layer using C-level affine transforms + pan pixel quantization.
private struct MapDotMatrixLayerShape: Shape {
    let level: Int
    let viewport: RouteMapViewport
    let quantizeTranslation: Bool
    let displayScale: Double

    nonisolated init(
        level: Int,
        viewport: RouteMapViewport,
        quantizeTranslation: Bool,
        displayScale: Double
    ) {
        self.level = level
        self.viewport = viewport
        self.quantizeTranslation = quantizeTranslation
        self.displayScale = displayScale
    }

    nonisolated func path(in rect: CGRect) -> Path {
        guard rect.width > 20,
              rect.height > 20,
              level >= 0,
              level < RouteMapVectorCache.dotMatrixTilePaths.count
        else {
            return Path()
        }

        let vp = viewport
        let uRange = vp.visibleURange(paddingFraction: 0.02)
        let vRange = vp.visibleVRange(paddingFraction: 0.02)
        let startWrap = Int(floor(uRange.minU))
        let endWrap = Int(floor(uRange.maxU))
        guard startWrap <= endWrap else { return Path() }

        let tiles = RouteMapVectorCache.dotMatrixTilePaths[level]
        let scale = CGFloat(vp.worldWidth)
        let rawTy = vp.height * 0.5 - vp.centerV * vp.worldWidth
        let pixelStep = max(1.0, displayScale)
        let ty: CGFloat = quantizeTranslation
            ? CGFloat((rawTy * pixelStep).rounded() / pixelStep)
            : CGFloat(rawTy)

        var combined = Path()

        for wrap in startWrap...endWrap {
            let wrapOffset = Double(wrap)
            let rawTx = vp.width * 0.5 + (wrapOffset - vp.centerU) * vp.worldWidth
            let tx: CGFloat = quantizeTranslation
                ? CGFloat((rawTx * pixelStep).rounded() / pixelStep)
                : CGFloat(rawTx)
            let transform = CGAffineTransform(a: scale, b: 0, c: 0, d: scale, tx: tx, ty: ty)

            for tile in tiles {
                let shiftedMinU = tile.minU + wrapOffset
                let shiftedMaxU = tile.maxU + wrapOffset
                guard shiftedMaxU >= uRange.minU && shiftedMinU <= uRange.maxU &&
                      tile.maxV >= vRange.minV && tile.minV <= vRange.maxV
                else {
                    continue
                }
                combined.addPath(tile.unitPath, transform: transform)
            }
        }
        return combined
    }
}

/// Merged ground-track shadow shape applying `3pt * sin(pi * t)` screen-space drop for single-pass blur (§2.5).
private struct MapGroundShadowShape: Shape {
    let polylines: [[RouteMapMercatorPoint]]
    let routeCenterU: Double
    let viewport: RouteMapViewport

    nonisolated init(
        polylines: [[RouteMapMercatorPoint]],
        routeCenterU: Double,
        viewport: RouteMapViewport
    ) {
        self.polylines = polylines
        self.routeCenterU = routeCenterU
        self.viewport = viewport
    }

    nonisolated func path(in rect: CGRect) -> Path {
        var path = Path()
        guard !polylines.isEmpty, rect.width > 20, rect.height > 20 else { return path }

        let vp = viewport
        let wrapShift = vp.nearestWrapShift(forU: routeCenterU)

        for samples in polylines where samples.count >= 2 {
            let denom = Double(samples.count - 1)
            let p0 = vp.screenPoint(for: samples[0], wrapShift: wrapShift)
            path.move(to: CGPoint(x: p0.x, y: p0.y))
            for i in 1..<samples.count {
                let t = Double(i) / denom
                let pt = vp.screenPoint(for: samples[i], wrapShift: wrapShift)
                let dropY = 3.0 * sin(.pi * t)
                path.addLine(to: CGPoint(x: pt.x, y: pt.y + dropY))
            }
        }
        return path
    }
}

private struct MapRoutePolylineShape: Shape {
    let samples: [RouteMapMercatorPoint]
    let routeCenterU: Double
    let viewport: RouteMapViewport
    let repeatAcrossWrap: Bool

    nonisolated init(
        samples: [RouteMapMercatorPoint],
        routeCenterU: Double,
        viewport: RouteMapViewport,
        repeatAcrossWrap: Bool
    ) {
        self.samples = samples
        self.routeCenterU = routeCenterU
        self.viewport = viewport
        self.repeatAcrossWrap = repeatAcrossWrap
    }

    nonisolated func path(in rect: CGRect) -> Path {
        var path = Path()
        guard samples.count >= 2, rect.width > 20, rect.height > 20 else { return path }

        let vp = viewport
        let primaryShift = vp.nearestWrapShift(forU: routeCenterU)
        let shifts: [Int] = repeatAcrossWrap
            ? [primaryShift - 1, primaryShift, primaryShift + 1]
            : [primaryShift]

        for wrapShift in shifts {
            let p0 = vp.screenPoint(for: samples[0], wrapShift: wrapShift)
            path.move(to: CGPoint(x: p0.x, y: p0.y))
            for idx in 1..<samples.count {
                let pt = vp.screenPoint(for: samples[idx], wrapShift: wrapShift)
                path.addLine(to: CGPoint(x: pt.x, y: pt.y))
            }
        }
        return path
    }
}

private struct MapRouteHeadDotShape: Shape {
    let segmentSamples: [[RouteMapMercatorPoint]]
    let routeCenterU: Double
    let viewport: RouteMapViewport
    let progress: Double
    let dotRadius: CGFloat

    nonisolated init(
        segmentSamples: [[RouteMapMercatorPoint]],
        routeCenterU: Double,
        viewport: RouteMapViewport,
        progress: Double,
        dotRadius: CGFloat
    ) {
        self.segmentSamples = segmentSamples
        self.routeCenterU = routeCenterU
        self.viewport = viewport
        self.progress = progress
        self.dotRadius = dotRadius
    }

    nonisolated func path(in rect: CGRect) -> Path {
        var path = Path()
        guard progress > 0.005,
              progress < 0.995,
              !segmentSamples.isEmpty,
              rect.width > 20,
              rect.height > 20
        else {
            return path
        }

        let total = segmentSamples.count
        let scaled = progress * Double(total)
        let segIndex = min(total - 1, max(0, Int(floor(scaled))))
        let localT = min(1.0, max(0.0, scaled - Double(segIndex)))
        let samples = segmentSamples[segIndex]
        guard samples.count >= 2 else { return path }

        let maxIdx = Double(samples.count - 1)
        let exact = localT * maxIdx
        let i0 = min(samples.count - 1, max(0, Int(floor(exact))))
        let i1 = min(samples.count - 1, i0 + 1)
        let frac = exact - Double(i0)

        let vp = viewport
        let wrapShift = vp.nearestWrapShift(forU: routeCenterU)
        let p0 = vp.screenPoint(for: samples[i0], wrapShift: wrapShift)
        let p1 = vp.screenPoint(for: samples[i1], wrapShift: wrapShift)

        let cx = CGFloat(p0.x + (p1.x - p0.x) * frac)
        let cy = CGFloat(p0.y + (p1.y - p0.y) * frac)
        path.addEllipse(
            in: CGRect(
                x: cx - dotRadius,
                y: cy - dotRadius,
                width: dotRadius * 2,
                height: dotRadius * 2
            )
        )
        return path
    }
}

// MARK: - HUD Control Components (Accessible, Keyboard Focus Ring Compliant)

private struct MapSegmentedZoomPill: View {
    let canZoomOut: Bool
    let canZoomIn: Bool
    let zoomOutHelp: String
    let zoomInHelp: String
    let palette: RouteMapPalette
    let onFocusChanged: (Bool) -> Void
    let onStepFactor: (Double) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hoverOut = false
    @State private var hoverIn = false
    @FocusState private var focusedSide: ZoomSide?
    @State private var keyboardFocusedSide: ZoomSide? = nil

    private enum ZoomSide: Hashable {
        case zoomOut
        case zoomIn
    }

    var body: some View {
        let shape = Capsule(style: .circular)

        HStack(spacing: 0) {
            Button {
                HimalayaHaptics.snap()
                onStepFactor(1.0 / 1.45)
            } label: {
                HimalayaIcon("minus", size: 11)
                    .foregroundStyle(palette.textSecondary)
                    .frame(width: 28, height: 28)
                    .background(
                        (hoverOut && canZoomOut) ? palette.hudFillHover : Color.clear
                    )
                    .overlay(
                        HimalayaFocusRing(
                            shape: RoundedRectangle(cornerRadius: 12, style: .continuous),
                            isVisible: keyboardFocusedSide == .zoomOut
                        )
                    )
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .focused($focusedSide, equals: .zoomOut)
            .disabled(!canZoomOut)
            .opacity(canZoomOut ? 1.0 : HimalayaOpacity.disabled)
            .help(zoomOutHelp)
            .accessibilityLabel(zoomOutHelp)
            .onHover { hovering in
                hoverOut = canZoomOut && hovering
            }

            Rectangle()
                .fill(palette.hudDivider)
                .frame(width: 0.5, height: 14)

            Button {
                HimalayaHaptics.snap()
                onStepFactor(1.45)
            } label: {
                HimalayaIcon("plus", size: 11)
                    .foregroundStyle(palette.textSecondary)
                    .frame(width: 28, height: 28)
                    .background(
                        (hoverIn && canZoomIn) ? palette.hudFillHover : Color.clear
                    )
                    .overlay(
                        HimalayaFocusRing(
                            shape: RoundedRectangle(cornerRadius: 12, style: .continuous),
                            isVisible: keyboardFocusedSide == .zoomIn
                        )
                    )
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .focused($focusedSide, equals: .zoomIn)
            .disabled(!canZoomIn)
            .opacity(canZoomIn ? 1.0 : HimalayaOpacity.disabled)
            .help(zoomInHelp)
            .accessibilityLabel(zoomInHelp)
            .onHover { hovering in
                hoverIn = canZoomIn && hovering
            }
        }
        .frame(height: 28)
        .background(palette.hudFill, in: shape)
        .clipShape(shape)
        .overlay(
            shape.strokeBorder(palette.hudStroke, lineWidth: 1)
        )
        .shadow(
            color: palette.hudShadow,
            radius: palette.isDark ? 10 : 8,
            x: 0,
            y: palette.isDark ? 3 : 2
        )
        .frame(minHeight: 34)
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: hoverOut)
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: hoverIn)
        .onChange(of: focusedSide) { _, side in
            let isKb = (side != nil) && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
            keyboardFocusedSide = isKb ? side : nil
            onFocusChanged(side != nil)
        }
    }
}

private struct MapControlButton: View {
    let title: String?
    let systemImage: String
    let helpText: String
    let isActive: Bool
    let isDisabled: Bool
    let palette: RouteMapPalette
    let onFocusChanged: (Bool) -> Void
    let action: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false
    @State private var isKeyboardFocused = false
    @FocusState private var isFocused: Bool

    var body: some View {
        let shape = Capsule(style: .circular)
        let effectiveHovered = isHovered && !isDisabled
        let activeColor = palette.accent

        Button {
            HimalayaHaptics.snap()
            action()
        } label: {
            HStack(spacing: 4) {
                HimalayaIcon(systemImage, size: 11)
                    .foregroundStyle(isActive ? activeColor : palette.textSecondary)
                if let title, !title.isEmpty {
                    Text(title)
                        .font(.system(size: 11.5, weight: isActive ? .semibold : .medium))
                        .foregroundStyle(isActive ? activeColor : palette.textPrimary)
                        .fixedSize(horizontal: true, vertical: false)
                }
            }
            .padding(.horizontal, (title?.isEmpty == false) ? 9 : 8)
            .frame(height: 28)
            .background(
                isActive
                    ? activeColor.opacity(palette.isDark ? 0.18 : 0.11)
                    : (effectiveHovered ? palette.hudFillHover : palette.hudFill),
                in: shape
            )
            .overlay(
                ZStack {
                    shape.strokeBorder(
                        isActive ? activeColor.opacity(0.55) : palette.hudStroke,
                        lineWidth: 1
                    )
                    HimalayaFocusRing(shape: shape, isVisible: isKeyboardFocused)
                }
            )
            .shadow(
                color: palette.hudShadow,
                radius: palette.isDark ? 10 : 8,
                x: 0,
                y: palette.isDark ? 3 : 2
            )
            .frame(minHeight: 34)
            .contentShape(Rectangle())
        }
        .buttonStyle(HimalayaPressButtonStyle())
        .focusEffectDisabled()
        .focused($isFocused)
        .disabled(isDisabled)
        .opacity(isDisabled ? HimalayaOpacity.disabled : 1.0)
        .help(helpText)
        .accessibilityLabel(helpText)
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: effectiveHovered)
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: isActive)
        .onHover { hovering in
            guard !isDisabled else {
                isHovered = false
                return
            }
            isHovered = hovering
        }
        .onChange(of: isFocused) { _, focused in
            isKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
            onFocusChanged(focused)
        }
    }
}
