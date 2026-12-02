public import SwiftUI

public enum HimalayaPeakMarkStyle: Sendable, Equatable {
    case micro
    case hero
    case watermark
}

/// Frameless geometric Real Everest North Face (Alpenglow Crest) brand mark.
/// Rendered with pure `nonisolated` `Shape` paths so DisplayLink off-main rasterization never hits actor assertions.
public struct HimalayaPeakMark: View, Equatable, Sendable {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.himalayaTheme) private var theme

    public let style: HimalayaPeakMarkStyle
    public let size: CGFloat

    public nonisolated init(style: HimalayaPeakMarkStyle = .micro, size: CGFloat = 20) {
        self.style = style
        self.size = size
    }

    public nonisolated static func == (lhs: HimalayaPeakMark, rhs: HimalayaPeakMark) -> Bool {
        lhs.style == rhs.style && lhs.size == rhs.size
    }

    public var body: some View {
        let isDark = colorScheme == .dark
        let shadowColor: Color = switch style {
        case .micro, .hero:
            isDark
                ? Color(red: 0.78, green: 0.83, blue: 0.92).opacity(0.92)
                : Color(red: 0.086, green: 0.118, blue: 0.180)
        case .watermark:
            isDark ? Color.white.opacity(0.05) : Color.black.opacity(0.04)
        }
        let litColor: Color = switch style {
        case .micro, .hero:
            isDark
                ? Color(red: 0.961, green: 0.651, blue: 0.137) // #F5A623
                : Color(red: 0.788, green: 0.416, blue: 0.035) // #C96A09
        case .watermark:
            theme.accent.opacity(isDark ? 0.10 : 0.08)
        }

        ZStack {
            EverestNorthFaceShape()
                .fill(shadowColor)
            EverestAlpenglowRidgeShape()
                .fill(litColor)
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

private struct EverestNorthFaceShape: Shape {
    nonisolated func path(in rect: CGRect) -> Path {
        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: rect.minX + x * rect.width, y: rect.minY + y * rect.height)
        }

        var path = Path()
        path.move(to: pt(0.06, 0.86))
        path.addLine(to: pt(0.32, 0.48))
        path.addLine(to: pt(0.42, 0.56))
        path.addLine(to: pt(0.54, 0.16))
        path.addLine(to: pt(0.47, 0.56))
        path.addLine(to: pt(0.54, 0.86))
        path.closeSubpath()
        return path
    }
}

private struct EverestAlpenglowRidgeShape: Shape {
    nonisolated func path(in rect: CGRect) -> Path {
        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: rect.minX + x * rect.width, y: rect.minY + y * rect.height)
        }

        var path = Path()
        path.move(to: pt(0.54, 0.16))
        path.addLine(to: pt(0.71, 0.44))
        path.addLine(to: pt(0.94, 0.86))
        path.addLine(to: pt(0.52, 0.86))
        path.addLine(to: pt(0.47, 0.56))
        path.closeSubpath()
        return path
    }
}

/// Alpenglow Crest brand wordmark (`#161E2E -> #C96A09` Light, `#F8FAFC -> #F5A623` Dark).
public struct HimalayaWordmark: View, Equatable {
    @Environment(\.colorScheme) private var colorScheme

    public let fontSize: CGFloat

    public init(fontSize: CGFloat = 15) {
        self.fontSize = fontSize
    }

    public nonisolated static func == (lhs: HimalayaWordmark, rhs: HimalayaWordmark) -> Bool {
        lhs.fontSize == rhs.fontSize
    }

    public var body: some View {
        let isDark = colorScheme == .dark
        let gradient = LinearGradient(
            colors: isDark
                ? [
                    Color(red: 0.973, green: 0.980, blue: 0.988), // #F8FAFC
                    Color(red: 0.961, green: 0.651, blue: 0.137)  // #F5A623
                ]
                : [
                    Color(red: 0.086, green: 0.118, blue: 0.180), // #161E2E
                    Color(red: 0.788, green: 0.416, blue: 0.035)  // #C96A09
                ],
            startPoint: .leading,
            endPoint: .trailing
        )

        Text(verbatim: "Himalaya")
            .font(.system(size: fontSize, weight: .bold, design: .default))
            .tracking(-0.35)
            .foregroundStyle(gradient)
            .fixedSize(horizontal: true, vertical: false)
    }
}
