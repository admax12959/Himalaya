public import Foundation
public import HimalayaCore
import os

public struct RuntimePayloads: Sendable, Equatable {
    public let interposeDylibURL: URL
    public let gateLauncherURL: URL

    public init(interposeDylibURL: URL, gateLauncherURL: URL) {
        self.interposeDylibURL = interposeDylibURL
        self.gateLauncherURL = gateLauncherURL
    }

    public static func locateDefault() -> RuntimePayloads? {
        let fm = FileManager.default
        var candidateRoots: [URL] = []

        if let resURL = Bundle.main.resourceURL {
            candidateRoots.append(resURL)
        }
        let cwd = URL(fileURLWithPath: fm.currentDirectoryPath, isDirectory: true)
        candidateRoots.append(cwd.appendingPathComponent("build/c", isDirectory: true))
        candidateRoots.append(cwd.appendingPathComponent("build/Himalaya.app/Contents/Resources", isDirectory: true))

        for dir in candidateRoots {
            let dylib = dir.appendingPathComponent("libhimalaya_proxy.dylib")
            let launcher = dir.appendingPathComponent("HimalayaGateLauncher")
            if fm.fileExists(atPath: dylib.path) && fm.isExecutableFile(atPath: launcher.path) {
                return RuntimePayloads(interposeDylibURL: dylib, gateLauncherURL: launcher)
            }
        }
        return nil
    }
}

public enum RuntimeBuilderError: Error, Sendable, Equatable, LocalizedError {
    case missingSourceApp(String)
    case missingPayloads
    case missingBundleExecutable(String)
    case stageFailed(RuntimeBuildStage, String)

    public var errorDescription: String? {
        switch self {
        case .missingSourceApp(let path): return "Source app not found: \(path)"
        case .missingPayloads: return "Missing Himalaya C11 engine payloads (libhimalaya_proxy.dylib / HimalayaGateLauncher)"
        case .missingBundleExecutable(let path): return "Missing executable in bundle: \(path)"
        case .stageFailed(let stage, let detail): return "Build failed at \(stage): \(detail)"
        }
    }
}

/// Builds an isolated, ad-hoc re-signed runtime copy of a macOS `.app` bundle with HimalayaGateLauncher
/// and libhimalaya_proxy.dylib, without ever modifying the source `.app`.
/// Drives `HimalayaCore.RuntimeBuildMachine` explicitly and reuses `AsyncProcessRunner` to eliminate
/// 64 KB pipe deadlocks. Hot proxy updates write only external `proxy.env`, keeping
/// `codesign --verify --deep --strict` permanently valid.
public struct RuntimeBuilder: Sendable {
    private static let logger = Logger(subsystem: "dev.himalaya.infra", category: "RuntimeBuilder")
    public let paths: AppSupportPaths

    public init(paths: AppSupportPaths = AppSupportPaths()) {
        self.paths = paths
    }

    public func buildIsolatedCopy(
        sourceAppURL: URL,
        payloads: RuntimePayloads,
        targetAppName: String? = nil,
        onStage: (@Sendable (RuntimeBuildStage) -> Void)? = nil
    ) throws -> URL {
        try executeBuild(
            sourceAppURL: sourceAppURL,
            payloads: payloads,
            targetAppName: targetAppName,
            onStage: onStage
        )
    }

    /// Non-blocking async variant that runs all external tools (`ditto`, `xattr`, `codesign`) via `AsyncProcessRunner.run`
    /// without occupying Swift's Cooperative Thread Pool.
    public func buildIsolatedCopyAsync(
        sourceAppURL: URL,
        payloads: RuntimePayloads,
        targetAppName: String? = nil,
        onStage: (@Sendable (RuntimeBuildStage) -> Void)? = nil
    ) async throws -> URL {
        try await executeBuildAsync(
            sourceAppURL: sourceAppURL,
            payloads: payloads,
            targetAppName: targetAppName,
            onStage: onStage
        )
    }

