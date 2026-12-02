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

    @MainActor
    public static func success() {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        NSHapticFeedbackManager.defaultPerformer.perform(.levelChange, performanceTime: .now)
    }
}

// MARK: - Tactile Press Button Style (pure scale + opacity, zero subpixel offset)

public struct HimalayaPressButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var isEnabled

    public let isActive: Bool

    public nonisolated init(isActive: Bool = true) {
        self.isActive = isActive
    }

    public func makeBody(configuration: Configuration) -> some View {
        let pressed = configuration.isPressed && isEnabled && isActive
        configuration.label
            .scaleEffect((pressed && !reduceMotion) ? 0.975 : 1.0)
            .opacity(pressed ? 0.88 : 1.0)
            .animation(HimalayaMotion.press(reduceMotion: reduceMotion), value: pressed)
    }
}
