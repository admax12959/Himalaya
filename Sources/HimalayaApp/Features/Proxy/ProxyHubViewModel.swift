import Foundation
import HimalayaCore
import HimalayaDesign
import HimalayaInfra
import SwiftUI

@MainActor
@Observable
public final class ProxyHubViewModel {
    public enum OperationPhase: Equatable, Sendable {
        case idle
        case installingSingBox
        case importingLocalSingBox
        case importingNodes
        case compilingConfig
        case togglingSingBox
        case scanningExternal
        case readingSystemProxy
    }

    public enum ConfirmationKey: Hashable, Sendable {
        case statusProbe
        case systemProxy
        case autoScan
        case importNodes
        case compileConfig
    }

    public var config: ProxyConfig {
        didSet {
            guard config != oldValue else { return }
            persistConfigAndProxyEnv()
        }
    }

    public var singBoxProfile: SingBoxProfileConfig {
        didSet {
            guard singBoxProfile != oldValue else { return }
            persistSingBoxProfile()
        }
    }

    public var singBoxStatus: ManagedSingBoxStatus
    public var lastHealthReport: ProxyHealthReport?
    public var isManualProbing: Bool = false
    public var isAutoProbing: Bool = false

    public var operationPhase: OperationPhase = .idle
    public var activeConfirmation: ConfirmationKey? = nil
    public var confirmedPortBadge: String? = nil

    public var externalErrorMessage: String? = nil
    public var singBoxErrorMessage: String? = nil
    public var detectedCandidates: [DetectedProxyCandidate] = []
    public var showDetectedCandidatesPopover: Bool = false

    // Text field buffers for external proxy editing
    public var hostText: String
    public var mixedPortText: String
    public var socksPortText: String
    public var httpPortText: String
    public var httpsPortText: String

    // Text field buffer for sing-box node/subscription import
    public var nodeInputText: String

    // Sheet presentation state
    public var showTemplateEditor: Bool = false
    public var showConfigPreview: Bool = false

    // Auto-recompile queue flag
    public var pendingRecompileAfterBusy: Bool = false

    public let paths: AppSupportPaths
    public let singBoxController: ManagedSingBoxController
    private let enableIO: Bool
    private let persistenceQueue = FIFOPersistenceQueue(label: "dev.himalaya.proxy.fifo")
    private var confirmationTask: Task<Void, Never>?
    private var autoProbeTask: Task<Void, Never>?

    public init(
        paths: AppSupportPaths = AppSupportPaths(),
        enableIO: Bool = true,
        overrideConfig: ProxyConfig? = nil,
        overrideProfile: SingBoxProfileConfig? = nil,
        overrideSingBoxStatus: ManagedSingBoxStatus? = nil,
        overrideHealth: ProxyHealthReport? = nil
    ) {
        self.paths = paths
        self.singBoxController = ManagedSingBoxController(paths: paths)
        self.enableIO = enableIO

        let loadedConfig: ProxyConfig
        if let overrideConfig {
            loadedConfig = overrideConfig
        } else if enableIO,
                  let disk = try? AtomicFileStore.readJSON(ProxyConfig.self, from: paths.configURL) {
            loadedConfig = disk
        } else {
            loadedConfig = ProxyConfig()
        }

        let loadedProfile: SingBoxProfileConfig
        if let overrideProfile {
            loadedProfile = overrideProfile
        } else if enableIO,
                  let disk = try? AtomicFileStore.readJSON(SingBoxProfileConfig.self, from: paths.singBoxProfileURL) {
            loadedProfile = disk
        } else {
            loadedProfile = SingBoxProfileConfig()
        }

        self.config = loadedConfig
        self.singBoxProfile = loadedProfile
        self.hostText = loadedConfig.host
        self.mixedPortText = String(loadedConfig.mixedPort)
        self.socksPortText = String(loadedConfig.socksPort)
        self.httpPortText = String(loadedConfig.httpPort)
        self.httpsPortText = String(loadedConfig.httpsPort)
        self.nodeInputText = loadedProfile.subscriptionURL ?? loadedProfile.rawNodeInput

        self.singBoxStatus = overrideSingBoxStatus ?? ManagedSingBoxStatus(
            isInstalled: false,
            version: nil,
            isRunning: false,
            runningPID: nil,
            hasValidConfig: false,
            isLaunchAgentEnabled: false,
            isManuallyPaused: false,
            localImportCandidatePath: nil
        )
        self.lastHealthReport = overrideHealth
    }

    public func bootstrap() async {
        guard enableIO else { return }
        await refreshSingBoxStatus()
        await runAutoProbe()
    }

