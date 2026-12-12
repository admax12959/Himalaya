import CryptoKit
import Darwin
import Foundation
import os
import Testing
import HimalayaCore
import HimalayaInfra

@Suite("UpdaterContractTests", .serialized)
struct UpdaterContractTests {

    private static func runOffCooperativePool<T: Sendable>(
        _ work: @escaping @Sendable () throws -> T
    ) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    continuation.resume(returning: try work())
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private static func runOffCooperativePool<T: Sendable>(
        _ work: @escaping @Sendable () -> T
    ) async -> T {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: work())
            }
        }
    }

    private final class BlockingBackgroundJob<T: Sendable>: @unchecked Sendable {
        private let lock = OSAllocatedUnfairLock<(result: T?, continuation: CheckedContinuation<T, Never>?)>(
            initialState: (nil, nil)
        )

        init(_ work: @escaping @Sendable () -> T) {
            DispatchQueue.global(qos: .userInitiated).async { [self] in
                let output = work()
                let pending = lock.withLock { state -> CheckedContinuation<T, Never>? in
                    state.result = output
                    let cont = state.continuation
                    state.continuation = nil
                    return cont
                }
                pending?.resume(returning: output)
            }
        }

        var value: T {
            get async {
                await withCheckedContinuation { continuation in
                    let ready = lock.withLock { state -> T? in
                        if let result = state.result {
                            return result
                        }
                        state.continuation = continuation
                        return nil
                    }
                    if let ready {
                        continuation.resume(returning: ready)
                    }
                }
            }
        }
    }

    // MARK: - AppSemanticVersion

    @Test("AppSemanticVersion parses valid SemVer strings and rejects malformed inputs")
    func semanticVersionParsing() throws {
        let v1 = try #require(AppSemanticVersion(parsing: "0.5.1"))
        #expect(v1 == AppSemanticVersion(major: 0, minor: 5, patch: 1))
        #expect(v1.prerelease == nil)
        #expect(v1.description == "0.5.1")
        #expect(v1.tagString == "v0.5.1")

        let v2 = try #require(AppSemanticVersion(parsing: "v0.5.2"))
        #expect(v2 == AppSemanticVersion(major: 0, minor: 5, patch: 2))

        let v3 = try #require(AppSemanticVersion(parsing: "  V1.2.3-beta.1  "))
        #expect(v3.major == 1)
        #expect(v3.minor == 2)
        #expect(v3.patch == 3)
        #expect(v3.prerelease == "beta.1")
        #expect(v3.description == "1.2.3-beta.1")

        let vWithBuild = try #require(AppSemanticVersion(parsing: "v2.0.0-rc.1+20261201.abc"))
        #expect(vWithBuild == AppSemanticVersion(major: 2, minor: 0, patch: 0, prerelease: "rc.1"))

        // Codable round-trip
        let encoded = try JSONEncoder().encode(v3)
        let decoded = try JSONDecoder().decode(AppSemanticVersion.self, from: encoded)
        #expect(decoded == v3)

        // Malformed strings must fail-closed to nil
        let invalidInputs = [
            "",
            "   ",
            "v",
            "vv0.5.2",
            "0.5",
            "0.5.1.2",
            "01.2.3",
            "1.02.3",
            "1.2.03",
            "-1.0.0",
            "1.2.3-",
            "1.2.3-beta..1",
            "1.2.3-01",
            "1.2.3-beta!",
            "1.2.3+",
            "1.2.3+build..1",
            "not-a-version"
        ]
        for invalid in invalidInputs {
            #expect(AppSemanticVersion(parsing: invalid) == nil, "Expected nil for invalid version '\(invalid)'")
        }
    }

    @Test("AppSemanticVersion strictly follows SemVer 2.0.0 precedence rules")
    func semanticVersionComparison() throws {
        // Official SemVer 2.0.0 §11 precedence chain
        let orderedRaw = [
            "0.5.1",
            "0.5.2-alpha",
            "0.5.2-alpha.1",
            "0.5.2-alpha.beta",
            "0.5.2-beta",
            "0.5.2-beta.2",
            "0.5.2-beta.11",
            "0.5.2-rc.1",
            "0.5.2",
            "0.6.0-1",
            "0.6.0-alpha",
            "0.6.0",
            "1.0.0-alpha",
            "1.0.0"
        ]
        let versions = try orderedRaw.map { try #require(AppSemanticVersion(parsing: $0)) }
        for i in 0..<versions.count {
            #expect(!(versions[i] < versions[i]))
            for j in (i + 1)..<versions.count {
                #expect(versions[i] < versions[j], "Expected \(versions[i]) < \(versions[j])")
                #expect(!(versions[j] < versions[i]), "Expected !(\(versions[j]) < \(versions[i]))")
            }
        }

        // Property-based strict weak ordering check (250 deterministic triples)
        var rng = SplitMix64(seed: 0x09DA_7E01)
        let prereleases: [String?] = [nil, "alpha", "alpha.1", "beta.2", "beta.10", "rc.1", "1"]
        for _ in 0..<250 {
            func randomVersion() -> AppSemanticVersion {
                AppSemanticVersion(
                    major: rng.nextInt(in: 0...3),
                    minor: rng.nextInt(in: 0...3),
                    patch: rng.nextInt(in: 0...3),
                    prerelease: rng.pick(from: prereleases)
                )
            }
            let a = randomVersion()
            let b = randomVersion()
            let c = randomVersion()
            if a == b {
                #expect(!(a < b) && !(b < a))
            } else {
                #expect((a < b) != (b < a))
            }
            if a < b && b < c {
                #expect(a < c)
            }
        }
    }

    // MARK: - AppUpdateMachine

    @Test("AppUpdateMachine enforces explicit legal transitions, staged non-degradation, and zero double-swap")
    func updateMachineTransitions() throws {
        var machine = AppUpdateMachine()
        #expect(machine.state == .idle(baseline: .none))
        #expect(!machine.isBusy)

        // Illegal events from idle are pure no-ops
        #expect(machine.transition(event: .manualInstallRequested) == .none)
        #expect(machine.state == .idle(baseline: .none))
        #expect(machine.transition(event: .checkFoundUpdate(autoDownloadEnabled: true)) == .none)
        #expect(machine.transition(event: .relaunchStagedRequested) == .none)
        #expect(machine.transition(event: .appWillTerminate(isPoweringOff: false)) == .none)

        // Manual check -> upToDate -> auto check -> auto download -> stagedReady
        #expect(machine.transition(event: .manualCheckRequested) == .performCheck(origin: .manual))
        #expect(machine.isBusy)
        #expect(machine.transition(event: .manualCheckRequested) == .none)
        #expect(machine.transition(event: .checkUpToDate) == .none)
        #expect(machine.state == .upToDate)

        // Background auto check finds update with autoDownloadEnabled -> starts background staging
        #expect(machine.transition(event: .autoCheckRequested) == .performCheck(origin: .automatic))
        #expect(machine.transition(event: .checkFoundUpdate(autoDownloadEnabled: true)) == .performStageDownload(origin: .automatic))
        #expect(machine.state == .downloading(origin: .automatic, baseline: .available, stage: .downloading))

        // Monotonic stage advancement blocks backward jumps
        #expect(machine.transition(event: .stageAdvanced(.verifyingChecksum)) == .none)
        #expect(machine.state == .downloading(origin: .automatic, baseline: .available, stage: .verifyingChecksum))
        #expect(machine.transition(event: .stageAdvanced(.downloading)) == .none)
        #expect(machine.state == .downloading(origin: .automatic, baseline: .available, stage: .verifyingChecksum))
        #expect(machine.transition(event: .stageAdvanced(.stagingApp)) == .none)

        // Background staging completes -> idle(.stagedReady), NEVER forcibly relaunches
        #expect(machine.transition(event: .downloadStagedReady(relaunchImmediately: true)) == .none)
        #expect(machine.state == .idle(baseline: .stagedReady))

        // Automatic check failure while stagedReady goes to silent backoff WITHOUT losing stagedReady
        #expect(machine.transition(event: .autoCheckRequested) == .performCheck(origin: .automatic))
        #expect(machine.transition(event: .checkFailed(reason: .networkError)) == .none)
        #expect(machine.state == .backoff(baseline: .stagedReady, reason: .networkError))
        // Auto check in backoff is no-op
        #expect(machine.transition(event: .autoCheckRequested) == .none)
        // Power-off termination NEVER triggers sync swap
        #expect(machine.transition(event: .appWillTerminate(isPoweringOff: true)) == .none)
        #expect(machine.state == .backoff(baseline: .stagedReady, reason: .networkError))

        // Explicit relaunch uses two-phase commit: launchingRelaunchSwap -> relaunchScheduled
        #expect(machine.transition(event: .relaunchStagedRequested) == .launchRelaunchSwap)
        #expect(machine.state == .launchingRelaunchSwap(baseline: .stagedReady))
        #expect(machine.isBusy)
        #expect(!machine.state.isTerminalSwapLocked)
        #expect(machine.transition(event: .relaunchSwapScriptLaunched) == .none)
        #expect(machine.state == .relaunchScheduled)
        #expect(machine.state.isTerminalSwapLocked)
        #expect(machine.transition(event: .appWillTerminate(isPoweringOff: false)) == .none)
        #expect(machine.state == .relaunchScheduled)
        #expect(machine.transition(event: .reset) == .none)
        #expect(machine.state == .idle(baseline: .none))

        // Clean quit (non-poweroff) with stagedReady emits sync-on-quit swap exactly once
        #expect(machine.transition(event: .hydrateStagedReady) == .none)
        #expect(machine.state == .idle(baseline: .stagedReady))
        #expect(machine.transition(event: .appWillTerminate(isPoweringOff: false)) == .performSyncSwapOnQuit)
        #expect(machine.state == .installOnQuitCompleted)
        #expect(machine.transition(event: .appWillTerminate(isPoweringOff: false)) == .none)
        #expect(machine.transition(event: .relaunchStagedRequested) == .none)
    }

    @Test("AppUpdateMachine covers stagedReadyWithNewerAvailable, two-phase relaunch rollback, cancelRequested, non-writable skip, proxy recovery, and cold-start hydration during checking")
    func updateMachineExtendedContracts() throws {
        // 1. stagedReadyWithNewerAvailable: vN+1 staged, then vN+2 discovered -> allows manual download of vN+2 OR relaunch of vN+1
        var m1 = AppUpdateMachine(initialState: .idle(baseline: .stagedReady))
        #expect(m1.baseline.isStagedReady)
        #expect(!m1.baseline.hasSupersedingUpdate)

        // Non-superseding discovery keeps .stagedReady
        #expect(m1.transition(event: .manualCheckRequested) == .performCheck(origin: .manual))
        #expect(m1.transition(event: .checkFoundUpdate(autoDownloadEnabled: false, supersedesStaged: false)) == .none)
        #expect(m1.state == .idle(baseline: .stagedReady))

        // Superseding discovery upgrades baseline to .stagedReadyWithNewerAvailable
        #expect(m1.transition(event: .manualCheckRequested) == .performCheck(origin: .manual))
        #expect(m1.transition(event: .checkFoundUpdate(autoDownloadEnabled: false, supersedesStaged: true)) == .none)
        #expect(m1.state == .idle(baseline: .stagedReadyWithNewerAvailable))
        #expect(m1.baseline.isStagedReady)
        #expect(m1.baseline.hasSupersedingUpdate)

        // Manual install from .stagedReadyWithNewerAvailable downloads vN+2 (instead of relaunching vN+1)
        #expect(m1.transition(event: .manualInstallRequested) == .performStageDownload(origin: .manual))
        #expect(m1.state == .downloading(origin: .manual, baseline: .stagedReadyWithNewerAvailable, stage: .downloading))
        // If download fails, staged vN+1 + superseding baseline are preserved
        #expect(m1.transition(event: .downloadFailed(reason: .networkError)) == .none)
        #expect(m1.state == .failed(baseline: .stagedReadyWithNewerAvailable, reason: .networkError))
        // User can still relaunch the already staged vN+1 from .failed(.stagedReadyWithNewerAvailable)
        #expect(m1.transition(event: .relaunchStagedRequested) == .launchRelaunchSwap)
        #expect(m1.state == .launchingRelaunchSwap(baseline: .stagedReadyWithNewerAvailable))

        // Automatic check finding superseding vN+2 with autoDownloadEnabled immediately starts background download
        var mAutoSuper = AppUpdateMachine(initialState: .idle(baseline: .stagedReady))
        #expect(mAutoSuper.transition(event: .autoCheckRequested) == .performCheck(origin: .automatic))
        #expect(mAutoSuper.transition(event: .checkFoundUpdate(autoDownloadEnabled: true, supersedesStaged: true)) == .performStageDownload(origin: .automatic))
        #expect(mAutoSuper.state == .downloading(origin: .automatic, baseline: .stagedReadyWithNewerAvailable, stage: .downloading))

        // 2. Two-phase launchingRelaunchSwap rollback & retry (never locks permanently on pre-launch failure)
        var m2 = AppUpdateMachine(initialState: .idle(baseline: .stagedReady))
        #expect(m2.transition(event: .manualInstallRequested) == .launchRelaunchSwap)
        #expect(m2.state == .launchingRelaunchSwap(baseline: .stagedReady))
        #expect(m2.isBusy)
        #expect(!m2.state.isTerminalSwapLocked)
        // Duplicate requests while launching are ignored
        #expect(m2.transition(event: .relaunchStagedRequested) == .none)
        #expect(m2.transition(event: .manualCheckRequested) == .none)
        // Pre-launch verification failure rolls back cleanly to .failed (preserving staged baseline)
        #expect(m2.transition(event: .relaunchSwapFailed(reason: .signatureFailed)) == .none)
        #expect(m2.state == .failed(baseline: .stagedReady, reason: .signatureFailed))
        #expect(!m2.isBusy)
        #expect(!m2.state.isTerminalSwapLocked)
        // Retry succeeds and locks terminal .relaunchScheduled on .relaunchSwapScriptLaunched
        #expect(m2.transition(event: .relaunchStagedRequested) == .launchRelaunchSwap)
        #expect(m2.state == .launchingRelaunchSwap(baseline: .stagedReady))
        #expect(m2.transition(event: .relaunchSwapScriptLaunched) == .none)
        #expect(m2.state == .relaunchScheduled)
        #expect(m2.state.isTerminalSwapLocked)
        // Even relaunchSwapFailed cannot unlock terminal .relaunchScheduled
        #expect(m2.transition(event: .relaunchSwapFailed(reason: .installFailed)) == .none)
        #expect(m2.state == .relaunchScheduled)

        // Manual download with relaunchImmediately: true enters .launchingRelaunchSwap (not .relaunchScheduled)
        var m2b = AppUpdateMachine(initialState: .idle(baseline: .available))
        #expect(m2b.transition(event: .manualInstallRequested) == .performStageDownload(origin: .manual))
        #expect(m2b.transition(event: .downloadStagedReady(relaunchImmediately: true)) == .launchRelaunchSwap)
        #expect(m2b.state == .launchingRelaunchSwap(baseline: .stagedReady))
        // Clean quit during launchingRelaunchSwap falls back to sync swap on quit
        #expect(m2b.transition(event: .appWillTerminate(isPoweringOff: false)) == .performSyncSwapOnQuit)
        #expect(m2b.state == .installOnQuitCompleted)

        // 3. cancelRequested(automaticOnly: true/false) including pendingManualCheck promotion
        var m3 = AppUpdateMachine(initialState: .idle(baseline: .stagedReady))
        #expect(m3.transition(event: .autoCheckRequested) == .performCheck(origin: .automatic))
        // User triggers manual check while auto check is running -> coalesced into pendingManualCheck = true
        #expect(m3.transition(event: .manualCheckRequested) == .none)
        #expect(m3.state == .checking(origin: .automatic, baseline: .stagedReady, pendingManualCheck: true))
        // Cancelling automatic work MUST promote pendingManualCheck to an immediate manual check!
        #expect(m3.transition(event: .cancelRequested(automaticOnly: true)) == .performCheck(origin: .manual))
        #expect(m3.state == .checking(origin: .manual, baseline: .stagedReady, pendingManualCheck: false))
        // automaticOnly: true must NOT cancel an active manual check
        #expect(m3.transition(event: .cancelRequested(automaticOnly: true)) == .none)
        #expect(m3.state == .checking(origin: .manual, baseline: .stagedReady, pendingManualCheck: false))
        // automaticOnly: false cancels manual check and preserves stagedReady baseline
        #expect(m3.transition(event: .cancelRequested(automaticOnly: false)) == .none)
        #expect(m3.state == .idle(baseline: .stagedReady))

        // automaticOnly: true cancels automatic checking (without pending manual) and automatic downloading
        #expect(m3.transition(event: .autoCheckRequested) == .performCheck(origin: .automatic))
        #expect(m3.transition(event: .cancelRequested(automaticOnly: true)) == .none)
        #expect(m3.state == .idle(baseline: .stagedReady))

        #expect(m3.transition(event: .autoCheckRequested) == .performCheck(origin: .automatic))
        #expect(m3.transition(event: .checkFoundUpdate(autoDownloadEnabled: true, supersedesStaged: true)) == .performStageDownload(origin: .automatic))
        #expect(m3.transition(event: .cancelRequested(automaticOnly: true)) == .none)
        #expect(m3.state == .idle(baseline: .stagedReadyWithNewerAvailable))

        // automaticOnly: true does NOT cancel manual downloading, whereas automaticOnly: false does
        #expect(m3.transition(event: .manualInstallRequested) == .performStageDownload(origin: .manual))
        #expect(m3.transition(event: .cancelRequested(automaticOnly: true)) == .none)
        #expect(m3.state == .downloading(origin: .manual, baseline: .stagedReadyWithNewerAvailable, stage: .downloading))
        #expect(m3.transition(event: .cancelRequested(automaticOnly: false)) == .none)
        #expect(m3.state == .idle(baseline: .stagedReadyWithNewerAvailable))

        // 4. downloadSkippedNonWritableTarget preserves baseline cleanly
        var m4 = AppUpdateMachine(initialState: .idle(baseline: .none))
        #expect(m4.transition(event: .autoCheckRequested) == .performCheck(origin: .automatic))
        #expect(m4.transition(event: .checkFoundUpdate(autoDownloadEnabled: true)) == .performStageDownload(origin: .automatic))
        #expect(m4.transition(event: .downloadSkippedNonWritableTarget) == .none)
        #expect(m4.state == .idle(baseline: .available))
        // No-op when not downloading
        #expect(m4.transition(event: .downloadSkippedNonWritableTarget) == .none)
        #expect(m4.state == .idle(baseline: .available))

        // 5. proxyRouteRecovered clears .proxyBlockedFailClosed from both .backoff and .failed without losing baseline
        var m5 = AppUpdateMachine(initialState: .backoff(baseline: .stagedReady, reason: .proxyBlockedFailClosed))
        #expect(m5.transition(event: .proxyRouteRecovered) == .none)
        #expect(m5.state == .idle(baseline: .stagedReady))

        var m5b = AppUpdateMachine(initialState: .failed(baseline: .available, reason: .proxyBlockedFailClosed))
        #expect(m5b.transition(event: .proxyRouteRecovered) == .none)
        #expect(m5b.state == .idle(baseline: .available))

        // Non-proxy failures are unaffected by proxyRouteRecovered
        var m5c = AppUpdateMachine(initialState: .backoff(baseline: .stagedReady, reason: .rateLimited))
        #expect(m5c.transition(event: .proxyRouteRecovered) == .none)
        #expect(m5c.state == .backoff(baseline: .stagedReady, reason: .rateLimited))
        var m5d = AppUpdateMachine(initialState: .failed(baseline: .available, reason: .networkError))
        #expect(m5d.transition(event: .proxyRouteRecovered) == .none)
        #expect(m5d.state == .failed(baseline: .available, reason: .networkError))

        // 6. Cold-start .hydrateStagedReady during .checking preserves staged bundle AND pendingManualCheck
        var m6 = AppUpdateMachine(initialState: .idle(baseline: .none))
        #expect(m6.transition(event: .autoCheckRequested) == .performCheck(origin: .automatic))
        #expect(m6.transition(event: .manualCheckRequested) == .none)
        #expect(m6.state == .checking(origin: .automatic, baseline: .none, pendingManualCheck: true))
        #expect(m6.transition(event: .hydrateStagedReady) == .none)
        #expect(m6.state == .checking(origin: .automatic, baseline: .stagedReady, pendingManualCheck: true))
        // When automatic check completes, coalesced manual check runs with baseline: .stagedReady
        #expect(m6.transition(event: .checkUpToDate) == .performCheck(origin: .manual))
        #expect(m6.state == .checking(origin: .manual, baseline: .stagedReady, pendingManualCheck: false))
        // When manual check completes up-to-date, stagedReady is NEVER degraded to .upToDate
        #expect(m6.transition(event: .checkUpToDate) == .none)
        #expect(m6.state == .idle(baseline: .stagedReady))
    }

    // MARK: - AppUpdateProgressSnapshot & AppUpdateRouteResolver

    @Test("AppUpdateProgressSnapshot is monotonic across all 6 stages, capped at 99%, and handles indeterminate downloads")
    func progressSnapshotContracts() throws {
        // Indeterminate download (unknown size)
        let indeterminate = AppUpdateProgressSnapshot(
            stage: .downloading,
            stageFraction: nil,
            receivedBytes: 524_288,
            expectedBytes: nil
        )
        #expect(indeterminate.isIndeterminate)
        #expect(indeterminate.expectedBytes == nil)
        #expect(indeterminate.receivedBytes == 524_288)
        #expect(indeterminate.overallFraction == 0.02)
        #expect(indeterminate.displayPercent == 2)

        // Zero or negative expectedBytes normalizes to nil; negative receivedBytes clamps to 0; NaN fraction becomes nil
        let normalized = AppUpdateProgressSnapshot(
            stage: .downloading,
            stageFraction: .nan,
            receivedBytes: -42,
            expectedBytes: 0
        )
        #expect(normalized.isIndeterminate)
        #expect(normalized.receivedBytes == 0)
        #expect(normalized.expectedBytes == nil)
        #expect(normalized.stageFraction == nil)

        // Clamping out-of-range finite stageFraction
        let clampedLow = AppUpdateProgressSnapshot(stage: .downloading, stageFraction: -0.5, receivedBytes: 0, expectedBytes: 100)
        let clampedHigh = AppUpdateProgressSnapshot(stage: .downloading, stageFraction: 2.5, receivedBytes: 100, expectedBytes: 100)
        #expect(clampedLow.stageFraction == 0.0)
        #expect(!clampedLow.isIndeterminate)
        #expect(clampedHigh.stageFraction == 1.0)
        #expect(!clampedHigh.isIndeterminate)

        // Full monotonic trajectory across all 6 stages
        let trajectory: [AppUpdateProgressSnapshot] = [
            AppUpdateProgressSnapshot(stage: .downloading, stageFraction: nil, receivedBytes: 0, expectedBytes: nil),
            AppUpdateProgressSnapshot(stage: .downloading, stageFraction: 0.0, receivedBytes: 0, expectedBytes: 1000),
            AppUpdateProgressSnapshot(stage: .downloading, stageFraction: 0.25, receivedBytes: 250, expectedBytes: 1000),
            AppUpdateProgressSnapshot(stage: .downloading, stageFraction: 0.50, receivedBytes: 500, expectedBytes: 1000),
            AppUpdateProgressSnapshot(stage: .downloading, stageFraction: 0.75, receivedBytes: 750, expectedBytes: 1000),
            AppUpdateProgressSnapshot(stage: .downloading, stageFraction: 1.0, receivedBytes: 1000, expectedBytes: 1000),
            AppUpdateProgressSnapshot(stage: .verifyingChecksum),
            AppUpdateProgressSnapshot(stage: .mountingDMG),
            AppUpdateProgressSnapshot(stage: .verifyingSignature),
            AppUpdateProgressSnapshot(stage: .stagingApp),
            AppUpdateProgressSnapshot(stage: .schedulingSwap)
        ]

        // Ensure every AppUpdateInstallStage case is covered
        let coveredStages = Set(trajectory.map(\.stage))
        #expect(coveredStages == Set(AppUpdateInstallStage.allCases))

        var previousFraction = -1.0
        var previousPercent = -1
        for (idx, snap) in trajectory.enumerated() {
            #expect(snap.overallFraction >= previousFraction, "Overall fraction regressed at index \(idx)")
            #expect(snap.displayPercent >= previousPercent, "Display percent regressed at index \(idx)")
            #expect(snap.displayPercent >= 0 && snap.displayPercent <= 99, "Display percent must stay in 0...99")
            if idx >= 2 {
                #expect(snap.overallFraction > previousFraction, "Expected strictly increasing fraction at index \(idx)")
            }
            if snap.stage != .downloading {
                #expect(!snap.isIndeterminate)
            }
            previousFraction = snap.overallFraction
            previousPercent = snap.displayPercent
        }
        #expect(trajectory.last?.displayPercent == 97)
    }

    @Test("AppUpdateRouteResolver covers full external-proxy matrix of policy x config validity x probe states")
    func routeResolverFullMatrix() throws {
        let externalMixed = ProxyConfig(
            preset: .clashVerge,
            portMode: .mixed,
            host: "127.0.0.1",
            mixedPort: 7897,
            socksPort: 7897,
            httpPort: 7897,
            httpsPort: 7897
        )
        let externalSplit = ProxyConfig(
            preset: .v2ray,
            portMode: .split,
            host: "127.0.0.1",
            mixedPort: 10808,
            socksPort: 10808,
            httpPort: 10809,
            httpsPort: 10809
        )
        let externalSingBoxClient = ProxyConfig(
            preset: .singBox,
            portMode: .mixed,
            host: "127.0.0.1",
            mixedPort: 2081,
            socksPort: 2081,
            httpPort: 2081,
            httpsPort: 2081
        )
        let externalInvalidHost = ProxyConfig(
            portMode: .mixed,
            host: "",
            mixedPort: 7897,
            socksPort: 7897,
            httpPort: 7897,
            httpsPort: 7897
        )
        let externalInvalidPort = ProxyConfig(
            portMode: .mixed,
            host: "127.0.0.1",
            mixedPort: 0,
            socksPort: 0,
            httpPort: 0,
            httpsPort: 0
        )

        let healthySocks = AppUpdateProxyProbeReport(socksReachable: true, httpOnlyDetected: false, httpsReachable: true)
        let splitSocksOnly = AppUpdateProxyProbeReport(socksReachable: true, httpOnlyDetected: false, httpsReachable: false)
        let socksPrecedence = AppUpdateProxyProbeReport(socksReachable: true, httpOnlyDetected: true, httpsReachable: true)
        let httpConnectOnly = AppUpdateProxyProbeReport(socksReachable: false, httpOnlyDetected: true, httpsReachable: true)
        let httpOnlyBroken = AppUpdateProxyProbeReport(socksReachable: false, httpOnlyDetected: true, httpsReachable: false)
        let httpsWithoutHttpOnly = AppUpdateProxyProbeReport(socksReachable: false, httpOnlyDetected: false, httpsReachable: true)
        let deadProbe = AppUpdateProxyProbeReport(socksReachable: false, httpOnlyDetected: false, httpsReachable: false)

        let allProbes: [AppUpdateProxyProbeReport?] = [
            nil,
            healthySocks,
            splitSocksOnly,
            socksPrecedence,
            httpConnectOnly,
            httpOnlyBroken,
            httpsWithoutHttpOnly,
            deadProbe
        ]

        // 1. .systemDirect ALWAYS returns .systemProxy regardless of config validity or probe report
        let allConfigs: [ProxyConfig?] = [
            nil,
            externalMixed,
            externalSplit,
            externalSingBoxClient,
            externalInvalidHost,
            externalInvalidPort
        ]
        for cfg in allConfigs {
            for report in allProbes {
                #expect(
                    AppUpdateRouteResolver.resolve(
                        policy: .systemDirect,
                        config: cfg,
                        probeCompletedReport: report
                    ) == .systemProxy
                )
            }
        }

        // 2. nil or invalid external config:
        //    - .appProxyOnly -> .blockedFailClosed
        //    - .automatic -> .systemProxy
        for invalidCfg in [nil, externalInvalidHost, externalInvalidPort] as [ProxyConfig?] {
            for report in allProbes {
                #expect(
                    AppUpdateRouteResolver.resolve(
                        policy: .appProxyOnly,
                        config: invalidCfg,
                        probeCompletedReport: report
                    ) == .blockedFailClosed
                )
                #expect(
                    AppUpdateRouteResolver.resolve(
                        policy: .automatic,
                        config: invalidCfg,
                        probeCompletedReport: report
                    ) == .systemProxy
                )
            }
        }

        // 3. Valid external configs (mixed, split, external sing-box preset) across every probe outcome
        for validCfg in [externalMixed, externalSplit, externalSingBoxClient] {
            // Unprobed -> .needsExternalProbe(config)
            #expect(
                AppUpdateRouteResolver.resolve(policy: .automatic, config: validCfg, probeCompletedReport: nil)
                    == .needsExternalProbe(validCfg)
            )
            #expect(
                AppUpdateRouteResolver.resolve(policy: .appProxyOnly, config: validCfg, probeCompletedReport: nil)
                    == .needsExternalProbe(validCfg)
            )

            // SOCKS5 reachable (healthy, split SOCKS-only, or even with httpOnlyDetected) -> .appProxy(.socks5)
            for socksOK in [healthySocks, splitSocksOnly, socksPrecedence] {
                #expect(
                    AppUpdateRouteResolver.resolve(policy: .automatic, config: validCfg, probeCompletedReport: socksOK)
                        == .appProxy(validCfg, transport: .socks5)
                )
                #expect(
                    AppUpdateRouteResolver.resolve(policy: .appProxyOnly, config: validCfg, probeCompletedReport: socksOK)
                        == .appProxy(validCfg, transport: .socks5)
                )
            }

            // HTTP-only detected && httpsReachable -> .appProxy(.httpConnect)
            #expect(
                AppUpdateRouteResolver.resolve(policy: .automatic, config: validCfg, probeCompletedReport: httpConnectOnly)
                    == .appProxy(validCfg, transport: .httpConnect)
            )
            #expect(
                AppUpdateRouteResolver.resolve(policy: .appProxyOnly, config: validCfg, probeCompletedReport: httpConnectOnly)
                    == .appProxy(validCfg, transport: .httpConnect)
            )

            // Unusable proxy reports -> .automatic falls back to .systemProxy; .appProxyOnly fails closed
            // Note: in `.split` mode, `httpsWithoutHttpOnly` IS usable via HTTP CONNECT on the split HTTPS port.
            let unusableList = (validCfg.portMode == .split)
                ? [httpOnlyBroken, deadProbe]
                : [httpOnlyBroken, httpsWithoutHttpOnly, deadProbe]
            for unusable in unusableList {
                #expect(
                    AppUpdateRouteResolver.resolve(policy: .automatic, config: validCfg, probeCompletedReport: unusable)
                        == .systemProxy
                )
                #expect(
                    AppUpdateRouteResolver.resolve(policy: .appProxyOnly, config: validCfg, probeCompletedReport: unusable)
                        == .blockedFailClosed
                )
            }
            if validCfg.portMode == .split {
                #expect(
                    AppUpdateRouteResolver.resolve(policy: .automatic, config: validCfg, probeCompletedReport: httpsWithoutHttpOnly)
                        == .appProxy(validCfg, transport: .httpConnect)
                )
                #expect(
                    AppUpdateRouteResolver.resolve(policy: .appProxyOnly, config: validCfg, probeCompletedReport: httpsWithoutHttpOnly)
                        == .appProxy(validCfg, transport: .httpConnect)
                )
            }
        }

        // 4. Direct / transparent gateway mode never probes a local port
        let directCfg = ProxyConfig(routingMode: .direct, host: "", mixedPort: 0)
        #expect(AppUpdateRouteResolver.resolve(policy: .automatic, config: directCfg, probeCompletedReport: nil) == .systemProxy)
        #expect(AppUpdateRouteResolver.resolve(policy: .systemDirect, config: directCfg, probeCompletedReport: nil) == .systemProxy)
        #expect(AppUpdateRouteResolver.resolve(policy: .appProxyOnly, config: directCfg, probeCompletedReport: nil) == .blockedFailClosed)
    }

    // MARK: - GitHub Release JSON Parsing & Architecture Matching

    @Test("parseLatestRelease matches arm64 and x86_64 DMG + sha256 assets accurately")
    func parseReleaseArchitectureMatching() throws {
        let json = """
        {
          "tag_name": "v0.5.2",
          "name": "Himalaya v0.5.2",
          "body": "Bug fixes and updater engine.",
          "html_url": "https://github.com/admax12959/Himalaya/releases/tag/v0.5.2",
          "published_at": "2026-12-01T00:00:00Z",
          "assets": [
            {
              "name": "Himalaya-v0.5.2-macos-arm64.dmg",
              "browser_download_url": "https://github.com/admax12959/Himalaya/releases/download/v0.5.2/Himalaya-v0.5.2-macos-arm64.dmg",
              "size": 18432000
            },
            {
              "name": "Himalaya-v0.5.2-macos-arm64.dmg.sha256",
              "browser_download_url": "https://github.com/admax12959/Himalaya/releases/download/v0.5.2/Himalaya-v0.5.2-macos-arm64.dmg.sha256",
              "size": 102
            },
            {
              "name": "Himalaya-v0.5.2-macos-x86_64.dmg",
              "browser_download_url": "https://github.com/admax12959/Himalaya/releases/download/v0.5.2/Himalaya-v0.5.2-macos-x86_64.dmg",
              "size": 19123456
            },
            {
              "name": "Himalaya-v0.5.2-macos-x86_64.dmg.sha256",
              "browser_download_url": "https://github.com/admax12959/Himalaya/releases/download/v0.5.2/Himalaya-v0.5.2-macos-x86_64.dmg.sha256",
              "size": 103
            }
          ]
        }
        """
        let data = Data(json.utf8)

        let armRelease = try GitHubReleaseUpdater.parseLatestRelease(from: data, architecture: "arm64")
        #expect(armRelease.tagName == "v0.5.2")
        #expect(armRelease.version == AppSemanticVersion(major: 0, minor: 5, patch: 2))
        #expect(armRelease.title == "Himalaya v0.5.2")
        #expect(armRelease.dmgAsset.name == "Himalaya-v0.5.2-macos-arm64.dmg")
        #expect(armRelease.dmgAsset.size == 18_432_000)
        #expect(armRelease.sha256Asset?.name == "Himalaya-v0.5.2-macos-arm64.dmg.sha256")
        #expect(armRelease.publishedAt == "2026-12-01T00:00:00Z")

        let x86Release = try GitHubReleaseUpdater.parseLatestRelease(from: data, architecture: "x86_64")
        #expect(x86Release.dmgAsset.name == "Himalaya-v0.5.2-macos-x86_64.dmg")
        #expect(x86Release.sha256Asset?.name == "Himalaya-v0.5.2-macos-x86_64.dmg.sha256")
    }

    @Test("parseLatestRelease handles universal, generic fallback, cross-arch rejection, and HTTPS enforcement")
    func parseReleaseFallbacksAndSecurity() throws {
        // Universal DMG matches both arm64 and x86_64
        let universalJSON = """
        {
          "tag_name": "v0.6.0",
          "name": "",
          "body": null,
          "html_url": "https://github.com/admax12959/Himalaya/releases/tag/v0.6.0",
          "assets": [
            {
              "name": "Himalaya-v0.6.0-universal.dmg",
              "browser_download_url": "https://github.com/admax12959/Himalaya/releases/download/v0.6.0/Himalaya-v0.6.0-universal.dmg",
              "size": 30000000
            },
            {
              "name": "SHA256SUMS",
              "browser_download_url": "https://github.com/admax12959/Himalaya/releases/download/v0.6.0/SHA256SUMS",
              "size": 128
            }
          ]
        }
        """
        let uniArm = try GitHubReleaseUpdater.parseLatestRelease(from: Data(universalJSON.utf8), architecture: "arm64")
        let uniX86 = try GitHubReleaseUpdater.parseLatestRelease(from: Data(universalJSON.utf8), architecture: "x86_64")
        #expect(uniArm.title == "v0.6.0")
        #expect(uniArm.dmgAsset.name == "Himalaya-v0.6.0-universal.dmg")
        #expect(uniArm.sha256Asset?.name == "SHA256SUMS")
        #expect(uniX86.dmgAsset.name == "Himalaya-v0.6.0-universal.dmg")

        // Generic Himalaya.dmg fallback works on either architecture
        let genericJSON = """
        {
          "tag_name": "v0.6.1",
          "html_url": "https://github.com/admax12959/Himalaya/releases/tag/v0.6.1",
          "assets": [
            {
              "name": "Himalaya.dmg",
              "browser_download_url": "https://github.com/admax12959/Himalaya/releases/download/v0.6.1/Himalaya.dmg",
              "size": 12000000
            }
          ]
        }
        """
        let genericArm = try GitHubReleaseUpdater.parseLatestRelease(from: Data(genericJSON.utf8), architecture: "arm64")
        #expect(genericArm.dmgAsset.name == "Himalaya.dmg")
        #expect(genericArm.sha256Asset == nil)

        // Arm64-only release must NOT match x86_64
        let armOnlyJSON = """
        {
          "tag_name": "v0.6.2",
          "html_url": "https://github.com/admax12959/Himalaya/releases/tag/v0.6.2",
          "assets": [
            {
              "name": "Himalaya-v0.6.2-macos-arm64.dmg",
              "browser_download_url": "https://github.com/admax12959/Himalaya/releases/download/v0.6.2/Himalaya-v0.6.2-macos-arm64.dmg",
              "size": 12000000
            }
          ]
        }
        """
        #expect(throws: GitHubReleaseUpdaterError.noMatchingAsset(architecture: "x86_64")) {
            _ = try GitHubReleaseUpdater.parseLatestRelease(from: Data(armOnlyJSON.utf8), architecture: "x86_64")
        }

        // Non-HTTPS asset download URL must be rejected fail-closed
        let insecureJSON = """
        {
          "tag_name": "v0.6.3",
          "html_url": "https://github.com/admax12959/Himalaya/releases/tag/v0.6.3",
          "assets": [
            {
              "name": "Himalaya-v0.6.3-macos-arm64.dmg",
              "browser_download_url": "http://example.com/Himalaya-v0.6.3-macos-arm64.dmg",
              "size": 12000000
            }
          ]
        }
        """
        #expect(throws: GitHubReleaseUpdaterError.insecureDownloadURL("http://example.com/Himalaya-v0.6.3-macos-arm64.dmg")) {
            _ = try GitHubReleaseUpdater.parseLatestRelease(from: Data(insecureJSON.utf8), architecture: "arm64")
        }

        // Invalid tag_name rejected
        let badTagJSON = """
        {
          "tag_name": "nightly-build",
          "html_url": "https://github.com/admax12959/Himalaya/releases/tag/nightly-build",
          "assets": []
        }
        """
        #expect(throws: GitHubReleaseUpdaterError.invalidVersion("nightly-build")) {
            _ = try GitHubReleaseUpdater.parseLatestRelease(from: Data(badTagJSON.utf8), architecture: "arm64")
        }
    }

    // MARK: - SHA-256 Integrity Verification

    @Test("SHA-256 verification accepts valid digests and rejects tampered payloads fail-closed")
    func sha256VerificationAndTamperRejection() throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("himalaya-updater-test-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        let filename = "Himalaya-v0.5.2-macos-arm64.dmg"
        let fileURL = tempDir.appendingPathComponent(filename)
        // Payload larger than 64 KB to exercise multi-chunk streaming hasher
        let payload = Data((0..<150_000).map { UInt8($0 & 0xFF) })
        try payload.write(to: fileURL)

        let expectedHex = SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
        let computedHex = try GitHubReleaseUpdater.sha256Hex(ofFileAt: fileURL)
        #expect(computedHex == expectedHex)

        // Format 1: standard `shasum -a 256` two-space format
        try GitHubReleaseUpdater.verifySHA256(
            fileURL: fileURL,
            checksumFileText: "\(expectedHex)  \(filename)\n",
            expectedFilename: filename
        )

        // Format 2: uppercase hex with binary `*` prefix and relative path
        try GitHubReleaseUpdater.verifySHA256(
            fileURL: fileURL,
            checksumFileText: "\(expectedHex.uppercased()) *./build/release/\(filename)\n",
            expectedFilename: filename
        )

        // Format 3: single raw hex digest
        try GitHubReleaseUpdater.verifySHA256(
            fileURL: fileURL,
            checksumFileText: "  \(expectedHex)  \n",
            expectedFilename: filename
        )

        // Format 4: multi-line manifest with comment and other arch entry
        let manifest = """
        # Himalaya Release Checksums
        0000000000000000000000000000000000000000000000000000000000000000  Himalaya-v0.5.2-macos-x86_64.dmg
        \(expectedHex)  \(filename)
        """
        try GitHubReleaseUpdater.verifySHA256(
            fileURL: fileURL,
            checksumFileText: manifest,
            expectedFilename: filename
        )

        // Tamper a single byte in the DMG file -> must fail-closed
        var tampered = payload
        tampered[75_000] ^= 0x01
        try tampered.write(to: fileURL)

        #expect(throws: GitHubReleaseUpdaterError.checksumVerificationFailed("Digest mismatch for \(filename)")) {
            try GitHubReleaseUpdater.verifySHA256(
                fileURL: fileURL,
                checksumFileText: "\(expectedHex)  \(filename)\n",
                expectedFilename: filename
            )
        }

        // Wrong filename or empty/corrupt checksum file rejected
        #expect(!GitHubReleaseUpdater.verifySHA256Digest(
            actualHex: expectedHex,
            checksumFileText: "\(expectedHex)  Himalaya-v0.5.2-macos-x86_64.dmg\n",
            expectedFilename: filename
        ))
        #expect(!GitHubReleaseUpdater.verifySHA256Digest(
            actualHex: expectedHex,
            checksumFileText: "   \n# comment only\n",
            expectedFilename: filename
        ))
        #expect(!GitHubReleaseUpdater.verifySHA256Digest(
            actualHex: expectedHex,
            checksumFileText: "not-hex  \(filename)\n",
            expectedFilename: filename
        ))
    }

    // MARK: - Same-Origin Code Signing Identity Verification

    @Test("validateUpdateSigningIdentity enforces BundleID and TeamID origin parity while preserving ad-hoc compatibility")
    func signingIdentityValidationContracts() throws {
        // 1. Matching BundleID + matching TeamID passes (including trimmed whitespace)
        try GitHubReleaseUpdater.validateUpdateSigningIdentity(
            currentBundleIdentifier: "dev.himalaya.app",
            candidateBundleIdentifier: "dev.himalaya.app",
            currentTeamIdentifier: "TEAM123456",
            candidateTeamIdentifier: "TEAM123456"
        )
        try GitHubReleaseUpdater.validateUpdateSigningIdentity(
            currentBundleIdentifier: " dev.himalaya.app ",
            candidateBundleIdentifier: "dev.himalaya.app\n",
            currentTeamIdentifier: " TEAM123456 ",
            candidateTeamIdentifier: "TEAM123456"
        )

        // 2. Different TeamID is rejected fail-closed (blocks third-party signed replacement)
        #expect(throws: GitHubReleaseUpdaterError.codeSignatureVerificationFailed(
            "Team identifier mismatch: expected TEAM123456, got EVIL999999"
        )) {
            try GitHubReleaseUpdater.validateUpdateSigningIdentity(
                currentBundleIdentifier: "dev.himalaya.app",
                candidateBundleIdentifier: "dev.himalaya.app",
                currentTeamIdentifier: "TEAM123456",
                candidateTeamIdentifier: "EVIL999999"
            )
        }

        // 3. Downgrade from Team-signed app to ad-hoc / unsigned candidate is rejected fail-closed
        for adHocTeam in [nil, "", "   ", "not set", "NOT SET"] as [String?] {
            #expect(throws: GitHubReleaseUpdaterError.codeSignatureVerificationFailed(
                "Team identifier mismatch: expected TEAM123456, got not set"
            )) {
                try GitHubReleaseUpdater.validateUpdateSigningIdentity(
                    currentBundleIdentifier: "dev.himalaya.app",
                    candidateBundleIdentifier: "dev.himalaya.app",
                    currentTeamIdentifier: "TEAM123456",
                    candidateTeamIdentifier: adHocTeam
                )
            }
        }

        // 4. BundleID mismatch or missing candidate BundleID is rejected fail-closed
        #expect(throws: GitHubReleaseUpdaterError.codeSignatureVerificationFailed(
            "Bundle identifier mismatch: expected dev.himalaya.app, got com.attacker.app"
        )) {
            try GitHubReleaseUpdater.validateUpdateSigningIdentity(
                currentBundleIdentifier: "dev.himalaya.app",
                candidateBundleIdentifier: "com.attacker.app",
                currentTeamIdentifier: "TEAM123456",
                candidateTeamIdentifier: "TEAM123456"
            )
        }
        #expect(throws: GitHubReleaseUpdaterError.codeSignatureVerificationFailed(
            "Bundle identifier mismatch: expected dev.himalaya.app, got com.attacker.app"
        )) {
            try GitHubReleaseUpdater.validateUpdateSigningIdentity(
                currentBundleIdentifier: "dev.himalaya.app",
                candidateBundleIdentifier: "com.attacker.app",
                currentTeamIdentifier: "not set",
                candidateTeamIdentifier: "not set"
            )
        }
        for missingBundleID in [nil, "", "   "] as [String?] {
            #expect(throws: GitHubReleaseUpdaterError.codeSignatureVerificationFailed(
                "Candidate app bundle is missing CFBundleIdentifier"
            )) {
                try GitHubReleaseUpdater.validateUpdateSigningIdentity(
                    currentBundleIdentifier: "dev.himalaya.app",
                    candidateBundleIdentifier: missingBundleID,
                    currentTeamIdentifier: "not set",
                    candidateTeamIdentifier: "not set"
                )
            }
        }

        // 5. Ad-hoc local/CI builds with matching BundleID remain compatible (paired with .sha256)
        try GitHubReleaseUpdater.validateUpdateSigningIdentity(
            currentBundleIdentifier: "dev.himalaya.app",
            candidateBundleIdentifier: "dev.himalaya.app",
            currentTeamIdentifier: "not set",
            candidateTeamIdentifier: "not set"
        )
        try GitHubReleaseUpdater.validateUpdateSigningIdentity(
            currentBundleIdentifier: "dev.himalaya.app",
            candidateBundleIdentifier: "dev.himalaya.app",
            currentTeamIdentifier: nil,
            candidateTeamIdentifier: nil
        )
        try GitHubReleaseUpdater.validateUpdateSigningIdentity(
            currentBundleIdentifier: "dev.himalaya.app",
            candidateBundleIdentifier: "dev.himalaya.app",
            currentTeamIdentifier: "not set",
            candidateTeamIdentifier: "TEAM123456"
        )
        try GitHubReleaseUpdater.validateUpdateSigningIdentity(
            currentBundleIdentifier: nil,
            candidateBundleIdentifier: "dev.himalaya.app",
            currentTeamIdentifier: nil,
            candidateTeamIdentifier: "not set"
        )

        // 6. Certificate Authority parity (when TeamID is absent) & non-ad-hoc downgrade protection
        try GitHubReleaseUpdater.validateUpdateSigningIdentity(
            currentBundleIdentifier: "dev.himalaya.app",
            candidateBundleIdentifier: "dev.himalaya.app",
            currentTeamIdentifier: nil,
            candidateTeamIdentifier: nil,
            currentSigningAuthority: "Software Signing",
            candidateSigningAuthority: "Software Signing",
            currentIsAdHoc: false,
            candidateIsAdHoc: false
        )
        #expect(throws: GitHubReleaseUpdaterError.codeSignatureVerificationFailed(
            "Signing authority mismatch: expected Software Signing, got Evil CA"
        )) {
            try GitHubReleaseUpdater.validateUpdateSigningIdentity(
                currentBundleIdentifier: "dev.himalaya.app",
                candidateBundleIdentifier: "dev.himalaya.app",
                currentTeamIdentifier: nil,
                candidateTeamIdentifier: nil,
                currentSigningAuthority: "Software Signing",
                candidateSigningAuthority: "Evil CA",
                currentIsAdHoc: false,
                candidateIsAdHoc: false
            )
        }
        #expect(throws: GitHubReleaseUpdaterError.codeSignatureVerificationFailed(
            "Signing mode mismatch: cannot downgrade certificate-signed app (Software Signing) to ad-hoc signature"
        )) {
            try GitHubReleaseUpdater.validateUpdateSigningIdentity(
                currentBundleIdentifier: "dev.himalaya.app",
                candidateBundleIdentifier: "dev.himalaya.app",
                currentTeamIdentifier: nil,
                candidateTeamIdentifier: nil,
                currentSigningAuthority: "Software Signing",
                candidateSigningAuthority: nil,
                currentIsAdHoc: false,
                candidateIsAdHoc: true
            )
        }
        #expect(throws: GitHubReleaseUpdaterError.codeSignatureVerificationFailed(
            "Signing mode mismatch: cannot downgrade non-ad-hoc signed app to ad-hoc signature"
        )) {
            try GitHubReleaseUpdater.validateUpdateSigningIdentity(
                currentBundleIdentifier: "dev.himalaya.app",
                candidateBundleIdentifier: "dev.himalaya.app",
                currentTeamIdentifier: nil,
                candidateTeamIdentifier: nil,
                currentSigningAuthority: nil,
                candidateSigningAuthority: nil,
                currentIsAdHoc: false,
                candidateIsAdHoc: true
            )
        }
        // Upgrading from ad-hoc to certificate-signed or Team-signed remains permitted
        try GitHubReleaseUpdater.validateUpdateSigningIdentity(
            currentBundleIdentifier: "dev.himalaya.app",
            candidateBundleIdentifier: "dev.himalaya.app",
            currentTeamIdentifier: nil,
            candidateTeamIdentifier: "TEAM123456",
            currentSigningAuthority: nil,
            candidateSigningAuthority: "Developer ID Application: Himalaya",
            currentIsAdHoc: true,
            candidateIsAdHoc: false
        )
    }

    // MARK: - DMG Plist Parsing & Atomic Swap Script Contract

    @Test("hdiutil plist parser, swap eligibility, and POSIX rollback script syntax")
    func dmgPlistAndSwapScriptContracts() async throws {
        let samplePlist = """
        Checksumming Protective Master Boot Record (MBR : 0)...
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>system-entities</key>
            <array>
                <dict>
                    <key>content-hint</key>
                    <string>GUID_partition_scheme</string>
                    <key>dev-entry</key>
                    <string>/dev/disk9</string>
                </dict>
                <dict>
                    <key>content-hint</key>
                    <string>Apple_HFS</string>
                    <key>dev-entry</key>
                    <string>/dev/disk9s1</string>
                    <key>mount-point</key>
                    <string>/Volumes/Himalaya 1</string>
                </dict>
            </array>
        </dict>
        </plist>
        """
        let parsedMount = try #require(GitHubReleaseUpdater.parseMountPoint(fromHdiutilPlist: samplePlist))
        #expect(parsedMount.path == "/Volumes/Himalaya 1")
        #expect(GitHubReleaseUpdater.parseMountPoint(fromHdiutilPlist: "not a plist") == nil)

        // In-place swap eligibility
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("himalaya-swap-test-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        let writableApp = tempDir.appendingPathComponent("Himalaya.app", isDirectory: true)
        #expect(GitHubReleaseUpdater.canPerformInPlaceSwap(for: writableApp))
        #expect(!GitHubReleaseUpdater.canPerformInPlaceSwap(for: URL(fileURLWithPath: "/Volumes/Himalaya/Himalaya.app")))
        #expect(!GitHubReleaseUpdater.canPerformInPlaceSwap(for: tempDir.appendingPathComponent("Himalaya")))

        // Swap script with spaces and single quotes in paths must pass `sh -n` and contain anti-strand rollback logic
        let trickyTarget = tempDir.appendingPathComponent("Max's Apps/Himalaya App.app", isDirectory: true)
        let trickyStaged = tempDir.appendingPathComponent("work dir/staged/Himalaya.app", isDirectory: true)
        let trickyWorkDir = tempDir.appendingPathComponent("work dir", isDirectory: true)
        let trickyLog = tempDir.appendingPathComponent("updates/last-swap.log")
        let trickyError = tempDir.appendingPathComponent("updates/last-swap-error.txt")
        let trickySelf = tempDir.appendingPathComponent("updates/swap-scripts/swap.sh")
        let script = GitHubReleaseUpdater.buildSwapScript(
            pid: 999_999,
            targetAppURL: trickyTarget,
            stagedAppURL: trickyStaged,
            workDirURL: trickyWorkDir,
            relaunch: true,
            logFileURL: trickyLog,
            errorMarkerURL: trickyError,
            scriptSelfURL: trickySelf
        )
        #expect(script.contains("mv \"$BACKUP\" \"$APP\""))
        #expect(script.contains("/usr/bin/xattr -dr com.apple.quarantine \"$APP\""))
        #expect(script.contains("/usr/bin/touch \"$APP\""))
        #expect(script.contains("if ! /usr/bin/open -n \"$APP\"; then"))
        #expect(!script.contains("open -n \"$APP\" >/dev/null 2>&1 || true"))
        #expect(script.contains("if [ ! -d \"$STAGED\" ] || [ -L \"$STAGED\" ]; then"))
        #expect(script.contains("if [ -e \"$BACKUP\" ] || [ -L \"$BACKUP\" ]; then"))
        #expect(script.contains("Failed clearing existing backup path before swap"))
        #expect(script.contains("Updated app failed to launch; rolled back to previous version"))
        #expect(script.contains("Relaunching previous app so user is not stranded"))

        if let moveRange = script.range(of: "if ! mv \"$STAGED\" \"$APP\"; then"),
           let xattrRange = script.range(of: "/usr/bin/xattr -dr com.apple.quarantine \"$APP\""),
           let openRange = script.range(of: "if ! /usr/bin/open -n \"$APP\"; then")
        {
            #expect(moveRange.upperBound < xattrRange.lowerBound)
            #expect(xattrRange.upperBound < openRange.lowerBound)
            let betweenXattrAndOpen = script[xattrRange.upperBound..<openRange.lowerBound]
            #expect(betweenXattrAndOpen.contains("/usr/bin/touch \"$APP\""))
        } else {
            Issue.record("Expected mv, xattr, touch, and open commands in swap script")
        }
        #expect(script.contains("Max'\\''s Apps"))

        // 30s PID timeout MUST preserve $WORKDIR and $STAGED (only log + cleanup_self_script + exit 1)
        if let timeoutStart = script.range(of: "if kill -0 \"$PID\" 2>/dev/null; then"),
           let timeoutEnd = script.range(of: "\n    fi", range: timeoutStart.upperBound..<script.endIndex)
        {
            let timeoutBlock = String(script[timeoutStart.lowerBound..<timeoutEnd.upperBound])
            #expect(timeoutBlock.contains("log_msg"))
            #expect(timeoutBlock.contains("cleanup_self_script"))
            #expect(timeoutBlock.contains("exit 1"))
            #expect(!timeoutBlock.contains("$WORKDIR"))
            #expect(!timeoutBlock.contains("$STAGED"))
            #expect(!timeoutBlock.contains("rm -rf"))
        } else {
            Issue.record("Expected 30s PID timeout guard block in swap script")
        }

        // Open-failure rollback branch MUST restore $BACKUP -> $APP and trigger recover_and_fail
        if let openFailStart = script.range(of: "if ! /usr/bin/open -n \"$APP\"; then"),
           let recoverStart = script.range(of: "recover_and_fail() {")
        {
            let openFailSection = String(script[openFailStart.lowerBound..<recoverStart.lowerBound])
            #expect(openFailSection.contains("mv \"$BACKUP\" \"$APP\""))
            #expect(openFailSection.contains("recover_and_fail \"Updated app failed to launch; rolled back to previous version\""))

            let recoverSection = String(script[recoverStart.lowerBound...])
            #expect(recoverSection.contains("write_error_marker \"$REASON\""))
            #expect(recoverSection.contains("/usr/bin/open -n \"$APP\""))
        } else {
            Issue.record("Expected open-failure rollback and recover_and_fail sections in swap script")
        }

        let scriptURL = tempDir.appendingPathComponent("check-swap.sh")
        try Data(script.utf8).write(to: scriptURL)
        let syntaxCheck = await AsyncProcessRunner.run(
            executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-n", scriptURL.path],
            timeout: .seconds(10)
        )
        #expect(syntaxCheck.exitCode == 0, "Swap script failed /bin/sh -n: \(syntaxCheck.stderr)")

        // Missing .sha256 asset must fail-closed before downloading
        let releaseWithoutSHA = GitHubReleaseInfo(
            tagName: "v0.6.1",
            version: AppSemanticVersion(major: 0, minor: 6, patch: 1),
            title: "Himalaya v0.6.1",
            notes: "",
            htmlURL: URL(string: "https://github.com/admax12959/Himalaya/releases/tag/v0.6.1")!,
            dmgAsset: GitHubReleaseAsset(
                name: "Himalaya-v0.6.1-macos-arm64.dmg",
                downloadURL: URL(string: "https://github.com/admax12959/Himalaya/releases/download/v0.6.1/Himalaya-v0.6.1-macos-arm64.dmg")!,
                size: 12_000_000
            ),
            sha256Asset: nil,
            publishedAt: nil
        )
        await #expect(throws: GitHubReleaseUpdaterError.checksumVerificationFailed("Missing .sha256 checksum asset for v0.6.1")) {
            _ = try await GitHubReleaseUpdater.downloadAndInstall(
                release: releaseWithoutSHA,
                currentBundleURL: writableApp
            ) { _, _ in }
        }

        // Verify relaunch=false swap script omits `/usr/bin/open` and includes symlink guards
        let noRelaunchScript = GitHubReleaseUpdater.buildSwapScript(
            pid: 999_999,
            targetAppURL: trickyTarget,
            stagedAppURL: trickyStaged,
            workDirURL: trickyWorkDir,
            relaunch: false
        )
        #expect(!noRelaunchScript.contains("/usr/bin/open"))
        #expect(noRelaunchScript.contains("[ -L \"$APP\" ]"))
        let noRelaunchURL = tempDir.appendingPathComponent("check-swap-norelaunch.sh")
        try Data(noRelaunchScript.utf8).write(to: noRelaunchURL)
        let noRelaunchCheck = await AsyncProcessRunner.run(
            executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-n", noRelaunchURL.path],
            timeout: .seconds(10)
        )
        #expect(noRelaunchCheck.exitCode == 0)

        // AppTranslocation & .build paths must be rejected for in-place swap
        #expect(!GitHubReleaseUpdater.canPerformInPlaceSwap(
            for: URL(fileURLWithPath: "/private/var/folders/xx/T/AppTranslocation/ABC/d/Himalaya.app")
        ))
        #expect(!GitHubReleaseUpdater.canPerformInPlaceSwap(
            for: tempDir.appendingPathComponent(".build/debug/Himalaya.app")
        ))
    }

    // MARK: - Anti-TOCTOU Integrity Manifest & Sync-On-Quit Atomic Swap

    @Test("Bundle integrity manifest detects 1-byte tampering, injected dylibs, and symlinks; sync-on-quit validates real signatures, enforces monotonicity, and swaps atomically")
    func bundleIntegrityManifestAndSyncSwapOnQuit() async throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("himalaya-manifest-test-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        func makeUnsignedTextMockApp(at url: URL, version: String, binaryPayload: Data) throws {
            let contents = url.appendingPathComponent("Contents", isDirectory: true)
            let macOS = contents.appendingPathComponent("MacOS", isDirectory: true)
            let resources = contents.appendingPathComponent("Resources", isDirectory: true)
            try fm.createDirectory(at: macOS, withIntermediateDirectories: true)
            try fm.createDirectory(at: resources, withIntermediateDirectories: true)
            try Data("<plist><dict><key>CFBundleShortVersionString</key><string>\(version)</string></dict></plist>".utf8)
                .write(to: contents.appendingPathComponent("Info.plist"))
            try binaryPayload.write(to: macOS.appendingPathComponent("Himalaya"))
            try Data("dylib-v\(version)".utf8).write(to: resources.appendingPathComponent("libmock_resource.dylib"))
        }

        // Part A: Pure manifest tamper detection + unsigned bundle fail-closed rejection
        let unsignedLiveApp = tempDir.appendingPathComponent("UnsignedLive.app", isDirectory: true)
        let unsignedStagingDir = tempDir.appendingPathComponent("unsigned-staged", isDirectory: true)
        let unsignedStagedApp = unsignedStagingDir.appendingPathComponent("Himalaya.app", isDirectory: true)
        try fm.createDirectory(at: unsignedStagingDir, withIntermediateDirectories: true)
        try makeUnsignedTextMockApp(at: unsignedLiveApp, version: "0.5.1", binaryPayload: Data("old-bin".utf8))
        try makeUnsignedTextMockApp(at: unsignedStagedApp, version: "0.5.2", binaryPayload: Data("new-bin-052".utf8))

        let manifestHashes = try GitHubReleaseUpdater.computeBundleIntegrityManifest(at: unsignedStagedApp)
        #expect(manifestHashes["Contents/Info.plist"] != nil)
        #expect(manifestHashes["Contents/MacOS/Himalaya"] != nil)
        #expect(manifestHashes["Contents/Resources/libmock_resource.dylib"] != nil)
        try GitHubReleaseUpdater.verifyBundleIntegrityManifest(manifestHashes, at: unsignedStagedApp)

        // 1. Tampering 1 byte in Mach-O must fail-closed
        let binURL = unsignedStagedApp.appendingPathComponent("Contents/MacOS/Himalaya")
        try Data("new-bin-053".utf8).write(to: binURL)
        #expect {
            try GitHubReleaseUpdater.verifyBundleIntegrityManifest(manifestHashes, at: unsignedStagedApp)
        } throws: { error in
            if case GitHubReleaseUpdaterError.checksumVerificationFailed = error { return true }
            return false
        }
        try Data("new-bin-052".utf8).write(to: binURL)
        try GitHubReleaseUpdater.verifyBundleIntegrityManifest(manifestHashes, at: unsignedStagedApp)

        // 2. Injecting an extra dylib must fail-closed
        let evilDylib = unsignedStagedApp.appendingPathComponent("Contents/Resources/evil.dylib")
        try Data("evil".utf8).write(to: evilDylib)
        #expect {
            try GitHubReleaseUpdater.verifyBundleIntegrityManifest(manifestHashes, at: unsignedStagedApp)
        } throws: { error in
            if case GitHubReleaseUpdaterError.checksumVerificationFailed = error { return true }
            return false
        }
        try fm.removeItem(at: evilDylib)

        // 2b. Injecting a hidden executable in Contents/MacOS must fail-closed
        let hiddenEvil = unsignedStagedApp.appendingPathComponent("Contents/MacOS/.hidden-payload")
        try Data("hidden".utf8).write(to: hiddenEvil)
        #expect {
            try GitHubReleaseUpdater.verifyBundleIntegrityManifest(manifestHashes, at: unsignedStagedApp)
        } throws: { error in
            if case GitHubReleaseUpdaterError.checksumVerificationFailed = error { return true }
            return false
        }
        try fm.removeItem(at: hiddenEvil)

        // 2c. Injecting a symbolic link for Contents/Frameworks must fail-closed (defeats symlink bypass)
        let evilTarget = tempDir.appendingPathComponent("evil-frameworks", isDirectory: true)
        try fm.createDirectory(at: evilTarget, withIntermediateDirectories: true)
        let frameworksSymlink = unsignedStagedApp.appendingPathComponent("Contents/Frameworks")
        try fm.createSymbolicLink(at: frameworksSymlink, withDestinationURL: evilTarget)
        #expect {
            try GitHubReleaseUpdater.verifyBundleIntegrityManifest(manifestHashes, at: unsignedStagedApp)
        } throws: { _ in true }
        try fm.removeItem(at: frameworksSymlink)

        // 2d. Unsigned/fake text bundle MUST be refused fail-closed by applyStagedUpdateSyncOnQuit (liveApp untouched)
        let unsignedManifest = StagedUpdateManifest(
            release: makeSampleRelease(tag: "v0.5.2"),
            dmgSHA256: String(repeating: "a", count: 64),
            criticalFileHashes: manifestHashes
        )
        let unsignedSwapped = await Self.runOffCooperativePool {
            GitHubReleaseUpdater.applyStagedUpdateSyncOnQuit(
                manifest: unsignedManifest,
                stagedAppURL: unsignedStagedApp,
                stagingRootURL: unsignedStagingDir,
                currentBundleURL: unsignedLiveApp,
                currentVersionString: "0.5.1"
            )
        }
        #expect(!unsignedSwapped)
        #expect(try Data(contentsOf: unsignedLiveApp.appendingPathComponent("Contents/MacOS/Himalaya")) == Data("old-bin".utf8))
        #expect(fm.fileExists(atPath: unsignedStagingDir.path))

        // Part B: Real Mach-O executable + ad-hoc codesign (`dev.himalaya.macos`)
        let liveApp = tempDir.appendingPathComponent("Himalaya.app", isDirectory: true)
        let stagingDir = tempDir.appendingPathComponent("staged", isDirectory: true)
        let stagedApp = stagingDir.appendingPathComponent("bundles/v0.5.2-test/Himalaya.app", isDirectory: true)
        try fm.createDirectory(at: stagedApp.deletingLastPathComponent(), withIntermediateDirectories: true)

        try await makeSignedMinimalApp(
            at: liveApp,
            version: "0.5.1",
            bundleIdentifier: "dev.himalaya.macos",
            tempWorkDir: tempDir
        )
        try await makeSignedMinimalApp(
            at: stagedApp,
            version: "0.5.2",
            bundleIdentifier: "dev.himalaya.macos",
            tempWorkDir: tempDir
        )

        let signedHashes = try GitHubReleaseUpdater.computeBundleIntegrityManifest(at: stagedApp)
        let signedManifest = StagedUpdateManifest(
            release: makeSampleRelease(tag: "v0.5.2"),
            dmgSHA256: String(repeating: "b", count: 64),
            stagedAppRelativePath: "bundles/v0.5.2-test/Himalaya.app",
            criticalFileHashes: signedHashes
        )

        // 3a. Same version (0.5.2 vs v0.5.2) and downgrade (0.5.3 vs v0.5.2) MUST be rejected fail-closed
        let sameVersionSwapped = await Self.runOffCooperativePool {
            GitHubReleaseUpdater.applyStagedUpdateSyncOnQuit(
                manifest: signedManifest,
                stagedAppURL: stagedApp,
                stagingRootURL: stagingDir,
                currentBundleURL: liveApp,
                currentVersionString: "0.5.2"
            )
        }
        #expect(!sameVersionSwapped)
        let downgradeSwapped = await Self.runOffCooperativePool {
            GitHubReleaseUpdater.applyStagedUpdateSyncOnQuit(
                manifest: signedManifest,
                stagedAppURL: stagedApp,
                stagingRootURL: stagingDir,
                currentBundleURL: liveApp,
                currentVersionString: "0.5.3"
            )
        }
        #expect(!downgradeSwapped)
        let untouchedPlist = try String(contentsOf: liveApp.appendingPathComponent("Contents/Info.plist"), encoding: .utf8)
        #expect(untouchedPlist.contains("<string>0.5.1</string>"))
        #expect(fm.fileExists(atPath: stagedApp.path))

        // 3b. Valid signature + higher version (0.5.1 -> v0.5.2) + matching manifest swaps atomically & refreshes mtime
        let oldTimestamp = Date(timeIntervalSinceNow: -3600)
        try fm.setAttributes([.modificationDate: oldTimestamp], ofItemAtPath: liveApp.path)
        let beforeMtime = try #require(
            try fm.attributesOfItem(atPath: liveApp.path)[.modificationDate] as? Date
        )

        let swapped = await Self.runOffCooperativePool {
            GitHubReleaseUpdater.applyStagedUpdateSyncOnQuit(
                manifest: signedManifest,
                stagedAppURL: stagedApp,
                stagingRootURL: stagingDir,
                currentBundleURL: liveApp,
                currentVersionString: "0.5.1"
            )
        }
        #expect(swapped)
        #expect(!fm.fileExists(atPath: stagingDir.path))
        let replacedPlist = try String(contentsOf: liveApp.appendingPathComponent("Contents/Info.plist"), encoding: .utf8)
        #expect(replacedPlist.contains("<string>0.5.2</string>"))
        let afterMtime = try #require(
            try fm.attributesOfItem(atPath: liveApp.path)[.modificationDate] as? Date
        )
        #expect(afterMtime > beforeMtime, "Expected sync-on-quit swap to refresh target bundle mtime")
    }

    @Test("Sync-on-quit signature verification enforces <= 3.0s timeout budget, accepts valid same-origin ad-hoc bundles, and fails closed on tampered binary/resources or identity mismatch")
    func syncOnQuitSignatureBudgetAndFailClosedContracts() async throws {
        // 1. Explicit timeout budget guard: prevents regression back to 5s + 3s + 3s = 11s serial blocking
        #expect(GitHubReleaseUpdater.syncCodeSignatureVerificationTimeoutSeconds > 0)
        #expect(GitHubReleaseUpdater.syncCodeSignatureVerificationTimeoutSeconds <= 3.0)

        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("himalaya-sync-sig-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        let liveApp = tempDir.appendingPathComponent("Himalaya.app", isDirectory: true)
        try await makeSignedMinimalApp(
            at: liveApp,
            version: "0.5.1",
            bundleIdentifier: "dev.himalaya.macos",
            tempWorkDir: tempDir
        )
        let originalLiveHashes = try GitHubReleaseUpdater.computeBundleIntegrityManifest(at: liveApp)

        // 2. Tampered Mach-O executable (with recomputed manifest so verifyCodeSignatureSync is provably the rejecting gate)
        let binTamperRoot = tempDir.appendingPathComponent("staged-bin-tamper", isDirectory: true)
        let binTamperApp = binTamperRoot.appendingPathComponent("bundles/v0.5.2-bin/Himalaya.app", isDirectory: true)
        try fm.createDirectory(at: binTamperApp.deletingLastPathComponent(), withIntermediateDirectories: true)
        try await makeSignedMinimalApp(
            at: binTamperApp,
            version: "0.5.2",
            bundleIdentifier: "dev.himalaya.macos",
            tempWorkDir: tempDir
        )
        let tamperedBinaryURL = binTamperApp.appendingPathComponent("Contents/MacOS/Himalaya")
        var binaryBytes = try Data(contentsOf: tamperedBinaryURL)
        #expect(binaryBytes.count > 4096)
        binaryBytes[4096] ^= 0x55
        try binaryBytes.write(to: tamperedBinaryURL)

        await #expect {
            try await Self.runOffCooperativePool {
                try GitHubReleaseUpdater.verifyCodeSignatureSync(of: binTamperApp, currentBundleURL: liveApp)
            }
        } throws: { error in
            if case GitHubReleaseUpdaterError.codeSignatureVerificationFailed = error { return true }
            return false
        }
        let binTamperManifest = StagedUpdateManifest(
            release: makeSampleRelease(tag: "v0.5.2"),
            dmgSHA256: String(repeating: "1", count: 64),
            stagedAppRelativePath: "bundles/v0.5.2-bin/Himalaya.app",
            criticalFileHashes: try GitHubReleaseUpdater.computeBundleIntegrityManifest(at: binTamperApp)
        )
        let binTamperSwapped = await Self.runOffCooperativePool {
            GitHubReleaseUpdater.applyStagedUpdateSyncOnQuit(
                manifest: binTamperManifest,
                stagedAppURL: binTamperApp,
                stagingRootURL: binTamperRoot,
                currentBundleURL: liveApp,
                currentVersionString: "0.5.1"
            )
        }
        #expect(!binTamperSwapped)
        #expect(try GitHubReleaseUpdater.computeBundleIntegrityManifest(at: liveApp) == originalLiveHashes)
        #expect(fm.fileExists(atPath: binTamperRoot.path))

        // 3. Tampered resource & injected unsealed file (recomputed manifest so signature check rejects)
        let resTamperRoot = tempDir.appendingPathComponent("staged-res-tamper", isDirectory: true)
        let resTamperApp = resTamperRoot.appendingPathComponent("bundles/v0.5.2-res/Himalaya.app", isDirectory: true)
        try fm.createDirectory(at: resTamperApp.deletingLastPathComponent(), withIntermediateDirectories: true)
        try await makeSignedMinimalApp(
            at: resTamperApp,
            version: "0.5.2",
            bundleIdentifier: "dev.himalaya.macos",
            tempWorkDir: tempDir
        )
        let payloadURL = resTamperApp.appendingPathComponent("Contents/Resources/payload.txt")
        let originalPayload = try Data(contentsOf: payloadURL)
        try Data("tampered-resource-payload".utf8).write(to: payloadURL)

        await #expect {
            try await Self.runOffCooperativePool {
                try GitHubReleaseUpdater.verifyCodeSignatureSync(of: resTamperApp, currentBundleURL: liveApp)
            }
        } throws: { error in
            if case GitHubReleaseUpdaterError.codeSignatureVerificationFailed = error { return true }
            return false
        }
        let resTamperManifest = StagedUpdateManifest(
            release: makeSampleRelease(tag: "v0.5.2"),
            dmgSHA256: String(repeating: "2", count: 64),
            stagedAppRelativePath: "bundles/v0.5.2-res/Himalaya.app",
            criticalFileHashes: try GitHubReleaseUpdater.computeBundleIntegrityManifest(at: resTamperApp)
        )
        let resTamperSwapped = await Self.runOffCooperativePool {
            GitHubReleaseUpdater.applyStagedUpdateSyncOnQuit(
                manifest: resTamperManifest,
                stagedAppURL: resTamperApp,
                stagingRootURL: resTamperRoot,
                currentBundleURL: liveApp,
                currentVersionString: "0.5.1"
            )
        }
        #expect(!resTamperSwapped)
        #expect(try GitHubReleaseUpdater.computeBundleIntegrityManifest(at: liveApp) == originalLiveHashes)

        // Restore payload and inject an unsealed extra resource file
        try originalPayload.write(to: payloadURL)
        let unsealedExtra = resTamperApp.appendingPathComponent("Contents/Resources/injected.txt")
        try Data("unsealed".utf8).write(to: unsealedExtra)
        await #expect {
            try await Self.runOffCooperativePool {
                try GitHubReleaseUpdater.verifyCodeSignatureSync(of: resTamperApp, currentBundleURL: liveApp)
            }
        } throws: { error in
            if case GitHubReleaseUpdaterError.codeSignatureVerificationFailed = error { return true }
            return false
        }
        let unsealedManifest = StagedUpdateManifest(
            release: makeSampleRelease(tag: "v0.5.2"),
            dmgSHA256: String(repeating: "3", count: 64),
            stagedAppRelativePath: "bundles/v0.5.2-res/Himalaya.app",
            criticalFileHashes: try GitHubReleaseUpdater.computeBundleIntegrityManifest(at: resTamperApp)
        )
        let unsealedSwapped = await Self.runOffCooperativePool {
            GitHubReleaseUpdater.applyStagedUpdateSyncOnQuit(
                manifest: unsealedManifest,
                stagedAppURL: resTamperApp,
                stagingRootURL: resTamperRoot,
                currentBundleURL: liveApp,
                currentVersionString: "0.5.1"
            )
        }
        #expect(!unsealedSwapped)
        #expect(try GitHubReleaseUpdater.computeBundleIntegrityManifest(at: liveApp) == originalLiveHashes)

        // 4. Signing origin / BundleID mismatch (validly signed bundle with foreign BundleID)
        let foreignRoot = tempDir.appendingPathComponent("staged-foreign", isDirectory: true)
        let foreignApp = foreignRoot.appendingPathComponent("bundles/v0.5.2-foreign/Himalaya.app", isDirectory: true)
        try fm.createDirectory(at: foreignApp.deletingLastPathComponent(), withIntermediateDirectories: true)
        try await makeSignedMinimalApp(
            at: foreignApp,
            version: "0.5.2",
            bundleIdentifier: "com.attacker.himalaya",
            tempWorkDir: tempDir
        )
        await #expect(throws: GitHubReleaseUpdaterError.codeSignatureVerificationFailed(
            "Bundle identifier mismatch: expected dev.himalaya.macos, got com.attacker.himalaya"
        )) {
            try await Self.runOffCooperativePool {
                try GitHubReleaseUpdater.verifyCodeSignatureSync(of: foreignApp, currentBundleURL: liveApp)
            }
        }
        let foreignManifest = StagedUpdateManifest(
            release: makeSampleRelease(tag: "v0.5.2"),
            dmgSHA256: String(repeating: "4", count: 64),
            stagedAppRelativePath: "bundles/v0.5.2-foreign/Himalaya.app",
            criticalFileHashes: try GitHubReleaseUpdater.computeBundleIntegrityManifest(at: foreignApp)
        )
        let foreignSwapped = await Self.runOffCooperativePool {
            GitHubReleaseUpdater.applyStagedUpdateSyncOnQuit(
                manifest: foreignManifest,
                stagedAppURL: foreignApp,
                stagingRootURL: foreignRoot,
                currentBundleURL: liveApp,
                currentVersionString: "0.5.1"
            )
        }
        #expect(!foreignSwapped)
        #expect(try GitHubReleaseUpdater.computeBundleIntegrityManifest(at: liveApp) == originalLiveHashes)

        // 5. Sealed Identifier vs Info.plist CFBundleIdentifier mismatch must fail closed
        let mismatchedSealApp = tempDir.appendingPathComponent("MismatchedSeal.app", isDirectory: true)
        try await makeSignedMinimalApp(
            at: mismatchedSealApp,
            version: "0.5.2",
            bundleIdentifier: "dev.himalaya.macos",
            tempWorkDir: tempDir
        )
        let resignResult = await AsyncProcessRunner.run(
            executable: URL(fileURLWithPath: "/usr/bin/codesign"),
            arguments: ["--force", "--sign", "-", "--identifier", "com.evil.sealed", mismatchedSealApp.path],
            timeout: .seconds(20)
        )
        #expect(resignResult.exitCode == 0, "codesign re-sign failed: \(resignResult.stderr)")
        await #expect(throws: GitHubReleaseUpdaterError.codeSignatureVerificationFailed(
            "Sealed codesign Identifier (com.evil.sealed) does not match Info.plist CFBundleIdentifier (dev.himalaya.macos)"
        )) {
            try await Self.runOffCooperativePool {
                try GitHubReleaseUpdater.verifyCodeSignatureSync(of: mismatchedSealApp, currentBundleURL: liveApp)
            }
        }

        // 6. Valid same-origin ad-hoc bundle passes in-process verification quickly and swaps atomically
        let validRoot = tempDir.appendingPathComponent("staged-valid", isDirectory: true)
        let validApp = validRoot.appendingPathComponent("bundles/v0.5.2-valid/Himalaya.app", isDirectory: true)
        try fm.createDirectory(at: validApp.deletingLastPathComponent(), withIntermediateDirectories: true)
        try await makeSignedMinimalApp(
            at: validApp,
            version: "0.5.2",
            bundleIdentifier: "dev.himalaya.macos",
            tempWorkDir: tempDir
        )
        let elapsed = try await Self.runOffCooperativePool {
            let clock = ContinuousClock()
            return try clock.measure {
                try GitHubReleaseUpdater.verifyCodeSignatureSync(of: validApp, currentBundleURL: liveApp)
            }
        }
        #expect(
            elapsed < .seconds(GitHubReleaseUpdater.syncCodeSignatureVerificationTimeoutSeconds),
            "Expected in-process verifyCodeSignatureSync to finish well within timeout budget, took \(elapsed)"
        )

        let validManifest = StagedUpdateManifest(
            release: makeSampleRelease(tag: "v0.5.2"),
            dmgSHA256: String(repeating: "5", count: 64),
            stagedAppRelativePath: "bundles/v0.5.2-valid/Himalaya.app",
            criticalFileHashes: try GitHubReleaseUpdater.computeBundleIntegrityManifest(at: validApp)
        )
        let validSwapped = await Self.runOffCooperativePool {
            GitHubReleaseUpdater.applyStagedUpdateSyncOnQuit(
                manifest: validManifest,
                stagedAppURL: validApp,
                stagingRootURL: validRoot,
                currentBundleURL: liveApp,
                currentVersionString: "0.5.1"
            )
        }
        #expect(validSwapped)
        let swappedPlist = try String(contentsOf: liveApp.appendingPathComponent("Contents/Info.plist"), encoding: .utf8)
        #expect(swappedPlist.contains("<string>0.5.2</string>"))
        #expect(!fm.fileExists(atPath: validRoot.path))
    }

    @Test("Process-wide Zero-Double-Swap mutex blocks duplicate and concurrent swaps for the same targetAppURL while releasing failed attempts")
    func zeroDoubleSwapProcessMutexRegression() async throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("himalaya-double-swap-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        // 1. Sequential duplicate swap + lock release on failed verification + cross-path relaunch block
        let liveApp = tempDir.appendingPathComponent("Himalaya.app", isDirectory: true)
        try await makeSignedMinimalApp(
            at: liveApp,
            version: "0.5.1",
            bundleIdentifier: "dev.himalaya.macos",
            tempWorkDir: tempDir
        )

        let stagingDir1 = tempDir.appendingPathComponent("staged-1", isDirectory: true)
        let stagedApp1 = stagingDir1.appendingPathComponent("bundles/v0.5.2/Himalaya.app", isDirectory: true)
        try fm.createDirectory(at: stagedApp1.deletingLastPathComponent(), withIntermediateDirectories: true)
        try await makeSignedMinimalApp(
            at: stagedApp1,
            version: "0.5.2",
            bundleIdentifier: "dev.himalaya.macos",
            tempWorkDir: tempDir
        )
        let hashes1 = try GitHubReleaseUpdater.computeBundleIntegrityManifest(at: stagedApp1)

        // 1a. A failed attempt (tampered hash) must release the mutex so a valid retry succeeds
        var brokenHashes = hashes1
        brokenHashes["Contents/Info.plist"] = String(repeating: "0", count: 64)
        let brokenManifest = StagedUpdateManifest(
            release: makeSampleRelease(tag: "v0.5.2"),
            dmgSHA256: String(repeating: "a", count: 64),
            stagedAppRelativePath: "bundles/v0.5.2/Himalaya.app",
            criticalFileHashes: brokenHashes
        )
        let brokenSwapped = await Self.runOffCooperativePool {
            GitHubReleaseUpdater.applyStagedUpdateSyncOnQuit(
                manifest: brokenManifest,
                stagedAppURL: stagedApp1,
                stagingRootURL: stagingDir1,
                currentBundleURL: liveApp,
                currentVersionString: "0.5.1"
            )
        }
        #expect(!brokenSwapped)

        // 1b. First valid swap succeeds and permanently claims `liveApp.path` for this process
        let validManifest1 = StagedUpdateManifest(
            release: makeSampleRelease(tag: "v0.5.2"),
            dmgSHA256: String(repeating: "b", count: 64),
            stagedAppRelativePath: "bundles/v0.5.2/Himalaya.app",
            criticalFileHashes: hashes1
        )
        let firstSwapped = await Self.runOffCooperativePool {
            GitHubReleaseUpdater.applyStagedUpdateSyncOnQuit(
                manifest: validManifest1,
                stagedAppURL: stagedApp1,
                stagingRootURL: stagingDir1,
                currentBundleURL: liveApp,
                currentVersionString: "0.5.1"
            )
        }
        #expect(firstSwapped)
        let swappedPlist1 = try String(contentsOf: liveApp.appendingPathComponent("Contents/Info.plist"), encoding: .utf8)
        #expect(swappedPlist1.contains("<string>0.5.2</string>"))

        // 1c. Second valid sync-on-quit swap targeting the exact same `liveApp` MUST be blocked fail-closed
        let stagingDir2 = tempDir.appendingPathComponent("staged-2", isDirectory: true)
        let stagedApp2 = stagingDir2.appendingPathComponent("bundles/v0.5.3/Himalaya.app", isDirectory: true)
        try fm.createDirectory(at: stagedApp2.deletingLastPathComponent(), withIntermediateDirectories: true)
        try await makeSignedMinimalApp(
            at: stagedApp2,
            version: "0.5.3",
            bundleIdentifier: "dev.himalaya.macos",
            tempWorkDir: tempDir
        )
        let hashes2 = try GitHubReleaseUpdater.computeBundleIntegrityManifest(at: stagedApp2)
        let validManifest2 = StagedUpdateManifest(
            release: makeSampleRelease(tag: "v0.5.3"),
            dmgSHA256: String(repeating: "c", count: 64),
            stagedAppRelativePath: "bundles/v0.5.3/Himalaya.app",
            criticalFileHashes: hashes2
        )
        let secondSwapped = await Self.runOffCooperativePool {
            GitHubReleaseUpdater.applyStagedUpdateSyncOnQuit(
                manifest: validManifest2,
                stagedAppURL: stagedApp2,
                stagingRootURL: stagingDir2,
                currentBundleURL: liveApp,
                currentVersionString: "0.5.2"
            )
        }
        #expect(!secondSwapped)
        let stillV052 = try String(contentsOf: liveApp.appendingPathComponent("Contents/Info.plist"), encoding: .utf8)
        #expect(stillV052.contains("<string>0.5.2</string>"))
        #expect(fm.fileExists(atPath: stagedApp2.path))

        // 1d. Relaunch swap targeting the already-swapped `liveApp` MUST throw swapScriptLaunchFailed without spawning
        let scriptsDir = tempDir.appendingPathComponent("scripts", isDirectory: true)
        await #expect(throws: GitHubReleaseUpdaterError.swapScriptLaunchFailed(
            "An atomic update swap is already in progress or completed for this application bundle"
        )) {
            _ = try await GitHubReleaseUpdater.scheduleStagedRelaunchSwap(
                manifest: validManifest2,
                stagedAppURL: stagedApp2,
                stagingRootURL: stagingDir2,
                currentBundleURL: liveApp,
                swapScriptsDirectoryURL: scriptsDir
            )
        }
        let leftoverScripts = (try? fm.contentsOfDirectory(atPath: scriptsDir.path)) ?? []
        #expect(leftoverScripts.isEmpty, "Blocked relaunch swap must not leave a swap script behind")

        // 2. Concurrent sync-on-quit swaps targeting a separate isolated `targetAppURL` must allow strictly 1 swap
        let concurrentLiveApp = tempDir.appendingPathComponent("ConcurrentHimalaya.app", isDirectory: true)
        try await makeSignedMinimalApp(
            at: concurrentLiveApp,
            version: "0.5.1",
            bundleIdentifier: "dev.himalaya.macos",
            tempWorkDir: tempDir
        )

        let raceDirA = tempDir.appendingPathComponent("race-a", isDirectory: true)
        let raceAppA = raceDirA.appendingPathComponent("bundles/v0.5.2/Himalaya.app", isDirectory: true)
        try fm.createDirectory(at: raceAppA.deletingLastPathComponent(), withIntermediateDirectories: true)
        try await makeSignedMinimalApp(at: raceAppA, version: "0.5.2", bundleIdentifier: "dev.himalaya.macos", tempWorkDir: tempDir)
        let raceManifestA = StagedUpdateManifest(
            release: makeSampleRelease(tag: "v0.5.2"),
            dmgSHA256: String(repeating: "d", count: 64),
            stagedAppRelativePath: "bundles/v0.5.2/Himalaya.app",
            criticalFileHashes: try GitHubReleaseUpdater.computeBundleIntegrityManifest(at: raceAppA)
        )

        let raceDirB = tempDir.appendingPathComponent("race-b", isDirectory: true)
        let raceAppB = raceDirB.appendingPathComponent("bundles/v0.5.3/Himalaya.app", isDirectory: true)
        try fm.createDirectory(at: raceAppB.deletingLastPathComponent(), withIntermediateDirectories: true)
        try await makeSignedMinimalApp(at: raceAppB, version: "0.5.3", bundleIdentifier: "dev.himalaya.macos", tempWorkDir: tempDir)
        let raceManifestB = StagedUpdateManifest(
            release: makeSampleRelease(tag: "v0.5.3"),
            dmgSHA256: String(repeating: "e", count: 64),
            stagedAppRelativePath: "bundles/v0.5.3/Himalaya.app",
            criticalFileHashes: try GitHubReleaseUpdater.computeBundleIntegrityManifest(at: raceAppB)
        )

        let candidates: [(StagedUpdateManifest, URL, URL)] = [
            (raceManifestA, raceAppA, raceDirA),
            (raceManifestB, raceAppB, raceDirB)
        ]

        let outcomes: [Bool] = await withCheckedContinuation { continuation in
            let startGate = DispatchSemaphore(value: 0)
            let resultsLock = OSAllocatedUnfairLock<[Bool]>(initialState: [])
            let group = DispatchGroup()

            for (manifest, appURL, rootURL) in candidates {
                group.enter()
                DispatchQueue.global(qos: .userInitiated).async {
                    defer { group.leave() }
                    startGate.wait()
                    let swapped = GitHubReleaseUpdater.applyStagedUpdateSyncOnQuit(
                        manifest: manifest,
                        stagedAppURL: appURL,
                        stagingRootURL: rootURL,
                        currentBundleURL: concurrentLiveApp,
                        currentVersionString: "0.5.1"
                    )
                    resultsLock.withLock { $0.append(swapped) }
                }
            }
            startGate.signal()
            startGate.signal()
            group.notify(queue: .global(qos: .userInitiated)) {
                continuation.resume(returning: resultsLock.withLock { $0 })
            }
        }
        #expect(outcomes.count == 2)
        #expect(outcomes.filter { $0 }.count == 1, "Expected exactly 1 concurrent swap to succeed, got \(outcomes)")
        #expect(outcomes.filter { !$0 }.count == 1, "Expected exactly 1 concurrent swap to be blocked, got \(outcomes)")
    }

    // MARK: - GitHubReleaseUpdater Security Hardening Contracts

    @Test("GitHubReleaseUpdater hardens symlink parents, PlugIns/Resources/FIFO/framework-symlink manifests, sha256Hex O_NOFOLLOW, and fail-closed missing currentBundleURL")
    func updaterSecurityHardeningContracts() async throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("himalaya-hardening-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        // 1. canPerformInPlaceSwap rejects parent directories containing symlinks (and direct symlink apps)
        let realAppsDir = tempDir.appendingPathComponent("RealApps", isDirectory: true)
        try fm.createDirectory(at: realAppsDir, withIntermediateDirectories: true)
        let symlinkAppsDir = tempDir.appendingPathComponent("SymlinkApps", isDirectory: true)
        try fm.createSymbolicLink(at: symlinkAppsDir, withDestinationURL: realAppsDir)

        #expect(GitHubReleaseUpdater.canPerformInPlaceSwap(for: realAppsDir.appendingPathComponent("Himalaya.app", isDirectory: true)))
        #expect(!GitHubReleaseUpdater.canPerformInPlaceSwap(for: symlinkAppsDir.appendingPathComponent("Himalaya.app", isDirectory: true)))

        let realAppForLink = realAppsDir.appendingPathComponent("Real.app", isDirectory: true)
        try fm.createDirectory(at: realAppForLink, withIntermediateDirectories: true)
        let directSymlinkApp = realAppsDir.appendingPathComponent("Linked.app", isDirectory: true)
        try fm.createSymbolicLink(at: directSymlinkApp, withDestinationURL: realAppForLink)
        #expect(!GitHubReleaseUpdater.canPerformInPlaceSwap(for: directSymlinkApp))

        // 2. computeBundleIntegrityManifest covers PlugIns & Resources/script.py, allows internal .framework symlinks, rejects FIFO & escaping symlinks
        let bundle = tempDir.appendingPathComponent("Hardened.app", isDirectory: true)
        let macOSDir = bundle.appendingPathComponent("Contents/MacOS", isDirectory: true)
        let resourcesDir = bundle.appendingPathComponent("Contents/Resources", isDirectory: true)
        let pluginsDir = bundle.appendingPathComponent("Contents/PlugIns/Extension.appex/Contents", isDirectory: true)
        let frameworkVerA = bundle.appendingPathComponent("Contents/Frameworks/Foo.framework/Versions/A", isDirectory: true)
        try fm.createDirectory(at: macOSDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: resourcesDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: pluginsDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: frameworkVerA, withIntermediateDirectories: true)

        try Data("<plist/>".utf8).write(to: bundle.appendingPathComponent("Contents/Info.plist"))
        try Data("bin".utf8).write(to: macOSDir.appendingPathComponent("Himalaya"))
        try Data("print('ok')\n".utf8).write(to: resourcesDir.appendingPathComponent("script.py"))
        try Data("<plist/>".utf8).write(to: pluginsDir.appendingPathComponent("Info.plist"))
        try Data("framework-bin".utf8).write(to: frameworkVerA.appendingPathComponent("Foo"))

        // Legal relative internal framework symlinks
        let currentLink = bundle.appendingPathComponent("Contents/Frameworks/Foo.framework/Versions/Current")
        try fm.createSymbolicLink(atPath: currentLink.path, withDestinationPath: "A")
        let topFrameworkLink = bundle.appendingPathComponent("Contents/Frameworks/Foo.framework/Foo")
        try fm.createSymbolicLink(atPath: topFrameworkLink.path, withDestinationPath: "Versions/Current/Foo")

        let hashes = try GitHubReleaseUpdater.computeBundleIntegrityManifest(at: bundle)
        #expect(hashes["Contents/PlugIns/Extension.appex/Contents/Info.plist"] != nil)
        #expect(hashes["Contents/Resources/script.py"] != nil)
        #expect(hashes["Contents/Frameworks/Foo.framework/Versions/Current"]?.hasPrefix("symlink:") == true)
        #expect(hashes["Contents/Frameworks/Foo.framework/Foo"]?.hasPrefix("symlink:") == true)
        try GitHubReleaseUpdater.verifyBundleIntegrityManifest(hashes, at: bundle)

        // Modifying script.py or PlugIns file is caught immediately
        try Data("print('tampered')\n".utf8).write(to: resourcesDir.appendingPathComponent("script.py"))
        #expect {
            try GitHubReleaseUpdater.verifyBundleIntegrityManifest(hashes, at: bundle)
        } throws: { error in
            if case GitHubReleaseUpdaterError.checksumVerificationFailed = error { return true }
            return false
        }
        try Data("print('ok')\n".utf8).write(to: resourcesDir.appendingPathComponent("script.py"))

        // Reject FIFO (non-regular file) via mkfifo
        let fifoURL = resourcesDir.appendingPathComponent("evil.fifo")
        #expect(Darwin.mkfifo(fifoURL.path, 0o600) == 0)
        #expect {
            _ = try GitHubReleaseUpdater.computeBundleIntegrityManifest(at: bundle)
        } throws: { error in
            if case GitHubReleaseUpdaterError.checksumVerificationFailed = error { return true }
            return false
        }
        // Also verify sha256Hex rejects FIFO
        #expect {
            _ = try GitHubReleaseUpdater.sha256Hex(ofFileAt: fifoURL)
        } throws: { error in
            if case GitHubReleaseUpdaterError.checksumVerificationFailed = error { return true }
            return false
        }
        try fm.removeItem(at: fifoURL)

        // Reject relative symlink escaping out of .framework
        let escapeLink = bundle.appendingPathComponent("Contents/Frameworks/Foo.framework/Escape")
        try fm.createSymbolicLink(atPath: escapeLink.path, withDestinationPath: "../../Info.plist")
        #expect {
            _ = try GitHubReleaseUpdater.computeBundleIntegrityManifest(at: bundle)
        } throws: { error in
            if case GitHubReleaseUpdaterError.checksumVerificationFailed = error { return true }
            return false
        }
        try fm.removeItem(at: escapeLink)

        // Reject absolute symlink inside .framework
        let absLink = bundle.appendingPathComponent("Contents/Frameworks/Foo.framework/Abs")
        try fm.createSymbolicLink(atPath: absLink.path, withDestinationPath: "/etc/hosts")
        #expect {
            _ = try GitHubReleaseUpdater.computeBundleIntegrityManifest(at: bundle)
        } throws: { error in
            if case GitHubReleaseUpdaterError.checksumVerificationFailed = error { return true }
            return false
        }
        try fm.removeItem(at: absLink)

        // Reject top-level symlink directly under Contents/Frameworks (not enclosed by a .framework)
        let looseFrameworkLink = bundle.appendingPathComponent("Contents/Frameworks/libevil.dylib")
        try fm.createSymbolicLink(atPath: looseFrameworkLink.path, withDestinationPath: "Foo.framework/Versions/A/Foo")
        #expect {
            _ = try GitHubReleaseUpdater.computeBundleIntegrityManifest(at: bundle)
        } throws: { error in
            if case GitHubReleaseUpdaterError.checksumVerificationFailed = error { return true }
            return false
        }
        try fm.removeItem(at: looseFrameworkLink)

        // 3. sha256Hex rejects symlink paths fail-closed (O_NOFOLLOW / symlink guard)
        let realFile = tempDir.appendingPathComponent("real-data.bin")
        try Data("hello-sha".utf8).write(to: realFile)
        let symlinkFile = tempDir.appendingPathComponent("link-data.bin")
        try fm.createSymbolicLink(at: symlinkFile, withDestinationURL: realFile)
        #expect {
            _ = try GitHubReleaseUpdater.sha256Hex(ofFileAt: symlinkFile)
        } throws: { error in
            if case GitHubReleaseUpdaterError.checksumVerificationFailed = error { return true }
            return false
        }

        // 4. verifyCodeSignature / extractSigningMetadata fail-closed when currentBundleURL is missing or unsigned
        let signedCandidate = tempDir.appendingPathComponent("SignedCandidate.app", isDirectory: true)
        try await makeSignedMinimalApp(
            at: signedCandidate,
            version: "0.5.2",
            bundleIdentifier: "dev.himalaya.macos",
            tempWorkDir: tempDir
        )
        let candidateHashes = try GitHubReleaseUpdater.computeBundleIntegrityManifest(at: signedCandidate)
        let candidateManifest = StagedUpdateManifest(
            release: makeSampleRelease(tag: "v0.5.2"),
            dmgSHA256: String(repeating: "d", count: 64),
            criticalFileHashes: candidateHashes
        )
        let missingCurrentBundle = tempDir.appendingPathComponent("DoesNotExist.app", isDirectory: true)
        await #expect {
            try await GitHubReleaseUpdater.verifyStagedBundleBeforeApply(
                manifest: candidateManifest,
                stagedAppURL: signedCandidate,
                currentBundleURL: missingCurrentBundle
            )
        } throws: { error in
            if case GitHubReleaseUpdaterError.codeSignatureVerificationFailed = error { return true }
            return false
        }

        let unsignedCurrentBundle = tempDir.appendingPathComponent("UnsignedCurrent.app", isDirectory: true)
        try fm.createDirectory(at: unsignedCurrentBundle.appendingPathComponent("Contents/MacOS", isDirectory: true), withIntermediateDirectories: true)
        try Data("<plist/>".utf8).write(to: unsignedCurrentBundle.appendingPathComponent("Contents/Info.plist"))
        await #expect {
            try await GitHubReleaseUpdater.verifyStagedBundleBeforeApply(
                manifest: candidateManifest,
                stagedAppURL: signedCandidate,
                currentBundleURL: unsignedCurrentBundle
            )
        } throws: { error in
            if case GitHubReleaseUpdaterError.codeSignatureVerificationFailed = error { return true }
            return false
        }
    }

    // MARK: - AppUpdateService (ETag 304, RateLimit Backoff, Stale Staging Cleanup)

    @Test("AppUpdateService supports ETag 304 caching, 403/429 backoff, and stale staged bundle cleanup")
    func updateServiceETagBackoffAndHydration() async throws {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("himalaya-updatesvc-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempRoot) }

        let paths = AppSupportPaths(rootURL: tempRoot)
        try paths.ensureBaseDirectories()

        let releaseJSON = """
        {
          "tag_name": "v0.5.2",
          "name": "Himalaya v0.5.2",
          "body": "Notes",
          "html_url": "https://github.com/admax12959/Himalaya/releases/tag/v0.5.2",
          "assets": [
            {
              "name": "Himalaya-v0.5.2-macos-arm64.dmg",
              "browser_download_url": "https://github.com/admax12959/Himalaya/releases/download/v0.5.2/Himalaya-v0.5.2-macos-arm64.dmg",
              "size": 1024
            },
            {
              "name": "Himalaya-v0.5.2-macos-arm64.dmg.sha256",
              "browser_download_url": "https://github.com/admax12959/Himalaya/releases/download/v0.5.2/Himalaya-v0.5.2-macos-arm64.dmg.sha256",
              "size": 90
            }
          ]
        }
        """

        actor StubCounter {
            var callIndex = 0
            var receivedIfNoneMatch: [String?] = []

            func record(ifNoneMatch: String?) -> Int {
                let idx = callIndex
                callIndex += 1
                receivedIfNoneMatch.append(ifNoneMatch)
                return idx
            }

            func ifNoneMatch(at index: Int) -> String? {
                receivedIfNoneMatch[index]
            }
        }
        let counter = StubCounter()

        let service = AppUpdateService(
            paths: paths,
            architecture: "arm64",
            checkInterval: 3600,
            defaultBackoffInterval: 600
        ) { request, _, _ in
            let idx = await counter.record(ifNoneMatch: request.value(forHTTPHeaderField: "If-None-Match"))

            switch idx {
            case 0:
                return HTTPByteResponse(statusCode: 200, etag: "W/\"etag-052\"", data: Data(releaseJSON.utf8))
            case 1:
                return HTTPByteResponse(statusCode: 304, etag: "W/\"etag-052\"", data: Data())
            default:
                return HTTPByteResponse(statusCode: 403, etag: nil, data: Data(), retryAfterSeconds: 1800)
            }
        }

        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        // Call 0: 200 OK -> available v0.5.2, persists ETag
        let res0 = try await service.checkForUpdate(currentVersionString: "0.5.1", route: .direct, now: t0)
        guard case .available(let rel0) = res0 else {
            Issue.record("Expected available update on 200 OK")
            return
        }
        #expect(rel0.tagName == "v0.5.2")
        #expect(await !service.isAutomaticCheckDue(now: t0.addingTimeInterval(100)))
        #expect(await service.isAutomaticCheckDue(now: t0.addingTimeInterval(3601)))

        // Call 1: 304 Not Modified -> sends If-None-Match, reuses cached release without quota loss
        let res1 = try await service.checkForUpdate(currentVersionString: "0.5.1", route: .direct, now: t0.addingTimeInterval(4000))
        guard case .available(let rel1) = res1 else {
            Issue.record("Expected cached available update on 304 Not Modified")
            return
        }
        #expect(rel1.tagName == "v0.5.2")
        #expect(await counter.ifNoneMatch(at: 0) == nil)
        #expect(await counter.ifNoneMatch(at: 1) == "W/\"etag-052\"")

        // Call 2: 403 Rate Limited -> records backoff until t + 1800s
        let t2 = t0.addingTimeInterval(8000)
        await #expect(throws: GitHubReleaseUpdaterError.rateLimited(retryAfterSeconds: 1800)) {
            _ = try await service.checkForUpdate(currentVersionString: "0.5.1", route: .direct, now: t2)
        }
        #expect(await !service.isAutomaticCheckDue(now: t2.addingTimeInterval(900)))
        #expect(await service.isAutomaticCheckDue(now: t2.addingTimeInterval(1801)))

        // Cold-start hydration purges stale staged bundle when currentVersion >= stagedVersion
        let stagedApp = paths.updateStagingDirectoryURL.appendingPathComponent("Himalaya.app", isDirectory: true)
        try fm.createDirectory(at: stagedApp.appendingPathComponent("Contents/MacOS", isDirectory: true), withIntermediateDirectories: true)
        try Data("<plist/>".utf8).write(to: stagedApp.appendingPathComponent("Contents/Info.plist"))
        try Data("bin".utf8).write(to: stagedApp.appendingPathComponent("Contents/MacOS/Himalaya"))
        let hashes = try GitHubReleaseUpdater.computeBundleIntegrityManifest(at: stagedApp)
        let manifest = StagedUpdateManifest(
            release: makeSampleRelease(tag: "v0.5.2"),
            dmgSHA256: String(repeating: "b", count: 64),
            criticalFileHashes: hashes
        )
        try AtomicFileStore.writeJSON(manifest, to: paths.updateStagedManifestURL, permissions: 0o600)

        // Create an orphaned crashed work-* directory and verify cold-start hydration sweeps it
        let orphanWorkDir = paths.updateStagingDirectoryURL.appendingPathComponent("work-crashed-1234", isDirectory: true)
        try fm.createDirectory(at: orphanWorkDir, withIntermediateDirectories: true)
        try Data("partial".utf8).write(to: orphanWorkDir.appendingPathComponent("partial.dmg"))

        let hydratedNewer = await service.hydrateAndCleanup(currentVersionString: "0.5.1", now: t2)
        #expect(hydratedNewer.stagedManifest?.release.tagName == "v0.5.2")
        #expect(!fm.fileExists(atPath: orphanWorkDir.path))

        // Path traversal in stagedAppRelativePath must be rejected and purged fail-closed
        let traversalManifest = StagedUpdateManifest(
            release: makeSampleRelease(tag: "v0.5.3"),
            dmgSHA256: String(repeating: "c", count: 64),
            stagedAppRelativePath: "../../escape.app",
            criticalFileHashes: hashes
        )
        try AtomicFileStore.writeJSON(traversalManifest, to: paths.updateStagedManifestURL, permissions: 0o600)
        let hydratedTraversal = await service.hydrateAndCleanup(currentVersionString: "0.5.1", now: t2)
        #expect(hydratedTraversal.stagedManifest == nil)
        #expect(!fm.fileExists(atPath: paths.updateStagingDirectoryURL.path))

        // Restore valid manifest to verify obsolete version cleanup (currentVersion >= stagedVersion)
        try fm.createDirectory(at: stagedApp.appendingPathComponent("Contents/MacOS", isDirectory: true), withIntermediateDirectories: true)
        try Data("<plist/>".utf8).write(to: stagedApp.appendingPathComponent("Contents/Info.plist"))
        try Data("bin".utf8).write(to: stagedApp.appendingPathComponent("Contents/MacOS/Himalaya"))
        try AtomicFileStore.writeJSON(manifest, to: paths.updateStagedManifestURL, permissions: 0o600)
        let hydratedObsolete = await service.hydrateAndCleanup(currentVersionString: "0.5.2", now: t2)
        #expect(hydratedObsolete.stagedManifest == nil)
        #expect(!fm.fileExists(atPath: paths.updateStagingDirectoryURL.path))
    }

    @Test("AppUpdateService handles network/500/429 backoff, uncached 304, corrupted cache recovery, download backoff helpers, and hydration edge cases")
    func updateServiceErrorAndRecoveryContracts() async throws {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("himalaya-updatesvc-err-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempRoot) }

        let paths = AppSupportPaths(rootURL: tempRoot)
        try paths.ensureBaseDirectories()

        let releaseJSON = """
        {
          "tag_name": "v0.5.4",
          "name": "Himalaya v0.5.4",
          "body": "Release notes",
          "html_url": "https://github.com/admax12959/Himalaya/releases/tag/v0.5.4",
          "assets": [
            {
              "name": "Himalaya-v0.5.4-macos-arm64.dmg",
              "browser_download_url": "https://github.com/admax12959/Himalaya/releases/download/v0.5.4/Himalaya-v0.5.4-macos-arm64.dmg",
              "size": 2048
            },
            {
              "name": "Himalaya-v0.5.4-macos-arm64.dmg.sha256",
              "browser_download_url": "https://github.com/admax12959/Himalaya/releases/download/v0.5.4/Himalaya-v0.5.4-macos-arm64.dmg.sha256",
              "size": 90
            }
          ]
        }
        """

        let t0 = Date(timeIntervalSince1970: 1_750_000_000)

        // 1. Transport throws network error -> writes 30-minute default backoff
        let netErrService = AppUpdateService(
            paths: paths,
            architecture: "arm64"
        ) { _, _, _ in
            throw HTTPClientError.networkFailed("simulated connection reset")
        }
        await #expect {
            _ = try await netErrService.checkForUpdate(currentVersionString: "0.5.1", route: .direct, now: t0)
        } throws: { error in
            if case GitHubReleaseUpdaterError.networkFailed(let detail) = error {
                return detail.contains("simulated connection reset")
            }
            return false
        }
        #expect(await !netErrService.isBackoffElapsed(now: t0.addingTimeInterval(29 * 60)))
        #expect(await !netErrService.isAutomaticCheckDue(now: t0.addingTimeInterval(29 * 60)))
        #expect(await netErrService.isBackoffElapsed(now: t0.addingTimeInterval(30 * 60)))

        // 2. HTTP 500 -> writes 30-minute default backoff
        let t1 = t0.addingTimeInterval(4000)
        let http500Service = AppUpdateService(
            paths: paths,
            architecture: "arm64"
        ) { _, _, _ in
            HTTPByteResponse(statusCode: 500, etag: nil, data: Data("internal error".utf8))
        }
        await #expect {
            _ = try await http500Service.checkForUpdate(currentVersionString: "0.5.1", route: .direct, now: t1)
        } throws: { error in
            if case GitHubReleaseUpdaterError.networkFailed(let detail) = error {
                return detail.contains("500")
            }
            return false
        }
        #expect(await !http500Service.isBackoffElapsed(now: t1.addingTimeInterval(1799)))
        #expect(await http500Service.isBackoffElapsed(now: t1.addingTimeInterval(1800)))

        // 3. HTTP 429 with X-RateLimit-Reset -> writes exact backoff from reset epoch
        let t2 = t1.addingTimeInterval(4000)
        let resetEpoch = t2.timeIntervalSince1970 + 1234
        let rate429Service = AppUpdateService(
            paths: paths,
            architecture: "arm64"
        ) { _, _, _ in
            HTTPByteResponse(statusCode: 429, etag: nil, data: Data(), retryAfterSeconds: nil, rateLimitResetEpoch: resetEpoch)
        }
        await #expect {
            _ = try await rate429Service.checkForUpdate(currentVersionString: "0.5.1", route: .direct, now: t2)
        } throws: { error in
            if case GitHubReleaseUpdaterError.rateLimited(let retry) = error, let retry {
                return abs(retry - 1234) < 1.0
            }
            return false
        }
        #expect(await !rate429Service.isBackoffElapsed(now: t2.addingTimeInterval(1233)))
        #expect(await rate429Service.isBackoffElapsed(now: t2.addingTimeInterval(1235)))

        // 4. recordDownloadFailureBackoff / isBackoffElapsed / clearBackoff persistence
        let t3 = t2.addingTimeInterval(4000)
        await rate429Service.recordDownloadFailureBackoff(backoffSeconds: 900, now: t3)
        #expect(await !rate429Service.isBackoffElapsed(now: t3.addingTimeInterval(899)))
        #expect(await rate429Service.isBackoffElapsed(now: t3.addingTimeInterval(900)))

        // Fresh AppUpdateService instance reading the same persisted cache honors the backoff
        let reloadedService = AppUpdateService(paths: paths, architecture: "arm64") { _, _, _ in
            HTTPByteResponse(statusCode: 200, etag: "\"v054\"", data: Data(releaseJSON.utf8))
        }
        #expect(await !reloadedService.isBackoffElapsed(now: t3.addingTimeInterval(500)))
        await reloadedService.clearBackoff(now: t3.addingTimeInterval(500))
        #expect(await reloadedService.isBackoffElapsed(now: t3.addingTimeInterval(500)))

        // 5. Uncached HTTP 304 -> fails closed with networkFailed
        try? fm.removeItem(at: paths.updateCacheURL)
        let uncached304Service = AppUpdateService(
            paths: paths,
            architecture: "arm64"
        ) { _, _, _ in
            HTTPByteResponse(statusCode: 304, etag: nil, data: Data())
        }
        await #expect {
            _ = try await uncached304Service.checkForUpdate(currentVersionString: "0.5.1", route: .direct, now: t3)
        } throws: { error in
            if case GitHubReleaseUpdaterError.networkFailed(let detail) = error {
                return detail.contains("304")
            }
            return false
        }

        // 6. Corrupted release-cache.json -> fault-tolerant recovery
        try Data("{corrupted-json!!!".utf8).write(to: paths.updateCacheURL)
        let recoveryService = AppUpdateService(
            paths: paths,
            architecture: "arm64"
        ) { _, _, _ in
            HTTPByteResponse(statusCode: 200, etag: "\"recovered\"", data: Data(releaseJSON.utf8))
        }
        let recoveredHydration = await recoveryService.hydrateAndCleanup(currentVersionString: "0.5.1", now: t3)
        #expect(recoveredHydration.lastCheckedAt == nil)
        #expect(await recoveryService.isAutomaticCheckDue(now: t3))
        let recoveredRes = try await recoveryService.checkForUpdate(currentVersionString: "0.5.1", route: .direct, now: t3)
        if case .available(let rel) = recoveredRes {
            #expect(rel.tagName == "v0.5.4")
        } else {
            Issue.record("Expected available release after corrupted cache recovery")
        }

        // 7. hydrateAndCleanup: reads & consumes last-swap-error.txt once
        try AtomicFileStore.writeAtomically(
            Data("Updated app failed to launch; rolled back to previous version\n".utf8),
            to: paths.updateLastSwapErrorURL,
            permissions: 0o600
        )
        let consumedOnce = await recoveryService.hydrateAndCleanup(currentVersionString: "0.5.1", now: t3)
        #expect(consumedOnce.lastSwapError == "Updated app failed to launch; rolled back to previous version")
        #expect(!fm.fileExists(atPath: paths.updateLastSwapErrorURL.path))
        let consumedTwice = await recoveryService.hydrateAndCleanup(currentVersionString: "0.5.1", now: t3)
        #expect(consumedTwice.lastSwapError == nil)

        // 8. hydrateAndCleanup: residual staged/Himalaya.app without staged-manifest.json is swept automatically
        let residualApp = paths.updateStagingDirectoryURL.appendingPathComponent("Himalaya.app", isDirectory: true)
        try fm.createDirectory(at: residualApp.appendingPathComponent("Contents/MacOS", isDirectory: true), withIntermediateDirectories: true)
        try Data("orphan".utf8).write(to: residualApp.appendingPathComponent("Contents/MacOS/Himalaya"))
        let sweptResidual = await recoveryService.hydrateAndCleanup(currentVersionString: "0.5.1", now: t3)
        #expect(sweptResidual.stagedManifest == nil)
        #expect(!fm.fileExists(atPath: paths.updateStagingDirectoryURL.path))

        // 9. hydrateAndCleanup: versioned bundles/v0.5.2-xxx/Himalaya.app hydrates cleanly when target is writable,
        //    and does NOT hydrate when currentBundleURL is non-writable (e.g. /Volumes/...)
        let versionedRel = "bundles/v0.5.2-abc123/Himalaya.app"
        let versionedApp = paths.updateStagingDirectoryURL.appendingPathComponent(versionedRel, isDirectory: true)
        try fm.createDirectory(at: versionedApp.appendingPathComponent("Contents/MacOS", isDirectory: true), withIntermediateDirectories: true)
        try Data("<plist/>".utf8).write(to: versionedApp.appendingPathComponent("Contents/Info.plist"))
        try Data("bin-v052".utf8).write(to: versionedApp.appendingPathComponent("Contents/MacOS/Himalaya"))
        let versionedHashes = try GitHubReleaseUpdater.computeBundleIntegrityManifest(at: versionedApp)
        let versionedManifest = StagedUpdateManifest(
            release: makeSampleRelease(tag: "v0.5.2"),
            dmgSHA256: String(repeating: "e", count: 64),
            stagedAppRelativePath: versionedRel,
            criticalFileHashes: versionedHashes
        )
        try AtomicFileStore.writeJSON(versionedManifest, to: paths.updateStagedManifestURL, permissions: 0o600)

        // Non-swappable /Volumes path skips hydration without destroying staging
        let nonWritableHydrated = await recoveryService.hydrateAndCleanup(
            currentVersionString: "0.5.1",
            currentBundleURL: URL(fileURLWithPath: "/Volumes/Himalaya/Himalaya.app"),
            now: t3
        )
        #expect(nonWritableHydrated.stagedManifest == nil)
        #expect(nonWritableHydrated.stagedAppURL == nil)
        #expect(fm.fileExists(atPath: versionedApp.path))

        // Writable target hydrates versioned bundle cleanly
        let writableBundle = tempRoot.appendingPathComponent("Himalaya.app", isDirectory: true)
        let versionedHydrated = await recoveryService.hydrateAndCleanup(
            currentVersionString: "0.5.1",
            currentBundleURL: writableBundle,
            now: t3
        )
        #expect(versionedHydrated.stagedManifest?.release.tagName == "v0.5.2")
        #expect(versionedHydrated.stagedAppURL == versionedApp.standardizedFileURL)

        // 10. Expired swap scripts (> 5 min) are swept while recent scripts survive
        let expiredScript = paths.updateSwapScriptsDirectoryURL.appendingPathComponent("swap-old.sh")
        let freshScript = paths.updateSwapScriptsDirectoryURL.appendingPathComponent("swap-fresh.sh")
        try Data("#!/bin/sh\n".utf8).write(to: expiredScript)
        try Data("#!/bin/sh\n".utf8).write(to: freshScript)
        try fm.setAttributes([.modificationDate: t3.addingTimeInterval(-600)], ofItemAtPath: expiredScript.path)
        try fm.setAttributes([.modificationDate: t3.addingTimeInterval(-60)], ofItemAtPath: freshScript.path)
        _ = await recoveryService.hydrateAndCleanup(currentVersionString: "0.5.1", currentBundleURL: writableBundle, now: t3)
        #expect(!fm.fileExists(atPath: expiredScript.path))

        // 11. hydrateAndCleanup inspects recent last-swap.log failure/timeout diagnostics without false positives
        let timeoutSwapLog = """
        [2026-12-08T07:00:00Z] [himalaya-swap] Starting atomic swap for PID=99999 target=/Applications/Himalaya.app
        [2026-12-08T07:00:30Z] [himalaya-swap] Timed out after 30s waiting for PID=99999 to exit; preserving staged update and aborting
        """
        try AtomicFileStore.writeAtomically(Data(timeoutSwapLog.utf8), to: paths.updateLastSwapLogURL, permissions: 0o600)
        try fm.setAttributes([.modificationDate: t3.addingTimeInterval(-120)], ofItemAtPath: paths.updateLastSwapLogURL.path)
        let diagTimeout = await recoveryService.hydrateAndCleanup(currentVersionString: "0.5.1", currentBundleURL: writableBundle, now: t3)
        #expect(diagTimeout.lastSwapLogDiagnostic?.contains("Timed out after 30s") == true)

        // recover_and_fail ERROR: lines are detected even without "failed"/"Timed out" substrings
        let errorOnlySwapLog = """
        [2026-12-08T07:02:00Z] [himalaya-swap] Starting atomic swap for PID=99999 target=/Applications/Himalaya.app
        [2026-12-08T07:02:01Z] [himalaya-swap] ERROR: Unexpected rollback trigger
        """
        try AtomicFileStore.writeAtomically(Data(errorOnlySwapLog.utf8), to: paths.updateLastSwapLogURL, permissions: 0o600)
        try fm.setAttributes([.modificationDate: t3.addingTimeInterval(-90)], ofItemAtPath: paths.updateLastSwapLogURL.path)
        let diagErrorOnly = await recoveryService.hydrateAndCleanup(currentVersionString: "0.5.1", currentBundleURL: writableBundle, now: t3)
        #expect(diagErrorOnly.lastSwapLogDiagnostic?.contains("ERROR: Unexpected rollback trigger") == true)

        // Stale (>24h) failure log is ignored
        try fm.setAttributes([.modificationDate: t3.addingTimeInterval(-90_000)], ofItemAtPath: paths.updateLastSwapLogURL.path)
        let diagStale = await recoveryService.hydrateAndCleanup(currentVersionString: "0.5.1", currentBundleURL: writableBundle, now: t3)
        #expect(diagStale.lastSwapLogDiagnostic == nil)

        // Successful latest swap session supersedes any earlier failure in the same log file
        let recoveredSwapLog = timeoutSwapLog + """
        \n[2026-12-08T07:05:00Z] [himalaya-swap] Starting atomic swap for PID=100000 target=/Applications/Himalaya.app
        [2026-12-08T07:05:01Z] [himalaya-swap] Updated app launched successfully; waiting 2s before cleanup
        """
        try AtomicFileStore.writeAtomically(Data(recoveredSwapLog.utf8), to: paths.updateLastSwapLogURL, permissions: 0o600)
        try fm.setAttributes([.modificationDate: t3.addingTimeInterval(-30)], ofItemAtPath: paths.updateLastSwapLogURL.path)
        let diagRecovered = await recoveryService.hydrateAndCleanup(currentVersionString: "0.5.1", currentBundleURL: writableBundle, now: t3)
        #expect(diagRecovered.lastSwapLogDiagnostic == nil)
        #expect(fm.fileExists(atPath: freshScript.path))
    }

    // MARK: - Chunked Streaming File Download Contract (`ProxyAwareHTTPClient.downloadFileLimited`)

    @Test("ProxyAwareHTTPClient.downloadFileLimited streams chunks with single-pass SHA-256 and cleans up on error or overflow")
    func chunkedFileDownloadLimitedContracts() async throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("himalaya-dl-test-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [UpdaterDownloadStubProtocol.self]
        let session = URLSession(configuration: config, delegate: HTTPSOnlyRedirectDelegate(allowedHosts: GitHubReleaseUpdater.allowedGitHubHosts), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        // 1. 200 OK multi-chunk download computes exact single-pass SHA-256
        let okURL = tempDir.appendingPathComponent("ok.dmg")
        let okReq = URLRequest(url: URL(string: "https://objects.githubusercontent.com/ok.dmg")!)
        let dlResult = try await ProxyAwareHTTPClient.downloadFileLimited(
            request: okReq,
            to: okURL,
            using: session,
            allowedHosts: GitHubReleaseUpdater.allowedGitHubHosts,
            expectedAssetSize: Int64(UpdaterDownloadStubProtocol.okPayload.count),
            maxBytes: 1_000_000
        )
        let expectedHash = SHA256.hash(data: UpdaterDownloadStubProtocol.okPayload)
            .map { String(format: "%02x", $0) }
            .joined()
        #expect(dlResult.statusCode == 200)
        #expect(dlResult.bytesWritten == Int64(UpdaterDownloadStubProtocol.okPayload.count))
        #expect(dlResult.sha256Hex == expectedHash)
        #expect(try Data(contentsOf: okURL) == UpdaterDownloadStubProtocol.okPayload)

        // 2. Exceeding maxBytes mid-stream aborts fail-closed and deletes partial file
        let overflowURL = tempDir.appendingPathComponent("overflow.dmg")
        await #expect(throws: HTTPClientError.responseTooLarge(limit: 1024)) {
            _ = try await ProxyAwareHTTPClient.downloadFileLimited(
                request: okReq,
                to: overflowURL,
                using: session,
                allowedHosts: GitHubReleaseUpdater.allowedGitHubHosts,
                maxBytes: 1024
            )
        }
        #expect(!fm.fileExists(atPath: overflowURL.path))

        // 3. Non-2xx status fails closed and removes pre-created destination file
        let errURL = tempDir.appendingPathComponent("err.dmg")
        let errReq = URLRequest(url: URL(string: "https://objects.githubusercontent.com/server-error.dmg")!)
        await #expect {
            _ = try await ProxyAwareHTTPClient.downloadFileLimited(
                request: errReq,
                to: errURL,
                using: session,
                allowedHosts: GitHubReleaseUpdater.allowedGitHubHosts,
                maxBytes: 1_000_000
            )
        } throws: { error in
            if case HTTPClientError.networkFailed(let detail) = error {
                return detail.contains("503")
            }
            return false
        }
        #expect(!fm.fileExists(atPath: errURL.path))

        // 4. Untrusted host rejected before issuing any network request
        let untrustedURL = tempDir.appendingPathComponent("untrusted.dmg")
        let untrustedReq = URLRequest(url: URL(string: "https://evil.example.com/payload.dmg")!)
        await #expect(throws: HTTPClientError.insecureURL("https://evil.example.com/payload.dmg")) {
            _ = try await ProxyAwareHTTPClient.downloadFileLimited(
                request: untrustedReq,
                to: untrustedURL,
                using: session,
                allowedHosts: GitHubReleaseUpdater.allowedGitHubHosts,
                maxBytes: 1_000_000
            )
        }
        #expect(!fm.fileExists(atPath: untrustedURL.path))
    }

    @Test("ProxyAwareHTTPClient reports indeterminate & throttled determinate progress, rejects disallowed 302 redirects, cleans up on Task.cancel, and blocks symlink destinations")
    func proxyAwareHTTPClientProgressRedirectCancelAndSymlinkContracts() async throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("himalaya-http-adv-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [UpdaterAdvancedHTTPStubProtocol.self]
        let session = URLSession(
            configuration: config,
            delegate: HTTPSOnlyRedirectDelegate(allowedHosts: GitHubReleaseUpdater.allowedGitHubHosts),
            delegateQueue: nil
        )
        defer { session.finishTasksAndInvalidate() }

        // 1. Unknown Content-Length + expectedAssetSize == 0 -> periodic indeterminate callbacks with real receivedBytes (never frozen at 0%)
        let indeterminateRecorder = OSAllocatedUnfairLock<[HTTPFileDownloadProgress]>(initialState: [])
        let indeterminateDest = tempDir.appendingPathComponent("indeterminate.dmg")
        let indeterminateReq = URLRequest(url: URL(string: "https://objects.githubusercontent.com/adv-indeterminate.dmg")!)
        let indeterminateResult = try await ProxyAwareHTTPClient.downloadFileLimited(
            request: indeterminateReq,
            to: indeterminateDest,
            using: session,
            allowedHosts: GitHubReleaseUpdater.allowedGitHubHosts,
            expectedAssetSize: 0,
            maxBytes: 4 * 1024 * 1024
        ) { progress in
            indeterminateRecorder.withLock { $0.append(progress) }
        }
        #expect(indeterminateResult.bytesWritten == Int64(UpdaterAdvancedHTTPStubProtocol.indeterminateTotalBytes))
        let indetSnapshots = indeterminateRecorder.withLock { $0 }
        #expect(indetSnapshots.count >= 3, "Expected multiple indeterminate progress callbacks, got \(indetSnapshots.count)")
        var lastBytes: Int64 = 0
        for snap in indetSnapshots {
            #expect(snap.expectedBytes == nil)
            #expect(snap.fraction == nil)
            #expect(snap.receivedBytes > lastBytes)
            lastBytes = snap.receivedBytes
        }

        // 2. Known Content-Length with 60 sub-1% + step chunks -> monotonic and throttled (step >= 0.01)
        let determinateRecorder = OSAllocatedUnfairLock<[HTTPFileDownloadProgress]>(initialState: [])
        let determinateDest = tempDir.appendingPathComponent("determinate.dmg")
        let determinateReq = URLRequest(url: URL(string: "https://objects.githubusercontent.com/adv-determinate.dmg")!)
        let determinateResult = try await ProxyAwareHTTPClient.downloadFileLimited(
            request: determinateReq,
            to: determinateDest,
            using: session,
            allowedHosts: GitHubReleaseUpdater.allowedGitHubHosts,
            expectedAssetSize: 0,
            maxBytes: 4 * 1024 * 1024
        ) { progress in
            determinateRecorder.withLock { $0.append(progress) }
        }
        #expect(determinateResult.bytesWritten == Int64(UpdaterAdvancedHTTPStubProtocol.determinateTotalBytes))
        let detSnapshots = determinateRecorder.withLock { $0 }
        #expect(
            detSnapshots.count >= 5 && detSnapshots.count <= 25,
            "Expected throttled callbacks (5...25 out of 60 chunks), got \(detSnapshots.count)"
        )
        var prevFraction = 0.0
        for snap in detSnapshots {
            #expect(snap.expectedBytes == Int64(UpdaterAdvancedHTTPStubProtocol.determinateTotalBytes))
            let frac = try #require(snap.fraction)
            #expect(frac > prevFraction)
            #expect(frac <= 0.999)
            prevFraction = frac
        }

        // 3. 302 redirect to non-allowlisted host (https://evil.example.com/x.dmg) or insecure scheme (http://github.com/x.dmg)
        //    MUST throw HTTPClientError.insecureURL immediately for both fetchBytesLimited and downloadFileLimited, leaving no partial file
        let evilRedirectReq = URLRequest(url: URL(string: "https://github.com/adv-redirect-evil.dmg")!)
        await #expect(throws: HTTPClientError.insecureURL("https://evil.example.com/x.dmg")) {
            _ = try await ProxyAwareHTTPClient.fetchBytesLimited(
                request: evilRedirectReq,
                using: session,
                allowedHosts: GitHubReleaseUpdater.allowedGitHubHosts,
                maxBytes: 1_000_000
            )
        }
        let evilRedirectFile = tempDir.appendingPathComponent("evil-redirect.dmg")
        await #expect(throws: HTTPClientError.insecureURL("https://evil.example.com/x.dmg")) {
            _ = try await ProxyAwareHTTPClient.downloadFileLimited(
                request: evilRedirectReq,
                to: evilRedirectFile,
                using: session,
                allowedHosts: GitHubReleaseUpdater.allowedGitHubHosts,
                maxBytes: 1_000_000
            )
        }
        #expect(!fm.fileExists(atPath: evilRedirectFile.path))

        let httpRedirectReq = URLRequest(url: URL(string: "https://github.com/adv-redirect-http.dmg")!)
        await #expect(throws: HTTPClientError.insecureURL("http://github.com/x.dmg")) {
            _ = try await ProxyAwareHTTPClient.fetchBytesLimited(
                request: httpRedirectReq,
                using: session,
                allowedHosts: GitHubReleaseUpdater.allowedGitHubHosts,
                maxBytes: 1_000_000
            )
        }
        let httpRedirectFile = tempDir.appendingPathComponent("http-redirect.dmg")
        await #expect(throws: HTTPClientError.insecureURL("http://github.com/x.dmg")) {
            _ = try await ProxyAwareHTTPClient.downloadFileLimited(
                request: httpRedirectReq,
                to: httpRedirectFile,
                using: session,
                allowedHosts: GitHubReleaseUpdater.allowedGitHubHosts,
                maxBytes: 1_000_000
            )
        }
        #expect(!fm.fileExists(atPath: httpRedirectFile.path))

        // Allowed HTTPS redirect within allowlist succeeds cleanly
        let allowedRedirectReq = URLRequest(url: URL(string: "https://github.com/adv-redirect-ok.dmg")!)
        let allowedBytes = try await ProxyAwareHTTPClient.fetchBytesLimited(
            request: allowedRedirectReq,
            using: session,
            allowedHosts: GitHubReleaseUpdater.allowedGitHubHosts,
            maxBytes: 1_000_000
        )
        #expect(allowedBytes.statusCode == 200)
        #expect(allowedBytes.data == Data("redirected-ok-payload".utf8))

        // 4. Mid-download Task.cancel() throws CancellationError and deletes partial file on disk
        let cancelToken = UUID().uuidString
        let cancelDest = tempDir.appendingPathComponent("cancelled.dmg")
        let cancelReq = URLRequest(url: URL(string: "https://objects.githubusercontent.com/adv-cancellable/\(cancelToken)")!)
        let (firstChunkStream, firstChunkContinuation) = AsyncStream<Void>.makeStream()
        UpdaterAdvancedHTTPStubProtocol.registerCancelWaiter(token: cancelToken, firstChunkContinuation: firstChunkContinuation)
        defer { UpdaterAdvancedHTTPStubProtocol.unregisterCancelWaiter(token: cancelToken) }

        let downloadTask = Task {
            try await ProxyAwareHTTPClient.downloadFileLimited(
                request: cancelReq,
                to: cancelDest,
                using: session,
                allowedHosts: GitHubReleaseUpdater.allowedGitHubHosts,
                maxBytes: 4 * 1024 * 1024
            )
        }

        // Wait deterministically until the stub has sent chunk 1 and stalled waiting for cancellation
        var chunkIterator = firstChunkStream.makeAsyncIterator()
        let firstChunkArrived = await chunkIterator.next() != nil
        #expect(firstChunkArrived, "Expected first chunk before cancellation")
        downloadTask.cancel()

        await #expect(throws: CancellationError.self) {
            _ = try await downloadTask.value
        }
        #expect(!fm.fileExists(atPath: cancelDest.path), "Partial file must be deleted on Task.cancel()")

        // 5. Destination path is a symlink -> rejected by symlink/O_NOFOLLOW guard without touching target
        let victimFile = tempDir.appendingPathComponent("victim.txt")
        try Data("DO-NOT-OVERWRITE".utf8).write(to: victimFile)
        let symlinkDest = tempDir.appendingPathComponent("symlink-dest.dmg")
        try fm.createSymbolicLink(at: symlinkDest, withDestinationURL: victimFile)
        await #expect {
            _ = try await ProxyAwareHTTPClient.downloadFileLimited(
                request: determinateReq,
                to: symlinkDest,
                using: session,
                allowedHosts: GitHubReleaseUpdater.allowedGitHubHosts,
                maxBytes: 4 * 1024 * 1024
            )
        } throws: { _ in true }
        #expect(try Data(contentsOf: victimFile) == Data("DO-NOT-OVERWRITE".utf8))
    }

    // MARK: - AppPreferences Backward Compatibility & ProxyAwareHTTPClient Routes

    @Test("AppPreferences decodes legacy JSON and unknown updateProxyPolicy gracefully; HTTPProxyRoute configures transport accurately")
    func preferencesCompatibilityAndHTTPProxyRoutes() throws {
        // Legacy preferences JSON without update fields -> safe defaults
        let legacyJSON = """
        {
          "appearance": "dark",
          "palette": "glacier",
          "language": "zh-Hans",
          "autoCollapseSidebar": false,
          "menuBarEnabled": true,
          "launchAtLogin": false,
          "logLevel": 0
        }
        """
        let decodedLegacy = try JSONDecoder().decode(AppPreferences.self, from: Data(legacyJSON.utf8))
        #expect(decodedLegacy.autoCheckForUpdates == true)
        #expect(decodedLegacy.autoDownloadUpdates == true)
        #expect(decodedLegacy.updateProxyPolicy == .automatic)

        // Unknown future policy value must NOT wipe out the entire preferences file
        let futureJSON = """
        {
          "appearance": "light",
          "updateProxyPolicy": "quantum_tunnel_v9"
        }
        """
        let decodedFuture = try JSONDecoder().decode(AppPreferences.self, from: Data(futureJSON.utf8))
        #expect(decodedFuture.appearance == .light)
        #expect(decodedFuture.updateProxyPolicy == .automatic)

        // Verify HTTPProxyRoute configurations
        let splitProxy = ProxyConfig(
            portMode: .split,
            host: "localhost",
            mixedPort: 7897,
            socksPort: 10808,
            httpPort: 10809,
            httpsPort: 10809
        )
        let httpConnectSession = try ProxyAwareHTTPClient.makeEphemeralSession(
            route: .appProxy(splitProxy, transport: .httpConnect),
            allowedHosts: GitHubReleaseUpdater.allowedGitHubHosts
        )
        defer { httpConnectSession.finishTasksAndInvalidate() }
        #expect(httpConnectSession.configuration.proxyConfigurations.count == 1)
        #expect(httpConnectSession.configuration.connectionProxyDictionary == nil)
        #expect(httpConnectSession.configuration.urlCache == nil)

        let socksSession = try ProxyAwareHTTPClient.makeEphemeralSession(
            route: .appProxy(splitProxy, transport: .socks5),
            allowedHosts: GitHubReleaseUpdater.allowedGitHubHosts
        )
        defer { socksSession.finishTasksAndInvalidate() }
        #expect(socksSession.configuration.proxyConfigurations.count == 1)
        #expect(socksSession.configuration.connectionProxyDictionary == nil)
        #expect(socksSession.configuration.urlCache == nil)

        let systemSession = try ProxyAwareHTTPClient.makeEphemeralSession(route: .systemProxy)
        defer { systemSession.finishTasksAndInvalidate() }
        #expect(systemSession.configuration.proxyConfigurations.isEmpty)
        #expect(systemSession.configuration.connectionProxyDictionary == nil)

        // Host allowlist redirect guard
        let guardDelegate = HTTPSOnlyRedirectDelegate(allowedHosts: GitHubReleaseUpdater.allowedGitHubHosts)
        #expect(guardDelegate.isAllowedURL(URL(string: "https://objects.githubusercontent.com/file.dmg")))
        #expect(!guardDelegate.isAllowedURL(URL(string: "https://evil.example.com/file.dmg")))
        #expect(!guardDelegate.isAllowedURL(URL(string: "http://github.com/file.dmg")))
    }

    @Test("ProxyAwareHTTPClient routes .appProxy traffic strictly through loopback SOCKS5 (remote DNS + TLS ClientHello), HTTP CONNECT, downloadFileLimited, IPv6, and fails closed when unreachable")
    func proxyAwareHTTPClientRealLoopbackRoutingAndFailClosed() async throws {
        // 1. Real loopback SOCKS5 listener: verifies URLSession actually sends SOCKS5 greeting,
        //    remote-DNS CONNECT (ATYP=0x03 api.github.com:443), and TLS ClientHello (0x16 0x03 0x01)
        //    inside the tunnel (regression guard against connectionProxyDictionary = [:] bypassing proxyConfigurations).
        let (socksFD, socksPort) = try makeLoopbackListener()
        defer { _ = Darwin.close(socksFD) }

        let socksServerTask = BlockingBackgroundJob { () -> (greeting: [UInt8], connectRequest: [UInt8], tlsHeader: [UInt8]) in
            let client = Self.acceptWithTimeout(fd: socksFD, timeoutMs: 3000)
            guard client >= 0 else { return ([], [], []) }
            defer { _ = Darwin.close(client) }
            var tv = timeval(tv_sec: 2, tv_usec: 0)
            _ = setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

            var greetingBuf = [UInt8](repeating: 0, count: 16)
            let gLen = Darwin.recv(client, &greetingBuf, greetingBuf.count, 0)
            let greeting = gLen > 0 ? Array(greetingBuf.prefix(gLen)) : []

            var methodReply: [UInt8] = [0x05, 0x00]
            _ = Darwin.send(client, &methodReply, methodReply.count, 0)

            var connectBuf = [UInt8](repeating: 0, count: 128)
            let cLen = Darwin.recv(client, &connectBuf, connectBuf.count, 0)
            let connectReq = cLen > 0 ? Array(connectBuf.prefix(cLen)) : []

            // Complete SOCKS5 CONNECT reply so URLSession proceeds to send TLS ClientHello through the tunnel.
            var connectReply: [UInt8] = [0x05, 0x00, 0x00, 0x01, 127, 0, 0, 1, 0, 0]
            _ = Darwin.send(client, &connectReply, connectReply.count, 0)

            var tlsBuf = [UInt8](repeating: 0, count: 64)
            let tLen = Darwin.recv(client, &tlsBuf, tlsBuf.count, 0)
            let tlsHeader = tLen > 0 ? Array(tlsBuf.prefix(min(tLen, 6))) : []
            return (greeting, connectReq, tlsHeader)
        }

        let socksConfig = ProxyConfig(
            portMode: .mixed,
            host: "127.0.0.1",
            mixedPort: Int(socksPort),
            socksPort: Int(socksPort),
            httpPort: Int(socksPort),
            httpsPort: Int(socksPort)
        )
        let githubRequest = URLRequest(url: URL(string: "https://api.github.com/repos/admax12959/Himalaya/releases/latest")!)
        do {
            _ = try await ProxyAwareHTTPClient.fetchBytesLimited(
                request: githubRequest,
                route: .appProxy(socksConfig, transport: .socks5),
                allowedHosts: GitHubReleaseUpdater.allowedGitHubHosts,
                maxBytes: 64 * 1024,
                requestTimeout: 5,
                resourceTimeout: 5
            )
            Issue.record("Expected fail-closed network error when loopback SOCKS5 proxy closes connection")
        } catch let error as HTTPClientError {
            guard case .networkFailed = error else {
                Issue.record("Expected HTTPClientError.networkFailed, got \(error)")
                return
            }
        }
        let capturedSocks = await socksServerTask.value
        #expect(capturedSocks.greeting.prefix(3).elementsEqual([0x05, 0x01, 0x00]))
        // Verify SOCKS5 CONNECT with ATYP=0x03 (domain name / remote DNS) for api.github.com:443
        #expect(capturedSocks.connectRequest.count >= 5)
        if capturedSocks.connectRequest.count >= 5 {
            #expect(capturedSocks.connectRequest[0] == 0x05)
            #expect(capturedSocks.connectRequest[1] == 0x01)
            #expect(capturedSocks.connectRequest[3] == 0x03)
            let domainLen = Int(capturedSocks.connectRequest[4])
            #expect(capturedSocks.connectRequest.count >= 5 + domainLen + 2)
            if capturedSocks.connectRequest.count >= 5 + domainLen + 2 {
                let domain = String(
                    bytes: capturedSocks.connectRequest[5..<(5 + domainLen)],
                    encoding: .utf8
                )
                let dstPort = (UInt16(capturedSocks.connectRequest[5 + domainLen]) << 8)
                    | UInt16(capturedSocks.connectRequest[5 + domainLen + 1])
                #expect(domain == "api.github.com")
                #expect(dstPort == 443)
            }
        }
        // Verify TLS ClientHello record header (ContentType=0x16 Handshake, LegacyVersion=0x03 0x01) arrived inside the proxy tunnel
        #expect(capturedSocks.tlsHeader.prefix(3).elementsEqual([0x16, 0x03, 0x01]))

        // 2. Real loopback HTTP CONNECT listener: verifies CONNECT api.github.com:443 + TLS ClientHello through the tunnel
        let (httpFD, httpPort) = try makeLoopbackListener()
        defer { _ = Darwin.close(httpFD) }

        let httpServerTask = BlockingBackgroundJob { () -> (connectLine: String, tlsHeader: [UInt8]) in
            let client = Self.acceptWithTimeout(fd: httpFD, timeoutMs: 3000)
            guard client >= 0 else { return ("", []) }
            defer { _ = Darwin.close(client) }
            var tv = timeval(tv_sec: 2, tv_usec: 0)
            _ = setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

            var buf = [UInt8](repeating: 0, count: 256)
            let n = Darwin.recv(client, &buf, buf.count, 0)
            let line = n > 0 ? String(decoding: buf.prefix(n), as: UTF8.self) : ""

            let established = Array("HTTP/1.1 200 Connection Established\r\n\r\n".utf8)
            _ = Darwin.send(client, established, established.count, 0)

            var tlsBuf = [UInt8](repeating: 0, count: 64)
            let tLen = Darwin.recv(client, &tlsBuf, tlsBuf.count, 0)
            let tlsHeader = tLen > 0 ? Array(tlsBuf.prefix(min(tLen, 6))) : []
            return (line, tlsHeader)
        }

        let httpConfig = ProxyConfig(
            portMode: .mixed,
            host: "127.0.0.1",
            mixedPort: Int(httpPort),
            socksPort: Int(httpPort),
            httpPort: Int(httpPort),
            httpsPort: Int(httpPort)
        )
        do {
            _ = try await ProxyAwareHTTPClient.fetchBytesLimited(
                request: githubRequest,
                route: .appProxy(httpConfig, transport: .httpConnect),
                allowedHosts: GitHubReleaseUpdater.allowedGitHubHosts,
                maxBytes: 64 * 1024,
                requestTimeout: 5,
                resourceTimeout: 5
            )
            Issue.record("Expected fail-closed network error when loopback HTTP CONNECT proxy closes connection")
        } catch let error as HTTPClientError {
            guard case .networkFailed = error else {
                Issue.record("Expected HTTPClientError.networkFailed, got \(error)")
                return
            }
        }
        let capturedConnect = await httpServerTask.value
        #expect(capturedConnect.connectLine.hasPrefix("CONNECT api.github.com:443 HTTP/1.1"))
        #expect(capturedConnect.tlsHeader.prefix(3).elementsEqual([0x16, 0x03, 0x01]))

        // 3. downloadFileLimited(route: .appProxy) also routes through loopback SOCKS5 and cleans up partial file on fail-closed error
        let (dlFD, dlPort) = try makeLoopbackListener()
        defer { _ = Darwin.close(dlFD) }
        let dlServerTask = BlockingBackgroundJob { () -> [UInt8] in
            let client = Self.acceptWithTimeout(fd: dlFD, timeoutMs: 3000)
            guard client >= 0 else { return [] }
            defer { _ = Darwin.close(client) }
            var tv = timeval(tv_sec: 2, tv_usec: 0)
            _ = setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            var buf = [UInt8](repeating: 0, count: 16)
            let n = Darwin.recv(client, &buf, buf.count, 0)
            return n > 0 ? Array(buf.prefix(n)) : []
        }
        let dlConfig = ProxyConfig(
            portMode: .mixed,
            host: "127.0.0.1",
            mixedPort: Int(dlPort),
            socksPort: Int(dlPort),
            httpPort: Int(dlPort),
            httpsPort: Int(dlPort)
        )
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("himalaya-dl-proxy-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let dlDest = tempDir.appendingPathComponent("release.dmg")
        let dlRequest = URLRequest(url: URL(string: "https://objects.githubusercontent.com/Himalaya-test.dmg")!)
        do {
            _ = try await ProxyAwareHTTPClient.downloadFileLimited(
                request: dlRequest,
                to: dlDest,
                route: .appProxy(dlConfig, transport: .socks5),
                allowedHosts: GitHubReleaseUpdater.allowedGitHubHosts,
                maxBytes: 64 * 1024,
                requestTimeout: 5,
                resourceTimeout: 5
            )
            Issue.record("Expected fail-closed network error when loopback SOCKS5 proxy closes download connection")
        } catch let error as HTTPClientError {
            guard case .networkFailed = error else {
                Issue.record("Expected HTTPClientError.networkFailed, got \(error)")
                return
            }
        }
        #expect((await dlServerTask.value).prefix(3).elementsEqual([0x05, 0x01, 0x00]))
        #expect(!FileManager.default.fileExists(atPath: dlDest.path), "Partial download file must be removed on proxy failure")

        // 4. IPv6 loopback proxy host ([::1]) routes strictly through ::1 SOCKS5 listener
        let (v6FD, v6Port) = try makeIPv6LoopbackListener()
        defer { _ = Darwin.close(v6FD) }
        let v6ServerTask = BlockingBackgroundJob { () -> [UInt8] in
            let client = Self.acceptWithTimeout(fd: v6FD, timeoutMs: 3000)
            guard client >= 0 else { return [] }
            defer { _ = Darwin.close(client) }
            var tv = timeval(tv_sec: 2, tv_usec: 0)
            _ = setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            var buf = [UInt8](repeating: 0, count: 16)
            let n = Darwin.recv(client, &buf, buf.count, 0)
            return n > 0 ? Array(buf.prefix(n)) : []
        }
        let v6Config = ProxyConfig(
            portMode: .mixed,
            host: "[::1]",
            mixedPort: Int(v6Port),
            socksPort: Int(v6Port),
            httpPort: Int(v6Port),
            httpsPort: Int(v6Port)
        )
        do {
            _ = try await ProxyAwareHTTPClient.fetchBytesLimited(
                request: githubRequest,
                route: .appProxy(v6Config, transport: .socks5),
                allowedHosts: GitHubReleaseUpdater.allowedGitHubHosts,
                maxBytes: 64 * 1024,
                requestTimeout: 5,
                resourceTimeout: 5
            )
            Issue.record("Expected fail-closed network error when IPv6 loopback SOCKS5 proxy closes connection")
        } catch let error as HTTPClientError {
            guard case .networkFailed = error else {
                Issue.record("Expected HTTPClientError.networkFailed, got \(error)")
                return
            }
        }
        #expect((await v6ServerTask.value).prefix(3).elementsEqual([0x05, 0x01, 0x00]))

        // 5. Closed loopback port must fail closed (never fall back to direct / system proxy)
        let (deadFD, deadPort) = try makeLoopbackListener()
        _ = Darwin.close(deadFD)

        let deadConfig = ProxyConfig(
            portMode: .mixed,
            host: "127.0.0.1",
            mixedPort: Int(deadPort),
            socksPort: Int(deadPort),
            httpPort: Int(deadPort),
            httpsPort: Int(deadPort)
        )
        do {
            _ = try await ProxyAwareHTTPClient.fetchBytesLimited(
                request: githubRequest,
                route: .appProxy(deadConfig, transport: .socks5),
                allowedHosts: GitHubReleaseUpdater.allowedGitHubHosts,
                maxBytes: 64 * 1024,
                requestTimeout: 5,
                resourceTimeout: 5
            )
            Issue.record("Expected dead loopback proxy port to fail closed")
        } catch let error as HTTPClientError {
            guard case .networkFailed = error else {
                Issue.record("Expected HTTPClientError.networkFailed, got \(error)")
                return
            }
        }
    }

    @Test("AppUpdateRouteCoordinator always probes configured proxy live (recovers from stale failure, fails closed when proxy stops, skips probe on systemDirect, and retries on mid-probe config edit)")
    func updateRouteCoordinatorLiveProbeContracts() async throws {
        // 1. Live loopback SOCKS5 recovery: dead port fails/falls back with diagnostic note, then live listener succeeds immediately on next resolve
        let (deadFD, deadPort) = try makeLoopbackListener()
        _ = Darwin.close(deadFD)
        let deadConfig = ProxyConfig(
            portMode: .mixed,
            host: "127.0.0.1",
            mixedPort: Int(deadPort),
            socksPort: Int(deadPort),
            httpPort: Int(deadPort),
            httpsPort: Int(deadPort)
        )

        let autoDeadOutcome = await AppUpdateRouteCoordinator.resolve(
            policyProvider: { .automatic },
            configProvider: { deadConfig },
            timeoutMs: 400
        )
        switch autoDeadOutcome {
        case .route(.systemProxy, let fallbackNote):
            #expect(fallbackNote != nil && !(fallbackNote?.isEmpty ?? true), "Automatic fallback must emit a diagnostic fallback note")
        default:
            Issue.record("Expected .route(.systemProxy, fallbackNote: ...) for dead proxy under .automatic, got \(autoDeadOutcome)")
        }

        let proxyOnlyDeadOutcome = await AppUpdateRouteCoordinator.resolve(
            policyProvider: { .appProxyOnly },
            configProvider: { deadConfig },
            timeoutMs: 400
        )
        #expect(proxyOnlyDeadOutcome == .blockedFailClosed)

        // Start a real loopback SOCKS5 responder off the cooperative pool -> next resolve probes live and immediately routes via SOCKS5
        let (liveFD, livePort) = try makeLoopbackListener()
        let stopAccepting = OSAllocatedUnfairLock<Bool>(initialState: false)
        let liveAcceptTask = BlockingBackgroundJob {
            var handled = 0
            while handled < 2, !stopAccepting.withLock({ $0 }) {
                let client = Self.acceptWithTimeout(fd: liveFD, timeoutMs: 150)
                guard client >= 0 else { continue }
                handled += 1
                var tv = timeval(tv_sec: 1, tv_usec: 0)
                _ = setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
                var buf = [UInt8](repeating: 0, count: 16)
                let n = Darwin.recv(client, &buf, buf.count, 0)
                if n >= 3 && buf[0] == 0x05 {
                    var reply: [UInt8] = [0x05, 0x00]
                    _ = Darwin.send(client, &reply, reply.count, 0)
                }
                _ = Darwin.close(client)
            }
        }
        let liveConfig = ProxyConfig(
            portMode: .mixed,
            host: "127.0.0.1",
            mixedPort: Int(livePort),
            socksPort: Int(livePort),
            httpPort: Int(livePort),
            httpsPort: Int(livePort)
        )
        let autoLiveOutcome = await AppUpdateRouteCoordinator.resolve(
            policyProvider: { .automatic },
            configProvider: { liveConfig },
            timeoutMs: 800
        )
        #expect(autoLiveOutcome == .route(.appProxy(liveConfig, transport: .socks5), fallbackNote: nil))

        // Stop the loopback proxy -> next resolve must NOT trust stale healthy state and must fail closed under .appProxyOnly
        stopAccepting.withLock { $0 = true }
        _ = Darwin.close(liveFD)
        await liveAcceptTask.value
        let afterStopFailClosed = await AppUpdateRouteCoordinator.resolve(
            policyProvider: { .appProxyOnly },
            configProvider: { liveConfig },
            timeoutMs: 400
        )
        #expect(afterStopFailClosed == .blockedFailClosed)

        // 2. .systemDirect skips external proxy probing completely (probeCalls == 0)
        let probeCounter = OSAllocatedUnfairLock<Int>(initialState: 0)
        let directOutcome = await AppUpdateRouteCoordinator.resolve(
            policyProvider: { .systemDirect },
            configProvider: { liveConfig },
            probe: { _, _ in
                probeCounter.withLock { $0 += 1 }
                return ProxyHealthReport(isHealthy: true, latencyMs: 1, socksReachable: true, httpReachable: true, httpsReachable: true)
            }
        )
        #expect(directOutcome == .route(.systemProxy, fallbackNote: nil))
        #expect(probeCounter.withLock { $0 } == 0)

        // 3. HTTP-only probe resolves to .httpConnect
        let httpOnlyOutcome = await AppUpdateRouteCoordinator.resolve(
            policyProvider: { .automatic },
            configProvider: { liveConfig },
            probe: { _, _ in
                ProxyHealthReport(
                    isHealthy: false,
                    latencyMs: nil,
                    socksReachable: false,
                    httpReachable: true,
                    httpsReachable: true,
                    httpOnlyDetected: true
                )
            }
        )
        #expect(httpOnlyOutcome == .route(.appProxy(liveConfig, transport: .httpConnect), fallbackNote: nil))

        // 4. Mid-probe config mutation discards stale probe result and re-probes updated config
        let configA = ProxyConfig(portMode: .mixed, host: "127.0.0.1", mixedPort: 7890, socksPort: 7890, httpPort: 7890, httpsPort: 7890)
        let configB = ProxyConfig(portMode: .mixed, host: "127.0.0.1", mixedPort: 7897, socksPort: 7897, httpPort: 7897, httpsPort: 7897)
        let activeConfigBox = OSAllocatedUnfairLock<ProxyConfig>(initialState: configA)
        let probedPortsBox = OSAllocatedUnfairLock<[Int]>(initialState: [])

        let mutatedOutcome = await AppUpdateRouteCoordinator.resolve(
            policyProvider: { .automatic },
            configProvider: { activeConfigBox.withLock { $0 } },
            probe: { cfg, _ in
                probedPortsBox.withLock { $0.append(cfg.effectiveSocksPort) }
                if cfg == configA {
                    // Simulate user changing proxy config while first probe is in flight
                    activeConfigBox.withLock { $0 = configB }
                    return ProxyHealthReport(isHealthy: false, latencyMs: nil, socksReachable: false, httpReachable: false, httpsReachable: false, errorSummary: "Old port down")
                }
                return ProxyHealthReport(isHealthy: true, latencyMs: 4, socksReachable: true, httpReachable: true, httpsReachable: true)
            }
        )
        #expect(mutatedOutcome == .route(.appProxy(configB, transport: .socks5), fallbackNote: nil))
        #expect(probedPortsBox.withLock { $0 } == [7890, 7897])
    }

    @Test("AppUpdateService protects active work directories from reentrant hydrateAndCleanup and sweeps orphaned ones")
    func updateServiceReentrantHydrateProtectsActiveWorkDir() async throws {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("himalaya-update-reentry-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempRoot) }

        let paths = AppSupportPaths(rootURL: tempRoot)
        let stagingRoot = paths.updateStagingDirectoryURL
        try fm.createDirectory(at: stagingRoot, withIntermediateDirectories: true)

        let orphanWorkDir = stagingRoot.appendingPathComponent("work-orphan-old", isDirectory: true)
        try fm.createDirectory(at: orphanWorkDir, withIntermediateDirectories: true)
        let residualFile = stagingRoot.appendingPathComponent("stale-residual.tmp", isDirectory: false)
        try Data("stale".utf8).write(to: residualFile)

        let (enteredStream, enteredContinuation) = AsyncStream<String>.makeStream()
        let (releaseStream, releaseContinuation) = AsyncStream<Void>.makeStream()

        let service = AppUpdateService(
            paths: paths,
            stageExecutor: { _, _, stagingRootURL, workDirName, _, _, _, _ in
                let activeDir = stagingRootURL.appendingPathComponent(workDirName, isDirectory: true)
                try FileManager.default.createDirectory(at: activeDir, withIntermediateDirectories: true)
                let activePayload = activeDir.appendingPathComponent("in-flight.dmg.part")
                try Data("active-download".utf8).write(to: activePayload)
                enteredContinuation.yield(workDirName)
                enteredContinuation.finish()

                for await _ in releaseStream {
                    break
                }
                return .skippedNonWritableTarget
            }
        )

        let release = makeSampleRelease(tag: "v0.6.0")
        let dummyBundle = tempRoot.appendingPathComponent("Himalaya.app", isDirectory: true)
        let stageTask = Task {
            try await service.stageUpdate(
                release: release,
                currentBundleURL: dummyBundle,
                route: .systemProxy,
                origin: .manual,
                onProgress: { _, _ in }
            )
        }

        var activeWorkDirName: String?
        for await name in enteredStream {
            activeWorkDirName = name
        }
        let capturedName = try #require(activeWorkDirName)
        let activeDirURL = stagingRoot.appendingPathComponent(capturedName, isDirectory: true)
        let activePayloadURL = activeDirURL.appendingPathComponent("in-flight.dmg.part")
        #expect(fm.fileExists(atPath: activePayloadURL.path))

        // Reentrant hydrateAndCleanup while stageUpdate is suspended across await
        _ = await service.hydrateAndCleanup(currentVersionString: "0.5.0")

        // Orphaned work-* and residual file must be swept, while active work-* MUST survive intact
        #expect(!fm.fileExists(atPath: orphanWorkDir.path))
        #expect(!fm.fileExists(atPath: residualFile.path))
        #expect(fm.fileExists(atPath: activeDirURL.path))
        #expect(fm.fileExists(atPath: activePayloadURL.path))

        // Resume stageUpdate so defer deregisters activeWorkDirName
        releaseContinuation.yield()
        releaseContinuation.finish()
        let outcome = try await stageTask.value
        #expect(outcome == .skippedNonWritableTarget)

        // Now that staging is no longer active, a subsequent hydrateAndCleanup sweeps the leftover work-* dir
        _ = await service.hydrateAndCleanup(currentVersionString: "0.5.0")
        #expect(!fm.fileExists(atPath: activeDirURL.path))
    }

    @Test("AppUpdateService checkGeneration prevents older overlapping check responses or failures from overwriting newer cache")
    func updateServiceOutOfOrderCheckDoesNotOverwriteNewerCache() async throws {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("himalaya-update-gen-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempRoot) }

        let paths = AppSupportPaths(rootURL: tempRoot)

        @Sendable func makeReleaseJSON(tag: String) -> Data {
            let json = """
            {
              "tag_name": "\(tag)",
              "name": "Himalaya \(tag)",
              "body": "Notes \(tag)",
              "html_url": "https://github.com/admax12959/Himalaya/releases/tag/\(tag)",
              "assets": [
                {
                  "name": "Himalaya-\(tag)-macos-arm64.dmg",
                  "browser_download_url": "https://github.com/admax12959/Himalaya/releases/download/\(tag)/Himalaya-\(tag)-macos-arm64.dmg",
                  "size": 12000000
                }
              ]
            }
            """
            return Data(json.utf8)
        }

        // Scenario 1: Slow older check returns v0.6.0 AFTER faster newer check returned v0.7.0
        let requestCount1 = OSAllocatedUnfairLock<Int>(initialState: 0)
        let (firstStartedStream, firstStartedCont) = AsyncStream<Void>.makeStream()
        let (releaseFirstStream, releaseFirstCont) = AsyncStream<Void>.makeStream()

        let service1 = AppUpdateService(
            paths: paths,
            architecture: "arm64",
            checkTransport: { _, _, _ in
                let seq = requestCount1.withLock { count -> Int in
                    count += 1
                    return count
                }
                if seq == 1 {
                    firstStartedCont.yield()
                    firstStartedCont.finish()
                    for await _ in releaseFirstStream {
                        break
                    }
                    return HTTPByteResponse(
                        statusCode: 200,
                        etag: "\"etag-old\"",
                        data: makeReleaseJSON(tag: "v0.6.0")
                    )
                } else {
                    return HTTPByteResponse(
                        statusCode: 200,
                        etag: "\"etag-new\"",
                        data: makeReleaseJSON(tag: "v0.7.0")
                    )
                }
            }
        )

        let tOld = Date(timeIntervalSince1970: 1_700_000_000)
        let tNew = Date(timeIntervalSince1970: 1_700_000_100)
        let slowTask = Task {
            try await service1.checkForUpdate(currentVersionString: "0.5.0", route: .systemProxy, now: tOld)
        }
        for await _ in firstStartedStream { break }

        let fastResult = try await service1.checkForUpdate(currentVersionString: "0.5.0", route: .systemProxy, now: tNew)
        if case .available(let fastRelease) = fastResult {
            #expect(fastRelease.tagName == "v0.7.0")
        } else {
            Issue.record("Expected fast newer check to find v0.7.0")
        }

        releaseFirstCont.yield()
        releaseFirstCont.finish()
        _ = try await slowTask.value

        let persisted1 = try AtomicFileStore.readJSON(PersistedUpdateCheckCache.self, from: paths.updateCacheURL)
        #expect(persisted1.etag == "\"etag-new\"")
        #expect(persisted1.cachedRelease?.tagName == "v0.7.0")
        #expect(persisted1.lastCheckedAt == tNew)
        #expect(persisted1.backoffUntil == nil)

        // Scenario 2: Slow older check FAILS (503/network error) AFTER newer check succeeded -> must NOT set backoff
        let tempRoot2 = fm.temporaryDirectory.appendingPathComponent("himalaya-update-gen-err-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempRoot2, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempRoot2) }

        let paths2 = AppSupportPaths(rootURL: tempRoot2)
        let requestCount2 = OSAllocatedUnfairLock<Int>(initialState: 0)
        let (firstStarted2, firstStarted2Cont) = AsyncStream<Void>.makeStream()
        let (releaseFirst2, releaseFirst2Cont) = AsyncStream<Void>.makeStream()

        let service2 = AppUpdateService(
            paths: paths2,
            architecture: "arm64",
            checkTransport: { _, _, _ in
                let seq = requestCount2.withLock { count -> Int in
                    count += 1
                    return count
                }
                if seq == 1 {
                    firstStarted2Cont.yield()
                    firstStarted2Cont.finish()
                    for await _ in releaseFirst2 {
                        break
                    }
                    return HTTPByteResponse(statusCode: 503, etag: nil, data: Data())
                } else {
                    return HTTPByteResponse(
                        statusCode: 200,
                        etag: "\"etag-fresh\"",
                        data: makeReleaseJSON(tag: "v0.8.0")
                    )
                }
            }
        )

        let failingSlowTask = Task {
            try await service2.checkForUpdate(currentVersionString: "0.5.0", route: .systemProxy, now: tOld)
        }
        for await _ in firstStarted2 { break }

        _ = try await service2.checkForUpdate(currentVersionString: "0.5.0", route: .systemProxy, now: tNew)
        releaseFirst2Cont.yield()
        releaseFirst2Cont.finish()

        do {
            _ = try await failingSlowTask.value
            Issue.record("Expected stale 503 check to throw")
        } catch {
            // Expected error from stale task
        }

        let persisted2 = try AtomicFileStore.readJSON(PersistedUpdateCheckCache.self, from: paths2.updateCacheURL)
        #expect(persisted2.etag == "\"etag-fresh\"")
        #expect(persisted2.cachedRelease?.tagName == "v0.8.0")
        #expect(persisted2.backoffUntil == nil)
        #expect(await service2.isBackoffElapsed(now: tNew))
    }

    // MARK: - Release Channels, 5-Stage Ordering, Multi-Channel Parsing, Cache Isolation & Channel Store

    @Test("AppReleaseStage and AppSemanticVersion enforce 5-stage maturity ordering with strict weak ordering & transitivity")
    func releaseStageAndPrereleaseMaturityOrdering() throws {
        // 1. 5-stage maturity ordering: nightly < alpha < beta < rc < stable
        let stageOrder: [AppReleaseStage] = [.nightly, .alpha, .beta, .rc, .stable]
        #expect(Set(stageOrder) == Set(AppReleaseStage.allCases))
        for i in 0..<stageOrder.count {
            #expect(!(stageOrder[i] < stageOrder[i]))
            #expect(stageOrder[i].isPrerelease == (stageOrder[i] != .stable))
            for j in (i + 1)..<stageOrder.count {
                #expect(stageOrder[i] < stageOrder[j])
                #expect(!(stageOrder[j] < stageOrder[i]))
            }
        }

        // 2. Stage classification (including aliases dev/canary, case-insensitivity, and fail-closed unknown tags)
        let stageCases: [(String, AppReleaseStage, Bool)] = [
            ("0.13.0", .stable, false),
            ("v0.13.0+build.42", .stable, false),
            ("0.13.0-nightly.20261207.1", .nightly, true),
            ("0.13.0-NIGHTLY.20261207.2", .nightly, true),
            ("0.13.0-dev.1", .nightly, true),
            ("0.13.0-canary.3", .nightly, true),
            ("0.13.0-alpha", .alpha, true),
            ("0.13.0-alpha.1", .alpha, true),
            ("0.13.0-beta", .beta, true),
            ("0.13.0-beta.1", .beta, true),
            ("0.13.0-BETA.2", .beta, true),
            ("0.13.0-rc.1", .rc, true),
            ("0.13.0-RC.2", .rc, true),
            ("0.13.0-exp.1", .alpha, true),
            ("0.13.0-stable.1", .alpha, true),
            ("0.13.0-1", .alpha, true)
        ]
        for (raw, expectedStage, expectedPrerelease) in stageCases {
            let parsed = try #require(AppSemanticVersion(parsing: raw), "Failed parsing \(raw)")
            #expect(parsed.releaseStage == expectedStage, "Stage mismatch for \(raw)")
            #expect(parsed.isPrerelease == expectedPrerelease, "isPrerelease mismatch for \(raw)")
        }

        // 3. Full maturity chain verifying ASCII 'n' > 'b' bug is fixed and numeric < non-numeric is preserved
        let orderedRaw = [
            "0.12.9",
            "0.13.0-1",
            "0.13.0-2",
            "0.13.0-canary.1",
            "0.13.0-dev.1",
            "0.13.0-nightly.20261207.1",
            "0.13.0-nightly.20261207.2",
            "0.13.0-nightly.20261207.10",
            "0.13.0-nightly.20261208.1",
            "0.13.0-alpha",
            "0.13.0-alpha.1",
            "0.13.0-alpha.beta",
            "0.13.0-beta",
            "0.13.0-beta.1",
            "0.13.0-beta.2",
            "0.13.0-beta.10",
            "0.13.0-rc.1",
            "0.13.0-rc.2",
            "0.13.0-exp.1",
            "0.13.0-zzz.1",
            "0.13.0",
            "0.14.0-nightly.20261209.1"
        ]
        let versions = try orderedRaw.map { try #require(AppSemanticVersion(parsing: $0)) }
        for i in 0..<versions.count {
            #expect(!(versions[i] < versions[i]))
            for j in (i + 1)..<versions.count {
                #expect(versions[i] < versions[j], "Expected \(versions[i]) < \(versions[j])")
                #expect(!(versions[j] < versions[i]), "Expected !(\(versions[j]) < \(versions[i]))")
            }
        }

        // 4. Exhaustive Cartesian strict weak ordering proof across 16 representative prereleases (4096 triples)
        let representativePre: [String?] = [
            nil, "1", "2", "canary.1", "dev.1", "NIGHTLY.1", "nightly.20261207.1", "nightly.20261207.10",
            "alpha", "alpha.1", "alpha.beta", "BETA.1", "beta.2", "rc.1", "exp.1", "zzz.1"
        ]
        let sameCoreVersions = representativePre.map { AppSemanticVersion(major: 0, minor: 13, patch: 0, prerelease: $0) }
        var checkedTriples = 0
        for a in sameCoreVersions {
            #expect(!(a < a))
            for b in sameCoreVersions {
                if a == b {
                    #expect(!(a < b) && !(b < a))
                } else {
                    #expect((a < b) != (b < a), "Asymmetry/trichotomy failed for \(a) vs \(b)")
                }
                for c in sameCoreVersions {
                    checkedTriples += 1
                    if a < b && b < c {
                        #expect(a < c, "Transitivity failed for \(a) < \(b) < \(c)")
                    }
                }
            }
        }
        #expect(checkedTriples == 4096)
    }

    @Test("AppUpdateChannel enforces 3-channel x draft/prerelease/tag-mismatch fail-closed matrix and model Codable compatibility")
    func updateChannelFilterMatrixAndModels() throws {
        let vStable = try #require(AppSemanticVersion(parsing: "0.13.0"))
        let vRC = try #require(AppSemanticVersion(parsing: "0.13.0-rc.1"))
        let vBeta = try #require(AppSemanticVersion(parsing: "0.13.0-beta.1"))
        let vAlpha = try #require(AppSemanticVersion(parsing: "0.13.0-alpha.1"))
        let vNightly = try #require(AppSemanticVersion(parsing: "0.13.0-nightly.20261208.1"))
        let vUnknown = try #require(AppSemanticVersion(parsing: "0.13.0-exp.1"))
        let vNumeric = try #require(AppSemanticVersion(parsing: "0.13.0-1"))

        let matrix: [(version: AppSemanticVersion, ghPre: Bool, stableOK: Bool, betaOK: Bool, nightlyOK: Bool, expectedStage: AppReleaseStage)] = [
            // Genuine stable
            (vStable, false, true, true, true, .stable),
            // Suffix-free tag BUT GitHub marked prerelease=true -> rejected by stable, treated as .beta for beta/nightly
            (vStable, true, false, true, true, .beta),
            // RC with either GitHub prerelease flag -> rejected by stable, accepted by beta/nightly
            (vRC, true, false, true, true, .rc),
            (vRC, false, false, true, true, .rc),
            // Beta with either GitHub prerelease flag -> rejected by stable, accepted by beta/nightly
            (vBeta, true, false, true, true, .beta),
            (vBeta, false, false, true, true, .beta),
            // Alpha with either GitHub prerelease flag -> nightly only
            (vAlpha, true, false, false, true, .alpha),
            (vAlpha, false, false, false, true, .alpha),
            // Nightly with either GitHub prerelease flag -> nightly only
            (vNightly, true, false, false, true, .nightly),
            (vNightly, false, false, false, true, .nightly),
            // Unknown / numeric prereleases -> conservative fail-closed (nightly only)
            (vUnknown, false, false, false, true, .alpha),
            (vNumeric, false, false, false, true, .alpha)
        ]

        var assertions = 0
        for row in matrix {
            #expect(AppReleaseStage.resolve(version: row.version, isPrerelease: row.ghPre) == row.expectedStage)
            #expect(AppUpdateChannel.stable.accepts(version: row.version, isGitHubPrerelease: row.ghPre, isDraft: false) == row.stableOK)
            #expect(AppUpdateChannel.beta.accepts(version: row.version, isGitHubPrerelease: row.ghPre, isDraft: false) == row.betaOK)
            #expect(AppUpdateChannel.nightly.accepts(version: row.version, isGitHubPrerelease: row.ghPre, isDraft: false) == row.nightlyOK)
            // Draft MUST ALWAYS be rejected across every channel regardless of version or prerelease flag
            for ch in AppUpdateChannel.allCases {
                #expect(!ch.accepts(version: row.version, isGitHubPrerelease: row.ghPre, isDraft: true))
                assertions += 1
            }
        }
        #expect(assertions == matrix.count * AppUpdateChannel.allCases.count)

        // Legacy GitHubReleaseInfo JSON without `isPrerelease` decodes cleanly and derives isPrerelease from version
        let legacyStableJSON = Data("""
        {
          "tagName": "v0.12.0",
          "version": {"major": 0, "minor": 12, "patch": 0},
          "title": "Himalaya v0.12.0",
          "notes": "Stable notes",
          "htmlURL": "https://github.com/admax12959/Himalaya/releases/tag/v0.12.0",
          "dmgAsset": {
            "name": "Himalaya-v0.12.0-macos-arm64.dmg",
            "downloadURL": "https://github.com/admax12959/Himalaya/releases/download/v0.12.0/Himalaya-v0.12.0-macos-arm64.dmg",
            "size": 1024
          }
        }
        """.utf8)
        let decodedStable = try JSONDecoder().decode(GitHubReleaseInfo.self, from: legacyStableJSON)
        #expect(!decodedStable.isPrerelease)
        #expect(decodedStable.releaseStage == .stable)
        #expect(AppUpdateChannel.stable.accepts(decodedStable))

        let legacyBetaJSON = Data("""
        {
          "tagName": "v0.13.0-beta.1",
          "version": {"major": 0, "minor": 13, "patch": 0, "prerelease": "beta.1"},
          "title": "Himalaya v0.13.0-beta.1",
          "notes": "Beta notes",
          "htmlURL": "https://github.com/admax12959/Himalaya/releases/tag/v0.13.0-beta.1",
          "dmgAsset": {
            "name": "Himalaya-v0.13.0-beta.1-macos-arm64.dmg",
            "downloadURL": "https://github.com/admax12959/Himalaya/releases/download/v0.13.0-beta.1/Himalaya-v0.13.0-beta.1-macos-arm64.dmg",
            "size": 1024
          }
        }
        """.utf8)
        let decodedBeta = try JSONDecoder().decode(GitHubReleaseInfo.self, from: legacyBetaJSON)
        #expect(decodedBeta.isPrerelease)
        #expect(decodedBeta.releaseStage == .beta)
        #expect(!AppUpdateChannel.stable.accepts(decodedBeta))
        #expect(AppUpdateChannel.beta.accepts(decodedBeta))
        #expect(AppUpdateChannel.nightly.accepts(decodedBeta))

        // Suffix-free GitHubReleaseInfo flagged prerelease=true -> ReleaseNoteEntry preserves isPrerelease & .beta stage
        let suffixFreePrerelease = GitHubReleaseInfo(
            tagName: "v0.13.0",
            version: vStable,
            title: "Preview 0.13.0",
            notes: "Preview",
            htmlURL: URL(string: "https://github.com/admax12959/Himalaya/releases/tag/v0.13.0")!,
            dmgAsset: decodedStable.dmgAsset,
            isPrerelease: true
        )
        #expect(suffixFreePrerelease.isPrerelease)
        #expect(suffixFreePrerelease.releaseStage == .beta)
        #expect(!AppUpdateChannel.stable.accepts(suffixFreePrerelease))
        #expect(AppUpdateChannel.beta.accepts(suffixFreePrerelease))
        let noteEntry = ReleaseNoteEntry(from: suffixFreePrerelease)
        #expect(noteEntry.isPrerelease)
        #expect(noteEntry.releaseStage == .beta)
    }

    @Test("AppSemanticVersion.resolveBundleVersion prioritizes HimalayaReleaseVersion and falls back to CFBundleShortVersionString")
    func resolveBundleVersionContract() throws {
        // 1. Prefers HimalayaReleaseVersion over CFBundleShortVersionString (prevents prerelease infinite update loops)
        let betaPlist: [String: Any] = [
            "HimalayaReleaseVersion": "0.13.0-beta.1",
            "CFBundleShortVersionString": "0.13.0"
        ]
        #expect(AppSemanticVersion.resolveBundleVersion(infoDictionary: betaPlist) == "0.13.0-beta.1")

        // 2. Strips leading v/V and whitespace cleanly
        let nightlyPlist: [String: Any] = [
            "HimalayaReleaseVersion": "  v0.13.0-nightly.20261208.1  ",
            "CFBundleShortVersionString": "0.13.0"
        ]
        #expect(AppSemanticVersion.resolveBundleVersion(infoDictionary: nightlyPlist) == "0.13.0-nightly.20261208.1")

        // 3. Falls back to CFBundleShortVersionString when HimalayaReleaseVersion is missing, empty, or malformed
        #expect(AppSemanticVersion.resolveBundleVersion(infoDictionary: ["CFBundleShortVersionString": "0.12.0"]) == "0.12.0")
        #expect(AppSemanticVersion.resolveBundleVersion(infoDictionary: ["HimalayaReleaseVersion": "   ", "CFBundleShortVersionString": "0.12.0"]) == "0.12.0")
        #expect(AppSemanticVersion.resolveBundleVersion(infoDictionary: ["HimalayaReleaseVersion": "$(RELEASE_VERSION)", "CFBundleShortVersionString": "0.12.0"]) == "0.12.0")
        #expect(AppSemanticVersion.resolveBundleVersion(infoDictionary: ["HimalayaReleaseVersion": 123, "CFBundleShortVersionString": "v0.12.1"]) == "0.12.1")

        // 4. Returns nil fail-closed when both are missing or invalid
        #expect(AppSemanticVersion.resolveBundleVersion(infoDictionary: nil) == nil)
        #expect(AppSemanticVersion.resolveBundleVersion(infoDictionary: [:]) == nil)
        #expect(AppSemanticVersion.resolveBundleVersion(infoDictionary: ["HimalayaReleaseVersion": "bad", "CFBundleShortVersionString": "also-bad"]) == nil)

        // 5. Anti-loop / non-miss comparison using resolved version
        let resolvedBeta = try #require(AppSemanticVersion.resolveBundleVersion(infoDictionary: betaPlist))
        let running = try #require(AppSemanticVersion(parsing: resolvedBeta))
        let sameBeta = try #require(AppSemanticVersion(parsing: "v0.13.0-beta.1"))
        let nextBeta = try #require(AppSemanticVersion(parsing: "v0.13.0-beta.2"))
        let finalStable = try #require(AppSemanticVersion(parsing: "v0.13.0"))
        #expect(!(sameBeta > running), "Installed 0.13.0-beta.1 must not loop on v0.13.0-beta.1")
        #expect(nextBeta > running)
        #expect(finalStable > running)
    }

    @Test("parseBestRelease selects highest eligible SemVer from out-of-order GitHub release lists and filters drafts/untrusted/mismatched entries")
    func parseBestReleaseMultiChannelAndOutOfOrder() throws {
        // Out-of-order publication: v0.12.1 hotfix published AFTER v0.13.0-beta.1,
        // plus draft v0.15.0, untrusted HTTP v0.14.0-beta.1, x86-only v0.14.0-rc.1, and nightly v0.14.0-nightly.20261208.1
        let listJSON = Data("""
        [
          {
            "tag_name": "v0.12.1",
            "name": "Himalaya v0.12.1 Hotfix",
            "body": "Hotfix released later than 0.13.0-beta.1",
            "html_url": "https://github.com/admax12959/Himalaya/releases/tag/v0.12.1",
            "published_at": "2026-12-08T12:00:00Z",
            "draft": false,
            "prerelease": false,
            "assets": [
              {
                "name": "Himalaya-v0.12.1-macos-arm64.dmg",
                "browser_download_url": "https://github.com/admax12959/Himalaya/releases/download/v0.12.1/Himalaya-v0.12.1-macos-arm64.dmg",
                "size": 20000000
              },
              {
                "name": "Himalaya-v0.12.1-macos-arm64.dmg.sha256",
                "browser_download_url": "https://github.com/admax12959/Himalaya/releases/download/v0.12.1/Himalaya-v0.12.1-macos-arm64.dmg.sha256",
                "size": 100
              }
            ]
          },
          {
            "tag_name": "v0.15.0",
            "name": "Draft Release",
            "html_url": "https://github.com/admax12959/Himalaya/releases/tag/v0.15.0",
            "draft": true,
            "prerelease": false,
            "assets": [
              {
                "name": "Himalaya-v0.15.0-macos-arm64.dmg",
                "browser_download_url": "https://github.com/admax12959/Himalaya/releases/download/v0.15.0/Himalaya-v0.15.0-macos-arm64.dmg",
                "size": 20000000
              }
            ]
          },
          {
            "tag_name": "v0.14.0-beta.1",
            "name": "Untrusted HTTP Beta",
            "html_url": "https://github.com/admax12959/Himalaya/releases/tag/v0.14.0-beta.1",
            "draft": false,
            "prerelease": true,
            "assets": [
              {
                "name": "Himalaya-v0.14.0-beta.1-macos-arm64.dmg",
                "browser_download_url": "http://evil.example.com/Himalaya-v0.14.0-beta.1-macos-arm64.dmg",
                "size": 20000000
              }
            ]
          },
          {
            "tag_name": "v0.14.0-rc.1",
            "name": "Intel-only RC",
            "html_url": "https://github.com/admax12959/Himalaya/releases/tag/v0.14.0-rc.1",
            "draft": false,
            "prerelease": true,
            "assets": [
              {
                "name": "Himalaya-v0.14.0-rc.1-macos-x86_64.dmg",
                "browser_download_url": "https://github.com/admax12959/Himalaya/releases/download/v0.14.0-rc.1/Himalaya-v0.14.0-rc.1-macos-x86_64.dmg",
                "size": 20000000
              }
            ]
          },
          {
            "tag_name": "v0.13.0-beta.1",
            "name": "Himalaya v0.13.0-beta.1",
            "body": "Beta published earlier than 0.12.1",
            "html_url": "https://github.com/admax12959/Himalaya/releases/tag/v0.13.0-beta.1",
            "published_at": "2026-12-06T09:00:00Z",
            "draft": false,
            "prerelease": true,
            "assets": [
              {
                "name": "Himalaya-v0.13.0-beta.1-macos-arm64.dmg",
                "browser_download_url": "https://github.com/admax12959/Himalaya/releases/download/v0.13.0-beta.1/Himalaya-v0.13.0-beta.1-macos-arm64.dmg",
                "size": 21000000
              }
            ]
          },
          {
            "tag_name": "v0.13.0-nightly.20261208.1",
            "name": "Himalaya v0.13.0-nightly.20261208.1",
            "html_url": "https://github.com/admax12959/Himalaya/releases/tag/v0.13.0-nightly.20261208.1",
            "published_at": "2026-12-08T01:00:00Z",
            "draft": false,
            "prerelease": true,
            "assets": [
              {
                "name": "Himalaya-v0.13.0-nightly.20261208.1-macos-arm64.dmg",
                "browser_download_url": "https://github.com/admax12959/Himalaya/releases/download/v0.13.0-nightly.20261208.1/Himalaya-v0.13.0-nightly.20261208.1-macos-arm64.dmg",
                "size": 21000000
              }
            ]
          },
          {
            "tag_name": "v0.14.0-nightly.20261208.1",
            "name": "Himalaya v0.14.0-nightly.20261208.1",
            "html_url": "https://github.com/admax12959/Himalaya/releases/tag/v0.14.0-nightly.20261208.1",
            "published_at": "2026-12-08T02:00:00Z",
            "draft": false,
            "prerelease": false,
            "assets": [
              {
                "name": "Himalaya-v0.14.0-nightly.20261208.1-macos-arm64.dmg",
                "browser_download_url": "https://github.com/admax12959/Himalaya/releases/download/v0.14.0-nightly.20261208.1/Himalaya-v0.14.0-nightly.20261208.1-macos-arm64.dmg",
                "size": 21000000
              }
            ]
          },
          {
            "tag_name": "v0.12.0",
            "name": "Himalaya v0.12.0",
            "html_url": "https://github.com/admax12959/Himalaya/releases/tag/v0.12.0",
            "draft": false,
            "prerelease": false,
            "assets": [
              {
                "name": "Himalaya-v0.12.0-macos-arm64.dmg",
                "browser_download_url": "https://github.com/admax12959/Himalaya/releases/download/v0.12.0/Himalaya-v0.12.0-macos-arm64.dmg",
                "size": 19000000
              }
            ]
          }
        ]
        """.utf8)

        // arm64: stable -> v0.12.1 (ignores mislabeled prerelease:false v0.14.0-nightly & draft v0.15.0)
        let stableArm = try #require(try GitHubReleaseUpdater.parseBestRelease(fromReleasesListJSON: listJSON, channel: .stable, architecture: "arm64"))
        #expect(stableArm.tagName == "v0.12.1")
        #expect(stableArm.releaseStage == .stable)
        #expect(!stableArm.isPrerelease)

        // arm64: beta -> v0.13.0-beta.1 (beats later-published v0.12.1, skips untrusted v0.14.0-beta.1 & x86-only v0.14.0-rc.1 & nightly)
        let betaArm = try #require(try GitHubReleaseUpdater.parseBestRelease(fromReleasesListJSON: listJSON, channel: .beta, architecture: "arm64"))
        #expect(betaArm.tagName == "v0.13.0-beta.1")
        #expect(betaArm.releaseStage == .beta)
        #expect(betaArm.isPrerelease)

        // x86_64: beta -> v0.14.0-rc.1 (matches x86_64 DMG)
        let betaX86 = try #require(try GitHubReleaseUpdater.parseBestRelease(fromReleasesListJSON: listJSON, channel: .beta, architecture: "x86_64"))
        #expect(betaX86.tagName == "v0.14.0-rc.1")
        #expect(betaX86.releaseStage == .rc)

        // arm64: nightly -> v0.14.0-nightly.20261208.1 (highest overall non-draft trusted release)
        let nightlyArm = try #require(try GitHubReleaseUpdater.parseBestRelease(fromReleasesListJSON: listJSON, channel: .nightly, architecture: "arm64"))
        #expect(nightlyArm.tagName == "v0.14.0-nightly.20261208.1")
        #expect(nightlyArm.releaseStage == .nightly)
        #expect(nightlyArm.isPrerelease, "Even when GitHub prerelease flag is false, -nightly tag must normalize isPrerelease=true")

        // Empty or all-prerelease list under .stable returns nil cleanly (no throw)
        let prereleaseOnlyJSON = Data("""
        [
          {
            "tag_name": "v0.13.0-beta.1",
            "html_url": "https://github.com/admax12959/Himalaya/releases/tag/v0.13.0-beta.1",
            "draft": false,
            "prerelease": true,
            "assets": [
              {
                "name": "Himalaya-v0.13.0-beta.1-macos-arm64.dmg",
                "browser_download_url": "https://github.com/admax12959/Himalaya/releases/download/v0.13.0-beta.1/Himalaya-v0.13.0-beta.1-macos-arm64.dmg",
                "size": 1000
              }
            ]
          }
        ]
        """.utf8)
        #expect(try GitHubReleaseUpdater.parseBestRelease(fromReleasesListJSON: prereleaseOnlyJSON, channel: .stable, architecture: "arm64") == nil)
        #expect(try GitHubReleaseUpdater.parseBestRelease(fromReleasesListJSON: Data("[]".utf8), channel: .nightly, architecture: "arm64") == nil)
        #expect(throws: GitHubReleaseUpdaterError.self) {
            _ = try GitHubReleaseUpdater.parseBestRelease(fromReleasesListJSON: Data("{\"not\":\"an-array\"}".utf8), channel: .beta, architecture: "arm64")
        }
    }

    @Test("AppUpdateService isolates ETag caches across channels, falls back fail-closed on mislabeled /releases/latest, discards ineligible staged bundles, and persists channel preference via AppUpdateChannelStore")
    func updateServiceMultiChannelIsolationAndChannelStore() async throws {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("himalaya-multichannel-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempRoot) }

        let paths = AppSupportPaths(rootURL: tempRoot)
        try paths.ensureBaseDirectories()

        // 1. Legacy release-cache.json (missing `channel`) decodes as `.stable`; unknown `channel` fails closed
        let legacyCacheJSON = Data("""
        {
          "schemaVersion": 1,
          "repository": "admax12959/Himalaya",
          "architecture": "arm64",
          "etag": "\\"legacy-etag\\"",
          "lastCheckedAt": 0
        }
        """.utf8)
        let decodedLegacyCache = try JSONDecoder().decode(PersistedUpdateCheckCache.self, from: legacyCacheJSON)
        #expect(decodedLegacyCache.channel == .stable)
        #expect(decodedLegacyCache.etag == "\"legacy-etag\"")

        let bogusChannelCacheJSON = Data("""
        {
          "schemaVersion": 1,
          "repository": "admax12959/Himalaya",
          "architecture": "arm64",
          "channel": "experimental_v99",
          "etag": "\\"bogus-etag\\"",
          "lastCheckedAt": 0
        }
        """.utf8)
        #expect(throws: (any Error).self) {
            _ = try JSONDecoder().decode(PersistedUpdateCheckCache.self, from: bogusChannelCacheJSON)
        }

        // 2. Multi-channel ETag isolation & endpoint routing
        let stableReleaseJSON = Data("""
        {
          "tag_name": "v0.12.1",
          "name": "Himalaya v0.12.1",
          "body": "Stable hotfix",
          "html_url": "https://github.com/admax12959/Himalaya/releases/tag/v0.12.1",
          "draft": false,
          "prerelease": false,
          "assets": [
            {
              "name": "Himalaya-v0.12.1-macos-arm64.dmg",
              "browser_download_url": "https://github.com/admax12959/Himalaya/releases/download/v0.12.1/Himalaya-v0.12.1-macos-arm64.dmg",
              "size": 1024
            },
            {
              "name": "Himalaya-v0.12.1-macos-arm64.dmg.sha256",
              "browser_download_url": "https://github.com/admax12959/Himalaya/releases/download/v0.12.1/Himalaya-v0.12.1-macos-arm64.dmg.sha256",
              "size": 90
            }
          ]
        }
        """.utf8)

        let multiChannelListJSON = Data("""
        [
          {
            "tag_name": "v0.12.1",
            "name": "Himalaya v0.12.1",
            "html_url": "https://github.com/admax12959/Himalaya/releases/tag/v0.12.1",
            "draft": false,
            "prerelease": false,
            "assets": [
              {
                "name": "Himalaya-v0.12.1-macos-arm64.dmg",
                "browser_download_url": "https://github.com/admax12959/Himalaya/releases/download/v0.12.1/Himalaya-v0.12.1-macos-arm64.dmg",
                "size": 1024
              }
            ]
          },
          {
            "tag_name": "v0.13.0-beta.1",
            "name": "Himalaya v0.13.0-beta.1",
            "html_url": "https://github.com/admax12959/Himalaya/releases/tag/v0.13.0-beta.1",
            "draft": false,
            "prerelease": true,
            "assets": [
              {
                "name": "Himalaya-v0.13.0-beta.1-macos-arm64.dmg",
                "browser_download_url": "https://github.com/admax12959/Himalaya/releases/download/v0.13.0-beta.1/Himalaya-v0.13.0-beta.1-macos-arm64.dmg",
                "size": 1024
              }
            ]
          },
          {
            "tag_name": "v0.14.0-nightly.20261208.1",
            "name": "Himalaya v0.14.0-nightly.20261208.1",
            "html_url": "https://github.com/admax12959/Himalaya/releases/tag/v0.14.0-nightly.20261208.1",
            "draft": false,
            "prerelease": true,
            "assets": [
              {
                "name": "Himalaya-v0.14.0-nightly.20261208.1-macos-arm64.dmg",
                "browser_download_url": "https://github.com/admax12959/Himalaya/releases/download/v0.14.0-nightly.20261208.1/Himalaya-v0.14.0-nightly.20261208.1-macos-arm64.dmg",
                "size": 1024
              }
            ]
          }
        ]
        """.utf8)

        let recordedRequests = OSAllocatedUnfairLock<[(path: String, ifNoneMatch: String?)]>(initialState: [])
        let stageCalls = OSAllocatedUnfairLock<Int>(initialState: 0)

        let service = AppUpdateService(
            paths: paths,
            architecture: "arm64",
            checkInterval: 3600,
            defaultBackoffInterval: 600,
            checkTransport: { request, _, _ in
                let path = (request.url?.path ?? "") + (request.url?.query.map { "?\($0)" } ?? "")
                let inm = request.value(forHTTPHeaderField: "If-None-Match")
                recordedRequests.withLock { $0.append((path, inm)) }

                if path.hasSuffix("/releases/latest") {
                    if inm == "\"etag-stable\"" {
                        return HTTPByteResponse(statusCode: 304, etag: "\"etag-stable\"", data: Data())
                    }
                    return HTTPByteResponse(statusCode: 200, etag: "\"etag-stable\"", data: stableReleaseJSON)
                }
                if path.contains("/releases?per_page=30") {
                    if inm == "\"etag-beta\"" {
                        return HTTPByteResponse(statusCode: 304, etag: "\"etag-beta\"", data: Data())
                    }
                    return HTTPByteResponse(statusCode: 200, etag: "\"etag-beta\"", data: multiChannelListJSON)
                }
                return HTTPByteResponse(statusCode: 404, etag: nil, data: Data())
            },
            stageExecutor: { _, _, _, _, _, _, _, _ in
                stageCalls.withLock { $0 += 1 }
                return .skippedNonWritableTarget
            }
        )

        let t0 = Date(timeIntervalSince1970: 1_760_000_000)
        // Stable check #1 -> /releases/latest, caches etag-stable
        let rStable1 = try await service.checkForUpdate(currentVersionString: "0.12.0", route: .direct, channel: .stable, now: t0)
        guard case .available(let relStable1) = rStable1 else {
            Issue.record("Expected stable v0.12.1")
            return
        }
        #expect(relStable1.tagName == "v0.12.1")
        #expect(await !service.isAutomaticCheckDue(channel: .stable, now: t0.addingTimeInterval(60)))
        #expect(await service.isAutomaticCheckDue(channel: .beta, now: t0.addingTimeInterval(60)), "Switching channel must not inherit stable throttle")

        // Stable check #2 -> reuses etag-stable (304)
        let rStable2 = try await service.checkForUpdate(currentVersionString: "0.12.0", route: .direct, channel: .stable, now: t0.addingTimeInterval(120))
        guard case .available(let relStable2) = rStable2 else {
            Issue.record("Expected 304 cached v0.12.1")
            return
        }
        #expect(relStable2.tagName == "v0.12.1")

        // Switch to .beta -> MUST NOT send "etag-stable", hits /releases?per_page=30, selects v0.13.0-beta.1
        let rBeta1 = try await service.checkForUpdate(currentVersionString: "0.12.0", route: .direct, channel: .beta, now: t0.addingTimeInterval(180))
        guard case .available(let relBeta1) = rBeta1 else {
            Issue.record("Expected beta v0.13.0-beta.1")
            return
        }
        #expect(relBeta1.tagName == "v0.13.0-beta.1")

        // Re-check .beta -> sends "etag-beta" (304)
        let rBeta2 = try await service.checkForUpdate(currentVersionString: "0.12.0", route: .direct, channel: .beta, now: t0.addingTimeInterval(240))
        guard case .available(let relBeta2) = rBeta2 else {
            Issue.record("Expected 304 cached v0.13.0-beta.1")
            return
        }
        #expect(relBeta2.tagName == "v0.13.0-beta.1")

        // Switch back to .stable -> MUST NOT send "etag-beta", hits /releases/latest fresh
        let rStable3 = try await service.checkForUpdate(currentVersionString: "0.12.0", route: .direct, channel: .stable, now: t0.addingTimeInterval(300))
        guard case .available(let relStable3) = rStable3 else {
            Issue.record("Expected fresh stable v0.12.1")
            return
        }
        #expect(relStable3.tagName == "v0.12.1")

        let log = recordedRequests.withLock { $0 }
        #expect(log.count == 5)
        #expect(log[0].path.hasSuffix("/releases/latest") && log[0].ifNoneMatch == nil)
        #expect(log[1].path.hasSuffix("/releases/latest") && log[1].ifNoneMatch == "\"etag-stable\"")
        #expect(log[2].path.contains("/releases?per_page=30") && log[2].ifNoneMatch == nil, "Old stable ETag must never leak to beta")
        #expect(log[3].path.contains("/releases?per_page=30") && log[3].ifNoneMatch == "\"etag-beta\"")
        #expect(log[4].path.hasSuffix("/releases/latest") && log[4].ifNoneMatch == nil, "Old beta ETag must never leak back to stable")

        // 3. Fail-closed fallback when /releases/latest returns a prerelease payload under .stable channel
        let mislabeledLatestJSON = Data("""
        {
          "tag_name": "v0.13.0-beta.9",
          "name": "Mislabeled Latest",
          "html_url": "https://github.com/admax12959/Himalaya/releases/tag/v0.13.0-beta.9",
          "draft": false,
          "prerelease": true,
          "assets": [
            {
              "name": "Himalaya-v0.13.0-beta.9-macos-arm64.dmg",
              "browser_download_url": "https://github.com/admax12959/Himalaya/releases/download/v0.13.0-beta.9/Himalaya-v0.13.0-beta.9-macos-arm64.dmg",
              "size": 1024
            }
          ]
        }
        """.utf8)
        let fallbackPaths = AppSupportPaths(rootURL: tempRoot.appendingPathComponent("fallback", isDirectory: true))
        let fallbackEndpoints = OSAllocatedUnfairLock<[String]>(initialState: [])
        let fallbackService = AppUpdateService(
            paths: fallbackPaths,
            architecture: "arm64",
            checkTransport: { request, _, _ in
                let path = (request.url?.path ?? "") + (request.url?.query.map { "?\($0)" } ?? "")
                fallbackEndpoints.withLock { $0.append(path) }
                if path.hasSuffix("/releases/latest") {
                    return HTTPByteResponse(statusCode: 200, etag: "\"bad-latest\"", data: mislabeledLatestJSON)
                }
                return HTTPByteResponse(statusCode: 200, etag: "\"list-etag\"", data: multiChannelListJSON)
            }
        )
        let fallbackResult = try await fallbackService.checkForUpdate(currentVersionString: "0.12.0", route: .direct, channel: .stable, now: t0)
        guard case .available(let fallbackRelease) = fallbackResult else {
            Issue.record("Expected fail-closed fallback to find v0.12.1")
            return
        }
        #expect(fallbackRelease.tagName == "v0.12.1")
        #expect(fallbackEndpoints.withLock { $0 }.count == 2)
        #expect(fallbackEndpoints.withLock { $0 }[0].hasSuffix("/releases/latest"))
        #expect(fallbackEndpoints.withLock { $0 }[1].contains("/releases?per_page=30"))

        // Empty channel response returns .upToDate rather than crashing or adopting another channel
        let emptyService = AppUpdateService(
            paths: AppSupportPaths(rootURL: tempRoot.appendingPathComponent("empty", isDirectory: true)),
            architecture: "arm64",
            checkTransport: { _, _, _ in
                HTTPByteResponse(statusCode: 200, etag: nil, data: Data("[]".utf8))
            }
        )
        let emptyBeta = try await emptyService.checkForUpdate(currentVersionString: "0.12.0", route: .direct, channel: .beta, now: t0)
        #expect(emptyBeta == .upToDate(current: AppSemanticVersion(major: 0, minor: 12, patch: 0), latestTag: "v0.12.0"))

        // 4. stageUpdate rejects channel-ineligible release fail-closed before touching stageExecutor
        let nightlyRelease = GitHubReleaseInfo(
            tagName: "v0.14.0-nightly.20261208.1",
            version: try #require(AppSemanticVersion(parsing: "0.14.0-nightly.20261208.1")),
            title: "Nightly",
            notes: "",
            htmlURL: URL(string: "https://github.com/admax12959/Himalaya/releases/tag/v0.14.0-nightly.20261208.1")!,
            dmgAsset: GitHubReleaseAsset(
                name: "Himalaya-v0.14.0-nightly.20261208.1-macos-arm64.dmg",
                downloadURL: URL(string: "https://github.com/admax12959/Himalaya/releases/download/v0.14.0-nightly.20261208.1/Himalaya-v0.14.0-nightly.20261208.1-macos-arm64.dmg")!,
                size: 1024
            ),
            isPrerelease: true
        )
        let mockApp = tempRoot.appendingPathComponent("MockTarget.app", isDirectory: true)
        try fm.createDirectory(at: mockApp.appendingPathComponent("Contents/MacOS", isDirectory: true), withIntermediateDirectories: true)
        try Data("running-v0.12.0".utf8).write(to: mockApp.appendingPathComponent("Contents/MacOS/Himalaya"))

        await #expect {
            _ = try await service.stageUpdate(
                release: nightlyRelease,
                currentBundleURL: mockApp,
                route: .direct,
                origin: .manual,
                channel: .stable,
                onStage: { _, _ in }
            )
        } throws: { error in
            if case GitHubReleaseUpdaterError.invalidReleasePayload = error { return true }
            return false
        }
        #expect(stageCalls.withLock { $0 } == 0, "stageExecutor must never run for a channel-ineligible release")

        // 5. discardIneligibleStagedUpdate & sync-on-quit guard prevent installing nightly bundle after switching back to stable
        let stagedNightlyApp = paths.updateStagingDirectoryURL.appendingPathComponent("Himalaya.app", isDirectory: true)
        try fm.createDirectory(at: stagedNightlyApp.appendingPathComponent("Contents/MacOS", isDirectory: true), withIntermediateDirectories: true)
        try Data("<plist/>".utf8).write(to: stagedNightlyApp.appendingPathComponent("Contents/Info.plist"))
        try Data("nightly-binary".utf8).write(to: stagedNightlyApp.appendingPathComponent("Contents/MacOS/Himalaya"))
        let nightlyHashes = try GitHubReleaseUpdater.computeBundleIntegrityManifest(at: stagedNightlyApp)
        let nightlyManifest = StagedUpdateManifest(
            release: nightlyRelease,
            dmgSHA256: String(repeating: "f", count: 64),
            criticalFileHashes: nightlyHashes
        )
        try AtomicFileStore.writeJSON(nightlyManifest, to: paths.updateStagedManifestURL, permissions: 0o600)

        // Hydrating under .nightly keeps staged bundle
        let hydratedNightly = await service.hydrateAndCleanup(currentVersionString: "0.12.0", currentBundleURL: mockApp, channel: .nightly, now: t0)
        #expect(hydratedNightly.stagedManifest?.release.tagName == "v0.14.0-nightly.20261208.1")

        // Sync-on-quit with channel: .stable refuses fail-closed and leaves MockTarget.app untouched
        let swappedIneligible = GitHubReleaseUpdater.applyStagedUpdateSyncOnQuit(
            manifest: nightlyManifest,
            stagedAppURL: stagedNightlyApp,
            stagingRootURL: paths.updateStagingDirectoryURL,
            currentBundleURL: mockApp,
            currentVersionString: "0.12.0",
            channel: .stable
        )
        #expect(!swappedIneligible)
        #expect(try String(contentsOf: mockApp.appendingPathComponent("Contents/MacOS/Himalaya"), encoding: .utf8) == "running-v0.12.0")

        // switchChannel(to: .stable) persists preference AND discards ineligible nightly staged bundle
        let discarded = try await service.switchChannel(to: .stable, now: t0)
        #expect(discarded)
        #expect(!fm.fileExists(atPath: paths.updateStagingDirectoryURL.path))
        #expect(service.channelStore.currentChannel == .stable)

        // Staging a stable bundle and discarding for .beta keeps it (since .beta accepts .stable)
        try fm.createDirectory(at: stagedNightlyApp.appendingPathComponent("Contents/MacOS", isDirectory: true), withIntermediateDirectories: true)
        try Data("<plist/>".utf8).write(to: stagedNightlyApp.appendingPathComponent("Contents/Info.plist"))
        try Data("stable-binary".utf8).write(to: stagedNightlyApp.appendingPathComponent("Contents/MacOS/Himalaya"))
        let stableHashes = try GitHubReleaseUpdater.computeBundleIntegrityManifest(at: stagedNightlyApp)
        let stableManifest = StagedUpdateManifest(
            release: makeSampleRelease(tag: "v0.13.0"),
            dmgSHA256: String(repeating: "a", count: 64),
            criticalFileHashes: stableHashes
        )
        try AtomicFileStore.writeJSON(stableManifest, to: paths.updateStagedManifestURL, permissions: 0o600)
        #expect(await !service.discardIneligibleStagedUpdate(for: .beta))
        #expect(fm.fileExists(atPath: paths.updateStagedManifestURL.path))

        // 6. AppUpdateChannelStore persistence, FIFO ordering, corruption fail-closed, pessimistic rollback & cancellation
        let storePaths = AppSupportPaths(rootURL: tempRoot.appendingPathComponent("channel-store", isDirectory: true))
        let store = AppUpdateChannelStore(paths: storePaths)
        #expect(store.currentChannel == .stable)

        try await store.save(.beta, now: t0)
        #expect(store.currentChannel == .beta)
        let reloadedStore = AppUpdateChannelStore(paths: storePaths)
        #expect(reloadedStore.currentChannel == .beta)

        // Strict 0600 permissions check
        let attrs = try fm.attributesOfItem(atPath: storePaths.updateChannelPreferenceURL.path)
        let posixPerms = (attrs[.posixPermissions] as? NSNumber)?.intValue ?? 0
        #expect((posixPerms & 0o777) == 0o600)

        // Corrupted JSON / unknown channel / bad schemaVersion -> fail closed to .stable
        try Data("{not-valid-json".utf8).write(to: storePaths.updateChannelPreferenceURL)
        #expect(store.reload() == .stable)
        try Data("{\"schemaVersion\":1,\"channel\":\"quantum\",\"updatedAt\":0}".utf8).write(to: storePaths.updateChannelPreferenceURL)
        #expect(store.reload() == .stable)
        try Data("{\"schemaVersion\":99,\"channel\":\"nightly\",\"updatedAt\":0}".utf8).write(to: storePaths.updateChannelPreferenceURL)
        #expect(store.reload() == .stable)

        // Restore .nightly, then simulate disk obstacle for pessimistic rollback
        try await store.save(.nightly, now: t0)
        #expect(store.currentChannel == .nightly)
        try fm.removeItem(at: storePaths.updateChannelPreferenceURL)
        try fm.createDirectory(at: storePaths.updateChannelPreferenceURL, withIntermediateDirectories: true)
        await #expect(throws: (any Error).self) {
            try await store.save(.beta, now: t0)
        }
        #expect(store.currentChannel == .nightly, "Failed disk write must not mutate committed currentChannel")

        // Pre-cancelled task never mutates disk or memory
        try fm.removeItem(at: storePaths.updateChannelPreferenceURL)
        try await store.save(.stable, now: t0)
        let cancelledTask = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(5))
            }
            try await store.save(.nightly, now: t0)
        }
        cancelledTask.cancel()
        await #expect(throws: CancellationError.self) {
            try await cancelledTask.value
        }
        await store.flush()
        #expect(store.currentChannel == .stable)
        #expect(AppUpdateChannelStore(paths: storePaths).currentChannel == .stable)
    }

    private static func acceptWithTimeout(fd: Int32, timeoutMs: Int32 = 3000) -> Int32 {
        var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        let rc = Darwin.poll(&pfd, 1, timeoutMs)
        guard rc > 0, (pfd.revents & Int16(POLLIN)) != 0 else {
            return -1
        }
        let client = Darwin.accept(fd, nil, nil)
        if client >= 0 {
            var noSigPipe: Int32 = 1
            _ = setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        }
        return client
    }

    private func makeIPv6LoopbackListener() throws -> (fd: Int32, port: UInt16) {
        let fd = Darwin.socket(AF_INET6, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in6()
        addr.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        addr.sin6_family = sa_family_t(AF_INET6)
        addr.sin6_addr = in6addr_loopback
        addr.sin6_port = 0

        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sptr in
                Darwin.bind(fd, sptr, socklen_t(MemoryLayout<sockaddr_in6>.size))
            }
        }
        guard bindResult == 0, Darwin.listen(fd, 4) == 0 else {
            let err = errno
            _ = Darwin.close(fd)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
        }

        var bound = sockaddr_in6()
        var len = socklen_t(MemoryLayout<sockaddr_in6>.size)
        let nameResult = withUnsafeMutablePointer(to: &bound) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sptr in
                Darwin.getsockname(fd, sptr, &len)
            }
        }
        guard nameResult == 0 else {
            let err = errno
            _ = Darwin.close(fd)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
        }
        return (fd, UInt16(bigEndian: bound.sin6_port))
    }

    private func makeLoopbackListener() throws -> (fd: Int32, port: UInt16) {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        addr.sin_port = 0

        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sptr in
                Darwin.bind(fd, sptr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0, Darwin.listen(fd, 4) == 0 else {
            let err = errno
            _ = Darwin.close(fd)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
        }

        var bound = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameResult = withUnsafeMutablePointer(to: &bound) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sptr in
                Darwin.getsockname(fd, sptr, &len)
            }
        }
        guard nameResult == 0 else {
            let err = errno
            _ = Darwin.close(fd)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
        }
        return (fd, UInt16(bigEndian: bound.sin_port))
    }

    // MARK: - Helpers

    private func makeSampleRelease(tag: String) -> GitHubReleaseInfo {
        GitHubReleaseInfo(
            tagName: tag,
            version: AppSemanticVersion(parsing: tag)!,
            title: "Himalaya \(tag)",
            notes: "Release notes",
            htmlURL: URL(string: "https://github.com/admax12959/Himalaya/releases/tag/\(tag)")!,
            dmgAsset: GitHubReleaseAsset(
                name: "Himalaya-\(tag)-macos-arm64.dmg",
                downloadURL: URL(string: "https://github.com/admax12959/Himalaya/releases/download/\(tag)/Himalaya-\(tag)-macos-arm64.dmg")!,
                size: 16_000_000
            ),
            sha256Asset: GitHubReleaseAsset(
                name: "Himalaya-\(tag)-macos-arm64.dmg.sha256",
                downloadURL: URL(string: "https://github.com/admax12959/Himalaya/releases/download/\(tag)/Himalaya-\(tag)-macos-arm64.dmg.sha256")!,
                size: 100
            ),
            publishedAt: "2026-12-01T00:00:00Z"
        )
    }

    private func makeSignedMinimalApp(
        at appURL: URL,
        version: String,
        bundleIdentifier: String,
        tempWorkDir: URL
    ) async throws {
        let fm = FileManager.default
        let contentsDir = appURL.appendingPathComponent("Contents", isDirectory: true)
        let macOSDir = contentsDir.appendingPathComponent("MacOS", isDirectory: true)
        let resourcesDir = contentsDir.appendingPathComponent("Resources", isDirectory: true)
        try fm.createDirectory(at: macOSDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: resourcesDir, withIntermediateDirectories: true)

        let infoPlist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>CFBundleExecutable</key>
            <string>Himalaya</string>
            <key>CFBundleIdentifier</key>
            <string>\(bundleIdentifier)</string>
            <key>CFBundleName</key>
            <string>Himalaya</string>
            <key>CFBundlePackageType</key>
            <string>APPL</string>
            <key>CFBundleShortVersionString</key>
            <string>\(version)</string>
            <key>CFBundleVersion</key>
            <string>\(version)</string>
        </dict>
        </plist>
        """
        try Data(infoPlist.utf8).write(to: contentsDir.appendingPathComponent("Info.plist"))
        try Data("resource-v\(version)".utf8).write(to: resourcesDir.appendingPathComponent("payload.txt"))

        let srcFile = tempWorkDir.appendingPathComponent("minimal-\(UUID().uuidString).c")
        defer { try? fm.removeItem(at: srcFile) }
        try Data("int main(void) { return 0; }\n".utf8).write(to: srcFile)

        let binaryURL = macOSDir.appendingPathComponent("Himalaya")
        let compileResult = await AsyncProcessRunner.run(
            executable: URL(fileURLWithPath: "/usr/bin/clang"),
            arguments: ["-O0", srcFile.path, "-o", binaryURL.path],
            timeout: .seconds(20)
        )
        #expect(compileResult.exitCode == 0, "clang failed: \(compileResult.stderr)")
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binaryURL.path)

        let signResult = await AsyncProcessRunner.run(
            executable: URL(fileURLWithPath: "/usr/bin/codesign"),
            arguments: ["--force", "--sign", "-", "--identifier", bundleIdentifier, appURL.path],
            timeout: .seconds(20)
        )
        #expect(signResult.exitCode == 0, "codesign failed: \(signResult.stderr)")
    }
}

private final class UpdaterDownloadStubProtocol: URLProtocol, @unchecked Sendable {
    static let okPayload = Data((0..<131_072).map { UInt8(($0 * 7) & 0xFF) })

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "objects.githubusercontent.com"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        if url.path == "/server-error.dmg" {
            let response = HTTPURLResponse(
                url: url,
                statusCode: 503,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Length": "11"]
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data("unavailable".utf8))
            client?.urlProtocolDidFinishLoading(self)
            return
        }

        let payload = Self.okPayload
        let response = HTTPURLResponse(
            url: url,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: nil // Unknown Content-Length forces chunked streaming cap check
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        let chunkSize = 16_384
        var offset = 0
        while offset < payload.count {
            let end = min(offset + chunkSize, payload.count)
            client?.urlProtocol(self, didLoad: payload.subdata(in: offset..<end))
            offset = end
        }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private final class UpdaterAdvancedHTTPStubProtocol: URLProtocol, @unchecked Sendable {
    static let indeterminateTotalBytes = 1_048_576 // 4 chunks x 256 KB
    static let determinateTotalBytes = 100_000     // 20 steps x (200 + 200 + 4600 bytes) = 60 chunks

    private struct CancelSlot: @unchecked Sendable {
        let firstChunkContinuation: AsyncStream<Void>.Continuation
        let stopSignal: DispatchSemaphore
    }

    private static let cancelSlots = OSAllocatedUnfairLock<[String: CancelSlot]>(initialState: [:])
    private let stopped = OSAllocatedUnfairLock<Bool>(initialState: false)

    static func registerCancelWaiter(token: String, firstChunkContinuation: AsyncStream<Void>.Continuation) {
        let slot = CancelSlot(firstChunkContinuation: firstChunkContinuation, stopSignal: DispatchSemaphore(value: 0))
        cancelSlots.withLock { $0[token] = slot }
    }

    static func unregisterCancelWaiter(token: String) {
        let removed = cancelSlots.withLock { $0.removeValue(forKey: token) }
        removed?.firstChunkContinuation.finish()
        removed?.stopSignal.signal()
    }

    override class func canInit(with request: URLRequest) -> Bool {
        guard let host = request.url?.host?.lowercased(),
              let path = request.url?.path
        else {
            return false
        }
        return (host == "objects.githubusercontent.com" || host == "github.com")
            && path.hasPrefix("/adv-")
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }

        switch url.path {
        case "/adv-indeterminate.dmg":
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            let thread = Thread { [weak self] in
                let chunk = Data(repeating: 0x5A, count: 262_144)
                for _ in 0..<4 {
                    guard let self, !self.stopped.withLock({ $0 }) else { return }
                    self.client?.urlProtocol(self, didLoad: chunk)
                    Darwin.usleep(3_000)
                }
                guard let self, !self.stopped.withLock({ $0 }) else { return }
                self.client?.urlProtocolDidFinishLoading(self)
            }
            thread.qualityOfService = .userInitiated
            thread.start()

        case "/adv-determinate.dmg":
            let response = HTTPURLResponse(
                url: url,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Length": "\(Self.determinateTotalBytes)"]
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            let thread = Thread { [weak self] in
                let tinyChunk = Data(repeating: 0x3C, count: 200)
                let stepChunk = Data(repeating: 0x3C, count: 4_600)
                for _ in 0..<20 {
                    for chunk in [tinyChunk, tinyChunk, stepChunk] {
                        guard let self, !self.stopped.withLock({ $0 }) else { return }
                        self.client?.urlProtocol(self, didLoad: chunk)
                        Darwin.usleep(1_000)
                    }
                }
                guard let self, !self.stopped.withLock({ $0 }) else { return }
                self.client?.urlProtocolDidFinishLoading(self)
            }
            thread.qualityOfService = .userInitiated
            thread.start()

        case "/adv-redirect-evil.dmg":
            let target = URL(string: "https://evil.example.com/x.dmg")!
            let response = HTTPURLResponse(
                url: url,
                statusCode: 302,
                httpVersion: "HTTP/1.1",
                headerFields: ["Location": target.absoluteString]
            )!
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: target), redirectResponse: response)

        case "/adv-redirect-http.dmg":
            let target = URL(string: "http://github.com/x.dmg")!
            let response = HTTPURLResponse(
                url: url,
                statusCode: 302,
                httpVersion: "HTTP/1.1",
                headerFields: ["Location": target.absoluteString]
            )!
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: target), redirectResponse: response)

        case "/adv-redirect-ok.dmg":
            let target = URL(string: "https://objects.githubusercontent.com/adv-redirect-final.bin")!
            let response = HTTPURLResponse(
                url: url,
                statusCode: 302,
                httpVersion: "HTTP/1.1",
                headerFields: ["Location": target.absoluteString]
            )!
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: target), redirectResponse: response)

        case "/adv-redirect-final.bin":
            let payload = Data("redirected-ok-payload".utf8)
            let response = HTTPURLResponse(
                url: url,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Length": "\(payload.count)"]
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: payload)
            client?.urlProtocolDidFinishLoading(self)

        default:
            if url.path.hasPrefix("/adv-cancellable/") {
                let token = String(url.path.dropFirst("/adv-cancellable/".count))
                let response = HTTPURLResponse(
                    url: url,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Length": "1048576"]
                )!
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: Data(repeating: 0xAA, count: 32_768))

                let slot = Self.cancelSlots.withLock { $0[token] }
                slot?.firstChunkContinuation.yield()
                slot?.firstChunkContinuation.finish()

                // Stall on a background thread until stopLoading() fires on Task.cancel()
                let thread = Thread { [weak self] in
                    _ = slot?.stopSignal.wait(timeout: .now() + .seconds(5))
                    guard let self else { return }
                    if !self.stopped.withLock({ $0 }) {
                        self.client?.urlProtocol(self, didFailWithError: URLError(.cancelled))
                    }
                }
                thread.qualityOfService = .userInitiated
                thread.start()
            } else {
                client?.urlProtocol(self, didFailWithError: URLError(.fileDoesNotExist))
            }
        }
    }

    override func stopLoading() {
        stopped.withLock { $0 = true }
        if let path = request.url?.path, path.hasPrefix("/adv-cancellable/") {
            let token = String(path.dropFirst("/adv-cancellable/".count))
            let slot = Self.cancelSlots.withLock { $0[token] }
            slot?.stopSignal.signal()
        }
    }
}
