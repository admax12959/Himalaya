import AppKit
import HimalayaCore
import HimalayaDesign
import SwiftUI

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
        .onGeometryChange(for: CGSize.self) { @Sendable proxy in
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
        let isAnimatingCamera: Bool = if case .animating = model.cameraMachine.mode { true } else { false }
        let shouldAnimateCamera = !reduceMotion && isAnimatingCamera
        let quantizeDots = !model.isZooming && model.anchorZoomTransition == nil && !isAnimatingCamera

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
            let viewport: RouteMapViewport = if let anchor = anchorTransition {
                RouteMapProjection.resolveAnchoredViewport(
                    width: Double(size.width),
                    height: Double(size.height),
                    zoom: zoom,
                    screenAnchorX: anchor.screenX,
                    screenAnchorY: anchor.screenY,
                    geoAnchor: anchor.geoAnchor
                )
            } else {
                RouteMapProjection.resolveViewport(
                    width: Double(size.width),
                    height: Double(size.height),
                    camera: RouteMapCamera(lon: cameraLon, lat: cameraLat, zoom: zoom)
                )
            }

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
            dotMatrixLayer(level: 0, opacity: dotOpacities[0], applyOpacity: false)
            dotMatrixLayer(level: 1, opacity: dotOpacities[1], applyOpacity: true)
            dotMatrixLayer(level: 2, opacity: dotOpacities[2], applyOpacity: true)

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
            groundShadowLayer(polylines: shadowPlan.activeShadowPolylines, dimmed: false, plan: shadowPlan)
            groundShadowLayer(polylines: shadowPlan.dimmedShadowPolylines, dimmed: true, plan: shadowPlan)
        }
        .drawingGroup(opaque: true)
    }

    @ViewBuilder
    private func dotMatrixLayer(level: Int, opacity: Double, applyOpacity: Bool) -> some View {
        if opacity > 0.005 {
            MapDotMatrixLayerShape(
                level: level,
                viewport: viewport,
                quantizeTranslation: quantizeDotTranslation,
                displayScale: Double(displayScale)
            )
            .stroke(
                applyOpacity ? palette.landDot.opacity(opacity) : palette.landDot,
                style: StrokeStyle(lineWidth: palette.dotDiameter, lineCap: .round)
            )
        }
    }

    @ViewBuilder
    private func groundShadowLayer(
        polylines: [[RouteMapMercatorPoint]],
        dimmed: Bool,
        plan: ShadowRenderPlan
    ) -> some View {
        if !polylines.isEmpty {
            MapGroundShadowShape(
                polylines: polylines,
                routeCenterU: route.routeCenterU,
                viewport: viewport
            )
            .stroke(
                palette.groundShadowColor(opacityFactor: plan.opacityFactor, dimmed: dimmed),
                style: StrokeStyle(lineWidth: 2.4, lineCap: .round, lineJoin: .round)
            )
            .blur(radius: plan.blurRadius)
        }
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
            maxArchHeight = max(maxArchHeight, cross / max(1.0, chordPx))

            let isDimmed = (activeHighlight != nil) && !seg.isHighlighted(for: activeHighlight)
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
                let segSamples = segments.map(\.samples)
                MapRouteHeadDotShape(
                    segmentSamples: segSamples,
                    routeCenterU: routeCenterU,
                    viewport: viewport,
                    progress: arcProgress,
                    dotRadius: 6.5
                )
                .fill(cometColor.opacity(palette.isDark ? 0.34 : 0.24))

                MapRouteHeadDotShape(
                    segmentSamples: segSamples,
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
        let isHighlighted = segment.isHighlighted(for: activeHighlight)
        let isDimmed = (activeHighlight != nil) && !isHighlighted
        let coreWidth: CGFloat = isHighlighted ? 2.5 : 2.0
        let polyline = MapRoutePolylineShape(
            samples: segment.samples,
            routeCenterU: routeCenterU,
            viewport: viewport,
            repeatAcrossWrap: false
        )
        let coreArc = polyline
            .trim(from: 0, to: localTrim)
            .stroke(
                strokeColor.opacity(isDimmed ? 0.32 : 1.0),
                style: StrokeStyle(lineWidth: coreWidth, lineCap: .round, lineJoin: .round)
            )

        ZStack {
            // Ocean-matched cutout casing (width = core + 3pt) cleanly parts dot matrix beneath arc
            polyline
                .trim(from: 0, to: localTrim)
                .stroke(
                    palette.routeCasing.opacity(isDimmed ? 0.45 : 1.0),
                    style: StrokeStyle(lineWidth: coreWidth + 3.0, lineCap: .round, lineJoin: .round)
                )

            // Semantic core arc (Light uses ground shadow; Dark adds luminous glow via compositingGroup)
            if palette.isDark {
                coreArc
                    .compositingGroup()
                    .shadow(
                        color: strokeColor.opacity(isDimmed ? 0.08 : 0.34),
                        radius: 2.4,
                        x: 0,
                        y: 0
                    )
            } else {
                coreArc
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
            return ResolvedDeltaPillRenderItem(
                id: seg.id,
                segmentIndex: seg.index,
                deltaMs: Int(delta.rounded()),
                semantic: seg.semantic,
                isAnomaly: seg.isAnomaly,
                x: CGFloat((pt.x * scale).rounded() / scale),
                y: CGFloat((pt.y * scale).rounded() / scale),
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

                let isActive: Bool = switch activeHighlight {
                case .none:
                    false
                case .node(let id):
                    id == node.id
                case .leg(let segIdx):
                    (segIdx >= 0 && segIdx < route.segments.count)
                        && (route.segments[segIdx].fromNodeID == node.id || route.segments[segIdx].toNodeID == node.id)
                }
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
        let isHighlighted = (activeHighlight == .leg(item.segmentIndex))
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
        .overlay(shape.strokeBorder(segColor.opacity(borderOpacity), lineWidth: 0.5))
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
                        .overlay(Circle().strokeBorder(palette.textPrimary, lineWidth: 2.0))
                } else {
                    if node.isDestination && !item.suppressDestinationHalo {
                        Circle()
                            .fill(pinColor.opacity(isDark ? 0.24 : 0.16))
                            .frame(width: 20, height: 20)
                    }
                    let size: CGFloat = node.isDestination ? 9 : 6
                    Circle()
                        .fill(pinColor)
                        .frame(width: size, height: size)
                        .overlay(Circle().strokeBorder(palette.pinCollar, lineWidth: 1.5))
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
                let codeColor: Color = node.isDetour ? HimalayaColor.statusRed(isDark) : palette.textPrimary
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
                            .overlay(labelShape.strokeBorder(HimalayaColor.borderControl(isDark), lineWidth: 1.0))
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
                .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: item.isActive)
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
                    let parts = Self.telemetryParts(
                        carrier: seg.carrierOrASN,
                        deltaRttMs: seg.deltaRttMs,
                        fallbackRttMs: nil,
                        distanceKm: seg.distanceKm
                    )
                    return SlotContent(
                        transitionID: "leg-\(seg.id)",
                        dotColor: palette.segmentColor(seg.semantic),
                        primary: "\(seg.fromCode) → \(seg.toCode)",
                        secondary: parts.isEmpty ? nil : parts.joined(separator: " · ")
                    )
                }

            case .node(let id):
                if let node = model.route.nodes.first(where: { $0.id == id }) {
                    let carrier = (node.carrierTag?.isEmpty == false) ? node.carrierTag : node.asnOrg
                    let parts = Self.telemetryParts(
                        carrier: carrier,
                        deltaRttMs: node.deltaRttMs,
                        fallbackRttMs: node.rttMs,
                        distanceKm: node.distanceFromPrevKm
                    )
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

    private static func telemetryParts(
        carrier: String?,
        deltaRttMs: Double?,
        fallbackRttMs: Double?,
        distanceKm: Double?
    ) -> [String] {
        var parts: [String] = []
        if let carrier, !carrier.isEmpty {
            parts.append(carrier)
        }
        if let delta = deltaRttMs, delta >= 1.0 {
            parts.append("+\(Int(delta.rounded())) ms")
        } else if let rtt = fallbackRttMs, rtt >= 0 {
            parts.append("\(Int(rtt.rounded())) ms")
        }
        if let km = distanceKm, km >= 1.0 {
            parts.append("\(formatKilometers(km)) km")
        }
        return parts
    }

    private static func formatKilometers(_ km: Double) -> String {
        let value = max(0, Int(km.rounded()))
        guard value >= 1_000 else { return "\(value)" }
        return String(format: "%d,%03d", value / 1_000, value % 1_000)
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
        updateNSView(view, context: context)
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
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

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
        let cursor: NSCursor = isDragging ? .closedHand : (isHoveringInteractive ? .pointingHand : .openHand)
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
            if let onSelectNode {
                model.handleClick(
                    at: local,
                    clickCount: event.clickCount,
                    optionHeld: event.modifierFlags.contains(.option),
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
    @State private var hoveredSide: ZoomSide? = nil
    @FocusState private var focusedSide: ZoomSide?
    @State private var keyboardFocusedSide: ZoomSide? = nil

    private enum ZoomSide: Hashable {
        case zoomOut
        case zoomIn
    }

    var body: some View {
        let shape = Capsule(style: .circular)

        HStack(spacing: 0) {
            zoomStepButton(
                side: .zoomOut,
                icon: "minus",
                enabled: canZoomOut,
                factor: 1.0 / 1.45,
                helpText: zoomOutHelp
            )

            Rectangle()
                .fill(palette.hudDivider)
                .frame(width: 0.5, height: 14)

            zoomStepButton(
                side: .zoomIn,
                icon: "plus",
                enabled: canZoomIn,
                factor: 1.45,
                helpText: zoomInHelp
            )
        }
        .frame(height: 28)
        .background(palette.hudFill, in: shape)
        .clipShape(shape)
        .overlay(shape.strokeBorder(palette.hudStroke, lineWidth: 1))
        .shadow(
            color: palette.hudShadow,
            radius: palette.isDark ? 10 : 8,
            x: 0,
            y: palette.isDark ? 3 : 2
        )
        .frame(minHeight: 34)
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: hoveredSide)
        .onChange(of: focusedSide) { _, side in
            let isKb = (side != nil) && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
            keyboardFocusedSide = isKb ? side : nil
            onFocusChanged(side != nil)
        }
    }

    private func zoomStepButton(
        side: ZoomSide,
        icon: String,
        enabled: Bool,
        factor: Double,
        helpText: String
    ) -> some View {
        Button {
            HimalayaHaptics.snap()
            onStepFactor(factor)
        } label: {
            HimalayaIcon(icon, size: 11)
                .foregroundStyle(palette.textSecondary)
                .frame(width: 28, height: 28)
                .background((hoveredSide == side && enabled) ? palette.hudFillHover : Color.clear)
                .overlay(
                    HimalayaFocusRing(
                        shape: RoundedRectangle(cornerRadius: 12, style: .continuous),
                        isVisible: keyboardFocusedSide == side
                    )
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .focused($focusedSide, equals: side)
        .disabled(!enabled)
        .opacity(enabled ? 1.0 : HimalayaOpacity.disabled)
        .help(helpText)
        .accessibilityLabel(helpText)
        .onHover { hovering in
            if hovering && enabled {
                hoveredSide = side
            } else if hoveredSide == side {
                hoveredSide = nil
            }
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
    let onFocusChanged: @MainActor @Sendable (Bool) -> Void
    let action: @MainActor @Sendable () -> Void

    var body: some View {
        let palette = palette
        let isActive = isActive
        let title = title
        let systemImage = systemImage
        let activeColor = palette.accent
        let activeBg = activeColor.opacity(palette.isDark ? 0.18 : 0.11)
        let activeBorder = activeColor.opacity(0.55)

        HimalayaInteractiveButton(
            shape: Capsule(style: .circular),
            visualHeight: 28,
            minHitHeight: 34,
            horizontalPadding: (title?.isEmpty == false) ? 9 : 8,
            alignment: .center,
            haptic: .snap,
            isSelected: isActive,
            isDisabled: isDisabled,
            background: { hovered in
                isActive ? activeBg : (hovered ? palette.hudFillHover : palette.hudFill)
            },
            border: { _ in
                isActive ? activeBorder : palette.hudStroke
            },
            onFocusChanged: onFocusChanged,
            action: action
        ) { _ in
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
        }
        .shadow(
            color: palette.hudShadow,
            radius: palette.isDark ? 10 : 8,
            x: 0,
            y: palette.isDark ? 3 : 2
        )
        .help(helpText)
        .accessibilityLabel(helpText)
    }
}
