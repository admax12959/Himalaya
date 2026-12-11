public import SwiftUI

// MARK: - Unified Sheet Chrome (52pt Header + HimalayaScrollView Body + 56pt Footer)

public enum HimalayaSheetSize: Sendable, Equatable {
    /// Standard confirmation / guide sheet (`520 × 460` fixed height to eliminate macOS sheet resize flicker).
    case standard
    /// Editor / arguments / preview sheet (`600 × 580` fixed height to eliminate macOS sheet resize flicker).
    case editor
    /// Spacious master-detail catalog browser sheet (`700 × 540` fixed height, gracefully narrows to `580` on 640pt windows).
    case browser

    public var width: CGFloat {
        switch self {
        case .standard: return 520
        case .editor: return 600
        case .browser: return 700
        }
    }

    public var minWidth: CGFloat {
        switch self {
        case .standard: return 520
        case .editor: return 600
        case .browser: return 580
        }
    }

    public var height: CGFloat {
        switch self {
        case .standard: return 460
        case .editor: return 580
        case .browser: return 540
        }
    }

    public var minHeight: CGFloat { height }
    public var maxHeight: CGFloat { height }
}

public enum HimalayaSheetChromeMetrics {
    public static let headerHeight: CGFloat = 52
    public static let footerHeight: CGFloat = 56
    public static let horizontalPadding: CGFloat = 20
    public static let bodyPadding: CGFloat = 20
    public static let iconBadgeSize: CGFloat = 28
}

/// Authoritative macOS Sheet chrome ensuring deterministic fixed dimensions (zero resize flicker),
/// optional pinned subheader, `HimalayaScrollView` body, optional full-width bottom status/progress
/// strip cleanly isolated above the 56pt action footer, `.keyboardShortcut(.cancelAction)` on Close
/// & Cancel, optional close-lock (`isCloseDisabled`), and physical isolation of destructive actions.
public struct HimalayaSheetChrome<
    Subheader: View,
    BodyContent: View,
    StatusStrip: View,
    LeadingFooter: View,
    PrimaryFooter: View
