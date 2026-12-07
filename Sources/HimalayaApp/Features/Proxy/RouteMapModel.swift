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

internal enum RouteMapSegmentSemantic: Sendable, Equatable {
    case accentHealthy
    case neutralHealthy
    case bottleneck
    case detour
}

internal struct RouteMapSegment: Identifiable, Sendable, Equatable {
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

    nonisolated func isHighlighted(for activeHighlight: RouteMapHoverTarget?) -> Bool {
        guard let activeHighlight else { return false }
        switch activeHighlight {
        case .node(let id):
            return fromNodeID == id || toNodeID == id
        case .leg(let idx):
            return index == idx
        }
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
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attrs))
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
            let codeOnly = max(24.0, ceil(codeW + horizontalPad))
            if node.hasDistinctCityName {
                let cityW = measure(node.label, font: cityFont)
                return (fullWidth: max(28.0, ceil(codeW + 4.0 + cityW + horizontalPad)), codeOnlyWidth: codeOnly)
            }
            return (fullWidth: codeOnly, codeOnlyWidth: codeOnly)
        }
        let labelW = max(26.0, ceil(measure(node.label, font: codeFont) + horizontalPad))
        return (fullWidth: labelW, codeOnlyWidth: labelW)
    }

    static func measureDeltaPillText(deltaMs: Int) -> Double {
        let numFont = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .semibold)
        let unitFont = NSFont.systemFont(ofSize: 9.5, weight: .medium)
        return ceil(measure("+\(deltaMs)", font: numFont) + 2.5 + measure("ms", font: unitFont))
    }
}

internal struct RouteMapRoute: Sendable, Equatable {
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

                let segSemantic: RouteMapSegmentSemantic = if to.isDetour || from.isDetour {
                    .detour
                } else if to.isBottleneck {
                    .bottleneck
                } else if tone == .neutral || hasAnyAnomaly {
                    .neutralHealthy
                } else {
                    .accentHealthy
                }

                // Compute segment delta RTT preserving negative ICMP artifacts (never clamped to +0)
                let deltaRtt: Double? = if let curRtt = from.rttMs, let nextRtt = to.rttMs, curRtt.isFinite, nextRtt.isFinite {
                    nextRtt - curRtt
                } else if let d = to.deltaRttMs, d.isFinite {
                    d
                } else {
                    nil
                }

                let segID = "seg-\(idx)-\(from.id)-\(to.id)"
                let carrierOrASN: String? = [to.carrierTag, from.carrierTag, to.asnOrg]
                    .compactMap { $0 }
                    .first { !$0.isEmpty }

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

                let pillTextWidth: Double = (deltaRtt ?? 0) >= 1.0
                    ? RouteMapTextMetrics.measureDeltaPillText(deltaMs: Int(deltaRtt!.rounded()))
                    : 0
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

// MARK: - Scheme C Himalaya Edition Palette (Spec §2.2)

internal struct RouteMapPalette: Sendable, Equatable {
    let isDark: Bool
    let increasedContrast: Bool
    let accent: Color

    private nonisolated static func srgb(_ r: Int, _ g: Int, _ b: Int, opacity: Double = 1.0) -> Color {
        Color(red: Double(r) / 255.0, green: Double(g) / 255.0, blue: Double(b) / 255.0).opacity(opacity)
    }

    private nonisolated static let lightInkShadow = srgb(0x16, 0x1E, 0x2E)

    var oceanCenter: Color { isDark ? Self.srgb(0x1B, 0x1E, 0x23) : Self.srgb(0xFC, 0xFC, 0xFD) }
    var oceanEdge: Color { isDark ? Self.srgb(0x15, 0x17, 0x1B) : Self.srgb(0xF2, 0xF4, 0xF7) }
    var landTint: Color { isDark ? Self.srgb(0x20, 0x23, 0x29) : Self.srgb(0xEE, 0xF1, 0xF4) }
    var dotDiameter: CGFloat { isDark ? 1.6 : 1.5 }
    var graticule: Color { isDark ? Color.white.opacity(0.028) : Self.lightInkShadow.opacity(0.03) }
    var routeCasing: Color { oceanCenter.opacity(increasedContrast ? 1.0 : 0.95) }
    var pinCollar: Color { HimalayaColor.cardSurface(isDark) }
    var labelFog: Color { oceanCenter.opacity(0.92) }
    var pillSurface: Color { oceanCenter.opacity(0.94) }
    var hudFillHover: Color { HimalayaColor.controlSurfaceHover(isDark) }
    var hudStroke: Color { HimalayaColor.borderSubtle(isDark, increasedContrast: increasedContrast) }
    var hudDivider: Color { isDark ? Color.white.opacity(0.10) : Color.black.opacity(0.085) }
    var hudShadow: Color { isDark ? Color.black.opacity(0.32) : Self.lightInkShadow.opacity(0.065) }
    var badgeShadow: Color { isDark ? Color.black.opacity(0.42) : Self.lightInkShadow.opacity(0.09) }
    var textPrimary: Color { HimalayaColor.textPrimary(isDark) }
    var textSecondary: Color { HimalayaColor.textSecondary(isDark) }
    var textTertiary: Color { HimalayaColor.textTertiary(isDark) }

