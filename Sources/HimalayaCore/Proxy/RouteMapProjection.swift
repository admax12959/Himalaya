import Foundation

/// Normalized Web Mercator point (`u` wraps every `1.0` = 360 deg, `v` in `[0, 1]` north-to-south).
public struct RouteMapMercatorPoint: Sendable, Equatable, Hashable {
    public let u: Double
    public let v: Double

    public nonisolated init(u: Double, v: Double) {
        self.u = u
        self.v = v
    }
}

/// Pure Foundation 2D screen-space rectangle used by deterministic annotation collision solving.
public struct RouteMapRect: Sendable, Equatable, Hashable {
    public let x: Double
    public let y: Double
    public let width: Double
    public let height: Double

    public nonisolated init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = max(0, width)
        self.height = max(0, height)
    }

    public nonisolated var minX: Double { x }
    public nonisolated var maxX: Double { x + width }
    public nonisolated var minY: Double { y }
    public nonisolated var maxY: Double { y + height }
    public nonisolated var midX: Double { x + width * 0.5 }
    public nonisolated var midY: Double { y + height * 0.5 }

    public nonisolated func insetBy(dx: Double, dy: Double) -> RouteMapRect {
        RouteMapRect(
            x: x + dx,
            y: y + dy,
            width: max(0, width - dx * 2),
            height: max(0, height - dy * 2)
        )
    }

    public nonisolated func expandedBy(_ margin: Double) -> RouteMapRect {
        RouteMapRect(
            x: x - margin,
            y: y - margin,
            width: width + margin * 2,
            height: height + margin * 2
        )
    }

    public nonisolated func intersects(_ other: RouteMapRect) -> Bool {
        minX < other.maxX && maxX > other.minX && minY < other.maxY && maxY > other.minY
    }

    public nonisolated func contains(x px: Double, y py: Double) -> Bool {
        px >= minX && px <= maxX && py >= minY && py <= maxY
    }
}

/// 2D map camera centered at `(lon, lat)` (degrees) with continuous zoom factor (`>= 1.0`).
public struct RouteMapCamera: Codable, Sendable, Equatable, Hashable {
    public let lon: Double
    public let lat: Double
    public let zoom: Double

    public nonisolated init(lon: Double, lat: Double, zoom: Double = 1.0) {
        self.lon = lon
        self.lat = lat
        self.zoom = zoom
    }
}

/// Resolved 2D map viewport geometry for a given canvas size and camera state.
public struct RouteMapViewport: Sendable, Equatable {
    public let width: Double
    public let height: Double
    public let baseWorldWidth: Double
    public let worldWidth: Double
    public let centerU: Double
    public let centerV: Double
    public let zoom: Double

    public nonisolated init(
        width: Double,
        height: Double,
        baseWorldWidth: Double,
        worldWidth: Double,
        centerU: Double,
        centerV: Double,
        zoom: Double
    ) {
        self.width = width
        self.height = height
        self.baseWorldWidth = baseWorldWidth
        self.worldWidth = worldWidth
        self.centerU = centerU
        self.centerV = centerV
        self.zoom = zoom
    }

    /// Horizontal visible `[minU, maxU]` interval with optional fractional padding.
    public nonisolated func visibleURange(paddingFraction: Double = 0.0) -> (minU: Double, maxU: Double) {
        let halfSpan = (width * 0.5) / max(1.0, worldWidth)
        let pad = max(0.0, paddingFraction)
        return (centerU - halfSpan - pad, centerU + halfSpan + pad)
    }

    /// Vertical visible `[minV, maxV]` interval with optional fractional padding.
    public nonisolated func visibleVRange(paddingFraction: Double = 0.0) -> (minV: Double, maxV: Double) {
        let halfSpan = (height * 0.5) / max(1.0, worldWidth)
        let pad = max(0.0, paddingFraction)
        return (centerV - halfSpan - pad, centerV + halfSpan + pad)
    }

    /// Projects a Mercator point (using its exact `u` without re-wrapping) into viewport pixels.
    public nonisolated func screenPoint(for mercator: RouteMapMercatorPoint) -> (x: Double, y: Double) {
        let x = width * 0.5 + (mercator.u - centerU) * worldWidth
        let y = height * 0.5 + (mercator.v - centerV) * worldWidth
        return (x, y)
    }

    /// Projects a Mercator point shifted by integer world copy `wrapShift` (`-1, 0, +1, ...`).
    public nonisolated func screenPoint(
        for mercator: RouteMapMercatorPoint,
        wrapShift: Int
    ) -> (x: Double, y: Double) {
        let shiftedU = mercator.u + Double(wrapShift)
        let x = width * 0.5 + (shiftedU - centerU) * worldWidth
        let y = height * 0.5 + (mercator.v - centerV) * worldWidth
        return (x, y)
    }

    /// Returns the integer wrap shift `k` that places `u + k` closest to `centerU`.
    public nonisolated func nearestWrapShift(forU u: Double) -> Int {
        guard u.isFinite, centerU.isFinite else { return 0 }
        return Int((centerU - u).rounded())
    }
}

/// Explicit scroll-wheel routing policy preventing scroll-trapping mouse users on scrollable pages.
public enum RouteMapScrollAction: Sendable, Equatable {
    case passThroughToPage(showZoomHint: Bool)
    case zoom(factor: Double)
}

public enum RouteMapScrollPolicy {
    /// Classifies an AppKit scroll-wheel event.
    /// Only Cmd/Option + scroll triggers map zoom; plain wheel and two-finger trackpad scroll always
    /// pass straight through to the outer `HimalayaScrollView`.
    public nonisolated static func classify(
        deltaY: Double,
        hasPreciseDeltas: Bool,
        commandPressed: Bool,
        optionPressed: Bool
    ) -> RouteMapScrollAction {
        guard deltaY.isFinite else {
            return .passThroughToPage(showZoomHint: false)
        }
        guard commandPressed || optionPressed else {
            // Non-precise mouse wheel without modifier passes through and optionally surfaces a subtle hint.
            return .passThroughToPage(showZoomHint: !hasPreciseDeltas && abs(deltaY) > 0.01)
        }
        guard abs(deltaY) > 0.01 else {
            return .passThroughToPage(showZoomHint: false)
        }
        let sensitivity = hasPreciseDeltas ? 0.012 : 0.085
        let factor = exp(max(-0.45, min(0.45, deltaY * sensitivity)))
        guard factor.isFinite, abs(factor - 1.0) > 1e-4 else {
            return .passThroughToPage(showZoomHint: false)
        }
        return .zoom(factor: factor)
    }
}

/// Pure deterministic finite state machine governing 2D route map camera ownership and monotonic `runID`.
/// Guarantees:
/// - `awaitingGeometry` waits for real layout bounds before first synchronous fit (eliminates first-frame jump).
/// - `userIdle`, `panning`, and `zooming` NEVER lose camera ownership to background route updates.
/// - Every animation carries a monotonic `runID`; stale completions are dropped deterministically.
public struct RouteMapCameraMachine: Sendable, Equatable {
    public enum SettledMode: Sendable, Equatable, Hashable {
        case auto
        case userIdle
    }

    public enum Mode: Sendable, Equatable, Hashable {
        case awaitingGeometry
        case auto
        case userIdle
        case panning(origin: RouteMapCamera)
        case zooming
        case animating(runID: UInt64, destination: SettledMode)
    }

    public enum Event: Sendable, Equatable {
        case geometryMeasured(autoFitCamera: RouteMapCamera, clampedCurrentLat: Double)
        case routeRevisionChanged(autoFitCamera: RouteMapCamera)
        case panBegan
        case panMoved(camera: RouteMapCamera)
        case panEnded(camera: RouteMapCamera, animated: Bool)
        case zoomChanged(camera: RouteMapCamera)
        case zoomEnded
        case animatedZoom(camera: RouteMapCamera)
        case ensureVisible(camera: RouteMapCamera)
        case resetToAutoFit(autoFitCamera: RouteMapCamera)
        case animationCompleted(runID: UInt64)
    }

    public struct Transition: Sendable, Equatable {
        public let shouldAnimate: Bool
        public let shouldSolveLayout: Bool
        public let runID: UInt64

        public nonisolated init(shouldAnimate: Bool, shouldSolveLayout: Bool, runID: UInt64) {
            self.shouldAnimate = shouldAnimate
            self.shouldSolveLayout = shouldSolveLayout
            self.runID = runID
        }
    }

    public private(set) var mode: Mode
    public private(set) var camera: RouteMapCamera
    public private(set) var runID: UInt64

    public nonisolated init(
        initialMode: Mode = .awaitingGeometry,
        initialCamera: RouteMapCamera = RouteMapProjection.defaultCamera
    ) {
        self.mode = initialMode
        self.camera = initialCamera
        self.runID = 0
    }

