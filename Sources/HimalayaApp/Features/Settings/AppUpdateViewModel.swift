import AppKit
import Foundation
import HimalayaCore
import HimalayaDesign
import HimalayaInfra
import os

/// Resolved outbound route decision for update checks and downloads.
public enum ResolvedUpdateNetworkRoute: Sendable, Equatable {
    case route(HTTPProxyRoute)
    case blockedFailClosed
}

@MainActor
@Observable
public final class AppUpdateViewModel {
    private nonisolated static let logger = Logger(subsystem: "dev.himalaya.app", category: "AppUpdateViewModel")

    // MARK: - Observable State (Fine-Grained to Prevent Progress-Driven Root Redraws)

    public private(set) var machine: AppUpdateMachine = AppUpdateMachine()
    /// Stored separately with equality guard so `MainWorkspaceRootView` never re-renders on download progress ticks.
    public private(set) var sidebarBadgeTone: StatusDotTone? = nil
    /// Monotonic download/stage progress `[0.0, 1.0]` kept outside the finite control-plane FSM.
    public private(set) var installProgress: Double = 0.0
    public private(set) var availableRelease: GitHubReleaseInfo? = nil
    public private(set) var stagedManifest: StagedUpdateManifest? = nil
    public private(set) var stagedAppURL: URL? = nil
    public private(set) var errorMessage: String? = nil

    public let currentVersion: String
    public let currentBuild: String
    public let enableIO: Bool

    @ObservationIgnored private let proxyHub: ProxyHubViewModel?
    @ObservationIgnored private let preferencesController: AppPreferencesController?
    @ObservationIgnored private let service: AppUpdateService
    @ObservationIgnored private let repository: String
    @ObservationIgnored private let l10nProvider: (@MainActor () -> L10n)?
    @ObservationIgnored private var activeTask: Task<Void, Never>?
    @ObservationIgnored private var jobGeneration: UInt64 = 0
    @ObservationIgnored private var hasHydrated: Bool = false

    public init(
        proxyHub: ProxyHubViewModel? = nil,
        preferencesController: AppPreferencesController? = nil,
        paths: AppSupportPaths = AppSupportPaths(),
        repository: String = GitHubReleaseUpdater.defaultRepository,
        enableIO: Bool = true,
        l10nProvider: (@MainActor () -> L10n)? = nil,
        overrideVersion: String? = nil,
        overrideBuild: String? = nil,
        overrideState: AppUpdateMachine.State? = nil,
        overrideAvailableRelease: GitHubReleaseInfo? = nil,
        overrideStagedManifest: StagedUpdateManifest? = nil
    ) {
        self.proxyHub = proxyHub
        self.preferencesController = preferencesController
        self.repository = repository
        self.enableIO = enableIO
        self.l10nProvider = l10nProvider
        self.service = AppUpdateService(paths: paths, repository: repository)
        self.currentVersion = overrideVersion
            ?? (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)
            ?? "0.6.0"
        self.currentBuild = overrideBuild
            ?? (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String)
            ?? "60"
        if let overrideState {
            self.machine = AppUpdateMachine(initialState: overrideState)
        }
        self.availableRelease = overrideAvailableRelease
        self.stagedManifest = overrideStagedManifest
        self.syncSidebarBadgeTone()
    }

    // MARK: - Derived Projections

    public var state: AppUpdateMachine.State {
        machine.state
    }

    public var isBusy: Bool {
        machine.isBusy
    }

    public var isChecking: Bool {
        if case .checking = machine.state {
            return true
        }
        return false
    }

    public var isDownloading: Bool {
        if case .downloading = machine.state {
            return true
        }
        return false
    }

    public var currentInstallStage: AppUpdateInstallStage? {
        if case .downloading(_, _, let stage) = machine.state {
            return stage
        }
        return nil
    }

    public var isStagedReady: Bool {
        if machine.isBusy || machine.state.isTerminalSwapLocked { return false }
        return machine.baseline == .stagedReady && stagedManifest != nil
    }

    public var isRelaunchScheduled: Bool {
        if case .relaunchScheduled = machine.state {
            return true
        }
        return false
    }

