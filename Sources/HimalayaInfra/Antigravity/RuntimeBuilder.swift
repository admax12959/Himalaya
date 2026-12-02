public import Foundation
public import HimalayaCore
import CryptoKit
import Darwin
import os

public struct RuntimePayloads: Sendable, Equatable {
    public let interposeDylibURL: URL
    public let gateLauncherURL: URL

    public init(interposeDylibURL: URL, gateLauncherURL: URL) {
        self.interposeDylibURL = interposeDylibURL
        self.gateLauncherURL = gateLauncherURL
    }

    public static func locateDefault() -> RuntimePayloads? {
        locateDefault(
            bundlePath: Bundle.main.bundlePath,
            resourceURL: Bundle.main.resourceURL,
            currentDirectoryPath: FileManager.default.currentDirectoryPath
        )
    }

    /// Resolves C11 runtime payloads. When running from a packaged `.app` bundle,
    /// ONLY searches inside the app bundle's `Resources` directory and NEVER falls back
    /// to CWD `./build/c` (preventing untrusted working-directory payload hijacking).
    public static func locateDefault(
        bundlePath: String,
        resourceURL: URL?,
        currentDirectoryPath: String
    ) -> RuntimePayloads? {
        let fm = FileManager.default
        var candidateRoots: [URL] = []

        if let resURL = resourceURL {
            candidateRoots.append(resURL)
        }
        if !bundlePath.hasSuffix(".app") {
            let cwd = URL(fileURLWithPath: currentDirectoryPath, isDirectory: true)
            candidateRoots.append(cwd.appendingPathComponent("build/c", isDirectory: true))
            candidateRoots.append(cwd.appendingPathComponent("build/Himalaya.app/Contents/Resources", isDirectory: true))
        }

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

public enum MachOFileKind: Sendable, Equatable {
    case execute
    case dylibOrBundle
    case nonMachO
}

public struct RuntimeManifest: Codable, Sendable, Equatable {
    public let schemaVersion: Int
    public let sourcePath: String
    public let sourceShortVersion: String
    public let sourceBundleVersion: String
    public let sourceExecutableMtime: Double
    public let hostAppVersion: String
    public let payloadsDigest: String

    public init(
        schemaVersion: Int,
        sourcePath: String,
        sourceShortVersion: String,
        sourceBundleVersion: String,
        sourceExecutableMtime: Double,
        hostAppVersion: String,
        payloadsDigest: String
    ) {
        self.schemaVersion = schemaVersion
        self.sourcePath = sourcePath
        self.sourceShortVersion = sourceShortVersion
        self.sourceBundleVersion = sourceBundleVersion
        self.sourceExecutableMtime = sourceExecutableMtime
        self.hostAppVersion = hostAppVersion
        self.payloadsDigest = payloadsDigest
    }
}

public struct RuntimeFreshnessDiagnosis: Sendable, Equatable {
    public let reason: RuntimeFreshnessReason
    public let manifest: RuntimeManifest?
    public let bundleSizeBytes: UInt64?

    public init(
        reason: RuntimeFreshnessReason,
        manifest: RuntimeManifest? = nil,
        bundleSizeBytes: UInt64? = nil
    ) {
        self.reason = reason
        self.manifest = manifest
        self.bundleSizeBytes = bundleSizeBytes
    }

    public var isUpToDate: Bool {
        reason.isUpToDate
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
    public static let runtimeManifestSchemaVersion = 3
    public static let runtimeManifestFileName = "himalaya-runtime-manifest.json"

    private static let logger = Logger(subsystem: "dev.himalaya.infra", category: "RuntimeBuilder")
    public let paths: AppSupportPaths

    public init(paths: AppSupportPaths = AppSupportPaths()) {
        self.paths = paths
    }

    /// Returns the current host app version identifier (`<CFBundleShortVersionString>+<CFBundleVersion>`)
    /// recorded in `RuntimeManifest` so Himalaya self-updates automatically invalidate stale runtime copies.
    public static func currentHostAppVersion(bundle: Bundle = .main) -> String {
        let rawShort = (bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let shortVersion = (rawShort?.isEmpty == false) ? rawShort! : "dev"
        let rawBuild = (bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let buildNumber = (rawBuild?.isEmpty == false) ? rawBuild! : "0"
        return "\(shortVersion)+\(buildNumber)"
    }

    /// Computes a combined streaming SHA-256 hex digest over `libhimalaya_proxy.dylib` and `HimalayaGateLauncher`.
    /// Domain-separates each file with its label and byte length so content boundaries are unambiguous.
    public static func computePayloadsDigest(for payloads: RuntimePayloads) -> String? {
        var hasher = SHA256()
        let entries: [(label: String, url: URL)] = [
            ("libhimalaya_proxy.dylib", payloads.interposeDylibURL),
            ("HimalayaGateLauncher", payloads.gateLauncherURL)
        ]

        for entry in entries {
            hasher.update(data: Data(entry.label.utf8))
            hasher.update(data: Data([0]))

            do {
                let handle = try FileHandle(forReadingFrom: entry.url)
                defer {
                    do {
                        try handle.close()
                    } catch {
                        Self.logger.debug(
                            "Failed closing payload file handle \(entry.url.path, privacy: .public): \(error.localizedDescription, privacy: .public)"
                        )
                    }
                }

                var byteCount: UInt64 = 0
                while true {
                    guard let chunk = try handle.read(upToCount: 65_536), !chunk.isEmpty else {
                        break
                    }
                    hasher.update(data: chunk)
                    byteCount &+= UInt64(chunk.count)
                }

                var bigEndianCount = byteCount.bigEndian
                withUnsafeBytes(of: &bigEndianCount) { raw in
                    hasher.update(bufferPointer: raw)
                }
            } catch {
                Self.logger.warning(
                    "Failed computing SHA-256 digest for runtime payload \(entry.label, privacy: .public) at \(entry.url.path, privacy: .public): \(error.localizedDescription, privacy: .public)"
                )
                return nil
            }
        }

        let digest = hasher.finalize()
        return digest.map { String(format: "%02x", $0) }.joined()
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
    /// Supports both rollback-safe `.standard` rebuild and full `.clean` rebuild.
    public func buildIsolatedCopyAsync(
        sourceAppURL: URL,
        payloads: RuntimePayloads,
        targetAppName: String? = nil,
        mode: RuntimeBuildMode = .standard,
        protectedSourcePaths: [String] = [],
        processController: any RuntimeProcessController = WorkspaceRuntimeProcessController(),
        onStage: (@Sendable (RuntimeBuildStage) -> Void)? = nil
    ) async throws -> URL {
        try await executeBuildAsync(
            sourceAppURL: sourceAppURL,
            payloads: payloads,
            targetAppName: targetAppName,
            mode: mode,
            protectedSourcePaths: protectedSourcePaths,
            processController: processController,
            onStage: onStage
        )
    }

    /// Diagnoses whether the isolated runtime copy is fresh, returning the exact invalidation reason,
    /// parsed manifest (if present), and on-disk bundle size.
    public func diagnoseRuntimeFreshness(
        sourceAppURL: URL,
        runtimeAppURL: URL,
        payloads: RuntimePayloads? = RuntimePayloads.locateDefault(),
        hostAppVersion: String = RuntimeBuilder.currentHostAppVersion()
    ) async -> RuntimeFreshnessDiagnosis {
        let fm = FileManager.default
        guard fm.fileExists(atPath: runtimeAppURL.path) else {
            return RuntimeFreshnessDiagnosis(reason: .notBuilt)
        }

        let bundleSize = RuntimeMaintenanceService.computeItemSizeBytes(at: runtimeAppURL)
        guard fm.fileExists(atPath: sourceAppURL.path) else {
            return RuntimeFreshnessDiagnosis(reason: .sourceAppChanged, manifest: nil, bundleSizeBytes: bundleSize)
        }

        let manifestURL = runtimeAppURL
            .appendingPathComponent("Contents/Resources", isDirectory: true)
            .appendingPathComponent(Self.runtimeManifestFileName, isDirectory: false)

        guard let manifest = try? AtomicFileStore.readJSON(RuntimeManifest.self, from: manifestURL),
              manifest.schemaVersion == Self.runtimeManifestSchemaVersion,
              !manifest.payloadsDigest.isEmpty
        else {
            return RuntimeFreshnessDiagnosis(reason: .manifestMissingOrCorrupt, manifest: nil, bundleSizeBytes: bundleSize)
        }

        guard let expected = buildManifest(
            for: sourceAppURL,
            payloads: payloads,
            hostAppVersion: hostAppVersion
        ) else {
            return RuntimeFreshnessDiagnosis(reason: .sourceAppChanged, manifest: manifest, bundleSizeBytes: bundleSize)
        }

        guard manifest.sourcePath == expected.sourcePath,
              manifest.sourceShortVersion == expected.sourceShortVersion,
              manifest.sourceBundleVersion == expected.sourceBundleVersion,
              abs(manifest.sourceExecutableMtime - expected.sourceExecutableMtime) < 0.001
        else {
            return RuntimeFreshnessDiagnosis(reason: .sourceAppChanged, manifest: manifest, bundleSizeBytes: bundleSize)
        }

        guard manifest.hostAppVersion == expected.hostAppVersion else {
            return RuntimeFreshnessDiagnosis(reason: .hostAppUpdated, manifest: manifest, bundleSizeBytes: bundleSize)
        }

        if payloads != nil {
            guard manifest.payloadsDigest == expected.payloadsDigest else {
                return RuntimeFreshnessDiagnosis(reason: .payloadsChanged, manifest: manifest, bundleSizeBytes: bundleSize)
            }
        } else if Bundle.main.bundlePath.hasSuffix(".app") {
            return RuntimeFreshnessDiagnosis(reason: .payloadsChanged, manifest: manifest, bundleSizeBytes: bundleSize)
        }

        guard let execName = readInfoPlistMetadata(at: sourceAppURL)?.executableName else {
            return RuntimeFreshnessDiagnosis(reason: .executableMissing, manifest: manifest, bundleSizeBytes: bundleSize)
        }

        let sourceExecURL = sourceAppURL
            .appendingPathComponent("Contents/MacOS", isDirectory: true)
            .appendingPathComponent(execName, isDirectory: false)
        let realExecURL = runtimeAppURL
            .appendingPathComponent("Contents/MacOS", isDirectory: true)
            .appendingPathComponent("\(execName).real", isDirectory: false)

        guard fm.isExecutableFile(atPath: realExecURL.path) else {
            return RuntimeFreshnessDiagnosis(reason: .executableMissing, manifest: manifest, bundleSizeBytes: bundleSize)
        }

        let realEntData = parseEntitlementsOutput(
            await runToolAsync("/usr/bin/codesign", ["-d", "--entitlements", "-", "--xml", realExecURL.path])
        )
        guard let realEntData,
              let realKeys = try? EntitlementsMerger.extractKeys(from: realEntData),
              realKeys["com.apple.security.cs.allow-dyld-environment-variables"] == true
        else {
            return RuntimeFreshnessDiagnosis(reason: .entitlementsDrifted, manifest: manifest, bundleSizeBytes: bundleSize)
        }

        if let sourceEntData = parseEntitlementsOutput(
            await runToolAsync("/usr/bin/codesign", ["-d", "--entitlements", "-", "--xml", sourceExecURL.path])
        ),
           let sourceKeys = try? EntitlementsMerger.extractKeys(from: sourceEntData),
           sourceKeys["com.apple.security.cs.allow-jit"] == true {
            guard realKeys["com.apple.security.cs.allow-jit"] == true else {
                return RuntimeFreshnessDiagnosis(reason: .entitlementsDrifted, manifest: manifest, bundleSizeBytes: bundleSize)
            }
        }

        let signatureValid = await verifySignatureAsync(at: runtimeAppURL)
        return RuntimeFreshnessDiagnosis(
            reason: signatureValid ? .upToDate : .signatureInvalid,
            manifest: manifest,
            bundleSizeBytes: bundleSize
        )
    }

    /// Checks whether the isolated runtime copy is fresh (matching both source app metadata and
    /// host app version / C11 payloads digest), carries valid merged entitlements (preserving
    /// `allow-jit` whenever the source app requires it), and passes strict signature verification.
    public func isRuntimeUpToDate(
        sourceAppURL: URL,
        runtimeAppURL: URL,
        payloads: RuntimePayloads? = RuntimePayloads.locateDefault(),
        hostAppVersion: String = RuntimeBuilder.currentHostAppVersion()
    ) async -> Bool {
        await diagnoseRuntimeFreshness(
            sourceAppURL: sourceAppURL,
            runtimeAppURL: runtimeAppURL,
            payloads: payloads,
            hostAppVersion: hostAppVersion
        ).isUpToDate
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

    // MARK: - Pure Swift Mach-O Header Classification

    /// Inspects Mach-O / Universal (Fat) binary headers without following symlinks so scripts
    /// (`.js`, shell) are never touched and `MH_DYLIB`/`MH_BUNDLE` never receive executable entitlements.
    public static func classifyMachO(at url: URL) -> MachOFileKind {
        var st = stat()
        guard lstat(url.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            return .nonMachO
        }

        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return .nonMachO }
        defer { _ = close(fd) }

        var header = [UInt8](repeating: 0, count: 40)
        let bytesRead = readExact(fd: fd, buffer: &header, count: header.count, offset: 0)
        guard bytesRead >= 16 else { return .nonMachO }

        if let directKind = classifySingleArchHeader(header) {
            return directKind
        }

        // Handle Universal / Fat binaries (FAT_MAGIC / FAT_CIGAM / FAT_MAGIC_64 / FAT_CIGAM_64)
        let magicBE = readUInt32BE(header, offset: 0)
        let magicLE = readUInt32LE(header, offset: 0)

        let isFat32BE = (magicBE == 0xCAFE_BABE)
        let isFat32LE = (magicLE == 0xCAFE_BABE)
        let isFat64BE = (magicBE == 0xCAFE_BABF)
        let isFat64LE = (magicLE == 0xCAFE_BABF)

        guard isFat32BE || isFat32LE || isFat64BE || isFat64LE else {
            return .nonMachO
        }

        let bigEndianFat = isFat32BE || isFat64BE
        let nfatArch = bigEndianFat ? readUInt32BE(header, offset: 4) : readUInt32LE(header, offset: 4)
        // Guard against Java .class files which share 0xCAFEBABE magic but have major version >= 45 in bytes 4..7.
        guard nfatArch >= 1 && nfatArch <= 16 else {
            return .nonMachO
        }

        let sliceOffset: UInt64
        if isFat32BE || isFat32LE {
            guard bytesRead >= 28 else { return .nonMachO }
            sliceOffset = UInt64(bigEndianFat ? readUInt32BE(header, offset: 16) : readUInt32LE(header, offset: 16))
        } else {
            guard bytesRead >= 40 else { return .nonMachO }
            sliceOffset = bigEndianFat ? readUInt64BE(header, offset: 16) : readUInt64LE(header, offset: 16)
        }

        guard sliceOffset <= UInt64(st.st_size) else {
            return .nonMachO
        }

        var sliceHeader = [UInt8](repeating: 0, count: 16)
        let sliceRead = readExact(fd: fd, buffer: &sliceHeader, count: 16, offset: off_t(sliceOffset))
        guard sliceRead >= 16 else { return .nonMachO }
        return classifySingleArchHeader(sliceHeader) ?? .nonMachO
    }

    private static func classifySingleArchHeader(_ bytes: [UInt8]) -> MachOFileKind? {
        guard bytes.count >= 16 else { return nil }
        let magicLE = readUInt32LE(bytes, offset: 0)
        let magicBE = readUInt32BE(bytes, offset: 0)

        let fileType: UInt32
        if magicLE == 0xFEED_FACF || magicLE == 0xFEED_FACE {
            fileType = readUInt32LE(bytes, offset: 12)
        } else if magicBE == 0xFEED_FACF || magicBE == 0xFEED_FACE {
            fileType = readUInt32BE(bytes, offset: 12)
        } else {
            return nil
        }

        switch fileType {
        case 2: // MH_EXECUTE
            return .execute
        case 6, 8: // MH_DYLIB, MH_BUNDLE
            return .dylibOrBundle
        default:
            return .nonMachO
        }
    }

    private static func readExact(fd: Int32, buffer: inout [UInt8], count: Int, offset: off_t) -> Int {
        var total = 0
        while total < count {
            let n = buffer.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return 0 }
                return pread(fd, base.advanced(by: total), count - total, offset + off_t(total))
            }
            if n < 0 {
                if errno == EINTR { continue }
                break
            }
            if n == 0 { break }
            total += n
        }
        return total
    }

    private static func readUInt32LE(_ bytes: [UInt8], offset: Int) -> UInt32 {
        UInt32(bytes[offset])
            | (UInt32(bytes[offset + 1]) << 8)
            | (UInt32(bytes[offset + 2]) << 16)
            | (UInt32(bytes[offset + 3]) << 24)
    }

    private static func readUInt32BE(_ bytes: [UInt8], offset: Int) -> UInt32 {
        (UInt32(bytes[offset]) << 24)
            | (UInt32(bytes[offset + 1]) << 16)
            | (UInt32(bytes[offset + 2]) << 8)
            | UInt32(bytes[offset + 3])
    }

    private static func readUInt64LE(_ bytes: [UInt8], offset: Int) -> UInt64 {
        let lo = UInt64(readUInt32LE(bytes, offset: offset))
        let hi = UInt64(readUInt32LE(bytes, offset: offset + 4))
        return lo | (hi << 32)
    }

    private static func readUInt64BE(_ bytes: [UInt8], offset: Int) -> UInt64 {
        let hi = UInt64(readUInt32BE(bytes, offset: offset))
        let lo = UInt64(readUInt32BE(bytes, offset: offset + 4))
        return (hi << 32) | lo
    }

    // MARK: - Synchronous Build Execution

    private func executeBuild(
        sourceAppURL: URL,
        payloads: RuntimePayloads,
        targetAppName: String?,
        onStage: (@Sendable (RuntimeBuildStage) -> Void)?
    ) throws -> URL {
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

            // Stage 3: rewritingPlists / manifest & app-update cleanup
            onStage?(.rewritingPlists)
            AppLogCenter.shared.debug(category: .runtime, source: "RuntimeBuilder", "Stage 3/6: rewritingPlists")
            let entTempDir = try prepareStage3Artifacts(
                sourceAppURL: sourceAppURL,
                stagedAppURL: prep.stagedAppURL,
                stagingDir: prep.stagingDir,
                payloads: payloads
            )
            _ = machine.transition(event: .stageSucceeded)

            // Stage 4: signing (strip xattrs, then bottom-up Mach-O & bundles)
            onStage?(.signing)
            AppLogCenter.shared.debug(category: .runtime, source: "RuntimeBuilder", "Stage 4/6: signing")
            let xattrRes = runToolSync("/usr/bin/xattr", ["-cr", prep.stagedAppURL.path])
            if xattrRes.exitCode != 0 {
                Self.logger.debug("xattr -cr on staged app returned \(xattrRes.exitCode): \(xattrRes.stderr, privacy: .public)")
            }
            try signStagedAppSync(
                stagedAppURL: prep.stagedAppURL,
                installed: installed,
                entTempDir: entTempDir
            )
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
        mode: RuntimeBuildMode,
        protectedSourcePaths: [String],
        processController: any RuntimeProcessController,
        onStage: (@Sendable (RuntimeBuildStage) -> Void)?
    ) async throws -> URL {
        // Pre-flight check BEFORE any purge so clean build never deletes an existing runtime
        // when the source app or C11 payloads are missing.
        try validateBuildInputs(sourceAppURL: sourceAppURL, payloads: payloads)
        try paths.ensureBaseDirectories()

        let appName = targetAppName ?? sourceAppURL.lastPathComponent
        guard RuntimeCleanupPathGuard.isValidRuntimeAppName(appName) else {
            throw RuntimeBuilderError.stageFailed(.stagingCopy, "Invalid runtime app name: \(appName)")
        }
        let finalAppURL = paths.runtimeAppURL(appName: appName)
        let hadPreviousBeforeStart = FileManager.default.fileExists(atPath: finalAppURL.path)
        let effectiveProtectedPaths = [sourceAppURL.standardizedFileURL.path] + protectedSourcePaths
        let maintenance = RuntimeMaintenanceService(paths: paths, processController: processController)

        var machine = RuntimeBuildMachine(initialState: hadPreviousBeforeStart ? .hotReady : .notBuilt)
        _ = machine.transition(event: mode == .clean ? .cleanRebuild : .forceRebuild)

        var stagingDirToCleanup: URL? = nil
        defer {
            if let stagingDirToCleanup {
                cleanupStagingDir(stagingDirToCleanup)
            }
        }

        do {
            AppLogCenter.shared.info(
                category: .runtime,
                source: "RuntimeBuilder",
                "Starting isolated runtime async build (mode=\(mode.rawValue)) for \(sourceAppURL.lastPathComponent)"
            )

            // Stage 0 (Clean Build only): purge existing runtime copy, stale staging dirs, and transient runtime state
            if mode == .clean {
                onStage?(.purgingExisting)
                AppLogCenter.shared.debug(category: .runtime, source: "RuntimeBuilder", "Stage 0/6: purgingExisting")
                do {
                    _ = try await maintenance.purgeForCleanBuild(
                        appName: appName,
                        protectedSourcePaths: effectiveProtectedPaths
                    )
                } catch {
                    throw RuntimeBuilderError.stageFailed(.purgingExisting, error.localizedDescription)
                }
                _ = machine.transition(event: .stageSucceeded)
            }

            let prep = try prepareStaging(sourceAppURL: sourceAppURL, payloads: payloads, targetAppName: appName)
            stagingDirToCleanup = prep.stagingDir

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

            // Stage 3: rewritingPlists / manifest & app-update cleanup
            onStage?(.rewritingPlists)
            AppLogCenter.shared.debug(category: .runtime, source: "RuntimeBuilder", "Stage 3/6: rewritingPlists")
            let entTempDir = try prepareStage3Artifacts(
                sourceAppURL: sourceAppURL,
                stagedAppURL: prep.stagedAppURL,
                stagingDir: prep.stagingDir,
                payloads: payloads
            )
            _ = machine.transition(event: .stageSucceeded)

            // Stage 4: signing (strip xattrs, then bottom-up Mach-O & bundles)
            onStage?(.signing)
            AppLogCenter.shared.debug(category: .runtime, source: "RuntimeBuilder", "Stage 4/6: signing")
            let xattrRes = await runToolAsync("/usr/bin/xattr", ["-cr", prep.stagedAppURL.path])
            if xattrRes.exitCode != 0 {
                Self.logger.debug("xattr -cr on staged app returned \(xattrRes.exitCode): \(xattrRes.stderr, privacy: .public)")
            }
            try await signStagedAppAsync(
                stagedAppURL: prep.stagedAppURL,
                installed: installed,
                entTempDir: entTempDir
            )
            _ = machine.transition(event: .stageSucceeded)

            // Stage 5: verifying (`codesign --verify --deep --strict`)
            onStage?(.verifying)
            AppLogCenter.shared.debug(category: .runtime, source: "RuntimeBuilder", "Stage 5/6: verifying")
            let verify = await runToolAsync("/usr/bin/codesign", ["--verify", "--deep", "--strict", prep.stagedAppURL.path])
            guard verify.exitCode == 0 else {
                throw RuntimeBuilderError.stageFailed(.verifying, verify.stderr)
            }
            _ = machine.transition(event: .stageSucceeded)

            // Stage 6: swapping (gracefully stop running isolated copy before atomic swap)
            onStage?(.swapping)
            AppLogCenter.shared.debug(category: .runtime, source: "RuntimeBuilder", "Stage 6/6: swapping")
            if mode == .standard {
                do {
                    _ = try await maintenance.stopIsolatedProcesses(
                        appName: appName,
                        mode: .standard,
                        protectedSourcePaths: effectiveProtectedPaths
                    )
                } catch {
                    throw RuntimeBuilderError.stageFailed(.swapping, error.localizedDescription)
                }
            }
            try swapStagedApp(stagedAppURL: prep.stagedAppURL, finalAppURL: prep.finalAppURL)
            _ = machine.transition(event: .stageSucceeded)

            AppLogCenter.shared.info(
                category: .runtime,
                source: "RuntimeBuilder",
                "Completed isolated runtime async build (mode=\(mode.rawValue)) for \(prep.finalAppURL.lastPathComponent)"
            )
            return prep.finalAppURL
        } catch {
            _ = machine.transition(event: .stageFailed)
            Self.logger.error(
                "Isolated runtime async build failed (mode=\(mode.rawValue), preservedPrevious=\(machine.hasUsableRuntime)): \(error.localizedDescription, privacy: .public)"
            )
            AppLogCenter.shared.error(
                category: .runtime,
                source: "RuntimeBuilder",
                "Isolated runtime async build failed (mode=\(mode.rawValue), preservedPrevious=\(machine.hasUsableRuntime)): \(error.localizedDescription)"
            )
            throw error
        }
    }

    // MARK: - Bottom-Up Signing Orchestration

    private struct SigningPlan {
        let resourceBinItems: [(url: URL, kind: MachOFileKind)]
        let frameworkBinaryItems: [(url: URL, kind: MachOFileKind)]
        let frameworkBundles: [URL]
        let nestedAppBundles: [URL]
        let bundleIdentifier: String?
    }

    private func buildSigningPlan(stagedAppURL: URL) -> SigningPlan {
        let fm = FileManager.default
        let resourcesBinDir = stagedAppURL.appendingPathComponent("Contents/Resources/bin", isDirectory: true)
        let frameworksDir = stagedAppURL.appendingPathComponent("Contents/Frameworks", isDirectory: true)

        let resourceBinItems: [(url: URL, kind: MachOFileKind)]
        if fm.fileExists(atPath: resourcesBinDir.path) {
            resourceBinItems = enumerateRegularMachOFiles(in: resourcesBinDir, excludingPaths: [])
        } else {
            resourceBinItems = []
        }

        let frameworkBundles: [URL]
        let nestedAppBundles: [URL]
        let frameworkBinaryItems: [(url: URL, kind: MachOFileKind)]

        if fm.fileExists(atPath: frameworksDir.path) {
            nestedAppBundles = findNestedBundles(withExtension: "app", in: frameworksDir)
            frameworkBundles = findNestedBundles(withExtension: "framework", in: frameworksDir)

            var nestedAppMainExecPaths = Set<String>()
            for nestedApp in nestedAppBundles {
                if let execName = readInfoPlistMetadata(at: nestedApp)?.executableName {
                    let execPath = nestedApp
                        .appendingPathComponent("Contents/MacOS", isDirectory: true)
                        .appendingPathComponent(execName, isDirectory: false)
                        .standardizedFileURL.path
                    nestedAppMainExecPaths.insert(execPath)
                }
            }
            frameworkBinaryItems = enumerateRegularMachOFiles(
                in: frameworksDir,
                excludingPaths: nestedAppMainExecPaths
            )
        } else {
            frameworkBundles = []
            nestedAppBundles = []
            frameworkBinaryItems = []
        }

        let bundleIdentifier = readInfoPlistMetadata(at: stagedAppURL)?.bundleIdentifier
        return SigningPlan(
            resourceBinItems: resourceBinItems,
            frameworkBinaryItems: frameworkBinaryItems,
            frameworkBundles: frameworkBundles,
            nestedAppBundles: nestedAppBundles,
            bundleIdentifier: bundleIdentifier
        )
    }

    private func signStagedAppSync(
        stagedAppURL: URL,
        installed: InstalledPayloads,
        entTempDir: URL
    ) throws {
        let plan = buildSigningPlan(stagedAppURL: stagedAppURL)
        var entIndex = 0

        try adHocSignSync(target: installed.destDylibURL, entitlementsURL: nil, identifier: nil)

        for item in plan.resourceBinItems {
            switch item.kind {
            case .execute:
                entIndex += 1
                let entURL = try writeMergedEntitlementsSync(for: item.url, index: entIndex, in: entTempDir)
                try adHocSignSync(target: item.url, entitlementsURL: entURL, identifier: nil)
            case .dylibOrBundle:
                try adHocSignSync(target: item.url, entitlementsURL: nil, identifier: nil)
            case .nonMachO:
                break
            }
        }

        for item in plan.frameworkBinaryItems {
            switch item.kind {
            case .execute:
                entIndex += 1
                let entURL = try writeMergedEntitlementsSync(for: item.url, index: entIndex, in: entTempDir)
                try adHocSignSync(target: item.url, entitlementsURL: entURL, identifier: nil)
            case .dylibOrBundle:
                try adHocSignSync(target: item.url, entitlementsURL: nil, identifier: nil)
            case .nonMachO:
                break
            }
        }

        for framework in plan.frameworkBundles {
            try adHocSignSync(target: framework, entitlementsURL: nil, identifier: nil)
        }

        for nestedApp in plan.nestedAppBundles {
            entIndex += 1
            let entURL = try writeMergedEntitlementsSync(for: nestedApp, index: entIndex, in: entTempDir)
            try adHocSignSync(target: nestedApp, entitlementsURL: entURL, identifier: nil)
        }

        // IMPORTANT: Stage 2 already moved the original executable to `installed.realExecURL`
        // and placed `HimalayaGateLauncher` at `installed.origExecURL`. Reading entitlements from
        // `stagedAppURL` would read the unsigned/entitlement-free launcher and wipe Electron's
        // `com.apple.security.cs.allow-jit`, causing V8 SIGTRAP on Apple Silicon.
        // Passing `--identifier <CFBundleIdentifier>` binds the real binary to the app identity for TCC.
        let mainEntURL = try writeMergedEntitlementsSync(for: installed.realExecURL, index: 999_999, in: entTempDir)
        try adHocSignSync(target: installed.realExecURL, entitlementsURL: mainEntURL, identifier: plan.bundleIdentifier)
        try adHocSignSync(target: installed.origExecURL, entitlementsURL: mainEntURL, identifier: nil)
        try adHocSignSync(target: stagedAppURL, entitlementsURL: mainEntURL, identifier: nil)
    }

    private func signStagedAppAsync(
        stagedAppURL: URL,
        installed: InstalledPayloads,
        entTempDir: URL
    ) async throws {
        let plan = buildSigningPlan(stagedAppURL: stagedAppURL)
        var entIndex = 0

        try await adHocSignAsync(target: installed.destDylibURL, entitlementsURL: nil, identifier: nil)

        for item in plan.resourceBinItems {
            switch item.kind {
            case .execute:
                entIndex += 1
                let entURL = try await writeMergedEntitlementsAsync(for: item.url, index: entIndex, in: entTempDir)
                try await adHocSignAsync(target: item.url, entitlementsURL: entURL, identifier: nil)
            case .dylibOrBundle:
                try await adHocSignAsync(target: item.url, entitlementsURL: nil, identifier: nil)
            case .nonMachO:
                break
            }
        }

        for item in plan.frameworkBinaryItems {
            switch item.kind {
            case .execute:
                entIndex += 1
                let entURL = try await writeMergedEntitlementsAsync(for: item.url, index: entIndex, in: entTempDir)
                try await adHocSignAsync(target: item.url, entitlementsURL: entURL, identifier: nil)
            case .dylibOrBundle:
                try await adHocSignAsync(target: item.url, entitlementsURL: nil, identifier: nil)
            case .nonMachO:
                break
            }
        }

        for framework in plan.frameworkBundles {
            try await adHocSignAsync(target: framework, entitlementsURL: nil, identifier: nil)
        }

        for nestedApp in plan.nestedAppBundles {
            entIndex += 1
            let entURL = try await writeMergedEntitlementsAsync(for: nestedApp, index: entIndex, in: entTempDir)
            try await adHocSignAsync(target: nestedApp, entitlementsURL: entURL, identifier: nil)
        }

        // IMPORTANT: Extract entitlements from `installed.realExecURL` (original binary before re-sign)
        // and pass `--identifier <CFBundleIdentifier>` so execv'd csblob preserves app identity for TCC.
        let mainEntURL = try await writeMergedEntitlementsAsync(for: installed.realExecURL, index: 999_999, in: entTempDir)
        try await adHocSignAsync(target: installed.realExecURL, entitlementsURL: mainEntURL, identifier: plan.bundleIdentifier)
        try await adHocSignAsync(target: installed.origExecURL, entitlementsURL: mainEntURL, identifier: nil)
        try await adHocSignAsync(target: stagedAppURL, entitlementsURL: mainEntURL, identifier: nil)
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

    private struct InfoPlistMetadata {
        let executableName: String
        let bundleIdentifier: String?
        let shortVersion: String
        let bundleVersion: String
    }

    private func validateBuildInputs(
        sourceAppURL: URL,
        payloads: RuntimePayloads
    ) throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: sourceAppURL.path) else {
            throw RuntimeBuilderError.missingSourceApp(sourceAppURL.path)
        }
        guard fm.fileExists(atPath: payloads.interposeDylibURL.path),
              fm.isExecutableFile(atPath: payloads.gateLauncherURL.path)
        else {
            throw RuntimeBuilderError.missingPayloads
        }
    }

    private func prepareStaging(
        sourceAppURL: URL,
        payloads: RuntimePayloads,
        targetAppName: String?
    ) throws -> StagingPrep {
        let fm = FileManager.default
        try validateBuildInputs(sourceAppURL: sourceAppURL, payloads: payloads)

        try paths.ensureBaseDirectories()
        sweepStaleStagingDirectories()

        let appName = targetAppName ?? sourceAppURL.lastPathComponent
        guard RuntimeCleanupPathGuard.isValidRuntimeAppName(appName) else {
            throw RuntimeBuilderError.stageFailed(.stagingCopy, "Invalid runtime app name: \(appName)")
        }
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

    private func sweepStaleStagingDirectories() {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: paths.runtimeDirectoryURL,
            includingPropertiesForKeys: nil,
            options: []
        ) else {
            return
        }
        for entry in entries where entry.lastPathComponent.hasPrefix(".staging-") {
            do {
                try fm.removeItem(at: entry)
                AppLogCenter.shared.debug(
                    category: .runtime,
                    source: "RuntimeBuilder",
                    "Removed stale runtime staging directory \(entry.lastPathComponent)"
                )
            } catch {
                Self.logger.warning("Failed removing stale staging directory \(entry.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    private func prepareStage3Artifacts(
        sourceAppURL: URL,
        stagedAppURL: URL,
        stagingDir: URL,
        payloads: RuntimePayloads
    ) throws -> URL {
        let fm = FileManager.default
        let entTempDir = stagingDir.appendingPathComponent("entitlements", isDirectory: true)
        try fm.createDirectory(at: entTempDir, withIntermediateDirectories: true)

        let resourcesDir = stagedAppURL.appendingPathComponent("Contents/Resources", isDirectory: true)
        try fm.createDirectory(at: resourcesDir, withIntermediateDirectories: true)

        // Remove electron-updater config completely (never truncate to 0 bytes, which causes YAML null crashes).
        let appUpdateURL = resourcesDir.appendingPathComponent("app-update.yml", isDirectory: false)
        if fm.fileExists(atPath: appUpdateURL.path) {
            try fm.removeItem(at: appUpdateURL)
            AppLogCenter.shared.debug(
                category: .runtime,
                source: "RuntimeBuilder",
                "Removed app-update.yml from isolated runtime copy"
            )
        }

        if let manifest = buildManifest(
            for: sourceAppURL,
            payloads: payloads,
            hostAppVersion: Self.currentHostAppVersion()
        ) {
            let manifestURL = resourcesDir.appendingPathComponent(Self.runtimeManifestFileName, isDirectory: false)
            try AtomicFileStore.writeJSON(manifest, to: manifestURL, permissions: 0o644)
        }

        return entTempDir
    }

    private func buildManifest(
        for sourceAppURL: URL,
        payloads: RuntimePayloads?,
        hostAppVersion: String
    ) -> RuntimeManifest? {
        guard let meta = readInfoPlistMetadata(at: sourceAppURL) else {
            return nil
        }
        let sourceExecURL = sourceAppURL
            .appendingPathComponent("Contents/MacOS", isDirectory: true)
            .appendingPathComponent(meta.executableName, isDirectory: false)
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: sourceExecURL.path),
              let mtime = attrs[.modificationDate] as? Date
        else {
            return nil
        }

        let payloadsDigest: String
        if let payloads {
            guard let computed = Self.computePayloadsDigest(for: payloads) else {
                return nil
            }
            payloadsDigest = computed
        } else {
            payloadsDigest = ""
        }

        return RuntimeManifest(
            schemaVersion: Self.runtimeManifestSchemaVersion,
            sourcePath: sourceAppURL.standardizedFileURL.path,
            sourceShortVersion: meta.shortVersion,
            sourceBundleVersion: meta.bundleVersion,
            sourceExecutableMtime: mtime.timeIntervalSince1970,
            hostAppVersion: hostAppVersion,
            payloadsDigest: payloadsDigest
        )
    }

    private func installPayloads(stagedAppURL: URL, payloads: RuntimePayloads) throws -> InstalledPayloads {
        let fm = FileManager.default
        guard let execName = readInfoPlistMetadata(at: stagedAppURL)?.executableName else {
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
        try AtomicFileStore.rejectIfSymlink(at: paths.rootURL)
        try AtomicFileStore.rejectIfSymlink(at: paths.runtimeDirectoryURL)

        let verdict = RuntimeCleanupPathGuard.validate(
            candidatePath: finalAppURL.standardizedFileURL.path,
            kind: .runtimeBundle,
            allowedRootPath: paths.rootURL.standardizedFileURL.path,
            expectedRuntimeAppPath: finalAppURL.standardizedFileURL.path,
            allowedSocketPath: paths.interposeTelemetrySocketURL.standardizedFileURL.path
        )
        guard verdict.isAllowed else {
            throw RuntimeBuilderError.stageFailed(.swapping, "Blocked unsafe runtime swap destination: \(finalAppURL.path)")
        }

        let fm = FileManager.default
        var st = stat()
        if lstat(finalAppURL.path, &st) == 0 {
            if (st.st_mode & S_IFMT) == S_IFLNK {
                // Remove stale/broken symlink itself without traversing its target before placing the new runtime bundle.
                guard unlink(finalAppURL.path) == 0 || errno == ENOENT else {
                    throw RuntimeBuilderError.stageFailed(.swapping, "Failed unlinking stale symlink at \(finalAppURL.path)")
                }
                try fm.moveItem(at: stagedAppURL, to: finalAppURL)
            } else {
                _ = try fm.replaceItemAt(finalAppURL, withItemAt: stagedAppURL, backupItemName: nil, options: [])
            }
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

    private func readInfoPlistMetadata(at appURL: URL) -> InfoPlistMetadata? {
        let plistURL = appURL.appendingPathComponent("Contents/Info.plist")
        do {
            let data = try Data(contentsOf: plistURL)
            guard let dict = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                  let execName = dict["CFBundleExecutable"] as? String,
                  !execName.isEmpty
            else {
                Self.logger.error("Info.plist missing CFBundleExecutable at \(plistURL.path, privacy: .public)")
                return nil
            }
            let rawBundleID = (dict["CFBundleIdentifier"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let bundleID = (rawBundleID?.isEmpty == false) ? rawBundleID : nil
            let shortVersion = (dict["CFBundleShortVersionString"] as? String) ?? ""
            let bundleVersion = (dict["CFBundleVersion"] as? String) ?? ""
            return InfoPlistMetadata(
                executableName: execName,
                bundleIdentifier: bundleID,
                shortVersion: shortVersion,
                bundleVersion: bundleVersion
            )
        } catch {
            Self.logger.error("Failed reading Info.plist at \(plistURL.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    private func enumerateRegularMachOFiles(
        in directory: URL,
        excludingPaths: Set<String>
    ) -> [(url: URL, kind: MachOFileKind)] {
        guard let enumerator = FileManager.default.enumerator(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
            options: []
        ) else {
            return []
        }

        var collected: [(url: URL, kind: MachOFileKind)] = []
        for case let fileURL as URL in enumerator {
            let standardizedPath = fileURL.standardizedFileURL.path
            if excludingPaths.contains(standardizedPath) {
                continue
            }
            let kind = Self.classifyMachO(at: fileURL)
            if kind != .nonMachO {
                collected.append((fileURL, kind))
            }
        }
        return collected.sorted { $0.url.path.count > $1.url.path.count }
    }

    private func findNestedBundles(withExtension ext: String, in directory: URL) -> [URL] {
        guard let enumerator = FileManager.default.enumerator(
            at: directory,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: []
        ) else {
            return []
        }

        var found: [URL] = []
        for case let url as URL in enumerator {
            guard url.pathExtension == ext else { continue }
            var st = stat()
            guard lstat(url.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else {
                continue
            }
            found.append(url)
        }
        return found.sorted { $0.path.count > $1.path.count }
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

    private func adHocSignSync(target: URL, entitlementsURL: URL?, identifier: String?) throws {
        let res = runToolSync(
            "/usr/bin/codesign",
            signingArguments(for: target, entitlementsURL: entitlementsURL, identifier: identifier)
        )
        guard res.exitCode == 0 else {
            throw RuntimeBuilderError.stageFailed(.signing, "\(target.lastPathComponent): \(res.stderr)")
        }
    }

    private func adHocSignAsync(target: URL, entitlementsURL: URL?, identifier: String?) async throws {
        let res = await runToolAsync(
            "/usr/bin/codesign",
            signingArguments(for: target, entitlementsURL: entitlementsURL, identifier: identifier)
        )
        guard res.exitCode == 0 else {
            throw RuntimeBuilderError.stageFailed(.signing, "\(target.lastPathComponent): \(res.stderr)")
        }
    }

    private func signingArguments(for target: URL, entitlementsURL: URL?, identifier: String?) -> [String] {
        var args = ["--force", "--sign", "-", "--options", "runtime"]
        if let identifier, !identifier.isEmpty {
            args.append(contentsOf: ["--identifier", identifier])
        }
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
