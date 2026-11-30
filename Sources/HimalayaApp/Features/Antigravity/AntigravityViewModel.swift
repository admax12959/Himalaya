import AppKit
import Foundation
import HimalayaCore
import HimalayaInfra

@MainActor
@Observable
public final class AntigravityViewModel {
    public enum ConfirmationKey: Hashable, Sendable {
        case rescan
        case rebuildCopy
    }

    public var discoveredApps: [DiscoveredApp]
    public var runtimeCopyExists: Bool
    public var isLaunching: Bool = false
    public var isRebuilding: Bool = false
    public var isInstallingHomebrew: Bool = false
    public var errorMessage: String? = nil
    public var activeConfirmation: ConfirmationKey? = nil
    public let homebrewAvailable: Bool

    public let proxyHub: ProxyHubViewModel
    public let paths: AppSupportPaths
    private let systemBridge: SystemBridge
    private let enableIO: Bool
    private var confirmationTask: Task<Void, Never>?

    public init(
        proxyHub: ProxyHubViewModel,
        paths: AppSupportPaths = AppSupportPaths(),
        systemBridge: SystemBridge = SystemBridge(),
        enableIO: Bool = true,
        overrideDiscoveredApps: [DiscoveredApp]? = nil,
        overrideRuntimeExists: Bool? = nil,
        overrideHomebrewAvailable: Bool? = nil
    ) {
        self.proxyHub = proxyHub
        self.paths = paths
        self.systemBridge = systemBridge
        self.enableIO = enableIO

        let apps = overrideDiscoveredApps ?? (enableIO ? AppDiscovery.discoverAntigravityApps() : [])
        self.discoveredApps = apps
        if proxyHub.config.selectedSourceAppPath == nil, let first = apps.first {
            proxyHub.config.selectedSourceAppPath = first.path
        }

        let runtimeURL = paths.runtimeAppURL(appName: "Antigravity.app")
        self.runtimeCopyExists = overrideRuntimeExists ?? (enableIO && FileManager.default.fileExists(atPath: runtimeURL.path))
        self.homebrewAvailable = overrideHomebrewAvailable ?? (enableIO && AntigravityInstaller.detectHomebrewPath() != nil)

        if enableIO {
            syncOriginalAppGuard()
        }
    }

    public var selectedApp: DiscoveredApp? {
        if let path = proxyHub.config.selectedSourceAppPath,
           let match = discoveredApps.first(where: { $0.path == path }) {
            return match
        }
        return discoveredApps.first
    }

    public var runtimeCopyPath: String {
        paths.runtimeAppURL(appName: "Antigravity.app").path
    }

    public var architectureLabel: String {
        AntigravityInstaller.currentArchitecture
    }

    public func rescanApps() {
        errorMessage = nil
        if enableIO {
            let apps = AppDiscovery.discoverAntigravityApps()
            discoveredApps = apps
            if let current = proxyHub.config.selectedSourceAppPath,
               !apps.contains(where: { $0.path == current }) {
                proxyHub.config.selectedSourceAppPath = apps.first?.path
            } else if proxyHub.config.selectedSourceAppPath == nil {
                proxyHub.config.selectedSourceAppPath = apps.first?.path
            }
            runtimeCopyExists = FileManager.default.fileExists(atPath: runtimeCopyPath)
            syncOriginalAppGuard()
        }
        flashConfirmation(.rescan)
    }

    public func selectSourceApp(_ app: DiscoveredApp) {
        proxyHub.config.selectedSourceAppPath = app.path
        syncOriginalAppGuard()
    }

    public func openOfficialDownload() {
        guard enableIO else { return }
        systemBridge.openExternalURL(AntigravityInstaller.officialDownloadURL)
    }

    public func installWithHomebrew() {
        guard enableIO, !isInstallingHomebrew else { return }
        errorMessage = nil
        isInstallingHomebrew = true
        let cfg = proxyHub.config
        Task {
            do {
                try await AntigravityInstaller.installViaHomebrew(proxyConfig: cfg)
                isInstallingHomebrew = false
                rescanApps()
            } catch {
                isInstallingHomebrew = false
                errorMessage = error.localizedDescription
            }
        }
    }

