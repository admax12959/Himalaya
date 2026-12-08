import CryptoKit
import Foundation
import os
import Testing
@testable import HimalayaFeatures
import HimalayaCore
import HimalayaInfra

@Suite("Next-Launch Update Prompt, Skip Persistence & Anti-Lockout Contract Tests", .serialized)
struct AppUpdateLaunchPromptTests {

    private func makeIsolatedTempDirectory(prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeMockSwappableApp(in dir: URL, name: String = "MockTarget.app", marker: String = "v0.11.1") throws -> URL {
        let appURL = dir.appendingPathComponent(name, isDirectory: true)
        let macOSDir = appURL.appendingPathComponent("Contents/MacOS", isDirectory: true)
        try FileManager.default.createDirectory(at: macOSDir, withIntermediateDirectories: true)
        try AtomicFileStore.writeAtomically(
            Data(marker.utf8),
            to: macOSDir.appendingPathComponent("Himalaya"),
            permissions: 0o755
        )
        return appURL
    }

    private func makeRelease(
        tag: String = "v0.12.0",
        version: AppSemanticVersion = AppSemanticVersion(major: 0, minor: 12, patch: 0),
        notes: String = "- TUN proxy precision fix\n- Full-width calendar\n- Usage toolbar polish"
    ) -> GitHubReleaseInfo {
        GitHubReleaseInfo(
            tagName: tag,
            version: version,
            title: "Himalaya \(tag)",
            notes: notes,
            htmlURL: URL(string: "https://github.com/admax12959/Himalaya/releases/tag/\(tag)")!,
            dmgAsset: GitHubReleaseAsset(
                name: "Himalaya-\(version.description)-arm64.dmg",
                downloadURL: URL(string: "https://github.com/admax12959/Himalaya/releases/download/\(tag)/Himalaya-\(version.description)-arm64.dmg")!,
                size: 22_400_000
            ),
            sha256Asset: GitHubReleaseAsset(
                name: "SHA256SUMS.txt",
                downloadURL: URL(string: "https://github.com/admax12959/Himalaya/releases/download/\(tag)/SHA256SUMS.txt")!,
                size: 128
            ),
            publishedAt: "2026-12-07T00:00:00Z"
        )
    }

    private func writeVerifiedStagedBundle(
        paths: AppSupportPaths,
        release: GitHubReleaseInfo,
        payload: String = "staged-binary-payload"
    ) throws -> (manifest: StagedUpdateManifest, stagedAppURL: URL) {
        let stagedAppURL = paths.updateStagingDirectoryURL.appendingPathComponent("Himalaya.app", isDirectory: true)
        let contentsDir = stagedAppURL.appendingPathComponent("Contents", isDirectory: true)
        let macOSDir = contentsDir.appendingPathComponent("MacOS", isDirectory: true)
        try FileManager.default.createDirectory(at: macOSDir, withIntermediateDirectories: true)
        let infoPlist = Data("""
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0"><dict><key>CFBundleIdentifier</key><string>dev.himalaya.test</string><key>CFBundleShortVersionString</key><string>\(release.version.description)</string></dict></plist>
        """.utf8)
        try AtomicFileStore.writeAtomically(
            infoPlist,
            to: contentsDir.appendingPathComponent("Info.plist"),
            permissions: 0o644
        )
        let binaryData = Data(payload.utf8)
        let binaryURL = macOSDir.appendingPathComponent("Himalaya")
        try AtomicFileStore.writeAtomically(binaryData, to: binaryURL, permissions: 0o755)
        let criticalHashes = try GitHubReleaseUpdater.computeBundleIntegrityManifest(at: stagedAppURL)
        let manifest = StagedUpdateManifest(
            release: release,
            dmgSHA256: String(repeating: "a", count: 64),
            stagedAppRelativePath: "Himalaya.app",
            criticalFileHashes: criticalHashes
        )
        try AtomicFileStore.writeJSON(manifest, to: paths.updateStagedManifestURL, permissions: 0o600)
        return (manifest, stagedAppURL)
    }

    private func writeReleaseCache(
        paths: AppSupportPaths,
        release: GitHubReleaseInfo,
        repository: String = GitHubReleaseUpdater.defaultRepository,
        architecture: String = GitHubReleaseUpdater.currentArchitecture,
        lastCheckedAt: Date = Date()
    ) throws {
        let cache = PersistedUpdateCheckCache(
            repository: repository,
            architecture: architecture,
            etag: "\"test-etag-\(release.tagName)\"",
            cachedRelease: release,
            lastCheckedAt: lastCheckedAt,
            backoffUntil: nil
        )
        try AtomicFileStore.writeJSON(cache, to: paths.updateCacheURL, permissions: 0o600)
    }

    @MainActor
    private func waitUntil(
        timeoutMs: Int = 3_000,
        pollMs: Int = 10,
        condition: @MainActor () -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1_000.0)
        while Date() < deadline {
            if condition() {
                return true
            }
            try? await Task.sleep(for: .milliseconds(pollMs))
        }
        return condition()
    }

    // MARK: - 1. AppPreferences Backward Compatibility & Fail-Closed Corruption Handling

