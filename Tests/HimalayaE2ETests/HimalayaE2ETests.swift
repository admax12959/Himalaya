import CryptoKit
import Darwin
import Foundation
import Network
import os
import Testing
import HimalayaCore
import HimalayaInfra

/// Pure-Swift local loopback TCP server backed by `Network.NWListener` (`127.0.0.1:0`)
/// for deterministic offline loopback socket E2E tests.
private final class LoopbackNWListenerServer: @unchecked Sendable {
    enum Behavior: Sendable {
        case socks5NoAuth
        case httpOnly
        case stallAfterGreeting
    }

    private struct State {
        var connections: [ObjectIdentifier: NWConnection] = [:]
        var stopped = false
    }

    var port: Int {
        portStorage.withLock { $0 }
    }

    private let portStorage = OSAllocatedUnfairLock<Int>(initialState: 0)
    private let listener: NWListener
    private let queue: DispatchQueue
    private let behavior: Behavior
    private let state = OSAllocatedUnfairLock<State>(initialState: State())
    private let greetingReceivedStream: AsyncStream<Void>
    private let greetingReceivedContinuation: AsyncStream<Void>.Continuation
    private let stalledClosedStream: AsyncStream<Void>
    private let stalledClosedContinuation: AsyncStream<Void>.Continuation

    init(behavior: Behavior) async throws {
        self.behavior = behavior
        self.queue = DispatchQueue(label: "dev.himalaya.e2e.nwlistener.\(UUID().uuidString)")

        let greetingPair = AsyncStream<Void>.makeStream()
        self.greetingReceivedStream = greetingPair.stream
        self.greetingReceivedContinuation = greetingPair.continuation

        let closedPair = AsyncStream<Void>.makeStream()
        self.stalledClosedStream = closedPair.stream
        self.stalledClosedContinuation = closedPair.continuation

        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        params.requiredLocalEndpoint = NWEndpoint.hostPort(
            host: .ipv4(.loopback),
            port: .any
        )

        let listener = try NWListener(using: params)
        self.listener = listener

        let boundPort: Int = try await withCheckedThrowingContinuation { continuation in
            let resumed = OSAllocatedUnfairLock<Bool>(initialState: false)
            listener.stateUpdateHandler = { listenerState in
                switch listenerState {
                case .ready:
                    let shouldResume = resumed.withLock { flag -> Bool in
                        guard !flag else { return false }
                        flag = true
                        return true
                    }
                    if shouldResume {
                        if let rawPort = listener.port?.rawValue, rawPort > 0 {
                            continuation.resume(returning: Int(rawPort))
                        } else {
                            continuation.resume(throwing: NSError(domain: "LoopbackNWListenerServer", code: 1))
                        }
                    }
                case .failed(let error):
                    let shouldResume = resumed.withLock { flag -> Bool in
                        guard !flag else { return false }
                        flag = true
                        return true
                    }
                    if shouldResume {
                        continuation.resume(throwing: error)
                    }
                case .cancelled:
                    let shouldResume = resumed.withLock { flag -> Bool in
                        guard !flag else { return false }
                        flag = true
                        return true
                    }
                    if shouldResume {
                        continuation.resume(throwing: CancellationError())
                    }
                default:
                    break
                }
            }
            listener.newConnectionHandler = { [weak self] connection in
                self?.handleIncoming(connection)
            }
            listener.start(queue: queue)
        }
        portStorage.withLock { $0 = boundPort }
    }

    func waitForGreetingReceived() async {
        var iterator = greetingReceivedStream.makeAsyncIterator()
        _ = await iterator.next()
    }

    func waitForStalledConnectionClosed() async {
        var iterator = stalledClosedStream.makeAsyncIterator()
        _ = await iterator.next()
    }

    private func handleIncoming(_ connection: NWConnection) {
        let id = ObjectIdentifier(connection)
        let accepted = state.withLock { st -> Bool in
            guard !st.stopped else { return false }
            st.connections[id] = connection
            return true
        }
        guard accepted else {
            connection.cancel()
            return
        }

        connection.stateUpdateHandler = { [weak self] connState in
            switch connState {
            case .failed, .cancelled:
                self?.removeConnection(id: id)
            default:
                break
            }
        }
        connection.start(queue: queue)

        switch behavior {
        case .socks5NoAuth:
            connection.receive(minimumIncompleteLength: 1, maximumLength: 64) { [weak self] data, _, _, error in
                guard let self, error == nil, let data, !data.isEmpty else {
                    connection.cancel()
                    self?.removeConnection(id: id)
                    return
                }
                let reply = Data([0x05, 0x00])
                connection.send(content: reply, completion: .contentProcessed { _ in
                    connection.cancel()
                    self.removeConnection(id: id)
                })
            }

        case .httpOnly:
            connection.receive(minimumIncompleteLength: 1, maximumLength: 256) { [weak self] data, _, _, error in
                guard let self, error == nil, let data, !data.isEmpty else {
                    connection.cancel()
                    self?.removeConnection(id: id)
                    return
                }
                let reply = Data("HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\n\r\n".utf8)
                connection.send(content: reply, completion: .contentProcessed { _ in
                    connection.cancel()
                    self.removeConnection(id: id)
                })
            }

        case .stallAfterGreeting:
            connection.receive(minimumIncompleteLength: 1, maximumLength: 64) { [weak self] data, _, isComplete, error in
                guard let self else {
                    connection.cancel()
                    return
                }
                if error != nil || (isComplete && (data == nil || data?.isEmpty == true)) {
                    connection.cancel()
                    self.removeConnection(id: id)
                    return
                }
                if let data, !data.isEmpty {
                    self.greetingReceivedContinuation.yield(())
                    // Keep connection open until peer disconnects on cancellation or server stops
                    self.waitForPeerClose(connection: connection, id: id)
                }
            }
        }
    }

    private func waitForPeerClose(connection: NWConnection, id: ObjectIdentifier) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64) { [weak self] _, _, isComplete, error in
            guard let self else { return }
            if isComplete || error != nil {
                self.stalledClosedContinuation.yield(())
                connection.cancel()
                self.removeConnection(id: id)
            } else {
                self.waitForPeerClose(connection: connection, id: id)
            }
        }
    }

    private func removeConnection(id: ObjectIdentifier) {
        _ = state.withLock { $0.connections.removeValue(forKey: id) }
    }

    func stop() {
        let activeConnections: [NWConnection] = state.withLock { st in
            st.stopped = true
            let conns = Array(st.connections.values)
            st.connections.removeAll()
            return conns
        }
        for conn in activeConnections {
            conn.cancel()
        }
        listener.cancel()
        greetingReceivedContinuation.finish()
        stalledClosedContinuation.finish()
    }

    deinit {
        stop()
    }
}

@Suite("Sandboxed Compliant E2E Tests (Zero Host Mutation, Zero External Network)", .serialized)
struct HimalayaE2ETests {

    private func runProcess(
        _ executable: URL,
        args: [String],
        env: [String: String]
    ) async -> (Int32, String, String) {
        var fullEnv = ProcessInfo.processInfo.environment
        for (k, v) in env { fullEnv[k] = v }
        let output = await AsyncProcessRunner.run(
            executable: executable,
            arguments: args,
            environment: fullEnv,
            timeout: .seconds(60)
        )
        return (output.exitCode, output.stdout, output.stderr)
    }

