import Darwin
import Foundation
import Network
import os
import Testing
import HimalayaCore
import HimalayaInfra

/// Minimal local loopback SOCKS5 listener (`127.0.0.1:0`) used to prove `HuggingFaceCatalogClient`
/// routes strictly through Himalaya's configured local proxy with `allowFailover = false`
/// (receives real SOCKS5 greeting bytes and fails closed instead of falling back to direct internet).
private final class LoopbackSocks5ProbeServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue: DispatchQueue
    private let portBox = OSAllocatedUnfairLock<Int>(initialState: 0)
    private let greetingHits = OSAllocatedUnfairLock<Int>(initialState: 0)

    var port: Int { portBox.withLock { $0 } }
    var receivedSocks5GreetingCount: Int { greetingHits.withLock { $0 } }

    init() async throws {
        self.queue = DispatchQueue(label: "dev.himalaya.e2e.colab.socks5.\(UUID().uuidString)")
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: params)
        self.listener = listener

        let boundPort: Int = try await withCheckedThrowingContinuation { continuation in
            let done = OSAllocatedUnfairLock<Bool>(initialState: false)
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    let shouldResume = done.withLock { f -> Bool in
                        guard !f else { return false }
                        f = true
                        return true
                    }
                    if shouldResume, let rawPort = listener.port?.rawValue, rawPort > 0 {
                        continuation.resume(returning: Int(rawPort))
                    }
                case .failed(let err):
                    let shouldResume = done.withLock { f -> Bool in
                        guard !f else { return false }
                        f = true
                        return true
                    }
                    if shouldResume {
                        continuation.resume(throwing: err)
                    }
                default:
                    break
                }
            }
            listener.newConnectionHandler = { [weak self] conn in
                self?.handle(conn)
            }
            listener.start(queue: queue)
        }
        portBox.withLock { $0 = boundPort }
    }

    private func handle(_ connection: NWConnection) {
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64) { [weak self] data, _, _, _ in
            if let data, let first = data.first, first == 0x05 {
                self?.greetingHits.withLock { $0 += 1 }
                // Reject auth method (0x05 0xFF) so client fails closed immediately without direct failover.
                connection.send(content: Data([0x05, 0xFF]), completion: .contentProcessed { _ in
                    connection.cancel()
                })
            } else {
                connection.cancel()
            }
        }
    }

    func stop() {
        listener.cancel()
    }
}

@Suite("Colab Pipeline E2E Tests (Phase 2B)", .serialized)
struct ColabPipelineE2ETests {

