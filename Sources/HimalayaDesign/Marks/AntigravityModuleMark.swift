public import SwiftUI

/// Official Google Antigravity brand gradient stops for cockpit centerpiece marks.
public enum AntigravityBrandGradient {
    /// Official Google 4-color linear gradient (`#4285F4 -> #34A853 -> #FBBC05 -> #EA4335`).
    public nonisolated static var official: LinearGradient {
        LinearGradient(
            stops: [
                .init(color: Color(red: 66.0 / 255.0, green: 133.0 / 255.0, blue: 244.0 / 255.0), location: 0.00), // #4285F4
                .init(color: Color(red: 52.0 / 255.0, green: 168.0 / 255.0, blue: 83.0 / 255.0), location: 0.38),  // #34A853
                .init(color: Color(red: 251.0 / 255.0, green: 188.0 / 255.0, blue: 5.0 / 255.0), location: 0.72),  // #FBBC05
                .init(color: Color(red: 234.0 / 255.0, green: 67.0 / 255.0, blue: 53.0 / 255.0), location: 1.00)   // #EA4335
            ],
            startPoint: UnitPoint(x: 0.12, y: 0.90),
            endPoint: UnitPoint(x: 0.88, y: 0.10)
        )
    }
}

/// Official Google Antigravity soaring arch mark.
/// Supports sidebar monochrome/accent fills (`useBrandGradient: false`) and the official 4-color
/// cockpit gradient (`useBrandGradient: true`).
/// Rendered with pure `nonisolated` `Shape` paths for GPU vector caching and DisplayLink safety.
public struct AntigravityModuleMark: View, Equatable, Sendable {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.himalayaTheme) private var theme

    public let size: CGFloat
    public let isSelected: Bool
    public let useBrandGradient: Bool
    public let overrideColor: Color?

    public nonisolated init(
        size: CGFloat = 16,
        isSelected: Bool = false,
        useBrandGradient: Bool = false,
        overrideColor: Color? = nil
    ) {
        self.size = size
        self.isSelected = isSelected
        self.useBrandGradient = useBrandGradient
        self.overrideColor = overrideColor
    }

    public nonisolated static func == (lhs: AntigravityModuleMark, rhs: AntigravityModuleMark) -> Bool {
        lhs.size == rhs.size
            && lhs.isSelected == rhs.isSelected
            && lhs.useBrandGradient == rhs.useBrandGradient
            && lhs.overrideColor == rhs.overrideColor
    }

    public var body: some View {
        let isDark = colorScheme == .dark
        let fillStyle: AnyShapeStyle = if let overrideColor {
            AnyShapeStyle(overrideColor)
        } else if useBrandGradient {
            AnyShapeStyle(AntigravityBrandGradient.official)
        } else if isSelected {
            AnyShapeStyle(theme.accent)
        } else {
            AnyShapeStyle(HimalayaColor.textSecondary(isDark))
        }

        AntigravityArchShape()
            .fill(fillStyle)
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

/// Pure SwiftUI `Shape` encoding the exact 24x24 official Google Antigravity soaring arch SVG path,
/// aspect-fit centered inside any bounding `CGRect`.
public struct AntigravityArchShape: Shape, Equatable, Sendable {
    public nonisolated init() {}

    public nonisolated static func == (lhs: AntigravityArchShape, rhs: AntigravityArchShape) -> Bool {
        true
    }

    public nonisolated func path(in rect: CGRect) -> Path {
        guard rect.width > 0, rect.height > 0 else { return Path() }

        let side = min(rect.width, rect.height)
        let scale = side / 24.0
        let originX = rect.midX - side * 0.5
        let originY = rect.midY - side * 0.5

        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: originX + x * scale, y: originY + y * scale)
        }

        // Exact 24x24 SVG path:
        // M19.94 20.59
        // c1.09.82 2.73.27 1.23-1.23
        // C16.67 15 17.62 3 12.03 3
        // S7.39 15 2.89 19.36
        // c-1.64 1.64.14 2.05 1.23 1.23
        // c4.23-2.86 3.95-7.91 7.91-7.91
        // s3.68 5.05 7.91 7.91
        var path = Path()
        path.move(to: pt(19.94, 20.59))
        path.addCurve(
            to: pt(21.17, 19.36),
            control1: pt(21.03, 21.41),
            control2: pt(22.67, 20.86)
        )
        path.addCurve(
            to: pt(12.03, 3.00),
            control1: pt(16.67, 15.00),
            control2: pt(17.62, 3.00)
        )
        path.addCurve(
            to: pt(2.89, 19.36),
            control1: pt(6.44, 3.00),
            control2: pt(7.39, 15.00)
        )
        path.addCurve(
            to: pt(4.12, 20.59),
            control1: pt(1.25, 21.00),
            control2: pt(3.03, 21.41)
        )
        path.addCurve(
            to: pt(12.03, 12.68),
            control1: pt(8.35, 17.73),
            control2: pt(8.07, 12.68)
        )
        path.addCurve(
            to: pt(19.94, 20.59),
            control1: pt(15.99, 12.68),
            control2: pt(15.71, 17.73)
        )
        path.closeSubpath()
        return path
    }
}