    public var isHealthy: Bool {
        lastHealthReport?.isHealthy == true
    }

    public var statusPillTone: StatusDotTone {
        if config.sourceMode == .managedSingBox && !singBoxStatus.isRunning {
            return .neutral
        }
        if let report = lastHealthReport {
            if report.isHealthy { return .green }
            if report.httpOnlyDetected { return .amber }
            return .red
        }
        return .neutral
    }

    public func statusPillText(l10n: L10n) -> String {
        let port = config.effectiveSocksPort
        if config.sourceMode == .managedSingBox && !singBoxStatus.isRunning {
            return "\(port) · \(l10n.statusStopped)"
        }
        if let report = lastHealthReport {
            if report.isHealthy, let ms = report.latencyMs {
                return "\(port) · \(ms) ms"
            }
            if report.httpOnlyDetected {
                return "\(port) · \(l10n.statusHTTPOnly)"
            }
            return "\(port) · \(l10n.statusOffline)"
        }
        return "\(port) · \(l10n.statusOffline)"
    }

    public func sidebarBadgeColor(isDark: Bool) -> Color? {
        if config.sourceMode == .managedSingBox && !singBoxStatus.isRunning {
            return nil
        }
        guard let report = lastHealthReport else { return nil }
        if report.isHealthy { return HimalayaColor.statusGreen(isDark) }
        if report.httpOnlyDetected { return HimalayaColor.statusAmber(isDark) }
        return HimalayaColor.statusRed(isDark)
    }

    public func switchSourceMode(to mode: ProxySourceMode) {
        guard config.sourceMode != mode else { return }
        externalErrorMessage = nil
        singBoxErrorMessage = nil
        if mode == .managedSingBox {
            config.syncManagedSingBox(port: singBoxProfile.listenPort)
            syncTextFieldsFromConfig()
        } else {
            config.sourceMode = .external
        }
        scheduleAutoProbe()
    }

    public func testProxy() {
        guard enableIO else {
            flashConfirmation(.statusProbe)
            return
        }
        isManualProbing = true
        let snapshot = config
        Task {
            let report = await ProxyHealthProbe.probe(config: snapshot)
            self.lastHealthReport = report
            self.isManualProbing = false
            if report.isHealthy {
                self.externalErrorMessage = nil
                self.flashConfirmation(.statusProbe)
            } else if report.httpOnlyDetected {
                self.externalErrorMessage = report.errorSummary
            }
        }
    }

    public func runAutoProbe() async {
        guard enableIO else { return }
        isAutoProbing = true
        let snapshot = config
        let report = await ProxyHealthProbe.probe(config: snapshot)
        self.lastHealthReport = report
        self.isAutoProbing = false
    }

    public func scheduleAutoProbe() {
        guard enableIO else { return }
        autoProbeTask?.cancel()
        autoProbeTask = Task {
            try? await Task.sleep(for: .milliseconds(180))
            guard !Task.isCancelled else { return }
            await runAutoProbe()
        }
    }

    public func flashConfirmation(_ key: ConfirmationKey, badge: String? = nil) {
        confirmationTask?.cancel()
        activeConfirmation = key
        confirmedPortBadge = badge
        confirmationTask = Task {
            try? await Task.sleep(for: .milliseconds(1200))
            guard !Task.isCancelled else { return }
            if activeConfirmation == key {
                activeConfirmation = nil
                confirmedPortBadge = nil
            }
        }
    }

    public func syncTextFieldsFromConfig() {
        hostText = config.host
        mixedPortText = String(config.mixedPort)
        socksPortText = String(config.socksPort)
        httpPortText = String(config.httpPort)
        httpsPortText = String(config.httpsPort)
    }

    private func persistConfigAndProxyEnv() {
        guard enableIO else { return }
        let cfg = config
        let cfgURL = paths.configURL
        let envURL = paths.proxyEnvURL
        persistenceQueue.enqueue {
            try? AtomicFileStore.writeJSON(cfg, to: cfgURL, permissions: 0o600)
            let envText = ProxyEnvCodec.encode(config: cfg)
            try? AtomicFileStore.writeAtomically(Data(envText.utf8), to: envURL, permissions: 0o600)
        }
    }

    private func persistSingBoxProfile() {
        guard enableIO else { return }
        let prof = singBoxProfile
        let url = paths.singBoxProfileURL
        persistenceQueue.enqueue {
            try? AtomicFileStore.writeJSON(prof, to: url, permissions: 0o600)
        }
    }
}
