#!/usr/bin/env swift
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let fileManager = FileManager.default
let outputDir: URL = {
    if CommandLine.arguments.count > 1 {
        return URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
    }
    return URL(fileURLWithPath: fileManager.currentDirectoryPath, isDirectory: true)
        .appendingPathComponent("build/icons", isDirectory: true)
}()

try fileManager.createDirectory(at: outputDir, withIntermediateDirectories: true)

func savePNG(_ image: CGImage, to url: URL) throws {
    guard let destination = CGImageDestinationCreateWithURL(
        url as CFURL,
        UTType.png.identifier as CFString,
        1,
        nil
    ) else {
        throw NSError(domain: "GenerateIcon", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to create PNG destination"])
    }
    CGImageDestinationAddImage(destination, image, nil)
    guard CGImageDestinationFinalize(destination) else {
        throw NSError(domain: "GenerateIcon", code: 2, userInfo: [NSLocalizedDescriptionKey: "Failed to finalize PNG"])
    }
}

func makeContext(size: Int) -> CGContext {
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
    guard let ctx = CGContext(
        data: nil,
        width: size,
        height: size,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: colorSpace,
        bitmapInfo: bitmapInfo
    ) else {
        fatalError("Failed to create CGContext")
    }
    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)
    ctx.interpolationQuality = .high
    return ctx
}

func addSquirclePath(in ctx: CGContext, rect: CGRect) {
    let r = rect.width * 0.225
    let path = CGPath(roundedRect: rect, cornerWidth: r, cornerHeight: r, transform: nil)
    ctx.addPath(path)
}

