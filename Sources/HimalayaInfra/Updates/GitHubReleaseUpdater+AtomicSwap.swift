import Darwin
public import Foundation
public import HimalayaCore
import os

extension GitHubReleaseUpdater {
    // MARK: - Zero-Double-Swap Mutex & Shared Preflight Guards

    /// Process-wide Zero-Double-Swap mutex keyed by `targetAppURL.standardizedFileURL.path`.
    /// Prevents concurrent or duplicate atomic replacement between relaunch swap and sync-on-quit swap
    /// for the same application bundle while keeping isolated temporary bundle tests independent.
    private static let activeSwapTargetPaths = OSAllocatedUnfairLock<Set<String>>(initialState: [])

    /// Claims the process-wide Zero-Double-Swap mutex for `targetAppURL` and executes `body`.
    /// On success, the lock remains permanently held to prevent duplicate swaps in this process.
    /// If `body` throws, the lock is released so a valid retry can proceed.
    private static func withSwapTargetLock<T>(
        for targetAppURL: URL,
        onAlreadyClaimed: () throws -> T,
        body: () throws -> T
    ) throws -> T {
        let lockKey = targetAppURL.path
        let claimed = activeSwapTargetPaths.withLock { $0.insert(lockKey).inserted }
        guard claimed else { return try onAlreadyClaimed() }
        var committed = false
        defer {
            if !committed {
                activeSwapTargetPaths.withLock { _ = $0.remove(lockKey) }
            }
        }
        let result = try body()
        committed = true
        return result
    }

    private static func validatedSwapPaths(
        stagedAppURL: URL,
        stagingRootURL: URL,
        currentBundleURL: URL
    ) throws -> (target: URL, staged: URL, stagingRoot: URL) {
        let target = currentBundleURL.standardizedFileURL
        let staged = stagedAppURL.standardizedFileURL
        let root = stagingRootURL.standardizedFileURL

        guard canPerformInPlaceSwap(for: target) else {
            throw GitHubReleaseUpdaterError.appStagingFailed("Target application bundle is not writable for in-place swap")
        }
        guard staged.path.hasPrefix(root.path + "/") else {
            throw GitHubReleaseUpdaterError.appStagingFailed("Staged application bundle escapes staging root directory")
        }
        return (target, staged, root)
    }

    private static func rejectSymlinks(_ urls: URL...) throws {
        for url in urls {
            try AtomicFileStore.rejectIfSymlink(at: url)
        }
    }

    // MARK: - Atomic Swap (Sync-On-Quit / Relaunch)

