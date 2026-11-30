import AppKit
import Foundation
import HimalayaCore
import HimalayaInfra
import os
import SwiftUI

/// Fine-grained `@Observable` preferences store.
/// Each preference field is an independent stored property with equality guards so changing
/// `palette` or `autoCollapseSidebar` never invalidates unrelated scenes, menus, or views.
@MainActor
@Observable
public final class AppPreferencesController {
    private static let logger = Logger(subsystem: "dev.himalaya.macos", category: "AppPreferencesController")

    public var appearance: AppAppearance {
        didSet {
            guard appearance != oldValue else { return }
            persist()
            applyAppearanceIfNeeded()
        }
    }

    public var palette: AccentPalette {
        didSet {
            guard palette != oldValue else { return }
            persist()
        }
    }

    public var language: AppLanguage {
        didSet {
            guard language != oldValue else { return }
            persist()
        }
    }

    public var autoCollapseSidebar: Bool {
        didSet {
            guard autoCollapseSidebar != oldValue else { return }
            persist()
        }
    }

    public var menuBarEnabled: Bool {
        didSet {
            guard menuBarEnabled != oldValue else { return }
            persist()
            onMenuBarEnabledChanged?(menuBarEnabled)
        }
    }

    public var launchAtLogin: Bool {
        didSet {
            guard !isApplyingLaunchAtLogin, launchAtLogin != oldValue else { return }
            applyLaunchAtLogin(launchAtLogin)
        }
    }

    public var launchAtLoginError: String? = nil

    @ObservationIgnored public let paths: AppSupportPaths
    @ObservationIgnored public var onMenuBarEnabledChanged: ((Bool) -> Void)?

    @ObservationIgnored private let persistenceQueue = FIFOPersistenceQueue(label: "dev.himalaya.preferences.fifo")
    @ObservationIgnored private let systemBridge: SystemBridge
    @ObservationIgnored private let enableDiskPersistence: Bool
    @ObservationIgnored private var lastCommittedLaunchAtLogin: Bool
    @ObservationIgnored private var isApplyingLaunchAtLogin: Bool = false

    public init(
        paths: AppSupportPaths = AppSupportPaths(),
        systemBridge: SystemBridge = SystemBridge(),
        enableDiskPersistence: Bool = true,
        overridePreferences: AppPreferences? = nil
    ) {
        self.paths = paths
        self.systemBridge = systemBridge
        self.enableDiskPersistence = enableDiskPersistence

        // Synchronous read during init prevents first-frame theme/language flicker.
        let initial: AppPreferences
        if let overridePreferences {
            initial = overridePreferences
        } else if enableDiskPersistence, FileManager.default.fileExists(atPath: paths.preferencesURL.path) {
            do {
                initial = try AtomicFileStore.readJSON(AppPreferences.self, from: paths.preferencesURL)
            } catch {
                Self.logger.error(
                    "Failed to decode preferences at \(paths.preferencesURL.path, privacy: .public): \(error.localizedDescription, privacy: .public)"
                )
                initial = AppPreferences()
            }
        } else {
            initial = AppPreferences()
        }

        self.appearance = initial.appearance
        self.palette = initial.palette
        self.language = initial.language
        self.autoCollapseSidebar = initial.autoCollapseSidebar
        self.menuBarEnabled = initial.menuBarEnabled
        self.launchAtLogin = initial.launchAtLogin
        self.lastCommittedLaunchAtLogin = initial.launchAtLogin
    }

    /// Computed immutable snapshot for disk serialization and `--cli-status`.
    public var preferences: AppPreferences {
        AppPreferences(
            appearance: appearance,
            palette: palette,
            language: language,
            autoCollapseSidebar: autoCollapseSidebar,
            menuBarEnabled: menuBarEnabled,
            launchAtLogin: launchAtLogin
        )
    }

    public var l10n: L10n {
        L10n(language)
    }

    public var preferredColorScheme: ColorScheme? {
        switch appearance {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }

    /// Applies Launch-at-Login through `SMAppService`. On failure, rolls back `launchAtLogin`,
    /// logs via `os.Logger`, and publishes `launchAtLoginError` (zero swallowed exceptions).
    public func applyLaunchAtLogin(_ enabled: Bool) {
        guard !isApplyingLaunchAtLogin else { return }
        if enabled == lastCommittedLaunchAtLogin {
            if launchAtLogin != enabled {
                isApplyingLaunchAtLogin = true
                launchAtLogin = enabled
                isApplyingLaunchAtLogin = false
            }
            return
        }

        isApplyingLaunchAtLogin = true
        defer { isApplyingLaunchAtLogin = false }

        launchAtLoginError = nil
        launchAtLogin = enabled

        guard enableDiskPersistence else {
            lastCommittedLaunchAtLogin = enabled
            return
        }

        switch systemBridge.setLaunchAtLogin(enabled) {
        case .success:
            lastCommittedLaunchAtLogin = enabled
            persist()
        case .failure(let error):
            Self.logger.error(
                "Launch at login update (\(enabled ? "enable" : "disable", privacy: .public)) failed: \(error.localizedDescription, privacy: .public)"
            )
            launchAtLoginError = error.localizedDescription
            launchAtLogin = lastCommittedLaunchAtLogin
        }
    }

    public func applyAppearanceIfNeeded() {
        guard enableDiskPersistence else { return }
        switch appearance {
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
        let logger = Self.logger
        persistenceQueue.enqueue {
            do {
                try AtomicFileStore.writeJSON(snapshot, to: url, permissions: 0o600)
            } catch {
                logger.error(
                    "Failed to persist preferences at \(url.path, privacy: .public): \(error.localizedDescription, privacy: .public)"
                )
            }
        }
    }
}