    @Test("AppPreferences decodes legacy JSON without skippedUpdateVersion and fails closed on corrupted values")
    func appPreferencesBackwardCompatAndCorruption() throws {
        // Legacy JSON missing `skippedUpdateVersion`
        let legacyJSON = Data("""
        {
          "appearance": "dark",
          "palette": "glacier",
          "language": "zh-Hans",
          "autoCheckForUpdates": true,
          "autoDownloadUpdates": false
        }
        """.utf8)
        let decodedLegacy = try JSONDecoder().decode(AppPreferences.self, from: legacyJSON)
        #expect(decodedLegacy.appearance == .dark)
        #expect(decodedLegacy.palette == .glacier)
        #expect(decodedLegacy.language == .zhHans)
        #expect(decodedLegacy.autoDownloadUpdates == false)
        #expect(decodedLegacy.skippedUpdateVersion == nil)

        // Valid normalization + round-trip
        let prefs = AppPreferences(appearance: .light, skippedUpdateVersion: "  0.12.0  ")
        #expect(prefs.skippedUpdateVersion == "v0.12.0")
        let encoded = try JSONEncoder().encode(prefs)
        let roundTripped = try JSONDecoder().decode(AppPreferences.self, from: encoded)
        #expect(roundTripped.skippedUpdateVersion == "v0.12.0")
        #expect(roundTripped.appearance == .light)

        // Corrupted string value -> fails closed to nil without losing other preferences
        let corruptStringJSON = Data("""
        {
          "appearance": "dark",
          "palette": "pine",
          "skippedUpdateVersion": "not-a-valid-version"
        }
        """.utf8)
        let decodedCorruptString = try JSONDecoder().decode(AppPreferences.self, from: corruptStringJSON)
        #expect(decodedCorruptString.appearance == .dark)
        #expect(decodedCorruptString.palette == .pine)
        #expect(decodedCorruptString.skippedUpdateVersion == nil)

        // Corrupted wrong JSON type (integer instead of string) -> fails closed to nil without wiping preferences
        let corruptTypeJSON = Data("""
        {
          "appearance": "dark",
          "palette": "graphite",
          "skippedUpdateVersion": 12345
        }
        """.utf8)
        let decodedCorruptType = try JSONDecoder().decode(AppPreferences.self, from: corruptTypeJSON)
        #expect(decodedCorruptType.appearance == .dark)
        #expect(decodedCorruptType.palette == .graphite)
        #expect(decodedCorruptType.skippedUpdateVersion == nil)
    }

    // MARK: - 2. AppUpdateService.hydrateAndCleanup Cached Release Hygiene

    @Test("AppUpdateService.hydrateAndCleanup returns cachedAvailableRelease only when repo, arch, and SemVer strictly match")
    func hydrateAndCleanupCachedReleaseHygiene() async throws {
        let tempDir = try makeIsolatedTempDirectory(prefix: "himalaya-hydrate-cache")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let paths = AppSupportPaths(rootURL: tempDir)
        let mockApp = try makeMockSwappableApp(in: tempDir)
        let v12 = makeRelease(tag: "v0.12.0", version: AppSemanticVersion(major: 0, minor: 12, patch: 0))

        // Valid matching repo + arch + newer version -> returned
        try writeReleaseCache(paths: paths, release: v12)
        let service1 = AppUpdateService(paths: paths)
        let hydratedValid = await service1.hydrateAndCleanup(currentVersionString: "0.11.1", currentBundleURL: mockApp)
        #expect(hydratedValid.cachedAvailableRelease == v12)

        // Obsolete (running 0.12.0 >= cached 0.12.0) -> nil
        let service2 = AppUpdateService(paths: paths)
        let hydratedObsolete = await service2.hydrateAndCleanup(currentVersionString: "0.12.0", currentBundleURL: mockApp)
        #expect(hydratedObsolete.cachedAvailableRelease == nil)

        // Invalid current version -> nil (fail-closed)
        let service3 = AppUpdateService(paths: paths)
        let hydratedInvalidCurrent = await service3.hydrateAndCleanup(currentVersionString: "bad", currentBundleURL: mockApp)
        #expect(hydratedInvalidCurrent.cachedAvailableRelease == nil)

        // Mismatched repository -> nil
        try writeReleaseCache(paths: paths, release: v12, repository: "other/repo")
        let service4 = AppUpdateService(paths: paths)
        let hydratedWrongRepo = await service4.hydrateAndCleanup(currentVersionString: "0.11.1", currentBundleURL: mockApp)
        #expect(hydratedWrongRepo.cachedAvailableRelease == nil)

        // Mismatched architecture -> nil
        let otherArch = (GitHubReleaseUpdater.currentArchitecture == "arm64") ? "x86_64" : "arm64"
        try writeReleaseCache(paths: paths, release: v12, architecture: otherArch)
        let service5 = AppUpdateService(paths: paths)
        let hydratedWrongArch = await service5.hydrateAndCleanup(currentVersionString: "0.11.1", currentBundleURL: mockApp)
        #expect(hydratedWrongArch.cachedAvailableRelease == nil)
    }

    // MARK: - 3. AppPreferencesController Pessimistic Skip Persistence & Rollback

