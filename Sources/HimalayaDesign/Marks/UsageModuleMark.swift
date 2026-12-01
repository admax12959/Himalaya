public import SwiftUI

/// Custom 16x16pt minimalist geometric telemetry bar-chart mark for the Usage module.
/// Rendered with pure `nonisolated` `Shape` paths for GPU vector caching and DisplayLink safety.
public struct UsageModuleMark: View, Equatable, Sendable {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.himalayaTheme) private var theme

    public let size: CGFloat
    public let isSelected: Bool

    public nonisolated init(size: CGFloat = 16, isSelected: Bool = false) {
        self.size = size
        self.isSelected = isSelected
    }

    public nonisolated static func == (lhs: UsageModuleMark, rhs: UsageModuleMark) -> Bool {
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
            UsageBaselineShape()
                .stroke(
                    strokeColor.opacity(0.82),
                    style: StrokeStyle(lineWidth: lineWidth * 0.9, lineCap: .round)
                )
            UsageSecondaryBarsShape()
                .stroke(
                    strokeColor,
                    style: StrokeStyle(lineWidth: lineWidth, lineCap: .round, lineJoin: .round)
                )
            UsagePeakBarShape()
                .stroke(
                    isSelected ? accentColor : strokeColor.opacity(0.9),
                    style: StrokeStyle(lineWidth: lineWidth, lineCap: .round, lineJoin: .round)
                )
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// Pure monochrome vector `Shape` combining the baseline and three telemetry columns of `UsageModuleMark`.
public struct UsageModuleMarkShape: Shape, Equatable, Sendable {
    public nonisolated init() {}

    public nonisolated func path(in rect: CGRect) -> Path {
        guard rect.width > 0, rect.height > 0 else { return Path() }
        var path = UsageBaselineShape().path(in: rect)
        path.addPath(UsageSecondaryBarsShape().path(in: rect))
        path.addPath(UsagePeakBarShape().path(in: rect))
        return path
    }
}

private enum UsageBarGeometry {
    nonisolated static func columnRect(
        in rect: CGRect,
        centerX: CGFloat,
        topY: CGFloat,
        bottomY: CGFloat,
        widthRatio: CGFloat = 0.16
    ) -> CGRect? {
        let width = rect.width * widthRatio
        let height = rect.height * (bottomY - topY)
        guard width > 0, height > 0 else { return nil }
        return CGRect(
            x: rect.minX + centerX * rect.width - width / 2,
            y: rect.minY + topY * rect.height,
            width: width,
            height: height
        )
    }
}

private struct UsageBaselineShape: Shape {
    nonisolated func path(in rect: CGRect) -> Path {
        guard rect.width > 0, rect.height > 0 else { return Path() }
        var path = Path()
        let y = rect.minY + rect.height * 0.85
        path.move(to: CGPoint(x: rect.minX + rect.width * 0.12, y: y))
        path.addLine(to: CGPoint(x: rect.minX + rect.width * 0.88, y: y))
        return path
    }
}

private struct UsageSecondaryBarsShape: Shape {
    nonisolated func path(in rect: CGRect) -> Path {
        guard rect.width > 0, rect.height > 0 else { return Path() }
        let cornerRadius = min(rect.width, rect.height) * 0.045
        var path = Path()

        if let leftBar = UsageBarGeometry.columnRect(in: rect, centerX: 0.25, topY: 0.48, bottomY: 0.74) {
            path.addRoundedRect(in: leftBar, cornerSize: CGSize(width: cornerRadius, height: cornerRadius))
        }
        if let midBar = UsageBarGeometry.columnRect(in: rect, centerX: 0.50, topY: 0.34, bottomY: 0.74) {
            path.addRoundedRect(in: midBar, cornerSize: CGSize(width: cornerRadius, height: cornerRadius))
        }
        return path
    }
}

private struct UsagePeakBarShape: Shape {
    nonisolated func path(in rect: CGRect) -> Path {
        guard rect.width > 0, rect.height > 0 else { return Path() }
        let cornerRadius = min(rect.width, rect.height) * 0.045
        var path = Path()

        if let peakBar = UsageBarGeometry.columnRect(in: rect, centerX: 0.75, topY: 0.16, bottomY: 0.74) {
            path.addRoundedRect(in: peakBar, cornerSize: CGSize(width: cornerRadius, height: cornerRadius))
        }
        return path
    }
}