    public func verifySignature(at appURL: URL) -> Bool {
        let res = runToolSync("/usr/bin/codesign", ["--verify", "--deep", "--strict", appURL.path])
        if res.exitCode == 0 {
            AppLogCenter.shared.debug(
                category: .runtime,
                source: "RuntimeBuilder",
                "Signature verified for \(appURL.lastPathComponent)"
            )
            return true
        }
        AppLogCenter.shared.warning(
            category: .runtime,
            source: "RuntimeBuilder",
            "Signature verification failed for \(appURL.lastPathComponent): \(res.stderr.trimmingCharacters(in: .whitespacesAndNewlines))"
        )
        return false
    }

    public func verifySignatureAsync(at appURL: URL) async -> Bool {
        let res = await runToolAsync("/usr/bin/codesign", ["--verify", "--deep", "--strict", appURL.path])
        if res.exitCode == 0 {
            AppLogCenter.shared.debug(
                category: .runtime,
                source: "RuntimeBuilder",
                "Signature verified for \(appURL.lastPathComponent)"
            )
            return true
        }
        AppLogCenter.shared.warning(
            category: .runtime,
            source: "RuntimeBuilder",
            "Signature verification failed for \(appURL.lastPathComponent): \(res.stderr.trimmingCharacters(in: .whitespacesAndNewlines))"
        )
        return false
    }

    // MARK: - Synchronous Build Execution