    @Test("AppPreferencesController persists skippedUpdateVersion atomically and rolls back pessimistically on disk error")
    @MainActor
    func preferencesControllerPessimisticPersistAndRollback() async throws {
        let tempDir = try makeIsolatedTempDirectory(prefix: "himalaya-skip-persist")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let paths = AppSupportPaths(rootURL: tempDir)

        // 1. Happy path: atomic persist + reload parity + 0600 permissions
        let controller = AppPreferencesController(paths: paths, enableDiskPersistence: true)
        #expect(controller.skippedUpdateVersion == nil)

        let okResult = await controller.persistSkippedUpdateVersion("0.12.0")
        switch okResult {
        case .success:
            break
        case .failure(let error):
            Issue.record("Expected persistSkippedUpdateVersion to succeed, got \(error)")
        }
        #expect(controller.skippedUpdateVersion == "v0.12.0")

        let reloaded = AppPreferencesController(paths: paths, enableDiskPersistence: true)
        #expect(reloaded.skippedUpdateVersion == "v0.12.0")

        // 2. Reject invalid SemVer without mutating committed value
        let invalidResult = await controller.persistSkippedUpdateVersion("not-a-semver")
        if case .success = invalidResult {
            Issue.record("Invalid SemVer string must be rejected by persistSkippedUpdateVersion")
        }
        #expect(controller.skippedUpdateVersion == "v0.12.0")

        // 3. Pessimistic rollback on real disk write failure (obstacle directory at preferencesURL)
        let failDir = try makeIsolatedTempDirectory(prefix: "himalaya-skip-fail")
        defer { try? FileManager.default.removeItem(at: failDir) }
        let failPaths = AppSupportPaths(rootURL: failDir)
        let failController = AppPreferencesController(paths: failPaths, enableDiskPersistence: true)
        #expect(failController.skippedUpdateVersion == nil)

        // Create a directory at preferencesURL so atomic rename(tmp, preferencesURL) fails with EISDIR
        try FileManager.default.createDirectory(at: failPaths.preferencesURL, withIntermediateDirectories: true)

        let failResult = await failController.persistSkippedUpdateVersion("v0.12.0")
        switch failResult {
        case .success:
            Issue.record("Expected disk failure when preferencesURL is a directory")
        case .failure:
            break
        }
        #expect(failController.skippedUpdateVersion == nil, "Pessimistic rollback must keep skippedUpdateVersion nil on write failure")

        // 4. Stale skip auto-clear when currentVersion >= skippedVersion
        reloaded.clearSkippedUpdateVersionIfStale(currentVersionString: "0.11.1")
        #expect(reloaded.skippedUpdateVersion == "v0.12.0")
        reloaded.clearSkippedUpdateVersionIfStale(currentVersionString: "0.12.0")
        #expect(reloaded.skippedUpdateVersion == nil)
        await reloaded.flushPersistence()
        let afterClear = AppPreferencesController(paths: paths, enableDiskPersistence: true)
        #expect(afterClear.skippedUpdateVersion == nil)
    }

    // MARK: - 4. Cold-Start Staged & Cached-Only Prompts + Mid-Session Silence + Remind Later

    @Test("Cold-start staged & cached-only hydration present prompt cleanly; cached-only Download CTA executes real stageExecutor (anti-I-2)")
    @MainActor
    func coldStartStagedAndCachedOnlyPrompts() async throws {
        let tempDir = try makeIsolatedTempDirectory(prefix: "himalaya-cold-start")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let mockApp = try makeMockSwappableApp(in: tempDir)
        let v12 = makeRelease(tag: "v0.12.0", version: AppSemanticVersion(major: 0, minor: 12, patch: 0))

        // Scenario A: Prior-session verified staged bundle -> prompt opens ready to relaunch
        let pathsStaged = AppSupportPaths(rootURL: tempDir.appendingPathComponent("staged", isDirectory: true))
        _ = try writeVerifiedStagedBundle(paths: pathsStaged, release: v12)
        try writeReleaseCache(paths: pathsStaged, release: v12, lastCheckedAt: Date())

        let prefsStaged = AppPreferencesController(
            paths: pathsStaged,
            enableDiskPersistence: true,
            overridePreferences: AppPreferences(autoCheckForUpdates: false, autoDownloadUpdates: false, updateProxyPolicy: .systemDirect)
        )
        let vmStaged = AppUpdateViewModel(
            preferencesController: prefsStaged,
            paths: pathsStaged,
            enableIO: true,
            overrideVersion: "0.11.1",
            overrideBuild: "111",
            service: AppUpdateService(paths: pathsStaged),
            currentBundleURL: mockApp
        )
        vmStaged.handleAppBootstrapFinished()
        let stagedOpened = await waitUntil { vmStaged.isLaunchPromptPresented }
        #expect(stagedOpened)
        #expect(vmStaged.isLaunchPromptStagedReady)
        #expect(vmStaged.launchPromptRelease == v12)
        #expect(vmStaged.sidebarBadgeTone == .green)

        // Remind Later -> optimistic immediate dismiss, does NOT write skippedUpdateVersion
        vmStaged.remindLaterLaunchPrompt()
        #expect(!vmStaged.isLaunchPromptPresented)
        #expect(vmStaged.launchPromptMachine.state == .suppressedForLaunch)
        #expect(prefsStaged.skippedUpdateVersion == nil)

        // Next launch after Remind Later -> re-prompts cleanly!
        let vmNextLaunch = AppUpdateViewModel(
            preferencesController: prefsStaged,
            paths: pathsStaged,
            enableIO: true,
            overrideVersion: "0.11.1",
            overrideBuild: "111",
            service: AppUpdateService(paths: pathsStaged),
            currentBundleURL: mockApp
        )
        vmNextLaunch.handleAppBootstrapFinished()
        let reOpened = await waitUntil { vmNextLaunch.isLaunchPromptPresented }
        #expect(reOpened, "Remind Later must re-prompt on the next launch")

        // Scenario B: Prior-session cached release ONLY (autoDownloadUpdates=false, zero staged bundle)
        // Verifies I-2: machine baseline becomes .available so installOrRelaunchFromLaunchPrompt() invokes stageExecutor!
        let pathsCached = AppSupportPaths(rootURL: tempDir.appendingPathComponent("cached", isDirectory: true))
        try writeReleaseCache(paths: pathsCached, release: v12, lastCheckedAt: Date())

        let stageInvokedLock = OSAllocatedUnfairLock<Int>(initialState: 0)
        let serviceCached = AppUpdateService(
            paths: pathsCached,
            stageExecutor: { _, _, _, _, _, _, _, _ in
                stageInvokedLock.withLock { $0 += 1 }
                try await Task.sleep(for: .milliseconds(500))
                throw CancellationError()
            }
        )
        let prefsCached = AppPreferencesController(
            paths: pathsCached,
            enableDiskPersistence: true,
            overridePreferences: AppPreferences(autoCheckForUpdates: false, autoDownloadUpdates: false, updateProxyPolicy: .systemDirect)
        )
        let vmCached = AppUpdateViewModel(
            preferencesController: prefsCached,
            paths: pathsCached,
            enableIO: true,
            overrideVersion: "0.11.1",
            overrideBuild: "111",
            service: serviceCached,
            currentBundleURL: mockApp
        )
        vmCached.handleAppBootstrapFinished()
        let cachedOpened = await waitUntil { vmCached.isLaunchPromptPresented }
        #expect(cachedOpened)
        #expect(!vmCached.isLaunchPromptStagedReady)
        #expect(vmCached.machine.baseline == .available)
        #expect(vmCached.sidebarBadgeTone == .amber)

        // Clicking Download & Update in launch prompt MUST invoke stageExecutor (not a dead no-op!)
        vmCached.installOrRelaunchFromLaunchPrompt()
        let startedDownloading = await waitUntil {
            stageInvokedLock.withLock { $0 > 0 } && vmCached.isDownloading
        }
        #expect(startedDownloading, "Cached-only launch prompt primary CTA must start real download")

        // Cancel liveness: user can cancel download in-place while prompt stays open
        vmCached.cancelActiveUpdate()
        #expect(!vmCached.isDownloading)
        #expect(vmCached.isLaunchPromptPresented)
        #expect(vmCached.machine.baseline == .available)
    }

