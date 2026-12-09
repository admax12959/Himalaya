import AppKit
import Darwin
import Foundation
import os
import SwiftUI
import Testing
import HimalayaCore
import HimalayaDesign
import HimalayaInfra
@testable import HimalayaFeatures

// MARK: - Isolated Test Doubles (Zero Host Side Effects)

@MainActor
private final class MockSystemBridge: SystemBridgeControlling {
    var setResult: Result<Void, any Error> = .success(())
    var enabledStatusAfterSet: Bool = true
    private(set) var setCallHistory: [Bool] = []

    func setLaunchAtLogin(_ enabled: Bool) -> Result<Void, any Error> {
        setCallHistory.append(enabled)
        return setResult
    }

    func isLaunchAtLoginEnabled() -> Bool {
        enabledStatusAfterSet
    }

    func revealInFinder(_ url: URL) {}
    func openExternalURL(_ url: URL) {}
}

private enum MockBehaviorError: LocalizedError, Sendable {
    case registrationDenied
    case installerFailed

    var errorDescription: String? {
        switch self {
        case .registrationDenied:
            return "Simulated SMAppService registration failure"
        case .installerFailed:
            return "Simulated Homebrew installer failure"
        }
    }
}

private final class AtomicCounter: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock<Int>(initialState: 0)

    var value: Int {
        lock.withLock { $0 }
    }

    @discardableResult
    func increment() -> Int {
        lock.withLock { count in
            count += 1
            return count
        }
    }
}

private struct HangingDiagnosticsService: NetworkDiagnosticsProbing, Sendable {
    let runCounter: AtomicCounter

    func runDiagnostics(
        context: NetworkDiagnosticsContext,
        onProbeStarted: @escaping @Sendable (DiagnosticProbeID) async -> Void,
        onProbeCompleted: @escaping @Sendable (DiagnosticProbeResult) async -> Void
    ) async throws -> NetworkDiagnosticsRunOutput {
        runCounter.increment()
        await onProbeStarted(.localProxyHandshake)
        try await Task.sleep(for: .seconds(30))
        throw CancellationError()
    }
}

private func makeSilentLoopbackListener() throws -> (fd: Int32, port: Int) {
    let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else {
        throw POSIXError(.EIO)
    }
    var yes: Int32 = 1
    _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

    var addr = sockaddr_in()
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = 0
    addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

    let bindResult = withUnsafePointer(to: &addr) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
            Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    guard bindResult == 0, Darwin.listen(fd, 4) == 0 else {
        Darwin.close(fd)
        throw POSIXError(.EADDRINUSE)
    }

    var boundAddr = sockaddr_in()
    var len = socklen_t(MemoryLayout<sockaddr_in>.size)
    let nameResult = withUnsafeMutablePointer(to: &boundAddr) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
            Darwin.getsockname(fd, sockPtr, &len)
        }
    }
    guard nameResult == 0 else {
        Darwin.close(fd)
        throw POSIXError(.EIO)
    }
    return (fd, Int(UInt16(bigEndian: boundAddr.sin_port)))
}

private func makeIsolatedTempDirectory(prefix: String) throws -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

@MainActor
private func waitUntil(
    timeoutMs: Int = 10_000,
    pollMs: Int = 10,
    condition: @MainActor () -> Bool
) async -> Bool {
    let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000.0)
    while Date() < deadline {
        if condition() {
            return true
        }
        try? await Task.sleep(for: .milliseconds(pollMs))
    }
    return condition()
}

private func makeSampleRelease(tag: String = "v9.9.9", version: AppSemanticVersion = AppSemanticVersion(major: 9, minor: 9, patch: 9)) -> GitHubReleaseInfo {
    GitHubReleaseInfo(
        tagName: tag,
        version: version,
        title: "Himalaya \(tag)",
        notes: "Behavioral test release",
        htmlURL: URL(string: "https://github.com/example/himalaya/releases/tag/\(tag)")!,
        dmgAsset: GitHubReleaseAsset(
            name: "Himalaya-\(version.major).\(version.minor).\(version.patch)-arm64.dmg",
            downloadURL: URL(string: "https://github.com/example/himalaya/releases/download/\(tag)/Himalaya.dmg")!,
            size: 1024
        ),
        sha256Asset: GitHubReleaseAsset(
            name: "SHA256SUMS.txt",
            downloadURL: URL(string: "https://github.com/example/himalaya/releases/download/\(tag)/SHA256SUMS.txt")!,
            size: 64
        ),
        publishedAt: "2026-12-01T00:00:00Z"
    )
}

@Suite("ViewModel & Controller Real Behavioral Tests", .serialized)
struct ViewModelBehaviorTests {

    // MARK: - 1. AppPreferencesController Launch-at-Login Rollback

    @Test("AppPreferencesController rolls back launchAtLogin when SMAppService returns .success but status remains requiresApproval/disabled")
    @MainActor
    func preferencesRollsBackWhenRequiresApproval() async throws {
        let tempDir = try makeIsolatedTempDirectory(prefix: "himalaya-prefs-approval")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let paths = AppSupportPaths(rootURL: tempDir)

        let bridge = MockSystemBridge()
        bridge.setResult = .success(())
        bridge.enabledStatusAfterSet = false // Simulates SMAppService.status == .requiresApproval

        let controller = AppPreferencesController(
            paths: paths,
            systemBridge: bridge,
            enableDiskPersistence: true
        )
        #expect(controller.launchAtLogin == false)

        controller.applyLaunchAtLogin(true)

        #expect(bridge.setCallHistory == [true])
        #expect(controller.launchAtLogin == false, "Must immediately roll back launchAtLogin to false when OS status is not .enabled")
        #expect(controller.launchAtLoginError != nil && !(controller.launchAtLoginError?.isEmpty ?? true))

        // Wait briefly to ensure no background write persists `true`
        try? await Task.sleep(for: .milliseconds(80))
        if FileManager.default.fileExists(atPath: paths.preferencesURL.path) {
            let persisted = try AtomicFileStore.readJSON(AppPreferences.self, from: paths.preferencesURL)
            #expect(persisted.launchAtLogin == false, "Unapproved launchAtLogin=true must NEVER be persisted to disk")
        }
    }

    @Test("AppPreferencesController rolls back launchAtLogin and publishes error on SMAppService failure")
    @MainActor
    func preferencesRollsBackOnSystemBridgeFailure() async throws {
        let tempDir = try makeIsolatedTempDirectory(prefix: "himalaya-prefs-fail")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let paths = AppSupportPaths(rootURL: tempDir)

        let bridge = MockSystemBridge()
        bridge.setResult = .failure(MockBehaviorError.registrationDenied)
        bridge.enabledStatusAfterSet = false

        let controller = AppPreferencesController(
            paths: paths,
            systemBridge: bridge,
            enableDiskPersistence: true
        )
        controller.applyLaunchAtLogin(true)

        #expect(bridge.setCallHistory == [true])
        #expect(controller.launchAtLogin == false)
        #expect(controller.launchAtLoginError?.contains("Simulated SMAppService registration failure") == true)
        #expect(!FileManager.default.fileExists(atPath: paths.preferencesURL.path))
    }

    // MARK: - 2. UsageViewModel Pricing Fail-Closed Policy, Zero 1Hz Livelock, Clean Scan Cancel

    @Test("UsageViewModel resolvePricingNetworkPolicy fails closed on unprobed/stale/probing and rejects httpConnect for socks5Only")
    @MainActor
    func usagePricingNetworkPolicyFailClosedAndSocks5Only() throws {
        let listener = try makeSilentLoopbackListener()
        defer { Darwin.close(listener.fd) }

        var config = ProxyConfig()
        config.routingMode = .externalProxy
        config.portMode = .mixed
        config.host = "127.0.0.1"
        config.mixedPort = listener.port
        config.socksPort = listener.port
        config.httpPort = listener.port
        config.httpsPort = listener.port

        let prefsAppOnly = AppPreferencesController(
            enableDiskPersistence: false,
            overridePreferences: AppPreferences(updateProxyPolicy: .appProxyOnly)
        )
        let prefsAuto = AppPreferencesController(
            enableDiskPersistence: false,
            overridePreferences: AppPreferences(updateProxyPolicy: .automatic)
        )

        // 1. .unprobed state
        let unprobedHub = ProxyHubViewModel(enableIO: false, overrideConfig: config, overrideHealth: nil, autoStartTasks: false)
        #expect(unprobedHub.probeState == .unprobed)

        let usageUnprobedAppOnly = UsageViewModel(proxyHub: unprobedHub, preferencesController: prefsAppOnly, enableIO: false)
        let usageUnprobedAuto = UsageViewModel(proxyHub: unprobedHub, preferencesController: prefsAuto, enableIO: false)
        #expect(usageUnprobedAppOnly.resolvePricingNetworkPolicy() == .blockedFailClosed)
        #expect(usageUnprobedAuto.resolvePricingNetworkPolicy() == .systemProxy)

        // 2. .stale state (after healthy report is invalidated)
        let healthy = ProxyHealthReport(isHealthy: true, latencyMs: 10, socksReachable: true, httpReachable: true, httpsReachable: true)
        let staleHub = ProxyHubViewModel(enableIO: false, overrideConfig: config, overrideHealth: healthy, autoStartTasks: false)
        staleHub.markProbeStale()
        #expect(staleHub.probeState.isStale)

        let usageStaleAppOnly = UsageViewModel(proxyHub: staleHub, preferencesController: prefsAppOnly, enableIO: false)
        let usageStaleAuto = UsageViewModel(proxyHub: staleHub, preferencesController: prefsAuto, enableIO: false)
        #expect(usageStaleAppOnly.resolvePricingNetworkPolicy() == .blockedFailClosed)
        #expect(usageStaleAuto.resolvePricingNetworkPolicy() == .systemProxy)

        // 3. .probing state against isolated 127.0.0.1:0 listener (never touches host proxy ports)
        let tempDir = try makeIsolatedTempDirectory(prefix: "himalaya-usage-probing")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let probingHub = ProxyHubViewModel(
            paths: AppSupportPaths(rootURL: tempDir),
            enableIO: true,
            overrideConfig: config,
            overrideHealth: healthy,
            autoStartTasks: false
        )
        probingHub.probe(reason: .manual, l10n: L10n(.en))
        #expect(probingHub.probeState.isProbing)
        let usageProbingAppOnly = UsageViewModel(proxyHub: probingHub, preferencesController: prefsAppOnly, enableIO: false)
        let usageProbingAuto = UsageViewModel(proxyHub: probingHub, preferencesController: prefsAuto, enableIO: false)
        #expect(usageProbingAppOnly.resolvePricingNetworkPolicy() == .blockedFailClosed)
        #expect(usageProbingAuto.resolvePricingNetworkPolicy() == .systemProxy)
        probingHub.cancelProbe()

        // 4. .socks5Only + httpOnlyDetected MUST NEVER select .httpConnect
        var socks5OnlyConfig = config
        socks5OnlyConfig.portMode = .socks5Only
        let httpOnlyReport = ProxyHealthReport(
            isHealthy: false,
            latencyMs: 12,
            socksReachable: false,
            httpReachable: true,
            httpsReachable: true,
            httpOnlyDetected: true
        )
        let socks5OnlyHub = ProxyHubViewModel(enableIO: false, overrideConfig: socks5OnlyConfig, overrideHealth: httpOnlyReport, autoStartTasks: false)
        let usageSocks5AppOnly = UsageViewModel(proxyHub: socks5OnlyHub, preferencesController: prefsAppOnly, enableIO: false)
        let usageSocks5Auto = UsageViewModel(proxyHub: socks5OnlyHub, preferencesController: prefsAuto, enableIO: false)
        #expect(usageSocks5AppOnly.resolvePricingNetworkPolicy() == .blockedFailClosed)
        #expect(usageSocks5Auto.resolvePricingNetworkPolicy() == .systemProxy)
    }

