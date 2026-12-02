public import SwiftUI

/// Custom 16x16pt monochrome geometric document-list mark for the global Logs module.
/// Rendered with pure `nonisolated` `Shape` paths for GPU vector caching and DisplayLink safety.
public struct LogsModuleMark: View, Equatable, Sendable {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.himalayaTheme) private var theme

    public let size: CGFloat
    public let isSelected: Bool

    public nonisolated init(size: CGFloat = 16, isSelected: Bool = false) {
        self.size = size
        self.isSelected = isSelected
    }

    public nonisolated static func == (lhs: LogsModuleMark, rhs: LogsModuleMark) -> Bool {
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
            LogsDocumentFrameShape()
                .stroke(
                    strokeColor,
                    style: StrokeStyle(lineWidth: lineWidth, lineCap: .round, lineJoin: .round)
                )
            LogsBulletDotsShape()
                .fill(isSelected ? accentColor : strokeColor.opacity(0.88))
            LogsEntryLinesShape()
                .stroke(
                    strokeColor.opacity(0.84),
                    style: StrokeStyle(lineWidth: lineWidth * 0.88, lineCap: .round)
                )
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

private struct LogsDocumentFrameShape: Shape {
    nonisolated func path(in rect: CGRect) -> Path {
        let insetX = rect.width * 0.17
        let insetY = rect.height * 0.11
        let frameRect = rect.insetBy(dx: insetX, dy: insetY)
        guard frameRect.width > 0, frameRect.height > 0 else { return Path() }
        let cornerRadius = min(rect.width, rect.height) * 0.15
        return Path(roundedRect: frameRect, cornerRadius: cornerRadius)
    }
}

private struct LogsBulletDotsShape: Shape {
    nonisolated func path(in rect: CGRect) -> Path {
        guard rect.width > 0, rect.height > 0 else { return Path() }
        let radius = max(0.75, min(rect.width, rect.height) * 0.048)
        let centerX = rect.minX + rect.width * 0.34
        let rowYs: [CGFloat] = [0.34, 0.51, 0.68]

        var path = Path()
        for ratioY in rowYs {
            let centerY = rect.minY + rect.height * ratioY
            let dotRect = CGRect(
                x: centerX - radius,
                y: centerY - radius,
                width: radius * 2,
                height: radius * 2
            )
            path.addEllipse(in: dotRect)
        }
        return path
    }
}

private struct LogsEntryLinesShape: Shape {
    nonisolated func path(in rect: CGRect) -> Path {
        guard rect.width > 0, rect.height > 0 else { return Path() }
        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: rect.minX + x * rect.width, y: rect.minY + y * rect.height)
        }

        var path = Path()
        path.move(to: pt(0.47, 0.34))
        path.addLine(to: pt(0.71, 0.34))

        path.move(to: pt(0.47, 0.51))
        path.addLine(to: pt(0.67, 0.51))

        path.move(to: pt(0.47, 0.68))
        path.addLine(to: pt(0.61, 0.68))
        return path
    }
}