    // MARK: - 5. Mid-Session Discovery Stays Silent Until Next Launch (I-9)

    @Test("Mid-session automatic update discovery never opens launch prompt and transitions to deferredUntilNextLaunch")
    @MainActor
    func midSessionDiscoveryStaysSilent() async throws {
        let tempDir = try makeIsolatedTempDirectory(prefix: "himalaya-mid-session")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let paths = AppSupportPaths(rootURL: tempDir)
        let mockApp = try makeMockSwappableApp(in: tempDir)

        let releaseJSON = Data("""
        {
          "tag_name": "v0.12.0",
          "name": "Himalaya v0.12.0",
          "body": "- Fresh mid-session release",
          "html_url": "https://github.com/admax12959/Himalaya/releases/tag/v0.12.0",
          "published_at": "2026-12-07T00:00:00Z",
          "draft": false,
          "prerelease": false,
          "assets": [
            {
              "name": "Himalaya-0.12.0-\(GitHubReleaseUpdater.currentArchitecture).dmg",
              "browser_download_url": "https://github.com/admax12959/Himalaya/releases/download/v0.12.0/Himalaya-0.12.0-\(GitHubReleaseUpdater.currentArchitecture).dmg",
              "size": 22400000
            }
          ]
        }
        """.utf8)

        let service = AppUpdateService(
            paths: paths,
            checkTransport: { _, _, _ in
                HTTPByteResponse(statusCode: 200, etag: "\"mid-etag\"", data: releaseJSON)
            }
        )
        let prefs = AppPreferencesController(
            paths: paths,
            enableDiskPersistence: true,
            overridePreferences: AppPreferences(autoCheckForUpdates: true, autoDownloadUpdates: false, updateProxyPolicy: .systemDirect)
        )
        let vm = AppUpdateViewModel(
            preferencesController: prefs,
            paths: paths,
            enableIO: true,
            overrideVersion: "0.11.1",
            overrideBuild: "111",
            service: service,
            currentBundleURL: mockApp
        )

        vm.handleAppBootstrapFinished()
        let discovered = await waitUntil { vm.availableRelease?.tagName == "v0.12.0" }
        #expect(discovered)
        #expect(!vm.isLaunchPromptPresented, "Mid-session update discovery must NEVER pop up launch prompt")
        #expect(vm.launchPromptMachine.state == .deferredUntilNextLaunch)

        // Now simulate NEXT launch: persisted release-cache.json from previous session prompts immediately!
        let vmNext = AppUpdateViewModel(
            preferencesController: prefs,
            paths: paths,
            enableIO: true,
            overrideVersion: "0.11.1",
            overrideBuild: "111",
            service: AppUpdateService(paths: paths),
            currentBundleURL: mockApp
        )
        prefs.autoCheckForUpdates = false
        vmNext.handleAppBootstrapFinished()
        let nextOpened = await waitUntil { vmNext.isLaunchPromptPresented }
        #expect(nextOpened, "Prior-session discovered release must prompt on next launch")
        #expect(vmNext.launchPromptRelease?.tagName == "v0.12.0")
    }

    // MARK: - 6. Full Skip Lifecycle: Coyote Time, Rollback, Hitstop, Quit-Swap Safety & Anti-Lockout

