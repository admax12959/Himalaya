import HimalayaCore
import HimalayaDesign
import SwiftUI

internal struct RouteGlobeNode: Identifiable, Sendable, Equatable, Hashable {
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

    nonisolated func matches(hopNumber targetHop: Int?) -> Bool {
        guard let targetHop else { return false }
        if hopNumber == targetHop {
            return true
        }
        return representedHopNumbers.contains(targetHop)
    }
}

internal enum RouteGlobeTone: Sendable, Equatable {
    case healthy
    case detour
    case warning
    case neutral
}

private enum RouteGlobeSegmentTone: Sendable, Equatable {
    case healthy
    case detour
    case bottleneck
    case accent
}

private struct RouteGlobeSegment: Identifiable, Sendable, Equatable {
    let id: String
    let index: Int
    let totalCount: Int
    let fromNodeID: String
    let toNodeID: String
    let samples: [GlobeArcSample]
    let tone: RouteGlobeSegmentTone

    nonisolated init(
        id: String,
        index: Int,
        totalCount: Int,
        fromNodeID: String,
        toNodeID: String,
        samples: [GlobeArcSample],
        tone: RouteGlobeSegmentTone
    ) {
        self.id = id
        self.index = index
        self.totalCount = totalCount
        self.fromNodeID = fromNodeID
        self.toNodeID = toNodeID
        self.samples = samples
        self.tone = tone
    }
}

private struct GlobePathStripItem: Identifiable, Sendable, Equatable {
    let id: String
    let node: RouteGlobeNode?
    let ellipsisText: String?
    let outgoingEdgeLabel: String?
    let outgoingHasArrow: Bool
    let outgoingIsDetour: Bool
    let outgoingIsBottleneck: Bool
    let outgoingIsPremium: Bool

    nonisolated init(
        id: String,
        node: RouteGlobeNode?,
        ellipsisText: String? = nil,
        outgoingEdgeLabel: String?,
        outgoingHasArrow: Bool,
        outgoingIsDetour: Bool,
        outgoingIsBottleneck: Bool,
        outgoingIsPremium: Bool
    ) {
        self.id = id
        self.node = node
        self.ellipsisText = ellipsisText
        self.outgoingEdgeLabel = outgoingEdgeLabel
        self.outgoingHasArrow = outgoingHasArrow
        self.outgoingIsDetour = outgoingIsDetour
        self.outgoingIsBottleneck = outgoingIsBottleneck
        self.outgoingIsPremium = outgoingIsPremium
    }
}

private struct GlobeLeaderLine: Sendable, Equatable {
    let start: CGPoint
    let end: CGPoint
    let isHighlighted: Bool

    nonisolated init(start: CGPoint, end: CGPoint, isHighlighted: Bool) {
        self.start = start
        self.end = end
        self.isHighlighted = isHighlighted
    }
}

private struct ResolvedGlobePin: Identifiable, Sendable, Equatable {
    let id: String
    let node: RouteGlobeNode
    let pinX: CGFloat
    let pinY: CGFloat
    let depthZ: Double
    let isFocused: Bool
    let isHovered: Bool
    let labelPosition: CGPoint?
    let leaderLine: GlobeLeaderLine?

    nonisolated init(
        id: String,
        node: RouteGlobeNode,
        pinX: CGFloat,
        pinY: CGFloat,
        depthZ: Double,
        isFocused: Bool,
        isHovered: Bool,
        labelPosition: CGPoint?,
        leaderLine: GlobeLeaderLine?
    ) {
        self.id = id
        self.node = node
        self.pinX = pinX
        self.pinY = pinY
        self.depthZ = depthZ
        self.isFocused = isFocused
        self.isHovered = isHovered
        self.labelPosition = labelPosition
        self.leaderLine = leaderLine
    }
}

private struct GlobeViewport: Sendable, Equatable {
    let centerX: Double
    let centerY: Double
    let radius: Double

    nonisolated static let minZoom: Double = 1.0
    nonisolated static let maxZoom: Double = 2.4

    nonisolated static func clampedZoom(_ zoom: Double) -> Double {
        guard zoom.isFinite else { return minZoom }
        return min(maxZoom, max(minZoom, zoom))
    }

    nonisolated static func resolve(
        in rect: CGRect,
        hasPathStrip: Bool,
        zoomScale: Double = 1.0
    ) -> GlobeViewport {
        let topInset: Double = 36
        let bottomInset: Double = hasPathStrip ? 46 : 22
        let usableH = max(84.0, Double(rect.height) - topInset - bottomInset)
        let usableW = max(84.0, Double(rect.width) - 32.0)
        let baseRadius = max(56.0, min(usableW * 0.34, usableH * 0.44))
        let radius = baseRadius * clampedZoom(zoomScale)
        let cx = Double(rect.midX)
        let cy = Double(rect.minY) + topInset + usableH * 0.49
        return GlobeViewport(centerX: cx, centerY: cy, radius: radius)
    }
}

/// Adaptive "Atlas Object" cartographic palette harmonized with Himalaya's Light & Dark card surfaces.
/// Ocean, land, and atmosphere remain strictly neutral across all 4 accent palettes; `theme.accent` is reserved for interactive focus.
private struct GlobeAtlasPalette: Sendable {
    let isDark: Bool

    // Card surface & subtle studio stage glow behind the floating sphere
    var cardSurface: Color { HimalayaColor.cardSurface(isDark) }
    var stageCenterGlow: Color {
        isDark
            ? Color(red: 0.149, green: 0.165, blue: 0.192) // #262A31
            : Color(red: 0.945, green: 0.957, blue: 0.973) // #F1F4F8
    }

    // Grounded contact shadow & sphere volumetric drop shadow
    var contactShadowColor: Color {
        isDark
            ? Color.black.opacity(0.50)
            : Color(red: 0.086, green: 0.118, blue: 0.180).opacity(0.18) // #161E2E@0.18
    }
    var sphereShadowPrimary: Color {
        isDark
            ? Color.black.opacity(0.40)
            : Color(red: 0.086, green: 0.118, blue: 0.180).opacity(0.10)
    }
    var sphereShadowTight: Color {
        isDark
            ? Color.black.opacity(0.32)
            : Color(red: 0.086, green: 0.118, blue: 0.180).opacity(0.06)
    }

    // Calm paper-atlas atmospheric halo (zero neon cyan)
    var atmosphereInner: Color {
        isDark
            ? Color(red: 0.435, green: 0.553, blue: 0.722).opacity(0.28) // #6F8DB8@0.28
            : Color(red: 0.663, green: 0.741, blue: 0.851).opacity(0.35) // #A9BDD9@0.35
    }
    var atmosphereMid: Color {
        isDark
            ? Color(red: 0.231, green: 0.322, blue: 0.455).opacity(0.10) // #3B5274@0.10
            : Color(red: 0.831, green: 0.871, blue: 0.922).opacity(0.12) // #D4DEEB@0.12
    }

    // 3-stop sculpted spherical ocean
    var oceanHighlight: Color {
        isDark
            ? Color(red: 0.173, green: 0.216, blue: 0.275) // #2C3746
            : Color(red: 0.933, green: 0.953, blue: 0.973) // #EEF3F8
    }
    var oceanMid: Color {
        isDark
            ? Color(red: 0.110, green: 0.141, blue: 0.192) // #1C2431
            : Color(red: 0.827, green: 0.871, blue: 0.922) // #D3DEEB
    }
    var oceanEdge: Color {
        isDark
            ? Color(red: 0.067, green: 0.086, blue: 0.118) // #11161E
            : Color(red: 0.698, green: 0.757, blue: 0.835) // #B2C1D5
    }

    // Graticule (drawn beneath landmasses)
    var graticuleRegular: Color {
        isDark
            ? Color.white.opacity(0.045)
            : Color(red: 0.086, green: 0.118, blue: 0.180).opacity(0.06)
    }
    var graticuleEquator: Color {
        isDark
            ? Color.white.opacity(0.085)
            : Color(red: 0.086, green: 0.118, blue: 0.180).opacity(0.11)
    }

    // Sculpted paper-stone landmasses & crisp coastlines
    var landFill: Color {
        isDark
            ? Color(red: 0.227, green: 0.259, blue: 0.314) // #3A4250
            : Color(red: 0.984, green: 0.980, blue: 0.969) // #FBFAF7 warm stone white
    }
    var coastlineStroke: Color {
        isDark
            ? Color(red: 0.400, green: 0.455, blue: 0.541).opacity(0.85) // #66748A@0.85
            : Color(red: 0.498, green: 0.557, blue: 0.651).opacity(0.75) // #7F8EA6@0.75
    }

    // True terminator curvature shading (laid OVER both ocean and land for 3D volume)
    var terminatorMid: Color {
        isDark
            ? Color.black.opacity(0.30)
            : Color(red: 0.137, green: 0.196, blue: 0.302).opacity(0.10) // #23324D@0.10
    }
    var terminatorEdge: Color {
        isDark
            ? Color.black.opacity(0.50)
            : Color(red: 0.102, green: 0.145, blue: 0.251).opacity(0.24) // #1A2540@0.24
    }
    var specularHighlight: Color {
        isDark
            ? Color.white.opacity(0.09)
            : Color.white.opacity(0.65)
    }
    var innerRimStart: Color {
        isDark
            ? Color(red: 0.706, green: 0.776, blue: 0.878).opacity(0.40) // #B4C6E0@0.40
            : Color.white.opacity(0.90)
    }
    var innerRimEnd: Color {
        isDark
            ? Color.white.opacity(0.03)
            : Color(red: 0.086, green: 0.118, blue: 0.180).opacity(0.12)
    }
    var outerHairline: Color {
        isDark
            ? Color.black.opacity(0.60)
            : Color(red: 0.086, green: 0.118, blue: 0.180).opacity(0.10)
    }

    // Arc, pin & leader inks
    var neutralArcInk: Color {
        isDark
            ? Color(red: 0.780, green: 0.816, blue: 0.863) // #C7D0DC
            : Color(red: 0.227, green: 0.271, blue: 0.345) // #3A4558
    }
    var groundShadow: Color {
        isDark
            ? Color.black.opacity(0.45)
            : Color(red: 0.086, green: 0.118, blue: 0.180).opacity(0.16)
    }
    var idealArcStroke: Color {
        isDark
            ? Color.white.opacity(0.36)
            : Color(red: 0.086, green: 0.118, blue: 0.180).opacity(0.34)
    }
    var leaderStroke: Color {
        isDark
            ? Color.white.opacity(0.30)
            : Color(red: 0.086, green: 0.118, blue: 0.180).opacity(0.28)
    }
    var pinInk: Color {
        isDark
            ? Color(red: 0.914, green: 0.929, blue: 0.953) // #E9EDF3
            : Color(red: 0.086, green: 0.118, blue: 0.180) // #161E2E
    }
    var pinCollar: Color {
        isDark
            ? Color(red: 0.118, green: 0.129, blue: 0.149) // #1E2126
            : Color.white
    }

    // Callout badges
    var badgeFill: Color {
        isDark
            ? Color(red: 0.165, green: 0.180, blue: 0.208).opacity(0.94) // #2A2E35@0.94
            : Color.white.opacity(0.94)
    }
    var badgeStroke: Color {
        isDark
            ? Color.white.opacity(0.10)
            : Color(red: 0.086, green: 0.118, blue: 0.180).opacity(0.10)
    }
    var badgeShadow: Color {
        isDark
            ? Color.black.opacity(0.45)
            : Color(red: 0.086, green: 0.118, blue: 0.180).opacity(0.12)
    }
    var badgeCodeText: Color {
        isDark
            ? Color(red: 0.957, green: 0.965, blue: 0.980) // #F4F6FA
            : Color(red: 0.086, green: 0.118, blue: 0.180) // #161E2E
    }
    var badgeCityText: Color {
        isDark
            ? Color(red: 0.655, green: 0.686, blue: 0.745) // #A7AFBE
            : Color(red: 0.365, green: 0.408, blue: 0.482) // #5D687B
    }

    // Unified frosted glass HUD controls (top & bottom)
    var glassFill: Color {
        isDark
            ? Color(red: 0.153, green: 0.165, blue: 0.192).opacity(0.88) // #272A31@0.88
            : Color.white.opacity(0.86)
    }
    var glassFillHover: Color {
        isDark
            ? Color(red: 0.200, green: 0.212, blue: 0.235) // #33363C
            : Color(red: 0.945, green: 0.945, blue: 0.949) // #F1F1F2
    }
    var glassStroke: Color {
        isDark
            ? Color.white.opacity(0.10)
            : Color.black.opacity(0.08)
    }
    var glassDivider: Color {
        isDark
            ? Color.white.opacity(0.12)
            : Color.black.opacity(0.09)
    }
    var glassShadow: Color {
        isDark
            ? Color.black.opacity(0.35)
            : Color(red: 0.086, green: 0.118, blue: 0.180).opacity(0.08)
    }

    var textPrimary: Color { HimalayaColor.textPrimary(isDark) }
    var textSecondary: Color { HimalayaColor.textSecondary(isDark) }
    var textTertiary: Color { HimalayaColor.textTertiary(isDark) }
}