    public var isUpToDate: Bool {
        if case .upToDate = machine.state {
            return true
        }
        return false
    }

    public var isOpenedInstaller: Bool {
        machine.baseline == .openedInstaller && !machine.isBusy
    }

    public var displayedRelease: GitHubReleaseInfo? {
        stagedManifest?.release ?? availableRelease
    }

    public var versionDisplayText: String {
        if currentBuild.isEmpty {
            return "v\(currentVersion)"
        }
        return "v\(currentVersion) (\(currentBuild))"
    }

    public var overallProgressFraction: Double {
        if case .relaunchScheduled = machine.state {
            return 1.0
        }
        guard case .downloading(_, _, let stage) = machine.state else {
            return 0.0
        }
        let clamped = min(max(installProgress, 0.0), 1.0)
        switch stage {
        case .downloading:
            return 0.02 + clamped * 0.63
        case .verifyingChecksum:
            return 0.65 + clamped * 0.10
        case .mountingDMG:
            return 0.75 + clamped * 0.07
        case .verifyingSignature:
            return 0.82 + clamped * 0.08
        case .stagingApp:
            return 0.90 + clamped * 0.06
        case .schedulingSwap:
            return 0.96 + clamped * 0.04
        }
    }

    // MARK: - Routing Policy Resolution

    /// Resolves the outbound HTTP route strictly honoring user `updateProxyPolicy`,
    /// `managedSingBox` `failClosed2081` invariants, and external proxy protocol compatibility.
    public func resolveUpdateNetworkRoute() -> ResolvedUpdateNetworkRoute {
        let policy = preferencesController?.updateProxyPolicy ?? .automatic
        switch policy {
        case .systemDirect:
            return .route(.systemProxy)

        case .appProxyOnly:
            guard let proxyHub else {
                return .blockedFailClosed
            }
            return resolveStrictAppProxyRoute(proxyHub: proxyHub)

        case .automatic:
            guard let proxyHub else {
                return .route(.systemProxy)
            }
            switch proxyHub.config.sourceMode {
            case .managedSingBox:
                if proxyHub.singBoxStatus.isRunning {
                    // Managed sing-box exposes a verified mixed inbound; HTTP CONNECT resolves DNS remotely.
                    return .route(.appProxy(proxyHub.config, transport: .httpConnect))
                }
                if proxyHub.singBoxProfile.routingMode == .failClosed2081 {
                    return .blockedFailClosed
                }
                return .route(.systemProxy)

            case .external:
                if case .completed(let report, _) = proxyHub.probeState, !report.isHealthy {
                    if report.httpOnlyDetected && report.httpsReachable {
                        return .route(.appProxy(proxyHub.config, transport: .httpConnect))
                    }
                    return .route(.systemProxy)
                }
                guard (try? proxyHub.config.validate()) != nil else {
                    return .route(.systemProxy)
                }
                // External proxies are verified via SOCKS5 handshake in ProxyHealthProbe.
                return .route(.appProxy(proxyHub.config, transport: .socks5))
            }
        }
    }

    private func resolveStrictAppProxyRoute(proxyHub: ProxyHubViewModel) -> ResolvedUpdateNetworkRoute {
        switch proxyHub.config.sourceMode {
        case .managedSingBox:
            guard proxyHub.singBoxStatus.isRunning else {
                return .blockedFailClosed
            }
            return .route(.appProxy(proxyHub.config, transport: .httpConnect))

        case .external:
            guard (try? proxyHub.config.validate()) != nil else {
                return .blockedFailClosed
            }
            if case .completed(let report, _) = proxyHub.probeState, !report.isHealthy {
                if report.httpOnlyDetected && report.httpsReachable {
                    return .route(.appProxy(proxyHub.config, transport: .httpConnect))
                }
                return .blockedFailClosed
            }
            return .route(.appProxy(proxyHub.config, transport: .socks5))
        }
    }

    // MARK: - Lifecycle Hooks (Event-Driven, Zero Polling)

