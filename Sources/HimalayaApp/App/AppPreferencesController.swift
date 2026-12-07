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
            onStatusBarPresentationChanged?()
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
            onStatusBarPresentationChanged?()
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

    public var logLevel: AppLogLevel {
        didSet {
            guard logLevel != oldValue else { return }
            applyLogLevelChange(from: oldValue, to: logLevel)
            onLogLevelChanged?(logLevel)
        }
    }

    public var autoCheckForUpdates: Bool {
        didSet {
            guard autoCheckForUpdates != oldValue else { return }
            persist()
            onUpdatePreferencesChanged?()
        }
    }

    public var autoDownloadUpdates: Bool {
        didSet {
            guard autoDownloadUpdates != oldValue else { return }
            persist()
            onUpdatePreferencesChanged?()
        }
    }

    public var updateProxyPolicy: AppUpdateProxyPolicy {
        didSet {
            guard updateProxyPolicy != oldValue else { return }
            persist()
            onUpdatePreferencesChanged?()
        }
    }

    public var usageRefreshInterval: UsageRefreshInterval {
        didSet {
            guard usageRefreshInterval != oldValue else { return }
            persist()
            onUsageRefreshIntervalChanged?(usageRefreshInterval)
        }
    }

    public var proxyMonitorInterval: ProxyMonitorInterval {
        didSet {
            guard proxyMonitorInterval != oldValue else { return }
            persist()
            onProxyMonitorIntervalChanged?(proxyMonitorInterval)
        }
    }

    public var muteTimezoneMismatchAlert: Bool {
        didSet {
            guard muteTimezoneMismatchAlert != oldValue else { return }
            persist()
            onMuteTimezoneMismatchAlertChanged?(muteTimezoneMismatchAlert)
        }
    }

    public var notificationsEnabled: Bool {
        didSet {
            guard !isApplyingNotificationsEnabled, notificationsEnabled != oldValue else { return }
            notificationAuthorizationError = nil
            persist()
            onNotificationsEnabledChanged?(notificationsEnabled)
        }
    }

    public var notifyOnProxyAlerts: Bool {
        didSet {
            guard notifyOnProxyAlerts != oldValue else { return }
            persist()
            onNotifyOnProxyAlertsChanged?(notifyOnProxyAlerts)
        }
    }

    public var dailyUsageBudgetUSD: Double? {
        didSet {
            let sanitized = AppPreferences.sanitizeDailyUsageBudgetUSD(dailyUsageBudgetUSD)
            if sanitized != dailyUsageBudgetUSD {
                dailyUsageBudgetUSD = sanitized
            }
            guard dailyUsageBudgetUSD != oldValue else { return }
            persist()
            onDailyUsageBudgetChanged?(dailyUsageBudgetUSD)
        }
    }

    public var launchAtLoginError: String? = nil
    public var notificationAuthorizationError: String? = nil

    @ObservationIgnored public let paths: AppSupportPaths
    @ObservationIgnored public var onMenuBarEnabledChanged: ((Bool) -> Void)?
    @ObservationIgnored public var onStatusBarPresentationChanged: (() -> Void)?
    @ObservationIgnored public var onUpdatePreferencesChanged: (() -> Void)?
    @ObservationIgnored public var onUsageRefreshIntervalChanged: ((UsageRefreshInterval) -> Void)?
    @ObservationIgnored public var onProxyMonitorIntervalChanged: ((ProxyMonitorInterval) -> Void)?
    @ObservationIgnored public var onMuteTimezoneMismatchAlertChanged: ((Bool) -> Void)?
    @ObservationIgnored public var onNotificationsEnabledChanged: ((Bool) -> Void)?
    @ObservationIgnored public var onNotifyOnProxyAlertsChanged: ((Bool) -> Void)?
    @ObservationIgnored public var onDailyUsageBudgetChanged: ((Double?) -> Void)?
    @ObservationIgnored public var onLogLevelChanged: ((AppLogLevel) -> Void)?

    public var isIOEnabled: Bool { enableDiskPersistence }

    @ObservationIgnored private let persistenceQueue = FIFOPersistenceQueue(label: "dev.himalaya.preferences.fifo")
    @ObservationIgnored private let systemBridge: any SystemBridgeControlling
    @ObservationIgnored private let enableDiskPersistence: Bool
    @ObservationIgnored private var lastCommittedLaunchAtLogin: Bool
    @ObservationIgnored private var isApplyingLaunchAtLogin: Bool = false
    @ObservationIgnored private var isApplyingNotificationsEnabled: Bool = false

    public init(
        paths: AppSupportPaths = AppSupportPaths(),
        systemBridge: any SystemBridgeControlling = SystemBridge(),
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
                    "Failed to decode preferences at \(paths.preferencesURL.path, privacy: .private): \(error.localizedDescription, privacy: .private)"
                )
                AppLogCenter.shared.error(
                    category: .storage,
                    source: "AppPreferencesController",
                    "Failed decoding preferences.json: \(error.localizedDescription)"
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
        self.logLevel = initial.logLevel
        self.autoCheckForUpdates = initial.autoCheckForUpdates
        self.autoDownloadUpdates = initial.autoDownloadUpdates
        self.updateProxyPolicy = initial.updateProxyPolicy
        self.usageRefreshInterval = initial.usageRefreshInterval
        self.proxyMonitorInterval = initial.proxyMonitorInterval
        self.muteTimezoneMismatchAlert = initial.muteTimezoneMismatchAlert
        self.notificationsEnabled = initial.notificationsEnabled
        self.notifyOnProxyAlerts = initial.notifyOnProxyAlerts
        self.dailyUsageBudgetUSD = AppPreferences.sanitizeDailyUsageBudgetUSD(initial.dailyUsageBudgetUSD)
        self.lastCommittedLaunchAtLogin = initial.launchAtLogin

        if enableDiskPersistence {
            AppLogCenter.shared.minimumLevel = initial.logLevel
        }

        if enableDiskPersistence
            && overridePreferences == nil
            && Self.isEligibleForLaunchAtLoginReconciliation(bundleURL: Bundle.main.bundleURL)
        {
            reconcileLaunchAtLoginWithSystem(persistedEnabled: initial.launchAtLogin)
        }
    }

    internal static func isEligibleForLaunchAtLoginReconciliation(
        bundleURL: URL,
        homeDirectoryURL: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> Bool {
        let standardized = bundleURL.standardizedFileURL
        guard standardized.pathExtension.lowercased() == "app" else { return false }

        let candidatePaths = [standardized.path, standardized.resolvingSymlinksInPath().path]
        for path in candidatePaths {
            if path == "/Volumes" || path.hasPrefix("/Volumes/") {
                return false
            }
            if path.contains("/AppTranslocation/") || path.contains("/.build/") || path.contains("/DerivedData/") {
                return false
            }
        }

        let userApplicationsPrefix = homeDirectoryURL
            .standardizedFileURL
            .appendingPathComponent("Applications", isDirectory: true)
            .path + "/"
        let path = standardized.path
        return path.hasPrefix("/Applications/") || path.hasPrefix(userApplicationsPrefix)
    }

    /// Computed immutable snapshot for disk serialization and `--cli-status`.
    public var preferences: AppPreferences {
        AppPreferences(
            appearance: appearance,
            palette: palette,
            language: language,
            autoCollapseSidebar: autoCollapseSidebar,
            menuBarEnabled: menuBarEnabled,
            launchAtLogin: launchAtLogin,
            logLevel: logLevel,
            autoCheckForUpdates: autoCheckForUpdates,
            autoDownloadUpdates: autoDownloadUpdates,
            updateProxyPolicy: updateProxyPolicy,
            usageRefreshInterval: usageRefreshInterval,
            proxyMonitorInterval: proxyMonitorInterval,
            muteTimezoneMismatchAlert: muteTimezoneMismatchAlert,
            notificationsEnabled: notificationsEnabled,
            notifyOnProxyAlerts: notifyOnProxyAlerts,
            dailyUsageBudgetUSD: dailyUsageBudgetUSD
        )
    }

    /// Pessimistically applies `notificationsEnabled` after verifying OS authorization via `service`.
    /// Never leaves `notificationsEnabled` stuck ON if OS permission is denied or unavailable.
    @discardableResult
    public func applyNotificationsEnabled(
        _ enabled: Bool,
        using service: any NotificationDelivering,
        deniedMessage: String
    ) async -> Bool {
        if !enabled {
            setNotificationsEnabledSilently(false, error: nil)
            persist()
            onNotificationsEnabledChanged?(false)
            return true
        }
        notificationAuthorizationError = nil
        let granted = await service.requestAuthorization()
        if granted {
            setNotificationsEnabledSilently(true, error: nil)
            persist()
            onNotificationsEnabledChanged?(true)
            return true
        }
        setNotificationsEnabledSilently(false, error: deniedMessage)
        persist()
        onNotificationsEnabledChanged?(false)
        return false
    }

    /// Rolls back `notificationsEnabled` to `false` and records an explicit OS permission error message.
    public func rollbackNotificationsPermissionDenied(message: String) {
        setNotificationsEnabledSilently(false, error: message)
        persist()
    }

    private func setNotificationsEnabledSilently(_ value: Bool, error: String?) {
        isApplyingNotificationsEnabled = true
        defer { isApplyingNotificationsEnabled = false }
        notificationAuthorizationError = error
        if notificationsEnabled != value {
            notificationsEnabled = value
        }
    }

    /// Updates the global log level, persists to `preferences.json`, and updates `AppLogCenter.shared`
    /// when disk persistence / IO is enabled.
    public func setLogLevel(_ level: AppLogLevel) {
        guard logLevel != level else { return }
        logLevel = level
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
            if enabled && !systemBridge.isLaunchAtLoginEnabled() {
                launchAtLogin = false
                lastCommittedLaunchAtLogin = false
                launchAtLoginError = launchAtLoginReconcileFailureMessage(detail: nil)
                Self.logger.warning(
                    "Launch at login registration did not reach .enabled status; resetting toggle to false"
                )
                AppLogCenter.shared.warning(
                    category: .system,
                    source: "AppPreferencesController",
                    "Launch at login remained inactive after registration attempt (requires System Settings approval)"
                )
                return
            }
            lastCommittedLaunchAtLogin = enabled
            persist()
            AppLogCenter.shared.info(
                category: .system,
                source: "AppPreferencesController",
                "Launch at login updated: enabled=\(enabled)"
            )
        case .failure(let error):
            Self.logger.error(
                "Launch at login update (\(enabled ? "enable" : "disable", privacy: .public)) failed: \(error.localizedDescription, privacy: .private)"
            )
            AppLogCenter.shared.error(
                category: .system,
                source: "AppPreferencesController",
                "Launch at login update (enabled=\(enabled)) failed: \(error.localizedDescription)"
            )
            launchAtLoginError = error.localizedDescription
            launchAtLogin = lastCommittedLaunchAtLogin
        }
    }

    /// Reconciles persisted `launchAtLogin` with `SMAppService.mainApp` inside a real `.app` bundle.
    /// Ad-hoc self-updates change the app CDHash and can silently invalidate the macOS login item;
    /// attempts one automatic re-registration and never masquerades as enabled if repair fails.
    private func reconcileLaunchAtLoginWithSystem(persistedEnabled: Bool) {
        let systemEnabled = systemBridge.isLaunchAtLoginEnabled()
        guard systemEnabled != persistedEnabled else { return }

        isApplyingLaunchAtLogin = true
        defer { isApplyingLaunchAtLogin = false }

        if persistedEnabled {
            switch systemBridge.setLaunchAtLogin(true) {
            case .success:
                if systemBridge.isLaunchAtLoginEnabled() {
                    launchAtLogin = true
                    lastCommittedLaunchAtLogin = true
                    launchAtLoginError = nil
                    Self.logger.info("Re-registered launch at login with SMAppService after status drift")
                    AppLogCenter.shared.info(
                        category: .system,
                        source: "AppPreferencesController",
                        "Launch at login re-registered automatically after SMAppService status mismatch"
                    )
                } else {
                    launchAtLogin = false
                    lastCommittedLaunchAtLogin = false
                    launchAtLoginError = launchAtLoginReconcileFailureMessage(detail: nil)
                    Self.logger.warning(
                        "Launch at login re-registration did not reach .enabled status; resetting toggle to false"
                    )
                    AppLogCenter.shared.warning(
                        category: .system,
                        source: "AppPreferencesController",
                        "Launch at login remained inactive after re-registration attempt (requires System Settings approval)"
                    )
                }
            case .failure(let error):
                launchAtLogin = false
                lastCommittedLaunchAtLogin = false
                launchAtLoginError = launchAtLoginReconcileFailureMessage(detail: error.localizedDescription)
                Self.logger.warning(
                    "Launch at login re-registration failed after status drift: \(error.localizedDescription, privacy: .private)"
                )
                AppLogCenter.shared.warning(
                    category: .system,
                    source: "AppPreferencesController",
                    "Launch at login re-registration failed after SMAppService status mismatch: \(error.localizedDescription)"
                )
            }
        } else {
            launchAtLogin = true
            lastCommittedLaunchAtLogin = true
            launchAtLoginError = nil
            Self.logger.info("Synced launch at login preference to enabled to match SMAppService status")
            AppLogCenter.shared.info(
                category: .system,
                source: "AppPreferencesController",
                "Launch at login synced to enabled from macOS SMAppService status"
            )
        }
    }

    private func launchAtLoginReconcileFailureMessage(detail: String?) -> String {
        let base: String = switch ResolvedLanguage.resolve(language) {
        case .en:
            "Launch at login could not be restored automatically after update. Please re-enable it in Settings or macOS Login Items."
        case .zhHans:
            "更新后未能自动恢复开机自启，请重新开启或在系统设置的「登录项」中允许 Himalaya。"
        case .zhHant:
            "更新後未能自動恢復開機自啟，請重新開啟或在系統設定的「登入項目」中允許 Himalaya。"
        case .ja:
            "アップデート後にログイン時の自動起動を復元できませんでした。設定または macOS のログイン項目で再度有効にしてください。"
        case .de:
            "Anmeldeobjekt konnte nach dem Update nicht automatisch wiederhergestellt werden. Bitte in den Einstellungen oder macOS-Anmeldeobjekten erneut aktivieren."
        }
        guard let detail, !detail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return base
        }
        return "\(base) (\(detail))"
    }

    private func applyLogLevelChange(from oldValue: AppLogLevel, to newValue: AppLogLevel) {
        persist()
        guard enableDiskPersistence else { return }
        if newValue <= .info {
            AppLogCenter.shared.minimumLevel = newValue
            AppLogCenter.shared.info(
                category: .app,
                source: "AppPreferencesController",
                "Global log level changed: \(oldValue.displayName) -> \(newValue.displayName)"
            )
        } else {
            if oldValue <= .info {
                AppLogCenter.shared.info(
                    category: .app,
                    source: "AppPreferencesController",
                    "Global log level changed: \(oldValue.displayName) -> \(newValue.displayName)"
                )
            }
            AppLogCenter.shared.minimumLevel = newValue
        }
    }

    public func applyAppearanceIfNeeded() {
        guard enableDiskPersistence else { return }
        let targetAppearance: NSAppearance? = switch appearance {
        case .system:
            nil
        case .light:
            NSAppearance(named: .aqua)
        case .dark:
            NSAppearance(named: .darkAqua)
        }
        NSApp?.appearance = targetAppearance
        if let windows = NSApp?.windows {
            for window in windows where !(window is NSPanel) && window.styleMask.contains(.titled) {
                if window.appearance?.name != targetAppearance?.name {
                    window.appearance = targetAppearance
                }
            }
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
                    "Failed to persist preferences at \(url.path, privacy: .private): \(error.localizedDescription, privacy: .private)"
                )
                AppLogCenter.shared.error(
                    category: .storage,
                    source: "AppPreferencesController",
                    "Failed persisting preferences.json: \(error.localizedDescription)"
                )
            }
        }
    }
}
