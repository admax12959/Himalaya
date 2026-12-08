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

    private func reserveFreeLoopbackPort() throws -> Int {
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
                if "HIMALAYA_WORKLOAD_PROGRESS:" in script:
                    print('HIMALAYA_WORKLOAD_PROGRESS:{"stage":"installingWatchdog","fraction":0.2}')
                    print('HIMALAYA_WORKLOAD_PROGRESS:{"stage":"pullingModel","fraction":0.6,"downloaded_gb":12.0,"total_gb":20.0}')
                    print('HIMALAYA_WORKLOAD_PROGRESS:{"stage":"startingServer","fraction":0.9}')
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
        #expect(challenge.authorizationURL.absoluteString.contains("drive.file"))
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

        // 7. Open hardened local SSH tunnel & inspect exact OpenSSH argv
        let localPort = try reserveFreeLoopbackPort()
        let tunnel = try await service.openLocalTunnel(
            accountID: account.id,
            sessionName: alloc.sessionName,
            endpoint: alloc.endpoint,
            localPort: localPort,
            remotePort: 8000
        )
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
}
