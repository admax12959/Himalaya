public import SwiftUI

/// Custom 16x16pt monochrome geometric terminal & log stream mark for the global Logs module.
/// Rendered with pure `nonisolated` `Shape` paths for GPU vector caching and DisplayLink safety.
public struct LogsModuleMark: View, Equatable, Sendable {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.himalayaTheme) private var theme

    public let size: CGFloat
    public let isSelected: Bool

    public init(size: CGFloat = 16, isSelected: Bool = false) {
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
            LogsFrameShape()
                .stroke(
                    strokeColor,
                    style: StrokeStyle(lineWidth: lineWidth, lineCap: .round, lineJoin: .round)
                )
            LogsPromptChevronShape()
                .stroke(
                    isSelected ? accentColor : strokeColor.opacity(0.85),
                    style: StrokeStyle(lineWidth: lineWidth * 0.92, lineCap: .round, lineJoin: .round)
                )
            LogsStreamLinesShape()
                .stroke(
                    strokeColor.opacity(0.82),
                    style: StrokeStyle(lineWidth: lineWidth * 0.88, lineCap: .round)
                )
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

private struct LogsFrameShape: Shape {
    nonisolated func path(in rect: CGRect) -> Path {
        let insetX = rect.width * 0.11
        let insetY = rect.height * 0.14
        let frameRect = rect.insetBy(dx: insetX, dy: insetY)
        guard frameRect.width > 0, frameRect.height > 0 else { return Path() }
        let cornerRadius = min(rect.width, rect.height) * 0.16
        return Path(roundedRect: frameRect, cornerRadius: cornerRadius)
    }
}

private struct LogsPromptChevronShape: Shape {
    nonisolated func path(in rect: CGRect) -> Path {
        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: rect.minX + x * rect.width, y: rect.minY + y * rect.height)
        }

        var path = Path()
        path.move(to: pt(0.28, 0.34))
        path.addLine(to: pt(0.41, 0.45))
        path.addLine(to: pt(0.28, 0.56))
        return path
    }
}

private struct LogsStreamLinesShape: Shape {
    nonisolated func path(in rect: CGRect) -> Path {
        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: rect.minX + x * rect.width, y: rect.minY + y * rect.height)
        }

        var path = Path()
        path.move(to: pt(0.52, 0.45))
        path.addLine(to: pt(0.73, 0.45))
        path.move(to: pt(0.28, 0.68))
        path.addLine(to: pt(0.65, 0.68))
        return path
    }
}
