import Darwin
import Foundation
import Testing
import HimalayaCore
import HimalayaInfra
@testable import HimalayaFeatures

@_silgen_name("flock")
private func posixFlock(_ fd: Int32, _ operation: Int32) -> Int32

@MainActor
private final class ReapTestActivityAsserter: SystemActivityAsserting {
    func updateActivity(mode: SystemActivityAssertionMode, reason: String) {}
}

// MARK: - Forwarding Spy Backend (Zero Edits to MockComputeBackendService)

private actor ReapingComputeBackendSpy: ComputeBackendService {
    enum ReapBehavior: Sendable {
        case reapClearsZombie(reapedPIDs: [Int])
        case fencedOut(owner: RemoteOwnerLease?)
        case noZombie
        case throwError(ComputeBackendError)
    }

    private let inner: MockComputeBackendService
    private let localDev: ColabDeviceIdentity
    private var zombieWedged: Bool = false
    private var queuedOpenErrors: [ComputeBackendError?] = []
    private var behavior: ReapBehavior
    private var currentOwnerEpoch: Int = 7
    private(set) var reapCallCount: Int = 0
    private(set) var lastReapExpectedEpoch: Int?
    private(set) var sshOpenCallCount: Int = 0
    private(set) var stopCallCount: Int = 0
    private(set) var retainBindingCallCount: Int = 0
    private(set) var closeLocalTunnelBeforeReapCount: Int = 0
    private var closedBeforeCurrentAttempt: Bool = false

    init(
        inner: MockComputeBackendService = MockComputeBackendService(simulatedDelayMs: 2),
        localDevice: ColabDeviceIdentity = ColabDeviceIdentity(deviceID: "dev-mac-local", deviceName: "Local Mac"),
        behavior: ReapBehavior = .reapClearsZombie(reapedPIDs: [127482])
    ) {
        self.inner = inner
        self.localDev = localDevice
        self.behavior = behavior
    }

    func setZombieWedged(_ wedged: Bool) { zombieWedged = wedged }
    func setQueuedOpenErrors(_ queue: [ComputeBackendError?]) { queuedOpenErrors = queue }
    func setBehavior(_ behavior: ReapBehavior) { self.behavior = behavior }
    func getReapCallCount() -> Int { reapCallCount }
    func getLastReapExpectedEpoch() -> Int? { lastReapExpectedEpoch }
    func getSSHOpenCallCount() -> Int { sshOpenCallCount }
    func getStopCallCount() -> Int { stopCallCount }
    func getRetainBindingCallCount() -> Int { retainBindingCallCount }
    func getCloseLocalTunnelBeforeReapCount() -> Int { closeLocalTunnelBeforeReapCount }

    nonisolated var isAppTerminating: Bool { inner.isAppTerminating }
    nonisolated func markAppTerminating() { inner.markAppTerminating() }
    nonisolated func localDeviceIdentity() -> ColabDeviceIdentity { localDev }

    func listAccounts() async throws -> [ComputeAccountSummary] { try await inner.listAccounts() }
    func adoptActiveKeyringAccount() async throws -> ComputeAccountSummary? { try await inner.adoptActiveKeyringAccount() }
    func beginAccountAuthorization(reauthorizingAccountID: String?) async throws -> ComputeOAuthBeginResult { try await inner.beginAccountAuthorization(reauthorizingAccountID: reauthorizingAccountID) }
    func completeAccountAuthorization(authorizationCode: String, reauthorizingAccountID: String?) async throws -> ComputeAccountSummary { try await inner.completeAccountAuthorization(authorizationCode: authorizationCode, reauthorizingAccountID: reauthorizingAccountID) }
    func cancelAccountAuthorization() async { await inner.cancelAccountAuthorization() }
    func switchActiveAccount(accountID: String) async throws { try await inner.switchActiveAccount(accountID: accountID) }
    func removeAccount(accountID: String) async throws { try await inner.removeAccount(accountID: accountID) }
    func fetchUsage(accountID: String) async throws -> ComputeUsageSnapshot { try await inner.fetchUsage(accountID: accountID) }
    func listServerSessions(accountID: String) async throws -> [ColabServerSession] { try await inner.listServerSessions(accountID: accountID) }
    func allocateSession(request: ComputeAllocationRequest) async throws -> ComputeAllocationResult { try await inner.allocateSession(request: request) }
    func adoptExternalSession(accountID: String, endpoint: String) async throws -> String { try await inner.adoptExternalSession(accountID: accountID, endpoint: endpoint) }
    func releaseAdoptedExternalBinding(accountID: String, endpoint: String) async { await inner.releaseAdoptedExternalBinding(accountID: accountID, endpoint: endpoint) }
    func retainLocalSessionBinding(accountID: String, sessionName: String, endpoint: String) async {
        // Verify we were NOT called from an already-cancelled task (Carbon P1-2).
        if !Task.isCancelled {
            retainBindingCallCount += 1
        }
        await inner.retainLocalSessionBinding(accountID: accountID, sessionName: sessionName, endpoint: endpoint)
    }
    func stopAndVerifySession(accountID: String, endpoint: String, sessionName: String?, saveToDrive: Bool) async throws -> ComputeStopVerificationResult {
        stopCallCount += 1
        return try await inner.stopAndVerifySession(accountID: accountID, endpoint: endpoint, sessionName: sessionName, saveToDrive: saveToDrive)
    }
    func requestDriveMount(accountID: String, sessionName: String) async throws -> ComputeDriveMountChallenge { try await inner.requestDriveMount(accountID: accountID, sessionName: sessionName) }
    func confirmDriveMountAndVerify(accountID: String, sessionName: String) async throws -> ComputeDriveMountResult { try await inner.confirmDriveMountAndVerify(accountID: accountID, sessionName: sessionName) }
    func cancelPendingDriveMount(accountID: String, sessionName: String) async { await inner.cancelPendingDriveMount(accountID: accountID, sessionName: sessionName) }
    @discardableResult
    func bootstrapWorkload(accountID: String, sessionName: String, config: ComputeDraftConfig, maxRunMinutesOverride: Int?, preserveWatchdogDeadline: Bool, onProgress: @Sendable (ComputeWorkloadProgress) -> Void) async throws -> RemoteWorkloadSnapshot? {
        try await inner.bootstrapWorkload(accountID: accountID, sessionName: sessionName, config: config, maxRunMinutesOverride: maxRunMinutesOverride, preserveWatchdogDeadline: preserveWatchdogDeadline, onProgress: onProgress)
    }
    func extendWatchdogDeadline(accountID: String, sessionName: String, additionalSeconds: Int) async throws { try await inner.extendWatchdogDeadline(accountID: accountID, sessionName: sessionName, additionalSeconds: additionalSeconds) }
    func sendKernelHeartbeat(accountID: String, sessionName: String, endpoint: String) async throws -> ComputeKernelHeartbeatResult { try await inner.sendKernelHeartbeat(accountID: accountID, sessionName: sessionName, endpoint: endpoint) }
    func claimOrInspectRemoteShuttle(
        accountID: String,
        sessionName: String,
        mode: ColabShuttleClaimMode,
        device: ColabDeviceIdentity,
        expectedEpoch: Int?,
        handoffGraceSeconds: Int?
    ) async throws -> RemoteShuttleTruthSnapshot {
        let now = Date().timeIntervalSince1970
        let owner = RemoteOwnerLease(
            ownerDeviceID: localDev.deviceID,
            ownerDeviceName: localDev.deviceName,
            leaseEpoch: currentOwnerEpoch,
            state: .active,
            updatedAtEpoch: now,
            serverNowEpoch: now
        )
        return RemoteShuttleTruthSnapshot(owner: owner, claimed: mode == .claimActive, fencedOut: false)
    }
    func syncRemoteArtifacts(request: ComputeArtifactSyncRequest) async throws -> ComputeArtifactSyncResult { try await inner.syncRemoteArtifacts(request: request) }

    func openLocalTunnel(accountID: String, sessionName: String?, endpoint: String, localPort: Int, remotePort: Int) async throws -> ComputeTunnelHandle {
        sshOpenCallCount += 1
        closedBeforeCurrentAttempt = false
        if !queuedOpenErrors.isEmpty {
            if let err = queuedOpenErrors.removeFirst() {
                throw err
            }
            return try await inner.openLocalTunnel(accountID: accountID, sessionName: sessionName, endpoint: endpoint, localPort: localPort, remotePort: remotePort)
        }
        if zombieWedged {
            throw ComputeBackendError.sshConcurrencyLimit429
        }
        return try await inner.openLocalTunnel(accountID: accountID, sessionName: sessionName, endpoint: endpoint, localPort: localPort, remotePort: remotePort)
    }

    func reapStaleRemoteSSHSessions(
        accountID: String,
        sessionName: String,
        endpoint: String,
        device: ColabDeviceIdentity,
        expectedEpoch: Int?
    ) async throws -> RemoteSSHReapResult {
        reapCallCount += 1
        lastReapExpectedEpoch = expectedEpoch
        if closedBeforeCurrentAttempt { closeLocalTunnelBeforeReapCount += 1 }
        switch behavior {
        case .reapClearsZombie(let pids):
            zombieWedged = false
            return RemoteSSHReapResult(outcome: .reaped, reapedPIDs: pids, listenerAlive: true)
        case .fencedOut(let owner):
            return RemoteSSHReapResult(outcome: .fencedOut, reapedPIDs: [], listenerAlive: true, remoteOwner: owner)
        case .noZombie:
            return RemoteSSHReapResult(outcome: .noZombieFound, reapedPIDs: [], listenerAlive: true)
        case .throwError(let err):
            throw err
        }
    }

    func closeLocalTunnel(endpoint: String) async {
        closedBeforeCurrentAttempt = true
        await inner.closeLocalTunnel(endpoint: endpoint)
    }
    func isLocalTunnelAlive(endpoint: String) async -> Bool { await inner.isLocalTunnelAlive(endpoint: endpoint) }
    func openCloudflareExposure(accountID: String, sessionName: String, remotePort: Int, exposureMinutes: Int) async throws -> ComputePublicExposureHandle {
        try await inner.openCloudflareExposure(accountID: accountID, sessionName: sessionName, remotePort: remotePort, exposureMinutes: exposureMinutes)
    }
    func closeCloudflareExposure(accountID: String, sessionName: String) async { await inner.closeCloudflareExposure(accountID: accountID, sessionName: sessionName) }
    func shutdownLocalSubprocessesOnly() async { await inner.shutdownLocalSubprocessesOnly() }
    func loadSecretMetadata() async throws -> [ComputeSecretMetadata] { try await inner.loadSecretMetadata() }
    func saveSecret(kind: ComputeSecretKind, value: String) async throws -> ComputeSecretMetadata { try await inner.saveSecret(kind: kind, value: value) }
    func removeSecret(kind: ComputeSecretKind) async throws { try await inner.removeSecret(kind: kind) }
    func ensureEd25519SSHKey(regenerate: Bool) async throws -> ComputeSSHKeyStatus { try await inner.ensureEd25519SSHKey(regenerate: regenerate) }
    func fetchHFModelMetadata(repoID: String) async throws -> ComputeHFModelMetadata { try await inner.fetchHFModelMetadata(repoID: repoID) }
    func searchHFModels(query: String, limit: Int) async throws -> [ComputeHFModelSearchItem] { try await inner.searchHFModels(query: query, limit: limit) }
    func inspectToolchain(requiresPySocks: Bool) async throws -> ComputeToolchainReport { try await inner.inspectToolchain(requiresPySocks: requiresPySocks) }
    func inspectToolchain(requiresPySocks: Bool, forceRefresh: Bool) async throws -> ComputeToolchainReport { try await inner.inspectToolchain(requiresPySocks: requiresPySocks, forceRefresh: forceRefresh) }
    func runCheckItem(_ item: ComputeCheckItemID, accountID: String?, requiresPySocks: Bool) async -> ComputeCheckStatus { await inner.runCheckItem(item, accountID: accountID, requiresPySocks: requiresPySocks) }
    func invalidateToolchainCache() async { await inner.invalidateToolchainCache() }
    func currentCustomColabPath() async -> String? { await inner.currentCustomColabPath() }
    func updateCustomColabPath(_ path: String?) async { await inner.updateCustomColabPath(path) }
    func purgeAllAccountsAndKeychain() async throws { try await inner.purgeAllAccountsAndKeychain() }
    func prepareToolchainMutation() async { await inner.prepareToolchainMutation() }
}