    /// Invoked once after `ProxyHubViewModel.bootstrap()` finishes on app startup.
    public func handleAppBootstrapFinished() {
        guard enableIO else { return }
        let version = currentVersion
        Task { [weak self] in
            guard let self else { return }
            let hydrated = await self.service.hydrateAndCleanup(currentVersionString: version)
            self.hasHydrated = true
            // Only hydrate into `.stagedReady` when no concurrent manual check/download has taken ownership.
            let canHydrate: Bool = switch self.machine.state {
            case .idle(.none), .upToDate:
                true
            default:
                false
            }
            if canHydrate, let manifest = hydrated.stagedManifest, let stagedURL = hydrated.stagedAppURL {
                self.stagedManifest = manifest
                self.stagedAppURL = stagedURL
                self.availableRelease = manifest.release
                _ = self.machine.transition(event: .hydrateStagedReady)
                self.syncSidebarBadgeTone()
                self.logApp(.info, "Hydrated verified staged update \(manifest.release.tagName)")
            }
            await self.triggerAutomaticCheckIfDue(reason: "bootstrap")
        }
    }

    /// Invoked when the main window regains focus (throttled by the 24h interval + backoff window).
    public func handleWindowBecameMain() {
        guard enableIO, hasHydrated else { return }
        Task { [weak self] in
            await self?.triggerAutomaticCheckIfDue(reason: "window-active")
        }
    }

    /// Invoked when `ProxyHubViewModel` completes a manual or automatic proxy health probe.
    public func handleProxyHealthUpdated(_ report: ProxyHealthReport) {
        guard enableIO else { return }
        guard report.isHealthy || (report.httpOnlyDetected && report.httpsReachable) else { return }

        if case .backoff(_, .proxyBlockedFailClosed) = machine.state {
            _ = machine.transition(event: .backoffElapsed)
            syncSidebarBadgeTone()
        }
        Task { [weak self] in
            await self?.triggerAutomaticCheckIfDue(reason: "proxy-ready")
        }
    }

    /// Invoked when user toggles update preferences in Settings.
    public func handleUpdatePreferencesChanged() {
        guard enableIO else { return }
        let autoCheck = preferencesController?.autoCheckForUpdates ?? true

        if !autoCheck {
            // Cancel in-flight background automatic task if user turned automatic checks off.
            if case .checking(.automatic, let baseline, false) = machine.state {
                activeTask?.cancel()
                activeTask = nil
                _ = nextGeneration()
                machine = AppUpdateMachine(initialState: .idle(baseline: baseline))
                syncSidebarBadgeTone()
            } else if case .downloading(.automatic, let baseline, _) = machine.state {
                activeTask?.cancel()
                activeTask = nil
                _ = nextGeneration()
                installProgress = 0.0
                machine = AppUpdateMachine(initialState: .idle(baseline: baseline))
                syncSidebarBadgeTone()
            }
            return
        }

        if case .backoff(_, .proxyBlockedFailClosed) = machine.state {
            if case .route = resolveUpdateNetworkRoute() {
                _ = machine.transition(event: .backoffElapsed)
                syncSidebarBadgeTone()
            }
        }

        Task { [weak self] in
            await self?.triggerAutomaticCheckIfDue(reason: "preferences-changed")
        }
    }

    /// Invoked from `HimalayaAppDelegate.applicationWillTerminate(_:)`.
    /// Synchronously performs same-volume APFS atomic replacement if a verified staged bundle
    /// is ready and the system is NOT powering off.
    public func handleApplicationWillTerminate(isSystemPoweringOff: Bool) {
        guard enableIO else { return }
        let effect = machine.transition(event: .appWillTerminate(isPoweringOff: isSystemPoweringOff))
        syncSidebarBadgeTone()
        guard effect == .performSyncSwapOnQuit else { return }
        guard let manifest = stagedManifest, let stagedURL = stagedAppURL else { return }

        _ = GitHubReleaseUpdater.applyStagedUpdateSyncOnQuit(
            manifest: manifest,
            stagedAppURL: stagedURL,
            stagingRootURL: service.paths.updateStagingDirectoryURL,
            currentBundleURL: Bundle.main.bundleURL
        )
    }

    // MARK: - User Actions