    private func executeBuild(
        sourceAppURL: URL,
        payloads: RuntimePayloads,
        targetAppName: String?,
        onStage: (@Sendable (RuntimeBuildStage) -> Void)?
    ) throws -> URL {
        let fm = FileManager.default
        let prep = try prepareStaging(sourceAppURL: sourceAppURL, payloads: payloads, targetAppName: targetAppName)
        var machine = RuntimeBuildMachine(initialState: prep.hadPreviousValid ? .hotReady : .notBuilt)
        _ = machine.transition(event: .forceRebuild)

        defer { cleanupStagingDir(prep.stagingDir) }

        do {
            AppLogCenter.shared.info(
                category: .runtime,
                source: "RuntimeBuilder",
                "Starting isolated runtime build for \(sourceAppURL.lastPathComponent)"
            )

            // Stage 1: stagingCopy
            onStage?(.stagingCopy)
            AppLogCenter.shared.debug(category: .runtime, source: "RuntimeBuilder", "Stage 1/6: stagingCopy")
            let copyRes = runToolSync("/usr/bin/ditto", [sourceAppURL.path, prep.stagedAppURL.path])
            guard copyRes.exitCode == 0 else {
                throw RuntimeBuilderError.stageFailed(.stagingCopy, copyRes.stderr)
            }
            _ = machine.transition(event: .stageSucceeded)

            // Stage 2: installingPayloads
            onStage?(.installingPayloads)
            AppLogCenter.shared.debug(category: .runtime, source: "RuntimeBuilder", "Stage 2/6: installingPayloads")
            let installed = try installPayloads(stagedAppURL: prep.stagedAppURL, payloads: payloads)
            _ = machine.transition(event: .stageSucceeded)

            // Stage 3: rewritingPlists / entitlements preparation
            onStage?(.rewritingPlists)
            AppLogCenter.shared.debug(category: .runtime, source: "RuntimeBuilder", "Stage 3/6: rewritingPlists")
            let entTempDir = prep.stagingDir.appendingPathComponent("entitlements", isDirectory: true)
            try fm.createDirectory(at: entTempDir, withIntermediateDirectories: true)
            _ = machine.transition(event: .stageSucceeded)

            // Stage 4: signing (strip xattrs, then bottom-up: dylib -> nested helper apps -> real exec -> main exec -> app)
            onStage?(.signing)
            AppLogCenter.shared.debug(category: .runtime, source: "RuntimeBuilder", "Stage 4/6: signing")
            let xattrRes = runToolSync("/usr/bin/xattr", ["-cr", prep.stagedAppURL.path])
            if xattrRes.exitCode != 0 {
                Self.logger.debug("xattr -cr on staged app returned \(xattrRes.exitCode): \(xattrRes.stderr, privacy: .public)")
            }
            try adHocSignSync(target: installed.destDylibURL, entitlementsURL: nil)

            let frameworksDir = prep.stagedAppURL.appendingPathComponent("Contents/Frameworks", isDirectory: true)
            if fm.fileExists(atPath: frameworksDir.path) {
                let nestedApps = findNestedAppBundles(in: frameworksDir)
                for (idx, nestedApp) in nestedApps.enumerated() {
                    let entURL = try writeMergedEntitlementsSync(for: nestedApp, index: idx, in: entTempDir)
                    try adHocSignSync(target: nestedApp, entitlementsURL: entURL)
                }
            }

            // IMPORTANT: Stage 2 already moved the original executable to `installed.realExecURL`
            // and placed `HimalayaGateLauncher` at `installed.origExecURL`. Reading entitlements from
            // `prep.stagedAppURL` would read the unsigned/entitlement-free launcher and wipe
            // Electron's `com.apple.security.cs.allow-jit`, causing V8 SIGTRAP on Apple Silicon.
            let mainEntURL = try writeMergedEntitlementsSync(for: installed.realExecURL, index: 9999, in: entTempDir)
            try adHocSignSync(target: installed.realExecURL, entitlementsURL: mainEntURL)
            try adHocSignSync(target: installed.origExecURL, entitlementsURL: mainEntURL)
            try adHocSignSync(target: prep.stagedAppURL, entitlementsURL: mainEntURL)
            _ = machine.transition(event: .stageSucceeded)

            // Stage 5: verifying (`codesign --verify --deep --strict`)
            onStage?(.verifying)
            AppLogCenter.shared.debug(category: .runtime, source: "RuntimeBuilder", "Stage 5/6: verifying")
            let verify = runToolSync("/usr/bin/codesign", ["--verify", "--deep", "--strict", prep.stagedAppURL.path])
            guard verify.exitCode == 0 else {
                throw RuntimeBuilderError.stageFailed(.verifying, verify.stderr)
            }
            _ = machine.transition(event: .stageSucceeded)

            // Stage 6: swapping (atomic swap preserving previous valid copy if swap fails)
            onStage?(.swapping)
            AppLogCenter.shared.debug(category: .runtime, source: "RuntimeBuilder", "Stage 6/6: swapping")
            try swapStagedApp(stagedAppURL: prep.stagedAppURL, finalAppURL: prep.finalAppURL)
            _ = machine.transition(event: .stageSucceeded)

            AppLogCenter.shared.info(
                category: .runtime,
                source: "RuntimeBuilder",
                "Completed isolated runtime build for \(prep.finalAppURL.lastPathComponent)"
            )
            return prep.finalAppURL
        } catch {
            _ = machine.transition(event: .stageFailed)
            Self.logger.error(
                "Isolated runtime build failed (preservedPrevious=\(machine.hasUsableRuntime)): \(error.localizedDescription, privacy: .public)"
            )
            AppLogCenter.shared.error(
                category: .runtime,
                source: "RuntimeBuilder",
                "Isolated runtime build failed (preservedPrevious=\(machine.hasUsableRuntime)): \(error.localizedDescription)"
            )
            throw error
        }
    }

    // MARK: - Asynchronous Build Execution

