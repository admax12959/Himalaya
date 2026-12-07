import HimalayaCore
import SwiftUI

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

// MARK: - Nonisolated Vector Shapes (Zero Canvas, Zero Per-Shape Viewport Recomputation, DisplayLink-Safe)

/// Single-shape ultra-restrained 30° / 15° graticule (equator/tropics/antimeridian clutter removed per §2.2).
internal struct MapGraticuleShape: Shape {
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
internal struct MapLandFillShape: Shape {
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
            combined.addPath(unitPath, transform: CGAffineTransform(a: scale, b: 0, c: 0, d: scale, tx: tx, ty: ty))
        }
        return combined
    }
}

/// Tile-culled, geographic-anchored micro-dot matrix layer using C-level affine transforms + pan pixel quantization.
internal struct MapDotMatrixLayerShape: Shape {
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
internal struct MapGroundShadowShape: Shape {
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
                path.addLine(to: CGPoint(x: pt.x, y: pt.y + 3.0 * sin(.pi * t)))
            }
        }
        return path
    }
}

internal struct MapRoutePolylineShape: Shape {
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

internal struct MapRouteHeadDotShape: Shape {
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

        let exact = localT * Double(samples.count - 1)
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