>: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.himalayaTheme) private var theme

    public let title: String
    public let systemImage: String
    public let iconTone: HimalayaBadgeTone
    public let size: HimalayaSheetSize
    public let cancelTitle: String
    public let closeHelpText: String
    public let isCloseDisabled: Bool
    public let showsStatusStrip: Bool
    /// `false` hides the trailing Cancel button for pages whose footer already offers an explicit exit (Done / Back);
    /// the header close button (and its `.cancelAction` shortcut) always remains.
    public let showsCancelButton: Bool
    /// `true` wraps body content in the standard padded `HimalayaScrollView`; set `false` for master-detail sheets
    /// that manage their own independent split `HimalayaScrollView` panes.
    public let scrollsBody: Bool
    public let onClose: () -> Void

    private let subheader: Subheader
    private let bodyContent: BodyContent
    private let statusStrip: StatusStrip
    private let leadingFooter: LeadingFooter
    private let primaryFooter: PrimaryFooter

    public init(
        title: String,
        systemImage: String,
        iconTone: HimalayaBadgeTone = .accent,
        size: HimalayaSheetSize = .standard,
        cancelTitle: String = "Close",
        closeHelpText: String? = nil,
        isCloseDisabled: Bool = false,
        showsStatusStrip: Bool = true,
        showsCancelButton: Bool = true,
        scrollsBody: Bool = true,
        onClose: @escaping () -> Void,
        @ViewBuilder subheader: () -> Subheader,
        @ViewBuilder statusStrip: () -> StatusStrip,
        @ViewBuilder leadingFooter: () -> LeadingFooter,
        @ViewBuilder primaryFooter: () -> PrimaryFooter,
        @ViewBuilder content: () -> BodyContent
    ) {
        self.title = title
        self.systemImage = systemImage
        self.iconTone = iconTone
        self.size = size
        self.cancelTitle = cancelTitle
        self.closeHelpText = closeHelpText ?? cancelTitle
        self.isCloseDisabled = isCloseDisabled
        self.showsStatusStrip = showsStatusStrip
        self.showsCancelButton = showsCancelButton
        self.scrollsBody = scrollsBody
        self.onClose = onClose
        self.subheader = subheader()
        self.statusStrip = statusStrip()
        self.leadingFooter = leadingFooter()
        self.primaryFooter = primaryFooter()
        self.bodyContent = content()
    }

    public var body: some View {
        let isDark = colorScheme == .dark
        let increasedContrast = colorSchemeContrast == .increased
        let dividerColor = HimalayaColor.borderSubtle(isDark, increasedContrast: increasedContrast)
        let badgeTint = resolvedIconTint(isDark: isDark)

        VStack(spacing: 0) {
            // 52pt Header
            HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: HimalayaRadius.cardInner, style: .continuous)
                        .fill(badgeTint.opacity(isDark ? 0.18 : 0.12))
                        .overlay(
                            RoundedRectangle(cornerRadius: HimalayaRadius.cardInner, style: .continuous)
                                .strokeBorder(badgeTint.opacity(isDark ? 0.34 : 0.24), lineWidth: 1)
                                .allowsHitTesting(false)
                        )
                    HimalayaIcon(systemImage, size: 13.5)
                        .foregroundStyle(badgeTint)
                }
                .frame(
                    width: HimalayaSheetChromeMetrics.iconBadgeSize,
                    height: HimalayaSheetChromeMetrics.iconBadgeSize
                )
                .accessibilityHidden(true)

                Text(title)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(HimalayaColor.textPrimary(isDark))
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer(minLength: 8)

                HimalayaIconButton(
                    systemImage: "xmark",
                    helpText: closeHelpText,
                    isDisabled: isCloseDisabled,
                    action: handleClose
                )
                .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, HimalayaSheetChromeMetrics.horizontalPadding)
            .frame(height: HimalayaSheetChromeMetrics.headerHeight)

            Rectangle()
                .fill(dividerColor)
                .frame(height: 1)

            if Subheader.self != EmptyView.self {
                subheader
                    .padding(.horizontal, HimalayaSheetChromeMetrics.horizontalPadding)
                    .padding(.vertical, 10)
                    .frame(maxWidth: .infinity, alignment: .leading)

                Rectangle()
                    .fill(dividerColor)
                    .frame(height: 1)
            }

            if scrollsBody {
                // Body (always backed by HimalayaScrollView)
                HimalayaScrollView(.vertical, indicators: .overlay) {
                    VStack(alignment: .leading, spacing: 14) {
                        bodyContent
                    }
                    .padding(HimalayaSheetChromeMetrics.bodyPadding)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                bodyContent
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }

            if StatusStrip.self != EmptyView.self && showsStatusStrip {
                Rectangle()
                    .fill(dividerColor)
                    .frame(height: 1)

                statusStrip
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            Rectangle()
                .fill(dividerColor)
                .frame(height: 1)

            // 56pt Footer (Destructive/Auxiliary physically isolated on leading edge; Cancel + Primary trailing)
            HStack(spacing: 10) {
                if LeadingFooter.self != EmptyView.self {
                    leadingFooter
                }

                Spacer(minLength: 12)

                if showsCancelButton {
                    HimalayaSecondaryButton(
                        cancelTitle,
                        isDisabled: isCloseDisabled,
                        action: handleClose
                    )
                    .keyboardShortcut(.cancelAction)
                }

                if PrimaryFooter.self != EmptyView.self {
                    primaryFooter
                }
            }
            .padding(.horizontal, HimalayaSheetChromeMetrics.horizontalPadding)
            .frame(height: HimalayaSheetChromeMetrics.footerHeight)
        }
        .frame(
            minWidth: size.minWidth,
            idealWidth: size.width,
            maxWidth: size.width,
            minHeight: size.height,
            idealHeight: size.height,
            maxHeight: size.height
        )
        .background(HimalayaColor.canvas(isDark))
    }

    private func handleClose() {
        guard !isCloseDisabled else { return }
        onClose()
    }

    private func resolvedIconTint(isDark: Bool) -> Color {
        switch iconTone {
        case .neutral: return HimalayaColor.textSecondary(isDark)
        case .green: return HimalayaColor.statusGreen(isDark)
        case .amber: return HimalayaColor.statusAmber(isDark)
        case .red: return HimalayaColor.statusRed(isDark)
        case .accent: return theme.accent
        }
    }
}

// MARK: - Convenience Initializers

extension HimalayaSheetChrome where StatusStrip == EmptyView {
    public init(
        title: String,
        systemImage: String,
        iconTone: HimalayaBadgeTone = .accent,
        size: HimalayaSheetSize = .standard,
        cancelTitle: String = "Close",
        closeHelpText: String? = nil,
        isCloseDisabled: Bool = false,
        scrollsBody: Bool = true,
        onClose: @escaping () -> Void,
        @ViewBuilder subheader: () -> Subheader,
        @ViewBuilder leadingFooter: () -> LeadingFooter,
        @ViewBuilder primaryFooter: () -> PrimaryFooter,
        @ViewBuilder content: () -> BodyContent
    ) {
        self.init(
            title: title,
            systemImage: systemImage,
            iconTone: iconTone,
            size: size,
            cancelTitle: cancelTitle,
            closeHelpText: closeHelpText,
            isCloseDisabled: isCloseDisabled,
            showsStatusStrip: false,
            scrollsBody: scrollsBody,
            onClose: onClose,
            subheader: subheader,
            statusStrip: { EmptyView() },
            leadingFooter: leadingFooter,
            primaryFooter: primaryFooter,
            content: content
        )
    }
}