    private func executeBuildAsync(
        sourceAppURL: URL,
        payloads: RuntimePayloads,
        targetAppName: String?,
        onStage: (@Sendable (RuntimeBuildStage) -> Void)?
    ) async throws -> URL {
        let prep = try prepareStaging(sourceAppURL: sourceAppURL, payloads: payloads, targetAppName: targetAppName)
        var machine = RuntimeBuildMachine(initialState: prep.hadPreviousValid ? .hotReady : .notBuilt)
        _ = machine.transition(event: .forceRebuild)

        defer { cleanupStagingDir(prep.stagingDir) }

        do {
            AppLogCenter.shared.info(
                category: .runtime,
                source: "RuntimeBuilder",
                "Starting isolated runtime async build for \(sourceAppURL.lastPathComponent)"
            )

            // Stage 1: stagingCopy
            onStage?(.stagingCopy)
            AppLogCenter.shared.debug(category: .runtime, source: "RuntimeBuilder", "Stage 1/6: stagingCopy")
            let copyRes = await runToolAsync("/usr/bin/ditto", [sourceAppURL.path, prep.stagedAppURL.path])
            guard copyRes.exitCode == 0 else {
                throw RuntimeBuilderError.stageFailed(.stagingCopy, copyRes.stderr)
            }
            _ = machine.transition(event: .stageSucceeded)

            // Stage 2: installingPayloads
            onStage?(.installingPayloads)
            AppLogCenter.shared.debug(category: .runtime, source: "RuntimeBuilder", "Stage 2/6: installingPayloads")
            let installed = try installPayloads(stagedAppURL: prep.stagedAppURL, payloads: payloads)
            _ = machine.transition(event: .stageSucceeded)

            // Stage 3: rewritingPlists / entitlements preparation
            onStage?(.rewritingPlists)
            AppLogCenter.shared.debug(category: .runtime, source: "RuntimeBuilder", "Stage 3/6: rewritingPlists")
            let entTempDir = prep.stagingDir.appendingPathComponent("entitlements", isDirectory: true)
            try FileManager.default.createDirectory(at: entTempDir, withIntermediateDirectories: true)
            _ = machine.transition(event: .stageSucceeded)

            // Stage 4: signing (strip xattrs, then bottom-up)
            onStage?(.signing)
            AppLogCenter.shared.debug(category: .runtime, source: "RuntimeBuilder", "Stage 4/6: signing")
            let xattrRes = await runToolAsync("/usr/bin/xattr", ["-cr", prep.stagedAppURL.path])
            if xattrRes.exitCode != 0 {
                Self.logger.debug("xattr -cr on staged app returned \(xattrRes.exitCode): \(xattrRes.stderr, privacy: .public)")
            }
            try await adHocSignAsync(target: installed.destDylibURL, entitlementsURL: nil)

            let frameworksDir = prep.stagedAppURL.appendingPathComponent("Contents/Frameworks", isDirectory: true)
            if FileManager.default.fileExists(atPath: frameworksDir.path) {
                let nestedApps = findNestedAppBundles(in: frameworksDir)
                for (idx, nestedApp) in nestedApps.enumerated() {
                    let entURL = try await writeMergedEntitlementsAsync(for: nestedApp, index: idx, in: entTempDir)
                    try await adHocSignAsync(target: nestedApp, entitlementsURL: entURL)
                }
            }

            // IMPORTANT: Extract entitlements from `installed.realExecURL` (original binary before re-sign),
            // never `prep.stagedAppURL` (whose main executable was already swapped to HimalayaGateLauncher).
            let mainEntURL = try await writeMergedEntitlementsAsync(for: installed.realExecURL, index: 9999, in: entTempDir)
            try await adHocSignAsync(target: installed.realExecURL, entitlementsURL: mainEntURL)
            try await adHocSignAsync(target: installed.origExecURL, entitlementsURL: mainEntURL)
            try await adHocSignAsync(target: prep.stagedAppURL, entitlementsURL: mainEntURL)
            _ = machine.transition(event: .stageSucceeded)

            // Stage 5: verifying (`codesign --verify --deep --strict`)
            onStage?(.verifying)
            AppLogCenter.shared.debug(category: .runtime, source: "RuntimeBuilder", "Stage 5/6: verifying")
            let verify = await runToolAsync("/usr/bin/codesign", ["--verify", "--deep", "--strict", prep.stagedAppURL.path])
            guard verify.exitCode == 0 else {
                throw RuntimeBuilderError.stageFailed(.verifying, verify.stderr)
            }
            _ = machine.transition(event: .stageSucceeded)

            // Stage 6: swapping
            onStage?(.swapping)
            AppLogCenter.shared.debug(category: .runtime, source: "RuntimeBuilder", "Stage 6/6: swapping")
            try swapStagedApp(stagedAppURL: prep.stagedAppURL, finalAppURL: prep.finalAppURL)
            _ = machine.transition(event: .stageSucceeded)

            AppLogCenter.shared.info(
                category: .runtime,
                source: "RuntimeBuilder",
                "Completed isolated runtime async build for \(prep.finalAppURL.lastPathComponent)"
            )
            return prep.finalAppURL
        } catch {
            _ = machine.transition(event: .stageFailed)
            Self.logger.error(
                "Isolated runtime async build failed (preservedPrevious=\(machine.hasUsableRuntime)): \(error.localizedDescription, privacy: .public)"
            )
            AppLogCenter.shared.error(
                category: .runtime,
                source: "RuntimeBuilder",
                "Isolated runtime async build failed (preservedPrevious=\(machine.hasUsableRuntime)): \(error.localizedDescription)"
            )
            throw error
        }
    }