// MARK: - Helpers (Pipe-Safe & Bounded Cleanup)

private func writeSyntheticProcEntry(
    procRoot: URL,
    pid: Int32,
    comm: String,
    ppid: Int32,
    state: String = "S",
    starttime: Int = 100,
    cmdlineTokens: [String]
) throws {
    let dir = procRoot.appendingPathComponent(String(pid), isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let stat = "\(pid) (\(comm)) \(state) \(ppid) \(pid) \(pid) 0 -1 0 0 0 0 0 0 0 0 20 0 1 0 \(starttime)\n"
    let tmpStat = dir.appendingPathComponent("stat.tmp")
    try Data(stat.utf8).write(to: tmpStat)
    _ = Darwin.rename(tmpStat.path, dir.appendingPathComponent("stat").path)
    let cmdData = Data((cmdlineTokens.joined(separator: "\0") + "\0").utf8)
    let tmpCmd = dir.appendingPathComponent("cmdline.tmp")
    try cmdData.write(to: tmpCmd)
    _ = Darwin.rename(tmpCmd.path, dir.appendingPathComponent("cmdline").path)
}

private func spawnSleepProcess() throws -> Process {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/sleep")
    p.arguments = ["45"]
    p.standardOutput = Pipe()
    p.standardError = Pipe()
    try p.run()
    return p
}

private func spawnSignalingIgnoreSigtermProcess() throws -> (process: Process, stdoutHandle: FileHandle) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
    p.arguments = [
        "-c",
        "import os, signal, time\ndef _h(_s, _f):\n    try:\n        os.write(1, b'GOT_SIGTERM\\n')\n    except OSError:\n        pass\nsignal.signal(signal.SIGTERM, _h)\nos.write(1, b'READY\\n')\nend = time.monotonic() + 45\nwhile time.monotonic() < end: time.sleep(0.05)"
    ]
    let outPipe = Pipe()
    p.standardOutput = outPipe
    p.standardError = Pipe()
    try p.run()
    let handle = outPipe.fileHandleForReading
    var buf = Data()
    while !buf.contains(0x0A) {
        let chunk = handle.availableData
        if chunk.isEmpty { break }
        buf.append(chunk)
    }
    return (p, handle)
}