    @Test("2-step coyote skip, pessimistic disk rollback, hitstop dismissal, quit-swap protection (I-1), vN+1 auto-unskip, and manual override")
    @MainActor
    func skipLifecycleQuitSwapSafetyAndAntiLockout() async throws {
        let tempDir = try makeIsolatedTempDirectory(prefix: "himalaya-skip-e2e")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let paths = AppSupportPaths(rootURL: tempDir)
        let mockApp = try makeMockSwappableApp(in: tempDir, marker: "running-v0.11.1")
        let v12 = makeRelease(tag: "v0.12.0", version: AppSemanticVersion(major: 0, minor: 12, patch: 0))
        let v13 = makeRelease(tag: "v0.13.0", version: AppSemanticVersion(major: 0, minor: 13, patch: 0))
        let (_, stagedURL) = try writeVerifiedStagedBundle(paths: paths, release: v12, payload: "staged-v0.12.0")
        try writeReleaseCache(paths: paths, release: v12, lastCheckedAt: Date())

        // Part A: Coyote hover pause + disarm timeout
        let prefs = AppPreferencesController(
            paths: paths,
            enableDiskPersistence: true,
            overridePreferences: AppPreferences(autoCheckForUpdates: false, autoDownloadUpdates: false, updateProxyPolicy: .systemDirect)
        )
        let vm = AppUpdateViewModel(
            preferencesController: prefs,
            paths: paths,
            enableIO: true,
            overrideVersion: "0.11.1",
            overrideBuild: "111",
            service: AppUpdateService(paths: paths),
            currentBundleURL: mockApp,
            skipArmInitialDuration: 0.08,
            skipArmCoyoteDuration: 0.06,
            skipHitstopDuration: 0.05
        )
        vm.handleAppBootstrapFinished()
        #expect(await waitUntil { vm.isLaunchPromptPresented })

        vm.armSkipLaunchPrompt()
        #expect(vm.launchPromptMachine.state.isArmingSkip)
        vm.pauseSkipArmTimer()
        try await Task.sleep(for: .milliseconds(120))
        #expect(vm.launchPromptMachine.state.isArmingSkip, "Hovering over armed Skip button must pause disarm timer (Coyote Time)")

        vm.resumeSkipArmTimer()
        let disarmed = await waitUntil(timeoutMs: 1_000) {
            if case .presented = vm.launchPromptMachine.state { return true }
            return false
        }
        #expect(disarmed, "Leaving armed Skip button must disarm after coyote grace")

        // Part B: Pessimistic rollback on disk failure (directory obstacle at preferencesURL)
        try? FileManager.default.removeItem(at: paths.preferencesURL)
        try FileManager.default.createDirectory(at: paths.preferencesURL, withIntermediateDirectories: true)

        vm.armSkipLaunchPrompt()
        vm.confirmSkipLaunchPrompt()
        let rolledBack = await waitUntil(timeoutMs: 1_500) {
            if case .presented = vm.launchPromptMachine.state, vm.launchPromptErrorMessage != nil {
                return true
            }
            return false
        }
        #expect(rolledBack, "Disk write failure must pessimistically roll back to .presented with inline error")
        #expect(prefs.skippedUpdateVersion == nil)
        #expect(vm.isLaunchPromptPresented)
        // D-3 regression: inline error banner uses localized copy and NEVER leaks raw errno/filesystem paths
        let bannerText = try #require(vm.launchPromptErrorMessage)
        #expect(bannerText == prefs.l10n.updatePromptSkipSaveFailed)
        #expect(!bannerText.contains(paths.preferencesURL.path))
        #expect(!bannerText.contains("preferences.json"))

        // Remove obstacle directory so persistence succeeds
        try FileManager.default.removeItem(at: paths.preferencesURL)

        // Part C: Successful 2-step skip -> hitstop -> dismiss -> quit-swap safety (I-1)
        vm.armSkipLaunchPrompt()
        vm.confirmSkipLaunchPrompt()
        let dismissedAfterHitstop = await waitUntil(timeoutMs: 1_500) {
            !vm.isLaunchPromptPresented && vm.launchPromptMachine.state == .suppressedForLaunch
        }
        #expect(dismissedAfterHitstop)
        #expect(prefs.skippedUpdateVersion == "v0.12.0")
        #expect(vm.sidebarBadgeTone == nil, "Skipped update must quiet the Settings sidebar badge")

        // I-1 CRITICAL: Quitting after skipping v0.12.0 MUST NOT force-swap MockTarget.app and MUST preserve staged bundle!
        vm.handleApplicationWillTerminate(isSystemPoweringOff: false)
        let binaryAfterQuit = try String(contentsOf: mockApp.appendingPathComponent("Contents/MacOS/Himalaya"), encoding: .utf8)
        #expect(binaryAfterQuit == "running-v0.11.1", "Quit-time swap must NEVER force-install a user-skipped version")
        #expect(FileManager.default.fileExists(atPath: stagedURL.path), "Skipping must NOT delete or corrupt the verified staged bundle")
        #expect(vm.machine.state != .installOnQuitCompleted, "Quit with skipped staged version must NOT lock machine into .installOnQuitCompleted")

        // Part D: Next launch suppresses skipped v0.12.0 & suppresses automatic background download for v0.12.0
        let reloadedPrefs = AppPreferencesController(paths: paths, enableDiskPersistence: true)
        #expect(reloadedPrefs.skippedUpdateVersion == "v0.12.0")
        reloadedPrefs.autoCheckForUpdates = true
        reloadedPrefs.autoDownloadUpdates = true
        reloadedPrefs.updateProxyPolicy = .systemDirect

        let autoDownloadCountLock = OSAllocatedUnfairLock<Int>(initialState: 0)
        let releaseV12JSON = Data("""
        {
          "tag_name": "v0.12.0",
          "name": "Himalaya v0.12.0",
          "body": "- Same skipped version",
          "html_url": "https://github.com/admax12959/Himalaya/releases/tag/v0.12.0",
          "published_at": "2026-12-07T00:00:00Z",
          "draft": false,
          "prerelease": false,
          "assets": [
            {
              "name": "Himalaya-0.12.0-\(GitHubReleaseUpdater.currentArchitecture).dmg",
              "browser_download_url": "https://github.com/admax12959/Himalaya/releases/download/v0.12.0/Himalaya-0.12.0-\(GitHubReleaseUpdater.currentArchitecture).dmg",
              "size": 22400000
            }
          ]
        }
        """.utf8)
        let pathsSkippedCheck = AppSupportPaths(rootURL: tempDir.appendingPathComponent("skipped-auto", isDirectory: true))
        let prefsSkippedCheck = AppPreferencesController(
            paths: pathsSkippedCheck,
            enableDiskPersistence: true,
            overridePreferences: AppPreferences(
                autoCheckForUpdates: true,
                autoDownloadUpdates: true,
                updateProxyPolicy: .systemDirect,
                skippedUpdateVersion: "v0.12.0"
            )
        )
        try writeReleaseCache(paths: pathsSkippedCheck, release: v12, lastCheckedAt: .distantPast)
        let checkDoneLock = OSAllocatedUnfairLock<Bool>(initialState: false)
        let serviceSkippedCheck = AppUpdateService(
            paths: pathsSkippedCheck,
            checkTransport: { _, _, _ in
                checkDoneLock.withLock { $0 = true }
                return HTTPByteResponse(statusCode: 200, etag: "\"v12\"", data: releaseV12JSON)
            },
            stageExecutor: { _, _, _, _, _, _, _, _ in
                autoDownloadCountLock.withLock { $0 += 1 }
                throw CancellationError()
            }
        )
        let vmSuppressed = AppUpdateViewModel(
            preferencesController: prefsSkippedCheck,
            paths: pathsSkippedCheck,
            enableIO: true,
            overrideVersion: "0.11.1",
            overrideBuild: "111",
            service: serviceSkippedCheck,
            currentBundleURL: mockApp
        )
        vmSuppressed.handleAppBootstrapFinished()
        let checkRan = await waitUntil { checkDoneLock.withLock { $0 } && !vmSuppressed.isChecking }
        #expect(checkRan)
        #expect(!vmSuppressed.isLaunchPromptPresented, "Skipped version v0.12.0 must stay suppressed on next launch")
        #expect(autoDownloadCountLock.withLock { $0 } == 0, "Skipped version must NOT trigger automatic background download")

        // Part E: Manual Settings override MUST clear skip and allow manual install!
        vmSuppressed.installAvailableUpdate()
        let manualStarted = await waitUntil { autoDownloadCountLock.withLock { $0 } == 1 }
        #expect(manualStarted, "Manual install in Settings must always override skip and proceed")
        #expect(prefsSkippedCheck.skippedUpdateVersion == nil, "Manual install must clear skippedUpdateVersion")
        vmSuppressed.cancelActiveUpdate()

        // Part F: Anti-lockout — newer v0.13.0 > skipped v0.12.0 auto-supersedes skip and prompts on next launch!
        try writeReleaseCache(paths: paths, release: v13, lastCheckedAt: Date())
        let prefsForV13 = AppPreferencesController(paths: paths, enableDiskPersistence: true)
        prefsForV13.autoCheckForUpdates = false
        #expect(prefsForV13.skippedUpdateVersion == "v0.12.0")
        let vmV13 = AppUpdateViewModel(
            preferencesController: prefsForV13,
            paths: paths,
            enableIO: true,
            overrideVersion: "0.11.1",
            overrideBuild: "111",
            service: AppUpdateService(paths: paths),
            currentBundleURL: mockApp
        )
        vmV13.handleAppBootstrapFinished()
        let v13Prompted = await waitUntil { vmV13.isLaunchPromptPresented }
        #expect(v13Prompted, "Newer version v0.13.0 > skipped v0.12.0 must auto-supersede skip and prompt on next launch")
        #expect(vmV13.launchPromptRelease == v13)
        #expect(vmV13.machine.baseline == .stagedReadyWithNewerAvailable)
        #expect(!vmV13.isLaunchPromptStagedReady)

        // Part G: Cold-start stale-skip auto-clear when running version >= skipped version
        let prefsUpgraded = AppPreferencesController(paths: paths, enableDiskPersistence: true)
        prefsUpgraded.autoCheckForUpdates = false
        let vmUpgraded = AppUpdateViewModel(
            preferencesController: prefsUpgraded,
            paths: paths,
            enableIO: true,
            overrideVersion: "0.12.0",
            overrideBuild: "120",
            service: AppUpdateService(paths: paths),
            currentBundleURL: mockApp
        )
        vmUpgraded.handleAppBootstrapFinished()
        let cleared = await waitUntil { prefsUpgraded.skippedUpdateVersion == nil }
        #expect(cleared, "Cold-start on v0.12.0 must auto-clear stale skippedUpdateVersion=v0.12.0")
    }