    /// Whether the reset button (`↺`) should be visible (only after user has moved away from auto-fit).
    public nonisolated var showsResetButton: Bool {
        switch mode {
        case .userIdle, .panning, .zooming, .animating(_, destination: .userIdle):
            return true
        case .awaitingGeometry, .auto, .animating(_, destination: .auto):
            return false
        }
    }

    /// Whether incoming route revision updates are permitted to auto-refit the camera.
    public nonisolated var allowsAutoRefit: Bool {
        switch mode {
        case .auto, .animating(_, destination: .auto):
            return true
        case .awaitingGeometry, .userIdle, .panning, .zooming, .animating(_, destination: .userIdle):
            return false
        }
    }

    public nonisolated var isPanning: Bool {
        if case .panning = mode { return true }
        return false
    }

    public nonisolated var isZooming: Bool {
        mode == .zooming
    }

    public nonisolated var isReady: Bool {
        mode != .awaitingGeometry
    }

    private nonisolated mutating func bumpRunID() -> UInt64 {
        runID &+= 1
        return runID
    }

    @discardableResult
    public nonisolated mutating func send(_ event: Event) -> Transition {
        switch event {
        case .geometryMeasured(let fit, let clampedLat):
            switch mode {
            case .awaitingGeometry:
                let id = bumpRunID()
                mode = .auto
                camera = fit
                return Transition(shouldAnimate: false, shouldSolveLayout: true, runID: id)
            case .auto, .animating(_, destination: .auto):
                let id = bumpRunID()
                mode = .auto
                camera = fit
                return Transition(shouldAnimate: false, shouldSolveLayout: true, runID: id)
            case .panning, .zooming:
                return Transition(shouldAnimate: false, shouldSolveLayout: false, runID: runID)
            case .userIdle, .animating(_, destination: .userIdle):
                camera = RouteMapCamera(lon: camera.lon, lat: clampedLat, zoom: camera.zoom)
                return Transition(shouldAnimate: false, shouldSolveLayout: true, runID: runID)
            }

        case .routeRevisionChanged(let fit):
            guard allowsAutoRefit else {
                // User owns the camera: never hijack viewport during trace updates, panning, or zooming.
                // Still trigger layout re-solve for the new route nodes in place.
                return Transition(
                    shouldAnimate: false,
                    shouldSolveLayout: !isPanning && !isZooming,
                    runID: runID
                )
            }
            let id = bumpRunID()
            mode = .animating(runID: id, destination: .auto)
            camera = fit
            return Transition(shouldAnimate: true, shouldSolveLayout: true, runID: id)

        case .panBegan:
            let id = bumpRunID()
            mode = .panning(origin: camera)
            return Transition(shouldAnimate: false, shouldSolveLayout: false, runID: id)

        case .panMoved(let next):
            let origin: RouteMapCamera
            if case .panning(let existing) = mode {
                origin = existing
            } else {
                origin = camera
            }
            mode = .panning(origin: origin)
            camera = next
            return Transition(shouldAnimate: false, shouldSolveLayout: false, runID: runID)

        case .panEnded(let settled, let animated):
            let id = bumpRunID()
            camera = settled
            if animated {
                mode = .animating(runID: id, destination: .userIdle)
                return Transition(shouldAnimate: true, shouldSolveLayout: true, runID: id)
            } else {
                mode = .userIdle
                return Transition(shouldAnimate: false, shouldSolveLayout: true, runID: id)
            }

        case .zoomChanged(let zoomed):
            if isPanning {
                return Transition(shouldAnimate: false, shouldSolveLayout: false, runID: runID)
            }
            let id = bumpRunID()
            mode = .zooming
            camera = zoomed
            return Transition(shouldAnimate: false, shouldSolveLayout: false, runID: id)

        case .zoomEnded:
            guard mode == .zooming else {
                return Transition(shouldAnimate: false, shouldSolveLayout: false, runID: runID)
            }
            let id = bumpRunID()
            mode = .userIdle
            return Transition(shouldAnimate: false, shouldSolveLayout: true, runID: id)

        case .animatedZoom(let zoomed):
            if isPanning {
                return Transition(shouldAnimate: false, shouldSolveLayout: false, runID: runID)
            }
            let id = bumpRunID()
            mode = .animating(runID: id, destination: .userIdle)
            camera = zoomed
            return Transition(shouldAnimate: true, shouldSolveLayout: true, runID: id)

        case .ensureVisible(let target):
            if isPanning || isZooming {
                return Transition(shouldAnimate: false, shouldSolveLayout: false, runID: runID)
            }
            let id = bumpRunID()
            mode = .animating(runID: id, destination: .userIdle)
            camera = target
            return Transition(shouldAnimate: true, shouldSolveLayout: true, runID: id)

        case .resetToAutoFit(let fit):
            let id = bumpRunID()
            mode = .animating(runID: id, destination: .auto)
            camera = fit
            return Transition(shouldAnimate: true, shouldSolveLayout: true, runID: id)

        case .animationCompleted(let completedRunID):
            guard case .animating(let activeID, let destination) = mode,
                  activeID == completedRunID,
                  completedRunID == runID
            else {
                // Stale completion: deterministically dropped.
                return Transition(shouldAnimate: false, shouldSolveLayout: false, runID: runID)
            }
            switch destination {
            case .auto:
                mode = .auto
            case .userIdle:
                mode = .userIdle
            }
            return Transition(shouldAnimate: false, shouldSolveLayout: true, runID: runID)
        }
    }
}

// MARK: - Geographic-Anchored Nested Binary Micro-Dot Matrix

/// Spatial tile holding incremental Mercator dot coordinates for a single nested binary LOD level.
public struct RouteMapDotTile: Sendable, Equatable {
    public let level: Int
    public let tileX: Int
    public let tileY: Int
    public let minU: Double
    public let maxU: Double
    public let minV: Double
    public let maxV: Double
    public let points: [RouteMapMercatorPoint]

    public nonisolated init(
        level: Int,
        tileX: Int,
        tileY: Int,
        minU: Double,
        maxU: Double,
        minV: Double,
        maxV: Double,
        points: [RouteMapMercatorPoint]
    ) {
        self.level = level
        self.tileX = tileX
        self.tileY = tileY
        self.minU = minU
        self.maxU = maxU
        self.minV = minV
        self.maxV = maxV
        self.points = points
    }
}

/// Three-tier nested binary micro-dot matrix anchored in Web Mercator unit space (`[0, 1] x [topMapV, bottomMapV]`).
/// Level 0: `1/128` grid (base); Level 1: `1/256` incremental dots; Level 2: `1/512` incremental dots.
/// Guarantees zero screen-door parallax during pan, smooth density transitions across zoom 1x..6.5x,
/// and O(visible tiles) per-frame rendering.
public enum RouteMapDotMatrix {
    /// Grid resolution per level: `[128, 256, 512]`.
    public nonisolated static let levelGridCounts: [Int] = [128, 256, 512]
    /// Tile columns per level (each tile >= 64pt on screen when active).
    public nonisolated static let levelTileCols: [Int] = [4, 8, 16]
    /// Tile rows per level.
    public nonisolated static let levelTileRows: [Int] = [2, 4, 8]

    /// Base target spacing in screen points where Level 0 transitions toward Level 1.
    private nonisolated static let referenceSpacingPt: Double = 6.4

    /// Returns the opacity (`0.0...1.0`) for each nested level `[L0, L1, L2]` at the given `worldWidth`.
    /// Level 0 is always `1.0`; incremental levels `k >= 1` fade in via `smoothstep(0.35, 0.90, rawLevel - (k - 1))`.
    public nonisolated static func levelOpacities(worldWidth: Double) -> [Double] {
        guard worldWidth.isFinite, worldWidth > 1 else {
            return [1.0, 0.0, 0.0]
        }
        let spacingL0 = worldWidth / Double(levelGridCounts[0])
        let rawLevel = log2(max(1e-6, spacingL0 / referenceSpacingPt))
        let l1 = smoothstep(edge0: 0.35, edge1: 0.90, x: rawLevel)
        let l2 = smoothstep(edge0: 0.35, edge1: 0.90, x: rawLevel - 1.0)
        return [1.0, l1, l2]
    }

    private nonisolated static func smoothstep(edge0: Double, edge1: Double, x: Double) -> Double {
        let t = min(1.0, max(0.0, (x - edge0) / (edge1 - edge0)))
        return t * t * (3.0 - 2.0 * t)
    }

    /// Precomputed tiled nested dot matrix built once via scanline polygon fill against smoothed coastlines.
    public nonisolated static let levels: [[RouteMapDotTile]] = buildNestedLevels()