    private func spawnShortLivedSleeper(durationSeconds: String) async throws -> (pid: Int32, waitForExit: @Sendable () async -> Void) {
        final class ExitGate: @unchecked Sendable {
            private let lock = OSAllocatedUnfairLock<(finished: Bool, continuation: CheckedContinuation<Void, Never>?)>(
                initialState: (false, nil)
            )
            func signalFinished() {
                let pending = lock.withLock { state -> CheckedContinuation<Void, Never>? in
                    state.finished = true
                    let cont = state.continuation
                    state.continuation = nil
                    return cont
                }
                pending?.resume()
            }
            func wait() async {
                await withCheckedContinuation { continuation in
                    let alreadyFinished = lock.withLock { state -> Bool in
                        if state.finished { return true }
                        state.continuation = continuation
                        return false
                    }
                    if alreadyFinished {
                        continuation.resume()
                    }
                }
            }
        }
        let exitGate = ExitGate()
        let pid: Int32 = try await withCheckedThrowingContinuation { startCont in
            DispatchQueue.global(qos: .userInitiated).async {
                let sleeper = Process()
                sleeper.executableURL = URL(fileURLWithPath: "/bin/sleep")
                sleeper.arguments = [durationSeconds]
                do {
                    try sleeper.run()
                } catch {
                    exitGate.signalFinished()
                    startCont.resume(throwing: error)
                    return
                }
                startCont.resume(returning: sleeper.processIdentifier)
                sleeper.waitUntilExit()
                exitGate.signalFinished()
            }
        }
        return (pid, { await exitGate.wait() })
    }

    private func sha256TreeSnapshot(of rootDir: URL) throws -> [String: String] {
        let fm = FileManager.default
        let basePath = rootDir.standardizedFileURL.path
        guard let enumerator = fm.enumerator(
            at: rootDir,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
            options: []
        ) else {
            return [:]
        }
        var snapshot: [String: String] = [:]
        for case let fileURL as URL in enumerator {
            let values = try fileURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true else { continue }
            let standardized = fileURL.standardizedFileURL.path
            let relative = standardized.hasPrefix(basePath)
                ? String(standardized.dropFirst(basePath.count))
                : standardized
            let data = try Data(contentsOf: fileURL)
            let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            snapshot[relative] = digest
        }
        return snapshot
    }

    // MARK: - Isolated App Updater E2E Tests (Temp Directory ONLY — never touches host /Applications)

    private func createSignedUpdaterTestApp(
        at appURL: URL,
        version: String,
        bundleIdentifier: String,
        workDir: URL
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
        try Data("\(version)\n".utf8).write(to: resourcesDir.appendingPathComponent("version.txt"))

        let srcFile = workDir.appendingPathComponent("updater-e2e-\(UUID().uuidString).c")
        defer { try? fm.removeItem(at: srcFile) }
        try Data("int main(void) { return 0; }\n".utf8).write(to: srcFile)

        let binaryURL = macOSDir.appendingPathComponent("Himalaya")
        let (ccRC, _, ccErr) = await runProcess(
            URL(fileURLWithPath: "/usr/bin/clang"),
            args: ["-O0", srcFile.path, "-o", binaryURL.path],
            env: [:]
        )
        #expect(ccRC == 0, "clang failed compiling updater E2E app: \(ccErr)")
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binaryURL.path)