    /// Performs a synchronous, microsecond-level same-volume atomic swap during clean app exit
    /// (`applicationWillTerminate`, when the system is NOT shutting down).
    ///
    /// Enforces staging-root containment, optional strict version monotonicity, full-bundle SHA-256
    /// integrity verification, and bounded-budget (`<= 3.0s`) in-process `Security.framework` strict
    /// code signature verification + signing-origin parity before atomically replacing `currentBundleURL`.
    /// Returns `true` if replacement completed atomically, or `false` if skipped or rejected.
    @discardableResult
    public static func applyStagedUpdateSyncOnQuit(
        manifest: StagedUpdateManifest,
        stagedAppURL: URL,
        stagingRootURL: URL,
        currentBundleURL: URL,
        currentVersionString: String? = nil
    ) -> Bool {
        let targetAppURL: URL
        let standardizedStagedURL: URL
        let standardizedStagingRoot: URL
        do {
            (targetAppURL, standardizedStagedURL, standardizedStagingRoot) = try validatedSwapPaths(
                stagedAppURL: stagedAppURL,
                stagingRootURL: stagingRootURL,
                currentBundleURL: currentBundleURL
            )
        } catch {
            if canPerformInPlaceSwap(for: currentBundleURL.standardizedFileURL) {
                AppLogCenter.shared.error(
                    category: .app,
                    source: logSource,
                    "Refused sync-on-quit swap: staged bundle path escapes staging root"
                )
            }
            return false
        }

        if let currentVersionString {
            guard let currentVersion = AppSemanticVersion(parsing: currentVersionString) else {
                AppLogCenter.shared.error(
                    category: .app,
                    source: logSource,
                    "Refused sync-on-quit swap: invalid current version '\(currentVersionString)'"
                )
                return false
            }
            guard manifest.release.version > currentVersion else {
                AppLogCenter.shared.info(
                    category: .app,
                    source: logSource,
                    "Skipped sync-on-quit swap: staged version \(manifest.release.version) is not newer than v\(currentVersion)"
                )
                return false
            }
        }
        guard isSameVolume(standardizedStagedURL, targetAppURL.deletingLastPathComponent()) else {
            AppLogCenter.shared.info(
                category: .app,
                source: logSource,
                "Skipped sync-on-quit swap: staged bundle and target app reside on different volumes"
            )
            return false
        }

        do {
            return try withSwapTargetLock(
                for: targetAppURL,
                onAlreadyClaimed: {
                    AppLogCenter.shared.info(
                        category: .app,
                        source: logSource,
                        "Skipped sync-on-quit swap: an atomic update swap is already in progress or completed for \(targetAppURL.lastPathComponent)"
                    )
                    return false
                }
            ) {
                try rejectSymlinks(standardizedStagingRoot, standardizedStagedURL, targetAppURL)
                try verifyBundleIntegrityManifest(manifest.criticalFileHashes, at: standardizedStagedURL)
                try verifyCodeSignatureSync(of: standardizedStagedURL, currentBundleURL: targetAppURL)

                _ = try FileManager.default.replaceItemAt(
                    targetAppURL,
                    withItemAt: standardizedStagedURL,
                    backupItemName: nil,
                    options: [.usingNewMetadataOnly]
                )
                if Darwin.utimes(targetAppURL.path, nil) != 0 {
                    logger.debug("utimes failed after sync-on-quit swap (errno \(errno))")
                }
                removeItemIfExists(at: standardizedStagingRoot, label: "consumed update staging directory")
                AppLogCenter.shared.info(
                    category: .app,
                    source: logSource,
                    "Applied staged update \(manifest.release.tagName) atomically on quit"
                )
                return true
            }
        } catch {
            AppLogCenter.shared.error(
                category: .app,
                source: logSource,
                "Sync-on-quit update swap failed (original app untouched): \(error.localizedDescription)"
            )
            return false
        }
    }

