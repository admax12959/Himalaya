public import SwiftUI

// MARK: - Concentric Card (outer = inner + padding = 20pt, top specular hairline)

public struct ConcentricCard<Content: View>: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    private let content: Content

    public init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    public var body: some View {
        let isDark = colorScheme == .dark
        let increasedContrast = colorSchemeContrast == .increased
        let outerShape = RoundedRectangle(cornerRadius: HimalayaRadius.cardOuter, style: .continuous)

        VStack(alignment: .leading, spacing: 0) {
            content
        }
        .padding(HimalayaRadius.cardPadding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(HimalayaColor.cardSurface(isDark), in: outerShape)
        .overlay(
            outerShape
                .strokeBorder(
                    HimalayaColor.borderSubtle(isDark, increasedContrast: increasedContrast),
                    lineWidth: 1
                )
        )
        .overlay(alignment: .top) {
            Rectangle()
                .fill(HimalayaColor.topSpecular(isDark))
                .frame(height: 1)
                .padding(.horizontal, HimalayaRadius.cardOuter)
                .allowsHitTesting(false)
        }
        .shadow(
            color: Color.black.opacity(isDark ? 0.24 : 0.045),
            radius: isDark ? 8 : 6,
            x: 0,
            y: isDark ? 3 : 2
        )
    }
}

// MARK: - Semantic Section Header (Number-Free Unified Typography)

public struct HimalayaSectionHeader: View {
    @Environment(\.colorScheme) private var colorScheme

    /// Retained as an optional compatibility parameter during Wave 1 migration; decorative `01 ·` indices are never rendered.
    public let index: String?
    public let title: String

    public init(_ title: String) {
        self.index = nil
        self.title = title
    }

    public init(index: String? = nil, title: String) {
        self.index = index
        self.title = title
    }

    public var body: some View {
        let isDark = colorScheme == .dark
        Text(title)
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(HimalayaColor.textSecondary(isDark))
            .lineLimit(1)
            .truncationMode(.tail)
            .padding(.horizontal, 4)
            .padding(.bottom, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}
