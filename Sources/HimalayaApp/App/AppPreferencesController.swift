import AppKit
import Foundation
import HimalayaCore
import HimalayaInfra
import SwiftUI

@MainActor
@Observable
public final class AppPreferencesController {
    public var preferences: AppPreferences {
        didSet {
            guard preferences != oldValue else { return }
            persist()
            applyAppearanceIfNeeded()
        }
    }

    public let paths: AppSupportPaths
    private let persistenceQueue = FIFOPersistenceQueue(label: "dev.himalaya.preferences.fifo")
    private let systemBridge: SystemBridge
    private let enableDiskPersistence: Bool

    public init(
        paths: AppSupportPaths = AppSupportPaths(),
        systemBridge: SystemBridge = SystemBridge(),
        enableDiskPersistence: Bool = true,
        overridePreferences: AppPreferences? = nil
    ) {
        self.paths = paths
        self.systemBridge = systemBridge
        self.enableDiskPersistence = enableDiskPersistence

        // Synchronous read during init prevents first-frame theme/language flicker
        if let overridePreferences {
            self.preferences = overridePreferences
        } else if enableDiskPersistence,
                  let loaded = try? AtomicFileStore.readJSON(AppPreferences.self, from: paths.preferencesURL) {
            self.preferences = loaded
        } else {
            self.preferences = AppPreferences()
        }
    }

    public var l10n: L10n {
        L10n(preferences.language)
    }

    public var preferredColorScheme: ColorScheme? {
        switch preferences.appearance {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }

    public func setLaunchAtLogin(_ enabled: Bool) {
        preferences.launchAtLogin = enabled
        if enableDiskPersistence {
            _ = systemBridge.setLaunchAtLogin(enabled)
        }
    }

    public func applyAppearanceIfNeeded() {
        guard enableDiskPersistence else { return }
        switch preferences.appearance {
        case .system:
            NSApp?.appearance = nil
        case .light:
            NSApp?.appearance = NSAppearance(named: .aqua)
        case .dark:
            NSApp?.appearance = NSAppearance(named: .darkAqua)
        }
    }

    private func persist() {
        guard enableDiskPersistence else { return }
        let snapshot = preferences
        let url = paths.preferencesURL
        persistenceQueue.enqueue {
            try? AtomicFileStore.writeJSON(snapshot, to: url, permissions: 0o600)
        }
    }
}
