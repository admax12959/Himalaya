public import Foundation
import HimalayaCore
import AppKit
import ServiceManagement
import os

@MainActor
public protocol SystemBridgeControlling: Sendable {
    @discardableResult
    func setLaunchAtLogin(_ enabled: Bool) -> Result<Void, any Error>
    func isLaunchAtLoginEnabled() -> Bool
    func revealInFinder(_ url: URL)
    func openExternalURL(_ url: URL)
}

@MainActor
public final class SystemBridge: SystemBridgeControlling {
    private static let logger = Logger(subsystem: "dev.himalaya.infra", category: "SystemBridge")

    public init() {}

    /// Registers or unregisters `SMAppService.mainApp` as a login item and returns a structured `Result`
    /// while logging failures via `os.Logger` (never silently swallows `SMAppService` errors).
    @discardableResult
    public func setLaunchAtLogin(_ enabled: Bool) -> Result<Void, any Error> {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            AppLogCenter.shared.info(
                category: .system,
                source: "SystemBridge",
                "Launch at login \(enabled ? "enabled" : "disabled")"
            )
            return .success(())
        } catch {
            Self.logger.error(
                "SMAppService.mainApp \(enabled ? "register" : "unregister", privacy: .public) failed: \(error.localizedDescription, privacy: .public)"
            )
            AppLogCenter.shared.error(
                category: .system,
                source: "SystemBridge",
                "SMAppService.mainApp \(enabled ? "register" : "unregister") failed: \(error.localizedDescription)"
            )
            return .failure(error)
        }
    }

    public func isLaunchAtLoginEnabled() -> Bool {
        SMAppService.mainApp.status == .enabled
    }

    public func revealInFinder(_ url: URL) {
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    public func openExternalURL(_ url: URL) {
        NSWorkspace.shared.open(url)
    }
}