    /// Re-verifies the staged bundle, guarantees same-volume staging, and launches a detached
    /// (`POSIX_SPAWN_SETSID`) rollback-safe atomic swap + relaunch script.
    public static func scheduleStagedRelaunchSwap(
        manifest: StagedUpdateManifest,
        stagedAppURL: URL,
        stagingRootURL: URL,
        currentBundleURL: URL,
        swapScriptsDirectoryURL: URL? = nil,
        logFileURL: URL? = nil,
        errorMarkerURL: URL? = nil
    ) async throws -> URL {
        let (targetAppURL, standardizedStagedURL, standardizedStagingRoot) = try validatedSwapPaths(
            stagedAppURL: stagedAppURL,
            stagingRootURL: stagingRootURL,
            currentBundleURL: currentBundleURL
        )

        let backupURL = URL(fileURLWithPath: targetAppURL.path + ".himalaya-backup", isDirectory: true)
        try rejectSymlinks(standardizedStagingRoot, standardizedStagedURL, targetAppURL, backupURL)
        try await verifyStagedBundleBeforeApply(
            manifest: manifest,
            stagedAppURL: standardizedStagedURL,
            currentBundleURL: targetAppURL
        )

        // Ensure the final `mv "$STAGED" "$APP"` operates strictly within the same APFS volume
        // so it executes as an atomic rename instead of a cross-volume copy.
        let fm = FileManager.default
        let swapStagedAppURL: URL
        let scriptWorkDirForCleanup: URL?
        var crossVolumeTempDir: URL?
        var swapLaunched = false
        defer {
            if !swapLaunched, let crossVolumeTempDir {
                removeItemIfExists(at: crossVolumeTempDir, label: "aborted cross-volume swap directory")
            }
        }

        if isSameVolume(standardizedStagedURL, targetAppURL.deletingLastPathComponent()) {
            // Same-volume: never ask the swap script to delete `stagingRootURL` so it cannot race
            // with the relaunched app's cold-start `hydrateAndCleanup`.
            swapStagedAppURL = standardizedStagedURL
            scriptWorkDirForCleanup = nil
        } else {
            let sameVolDir = targetAppURL
                .deletingLastPathComponent()
                .appendingPathComponent(".himalaya-swap-\(UUID().uuidString)", isDirectory: true)
            try ensurePrivateDirectory(at: sameVolDir)
            crossVolumeTempDir = sameVolDir
            let sameVolApp = sameVolDir.appendingPathComponent("Himalaya.app", isDirectory: true)
            try await stageAppBundle(from: standardizedStagedURL, to: sameVolApp)
            try verifyBundleIntegrityManifest(manifest.criticalFileHashes, at: sameVolApp)
            swapStagedAppURL = sameVolApp
            scriptWorkDirForCleanup = sameVolDir
        }

        let scriptURL: URL
        if let swapScriptsDirectoryURL {
            let standardizedScriptsDir = swapScriptsDirectoryURL.standardizedFileURL
            try ensurePrivateDirectory(at: standardizedScriptsDir)
            scriptURL = standardizedScriptsDir.appendingPathComponent("swap-\(UUID().uuidString).sh", isDirectory: false)
        } else if let crossVolumeTempDir {
            scriptURL = crossVolumeTempDir.appendingPathComponent("swap-\(UUID().uuidString).sh", isDirectory: false)
        } else {
            scriptURL = fm.temporaryDirectory.appendingPathComponent("himalaya-swap-\(UUID().uuidString).sh", isDirectory: false)
        }

        if let errorMarkerURL {
            try AtomicFileStore.rejectIfSymlink(at: errorMarkerURL)
            removeItemIfExists(at: errorMarkerURL, label: "previous swap error marker")
        }

        let scriptText = buildSwapScript(
            pid: ProcessInfo.processInfo.processIdentifier,
            targetAppURL: targetAppURL,
            stagedAppURL: swapStagedAppURL,
            workDirURL: scriptWorkDirForCleanup,
            relaunch: true,
            logFileURL: logFileURL,
            errorMarkerURL: errorMarkerURL,
            scriptSelfURL: scriptURL
        )
        do {
            try AtomicFileStore.writeAtomically(Data(scriptText.utf8), to: scriptURL, permissions: 0o700)
        } catch {
            removeItemIfExists(at: scriptURL, label: "failed swap script")
            AppLogCenter.shared.error(
                category: .app,
                source: logSource,
                "Failed writing atomic swap script: \(error.localizedDescription)"
            )
            throw GitHubReleaseUpdaterError.swapScriptLaunchFailed(error.localizedDescription)
        }

        do {
            try Task.checkCancellation()
        } catch {
            removeItemIfExists(at: scriptURL, label: "cancelled swap script")
            throw error
        }

        try withSwapTargetLock(
            for: targetAppURL,
            onAlreadyClaimed: {
                removeItemIfExists(at: scriptURL, label: "blocked duplicate swap script")
                throw GitHubReleaseUpdaterError.swapScriptLaunchFailed(
                    "An atomic update swap is already in progress or completed for this application bundle"
                )
            }
        ) {
            do {
                try launchDetachedShellScript(at: scriptURL, logFileURL: logFileURL)
                swapLaunched = true
            } catch {
                removeItemIfExists(at: scriptURL, label: "failed swap script")
                AppLogCenter.shared.error(
                    category: .app,
                    source: logSource,
                    "Failed launching atomic swap script: \(error.localizedDescription)"
                )
                throw GitHubReleaseUpdaterError.swapScriptLaunchFailed(error.localizedDescription)
            }
        }

        if crossVolumeTempDir != nil {
            removeItemIfExists(at: standardizedStagingRoot, label: "consumed cross-volume staging directory")
        }

        AppLogCenter.shared.info(
            category: .app,
            source: logSource,
            "Scheduled atomic relaunch swap for \(targetAppURL.lastPathComponent) (\(manifest.release.tagName))"
        )
        return targetAppURL
    }

    // MARK: - Swap Eligibility & Rollback Script Builder