extension HimalayaSheetChrome where Subheader == EmptyView {
    public init(
        title: String,
        systemImage: String,
        iconTone: HimalayaBadgeTone = .accent,
        size: HimalayaSheetSize = .standard,
        cancelTitle: String = "Close",
        closeHelpText: String? = nil,
        isCloseDisabled: Bool = false,
        showsStatusStrip: Bool = true,
        onClose: @escaping () -> Void,
        @ViewBuilder statusStrip: () -> StatusStrip,
        @ViewBuilder leadingFooter: () -> LeadingFooter,
        @ViewBuilder primaryFooter: () -> PrimaryFooter,
        @ViewBuilder content: () -> BodyContent
    ) {
        self.init(
            title: title,
            systemImage: systemImage,
            iconTone: iconTone,
            size: size,
            cancelTitle: cancelTitle,
            closeHelpText: closeHelpText,
            isCloseDisabled: isCloseDisabled,
            showsStatusStrip: showsStatusStrip,
            onClose: onClose,
            subheader: { EmptyView() },
            statusStrip: statusStrip,
            leadingFooter: leadingFooter,
            primaryFooter: primaryFooter,
            content: content
        )
    }
}

extension HimalayaSheetChrome where Subheader == EmptyView, StatusStrip == EmptyView {
    public init(
        title: String,
        systemImage: String,
        iconTone: HimalayaBadgeTone = .accent,
        size: HimalayaSheetSize = .standard,
        cancelTitle: String = "Close",
        closeHelpText: String? = nil,
        isCloseDisabled: Bool = false,
        onClose: @escaping () -> Void,
        @ViewBuilder leadingFooter: () -> LeadingFooter,
        @ViewBuilder primaryFooter: () -> PrimaryFooter,
        @ViewBuilder content: () -> BodyContent
    ) {
        self.init(
            title: title,
            systemImage: systemImage,
            iconTone: iconTone,
            size: size,
            cancelTitle: cancelTitle,
            closeHelpText: closeHelpText,
            isCloseDisabled: isCloseDisabled,
            showsStatusStrip: false,
            onClose: onClose,
            subheader: { EmptyView() },
            statusStrip: { EmptyView() },
            leadingFooter: leadingFooter,
            primaryFooter: primaryFooter,
            content: content
        )
    }
}

extension HimalayaSheetChrome where Subheader == EmptyView, StatusStrip == EmptyView, LeadingFooter == EmptyView, PrimaryFooter == EmptyView {
    public init(
        title: String,
        systemImage: String,
        iconTone: HimalayaBadgeTone = .accent,
        size: HimalayaSheetSize = .standard,
        cancelTitle: String = "Close",
        closeHelpText: String? = nil,
        isCloseDisabled: Bool = false,
        onClose: @escaping () -> Void,
        @ViewBuilder content: () -> BodyContent
    ) {
        self.init(
            title: title,
            systemImage: systemImage,
            iconTone: iconTone,
            size: size,
            cancelTitle: cancelTitle,
            closeHelpText: closeHelpText,
            isCloseDisabled: isCloseDisabled,
            showsStatusStrip: false,
            onClose: onClose,
            subheader: { EmptyView() },
            statusStrip: { EmptyView() },
            leadingFooter: { EmptyView() },
            primaryFooter: { EmptyView() },
            content: content
        )
    }
}

extension HimalayaSheetChrome where Subheader == EmptyView, StatusStrip == EmptyView, LeadingFooter == EmptyView {
    public init(
        title: String,
        systemImage: String,
        iconTone: HimalayaBadgeTone = .accent,
        size: HimalayaSheetSize = .standard,
        cancelTitle: String = "Cancel",
        closeHelpText: String? = nil,
        isCloseDisabled: Bool = false,
        onClose: @escaping () -> Void,
        @ViewBuilder primaryFooter: () -> PrimaryFooter,
        @ViewBuilder content: () -> BodyContent
    ) {
        self.init(
            title: title,
            systemImage: systemImage,
            iconTone: iconTone,
            size: size,
            cancelTitle: cancelTitle,
            closeHelpText: closeHelpText,
            isCloseDisabled: isCloseDisabled,
            showsStatusStrip: false,
            onClose: onClose,
            subheader: { EmptyView() },
            statusStrip: { EmptyView() },
            leadingFooter: { EmptyView() },
            primaryFooter: primaryFooter,
            content: content
        )
    }
}
