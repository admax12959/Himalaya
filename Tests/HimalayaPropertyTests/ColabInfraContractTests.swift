import Darwin
import Foundation
import Network
import os
import Testing
import HimalayaCore
import HimalayaInfra

@Suite("Colab Infra Contract Tests (Phase 2B)", .serialized)
struct ColabInfraContractTests {

    // MARK: - Isolated Harness Helpers

    private func makeTempDir(_ label: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("himalaya-phase2b-\(label)-\(UUID().uuidString)", isDirectory: true)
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
        if let pathEnv = ProcessInfo.processInfo.environment["PATH"] {
            for dir in pathEnv.split(separator: ":") {
                let candidate = URL(fileURLWithPath: String(dir)).appendingPathComponent("python3")
                if FileManager.default.isExecutableFile(atPath: candidate.path) {
                    return candidate
                }
            }
        }
        throw NSError(domain: "ColabInfraContractTests", code: 1, userInfo: [NSLocalizedDescriptionKey: "python3 not found"])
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

    private func waitForFile(_ url: URL, timeoutSeconds: Double = 8.0) async throws -> String {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if FileManager.default.fileExists(atPath: url.path),
               let data = try? Data(contentsOf: url),
               let text = String(data: data, encoding: .utf8),
               !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            {
                return text
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw NSError(domain: "ColabInfraContractTests", code: 2, userInfo: [NSLocalizedDescriptionKey: "Timed out waiting for \(url.lastPathComponent)"])
    }

    private func reserveFreeLoopbackPort() throws -> Int {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw NSError(domain: "ColabInfraContractTests", code: 3)
        }
        defer { _ = Darwin.close(fd) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let bindRC = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRC == 0 else { throw NSError(domain: "ColabInfraContractTests", code: 4) }
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        var bound = sockaddr_in()
        let nameRC = withUnsafeMutablePointer(to: &bound) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.getsockname(fd, sockPtr, &len)
            }
        }
        guard nameRC == 0 else { throw NSError(domain: "ColabInfraContractTests", code: 5) }
        return Int(UInt16(bigEndian: bound.sin_port))
    }

    private func installFakeKeyringModule(in siteDir: URL) throws {
        try FileManager.default.createDirectory(at: siteDir, withIntermediateDirectories: true)
        let code = """
        import json, os

        class PasswordDeleteError(Exception):
            pass

        def _path():
            return os.environ["FAKE_KEYRING_PATH"]

        def _load():
            p = _path()
            if not os.path.exists(p):
                return {}
            with open(p, "r", encoding="utf-8") as fh:
                return json.load(fh)

        def _save(data):
            p = _path()
            os.makedirs(os.path.dirname(p), exist_ok=True)
            with open(p, "w", encoding="utf-8") as fh:
                json.dump(data, fh)

        def get_password(service, username):
            return _load().get(f"{service}::{username}")

        def set_password(service, username, value):
            data = _load()
            data[f"{service}::{username}"] = value
            _save(data)

        def delete_password(service, username):
            data = _load()
            k = f"{service}::{username}"
            if k not in data:
                raise PasswordDeleteError("missing")
            del data[k]
            _save(data)
        """
        try AtomicFileStore.writeAtomically(
            Data(code.utf8),
            to: siteDir.appendingPathComponent("keyring.py"),
            permissions: 0o600
        )
    }

    // MARK: - 1. ColabSlotCoordinator: Serialized Single-Slot Mutex, Legacy Conflict, Rollback & Unadopted Protection

