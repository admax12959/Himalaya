public import SwiftUI

/// Custom 16x16pt monochrome geometric latitude/longitude globe mark for the Proxy module.
public struct ProxyModuleMark: View, Equatable {
    public let size: CGFloat
    public let isSelected: Bool

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.himalayaTheme) private var theme

    public init(size: CGFloat = 16, isSelected: Bool = false) {
        self.size = size
        self.isSelected = isSelected
    }

    public nonisolated static func == (lhs: ProxyModuleMark, rhs: ProxyModuleMark) -> Bool {
        lhs.size == rhs.size && lhs.isSelected == rhs.isSelected
    }

    public var body: some View {
        let isDark = colorScheme == .dark
        let strokeColor: Color = isSelected
            ? HimalayaColor.textPrimary(isDark)
            : HimalayaColor.textSecondary(isDark)
        let accentHighlight = theme.accent.opacity(isSelected ? 0.95 : 0.0)

        Canvas { ctx, sz in
            let inset: CGFloat = 1.25
            let rect = CGRect(x: inset, y: inset, width: sz.width - inset * 2, height: sz.height - inset * 2)
            let lw = max(1.15, sz.width * 0.075)

            // Outer sphere
            ctx.stroke(Path(ellipseIn: rect), with: .color(strokeColor), lineWidth: lw)

            // Meridian ellipse
            let meridianRect = CGRect(
                x: rect.midX - rect.width * 0.25,
                y: rect.minY,
                width: rect.width * 0.50,
                height: rect.height
            )
            ctx.stroke(Path(ellipseIn: meridianRect), with: .color(strokeColor), lineWidth: lw * 0.9)

            // Equator & subtle latitude lines
            var latPath = Path()
            latPath.move(to: CGPoint(x: rect.minX + 0.4, y: rect.midY))
            latPath.addLine(to: CGPoint(x: rect.maxX - 0.4, y: rect.midY))
            latPath.move(to: CGPoint(x: rect.minX + rect.width * 0.14, y: rect.minY + rect.height * 0.26))
            latPath.addLine(to: CGPoint(x: rect.maxX - rect.width * 0.14, y: rect.minY + rect.height * 0.26))
            latPath.move(to: CGPoint(x: rect.minX + rect.width * 0.14, y: rect.maxY - rect.height * 0.26))
            latPath.addLine(to: CGPoint(x: rect.maxX - rect.width * 0.14, y: rect.maxY - rect.height * 0.26))
            ctx.stroke(latPath, with: .color(strokeColor.opacity(0.85)), lineWidth: lw * 0.85)

            if isSelected {
                let nodeDot = CGRect(x: rect.midX - 1.4, y: rect.midY - 1.4, width: 2.8, height: 2.8)
                ctx.fill(Path(ellipseIn: nodeDot), with: .color(accentHighlight))
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}