/// Full-width pure SwiftUI 3D Orthographic "Atlas Object" Vector Globe
/// (System-Adaptive Light & Dark, ConcentricCard-matched, Zero Canvas, Zero ScrollView, Zero `.repeatForever`, DisplayLink-Safe).
internal struct RouteGlobeView: View {
    let nodes: [RouteGlobeNode]
    let verdictHeadline: String
    let metricSummary: String?
    let tone: RouteGlobeTone
    let focusedHopNumber: Int?
    let isNarrow: Bool
    let isTracing: Bool
    let l10n: L10n
    let onSelectNode: @MainActor @Sendable (RouteGlobeNode) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.himalayaTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var cameraLon: Double = 140
    @State private var cameraLat: Double = 24
    @State private var zoomScale: Double = 1.0
    @State private var dragStartCamera: GlobeCamera? = nil
    @State private var gestureStartZoom: Double? = nil
    @State private var arcProgress: CGFloat = 1.0
    @State private var showIdealArc: Bool = false
    @State private var hasInitializedCamera: Bool = false
    @State private var measuredGlobeWidth: CGFloat = 800
    @State private var hoveredNodeID: String? = nil
    @State private var replayTask: Task<Void, Never>? = nil

    private var routeFingerprint: String {
        nodes.map { "\($0.id):\(Int(($0.coordinate.lon * 10).rounded())):\(Int(($0.coordinate.lat * 10).rounded()))" }
            .joined(separator: "|")
    }

    var body: some View {
        let isDark = (colorScheme == .dark)
        let increasedContrast = (colorSchemeContrast == .increased)
        let palette = GlobeAtlasPalette(isDark: isDark)
        let interactiveAccent = theme.accent
        let currentLon = cameraLon
        let currentLat = cameraLat
        let currentZoom = zoomScale
        let currentArcProgress = arcProgress
        let currentFocusedHop = focusedHopNumber
        let currentHoveredID = hoveredNodeID
        let containerShape = RoundedRectangle(cornerRadius: HimalayaRadius.cardOuter, style: .continuous)
        let globeHeight: CGFloat = isNarrow ? 276 : 388
        let segments = Self.buildSegments(from: nodes, overallTone: tone)
        // Hide redundant path strip when <= 2 nodes (both cities are already labeled on the globe & in the table directly below)
        let stripItems: [GlobePathStripItem] = nodes.count >= 3
            ? Self.buildAdaptiveStripItems(
                from: nodes,
                focusedHopNumber: currentFocusedHop,
                availableWidth: max(220, measuredGlobeWidth - 48)
            )
            : []
        let hasStrip = !stripItems.isEmpty
        let originCoord = nodes.first?.coordinate
        let destCoord = nodes.count >= 2 ? nodes.last?.coordinate : nil
        let dotColor = Self.resolvedToneColor(tone, isDark: isDark, neutralInk: palette.neutralArcInk)
        let showIdealControl = (tone == .detour) || showIdealArc

        let focusedNodeID: String? = currentFocusedHop.flatMap { hopNum in
            nodes.first(where: { $0.matches(hopNumber: hopNum) })?.id
        }
        let activeHighlightNodeID: String? = currentHoveredID ?? focusedNodeID
        let hoveredNode: RouteGlobeNode? = currentHoveredID.flatMap { id in
            nodes.first(where: { $0.id == id })
        }

        let selectHandler = onSelectNode
        let handleSelectNode: @MainActor @Sendable (RouteGlobeNode) -> Void = { selected in
            focusCamera(on: selected.coordinate)
            selectHandler(selected)
        }
        let handleHoverNode: @MainActor @Sendable (String, Bool) -> Void = { nodeID, hovering in
            if hovering {
                if hoveredNodeID != nodeID {
                    withAnimation(HimalayaMotion.fast(reduceMotion: reduceMotion)) {
                        hoveredNodeID = nodeID
                    }
                }
            } else if hoveredNodeID == nodeID {
                withAnimation(HimalayaMotion.fast(reduceMotion: reduceMotion)) {
                    hoveredNodeID = nil
                }
            }
        }

        ZStack {
            // 0. Native ConcentricCard-matched card surface
            containerShape
                .fill(palette.cardSurface)

            // Interactive 3D Orthographic "Atlas Object" Stage
            GeometryReader { proxy in
                let boundsSize = proxy.size
                let rect = CGRect(origin: .zero, size: boundsSize)
                let viewport = GlobeViewport.resolve(
                    in: rect,
                    hasPathStrip: hasStrip,
                    zoomScale: currentZoom
                )
                let radiusCG = CGFloat(viewport.radius)
                let centerPt = CGPoint(x: CGFloat(viewport.centerX), y: CGFloat(viewport.centerY))
                let contactShadowOpacity = max(0.0, min(1.0, (1.28 - currentZoom) / 0.22))
                let resolvedPins = Self.resolveProjectedPins(
                    nodes: nodes,
                    camera: GlobeCamera(lon: currentLon, lat: currentLat),
                    viewport: viewport,
                    boundsSize: boundsSize,
                    hasPathStrip: hasStrip,
                    focusedHopNumber: currentFocusedHop,
                    hoveredNodeID: currentHoveredID
                )
                let standardLeaders = resolvedPins.compactMap { pin -> GlobeLeaderLine? in
                    guard let line = pin.leaderLine, !line.isHighlighted else { return nil }
                    return line
                }
                let highlightedLeaders = resolvedPins.compactMap { pin -> GlobeLeaderLine? in
                    guard let line = pin.leaderLine, line.isHighlighted else { return nil }
                    return line
                }
                let isCompactTwoNodeCluster: Bool = {
                    guard resolvedPins.count == 2 else { return false }
                    let dx = resolvedPins[0].pinX - resolvedPins[1].pinX
                    let dy = resolvedPins[0].pinY - resolvedPins[1].pinY
                    return hypot(dx, dy) < 48
                }()

                ZStack {
                    // 1a. Soft radial studio backdrop glow behind the floating sphere (0 -> 1.6R)
                    Circle()
                        .fill(
                            RadialGradient(
                                colors: [
                                    palette.stageCenterGlow,
                                    palette.cardSurface.opacity(0.0)
                                ],
                                center: .center,
                                startRadius: 0,
                                endRadius: radiusCG * 1.6
                            )
                        )
                        .frame(width: radiusCG * 3.2, height: radiusCG * 3.2)
                        .position(centerPt)
                        .allowsHitTesting(false)

                    // 1b. Grounded studio contact shadow ellipse anchored cleanly under the sphere
                    if contactShadowOpacity > 0.01 {
                        Ellipse()
                            .fill(
                                RadialGradient(
                                    colors: [
                                        palette.contactShadowColor,
                                        Color.clear
                                    ],
                                    center: .center,
                                    startRadius: 0,
                                    endRadius: radiusCG * 0.75
                                )
                            )
                            .frame(width: radiusCG * 1.50, height: radiusCG * 0.20)
                            .position(x: centerPt.x, y: centerPt.y + radiusCG * 0.97)
                            .opacity(contactShadowOpacity)
                            .allowsHitTesting(false)
                    }

                    // 1c. Subtle paper-atlas atmospheric outer rim halo (0.98R -> 1.10R)
                    Circle()
                        .fill(
                            RadialGradient(
                                colors: [
                                    palette.atmosphereInner,
                                    palette.atmosphereMid,
                                    Color.clear
                                ],
                                center: .center,
                                startRadius: radiusCG * 0.96,
                                endRadius: radiusCG * 1.11
                            )
                        )
                        .frame(width: radiusCG * 2.24, height: radiusCG * 2.24)
                        .position(centerPt)
                        .allowsHitTesting(false)

                    // 2. Sculpted 3-stop ocean sphere with volumetric physical drop shadow
                    Circle()
                        .fill(
                            RadialGradient(
                                gradient: Gradient(stops: [
                                    .init(color: palette.oceanHighlight, location: 0.0),
                                    .init(color: palette.oceanMid, location: 0.60),
                                    .init(color: palette.oceanEdge, location: 1.0)
                                ]),
                                center: UnitPoint(x: 0.34, y: 0.28),
                                startRadius: 0,
                                endRadius: radiusCG * 1.15
                            )
                        )
                        .frame(width: radiusCG * 2, height: radiusCG * 2)
                        .shadow(
                            color: palette.sphereShadowPrimary,
                            radius: isDark ? 28 : 24,
                            x: 0,
                            y: isDark ? 14 : 12
                        )
                        .shadow(
                            color: palette.sphereShadowTight,
                            radius: 3,
                            x: 0,
                            y: 1
                        )
                        .position(centerPt)
                        .allowsHitTesting(false)

                    // 3. Spherical graticule wireframe (beneath landmasses, 0.5pt)
                    GlobeGraticuleShape(
                        cameraLon: currentLon,
                        cameraLat: currentLat,
                        zoomScale: currentZoom,
                        hasPathStrip: hasStrip,
                        equatorOnly: false
                    )
                    .stroke(palette.graticuleRegular, lineWidth: 0.5)
                    .allowsHitTesting(false)

                    // 3b. Slightly firmer equator reference line
                    GlobeGraticuleShape(
                        cameraLon: currentLon,
                        cameraLat: currentLat,
                        zoomScale: currentZoom,
                        hasPathStrip: hasStrip,
                        equatorOnly: true
                    )
                    .stroke(palette.graticuleEquator, lineWidth: 0.65)
                    .allowsHitTesting(false)

                    // 4. Sculpted paper-stone / graphite landmasses fill
                    GlobeContinentsFillShape(
                        cameraLon: currentLon,
                        cameraLat: currentLat,
                        zoomScale: currentZoom,
                        hasPathStrip: hasStrip
                    )
                    .fill(palette.landFill)
                    .allowsHitTesting(false)

                    // 5. Crisp precision coastline stroke (0.75pt round)
                    GlobeContinentsShape(
                        cameraLon: currentLon,
                        cameraLat: currentLat,
                        zoomScale: currentZoom,
                        hasPathStrip: hasStrip
                    )
                    .stroke(
                        palette.coastlineStroke,
                        style: StrokeStyle(lineWidth: 0.75, lineCap: .round, lineJoin: .round)
                    )
                    .allowsHitTesting(false)

                    // 6a. True spherical terminator curvature shading OVER both land and ocean
                    Circle()
                        .fill(
                            RadialGradient(
                                gradient: Gradient(stops: [
                                    .init(color: Color.clear, location: isDark ? 0.50 : 0.55),
                                    .init(color: palette.terminatorMid, location: isDark ? 0.88 : 0.86),
                                    .init(color: palette.terminatorEdge, location: 1.0)
                                ]),
                                center: UnitPoint(x: 0.36, y: 0.30),
                                startRadius: 0,
                                endRadius: radiusCG
                            )
                        )
                        .frame(width: radiusCG * 2, height: radiusCG * 2)
                        .position(centerPt)
                        .allowsHitTesting(false)

                    // 6b. Upper-left satin ceramic specular highlight (0 -> 0.55R)
                    Circle()
                        .fill(
                            RadialGradient(
                                colors: [
                                    palette.specularHighlight,
                                    Color.clear
                                ],
                                center: UnitPoint(x: 0.30, y: 0.24),
                                startRadius: 0,
                                endRadius: radiusCG * 0.55
                            )
                        )
                        .frame(width: radiusCG * 2, height: radiusCG * 2)
                        .position(centerPt)
                        .allowsHitTesting(false)

                    // 6c. Directional inner rim highlight + crisp 0.5pt outer contour hairline
                    Circle()
                        .strokeBorder(
                            LinearGradient(
                                colors: [
                                    palette.innerRimStart,
                                    palette.innerRimEnd
                                ],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            ),
                            lineWidth: 1.0
                        )
                        .overlay(
                            Circle()
                                .stroke(palette.outerHairline, lineWidth: 0.5)
                        )
                        .frame(width: radiusCG * 2, height: radiusCG * 2)
                        .position(centerPt)
                        .allowsHitTesting(false)

                    // 7. Optional ideal shortest great-circle reference arc (shown when detour / toggled)
                    if showIdealArc, let originCoord, let destCoord {
                        GlobeIdealArcShape(
                            from: originCoord,
                            to: destCoord,
                            cameraLon: currentLon,
                            cameraLat: currentLat,
                            zoomScale: currentZoom,
                            hasPathStrip: hasStrip
                        )
                        .stroke(
                            palette.idealArcStroke,
                            style: StrokeStyle(lineWidth: 1.25, lineCap: .round, dash: [3.5, 3.5])
                        )
                        .allowsHitTesting(false)
                    }

                    // 7b. Unified soft cluster aura when 2 nearby endpoints share a compact regional corridor
                    if isCompactTwoNodeCluster, let firstPin = resolvedPins.first, let secondPin = resolvedPins.last {
                        let midX = (firstPin.pinX + secondPin.pinX) * 0.5
                        let midY = (firstPin.pinY + secondPin.pinY) * 0.5
                        let span = hypot(secondPin.pinX - firstPin.pinX, secondPin.pinY - firstPin.pinY)
                        let angle = atan2(secondPin.pinY - firstPin.pinY, secondPin.pinX - firstPin.pinX)
                        Capsule(style: .circular)
                            .fill(dotColor.opacity(isDark ? 0.16 : 0.12))
                            .frame(width: max(28, span + 18), height: 18)
                            .rotationEffect(.radians(Double(angle)))
                            .position(x: midX, y: midY)
                            .allowsHitTesting(false)
                    }

                    // 8. 3D Dual-Layer Cartographic Flight Arcs (ground shadow + light white casing / dark halo + core + chevron)
                    ForEach(segments) { @Sendable seg in
                        let isHighlighted = activeHighlightNodeID != nil
                            && (seg.fromNodeID == activeHighlightNodeID || seg.toNodeID == activeHighlightNodeID)
                        let isDimmed = activeHighlightNodeID != nil && !isHighlighted
                        GlobeArcSegmentLayer(
                            segment: seg,
                            cameraLon: currentLon,
                            cameraLat: currentLat,
                            zoomScale: currentZoom,
                            hasPathStrip: hasStrip,
                            arcProgress: currentArcProgress,
                            isHighlighted: isHighlighted,
                            isDimmed: isDimmed,
                            isDark: isDark,
                            neutralInk: palette.neutralArcInk,
                            groundShadow: palette.groundShadow
                        )
                    }

                    // 8b. Single-shot replay leading spark head dot (empty when settled at progress == 1.0)
                    if !segments.isEmpty {
                        GlobeArcHeadDotShape(
                            segmentSamples: segments.map(\.samples),
                            cameraLon: currentLon,
                            cameraLat: currentLat,
                            zoomScale: currentZoom,
                            progress: Double(currentArcProgress),
                            hasPathStrip: hasStrip,
                            dotRadius: 6.5
                        )
                        .fill(dotColor.opacity(isDark ? 0.34 : 0.24))
                        .allowsHitTesting(false)

                        GlobeArcHeadDotShape(
                            segmentSamples: segments.map(\.samples),
                            cameraLon: currentLon,
                            cameraLat: currentLat,
                            zoomScale: currentZoom,
                            progress: Double(currentArcProgress),
                            hasPathStrip: hasStrip,
                            dotRadius: 3.0
                        )
                        .fill(isDark ? Color.white.opacity(0.95) : dotColor)
                        .allowsHitTesting(false)
                    }

                    // 9. Crisp leader lines connecting offset city pills to spherical nodes (0.75pt)
                    if !standardLeaders.isEmpty {
                        GlobePinLeaderLinesShape(lines: standardLeaders)
                            .stroke(
                                palette.leaderStroke,
                                style: StrokeStyle(lineWidth: 0.75, lineCap: .round)
                            )
                            .allowsHitTesting(false)
                    }

                    if !highlightedLeaders.isEmpty {
                        GlobePinLeaderLinesShape(lines: highlightedLeaders)
                            .stroke(
                                interactiveAccent.opacity(0.85),
                                style: StrokeStyle(lineWidth: 1.0, lineCap: .round)
                            )
                            .allowsHitTesting(false)
                    }

                    // 10. Front-facing shape-coded pins & collision-resolved Atlas callouts
                    ForEach(resolvedPins) { @Sendable pin in
                        GlobeProjectedNodePinView(
                            pin: pin,
                            palette: palette,
                            toneColor: dotColor,
                            interactiveAccent: interactiveAccent,
                            suppressDestinationHalo: isCompactTwoNodeCluster,
                            onSelect: handleSelectNode,
                            onHoverChanged: handleHoverNode
                        )
                    }
                }
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 2)
                        .onChanged { value in
                            let start = dragStartCamera ?? GlobeCamera(lon: cameraLon, lat: cameraLat)
                            if dragStartCamera == nil {
                                dragStartCamera = start
                            }
                            let degreesPerPt = 165.0 / max(160.0, viewport.radius * 2.0)
                            let nextLon = start.lon - Double(value.translation.width) * degreesPerPt
                            let nextLat = min(60.0, max(-60.0, start.lat + Double(value.translation.height) * degreesPerPt))
                            cameraLon = nextLon
                            cameraLat = nextLat
                        }
                        .onEnded { _ in
                            dragStartCamera = nil
                        }
                )
                .simultaneousGesture(
                    MagnificationGesture()
                        .onChanged { value in
                            let base = gestureStartZoom ?? zoomScale
                            if gestureStartZoom == nil {
                                gestureStartZoom = base
                            }
                            zoomScale = GlobeViewport.clampedZoom(base * Double(value))
                        }
                        .onEnded { _ in
                            gestureStartZoom = nil
                        }
                )
            }
            .clipped()