    /// Returns `true` when `bundleURL` is a writable, symlink-free `.app` bundle outside `/Volumes`,
    /// macOS AppTranslocation, `.build`, and `DerivedData`.
    public static func canPerformInPlaceSwap(for bundleURL: URL) -> Bool {
        let standardized = bundleURL.standardizedFileURL
        guard standardized.pathExtension.lowercased() == "app" else { return false }
        let path = standardized.path
        guard path != "/Volumes", !path.hasPrefix("/Volumes/"),
              !path.contains("/AppTranslocation/"),
              !path.contains("/.build/"),
              !path.contains("/DerivedData/"),
              (try? AtomicFileStore.rejectIfSymlink(at: standardized)) != nil
        else {
            return false
        }
        let fm = FileManager.default
        guard fm.isWritableFile(atPath: standardized.deletingLastPathComponent().path) else {
            return false
        }
        if fm.fileExists(atPath: path) {
            var st = stat()
            guard lstat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR,
                  fm.isWritableFile(atPath: path)
            else {
                return false
            }
        }
        return true
    }

    /// Returns `true` when both URLs reside on the exact same filesystem volume (ensuring atomic rename).
    public static func isSameVolume(_ lhs: URL, _ rhs: URL) -> Bool {
        guard let lhsID = try? lhs.standardizedFileURL.resourceValues(forKeys: [.volumeIdentifierKey]).volumeIdentifier,
              let rhsID = try? rhs.standardizedFileURL.resourceValues(forKeys: [.volumeIdentifierKey]).volumeIdentifier
        else {
            return false
        }
        return lhsID.isEqual(rhsID)
    }

