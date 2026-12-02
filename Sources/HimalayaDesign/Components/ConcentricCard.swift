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

// MARK: - Section Header

public struct HimalayaSectionHeader: View {
    @Environment(\.colorScheme) private var colorScheme

    public let index: String
    public let title: String

    public init(index: String, title: String) {
        self.index = index
        self.title = title
    }

    public var body: some View {
        let isDark = colorScheme == .dark
        HStack(spacing: 6) {
            Text(verbatim: index)
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .foregroundStyle(HimalayaColor.textTertiary(isDark))
            Text(verbatim: "·")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(HimalayaColor.textTertiary(isDark))
            Text(title)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(HimalayaColor.textSecondary(isDark))
        }
        .padding(.horizontal, 4)
        .padding(.bottom, 8)
    }
}

// MARK: - Reserved Error Slot (legacy fixed height slot retained during transition to HimalayaErrorCardView)

public struct ReservedErrorSlot: View {
    @Environment(\.colorScheme) private var colorScheme

    public let message: String?

    public init(message: String?) {
        self.message = message
    }

    public var body: some View {
        let isDark = colorScheme == .dark
        HStack(spacing: 6) {
            if let message, !message.isEmpty {
                HimalayaIcon("exclamationmark.triangle.fill", size: 11.5)
                    .foregroundStyle(HimalayaColor.statusRed(isDark))
                    .accessibilityHidden(true)
                Text(message)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(HimalayaColor.statusRed(isDark))
                    .lineLimit(2)
            }
            Spacer(minLength: 0)
        }
        .frame(minHeight: 20, alignment: .leading)
        .padding(.horizontal, 4)
        .opacity((message?.isEmpty == false) ? 1 : 0)
    }
}