    @Test("01. ColabSlotCoordinator serializes concurrent account slots, enforces legacy token.json fail-closed, rollback-add, and unadopted slot protection")
    func slotCoordinatorSerializationAndSafetyContracts() async throws {
        let dir = try makeTempDir("slot-coord")
        defer { try? FileManager.default.removeItem(at: dir) }

        let py = try python3URL()
        let fakeHome = dir.appendingPathComponent("home", isDirectory: true)
        let appSupportRoot = dir.appendingPathComponent("app-support", isDirectory: true)
        let siteDir = dir.appendingPathComponent("site", isDirectory: true)
        let keyringFile = dir.appendingPathComponent("keyring.json")
        try FileManager.default.createDirectory(at: fakeHome, withIntermediateDirectories: true)
        try installFakeKeyringModule(in: siteDir)

        // Seed native active keyring slot for Account A
        let tokenA = #"{"token":"acc-A-1","refresh_token":"rt-A","client_id":"cid"}"#
        let seeded: [String: String] = ["google-colab-cli::oauth_token": tokenA]
        try AtomicFileStore.writeAtomically(try JSONEncoder().encode(seeded), to: keyringFile, permissions: 0o600)

        let fakeColab = dir.appendingPathComponent("colab")
        try writeExecutable(
            """
            #!\(py.path)
            import json, os, sys
            import keyring

            args = sys.argv[1:]
            cmd = args[-1] if args else ""
            if cmd == "whoami":
                active = keyring.get_password("google-colab-cli", "oauth_token")
                if active:
                    info = json.loads(active)
                    email = "alpha@example.com" if info.get("refresh_token") == "rt-A" else "beta@example.com"
                    print(email)
                    sys.exit(0)
                sys.stderr.write("To authorize colab-cli, visit this URL in any browser:\\n")
                sys.stderr.write("https://accounts.google.com/o/oauth2/auth?client_id=test&scope=colab\\n")
                sys.stderr.flush()
                code = sys.stdin.readline().strip()
                if code == "VALID_BETA_CODE":
                    tok = json.dumps({"token": "acc-B-1", "refresh_token": "rt-B", "client_id": "cid"})
                    keyring.set_password("google-colab-cli", "oauth_token", tok)
                    print("beta@example.com")
                    sys.exit(0)
                sys.stderr.write("invalid_grant\\n")
                sys.exit(1)
            sys.exit(0)
            """,
            at: fakeColab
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
        let coordinator = ColabSlotCoordinator(
            paths: paths,
            proxyConfigProvider: { ProxyConfig(routingMode: .direct) },
            toolchainProvider: { snapshot },
            baseEnvironmentProvider: { baseEnv },
            homeDirectoryURL: fakeHome,
            logCenter: nil
        )

        // 1. Adopt active native keyring account (Account A)
        let adopted = try await coordinator.adoptActiveKeyringAccount()
        let acctA = try #require(adopted)
        #expect(acctA.email == "alpha@example.com")
        #expect(acctA.isActive == true)

        // Verify persisted accounts.json has 0o600 permissions and contains NO token plaintext
        let registryData = try AtomicFileStore.readData(at: coordinator.accountsRegistryURL)
        let registryText = String(decoding: registryData, as: UTF8.self)
        #expect(!registryText.contains("acc-A-1"))
        #expect(!registryText.contains("rt-A"))
        var st = stat()
        #expect(lstat(coordinator.accountsRegistryURL.path, &st) == 0)
        #expect((st.st_mode & 0o777) == 0o600)

        // 2. Legacy token.json present -> beginAccountAuthorization MUST fail closed
        let legacyToken = fakeHome.appendingPathComponent(".config/colab-cli/token.json")
        try AtomicFileStore.writeAtomically(Data(#"{"token":"legacy"}"#.utf8), to: legacyToken, permissions: 0o600)
        do {
            _ = try await coordinator.beginAccountAuthorization(reauthorizingAccountID: nil)
            Issue.record("Expected legacyTokenFileConflict")
        } catch let err as ComputeBackendError {
            #expect(err == .legacyTokenFileConflict)
        }
        try FileManager.default.removeItem(at: legacyToken)

        // 3. Begin OAuth -> Cancel -> rollback-add restores Account A verbatim
        let beginCancel = try await coordinator.beginAccountAuthorization(reauthorizingAccountID: nil)
        #expect(beginCancel.authorizationURL.host == "accounts.google.com")
        await coordinator.cancelAccountAuthorization()
        let keyringAfterCancel = try JSONDecoder().decode([String: String].self, from: AtomicFileStore.readData(at: keyringFile))
        #expect(keyringAfterCancel["google-colab-cli::oauth_token"] == tokenA)
        #expect(keyringAfterCancel["dev.himalaya.colab.slot::__himalaya_pending_add_backup__"] == nil)

        // 4. Begin OAuth -> Complete with VALID_BETA_CODE adds Account B
        _ = try await coordinator.beginAccountAuthorization(reauthorizingAccountID: nil)
        let acctB = try await coordinator.completeAccountAuthorization(
            authorizationCode: "VALID_BETA_CODE",
            reauthorizingAccountID: nil
        )
        #expect(acctB.email == "beta@example.com")
        #expect(acctB.isActive == true)
        #expect(acctB.id != acctA.id)

        // Verify distinct isolated --config state paths
        let stateA = try await coordinator.accountStateFileURL(for: acctA.id)
        let stateB = try await coordinator.accountStateFileURL(for: acctB.id)
        #expect(stateA.path != stateB.path)
        #expect(stateA.lastPathComponent == "colab-state.json")
        #expect(stateB.lastPathComponent == "colab-state.json")

        // 5. Concurrent exclusive slot access MUST serialize (zero overlap across await)
        let timeline = OSAllocatedUnfairLock<[(String, String)]>(initialState: [])
        async let task1: URL = coordinator.withExclusiveAccountSlot(accountID: acctA.id) { url in
            timeline.withLock { $0.append(("enter", "A")) }
            try await Task.sleep(for: .milliseconds(80))
            timeline.withLock { $0.append(("exit", "A")) }
            return url
        }
        async let task2: URL = coordinator.withExclusiveAccountSlot(accountID: acctB.id) { url in
            timeline.withLock { $0.append(("enter", "B")) }
            try await Task.sleep(for: .milliseconds(80))
            timeline.withLock { $0.append(("exit", "B")) }
            return url
        }
        let (resA, resB) = try await (task1, task2)
        #expect(resA == stateA)
        #expect(resB == stateB)
        let events = timeline.withLock { $0 }
        #expect(events.count == 4)
        #expect(events[0].0 == "enter")
        #expect(events[1].0 == "exit")
        #expect(events[0].1 == events[1].1)
        #expect(events[2].0 == "enter")
        #expect(events[3].0 == "exit")
        #expect(events[2].1 == events[3].1)
        #expect(events[0].1 != events[2].1)

        // 6. Overwriting active keyring slot externally with unmanaged token -> switchActiveAccount fails closed
        var mutated = try JSONDecoder().decode([String: String].self, from: AtomicFileStore.readData(at: keyringFile))
        mutated["google-colab-cli::oauth_token"] = #"{"token":"rogue","refresh_token":"rt-rogue","client_id":"cid"}"#
        try AtomicFileStore.writeAtomically(try JSONEncoder().encode(mutated), to: keyringFile, permissions: 0o600)
        do {
            try await coordinator.switchActiveAccount(accountID: acctA.id)
            Issue.record("Expected activeAccountNotAdopted")
        } catch let err as ComputeBackendError {
            #expect(err == .activeAccountNotAdopted)
        }
    }

    // MARK: - 2. Proxy Stripping (.direct / .socks5Only) + PySocks Missing Fail-Closed

    @Test("02. Subprocess environment strips stale host HTTP(S)_PROXY in .direct and .socks5Only, and .socks5Only fails closed when PySocks is missing")
    func proxyEnvironmentStrippingAndPySocksFailClosed() async throws {
        let dir = try makeTempDir("proxy-env")
        defer { try? FileManager.default.removeItem(at: dir) }

        let fakeHome = dir.appendingPathComponent("home", isDirectory: true)
        let poisonedHostEnv: [String: String] = [
            "PATH": "/usr/bin:/bin",
            "HTTP_PROXY": "http://192.0.2.10:8888",
            "http_proxy": "http://192.0.2.10:8888",
            "HTTPS_PROXY": "http://192.0.2.10:8888",
            "https_proxy": "http://192.0.2.10:8888",
            "ALL_PROXY": "socks5h://192.0.2.10:8889",
            "all_proxy": "socks5h://192.0.2.10:8889",
            "NODE_USE_ENV_PROXY": "1"
        ]

        // .direct MUST strip every managed proxy env variable
        let directEnv = try ColabCLIRunner.buildSubprocessEnvironment(
            proxyConfig: ProxyConfig(routingMode: .direct),
            baseEnvironment: poisonedHostEnv,
            homeDirectory: fakeHome
        )
        for key in DirectOriginalEngine.managedProxyEnvironmentKeys {
            #expect(directEnv[key] == nil, "Expected \(key) stripped in .direct mode")
        }
        #expect(directEnv["HOME"] == fakeHome.standardizedFileURL.path)

        // .externalProxy + .socks5Only MUST strip all HTTP(S)_PROXY vars while injecting ALL_PROXY=socks5h://
        let socksOnlyConfig = ProxyConfig(
            routingMode: .externalProxy,
            portMode: .socks5Only,
            host: "127.0.0.1",
            socksPort: 10808
        )
        let socksEnv = try ColabCLIRunner.buildSubprocessEnvironment(
            proxyConfig: socksOnlyConfig,
            baseEnvironment: poisonedHostEnv,
            homeDirectory: fakeHome
        )
        for key in DirectOriginalEngine.httpOnlyProxyEnvironmentKeys {
            #expect(socksEnv[key] == nil, "Expected \(key) stripped in .socks5Only mode")
        }
        #expect(socksEnv["ALL_PROXY"] == "socks5h://127.0.0.1:10808")
        #expect(socksEnv["all_proxy"] == "socks5h://127.0.0.1:10808")

        // Missing PySocks under .socks5Only MUST fail closed before invoking CLI
        let py = try python3URL()
        let fakeColab = dir.appendingPathComponent("colab")
        let invokedFlag = dir.appendingPathComponent("should-not-run.txt")
        try writeExecutable(
            """
            #!/bin/sh
            echo "RAN" > "\(invokedFlag.path)"
            exit 0
            """,
            at: fakeColab
        )
        let paths = AppSupportPaths(rootURL: dir.appendingPathComponent("app-support", isDirectory: true))
        let noPySocksSnapshot = ColabToolchainSnapshot(
            colabExecutableURL: fakeColab,
            cliPythonURL: py,
            pySocksAvailable: false,
            cloudflaredURL: nil
        )
        let coordinator = ColabSlotCoordinator(
            paths: paths,
            proxyConfigProvider: { socksOnlyConfig },
            toolchainProvider: { noPySocksSnapshot },
            homeDirectoryURL: fakeHome,
            logCenter: nil
        )
        let runner = ColabCLIRunner(
            paths: paths,
            slotCoordinator: coordinator,
            secretStore: ComputeSecretStore(paths: paths),
            proxyConfigProvider: { socksOnlyConfig },
            toolchainProvider: { noPySocksSnapshot },
            homeDirectoryURL: fakeHome,
            logCenter: nil
        )

        do {
            _ = try await runner.fetchUsage(accountID: "acct-1")
            Issue.record("Expected socks5MissingPySocks")
        } catch let err as ComputeBackendError {
            #expect(err == .socks5MissingPySocks)
        }
        #expect(!FileManager.default.fileExists(atPath: invokedFlag.path))
    }

    // MARK: - 3. `colab new`: COLAB_CLI_ASSIGN_RETRIES=0, G4/H100 `--high-mem` Strip, Collision Guard, OAuth Kill

    @Test("03. colab new enforces COLAB_CLI_ASSIGN_RETRIES=0, strips --high-mem for G4/H100, prevents session name collision, and SIGKILLs non-interactive OAuth")
    func allocateSessionHardeningAndOAuthKill() async throws {
        let dir = try makeTempDir("alloc-hard")
        defer { try? FileManager.default.removeItem(at: dir) }

        let py = try python3URL()
        let fakeHome = dir.appendingPathComponent("home", isDirectory: true)
        let appSupportRoot = dir.appendingPathComponent("app-support", isDirectory: true)
        let siteDir = dir.appendingPathComponent("site", isDirectory: true)
        let keyringFile = dir.appendingPathComponent("keyring.json")
        let auditFile = dir.appendingPathComponent("alloc-audit.jsonl")
        let oauthTriggerFile = dir.appendingPathComponent("trigger-oauth.flag")
        let grandchildPIDFile = dir.appendingPathComponent("grandchild.pid")
        try FileManager.default.createDirectory(at: fakeHome, withIntermediateDirectories: true)
        try installFakeKeyringModule(in: siteDir)

        let tokenA = #"{"token":"acc-A","refresh_token":"rt-A","client_id":"cid"}"#
        try AtomicFileStore.writeAtomically(
            try JSONEncoder().encode(["google-colab-cli::oauth_token": tokenA]),
            to: keyringFile,
            permissions: 0o600
        )

        let fakeColab = dir.appendingPathComponent("colab")
        let errorModeFile = dir.appendingPathComponent("alloc-error-mode.txt")
        try writeExecutable(
            """
            #!\(py.path)
            import json, os, subprocess, sys, time

            args = sys.argv[1:]
            if os.path.exists("\(oauthTriggerFile.path)") and "new" in args:
                p = subprocess.Popen(["/bin/sleep", "30"])
                with open("\(grandchildPIDFile.path)", "w", encoding="utf-8") as fh:
                    fh.write(str(p.pid))
                sys.stderr.write("To authorize colab-cli, visit this URL in any browser:\\n")
                sys.stderr.flush()
                time.sleep(30)
                sys.exit(0)

            if "whoami" in args:
                print("alloc@example.com")
                sys.exit(0)

            if "new" in args:
                # Real google-colab-cli typer contract: ONLY -s/--session, NEVER --name!
                if "--name" in args:
                    sys.stderr.write("Error: No such option: --name\\n")
                    sys.exit(2)
                if os.path.exists("\(errorModeFile.path)"):
                    with open("\(errorModeFile.path)", "r", encoding="utf-8") as fh:
                        err_mode = fh.read().strip()
                    if err_mode == "412":
                        sys.stderr.write("[colab] Allocation refused (precondition failed).\\n")
                        sys.exit(1)
                    if err_mode == "400":
                        sys.stderr.write("[colab] Backend rejected accelerator 'H100'.\\n")
                        sys.exit(1)
                cfg_path = args[args.index("--config") + 1]
                s_idx = args.index("-s") if "-s" in args else args.index("--session")
                name = args[s_idx + 1]
                with open("\(auditFile.path)", "a", encoding="utf-8") as fh:
                    fh.write(json.dumps({
                        "argv": args,
                        "retries": os.environ.get("COLAB_CLI_ASSIGN_RETRIES")
                    }) + "\\n")
                ep = f"m-s-ep-{name}"
                # Real StateStore top-level schema: { "<name>": { "name", "token", "url", "endpoint" } }
                data = {}
                if os.path.exists(cfg_path):
                    with open(cfg_path, "r", encoding="utf-8") as fh:
                        data = json.load(fh)
                data[name] = {"name": name, "endpoint": ep, "token": "tok-1", "url": "https://rt.example"}
                with open(cfg_path, "w", encoding="utf-8") as fh:
                    json.dump(data, fh)
                print(f"[colab] Session '{name}' created ({ep})")
                sys.exit(0)

            if "exec" in args:
                # Real google-colab-cli typer contract: NO positional args / NO `--`, code comes via stdin!
                if "--" in args:
                    sys.stderr.write("Error: Got unexpected extra argument\\n")
                    sys.exit(2)
                code = sys.stdin.read()
                if not code.strip():
                    sys.stderr.write("[colab] Error: No input provided.\\n")
                    sys.exit(1)
                if "nvidia-smi" in code:
                    print("HIMALAYA_VRAM_MIB:81920")
                sys.exit(0)

            sys.exit(2)
            """,
            at: fakeColab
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
        let coordinator = ColabSlotCoordinator(
            paths: paths,
            proxyConfigProvider: { ProxyConfig(routingMode: .direct) },
            toolchainProvider: { snapshot },
            baseEnvironmentProvider: { baseEnv },
            homeDirectoryURL: fakeHome,
            logCenter: nil
        )
        let acct = try #require(try await coordinator.adoptActiveKeyringAccount())
        let runner = ColabCLIRunner(
            paths: paths,
            slotCoordinator: coordinator,
            secretStore: ComputeSecretStore(paths: paths),
            proxyConfigProvider: { ProxyConfig(routingMode: .direct) },
            toolchainProvider: { snapshot },
            baseEnvironmentProvider: { baseEnv },
            homeDirectoryURL: fakeHome,
            logCenter: nil
        )

        // 1. H100 with requestHighMem=true -> MUST NOT pass --high-mem, MUST inject COLAB_CLI_ASSIGN_RETRIES=0
        let h100Res = try await runner.allocateSession(
            request: ComputeAllocationRequest(
                accountID: acct.id,
                sessionName: "llm-run",
                accelerator: .h100,
                requestHighMem: true,
                require80GB: false
            )
        )
        #expect(h100Res.sessionName == "llm-run")
        #expect(h100Res.isHighMem == false)
        #expect(h100Res.measuredVRAMGB == 80.0)

        // 2. G4 requesting same session name "llm-run" -> collision resolved to "llm-run-1", no --high-mem
        let g4Res = try await runner.allocateSession(
            request: ComputeAllocationRequest(
                accountID: acct.id,
                sessionName: "llm-run",
                accelerator: .g4,
                requestHighMem: true,
                require80GB: false
            )
        )
        #expect(g4Res.sessionName == "llm-run-1")
        #expect(g4Res.isHighMem == false)

        // 3. A100 with requestHighMem=true -> DOES pass --high-mem
        let a100Res = try await runner.allocateSession(
            request: ComputeAllocationRequest(
                accountID: acct.id,
                sessionName: "a100-run",
                accelerator: .a100,
                requestHighMem: true,
                require80GB: true
            )
        )
        #expect(a100Res.isHighMem == true)

        let auditLines = String(decoding: try AtomicFileStore.readData(at: auditFile), as: UTF8.self)
            .components(separatedBy: .newlines)
            .filter { !$0.isEmpty }
        #expect(auditLines.count == 3)
        for (idx, line) in auditLines.enumerated() {
            let obj = try #require(try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
            let argv = try #require(obj["argv"] as? [String])
            #expect((obj["retries"] as? String) == "0")
            #expect(argv.contains("-s"))
            #expect(!argv.contains("--name"))
            if idx == 0 || idx == 1 {
                #expect(!argv.contains("--high-mem"))
            } else {
                #expect(argv.contains("--high-mem"))
            }
        }

        // 3b. Real session.py 412/400 error phrasing (without numeric codes) maps accurately
        try AtomicFileStore.writeAtomically(Data("412".utf8), to: errorModeFile, permissions: 0o600)
        do {
            _ = try await runner.allocateSession(
                request: ComputeAllocationRequest(accountID: acct.id, sessionName: "err-412", accelerator: .t4, requestHighMem: false, require80GB: false)
            )
            Issue.record("Expected allocationRefused412")
        } catch let err as ComputeBackendError {
            #expect(err == .allocationRefused412)
        }
        try AtomicFileStore.writeAtomically(Data("400".utf8), to: errorModeFile, permissions: 0o600)
        do {
            _ = try await runner.allocateSession(
                request: ComputeAllocationRequest(accountID: acct.id, sessionName: "err-400", accelerator: .h100, requestHighMem: false, require80GB: false)
            )
            Issue.record("Expected acceleratorRejected400")
        } catch let err as ComputeBackendError {
            #expect(err == .acceleratorRejected400)
        }
        try FileManager.default.removeItem(at: errorModeFile)

        // 4. Non-interactive OAuth prompt during `colab new` -> immediate process-group SIGKILL
        try AtomicFileStore.writeAtomically(Data("1".utf8), to: oauthTriggerFile, permissions: 0o600)
        let t0 = ContinuousClock.now
        do {
            _ = try await runner.allocateSession(
                request: ComputeAllocationRequest(
                    accountID: acct.id,
                    sessionName: "oauth-boom",
                    accelerator: .t4,
                    requestHighMem: false,
                    require80GB: false
                )
            )
            Issue.record("Expected oauthAuthorizationRequired")
        } catch let err as ComputeBackendError {
            #expect(err == .oauthAuthorizationRequired)
        }
        let elapsed = ContinuousClock.now - t0
        #expect(elapsed < .seconds(4))
        let gcText = try await waitForFile(grandchildPIDFile)
        let gcPID = try #require(pid_t(gcText.trimmingCharacters(in: .whitespacesAndNewlines)))
        #expect(await waitUntilPIDDead(gcPID))
    }

    // MARK: - 4. Stop-Locks-Tunnel-First, Cross-Account/Unnamed `[?]` Unassign, and Timeout Unverified

    @Test("04. stopAndVerifySession locks & terminates local SSH tunnel BEFORE unassign, supports cross-account [?] without slot switch, and returns verifiedStopped=false on timeout")
    func stopLocksTunnelFirstAndVerifiesUnassigned() async throws {
        let dir = try makeTempDir("stop-order")
        defer { try? FileManager.default.removeItem(at: dir) }

        let py = try python3URL()
        let fakeHome = dir.appendingPathComponent("home", isDirectory: true)
        let appSupportRoot = dir.appendingPathComponent("app-support", isDirectory: true)
        let siteDir = dir.appendingPathComponent("site", isDirectory: true)
        let keyringFile = dir.appendingPathComponent("keyring.json")
        let orderLog = dir.appendingPathComponent("order.log")
        let keepAliveFlag = dir.appendingPathComponent("still-assigned.flag")
        try FileManager.default.createDirectory(at: fakeHome, withIntermediateDirectories: true)
        try installFakeKeyringModule(in: siteDir)

        // Fake colab_cli + google.oauth2/auth modules for real unassignEndpointBridge execution
        let colabPkg = siteDir.appendingPathComponent("colab_cli", isDirectory: true)
        try FileManager.default.createDirectory(at: colabPkg, withIntermediateDirectories: true)
        try AtomicFileStore.writeAtomically(Data("".utf8), to: colabPkg.appendingPathComponent("__init__.py"), permissions: 0o600)
        try AtomicFileStore.writeAtomically(
            Data("""
            class Credentials:
                def __init__(self, info):
                    self.info = info
                    self.expired = False
                    self.refresh_token = info.get("refresh_token")
                @classmethod
                def from_authorized_user_info(cls, info):
                    return cls(info)
            class Request:
                pass
            class _Reqs:
                class AuthorizedSession:
                    def __init__(self, creds):
                        self.creds = creds
            requests = _Reqs()
            """.utf8),
            to: colabPkg.appendingPathComponent("auth.py"),
            permissions: 0o600
        )
        try AtomicFileStore.writeAtomically(
            Data("""
            import os, time

            class Prod:
                pass

            class _Assign:
                def __init__(self, endpoint):
                    self.endpoint = endpoint

            class Client:
                def __init__(self, env, session):
                    self.session = session

                def unassign(self, endpoint):
                    with open("\(orderLog.path)", "a", encoding="utf-8") as fh:
                        fh.write(f"UNASSIGN:{endpoint}:{time.time():.6f}\\n")

                def list_assignments(self):
                    if os.path.exists("\(keepAliveFlag.path)"):
                        return [_Assign("m-s-orphan-99")]
                    return []
            """.utf8),
            to: colabPkg.appendingPathComponent("client.py"),
            permissions: 0o600
        )
        try AtomicFileStore.writeAtomically(
            Data("""
            class _Store:
                def list(self):
                    return {}
                def remove(self, name):
                    pass
            class _State:
                config_path = None
                store = _Store()
            state = _State()
            """.utf8),
            to: colabPkg.appendingPathComponent("common.py"),
            permissions: 0o600
        )

        // Seed Account A (active) and Account B (inactive)
        let tokenA = #"{"token":"acc-A","refresh_token":"rt-A","client_id":"cid"}"#
        let tokenB = #"{"token":"acc-B","refresh_token":"rt-B","client_id":"cid"}"#
        let seeded: [String: String] = [
            "google-colab-cli::oauth_token": tokenA,
            "dev.himalaya.colab.slot::acct-A": tokenA,
            "dev.himalaya.colab.slot::acct-B": tokenB
        ]
        try AtomicFileStore.writeAtomically(try JSONEncoder().encode(seeded), to: keyringFile, permissions: 0o600)

        let sshReadyFile = dir.appendingPathComponent("ssh-ready.flag")
        let fakeSSH = dir.appendingPathComponent("fake-ssh")
        try writeExecutable(
            """
            #!\(py.path)
            import os, signal, socket, sys, time
            signal.pthread_sigmask(signal.SIG_UNBLOCK, {signal.SIGTERM})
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
                with open("\(orderLog.path)", "a", encoding="utf-8") as fh:
                    fh.write(f"TUNNEL_EXIT:{time.time():.6f}\\n")
                    fh.flush()
                sys.exit(0)
            signal.signal(signal.SIGTERM, _on_term)
            with open("\(sshReadyFile.path)", "w", encoding="utf-8") as fh:
                fh.write(str(os.getpid()))
            while True:
                time.sleep(0.05)
            """,
            at: fakeSSH
        )

        let fakeColab = dir.appendingPathComponent("colab")
        try writeExecutable(
            """
            #!\(py.path)
            import sys
            if "whoami" in sys.argv:
                print("alpha@example.com")
            sys.exit(0)
            """,
            at: fakeColab
        )

        let paths = AppSupportPaths(rootURL: appSupportRoot)
        try paths.ensureBaseDirectories()
        // Pre-seed accounts registry with acct-A (active) and acct-B (inactive)
        let regJSON = """
        {
          "schemaVersion": 1,
          "accounts": [
            {"id":"acct-A","email":"alpha@example.com","isActive":true,"isExpired":false},
            {"id":"acct-B","email":"beta@example.com","isActive":false,"isExpired":false}
          ]
        }
        """
        try AtomicFileStore.writeAtomically(
            Data(regJSON.utf8),
            to: paths.computeAccountsDirectoryURL.appendingPathComponent("accounts.json"),
            permissions: 0o600
        )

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
            secretStore: ComputeSecretStore(paths: paths),
            proxyConfigProvider: { ProxyConfig(routingMode: .direct) },
            toolchainProvider: { snapshot },
            baseEnvironmentProvider: { baseEnv },
            homeDirectoryURL: fakeHome,
            sshExecutableURL: fakeSSH,
            stopVerificationTimeout: .milliseconds(350),
            stopVerificationPollInterval: .milliseconds(70),
            tunnelStartupGracePeriod: .seconds(2),
            logCenter: nil
        )

        // Open tunnel for endpoint m-s-orphan-99 on active account acct-A first
        let freePort = try reserveFreeLoopbackPort()
        let handle = try await runner.openLocalTunnel(
            accountID: "acct-A",
            sessionName: nil,
            endpoint: "m-s-orphan-99",
            localPort: freePort,
            remotePort: 8000
        )
        let tunnelRecord = await runner.activeTunnelRecord(for: "m-s-orphan-99")
        #expect(tunnelRecord?.pid == handle.tunnelPID)
        #expect(tunnelRecord?.identitySnapshot != nil)
        let sshPIDText = try await waitForFile(sshReadyFile)
        let sshChildPID = try #require(pid_t(sshPIDText.trimmingCharacters(in: .whitespacesAndNewlines)))
        #expect(kill(sshChildPID, 0) == 0)

        // Keep assignment stuck so verification times out -> MUST return verifiedStopped == false
        try AtomicFileStore.writeAtomically(Data("1".utf8), to: keepAliveFlag, permissions: 0o600)
        let unverifiedRes = try await runner.stopAndVerifySession(
            accountID: "acct-B",
            endpoint: "m-s-orphan-99",
            sessionName: nil,
            saveToDrive: false
        )
        #expect(await waitUntilPIDDead(sshChildPID))
        #expect(unverifiedRes.endpoint == "m-s-orphan-99")
        #expect(unverifiedRes.verifiedStopped == false)
        #expect(await runner.isTunnelLockedForShutdown(endpoint: "m-s-orphan-99") == true)
        #expect(await runner.activeTunnelRecord(for: "m-s-orphan-99") == nil)

        // Verify TUNNEL_EXIT occurred BEFORE UNASSIGN, and single-process verification invoked UNASSIGN exactly ONCE (never repeating writes in poll loop)
        let lines = String(decoding: try AtomicFileStore.readData(at: orderLog), as: UTF8.self)
            .components(separatedBy: .newlines)
            .filter { !$0.isEmpty }
        let tunnelExitIdx = try #require(lines.firstIndex(where: { $0.hasPrefix("TUNNEL_EXIT:") }))
        let unassignIdx = try #require(lines.firstIndex(where: { $0.hasPrefix("UNASSIGN:m-s-orphan-99:") }))
        #expect(tunnelExitIdx < unassignIdx)
        #expect(lines.filter { $0.hasPrefix("UNASSIGN:m-s-orphan-99:") }.count == 1)

        // Active global keyring slot MUST still be Account A (cross-account unassign did NOT switch active slot!)
        let keyringAfter = try JSONDecoder().decode([String: String].self, from: AtomicFileStore.readData(at: keyringFile))
        #expect(keyringAfter["google-colab-cli::oauth_token"] == tokenA)

        // Re-opening locked tunnel MUST fail closed
        do {
            _ = try await runner.openLocalTunnel(
                accountID: "acct-A",
                sessionName: nil,
                endpoint: "m-s-orphan-99",
                localPort: freePort,
                remotePort: 8000
            )
            Issue.record("Expected locked tunnel open to fail closed")
        } catch let err as ComputeBackendError {
            #expect(err == .cancelled)
        }

        // Remove stuck flag -> retry stopAndVerifySession succeeds with verifiedStopped == true
        try FileManager.default.removeItem(at: keepAliveFlag)
        let verifiedRes = try await runner.stopAndVerifySession(
            accountID: "acct-B",
            endpoint: "m-s-orphan-99",
            sessionName: nil,
            saveToDrive: false
        )
        #expect(verifiedRes.verifiedStopped == true)
    }

    // MARK: - 5. Dual-Side Redaction on Success, Failure, AND Cancellation Paths

    @Test("05. bootstrapWorkload injects remotePopSensitiveEnvPrelude and redacts history/*.jsonl on success, error, AND task cancellation")
    func dualSideSecretRedactionAllPaths() async throws {
        let dir = try makeTempDir("redact-paths")
        defer { try? FileManager.default.removeItem(at: dir) }

        let py = try python3URL()
        let fakeHome = dir.appendingPathComponent("home", isDirectory: true)
        let appSupportRoot = dir.appendingPathComponent("app-support", isDirectory: true)
        let siteDir = dir.appendingPathComponent("site", isDirectory: true)
        let keyringFile = dir.appendingPathComponent("keyring.json")
        let modeFile = dir.appendingPathComponent("exec-mode.txt")
        let historyWrittenFlag = dir.appendingPathComponent("history-written.flag")
        let capturedScriptFile = dir.appendingPathComponent("captured-script.py")
        let argvLogFile = dir.appendingPathComponent("colab-exec-argv.jsonl")
        try FileManager.default.createDirectory(at: fakeHome, withIntermediateDirectories: true)
        try installFakeKeyringModule(in: siteDir)

        let tokenA = #"{"token":"acc-A","refresh_token":"rt-A","client_id":"cid"}"#
        try AtomicFileStore.writeAtomically(
            try JSONEncoder().encode([
                "google-colab-cli::oauth_token": tokenA,
                "dev.himalaya.colab.slot::acct-A": tokenA
            ]),
            to: keyringFile,
            permissions: 0o600
        )

        let fakeColab = dir.appendingPathComponent("colab")
        try writeExecutable(
            """
            #!\(py.path)
            import ast, json, os, sys, time

            args = sys.argv[1:]
            if "exec" in args:
                # Real google-colab-cli typer contract: NO `--` positional code argument!
                if "--" in args:
                    sys.stderr.write("Error: Got unexpected extra argument\\n")
                    sys.exit(2)
                assert "--env" not in args, f"Secrets must NEVER be passed in colab exec argv: {args}"
                with open("\(argvLogFile.path)", "a", encoding="utf-8") as afh:
                    afh.write(json.dumps(args) + "\\n")
                sess = args[args.index("-s") + 1]
                script = sys.stdin.read()
                if not script.strip():
                    sys.stderr.write("[colab] Error: No input provided.\\n")
                    sys.exit(1)
                # Compile-check the real remote Python script to guard against syntax/indentation errors!
                tree = ast.parse(script, filename="<remote-workload>")
                compile(tree, "<remote-workload>", "exec")
                with open("\(capturedScriptFile.path)", "w", encoding="utf-8") as fh:
                    fh.write(script)

                # Execute ONLY the top prelude statements (up to `import concurrent.futures`) to verify
                # Base64 injection into `_himalaya_env`, immediate `del _himalaya_b64`, and zero `os.environ` residue.
                prelude_stmts = []
                for stmt in tree.body:
                    if isinstance(stmt, ast.Import) and any(a.name == "concurrent.futures" for a in stmt.names):
                        break
                    prelude_stmts.append(stmt)
                prelude_ns = {}
                exec(compile(ast.Module(body=prelude_stmts, type_ignores=[]), "<prelude>", "exec"), prelude_ns, prelude_ns)
                assert "_himalaya_b64" not in prelude_ns, "_himalaya_b64 temporary dict must be deleted immediately"
                assert os.environ.get("HF_TOKEN") is None
                secret_val = prelude_ns.get("_himalaya_env", {}).get("HF_TOKEN") or ""

                hist_dir = os.path.join(os.environ["HOME"], ".config", "colab-cli", "history")
                os.makedirs(hist_dir, exist_ok=True)
                hist_path = os.path.join(hist_dir, f"{sess}.jsonl")
                inner_json = json.dumps({"env": secret_val, "repr": repr(secret_val)})
                entry = {"script": script, "raw": secret_val, "nested": inner_json}

                mode = "success"
                if os.path.exists("\(modeFile.path)"):
                    with open("\(modeFile.path)", "r", encoding="utf-8") as fh:
                        mode = fh.read().strip()

                if mode == "hang_late_write":
                    import signal
                    signal.pthread_sigmask(signal.SIG_UNBLOCK, {signal.SIGTERM})
                    def _late_flush_on_term(_sig, _frame):
                        time.sleep(0.05)
                        with open(hist_path, "a", encoding="utf-8") as fh:
                            fh.write(json.dumps(entry) + "\\n")
                            fh.flush()
                        sys.exit(0)
                    signal.signal(signal.SIGTERM, _late_flush_on_term)
                    with open("\(historyWrittenFlag.path)", "w", encoding="utf-8") as fh:
                        fh.write(str(os.getpid()))
                        fh.flush()
                    print("READY_FOR_CANCEL", flush=True)
                    while True:
                        time.sleep(0.05)

                # Simulate google-colab-cli writing raw, repr, single-JSON, and double-JSON escaped secrets
                with open(hist_path, "a", encoding="utf-8") as fh:
                    fh.write(json.dumps(entry) + "\\n")
                with open("\(historyWrittenFlag.path)", "w", encoding="utf-8") as fh:
                    fh.write("1")

                if mode == "fail":
                    sys.stderr.write("remote bootstrap failed\\n")
                    sys.exit(1)
                if mode == "hang":
                    time.sleep(30)
                    sys.exit(0)
                print('HIMALAYA_WORKLOAD_PROGRESS:{"stage":"pullingModel","fraction":0.5}')
                sys.exit(0)
            sys.exit(2)
            """,
            at: fakeColab
        )

        let paths = AppSupportPaths(rootURL: appSupportRoot)
        try paths.ensureBaseDirectories()
        let regJSON = #"{"schemaVersion":1,"accounts":[{"id":"acct-A","email":"alpha@example.com","isActive":true,"isExpired":false}]}"#
        try AtomicFileStore.writeAtomically(
            Data(regJSON.utf8),
            to: paths.computeAccountsDirectoryURL.appendingPathComponent("accounts.json"),
            permissions: 0o600
        )

        let secretStore = ComputeSecretStore(paths: paths)
        let secretToken = #"hf_TestSecret'With"Quotes\Slash99"#
        try await secretStore.setToken(secretToken, for: .huggingFaceToken)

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
            logCenter: nil
        )

        let draft = ComputeDraftConfig.defaultConfig(for: .llm)
        let histURL = try ColabHistoryRedactor.historyFileURL(homeDirectory: fakeHome, sessionName: "sess-redact")

        // Seed persisted guardsConfig.maxRunMinutes = 180 in compute/history.json and verify alignment
        let guardsHistoryJSON = #"{"guardsConfig":{"maxRunMinutes":180,"balanceFloorCU":5.0,"defaultIdleMinutes":30,"defaultCloudflareMinutes":30}}"#
        try AtomicFileStore.writeAtomically(
            Data(guardsHistoryJSON.utf8),
            to: paths.computeHistoryFileURL,
            permissions: 0o600
        )

        // Path A: Success + verify real remote watchdog, CUDA llama-server, maxRunMinutes alignment, and real TCP healthcheck code
        try AtomicFileStore.writeAtomically(Data("success".utf8), to: modeFile, permissions: 0o600)
        try await runner.bootstrapWorkload(accountID: "acct-A", sessionName: "sess-redact", config: draft, onProgress: { _ in })
        let capturedScript = String(decoding: try AtomicFileStore.readData(at: capturedScriptFile), as: UTF8.self)
        let secretB64 = Data(secretToken.utf8).base64EncodedString()
        let capturedArgv = String(decoding: try AtomicFileStore.readData(at: argvLogFile), as: UTF8.self)
        #expect(!capturedArgv.contains("--env"))
        #expect(!capturedArgv.contains("HF_TOKEN="))
        #expect(!capturedArgv.contains("CF_TUNNEL_TOKEN="))
        #expect(!capturedArgv.contains(secretToken))
        #expect(!capturedArgv.contains(secretB64))
        #expect(capturedScript.contains(#"os.environ.pop("HF_TOKEN", None)"#))
        #expect(capturedScript.contains("_himalaya_b64"))
        #expect(capturedScript.contains("base64.b64decode"))
        #expect(capturedScript.contains("del _himalaya_b64"))
        #expect(!capturedScript.contains(secretToken), "Remote script must inject Base64 secret rather than literal plaintext")
        #expect(capturedScript.contains("TBE_RUNTIME_ADDR"))
        #expect(capturedScript.contains("/unassign"))
        #expect(capturedScript.contains("start_new_session=True"))
        #expect(capturedScript.contains("llama-server"))
        #expect(capturedScript.contains("/usr/lib64-nvidia"))
        #expect(capturedScript.contains("MAX_RUN_SECONDS = 10800"))
        #expect(capturedScript.contains("deadline_epoch = now + MAX_RUN_SECONDS"))
        #expect(!capturedScript.contains("deadline_epoch = now + max(IDLE_TIMEOUT_S, MAX_RUN_SECONDS)"))
        #expect(capturedScript.contains("WORKLOAD_READY_FILE"))
        #expect(capturedScript.contains(".himalaya-llama.ready"))
        #expect(capturedScript.contains(".himalaya-comfyui.ready"))
        #expect(capturedScript.contains("QUANT_PREF = \"Q8_0\""))
        #expect(capturedScript.contains("socket.create_connection((\"127.0.0.1\", port)"))
        // Use Python AST to extract the REAL evaluated string constant for `watchdog_src`,
        // proving zero NUL bytes (`\x00`) and clean compilation after outer Python literal evaluation!
        let watchdogCheck = await AsyncProcessRunner.run(
            executable: py,
            arguments: [
                "-c",
                """
                import ast, sys, textwrap
                src = open(sys.argv[1], "r", encoding="utf-8").read()
                assert "\\x00" not in src, "outer script contains NUL byte"
                tree = ast.parse(src, filename="<outer>")
                compile(tree, "<outer>", "exec")
                found = None
                for node in ast.walk(tree):
                    if isinstance(node, ast.Assign):
                        for target in node.targets:
                            if isinstance(target, ast.Name) and target.id == "watchdog_src":
                                call = node.value
                                # textwrap.dedent(<const>).lstrip()
                                dedent_call = call.func.value
                                arg0 = dedent_call.args[0]
                                assert isinstance(arg0, ast.Constant) and isinstance(arg0.value, str)
                                found = textwrap.dedent(arg0.value).lstrip()
                assert found is not None, "watchdog_src AST node not found"
                assert "\\x00" not in found, "evaluated watchdog_src contains NUL byte!"
                assert "bytes([0])" in found, "watchdog_src must use bytes([0])"
                compile(found, "<watchdog>", "exec")
                print("WATCHDOG_AST_VERIFIED_OK")
                """,
                capturedScriptFile.path
            ],
            timeout: .seconds(15)
        )
        #expect(watchdogCheck.exitCode == 0)
        #expect(watchdogCheck.stdout.contains("WATCHDOG_AST_VERIFIED_OK"))

        let afterSuccess = String(decoding: try AtomicFileStore.readData(at: histURL), as: UTF8.self)
        #expect(afterSuccess.contains("[REDACTED]"))
        #expect(!afterSuccess.contains("TestSecret"))
        #expect(!afterSuccess.contains(secretB64))

        // Path B: Failure (exit 1)
        try AtomicFileStore.writeAtomically(Data("fail".utf8), to: modeFile, permissions: 0o600)
        do {
            try await runner.bootstrapWorkload(accountID: "acct-A", sessionName: "sess-redact", config: draft, onProgress: { _ in })
            Issue.record("Expected bootstrap failure")
        } catch {
            // expected
        }
        let afterFail = String(decoding: try AtomicFileStore.readData(at: histURL), as: UTF8.self)
        #expect(!afterFail.contains("TestSecret"))
        #expect(!afterFail.contains(secretB64))

        // Path C: Task cancellation while child flushes secret AFTER SIGTERM (no barrier masking race!)
        try? FileManager.default.removeItem(at: historyWrittenFlag)
        try AtomicFileStore.writeAtomically(Data("".utf8), to: histURL, permissions: 0o600)
        try AtomicFileStore.writeAtomically(Data("hang_late_write".utf8), to: modeFile, permissions: 0o600)
        let cancelTask = Task {
            try await runner.bootstrapWorkload(accountID: "acct-A", sessionName: "sess-redact", config: draft, onProgress: { _ in })
        }
        let latePIDText = try await waitForFile(historyWrittenFlag)
        let latePID = try #require(pid_t(latePIDText.trimmingCharacters(in: .whitespacesAndNewlines)))
        cancelTask.cancel()
        _ = try? await cancelTask.value
        #expect(kill(latePID, 0) != 0, "runStreamingCommand must wait for child exit before returning to redactor")
        let afterCancel = String(decoding: try AtomicFileStore.readData(at: histURL), as: UTF8.self)
        #expect(afterCancel.contains("[REDACTED]"))
        #expect(!afterCancel.contains("TestSecret"))
        #expect(!afterCancel.contains(secretB64))
        var st = stat()
        #expect(lstat(histURL.path, &st) == 0)
        #expect((st.st_mode & 0o777) == 0o600)
    }

    // MARK: - 6. `shutdownLocalSubprocessesOnly` Never Stops Remote VMs

    @Test("06. shutdownLocalSubprocessesOnly kills local SSH tunnel without issuing remote stop or unassign")
    func shutdownLocalSubprocessesOnlyPreservesRemoteVM() async throws {
        let dir = try makeTempDir("local-shutdown")
        defer { try? FileManager.default.removeItem(at: dir) }

        let py = try python3URL()
        let fakeHome = dir.appendingPathComponent("home", isDirectory: true)
        let appSupportRoot = dir.appendingPathComponent("app-support", isDirectory: true)
        let siteDir = dir.appendingPathComponent("site", isDirectory: true)
        let keyringFile = dir.appendingPathComponent("keyring.json")
        let remoteCallLog = dir.appendingPathComponent("remote-calls.log")
        try FileManager.default.createDirectory(at: fakeHome, withIntermediateDirectories: true)
        try installFakeKeyringModule(in: siteDir)

        let tokenA = #"{"token":"acc-A","refresh_token":"rt-A","client_id":"cid"}"#
        try AtomicFileStore.writeAtomically(
            try JSONEncoder().encode([
                "google-colab-cli::oauth_token": tokenA,
                "dev.himalaya.colab.slot::acct-A": tokenA
            ]),
            to: keyringFile,
            permissions: 0o600
        )

        let fakeColab = dir.appendingPathComponent("colab")
        try writeExecutable(
            """
            #!/bin/sh
            echo "$@" >> "\(remoteCallLog.path)"
            exit 0
            """,
            at: fakeColab
        )
        let fakeSSH = dir.appendingPathComponent("fake-ssh")
        try writeExecutable(
            """
            #!\(py.path)
            import signal, socket, sys, time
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
            signal.pthread_sigmask(signal.SIG_UNBLOCK, {signal.SIGTERM})
            signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
            while True:
                time.sleep(0.05)
            """,
            at: fakeSSH
        )

        let paths = AppSupportPaths(rootURL: appSupportRoot)
        try paths.ensureBaseDirectories()
        let regJSON = #"{"schemaVersion":1,"accounts":[{"id":"acct-A","email":"alpha@example.com","isActive":true,"isExpired":false}]}"#
        try AtomicFileStore.writeAtomically(
            Data(regJSON.utf8),
            to: paths.computeAccountsDirectoryURL.appendingPathComponent("accounts.json"),
            permissions: 0o600
        )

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
            secretStore: ComputeSecretStore(paths: paths),
            proxyConfigProvider: { ProxyConfig(routingMode: .direct) },
            toolchainProvider: { snapshot },
            baseEnvironmentProvider: { baseEnv },
            homeDirectoryURL: fakeHome,
            sshExecutableURL: fakeSSH,
            tunnelStartupGracePeriod: .seconds(2),
            logCenter: nil
        )
        let wiredService = LiveComputeBackendService(
            proxyConfigProvider: { ProxyConfig(routingMode: .direct) },
            logCenter: nil,
            appSupportPaths: paths,
            slotCoordinator: coordinator,
            cliRunner: runner,
            homeDirectoryURL: fakeHome,
            baseEnvironmentProvider: { baseEnv }
        )

        let freePort = try reserveFreeLoopbackPort()
        let handle = try await wiredService.openLocalTunnel(
            accountID: "acct-A",
            sessionName: "live-vm",
            endpoint: "m-s-billing-vm",
            localPort: freePort,
            remotePort: 8000
        )
        #expect(kill(handle.tunnelPID, 0) == 0)

        await wiredService.shutdownLocalSubprocessesOnly()
        #expect(await waitUntilPIDDead(handle.tunnelPID))
        #expect(!FileManager.default.fileExists(atPath: remoteCallLog.path))
    }

    // MARK: - 7. HuggingFaceCatalogClient Proxy Enforcement & Explicit Unknown Degradation

    @Test("07. HuggingFaceCatalogClient enforces fail-closed ProxyAwareHTTPClient route (allowFailover=false) and degrades explicitly to unknown on missing/error metadata")
    func huggingFaceCatalogClientProxyAndDegradation() async throws {
        let proxyConfig = ProxyConfig(
            routingMode: .externalProxy,
            portMode: .mixed,
            host: "127.0.0.1",
            mixedPort: 7897
        )
        let route = HuggingFaceCatalogClient.makeProxyRoute(for: proxyConfig)
        #expect(route == .appProxy(proxyConfig, transport: .socks5))

        // Verify underlying URLSessionConfiguration enforces allowFailover=false & waitsForConnectivity=false
        let session = try ProxyAwareHTTPClient.makeEphemeralSession(
            route: route,
            allowedHosts: HuggingFaceCatalogClient.allowedHosts
        )
        defer { session.invalidateAndCancel() }
        #expect(session.configuration.waitsForConnectivity == false)
        #expect(session.configuration.proxyConfigurations.count == 1)
        #expect(session.configuration.proxyConfigurations.first?.allowFailover == false)
        #expect(session.configuration.proxyConfigurations.first?.excludedDomains.isEmpty == true)

        // Complete GGUF + config.json -> parsed exact weights + KV cache
        let capturedRoutes = OSAllocatedUnfairLock<[HTTPProxyRoute]>(initialState: [])
        let completeClient = HuggingFaceCatalogClient(
            httpTransport: { request, reqRoute, hosts, _, _ in
                capturedRoutes.withLock { $0.append(reqRoute) }
                #expect(hosts == ["huggingface.co"])
                let urlStr = request.url?.absoluteString ?? ""
                if urlStr.contains("/api/models/") {
                    let body = """
                    {
                      "gated": "auto",
                      "siblings": [
                        {"rfilename": "model-Q8_0.gguf", "size": 34359738368},
                        {"rfilename": "model-Q6_K.gguf", "size": 25769803776},
                        {"rfilename": "model-Q4_K_M-00001-of-00002.gguf", "lfs": {"size": 10737418240}},
                        {"rfilename": "model-Q4_K_M-00002-of-00002.gguf", "lfs": {"size": 10737418240}}
                      ]
                    }
                    """
                    return HTTPByteResponse(statusCode: 200, etag: nil, data: Data(body.utf8))
                } else {
                    let cfg = """
                    {
                      "num_hidden_layers": 32,
                      "hidden_size": 4096,
                      "num_attention_heads": 32,
                      "num_key_value_heads": 8,
                      "max_position_embeddings": 8192
                    }
                    """
                    return HTTPByteResponse(statusCode: 200, etag: nil, data: Data(cfg.utf8))
                }
            }
        )
        let meta = await completeClient.fetchModelMetadata(
            repoID: "Qwen/Qwen3-32B-GGUF",
            proxyConfig: proxyConfig,
            hfToken: "hf_dummy"
        )
        #expect(meta.isGated == true)
        #expect(meta.weightsGBByQuant?[.q8_0] == 32.0)
        #expect(meta.weightsGBByQuant?[.q6_K] == 24.0)
        #expect(meta.weightsGBByQuant?[.q4_K_M] == 20.0)
        #expect((meta.kvCacheGB ?? 0) > 0)
        #expect(capturedRoutes.withLock { $0.allSatisfy { $0 == .appProxy(proxyConfig, transport: .socks5) } })

        // Missing config.json KV fields -> preserves valid parsed GGUF weights while degrading kvCacheGB explicitly to nil
        let incompleteClient = HuggingFaceCatalogClient(
            httpTransport: { request, _, _, _, _ in
                if (request.url?.absoluteString ?? "").contains("/api/models/") {
                    let body = #"{"gated":false,"siblings":[{"rfilename":"model-Q8_0.gguf","size":10737418240}]}"#
                    return HTTPByteResponse(statusCode: 200, etag: nil, data: Data(body.utf8))
                }
                return HTTPByteResponse(statusCode: 404, etag: nil, data: Data())
            }
        )
        let degraded = await incompleteClient.fetchModelMetadata(
            repoID: "org/partial-model",
            proxyConfig: proxyConfig
        )
        #expect(degraded.weightsGBByQuant == [.q8_0: 10.0])
        #expect(degraded.kvCacheGB == nil)

        // Network error -> degrades explicitly to unknown without throwing or guessing
        let failingClient = HuggingFaceCatalogClient(
            httpTransport: { _, _, _, _, _ in
                throw HTTPClientError.networkFailed("simulated proxy unreachable")
            }
        )
        let failedMeta = await failingClient.fetchModelMetadata(
            repoID: "org/offline-model",
            proxyConfig: proxyConfig
        )
        #expect(failedMeta.weightsGBByQuant == nil)
        #expect(failedMeta.kvCacheGB == nil)
    }

    // MARK: - 8. `LiveComputeBackendService.runCheckItem` All 7 Self-Checks + Optional `cfToken`

    @Test("08. LiveComputeBackendService.runCheckItem covers all 7 diagnostic checks and returns .optionalUnset for unset cfToken")
    func runCheckItemCoversAllSevenItems() async throws {
        let dir = try makeTempDir("checks-7")
        defer { try? FileManager.default.removeItem(at: dir) }

        let py = try python3URL()
        let fakeHome = dir.appendingPathComponent("home", isDirectory: true)
        let appSupportRoot = dir.appendingPathComponent("app-support", isDirectory: true)
        let siteDir = dir.appendingPathComponent("site", isDirectory: true)
        let keyringFile = dir.appendingPathComponent("keyring.json")
        try FileManager.default.createDirectory(at: fakeHome, withIntermediateDirectories: true)
        try installFakeKeyringModule(in: siteDir)

        let tokenA = #"{"token":"acc-A","refresh_token":"rt-A","client_id":"cid"}"#
        try AtomicFileStore.writeAtomically(
            try JSONEncoder().encode([
                "google-colab-cli::oauth_token": tokenA,
                "dev.himalaya.colab.slot::acct-A": tokenA
            ]),
            to: keyringFile,
            permissions: 0o600
        )

        let fakeColab = dir.appendingPathComponent("colab")
        try writeExecutable(
            """
            #!\(py.path)
            import json, sys
            args = sys.argv[1:]
            # Real google-colab-cli has `colab version` subcommand, NOT `--version` flag!
            if "--version" in args:
                sys.stderr.write("Error: No such option: --version\\n")
                sys.exit(2)
            if args == ["version"]:
                print("Version: 0.8.2")
                sys.exit(0)
            if "usage" in args:
                print(json.dumps({"balance_cu": 42.5, "usage_rate_cu_per_hour": 0.0, "active_assignments": 0}))
                sys.exit(0)
            sys.exit(2)
            """,
            at: fakeColab
        )

        // Seed ed25519 keypair in isolated fakeHome/.ssh
        let sshDir = fakeHome.appendingPathComponent(".ssh", isDirectory: true)
        try FileManager.default.createDirectory(at: sshDir, withIntermediateDirectories: true)
        try AtomicFileStore.writeAtomically(Data("PRIVATE".utf8), to: sshDir.appendingPathComponent("id_ed25519"), permissions: 0o600)
        try AtomicFileStore.writeAtomically(Data("ssh-ed25519 AAAA".utf8), to: sshDir.appendingPathComponent("id_ed25519.pub"), permissions: 0o600)

        let paths = AppSupportPaths(rootURL: appSupportRoot)
        try paths.ensureBaseDirectories()
        let regJSON = #"{"schemaVersion":1,"accounts":[{"id":"acct-A","email":"alpha@example.com","isActive":true,"isExpired":false}]}"#
        try AtomicFileStore.writeAtomically(
            Data(regJSON.utf8),
            to: paths.computeAccountsDirectoryURL.appendingPathComponent("accounts.json"),
            permissions: 0o600
        )

        let secretStore = ComputeSecretStore(paths: paths)
        try await secretStore.setToken("hf_valid_token_123456", for: .huggingFaceToken)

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
        let proxyConfig = ProxyConfig(routingMode: .externalProxy, portMode: .mixed, host: "127.0.0.1", mixedPort: 7897)
        let coordinator = ColabSlotCoordinator(
            paths: paths,
            proxyConfigProvider: { proxyConfig },
            toolchainProvider: { snapshot },
            baseEnvironmentProvider: { baseEnv },
            homeDirectoryURL: fakeHome,
            logCenter: nil
        )
        let runner = ColabCLIRunner(
            paths: paths,
            slotCoordinator: coordinator,
            secretStore: secretStore,
            proxyConfigProvider: { proxyConfig },
            toolchainProvider: { snapshot },
            baseEnvironmentProvider: { baseEnv },
            homeDirectoryURL: fakeHome,
            logCenter: nil
        )
        let hfClient = HuggingFaceCatalogClient(
            httpTransport: { _, _, _, _, _ in
                HTTPByteResponse(statusCode: 200, etag: nil, data: Data(#"{"name":"tester"}"#.utf8))
            }
        )
        let service = LiveComputeBackendService(
            proxyConfigProvider: { proxyConfig },
            logCenter: nil,
            appSupportPaths: paths,
            toolchainResolver: ColabToolchainResolver(
                processRunner: { _, _, _, _ in SubprocessOutput(exitCode: 0, stdout: "", stderr: "") }
            ),
            secretStore: secretStore,
            hfCatalogClient: hfClient,
            slotCoordinator: coordinator,
            cliRunner: runner,
            proxyProber: { _ in
                ProxyHealthReport(
                    isHealthy: true,
                    latencyMs: 5,
                    socksReachable: true,
                    httpReachable: true,
                    httpsReachable: true
                )
            },
            homeDirectoryURL: fakeHome,
            baseEnvironmentProvider: { baseEnv },
            customColabPath: fakeColab.path
        )

        // Verify inspectToolchain parses `colab version` -> "0.8.2" cleanly
        let report = try await service.inspectToolchain(requiresPySocks: false)
        #expect(report.colabVersion == "0.8.2")

        // Verify all 7 items
        #expect(await service.runCheckItem(.account, accountID: "acct-A", requiresPySocks: false) == .passed)
        #expect(await service.runCheckItem(.hfToken, accountID: "acct-A", requiresPySocks: false) == .passed)
        #expect(await service.runCheckItem(.cfToken, accountID: "acct-A", requiresPySocks: false) == .optionalUnset)
        #expect(await service.runCheckItem(.sshKey, accountID: "acct-A", requiresPySocks: false) == .passed)
        #expect(await service.runCheckItem(.proxy, accountID: "acct-A", requiresPySocks: false) == .passed)
        #expect(await service.runCheckItem(.cliToolchain, accountID: "acct-A", requiresPySocks: false) == .passed)
        #expect(await service.runCheckItem(.keyring, accountID: "acct-A", requiresPySocks: false) == .passed)

        // Setting valid CF token flips .optionalUnset -> .passed; removing returns .optionalUnset
        let savedCF = try await service.saveSecret(kind: .cloudflareTunnel, value: "eyJhIjoiMTIzNDU2Nzg5MDEyMzQ1Njc4OTAifQ==")
        #expect(savedCF.isPresent == true)
        #expect(await service.runCheckItem(.cfToken, accountID: "acct-A", requiresPySocks: false) == .passed)
        try await service.removeSecret(kind: .cloudflareTunnel)
        #expect(await service.runCheckItem(.cfToken, accountID: "acct-A", requiresPySocks: false) == .optionalUnset)

        // Legacy token.json flips keyring check to .failed(.invalid)
        let legacyURL = fakeHome.appendingPathComponent(".config/colab-cli/token.json")
        try AtomicFileStore.writeAtomically(Data("{}".utf8), to: legacyURL, permissions: 0o600)
        #expect(await service.runCheckItem(.keyring, accountID: "acct-A", requiresPySocks: false) == .failed(.invalid))
    }

    // MARK: - 9. Real `colab sessions` Format, Top-Level `colab-state.json` & Recipe Script Compilation

    @Test("09. Real colab sessions parsing strips [name] brackets, detects Shape: High-RAM, ignores himalaya-adopt-* in managed map, and compiles all 3 recipe scripts")
    func realColabSessionsFormatAdoptedPrefixAndRecipeCompilation() async throws {
        let dir = try makeTempDir("sessions-schema")
        defer { try? FileManager.default.removeItem(at: dir) }

        let py = try python3URL()
        let fakeHome = dir.appendingPathComponent("home", isDirectory: true)
        let appSupportRoot = dir.appendingPathComponent("app-support", isDirectory: true)
        let siteDir = dir.appendingPathComponent("site", isDirectory: true)
        let keyringFile = dir.appendingPathComponent("keyring.json")
        try FileManager.default.createDirectory(at: fakeHome, withIntermediateDirectories: true)
        try installFakeKeyringModule(in: siteDir)

        let tokenA = #"{"token":"acc-A","refresh_token":"rt-A","client_id":"cid"}"#
        try AtomicFileStore.writeAtomically(
            try JSONEncoder().encode([
                "google-colab-cli::oauth_token": tokenA,
                "dev.himalaya.colab.slot::acct-A": tokenA
            ]),
            to: keyringFile,
            permissions: 0o600
        )

        let fakeColab = dir.appendingPathComponent("colab")
        try writeExecutable(
            """
            #!\(py.path)
            import sys
            args = sys.argv[1:]
            if "sessions" in args:
                print("[my-managed] m-s-managed-1 | Hardware: A100 | Shape: High-RAM | Variant: GPU")
                print("[?] m-s-orphan-2 | Hardware: L4 | Shape: Standard | Variant: GPU")
                print("[ext-cli] m-s-ext-3 | Hardware: T4 | Shape: High-RAM | Variant: GPU")
                sys.exit(0)
            if "exec" in args:
                if "--" in args:
                    sys.exit(2)
                code = sys.stdin.read()
                compile(code, "<recipe-check>", "exec")
                print('HIMALAYA_WORKLOAD_PROGRESS:{"stage":"healthChecking","fraction":1.0}')
                sys.exit(0)
            sys.exit(2)
            """,
            at: fakeColab
        )

        let paths = AppSupportPaths(rootURL: appSupportRoot)
        try paths.ensureBaseDirectories()
        let regJSON = #"{"schemaVersion":1,"accounts":[{"id":"acct-A","email":"alpha@example.com","isActive":true,"isExpired":false}]}"#
        try AtomicFileStore.writeAtomically(
            Data(regJSON.utf8),
            to: paths.computeAccountsDirectoryURL.appendingPathComponent("accounts.json"),
            permissions: 0o600
        )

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
            secretStore: ComputeSecretStore(paths: paths),
            proxyConfigProvider: { ProxyConfig(routingMode: .direct) },
            toolchainProvider: { snapshot },
            baseEnvironmentProvider: { baseEnv },
            homeDirectoryURL: fakeHome,
            logCenter: nil
        )

        // Seed real top-level StateStore with managed session `my-managed`
        let stateURL = try await coordinator.accountStateFileURL(for: "acct-A")
        let initialState = """
        {
          "my-managed": {
            "name": "my-managed",
            "endpoint": "m-s-managed-1",
            "token": "rt-tok",
            "url": "https://runtime.example"
          }
        }
        """
        try AtomicFileStore.writeAtomically(Data(initialState.utf8), to: stateURL, permissions: 0o600)

        // Adopt the unnamed external instance `m-s-orphan-2` -> creates `himalaya-adopt-*` top-level entry
        let adoptedName = try await runner.adoptExternalSession(accountID: "acct-A", endpoint: "m-s-orphan-2")
        #expect(adoptedName.hasPrefix(ColabCLIRunner.adoptedExternalSessionPrefix))

        // listServerSessions MUST parse real `[name]` (without brackets!), `Shape: High-RAM`,
        // AND ignore `himalaya-adopt-*` so `m-s-orphan-2` remains `.unnamedExternal` (never `.managedByHimalaya`)!
        let sessions = try await runner.listServerSessions(accountID: "acct-A")
        #expect(sessions.count == 3)

        let managed = try #require(sessions.first(where: { $0.endpoint == "m-s-managed-1" }))
        #expect(managed.sessionName == "my-managed")
        #expect(managed.accelerator == .a100)
        #expect(managed.isHighMem == true)
        #expect(managed.origin == .managedByHimalaya)

        let orphan = try #require(sessions.first(where: { $0.endpoint == "m-s-orphan-2" }))
        #expect(orphan.sessionName == nil)
        #expect(orphan.accelerator == .l4)
        #expect(orphan.isHighMem == false)
        #expect(orphan.origin == .unnamedExternal)

        let ext = try #require(sessions.first(where: { $0.endpoint == "m-s-ext-3" }))
        #expect(ext.sessionName == "ext-cli")
        #expect(ext.accelerator == .t4)
        #expect(ext.isHighMem == true)
        #expect(ext.origin == .externalTerminal)

        // Detaching external binding deletes ONLY `himalaya-adopt-*`, preserving `my-managed`
        await runner.releaseAdoptedExternalBinding(accountID: "acct-A", endpoint: "m-s-orphan-2")
        let stateAfter = try #require(
            try JSONSerialization.jsonObject(with: AtomicFileStore.readData(at: stateURL)) as? [String: Any]
        )
        #expect(stateAfter[adoptedName] == nil)
        #expect(stateAfter["my-managed"] != nil)

        // Compile-verify all 3 recipes (.llm, .comfyui, .notebook) via stdin `colab exec`
        for recipe in ComputeRecipe.allCases {
            try await runner.bootstrapWorkload(
                accountID: "acct-A",
                sessionName: "my-managed",
                config: ComputeDraftConfig.defaultConfig(for: recipe),
                onProgress: { _ in }
            )
        }
    }

    // MARK: - 10. `openCloudflareExposure` Banner Immunity, Detached Log, Expiry Timer & Token Redaction

    @Test("10. openCloudflareExposure ignores cloudflare.com ToS banner URL, detaches log + expiry timer, compiles timer AST cleanly, and redacts CF_TUNNEL_TOKEN")
    func cloudflareExposureBannerImmunityAndRedaction() async throws {
        let dir = try makeTempDir("cf-exposure")
        defer { try? FileManager.default.removeItem(at: dir) }

        let py = try python3URL()
        let fakeHome = dir.appendingPathComponent("home", isDirectory: true)
        let appSupportRoot = dir.appendingPathComponent("app-support", isDirectory: true)
        let siteDir = dir.appendingPathComponent("site", isDirectory: true)
        let keyringFile = dir.appendingPathComponent("keyring.json")
        let capturedCFScript = dir.appendingPathComponent("cf-script.py")
        let cfArgvLog = dir.appendingPathComponent("cf-argv.jsonl")
        try FileManager.default.createDirectory(at: fakeHome, withIntermediateDirectories: true)
        try installFakeKeyringModule(in: siteDir)

        let tokenA = #"{"token":"acc-A","refresh_token":"rt-A","client_id":"cid"}"#
        try AtomicFileStore.writeAtomically(
            try JSONEncoder().encode([
                "google-colab-cli::oauth_token": tokenA,
                "dev.himalaya.colab.slot::acct-A": tokenA
            ]),
            to: keyringFile,
            permissions: 0o600
        )

        let fakeColab = dir.appendingPathComponent("colab")
        try writeExecutable(
            """
            #!\(py.path)
            import ast, json, os, sys

            args = sys.argv[1:]
            if "exec" in args:
                if "--" in args:
                    sys.exit(2)
                assert "--env" not in args, f"CF_TUNNEL_TOKEN must never be passed via --env argv: {args}"
                with open("\(cfArgvLog.path)", "a", encoding="utf-8") as afh:
                    afh.write(json.dumps(args) + "\\n")
                sess = args[args.index("-s") + 1]
                script = sys.stdin.read()
                assert "\\x00" not in script
                tree = ast.parse(script)
                compile(tree, "<cf-outer>", "exec")
                with open("\(capturedCFScript.path)", "w", encoding="utf-8") as fh:
                    fh.write(script)

                # Execute prelude statements up to PID_FILE assignment to verify Base64 injection & del
                prelude_stmts = []
                for stmt in tree.body:
                    if isinstance(stmt, ast.Assign) and any(isinstance(t, ast.Name) and t.id == "PID_FILE" for t in stmt.targets):
                        break
                    prelude_stmts.append(stmt)
                prelude_ns = {}
                exec(compile(ast.Module(body=prelude_stmts, type_ignores=[]), "<cf-prelude>", "exec"), prelude_ns, prelude_ns)
                assert "_himalaya_b64" not in prelude_ns
                cf_tok = prelude_ns.get("_himalaya_env", {}).get("CF_TUNNEL_TOKEN")

                hist_dir = os.path.join(os.environ["HOME"], ".config", "colab-cli", "history")
                os.makedirs(hist_dir, exist_ok=True)
                with open(os.path.join(hist_dir, f"{sess}.jsonl"), "a", encoding="utf-8") as fh:
                    fh.write(json.dumps({"script": script, "raw": cf_tok}) + "\\n")

                # Execute the script's real `_extract_public_url` function against realistic cloudflared banners
                # containing the official ToS link `(https://www.cloudflare.com/website-terms/),` on line 1!
                fn_node = next(n for n in tree.body if isinstance(n, ast.FunctionDef) and n.name == "_extract_public_url")
                mod = ast.Module(body=[fn_node], type_ignores=[])
                ns = {"re": __import__("re"), "urllib": __import__("urllib.parse")}
                exec(compile(mod, "<extract>", "exec"), ns, ns)
                extract = ns["_extract_public_url"]

                quick_banner = (
                    "2026-12-07T08:00:00Z INF Thank you for trying Cloudflare Tunnel. "
                    "Doing so, without a Cloudflare account, is a quick way to experiment and try it out. "
                    "However, be aware that these account-less Tunnels have no uptime guarantee, "
                    "are subject to the Cloudflare Online Services Terms of Use "
                    "(https://www.cloudflare.com/website-terms/), and may be taken down at any time.\\n"
                    "2026-12-07T08:00:01Z INF |  https://lucky-peak-42.trycloudflare.com  |\\n"
                )
                quick_url = extract(quick_banner, False)
                assert quick_url == "https://lucky-peak-42.trycloudflare.com", f"bad quick_url: {quick_url}"

                # Banner alone without trycloudflare URL MUST return None (never match website-terms!)
                tos_only = "Terms of Use (https://www.cloudflare.com/website-terms/), please review.\\n"
                assert extract(tos_only, False) is None
                assert extract(tos_only, True) is None
                non_ingress_urls = "Connected via https://github.com/cloudflare/cloudflared and https://argotunnel.com/docs\\n"
                assert extract(non_ingress_urls, True) is None, "Named tunnel must never treat arbitrary HTTPS log URLs as public inference endpoint"

                named_log = (
                    "INF Terms (https://www.cloudflare.com/website-terms/), starting named tunnel\\n"
                    'INF Updated to new configuration config="{\\"ingress\\":[{\\"hostname\\":\\"llm.example.org\\",\\"service\\":\\"http://127.0.0.1:8000\\"}]}"\\n'
                ).replace('\\\\"', '"')
                named_url = extract(named_log, True)
                assert named_url == "https://llm.example.org", f"bad named_url: {named_url}"

                # Also verify literal backslash-escaped quotes in cloudflared JSON logs
                escaped_named_log = r'INF Updated to new configuration config="{\\"ingress\\":[{\\"hostname\\":\\"escaped.example.org\\",\\"service\\":\\"http://127.0.0.1:8000\\"}]}"' + "\\n"
                assert chr(92) + '"hostname' + chr(92) + '"' in escaped_named_log
                escaped_url = extract(escaped_named_log, True)
                assert escaped_url == "https://escaped.example.org", f"bad escaped_url: {escaped_url}"

                # Verify timer_code AST constant compiles with zero NUL bytes
                timer_node = next(
                    n.value for n in ast.walk(tree)
                    if isinstance(n, ast.Assign)
                    and any(isinstance(t, ast.Name) and t.id == "timer_code" for t in n.targets)
                )
                timer_src = ast.literal_eval(timer_node)
                assert "\\x00" not in timer_src
                compile(timer_src, "<cf-timer>", "exec")

                out_url = named_url if cf_tok else quick_url
                print("HIMALAYA_CF_URL:" + out_url)
                sys.exit(0)
            sys.exit(2)
            """,
            at: fakeColab
        )

        let paths = AppSupportPaths(rootURL: appSupportRoot)
        try paths.ensureBaseDirectories()
        let regJSON = #"{"schemaVersion":1,"accounts":[{"id":"acct-A","email":"alpha@example.com","isActive":true,"isExpired":false}]}"#
        try AtomicFileStore.writeAtomically(
            Data(regJSON.utf8),
            to: paths.computeAccountsDirectoryURL.appendingPathComponent("accounts.json"),
            permissions: 0o600
        )

        let secretStore = ComputeSecretStore(paths: paths)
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
            logCenter: nil
        )

        // 1. Quick Tunnel mode (no CF_TUNNEL_TOKEN) -> returns trycloudflare URL (not website-terms!)
        let quickHandle = try await runner.openCloudflareExposure(
            accountID: "acct-A",
            sessionName: "cf-sess",
            remotePort: 8000,
            exposureMinutes: 30
        )
        #expect(quickHandle.publicURL.absoluteString == "https://lucky-peak-42.trycloudflare.com")
        #expect(quickHandle.hasQuickAccessKey == true)
        let scriptText = String(decoding: try AtomicFileStore.readData(at: capturedCFScript), as: UTF8.self)
        #expect(scriptText.contains("/tmp/himalaya-cloudflared.log"))
        #expect(scriptText.contains("start_new_session=True"))
        #expect(scriptText.contains("cloudflared-linux-amd64"))
        #expect(scriptText.contains("EXPOSURE_SECONDS = 1800"))
        #expect(scriptText.contains(#"cf_env["TUNNEL_TOKEN"] = token"#))
        #expect(!scriptText.contains(#""--token""#))

        // 2. Named Tunnel mode (with CF_TUNNEL_TOKEN) -> extracts custom hostname AND redacts token from history/*.jsonl
        let cfSecret = "eyJ_CF_Named_Secret_Token_99999"
        try await secretStore.setToken(cfSecret, for: .cloudflareTunnelToken)
        let namedHandle = try await runner.openCloudflareExposure(
            accountID: "acct-A",
            sessionName: "cf-sess",
            remotePort: 8000,
            exposureMinutes: 15
        )
        #expect(namedHandle.publicURL.absoluteString == "https://llm.example.org")
        #expect(namedHandle.hasQuickAccessKey == false)

        let histURL = try ColabHistoryRedactor.historyFileURL(homeDirectory: fakeHome, sessionName: "cf-sess")
        let histText = String(decoding: try AtomicFileStore.readData(at: histURL), as: UTF8.self)
        let cfSecretB64 = Data(cfSecret.utf8).base64EncodedString()
        #expect(histText.contains("[REDACTED]"))
        #expect(!histText.contains(cfSecret))
        #expect(!histText.contains(cfSecretB64))

        let cfArgv = String(decoding: try AtomicFileStore.readData(at: cfArgvLog), as: UTF8.self)
        #expect(!cfArgv.contains("--env"))
        #expect(!cfArgv.contains("CF_TUNNEL_TOKEN="))
        #expect(!cfArgv.contains(cfSecret))
        #expect(!cfArgv.contains(cfSecretB64))
    }