@discardableResult
private func waitForToken(_ token: String, on handle: FileHandle) -> Bool {
    let target = Data(token.utf8)
    var buf = Data()
    while buf.range(of: target) == nil {
        let chunk = handle.availableData
        if chunk.isEmpty { return false }
        buf.append(chunk)
    }
    return true
}

/// Runs blocking POSIX/subprocess I/O on a GCD worker thread so Swift's cooperative pool (3 threads on 3-vCPU CI) is never starved.
private func runBlocking<T: Sendable>(
    _ work: @escaping @Sendable () throws -> T
) async throws -> T {
    try await withCheckedThrowingContinuation { continuation in
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                continuation.resume(returning: try work())
            } catch {
                continuation.resume(throwing: error)
            }
        }
    }
}

private func spawnIgnoreSigtermProcess() throws -> Process {
    try spawnSignalingIgnoreSigtermProcess().process
}

private func cleanupProcesses(_ procs: [Process]) {
    for p in procs where p.isRunning {
        Darwin.kill(p.processIdentifier, SIGKILL)
        p.waitUntilExit()
    }
}

private func runPythonReapScript(script: String, stateDir: URL, procRoot: URL) throws -> (exitCode: Int32, stdout: String, stderr: String) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
    p.arguments = ["-c", script]
    var env = ProcessInfo.processInfo.environment
    env["HIMALAYA_STATE_DIR"] = stateDir.path
    env["HIMALAYA_PROC_ROOT"] = procRoot.path
    p.environment = env
    let outPipe = Pipe()
    let errPipe = Pipe()
    p.standardOutput = outPipe
    p.standardError = errPipe
    try p.run()
    // Drain pipes BEFORE waitUntilExit() to prevent pipe-buffer deadlock.
    let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
    let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    let stdout = String(data: outData, encoding: .utf8) ?? ""
    let stderr = String(data: errData, encoding: .utf8) ?? ""
    return (p.terminationStatus, stdout, stderr)
}

@Suite("SSH 429 Zombie Auto-Reap & Balance Floor Guards")
struct ColabSSHReapAndGuardsTests {

    @Test("Remote Python reap handles OpenSSH listeners, privsep, -D -R re-exec, sshd-session, reparented orphans, SIGKILL fallback, and spares non-sshd workloads")
    func remotePythonReapTargetsOnlyVerifiedSessionChildren() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("himalaya-ssh-reap-\(UUID().uuidString)", isDirectory: true)
        let stateDir = root.appendingPathComponent("state", isDirectory: true)
        let procRoot = root.appendingPathComponent("proc", isDirectory: true)
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: procRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let listenerMain = try spawnSleepProcess()
        let listenerBundled = try spawnSleepProcess()
        let listenerAttachedOpt = try spawnSleepProcess()
        let zombieDirect = try spawnSleepProcess()
        let zombieGrandchild = try spawnSleepProcess()
        let zombieReExec = try spawnSleepProcess()
        let zombieSession98 = try spawnSleepProcess()
        let zombieReparented = try spawnSleepProcess()
        let zombieStubborn = try spawnIgnoreSigtermProcess()
        let nonSSHDChild = try spawnSleepProcess()
        let workloadProc = try spawnSleepProcess()

        let allProcs = [
            listenerMain, listenerBundled, listenerAttachedOpt, zombieDirect, zombieGrandchild, zombieReExec,
            zombieSession98, zombieReparented, zombieStubborn, nonSSHDChild, workloadProc
        ]
        defer { cleanupProcesses(allProcs) }

        let expectedTargets = [zombieDirect, zombieGrandchild, zombieReExec, zombieSession98, zombieReparented, zombieStubborn]
        // Off-pool GCD reapers ensure killed children clear Darwin's process table immediately without starving Swift's cooperative pool on 3-vCPU runners.
        for target in expectedTargets {
            DispatchQueue.global(qos: .userInitiated).async { target.waitUntilExit() }
        }

        try writeSyntheticProcEntry(procRoot: procRoot, pid: listenerMain.processIdentifier, comm: "sshd", ppid: 1, starttime: 10, cmdlineTokens: ["sshd:", "/usr/sbin/sshd", "-D", "-e", "[listener]", "0", "of", "1-1", "startups"])
        try writeSyntheticProcEntry(procRoot: procRoot, pid: listenerBundled.processIdentifier, comm: "sshd", ppid: 1, starttime: 11, cmdlineTokens: ["sshd", "-De"])
        try writeSyntheticProcEntry(procRoot: procRoot, pid: listenerAttachedOpt.processIdentifier, comm: "sshd", ppid: 1, starttime: 12, cmdlineTokens: ["sshd:", "/usr/sbin/sshd", "-D", "-oPermitRootLogin=yes", "-oLogLevel=DEBUG", "[listener]"])
        try writeSyntheticProcEntry(procRoot: procRoot, pid: zombieDirect.processIdentifier, comm: "sshd", ppid: listenerMain.processIdentifier, starttime: 20, cmdlineTokens: ["sshd: root"])
        try writeSyntheticProcEntry(procRoot: procRoot, pid: zombieGrandchild.processIdentifier, comm: "sshd (priv)", ppid: zombieDirect.processIdentifier, starttime: 21, cmdlineTokens: ["sshd: root [priv]"])
        try writeSyntheticProcEntry(procRoot: procRoot, pid: zombieReExec.processIdentifier, comm: "sshd", ppid: listenerMain.processIdentifier, starttime: 22, cmdlineTokens: ["/usr/sbin/sshd", "-D", "-e", "-R"])
        try writeSyntheticProcEntry(procRoot: procRoot, pid: zombieSession98.processIdentifier, comm: "sshd-session", ppid: 1, starttime: 23, cmdlineTokens: ["sshd-session: root [net]"])
        try writeSyntheticProcEntry(procRoot: procRoot, pid: zombieReparented.processIdentifier, comm: "sshd", ppid: 1, starttime: 24, cmdlineTokens: ["sshd: root@notty"])
        try writeSyntheticProcEntry(procRoot: procRoot, pid: zombieStubborn.processIdentifier, comm: "sshd", ppid: listenerMain.processIdentifier, starttime: 25, cmdlineTokens: ["sshd: root"])
        try writeSyntheticProcEntry(procRoot: procRoot, pid: nonSSHDChild.processIdentifier, comm: "bash", ppid: listenerMain.processIdentifier, starttime: 30, cmdlineTokens: ["/bin/bash", "-l"])
        try writeSyntheticProcEntry(procRoot: procRoot, pid: workloadProc.processIdentifier, comm: "llama-server", ppid: 1, starttime: 31, cmdlineTokens: ["/content/llama-bin/llama-server", "--port", "8000"])