/// Crisp rounded-terminal (`>_`) mark for the Antigravity CLI cockpit orb.
/// Rendered with pure `nonisolated` `Shape` paths for GPU vector caching and DisplayLink safety.
public struct AntigravityCLIMark: View, Equatable, Sendable {
    @Environment(\.colorScheme) private var colorScheme

    public let size: CGFloat
    public let useBrandGradient: Bool
    public let accentColor: Color?

    public nonisolated init(
        size: CGFloat = 44,
        useBrandGradient: Bool = false,
        accentColor: Color? = nil
    ) {
        self.size = size
        self.useBrandGradient = useBrandGradient
        self.accentColor = accentColor
    }

    public nonisolated static func == (lhs: AntigravityCLIMark, rhs: AntigravityCLIMark) -> Bool {
        lhs.size == rhs.size
            && lhs.useBrandGradient == rhs.useBrandGradient
            && lhs.accentColor == rhs.accentColor
    }

    public var body: some View {
        let isDark = colorScheme == .dark
        let baseColor = accentColor ?? HimalayaColor.textPrimary(isDark)
        let chevronStyle: AnyShapeStyle = useBrandGradient
            ? AnyShapeStyle(AntigravityBrandGradient.official)
            : AnyShapeStyle(baseColor)
        let lineWidth = max(1.6, size * 0.10)
        let strokeStyle = StrokeStyle(lineWidth: lineWidth, lineCap: .round, lineJoin: .round)

        ZStack {
            AntigravityTerminalChevronShape()
                .stroke(chevronStyle, style: strokeStyle)
            AntigravityTerminalUnderscoreShape()
                .stroke(baseColor.opacity(0.85), style: strokeStyle)
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// Combined pure monochrome `Shape` for the `>_` terminal glyph (24x24 viewBox, aspect-fit centered).
public struct AntigravityTerminalShape: Shape, Equatable, Sendable {
    public nonisolated init() {}

    public nonisolated static func == (lhs: AntigravityTerminalShape, rhs: AntigravityTerminalShape) -> Bool {
        true
    }

    public nonisolated func path(in rect: CGRect) -> Path {
        guard rect.width > 0, rect.height > 0 else { return Path() }
        var path = AntigravityTerminalChevronShape().path(in: rect)
        path.addPath(AntigravityTerminalUnderscoreShape().path(in: rect))
        return path
    }
}

/// Chevron prompt (`>`) sub-shape of `AntigravityCLIMark`, normalized to a 24x24 viewBox.
public struct AntigravityTerminalChevronShape: Shape, Equatable, Sendable {
    public nonisolated init() {}

    public nonisolated static func == (lhs: AntigravityTerminalChevronShape, rhs: AntigravityTerminalChevronShape) -> Bool {
        true
    }

    public nonisolated func path(in rect: CGRect) -> Path {
        guard rect.width > 0, rect.height > 0 else { return Path() }

        let side = min(rect.width, rect.height)
        let scale = side / 24.0
        let originX = rect.midX - side * 0.5
        let originY = rect.midY - side * 0.5

        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: originX + x * scale, y: originY + y * scale)
        }

        var path = Path()
        path.move(to: pt(4.0, 5.0))
        path.addLine(to: pt(10.0, 11.0))
        path.addLine(to: pt(4.0, 17.0))
        return path
    }
}

/// Cursor underscore (`_`) sub-shape of `AntigravityCLIMark`, normalized to a 24x24 viewBox.
public struct AntigravityTerminalUnderscoreShape: Shape, Equatable, Sendable {
    public nonisolated init() {}

    public nonisolated static func == (lhs: AntigravityTerminalUnderscoreShape, rhs: AntigravityTerminalUnderscoreShape) -> Bool {
        true
    }

    public nonisolated func path(in rect: CGRect) -> Path {
        guard rect.width > 0, rect.height > 0 else { return Path() }

        let side = min(rect.width, rect.height)
        let scale = side / 24.0
        let originX = rect.midX - side * 0.5
        let originY = rect.midY - side * 0.5

        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: originX + x * scale, y: originY + y * scale)
        }

        var path = Path()
        path.move(to: pt(12.0, 19.0))
        path.addLine(to: pt(20.0, 19.0))
        return path
    }
}
