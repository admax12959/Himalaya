public import SwiftUI

/// Custom 16x16pt geometric floating prism + orbital arc mark for the Antigravity module.
/// Rendered with pure `nonisolated` `Shape` paths for GPU vector caching and DisplayLink safety.
public struct AntigravityModuleMark: View, Equatable, Sendable {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.himalayaTheme) private var theme

    public let size: CGFloat
    public let isSelected: Bool

    public nonisolated init(size: CGFloat = 16, isSelected: Bool = false) {
        self.size = size
        self.isSelected = isSelected
    }

    public nonisolated static func == (lhs: AntigravityModuleMark, rhs: AntigravityModuleMark) -> Bool {
        lhs.size == rhs.size && lhs.isSelected == rhs.isSelected
    }

    public var body: some View {
        let isDark = colorScheme == .dark
        let strokeColor: Color = isSelected
            ? HimalayaColor.textPrimary(isDark)
            : HimalayaColor.textSecondary(isDark)
        let accentColor = theme.accent
        let lineWidth = max(1.15, size * 0.075)

        ZStack {
            AntigravityPrismShape()
                .stroke(
                    strokeColor,
                    style: StrokeStyle(lineWidth: lineWidth, lineCap: .round, lineJoin: .round)
                )
            AntigravitySpineShape()
                .stroke(
                    isSelected ? accentColor : strokeColor.opacity(0.75),
                    lineWidth: lineWidth * 0.85
                )
            AntigravityOrbitalArcShape()
                .stroke(
                    strokeColor.opacity(0.8),
                    style: StrokeStyle(lineWidth: lineWidth * 0.9, lineCap: .round)
                )
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

private struct AntigravityPrismShape: Shape {
    nonisolated func path(in rect: CGRect) -> Path {
        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: rect.minX + x * rect.width, y: rect.minY + y * rect.height)
        }

        var path = Path()
        path.move(to: pt(0.50, 0.11))
        path.addLine(to: pt(0.82, 0.72))
        path.addLine(to: pt(0.50, 0.56))
        path.addLine(to: pt(0.18, 0.72))
        path.closeSubpath()
        return path
    }
}

private struct AntigravitySpineShape: Shape {
    nonisolated func path(in rect: CGRect) -> Path {
        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: rect.minX + x * rect.width, y: rect.minY + y * rect.height)
        }

        var path = Path()
        path.move(to: pt(0.50, 0.14))
        path.addLine(to: pt(0.50, 0.55))
        return path
    }
}

private struct AntigravityOrbitalArcShape: Shape {
    nonisolated func path(in rect: CGRect) -> Path {
        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: rect.minX + x * rect.width, y: rect.minY + y * rect.height)
        }

        var path = Path()
        path.move(to: pt(0.18, 0.83))
        path.addQuadCurve(to: pt(0.82, 0.83), control: pt(0.50, 0.96))
        return path
    }
}
