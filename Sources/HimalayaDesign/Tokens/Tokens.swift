public import SwiftUI

/// Authoritative system-wide control height ladder.
/// Visual border height MUST stay strictly separated from invisible 44pt hit targets.
public enum HimalayaControlHeight {
    /// Unified visual border height for all inline & header controls (buttons, inputs, segmented controls, menus, status pills).
    public static let standard: CGFloat = 34
    /// Hero stage primary CTA only (e.g., Antigravity Hero Launch).
    public static let hero: CGFloat = 40
    /// Read-only protocol badges (SOCKS5 / HTTP / HTTPS).
    public static let badge: CGFloat = 24
    /// Minimum list row height guaranteeing 7pt vertical breathing room around every 34pt control.
    public static let rowMin: CGFloat = 48
}

public enum HimalayaHitTarget {
    /// Minimum invisible hit area around interactive controls, icon buttons, swatches, and sidebar toggles.
    public static let minimum: CGFloat = 44
}

public enum HimalayaSpacing {
    public static let xxs: CGFloat = 4
    public static let xs: CGFloat = 6
    public static let sm: CGFloat = 8
    public static let md: CGFloat = 12
    public static let lg: CGFloat = 16
    public static let xl: CGFloat = 20
    public static let xxl: CGFloat = 24
}

/// Strictly concentric radius system: `cardOuter = cardInner + cardPadding` (20 = 8 + 12).
public enum HimalayaRadius {
    public static let cardInner: CGFloat = 8
    public static let cardPadding: CGFloat = 12
    public static let cardOuter: CGFloat = 20
    public static let control: CGFloat = 9
    public static let segmentThumb: CGFloat = 6.5
    public static let badge: CGFloat = 12
}

/// Sub-250ms easeOut motion tokens (transform & opacity only).
public enum HimalayaMotion {
    public static let pressDuration: Double = 0.10
    public static let fastDuration: Double = 0.16
    public static let standardDuration: Double = 0.22

    public static func press(reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : .easeOut(duration: pressDuration)
    }

    public static func fast(reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : .easeOut(duration: fastDuration)
    }

    public static func standard(reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : .easeOut(duration: standardDuration)
    }
}

/// Unified utility SF Symbol helper (consistent `.medium` weight across the app).
public struct HimalayaIcon: View {
    public let systemName: String
    public let size: CGFloat

    public init(_ systemName: String, size: CGFloat = 13) {
        self.systemName = systemName
        self.size = size
    }

    public var body: some View {
        Image(systemName: systemName)
            .font(.system(size: size, weight: .medium))
            .symbolRenderingMode(.monochrome)
    }
}
