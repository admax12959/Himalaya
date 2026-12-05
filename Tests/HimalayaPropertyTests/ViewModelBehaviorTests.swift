import Darwin
import Foundation
import os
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
        for i in 0..<15 {
            center.info(category: .proxy, source: "ThrottleTest", "Burst event #\(i)")
        }

        // Immediately after burst (well under 100ms), throttled snapshot should not yet reflect all 15
        try? await Task.sleep(for: .milliseconds(25))
        let earlyCount = logsVM.entryCount
        #expect(earlyCount == initialCount, "100ms throttle should coalesce rapid bursts before flushing (earlyCount=\(earlyCount))")

        // After > 100ms throttle window, all 15 entries arrive in one coalesced refresh
        let converged = await waitUntil(timeoutMs: 1_000) {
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
}