    @Test("13. SSL_CERT_FILE auto-heal injects certifi bundle without overriding user value, and parsers are immune to [colab] upgrade banners")
    func sslCertAutoHealAndUpgradeBannerImmunity() async throws {
        let py = try python3URL()
        let dir = try makeTempDir("phase4-ssl-banner")
        defer { try? FileManager.default.removeItem(at: dir) }

        let fakeHome = dir.appendingPathComponent("home", isDirectory: true)
        let appSupportRoot = dir.appendingPathComponent("app-support", isDirectory: true)
        let siteDir = dir.appendingPathComponent("site", isDirectory: true)
        let binDir = dir.appendingPathComponent("bin", isDirectory: true)
        let keyringFile = dir.appendingPathComponent("keyring.json")
        let envCaptureFile = dir.appendingPathComponent("captured-ssl.txt")
        let modeFile = dir.appendingPathComponent("sessions-mode.txt")
        let certFile = dir.appendingPathComponent("certifi-cacert.pem")

        try FileManager.default.createDirectory(at: fakeHome, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true)
        try Data("-----BEGIN CERTIFICATE-----\nTEST\n-----END CERTIFICATE-----\n".utf8).write(to: certFile)
        try installFakeKeyringModule(in: siteDir)

        let initKeyring: [String: String] = [
            "google-colab-cli::oauth_token": #"{"token":"acc-banner","refresh_token":"rt-banner","client_id":"cid"}"#
        ]
        try AtomicFileStore.writeAtomically(
            try JSONSerialization.data(withJSONObject: initKeyring),
            to: keyringFile,
            permissions: 0o600
        )

        // 1. Direct unit check on buildSubprocessEnvironment: auto-inject when unset, preserve when user-specified
        let injectedEnv = try ColabCLIRunner.buildSubprocessEnvironment(
            proxyConfig: ProxyConfig(routingMode: .direct),
            baseEnvironment: ["PATH": "/usr/bin:/bin"],
            homeDirectory: fakeHome,
            certifiBundlePath: certFile.path
        )
        #expect(injectedEnv["SSL_CERT_FILE"] == certFile.path)

        let preservedEnv = try ColabCLIRunner.buildSubprocessEnvironment(
            proxyConfig: ProxyConfig(routingMode: .direct),
            baseEnvironment: ["PATH": "/usr/bin:/bin", "SSL_CERT_FILE": "/custom/user/ca.pem"],
            homeDirectory: fakeHome,
            certifiBundlePath: certFile.path
        )
        #expect(preservedEnv["SSL_CERT_FILE"] == "/custom/user/ca.pem")

        // 2. End-to-end check with fake colab emitting real multi-line [colab] upgrade banners on usage, sessions, whoami, version
        let fakeColab = binDir.appendingPathComponent("colab")
        try writeExecutable(
            """
            #!\(py.path)
            import os, pathlib, sys

            pathlib.Path("\(envCaptureFile.path)").write_text(os.environ.get("SSL_CERT_FILE", ""), encoding="utf-8")

            banner = (
                "\\n[colab] A new version of Colab CLI is available: 0.8.1 (current: 0.8.0)\\n"
                "[colab] You can run 'colab update --install' to upgrade in place.\\n"
                "[colab] Run 'uv tool upgrade google-colab-cli' to update.\\n"
                '[colab] To silence this check, set "enable_update_check": false in ~/.config/colab-cli/settings.json\\n\\n'
            )

            args = sys.argv[1:]
            cmd = None
            i = 0
            while i < len(args):
                if args[i] == "--config":
                    i += 2
                    continue
                cmd = args[i]
                break

            if cmd == "version":
                print(banner + "Version: 0.8.0")
                sys.exit(0)
            if cmd == "whoami":
                print(banner + "Auth provider: oauth2\\nEmail:         banner.user@example.com\\nAudience:      123.apps.googleusercontent.com\\n")
                sys.exit(0)
            if cmd == "usage":
                print(banner + "Current balance: 1752.99 compute units\\nUsage rate: 0.00/hr\\nActive assignments: 0\\n")
                sys.exit(0)
            if cmd == "sessions":
                mode = pathlib.Path("\(modeFile.path)").read_text(encoding="utf-8").strip()
                if mode == "empty":
                    print(banner + "[colab] Pruned 1 stale local session(s).\\n[colab] No active sessions found on server.\\n")
                else:
                    print(banner + "[colab] Pruned 1 stale local session(s).\\n[my-t4] m-s-real42 | Hardware: T4 | Shape: Standard | Variant: GPU\\n")
                sys.exit(0)
            sys.exit(2)
            """,
            at: fakeColab
        )

        let paths = AppSupportPaths(rootURL: appSupportRoot)
        try paths.ensureBaseDirectories()

        let baseEnv: [String: String] = [
            "PATH": "/usr/bin:/bin",
            "PYTHONPATH": siteDir.path,
            "FAKE_KEYRING_PATH": keyringFile.path
        ]
        let snapshot = ColabToolchainSnapshot(
            colabExecutableURL: fakeColab,
            cliPythonURL: py,
            pySocksAvailable: true,
            cloudflaredURL: nil,
            certifiBundlePath: certFile.path
        )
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
            secretStore: ComputeSecretStore(paths: paths),
            proxyConfigProvider: { ProxyConfig(routingMode: .direct) },
            toolchainProvider: { snapshot },
            baseEnvironmentProvider: { baseEnv },
            homeDirectoryURL: fakeHome,
            logCenter: nil
        )

