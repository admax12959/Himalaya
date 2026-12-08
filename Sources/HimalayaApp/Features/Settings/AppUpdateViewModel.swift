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

    private enum BootstrapPhase {
        case pending
        case hydrating(Task<Void, Never>)
        case completed

        var isCompleted: Bool {
            if case .completed = self {
                return true
            }
            return false
        }
    }

    // MARK: - Observable State (Fine-Grained to Prevent Progress-Driven Root Redraws)

    public private(set) var machine: AppUpdateMachine = AppUpdateMachine()
    /// Stored separately with equality guard so `MainWorkspaceRootView` never re-renders on download progress ticks.
    public private(set) var sidebarBadgeTone: StatusDotTone? = nil
    /// Structured monotonic progress snapshot across all install stages.
    public private(set) var progressSnapshot: AppUpdateProgressSnapshot? = nil
    /// Strictly monotonic overall progress `[0.0, 1.0]` kept outside the finite control-plane FSM.
    public private(set) var overallProgressFraction: Double = 0.0
    /// `true` while downloading an archive whose total size is unknown (`expectedBytes == nil`).
    public private(set) var isProgressIndeterminate: Bool = false
    /// Cumulative downloaded bytes for the active transfer.
    public private(set) var downloadReceivedBytes: Int64 = 0
    /// Expected total bytes for the active transfer when known.
    public private(set) var downloadExpectedBytes: Int64? = nil
    /// Transient 2.0s "You're up to date" second-line feedback state (zero button checkmark flash).
    public enum UpToDateStatusPhase: Equatable, Sendable {
        case idle
        case showingUpToDate
    }

    /// Explicit presentation state for the active check trigger so clicking Retry keeps its
    /// button label and width locked in-place during the retry check (zero horizontal jump).
    public enum ActiveCheckPresentation: Equatable, Sendable {
        case standard
        case retrying
    }

    public private(set) var upToDateStatusPhase: UpToDateStatusPhase = .idle
    public private(set) var activeCheckPresentation: ActiveCheckPresentation = .standard
    public private(set) var lastCheckedAt: Date? = nil
    public private(set) var updateChannel: AppUpdateChannel
    public private(set) var isSwitchingChannel: Bool = false
    public private(set) var availableRelease: GitHubReleaseInfo? = nil
    public private(set) var stagedManifest: StagedUpdateManifest? = nil
    public private(set) var stagedAppURL: URL? = nil
    public private(set) var errorMessage: String? = nil
    public private(set) var releaseNotesMachine: ReleaseNotesFeedMachine = ReleaseNotesFeedMachine()
    public private(set) var lastReleaseNotesEntries: [ReleaseNoteEntry] = []
    public private(set) var lastReleaseNotesFetchedAt: Date? = nil
    public private(set) var launchPromptMachine: AppUpdateLaunchPromptMachine = AppUpdateLaunchPromptMachine()
    public private(set) var launchPromptRelease: GitHubReleaseInfo? = nil
    public private(set) var launchPromptErrorMessage: String? = nil

    /// Dedicated fine-grained presentation storage for `MainWorkspaceRootView.sheet(isPresented:)`.
    /// Isolated from download progress properties so progress ticks cause zero root redraws.
    private var launchPromptPresentedStorage: Bool = false

    public var isLaunchPromptPresented: Bool {
        get { launchPromptPresentedStorage }
        set {
            if !newValue && launchPromptPresentedStorage {
                remindLaterLaunchPrompt()
            }
        }
    }

    public static let skipArmInitialDuration: TimeInterval = 3.5
    public static let skipArmCoyoteDuration: TimeInterval = 0.9
    public static let skipHitstopDuration: TimeInterval = 0.42

    public let currentVersion: String
    public let currentReleaseStage: AppReleaseStage
    public let currentBuild: String
    public let enableIO: Bool

    @ObservationIgnored private let proxyHub: ProxyHubViewModel?
    @ObservationIgnored private let preferencesController: AppPreferencesController?
    @ObservationIgnored private let service: AppUpdateService
    @ObservationIgnored private let repository: String
    @ObservationIgnored private let currentBundleURL: URL
    @ObservationIgnored private let l10nProvider: (@MainActor () -> L10n)?
    @ObservationIgnored private let releaseNotesFetcher: (@Sendable (String, HTTPProxyRoute) async throws -> [ReleaseNoteEntry])?
    @ObservationIgnored private let skipArmInitialDurationSeconds: TimeInterval
    @ObservationIgnored private let skipArmCoyoteDurationSeconds: TimeInterval
    @ObservationIgnored private let skipHitstopDurationSeconds: TimeInterval
    @ObservationIgnored private var activeTask: Task<Void, Never>?
    @ObservationIgnored private var releaseNotesTask: Task<Void, Never>?
    @ObservationIgnored private var upToDateConfirmationTask: Task<Void, Never>?
    @ObservationIgnored private var launchPromptTimerTask: Task<Void, Never>?
    @ObservationIgnored private var launchPromptPersistTask: Task<Void, Never>?
    @ObservationIgnored private var channelSwitchTask: Task<Void, Never>?
    @ObservationIgnored private var jobGeneration: UInt64 = 0
    @ObservationIgnored private var channelSwitchGeneration: UInt64 = 0
    @ObservationIgnored private var bootstrapPhase: BootstrapPhase = .pending
    @ObservationIgnored private var lastObservedProxyPolicy: AppUpdateProxyPolicy
    @ObservationIgnored private var pendingRelaunchTriggerSource: RelaunchTriggerSource = .unknown
    @ObservationIgnored internal var safeTerminationHandler: (@MainActor @Sendable (String, @escaping @MainActor () -> Void) -> Void)?
    @ObservationIgnored private let managedTasksLock = OSAllocatedUnfairLock<[ManagedTaskSlot: Task<Void, Never>]>(initialState: [:])

    private enum RelaunchTriggerSource: String, Sendable {
        case settingsButton = "settings-button"
        case launchPromptButton = "launch-prompt-button"
        case manualDownloadCompletion = "manual-download-completion"
        case unknown = "unknown"
    }

    private enum ManagedTaskSlot: Hashable, Sendable {
        case active
        case releaseNotes
        case upToDateConfirmation
        case bootstrap
        case launchPromptTimer
        case launchPromptPersist
        case channelSwitch
    }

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
        overrideStagedManifest: StagedUpdateManifest? = nil,
        service: AppUpdateService? = nil,
        currentBundleURL: URL = Bundle.main.bundleURL,
        infoDictionary: [String: Any]? = Bundle.main.infoDictionary,
        releaseNotesFetcher: (@Sendable (String, HTTPProxyRoute) async throws -> [ReleaseNoteEntry])? = nil,
        skipArmInitialDuration: TimeInterval = AppUpdateViewModel.skipArmInitialDuration,
        skipArmCoyoteDuration: TimeInterval = AppUpdateViewModel.skipArmCoyoteDuration,
        skipHitstopDuration: TimeInterval = AppUpdateViewModel.skipHitstopDuration
    ) {
        self.proxyHub = proxyHub
        self.preferencesController = preferencesController
        self.repository = repository
        self.currentBundleURL = currentBundleURL
        self.enableIO = enableIO
        self.l10nProvider = l10nProvider
        self.releaseNotesFetcher = releaseNotesFetcher
        self.skipArmInitialDurationSeconds = max(0.01, skipArmInitialDuration)
        self.skipArmCoyoteDurationSeconds = max(0.01, skipArmCoyoteDuration)
        self.skipHitstopDurationSeconds = max(0.01, skipHitstopDuration)
        let resolvedService = service ?? AppUpdateService(paths: paths, repository: repository)
        self.service = resolvedService
        self.updateChannel = resolvedService.channelStore.currentChannel
        self.lastObservedProxyPolicy = preferencesController?.updateProxyPolicy ?? .automatic
        let resolvedVersion = overrideVersion
            ?? AppSemanticVersion.resolveBundleVersion(infoDictionary: infoDictionary)
            ?? "0.6.1"
        self.currentVersion = resolvedVersion
        self.currentReleaseStage = AppSemanticVersion(parsing: resolvedVersion)?.releaseStage ?? .stable
        self.currentBuild = overrideBuild
            ?? (infoDictionary?["CFBundleVersion"] as? String)
            ?? (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String)
            ?? "61"
        if let overrideState {
            self.machine = AppUpdateMachine(initialState: overrideState)
            switch overrideState {
            case .downloading(_, _, let stage):
                let snapshot = AppUpdateProgressSnapshot(stage: stage)
                self.progressSnapshot = snapshot
                self.overallProgressFraction = snapshot.overallFraction
                self.isProgressIndeterminate = snapshot.isIndeterminate
            case .launchingRelaunchSwap:
                let snapshot = AppUpdateProgressSnapshot(stage: .schedulingSwap)
                self.progressSnapshot = snapshot
                self.overallProgressFraction = snapshot.overallFraction
                self.isProgressIndeterminate = false
            case .relaunchScheduled:
                self.progressSnapshot = AppUpdateProgressSnapshot(stage: .schedulingSwap)
                self.overallProgressFraction = 1.0
                self.isProgressIndeterminate = false
            default:
                break
            }
        }
        self.availableRelease = overrideAvailableRelease
        self.stagedManifest = overrideStagedManifest
        self.syncSidebarBadgeTone()
    }

    deinit {
        let tasks = managedTasksLock.withLock { table -> [Task<Void, Never>] in
            let active = Array(table.values)
            table.removeAll()
            return active
        }
        for task in tasks {
            task.cancel()
        }
    }

    private func setManagedTask(_ task: Task<Void, Never>?, for slot: ManagedTaskSlot) {
        let previous = managedTasksLock.withLock { table -> Task<Void, Never>? in
            let old = table[slot]
            if let task {
                table[slot] = task
            } else {
                table.removeValue(forKey: slot)
            }
            return old
        }
        if let previous, previous != task {
            previous.cancel()
        }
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

    public var isLaunchingRelaunchSwap: Bool {
        if case .launchingRelaunchSwap = machine.state {
            return true
        }
        return false
    }

    public var currentInstallStage: AppUpdateInstallStage? {
        switch machine.state {
        case .downloading(_, _, let stage):
            return stage
        case .launchingRelaunchSwap:
            return .schedulingSwap
        default:
            return nil
        }
    }

    public var hasSupersedingUpdate: Bool {
        machine.baseline.hasSupersedingUpdate && availableRelease != nil
    }

    public var isStagedReady: Bool {
        if machine.isBusy || machine.state.isTerminalSwapLocked { return false }
        return machine.baseline.isStagedReady && stagedManifest != nil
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

    public var skippedUpdateVersion: String? {
        preferencesController?.skippedUpdateVersion
    }

    public var isCurrentUpdateSkipped: Bool {
        guard let release = displayedRelease else { return false }
        return isVersionSkipped(release.version)
    }

    public var isLaunchPromptStagedReady: Bool {
        guard let promptRelease = launchPromptRelease ?? displayedRelease else { return false }
        guard let staged = stagedManifest else { return false }
        guard machine.baseline.isStagedReady, !machine.state.isTerminalSwapLocked, !hasSupersedingUpdate else {
            return false
        }
        return staged.release.version >= promptRelease.version
    }

    public var displayedRelease: GitHubReleaseInfo? {
        if hasSupersedingUpdate || isDownloading {
            return availableRelease ?? stagedManifest?.release
        }
        return stagedManifest?.release ?? availableRelease
    }

    public var targetVersionTag: String? {
        if isLaunchingRelaunchSwap || isRelaunchScheduled {
            return stagedManifest?.release.tagName ?? availableRelease?.tagName
        }
        if isDownloading {
            return availableRelease?.tagName ?? stagedManifest?.release.tagName
        }
        return displayedRelease?.tagName
    }

    public var versionDisplayText: String {
        if currentBuild.isEmpty {
            return "v\(currentVersion)"
        }
        return "v\(currentVersion) (\(currentBuild))"
    }

    /// `true` when the running app is a prerelease build whose stage is no longer covered
    /// by the selected stricter `updateChannel` (e.g., running `nightly` after switching back
    /// to `.stable`). No forced downgrade is performed; updates resume on the next higher
    /// compliant release.
    public var isRunningPrereleaseOnStricterChannel: Bool {
        guard currentReleaseStage.isPrerelease else { return false }
        guard let parsed = AppSemanticVersion(parsing: currentVersion) else { return false }
        return !updateChannel.accepts(version: parsed, isGitHubPrerelease: true)
    }

    /// Single-source-of-truth percentage matching `overallProgressFraction` (`0...99` while in flight, `100` once relaunch scheduled).
    public var displayProgressPercent: Int {
        if isRelaunchScheduled {
            return 100
        }
        return min(99, max(0, Int(floor(overallProgressFraction * 100.0))))
    }

    /// Formatted short clock timestamp (`HH:mm`) for the constant second-line status slot (zero `DateFormatter`).
    public var lastCheckedTimeText: String? {
        guard let lastCheckedAt else { return nil }
        let comps = Calendar.current.dateComponents([.hour, .minute], from: lastCheckedAt)
        let hour = comps.hour ?? 0
        let minute = comps.minute ?? 0
        return String(format: "%02d:%02d", hour, minute)
    }

    /// Overrides update machine state in zero-IO `--gui-smoke` runs to sweep all 7 UI states
    /// and verify `< 0.5pt` zero-displacement geometry on the Settings update row.
    public func overrideStateForSmoke(
        _ newState: AppUpdateMachine.State,
        checkPresentation: ActiveCheckPresentation = .standard
    ) {
        guard !enableIO else { return }
        clearUpToDateConfirmation()
        machine = AppUpdateMachine(initialState: newState)
        if case .checking = newState {
            activeCheckPresentation = checkPresentation
        } else {
            activeCheckPresentation = .standard
        }
        let smokeRelease = availableRelease ?? Self.makeSmokeReleaseInfo()
        switch newState {
        case .idle(.none):
            resetProgress()
            errorMessage = nil
        case .idle(.available):
            resetProgress()
            availableRelease = smokeRelease
            errorMessage = nil
        case .idle(.stagedReady), .idle(.stagedReadyWithNewerAvailable):
            resetProgress()
            availableRelease = smokeRelease
            stagedManifest = stagedManifest ?? StagedUpdateManifest(
                release: smokeRelease,
                dmgSHA256: String(repeating: "0", count: 64),
                criticalFileHashes: [:]
            )
            errorMessage = nil
        case .idle(.openedInstaller):
            resetProgress()
            errorMessage = nil
        case .upToDate:
            resetProgress()
            upToDateStatusPhase = .showingUpToDate
            lastCheckedAt = lastCheckedAt ?? Date()
            errorMessage = nil
        case .checking:
            resetProgress()
            errorMessage = nil
        case .downloading(_, _, let stage):
            availableRelease = smokeRelease
            let snap = AppUpdateProgressSnapshot(
                stage: stage,
                stageFraction: stage == .downloading ? 0.54 : nil,
                receivedBytes: 12_400_000,
                expectedBytes: 23_000_000
            )
            progressSnapshot = snap
            overallProgressFraction = snap.overallFraction
            isProgressIndeterminate = snap.isIndeterminate
            downloadReceivedBytes = snap.receivedBytes
            downloadExpectedBytes = snap.expectedBytes
            errorMessage = nil
        case .launchingRelaunchSwap:
            let snap = AppUpdateProgressSnapshot(stage: .schedulingSwap)
            progressSnapshot = snap
            overallProgressFraction = snap.overallFraction
            isProgressIndeterminate = false
            errorMessage = nil
        case .relaunchScheduled:
            progressSnapshot = AppUpdateProgressSnapshot(stage: .schedulingSwap)
            overallProgressFraction = 1.0
            isProgressIndeterminate = false
            errorMessage = nil
        case .failed(_, let reason), .backoff(_, let reason):
            resetProgress()
            errorMessage = "Smoke simulated update failure (\(reason.rawValue))"
        case .installOnQuitCompleted:
            resetProgress()
            errorMessage = nil
        }
        syncSidebarBadgeTone()
    }

    /// Overrides the next-launch update prompt state in zero-IO `--gui-smoke` / preview runs.
    public func overrideLaunchPromptForSmoke(
        release: GitHubReleaseInfo? = nil,
        staged: Bool = true,
        promptState: AppUpdateLaunchPromptMachine.State? = nil,
        errorMessage: String? = nil
    ) {
        guard !enableIO else { return }
        cancelAllLaunchPromptTimers()
        let smokeRelease = release ?? availableRelease ?? Self.makeSmokeReleaseInfo()
        launchPromptRelease = smokeRelease
        availableRelease = smokeRelease
        if staged {
            stagedManifest = StagedUpdateManifest(
                release: smokeRelease,
                dmgSHA256: String(repeating: "0", count: 64),
                criticalFileHashes: [:]
            )
            machine = AppUpdateMachine(initialState: .idle(baseline: .stagedReady))
        } else {
            stagedManifest = nil
            stagedAppURL = nil
            machine = AppUpdateMachine(initialState: .idle(baseline: .available))
        }
        launchPromptErrorMessage = errorMessage
        launchPromptMachine = AppUpdateLaunchPromptMachine(
            initialState: promptState ?? .presented(promptGeneration: 1)
        )
        syncLaunchPromptPresentation()
        syncSidebarBadgeTone()
    }

    private static func makeSmokeReleaseInfo() -> GitHubReleaseInfo {
        GitHubReleaseInfo(
            tagName: "v2.1.0",
            version: AppSemanticVersion(major: 2, minor: 1, patch: 0),
            title: "Himalaya v2.1.0",
            notes: "Smoke verification release",
            htmlURL: URL(string: "https://github.com/example/himalaya/releases/tag/v2.1.0")!,
            dmgAsset: GitHubReleaseAsset(
                name: "Himalaya-2.1.0-arm64.dmg",
                downloadURL: URL(string: "https://github.com/example/himalaya/releases/download/v2.1.0/Himalaya-2.1.0-arm64.dmg")!,
                size: 23_000_000
            ),
            sha256Asset: GitHubReleaseAsset(
                name: "SHA256SUMS.txt",
                downloadURL: URL(string: "https://github.com/example/himalaya/releases/download/v2.1.0/SHA256SUMS.txt")!,
                size: 128
            ),
            publishedAt: "2026-12-01T00:00:00Z"
        )
    }

    // MARK: - Routing Policy Resolution

    /// Pure synchronous route resolution backed by `HimalayaCore.AppUpdateRouteResolver` (external proxy only).
    public func resolveUpdateNetworkRoute(
        overrideProbeReport: AppUpdateProxyProbeReport? = nil
    ) -> AppUpdateRouteDecision {
        let policy = preferencesController?.updateProxyPolicy ?? .automatic
        let probeReport = overrideProbeReport ?? Self.projectProbeReport(proxyHub?.probeState.report)
        return AppUpdateRouteResolver.resolve(
            policy: policy,
            config: proxyHub?.config,
            probeCompletedReport: probeReport
        )
    }

    /// Resolves a concrete outbound route, always performing a fresh local proxy probe (`1500ms`)
    /// whenever the active update policy can use Himalaya's configured external proxy so stale
    /// launch-time probe results never bypass an available proxy or fail on a stopped one silently.
    public func resolveEffectiveRouteAsync() async -> ResolvedUpdateNetworkRoute {
        switch await resolveEffectiveRoutePreflightAsync() {
        case .route(let route, _):
            return .route(route)
        case .blockedFailClosed:
            return .blockedFailClosed
        }
    }

    private func resolveEffectiveRoutePreflightAsync() async -> AppUpdateRoutePreflightOutcome {
        await AppUpdateRouteCoordinator.resolve(
            policyProvider: { [weak self] in
                await MainActor.run {
                    self?.preferencesController?.updateProxyPolicy ?? .automatic
                }
            },
            configProvider: { [weak self] in
                await MainActor.run {
                    self?.proxyHub?.config
                }
            },
            probe: { [weak self] config, timeoutMs in
                if let proxyHub = await MainActor.run(body: { self?.proxyHub }) {
                    return await proxyHub.probeForGate(config: config, timeoutMs: timeoutMs)
                }
                return await ProxyHealthProbe.probe(config: config, timeoutMs: timeoutMs)
            },
            timeoutMs: 1500
        )
    }

    private static func describeRoute(_ route: HTTPProxyRoute) -> String {
        switch route {
        case .direct:
            return "direct"
        case .systemProxy:
            if let snapshot = SystemProxyReader.readCurrent() {
                if let socksPort = snapshot.socksPort {
                    return "system-proxy(socks5 \(snapshot.host):\(socksPort))"
                }
                if let httpsPort = snapshot.httpsPort ?? snapshot.httpPort {
                    return "system-proxy(http \(snapshot.host):\(httpsPort))"
                }
            }
            return "system-direct"
        case .appProxy(let config, let transport):
            switch transport {
            case .socks5:
                return "app-proxy(socks5 \(config.formattedHostForURL):\(config.effectiveSocksPort))"
            case .httpConnect:
                return "app-proxy(http-connect \(config.formattedHostForURL):\(config.effectiveHttpsPort))"
            }
        }
    }

    private static func projectProbeReport(_ report: ProxyHealthReport?) -> AppUpdateProxyProbeReport? {
        guard let report else { return nil }
        return AppUpdateProxyProbeReport(
            socksReachable: report.socksReachable,
            httpOnlyDetected: report.httpOnlyDetected,
            httpsReachable: report.httpsReachable
        )
    }

    // MARK: - Lifecycle Hooks (Event-Driven, Zero Polling)

    /// Invoked once after `ProxyHubViewModel.bootstrap()` finishes on app startup.
    public func handleAppBootstrapFinished() {
        guard enableIO else { return }
        guard case .pending = bootstrapPhase else { return }

        let version = currentVersion
        let bundleURL = currentBundleURL
        let initialChannel = updateChannel
        let task = Task { [weak self] in
            guard let self else { return }
            let hydrated = await self.service.hydrateAndCleanup(
                currentVersionString: version,
                currentBundleURL: bundleURL,
                channel: initialChannel
            )
            self.bootstrapPhase = .completed

            // Auto-clear stale (`currentVersion >= skipped`) or corrupted skip entries fail-closed.
            self.preferencesController?.clearSkippedUpdateVersionIfStale(currentVersionString: version)

            let activeChannel = self.updateChannel
            if activeChannel == initialChannel {
                if self.lastCheckedAt == nil, let hydratedCheckedAt = hydrated.lastCheckedAt {
                    self.lastCheckedAt = hydratedCheckedAt
                }

                if let lastSwapError = hydrated.lastSwapError, !lastSwapError.isEmpty {
                    self.logApp(.error, "Previous update swap failed and rolled back: \(lastSwapError)")
                    self.errorMessage = self.currentL10n().updatePreviousSwapFailed(lastSwapError)
                }
                if let swapLogDiag = hydrated.lastSwapLogDiagnostic, !swapLogDiag.isEmpty {
                    self.logApp(.warning, "Recent update swap log reported failure/timeout: \(swapLogDiag)")
                }

                let hydratedCandidate = self.applyColdStartHydratedArtifacts(hydrated)
                let canSwapInPlace = GitHubReleaseUpdater.canPerformInPlaceSwap(for: bundleURL)
                let decision = AppUpdateLaunchPromptEligibility.evaluate(
                    currentVersionString: version,
                    candidateVersion: hydratedCandidate?.version,
                    skippedVersionRaw: self.preferencesController?.skippedUpdateVersion,
                    source: .hydratedPriorSession,
                    hasPresentedThisLaunch: self.launchPromptMachine.state != .hidden,
                    canSwapInPlace: canSwapInPlace,
                    enableIO: self.enableIO,
                    channel: activeChannel,
                    candidateIsPrerelease: hydratedCandidate?.isPrerelease ?? false
                )
                if decision.isEligible, let candidate = hydratedCandidate {
                    self.launchPromptRelease = candidate
                    self.launchPromptErrorMessage = nil
                }
                let promptEffect = self.launchPromptMachine.transition(.coldStartHydrated(eligible: decision.isEligible))
                self.executeLaunchPrompt(effect: promptEffect)
                self.syncLaunchPromptPresentation()
                self.syncSidebarBadgeTone()
            }

            await self.triggerAutomaticCheckIfDue(reason: "bootstrap")
        }
        bootstrapPhase = .hydrating(task)
        setManagedTask(task, for: .bootstrap)
    }

    private func waitForBootstrapIfNeeded() async {
        switch bootstrapPhase {
        case .pending, .completed:
            return
        case .hydrating(let task):
            _ = await task.value
        }
    }

    /// Invoked when the main window regains focus (throttled by the 24h interval + backoff window).
    public func handleWindowBecameMain() {
        guard enableIO, bootstrapPhase.isCompleted else { return }
        Task { [weak self] in
            await self?.triggerAutomaticCheckIfDue(reason: "window-active")
        }
    }

    /// Invoked when `ProxyHubViewModel` completes a proxy health probe.
    public func handleProxyHealthUpdated(_ report: ProxyHealthReport) {
        guard enableIO else { return }
        guard !machine.isBusy, !machine.state.isTerminalSwapLocked else { return }
        guard report.socksReachable || (report.httpOnlyDetected && report.httpsReachable) else { return }

        let hadProxyBlock = isProxyBlockedState(machine.state)
        if hadProxyBlock {
            _ = machine.transition(event: .proxyRouteRecovered)
            errorMessage = nil
            syncSidebarBadgeTone()
        }

        Task { [weak self] in
            guard let self else { return }
            if hadProxyBlock {
                await self.service.clearBackoff()
            }

            let channel = self.updateChannel
            let backoffElapsed: Bool
            if hadProxyBlock {
                backoffElapsed = true
            } else {
                backoffElapsed = await self.service.isBackoffElapsed(channel: channel)
            }

            let isInBackoff: Bool
            if case .backoff = self.machine.state {
                isInBackoff = true
            } else {
                isInBackoff = false
            }

            let autoCheck = self.preferencesController?.autoCheckForUpdates ?? true
            let autoDownload = self.preferencesController?.autoDownloadUpdates ?? true
            let isAvailableSkipped = self.availableRelease.map { self.isVersionSkipped($0.version) } ?? false
            let shouldResumeDownload = autoCheck
                && autoDownload
                && backoffElapsed
                && !isInBackoff
                && !self.machine.isBusy
                && !self.machine.state.isTerminalSwapLocked
                && self.availableRelease != nil
                && !isAvailableSkipped
                && (self.machine.baseline == .available || self.machine.baseline == .stagedReadyWithNewerAvailable)

            await self.triggerAutomaticCheckIfDue(
                reason: shouldResumeDownload ? "proxy-ready-resume-download" : "proxy-ready",
                forceCheckIfNotDue: shouldResumeDownload
            )
        }
    }

    /// Invoked when user toggles update preferences in Settings.
    public func handleUpdatePreferencesChanged() {
        guard enableIO else { return }
        let autoCheck = preferencesController?.autoCheckForUpdates ?? true
        let autoDownload = preferencesController?.autoDownloadUpdates ?? true
        let currentPolicy = preferencesController?.updateProxyPolicy ?? .automatic
        let proxyPolicyChanged = currentPolicy != lastObservedProxyPolicy
        lastObservedProxyPolicy = currentPolicy

        var shouldClearServiceBackoff = false

        if proxyPolicyChanged {
            switch machine.state {
            case .checking, .downloading:
                cancelActiveTaskAndResetProgress()
                _ = machine.transition(event: .cancelRequested(automaticOnly: false))
                syncSidebarBadgeTone()
            default:
                break
            }

            if resolveUpdateNetworkRoute() != .blockedFailClosed {
                shouldClearServiceBackoff = true
                if isProxyBlockedState(machine.state) {
                    _ = machine.transition(event: .proxyRouteRecovered)
                    errorMessage = nil
                    syncSidebarBadgeTone()
                }
            }
        }

        if !autoCheck {
            switch machine.state {
            case .checking(.automatic, _, _):
                cancelActiveTaskAndResetProgress()
                let nextEffect = machine.transition(event: .cancelRequested(automaticOnly: true))
                syncSidebarBadgeTone()
                execute(effect: nextEffect)
            case .downloading(.automatic, _, _):
                cancelActiveTaskAndResetProgress()
                _ = machine.transition(event: .cancelRequested(automaticOnly: true))
                syncSidebarBadgeTone()
            default:
                break
            }

            if shouldClearServiceBackoff {
                Task { [weak self] in
                    await self?.service.clearBackoff()
                }
            }
            return
        }

        if !autoDownload {
            if case .downloading(.automatic, _, _) = machine.state {
                cancelActiveTaskAndResetProgress()
                _ = machine.transition(event: .cancelRequested(automaticOnly: true))
                syncSidebarBadgeTone()
            }
        }

        if !proxyPolicyChanged, isProxyBlockedState(machine.state), resolveUpdateNetworkRoute() != .blockedFailClosed {
            shouldClearServiceBackoff = true
            _ = machine.transition(event: .proxyRouteRecovered)
            errorMessage = nil
            syncSidebarBadgeTone()
        }

        Task { [weak self] in
            guard let self else { return }
            if shouldClearServiceBackoff {
                await self.service.clearBackoff()
            }
            let isAvailableSkipped = self.availableRelease.map { self.isVersionSkipped($0.version) } ?? false
            let shouldResumeDownload = autoDownload
                && !self.machine.isBusy
                && !self.machine.state.isTerminalSwapLocked
                && self.availableRelease != nil
                && !isAvailableSkipped
                && (self.machine.baseline == .available || self.machine.baseline == .stagedReadyWithNewerAvailable)
                && (proxyPolicyChanged || shouldClearServiceBackoff)

            await self.triggerAutomaticCheckIfDue(
                reason: "preferences-changed",
                forceCheckIfNotDue: shouldResumeDownload
            )
        }
    }

    /// Invoked from `HimalayaAppDelegate.applicationWillTerminate(_:)`.
    /// Synchronously performs same-volume APFS atomic replacement if a verified staged bundle
    /// is ready and the system is NOT powering off.
    public func handleApplicationWillTerminate(isSystemPoweringOff: Bool) {
        cancelReleaseNotesLoad()
        cancelAllLaunchPromptTimers()
        channelSwitchTask?.cancel()
        channelSwitchTask = nil
        setManagedTask(nil, for: .channelSwitch)
        guard enableIO else { return }
        // Anti-lockout & user-intent invariant: never force-install a user-skipped version on quit,
        // and never corrupt or purge the verified staged bundle so manual install in Settings remains instant.
        if let manifest = stagedManifest, isVersionSkipped(manifest.release.version) {
            logApp(.info, "Skipped sync-on-quit swap for user-skipped version \(manifest.release.tagName)")
            return
        }
        let effect = machine.transition(event: .appWillTerminate(isPoweringOff: isSystemPoweringOff))
        syncSidebarBadgeTone()
        guard effect == .performSyncSwapOnQuit else { return }
        activeTask?.cancel()
        activeTask = nil
        setManagedTask(nil, for: .active)
        _ = nextGeneration()
        guard let manifest = stagedManifest, let stagedURL = stagedAppURL else { return }

        _ = GitHubReleaseUpdater.applyStagedUpdateSyncOnQuit(
            manifest: manifest,
            stagedAppURL: stagedURL,
            stagingRootURL: service.paths.updateStagingDirectoryURL,
            currentBundleURL: currentBundleURL,
            currentVersionString: currentVersion,
            channel: updateChannel
        )
    }

    // MARK: - User Actions

    /// Pessimistically switches the subscribed update channel (`stable` / `beta` / `nightly`).
    ///
    /// Cancels any in-flight check/download/pre-fetch task, commits the channel preference to disk
    /// before mutating `updateChannel`, cleans up any ineligible staged bundle, and triggers a fresh
    /// manual check on the newly selected channel.
    public func selectUpdateChannel(_ newChannel: AppUpdateChannel) {
        guard enableIO else { return }
        guard !isLaunchingRelaunchSwap, !machine.state.isTerminalSwapLocked else { return }
        guard !isSwitchingChannel, newChannel != updateChannel else { return }

        switch machine.state {
        case .checking, .downloading:
            cancelActiveTaskAndResetProgress()
            _ = machine.transition(event: .cancelRequested(automaticOnly: false))
        default:
            break
        }
        clearUpToDateConfirmation()
        errorMessage = nil
        isSwitchingChannel = true
        syncSidebarBadgeTone()

        channelSwitchTask?.cancel()
        channelSwitchGeneration &+= 1
        let switchGen = channelSwitchGeneration

        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.channelSwitchGeneration == switchGen {
                    self.channelSwitchTask = nil
                    self.setManagedTask(nil, for: .channelSwitch)
                    self.isSwitchingChannel = false
                }
            }

            await self.waitForBootstrapIfNeeded()
            guard !Task.isCancelled, self.channelSwitchGeneration == switchGen else { return }

            do {
                let discardedStaged = try await self.service.switchChannel(to: newChannel)
                guard !Task.isCancelled, self.channelSwitchGeneration == switchGen else { return }

                self.isSwitchingChannel = false
                self.updateChannel = newChannel
                self.availableRelease = nil
                self.errorMessage = nil
                if !self.launchPromptMachine.state.isPresented {
                    self.launchPromptRelease = nil
                }
                if discardedStaged {
                    self.stagedManifest = nil
                    self.stagedAppURL = nil
                    _ = self.machine.transition(event: .invalidateStaged)
                }
                if !self.machine.baseline.isStagedReady && self.machine.baseline == .available {
                    _ = self.machine.transition(event: .reset)
                } else if self.machine.baseline == .stagedReadyWithNewerAvailable {
                    self.machine = AppUpdateMachine(initialState: .idle(baseline: .stagedReady))
                }
                self.syncSidebarBadgeTone()
                self.logApp(
                    .info,
                    "Switched update channel to '\(newChannel.rawValue)' (discardedStaged=\(discardedStaged))"
                )
                self.checkForUpdates()
            } catch is CancellationError {
                return
            } catch {
                guard self.channelSwitchGeneration == switchGen else { return }
                self.errorMessage = self.currentL10n().updateChannelSwitchFailed(self.localizedErrorMessage(for: error))
                self.logApp(
                    .error,
                    "Failed switching update channel to '\(newChannel.rawValue)': \(error.localizedDescription)"
                )
                self.syncSidebarBadgeTone()
            }
        }
        channelSwitchTask = task
        setManagedTask(task, for: .channelSwitch)
    }

    public func checkForUpdates() {
        guard enableIO, !isSwitchingChannel else { return }
        preferencesController?.clearSkippedUpdateVersion()
        let stateBefore = machine.state
        let triggeredFromRetry: Bool = {
            switch stateBefore {
            case .failed(let baseline, _), .backoff(let baseline, _):
                return !baseline.isStagedReady && baseline != .available
            default:
                return false
            }
        }()
        let effect = machine.transition(event: .manualCheckRequested)
        guard effect != .none || machine.state != stateBefore else {
            syncSidebarBadgeTone()
            return
        }
        clearUpToDateConfirmation()
        errorMessage = nil
        if case .performCheck = effect {
            activeCheckPresentation = triggeredFromRetry ? .retrying : .standard
        }
        syncSidebarBadgeTone()
        execute(effect: effect)
    }

    public func installAvailableUpdate() {
        guard enableIO, !isSwitchingChannel else { return }
        preferencesController?.clearSkippedUpdateVersion()
        clearUpToDateConfirmation()
        errorMessage = nil
        let effect = machine.transition(event: .manualInstallRequested)
        syncSidebarBadgeTone()
        execute(effect: effect)
    }

    public func relaunchToApplyStagedUpdate() {
        relaunchToApplyStagedUpdate(triggerSource: .settingsButton)
    }

    private func relaunchToApplyStagedUpdate(triggerSource: RelaunchTriggerSource) {
        guard enableIO, !isSwitchingChannel else { return }
        pendingRelaunchTriggerSource = triggerSource
        preferencesController?.clearSkippedUpdateVersion()
        clearUpToDateConfirmation()
        errorMessage = nil
        let effect = machine.transition(event: .relaunchStagedRequested)
        syncSidebarBadgeTone()
        execute(effect: effect)
    }

    public func clearSkippedUpdateVersion() {
        preferencesController?.clearSkippedUpdateVersion()
        syncSidebarBadgeTone()
    }

    // MARK: - Next-Launch Update Prompt Actions

    public func armSkipLaunchPrompt() {
        launchPromptErrorMessage = nil
        let effect = launchPromptMachine.transition(.armSkipRequested)
        syncLaunchPromptPresentation()
        executeLaunchPrompt(effect: effect)
    }

    public func pauseSkipArmTimer() {
        let effect = launchPromptMachine.transition(.skipHoverEntered)
        executeLaunchPrompt(effect: effect)
    }

    public func resumeSkipArmTimer() {
        let effect = launchPromptMachine.transition(.skipHoverExited)
        executeLaunchPrompt(effect: effect)
    }

    public func disarmSkipLaunchPrompt() {
        let effect = launchPromptMachine.transition(.disarmSkipRequested)
        executeLaunchPrompt(effect: effect)
    }

    public func confirmSkipLaunchPrompt() {
        guard let targetVersion = (launchPromptRelease ?? displayedRelease)?.version.tagString else {
            return
        }
        launchPromptErrorMessage = nil
        let effect = launchPromptMachine.transition(.confirmSkipRequested)
        syncLaunchPromptPresentation()
        executeLaunchPrompt(effect: effect, targetVersionTag: targetVersion)
    }

    public func clearLaunchPromptError() {
        launchPromptErrorMessage = nil
    }

    /// Optimistic instant dismiss for the current launch only (re-prompts on next launch).
    /// Blocked while an atomic skip write or relaunch swap is in flight to prevent split-brain state.
    public func remindLaterLaunchPrompt() {
        guard !launchPromptMachine.state.isPersistingSkip,
              !isLaunchingRelaunchSwap,
              !isRelaunchScheduled
        else {
            return
        }
        // Cancel an in-flight manual download triggered from the prompt so dismissing "Remind Later"
        // never surprises the user with an unexpected relaunch in the background.
        if case .downloading(.manual, _, _) = machine.state {
            cancelActiveUpdate()
        }
        let wasPresented = launchPromptMachine.state.isPresented
        launchPromptErrorMessage = nil
        let effect = launchPromptMachine.transition(.remindLaterRequested)
        executeLaunchPrompt(effect: effect)
        syncLaunchPromptPresentation()
        if wasPresented && !launchPromptMachine.state.isPresented {
            schedulePostLaunchPromptAutomaticCheckIfDue()
        }
    }

    /// Primary CTA from the launch prompt: relaunches immediately when staged ready, or starts
    /// an in-place verified download & swap when only prior-session metadata is cached.
    public func installOrRelaunchFromLaunchPrompt() {
        disarmSkipLaunchPrompt()
        launchPromptErrorMessage = nil
        preferencesController?.clearSkippedUpdateVersion()
        syncSidebarBadgeTone()

        guard enableIO else { return }

        // Defense-in-depth: never let an in-flight automatic background check/download block the user's explicit CTA.
        switch machine.state {
        case .checking(.automatic, _, _), .downloading(.automatic, _, _):
            cancelActiveTaskAndResetProgress()
            _ = machine.transition(event: .cancelRequested(automaticOnly: true))
            syncSidebarBadgeTone()
        default:
            break
        }

        if isLaunchPromptStagedReady {
            relaunchToApplyStagedUpdate(triggerSource: .launchPromptButton)
            return
        }

        if let promptRelease = launchPromptRelease, availableRelease == nil {
            availableRelease = promptRelease
            promoteColdStartBaseline(to: stagedManifest != nil ? .stagedReadyWithNewerAvailable : .available)
        }
        installAvailableUpdate()
    }

    public func cancelActiveUpdate() {
        guard enableIO else { return }
        switch machine.state {
        case .checking, .downloading:
            cancelActiveTaskAndResetProgress()
            _ = machine.transition(event: .cancelRequested(automaticOnly: false))
            syncSidebarBadgeTone()
            logApp(.info, "Cancelled active update task")
        default:
            break
        }
    }

    public func openReleasePage() {
        let fallbackURL = URL(string: "https://github.com/\(repository)/releases")
        guard let candidateURL = displayedRelease?.htmlURL ?? fallbackURL else { return }
        openReleaseURL(candidateURL)
    }

    public func openReleaseURL(_ candidateURL: URL) {
        guard enableIO else { return }
        guard candidateURL.scheme?.lowercased() == "https",
              let host = candidateURL.host?.lowercased(),
              GitHubReleaseUpdater.allowedGitHubHosts.contains(host)
        else {
            logApp(.warning, "Refused untrusted or invalid GitHub Releases URL: \(candidateURL.absoluteString)")
            return
        }
        logApp(.info, "Opened GitHub Releases page: \(candidateURL.absoluteString)")
        NSWorkspace.shared.open(candidateURL)
    }

    // MARK: - In-App Release Notes Feed

    /// Best available release entries for display (live loaded list, or last-known-good / staged / available fallback).
    public var displayedReleaseNotes: [ReleaseNoteEntry] {
        let stateEntries = releaseNotesMachine.state.entries
        if !stateEntries.isEmpty {
            return stateEntries
        }
        return fallbackReleaseNotesEntries()
    }

    private func fallbackReleaseNotesEntries() -> [ReleaseNoteEntry] {
        if !lastReleaseNotesEntries.isEmpty {
            return lastReleaseNotesEntries
        }
        var entries: [ReleaseNoteEntry] = []
        if let available = availableRelease {
            entries.append(ReleaseNoteEntry(from: available))
        }
        if let staged = stagedManifest?.release,
           !entries.contains(where: { $0.tagName == staged.tagName })
        {
            entries.append(ReleaseNoteEntry(from: staged))
        }
        return entries.sorted { $0.version > $1.version }
    }

    public func loadReleaseNotes(force: Bool = false) {
        if !force, case .loaded = releaseNotesMachine.state, !lastReleaseNotesEntries.isEmpty {
            return
        }
        guard enableIO || releaseNotesFetcher != nil else {
            let fallback = fallbackReleaseNotesEntries()
            if !fallback.isEmpty {
                let effect = releaseNotesMachine.transition(.requestLoad)
                if case .fetch(let gen) = effect {
                    _ = releaseNotesMachine.transition(.loadSucceeded(generation: gen, entries: fallback, fetchedAt: Date()))
                }
            }
            return
        }

        let effect = releaseNotesMachine.transition(.requestLoad)
        guard case .fetch(let generation) = effect else { return }

        releaseNotesTask?.cancel()
        let repo = repository
        let customFetcher = releaseNotesFetcher
        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.releaseNotesMachine.state.activeGeneration == generation {
                    self.releaseNotesTask = nil
                    self.setManagedTask(nil, for: .releaseNotes)
                }
            }

            let resolvedRoute: HTTPProxyRoute
            if customFetcher != nil && !self.enableIO {
                resolvedRoute = .direct
            } else {
                let preflight = await self.resolveEffectiveRoutePreflightAsync()
                guard !Task.isCancelled else { return }
                switch preflight {
                case .route(let route, _):
                    resolvedRoute = route
                case .blockedFailClosed:
                    let l10n = self.l10nProvider?() ?? L10n(.system)
                    let fallback = self.fallbackReleaseNotesEntries()
                    _ = self.releaseNotesMachine.transition(
                        .loadFailed(
                            generation: generation,
                            message: l10n.updateProxyBlockedError,
                            fallbackEntries: fallback
                        )
                    )
                    return
                }
            }

            do {
                let entries: [ReleaseNoteEntry]
                if let customFetcher {
                    entries = try await customFetcher(repo, resolvedRoute)
                } else {
                    entries = try await GitHubReleaseUpdater.fetchReleaseNotes(
                        repository: repo,
                        route: resolvedRoute,
                        limit: 12
                    )
                }
                guard !Task.isCancelled else { return }
                let now = Date()
                if !entries.isEmpty {
                    self.lastReleaseNotesEntries = entries
                    self.lastReleaseNotesFetchedAt = now
                }
                _ = self.releaseNotesMachine.transition(
                    .loadSucceeded(generation: generation, entries: entries, fetchedAt: now)
                )
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                let fallback = self.fallbackReleaseNotesEntries()
                _ = self.releaseNotesMachine.transition(
                    .loadFailed(
                        generation: generation,
                        message: error.localizedDescription,
                        fallbackEntries: fallback
                    )
                )
            }
        }
        releaseNotesTask = task
        setManagedTask(task, for: .releaseNotes)
    }

    public func cancelReleaseNotesLoad() {
        releaseNotesTask?.cancel()
        releaseNotesTask = nil
        setManagedTask(nil, for: .releaseNotes)
        _ = releaseNotesMachine.transition(
            .cancel(fallbackEntries: lastReleaseNotesEntries, fetchedAt: lastReleaseNotesFetchedAt)
        )
    }

    // MARK: - Effect Execution

    private func triggerAutomaticCheckIfDue(reason: String, forceCheckIfNotDue: Bool = false) async {
        guard enableIO, bootstrapPhase.isCompleted, !isSwitchingChannel else { return }
        guard !launchPromptMachine.state.isPresented else { return }
        guard preferencesController?.autoCheckForUpdates ?? true else { return }
        guard !machine.isBusy, !machine.state.isTerminalSwapLocked else { return }

        let channel = updateChannel

        if case .backoff(_, let backoffReason) = machine.state {
            switch backoffReason {
            case .proxyBlockedFailClosed:
                guard resolveUpdateNetworkRoute() != .blockedFailClosed else {
                    return
                }
                _ = machine.transition(event: .proxyRouteRecovered)
                syncSidebarBadgeTone()

            case .networkError, .rateLimited, .checksumFailed, .signatureFailed, .installFailed:
                let elapsed = await service.isBackoffElapsed(channel: channel)
                guard enableIO, !isSwitchingChannel, self.updateChannel == channel else { return }
                guard !launchPromptMachine.state.isPresented, (preferencesController?.autoCheckForUpdates ?? true) else { return }
                guard !machine.isBusy, !machine.state.isTerminalSwapLocked else { return }
                guard elapsed else {
                    return
                }
                if case .backoff(_, let currentReason) = machine.state,
                   currentReason != .proxyBlockedFailClosed {
                    _ = machine.transition(event: .backoffElapsed)
                    syncSidebarBadgeTone()
                }
            }
        }

        let isDue: Bool
        if forceCheckIfNotDue {
            isDue = true
        } else {
            isDue = await service.isAutomaticCheckDue(channel: channel)
        }
        guard isDue else { return }
        guard enableIO, !isSwitchingChannel, self.updateChannel == channel else { return }
        guard !launchPromptMachine.state.isPresented, (preferencesController?.autoCheckForUpdates ?? true) else { return }
        guard !machine.isBusy, !machine.state.isTerminalSwapLocked else { return }

        let effect = machine.transition(event: .autoCheckRequested)
        syncSidebarBadgeTone()
        if effect != .none {
            logApp(.debug, "Triggered automatic update check (reason=\(reason), channel=\(channel.rawValue))")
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

    private func cancelActiveTaskAndResetProgress() {
        activeTask?.cancel()
        activeTask = nil
        setManagedTask(nil, for: .active)
        _ = nextGeneration()
        resetProgress()
    }

    private func resetProgress() {
        progressSnapshot = nil
        overallProgressFraction = 0.0
        isProgressIndeterminate = false
        downloadReceivedBytes = 0
        downloadExpectedBytes = nil
    }

    private func runCheck(origin: AppUpdateTriggerOrigin) {
        activeTask?.cancel()
        let generation = nextGeneration()
        let version = currentVersion
        let channel = updateChannel

        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.jobGeneration == generation {
                    self.activeTask = nil
                    self.setManagedTask(nil, for: .active)
                }
            }
            await self.waitForBootstrapIfNeeded()
            guard !Task.isCancelled, self.jobGeneration == generation, self.updateChannel == channel else { return }
            let routePolicy = self.preferencesController?.updateProxyPolicy ?? .automatic
            let resolvedRoute = await self.resolveEffectiveRoutePreflightAsync()
            guard !Task.isCancelled, self.jobGeneration == generation, self.updateChannel == channel else { return }

            switch resolvedRoute {
            case .blockedFailClosed:
                if origin == .manual {
                    self.errorMessage = self.currentL10n().updateProxyBlockedError
                    self.logApp(.warning, "Manual update check blocked by fail-closed proxy policy (channel=\(channel.rawValue), current=\(version), policy=\(routePolicy.rawValue))")
                } else {
                    self.logApp(.warning, "Deferred automatic update check: proxy not ready under fail-closed policy (channel=\(channel.rawValue), current=\(version), policy=\(routePolicy.rawValue))")
                }
                let nextEffect = self.machine.transition(event: .checkFailed(reason: .proxyBlockedFailClosed))
                self.syncSidebarBadgeTone()
                self.execute(effect: nextEffect)
                return

            case .route(let route, let fallbackNote):
                if let fallbackNote {
                    self.logApp(origin == .manual ? .warning : .info, fallbackNote)
                }
                self.logApp(
                    .info,
                    "Checking for updates (origin=\(origin.rawValue), channel=\(channel.rawValue), current=\(version), policy=\(routePolicy.rawValue), repo=\(self.repository), route=\(Self.describeRoute(route)))"
                )
                do {
                    let result = try await self.service.checkForUpdate(
                        currentVersionString: version,
                        route: route,
                        channel: channel
                    )
                    guard !Task.isCancelled, self.jobGeneration == generation, self.updateChannel == channel else { return }
                    switch result {
                    case .upToDate(let current, let latestTag):
                        self.errorMessage = nil
                        self.lastCheckedAt = Date()
                        if !self.machine.baseline.isStagedReady {
                            self.availableRelease = nil
                        } else if let stagedRelease = self.stagedManifest?.release {
                            self.availableRelease = stagedRelease
                        }
                        let nextEffect = self.machine.transition(event: .checkUpToDate)
                        if origin == .manual {
                            self.flashUpToDateConfirmation()
                        }
                        self.syncSidebarBadgeTone()
                        self.logApp(.info, "Update check complete: up to date (origin=\(origin.rawValue), channel=\(channel.rawValue), current=\(current), latest=\(latestTag))")
                        self.execute(effect: nextEffect)

                    case .available(let release):
                        self.errorMessage = nil
                        self.lastCheckedAt = Date()
                        self.availableRelease = release
                        let autoDownloadEnabled = (self.preferencesController?.autoCheckForUpdates ?? true)
                            && (self.preferencesController?.autoDownloadUpdates ?? true)
                        let alreadyStagedSameOrNewer = (self.stagedManifest?.release.version).map { $0 >= release.version } ?? false
                        let supersedesStaged = (self.stagedManifest?.release.version).map { release.version > $0 } ?? false
                        let versionSkipped = self.isVersionSkipped(release.version)
                        let shouldAutoDownload = autoDownloadEnabled && !alreadyStagedSameOrNewer && !versionSkipped
                        let nextEffect = self.machine.transition(
                            event: .checkFoundUpdate(
                                autoDownloadEnabled: shouldAutoDownload,
                                supersedesStaged: supersedesStaged
                            )
                        )
                        // Mid-session discovery stays strictly silent until next launch (never pops up mid-session).
                        let promptEffect = self.launchPromptMachine.transition(.midSessionUpdateDiscovered)
                        self.executeLaunchPrompt(effect: promptEffect)
                        self.syncLaunchPromptPresentation()
                        if origin == .manual && alreadyStagedSameOrNewer && !supersedesStaged {
                            self.flashUpToDateConfirmation()
                        } else {
                            self.clearUpToDateConfirmation()
                        }
                        self.syncSidebarBadgeTone()
                        self.logApp(
                            .info,
                            "Update check found release \(release.tagName) (origin=\(origin.rawValue), channel=\(channel.rawValue), asset=\(release.dmgAsset.name), sizeBytes=\(release.dmgAsset.size), autoDownload=\(shouldAutoDownload), alreadyStaged=\(alreadyStagedSameOrNewer), skipped=\(versionSkipped))"
                        )
                        self.execute(effect: nextEffect)
                    }
                } catch is CancellationError {
                    return
                } catch let error as GitHubReleaseUpdaterError {
                    guard self.jobGeneration == generation else { return }
                    if origin == .manual {
                        self.errorMessage = self.currentL10n().updateErrorMessage(error)
                        self.logApp(.error, "Manual update check failed (channel=\(channel.rawValue), current=\(version), policy=\(routePolicy.rawValue), route=\(Self.describeRoute(route)), kind=\(error.failureKind.rawValue)): \(error.localizedDescription)")
                    } else {
                        self.logApp(.warning, "Automatic update check failed (channel=\(channel.rawValue), current=\(version), policy=\(routePolicy.rawValue), route=\(Self.describeRoute(route)), kind=\(error.failureKind.rawValue)): \(error.localizedDescription)")
                    }
                    let nextEffect = self.machine.transition(event: .checkFailed(reason: error.failureKind))
                    self.syncSidebarBadgeTone()
                    self.execute(effect: nextEffect)
                } catch {
                    guard self.jobGeneration == generation else { return }
                    if origin == .manual {
                        self.errorMessage = self.localizedErrorMessage(for: error)
                        self.logApp(.error, "Manual update check failed (channel=\(channel.rawValue), current=\(version), policy=\(routePolicy.rawValue), route=\(Self.describeRoute(route))): \(error.localizedDescription)")
                    } else {
                        self.logApp(.warning, "Automatic update check failed (channel=\(channel.rawValue), current=\(version), policy=\(routePolicy.rawValue), route=\(Self.describeRoute(route))): \(error.localizedDescription)")
                    }
                    let nextEffect = self.machine.transition(event: .checkFailed(reason: .networkError))
                    self.syncSidebarBadgeTone()
                    self.execute(effect: nextEffect)
                }
            }
        }
        activeTask = task
        setManagedTask(task, for: .active)
    }

    private func runStageDownload(origin: AppUpdateTriggerOrigin) {
        guard let release = availableRelease else {
            resetProgress()
            _ = machine.transition(event: .downloadFailed(reason: .installFailed))
            syncSidebarBadgeTone()
            return
        }

        activeTask?.cancel()
        let generation = nextGeneration()
        let bundleURL = currentBundleURL
        let channel = updateChannel

        let initialExpectedBytes: Int64? = release.dmgAsset.size > 0 ? release.dmgAsset.size : nil
        let initialSnapshot = AppUpdateProgressSnapshot(
            stage: .downloading,
            stageFraction: initialExpectedBytes != nil ? 0.0 : nil,
            receivedBytes: 0,
            expectedBytes: initialExpectedBytes
        )
        progressSnapshot = initialSnapshot
        overallProgressFraction = initialSnapshot.overallFraction
        isProgressIndeterminate = initialSnapshot.isIndeterminate
        downloadReceivedBytes = 0
        downloadExpectedBytes = initialExpectedBytes

        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.jobGeneration == generation {
                    self.activeTask = nil
                    self.setManagedTask(nil, for: .active)
                }
            }
            await self.waitForBootstrapIfNeeded()
            guard !Task.isCancelled, self.jobGeneration == generation, self.updateChannel == channel else { return }
            let routePolicy = self.preferencesController?.updateProxyPolicy ?? .automatic
            let resolvedRoute = await self.resolveEffectiveRoutePreflightAsync()
            guard !Task.isCancelled, self.jobGeneration == generation, self.updateChannel == channel else { return }

            switch resolvedRoute {
            case .blockedFailClosed:
                self.resetProgress()
                if origin == .manual {
                    self.errorMessage = self.currentL10n().updateProxyBlockedError
                    if self.launchPromptMachine.state.isPresented {
                        self.launchPromptErrorMessage = self.errorMessage
                    }
                    self.logApp(.warning, "Manual update download blocked by fail-closed proxy policy (version=\(release.tagName), policy=\(routePolicy.rawValue))")
                } else {
                    self.logApp(.warning, "Automatic update download deferred: proxy not ready under fail-closed policy (version=\(release.tagName), policy=\(routePolicy.rawValue))")
                }
                _ = self.machine.transition(event: .downloadFailed(reason: .proxyBlockedFailClosed))
                self.syncSidebarBadgeTone()
                return

            case .route(let route, let fallbackNote):
                if let fallbackNote {
                    self.logApp(origin == .manual ? .warning : .info, fallbackNote)
                }
                self.logApp(
                    .info,
                    "Staging update \(release.tagName) (origin=\(origin.rawValue), channel=\(channel.rawValue), asset=\(release.dmgAsset.name), sizeBytes=\(release.dmgAsset.size), policy=\(routePolicy.rawValue), route=\(Self.describeRoute(route)))"
                )

                let (progressStream, progressContinuation) = AsyncStream<(AppUpdateInstallStage, HTTPFileDownloadProgress?)>.makeStream(
                    bufferingPolicy: .bufferingNewest(1)
                )
                let consumerTask = Task { @MainActor [weak self] in
                    for await (stage, downloadProgress) in progressStream {
                        guard let self, self.jobGeneration == generation else { break }
                        self.applyProgressUpdate(stage: stage, downloadProgress: downloadProgress)
                    }
                }
                defer {
                    progressContinuation.finish()
                    consumerTask.cancel()
                }

                do {
                    let outcome = try await self.service.stageUpdate(
                        release: release,
                        currentBundleURL: bundleURL,
                        route: route,
                        origin: origin,
                        channel: channel
                    ) { stage, downloadProgress in
                        progressContinuation.yield((stage, downloadProgress))
                    }
                    progressContinuation.finish()
                    await consumerTask.value

                    guard !Task.isCancelled, self.jobGeneration == generation, self.updateChannel == channel else { return }
                    switch outcome {
                    case .staged(let manifest, let stagedURL, _):
                        self.stagedManifest = manifest
                        self.stagedAppURL = stagedURL
                        self.errorMessage = nil
                        if origin == .automatic {
                            let promptEffect = self.launchPromptMachine.transition(.midSessionUpdateDiscovered)
                            self.executeLaunchPrompt(effect: promptEffect)
                            self.syncLaunchPromptPresentation()
                        }
                        let relaunchImmediately = (origin == .manual)
                        if relaunchImmediately {
                            self.pendingRelaunchTriggerSource = .manualDownloadCompletion
                        }
                        self.logApp(
                            .info,
                            "Staged update \(manifest.release.tagName) ready (origin=\(origin.rawValue), relaunchImmediately=\(relaunchImmediately), filesHashed=\(manifest.criticalFileHashes.count))"
                        )
                        let nextEffect = self.machine.transition(
                            event: .downloadStagedReady(relaunchImmediately: relaunchImmediately)
                        )
                        if nextEffect == .none {
                            self.resetProgress()
                        }
                        self.syncSidebarBadgeTone()
                        self.execute(effect: nextEffect)

                    case .openedInstaller(let dmgURL):
                        self.resetProgress()
                        self.errorMessage = nil
                        _ = self.machine.transition(event: .downloadOpenedInstaller)
                        if self.launchPromptMachine.state.isPresented {
                            let promptEffect = self.launchPromptMachine.transition(.dismissForLaunch)
                            self.executeLaunchPrompt(effect: promptEffect)
                            self.syncLaunchPromptPresentation()
                        }
                        self.syncSidebarBadgeTone()
                        self.logApp(.info, "Prepared verified installer DMG for \(release.tagName) (origin=\(origin.rawValue), file=\(dmgURL.lastPathComponent))")
                        if origin == .manual {
                            NSWorkspace.shared.activateFileViewerSelecting([dmgURL])
                        }

                    case .skippedNonWritableTarget:
                        self.resetProgress()
                        _ = self.machine.transition(event: .downloadSkippedNonWritableTarget)
                        self.syncSidebarBadgeTone()
                        self.logApp(.info, "Skipped staging \(release.tagName): target bundle path is not writable for in-place swap")
                    }
                } catch is CancellationError {
                    progressContinuation.finish()
                    consumerTask.cancel()
                    return
                } catch let error as GitHubReleaseUpdaterError {
                    progressContinuation.finish()
                    consumerTask.cancel()
                    guard self.jobGeneration == generation else { return }
                    let failedStage = self.currentInstallStage?.rawValue ?? "unknown"
                    self.resetProgress()
                    if origin == .manual {
                        self.errorMessage = self.currentL10n().updateErrorMessage(error)
                        if self.launchPromptMachine.state.isPresented {
                            self.launchPromptErrorMessage = self.errorMessage
                        }
                        self.logApp(.error, "Update download/stage failed (version=\(release.tagName), stage=\(failedStage), kind=\(error.failureKind.rawValue)): \(error.localizedDescription)")
                    } else {
                        await self.service.recordDownloadFailureBackoff(channel: channel)
                        self.logApp(.warning, "Automatic update download/stage deferred (version=\(release.tagName), stage=\(failedStage), kind=\(error.failureKind.rawValue)): \(error.localizedDescription)")
                    }
                    guard self.jobGeneration == generation, self.updateChannel == channel else { return }
                    _ = self.machine.transition(event: .downloadFailed(reason: error.failureKind))
                    self.syncSidebarBadgeTone()
                } catch {
                    progressContinuation.finish()
                    consumerTask.cancel()
                    guard self.jobGeneration == generation else { return }
                    let failedStage = self.currentInstallStage?.rawValue ?? "unknown"
                    self.resetProgress()
                    if origin == .manual {
                        self.errorMessage = self.localizedErrorMessage(for: error)
                        if self.launchPromptMachine.state.isPresented {
                            self.launchPromptErrorMessage = self.errorMessage
                        }
                        self.logApp(.error, "Update download/stage failed (version=\(release.tagName), stage=\(failedStage)): \(error.localizedDescription)")
                    } else {
                        await self.service.recordDownloadFailureBackoff(channel: channel)
                        self.logApp(.warning, "Automatic update download/stage deferred (version=\(release.tagName), stage=\(failedStage)): \(error.localizedDescription)")
                    }
                    guard self.jobGeneration == generation, self.updateChannel == channel else { return }
                    _ = self.machine.transition(event: .downloadFailed(reason: .installFailed))
                    self.syncSidebarBadgeTone()
                }
            }
        }
        activeTask = task
        setManagedTask(task, for: .active)
    }

    private func applyProgressUpdate(
        stage: AppUpdateInstallStage,
        downloadProgress: HTTPFileDownloadProgress?
    ) {
        guard case .downloading = machine.state else { return }
        _ = machine.transition(event: .stageAdvanced(stage))
        guard currentInstallStage == stage else { return }

        let snapshot: AppUpdateProgressSnapshot
        if stage == .downloading, let downloadProgress {
            snapshot = AppUpdateProgressSnapshot(
                stage: .downloading,
                stageFraction: downloadProgress.fraction,
                receivedBytes: downloadProgress.receivedBytes,
                expectedBytes: downloadProgress.expectedBytes
            )
            downloadReceivedBytes = max(downloadReceivedBytes, downloadProgress.receivedBytes)
            if let expected = downloadProgress.expectedBytes, expected > 0 {
                downloadExpectedBytes = expected
            }
        } else {
            snapshot = AppUpdateProgressSnapshot(
                stage: stage,
                stageFraction: nil,
                receivedBytes: downloadReceivedBytes,
                expectedBytes: downloadExpectedBytes
            )
        }

        let nextFraction = max(overallProgressFraction, snapshot.overallFraction)
        let currentPercent = min(99, max(0, Int(floor(overallProgressFraction * 100.0))))
        let nextPercent = min(99, max(0, Int(floor(nextFraction * 100.0))))
        let stageChanged = progressSnapshot?.stage != snapshot.stage
        let indeterminateChanged = isProgressIndeterminate != snapshot.isIndeterminate

        // 1% quantized UI publish throttling to prevent raw byte-tick redraw storms.
        guard stageChanged || indeterminateChanged || nextPercent > currentPercent else {
            return
        }

        progressSnapshot = snapshot
        isProgressIndeterminate = snapshot.isIndeterminate
        overallProgressFraction = nextFraction
    }

    private func runLaunchRelaunchSwap() {
        let triggerSource = pendingRelaunchTriggerSource
        pendingRelaunchTriggerSource = .unknown

        guard let manifest = stagedManifest, let stagedURL = stagedAppURL else {
            let localized = currentL10n().updateStagedArtifactMissing
            logApp(.error, "Staged update artifact is missing during relaunch swap (source=\(triggerSource.rawValue))")
            errorMessage = localized
            if launchPromptMachine.state.isPresented {
                launchPromptErrorMessage = localized
            }
            stagedManifest = nil
            stagedAppURL = nil
            resetProgress()
            _ = machine.transition(event: .relaunchSwapFailed(reason: .installFailed))
            _ = machine.transition(event: .invalidateStaged)
            syncSidebarBadgeTone()
            return
        }

        activeTask?.cancel()
        let generation = nextGeneration()
        let bundleURL = currentBundleURL

        let swapSnapshot = AppUpdateProgressSnapshot(stage: .schedulingSwap)
        progressSnapshot = swapSnapshot
        isProgressIndeterminate = false
        overallProgressFraction = max(overallProgressFraction, swapSnapshot.overallFraction)

        logApp(
            .info,
            "Starting relaunch swap (source=\(triggerSource.rawValue), targetVersion=\(manifest.release.tagName), targetApp=\(bundleURL.path), stagedApp=\(stagedURL.path))"
        )

        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.jobGeneration == generation {
                    self.activeTask = nil
                    self.setManagedTask(nil, for: .active)
                }
            }
            do {
                let targetAppURL = try await self.service.scheduleRelaunchSwap(
                    manifest: manifest,
                    stagedAppURL: stagedURL,
                    currentBundleURL: bundleURL
                )
                guard self.jobGeneration == generation else { return }
                _ = self.machine.transition(event: .relaunchSwapScriptLaunched)
                self.overallProgressFraction = 1.0
                self.isProgressIndeterminate = false
                self.errorMessage = nil
                self.syncSidebarBadgeTone()
                self.logApp(
                    .info,
                    "Update \(manifest.release.tagName) verified and scheduled (source=\(triggerSource.rawValue), targetApp=\(targetAppURL.path)); requesting safe termination after 250ms hitstop"
                )
                do {
                    try await Task.sleep(for: .milliseconds(250))
                } catch is CancellationError {
                    // Swap script is already launched; proceed to terminate cleanly.
                }
                let reason = "update-relaunch-\(manifest.release.tagName)"
                let syncPromptBeforeTerminate: @MainActor () -> Void = { [weak self] in
                    self?.dismissLaunchPromptForSwapTermination()
                }
                if let customTermination = self.safeTerminationHandler {
                    customTermination(reason, syncPromptBeforeTerminate)
                } else {
                    SafeAppTermination.requestSafeTermination(
                        reason: reason,
                        beforeSchedule: syncPromptBeforeTerminate
                    )
                }
            } catch is CancellationError {
                guard self.jobGeneration == generation else { return }
                self.resetProgress()
                _ = self.machine.transition(event: .relaunchSwapFailed(reason: .installFailed))
                self.syncSidebarBadgeTone()
            } catch let error as GitHubReleaseUpdaterError {
                guard self.jobGeneration == generation else { return }
                Self.logger.error("Failed launching relaunch swap: \(error.localizedDescription, privacy: .public)")
                self.logApp(.error, "Failed launching relaunch swap (source=\(triggerSource.rawValue), targetVersion=\(manifest.release.tagName), kind=\(error.failureKind.rawValue)): \(error.localizedDescription)")
                self.resetProgress()
                self.errorMessage = self.currentL10n().updateErrorMessage(error)
                if self.launchPromptMachine.state.isPresented {
                    self.launchPromptErrorMessage = self.errorMessage
                }
                let failureKind = error.failureKind
                _ = self.machine.transition(event: .relaunchSwapFailed(reason: failureKind))
                if Self.shouldInvalidateStagedBundle(for: error) {
                    self.stagedManifest = nil
                    self.stagedAppURL = nil
                    _ = self.machine.transition(event: .invalidateStaged)
                    self.syncSidebarBadgeTone()
                    await self.service.clearStagingDirectory()
                    guard self.jobGeneration == generation else { return }
                }
                self.syncSidebarBadgeTone()
            } catch {
                guard self.jobGeneration == generation else { return }
                Self.logger.error("Failed launching relaunch swap: \(error.localizedDescription, privacy: .public)")
                self.logApp(.error, "Failed launching relaunch swap (source=\(triggerSource.rawValue), targetVersion=\(manifest.release.tagName)): \(error.localizedDescription)")
                self.resetProgress()
                self.errorMessage = self.localizedErrorMessage(for: error)
                if self.launchPromptMachine.state.isPresented {
                    self.launchPromptErrorMessage = self.errorMessage
                }
                _ = self.machine.transition(event: .relaunchSwapFailed(reason: .installFailed))
                self.syncSidebarBadgeTone()
            }
        }
        activeTask = task
        setManagedTask(task, for: .active)
    }

    private func dismissLaunchPromptForSwapTermination() {
        if launchPromptMachine.state.isPresented {
            let promptEffect = launchPromptMachine.transition(.dismissForLaunch)
            executeLaunchPrompt(effect: promptEffect)
            syncLaunchPromptPresentation()
        }
    }

    private static func shouldInvalidateStagedBundle(for error: GitHubReleaseUpdaterError) -> Bool {
        switch error {
        case .checksumVerificationFailed, .codeSignatureVerificationFailed:
            return true
        case .invalidVersion, .invalidRepository, .invalidReleasePayload, .rateLimited,
             .networkFailed, .noMatchingAsset, .insecureDownloadURL, .downloadSizeExceeded,
             .dmgMountFailed, .appNotFoundInDMG, .appStagingFailed, .swapScriptLaunchFailed:
            return false
        }
    }

    private func isProxyBlockedState(_ state: AppUpdateMachine.State) -> Bool {
        switch state {
        case .backoff(_, .proxyBlockedFailClosed), .failed(_, .proxyBlockedFailClosed):
            return true
        default:
            return false
        }
    }

    private func flashUpToDateConfirmation() {
        upToDateConfirmationTask?.cancel()
        upToDateStatusPhase = .showingUpToDate
        let task = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(2000))
            } catch {
                return
            }
            guard !Task.isCancelled, let self else { return }
            self.upToDateConfirmationTask = nil
            self.setManagedTask(nil, for: .upToDateConfirmation)
            self.upToDateStatusPhase = .idle
        }
        upToDateConfirmationTask = task
        setManagedTask(task, for: .upToDateConfirmation)
    }

    private func clearUpToDateConfirmation() {
        upToDateConfirmationTask?.cancel()
        upToDateConfirmationTask = nil
        setManagedTask(nil, for: .upToDateConfirmation)
        if upToDateStatusPhase != .idle {
            upToDateStatusPhase = .idle
        }
    }

    private func currentL10n() -> L10n {
        l10nProvider?() ?? preferencesController?.l10n ?? L10n(.system)
    }

    private func localizedErrorMessage(for error: any Error) -> String {
        if let updaterError = error as? GitHubReleaseUpdaterError {
            return currentL10n().updateErrorMessage(updaterError)
        }
        return error.localizedDescription
    }

    private func syncSidebarBadgeTone() {
        if !isChecking && activeCheckPresentation != .standard {
            activeCheckPresentation = .standard
        }
        let nextTone: StatusDotTone? = {
            if isRelaunchScheduled || isLaunchingRelaunchSwap {
                return .green
            }
            if isCurrentUpdateSkipped {
                return nil
            }
            if hasSupersedingUpdate || machine.baseline == .available {
                return .amber
            }
            if isStagedReady {
                return .green
            }
            return nil
        }()
        if sidebarBadgeTone != nextTone {
            sidebarBadgeTone = nextTone
        }
    }

    // MARK: - Next-Launch Prompt Helpers

    private func isVersionSkipped(_ version: AppSemanticVersion) -> Bool {
        AppUpdateLaunchPromptEligibility.isVersionSkipped(
            version,
            skippedVersionRaw: preferencesController?.skippedUpdateVersion
        )
    }

    /// Hydrates staged bundle and/or prior-session cached release on cold start and promotes
    /// `machine` baseline so "Download & Update" is never a no-op when only cache exists.
    private func applyColdStartHydratedArtifacts(_ hydrated: HydratedUpdateState) -> GitHubReleaseInfo? {
        var highestCandidate: GitHubReleaseInfo?

        if let manifest = hydrated.stagedManifest, let stagedURL = hydrated.stagedAppURL {
            let wasStaged = machine.baseline.isStagedReady
            _ = machine.transition(event: .hydrateStagedReady)
            if !wasStaged && machine.baseline.isStagedReady {
                stagedManifest = manifest
                stagedAppURL = stagedURL
                if availableRelease == nil {
                    availableRelease = manifest.release
                }
                logApp(.info, "Hydrated verified staged update \(manifest.release.tagName)")
            }
            highestCandidate = manifest.release
        }

        if let cached = hydrated.cachedAvailableRelease {
            if let staged = hydrated.stagedManifest {
                if cached.version > staged.release.version {
                    availableRelease = cached
                    promoteColdStartBaseline(to: .stagedReadyWithNewerAvailable)
                    highestCandidate = cached
                    logApp(.info, "Hydrated superseding cached update \(cached.tagName) over staged \(staged.release.tagName)")
                }
            } else {
                if availableRelease == nil || cached.version > availableRelease!.version {
                    availableRelease = cached
                }
                promoteColdStartBaseline(to: .available)
                highestCandidate = cached
                logApp(.info, "Hydrated prior-session cached update \(cached.tagName)")
            }
        }

        return highestCandidate
    }

    private func promoteColdStartBaseline(to targetBaseline: AppUpdatePreparedBaseline) {
        switch machine.state {
        case .idle(.none), .upToDate:
            machine = AppUpdateMachine(initialState: .idle(baseline: targetBaseline))
        case .idle(.stagedReady) where targetBaseline == .stagedReadyWithNewerAvailable:
            machine = AppUpdateMachine(initialState: .idle(baseline: .stagedReadyWithNewerAvailable))
        case .checking(let origin, .none, let pending):
            machine = AppUpdateMachine(
                initialState: .checking(origin: origin, baseline: targetBaseline, pendingManualCheck: pending)
            )
        case .checking(let origin, .stagedReady, let pending) where targetBaseline == .stagedReadyWithNewerAvailable:
            machine = AppUpdateMachine(
                initialState: .checking(origin: origin, baseline: .stagedReadyWithNewerAvailable, pendingManualCheck: pending)
            )
        default:
            break
        }
    }

    private func syncLaunchPromptPresentation() {
        let nextPresented = launchPromptMachine.state.isPresented
        if launchPromptPresentedStorage != nextPresented {
            launchPromptPresentedStorage = nextPresented
        }
    }

    private func executeLaunchPrompt(
        effect: AppUpdateLaunchPromptMachine.Effect,
        targetVersionTag: String? = nil
    ) {
        switch effect {
        case .none:
            return

        case .startSkipDisarmTimer(let armGen, let coyoteGrace):
            cancelLaunchPromptTimerTask()
            let duration = coyoteGrace ? skipArmCoyoteDurationSeconds : skipArmInitialDurationSeconds
            let task = Task { [weak self] in
                do {
                    try await Task.sleep(for: .milliseconds(Int((duration * 1_000).rounded())))
                } catch {
                    return
                }
                guard !Task.isCancelled, let self else { return }
                self.launchPromptTimerTask = nil
                self.setManagedTask(nil, for: .launchPromptTimer)
                _ = self.launchPromptMachine.transition(.skipArmTimedOut(armGeneration: armGen))
                self.syncLaunchPromptPresentation()
            }
            launchPromptTimerTask = task
            setManagedTask(task, for: .launchPromptTimer)

        case .cancelSkipDisarmTimer:
            cancelLaunchPromptTimerTask()

        case .persistSkip(let armGen):
            cancelLaunchPromptTimerTask()
            launchPromptPersistTask?.cancel()
            guard let versionTag = targetVersionTag else {
                _ = launchPromptMachine.transition(.skipPersistFailed(armGeneration: armGen))
                syncLaunchPromptPresentation()
                return
            }
            let task = Task { [weak self] in
                guard let self else { return }
                defer {
                    if self.launchPromptMachine.state.activeArmGeneration == armGen {
                        self.launchPromptPersistTask = nil
                        self.setManagedTask(nil, for: .launchPromptPersist)
                    }
                }
                guard let prefs = self.preferencesController else {
                    self.logApp(.error, "Skipped update persistence failed: preferences store unavailable")
                    self.launchPromptErrorMessage = self.currentL10n().updatePromptSkipSaveFailed
                    _ = self.launchPromptMachine.transition(.skipPersistFailed(armGeneration: armGen))
                    self.syncLaunchPromptPresentation()
                    return
                }
                let result = await prefs.persistSkippedUpdateVersion(versionTag)
                guard !Task.isCancelled else { return }
                switch result {
                case .success:
                    self.launchPromptErrorMessage = nil
                    let nextEffect = self.launchPromptMachine.transition(.skipPersistSucceeded(armGeneration: armGen))
                    self.syncLaunchPromptPresentation()
                    self.syncSidebarBadgeTone()
                    self.executeLaunchPrompt(effect: nextEffect)
                case .failure(let error):
                    self.logApp(.error, "Failed persisting skipped update version \(versionTag): \(error.localizedDescription)")
                    self.launchPromptErrorMessage = self.currentL10n().updatePromptSkipSaveFailed
                    _ = self.launchPromptMachine.transition(.skipPersistFailed(armGeneration: armGen))
                    self.syncLaunchPromptPresentation()
                    self.syncSidebarBadgeTone()
                }
            }
            launchPromptPersistTask = task
            setManagedTask(task, for: .launchPromptPersist)

        case .startHitstopDismissTimer(let armGen):
            cancelLaunchPromptTimerTask()
            let duration = skipHitstopDurationSeconds
            let task = Task { [weak self] in
                do {
                    try await Task.sleep(for: .milliseconds(Int((duration * 1_000).rounded())))
                } catch {
                    return
                }
                guard !Task.isCancelled, let self else { return }
                self.launchPromptTimerTask = nil
                self.setManagedTask(nil, for: .launchPromptTimer)
                _ = self.launchPromptMachine.transition(.hitstopCompleted(armGeneration: armGen))
                self.syncLaunchPromptPresentation()
                if !self.launchPromptMachine.state.isPresented {
                    self.schedulePostLaunchPromptAutomaticCheckIfDue()
                }
            }
            launchPromptTimerTask = task
            setManagedTask(task, for: .launchPromptTimer)

        case .cancelAllPromptTimers:
            cancelAllLaunchPromptTimers()
        }
    }

    private func schedulePostLaunchPromptAutomaticCheckIfDue() {
        guard enableIO, bootstrapPhase.isCompleted else { return }
        Task { [weak self] in
            await self?.triggerAutomaticCheckIfDue(reason: "post-launch-prompt")
        }
    }

    private func cancelLaunchPromptTimerTask() {
        launchPromptTimerTask?.cancel()
        launchPromptTimerTask = nil
        setManagedTask(nil, for: .launchPromptTimer)
    }

    private func cancelAllLaunchPromptTimers() {
        cancelLaunchPromptTimerTask()
        launchPromptPersistTask?.cancel()
        launchPromptPersistTask = nil
        setManagedTask(nil, for: .launchPromptPersist)
    }

    private func logApp(_ level: AppLogLevel, _ message: String) {
        guard enableIO else { return }
        AppLogCenter.shared.log(level, category: .app, source: "AppUpdateViewModel", message)
    }
}