    public func checkForUpdates() {
        guard enableIO else { return }
        errorMessage = nil
        let effect = machine.transition(event: .manualCheckRequested)
        syncSidebarBadgeTone()
        execute(effect: effect)
    }

    public func installAvailableUpdate() {
        guard enableIO else { return }
        errorMessage = nil
        let effect = machine.transition(event: .manualInstallRequested)
        syncSidebarBadgeTone()
        execute(effect: effect)
    }

    public func relaunchToApplyStagedUpdate() {
        guard enableIO else { return }
        errorMessage = nil
        let effect = machine.transition(event: .relaunchStagedRequested)
        syncSidebarBadgeTone()
        execute(effect: effect)
    }

    public func openReleasePage() {
        guard enableIO else { return }
        guard let targetURL = displayedRelease?.htmlURL
            ?? URL(string: "https://github.com/\(repository)/releases")
        else {
            logApp(.warning, "Unable to construct GitHub Releases URL for repository '\(repository)'")
            return
        }
        logApp(.info, "Opened GitHub Releases page: \(targetURL.absoluteString)")
        NSWorkspace.shared.open(targetURL)
    }

    // MARK: - Effect Execution

    private func triggerAutomaticCheckIfDue(reason: String, forceCheckIfNotDue: Bool = false) async {
        guard enableIO, hasHydrated else { return }
        guard preferencesController?.autoCheckForUpdates ?? true else { return }
        guard !machine.isBusy, !machine.state.isTerminalSwapLocked else { return }

        let isDue: Bool
        if forceCheckIfNotDue {
            isDue = true
        } else {
            isDue = await service.isAutomaticCheckDue()
        }
        guard isDue else { return }
        guard enableIO, (preferencesController?.autoCheckForUpdates ?? true) else { return }
        guard !machine.isBusy, !machine.state.isTerminalSwapLocked else { return }

        if case .backoff = machine.state {
            // Backoff expired on disk -> clear FSM backoff before requesting auto check.
            _ = machine.transition(event: .backoffElapsed)
        }

        let effect = machine.transition(event: .autoCheckRequested)
        syncSidebarBadgeTone()
        if effect != .none {
            logApp(.debug, "Triggered automatic update check (reason=\(reason))")
            execute(effect: effect)
        }
    }

    private func execute(effect: AppUpdateMachine.Effect) {
        switch effect {
        case .none, .performSyncSwapOnQuit:
            return
        case .performCheck(let origin):
            runCheck(origin: origin)
        case .performStageDownload(let origin):
            runStageDownload(origin: origin)
        case .launchRelaunchSwap:
            runLaunchRelaunchSwap()
        }
    }

    private func nextGeneration() -> UInt64 {
        jobGeneration &+= 1
        return jobGeneration
    }