            // Minimalist Adaptive Frosted-Glass HUD Overlay
            VStack(spacing: 0) {
                HStack(alignment: .center, spacing: 8) {
                    // Top-left compact verdict capsule
                    HStack(spacing: 7) {
                        Circle()
                            .fill(dotColor)
                            .frame(width: 7.5, height: 7.5)

                        Text(verbatim: verdictHeadline)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(palette.textPrimary)
                            .lineLimit(1)
                            .truncationMode(.tail)

                        if !isNarrow, let metricSummary, !metricSummary.isEmpty {
                            Text(verbatim: metricSummary)
                                .font(.system(size: 11, weight: .medium, design: .monospaced))
                                .monospacedDigit()
                                .foregroundStyle(palette.textSecondary)
                                .lineLimit(1)
                        }
                    }
                    .padding(.horizontal, 11)
                    .frame(height: 28)
                    .background(palette.glassFill, in: Capsule(style: .circular))
                    .overlay(
                        Capsule(style: .circular)
                            .strokeBorder(palette.glassStroke, lineWidth: 1)
                    )
                    .shadow(
                        color: palette.glassShadow,
                        radius: isDark ? 10 : 8,
                        x: 0,
                        y: isDark ? 3 : 2
                    )

                    Spacer(minLength: 6)

                    // Top-right de-cluttered HUD controls: segmented [- | +], unified Reset+Replay, conditional Ideal Arc
                    HStack(spacing: 6) {
                        GlobeSegmentedZoomPill(
                            canZoomOut: currentZoom > GlobeViewport.minZoom + 0.01,
                            canZoomIn: currentZoom < GlobeViewport.maxZoom - 0.01,
                            zoomOutHelp: l10n.routeZoomOutHelp,
                            zoomInHelp: l10n.routeZoomInHelp,
                            palette: palette
                        ) { delta in
                            stepZoom(by: delta)
                        }

                        if showIdealControl {
                            GlobeOverlayControlButton(
                                title: isNarrow ? nil : l10n.globeIdealArcAction,
                                systemImage: "circle.dashed",
                                helpText: l10n.globeIdealArcHelp,
                                isActive: showIdealArc,
                                isDisabled: nodes.count < 2,
                                accent: interactiveAccent,
                                palette: palette
                            ) {
                                withAnimation(HimalayaMotion.fast(reduceMotion: reduceMotion)) {
                                    showIdealArc.toggle()
                                }
                            }
                        }

                        GlobeOverlayControlButton(
                            title: nil,
                            systemImage: "arrow.counterclockwise",
                            helpText: l10n.globeCenterHelp,
                            isActive: false,
                            isDisabled: false,
                            accent: interactiveAccent,
                            palette: palette
                        ) {
                            recenterCamera(animated: true)
                            if !segments.isEmpty && !isTracing {
                                triggerSingleShotReplay()
                            }
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.top, 10)

                // Hover Telemetry HUD Pill (single-line adaptive glass, zero layout shift)
                if let hoveredNode {
                    let telemetryText = Self.formattedTelemetrySummary(for: hoveredNode)
                    let pillDotColor = Self.resolvedNodeColor(
                        hoveredNode,
                        isFocused: true,
                        isDark: isDark,
                        accent: interactiveAccent,
                        neutralInk: palette.pinInk
                    )
                    HStack(spacing: 6) {
                        Circle()
                            .fill(pillDotColor)
                            .frame(width: 6, height: 6)
                        Text(verbatim: telemetryText)
                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(palette.textPrimary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    .padding(.horizontal, 11)
                    .frame(height: 24)
                    .background(palette.badgeFill, in: Capsule(style: .circular))
                    .overlay(
                        Capsule(style: .circular)
                            .strokeBorder(palette.glassStroke, lineWidth: 1)
                    )
                    .shadow(
                        color: palette.glassShadow,
                        radius: isDark ? 10 : 8,
                        x: 0,
                        y: isDark ? 3 : 2
                    )
                    .padding(.top, 6)
                    .padding(.horizontal, 16)
                    .transition(.opacity)
                    .allowsHitTesting(false)
                }

                Spacer(minLength: 0)

                // Bottom centered floating glass pill for 3+ city paths (Zero ScrollView, zero dark bottom smudge)
                if hasStrip {
                    HStack(spacing: 4) {
                        ForEach(stripItems) { @Sendable item in
                            GlobePathStripItemView(
                                item: item,
                                isFocused: item.node != nil
                                    && (item.node?.matches(hopNumber: currentFocusedHop) == true
                                        || (currentHoveredID != nil && item.node?.id == currentHoveredID)),
                                isDark: isDark,
                                accent: interactiveAccent,
                                palette: palette,
                                onSelect: handleSelectNode,
                                onHoverChanged: handleHoverNode
                            )
                        }
                    }
                    .padding(.horizontal, 8)
                    .frame(height: 30)
                    .background(palette.glassFill, in: Capsule(style: .circular))
                    .overlay(
                        Capsule(style: .circular)
                            .strokeBorder(palette.glassStroke, lineWidth: 1)
                    )
                    .shadow(
                        color: palette.glassShadow,
                        radius: isDark ? 10 : 8,
                        x: 0,
                        y: isDark ? 3 : 2
                    )
                    .padding(.horizontal, 12)
                    .padding(.bottom, 10)
                    .clipped()
                }
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: globeHeight)
        .clipShape(containerShape)
        .overlay(
            containerShape
                .strokeBorder(
                    HimalayaColor.borderSubtle(isDark, increasedContrast: increasedContrast),
                    lineWidth: 1
                )
        )
        .overlay(alignment: .top) {
            Rectangle()
                .fill(HimalayaColor.topSpecular(isDark))
                .frame(height: 1)
                .padding(.horizontal, HimalayaRadius.cardOuter)
                .allowsHitTesting(false)
        }
        .shadow(
            color: Color.black.opacity(isDark ? 0.24 : 0.045),
            radius: isDark ? 8 : 6,
            x: 0,
            y: isDark ? 3 : 2
        )
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.width
        } action: { width in
            guard width > 0, abs(measuredGlobeWidth - width) >= 1 else { return }
            measuredGlobeWidth = width
        }
        .onAppear {
            if !hasInitializedCamera {
                hasInitializedCamera = true
                showIdealArc = (tone == .detour)
                recenterCamera(animated: false)
                arcProgress = 1.0
            }
        }
        .onDisappear {
            replayTask?.cancel()
            replayTask = nil
        }
        .onChange(of: routeFingerprint) { _, _ in
            hoveredNodeID = nil
            showIdealArc = (tone == .detour)
            recenterCamera(animated: true)
            arcProgress = 1.0
        }
        .onChange(of: isTracing) { wasTracing, nowTracing in
            if wasTracing && !nowTracing && nodes.count >= 2 {
                triggerSingleShotReplay()
            }
        }
        .onChange(of: focusedHopNumber) { _, newHop in
            guard let newHop,
                  let target = nodes.first(where: { $0.matches(hopNumber: newHop) })
            else {
                return
            }
            focusCamera(on: target.coordinate)
        }
    }

    // MARK: - Camera, Zoom & Single-Shot Replay Controls

    private func recenterCamera(animated: Bool) {
        let coords = nodes.map(\.coordinate)
        let rawFocus = GlobeProjection.focusCamera(for: coords)
        // Subtle 7-degree southward tilt in northern latitudes so North America / Eurasia sits cleanly below the top HUD
        let framedLat = rawFocus.lat > 12 ? max(-55.0, rawFocus.lat - 7.0) : rawFocus.lat
        let framedCamera = GlobeCamera(lon: rawFocus.lon, lat: framedLat)
        // Always keep the full spherical silhouette intact by default (user manual zoom still reaches 2.4x)
        let rawAuto = GlobeProjection.autoFitZoom(for: coords)
        let gentleZoom = min(1.08, max(1.0, 1.0 + (rawAuto - 1.0) * 0.10))
        applyCamera(framedCamera, zoom: gentleZoom, animated: animated)
    }

    private func focusCamera(on coordinate: GlobeCoordinate) {
        let clampedLat = min(60.0, max(-60.0, coordinate.lat))
        applyCamera(GlobeCamera(lon: coordinate.lon, lat: clampedLat), zoom: nil, animated: true)
    }

    private func stepZoom(by delta: Double) {
        let next = GlobeViewport.clampedZoom(zoomScale + delta)
        withAnimation(HimalayaMotion.standard(reduceMotion: reduceMotion)) {
            zoomScale = next
        }
    }

    private func applyCamera(_ target: GlobeCamera, zoom: Double?, animated: Bool) {
        let deltaLon = GlobeProjection.normalizeLongitude(target.lon - cameraLon)
        let continuousLon = cameraLon + deltaLon
        let clampedLat = min(60.0, max(-60.0, target.lat))

        if animated {
            withAnimation(HimalayaMotion.standard(reduceMotion: reduceMotion)) {
                cameraLon = continuousLon
                cameraLat = clampedLat
                if let zoom {
                    zoomScale = GlobeViewport.clampedZoom(zoom)
                }
            }
        } else {
            cameraLon = GlobeProjection.normalizeLongitude(target.lon)
            cameraLat = clampedLat
            if let zoom {
                zoomScale = GlobeViewport.clampedZoom(zoom)
            }
        }
    }

    private func triggerSingleShotReplay() {
        replayTask?.cancel()
        replayTask = nil
        if reduceMotion {
            arcProgress = 1.0
            return
        }
        arcProgress = 0.0
        replayTask = Task { @MainActor in
            await Task.yield()
            guard !Task.isCancelled else { return }
            withAnimation(.easeInOut(duration: 0.84)) {
                arcProgress = 1.0
            }
        }
    }

    // MARK: - Deterministic 2D Pin & Leader-Line Callout Collision Resolution

    private nonisolated static func estimatedTextWidth(_ text: String, fontSize: CGFloat) -> CGFloat {
        var width: CGFloat = 0
        for scalar in text.unicodeScalars {
            if scalar.value >= 0x2E80 {
                width += fontSize * 1.04
            } else {
                width += fontSize * 0.62
            }
        }
        return width
    }

    private static func resolveProjectedPins(
        nodes: [RouteGlobeNode],
        camera: GlobeCamera,
        viewport: GlobeViewport,
        boundsSize: CGSize,
        hasPathStrip: Bool,
        focusedHopNumber: Int?,
        hoveredNodeID: String?
    ) -> [ResolvedGlobePin] {
        guard !nodes.isEmpty, boundsSize.width > 40, boundsSize.height > 40 else { return [] }

        struct RawPin {
            let index: Int
            let node: RouteGlobeNode
            let x: CGFloat
            let y: CGFloat
            let z: Double
            let isFocused: Bool
            let isHovered: Bool
            let priority: Int
        }

        var visible: [RawPin] = []
        visible.reserveCapacity(nodes.count)

        for (idx, node) in nodes.enumerated() {
            let projected = GlobeProjection.project(
                node.coordinate,
                camera: camera,
                centerX: viewport.centerX,
                centerY: viewport.centerY,
                radius: viewport.radius
            )
            guard projected.z >= -0.04 else { continue }
            // Keep pins within the visible clipped viewport with a small margin
            guard projected.x >= -16, projected.x <= Double(boundsSize.width) + 16,
                  projected.y >= -16, projected.y <= Double(boundsSize.height) + 16
            else {
                continue
            }

            let isHovered = (hoveredNodeID != nil && node.id == hoveredNodeID)
            let isFocused = node.matches(hopNumber: focusedHopNumber)
            let priority: Int
            if isHovered {
                priority = 0
            } else if isFocused {
                priority = 1
            } else if node.isDestination {
                priority = 2
            } else if node.isOrigin {
                priority = 3
            } else if node.isDetour {
                priority = 4
            } else {
                priority = 5
            }
            visible.append(
                RawPin(
                    index: idx,
                    node: node,
                    x: CGFloat(projected.x),
                    y: CGFloat(projected.y),
                    z: projected.z,
                    isFocused: isFocused,
                    isHovered: isHovered,
                    priority: priority
                )
            )
        }

        guard !visible.isEmpty else { return [] }

        let safeMinX: CGFloat = 12
        let safeMaxX: CGFloat = max(safeMinX + 50, boundsSize.width - 12)
        let safeMinY: CGFloat = 50
        let safeMaxY: CGFloat = max(safeMinY + 26, boundsSize.height - (hasPathStrip ? 52 : 14))
        let labelHeight: CGFloat = 21
        let margin: CGFloat = 4

        let prioritized = visible.sorted { a, b in
            if a.priority != b.priority { return a.priority < b.priority }
            return a.index < b.index
        }

        var placedRects: [CGRect] = []
        var labelPosByID: [String: CGPoint] = [:]
        var labelWidthByID: [String: CGFloat] = [:]

        // Special clean horizontal pair layout for compact 2-node regional corridors (e.g. LAX -> PHX < 48pt apart):
        // western badge on the left, eastern badge on the right on a shared horizontal baseline so the arc soars cleanly above.
        let handledAsCompactPair: Bool = {
            guard visible.count == 2 else { return false }
            let a = visible[0]
            let b = visible[1]
            guard hypot(a.x - b.x, a.y - b.y) < 48 else { return false }
            let west = (a.x <= b.x) ? a : b
            let east = (a.x <= b.x) ? b : a
            let westWidth = max(44.0, estimatedTextWidth(west.node.pinDisplayLabel, fontSize: 10.5) + 14.0)
            let eastWidth = max(44.0, estimatedTextWidth(east.node.pinDisplayLabel, fontSize: 10.5) + 14.0)
            let westHalfW = westWidth * 0.5
            let eastHalfW = eastWidth * 0.5
            let halfH = labelHeight * 0.5
            let sharedY = min(max(safeMinY + halfH, (west.y + east.y) * 0.5 + 2.0), safeMaxY - halfH)
            let westX = max(safeMinX + westHalfW, west.x - westHalfW - 22.0)
            let eastX = min(safeMaxX - eastHalfW, east.x + eastHalfW + 22.0)
            guard (westX + westHalfW + 8.0) < (eastX - eastHalfW) else { return false }

            labelPosByID[west.node.id] = CGPoint(x: westX, y: sharedY)
            labelWidthByID[west.node.id] = westWidth
            labelPosByID[east.node.id] = CGPoint(x: eastX, y: sharedY)
            labelWidthByID[east.node.id] = eastWidth
            return true
        }()

        if !handledAsCompactPair {
            for raw in prioritized {
                let text = raw.node.pinDisplayLabel
                let estWidth = max(44.0, estimatedTextWidth(text, fontSize: 10.5) + 14.0)
                let halfW = estWidth / 2.0
                let halfH = labelHeight / 2.0
                let sideDir: CGFloat = (raw.x < CGFloat(viewport.centerX)) ? -1.0 : 1.0
                let vertDir: CGFloat = (raw.y < CGFloat(viewport.centerY)) ? -1.0 : 1.0

                // 4-ring multi-angle search so nearby cities (e.g. LAX / SJC) stay 100% readable via crisp leader lines
                var candidates: [CGPoint] = [
                    // Ring 1: compact adjacent placements
                    CGPoint(x: raw.x, y: raw.y + vertDir * 22),
                    CGPoint(x: raw.x, y: raw.y - vertDir * 22),
                    CGPoint(x: raw.x + sideDir * (halfW + 14), y: raw.y),
                    CGPoint(x: raw.x - sideDir * (halfW + 14), y: raw.y),
                    CGPoint(x: raw.x + sideDir * (halfW * 0.65 + 14), y: raw.y + vertDir * 22),
                    CGPoint(x: raw.x + sideDir * (halfW * 0.65 + 14), y: raw.y - vertDir * 22),
                    CGPoint(x: raw.x - sideDir * (halfW * 0.65 + 14), y: raw.y + vertDir * 22),
                    CGPoint(x: raw.x - sideDir * (halfW * 0.65 + 14), y: raw.y - vertDir * 22)
                ]

                // Rings 2-4: radial leader-line callout offsets
                let radialDistances: [CGFloat] = [40, 60, 82]
                let angleDirs: [(CGFloat, CGFloat)] = [
                    (sideDir * 0.88, vertDir * 0.48),
                    (sideDir * 0.88, -vertDir * 0.48),
                    (0.0, vertDir),
                    (0.0, -vertDir),
                    (sideDir, 0.0),
                    (-sideDir * 0.88, vertDir * 0.48),
                    (-sideDir * 0.88, -vertDir * 0.48),
                    (-sideDir, 0.0)
                ]
                for dist in radialDistances {
                    for (dx, dy) in angleDirs {
                        let xPush = dx * (dist + halfW * 0.55)
                        let yPush = dy * (dist + halfH * 0.40)
                        candidates.append(CGPoint(x: raw.x + xPush, y: raw.y + yPush))
                    }
                }

                for candidate in candidates {
                    let cx = min(max(safeMinX + halfW, candidate.x), safeMaxX - halfW)
                    let cy = min(max(safeMinY + halfH, candidate.y), safeMaxY - halfH)
                    let rect = CGRect(
                        x: cx - halfW - margin,
                        y: cy - halfH - margin,
                        width: estWidth + margin * 2,
                        height: labelHeight + margin * 2
                    )

                    let overlapsPlacedLabel = placedRects.contains { $0.intersects(rect) }
                    if overlapsPlacedLabel { continue }

                    let coversAnyPinDot = visible.contains { other in
                        let dotBox = CGRect(x: other.x - 7, y: other.y - 7, width: 14, height: 14)
                        return rect.intersects(dotBox)
                    }
                    if coversAnyPinDot { continue }

                    placedRects.append(rect)
                    labelPosByID[raw.node.id] = CGPoint(x: cx, y: cy)
                    labelWidthByID[raw.node.id] = estWidth
                    break
                }
            }
        }

        // Preserve deterministic drawing order (focused/hovered pin drawn last so it sits cleanly on top)
        let ordered = visible.sorted { a, b in
            let aTop = a.isFocused || a.isHovered
            let bTop = b.isFocused || b.isHovered
            if aTop != bTop { return !aTop }
            return a.index < b.index
        }

        return ordered.map { raw in
            let labelPos = labelPosByID[raw.node.id]
            let leader: GlobeLeaderLine? = {
                guard let lp = labelPos else { return nil }
                let labelW = labelWidthByID[raw.node.id] ?? 60
                return Self.computeLeaderLine(
                    pin: CGPoint(x: raw.x, y: raw.y),
                    labelCenter: lp,
                    labelWidth: labelW,
                    labelHeight: labelHeight,
                    isHighlighted: raw.isFocused || raw.isHovered
                )
            }()
            return ResolvedGlobePin(
                id: raw.node.id,
                node: raw.node,
                pinX: raw.x,
                pinY: raw.y,
                depthZ: raw.z,
                isFocused: raw.isFocused,
                isHovered: raw.isHovered,
                labelPosition: labelPos,
                leaderLine: leader
            )
        }
    }

    private nonisolated static func computeLeaderLine(
        pin: CGPoint,
        labelCenter: CGPoint,
        labelWidth: CGFloat,
        labelHeight: CGFloat,
        isHighlighted: Bool
    ) -> GlobeLeaderLine? {
        let dx = labelCenter.x - pin.x
        let dy = labelCenter.y - pin.y
        let dist = hypot(dx, dy)
        guard dist > 14 else { return nil }

        let ux = dx / dist
        let uy = dy / dist
        let start = CGPoint(x: pin.x + ux * 6.0, y: pin.y + uy * 6.0)

        // Intersect ray from labelCenter back toward pin with the label capsule's bounding box
        let halfW = max(10, labelWidth * 0.5)
        let halfH = max(8, labelHeight * 0.5)
        let tx = abs(ux) > 1e-4 ? (halfW / abs(ux)) : 1e6
        let ty = abs(uy) > 1e-4 ? (halfH / abs(uy)) : 1e6
        let edgeOffset = min(tx, ty)
        let end = CGPoint(
            x: labelCenter.x - ux * edgeOffset,
            y: labelCenter.y - uy * edgeOffset
        )

        guard hypot(end.x - start.x, end.y - start.y) >= 3.5 else {
            return nil
        }
        return GlobeLeaderLine(start: start, end: end, isHighlighted: isHighlighted)
    }

    // MARK: - Pure Derivation Helpers

    private static func resolvedToneColor(
        _ tone: RouteGlobeTone,
        isDark: Bool,
        neutralInk: Color
    ) -> Color {
        switch tone {
        case .healthy: return HimalayaColor.statusGreen(isDark)
        case .detour: return HimalayaColor.statusRed(isDark)
        case .warning: return HimalayaColor.statusAmber(isDark)
        case .neutral: return neutralInk
        }
    }

    private static func resolvedNodeColor(
        _ node: RouteGlobeNode,
        isFocused: Bool,
        isDark: Bool,
        accent: Color,
        neutralInk: Color
    ) -> Color {
        if node.isDetour {
            return HimalayaColor.statusRed(isDark)
        }
        if isFocused {
            return accent
        }
        if node.isDestination {
            return HimalayaColor.statusGreen(isDark)
        }
        if node.isBottleneck {
            return HimalayaColor.statusAmber(isDark)
        }
        return neutralInk
    }

    private static func formattedTelemetrySummary(for node: RouteGlobeNode) -> String {
        var parts: [String] = [node.pinDisplayLabel]
        if let tag = node.carrierTag, !tag.isEmpty {
            parts.append(tag)
        } else if let org = node.asnOrg, !org.isEmpty {
            parts.append(org)
        }
        if let delta = node.deltaRttMs {
            parts.append("+\(max(0, Int(delta.rounded())))ms")
        } else if let rtt = node.rttMs {
            parts.append("\(max(0, Int(rtt.rounded())))ms")
        }
        if let km = node.distanceFromPrevKm, km >= 1 {
            parts.append("\(formatKilometers(km)) km")
        }
        return parts.joined(separator: " · ")
    }

    private static func formatKilometers(_ km: Double) -> String {
        let value = max(0, Int(km.rounded()))
        guard value >= 1_000 else { return "\(value)" }
        let thousands = value / 1_000
        let remainder = value % 1_000
        return String(format: "%d,%03d", thousands, remainder)
    }

    private static func buildSegments(
        from nodes: [RouteGlobeNode],
        overallTone: RouteGlobeTone
    ) -> [RouteGlobeSegment] {
        guard nodes.count >= 2 else { return [] }
        let total = nodes.count - 1
        var result: [RouteGlobeSegment] = []
        result.reserveCapacity(total)

        for idx in 0..<total {
            let from = nodes[idx]
            let to = nodes[idx + 1]
            let km = GlobeProjection.greatCircleDistanceKm(from: from.coordinate, to: to.coordinate)
            let omega = km / 6_371.0
            let angleScale = min(1.0, omega / 1.3)
            // Guarantee a visible >= 0.065R arch even on compact regional corridors (e.g. LAX -> PHX 574km)
            let adaptiveLift = (km >= 40 && angleScale > 0.01)
                ? max(0.16, min(1.05, 0.065 / angleScale))
                : 0.16
            let samples = GlobeProjection.slerpGreatCircle(
                from: from.coordinate,
                to: to.coordinate,
                steps: 40,
                liftFactor: adaptiveLift
            )
            let segTone: RouteGlobeSegmentTone = {
                if to.isDetour || from.isDetour {
                    return .detour
                }
                if to.isBottleneck {
                    return .bottleneck
                }
                if overallTone == .healthy {
                    return .healthy
                }
                if let tag = (to.carrierTag ?? from.carrierTag),
                   tag.contains("CN2") || tag.contains("9929") || tag.contains("CMIN2")
                {
                    return .healthy
                }
                return .accent
            }()
            result.append(
                RouteGlobeSegment(
                    id: "seg-\(idx)-\(from.id)-\(to.id)",
                    index: idx,
                    totalCount: total,
                    fromNodeID: from.id,
                    toNodeID: to.id,
                    samples: samples,
                    tone: segTone
                )
            )
        }
        return result
    }

    private enum StripDensityTier {
        case fullEdges
        case deltaOnlyEdges
        case nodesOnly
        case collapsedEndpoints
    }

    private static func buildAdaptiveStripItems(
        from nodes: [RouteGlobeNode],
        focusedHopNumber: Int?,
        availableWidth: CGFloat
    ) -> [GlobePathStripItem] {
        guard !nodes.isEmpty else { return [] }

        let fullItems = makeStripItems(from: nodes, tier: .fullEdges, focusedHopNumber: focusedHopNumber)
        if estimateStripWidth(fullItems) <= availableWidth {
            return fullItems
        }

        let deltaItems = makeStripItems(from: nodes, tier: .deltaOnlyEdges, focusedHopNumber: focusedHopNumber)
        if estimateStripWidth(deltaItems) <= availableWidth {
            return deltaItems
        }

        let nodesOnlyItems = makeStripItems(from: nodes, tier: .nodesOnly, focusedHopNumber: focusedHopNumber)
        if estimateStripWidth(nodesOnlyItems) <= availableWidth {
            return nodesOnlyItems
        }

        return makeStripItems(from: nodes, tier: .collapsedEndpoints, focusedHopNumber: focusedHopNumber)
    }

    private static func makeStripItems(
        from nodes: [RouteGlobeNode],
        tier: StripDensityTier,
        focusedHopNumber: Int?
    ) -> [GlobePathStripItem] {
        if tier == .collapsedEndpoints, nodes.count >= 3, let first = nodes.first, let last = nodes.last {
            let middleCount = nodes.count - 2
            let totalDelta: String? = {
                if let r0 = first.rttMs, let r1 = last.rttMs {
                    return "+\(max(0, Int((r1 - r0).rounded())))ms"
                }
                return nil
            }()
            let middleHasDetour = nodes.contains(where: \.isDetour)
            let focusedMid = focusedHopNumber.flatMap { hopNum in
                nodes.dropFirst().dropLast().first(where: { $0.matches(hopNumber: hopNum) })
            }
            if let focusedMid {
                return [
                    GlobePathStripItem(
                        id: "strip-col-origin",
                        node: first,
                        outgoingEdgeLabel: nil,
                        outgoingHasArrow: true,
                        outgoingIsDetour: false,
                        outgoingIsBottleneck: false,
                        outgoingIsPremium: false
                    ),
                    GlobePathStripItem(
                        id: "strip-col-focused",
                        node: focusedMid,
                        outgoingEdgeLabel: nil,
                        outgoingHasArrow: true,
                        outgoingIsDetour: focusedMid.isDetour,
                        outgoingIsBottleneck: focusedMid.isBottleneck,
                        outgoingIsPremium: false
                    ),
                    GlobePathStripItem(
                        id: "strip-col-dest",
                        node: last,
                        outgoingEdgeLabel: nil,
                        outgoingHasArrow: false,
                        outgoingIsDetour: false,
                        outgoingIsBottleneck: false,
                        outgoingIsPremium: false
                    )
                ]
            }
            return [
                GlobePathStripItem(
                    id: "strip-col-origin",
                    node: first,
                    outgoingEdgeLabel: nil,
                    outgoingHasArrow: true,
                    outgoingIsDetour: false,
                    outgoingIsBottleneck: false,
                    outgoingIsPremium: false
                ),
                GlobePathStripItem(
                    id: "strip-col-mid",
                    node: nil,
                    ellipsisText: totalDelta.map { "+\(middleCount) · \($0)" } ?? "+\(middleCount)",
                    outgoingEdgeLabel: nil,
                    outgoingHasArrow: true,
                    outgoingIsDetour: middleHasDetour,
                    outgoingIsBottleneck: false,
                    outgoingIsPremium: false
                ),
                GlobePathStripItem(
                    id: "strip-col-dest",
                    node: last,
                    outgoingEdgeLabel: nil,
                    outgoingHasArrow: false,
                    outgoingIsDetour: false,
                    outgoingIsBottleneck: false,
                    outgoingIsPremium: false
                )
            ]
        }

        var items: [GlobePathStripItem] = []
        items.reserveCapacity(nodes.count)

        for idx in 0..<nodes.count {
            let node = nodes[idx]
            let next = (idx + 1 < nodes.count) ? nodes[idx + 1] : nil
            let deltaStr: String? = {
                guard let next else { return nil }
                if let curRtt = node.rttMs, let nextRtt = next.rttMs {
                    return "+\(max(0, Int((nextRtt - curRtt).rounded())))ms"
                }
                if let delta = next.deltaRttMs {
                    return "+\(max(0, Int(delta.rounded())))ms"
                }
                return nil
            }()
            let edgeLabel: String? = {
                guard let next else { return nil }
                switch tier {
                case .fullEdges:
                    var parts: [String] = []
                    if let tag = next.carrierTag ?? node.carrierTag, !tag.isEmpty {
                        parts.append(tag)
                    }
                    if let deltaStr {
                        parts.append(deltaStr)
                    }
                    return parts.isEmpty ? nil : parts.joined(separator: " ")
                case .deltaOnlyEdges:
                    return deltaStr
                case .nodesOnly, .collapsedEndpoints:
                    return nil
                }
            }()
            let tag = next?.carrierTag ?? node.carrierTag ?? ""
            let isPremium = tag.contains("CN2") || tag.contains("9929") || tag.contains("CMIN2")

            items.append(
                GlobePathStripItem(
                    id: "strip-\(idx)-\(node.id)",
                    node: node,
                    outgoingEdgeLabel: edgeLabel,
                    outgoingHasArrow: next != nil,
                    outgoingIsDetour: (next?.isDetour == true) || node.isDetour,
                    outgoingIsBottleneck: next?.isBottleneck == true,
                    outgoingIsPremium: isPremium
                )
            )
        }
        return items
    }

    private static func estimateStripWidth(_ items: [GlobePathStripItem]) -> CGFloat {
        var total: CGFloat = 0
        for (idx, item) in items.enumerated() {
            if idx > 0 { total += 4 }
            if let node = item.node {
                total += estimatedTextWidth(node.label, fontSize: 11.5) + 22
            } else if let text = item.ellipsisText {
                total += estimatedTextWidth(text, fontSize: 10.5) + 14
            }
            if item.outgoingHasArrow {
                if let edge = item.outgoingEdgeLabel {
                    total += estimatedTextWidth(edge, fontSize: 10.5) + 36
                } else {
                    total += 18
                }
            }
        }
        return total
    }
}

// MARK: - Nonisolated 3D Vector Shapes (Zero Canvas, DisplayLink-Safe)

private struct GlobeGraticuleShape: Shape {
    var cameraLon: Double
    var cameraLat: Double
    var zoomScale: Double
    let hasPathStrip: Bool
    let equatorOnly: Bool

    nonisolated var animatableData: AnimatablePair<AnimatablePair<Double, Double>, Double> {
        get { AnimatablePair(AnimatablePair(cameraLon, cameraLat), zoomScale) }
        set {
            cameraLon = newValue.first.first
            cameraLat = newValue.first.second
            zoomScale = newValue.second
        }
    }

    nonisolated init(
        cameraLon: Double,
        cameraLat: Double,
        zoomScale: Double,
        hasPathStrip: Bool,
        equatorOnly: Bool
    ) {
        self.cameraLon = cameraLon
        self.cameraLat = cameraLat
        self.zoomScale = zoomScale
        self.hasPathStrip = hasPathStrip
        self.equatorOnly = equatorOnly
    }

    nonisolated func path(in rect: CGRect) -> Path {
        var path = Path()
        guard rect.width > 20, rect.height > 20 else { return path }

        let vp = GlobeViewport.resolve(in: rect, hasPathStrip: hasPathStrip, zoomScale: zoomScale)
        let camera = GlobeCamera(lon: cameraLon, lat: cameraLat)
        let jumpLimit = vp.radius * 0.55

        if !equatorOnly {
            for lonDeg in stride(from: -180.0, through: 150.0, by: 30.0) {
                var prev: CGPoint? = nil
                for latDeg in stride(from: -84.0, through: 84.0, by: 6.0) {
                    let pt = GlobeProjection.project(
                        lon: lonDeg,
                        lat: latDeg,
                        camera: camera,
                        centerX: vp.centerX,
                        centerY: vp.centerY,
                        radius: vp.radius
                    )
                    if pt.z >= 0 {
                        let cg = CGPoint(x: pt.x, y: pt.y)
                        if let p = prev, hypot(Double(cg.x - p.x), Double(cg.y - p.y)) < jumpLimit {
                            path.addLine(to: cg)
                        } else {
                            path.move(to: cg)
                        }
                        prev = cg
                    } else {
                        prev = nil
                    }
                }
            }
        }

        let latitudes: [Double] = equatorOnly ? [0.0] : [-60.0, -30.0, 30.0, 60.0]
        for latDeg in latitudes {
            var prev: CGPoint? = nil
            for lonDeg in stride(from: -180.0, through: 180.0, by: 5.0) {
                let pt = GlobeProjection.project(
                    lon: lonDeg,
                    lat: latDeg,
                    camera: camera,
                    centerX: vp.centerX,
                    centerY: vp.centerY,
                    radius: vp.radius
                )
                if pt.z >= 0 {
                    let cg = CGPoint(x: pt.x, y: pt.y)
                    if let p = prev, hypot(Double(cg.x - p.x), Double(cg.y - p.y)) < jumpLimit {
                        path.addLine(to: cg)
                    } else {
                        path.move(to: cg)
                    }
                    prev = cg
                } else {
                    prev = nil
                }
            }
        }

        return path
    }
}

private struct GlobeContinentsFillShape: Shape {
    var cameraLon: Double
    var cameraLat: Double
    var zoomScale: Double
    let hasPathStrip: Bool

    nonisolated var animatableData: AnimatablePair<AnimatablePair<Double, Double>, Double> {
        get { AnimatablePair(AnimatablePair(cameraLon, cameraLat), zoomScale) }
        set {
            cameraLon = newValue.first.first
            cameraLat = newValue.first.second
            zoomScale = newValue.second
        }
    }

    nonisolated init(
        cameraLon: Double,
        cameraLat: Double,
        zoomScale: Double,
        hasPathStrip: Bool
    ) {
        self.cameraLon = cameraLon
        self.cameraLat = cameraLat
        self.zoomScale = zoomScale
        self.hasPathStrip = hasPathStrip
    }

    nonisolated func path(in rect: CGRect) -> Path {
        var path = Path()
        guard rect.width > 20, rect.height > 20 else { return path }

        let vp = GlobeViewport.resolve(in: rect, hasPathStrip: hasPathStrip, zoomScale: zoomScale)
        let camera = GlobeCamera(lon: cameraLon, lat: cameraLat)

        for ring in GlobeProjection.worldCoastlines {
            guard ring.count >= 4 else { continue }
            let openRing: [GlobeCoordinate]
            if ring.first == ring.last {
                openRing = Array(ring.dropLast())
            } else {
                openRing = ring
            }
            guard openRing.count >= 3 else { continue }

            let projected = openRing.map { coord in
                GlobeProjection.project(coord, camera: camera, centerX: 0, centerY: 0, radius: 1.0)
            }

            guard let firstFrontIndex = projected.firstIndex(where: { $0.z >= 0 }) else {
                continue
            }

            let allFront = projected.allSatisfy { $0.z >= 0 }
            if allFront {
                for (i, pt) in projected.enumerated() {
                    let cg = CGPoint(x: vp.centerX + pt.x * vp.radius, y: vp.centerY + pt.y * vp.radius)
                    if i == 0 {
                        path.move(to: cg)
                    } else {
                        path.addLine(to: cg)
                    }
                }
                path.closeSubpath()
                continue
            }

            let n = projected.count
            var clipped: [CGPoint] = []
            clipped.reserveCapacity(n + 16)
            var exitAngle: Double? = nil

            for step in 0..<n {
                let a = projected[(firstFrontIndex + step) % n]
                let b = projected[(firstFrontIndex + step + 1) % n]

                if a.z >= 0 {
                    clipped.append(CGPoint(x: vp.centerX + a.x * vp.radius, y: vp.centerY + a.y * vp.radius))
                }

                if a.z >= 0 && b.z < 0 {
                    let cross = Self.horizonCrossingUnit(from: a, to: b)
                    clipped.append(CGPoint(x: vp.centerX + cross.x * vp.radius, y: vp.centerY + cross.y * vp.radius))
                    exitAngle = atan2(cross.y, cross.x)
                } else if a.z < 0 && b.z >= 0 {
                    let cross = Self.horizonCrossingUnit(from: a, to: b)
                    let enterAngle = atan2(cross.y, cross.x)
                    if let startAngle = exitAngle {
                        var diff = enterAngle - startAngle
                        while diff > .pi { diff -= 2 * .pi }
                        while diff < -.pi { diff += 2 * .pi }
                        let arcSteps = max(2, Int(ceil(abs(diff) / (6.0 * .pi / 180.0))))
                        if arcSteps > 1 {
                            for k in 1..<arcSteps {
                                let angle = startAngle + diff * (Double(k) / Double(arcSteps))
                                clipped.append(
                                    CGPoint(
                                        x: vp.centerX + cos(angle) * vp.radius,
                                        y: vp.centerY + sin(angle) * vp.radius
                                    )
                                )
                            }
                        }
                        exitAngle = nil
                    }
                    clipped.append(CGPoint(x: vp.centerX + cross.x * vp.radius, y: vp.centerY + cross.y * vp.radius))
                }
            }

            guard clipped.count >= 3 else { continue }
            path.move(to: clipped[0])
            for idx in 1..<clipped.count {
                path.addLine(to: clipped[idx])
            }
            path.closeSubpath()
        }

        return path
    }

    private nonisolated static func horizonCrossingUnit(
        from a: GlobeProjectedPoint,
        to b: GlobeProjectedPoint
    ) -> (x: Double, y: Double) {
        let denom = a.z - b.z
        let t = abs(denom) > 1e-9 ? min(1.0, max(0.0, a.z / denom)) : 0.5
        let ix = a.x + (b.x - a.x) * t
        let iy = a.y + (b.y - a.y) * t
        let len = hypot(ix, iy)
        guard len > 1e-9 else { return (1.0, 0.0) }
        return (ix / len, iy / len)
    }
}

private struct GlobeContinentsShape: Shape {
    var cameraLon: Double
    var cameraLat: Double
    var zoomScale: Double
    let hasPathStrip: Bool

    nonisolated var animatableData: AnimatablePair<AnimatablePair<Double, Double>, Double> {
        get { AnimatablePair(AnimatablePair(cameraLon, cameraLat), zoomScale) }
        set {
            cameraLon = newValue.first.first
            cameraLat = newValue.first.second
            zoomScale = newValue.second
        }
    }

    nonisolated init(
        cameraLon: Double,
        cameraLat: Double,
        zoomScale: Double,
        hasPathStrip: Bool
    ) {
        self.cameraLon = cameraLon
        self.cameraLat = cameraLat
        self.zoomScale = zoomScale
        self.hasPathStrip = hasPathStrip
    }

    nonisolated func path(in rect: CGRect) -> Path {
        var path = Path()
        guard rect.width > 20, rect.height > 20 else { return path }

        let vp = GlobeViewport.resolve(in: rect, hasPathStrip: hasPathStrip, zoomScale: zoomScale)
        let camera = GlobeCamera(lon: cameraLon, lat: cameraLat)

        for ring in GlobeProjection.worldCoastlines {
            guard ring.count >= 2 else { continue }
            let projected = ring.map { coord in
                GlobeProjection.project(coord, camera: camera, centerX: 0, centerY: 0, radius: 1.0)
            }

            var isDrawing = false
            for i in 0..<(projected.count - 1) {
                let a = projected[i]
                let b = projected[i + 1]

                if a.z >= 0 && b.z >= 0 {
                    let pa = CGPoint(x: vp.centerX + a.x * vp.radius, y: vp.centerY + a.y * vp.radius)
                    let pb = CGPoint(x: vp.centerX + b.x * vp.radius, y: vp.centerY + b.y * vp.radius)
                    if !isDrawing {
                        path.move(to: pa)
                        isDrawing = true
                    }
                    path.addLine(to: pb)
                } else if a.z >= 0 && b.z < 0 {
                    let pa = CGPoint(x: vp.centerX + a.x * vp.radius, y: vp.centerY + a.y * vp.radius)
                    let cross = Self.horizonCrossingUnit(from: a, to: b)
                    let pc = CGPoint(x: vp.centerX + cross.x * vp.radius, y: vp.centerY + cross.y * vp.radius)
                    if !isDrawing {
                        path.move(to: pa)
                    }
                    path.addLine(to: pc)
                    isDrawing = false
                } else if a.z < 0 && b.z >= 0 {
                    let cross = Self.horizonCrossingUnit(from: a, to: b)
                    let pc = CGPoint(x: vp.centerX + cross.x * vp.radius, y: vp.centerY + cross.y * vp.radius)
                    let pb = CGPoint(x: vp.centerX + b.x * vp.radius, y: vp.centerY + b.y * vp.radius)
                    path.move(to: pc)
                    path.addLine(to: pb)
                    isDrawing = true
                } else {
                    isDrawing = false
                }
            }
        }

        return path
    }

    private nonisolated static func horizonCrossingUnit(
        from a: GlobeProjectedPoint,
        to b: GlobeProjectedPoint
    ) -> (x: Double, y: Double) {
        let denom = a.z - b.z
        let t = abs(denom) > 1e-9 ? min(1.0, max(0.0, a.z / denom)) : 0.5
        let ix = a.x + (b.x - a.x) * t
        let iy = a.y + (b.y - a.y) * t
        let len = hypot(ix, iy)
        guard len > 1e-9 else { return (1.0, 0.0) }
        return (ix / len, iy / len)
    }
}

private struct GlobeIdealArcShape: Shape {
    let from: GlobeCoordinate
    let to: GlobeCoordinate
    var cameraLon: Double
    var cameraLat: Double
    var zoomScale: Double
    let hasPathStrip: Bool

    nonisolated var animatableData: AnimatablePair<AnimatablePair<Double, Double>, Double> {
        get { AnimatablePair(AnimatablePair(cameraLon, cameraLat), zoomScale) }
        set {
            cameraLon = newValue.first.first
            cameraLat = newValue.first.second
            zoomScale = newValue.second
        }
    }

    nonisolated init(
        from: GlobeCoordinate,
        to: GlobeCoordinate,
        cameraLon: Double,
        cameraLat: Double,
        zoomScale: Double,
        hasPathStrip: Bool
    ) {
        self.from = from
        self.to = to
        self.cameraLon = cameraLon
        self.cameraLat = cameraLat
        self.zoomScale = zoomScale
        self.hasPathStrip = hasPathStrip
    }

    nonisolated func path(in rect: CGRect) -> Path {
        var path = Path()
        guard rect.width > 20, rect.height > 20 else { return path }

        let vp = GlobeViewport.resolve(in: rect, hasPathStrip: hasPathStrip, zoomScale: zoomScale)
        let camera = GlobeCamera(lon: cameraLon, lat: cameraLat)
        let samples = GlobeProjection.slerpGreatCircle(from: from, to: to, steps: 48, liftFactor: 0.08)

        var inRun = false
        for sample in samples {
            let unit = GlobeProjection.project(
                lon: sample.lon,
                lat: sample.lat,
                camera: camera,
                centerX: 0,
                centerY: 0,
                radius: 1.0,
                altitude: sample.altitude
            )
            let radialSq = unit.x * unit.x + unit.y * unit.y
            let isOccluded = (unit.z < -0.02) && (radialSq < 0.995)
            guard !isOccluded else {
                inRun = false
                continue
            }
            let cg = CGPoint(x: vp.centerX + unit.x * vp.radius, y: vp.centerY + unit.y * vp.radius)
            if !inRun {
                path.move(to: cg)
                inRun = true
            } else {
                path.addLine(to: cg)
            }
        }
        return path
    }
}

/// Surface-projected ground shadow track (`altitude = 1.0`) beneath each elevated 3D flight arc.
private struct GlobeGroundTrackShape: Shape {
    let samples: [GlobeArcSample]
    var cameraLon: Double
    var cameraLat: Double
    var zoomScale: Double
    let hasPathStrip: Bool

    nonisolated var animatableData: AnimatablePair<AnimatablePair<Double, Double>, Double> {
        get { AnimatablePair(AnimatablePair(cameraLon, cameraLat), zoomScale) }
        set {
            cameraLon = newValue.first.first
            cameraLat = newValue.first.second
            zoomScale = newValue.second
        }
    }

    nonisolated init(
        samples: [GlobeArcSample],
        cameraLon: Double,
        cameraLat: Double,
        zoomScale: Double,
        hasPathStrip: Bool
    ) {
        self.samples = samples
        self.cameraLon = cameraLon
        self.cameraLat = cameraLat
        self.zoomScale = zoomScale
        self.hasPathStrip = hasPathStrip
    }

    nonisolated func path(in rect: CGRect) -> Path {
        var path = Path()
        guard samples.count >= 2, rect.width > 20, rect.height > 20 else { return path }

        let vp = GlobeViewport.resolve(in: rect, hasPathStrip: hasPathStrip, zoomScale: zoomScale)
        let camera = GlobeCamera(lon: cameraLon, lat: cameraLat)

        var inRun = false
        for sample in samples {
            let unit = GlobeProjection.project(
                lon: sample.lon,
                lat: sample.lat,
                camera: camera,
                centerX: 0,
                centerY: 0,
                radius: 1.0,
                altitude: 1.0
            )
            guard unit.z >= -0.01 else {
                inRun = false
                continue
            }
            let cg = CGPoint(x: vp.centerX + unit.x * vp.radius, y: vp.centerY + unit.y * vp.radius)
            if !inRun {
                path.move(to: cg)
                inRun = true
            } else {
                path.addLine(to: cg)
            }
        }
        return path
    }
}

private struct GlobeArcSegmentShape: Shape {
    let samples: [GlobeArcSample]
    var cameraLon: Double
    var cameraLat: Double
    var zoomScale: Double
    let hasPathStrip: Bool
    let frontHemisphere: Bool

    nonisolated var animatableData: AnimatablePair<AnimatablePair<Double, Double>, Double> {
        get { AnimatablePair(AnimatablePair(cameraLon, cameraLat), zoomScale) }
        set {
            cameraLon = newValue.first.first
            cameraLat = newValue.first.second
            zoomScale = newValue.second
        }
    }

    nonisolated init(
        samples: [GlobeArcSample],
        cameraLon: Double,
        cameraLat: Double,
        zoomScale: Double,
        hasPathStrip: Bool,
        frontHemisphere: Bool
    ) {
        self.samples = samples
        self.cameraLon = cameraLon
        self.cameraLat = cameraLat
        self.zoomScale = zoomScale
        self.hasPathStrip = hasPathStrip
        self.frontHemisphere = frontHemisphere
    }

    nonisolated func path(in rect: CGRect) -> Path {
        var path = Path()
        guard samples.count >= 2, rect.width > 20, rect.height > 20 else { return path }

        let vp = GlobeViewport.resolve(in: rect, hasPathStrip: hasPathStrip, zoomScale: zoomScale)
        let camera = GlobeCamera(lon: cameraLon, lat: cameraLat)

        var inRun = false
        for sample in samples {
            let unit = GlobeProjection.project(
                lon: sample.lon,
                lat: sample.lat,
                camera: camera,
                centerX: 0,
                centerY: 0,
                radius: 1.0,
                altitude: sample.altitude
            )
            let radialSq = unit.x * unit.x + unit.y * unit.y
            let isOccluded = (unit.z < -0.02) && (radialSq < 0.995)
            let shouldInclude = frontHemisphere ? !isOccluded : isOccluded

            guard shouldInclude else {
                inRun = false
                continue
            }
            let cg = CGPoint(x: vp.centerX + unit.x * vp.radius, y: vp.centerY + unit.y * vp.radius)
            if !inRun {
                path.move(to: cg)
                inRun = true
            } else {
                path.addLine(to: cg)
            }
        }
        return path
    }
}

/// Pure nonisolated directional chevron placed at the midpoint of an elevated 3D flight arc.
private struct GlobeArcChevronShape: Shape {
    let samples: [GlobeArcSample]
    var cameraLon: Double
    var cameraLat: Double
    var zoomScale: Double
    var localTrim: Double
    let hasPathStrip: Bool
    let wingLength: CGFloat

    nonisolated var animatableData: AnimatablePair<AnimatablePair<Double, Double>, AnimatablePair<Double, Double>> {
        get {
            AnimatablePair(
                AnimatablePair(cameraLon, cameraLat),
                AnimatablePair(zoomScale, localTrim)
            )
        }
        set {
            cameraLon = newValue.first.first
            cameraLat = newValue.first.second
            zoomScale = newValue.second.first
            localTrim = newValue.second.second
        }
    }

    nonisolated init(
        samples: [GlobeArcSample],
        cameraLon: Double,
        cameraLat: Double,
        zoomScale: Double,
        localTrim: Double,
        hasPathStrip: Bool,
        wingLength: CGFloat
    ) {
        self.samples = samples
        self.cameraLon = cameraLon
        self.cameraLat = cameraLat
        self.zoomScale = zoomScale
        self.localTrim = localTrim
        self.hasPathStrip = hasPathStrip
        self.wingLength = wingLength
    }

    nonisolated func path(in rect: CGRect) -> Path {
        var path = Path()
        guard localTrim >= 0.52, samples.count >= 4, rect.width > 20, rect.height > 20 else {
            return path
        }

        let vp = GlobeViewport.resolve(in: rect, hasPathStrip: hasPathStrip, zoomScale: zoomScale)
        let camera = GlobeCamera(lon: cameraLon, lat: cameraLat)

        // Ensure projected segment chord is long enough to host a crisp chevron without crowding
        if let first = samples.first, let last = samples.last {
            let p0 = GlobeProjection.project(
                lon: first.lon,
                lat: first.lat,
                camera: camera,
                centerX: vp.centerX,
                centerY: vp.centerY,
                radius: vp.radius,
                altitude: first.altitude
            )
            let p1 = GlobeProjection.project(
                lon: last.lon,
                lat: last.lat,
                camera: camera,
                centerX: vp.centerX,
                centerY: vp.centerY,
                radius: vp.radius,
                altitude: last.altitude
            )
            guard hypot(p1.x - p0.x, p1.y - p0.y) >= 24 else {
                return path
            }
        }

        let midIdx = samples.count / 2
        let prevIdx = max(0, midIdx - 1)
        let nextIdx = min(samples.count - 1, midIdx + 1)

        let midSample = samples[midIdx]
        let midUnit = GlobeProjection.project(
            lon: midSample.lon,
            lat: midSample.lat,
            camera: camera,
            centerX: 0,
            centerY: 0,
            radius: 1.0,
            altitude: midSample.altitude
        )
        let radialSq = midUnit.x * midUnit.x + midUnit.y * midUnit.y
        let isOccluded = (midUnit.z < -0.02) && (radialSq < 0.995)
        guard !isOccluded else { return path }

        let prevSample = samples[prevIdx]
        let nextSample = samples[nextIdx]
        let pPrev = GlobeProjection.project(
            lon: prevSample.lon,
            lat: prevSample.lat,
            camera: camera,
            centerX: vp.centerX,
            centerY: vp.centerY,
            radius: vp.radius,
            altitude: prevSample.altitude
        )
        let pNext = GlobeProjection.project(
            lon: nextSample.lon,
            lat: nextSample.lat,
            camera: camera,
            centerX: vp.centerX,
            centerY: vp.centerY,
            radius: vp.radius,
            altitude: nextSample.altitude
        )

        let tx = pNext.x - pPrev.x
        let ty = pNext.y - pPrev.y
        let tLen = hypot(tx, ty)
        guard tLen > 1.0 else { return path }

        let ux = CGFloat(tx / tLen)
        let uy = CGFloat(ty / tLen)
        let nx = -uy
        let ny = ux

        let tip = CGPoint(
            x: CGFloat(vp.centerX + midUnit.x * vp.radius) + ux * (wingLength * 0.45),
            y: CGFloat(vp.centerY + midUnit.y * vp.radius) + uy * (wingLength * 0.45)
        )
        let backX = tip.x - ux * wingLength
        let backY = tip.y - uy * wingLength
        let spread = wingLength * 0.62

        let leftWing = CGPoint(x: backX + nx * spread, y: backY + ny * spread)
        let rightWing = CGPoint(x: backX - nx * spread, y: backY - ny * spread)

        path.move(to: leftWing)
        path.addLine(to: tip)
        path.addLine(to: rightWing)
        return path
    }
}

/// Single-shot advancing leading spark dot during replay (`0.005 < progress < 0.995`, empty when settled).
private struct GlobeArcHeadDotShape: Shape {
    let segmentSamples: [[GlobeArcSample]]
    var cameraLon: Double
    var cameraLat: Double
    var zoomScale: Double
    var progress: Double
    let hasPathStrip: Bool
    let dotRadius: CGFloat

    nonisolated var animatableData: AnimatablePair<AnimatablePair<Double, Double>, AnimatablePair<Double, Double>> {
        get {
            AnimatablePair(
                AnimatablePair(cameraLon, cameraLat),
                AnimatablePair(zoomScale, progress)
            )
        }
        set {
            cameraLon = newValue.first.first
            cameraLat = newValue.first.second
            zoomScale = newValue.second.first
            progress = newValue.second.second
        }
    }

    nonisolated init(
        segmentSamples: [[GlobeArcSample]],
        cameraLon: Double,
        cameraLat: Double,
        zoomScale: Double,
        progress: Double,
        hasPathStrip: Bool,
        dotRadius: CGFloat
    ) {
        self.segmentSamples = segmentSamples
        self.cameraLon = cameraLon
        self.cameraLat = cameraLat
        self.zoomScale = zoomScale
        self.progress = progress
        self.hasPathStrip = hasPathStrip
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

        let s0 = samples[i0]
        let s1 = samples[i1]
        let vp = GlobeViewport.resolve(in: rect, hasPathStrip: hasPathStrip, zoomScale: zoomScale)
        let camera = GlobeCamera(lon: cameraLon, lat: cameraLat)

        let p0 = GlobeProjection.project(
            lon: s0.lon,
            lat: s0.lat,
            camera: camera,
            centerX: 0,
            centerY: 0,
            radius: 1.0,
            altitude: s0.altitude
        )
        let p1 = GlobeProjection.project(
            lon: s1.lon,
            lat: s1.lat,
            camera: camera,
            centerX: 0,
            centerY: 0,
            radius: 1.0,
            altitude: s1.altitude
        )

        let ux = p0.x + (p1.x - p0.x) * frac
        let uy = p0.y + (p1.y - p0.y) * frac
        let uz = p0.z + (p1.z - p0.z) * frac
        let isOccluded = (uz < -0.02) && ((ux * ux + uy * uy) < 0.995)
        guard !isOccluded else { return path }

        let cx = CGFloat(vp.centerX + ux * vp.radius)
        let cy = CGFloat(vp.centerY + uy * vp.radius)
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

/// Pure nonisolated shape rendering thin vector leader lines between pins and offset city callouts.
private struct GlobePinLeaderLinesShape: Shape {
    let lines: [GlobeLeaderLine]

    nonisolated init(lines: [GlobeLeaderLine]) {
        self.lines = lines
    }

    nonisolated func path(in rect: CGRect) -> Path {
        var path = Path()
        for line in lines {
            path.move(to: line.start)
            path.addLine(to: line.end)
        }
        return path
    }
}

// MARK: - DisplayLink-Safe ForEach Child Views (All `nonisolated init`)

private struct GlobeArcSegmentLayer: View {
    let segment: RouteGlobeSegment
    let cameraLon: Double
    let cameraLat: Double
    let zoomScale: Double
    let hasPathStrip: Bool
    let arcProgress: CGFloat
    let isHighlighted: Bool
    let isDimmed: Bool
    let isDark: Bool
    let neutralInk: Color
    let groundShadow: Color

    nonisolated init(
        segment: RouteGlobeSegment,
        cameraLon: Double,
        cameraLat: Double,
        zoomScale: Double,
        hasPathStrip: Bool,
        arcProgress: CGFloat,
        isHighlighted: Bool,
        isDimmed: Bool,
        isDark: Bool,
        neutralInk: Color,
        groundShadow: Color
    ) {
        self.segment = segment
        self.cameraLon = cameraLon
        self.cameraLat = cameraLat
        self.zoomScale = zoomScale
        self.hasPathStrip = hasPathStrip
        self.arcProgress = arcProgress
        self.isHighlighted = isHighlighted
        self.isDimmed = isDimmed
        self.isDark = isDark
        self.neutralInk = neutralInk
        self.groundShadow = groundShadow
    }

    var body: some View {
        let total = max(1, segment.totalCount)
        let startFrac = CGFloat(segment.index) / CGFloat(total)
        let endFrac = CGFloat(segment.index + 1) / CGFloat(total)
        let localTrim = max(0, min(1, (arcProgress - startFrac) / max(0.0001, endFrac - startFrac)))
        // Strictly unified semantic color matching the hop waterfall table below
        let strokeColor: Color = switch segment.tone {
        case .healthy: HimalayaColor.statusGreen(isDark)
        case .detour: HimalayaColor.statusRed(isDark)
        case .bottleneck: HimalayaColor.statusAmber(isDark)
        case .accent: neutralInk
        }

        ZStack {
            // Back-hemisphere faint dashed wrap arc
            GlobeArcSegmentShape(
                samples: segment.samples,
                cameraLon: cameraLon,
                cameraLat: cameraLat,
                zoomScale: zoomScale,
                hasPathStrip: hasPathStrip,
                frontHemisphere: false
            )
            .trim(from: 0, to: localTrim)
            .stroke(
                strokeColor.opacity(isDimmed ? 0.09 : (isDark ? 0.22 : 0.28)),
                style: StrokeStyle(lineWidth: 1.0, lineCap: .round, dash: [2, 3])
            )

            // Surface ground-track shadow (altitude = 1.0) anchoring the elevated flight arc in 3D space
            GlobeGroundTrackShape(
                samples: segment.samples,
                cameraLon: cameraLon,
                cameraLat: cameraLat,
                zoomScale: zoomScale,
                hasPathStrip: hasPathStrip
            )
            .trim(from: 0, to: localTrim)
            .stroke(
                groundShadow.opacity(isDimmed ? 0.35 : 1.0),
                style: StrokeStyle(
                    lineWidth: isDark ? (isHighlighted ? 2.4 : 1.8) : (isHighlighted ? 2.2 : 1.6),
                    lineCap: .round,
                    lineJoin: .round
                )
            )

            // Light Mode: clean white cartographic casing (zero muddy glow); Dark Mode: subtle luminous outer halo
            GlobeArcSegmentShape(
                samples: segment.samples,
                cameraLon: cameraLon,
                cameraLat: cameraLat,
                zoomScale: zoomScale,
                hasPathStrip: hasPathStrip,
                frontHemisphere: true
            )
            .trim(from: 0, to: localTrim)
            .stroke(
                isDark
                    ? strokeColor.opacity(isHighlighted ? 0.36 : (isDimmed ? 0.06 : 0.22))
                    : Color.white.opacity(isDimmed ? 0.45 : 0.95),
                style: StrokeStyle(
                    lineWidth: isDark ? (isHighlighted ? 7.2 : 6.0) : (isHighlighted ? 5.8 : 5.0),
                    lineCap: .round,
                    lineJoin: .round
                )
            )

            // Elevated crisp semantic core arc
            GlobeArcSegmentShape(
                samples: segment.samples,
                cameraLon: cameraLon,
                cameraLat: cameraLat,
                zoomScale: zoomScale,
                hasPathStrip: hasPathStrip,
                frontHemisphere: true
            )
            .trim(from: 0, to: localTrim)
            .stroke(
                strokeColor.opacity(isDimmed ? 0.30 : 1.0),
                style: StrokeStyle(
                    lineWidth: isDark ? (isHighlighted ? 2.8 : 2.2) : (isHighlighted ? 3.0 : 2.4),
                    lineCap: .round,
                    lineJoin: .round
                )
            )

            // Dark-mode subtle bright core filament (omitted in Light Mode for print-grade crispness)
            if isDark {
                GlobeArcSegmentShape(
                    samples: segment.samples,
                    cameraLon: cameraLon,
                    cameraLat: cameraLat,
                    zoomScale: zoomScale,
                    hasPathStrip: hasPathStrip,
                    frontHemisphere: true
                )
                .trim(from: 0, to: localTrim)
                .stroke(
                    Color.white.opacity(isHighlighted ? 0.42 : (isDimmed ? 0.06 : 0.28)),
                    style: StrokeStyle(lineWidth: 0.8, lineCap: .round, lineJoin: .round)
                )
            }

            // Midpoint directional chevron: Light Mode uses white casing + semantic ink; Dark Mode uses crisp white
            if !isDark {
                GlobeArcChevronShape(
                    samples: segment.samples,
                    cameraLon: cameraLon,
                    cameraLat: cameraLat,
                    zoomScale: zoomScale,
                    localTrim: Double(localTrim),
                    hasPathStrip: hasPathStrip,
                    wingLength: isHighlighted ? 6.2 : 5.2
                )
                .stroke(
                    Color.white.opacity(isDimmed ? 0.35 : 0.95),
                    style: StrokeStyle(lineWidth: 3.6, lineCap: .round, lineJoin: .round)
                )
            }

            GlobeArcChevronShape(
                samples: segment.samples,
                cameraLon: cameraLon,
                cameraLat: cameraLat,
                zoomScale: zoomScale,
                localTrim: Double(localTrim),
                hasPathStrip: hasPathStrip,
                wingLength: isHighlighted ? 6.2 : 5.2
            )
            .stroke(
                isDark
                    ? Color.white.opacity(isDimmed ? 0.24 : 0.92)
                    : strokeColor.opacity(isDimmed ? 0.30 : 1.0),
                style: StrokeStyle(
                    lineWidth: isDark ? (isHighlighted ? 1.8 : 1.5) : (isHighlighted ? 1.9 : 1.6),
                    lineCap: .round,
                    lineJoin: .round
                )
            )
        }
        .allowsHitTesting(false)
    }
}

private struct GlobeProjectedNodePinView: View {
    let pin: ResolvedGlobePin
    let palette: GlobeAtlasPalette
    let toneColor: Color
    let interactiveAccent: Color
    let suppressDestinationHalo: Bool
    let onSelect: @MainActor @Sendable (RouteGlobeNode) -> Void
    let onHoverChanged: @MainActor @Sendable (String, Bool) -> Void

    nonisolated init(
        pin: ResolvedGlobePin,
        palette: GlobeAtlasPalette,
        toneColor: Color,
        interactiveAccent: Color,
        suppressDestinationHalo: Bool,
        onSelect: @escaping @MainActor @Sendable (RouteGlobeNode) -> Void,
        onHoverChanged: @escaping @MainActor @Sendable (String, Bool) -> Void
    ) {
        self.pin = pin
        self.palette = palette
        self.toneColor = toneColor
        self.interactiveAccent = interactiveAccent
        self.suppressDestinationHalo = suppressDestinationHalo
        self.onSelect = onSelect
        self.onHoverChanged = onHoverChanged
    }

    var body: some View {
        let node = pin.node
        let isActive = pin.isFocused || pin.isHovered
        let limbFade = min(1.0, max(0.38, (pin.depthZ + 0.04) / 0.18))
        let isDark = palette.isDark
        let destinationColor: Color = node.isDetour
            ? HimalayaColor.statusRed(isDark)
            : toneColor
        let intermediateColor: Color = if node.isDetour {
            HimalayaColor.statusRed(isDark)
        } else if node.isBottleneck {
            HimalayaColor.statusAmber(isDark)
        } else {
            palette.pinInk.opacity(isDark ? 0.80 : 0.70)
        }
        let labelShape = Capsule(style: .circular)
        let displayText = node.pinDisplayLabel

        ZStack {
            Button {
                HimalayaHaptics.snap()
                onSelect(node)
            } label: {
                ZStack {
                    // Focus / hover ring exclusively carries theme.accent
                    if isActive {
                        Circle()
                            .strokeBorder(interactiveAccent, lineWidth: 1.5)
                            .frame(width: 20, height: 20)
                    }

                    if node.isDestination {
                        if !suppressDestinationHalo {
                            Circle()
                                .fill(destinationColor.opacity(isDark ? 0.22 : 0.16))
                                .frame(width: 16, height: 16)
                        }
                        Circle()
                            .fill(destinationColor)
                            .frame(width: 8, height: 8)
                            .overlay(
                                Circle()
                                    .strokeBorder(palette.pinCollar, lineWidth: 1.5)
                            )
                    } else if node.isOrigin {
                        // Shape-coded Origin: crisp 7pt hollow ring with 2pt ink stroke & card-color core
                        Circle()
                            .fill(palette.pinCollar)
                            .frame(width: 7.5, height: 7.5)
                            .overlay(
                                Circle()
                                    .strokeBorder(palette.pinInk, lineWidth: 2.0)
                            )
                    } else {
                        Circle()
                            .fill(intermediateColor)
                            .frame(width: 5.5, height: 5.5)
                            .overlay(
                                Circle()
                                    .strokeBorder(palette.pinCollar, lineWidth: 1.0)
                            )
                    }
                }
                .frame(width: 28, height: 28)
                .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .position(x: pin.pinX, y: pin.pinY)
            .help(displayText)
            .accessibilityLabel(displayText)
            .onHover { hovering in
                onHoverChanged(node.id, hovering)
            }

            if let labelPos = pin.labelPosition {
                HStack(spacing: 4) {
                    if let code = node.airportCode, !code.isEmpty {
                        Text(verbatim: code)
                            .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(
                                node.isDetour
                                    ? HimalayaColor.statusRed(isDark)
                                    : palette.badgeCodeText
                            )
                            .lineLimit(1)

                        if !node.label.isEmpty && node.label.caseInsensitiveCompare(code) != .orderedSame {
                            Text(verbatim: node.label)
                                .font(.system(size: 11, weight: .regular))
                                .foregroundStyle(palette.badgeCityText)
                                .lineLimit(1)
                        }
                    } else {
                        Text(verbatim: node.label)
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(
                                node.isDetour
                                    ? HimalayaColor.statusRed(isDark)
                                    : palette.badgeCodeText
                            )
                            .lineLimit(1)
                    }
                }
                .padding(.horizontal, 8)
                .frame(height: 20)
                .background(palette.badgeFill, in: labelShape)
                .overlay(
                    labelShape.strokeBorder(
                        isActive ? interactiveAccent.opacity(0.70) : palette.badgeStroke,
                        lineWidth: isActive ? 1.0 : 0.5
                    )
                )
                .shadow(
                    color: palette.badgeShadow,
                    radius: isDark ? 8 : 6,
                    x: 0,
                    y: isDark ? 3 : 2
                )
                .position(x: labelPos.x, y: labelPos.y)
                .allowsHitTesting(false)
            }
        }
        .opacity(limbFade)
    }
}

/// Sleek Apple-Maps-style unified `[- | +]` segmented zoom capsule.
private struct GlobeSegmentedZoomPill: View {
    let canZoomOut: Bool
    let canZoomIn: Bool
    let zoomOutHelp: String
    let zoomInHelp: String
    let palette: GlobeAtlasPalette
    let onStep: (Double) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hoverOut = false
    @State private var hoverIn = false

    var body: some View {
        let shape = Capsule(style: .circular)

        HStack(spacing: 0) {
            Button {
                HimalayaHaptics.snap()
                onStep(-0.35)
            } label: {
                HimalayaIcon("minus", size: 11)
                    .foregroundStyle(palette.textSecondary)
                    .frame(width: 28, height: 28)
                    .background(
                        (hoverOut && canZoomOut) ? palette.glassFillHover : Color.clear
                    )
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!canZoomOut)
            .opacity(canZoomOut ? 1.0 : HimalayaOpacity.disabled)
            .help(zoomOutHelp)
            .accessibilityLabel(zoomOutHelp)
            .onHover { hovering in
                hoverOut = canZoomOut && hovering
            }

            Rectangle()
                .fill(palette.glassDivider)
                .frame(width: 0.5, height: 14)

            Button {
                HimalayaHaptics.snap()
                onStep(0.35)
            } label: {
                HimalayaIcon("plus", size: 11)
                    .foregroundStyle(palette.textSecondary)
                    .frame(width: 28, height: 28)
                    .background(
                        (hoverIn && canZoomIn) ? palette.glassFillHover : Color.clear
                    )
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!canZoomIn)
            .opacity(canZoomIn ? 1.0 : HimalayaOpacity.disabled)
            .help(zoomInHelp)
            .accessibilityLabel(zoomInHelp)
            .onHover { hovering in
                hoverIn = canZoomIn && hovering
            }
        }
        .frame(height: 28)
        .background(palette.glassFill, in: shape)
        .clipShape(shape)
        .overlay(
            shape.strokeBorder(palette.glassStroke, lineWidth: 1)
        )
        .shadow(
            color: palette.glassShadow,
            radius: palette.isDark ? 10 : 8,
            x: 0,
            y: palette.isDark ? 3 : 2
        )
        .frame(minHeight: 34)
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: hoverOut)
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: hoverIn)
    }
}

private struct GlobeOverlayControlButton: View {
    let title: String?
    let systemImage: String
    let helpText: String
    let isActive: Bool
    let isDisabled: Bool
    let accent: Color
    let palette: GlobeAtlasPalette
    let action: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false
    @State private var isKeyboardFocused = false
    @FocusState private var isFocused: Bool

    var body: some View {
        let shape = Capsule(style: .circular)
        let effectiveHovered = isHovered && !isDisabled

        Button {
            HimalayaHaptics.snap()
            action()
        } label: {
            HStack(spacing: 4) {
                HimalayaIcon(systemImage, size: 11)
                    .foregroundStyle(isActive ? accent : palette.textSecondary)
                if let title, !title.isEmpty {
                    Text(title)
                        .font(.system(size: 11.5, weight: isActive ? .semibold : .medium))
                        .foregroundStyle(isActive ? accent : palette.textPrimary)
                        .fixedSize(horizontal: true, vertical: false)
                }
            }
            .padding(.horizontal, (title?.isEmpty == false) ? 9 : 8)
            .frame(height: 28)
            .background(
                isActive
                    ? accent.opacity(palette.isDark ? 0.20 : 0.12)
                    : (effectiveHovered ? palette.glassFillHover : palette.glassFill),
                in: shape
            )
            .overlay(
                ZStack {
                    shape.strokeBorder(
                        isActive ? accent.opacity(0.55) : palette.glassStroke,
                        lineWidth: 1
                    )
                    HimalayaFocusRing(shape: shape, isVisible: isKeyboardFocused)
                }
            )
            .shadow(
                color: palette.glassShadow,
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
        }
    }
}

private struct GlobePathStripItemView: View {
    let item: GlobePathStripItem
    let isFocused: Bool
    let isDark: Bool
    let accent: Color
    let palette: GlobeAtlasPalette
    let onSelect: @MainActor @Sendable (RouteGlobeNode) -> Void
    let onHoverChanged: @MainActor @Sendable (String, Bool) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false
    @State private var isKeyboardFocused = false
    @FocusState private var focusState: Bool

    nonisolated init(
        item: GlobePathStripItem,
        isFocused: Bool,
        isDark: Bool,
        accent: Color,
        palette: GlobeAtlasPalette,
        onSelect: @escaping @MainActor @Sendable (RouteGlobeNode) -> Void,
        onHoverChanged: @escaping @MainActor @Sendable (String, Bool) -> Void
    ) {
        self.item = item
        self.isFocused = isFocused
        self.isDark = isDark
        self.accent = accent
        self.palette = palette
        self.onSelect = onSelect
        self.onHoverChanged = onHoverChanged
    }

    var body: some View {
        let shape = Capsule(style: .circular)
        let edgeColor: Color = if item.outgoingIsDetour {
            HimalayaColor.statusRed(isDark)
        } else if item.outgoingIsBottleneck {
            HimalayaColor.statusAmber(isDark)
        } else if item.outgoingIsPremium {
            HimalayaColor.statusGreen(isDark)
        } else {
            palette.textTertiary
        }

        HStack(spacing: 4) {
            if let node = item.node {
                Button {
                    HimalayaHaptics.snap()
                    onSelect(node)
                } label: {
                    Text(verbatim: node.label)
                        .font(.system(size: 11.5, weight: isFocused ? .semibold : .medium))
                        .foregroundStyle(
                            node.isDetour
                                ? HimalayaColor.statusRed(isDark)
                                : (isFocused ? accent : palette.textPrimary)
                        )
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .padding(.horizontal, 8)
                        .frame(height: 22)
                        .background(
                            isFocused
                                ? accent.opacity(isDark ? 0.22 : 0.12)
                                : (isHovered ? palette.glassFillHover : Color.clear),
                            in: shape
                        )
                        .overlay(
                            ZStack {
                                if isFocused {
                                    shape.strokeBorder(accent.opacity(0.50), lineWidth: 0.75)
                                }
                                HimalayaFocusRing(shape: shape, isVisible: isKeyboardFocused)
                            }
                        )
                        .contentShape(Capsule(style: .circular))
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
                .focused($focusState)
                .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: isFocused)
                .onHover { hovering in
                    isHovered = hovering
                    onHoverChanged(node.id, hovering)
                }
                .onChange(of: focusState) { _, focused in
                    isKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
                }
            } else if let ellipsisText = item.ellipsisText {
                Text(verbatim: ellipsisText)
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(edgeColor)
                    .lineLimit(1)
                    .padding(.horizontal, 5)
            }

            if item.outgoingHasArrow {
                if let edgeLabel = item.outgoingEdgeLabel {
                    HStack(spacing: 3) {
                        HimalayaIcon("arrow.right", size: 9)
                            .foregroundStyle(palette.textTertiary)
                            .accessibilityHidden(true)

                        Text(verbatim: edgeLabel)
                            .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(edgeColor)
                            .lineLimit(1)

                        HimalayaIcon("arrow.right", size: 9)
                            .foregroundStyle(palette.textTertiary)
                            .accessibilityHidden(true)
                    }
                    .padding(.horizontal, 2)
                } else {
                    HimalayaIcon("arrow.right", size: 9)
                        .foregroundStyle(palette.textTertiary)
                        .accessibilityHidden(true)
                        .padding(.horizontal, 1)
                }
            }
        }
    }
}
