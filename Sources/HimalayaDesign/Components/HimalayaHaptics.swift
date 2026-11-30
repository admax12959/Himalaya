public import SwiftUI
import AppKit

// MARK: - Native macOS Haptics

public enum HimalayaHaptics {
    @MainActor
    public static func tap() {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .now)
    }

    @MainActor
    public static func snap() {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
    }
}

// MARK: - Tactile Press Button Style (transform + opacity only, NO .brightness)

public struct HimalayaPressButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init() {}

    public func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.965 : 1.0)
            .offset(y: configuration.isPressed ? 0.75 : 0.0)
            .opacity(configuration.isPressed ? 0.86 : 1.0)
            .animation(HimalayaMotion.press(reduceMotion: reduceMotion), value: configuration.isPressed)
    }
}