    private func runCheck(origin: AppUpdateTriggerOrigin) {
        activeTask?.cancel()
        let generation = nextGeneration()
        let version = currentVersion
        let autoDownloadEnabled = (preferencesController?.autoCheckForUpdates ?? true)
            && (preferencesController?.autoDownloadUpdates ?? true)

        switch resolveUpdateNetworkRoute() {
        case .blockedFailClosed:
            let message = (l10nProvider?() ?? preferencesController?.l10n ?? L10n(.system)).updateProxyBlockedError
            if origin == .manual {
                errorMessage = message
                logApp(.warning, "Manual update check blocked by fail-closed proxy policy")
            } else {
                logApp(.debug, "Deferred automatic update check: proxy not ready (fail-closed)")
            }
            let nextEffect = machine.transition(event: .checkFailed(reason: .proxyBlockedFailClosed))
            syncSidebarBadgeTone()
            execute(effect: nextEffect)
            return

        case .route(let route):
            logApp(.info, "Checking for updates (origin=\(origin.rawValue), current=\(version), repo=\(repository))")
            activeTask = Task { [weak self] in
                guard let self else { return }
                do {
                    let result = try await self.service.checkForUpdate(
                        currentVersionString: version,
                        route: route
                    )
                    guard !Task.isCancelled, self.jobGeneration == generation else { return }
                    switch result {
                    case .upToDate(let current, let latestTag):
                        self.errorMessage = nil
                        if self.machine.baseline != .stagedReady {
                            self.availableRelease = nil
                        }
                        let nextEffect = self.machine.transition(event: .checkUpToDate)
                        self.syncSidebarBadgeTone()
                        self.logApp(.info, "Application is up to date (current=\(current), latest=\(latestTag))")
                        self.execute(effect: nextEffect)

                    case .available(let release):
                        self.errorMessage = nil
                        self.availableRelease = release
                        let alreadyStagedSameOrNewer = (self.stagedManifest?.release.version).map { $0 >= release.version } ?? false
                        let shouldAutoDownload = autoDownloadEnabled && !alreadyStagedSameOrNewer
                        let nextEffect = self.machine.transition(event: .checkFoundUpdate(autoDownloadEnabled: shouldAutoDownload))
                        self.syncSidebarBadgeTone()
                        self.logApp(.info, "Update available: \(release.tagName) (\(release.dmgAsset.name))")
                        self.execute(effect: nextEffect)
                    }
                } catch is CancellationError {
                    return
                } catch let error as GitHubReleaseUpdaterError {
                    guard self.jobGeneration == generation else { return }
                    if origin == .manual {
                        self.errorMessage = error.localizedDescription
                        self.logApp(.error, "Manual update check failed: \(error.localizedDescription)")
                    } else {
                        self.logApp(.debug, "Automatic update check deferred: \(error.localizedDescription)")
                    }
                    let nextEffect = self.machine.transition(event: .checkFailed(reason: error.failureKind))
                    self.syncSidebarBadgeTone()
                    self.execute(effect: nextEffect)
                } catch {
                    guard self.jobGeneration == generation else { return }
                    if origin == .manual {
                        self.errorMessage = error.localizedDescription
                        self.logApp(.error, "Manual update check failed: \(error.localizedDescription)")
                    } else {
                        self.logApp(.debug, "Automatic update check deferred: \(error.localizedDescription)")
                    }
                    let nextEffect = self.machine.transition(event: .checkFailed(reason: .networkError))
                    self.syncSidebarBadgeTone()
                    self.execute(effect: nextEffect)
                }
            }
        }
    }

    private func runStageDownload(origin: AppUpdateTriggerOrigin) {
        guard let release = availableRelease else {
            _ = machine.transition(event: .downloadFailed(reason: .installFailed))
            syncSidebarBadgeTone()
            return
        }

        switch resolveUpdateNetworkRoute() {
        case .blockedFailClosed:
            if origin == .manual {
                errorMessage = (l10nProvider?() ?? preferencesController?.l10n ?? L10n(.system)).updateProxyBlockedError
            }
            _ = machine.transition(event: .downloadFailed(reason: .proxyBlockedFailClosed))
            syncSidebarBadgeTone()
            return

        case .route(let route):
            activeTask?.cancel()
            let generation = nextGeneration()
            let bundleURL = Bundle.main.bundleURL
            installProgress = 0.0
            logApp(.info, "Staging update \(release.tagName) (origin=\(origin.rawValue))")

            activeTask = Task { [weak self] in
                guard let self else { return }
                do {
                    let outcome = try await self.service.stageUpdate(
                        release: release,
                        currentBundleURL: bundleURL,
                        route: route,
                        origin: origin
                    ) { [weak self] stage, progress in
                        Task { @MainActor [weak self] in
                            guard let self, self.jobGeneration == generation else { return }
                            let previousStage = self.currentInstallStage
                            _ = self.machine.transition(event: .stageAdvanced(stage))
                            guard self.currentInstallStage == stage else { return }
                            if progress.isFinite {
                                let clamped = min(max(progress, 0.0), 1.0)
                                if previousStage == stage {
                                    self.installProgress = max(self.installProgress, clamped)
                                } else {
                                    self.installProgress = clamped
                                }
                            }
                        }
                    }

                    guard !Task.isCancelled, self.jobGeneration == generation else { return }
                    switch outcome {
                    case .staged(let manifest, let stagedURL, _):
                        self.stagedManifest = manifest
                        self.stagedAppURL = stagedURL
                        self.installProgress = 1.0
                        self.errorMessage = nil
                        let nextEffect = self.machine.transition(
                            event: .downloadStagedReady(relaunchImmediately: origin == .manual)
                        )
                        self.syncSidebarBadgeTone()
                        self.execute(effect: nextEffect)

                    case .openedInstaller(let dmgURL):
                        self.errorMessage = nil
                        _ = self.machine.transition(event: .downloadOpenedInstaller)
                        self.syncSidebarBadgeTone()
                        if origin == .manual {
                            NSWorkspace.shared.activateFileViewerSelecting([dmgURL])
                        }

                    case .skippedNonWritableTarget:
                        _ = self.machine.transition(event: .downloadOpenedInstaller)
                        self.syncSidebarBadgeTone()
                    }
                } catch is CancellationError {
                    return
                } catch let error as GitHubReleaseUpdaterError {
                    guard self.jobGeneration == generation else { return }
                    if origin == .manual {
                        self.errorMessage = error.localizedDescription
                        self.logApp(.error, "Update download failed: \(error.localizedDescription)")
                    } else {
                        self.logApp(.debug, "Automatic background update download deferred: \(error.localizedDescription)")
                    }
                    _ = self.machine.transition(event: .downloadFailed(reason: error.failureKind))
                    self.syncSidebarBadgeTone()
                } catch {
                    guard self.jobGeneration == generation else { return }
                    if origin == .manual {
                        self.errorMessage = error.localizedDescription
                        self.logApp(.error, "Update download failed: \(error.localizedDescription)")
                    } else {
                        self.logApp(.debug, "Automatic background update download deferred: \(error.localizedDescription)")
                    }
                    _ = self.machine.transition(event: .downloadFailed(reason: .installFailed))
                    self.syncSidebarBadgeTone()
                }
            }
        }
    }

