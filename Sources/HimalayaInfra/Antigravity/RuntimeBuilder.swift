public import Foundation
public import HimalayaCore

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
/// Hot proxy updates write only external `proxy.env`, keeping `codesign --verify --deep --strict` permanently valid.
public struct RuntimeBuilder: Sendable {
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
        let stagingDir = paths.runtimeDirectoryURL
            .appendingPathComponent(".staging-\(UUID().uuidString)", isDirectory: true)
        let stagedAppURL = stagingDir.appendingPathComponent(appName, isDirectory: true)

        try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: stagingDir) }

        // Stage 1: stagingCopy (using ditto to preserve symlinks, frameworks, and permissions)
        onStage?(.stagingCopy)
        let copyRes = runTool("/usr/bin/ditto", [sourceAppURL.path, stagedAppURL.path])
        guard copyRes.exitCode == 0 else {
            throw RuntimeBuilderError.stageFailed(.stagingCopy, copyRes.stderr)
        }

        // Stage 2: installingPayloads
        onStage?(.installingPayloads)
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

        // Stage 3: rewritingPlists / entitlements preparation
        onStage?(.rewritingPlists)
        let entTempDir = stagingDir.appendingPathComponent("entitlements", isDirectory: true)
        try fm.createDirectory(at: entTempDir, withIntermediateDirectories: true)

        // Stage 4: signing (bottom-up: embedded dylib -> nested helper .app bundles -> real exec -> main app)
        onStage?(.signing)
        try adHocSign(target: destDylibURL, entitlementsURL: nil)

        // Dynamically traverse Contents/Frameworks/*.app and re-sign each with merged entitlements
        let frameworksDir = stagedAppURL.appendingPathComponent("Contents/Frameworks", isDirectory: true)
        if fm.fileExists(atPath: frameworksDir.path) {
            let nestedApps = findNestedAppBundles(in: frameworksDir)
            for (idx, nestedApp) in nestedApps.enumerated() {
                let entURL = try writeMergedEntitlements(for: nestedApp, index: idx, in: entTempDir)
                try adHocSign(target: nestedApp, entitlementsURL: entURL)
            }
        }

        let mainEntURL = try writeMergedEntitlements(for: stagedAppURL, index: 9999, in: entTempDir)
        try adHocSign(target: realExecURL, entitlementsURL: mainEntURL)
        try adHocSign(target: origExecURL, entitlementsURL: mainEntURL)
        try adHocSign(target: stagedAppURL, entitlementsURL: mainEntURL)

        // Stage 5: verifying (`codesign --verify --deep --strict`)
        onStage?(.verifying)
        let verify = runTool("/usr/bin/codesign", ["--verify", "--deep", "--strict", stagedAppURL.path])
        guard verify.exitCode == 0 else {
            throw RuntimeBuilderError.stageFailed(.verifying, verify.stderr)
        }

        // Stage 6: swapping (atomic swap preserving previous valid copy if swap fails)
        onStage?(.swapping)
        if fm.fileExists(atPath: finalAppURL.path) {
            _ = try fm.replaceItemAt(finalAppURL, withItemAt: stagedAppURL, backupItemName: nil, options: [])
        } else {
            try fm.moveItem(at: stagedAppURL, to: finalAppURL)
        }

        return finalAppURL
    }

    public func verifySignature(at appURL: URL) -> Bool {
        let res = runTool("/usr/bin/codesign", ["--verify", "--deep", "--strict", appURL.path])
        return res.exitCode == 0
    }

    private func readCFBundleExecutable(at appURL: URL) -> String? {
        let plistURL = appURL.appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: plistURL),
              let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else {
            return nil
        }
        return dict["CFBundleExecutable"] as? String
    }

    private func findNestedAppBundles(in frameworksDir: URL) -> [URL] {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(at: frameworksDir, includingPropertiesForKeys: nil) else {
            return []
        }
        return items
            .filter { $0.pathExtension == "app" }
            .sorted { $0.path.count > $1.path.count }
    }

    private func writeMergedEntitlements(for targetURL: URL, index: Int, in dir: URL) throws -> URL {
        let existing = extractExistingEntitlements(at: targetURL)
        let merged = try EntitlementsMerger.merge(existingPlistData: existing)
        let url = dir.appendingPathComponent("ent-\(index).plist")
        try merged.write(to: url, options: .atomic)
        return url
    }

    private func extractExistingEntitlements(at targetURL: URL) -> Data? {
        let res = runTool("/usr/bin/codesign", ["-d", "--entitlements", ":-", targetURL.path])
        guard res.exitCode == 0, !res.stdout.isEmpty else { return nil }
        let trimmed = res.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.contains("<plist") else { return nil }
        return Data(trimmed.utf8)
    }

    private func adHocSign(target: URL, entitlementsURL: URL?) throws {
        var args = ["--force", "--sign", "-", "--options", "runtime"]
        if let entitlementsURL {
            args.append(contentsOf: ["--entitlements", entitlementsURL.path])
        }
        args.append(target.path)
        let res = runTool("/usr/bin/codesign", args)
        guard res.exitCode == 0 else {
            throw RuntimeBuilderError.stageFailed(.signing, "\(target.lastPathComponent): \(res.stderr)")
        }
    }

    private struct ToolResult {
        let exitCode: Int32
        let stdout: String
        let stderr: String
    }

    private func runTool(_ path: String, _ args: [String]) -> ToolResult {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: path)
        proc.arguments = args
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        do {
            try proc.run()
        } catch {
            return ToolResult(exitCode: -1, stdout: "", stderr: error.localizedDescription)
        }
        let out = outPipe.fileHandleForReading.readDataToEndOfFile()
        let err = errPipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        return ToolResult(
            exitCode: proc.terminationStatus,
            stdout: String(data: out, encoding: .utf8) ?? "",
            stderr: String(data: err, encoding: .utf8) ?? ""
        )
    }
}
