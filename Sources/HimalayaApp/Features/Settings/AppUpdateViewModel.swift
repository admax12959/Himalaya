import AppKit
import Foundation
import HimalayaCore
import HimalayaInfra
import os

@MainActor
@Observable
public final class AppUpdateViewModel {
    private nonisolated static let logger = Logger(subsystem: "dev.himalaya.app", category: "AppUpdateViewModel")

    public private(set) var machine: AppUpdateMachine = AppUpdateMachine()
    public let currentVersion: String
    public let currentBuild: String
    public let enableIO: Bool

    @ObservationIgnored private let proxyHub: ProxyHubViewModel?
    @ObservationIgnored private let repository: String

    public init(
        proxyHub: ProxyHubViewModel? = nil,
        repository: String = GitHubReleaseUpdater.defaultRepository,
        enableIO: Bool = true,
        overrideVersion: String? = nil,
        overrideBuild: String? = nil,
        overrideState: AppUpdateMachine.State? = nil
    ) {
        self.proxyHub = proxyHub
        self.repository = repository
        self.enableIO = enableIO
        self.currentVersion = overrideVersion
            ?? (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)
            ?? "0.5.1"
        self.currentBuild = overrideBuild
            ?? (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String)
            ?? "51"
        if let overrideState {
            self.machine = AppUpdateMachine(initialState: overrideState)
        }
    }

    // MARK: - Derived State Projections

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

    public var isInstalling: Bool {
        if case .installing = machine.state {
            return true
        }
        return false
    }

    public var isReadyToRelaunch: Bool {
        if case .readyToRelaunch = machine.state {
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

    public var availableRelease: GitHubReleaseInfo? {
        switch machine.state {
        case .updateAvailable(let release),
             .installing(let release, _, _),
             .readyToRelaunch(let release),
             .openedInstaller(let release, _):
            return release
        case .idle, .checking, .upToDate, .failed:
            return nil
        }
    }

    public var errorMessage: String? {
        if case .failed(let message) = machine.state {
            return message
        }
        return nil
    }

    public var versionDisplayText: String {
        if currentBuild.isEmpty {
            return "v\(currentVersion)"
        }
        return "v\(currentVersion) (\(currentBuild))"
    }

    public var overallProgressFraction: Double {
        switch machine.state {
        case .installing(_, let stage, let stageProgress):
            let clamped = min(max(stageProgress, 0.0), 1.0)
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
        case .readyToRelaunch:
            return 1.0
        case .idle, .checking, .upToDate, .updateAvailable, .openedInstaller, .failed:
            return 0.0
        }
    }

    // MARK: - Actions

    public func checkForUpdates() {
        guard enableIO else { return }
        guard !machine.isBusy else { return }

        machine.transition(event: .beginCheck)
        let activeProxy: ProxyConfig? = (proxyHub?.isHealthy == true) ? proxyHub?.config : nil
        let version = currentVersion
        let repo = repository

        logApp(.info, "Checking for updates (current=\(version), repo=\(repo), viaProxy=\(activeProxy != nil))")

        Task { [weak self] in
            guard let self else { return }
            do {
                let result = try await GitHubReleaseUpdater.checkForUpdate(
                    currentVersionString: version,
                    repository: repo,
                    proxyConfig: activeProxy
                )
                switch result {
                case .upToDate(let current, let latestTag):
                    self.machine.transition(event: .checkUpToDate(current: current, latestTag: latestTag))
                    self.logApp(.info, "Application is up to date (current=\(current), latest=\(latestTag))")
                case .available(let release):
                    self.machine.transition(event: .checkFoundUpdate(release))
                    self.logApp(.info, "Update available: \(release.tagName) (\(release.dmgAsset.name))")
                }
            } catch {
                Self.logger.error("Update check failed: \(error.localizedDescription, privacy: .public)")
                self.logApp(.error, "Update check failed: \(error.localizedDescription)")
                self.machine.transition(event: .checkFailed(error.localizedDescription))
            }
        }
    }

    public func installAvailableUpdate() {
        guard enableIO else { return }
        guard case .updateAvailable(let release) = machine.state else { return }

        machine.transition(event: .beginInstall)
        let activeProxy: ProxyConfig? = (proxyHub?.isHealthy == true) ? proxyHub?.config : nil
        let bundleURL = Bundle.main.bundleURL

        logApp(.info, "Downloading and installing update \(release.tagName) (viaProxy=\(activeProxy != nil))")

        Task { [weak self] in
            guard let self else { return }
            do {
                let outcome = try await GitHubReleaseUpdater.downloadAndInstall(
                    release: release,
                    currentBundleURL: bundleURL,
                    proxyConfig: activeProxy
                ) { [weak self] stage, progress in
                    Task { @MainActor [weak self] in
                        self?.machine.transition(event: .installProgressed(stage: stage, progress: progress))
                    }
                }
                switch outcome {
                case .scheduledRelaunch(let targetAppURL):
                    self.machine.transition(event: .installScheduledRelaunch)
                    self.logApp(.info, "Update \(release.tagName) staged for \(targetAppURL.path); relaunching in 400ms")
                    try? await Task.sleep(for: .milliseconds(400))
                    NSApp.terminate(nil)
                case .openedInstaller(let dmgURL):
                    self.machine.transition(event: .installOpenedInstaller(installerURL: dmgURL))
                    self.logApp(.info, "Update \(release.tagName) verified DMG ready at \(dmgURL.path); revealing in Finder")
                    NSWorkspace.shared.activateFileViewerSelecting([dmgURL])
                }
            } catch {
                Self.logger.error("Update install failed: \(error.localizedDescription, privacy: .public)")
                self.logApp(.error, "Update install failed: \(error.localizedDescription)")
                self.machine.transition(event: .installFailed(error.localizedDescription))
            }
        }
    }

    public func openReleasePage() {
        guard enableIO else { return }
        let targetURL = availableRelease?.htmlURL
            ?? URL(string: "https://github.com/\(repository)/releases")!
        logApp(.info, "Opened GitHub Releases page: \(targetURL.absoluteString)")
        NSWorkspace.shared.open(targetURL)
    }

    private func logApp(_ level: AppLogLevel, _ message: String) {
        guard enableIO else { return }
        AppLogCenter.shared.log(level, category: .app, source: "AppUpdateViewModel", message)
    }
}
