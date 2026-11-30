public import Foundation
import HimalayaCore
import Darwin

extension ManagedSingBoxController {
    /// Checks `sing-box.pid` first, then falls back to `ps -axo pid=,command=` matching the exact isolated binary path.
    public func verifiedRunningPID() -> Int32? {
        let binaryPath = paths.singBoxBinaryURL.path
        let configPath = paths.singBoxConfigURL.path

        if let pidData = try? AtomicFileStore.readData(at: paths.singBoxPIDURL),
           let pidStr = String(data: pidData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
           let pid = Int32(pidStr),
           pid > 0,
           isProcessAliveMatchingBinary(pid: pid, binaryPath: binaryPath) {
            return pid
        }

        let ps = runSubprocessSync(
            executable: URL(fileURLWithPath: "/bin/ps"),
            arguments: ["-axo", "pid=,command="]
        )
        guard ps.exitCode == 0 else { return nil }
        for rawLine in ps.stdout.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }
            guard line.contains(binaryPath) && line.contains(configPath) else { continue }
            let parts = line.split(maxSplits: 1, whereSeparator: { $0.isWhitespace })
            if let first = parts.first, let pid = Int32(first), pid > 0 {
                return pid
            }
        }
        return nil
    }

    private func isProcessAliveMatchingBinary(pid: Int32, binaryPath: String) -> Bool {
        guard kill(pid, 0) == 0 else { return false }
        let ps = runSubprocessSync(
            executable: URL(fileURLWithPath: "/bin/ps"),
            arguments: ["-p", String(pid), "-o", "command="]
        )
        return ps.exitCode == 0 && ps.stdout.contains(binaryPath)
    }

    public func start() async throws -> Int32 {
        try paths.ensureBaseDirectories()
        guard FileManager.default.isExecutableFile(atPath: paths.singBoxBinaryURL.path) else {
            throw ManagedSingBoxError.binaryNotInstalled
        }
        guard FileManager.default.fileExists(atPath: paths.singBoxConfigURL.path) else {
            throw ManagedSingBoxError.configValidationFailed("Missing config.json")
        }

        if let existing = verifiedRunningPID() {
            return existing
        }

        try? FileManager.default.removeItem(at: paths.singBoxAutostartPausedURL)
        try rotateLogIfNeeded()

        // If LaunchAgent is enabled and in real system scope, bootstrap via launchctl so KeepAlive stays active
        if paths.isSystemLaunchAgentsScope && FileManager.default.fileExists(atPath: paths.singBoxLaunchAgentPlistURL.path) {
            let uid = getuid()
            let domain = "gui/\(uid)"
            _ = runSubprocessSync(
                executable: URL(fileURLWithPath: "/bin/launchctl"),
                arguments: ["bootout", "\(domain)/\(AppSupportPaths.singBoxLaunchAgentLabel)"]
            )
            let boot = runSubprocessSync(
                executable: URL(fileURLWithPath: "/bin/launchctl"),
                arguments: ["bootstrap", domain, paths.singBoxLaunchAgentPlistURL.path]
            )
            if boot.exitCode == 0 {
                try? await Task.sleep(for: .milliseconds(250))
                if let pid = verifiedRunningPID() {
                    try? AtomicFileStore.writeAtomically(Data("\(pid)\n".utf8), to: paths.singBoxPIDURL, permissions: 0o600)
                    return pid
                }
            }
        }

        // Direct isolated child launch (redirects stdout/stderr to sing-box.log)
        if !FileManager.default.fileExists(atPath: paths.singBoxLogURL.path) {
            try AtomicFileStore.writeAtomically(Data(), to: paths.singBoxLogURL, permissions: 0o600)
        }
        let logHandle = try FileHandle(forWritingTo: paths.singBoxLogURL)
        try logHandle.seekToEnd()

        let proc = Process()
        proc.executableURL = paths.singBoxBinaryURL
        proc.arguments = ["run", "-c", paths.singBoxConfigURL.path]
        proc.standardOutput = logHandle
        proc.standardError = logHandle

        do {
            try proc.run()
        } catch {
            try? logHandle.close()
            throw ManagedSingBoxError.processStartFailed(error.localizedDescription)
        }

        let pid = proc.processIdentifier
        try? AtomicFileStore.writeAtomically(Data("\(pid)\n".utf8), to: paths.singBoxPIDURL, permissions: 0o600)

        try? await Task.sleep(for: .milliseconds(200))
        if !proc.isRunning {
            throw ManagedSingBoxError.processStartFailed("sing-box exited immediately (status \(proc.terminationStatus))")
        }
        return pid
    }

    public func stop() async {
        try? paths.ensureBaseDirectories()
        try? AtomicFileStore.writeAtomically(Data("paused\n".utf8), to: paths.singBoxAutostartPausedURL, permissions: 0o600)

        if paths.isSystemLaunchAgentsScope && FileManager.default.fileExists(atPath: paths.singBoxLaunchAgentPlistURL.path) {
            let uid = getuid()
            _ = runSubprocessSync(
                executable: URL(fileURLWithPath: "/bin/launchctl"),
                arguments: ["bootout", "gui/\(uid)/\(AppSupportPaths.singBoxLaunchAgentLabel)"]
            )
        }

        if let pid = verifiedRunningPID() {
            _ = kill(pid, SIGTERM)
            for _ in 0..<20 {
                try? await Task.sleep(for: .milliseconds(50))
                if kill(pid, 0) != 0 { break }
            }
            if kill(pid, 0) == 0 {
                _ = kill(pid, SIGKILL)
            }
        }

        try? FileManager.default.removeItem(at: paths.singBoxPIDURL)
    }

    public func restart() async throws -> Int32 {
        await stop()
        return try await start()
    }

    /// Generates or removes `dev.himalaya.singbox.plist` (0600, Umask=63, RunAtLoad=true, KeepAlive.SuccessfulExit=false).
    /// Only invokes `launchctl` when `paths.isSystemLaunchAgentsScope == true`.
    public func setAutoStartOnLogin(_ enabled: Bool) async throws {
        let fm = FileManager.default
        if enabled {
            try fm.createDirectory(
                at: paths.launchAgentsDirectoryURL,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            let plistData = try buildLaunchAgentPlistData()
            try AtomicFileStore.writeAtomically(plistData, to: paths.singBoxLaunchAgentPlistURL, permissions: 0o600)

            if paths.isSystemLaunchAgentsScope, verifiedRunningPID() != nil {
                // Keep launchd synchronized if already running
                _ = try? await restart()
            }
        } else {
            if paths.isSystemLaunchAgentsScope {
                let uid = getuid()
                _ = runSubprocessSync(
                    executable: URL(fileURLWithPath: "/bin/launchctl"),
                    arguments: ["bootout", "gui/\(uid)/\(AppSupportPaths.singBoxLaunchAgentLabel)"]
                )
            }
            try? fm.removeItem(at: paths.singBoxLaunchAgentPlistURL)
        }
    }

    public func buildLaunchAgentPlistData() throws -> Data {
        let dict: [String: Any] = [
            "Label": AppSupportPaths.singBoxLaunchAgentLabel,
            "ProgramArguments": [
                paths.singBoxBinaryURL.path,
                "run",
                "-c",
                paths.singBoxConfigURL.path
            ],
            "RunAtLoad": true,
            "KeepAlive": [
                "SuccessfulExit": false
            ],
            "Umask": 63,
            "StandardOutPath": paths.singBoxLogURL.path,
            "StandardErrorPath": paths.singBoxLogURL.path,
            "WorkingDirectory": paths.singBoxRootURL.path
        ]
        return try PropertyListSerialization.data(fromPropertyList: dict, format: .xml, options: 0)
    }

    /// Zero-restart log rotation: when `sing-box.log` exceeds `logMaxBytes` (20 MB default),
    /// copies the trailing `logRetainBytes` (2 MB default) to `sing-box.log.1` and truncates in-place.
    public func rotateLogIfNeeded() throws {
        let logPath = paths.singBoxLogURL.path
        var st = stat()
        guard lstat(logPath, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            return
        }
        let fileSize = Int(st.st_size)
        guard fileSize > logMaxBytes else {
            return
        }

        let keep = min(fileSize, logRetainBytes)
        let readHandle = try FileHandle(forReadingFrom: paths.singBoxLogURL)
        defer { try? readHandle.close() }
        try readHandle.seek(toOffset: UInt64(fileSize - keep))
        let tailData = try readHandle.readToEnd() ?? Data()

        try AtomicFileStore.writeAtomically(tailData, to: paths.singBoxRotatedLogURL, permissions: 0o600)

        // Truncate active log file in-place so running sing-box keeps writing to the same inode
        let fd = open(logPath, O_WRONLY | O_NOFOLLOW)
        if fd >= 0 {
            _ = ftruncate(fd, 0)
            _ = close(fd)
        }
    }
}