    private nonisolated static func buildNestedLevels() -> [[RouteMapDotTile]] {
        let polygons = RouteMapProjection.worldSmoothedCoastlinesMercator
        let maxGrid = levelGridCounts[levelGridCounts.count - 1] // 512
        let step = 1.0 / Double(maxGrid)
        let topV = RouteMapProjection.topMapV
        let botV = RouteMapProjection.bottomMapV

        let minIY = max(0, Int(floor(topV * Double(maxGrid))))
        let maxIY = min(maxGrid - 1, Int(ceil(botV * Double(maxGrid))))

        // Flatten all polygon edges once for fast scanline intersection
        struct Edge {
            let u0: Double
            let v0: Double
            let u1: Double
            let v1: Double
            let minV: Double
            let maxV: Double
        }

        var edges: [Edge] = []
        edges.reserveCapacity(2200)
        for poly in polygons {
            let pts = poly.points
            guard pts.count >= 4 else { continue }
            for i in 0..<(pts.count - 1) {
                let a = pts[i]
                let b = pts[i + 1]
                if abs(a.v - b.v) < 1e-12 { continue }
                edges.append(
                    Edge(
                        u0: a.u,
                        v0: a.v,
                        u1: b.u,
                        v1: b.v,
                        minV: min(a.v, b.v),
                        maxV: max(a.v, b.v)
                    )
                )
            }
        }

        // Tile buckets per level: [level][tileY * cols + tileX] -> points
        var buckets: [[[RouteMapMercatorPoint]]] = (0..<levelGridCounts.count).map { lvl in
            Array(repeating: [], count: levelTileCols[lvl] * levelTileRows[lvl])
        }

        var intersections: [Double] = []
        intersections.reserveCapacity(64)

        for iy in minIY...maxIY {
            let v = (Double(iy) + 0.5) * step
            guard v >= topV, v <= botV else { continue }

            intersections.removeAll(keepingCapacity: true)
            for e in edges {
                if v >= e.minV && v < e.maxV {
                    let t = (v - e.v0) / (e.v1 - e.v0)
                    let u = e.u0 + t * (e.u1 - e.u0)
                    intersections.append(u)
                }
            }
            guard intersections.count >= 2 else { continue }
            intersections.sort()

            var pairIdx = 0
            while pairIdx + 1 < intersections.count {
                let uStart = intersections[pairIdx]
                let uEnd = intersections[pairIdx + 1]
                pairIdx += 2

                let ixStart = max(0, Int(ceil(uStart * Double(maxGrid) - 0.5)))
                let ixEnd = min(maxGrid - 1, Int(floor(uEnd * Double(maxGrid) - 0.5)))
                guard ixStart <= ixEnd else { continue }

                for ix in ixStart...ixEnd {
                    // Determine exact nested binary level (disjoint incremental sets):
                    // Level 0: both indices divisible by 4 (on 1/128 grid)
                    // Level 1: both divisible by 2, not both by 4 (on 1/256 grid \ 1/128 grid)
                    // Level 2: remaining odd points (on 1/512 grid \ 1/256 grid)
                    let level: Int
                    if (ix & 3) == 0 && (iy & 3) == 0 {
                        level = 0
                    } else if (ix & 1) == 0 && (iy & 1) == 0 {
                        level = 1
                    } else {
                        level = 2
                    }

                    let u = (Double(ix) + 0.5) * step
                    let cols = levelTileCols[level]
                    let rows = levelTileRows[level]
                    let tx = min(cols - 1, max(0, Int(u * Double(cols))))
                    let ty = min(rows - 1, max(0, Int(v * Double(rows))))
                    buckets[level][ty * cols + tx].append(RouteMapMercatorPoint(u: u, v: v))
                }
            }
        }

        // Convert non-empty buckets to immutable tiles with tight bounds
        var result: [[RouteMapDotTile]] = []
        result.reserveCapacity(levelGridCounts.count)
        for lvl in 0..<levelGridCounts.count {
            let cols = levelTileCols[lvl]
            let rows = levelTileRows[lvl]
            var levelTiles: [RouteMapDotTile] = []
            for ty in 0..<rows {
                for tx in 0..<cols {
                    let pts = buckets[lvl][ty * cols + tx]
                    guard !pts.isEmpty else { continue }
                    let minU = Double(tx) / Double(cols)
                    let maxU = Double(tx + 1) / Double(cols)
                    let minV = Double(ty) / Double(rows)
                    let maxV = Double(ty + 1) / Double(rows)
                    levelTiles.append(
                        RouteMapDotTile(
                            level: lvl,
                            tileX: tx,
                            tileY: ty,
                            minU: minU,
                            maxU: maxU,
                            minV: minV,
                            maxV: maxV,
                            points: pts
                        )
                    )
                }
            }
            result.append(levelTiles)
        }
        return result
    }
}

// MARK: - Unified Annotation Layout Solver (City Labels + Constant-Width On-Arc Δ Pills)

/// Topological relative anchor slot around a node pin (independent of viewport midline -> zero pan jump).
public enum RouteMapLabelSlot: Int, CaseIterable, Sendable, Equatable, Hashable {
    case south = 0
    case southEast = 1
    case southWest = 2
    case east = 3
    case west = 4
    case north = 5
    case northEast = 6
    case northWest = 7

    public nonisolated static let preferredOrder: [RouteMapLabelSlot] = [
        .south, .southEast, .southWest, .east, .west, .north, .northEast, .northWest
    ]

    /// Computes label center offset `(dx, dy)` relative to `(pinX, pinY)` maintaining >= 6pt clearance from pin edge.
    public nonisolated func centerOffset(
        pinRadius: Double,
        labelWidth: Double,
        labelHeight: Double
    ) -> (dx: Double, dy: Double) {
        let halfW = labelWidth * 0.5
        let halfH = labelHeight * 0.5
        // Ensure clearance clears both visual pin + 6pt gap AND the 14pt+3pt obstacle box (10pt radius)
        let clearance = max(pinRadius + 6.0, 10.5)
        switch self {
        case .south:
            return (0.0, clearance + halfH)
        case .north:
            return (0.0, -(clearance + halfH))
        case .east:
            return (clearance + halfW, 0.0)
        case .west:
            return (-(clearance + halfW), 0.0)
        case .southEast:
            return (halfW * 0.55 + clearance * 0.72, clearance + halfH * 0.85)
        case .southWest:
            return (-(halfW * 0.55 + clearance * 0.72), clearance + halfH * 0.85)
        case .northEast:
            return (halfW * 0.55 + clearance * 0.72, -(clearance + halfH * 0.85))
        case .northWest:
            return (-(halfW * 0.55 + clearance * 0.72), -(clearance + halfH * 0.85))
        }
    }
}

/// Progressive degradation mode for node labels when routes are dense (never shrinks font size).
public enum RouteMapLabelDisplayMode: Sendable, Equatable, Hashable {
    case full
    case codeOnly
}

public struct RouteMapAnnotationNodeInput: Sendable, Equatable {
    public let id: String
    public let index: Int
    public let mercator: RouteMapMercatorPoint
    public let isOrigin: Bool
    public let isDestination: Bool
    public let isDetour: Bool
    public let isBottleneck: Bool
    public let fullLabelWidth: Double
    public let codeOnlyLabelWidth: Double
    public let hasDistinctCode: Bool

    public nonisolated init(
        id: String,
        index: Int,
        mercator: RouteMapMercatorPoint,
        isOrigin: Bool,
        isDestination: Bool,
        isDetour: Bool,
        isBottleneck: Bool,
        fullLabelWidth: Double,
        codeOnlyLabelWidth: Double,
        hasDistinctCode: Bool
    ) {
        self.id = id
        self.index = index
        self.mercator = mercator
        self.isOrigin = isOrigin
        self.isDestination = isDestination
        self.isDetour = isDetour
        self.isBottleneck = isBottleneck
        self.fullLabelWidth = fullLabelWidth
        self.codeOnlyLabelWidth = codeOnlyLabelWidth
        self.hasDistinctCode = hasDistinctCode
    }

    public nonisolated var pinRadius: Double {
        (isOrigin || isDestination) ? 4.5 : 3.0
    }
}

public struct RouteMapAnnotationSegmentInput: Sendable, Equatable {
    public let id: String
    public let index: Int
    public let samples: [RouteMapMercatorPoint]
    public let deltaRttMs: Double?
    public let isAnomaly: Bool
    public let pillTextWidth: Double

    public nonisolated init(
        id: String,
        index: Int,
        samples: [RouteMapMercatorPoint],
        deltaRttMs: Double?,
        isAnomaly: Bool,
        pillTextWidth: Double
    ) {
        self.id = id
        self.index = index
        self.samples = samples
        self.deltaRttMs = deltaRttMs
        self.isAnomaly = isAnomaly
        self.pillTextWidth = pillTextWidth
    }
}

public struct RouteMapPlacedLabel: Sendable, Equatable {
    public let nodeID: String
    public let slot: RouteMapLabelSlot
    public let displayMode: RouteMapLabelDisplayMode
    public let offsetDX: Double
    public let offsetDY: Double
    public let width: Double
    public let height: Double

    public nonisolated init(
        nodeID: String,
        slot: RouteMapLabelSlot,
        displayMode: RouteMapLabelDisplayMode,
        offsetDX: Double,
        offsetDY: Double,
        width: Double,
        height: Double
    ) {
        self.nodeID = nodeID
        self.slot = slot
        self.displayMode = displayMode
        self.offsetDX = offsetDX
        self.offsetDY = offsetDY
        self.width = width
        self.height = height
    }
}