    // MARK: - 7. Non-Writable Bundle & Zero-IO Suppression (I-8)

    @Test("Non-swappable bundle paths (.build, /Volumes) and enableIO=false never present automatic launch prompt")
    @MainActor
    func nonWritableAndZeroIOSuppression() async throws {
        let tempDir = try makeIsolatedTempDirectory(prefix: "himalaya-nonswap")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let paths = AppSupportPaths(rootURL: tempDir)
        let v12 = makeRelease(tag: "v0.12.0", version: AppSemanticVersion(major: 0, minor: 12, patch: 0))
        try writeReleaseCache(paths: paths, release: v12, lastCheckedAt: Date())

        let prefs = AppPreferencesController(
            paths: paths,
            enableDiskPersistence: false,
            overridePreferences: AppPreferences(autoCheckForUpdates: false, autoDownloadUpdates: false, updateProxyPolicy: .systemDirect)
        )

        // Non-swappable `.build` path
        let buildBundleURL = tempDir.appendingPathComponent(".build/debug/Himalaya.app", isDirectory: true)
        let vmDevBuild = AppUpdateViewModel(
            preferencesController: prefs,
            paths: paths,
            enableIO: true,
            overrideVersion: "0.11.1",
            overrideBuild: "111",
            service: AppUpdateService(paths: paths),
            currentBundleURL: buildBundleURL
        )
        vmDevBuild.handleAppBootstrapFinished()
        let settledDev = await waitUntil { vmDevBuild.launchPromptMachine.state == .suppressedForLaunch }
        #expect(settledDev)
        #expect(!vmDevBuild.isLaunchPromptPresented)

        // Zero-IO mode (`--gui-smoke` / `--cli-status`)
        let mockApp = try makeMockSwappableApp(in: tempDir)
        let vmZeroIO = AppUpdateViewModel(
            preferencesController: prefs,
            paths: paths,
            enableIO: false,
            overrideVersion: "0.11.1",
            overrideBuild: "111",
            service: AppUpdateService(paths: paths),
            currentBundleURL: mockApp
        )
        vmZeroIO.handleAppBootstrapFinished()
        #expect(!vmZeroIO.isLaunchPromptPresented)
        #expect(vmZeroIO.launchPromptMachine.state == .hidden)

        // Smoke override works cleanly when enableIO == false
        vmZeroIO.overrideLaunchPromptForSmoke(release: v12, staged: true)
        #expect(vmZeroIO.isLaunchPromptPresented)
        #expect(vmZeroIO.isLaunchPromptStagedReady)
    }