    // MARK: - Shared Helpers

    private struct StagingPrep {
        let finalAppURL: URL
        let stagingDir: URL
        let stagedAppURL: URL
        let hadPreviousValid: Bool
    }

    private struct InstalledPayloads {
        let origExecURL: URL
        let realExecURL: URL
        let destDylibURL: URL
    }

    private func prepareStaging(
        sourceAppURL: URL,
        payloads: RuntimePayloads,
        targetAppName: String?
    ) throws -> StagingPrep {
        let fm = FileManager.default
        guard fm.fileExists(atPath: sourceAppURL.path) else {
            throw RuntimeBuilderError.missingSourceApp(sourceAppURL.path)
        }
        guard fm.fileExists(atPath: payloads.interposeDylibURL.path),
              fm.isExecutableFile(atPath: payloads.gateLauncherURL.path)
        else {
            throw RuntimeBuilderError.missingPayloads
        }

        try paths.ensureBaseDirectories()

        let appName = targetAppName ?? sourceAppURL.lastPathComponent
        let finalAppURL = paths.runtimeAppURL(appName: appName)
        let hadPreviousValid = fm.fileExists(atPath: finalAppURL.path)
        let stagingDir = paths.runtimeDirectoryURL
            .appendingPathComponent(".staging-\(UUID().uuidString)", isDirectory: true)
        let stagedAppURL = stagingDir.appendingPathComponent(appName, isDirectory: true)

        try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        return StagingPrep(
            finalAppURL: finalAppURL,
            stagingDir: stagingDir,
            stagedAppURL: stagedAppURL,
            hadPreviousValid: hadPreviousValid
        )
    }

    private func installPayloads(stagedAppURL: URL, payloads: RuntimePayloads) throws -> InstalledPayloads {
        let fm = FileManager.default
        guard let execName = readCFBundleExecutable(at: stagedAppURL) else {
            throw RuntimeBuilderError.missingBundleExecutable(stagedAppURL.path)
        }
        let macOSDir = stagedAppURL.appendingPathComponent("Contents/MacOS", isDirectory: true)
        let resourcesDir = stagedAppURL.appendingPathComponent("Contents/Resources", isDirectory: true)
        try fm.createDirectory(at: resourcesDir, withIntermediateDirectories: true)

        let origExecURL = macOSDir.appendingPathComponent(execName)
        let realExecURL = macOSDir.appendingPathComponent("\(execName).real")
        guard fm.isExecutableFile(atPath: origExecURL.path) else {
            throw RuntimeBuilderError.missingBundleExecutable(origExecURL.path)
        }

        try fm.moveItem(at: origExecURL, to: realExecURL)
        try fm.copyItem(at: payloads.gateLauncherURL, to: origExecURL)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: origExecURL.path)