public struct RouteMapPlacedDeltaPill: Sendable, Equatable {
    public let segmentID: String
    public let segmentIndex: Int
    public let mercatorAnchor: RouteMapMercatorPoint
    public let parameterT: Double
    public let width: Double
    public let height: Double

    public nonisolated init(
        segmentID: String,
        segmentIndex: Int,
        mercatorAnchor: RouteMapMercatorPoint,
        parameterT: Double,
        width: Double,
        height: Double
    ) {
        self.segmentID = segmentID
        self.segmentIndex = segmentIndex
        self.mercatorAnchor = mercatorAnchor
        self.parameterT = parameterT
        self.width = width
        self.height = height
    }
}

/// Immutable settled layout solution. During pan, labels rigidly follow `(pinX + offsetDX, pinY + offsetDY)`
/// and Δ pills follow `viewport.screenPoint(for: mercatorAnchor)` with zero re-solving.
public struct RouteMapAnnotationLayout: Sendable, Equatable {
    public let labelsByNodeID: [String: RouteMapPlacedLabel]
    public let pillsBySegmentID: [String: RouteMapPlacedDeltaPill]
    public let uniformPillWidth: Double

    public nonisolated static let empty = RouteMapAnnotationLayout(
        labelsByNodeID: [:],
        pillsBySegmentID: [:],
        uniformPillWidth: 44.0
    )

    public nonisolated init(
        labelsByNodeID: [String: RouteMapPlacedLabel],
        pillsBySegmentID: [String: RouteMapPlacedDeltaPill],
        uniformPillWidth: Double
    ) {
        self.labelsByNodeID = labelsByNodeID
        self.pillsBySegmentID = pillsBySegmentID
        self.uniformPillWidth = uniformPillWidth
    }

    public nonisolated var slotMemory: [String: RouteMapLabelSlot] {
        var map: [String: RouteMapLabelSlot] = [:]
        map.reserveCapacity(labelsByNodeID.count)
        for (id, placed) in labelsByNodeID {
            map[id] = placed.slot
        }
        return map
    }
}

/// Unified greedy collision solver for borderless city labels and constant-width on-arc Δ pills.
/// Priority order:
/// 1. Endpoint labels (origin & destination)
/// 2. Anomaly Δ pills (descending Δ)
/// 3. Intermediate node labels (full -> IATA-only -> hidden)
/// 4. Healthy Δ pills (descending Δ)
public enum RouteMapAnnotationSolver {
    public nonisolated static let labelHeight: Double = 18.0
    public nonisolated static let pillHeight: Double = 18.0
    public nonisolated static let minPillWidth: Double = 44.0
    public nonisolated static let cardSafeInset: Double = 10.0
    public nonisolated static let placedGap: Double = 4.0
    public nonisolated static let nodeObstacleHalfExtent: Double = 10.0 // 14pt box / 2 + 3pt gap
    public nonisolated static let routeSampleHalfExtent: Double = 2.5   // 5pt box / 2

