public import SwiftUI

/// Custom 16x16pt geometric floating prism + orbital arc mark for the Antigravity module.
public struct AntigravityModuleMark: View, Equatable {
    public let size: CGFloat
    public let isSelected: Bool

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.himalayaTheme) private var theme

    public init(size: CGFloat = 16, isSelected: Bool = false) {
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

        Canvas { ctx, sz in
            func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
                CGPoint(x: x * sz.width, y: y * sz.height)
            }
            let lw = max(1.15, sz.width * 0.075)

            // Floating upward prism (chevron/diamond)
            var prism = Path()
            prism.move(to: pt(0.50, 0.11))
            prism.addLine(to: pt(0.82, 0.72))
            prism.addLine(to: pt(0.50, 0.56))
            prism.addLine(to: pt(0.18, 0.72))
            prism.closeSubpath()

            ctx.stroke(
                prism,
                with: .color(strokeColor),
                style: StrokeStyle(lineWidth: lw, lineCap: .round, lineJoin: .round)
            )

            // Central lift spine
            var spine = Path()
            spine.move(to: pt(0.50, 0.14))
            spine.addLine(to: pt(0.50, 0.55))
            ctx.stroke(spine, with: .color(isSelected ? accentColor : strokeColor.opacity(0.75)), lineWidth: lw * 0.85)

            // Orbital gravity-defying arc beneath prism
            var arc = Path()
            arc.move(to: pt(0.18, 0.83))
            arc.addQuadCurve(to: pt(0.82, 0.83), control: pt(0.50, 0.96))
            ctx.stroke(
                arc,
                with: .color(strokeColor.opacity(0.8)),
                style: StrokeStyle(lineWidth: lw * 0.9, lineCap: .round)
            )
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}