    /// Builds a POSIX `/bin/sh` anti-strand atomic swap script with timestamped logging, 30s PID wait
    /// (preserving staged artifacts on timeout), symlink/staged/backup assertions, automatic rollback +
    /// old-app relaunch on any post-exit or launch failure, and single-quoted shell escaping.
    public static func buildSwapScript(
        pid: Int32,
        targetAppURL: URL,
        stagedAppURL: URL,
        workDirURL: URL? = nil,
        relaunch: Bool = true,
        logFileURL: URL? = nil,
        errorMarkerURL: URL? = nil,
        scriptSelfURL: URL? = nil
    ) -> String {
        let targetPath = targetAppURL.standardizedFileURL.path
        let backupPath = targetPath + ".himalaya-backup"
        let stagedPath = stagedAppURL.standardizedFileURL.path
        let workDirPath = workDirURL?.standardizedFileURL.path ?? ""
        let logFilePath = logFileURL?.standardizedFileURL.path ?? ""
        let errorMarkerPath = errorMarkerURL?.standardizedFileURL.path ?? ""
        let scriptSelfPath = scriptSelfURL?.standardizedFileURL.path ?? ""

        let launchAndVerifyBlock = relaunch ? """
                if ! /usr/bin/open -n "$APP"; then
                    log_msg "Relaunch of updated app failed; rolling back to previous version"
                    if [ -d "$BACKUP" ] && [ ! -L "$BACKUP" ]; then
                        FAILED_NEW="${APP}.himalaya-failed-$$"
                        /bin/rm -rf "$FAILED_NEW" 2>/dev/null || true
                        mv "$APP" "$FAILED_NEW" 2>/dev/null || /bin/rm -rf "$APP" 2>/dev/null || true
                        if mv "$BACKUP" "$APP"; then
                            /usr/bin/touch "$APP" 2>/dev/null || true
                            /bin/rm -rf "$FAILED_NEW" 2>/dev/null || true
                        else
                            log_msg "CRITICAL: rollback restore from backup failed"
                        fi
                    fi
                    recover_and_fail "Updated app failed to launch; rolled back to previous version"
                fi
                log_msg "Updated app launched successfully; waiting 2s before cleanup"
                /bin/sleep 2
            """ : ""

        let recoveryRelaunchBlock = relaunch ? """
                if [ -d "$APP" ] && [ ! -L "$APP" ]; then
                    log_msg "Relaunching previous app so user is not stranded"
                    /usr/bin/open -n "$APP" || true
                fi
            """ : ""

        return """
        #!/bin/sh
        set -u

        PID=\(pid)
        APP=\(shellSingleQuote(targetPath))
        BACKUP=\(shellSingleQuote(backupPath))
        STAGED=\(shellSingleQuote(stagedPath))
        WORKDIR=\(shellSingleQuote(workDirPath))
        LOGFILE=\(shellSingleQuote(logFilePath))
        ERRORFILE=\(shellSingleQuote(errorMarkerPath))
        SCRIPT_SELF=\(shellSingleQuote(scriptSelfPath))

        log_msg() {
            TS=$(/bin/date -u '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || echo 'unknown-time')
            MSG="[$TS] [himalaya-swap] $1"
            if [ -n "$LOGFILE" ]; then
                if [ ! -L "$LOGFILE" ]; then
                    printf '%s\\n' "$MSG" >> "$LOGFILE" 2>/dev/null || true
                fi
            else
                printf '%s\\n' "$MSG" >&2
            fi
        }

        write_error_marker() {
            if [ -n "$ERRORFILE" ] && [ ! -L "$ERRORFILE" ]; then
                printf '%s\\n' "$1" > "$ERRORFILE" 2>/dev/null || true
                /bin/chmod 600 "$ERRORFILE" 2>/dev/null || true
            fi
        }

        cleanup_self_script() {
            if [ -n "$SCRIPT_SELF" ] && [ ! -L "$SCRIPT_SELF" ]; then
                /bin/rm -f "$SCRIPT_SELF" 2>/dev/null || true
            fi
        }

        run_swap() {
            log_msg "Starting atomic swap for PID=$PID target=$APP"

            WAIT_COUNT=0
            while kill -0 "$PID" 2>/dev/null; do
                if [ "$WAIT_COUNT" -ge 300 ]; then
                    break
                fi
                /bin/sleep 0.1
                WAIT_COUNT=$((WAIT_COUNT + 1))
            done

            if kill -0 "$PID" 2>/dev/null; then
                log_msg "Timed out after 30s waiting for PID=$PID to exit; preserving staged update and aborting"
                cleanup_self_script
                exit 1
            fi

            if [ -L "$APP" ] || [ -L "$STAGED" ] || [ -L "$BACKUP" ]; then
                recover_and_fail "Refused symbolic link at target, staged, or backup app path"
            fi

            if [ ! -d "$STAGED" ] || [ -L "$STAGED" ]; then
                recover_and_fail "Staged app bundle is missing or invalid before swap"
            fi

            if [ -e "$BACKUP" ] || [ -L "$BACKUP" ]; then
                /bin/rm -rf "$BACKUP" 2>/dev/null || true
            fi
            if [ -e "$BACKUP" ] || [ -L "$BACKUP" ]; then
                recover_and_fail "Failed clearing existing backup path before swap"
            fi

            if [ -e "$APP" ]; then
                if ! mv "$APP" "$BACKUP"; then
                    recover_and_fail "Failed moving current app to backup path"
                fi
            fi

            if ! mv "$STAGED" "$APP"; then
                if [ -e "$BACKUP" ]; then
                    /bin/rm -rf "$APP" 2>/dev/null || true
                    mv "$BACKUP" "$APP" 2>/dev/null || true
                    /usr/bin/touch "$APP" 2>/dev/null || true
                fi
                recover_and_fail "Failed moving staged app into target location; restored previous version"
            fi

            /usr/bin/xattr -dr com.apple.quarantine "$APP" 2>/dev/null || true
            /usr/bin/touch "$APP" 2>/dev/null || true
        \(launchAndVerifyBlock)
            /bin/rm -rf "$BACKUP" 2>/dev/null || true
            if [ -n "$WORKDIR" ] && [ ! -L "$WORKDIR" ]; then
                /bin/rm -rf "$WORKDIR" 2>/dev/null || true
            fi
            cleanup_self_script
            log_msg "Atomic swap completed successfully"
            exit 0
        }

        recover_and_fail() {
            REASON="$1"
            log_msg "ERROR: $REASON"
            if [ ! -d "$APP" ] && [ -d "$BACKUP" ] && [ ! -L "$BACKUP" ]; then
                mv "$BACKUP" "$APP" 2>/dev/null || true
                /usr/bin/touch "$APP" 2>/dev/null || true
            fi
            write_error_marker "$REASON"
        \(recoveryRelaunchBlock)
            if [ -n "$WORKDIR" ] && [ ! -L "$WORKDIR" ]; then
                /bin/rm -rf "$WORKDIR" 2>/dev/null || true
            fi
            cleanup_self_script
            exit 1
        }

        run_swap
        """
    }

