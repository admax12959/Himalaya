public import Foundation
public import HimalayaCore
import Darwin

public struct ManagedSingBoxStatus: Sendable, Equatable {
    public let isInstalled: Bool
    public let version: SingBoxVersion?
    public let isRunning: Bool
    public let runningPID: Int32?
    public let hasValidConfig: Bool
    public let isLaunchAgentEnabled: Bool
    public let isManuallyPaused: Bool
    public let localImportCandidatePath: String?

    public init(
        isInstalled: Bool,
        version: SingBoxVersion?,
        isRunning: Bool,
        runningPID: Int32?,
        hasValidConfig: Bool,
        isLaunchAgentEnabled: Bool,
        isManuallyPaused: Bool,
        localImportCandidatePath: String?
    ) {
        self.isInstalled = isInstalled
        self.version = version
        self.isRunning = isRunning
        self.runningPID = runningPID
        self.hasValidConfig = hasValidConfig
        self.isLaunchAgentEnabled = isLaunchAgentEnabled
        self.isManuallyPaused = isManuallyPaused
        self.localImportCandidatePath = localImportCandidatePath
    }
}

public enum ManagedSingBoxError: Error, Sendable, Equatable, LocalizedError {
    case binaryNotInstalled
    case invalidBinary(String)
    case localBinaryNotFound
    case downloadFailed(String)
    case subscriptionFetchFailed(String)
    case configValidationFailed(String)
    case processStartFailed(String)

    public var errorDescription: String? {
        switch self {
        case .binaryNotInstalled: return "sing-box is not installed"
        case .invalidBinary(let msg): return "Invalid sing-box binary: \(msg)"
        case .localBinaryNotFound: return "No local sing-box binary found"
        case .downloadFailed(let msg): return "Download failed: \(msg)"
        case .subscriptionFetchFailed(let msg): return "Subscription fetch failed: \(msg)"
        case .configValidationFailed(let msg): return "Config check failed: \(msg)"
        case .processStartFailed(let msg): return "Failed to start sing-box: \(msg)"
        }
    }
}