func renderAppIcon(size: Int, isDark: Bool) -> CGImage {
    let s = CGFloat(size)
    let ctx = makeContext(size: size)
    let colorSpace = CGColorSpaceCreateDeviceRGB()

    // macOS icon margin (~8.5% inset)
    let inset = s * 0.085
    let cardRect = CGRect(x: inset, y: inset, width: s - inset * 2, height: s - inset * 2)

    ctx.saveGState()
    addSquirclePath(in: ctx, rect: cardRect)
    ctx.clip()

    // Sky background gradient (Everest North Face dawn / Alpenglow)
    let skyColors: [CGColor] = isDark
        ? [
            CGColor(srgbRed: 0.055, green: 0.082, blue: 0.145, alpha: 1.0),
            CGColor(srgbRed: 0.110, green: 0.145, blue: 0.235, alpha: 1.0),
            CGColor(srgbRed: 0.235, green: 0.165, blue: 0.145, alpha: 1.0)
        ]
        : [
            CGColor(srgbRed: 0.945, green: 0.960, blue: 0.988, alpha: 1.0),
            CGColor(srgbRed: 0.985, green: 0.955, blue: 0.915, alpha: 1.0),
            CGColor(srgbRed: 0.960, green: 0.875, blue: 0.770, alpha: 1.0)
        ]
    let skyLocations: [CGFloat] = [0.0, 0.58, 1.0]
    if let skyGradient = CGGradient(colorsSpace: colorSpace, colors: skyColors as CFArray, locations: skyLocations) {
        ctx.drawLinearGradient(
            skyGradient,
            start: CGPoint(x: cardRect.midX, y: cardRect.maxY),
            end: CGPoint(x: cardRect.midX, y: cardRect.minY),
            options: []
        )
    }

    // Warm Alpenglow radial aura behind the summit
    let auraCenter = CGPoint(x: cardRect.minX + cardRect.width * 0.56, y: cardRect.minY + cardRect.height * 0.60)
    let auraColors: [CGColor] = isDark
        ? [
            CGColor(srgbRed: 0.960, green: 0.650, blue: 0.140, alpha: 0.42),
            CGColor(srgbRed: 0.880, green: 0.410, blue: 0.070, alpha: 0.16),
            CGColor(srgbRed: 0.880, green: 0.410, blue: 0.070, alpha: 0.0)
        ]
        : [
            CGColor(srgbRed: 0.970, green: 0.620, blue: 0.180, alpha: 0.45),
            CGColor(srgbRed: 0.920, green: 0.480, blue: 0.100, alpha: 0.16),
            CGColor(srgbRed: 0.920, green: 0.480, blue: 0.100, alpha: 0.0)
        ]
    if let aura = CGGradient(colorsSpace: colorSpace, colors: auraColors as CFArray, locations: [0.0, 0.5, 1.0]) {
        ctx.drawRadialGradient(
            aura,
            startCenter: auraCenter,
            startRadius: 0,
            endCenter: auraCenter,
            endRadius: cardRect.width * 0.52,
            options: []
        )
    }

    // Helper for normalized card coordinates (0..1)
    func pt(_ nx: CGFloat, _ ny: CGFloat) -> CGPoint {
        CGPoint(x: cardRect.minX + nx * cardRect.width, y: cardRect.minY + ny * cardRect.height)
    }

    // Distant west shoulder (Changtse / West Ridge silhouette)
    let farRidge = CGMutablePath()
    farRidge.move(to: pt(0.0, 0.24))
    farRidge.addLine(to: pt(0.22, 0.46))
    farRidge.addLine(to: pt(0.37, 0.38))
    farRidge.addLine(to: pt(0.55, 0.56))
    farRidge.addLine(to: pt(0.82, 0.48))
    farRidge.addLine(to: pt(1.0, 0.34))
    farRidge.addLine(to: pt(1.0, 0.0))
    farRidge.addLine(to: pt(0.0, 0.0))
    farRidge.closeSubpath()
    ctx.setFillColor(
        isDark
            ? CGColor(srgbRed: 0.085, green: 0.115, blue: 0.185, alpha: 0.85)
            : CGColor(srgbRed: 0.200, green: 0.265, blue: 0.385, alpha: 0.38)
    )
    ctx.addPath(farRidge)
    ctx.fillPath()

    // Real Everest North Face (Rongbuk perspective): Shadowed North Face (left-center)
    let northFaceShadow = CGMutablePath()
    northFaceShadow.move(to: pt(0.04, 0.0))
    northFaceShadow.addLine(to: pt(0.26, 0.38))
    northFaceShadow.addLine(to: pt(0.41, 0.54))
    northFaceShadow.addLine(to: pt(0.52, 0.77))  // Summit
    northFaceShadow.addLine(to: pt(0.46, 0.46))  // Great Couloir ridge split
    northFaceShadow.addLine(to: pt(0.56, 0.22))
    northFaceShadow.addLine(to: pt(0.42, 0.0))
    northFaceShadow.closeSubpath()

    ctx.saveGState()
    ctx.addPath(northFaceShadow)
    ctx.clip()
    let shadowColors: [CGColor] = isDark
        ? [
            CGColor(srgbRed: 0.130, green: 0.180, blue: 0.285, alpha: 1.0),
            CGColor(srgbRed: 0.065, green: 0.095, blue: 0.165, alpha: 1.0)
        ]
        : [
            CGColor(srgbRed: 0.160, green: 0.220, blue: 0.340, alpha: 1.0),
            CGColor(srgbRed: 0.095, green: 0.135, blue: 0.220, alpha: 1.0)
        ]
    if let g = CGGradient(colorsSpace: colorSpace, colors: shadowColors as CFArray, locations: [0, 1]) {
        ctx.drawLinearGradient(g, start: pt(0.52, 0.77), end: pt(0.18, 0.05), options: [])
    }
    ctx.restoreGState()

    // Sunlit East/Northeast Ridge (Alpenglow Gold Face - right)
    let alpenglowFace = CGMutablePath()
    alpenglowFace.move(to: pt(0.52, 0.77))       // Summit
    alpenglowFace.addLine(to: pt(0.67, 0.57))    // Northeast Shoulder
    alpenglowFace.addLine(to: pt(0.79, 0.44))    // North Col spur
    alpenglowFace.addLine(to: pt(0.98, 0.12))
    alpenglowFace.addLine(to: pt(0.98, 0.0))
    alpenglowFace.addLine(to: pt(0.40, 0.0))
    alpenglowFace.addLine(to: pt(0.55, 0.22))
    alpenglowFace.addLine(to: pt(0.46, 0.46))
    alpenglowFace.closeSubpath()

    ctx.saveGState()
    ctx.addPath(alpenglowFace)
    ctx.clip()
    let goldColors: [CGColor] = [
        CGColor(srgbRed: 1.000, green: 0.875, blue: 0.560, alpha: 1.0),
        CGColor(srgbRed: 0.960, green: 0.650, blue: 0.140, alpha: 1.0),
        CGColor(srgbRed: 0.788, green: 0.415, blue: 0.035, alpha: 1.0),
        CGColor(srgbRed: 0.280, green: 0.180, blue: 0.200, alpha: 1.0)
    ]
    if let g = CGGradient(colorsSpace: colorSpace, colors: goldColors as CFArray, locations: [0.0, 0.34, 0.72, 1.0]) {
        ctx.drawLinearGradient(g, start: pt(0.52, 0.78), end: pt(0.84, 0.02), options: [])
    }
    ctx.restoreGState()

    // Crisp snow highlight facets along the North Ridge crest
    let crestHighlight = CGMutablePath()
    crestHighlight.move(to: pt(0.52, 0.77))
    crestHighlight.addLine(to: pt(0.60, 0.65))
    crestHighlight.addLine(to: pt(0.54, 0.56))
    crestHighlight.addLine(to: pt(0.46, 0.46))
    crestHighlight.closeSubpath()
    ctx.setFillColor(CGColor(srgbRed: 1.0, green: 0.965, blue: 0.880, alpha: 0.78))
    ctx.addPath(crestHighlight)
    ctx.fillPath()

    // Subtle glacier foreground base band
    let foreground = CGMutablePath()
    foreground.move(to: pt(0.0, 0.0))
    foreground.addLine(to: pt(0.0, 0.16))
    foreground.addLine(to: pt(0.32, 0.24))
    foreground.addLine(to: pt(0.62, 0.13))
    foreground.addLine(to: pt(1.0, 0.18))
    foreground.addLine(to: pt(1.0, 0.0))
    foreground.closeSubpath()
    ctx.setFillColor(
        isDark
            ? CGColor(srgbRed: 0.045, green: 0.068, blue: 0.120, alpha: 0.92)
            : CGColor(srgbRed: 0.086, green: 0.118, blue: 0.180, alpha: 0.90)
    )
    ctx.addPath(foreground)
    ctx.fillPath()

    // Top specular glass border inside squircle
    addSquirclePath(in: ctx, rect: cardRect.insetBy(dx: s * 0.004, dy: s * 0.004))
    ctx.setStrokeColor(
        isDark
            ? CGColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.16)
            : CGColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.65)
    )
    ctx.setLineWidth(max(1.0, s * 0.008))
    ctx.strokePath()

    ctx.restoreGState()
    return ctx.makeImage()!
}