    private func runLaunchRelaunchSwap() {
        guard let manifest = stagedManifest, let stagedURL = stagedAppURL else {
            let message = "Staged update artifact is missing; please check for updates again."
            logApp(.error, message)
            errorMessage = message
            availableRelease = nil
            stagedManifest = nil
            stagedAppURL = nil
            _ = machine.transition(event: .reset)
            syncSidebarBadgeTone()
            return
        }

        activeTask?.cancel()
        let generation = nextGeneration()
        let bundleURL = Bundle.main.bundleURL

        activeTask = Task { [weak self] in
            guard let self else { return }
            do {
                let targetAppURL = try await self.service.scheduleRelaunchSwap(
                    manifest: manifest,
                    stagedAppURL: stagedURL,
                    currentBundleURL: bundleURL
                )
                guard !Task.isCancelled, self.jobGeneration == generation else { return }
                self.logApp(.info, "Update \(manifest.release.tagName) verified and scheduled for \(targetAppURL.path); relaunching")
                do {
                    try await Task.sleep(for: .milliseconds(250))
                } catch is CancellationError {
                    // Swap script is already launched; proceed to terminate cleanly.
                }
                NSApp.terminate(nil)
            } catch is CancellationError {
                return
            } catch {
                guard self.jobGeneration == generation else { return }
                Self.logger.error("Failed launching relaunch swap: \(error.localizedDescription, privacy: .public)")
                self.logApp(.error, "Failed launching relaunch swap: \(error.localizedDescription)")
                await self.service.clearStagingDirectory()
                self.availableRelease = nil
                self.stagedManifest = nil
                self.stagedAppURL = nil
                self.errorMessage = error.localizedDescription
                _ = self.machine.transition(event: .reset)
                self.syncSidebarBadgeTone()
            }
        }
    }

    private func syncSidebarBadgeTone() {
        let nextTone: StatusDotTone? = {
            if isRelaunchScheduled || isStagedReady {
                return .green
            }
            if machine.baseline == .available {
                return .amber
            }
            return nil
        }()
        if sidebarBadgeTone != nextTone {
            sidebarBadgeTone = nextTone
        }
    }

    private func logApp(_ level: AppLogLevel, _ message: String) {
        guard enableIO else { return }
        AppLogCenter.shared.log(level, category: .app, source: "AppUpdateViewModel", message)
    }
}