    // MARK: - 8. D-1 & D-2 Regressions: Cold-Start Due Check Deferral & Persist Cancellation Guard

    @Test("D-1 regression: cold-start launch prompt defers overdue automatic check until dismissed so staged CTA/Skip stay instant")
    @MainActor
    func coldStartPromptDefersOverdueAutomaticCheck() async throws {
        let tempDir = try makeIsolatedTempDirectory(prefix: "himalaya-d1-defer-check")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let paths = AppSupportPaths(rootURL: tempDir)
        let mockApp = try makeMockSwappableApp(in: tempDir)
        let v12 = makeRelease(tag: "v0.12.0", version: AppSemanticVersion(major: 0, minor: 12, patch: 0))
        _ = try writeVerifiedStagedBundle(paths: paths, release: v12)
        // Overdue cache (> 24h old) with autoCheckForUpdates enabled
        try writeReleaseCache(paths: paths, release: v12, lastCheckedAt: .distantPast)

        let checkCallCount = OSAllocatedUnfairLock<Int>(initialState: 0)
        let service = AppUpdateService(
            paths: paths,
            checkTransport: { _, _, _ in
                checkCallCount.withLock { $0 += 1 }
                try await Task.sleep(for: .milliseconds(50))
                return HTTPByteResponse(statusCode: 304, etag: "\"test-etag-v0.12.0\"", data: Data())
            }
        )
        let prefs = AppPreferencesController(
            paths: paths,
            enableDiskPersistence: true,
            overridePreferences: AppPreferences(
                autoCheckForUpdates: true,
                autoDownloadUpdates: true,
                updateProxyPolicy: .systemDirect
            )
        )
        let vm = AppUpdateViewModel(
            preferencesController: prefs,
            paths: paths,
            enableIO: true,
            overrideVersion: "0.11.1",
            overrideBuild: "111",
            service: service,
            currentBundleURL: mockApp
        )

        vm.handleAppBootstrapFinished()
        let opened = await waitUntil { vm.isLaunchPromptPresented }
        #expect(opened)
        // Allow any stray automatic check task time to fire if unguarded
        try await Task.sleep(for: .milliseconds(80))
        #expect(vm.isLaunchPromptStagedReady, "Staged ready truth must never flip while launch prompt is presented")
        #expect(!vm.isChecking, "Automatic check must defer while launch prompt is presented")
        #expect(checkCallCount.withLock { $0 } == 0, "Zero network checks may run while launch prompt is open")

        // Skip arming works immediately with zero busy lock
        vm.armSkipLaunchPrompt()
        #expect(vm.launchPromptMachine.state.isArmingSkip)
        vm.disarmSkipLaunchPrompt()

        // Once dismissed via Remind Later, the deferred overdue automatic check runs cleanly in the background
        vm.remindLaterLaunchPrompt()
        #expect(!vm.isLaunchPromptPresented)
        let deferredCheckRan = await waitUntil(timeoutMs: 2_000) {
            checkCallCount.withLock { $0 } == 1 && !vm.isChecking
        }
        #expect(deferredCheckRan, "Overdue automatic check must resume cleanly after launch prompt dismisses")
    }

    @Test("D-2 regression: cancelled persistSkippedUpdateVersion never writes preferences.json or mutates memory")
    @MainActor
    func cancelledPersistSkippedUpdateVersionNeverCommits() async throws {
        let tempDir = try makeIsolatedTempDirectory(prefix: "himalaya-d2-cancel-persist")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let paths = AppSupportPaths(rootURL: tempDir)
        let controller = AppPreferencesController(paths: paths, enableDiskPersistence: true)

        let task = Task { @MainActor in
            await controller.persistSkippedUpdateVersion("v0.12.0")
        }
        task.cancel()
        let result = await task.value
        await controller.flushPersistence()

        if case .success = result {
            Issue.record("Pre-cancelled persistSkippedUpdateVersion must not report success")
        }
        #expect(controller.skippedUpdateVersion == nil)
        #expect(!FileManager.default.fileExists(atPath: paths.preferencesURL.path))
    }

    // MARK: - 9. Multi-Channel Launch Prompt Eligibility, Prerelease Skip Superseding & Cold-Start Channel Cleanup

