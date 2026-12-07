public import SwiftUI

/// Custom 16x16pt monochrome geometric GPU compute die mark for the Compute module.
/// Rendered with pure `nonisolated` `Shape` paths for GPU vector caching and DisplayLink safety.
public struct ComputeModuleMark: View, Equatable, Sendable {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.himalayaTheme) private var theme

    public let size: CGFloat
    public let isSelected: Bool

    public nonisolated init(size: CGFloat = 16, isSelected: Bool = false) {
        self.size = size
        self.isSelected = isSelected
    }

    public nonisolated static func == (lhs: ComputeModuleMark, rhs: ComputeModuleMark) -> Bool {
        lhs.size == rhs.size && lhs.isSelected == rhs.isSelected
    }

    public var body: some View {
        let isDark = colorScheme == .dark
        let strokeColor: Color = isSelected
            ? HimalayaColor.textPrimary(isDark)
            : HimalayaColor.textSecondary(isDark)
        let accentHighlight = theme.accent.opacity(isSelected ? 0.95 : 0.0)
        let lineWidth = max(1.15, size * 0.075)
        let strokeStyle = StrokeStyle(lineWidth: lineWidth, lineCap: .round, lineJoin: .round)

        ZStack {
            ComputeChipFrameShape()
                .stroke(strokeColor, style: strokeStyle)
            ComputeChipPinsShape()
                .stroke(strokeColor.opacity(0.85), style: StrokeStyle(lineWidth: lineWidth * 0.9, lineCap: .round))
            ComputeChipCoreShape()
                .stroke(isSelected ? theme.accent : strokeColor.opacity(0.9), style: StrokeStyle(lineWidth: lineWidth * 0.9, lineJoin: .round))
            ComputeChipCenterDotShape()
                .fill(accentHighlight)
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

private enum ComputeMarkGeometry {
    nonisolated static func frameRect(in rect: CGRect) -> CGRect? {
        guard rect.width > 0, rect.height > 0 else { return nil }
        let side = min(rect.width, rect.height)
        let originX = rect.midX - side * 0.5
        let originY = rect.midY - side * 0.5
        return CGRect(x: originX, y: originY, width: side, height: side)
    }
}

public struct ComputeChipFrameShape: Shape, Equatable, Sendable {
    public nonisolated init() {}

    public nonisolated static func == (lhs: ComputeChipFrameShape, rhs: ComputeChipFrameShape) -> Bool {
        true
    }

    public nonisolated func path(in rect: CGRect) -> Path {
        guard let box = ComputeMarkGeometry.frameRect(in: rect) else { return Path() }
        let inset = box.width * 0.20
        let chipRect = box.insetBy(dx: inset, dy: inset)
        let radius = max(1.5, chipRect.width * 0.20)
        return Path(roundedRect: chipRect, cornerRadius: radius)
    }
}

public struct ComputeChipCoreShape: Shape, Equatable, Sendable {
    public nonisolated init() {}

    public nonisolated static func == (lhs: ComputeChipCoreShape, rhs: ComputeChipCoreShape) -> Bool {
        true
    }

    public nonisolated func path(in rect: CGRect) -> Path {
        guard let box = ComputeMarkGeometry.frameRect(in: rect) else { return Path() }
        let inset = box.width * 0.34
        let coreRect = box.insetBy(dx: inset, dy: inset)
        let radius = max(1.0, coreRect.width * 0.22)
        return Path(roundedRect: coreRect, cornerRadius: radius)
    }
}

public struct ComputeChipPinsShape: Shape, Equatable, Sendable {
    public nonisolated init() {}

    public nonisolated static func == (lhs: ComputeChipPinsShape, rhs: ComputeChipPinsShape) -> Bool {
        true
    }

    public nonisolated func path(in rect: CGRect) -> Path {
        guard let box = ComputeMarkGeometry.frameRect(in: rect) else { return Path() }
        let s = box.width
        let ox = box.minX
        let oy = box.minY

        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: ox + x * s, y: oy + y * s)
        }

        var path = Path()
        // Top pins
        path.move(to: pt(0.36, 0.08)); path.addLine(to: pt(0.36, 0.20))
        path.move(to: pt(0.64, 0.08)); path.addLine(to: pt(0.64, 0.20))
        // Bottom pins
        path.move(to: pt(0.36, 0.80)); path.addLine(to: pt(0.36, 0.92))
        path.move(to: pt(0.64, 0.80)); path.addLine(to: pt(0.64, 0.92))
        // Left pins
        path.move(to: pt(0.08, 0.36)); path.addLine(to: pt(0.20, 0.36))
        path.move(to: pt(0.08, 0.64)); path.addLine(to: pt(0.20, 0.64))
        // Right pins
        path.move(to: pt(0.80, 0.36)); path.addLine(to: pt(0.92, 0.36))
        path.move(to: pt(0.80, 0.64)); path.addLine(to: pt(0.92, 0.64))
        return path
    }
}

public struct ComputeChipCenterDotShape: Shape, Equatable, Sendable {
    public nonisolated init() {}

    public nonisolated static func == (lhs: ComputeChipCenterDotShape, rhs: ComputeChipCenterDotShape) -> Bool {
        true
    }

    public nonisolated func path(in rect: CGRect) -> Path {
        guard let box = ComputeMarkGeometry.frameRect(in: rect) else { return Path() }
        let diameter = max(2.2, box.width * 0.14)
        let dotRect = CGRect(
            x: box.midX - diameter * 0.5,
            y: box.midY - diameter * 0.5,
            width: diameter,
            height: diameter
        )
        return Path(ellipseIn: dotRect)
    }
}
