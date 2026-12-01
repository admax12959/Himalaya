public import Foundation
import HimalayaCore
import AppKit
import ServiceManagement
import os

@MainActor
public final class SystemBridge {
    private static let logger = Logger(subsystem: "dev.himalaya.infra", category: "SystemBridge")

    private var launchObserver: (any NSObjectProtocol)?
    private var guardMachine = OriginalAppGuardMachine(safeMode: true)
    private var guardedOriginalPaths: Set<String> = []
    private var runtimeCopyPath: String?
    private var onInterceptOriginal: (@MainActor () async -> Void)?
    private var activeInterceptionTask: Task<Void, Never>?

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

    public func configureOriginalAppGuard(
        enabled: Bool,
        originalAppPaths: [String],
        runtimeAppPath: String,
        onIntercept: @escaping @MainActor () async -> Void
    ) {
        self.guardedOriginalPaths = Set(originalAppPaths.map { URL(fileURLWithPath: $0).standardizedFileURL.path })
        self.runtimeCopyPath = URL(fileURLWithPath: runtimeAppPath).standardizedFileURL.path
        self.onInterceptOriginal = onIntercept

        if enabled {
            _ = guardMachine.transition(event: .enable)
            startObservingWorkspaceLaunches()
            AppLogCenter.shared.info(
                category: .antigravity,
                source: "SystemBridge",
                "Enabled original app guard (targets=\(guardedOriginalPaths.count))"
            )
        } else {
            activeInterceptionTask?.cancel()
            activeInterceptionTask = nil
            _ = guardMachine.transition(event: .disable)
            stopObservingWorkspaceLaunches()
            AppLogCenter.shared.info(
                category: .antigravity,
                source: "SystemBridge",
                "Disabled original app guard"
            )
        }
    }

    private func startObservingWorkspaceLaunches() {
        guard launchObserver == nil else { return }
        launchObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didLaunchApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  let bundleURL = app.bundleURL?.standardizedFileURL
            else {
                return
            }
            let pid = app.processIdentifier
            let appPath = bundleURL.path
            Task { @MainActor [weak self] in
                self?.handleLaunchedApplication(pid: pid, path: appPath, runningApp: app)
            }
        }
    }

    private func stopObservingWorkspaceLaunches() {
        if let observer = launchObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            launchObserver = nil
        }
    }

    private func handleLaunchedApplication(pid: Int32, path: String, runningApp: NSRunningApplication) {
        let kind: LaunchedAppKind
        if path == Bundle.main.bundleURL.standardizedFileURL.path {
            kind = .himalayaSelf
        } else if path == runtimeCopyPath {
            kind = .himalayaRuntimeCopy
        } else if guardedOriginalPaths.contains(path) {
            kind = .originalTarget
        } else {
            kind = .unrelated
        }

        let effects = guardMachine.transition(event: .appLaunched(pid: pid, kind: kind))
        if effects.contains(.terminateOriginalAndRelaunchIsolated(pid: pid)) {
            AppLogCenter.shared.warning(
                category: .antigravity,
                source: "SystemBridge",
                "Intercepted original app launch (pid=\(pid), path=\(path)); terminating and relaunching isolated copy"
            )
            if !runningApp.terminate() {
                Self.logger.warning("Failed requesting termination of intercepted original app pid=\(pid)")
                AppLogCenter.shared.warning(
                    category: .antigravity,
                    source: "SystemBridge",
                    "Failed requesting termination of intercepted original app (pid=\(pid))"
                )
            }

            let handler = onInterceptOriginal
            activeInterceptionTask = Task { @MainActor [weak self] in
                defer {
                    if let self {
                        self.activeInterceptionTask = nil
                        _ = self.guardMachine.transition(event: .interceptionCompleted)
                    }
                }

                // Wait up to 2.0s for the original Electron app to exit and release its SingletonLock.
                let deadline = ContinuousClock.now + .seconds(2)
                while !runningApp.isTerminated && ContinuousClock.now < deadline {
                    if Task.isCancelled { return }
                    do {
                        try await Task.sleep(for: .milliseconds(50))
                    } catch {
                        return
                    }
                }

                if !runningApp.isTerminated {
                    Self.logger.warning("Intercepted original app pid=\(pid) did not terminate within 2.0s; proceeding with isolated relaunch")
                    AppLogCenter.shared.warning(
                        category: .antigravity,
                        source: "SystemBridge",
                        "Intercepted original app (pid=\(pid)) still running after 2.0s wait"
                    )
                }

                if Task.isCancelled { return }
                await handler?()
            }
        }
    }
}