    private func makeTempDir(_ label: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("himalaya-colab-e2e-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func writeExecutable(_ content: String, at url: URL) throws {
        try AtomicFileStore.writeAtomically(Data(content.utf8), to: url, permissions: 0o700)
    }

    private func decodeEmbeddedSwapdScript(from launcherScript: String) -> String {
        guard let startRange = launcherScript.range(of: "base64.b64decode(\""),
              let endRange = launcherScript[startRange.upperBound...].range(of: "\")")
        else {
            return launcherScript
        }
        let b64 = String(launcherScript[startRange.upperBound..<endRange.lowerBound])
        guard let data = Data(base64Encoded: b64) else {
            return launcherScript
        }
        return String(decoding: data, as: UTF8.self)
    }

    private func writeProxyGuardColabShims(in siteDir: URL, fakeColab: URL, includeClientStub: Bool = true) throws {
        let pkgDir = siteDir.appendingPathComponent("colab_cli", isDirectory: true)
        try FileManager.default.createDirectory(at: pkgDir, withIntermediateDirectories: true)
        let initURL = pkgDir.appendingPathComponent("__init__.py")
        if !FileManager.default.fileExists(atPath: initURL.path) {
            try AtomicFileStore.writeAtomically(Data("".utf8), to: initURL, permissions: 0o600)
        }
        if includeClientStub {
            try AtomicFileStore.writeAtomically(
                Data("""
                class Client:
                    def assign(self, *args, **kwargs):
                        return None
                """.utf8),
                to: pkgDir.appendingPathComponent("client.py"),
                permissions: 0o600
            )
        }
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
        throw NSError(domain: "ColabPipelineE2ETests", code: 1, userInfo: [NSLocalizedDescriptionKey: "python3 not found"])
    }

    private static let claimedLoopbackPorts = OSAllocatedUnfairLock<Set<Int>>(initialState: [])

    private func reserveFreeLoopbackPort() throws -> Int {
        // Use a dedicated band (20_000..<32_000) disjoint from macOS ephemeral ports (49152..65535)
        // and ColabInfraContractTests (32_000..<48_000), skip SO_REUSEADDR, verify bind+listen, and
        // deduplicate in-process so parallel Pass 4 tests never collide on the same loopback port.
        let bandBase = 20_000
        let bandSize = 12_000
        let startOffset = Int.random(in: 0..<bandSize)
        for step in 0..<512 {
            let candidate = UInt16(bandBase + ((startOffset + step) % bandSize))
            let portInt = Int(candidate)
            let reserved = Self.claimedLoopbackPorts.withLock { $0.insert(portInt).inserted }
            guard reserved else { continue }
            let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
            guard fd >= 0 else {
                Self.claimedLoopbackPorts.withLock { _ = $0.remove(portInt) }
                continue
            }
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = candidate.bigEndian
            addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
            let bindRC = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            let listenRC = bindRC == 0 ? Darwin.listen(fd, 1) : -1
            _ = Darwin.close(fd)
            if bindRC == 0 && listenRC == 0 { return portInt }
            Self.claimedLoopbackPorts.withLock { _ = $0.remove(portInt) }
        }
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw NSError(domain: "ColabPipelineE2ETests", code: 2) }
        defer { _ = Darwin.close(fd) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard rc == 0 else { throw NSError(domain: "ColabPipelineE2ETests", code: 3) }
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        var bound = sockaddr_in()
        _ = withUnsafeMutablePointer(to: &bound) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.getsockname(fd, sockPtr, &len)
            }
        }
        return Int(UInt16(bigEndian: bound.sin_port))
    }

    private func waitUntilPIDDead(_ pid: pid_t, timeoutSeconds: Double = 10.0) async -> Bool {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if kill(pid, 0) != 0 && errno == ESRCH {
                return true
            }
            try? await Task.sleep(for: .milliseconds(25))
        }
        return kill(pid, 0) != 0 && errno == ESRCH
    }

    // MARK: - E2E 1: Full Pipeline (OAuth -> Allocate -> Drive Consent & Dual Check -> Workload Redaction -> SSH Tunnel -> Stop & Verify Zero)

    @Test("E2E 01. Full pipeline: OAuth -> Allocate -> Drive consent + fuse.drive/MyDrive verify -> Workload + redaction -> Tunnel -> Stop & verify zero")
    func fullColabPipelineEndToEnd() async throws {
        let dir = try makeTempDir("full-pipeline")
        defer { try? FileManager.default.removeItem(at: dir) }

        let py = try python3URL()
        let fakeHome = dir.appendingPathComponent("home", isDirectory: true)
        let appSupportRoot = dir.appendingPathComponent("app-support", isDirectory: true)
        let siteDir = dir.appendingPathComponent("site", isDirectory: true)
        let keyringFile = dir.appendingPathComponent("keyring.json")
        let serverStateFile = dir.appendingPathComponent("server-assignments.json")
        let fakeMountRoot = dir.appendingPathComponent("drive-mount", isDirectory: true)
        let fakeProcMounts = dir.appendingPathComponent("proc-mounts")
        let sshArgvLog = dir.appendingPathComponent("ssh-argv.json")
        let colabArgvLog = dir.appendingPathComponent("colab-argv.jsonl")
        try FileManager.default.createDirectory(at: fakeHome, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: siteDir, withIntermediateDirectories: true)

        // Seed isolated ed25519 SSH keypair inside fakeHome
        let sshDir = fakeHome.appendingPathComponent(".ssh", isDirectory: true)
        try FileManager.default.createDirectory(at: sshDir, withIntermediateDirectories: true)
        try AtomicFileStore.writeAtomically(Data("PRIVATE_KEY".utf8), to: sshDir.appendingPathComponent("id_ed25519"), permissions: 0o600)
        try AtomicFileStore.writeAtomically(Data("ssh-ed25519 AAAA".utf8), to: sshDir.appendingPathComponent("id_ed25519.pub"), permissions: 0o600)

        // Fake keyring module
        try AtomicFileStore.writeAtomically(
            Data("""
            import json, os
            class PasswordDeleteError(Exception):
                pass
            def _load():
                p = os.environ["FAKE_KEYRING_PATH"]
                if not os.path.exists(p):
                    return {}
                with open(p, "r", encoding="utf-8") as fh:
                    return json.load(fh)
            def _save(d):
                p = os.environ["FAKE_KEYRING_PATH"]
                with open(p, "w", encoding="utf-8") as fh:
                    json.dump(d, fh)
            def get_password(s, u):
                return _load().get(f"{s}::{u}")
            def set_password(s, u, v):
                d = _load()
                d[f"{s}::{u}"] = v
                _save(d)
            def delete_password(s, u):
                d = _load()
                k = f"{s}::{u}"
                if k not in d:
                    raise PasswordDeleteError("missing")
                del d[k]
                _save(d)
            """.utf8),
            to: siteDir.appendingPathComponent("keyring.py"),
            permissions: 0o600
        )

        // Fake colab_cli package supporting real `drive_mount.py` bridge!
        let colabPkg = siteDir.appendingPathComponent("colab_cli/commands", isDirectory: true)
        try FileManager.default.createDirectory(at: colabPkg, withIntermediateDirectories: true)
        try AtomicFileStore.writeAtomically(Data("".utf8), to: siteDir.appendingPathComponent("colab_cli/__init__.py"), permissions: 0o600)
        try AtomicFileStore.writeAtomically(Data("".utf8), to: colabPkg.appendingPathComponent("__init__.py"), permissions: 0o600)
        try AtomicFileStore.writeAtomically(
            Data("""
            class _Sess:
                def __init__(self, name):
                    self.name = name
                    self.kernel_id = "k-101"
                    self.session_id = "s-202"
            class _Store:
                def get(self, name):
                    return _Sess(name)
                def add(self, s):
                    pass
            class _State:
                config_path = None
                store = _Store()
            state = _State()
            """.utf8),
            to: siteDir.appendingPathComponent("colab_cli/common.py"),
            permissions: 0o600
        )
        try AtomicFileStore.writeAtomically(
            Data("""
            import os, sys

            INTERACTIVE_AUTOMATION_TIMEOUT_SEC = 120.0

            def open_url_in_browser(uri):
                return False

            def show_drive_auth_url(uri):
                return False

            class ColabRuntime:
                def __init__(self, session_name=None, kernel_id=None, session_id=None, on_kernel_started=None, on_session_started=None):
                    self.session_name = session_name
                    self.kernel_id = kernel_id
                    self.session_id = session_id
                    self.colab_request_hook = None

                def execute_code(self, code, allow_stdin=False, timeout=None):
                    show_drive_auth_url("https://accounts.google.com/o/oauth2/auth?scope=drive.file")
                    line = sys.stdin.readline()
                    if not line:
                        return [{"output_type": "error", "ename": "EOFError"}]
                    # Simulate successful remote fuse.drive mount + MyDrive directory
                    mount_dir = "\(fakeMountRoot.path)"
                    os.makedirs(os.path.join(mount_dir, "MyDrive"), exist_ok=True)
                    with open("\(fakeProcMounts.path)", "w", encoding="utf-8") as fh:
                        fh.write(f"drive {mount_dir} fuse.drive rw 0 0\\n")
                    return []

            def run_automation(session_name, kind, code, allow_stdin=True, path="/content/drive", timeout=120.0):
                rt = ColabRuntime(session_name=session_name)
                return rt.execute_code(code, allow_stdin=allow_stdin, timeout=timeout)
            """.utf8),
            to: colabPkg.appendingPathComponent("automation.py"),
            permissions: 0o600
        )

        // Fake `colab` CLI simulating the full backend lifecycle
        let fakeColab = dir.appendingPathComponent("colab")
        try writeExecutable(
            """
            #!\(py.path)
            import json, os, sys
            import keyring

            args = sys.argv[1:]
            def _load_srv():
                if not os.path.exists("\(serverStateFile.path)"):
                    return []
                with open("\(serverStateFile.path)", "r", encoding="utf-8") as fh:
                    return json.load(fh)
            def _save_srv(items):
                with open("\(serverStateFile.path)", "w", encoding="utf-8") as fh:
                    json.dump(items, fh)

            if "whoami" in args:
                active = keyring.get_password("google-colab-cli", "oauth_token")
                if not active:
                    sys.stderr.write("To authorize colab-cli, visit this URL in any browser:\\n")
                    sys.stderr.write("https://accounts.google.com/o/oauth2/auth?client_id=e2e\\n")
                    sys.stderr.flush()
                    code = sys.stdin.readline().strip()
                    if code != "E2E_AUTH_CODE":
                        sys.exit(1)
                    tok = json.dumps({"token": "e2e-tok", "refresh_token": "e2e-rt", "client_id": "cid"})
                    keyring.set_password("google-colab-cli", "oauth_token", tok)
                print("pipeline@example.com")
                sys.exit(0)

            if "usage" in args:
                items = _load_srv()
                print(json.dumps({
                    "balance_cu": 95.0,
                    "usage_rate_cu_per_hour": 11.8 if items else 0.0,
                    "active_assignments": len(items)
                }))
                sys.exit(0)

            if "new" in args:
                if "--name" in args:
                    sys.stderr.write("Error: No such option: --name\\n")
                    sys.exit(2)
                cfg_path = args[args.index("--config") + 1]
                s_idx = args.index("-s") if "-s" in args else args.index("--session")
                name = args[s_idx + 1]
                gpu = args[args.index("--gpu") + 1]
                assert os.environ.get("COLAB_CLI_ASSIGN_RETRIES") == "0"
                ep = f"m-s-e2e-{name}"
                items = _load_srv()
                items.append({"name": name, "endpoint": ep, "accelerator": gpu, "high_mem": "--high-mem" in args})
                _save_srv(items)
                # Real top-level Pydantic StateStore schema (NO "sessions" wrapper)
                state = {}
                if os.path.exists(cfg_path):
                    with open(cfg_path, "r", encoding="utf-8") as fh:
                        state = json.load(fh)
                state[name] = {"name": name, "endpoint": ep, "token": "e2e-rt-tok", "url": "https://runtime.example"}
                with open(cfg_path, "w", encoding="utf-8") as fh:
                    json.dump(state, fh)
                print(f"[colab] Session '{name}' created ({ep})")
                sys.exit(0)

            if "sessions" in args:
                # Emit real google-colab-cli text format: `[name] endpoint | Hardware: X | Shape: High-RAM | Variant: GPU`
                items = _load_srv()
                if not items:
                    print("No active sessions.")
                    sys.exit(0)
                for it in items:
                    shape = "High-RAM" if it.get("high_mem") else "Standard"
                    print(f"[{it['name']}] {it['endpoint']} | Hardware: {it['accelerator']} | Shape: {shape} | Variant: GPU")
                sys.exit(0)

            if "exec" in args:
                if "--" in args:
                    sys.stderr.write("Error: Got unexpected extra argument\\n")
                    sys.exit(2)
                assert "--env" not in args, f"Secrets must never be passed via --env argv: {args}"
                with open("\(colabArgvLog.path)", "a", encoding="utf-8") as afh:
                    afh.write(json.dumps(args) + "\\n")
                sess = args[args.index("-s") + 1]
                script = sys.stdin.read()
                if not script.strip():
                    sys.stderr.write("[colab] Error: No input provided.\\n")
                    sys.exit(1)
                compile(script, "<e2e-exec>", "exec")
                hist_dir = os.path.join(os.environ["HOME"], ".config", "colab-cli", "history")
                os.makedirs(hist_dir, exist_ok=True)
                with open(os.path.join(hist_dir, f"{sess}.jsonl"), "a", encoding="utf-8") as fh:
                    fh.write(json.dumps({"argv": args, "script": script}) + "\\n")

                if "HIMALAYA_WORKLOAD_PROGRESS:" in script or "HIMALAYA_SWAPD_LAUNCHED:" in script:
                    print("HIMALAYA_VRAM_MIB:81920")
                    print('HIMALAYA_WORKLOAD_PROGRESS:{"stage":"installingWatchdog","fraction":0.2}')
                    print('HIMALAYA_WORKLOAD_PROGRESS:{"stage":"pullingModel","fraction":0.6,"downloaded_gb":12.0,"total_gb":20.0}')
                    print('HIMALAYA_WORKLOAD_PROGRESS:{"stage":"startingServer","fraction":0.9}')
                    sys.exit(0)
                if "nvidia-smi" in script and "HIMALAYA_VRAM_MIB:" in script:
                    print("HIMALAYA_VRAM_MIB:81920")
                    sys.exit(0)
                if "HIMALAYA_DRIVE_CHECK:" in script:
                    # Execute the real verifyFuseDriveMountScript against fakeMountRoot + fakeProcMounts
                    patched = script.replace("/content/drive", "\(fakeMountRoot.path)")
                    ns = {}
                    old_env = os.environ.get("HIMALAYA_PROC_MOUNTS_PATH")
                    os.environ["HIMALAYA_PROC_MOUNTS_PATH"] = "\(fakeProcMounts.path)"
                    try:
                        exec(compile(patched, "<verify>", "exec"), ns, ns)
                    except SystemExit as e:
                        sys.exit(e.code if isinstance(e.code, int) else 0)
                    finally:
                        if old_env is None:
                            os.environ.pop("HIMALAYA_PROC_MOUNTS_PATH", None)
                        else:
                            os.environ["HIMALAYA_PROC_MOUNTS_PATH"] = old_env
                    sys.exit(0)
                sys.exit(0)

            if "stop" in args:
                # Real google-colab-cli typer contract: requires -s/--session, rejects positional session name!
                if "-s" not in args and "--session" not in args:
                    sys.stderr.write("Error: Got unexpected extra argument\\n")
                    sys.exit(2)
                s_idx = args.index("-s") if "-s" in args else args.index("--session")
                target_name = args[s_idx + 1]
                items = [x for x in _load_srv() if x.get("name") != target_name]
                _save_srv(items)
                sys.exit(0)

            sys.exit(2)
            """,
            at: fakeColab
        )
        try writeProxyGuardColabShims(in: siteDir, fakeColab: fakeColab, includeClientStub: true)

        // Fake `ssh` that logs its exact hardened argv, binds `-L 127.0.0.1:<port>:...`, and holds open until SIGTERM
        let fakeSSH = dir.appendingPathComponent("fake-ssh")
        try writeExecutable(
            """
            #!\(py.path)
            import signal, socket, sys, time
            signal.pthread_sigmask(signal.SIG_UNBLOCK, {signal.SIGTERM})
            with open("\(sshArgvLog.path)", "w", encoding="utf-8") as fh:
                for arg in sys.argv[1:]:
                    fh.write(arg + "\\n")
                fh.flush()
            listen_sock = None
            for i, arg in enumerate(sys.argv):
                if arg == "-L" and i + 1 < len(sys.argv):
                    parts = sys.argv[i + 1].split(":")
                    if len(parts) >= 2 and parts[1].isdigit():
                        s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
                        s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
                        s.bind(("127.0.0.1", int(parts[1])))
                        s.listen(4)
                        listen_sock = s
                        break
            def _on_term(_sig, _frame):
                if listen_sock is not None:
                    try:
                        listen_sock.close()
                    except Exception:
                        pass
                sys.exit(0)
            signal.signal(signal.SIGTERM, _on_term)
            while True:
                time.sleep(0.05)
            """,
            at: fakeSSH
        )

        let paths = AppSupportPaths(rootURL: appSupportRoot)
        let baseEnv: [String: String] = [
            "PATH": "/usr/bin:/bin",
            "PYTHONPATH": siteDir.path,
            "FAKE_KEYRING_PATH": keyringFile.path
        ]
        let snapshot = ColabToolchainSnapshot(
            colabExecutableURL: fakeColab,
            cliPythonURL: py,
            pySocksAvailable: true,
            cloudflaredURL: nil
        )
        let secretStore = ComputeSecretStore(paths: paths)
        let coordinator = ColabSlotCoordinator(
            paths: paths,
            proxyConfigProvider: { ProxyConfig(routingMode: .direct) },
            toolchainProvider: { snapshot },
            baseEnvironmentProvider: { baseEnv },
            homeDirectoryURL: fakeHome,
            logCenter: nil
        )
        let runner = ColabCLIRunner(
            paths: paths,
            slotCoordinator: coordinator,
            secretStore: secretStore,
            proxyConfigProvider: { ProxyConfig(routingMode: .direct) },
            toolchainProvider: { snapshot },
            baseEnvironmentProvider: { baseEnv },
            homeDirectoryURL: fakeHome,
            sshExecutableURL: fakeSSH,
            stopVerificationTimeout: .seconds(3),
            stopVerificationPollInterval: .milliseconds(50),
            tunnelStartupGracePeriod: .seconds(4),
            logCenter: nil
        )
        let service = LiveComputeBackendService(
            proxyConfigProvider: { ProxyConfig(routingMode: .direct) },
            logCenter: nil,
            appSupportPaths: paths,
            secretStore: secretStore,
            slotCoordinator: coordinator,
            cliRunner: runner,
            homeDirectoryURL: fakeHome,
            baseEnvironmentProvider: { baseEnv }
        )

        // 1. OAuth authorization flow
        let beginRes = try await service.beginAccountAuthorization(reauthorizingAccountID: nil)
        #expect(beginRes.authorizationURL.host == "accounts.google.com")
        let account = try await service.completeAccountAuthorization(
            authorizationCode: "E2E_AUTH_CODE",
            reauthorizingAccountID: nil
        )
        #expect(account.email == "pipeline@example.com")

        // 2. Save HF token into ComputeSecretStore
        let hfSecret = "hf_E2E_TopSecret_Token_777"
        let hfMeta = try await service.saveSecret(kind: .huggingFace, value: hfSecret)
        #expect(hfMeta.isPresent == true)
        #expect(hfMeta.maskedPreview != hfSecret)

        // 3. Fetch usage before allocation
        let preUsage = try await service.fetchUsage(accountID: account.id)
        #expect(preUsage.balanceCU == 95.0)
        #expect(preUsage.activeAssignments == 0)

        // 4. Allocate A100 runtime (verified 80 GB via nvidia-smi)
        let alloc = try await service.allocateSession(
            request: ComputeAllocationRequest(
                accountID: account.id,
                sessionName: "qwen3-prod",
                accelerator: .a100,
                requestHighMem: true,
                require80GB: true
            )
        )
        #expect(alloc.endpoint == "m-s-e2e-qwen3-prod")
        #expect(alloc.measuredVRAMGB == 80.0)
        #expect(alloc.isHighMem == true)

        // Verify real `colab sessions` text output parsing (`[name] ep | Hardware: A100 | Shape: High-RAM | Variant: GPU`)
        let liveSessions = try await service.listServerSessions(accountID: account.id)
        #expect(liveSessions.count == 1)
        #expect(liveSessions.first?.sessionName == "qwen3-prod")
        #expect(liveSessions.first?.endpoint == "m-s-e2e-qwen3-prod")
        #expect(liveSessions.first?.accelerator == .a100)
        #expect(liveSessions.first?.isHighMem == true)
        #expect(liveSessions.first?.origin == .managedByHimalaya)

        // 5. Drive mount consent -> continue -> dual `/proc/mounts` `fuse.drive` + `MyDrive` verification
        let challenge = try await service.requestDriveMount(accountID: account.id, sessionName: alloc.sessionName)
        #expect(challenge.authorizationURL?.absoluteString.contains("drive.file") == true)
        let mountResult = try await service.confirmDriveMountAndVerify(accountID: account.id, sessionName: alloc.sessionName)
        #expect(mountResult.isMounted == true)
        #expect(mountResult.verifiedViaProcMounts == true)
        #expect(mountResult.hasMyDriveDirectory == true)

        // 6. Workload bootstrap -> progress stream + guaranteed history redaction
        let progressStages = OSAllocatedUnfairLock<[ComputeWorkloadStage]>(initialState: [])
        let draft = ComputeDraftConfig.defaultConfig(for: .llm)
        try await service.bootstrapWorkload(accountID: account.id, sessionName: alloc.sessionName, config: draft) { prog in
            progressStages.withLock { $0.append(prog.stage) }
        }
        let recordedStages = progressStages.withLock { $0 }
        #expect(recordedStages.contains(.installingWatchdog))
        #expect(recordedStages.contains(.pullingModel))
        #expect(recordedStages.contains(.startingServer))
        #expect(recordedStages.contains(.healthChecking))

        let histURL = try ColabHistoryRedactor.historyFileURL(homeDirectory: fakeHome, sessionName: alloc.sessionName)
        let histText = String(decoding: try AtomicFileStore.readData(at: histURL), as: UTF8.self)
        let hfSecretB64 = Data(hfSecret.utf8).base64EncodedString()
        #expect(histText.contains("[REDACTED]"))
        #expect(!histText.contains(hfSecret))
        #expect(!histText.contains(hfSecretB64))

        let argvText = String(decoding: try AtomicFileStore.readData(at: colabArgvLog), as: UTF8.self)
        #expect(!argvText.contains("--env"))
        #expect(!argvText.contains("HF_TOKEN="))
        #expect(!argvText.contains("CF_TUNNEL_TOKEN="))
        #expect(!argvText.contains(hfSecret))
        #expect(!argvText.contains(hfSecretB64))

        // 7. Open hardened local SSH tunnel & inspect exact OpenSSH argv (retry on rare host bind->spawn TOCTOU)
        var localPort = 0
        var openedTunnel: ComputeTunnelHandle?
        for attempt in 1...3 {
            let candidatePort = try reserveFreeLoopbackPort()
            do {
                openedTunnel = try await service.openLocalTunnel(
                    accountID: account.id,
                    sessionName: alloc.sessionName,
                    endpoint: alloc.endpoint,
                    localPort: candidatePort,
                    remotePort: 8000
                )
                localPort = candidatePort
                break
            } catch ComputeBackendError.localPortInUse where attempt < 3 {
                continue
            }
        }
        let tunnel = try #require(openedTunnel)
        #expect(tunnel.localURL.absoluteString == "http://127.0.0.1:\(localPort)")
        #expect(kill(tunnel.tunnelPID, 0) == 0)

        var sshArgv: [String] = []
        let argvDeadline = Date().addingTimeInterval(3.0)
        while Date() < argvDeadline {
            if FileManager.default.fileExists(atPath: sshArgvLog.path),
               let raw = try? AtomicFileStore.readData(at: sshArgvLog),
               !raw.isEmpty
            {
                sshArgv = String(decoding: raw, as: UTF8.self)
                    .components(separatedBy: .newlines)
                    .filter { !$0.isEmpty }
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(sshArgv.contains("-N"))
        #expect(sshArgv.contains("-T"))
        #expect(sshArgv.contains("-F"))
        #expect(sshArgv.contains("/dev/null"))
        #expect(sshArgv.contains("ExitOnForwardFailure=yes"))
        #expect(sshArgv.contains("BatchMode=yes"))
        #expect(sshArgv.contains("127.0.0.1:\(localPort):127.0.0.1:8000"))
        let proxyCmdArg = try #require(sshArgv.first(where: { $0.hasPrefix("ProxyCommand=") }))
        #expect(proxyCmdArg.contains("proxy_guard.py"))
        #expect(proxyCmdArg.contains("ssh --proxy-mode -s '\(alloc.sessionName)'"))
        #expect(proxyCmdArg.contains("-i '"))

        // 8. Stop & verify assignments drop to 0 (and tunnel process is terminated & locked)
        let stopRes = try await service.stopAndVerifySession(
            accountID: account.id,
            endpoint: alloc.endpoint,
            sessionName: alloc.sessionName,
            saveToDrive: true
        )
        #expect(stopRes.verifiedStopped == true)
        #expect(await waitUntilPIDDead(tunnel.tunnelPID))
        let remaining = try await service.listServerSessions(accountID: account.id)
        #expect(remaining.isEmpty)

        // 9. Simulated crash recovery: residual literal + Base64 secrets in history/*.jsonl are scrubbed on fresh cold start
        let crashedHistoryURL = try ColabHistoryRedactor.historyFileURL(homeDirectory: fakeHome, sessionName: "crashed-prev")
        try AtomicFileStore.writeAtomically(
            Data("{\"raw\":\"\(hfSecret)\",\"b64\":\"\(hfSecretB64)\"}\n".utf8),
            to: crashedHistoryURL,
            permissions: 0o644
        )
        let restartedService = LiveComputeBackendService(
            proxyConfigProvider: { ProxyConfig(routingMode: .direct) },
            logCenter: nil,
            appSupportPaths: paths,
            secretStore: secretStore,
            slotCoordinator: coordinator,
            cliRunner: runner,
            homeDirectoryURL: fakeHome,
            baseEnvironmentProvider: { baseEnv }
        )
        _ = try await restartedService.loadSecretMetadata()
        let scrubDeadline = Date().addingTimeInterval(5.0)
        var crashScrubbed = false
        while Date() < scrubDeadline {
            let text = String(decoding: try AtomicFileStore.readData(at: crashedHistoryURL), as: UTF8.self)
            if !text.contains(hfSecret) && !text.contains(hfSecretB64) && text.contains("[REDACTED]") {
                crashScrubbed = true
                break
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(crashScrubbed, "Fresh service cold start must scrub residual literal & Base64 secrets")
    }

    // MARK: - E2E 2: Real Loopback SOCKS5 Proxy Fail-Closed HF Client + Non-Destructive External Detach

    @Test("E2E 02. HuggingFaceCatalogClient hits real loopback SOCKS5 proxy (127.0.0.1:0) without direct failover, and releaseAdoptedExternalBinding never sends remote stop")
    func loopbackProxyHFClientAndNonDestructiveExternalDetach() async throws {
        // Part A: Real loopback SOCKS5 server proves ProxyAwareHTTPClient routes strictly to 127.0.0.1:<port> with allowFailover=false
        let socksServer = try await LoopbackSocks5ProbeServer()
        defer { socksServer.stop() }

        let proxyConfig = ProxyConfig(
            routingMode: .externalProxy,
            portMode: .socks5Only,
            host: "127.0.0.1",
            socksPort: socksServer.port
        )
        let hfClient = HuggingFaceCatalogClient(requestTimeout: 3.0)
        let metadata = await hfClient.fetchModelMetadata(
            repoID: "Qwen/Qwen3-32B-GGUF",
            proxyConfig: proxyConfig
        )
        // Our loopback SOCKS5 server rejected the handshake (0x05 0xFF) so client MUST have contacted it and degraded to unknown (zero failover!)
        #expect(socksServer.receivedSocks5GreetingCount >= 1)
        #expect(metadata.weightsGBByQuant == nil)
        #expect(metadata.kvCacheGB == nil)

        // Part B: External takeover adoption + non-destructive detach never calls remote stop/unassign
        let dir = try makeTempDir("ext-detach")
        defer { try? FileManager.default.removeItem(at: dir) }

        let py = try python3URL()
        let fakeHome = dir.appendingPathComponent("home", isDirectory: true)
        let appSupportRoot = dir.appendingPathComponent("app-support", isDirectory: true)
        let remoteStopLog = dir.appendingPathComponent("remote-stop.log")
        try FileManager.default.createDirectory(at: fakeHome, withIntermediateDirectories: true)

        let fakeColab = dir.appendingPathComponent("colab")
        try writeExecutable(
            """
            #!/bin/sh
            echo "$@" >> "\(remoteStopLog.path)"
            exit 0
            """,
            at: fakeColab
        )

        let paths = AppSupportPaths(rootURL: appSupportRoot)
        try paths.ensureComputeDirectories()
        let regJSON = #"{"schemaVersion":1,"accounts":[{"id":"acct-ext","email":"ext@example.com","isActive":true,"isExpired":false}]}"#
        try AtomicFileStore.writeAtomically(
            Data(regJSON.utf8),
            to: paths.computeAccountsDirectoryURL.appendingPathComponent("accounts.json"),
            permissions: 0o600
        )
        let snapshot = ColabToolchainSnapshot(
            colabExecutableURL: fakeColab,
            cliPythonURL: py,
            pySocksAvailable: true,
            cloudflaredURL: nil
        )
        let coordinator = ColabSlotCoordinator(
            paths: paths,
            proxyConfigProvider: { ProxyConfig(routingMode: .direct) },
            toolchainProvider: { snapshot },
            homeDirectoryURL: fakeHome,
            logCenter: nil
        )
        let runner = ColabCLIRunner(
            paths: paths,
            slotCoordinator: coordinator,
            secretStore: ComputeSecretStore(paths: paths),
            proxyConfigProvider: { ProxyConfig(routingMode: .direct) },
            toolchainProvider: { snapshot },
            homeDirectoryURL: fakeHome,
            logCenter: nil
        )

        // Unregistered accountID MUST fail closed with .oauthAuthorizationRequired
        await #expect(throws: ComputeBackendError.oauthAuthorizationRequired) {
            _ = try await runner.adoptExternalSession(accountID: "acct-unregistered", endpoint: "m-s-browser-42")
        }

        let syntheticName = try await runner.adoptExternalSession(accountID: "acct-ext", endpoint: "m-s-browser-42")
        #expect(syntheticName.hasPrefix(ColabCLIRunner.adoptedExternalSessionPrefix))
        let stateURL = try await coordinator.accountStateFileURL(for: "acct-ext")
        let beforeData = try AtomicFileStore.readData(at: stateURL)
        let beforeObj = try #require(try JSONSerialization.jsonObject(with: beforeData) as? [String: Any])
        #expect(beforeObj["sessions"] == nil, "StateStore schema must be top-level without a 'sessions' wrapper")
        let adoptedEntry = try #require(beforeObj[syntheticName] as? [String: Any])
        #expect((adoptedEntry["name"] as? String) == syntheticName)
        #expect((adoptedEntry["endpoint"] as? String) == "m-s-browser-42")
        #expect((adoptedEntry["token"] as? String) == "")
        #expect((adoptedEntry["url"] as? String) == "")

        await runner.releaseAdoptedExternalBinding(accountID: "acct-ext", endpoint: "m-s-browser-42")
        let afterData = try AtomicFileStore.readData(at: stateURL)
        let afterObj = try #require(try JSONSerialization.jsonObject(with: afterData) as? [String: Any])
        #expect(afterObj[syntheticName] == nil)
        #expect(!FileManager.default.fileExists(atPath: remoteStopLog.path))
    }

    // MARK: - E2E 3: Sniper Persistent Worker over Loopback HTTP (`127.0.0.1:0`), Ghost Reconcile, VRAM Backfill & System Activity

    @Test("E2E 03. Sniper persistent worker over 127.0.0.1:0 loopback HTTP: 503/429 mapping, 502 ghost claim into StateStore, skip blocking probe, maxRunMinutesOverride & VRAM backfill")
    @MainActor
    func sniperPersistentWorkerLoopbackE2E() async throws {
        let dir = try makeTempDir("sniper-e2e")
        defer { try? FileManager.default.removeItem(at: dir) }

        let py = try python3URL()
        let fakeHome = dir.appendingPathComponent("home", isDirectory: true)
        let appSupportRoot = dir.appendingPathComponent("app-support", isDirectory: true)
        let siteDir = dir.appendingPathComponent("site", isDirectory: true)
        let keyringFile = dir.appendingPathComponent("keyring.json")
        let portFile = dir.appendingPathComponent("http-port.txt")
        let serverStateFile = dir.appendingPathComponent("http-server-state.json")
        let execArgvLog = dir.appendingPathComponent("exec-argv.log")
        let capturedScriptFile = dir.appendingPathComponent("captured-bootstrap.py")
        try FileManager.default.createDirectory(at: fakeHome, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: siteDir, withIntermediateDirectories: true)

        let sshDir = fakeHome.appendingPathComponent(".ssh", isDirectory: true)
        try FileManager.default.createDirectory(at: sshDir, withIntermediateDirectories: true)
        try AtomicFileStore.writeAtomically(Data("PRIV".utf8), to: sshDir.appendingPathComponent("id_ed25519"), permissions: 0o600)
        try AtomicFileStore.writeAtomically(Data("ssh-ed25519 AAAA".utf8), to: sshDir.appendingPathComponent("id_ed25519.pub"), permissions: 0o600)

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

        let tokenJSON = #"{"token":"e2e-sniper-tok","refresh_token":"e2e-sniper-rt","client_id":"cid"}"#
        try AtomicFileStore.writeAtomically(
            try JSONEncoder().encode(["google-colab-cli::oauth_token": tokenJSON]),
            to: keyringFile,
            permissions: 0o600
        )

        // Start a real loopback HTTP server on 127.0.0.1:0 simulating /tun/m/assign, /tun/m/assignments, /tun/m/ccu-info
        let serverScript = dir.appendingPathComponent("loopback-colab-http.py")
        try writeExecutable(
            """
            #!\(py.path)
            import json, os, threading
            from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

            STATE_PATH = "\(serverStateFile.path)"
            PORT_PATH = "\(portFile.path)"
            LOCK = threading.Lock()

            def load_state():
                with open(STATE_PATH, "r", encoding="utf-8") as fh:
                    return json.load(fh)

            def save_state(st):
                with open(STATE_PATH, "w", encoding="utf-8") as fh:
                    json.dump(st, fh)

            class Handler(BaseHTTPRequestHandler):
                protocol_version = "HTTP/1.1"
                def log_message(self, *_args):
                    pass
                def do_POST(self):
                    length = int(self.headers.get("Content-Length") or 0)
                    raw = self.rfile.read(length) if length > 0 else b"{}"
                    req = json.loads(raw.decode("utf-8") or "{}")
                    with LOCK:
                        st = load_state()
                        st["connections"].append(self.client_address[1])
                        step = st.get("step", 0)
                        st["step"] = step + 1
                        if step == 0:
                            save_state(st)
                            body = json.dumps({"error": "capacity_unavailable"}).encode("utf-8")
                            self.send_response(503)
                            self.send_header("Content-Length", str(len(body)))
                            self.end_headers()
                            self.wfile.write(body)
                            return
                        if step == 1:
                            save_state(st)
                            body = json.dumps({"code": "RATE_LIMIT_EXCEEDED"}).encode("utf-8")
                            self.send_response(429)
                            self.send_header("Retry-After", "33")
                            self.send_header("Content-Length", str(len(body)))
                            self.end_headers()
                            self.wfile.write(body)
                            return
                        # Step 2: create ghost assignment on server then return 502 Bad Gateway
                        accel = req.get("accelerator", "L4")
                        st["assignments"].append({
                            "endpoint": "m-s-e2e-ghost-l4",
                            "accelerator": accel,
                            "variant": "GPU",
                            "machineShape": "STANDARD",
                            "runtimeProxyInfo": {"token": "rt-e2e", "tokenExpiresInSeconds": 3600, "url": "https://rt.e2e"}
                        })
                        save_state(st)
                        body = b"Bad Gateway"
                        self.send_response(502)
                        self.send_header("Content-Length", str(len(body)))
                        self.end_headers()
                        self.wfile.write(body)
                def do_GET(self):
                    with LOCK:
                        st = load_state()
                        if self.path.startswith("/tun/m/assignments"):
                            body = json.dumps({"assignments": st["assignments"]}).encode("utf-8")
                        elif self.path.startswith("/tun/m/ccu-info"):
                            body = json.dumps({"currentBalance": 42.5, "consumptionRateHourly": 4.8, "assignmentsCount": len(st["assignments"])}).encode("utf-8")
                        else:
                            body = b"{}"
                        self.send_response(200)
                        self.send_header("Content-Length", str(len(body)))
                        self.end_headers()
                        self.wfile.write(body)

            srv = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
            with open(PORT_PATH, "w", encoding="utf-8") as fh:
                fh.write(str(srv.server_address[1]))
            srv.serve_forever()
            """,
            at: serverScript
        )

        let initialSrvState: [String: Any] = ["step": 0, "assignments": [], "connections": []]
        try AtomicFileStore.writeAtomically(
            try JSONSerialization.data(withJSONObject: initialSrvState),
            to: serverStateFile,
            permissions: 0o600
        )

        let serverProc = try StreamingProcessSession.launch(
            configuration: StreamingProcessConfiguration(executable: py, arguments: [serverScript.path])
        )
        defer { serverProc.terminate(gracePeriodMs: 200) }

        var boundPort = 0
        let portDeadline = Date().addingTimeInterval(5.0)
        while Date() < portDeadline {
            if let raw = try? String(contentsOf: portFile, encoding: .utf8),
               let p = Int(raw.trimmingCharacters(in: .whitespacesAndNewlines)),
               p > 0
            {
                boundPort = p
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(boundPort > 0)

        // Install pure-stdlib colab_cli talking to the real 127.0.0.1:<boundPort> Keep-Alive HTTP server
        let colabPkg = siteDir.appendingPathComponent("colab_cli", isDirectory: true)
        let googleAuth = siteDir.appendingPathComponent("google/oauth2", isDirectory: true)
        let googleTransport = siteDir.appendingPathComponent("google/auth/transport", isDirectory: true)
        try FileManager.default.createDirectory(at: colabPkg, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: googleAuth, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: googleTransport, withIntermediateDirectories: true)
        for initURL in [
            colabPkg.appendingPathComponent("__init__.py"),
            siteDir.appendingPathComponent("google/__init__.py"),
            siteDir.appendingPathComponent("google/auth/__init__.py"),
            googleAuth.appendingPathComponent("__init__.py"),
            googleTransport.appendingPathComponent("__init__.py"),
        ] {
            try AtomicFileStore.writeAtomically(Data("".utf8), to: initURL, permissions: 0o600)
        }
        try AtomicFileStore.writeAtomically(
            Data("""
            import json
            class Credentials:
                def __init__(self, info):
                    self.token = info.get("token", "t")
                    self.refresh_token = info.get("refresh_token", "rt")
                    self.expired = False
                    self._info = dict(info)
                @classmethod
                def from_authorized_user_info(cls, info, scopes=None): return cls(info)
                def to_json(self): return json.dumps(self._info)
            """.utf8),
            to: googleAuth.appendingPathComponent("credentials.py"),
            permissions: 0o600
        )
        try AtomicFileStore.writeAtomically(
            Data("""
            import http.client
            class Request: pass
            class AuthorizedSession:
                def __init__(self, creds):
                    self.credentials = creds
                    self.conn = http.client.HTTPConnection("127.0.0.1", \(boundPort), timeout=10)
            """.utf8),
            to: googleTransport.appendingPathComponent("requests.py"),
            permissions: 0o600
        )
        try AtomicFileStore.writeAtomically(
            Data("""
            def get_status_code(exc):
                r = getattr(exc, "response", None)
                return getattr(r, "status_code", None)
            """.utf8),
            to: colabPkg.appendingPathComponent("utils.py"),
            permissions: 0o600
        )
        try AtomicFileStore.writeAtomically(
            Data("""
            import json, os
            class SessionState:
                def __init__(self, name, token, url, endpoint, token_expires_at=None, variant="DEFAULT", accelerator="NONE", machine_shape="STANDARD"):
                    self.name = name; self.token = token; self.url = url; self.endpoint = endpoint
                    self.token_expires_at = token_expires_at; self.variant = variant
                    self.accelerator = accelerator; self.machine_shape = machine_shape
                def to_dict(self):
                    exp = self.token_expires_at.isoformat() if hasattr(self.token_expires_at, "isoformat") else self.token_expires_at
                    return {"name": self.name, "token": self.token, "url": self.url, "endpoint": self.endpoint, "token_expires_at": exp, "variant": self.variant, "accelerator": self.accelerator, "machine_shape": self.machine_shape}
            class StateStore:
                def __init__(self, path=None):
                    self.path = path
                    os.makedirs(os.path.dirname(self.path), exist_ok=True)
                def _load(self):
                    if not os.path.exists(self.path): return {}
                    with open(self.path, "r", encoding="utf-8") as fh:
                        txt = fh.read().strip()
                    return {k: SessionState(**v) for k, v in json.loads(txt).items()} if txt else {}
                def _save(self, d):
                    with open(self.path, "w", encoding="utf-8") as fh:
                        json.dump({k: v.to_dict() for k, v in d.items()}, fh, indent=2)
                def add(self, s):
                    d = self._load(); d[s.name] = s; self._save(d)
                def list(self): return self._load()
                def remove(self, name):
                    d = self._load()
                    if name in d: del d[name]; self._save(d)
            """.utf8),
            to: colabPkg.appendingPathComponent("state.py"),
            permissions: 0o600
        )
        try AtomicFileStore.writeAtomically(
            Data("""
            import json
            from datetime import datetime, timedelta, timezone
            from enum import Enum
            class Accelerator(str, Enum):
                NONE = "NONE"; G4 = "G4"; T4 = "T4"; L4 = "L4"; A100 = "A100"; H100 = "H100"
            class Variant(str, Enum):
                DEFAULT = "DEFAULT"; GPU = "GPU"; TPU = "TPU"
            class AssignmentVariant(int, Enum):
                DEFAULT = 0; GPU = 1; TPU = 2
            class Shape(int, Enum):
                STANDARD = 0; HIGH_RAM = 1
            HIGH_MEM_ONLY_ACCELERATORS = frozenset({Accelerator.L4})
            def resolve_assign_shape(accelerator, *, high_mem=False):
                if not high_mem or accelerator in HIGH_MEM_ONLY_ACCELERATORS: return None
                return Shape.HIGH_RAM
            class Prod:
                domain = "http://127.0.0.1:\(boundPort)"
                api = "http://127.0.0.1:\(boundPort)"
            class RuntimeProxyInfo:
                def __init__(self, d):
                    self.token = d["token"]; self.url = d["url"]; self.token_expires_in_seconds = d["tokenExpiresInSeconds"]
                def expires_at(self):
                    return datetime.now(timezone.utc) + timedelta(seconds=self.token_expires_in_seconds)
            class ListedAssignment:
                def __init__(self, d):
                    self.endpoint = d["endpoint"]
                    self.accelerator = Accelerator(d["accelerator"])
                    self.variant = AssignmentVariant[d["variant"]]
                    self.machine_shape = Shape[d["machineShape"]]
                    self.runtime_proxy_info = RuntimeProxyInfo(d["runtimeProxyInfo"])
            class PostAssignmentResponse: pass
            class ConsumptionUserInfo:
                def __init__(self, count): self.assignments_count = count
            class _Resp:
                def __init__(self, status_code, headers, text):
                    self.status_code = status_code; self.headers = headers; self.text = text
            class ColabRequestError(Exception):
                def __init__(self, message, request=None, response=None, response_body=None):
                    super().__init__(message); self.response = response; self.response_body = response_body
            class TooManyAssignmentsError(Exception): pass
            class Client:
                def __init__(self, env, session, logger=None):
                    self.env = env; self.session = session
                def _req(self, method, path, payload=None):
                    headers = {"Content-Type": "application/json"} if payload is not None else {}
                    body = json.dumps(payload).encode("utf-8") if payload is not None else None
                    self.session.conn.request(method, path, body=body, headers=headers)
                    resp = self.session.conn.getresponse()
                    raw = resp.read().decode("utf-8", errors="replace")
                    hdrs = {k: v for k, v in resp.getheaders()}
                    if resp.status >= 400:
                        raise ColabRequestError("err", response=_Resp(resp.status, hdrs, raw), response_body=raw)
                    return json.loads(raw) if raw else {}
                def assign(self, _nbh, variant=None, accelerator=None, shape=None):
                    return self._req("POST", "/tun/m/assign", {"accelerator": accelerator.value if accelerator else "L4"})
                def list_assignments(self):
                    data = self._req("GET", "/tun/m/assignments")
                    return [ListedAssignment(row) for row in data.get("assignments", [])]
                def get_consumption_user_info(self):
                    data = self._req("GET", "/tun/m/ccu-info")
                    return ConsumptionUserInfo(int(data["assignmentsCount"]))
            """.utf8),
            to: colabPkg.appendingPathComponent("client.py"),
            permissions: 0o600
        )

        let fakeColab = dir.appendingPathComponent("colab")
        try writeExecutable(
            """
            #!\(py.path)
            import json, sys
            args = sys.argv[1:]
            if "whoami" in args:
                print("sniper-e2e@example.com")
                sys.exit(0)
            if "exec" in args:
                with open("\(execArgvLog.path)", "a", encoding="utf-8") as fh:
                    fh.write(json.dumps(args) + "\\n")
                src = sys.stdin.read()
                with open("\(capturedScriptFile.path)", "w", encoding="utf-8") as fh:
                    fh.write(src)
                print("HIMALAYA_VRAM_MIB:24576")
                print('HIMALAYA_WORKLOAD_PROGRESS:{"stage":"installingWatchdog","fraction":0.2}')
                print('HIMALAYA_WORKLOAD_PROGRESS:{"stage":"healthChecking","fraction":1.0}')
                sys.exit(0)
            sys.exit(2)
            """,
            at: fakeColab
        )
        try writeProxyGuardColabShims(in: siteDir, fakeColab: fakeColab, includeClientStub: false)

        let paths = AppSupportPaths(rootURL: appSupportRoot)
        let baseEnv: [String: String] = [
            "PATH": "/usr/bin:/bin",
            "PYTHONPATH": siteDir.path,
            "FAKE_KEYRING_PATH": keyringFile.path
        ]
        let service = LiveComputeBackendService(
            proxyConfigProvider: { ProxyConfig(routingMode: .direct) },
            logCenter: nil,
            appSupportPaths: paths,
            homeDirectoryURL: fakeHome,
            baseEnvironmentProvider: { baseEnv },
            customColabPath: fakeColab.path
        )
        let acct = try #require(try await service.adoptActiveKeyringAccount())
        let activityMgr = SystemActivityAssertionManager()
        activityMgr.updateActivity(mode: .preventAppNapAndIdleSleep, reason: "E2ESniperWindow")
        #expect(activityMgr.currentMode == .preventAppNapAndIdleSleep)

        let l4Request = ComputeAllocationRequest(
            accountID: acct.id,
            sessionName: "e2e-l4-sniper",
            accelerator: .l4,
            requestHighMem: false,
            require80GB: false
        )
        #expect(l4Request.requiresBlockingVRAMProbe == false)

        // Probe 1 -> 503
        await #expect(throws: ComputeBackendError.allocationCapacity503) {
            _ = try await service.allocateSession(request: l4Request)
        }
        // Probe 2 -> 429 Retry-After: 33
        await #expect(throws: ComputeBackendError.assignRateLimit429(retryAfterSeconds: 33)) {
            _ = try await service.allocateSession(request: l4Request)
        }
        // Probe 3 -> 502 after creating ghost session -> reconciled & claimed into StateStore without calling `colab exec nvidia-smi`!
        let alloc = try await service.allocateSession(request: l4Request)
        #expect(alloc.endpoint == "m-s-e2e-ghost-l4")
        #expect(alloc.measuredVRAMGB == ColabAccelerator.l4.usableVRAMGiB)
        #expect(!FileManager.default.fileExists(atPath: execArgvLog.path))

        // Verify Keep-Alive HTTP connection reuse on the loopback server (same client port across requests!)
        let srvSnapshot = try #require(try JSONSerialization.jsonObject(with: try AtomicFileStore.readData(at: serverStateFile)) as? [String: Any])
        let clientPorts = (srvSnapshot["connections"] as? [NSNumber])?.map(\.intValue) ?? []
        #expect(clientPorts.count == 3)
        #expect(Set(clientPorts).count == 1, "Persistent AuthorizedSession must reuse a single Keep-Alive TCP socket")

        // Bootstrap with overnight maxRunMinutesOverride=1440 and capture HIMALAYA_VRAM_MIB backfill
        let observedVRAM = OSAllocatedUnfairLock<[Double]>(initialState: [])
        var draft = ComputeDraftConfig.defaultConfig(for: .llm)
        draft.accelerator = .l4
        draft.require80GB = false
        try await service.bootstrapWorkload(
            accountID: acct.id,
            sessionName: alloc.sessionName,
            config: draft,
            maxRunMinutesOverride: 1440
        ) { progress in
            if let vram = progress.measuredVRAMGB {
                observedVRAM.withLock { $0.append(vram) }
            }
        }
        #expect(observedVRAM.withLock { $0 } == [24.0])
        let script = String(decoding: try AtomicFileStore.readData(at: capturedScriptFile), as: UTF8.self)
        let decodedSwapd = decodeEmbeddedSwapdScript(from: script)
        #expect(decodedSwapd.contains("MAX_RUN_SECONDS = 86400"))

        activityMgr.updateActivity(mode: .none, reason: "E2EDone")
        await service.shutdownLocalSubprocessesOnly()
    }

    // MARK: - E2E 4: Dual-Channel Live Service Passthrough (SSH Failure/Timeout Diagnostics + Session-Lifetime Cloudflare)

    @Test("E2E 04. LiveComputeBackendService surfaces 4KB SSH exit/timeout diagnostics and opens session-lifetime Cloudflare independently of SSH")
    func dualChannelDiagnosticsAndSessionLifetimeCloudflareE2E() async throws {
        let dir = try makeTempDir("dual-channel-e2e")
        defer { try? FileManager.default.removeItem(at: dir) }

        let py = try python3URL()
        let fakeHome = dir.appendingPathComponent("home", isDirectory: true)
        let appSupportRoot = dir.appendingPathComponent("app-support", isDirectory: true)
        let siteDir = dir.appendingPathComponent("site", isDirectory: true)
        let keyringFile = dir.appendingPathComponent("keyring.json")
        let sshModeFile = dir.appendingPathComponent("ssh-mode.txt")
        let cfModeFile = dir.appendingPathComponent("cf-mode.txt")
        let capturedCFScript = dir.appendingPathComponent("cf-e2e.py")
        let syntheticE2EHome = "/" + "Users" + "/e2euser"
        try FileManager.default.createDirectory(at: fakeHome, withIntermediateDirectories: true)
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

        let tokenA = #"{"token":"acc-e2e","refresh_token":"rt-e2e","client_id":"cid"}"#
        try AtomicFileStore.writeAtomically(
            try JSONEncoder().encode([
                "google-colab-cli::oauth_token": tokenA,
                "dev.himalaya.colab.slot::acct-e2e": tokenA
            ]),
            to: keyringFile,
            permissions: 0o600
        )

        let padZ = String(repeating: "Z", count: 130)
        let padW = String(repeating: "W", count: 130)
        let fakeSSH = dir.appendingPathComponent("fake-ssh-e2e")
        try writeExecutable(
            """
            #!/bin/sh
            trap 'exit 0' TERM
            mode=$(cat "\(sshModeFile.path)")
            if [ "$mode" = "exit255" ]; then
                printf 'OpenSSH handshake failed for \(syntheticE2EHome)/.ssh/id_ed25519\\n' >&2
                printf 'Bearer ya29.E2ESecretOAuthToken1234567890\\n' >&2
                printf 'verbose trace frame \(padZ)\\n' >&2
                printf 'verbose trace frame \(padZ)\\n' >&2
                printf 'kex_exchange_identification: Connection closed by remote host\\n' >&2
                exit 255
            fi
            if [ "$mode" = "timeout" ]; then
                printf 'debug1: Executing proxy command: proxy_guard.py ssh --proxy-mode -s e2e-sess\\n' >&2
                printf 'handshake wait detail \(padW)\\n' >&2
                printf 'handshake wait detail \(padW)\\n' >&2
                printf 'waiting for Colab WebSocket tunnel readiness\\n' >&2
                sleep 30
                exit 0
            fi
            exit 1
            """,
            at: fakeSSH
        )

        let fakeColab = dir.appendingPathComponent("colab")
        try writeExecutable(
            """
            #!\(py.path)
            import ast, sys
            args = sys.argv[1:]
            if "whoami" in args:
                print("dual-e2e@example.com")
                sys.exit(0)
            if "exec" in args:
                script = sys.stdin.read()
                compile(ast.parse(script), "<cf-e2e>", "exec")
                with open("\(capturedCFScript.path)", "w", encoding="utf-8") as fh:
                    fh.write(script)
                mode = open("\(cfModeFile.path)", "r", encoding="utf-8").read().strip()
                if mode == "ok":
                    print("HIMALAYA_CF_URL:https://e2e-always-on-99.trycloudflare.com")
                    sys.exit(0)
                sys.stderr.write(
                    "HIMALAYA_CF_ERROR: cloudflared exited with code 1\\n"
                    "ERR failed with --token eyJhIjoiRTJFQ0ZUb2tlblNlY3JldDk5OTk5In0= at \(syntheticE2EHome)/cf\\n"
                    + ("ERR cloudflared retry context " + ("Q" * 130) + "\\n") * 2
                    + "ERR edge registration rejected\\n"
                )
                sys.stderr.flush()
                sys.exit(1)
            sys.exit(2)
            """,
            at: fakeColab
        )
        try writeProxyGuardColabShims(in: siteDir, fakeColab: fakeColab, includeClientStub: true)

        let paths = AppSupportPaths(rootURL: appSupportRoot)
        try paths.ensureBaseDirectories()
        let baseEnv: [String: String] = [
            "PATH": "/usr/bin:/bin",
            "PYTHONPATH": siteDir.path,
            "FAKE_KEYRING_PATH": keyringFile.path
        ]
        let logCenter = AppLogCenter(capacity: 500)
        let service = LiveComputeBackendService(
            proxyConfigProvider: { ProxyConfig(routingMode: .direct) },
            logCenter: logCenter,
            appSupportPaths: paths,
            homeDirectoryURL: fakeHome,
            baseEnvironmentProvider: { baseEnv },
            customColabPath: fakeColab.path,
            sshExecutableURL: fakeSSH,
            // 1s (reported as seconds == 1): slack for a loaded CI host so the fake ssh exit-255 is observed before the grace window ends.
            tunnelStartupGracePeriod: .milliseconds(1000)
        )
        let acct = try #require(try await service.adoptActiveKeyringAccount())

        // 1. Local SSH fails with exit 255 -> LiveComputeBackendService surfaces .sshTunnelFailed with >240 chars redacted detail
        let port1 = try reserveFreeLoopbackPort()
        try Data("exit255".utf8).write(to: sshModeFile)
        do {
            _ = try await service.openLocalTunnel(
                accountID: acct.id,
                sessionName: "e2e-sess",
                endpoint: "m-s-e2e-dual-1",
                localPort: port1,
                remotePort: 8000
            )
            Issue.record("Expected .sshTunnelFailed on SSH exit 255")
        } catch let err as ComputeBackendError {
            guard case .sshTunnelFailed(let exitCode, let detail) = err else {
                Issue.record("Expected .sshTunnelFailed, got \(err)")
                return
            }
            #expect(exitCode == 255)
            let text = try #require(detail)
            #expect(text.count > 240)
            #expect(text.contains("kex_exchange_identification"))
            #expect(!text.contains("ya29.E2ESecretOAuthToken1234567890"))
            #expect(!text.contains(syntheticE2EHome))
        }

        // 2. Even with NO local SSH tunnel open, Cloudflare exposure in session-lifetime mode (exposureMinutes: 0) succeeds cleanly
        try Data("ok".utf8).write(to: cfModeFile)
        let cfHandle = try await service.openCloudflareExposure(
            accountID: acct.id,
            sessionName: "e2e-sess",
            remotePort: 8000,
            exposureMinutes: 0
        )
        #expect(cfHandle.publicURL.absoluteString == "https://e2e-always-on-99.trycloudflare.com")
        #expect(cfHandle.expiresAt == nil)
        #expect(cfHandle.isSessionLifetime == true)
        let cfScript = String(decoding: try AtomicFileStore.readData(at: capturedCFScript), as: UTF8.self)
        #expect(!cfScript.contains("timer_code"))
        #expect(!cfScript.contains("EXPOSURE_SECONDS"))
        #expect(!cfScript.contains("CF_TUNNEL_TOKEN"))
        #expect(!cfScript.contains("TUNNEL_TOKEN"))

        // 3. Local SSH timeout (non-proxy) -> .tunnelStartupTimedOut with >240 chars detail
        let port2 = try reserveFreeLoopbackPort()
        try Data("timeout".utf8).write(to: sshModeFile)
        do {
            _ = try await service.openLocalTunnel(
                accountID: acct.id,
                sessionName: "e2e-sess",
                endpoint: "m-s-e2e-dual-2",
                localPort: port2,
                remotePort: 8000
            )
            Issue.record("Expected .tunnelStartupTimedOut on SSH timeout")
        } catch let err as ComputeBackendError {
            guard case .tunnelStartupTimedOut(let seconds, let detail) = err else {
                Issue.record("Expected .tunnelStartupTimedOut, got \(err)")
                return
            }
            #expect(seconds == 1)
            let text = try #require(detail)
            #expect(text.count > 240)
            #expect(text.contains("waiting for Colab WebSocket tunnel readiness"))
        }

        // 4. Cloudflare failure -> .cloudflareTunnelFailed with sanitized log tail & zero token leakage
        let e2eCFToken = "eyJhIjoiRTJFQ0ZUb2tlblNlY3JldDk5OTk5In0="
        try Data("fail".utf8).write(to: cfModeFile)
        do {
            _ = try await service.openCloudflareExposure(
                accountID: acct.id,
                sessionName: "e2e-sess",
                remotePort: 8000,
                exposureMinutes: 0
            )
            Issue.record("Expected .cloudflareTunnelFailed on cloudflared crash")
        } catch let err as ComputeBackendError {
            guard case .cloudflareTunnelFailed(let detail) = err else {
                Issue.record("Expected .cloudflareTunnelFailed, got \(err)")
                return
            }
            let text = try #require(detail)
            #expect(text.count > 240)
            #expect(text.contains("edge registration rejected"))
            #expect(!text.contains(e2eCFToken))
            #expect(!text.contains(syntheticE2EHome))
        }

        await service.shutdownLocalSubprocessesOnly()
    }

    @Test("E2E in-place model hot-swap: LiveComputeBackendService preserves watchdog & propagates monotonic oldServerStopped, and CodingAgentConfigManager rebinds modelAlias on disk with identical endpoint URL")
    func endToEndModelHotSwapAndCodingAgentRebind() async throws {
        let dir = try makeTempDir("hotswap-e2e")
        defer { try? FileManager.default.removeItem(at: dir) }

        let binDir = dir.appendingPathComponent("bin", isDirectory: true)
        let homeDir = dir.appendingPathComponent("home", isDirectory: true)
        let siteDir = dir.appendingPathComponent("site", isDirectory: true)
        let appSupportDir = dir.appendingPathComponent("app-support", isDirectory: true)
        let keyringFile = dir.appendingPathComponent("keyring.json", isDirectory: false)
        let capturedScript = dir.appendingPathComponent("captured_hotswap.py", isDirectory: false)
        try FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: homeDir, withIntermediateDirectories: true)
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

        let tokenA = #"{"token":"acc-swap","refresh_token":"rt-swap","client_id":"cid"}"#
        try AtomicFileStore.writeAtomically(
            try JSONEncoder().encode([
                "google-colab-cli::oauth_token": tokenA,
                "dev.himalaya.colab.slot::acct-swap": tokenA
            ]),
            to: keyringFile,
            permissions: 0o600
        )

        // Fake installed coding agent CLIs (codex + opencode)
        for cli in [CodingAgentKind.codex, CodingAgentKind.opencode] {
            let cliURL = binDir.appendingPathComponent(cli.cliExecutableName, isDirectory: false)
            try writeExecutable("#!/bin/sh\nexit 0\n", at: cliURL)
        }

        let pyURL = try python3URL()
        let fakeColab = binDir.appendingPathComponent("colab", isDirectory: false)
        try writeExecutable(
            """
            #!\(pyURL.path)
            import ast, json, sys
            args = sys.argv[1:]
            if "whoami" in args:
                print("swap-e2e@example.com")
                sys.exit(0)
            if "exec" in args:
                script = sys.stdin.read()
                compile(ast.parse(script), "<hotswap-e2e>", "exec")
                with open("\(capturedScript.path)", "w", encoding="utf-8") as fh:
                    fh.write(script)
                print("HIMALAYA_WORKLOAD_PROGRESS:" + json.dumps({"stage": "pullingModel", "fraction": 0.42, "downloaded_gb": 8.4, "total_gb": 20.0, "old_server_stopped": False}), flush=True)
                print("HIMALAYA_WORKLOAD_PROGRESS:" + json.dumps({"stage": "startingServer", "fraction": 0.80, "old_server_stopped": True}), flush=True)
                print("HIMALAYA_WORKLOAD_PROGRESS:" + json.dumps({"stage": "healthChecking", "fraction": 1.0, "old_server_stopped": False}), flush=True)
                sys.exit(0)
            sys.exit(2)
            """,
            at: fakeColab
        )
        try writeProxyGuardColabShims(in: siteDir, fakeColab: fakeColab, includeClientStub: true)

        let paths = AppSupportPaths(rootURL: appSupportDir)
        try paths.ensureBaseDirectories()
        let baseEnv: [String: String] = [
            "PATH": "/usr/bin:/bin",
            "PYTHONPATH": siteDir.path,
            "FAKE_KEYRING_PATH": keyringFile.path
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

        var initialConfig = ComputeDraftConfig.defaultConfig(for: .llm)
        initialConfig.accelerator = .a100
        initialConfig.require80GB = true
        initialConfig.modelID = "qwen3-32b"
        initialConfig.localPort = 8000

        // 1. Bind Coding Agents initially to Qwen3-32B on localhost:8000
        let agentManager = CodingAgentConfigManager(
            appSupportPaths: paths,
            homeDirectoryURL: homeDir,
            cliSearchPaths: [binDir.path],
            logCenter: nil
        )
        let initialDescriptor = CodingAgentEndpointDescriptor.make(
            endpointID: "m-s-e2e-hotswap-1",
            localPort: 8000,
            config: initialConfig,
            modelSpec: ComputeModelCatalog.model(id: "qwen3-32b"),
            measuredVRAMGB: 80.0
        )
        let initialStatuses = await agentManager.importBindings(
            agents: [.codex, .opencode],
            descriptor: initialDescriptor
        )
        #expect(initialStatuses[.codex]?.phase == .imported)
        #expect(initialStatuses[.codex]?.modelAlias == "himalaya-qwen3-32b")
        #expect(initialStatuses[.opencode]?.phase == .imported)
        #expect(initialStatuses[.opencode]?.modelAlias == "himalaya-qwen3-32b")

        // 2. Plan & execute in-place hot-swap to Qwen2.5-14B Q8_0 with preserveWatchdogDeadline: true
        let swapTarget = ComputeModelSwapTarget(
            recipe: .llm,
            modelID: "qwen25-14b",
            quantization: .q8_0,
            displayName: "Qwen2.5-14B"
        )
        let verdict = ComputeModelSwapPlanner.evaluate(
            target: swapTarget,
            activeConfig: initialConfig,
            activeMeasuredVRAMGB: 80.0,
            hasHFToken: true
        )
        #expect(verdict.isAllowed)

        var swapMachine = ColabModelSwapMachine()
        let startEffects = swapMachine.transition(
            .startSwap(
                runID: 1,
                target: swapTarget,
                previousConfig: initialConfig,
                pipelineIsRunning: true
            )
        )
        #expect(startEffects.count == 1)
        let swapID = swapMachine.activeSwapID

        let swappedConfig = swapTarget.applying(to: initialConfig)
        let capturedProgress = OSAllocatedUnfairLock<[ComputeWorkloadProgress]>(initialState: [])
        try await service.bootstrapWorkload(
            accountID: acct.id,
            sessionName: "e2e-swap-session",
            config: swappedConfig,
            maxRunMinutesOverride: nil,
            preserveWatchdogDeadline: true
        ) { progress in
            capturedProgress.withLock { $0.append(progress) }
        }

        let updates = capturedProgress.withLock { $0 }
        #expect(updates.count >= 3)
        #expect(updates.first?.oldServerStopped == false)
        // Monotonic oldServerStopped propagation even when remote final line omits/resets false
        let firstStoppedIdx = try #require(updates.firstIndex(where: { $0.oldServerStopped }))
        for idx in firstStoppedIdx..<updates.count {
            #expect(updates[idx].oldServerStopped == true)
            let stage: ColabModelSwapMachine.Stage = switch updates[idx].stage {
            case .installingWatchdog, .pullingModel: .downloading
            case .startingServer: .restartingServer
            case .healthChecking: .healthChecking
            }
            _ = swapMachine.transition(.progressUpdated(runID: 1, swapID: swapID, stage: stage, oldServerStopped: updates[idx].oldServerStopped))
        }

        let payloadScript = String(decoding: try AtomicFileStore.readData(at: capturedScript), as: UTF8.self)
        let decodedPayload = decodeEmbeddedSwapdScript(from: payloadScript)
        #expect(decodedPayload.contains("PRESERVE_WATCHDOG_DEADLINE = True"))

        let doneEffects = swapMachine.transition(.swapSucceeded(runID: 1, swapID: swapID))
        #expect(doneEffects.contains(.rebindCodingAgents(runID: 1)))

        // 3. Rebind Coding Agents on disk with the swapped modelAlias while endpoint URL stays identical
        let swappedDescriptor = CodingAgentEndpointDescriptor.make(
            endpointID: "m-s-e2e-hotswap-1",
            localPort: 8000,
            config: swappedConfig,
            modelSpec: ComputeModelCatalog.model(id: "qwen25-14b"),
            measuredVRAMGB: 80.0
        )
        #expect(swappedDescriptor.openAIBaseURL == initialDescriptor.openAIBaseURL)
        #expect(swappedDescriptor.modelAlias == "himalaya-qwen25-14b")

        let reboundStatuses = await agentManager.importBindings(
            agents: [.codex, .opencode],
            descriptor: swappedDescriptor
        )
        #expect(reboundStatuses[.codex]?.phase == .imported)
        #expect(reboundStatuses[.codex]?.modelAlias == "himalaya-qwen25-14b")
        #expect(reboundStatuses[.opencode]?.phase == .imported)
        #expect(reboundStatuses[.opencode]?.modelAlias == "himalaya-qwen25-14b")

        // Verify real Codex himalaya.config.toml & OpenCode opencode.json on disk reflect the new model alias
        let codexProfileURL = homeDir.appendingPathComponent(".codex/himalaya.config.toml", isDirectory: false)
        let codexProfile = String(decoding: try AtomicFileStore.readData(at: codexProfileURL), as: UTF8.self)
        #expect(codexProfile.contains("himalaya-qwen25-14b"))
        #expect(!codexProfile.contains("himalaya-qwen3-32b"))

        let openCodeURL = homeDir.appendingPathComponent(".config/opencode/opencode.json", isDirectory: false)
        let openCodeJSON = String(decoding: try AtomicFileStore.readData(at: openCodeURL), as: UTF8.self)
        #expect(openCodeJSON.contains("himalaya-qwen25-14b"))
        #expect(!openCodeJSON.contains("himalaya-qwen3-32b"))

        await service.shutdownLocalSubprocessesOnly()
    }
}