        let localDevice = ColabDeviceIdentity(deviceID: "dev-mac-alpha", deviceName: "Alpha Mac")
        let ownerJSON: [String: Any] = [
            "owner_device_id": localDevice.deviceID,
            "owner_device_name": localDevice.deviceName,
            "lease_epoch": 3,
            "state": "active",
            "updated_at_epoch": 1_700_000_000.0
        ]
        try JSONSerialization.data(withJSONObject: ownerJSON).write(to: stateDir.appendingPathComponent("owner.json"))

        let script = ColabPythonBridgeScripts.remoteReapStaleSSHSessionsScript(
            device: localDevice,
            expectedEpoch: 3,
            graceSeconds: 0.25
        )
        let run = try await runBlocking {
            try runPythonReapScript(script: script, stateDir: stateDir, procRoot: procRoot)
        }

        #expect(run.exitCode == 0, "stderr: \(run.stderr)")
        let parsed = try #require(RemoteSSHReapResult.parse(stdout: run.stdout), "Unparsed stdout: \(run.stdout)")
        let expectedPIDs = expectedTargets.map { Int($0.processIdentifier) }.sorted()
        #expect(parsed.outcome == .reaped)
        #expect(parsed.reapedPIDs == expectedPIDs)
        #expect(parsed.listenerAlive == true)