    // MARK: - Detached Script Spawner

    private static func launchDetachedShellScript(
        at scriptURL: URL,
        logFileURL: URL? = nil
    ) throws {
        func requireSpawnOK(_ status: Int32, _ step: String) throws {
            guard status == 0 else {
                throw GitHubReleaseUpdaterError.swapScriptLaunchFailed("\(step) failed (\(status))")
            }
        }

        let resolvedLogPath: String
        if let logFileURL {
            let standardizedLogURL = logFileURL.standardizedFileURL
            try AtomicFileStore.rejectIfSymlink(at: standardizedLogURL)
            try ensurePrivateDirectory(at: standardizedLogURL.deletingLastPathComponent())
            try AtomicFileStore.rejectIfSymlink(at: standardizedLogURL)

            // Pre-create/truncate with strict 0600 permissions before spawning so umask cannot weaken it.
            let preFD = Darwin.open(standardizedLogURL.path, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW, 0o600)
            guard preFD >= 0 else {
                throw GitHubReleaseUpdaterError.swapScriptLaunchFailed("Failed preparing swap log file (errno \(errno))")
            }
            let chmodStatus = Darwin.fchmod(preFD, 0o600)
            let chmodErrno = errno
            _ = Darwin.close(preFD)
            guard chmodStatus == 0 else {
                throw GitHubReleaseUpdaterError.swapScriptLaunchFailed(
                    "Failed setting permissions on swap log file (errno \(chmodErrno))"
                )
            }
            resolvedLogPath = standardizedLogURL.path
        } else {
            resolvedLogPath = "/dev/null"
        }

        var attr: posix_spawnattr_t?
        try requireSpawnOK(posix_spawnattr_init(&attr), "posix_spawnattr_init")
        defer { _ = posix_spawnattr_destroy(&attr) }
        try requireSpawnOK(
            posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT)),
            "posix_spawnattr_setflags(SETSID|CLOEXEC_DEFAULT)"
        )

        var fileActions: posix_spawn_file_actions_t?
        try requireSpawnOK(posix_spawn_file_actions_init(&fileActions), "posix_spawn_file_actions_init")
        defer { _ = posix_spawn_file_actions_destroy(&fileActions) }

        try requireSpawnOK(
            posix_spawn_file_actions_addopen(&fileActions, STDIN_FILENO, "/dev/null", O_RDONLY, 0),
            "posix_spawn stdin redirect"
        )
        let logOpenFlags: Int32 = (logFileURL != nil) ? (O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW) : O_WRONLY
        let logMode: mode_t = (logFileURL != nil) ? 0o600 : 0
        try requireSpawnOK(
            posix_spawn_file_actions_addopen(&fileActions, STDOUT_FILENO, resolvedLogPath, logOpenFlags, logMode),
            "posix_spawn stdout redirect"
        )
        try requireSpawnOK(
            posix_spawn_file_actions_adddup2(&fileActions, STDOUT_FILENO, STDERR_FILENO),
            "posix_spawn stderr redirect"
        )

        // Minimal clean environment to prevent DYLD_* or caller PATH injection.
        let shellArg = strdup("/bin/sh")
        let scriptArg = strdup(scriptURL.path)
        let pathEnv = strdup("PATH=/usr/bin:/bin")
        var argv: [UnsafeMutablePointer<CChar>?] = [shellArg, scriptArg, nil]
        var envp: [UnsafeMutablePointer<CChar>?] = [pathEnv, nil]
        defer {
            for ptr in argv where ptr != nil { free(ptr) }
            for ptr in envp where ptr != nil { free(ptr) }
        }
        guard shellArg != nil, scriptArg != nil, pathEnv != nil else {
            throw GitHubReleaseUpdaterError.swapScriptLaunchFailed(
                "Failed allocating posix_spawn argument/environment strings (strdup returned nil)"
            )
        }

        var childPID: pid_t = 0
        let spawnStatus = Darwin.posix_spawn(&childPID, "/bin/sh", &fileActions, &attr, &argv, &envp)
        guard spawnStatus == 0 else {
            throw GitHubReleaseUpdaterError.swapScriptLaunchFailed("posix_spawn failed with errno \(spawnStatus)")
        }
    }

    private static func shellSingleQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