    var landDot: Color {
        if increasedContrast {
            return isDark ? Self.srgb(0x4A, 0x50, 0x5A) : Self.srgb(0xB9, 0xC1, 0xCC)
        }
        return isDark ? Self.srgb(0x3A, 0x3F, 0x47) : Self.srgb(0xCD, 0xD3, 0xDB)
    }

    var idealArcStroke: Color {
        isDark ? Self.srgb(0x79, 0x82, 0x93, opacity: 0.85) : Self.srgb(0x86, 0x90, 0xA2, opacity: 0.85)
    }

    var hudFill: Color {
        isDark ? Self.srgb(0x27, 0x2A, 0x31, opacity: 0.92) : Self.srgb(0xFB, 0xFC, 0xFC, opacity: 0.92)
    }

    nonisolated func segmentColor(_ semantic: RouteMapSegmentSemantic) -> Color {
        switch semantic {
        case .accentHealthy: return accent
        case .neutralHealthy: return HimalayaColor.textSecondary(isDark)
        case .bottleneck: return HimalayaColor.statusAmber(isDark)
        case .detour: return HimalayaColor.statusRed(isDark)
        }
    }

    nonisolated func groundShadowColor(opacityFactor: Double, dimmed: Bool) -> Color {
        let alpha = (isDark ? 0.50 : 0.10) * opacityFactor * (dimmed ? 0.40 : 1.0)
        return isDark ? Color.black.opacity(alpha) : Self.lightInkShadow.opacity(alpha)
    }
}

// MARK: - Interactive Hover Target & Anchored Zoom State

internal enum RouteMapHoverTarget: Sendable, Equatable {
    case node(String)
    case leg(Int)
}

internal struct RouteMapAnchorZoomTransition: Sendable, Equatable {
    let screenX: Double
    let screenY: Double
    let geoAnchor: RouteMapMercatorPoint
}

// MARK: - @Observable RouteMapModel (Single Source of Truth, Isolated Observation)

@MainActor
@Observable
internal final class RouteMapModel {
    private enum TimerSlot: Hashable {
        case routeRefit
        case hover
        case zoomSettle
        case animationSettle
        case controlsFade
        case scrollHint
        case replay
    }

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
    @ObservationIgnored private var timers: [TimerSlot: Task<Void, Never>] = [:]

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
    var canZoomOut: Bool { camera.zoom > RouteMapProjection.minZoom + 0.01 }
    var canZoomIn: Bool { camera.zoom < RouteMapProjection.maxZoom - 0.01 }

    private var hasUsableViewport: Bool {
        cameraMachine.isReady && measuredSize.width > 40 && measuredSize.height > 40
    }

    var activeHighlightTarget: RouteMapHoverTarget? {
        hover ?? externalHoveredNodeID.map(RouteMapHoverTarget.node) ?? focusedNodeID.map(RouteMapHoverTarget.node)
    }

    func teardown() {
        for task in timers.values {
            task.cancel()
        }
        timers.removeAll()
    }

    // MARK: - Timer & Motion Helpers

    private func cancelTimer(_ slot: TimerSlot) {
        timers.removeValue(forKey: slot)?.cancel()
    }