/// Manages the isolated sing-box subprocess, config compilation/validation, binary install/import, and LaunchAgent.
public actor ManagedSingBoxController {
    public let paths: AppSupportPaths
    public let localCandidatePaths: [String]
    public let logMaxBytes: Int
    public let logRetainBytes: Int

    public init(
        paths: AppSupportPaths = AppSupportPaths(),
        localCandidatePaths: [String]? = nil,
        logMaxBytes: Int = 20 * 1024 * 1024,
        logRetainBytes: Int = 2 * 1024 * 1024
    ) {
        self.paths = paths
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        self.localCandidatePaths = localCandidatePaths ?? [
            "\(home)/.local/bin/sing-box",
            "/opt/homebrew/bin/sing-box",
            "/usr/local/bin/sing-box"
        ]
        self.logMaxBytes = logMaxBytes
        self.logRetainBytes = logRetainBytes
    }

    public func inspectStatus() async -> ManagedSingBoxStatus {
        let fm = FileManager.default
        let isInstalled = fm.isExecutableFile(atPath: paths.singBoxBinaryURL.path)
        let version = isInstalled ? await probeBinaryVersion(at: paths.singBoxBinaryURL) : nil
        let pid = verifiedRunningPID()
        let hasConfig = fm.fileExists(atPath: paths.singBoxConfigURL.path)
        let launchAgentExists = fm.fileExists(atPath: paths.singBoxLaunchAgentPlistURL.path)
        let paused = fm.fileExists(atPath: paths.singBoxAutostartPausedURL.path)
        let localCandidate = findLocalSingBoxCandidate()

        return ManagedSingBoxStatus(
            isInstalled: isInstalled,
            version: version,
            isRunning: pid != nil,
            runningPID: pid,
            hasValidConfig: hasConfig,
            isLaunchAgentEnabled: launchAgentExists,
            isManuallyPaused: paused,
            localImportCandidatePath: localCandidate
        )
    }

    public func findLocalSingBoxCandidate() -> String? {
        let fm = FileManager.default
        for candidate in localCandidatePaths {
            if candidate == paths.singBoxBinaryURL.path { continue }
            if fm.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        return nil
    }

    public func probeBinaryVersion(at binaryURL: URL) async -> SingBoxVersion? {
        let result = runSubprocessSync(executable: binaryURL, arguments: ["version"])
        guard result.exitCode == 0 else { return nil }
        return SingBoxVersion.parse(from: result.stdout + "\n" + result.stderr)
    }

    /// Compiles, validates with `sing-box check -c <staged>`, backs up last-good config, and atomically replaces `config.json`.
    /// On failure, preserves any existing `config.json` untouched.
    public func compileValidateAndInstallConfig(
        profile: SingBoxProfileConfig,
        resolvePublicIPv4: Bool = true
    ) async throws -> String {
        try paths.ensureBaseDirectories()
        let fm = FileManager.default
        guard fm.isExecutableFile(atPath: paths.singBoxBinaryURL.path) else {
            throw ManagedSingBoxError.binaryNotInstalled
        }

        let version = await probeBinaryVersion(at: paths.singBoxBinaryURL) ?? .v1_14
        var resolvedHosts: [String: [String]] = [:]
        if resolvePublicIPv4 {
            for node in profile.parsedNodes {
                let server = node.server
                if NoProxyMatcher.parseIPv4(server) == nil && NoProxyMatcher.parseIPv6(server) == nil {
                    let ips = Self.resolvePublicIPv4Addresses(for: server)
                    if !ips.isEmpty {
                        resolvedHosts[server] = ips
                    }
                }
            }
        }

        let compiledJSON = try SingBoxTemplateCompiler.compile(
            profile: profile,
            resolvedNodeHosts: resolvedHosts,
            singBoxVersion: version
        )

        let stagedURL = paths.singBoxConfigDirectoryURL
            .appendingPathComponent(".config.staged.\(UUID().uuidString).json", isDirectory: false)
        defer { try? fm.removeItem(at: stagedURL) }

        try AtomicFileStore.writeAtomically(Data(compiledJSON.utf8), to: stagedURL, permissions: 0o600)

        let check = runSubprocessSync(
            executable: paths.singBoxBinaryURL,
            arguments: ["check", "-c", stagedURL.path]
        )
        guard check.exitCode == 0 else {
            let errText = (check.stderr.isEmpty ? check.stdout : check.stderr)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            throw ManagedSingBoxError.configValidationFailed(errText.isEmpty ? "exit \(check.exitCode)" : errText)
        }

        // Backup existing valid config before atomic promotion
        if let existingData = try? AtomicFileStore.readData(at: paths.singBoxConfigURL), !existingData.isEmpty {
            try? AtomicFileStore.writeAtomically(existingData, to: paths.singBoxLastGoodConfigURL, permissions: 0o600)
        }

        try AtomicFileStore.writeAtomically(Data(compiledJSON.utf8), to: paths.singBoxConfigURL, permissions: 0o600)
        return compiledJSON
    }

    public func readCurrentConfigText() -> String? {
        guard let data = try? AtomicFileStore.readData(at: paths.singBoxConfigURL) else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    // MARK: - Public IPv4 Resolution (filters loopback/private/link-local/CGNAT/FakeIP)

    public static func isPublicIPv4(_ ipHostOrder: UInt32) -> Bool {
        let a = (ipHostOrder >> 24) & 0xFF
        let b = (ipHostOrder >> 16) & 0xFF
        if a == 0 || a == 10 || a == 127 { return false } // 0/8, 10/8, 127/8
        if a == 100 && (b >= 64 && b <= 127) { return false } // 100.64.0.0/10 CGNAT
        if a == 169 && b == 254 { return false } // 169.254.0.0/16 link-local
        if a == 172 && (b >= 16 && b <= 31) { return false } // 172.16.0.0/12
        if a == 192 && b == 168 { return false } // 192.168.0.0/16
        if FakeIPTable.isFakeIP(ipHostOrder) { return false } // 198.18.0.0/15 FakeIP
        if a >= 224 { return false } // multicast / reserved
        return true
    }

    public static func resolvePublicIPv4Addresses(for host: String) -> [String] {
        var hints = addrinfo()
        hints.ai_family = AF_INET
        hints.ai_socktype = SOCK_STREAM

        var res: UnsafeMutablePointer<addrinfo>?
        let status = host.withCString { getaddrinfo($0, nil, &hints, &res) }
        guard status == 0, let first = res else { return [] }
        defer { freeaddrinfo(first) }

        var ips: [String] = []
        var cur: UnsafeMutablePointer<addrinfo>? = first
        while let info = cur {
            if info.pointee.ai_family == AF_INET, let sa = info.pointee.ai_addr {
                let sin = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
                let hostIP = UInt32(bigEndian: sin.sin_addr.s_addr)
                if isPublicIPv4(hostIP) {
                    let formatted = FakeIPTable.formatIPv4(hostIP)
                    if !ips.contains(formatted) {
                        ips.append(formatted)
                    }
                }
            }
            cur = info.pointee.ai_next
        }
        return ips
    }

    // MARK: - Subprocess Helper

    public struct SubprocessResult: Sendable, Equatable {
        public let exitCode: Int32
        public let stdout: String
        public let stderr: String
    }

    nonisolated public func runSubprocessSync(
        executable: URL,
        arguments: [String],
        environment: [String: String]? = nil
    ) -> SubprocessResult {
        let proc = Process()
        proc.executableURL = executable
        proc.arguments = arguments
        if let environment {
            proc.environment = environment
        }

        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        do {
            try proc.run()
        } catch {
            return SubprocessResult(exitCode: -1, stdout: "", stderr: error.localizedDescription)
        }

        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()

        return SubprocessResult(
            exitCode: proc.terminationStatus,
            stdout: String(data: outData, encoding: .utf8) ?? "",
            stderr: String(data: errData, encoding: .utf8) ?? ""
        )
    }
}
