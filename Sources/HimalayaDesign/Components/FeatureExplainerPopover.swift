public import SwiftUI

public enum FeatureDemoKind: Sendable, Equatable {
    case preLaunchGate
    case blockUDP
    case guardOriginalApp
}

/// Progressive disclosure hover trigger that reveals a dark-surface animated mechanism popover.
public struct FeatureDemoTrigger: View {
    public let kind: FeatureDemoKind
    public let title: String
    public let subtitle: String

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.himalayaTheme) private var theme
    @State private var isHovering = false
    @State private var isPresented = false

    public init(kind: FeatureDemoKind, title: String, subtitle: String) {
        self.kind = kind
        self.title = title
        self.subtitle = subtitle
    }

    public var body: some View {
        let isDark = colorScheme == .dark

        Button {
            isPresented.toggle()
        } label: {
            HimalayaIcon("questionmark.circle", size: 13)
                .foregroundStyle(
                    isHovering || isPresented
                        ? HimalayaColor.textPrimary(isDark)
                        : HimalayaColor.textTertiary(isDark)
                )
                .frame(width: 24, height: 24)
                .frame(minWidth: HimalayaHitTarget.minimum, minHeight: HimalayaHitTarget.minimum)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .onHover { hovering in
            isHovering = hovering
            isPresented = hovering
        }
        .popover(isPresented: $isPresented, arrowEdge: .trailing) {
            FeatureDemoPopoverCard(kind: kind, title: title, subtitle: subtitle, accent: theme.accent)
        }
    }
}

private struct FeatureDemoPopoverCard: View {
    let kind: FeatureDemoKind
    let title: String
    let subtitle: String
    let accent: Color

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pulse = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Circle()
                    .fill(accent)
                    .frame(width: 7, height: 7)
                    .scaleEffect(pulse ? 1.25 : 0.9)
                Text(title)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(Color.white)
            }

            demoVisual
                .frame(height: 54)
                .frame(maxWidth: .infinity)
                .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.10), lineWidth: 1)
                )

            Text(subtitle)
                .font(.system(size: 11.5))
                .foregroundStyle(Color.white.opacity(0.75))
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .frame(width: 256)
        .background(Color(red: 0.085, green: 0.095, blue: 0.120))
        .onAppear {
            guard !reduceMotion else { return }
            withAnimation(.easeInOut(duration: 1.1).repeatForever(autoreverses: true)) {
                pulse = true
            }
        }
    }

    @ViewBuilder
    private var demoVisual: some View {
        switch kind {
        case .preLaunchGate:
            HStack(spacing: 12) {
                badge("APP", color: .white.opacity(0.85))
                Image(systemName: "arrow.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(accent)
                    .offset(x: pulse ? 2 : -2)
                badge("SOCKS5 GATE", color: accent)
                Image(systemName: "checkmark.shield.fill")
                    .font(.system(size: 13))
                    .foregroundStyle(Color(red: 0.25, green: 0.80, blue: 0.52))
            }
        case .blockUDP:
            HStack(spacing: 12) {
                badge("UDP / QUIC", color: Color(red: 0.96, green: 0.41, blue: 0.41))
                Image(systemName: "xmark.octagon.fill")
                    .font(.system(size: 13))
                    .foregroundStyle(Color(red: 0.96, green: 0.41, blue: 0.41))
                    .scaleEffect(pulse ? 1.08 : 0.95)
                badge("EACCES", color: .white.opacity(0.72))
            }
        case .guardOriginalApp:
            HStack(spacing: 10) {
                badge("ORIG", color: .white.opacity(0.65))
                Image(systemName: "arrow.triangle.2.circlepath")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(accent)
                badge("ISOLATED", color: accent)
            }
        }
    }

    private func badge(_ text: String, color: Color) -> some View {
        Text(verbatim: text)
            .font(.system(size: 10, weight: .semibold, design: .monospaced))
            .foregroundStyle(color)
            .padding(.horizontal, 7)
            .padding(.vertical, 4)
            .background(color.opacity(0.14), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
    }
}