    @Test("AppUpdateLaunchPromptEligibility enforces channel matching and prerelease maturity skip superseding")
    func launchPromptChannelEligibilityAndPrereleaseSkip() throws {
        let vStable = try #require(AppSemanticVersion(parsing: "0.13.0"))
        let vRC = try #require(AppSemanticVersion(parsing: "0.13.0-rc.1"))
        let vBeta = try #require(AppSemanticVersion(parsing: "0.13.0-beta.1"))
        let vNightly = try #require(AppSemanticVersion(parsing: "0.13.0-nightly.20261208.1"))

        // Stable channel rejects prerelease tags and suffix-free GitHub prereleases fail-closed
        #expect(
            AppUpdateLaunchPromptEligibility.evaluate(
                currentVersionString: "0.12.0",
                candidateVersion: vBeta,
                skippedVersionRaw: nil,
                source: .hydratedPriorSession,
                hasPresentedThisLaunch: false,
                channel: .stable,
                candidateIsPrerelease: true
            ) == .ineligible(.channelMismatch)
        )
        #expect(
            AppUpdateLaunchPromptEligibility.evaluate(
                currentVersionString: "0.12.0",
                candidateVersion: vStable,
                skippedVersionRaw: nil,
                source: .hydratedPriorSession,
                hasPresentedThisLaunch: false,
                channel: .stable,
                candidateIsPrerelease: true
            ) == .ineligible(.channelMismatch)
        )

        // Beta channel accepts beta/rc/stable, rejects nightly
        #expect(
            AppUpdateLaunchPromptEligibility.evaluate(
                currentVersionString: "0.12.0",
                candidateVersion: vBeta,
                skippedVersionRaw: nil,
                source: .hydratedPriorSession,
                hasPresentedThisLaunch: false,
                channel: .beta,
                candidateIsPrerelease: true
            ) == .eligible(version: vBeta)
        )
        #expect(
            AppUpdateLaunchPromptEligibility.evaluate(
                currentVersionString: "0.13.0-beta.1",
                candidateVersion: vRC,
                skippedVersionRaw: nil,
                source: .hydratedPriorSession,
                hasPresentedThisLaunch: false,
                channel: .beta,
                candidateIsPrerelease: true
            ) == .eligible(version: vRC)
        )
        #expect(
            AppUpdateLaunchPromptEligibility.evaluate(
                currentVersionString: "0.12.0",
                candidateVersion: vNightly,
                skippedVersionRaw: nil,
                source: .hydratedPriorSession,
                hasPresentedThisLaunch: false,
                channel: .beta,
                candidateIsPrerelease: true
            ) == .ineligible(.channelMismatch)
        )

        // Nightly channel accepts nightly; skipping nightly is auto-superseded by beta (nightly < beta)
        #expect(
            AppUpdateLaunchPromptEligibility.evaluate(
                currentVersionString: "0.12.0",
                candidateVersion: vNightly,
                skippedVersionRaw: nil,
                source: .hydratedPriorSession,
                hasPresentedThisLaunch: false,
                channel: .nightly,
                candidateIsPrerelease: true
            ) == .eligible(version: vNightly)
        )
        #expect(
            AppUpdateLaunchPromptEligibility.evaluate(
                currentVersionString: "0.12.0",
                candidateVersion: vBeta,
                skippedVersionRaw: "v0.13.0-nightly.20261208.1",
                source: .hydratedPriorSession,
                hasPresentedThisLaunch: false,
                channel: .nightly,
                candidateIsPrerelease: true
            ) == .eligible(version: vBeta)
        )
        #expect(
            AppUpdateLaunchPromptEligibility.isSkippedVersionStale(
                currentVersionString: "0.13.0-beta.1",
                skippedVersionRaw: "v0.13.0-nightly.20261208.1"
            )
        )
    }

    @Test("AppUpdateService.hydrateAndCleanup isolates cached releases by channel and purges channel-ineligible staged bundles on cold start")
    func hydrateAndCleanupChannelIsolationAndStagedPurge() async throws {
        let tempDir = try makeIsolatedTempDirectory(prefix: "himalaya-hydrate-channel")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let paths = AppSupportPaths(rootURL: tempDir)
        let mockApp = try makeMockSwappableApp(in: tempDir)

        let betaRelease = makeRelease(
            tag: "v0.13.0-beta.1",
            version: try #require(AppSemanticVersion(parsing: "0.13.0-beta.1"))
        )
        let betaCache = PersistedUpdateCheckCache(
            repository: GitHubReleaseUpdater.defaultRepository,
            architecture: GitHubReleaseUpdater.currentArchitecture,
            channel: .beta,
            etag: "\"beta-etag\"",
            cachedRelease: betaRelease,
            lastCheckedAt: Date(),
            backoffUntil: nil
        )
        try AtomicFileStore.writeJSON(betaCache, to: paths.updateCacheURL, permissions: 0o600)
        _ = try writeVerifiedStagedBundle(paths: paths, release: betaRelease)

        // Hydrating under .beta returns both staged beta bundle and cached beta release
        let betaService = AppUpdateService(paths: paths)
        let hydratedBeta = await betaService.hydrateAndCleanup(
            currentVersionString: "0.12.0",
            currentBundleURL: mockApp,
            channel: .beta
        )
        #expect(hydratedBeta.channel == .beta)
        #expect(hydratedBeta.stagedManifest?.release.tagName == "v0.13.0-beta.1")
        #expect(hydratedBeta.cachedAvailableRelease?.tagName == "v0.13.0-beta.1")

        // Hydrating under .stable refuses cached beta release AND purges the ineligible beta staged bundle
        let stableService = AppUpdateService(paths: paths)
        let hydratedStable = await stableService.hydrateAndCleanup(
            currentVersionString: "0.12.0",
            currentBundleURL: mockApp,
            channel: .stable
        )
        #expect(hydratedStable.channel == .stable)
        #expect(hydratedStable.stagedManifest == nil)
        #expect(hydratedStable.stagedAppURL == nil)
        #expect(hydratedStable.cachedAvailableRelease == nil)
        #expect(hydratedStable.lastCheckedAt == nil)
        #expect(!FileManager.default.fileExists(atPath: paths.updateStagingDirectoryURL.path))
    }

    @Test("SafeAppTermination executes beforeSchedule synchronously and delivers terminateAction via CFRunLoop(defaultMode)")
    @MainActor
    func safeAppTerminationSchedulesOffMainQueue() {
        var didRunBeforeSchedule = false
        let terminated = OSAllocatedUnfairLock<Bool>(initialState: false)

        SafeAppTermination.requestSafeTermination(
            reason: "unit-test",
            beforeSchedule: {
                didRunBeforeSchedule = true
            },
            terminateAction: {
                terminated.withLock { $0 = true }
            }
        )

        #expect(didRunBeforeSchedule == true)
        #expect(terminated.withLock { $0 } == false, "terminateAction must be deferred to CFRunLoop(defaultMode), not executed synchronously")

        // Drive main runloop in defaultMode briefly so CFRunLoopPerformBlock fires cleanly
        let deadline = Date().addingTimeInterval(1.0)
        while !terminated.withLock({ $0 }) && Date() < deadline {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
        #expect(terminated.withLock { $0 } == true)
    }
}