        for target in expectedTargets {
            #expect(!target.isRunning, "Target SSH session PID \(target.processIdentifier) MUST be terminated")
        }
        for survivor in [listenerMain, listenerBundled, listenerAttachedOpt, nonSSHDChild, workloadProc] {
            #expect(survivor.isRunning && Darwin.kill(survivor.processIdentifier, 0) == 0, "Protected PID \(survivor.processIdentifier) MUST survive")
        }
    }

    @Test("Remote Python reap fails closed across entire owner-fence matrix (peer owner, same-device epoch mismatch, corrupt JSON, parked/offline state, empty deviceID, vanished owner with expectedEpoch)")
    func remotePythonReapOwnerFenceFailClosedMatrix() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("himalaya-ssh-reap-matrix-\(UUID().uuidString)", isDirectory: true)
        let stateDir = root.appendingPathComponent("state", isDirectory: true)
        let procRoot = root.appendingPathComponent("proc", isDirectory: true)
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: procRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let listenerProc = try spawnSleepProcess()
        let activeChildProc = try spawnSleepProcess()
        defer { cleanupProcesses([listenerProc, activeChildProc]) }

        try writeSyntheticProcEntry(procRoot: procRoot, pid: listenerProc.processIdentifier, comm: "sshd", ppid: 1, starttime: 10, cmdlineTokens: ["sshd:", "/usr/sbin/sshd", "-D", "[listener]"])
        try writeSyntheticProcEntry(procRoot: procRoot, pid: activeChildProc.processIdentifier, comm: "sshd", ppid: listenerProc.processIdentifier, starttime: 20, cmdlineTokens: ["sshd: root"])

        let ownerFile = stateDir.appendingPathComponent("owner.json")
        let macA = ColabDeviceIdentity(deviceID: "dev-mac-alpha", deviceName: "Alpha Mac")

        func assertFenced(_ script: String, label: String, expectOwnerID: String? = nil) throws {
            let run = try runPythonReapScript(script: script, stateDir: stateDir, procRoot: procRoot)
            #expect(run.exitCode == 0, "\(label) stderr: \(run.stderr)")
            let parsed = try #require(RemoteSSHReapResult.parse(stdout: run.stdout), "\(label) unparsed: \(run.stdout)")
            #expect(parsed.outcome == .fencedOut, "\(label) expected fenced_out, got \(parsed.outcome)")
            #expect(parsed.reapedPIDs.isEmpty, "\(label) must reap zero PIDs")
            #expect(parsed.listenerAlive == true)
            if let expectOwnerID {
                #expect(parsed.remoteOwner?.ownerDeviceID == expectOwnerID, "\(label) remoteOwner mismatch")
            }
            #expect(activeChildProc.isRunning && Darwin.kill(activeChildProc.processIdentifier, 0) == 0, "\(label) MUST NOT kill sshd child")
            #expect(listenerProc.isRunning && Darwin.kill(listenerProc.processIdentifier, 0) == 0, "\(label) MUST NOT kill sshd listener")
        }

        // (a) Different peer device owns active lease
        try JSONSerialization.data(withJSONObject: [
            "owner_device_id": "dev-mac-beta", "owner_device_name": "Beta Studio",
            "lease_epoch": 5, "state": "active", "updated_at_epoch": 1_700_000_000.0
        ]).write(to: ownerFile)
        try assertFenced(ColabPythonBridgeScripts.remoteReapStaleSSHSessionsScript(device: macA, expectedEpoch: 5, graceSeconds: 0.25), label: "peer_owner", expectOwnerID: "dev-mac-beta")

        // (b) SAME device ID, mismatched expectedEpoch (no short-circuit!)
        try JSONSerialization.data(withJSONObject: [
            "owner_device_id": macA.deviceID, "owner_device_name": macA.deviceName,
            "lease_epoch": 8, "state": "active", "updated_at_epoch": 1_700_000_000.0
        ]).write(to: ownerFile)
        try assertFenced(ColabPythonBridgeScripts.remoteReapStaleSSHSessionsScript(device: macA, expectedEpoch: 7, graceSeconds: 0.25), label: "same_device_epoch_mismatch", expectOwnerID: macA.deviceID)

        // (c) Corrupt/truncated owner.json -> fail closed
        try Data("{truncated-json".utf8).write(to: ownerFile)
        try assertFenced(ColabPythonBridgeScripts.remoteReapStaleSSHSessionsScript(device: macA, expectedEpoch: nil, graceSeconds: 0.25), label: "corrupt_owner_json")

        // (d) Non-active states (parked_keepalive / detached_offline) even with matching device & epoch -> fail closed
        for nonActiveState in ["parked_keepalive", "detached_offline"] {
            try JSONSerialization.data(withJSONObject: [
                "owner_device_id": macA.deviceID, "owner_device_name": macA.deviceName,
                "lease_epoch": 8, "state": nonActiveState, "updated_at_epoch": 1_700_000_000.0
            ]).write(to: ownerFile)
            try assertFenced(ColabPythonBridgeScripts.remoteReapStaleSSHSessionsScript(device: macA, expectedEpoch: 8, graceSeconds: 0.25), label: "state_\(nonActiveState)")
        }

        // (e) Absent owner.json with empty local_device_id -> fail closed
        try FileManager.default.removeItem(at: ownerFile)
        try assertFenced(ColabPythonBridgeScripts.remoteReapStaleSSHSessionsScript(device: ColabDeviceIdentity(deviceID: "", deviceName: "Unknown"), expectedEpoch: nil, graceSeconds: 0.25), label: "empty_device_id_absent_owner")

        // (f) Absent owner.json when expectedEpoch > 0 -> fail closed
        try assertFenced(ColabPythonBridgeScripts.remoteReapStaleSSHSessionsScript(device: macA, expectedEpoch: 3, graceSeconds: 0.25), label: "vanished_owner_with_expected_epoch")
    }

    @Test("Remote Python reap serializes on owner.lock against concurrent claimActive (zero TOCTOU kill)")
    func remotePythonReapSerializesOnOwnerLock() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("himalaya-ssh-reap-lock-\(UUID().uuidString)", isDirectory: true)
        let stateDir = root.appendingPathComponent("state", isDirectory: true)
        let procRoot = root.appendingPathComponent("proc", isDirectory: true)
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: procRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let listenerProc = try spawnSleepProcess()
        let activeChildProc = try spawnSleepProcess()
        defer { cleanupProcesses([listenerProc, activeChildProc]) }

        try writeSyntheticProcEntry(procRoot: procRoot, pid: listenerProc.processIdentifier, comm: "sshd", ppid: 1, starttime: 10, cmdlineTokens: ["sshd:", "/usr/sbin/sshd", "-D", "[listener]"])
        try writeSyntheticProcEntry(procRoot: procRoot, pid: activeChildProc.processIdentifier, comm: "sshd", ppid: listenerProc.processIdentifier, starttime: 20, cmdlineTokens: ["sshd: root"])

        let ownerFile = stateDir.appendingPathComponent("owner.json")
        let lockFile = stateDir.appendingPathComponent("owner.lock")
        let macA = ColabDeviceIdentity(deviceID: "dev-mac-alpha", deviceName: "Alpha Mac")
        try JSONSerialization.data(withJSONObject: [
            "owner_device_id": macA.deviceID, "owner_device_name": macA.deviceName,
            "lease_epoch": 3, "state": "active", "updated_at_epoch": 1_700_000_000.0
        ]).write(to: ownerFile)

        // Hold owner.lock exclusively (simulating Mac B's in-flight claimActive)
        let lockFD = Darwin.open(lockFile.path, O_CREAT | O_RDWR, 0o600)
        #expect(lockFD >= 0)
        #expect(posixFlock(lockFD, LOCK_EX) == 0)
        defer {
            _ = posixFlock(lockFD, LOCK_UN)
            Darwin.close(lockFD)
        }

        let script = ColabPythonBridgeScripts.remoteReapStaleSSHSessionsScript(device: macA, expectedEpoch: 3, graceSeconds: 0.25)
        let reapTask = Task {
            try await runBlocking {
                try runPythonReapScript(script: script, stateDir: stateDir, procRoot: procRoot)
            }
        }

        try await Task.sleep(for: .milliseconds(300))
        // While Mac B holds lock, reap MUST still be waiting and activeChildProc MUST be untouched.
        #expect(activeChildProc.isRunning && Darwin.kill(activeChildProc.processIdentifier, 0) == 0)

        // Mac B commits takeover to owner.json and releases lock
        try JSONSerialization.data(withJSONObject: [
            "owner_device_id": "dev-mac-beta", "owner_device_name": "Beta Mac",
            "lease_epoch": 4, "state": "active", "updated_at_epoch": 1_700_000_001.0
        ]).write(to: ownerFile, options: .atomic)
        _ = posixFlock(lockFD, LOCK_UN)

        let run = try await reapTask.value
        #expect(run.exitCode == 0, "stderr: \(run.stderr)")
        let parsed = try #require(RemoteSSHReapResult.parse(stdout: run.stdout))
        #expect(parsed.outcome == .fencedOut)
        #expect(parsed.remoteOwner?.ownerDeviceID == "dev-mac-beta")
        #expect(activeChildProc.isRunning && Darwin.kill(activeChildProc.processIdentifier, 0) == 0)
    }

    @Test("Remote Python reap aborts SIGKILL when target PID starttime changes during grace window (PID reuse guard)")
    func remotePythonReapRefusesPIDReuseKill() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("himalaya-ssh-reap-pidreuse-\(UUID().uuidString)", isDirectory: true)
        let stateDir = root.appendingPathComponent("state", isDirectory: true)
        let procRoot = root.appendingPathComponent("proc", isDirectory: true)
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: procRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let listenerProc = try spawnSleepProcess()
        // Synchronizes deterministically on GOT_SIGTERM before rewriting stat to simulate PID reuse inside grace window.
        let (recycledProc, recycledStdout) = try spawnSignalingIgnoreSigtermProcess()
        defer { cleanupProcesses([listenerProc, recycledProc]) }

        try writeSyntheticProcEntry(procRoot: procRoot, pid: listenerProc.processIdentifier, comm: "sshd", ppid: 1, starttime: 10, cmdlineTokens: ["sshd:", "/usr/sbin/sshd", "-D", "[listener]"])
        try writeSyntheticProcEntry(procRoot: procRoot, pid: recycledProc.processIdentifier, comm: "sshd", ppid: listenerProc.processIdentifier, starttime: 100, cmdlineTokens: ["sshd: root"])

        let macA = ColabDeviceIdentity(deviceID: "dev-mac-alpha", deviceName: "Alpha Mac")
        try JSONSerialization.data(withJSONObject: [
            "owner_device_id": macA.deviceID, "owner_device_name": macA.deviceName,
            "lease_epoch": 3, "state": "active", "updated_at_epoch": 1_700_000_000.0
        ]).write(to: stateDir.appendingPathComponent("owner.json"))

        let script = ColabPythonBridgeScripts.remoteReapStaleSSHSessionsScript(device: macA, expectedEpoch: 3, graceSeconds: 4.5)
        let reapTask = Task {
            try await runBlocking {
                try runPythonReapScript(script: script, stateDir: stateDir, procRoot: procRoot)
            }
        }

        // Deterministic handshake: wait until SIGTERM actually arrived, then immediately rewrite PID's starttime to 999
        // synchronously on the same worker thread (eliminating cooperative-pool rescheduling latency on 3-vCPU runners)
        // to simulate target exit + kernel PID reuse to llama-server before SIGKILL fires.
        let recycledPID = recycledProc.processIdentifier
        let gotSigterm = try await runBlocking {
            let received = waitForToken("GOT_SIGTERM\n", on: recycledStdout)
            if received {
                try writeSyntheticProcEntry(
                    procRoot: procRoot,
                    pid: recycledPID,
                    comm: "llama-server",
                    ppid: 1,
                    starttime: 999,
                    cmdlineTokens: ["/content/llama-bin/llama-server", "--port", "8000"]
                )
            }
            return received
        }
        #expect(gotSigterm, "Recycled target process must report GOT_SIGTERM before PID reuse rewrite")

        let run = try await reapTask.value
        #expect(run.exitCode == 0, "stderr: \(run.stderr)")
        let parsed = try #require(RemoteSSHReapResult.parse(stdout: run.stdout))
        #expect(parsed.outcome == .reaped)
        #expect(recycledProc.isRunning && Darwin.kill(recycledProc.processIdentifier, 0) == 0, "Recycled PID with changed starttime MUST NOT receive SIGKILL")
    }

    @Test("ComputeViewModel auto-reaps wedged SSH 429 forwarding expectedEpoch, respects cooldown, preserves armed reap on double forceReconnect, and resets 429 count on non-429 errors")
    @MainActor
    func viewModelAutoReapsWedgedSSH429AndEnforcesGuards() async throws {
        let spy = ReapingComputeBackendSpy(behavior: .reapClearsZombie(reapedPIDs: [127482]))
        let agentMgr = MockCodingAgentBindingManager(installedAgents: [.pi: "/usr/local/bin/pi"])
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("himalaya-vm-reap-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let paths = AppSupportPaths(rootURL: dir)
        let proxyHub = ProxyHubViewModel(
            paths: paths, enableIO: false,
            overrideHealth: ProxyHealthReport(isHealthy: true, latencyMs: 10, socksReachable: true, httpReachable: true, httpsReachable: true),
            autoStartTasks: false
        )
        let vm = ComputeViewModel(
            proxyHub: proxyHub, backend: spy, codingAgentManager: agentMgr, paths: paths,
            logCenter: AppLogCenter(paths: paths, capacity: 64, enableDiskPersistence: false),
            enableIO: false, l10nProvider: { L10n(.zhHans) }, activityController: ReapTestActivityAsserter()
        )
        vm.fastReconnectDelayOverride = .milliseconds(5)
        vm.backgroundReconnectDelayOverride = .milliseconds(30)
        vm.ssh429ReapCooldownSeconds = 30.0

        await vm.bootstrapIfNeeded()
        vm.selectRecipe(.llm)
        vm.setMountDrive(false)
        vm.setCloudflareEnabled(true)
        vm.requestStartRun()

        var reachedReady = false
        for _ in 0..<500 {
            if case .ready = vm.pipelineMachine.state, vm.tunnelMachine.isSSHConnected, vm.tunnelMachine.isCloudflareActive {
                reachedReady = true; break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(reachedReady)

        // 1. Non-consecutive 429 separated by .proxyOffline MUST NOT trigger reap
        await spy.setQueuedOpenErrors([.sshConcurrencyLimit429, .proxyOffline, .sshConcurrencyLimit429, nil])
        vm.forceReconnectNow()
        var recoveredNoReap = false
        for _ in 0..<500 {
            if case .ready = vm.pipelineMachine.state, vm.tunnelMachine.isSSHConnected, await spy.getSSHOpenCallCount() >= 5 {
                recoveredNoReap = true; break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(recoveredNoReap)
        #expect(await spy.getReapCallCount() == 0, "Non-consecutive 429s separated by non-429 error MUST NOT trigger reap")

        // 2. Consecutive 429s trigger auto-reap with local tunnel closed first and recover in-place
        await spy.setZombieWedged(true)
        vm.forceReconnectNow()
        var recovered = false
        for _ in 0..<500 {
            if case .ready = vm.pipelineMachine.state, vm.tunnelMachine.isSSHConnected, await spy.getReapCallCount() == 1 {
                recovered = true; break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(recovered, "Expected SSH tunnel to auto-heal after consecutive 429s")
        #expect(await spy.getLastReapExpectedEpoch() == 7, "ViewModel MUST forward localOwnedLeaseEpoch to remote reap fence")
        #expect(await spy.getCloseLocalTunnelBeforeReapCount() == 1)
        #expect(vm.diagnosticTimeline.contains(where: { $0.stage == "ssh_zombie_reaped" }))

        // 3. Cooldown enforcement: a fresh 429 wave within 30s (starting from consecutiveSSH429Count == 0, so cooldown stays intact)
        // MUST NOT spam reap again within ssh429ReapCooldownSeconds.
        let opensBeforeCooldownWave = await spy.getSSHOpenCallCount()
        await spy.setQueuedOpenErrors([.sshConcurrencyLimit429, .sshConcurrencyLimit429, nil])
        vm.forceReconnectNow()
        var recoveredCooldown = false
        for _ in 0..<500 {
            if case .ready = vm.pipelineMachine.state, vm.tunnelMachine.isSSHConnected, await spy.getSSHOpenCallCount() >= opensBeforeCooldownWave + 3 {
                recoveredCooldown = true; break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(recoveredCooldown)
        #expect(await spy.getReapCallCount() == 1, "Cooldown MUST prevent repeat reap within 30s")

        // 4. Double-click forceReconnectNow() while 429 is active MUST keep pending reap armed (Carbon P1-4)
        // Use a wide reconnect backoff window (500ms) so the automatic retry stays parked until our explicit double-click cancels it.
        vm.fastReconnectDelayOverride = .milliseconds(500)
        await spy.setZombieWedged(true)
        let failedBeforeStep4 = vm.diagnosticTimeline.filter({ $0.stage == "ssh_attempt_failed" }).count
        vm.forceReconnectNow()
        var sawFirst429 = false
        for _ in 0..<500 {
            if vm.diagnosticTimeline.filter({ $0.stage == "ssh_attempt_failed" }).count >= failedBeforeStep4 + 1 {
                sawFirst429 = true; break
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(sawFirst429)
        // Rapid double click: 1st arms reap + clears cooldown; 2nd MUST NOT wipe needsRemoteSSHReapBeforeNextOpen
        let opensBeforeDoubleForce = await spy.getSSHOpenCallCount()
        vm.fastReconnectDelayOverride = .milliseconds(5)
        vm.forceReconnectNow()
        vm.forceReconnectNow()
        var recoveredAfterDoubleForce = false
        for _ in 0..<500 {
            if case .ready = vm.pipelineMachine.state, vm.tunnelMachine.isSSHConnected, await spy.getReapCallCount() == 2 {
                recoveredAfterDoubleForce = true; break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(recoveredAfterDoubleForce, "Double forceReconnectNow() after 429 MUST keep reap armed and recover")
        #expect(await spy.getSSHOpenCallCount() == opensBeforeDoubleForce + 1, "Reap MUST run immediately on the first attempt after double forceReconnectNow()")
        #expect(await spy.getStopCallCount() == 0)
        await vm.shutdownLocalSubprocessesOnAppTerminate()
    }

    @Test("ComputeViewModel yields to .handedOff on BOTH fencedOut(owner) and fencedOut(nil) while preserving GPU and retaining local session binding")
    @MainActor
    func viewModelYieldsCleanlyOnFencedOutWithAndWithoutOwner() async throws {
        let peerOwner = RemoteOwnerLease(
            ownerDeviceID: "dev-mac-peer", ownerDeviceName: "Peer Mac Studio",
            leaseEpoch: 9, state: .active, updatedAtEpoch: 1_700_000_000, serverNowEpoch: 1_700_000_005
        )
        for (label, ownerOpt, expectedLabel) in [("named_peer", peerOwner as RemoteOwnerLease?, "Peer Mac Studio"), ("nil_owner_fail_closed", nil, "")] {
            let spy = ReapingComputeBackendSpy(behavior: .fencedOut(owner: ownerOpt))
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("himalaya-vm-fence-\(label)-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }

            let paths = AppSupportPaths(rootURL: dir)
            let proxyHub = ProxyHubViewModel(
                paths: paths, enableIO: false,
                overrideHealth: ProxyHealthReport(isHealthy: true, latencyMs: 10, socksReachable: true, httpReachable: true, httpsReachable: true),
                autoStartTasks: false
            )
            let vm = ComputeViewModel(
                proxyHub: proxyHub, backend: spy, paths: paths,
                logCenter: AppLogCenter(paths: paths, capacity: 64, enableDiskPersistence: false),
                enableIO: false, l10nProvider: { L10n(.zhHans) }, activityController: ReapTestActivityAsserter()
            )
            vm.fastReconnectDelayOverride = .milliseconds(5)
            vm.backgroundReconnectDelayOverride = .milliseconds(25)

            await vm.bootstrapIfNeeded()
            vm.selectRecipe(.llm)
            vm.setMountDrive(false)
            vm.setCloudflareEnabled(true)
            vm.requestStartRun()

            var reachedReady = false
            for _ in 0..<500 {
                if case .ready = vm.pipelineMachine.state, vm.tunnelMachine.isSSHConnected, vm.tunnelMachine.isCloudflareActive { reachedReady = true; break }
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(reachedReady, "\(label) failed to reach .ready")

            await spy.setZombieWedged(true)
            vm.forceReconnectNow()

            var yielded = false
            for _ in 0..<500 {
                if case .handedOff(_, let ownerName, _) = vm.pipelineMachine.state {
                    #expect(ownerName == expectedLabel, "\(label) unexpected ownerName=\(ownerName)")
                    yielded = true; break
                }
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(yielded, "\(label) MUST transition cleanly to .handedOff")
            let opensAtYield = await spy.getSSHOpenCallCount()
            // Wait beyond backgroundReconnectDelayOverride (25ms) to prove ZERO infinite reconnect loop (Carbon P0-4).
            try await Task.sleep(for: .milliseconds(80))
            #expect(await spy.getSSHOpenCallCount() == opensAtYield, "\(label) MUST NOT keep retrying SSH after .handedOff")
            #expect(await spy.getReapCallCount() == 1)
            #expect(await spy.getStopCallCount() == 0, "\(label) MUST preserve remote GPU")
            #expect(await spy.getRetainBindingCallCount() >= 1, "\(label) retainLocalSessionBinding MUST NOT be poisoned by self-cancellation (Carbon P1-2)")
            await vm.shutdownLocalSubprocessesOnAppTerminate()
        }
    }

    @Test("ComputeViewModel propagates authoritative fatal errors from reapStaleRemoteSSHSessions instead of swallowing them")
    @MainActor
    func viewModelPropagatesFatalReapErrors() async throws {
        let spy = ReapingComputeBackendSpy(behavior: .throwError(.oauthAuthorizationRequired))
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("himalaya-vm-fatal-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let paths = AppSupportPaths(rootURL: dir)
        let proxyHub = ProxyHubViewModel(
            paths: paths, enableIO: false,
            overrideHealth: ProxyHealthReport(isHealthy: true, latencyMs: 10, socksReachable: true, httpReachable: true, httpsReachable: true),
            autoStartTasks: false
        )
        let vm = ComputeViewModel(
            proxyHub: proxyHub, backend: spy, paths: paths,
            logCenter: AppLogCenter(paths: paths, capacity: 64, enableDiskPersistence: false),
            enableIO: false, l10nProvider: { L10n(.zhHans) }, activityController: ReapTestActivityAsserter()
        )
        vm.fastReconnectDelayOverride = .milliseconds(5)
        vm.backgroundReconnectDelayOverride = .milliseconds(30)

        await vm.bootstrapIfNeeded()
        vm.selectRecipe(.llm)
        vm.setMountDrive(false)
        vm.setCloudflareEnabled(true)
        vm.requestStartRun()

        var reachedReady = false
        for _ in 0..<500 {
            if case .ready = vm.pipelineMachine.state, vm.tunnelMachine.isSSHConnected, vm.tunnelMachine.isCloudflareActive { reachedReady = true; break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(reachedReady)

        await spy.setZombieWedged(true)
        vm.forceReconnectNow()

        var sawOAuthMilestone = false
        for _ in 0..<500 {
            if vm.diagnosticTimeline.contains(where: { $0.stage == "ssh_oauth_required" }) {
                sawOAuthMilestone = true; break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(sawOAuthMilestone, "Fatal .oauthAuthorizationRequired from reap MUST propagate to handleTunnelChannelError (Carbon P0-5)")
        #expect(await spy.getReapCallCount() == 1)
        await vm.shutdownLocalSubprocessesOnAppTerminate()
    }

    @Test("ColabCLIRunner.reapStaleRemoteSSHSessions enforces input validation, shutdown lock, and fail-closed parser defaults")
    func colabCLIRunnerReapContractAndParserDefaults() async throws {
        // 1. Fail-closed parser defaults (Carbon P2-1)
        let parsedNoListenerField = try #require(RemoteSSHReapResult.parse(stdout: #"HIMALAYA_SSH_REAP:{"outcome":"no_zombie_found","reaped_pids":[]}"#))
        #expect(parsedNoListenerField.listenerAlive == false, "Missing listener_alive MUST fail closed to false")
        #expect(RemoteSSHReapResult.parse(stdout: "no marker here") == nil)
        #expect(RemoteSSHReapResult.parse(stdout: "HIMALAYA_SSH_REAP:{broken") == nil)

        // 2. ColabCLIRunner input guards & shutdown lock
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("himalaya-runner-reap-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = AppSupportPaths(rootURL: dir)
        let secretStore = ComputeSecretStore(paths: paths)
        let resolver = ColabToolchainResolver()
        let coord = ColabSlotCoordinator(
            paths: paths,
            proxyConfigProvider: { ProxyConfig() },
            toolchainProvider: { await resolver.resolve(customColabPath: nil, environment: [:]) },
            homeDirectoryURL: dir
        )
        let runner = ColabCLIRunner(
            paths: paths, slotCoordinator: coord, secretStore: secretStore,
            proxyConfigProvider: { ProxyConfig() },
            toolchainProvider: { await resolver.resolve(customColabPath: nil, environment: [:]) },
            homeDirectoryURL: dir, logCenter: nil
        )
        let dev = ColabDeviceIdentity(deviceID: "dev-mac-test", deviceName: "Test Mac")

        await #expect(throws: ComputeBackendError.backendFailure(code: "invalid_endpoint")) {
            _ = try await runner.reapStaleRemoteSSHSessions(accountID: "acct-1", sessionName: "valid-sess", endpoint: "../bad endpoint", device: dev, expectedEpoch: nil)
        }
        await #expect(throws: ComputeBackendError.backendFailure(code: "invalid_session_name")) {
            _ = try await runner.reapStaleRemoteSSHSessions(accountID: "acct-1", sessionName: "../bad;sess", endpoint: "gpu-g4-s-abc123", device: dev, expectedEpoch: nil)
        }
        await runner.lockTunnelForShutdown(endpoint: "gpu-g4-s-abc123")
        await #expect(throws: ComputeBackendError.cancelled) {
            _ = try await runner.reapStaleRemoteSSHSessions(accountID: "acct-1", sessionName: "valid-sess", endpoint: "gpu-g4-s-abc123", device: dev, expectedEpoch: nil)
        }
    }

    @Test("Balance floor Off (0.0 CU) disables launch gate for BOTH nil and 0.0 balances, preserves legacy JSON decoding, and satisfies 5-language emoji-free UI contracts")
    func balanceFloorUIAndGateContracts() throws {
        // 1. All 5 languages have non-empty, strictly emoji-free labels & help copy (Carbon P2-3)
        for lang in [ResolvedLanguage.en, .zhHans, .zhHant, .ja, .de] {
            let l10n = L10n(resolved: lang)
            #expect(!l10n.computeGuardFloorOffShort.isEmpty)
            #expect(!l10n.computeGuardFloorHelpButtonLabel.isEmpty)
            #expect(!l10n.computeGuardFloorHelpText.isEmpty)
            let combined = l10n.computeGuardFloorOffShort + l10n.computeGuardFloorHelpButtonLabel + l10n.computeGuardFloorHelpText
            for scalar in combined.unicodeScalars {
                let forbiddenEmoji = scalar.value == 0xFE0F || scalar.properties.isEmojiPresentation || (scalar.properties.isEmoji && !scalar.isASCII)
                #expect(!forbiddenEmoji, "Unexpected emoji U+\(String(scalar.value, radix: 16)) in L10n+ComputeGuards (\(lang))")
            }
        }

        // 2. Balance floor Off (0.0 CU) allows launches for BOTH unknown (nil) AND 0.0 CU balances (Carbon P1-1)
        let cfg = ComputeDraftConfig.defaultConfig(for: .llm)
        let model = ComputeModelCatalog.model(id: cfg.modelID)
        for bal in [nil as Double?, 0.0] {
            let account = ComputeAccountSummary(id: "acct-1", email: "user@example.com", isActive: true, isExpired: false, lastKnownBalanceCU: bal, lastSyncedAt: nil)
            let gateOff = ComputeLaunchGateEvaluator.evaluate(
                ComputeGateInput(
                    config: cfg, model: model, guards: ComputeGuardsConfig(balanceFloorCU: 0.0),
                    activeAccount: account, isNetworkOnline: true, isKeyringUnlocked: true,
                    sshKeyStatus: .ed25519Ready, hasHFToken: true
                )
            )
            #expect(!gateOff.isBlocked, "Off (0.0 CU) balance floor MUST allow balance=\(String(describing: bal))")
        }

        // 3. Positive floor (5.0 CU) still blocks both nil and <= 5.0 balances (anti-false-green)
        let zeroBalAcct = ComputeAccountSummary(id: "acct-1", email: "user@example.com", isActive: true, isExpired: false, lastKnownBalanceCU: 0.0, lastSyncedAt: nil)
        let gateFloor5 = ComputeLaunchGateEvaluator.evaluate(
            ComputeGateInput(
                config: cfg, model: model, guards: ComputeGuardsConfig(balanceFloorCU: 5.0),
                activeAccount: zeroBalAcct, isNetworkOnline: true, isKeyringUnlocked: true,
                sshKeyStatus: .ed25519Ready, hasHFToken: true
            )
        )
        #expect(gateFloor5 == .blocked(.balanceBelowFloor(balanceCU: 0.0, floorCU: 5.0)))

        // 4. Persisted JSON backward compatibility (Carbon P2-4)
        let legacyDecoded = try JSONDecoder().decode(ComputeGuardsConfig.self, from: Data(#"{"maxRunMinutes":0,"defaultIdleMinutes":0,"defaultCloudflareMinutes":0}"#.utf8))
        #expect(legacyDecoded.balanceFloorCU == 5.0, "Legacy JSON omitting balanceFloorCU must default to 5.0")
        let zeroDecoded = try JSONDecoder().decode(ComputeGuardsConfig.self, from: Data(#"{"maxRunMinutes":0,"balanceFloorCU":0,"defaultIdleMinutes":0,"defaultCloudflareMinutes":0}"#.utf8))
        #expect(zeroDecoded.balanceFloorCU == 0.0)

        // 5. Anti-false-green source checks on ComputeConfigCenterView & ComputeModuleView (Carbon P1-7)
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let configSource = try String(contentsOf: repoRoot.appendingPathComponent("Sources/HimalayaApp/Features/Compute/ComputeConfigCenterView.swift"), encoding: .utf8)
        let opt20Range = try #require(configSource.range(of: #"HimalayaSegmentedOption(20.0, title: "20 CU")"#))
        let optOffRange = try #require(configSource.range(of: "HimalayaSegmentedOption(0.0, title: l10n.computeGuardFloorOffShort)"))
        #expect(opt20Range.upperBound < optOffRange.lowerBound, "Off (0.0 CU) option MUST be placed to the right of 20 CU")
        #expect(configSource.contains("helpButtonLabel: l10n.computeGuardFloorHelpButtonLabel"))
        #expect(configSource.contains("helpBody: l10n.computeGuardFloorHelpText"))
        #expect(configSource.contains("arrowEdge: .bottom"))

        let moduleSource = try String(contentsOf: repoRoot.appendingPathComponent("Sources/HimalayaApp/Features/Compute/ComputeModuleView.swift"), encoding: .utf8)
        #expect(moduleSource.contains("l10n.computeGuardFloorOffShort"))
    }
}
