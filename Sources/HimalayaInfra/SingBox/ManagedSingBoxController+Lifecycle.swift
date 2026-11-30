public import Foundation
import HimalayaCore
import Darwin
import os

extension ManagedSingBoxController {
    /// Checks `sing-box.pid` first, then falls back to `ps -axo pid=,command=` matching the exact isolated binary path.
    public func verifiedRunningPID() async -> Int32? {
        let binaryPath = paths.singBoxBinaryURL.path
        let configPath = paths.singBoxConfigURL.path

        if FileManager.default.fileExists(atPath: paths.singBoxPIDURL.path) {
            do {
                let pidData = try AtomicFileStore.readData(at: paths.singBoxPIDURL)
                if let pidStr = String(data: pidData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
                   let pid = Int32(pidStr),
                   pid > 0,
                   await isProcessAliveMatchingBinary(pid: pid, binaryPath: binaryPath) {
                    return pid
                }
            } catch {
                Self.logger.warning("Failed reading sing-box PID file: \(error.localizedDescription, privacy: .public)")
            }
        }

        let ps = await AsyncProcessRunner.run(
            executable: URL(fileURLWithPath: "/bin/ps"),
            arguments: ["-axo", "pid=,command="],
            timeout: .seconds(5)
        )
        guard ps.exitCode == 0 else {
            Self.logger.warning("Process table scan failed (exit \(ps.exitCode)): \(ps.stderr, privacy: .public)")
            return nil
        }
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

    private func isProcessAliveMatchingBinary(pid: Int32, binaryPath: String) async -> Bool {
        guard kill(pid, 0) == 0 else { return false }
        let ps = await AsyncProcessRunner.run(
            executable: URL(fileURLWithPath: "/bin/ps"),
            arguments: ["-p", String(pid), "-o", "command="],
            timeout: .seconds(5)
        )
        return ps.exitCode == 0 && ps.stdout.contains(binaryPath)
    }

    public func start() async throws -> Int32 {
        try paths.ensureBaseDirectories()
        guard FileManager.default.isExecutableFile(atPath: paths.singBoxBinaryURL.path) else {
            _ = machine.transition(event: .binaryRemoved)
            throw ManagedSingBoxError.binaryNotInstalled
        }
        guard FileManager.default.fileExists(atPath: paths.singBoxConfigURL.path) else {
            throw ManagedSingBoxError.configValidationFailed("Missing config.json")
        }

        let isPaused = FileManager.default.fileExists(atPath: paths.singBoxAutostartPausedURL.path)
        let existingPID = await verifiedRunningPID()
        reconcileMachineState(
            isInstalled: true,
            hasConfig: true,
            isPaused: isPaused,
            runningPID: existingPID
        )

        if let existing = existingPID {
            AppLogCenter.shared.info(
                category: .singBox,
                source: "ManagedSingBoxController",
                "sing-box already running (pid=\(existing))"
            )
            return existing
        }

        Self.removeItemIfExists(at: paths.singBoxAutostartPausedURL, label: "autostart-paused marker")
        try rotateLogIfNeeded()

        // If LaunchAgent is enabled and in real system scope, bootstrap via launchctl so KeepAlive stays active
        if paths.isSystemLaunchAgentsScope && FileManager.default.fileExists(atPath: paths.singBoxLaunchAgentPlistURL.path) {
            let uid = getuid()
            let domain = "gui/\(uid)"
            let bootout = await AsyncProcessRunner.run(
                executable: URL(fileURLWithPath: "/bin/launchctl"),
                arguments: ["bootout", "\(domain)/\(AppSupportPaths.singBoxLaunchAgentLabel)"],
                timeout: .seconds(10)
            )
            if bootout.exitCode != 0 {
                Self.logger.debug("launchctl bootout returned \(bootout.exitCode) prior to bootstrap: \(bootout.stderr, privacy: .public)")
            }

            let boot = await AsyncProcessRunner.run(
                executable: URL(fileURLWithPath: "/bin/launchctl"),
                arguments: ["bootstrap", domain, paths.singBoxLaunchAgentPlistURL.path],
                timeout: .seconds(10)
            )
            if boot.exitCode == 0 {
                try await Task.sleep(for: .milliseconds(250))
                if let pid = await verifiedRunningPID() {
                    writePIDFile(pid)
                    _ = machine.transition(event: .startRequested(pid: pid, port: activeListenPort))
                    AppLogCenter.shared.info(
                        category: .singBox,
                        source: "ManagedSingBoxController",
                        "Started sing-box via LaunchAgent (pid=\(pid), port=\(activeListenPort))"
                    )
                    return pid
                }
                Self.logger.warning("launchctl bootstrap succeeded but sing-box PID not observed; falling back to direct spawn")
                AppLogCenter.shared.warning(
                    category: .singBox,
                    source: "ManagedSingBoxController",
                    "launchctl bootstrap succeeded but sing-box PID not observed; falling back to direct spawn"
                )
            } else {
                Self.logger.warning("launchctl bootstrap failed (exit \(boot.exitCode)): \(boot.stderr, privacy: .public)")
                AppLogCenter.shared.warning(
                    category: .singBox,
                    source: "ManagedSingBoxController",
                    "launchctl bootstrap failed (exit \(boot.exitCode)); falling back to direct spawn"
                )
            }
        }

        // Direct isolated child launch (redirects stdout/stderr to sing-box.log)
        if !FileManager.default.fileExists(atPath: paths.singBoxLogURL.path) {
            try AtomicFileStore.writeAtomically(Data(), to: paths.singBoxLogURL, permissions: 0o600)
        }
        let logHandle = try FileHandle(forWritingTo: paths.singBoxLogURL)
        defer {
            do {
                try logHandle.close()
            } catch {
                Self.logger.debug("Failed closing sing-box log handle: \(error.localizedDescription, privacy: .public)")
            }
        }
        try logHandle.seekToEnd()

        let proc = Process()
        proc.executableURL = paths.singBoxBinaryURL
        proc.arguments = ["run", "-c", paths.singBoxConfigURL.path]
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = logHandle
        proc.standardError = logHandle

        do {
            try proc.run()
        } catch {
            _ = machine.transition(event: .startFailed)
            AppLogCenter.shared.error(
                category: .singBox,
                source: "ManagedSingBoxController",
                "Failed spawning sing-box process: \(error.localizedDescription)"
            )
            throw ManagedSingBoxError.processStartFailed(error.localizedDescription)
        }

        let pid = proc.processIdentifier
        writePIDFile(pid)

        try await Task.sleep(for: .milliseconds(200))
        if !proc.isRunning {
            _ = machine.transition(event: .startFailed)
            Self.removeItemIfExists(at: paths.singBoxPIDURL, label: "stale sing-box PID file")
            AppLogCenter.shared.error(
                category: .singBox,
                source: "ManagedSingBoxController",
                "sing-box exited immediately after launch (status=\(proc.terminationStatus))"
            )
            throw ManagedSingBoxError.processStartFailed("sing-box exited immediately (status \(proc.terminationStatus))")
        }

        _ = machine.transition(event: .startRequested(pid: pid, port: activeListenPort))
        AppLogCenter.shared.info(
            category: .singBox,
            source: "ManagedSingBoxController",
            "Started sing-box (pid=\(pid), port=\(activeListenPort))"
        )
        return pid
    }

    public func stop() async {
        let isInstalled = FileManager.default.isExecutableFile(atPath: paths.singBoxBinaryURL.path)
        let hasConfig = FileManager.default.fileExists(atPath: paths.singBoxConfigURL.path)
        let runningPID = await verifiedRunningPID()
        reconcileMachineState(
            isInstalled: isInstalled,
            hasConfig: hasConfig,
            isPaused: false,
            runningPID: runningPID
        )

        do {
            try paths.ensureBaseDirectories()
            try AtomicFileStore.writeAtomically(
                Data("paused\n".utf8),
                to: paths.singBoxAutostartPausedURL,
                permissions: 0o600
            )
        } catch {
            Self.logger.error("Failed recording autostart-paused marker: \(error.localizedDescription, privacy: .public)")
        }

        if paths.isSystemLaunchAgentsScope && FileManager.default.fileExists(atPath: paths.singBoxLaunchAgentPlistURL.path) {
            let uid = getuid()
            let bootout = await AsyncProcessRunner.run(
                executable: URL(fileURLWithPath: "/bin/launchctl"),
                arguments: ["bootout", "gui/\(uid)/\(AppSupportPaths.singBoxLaunchAgentLabel)"],
                timeout: .seconds(10)
            )
            if bootout.exitCode != 0 {
                Self.logger.debug("launchctl bootout on stop returned \(bootout.exitCode): \(bootout.stderr, privacy: .public)")
            }
        }

        if let pid = runningPID {
            AppLogCenter.shared.info(
                category: .singBox,
                source: "ManagedSingBoxController",
                "Stopping sing-box (pid=\(pid))"
            )
            _ = kill(pid, SIGTERM)
            for _ in 0..<20 {
                do {
                    try await Task.sleep(for: .milliseconds(50))
                } catch {
                    Self.logger.debug("Stop wait interrupted: \(error.localizedDescription, privacy: .public)")
                    break
                }
                if kill(pid, 0) != 0 { break }
            }
            if kill(pid, 0) == 0 {
                AppLogCenter.shared.warning(
                    category: .singBox,
                    source: "ManagedSingBoxController",
                    "sing-box pid=\(pid) did not exit after SIGTERM; escalating to SIGKILL"
                )
                _ = kill(pid, SIGKILL)
            }
        } else {
            AppLogCenter.shared.debug(
                category: .singBox,
                source: "ManagedSingBoxController",
                "Stop requested with no active sing-box process"
            )
        }

        Self.removeItemIfExists(at: paths.singBoxPIDURL, label: "sing-box PID file")
        _ = machine.transition(event: .stopRequested)
    }

    public func restart() async throws -> Int32 {
        await stop()
        return try await start()
    }

    /// Generates or removes `dev.himalaya.singbox.plist` (0600, Umask=63, RunAtLoad=true, KeepAlive.SuccessfulExit=false).
    /// Only invokes `launchctl` when `paths.isSystemLaunchAgentsScope == true`.
    public func setAutoStartOnLogin(_ enabled: Bool) async throws {
        if enabled {
            try FileManager.default.createDirectory(
                at: paths.launchAgentsDirectoryURL,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            let plistData = try buildLaunchAgentPlistData()
            try AtomicFileStore.writeAtomically(plistData, to: paths.singBoxLaunchAgentPlistURL, permissions: 0o600)
            AppLogCenter.shared.info(
                category: .singBox,
                source: "ManagedSingBoxController",
                "Enabled sing-box LaunchAgent plist"
            )

            if paths.isSystemLaunchAgentsScope, await verifiedRunningPID() != nil {
                // Keep launchd synchronized if already running
                do {
                    _ = try await restart()
                } catch {
                    Self.logger.error("Failed restarting sing-box to synchronize LaunchAgent: \(error.localizedDescription, privacy: .public)")
                    AppLogCenter.shared.error(
                        category: .singBox,
                        source: "ManagedSingBoxController",
                        "Failed restarting sing-box to synchronize LaunchAgent: \(error.localizedDescription)"
                    )
                    throw error
                }
            }
        } else {
            if paths.isSystemLaunchAgentsScope {
                let uid = getuid()
                let bootout = await AsyncProcessRunner.run(
                    executable: URL(fileURLWithPath: "/bin/launchctl"),
                    arguments: ["bootout", "gui/\(uid)/\(AppSupportPaths.singBoxLaunchAgentLabel)"],
                    timeout: .seconds(10)
                )
                if bootout.exitCode != 0 {
                    Self.logger.debug("launchctl bootout on disable returned \(bootout.exitCode): \(bootout.stderr, privacy: .public)")
                }
            }
            Self.removeItemIfExists(at: paths.singBoxLaunchAgentPlistURL, label: "sing-box LaunchAgent plist")
            AppLogCenter.shared.info(
                category: .singBox,
                source: "ManagedSingBoxController",
                "Disabled sing-box LaunchAgent plist"
            )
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
        defer {
            do {
                try readHandle.close()
            } catch {
                Self.logger.warning("Failed closing rotated log read handle: \(error.localizedDescription, privacy: .public)")
            }
        }
        try readHandle.seek(toOffset: UInt64(fileSize - keep))
        let tailData = try readHandle.readToEnd() ?? Data()

        try AtomicFileStore.writeAtomically(tailData, to: paths.singBoxRotatedLogURL, permissions: 0o600)

        // Truncate active log file in-place so running sing-box keeps writing to the same inode
        let fd = open(logPath, O_WRONLY | O_NOFOLLOW)
        if fd >= 0 {
            if ftruncate(fd, 0) != 0 {
                let err = errno
                Self.logger.error("ftruncate failed on active sing-box log (errno=\(err))")
                AppLogCenter.shared.error(
                    category: .singBox,
                    source: "ManagedSingBoxController",
                    "ftruncate failed on active sing-box log (errno=\(err))"
                )
            } else {
                AppLogCenter.shared.info(
                    category: .singBox,
                    source: "ManagedSingBoxController",
                    "Rotated sing-box.log (\(fileSize) bytes -> retained \(keep) bytes in sing-box.log.1)"
                )
            }
            _ = close(fd)
        } else {
            let err = errno
            Self.logger.error("Failed opening active sing-box log for truncation (errno=\(err))")
            AppLogCenter.shared.error(
                category: .singBox,
                source: "ManagedSingBoxController",
                "Failed opening active sing-box log for truncation (errno=\(err))"
            )
        }
    }

    private func writePIDFile(_ pid: Int32) {
        do {
            try AtomicFileStore.writeAtomically(
                Data("\(pid)\n".utf8),
                to: paths.singBoxPIDURL,
                permissions: 0o600
            )
        } catch {
            Self.logger.error("Failed persisting sing-box PID \(pid): \(error.localizedDescription, privacy: .public)")
        }
    }
}