    public func rebuildRuntimeCopy() {
        guard enableIO, !isRebuilding else {
            flashConfirmation(.rebuildCopy)
            return
        }
        guard let source = selectedApp else { return }
        guard let payloads = RuntimePayloads.locateDefault() else {
            errorMessage = RuntimeBuilderError.missingPayloads.localizedDescription
            return
        }

        errorMessage = nil
        isRebuilding = true
        let builder = RuntimeBuilder(paths: paths)
        let sourceURL = source.url

        Task {
            do {
                _ = try await Task.detached(priority: .userInitiated) {
                    try builder.buildIsolatedCopy(sourceAppURL: sourceURL, payloads: payloads, targetAppName: "Antigravity.app")
                }.value
                runtimeCopyExists = true
                isRebuilding = false
                flashConfirmation(.rebuildCopy)
            } catch {
                isRebuilding = false
                errorMessage = error.localizedDescription
            }
        }
    }

    public func launchAntigravity() {
        guard enableIO, !isLaunching else { return }
        guard let source = selectedApp else { return }
        errorMessage = nil
        isLaunching = true

        let cfg = proxyHub.config
        let sourceURL = source.url
        let runtimeURL = paths.runtimeAppURL(appName: "Antigravity.app")
        let pathsCopy = paths

        Task {
            do {
                // 1. Pre-launch fail-closed gate via LaunchGateMachine
                if cfg.preLaunchGateEnabled {
                    var gate = LaunchGateMachine(maxAttempts: 3)
                    _ = gate.transition(event: .startGate(requireInternetProbe: false))

                    while case .probingSocks5 = gate.state {
                        let outcome = await ProxyHealthProbe.probeSocks5(
                            host: cfg.normalizedHost,
                            port: cfg.effectiveSocksPort,
                            timeoutMs: 1200
                        )
                        switch outcome {
                        case .reachable:
                            _ = gate.transition(event: .socks5Succeeded(requireInternetProbe: false))
                        case .httpOnlyPort:
                            _ = gate.transition(event: .socks5HttpOnlyDetected)
                        case .authRequired:
                            _ = gate.transition(event: .socks5AuthRequired)
                        case .unreachable:
                            _ = gate.transition(event: .socks5TransientFailure)
                        }
                    }

                    if case .blocked(let reason) = gate.state {
                        isLaunching = false
                        errorMessage = "Gate blocked launch: \(reason.rawValue)"
                        return
                    }
                }

                // 2. Ensure isolated runtime copy exists when in isolatedCopy mode
                if cfg.engineMode == .isolatedCopy && !FileManager.default.fileExists(atPath: runtimeURL.path) {
                    guard let payloads = RuntimePayloads.locateDefault() else {
                        throw RuntimeBuilderError.missingPayloads
                    }
                    let builder = RuntimeBuilder(paths: pathsCopy)
                    _ = try await Task.detached(priority: .userInitiated) {
                        try builder.buildIsolatedCopy(sourceAppURL: sourceURL, payloads: payloads, targetAppName: "Antigravity.app")
                    }.value
                    runtimeCopyExists = true
                }

                // 3. Prepare launch plan & spawn
                let strategy: any ProxyEngineStrategy = (cfg.engineMode == .isolatedCopy)
                    ? IsolatedCopyEngine()
                    : DirectOriginalEngine()
                let plan = try strategy.prepareLaunchPlan(
                    sourceAppURL: sourceURL,
                    runtimeAppURL: runtimeURL,
                    config: cfg,
                    paths: pathsCopy
                )

                let proc = Process()
                proc.executableURL = plan.executableURL
                proc.arguments = plan.arguments
                var env = ProcessInfo.processInfo.environment
                for (k, v) in plan.environment {
                    env[k] = v
                }
                proc.environment = env
                try proc.run()
                isLaunching = false
            } catch {
                isLaunching = false
                errorMessage = error.localizedDescription
            }
        }
    }

    public func syncOriginalAppGuard() {
        guard enableIO else { return }
        systemBridge.configureOriginalAppGuard(
            enabled: proxyHub.config.guardOriginalApp,
            originalAppPaths: discoveredApps.map(\.path),
            runtimeAppPath: runtimeCopyPath
        ) { [weak self] in
            self?.launchAntigravity()
        }
    }

    private func flashConfirmation(_ key: ConfirmationKey) {
        confirmationTask?.cancel()
        activeConfirmation = key
        confirmationTask = Task {
            try? await Task.sleep(for: .milliseconds(1200))
            guard !Task.isCancelled else { return }
            if activeConfirmation == key {
                activeConfirmation = nil
            }
        }
    }
}