    @Test("UsageViewModel does not enter a 1 Hz polling storm after Full Disk Access permissionDenied")
    @MainActor
    func usagePermissionDeniedHasNoPollingStorm() async throws {
        let tempDir = try makeIsolatedTempDirectory(prefix: "himalaya-usage-fda")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let paths = AppSupportPaths(rootURL: tempDir)

        let scanCounter = AtomicCounter()
        let prefs = AppPreferencesController(
            paths: paths,
            enableDiskPersistence: false,
            overridePreferences: AppPreferences(usageRefreshInterval: .off)
        )
        let usageVM = UsageViewModel(
            preferencesController: prefs,
            paths: paths,
            enableIO: true,
            collectOverride: { _ in
                scanCounter.increment()
                throw AntigravityUsageCollectorError.permissionDenied("/tmp/mock-antigravity-usage")
            }
        )
        defer {
            usageVM.setVisible(false)
            usageVM.cancelActiveScan()
        }

        usageVM.setWindowActive(true)
        usageVM.setVisible(true)
        usageVM.manualRescan()

        let reachedDenied = await waitUntil(timeoutMs: 2_000) {
            usageVM.isPermissionDenied && !usageVM.isScanning
        }
        #expect(reachedDenied, "UsageViewModel should settle into permissionDenied state")
        let countAfterInitialFailure = scanCounter.value
        #expect(countAfterInitialFailure == 1)

        // Wait 1.6s — a 1 Hz polling livelock would have fired at least 1–2 extra scans.
        try? await Task.sleep(for: .milliseconds(1_600))
        #expect(
            scanCounter.value == countAfterInitialFailure,
            "Permission denied must NOT poll at 1 Hz (got \(scanCounter.value) calls vs expected \(countAfterInitialFailure))"
        )
        #expect(usageVM.autoRefreshState == UsageAutoRefreshState.stopped)
    }

    @Test("UsageViewModel cancelActiveScan cleanly cancels hanging collectOverride without leaving error state")
    @MainActor
    func usageCancelActiveScanConvergesCleanly() async throws {
        let tempDir = try makeIsolatedTempDirectory(prefix: "himalaya-usage-cancel")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let paths = AppSupportPaths(rootURL: tempDir)

        let startedCounter = AtomicCounter()
        let prefs = AppPreferencesController(
            paths: paths,
            enableDiskPersistence: false,
            overridePreferences: AppPreferences(usageRefreshInterval: .off)
        )
        let usageVM = UsageViewModel(
            preferencesController: prefs,
            paths: paths,
            enableIO: true,
            collectOverride: { _ in
                startedCounter.increment()
                try await Task.sleep(for: .seconds(30))
                throw CancellationError()
            }
        )

        usageVM.manualRescan()
        let started = await waitUntil(timeoutMs: 2_000) {
            usageVM.isScanning && startedCounter.value == 1
        }
        #expect(started, "Hanging collectOverride should enter .scanning")

        usageVM.cancelActiveScan()
        try? await Task.sleep(for: .milliseconds(80))

        #expect(!usageVM.isScanning, "cancelActiveScan must exit .scanning immediately")
        #expect(usageVM.telemetryMachine.errorKind == nil, "Cancelled scan must never leave an errorKind")
        #expect(usageVM.lastScanErrorMessage == nil, "Cancelled scan must never record an error message")
    }

    // MARK: - 3. AntigravityViewModel Homebrew Cancel/Restart Generation Isolation & Gate Exclusion

    @Test("AntigravityViewModel cancelHomebrewInstall returns cleanly to .idle and immediate restart is not clobbered by old task")
    @MainActor
    func antigravityCancelAndRestartHomebrewGenerationIsolation() async throws {
        let proxyHub = ProxyHubViewModel(enableIO: false, autoStartTasks: false)
        let attemptCounter = AtomicCounter()
        let releaseSecondInstallLock = OSAllocatedUnfairLock<CheckedContinuation<Void, any Error>?>(initialState: nil)

        let agVM = AntigravityViewModel(
            proxyHub: proxyHub,
            enableIO: false,
            overrideDiscoveredApps: [],
            overrideHomebrewAvailable: true,
            autoStartTasks: false,
            homebrewInstaller: { _ in
                let attempt = attemptCounter.increment()
                if attempt == 1 {
                    // First install hangs until cancelled, then throws a non-CancellationError to stress generation guard.
                    do {
                        try await Task.sleep(for: .seconds(30))
                    } catch {
                        // Simulate a sluggish teardown after cancellation before exiting
                        try? await Task.sleep(for: .milliseconds(60))
                        throw MockBehaviorError.installerFailed
                    }
                } else {
                    try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, any Error>) in
                        releaseSecondInstallLock.withLock { $0 = cont }
                    }
                }
            }
        )

        // Start attempt #1
        agVM.installWithHomebrew()
        let startedFirst = await waitUntil(timeoutMs: 2_000) {
            agVM.homebrewState == .installing && attemptCounter.value == 1
        }
        #expect(startedFirst)

        // Cancel attempt #1 -> must return cleanly to .idle (NEVER .failed("Cancelled"))
        agVM.cancelHomebrewInstall()
        #expect(agVM.homebrewState == .idle)
        #expect(agVM.lastLaunchErrorMessage == nil)

        // Immediately start attempt #2 while attempt #1 is still unwinding
        agVM.installWithHomebrew()
        let startedSecond = await waitUntil(timeoutMs: 2_000) {
            agVM.homebrewState == .installing && attemptCounter.value == 2
        }
        #expect(startedSecond)

        // Wait past attempt #1's delayed teardown so its catch/defer runs
        try? await Task.sleep(for: .milliseconds(150))
        #expect(
            agVM.homebrewState == .installing,
            "Stale cancelled attempt #1 must NEVER clobber active attempt #2's .installing state (got \(agVM.homebrewState))"
        )
        #expect(agVM.lastLaunchErrorMessage == nil)

        // Finish attempt #2 cleanly
        let continuation = releaseSecondInstallLock.withLock { slot -> CheckedContinuation<Void, any Error>? in
            let c = slot
            slot = nil
            return c
        }
        continuation?.resume()

        let settled = await waitUntil(timeoutMs: 2_000) {
            agVM.homebrewState == .idle
        }
        #expect(settled)
        #expect(agVM.lastLaunchErrorMessage == nil)
    }

    @Test("AntigravityViewModel runNetworkDiagnostics is mutually excluded while launchGateMachine is busy")
    @MainActor
    func antigravityDiagnosticsExcludedWhileLaunchGateBusy() async throws {
        let tempDir = try makeIsolatedTempDirectory(prefix: "himalaya-ag-gate")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        var cfg = ProxyConfig()
        cfg.preLaunchGateEnabled = true
        let mockAppPath = tempDir.appendingPathComponent("MockTarget.app").path
        cfg.selectedSourceAppPath = mockAppPath

        let proxyHub = ProxyHubViewModel(enableIO: false, overrideConfig: cfg, autoStartTasks: false)
        let diagCounter = AtomicCounter()
        let conflictDetector = OriginalAppConflictDetector(
            singletonLockURL: tempDir.appendingPathComponent("SingletonLock"),
            runningAppsProvider: { [] },
            isPIDAlive: { _ in false }
        )
        let agVM = AntigravityViewModel(
            proxyHub: proxyHub,
            conflictDetector: conflictDetector,
            diagnosticsService: HangingDiagnosticsService(runCounter: diagCounter),
            enableIO: false,
            overrideDiscoveredApps: [
                DiscoveredApp(name: "MockTarget", path: mockAppPath, bundleIdentifier: "com.example.mock", version: "1.0")
            ],
            overrideHomebrewAvailable: false,
            autoStartTasks: false
        )
        defer { agVM.cancelLaunch() }

        agVM.launchAntigravity()
        let gateRunning = await waitUntil(timeoutMs: 2_000) {
            agVM.launchGateMachine.isBusy && diagCounter.value == 1
        }
        #expect(gateRunning, "Launch gate should enter busy runningDiagnostics state")

        let runIDBefore = agVM.activeDiagnosticsRunID
        agVM.runNetworkDiagnostics()
        try? await Task.sleep(for: .milliseconds(60))

        #expect(agVM.launchGateMachine.isBusy)
        #expect(agVM.activeDiagnosticsRunID == runIDBefore, "runNetworkDiagnostics must be ignored while launchGateMachine.isBusy")
        #expect(diagCounter.value == 1, "Must not start a concurrent diagnostics run while launch gate is busy")
    }

    // MARK: - 4. AppUpdateViewModel Corrupted Staged Invalidation & Cold-Start Bootstrap Ordering

    @Test("AppUpdateViewModel invalidates corrupted staged bundle and exits .stagedReady immediately on relaunch swap failure")
    @MainActor
    func appUpdateInvalidatesCorruptedStagedBundleWithoutTOCTOU() async throws {
        let tempDir = try makeIsolatedTempDirectory(prefix: "himalaya-update-corrupt")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let paths = AppSupportPaths(rootURL: tempDir)

        // Create a writable isolated MockTarget.app as currentBundleURL so canPerformInPlaceSwap passes safely
        let currentAppURL = tempDir.appendingPathComponent("MockCurrent.app", isDirectory: true)
        try FileManager.default.createDirectory(
            at: currentAppURL.appendingPathComponent("Contents/MacOS", isDirectory: true),
            withIntermediateDirectories: true
        )

        // Create a staged MockTarget.app whose on-disk executable does NOT match manifest hash (corrupted payload)
        let stagedAppURL = paths.updateStagingDirectoryURL.appendingPathComponent("Himalaya.app", isDirectory: true)
        let macOSDir = stagedAppURL.appendingPathComponent("Contents/MacOS", isDirectory: true)
        try FileManager.default.createDirectory(at: macOSDir, withIntermediateDirectories: true)
        let fakeBinaryURL = macOSDir.appendingPathComponent("Himalaya")
        try AtomicFileStore.writeAtomically(Data("corrupted-bytes".utf8), to: fakeBinaryURL, permissions: 0o755)

        let release = makeSampleRelease()
        let corruptedManifest = StagedUpdateManifest(
            release: release,
            dmgSHA256: String(repeating: "a", count: 64),
            stagedAppRelativePath: "Himalaya.app",
            criticalFileHashes: [
                "Contents/MacOS/Himalaya": String(repeating: "f", count: 64)
            ]
        )

        let service = AppUpdateService(
            paths: paths,
            stageExecutor: { _, _, _, _, _, _, _, _ in
                .staged(manifest: corruptedManifest, stagedAppURL: stagedAppURL, stagingRootURL: paths.updateStagingDirectoryURL)
            }
        )

        let prefs = AppPreferencesController(
            paths: paths,
            enableDiskPersistence: false,
            overridePreferences: AppPreferences(
                autoCheckForUpdates: false,
                autoDownloadUpdates: false,
                updateProxyPolicy: .systemDirect
            )
        )
        let updateVM = AppUpdateViewModel(
            preferencesController: prefs,
            paths: paths,
            enableIO: true,
            overrideVersion: "0.6.1",
            overrideBuild: "61",
            overrideState: .idle(baseline: .available),
            overrideAvailableRelease: release,
            service: service,
            currentBundleURL: currentAppURL
        )

        // Manual install stages the corrupted bundle and immediately attempts relaunch swap verification
        updateVM.installAvailableUpdate()

        let settled = await waitUntil(timeoutMs: 3_000) {
            if case .failed = updateVM.state {
                return true
            }
            return false
        }
        #expect(settled, "Corrupted staged bundle verification must transition to .failed (got \(updateVM.state))")
        #expect(updateVM.stagedManifest == nil, "stagedManifest must be cleared immediately on integrity failure")
        #expect(updateVM.stagedAppURL == nil, "stagedAppURL must be cleared immediately on integrity failure")
        #expect(!updateVM.machine.baseline.isStagedReady, "FSM baseline must immediately exit .stagedReady (zero TOCTOU window)")
        #expect(!updateVM.isStagedReady)
        #expect(updateVM.errorMessage != nil && !(updateVM.errorMessage?.isEmpty ?? true))
    }

    @Test("AppUpdateViewModel manual checkForUpdates waits for cold-start bootstrap hydration before executing check")
    @MainActor
    func appUpdateManualCheckWaitsForBootstrapHydration() async throws {
        let tempDir = try makeIsolatedTempDirectory(prefix: "himalaya-update-bootstrap")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let paths = AppSupportPaths(rootURL: tempDir)

        // Pre-populate an orphaned work-* directory and a persisted ETag cache that bootstrap must hydrate/sweep first
        let orphanWorkDir = paths.updateStagingDirectoryURL.appendingPathComponent("work-orphaned-bootstrap-test", isDirectory: true)
        try FileManager.default.createDirectory(at: orphanWorkDir, withIntermediateDirectories: true)
        let cachedCurrentRelease = makeSampleRelease(
            tag: "v0.6.1",
            version: AppSemanticVersion(major: 0, minor: 6, patch: 1)
        )
        let persistedCache = PersistedUpdateCheckCache(
            repository: GitHubReleaseUpdater.defaultRepository,
            architecture: GitHubReleaseUpdater.currentArchitecture,
            etag: "\"bootstrap-hydrated-etag\"",
            cachedRelease: cachedCurrentRelease,
            lastCheckedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        try AtomicFileStore.writeJSON(persistedCache, to: paths.updateCacheURL, permissions: 0o600)

        let observedOrphanRemovedLock = OSAllocatedUnfairLock<Bool?>(initialState: nil)
        let observedETagLock = OSAllocatedUnfairLock<String?>(initialState: nil)

        let service = AppUpdateService(
            paths: paths,
            checkTransport: { request, _, _ in
                let orphanExists = FileManager.default.fileExists(atPath: orphanWorkDir.path)
                observedOrphanRemovedLock.withLock { $0 = !orphanExists }
                observedETagLock.withLock { $0 = request.value(forHTTPHeaderField: "If-None-Match") }
                return HTTPByteResponse(statusCode: 304, etag: "\"bootstrap-hydrated-etag\"", data: Data())
            }
        )

        let prefs = AppPreferencesController(
            paths: paths,
            enableDiskPersistence: false,
            overridePreferences: AppPreferences(
                autoCheckForUpdates: false,
                autoDownloadUpdates: false,
                updateProxyPolicy: .systemDirect
            )
        )
        let updateVM = AppUpdateViewModel(
            preferencesController: prefs,
            paths: paths,
            enableIO: true,
            overrideVersion: "0.6.1",
            overrideBuild: "61",
            service: service
        )

        // Fire bootstrap and immediately trigger manual checkForUpdates() without awaiting
        updateVM.handleAppBootstrapFinished()
        updateVM.checkForUpdates()

        let finished = await waitUntil(timeoutMs: 3_000) {
            observedOrphanRemovedLock.withLock { $0 != nil } && !updateVM.isChecking
        }
        #expect(finished, "Manual update check should complete after cold-start bootstrap")
        #expect(observedOrphanRemovedLock.withLock { $0 } == true, "Bootstrap orphan sweep must finish BEFORE manual check executes")
        #expect(observedETagLock.withLock { $0 } == "\"bootstrap-hydrated-etag\"", "Hydrated ETag must be visible to manual check")
    }

    // MARK: - 5. LogsViewModel Debounce, Stream Throttling, Two-Step Clear, Atomic Export

    @Test("LogsViewModel debounces searchQuery by 120ms and applies empty clear immediately")
    @MainActor
    func logsSearchDebounceAndImmediateClear() async {
        let prefs = AppPreferencesController(enableDiskPersistence: false)
        let logsVM = LogsViewModel(preferencesController: prefs, enableIO: false)
        let totalCount = logsVM.filteredEntries.count
        #expect(totalCount >= 10)

        // Typing a non-empty search query must NOT immediately filter (120ms debounce)
        logsVM.searchQuery = "ProxyHealthProbe"
        #expect(logsVM.filteredEntries.count == totalCount, "searchQuery must be debounced for 120ms")

        let filtered = await waitUntil(timeoutMs: 1_000) {
            logsVM.filteredEntries.count < totalCount
        }
        #expect(filtered, "searchQuery should apply after 120ms debounce")
        #expect(!logsVM.filteredEntries.isEmpty)
        #expect(logsVM.filteredEntries.allSatisfy {
            $0.source.localizedCaseInsensitiveContains("ProxyHealthProbe")
                || $0.message.localizedCaseInsensitiveContains("ProxyHealthProbe")
        })

        // Clearing searchQuery to "" MUST apply synchronously with 0ms debounce wait
        logsVM.searchQuery = ""
        #expect(logsVM.filteredEntries.count == totalCount, "Clearing searchQuery must restore all entries immediately")
    }

    @Test("LogsViewModel throttles high-frequency log stream updates on a 100ms window")
    @MainActor
    func logsStreamThrottling100ms() async throws {
        let tempDir = try makeIsolatedTempDirectory(prefix: "himalaya-logs-throttle")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let paths = AppSupportPaths(rootURL: tempDir)
        let center = AppLogCenter(paths: paths, capacity: 200, minimumLevel: .info)
        let prefs = AppPreferencesController(paths: paths, enableDiskPersistence: false)

        let logsVM = LogsViewModel(preferencesController: prefs, logCenter: center, enableIO: true)
        defer {
            logsVM.setVisible(false)
            logsVM.stopObserving()
        }
        logsVM.setVisible(true)
        let initialCount = logsVM.entryCount

        // Emit a burst of 15 entries synchronously
        let burstStart = ContinuousClock.now
        for i in 0..<15 {
            center.info(category: .proxy, source: "ThrottleTest", "Burst event #\(i)")
        }

        // Immediately after synchronous burst (0ms), throttled snapshot must NOT synchronously flush all 15
        #expect(logsVM.entryCount == initialCount, "100ms throttle must not synchronously flush during rapid burst")

        // Yield briefly; only assert pre-window suppression if @MainActor resumed genuinely before the 100ms window
        try? await Task.sleep(for: .milliseconds(25))
        let elapsedBeforeCheck = ContinuousClock.now - burstStart
        let earlyCount = logsVM.entryCount
        if elapsedBeforeCheck < .milliseconds(85) {
            #expect(earlyCount == initialCount, "100ms throttle should coalesce rapid bursts before flushing (earlyCount=\(earlyCount))")
        }

        // After > 100ms throttle window, all 15 entries arrive in one coalesced refresh
        let converged = await waitUntil(timeoutMs: 2_000) {
            logsVM.entryCount == initialCount + 15
        }
        #expect(converged, "All 15 burst entries should appear after the 100ms throttle window")
    }

    @Test("LogsViewModel enforces two-step LogsClearMachine confirmation and atomic log export")
    @MainActor
    func logsTwoStepClearAndAtomicExport() async throws {
        let tempDir = try makeIsolatedTempDirectory(prefix: "himalaya-logs-export")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let prefs = AppPreferencesController(enableDiskPersistence: false)
        let logsVM = LogsViewModel(preferencesController: prefs, enableIO: false)
        let originalCount = logsVM.entryCount
        #expect(originalCount > 0)
        #expect(logsVM.clearMachine == .idle)

        // First tap enters confirmingClear(3) without destroying entries
        logsVM.handleClearButtonTap(l10n: L10n(.en))
        #expect(logsVM.clearMachine == .confirmingClear(remainingSeconds: 3))
        #expect(logsVM.entryCount == originalCount)

        // Second tap confirms and clears entries
        logsVM.handleClearButtonTap(l10n: L10n(.en))
        #expect(logsVM.clearMachine == .idle)
        #expect(logsVM.entryCount == 0)
        #expect(logsVM.actionFeedback == .cleared)

        // Atomic export via AtomicFileStore.writeAtomically (0600 permissions, exact UTF-8 payload, no temp leftovers)
        let exportURL = tempDir.appendingPathComponent("exported-logs.txt")
        let payload = "2026-12-04T00:00:00Z [INFO] [proxy] ProxyHubViewModel: Export test\n"
        try await LogsViewModel.writeExportedLogs(payload, to: exportURL)

        let written = try String(contentsOf: exportURL, encoding: .utf8)
        #expect(written == payload)
        let attrs = try FileManager.default.attributesOfItem(atPath: exportURL.path)
        let perms = (attrs[.posixPermissions] as? NSNumber)?.uint16Value ?? 0
        #expect(perms & 0o777 == 0o600, "Exported log file must enforce 0600 permissions")
        let dirItems = try FileManager.default.contentsOfDirectory(atPath: tempDir.path)
        #expect(dirItems == ["exported-logs.txt"], "Atomic export must not leave temporary sibling files behind")
    }

    // MARK: - 6. ProxyHubViewModel Invalid Port Draft Isolation & Immediate .stale Marking

    @Test("ProxyHubViewModel rejects invalid port drafts without mutating config and immediately marks prior health .stale")
    @MainActor
    func proxyInvalidPortDraftDoesNotMutateConfigAndMarksProbeStale() {
        var cfg = ProxyConfig()
        cfg.routingMode = .externalProxy
        cfg.portMode = .mixed
        cfg.host = "127.0.0.1"
        cfg.mixedPort = 7897
        cfg.socksPort = 7897
        cfg.httpPort = 7897
        cfg.httpsPort = 7897

        let healthy = ProxyHealthReport(
            isHealthy: true,
            latencyMs: 14,
            socksReachable: true,
            httpReachable: true,
            httpsReachable: true
        )
        let proxyVM = ProxyHubViewModel(
            enableIO: false,
            overrideConfig: cfg,
            overrideHealth: healthy,
            autoStartTasks: false
        )
        #expect(proxyVM.isHealthy)
        #expect(proxyVM.config.mixedPort == 7897)

        // Enter out-of-range port draft "99999" -> must NOT touch config and must immediately mark probeState .stale
        proxyVM.commitMixedPort("99999")
        #expect(proxyVM.config.mixedPort == 7897, "Invalid port draft must NEVER overwrite committed config.mixedPort")
        #expect(proxyVM.probeState.isStale, "Invalid port draft must immediately mark previous health report .stale")
        #expect(proxyVM.probeState.report == nil)
        #expect(proxyVM.probeState.displayReport == nil)
        #expect(!proxyVM.isHealthy)

        // Test socks5Only invalid draft ("0")
        var socksCfg = cfg
        socksCfg.portMode = .socks5Only
        socksCfg.socksPort = 1080
        let socksVM = ProxyHubViewModel(
            enableIO: false,
            overrideConfig: socksCfg,
            overrideHealth: healthy,
            autoStartTasks: false
        )
        socksVM.commitSocksOnlyPort("0")
        #expect(socksVM.config.socksPort == 1080)
        #expect(socksVM.probeState.isStale)

        // Test split mode invalid draft ("")
        var splitCfg = cfg
        splitCfg.portMode = .split
        splitCfg.socksPort = 1080
        splitCfg.httpPort = 8080
        splitCfg.httpsPort = 8443
        let splitVM = ProxyHubViewModel(
            enableIO: false,
            overrideConfig: splitCfg,
            overrideHealth: healthy,
            autoStartTasks: false
        )
        splitVM.commitSplitPort(socks: "")
        #expect(splitVM.config.socksPort == 1080)
        #expect(splitVM.probeState.isStale)
    }

    @MainActor
    @Test("Fresh ProxyHubViewModel without config.json starts unconfigured, skips blind default probe, and persists upon explicit confirmation")
    func verifyFirstTimeProxySetupLifecycle() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("himalaya-first-setup-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let paths = AppSupportPaths(rootURL: tempRoot)
        #expect(!FileManager.default.fileExists(atPath: paths.configURL.path))

        let vm = ProxyHubViewModel(paths: paths, enableIO: true, autoStartTasks: true)
        #expect(!vm.hasExplicitConfig, "Fresh install without config.json must expose unconfigured onboarding state")

        // bootstrap() must not blindly probe unconfigured default port
        await vm.bootstrap()
        #expect(vm.probeState == .unprobed, "Unconfigured bootstrap must not fabricate offline errors for hardcoded default port")

        // Selecting a discovered transparent gateway channel marks configured and writes config.json
        let gatewayChannel = DiscoveredProxyChannel(
            id: "test-gateway-en0",
            title: "Bypass / Gateway",
            detail: "Interface en0",
            protocolSummary: "Transparent",
            kind: .transparentGateway(interface: "en0")
        )
        vm.applyDiscoveredChannel(gatewayChannel)
        await vm.flushPersistence()

        #expect(vm.hasExplicitConfig)
        #expect(vm.config.routingMode == .direct)
        #expect(FileManager.default.fileExists(atPath: paths.configURL.path))

        // Re-opening from the same paths must start configured immediately
        let reloaded = ProxyHubViewModel(paths: paths, enableIO: true, autoStartTasks: false)
        #expect(reloaded.hasExplicitConfig)
        #expect(reloaded.config.routingMode == .direct)
    }

    // MARK: - 7. Antigravity v4 Dual-Target Simultaneous Coexistence, Coyote Time, Cancel Isolation & Stale Reset

    @Test("AntigravityViewModel supports simultaneous App & CLI running, enforces 800ms Coyote Time guard, stops independently, and never terminates on app quit")
    @MainActor
    func antigravityDualTargetSimultaneousLifecycleAndCoyoteGuard() async throws {
        let tempDir = try makeIsolatedTempDirectory(prefix: "himalaya-ag-v4-dual")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let mockAppURL = tempDir.appendingPathComponent("MockTarget.app", isDirectory: true)
        let mockMacOSDir = mockAppURL.appendingPathComponent("Contents/MacOS", isDirectory: true)
        try FileManager.default.createDirectory(at: mockMacOSDir, withIntermediateDirectories: true)
        let mockExecURL = mockMacOSDir.appendingPathComponent("MockTarget")
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: mockExecURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mockExecURL.path)
        let mockInfoPlist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0"><dict>
            <key>CFBundleExecutable</key><string>MockTarget</string>
            <key>CFBundleIdentifier</key><string>dev.himalaya.mock</string>
            <key>CFBundleName</key><string>MockTarget</string>
            <key>CFBundlePackageType</key><string>APPL</string>
        </dict></plist>
        """
        try Data(mockInfoPlist.utf8).write(to: mockAppURL.appendingPathComponent("Contents/Info.plist"))

        let mockAppPath = mockAppURL.path
        let mockAgyPath = tempDir.appendingPathComponent("mock-agy").path
        var cfg = ProxyConfig(host: "127.0.0.1", mixedPort: 7897, socksPort: 7897, httpPort: 7897, httpsPort: 7897)
        cfg.selectedSourceAppPath = mockAppPath

        let proxyHub = ProxyHubViewModel(enableIO: false, overrideConfig: cfg, autoStartTasks: false)
        let clockLock = OSAllocatedUnfairLock<Date>(initialState: Date(timeIntervalSince1970: 1_700_000_000))
        let appStoppedPIDs = OSAllocatedUnfairLock<[Int32]>(initialState: [])
        let cliStoppedSignals = OSAllocatedUnfairLock<[(Int32, Int32)]>(initialState: [])
        let aliveAppPIDs = OSAllocatedUnfairLock<Set<Int32>>(initialState: [])
        let aliveCLIPIDs = OSAllocatedUnfairLock<Set<Int32>>(initialState: [])

        struct InstantReadyDiagnostics: NetworkDiagnosticsProbing, Sendable {
            func runDiagnostics(
                context: NetworkDiagnosticsContext,
                onProbeStarted: @escaping @Sendable (DiagnosticProbeID) async -> Void,
                onProbeCompleted: @escaping @Sendable (DiagnosticProbeResult) async -> Void
            ) async throws -> NetworkDiagnosticsRunOutput {
                var rows: [DiagnosticProbeResult] = []
                for probe in DiagnosticProbeID.allCases {
                    await onProbeStarted(probe)
                    let row = DiagnosticProbeResult(
                        probe: probe,
                        severity: .pass,
                        summary: "ok",
                        targetReadiness: probe == .singleInstance
                            ? DiagnosticTargetReadiness(app: .pass, cli: .pass)
                            : nil
                    )
                    rows.append(row)
                    await onProbeCompleted(row)
                }
                return NetworkDiagnosticsRunOutput(rows: rows, endpointSummary: "127.0.0.1:7897", elapsedMs: 12)
            }
        }

        let agVM = AntigravityViewModel(
            proxyHub: proxyHub,
            paths: AppSupportPaths(rootURL: tempDir),
            conflictDetector: OriginalAppConflictDetector(
                singletonLockURL: tempDir.appendingPathComponent("SingletonLock"),
                runningAppsProvider: { [] },
                isPIDAlive: { _ in false }
            ),
            diagnosticsService: InstantReadyDiagnostics(),
            enableIO: false,
            overrideDiscoveredApps: [
                DiscoveredApp(name: "MockTarget", path: mockAppPath, bundleIdentifier: "dev.himalaya.mock", version: "1.0")
            ],
            overrideDiscoveredAgyCLI: .some(DiscoveredAgyCLI(path: mockAgyPath)),
            overrideHomebrewAvailable: false,
            agyTerminalOpener: { _ in },
            autoStartTasks: false,
            appStopper: ManagedAppStopper(
                requestTerminate: { pid in
                    appStoppedPIDs.withLock { $0.append(pid) }
                    aliveAppPIDs.withLock { _ = $0.remove(pid) }
                    return true
                },
                isPIDAlive: { pid in
                    aliveAppPIDs.withLock { $0.contains(pid) }
                }
            ),
            cliStopper: AgyCLISessionStopper(
                signalSender: { pid, sig in
                    cliStoppedSignals.withLock { $0.append((pid, sig)) }
                    aliveCLIPIDs.withLock { _ = $0.remove(pid) }
                    return 0
                },
                isPIDAlive: { pid in
                    aliveCLIPIDs.withLock { $0.contains(pid) }
                }
            ),
            appLauncher: { _, _ in
                aliveAppPIDs.withLock { _ = $0.insert(41001) }
                return 41001
            },
            cliPIDReader: { pidFileURL in
                try AtomicFileStore.writeAtomically(Data("42002\n".utf8), to: pidFileURL, permissions: 0o600)
                aliveCLIPIDs.withLock { _ = $0.insert(42002) }
                return 42002
            },
            cliProcessAliveChecker: { pid in
                aliveCLIPIDs.withLock { $0.contains(pid) }
            },
            nowProvider: { clockLock.withLock { $0 } }
        )

        // 1. Launch App -> reaches .running(pid: 41001)
        agVM.requestLaunch(target: .app, l10n: L10n(.en))
        let appRunning = await waitUntil(timeoutMs: 2_000) {
            agVM.appLifecycle.isRunning && agVM.appLifecycle.managedPID == 41001
        }
        #expect(appRunning, "App should pass diagnostics and reach .running(41001)")
        #expect(agVM.cliLifecycle.isIdle)

        // 2. Concurrently launch CLI while App is running -> BOTH run simultaneously!
        agVM.requestLaunch(target: .cli, l10n: L10n(.en))
        let bothRunning = await waitUntil(timeoutMs: 2_000) {
            agVM.appLifecycle.isRunning && agVM.appLifecycle.managedPID == 41001
                && agVM.cliLifecycle.isRunning && agVM.cliLifecycle.managedPID == 42002
        }
        #expect(bothRunning, "App and CLI must coexist simultaneously in .running state")

        // 3. 800ms Coyote Time post-ignition guard blocks accidental immediate Stop on App
        clockLock.withLock { $0 = $0.addingTimeInterval(0.3) }
        #expect(agVM.isCoyoteGuardActive(for: .app))
        #expect(!agVM.canStopTarget(.app))
        agVM.requestStop(target: .app, l10n: L10n(.en))
        try? await Task.sleep(for: .milliseconds(50))
        #expect(agVM.appLifecycle.isRunning, "Immediate stop within 800ms Coyote Time must be ignored")
        #expect(appStoppedPIDs.withLock { $0 }.isEmpty)

        // 4. Advance clock past 800ms -> Stop App while CLI stays running untouched!
        clockLock.withLock { $0 = $0.addingTimeInterval(0.7) }
        #expect(!agVM.isCoyoteGuardActive(for: .app))
        #expect(agVM.canStopTarget(.app))
        agVM.requestStop(target: .app, l10n: L10n(.en))
        let appStopped = await waitUntil(timeoutMs: 2_000) {
            agVM.appLifecycle.isIdle
        }
        #expect(appStopped, "App must settle to .idle after graceful stop")
        #expect(appStoppedPIDs.withLock { $0 } == [41001])
        #expect(agVM.cliLifecycle.isRunning && agVM.cliLifecycle.managedPID == 42002, "Stopping App must NOT disrupt running CLI")
        #expect(cliStoppedSignals.withLock { $0 }.isEmpty)

        // 5. handleApplicationWillTerminate() MUST NEVER terminate still-running CLI process
        agVM.handleApplicationWillTerminate()
        try? await Task.sleep(for: .milliseconds(50))
        #expect(cliStoppedSignals.withLock { $0 }.isEmpty, "Host Safety Red Line: quitting Himalaya must NEVER kill running CLI")
        #expect(agVM.cliLifecycle.isRunning)

        // 6. Explicit user Stop on CLI -> exact-PID SIGTERM & settles to .idle
        agVM.requestStop(target: .cli, l10n: L10n(.en))
        let cliStopped = await waitUntil(timeoutMs: 2_000) {
            agVM.cliLifecycle.isIdle
        }
        #expect(cliStopped)
        let signals = cliStoppedSignals.withLock { $0 }
        #expect(signals.count == 1 && signals[0].0 == 42002 && signals[0].1 == SIGTERM)
    }

    @Test("AntigravityViewModel cancels one target's diagnostics gate without cancelling the other subscribed target")
    @MainActor
    func antigravityCancelOneTargetPreservesOtherTargetGate() async throws {
        let tempDir = try makeIsolatedTempDirectory(prefix: "himalaya-ag-v4-cancel")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let mockAppURL = tempDir.appendingPathComponent("MockTarget.app", isDirectory: true)
        let mockMacOSDir = mockAppURL.appendingPathComponent("Contents/MacOS", isDirectory: true)
        try FileManager.default.createDirectory(at: mockMacOSDir, withIntermediateDirectories: true)
        let mockExecURL = mockMacOSDir.appendingPathComponent("MockTarget")
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: mockExecURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mockExecURL.path)
        let mockInfoPlist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0"><dict>
            <key>CFBundleExecutable</key><string>MockTarget</string>
            <key>CFBundleIdentifier</key><string>dev.himalaya.mock</string>
            <key>CFBundleName</key><string>MockTarget</string>
            <key>CFBundlePackageType</key><string>APPL</string>
        </dict></plist>
        """
        try Data(mockInfoPlist.utf8).write(to: mockAppURL.appendingPathComponent("Contents/Info.plist"))

        let mockAppPath = mockAppURL.path
        let mockAgyPath = tempDir.appendingPathComponent("mock-agy").path
        var cfg = ProxyConfig(host: "127.0.0.1", mixedPort: 7897, socksPort: 7897, httpPort: 7897, httpsPort: 7897)
        cfg.selectedSourceAppPath = mockAppPath
        let proxyHub = ProxyHubViewModel(enableIO: false, overrideConfig: cfg, autoStartTasks: false)

        let diagStarted = AtomicCounter()
        let releaseGateLock = OSAllocatedUnfairLock<CheckedContinuation<Void, any Error>?>(initialState: nil)

        struct ControlledDiagnostics: NetworkDiagnosticsProbing, Sendable {
            let started: AtomicCounter
            let gateLock: OSAllocatedUnfairLock<CheckedContinuation<Void, any Error>?>

            func runDiagnostics(
                context: NetworkDiagnosticsContext,
                onProbeStarted: @escaping @Sendable (DiagnosticProbeID) async -> Void,
                onProbeCompleted: @escaping @Sendable (DiagnosticProbeResult) async -> Void
            ) async throws -> NetworkDiagnosticsRunOutput {
                started.increment()
                await onProbeStarted(.localProxyHandshake)
                try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, any Error>) in
                    gateLock.withLock { $0 = cont }
                }
                var rows: [DiagnosticProbeResult] = []
                for probe in DiagnosticProbeID.allCases {
                    let row = DiagnosticProbeResult(
                        probe: probe,
                        severity: .pass,
                        summary: "ok",
                        targetReadiness: probe == .singleInstance
                            ? DiagnosticTargetReadiness(app: .pass, cli: .pass)
                            : nil
                    )
                    rows.append(row)
                    await onProbeCompleted(row)
                }
                return NetworkDiagnosticsRunOutput(rows: rows, endpointSummary: "127.0.0.1:7897", elapsedMs: 25)
            }
        }

        let appLaunchedCounter = AtomicCounter()
        let agVM = AntigravityViewModel(
            proxyHub: proxyHub,
            paths: AppSupportPaths(rootURL: tempDir),
            conflictDetector: OriginalAppConflictDetector(
                singletonLockURL: tempDir.appendingPathComponent("SingletonLock"),
                runningAppsProvider: { [] },
                isPIDAlive: { _ in false }
            ),
            diagnosticsService: ControlledDiagnostics(started: diagStarted, gateLock: releaseGateLock),
            enableIO: false,
            overrideDiscoveredApps: [
                DiscoveredApp(name: "MockTarget", path: mockAppPath, bundleIdentifier: "dev.himalaya.mock", version: "1.0")
            ],
            overrideDiscoveredAgyCLI: .some(DiscoveredAgyCLI(path: mockAgyPath)),
            overrideHomebrewAvailable: false,
            agyTerminalOpener: { _ in },
            autoStartTasks: false,
            appLauncher: { _, _ in
                appLaunchedCounter.increment()
                return 43001
            },
            cliPIDReader: { _ in 43002 },
            cliProcessAliveChecker: { _ in true }
        )

        // Start App launch, then subscribe CLI to the same single-flight diagnostics run
        agVM.requestLaunch(target: .app, l10n: L10n(.en))
        let entered = await waitUntil(timeoutMs: 2_000) {
            agVM.appLifecycle.isGating && releaseGateLock.withLock { $0 != nil }
        }
        #expect(entered)
        agVM.requestLaunch(target: .cli, l10n: L10n(.en))
        #expect(agVM.cliLifecycle.isGating)
        #expect(diagStarted.value == 1, "App and CLI must share a single-flight diagnostics execution")

        // Cancel App ONLY -> diagnostics MUST continue running for CLI
        agVM.cancelTarget(.app)
        #expect(agVM.appLifecycle.isIdle)
        #expect(agVM.cliLifecycle.isGating)
        #expect(agVM.diagnosticsMachine.isRunning)

        // Release diagnostics -> CLI launches to .running while App stays .idle!
        let cont = releaseGateLock.withLock { slot -> CheckedContinuation<Void, any Error>? in
            let c = slot
            slot = nil
            return c
        }
        cont?.resume()

        let cliLaunched = await waitUntil(timeoutMs: 2_000) {
            agVM.cliLifecycle.isRunning && agVM.cliLifecycle.managedPID == 43002
        }
        #expect(cliLaunched, "CLI must finish launching after App was cancelled")
        #expect(agVM.appLifecycle.isIdle)
        #expect(appLaunchedCounter.value == 0, "Cancelled App must never spawn")
    }

    @Test("AntigravityViewModel isolates App external conflict from CLI and invalidates diagnostics to .stale on settings edit/reset")
    @MainActor
    func antigravityConflictIsolationAndResetInvalidatesDiagnosticsStale() async throws {
        let tempDir = try makeIsolatedTempDirectory(prefix: "himalaya-ag-v4-stale")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let mockAppURL = tempDir.appendingPathComponent("MockTarget.app", isDirectory: true)
        let mockMacOSDir = mockAppURL.appendingPathComponent("Contents/MacOS", isDirectory: true)
        try FileManager.default.createDirectory(at: mockMacOSDir, withIntermediateDirectories: true)
        let mockExecURL = mockMacOSDir.appendingPathComponent("MockTarget")
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: mockExecURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mockExecURL.path)
        let mockInfoPlist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0"><dict>
            <key>CFBundleExecutable</key><string>MockTarget</string>
            <key>CFBundleIdentifier</key><string>dev.himalaya.mock</string>
            <key>CFBundleName</key><string>MockTarget</string>
            <key>CFBundlePackageType</key><string>APPL</string>
        </dict></plist>
        """
        try Data(mockInfoPlist.utf8).write(to: mockAppURL.appendingPathComponent("Contents/Info.plist"))

        let mockAppPath = mockAppURL.path
        let mockAgyPath = tempDir.appendingPathComponent("mock-agy").path
        let mockTerminalURL = tempDir.appendingPathComponent("MockTerminal.app", isDirectory: true)
        var cfg = ProxyConfig(host: "127.0.0.1", mixedPort: 7897, socksPort: 7897, httpPort: 7897, httpsPort: 7897)
        cfg.selectedSourceAppPath = mockAppPath
        let proxyHub = ProxyHubViewModel(enableIO: false, overrideConfig: cfg, autoStartTasks: false)

        let conflictDetector = OriginalAppConflictDetector(
            singletonLockURL: tempDir.appendingPathComponent("SingletonLock"),
            runningAppsProvider: {
                [
                    RunningAppSnapshot(
                        pid: 55125,
                        bundleIdentifier: "dev.himalaya.mock",
                        bundleURL: URL(fileURLWithPath: mockAppPath, isDirectory: true)
                    )
                ]
            },
            isPIDAlive: { _ in false }
        )
        let diagService = NetworkDiagnosticsService(
            conflictDetector: conflictDetector,
            proxyProbe: { _, _ in
                ProxyHealthReport(isHealthy: true, latencyMs: 8, socksReachable: true, httpReachable: true, httpsReachable: true)
            },
            httpTransport: { request, _, _, _, _ in
                if request.url?.host == "cloudflare.com" {
                    return HTTPByteResponse(statusCode: 200, etag: nil, data: Data("ip=203.0.113.77\nloc=US\n".utf8))
                }
                return HTTPByteResponse(statusCode: 204, etag: nil, data: Data())
            },
            systemProxyProvider: { nil },
            cliReadinessProvider: { _ in
                AgyCLIReadinessReport(
                    executablePath: mockAgyPath,
                    executableFound: true,
                    isExecutable: true,
                    terminalPreference: .systemDefault,
                    resolvedTerminalURL: mockTerminalURL
                )
            },
            logCenter: AppLogCenter(
                paths: AppSupportPaths(rootURL: tempDir),
                enableDiskPersistence: false
            )
        )

        let agVM = AntigravityViewModel(
            proxyHub: proxyHub,
            paths: AppSupportPaths(rootURL: tempDir),
            conflictDetector: conflictDetector,
            diagnosticsService: diagService,
            enableIO: false,
            overrideDiscoveredApps: [
                DiscoveredApp(name: "MockTarget", path: mockAppPath, bundleIdentifier: "dev.himalaya.mock", version: "1.0")
            ],
            overrideDiscoveredAgyCLI: .some(DiscoveredAgyCLI(path: mockAgyPath)),
            overrideHomebrewAvailable: false,
            agyTerminalOpener: { _ in },
            autoStartTasks: false,
            cliPIDReader: { _ in 44002 },
            cliProcessAliveChecker: { _ in true }
        )

        // 1. App launch is blocked by external conflict
        agVM.requestLaunch(target: .app, l10n: L10n(.en))
        let appBlocked = await waitUntil(timeoutMs: 2_000) {
            agVM.appLifecycle.blockReason == .originalAppRunning
        }
        #expect(appBlocked, "External App conflict must block App launch")
        #expect(agVM.diagnosticsMachine.latestResult != nil)

        // 2. CLI launch succeeds despite external App conflict!
        agVM.requestLaunch(target: .cli, l10n: L10n(.en))
        let cliRunning = await waitUntil(timeoutMs: 2_000) {
            agVM.cliLifecycle.isRunning && agVM.cliLifecycle.managedPID == 44002
        }
        #expect(cliRunning, "External App conflict must NOT block CLI launch")
        #expect(agVM.diagnosticsMachine.state.verdict(for: .cli) == .ready)
        #expect(agVM.diagnosticsMachine.state.verdict(for: .app) == .blocked(.originalAppRunning))

        // 3. Editing Antigravity launch settings mutates ProxyConfig and immediately invalidates diagnostics to .stale
        agVM.applyAntigravityLaunchSettings(
            selectedSourceAppPath: mockAppPath,
            blockUDP: false,
            noProxy: "localhost,127.0.0.1,.corp.local",
            launchOverrides: AntigravityLaunchOverrides(
                customAppArguments: ["--new-window"],
                customEnvironment: ["CUSTOM_TEST": "1"],
                customAgyPath: mockAgyPath,
                agyTerminalApp: .ghostty,
                customAgyArguments: ["--verbose"]
            ),
            l10n: L10n(.en)
        )
        #expect(proxyHub.config.blockUDP == false)
        #expect(proxyHub.config.launchOverrides.agyTerminalApp == .ghostty)
        if case .stale(_, let reason) = agVM.diagnosticsMachine.state {
            #expect(reason == .launchPolicyChanged)
        } else {
            Issue.record("Editing launch settings must immediately invalidate diagnostics to .stale (got \(agVM.diagnosticsMachine.state))")
        }
        #expect(agVM.cliLifecycle.isRunning, "Editing settings must NOT disrupt already-running CLI process")

        // 4. Re-run diagnostics to .completed, then resetAntigravityLaunchDefaults() -> resets overrides & marks .stale!
        agVM.runNetworkDiagnostics(l10n: L10n(.en))
        let diagCompleted = await waitUntil(timeoutMs: 2_000) {
            if case .completed = agVM.diagnosticsMachine.state { return true }
            return false
        }
        #expect(diagCompleted)

        agVM.resetAntigravityLaunchDefaults(l10n: L10n(.en))
        #expect(proxyHub.config.host == "127.0.0.1")
        #expect(proxyHub.config.mixedPort == 7897)
        #expect(proxyHub.config.blockUDP == true)
        #expect(proxyHub.config.noProxy == ProxyConfig.defaultNoProxy)
        #expect(proxyHub.config.launchOverrides == .default)
        if case .stale(_, let reason) = agVM.diagnosticsMachine.state {
            #expect(reason == .launchPolicyChanged)
        } else {
            Issue.record("resetAntigravityLaunchDefaults() must immediately mark diagnostics .stale (got \(agVM.diagnosticsMachine.state))")
        }
    }

    // MARK: - 8. Systemic Stability & Performance Fixes (#5–#9)

    @Test("Item #5: AntigravityViewModel prevents cross-target diagnostics fail-open (.cli -> .app) and cross-block (.app -> .cli) when blockUDP == false")
    @MainActor
    func antigravityCrossTargetDiagnosticsPreventsFailOpenAndCrossBlock() async throws {
        let tempDir = try makeIsolatedTempDirectory(prefix: "himalaya-ag-item5")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let mockAppURL = tempDir.appendingPathComponent("MockTarget.app", isDirectory: true)
        let mockMacOSDir = mockAppURL.appendingPathComponent("Contents/MacOS", isDirectory: true)
        try FileManager.default.createDirectory(at: mockMacOSDir, withIntermediateDirectories: true)
        let mockExecURL = mockMacOSDir.appendingPathComponent("MockTarget")
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: mockExecURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mockExecURL.path)
        let mockInfoPlist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0"><dict>
            <key>CFBundleExecutable</key><string>MockTarget</string>
            <key>CFBundleIdentifier</key><string>dev.himalaya.mock</string>
            <key>CFBundleName</key><string>MockTarget</string>
            <key>CFBundlePackageType</key><string>APPL</string>
        </dict></plist>
        """
        try Data(mockInfoPlist.utf8).write(to: mockAppURL.appendingPathComponent("Contents/Info.plist"))

        let mockAppPath = mockAppURL.path
        let mockAgyPath = tempDir.appendingPathComponent("mock-agy").path
        let mockTerminalURL = tempDir.appendingPathComponent("MockTerminal.app", isDirectory: true)

        var cfg = ProxyConfig(host: "127.0.0.1", mixedPort: 7897, socksPort: 7897, httpPort: 7897, httpsPort: 7897)
        cfg.selectedSourceAppPath = mockAppPath
        cfg.blockUDP = false // Valid for CLI, MUST FAIL Probe 4 policy for App!

        let conflictDetector = OriginalAppConflictDetector(
            singletonLockURL: tempDir.appendingPathComponent("SingletonLock"),
            runningAppsProvider: { [] },
            isPIDAlive: { _ in false }
        )
        let realDiag = NetworkDiagnosticsService(
            conflictDetector: conflictDetector,
            proxyProbe: { _, _ in
                ProxyHealthReport(isHealthy: true, latencyMs: 5, socksReachable: true, httpReachable: true, httpsReachable: true)
            },
            httpTransport: { request, _, _, _, _ in
                if request.url?.host == "cloudflare.com" {
                    return HTTPByteResponse(statusCode: 200, etag: nil, data: Data("ip=203.0.113.42\nloc=US\n".utf8))
                }
                return HTTPByteResponse(statusCode: 204, etag: nil, data: Data())
            },
            systemProxyProvider: { nil },
            cliReadinessProvider: { _ in
                AgyCLIReadinessReport(
                    executablePath: mockAgyPath,
                    executableFound: true,
                    isExecutable: true,
                    terminalPreference: .systemDefault,
                    resolvedTerminalURL: mockTerminalURL
                )
            },
            logCenter: AppLogCenter(paths: AppSupportPaths(rootURL: tempDir), enableDiskPersistence: false)
        )

        struct GatedRealDiagnostics: NetworkDiagnosticsProbing, Sendable {
            let underlying: NetworkDiagnosticsService
            let targetsSeen: OSAllocatedUnfairLock<[AntigravityLaunchTarget]>
            let firstRunPauseLock: OSAllocatedUnfairLock<CheckedContinuation<Void, any Error>?>
            let pauseFirstRunOnly: AtomicCounter

            func runDiagnostics(
                context: NetworkDiagnosticsContext,
                onProbeStarted: @escaping @Sendable (DiagnosticProbeID) async -> Void,
                onProbeCompleted: @escaping @Sendable (DiagnosticProbeResult) async -> Void
            ) async throws -> NetworkDiagnosticsRunOutput {
                targetsSeen.withLock { $0.append(context.target) }
                if pauseFirstRunOnly.increment() == 1 {
                    await onProbeStarted(.localProxyHandshake)
                    try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, any Error>) in
                        firstRunPauseLock.withLock { $0 = cont }
                    }
                }
                return try await underlying.runDiagnostics(
                    context: context,
                    onProbeStarted: onProbeStarted,
                    onProbeCompleted: onProbeCompleted
                )
            }
        }

        // Scenario A: .cli starts first -> .app MUST NOT coalesce onto .cli (no fail-open!)
        do {
            let proxyHub = ProxyHubViewModel(enableIO: false, overrideConfig: cfg, autoStartTasks: false)
            let targetsSeen = OSAllocatedUnfairLock<[AntigravityLaunchTarget]>(initialState: [])
            let pauseLock = OSAllocatedUnfairLock<CheckedContinuation<Void, any Error>?>(initialState: nil)
            let appSpawned = AtomicCounter()
            let agVM = AntigravityViewModel(
                proxyHub: proxyHub,
                paths: AppSupportPaths(rootURL: tempDir),
                conflictDetector: conflictDetector,
                diagnosticsService: GatedRealDiagnostics(
                    underlying: realDiag,
                    targetsSeen: targetsSeen,
                    firstRunPauseLock: pauseLock,
                    pauseFirstRunOnly: AtomicCounter()
                ),
                enableIO: false,
                overrideDiscoveredApps: [
                    DiscoveredApp(name: "MockTarget", path: mockAppPath, bundleIdentifier: "dev.himalaya.mock", version: "1.0")
                ],
                overrideDiscoveredAgyCLI: .some(DiscoveredAgyCLI(path: mockAgyPath)),
                overrideHomebrewAvailable: false,
                agyTerminalOpener: { _ in },
                autoStartTasks: false,
                appLauncher: { _, _ in
                    appSpawned.increment()
                    return 45001
                },
                cliPIDReader: { _ in 45002 },
                cliProcessAliveChecker: { _ in true }
            )

            agVM.requestLaunch(target: .cli, l10n: L10n(.en))
            let cliPaused = await waitUntil(timeoutMs: 2_000) {
                agVM.cliLifecycle.isGating && pauseLock.withLock { $0 != nil }
            }
            #expect(cliPaused)

            agVM.requestLaunch(target: .app, l10n: L10n(.en))
            #expect(agVM.appLifecycle.isGating)

            pauseLock.withLock { slot -> CheckedContinuation<Void, any Error>? in
                let c = slot
                slot = nil
                return c
            }?.resume()

            let settled = await waitUntil(timeoutMs: 3_000) {
                agVM.cliLifecycle.isRunning && agVM.appLifecycle.blockReason == .policyViolation
            }
            #expect(settled, "CLI must launch while App runs its own diagnostics and blocks on blockUDP == false")
            #expect(appSpawned.value == 0, "Fail-open violation: App must NEVER spawn when blockUDP == false")
            #expect(targetsSeen.withLock { $0 } == [.cli, .app])
        }

        // Scenario B: .app starts first with blockUDP == false -> .cli MUST NOT be cross-blocked by .app's failure!
        do {
            let proxyHub = ProxyHubViewModel(enableIO: false, overrideConfig: cfg, autoStartTasks: false)
            let targetsSeen = OSAllocatedUnfairLock<[AntigravityLaunchTarget]>(initialState: [])
            let pauseLock = OSAllocatedUnfairLock<CheckedContinuation<Void, any Error>?>(initialState: nil)
            let agVM = AntigravityViewModel(
                proxyHub: proxyHub,
                paths: AppSupportPaths(rootURL: tempDir),
                conflictDetector: conflictDetector,
                diagnosticsService: GatedRealDiagnostics(
                    underlying: realDiag,
                    targetsSeen: targetsSeen,
                    firstRunPauseLock: pauseLock,
                    pauseFirstRunOnly: AtomicCounter()
                ),
                enableIO: false,
                overrideDiscoveredApps: [
                    DiscoveredApp(name: "MockTarget", path: mockAppPath, bundleIdentifier: "dev.himalaya.mock", version: "1.0")
                ],
                overrideDiscoveredAgyCLI: .some(DiscoveredAgyCLI(path: mockAgyPath)),
                overrideHomebrewAvailable: false,
                agyTerminalOpener: { _ in },
                autoStartTasks: false,
                appLauncher: { _, _ in 46001 },
                cliPIDReader: { _ in 46002 },
                cliProcessAliveChecker: { _ in true }
            )

            agVM.requestLaunch(target: .app, l10n: L10n(.en))
            let appPaused = await waitUntil(timeoutMs: 2_000) {
                agVM.appLifecycle.isGating && pauseLock.withLock { $0 != nil }
            }
            #expect(appPaused)

            agVM.requestLaunch(target: .cli, l10n: L10n(.en))
            #expect(agVM.cliLifecycle.isGating)

            pauseLock.withLock { slot -> CheckedContinuation<Void, any Error>? in
                let c = slot
                slot = nil
                return c
            }?.resume()

            let settled = await waitUntil(timeoutMs: 3_000) {
                agVM.appLifecycle.blockReason == .policyViolation && agVM.cliLifecycle.isRunning
            }
            #expect(settled, "App must block on blockUDP == false while CLI runs its own diagnostics and launches cleanly")
            #expect(targetsSeen.withLock { $0 } == [.app, .cli])
        }
    }

    @Test("Item #6: AntigravityViewModel defers discovery off @MainActor, performs a single cold-start scan, and guards rescan generations")
    @MainActor
    func antigravityDiscoveryOffMainActorAndGenerationGuarded() async throws {
        let tempDir = try makeIsolatedTempDirectory(prefix: "himalaya-ag-item6")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let proxyHub = ProxyHubViewModel(paths: AppSupportPaths(rootURL: tempDir), enableIO: false, autoStartTasks: false)
        let appCalls = AtomicCounter()
        let cliCalls = AtomicCounter()
        let brewCalls = AtomicCounter()
        let ranOnMainFlags = OSAllocatedUnfairLock<[Bool]>(initialState: [])

        let expectedApp = DiscoveredApp(name: "MockApp", path: "/tmp/MockApp.app", bundleIdentifier: "dev.himalaya.mock", version: "2.0")
        let expectedCLI = DiscoveredAgyCLI(path: "/tmp/mock-agy")

        let agVM = AntigravityViewModel(
            proxyHub: proxyHub,
            paths: AppSupportPaths(rootURL: tempDir),
            enableIO: true,
            autoStartTasks: true,
            appDiscoveryProvider: {
                let count = appCalls.increment()
                ranOnMainFlags.withLock { $0.append(Thread.isMainThread) }
                if count == 2 {
                    // Slow stale rescan #1
                    Thread.sleep(forTimeInterval: 0.12)
                    return [DiscoveredApp(name: "StaleApp", path: "/tmp/StaleApp.app", bundleIdentifier: "dev.himalaya.stale", version: "1.0")]
                }
                if count >= 3 {
                    return [DiscoveredApp(name: "FreshApp", path: "/tmp/FreshApp.app", bundleIdentifier: "dev.himalaya.fresh", version: "3.0")]
                }
                return [expectedApp]
            },
            agyCLIDiscoveryProvider: {
                cliCalls.increment()
                ranOnMainFlags.withLock { $0.append(Thread.isMainThread) }
                return expectedCLI
            },
            homebrewAvailabilityProvider: {
                brewCalls.increment()
                ranOnMainFlags.withLock { $0.append(Thread.isMainThread) }
                return true
            }
        )

        // Zero synchronous scans on @MainActor during init!
        #expect(appCalls.value == 0)
        #expect(cliCalls.value == 0)
        #expect(brewCalls.value == 0)
        #expect(agVM.discoveredApps.isEmpty)

        // bootstrap() runs exactly ONE background scan off @MainActor
        await agVM.bootstrap()
        #expect(appCalls.value == 1)
        #expect(cliCalls.value == 1)
        #expect(brewCalls.value == 1)
        #expect(agVM.discoveredApps == [expectedApp])
        #expect(agVM.discoveredAgyCLI == expectedCLI)
        #expect(agVM.homebrewAvailable == true)
        #expect(ranOnMainFlags.withLock { $0 }.allSatisfy { !$0 }, "Discovery must NEVER execute on main thread")

        // Overlapping rescans: slow stale scan #1 must never clobber fast newer scan #2
        agVM.rescanInstalledApps()
        try? await Task.sleep(for: .milliseconds(15))
        agVM.rescanInstalledApps()

        let settledFresh = await waitUntil(timeoutMs: 2_000) {
            agVM.discoveredApps.first?.name == "FreshApp"
        }
        #expect(settledFresh)
        try? await Task.sleep(for: .milliseconds(180))
        #expect(agVM.discoveredApps.first?.name == "FreshApp", "Stale slower discovery scan must never overwrite newer scan")
        #expect(ranOnMainFlags.withLock { $0 }.allSatisfy { !$0 })
    }

    @Test("Item #7: ProxyHubViewModel detaches SystemProxyReader off @MainActor and cancels active probe tasks on deinit")
    @MainActor
    func proxyHubSystemProxyDetachedAndDeinitCancelsTasks() async throws {
        let tempDir = try makeIsolatedTempDirectory(prefix: "himalaya-proxy-item7")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let paths = AppSupportPaths(rootURL: tempDir)

        let readerOnMainLock = OSAllocatedUnfairLock<Bool?>(initialState: nil)
        let snapshot = SystemProxySnapshot(
            host: "127.0.0.1",
            portMode: .mixed,
            socksPort: 7891,
            httpPort: 7891,
            httpsPort: 7891
        )
        let proxyVM = ProxyHubViewModel(
            paths: paths,
            enableIO: false,
            autoStartTasks: false,
            systemProxyReader: {
                readerOnMainLock.withLock { $0 = Thread.isMainThread }
                return snapshot
            }
        )

        proxyVM.importFromSystemProxy(l10n: L10n(.en))
        let imported = await waitUntil(timeoutMs: 2_000) {
            proxyVM.config.mixedPort == 7891 && proxyVM.workflowState.isIdle
        }
        #expect(imported)
        #expect(readerOnMainLock.withLock { $0 } == false, "SystemProxyReader.readCurrent() must run off @MainActor")

        // Verify deinit cancels in-flight probe & debounced tasks without retaining self
        let listener = try makeSilentLoopbackListener()
        defer { Darwin.close(listener.fd) }
        var cfg = ProxyConfig(host: "127.0.0.1", mixedPort: listener.port, socksPort: listener.port, httpPort: listener.port, httpsPort: listener.port)
        cfg.portMode = .mixed
        weak var weakVM: ProxyHubViewModel?
        do {
            let ephemeral = ProxyHubViewModel(paths: paths, enableIO: true, overrideConfig: cfg, autoStartTasks: false)
            weakVM = ephemeral
            ephemeral.probe(reason: .manual, l10n: L10n(.en))
            ephemeral.scheduleNoProxyCommit("localhost,127.0.0.1,.corp.local", delayMs: 5_000)
            #expect(ephemeral.isProbing)
        }
        try? await Task.sleep(for: .milliseconds(50))
        #expect(weakVM == nil, "ProxyHubViewModel must deallocate cleanly without task retain cycles")
    }

    @Test("Item #8: ProxyHubViewModel debounces port/NO_PROXY edits, preserves pending NO_PROXY on commitSmartEndpoint, and brackets IPv6")
    @MainActor
    func proxyHubDebouncedPortAndNoProxyCommitsAndIPv6Format() async throws {
        let tempDir = try makeIsolatedTempDirectory(prefix: "himalaya-proxy-item8")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let paths = AppSupportPaths(rootURL: tempDir)

        let initialCfg = ProxyConfig(host: "127.0.0.1", mixedPort: 7897, socksPort: 7897, httpPort: 7897, httpsPort: 7897)
        let vm = ProxyHubViewModel(paths: paths, enableIO: true, overrideConfig: initialCfg, autoStartTasks: false)
        let configChangeCount = AtomicCounter()
        vm.onConfigChanged = {
            configChangeCount.increment()
        }

        // Rapid keystrokes on mixed port must coalesce into ONE config mutation after debounce
        vm.scheduleMixedPortCommit("7", delayMs: 90)
        vm.scheduleMixedPortCommit("78", delayMs: 90)
        vm.scheduleMixedPortCommit("789", delayMs: 90)
        vm.scheduleMixedPortCommit("7890", delayMs: 90)
        #expect(vm.config.mixedPort == 7897, "Port edit must be debounced instead of thrashing config/disk per keystroke")
        #expect(configChangeCount.value == 0)

        let portCommitted = await waitUntil(timeoutMs: 1_500) {
            vm.config.mixedPort == 7890
        }
        #expect(portCommitted)
        #expect(configChangeCount.value == 1, "Coalesced 4 keystrokes must emit exactly 1 config change")

        // Rapid NO_PROXY typing followed immediately by commitSmartEndpoint flushes pending NO_PROXY cleanly
        vm.noProxyText = "localhost,127.0.0.1,.corp.internal"
        vm.scheduleNoProxyCommit(vm.noProxyText, delayMs: 500)
        #expect(vm.config.noProxy == initialCfg.noProxy, "NO_PROXY edit must be debounced before timer fires")

        let ok = vm.commitSmartEndpoint("127.0.0.1:7891", probeDelayMs: 0)
        #expect(ok)
        #expect(vm.config.mixedPort == 7891)
        #expect(vm.config.noProxy == "localhost,127.0.0.1,.corp.internal", "commitSmartEndpoint must flush pending NO_PROXY edits")
        await vm.flushPersistence()

        // IPv6 smart endpoint formatting must include brackets so scheduleSmartEndpointCommit doesn't loop
        var ipv6Cfg = initialCfg
        ipv6Cfg.host = "::1"
        ipv6Cfg.mixedPort = 7897
        ipv6Cfg.socksPort = 7897
        #expect(ProxyHubViewModel.formatSmartEndpoint(for: ipv6Cfg) == "[::1]:7897")
    }

    @Test("Item #9: ProxyConfig.antigravityLaunchValidationIssues catches non-zero-host /0 CIDRs and control scalars using pre-compiled NoProxyMatcher")
    func proxyConfigCatchAllCIDRAndControlScalarValidation() {
        for catchAll in ["192.0.2.1/0", "fe80::/0", "::1/0", "0.0.0.0/0", "::/0"] {
            var cfg = ProxyConfig()
            cfg.noProxy = "localhost,\(catchAll)"
            let matcher = NoProxyMatcher(raw: cfg.noProxy)
            let issues = cfg.antigravityLaunchValidationIssues(matcher: matcher)
            #expect(
                issues.contains(.protectedNoProxyHost(catchAll)),
                "Expected catch-all CIDR \(catchAll) to be rejected (got \(issues))"
            )
            #expect(cfg.antigravityLaunchValidationIssues() == issues)
        }

        for invalidRaw in ["localhost\n127.0.0.1", "localhost,foo\u{001B}bar", "localhost,MAP * 192.0.2.9"] {
            var controlCfg = ProxyConfig()
            controlCfg.noProxy = invalidRaw
            let controlIssues = controlCfg.antigravityLaunchValidationIssues()
            #expect(controlIssues.contains(.invalidEnvironmentValue(key: "NO_PROXY")), "Expected invalid NO_PROXY syntax rejected for \(invalidRaw)")
        }

        for wildcardBypass in ["*.*", "**", "*google*", "googleapis.*", "google?.com"] {
            var bypassCfg = ProxyConfig()
            bypassCfg.noProxy = "localhost,\(wildcardBypass)"
            let bypassIssues = bypassCfg.antigravityLaunchValidationIssues()
            #expect(!bypassIssues.isEmpty, "Expected wildcard bypass \(wildcardBypass) to be rejected")
        }
    }

    // MARK: - 9. RouteMapView Scheme C Offscreen Render & Adversarial Contracts

    @Test("RouteMapView Scheme C offscreen renders Light & Dark across trans-Pacific, extreme 5-hop, regional, and detour topologies with ConcentricCard context")
    @MainActor
    func routeMapViewOffscreenRenderContract() async throws {
        _ = NSApplication.shared
        let l10n = L10n(.zhHans)

        let sha = GlobeCoordinate(lon: 121.4737, lat: 31.2304)
        let hkg = GlobeCoordinate(lon: 114.1694, lat: 22.3193)
        let sin = GlobeCoordinate(lon: 103.8198, lat: 1.3521)
        let nrt = GlobeCoordinate(lon: 139.6503, lat: 35.6762)
        let sjc = GlobeCoordinate(lon: -121.8863, lat: 37.3382)
        let lax = GlobeCoordinate(lon: -118.2437, lat: 34.0522)
        let phx = GlobeCoordinate(lon: -112.0740, lat: 33.4484)
        let fra = GlobeCoordinate(lon: 8.6821, lat: 50.1109)

        let transPacificNodes: [RouteMapNode] = [
            RouteMapNode(
                id: "hop-1",
                hopNumber: 1,
                coordinate: sha,
                label: "上海",
                airportCode: "PVG",
                countryCode: "CN",
                carrierTag: "CN2 GIA",
                rttMs: 12,
                isOrigin: true
            ),
            RouteMapNode(
                id: "hop-2",
                hopNumber: 2,
                coordinate: nrt,
                label: "东京",
                airportCode: "NRT",
                countryCode: "JP",
                carrierTag: "CN2 GIA",
                deltaRttMs: 28,
                rttMs: 40,
                distanceFromPrevKm: 1764
            ),
            RouteMapNode(
                id: "hop-3",
                hopNumber: 3,
                coordinate: lax,
                label: "洛杉矶",
                airportCode: "LAX",
                countryCode: "US",
                carrierTag: "CN2 GIA",
                deltaRttMs: 92,
                rttMs: 132,
                distanceFromPrevKm: 8815,
                isDestination: true
            )
        ]

        let extreme5HopNodes: [RouteMapNode] = [
            RouteMapNode(
                id: "s5-1",
                hopNumber: 1,
                coordinate: sha,
                label: "上海",
                airportCode: "PVG",
                countryCode: "CN",
                carrierTag: "CMIN2",
                rttMs: 10,
                isOrigin: true
            ),
            RouteMapNode(
                id: "s5-2",
                hopNumber: 2,
                coordinate: hkg,
                label: "香港",
                airportCode: "HKG",
                countryCode: "HK",
                carrierTag: "CMIN2",
                deltaRttMs: 22,
                rttMs: 32,
                distanceFromPrevKm: 1218
            ),
            RouteMapNode(
                id: "s5-3",
                hopNumber: 3,
                coordinate: sin,
                label: "新加坡",
                airportCode: "SIN",
                countryCode: "SG",
                carrierTag: "NTT Global IP Network",
                deltaRttMs: 35,
                rttMs: 67,
                distanceFromPrevKm: 2585
            ),
            RouteMapNode(
                id: "s5-4",
                hopNumber: 4,
                coordinate: sjc,
                label: "圣何塞",
                airportCode: "SJC",
                countryCode: "US",
                carrierTag: "Telia / Arelion",
                deltaRttMs: 129,
                rttMs: 196,
                distanceFromPrevKm: 13420,
                isBottleneck: true
            ),
            RouteMapNode(
                id: "s5-5",
                hopNumber: 5,
                coordinate: phx,
                label: "菲尼克斯",
                airportCode: "PHX",
                countryCode: "US",
                carrierTag: "Cloudflare",
                deltaRttMs: 22,
                rttMs: 218,
                distanceFromPrevKm: 982,
                isDestination: true
            )
        ]

        let regionalNodes: [RouteMapNode] = [
            RouteMapNode(
                id: "reg-1",
                hopNumber: 1,
                coordinate: lax,
                label: "洛杉矶",
                airportCode: "LAX",
                countryCode: "US",
                rttMs: 8,
                isOrigin: true
            ),
            RouteMapNode(
                id: "reg-2",
                hopNumber: 2,
                coordinate: phx,
                label: "菲尼克斯",
                airportCode: "PHX",
                countryCode: "US",
                deltaRttMs: 14,
                rttMs: 22,
                distanceFromPrevKm: 574,
                isDestination: true
            )
        ]

        let detourNodes: [RouteMapNode] = [
            RouteMapNode(
                id: "det-1",
                hopNumber: 1,
                coordinate: sha,
                label: "上海",
                airportCode: "PVG",
                countryCode: "CN",
                rttMs: 14,
                isOrigin: true
            ),
            RouteMapNode(
                id: "det-2",
                hopNumber: 2,
                coordinate: fra,
                label: "法兰克福",
                airportCode: "FRA",
                countryCode: "DE",
                carrierTag: "163",
                deltaRttMs: 158,
                rttMs: 172,
                distanceFromPrevKm: 8854,
                isDetour: true,
                isBottleneck: true
            ),
            RouteMapNode(
                id: "det-3",
                hopNumber: 3,
                coordinate: lax,
                label: "洛杉矶",
                airportCode: "LAX",
                countryCode: "US",
                deltaRttMs: 144,
                rttMs: 316,
                distanceFromPrevKm: 9326,
                isDestination: true,
                isDetour: true
            )
        ]

        let scenarios: [(name: String, nodes: [RouteMapNode], headline: String, metrics: String?, tone: RouteMapTone, palette: AccentPalette, isDark: Bool)] = [
            ("transpacific-light.png", transPacificNodes, "直连优线", "132 ms · 10,579 km", .healthy, .alpenglow, false),
            ("transpacific-dark.png", transPacificNodes, "直连优线", "132 ms · 10,579 km", .healthy, .alpenglow, true),
            ("extreme-5hop-light.png", extreme5HopNodes, "中转拥塞", "218 ms · 18,205 km", .warning, .glacier, false),
            ("extreme-5hop-dark.png", extreme5HopNodes, "中转拥塞", "218 ms · 18,205 km", .warning, .glacier, true),
            ("regional-light.png", regionalNodes, "直连标准", "22 ms · 574 km", .healthy, .alpenglow, false),
            ("detour-dark.png", detourNodes, "检测到绕路 · 1.7×", "316 ms · 18,180 km", .detour, .pine, true)
        ]

        let previewDirPath = ProcessInfo.processInfo.environment["HIMALAYA_MAP_PREVIEW_DIR"]
        let isExportingPreview = (previewDirPath?.isEmpty == false)
        if let previewDirPath, !previewDirPath.isEmpty {
            try FileManager.default.createDirectory(
                at: URL(fileURLWithPath: previewDirPath, isDirectory: true),
                withIntermediateDirectories: true
            )
        }

        // Prewarm static geo dot-matrix off @MainActor so software-Metal CI never stalls concurrent MainActor timers
        await Task.detached(priority: .userInitiated) {
            _ = RouteMapDotMatrix.levels
        }.value

        let size = isExportingPreview ? CGSize(width: 860, height: 472) : CGSize(width: 480, height: 320)
        for scenario in scenarios {
            let colorScheme: ColorScheme = scenario.isDark ? .dark : .light
            let theme = HimalayaTheme(palette: scenario.palette, colorScheme: colorScheme)
            let root = VStack(alignment: .leading, spacing: 12) {
                RouteMapView(
                    nodes: scenario.nodes,
                    verdictHeadline: scenario.headline,
                    metricSummary: scenario.metrics,
                    tone: scenario.tone,
                    focusedHopNumber: nil,
                    hoveredHopNumber: nil,
                    isNarrow: false,
                    isTracing: false,
                    l10n: l10n,
                    onSelectNode: { _ in }
                )

                // Contextual Himalaya ConcentricCard directly beneath to verify tonal harmony with app chrome
                ConcentricCard {
                    HStack(spacing: 12) {
                        Text(verbatim: "#1")
                            .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(HimalayaColor.textSecondary(scenario.isDark))
                        Text(verbatim: scenario.nodes.first?.pinDisplayLabel ?? "")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(HimalayaColor.textPrimary(scenario.isDark))
                        Spacer(minLength: 8)
                        HimalayaBadge(
                            scenario.nodes.first?.carrierTag ?? "Direct",
                            tone: scenario.tone == .detour ? .red : (scenario.tone == .warning ? .amber : .green),
                            monospaced: true
                        )
                        Text(verbatim: scenario.metrics ?? "")
                            .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                            .foregroundStyle(HimalayaColor.textSecondary(scenario.isDark))
                    }
                    .padding(.horizontal, 6)
                    .frame(height: 36)
                }
            }
            .padding(14)
            .background(HimalayaColor.canvas(scenario.isDark))
            .environment(\.colorScheme, colorScheme)
            .environment(\.himalayaTheme, theme)

            let hosting = NSHostingView(rootView: root)
            hosting.frame = CGRect(origin: .zero, size: size)
            hosting.appearance = NSAppearance(named: scenario.isDark ? .darkAqua : .aqua)

            let window = NSWindow(
                contentRect: CGRect(origin: .zero, size: size),
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            window.appearance = hosting.appearance
            window.contentView = hosting
            hosting.layoutSubtreeIfNeeded()
            try? await Task.sleep(for: .milliseconds(25))
            hosting.layoutSubtreeIfNeeded()

            let scale = isExportingPreview ? 2 : 1
            let rep = try #require(
                NSBitmapImageRep(
                    bitmapDataPlanes: nil,
                    pixelsWide: Int(size.width) * scale,
                    pixelsHigh: Int(size.height) * scale,
                    bitsPerSample: 8,
                    samplesPerPixel: 4,
                    hasAlpha: true,
                    isPlanar: false,
                    colorSpaceName: .deviceRGB,
                    bytesPerRow: 0,
                    bitsPerPixel: 0
                )
            )
            rep.size = size
            NSGraphicsContext.saveGraphicsState()
            if let ctx = NSGraphicsContext(bitmapImageRep: rep) {
                NSGraphicsContext.current = ctx
                ctx.imageInterpolation = .high
                hosting.displayIgnoringOpacity(hosting.bounds, in: ctx)
            }
            NSGraphicsContext.restoreGraphicsState()
            window.contentView = nil
            window.orderOut(nil)

            // Anti-false-green: direct raw RGBA8 pointer sampling (zero ObjC colorAt allocations)
            let rawPtr = try #require(rep.bitmapData)
            let bytesPerRow = rep.bytesPerRow
            let stepX = 45 * scale
            let stepY = 30 * scale
            let margin = 30 * scale
            var distinctSamples = Set<UInt32>()
            for gx in stride(from: margin, to: rep.pixelsWide - margin, by: stepX) {
                for gy in stride(from: margin, to: rep.pixelsHigh - margin, by: stepY) {
                    let offset = gy * bytesPerRow + gx * 4
                    let r = UInt32(rawPtr[offset] >> 3)
                    let g = UInt32(rawPtr[offset + 1] >> 3)
                    let b = UInt32(rawPtr[offset + 2] >> 3)
                    distinctSamples.insert((r << 10) | (g << 5) | b)
                }
            }
            #expect(distinctSamples.count >= 4, "Scenario \(scenario.name) rendered too few distinct colors: \(distinctSamples.count)")

            if let previewDirPath, !previewDirPath.isEmpty,
               let png = rep.representation(using: .png, properties: [:])
            {
                let dest = URL(fileURLWithPath: previewDirPath, isDirectory: true)
                    .appendingPathComponent(scenario.name)
                try png.write(to: dest, options: .atomic)
            }
            await Task.yield()
        }
    }

    @Test("RouteMapView dot-matrix snapshot (Spec §3.4 #7): Light & Dark across 1x/2.8x/5x zooms render visible land dots with non-zero contrast")
    @MainActor
    func routeMapDotMatrixSnapshotContract() async throws {
        _ = NSApplication.shared
        let l10n = L10n(.zhHans)

        // Three topologies that auto-fit onto dense Eurasian/North-American landmass at zoom ~1.0x, ~2.8x, and ~5.0x
        let zoom1xNodes: [RouteMapNode] = [] // default global view centered on East Asia / Pacific (zoom 1.0)
        let zoom2_8xNodes: [RouteMapNode] = [
            RouteMapNode(id: "z2-1", hopNumber: 1, coordinate: GlobeCoordinate(lon: 116.4, lat: 39.9), label: "北京", airportCode: "PEK", rttMs: 8, isOrigin: true),
            RouteMapNode(id: "z2-2", hopNumber: 2, coordinate: GlobeCoordinate(lon: 104.06, lat: 30.67), label: "成都", airportCode: "CTU", rttMs: 24, isDestination: true)
        ]
        let zoom5xNodes: [RouteMapNode] = [
            RouteMapNode(id: "z5-1", hopNumber: 1, coordinate: GlobeCoordinate(lon: -118.24, lat: 34.05), label: "洛杉矶", airportCode: "LAX", rttMs: 8, isOrigin: true),
            RouteMapNode(id: "z5-2", hopNumber: 2, coordinate: GlobeCoordinate(lon: -115.14, lat: 36.17), label: "拉斯维加斯", airportCode: "LAS", rttMs: 14, isDestination: true)
        ]

        // Prewarm static geo dot-matrix off @MainActor
        await Task.detached(priority: .userInitiated) {
            _ = RouteMapDotMatrix.levels
        }.value

        // Representative Light/Dark x 3 nested zoom tiers at compact 1x resolution so 3-vCPU software-Metal CI stays <100ms
        let size = CGSize(width: 420, height: 220)
        let checks: [(isDark: Bool, tierName: String, nodes: [RouteMapNode])] = [
            (false, "1x", zoom1xNodes),
            (true, "2.8x", zoom2_8xNodes),
            (false, "5x", zoom5xNodes)
        ]
        for check in checks {
            let isDark = check.isDark
            let tierName = check.tierName
            let nodes = check.nodes
            let expectedDotR: Double = isDark ? (0x3A / 255.0) : (0xCD / 255.0)
            let expectedDotG: Double = isDark ? (0x3F / 255.0) : (0xD3 / 255.0)
            let expectedDotB: Double = isDark ? (0x47 / 255.0) : (0xDB / 255.0)
            let landTintR: Double = isDark ? (0x20 / 255.0) : (0xEE / 255.0)
            let landTintG: Double = isDark ? (0x23 / 255.0) : (0xF1 / 255.0)
            let landTintB: Double = isDark ? (0x29 / 255.0) : (0xF4 / 255.0)

            let colorScheme: ColorScheme = isDark ? .dark : .light
            let root = RouteMapView(
                nodes: nodes,
                verdictHeadline: "直连优线",
                metricSummary: nil,
                tone: .healthy,
                focusedHopNumber: nil,
                hoveredHopNumber: nil,
                isNarrow: false,
                isTracing: false,
                l10n: l10n,
                onSelectNode: { _ in }
            )
            .environment(\.colorScheme, colorScheme)
            .environment(\.himalayaTheme, HimalayaTheme(palette: .alpenglow, colorScheme: colorScheme))

            let hosting = NSHostingView(rootView: root)
            hosting.frame = CGRect(origin: .zero, size: size)
            hosting.appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
            let window = NSWindow(
                contentRect: CGRect(origin: .zero, size: size),
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            window.appearance = hosting.appearance
            window.contentView = hosting
            hosting.layoutSubtreeIfNeeded()
            try? await Task.sleep(for: .milliseconds(25))
            hosting.layoutSubtreeIfNeeded()

            let rep = try #require(
                NSBitmapImageRep(
                    bitmapDataPlanes: nil,
                    pixelsWide: Int(size.width),
                    pixelsHigh: Int(size.height),
                    bitsPerSample: 8,
                    samplesPerPixel: 4,
                    hasAlpha: true,
                    isPlanar: false,
                    colorSpaceName: .deviceRGB,
                    bytesPerRow: 0,
                    bitsPerPixel: 0
                )
            )
            rep.size = size
            NSGraphicsContext.saveGraphicsState()
            if let ctx = NSGraphicsContext(bitmapImageRep: rep) {
                NSGraphicsContext.current = ctx
                hosting.displayIgnoringOpacity(hosting.bounds, in: ctx)
            }
            NSGraphicsContext.restoreGraphicsState()
            window.contentView = nil
            window.orderOut(nil)

            // Fast raw RGBA8 pointer scan (<1ms per frame; never starves @MainActor timers on 3-vCPU CI)
            let rawPtr = try #require(rep.bitmapData)
            let bytesPerRow = rep.bytesPerRow
            let dotRByte = Int(expectedDotR * 255.0)
            let dotGByte = Int(expectedDotG * 255.0)
            let dotBByte = Int(expectedDotB * 255.0)
            let tintRByte = Int(landTintR * 255.0)
            let tintGByte = Int(landTintG * 255.0)
            let tintBByte = Int(landTintB * 255.0)
            var landTintHits = 0
            var dotContrastHits = 0
            for py in stride(from: 40, to: rep.pixelsHigh - 30, by: 1) {
                let rowBase = py * bytesPerRow
                for px in stride(from: 30, to: rep.pixelsWide - 30, by: 1) {
                    let offset = rowBase + px * 4
                    let r = Int(rawPtr[offset])
                    let g = Int(rawPtr[offset + 1])
                    let b = Int(rawPtr[offset + 2])
                    let dTint = abs(r - tintRByte) + abs(g - tintGByte) + abs(b - tintBByte)
                    let dDot = abs(r - dotRByte) + abs(g - dotGByte) + abs(b - dotBByte)
                    if dTint < 22 {
                        landTintHits += 1
                    }
                    if dDot < 36 {
                        dotContrastHits += 1
                    }
                }
            }
            #expect(landTintHits > 30, "Expected visible land tint pixels for \(isDark ? "dark" : "light") \(tierName), got \(landTintHits)")
            #expect(dotContrastHits > 10, "Dot-matrix near-zero segments dropped for \(isDark ? "dark" : "light") \(tierName): got \(dotContrastHits) dot hits")
            await Task.yield()
        }
    }

    @Test("RouteMapView boundary topologies offscreen stability: 0/1/ultra-close/7-hop/antimeridian/NaN/narrow-640pt/4-accents")
    @MainActor
    func routeMapBoundaryTopologiesOffscreenStability() async throws {
        _ = NSApplication.shared
        let l10n = L10n(.en)

        let zeroNodes: [RouteMapNode] = []
        let oneNode: [RouteMapNode] = [
            RouteMapNode(id: "one", hopNumber: 1, coordinate: GlobeCoordinate(lon: 121.47, lat: 31.23), label: "Shanghai", airportCode: "PVG", isOrigin: true)
        ]
        let ultraCloseNodes: [RouteMapNode] = [
            RouteMapNode(id: "uc1", hopNumber: 1, coordinate: GlobeCoordinate(lon: 121.47, lat: 31.23), label: "Pudong", airportCode: "PVG", rttMs: 4, isOrigin: true),
            RouteMapNode(id: "uc2", hopNumber: 2, coordinate: GlobeCoordinate(lon: 121.52, lat: 31.24), label: "Hongqiao", airportCode: "SHA", deltaRttMs: 0.4, rttMs: 4.4, isDestination: true)
        ]
        let antimeridianNodes: [RouteMapNode] = [
            RouteMapNode(id: "am1", hopNumber: 1, coordinate: GlobeCoordinate(lon: 179.0, lat: 18.0), label: "Fiji", airportCode: "NAN", rttMs: 12, isOrigin: true),
            RouteMapNode(id: "am2", hopNumber: 2, coordinate: GlobeCoordinate(lon: -179.0, lat: 19.0), label: "Samoa", airportCode: "APW", deltaRttMs: 18, rttMs: 30, isDestination: true)
        ]
        let nanNodes: [RouteMapNode] = [
            RouteMapNode(id: "nan1", hopNumber: 1, coordinate: GlobeCoordinate(lon: .nan, lat: .infinity), label: "Invalid", isOrigin: true),
            RouteMapNode(id: "nan2", hopNumber: 2, coordinate: GlobeCoordinate(lon: -.infinity, lat: .nan), label: "Invalid2", isDestination: true)
        ]
        let sevenHopGlobal: [RouteMapNode] = [
            RouteMapNode(id: "g1", hopNumber: 1, coordinate: GlobeCoordinate(lon: 121.47, lat: 31.23), label: "Shanghai", airportCode: "PVG", rttMs: 10, isOrigin: true),
            RouteMapNode(id: "g2", hopNumber: 2, coordinate: GlobeCoordinate(lon: 114.17, lat: 22.32), label: "Hong Kong", airportCode: "HKG", deltaRttMs: 22, rttMs: 32),
            RouteMapNode(id: "g3", hopNumber: 3, coordinate: GlobeCoordinate(lon: 103.82, lat: 1.35), label: "Singapore", airportCode: "SIN", deltaRttMs: 34, rttMs: 66),
            RouteMapNode(id: "g4", hopNumber: 4, coordinate: GlobeCoordinate(lon: 55.27, lat: 25.20), label: "Dubai", airportCode: "DXB", deltaRttMs: 88, rttMs: 154, isBottleneck: true),
            RouteMapNode(id: "g5", hopNumber: 5, coordinate: GlobeCoordinate(lon: 8.68, lat: 50.11), label: "Frankfurt", airportCode: "FRA", deltaRttMs: 112, rttMs: 266, isDetour: true),
            RouteMapNode(id: "g6", hopNumber: 6, coordinate: GlobeCoordinate(lon: -73.78, lat: 40.64), label: "New York", airportCode: "JFK", deltaRttMs: 94, rttMs: 360, isDetour: true),
            RouteMapNode(id: "g7", hopNumber: 7, coordinate: GlobeCoordinate(lon: -121.89, lat: 37.33), label: "San Jose", airportCode: "SJC", deltaRttMs: 68, rttMs: 428, isDestination: true)
        ]

        let cases: [(name: String, nodes: [RouteMapNode], tone: RouteMapTone, palette: AccentPalette, narrow: Bool, isDark: Bool)] = [
            ("zero", zeroNodes, .neutral, .alpenglow, false, false),
            ("one", oneNode, .healthy, .glacier, false, true),
            ("ultraClose", ultraCloseNodes, .healthy, .pine, false, false),
            ("antimeridian", antimeridianNodes, .healthy, .graphite, false, true),
            ("nan", nanNodes, .warning, .alpenglow, false, false),
            ("sevenHopNarrow", sevenHopGlobal, .detour, .glacier, true, true)
        ]

        await Task.detached(priority: .userInitiated) {
            _ = RouteMapDotMatrix.levels
        }.value

        for c in cases {
            let size = CGSize(width: c.narrow ? 360 : 420, height: c.narrow ? 190 : 210)
            let scheme: ColorScheme = c.isDark ? .dark : .light
            let root = RouteMapView(
                nodes: c.nodes,
                verdictHeadline: "Boundary \(c.name)",
                metricSummary: "428 ms",
                tone: c.tone,
                focusedHopNumber: nil,
                hoveredHopNumber: nil,
                isNarrow: c.narrow,
                isTracing: false,
                l10n: l10n,
                onSelectNode: { _ in }
            )
            .environment(\.colorScheme, scheme)
            .environment(\.himalayaTheme, HimalayaTheme(palette: c.palette, colorScheme: scheme))

            let hosting = NSHostingView(rootView: root)
            hosting.frame = CGRect(origin: .zero, size: size)
            hosting.appearance = NSAppearance(named: c.isDark ? .darkAqua : .aqua)
            let window = NSWindow(
                contentRect: CGRect(origin: .zero, size: size),
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            window.appearance = hosting.appearance
            window.contentView = hosting
            hosting.layoutSubtreeIfNeeded()
            try? await Task.sleep(for: .milliseconds(20))
            hosting.layoutSubtreeIfNeeded()

            let rep = try #require(
                NSBitmapImageRep(
                    bitmapDataPlanes: nil,
                    pixelsWide: Int(size.width),
                    pixelsHigh: Int(size.height),
                    bitsPerSample: 8,
                    samplesPerPixel: 4,
                    hasAlpha: true,
                    isPlanar: false,
                    colorSpaceName: .deviceRGB,
                    bytesPerRow: 0,
                    bitsPerPixel: 0
                )
            )
            rep.size = size
            NSGraphicsContext.saveGraphicsState()
            if let ctx = NSGraphicsContext(bitmapImageRep: rep) {
                NSGraphicsContext.current = ctx
                hosting.displayIgnoringOpacity(hosting.bounds, in: ctx)
            }
            NSGraphicsContext.restoreGraphicsState()
            window.contentView = nil
            window.orderOut(nil)
            #expect(rep.pixelsWide == Int(size.width) && rep.pixelsHigh == Int(size.height), "Boundary \(c.name) failed render")
            await Task.yield()
        }
    }

    @Test("RouteMapView Scheme C static hot-path & design contract audit")
    func routeMapSchemeCStaticContractAudit() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let viewURL = repoRoot.appendingPathComponent("Sources/HimalayaApp/Features/Proxy/RouteMapView.swift")
        let projURL = repoRoot.appendingPathComponent("Sources/HimalayaCore/Proxy/RouteMapProjection.swift")
        let pathViewURL = repoRoot.appendingPathComponent("Sources/HimalayaApp/Features/Proxy/ProxyRoutePathView.swift")

        let viewSrc = try String(contentsOf: viewURL, encoding: .utf8)
        let projSrc = try String(contentsOf: projURL, encoding: .utf8)
        let pathViewSrc = try String(contentsOf: pathViewURL, encoding: .utf8)

        let viewCodeOnly = viewSrc.components(separatedBy: .newlines)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: "\n")
        let projCodeOnly = projSrc.components(separatedBy: .newlines)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: "\n")

        // 1. Legacy bottom strip, chevrons, leader lines, topSpecular & forbidden modifiers strictly absent
        let forbiddenInMapView = [
            "MapPathStripItem",
            "MapPathStripItemView",
            "buildAdaptiveStripItems",
            "makeStripItems",
            "estimateStripWidth",
            "StripDensityTier",
            "hasPathStrip",
            "MapRouteChevronShape",
            "MapPinLeaderLinesShape",
            "topSpecular",
            "Canvas(",
            "ScrollView(",
            "ViewThatFits",
            ".repeatForever",
            ".brightness("
        ]
        for token in forbiddenInMapView {
            #expect(!viewCodeOnly.contains(token), "Forbidden legacy/banned token '\(token)' found in RouteMapView.swift")
        }
        #expect(!projCodeOnly.contains("hasPathStrip"), "Legacy hasPathStrip parameter must be deleted from RouteMapProjection.swift")

        // 2. Hot-path stage/basemap/route/annotation layers must NEVER call SLERP or CoreText measurement
        let stageStart = try #require(viewCodeOnly.range(of: "private struct RouteMapStage:"))
        let hudStart = try #require(viewCodeOnly.range(of: "private struct RouteMapHUDOverlay:"))
        let hotPathCode = String(viewCodeOnly[stageStart.lowerBound..<hudStart.lowerBound])
        #expect(!hotPathCode.contains("slerpGreatCircle"), "Hot path must never invoke SLERP")
        #expect(!hotPathCode.contains("greatCircleMercatorSamples"), "Hot path must never rebuild great-circle samples")
        #expect(!hotPathCode.contains("CTLineCreateWithAttributedString"), "Hot path must never measure text via CoreText")
        #expect(!hotPathCode.contains("estimatedTextWidth"), "Hot path must never run heuristic string width estimation")
        #expect(!hotPathCode.contains("RouteMapAnnotationSolver.solve"), "Hot path must never re-solve annotations during pan/zoom")

        // 3. Required Scheme C architecture components present
        #expect(viewCodeOnly.contains("RouteMapPointerRouter"))
        #expect(viewCodeOnly.contains("RouteMapScrollPolicy.classify"))
        #expect(viewCodeOnly.contains("RouteMapDotMatrix.levelOpacities"))
        #expect(viewCodeOnly.contains("struct RouteMapStage: View, Animatable"))
        #expect(pathViewSrc.contains("hoveredHopNumber: hoveredPublicHopNumber"))
        #expect(!pathViewSrc.contains("hoverFocusTask"), "Table row hover must NOT schedule focusCamera")
    }
    // MARK: - 8. Usage P1 Spatial Analytics (Tab Migration, Metadata Wiring, Sheet Mutex, Workspace Pill, Scatter & FinOps)

    @Test("UsageViewTab Codable decodes overview/sessions/requests and falls back legacy 'models' or unknown strings to .overview")
    func usageViewTabCodableFallback() throws {
        let decoder = JSONDecoder()
        let encoder = JSONEncoder()

        #expect(try decoder.decode(UsageViewTab.self, from: Data("\"overview\"".utf8)) == .overview)
        #expect(try decoder.decode(UsageViewTab.self, from: Data("\"sessions\"".utf8)) == .sessions)
        #expect(try decoder.decode(UsageViewTab.self, from: Data("\"requests\"".utf8)) == .requests)
        #expect(try decoder.decode(UsageViewTab.self, from: Data("\"models\"".utf8)) == .overview)
        #expect(try decoder.decode(UsageViewTab.self, from: Data("\"legacy-unknown\"".utf8)) == .overview)
        #expect(try decoder.decode(UsageViewTab.self, from: Data("\"\"".utf8)) == .overview)

        for tab in UsageViewTab.allCases {
            let encoded = try encoder.encode(tab)
            let decoded = try decoder.decode(UsageViewTab.self, from: encoded)
            #expect(decoded == tab)
        }
    }

    @MainActor
    @Test("UsageViewModel wires conversationMetadata into prepareIndex and preserves session trees & workspaces across range switches")
    func usageViewModelConversationMetadataWiring() async throws {
        let anchor = Date(timeIntervalSince1970: 1_796_200_000)
        let metadata: [String: UsageConversationMetadata] = [
            "root-1": UsageConversationMetadata(
                conversationID: "root-1",
                title: "Swarm Root Task",
                workspaceURI: "file:///workspace/Projects/Himalaya",
                parentConversationID: nil,
                nestingDepth: 0,
                agentName: nil,
                clientSurface: .antigravity
            ),
            "sub-1": UsageConversationMetadata(
                conversationID: "sub-1",
                title: "Worker Subagent",
                workspaceURI: "file:///workspace/.gemini/antigravity/worktrees/root-1/worker-1",
                parentConversationID: "root-1",
                nestingDepth: 1,
                agentName: "ui-proto-dev",
                clientSurface: .antigravity
            )
        ]
        let turns: [RawUsageTurn] = [
            RawUsageTurn(
                conversationID: "root-1",
                stepIndex: 1,
                timestamp: anchor.addingTimeInterval(-3_600),
                rawModelID: "gemini-4-neon",
                displayLabel: "Gemini 4 Neon",
                inputTokens: 20_000,
                outputTokens: 2_000,
                thinkingTokens: 800,
                cacheReadTokens: 100_000,
                clientSurface: .antigravity
            ),
            RawUsageTurn(
                conversationID: "sub-1",
                stepIndex: 1,
                timestamp: anchor.addingTimeInterval(-1_800),
                rawModelID: "claude-opus-4-6-high",
                displayLabel: "Claude Opus 4.6",
                inputTokens: 30_000,
                outputTokens: 3_500,
                thinkingTokens: 1_500,
                cacheReadTokens: 150_000,
                clientSurface: .antigravity
            )
        ]

        let snapshotTurns = turns
        let vm = UsageViewModel(
            enableIO: true,
            collector: AntigravityUsageCollector(roots: [], cacheFileURL: nil),
            pricingService: ModelPricingService(cacheDirectory: nil),
            overrideReferenceDate: anchor,
            collectOverride: { _ in
                UsageCollectionResult(
                    turns: snapshotTurns,
                    scannedDatabases: 1,
                    scannedTranscripts: 0,
                    skippedBusyDatabases: 0,
                    cacheHits: 0,
                    collectedAt: anchor,
                    contentRevision: 42,
                    conversationMetadata: metadata
                )
            }
        )
        vm.manualRescan()
        let loaded = await waitUntil(timeoutMs: 2_000) {
            vm.snapshot.totalRequests == 2
        }
        #expect(loaded)
        #expect(vm.snapshot.hasConversationMetadata == true)
        #expect(vm.heroMetrics.hasConversationMetadata == true)
        #expect(vm.snapshot.sessionTrees.count == 1)
        let firstTree = try #require(vm.snapshot.sessionTrees.first)
        #expect(firstTree.rootConversationID == "root-1")
        #expect(firstTree.subagentCount == 1)
        #expect(vm.snapshot.workspaces.contains(where: { $0.displayName == "Himalaya" }))

        // Reslicing to 24H and All preserves conversationMetadata
        vm.selectRangePreset(.last24h)
        #expect(vm.snapshot.hasConversationMetadata == true)
        #expect(vm.snapshot.sessionTrees.count == 1)
        #expect(vm.snapshot.sessionTrees.first?.subagentCount == 1)

        vm.selectRangePreset(.all)
        #expect(vm.snapshot.hasConversationMetadata == true)
        #expect(vm.snapshot.sessionTrees.count == 1)
    }

    @MainActor
    @Test("UsageViewModel enforces UsageNavigationMachine enum sheet mutual exclusion, workspace filter pill, cached snapshots, and live filtered summary")
    func usageViewModelSheetMutexAndWorkspacePill() throws {
        let sample = UsageAggregateSnapshot.smokeSample
        let vm = UsageViewModel(
            enableIO: false,
            overrideSnapshot: sample,
            overrideReferenceDate: sample.generatedAt
        )
        let l10n = L10n(.zhHans)
        #expect(vm.activeTab == .overview)
        #expect(vm.navigationMachine.activeTab == .overview)
        #expect(vm.inspectionTarget == nil)

        let firstSession = try #require(sample.sessionTrees.first)
        let firstReq = try #require(sample.requests.first)

        // Open session sheet -> single enum target guarantees inspectedRequestKey is nil
        vm.inspectSession(firstSession.rootConversationID)
        #expect(vm.inspectionTarget == .session(rootConversationID: firstSession.rootConversationID))
        #expect(vm.inspectedSessionID == firstSession.rootConversationID)
        #expect(vm.inspectedSession?.rootConversationID == firstSession.rootConversationID)
        #expect(vm.inspectedRequestKey == nil)

        // Open request sheet -> replaces enum target atomically
        vm.inspectRequest(firstReq.turnKey)
        #expect(vm.inspectionTarget == .request(turnKey: firstReq.turnKey))
        #expect(vm.inspectedRequestKey == firstReq.turnKey)
        #expect(vm.inspectedSessionID == nil)

        // Setting inspectedSessionID directly replaces request target
        vm.inspectedSessionID = firstSession.rootConversationID
        #expect(vm.inspectionTarget == .session(rootConversationID: firstSession.rootConversationID))
        #expect(vm.inspectedRequestKey == nil)

        vm.dismissInspection()
        #expect(vm.inspectionTarget == nil)

        // Precomputed workspace row snapshots are cached and non-empty
        let wsRows1 = vm.workspaceRowSnapshots(l10n: l10n)
        let wsRows2 = vm.workspaceRowSnapshots(l10n: l10n)
        #expect(wsRows1 == wsRows2)
        #expect(wsRows1.count == sample.workspaces.count)

        // Expansion state lives inside navigationMachine
        vm.toggleSessionExpanded(firstSession.rootConversationID)
        #expect(vm.expandedSessionIDs.contains(firstSession.rootConversationID))
        vm.toggleSessionExpanded(firstSession.rootConversationID)
        #expect(!vm.expandedSessionIDs.contains(firstSession.rootConversationID))

        // Workspace filter pill: drill-down switches to .sessions and updates live filtered summary
        let fullSessionsSnap = vm.sessionsViewSnapshot(l10n: l10n)
        #expect(fullSessionsSnap.rows.count >= 3)
        #expect(fullSessionsSnap.summary.sessionCount == fullSessionsSnap.rows.count)

        let targetWorkspace = try #require(sample.workspaces.first { !$0.isUnassigned })
        vm.inspectWorkspaceSessions(targetWorkspace.workspaceID)
        #expect(vm.activeTab == .sessions)
        #expect(vm.workspaceFilterState == .workspace(id: targetWorkspace.workspaceID, displayName: targetWorkspace.displayName))
        #expect(vm.selectedWorkspaceFilterDisplayName(l10n: l10n) == targetWorkspace.displayName)

        let filteredSnap = vm.sessionsViewSnapshot(l10n: l10n)
        #expect(!filteredSnap.rows.isEmpty)
        #expect(filteredSnap.rows.count < fullSessionsSnap.rows.count)
        #expect(filteredSnap.summary.sessionCount == filteredSnap.rows.count, "Live filtered summary must match visible filtered rows")

        vm.clearWorkspaceFilter()
        #expect(vm.workspaceFilterState == .all)
        #expect(vm.sessionsViewSnapshot(l10n: l10n).rows.count == fullSessionsSnap.rows.count)
    }

    @MainActor
    @Test("UsageViewModel snapshot reconciliation atomically clears dangling sheet, workspace filter, and expanded sessions on empty range switch")
    func usageViewModelNavigationReconciliationOnRangeSwitch() async throws {
        let anchor = Date(timeIntervalSince1970: 1_796_200_000)
        let metadata: [String: UsageConversationMetadata] = [
            "old-root": UsageConversationMetadata(
                conversationID: "old-root",
                title: "Historical Session",
                workspaceURI: "file:///workspace/Projects/Himalaya",
                parentConversationID: nil,
                nestingDepth: 0,
                agentName: nil,
                clientSurface: .antigravity
            ),
            "old-sub": UsageConversationMetadata(
                conversationID: "old-sub",
                title: "Historical Worker",
                workspaceURI: "file:///workspace/.gemini/antigravity/worktrees/old-root/w1",
                parentConversationID: "old-root",
                nestingDepth: 1,
                agentName: "worker",
                clientSurface: .antigravity
            )
        ]
        let turns: [RawUsageTurn] = [
            RawUsageTurn(
                conversationID: "old-root",
                stepIndex: 1,
                timestamp: anchor.addingTimeInterval(-3 * 86_400),
                rawModelID: "gemini-4-neon",
                displayLabel: "Gemini 4 Neon",
                inputTokens: 15_000,
                outputTokens: 1_500,
                cacheReadTokens: 80_000,
                clientSurface: .antigravity
            ),
            RawUsageTurn(
                conversationID: "old-sub",
                stepIndex: 1,
                timestamp: anchor.addingTimeInterval(-3 * 86_400 + 60),
                rawModelID: "claude-sonnet-4-6",
                displayLabel: "Claude Sonnet 4.6",
                inputTokens: 12_000,
                outputTokens: 1_200,
                cacheReadTokens: 60_000,
                clientSurface: .antigravity
            )
        ]

        let snapshotTurns = turns
        let vm = UsageViewModel(
            enableIO: true,
            collector: AntigravityUsageCollector(roots: [], cacheFileURL: nil),
            pricingService: ModelPricingService(cacheDirectory: nil),
            overrideReferenceDate: anchor,
            collectOverride: { _ in
                UsageCollectionResult(
                    turns: snapshotTurns,
                    scannedDatabases: 1,
                    scannedTranscripts: 0,
                    skippedBusyDatabases: 0,
                    cacheHits: 0,
                    collectedAt: anchor,
                    contentRevision: 99,
                    conversationMetadata: metadata
                )
            }
        )
        vm.manualRescan()
        let loaded = await waitUntil(timeoutMs: 2_000) { vm.snapshot.totalRequests == 2 }
        #expect(loaded)

        let wsID = try #require(vm.snapshot.workspaces.first?.workspaceID)
        vm.inspectWorkspaceSessions(wsID)
        vm.toggleSessionExpanded("old-root")
        vm.inspectSession("old-root")
        #expect(vm.workspaceFilterState.workspaceID == wsID)
        #expect(vm.expandedSessionIDs.contains("old-root"))
        #expect(vm.inspectionTarget == .session(rootConversationID: "old-root"))

        // Switch to 24H (empty window) -> reconciliation MUST atomically clear all three!
        vm.selectRangePreset(.last24h)
        #expect(vm.snapshot.totalRequests == 0)
        #expect(vm.workspaceFilterState == .all, "Dangling workspace filter must clear on empty window")
        #expect(vm.expandedSessionIDs.isEmpty, "Dangling expanded session IDs must clear on empty window")
        #expect(vm.inspectionTarget == nil, "Dangling inspection sheet must dismiss on empty window")
    }

    @MainActor
    @Test("UsageScatterPlotModel enforces log10 domain, <=4 iso-cost lines, 2000-point outlier-preserving cap, and nearest-neighbor hysteresis")
    func usageScatterPlotModelAndDownsampling() throws {
        let sample = UsageAggregateSnapshot.smokeSample
        let vm = UsageViewModel(
            enableIO: false,
            overrideSnapshot: sample,
            overrideReferenceDate: sample.generatedAt
        )

        let sessionModel1 = vm.scatterPlotModel(granularity: .session)
        let sessionModel2 = vm.scatterPlotModel(granularity: .session)
        #expect(sessionModel1 == sessionModel2)
        #expect(!sessionModel1.isEmpty)
        #expect(sessionModel1.xMaxLog - sessionModel1.xMinLog >= 2.0)
        #expect(sessionModel1.yMaxLog - sessionModel1.yMinLog >= 2.0)
        #expect(sessionModel1.isoCostLines.count <= UsageScatterPlotModel.maxIsoCostLines)
        #expect(sessionModel1.hasRedOutliers, "smokeSample >200K outlier must populate red layer")

        // Verify binary-search nearest neighbor hits exact center and respects hysteresis
        let target = try #require(sessionModel1.pointsSortedByX.first)
        let plotSize = CGSize(width: 600, height: 260)
        let inset: CGFloat = 10
        let cx = round(inset + target.nx * (plotSize.width - inset * 2))
        let cy = round(inset + (1.0 - target.ny) * (plotSize.height - inset * 2))
        let hit = sessionModel1.nearestPoint(to: CGPoint(x: cx, y: cy), in: plotSize, currentHoveredID: nil)
        #expect(hit?.id == target.id)
        // Hysteresis keeps current point when cursor drifts 15pt away (<= 20pt threshold)
        let stayed = sessionModel1.nearestPoint(
            to: CGPoint(x: cx + 15, y: cy),
            in: plotSize,
            currentHoveredID: target.id
        )
        #expect(stayed?.id == target.id)

        // Request granularity 2,000-point downsampling preserves ALL outliers
        let anchor = Date(timeIntervalSince1970: 1_796_200_000)
        var manyTurns: [RawUsageTurn] = []
        manyTurns.reserveCapacity(2_400)
        for i in 0..<2_395 {
            manyTurns.append(
                RawUsageTurn(
                    conversationID: "bulk-\(i / 20)",
                    stepIndex: (i % 20) + 1,
                    timestamp: anchor.addingTimeInterval(-Double(i * 10)),
                    rawModelID: "gemini-4-hydrogen-tiered-high",
                    displayLabel: "Gemini 4 Hydrogen",
                    inputTokens: 12_000,
                    outputTokens: 1_000,
                    cacheReadTokens: 80_000
                )
            )
        }
        // Add 5 explicit >200K long-context outliers at older timestamps
        for j in 0..<5 {
            manyTurns.append(
                RawUsageTurn(
                    conversationID: "outlier-\(j)",
                    stepIndex: 1,
                    timestamp: anchor.addingTimeInterval(-Double(100_000 + j * 100)),
                    rawModelID: "claude-sonnet-4-5",
                    displayLabel: "Claude Sonnet 4.5",
                    inputTokens: 180_000,
                    outputTokens: 4_000,
                    cacheReadTokens: 80_000,
                    cacheWriteTokens: 20_000
                )
            )
        }
        let bulkSnap = UsageAggregator.aggregate(
            turns: manyTurns,
            catalog: BundledPricingSnapshot.defaultCatalog,
            timeRange: .all,
            now: anchor
        )
        let reqModel = UsageScatterPlotModel.build(from: bulkSnap, granularity: .request)
        #expect(reqModel.isTruncated == true)
        #expect(reqModel.rawTotalCount == 2_400)
        #expect(reqModel.plottedCount == UsageScatterPlotModel.maxRequestPoints)
        #expect(reqModel.redDots.count == 5, "All 5 >200K outliers must survive 2,000-point request downsampling")
    }

    @Test("UsageViewModel FinOps ledger & P1 formatters enforce fail-closed unpriced display and zero-ICU formatting")
    func usageFinOpsLedgerFormatting() {
        // Fail-closed when unpriced
        #expect(UsageViewModel.formatSignedCostUSD(Decimal(42), hasPricedData: false) == "—")
        #expect(UsageViewModel.formatCompactDollarOrZero(Decimal(0), hasPricedData: false) == "—")
        #expect(UsageViewModel.formatCompactDollarOrZero(Decimal(12), hasPricedData: false) == "—")

        // Signed positive, negative, zero when priced
        #expect(UsageViewModel.formatSignedCostUSD(Decimal(string: "412.8")!, hasPricedData: true, includeNegativeSign: false) == "$412.80")
        #expect(UsageViewModel.formatSignedCostUSD(Decimal(string: "-18.5")!, hasPricedData: true, includeNegativeSign: true) == "-$18.50")
        #expect(UsageViewModel.formatSignedCostUSD(Decimal(string: "-18.5")!, hasPricedData: true, includeNegativeSign: false) == "$18.50")
        #expect(UsageViewModel.formatSignedCostUSD(Decimal(0), hasPricedData: true) == "$0")
        #expect(UsageViewModel.formatCompactDollarOrZero(Decimal(0), hasPricedData: true) == "$0")
        #expect(UsageViewModel.formatCompactDollarOrZero(Decimal(string: "38.2")!, hasPricedData: true) == "$38.20")

        // Amplification & percentages & log ticks
        #expect(UsageViewModel.formatAmplification(nil) == "—")
        #expect(UsageViewModel.formatAmplification(0) == "—")
        #expect(UsageViewModel.formatAmplification(2.44) == "2.4×")
        #expect(UsageViewModel.formatWholePercent(nil) == "—")
        #expect(UsageViewModel.formatWholePercent(0.312) == "31%")
        #expect(UsageViewModel.formatLogTokenTick(4) == "10K")
        #expect(UsageViewModel.formatLogTokenTick(6) == "1M")
        #expect(UsageViewModel.formatLogDollarTick(-2) == "$0.01")
        #expect(UsageViewModel.formatLogDollarTick(1) == "$10")
        #expect(UsageViewModel.formatIsoCostLabel(0.3) == "$0.3/1M")
        #expect(UsageViewModel.formatIsoCostLabel(3.0) == "$3/1M")
    }

    // MARK: - 9. Usage P2 Analytics (4-Lens Attribution, Activity Heatmap, 5h Burn Rate, Structured Export)

    @MainActor
    @Test("UsageViewModel P2 precomputes cached effort/client attribution rows, 168+91 activity heatmap grids with O(1) lookup, and calibrated 5h burn rate")
    func usageP2AttributionHeatmapAndBurnRate() throws {
        let sample = UsageAggregateSnapshot.smokeSample
        let vm = UsageViewModel(
            enableIO: false,
            overrideSnapshot: sample,
            overrideReferenceDate: sample.generatedAt
        )
        let l10n = L10n(.zhHans)

        // 1. 4-lens Attribution navigation + cached effort/client snapshots
        vm.selectAttributionLens(.effortTiers)
        #expect(vm.attributionLens == .effortTiers)
        let effortRows1 = vm.effortRowSnapshots(l10n: l10n)
        let effortRows2 = vm.effortRowSnapshots(l10n: l10n)
        #expect(effortRows1 == effortRows2)
        #expect(effortRows1.count == sample.effortTiers.count)
        #expect(effortRows1.count >= 4, "smokeSample must populate multiple effort tiers")
        #expect(effortRows1.first?.showTopDivider == false)

        vm.selectAttributionLens(.clientSurfaces)
        #expect(vm.attributionLens == .clientSurfaces)
        let clientRows1 = vm.clientSurfaceRowSnapshots(l10n: l10n)
        let clientRows2 = vm.clientSurfaceRowSnapshots(l10n: l10n)
        #expect(clientRows1 == clientRows2)
        #expect(clientRows1.count == sample.clientSurfaces.count)
        #expect(clientRows1.count >= 2, "smokeSample must populate multiple client surfaces")
        if let unknownIndex = clientRows1.firstIndex(where: \.isUnknown) {
            #expect(unknownIndex == clientRows1.count - 1, "Unknown client surface must always sort last")
        }

        // 2. Activity Rhythm 2-lens toggle + pre-bucketed 168 matrix & 168 (24-week) calendar cells + O(1) lookup
        #expect(vm.activityViewMode == .weekdayHour)
        vm.selectActivityViewMode(.calendar24Weeks)
        #expect(vm.activityViewMode == .calendar24Weeks)
        vm.selectActivityViewMode(.weekdayHour)
        #expect(vm.activityViewMode == .weekdayHour)

        // Codable backward compatibility for legacy "calendar13Weeks" & unknown strings
        let decoder = JSONDecoder()
        #expect(try decoder.decode(UsageActivityViewMode.self, from: Data("\"calendar24Weeks\"".utf8)) == .calendar24Weeks)
        #expect(try decoder.decode(UsageActivityViewMode.self, from: Data("\"calendar13Weeks\"".utf8)) == .calendar24Weeks)
        #expect(try decoder.decode(UsageActivityViewMode.self, from: Data("\"weekdayHour\"".utf8)) == .weekdayHour)
        #expect(try decoder.decode(UsageActivityViewMode.self, from: Data("\"future-mode\"".utf8)) == .weekdayHour)

        let heatmap1 = vm.activityHeatmapSnapshot(l10n: l10n)
        let heatmap2 = vm.activityHeatmapSnapshot(l10n: l10n)
        #expect(heatmap1 == heatmap2)
        #expect(heatmap1.hasAnyTimestampedData == true)
        #expect(heatmap1.matrixReadoutGrid.count == 168)
        #expect(heatmap1.calendarReadoutGrid.count == 168)
        #expect(heatmap1.matrixActiveCount > 0)
        #expect(heatmap1.calendarActiveDays > 0)
        #expect(heatmap1.matrixSummaryText != nil)
        #expect(!heatmap1.calendarSummaryText.isEmpty)

        // Every cell across the intensity layers partitions all 168 matrix & 168 calendar coordinates exactly once
        let matrixCoordCount =
            heatmap1.matrixEmpty.count
            + heatmap1.matrixOutside.count
            + heatmap1.matrixBucket1.count
            + heatmap1.matrixBucket2.count
            + heatmap1.matrixBucket3.count
            + heatmap1.matrixBucket4.count
        #expect(matrixCoordCount == 168)

        let calCoordCount =
            heatmap1.calendarEmpty.count
            + heatmap1.calendarOutside.count
            + heatmap1.calendarBucket1.count
            + heatmap1.calendarBucket2.count
            + heatmap1.calendarBucket3.count
            + heatmap1.calendarBucket4.count
        #expect(calCoordCount == 168)

        // O(1) coordinate lookup returns valid cells and nil out-of-bounds
        let originMatrixCell = try #require(heatmap1.cell(for: .weekdayHour, col: 0, row: 0))
        #expect(originMatrixCell.col == 0 && originMatrixCell.row == 0)
        #expect(heatmap1.cell(for: .weekdayHour, col: 24, row: 0) == nil)
        #expect(heatmap1.cell(for: .weekdayHour, col: -1, row: 0) == nil)
        let lastCalCell = try #require(heatmap1.cell(for: .calendar24Weeks, col: 23, row: 6))
        #expect(lastCalCell.col == 23 && lastCalCell.row == 6)
        #expect(heatmap1.cell(for: .calendar24Weeks, col: 24, row: 0) == nil)
        #expect(heatmap1.cell(for: .calendar24Weeks, col: -1, row: 0) == nil)

        // smokeSample date consistency: dailyBuckets last date matches calendarEndLabel
        if let lastBucket = sample.dailyBuckets.last {
            #expect(heatmap1.calendarEndLabel == String(lastBucket.id.dropFirst(5)))
        }

        // 3. Passive Rolling 5h Burn Rate on smokeSample is active & calibrated (never fake quota %)
        if case .active(_, _, let reqCount, let tokensPerHour, _, let baseline) = heatmap1.burnRateState {
            #expect(reqCount > 0)
            #expect(tokensPerHour > 0)
            if case .calibrated(let p90Tokens, let peakTokens, let ratioToP90, _) = baseline {
                #expect(p90Tokens > 0)
                #expect(peakTokens >= p90Tokens)
                #expect(ratioToP90 > 0)
                let p90Str = UsageViewModel.formatCompactTokens(p90Tokens)
                let peakStr = UsageViewModel.formatCompactTokens(peakTokens)
                let calibratedHelpZh = l10n.usageBurnRateCalibratedHelp(p90Tokens: p90Str, peakTokens: peakStr)
                let calibratedHelpEn = L10n(.en).usageBurnRateCalibratedHelp(p90Tokens: p90Str, peakTokens: peakStr)
                #expect(calibratedHelpZh.contains(p90Str) && calibratedHelpZh.contains(peakStr))
                #expect(!calibratedHelpZh.contains("3 个活跃"))
                #expect(calibratedHelpEn.contains(p90Str) && calibratedHelpEn.contains(peakStr))
                #expect(!calibratedHelpEn.contains("across 3 active"))
            } else {
                Issue.record("Expected calibrated P90 baseline on smokeSample, got \(baseline)")
            }
        } else {
            Issue.record("Expected active 5h burn rate on smokeSample, got \(heatmap1.burnRateState)")
        }
    }

    @MainActor
    @Test("UsageViewModel P2 off-main-actor structured export writes RFC 4180 CSV & JSON atomically and returns exportMachine to .idle")
    func usageP2OffMainActorAtomicExport() async throws {
        let sample = UsageAggregateSnapshot.smokeSample
        let vm = UsageViewModel(
            enableIO: false,
            overrideSnapshot: sample,
            overrideReferenceDate: sample.generatedAt
        )
        let l10n = L10n(.en)

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("himalaya-usage-export-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // 1. Export Requests CSV
        let reqURL = tempDir.appendingPathComponent("requests.csv")
        vm.exportUsageData(scope: .requests, format: .csv, to: reqURL, l10n: l10n)
        let reqFinished = await waitUntil(timeoutMs: 3_000) {
            !vm.isExporting && FileManager.default.fileExists(atPath: reqURL.path)
        }
        #expect(reqFinished)
        #expect(vm.exportMachine.phase == .idle)
        let reqCSV = try String(contentsOf: reqURL, encoding: .utf8)
        let reqLines = reqCSV.split(whereSeparator: \.isNewline)
        #expect(reqLines.count == sample.requests.count + 1, "Requests CSV must contain header + exact row count")
        #expect(reqLines.first?.contains("conversation_id") == true)

        // 2. Export Sessions CSV
        let sessURL = tempDir.appendingPathComponent("sessions.csv")
        vm.exportUsageData(scope: .sessions, format: .csv, to: sessURL, l10n: l10n)
        let sessFinished = await waitUntil(timeoutMs: 3_000) {
            !vm.isExporting && FileManager.default.fileExists(atPath: sessURL.path)
        }
        #expect(sessFinished)
        let sessCSV = try String(contentsOf: sessURL, encoding: .utf8)
        let sessLines = sessCSV.split(whereSeparator: \.isNewline)
        #expect(sessLines.count == sample.sessionTrees.count + 1)

        // 3. Export Summary JSON
        let jsonURL = tempDir.appendingPathComponent("snapshot.json")
        vm.exportUsageData(scope: .summary, format: .json, to: jsonURL, l10n: l10n)
        let jsonFinished = await waitUntil(timeoutMs: 3_000) {
            !vm.isExporting && FileManager.default.fileExists(atPath: jsonURL.path)
        }
        #expect(jsonFinished)
        let jsonData = try Data(contentsOf: jsonURL)
        let jsonObject = try JSONSerialization.jsonObject(with: jsonData) as? [String: Any]
        #expect(jsonObject != nil)
        #expect(jsonObject?["effortTiers"] != nil)
        #expect(jsonObject?["clientSurfaces"] != nil)
    }

    // MARK: - 10. Stage 2 Adversarial Geometry, Concurrency & Export Failure Hardening

    @Test("Adversarial geometry torture: heatmap & scatter Shapes and O(1) / binary-search hit-tests survive zero, negative, 1px, NaN, and Inf inputs")
    func usageAdversarialGeometryTorture() {
        let hostileRects: [CGRect] = [
            .zero,
            CGRect(x: 0, y: 0, width: -10, height: -5),
            CGRect(x: 0, y: 0, width: 0, height: 120),
            CGRect(x: 0, y: 0, width: 120, height: 0),
            CGRect(x: 0, y: 0, width: 0.25, height: 0.25),
            CGRect(x: 0, y: 0, width: 1, height: 1),
            CGRect(x: CGFloat.nan, y: 0, width: 100, height: 100),
            CGRect(x: 0, y: 0, width: CGFloat.nan, height: 100),
            CGRect(x: 0, y: 0, width: 100, height: CGFloat.infinity),
            CGRect(x: 0, y: 0, width: -CGFloat.infinity, height: 50)
        ]

        let mixedCoords: [UsageHeatmapGridCoord] = [
            UsageHeatmapGridCoord(col: 0, row: 0),
            UsageHeatmapGridCoord(col: 23, row: 6),
            UsageHeatmapGridCoord(col: -1, row: 0),
            UsageHeatmapGridCoord(col: 99, row: 99)
        ]
        let heatmapShape = UsageHeatmapCellsShape(
            coords: mixedCoords,
            cols: 24,
            rows: 7,
            gap: 3,
            cornerRadius: 2.5
        )
        let badGapShape = UsageHeatmapCellsShape(
            coords: mixedCoords,
            cols: 24,
            rows: 7,
            gap: .nan,
            cornerRadius: .infinity
        )

        let mixedDots: [UsageScatterDotGeometry] = [
            UsageScatterDotGeometry(nx: 0.5, ny: 0.5, diameter: 6),
            UsageScatterDotGeometry(nx: .nan, ny: 0.5, diameter: 6),
            UsageScatterDotGeometry(nx: 0.2, ny: .infinity, diameter: 6),
            UsageScatterDotGeometry(nx: 0.3, ny: 0.4, diameter: -5)
        ]
        let dotsShape = UsageScatterDotsShape(dots: mixedDots, inset: 10)
        let badInsetDotsShape = UsageScatterDotsShape(dots: mixedDots, inset: .nan)
        let gridShape = UsageScatterHorizontalGridShape(tickFractions: [0.0, 0.5, 1.0, .nan, .infinity], inset: 10)
        let isoShape = UsageScatterIsoCostLinesShape(
            lines: [
                UsageScatterIsoCostLine(ratePerMillion: 1.0, label: "$1/1M", nx1: 0, ny1: 0, nx2: 1, ny2: 1, exitsTop: true),
                UsageScatterIsoCostLine(ratePerMillion: 3.0, label: "bad", nx1: .nan, ny1: 0, nx2: .infinity, ny2: 1, exitsTop: false)
            ],
            inset: 10
        )

        for rect in hostileRects {
            let paths = [
                heatmapShape.path(in: rect),
                badGapShape.path(in: rect),
                dotsShape.path(in: rect),
                badInsetDotsShape.path(in: rect),
                gridShape.path(in: rect),
                isoShape.path(in: rect)
            ]
            let isValidRect = rect.minX.isFinite && rect.minY.isFinite
                && rect.width.isFinite && rect.height.isFinite
                && rect.width > 0 && rect.height > 0
            for path in paths {
                if !isValidRect {
                    #expect(path.isEmpty, "Hostile rect \(rect) must produce an empty Path")
                } else if !path.isEmpty {
                    let b = path.boundingRect
                    #expect(!b.isNull && b.origin.x.isFinite && b.origin.y.isFinite && b.width.isFinite && b.height.isFinite)
                }
            }
            if isValidRect {
                // Valid shapes on tiny 0.25px / 1px positive rects still produce non-empty finite geometry
                #expect(!paths[0].isEmpty)
                #expect(!paths[2].isEmpty)
                #expect(!paths[4].isEmpty)
                #expect(!paths[5].isEmpty)
                // Shapes with NaN gap / NaN inset safely stay empty
                #expect(paths[1].isEmpty)
                #expect(paths[3].isEmpty)
            }
        }

        // O(1) heatmap hit-test safely returns nil on every invalid/hostile size or pointer location
        let hostilePoints: [CGPoint] = [
            CGPoint(x: -1, y: 10),
            CGPoint(x: 10, y: -1),
            CGPoint(x: CGFloat.nan, y: 10),
            CGPoint(x: 10, y: CGFloat.nan),
            CGPoint(x: CGFloat.infinity, y: 10),
            CGPoint(x: 10, y: -CGFloat.infinity),
            CGPoint(x: 500, y: 10)
        ]
        let validSize = CGSize(width: 400, height: 130)
        for pt in hostilePoints {
            #expect(UsageActivityHeatmapHitTest.cellIndex(location: pt, cols: 24, rows: 7, gap: 3, size: validSize) == nil)
        }
        for badSize in [CGSize.zero, CGSize(width: -10, height: 50), CGSize(width: CGFloat.nan, height: 50), CGSize(width: 50, height: CGFloat.infinity)] {
            #expect(UsageActivityHeatmapHitTest.cellIndex(location: CGPoint(x: 5, y: 5), cols: 24, rows: 7, gap: 3, size: badSize) == nil)
        }
        #expect(UsageActivityHeatmapHitTest.cellIndex(location: CGPoint(x: 5, y: 5), cols: 0, rows: 7, gap: 3, size: validSize) == nil)
        #expect(UsageActivityHeatmapHitTest.cellIndex(location: CGPoint(x: 5, y: 5), cols: 24, rows: 7, gap: -1, size: validSize) == nil)
        // Valid 1px edge size clamps cleanly into valid cell bounds
        let tinyHit = UsageActivityHeatmapHitTest.cellIndex(location: CGPoint(x: 0.5, y: 0.5), cols: 24, rows: 7, gap: 0, size: CGSize(width: 1, height: 1))
        #expect(tinyHit != nil && tinyHit!.col >= 0 && tinyHit!.col < 24 && tinyHit!.row >= 0 && tinyHit!.row < 7)

        // Scatter binary-search hit-test safely returns nil on hostile locations/sizes
        let scatterModel = UsageScatterPlotModel.build(from: UsageAggregateSnapshot.smokeSample, granularity: .session)
        for pt in hostilePoints {
            if !pt.x.isFinite || !pt.y.isFinite {
                #expect(scatterModel.nearestPoint(to: pt, in: CGSize(width: 600, height: 260), currentHoveredID: nil) == nil)
            }
        }
        for badSize in [CGSize.zero, CGSize(width: 1, height: 1), CGSize(width: -100, height: 200), CGSize(width: CGFloat.nan, height: 200), CGSize(width: CGFloat.infinity, height: 200)] {
            #expect(scatterModel.nearestPoint(to: CGPoint(x: 50, y: 50), in: badSize, currentHoveredID: nil) == nil)
        }
    }

    @MainActor
    @Test("UsageViewModel P2 export enforces single-flight overlap rejection, generation immunity, mid-export range-switch safety, and unwritable-path rollback")
    func usageP2ExportConcurrencyAndFailureRollback() async throws {
        let sample = UsageAggregateSnapshot.smokeSample
        let vm = UsageViewModel(
            enableIO: false,
            overrideSnapshot: sample,
            overrideReferenceDate: sample.generatedAt
        )
        let l10n = L10n(.en)
        let isolatedToastCenter = HimalayaToastCenter(presentsPanel: false)

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("himalaya-usage-export-adv-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // 1. Rapid duplicate export attempts: single-flight guard rejects overlapping second export
        let firstURL = tempDir.appendingPathComponent("first.csv")
        let duplicateURL = tempDir.appendingPathComponent("duplicate.csv")
        let firstAccepted = vm.exportUsageData(
            scope: .requests,
            format: .csv,
            to: firstURL,
            l10n: l10n,
            toastCenter: isolatedToastCenter
        )
        let duplicateAccepted = vm.exportUsageData(
            scope: .sessions,
            format: .csv,
            to: duplicateURL,
            l10n: l10n,
            toastCenter: isolatedToastCenter
        )
        #expect(firstAccepted == true)
        #expect(duplicateAccepted == false, "Single-flight guard must reject overlapping export while active")
        #expect(vm.isExporting == true)

        // 2. Switching time-range preset mid-export must NOT crash or corrupt the in-flight export
        vm.selectRangePreset(.last24h)
        let firstDone = await waitUntil(timeoutMs: 3_000) {
            !vm.isExporting && FileManager.default.fileExists(atPath: firstURL.path)
        }
        #expect(firstDone)
        #expect(vm.exportMachine.phase == .idle)
        #expect(!FileManager.default.fileExists(atPath: duplicateURL.path), "Rejected duplicate export must never write a file")
        #expect(isolatedToastCenter.visibleItems.contains { $0.tone == .success })

        // 3. Stale generation completion immunity on UsageExportMachine
        var machine = UsageExportMachine()
        let startEffects = machine.transition(.start(scope: .summary, format: .json))
        guard case .beginExport(let activeGen, _, _) = startEffects.first else {
            Issue.record("Expected .beginExport effect")
            return
        }
        let staleFinish = machine.transition(.finish(generation: activeGen + 99))
        let staleFail = machine.transition(.fail(generation: 0))
        #expect(staleFinish == [.none])
        #expect(staleFail == [.none])
        #expect(machine.phase == .running(generation: activeGen, scope: .summary, format: .json))

        // 4. Unwritable target path fails cleanly with rollback to .idle, error toast, and zero half-written files
        let blockerFile = tempDir.appendingPathComponent("not-a-directory")
        try Data("blocker".utf8).write(to: blockerFile)
        let impossibleTarget = blockerFile.appendingPathComponent("nested/export.csv")
        let failToastCenter = HimalayaToastCenter(presentsPanel: false)
        let failStarted = vm.exportUsageData(
            scope: .requests,
            format: .csv,
            to: impossibleTarget,
            l10n: l10n,
            toastCenter: failToastCenter
        )
        #expect(failStarted == true)
        let failedCleanly = await waitUntil(timeoutMs: 3_000) {
            !vm.isExporting && !failToastCenter.visibleItems.isEmpty
        }
        #expect(failedCleanly)
        #expect(vm.exportMachine.phase == .idle, "Failed export must always return exportMachine to .idle")
        #expect(!FileManager.default.fileExists(atPath: impossibleTarget.path))
        #expect(failToastCenter.visibleItems.contains { $0.tone == .error })
    }

    @MainActor
    @Test("Usage in-page push navigation, bi-directional actor filter sync, single-row top-step expand, Overview Cost Anatomy, and zero NSDecimalNumber")
    func usageInPageDetailPushCostAnatomyAndZeroNSDecimalNumber() throws {
        let sample = UsageAggregateSnapshot.smokeSample
        let vm = UsageViewModel(
            enableIO: false,
            overrideSnapshot: sample,
            overrideReferenceDate: sample.generatedAt
        )
        let l10n = L10n(.zhHans)

        // 1. Overview Cost Anatomy snapshot (4 buckets, exact conservation & fail-closed unpriced behavior)
        let overviewAnatomy = vm.overviewCostAnatomySnapshot(l10n: l10n)
        #expect(overviewAnatomy.hasPricedData == true)
        #expect(overviewAnatomy.totalTokens > 0)
        #expect(overviewAnatomy.buckets.count == 4)
        #expect(overviewAnatomy.buckets.map(\.kind) == [.outputAndThinking, .cacheWrite, .freshInput, .cacheRead])
        let shareSum = overviewAnatomy.segmentShares.reduce(0.0, +)
        #expect(abs(shareSum - 1.0) < 0.005, "4-bucket shares must sum to ~1.0 (got \(shareSum))")

        let unpricedAnatomy = UsageViewModel.buildCostAnatomySnapshot(
            from: sample.costAnatomy,
            hasPricedData: false,
            l10n: l10n
        )
        #expect(unpricedAnatomy.totalCostText == "—")
        #expect(unpricedAnatomy.buckets.allSatisfy { $0.costText == "—" && $0.sharePctText == "—" && $0.share == 0.0 })

        // 2. Attribution Top Driver snapshot points to highest-cost session & pushes directly from Overview
        let topDriver = try #require(vm.attributionTopDriverSnapshot(l10n: l10n))
        #expect(!topDriver.title.isEmpty)
        vm.selectActiveTab(.overview)
        vm.pushSessionDetail(topDriver.rootConversationID)
        #expect(vm.detailRoute.sessionID == topDriver.rootConversationID)
        #expect(vm.detailRoute.returnTab == .overview)
        vm.popDetail()
        #expect(vm.detailRoute.isRoot)
        #expect(vm.activeTab == .overview)

        // 3. Push Swarm session from Sessions tab, verify 5-card precomputed snapshot, actor filter sync & single-row step expand
        vm.selectActiveTab(.sessions)
        vm.pushSessionDetail("smoke-swarm-root")
        let detailAll = try #require(vm.sessionDetailViewSnapshot(l10n: l10n))
        #expect(detailAll.kpiItems.count == 6)
        #expect(detailAll.costAnatomy.buckets.count == 4)
        #expect(!detailAll.modelSlices.isEmpty)
        #expect(detailAll.subagentRows.count >= 4)
        #expect(detailAll.actorChips.count == detailAll.subagentRows.count + 2)
        #expect(!detailAll.topSteps.isEmpty)

        // Single-row inline step expansion
        let stepA = try #require(detailAll.topSteps.first?.id)
        let stepB = try #require(detailAll.topSteps.dropFirst().first?.id)
        vm.toggleDetailExpandedStep(stepA)
        #expect(vm.detailRoute.expandedStepID == stepA)
        vm.toggleDetailExpandedStep(stepB)
        #expect(vm.detailRoute.expandedStepID == stepB, "Expanding a second step must atomically collapse the first")
        vm.toggleDetailExpandedStep(stepB)
        #expect(vm.detailRoute.expandedStepID == nil)

        // Bi-directional actor filter filters topSteps and clears any expanded step
        let targetSubagent = try #require(detailAll.subagentRows.first)
        vm.toggleDetailExpandedStep(stepA)
        vm.selectDetailActorFilter(targetSubagent.conversationID)
        #expect(vm.detailRoute.selectedActorID == targetSubagent.conversationID)
        #expect(vm.detailRoute.expandedStepID == nil, "Changing actor filter must clear expandedStepID")
        let detailFiltered = try #require(vm.sessionDetailViewSnapshot(l10n: l10n))
        #expect(!detailFiltered.topSteps.isEmpty)
        #expect(detailFiltered.topSteps.allSatisfy { $0.actorID == targetSubagent.conversationID })
        #expect(detailFiltered.subagentRows.first(where: { $0.conversationID == targetSubagent.conversationID })?.isSelected == true)

        // Top steps sort switcher
        vm.selectDetailTopStepSort(.promptDescending)
        #expect(vm.detailRoute.topStepsSort == .promptDescending)
        let detailPromptSorted = try #require(vm.sessionDetailViewSnapshot(l10n: l10n))
        if detailPromptSorted.topSteps.count >= 2 {
            #expect(detailPromptSorted.topSteps[0].step.totalPromptTokens >= detailPromptSorted.topSteps[1].step.totalPromptTokens)
        }

        // Pop restores .sessions cleanly
        vm.popDetail()
        #expect(vm.detailRoute.isRoot)
        #expect(vm.activeTab == .sessions)

        // 4. In-page Request Detail push/pop from Requests tab
        vm.selectActiveTab(.requests)
        let firstReq = try #require(sample.requests.first)
        vm.pushRequestDetail(firstReq.turnKey)
        #expect(vm.detailRoute.requestKey == firstReq.turnKey)
        #expect(vm.detailRoute.returnTab == .requests)
        vm.popDetail()
        #expect(vm.detailRoute.isRoot)
        #expect(vm.activeTab == .requests)

        // 5. Adversarial geometry torture on UsageCostAnatomySegmentShape
        let badRects: [CGRect] = [
            .zero,
            CGRect(x: 0, y: 0, width: 1, height: 8),
            CGRect(x: 0, y: 0, width: -20, height: 8),
            CGRect(x: CGFloat.nan, y: 0, width: 200, height: 8),
            CGRect(x: 0, y: 0, width: CGFloat.infinity, height: 8)
        ]
        for rect in badRects {
            for idx in 0..<4 {
                let p = UsageCostAnatomySegmentShape(
                    shares: [0.5, 0.25, 0.15, 0.10],
                    segmentIndex: idx,
                    gap: 1.0,
                    cornerRadius: 4.0
                ).path(in: rect)
                #expect(p.boundingRect.width.isFinite)
                #expect(p.boundingRect.height.isFinite)
            }
        }

        // 6. Static contract: zero .sheet( and zero hasMeasuredWidth in UsageModuleView.swift, zero NSDecimalNumber code in Features/Usage/
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let usageDir = repoRoot.appendingPathComponent("Sources/HimalayaApp/Features/Usage")
        let moduleSource = try String(contentsOf: usageDir.appendingPathComponent("UsageModuleView.swift"), encoding: .utf8)
        #expect(!moduleSource.contains(".sheet("), "UsageModuleView must have zero modal .sheet popups")
        #expect(!moduleSource.contains("hasMeasuredWidth"), "UsageModuleView must use explicit hysteresis layout FSMs with zero hasMeasuredWidth booleans")

        let usageFiles = try FileManager.default.contentsOfDirectory(at: usageDir, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" }
        #expect(usageFiles.count >= 8)
        for file in usageFiles {
            let source = try String(contentsOf: file, encoding: .utf8)
            for line in source.components(separatedBy: .newlines) {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("//") || trimmed.hasPrefix("///") { continue }
                #expect(!trimmed.contains("NSDecimalNumber("), "\(file.lastPathComponent) must not allocate NSDecimalNumber")
            }
        }
    }

    // MARK: - 11. Step 2.D Hardening: Cache Isolation, Debounced Search, Multi-Dim Scope, Custom Date, Hitstop, B9 & 25k Stress

    private func makeLocalDate(
        year: Int,
        month: Int,
        day: Int,
        hour: Int,
        minute: Int = 0,
        calendar: Calendar = .current
    ) throws -> Date {
        var comps = DateComponents()
        comps.calendar = calendar
        comps.timeZone = calendar.timeZone
        comps.year = year
        comps.month = month
        comps.day = day
        comps.hour = hour
        comps.minute = minute
        comps.second = 0
        return try #require(calendar.date(from: comps))
    }

    @MainActor
    @Test("Equal-size disjoint custom date ranges isolate RowSnapshot, TrendSeries, PresetSnapshot, RequestQuery caches and activeTimeWindowSelection")
    func usageCustomDateEqualCountCacheIsolation() async throws {
        let cal = Calendar.current
        let anchor = try makeLocalDate(year: 2026, month: 12, day: 10, hour: 18, calendar: cal)
        let dayA1 = try makeLocalDate(year: 2026, month: 12, day: 1, hour: 10, calendar: cal)
        let dayA2 = try makeLocalDate(year: 2026, month: 12, day: 1, hour: 11, calendar: cal)
        let dayB1 = try makeLocalDate(year: 2026, month: 12, day: 3, hour: 14, calendar: cal)
        let dayB2 = try makeLocalDate(year: 2026, month: 12, day: 3, hour: 15, calendar: cal)
        let todayTurn = try makeLocalDate(year: 2026, month: 12, day: 10, hour: 12, calendar: cal)

        let turns: [RawUsageTurn] = [
            RawUsageTurn(
                conversationID: "sess-day-a",
                stepIndex: 1,
                timestamp: dayA1,
                rawModelID: "claude-opus-4-6",
                displayLabel: "Claude Opus 4.6",
                inputTokens: 10_000,
                outputTokens: 20_000,
                cacheReadTokens: 0,
                clientSurface: .antigravity
            ),
            RawUsageTurn(
                conversationID: "sess-day-a",
                stepIndex: 2,
                timestamp: dayA2,
                rawModelID: "claude-opus-4-6",
                displayLabel: "Claude Opus 4.6",
                inputTokens: 12_000,
                outputTokens: 18_000,
                cacheReadTokens: 0,
                clientSurface: .antigravity
            ),
            RawUsageTurn(
                conversationID: "sess-day-b",
                stepIndex: 1,
                timestamp: dayB1,
                rawModelID: "gemini-2.5-pro",
                displayLabel: "Gemini 2.5 Pro",
                inputTokens: 2_000,
                outputTokens: 500,
                cacheReadTokens: 0,
                clientSurface: .antigravity
            ),
            RawUsageTurn(
                conversationID: "sess-day-b",
                stepIndex: 2,
                timestamp: dayB2,
                rawModelID: "gemini-2.5-pro",
                displayLabel: "Gemini 2.5 Pro",
                inputTokens: 3_000,
                outputTokens: 600,
                cacheReadTokens: 0,
                clientSurface: .antigravity
            ),
            RawUsageTurn(
                conversationID: "sess-today",
                stepIndex: 1,
                timestamp: todayTurn,
                rawModelID: "claude-sonnet-4-6",
                displayLabel: "Claude Sonnet 4.6",
                inputTokens: 5_000,
                outputTokens: 1_500,
                cacheReadTokens: 0,
                clientSurface: .antigravity
            )
        ]

        let vm = UsageViewModel(enableIO: false, overrideReferenceDate: anchor)
        vm.loadSyntheticTurnsForSmoke(turns, collectedAt: anchor)
        vm.selectActiveTab(.requests)
        vm.selectRequestSortKey(.costDescending)
        let l10n = L10n(.en)

        let customA = try #require(UsageCustomDateRange(startDay: "2026-12-01", endDay: "2026-12-01"))
        let customB = try #require(UsageCustomDateRange(startDay: "2026-12-03", endDay: "2026-12-03"))

        vm.selectCustomDateRange(customA)
        #expect(vm.timeWindowSelection == .custom(customA))
        #expect(vm.snapshot.totalRequests == 2)
        let costA = vm.heroMetrics.totalCostUSD
        let rowsA = vm.rowSnapshots(l10n: l10n)
        let trendA = vm.trendChartSeries(l10n: l10n)
        let reqsA = vm.filteredRequests
        #expect(rowsA.map(\.id) == ["claude-opus-4-6"])
        #expect(trendA.isHourly == true)
        #expect(trendA.points.first?.id.hasPrefix("2026-12-01T") == true)
        #expect(reqsA.count == 2)
        #expect(reqsA.allSatisfy { $0.turnKey.conversationID == "sess-day-a" })

        // Verify lookupRequestInActiveWindow succeeds when lowerBound > 0
        let firstKeyA = try #require(reqsA.first?.turnKey)
        vm.pushRequestDetail(firstKeyA)
        #expect(vm.inspectedRequest?.turnKey == firstKeyA)
        vm.popDetail()

        // Switch to equal-count disjoint custom range B
        vm.selectCustomDateRange(customB)
        #expect(vm.timeWindowSelection == .custom(customB))
        #expect(vm.snapshot.totalRequests == 2)
        let costB = vm.heroMetrics.totalCostUSD
        let rowsB = vm.rowSnapshots(l10n: l10n)
        let trendB = vm.trendChartSeries(l10n: l10n)
        let reqsB = vm.filteredRequests
        #expect(costA > costB)
        #expect(rowsB.map(\.id) == ["gemini-2.5-pro"])
        #expect(trendB.points.first?.id.hasPrefix("2026-12-03T") == true)
        #expect(reqsB.count == 2)
        #expect(reqsB.allSatisfy { $0.turnKey.conversationID == "sess-day-b" })

        let firstKeyB = try #require(reqsB.first?.turnKey)
        vm.pushRequestDetail(firstKeyB)
        #expect(vm.inspectedRequest?.turnKey == firstKeyB)
        vm.popDetail()

        // Switch back to A -> cached hits MUST remain strictly isolated to A
        vm.selectCustomDateRange(customA)
        #expect(vm.heroMetrics.totalCostUSD == costA)
        #expect(vm.rowSnapshots(l10n: l10n).map(\.id) == ["claude-opus-4-6"])
        #expect(vm.trendChartSeries(l10n: l10n).points.first?.id.hasPrefix("2026-12-01T") == true)
        #expect(vm.filteredRequests.allSatisfy { $0.turnKey.conversationID == "sess-day-a" })

        // Switch between .today and .last24h even when both wrap the exact same 1-request prefix
        vm.selectPresetRange(.today)
        let todayTrend = vm.trendChartSeries(l10n: l10n)
        #expect(todayTrend.points.first?.id == "2026-12-10T00")
        vm.selectPresetRange(.last24h)
        let rollingTrend = vm.trendChartSeries(l10n: l10n)
        #expect(rollingTrend.points.first?.id != "2026-12-10T00")
    }

    @MainActor
    @Test("UsageDebouncedSearchMachine linearizes rapid query updates, drops stale generations, and cancels cleanly on clear")
    func usageDebouncedSearchLinearizationAndClearCancellation() async throws {
        let anchor = try makeLocalDate(year: 2026, month: 12, day: 10, hour: 15)
        let turns: [RawUsageTurn] = [
            RawUsageTurn(
                conversationID: "alpha-root-conv",
                stepIndex: 1,
                timestamp: anchor.addingTimeInterval(-300),
                rawModelID: "claude-opus-4-6",
                displayLabel: "Claude Opus 4.6",
                inputTokens: 4_000,
                outputTokens: 600,
                clientSurface: .antigravity
            ),
            RawUsageTurn(
                conversationID: "beta-root-conv",
                stepIndex: 2,
                timestamp: anchor.addingTimeInterval(-600),
                rawModelID: "gemini-2.5-pro",
                displayLabel: "Gemini 2.5 Pro",
                inputTokens: 4_000,
                outputTokens: 600,
                clientSurface: .antigravity
            )
        ]

        let vm = UsageViewModel(enableIO: false, overrideReferenceDate: anchor)
        vm.loadSyntheticTurnsForSmoke(turns, collectedAt: anchor)
        vm.selectPresetRange(.all)
        vm.selectActiveTab(.requests)
        #expect(vm.filteredRequests.count == 2)

        // Rapid burst: q1 -> q2; stale generation from q1 must never overwrite q2
        vm.updateRequestSearchQuery("alpha")
        let gen1 = try #require(vm.searchMachine.activeGeneration)
        try await Task.sleep(for: .milliseconds(25))
        vm.updateRequestSearchQuery("gemini")
        let gen2 = try #require(vm.searchMachine.activeGeneration)
        #expect(gen2 > gen1)

        // Manually inject stale debounceFired(gen1) directly into FSM to prove generation immunity
        var staleMachine = vm.searchMachine
        let staleEffects = staleMachine.transition(.debounceFired(generation: gen1))
        #expect(staleEffects == [.none])

        let appliedQ2 = await waitUntil(timeoutMs: 2_000) {
            vm.appliedSearchQuery == "gemini"
        }
        #expect(appliedQ2)
        #expect(vm.filteredRequests.count == 1)
        #expect(vm.filteredRequests.first?.turnKey.conversationID == "beta-root-conv")

        // Type q3 then immediately clear before 150ms fires -> must stay .idle with all rows restored
        vm.updateRequestSearchQuery("alpha")
        #expect(vm.isSearchPending == true)
        try await Task.sleep(for: .milliseconds(25))
        vm.clearRequestSearch()
        #expect(vm.searchMachine.phase == .idle)
        #expect(vm.appliedSearchQuery.isEmpty)
        #expect(vm.filteredRequests.count == 2)

        try await Task.sleep(for: .milliseconds(220))
        #expect(vm.searchMachine.phase == .idle)
        #expect(vm.appliedSearchQuery.isEmpty)
        #expect(vm.filteredRequests.count == 2)

        // Immediate submit bypasses 150ms debounce
        vm.submitRequestSearchImmediately("alpha-root-conv")
        #expect(vm.appliedSearchQuery == "alpha-root-conv")
        #expect(vm.filteredRequests.count == 1)
        #expect(vm.filteredRequests.first?.turnKey.conversationID == "alpha-root-conv")
    }

    @MainActor
    @Test("Multi-dimensional scope filters, mutual exclusions, C3 cross-window heatmap drill, resetAllFilters, and layered handleEscape")
    func usageMultiDimScopeMutexC3DrillAndEscapeLayering() async throws {
        let cal = Calendar.current
        let anchor = try makeLocalDate(year: 2026, month: 12, day: 25, hour: 14, calendar: cal)
        let oldDay = try makeLocalDate(year: 2026, month: 12, day: 2, hour: 10, calendar: cal)
        let todayDay = try makeLocalDate(year: 2026, month: 12, day: 25, hour: 13, calendar: cal)

        let turns: [RawUsageTurn] = [
            RawUsageTurn(
                conversationID: "old-hist-conv",
                stepIndex: 1,
                timestamp: oldDay,
                rawModelID: "claude-opus-4-6-high",
                displayLabel: "Claude Opus 4.6",
                inputTokens: 250_000,
                outputTokens: 2_000,
                thinkingTokens: 1_500,
                cacheReadTokens: 0,
                clientSurface: .antigravity
            ),
            RawUsageTurn(
                conversationID: "old-hist-conv",
                stepIndex: 2,
                timestamp: oldDay.addingTimeInterval(600),
                rawModelID: "gemini-2.5-pro",
                displayLabel: "Gemini 2.5 Pro",
                inputTokens: 2_000,
                outputTokens: 500,
                cacheReadTokens: 8_000,
                clientSurface: .antigravityCLI
            ),
            RawUsageTurn(
                conversationID: "today-conv",
                stepIndex: 1,
                timestamp: todayDay,
                rawModelID: "gemini-2.5-pro",
                displayLabel: "Gemini 2.5 Pro",
                inputTokens: 3_000,
                outputTokens: 500,
                cacheReadTokens: 9_000,
                clientSurface: .antigravityCLI
            )
        ]

        let vm = UsageViewModel(enableIO: false, overrideReferenceDate: anchor)
        vm.loadSyntheticTurnsForSmoke(turns, collectedAt: anchor)
        vm.selectPresetRange(.days7)
        vm.selectActiveTab(.overview)
        #expect(vm.snapshot.totalRequests == 1)

        // 1. Focus today bucket -> C6 focusedHeroMetrics keeps single-bucket scalar focus
        vm.toggleFocusedBucket("2026-12-25")
        #expect(vm.focusedBucketID == "2026-12-25")
        #expect(vm.focusedHeroMetrics.totalRequests == 1)

        // 2. C3 Scheme A cross-window calendar drill on 2026-12-02 (outside .days7)
        // Must clear focusedBucketID, atomically switch window to single day, switch tab to .requests, and survive reconcileSnapshot!
        vm.drillIntoHeatmapCell(.calendarDay(dayKey: "2026-12-02"))
        #expect(vm.focusedBucketID == nil)
        #expect(vm.timeWindowSelection == .custom(try #require(UsageCustomDateRange.singleDay("2026-12-02"))))
        #expect(vm.heatmapDrillFilter == .calendarDay(dayKey: "2026-12-02"))
        #expect(vm.activeTab == .requests)
        #expect(vm.filteredRequests.count == 2)

        vm.returnFromHeatmapDrill()
        #expect(vm.heatmapDrillState == .none)
        #expect(vm.activeTab == .overview)

        // 3. C3 Scheme A cross-window 7x12 weekdayHourPair drill while in .days7 (0 matches in active 7d window -> switches to .all!)
        vm.selectPresetRange(.days7)
        let oldWeekday = (cal.component(.weekday, from: oldDay) + 5) % 7
        let oldHourPair = (cal.component(.hour, from: oldDay) / 2) * 2
        vm.drillIntoHeatmapCell(.weekdayHourPair(weekday: oldWeekday, hourPairStart: oldHourPair))
        #expect(vm.timeWindowSelection == .preset(.all))
        #expect(vm.heatmapDrillFilter == .weekdayHourPair(weekday: oldWeekday, hourPairStart: oldHourPair))
        #expect(vm.filteredRequests.count == 2)

        // 4. Attribution 3-way mutex + Diagnostic combination
        vm.selectRequestAttributionFilter(.effortTier(.high))
        #expect(vm.requestAttributionFilter == .effortTier(.high))
        vm.selectRequestAttributionFilter(.clientSurface(.antigravity))
        #expect(vm.requestAttributionFilter == .clientSurface(.antigravity))
        vm.selectRequestDiagnosticFilter(.longContext)
        #expect(vm.filteredRequests.count == 1)
        #expect(vm.filteredRequests.first?.turnKey.conversationID == "old-hist-conv")

        let l10n = L10n(.en)
        let chips = vm.activeScopeChips(l10n: l10n)
        // Diagnostic filter is already surfaced by the inline segmented control and must not emit a redundant scope chip.
        #expect(chips.count == 2)

        // 5. Layered Escape: pops detail first, then peels one scope layer per Esc press
        let reqKey = try #require(vm.filteredRequests.first?.turnKey)
        vm.pushRequestDetail(reqKey)
        #expect(vm.detailRoute.isRoot == false)
        #expect(vm.handleEscape() == true)
        #expect(vm.detailRoute.isRoot == true)
        #expect(vm.hasActiveRequestFilters == true)
        #expect(vm.handleEscape() == true) // clears heatmapDrillState
        #expect(vm.heatmapDrillState == .none)
        #expect(vm.handleEscape() == true) // clears requestAttributionFilter
        #expect(vm.requestAttributionFilter == nil)
        #expect(vm.handleEscape() == true) // clears requestDiagnosticFilter
        #expect(vm.hasActiveRequestFilters == false)
        #expect(vm.activeScopeChips(l10n: l10n).isEmpty)
        #expect(vm.handleEscape() == false)

        // 6. resetAllFilters clears everything atomically
        vm.selectRequestDiagnosticFilter(.lowCache)
        vm.selectRequestModelFilter("claude-opus-4-6")
        vm.resetAllFilters()
        #expect(vm.hasActiveRequestFilters == false)
        #expect(vm.filteredRequests.count == 3)
    }

    @MainActor
    @Test("UsageCustomDateDraftMachine pessimistic validation blocks invalid/future dates and rolls back on cancel")
    func usageCustomDateDraftValidationAndRollback() throws {
        let anchor = try makeLocalDate(year: 2026, month: 12, day: 10, hour: 12)
        let vm = UsageViewModel(enableIO: false, overrideReferenceDate: anchor)
        vm.selectPresetRange(.days7)

        vm.openCustomDateDraft()
        #expect(vm.customDateDraftMachine.isOpen == true)

        // start > end rejected cleanly
        vm.updateCustomDateStart("2026-12-09")
        vm.updateCustomDateEnd("2026-12-05")
        #expect(vm.commitCustomDateDraft() == false)
        #expect(vm.timeWindowSelection == .preset(.days7))
        if case .editing(_, _, let validation) = vm.customDateDraft {
            #expect(validation == .invalidStartAfterEnd)
        } else {
            Issue.record("Expected editing draft with .invalidStartAfterEnd")
        }

        // end > today rejected cleanly
        vm.updateCustomDateStart("2026-12-05")
        vm.updateCustomDateEnd("2099-01-01")
        #expect(vm.commitCustomDateDraft() == false)
        #expect(vm.timeWindowSelection == .preset(.days7))
        if case .editing(_, _, let validation) = vm.customDateDraft {
            #expect(validation == .invalidFutureDate)
        } else {
            Issue.record("Expected editing draft with .invalidFutureDate")
        }

        // Cancel rolls back draft and closes without modifying active time window
        vm.cancelCustomDateDraft()
        #expect(vm.customDateDraftMachine.isOpen == false)
        #expect(vm.timeWindowSelection == .preset(.days7))

        // Quick range commits valid range atomically
        vm.openCustomDateDraft()
        let quickOK = vm.applyQuickCustomDateRange(startDay: "2026-12-01", endDay: "2026-12-03")
        #expect(quickOK == true)
        #expect(vm.customDateDraftMachine.isOpen == false)
        let expectedRange = try #require(UsageCustomDateRange(startDay: "2026-12-01", endDay: "2026-12-03"))
        #expect(vm.timeWindowSelection == .custom(expectedRange))
    }

    @MainActor
    @Test("UsageHitstopConfirmationMachine 900ms generation immunity prevents stale timer from clearing newer confirmation")
    func usageHitstop900msGenerationImmunity() async throws {
        let vm = UsageViewModel(enableIO: false, overrideReferenceDate: Date(timeIntervalSince1970: 1_796_200_000))

        vm.triggerCopyConfirmation(.copySessionID)
        let gen1 = try #require(vm.hitstopMachine.activeGeneration)
        #expect(vm.isCopyConfirmed(.copySessionID) == true)

        vm.triggerCopyConfirmation(.copyRequestJSON)
        let gen2 = try #require(vm.hitstopMachine.activeGeneration)
        #expect(gen2 > gen1)
        #expect(vm.isCopyConfirmed(.copySessionID) == false)
        #expect(vm.isCopyConfirmed(.copyRequestJSON) == true)

        // Deterministic generation immunity: stale gen1 timer firing MUST NOT clear newer gen2 confirmation
        var machineSnapshot = vm.hitstopMachine
        _ = machineSnapshot.transition(.timerFired(generation: gen1))
        #expect(machineSnapshot.isConfirmed(.copyRequestJSON) == true)
        #expect(machineSnapshot.activeGeneration == gen2)

        // Real 900ms timer must still settle gen2 cleanly back to .idle
        let settled = await waitUntil(timeoutMs: 2_500) {
            !vm.hitstopMachine.isConfirmed
        }
        #expect(settled)
        #expect(vm.isCopyConfirmed(.copyRequestJSON) == false)
    }

    @MainActor
    @Test("8-entry returnTab restoration and B9 Card 5 native speed/ttft passthrough vs fail-closed JSONL nil")
    func usageEntryReturnTabRestorationAndB9SpeedPassThrough() throws {
        let anchor = try makeLocalDate(year: 2026, month: 12, day: 10, hour: 16)
        let metadata: [String: UsageConversationMetadata] = [
            "root-b9": UsageConversationMetadata(
                conversationID: "root-b9",
                title: "B9 Timing Session",
                workspaceURI: "file:///workspace/Himalaya",
                parentConversationID: nil,
                nestingDepth: 0,
                clientSurface: .antigravity
            )
        ]
        let turns: [RawUsageTurn] = [
            RawUsageTurn(
                conversationID: "root-b9",
                stepIndex: 1,
                timestamp: anchor.addingTimeInterval(-120),
                rawModelID: "claude-opus-4-6",
                displayLabel: "Claude Opus 4.6",
                inputTokens: 5_000,
                outputTokens: 80,
                ttftMs: 420,
                streamingMs: 1_000,
                hasNativeTiming: true,
                source: .sqliteProtobuf,
                clientSurface: .antigravity
            ),
            RawUsageTurn(
                conversationID: "root-b9",
                stepIndex: 2,
                timestamp: anchor.addingTimeInterval(-60),
                rawModelID: "claude-opus-4-6",
                displayLabel: "Claude Opus 4.6",
                inputTokens: 6_000,
                outputTokens: 120,
                hasNativeTiming: false,
                source: .transcriptJSONL,
                clientSurface: .antigravityCLI
            )
        ]

        let vm = UsageViewModel(enableIO: false, overrideReferenceDate: anchor)
        vm.loadSyntheticTurnsForSmoke(turns, conversationMetadata: metadata, collectedAt: anchor)
        let l10n = L10n(.en)

        // Entry from .overview -> session detail -> pop restores .overview
        vm.selectActiveTab(.overview)
        vm.pushSessionDetail("root-b9")
        #expect(vm.detailRoute.returnTab == .overview)

        let detailSnap = try #require(vm.sessionDetailViewSnapshot(l10n: l10n))
        let nativeStep = try #require(detailSnap.topSteps.first(where: { $0.stepIndex == 1 }))
        let jsonlStep = try #require(detailSnap.topSteps.first(where: { $0.stepIndex == 2 }))
        #expect(nativeStep.primaryTokensPerSecond != nil)
        #expect(nativeStep.ttftMs == 420)
        #expect(nativeStep.primarySpeedText != "—")
        #expect(nativeStep.ttftText == UsageViewModel.formatExactSeconds(420))
        #expect(jsonlStep.primaryTokensPerSecond == nil)
        #expect(jsonlStep.ttftMs == nil)
        #expect(jsonlStep.primarySpeedText == "—")
        #expect(jsonlStep.ttftText == "—")

        vm.popDetail()
        #expect(vm.detailRoute.isRoot)
        #expect(vm.activeTab == .overview)

        // Entry via attribution drill -> .requests -> pushRequestDetail -> pop restores .requests
        vm.drillIntoAttributionRequests(.modelFamily("claude-opus-4-6"))
        #expect(vm.activeTab == .requests)
        let targetKey = try #require(vm.filteredRequests.first?.turnKey)
        vm.pushRequestDetail(targetKey)
        #expect(vm.detailRoute.returnTab == .requests)
        vm.popDetail()
        #expect(vm.activeTab == .requests)
    }

    @MainActor
    @Test("25,000-request concurrency stress test linearizes window switches, diagnostic filters, and attribution filters without stale state")
    func usage25kConcurrencyStressLinearization() async throws {
        let anchor = try makeLocalDate(year: 2026, month: 12, day: 20, hour: 18)
        let models = [
            "claude-opus-4-6-thinking",
            "claude-sonnet-4-6",
            "gemini-2.5-pro",
            "gpt-4.1"
        ]
        var turns: [RawUsageTurn] = []
        turns.reserveCapacity(25_000)
        for idx in 0..<25_000 {
            let secondsAgo = TimeInterval(idx % (14 * 86_400))
            let isLowCache = (idx % 5 == 0)
            turns.append(
                RawUsageTurn(
                    conversationID: "stress-conv-\(idx % 250)",
                    stepIndex: (idx / 250) + 1,
                    timestamp: anchor.addingTimeInterval(-secondsAgo),
                    rawModelID: models[idx % models.count],
                    displayLabel: nil,
                    inputTokens: isLowCache ? 4_000 : 1_000,
                    outputTokens: 300,
                    thinkingTokens: (idx % 3 == 0) ? 450 : nil,
                    cacheReadTokens: isLowCache ? 500 : 8_000,
                    clientSurface: .antigravity
                )
            )
        }

        let snapshotTurns = turns
        let vm = UsageViewModel(
            enableIO: true,
            collector: AntigravityUsageCollector(roots: [], cacheFileURL: nil),
            pricingService: ModelPricingService(cacheDirectory: nil),
            overrideReferenceDate: anchor,
            collectOverride: { _ in
                UsageCollectionResult(
                    turns: snapshotTurns,
                    scannedDatabases: 1,
                    scannedTranscripts: 0,
                    skippedBusyDatabases: 0,
                    cacheHits: 0,
                    collectedAt: anchor,
                    contentRevision: 99,
                    conversationMetadata: [:]
                )
            }
        )
        vm.selectActiveTab(.requests)
        vm.manualRescan()

        let initialReady = await waitUntil(timeoutMs: 8_000) {
            vm.snapshot.totalRequests > 0 && !vm.hasPendingAsyncWorkForSmoke && vm.requestQueryState == .synchronized
        }
        #expect(initialReady)

        // Rapid burst of concurrent window + diagnostic + attribution switches
        let customMid = try #require(UsageCustomDateRange(startDay: "2026-12-10", endDay: "2026-12-12"))
        vm.selectTimeWindow(.preset(.last24h))
        vm.selectRequestDiagnosticFilter(.longContext)
        vm.selectTimeWindow(.custom(customMid))
        vm.selectRequestAttributionFilter(.modelFamily("claude-opus-4-6"))
        vm.selectTimeWindow(.preset(.all))
        vm.selectRequestDiagnosticFilter(.lowCache)
        vm.selectRequestAttributionFilter(nil)

        let settled = await waitUntil(timeoutMs: 8_000) {
            !vm.hasPendingAsyncWorkForSmoke
                && vm.requestQueryState == .synchronized
                && vm.snapshot.totalRequests == 25_000
        }
        #expect(settled)
        #expect(vm.timeWindowSelection == .preset(.all))
        #expect(vm.requestDiagnosticFilter == .lowCache)
        #expect(vm.requestAttributionFilter == nil)
        #expect(vm.filteredRequests.count == 5_000)
        #expect(vm.filteredRequests.allSatisfy { UsageDiagnosticThresholds.isLowCache(cacheHitRate: $0.cacheHitRate) })
    }

    @Test("ManagedLaunchSessionStore & ManagedProcessInspector prove anti-PID-reuse, KERN_PROCARGS2 parsing, and fail-closed legacy fallback")
    func verifyManagedSessionStoreAndInspectorContracts() async throws {
        // 1. KERN_PROCARGS2 buffer decoding & fail-closed guards
        var buf = Data()
        var argc: Int32 = 3
        withUnsafeBytes(of: &argc) { buf.append(contentsOf: $0) }
        buf.append(contentsOf: "/Applications/MockTarget.app/Contents/MacOS/Antigravity\0\0\0".utf8)
        buf.append(contentsOf: "/Applications/MockTarget.app/Contents/MacOS/Antigravity\0".utf8)
        buf.append(contentsOf: "--proxy-server=socks5://127.0.0.1:2081\0".utf8)
        buf.append(contentsOf: "--host-resolver-rules=MAP * ~NOTFOUND,EXCLUDE localhost\0".utf8)
        buf.append(contentsOf: "HOME=/var/empty\0".utf8)

        let parsed = try #require(ManagedProcessInspector.parseKernProcArgs2(buf))
        #expect(parsed.count == 3)
        #expect(ManagedProcessInspector.isHimalayaManagedAppArgv(parsed))
        #expect(ManagedProcessInspector.parseKernProcArgs2(Data()) == nil)
        #expect(!ManagedProcessInspector.isHimalayaManagedAppArgv(["/Applications/MockTarget.app/Contents/MacOS/Antigravity"]))
        #expect(!ManagedProcessInspector.isHimalayaManagedAppArgv(["--proxy-server=socks5://127.0.0.1:2081"]))
        #expect(!ManagedProcessInspector.isHimalayaManagedAppArgv(["--host-resolver-rules=MAP * ~NOTFOUND"]))

        // 2. Anti-PID-reuse verification (exact PID + UID + kernel startTimestamp + executablePath)
        let tsOriginal = ProcessStartTimestamp(tvSec: 1_796_600_000, tvUsec: 123_456)
        let tsReused = ProcessStartTimestamp(tvSec: 1_796_600_999, tvUsec: 654_321)
        let mockExec = "/tmp/MockTarget.app/Contents/MacOS/Antigravity"
        let record = ManagedLaunchSessionRecord(
            target: .app,
            pid: 42420,
            startTimestamp: tsOriginal,
            ignitedAt: tsOriginal.asDate,
            executablePath: mockExec,
            bundleIdentifier: "dev.himalaya.mock.antigravity"
        )

        let matchingInspector = ManagedProcessInspector(
            inspectIdentity: { pid in
                guard pid == 42420 else { return nil }
                return ProcessIdentitySnapshot(pid: 42420, uid: 501, startTimestamp: tsOriginal, executablePath: mockExec)
            },
            readArguments: { _ in nil },
            runningAppsProvider: { [] },
            currentUIDProvider: { 501 }
        )
        #expect(matchingInspector.verifyPersistedRecord(record))

        let reusedPIDInspector = ManagedProcessInspector(
            inspectIdentity: { _ in
                ProcessIdentitySnapshot(pid: 42420, uid: 501, startTimestamp: tsReused, executablePath: mockExec)
            },
            readArguments: { _ in nil },
            runningAppsProvider: { [] },
            currentUIDProvider: { 501 }
        )
        #expect(!reusedPIDInspector.verifyPersistedRecord(record))

        let wrongUIDInspector = ManagedProcessInspector(
            inspectIdentity: { _ in
                ProcessIdentitySnapshot(pid: 42420, uid: 502, startTimestamp: tsOriginal, executablePath: mockExec)
            },
            readArguments: { _ in nil },
            runningAppsProvider: { [] },
            currentUIDProvider: { 501 }
        )
        #expect(!wrongUIDInspector.verifyPersistedRecord(record))

        // 3. Atomic 0600 store round-trip & empty-ledger cleanup in isolated temp directory
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("himalaya-session-store-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }
        let store = ManagedLaunchSessionStore(paths: AppSupportPaths(rootURL: tempRoot))

        store.saveAsync(ManagedLaunchSessionLedger(app: record))
        await store.flush()
        let loaded = store.loadSync()
        #expect(loaded.app == record)

        store.saveAsync(ManagedLaunchSessionLedger())
        await store.flush()
        #expect(!FileManager.default.fileExists(atPath: store.fileURL.path))
    }

    @Test("AntigravityViewModel persists launched PID, reattaches across restart, monitors external exit, and enforces fail-closed upgrade fallback")
    @MainActor
    func verifyAntigravityRestartReattachAndExternalExit() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("himalaya-reattach-vm-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }
        let paths = AppSupportPaths(rootURL: tempRoot)
        let store = ManagedLaunchSessionStore(paths: paths)
        struct InstantPassDiagnostics: NetworkDiagnosticsProbing, Sendable {
            func runDiagnostics(
                context: NetworkDiagnosticsContext,
                onProbeStarted: @escaping @Sendable (DiagnosticProbeID) async -> Void,
                onProbeCompleted: @escaping @Sendable (DiagnosticProbeResult) async -> Void
            ) async throws -> NetworkDiagnosticsRunOutput {
                var rows: [DiagnosticProbeResult] = []
                for probe in DiagnosticProbeID.allCases {
                    await onProbeStarted(probe)
                    let row = DiagnosticProbeResult(
                        probe: probe,
                        severity: .pass,
                        summary: "ok",
                        targetReadiness: probe == .singleInstance
                            ? DiagnosticTargetReadiness(app: .pass, cli: .pass)
                            : nil
                    )
                    rows.append(row)
                    await onProbeCompleted(row)
                }
                return NetworkDiagnosticsRunOutput(rows: rows, endpointSummary: "127.0.0.1:2081", elapsedMs: 10)
            }
        }

        let mockApp = DiscoveredApp(
            name: "MockTarget",
            path: tempRoot.appendingPathComponent("MockTarget.app", isDirectory: true).path,
            bundleIdentifier: "dev.himalaya.mock.antigravity",
            version: "1.0"
        )
        let mockExecPath = mockApp.url.appendingPathComponent("Contents/MacOS/Antigravity").standardizedFileURL.path
        let ts = ProcessStartTimestamp(tvSec: 1_796_610_000, tvUsec: 55_000)
        let aliveBox = OSAllocatedUnfairLock(initialState: true)

        let inspector = ManagedProcessInspector(
            inspectIdentity: { pid in
                guard pid == 43210, aliveBox.withLock({ $0 }) else { return nil }
                return ProcessIdentitySnapshot(pid: 43210, uid: 501, startTimestamp: ts, executablePath: mockExecPath)
            },
            readArguments: { _ in nil },
            runningAppsProvider: { [] },
            currentUIDProvider: { 501 }
        )

        // Phase 1: Launch in session #1 and verify managed-sessions.json is persisted
        let hub1 = ProxyHubViewModel(paths: paths, enableIO: false, autoStartTasks: false)
        let vm1 = AntigravityViewModel(
            proxyHub: hub1,
            paths: paths,
            conflictDetector: OriginalAppConflictDetector(
                singletonLockURL: tempRoot.appendingPathComponent("SingletonLock"),
                runningAppsProvider: { [] },
                isPIDAlive: { _ in false }
            ),
            diagnosticsService: InstantPassDiagnostics(),
            enableIO: false,
            overrideDiscoveredApps: [mockApp],
            autoStartTasks: false,
            appLauncher: { _, _ in 43210 },
            managedSessionStore: store,
            managedProcessInspector: inspector,
            appMonitorPollInterval: .milliseconds(25)
        )
        vm1.requestLaunch(target: .app, l10n: L10n(.en))
        let launched = await waitUntil(timeoutMs: 2_000) { vm1.appLifecycle.managedPID == 43210 }
        #expect(launched)
        await store.flush()
        #expect(store.loadSync().app?.pid == 43210)

        // Phase 2: Simulate Himalaya upgrade/restart (new VM instance, same AppSupportPaths)
        let hub2 = ProxyHubViewModel(paths: paths, enableIO: false, autoStartTasks: false)
        let vm2 = AntigravityViewModel(
            proxyHub: hub2,
            paths: paths,
            conflictDetector: OriginalAppConflictDetector(
                singletonLockURL: tempRoot.appendingPathComponent("SingletonLock"),
                runningAppsProvider: { [] },
                isPIDAlive: { _ in false }
            ),
            diagnosticsService: InstantPassDiagnostics(),
            enableIO: false,
            overrideDiscoveredApps: [mockApp],
            autoStartTasks: false,
            managedSessionStore: store,
            managedProcessInspector: inspector,
            appMonitorPollInterval: .milliseconds(25)
        )
        #expect(vm2.appLifecycle.isIdle)
        await vm2.restoreManagedSessionsIfAlive()
        #expect(vm2.appLifecycle.isRunning)
        #expect(vm2.appLifecycle.managedPID == 43210)
        if case .running(let runningPID) = vm2.processState {
            #expect(runningPID == 43210)
        } else {
            Issue.record("Expected vm2.processState == .running(pid: 43210)")
        }

        // Phase 3: Simulate external quit of Antigravity -> app monitor transitions back to .idle and clears ledger
        aliveBox.withLock { $0 = false }
        let exited = await waitUntil(timeoutMs: 2_000) { vm2.appLifecycle.isIdle }
        #expect(exited)
        await store.flush()
        #expect(store.loadSync().app == nil)

        // Phase 4: First-hop upgrade fallback (no ledger yet) adopts ONLY Himalaya-proxied argv, rejects unproxied user app
        let unproxiedInspector = ManagedProcessInspector(
            inspectIdentity: { pid in
                guard pid == 55001 else { return nil }
                return ProcessIdentitySnapshot(pid: 55001, uid: 501, startTimestamp: ts, executablePath: mockExecPath)
            },
            readArguments: { _ in [mockExecPath] },
            runningAppsProvider: {
                [RunningAppSnapshot(pid: 55001, bundleIdentifier: mockApp.bundleIdentifier, bundleURL: mockApp.url, executableURL: URL(fileURLWithPath: mockExecPath))]
            },
            currentUIDProvider: { 501 }
        )
        let vmUnproxied = AntigravityViewModel(
            proxyHub: hub2,
            paths: paths,
            conflictDetector: OriginalAppConflictDetector(
                singletonLockURL: tempRoot.appendingPathComponent("SingletonLock"),
                runningAppsProvider: { [] },
                isPIDAlive: { _ in false }
            ),
            diagnosticsService: InstantPassDiagnostics(),
            enableIO: false,
            overrideDiscoveredApps: [mockApp],
            autoStartTasks: false,
            managedSessionStore: store,
            managedProcessInspector: unproxiedInspector
        )
        await vmUnproxied.restoreManagedSessionsIfAlive()
        #expect(vmUnproxied.appLifecycle.isIdle)

        let proxiedInspector = ManagedProcessInspector(
            inspectIdentity: { pid in
                guard pid == 55002 else { return nil }
                return ProcessIdentitySnapshot(pid: 55002, uid: 501, startTimestamp: ts, executablePath: mockExecPath)
            },
            readArguments: { _ in
                [mockExecPath, "--proxy-server=socks5://127.0.0.1:2081", "--host-resolver-rules=MAP * ~NOTFOUND,EXCLUDE localhost"]
            },
            runningAppsProvider: {
                [RunningAppSnapshot(pid: 55002, bundleIdentifier: mockApp.bundleIdentifier, bundleURL: mockApp.url, executableURL: URL(fileURLWithPath: mockExecPath))]
            },
            currentUIDProvider: { 501 }
        )
        let vmLegacyUpgrade = AntigravityViewModel(
            proxyHub: hub2,
            paths: paths,
            conflictDetector: OriginalAppConflictDetector(
                singletonLockURL: tempRoot.appendingPathComponent("SingletonLock"),
                runningAppsProvider: { [] },
                isPIDAlive: { _ in false }
            ),
            diagnosticsService: InstantPassDiagnostics(),
            enableIO: false,
            overrideDiscoveredApps: [mockApp],
            autoStartTasks: false,
            managedSessionStore: store,
            managedProcessInspector: proxiedInspector
        )
        await vmLegacyUpgrade.restoreManagedSessionsIfAlive()
        #expect(vmLegacyUpgrade.appLifecycle.isRunning)
        #expect(vmLegacyUpgrade.appLifecycle.managedPID == 55002)
        await store.flush()
        #expect(store.loadSync().app?.pid == 55002)
        vmLegacyUpgrade.handleApplicationWillTerminate()
    }

    @Test("UsageSessionActorChipPartition caps inline subagent chips to Top 4, promotes active overflow selection, and UsageCustomDateCalendarHelper validates calendar dates")
    func verifyUsageChipPartitionAndCalendarHelper() throws {
        func makeChip(_ id: String, actorID: String?, selected: Bool = false) -> UsageSessionActorChipSnapshot {
            UsageSessionActorChipSnapshot(id: id, label: id, actorID: actorID, costText: "$1.00", isSelected: selected)
        }

        // <= 6 chips (All + Main + 4 subagents) -> no overflow
        let six = [
            makeChip("all", actorID: nil, selected: true),
            makeChip("main", actorID: "main"),
            makeChip("s1", actorID: "s1"),
            makeChip("s2", actorID: "s2"),
            makeChip("s3", actorID: "s3"),
            makeChip("s4", actorID: "s4")
        ]
        let pSix = UsageSessionActorChipPartition.partition(six)
        #expect(pSix.visible.count == 6)
        #expect(pSix.overflow.isEmpty)

        // 10 chips with overflow selection (s7) -> s7 promoted into visible slot 6, s4 moved to overflow head
        let ten = [
            makeChip("all", actorID: nil),
            makeChip("main", actorID: "main"),
            makeChip("s1", actorID: "s1"),
            makeChip("s2", actorID: "s2"),
            makeChip("s3", actorID: "s3"),
            makeChip("s4", actorID: "s4"),
            makeChip("s5", actorID: "s5"),
            makeChip("s6", actorID: "s6"),
            makeChip("s7", actorID: "s7", selected: true),
            makeChip("s8", actorID: "s8")
        ]
        let pTen = UsageSessionActorChipPartition.partition(ten)
        #expect(pTen.visible.map(\.id) == ["all", "main", "s1", "s2", "s3", "s7"])
        #expect(pTen.overflow.map(\.id) == ["s4", "s5", "s6", "s8"])

        // Calendar date parser round-trip & fail-closed invalid dates
        let valid = try #require(UsageCustomDateCalendarHelper.parseDay("2026-12-06"))
        #expect(UsageCustomDateCalendarHelper.formatDay(valid) == "2026-12-06")
        #expect(UsageCustomDateCalendarHelper.parseDay("2026-02-30") == nil)
        #expect(UsageCustomDateCalendarHelper.parseDay("not-a-date") == nil)

        // Full-width bespoke range calendar grid: fixed 6×7 layout, range band, future-day lock, inclusive span
        let start = try #require(UsageCustomDateCalendarHelper.parseDay("2026-11-02"))
        let end = try #require(UsageCustomDateCalendarHelper.parseDay("2026-12-01"))
        let today = try #require(UsageCustomDateCalendarHelper.parseDay("2026-12-07"))
        #expect(UsageCustomDateCalendarHelper.inclusiveDayCount(from: start, to: end) == 30)
        #expect(UsageCustomDateCalendarHelper.inclusiveDayCount(from: end, to: start) == nil)

        let novMonth = UsageCalendarMonth(year: 2026, month: 11)
        let decMonth = UsageCustomDateCalendarHelper.shiftMonth(novMonth, by: 1)
        #expect(decMonth == UsageCalendarMonth(year: 2026, month: 12))
        #expect(novMonth < decMonth)

        let novWeeks = UsageCustomDateCalendarHelper.buildMonthGrid(
            month: novMonth,
            startDay: start,
            endDay: end,
            today: today
        )
        #expect(novWeeks.count == 6)
        #expect(novWeeks.allSatisfy { $0.cells.count == 7 })
        let allNovCells = novWeeks.flatMap(\.cells)
        let startCell = try #require(allNovCells.first { $0.id == "2026-11-02" })
        let midCell = try #require(allNovCells.first { $0.id == "2026-11-15" })
        let endCell = try #require(allNovCells.first { $0.id == "2026-12-01" })
        let todayCell = try #require(allNovCells.first { $0.id == "2026-12-07" })
        let futureCell = try #require(allNovCells.first { $0.id == "2026-12-08" })
        #expect(startCell.isStart && startCell.hasTrailingRangeBand && !startCell.isBetweenRange)
        #expect(midCell.isBetweenRange && !midCell.isStart && !midCell.isEnd)
        #expect(endCell.isEnd && endCell.hasLeadingRangeBand && !endCell.isInDisplayedMonth)
        #expect(todayCell.isToday && !todayCell.isFuture)
        #expect(futureCell.isFuture)

        let zh = L10n(.zhHans)
        let en = L10n(.en)
        #expect(zh.usageCustomDateMonthYear(year: 2026, month: 11) == "2026 年 11 月")
        #expect(en.usageCustomDateMonthYear(year: 2026, month: 11) == "Nov 2026")
        #expect(zh.usageCustomDateWeekdayHeaders.count == 7)
        #expect(en.usageCustomDateWeekdayHeaders.count == 7)
        #expect(zh.usageCustomDateSpanDays(30) == "30 天")
        #expect(en.usageCustomDateSpanDays(1) == "1 day")
    }

    @Test("ReleaseNotesFeedMachine, ReleaseNoteSectionParser, GitHubReleaseUpdater.parseReleaseNotesList, and AppUpdateViewModel release notes feed preserve liveness, linearizability, and offline fallback")
    @MainActor
    func verifyReleaseNotesFeatureEndToEnd() async throws {
        // 1. Markdown highlight parser strips boilerplate checksum / quarantine / tables while keeping real highlights
        let sampleNotes = """
        ## Himalaya v0.11.1

        ### 更新内容 / What's New

        ### 新增 / Added
        - **应用内发布日志**：在设置页直接查看版本历史。
        - 原生图形化月历选择器。

        ---

        | Item | Value |
        | --- | --- |
        | **Release Tag** | `v0.11.1` |

        ### SHA-256 校验 / Checksum Verification
        ```text
        deadbeef  Himalaya.dmg
        ```

        ### 安装与 macOS 隔离放行步骤（简体中文）
        1. `xattr -dr com.apple.quarantine /Applications/Himalaya.app`
        """
        let lines = ReleaseNoteSectionParser.extractDisplayLines(from: sampleNotes)
        #expect(lines.count == 3)
        #expect(lines[0].kind == .sectionHeading && lines[0].text == "新增 / Added")
        #expect(lines[1].kind == .bullet && lines[1].text.contains("应用内发布日志"))
        #expect(lines[2].kind == .bullet && lines[2].text.contains("原生图形化月历选择器"))

        // 2. GitHub /releases list parser skips drafts & untrusted URLs and sorts SemVer descending
        let json = """
        [
          {
            "tag_name": "v0.11.0",
            "name": "Himalaya v0.11.0",
            "body": "- Usage Atelier redesign",
            "html_url": "https://github.com/admax12959/Himalaya/releases/tag/v0.11.0",
            "published_at": "2026-12-06T20:00:00Z",
            "draft": false,
            "prerelease": false,
            "assets": []
          },
          {
            "tag_name": "v0.12.0-draft",
            "name": "Draft",
            "body": "should be skipped",
            "html_url": "https://github.com/admax12959/Himalaya/releases/tag/v0.12.0-draft",
            "draft": true,
            "prerelease": false,
            "assets": []
          },
          {
            "tag_name": "v9.9.9",
            "name": "Untrusted",
            "body": "evil",
            "html_url": "https://evil.example.com/releases/v9.9.9",
            "draft": false,
            "prerelease": false,
            "assets": []
          },
          {
            "tag_name": "v0.11.1",
            "name": "Himalaya v0.11.1",
            "body": "- In-app release notes",
            "html_url": "https://github.com/admax12959/Himalaya/releases/tag/v0.11.1",
            "published_at": "2026-12-07T03:00:00Z",
            "draft": false,
            "prerelease": false,
            "assets": []
          }
        ]
        """
        let parsed = try GitHubReleaseUpdater.parseReleaseNotesList(from: Data(json.utf8))
        #expect(parsed.map(\.tagName) == ["v0.11.1", "v0.11.0"])
        #expect(parsed[0].publishedDayLabel == "2026-12-07")

        // 3. ReleaseNotesFeedMachine linearizability (drops stale generations) & cancel liveness
        var feedFSM = ReleaseNotesFeedMachine()
        #expect(feedFSM.transition(.requestLoad) == .fetch(generation: 1))
        #expect(feedFSM.transition(.requestLoad) == .fetch(generation: 2))
        // Stale gen 1 ignored
        _ = feedFSM.transition(.loadSucceeded(generation: 1, entries: [parsed[1]], fetchedAt: Date()))
        #expect(feedFSM.state.isLoading)
        // Fresh gen 2 accepted
        let now = Date()
        _ = feedFSM.transition(.loadSucceeded(generation: 2, entries: parsed, fetchedAt: now))
        #expect(feedFSM.state.entries.map(\.tagName) == ["v0.11.1", "v0.11.0"])
        // Next load cancelled -> cleanly restores last-known-good entries
        #expect(feedFSM.transition(.requestLoad) == .fetch(generation: 3))
        #expect(feedFSM.transition(.cancel(fallbackEntries: parsed, fetchedAt: now)) == .cancelFetch)
        #expect(feedFSM.state.entries.map(\.tagName) == ["v0.11.1", "v0.11.0"])

        // 4. AppUpdateViewModel load -> offline failure preserves last-known-good entries
        let shouldFail = OSAllocatedUnfairLock(initialState: false)
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("himalaya-release-notes-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let updateVM = AppUpdateViewModel(
            paths: AppSupportPaths(rootURL: tempRoot),
            enableIO: false,
            overrideVersion: "0.11.1",
            releaseNotesFetcher: { _, _ in
                if shouldFail.withLock({ $0 }) {
                    throw GitHubReleaseUpdaterError.networkFailed("offline")
                }
                return parsed
            }
        )
        updateVM.loadReleaseNotes(force: true)
        let loadedOK = await waitUntil(timeoutMs: 2_000) {
            !updateVM.releaseNotesMachine.state.isLoading && updateVM.displayedReleaseNotes.count == 2
        }
        #expect(loadedOK)
        #expect(updateVM.displayedReleaseNotes.map(\.tagName) == ["v0.11.1", "v0.11.0"])

        shouldFail.withLock { $0 = true }
        updateVM.loadReleaseNotes(force: true)
        let failedWithFallback = await waitUntil(timeoutMs: 2_000) {
            !updateVM.releaseNotesMachine.state.isLoading && updateVM.releaseNotesMachine.state.errorMessage != nil
        }
        #expect(failedWithFallback)
        #expect(updateVM.displayedReleaseNotes.map(\.tagName) == ["v0.11.1", "v0.11.0"])
    }

    // MARK: - 11. AppUpdateViewModel Release Channels, Bundle Version Resolution & Pessimistic Switching

    @Test("AppUpdateViewModel resolves HimalayaReleaseVersion prerelease metadata and computes isRunningPrereleaseOnStricterChannel")
    @MainActor
    func appUpdateResolvesBundleVersionAndStricterChannelState() throws {
        let tempDir = try makeIsolatedTempDirectory(prefix: "himalaya-update-bundle-version")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let paths = AppSupportPaths(rootURL: tempDir)

        let nightlyInfo: [String: Any] = [
            "CFBundleShortVersionString": "0.13.0",
            "HimalayaReleaseVersion": "v0.13.0-nightly.20261208.1",
            "CFBundleVersion": "130"
        ]
        let nightlyVM = AppUpdateViewModel(
            paths: paths,
            enableIO: false,
            infoDictionary: nightlyInfo
        )
        #expect(nightlyVM.currentVersion == "0.13.0-nightly.20261208.1")
        #expect(nightlyVM.currentReleaseStage == .nightly)
        #expect(nightlyVM.currentBuild == "130")
        #expect(nightlyVM.updateChannel == .stable)
        #expect(nightlyVM.isRunningPrereleaseOnStricterChannel, "Nightly build on default .stable channel must report stricter channel")

        let betaChannelStore = AppUpdateChannelStore(paths: paths)
        let betaPaths = try makeIsolatedTempDirectory(prefix: "himalaya-update-beta-version")
        defer { try? FileManager.default.removeItem(at: betaPaths) }
        let betaSupportPaths = AppSupportPaths(rootURL: betaPaths)
        try AtomicFileStore.writeJSON(
            PersistedUpdateChannelPreference(channel: .beta),
            to: betaSupportPaths.updateChannelPreferenceURL,
            permissions: 0o600
        )
        _ = betaChannelStore
        let betaService = AppUpdateService(paths: betaSupportPaths)
        let betaVM = AppUpdateViewModel(
            paths: betaSupportPaths,
            enableIO: false,
            service: betaService,
            infoDictionary: [
                "CFBundleShortVersionString": "0.13.0",
                "HimalayaReleaseVersion": "0.13.0-beta.2",
                "CFBundleVersion": "131"
            ]
        )
        #expect(betaVM.currentVersion == "0.13.0-beta.2")
        #expect(betaVM.currentReleaseStage == .beta)
        #expect(betaVM.updateChannel == .beta)
        #expect(!betaVM.isRunningPrereleaseOnStricterChannel, "Beta build on .beta channel is covered")

        let stableVM = AppUpdateViewModel(
            paths: paths,
            enableIO: false,
            infoDictionary: [
                "CFBundleShortVersionString": "0.13.0",
                "CFBundleVersion": "132"
            ]
        )
        #expect(stableVM.currentVersion == "0.13.0")
        #expect(stableVM.currentReleaseStage == .stable)
        #expect(!stableVM.isRunningPrereleaseOnStricterChannel, "Stable build never triggers stricter-channel warning")
    }

    @Test("AppUpdateViewModel selectUpdateChannel switches pessimistically, purges ineligible staged bundle, triggers re-check, and rolls back on disk failure")
    @MainActor
    func appUpdatePessimisticChannelSwitchPurgeAndRollback() async throws {
        let tempDir = try makeIsolatedTempDirectory(prefix: "himalaya-update-channel-switch")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let paths = AppSupportPaths(rootURL: tempDir)

        // Isolate currentBundleURL to a writable MockTarget.app
        let currentAppURL = tempDir.appendingPathComponent("MockTarget.app", isDirectory: true)
        try FileManager.default.createDirectory(
            at: currentAppURL.appendingPathComponent("Contents/MacOS", isDirectory: true),
            withIntermediateDirectories: true
        )

        // Persist initial .nightly channel preference and a verified staged nightly bundle
        try AtomicFileStore.writeJSON(
            PersistedUpdateChannelPreference(channel: .nightly),
            to: paths.updateChannelPreferenceURL,
            permissions: 0o600
        )
        let stagedAppURL = paths.updateStagingDirectoryURL.appendingPathComponent("Himalaya.app", isDirectory: true)
        let stagedMacOSDir = stagedAppURL.appendingPathComponent("Contents/MacOS", isDirectory: true)
        try FileManager.default.createDirectory(at: stagedMacOSDir, withIntermediateDirectories: true)
        let stagedInfoPlistURL = stagedAppURL.appendingPathComponent("Contents/Info.plist")
        try AtomicFileStore.writeAtomically(
            Data("<plist><dict><key>CFBundleShortVersionString</key><string>0.14.0</string></dict></plist>".utf8),
            to: stagedInfoPlistURL,
            permissions: 0o644
        )
        let stagedBinaryURL = stagedMacOSDir.appendingPathComponent("Himalaya")
        let binaryData = Data("mock-nightly-binary".utf8)
        try AtomicFileStore.writeAtomically(binaryData, to: stagedBinaryURL, permissions: 0o755)
        let criticalHashes = try GitHubReleaseUpdater.computeBundleIntegrityManifest(at: stagedAppURL)

        let nightlyRelease = GitHubReleaseInfo(
            tagName: "v0.14.0-nightly.1",
            version: AppSemanticVersion(major: 0, minor: 14, patch: 0, prerelease: "nightly.1"),
            title: "Himalaya v0.14.0-nightly.1",
            notes: "Nightly build",
            htmlURL: URL(string: "https://github.com/admax12959/Himalaya/releases/tag/v0.14.0-nightly.1")!,
            dmgAsset: GitHubReleaseAsset(
                name: "Himalaya-0.14.0-nightly.1-arm64.dmg",
                downloadURL: URL(string: "https://github.com/admax12959/Himalaya/releases/download/v0.14.0-nightly.1/Himalaya-0.14.0-nightly.1-arm64.dmg")!,
                size: 1024
            ),
            isPrerelease: true
        )
        let stagedManifest = StagedUpdateManifest(
            release: nightlyRelease,
            dmgSHA256: String(repeating: "a", count: 64),
            stagedAppRelativePath: "Himalaya.app",
            criticalFileHashes: criticalHashes
        )
        try AtomicFileStore.writeJSON(stagedManifest, to: paths.updateStagedManifestURL, permissions: 0o600)

        let requestedPathsLock = OSAllocatedUnfairLock<[String]>(initialState: [])
        let stableReleaseJSON = """
        {
          "tag_name": "v0.13.5",
          "name": "Himalaya v0.13.5",
          "body": "- Stable hotfix",
          "html_url": "https://github.com/admax12959/Himalaya/releases/tag/v0.13.5",
          "published_at": "2026-12-07T00:00:00Z",
          "draft": false,
          "prerelease": false,
          "assets": [
            {
              "name": "Himalaya-0.13.5-arm64.dmg",
              "browser_download_url": "https://github.com/admax12959/Himalaya/releases/download/v0.13.5/Himalaya-0.13.5-arm64.dmg",
              "size": 2048
            },
            {
              "name": "Himalaya-0.13.5-x86_64.dmg",
              "browser_download_url": "https://github.com/admax12959/Himalaya/releases/download/v0.13.5/Himalaya-0.13.5-x86_64.dmg",
              "size": 2048
            }
          ]
        }
        """

        let service = AppUpdateService(
            paths: paths,
            checkTransport: { request, _, _ in
                requestedPathsLock.withLock { $0.append(request.url?.path ?? "") }
                return HTTPByteResponse(statusCode: 200, etag: "\"stable-etag\"", data: Data(stableReleaseJSON.utf8))
            }
        )
        let prefs = AppPreferencesController(
            paths: paths,
            enableDiskPersistence: false,
            overridePreferences: AppPreferences(
                autoCheckForUpdates: false,
                autoDownloadUpdates: false,
                updateProxyPolicy: .systemDirect
            )
        )
        let vm = AppUpdateViewModel(
            preferencesController: prefs,
            paths: paths,
            enableIO: true,
            service: service,
            currentBundleURL: currentAppURL,
            infoDictionary: [
                "CFBundleShortVersionString": "0.13.0",
                "HimalayaReleaseVersion": "0.13.0-nightly.1",
                "CFBundleVersion": "130"
            ]
        )
        #expect(vm.updateChannel == .nightly)
        #expect(!vm.isRunningPrereleaseOnStricterChannel)

        // Hydrate staged nightly update
        vm.handleAppBootstrapFinished()
        let hydratedOK = await waitUntil(timeoutMs: 3_000) {
            vm.isStagedReady && vm.stagedManifest?.release.tagName == "v0.14.0-nightly.1"
        }
        #expect(hydratedOK, "Cold start on .nightly must hydrate staged nightly bundle")

        // 1. Switch from .nightly -> .stable: must invalidate staged nightly bundle and immediately re-check .stable
        vm.selectUpdateChannel(.stable)
        let switchedToStable = await waitUntil(timeoutMs: 3_000) {
            !vm.isSwitchingChannel
                && vm.updateChannel == .stable
                && !vm.isChecking
                && vm.availableRelease?.tagName == "v0.13.5"
        }
        #expect(switchedToStable, "Switching from .nightly to .stable must persist channel and check stable release")
        #expect(vm.stagedManifest == nil, "Ineligible nightly staged manifest must be cleared on switch to .stable")
        #expect(vm.stagedAppURL == nil, "Ineligible nightly stagedAppURL must be cleared on switch to .stable")
        #expect(!vm.machine.baseline.isStagedReady, "FSM must exit .stagedReady via .invalidateStaged")
        #expect(vm.isRunningPrereleaseOnStricterChannel, "Running 0.13.0-nightly.1 after switching to .stable must expose stricter-channel notice")
        #expect(requestedPathsLock.withLock { $0.contains { $0.hasSuffix("/releases/latest") } })
        #expect(service.channelStore.currentChannel == .stable)

        // 2. Pessimistic failure rollback: obstruct channel-preference.json with a directory so disk write fails
        let requestsBeforeFailure = requestedPathsLock.withLock { $0.count }
        try FileManager.default.removeItem(at: paths.updateChannelPreferenceURL)
        try FileManager.default.createDirectory(at: paths.updateChannelPreferenceURL, withIntermediateDirectories: true)

        vm.selectUpdateChannel(.nightly)
        let settledRollback = await waitUntil(timeoutMs: 3_000) {
            !vm.isSwitchingChannel && vm.errorMessage != nil
        }
        #expect(settledRollback, "Failed channel write must finish switching and publish error")
        #expect(vm.updateChannel == .stable, "Failed disk write must keep updateChannel rolled back to .stable")
        #expect(service.channelStore.currentChannel == .stable, "ChannelStore must stay at .stable on disk error")
        #expect(requestedPathsLock.withLock { $0.count } == requestsBeforeFailure, "Failed channel switch must NOT trigger an update check")
    }
}