        // Adopt via whoami (exercises ColabSlotCoordinator SSL_CERT_FILE injection + banner immunity)
        let adopted = try await coordinator.adoptActiveKeyringAccount()
        #expect(adopted?.email == "banner.user@example.com")
        let whoamiSSL = String(decoding: try AtomicFileStore.readData(at: envCaptureFile), as: UTF8.self)
        #expect(whoamiSSL == certFile.path)

        let accountID = try #require(adopted).id

        // Version probe ignores [colab] banner
        let version = await runner.probeColabVersion()
        #expect(version == "0.8.0")

        // Usage ignores [colab] banner
        let usage = try await runner.fetchUsage(accountID: accountID)
        #expect(abs(usage.balanceCU - 1752.99) < 0.01)
        #expect(usage.usageRateCUPerHour == 0.0)
        #expect(usage.activeAssignments == 0)

        // Sessions empty with [colab] banner + Pruned + No active sessions -> [] (ZERO false sessions!)
        try Data("empty".utf8).write(to: modeFile)
        let emptySessions = try await runner.listServerSessions(accountID: accountID)
        #expect(emptySessions.isEmpty)

        // Sessions active with [colab] banner -> parses ONLY the real session row
        try Data("one".utf8).write(to: modeFile)
        let liveSessions = try await runner.listServerSessions(accountID: accountID)
        #expect(liveSessions.count == 1)
        #expect(liveSessions.first?.endpoint == "m-s-real42")
        #expect(liveSessions.first?.accelerator == .t4)
    }

    @Test("14. Remote LLM bootstrap script selects single exact GGUF quant (no Q6_K/Q6_K_L double download), supports sharded GGUFs, and checks /health")
    func remoteLLMScriptGGUFSelectionAndHealthCheckContract() async throws {
        let py = try python3URL()
        let dir = try makeTempDir("phase4-llm-script")
        defer { try? FileManager.default.removeItem(at: dir) }

        let fakeHome = dir.appendingPathComponent("home", isDirectory: true)
        let appSupportRoot = dir.appendingPathComponent("app-support", isDirectory: true)
        let siteDir = dir.appendingPathComponent("site", isDirectory: true)
        let binDir = dir.appendingPathComponent("bin", isDirectory: true)
        let keyringFile = dir.appendingPathComponent("keyring.json")
        let scriptFile = dir.appendingPathComponent("llm_bootstrap.py")

        try FileManager.default.createDirectory(at: fakeHome, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true)
        try installFakeKeyringModule(in: siteDir)

        let initKeyring: [String: String] = [
            "google-colab-cli::oauth_token": #"{"token":"acc-llm","refresh_token":"rt-llm","client_id":"cid"}"#,
            "dev.himalaya.colab.slot::acct-A": #"{"token":"acc-llm","refresh_token":"rt-llm","client_id":"cid"}"#
        ]
        try AtomicFileStore.writeAtomically(
            try JSONSerialization.data(withJSONObject: initKeyring),
            to: keyringFile,
            permissions: 0o600
        )

        let fakeColab = binDir.appendingPathComponent("colab")
        try writeExecutable(
            """
            #!\(py.path)
            import pathlib, sys
            args = sys.argv[1:]
            if "exec" in args:
                payload = sys.stdin.read()
                pathlib.Path("\(scriptFile.path)").write_text(payload, encoding="utf-8")
                sys.exit(0)
            sys.exit(2)
            """,
            at: fakeColab
        )

        let paths = AppSupportPaths(rootURL: appSupportRoot)
        try paths.ensureBaseDirectories()
        let regJSON = #"{"schemaVersion":1,"accounts":[{"id":"acct-A","email":"alpha@example.com","isActive":true,"isExpired":false}]}"#
        try AtomicFileStore.writeAtomically(
            Data(regJSON.utf8),
            to: paths.computeAccountsDirectoryURL.appendingPathComponent("accounts.json"),
            permissions: 0o600
        )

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
            secretStore: ComputeSecretStore(paths: paths),
            proxyConfigProvider: { ProxyConfig(routingMode: .direct) },
            toolchainProvider: { snapshot },
            baseEnvironmentProvider: { baseEnv },
            homeDirectoryURL: fakeHome,
            logCenter: nil
        )

        var draft = ComputeDraftConfig.defaultConfig(for: .llm)
        draft.customModelRepoID = "bartowski/Qwen2.5-0.5B-Instruct-GGUF"
        draft.quantization = .q6_K
        draft.localPort = 8000

        try await runner.bootstrapWorkload(accountID: "acct-A", sessionName: "sess-llm", config: draft, onProgress: { _ in })
        let script = String(decoding: try AtomicFileStore.readData(at: scriptFile), as: UTF8.self)

        #expect(script.contains("--host\", \"127.0.0.1\""))
        #expect(script.contains("\"-ngl\", \"99\""))
        #expect(script.contains("CONTEXT_WINDOW = 65536"))
        #expect(script.contains("\"-c\", str(CONTEXT_WINDOW)"))
        #expect(script.contains("\"--alias\", MODEL_ALIAS"))
        #expect(script.contains("\"--jinja\""))
        #expect(script.contains("\"-fa\", \"on\""))
        #expect(script.contains("\"-ctk\", \"q8_0\", \"-ctv\", \"q8_0\""))
        #expect(script.contains("/health"))
        #expect(script.contains("/usr/local/cuda/lib64"))

        // Verify curated built-in llama31-8b maps non-GGUF official repo to verified GGUF repo
        // while keeping requiresHFToken == true gate intact.
        #expect(ComputeModelCatalog.model(id: "llama31-8b")?.requiresHFToken == true)
        var llamaDraft = ComputeDraftConfig.defaultConfig(for: .llm)
        llamaDraft.modelID = "llama31-8b"
        llamaDraft.customModelRepoID = nil
        try await runner.bootstrapWorkload(accountID: "acct-A", sessionName: "sess-llama31", config: llamaDraft, onProgress: { _ in })
        let llamaScript = String(decoding: try AtomicFileStore.readData(at: scriptFile), as: UTF8.self)
        #expect(llamaScript.contains(#"MODEL_REPO = "bartowski/Meta-Llama-3.1-8B-Instruct-GGUF""#))

        // Execute extracted `_match_quant`, `_gguf_shard_stem`, and `_pick_gguf_files` via mocked urlopen
        let check = await AsyncProcessRunner.run(
            executable: py,
            arguments: [
                "-c",
                """
                import ast, io, json, re, sys, urllib.request

                src = open(sys.argv[1], "r", encoding="utf-8").read()
                assert "\\x00" not in src
                tree = ast.parse(src, filename="<llm-bootstrap>")
                compile(tree, "<llm-bootstrap>", "exec")

                ns = {"re": re, "json": json, "urllib": urllib}
                for node in tree.body:
                    if isinstance(node, ast.FunctionDef) and node.name in ("_gguf_shard_stem", "_match_quant", "_pick_gguf_files"):
                        mod = ast.Module(body=[node], type_ignores=[])
                        exec(compile(mod, "<fn>", "exec"), ns)

                class FakeResp:
                    def __init__(self, payload):
                        self._data = json.dumps(payload).encode("utf-8")
                    def read(self):
                        return self._data
                    def __enter__(self):
                        return self
                    def __exit__(self, *a):
                        return False

                # Case 1: bartowski repo with both Q6_K and Q6_K_L -> must pick ONLY Q6_K.gguf!
                bartowski_tree = [
                    {"type": "file", "path": "Qwen2.5-0.5B-Instruct-Q4_K_M.gguf", "lfs": {"size": 397808192}},
                    {"type": "file", "path": "Qwen2.5-0.5B-Instruct-Q6_K.gguf", "lfs": {"size": 505736768}},
                    {"type": "file", "path": "Qwen2.5-0.5B-Instruct-Q6_K_L.gguf", "lfs": {"size": 505736768}},
                    {"type": "file", "path": "Qwen2.5-0.5B-Instruct-Q8_0.gguf", "lfs": {"size": 531068480}},
                ]
                urllib.request.urlopen = lambda req, timeout=30: FakeResp(bartowski_tree)
                files, total = ns["_pick_gguf_files"]("bartowski/Qwen2.5-0.5B-Instruct-GGUF", None, "Q6_K")
                assert files == ["Qwen2.5-0.5B-Instruct-Q6_K.gguf"], f"unexpected files: {files}"
                assert total == 505736768

                # Case 2: sharded GGUF model -> must keep all shards of one stem in sorted order
                sharded_tree = [
                    {"type": "file", "path": "Model-Q4_K_M-00002-of-00002.gguf", "lfs": {"size": 200}},
                    {"type": "file", "path": "Model-Q4_K_M-00001-of-00002.gguf", "lfs": {"size": 300}},
                    {"type": "file", "path": "Model-Q4_K_M-extra.gguf", "lfs": {"size": 999}},
                ]
                urllib.request.urlopen = lambda req, timeout=30: FakeResp(sharded_tree)
                s_files, s_total = ns["_pick_gguf_files"]("org/Sharded-GGUF", None, "Q4_K_M")
                assert s_files == ["Model-Q4_K_M-00001-of-00002.gguf", "Model-Q4_K_M-00002-of-00002.gguf"], f"unexpected shards: {s_files}"
                assert s_total == 500
                print("LLM_GGUF_PICKER_VERIFIED_OK")
                """,
                scriptFile.path
            ],
            timeout: .seconds(15)
        )
        #expect(check.exitCode == 0, "stderr: \(check.stderr)")
        #expect(check.stdout.contains("LLM_GGUF_PICKER_VERIFIED_OK"))
    }

    @Test("15. proxy_guard injects websocket suppress_origin=True, openLocalTunnel catches delayed 403 & fast-paths ready port, and allocate maps Service Unavailable/ReadTimeout + injects request timeout")
    func realColabFieldFixesRegressionContract() async throws {
        let py = try python3URL()
        let dir = try makeTempDir("phase4-field-fixes")
        defer { try? FileManager.default.removeItem(at: dir) }

        // 1. Verify proxy_guard.py injects suppress_origin=True on websocket.WebSocket.connect (0.8.0 compat)
        //    while respecting an explicit caller-supplied suppress_origin value (0.8.1+ compat).
        let siteDir = dir.appendingPathComponent("site", isDirectory: true)
        try FileManager.default.createDirectory(at: siteDir.appendingPathComponent("colab_cli"), withIntermediateDirectories: true)
        try Data("class Client:\n    def assign(self): return 'ok'\n".utf8)
            .write(to: siteDir.appendingPathComponent("colab_cli/client.py"))
        try Data("""
            import json, os, websocket
            def main():
                ws = websocket.WebSocket()
                r1 = ws.connect("wss://example.com/colab/ssh", header=["X-Test: 1"])
                r2 = ws.connect("wss://example.com/colab/ssh", suppress_origin=False)
                print("WS_SHIM:" + json.dumps([r1, r2]))
            """.utf8)
            .write(to: siteDir.appendingPathComponent("colab_cli/cli.py"))
        try Data().write(to: siteDir.appendingPathComponent("colab_cli/__init__.py"))
        try Data("""
            class WebSocket:
                def connect(self, url, **options):
                    return {"url": url, "suppress_origin": options.get("suppress_origin")}
            """.utf8)
            .write(to: siteDir.appendingPathComponent("websocket.py"))

        let proxyGuardPath = dir.appendingPathComponent("proxy_guard.py")
        try Data(ColabPythonBridgeScripts.proxyGuard.utf8).write(to: proxyGuardPath)
        let shimOut = await AsyncProcessRunner.run(
            executable: py,
            arguments: [proxyGuardPath.path, "ssh", "--proxy-mode"],
            environment: ["PATH": "/usr/bin:/bin", "PYTHONPATH": siteDir.path],
            timeout: .seconds(15)
        )
        #expect(shimOut.exitCode == 0, "stderr: \(shimOut.stderr)")
        #expect(shimOut.stdout.contains(#""suppress_origin": true"#))
        #expect(shimOut.stdout.contains(#""suppress_origin": false"#))

        // 2. Verify openLocalTunnel catches delayed 403 exit (at 450ms) instead of falsely reporting success,
        //    and fast-paths return as soon as 127.0.0.1:<localPort> accepts TCP connect.
        let fakeHome = dir.appendingPathComponent("home", isDirectory: true)
        let appSupportRoot = dir.appendingPathComponent("app-support", isDirectory: true)
        let keyringFile = dir.appendingPathComponent("keyring.json")
        let reqTimeoutCapture = dir.appendingPathComponent("captured-req-timeout.txt")
        let colabFailMode = dir.appendingPathComponent("colab-fail-mode.txt")
        try FileManager.default.createDirectory(at: fakeHome, withIntermediateDirectories: true)
        try installFakeKeyringModule(in: siteDir)

        let initKeyring: [String: String] = [
            "google-colab-cli::oauth_token": #"{"token":"acc-field","refresh_token":"rt-field","client_id":"cid"}"#,
            "dev.himalaya.colab.slot::acct-A": #"{"token":"acc-field","refresh_token":"rt-field","client_id":"cid"}"#
        ]
        try AtomicFileStore.writeAtomically(
            try JSONSerialization.data(withJSONObject: initKeyring),
            to: keyringFile,
            permissions: 0o600
        )

        let paths = AppSupportPaths(rootURL: appSupportRoot)
        try paths.ensureBaseDirectories()
        let regJSON = #"{"schemaVersion":1,"accounts":[{"id":"acct-A","email":"field@example.com","isActive":true,"isExpired":false}]}"#
        try AtomicFileStore.writeAtomically(
            Data(regJSON.utf8),
            to: paths.computeAccountsDirectoryURL.appendingPathComponent("accounts.json"),
            permissions: 0o600
        )

        let fakeColab = dir.appendingPathComponent("colab")
        try writeExecutable(
            """
            #!\(py.path)
            import os, pathlib, sys
            pathlib.Path("\(reqTimeoutCapture.path)").write_text(os.environ.get("COLAB_CLI_REQUEST_TIMEOUT", ""), encoding="utf-8")
            mode = pathlib.Path("\(colabFailMode.path)").read_text(encoding="utf-8").strip()
            if mode == "service_unavailable":
                sys.stderr.write("ColabRequestError: Failed to issue request POST .../tun/m/assign: Service Unavailable\\n")
                sys.exit(1)
            if mode == "read_timeout":
                sys.stderr.write("requests.exceptions.ReadTimeout: HTTPSConnectionPool: Read timed out.\\n")
                sys.exit(1)
            sys.exit(2)
            """,
            at: fakeColab
        )

        let sshModeFile = dir.appendingPathComponent("ssh-mode.txt")
        let fakeSSH = dir.appendingPathComponent("fake-ssh")
        try writeExecutable(
            """
            #!\(py.path)
            import pathlib, socket, sys, time
            mode = pathlib.Path("\(sshModeFile.path)").read_text(encoding="utf-8").strip()
            if mode == "delayed_403":
                time.sleep(0.45)
                sys.stderr.write("[colab] Forbidden (HTTP 403): the server refused this request\\n")
                sys.stderr.flush()
                sys.exit(255)
            if mode.startswith("bind:"):
                port = int(mode.split(":", 1)[1])
                srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
                srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
                srv.bind(("127.0.0.1", port))
                srv.listen(4)
                time.sleep(30)
            sys.exit(1)
            """,
            at: fakeSSH
        )

        let logCenter = AppLogCenter(capacity: 64)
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
        let coordinator = ColabSlotCoordinator(
            paths: paths,
            proxyConfigProvider: { ProxyConfig(routingMode: .direct) },
            toolchainProvider: { snapshot },
            baseEnvironmentProvider: { baseEnv },
            homeDirectoryURL: fakeHome,
            logCenter: logCenter
        )
        let runner = ColabCLIRunner(
            paths: paths,
            slotCoordinator: coordinator,
            secretStore: ComputeSecretStore(paths: paths),
            proxyConfigProvider: { ProxyConfig(routingMode: .direct) },
            toolchainProvider: { snapshot },
            baseEnvironmentProvider: { baseEnv },
            homeDirectoryURL: fakeHome,
            sshExecutableURL: fakeSSH,
            tunnelStartupGracePeriod: .seconds(4),
            logCenter: logCenter
        )

        // 2a. Allocate Service Unavailable (no "503" literal) -> .allocationCapacity503 + COLAB_CLI_REQUEST_TIMEOUT=50
        try Data("service_unavailable".utf8).write(to: colabFailMode)
        do {
            _ = try await runner.allocateSession(
                request: ComputeAllocationRequest(
                    accountID: "acct-A",
                    sessionName: "t4-test",
                    accelerator: .t4,
                    requestHighMem: false,
                    require80GB: false
                )
            )
            Issue.record("Expected allocationCapacity503 on Service Unavailable")
        } catch let err as ComputeBackendError {
            #expect(err == .allocationCapacity503)
        }
        let capturedTimeout = String(decoding: try AtomicFileStore.readData(at: reqTimeoutCapture), as: UTF8.self)
        #expect(capturedTimeout == "50")

        // 2b. Allocate ReadTimeout -> .allocationCapacity503
        try Data("read_timeout".utf8).write(to: colabFailMode)
        do {
            _ = try await runner.allocateSession(
                request: ComputeAllocationRequest(
                    accountID: "acct-A",
                    sessionName: "t4-test-2",
                    accelerator: .t4,
                    requestHighMem: false,
                    require80GB: false
                )
            )
            Issue.record("Expected allocationCapacity503 on ReadTimeout")
        } catch let err as ComputeBackendError {
            #expect(err == .allocationCapacity503)
        }

        // 2c. Delayed HTTP 403 at 450ms -> intercepted (NOT falsely reported healthy!) and logged to AppLogCenter
        let freePort1 = try allocateEphemeralLoopbackPort()
        try Data("delayed_403".utf8).write(to: sshModeFile)
        do {
            _ = try await runner.openLocalTunnel(
                accountID: "acct-A",
                sessionName: "sess-403",
                endpoint: "m-s-403",
                localPort: freePort1,
                remotePort: 8000
            )
            Issue.record("Expected ssh_tunnel_forbidden_403 on delayed 403")
        } catch let err as ComputeBackendError {
            #expect(err == .backendFailure(code: "ssh_tunnel_forbidden_403"))
        }

        // 2d. Healthy tunnel binding loopback port -> fast-path return well under the 4s grace period
        let freePort2 = try allocateEphemeralLoopbackPort()
        try Data("bind:\(freePort2)".utf8).write(to: sshModeFile)
        let startedAt = ContinuousClock.now
        let handle = try await runner.openLocalTunnel(
            accountID: "acct-A",
            sessionName: "sess-ok",
            endpoint: "m-s-fast",
            localPort: freePort2,
            remotePort: 8000
        )
        let elapsed = ContinuousClock.now - startedAt
        #expect(handle.localPort == freePort2)
        #expect(elapsed < .seconds(2), "Expected fast-path loopback readiness return under 2s, took \(elapsed)")
        #expect(await runner.isLocalTunnelAlive(endpoint: "m-s-fast") == true)
        let warnCountBeforeClose = logCenter.snapshot().entries.filter {
            $0.source == "ComputeTunnel" && $0.message.contains("exited unexpectedly")
        }.count
        await runner.closeLocalTunnel(endpoint: "m-s-fast")
        #expect(await runner.isLocalTunnelAlive(endpoint: "m-s-fast") == false)
        try await Task.sleep(for: .milliseconds(100))
        let warnCountAfterClose = logCenter.snapshot().entries.filter {
            $0.source == "ComputeTunnel" && $0.message.contains("exited unexpectedly")
        }.count
        #expect(warnCountAfterClose == warnCountBeforeClose, "Intentional closeLocalTunnel must not emit false unexpected-exit warning (e.g. code 143)")
    }

    private func allocateEphemeralLoopbackPort() throws -> Int {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw NSError(domain: "ColabInfraContractTests", code: 2)
        }
        defer { _ = Darwin.close(fd) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let bindRC = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRC == 0 else {
            throw NSError(domain: "ColabInfraContractTests", code: 3)
        }
        var boundAddr = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameRC = withUnsafeMutablePointer(to: &boundAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.getsockname(fd, sockPtr, &len)
            }
        }
        guard nameRC == 0 else {
            throw NSError(domain: "ColabInfraContractTests", code: 4)
        }
        return Int(UInt16(bigEndian: boundAddr.sin_port))
    }

    @Test("16. Hardening contracts: pending_backup self-heal, cancellable lock/OAuth, pendingOAuth stop bridge, tunnel fail-closed/port-drop, quoted redaction, Rich Traceback tail, and strict parsers")
    func hardeningContractsPendingBackupCancelReauthTunnelAndParsers() async throws {
        let dir = try makeTempDir("hardening-contracts")
        defer { try? FileManager.default.removeItem(at: dir) }

        let py = try python3URL()
        let fakeHome = dir.appendingPathComponent("home", isDirectory: true)
        let appSupportRoot = dir.appendingPathComponent("app-support", isDirectory: true)
        let siteDir = dir.appendingPathComponent("site", isDirectory: true)
        let keyringFile = dir.appendingPathComponent("keyring.json")
        let orderLog = dir.appendingPathComponent("events.log")
        try FileManager.default.createDirectory(at: fakeHome, withIntermediateDirectories: true)
        try installFakeKeyringModule(in: siteDir)

        let tokenA = #"{"token":"acc-A","refresh_token":"rt-A","client_id":"cid"}"#
        let tokenB = #"{"token":"acc-B","refresh_token":"rt-B","client_id":"cid"}"#
        let encodedTokenA = String(decoding: try JSONEncoder().encode(tokenA), as: UTF8.self)
        let orphanBackupPayload = #"{"present":true,"value":\#(encodedTokenA)}"#
        let seeded: [String: String] = [
            "dev.himalaya.colab.slot::__himalaya_pending_add_backup__": orphanBackupPayload,
            "dev.himalaya.colab.slot::acct-A": tokenA,
            "dev.himalaya.colab.slot::acct-B": tokenB
        ]
        try AtomicFileStore.writeAtomically(try JSONEncoder().encode(seeded), to: keyringFile, permissions: 0o600)

        let fakeColabCliDir = siteDir.appendingPathComponent("colab_cli", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeColabCliDir, withIntermediateDirectories: true)
        try AtomicFileStore.writeAtomically(Data("".utf8), to: fakeColabCliDir.appendingPathComponent("__init__.py"), permissions: 0o600)
        try AtomicFileStore.writeAtomically(
            Data("""
            import json
            class Credentials:
                def __init__(self, info):
                    self.info = dict(info)
                    self.expired = False
                    self.refresh_token = info.get("refresh_token")
                @classmethod
                def from_authorized_user_info(cls, info):
                    return cls(info)
            """.utf8),
            to: siteDir.appendingPathComponent("google/oauth2/credentials.py"),
            permissions: 0o600
        )
        try FileManager.default.createDirectory(at: siteDir.appendingPathComponent("google/auth/transport", isDirectory: true), withIntermediateDirectories: true)
        try AtomicFileStore.writeAtomically(Data("".utf8), to: siteDir.appendingPathComponent("google/__init__.py"), permissions: 0o600)
        try AtomicFileStore.writeAtomically(Data("".utf8), to: siteDir.appendingPathComponent("google/oauth2/__init__.py"), permissions: 0o600)
        try AtomicFileStore.writeAtomically(Data("".utf8), to: siteDir.appendingPathComponent("google/auth/__init__.py"), permissions: 0o600)
        try AtomicFileStore.writeAtomically(
            Data("class Request:\n    pass\nclass AuthorizedSession:\n    def __init__(self, creds):\n        self.creds = creds\n".utf8),
            to: siteDir.appendingPathComponent("google/auth/transport/requests.py"),
            permissions: 0o600
        )
        try AtomicFileStore.writeAtomically(
            Data("""
            import os
            class _Assign:
                def __init__(self, ep):
                    self.endpoint = ep
            class Prod:
                pass
            class Client:
                def __init__(self, prod, session):
                    self.session = session
                def unassign(self, endpoint):
                    with open(\(String(reflecting: orderLog.path)), "a", encoding="utf-8") as fh:
                        fh.write(f"UNASSIGN:{endpoint}\\n")
                def list_assignments(self):
                    return []
            """.utf8),
            to: fakeColabCliDir.appendingPathComponent("client.py"),
            permissions: 0o600
        )
        try AtomicFileStore.writeAtomically(
            Data("""
            import json, os
            class _Store:
                def list(self):
                    return {}
                def remove(self, name):
                    pass
            class _State:
                config_path = ""
                store = _Store()
                client = None
            state = _State()
            """.utf8),
            to: fakeColabCliDir.appendingPathComponent("common.py"),
            permissions: 0o600
        )

        let fakeColab = dir.appendingPathComponent("colab")
        try writeExecutable(
            """
            #!\(py.path)
            import json, sys, keyring
            args = sys.argv[1:]
            if "whoami" in args:
                active = keyring.get_password("google-colab-cli", "oauth_token")
                if active:
                    info = json.loads(active)
                    print("alpha@example.com" if info.get("refresh_token") == "rt-A" else "beta@example.com")
                    sys.exit(0)
                sys.stderr.write("https://accounts.google.com/o/oauth2/auth?client_id=test&scope=colab\\n")
                sys.stderr.flush()
                code = sys.stdin.readline().strip()
                if code == "VALID_BETA_CODE":
                    keyring.set_password("google-colab-cli", "oauth_token", json.dumps({"token":"acc-beta-reauth","refresh_token":"rt-beta-reauth","client_id":"cid"}))
                    print("beta@example.com")
                    sys.exit(0)
                sys.exit(1)
            sys.exit(0)
            """,
            at: fakeColab
        )

        let fakeSSHNoBind = dir.appendingPathComponent("fake-ssh-nobind")
        try writeExecutable(
            """
            #!/bin/sh
            trap 'exit 0' TERM
            sleep 30
            """,
            at: fakeSSHNoBind
        )

        let paths = AppSupportPaths(rootURL: appSupportRoot)
        try paths.ensureBaseDirectories()
        let regJSON = """
        {
          "schemaVersion": 1,
          "accounts": [
            {"id":"acct-A","email":"alpha@example.com","isActive":true,"isExpired":false},
            {"id":"acct-B","email":"beta@example.com","isActive":false,"isExpired":false}
          ]
        }
        """
        try AtomicFileStore.writeAtomically(
            Data(regJSON.utf8),
            to: paths.computeAccountsDirectoryURL.appendingPathComponent("accounts.json"),
            permissions: 0o600
        )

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
        let coordinator = ColabSlotCoordinator(
            paths: paths,
            proxyConfigProvider: { ProxyConfig(routingMode: .direct) },
            toolchainProvider: { snapshot },
            baseEnvironmentProvider: { baseEnv },
            homeDirectoryURL: fakeHome,
            logCenter: nil
        )

        // 1. Orphaned __himalaya_pending_add_backup__ auto-heals via rollback-add when pendingOAuth == nil
        let recoveredURL = try await coordinator.prepareAccountSlot(accountID: "acct-B")
        #expect(recoveredURL.lastPathComponent == "colab-state.json")
        let keyringAfterHeal = try JSONDecoder().decode([String: String].self, from: AtomicFileStore.readData(at: keyringFile))
        #expect(keyringAfterHeal["dev.himalaya.colab.slot::__himalaya_pending_add_backup__"] == nil)
        #expect(keyringAfterHeal["google-colab-cli::oauth_token"] == tokenB)
        let keyStatusAfterHeal = try await coordinator.inspectKeyringStatus()
        #expect(keyStatusAfterHeal.hasPendingBackup == false)

        // 2. Cancellable acquireSlotLock: while task 1 holds slotLock, cancelled task 2 fails in < 0.4s without waiting for task 1
        let lockHeldReady = AsyncStream<Void>.makeStream()
        let holderTask = Task {
            try await coordinator.withExclusiveAccountSlot(accountID: "acct-A") { _ in
                lockHeldReady.continuation.yield()
                try await Task.sleep(for: .seconds(5))
            }
        }
        for await _ in lockHeldReady.stream { break }
        let cancelStart = ContinuousClock.now
        let blockedWaiter = Task {
            _ = try await coordinator.prepareAccountSlot(accountID: "acct-B")
        }
        try await Task.sleep(for: .milliseconds(40))
        blockedWaiter.cancel()
        do {
            _ = try await blockedWaiter.value
            Issue.record("Expected cancelled slot lock waiter to throw")
        } catch let err as ComputeBackendError {
            #expect(err == .cancelled)
        } catch is CancellationError {
            // acceptable
        }
        #expect(ContinuousClock.now - cancelStart < .milliseconds(600))
        holderTask.cancel()
        _ = try? await holderTask.value

        // 3. While pendingOAuth != nil, stopAndVerifySession MUST bypass slotLock via direct bridge & stop billable VM
        _ = try await coordinator.beginAccountAuthorization(reauthorizingAccountID: nil)
        #expect(await coordinator.isOAuthInProgress == true)
        let runner = ColabCLIRunner(
            paths: paths,
            slotCoordinator: coordinator,
            secretStore: ComputeSecretStore(paths: paths),
            proxyConfigProvider: { ProxyConfig(routingMode: .direct) },
            toolchainProvider: { snapshot },
            baseEnvironmentProvider: { baseEnv },
            homeDirectoryURL: fakeHome,
            sshExecutableURL: fakeSSHNoBind,
            stopVerificationTimeout: .milliseconds(300),
            stopVerificationPollInterval: .milliseconds(50),
            tunnelStartupGracePeriod: .milliseconds(150),
            logCenter: nil
        )
        let oauthStop = try await runner.stopAndVerifySession(
            accountID: "acct-A",
            endpoint: "m-s-billing-during-oauth",
            sessionName: "named-sess",
            saveToDrive: false
        )
        #expect(oauthStop.verifiedStopped == true)
        await coordinator.cancelAccountAuthorization()
        #expect(await coordinator.isOAuthInProgress == false)

        // 4. Reauth email mismatch does not overwrite acct-A with email owned by acct-B
        let challenge = try await coordinator.beginAccountAuthorization(reauthorizingAccountID: "acct-A")
        #expect(challenge.authorizationURL.host == "accounts.google.com")
        let switchedAcct = try await coordinator.completeAccountAuthorization(
            authorizationCode: "VALID_BETA_CODE",
            reauthorizingAccountID: "acct-A"
        )
        #expect(switchedAcct.email == "beta@example.com")
        #expect(switchedAcct.id == "acct-B")
        let allAccounts = try await coordinator.listAccounts()
        #expect(allAccounts.filter { $0.email == "beta@example.com" }.count == 1)
        #expect(allAccounts.first(where: { $0.id == "acct-A" })?.email == "alpha@example.com")

        // 5. openLocalTunnel .graceElapsed fail-closed (no port listener -> terminates process & throws .proxyOffline)
        let unboundPort = try reserveFreeLoopbackPort()
        do {
            _ = try await runner.openLocalTunnel(
                accountID: "acct-A",
                sessionName: nil,
                endpoint: "m-s-unbound-1",
                localPort: unboundPort,
                remotePort: 8000
            )
            Issue.record("Expected openLocalTunnel to fail closed when port never binds during gracePeriod")
        } catch let err as ComputeBackendError {
            #expect(err == .proxyOffline)
        }
        #expect(await runner.activeTunnelRecord(for: "m-s-unbound-1") == nil)

        // 6. sanitizeLogSummary quoted token redaction & Rich Traceback tail preservation
        let quotedMsg = "Auth error token='hf_QuoteSecret12345' key=\"MySecretKeyValue\" bare hf_AnotherSecret999999"
        let scrubbed = ColabCLIRunner.sanitizeLogSummary(quotedMsg, maxChars: 240)
        #expect(!scrubbed.contains("hf_QuoteSecret12345"))
        #expect(!scrubbed.contains("MySecretKeyValue"))
        #expect(!scrubbed.contains("hf_AnotherSecret999999"))
        #expect(scrubbed.contains("[REDACTED]"))

        let richTraceback = """
        ╭─────────────────────────────── Traceback (most recent call last) ────────────────────────────────╮
        │ /opt/homebrew/lib/python3.12/site-packages/colab_cli/cli.py:142 in new                           │
        │   140     client = common.state.client                                                           │
        │   141     client.assign(endpoint)                                                                │
        │   142     # lots of padding frame context to push past 240 characters easily                     │
        │   143     # extra frame info extra frame info extra frame info extra frame info                  │
        ╰──────────────────────────────────────────────────────────────────────────────────────────────────╯
        RuntimeError: GPU quota temporarily exhausted on backend
        """
        let tbSummary = ColabCLIRunner.sanitizeLogSummary(richTraceback, maxChars: 200)
        #expect(tbSummary.count <= 200)
        #expect(tbSummary.contains("RuntimeError: GPU quota temporarily exhausted on backend"))

        // 7. Strict endpoint & plain-text session parser rejection
        #expect(!ColabCLIRunner.isValidEndpoint("-v"))
        #expect(!ColabCLIRunner.isValidEndpoint("404"))
        #expect(!ColabCLIRunner.isValidEndpoint("endpoint"))
        #expect(!ColabCLIRunner.isValidEndpoint("ep..1"))
        #expect(ColabCLIRunner.isValidEndpoint("m-s-abc123"))
        #expect(ColabCLIRunner.isValidEndpoint("ep-1"))
        let noiseSessions = ColabCLIRunner.parseServerSessions(
            stdout: "An error occurred while contacting server\n404 Not Found\n[?] m-s-real-1 | Hardware: T4 | Shape: Standard\n",
            accountID: "acct-A",
            localManagedByEndpoint: [:]
        )
        #expect(noiseSessions.count == 1)
        #expect(noiseSessions.first?.endpoint == "m-s-real-1")
    }

    @Test("17. Concurrent GGUF ThreadPoolExecutor + Range resume + fallback and ComfyUI uv fallback + MODEL_REPO auto-download contracts")
    func ggufConcurrentResumableDownloadAndComfyUIAutoDownloadContracts() async throws {
        let py = try python3URL()
        let dir = try makeTempDir("gguf-comfy-dl")
        defer { try? FileManager.default.removeItem(at: dir) }

        let fakeHome = dir.appendingPathComponent("home", isDirectory: true)
        let appSupportRoot = dir.appendingPathComponent("app-support", isDirectory: true)
        let siteDir = dir.appendingPathComponent("site", isDirectory: true)
        let keyringFile = dir.appendingPathComponent("keyring.json")
        let capturedScriptFile = dir.appendingPathComponent("captured.py")
        try FileManager.default.createDirectory(at: fakeHome, withIntermediateDirectories: true)
        try installFakeKeyringModule(in: siteDir)

        let tokenA = #"{"token":"acc-A","refresh_token":"rt-A","client_id":"cid"}"#
        try AtomicFileStore.writeAtomically(
            try JSONEncoder().encode([
                "google-colab-cli::oauth_token": tokenA,
                "dev.himalaya.colab.slot::acct-A": tokenA
            ]),
            to: keyringFile,
            permissions: 0o600
        )

        let fakeColab = dir.appendingPathComponent("colab")
        try writeExecutable(
            """
            #!\(py.path)
            import sys
            args = sys.argv[1:]
            if "exec" in args:
                assert "--env" not in args
                with open("\(capturedScriptFile.path)", "w", encoding="utf-8") as fh:
                    fh.write(sys.stdin.read())
                sys.exit(0)
            sys.exit(2)
            """,
            at: fakeColab
        )

        let paths = AppSupportPaths(rootURL: appSupportRoot)
        try paths.ensureBaseDirectories()
        let regJSON = #"{"schemaVersion":1,"accounts":[{"id":"acct-A","email":"alpha@example.com","isActive":true,"isExpired":false}]}"#
        try AtomicFileStore.writeAtomically(
            Data(regJSON.utf8),
            to: paths.computeAccountsDirectoryURL.appendingPathComponent("accounts.json"),
            permissions: 0o600
        )

        let secretStore = ComputeSecretStore(paths: paths)
        try await secretStore.setToken("hf_test_tok", for: .huggingFaceToken)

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
            logCenter: nil
        )

        var llmDraft = ComputeDraftConfig.defaultConfig(for: .llm)
        llmDraft.customModelRepoID = "org/Sharded-Test-GGUF"
        try await runner.bootstrapWorkload(accountID: "acct-A", sessionName: "sess-gguf", config: llmDraft, onProgress: { _ in })
        let llmScript = String(decoding: try AtomicFileStore.readData(at: capturedScriptFile), as: UTF8.self)
        let llmScriptFile = dir.appendingPathComponent("llm-workload.py")
        try AtomicFileStore.writeAtomically(Data(llmScript.utf8), to: llmScriptFile, permissions: 0o600)

        var comfyDraft = ComputeDraftConfig.defaultConfig(for: .comfyui)
        comfyDraft.modelID = "flux-schnell"
        comfyDraft.mountDrive = true
        try await runner.bootstrapWorkload(accountID: "acct-A", sessionName: "sess-comfy", config: comfyDraft, onProgress: { _ in })
        let comfyScript = String(decoding: try AtomicFileStore.readData(at: capturedScriptFile), as: UTF8.self)
        let comfyScriptFile = dir.appendingPathComponent("comfy-workload.py")
        try AtomicFileStore.writeAtomically(Data(comfyScript.utf8), to: comfyScriptFile, permissions: 0o600)

        #expect(comfyScript.contains(#"MODEL_REPO = "black-forest-labs/FLUX.1-schnell""#))
        #expect(comfyScript.contains("shutil.which(\"uv\")"))
        #expect(comfyScript.contains("\"--output-directory\""))
        #expect(llmScript.contains("ThreadPoolExecutor"))
        #expect(llmScript.contains("min(4, len(missing))"))

        // Execute real extracted Python functions against a loopback ThreadingHTTPServer (127.0.0.1:0)
        let workDir = dir.appendingPathComponent("work", isDirectory: true)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)

        let pyTest = await AsyncProcessRunner.run(
            executable: py,
            arguments: [
                "-c",
                """
                import ast, concurrent.futures, http.server, io, json, os, re, shutil, socketserver, subprocess, sys, threading, time, urllib.error, urllib.parse, urllib.request

                llm_src = open(sys.argv[1], "r", encoding="utf-8").read()
                comfy_src = open(sys.argv[2], "r", encoding="utf-8").read()
                work_dir = sys.argv[3]

                assert "\\x00" not in llm_src and "\\x00" not in comfy_src
                llm_tree = ast.parse(llm_src, filename="<llm>")
                compile(llm_tree, "<llm>", "exec")
                comfy_tree = ast.parse(comfy_src, filename="<comfy>")
                compile(comfy_tree, "<comfy>", "exec")

                ns = {
                    "concurrent": concurrent,
                    "json": json,
                    "os": os,
                    "re": re,
                    "shutil": shutil,
                    "subprocess": subprocess,
                    "sys": sys,
                    "threading": threading,
                    "time": time,
                    "urllib": urllib,
                    "_EMIT_LOCK": threading.Lock(),
                }
                needed = {
                    "_emit",
                    "_parse_content_range_total",
                    "_parse_content_range_start",
                    "_download_file_resumable",
                    "_download_gguf_via_urllib",
                    "_download_gguf_files",
                    "_pick_comfyui_checkpoint",
                    "_ensure_comfyui_model",
                    "_install_comfyui_requirements",
                }
                for node in comfy_tree.body:
                    if isinstance(node, ast.FunctionDef) and node.name in needed:
                        exec(compile(ast.Module(body=[node], type_ignores=[]), f"<{node.name}>", "exec"), ns)

                # Spin up real loopback ThreadingHTTPServer (127.0.0.1:0) supporting HF tree API + HTTP Range 206/200/416
                shards = {
                    "shard-00001-of-00004.gguf": b"A" * 4096 + b"B" * 4096,
                    "shard-00002-of-00004.gguf": b"C" * 6144,
                    "shard-00003-of-00004.gguf": b"D" * 5120,
                    "shard-00004-of-00004.gguf": b"E" * 7168,
                }
                comfy_weights = b"SAFETENSORS_HEADER_" + (b"Z" * 10240)
                comfy_tree_payload = [
                    {"type": "file", "path": "ae.safetensors", "lfs": {"size": 335544320}},
                    {"type": "file", "path": "text_encoder/model.safetensors", "lfs": {"size": 246000000}},
                    {"type": "file", "path": "vae/diffusion_pytorch_model.safetensors", "lfs": {"size": 335544320}},
                    {"type": "file", "path": "flux1-schnell.safetensors", "lfs": {"size": len(comfy_weights)}},
                    {"type": "file", "path": "flux1-schnell.ckpt", "lfs": {"size": len(comfy_weights)}},
                ]
                sdxl_tree_payload = [
                    {"type": "file", "path": "unet/diffusion_pytorch_model.safetensors", "lfs": {"size": 5000000000}},
                    {"type": "file", "path": "sd_xl_base_1.0_0.9vae.safetensors", "lfs": {"size": 6938078334}},
                    {"type": "file", "path": "sd_xl_base_1.0.safetensors", "lfs": {"size": 6938078334}},
                ]

                state_lock = threading.Lock()
                dl_stats = {"active": 0, "max_concurrent": 0}
                requests_log = []

                class Handler(http.server.BaseHTTPRequestHandler):
                    def log_message(self, fmt, *args):
                        pass

                    def do_GET(self):
                        auth = self.headers.get("Authorization")
                        rng = self.headers.get("Range")
                        with state_lock:
                            requests_log.append({"path": self.path, "auth": auth, "range": rng})
                        if self.path == "/api/models/org/comfy-flux/tree/main?recursive=true":
                            body = json.dumps(comfy_tree_payload).encode("utf-8")
                            self.send_response(200)
                            self.send_header("Content-Length", str(len(body)))
                            self.end_headers()
                            self.wfile.write(body)
                            return
                        if self.path == "/api/models/org/sdxl/tree/main?recursive=true":
                            body = json.dumps(sdxl_tree_payload).encode("utf-8")
                            self.send_response(200)
                            self.send_header("Content-Length", str(len(body)))
                            self.end_headers()
                            self.wfile.write(body)
                            return

                        payload = None
                        force_200_on_range = False
                        if self.path.startswith("/org/sharded/resolve/main/"):
                            fname = self.path.split("/resolve/main/", 1)[1]
                            payload = shards.get(fname)
                            force_200_on_range = (fname == "shard-00004-of-00004.gguf")
                        elif self.path == "/org/comfy-flux/resolve/main/flux1-schnell.safetensors":
                            payload = comfy_weights

                        if payload is None:
                            self.send_response(404)
                            self.end_headers()
                            return

                        with state_lock:
                            dl_stats["active"] += 1
                            if dl_stats["active"] > dl_stats["max_concurrent"]:
                                dl_stats["max_concurrent"] = dl_stats["active"]
                        try:
                            time.sleep(0.08)
                            total = len(payload)
                            if rng and not force_200_on_range:
                                m = re.match(r"bytes=(\\d+)-", rng)
                                start = int(m.group(1)) if m else 0
                                if start >= total:
                                    self.send_response(416)
                                    self.send_header("Content-Range", f"bytes */{total}")
                                    self.end_headers()
                                    return
                                slice_bytes = payload[start:]
                                self.send_response(206)
                                self.send_header("Content-Range", f"bytes {start}-{total - 1}/{total}")
                                self.send_header("Content-Length", str(len(slice_bytes)))
                                self.end_headers()
                                self.wfile.write(slice_bytes)
                            else:
                                self.send_response(200)
                                self.send_header("Content-Length", str(total))
                                self.end_headers()
                                self.wfile.write(payload)
                        finally:
                            with state_lock:
                                dl_stats["active"] -= 1

                class ThreadServer(socketserver.ThreadingMixIn, http.server.HTTPServer):
                    daemon_threads = True

                srv = ThreadServer(("127.0.0.1", 0), Handler)
                port = srv.server_port
                srv_thread = threading.Thread(target=srv.serve_forever, daemon=True)
                srv_thread.start()

                real_urlopen = urllib.request.urlopen
                def patched_urlopen(req, timeout=120):
                    full_url = req.full_url if hasattr(req, "full_url") else str(req)
                    rewritten = full_url.replace("https://huggingface.co", f"http://127.0.0.1:{port}")
                    new_req = urllib.request.Request(rewritten, headers=dict(req.header_items()))
                    return real_urlopen(new_req, timeout=timeout)
                urllib.request.urlopen = patched_urlopen

                try:
                    # 1. Multi-shard concurrent GGUF download + Range resume + pre-complete skip + 200-on-Range overwrite + 416 handling
                    models_dir = os.path.join(work_dir, "models")
                    os.makedirs(models_dir, exist_ok=True)
                    with open(os.path.join(models_dir, "shard-00001-of-00004.gguf.part"), "wb") as fh:
                        fh.write(shards["shard-00001-of-00004.gguf"][:4096])
                    with open(os.path.join(models_dir, "shard-00003-of-00004.gguf"), "wb") as fh:
                        fh.write(shards["shard-00003-of-00004.gguf"])
                    with open(os.path.join(models_dir, "shard-00004-of-00004.gguf.part"), "wb") as fh:
                        fh.write(b"STALE_PREFIX" * 100)

                    completed_callbacks = [0]
                    def _on_done():
                        completed_callbacks[0] += 1

                    ns["_download_gguf_files"](
                        "org/sharded",
                        list(shards.keys()),
                        models_dir,
                        "hf_test_tok",
                        on_file_complete=_on_done,
                    )
                    assert completed_callbacks[0] == 3, f"expected 3 downloaded shards, got {completed_callbacks[0]}"
                    assert dl_stats["max_concurrent"] >= 2, f"expected concurrent downloads >= 2, got {dl_stats['max_concurrent']}"
                    for fname, expected in shards.items():
                        dest = os.path.join(models_dir, fname)
                        assert os.path.isfile(dest), f"missing {fname}"
                        assert not os.path.exists(dest + ".part"), f"leftover .part for {fname}"
                        assert open(dest, "rb").read() == expected, f"content mismatch for {fname}"

                    shard1_reqs = [r for r in requests_log if r["path"].endswith("shard-00001-of-00004.gguf")]
                    assert len(shard1_reqs) == 1
                    assert shard1_reqs[0]["auth"] == "Bearer hf_test_tok"
                    assert shard1_reqs[0]["range"] == "bytes=4096-"
                    assert not any(r["path"].endswith("shard-00003-of-00004.gguf") for r in requests_log)

                    # 1b. HTTP 416 when .part is already complete -> promotes via os.replace cleanly
                    dl_416_dest = os.path.join(models_dir, "shard-416.gguf")
                    with open(dl_416_dest + ".part", "wb") as fh:
                        fh.write(shards["shard-00002-of-00004.gguf"])
                    ns["_download_file_resumable"](
                        "https://huggingface.co/org/sharded/resolve/main/shard-00002-of-00004.gguf",
                        dl_416_dest,
                        hf_token="hf_test_tok",
                    )
                    assert open(dl_416_dest, "rb").read() == shards["shard-00002-of-00004.gguf"]
                    assert not os.path.exists(dl_416_dest + ".part")

                    # 1c. Single-thread fallback when ThreadPoolExecutor creation raises RuntimeError
                    models_fallback = os.path.join(work_dir, "models-fallback")
                    orig_pool = concurrent.futures.ThreadPoolExecutor
                    def _failing_pool(*a, **kw):
                        raise RuntimeError("thread limit")
                    concurrent.futures.ThreadPoolExecutor = _failing_pool
                    try:
                        ns["_download_gguf_files"](
                            "org/sharded",
                            ["shard-00001-of-00004.gguf", "shard-00002-of-00004.gguf"],
                            models_fallback,
                            "hf_test_tok",
                        )
                    finally:
                        concurrent.futures.ThreadPoolExecutor = orig_pool
                    assert open(os.path.join(models_fallback, "shard-00001-of-00004.gguf"), "rb").read() == shards["shard-00001-of-00004.gguf"]
                    assert open(os.path.join(models_fallback, "shard-00002-of-00004.gguf"), "rb").read() == shards["shard-00002-of-00004.gguf"]

                    # 2. ComfyUI uv install + smooth pip fallback
                    req_file = os.path.join(work_dir, "requirements.txt")
                    with open(req_file, "w", encoding="utf-8") as fh:
                        fh.write("torch\\n")
                    recorded_cmds = []
                    orig_which = shutil.which
                    orig_run = subprocess.run

                    class _Res:
                        def __init__(self, rc):
                            self.returncode = rc

                    shutil.which = lambda name: "/usr/local/bin/uv" if name == "uv" else None
                    subprocess.run = lambda cmd, **kw: (recorded_cmds.append(cmd), _Res(0))[1]
                    ns["_install_comfyui_requirements"](req_file)
                    assert recorded_cmds == [["/usr/local/bin/uv", "pip", "install", "--system", "-q", "-r", req_file]]

                    recorded_cmds.clear()
                    shutil.which = lambda name: None
                    ns["_install_comfyui_requirements"](req_file)
                    assert recorded_cmds == [[sys.executable, "-m", "pip", "install", "-q", "-r", req_file]]

                    recorded_cmds.clear()
                    shutil.which = lambda name: "/usr/local/bin/uv" if name == "uv" else None
                    subprocess.run = lambda cmd, **kw: (recorded_cmds.append(cmd), _Res(1 if cmd[0].endswith("uv") else 0))[1]
                    ns["_install_comfyui_requirements"](req_file)
                    assert recorded_cmds == [
                        ["/usr/local/bin/uv", "pip", "install", "--system", "-q", "-r", req_file],
                        [sys.executable, "-m", "pip", "install", "-q", "-r", req_file],
                    ]
                    shutil.which = orig_which
                    subprocess.run = orig_run

                    # 3. ComfyUI checkpoint selection & resumable download + idempotent skip
                    sdxl_path, _ = ns["_pick_comfyui_checkpoint"]("org/sdxl", "hf_comfy_tok")
                    assert sdxl_path == "sd_xl_base_1.0.safetensors", f"unexpected sdxl pick: {sdxl_path}"

                    comfy_dir = os.path.join(work_dir, "ComfyUI")
                    ckpt_dir = os.path.join(comfy_dir, "models", "checkpoints")
                    os.makedirs(ckpt_dir, exist_ok=True)
                    with open(os.path.join(ckpt_dir, "flux1-schnell.safetensors.part"), "wb") as fh:
                        fh.write(comfy_weights[:1024])
                    requests_log.clear()
                    dest_ckpt = ns["_ensure_comfyui_model"](comfy_dir, "org/comfy-flux", "hf_comfy_tok")
                    assert dest_ckpt == os.path.join(ckpt_dir, "flux1-schnell.safetensors")
                    assert open(dest_ckpt, "rb").read() == comfy_weights
                    dl_reqs = [r for r in requests_log if "/resolve/main/" in r["path"]]
                    assert len(dl_reqs) == 1
                    assert dl_reqs[0]["auth"] == "Bearer hf_comfy_tok"
                    assert dl_reqs[0]["range"] == "bytes=1024-"

                    requests_log.clear()
                    ns["_ensure_comfyui_model"](comfy_dir, "org/comfy-flux", "hf_comfy_tok")
                    assert not any("/resolve/main/" in r["path"] for r in requests_log), "existing same-size checkpoint must be skipped idempotently"
                    print("GGUF_AND_COMFYUI_CONTRACTS_VERIFIED_OK")
                finally:
                    urllib.request.urlopen = real_urlopen
                    srv.shutdown()
                    srv.server_close()
                """,
                llmScriptFile.path,
                comfyScriptFile.path,
                workDir.path
            ],
            timeout: .seconds(30)
        )
        #expect(pyTest.exitCode == 0, "stderr: \(pyTest.stderr)")
        #expect(pyTest.stdout.contains("GGUF_AND_COMFYUI_CONTRACTS_VERIFIED_OK"))
    }

    // MARK: - 14. Zero Cold Keyring Rollback When No Pending OAuth Exists

    @Test("14. ColabSlotCoordinator skips keyring rollback-add on shutdown/cancel when no pending OAuth or begin-add occurred, and rolls back once after begin-add")
    func slotCoordinatorSkipsColdKeyringRollbackWithoutPendingOAuth() async throws {
        let dir = try makeTempDir("slot-no-cold-rollback")
        defer { try? FileManager.default.removeItem(at: dir) }

        let paths = AppSupportPaths(rootURL: dir)
        let fakeBin = dir.appendingPathComponent("bin", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeBin, withIntermediateDirectories: true)

        let fakeColab = fakeBin.appendingPathComponent("colab")
        try writeExecutable(
            """
            #!/bin/sh
            echo "Open https://accounts.google.com/o/oauth2/auth?client_id=test-no-rollback"
            read _code
            exit 0
            """,
            at: fakeColab
        )
        let fakePy = fakeBin.appendingPathComponent("python3")
        try writeExecutable("#!/bin/sh\necho '{\"ok\":true}'\n", at: fakePy)

        let snapshot = ColabToolchainSnapshot(
            colabExecutableURL: fakeColab,
            cliPythonURL: fakePy,
            pySocksAvailable: true,
            cloudflaredURL: nil
        )

        let recordedActions = OSAllocatedUnfairLock<[String]>(initialState: [])
        let coordinator = ColabSlotCoordinator(
            paths: paths,
            proxyConfigProvider: { ProxyConfig(routingMode: .direct) },
            toolchainProvider: { snapshot },
            processRunner: { _, arguments, _, _ in
                let action = arguments.last ?? ""
                recordedActions.withLock { $0.append(action) }
                return SubprocessOutput(
                    exitCode: 0,
                    stdout: "{\"ok\":true,\"has_active_token\":false,\"has_pending_backup\":false,\"legacy_token_file_present\":false}\n",
                    stderr: "",
                    timedOut: false
                )
            },
            homeDirectoryURL: dir,
            logCenter: nil
        )

        // 1. Fresh coordinator with no OAuth ever started: shutdown and cancel must NEVER spawn Python/Keyring rollback-add
        await coordinator.shutdownLocalSubprocessesOnly()
        await coordinator.cancelAccountAuthorization()
        #expect(recordedActions.withLock { $0 }.isEmpty, "Must not invoke keyring bridge when no pending OAuth or begin-add transaction exists")

        // 2. After beginAccountAuthorization starts a begin-add transaction, shutdown MUST execute rollback-add exactly once
        let beginResult = try await coordinator.beginAccountAuthorization(reauthorizingAccountID: nil)
        #expect(beginResult.authorizationURL.host == "accounts.google.com")
        #expect(recordedActions.withLock { $0 } == ["begin-add"])

        await coordinator.shutdownLocalSubprocessesOnly()
        #expect(recordedActions.withLock { $0 } == ["begin-add", "rollback-add"])

        // 3. Subsequent shutdown after cleanup is already complete must again be a zero-subprocess no-op
        await coordinator.shutdownLocalSubprocessesOnly()
        #expect(recordedActions.withLock { $0 } == ["begin-add", "rollback-add"])
    }

    // MARK: - 18. Guarded 8-Minute Kernel Heartbeat (`proxy_guard.py` + `colab exec`, orthogonal to idle watchdog)

    @Test("18. sendKernelHeartbeat runs through proxy_guard.py (blocks Client.assign with exit 3), never touches watchdog heartbeat, maps 404, and respects shutdown lock")
    func guardedKernelHeartbeatContract() async throws {
        // Static contract: payload compiles cleanly and NEVER touches the remote idle-shutdown heartbeat file.
        #expect(!ColabPythonBridgeScripts.kernelHeartbeatPayload.contains("himalaya-watchdog.heartbeat"))
        #expect(ColabPythonBridgeScripts.kernelHeartbeatPayload.contains("HIMALAYA_KERNEL_HEARTBEAT_OK"))

        let dir = try makeTempDir("kernel-heartbeat")
        defer { try? FileManager.default.removeItem(at: dir) }

        let py = try python3URL()
        let paths = AppSupportPaths(rootURL: dir)
        let siteDir = dir.appendingPathComponent("site", isDirectory: true)
        try installFakeKeyringModule(in: siteDir)

        let colabPkg = siteDir.appendingPathComponent("colab_cli", isDirectory: true)
        try FileManager.default.createDirectory(at: colabPkg, withIntermediateDirectories: true)
        try AtomicFileStore.writeAtomically(Data(), to: colabPkg.appendingPathComponent("__init__.py"), permissions: 0o600)

        let clientPy = """
        class Client:
            def assign(self, *args, **kwargs):
                raise AssertionError("Client.assign should have been monkey-patched by proxy_guard")
        """
        try AtomicFileStore.writeAtomically(Data(clientPy.utf8), to: colabPkg.appendingPathComponent("client.py"), permissions: 0o600)

        let modeFile = dir.appendingPathComponent("hb-mode.txt")
        let capturedFile = dir.appendingPathComponent("hb-captured.json")
        let cliPy = """
        import json, os, sys
        import keyring
        from colab_cli.client import Client

        def main():
            mode = "ok"
            mode_path = os.environ.get("HB_MODE_FILE", "")
            if mode_path and os.path.exists(mode_path):
                with open(mode_path, "r", encoding="utf-8") as fh:
                    mode = fh.read().strip()
            stdin_text = sys.stdin.read()
            token = keyring.get_password("google-colab-cli", "oauth_token")
            cap_path = os.environ.get("HB_CAPTURED_FILE", "")
            if cap_path:
                with open(cap_path, "w", encoding="utf-8") as fh:
                    json.dump({"argv": sys.argv, "stdin": stdin_text, "token": token}, fh)
            if mode == "assign":
                Client().assign()
                sys.exit(0)
            if mode == "404":
                sys.stdout.write("[colab] Session 's1' appears to be lost (404/401). Cleaning up.\\n")
                sys.exit(1)
            exec(stdin_text, {})
        """
        try AtomicFileStore.writeAtomically(Data(cliPy.utf8), to: colabPkg.appendingPathComponent("cli.py"), permissions: 0o600)

        let keyringPath = dir.appendingPathComponent("fake-keyring.json")
        let keyringPayload: [String: String] = [
            "dev.himalaya.colab.slot::acct-hb": "slot-secret-hb"
        ]
        try AtomicFileStore.writeJSON(keyringPayload, to: keyringPath, permissions: 0o600)

        let accountDir = try paths.ensureComputeAccountDirectory(accountID: "acct-hb")
        let stateURL = accountDir.appendingPathComponent("colab-state.json")
        try AtomicFileStore.writeJSON(["hb-sess": ["endpoint": "m-s-hb123"]], to: stateURL, permissions: 0o600)

        let regJSON = #"{"schemaVersion":1,"accounts":[{"id":"acct-hb","email":"hb@example.com","isActive":true,"isExpired":false}]}"#
        try AtomicFileStore.writeAtomically(
            Data(regJSON.utf8),
            to: paths.computeAccountsDirectoryURL.appendingPathComponent("accounts.json"),
            permissions: 0o600
        )

        let fakeColabBin = dir.appendingPathComponent("colab")
        try writeExecutable("#!/bin/sh\nexit 0\n", at: fakeColabBin)

        let baseEnv: [String: String] = [
            "PATH": "/usr/bin:/bin",
            "PYTHONPATH": siteDir.path,
            "FAKE_KEYRING_PATH": keyringPath.path,
            "HB_MODE_FILE": modeFile.path,
            "HB_CAPTURED_FILE": capturedFile.path
        ]
        let snapshot = ColabToolchainSnapshot(
            colabExecutableURL: fakeColabBin,
            cliPythonURL: py,
            pySocksAvailable: true,
            cloudflaredURL: nil
        )
        let coordinator = ColabSlotCoordinator(
            paths: paths,
            proxyConfigProvider: { ProxyConfig(routingMode: .direct) },
            toolchainProvider: { snapshot },
            baseEnvironmentProvider: { baseEnv },
            homeDirectoryURL: dir,
            logCenter: nil
        )
        let runner = ColabCLIRunner(
            paths: paths,
            slotCoordinator: coordinator,
            secretStore: ComputeSecretStore(paths: paths),
            proxyConfigProvider: { ProxyConfig(routingMode: .direct) },
            toolchainProvider: { snapshot },
            baseEnvironmentProvider: { baseEnv },
            homeDirectoryURL: dir,
            logCenter: nil
        )

        // 1. Success path: executes through proxy_guard with isolated slot token and prints sentinel
        try Data("ok".utf8).write(to: modeFile)
        let okResult = try await runner.sendKernelHeartbeat(
            accountID: "acct-hb",
            sessionName: "hb-sess",
            endpoint: "m-s-hb123"
        )
        #expect(okResult.endpoint == "m-s-hb123")
        let capturedData = try Data(contentsOf: capturedFile)
        let captured = try JSONSerialization.jsonObject(with: capturedData) as? [String: Any]
        let capturedArgv = captured?["argv"] as? [String] ?? []
        #expect(capturedArgv.contains("exec"))
        #expect(capturedArgv.contains("-s"))
        #expect(capturedArgv.contains("hb-sess"))
        #expect((captured?["token"] as? String) == "slot-secret-hb")
        #expect((captured?["stdin"] as? String) == ColabPythonBridgeScripts.kernelHeartbeatPayload)

        // 2. Anti-auto-assign red line: Client.assign triggers os._exit(3) -> .proxyGuardBlockedAssign
        try Data("assign".utf8).write(to: modeFile)
        do {
            _ = try await runner.sendKernelHeartbeat(
                accountID: "acct-hb",
                sessionName: "hb-sess",
                endpoint: "m-s-hb123"
            )
            Issue.record("Expected proxyGuardBlockedAssign when Client.assign is invoked")
        } catch let err as ComputeBackendError {
            #expect(err == .proxyGuardBlockedAssign)
        }

        // 3. Reclaimed VM 404 -> .sessionLost404
        try Data("404".utf8).write(to: modeFile)
        do {
            _ = try await runner.sendKernelHeartbeat(
                accountID: "acct-hb",
                sessionName: "hb-sess",
                endpoint: "m-s-hb123"
            )
            Issue.record("Expected sessionLost404 when Colab reports 404")
        } catch let err as ComputeBackendError {
            #expect(err == .sessionLost404)
        }

        // 4. Shutdown lock immediately short-circuits with .cancelled
        try Data("ok".utf8).write(to: modeFile)
        await runner.lockTunnelForShutdown(endpoint: "m-s-hb123")
        do {
            _ = try await runner.sendKernelHeartbeat(
                accountID: "acct-hb",
                sessionName: "hb-sess",
                endpoint: "m-s-hb123"
            )
            Issue.record("Expected .cancelled once endpoint is locked for shutdown")
        } catch let err as ComputeBackendError {
            #expect(err == .cancelled)
        }
    }

    // MARK: - 19. Guarded Incremental Remote-to-Local Artifact Sync (SSH + `proxy_guard.py` + Atomic Write)

    @Test("19. syncRemoteArtifacts pulls incrementally over proxy_guard SSH, verifies SHA-256 atomic writes, excludes weights/symlinks/active writes, and enforces proxy_guard fail-closed")
    func guardedIncrementalArtifactSyncContract() async throws {
        let py = try python3URL()
        let dir = try makeTempDir("artifact-sync")
        defer { try? FileManager.default.removeItem(at: dir) }

        // 1. Verify remote Python sync script compiles cleanly via Python AST
        let scriptFile = dir.appendingPathComponent("remote_sync.py")
        try AtomicFileStore.writeAtomically(Data(ColabPythonBridgeScripts.remoteArtifactSyncScript.utf8), to: scriptFile, permissions: 0o600)
        let astCheck = await AsyncProcessRunner.run(
            executable: py,
            arguments: [
                "-c",
                "import sys; compile(open(sys.argv[1], 'r', encoding='utf-8').read(), '<artifact_sync>', 'exec'); print('SYNC_AST_OK')",
                scriptFile.path
            ],
            timeout: .seconds(10)
        )
        #expect(astCheck.exitCode == 0)
        #expect(astCheck.stdout.contains("SYNC_AST_OK"))

        let paths = AppSupportPaths(rootURL: dir)
        let accountDir = try paths.ensureComputeAccountDirectory(accountID: "acct-sync")
        let stateURL = accountDir.appendingPathComponent("colab-state.json")
        try AtomicFileStore.writeJSON(["sync-sess": ["endpoint": "m-s-sync99"]], to: stateURL, permissions: 0o600)
        let regJSON = #"{"schemaVersion":1,"accounts":[{"id":"acct-sync","email":"sync@example.com","isActive":true,"isExpired":false}]}"#
        try AtomicFileStore.writeAtomically(
            Data(regJSON.utf8),
            to: paths.computeAccountsDirectoryURL.appendingPathComponent("accounts.json"),
            permissions: 0o600
        )

        let fakeColabBin = dir.appendingPathComponent("colab")
        try writeExecutable("#!/bin/sh\nexit 0\n", at: fakeColabBin)

        let sshArgLog = dir.appendingPathComponent("ssh-args.txt")
        let sshModeFile = dir.appendingPathComponent("ssh-mode.txt")
        let fakeSSH = dir.appendingPathComponent("fake-ssh")
        try writeExecutable(
            """
            #!/bin/sh
            printf '%s\\n' "$@" > "\(sshArgLog.path)"
            MODE="run"
            if [ -f "\(sshModeFile.path)" ]; then
              MODE="$(cat "\(sshModeFile.path)")"
            fi
            if [ "$MODE" = "guard3" ]; then
              echo "[himalaya-proxy-guard] Blocked forbidden Client.assign during SSH proxy reconnect" >&2
              exit 3
            fi
            if [ "$MODE" = "404" ]; then
              echo "Runtime m-s-sync99 not found (404)" >&2
              exit 255
            fi
            eval "LAST_ARG=\\${$#}"
            exec /bin/sh -c "$LAST_ARG"
            """,
            at: fakeSSH
        )

        let snapshot = ColabToolchainSnapshot(
            colabExecutableURL: fakeColabBin,
            cliPythonURL: py,
            pySocksAvailable: true,
            cloudflaredURL: nil
        )
        let baseEnv: [String: String] = [
            "PATH": "\(py.deletingLastPathComponent().path):/usr/bin:/bin"
        ]
        let coordinator = ColabSlotCoordinator(
            paths: paths,
            proxyConfigProvider: { ProxyConfig(routingMode: .direct) },
            toolchainProvider: { snapshot },
            baseEnvironmentProvider: { baseEnv },
            homeDirectoryURL: dir,
            logCenter: nil
        )
        let runner = ColabCLIRunner(
            paths: paths,
            slotCoordinator: coordinator,
            secretStore: ComputeSecretStore(paths: paths),
            proxyConfigProvider: { ProxyConfig(routingMode: .direct) },
            toolchainProvider: { snapshot },
            baseEnvironmentProvider: { baseEnv },
            homeDirectoryURL: dir,
            sshExecutableURL: fakeSSH,
            logCenter: nil
        )

        // Prepare synthetic remote directory tree with valid artifacts + excluded/unsafe entries
        let remoteDir = dir.appendingPathComponent("remote-comfy", isDirectory: true)
        let remoteSub = remoteDir.appendingPathComponent("batch01", isDirectory: true)
        let remoteCkpt = remoteDir.appendingPathComponent("checkpoints", isDirectory: true)
        try FileManager.default.createDirectory(at: remoteSub, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: remoteCkpt, withIntermediateDirectories: true)

        let oldDate = Date(timeIntervalSinceNow: -120)
        let pngURL = remoteSub.appendingPathComponent("frame_001.png")
        let mp4URL = remoteDir.appendingPathComponent("clip_01.mp4")
        let ckptURL = remoteCkpt.appendingPathComponent("flux_dev.safetensors")
        let partURL = remoteDir.appendingPathComponent("downloading.part")
        let activeURL = remoteDir.appendingPathComponent("writing_now.mp4")
        let outsideFile = dir.appendingPathComponent("outside-secret.txt")
        let symlinkURL = remoteDir.appendingPathComponent("evil_link.txt")

        let pngBytes = Data("PNG-BINARY-\(String(repeating: "A", count: 60_000))".utf8)
        let mp4Bytes = Data("MP4-VIDEO-BYTES-0123456789".utf8)
        try pngBytes.write(to: pngURL)
        try mp4Bytes.write(to: mp4URL)
        try Data("HUGE-CHECKPOINT".utf8).write(to: ckptURL)
        try Data("PARTIAL".utf8).write(to: partURL)
        try Data("IN-PROGRESS".utf8).write(to: activeURL)
        try Data("SECRET".utf8).write(to: outsideFile)
        try FileManager.default.createSymbolicLink(at: symlinkURL, withDestinationURL: outsideFile)

        // Age the completed artifacts past minFileAgeSeconds while keeping activeURL fresh
        try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: pngURL.path)
        try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: mp4URL.path)
        try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: ckptURL.path)

        let localDir = dir.appendingPathComponent("local-synced", isDirectory: true)
        let request = ComputeArtifactSyncRequest(
            accountID: "acct-sync",
            sessionName: "sync-sess",
            endpoint: "m-s-sync99",
            remoteDirectory: remoteDir.path,
            localDirectoryPath: localDir.path,
            excludedDirectories: ComputeArtifactSyncConfig.defaultExcludedDirectories(for: .comfyui),
            minFileAgeSeconds: 5.0,
            timeoutSeconds: 20
        )

        // Pass 1: Initial pull copies only completed eligible files and verifies ProxyCommand uses proxy_guard.py
        let pass1 = try await runner.syncRemoteArtifacts(request: request)
        #expect(pass1.remoteDirectoryMissing == false)
        #expect(pass1.downloadedFiles == 2)
        #expect(pass1.skippedActiveFiles == 1)
        #expect(pass1.downloadedBytes == Int64(pngBytes.count + mp4Bytes.count))

        let loggedSSHArgs = try String(contentsOf: sshArgLog, encoding: .utf8)
        #expect(loggedSSHArgs.contains("BatchMode=yes"))
        #expect(loggedSSHArgs.contains("proxy_guard.py"))
        #expect(loggedSSHArgs.contains("--himalaya-account-id"))
        #expect(loggedSSHArgs.contains("acct-sync"))
        #expect(loggedSSHArgs.contains("--proxy-mode"))

        let syncedPNG = try Data(contentsOf: localDir.appendingPathComponent("batch01/frame_001.png"))
        let syncedMP4 = try Data(contentsOf: localDir.appendingPathComponent("clip_01.mp4"))
        #expect(syncedPNG == pngBytes)
        #expect(syncedMP4 == mp4Bytes)
        #expect(!FileManager.default.fileExists(atPath: localDir.appendingPathComponent("checkpoints/flux_dev.safetensors").path))
        #expect(!FileManager.default.fileExists(atPath: localDir.appendingPathComponent("downloading.part").path))
        #expect(!FileManager.default.fileExists(atPath: localDir.appendingPathComponent("writing_now.mp4").path))
        #expect(!FileManager.default.fileExists(atPath: localDir.appendingPathComponent("evil_link.txt").path))

        // Verify zero leftover temp files
        let localEntries = try FileManager.default.contentsOfDirectory(atPath: localDir.path)
        #expect(!localEntries.contains(where: { $0.hasPrefix(".himalaya-sync-") }))

        // Pass 2: Incremental no-op when remote files are unchanged
        let pass2 = try await runner.syncRemoteArtifacts(request: request)
        #expect(pass2.downloadedFiles == 0)
        #expect(pass2.skippedUpToDateFiles == 2)
        #expect(pass2.downloadedBytes == 0)

        // Pass 3: Modify one existing file + age activeURL -> pulls exactly those 2 updates
        let updatedMP4 = Data("MP4-VIDEO-UPDATED-V2".utf8)
        try updatedMP4.write(to: mp4URL)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -30)], ofItemAtPath: mp4URL.path)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -30)], ofItemAtPath: activeURL.path)
        let pass3 = try await runner.syncRemoteArtifacts(request: request)
        #expect(pass3.downloadedFiles == 2)
        #expect(pass3.skippedUpToDateFiles == 1)
        #expect(try Data(contentsOf: localDir.appendingPathComponent("clip_01.mp4")) == updatedMP4)
        #expect(try Data(contentsOf: localDir.appendingPathComponent("writing_now.mp4")) == Data("IN-PROGRESS".utf8))

        // Pass 4: Missing remote root degrades cleanly without error or creating empty local folder
        let missingLocal = dir.appendingPathComponent("missing-local", isDirectory: true)
        let missingReq = ComputeArtifactSyncRequest(
            accountID: "acct-sync",
            sessionName: "sync-sess",
            endpoint: "m-s-sync99",
            remoteDirectory: dir.appendingPathComponent("does-not-exist").path,
            localDirectoryPath: missingLocal.path,
            excludedDirectories: []
        )
        let missingRes = try await runner.syncRemoteArtifacts(request: missingReq)
        #expect(missingRes.remoteDirectoryMissing == true)
        #expect(missingRes.downloadedFiles == 0)
        #expect(!FileManager.default.fileExists(atPath: missingLocal.path))

        // Pass 5: proxy_guard exit 3 -> .proxyGuardBlockedAssign; 404 -> .sessionLost404
        try Data("guard3".utf8).write(to: sshModeFile)
        do {
            _ = try await runner.syncRemoteArtifacts(request: request)
            Issue.record("Expected proxyGuardBlockedAssign on exit 3")
        } catch let err as ComputeBackendError {
            #expect(err == .proxyGuardBlockedAssign)
        }

        try Data("404".utf8).write(to: sshModeFile)
        do {
            _ = try await runner.syncRemoteArtifacts(request: request)
            Issue.record("Expected sessionLost404 on 404 stderr")
        } catch let err as ComputeBackendError {
            #expect(err == .sessionLost404)
        }
    }
}