        let destDylibURL = resourcesDir.appendingPathComponent("libhimalaya_proxy.dylib")
        if fm.fileExists(atPath: destDylibURL.path) {
            try fm.removeItem(at: destDylibURL)
        }
        try fm.copyItem(at: payloads.interposeDylibURL, to: destDylibURL)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: destDylibURL.path)

        return InstalledPayloads(
            origExecURL: origExecURL,
            realExecURL: realExecURL,
            destDylibURL: destDylibURL
        )
    }

    private func swapStagedApp(stagedAppURL: URL, finalAppURL: URL) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: finalAppURL.path) {
            _ = try fm.replaceItemAt(finalAppURL, withItemAt: stagedAppURL, backupItemName: nil, options: [])
        } else {
            try fm.moveItem(at: stagedAppURL, to: finalAppURL)
        }
    }

    private func cleanupStagingDir(_ stagingDir: URL) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: stagingDir.path) else { return }
        do {
            try fm.removeItem(at: stagingDir)
        } catch {
            Self.logger.error("Failed removing runtime staging directory \(stagingDir.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
    }

    private func readCFBundleExecutable(at appURL: URL) -> String? {
        let plistURL = appURL.appendingPathComponent("Contents/Info.plist")
        do {
            let data = try Data(contentsOf: plistURL)
            guard let dict = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
                Self.logger.error("Info.plist root is not a dictionary at \(plistURL.path, privacy: .public)")
                return nil
            }
            return dict["CFBundleExecutable"] as? String
        } catch {
            Self.logger.error("Failed reading Info.plist at \(plistURL.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    private func findNestedAppBundles(in frameworksDir: URL) -> [URL] {
        do {
            let items = try FileManager.default.contentsOfDirectory(at: frameworksDir, includingPropertiesForKeys: nil)
            return items
                .filter { $0.pathExtension == "app" }
                .sorted { $0.path.count > $1.path.count }
        } catch {
            Self.logger.error("Failed enumerating Frameworks directory at \(frameworksDir.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return []
        }
    }

    private func writeMergedEntitlementsSync(for targetURL: URL, index: Int, in dir: URL) throws -> URL {
        let existing = parseEntitlementsOutput(
            runToolSync("/usr/bin/codesign", ["-d", "--entitlements", "-", "--xml", targetURL.path])
        )
        let merged = try EntitlementsMerger.merge(existingPlistData: existing)
        let url = dir.appendingPathComponent("ent-\(index).plist")
        try merged.write(to: url, options: .atomic)
        return url
    }

    private func writeMergedEntitlementsAsync(for targetURL: URL, index: Int, in dir: URL) async throws -> URL {
        let existing = parseEntitlementsOutput(
            await runToolAsync("/usr/bin/codesign", ["-d", "--entitlements", "-", "--xml", targetURL.path])
        )
        let merged = try EntitlementsMerger.merge(existingPlistData: existing)
        let url = dir.appendingPathComponent("ent-\(index).plist")
        try merged.write(to: url, options: .atomic)
        return url
    }

    private func parseEntitlementsOutput(_ res: SubprocessOutput) -> Data? {
        guard res.exitCode == 0, !res.stdout.isEmpty else { return nil }
        let trimmed = res.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.contains("<plist") else { return nil }
        return Data(trimmed.utf8)
    }

    private func adHocSignSync(target: URL, entitlementsURL: URL?) throws {
        let res = runToolSync("/usr/bin/codesign", signingArguments(for: target, entitlementsURL: entitlementsURL))
        guard res.exitCode == 0 else {
            throw RuntimeBuilderError.stageFailed(.signing, "\(target.lastPathComponent): \(res.stderr)")
        }
    }

    private func adHocSignAsync(target: URL, entitlementsURL: URL?) async throws {
        let res = await runToolAsync("/usr/bin/codesign", signingArguments(for: target, entitlementsURL: entitlementsURL))
        guard res.exitCode == 0 else {
            throw RuntimeBuilderError.stageFailed(.signing, "\(target.lastPathComponent): \(res.stderr)")
        }
    }

    private func signingArguments(for target: URL, entitlementsURL: URL?) -> [String] {
        var args = ["--force", "--sign", "-", "--options", "runtime"]
        if let entitlementsURL {
            args.append(contentsOf: ["--entitlements", entitlementsURL.path])
        }
        args.append(target.path)
        return args
    }

    private func runToolSync(_ path: String, _ args: [String]) -> SubprocessOutput {
        AsyncProcessRunner.runSync(
            executable: URL(fileURLWithPath: path),
            arguments: args,
            timeout: .seconds(120)
        )
    }

    private func runToolAsync(_ path: String, _ args: [String]) async -> SubprocessOutput {
        await AsyncProcessRunner.run(
            executable: URL(fileURLWithPath: path),
            arguments: args,
            timeout: .seconds(120)
        )
    }
}