    public nonisolated static func solve(
        nodes: [RouteMapAnnotationNodeInput],
        segments: [RouteMapAnnotationSegmentInput],
        viewport: RouteMapViewport,
        routeCenterU: Double,
        hudObstacles: [RouteMapRect],
        previousSlots: [String: RouteMapLabelSlot] = [:]
    ) -> RouteMapAnnotationLayout {
        guard !nodes.isEmpty, viewport.width > 40, viewport.height > 40 else {
            return .empty
        }

        let wrapShift = viewport.nearestWrapShift(forU: routeCenterU)
        let safeBounds = RouteMapRect(
            x: cardSafeInset,
            y: cardSafeInset,
            width: max(20, viewport.width - cardSafeInset * 2),
            height: max(20, viewport.height - cardSafeInset * 2)
        )

        // 1. Project visible nodes and build node exclusion boxes (14pt + 3pt gap)
        struct ProjectedNode {
            let input: RouteMapAnnotationNodeInput
            let x: Double
            let y: Double
            let isInBounds: Bool
        }

        var projectedNodes: [ProjectedNode] = []
        projectedNodes.reserveCapacity(nodes.count)
        var nodeObstacles: [RouteMapRect] = []
        nodeObstacles.reserveCapacity(nodes.count)

        for node in nodes {
            let pt = viewport.screenPoint(for: node.mercator, wrapShift: wrapShift)
            let inBounds = pt.x >= -16 && pt.x <= viewport.width + 16
                && pt.y >= -16 && pt.y <= viewport.height + 16
            projectedNodes.append(ProjectedNode(input: node, x: pt.x, y: pt.y, isInBounds: inBounds))
            if inBounds {
                nodeObstacles.append(
                    RouteMapRect(
                        x: pt.x - nodeObstacleHalfExtent,
                        y: pt.y - nodeObstacleHalfExtent,
                        width: nodeObstacleHalfExtent * 2,
                        height: nodeObstacleHalfExtent * 2
                    )
                )
            }
        }

        // 2. Project route sample points per segment (~2% spacing -> every sample on 44-step polyline)
        struct ProjectedSegment {
            let input: RouteMapAnnotationSegmentInput
            let screenPoints: [(x: Double, y: Double)]
            let obstacleBoxes: [RouteMapRect]
            let arcLengthPx: Double
            let apexT: Double
        }

        var projectedSegments: [ProjectedSegment] = []
        projectedSegments.reserveCapacity(segments.count)

        for seg in segments {
            guard seg.samples.count >= 2 else { continue }
            var screenPts: [(x: Double, y: Double)] = []
            screenPts.reserveCapacity(seg.samples.count)
            for s in seg.samples {
                screenPts.append(viewport.screenPoint(for: s, wrapShift: wrapShift))
            }

            let metrics = RouteMapProjection.arcScreenMetrics(screenPoints: screenPts)
            let apexT = Double(metrics.apexIndex) / Double(max(1, screenPts.count - 1))

            // Sample ~every 2% (stride = max(1, count / 50)), excluding exact endpoint pins (already in nodeObstacles)
            var boxes: [RouteMapRect] = []
            let count = screenPts.count
            let strideStep = max(1, count / 50)
            if count > 2 {
                var i = 1
                while i < count - 1 {
                    let pt = screenPts[i]
                    if pt.x >= -10 && pt.x <= viewport.width + 10 && pt.y >= -10 && pt.y <= viewport.height + 10 {
                        boxes.append(
                            RouteMapRect(
                                x: pt.x - routeSampleHalfExtent,
                                y: pt.y - routeSampleHalfExtent,
                                width: routeSampleHalfExtent * 2,
                                height: routeSampleHalfExtent * 2
                            )
                        )
                    }
                    i += strideStep
                }
            }

            projectedSegments.append(
                ProjectedSegment(
                    input: seg,
                    screenPoints: screenPts,
                    obstacleBoxes: boxes,
                    arcLengthPx: metrics.arcLengthPx,
                    apexT: apexT
                )
            )
        }

        // 3. Determine semantically eligible Δ pills & unified route pill width
        // Rules (§2.6): hide when single segment (segments.count <= 1), delta < 1ms, or delta is negative/nil.
        let eligiblePillSegments: [ProjectedSegment] = {
            guard projectedSegments.count >= 2 else { return [] }
            return projectedSegments.filter { seg in
                guard let delta = seg.input.deltaRttMs, delta.isFinite, delta >= 1.0 else {
                    return false
                }
                return true
            }
        }()

        let uniformPillWidth: Double = {
            var maxW = minPillWidth
            for seg in eligiblePillSegments {
                let candidate = ceil(seg.input.pillTextWidth + 14.0)
                if candidate > maxW {
                    maxW = candidate
                }
            }
            return maxW
        }()

        // Shared mutable obstacle list for greedy placement
        var placedRects: [RouteMapRect] = []
        placedRects.reserveCapacity(nodes.count + segments.count)
        var labelsByNodeID: [String: RouteMapPlacedLabel] = [:]
        var pillsBySegmentID: [String: RouteMapPlacedDeltaPill] = [:]

        func isRectClear(
            _ rect: RouteMapRect,
            exemptSegmentIndex: Int?
        ) -> Bool {
            // Must stay strictly inside card safe inset
            guard rect.minX >= safeBounds.minX,
                  rect.maxX <= safeBounds.maxX,
                  rect.minY >= safeBounds.minY,
                  rect.maxY <= safeBounds.maxY
            else {
                return false
            }
            // Must clear HUD
            for hud in hudObstacles where rect.intersects(hud) {
                return false
            }
            // Must clear all node pin exclusion boxes
            for nodeBox in nodeObstacles where rect.intersects(nodeBox) {
                return false
            }
            // Must clear already placed labels & Δ pills (with 4pt gap)
            let padded = rect.expandedBy(placedGap * 0.5)
            for placed in placedRects where padded.intersects(placed.expandedBy(placedGap * 0.5)) {
                return false
            }
            // Must clear route sample points (exempting own segment for Δ pills)
            for seg in projectedSegments {
                if let exempt = exemptSegmentIndex, seg.input.index == exempt {
                    continue
                }
                for sampleBox in seg.obstacleBoxes where rect.intersects(sampleBox) {
                    return false
                }
            }
            return true
        }

        func placeNodeLabel(
            _ proj: ProjectedNode,
            allowCodeOnly: Bool,
            forceFallbackIfEndpoint: Bool
        ) {
            guard proj.isInBounds else { return }
            let input = proj.input

            // Build slot candidate order with hysteresis (previous legal slot tried first)
            var slotOrder: [RouteMapLabelSlot] = []
            slotOrder.reserveCapacity(RouteMapLabelSlot.preferredOrder.count)
            if let prev = previousSlots[input.id] {
                slotOrder.append(prev)
                for s in RouteMapLabelSlot.preferredOrder where s != prev {
                    slotOrder.append(s)
                }
            } else {
                slotOrder = RouteMapLabelSlot.preferredOrder
            }

            let modesToTry: [(RouteMapLabelDisplayMode, Double)] = {
                if allowCodeOnly && input.hasDistinctCode && input.codeOnlyLabelWidth < input.fullLabelWidth {
                    return [(.full, input.fullLabelWidth), (.codeOnly, input.codeOnlyLabelWidth)]
                }
                return [(.full, input.fullLabelWidth)]
            }()

            for (mode, width) in modesToTry {
                for slot in slotOrder {
                    let off = slot.centerOffset(
                        pinRadius: input.pinRadius,
                        labelWidth: width,
                        labelHeight: labelHeight
                    )
                    let rect = RouteMapRect(
                        x: proj.x + off.dx - width * 0.5,
                        y: proj.y + off.dy - labelHeight * 0.5,
                        width: width,
                        height: labelHeight
                    )
                    if isRectClear(rect, exemptSegmentIndex: nil) {
                        placedRects.append(rect)
                        labelsByNodeID[input.id] = RouteMapPlacedLabel(
                            nodeID: input.id,
                            slot: slot,
                            displayMode: mode,
                            offsetDX: off.dx,
                            offsetDY: off.dy,
                            width: width,
                            height: labelHeight
                        )
                        return
                    }
                }
            }

            // Endpoints are guaranteed non-empty if visible: choose least-penalized slot clamped to safe bounds
            if forceFallbackIfEndpoint {
                let fallbackMode: RouteMapLabelDisplayMode = (allowCodeOnly && input.hasDistinctCode) ? .codeOnly : .full
                let width = (fallbackMode == .codeOnly) ? input.codeOnlyLabelWidth : input.fullLabelWidth
                var bestSlot = slotOrder[0]
                var bestOff = bestSlot.centerOffset(pinRadius: input.pinRadius, labelWidth: width, labelHeight: labelHeight)
                var bestRect = RouteMapRect(x: 0, y: 0, width: width, height: labelHeight)
                var bestScore = Double.greatestFiniteMagnitude

                for slot in slotOrder {
                    let rawOff = slot.centerOffset(pinRadius: input.pinRadius, labelWidth: width, labelHeight: labelHeight)
                    let clampedCX = min(
                        max(safeBounds.minX + width * 0.5, proj.x + rawOff.dx),
                        safeBounds.maxX - width * 0.5
                    )
                    let clampedCY = min(
                        max(safeBounds.minY + labelHeight * 0.5, proj.y + rawOff.dy),
                        safeBounds.maxY - labelHeight * 0.5
                    )
                    let rect = RouteMapRect(
                        x: clampedCX - width * 0.5,
                        y: clampedCY - labelHeight * 0.5,
                        width: width,
                        height: labelHeight
                    )
                    var penalty = 0.0
                    for hud in hudObstacles where rect.intersects(hud) { penalty += 1000.0 }
                    for nodeBox in nodeObstacles where rect.intersects(nodeBox) { penalty += 500.0 }
                    for placed in placedRects where rect.expandedBy(2.0).intersects(placed.expandedBy(2.0)) { penalty += 300.0 }
                    for seg in projectedSegments {
                        for sampleBox in seg.obstacleBoxes where rect.intersects(sampleBox) { penalty += 10.0 }
                    }
                    if penalty < bestScore {
                        bestScore = penalty
                        bestSlot = slot
                        bestOff = (clampedCX - proj.x, clampedCY - proj.y)
                        bestRect = rect
                    }
                }

                placedRects.append(bestRect)
                labelsByNodeID[input.id] = RouteMapPlacedLabel(
                    nodeID: input.id,
                    slot: bestSlot,
                    displayMode: fallbackMode,
                    offsetDX: bestOff.dx,
                    offsetDY: bestOff.dy,
                    width: width,
                    height: labelHeight
                )
            }
        }

        func placeDeltaPill(_ seg: ProjectedSegment) {
            let minArcLength = max(2.0 * uniformPillWidth, uniformPillWidth + 30.0)
            guard seg.arcLengthPx >= minArcLength, seg.input.samples.count >= 2 else {
                return
            }

            let candidateTs: [Double] = [seg.apexT, 0.5, 0.42, 0.58, 0.34, 0.66]
            let count = seg.input.samples.count
            let maxIdx = Double(count - 1)

            for rawT in candidateTs {
                let t = min(0.85, max(0.15, rawT))
                let exact = t * maxIdx
                let i0 = min(count - 1, max(0, Int(floor(exact))))
                let i1 = min(count - 1, i0 + 1)
                let frac = exact - Double(i0)

                let m0 = seg.input.samples[i0]
                let m1 = seg.input.samples[i1]
                let merc = RouteMapMercatorPoint(
                    u: m0.u + (m1.u - m0.u) * frac,
                    v: m0.v + (m1.v - m0.v) * frac
                )
                let pt = viewport.screenPoint(for: merc, wrapShift: wrapShift)
                let rect = RouteMapRect(
                    x: pt.x - uniformPillWidth * 0.5,
                    y: pt.y - pillHeight * 0.5,
                    width: uniformPillWidth,
                    height: pillHeight
                )
                if isRectClear(rect, exemptSegmentIndex: seg.input.index) {
                    placedRects.append(rect)
                    pillsBySegmentID[seg.input.id] = RouteMapPlacedDeltaPill(
                        segmentID: seg.input.id,
                        segmentIndex: seg.input.index,
                        mercatorAnchor: merc,
                        parameterT: t,
                        width: uniformPillWidth,
                        height: pillHeight
                    )
                    return
                }
            }
        }

        // Priority 1: Endpoint labels (destination & origin)
        let endpoints = projectedNodes.filter { $0.input.isOrigin || $0.input.isDestination }
            .sorted { a, b in
                if a.input.isOrigin != b.input.isOrigin { return a.input.isOrigin }
                return a.input.index < b.input.index
            }
        for ep in endpoints {
            placeNodeLabel(ep, allowCodeOnly: true, forceFallbackIfEndpoint: true)
        }

        // Priority 2: Anomaly Δ pills (descending Δ)
        let anomalyPills = eligiblePillSegments
            .filter { $0.input.isAnomaly }
            .sorted { a, b in
                let da = a.input.deltaRttMs ?? 0
                let db = b.input.deltaRttMs ?? 0
                if abs(da - db) > 1e-6 { return da > db }
                return a.input.index < b.input.index
            }
        for seg in anomalyPills {
            placeDeltaPill(seg)
        }

        // Priority 3: Intermediate node labels (detour > bottleneck > index; full -> IATA-only -> hidden)
        let intermediates = projectedNodes
            .filter { !$0.input.isOrigin && !$0.input.isDestination }
            .sorted { a, b in
                let pa = a.input.isDetour ? 0 : (a.input.isBottleneck ? 1 : 2)
                let pb = b.input.isDetour ? 0 : (b.input.isBottleneck ? 1 : 2)
                if pa != pb { return pa < pb }
                return a.input.index < b.input.index
            }
        for mid in intermediates {
            placeNodeLabel(mid, allowCodeOnly: true, forceFallbackIfEndpoint: false)
        }

        // Priority 4: Healthy Δ pills (descending Δ)
        let healthyPills = eligiblePillSegments
            .filter { !$0.input.isAnomaly }
            .sorted { a, b in
                let da = a.input.deltaRttMs ?? 0
                let db = b.input.deltaRttMs ?? 0
                if abs(da - db) > 1e-6 { return da > db }
                return a.input.index < b.input.index
            }
        for seg in healthyPills {
            placeDeltaPill(seg)
        }

        return RouteMapAnnotationLayout(
            labelsByNodeID: labelsByNodeID,
            pillsBySegmentID: pillsBySegmentID,
            uniformPillWidth: uniformPillWidth
        )
    }
}

/// Screen-space geometry measurements for an elevated great-circle arc.
public struct RouteMapArcMetrics: Sendable, Equatable {
    public let chordLengthPx: Double
    public let arcLengthPx: Double
    public let arcHeightPx: Double
    public let apexIndex: Int