        let (signRC, _, signErr) = await runProcess(
            URL(fileURLWithPath: "/usr/bin/codesign"),
            args: ["--force", "--sign", "-", "--identifier", bundleIdentifier, appURL.path],
            env: [:]
        )
        #expect(signRC == 0, "codesign failed signing updater E2E app: \(signErr)")
    }

    @Test("E2E 1 (Updater DMG): Real signed DMG creation, SHA-256 verification, read-only mount, and codesign BundleID origin parity")
    func e2eUpdaterRealDMGMountChecksumAndSignatureParity() async throws {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("himalaya-e2e-updater-dmg-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempRoot) }

        let oldApp = tempRoot.appendingPathComponent("Current/Himalaya.app", isDirectory: true)
        let dmgSourceDir = tempRoot.appendingPathComponent("DMGSource", isDirectory: true)
        let newAppInSource = dmgSourceDir.appendingPathComponent("Himalaya.app", isDirectory: true)
        let imposterApp = tempRoot.appendingPathComponent("Imposter/Himalaya.app", isDirectory: true)

        try await createSignedUpdaterTestApp(at: oldApp, version: "0.5.1", bundleIdentifier: "dev.himalaya.macos", workDir: tempRoot)
        try await createSignedUpdaterTestApp(at: newAppInSource, version: "0.5.2", bundleIdentifier: "dev.himalaya.macos", workDir: tempRoot)
        try await createSignedUpdaterTestApp(at: imposterApp, version: "0.5.2", bundleIdentifier: "com.attacker.fake", workDir: tempRoot)

        // Build a real local DMG + .sha256 sidecar using hdiutil
        let dmgName = "Himalaya-v0.5.2-macos-e2e.dmg"
        let dmgURL = tempRoot.appendingPathComponent(dmgName)
        let (createRC, _, createErr) = await runProcess(
            URL(fileURLWithPath: "/usr/bin/hdiutil"),
            args: ["create", "-volname", "HimalayaE2E052", "-srcfolder", dmgSourceDir.path, "-ov", "-format", "UDZO", dmgURL.path],
            env: [:]
        )
        #expect(createRC == 0, "hdiutil create failed: \(createErr)")

        let dmgSHA = try GitHubReleaseUpdater.sha256Hex(ofFileAt: dmgURL)
        let shaText = "\(dmgSHA)  \(dmgName)\n"
        try GitHubReleaseUpdater.verifySHA256(fileURL: dmgURL, checksumFileText: shaText, expectedFilename: dmgName)

        // Mount DMG read-only with -nobrowse -readonly -plist and guarantee non-blocking detach
        let attachResult = await AsyncProcessRunner.run(
            executable: URL(fileURLWithPath: "/usr/bin/hdiutil"),
            arguments: ["attach", "-nobrowse", "-readonly", "-plist", dmgURL.path],
            timeout: .seconds(60)
        )
        #expect(attachResult.exitCode == 0, "hdiutil attach failed: \(attachResult.stderr)")
        let mountPoint = try #require(GitHubReleaseUpdater.parseMountPoint(fromHdiutilPlist: attachResult.stdout))

        let detachMount: () async -> Void = {
            _ = await AsyncProcessRunner.run(
                executable: URL(fileURLWithPath: "/usr/bin/hdiutil"),
                arguments: ["detach", "-force", mountPoint.path],
                timeout: .seconds(30)
            )
        }

        do {
            let mountedAppURL = mountPoint.appendingPathComponent("Himalaya.app", isDirectory: true)
            #expect(fm.fileExists(atPath: mountedAppURL.path))

            // Stage via ditto and run full pre-apply manifest + strict codesign + BundleID parity check
            let stagedAppURL = tempRoot.appendingPathComponent("Staged/Himalaya.app", isDirectory: true)
            let (dittoRC, _, dittoErr) = await runProcess(
                URL(fileURLWithPath: "/usr/bin/ditto"),
                args: [mountedAppURL.path, stagedAppURL.path],
                env: [:]
            )
            #expect(dittoRC == 0, "ditto staging failed: \(dittoErr)")

            let releaseInfo = GitHubReleaseInfo(
                tagName: "v0.5.2",
                version: AppSemanticVersion(major: 0, minor: 5, patch: 2),
                title: "Himalaya v0.5.2",
                notes: "E2E release",
                htmlURL: URL(string: "https://github.com/admax12959/Himalaya/releases/tag/v0.5.2")!,
                dmgAsset: GitHubReleaseAsset(
                    name: dmgName,
                    downloadURL: URL(string: "https://github.com/admax12959/Himalaya/releases/download/v0.5.2/\(dmgName)")!,
                    size: 1024
                ),
                sha256Asset: nil,
                publishedAt: nil
            )
            let validHashes = try GitHubReleaseUpdater.computeBundleIntegrityManifest(at: stagedAppURL)
            let validManifest = StagedUpdateManifest(
                release: releaseInfo,
                dmgSHA256: dmgSHA,
                criticalFileHashes: validHashes
            )

            // Matching BundleID (dev.himalaya.macos == dev.himalaya.macos) MUST pass
            try await GitHubReleaseUpdater.verifyStagedBundleBeforeApply(
                manifest: validManifest,
                stagedAppURL: stagedAppURL,
                currentBundleURL: oldApp
            )

            // Mismatched BundleID (com.attacker.fake != dev.himalaya.macos) MUST fail closed
            let imposterHashes = try GitHubReleaseUpdater.computeBundleIntegrityManifest(at: imposterApp)
            let imposterManifest = StagedUpdateManifest(
                release: releaseInfo,
                dmgSHA256: dmgSHA,
                criticalFileHashes: imposterHashes
            )
            await #expect {
                try await GitHubReleaseUpdater.verifyStagedBundleBeforeApply(
                    manifest: imposterManifest,
                    stagedAppURL: imposterApp,
                    currentBundleURL: oldApp
                )
            } throws: { error in
                if case GitHubReleaseUpdaterError.codeSignatureVerificationFailed(let detail) = error {
                    return detail.contains("Bundle identifier mismatch")
                }
                return false
            }
        } catch {
            await detachMount()
            throw error
        }
        await detachMount()
    }

    @Test("E2E 2 (Updater Swap): Real execution of buildSwapScript (relaunch: false) succeeds atomically, rolls back on failure, and prevents backup nesting corruption")
    func e2eUpdaterSwapScriptExecutionAndAntiStrandRollback() async throws {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("himalaya-e2e-swap-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempRoot, withIntermediateDirectories: true)

        var dirsToUnlock: [URL] = []
        defer {
            for dir in dirsToUnlock {
                _ = Darwin.chmod(dir.path, 0o755)
            }
            try? fm.removeItem(at: tempRoot)
        }

        // Helper: obtain a guaranteed-exited PID for rollback tests off the cooperative thread pool
        func exitedChildPID() async throws -> Int32 {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    let p = Process()
                    p.executableURL = URL(fileURLWithPath: "/usr/bin/true")
                    do {
                        try p.run()
                        let pid = p.processIdentifier
                        p.waitUntilExit()
                        continuation.resume(returning: pid)
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        }

        // Scenario A: Normal atomic swap waiting on a real short-lived PID
        let dirA = tempRoot.appendingPathComponent("scenario-a", isDirectory: true)
        let targetAppA = dirA.appendingPathComponent("Himalaya.app", isDirectory: true)
        let workDirA = dirA.appendingPathComponent("work-a", isDirectory: true)
        let stagedAppA = workDirA.appendingPathComponent("Himalaya.app", isDirectory: true)
        let logA = dirA.appendingPathComponent("last-swap.log")
        let errA = dirA.appendingPathComponent("last-swap-error.txt")
        let scriptA = dirA.appendingPathComponent("swap-a.sh")

        try await createSignedUpdaterTestApp(at: targetAppA, version: "0.5.1", bundleIdentifier: "dev.himalaya.macos", workDir: tempRoot)
        try await createSignedUpdaterTestApp(at: stagedAppA, version: "0.5.2", bundleIdentifier: "dev.himalaya.macos", workDir: tempRoot)

        // Spawn a short-lived child process and reap it on a non-cooperative GCD queue so kill -0 transitions cleanly
        let (livePID, waitForSleeperExit) = try await spawnShortLivedSleeper(durationSeconds: "0.1")

        let scriptTextA = GitHubReleaseUpdater.buildSwapScript(
            pid: livePID,
            targetAppURL: targetAppA,
            stagedAppURL: stagedAppA,
            workDirURL: workDirA,
            relaunch: false,
            logFileURL: logA,
            errorMarkerURL: errA,
            scriptSelfURL: scriptA
        )
        try AtomicFileStore.writeAtomically(Data(scriptTextA.utf8), to: scriptA, permissions: 0o700)
        let runA = await AsyncProcessRunner.run(
            executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: [scriptA.path],
            timeout: .seconds(15)
        )
        await waitForSleeperExit()
        #expect(runA.exitCode == 0, "Normal swap script failed: \(runA.stderr)")
        #expect(try String(contentsOf: targetAppA.appendingPathComponent("Contents/Resources/version.txt"), encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines) == "0.5.2")
        let (verifyRC, _, verifyErr) = await runProcess(
            URL(fileURLWithPath: "/usr/bin/codesign"),
            args: ["--verify", "--deep", "--strict", targetAppA.path],
            env: [:]
        )
        #expect(verifyRC == 0, "Swapped app failed codesign verify: \(verifyErr)")
        #expect(!fm.fileExists(atPath: targetAppA.path + ".himalaya-backup"))
        #expect(!fm.fileExists(atPath: workDirA.path))
        #expect(!fm.fileExists(atPath: scriptA.path))
        #expect(!fm.fileExists(atPath: errA.path))
        let logContentA = try String(contentsOf: logA, encoding: .utf8)
        #expect(logContentA.contains("Atomic swap completed successfully"))

        // Scenario B: Failure when $STAGED is missing -> preserves original app & writes last-swap-error.txt
        let dirB = tempRoot.appendingPathComponent("scenario-b", isDirectory: true)
        let targetAppB = dirB.appendingPathComponent("Himalaya.app", isDirectory: true)
        let missingStagedB = dirB.appendingPathComponent("missing/Himalaya.app", isDirectory: true)
        let logB = dirB.appendingPathComponent("last-swap.log")
        let errB = dirB.appendingPathComponent("last-swap-error.txt")
        let scriptB = dirB.appendingPathComponent("swap-b.sh")

        try await createSignedUpdaterTestApp(at: targetAppB, version: "0.5.1", bundleIdentifier: "dev.himalaya.macos", workDir: tempRoot)
        let scriptTextB = GitHubReleaseUpdater.buildSwapScript(
            pid: try await exitedChildPID(),
            targetAppURL: targetAppB,
            stagedAppURL: missingStagedB,
            workDirURL: nil,
            relaunch: false,
            logFileURL: logB,
            errorMarkerURL: errB,
            scriptSelfURL: scriptB
        )
        try AtomicFileStore.writeAtomically(Data(scriptTextB.utf8), to: scriptB, permissions: 0o700)
        let runB = await AsyncProcessRunner.run(
            executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: [scriptB.path],
            timeout: .seconds(15)
        )
        #expect(runB.exitCode == 1)
        #expect(try String(contentsOf: targetAppB.appendingPathComponent("Contents/Resources/version.txt"), encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines) == "0.5.1")
        let (verifyRCB, _, _) = await runProcess(
            URL(fileURLWithPath: "/usr/bin/codesign"),
            args: ["--verify", "--deep", "--strict", targetAppB.path],
            env: [:]
        )
        #expect(verifyRCB == 0)
        let errContentB = try String(contentsOf: errB, encoding: .utf8)
        #expect(errContentB.contains("Staged app bundle is missing or invalid before swap"))

        // Scenarios C & D rely on POSIX directory mode 0555 blocking unlink/rename for non-root users
        if Darwin.geteuid() != 0 {
            // Scenario C: Mid-swap rollback when mv "$STAGED" "$APP" fails AFTER mv "$APP" "$BACKUP"
            let dirC = tempRoot.appendingPathComponent("scenario-c", isDirectory: true)
            let targetAppC = dirC.appendingPathComponent("Himalaya.app", isDirectory: true)
            let lockedStagedParent = dirC.appendingPathComponent("locked-staging", isDirectory: true)
            let stagedAppC = lockedStagedParent.appendingPathComponent("Himalaya.app", isDirectory: true)
            let logC = dirC.appendingPathComponent("last-swap.log")
            let errC = dirC.appendingPathComponent("last-swap-error.txt")
            let scriptC = dirC.appendingPathComponent("swap-c.sh")

            try await createSignedUpdaterTestApp(at: targetAppC, version: "0.5.1", bundleIdentifier: "dev.himalaya.macos", workDir: tempRoot)
            try await createSignedUpdaterTestApp(at: stagedAppC, version: "0.5.2", bundleIdentifier: "dev.himalaya.macos", workDir: tempRoot)

            dirsToUnlock.append(lockedStagedParent)
            #expect(Darwin.chmod(lockedStagedParent.path, 0o555) == 0)

            let scriptTextC = GitHubReleaseUpdater.buildSwapScript(
                pid: try await exitedChildPID(),
                targetAppURL: targetAppC,
                stagedAppURL: stagedAppC,
                workDirURL: nil,
                relaunch: false,
                logFileURL: logC,
                errorMarkerURL: errC,
                scriptSelfURL: scriptC
            )
            try AtomicFileStore.writeAtomically(Data(scriptTextC.utf8), to: scriptC, permissions: 0o700)
            let runC = await AsyncProcessRunner.run(
                executable: URL(fileURLWithPath: "/bin/sh"),
                arguments: [scriptC.path],
                timeout: .seconds(15)
            )
            #expect(runC.exitCode == 1)
            #expect(try String(contentsOf: targetAppC.appendingPathComponent("Contents/Resources/version.txt"), encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines) == "0.5.1")
            #expect(!fm.fileExists(atPath: targetAppC.path + ".himalaya-backup"))
            let (verifyRCC, _, _) = await runProcess(
                URL(fileURLWithPath: "/usr/bin/codesign"),
                args: ["--verify", "--deep", "--strict", targetAppC.path],
                env: [:]
            )
            #expect(verifyRCC == 0)
            let errContentC = try String(contentsOf: errC, encoding: .utf8)
            #expect(errContentC.contains("restored previous version"))

            // Scenario D: Residual unremovable $BACKUP aborts BEFORE mv "$APP" "$BACKUP" (zero directory nesting corruption)
            let dirD = tempRoot.appendingPathComponent("scenario-d", isDirectory: true)
            let targetAppD = dirD.appendingPathComponent("Himalaya.app", isDirectory: true)
            let stagedAppD = dirD.appendingPathComponent("staged/Himalaya.app", isDirectory: true)
            let residualBackupD = URL(fileURLWithPath: targetAppD.path + ".himalaya-backup", isDirectory: true)
            let logD = dirD.appendingPathComponent("last-swap.log")
            let errD = dirD.appendingPathComponent("last-swap-error.txt")
            let scriptD = dirD.appendingPathComponent("swap-d.sh")

            try await createSignedUpdaterTestApp(at: targetAppD, version: "0.5.1", bundleIdentifier: "dev.himalaya.macos", workDir: tempRoot)
            try await createSignedUpdaterTestApp(at: stagedAppD, version: "0.5.2", bundleIdentifier: "dev.himalaya.macos", workDir: tempRoot)
            try fm.createDirectory(at: residualBackupD, withIntermediateDirectories: true)
            try Data("locked".utf8).write(to: residualBackupD.appendingPathComponent("sentinel.txt"))

            dirsToUnlock.append(residualBackupD)
            #expect(Darwin.chmod(residualBackupD.path, 0o555) == 0)

            let scriptTextD = GitHubReleaseUpdater.buildSwapScript(
                pid: try await exitedChildPID(),
                targetAppURL: targetAppD,
                stagedAppURL: stagedAppD,
                workDirURL: nil,
                relaunch: false,
                logFileURL: logD,
                errorMarkerURL: errD,
                scriptSelfURL: scriptD
            )
            try AtomicFileStore.writeAtomically(Data(scriptTextD.utf8), to: scriptD, permissions: 0o700)
            let runD = await AsyncProcessRunner.run(
                executable: URL(fileURLWithPath: "/bin/sh"),
                arguments: [scriptD.path],
                timeout: .seconds(15)
            )
            #expect(runD.exitCode == 1)
            let errContentD = try String(contentsOf: errD, encoding: .utf8)
            #expect(errContentD.contains("Failed clearing existing backup path before swap"))
            // Original app stays completely intact at targetAppD and was NOT nested inside residualBackupD/Himalaya.app
            #expect(try String(contentsOf: targetAppD.appendingPathComponent("Contents/Resources/version.txt"), encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines) == "0.5.1")
            #expect(!fm.fileExists(atPath: residualBackupD.appendingPathComponent("Himalaya.app").path))
            let (verifyRCD, _, _) = await runProcess(
                URL(fileURLWithPath: "/usr/bin/codesign"),
                args: ["--verify", "--deep", "--strict", targetAppD.path],
                env: [:]
            )
            #expect(verifyRCD == 0)
        } else {
            fputs(
                "[HimalayaE2ETests] DIAGNOSTIC: Skipping POSIX chmod 0555 rollback Scenarios C & D because geteuid() == 0 (root bypasses DAC directory write-bit restrictions); Scenarios A & B swap rollback assertions still executed.\n",
                stderr
            )
        }
    }

    // MARK: - Compliant v2 Sandboxed E2E Tests (Zero Host Mutation, Zero External Network)

    @Test("E2E 3 (DirectOriginalEngine): Sandboxed MockTarget.app receives exact Chromium flags & 8 proxy env vars with zero bundle mutation")
    func e2eDirectOriginalEngineSandboxedMockAppLaunch() async throws {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("himalaya-e2e-direct-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempRoot) }

        // Dynamically assemble a minimal POSIX MockTarget.app strictly inside temporaryDirectory
        let mockAppURL = tempRoot.appendingPathComponent("MockTarget.app", isDirectory: true)
        let macOSDir = mockAppURL.appendingPathComponent("Contents/MacOS", isDirectory: true)
        let resourcesDir = mockAppURL.appendingPathComponent("Contents/Resources", isDirectory: true)
        try fm.createDirectory(at: macOSDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: resourcesDir, withIntermediateDirectories: true)

        let infoPlist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>CFBundleExecutable</key><string>MockTarget</string>
            <key>CFBundleIdentifier</key><string>dev.himalaya.e2e.mocktarget</string>
            <key>CFBundleName</key><string>MockTarget</string>
            <key>CFBundlePackageType</key><string>APPL</string>
            <key>CFBundleShortVersionString</key><string>1.0.0</string>
        </dict>
        </plist>
        """
        try Data(infoPlist.utf8).write(to: mockAppURL.appendingPathComponent("Contents/Info.plist"))
        try Data("immutable-sentinel\n".utf8).write(to: resourcesDir.appendingPathComponent("sentinel.txt"))

        let scriptBody = """
        #!/bin/sh
        set -eu
        OUT="${MOCK_DUMP_FILE:?missing MOCK_DUMP_FILE}"
        : > "$OUT"
        for arg in "$@"; do
            printf 'ARG:%s\n' "$arg" >> "$OUT"
        done
        printf 'ENV:ALL_PROXY=%s\n' "${ALL_PROXY-}" >> "$OUT"
        printf 'ENV:all_proxy=%s\n' "${all_proxy-}" >> "$OUT"
        printf 'ENV:HTTP_PROXY=%s\n' "${HTTP_PROXY-}" >> "$OUT"
        printf 'ENV:http_proxy=%s\n' "${http_proxy-}" >> "$OUT"
        printf 'ENV:HTTPS_PROXY=%s\n' "${HTTPS_PROXY-}" >> "$OUT"
        printf 'ENV:https_proxy=%s\n' "${https_proxy-}" >> "$OUT"
        printf 'ENV:NO_PROXY=%s\n' "${NO_PROXY-}" >> "$OUT"
        printf 'ENV:no_proxy=%s\n' "${no_proxy-}" >> "$OUT"
        printf 'ENV:NODE_USE_ENV_PROXY=%s\n' "${NODE_USE_ENV_PROXY-}" >> "$OUT"
        exit 0
        """
        let executableURL = macOSDir.appendingPathComponent("MockTarget")
        try Data((scriptBody + "\n").utf8).write(to: executableURL)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executableURL.path)

        // Capture SHA-256 of EVERY file in MockTarget.app BEFORE launch
        let hashesBefore = try sha256TreeSnapshot(of: mockAppURL)
        #expect(hashesBefore.count == 3)

        let engine = DirectOriginalEngine()

        // Case A: IPv4 mixed mode with blockUDP = true
        let noProxyA = "localhost,127.0.0.1,::1,*.local"
        let cfgA = ProxyConfig(
            portMode: .mixed,
            host: "127.0.0.1",
            mixedPort: 7897,
            socksPort: 7897,
            httpPort: 7897,
            httpsPort: 7897,
            noProxy: noProxyA,
            blockUDP: true
        )
        let planA = try engine.prepareLaunchPlan(sourceAppURL: mockAppURL, config: cfgA)
        let dumpFileA = tempRoot.appendingPathComponent("dump-a.txt")
        var launchEnvA = planA.environment
        launchEnvA["MOCK_DUMP_FILE"] = dumpFileA.path

        let (rcA, _, errA) = await runProcess(planA.executableURL, args: planA.arguments, env: launchEnvA)
        #expect(rcA == 0, "DirectOriginalEngine Case A launch failed: \(errA)")

        let linesA = try String(contentsOf: dumpFileA, encoding: .utf8)
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map(String.init)
        let argsA = linesA.filter { $0.hasPrefix("ARG:") }
        #expect(
            argsA == [
                "ARG:--proxy-server=socks5://127.0.0.1:7897",
                "ARG:--proxy-bypass-list=localhost;127.0.0.1;::1;*.local",
                "ARG:--host-resolver-rules=MAP * ~NOTFOUND , EXCLUDE 127.0.0.1 , EXCLUDE localhost , EXCLUDE ::1 , EXCLUDE [::1] , EXCLUDE *.local",
                "ARG:--disable-quic",
                "ARG:--force-webrtc-ip-handling-policy=disable_non_proxied_udp"
            ]
        )
        #expect(linesA.contains("ENV:ALL_PROXY=socks5h://127.0.0.1:7897"))
        #expect(linesA.contains("ENV:all_proxy=socks5h://127.0.0.1:7897"))
        #expect(linesA.contains("ENV:HTTP_PROXY=http://127.0.0.1:7897"))
        #expect(linesA.contains("ENV:http_proxy=http://127.0.0.1:7897"))
        #expect(linesA.contains("ENV:HTTPS_PROXY=http://127.0.0.1:7897"))
        #expect(linesA.contains("ENV:https_proxy=http://127.0.0.1:7897"))
        #expect(linesA.contains("ENV:NO_PROXY=\(noProxyA)"))
        #expect(linesA.contains("ENV:no_proxy=\(noProxyA)"))
        #expect(linesA.contains("ENV:NODE_USE_ENV_PROXY=1"))

        // Case B: IPv6 split mode with blockUDP = false
        let noProxyB = "localhost,::1"
        let cfgB = ProxyConfig(
            portMode: .split,
            host: "::1",
            mixedPort: 7897,
            socksPort: 1080,
            httpPort: 8080,
            httpsPort: 8443,
            noProxy: noProxyB,
            blockUDP: false
        )
        let planB = try engine.prepareLaunchPlan(sourceAppURL: mockAppURL, config: cfgB)
        let dumpFileB = tempRoot.appendingPathComponent("dump-b.txt")
        var launchEnvB = planB.environment
        launchEnvB["MOCK_DUMP_FILE"] = dumpFileB.path

        let (rcB, _, errB) = await runProcess(planB.executableURL, args: planB.arguments, env: launchEnvB)
        #expect(rcB == 0, "DirectOriginalEngine Case B launch failed: \(errB)")

        let linesB = try String(contentsOf: dumpFileB, encoding: .utf8)
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map(String.init)
        let argsB = linesB.filter { $0.hasPrefix("ARG:") }
        #expect(
            argsB == [
                "ARG:--proxy-server=socks5://[::1]:1080",
                "ARG:--proxy-bypass-list=localhost;::1",
                "ARG:--host-resolver-rules=MAP * ~NOTFOUND , EXCLUDE ::1 , EXCLUDE [::1] , EXCLUDE localhost"
            ]
        )
        #expect(linesB.contains("ENV:ALL_PROXY=socks5h://[::1]:1080"))
        #expect(linesB.contains("ENV:all_proxy=socks5h://[::1]:1080"))
        #expect(linesB.contains("ENV:HTTP_PROXY=http://[::1]:8080"))
        #expect(linesB.contains("ENV:http_proxy=http://[::1]:8080"))
        #expect(linesB.contains("ENV:HTTPS_PROXY=http://[::1]:8443"))
        #expect(linesB.contains("ENV:https_proxy=http://[::1]:8443"))
        #expect(linesB.contains("ENV:NO_PROXY=\(noProxyB)"))
        #expect(linesB.contains("ENV:no_proxy=\(noProxyB)"))
        #expect(linesB.contains("ENV:NODE_USE_ENV_PROXY=1"))

        // Case C: Default LAN NO_PROXY + custom .corp.internal emits complete safe EXCLUDE rules to child process
        let noProxyC = ProxyConfig.defaultNoProxy + ",.corp.internal"
        let cfgC = ProxyConfig(
            portMode: .mixed,
            host: "127.0.0.1",
            mixedPort: 7897,
            socksPort: 7897,
            httpPort: 7897,
            httpsPort: 7897,
            noProxy: noProxyC,
            blockUDP: true
        )
        let planC = try engine.prepareLaunchPlan(sourceAppURL: mockAppURL, config: cfgC)
        let dumpFileC = tempRoot.appendingPathComponent("dump-c.txt")
        var launchEnvC = planC.environment
        launchEnvC["MOCK_DUMP_FILE"] = dumpFileC.path

        let (rcC, _, errC) = await runProcess(planC.executableURL, args: planC.arguments, env: launchEnvC)
        #expect(rcC == 0, "DirectOriginalEngine Case C launch failed: \(errC)")

        let linesC = try String(contentsOf: dumpFileC, encoding: .utf8)
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map(String.init)
        let expectedRulesC = DirectOriginalEngine.buildHostResolverRules(for: cfgC)
        #expect(linesC.contains("ARG:--host-resolver-rules=\(expectedRulesC)"))
        #expect(DirectOriginalEngine.isValidHostResolverRules(expectedRulesC, proxyHost: "127.0.0.1"))
        #expect(expectedRulesC.contains("EXCLUDE 192.168.*"))
        #expect(expectedRulesC.contains("EXCLUDE 10.*"))
        #expect(expectedRulesC.contains("EXCLUDE 169.254.*"))
        #expect(expectedRulesC.contains("EXCLUDE 172.16.*"))
        #expect(expectedRulesC.contains("EXCLUDE 172.31.*"))
        #expect(expectedRulesC.contains("EXCLUDE corp.internal"))
        #expect(expectedRulesC.contains("EXCLUDE *.corp.internal"))
        let directivesC = expectedRulesC.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        #expect(!directivesC.contains("EXCLUDE 172.*"))
        #expect(!directivesC.contains("EXCLUDE *"))
        let lanHost = ["192", "168", "202", "104"].joined(separator: ".")
        let googleIP = ["172", "217", "160", "14"].joined(separator: ".")
        let matcherC = NoProxyMatcher(raw: noProxyC)
        #expect(matcherC.evaluateRoute(host: lanHost, proxyHost: "127.0.0.1")?.matchedResolverExcludePattern == "192.168.*")
        #expect(matcherC.evaluateRoute(host: googleIP, proxyHost: "127.0.0.1")?.matchedResolverExcludePattern == nil)

        // Verify 100% immutability of every file in MockTarget.app (zero copy, zero modification, zero re-signing)
        let hashesAfter = try sha256TreeSnapshot(of: mockAppURL)
        #expect(hashesAfter == hashesBefore, "MockTarget.app MUST remain 100% byte-for-byte unchanged after direct launch")
    }

    @Test("E2E 4 (NetworkDiagnosticsService Loopback): Real NWListener SOCKS5 handshake, HTTP-only detection, and prompt Task.cancel() socket teardown")
    func e2eNetworkDiagnosticsLocalLoopbackSockets() async throws {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("himalaya-e2e-diag-loopback-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempRoot) }

        let sandboxLogCenter = AppLogCenter(
            paths: AppSupportPaths(rootURL: tempRoot.appendingPathComponent("support", isDirectory: true)),
            capacity: 100,
            maxDiskBytes: 32 * 1024,
            minimumLevel: .debug,
            enableDiskPersistence: true
        )
        let sandboxConflictDetector = OriginalAppConflictDetector(
            singletonLockURL: tempRoot.appendingPathComponent("SingletonLock", isDirectory: false),
            runningAppsProvider: { [] },
            isPIDAlive: { _ in false }
        )

        // Offline stub for external HTTPS probes 2 & 3 (zero external network traffic)
        let offlineHTTPStub: NetworkDiagnosticsService.HTTPTransport = { request, _, _, _, _ in
            if request.url?.host == "cloudflare.com" {
                return HTTPByteResponse(statusCode: 200, etag: nil, data: Data("ip=203.0.113.99\nloc=US\n".utf8))
            }
            return HTTPByteResponse(statusCode: 204, etag: nil, data: Data())
        }

        // 1. Live local NWListener SOCKS5 server -> Probe 1 passes with real measured latency
        let socksServer = try await LoopbackNWListenerServer(behavior: .socks5NoAuth)
        defer { socksServer.stop() }

        let socksService = NetworkDiagnosticsService(
            conflictDetector: sandboxConflictDetector,
            proxyProbe: NetworkDiagnosticsService.defaultProxyProbe,
            httpTransport: offlineHTTPStub,
            systemProxyProvider: { nil },
            logCenter: sandboxLogCenter
        )
        let socksCfg = ProxyConfig(
            portMode: .socks5Only,
            host: "127.0.0.1",
            mixedPort: socksServer.port,
            socksPort: socksServer.port,
            httpPort: socksServer.port,
            httpsPort: socksServer.port,
            blockUDP: true
        )
        let socksOutput = try await socksService.runDiagnostics(context: NetworkDiagnosticsContext(config: socksCfg))
        let socksProbe1 = socksOutput.rows[DiagnosticProbeID.localProxyHandshake.rawValue]
        #expect(socksProbe1.severity == .pass)
        #expect((socksProbe1.latencyMs ?? 0) >= 1)
        #expect(NetworkDiagnosticsMachine.reduceVerdict(from: socksOutput.rows) == .ready)

        // Probing the same SOCKS5-only server in .mixed mode truthfully warns about missing HTTP CONNECT
        let misconfiguredMixedCfg = ProxyConfig(
            portMode: .mixed,
            host: "127.0.0.1",
            mixedPort: socksServer.port,
            socksPort: socksServer.port,
            httpPort: socksServer.port,
            httpsPort: socksServer.port,
            blockUDP: true
        )
        let mixedWarnOutput = try await socksService.runDiagnostics(context: NetworkDiagnosticsContext(config: misconfiguredMixedCfg))
        #expect(mixedWarnOutput.rows[DiagnosticProbeID.localProxyHandshake.rawValue].severity == .warn)

        // Privacy check on real loopback diagnostic run
        await sandboxLogCenter.flushPersistence()
        let diskLog = String(data: try AtomicFileStore.readData(at: sandboxLogCenter.paths.appLogURL), encoding: .utf8) ?? ""
        #expect(!diskLog.contains("203.0.113.99"))

        // 2. Live local NWListener HTTP-only server -> Probe 1 accurately blocks with .httpOnlyPort
        let httpOnlyServer = try await LoopbackNWListenerServer(behavior: .httpOnly)
        defer { httpOnlyServer.stop() }

        let httpOnlyCfg = ProxyConfig(
            portMode: .mixed,
            host: "127.0.0.1",
            mixedPort: httpOnlyServer.port,
            socksPort: httpOnlyServer.port,
            httpPort: httpOnlyServer.port,
            httpsPort: httpOnlyServer.port,
            blockUDP: true
        )
        let httpOnlyOutput = try await socksService.runDiagnostics(context: NetworkDiagnosticsContext(config: httpOnlyCfg))
        let httpOnlyProbe1 = httpOnlyOutput.rows[DiagnosticProbeID.localProxyHandshake.rawValue]
        let httpOnlyProbe2 = httpOnlyOutput.rows[DiagnosticProbeID.egressGeo.rawValue]
        let httpOnlyProbe3 = httpOnlyOutput.rows[DiagnosticProbeID.upstreamTLS.rawValue]
        let httpOnlyProbe4 = httpOnlyOutput.rows[DiagnosticProbeID.dnsAndProtocolPolicy.rawValue]
        #expect(httpOnlyProbe1.severity == .fail)
        #expect(httpOnlyProbe1.blockReason == .httpOnlyPort)
        #expect(httpOnlyProbe2.severity == .skipped)
        #expect(httpOnlyProbe3.severity == .skipped)
        #expect(httpOnlyProbe4.severity == .pass)
        #expect(NetworkDiagnosticsMachine.reduceVerdict(from: httpOnlyOutput.rows) == .blocked(.httpOnlyPort))

        // 3. Stalling local NWListener + Task.cancel() -> cancels immediately & tears down live socket
        let stallServer = try await LoopbackNWListenerServer(behavior: .stallAfterGreeting)
        defer { stallServer.stop() }

        let stallCfg = ProxyConfig(
            portMode: .mixed,
            host: "127.0.0.1",
            mixedPort: stallServer.port,
            socksPort: stallServer.port,
            httpPort: stallServer.port,
            httpsPort: stallServer.port,
            blockUDP: true
        )
        let diagTask = Task {
            try await socksService.runDiagnostics(context: NetworkDiagnosticsContext(config: stallCfg))
        }

        // Wait deterministically until the real POSIX SOCKS5 greeting arrives at NWListener,
        // then measure cancellation latency so setup jitter is not charged against teardown.
        await stallServer.waitForGreetingReceived()
        let cancelClock = ContinuousClock.now
        diagTask.cancel()

        await #expect(throws: CancellationError.self) {
            _ = try await diagTask.value
        }
        // Verify prompt teardown well below the 1500ms proxy timeout
        let cancelElapsed = cancelClock.duration(to: ContinuousClock.now)
        #expect(cancelElapsed < .milliseconds(1200), "Loopback socket cancellation took too long: \(cancelElapsed)")

        // Confirm the server observed client socket closure promptly
        await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                await stallServer.waitForStalledConnectionClosed()
                return true
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(2))
                return false
            }
            let closedPromptly = await group.next() ?? false
            group.cancelAll()
            #expect(closedPromptly, "Expected cancelled SOCKS5 probe to close loopback TCP connection promptly")
        }
    }

    @Test("E2E 5 (OriginalAppConflictDetector): Temporary SingletonLock detects live child PID without signaling or mutating lock, then clears after child exits")
    func e2eOriginalAppConflictDetectorTemporarySingletonLock() throws {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("himalaya-e2e-lock-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempRoot) }

        // Spawn a short-lived harmless /bin/sleep child strictly owned by this test
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sleep")
        child.arguments = ["30"]
        try child.run()
        defer {
            if child.isRunning {
                child.terminate()
                child.waitUntilExit()
            }
        }
        let childPID = child.processIdentifier
        #expect(childPID > 0)

        let lockURL = tempRoot.appendingPathComponent("SingletonLock", isDirectory: false)
        let expectedTarget = "localhost-\(childPID)"
        #expect(Darwin.symlink(expectedTarget, lockURL.path) == 0)

        var statBefore = stat()
        #expect(lstat(lockURL.path, &statBefore) == 0)

        // Inject temporary SingletonLock and empty runningAppsProvider (zero host NSWorkspace reads),
        // using real kill(pid, 0) liveness probe against our own temporary child PID.
        let detector = OriginalAppConflictDetector(
            singletonLockURL: lockURL,
            runningAppsProvider: { [] }
        )

        // 1. Live child PID -> .externalConflict(.singletonLock), child MUST stay alive, lock MUST stay intact
        let activeResult = detector.detect()
        #expect(
            activeResult == .externalConflict(
                OriginalAppConflictDetail(
                    pid: childPID,
                    source: .singletonLock,
                    lockTarget: expectedTarget
                )
            )
        )
        #expect(child.isRunning, "Conflict detector must NEVER terminate or signal the detected process")
        #expect(Darwin.kill(childPID, 0) == 0)

        // 2. When the same PID is passed as managedPID -> .managedInstanceRunning(pid:)
        let managedResult = detector.detect(managedPID: childPID)
        #expect(managedResult == .managedInstanceRunning(pid: childPID))
        #expect(child.isRunning)

        // 3. Test itself terminates the temporary /bin/sleep child and reaps it -> detector immediately returns .clear
        child.terminate()
        child.waitUntilExit()
        #expect(!child.isRunning)

        let clearedResult = detector.detect()
        #expect(clearedResult == .clear)

        // 4. SingletonLock symlink MUST remain completely intact on disk (strictly read-only detector)
        var statAfter = stat()
        #expect(lstat(lockURL.path, &statAfter) == 0)
        #expect(statAfter.st_ino == statBefore.st_ino)
        var targetBuf = [CChar](repeating: 0, count: Int(PATH_MAX))
        let targetLen = Darwin.readlink(lockURL.path, &targetBuf, targetBuf.count - 1)
        #expect(targetLen > 0)
        let actualTarget = String(bytes: targetBuf.prefix(max(0, targetLen)).map { UInt8(bitPattern: $0) }, encoding: .utf8)
        #expect(actualTarget == expectedTarget)
    }

    @Test("E2E 6 (Socks5hHTTPSClient): Real loopback SOCKS5h tunnel emits ATYP=0x03 domain CONNECT followed by TLS ClientHello with SNI, surfaces REP errors, and cancels promptly")
    func e2eSocks5hRawTunnelWireContract() async throws {
        struct WireCapture: Sendable {
            var greeting: [UInt8] = []
            var connectFrame: [UInt8] = []
            var tlsClientHello: [UInt8] = []
        }

        final class RawSocks5InspectingServer: @unchecked Sendable {
            enum Mode: Sendable {
                case captureHandshakeAndTLSClientHello
                case refuseConnect
            }

            var port: Int {
                portStorage.withLock { $0 }
            }
            private let portStorage = OSAllocatedUnfairLock<Int>(initialState: 0)
            private let listener: NWListener
            private let queue = DispatchQueue(label: "dev.himalaya.e2e.socks5h.inspect")
            private let mode: Mode
            private let capture = OSAllocatedUnfairLock<WireCapture>(initialState: WireCapture())
            private let capturedStream: AsyncStream<WireCapture>
            private let capturedContinuation: AsyncStream<WireCapture>.Continuation

            init(mode: Mode) async throws {
                self.mode = mode
                let pair = AsyncStream<WireCapture>.makeStream()
                self.capturedStream = pair.stream
                self.capturedContinuation = pair.continuation

                let params = NWParameters.tcp
                params.allowLocalEndpointReuse = true
                params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
                let listener = try NWListener(using: params)
                self.listener = listener

                let boundPort: Int = try await withCheckedThrowingContinuation { continuation in
                    let resumed = OSAllocatedUnfairLock<Bool>(initialState: false)
                    listener.stateUpdateHandler = { state in
                        switch state {
                        case .ready:
                            if resumed.withLock({ f -> Bool in guard !f else { return false }; f = true; return true }) {
                                continuation.resume(returning: Int(listener.port?.rawValue ?? 0))
                            }
                        case .failed(let error):
                            if resumed.withLock({ f -> Bool in guard !f else { return false }; f = true; return true }) {
                                continuation.resume(throwing: error)
                            }
                        default:
                            break
                        }
                    }
                    listener.newConnectionHandler = { [weak self] conn in
                        self?.handle(connection: conn)
                    }
                    listener.start(queue: queue)
                }
                portStorage.withLock { $0 = boundPort }
            }

            func waitForCapture(timeout: Duration = .seconds(3)) async -> WireCapture? {
                await withTaskGroup(of: WireCapture?.self) { group in
                    group.addTask {
                        var iter = self.capturedStream.makeAsyncIterator()
                        return await iter.next()
                    }
                    group.addTask {
                        try? await Task.sleep(for: timeout)
                        return nil
                    }
                    let first = await group.next() ?? nil
                    group.cancelAll()
                    return first
                }
            }

            private func yieldCurrentCaptureAndClose(_ connection: NWConnection) {
                let snapshot = capture.withLock { $0 }
                capturedContinuation.yield(snapshot)
                connection.cancel()
            }

            private func handle(connection: NWConnection) {
                connection.start(queue: queue)
                // Step 1: Receive SOCKS5 greeting [0x05, 0x01, 0x00]
                connection.receive(minimumIncompleteLength: 3, maximumLength: 16) { [weak self] data, _, _, error in
                    guard let self else {
                        connection.cancel()
                        return
                    }
                    guard error == nil, let data, data.count >= 3 else {
                        self.yieldCurrentCaptureAndClose(connection)
                        return
                    }
                    self.capture.withLock { $0.greeting = Array(data.prefix(3)) }
                    connection.send(content: Data([0x05, 0x00]), completion: .contentProcessed { sendErr in
                        guard sendErr == nil else {
                            self.yieldCurrentCaptureAndClose(connection)
                            return
                        }
                        // Step 2: Receive SOCKS5 CONNECT frame
                        connection.receive(minimumIncompleteLength: 7, maximumLength: 300) { data2, _, _, err2 in
                            guard err2 == nil, let data2, !data2.isEmpty else {
                                self.yieldCurrentCaptureAndClose(connection)
                                return
                            }
                            self.capture.withLock { $0.connectFrame = Array(data2) }
                            switch self.mode {
                            case .refuseConnect:
                                let refuse = Data([0x05, 0x05, 0x00, 0x01, 0, 0, 0, 0, 0, 0])
                                connection.send(content: refuse, completion: .contentProcessed { _ in
                                    self.yieldCurrentCaptureAndClose(connection)
                                })
                            case .captureHandshakeAndTLSClientHello:
                                let ok = Data([0x05, 0x00, 0x00, 0x01, 127, 0, 0, 1, 0x08, 0x21])
                                connection.send(content: ok, completion: .contentProcessed { sendErr2 in
                                    guard sendErr2 == nil else {
                                        self.yieldCurrentCaptureAndClose(connection)
                                        return
                                    }
                                    // Step 3: Receive initial TLS ClientHello bytes
                                    connection.receive(minimumIncompleteLength: 5, maximumLength: 2048) { data3, _, _, _ in
                                        if let data3 {
                                            self.capture.withLock { $0.tlsClientHello = Array(data3) }
                                        }
                                        self.yieldCurrentCaptureAndClose(connection)
                                    }
                                })
                            }
                        }
                    })
                }
            }

            func stop() {
                listener.cancel()
                capturedContinuation.finish()
            }
        }

        // 1. Verify exact SOCKS5 greeting -> ATYP=0x03 CONNECT -> TLS ClientHello with SNI
        let inspectServer = try await RawSocks5InspectingServer(mode: .captureHandshakeAndTLSClientHello)
        defer { inspectServer.stop() }

        let cfg = ProxyConfig(
            preset: .singBox,
            portMode: .mixed,
            host: "127.0.0.1",
            mixedPort: inspectServer.port,
            socksPort: inspectServer.port,
            httpPort: inspectServer.port,
            httpsPort: inspectServer.port
        )
        let targetURL = URL(string: "https://connectivitycheck.gstatic.com/generate_204")!
        let request = URLRequest(url: targetURL)

        // The mock server intentionally closes after capturing TLS ClientHello, so assert expected networkFailed error.
        await #expect {
            _ = try await Socks5hHTTPSClient.fetchBytesLimited(
                request: request,
                proxyConfig: cfg,
                allowedHosts: ["connectivitycheck.gstatic.com"],
                maxBytes: 4096,
                requestTimeout: 4.0
            )
        } throws: { error in
            if case HTTPClientError.networkFailed = error {
                return true
            }
            return false
        }

        let captured = try #require(await inspectServer.waitForCapture())
        #expect(captured.greeting == [0x05, 0x01, 0x00])

        let expectedConnect = try Socks5hHTTPSClient.encodeSocks5hConnectRequest(
            host: "connectivitycheck.gstatic.com",
            port: 443
        )
        #expect(captured.connectFrame == expectedConnect)
        // TLS record header: 0x16 (Handshake), 0x03 (TLS major version)
        try #require(captured.tlsClientHello.count > 40)
        #expect(captured.tlsClientHello[0] == 0x16)
        #expect(captured.tlsClientHello[1] == 0x03)
        // Verify SNI extension carries target hostname in ClientHello
        let helloData = Data(captured.tlsClientHello)
        #expect(helloData.range(of: Data("connectivitycheck.gstatic.com".utf8)) != nil)

        // 2. Verify SOCKS5 CONNECT refusal surfaces clear error
        let refuseServer = try await RawSocks5InspectingServer(mode: .refuseConnect)
        defer { refuseServer.stop() }
        let refuseCfg = ProxyConfig(
            preset: .singBox,
            portMode: .mixed,
            host: "127.0.0.1",
            mixedPort: refuseServer.port,
            socksPort: refuseServer.port,
            httpPort: refuseServer.port,
            httpsPort: refuseServer.port
        )
        await #expect {
            _ = try await Socks5hHTTPSClient.fetchBytesLimited(
                request: request,
                proxyConfig: refuseCfg,
                allowedHosts: ["connectivitycheck.gstatic.com"],
                maxBytes: 4096,
                requestTimeout: 4.0
            )
        } throws: { error in
            if case HTTPClientError.networkFailed(let detail) = error {
                return detail.contains("connection refused")
            }
            return false
        }

        // 3. Verify cooperative Task.cancel() aborts a stalled SOCKS5h tunnel promptly
        let stallServer = try await LoopbackNWListenerServer(behavior: .stallAfterGreeting)
        defer { stallServer.stop() }
        let stallCfg = ProxyConfig(
            preset: .singBox,
            portMode: .mixed,
            host: "127.0.0.1",
            mixedPort: stallServer.port,
            socksPort: stallServer.port,
            httpPort: stallServer.port,
            httpsPort: stallServer.port
        )
        let cancelTask = Task {
            try await Socks5hHTTPSClient.fetchBytesLimited(
                request: request,
                proxyConfig: stallCfg,
                allowedHosts: ["connectivitycheck.gstatic.com"],
                maxBytes: 4096,
                requestTimeout: 8.0
            )
        }
        await stallServer.waitForGreetingReceived()
        let cancelStart = ContinuousClock.now
        cancelTask.cancel()
        await #expect(throws: CancellationError.self) {
            _ = try await cancelTask.value
        }
        // Strictly below requestTimeout (8.0s) while absorbing CI scheduling jitter.
        #expect(cancelStart.duration(to: ContinuousClock.now) < .seconds(5))
    }
}
