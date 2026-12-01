public import Foundation
import HimalayaCore
import Darwin
import os

extension ManagedSingBoxController {
    /// Strict `argv[0]` / `comm` matcher that handles spaces in `binaryPath` (e.g. `Application Support`)
    /// without ever falling back to substring `contains(binaryPath)` matching.
    public static func matchesManagedSingBoxCommand(
        comm: String,
        args: String,
        binaryPath: String,
        configPath: String? = nil
    ) -> Bool {
        let trimmedComm = comm.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedArgs = args.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !binaryPath.isEmpty else { return false }

        let commExactMatch = !trimmedComm.isEmpty && trimmedComm == binaryPath
        let argv0ExactMatch = trimmedArgs == binaryPath
            || trimmedArgs.hasPrefix(binaryPath + " ")
            || trimmedArgs.hasPrefix(binaryPath + "\t")

        guard commExactMatch || argv0ExactMatch else {
            return false
        }

        if let configPath, !configPath.isEmpty {
            let marker = " -c \(configPath)"
            guard trimmedArgs.hasSuffix(marker)
                || trimmedArgs.contains(marker + " ")
                || trimmedArgs.contains(marker + "\t")
            else {
                return false
            }
        }
        return true
    }

    private static func parsePIDAndValueLines(_ output: String) -> [(pid: Int32, value: String)] {
        var rows: [(pid: Int32, value: String)] = []
        for rawLine in output.components(separatedBy: .newlines) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let parts = trimmed.split(maxSplits: 1, whereSeparator: { $0.isWhitespace })
            guard parts.count == 2,
                  let pid = Int32(parts[0]),
                  pid > 0
            else {
                continue
            }
            let value = String(parts[1]).trimmingCharacters(in: .whitespaces)
            rows.append((pid: pid, value: value))
        }
        return rows
    }

    /// Checks `sing-box.pid` first, then falls back to `ps -eo pid=,comm=` + `ps -eo pid=,args=`
    /// matching exact `argv[0] == binaryPath` and `-c <configPath>`.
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

        let psComm = await AsyncProcessRunner.run(
            executable: URL(fileURLWithPath: "/bin/ps"),
            arguments: ["-eo", "pid=,comm="],
            timeout: .seconds(5)
        )
        let psArgs = await AsyncProcessRunner.run(
            executable: URL(fileURLWithPath: "/bin/ps"),
            arguments: ["-eo", "pid=,args="],
            timeout: .seconds(5)
        )
        guard psArgs.exitCode == 0 else {
            Self.logger.warning("Process table scan failed (exit \(psArgs.exitCode)): \(psArgs.stderr, privacy: .public)")
            return nil
        }

        var commByPID: [Int32: String] = [:]
        if psComm.exitCode == 0 {
            for row in Self.parsePIDAndValueLines(psComm.stdout) {
                commByPID[row.pid] = row.value
            }
        }

        for row in Self.parsePIDAndValueLines(psArgs.stdout) {
            let comm = commByPID[row.pid] ?? ""
            if Self.matchesManagedSingBoxCommand(
                comm: comm,
                args: row.value,
                binaryPath: binaryPath,
                configPath: configPath
            ) {
                return row.pid
            }
        }
        return nil
    }

    private func isProcessAliveMatchingBinary(pid: Int32, binaryPath: String) async -> Bool {
        guard pid > 0, kill(pid, 0) == 0 else { return false }
        let psComm = await AsyncProcessRunner.run(
            executable: URL(fileURLWithPath: "/bin/ps"),
            arguments: ["-p", String(pid), "-o", "comm="],
            timeout: .seconds(5)
        )
        let psArgs = await AsyncProcessRunner.run(
            executable: URL(fileURLWithPath: "/bin/ps"),
            arguments: ["-p", String(pid), "-o", "args="],
            timeout: .seconds(5)
        )
        guard psComm.exitCode == 0 || psArgs.exitCode == 0 else {
            return false
        }
        return Self.matchesManagedSingBoxCommand(
            comm: psComm.exitCode == 0 ? psComm.stdout : "",
            args: psArgs.exitCode == 0 ? psArgs.stdout : "",
            binaryPath: binaryPath
        )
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
                for _ in 0..<5 {
                    try await Task.sleep(for: .milliseconds(100))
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
                }

                // Clean up loaded LaunchAgent before falling back to direct spawn so launchd
                // does not spin in a 10-second KeepAlive crash loop alongside the direct child.
                let cleanupBootout = await AsyncProcessRunner.run(
                    executable: URL(fileURLWithPath: "/bin/launchctl"),
                    arguments: ["bootout", "\(domain)/\(AppSupportPaths.singBoxLaunchAgentLabel)"],
                    timeout: .seconds(10)
                )
                if cleanupBootout.exitCode != 0 {
                    Self.logger.debug("launchctl bootout cleanup after unobserved PID returned \(cleanupBootout.exitCode): \(cleanupBootout.stderr, privacy: .public)")
                }

                Self.logger.warning("launchctl bootstrap succeeded but sing-box PID not observed; unloaded LaunchAgent and falling back to direct spawn")
                AppLogCenter.shared.warning(
                    category: .singBox,
                    source: "ManagedSingBoxController",
                    "launchctl bootstrap succeeded but sing-box PID not observed; unloaded LaunchAgent and falling back to direct spawn"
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

        // Unload any active LaunchAgent first so KeepAlive never respawns the process during stop.
        if paths.isSystemLaunchAgentsScope {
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

        let binaryPath = paths.singBoxBinaryURL.path
        let pidToStop: Int32?
        if let remainingPID = await verifiedRunningPID() {
            pidToStop = remainingPID
        } else if let priorPID = runningPID,
                  await isProcessAliveMatchingBinary(pid: priorPID, binaryPath: binaryPath) {
            pidToStop = priorPID
        } else {
            pidToStop = nil
        }

        if let pid = pidToStop,
           await isProcessAliveMatchingBinary(pid: pid, binaryPath: binaryPath) {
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
            // Re-verify process identity before escalating to SIGKILL to eliminate recycled-PID hazards.
            if await isProcessAliveMatchingBinary(pid: pid, binaryPath: binaryPath) {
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