    public nonisolated init(
        chordLengthPx: Double,
        arcLengthPx: Double,
        arcHeightPx: Double,
        apexIndex: Int
    ) {
        self.chordLengthPx = chordLengthPx
        self.arcLengthPx = arcLengthPx
        self.arcHeightPx = arcHeightPx
        self.apexIndex = apexIndex
    }
}

/// Pure Foundation 2D Web Mercator cartographic engine with seamless 360-degree horizontal wrapping,
/// antimeridian-safe route unwrapping, great-circle arc sampling (with subtle short-hop lift),
/// physically-scaled ground-track shadows, and optical-center auto-fit framing.
public enum RouteMapProjection {
    public nonisolated static let minMapLat: Double = -58.0
    public nonisolated static let maxMapLat: Double = 76.0
    public nonisolated static let minZoom: Double = 1.0
    public nonisolated static let maxZoom: Double = 6.5
    public nonisolated static let autoFitMaxZoom: Double = 5.0

    /// Default calm global view centered on East Asia / Pacific rim when no route nodes are present.
    public nonisolated static let defaultCamera = RouteMapCamera(lon: 135.0, lat: 24.0, zoom: 1.0)

    private nonisolated static let degToRad: Double = .pi / 180.0
    private nonisolated static let radToDeg: Double = 180.0 / .pi

    /// Top Mercator `v` corresponding to `maxMapLat` (76 deg N).
    public nonisolated static let topMapV: Double = mercatorV(lat: maxMapLat)
    /// Bottom Mercator `v` corresponding to `minMapLat` (-58 deg S).
    public nonisolated static let bottomMapV: Double = mercatorV(lat: minMapLat)
    /// Total normalized vertical span covered by the map canvas (`~0.5353`).
    public nonisolated static let mapVSpan: Double = bottomMapV - topMapV

    /// Clamps zoom to `[minZoom, maxZoom]`, returning `minZoom` for non-finite values.
    public nonisolated static func clampedZoom(_ zoom: Double) -> Double {
        guard zoom.isFinite else { return minZoom }
        return min(maxZoom, max(minZoom, zoom))
    }

    /// Converts continuous longitude (degrees, unwrapped allowed) to normalized Mercator `u`.
    public nonisolated static func mercatorU(lon: Double) -> Double {
        guard lon.isFinite else { return 0.5 }
        return (lon + 180.0) / 360.0
    }

    /// Converts normalized Mercator `u` back to continuous longitude (degrees).
    public nonisolated static func longitude(fromMercatorU u: Double) -> Double {
        guard u.isFinite else { return 0.0 }
        return u * 360.0 - 180.0
    }

    /// Converts latitude (degrees, clamped to `[-82, 82]`) to normalized Mercator `v` in `(0, 1)`.
    public nonisolated static func mercatorV(lat: Double) -> Double {
        guard lat.isFinite else { return 0.5 }
        let clamped = min(82.0, max(-82.0, lat))
        let rad = clamped * degToRad
        let merc = log(tan(.pi * 0.25 + rad * 0.5))
        return (1.0 - merc / .pi) * 0.5
    }

    /// Converts normalized Mercator `v` back to latitude (degrees).
    public nonisolated static func latitude(fromMercatorV v: Double) -> Double {
        guard v.isFinite else { return 0.0 }
        let clampedV = min(0.995, max(0.005, v))
        let n = .pi * (1.0 - 2.0 * clampedV)
        return atan(sinh(n)) * radToDeg
    }

    /// Projects a geographic coordinate into Web Mercator `(u, v)` preserving continuous `lon`.
    public nonisolated static func projectMercator(_ coordinate: GlobeCoordinate) -> RouteMapMercatorPoint {
        RouteMapMercatorPoint(
            u: mercatorU(lon: coordinate.lon),
            v: mercatorV(lat: coordinate.lat)
        )
    }

    /// Resolves a viewport for `(width, height)` and `camera`, clamping vertical center so the
    /// rendered map always fills the frame cleanly without exposing empty polar margins.
    public nonisolated static func resolveViewport(
        width: Double,
        height: Double,
        camera: RouteMapCamera
    ) -> RouteMapViewport {
        let safeW = (width.isFinite && width > 1) ? width : 800.0
        let safeH = (height.isFinite && height > 1) ? height : 360.0
        let safeZoom = clampedZoom(camera.zoom)
        let baseWorldW = max(safeW, safeH / mapVSpan)
        let worldW = baseWorldW * safeZoom

        let centerU = mercatorU(lon: camera.lon)
        let rawCenterV = mercatorV(lat: camera.lat)
        let clampedCenterV = clampCenterV(rawCenterV, height: safeH, worldWidth: worldW)

        return RouteMapViewport(
            width: safeW,
            height: safeH,
            baseWorldWidth: baseWorldW,
            worldWidth: worldW,
            centerU: centerU,
            centerV: clampedCenterV,
            zoom: safeZoom
        )
    }

    /// Resolves a viewport directly from an anchored zoom transition `(screenAnchor, geoAnchor)` at
    /// interpolated `zoom`, keeping `geoAnchor` pinned to `screenAnchor` with zero drift across frames.
    public nonisolated static func resolveAnchoredViewport(
        width: Double,
        height: Double,
        zoom: Double,
        screenAnchorX: Double,
        screenAnchorY: Double,
        geoAnchor: RouteMapMercatorPoint
    ) -> RouteMapViewport {
        let safeW = (width.isFinite && width > 1) ? width : 800.0
        let safeH = (height.isFinite && height > 1) ? height : 360.0
        let safeZoom = clampedZoom(zoom)
        let baseWorldW = max(safeW, safeH / mapVSpan)
        let worldW = baseWorldW * safeZoom

        let offsetX = screenAnchorX - safeW * 0.5
        let offsetY = screenAnchorY - safeH * 0.5
        let centerU = geoAnchor.u - offsetX / worldW
        let rawCenterV = geoAnchor.v - offsetY / worldW
        let clampedCenterV = clampCenterV(rawCenterV, height: safeH, worldWidth: worldW)

        return RouteMapViewport(
            width: safeW,
            height: safeH,
            baseWorldWidth: baseWorldW,
            worldWidth: worldW,
            centerU: centerU,
            centerV: clampedCenterV,
            zoom: safeZoom
        )
    }

    /// Clamps a target `centerV` so the visible vertical span stays strictly inside `[topMapV, bottomMapV]`.
    public nonisolated static func clampCenterV(
        _ rawCenterV: Double,
        height: Double,
        worldWidth: Double
    ) -> Double {
        guard rawCenterV.isFinite, height.isFinite, worldWidth.isFinite, worldWidth > 1 else {
            return (topMapV + bottomMapV) * 0.5
        }
        let halfVisibleV = (height * 0.5) / worldWidth
        let minAllowedV = topMapV + halfVisibleV
        let maxAllowedV = bottomMapV - halfVisibleV
        if minAllowedV >= maxAllowedV {
            return (topMapV + bottomMapV) * 0.5
        }
        return min(maxAllowedV, max(minAllowedV, rawCenterV))
    }

    /// Returns the clamped camera corresponding to dragging by `(deltaX, deltaY)` pixels.
    /// Keeps longitude continuous during drag so crossing the antimeridian never snaps.
    public nonisolated static func pannedCamera(
        from start: RouteMapCamera,
        deltaX: Double,
        deltaY: Double,
        viewport: RouteMapViewport
    ) -> RouteMapCamera {
        guard deltaX.isFinite, deltaY.isFinite, viewport.worldWidth > 1 else {
            return start
        }
        let startU = mercatorU(lon: start.lon)
        let startV = clampCenterV(
            mercatorV(lat: start.lat),
            height: viewport.height,
            worldWidth: viewport.worldWidth
        )
        let nextU = startU - deltaX / viewport.worldWidth
        let nextV = clampCenterV(
            startV - deltaY / viewport.worldWidth,
            height: viewport.height,
            worldWidth: viewport.worldWidth
        )
        return RouteMapCamera(
            lon: longitude(fromMercatorU: nextU),
            lat: latitude(fromMercatorV: nextV),
            zoom: start.zoom
        )
    }

    /// Returns the clamped camera corresponding to zooming by `factor` while keeping the geographic
    /// coordinate under screen pixel `(anchorX, anchorY)` pinned at the exact same pixel.
    public nonisolated static func zoomedCamera(
        from start: RouteMapCamera,
        factor: Double,
        anchorX: Double,
        anchorY: Double,
        viewport: RouteMapViewport
    ) -> RouteMapCamera {
        guard factor.isFinite, factor > 0, anchorX.isFinite, anchorY.isFinite, viewport.worldWidth > 1 else {
            return start
        }
        let nextZoom = clampedZoom(start.zoom * factor)
        guard abs(nextZoom - start.zoom) > 1e-6 else {
            return start
        }

        let offsetX = anchorX - viewport.width * 0.5
        let offsetY = anchorY - viewport.height * 0.5

        let anchorU = viewport.centerU + offsetX / viewport.worldWidth
        let anchorV = viewport.centerV + offsetY / viewport.worldWidth

        let nextWorldW = viewport.baseWorldWidth * nextZoom
        let nextCenterU = anchorU - offsetX / nextWorldW
        let rawNextCenterV = anchorV - offsetY / nextWorldW
        let clampedNextCenterV = clampCenterV(rawNextCenterV, height: viewport.height, worldWidth: nextWorldW)

        return RouteMapCamera(
            lon: longitude(fromMercatorU: nextCenterU),
            lat: latitude(fromMercatorV: clampedNextCenterV),
            zoom: nextZoom
        )
    }