    private func scheduleTimer(
        _ slot: TimerSlot,
        delayMs: Int,
        action: @escaping @MainActor (RouteMapModel) -> Void
    ) {
        cancelTimer(slot)
        timers[slot] = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(delayMs))
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }
            action(self)
        }
    }

    private func animateIfAllowed(_ animation: Animation?, reduceMotion accessibilityReduceMotion: Bool, _ updates: () -> Void) {
        if accessibilityReduceMotion || animation == nil {
            updates()
        } else {
            withAnimation(animation) { updates() }
        }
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
        } else {
            showIdealArc = false
            if !isPointerInsideMap && !isControlClusterFocused {
                controlsVisible = false
            }
        }

        // Clear stale hover if node no longer exists
        if case .node(let id) = hover, !nodes.contains(where: { $0.id == id }) {
            hover = nil
            rawHoverTarget = nil
        }

        guard hasUsableViewport else { return }

        // Coalesce rapid live-trace updates by 250ms; never refit if user owns camera (§3.2)
        cancelTimer(.routeRefit)
        if cameraMachine.allowsAutoRefit {
            let expectedRevision = updated.revision
            scheduleTimer(.routeRefit, delayMs: 250) { model in
                guard model.route.revision == expectedRevision else { return }
                let fit = model.computeAutoFitCamera(for: model.route, size: model.measuredSize)
                let continuousFit = model.continuousLongitudeCamera(toward: fit)
                model.anchorZoomTransition = nil
                let transition = model.cameraMachine.send(.routeRevisionChanged(autoFitCamera: continuousFit))
                if transition.shouldAnimate && !reduceMotion {
                    model.scheduleAnimationSettle(runID: transition.runID, durationMs: 240)
                } else {
                    _ = model.cameraMachine.send(.animationCompleted(runID: transition.runID))
                }
                if transition.shouldSolveLayout {
                    model.solveLayout(preserveHysteresis: false)
                }
            }
        } else {
            let transition = cameraMachine.send(.routeRevisionChanged(autoFitCamera: cameraMachine.camera))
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
        guard let targetNode = matchedNode, hasUsableViewport else { return }
        guard let panned = RouteMapProjection.ensureVisibleCamera(
            for: targetNode.coordinate,
            currentCamera: cameraMachine.camera,
            viewport: currentViewport(),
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
        cancelTimer(.replay)
        guard !route.segments.isEmpty, !reduceMotion else {
            arcProgress = 1.0
            return
        }
        arcProgress = 0.0
        timers[.replay] = Task { @MainActor [weak self] in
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
        cancelTimer(.routeRefit)
        cancelTimer(.zoomSettle)
        cancelTimer(.animationSettle)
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
            let target = RouteMapProjection.pannedCamera(
                from: start,
                deltaX: Double(translation.width) + rawExtraX * clampScale,
                deltaY: Double(translation.height) + rawExtraY * clampScale,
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
        guard hasUsableViewport else { return }
        cancelTimer(.routeRefit)
        cancelTimer(.animationSettle)
        anchorZoomTransition = nil

        let zoomed = RouteMapProjection.zoomedCamera(
            from: cameraMachine.camera,
            factor: factor,
            anchorX: Double(anchor.x),
            anchorY: Double(anchor.y),
            viewport: currentViewport()
        )
        if abs(zoomed.zoom - cameraMachine.camera.zoom) > 1e-5 {
            _ = cameraMachine.send(.zoomChanged(camera: zoomed))
        }

        cancelTimer(.zoomSettle)
        if isEnded {
            let transition = cameraMachine.send(.zoomEnded)
            if transition.shouldSolveLayout {
                solveLayout(preserveHysteresis: true)
            }
        } else {
            scheduleTimer(.zoomSettle, delayMs: 180) { model in
                let transition = model.cameraMachine.send(.zoomEnded)
                if transition.shouldSolveLayout {
                    model.solveLayout(preserveHysteresis: true)
                }
            }
        }
    }

    func handleAnimatedZoom(factor: Double, anchor: CGPoint, reduceMotion: Bool) {
        guard hasUsableViewport else { return }
        cancelTimer(.routeRefit)
        cancelTimer(.zoomSettle)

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
        let geoAnchor = RouteMapMercatorPoint(
            u: vp.centerU + (Double(anchor.x) - vp.width * 0.5) / vp.worldWidth,
            v: vp.centerV + (Double(anchor.y) - vp.height * 0.5) / vp.worldWidth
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
        guard hasUsableViewport else { return }
        cancelTimer(.routeRefit)
        cancelTimer(.zoomSettle)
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
        let fast = HimalayaMotion.fast(reduceMotion: false)
        animateIfAllowed(fast, reduceMotion: reduceMotion) {
            scrollZoomHintActive = true
        }
        scheduleTimer(.scrollHint, delayMs: 1200) { model in
            model.animateIfAllowed(fast, reduceMotion: reduceMotion) {
                model.scrollZoomHintActive = false
            }
        }
    }

    func handlePointerInsideChanged(_ inside: Bool, reduceMotion: Bool) {
        isPointerInsideMap = inside
        cancelTimer(.controlsFade)

        if route.tone == .detour || isControlClusterFocused {
            controlsVisible = true
            return
        }

        if inside {
            animateIfAllowed(.easeOut(duration: 0.16), reduceMotion: reduceMotion) {
                controlsVisible = true
            }
        } else {
            clearHoverWithCoyote(reduceMotion: reduceMotion)
            scheduleTimer(.controlsFade, delayMs: 450) { model in
                guard !model.isPointerInsideMap,
                      !model.isControlClusterFocused,
                      model.route.tone != .detour
                else {
                    return
                }
                model.animateIfAllowed(.easeOut(duration: 0.30), reduceMotion: reduceMotion) {
                    model.controlsVisible = false
                }
            }
        }
    }

    func handleControlClusterFocusChanged(_ focused: Bool, reduceMotion: Bool) {
        isControlClusterFocused = focused
        if focused {
            cancelTimer(.controlsFade)
            controlsVisible = true
        } else if !isPointerInsideMap && route.tone != .detour {
            handlePointerInsideChanged(false, reduceMotion: reduceMotion)
        }
    }

    /// Single-source pointer hit testing (node pin <= 14pt or label rect -> .node; Δ pill or arc <= 8pt -> .leg).
    /// Returns `true` when pointer is over an interactive node or Δ pill (for `.pointingHand` cursor).
    @discardableResult
    func handlePointerMoved(to localPoint: CGPoint, reduceMotion: Bool) -> Bool {
        guard hasUsableViewport, !isPanning else { return false }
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
        guard hasUsableViewport else { return }

        // Clicking a node or Δ pill immediately selects without waiting for double-click (§3.3)
        if let hit = hitTest(point: localPoint) {
            let resolvedNodeID: String? = switch hit {
            case .node(let nodeID):
                nodeID
            case .leg(let segIdx):
                (segIdx >= 0 && segIdx < route.segments.count) ? route.segments[segIdx].toNodeID : nil
            }
            if let resolvedNodeID, let node = route.nodes.first(where: { $0.id == resolvedNodeID }) {
                HimalayaHaptics.snap()
                focusedNodeID = node.id
                onSelectNode(node)
                return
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
        return bestSegIdx.map(RouteMapHoverTarget.leg)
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
        cancelTimer(.hover)

        if let next {
            // 60ms intent delay before updating verdict slot (§2.1)
            let fast = HimalayaMotion.fast(reduceMotion: false)
            scheduleTimer(.hover, delayMs: 60) { model in
                guard model.rawHoverTarget == next else { return }
                model.animateIfAllowed(fast, reduceMotion: reduceMotion) {
                    model.hover = next
                }
            }
        } else {
            clearHoverWithCoyote(reduceMotion: reduceMotion)
        }
    }

    private func clearHoverWithCoyote(reduceMotion: Bool) {
        rawHoverTarget = nil
        cancelTimer(.hover)
        guard hover != nil else { return }
        // 120ms coyote exit before restoring verdict slot (§2.1)
        let fast = HimalayaMotion.fast(reduceMotion: false)
        scheduleTimer(.hover, delayMs: 120) { model in
            guard model.rawHoverTarget == nil else { return }
            model.animateIfAllowed(fast, reduceMotion: reduceMotion) {
                model.hover = nil
            }
        }
    }

    private func applyAnimatedCameraTransition(
        event: RouteMapCameraMachine.Event,
        anchorTransition: RouteMapAnchorZoomTransition?,
        reduceMotion: Bool
    ) {
        cancelTimer(.animationSettle)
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
        scheduleTimer(.animationSettle, delayMs: durationMs) { model in
            let completed = model.cameraMachine.send(.animationCompleted(runID: runID))
            if model.cameraMachine.runID == runID {
                model.anchorZoomTransition = nil
            }
            if completed.shouldSolveLayout {
                model.solveLayout(preserveHysteresis: true)
            }
        }
    }

    func solveLayout(preserveHysteresis: Bool) {
        guard measuredSize.width > 40, measuredSize.height > 40 else { return }
        let vp = currentViewport()
        layout = RouteMapAnnotationSolver.solve(
            nodes: route.annotationNodes,
            segments: route.annotationSegments,
            viewport: vp,
            routeCenterU: route.routeCenterU,
            hudObstacles: hudObstacleRects(for: measuredSize),
            previousSlots: preserveHysteresis ? layout.slotMemory : [:]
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
