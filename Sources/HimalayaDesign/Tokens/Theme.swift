public import SwiftUI
public import HimalayaCore

public struct HimalayaTheme: Sendable, Equatable {
    public let palette: AccentPalette
    public let colorScheme: ColorScheme
    public let increasedContrast: Bool

    public init(
        palette: AccentPalette = .alpenglow,
        colorScheme: ColorScheme = .light,
        increasedContrast: Bool = false
    ) {
        self.palette = palette
        self.colorScheme = colorScheme
        self.increasedContrast = increasedContrast
    }

    public var isDark: Bool { colorScheme == .dark }

    public var accent: Color {
        Self.accentColor(for: palette, isDark: isDark)
    }

    public var accentForeground: Color {
        accentForeground(increasedContrast: increasedContrast)
    }

    /// Returns the primary foreground color on top of `accent`.
    /// Under dark Alpenglow (`#F5A623`) with macOS Increase Contrast enabled, switches to dark ink (`>= 8.8:1` WCAG AAA).
    public func accentForeground(increasedContrast: Bool) -> Color {
        switch palette {
        case .graphite where isDark:
            return Color(red: 0.08, green: 0.09, blue: 0.11)
        case .alpenglow where isDark && increasedContrast:
            return Color(red: 0.08, green: 0.09, blue: 0.11)
        default:
            return .white
        }
    }

    public static func accentColor(for palette: AccentPalette, isDark: Bool) -> Color {
        switch palette {
        case .alpenglow:
            return isDark
                ? Color(red: 0.961, green: 0.651, blue: 0.137) // #F5A623
                : Color(red: 0.788, green: 0.416, blue: 0.035) // #C96A09
        case .glacier:
            return isDark
                ? Color(red: 0.345, green: 0.651, blue: 1.000) // #58A6FF
                : Color(red: 0.082, green: 0.431, blue: 0.859) // #156EDB
        case .pine:
            return isDark
                ? Color(red: 0.247, green: 0.725, blue: 0.494) // #3FB97E
                : Color(red: 0.118, green: 0.525, blue: 0.345) // #1E8658
        case .graphite:
            return isDark
                ? Color(red: 0.855, green: 0.875, blue: 0.905) // #DAE0E7
                : Color(red: 0.220, green: 0.255, blue: 0.318) // #384151
        }
    }
}

public enum HimalayaColor {
    public static func canvas(_ isDark: Bool) -> Color {
        isDark
            ? Color(red: 0.075, green: 0.082, blue: 0.098)
            : Color(red: 0.965, green: 0.969, blue: 0.976)
    }

    public static func sidebarSurface(_ isDark: Bool) -> Color {
        isDark
            ? Color(red: 0.094, green: 0.102, blue: 0.122)
            : Color(red: 0.941, green: 0.947, blue: 0.957)
    }

    public static func cardSurface(_ isDark: Bool) -> Color {
        isDark
            ? Color(red: 0.118, green: 0.128, blue: 0.151)
            : Color.white
    }

    public static func controlSurface(_ isDark: Bool) -> Color {
        isDark
            ? Color(red: 0.153, green: 0.165, blue: 0.192)
            : Color(red: 0.984, green: 0.986, blue: 0.990)
    }

    /// 100% opaque hover surface pre-composited from `controlSurface` + `hoverNeutral`.
    /// Eliminates translucent dark bleed-through when hovering filled controls.
    public static func controlSurfaceHover(_ isDark: Bool) -> Color {
        isDark
            ? Color(red: 0.200, green: 0.211, blue: 0.236)
            : Color(red: 0.945, green: 0.947, blue: 0.950)
    }

    public static func inputSurface(_ isDark: Bool) -> Color {
        isDark
            ? Color(red: 0.090, green: 0.098, blue: 0.118)
            : Color(red: 0.969, green: 0.973, blue: 0.980)
    }

    public static func segmentedTrack(_ isDark: Bool) -> Color {
        isDark
            ? Color.white.opacity(0.065)
            : Color.black.opacity(0.055)
    }

    public static func selectedNeutral(_ isDark: Bool) -> Color {
        isDark
            ? Color.white.opacity(0.10)
            : Color.black.opacity(0.075)
    }

    public static func hoverNeutral(_ isDark: Bool) -> Color {
        isDark
            ? Color.white.opacity(0.055)
            : Color.black.opacity(0.04)
    }

    public static func borderSubtle(_ isDark: Bool) -> Color {
        borderSubtle(isDark, increasedContrast: false)
    }

    public static func borderSubtle(_ isDark: Bool, increasedContrast: Bool) -> Color {
        if increasedContrast {
            return isDark
                ? Color.white.opacity(0.22)
                : Color.black.opacity(0.20)
        }
        return isDark
            ? Color.white.opacity(0.085)
            : Color.black.opacity(0.075)
    }

    /// 100% opaque hairline divider between the sidebar rail and main canvas.
    /// Avoids translucent bleed-through of the underlying `NSWindow.backgroundColor` across theme transitions.
    public static func shellDivider(_ isDark: Bool) -> Color {
        isDark
            ? Color(red: 0.157, green: 0.173, blue: 0.204)
            : Color(red: 0.875, green: 0.886, blue: 0.902)
    }

    public static func borderControl(_ isDark: Bool) -> Color {
        borderControl(isDark, increasedContrast: false)
    }

    public static func borderControl(_ isDark: Bool, increasedContrast: Bool) -> Color {
        if increasedContrast {
            return isDark
                ? Color.white.opacity(0.30)
                : Color.black.opacity(0.28)
        }
        return isDark
            ? Color.white.opacity(0.13)
            : Color.black.opacity(0.12)
    }

    public static func topSpecular(_ isDark: Bool) -> Color {
        isDark
            ? Color.white.opacity(0.11)
            : Color.white.opacity(0.95)
    }

    public static func textPrimary(_ isDark: Bool) -> Color {
        isDark
            ? Color(red: 0.957, green: 0.965, blue: 0.980)
            : Color(red: 0.086, green: 0.118, blue: 0.180)
    }

    public static func textSecondary(_ isDark: Bool) -> Color {
        isDark
            ? Color(red: 0.655, green: 0.686, blue: 0.745)
            : Color(red: 0.365, green: 0.408, blue: 0.482)
    }

    public static func textTertiary(_ isDark: Bool) -> Color {
        isDark
            ? Color(red: 0.475, green: 0.510, blue: 0.575)
            : Color(red: 0.525, green: 0.565, blue: 0.635)
    }

    public static func statusGreen(_ isDark: Bool) -> Color {
        isDark
            ? Color(red: 0.251, green: 0.788, blue: 0.518)
            : Color(red: 0.114, green: 0.608, blue: 0.365)
    }

    public static func statusAmber(_ isDark: Bool) -> Color {
        isDark
            ? Color(red: 0.969, green: 0.714, blue: 0.235)
            : Color(red: 0.816, green: 0.514, blue: 0.055)
    }

    public static func statusRed(_ isDark: Bool) -> Color {
        isDark
            ? Color(red: 0.965, green: 0.412, blue: 0.412)
            : Color(red: 0.824, green: 0.196, blue: 0.224)
    }
}

private struct HimalayaThemeKey: EnvironmentKey {
    static let defaultValue = HimalayaTheme(palette: .alpenglow, colorScheme: .light)
}

extension EnvironmentValues {
    public var himalayaTheme: HimalayaTheme {
        get { self[HimalayaThemeKey.self] }
        set { self[HimalayaThemeKey.self] = newValue }
    }
}