    /// Computes minimal pan to bring `coordinate` inside an inset safe frame without altering zoom.
    /// Returns `nil` if the coordinate is already inside the safe frame (eliminates unnecessary camera flight).
    public nonisolated static func ensureVisibleCamera(
        for coordinate: GlobeCoordinate,
        currentCamera: RouteMapCamera,
        viewport: RouteMapViewport,
        safeInset: Double = 48.0
    ) -> RouteMapCamera? {
        guard coordinate.lon.isFinite, coordinate.lat.isFinite, viewport.worldWidth > 1 else {
            return nil
        }
        let merc = projectMercator(coordinate)
        let wrapShift = viewport.nearestWrapShift(forU: merc.u)
        let pt = viewport.screenPoint(for: merc, wrapShift: wrapShift)

        let insetX = min(safeInset, viewport.width * 0.30)
        let insetY = min(safeInset, viewport.height * 0.30)
        let minX = insetX
        let maxX = viewport.width - insetX
        let minY = max(56.0, insetY)
        let maxY = viewport.height - insetY

        var shiftX = 0.0
        if pt.x < minX {
            shiftX = minX - pt.x
        } else if pt.x > maxX {
            shiftX = maxX - pt.x
        }

        var shiftY = 0.0
        if pt.y < minY {
            shiftY = minY - pt.y
        } else if pt.y > maxY {
            shiftY = maxY - pt.y
        }

        guard abs(shiftX) > 0.5 || abs(shiftY) > 0.5 else {
            return nil
        }

        return pannedCamera(from: currentCamera, deltaX: shiftX, deltaY: shiftY, viewport: viewport)
    }

    /// Applies one restrained Chaikin corner-cutting pass (`0.22 / 0.78`) to a closed Mercator polygon
    /// so zoomed-in regional coastlines render smoothly while preserving exact landmark silhouettes.
    public nonisolated static func smoothedClosedPolygon(
        _ points: [RouteMapMercatorPoint]
    ) -> [RouteMapMercatorPoint] {
        guard points.count >= 4 else { return points }
        let open: [RouteMapMercatorPoint]
        if let first = points.first, let last = points.last, first == last {
            open = Array(points.dropLast())
        } else {
            open = points
        }
        let count = open.count
        guard count >= 3 else { return points }

        var smoothed: [RouteMapMercatorPoint] = []
        smoothed.reserveCapacity(count * 2 + 1)

        for i in 0..<count {
            let a = open[i]
            let b = open[(i + 1) % count]
            let du = b.u - a.u
            let dv = b.v - a.v
            let segLen = hypot(du, dv)
            if segLen < 0.0018 {
                smoothed.append(a)
            } else {
                let q = RouteMapMercatorPoint(
                    u: a.u + du * 0.22,
                    v: a.v + dv * 0.22
                )
                let r = RouteMapMercatorPoint(
                    u: a.u + du * 0.78,
                    v: a.v + dv * 0.78
                )
                smoothed.append(q)
                smoothed.append(r)
            }
        }
        if let first = smoothed.first {
            smoothed.append(first)
        }
        return smoothed.count >= 4 ? smoothed : points
    }

    /// Unwraps a sequence of route coordinates so every consecutive pair takes the shortest
    /// longitudinal step (`|lon[i] - lon[i-1]| <= 180`), keeping trans-Pacific routes continuous.
    public nonisolated static func unwrapRouteCoordinates(
        _ coordinates: [GlobeCoordinate]
    ) -> [GlobeCoordinate] {
        guard let first = coordinates.first else { return [] }
        var result: [GlobeCoordinate] = []
        result.reserveCapacity(coordinates.count)

        var prevLon = GlobeProjection.normalizeLongitude(first.lon)
        let firstLat = first.lat.isFinite ? min(82.0, max(-82.0, first.lat)) : 0.0
        result.append(GlobeCoordinate(lon: prevLon, lat: firstLat))

        for coord in coordinates.dropFirst() {
            let safeLon = coord.lon.isFinite ? coord.lon : prevLon
            let safeLat = coord.lat.isFinite ? min(82.0, max(-82.0, coord.lat)) : firstLat
            let delta = GlobeProjection.normalizeLongitude(safeLon - prevLon)
            let nextLon = prevLon + delta
            result.append(GlobeCoordinate(lon: nextLon, lat: safeLat))
            prevLon = nextLon
        }
        return result
    }

    /// Builds a continuous unwrapped Mercator polyline for the great-circle path between two
    /// already-unwrapped endpoints. For short or low-latitude legs whose natural Mercator arch is
    /// nearly straight, applies a restrained northward perpendicular curve so legs remain legible.
    public nonisolated static func greatCircleMercatorSamples(
        fromUnwrapped from: GlobeCoordinate,
        toUnwrapped to: GlobeCoordinate,
        steps: Int = 44,
        ensureSubtleShortHopArch: Bool = true
    ) -> [RouteMapMercatorPoint] {
        let safeSteps = max(2, steps)
        let rawSamples = GlobeProjection.slerpGreatCircle(
            from: GlobeCoordinate(lon: GlobeProjection.normalizeLongitude(from.lon), lat: from.lat),
            to: GlobeCoordinate(lon: GlobeProjection.normalizeLongitude(to.lon), lat: to.lat),
            steps: safeSteps,
            liftFactor: 0.0
        )
        guard rawSamples.count >= 2 else {
            return [projectMercator(from), projectMercator(to)]
        }

        var points: [RouteMapMercatorPoint] = []
        points.reserveCapacity(rawSamples.count)
        var runningLon = from.lon
        for (idx, sample) in rawSamples.enumerated() {
            if idx == 0 {
                points.append(RouteMapMercatorPoint(u: mercatorU(lon: from.lon), v: mercatorV(lat: from.lat)))
                continue
            }
            if idx == rawSamples.count - 1 {
                points.append(RouteMapMercatorPoint(u: mercatorU(lon: to.lon), v: mercatorV(lat: to.lat)))
                continue
            }
            let delta = GlobeProjection.normalizeLongitude(sample.lon - runningLon)
            runningLon += delta
            points.append(RouteMapMercatorPoint(u: mercatorU(lon: runningLon), v: mercatorV(lat: sample.lat)))
        }

        guard ensureSubtleShortHopArch, points.count >= 3, let start = points.first, let end = points.last else {
            return points
        }

        let du = end.u - start.u
        let dv = end.v - start.v
        let chord = hypot(du, dv)
        guard chord > 1e-5 else { return points }

        var maxDeviation = 0.0
        for pt in points {
            let cross = abs((pt.u - start.u) * dv - (pt.v - start.v) * du)
            let dev = cross / chord
            if dev > maxDeviation {
                maxDeviation = dev
            }
        }

        let naturalRatio = maxDeviation / chord
        let targetRatio = 0.115
        guard naturalRatio < targetRatio else {
            return points
        }

        var nx = -dv / chord
        var ny = du / chord
        if ny > 0 {
            nx = -nx
            ny = -ny
        } else if abs(ny) < 1e-6 && nx < 0 {
            nx = -nx
            ny = -ny
        }

        let extraRatio = targetRatio - naturalRatio
        let liftMagnitude = min(0.032, chord * extraRatio)
        let denom = Double(points.count - 1)

        return points.enumerated().map { idx, pt in
            if idx == 0 || idx == points.count - 1 {
                return pt
            }
            let t = Double(idx) / denom
            let lift = sin(.pi * t) * liftMagnitude
            let liftedV = min(bottomMapV - 0.005, max(topMapV + 0.005, pt.v + ny * lift))
            return RouteMapMercatorPoint(u: pt.u + nx * lift, v: liftedV)
        }
    }