func renderMenuBarTemplate(size: Int) -> CGImage {
    let s = CGFloat(size)
    let ctx = makeContext(size: size)

    func pt(_ nx: CGFloat, _ ny: CGFloat) -> CGPoint {
        CGPoint(x: nx * s, y: ny * s)
    }

    // Crisp monochrome Everest North Face silhouette for macOS menu bar template
    let mountain = CGMutablePath()
    mountain.move(to: pt(0.08, 0.20))
    mountain.addLine(to: pt(0.34, 0.54))
    mountain.addLine(to: pt(0.42, 0.48))
    mountain.addLine(to: pt(0.54, 0.82))
    mountain.addLine(to: pt(0.70, 0.56))
    mountain.addLine(to: pt(0.92, 0.20))
    mountain.closeSubpath()

    ctx.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1))
    ctx.addPath(mountain)
    ctx.fillPath()

    // Cutout ridge facet for crispness at 18px
    let ridgeCut = CGMutablePath()
    ridgeCut.move(to: pt(0.54, 0.72))
    ridgeCut.addLine(to: pt(0.47, 0.46))
    ridgeCut.addLine(to: pt(0.58, 0.34))
    ridgeCut.addLine(to: pt(0.52, 0.46))
    ridgeCut.closeSubpath()
    ctx.setBlendMode(.clear)
    ctx.addPath(ridgeCut)
    ctx.fillPath()

    return ctx.makeImage()!
}

// 1. Generate 1024px Dark & Light icons
let dark1024 = renderAppIcon(size: 1024, isDark: true)
let light1024 = renderAppIcon(size: 1024, isDark: false)
try savePNG(dark1024, to: outputDir.appendingPathComponent("Himalaya-Dark-1024.png"))
try savePNG(light1024, to: outputDir.appendingPathComponent("Himalaya-Light-1024.png"))

// 2. Generate .iconset and build Himalaya.icns
let iconsetDir = outputDir.appendingPathComponent("Himalaya.iconset", isDirectory: true)
try? fileManager.removeItem(at: iconsetDir)
try fileManager.createDirectory(at: iconsetDir, withIntermediateDirectories: true)

let iconEntries: [(String, Int)] = [
    ("icon_16x16.png", 16),
    ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32),
    ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128),
    ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256),
    ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512),
    ("icon_512x512@2x.png", 1024)
]

for (filename, px) in iconEntries {
    let img = renderAppIcon(size: px, isDark: true)
    try savePNG(img, to: iconsetDir.appendingPathComponent(filename))
}

let icnsURL = outputDir.appendingPathComponent("Himalaya.icns")
let iconutil = Process()
iconutil.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
iconutil.arguments = ["-c", "icns", iconsetDir.path, "-o", icnsURL.path]
try iconutil.run()
iconutil.waitUntilExit()
guard iconutil.terminationStatus == 0 else {
    fatalError("iconutil failed with status \(iconutil.terminationStatus)")
}
try? fileManager.removeItem(at: iconsetDir)

// 3. Generate menu bar template PNGs (18, 36, 54)
for px in [18, 36, 54] {
    let img = renderMenuBarTemplate(size: px)
    try savePNG(img, to: outputDir.appendingPathComponent("menubar-\(px).png"))
}

print("Generated icons in \(outputDir.path)")