    /// Computes ground-track shadow polyline by interpolating each arc sample 72% toward the straight chord
    /// (endpoints touch pins cleanly; mid-span floats beneath the elevated arc). The `3pt * sin(pi * t)`
    /// vertical offset is applied in screen space during path construction for zoom-invariant lift.
    public nonisolated static func groundShadowMercatorSamples(
        forArcSamples arcSamples: [RouteMapMercatorPoint]
    ) -> [RouteMapMercatorPoint] {
        guard arcSamples.count >= 2, let start = arcSamples.first, let end = arcSamples.last else {
            return arcSamples
        }
        let denom = Double(arcSamples.count - 1)
        let du = end.u - start.u
        let dv = end.v - start.v
        var result: [RouteMapMercatorPoint] = []
        result.reserveCapacity(arcSamples.count)

        for (i, pt) in arcSamples.enumerated() {
            if i == 0 || i == arcSamples.count - 1 {
                result.append(pt)
                continue
            }
            let t = Double(i) / denom
            let chordU = start.u + du * t
            let chordV = start.v + dv * t
            // 72% toward chord, 28% of elevated arc
            let su = pt.u + 0.72 * (chordU - pt.u)
            let sv = pt.v + 0.72 * (chordV - pt.v)
            result.append(RouteMapMercatorPoint(u: su, v: sv))
        }
        return result
    }

    /// Backward-compatible helper computing ground-track shadow between two unwrapped endpoints.
    public nonisolated static func groundShadowMercatorSamples(
        fromUnwrapped from: GlobeCoordinate,
        toUnwrapped to: GlobeCoordinate,
        steps: Int = 28
    ) -> [RouteMapMercatorPoint] {
        let arc = greatCircleMercatorSamples(
            fromUnwrapped: from,
            toUnwrapped: to,
            steps: steps,
            ensureSubtleShortHopArch: true
        )
        return groundShadowMercatorSamples(forArcSamples: arc)
    }

    /// Measures screen-space chord length, polyline arc length, max perpendicular arch height `h`, and apex index.
    public nonisolated static func arcScreenMetrics(
        screenPoints: [(x: Double, y: Double)]
    ) -> RouteMapArcMetrics {
        guard screenPoints.count >= 2, let first = screenPoints.first, let last = screenPoints.last else {
            return RouteMapArcMetrics(chordLengthPx: 0, arcLengthPx: 0, arcHeightPx: 0, apexIndex: 0)
        }
        let dx = last.x - first.x
        let dy = last.y - first.y
        let chord = hypot(dx, dy)

        var arcLen = 0.0
        var maxH = 0.0
        var apexIdx = screenPoints.count / 2

        for i in 1..<screenPoints.count {
            let prev = screenPoints[i - 1]
            let cur = screenPoints[i]
            arcLen += hypot(cur.x - prev.x, cur.y - prev.y)
        }

        if chord > 1e-4 {
            for (i, pt) in screenPoints.enumerated() {
                let cross = abs((pt.x - first.x) * dy - (pt.y - first.y) * dx)
                let h = cross / chord
                if h > maxH {
                    maxH = h
                    apexIdx = i
                }
            }
        }

        return RouteMapArcMetrics(
            chordLengthPx: chord,
            arcLengthPx: arcLen,
            arcHeightPx: maxH,
            apexIndex: apexIdx
        )
    }

    /// Computes a clean auto-fit camera framing all route nodes (and curved great-circle segments)
    /// inside optical-center HUD-safe insets (`top: 52`, `bottom: 20`, `sides: max(40, endpointHalfWidth + 12)`).
    public nonisolated static func autoFitCamera(
        for coordinates: [GlobeCoordinate],
        viewportWidth: Double,
        viewportHeight: Double,
        endpointLabelHalfWidth: Double = 40.0
    ) -> RouteMapCamera {
        let valid = coordinates.filter { $0.lon.isFinite && $0.lat.isFinite }
        guard !valid.isEmpty else {
            return defaultCamera
        }

        let safeW = (viewportWidth.isFinite && viewportWidth > 60) ? viewportWidth : 800.0
        let safeH = (viewportHeight.isFinite && viewportHeight > 60) ? viewportHeight : 360.0
        let baseWorldW = max(safeW, safeH / mapVSpan)

        if valid.count == 1, let single = valid.first {
            let zoom = 2.15
            let worldW = baseWorldW * zoom
            let clampedV = clampCenterV(mercatorV(lat: single.lat), height: safeH, worldWidth: worldW)
            return RouteMapCamera(
                lon: GlobeProjection.normalizeLongitude(single.lon),
                lat: latitude(fromMercatorV: clampedV),
                zoom: zoom
            )
        }

        let unwrapped = unwrapRouteCoordinates(valid)
        var allPoints: [RouteMapMercatorPoint] = unwrapped.map(projectMercator)
        for idx in 0..<(unwrapped.count - 1) {
            let arc = greatCircleMercatorSamples(
                fromUnwrapped: unwrapped[idx],
                toUnwrapped: unwrapped[idx + 1],
                steps: 20,
                ensureSubtleShortHopArch: true
            )
            allPoints.append(contentsOf: arc)
        }

        var minU = Double.greatestFiniteMagnitude
        var maxU = -Double.greatestFiniteMagnitude
        var minV = Double.greatestFiniteMagnitude
        var maxV = -Double.greatestFiniteMagnitude

        for pt in allPoints {
            if pt.u < minU { minU = pt.u }
            if pt.u > maxU { maxU = pt.u }
            if pt.v < minV { minV = pt.v }
            if pt.v > maxV { maxV = pt.v }
        }

        // HUD-safe insets (§2.8): top 52, bottom 20, sides max(40, endpointHalfWidth + 12)
        let padSide = min(safeW * 0.22, max(40.0, endpointLabelHalfWidth + 12.0))
        let padTop = 52.0
        let padBottom = 20.0
        let usableW = max(100.0, safeW - padSide * 2.0)
        // Target 68% horizontal occupancy for breathable framing while staying inside usableW
        let targetFitW = min(usableW, safeW * 0.68)
        let usableH = max(80.0, safeH - padTop - padBottom)

        let spanU = max(0.030, maxU - minU)
        let spanV = max(0.022, maxV - minV)

        let targetZoom: Double
        if spanU >= 0.88 {
            targetZoom = minZoom
        } else {
            let worldWFromX = targetFitW / spanU
            let worldWFromY = usableH / spanV
            let desiredWorldW = min(worldWFromX, worldWFromY)
            targetZoom = min(autoFitMaxZoom, max(minZoom, desiredWorldW / baseWorldW))
        }

        let finalWorldW = baseWorldW * targetZoom
        let boxCenterU = (minU + maxU) * 0.5
        let boxCenterV = (minV + maxV) * 0.5

        // Optical vertical center at ~54% height (compensates top 52 vs bottom 20 HUD)
        let verticalOffsetPx = (padBottom - padTop) * 0.5
        let compensatedV = boxCenterV + verticalOffsetPx / finalWorldW
        let clampedV = clampCenterV(compensatedV, height: safeH, worldWidth: finalWorldW)

        return RouteMapCamera(
            lon: GlobeProjection.normalizeLongitude(longitude(fromMercatorU: boxCenterU)),
            lat: latitude(fromMercatorV: clampedV),
            zoom: targetZoom
        )
    }

    /// Precomputed Web Mercator vertices and horizontal `[minU, maxU]` bounding boxes for all
    /// 39 Natural Earth 110m-grade world coastline polygons (0ms runtime conversion).
    public struct PrecomputedCoastlinePolygon: Sendable {
        public let points: [RouteMapMercatorPoint]
        public let minU: Double
        public let maxU: Double
        public let minV: Double
        public let maxV: Double

        public nonisolated init(
            points: [RouteMapMercatorPoint],
            minU: Double,
            maxU: Double,
            minV: Double,
            maxV: Double
        ) {
            self.points = points
            self.minU = minU
            self.maxU = maxU
            self.minV = minV
            self.maxV = maxV
        }
    }

    public nonisolated static let worldCoastlinesMercator: [PrecomputedCoastlinePolygon] = {
        GlobeProjection.worldCoastlines.compactMap { ring in
            guard ring.count >= 4 else { return nil }
            var pts: [RouteMapMercatorPoint] = []
            pts.reserveCapacity(ring.count)
            var minU = Double.greatestFiniteMagnitude
            var maxU = -Double.greatestFiniteMagnitude
            var minV = Double.greatestFiniteMagnitude
            var maxV = -Double.greatestFiniteMagnitude

            for coord in ring {
                let pt = projectMercator(coord)
                pts.append(pt)
                if pt.u < minU { minU = pt.u }
                if pt.u > maxU { maxU = pt.u }
                if pt.v < minV { minV = pt.v }
                if pt.v > maxV { maxV = pt.v }
            }
            return PrecomputedCoastlinePolygon(
                points: pts,
                minU: minU,
                maxU: maxU,
                minV: minV,
                maxV: maxV
            )
        }
    }()

    /// Precomputed Chaikin-smoothed coastline polygons shared identically by land tint & dot-matrix fill.
    public nonisolated static let worldSmoothedCoastlinesMercator: [PrecomputedCoastlinePolygon] = {
        worldCoastlinesMercator.map { poly in
            let smoothed = smoothedClosedPolygon(poly.points)
            return PrecomputedCoastlinePolygon(
                points: smoothed,
                minU: poly.minU,
                maxU: poly.maxU,
                minV: poly.minV,
                maxV: poly.maxV
            )
        }
    }()
}
