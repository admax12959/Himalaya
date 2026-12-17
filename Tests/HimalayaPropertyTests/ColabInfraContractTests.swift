import Darwin
import Foundation
import Network
import os
import Testing
import HimalayaCore
@testable import HimalayaInfra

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

    private static let claimedLoopbackPorts = OSAllocatedUnfairLock<Set<Int>>(initialState: [])

    private func reserveFreeLoopbackPort() throws -> Int {
        // Use a dedicated band (32_000..<48_000) disjoint from macOS ephemeral ports (49152..65535)
        // and ColabPipelineE2ETests (20_000..<32_000), skip SO_REUSEADDR, verify bind+listen, and
        // deduplicate in-process so parallel Pass 4 tests never collide on the same loopback port.
        let bandBase = 32_000
        let bandSize = 16_000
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

    /// Installs a minimal `colab_cli` package in `siteDir` so real `proxy_guard.py` execution
    /// patches `Client.assign` & `State.prune_session` and then delegates `colab_cli.cli.main()`
    /// via `os.execv` directly into `colabExecutable` (preserving stdin, stdout, stderr, PID, and SIGTERM).
    private func installFakeColabCLIBridge(in siteDir: URL, delegatingTo colabExecutable: URL, overwriteClient: Bool = true) throws {
        let pkgDir = siteDir.appendingPathComponent("colab_cli", isDirectory: true)
        try FileManager.default.createDirectory(at: pkgDir, withIntermediateDirectories: true)
        let initFile = pkgDir.appendingPathComponent("__init__.py", isDirectory: false)
        if !FileManager.default.fileExists(atPath: initFile.path) {
            try AtomicFileStore.writeAtomically(Data(), to: initFile, permissions: 0o600)
        }
        let clientFile = pkgDir.appendingPathComponent("client.py", isDirectory: false)
        if overwriteClient || !FileManager.default.fileExists(atPath: clientFile.path) {
            try AtomicFileStore.writeAtomically(
                Data("class Client:\n    def assign(self, *args, **kwargs):\n        raise AssertionError('Client.assign should be blocked by proxy_guard')\n".utf8),
                to: clientFile,
                permissions: 0o600
            )
        }
        let commonFile = pkgDir.appendingPathComponent("common.py", isDirectory: false)
        if overwriteClient || !FileManager.default.fileExists(atPath: commonFile.path) {
            try AtomicFileStore.writeAtomically(
                Data("class State:\n    def prune_session(self, name):\n        raise AssertionError('State.prune_session should be no-op under proxy_guard')\nstate = State()\n".utf8),
                to: commonFile,
                permissions: 0o600
            )
        }
        let cliFile = pkgDir.appendingPathComponent("cli.py", isDirectory: false)
        let escapedPath = colabExecutable.path.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        try AtomicFileStore.writeAtomically(
            Data("""
            import os, sys
            def main():
                target = "\(escapedPath)"
                os.execv(target, [target] + sys.argv[1:])
            """.utf8),
            to: cliFile,
            permissions: 0o600
        )
    }

    /// Extracts the embedded `swapd.py` source from `buildDetachedSwapLauncherScript` when present.
    private func unwrapSwapdScriptIfLauncher(_ raw: String) -> String {
        guard let marker = raw.range(of: "base64.b64decode(\""),
              let endQuote = raw[marker.upperBound...].firstIndex(of: "\"") else {
            return raw
        }
        let b64 = String(raw[marker.upperBound..<endQuote])
        guard let data = Data(base64Encoded: b64),
              let decoded = String(data: data, encoding: .utf8) else {
            return raw
        }
        return decoded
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

        // 7. Rotated refresh_token in active keyring slot belonging to the SAME target account (whoami confirms email match)
        //    MUST auto-reconcile into that account's isolated slot instead of failing with activeAccountNotAdopted!
        mutated["google-colab-cli::oauth_token"] = #"{"token":"acc-B-rotated","refresh_token":"rt-B-rotated","client_id":"cid"}"#
        try AtomicFileStore.writeAtomically(try JSONEncoder().encode(mutated), to: keyringFile, permissions: 0o600)
        let reconciledStateB = try await coordinator.prepareAccountSlot(accountID: acctB.id)
        #expect(reconciledStateB == stateB)
        let afterReconcile = try JSONDecoder().decode([String: String].self, from: AtomicFileStore.readData(at: keyringFile))
        #expect(afterReconcile["dev.himalaya.colab.slot::\(acctB.id)"]?.contains("rt-B-rotated") == true, "Rotated same-account token must be archived into its isolated slot")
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
        #expect(h100Res.measuredVRAMGB == ColabAccelerator.h100.conservativeUsableVRAMGiB)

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

                # Execute ONLY the top prelude statements (up to `import base64, fcntl` or `import concurrent.futures`) to verify
                # Base64 injection into `_himalaya_env`, immediate `del _himalaya_b64`, and zero `os.environ` residue.
                prelude_stmts = []
                for stmt in tree.body:
                    if isinstance(stmt, ast.Import) and any(a.name in ("concurrent.futures", "fcntl") for a in stmt.names):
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
        try installFakeColabCLIBridge(in: siteDir, delegatingTo: fakeColab)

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
        let capturedLauncher = String(decoding: try AtomicFileStore.readData(at: capturedScriptFile), as: UTF8.self)
        let capturedScript = unwrapSwapdScriptIfLauncher(capturedLauncher)
        let decodedSwapdFile = dir.appendingPathComponent("decoded-swapd.py")
        try AtomicFileStore.writeAtomically(Data(capturedScript.utf8), to: decodedSwapdFile, permissions: 0o600)
        let secretB64 = Data(secretToken.utf8).base64EncodedString()
        let capturedArgv = String(decoding: try AtomicFileStore.readData(at: argvLogFile), as: UTF8.self)
        #expect(!capturedArgv.contains("--env"))
        #expect(!capturedArgv.contains("HF_TOKEN="))
        #expect(!capturedArgv.contains("CF_TUNNEL_TOKEN="))
        #expect(!capturedArgv.contains("TUNNEL_TOKEN"))
        #expect(!capturedArgv.contains(secretToken))
        #expect(!capturedArgv.contains(secretB64))
        #expect(capturedLauncher.contains(#"os.environ.pop("HF_TOKEN", None)"#))
        #expect(!capturedLauncher.contains("CF_TUNNEL_TOKEN"))
        #expect(!capturedLauncher.contains("TUNNEL_TOKEN"))
        #expect(capturedLauncher.contains("_himalaya_b64"))
        #expect(capturedLauncher.contains("base64.b64decode"))
        #expect(capturedLauncher.contains("del _himalaya_b64"))
        #expect(capturedLauncher.contains("HIMALAYA_SWAPD_LAUNCHED:"))
        #expect(!capturedLauncher.contains(secretToken), "Remote script must inject Base64 secret rather than literal plaintext")
        #expect(!capturedScript.contains(secretToken), "swapd.py must never embed plaintext secret")
        #expect(capturedScript.contains("TBE_RUNTIME_ADDR"))
        #expect(capturedScript.contains("/unassign"))
        #expect(capturedScript.contains("start_new_session=True"))
        #expect(capturedScript.contains("llama-server"))
        #expect(capturedScript.contains("/usr/lib64-nvidia"))
        #expect(capturedScript.contains("MAX_RUN_SECONDS = 10800"))
        #expect(capturedScript.contains("IDLE_TIMEOUT_S = 0"))
        #expect(capturedScript.contains("deadline_epoch = None if unlimited else now + MAX_RUN_SECONDS"))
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
                decodedSwapdFile.path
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

    // MARK: - 8. `LiveComputeBackendService.runCheckItem` All 6 Self-Checks

    @Test("08. LiveComputeBackendService.runCheckItem covers all 6 diagnostic checks")
    func runCheckItemCoversAllSixItems() async throws {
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
            // Healthy JSON symbol probe (version nil → falls back to the fake `colab version`); an empty probe is fail-closed.
            toolchainResolver: ColabToolchainResolver(processRunner: ToolchainProbeStubs.healthyRunner()),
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

        // Verify all 6 diagnostic items
        #expect(ComputeCheckItemID.allCases.count == 6)
        #expect(await service.runCheckItem(.account, accountID: "acct-A", requiresPySocks: false) == .passed)
        #expect(await service.runCheckItem(.hfToken, accountID: "acct-A", requiresPySocks: false) == .passed)
        #expect(await service.runCheckItem(.sshKey, accountID: "acct-A", requiresPySocks: false) == .passed)
        #expect(await service.runCheckItem(.proxy, accountID: "acct-A", requiresPySocks: false) == .passed)
        #expect(await service.runCheckItem(.cliToolchain, accountID: "acct-A", requiresPySocks: false) == .passed)
        #expect(await service.runCheckItem(.keyring, accountID: "acct-A", requiresPySocks: false) == .passed)

        // Removing HF token flips .hfToken -> .failed(.missing); saving restores .passed
        try await service.removeSecret(kind: .huggingFace)
        #expect(await service.runCheckItem(.hfToken, accountID: "acct-A", requiresPySocks: false) == .failed(.missing))
        let savedHF = try await service.saveSecret(kind: .huggingFace, value: "hf_valid_token_123456")
        #expect(savedHF.isPresent == true)
        #expect(await service.runCheckItem(.hfToken, accountID: "acct-A", requiresPySocks: false) == .passed)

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
        try installFakeColabCLIBridge(in: siteDir, delegatingTo: fakeColab)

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

        // Phase 0: listServerSessions MUST parse real `[name]` (without brackets!), `Shape: High-RAM`,
        // AND include `himalaya-adopt-*` in managed map so adopted instances survive app restarts!
        let sessions = try await runner.listServerSessions(accountID: "acct-A")
        #expect(sessions.count == 3)

        let managed = try #require(sessions.first(where: { $0.endpoint == "m-s-managed-1" }))
        #expect(managed.sessionName == "my-managed")
        #expect(managed.accelerator == .a100)
        #expect(managed.isHighMem == true)
        #expect(managed.origin == .managedByHimalaya)

        let adopted = try #require(sessions.first(where: { $0.endpoint == "m-s-orphan-2" }))
        #expect(adopted.sessionName == adoptedName)
        #expect(adopted.accelerator == .l4)
        #expect(adopted.isHighMem == false)
        #expect(adopted.origin == .managedByHimalaya)

        let ext = try #require(sessions.first(where: { $0.endpoint == "m-s-ext-3" }))
        #expect(ext.sessionName == "ext-cli")
        #expect(ext.accelerator == .t4)
        #expect(ext.isHighMem == true)
        #expect(ext.origin == .externalTerminal)

        // Detaching external binding deletes ONLY `himalaya-adopt-*`, preserving `my-managed`, and returns m-s-orphan-2 to `.unnamedExternal`
        await runner.releaseAdoptedExternalBinding(accountID: "acct-A", endpoint: "m-s-orphan-2")
        let sessionsAfterRelease = try await runner.listServerSessions(accountID: "acct-A")
        let orphanAfterRelease = try #require(sessionsAfterRelease.first(where: { $0.endpoint == "m-s-orphan-2" }))
        #expect(orphanAfterRelease.sessionName == nil)
        #expect(orphanAfterRelease.origin == .unnamedExternal)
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

    // MARK: - 10. `openCloudflareExposure` Quick Tunnel Banner Immunity, 429 Fast-Fail, Optional Named Tunnel Token & Zero CLI Secret Emission

    @Test("10. openCloudflareExposure defaults to zero-secret Quick Tunnel, supports optional Named Tunnel Token with port-aware ingress & history scrubbing, and never passes secrets via argv")
    func cloudflareExposureBannerImmunityAndQuickTunnelOnly() async throws {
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
                assert "--env" not in args, f"Secrets must never be passed via --env argv: {args}"
                with open("\(cfArgvLog.path)", "a", encoding="utf-8") as afh:
                    afh.write(json.dumps(args) + "\\n")
                script = sys.stdin.read()
                assert "\\x00" not in script
                tree = ast.parse(script)
                compile(tree, "<cf-outer>", "exec")
                with open("\(capturedCFScript.path)", "w", encoding="utf-8") as fh:
                    fh.write(script)

                # Execute the script's real `_extract_public_url` function against realistic cloudflared banners
                # containing the official ToS link `(https://www.cloudflare.com/website-terms/),` on line 1!
                fn_node = next(n for n in tree.body if isinstance(n, ast.FunctionDef) and n.name == "_extract_public_url")
                mod = ast.Module(body=[fn_node], type_ignores=[])
                ns = {"re": __import__("re")}
                exec(compile(mod, "<extract>", "exec"), ns, ns)
                extract = ns["_extract_public_url"]

                quick_banner = (
                    "2026-12-07T08:00:00Z INF Thank you for trying Cloudflare Tunnel. "
                    "Doing so, without a Cloudflare account, is a quick way to experiment and try it out. "
                    "However, be aware that these account-less Tunnels have no uptime guarantee, "
                    "are subject to the Cloudflare Online Services Terms of Use "
                    "(https://www.cloudflare.com/website-terms/), and may be taken down at any time.\\n"
                    "2026-12-07T08:00:00Z INF Requesting new quick Tunnel on https://api.trycloudflare.com...\\n"
                    "2026-12-07T08:00:01Z INF |  https://lucky-peak-42.trycloudflare.com  |\\n"
                )
                quick_url = extract(quick_banner)
                assert quick_url == "https://lucky-peak-42.trycloudflare.com", f"bad quick_url: {quick_url}"

                # Banner alone, api.trycloudflare.com, or arbitrary custom hostnames MUST return None in Quick mode
                tos_only = "Terms of Use (https://www.cloudflare.com/website-terms/), please review.\\n"
                assert extract(tos_only) is None
                assert extract("POST https://api.trycloudflare.com/tunnel\\n") is None
                assert extract('INF config="{\\"hostname\\":\\"llm.example.org\\"}" https://github.com/cloudflare/cloudflared\\n') is None

                # Named Tunnel mode matches the ingress hostname targeting remote_port (8000 over 8188) in BOTH escaped and unescaped cloudflared config logs
                named_cfg = (
                    r'INF Updated to new configuration config="{\\"ingress\\":[{\\"hostname\\":\\"comfy.example.org\\",\\"service\\":\\"http://127.0.0.1:8188\\"},'
                    r'{\\"hostname\\":\\"llm.example.org\\",\\"service\\":\\"http://127.0.0.1:8000\\"},{\\"service\\":\\"http_status:404\\"}]}"' + "\\n"
                )
                named_cfg_unescaped = (
                    'INF Updated to new configuration config={"ingress":[{"hostname":"comfy.example.org","service":"http://127.0.0.1:8188"},'
                    '{"hostname":"llm.example.org","service":"http://127.0.0.1:8000"},{"service":"http_status:404"}]}\\n'
                )
                assert extract(named_cfg, True, 8000) == "https://llm.example.org", f"bad named_url 8000: {extract(named_cfg, True, 8000)}"
                assert extract(named_cfg, True, 8188) == "https://comfy.example.org", f"bad named_url 8188: {extract(named_cfg, True, 8188)}"
                assert extract(named_cfg_unescaped, True, 8000) == "https://llm.example.org", f"bad unescaped named_url 8000: {extract(named_cfg_unescaped, True, 8000)}"
                assert extract(r'INF Updated to new configuration config="{\\"ingress\\":[{\\"service\\":\\"http_status:404\\"}]}"' + "\\n", True, 8000) is None

                # Verify timer_code AST constant compiles with zero NUL bytes
                timer_node = next(
                    n.value for n in ast.walk(tree)
                    if isinstance(n, ast.Assign)
                    and any(isinstance(t, ast.Name) and t.id == "timer_code" for t in n.targets)
                )
                timer_src = ast.literal_eval(timer_node)
                assert "\\x00" not in timer_src
                compile(timer_src, "<cf-timer>", "exec")

                if "CF_TUNNEL_TOKEN" in script:
                    print("HIMALAYA_CF_URL:https://llm.example.org")
                else:
                    print("HIMALAYA_CF_URL:" + quick_url)
                sys.exit(0)
            sys.exit(2)
            """,
            at: fakeColab
        )
        try installFakeColabCLIBridge(in: siteDir, delegatingTo: fakeColab)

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

        // 1. Quick Tunnel mode (no CF token) -> returns trycloudflare URL, covers status 429 / tunnelstore fast-fail, and NEVER emits CF_TUNNEL_TOKEN/TUNNEL_TOKEN
        let quickHandle = try await runner.openCloudflareExposure(
            accountID: "acct-A",
            sessionName: "cf-sess",
            remotePort: 8000,
            exposureMinutes: 30
        )
        #expect(quickHandle.publicURL.absoluteString == "https://lucky-peak-42.trycloudflare.com")
        #expect(quickHandle.expiresAt != nil)
        #expect(quickHandle.isSessionLifetime == false)
        let scriptText = String(decoding: try AtomicFileStore.readData(at: capturedCFScript), as: UTF8.self)
        #expect(scriptText.contains("/tmp/himalaya-cloudflared.log"))
        #expect(scriptText.contains("start_new_session=True"))
        #expect(scriptText.contains("cloudflared-linux-amd64"))
        #expect(scriptText.contains("EXPOSURE_SECONDS = 1800"))
        #expect(scriptText.contains(#""--url", "http://127.0.0.1:8000""#))
        #expect(scriptText.contains(#""--protocol", "http2""#))
        #expect(scriptText.contains("status 429"))
        #expect(scriptText.contains("tunnelstore"))
        #expect(!scriptText.contains("CF_TUNNEL_TOKEN"))
        #expect(!scriptText.contains("TUNNEL_TOKEN"))
        #expect(!scriptText.contains(#""--token""#))
        #expect(!scriptText.contains(#""--no-autoupdate", "run""#))

        // 2. Named Tunnel mode (optional CF token saved in secretStore) -> injects via remotePopSensitiveEnvPrelude + TUNNEL_TOKEN env only (NEVER CLI argv)
        let namedToken = "eyJ_named_contract_token_secret_98765"
        try await secretStore.setToken(namedToken, for: .cloudflareTunnelToken)
        let namedHandle = try await runner.openCloudflareExposure(
            accountID: "acct-A",
            sessionName: "cf-sess",
            remotePort: 8000,
            exposureMinutes: 30
        )
        #expect(namedHandle.publicURL.absoluteString == "https://llm.example.org")
        let namedScriptText = String(decoding: try AtomicFileStore.readData(at: capturedCFScript), as: UTF8.self)
        #expect(namedScriptText.contains("CF_TUNNEL_TOKEN"))
        #expect(namedScriptText.contains("TUNNEL_TOKEN"))
        #expect(namedScriptText.contains(#""--no-autoupdate", "run""#))
        #expect(!namedScriptText.contains(#""--token""#), "Named Tunnel must pass token via TUNNEL_TOKEN env var, never --token argv")

        let cfArgv = String(decoding: try AtomicFileStore.readData(at: cfArgvLog), as: UTF8.self)
        #expect(!cfArgv.contains("--env"))
        #expect(!cfArgv.contains("CF_TUNNEL_TOKEN"))
        #expect(!cfArgv.contains("TUNNEL_TOKEN"))
        #expect(!cfArgv.contains(namedToken))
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
        try installFakeColabCLIBridge(in: siteDir, delegatingTo: fakeColab)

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
        let script = unwrapSwapdScriptIfLauncher(String(decoding: try AtomicFileStore.readData(at: scriptFile), as: UTF8.self))

        #expect(script.contains("--host\", \"127.0.0.1\""))
        #expect(script.contains("\"-ngl\", \"999\""))
        #expect(script.contains("CONTEXT_WINDOW = 65536"))
        #expect(script.contains("\"-c\", str(context_window)"))
        #expect(script.contains("\"--alias\", alias"))
        #expect(script.contains("MODEL_ALIAS, CONTEXT_WINDOW"))
        #expect(script.contains("\"--jinja\""))
        #expect(script.contains("\"-fa\", \"on\""))
        #expect(script.contains("return [\"f16\", \"q8_0\"]"))
        #expect(script.contains("\"-ctk\", kv_type, \"-ctv\", kv_type"))
        #expect(script.contains("/health"))
        #expect(script.contains("/usr/local/cuda/lib64"))

        // Verify curated built-in llama31-8b maps non-GGUF official repo to verified GGUF repo
        // while keeping requiresHFToken == true gate intact.
        #expect(ComputeModelCatalog.model(id: "llama31-8b")?.requiresHFToken == true)
        var llamaDraft = ComputeDraftConfig.defaultConfig(for: .llm)
        llamaDraft.modelID = "llama31-8b"
        llamaDraft.customModelRepoID = nil
        try await runner.bootstrapWorkload(accountID: "acct-A", sessionName: "sess-llama31", config: llamaDraft, onProgress: { _ in })
        let llamaScript = unwrapSwapdScriptIfLauncher(String(decoding: try AtomicFileStore.readData(at: scriptFile), as: UTF8.self))
        try AtomicFileStore.writeAtomically(Data(llamaScript.utf8), to: scriptFile, permissions: 0o600)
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
                files, total, size_map = ns["_pick_gguf_files"]("bartowski/Qwen2.5-0.5B-Instruct-GGUF", None, "Q6_K")
                assert files == ["Qwen2.5-0.5B-Instruct-Q6_K.gguf"], f"unexpected files: {files}"
                assert total == 505736768
                assert size_map == {"Qwen2.5-0.5B-Instruct-Q6_K.gguf": 505736768}, f"unexpected size_map: {size_map}"

                # Case 2: sharded GGUF model -> must keep all shards of one stem in sorted order
                sharded_tree = [
                    {"type": "file", "path": "Model-Q4_K_M-00002-of-00002.gguf", "lfs": {"size": 200}},
                    {"type": "file", "path": "Model-Q4_K_M-00001-of-00002.gguf", "lfs": {"size": 300}},
                    {"type": "file", "path": "Model-Q4_K_M-extra.gguf", "lfs": {"size": 999}},
                ]
                urllib.request.urlopen = lambda req, timeout=30: FakeResp(sharded_tree)
                s_files, s_total, s_sizes = ns["_pick_gguf_files"]("org/Sharded-GGUF", None, "Q4_K_M")
                assert s_files == ["Model-Q4_K_M-00001-of-00002.gguf", "Model-Q4_K_M-00002-of-00002.gguf"], f"unexpected shards: {s_files}"
                assert s_total == 500
                assert s_sizes == {"Model-Q4_K_M-00001-of-00002.gguf": 300, "Model-Q4_K_M-00002-of-00002.gguf": 200}, f"unexpected shard sizes: {s_sizes}"
                # Case 3: Unsloth Qwen4-style repo with single-file MTP/dflash sidecars alongside 2-shard main model -> MUST skip MTP/dflash & pick real 2-shard model
                qwen4_tree = [
                    {"type": "file", "path": "MTP/dflash-Qwen4-35B-A3B-Q8_0.gguf", "lfs": {"size": 430_000_000}},
                    {"type": "file", "path": "MTP/mtp-Qwen4-35B-A3B-Q8_0.gguf", "lfs": {"size": 2_007_000_000}},
                    {"type": "file", "path": "MTP/dflash-Qwen4-35B-A3B-Q4_K_M.gguf", "lfs": {"size": 236_000_000}},
                    {"type": "file", "path": "Q8_0/Qwen4-35B-A3B-Q8_0-00001-of-00002.gguf", "lfs": {"size": 38_236_000_000}},
                    {"type": "file", "path": "Q8_0/Qwen4-35B-A3B-Q8_0-00002-of-00002.gguf", "lfs": {"size": 21_764_000_000}},
                    {"type": "file", "path": "UD-Q4_K_M/Qwen4-35B-A3B-UD-Q4_K_M-00001-of-00002.gguf", "lfs": {"size": 23_665_000_000}},
                    {"type": "file", "path": "UD-Q4_K_M/Qwen4-35B-A3B-UD-Q4_K_M-00002-of-00002.gguf", "lfs": {"size": 11_521_000_000}},
                    {"type": "file", "path": "mmproj-F16.gguf", "lfs": {"size": 900_000_000}},
                ]
                urllib.request.urlopen = lambda req, timeout=30: FakeResp(qwen4_tree)
                q8_files, q8_total, _ = ns["_pick_gguf_files"]("unsloth/Qwen4-35B-A3B-GGUF", None, "Q8_0")
                assert q8_files == ["Q8_0/Qwen4-35B-A3B-Q8_0-00001-of-00002.gguf", "Q8_0/Qwen4-35B-A3B-Q8_0-00002-of-00002.gguf"], f"picked aux GGUF: {q8_files}"
                assert q8_total == 60_000_000_000
                q4_files, _, _ = ns["_pick_gguf_files"]("unsloth/Qwen4-35B-A3B-GGUF", None, "Q4_K_M")
                assert q4_files == ["UD-Q4_K_M/Qwen4-35B-A3B-UD-Q4_K_M-00001-of-00002.gguf", "UD-Q4_K_M/Qwen4-35B-A3B-UD-Q4_K_M-00002-of-00002.gguf"], f"picked aux Q4 GGUF: {q4_files}"
                # Case 4 (Carbon P0-2): Multi-shard repo with ONLY non-standard quant (IQ4_XS) MUST preserve all 3 shards on fallback
                nonstd_tree = [
                    {"type": "file", "path": "IQ4_XS/Model-IQ4_XS-00001-of-00003.gguf", "lfs": {"size": 20_000_000_000}},
                    {"type": "file", "path": "IQ4_XS/Model-IQ4_XS-00002-of-00003.gguf", "lfs": {"size": 20_000_000_000}},
                    {"type": "file", "path": "IQ4_XS/Model-IQ4_XS-00003-of-00003.gguf", "lfs": {"size": 4_000_000_000}},
                ]
                urllib.request.urlopen = lambda req, timeout=30: FakeResp(nonstd_tree)
                fb_files, fb_total, _ = ns["_pick_gguf_files"]("org/nonstd-gguf", None, "Q8_0")
                assert len(fb_files) == 3 and fb_total == 44_000_000_000, f"fallback dropped shards: {fb_files}"
                # Case 5 (Carbon P1-3 & P2-2): Eagle-7B & imatrix/ real models MUST NOT be filtered; suffix -mtp/-eagle3/lora/vocab & tiny rogue 1-file sidecar MUST be rejected; Q4_0 must not match IQ4_0
                mixed_tree = [
                    {"type": "file", "path": "RWKV-v5-Eagle-7B-Q4_K_M.gguf", "lfs": {"size": 4_500_000_000}},
                    {"type": "file", "path": "imatrix/Model-Q6_K-imatrix.gguf", "lfs": {"size": 6_000_000_000}},
                    {"type": "file", "path": "imatrix.gguf", "lfs": {"size": 20_000_000}},
                    {"type": "file", "path": "Model-Q8_0-mtp.gguf", "lfs": {"size": 500_000_000}},
                    {"type": "file", "path": "Model-eagle3-Q8_0.gguf", "lfs": {"size": 400_000_000}},
                    {"type": "file", "path": "ggml-vocab-qwen.gguf", "lfs": {"size": 10_000_000}},
                    {"type": "file", "path": "TinyRogue-Q8_0.gguf", "lfs": {"size": 300_000_000}},
                    {"type": "file", "path": "Q8_0/Main-Q8_0-00001-of-00002.gguf", "lfs": {"size": 30_000_000_000}},
                    {"type": "file", "path": "Q8_0/Main-Q8_0-00002-of-00002.gguf", "lfs": {"size": 26_000_000_000}},
                ]
                urllib.request.urlopen = lambda req, timeout=30: FakeResp(mixed_tree)
                eagle_files, _, _ = ns["_pick_gguf_files"]("org/eagle-repo", None, "Q4_K_M")
                assert eagle_files == ["RWKV-v5-Eagle-7B-Q4_K_M.gguf"], f"Eagle-7B falsely filtered: {eagle_files}"
                imatrix_files, _, _ = ns["_pick_gguf_files"]("org/eagle-repo", None, "Q6_K")
                assert imatrix_files == ["imatrix/Model-Q6_K-imatrix.gguf"], f"imatrix/ quant falsely filtered: {imatrix_files}"
                main_q8, main_tot, _ = ns["_pick_gguf_files"]("org/eagle-repo", None, "Q8_0")
                assert main_q8 == ["Q8_0/Main-Q8_0-00001-of-00002.gguf", "Q8_0/Main-Q8_0-00002-of-00002.gguf"] and main_tot == 56_000_000_000, f"tiny rogue beat real model: {main_q8}"
                iq_matched = ns["_match_quant"]([("Model-IQ4_0.gguf", 5_000_000_000)], "Q4_0")
                assert iq_matched == [], f"Q4_0 must not match IQ4_0: {iq_matched}"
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
        // Prefer ports outside macOS kernel outbound ephemeral range (49152..65535) to avoid bind->close->spawn TOCTOU collisions.
        let startOffset = Int.random(in: 0..<25_000)
        for step in 0..<256 {
            let candidate = UInt16(20_000 + ((startOffset + step) % 25_000))
            let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
            guard fd >= 0 else { continue }
            var reuse: Int32 = 1
            _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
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
            _ = Darwin.close(fd)
            if bindRC == 0 { return Int(candidate) }
        }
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
        #expect(ContinuousClock.now - cancelStart < .seconds(2))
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

        // 5. openLocalTunnel .graceElapsed fail-closed (no port listener & non-proxy stderr -> terminates process & throws .tunnelStartupTimedOut)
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
            #expect(err == .tunnelStartupTimedOut(seconds: 1, detail: nil))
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
        try installFakeColabCLIBridge(in: siteDir, delegatingTo: fakeColab)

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
        let llmScript = unwrapSwapdScriptIfLauncher(String(decoding: try AtomicFileStore.readData(at: capturedScriptFile), as: UTF8.self))
        let llmScriptFile = dir.appendingPathComponent("llm-workload.py")
        try AtomicFileStore.writeAtomically(Data(llmScript.utf8), to: llmScriptFile, permissions: 0o600)

        var comfyDraft = ComputeDraftConfig.defaultConfig(for: .comfyui)
        comfyDraft.modelID = "flux-schnell"
        comfyDraft.mountDrive = true
        try await runner.bootstrapWorkload(accountID: "acct-A", sessionName: "sess-comfy", config: comfyDraft, onProgress: { _ in })
        let comfyScript = unwrapSwapdScriptIfLauncher(String(decoding: try AtomicFileStore.readData(at: capturedScriptFile), as: UTF8.self))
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

    // MARK: - Sniper Infra Contracts: Persistent Worker, Error Mapping, Ghost Reconciliation, VRAM Backfill & System Activity

    private func installMockColabCLIPackage(in siteDir: URL, serverStatePath: URL, workerLogPath: URL) throws {
        let colabPkg = siteDir.appendingPathComponent("colab_cli", isDirectory: true)
        let googleAuth = siteDir.appendingPathComponent("google/oauth2", isDirectory: true)
        let googleTransport = siteDir.appendingPathComponent("google/auth/transport", isDirectory: true)
        try FileManager.default.createDirectory(at: colabPkg, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: googleAuth, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: googleTransport, withIntermediateDirectories: true)

        try AtomicFileStore.writeAtomically(Data("".utf8), to: colabPkg.appendingPathComponent("__init__.py"), permissions: 0o600)
        try AtomicFileStore.writeAtomically(Data("".utf8), to: siteDir.appendingPathComponent("google/__init__.py"), permissions: 0o600)
        try AtomicFileStore.writeAtomically(Data("".utf8), to: siteDir.appendingPathComponent("google/auth/__init__.py"), permissions: 0o600)
        try AtomicFileStore.writeAtomically(Data("".utf8), to: googleAuth.appendingPathComponent("__init__.py"), permissions: 0o600)
        try AtomicFileStore.writeAtomically(Data("".utf8), to: googleTransport.appendingPathComponent("__init__.py"), permissions: 0o600)

        try AtomicFileStore.writeAtomically(
            Data("""
            import json

            class Credentials:
                def __init__(self, info):
                    self.token = info.get("token", "tok")
                    self.refresh_token = info.get("refresh_token", "rt")
                    self.client_id = info.get("client_id", "cid")
                    self.expired = bool(info.get("expired", False))
                    self._info = dict(info)

                @classmethod
                def from_authorized_user_info(cls, info, scopes=None):
                    return cls(info)

                def refresh(self, _req):
                    self.expired = False
                    self.token = "refreshed-tok"

                def to_json(self):
                    d = dict(self._info)
                    d["token"] = self.token
                    d["expired"] = self.expired
                    return json.dumps(d)
            """.utf8),
            to: googleAuth.appendingPathComponent("credentials.py"),
            permissions: 0o600
        )

        try AtomicFileStore.writeAtomically(
            Data("""
            class Request:
                pass

            class AuthorizedSession:
                def __init__(self, creds):
                    self.credentials = creds
            """.utf8),
            to: googleTransport.appendingPathComponent("requests.py"),
            permissions: 0o600
        )

        try AtomicFileStore.writeAtomically(
            Data("""
            def get_status_code(exc):
                resp = getattr(exc, "response", None)
                return getattr(resp, "status_code", None)
            """.utf8),
            to: colabPkg.appendingPathComponent("utils.py"),
            permissions: 0o600
        )

        try AtomicFileStore.writeAtomically(
            Data("""
            import json, os
            from datetime import datetime

            class SessionState:
                def __init__(
                    self,
                    name,
                    token,
                    url,
                    endpoint,
                    token_expires_at=None,
                    variant="DEFAULT",
                    accelerator="NONE",
                    machine_shape="STANDARD",
                    kernel_id=None,
                    session_id=None,
                ):
                    self.name = name
                    self.token = token
                    self.url = url
                    self.endpoint = endpoint
                    self.token_expires_at = token_expires_at
                    self.variant = variant
                    self.accelerator = accelerator
                    self.machine_shape = machine_shape
                    self.kernel_id = kernel_id
                    self.session_id = session_id

                def to_dict(self):
                    exp = self.token_expires_at.isoformat() if hasattr(self.token_expires_at, "isoformat") else self.token_expires_at
                    return {
                        "name": self.name,
                        "token": self.token,
                        "url": self.url,
                        "endpoint": self.endpoint,
                        "token_expires_at": exp,
                        "variant": self.variant,
                        "accelerator": self.accelerator,
                        "machine_shape": self.machine_shape,
                        "kernel_id": self.kernel_id,
                        "session_id": self.session_id,
                    }

            class StateStore:
                def __init__(self, path=None):
                    self.path = path or os.path.expanduser("~/.config/colab-cli/sessions.json")
                    os.makedirs(os.path.dirname(self.path), exist_ok=True)

                def _load(self):
                    if not os.path.exists(self.path):
                        return {}
                    with open(self.path, "r", encoding="utf-8") as fh:
                        txt = fh.read().strip()
                    if not txt:
                        return {}
                    raw = json.loads(txt)
                    return {k: SessionState(**v) for k, v in raw.items()}

                def _save(self, sessions):
                    data = {k: v.to_dict() for k, v in sessions.items()}
                    with open(self.path, "w", encoding="utf-8") as fh:
                        json.dump(data, fh, indent=2)

                def add(self, state):
                    hook_path = os.environ.get("MOCK_STATE_ADD_HOOK_PATH")
                    if hook_path and os.path.exists(hook_path):
                        with open(hook_path, "r", encoding="utf-8") as fh:
                            hook = json.load(fh)
                        mode = hook.get("mode")
                        marker = hook.get("marker_path")
                        if marker:
                            with open(marker, "w", encoding="utf-8") as fh:
                                fh.write(str(os.getpid()))
                        if mode == "crash_once":
                            try: os.remove(hook_path)
                            except OSError: pass
                            os._exit(98)
                        if mode == "gate_wait":
                            release = hook.get("release_path")
                            cap = float(hook.get("timeout", 10.0))
                            dl = time.monotonic() + cap
                            while (not release or not os.path.exists(release)) and time.monotonic() < dl:
                                time.sleep(0.02)
                    sessions = self._load()
                    sessions[state.name] = state
                    self._save(sessions)

                def get(self, name):
                    return self._load().get(name)

                def remove(self, name):
                    sessions = self._load()
                    if name in sessions:
                        del sessions[name]
                        self._save(sessions)

                def list(self):
                    return self._load()
            """.utf8),
            to: colabPkg.appendingPathComponent("state.py"),
            permissions: 0o600
        )

        try AtomicFileStore.writeAtomically(
            Data("""
            import json, os, time
            from datetime import datetime, timedelta, timezone
            from enum import Enum

            class Accelerator(str, Enum):
                NONE = "NONE"
                G4 = "G4"
                T4 = "T4"
                L4 = "L4"
                A100 = "A100"
                H100 = "H100"

            class Variant(str, Enum):
                DEFAULT = "DEFAULT"
                GPU = "GPU"
                TPU = "TPU"

            class AssignmentVariant(int, Enum):
                DEFAULT = 0
                GPU = 1
                TPU = 2

            class Shape(int, Enum):
                STANDARD = 0
                HIGH_RAM = 1

            HIGH_MEM_ONLY_ACCELERATORS = frozenset({Accelerator.L4})

            def resolve_assign_shape(accelerator, *, high_mem=False):
                if not high_mem or accelerator in HIGH_MEM_ONLY_ACCELERATORS:
                    return None
                return Shape.HIGH_RAM

            class Prod:
                domain = "https://colab.research.google.com"
                api = "https://colab.pa.googleapis.com"

            class RuntimeProxyInfo:
                def __init__(self, token="rt-tok", url="https://rt.example", ttl=3600):
                    self.token = token
                    self.url = url
                    self.token_expires_in_seconds = ttl
                def expires_at(self):
                    return datetime.now(timezone.utc) + timedelta(seconds=self.token_expires_in_seconds)

            class ListedAssignment:
                def __init__(self, endpoint, accelerator, variant=AssignmentVariant.GPU, machine_shape=Shape.STANDARD):
                    self.endpoint = endpoint
                    self.accelerator = Accelerator(accelerator)
                    self.variant = variant
                    self.machine_shape = machine_shape
                    self.runtime_proxy_info = RuntimeProxyInfo()

            class PostAssignmentResponse:
                def __init__(self, endpoint, accelerator, variant=AssignmentVariant.GPU):
                    self.endpoint = endpoint
                    self.accelerator = Accelerator(accelerator)
                    self.variant = variant
                    self.runtime_proxy_info = RuntimeProxyInfo()

            class Assignment:
                def __init__(self, endpoint):
                    self.endpoint = endpoint
                    self.runtime_proxy_info = RuntimeProxyInfo()

            class GetAssignmentResponse:
                def __init__(self, nbh, token="xsrf-tok"):
                    self.acc = "NONE"
                    self.nbh = str(nbh)
                    self.token = token
                    self.variant = Variant.GPU

            class ConsumptionUserInfo:
                def __init__(self, count):
                    self.assignments_count = count

            class _Resp:
                def __init__(self, status_code, headers=None, text=""):
                    self.status_code = status_code
                    self.headers = headers or {}
                    self.text = text

            class ReadTimeout(Exception):
                pass

            class ColabRequestError(Exception):
                def __init__(self, message, request=None, response=None, response_body=None):
                    super().__init__(message)
                    self.request = request
                    self.response = response
                    self.response_body = response_body

            class TooManyAssignmentsError(Exception):
                pass

            class Client:
                def __init__(self, env, session, logger=None):
                    self.env = env
                    self.session = session
                    self.state_path = "\(serverStatePath.path)"
                    self.log_path = "\(workerLogPath.path)"
                    self._log({"event": "client_init", "pid": os.getpid()})

                def _log(self, row):
                    with open(self.log_path, "a", encoding="utf-8") as fh:
                        fh.write(json.dumps(row) + "\\n")

                def _load_state(self):
                    if not os.path.exists(self.state_path):
                        return {"queue": [], "assignments": [], "ccu_count": None}
                    with open(self.state_path, "r", encoding="utf-8") as fh:
                        return json.load(fh)

                def _save_state(self, st):
                    with open(self.state_path, "w", encoding="utf-8") as fh:
                        json.dump(st, fh)

                def get_consumption_user_info(self):
                    st = self._load_state()
                    cnt = st.get("ccu_count")
                    if cnt is None:
                        cnt = len(st.get("assignments", []))
                    return ConsumptionUserInfo(cnt)

                def list_assignments(self):
                    st = self._load_state()
                    self._log({"event": "list_assignments", "pid": os.getpid()})
                    out = []
                    for row in st.get("assignments", []):
                        shape = Shape.HIGH_RAM if row.get("high_mem") else Shape.STANDARD
                        out.append(ListedAssignment(row["endpoint"], row.get("accelerator", "A100"), machine_shape=shape))
                    return out

                def unassign(self, endpoint):
                    st = self._load_state()
                    st["assignments"] = [a for a in st.get("assignments", []) if a.get("endpoint") != endpoint]
                    self._save_state(st)
                    self._log({"event": "unassign", "pid": os.getpid(), "endpoint": endpoint})

                def _get_assignment(self, notebook_hash, variant=None, accelerator=None, shape=None):
                    st = self._load_state()
                    nbh_map = st.get("nbh_map", {})
                    ep = nbh_map.get(str(notebook_hash))
                    self._log({"event": "get_assignment", "pid": os.getpid(), "nbh": str(notebook_hash), "matched": ep})
                    if ep:
                        return Assignment(ep)
                    return GetAssignmentResponse(notebook_hash)

                def assign(self, notebook_hash, variant=None, accelerator=None, shape=None):
                    st = self._load_state()
                    retries_env = os.environ.get("COLAB_CLI_ASSIGN_RETRIES")
                    self._log({"event": "assign", "pid": os.getpid(), "retries": retries_env, "accel": accelerator.value if accelerator else "NONE", "high_mem": shape == Shape.HIGH_RAM})
                    queue = st.get("queue", [])
                    action = queue.pop(0) if queue else {"type": "ok"}
                    self._save_state(st)
                    kind = action.get("type", "ok")
                    if kind == "ok":
                        ep = action.get("endpoint") or f"m-s-worker-{len(st.get('assignments', [])) + 1}"
                        st.setdefault("assignments", []).append({
                            "endpoint": ep,
                            "accelerator": accelerator.value if accelerator else "A100",
                            "high_mem": shape == Shape.HIGH_RAM,
                        })
                        st.setdefault("nbh_map", {})[str(notebook_hash)] = ep
                        self._save_state(st)
                        return PostAssignmentResponse(ep, accelerator.value if accelerator else "A100")
                    if kind == "ghost_read_timeout":
                        ep = action["endpoint"]
                        st.setdefault("assignments", []).append({
                            "endpoint": ep,
                            "accelerator": accelerator.value if accelerator else "A100",
                            "high_mem": shape == Shape.HIGH_RAM,
                        })
                        if action.get("extra_external"):
                            st["assignments"].append(action["extra_external"])
                        st.setdefault("nbh_map", {})[str(notebook_hash)] = ep
                        self._save_state(st)
                        raise ReadTimeout("simulated read timeout")
                    if kind == "ghost_502":
                        ep = action["endpoint"]
                        st.setdefault("assignments", []).append({
                            "endpoint": ep,
                            "accelerator": accelerator.value if accelerator else "A100",
                            "high_mem": shape == Shape.HIGH_RAM,
                        })
                        st.setdefault("nbh_map", {})[str(notebook_hash)] = ep
                        self._save_state(st)
                        raise ColabRequestError("502", response=_Resp(502, text="Bad Gateway"), response_body="Bad Gateway")
                    if kind == "ghost_cancel_sleep":
                        ep = action["endpoint"]
                        st.setdefault("assignments", []).append({
                            "endpoint": ep,
                            "accelerator": accelerator.value if accelerator else "A100",
                            "high_mem": shape == Shape.HIGH_RAM,
                        })
                        st.setdefault("nbh_map", {})[str(notebook_hash)] = ep
                        self._save_state(st)
                        time.sleep(float(action.get("sleep", 5.0)))
                        return PostAssignmentResponse(ep, accelerator.value if accelerator else "A100")
                    if kind == "no_ghost_cancel_sleep":
                        marker = action.get("marker_path")
                        if marker:
                            with open(marker, "w", encoding="utf-8") as fh:
                                fh.write("sleeping")
                        time.sleep(float(action.get("sleep", 5.0)))
                        raise ReadTimeout("slept")
                    if kind == "http":
                        status = int(action["status"])
                        headers = action.get("headers") or {}
                        body = action.get("body") or ""
                        if status == 412:
                            raise TooManyAssignmentsError(body or "TooManyAssignments")
                        raise ColabRequestError(f"http {status}", response=_Resp(status, headers=headers, text=body), response_body=body)
                    raise RuntimeError("unknown_mock_action")
            """.utf8),
            to: colabPkg.appendingPathComponent("client.py"),
            permissions: 0o600
        )
    }

    @Test("13. Persistent colabAssignWorker reuses Client, maps 502/504/429/412/403/400 accurately, respawns on key change, and shuts down cleanly")
    func persistentAssignWorkerAndStructuredErrorMapping() async throws {
        // Direct mapCLIError verification: 502/504 -> .gatewayTimeout502_504 (distinct from .proxyOffline); 403 quota vs denylisted
        #expect(ColabSlotCoordinator.mapCLIError(stdout: "", stderr: "502 Bad Gateway", exitCode: 1) == .gatewayTimeout502_504)
        #expect(ColabSlotCoordinator.mapCLIError(stdout: "", stderr: "HTTP 504 Gateway Timeout", exitCode: 1) == .gatewayTimeout502_504)
        #expect(ColabSlotCoordinator.mapCLIError(stdout: "", stderr: "ProxyError: cannot connect to proxy", exitCode: 1) == .proxyOffline)
        #expect(ColabSlotCoordinator.mapCLIError(stdout: "", stderr: "403 Forbidden: QUOTA_EXCEEDED", exitCode: 1) == .quotaExceeded403)
        #expect(ColabSlotCoordinator.mapCLIError(stdout: "", stderr: "403 Forbidden: account DENYLISTED", exitCode: 1) == .denylisted403)
        #expect(ColabSlotCoordinator.mapCLIError(stdout: "", stderr: "403 PERMISSION_DENIED: INELIGIBLE_RUNTIME_SPEC", exitCode: 1) == .denylisted403)
        #expect(ColabSlotCoordinator.mapCLIError(stdout: "", stderr: "403 Forbidden: blocked from accessing Colab runtimes due to suspected abusive activity", exitCode: 1) == .denylisted403)

        let dir = try makeTempDir("assign-worker")
        defer { try? FileManager.default.removeItem(at: dir) }

        let py = try python3URL()
        let fakeHome = dir.appendingPathComponent("home", isDirectory: true)
        let appSupportRoot = dir.appendingPathComponent("app-support", isDirectory: true)
        let siteDir = dir.appendingPathComponent("site", isDirectory: true)
        let keyringFile = dir.appendingPathComponent("keyring.json")
        let serverStatePath = dir.appendingPathComponent("mock-server.json")
        let workerLogPath = dir.appendingPathComponent("worker-events.jsonl")
        let execLogPath = dir.appendingPathComponent("colab-exec.log")
        try FileManager.default.createDirectory(at: fakeHome, withIntermediateDirectories: true)
        try installFakeKeyringModule(in: siteDir)
        try installMockColabCLIPackage(in: siteDir, serverStatePath: serverStatePath, workerLogPath: workerLogPath)

        let tokenA = #"{"token":"acc-w","refresh_token":"rt-w","client_id":"cid"}"#
        try AtomicFileStore.writeAtomically(
            try JSONEncoder().encode(["google-colab-cli::oauth_token": tokenA]),
            to: keyringFile,
            permissions: 0o600
        )

        let fakeColab = dir.appendingPathComponent("colab")
        try writeExecutable(
            """
            #!\(py.path)
            import sys
            args = sys.argv[1:]
            if "whoami" in args:
                print("worker@example.com")
                sys.exit(0)
            if "exec" in args:
                with open("\(execLogPath.path)", "a", encoding="utf-8") as fh:
                    fh.write("exec\\n")
                print("HIMALAYA_VRAM_MIB:81920")
                sys.exit(0)
            sys.exit(2)
            """,
            at: fakeColab
        )
        try installFakeColabCLIBridge(in: siteDir, delegatingTo: fakeColab, overwriteClient: false)

        let proxyPortLock = OSAllocatedUnfairLock<Int>(initialState: 0)
        let proxyConfigProvider: @Sendable () -> ProxyConfig = {
            let p = proxyPortLock.withLock { $0 }
            if p == 0 {
                return ProxyConfig(routingMode: .direct)
            }
            return ProxyConfig(routingMode: .externalProxy, portMode: .split, host: "127.0.0.1", httpPort: p, httpsPort: p)
        }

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
            proxyConfigProvider: proxyConfigProvider,
            toolchainProvider: { snapshot },
            baseEnvironmentProvider: { baseEnv },
            homeDirectoryURL: fakeHome,
            logCenter: nil
        )
        let acct = try #require(try await coordinator.adoptActiveKeyringAccount())
        let workerLogCenter = AppLogCenter(capacity: 128)
        let runner = ColabCLIRunner(
            paths: paths,
            slotCoordinator: coordinator,
            secretStore: ComputeSecretStore(paths: paths),
            proxyConfigProvider: proxyConfigProvider,
            toolchainProvider: { snapshot },
            baseEnvironmentProvider: { baseEnv },
            homeDirectoryURL: fakeHome,
            logCenter: workerLogCenter
        )

        // Seed queued actions: ok(L4) -> 502 -> 429(Retry-After:45) -> 412(activeAssignments:2) -> 403 QUOTA_EXCEEDED -> 403 DENYLISTED -> 403 INELIGIBLE_RUNTIME_SPEC -> 503 HTML w/ secret -> 400 -> ok(A100)
        let seedState: [String: Any] = [
            "queue": [
                ["type": "ok", "endpoint": "m-s-l4-keepalive"],
                ["type": "http", "status": 502, "body": "Bad Gateway"],
                ["type": "http", "status": 429, "headers": ["Retry-After": "45"], "body": "RATE_LIMIT_EXCEEDED"],
                ["type": "http", "status": 412, "body": "TooManyAssignments"],
                ["type": "http", "status": 403, "body": "QUOTA_EXCEEDED"],
                ["type": "http", "status": 403, "body": "DENYLISTED"],
                ["type": "http", "status": 403, "body": "PERMISSION_DENIED: INELIGIBLE_RUNTIME_SPEC"],
                ["type": "http", "status": 503, "body": "<html><title>Error 503</title><body>Service Unavailable Bearer secret_tok_999</body></html>"],
                ["type": "http", "status": 400, "body": "INVALID_ARGUMENT"],
                ["type": "ok", "endpoint": "m-s-a100-respawn"]
            ],
            "assignments": [
                ["endpoint": "m-s-existing-1", "accelerator": "T4"],
                ["endpoint": "m-s-existing-l4-browser", "accelerator": "L4"]
            ],
            "ccu_count": 2
        ]
        try AtomicFileStore.writeAtomically(
            try JSONSerialization.data(withJSONObject: seedState),
            to: serverStatePath,
            permissions: 0o600
        )

        // 1. Non-80GB L4 allocation skips blocking nvidia-smi and persists via colab_cli.state.StateStore
        let l4Res = try await runner.allocateSession(
            request: ComputeAllocationRequest(
                accountID: acct.id,
                sessionName: "sniper-l4",
                accelerator: .l4,
                requestHighMem: false,
                require80GB: false
            )
        )
        #expect(l4Res.endpoint == "m-s-l4-keepalive")
        #expect(l4Res.measuredVRAMGB == ColabAccelerator.l4.conservativeUsableVRAMGiB)
        #expect(!FileManager.default.fileExists(atPath: execLogPath.path), "Non-80GB request must skip blocking nvidia-smi")

        let stateURL = try await coordinator.accountStateFileURL(for: acct.id)
        let stateObj = try #require(try JSONSerialization.jsonObject(with: try AtomicFileStore.readData(at: stateURL)) as? [String: Any])
        let persistedL4 = try #require(stateObj["sniper-l4"] as? [String: Any])
        #expect((persistedL4["endpoint"] as? String) == "m-s-l4-keepalive")
        #expect((persistedL4["accelerator"] as? String) == "L4")

        // 2. Structured errors on the same persistent worker (502, 429 Retry-After, 412 activeAssignments, 403 quota/denylist, 400)
        await #expect(throws: ComputeBackendError.gatewayTimeout502_504) {
            _ = try await runner.allocateSession(
                request: ComputeAllocationRequest(accountID: acct.id, sessionName: "s-502", accelerator: .l4, requestHighMem: false, require80GB: false)
            )
        }
        await #expect(throws: ComputeBackendError.assignRateLimit429(retryAfterSeconds: 45)) {
            _ = try await runner.allocateSession(
                request: ComputeAllocationRequest(accountID: acct.id, sessionName: "s-429", accelerator: .l4, requestHighMem: false, require80GB: false)
            )
        }
        await #expect(throws: ComputeBackendError.precondition412(activeAssignments: 2)) {
            _ = try await runner.allocateSession(
                request: ComputeAllocationRequest(accountID: acct.id, sessionName: "s-412", accelerator: .l4, requestHighMem: false, require80GB: false)
            )
        }
        // Verify 412 did NOT hijack the same-accelerator external L4 browser session into colab-state.json
        let stateAfter412 = try #require(try JSONSerialization.jsonObject(with: try AtomicFileStore.readData(at: stateURL)) as? [String: Any])
        #expect(stateAfter412["s-412"] == nil)
        let srvAfter412 = try #require(try JSONSerialization.jsonObject(with: try AtomicFileStore.readData(at: serverStatePath)) as? [String: Any])
        let srv412Endpoints = ((srvAfter412["assignments"] as? [[String: Any]]) ?? []).compactMap { $0["endpoint"] as? String }
        #expect(srv412Endpoints.contains("m-s-existing-l4-browser"))
        await #expect(throws: ComputeBackendError.quotaExceeded403) {
            _ = try await runner.allocateSession(
                request: ComputeAllocationRequest(accountID: acct.id, sessionName: "s-403q", accelerator: .l4, requestHighMem: false, require80GB: false)
            )
        }
        await #expect(throws: ComputeBackendError.denylisted403) {
            _ = try await runner.allocateSession(
                request: ComputeAllocationRequest(accountID: acct.id, sessionName: "s-403d", accelerator: .l4, requestHighMem: false, require80GB: false)
            )
        }
        await #expect(throws: ComputeBackendError.denylisted403) {
            _ = try await runner.allocateSession(
                request: ComputeAllocationRequest(accountID: acct.id, sessionName: "s-403-ineligible", accelerator: .l4, requestHighMem: false, require80GB: false)
            )
        }
        await #expect(throws: ComputeBackendError.allocationCapacity503) {
            _ = try await runner.allocateSession(
                request: ComputeAllocationRequest(accountID: acct.id, sessionName: "s-503-html", accelerator: .l4, requestHighMem: false, require80GB: false)
            )
        }
        await #expect(throws: ComputeBackendError.acceleratorRejected400) {
            _ = try await runner.allocateSession(
                request: ComputeAllocationRequest(accountID: acct.id, sessionName: "s-400", accelerator: .h100, requestHighMem: false, require80GB: false)
            )
        }

        // Verify structured worker diagnostics log status, elapsedMs, redacted body excerpt, and bodyCodes
        let workerDiagMessages = workerLogCenter.snapshot().entries.map(\.message)
        #expect(workerDiagMessages.contains(where: { $0.contains("status=503") && $0.contains("elapsedMs=") && $0.contains("Error 503") && $0.contains("[REDACTED]") && !$0.contains("secret_tok_999") }))
        #expect(workerDiagMessages.contains(where: { $0.contains("status=403") && $0.contains("INELIGIBLE_RUNTIME_SPEC") && $0.contains("mapped=denylisted403") }))

        // Verify all 9 calls above reused the exact same worker PID and enforced COLAB_CLI_ASSIGN_RETRIES=0
        let logText1 = String(decoding: try AtomicFileStore.readData(at: workerLogPath), as: UTF8.self)
        let events1 = logText1.components(separatedBy: .newlines).compactMap { line -> [String: Any]? in
            guard !line.isEmpty, let d = line.data(using: .utf8) else { return nil }
            return try? JSONSerialization.jsonObject(with: d) as? [String: Any]
        }
        let initPIDs1 = Set(events1.filter { ($0["event"] as? String) == "client_init" }.compactMap { ($0["pid"] as? NSNumber)?.int32Value })
        #expect(initPIDs1.count == 1)
        let firstWorkerPID = try #require(initPIDs1.first)
        let assignRetries = events1.filter { ($0["event"] as? String) == "assign" }.compactMap { $0["retries"] as? String }
        #expect(assignRetries.count == 9)
        #expect(assignRetries.allSatisfy { $0 == "0" })

        // 3. Proxy config fingerprint change -> respawns new worker PID; require80GB=true triggers nvidia-smi
        proxyPortLock.withLock { $0 = 18080 }
        let a100Res = try await runner.allocateSession(
            request: ComputeAllocationRequest(accountID: acct.id, sessionName: "s-respawn", accelerator: .a100, requestHighMem: true, require80GB: true)
        )
        #expect(a100Res.endpoint == "m-s-a100-respawn")
        #expect(a100Res.measuredVRAMGB == 80.0)
        #expect(FileManager.default.fileExists(atPath: execLogPath.path))

        let logText2 = String(decoding: try AtomicFileStore.readData(at: workerLogPath), as: UTF8.self)
        let events2 = logText2.components(separatedBy: .newlines).compactMap { line -> [String: Any]? in
            guard !line.isEmpty, let d = line.data(using: .utf8) else { return nil }
            return try? JSONSerialization.jsonObject(with: d) as? [String: Any]
        }
        let initPIDs2 = Set(events2.filter { ($0["event"] as? String) == "client_init" }.compactMap { ($0["pid"] as? NSNumber)?.int32Value })
        #expect(initPIDs2.count == 2)
        let secondWorkerPID = try #require(initPIDs2.subtracting([firstWorkerPID]).first)
        #expect(await waitUntilPIDDead(firstWorkerPID))

        // 4. shutdownLocalSubprocessesOnly terminates persistent worker cleanly
        await runner.shutdownLocalSubprocessesOnly()
        #expect(await waitUntilPIDDead(secondWorkerPID))
    }

    @Test("14. Ghost-session reconciliation claims ReadTimeout/502 sessions into StateStore, unassigns on cancel, and skips blocking nvidia-smi for non-80GB")
    func ghostSessionReconciliationAndSkipBlockingProbe() async throws {
        let dir = try makeTempDir("ghost-reconcile")
        defer { try? FileManager.default.removeItem(at: dir) }

        let py = try python3URL()
        let fakeHome = dir.appendingPathComponent("home", isDirectory: true)
        let appSupportRoot = dir.appendingPathComponent("app-support", isDirectory: true)
        let siteDir = dir.appendingPathComponent("site", isDirectory: true)
        let keyringFile = dir.appendingPathComponent("keyring.json")
        let serverStatePath = dir.appendingPathComponent("mock-server.json")
        let workerLogPath = dir.appendingPathComponent("worker-events.jsonl")
        let execLogPath = dir.appendingPathComponent("colab-exec.log")
        try FileManager.default.createDirectory(at: fakeHome, withIntermediateDirectories: true)
        try installFakeKeyringModule(in: siteDir)
        try installMockColabCLIPackage(in: siteDir, serverStatePath: serverStatePath, workerLogPath: workerLogPath)

        let tokenA = #"{"token":"acc-g","refresh_token":"rt-g","client_id":"cid"}"#
        try AtomicFileStore.writeAtomically(
            try JSONEncoder().encode(["google-colab-cli::oauth_token": tokenA]),
            to: keyringFile,
            permissions: 0o600
        )

        let oauthOnProbeFlag = dir.appendingPathComponent("oauth-on-probe.flag")
        let noGhostSleepMarker = dir.appendingPathComponent("no-ghost-sleep.flag")
        let fakeColab = dir.appendingPathComponent("colab")
        try writeExecutable(
            """
            #!\(py.path)
            import os, sys
            args = sys.argv[1:]
            if "whoami" in args:
                print("ghost@example.com")
                sys.exit(0)
            if "exec" in args:
                if os.path.exists("\(oauthOnProbeFlag.path)"):
                    sys.stderr.write("To authorize colab-cli, visit this URL in any browser:\\n")
                    sys.stderr.flush()
                    sys.exit(1)
                with open("\(execLogPath.path)", "a", encoding="utf-8") as fh:
                    fh.write("exec\\n")
                print("HIMALAYA_VRAM_MIB:81920")
                sys.exit(0)
            sys.exit(2)
            """,
            at: fakeColab
        )
        try installFakeColabCLIBridge(in: siteDir, delegatingTo: fakeColab, overwriteClient: false)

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
        defer { Task { await runner.shutdownLocalSubprocessesOnly() } }

        let seedState: [String: Any] = [
            "queue": [
                ["type": "ghost_read_timeout", "endpoint": "m-s-ghost-rt", "extra_external": ["endpoint": "m-s-concurrent-browser-a100", "accelerator": "A100", "high_mem": false]],
                ["type": "ghost_502", "endpoint": "m-s-ghost-502"],
                ["type": "ghost_cancel_sleep", "endpoint": "m-s-ghost-cancel", "sleep": 5.0],
                ["type": "no_ghost_cancel_sleep", "marker_path": noGhostSleepMarker.path, "sleep": 5.0],
                ["type": "ok", "endpoint": "m-s-a100-oauth-orphan"]
            ],
            "assignments": [
                ["endpoint": "m-s-external-browser-l4", "accelerator": "L4"]
            ]
        ]
        try AtomicFileStore.writeAtomically(
            try JSONSerialization.data(withJSONObject: seedState),
            to: serverStatePath,
            permissions: 0o600
        )

        // 1. ReadTimeout after server assigned m-s-ghost-rt (non-80GB A100) -> claimed via reconcile, skips nvidia-smi, returns 40.0 GiB fallback
        let rtClaim = try await runner.allocateSession(
            request: ComputeAllocationRequest(accountID: acct.id, sessionName: "ghost-rt", accelerator: .a100, requestHighMem: false, require80GB: false)
        )
        #expect(rtClaim.endpoint == "m-s-ghost-rt")
        #expect(rtClaim.measuredVRAMGB == ColabAccelerator.a100.conservativeUsableVRAMGiB)
        #expect(!FileManager.default.fileExists(atPath: execLogPath.path))

        // 2. 502 after server assigned m-s-ghost-502 -> claimed via reconcile & persisted to StateStore
        let claim502 = try await runner.allocateSession(
            request: ComputeAllocationRequest(accountID: acct.id, sessionName: "ghost-502", accelerator: .l4, requestHighMem: false, require80GB: false)
        )
        #expect(claim502.endpoint == "m-s-ghost-502")
        let stateURL = try await coordinator.accountStateFileURL(for: acct.id)
        let stateObj = try #require(try JSONSerialization.jsonObject(with: try AtomicFileStore.readData(at: stateURL)) as? [String: Any])
        #expect((stateObj["ghost-rt"] as? [String: Any])?["endpoint"] as? String == "m-s-ghost-rt")
        #expect((stateObj["ghost-502"] as? [String: Any])?["endpoint"] as? String == "m-s-ghost-502")

        // 3. Cancellation mid-assign after server created m-s-ghost-cancel -> unassigns ghost endpoint cleanly!
        let cancelTask = Task {
            try await runner.allocateSession(
                request: ComputeAllocationRequest(accountID: acct.id, sessionName: "ghost-cancel", accelerator: .t4, requestHighMem: false, require80GB: false)
            )
        }
        let deadline = Date().addingTimeInterval(5.0)
        var createdGhost = false
        while Date() < deadline {
            if let data = try? AtomicFileStore.readData(at: serverStatePath),
               let srv = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let assignments = srv["assignments"] as? [[String: Any]],
               assignments.contains(where: { ($0["endpoint"] as? String) == "m-s-ghost-cancel" })
            {
                createdGhost = true
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(createdGhost, "Server should have created m-s-ghost-cancel before Task cancellation")
        cancelTask.cancel()
        do {
            _ = try await cancelTask.value
            Issue.record("Expected ComputeBackendError.cancelled")
        } catch let err as ComputeBackendError {
            #expect(err == .cancelled)
        }

        let srvAfterCancel = try #require(try JSONSerialization.jsonObject(with: try AtomicFileStore.readData(at: serverStatePath)) as? [String: Any])
        let remainingEndpoints = ((srvAfterCancel["assignments"] as? [[String: Any]]) ?? []).compactMap { $0["endpoint"] as? String }
        #expect(!remainingEndpoints.contains("m-s-ghost-cancel"), "Cancelled ghost allocation MUST be unassigned on server")
        #expect(remainingEndpoints.contains("m-s-ghost-rt"))
        #expect(remainingEndpoints.contains("m-s-ghost-502"))
        #expect(remainingEndpoints.contains("m-s-concurrent-browser-a100"))
        #expect(remainingEndpoints.contains("m-s-external-browser-l4"))

        // 4. Cancellation when NO ghost was created for this nbh MUST NOT unassign pre-existing same-accelerator external L4 session
        let noGhostTask = Task {
            try await runner.allocateSession(
                request: ComputeAllocationRequest(accountID: acct.id, sessionName: "no-ghost-cancel", accelerator: .l4, requestHighMem: false, require80GB: false)
            )
        }
        _ = try await waitForFile(noGhostSleepMarker)
        noGhostTask.cancel()
        await #expect(throws: ComputeBackendError.cancelled) {
            _ = try await noGhostTask.value
        }
        let srvAfterNoGhost = try #require(try JSONSerialization.jsonObject(with: try AtomicFileStore.readData(at: serverStatePath)) as? [String: Any])
        let endpointsAfterNoGhost = ((srvAfterNoGhost["assignments"] as? [[String: Any]]) ?? []).compactMap { $0["endpoint"] as? String }
        #expect(endpointsAfterNoGhost.contains("m-s-external-browser-l4"), "External same-accelerator session must never be unassigned when nbh created nothing")

        // 5. Strict 80GB nvidia-smi probe triggering oauthPromptDetected MUST unassign the freshly allocated endpoint (zero orphan billing)
        try AtomicFileStore.writeAtomically(Data("1".utf8), to: oauthOnProbeFlag, permissions: 0o600)
        await #expect(throws: ComputeBackendError.oauthAuthorizationRequired) {
            _ = try await runner.allocateSession(
                request: ComputeAllocationRequest(accountID: acct.id, sessionName: "strict-80-oauth", accelerator: .a100, requestHighMem: true, require80GB: true)
            )
        }
        let srvAfterOAuthProbe = try #require(try JSONSerialization.jsonObject(with: try AtomicFileStore.readData(at: serverStatePath)) as? [String: Any])
        let endpointsAfterOAuth = ((srvAfterOAuthProbe["assignments"] as? [[String: Any]]) ?? []).compactMap { $0["endpoint"] as? String }
        #expect(!endpointsAfterOAuth.contains("m-s-a100-oauth-orphan"), "Strict 80GB probe failure must unassign newly allocated instance")
    }

    @Test("15. bootstrapWorkload maxRunMinutesOverride, HIMALAYA_VRAM_MIB remote tune & progress backfill, inspectToolchain cache TTL, and SystemActivityAssertionManager")
    @MainActor
    func bootstrapOverrideVRAMBackfillToolchainCacheAndSystemActivity() async throws {
        // Part A: SystemActivityAssertionManager mode mapping, deinit cleanup, and zero token leaks
        final class FakeToken: NSObject, @unchecked Sendable {}
        let eventsLock = OSAllocatedUnfairLock<[(action: String, options: ProcessInfo.ActivityOptions, reason: String, id: ObjectIdentifier)]>(initialState: [])
        let activeIDsLock = OSAllocatedUnfairLock<Set<ObjectIdentifier>>(initialState: [])

        do {
            let mgr = SystemActivityAssertionManager(
                beginActivity: { options, reason in
                    let tok = FakeToken()
                    let oid = ObjectIdentifier(tok)
                    activeIDsLock.withLock { _ = $0.insert(oid) }
                    eventsLock.withLock { $0.append(("begin", options, reason, oid)) }
                    return tok
                },
                endActivity: { tok in
                    let oid = ObjectIdentifier(tok)
                    activeIDsLock.withLock { _ = $0.remove(oid) }
                    eventsLock.withLock { $0.append(("end", [], "", oid)) }
                }
            )
            mgr.updateActivity(mode: .preventAppNap, reason: "Armed window")
            #expect(mgr.currentMode == .preventAppNap)
            #expect(mgr.hasActiveToken == true)
            #expect(activeIDsLock.withLock { $0.count } == 1)

            mgr.updateActivity(mode: .preventAppNapAndIdleSleep, reason: "Probing window")
            #expect(mgr.currentMode == .preventAppNapAndIdleSleep)
            #expect(activeIDsLock.withLock { $0.count } == 1)

            // Duplicate update is a no-op
            mgr.updateActivity(mode: .preventAppNapAndIdleSleep, reason: "Probing window")
            #expect(eventsLock.withLock { $0.count } == 3) // begin, end, begin

            mgr.updateActivity(mode: .none, reason: "Stopped")
            #expect(mgr.currentMode == .none)
            #expect(mgr.hasActiveToken == false)
            #expect(activeIDsLock.withLock { $0.isEmpty })

            // Re-arm then drop out of scope -> deinit releases token
            mgr.updateActivity(mode: .preventAppNapAndIdleSleep, reason: "Deinit test")
            #expect(activeIDsLock.withLock { $0.count } == 1)
        }
        #expect(activeIDsLock.withLock { $0.isEmpty }, "SystemActivityAssertionManager deinit MUST release active token")
        let recorded = eventsLock.withLock { $0 }
        let begins = recorded.filter { $0.action == "begin" }
        #expect(begins.count == 3)
        #expect(begins[0].options == .userInitiated)
        #expect(begins[1].options == [.userInitiated, .idleSystemSleepDisabled])

        // Real ProcessInfo smoke check (starts/ends cleanly without touching host daemons)
        let realMgr = SystemActivityAssertionManager()
        realMgr.updateActivity(mode: .preventAppNap, reason: "HimalayaTest")
        realMgr.updateActivity(mode: .preventAppNapAndIdleSleep, reason: "HimalayaTestIdle")
        realMgr.updateActivity(mode: .none, reason: "Done")
        #expect(realMgr.currentMode == .none)

        // Part B: maxRunMinutesOverride + remote HIMALAYA_VRAM_MIB script tuning + progress backfill + inspectToolchain cache TTL
        let dir = try makeTempDir("bootstrap-cache")
        defer { try? FileManager.default.removeItem(at: dir) }

        let py = try python3URL()
        let fakeHome = dir.appendingPathComponent("home", isDirectory: true)
        let appSupportRoot = dir.appendingPathComponent("app-support", isDirectory: true)
        let siteDir = dir.appendingPathComponent("site", isDirectory: true)
        let keyringFile = dir.appendingPathComponent("keyring.json")
        let capturedScriptFile = dir.appendingPathComponent("captured-bootstrap.py")
        let versionLogFile = dir.appendingPathComponent("version-calls.log")
        try FileManager.default.createDirectory(at: fakeHome, withIntermediateDirectories: true)
        try installFakeKeyringModule(in: siteDir)

        let sshDir = fakeHome.appendingPathComponent(".ssh", isDirectory: true)
        try FileManager.default.createDirectory(at: sshDir, withIntermediateDirectories: true)
        try AtomicFileStore.writeAtomically(Data("PRIV".utf8), to: sshDir.appendingPathComponent("id_ed25519"), permissions: 0o600)
        try AtomicFileStore.writeAtomically(Data("ssh-ed25519 AAAA".utf8), to: sshDir.appendingPathComponent("id_ed25519.pub"), permissions: 0o600)

        let tokenA = #"{"token":"acc-b","refresh_token":"rt-b","client_id":"cid"}"#
        try AtomicFileStore.writeAtomically(
            try JSONEncoder().encode(["google-colab-cli::oauth_token": tokenA]),
            to: keyringFile,
            permissions: 0o600
        )

        let fakeColab = dir.appendingPathComponent("colab")
        try writeExecutable(
            """
            #!\(py.path)
            import sys
            args = sys.argv[1:]
            if "version" in args or "--version" in args:
                with open("\(versionLogFile.path)", "a", encoding="utf-8") as fh:
                    fh.write("version\\n")
                print("colab 0.8.0")
                sys.exit(0)
            if "whoami" in args:
                print("boot@example.com")
                sys.exit(0)
            if "exec" in args:
                src = sys.stdin.read()
                with open("\(capturedScriptFile.path)", "w", encoding="utf-8") as fh:
                    fh.write(src)
                print("HIMALAYA_VRAM_MIB:40960")
                print('HIMALAYA_WORKLOAD_PROGRESS:{"stage":"installingWatchdog","fraction":0.2}')
                print('HIMALAYA_WORKLOAD_PROGRESS:{"stage":"healthChecking","fraction":1.0}')
                sys.exit(0)
            sys.exit(2)
            """,
            at: fakeColab
        )
        try installFakeColabCLIBridge(in: siteDir, delegatingTo: fakeColab)

        let paths = AppSupportPaths(rootURL: appSupportRoot)
        try paths.ensureComputeDirectories()
        // Seed persisted maxRunMinutes=120 so we verify maxRunMinutesOverride=1440 wins
        try AtomicFileStore.writeAtomically(
            Data(#"{"guardsConfig":{"maxRunMinutes":120,"balanceFloorCU":5.0,"defaultIdleMinutes":30,"defaultCloudflareMinutes":30}}"#.utf8),
            to: paths.computeHistoryFileURL,
            permissions: 0o600
        )

        let baseEnv: [String: String] = [
            "PATH": "/usr/bin:/bin",
            "PYTHONPATH": siteDir.path,
            "FAKE_KEYRING_PATH": keyringFile.path
        ]
        let service = LiveComputeBackendService(
            proxyConfigProvider: { ProxyConfig(routingMode: .direct) },
            logCenter: nil,
            appSupportPaths: paths,
            toolchainResolver: ColabToolchainResolver(processRunner: ToolchainProbeStubs.healthyRunner()),
            homeDirectoryURL: fakeHome,
            baseEnvironmentProvider: { baseEnv },
            customColabPath: fakeColab.path,
            toolchainCacheTTL: .seconds(600)
        )
        let acct = try #require(try await service.adoptActiveKeyringAccount())

        // 1. inspectToolchain caches healthy result for 10m TTL and honors forceRefresh
        let r1 = try await service.inspectToolchain(requiresPySocks: false)
        let r2 = try await service.inspectToolchain(requiresPySocks: false)
        #expect(r1 == r2)
        #expect(r1.colabVersion == "colab 0.8.0")
        let vCountBeforeForce = String(decoding: try AtomicFileStore.readData(at: versionLogFile), as: UTF8.self)
            .components(separatedBy: .newlines).filter { !$0.isEmpty }.count
        #expect(vCountBeforeForce == 1, "Healthy cached toolchainReport must be reused without re-probing colab --version")

        _ = try await service.inspectToolchain(requiresPySocks: false, forceRefresh: true)
        let vCountAfterForce = String(decoding: try AtomicFileStore.readData(at: versionLogFile), as: UTF8.self)
            .components(separatedBy: .newlines).filter { !$0.isEmpty }.count
        #expect(vCountAfterForce == 2, "forceRefresh=true must bypass cached toolchainReport")

        // 2. Short TTL expiration re-probes automatically
        let shortTTLService = LiveComputeBackendService(
            proxyConfigProvider: { ProxyConfig(routingMode: .direct) },
            logCenter: nil,
            appSupportPaths: paths,
            toolchainResolver: ColabToolchainResolver(processRunner: ToolchainProbeStubs.healthyRunner()),
            homeDirectoryURL: fakeHome,
            baseEnvironmentProvider: { baseEnv },
            customColabPath: fakeColab.path,
            toolchainCacheTTL: .milliseconds(50)
        )
        _ = try await shortTTLService.inspectToolchain(requiresPySocks: false)
        try await Task.sleep(for: .milliseconds(80))
        _ = try await shortTTLService.inspectToolchain(requiresPySocks: false)
        let vCountAfterExpiry = String(decoding: try AtomicFileStore.readData(at: versionLogFile), as: UTF8.self)
            .components(separatedBy: .newlines).filter { !$0.isEmpty }.count
        #expect(vCountAfterExpiry == 4)

        // 3. bootstrapWorkload with maxRunMinutesOverride (clamped <= 1440) + HIMALAYA_VRAM_MIB backfill via onProgress
        let observedVRAM = OSAllocatedUnfairLock<[Double]>(initialState: [])
        var draft = ComputeDraftConfig.defaultConfig(for: .llm)
        draft.accelerator = .a100
        draft.require80GB = false
        try await service.bootstrapWorkload(
            accountID: acct.id,
            sessionName: "sess-vram-backfill",
            config: draft,
            maxRunMinutesOverride: 9_999
        ) { progress in
            if let vram = progress.measuredVRAMGB {
                observedVRAM.withLock { $0.append(vram) }
            }
        }
        #expect(observedVRAM.withLock { $0 } == [40.0])
        let script = unwrapSwapdScriptIfLauncher(String(decoding: try AtomicFileStore.readData(at: capturedScriptFile), as: UTF8.self))
        let decodedProbeScript = dir.appendingPathComponent("decoded-probe-script.py")
        try AtomicFileStore.writeAtomically(Data(script.utf8), to: decodedProbeScript, permissions: 0o600)
        #expect(script.contains("MAX_RUN_SECONDS = 86400"), "maxRunMinutesOverride must override persisted 120m and clamp at 1440m (86400s)")
        #expect(script.contains("_probe_remote_vram_and_tune()"))
        #expect(script.contains("HIMALAYA_VRAM_MIB:"))

        // 4. Execute extracted _probe_remote_vram_and_tune() in Python across 16GB / 24GB / 40GB to verify unified single-source budget formula
        let probeEval = await AsyncProcessRunner.run(
            executable: py,
            arguments: [
                "-c",
                """
                import ast, io, subprocess, sys
                src = open(sys.argv[1], "r", encoding="utf-8").read()
                tree = ast.parse(src)
                compile(tree, "<remote>", "exec")
                ns = {"subprocess": subprocess, "sys": sys, "time": __import__("time"), "threading": __import__("threading"), "_EMIT_LOCK": __import__("threading").Lock(), "CONTEXT_WINDOW": 65536, "VRAM_BUDGET_GB": 30.3, "SYSTEM_OVERHEAD_GB": 1.2, "WEIGHTS_OVERHEAD_RATIO": 0.03, "AUTO_HEADROOM_RATIO": 0.96, "_MEASURED_VRAM_GB": None, "_GPU_COMPUTE_CAP": None, "_VM_BOOT_AT_EPOCH": None, "_BILLING_STARTED_AT_EPOCH": None, "_read_vm_boot_epoch": lambda ts: ts, "_ensure_billing_started_at_epoch": lambda ts: ts, "_query_gpu_compute_capability": lambda: 8.0}
                for node in tree.body:
                    if isinstance(node, ast.FunctionDef) and node.name == "_probe_remote_vram_and_tune":
                        mod = ast.Module(body=[node], type_ignores=[])
                        exec(compile(mod, "<fn>", "exec"), ns, ns)
                        break
                results = []
                for mib in ("15360", "24576", "40960"):
                    subprocess.check_output = lambda *a, _m=mib, **kw: _m + "\\n"
                    buf = io.StringIO()
                    old_out = sys.stdout
                    sys.stdout = buf
                    try:
                        ns["_probe_remote_vram_and_tune"]()
                    finally:
                        sys.stdout = old_out
                    results.append((buf.getvalue().strip(), ns["CONTEXT_WINDOW"], round(ns["VRAM_BUDGET_GB"], 1)))
                assert results == [
                    ("HIMALAYA_VRAM_MIB:15360", 16384, 11.4),
                    ("HIMALAYA_VRAM_MIB:24576", 32768, 18.3),
                    ("HIMALAYA_VRAM_MIB:40960", 65536, 30.3),
                ], f"Unexpected tune results: {results}"
                """,
                decodedProbeScript.path
            ],
            environment: nil,
            timeout: .seconds(5)
        )
        #expect(probeEval.exitCode == 0, "Remote VRAM probe evaluation failed: \(probeEval.stderr)")
    }

    // MARK: - 28. Dual-Channel SSH Tunnel 4KB Diagnostics + Session-Lifetime Cloudflare Contract

    @Test("28. openLocalTunnel timeout/exit 4KB diagnostics, structured startup logs, proxy refusal classification, and session-lifetime Cloudflare mode")
    func tunnelDiagnosticsAndSessionLifetimeCloudflareContract() async throws {
        #expect(ColabCLIRunner.defaultTunnelStartupGracePeriod == .seconds(25))

        let dir = try makeTempDir("dual-channel-diagnostics")
        defer { try? FileManager.default.removeItem(at: dir) }

        let py = try python3URL()
        let fakeHome = dir.appendingPathComponent("home", isDirectory: true)
        let appSupportRoot = dir.appendingPathComponent("app-support", isDirectory: true)
        let siteDir = dir.appendingPathComponent("site", isDirectory: true)
        let keyringFile = dir.appendingPathComponent("keyring.json")
        let sshModeFile = dir.appendingPathComponent("ssh-mode.txt")
        let cfModeFile = dir.appendingPathComponent("cf-mode.txt")
        let capturedCFScript = dir.appendingPathComponent("cf-captured.py")
        let syntheticUserHome = "/" + "Users" + "/secretuser"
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

        let padA = String(repeating: "A", count: 160)
        let padB = String(repeating: "B", count: 160)
        let padC = String(repeating: "C", count: 180)
        let padD = String(repeating: "D", count: 180)
        let padE = String(repeating: "E", count: 260)
        let padF = String(repeating: "F", count: 240)
        let fakeSSH = dir.appendingPathComponent("fake-ssh-diag")
        try writeExecutable(
            """
            #!/bin/sh
            trap 'exit 0' TERM
            mode=$(cat "\(sshModeFile.path)")
            if [ "$mode" = "timeout_rich" ]; then
                printf '\\033[31mdebug1: Executing proxy command: exec /usr/bin/python3 /tmp/proxy_guard.py ssh --proxy-mode -s sess-diag\\033[0m\\n' >&2
                printf 'debug1: ws_proxy.py resolved RuntimeProxyInfo proxy_url=https://colab.example/tun/m/ws-proxy\\n' >&2
                printf 'debug1: Identity file \(syntheticUserHome)/.ssh/id_ed25519 type 3 (peer 198.51.100.77 -> 127.0.0.1:8000)\\n' >&2
                printf 'debug1: auth header Authorization: Bearer ya29.OAuthSecretToken999999999 and HF_TOKEN=hf_SecretToken1234567890\\n' >&2
                printf 'debug1: padding line \(padA)\\n' >&2
                printf 'debug1: padding line \(padB)\\n' >&2
                printf 'ssh_exchange_identification: waiting for remote colab sshd handshake banner on loopback\\n' >&2
                sleep 30
                exit 0
            fi
            if [ "$mode" = "timeout_direct_conn_refused" ]; then
                printf 'debug1: remote sshd port forward probe: Connection refused on remote target\\n' >&2
                printf 'debug1: padding line \(padE)\\n' >&2
                sleep 30
                exit 0
            fi
            if [ "$mode" = "timeout_proxy_refused" ]; then
                printf 'urllib3.exceptions.ProxyError: Unable to connect to proxy 127.0.0.1:7890: Connection refused\\n' >&2
                sleep 30
                exit 0
            fi
            if [ "$mode" = "exit_255_rich" ]; then
                printf '\\033[1;33mOpenSSH_9.8p1 debug trace from \(syntheticUserHome)/.ssh/config\\033[0m\\n' >&2
                printf 'Connecting via upstream 203.0.113.88 with --token eyJhIjoiU2VjcmV0VG9rZW5QYXlsb2FkMTIzNDU2In0=\\n' >&2
                printf 'detail padding \(padC)\\n' >&2
                printf 'detail padding \(padD)\\n' >&2
                printf 'Permission denied (publickey). Root cause: remote sshd rejected host key.\\n' >&2
                exit 255
            fi
            if [ "$mode" = "exit_255_false_404_trap" ]; then
                printf 'debug1: Executing proxy command: proxy_guard.py ssh --proxy-mode -s my-session-4048\\n' >&2
                printf 'debug1: Local forwarding on 127.0.0.1:18404 (keysize RSA 4048, pid 40412)\\n' >&2
                printf 'Warning: Identity file \(syntheticUserHome)/.ssh/id_ed25519 not found\\n' >&2
                printf 'detail padding \(padF)\\n' >&2
                printf 'Permission denied (publickey). Too many authentication failures.\\n' >&2
                exit 255
            fi
            if [ "$mode" = "exit_real_404" ]; then
                printf "Error: Session 'sess-diag' not found (HTTP 404)\\n" >&2
                exit 255
            fi
            exit 1
            """,
            at: fakeSSH
        )

        let fakeColab = dir.appendingPathComponent("colab")
        try writeExecutable(
            """
            #!\(py.path)
            import ast, os, sys, tempfile
            args = sys.argv[1:]
            if "exec" in args:
                script = sys.stdin.read()
                tree = ast.parse(script)
                compile(tree, "<cf-remote>", "exec")
                with open("\(capturedCFScript.path)", "w", encoding="utf-8") as fh:
                    fh.write(script)
                mode = open("\(cfModeFile.path)", "r", encoding="utf-8").read().strip()
                if mode == "ok_quick":
                    print("HIMALAYA_CF_URL:https://steady-peak-88.trycloudflare.com")
                    sys.exit(0)
                if mode == "fail_cloudflared":
                    # Execute the real `_emit_cloudflared_failure` helper from the generated remote script
                    # against a realistic `/tmp/himalaya-cloudflared.log` containing secrets & >300 chars.
                    fn_node = next(n for n in tree.body if isinstance(n, ast.FunctionDef) and n.name == "_emit_cloudflared_failure")
                    with tempfile.NamedTemporaryFile("w", delete=False, encoding="utf-8") as lf:
                        fake_log_path = lf.name
                        lf.write(
                            "2026-12-09T01:00:00Z ERR Failed to initialize quick/named tunnel from \(syntheticUserHome)/cf\\n"
                            "2026-12-09T01:00:01Z ERR edge dial 198.51.100.55 failed CF_TUNNEL_TOKEN=eyJhIjoiU3VwZXJTZWNyZXRDRlRva2VuOTk5OSJ9\\n"
                            "2026-12-09T01:00:02Z ERR cmd arg --token eyJhIjoiU3VwZXJTZWNyZXRDRlRva2VuOTk5OSJ9 TUNNEL_TOKEN=raw_secret_cf_999\\n"
                            + ("2026-12-09T01:00:03Z WRN retry detail " + ("X" * 140) + "\\n") * 2
                            + "2026-12-09T01:00:04Z ERR cloudflared failed: unable to establish QUIC edge connection\\n"
                        )
                    try:
                        ns = {"os": os, "sys": sys, "LOG_FILE": fake_log_path}
                        exec(compile(ast.Module(body=[fn_node], type_ignores=[]), "<cf-err>", "exec"), ns, ns)
                        ns["_emit_cloudflared_failure"]("cloudflared exited with code 1")
                    finally:
                        try:
                            os.remove(fake_log_path)
                        except OSError:
                            pass
                    sys.exit(1)
            sys.exit(2)
            """,
            at: fakeColab
        )
        try installFakeColabCLIBridge(in: siteDir, delegatingTo: fakeColab)

        let paths = AppSupportPaths(rootURL: appSupportRoot)
        try paths.ensureBaseDirectories()
        let regJSON = #"{"schemaVersion":1,"accounts":[{"id":"acct-A","email":"alpha@example.com","isActive":true,"isExpired":false}]}"#
        try AtomicFileStore.writeAtomically(
            Data(regJSON.utf8),
            to: paths.computeAccountsDirectoryURL.appendingPathComponent("accounts.json"),
            permissions: 0o600
        )

        let secretStore = ComputeSecretStore(paths: paths)
        let logCenter = AppLogCenter(capacity: 500)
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
        let proxyConfig = ProxyConfig(
            routingMode: .externalProxy,
            portMode: .mixed,
            host: "203.0.113.45",
            mixedPort: 7890
        )
        let coordinator = ColabSlotCoordinator(
            paths: paths,
            proxyConfigProvider: { proxyConfig },
            toolchainProvider: { snapshot },
            baseEnvironmentProvider: { baseEnv },
            homeDirectoryURL: fakeHome,
            logCenter: logCenter
        )
        let runner = ColabCLIRunner(
            paths: paths,
            slotCoordinator: coordinator,
            secretStore: secretStore,
            proxyConfigProvider: { proxyConfig },
            toolchainProvider: { snapshot },
            baseEnvironmentProvider: { baseEnv },
            homeDirectoryURL: fakeHome,
            sshExecutableURL: fakeSSH,
            tunnelStartupGracePeriod: .milliseconds(600),
            logCenter: logCenter
        )

        // 1. Timeout with rich multi-line stderr (>240 chars) + benign ProxyCommand mentions -> .tunnelStartupTimedOut (NOT .proxyOffline!)
        let port1 = try reserveFreeLoopbackPort()
        try Data("timeout_rich".utf8).write(to: sshModeFile)
        do {
            _ = try await runner.openLocalTunnel(
                accountID: "acct-A",
                sessionName: "sess-diag",
                endpoint: "m-s-diag-timeout",
                localPort: port1,
                remotePort: 8000
            )
            Issue.record("Expected .tunnelStartupTimedOut on non-proxy startup timeout")
        } catch let err as ComputeBackendError {
            guard case .tunnelStartupTimedOut(let seconds, let detail) = err else {
                Issue.record("Expected .tunnelStartupTimedOut, got \(err)")
                return
            }
            #expect(seconds == 1)
            let text = try #require(detail)
            #expect(text.count > 240, "Expected >240 chars diagnostic tail preserved, got \(text.count)")
            #expect(text.count <= ComputeDiagnosticBundleFormatter.maxDetailCharacters)
            #expect(text.contains("\n"), "Multi-line stderr formatting must be preserved")
            #expect(text.contains("waiting for remote colab sshd handshake banner"))
            #expect(text.contains("127.0.0.1:8000"), "Loopback address must remain readable for diagnostics")
            #expect(!text.contains("\u{001B}"), "ANSI escapes must be stripped")
            #expect(!text.contains("ya29.OAuthSecretToken999999999"))
            #expect(!text.contains("hf_SecretToken1234567890"))
            #expect(!text.contains(syntheticUserHome))
            #expect(!text.contains("198.51.100.77"))
            #expect(text.contains("[REDACTED_IP]"))
        }

        // Verify structured startup diagnostics logged to ComputeTunnel with sanitized proxy host
        let tunnelLogs = logCenter.snapshot().entries.filter { $0.source == "ComputeTunnel" }
        #expect(tunnelLogs.contains {
            $0.message.contains("routing=externalProxy")
                && $0.message.contains("proxy=[REDACTED_IP]:7890")
                && $0.message.contains("127.0.0.1:\(port1) -> remote:8000")
                && $0.message.contains("endpoint=m-s-diag-timeout")
                && $0.message.contains("grace=0.60s")
        })
        let combinedTunnelLogs = tunnelLogs.map(\.message).joined(separator: "\n")
        #expect(!combinedTunnelLogs.contains("203.0.113.45"))
        #expect(!combinedTunnelLogs.contains("ya29.OAuthSecretToken999999999"))
        #expect(!combinedTunnelLogs.contains("hf_SecretToken1234567890"))
        #expect(!combinedTunnelLogs.contains(syntheticUserHome))

        // 2. Timeout with genuine local proxy refusal -> .proxyOffline
        let port2 = try reserveFreeLoopbackPort()
        try Data("timeout_proxy_refused".utf8).write(to: sshModeFile)
        do {
            _ = try await runner.openLocalTunnel(
                accountID: "acct-A",
                sessionName: "sess-diag",
                endpoint: "m-s-diag-proxy",
                localPort: port2,
                remotePort: 8000
            )
            Issue.record("Expected .proxyOffline on genuine local proxy refusal")
        } catch let err as ComputeBackendError {
            #expect(err == .proxyOffline)
        }

        // 2b. Direct-mode timeout containing "Connection refused" must throw .tunnelStartupTimedOut (NEVER .proxyOffline!)
        let directRunner = ColabCLIRunner(
            paths: paths,
            slotCoordinator: coordinator,
            secretStore: secretStore,
            proxyConfigProvider: { ProxyConfig(routingMode: .direct) },
            toolchainProvider: { snapshot },
            baseEnvironmentProvider: { baseEnv },
            homeDirectoryURL: fakeHome,
            sshExecutableURL: fakeSSH,
            tunnelStartupGracePeriod: .milliseconds(500),
            logCenter: logCenter
        )
        let port2b = try reserveFreeLoopbackPort()
        try Data("timeout_direct_conn_refused".utf8).write(to: sshModeFile)
        do {
            _ = try await directRunner.openLocalTunnel(
                accountID: "acct-A",
                sessionName: "sess-diag",
                endpoint: "m-s-diag-direct-refused",
                localPort: port2b,
                remotePort: 8000
            )
            Issue.record("Expected .tunnelStartupTimedOut in .direct mode even when stderr contains Connection refused")
        } catch let err as ComputeBackendError {
            guard case .tunnelStartupTimedOut(let seconds, let detail) = err else {
                Issue.record("Expected .tunnelStartupTimedOut in .direct mode, got \(err)")
                return
            }
            #expect(seconds == 1)
            let text = try #require(detail)
            #expect(text.count > 240)
            #expect(text.contains("Connection refused on remote target"))
        }

        // 3. Non-zero SSH exit (code 255) -> .sshTunnelFailed(exitCode: 255, detail:) with >240 chars & redaction
        let port3 = try reserveFreeLoopbackPort()
        try Data("exit_255_rich".utf8).write(to: sshModeFile)
        do {
            _ = try await runner.openLocalTunnel(
                accountID: "acct-A",
                sessionName: "sess-diag",
                endpoint: "m-s-diag-exit255",
                localPort: port3,
                remotePort: 8000
            )
            Issue.record("Expected .sshTunnelFailed on exit 255")
        } catch let err as ComputeBackendError {
            guard case .sshTunnelFailed(let exitCode, let detail) = err else {
                Issue.record("Expected .sshTunnelFailed(exitCode: 255, ...), got \(err)")
                return
            }
            #expect(exitCode == 255)
            let text = try #require(detail)
            #expect(text.count > 240)
            #expect(text.count <= ComputeDiagnosticBundleFormatter.maxDetailCharacters)
            #expect(text.contains("Permission denied (publickey)"))
            #expect(!text.contains("\u{001B}"))
            #expect(!text.contains(syntheticUserHome))
            #expect(!text.contains("203.0.113.88"))
            #expect(!text.contains("eyJhIjoiU2VjcmV0VG9rZW5QYXlsb2FkMTIzNDU2In0="))
        }

        // 3b. SSH exit 255 with "Identity file ... not found", port 18404, RSA 4048, and "Too many authentication failures"
        // MUST map to .sshTunnelFailed(exitCode: 255, detail:) — NEVER .sessionLost404 or .sshConcurrencyLimit429!
        let port3b = try reserveFreeLoopbackPort()
        try Data("exit_255_false_404_trap".utf8).write(to: sshModeFile)
        do {
            _ = try await runner.openLocalTunnel(
                accountID: "acct-A",
                sessionName: "sess-diag",
                endpoint: "m-s-diag-false404",
                localPort: port3b,
                remotePort: 8000
            )
            Issue.record("Expected .sshTunnelFailed on local identity-not-found / port-18404 exit 255")
        } catch let err as ComputeBackendError {
            guard case .sshTunnelFailed(let exitCode, let detail) = err else {
                Issue.record("Expected .sshTunnelFailed (NEVER .sessionLost404/.sshConcurrencyLimit429), got \(err)")
                return
            }
            #expect(exitCode == 255)
            let text = try #require(detail)
            #expect(text.count > 240)
            #expect(text.contains("127.0.0.1:18404"))
            #expect(!text.contains(syntheticUserHome))
        }

        // 3c. Genuine remote HTTP 404 / session not found STILL maps to .sessionLost404
        let port3c = try reserveFreeLoopbackPort()
        try Data("exit_real_404".utf8).write(to: sshModeFile)
        do {
            _ = try await runner.openLocalTunnel(
                accountID: "acct-A",
                sessionName: "sess-diag",
                endpoint: "m-s-diag-real404",
                localPort: port3c,
                remotePort: 8000
            )
            Issue.record("Expected .sessionLost404 on genuine HTTP 404")
        } catch let err as ComputeBackendError {
            #expect(err == .sessionLost404)
        }

        // 4. Cloudflare session-lifetime mode (exposureMinutes: 0) works independently with NO local SSH tunnel open
        try Data("ok_quick".utf8).write(to: cfModeFile)
        let sessionLifetimeHandle = try await runner.openCloudflareExposure(
            accountID: "acct-A",
            sessionName: "sess-diag",
            remotePort: 8000,
            exposureMinutes: 0
        )
        #expect(sessionLifetimeHandle.publicURL.absoluteString == "https://steady-peak-88.trycloudflare.com")
        #expect(sessionLifetimeHandle.expiresAt == nil)
        #expect(sessionLifetimeHandle.isSessionLifetime == true)
        let lifetimeScript = String(decoding: try AtomicFileStore.readData(at: capturedCFScript), as: UTF8.self)
        #expect(!lifetimeScript.contains("EXPOSURE_SECONDS"))
        #expect(!lifetimeScript.contains("timer_code"))

        // 4b. Timed Cloudflare mode (exposureMinutes: 30) still spawns expiry timer and returns non-nil expiresAt
        let timedHandle = try await runner.openCloudflareExposure(
            accountID: "acct-A",
            sessionName: "sess-diag",
            remotePort: 8000,
            exposureMinutes: 30
        )
        #expect(timedHandle.expiresAt != nil)
        #expect(timedHandle.isSessionLifetime == false)
        let timedScript = String(decoding: try AtomicFileStore.readData(at: capturedCFScript), as: UTF8.self)
        #expect(timedScript.contains("EXPOSURE_SECONDS = 1800"))
        #expect(timedScript.contains("timer_code"))

        // 4c. Positive upper clamp (exposureMinutes: 2000 -> 1440m = 86400s) and negative -> session lifetime (0)
        let clampedMaxHandle = try await runner.openCloudflareExposure(
            accountID: "acct-A",
            sessionName: "sess-diag",
            remotePort: 8000,
            exposureMinutes: 2_000
        )
        #expect(clampedMaxHandle.expiresAt != nil)
        let clampedMaxScript = String(decoding: try AtomicFileStore.readData(at: capturedCFScript), as: UTF8.self)
        #expect(clampedMaxScript.contains("EXPOSURE_SECONDS = 86400"))

        // 5. Cloudflare failure throws .cloudflareTunnelFailed(detail:) with sanitized log tail & ZERO token leakage
        let cfSecret = "eyJhIjoiU3VwZXJTZWNyZXRDRlRva2VuOTk5OSJ9"
        try Data("fail_cloudflared".utf8).write(to: cfModeFile)
        do {
            _ = try await runner.openCloudflareExposure(
                accountID: "acct-A",
                sessionName: "sess-diag",
                remotePort: 8000,
                exposureMinutes: 0
            )
            Issue.record("Expected .cloudflareTunnelFailed on cloudflared failure")
        } catch let err as ComputeBackendError {
            guard case .cloudflareTunnelFailed(let detail) = err else {
                Issue.record("Expected .cloudflareTunnelFailed, got \(err)")
                return
            }
            let text = try #require(detail)
            #expect(text.count > 240)
            #expect(text.count <= ComputeDiagnosticBundleFormatter.maxDetailCharacters)
            #expect(text.contains("unable to establish QUIC edge connection"))
            #expect(!text.contains(cfSecret))
            #expect(!text.contains(Data(cfSecret.utf8).base64EncodedString()))
            #expect(!text.contains("raw_secret_cf_999"))
            #expect(!text.contains(syntheticUserHome))
            #expect(!text.contains("198.51.100.55"))
        }

        let allLogsAfterCF = logCenter.snapshot().entries.map(\.message).joined(separator: "\n")
        #expect(!allLogsAfterCF.contains(cfSecret))
        #expect(!allLogsAfterCF.contains("raw_secret_cf_999"))
        #expect(!allLogsAfterCF.contains(syntheticUserHome))
    }

    // MARK: - 29. In-Place Model Hot-Swap: Watchdog Preservation, Download Heartbeat, Tiered Disk Reclamation & oldServerStopped

    @Test("29. In-place model hot-swap compiles cleanly, preserves watchdog deadline & ready marker without touching cloudflared, refreshes heartbeat during download, performs tiered disk reclamation, and surfaces monotonic oldServerStopped")
    func inPlaceModelHotSwapInfraContracts() async throws {
        let dir = try makeTempDir("model-hot-swap")
        defer { try? FileManager.default.removeItem(at: dir) }

        let py = try python3URL()

        // 1. Verify generated hot-swap scripts (.llm & .comfyui, preserveWatchdogDeadline true/false) pass real `python3 -m py_compile`
        //    and NEVER reference cloudflared or sshd.
        var llmConfig = ComputeDraftConfig.defaultConfig(for: .llm)
        llmConfig.accelerator = .a100
        llmConfig.require80GB = true
        llmConfig.modelID = "qwen2.5-32b-instruct"
        llmConfig.quantization = .q4_K_M
        llmConfig.mountDrive = false
        llmConfig.localPort = 8000
        llmConfig.idleShutdownMinutes = 30

        var comfyConfig = ComputeDraftConfig.defaultConfig(for: .comfyui)
        comfyConfig.accelerator = .l4
        comfyConfig.modelID = "flux-schnell"
        comfyConfig.mountDrive = true
        comfyConfig.localPort = 8188
        comfyConfig.idleShutdownMinutes = 30

        let llmSwapScript = ColabCLIRunner.buildRemoteWorkloadScript(
            prelude: "_himalaya_env = {}",
            config: llmConfig,
            maxRunMinutes: 120,
            measuredVRAMGB: 80.0,
            preserveWatchdogDeadline: true
        )
        let comfySwapScript = ColabCLIRunner.buildRemoteWorkloadScript(
            prelude: "_himalaya_env = {}",
            config: comfyConfig,
            maxRunMinutes: 120,
            measuredVRAMGB: 24.0,
            preserveWatchdogDeadline: true
        )
        let llmColdScript = ColabCLIRunner.buildRemoteWorkloadScript(
            prelude: "_himalaya_env = {}",
            config: llmConfig,
            maxRunMinutes: 120,
            measuredVRAMGB: 80.0,
            preserveWatchdogDeadline: false
        )

        #expect(llmSwapScript.contains("PRESERVE_WATCHDOG_DEADLINE = True"))
        #expect(comfySwapScript.contains("PRESERVE_WATCHDOG_DEADLINE = True"))
        #expect(llmColdScript.contains("PRESERVE_WATCHDOG_DEADLINE = False"))
        for script in [llmSwapScript, comfySwapScript, llmColdScript] {
            #expect(!script.contains("himalaya-cloudflared"))
            #expect(!script.contains("cloudflared"))
            #expect(!script.contains("sshd"))
            #expect(script.contains("_reclaim_disk_space_if_needed"))
            #expect(script.contains("DISK_SAFETY_MARGIN_BYTES = 4 * 1024 * 1024 * 1024"))
        }

        let llmSwapFile = dir.appendingPathComponent("llm_swap.py")
        let comfySwapFile = dir.appendingPathComponent("comfy_swap.py")
        let llmColdFile = dir.appendingPathComponent("llm_cold.py")
        try AtomicFileStore.writeAtomically(Data(llmSwapScript.utf8), to: llmSwapFile, permissions: 0o600)
        try AtomicFileStore.writeAtomically(Data(comfySwapScript.utf8), to: comfySwapFile, permissions: 0o600)
        try AtomicFileStore.writeAtomically(Data(llmColdScript.utf8), to: llmColdFile, permissions: 0o600)

        let compileCheck = await AsyncProcessRunner.run(
            executable: py,
            arguments: ["-m", "py_compile", llmSwapFile.path, comfySwapFile.path, llmColdFile.path],
            timeout: .seconds(15)
        )
        #expect(compileCheck.exitCode == 0, "py_compile failed: \(compileCheck.stderr)")

        // 2. Direct parser contract for `old_server_stopped`
        let parsedNotStopped = try #require(
            ColabCLIRunner.parseWorkloadProgress(
                from: #"HIMALAYA_WORKLOAD_PROGRESS:{"stage":"pullingModel","fraction":0.35,"downloaded_gb":4.5,"total_gb":19.0}"#
            )
        )
        #expect(parsedNotStopped.stage == .pullingModel)
        #expect(parsedNotStopped.oldServerStopped == false)

        let parsedStopped = try #require(
            ColabCLIRunner.parseWorkloadProgress(
                from: #"HIMALAYA_WORKLOAD_PROGRESS:{"stage":"pullingModel","fraction":0.24,"old_server_stopped":true}"#
            )
        )
        #expect(parsedStopped.stage == .pullingModel)
        #expect(parsedStopped.fractionCompleted == 0.24)
        #expect(parsedStopped.oldServerStopped == true)

        let parsedExplicitFalse = try #require(
            ColabCLIRunner.parseWorkloadProgress(
                from: #"HIMALAYA_WORKLOAD_PROGRESS:{"stage":"installingWatchdog","fraction":0.2,"old_server_stopped":false}"#
            )
        )
        #expect(parsedExplicitFalse.oldServerStopped == false)

        // 3. Real Python sandbox exercising extracted hot-swap functions in isolated temp directory:
        //    - Watchdog preservation (alive watchdog kept running + dead watchdog restarted with preserved deadline + cold start resets)
        //    - Tiered disk reclamation (sufficient space -> keep all; Tier 1 -> delete oldest inactive skipping active/symlink/target .part;
        //      Tier 2 -> emit old_server_stopped=true, remove ready marker, stop real server PID, delete active file, preserve symlink)
        //    - ComfyUI download loop periodic heartbeat refresh + tiered disk reclamation
        let sandboxDir = dir.appendingPathComponent("sandbox", isDirectory: true)
        try FileManager.default.createDirectory(at: sandboxDir, withIntermediateDirectories: true)

        let pySandbox = await AsyncProcessRunner.run(
            executable: py,
            arguments: [
                "-c",
                """
                import ast, http.server, io, json, os, re, shutil, signal, socketserver, subprocess, sys, textwrap, threading, time, urllib, urllib.error, urllib.parse, urllib.request

                llm_swap_path, comfy_swap_path, llm_cold_path, work_dir = sys.argv[1:5]

                def load_ns(script_path, tmp_root, preserve_flag=None):
                    tree = ast.parse(open(script_path, "r", encoding="utf-8").read())
                    buf = io.StringIO()
                    class _FakeStdout:
                        def write(self, s):
                            buf.write(s)
                        def flush(self):
                            pass
                    fake_sys = type("FakeSys", (), {
                        "stdout": _FakeStdout(),
                        "stderr": sys.stderr,
                        "executable": sys.executable,
                        "exit": sys.exit,
                    })()
                    ns = {
                        "concurrent": __import__("concurrent.futures"),
                        "json": json,
                        "os": os,
                        "re": re,
                        "shutil": shutil,
                        "signal": signal,
                        "socket": __import__("socket"),
                        "subprocess": subprocess,
                        "sys": fake_sys,
                        "textwrap": textwrap,
                        "threading": threading,
                        "time": time,
                        "urllib": urllib,
                        "PROC_ROOT": "/proc",
                        "STOP_WAIT_TIMEOUT_S": 5.0,
                        "GPU_MEM_RELEASED_MIB": 1500.0,
                        "_LAST_STAGE": "installingWatchdog",
                        "_LAST_FRACTION": 0.0,
                        "_LAST_DL_GB": None,
                        "_LAST_TOTAL_GB": None,
                        "_MY_EPOCH": 0,
                        "_SWAP_MANAGED_MODE": False,
                        "WATCHDOG_PID_FILE": os.path.join(tmp_root, "himalaya-watchdog.pid"),
                        "WATCHDOG_CFG_FILE": os.path.join(tmp_root, "himalaya-watchdog.json"),
                        "WATCHDOG_DEADLINE_FILE": os.path.join(tmp_root, "himalaya-watchdog.deadline"),
                        "WATCHDOG_SCRIPT_FILE": os.path.join(tmp_root, "himalaya-watchdog.py"),
                        "WATCHDOG_LOG_FILE": os.path.join(tmp_root, "himalaya-watchdog.log"),
                        "HEARTBEAT_FILE": os.path.join(tmp_root, "himalaya-heartbeat"),
                        "WORKLOAD_READY_FILE": os.path.join(tmp_root, "himalaya-workload.ready"),
                        "WORKLOAD_PID_FILE": os.path.join(tmp_root, "himalaya-workload.pid"),
                        "WORKLOAD_LOG_FILE": os.path.join(tmp_root, "himalaya-workload.log"),
                        "IDLE_TIMEOUT_S": 1800,
                        "MAX_RUN_SECONDS": 7200,
                        "PRESERVE_WATCHDOG_DEADLINE": True if preserve_flag is None else preserve_flag,
                        "DISK_SAFETY_MARGIN_BYTES": 4 * 1024 * 1024 * 1024,
                        "DOWNLOAD_PROGRESS_POLL_S": 0.04,
                        "DOWNLOAD_HEARTBEAT_INTERVAL_S": 0.08,
                        "_EMIT_LOCK": threading.Lock(),
                        "_OLD_SERVER_STOPPED": False,
                    }
                    wanted = {
                        "_emit",
                        "_touch_heartbeat",
                        "_remove_workload_ready_file",
                        "_read_pid_file",
                        "_is_pid_alive",
                        "_is_pgroup_alive",
                        "_read_proc_starttime",
                        "_read_proc_pgid",
                        "_query_gpu_memory_used_mib",
                        "_can_bind_loopback_port",
                        "_stop_process_group_verified",
                        "_read_existing_watchdog_deadline",
                        "_stop_pid_file",
                        "_open_file_paths_for_pid",
                        "_reclaim_disk_space_if_needed",
                        "_discover_runtime_addr",
                        "_install_watchdog",
                        "_parse_content_range_total",
                        "_parse_content_range_start",
                        "_download_file_resumable",
                        "_pick_comfyui_checkpoint",
                        "_ensure_comfyui_model",
                    }
                    for node in tree.body:
                        if isinstance(node, ast.ClassDef) and node.name in ("_SwapPreemptedError", "_SwapCancelledError", "_WorkloadFailureError"):
                            exec(compile(ast.Module(body=[node], type_ignores=[]), f"<{node.name}>", "exec"), ns)
                        if isinstance(node, ast.FunctionDef) and node.name in wanted:
                            exec(compile(ast.Module(body=[node], type_ignores=[]), f"<{node.name}>", "exec"), ns)
                    return ns, buf

                def parse_emitted(buf):
                    out = []
                    for line in buf.getvalue().splitlines():
                        if line.startswith("HIMALAYA_WORKLOAD_PROGRESS:"):
                            out.append(json.loads(line.split("HIMALAYA_WORKLOAD_PROGRESS:", 1)[1]))
                    return out

                def spawn_sleeper():
                    p = subprocess.Popen([
                        sys.executable,
                        "-c",
                        "import signal, time; signal.pthread_sigmask(signal.SIG_UNBLOCK, {signal.SIGTERM}); time.sleep(30)",
                    ])
                    return p

                # --- Test A: PRESERVE_WATCHDOG_DEADLINE=True with alive watchdog ---
                wd_alive_dir = os.path.join(work_dir, "wd_alive")
                os.makedirs(wd_alive_dir, exist_ok=True)
                ns_a, buf_a = load_ns(llm_swap_path, wd_alive_dir, preserve_flag=True)
                wd_proc = spawn_sleeper()
                try:
                    with open(ns_a["WATCHDOG_PID_FILE"], "w", encoding="utf-8") as fh:
                        fh.write(f"{wd_proc.pid}\\n")
                    original_deadline = "1900000123.45"
                    with open(ns_a["WATCHDOG_DEADLINE_FILE"], "w", encoding="utf-8") as fh:
                        fh.write(original_deadline + "\\n")
                    with open(ns_a["WORKLOAD_READY_FILE"], "w", encoding="utf-8") as fh:
                        fh.write("ready\\n")
                    with open(ns_a["HEARTBEAT_FILE"], "w", encoding="utf-8") as fh:
                        fh.write("1000.00\\n")

                    ns_a["_install_watchdog"]()
                    assert wd_proc.poll() is None, "alive watchdog must NOT be killed during hot-swap"
                    assert open(ns_a["WATCHDOG_DEADLINE_FILE"], "r", encoding="utf-8").read().strip() == original_deadline
                    assert os.path.isfile(ns_a["WORKLOAD_READY_FILE"]), "WORKLOAD_READY_FILE must stay intact while old server serves"
                    hb_val = float(open(ns_a["HEARTBEAT_FILE"], "r", encoding="utf-8").read().strip())
                    assert hb_val > 1_700_000_000.0, f"expected refreshed heartbeat, got {hb_val}"
                    events_a = parse_emitted(buf_a)
                    assert len(events_a) == 2 and all(not e.get("old_server_stopped", False) for e in events_a)
                finally:
                    wd_proc.kill()
                    wd_proc.wait(timeout=5)

                # --- Test B: PRESERVE_WATCHDOG_DEADLINE=True with dead watchdog -> restarts with preserved deadline & keeps ready marker ---
                wd_dead_dir = os.path.join(work_dir, "wd_dead")
                os.makedirs(wd_dead_dir, exist_ok=True)
                ns_b, buf_b = load_ns(llm_swap_path, wd_dead_dir, preserve_flag=True)
                short_proc = subprocess.Popen(["/usr/bin/true"])
                short_proc.wait(timeout=5)
                preserved_dl = 1900000555.0
                with open(ns_b["WATCHDOG_PID_FILE"], "w", encoding="utf-8") as fh:
                    fh.write(f"{short_proc.pid}\\n")
                with open(ns_b["WATCHDOG_DEADLINE_FILE"], "w", encoding="utf-8") as fh:
                    fh.write(f"{preserved_dl:.2f}\\n")
                with open(ns_b["WORKLOAD_READY_FILE"], "w", encoding="utf-8") as fh:
                    fh.write("ready\\n")
                spawned_wd_pid = None
                try:
                    ns_b["_install_watchdog"]()
                    spawned_wd_pid = int(open(ns_b["WATCHDOG_PID_FILE"], "r", encoding="utf-8").read().strip())
                    assert spawned_wd_pid != short_proc.pid and ns_b["_is_pid_alive"](spawned_wd_pid)
                    assert abs(float(open(ns_b["WATCHDOG_DEADLINE_FILE"], "r", encoding="utf-8").read().strip()) - preserved_dl) < 0.01
                    cfg_b = json.load(open(ns_b["WATCHDOG_CFG_FILE"], "r", encoding="utf-8"))
                    assert abs(float(cfg_b["deadline_epoch"]) - preserved_dl) < 0.01, f"deadline reset! cfg={cfg_b}"
                    assert os.path.isfile(ns_b["WORKLOAD_READY_FILE"]), "ready marker must remain intact during watchdog recovery in hot-swap"
                finally:
                    if spawned_wd_pid:
                        try:
                            os.kill(spawned_wd_pid, signal.SIGKILL)
                            os.waitpid(spawned_wd_pid, 0)
                        except OSError:
                            pass

                # --- Test C: PRESERVE_WATCHDOG_DEADLINE=False (cold start) removes ready marker & sets fresh deadline ---
                wd_cold_dir = os.path.join(work_dir, "wd_cold")
                os.makedirs(wd_cold_dir, exist_ok=True)
                ns_c, _ = load_ns(llm_cold_path, wd_cold_dir, preserve_flag=False)
                with open(ns_c["WATCHDOG_DEADLINE_FILE"], "w", encoding="utf-8") as fh:
                    fh.write("1000.00\\n")
                with open(ns_c["WORKLOAD_READY_FILE"], "w", encoding="utf-8") as fh:
                    fh.write("ready\\n")
                cold_wd_pid = None
                try:
                    ns_c["_install_watchdog"]()
                    cold_wd_pid = int(open(ns_c["WATCHDOG_PID_FILE"], "r", encoding="utf-8").read().strip())
                    assert not os.path.exists(ns_c["WORKLOAD_READY_FILE"]), "cold start must clear stale ready marker"
                    new_dl = float(open(ns_c["WATCHDOG_DEADLINE_FILE"], "r", encoding="utf-8").read().strip())
                    assert new_dl > time.time() + 3600.0, f"cold start must write fresh deadline, got {new_dl}"
                finally:
                    if cold_wd_pid:
                        try:
                            os.kill(cold_wd_pid, signal.SIGKILL)
                            os.waitpid(cold_wd_pid, 0)
                        except OSError:
                            pass

                # --- Test D: Tiered Disk Reclamation (Sufficient, Tier 1 inactive LRU, Tier 2 stop active server + emit old_server_stopped) ---
                disk_dir = os.path.join(work_dir, "disk_reclaim")
                models_dir = os.path.join(disk_dir, "models")
                drive_dir = os.path.join(disk_dir, "drive")
                os.makedirs(models_dir, exist_ok=True)
                os.makedirs(drive_dir, exist_ok=True)

                def write_sized(path, size, mtime):
                    with open(path, "wb") as fh:
                        fh.write(b"X" * size)
                    os.utime(path, (mtime, mtime))

                drive_real = os.path.join(drive_dir, "drive-model.gguf")
                write_sized(drive_real, 500, 100)
                drive_link = os.path.join(models_dir, "drive-link.gguf")
                os.symlink(drive_real, drive_link)

                target_part = os.path.join(models_dir, "target.gguf.part")
                active_gguf = os.path.join(models_dir, "active-serving.gguf")
                oldest_inactive = os.path.join(models_dir, "oldest-inactive.gguf")
                older_part = os.path.join(models_dir, "older-inactive.part")
                newer_inactive = os.path.join(models_dir, "newer-inactive.gguf")

                write_sized(target_part, 50, 150)
                write_sized(active_gguf, 400, 200)
                write_sized(oldest_inactive, 100, 300)
                write_sized(older_part, 100, 400)
                write_sized(newer_inactive, 100, 500)

                ns_d, buf_d = load_ns(llm_swap_path, disk_dir, preserve_flag=True)
                srv_proc = spawn_sleeper()
                srv_reaper = threading.Thread(target=srv_proc.wait, daemon=True)
                srv_reaper.start()
                try:
                    with open(ns_d["WORKLOAD_PID_FILE"], "w", encoding="utf-8") as fh:
                        fh.write(f"{srv_proc.pid}\\n")
                    with open(ns_d["WORKLOAD_READY_FILE"], "w", encoding="utf-8") as fh:
                        fh.write("ready\\n")

                    # Stub `_open_file_paths_for_pid` (macOS has no /proc/<pid>/fd) to report active_gguf as held by srv_proc
                    ns_d["_open_file_paths_for_pid"] = lambda pid: {os.path.abspath(active_gguf), os.path.realpath(active_gguf)} if pid == srv_proc.pid else set()

                    Usage = type("Usage", (), {})
                    def make_usage(free_bytes):
                        u = Usage()
                        u.total = 10_000
                        u.used = max(0, 10_000 - free_bytes)
                        u.free = free_bytes
                        return u

                    # D1. Space sufficient -> keep all caches, keep server alive, old_server_stopped stays False
                    orig_disk_usage = shutil.disk_usage
                    try:
                        ns_d["shutil"] = type("FakeShutil", (), {"disk_usage": staticmethod(lambda _p: make_usage(5_000))})()
                        ns_d["_reclaim_disk_space_if_needed"](
                            models_dir,
                            ["target.gguf"],
                            (".gguf", ".part"),
                            missing_bytes=500,
                            stage_fraction=0.24,
                            safety_margin_bytes=1_000,
                        )
                        assert os.path.isfile(oldest_inactive) and os.path.isfile(older_part) and os.path.isfile(newer_inactive)
                        assert os.path.isfile(active_gguf) and os.path.islink(drive_link) and os.path.isfile(drive_real)
                        assert srv_proc.poll() is None
                        assert ns_d["_OLD_SERVER_STOPPED"] is False

                        # D2. Space short by 150 bytes -> Tier 1 deletes oldest_inactive (100) + older_part (100),
                        #     keeps newer_inactive, active_gguf, target_part, drive_link, AND keeps srv_proc alive!
                        def tier1_free(_p):
                            freed = 0
                            for p, sz in [(oldest_inactive, 100), (older_part, 100), (newer_inactive, 100), (active_gguf, 400)]:
                                if not os.path.exists(p):
                                    freed += sz
                            return make_usage(1_350 + freed)  # needs 1_500 -> after 2 deletions = 1_550 >= 1_500

                        ns_d["shutil"] = type("FakeShutil", (), {"disk_usage": staticmethod(tier1_free)})()
                        ns_d["_reclaim_disk_space_if_needed"](
                            models_dir,
                            ["target.gguf"],
                            (".gguf", ".part"),
                            missing_bytes=500,
                            stage_fraction=0.24,
                            safety_margin_bytes=1_000,
                        )
                        assert not os.path.exists(oldest_inactive), "oldest inactive gguf must be deleted first"
                        assert not os.path.exists(older_part), "second oldest inactive .part must be deleted"
                        assert os.path.isfile(newer_inactive), "newer inactive cache must be preserved once space is sufficient"
                        assert os.path.isfile(active_gguf), "active serving model must be preserved in Tier 1"
                        assert os.path.isfile(target_part), "target .part must never be deleted"
                        assert os.path.islink(drive_link) and os.path.isfile(drive_real), "Drive symlink must be skipped"
                        assert srv_proc.poll() is None, "active server must remain running when Tier 1 suffices"
                        assert os.path.isfile(ns_d["WORKLOAD_READY_FILE"])
                        assert ns_d["_OLD_SERVER_STOPPED"] is False

                        # D3. Space STILL short even after deleting newer_inactive (100) -> Tier 2 stops srv_proc,
                        #     emits old_server_stopped=true at 0.24, removes ready marker, deletes active_gguf, preserves symlink & target_part!
                        def tier2_free(_p):
                            freed = 0
                            for p, sz in [(newer_inactive, 100), (active_gguf, 400)]:
                                if not os.path.exists(p):
                                    freed += sz
                            return make_usage(1_100 + freed)  # needs 1_500 -> Tier 1 yields 1_200 < 1_500; Tier 2 yields 1_600 >= 1_500

                        ns_d["shutil"] = type("FakeShutil", (), {"disk_usage": staticmethod(tier2_free)})()
                        ns_d["_reclaim_disk_space_if_needed"](
                            models_dir,
                            ["target.gguf"],
                            (".gguf", ".part"),
                            missing_bytes=500,
                            stage_fraction=0.24,
                            safety_margin_bytes=1_000,
                        )
                        assert not os.path.exists(newer_inactive)
                        assert not os.path.exists(active_gguf), "Tier 2 must delete active_gguf after stopping server"
                        assert os.path.isfile(target_part), "target .part must remain intact"
                        assert os.path.islink(drive_link) and os.path.isfile(drive_real), "Drive symlink & real file must remain intact"
                        assert srv_proc.poll() is not None, "Tier 2 must stop old server process"
                        assert not os.path.exists(ns_d["WORKLOAD_PID_FILE"])
                        assert not os.path.exists(ns_d["WORKLOAD_READY_FILE"])
                        assert ns_d["_OLD_SERVER_STOPPED"] is True

                        # Emit one more progress line and verify sticky propagation of old_server_stopped=True
                        ns_d["_emit"]("pullingModel", 0.55)
                        events_d = parse_emitted(buf_d)
                        assert len(events_d) == 2, f"expected 2 events in D3, got {events_d}"
                        assert events_d[0]["stage"] == "pullingModel" and events_d[0]["fraction"] == 0.24 and events_d[0].get("old_server_stopped") is True
                        assert events_d[1]["stage"] == "pullingModel" and events_d[1]["fraction"] == 0.55 and events_d[1].get("old_server_stopped") is True
                    finally:
                        ns_d["shutil"] = shutil
                        _ = orig_disk_usage
                finally:
                    if srv_proc.poll() is None:
                        srv_proc.kill()
                    srv_reaper.join(timeout=5)

                # --- Test E: ComfyUI download loop refreshes heartbeat periodically + runs tiered disk cleanup ---
                comfy_work = os.path.join(work_dir, "comfy_dl")
                comfy_dir = os.path.join(comfy_work, "ComfyUI")
                ckpt_dir = os.path.join(comfy_dir, "models", "checkpoints")
                os.makedirs(ckpt_dir, exist_ok=True)
                ns_e, buf_e = load_ns(comfy_swap_path, comfy_work, preserve_flag=True)

                ckpt_payload = b"SAFETENSORS_SWAP_" + (b"Q" * 8192)
                old_ckpt = os.path.join(ckpt_dir, "old-unused.ckpt")
                write_sized(old_ckpt, 200, 100)
                drive_ckpt_real = os.path.join(comfy_work, "drive-ckpt.safetensors")
                write_sized(drive_ckpt_real, 200, 50)
                drive_ckpt_link = os.path.join(ckpt_dir, "drive-linked.safetensors")
                os.symlink(drive_ckpt_real, drive_ckpt_link)

                hb_writes = []
                orig_touch = ns_e["_touch_heartbeat"]
                def tracked_touch():
                    orig_touch()
                    hb_writes.append(time.monotonic())
                ns_e["_touch_heartbeat"] = tracked_touch

                # Force Tier-1 cleanup on old_ckpt while keeping drive_ckpt_link
                UsageE = type("UsageE", (), {})
                def comfy_usage(_p):
                    u = UsageE()
                    u.total = 50_000
                    u.free = 20_000 if not os.path.exists(old_ckpt) else 1_000
                    u.used = u.total - u.free
                    return u
                ns_e["shutil"] = type("FakeShutilE", (), {"disk_usage": staticmethod(comfy_usage)})()
                ns_e["DISK_SAFETY_MARGIN_BYTES"] = 4_096

                class ComfyHandler(http.server.BaseHTTPRequestHandler):
                    def log_message(self, fmt, *args):
                        pass
                    def do_GET(self):
                        if self.path == "/api/models/org/comfy-swap/tree/main?recursive=true":
                            body = json.dumps([{"type": "file", "path": "next-model.safetensors", "lfs": {"size": len(ckpt_payload)}}]).encode("utf-8")
                            self.send_response(200)
                            self.send_header("Content-Length", str(len(body)))
                            self.end_headers()
                            self.wfile.write(body)
                            return
                        if self.path == "/org/comfy-swap/resolve/main/next-model.safetensors":
                            self.send_response(200)
                            self.send_header("Content-Length", str(len(ckpt_payload)))
                            self.end_headers()
                            mid = len(ckpt_payload) // 2
                            self.wfile.write(ckpt_payload[:mid])
                            self.wfile.flush()
                            time.sleep(0.24)  # long enough for _report_comfy_dl to tick & refresh heartbeat
                            self.wfile.write(ckpt_payload[mid:])
                            self.wfile.flush()
                            return
                        self.send_response(404)
                        self.end_headers()

                class ThreadSrv(socketserver.ThreadingMixIn, http.server.HTTPServer):
                    daemon_threads = True

                srv = ThreadSrv(("127.0.0.1", 0), ComfyHandler)
                srv_port = srv.server_port
                threading.Thread(target=srv.serve_forever, daemon=True).start()
                real_urlopen = urllib.request.urlopen
                def patched_urlopen(req, timeout=120):
                    full_url = req.full_url if hasattr(req, "full_url") else str(req)
                    rewritten = full_url.replace("https://huggingface.co", f"http://127.0.0.1:{srv_port}")
                    return real_urlopen(urllib.request.Request(rewritten, headers=dict(req.header_items())), timeout=timeout)
                urllib.request.urlopen = patched_urlopen
                try:
                    dest = ns_e["_ensure_comfyui_model"](comfy_dir, "org/comfy-swap", None)
                    assert dest == os.path.join(ckpt_dir, "next-model.safetensors")
                    assert open(dest, "rb").read() == ckpt_payload
                    assert not os.path.exists(old_ckpt), "ComfyUI Tier-1 cleanup must delete old non-target .ckpt"
                    assert os.path.islink(drive_ckpt_link) and os.path.isfile(drive_ckpt_real), "ComfyUI Drive symlink must be preserved"
                    assert len(hb_writes) >= 3, f"expected pre + periodic + post download heartbeat refreshes, got {len(hb_writes)}"
                    assert os.path.isfile(ns_e["HEARTBEAT_FILE"])
                finally:
                    urllib.request.urlopen = real_urlopen
                    srv.shutdown()
                    srv.server_close()

                print("HOT_SWAP_SANDBOX_ALL_OK")
                """,
                llmSwapFile.path,
                comfySwapFile.path,
                llmColdFile.path,
                sandboxDir.path
            ],
            timeout: .seconds(30)
        )
        #expect(pySandbox.exitCode == 0, "stderr: \(pySandbox.stderr)\nstdout: \(pySandbox.stdout)")
        #expect(pySandbox.stdout.contains("HOT_SWAP_SANDBOX_ALL_OK"))

        // 4. End-to-end Swift `LiveComputeBackendService.bootstrapWorkload(..., preserveWatchdogDeadline: true)`
        //    verifying parameter passthrough, script payload, and monotonic `oldServerStopped` propagation.
        let fakeHome = dir.appendingPathComponent("home", isDirectory: true)
        let appSupportRoot = dir.appendingPathComponent("app-support", isDirectory: true)
        let siteDir = dir.appendingPathComponent("site", isDirectory: true)
        let keyringFile = dir.appendingPathComponent("keyring.json")
        let capturedScriptFile = dir.appendingPathComponent("captured-swap-script.py")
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
            import ast, sys
            args = sys.argv[1:]
            if "exec" in args:
                script = sys.stdin.read()
                compile(ast.parse(script), "<swap-remote>", "exec")
                with open("\(capturedScriptFile.path)", "w", encoding="utf-8") as fh:
                    fh.write(script)
                print('HIMALAYA_WORKLOAD_PROGRESS:{"stage":"installingWatchdog","fraction":0.2}')
                print('HIMALAYA_WORKLOAD_PROGRESS:{"stage":"pullingModel","fraction":0.24,"old_server_stopped":true}')
                print('HIMALAYA_WORKLOAD_PROGRESS:{"stage":"pullingModel","fraction":0.60,"downloaded_gb":10.0,"total_gb":19.0}')
                print('HIMALAYA_WORKLOAD_PROGRESS:{"stage":"startingServer","fraction":0.82,"old_server_stopped":true}')
                print('HIMALAYA_WORKLOAD_PROGRESS:{"stage":"healthChecking","fraction":1.0,"old_server_stopped":true}')
                sys.exit(0)
            sys.exit(2)
            """,
            at: fakeColab
        )
        try installFakeColabCLIBridge(in: siteDir, delegatingTo: fakeColab)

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
        let service = LiveComputeBackendService(
            proxyConfigProvider: { ProxyConfig(routingMode: .direct) },
            logCenter: nil,
            appSupportPaths: paths,
            slotCoordinator: coordinator,
            cliRunner: runner,
            homeDirectoryURL: fakeHome,
            baseEnvironmentProvider: { baseEnv }
        )

        let progressBox = OSAllocatedUnfairLock<[ComputeWorkloadProgress]>(initialState: [])
        try await service.bootstrapWorkload(
            accountID: "acct-A",
            sessionName: "swap-sess",
            config: llmConfig,
            maxRunMinutesOverride: 90,
            preserveWatchdogDeadline: true
        ) { progress in
            progressBox.withLock { $0.append(progress) }
        }

        let captured = unwrapSwapdScriptIfLauncher(String(decoding: try AtomicFileStore.readData(at: capturedScriptFile), as: UTF8.self))
        #expect(captured.contains("PRESERVE_WATCHDOG_DEADLINE = True"))
        #expect(captured.contains("MAX_RUN_SECONDS = 5400"))
        #expect(!captured.contains("himalaya-cloudflared"))

        let updates = progressBox.withLock { $0 }
        #expect(updates.count >= 6)
        // Initial installingWatchdog progress before old server stop has oldServerStopped == false
        #expect(updates.first?.oldServerStopped == false)
        let stoppedIdx = try #require(updates.firstIndex(where: { $0.oldServerStopped }))
        // Monotonic invariant: once oldServerStopped flips true (at 0.24), EVERY subsequent update stays true (including 0.60 & final 1.0)!
        for idx in stoppedIdx..<updates.count {
            #expect(updates[idx].oldServerStopped == true, "Expected monotonic oldServerStopped=true at index \(idx): \(updates[idx])")
        }
        #expect(updates.last?.stage == .healthChecking)
        #expect(updates.last?.fractionCompleted == 1.0)
        #expect(updates.last?.oldServerStopped == true)
    }

    // MARK: - 30. Red-Team Audit Regressions: Structured Workload Errors (P0-1), Custom Repo Auto Quant + KV Cache Budget (P1-1/P1-5), and Truncated GGUF Size Verification (P1-3)

    @Test("30. Structured HIMALAYA_WORKLOAD_ERR isolation protects live GPU from HF 404/401/Timeout, custom repo Auto quant + KV-deducted VRAM budget avoids OOM, and per-shard file_sizes catches truncated GGUF")
    func redTeamAuditInfraHardeningContracts() async throws {
        let dir = try makeTempDir("redteam-infra-hardening")
        defer { try? FileManager.default.removeItem(at: dir) }

        let py = try python3URL()

        // 1. [P1-1] Custom HF repo with stale small built-in modelID ("qwen25-7b") and `.auto` quantization
        //    MUST emit `QUANT_PREF = "auto"`, `QUANT_IS_AUTO = True`, and KV-Cache-deducted `VRAM_BUDGET_GB < 30.0` on 40GB A100 @ 64K context.
        var customSwapConfig = ComputeDraftConfig.defaultConfig(for: .llm)
        customSwapConfig.accelerator = .a100
        customSwapConfig.require80GB = false
        customSwapConfig.modelID = "qwen25-7b"
        customSwapConfig.customModelRepoID = "bartowski/Qwen2.5-32B-Instruct-GGUF"
        customSwapConfig.quantization = .auto
        customSwapConfig.localPort = 8000

        let customA100_40Script = ColabCLIRunner.buildRemoteWorkloadScript(
            prelude: "_himalaya_env = {}",
            config: customSwapConfig,
            maxRunMinutes: 120,
            measuredVRAMGB: 39.6,
            preserveWatchdogDeadline: true
        )
        #expect(customA100_40Script.contains(#"MODEL_REPO = "bartowski/Qwen2.5-32B-Instruct-GGUF""#))
        #expect(customA100_40Script.contains(#"QUANT_PREF = "auto""#))
        #expect(!customA100_40Script.contains(#"QUANT_PREF = "Q8_0""#))
        #expect(customA100_40Script.contains("QUANT_IS_AUTO = True"))
        #expect(customA100_40Script.contains("CONTEXT_WINDOW = 65536"))
        #expect(customA100_40Script.contains("VRAM_BUDGET_GB = 29.90"))

        let expected40GBBudget = ColabCLIRunner.computeVRAMBudgetGB(capacityGB: 40.0, contextWindow: 65_536)
        #expect(abs(expected40GBBudget - 30.3) < 0.01)

        // Real `python3 -m py_compile` on generated script
        let customScriptFile = dir.appendingPathComponent("custom_swap_hardened.py")
        try AtomicFileStore.writeAtomically(Data(customA100_40Script.utf8), to: customScriptFile, permissions: 0o600)
        let compileResult = await AsyncProcessRunner.run(
            executable: py,
            arguments: ["-m", "py_compile", customScriptFile.path],
            timeout: .seconds(15)
        )
        #expect(compileResult.exitCode == 0, "py_compile failed: \(compileResult.stderr)")

        // 2. [P0-1] Direct unit contract on `parseStructuredWorkloadError` & `classifyBootstrapFailure`:
        //    HF 404 / 401 / 403 / ReadTimeout MUST map to `.backendFailure(code:)` and NEVER `.sessionLost404` / `.oauthAuthorizationRequired` / `.allocationCapacity503`.
        let hf404Err = ColabCLIRunner.classifyBootstrapFailure(
            stdout: "",
            stderr: "urllib.error.HTTPError: HTTP Error 404: Not Found\nHIMALAYA_WORKLOAD_ERR:hf_not_found_404 | HTTP 404 Not Found\n",
            exitCode: 1
        )
        guard case .backendFailure(let hf404Code) = hf404Err else {
            Issue.record("Expected .backendFailure for hf_not_found_404, got \(hf404Err)")
            return
        }
        #expect(hf404Code.hasPrefix("hf_not_found_404"))
        #expect(hf404Err != .sessionLost404)

        let secretHF = "hf_SuperSecretToken999999"
        let hf401Err = ColabCLIRunner.classifyBootstrapFailure(
            stdout: "",
            stderr: "HTTP Error 401: Unauthorized\nHIMALAYA_WORKLOAD_ERR:hf_auth_401 | HTTP 401 Unauthorized \(secretHF)\n",
            exitCode: 1,
            extraSecrets: [secretHF]
        )
        guard case .backendFailure(let hf401Code) = hf401Err else {
            Issue.record("Expected .backendFailure for hf_auth_401, got \(hf401Err)")
            return
        }
        #expect(hf401Code.hasPrefix("hf_auth_401"))
        #expect(!hf401Code.contains(secretHF))
        #expect(hf401Err != .oauthAuthorizationRequired)

        let timeoutErr = ColabCLIRunner.classifyBootstrapFailure(
            stdout: "",
            stderr: "Read timed out\nHIMALAYA_WORKLOAD_ERR:download_timeout | TimeoutError: timed out\n",
            exitCode: 1
        )
        guard case .backendFailure(let timeoutCode) = timeoutErr else {
            Issue.record("Expected .backendFailure for download_timeout, got \(timeoutErr)")
            return
        }
        #expect(timeoutCode.hasPrefix("download_timeout"))
        #expect(timeoutErr != .allocationCapacity503)

        // Fallback Priority 2: raw remote Python HF traceback without structured marker still MUST NOT kill live GPU session!
        let rawTraceback404 = ColabCLIRunner.classifyBootstrapFailure(
            stdout: "",
            stderr: "Traceback (most recent call last):\n  File \"<stdin>\", line 1\nurllib.error.HTTPError: HTTP Error 404: Not Found for https://huggingface.co/bad/repo\n",
            exitCode: 1
        )
        guard case .backendFailure(let raw404Code) = rawTraceback404 else {
            Issue.record("Expected .backendFailure for raw HF 404 traceback, got \(rawTraceback404)")
            return
        }
        #expect(raw404Code.hasPrefix("hf_not_found_404"))

        // Genuine colab-cli session loss & OAuth banners STILL classify accurately
        let realLost = ColabCLIRunner.classifyBootstrapFailure(
            stdout: "Session 'my-sess' appears to be lost (404/401). Cleaning up.",
            stderr: "",
            exitCode: 1
        )
        #expect(realLost == .sessionLost404)

        let realOAuth = ColabCLIRunner.classifyBootstrapFailure(
            stdout: "",
            stderr: "To authorize colab-cli, please visit https://accounts.google.com/o/oauth2/auth",
            exitCode: 1
        )
        #expect(realOAuth == .oauthAuthorizationRequired)

        // 3. [P0-1 End-to-End] Real `ColabCLIRunner.bootstrapWorkload` against fake `colab` emitting
        //    `HIMALAYA_WORKLOAD_ERR:hf_not_found_404` & `HIMALAYA_WORKLOAD_ERR:hf_auth_401` + `HTTP Error 404/401`.
        let fakeHome = dir.appendingPathComponent("home", isDirectory: true)
        let appSupportRoot = dir.appendingPathComponent("app-support", isDirectory: true)
        let siteDir = dir.appendingPathComponent("site", isDirectory: true)
        let keyringFile = dir.appendingPathComponent("keyring.json")
        let errModeFile = dir.appendingPathComponent("err-mode.txt")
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
            mode = open("\(errModeFile.path)", "r", encoding="utf-8").read().strip()
            _ = sys.stdin.read()
            if mode == "hf_404":
                sys.stderr.write("HTTP Error 404: Not Found\\nHIMALAYA_WORKLOAD_ERR:hf_not_found_404 | HTTP 404 Not Found\\n")
                sys.exit(1)
            if mode == "hf_401":
                sys.stderr.write("HTTP Error 401: Unauthorized\\nHIMALAYA_WORKLOAD_ERR:hf_auth_401 | HTTP 401 Unauthorized\\n")
                sys.exit(1)
            if mode == "exit0_workload_err":
                # Real google-colab-cli 0.8.0 exits 0 even when remote IPython raises SystemExit(1) after HIMALAYA_WORKLOAD_ERR!
                sys.stderr.write("HIMALAYA_WORKLOAD_ERR:workload_exited_early | exit=-11\\nAn exception has occurred, use %tb to see the full traceback.\\nSystemExit: 1\\n")
                sys.exit(0)
            if mode == "exit0_traceback":
                sys.stderr.write("Traceback (most recent call last):\\n  File \\"<stdin>\\", line 1\\nRuntimeError: boom\\n")
                sys.exit(0)
            sys.exit(0)
            """,
            at: fakeColab
        )
        try installFakeColabCLIBridge(in: siteDir, delegatingTo: fakeColab)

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

        try AtomicFileStore.writeAtomically(Data("hf_404".utf8), to: errModeFile, permissions: 0o600)
        do {
            try await runner.bootstrapWorkload(
                accountID: "acct-A",
                sessionName: "live-gpu-sess",
                config: customSwapConfig,
                maxRunMinutesOverride: nil,
                preserveWatchdogDeadline: true,
                onProgress: { _ in }
            )
            Issue.record("Expected bootstrapWorkload to fail on hf_404")
        } catch let err as ComputeBackendError {
            guard case .backendFailure(let code) = err else {
                Issue.record("HF 404 must throw .backendFailure, got \(err)")
                return
            }
            #expect(code.hasPrefix("hf_not_found_404"))
        }

        try AtomicFileStore.writeAtomically(Data("hf_401".utf8), to: errModeFile, permissions: 0o600)
        do {
            try await runner.bootstrapWorkload(
                accountID: "acct-A",
                sessionName: "live-gpu-sess",
                config: customSwapConfig,
                maxRunMinutesOverride: nil,
                preserveWatchdogDeadline: true,
                onProgress: { _ in }
            )
            Issue.record("Expected bootstrapWorkload to fail on hf_401")
        } catch let err as ComputeBackendError {
            guard case .backendFailure(let code) = err else {
                Issue.record("HF 401 must throw .backendFailure (not .oauthAuthorizationRequired), got \(err)")
                return
            }
            #expect(code.hasPrefix("hf_auth_401"))
        }

        // Carbon Audit P0-1: Real `colab exec` exits 0 on remote SystemExit/Traceback -> bootstrapWorkload MUST fail closed!
        try AtomicFileStore.writeAtomically(Data("exit0_workload_err".utf8), to: errModeFile, permissions: 0o600)
        do {
            try await runner.bootstrapWorkload(
                accountID: "acct-A",
                sessionName: "live-gpu-sess",
                config: customSwapConfig,
                maxRunMinutesOverride: nil,
                preserveWatchdogDeadline: true,
                onProgress: { _ in }
            )
            Issue.record("Carbon P0-1: bootstrapWorkload MUST NOT succeed when colab exec exits 0 with HIMALAYA_WORKLOAD_ERR")
        } catch let err as ComputeBackendError {
            guard case .backendFailure(let code) = err else {
                Issue.record("Expected .backendFailure on exit0_workload_err, got \(err)")
                return
            }
            #expect(code.hasPrefix("workload_exited_early"))
        }

        try AtomicFileStore.writeAtomically(Data("exit0_traceback".utf8), to: errModeFile, permissions: 0o600)
        do {
            try await runner.bootstrapWorkload(
                accountID: "acct-A",
                sessionName: "live-gpu-sess",
                config: customSwapConfig,
                maxRunMinutesOverride: nil,
                preserveWatchdogDeadline: true,
                onProgress: { _ in }
            )
            Issue.record("Carbon P0-1: bootstrapWorkload MUST NOT succeed when colab exec exits 0 with Python Traceback")
        } catch let err as ComputeBackendError {
            guard case .backendFailure = err else {
                Issue.record("Expected .backendFailure on exit0_traceback, got \(err)")
                return
            }
        }

        // 4. [P0-1 + P1-1 + P1-3 + P1-5] Real Python sandbox verifying:
        //    - `_pick_gguf_files` skips 32.4 GiB Q8_0 on 40GB A100 (budget 29.16 GiB) and picks 26.9 GiB Q6_K;
        //    - `_pick_gguf_files` with `allow_budget_downgrade=True` downgrades Q8_0 -> Q4_K_M on taken-over T4 15GB;
        //    - `_compute_gguf_transfer_state` & `_download_gguf_files(..., file_sizes=size_map)` detect truncated 100B `.gguf` (expected 1024B),
        //      do NOT underestimate `missing_bytes`, and re-download ONLY the truncated shard while skipping valid 512B shard;
        //    - `_fail_from_exception` & `_reclaim_disk_space_if_needed` emit exact `HIMALAYA_WORKLOAD_ERR:` codes.
        let sandboxDir = dir.appendingPathComponent("sandbox", isDirectory: true)
        try FileManager.default.createDirectory(at: sandboxDir, withIntermediateDirectories: true)

        let pyAuditSandbox = await AsyncProcessRunner.run(
            executable: py,
            arguments: [
                "-c",
                """
                import ast, errno, http.server, io, json, os, re, shutil, signal, socket, socketserver, subprocess, sys, threading, time, urllib, urllib.error, urllib.parse, urllib.request

                script_path, work_dir = sys.argv[1:3]
                tree = ast.parse(open(script_path, "r", encoding="utf-8").read())

                stderr_buf = io.StringIO()
                stdout_buf = io.StringIO()
                class _ExitTrap(Exception):
                    def __init__(self, code):
                        self.code = code
                class _FakeSys:
                    stdout = stdout_buf
                    stderr = stderr_buf
                    executable = sys.executable
                    @staticmethod
                    def exit(code=0):
                        raise _ExitTrap(code)

                ns = {
                    "concurrent": __import__("concurrent.futures"),
                    "errno": errno,
                    "json": json,
                    "os": os,
                    "re": re,
                    "shutil": shutil,
                    "signal": signal,
                    "socket": socket,
                    "subprocess": subprocess,
                    "sys": _FakeSys,
                    "threading": threading,
                    "time": time,
                    "urllib": urllib,
                    "_himalaya_env": {"HF_TOKEN": "hf_secret_sandbox_123456"},
                    "_EMIT_LOCK": threading.Lock(),
                    "_OLD_SERVER_STOPPED": False,
                    "WORKLOAD_PID_FILE": os.path.join(work_dir, "workload.pid"),
                    "WORKLOAD_READY_FILE": os.path.join(work_dir, "workload.ready"),
                    "DISK_SAFETY_MARGIN_BYTES": 1000,
                }
                wanted = {
                    "_emit",
                    "_sanitize_err_detail",
                    "_fail",
                    "_is_oom_failure",
                    "_classify_exception_code",
                    "_fail_from_exception",
                    "_read_pid_file",
                    "_is_pid_alive",
                    "_is_pgroup_alive",
                    "_read_proc_starttime",
                    "_read_proc_pgid",
                    "_query_gpu_memory_used_mib",
                    "_can_bind_loopback_port",
                    "_stop_process_group_verified",
                    "_open_file_paths_for_pid",
                    "_remove_workload_ready_file",
                    "_stop_pid_file",
                    "_reclaim_disk_space_if_needed",
                    "_gguf_shard_stem",
                    "_match_quant",
                    "_pick_gguf_files",
                    "_parse_content_range_total",
                    "_parse_content_range_start",
                    "_download_file_resumable",
                    "_download_gguf_via_urllib",
                    "_download_gguf_files",
                    "_compute_gguf_transfer_state",
                }
                for node in tree.body:
                    if isinstance(node, ast.ClassDef) and node.name in ("_SwapPreemptedError", "_SwapCancelledError", "_WorkloadFailureError"):
                        exec(compile(ast.Module(body=[node], type_ignores=[]), f"<{node.name}>", "exec"), ns)
                    if isinstance(node, ast.FunctionDef) and node.name in wanted:
                        exec(compile(ast.Module(body=[node], type_ignores=[]), f"<{node.name}>", "exec"), ns)

                # --- Part A: P1-1 & P1-5 quant selection under KV-deducted VRAM budget ---
                GIB = 1_073_741_824
                class FakeResp:
                    def __init__(self, payload):
                        self._data = json.dumps(payload).encode("utf-8")
                    def read(self):
                        return self._data
                    def __enter__(self):
                        return self
                    def __exit__(self, *a):
                        return False

                qwen32b_tree = [
                    {"type": "file", "path": "Qwen2.5-32B-Instruct-Q8_0.gguf", "lfs": {"size": int(32.4 * GIB)}},
                    {"type": "file", "path": "Qwen2.5-32B-Instruct-Q6_K.gguf", "lfs": {"size": int(26.9 * GIB)}},
                    {"type": "file", "path": "Qwen2.5-32B-Instruct-Q4_K_M.gguf", "lfs": {"size": int(19.9 * GIB)}},
                ]
                orig_urlopen = urllib.request.urlopen
                urllib.request.urlopen = lambda req, timeout=30: FakeResp(qwen32b_tree)
                try:
                    files40, total40, sizes40 = ns["_pick_gguf_files"]("bartowski/Qwen2.5-32B-Instruct-GGUF", None, "auto", 29.16)
                    assert files40 == ["Qwen2.5-32B-Instruct-Q6_K.gguf"], f"40GB A100 must skip 32.4GiB Q8_0 and pick Q6_K, got {files40}"
                    assert total40 == int(26.9 * GIB)
                    assert sizes40 == {"Qwen2.5-32B-Instruct-Q6_K.gguf": int(26.9 * GIB)}

                    # Takeover T4 15GB (budget 11.07 GiB) with auto downgrade from Q8_0 -> Q4_K_M on 14B repo
                    qwen14b_tree = [
                        {"type": "file", "path": "Qwen2.5-14B-Instruct-Q8_0.gguf", "lfs": {"size": int(15.7 * GIB)}},
                        {"type": "file", "path": "Qwen2.5-14B-Instruct-Q4_K_M.gguf", "lfs": {"size": int(9.0 * GIB)}},
                    ]
                    urllib.request.urlopen = lambda req, timeout=30: FakeResp(qwen14b_tree)
                    files_t4, _, _ = ns["_pick_gguf_files"]("org/Qwen2.5-14B-GGUF", None, "Q8_0", 11.07, allow_budget_downgrade=True)
                    assert files_t4 == ["Qwen2.5-14B-Instruct-Q4_K_M.gguf"], f"Expected downgrade to Q4_K_M on T4, got {files_t4}"
                finally:
                    urllib.request.urlopen = orig_urlopen

                # --- Part B: P1-3 Truncated non-zero .gguf detection, missing_bytes accuracy, and real HTTP re-download ---
                models_dir = os.path.join(work_dir, "models")
                os.makedirs(models_dir, exist_ok=True)
                shard1_name = "TestModel-Q4_K_M-00001-of-00002.gguf"
                shard2_name = "TestModel-Q4_K_M-00002-of-00002.gguf"
                shard1_payload = b"S1_" + (b"A" * 1021)  # 1024 bytes
                shard2_payload = b"S2_" + (b"B" * 509)   # 512 bytes
                assert len(shard1_payload) == 1024 and len(shard2_payload) == 512

                shard1_path = os.path.join(models_dir, shard1_name)
                shard2_path = os.path.join(models_dir, shard2_name)
                # Write truncated 100B shard1 and valid 512B shard2
                with open(shard1_path, "wb") as fh:
                    fh.write(b"X" * 100)
                with open(shard2_path, "wb") as fh:
                    fh.write(shard2_payload)

                size_map = {shard1_name: 1024, shard2_name: 512}
                tracked, missing, has_missing = ns["_compute_gguf_transfer_state"]([shard1_name, shard2_name], models_dir, size_map)
                assert tracked == 512, f"Truncated shard1 must NOT count toward tracked bytes, got {tracked}"
                assert missing == 1024, f"Missing bytes must equal full 1024 for truncated shard1 (not 924), got {missing}"
                assert has_missing is True

                # With valid 200B .part for shard1 -> tracked=712, missing=824
                shard1_part = shard1_path + ".part"
                with open(shard1_part, "wb") as fh:
                    fh.write(shard1_payload[:200])
                tracked2, missing2, has_missing2 = ns["_compute_gguf_transfer_state"]([shard1_name, shard2_name], models_dir, size_map)
                assert tracked2 == 712 and missing2 == 824 and has_missing2 is True, f"got {(tracked2, missing2, has_missing2)}"

                # With oversized corrupt 2000B .part -> conservative missing=1024
                with open(shard1_part, "wb") as fh:
                    fh.write(b"Z" * 2000)
                tracked3, missing3, has_missing3 = ns["_compute_gguf_transfer_state"]([shard1_name, shard2_name], models_dir, size_map)
                assert tracked3 == 512 and missing3 == 1024 and has_missing3 is True, f"got {(tracked3, missing3, has_missing3)}"
                os.remove(shard1_part)

                req_counts = {shard1_name: 0, shard2_name: 0}
                class ShardHandler(http.server.BaseHTTPRequestHandler):
                    def log_message(self, fmt, *args):
                        pass
                    def do_GET(self):
                        if self.path == f"/org/Test-GGUF/resolve/main/{shard1_name}":
                            req_counts[shard1_name] += 1
                            self.send_response(200)
                            self.send_header("Content-Length", str(len(shard1_payload)))
                            self.end_headers()
                            self.wfile.write(shard1_payload)
                            return
                        if self.path == f"/org/Test-GGUF/resolve/main/{shard2_name}":
                            req_counts[shard2_name] += 1
                            self.send_response(200)
                            self.send_header("Content-Length", str(len(shard2_payload)))
                            self.end_headers()
                            self.wfile.write(shard2_payload)
                            return
                        self.send_response(404)
                        self.end_headers()

                class ThreadSrv(socketserver.ThreadingMixIn, http.server.HTTPServer):
                    daemon_threads = True

                srv = ThreadSrv(("127.0.0.1", 0), ShardHandler)
                srv_port = srv.server_port
                threading.Thread(target=srv.serve_forever, daemon=True).start()
                def patched_urlopen(req, timeout=120):
                    full_url = req.full_url if hasattr(req, "full_url") else str(req)
                    rewritten = full_url.replace("https://huggingface.co", f"http://127.0.0.1:{srv_port}")
                    return orig_urlopen(urllib.request.Request(rewritten, headers=dict(req.header_items())), timeout=timeout)
                urllib.request.urlopen = patched_urlopen
                try:
                    ns["_download_gguf_files"]("org/Test-GGUF", [shard1_name, shard2_name], models_dir, None, file_sizes=size_map)
                    assert open(shard1_path, "rb").read() == shard1_payload, "Truncated shard1 must be re-downloaded completely"
                    assert open(shard2_path, "rb").read() == shard2_payload
                    assert req_counts[shard1_name] == 1, f"Expected 1 fetch for truncated shard1, got {req_counts}"
                    assert req_counts[shard2_name] == 0, f"Expected 0 fetches for valid shard2, got {req_counts}"
                finally:
                    urllib.request.urlopen = orig_urlopen
                    srv.shutdown()
                    srv.server_close()

                # --- Part C: P0-1 `_fail_from_exception` & `_reclaim_disk_space_if_needed` disk_insufficient ---
                def capture_fail(exc):
                    stderr_buf.seek(0)
                    stderr_buf.truncate(0)
                    try:
                        ns["_fail_from_exception"](exc)
                        raise AssertionError("expected _ExitTrap")
                    except _ExitTrap as trap:
                        assert trap.code == 1
                        return stderr_buf.getvalue().strip()

                err_401 = capture_fail(urllib.error.HTTPError("https://huggingface.co/x", 401, "Unauthorized hf_secret_sandbox_123456", {}, None))
                assert err_401.startswith("HIMALAYA_WORKLOAD_ERR:hf_auth_401"), err_401
                assert "hf_secret_sandbox_123456" not in err_401

                err_403 = capture_fail(urllib.error.HTTPError("https://huggingface.co/x", 403, "Forbidden", {}, None))
                assert err_403.startswith("HIMALAYA_WORKLOAD_ERR:hf_auth_403"), err_403

                err_404 = capture_fail(urllib.error.HTTPError("https://huggingface.co/x", 404, "Not Found", {}, None))
                assert err_404.startswith("HIMALAYA_WORKLOAD_ERR:hf_not_found_404"), err_404

                err_502 = capture_fail(urllib.error.HTTPError("https://huggingface.co/x", 502, "Bad Gateway", {}, None))
                assert err_502.startswith("HIMALAYA_WORKLOAD_ERR:download_failed"), err_502

                err_to = capture_fail(urllib.error.URLError("timed out"))
                assert err_to.startswith("HIMALAYA_WORKLOAD_ERR:download_timeout"), err_to

                err_enospc = capture_fail(OSError(errno.ENOSPC, "No space left on device"))
                assert err_enospc.startswith("HIMALAYA_WORKLOAD_ERR:disk_insufficient"), err_enospc

                err_nogguf = capture_fail(RuntimeError("no_gguf_files_in_repo"))
                assert err_nogguf.startswith("HIMALAYA_WORKLOAD_ERR:hf_not_found_404"), err_nogguf

                assert ns["_is_oom_failure"](-9, "") is True
                assert ns["_is_oom_failure"](137, "") is True
                assert ns["_is_oom_failure"](1, "cudaMalloc failed: out of memory") is True
                assert ns["_is_oom_failure"](1, "normal syntax error") is False

                # Disk reclamation still insufficient after Tier 2 -> emits HIMALAYA_WORKLOAD_ERR:disk_insufficient
                UsageLow = type("UsageLow", (), {"total": 1000, "used": 900, "free": 100})
                ns["shutil"] = type("FakeShutilLow", (), {"disk_usage": staticmethod(lambda _p: UsageLow())})()
                stderr_buf.seek(0)
                stderr_buf.truncate(0)
                try:
                    ns["_reclaim_disk_space_if_needed"](models_dir, [shard1_name, shard2_name], (".gguf", ".part"), missing_bytes=5000, stage_fraction=0.24, safety_margin_bytes=1000)
                    raise AssertionError("expected disk_insufficient exit")
                except _ExitTrap as trap:
                    assert trap.code == 1
                    disk_err = stderr_buf.getvalue().strip()
                    assert disk_err.startswith("HIMALAYA_WORKLOAD_ERR:disk_insufficient"), disk_err
                finally:
                    ns["shutil"] = shutil

                print("REDTEAM_INFRA_HARDENING_ALL_OK")
                """,
                customScriptFile.path,
                sandboxDir.path
            ],
            timeout: .seconds(30)
        )
        #expect(pyAuditSandbox.exitCode == 0, "stderr: \(pyAuditSandbox.stderr)\nstdout: \(pyAuditSandbox.stdout)")
        #expect(pyAuditSandbox.stdout.contains("REDTEAM_INFRA_HARDENING_ALL_OK"))
    }

    @Test("Dedicated SSH key generation & regeneration never modifies default id_ed25519/id_rsa and takes identity priority")
    func testDedicatedSSHKeyIsolationPreservesDefaultUserKeys() async throws {
        let tempRoot = try makeTempDir("ssh-key-isolation")
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let fakeHome = tempRoot.appendingPathComponent("home", isDirectory: true)
        let sshDir = fakeHome.appendingPathComponent(".ssh", isDirectory: true)
        try FileManager.default.createDirectory(at: sshDir, withIntermediateDirectories: true)

        let defaultPrivURL = sshDir.appendingPathComponent("id_ed25519", isDirectory: false)
        let defaultPubURL = sshDir.appendingPathComponent("id_ed25519.pub", isDirectory: false)
        let rsaPrivURL = sshDir.appendingPathComponent("id_rsa", isDirectory: false)
        let gitlabPrivSentinel = Data("-----BEGIN OPENSSH PRIVATE KEY-----\nGITLAB_DO_NOT_OVERWRITE\n-----END OPENSSH PRIVATE KEY-----\n".utf8)
        let gitlabPubSentinel = Data("ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIGITLABUSER gitlab@corp.example\n".utf8)
        let rsaSentinel = Data("RSA_DO_NOT_OVERWRITE\n".utf8)

        try AtomicFileStore.writeAtomically(gitlabPrivSentinel, to: defaultPrivURL, permissions: 0o600)
        try AtomicFileStore.writeAtomically(gitlabPubSentinel, to: defaultPubURL, permissions: 0o644)
        try AtomicFileStore.writeAtomically(rsaSentinel, to: rsaPrivURL, permissions: 0o600)

        let paths = AppSupportPaths(rootURL: tempRoot.appendingPathComponent("support", isDirectory: true))
        let snapshot = ColabToolchainSnapshot(colabExecutableURL: nil, cliPythonURL: nil, pySocksAvailable: true, cloudflaredURL: nil, certifiBundlePath: nil, colabCLIVersion: nil)
        let coordinator = ColabSlotCoordinator(
            paths: paths,
            proxyConfigProvider: { ProxyConfig(routingMode: .direct) },
            toolchainProvider: { snapshot },
            homeDirectoryURL: fakeHome
        )
        let secretStore = ComputeSecretStore(paths: paths)
        let runner = ColabCLIRunner(
            paths: paths,
            slotCoordinator: coordinator,
            secretStore: secretStore,
            proxyConfigProvider: { ProxyConfig(routingMode: .direct) },
            toolchainProvider: { snapshot },
            homeDirectoryURL: fakeHome
        )

        // Before generating dedicated key: fallback read-only resolution still supports existing id_ed25519.
        #expect(ColabCLIRunner.resolveSupportedSSHIdentityPath(homeDirectory: fakeHome) == defaultPrivURL.path)
        #expect(await runner.inspectSSHKeyStatus() == .ed25519Ready)

        // Regenerate MUST create ~/.ssh/himalaya_colab_ed25519 and leave ~/.ssh/id_ed25519 & id_rsa byte-identical.
        let status1 = try await runner.ensureEd25519SSHKey(regenerate: true)
        #expect(status1 == .ed25519Ready)

        let dedicatedPrivURL = sshDir.appendingPathComponent(ColabCLIRunner.dedicatedSSHKeyFilename, isDirectory: false)
        let dedicatedPubURL = sshDir.appendingPathComponent("\(ColabCLIRunner.dedicatedSSHKeyFilename).pub", isDirectory: false)
        #expect(FileManager.default.isReadableFile(atPath: dedicatedPrivURL.path))
        #expect(FileManager.default.isReadableFile(atPath: dedicatedPubURL.path))
        let firstDedicatedPub = try Data(contentsOf: dedicatedPubURL)
        #expect(String(decoding: firstDedicatedPub, as: UTF8.self).hasPrefix("ssh-ed25519 "))
        #expect(try Data(contentsOf: defaultPrivURL) == gitlabPrivSentinel)
        #expect(try Data(contentsOf: defaultPubURL) == gitlabPubSentinel)
        #expect(try Data(contentsOf: rsaPrivURL) == rsaSentinel)

        // Once generated, Himalaya MUST prioritize the dedicated key over default id_ed25519.
        #expect(ColabCLIRunner.resolveSupportedSSHIdentityPath(homeDirectory: fakeHome) == dedicatedPrivURL.path)

        // Calling ensure(regenerate: false) must keep the existing dedicated key intact.
        _ = try await runner.ensureEd25519SSHKey(regenerate: false)
        #expect(try Data(contentsOf: dedicatedPubURL) == firstDedicatedPub)

        // Calling ensure(regenerate: true) again rotates ONLY the dedicated key; default GitLab key stays untouched.
        _ = try await runner.ensureEd25519SSHKey(regenerate: true)
        let secondDedicatedPub = try Data(contentsOf: dedicatedPubURL)
        #expect(secondDedicatedPub != firstDedicatedPub)
        #expect(try Data(contentsOf: defaultPrivURL) == gitlabPrivSentinel)
        #expect(try Data(contentsOf: defaultPubURL) == gitlabPubSentinel)
        #expect(try Data(contentsOf: rsaPrivURL) == rsaSentinel)

        // Even when default id_ed25519 is absent and only id_rsa + dedicated key exist, status is .ed25519Ready.
        try FileManager.default.removeItem(at: defaultPrivURL)
        try FileManager.default.removeItem(at: defaultPubURL)
        #expect(ColabCLIRunner.inspectSSHKeyStatusOnDisk(homeDirectory: fakeHome) == .ed25519Ready)
        #expect(ColabCLIRunner.resolveSupportedSSHIdentityPath(homeDirectory: fakeHome) == dedicatedPrivURL.path)
    }

    // MARK: - 31. Phase 0 Anti-Accidental Release Guard, Termination Persist, 80GB Probe Preservation & removeAccount Guard

    @Test("31. Phase 0: isAppTerminating blocks all unassigns & persists cancelled GPU, releaseToken validates endpoint, 80GB probe parse failure preserves GPU, removeAccount blocks active lease/state, and cross-account lease recovery works")
    func phase0ReleaseGuardTerminationPersistAndAccountGuard() async throws {
        let dir = try makeTempDir("phase0-release-guard")
        defer { try? FileManager.default.removeItem(at: dir) }

        let py = try python3URL()
        let fakeHome = dir.appendingPathComponent("home", isDirectory: true)
        let appSupportRoot = dir.appendingPathComponent("app-support", isDirectory: true)
        let siteDir = dir.appendingPathComponent("site", isDirectory: true)
        let keyringFile = dir.appendingPathComponent("keyring.json")
        let serverStatePath = dir.appendingPathComponent("server-state.json")
        let workerLogPath = dir.appendingPathComponent("worker.jsonl")
        let probeBadFlag = dir.appendingPathComponent("probe-bad.flag")
        try FileManager.default.createDirectory(at: fakeHome, withIntermediateDirectories: true)
        try installFakeKeyringModule(in: siteDir)
        try installMockColabCLIPackage(in: siteDir, serverStatePath: serverStatePath, workerLogPath: workerLogPath)

        let tokenA = #"{"token":"acc-A","refresh_token":"rt-A","client_id":"cid"}"#
        let tokenB = #"{"token":"acc-B","refresh_token":"rt-B","client_id":"cid"}"#
        try AtomicFileStore.writeAtomically(
            try JSONEncoder().encode([
                "google-colab-cli::oauth_token": tokenA,
                "dev.himalaya.colab.slot::acct-A": tokenA,
                "dev.himalaya.colab.slot::acct-B": tokenB
            ]),
            to: keyringFile,
            permissions: 0o600
        )

        let fakeColab = dir.appendingPathComponent("colab")
        try writeExecutable(
            """
            #!\(py.path)
            import os, sys
            args = sys.argv[1:]
            if "exec" in args:
                if os.path.exists("\(probeBadFlag.path)"):
                    print("nvidia-smi: temporarily unavailable")
                    sys.exit(1)
                print("HIMALAYA_VRAM_MIB:81920")
                sys.exit(0)
            sys.exit(2)
            """,
            at: fakeColab
        )
        try installFakeColabCLIBridge(in: siteDir, delegatingTo: fakeColab, overwriteClient: false)

        let paths = AppSupportPaths(rootURL: appSupportRoot)
        try paths.ensureBaseDirectories()
        let regJSON = #"{"schemaVersion":1,"accounts":[{"id":"acct-A","email":"a@example.com","isActive":true,"isExpired":false},{"id":"acct-B","email":"b@example.com","isActive":false,"isExpired":false}]}"#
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
        let snapshot = ColabToolchainSnapshot(colabExecutableURL: fakeColab, cliPythonURL: py, pySocksAvailable: true, cloudflaredURL: nil)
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
        defer { Task { await runner.shutdownLocalSubprocessesOnly() } }

        // Seed server state:
        //  - existing endpoint `m-s-live-gpu`
        //  - assign #1: strict 80GB A100 `m-s-a100-probe-bad` (probe fails -> MUST NOT unassign or fallback 40GB)
        //  - assign #2: termination-cancel GPU `m-s-term-preserve` (cancelled while terminating -> MUST persist, ZERO unassign)
        let seedState: [String: Any] = [
            "queue": [
                ["type": "ok", "endpoint": "m-s-a100-probe-bad"],
                ["type": "ghost_cancel_sleep", "endpoint": "m-s-term-preserve", "sleep": 4.0]
            ],
            "assignments": [
                ["endpoint": "m-s-live-gpu", "accelerator": "A100"],
                ["endpoint": "m-s-cross-acct-b", "accelerator": "T4"]
            ]
        ]
        try AtomicFileStore.writeAtomically(try JSONSerialization.data(withJSONObject: seedState), to: serverStatePath, permissions: 0o600)

        // 1. UserReleaseToken endpoint mismatch MUST fail closed with zero unassigns
        let wrongToken = UserReleaseToken(source: .stopConfirmationSheet, endpoint: "m-s-other-gpu")
        do {
            _ = try await runner.stopAndVerifySession(accountID: "acct-A", endpoint: "m-s-live-gpu", sessionName: nil, saveToDrive: false, releaseToken: wrongToken)
            Issue.record("Expected release_token_endpoint_mismatch")
        } catch let err as ComputeBackendError {
            #expect(err == .backendFailure(code: "release_token_endpoint_mismatch"))
        }

        // 2. Strict 80GB A100 probe parse failure / non-zero exit MUST preserve GPU (unassign == 0) & NOT fall back to 40GB
        try AtomicFileStore.writeAtomically(Data("1".utf8), to: probeBadFlag, permissions: 0o600)
        let a100Preserved = try await runner.allocateSession(
            request: ComputeAllocationRequest(accountID: "acct-A", sessionName: "strict-80-bad-probe", accelerator: .a100, requestHighMem: true, require80GB: true)
        )
        #expect(a100Preserved.endpoint == "m-s-a100-probe-bad")
        #expect(a100Preserved.measuredVRAMGB == ColabAccelerator.a100.usableVRAMGiB, "Probe parse failure must preserve instance at usableVRAMGiB (79.3), never fallback 40GB")

        // 3. ColabSlotCoordinator.removeAccount MUST fail closed when active lease OR active colab-state.json exists
        let stateURLA = try await coordinator.accountStateFileURL(for: "acct-A")
        #expect(FileManager.default.fileExists(atPath: stateURLA.path))
        do {
            try await coordinator.removeAccount(accountID: "acct-A")
            Issue.record("Expected removeAccount to block when colab-state.json has active managed session")
        } catch let err as ComputeBackendError {
            #expect(err == .backendFailure(code: "account_has_active_session"))
        }
        #expect(FileManager.default.fileExists(atPath: stateURLA.path), "Blocked removeAccount must never delete colab-state.json")

        let leaseB = ActiveRunLease(accountID: "acct-B", endpoint: "m-s-cross-acct-b", sessionName: "sess-b", accelerator: .t4, localPort: 8000, recipe: .llm)
        do {
            try await coordinator.removeAccount(accountID: "acct-B", activeLease: leaseB)
            Issue.record("Expected removeAccount to block when activeLease matches target account")
        } catch let err as ComputeBackendError {
            #expect(err == .backendFailure(code: "account_has_active_session"))
        }

        // 4. Cross-account restart recovery via `recoverManagedSession(for: leaseB)` while `acct-A` is active
        let recoveredB = try #require(try await runner.recoverManagedSession(for: leaseB))
        #expect(recoveredB.accountID == "acct-B")
        #expect(recoveredB.endpoint == "m-s-cross-acct-b")
        #expect(recoveredB.sessionName == "sess-b")
        #expect(recoveredB.origin == .managedByHimalaya)
        let stateURLB = try await coordinator.accountStateFileURL(for: "acct-B")
        let stateB = try #require(try JSONSerialization.jsonObject(with: try AtomicFileStore.readData(at: stateURLB)) as? [String: Any])
        #expect((stateB["sess-b"] as? [String: Any])?["endpoint"] as? String == "m-s-cross-acct-b")

        // 5. Mid-allocation cancellation when `isAppTerminating == true`: ZERO unassigns AND endpoint persisted for restart!
        let allocTask = Task {
            try await runner.allocateSession(
                request: ComputeAllocationRequest(accountID: "acct-A", sessionName: "term-grab", accelerator: .l4, requestHighMem: false, require80GB: false)
            )
        }
        let deadline = Date().addingTimeInterval(5.0)
        var createdTermGPU = false
        while Date() < deadline {
            if let data = try? AtomicFileStore.readData(at: serverStatePath),
               let srv = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let assigns = srv["assignments"] as? [[String: Any]],
               assigns.contains(where: { ($0["endpoint"] as? String) == "m-s-term-preserve" })
            {
                createdTermGPU = true
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(createdTermGPU)
        runner.markAppTerminating()
        #expect(runner.isAppTerminating == true)
        allocTask.cancel()
        do {
            _ = try await allocTask.value
            Issue.record("Expected cancelled")
        } catch let err as ComputeBackendError {
            #expect(err == .cancelled)
        }

        // 6. stopAndVerifySession(releaseToken:) when `isAppTerminating == true` MUST execute ZERO unassigns!
        let validToken = UserReleaseToken(source: .stopConfirmationSheet, endpoint: "m-s-live-gpu")
        let stopRes = try await runner.stopAndVerifySession(accountID: "acct-A", endpoint: "m-s-live-gpu", sessionName: nil, saveToDrive: false, releaseToken: validToken)
        #expect(stopRes.verifiedStopped == false)

        // Verify ZERO `unassign` events were ever sent to the backend across all Phase 0 tests!
        let logText = (try? String(decoding: AtomicFileStore.readData(at: workerLogPath), as: UTF8.self)) ?? ""
        let unassignEvents = logText.components(separatedBy: .newlines).filter { $0.contains(#""event": "unassign""#) || $0.contains(#""event":"unassign""#) }
        #expect(unassignEvents.isEmpty, "Phase 0 invariant violated: unassign count must be 0, found \(unassignEvents)")

        // Verify `m-s-term-preserve` is STILL alive on server AND persisted in `colab-state.json` for restart reattach!
        let srvFinal = try #require(try JSONSerialization.jsonObject(with: try AtomicFileStore.readData(at: serverStatePath)) as? [String: Any])
        let finalEndpoints = ((srvFinal["assignments"] as? [[String: Any]]) ?? []).compactMap { $0["endpoint"] as? String }
        #expect(finalEndpoints.contains("m-s-live-gpu"))
        #expect(finalEndpoints.contains("m-s-a100-probe-bad"))
        #expect(finalEndpoints.contains("m-s-term-preserve"))
        let stateAFinal = try #require(try JSONSerialization.jsonObject(with: try AtomicFileStore.readData(at: stateURLA)) as? [String: Any])
        #expect((stateAFinal["term-grab"] as? [String: Any])?["endpoint"] as? String == "m-s-term-preserve")
    }

    // MARK: - 32. Phase 1 & 3 Infra: `verifyEndpointAbsentTwice`, Proxy Preflight, Exit 4 Keyring Isolation, Tight 404, Worker Pool Reset & HF Cache Clear

    @Test("32. Phase 1 & 3: verifyEndpointAbsentTwice double-confirms vs inconclusive, 500ms proxy preflight fails fast, keyring exit 4 maps .keyringUnavailable, bare 404 is not .sessionLost404, and HF secret mutation clears catalog cache")
    func phase1VerifyAbsentTwiceProxyPreflightAndHFCacheClear() async throws {
        let dir = try makeTempDir("phase1-ha-contracts")
        defer { try? FileManager.default.removeItem(at: dir) }

        let py = try python3URL()
        let fakeHome = dir.appendingPathComponent("home", isDirectory: true)
        let appSupportRoot = dir.appendingPathComponent("app-support", isDirectory: true)
        let siteDir = dir.appendingPathComponent("site", isDirectory: true)
        let keyringFile = dir.appendingPathComponent("keyring.json")
        let sessionsModeFile = dir.appendingPathComponent("sessions-mode.txt")
        let sessionsCounterFile = dir.appendingPathComponent("sessions-count.txt")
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
            import os, sys
            args = sys.argv[1:]
            if "sessions" in args:
                cnt = 0
                if os.path.exists("\(sessionsCounterFile.path)"):
                    cnt = int(open("\(sessionsCounterFile.path)").read().strip() or "0")
                cnt += 1
                open("\(sessionsCounterFile.path)", "w").write(str(cnt))
                mode = open("\(sessionsModeFile.path)").read().strip() if os.path.exists("\(sessionsModeFile.path)") else "present"
                if mode == "present":
                    print("[s1] m-s-check-1 | Hardware: L4 | Shape: Standard | Variant: GPU")
                    sys.exit(0)
                if mode == "absent_then_present":
                    if cnt >= 2:
                        print("[s1] m-s-check-1 | Hardware: L4 | Shape: Standard | Variant: GPU")
                    else:
                        print("No active sessions")
                    sys.exit(0)
                if mode == "absent_then_net_err":
                    if cnt >= 2:
                        sys.stderr.write("ProxyError: cannot connect to proxy\\n")
                        sys.exit(1)
                    print("No active sessions")
                    sys.exit(0)
                if mode == "gone_twice":
                    print("No active sessions")
                    sys.exit(0)
            sys.exit(2)
            """,
            at: fakeColab
        )
        try installFakeColabCLIBridge(in: siteDir, delegatingTo: fakeColab)

        let paths = AppSupportPaths(rootURL: appSupportRoot)
        try paths.ensureBaseDirectories()
        let regJSON = #"{"schemaVersion":1,"accounts":[{"id":"acct-A","email":"a@example.com","isActive":true,"isExpired":false}]}"#
        try AtomicFileStore.writeAtomically(
            Data(regJSON.utf8),
            to: paths.computeAccountsDirectoryURL.appendingPathComponent("accounts.json"),
            permissions: 0o600
        )

        let proxyModeBox = OSAllocatedUnfairLock<ProxyConfig>(initialState: ProxyConfig(routingMode: .direct))
        let baseEnv: [String: String] = [
            "PATH": "/usr/bin:/bin",
            "PYTHONPATH": siteDir.path,
            "FAKE_KEYRING_PATH": keyringFile.path
        ]
        let snapshot = ColabToolchainSnapshot(colabExecutableURL: fakeColab, cliPythonURL: py, pySocksAvailable: true, cloudflaredURL: nil)
        let coordinator = ColabSlotCoordinator(
            paths: paths,
            proxyConfigProvider: { proxyModeBox.withLock { $0 } },
            toolchainProvider: { snapshot },
            baseEnvironmentProvider: { baseEnv },
            homeDirectoryURL: fakeHome,
            logCenter: nil
        )
        let runner = ColabCLIRunner(
            paths: paths,
            slotCoordinator: coordinator,
            secretStore: ComputeSecretStore(paths: paths),
            proxyConfigProvider: { proxyModeBox.withLock { $0 } },
            toolchainProvider: { snapshot },
            baseEnvironmentProvider: { baseEnv },
            homeDirectoryURL: fakeHome,
            endpointAbsenceRecheckDelay: .milliseconds(20),
            logCenter: nil
        )

        // 1. verifyEndpointAbsentTwice: present -> .present
        try AtomicFileStore.writeAtomically(Data("present".utf8), to: sessionsModeFile, permissions: 0o600)
        try AtomicFileStore.writeAtomically(Data("0".utf8), to: sessionsCounterFile, permissions: 0o600)
        #expect(await runner.verifyEndpointAbsentTwice(accountID: "acct-A", endpoint: "m-s-check-1") == .present)

        // 2. verifyEndpointAbsentTwice: absent on check 1, present on check 2 -> .present (NO false .confirmedGone!)
        try AtomicFileStore.writeAtomically(Data("absent_then_present".utf8), to: sessionsModeFile, permissions: 0o600)
        try AtomicFileStore.writeAtomically(Data("0".utf8), to: sessionsCounterFile, permissions: 0o600)
        #expect(await runner.verifyEndpointAbsentTwice(accountID: "acct-A", endpoint: "m-s-check-1") == .present)

        // 3. verifyEndpointAbsentTwice: absent on check 1, network error on check 2 -> .inconclusive
        try AtomicFileStore.writeAtomically(Data("absent_then_net_err".utf8), to: sessionsModeFile, permissions: 0o600)
        try AtomicFileStore.writeAtomically(Data("0".utf8), to: sessionsCounterFile, permissions: 0o600)
        let incRes = await runner.verifyEndpointAbsentTwice(accountID: "acct-A", endpoint: "m-s-check-1")
        if case .inconclusive = incRes { } else { Issue.record("Expected .inconclusive on network failure, got \(incRes)") }

        // 4. verifyEndpointAbsentTwice: absent on BOTH clean checks -> .confirmedGone
        try AtomicFileStore.writeAtomically(Data("gone_twice".utf8), to: sessionsModeFile, permissions: 0o600)
        try AtomicFileStore.writeAtomically(Data("0".utf8), to: sessionsCounterFile, permissions: 0o600)
        #expect(await runner.verifyEndpointAbsentTwice(accountID: "acct-A", endpoint: "m-s-check-1") == .confirmedGone)
        let callCount = Int(String(decoding: try AtomicFileStore.readData(at: sessionsCounterFile), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
        #expect(callCount == 2)

        // 5. Keyring exit 4 in sendKernelHeartbeat maps strictly to `.keyringUnavailable` (NEVER `.proxyGuardBlockedAssign` or `.sessionLost404`)
        try AtomicFileStore.writeAtomically(try JSONEncoder().encode(["google-colab-cli::oauth_token": tokenA]), to: keyringFile, permissions: 0o600)
        await #expect(throws: ComputeBackendError.keyringUnavailable) {
            _ = try await runner.sendKernelHeartbeat(accountID: "acct-A", sessionName: "s1", endpoint: "m-s-check-1")
        }

        // 6. Tightened 404 matcher: bare numbers ("pid 404", "read 404 bytes") NEVER trigger `.sessionLost404`
        #expect(ColabSlotCoordinator.mapCLIError(stdout: "", stderr: "worker exited pid 404 after 404 bytes", exitCode: 1) != .sessionLost404)
        #expect(ColabSlotCoordinator.mapCLIError(stdout: "", stderr: "HTTP 404 Not Found for /tun/m/m-s-123", exitCode: 1) == .sessionLost404)

        // 7. 500ms loopback external proxy TCP preflight in openLocalTunnel fails fast (<3s) with `.proxyOffline`,
        // while non-loopback WAN/DNS proxy hosts bypass the 500ms loopback check (no false-positive `.proxyOffline` on >500ms WAN RTT or bare CI runners without TUN).
        #expect(ColabCLIRunner.isLoopbackProxyHost("127.0.0.1") == true)
        #expect(ColabCLIRunner.isLoopbackProxyHost("localhost") == true)
        #expect(ColabCLIRunner.isLoopbackProxyHost("::1") == true)
        #expect(ColabCLIRunner.isLoopbackProxyHost("[::1]") == true)
        #expect(ColabCLIRunner.isLoopbackProxyHost("203.0.113.45") == false)
        #expect(ColabCLIRunner.isLoopbackProxyHost("proxy.corp.example") == false)
        let closedPort = try reserveFreeLoopbackPort()
        proxyModeBox.withLock { $0 = ProxyConfig(routingMode: .externalProxy, portMode: .mixed, host: "127.0.0.1", mixedPort: closedPort) }
        let startInstant = ContinuousClock.now
        let localPort = try reserveFreeLoopbackPort()
        await #expect(throws: ComputeBackendError.proxyOffline) {
            _ = try await runner.openLocalTunnel(accountID: "acct-A", sessionName: "s1", endpoint: "m-s-check-1", localPort: localPort, remotePort: 8000)
        }
        #expect(ContinuousClock.now - startInstant < .seconds(3), "Proxy TCP preflight must fail fast instead of waiting 25s grace")

        // 8. LiveComputeBackendService.saveSecret/removeSecret(.huggingFace) clears HuggingFaceCatalogClient cache!
        proxyModeBox.withLock { $0 = ProxyConfig(routingMode: .direct) }
        let fetchCountLock = OSAllocatedUnfairLock<Int>(initialState: 0)
        let hfClient = HuggingFaceCatalogClient(httpTransport: { request, _, _, _, _ in
            let path = request.url?.path ?? ""
            if path.contains("/api/models/org/cache-test") {
                fetchCountLock.withLock { $0 += 1 }
                let body = #"{"id":"org/cache-test","gated":false,"siblings":[{"rfilename":"m-Q4_K_M.gguf","size":4294967296}]}"#
                return HTTPByteResponse(statusCode: 200, etag: nil, data: Data(body.utf8))
            }
            return HTTPByteResponse(statusCode: 404, etag: nil, data: Data())
        })
        let service = LiveComputeBackendService(
            proxyConfigProvider: { ProxyConfig(routingMode: .direct) },
            logCenter: nil,
            appSupportPaths: paths,
            secretStore: ComputeSecretStore(paths: paths),
            hfCatalogClient: hfClient,
            slotCoordinator: coordinator,
            cliRunner: runner,
            homeDirectoryURL: fakeHome,
            baseEnvironmentProvider: { baseEnv }
        )
        _ = try await service.fetchHFModelMetadata(repoID: "org/cache-test")
        _ = try await service.fetchHFModelMetadata(repoID: "org/cache-test")
        #expect(fetchCountLock.withLock { $0 } == 1, "Second fetch should hit HF cache")
        _ = try await service.saveSecret(kind: .huggingFace, value: "hf_newtoken123456")
        _ = try await service.fetchHFModelMetadata(repoID: "org/cache-test")
        #expect(fetchCountLock.withLock { $0 } == 2, "saveSecret(.huggingFace) MUST call hfCatalogClient.clearCache()")
        try await service.removeSecret(kind: .huggingFace)
        _ = try await service.fetchHFModelMetadata(repoID: "org/cache-test")
        #expect(fetchCountLock.withLock { $0 } == 3, "removeSecret(.huggingFace) MUST call hfCatalogClient.clearCache()")
    }

    // MARK: - 33. Phase 2 Transactional `swapd.py` Real Python Fault-Injection Sandbox & Detached Polling / Reconcile / Cancel

    @Test("33. Phase 2: swapd.py real Python sandbox verifies resumable .part.<idx> download, epoch preemption under flock, PID-reuse protection, automatic rollback on post-stop crash, explicit quant lock, and Swift detached bootstrap/reconcile/cancel")
    func phase2SwapdFaultInjectionAndDetachedReconcile() async throws {
        let dir = try makeTempDir("phase2-swapd")
        defer { try? FileManager.default.removeItem(at: dir) }

        let py = try python3URL()
        var cfg = ComputeDraftConfig.defaultConfig(for: .llm)
        cfg.accelerator = .l4
        cfg.modelID = "qwen25-7b"
        cfg.quantization = .q4_K_M
        cfg.localPort = try reserveFreeLoopbackPort()

        let swapdSrc = ColabCLIRunner.buildRemoteWorkloadScript(
            prelude: "_himalaya_env = {}",
            config: cfg,
            maxRunMinutes: 0,
            measuredVRAMGB: 22.5,
            preserveWatchdogDeadline: true
        )
        #expect(swapdSrc.contains("IDLE_TIMEOUT_S = 0"))
        #expect(swapdSrc.contains("MAX_RUN_SECONDS = 0"))
        #expect(swapdSrc.contains("fcntl.flock"))
        #expect(swapdSrc.contains("_rollback_previous_server"))
        #expect(swapdSrc.contains("_verify_llm_models_alias"))

        let swapdFile = dir.appendingPathComponent("swapd.py")
        try AtomicFileStore.writeAtomically(Data(swapdSrc.utf8), to: swapdFile, permissions: 0o700)

        let compileCheck = await AsyncProcessRunner.run(executable: py, arguments: ["-m", "py_compile", swapdFile.path], timeout: .seconds(15))
        #expect(compileCheck.exitCode == 0, "swapd.py py_compile failed: \(compileCheck.stderr)")

        // 1. Real Python fault-injection sandbox running swapd.py mechanisms on loopback 127.0.0.1:0
        let sandboxWorkDir = dir.appendingPathComponent("sandbox", isDirectory: true)
        try FileManager.default.createDirectory(at: sandboxWorkDir, withIntermediateDirectories: true)
        let rollbackPort = try reserveFreeLoopbackPort()

        let faultRun = await AsyncProcessRunner.run(
            executable: py,
            arguments: [
                "-c",
                """
                import ast, fcntl, hashlib, http.server, json, os, socket, socketserver, subprocess, sys, threading, time, urllib.request

                swapd_path, work_dir, rb_port_str = sys.argv[1:4]
                rb_port = int(rb_port_str)
                src = open(swapd_path, "r", encoding="utf-8").read()
                tree = ast.parse(src)
                # Load module definitions without invoking `if __name__ == "__main__":`
                body_no_main = [n for n in tree.body if not isinstance(n, ast.If)]
                ns = {"__name__": "swapd_sandbox"}
                exec(compile(ast.Module(body=body_no_main, type_ignores=[]), swapd_path, "exec"), ns, ns)

                state_dir = os.path.join(work_dir, "state")
                proc_root = os.path.join(work_dir, "fake_proc")
                os.makedirs(os.path.join(state_dir, "logs"), exist_ok=True)
                os.makedirs(proc_root, exist_ok=True)
                ns["STATE_DIR"] = state_dir
                ns["PROC_ROOT"] = proc_root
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
                ns["MULTI_RANGE_MIN_BYTES"] = 4096

                # --- Fault 1: Resumable multi-range .part.<idx> download preserves completed/partial chunks across interruption ---
                payload = bytes((i * 37) % 251 for i in range(40000))
                range_log = []
                fail_once = {"shard2": True}
                class _RangeHandler(http.server.BaseHTTPRequestHandler):
                    def log_message(self, *a): pass
                    def do_HEAD(self):
                        self.send_response(200)
                        self.send_header("Accept-Ranges", "bytes")
                        self.send_header("Content-Length", str(len(payload)))
                        self.end_headers()
                    def do_GET(self):
                        rng = self.headers.get("Range", "")
                        range_log.append(rng)
                        assert rng.startswith("bytes="), f"Expected Range header, got {rng}"
                        s_str, e_str = rng[6:].split("-", 1)
                        s, e = int(s_str), int(e_str)
                        chunk = payload[s:e+1]
                        if s == 20000 and fail_once["shard2"]:
                            fail_once["shard2"] = False
                            # Write first 3000 bytes then abruptly truncate connection!
                            self.send_response(206)
                            self.send_header("Content-Range", f"bytes {s}-{e}/{len(payload)}")
                            self.send_header("Content-Length", str(len(chunk)))
                            self.end_headers()
                            self.wfile.write(chunk[:3000])
                            self.wfile.flush()
                            return
                        self.send_response(206)
                        self.send_header("Content-Range", f"bytes {s}-{e}/{len(payload)}")
                        self.send_header("Content-Length", str(len(chunk)))
                        self.end_headers()
                        self.wfile.write(chunk)
                srv = socketserver.ThreadingTCPServer(("127.0.0.1", 0), _RangeHandler)
                srv_port = srv.server_address[1]
                threading.Thread(target=srv.serve_forever, daemon=True).start()
                dest = os.path.join(work_dir, "model.gguf")
                try:
                    failed = False
                    try:
                        ns["_download_file_resumable"](f"http://127.0.0.1:{srv_port}/model.gguf", dest, expected_size=len(payload))
                    except Exception:
                        failed = True
                    assert failed, "First download must fail on injected shard2 truncation"
                    # Crucial anti-wipe assertion: shard .part.2 MUST retain its 3000 bytes (not reset to 0!)
                    assert os.path.isfile(dest + ".part.2") and os.path.getsize(dest + ".part.2") == 3000, f"Shard 2 lost partial progress: {os.path.exists(dest + '.part.2')}"
                    range_log.clear()
                    ns["_download_file_resumable"](f"http://127.0.0.1:{srv_port}/model.gguf", dest, expected_size=len(payload))
                    assert any(r == "bytes=23000-29999" for r in range_log), f"Expected shard2 resume at offset 23000, got {range_log}"
                    assert open(dest, "rb").read() == payload, "Assembled resumable multi-range file mismatch!"
                    for i in range(4):
                        assert not os.path.exists(f"{dest}.part.{i}"), "Shard .part files should be cleaned after assembly"
                finally:
                    srv.shutdown()
                    srv.server_close()

                # --- Fault 2: Explicit quantization lock (never silently downgrade user-explicit Q8_0) ---
                GIB = 1_073_741_824
                class _FakeResp:
                    def __init__(self, obj): self._b = json.dumps(obj).encode()
                    def read(self): return self._b
                    def __enter__(self): return self
                    def __exit__(self, *a): return False
                orig_open = ns["urllib"].request.urlopen
                ns["urllib"].request.urlopen = lambda req, timeout=30: _FakeResp([
                    {"type": "file", "path": "m-Q8_0.gguf", "lfs": {"size": int(18 * GIB)}},
                    {"type": "file", "path": "m-Q4_K_M.gguf", "lfs": {"size": int(9 * GIB)}},
                ])
                try:
                    explicit_files, _, _ = ns["_pick_gguf_files"]("org/m", None, "Q8_0", 12.0, allow_budget_downgrade=False)
                    assert explicit_files == ["m-Q8_0.gguf"], f"Explicit Q8_0 must NEVER silently downgrade, got {explicit_files}"
                    auto_files, _, _ = ns["_pick_gguf_files"]("org/m", None, "auto", 12.0, allow_budget_downgrade=True)
                    assert auto_files == ["m-Q4_K_M.gguf"], f"Auto quant should pick fitting Q4_K_M, got {auto_files}"
                    assert ns["SELECTED_QUANT"] == "Q4_K_M"
                finally:
                    ns["urllib"].request.urlopen = orig_open

                # --- Fault 3: PID-reuse protection + Post-stop crash automatic rollback + per-epoch log preservation ---
                mock_server_py = os.path.join(work_dir, "mock_llm.py")
                open(mock_server_py, "w", encoding="utf-8").write('''
                import http.server, json, os, signal, sys
                port, alias = int(sys.argv[1]), sys.argv[2]
                signal.pthread_sigmask(signal.SIG_UNBLOCK, {signal.SIGTERM})
                class H(http.server.BaseHTTPRequestHandler):
                    def log_message(self, *a): pass
                    def do_GET(self):
                        if self.path == "/health":
                            self.send_response(200); self.end_headers(); self.wfile.write(b"ok")
                        elif self.path == "/v1/models":
                            body = json.dumps({"data": [{"id": alias}]}).encode()
                            self.send_response(200); self.send_header("Content-Type", "application/json"); self.end_headers(); self.wfile.write(body)
                        else:
                            self.send_response(404); self.end_headers()
                s = http.server.HTTPServer(("127.0.0.1", port), H)
                def _stop(_sig, _f): os._exit(0)
                signal.signal(signal.SIGTERM, _stop)
                s.serve_forever()
                ''')
                # Start serving v1 server (epoch 1)
                v1_cmd = [sys.executable, mock_server_py, str(rb_port), "alias-v1"]
                ns["_MY_EPOCH"] = 1
                v1_proc = ns["_spawn_logged_proc"](v1_cmd)
                open(ns["WORKLOAD_PID_FILE"], "w").write(f"{v1_proc.pid}\\n")
                # Wait for v1 /health + /v1/models
                dl = time.monotonic() + 5.0
                while time.monotonic() < dl:
                    if ns["_verify_llm_models_alias"](rb_port, "alias-v1"): break
                    time.sleep(0.05)
                assert ns["_verify_llm_models_alias"](rb_port, "alias-v1"), "v1 mock server failed to start"
                # Write fake /proc/<pid>/stat with starttime=777777
                os.makedirs(os.path.join(proc_root, str(v1_proc.pid)), exist_ok=True)
                stat_fields = ["S"] + ["0"] * 18 + ["777777"]
                open(os.path.join(proc_root, str(v1_proc.pid), "stat"), "w").write(f"{v1_proc.pid} (python) " + " ".join(stat_fields))
                # PID-reuse guard: mismatched starttime MUST NOT kill live v1_proc!
                ns["_stop_process_group_verified"](v1_proc.pid, pgid=os.getpgid(v1_proc.pid), expected_starttime="999999", port=None, grace_s=0.3, wait_timeout_s=1.0, check_gpu_mem=False)
                assert v1_proc.poll() is None, "PID-reuse guard failed: killed process with mismatched starttime!"

                # Record v1 in workload.json as current serving spec
                v1_serving = {
                    "recipe": "llm", "repo": "org/v1", "quant": "Q4_K_M", "alias": "alias-v1",
                    "pid": v1_proc.pid, "pgid": os.getpgid(v1_proc.pid), "starttime": "777777",
                    "port": rb_port, "cmd": v1_cmd, "cwd": None, "env_ld_library_path": None
                }
                ns["_write_workload_state"]("ready", stage="healthChecking", progress=1.0, serving=v1_serving)

                # Epoch 2 swap stops v1 cleanly, starts a crashing v2 candidate (simulating OOM exit 137), and auto-rolls back to v1!
                open(ns["SWAP_EPOCH_FILE"], "w").write("2\\n")
                ns["PORT"] = rb_port
                ns["RECIPE"] = "llm"
                ns["MODEL_ALIAS"] = "alias-v2"
                ns["_OLD_SERVER_STOPPED"] = False
                ns["_probe_remote_vram_and_tune"] = lambda: None
                ns["_install_watchdog"] = lambda: None
                def _crashing_v2():
                    ns["_stop_old_and_prepare_start"]()
                    # Verify v1 is dead and port is free before v2 starts
                    assert not ns["_is_pid_alive"](v1_proc.pid), "Old v1 server should be dead before starting v2"
                    return ns["_spawn_logged_proc"]([sys.executable, "-c", "import sys; sys.stderr.write('CUDA out of memory\\\\n'); sys.exit(137)"])
                ns["_start_recipe"] = _crashing_v2
                rc = ns["_main"](["--daemon", "--epoch", "2"])
                assert rc == 1, f"Expected epoch 2 swap to return 1 after OOM crash, got {rc}"
                wl = json.load(open(ns["WORKLOAD_JSON_FILE"]))
                try:
                    assert wl["epoch"] == 2
                    assert wl["phase"] == "failed"
                    rb_log_path = os.path.join(ns["LOGS_DIR"], "workload-epoch-2-rollback.log")
                    rb_log = open(rb_log_path).read() if os.path.isfile(rb_log_path) else "<missing>"
                    assert wl["rolled_back"] is True, f"Expected rolled_back=True in workload.json, got {wl}; rb_log={rb_log!r}"
                    assert wl["serving"]["alias"] == "alias-v1", f"Expected serving restored to alias-v1, got {wl}"
                    assert "server_start_oom" in (wl["error"] or ""), f"Expected OOM error code, got {wl['error']}"
                    assert ns["_verify_llm_models_alias"](rb_port, "alias-v1"), "Rolled-back v1 server must be live on /v1/models!"
                    # Verify per-epoch log rotation preserved epoch 1 & epoch 2 logs separately
                    assert os.path.isfile(os.path.join(ns["LOGS_DIR"], "workload-epoch-1.log"))
                    assert os.path.isfile(os.path.join(ns["LOGS_DIR"], "workload-epoch-2.log"))
                    assert os.path.isfile(os.path.join(ns["LOGS_DIR"], "workload-epoch-2-rollback.log"))
                finally:
                    srv_obj = wl.get("serving") if isinstance(wl.get("serving"), dict) else {}
                    rb_pid = srv_obj.get("pid")
                    if rb_pid:
                        ns["_stop_process_group_verified"](rb_pid, pgid=srv_obj.get("pgid"), port=rb_port, grace_s=0.5, wait_timeout_s=3.0, check_gpu_mem=False)

                # --- Fault 4: Epoch preemption under flock (stale epoch 3 exits cleanly without touching epoch 4's workload.json) ---
                open(ns["SWAP_EPOCH_FILE"], "w").write("4\\n")
                ns["_MY_EPOCH"] = 3
                preempted = False
                try:
                    ns["_acquire_swap_lock"](3)
                except ns["_SwapPreemptedError"]:
                    preempted = True
                assert preempted, "Stale epoch 3 must abort with _SwapPreemptedError when swap.epoch is 4"

                print("SWAPD_FAULT_INJECTION_ALL_OK")
                """,
                swapdFile.path,
                sandboxWorkDir.path,
                "\(rollbackPort)"
            ],
            timeout: .seconds(30)
        )
        #expect(faultRun.exitCode == 0, "swapd fault injection failed:\nstderr: \(faultRun.stderr)\nstdout: \(faultRun.stdout)")
        #expect(faultRun.stdout.contains("SWAPD_FAULT_INJECTION_ALL_OK"))

        // 2. End-to-end Swift `bootstrapWorkload` detached launch + polling + `reconcileRemoteWorkload` + `requestCancelRemoteSwap`
        let fakeHome = dir.appendingPathComponent("home", isDirectory: true)
        let appSupportRoot = dir.appendingPathComponent("app-support", isDirectory: true)
        let siteDir = dir.appendingPathComponent("site", isDirectory: true)
        let keyringFile = dir.appendingPathComponent("keyring.json")
        let pollStepFile = dir.appendingPathComponent("poll-step.txt")
        let cancelCalledFile = dir.appendingPathComponent("cancel-called.txt")
        try FileManager.default.createDirectory(at: fakeHome, withIntermediateDirectories: true)
        try installFakeKeyringModule(in: siteDir)

        let tokenA = #"{"token":"acc-A","refresh_token":"rt-A","client_id":"cid"}"#
        try AtomicFileStore.writeAtomically(
            try JSONEncoder().encode(["google-colab-cli::oauth_token": tokenA, "dev.himalaya.colab.slot::acct-A": tokenA]),
            to: keyringFile,
            permissions: 0o600
        )

        let fakeColab = dir.appendingPathComponent("colab")
        try writeExecutable(
            """
            #!\(py.path)
            import json, os, sys
            code = sys.stdin.read()
            if "HIMALAYA_SWAPD_LAUNCHED:" in code:
                print('HIMALAYA_SWAPD_LAUNCHED:{"epoch":7,"pid":4242}')
                sys.exit(0)
            if "HIMALAYA_WORKLOAD_STATE:" in code:
                step = 0
                if os.path.exists("\(pollStepFile.path)"):
                    step = int(open("\(pollStepFile.path)").read().strip() or "0")
                step += 1
                open("\(pollStepFile.path)", "w").write(str(step))
                if step == 1:
                    print('HIMALAYA_WORKLOAD_STATE:' + json.dumps({"epoch":7,"phase":"downloading","stage":"pullingModel","progress":0.45,"downloaded_gb":2.1,"total_gb":4.7,"old_server_stopped":False,"rolled_back":False}))
                else:
                    print('HIMALAYA_WORKLOAD_STATE:' + json.dumps({"epoch":7,"phase":"ready","stage":"healthChecking","progress":1.0,"old_server_stopped":True,"rolled_back":False,"is_process_alive":True,"is_healthy":True,"serving":{"recipe":"llm","repo":"org/m","quant":"Q4_K_M","alias":"himalaya-qwen25-7b","pid":5050,"pgid":5050,"starttime":"123","port":8000}}))
                sys.exit(0)
            if "HIMALAYA_SWAP_CANCELLED:" in code:
                open("\(cancelCalledFile.path)", "w").write("cancelled")
                print('HIMALAYA_SWAP_CANCELLED:{"epoch":7}')
                sys.exit(0)
            sys.exit(2)
            """,
            at: fakeColab
        )
        try installFakeColabCLIBridge(in: siteDir, delegatingTo: fakeColab)

        let paths = AppSupportPaths(rootURL: appSupportRoot)
        try paths.ensureBaseDirectories()
        try AtomicFileStore.writeAtomically(
            Data(#"{"schemaVersion":1,"accounts":[{"id":"acct-A","email":"a@example.com","isActive":true,"isExpired":false}]}"#.utf8),
            to: paths.computeAccountsDirectoryURL.appendingPathComponent("accounts.json"),
            permissions: 0o600
        )
        let baseEnv: [String: String] = ["PATH": "/usr/bin:/bin", "PYTHONPATH": siteDir.path, "FAKE_KEYRING_PATH": keyringFile.path]
        let snapshot = ColabToolchainSnapshot(colabExecutableURL: fakeColab, cliPythonURL: py, pySocksAvailable: true, cloudflaredURL: nil)
        let coordinator = ColabSlotCoordinator(paths: paths, proxyConfigProvider: { ProxyConfig(routingMode: .direct) }, toolchainProvider: { snapshot }, baseEnvironmentProvider: { baseEnv }, homeDirectoryURL: fakeHome, logCenter: nil)
        let runner = ColabCLIRunner(paths: paths, slotCoordinator: coordinator, secretStore: ComputeSecretStore(paths: paths), proxyConfigProvider: { ProxyConfig(routingMode: .direct) }, toolchainProvider: { snapshot }, baseEnvironmentProvider: { baseEnv }, homeDirectoryURL: fakeHome, workloadPollInterval: .milliseconds(50), workloadIdleTimeout: .seconds(10), logCenter: nil)

        let progressBox = OSAllocatedUnfairLock<[ComputeWorkloadProgress]>(initialState: [])
        try await runner.bootstrapWorkload(accountID: "acct-A", sessionName: "detached-sess", config: cfg, preserveWatchdogDeadline: true) { p in
            progressBox.withLock { $0.append(p) }
        }
        let seen = progressBox.withLock { $0 }
        let sawMidProgress = seen.contains { p in p.stage == .pullingModel && abs(p.fractionCompleted - 0.45) < 0.01 }
        #expect(sawMidProgress)
        let lastProgress = seen.last
        #expect(lastProgress?.stage == .healthChecking)
        #expect(lastProgress?.fractionCompleted == 1.0)
        #expect(lastProgress?.oldServerStopped == true)

        let reconciled = try #require(try await runner.reconcileRemoteWorkload(accountID: "acct-A", endpoint: "m-s-det-1", sessionName: "detached-sess"))
        #expect(reconciled.epoch == 7)
        #expect(reconciled.phase == "ready")
        #expect(reconciled.isHealthy == true)
        #expect(reconciled.serving?.alias == "himalaya-qwen25-7b")
        let target = ComputeModelSwapTarget(recipe: .llm, modelID: "qwen25-7b", quantization: .q4_K_M)
        #expect(reconciled.toModelSwapReconcileOutcome(target: target, previousConfig: cfg) == .targetLive(target))

        try await runner.requestCancelRemoteSwap(accountID: "acct-A", endpoint: "m-s-det-1", sessionName: "detached-sess")
        #expect(FileManager.default.fileExists(atPath: cancelCalledFile.path))
    }

    @Test("34. Carbon Audit: swapd post-stop cancel failed rollback clears dead serving PID, disk reclaim sweeps stale .part.<idx> shards, driveMountBridge seals prune_session, and listServerSessions isolates colab-state.json")
    func carbonAuditSwapdCancelRollbackDiskShardsDriveSealAndReadonlySessions() async throws {
        let dir = try makeTempDir("carbon-audit-infra")
        defer { try? FileManager.default.removeItem(at: dir) }

        let py = try python3URL()
        var cfg = ComputeDraftConfig.defaultConfig(for: .llm)
        cfg.modelID = "qwen25-7b"
        cfg.quantization = .q4_K_M
        cfg.localPort = try reserveFreeLoopbackPort()

        let swapdSrc = ColabCLIRunner.buildRemoteWorkloadScript(
            prelude: "_himalaya_env = {}",
            config: cfg,
            maxRunMinutes: 0,
            measuredVRAMGB: 22.5,
            preserveWatchdogDeadline: true
        )
        let swapdFile = dir.appendingPathComponent("swapd.py")
        try AtomicFileStore.writeAtomically(Data(swapdSrc.utf8), to: swapdFile, permissions: 0o700)

        let driveBridgeFile = dir.appendingPathComponent("drive_mount_bridge.py")
        try AtomicFileStore.writeAtomically(Data(ColabPythonBridgeScripts.driveMountBridge.utf8), to: driveBridgeFile, permissions: 0o700)

        let sandboxDir = dir.appendingPathComponent("sandbox", isDirectory: true)
        try FileManager.default.createDirectory(at: sandboxDir, withIntermediateDirectories: true)

        // 1-3. Python sandbox verification: swapd post-stop cancel rollback failure clears dead serving PID;
        // disk reclaim deletes stale `.part.<idx>` shards while preserving active target `.part.<idx>`;
        // driveMountBridge `_seal_prune_session()` seals `colab_cli.common.State.prune_session`.
        let pyCheck = await AsyncProcessRunner.run(
            executable: py,
            arguments: [
                "-c",
                """
                import ast, json, os, shutil, sys, time, types

                swapd_path, drive_bridge_path, work_dir = sys.argv[1:4]
                src = open(swapd_path, "r", encoding="utf-8").read()
                tree = ast.parse(src)
                body_no_main = [n for n in tree.body if not isinstance(n, ast.If)]
                ns = {"__name__": "swapd_carbon_sandbox"}
                exec(compile(ast.Module(body=body_no_main, type_ignores=[]), swapd_path, "exec"), ns, ns)

                state_dir = os.path.join(work_dir, "state")
                os.makedirs(os.path.join(state_dir, "logs"), exist_ok=True)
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

                # (A) Seed workload.json with an active serving PID, simulate `_OLD_SERVER_STOPPED = True`
                # and a cancel where `_rollback_previous_server` fails (`restored = None`).
                # `serving` in workload.json MUST be cleared to `None`, NEVER left pointing at dead PID 99991!
                open(ns["SWAP_EPOCH_FILE"], "w", encoding="utf-8").write("9\\n")
                ns["_write_workload_state"]("ready", stage="healthChecking", progress=1.0, serving={"recipe": "llm", "alias": "himalaya-old", "pid": 99991})
                assert json.load(open(ns["WORKLOAD_JSON_FILE"], "r", encoding="utf-8"))["serving"]["pid"] == 99991

                ns["_PREV_SERVING_SPEC"] = {"recipe": "llm", "cmd": ["/nonexistent/dead_llama_server"], "port": 8000}
                ns["_probe_remote_vram_and_tune"] = lambda: None
                ns["_install_watchdog"] = lambda: None
                def _cancel_mid_start():
                    ns["_OLD_SERVER_STOPPED"] = True
                    open(ns["SWAP_CANCEL_FILE"], "w", encoding="utf-8").write("9\\n")
                    ns["_check_epoch_or_cancel"]()
                ns["_start_recipe"] = _cancel_mid_start
                rc = ns["_main"](["--daemon", "--epoch", "9"])
                assert rc == 0, f"Cancelled swapd must exit 0, got {rc}"
                cancelled_doc = json.load(open(ns["WORKLOAD_JSON_FILE"], "r", encoding="utf-8"))
                assert cancelled_doc["phase"] == "cancelled", f"Unexpected phase: {cancelled_doc}"
                assert cancelled_doc["rolled_back"] is False, f"Rollback failed so rolled_back must be False: {cancelled_doc}"
                assert cancelled_doc["serving"] is None, f"Dead old serving PID MUST be cleared to None when rollback fails! Got: {cancelled_doc}"

                # (B) Disk space reclamation sweeps abandoned multi-range `.gguf.part.<idx>` shards while
                # protecting active target `.gguf.part.<idx>` shards and unrelated `.json.part.0` files.
                models_dir = os.path.join(work_dir, "models")
                os.makedirs(models_dir, exist_ok=True)
                stale_shards = [os.path.join(models_dir, f"OldModel-Q8_0.gguf.part.{i}") for i in range(4)]
                keep_shards = [os.path.join(models_dir, f"TargetModel-Q4_K_M.gguf.part.{i}") for i in range(4)]
                unrelated_file = os.path.join(models_dir, "metadata.json.part.0")
                for idx, p in enumerate(stale_shards + keep_shards + [unrelated_file]):
                    with open(p, "wb") as fh:
                        fh.write(b"x" * 2048)
                    os.utime(p, (1_700_000_000 + idx, 1_700_000_000 + idx))

                orig_du = shutil.disk_usage
                def _fake_disk_usage(path):
                    # Count remaining stale shard bytes: only report enough free space once all 4 stale shards are reclaimed!
                    rem_stale = sum(1 for p in stale_shards if os.path.exists(p))
                    free_b = 10_000 - (rem_stale * 2048)
                    return os.statvfs_result((0, 0, 0, 0, 0, 0, 0, 0, 0, 0)) if False else type("DU", (), {"total": 20_000, "used": 20_000 - free_b, "free": free_b})()
                ns["shutil"].disk_usage = _fake_disk_usage
                try:
                    ns["_reclaim_disk_space_if_needed"](
                        models_dir,
                        ["TargetModel-Q4_K_M.gguf"],
                        (".gguf", ".part"),
                        missing_bytes=5_000,
                        stage_fraction=0.3,
                        safety_margin_bytes=4_000,
                    )
                finally:
                    ns["shutil"].disk_usage = orig_du

                for p in stale_shards:
                    assert not os.path.exists(p), f"Stale multi-range shard was NOT reclaimed: {p}"
                for p in keep_shards:
                    assert os.path.exists(p), f"Active target multi-range shard was wrongly deleted: {p}"
                assert os.path.exists(unrelated_file), "Unrelated non-model file must not be deleted"

                # (C) driveMountBridge compiles cleanly and `_seal_prune_session()` seals `colab_cli.common.State.prune_session`!
                d_src = open(drive_bridge_path, "r", encoding="utf-8").read()
                d_tree = ast.parse(d_src)
                d_body = [n for n in d_tree.body if not isinstance(n, ast.If)]
                fake_pkg = types.ModuleType("colab_cli")
                fake_common = types.ModuleType("colab_cli.common")
                pruned_calls = []
                class _FakeState:
                    def prune_session(self, name):
                        pruned_calls.append(name)
                fake_common.State = _FakeState
                fake_common.state = _FakeState()
                sys.modules["colab_cli"] = fake_pkg
                sys.modules["colab_cli.common"] = fake_common
                d_ns = {"__name__": "drive_bridge_sandbox"}
                exec(compile(ast.Module(body=d_body, type_ignores=[]), drive_bridge_path, "exec"), d_ns, d_ns)
                d_ns["_seal_prune_session"]()
                fake_common.state.prune_session("precious-session")
                _FakeState().prune_session("precious-session-2")
                assert pruned_calls == [], f"driveMountBridge failed to seal State.prune_session: {pruned_calls}"
                print("CARBON_SANDBOX_OK")
                """,
                swapdFile.path,
                driveBridgeFile.path,
                sandboxDir.path
            ],
            timeout: .seconds(20)
        )
        #expect(pyCheck.exitCode == 0, "Carbon sandbox failed (rc=\(pyCheck.exitCode)): stdout=\(pyCheck.stdout)\nstderr=\(pyCheck.stderr)")
        #expect(pyCheck.stdout.contains("CARBON_SANDBOX_OK"))

        // 4. `listServerSessions` CLI fallback passes an isolated snapshot copy to `colab --config <tmp> sessions`,
        // so even if `colab sessions` destructively truncates/prunes `--config`, authoritative `colab-state.json` stays intact!
        let fakeHome = dir.appendingPathComponent("home", isDirectory: true)
        let appSupportRoot = dir.appendingPathComponent("app-support", isDirectory: true)
        let siteDir = dir.appendingPathComponent("site", isDirectory: true)
        let keyringFile = dir.appendingPathComponent("keyring.json")
        let fakeColab = dir.appendingPathComponent("colab")
        try FileManager.default.createDirectory(at: fakeHome, withIntermediateDirectories: true)
        try installFakeKeyringModule(in: siteDir)
        let tokenRO = #"{"token":"acc-ro","refresh_token":"rt-ro","client_id":"cid"}"#
        try AtomicFileStore.writeAtomically(
            try JSONEncoder().encode([
                "google-colab-cli::oauth_token": tokenRO,
                "dev.himalaya.colab.slot::acct-ro": tokenRO
            ]),
            to: keyringFile,
            permissions: 0o600
        )
        try writeExecutable(
            """
            #!\(py.path)
            import json, os, sys
            args = sys.argv[1:]
            if "sessions" in args:
                cfg_idx = args.index("--config")
                cfg_path = args[cfg_idx + 1]
                # Simulate buggy colab_cli `sync_sessions` wiping local colab-state.json!
                with open(cfg_path, "w", encoding="utf-8") as fh:
                    json.dump({}, fh)
                print("[precious-sess] m-s-keep-99 | Hardware: A100 | Shape: High-RAM | Variant: GPU")
                sys.exit(0)
            sys.exit(2)
            """,
            at: fakeColab
        )
        let paths = AppSupportPaths(rootURL: appSupportRoot)
        try paths.ensureBaseDirectories()
        _ = try paths.ensureComputeAccountDirectory(accountID: "acct-ro")
        let authoritativeStateURL = try paths.computeAccountStateFileURL(accountID: "acct-ro")
        let initialStateJSON = #"{"precious-sess":{"name":"precious-sess","endpoint":"m-s-keep-99","accelerator":"A100"}}"#
        try AtomicFileStore.writeAtomically(Data(initialStateJSON.utf8), to: authoritativeStateURL, permissions: 0o600)
        try AtomicFileStore.writeAtomically(
            Data(#"{"schemaVersion":1,"accounts":[{"id":"acct-ro","email":"ro@example.com","isActive":true,"isExpired":false}]}"#.utf8),
            to: paths.computeAccountsDirectoryURL.appendingPathComponent("accounts.json"),
            permissions: 0o600
        )
        let baseEnv: [String: String] = ["PATH": "/usr/bin:/bin", "PYTHONPATH": siteDir.path, "FAKE_KEYRING_PATH": keyringFile.path]
        let snapshot = ColabToolchainSnapshot(colabExecutableURL: fakeColab, cliPythonURL: py, pySocksAvailable: true, cloudflaredURL: nil)
        let coordinator = ColabSlotCoordinator(paths: paths, proxyConfigProvider: { ProxyConfig(routingMode: .direct) }, toolchainProvider: { snapshot }, baseEnvironmentProvider: { baseEnv }, homeDirectoryURL: fakeHome, logCenter: nil)
        let runner = ColabCLIRunner(paths: paths, slotCoordinator: coordinator, secretStore: ComputeSecretStore(paths: paths), proxyConfigProvider: { ProxyConfig(routingMode: .direct) }, toolchainProvider: { snapshot }, baseEnvironmentProvider: { baseEnv }, homeDirectoryURL: fakeHome, logCenter: nil)

        let sessions = try await runner.listServerSessions(accountID: "acct-ro")
        #expect(sessions.count == 1)
        #expect(sessions.first?.endpoint == "m-s-keep-99")
        #expect(sessions.first?.origin == .managedByHimalaya)
        #expect(sessions.first?.sessionName == "precious-sess")

        let afterRaw = String(decoding: try AtomicFileStore.readData(at: authoritativeStateURL), as: UTF8.self)
        #expect(afterRaw.contains("m-s-keep-99"), "Authoritative colab-state.json MUST remain untouched by colab sessions CLI fallback!")
    }

    // MARK: - 35-38. Phase 1 Multi-Account Dual-Lane Worker Pool & Concurrency Decoupling

    private func installMultiAccountMockColabCLIPackage(in siteDir: URL, serverStatePath: URL, workerLogPath: URL) throws {
        let colabPkg = siteDir.appendingPathComponent("colab_cli", isDirectory: true)
        let googleAuth = siteDir.appendingPathComponent("google/oauth2", isDirectory: true)
        let googleTransport = siteDir.appendingPathComponent("google/auth/transport", isDirectory: true)
        try FileManager.default.createDirectory(at: colabPkg, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: googleAuth, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: googleTransport, withIntermediateDirectories: true)

        try AtomicFileStore.writeAtomically(Data("".utf8), to: colabPkg.appendingPathComponent("__init__.py"), permissions: 0o600)
        try AtomicFileStore.writeAtomically(Data("".utf8), to: siteDir.appendingPathComponent("google/__init__.py"), permissions: 0o600)
        try AtomicFileStore.writeAtomically(Data("".utf8), to: siteDir.appendingPathComponent("google/auth/__init__.py"), permissions: 0o600)
        try AtomicFileStore.writeAtomically(Data("".utf8), to: googleAuth.appendingPathComponent("__init__.py"), permissions: 0o600)
        try AtomicFileStore.writeAtomically(Data("".utf8), to: googleTransport.appendingPathComponent("__init__.py"), permissions: 0o600)

        try AtomicFileStore.writeAtomically(
            Data("""
            import json

            class Credentials:
                def __init__(self, info):
                    self.token = info.get("token", "tok")
                    self.refresh_token = info.get("refresh_token", "rt")
                    self.client_id = info.get("client_id", "cid")
                    self.expired = bool(info.get("expired", False))
                    self._info = dict(info)

                @classmethod
                def from_authorized_user_info(cls, info, scopes=None):
                    return cls(info)

                def refresh(self, _req):
                    self.expired = False
                    self.token = "refreshed-" + self.token

                def to_json(self):
                    d = dict(self._info)
                    d["token"] = self.token
                    d["expired"] = self.expired
                    return json.dumps(d)
            """.utf8),
            to: googleAuth.appendingPathComponent("credentials.py"),
            permissions: 0o600
        )

        try AtomicFileStore.writeAtomically(
            Data("""
            class Request:
                pass

            class AuthorizedSession:
                def __init__(self, creds):
                    self.credentials = creds
            """.utf8),
            to: googleTransport.appendingPathComponent("requests.py"),
            permissions: 0o600
        )

        try AtomicFileStore.writeAtomically(
            Data("""
            def get_status_code(exc):
                resp = getattr(exc, "response", None)
                return getattr(resp, "status_code", None)
            """.utf8),
            to: colabPkg.appendingPathComponent("utils.py"),
            permissions: 0o600
        )

        try AtomicFileStore.writeAtomically(
            Data("""
            import fcntl, json, os, time

            class SessionState:
                def __init__(
                    self,
                    name,
                    token,
                    url,
                    endpoint,
                    token_expires_at=None,
                    variant="DEFAULT",
                    accelerator="NONE",
                    machine_shape="STANDARD",
                    kernel_id=None,
                    session_id=None,
                ):
                    self.name = name
                    self.token = token
                    self.url = url
                    self.endpoint = endpoint
                    self.token_expires_at = token_expires_at
                    self.variant = variant
                    self.accelerator = accelerator
                    self.machine_shape = machine_shape
                    self.kernel_id = kernel_id
                    self.session_id = session_id

                def to_dict(self):
                    exp = self.token_expires_at.isoformat() if hasattr(self.token_expires_at, "isoformat") else self.token_expires_at
                    return {
                        "name": self.name,
                        "token": self.token,
                        "url": self.url,
                        "endpoint": self.endpoint,
                        "token_expires_at": exp,
                        "variant": self.variant,
                        "accelerator": self.accelerator,
                        "machine_shape": self.machine_shape,
                        "kernel_id": self.kernel_id,
                        "session_id": self.session_id,
                    }

            class StateStore:
                def __init__(self, path=None):
                    self.path = path or os.path.expanduser("~/.config/colab-cli/sessions.json")
                    os.makedirs(os.path.dirname(self.path), exist_ok=True)

                def _load(self):
                    if not os.path.exists(self.path):
                        return {}
                    with open(self.path, "r", encoding="utf-8") as fh:
                        txt = fh.read().strip()
                    if not txt:
                        return {}
                    raw = json.loads(txt)
                    return {k: SessionState(**v) for k, v in raw.items()}

                def _save(self, sessions):
                    data = {k: v.to_dict() for k, v in sessions.items()}
                    tmp = f"{self.path}.tmp.{os.getpid()}"
                    with open(tmp, "w", encoding="utf-8") as fh:
                        json.dump(data, fh, indent=2)
                    os.replace(tmp, self.path)

                def add(self, state):
                    hook_path = os.environ.get("MOCK_STATE_ADD_HOOK_PATH")
                    if hook_path and os.path.exists(hook_path):
                        with open(hook_path, "r", encoding="utf-8") as fh:
                            hook = json.load(fh)
                        mode = hook.get("mode")
                        marker = hook.get("marker_path")
                        if marker:
                            with open(marker, "w", encoding="utf-8") as fh:
                                fh.write(str(os.getpid()))
                        if mode == "crash_once":
                            try: os.remove(hook_path)
                            except OSError: pass
                            os._exit(98)
                        if mode == "gate_wait":
                            release = hook.get("release_path")
                            cap = float(hook.get("timeout", 10.0))
                            dl = time.monotonic() + cap
                            while (not release or not os.path.exists(release)) and time.monotonic() < dl:
                                time.sleep(0.02)
                    sessions = self._load()
                    sessions[state.name] = state
                    self._save(sessions)

                def get(self, name):
                    return self._load().get(name)

                def remove(self, name):
                    sessions = self._load()
                    if name in sessions:
                        del sessions[name]
                        self._save(sessions)

                def list(self):
                    return self._load()
            """.utf8),
            to: colabPkg.appendingPathComponent("state.py"),
            permissions: 0o600
        )

        try AtomicFileStore.writeAtomically(
            Data("""
            import fcntl, json, os, time
            from datetime import datetime, timedelta, timezone
            from enum import Enum

            class Accelerator(str, Enum):
                NONE = "NONE"
                G4 = "G4"
                T4 = "T4"
                L4 = "L4"
                A100 = "A100"
                H100 = "H100"

            class Variant(str, Enum):
                DEFAULT = "DEFAULT"
                GPU = "GPU"
                TPU = "TPU"

            class AssignmentVariant(int, Enum):
                DEFAULT = 0
                GPU = 1
                TPU = 2

            class Shape(int, Enum):
                STANDARD = 0
                HIGH_RAM = 1

            HIGH_MEM_ONLY_ACCELERATORS = frozenset({Accelerator.L4})

            def resolve_assign_shape(accelerator, *, high_mem=False):
                if not high_mem or accelerator in HIGH_MEM_ONLY_ACCELERATORS:
                    return None
                return Shape.HIGH_RAM

            class Prod:
                domain = "https://colab.research.google.com"
                api = "https://colab.pa.googleapis.com"

            class RuntimeProxyInfo:
                def __init__(self, token="rt-tok", url="https://rt.example", ttl=3600, expires_at_iso=None):
                    self.token = token
                    self.url = url
                    self.token_expires_in_seconds = ttl
                    self._expires_at_iso = expires_at_iso

                def expires_at(self):
                    if self._expires_at_iso:
                        return datetime.fromisoformat(self._expires_at_iso)
                    return datetime.now(timezone.utc) + timedelta(seconds=self.token_expires_in_seconds)

            class ListedAssignment:
                def __init__(self, endpoint, accelerator, variant=AssignmentVariant.GPU, machine_shape=Shape.STANDARD, token="rt-tok", url="https://rt.example", expires_at_iso=None):
                    self.endpoint = endpoint
                    self.accelerator = Accelerator(accelerator)
                    self.variant = variant
                    self.machine_shape = machine_shape
                    self.runtime_proxy_info = RuntimeProxyInfo(token=token, url=url, expires_at_iso=expires_at_iso)

            class PostAssignmentResponse:
                def __init__(self, endpoint, accelerator, variant=AssignmentVariant.GPU, token="rt-tok", url="https://rt.example"):
                    self.endpoint = endpoint
                    self.accelerator = Accelerator(accelerator)
                    self.variant = variant
                    self.runtime_proxy_info = RuntimeProxyInfo(token=token, url=url)

            class Assignment:
                def __init__(self, endpoint, token="rt-tok", url="https://rt.example"):
                    self.endpoint = endpoint
                    self.runtime_proxy_info = RuntimeProxyInfo(token=token, url=url)

            class GetAssignmentResponse:
                def __init__(self, nbh, token="xsrf-tok"):
                    self.acc = "NONE"
                    self.nbh = str(nbh)
                    self.token = token
                    self.variant = Variant.GPU

            class ConsumptionUserInfo:
                def __init__(self, balance, burn_rate, count):
                    self.paid_compute_units_balance = balance
                    self.consumption_rate_hourly = burn_rate
                    self.assignments_count = count

            class _Resp:
                def __init__(self, status_code, headers=None, text=""):
                    self.status_code = status_code
                    self.headers = headers or {}
                    self.text = text

            class ReadTimeout(Exception):
                pass

            class ColabRequestError(Exception):
                def __init__(self, message, request=None, response=None, response_body=None):
                    super().__init__(message)
                    self.request = request
                    self.response = response
                    self.response_body = response_body

            class TooManyAssignmentsError(Exception):
                pass

            class Client:
                def __init__(self, env, session, logger=None):
                    self.env = env
                    self.session = session
                    self.state_path = "\(serverStatePath.path)"
                    self.lock_path = self.state_path + ".lock"
                    self.log_path = "\(workerLogPath.path)"
                    self.log_lock_path = self.log_path + ".lock"
                    init_hook = os.environ.get("MOCK_CLIENT_INIT_HOOK_PATH")
                    if init_hook and os.path.exists(init_hook):
                        with open(init_hook, "r", encoding="utf-8") as fh:
                            hook = json.load(fh)
                        target_acct = hook.get("target_acct")
                        if not target_acct or target_acct == self._acct_key():
                            marker = hook.get("marker_path")
                            if marker:
                                with open(marker, "w", encoding="utf-8") as fh:
                                    fh.write(str(os.getpid()))
                            release = hook.get("release_path")
                            cap = float(hook.get("timeout", 10.0))
                            dl = time.monotonic() + cap
                            while (not release or not os.path.exists(release)) and time.monotonic() < dl:
                                time.sleep(0.02)
                    self._log({"event": "client_init", "pid": os.getpid(), "acct": self._acct_key()})

                def _acct_key(self):
                    creds = getattr(self.session, "credentials", None)
                    return getattr(creds, "token", None) or "default"

                def _log(self, row):
                    with open(self.log_lock_path, "a+") as lf:
                        fcntl.flock(lf.fileno(), fcntl.LOCK_EX)
                        try:
                            with open(self.log_path, "a", encoding="utf-8") as fh:
                                fh.write(json.dumps(row) + "\\n")
                                fh.flush()
                        finally:
                            fcntl.flock(lf.fileno(), fcntl.LOCK_UN)

                def _with_state(self, mutator):
                    with open(self.lock_path, "a+") as lf:
                        fcntl.flock(lf.fileno(), fcntl.LOCK_EX)
                        try:
                            if os.path.exists(self.state_path):
                                with open(self.state_path, "r", encoding="utf-8") as fh:
                                    st = json.load(fh)
                            else:
                                st = {"accounts": {}}
                            acct = st.setdefault("accounts", {}).setdefault(
                                self._acct_key(),
                                {"queue": [], "assignments": [], "balance_cu": 100.0, "burn_rate": 0.0, "nbh_map": {}}
                            )
                            res, dirty = mutator(st, acct)
                            if dirty:
                                tmp = f"{self.state_path}.tmp.{os.getpid()}"
                                with open(tmp, "w", encoding="utf-8") as fh:
                                    json.dump(st, fh)
                                os.replace(tmp, self.state_path)
                            return res
                        finally:
                            fcntl.flock(lf.fileno(), fcntl.LOCK_UN)

                def get_consumption_user_info(self):
                    def _read(_st, acct):
                        hook = acct.pop("usage_gate_once", None)
                        return (acct.get("balance_cu", 100.0), acct.get("burn_rate", 0.0), len(acct.get("assignments", [])), hook), (hook is not None)
                    bal, rate, cnt, hook = self._with_state(_read)
                    if hook:
                        marker = hook.get("marker_path")
                        if marker:
                            with open(marker, "w", encoding="utf-8") as fh:
                                fh.write(str(os.getpid()))
                        release = hook.get("release_path")
                        cap = float(hook.get("timeout", 10.0))
                        dl = time.monotonic() + cap
                        while (not release or not os.path.exists(release)) and time.monotonic() < dl:
                            time.sleep(0.02)
                    self._log({"event": "usage", "pid": os.getpid(), "acct": self._acct_key()})
                    return ConsumptionUserInfo(bal, rate, cnt)

                def list_assignments(self):
                    def _read(_st, acct):
                        return list(acct.get("assignments", [])), False
                    rows = self._with_state(_read)
                    self._log({"event": "list_assignments", "pid": os.getpid(), "acct": self._acct_key()})
                    out = []
                    for row in rows:
                        shape = Shape.HIGH_RAM if row.get("high_mem") else Shape.STANDARD
                        out.append(ListedAssignment(
                            row["endpoint"],
                            row.get("accelerator", "A100"),
                            machine_shape=shape,
                            token=row.get("token", "rt-tok"),
                            url=row.get("url", "https://rt.example"),
                            expires_at_iso=row.get("expires_at_iso"),
                        ))
                    return out

                def unassign(self, endpoint):
                    def _del(_st, acct):
                        acct["assignments"] = [a for a in acct.get("assignments", []) if a.get("endpoint") != endpoint]
                        return None, True
                    self._with_state(_del)
                    self._log({"event": "unassign", "pid": os.getpid(), "acct": self._acct_key(), "endpoint": endpoint})

                def _get_assignment(self, notebook_hash, variant=None, accelerator=None, shape=None):
                    def _lookup(_st, acct):
                        poison = acct.get("poison_get_assignment_endpoint")
                        if poison:
                            return poison, False
                        return acct.get("nbh_map", {}).get(str(notebook_hash)), False
                    ep = self._with_state(_lookup)
                    self._log({"event": "get_assignment", "pid": os.getpid(), "acct": self._acct_key(), "nbh": str(notebook_hash), "matched": ep})
                    if ep:
                        return Assignment(ep)
                    return GetAssignmentResponse(notebook_hash)

                def assign(self, notebook_hash, variant=None, accelerator=None, shape=None):
                    def _pop(_st, acct):
                        q = acct.get("queue", [])
                        act = q.pop(0) if q else {"type": "ok"}
                        return act, True
                    action = self._with_state(_pop)
                    self._log({"event": "assign_start", "pid": os.getpid(), "acct": self._acct_key(), "kind": action.get("type", "ok"), "accel": accelerator.value if accelerator else "NONE"})
                    kind = action.get("type", "ok")

                    if kind == "crash_exit":
                        marker = action.get("marker_path")
                        if marker:
                            with open(marker, "w", encoding="utf-8") as fh:
                                fh.write(str(os.getpid()))
                        self._log({"event": "assign_crash", "pid": os.getpid(), "acct": self._acct_key()})
                        os._exit(99)

                    if kind == "gate_ok":
                        marker = action.get("marker_path")
                        if marker:
                            with open(marker, "w", encoding="utf-8") as fh:
                                fh.write(str(os.getpid()))
                        release = action.get("release_path")
                        cap = float(action.get("timeout", 10.0))
                        dl = time.monotonic() + cap
                        while release and not os.path.exists(release) and time.monotonic() < dl:
                            time.sleep(0.02)
                        ep = action.get("endpoint") or f"m-s-{self._acct_key()}-gated"
                        def _add(_st, acct):
                            acct.setdefault("assignments", []).append({
                                "endpoint": ep,
                                "accelerator": accelerator.value if accelerator else "A100",
                                "high_mem": shape == Shape.HIGH_RAM,
                                "token": action.get("token", "tok-gated"),
                                "url": action.get("url", "https://rt-gated.example"),
                            })
                            acct.setdefault("nbh_map", {})[str(notebook_hash)] = ep
                            return None, True
                        self._with_state(_add)
                        self._log({"event": "assign_done", "pid": os.getpid(), "acct": self._acct_key(), "endpoint": ep})
                        return PostAssignmentResponse(ep, accelerator.value if accelerator else "A100", token=action.get("token", "tok-gated"), url=action.get("url", "https://rt-gated.example"))

                    if kind == "gate_cancel_no_ghost":
                        if action.get("extra_sibling"):
                            def _add_sib(_st, acct):
                                acct.setdefault("assignments", []).append(action["extra_sibling"])
                                return None, True
                            self._with_state(_add_sib)
                        marker = action.get("marker_path")
                        if marker:
                            with open(marker, "w", encoding="utf-8") as fh:
                                fh.write(str(os.getpid()))
                        release = action.get("release_path")
                        cap = float(action.get("timeout", 10.0))
                        dl = time.monotonic() + cap
                        while (not release or not os.path.exists(release)) and time.monotonic() < dl:
                            time.sleep(0.02)
                        raise ReadTimeout("cancel gate elapsed")

                    if kind == "ghost_read_timeout_match":
                        ep = action["endpoint"]
                        def _add_ghost(_st, acct):
                            acct.setdefault("assignments", []).append({
                                "endpoint": ep,
                                "accelerator": accelerator.value if accelerator else "A100",
                                "high_mem": shape == Shape.HIGH_RAM,
                                "token": action.get("token", "tok-reconcile-fresh"),
                                "url": action.get("url", "https://rt-reconcile.example"),
                            })
                            acct.setdefault("nbh_map", {})[str(notebook_hash)] = ep
                            return None, True
                        self._with_state(_add_ghost)
                        raise ReadTimeout("simulated read timeout after ghost assign")

                    if kind == "ghost_read_timeout_no_match":
                        if action.get("extra_sibling"):
                            def _add_sib(_st, acct):
                                acct.setdefault("assignments", []).append(action["extra_sibling"])
                                return None, True
                            self._with_state(_add_sib)
                        raise ReadTimeout("simulated read timeout without match")

                    if kind == "ok":
                        ep = action.get("endpoint") or f"m-s-{self._acct_key()}-ok"
                        def _add(_st, acct):
                            acct.setdefault("assignments", []).append({
                                "endpoint": ep,
                                "accelerator": accelerator.value if accelerator else "A100",
                                "high_mem": shape == Shape.HIGH_RAM,
                                "token": action.get("token", "tok-ok"),
                                "url": action.get("url", "https://rt-ok.example"),
                            })
                            acct.setdefault("nbh_map", {})[str(notebook_hash)] = ep
                            return None, True
                        self._with_state(_add)
                        self._log({"event": "assign_done", "pid": os.getpid(), "acct": self._acct_key(), "endpoint": ep})
                        return PostAssignmentResponse(ep, accelerator.value if accelerator else "A100", token=action.get("token", "tok-ok"), url=action.get("url", "https://rt-ok.example"))

                    raise RuntimeError(f"unknown_mock_action:{kind}")
            """.utf8),
            to: colabPkg.appendingPathComponent("client.py"),
            permissions: 0o600
        )
    }

    private func readJSONLEvents(at url: URL) -> [[String: Any]] {
        guard let data = try? AtomicFileStore.readData(at: url) else { return [] }
        let text = String(decoding: data, as: UTF8.self)
        return text.components(separatedBy: .newlines).compactMap { line in
            guard !line.isEmpty, let d = line.data(using: .utf8) else { return nil }
            return try? JSONSerialization.jsonObject(with: d) as? [String: Any]
        }
    }

    @Test("35. Phase 1 Multi-Account: cross-account parallel assign never waits or evicts sibling worker, and warm-worker paths make zero global prepareAccountSlot/switch-slot calls")
    func phase1CrossAccountParallelAssignAndZeroGlobalSlotThrashing() async throws {
        let dir = try makeTempDir("p1-cross-acct")
        defer { try? FileManager.default.removeItem(at: dir) }

        let py = try python3URL()
        let fakeHome = dir.appendingPathComponent("home", isDirectory: true)
        let appSupportRoot = dir.appendingPathComponent("app-support", isDirectory: true)
        let siteDir = dir.appendingPathComponent("site", isDirectory: true)
        let keyringFile = dir.appendingPathComponent("keyring.json")
        let serverStatePath = dir.appendingPathComponent("multi-server.json")
        let workerLogPath = dir.appendingPathComponent("multi-worker.jsonl")
        let startedAMarker = dir.appendingPathComponent("started-a.marker")
        let releaseAFlag = dir.appendingPathComponent("release-a.flag")
        try FileManager.default.createDirectory(at: fakeHome, withIntermediateDirectories: true)
        try installFakeKeyringModule(in: siteDir)
        try installMultiAccountMockColabCLIPackage(in: siteDir, serverStatePath: serverStatePath, workerLogPath: workerLogPath)

        let tokenA = #"{"token":"acc-A","refresh_token":"rt-A","client_id":"cid"}"#
        let tokenB = #"{"token":"acc-B","refresh_token":"rt-B","client_id":"cid"}"#
        try AtomicFileStore.writeAtomically(
            try JSONEncoder().encode([
                "google-colab-cli::oauth_token": tokenA,
                "dev.himalaya.colab.slot::acct-A": tokenA,
                "dev.himalaya.colab.slot::acct-B": tokenB
            ]),
            to: keyringFile,
            permissions: 0o600
        )

        let fakeColab = dir.appendingPathComponent("colab")
        try writeExecutable("#!\(py.path)\nimport sys\nsys.exit(2)\n", at: fakeColab)
        try installFakeColabCLIBridge(in: siteDir, delegatingTo: fakeColab, overwriteClient: false)

        let paths = AppSupportPaths(rootURL: appSupportRoot)
        try paths.ensureBaseDirectories()
        let regJSON = #"{"schemaVersion":1,"accounts":[{"id":"acct-A","email":"a@example.com","isActive":true,"isExpired":false},{"id":"acct-B","email":"b@example.com","isActive":false,"isExpired":false}]}"#
        try AtomicFileStore.writeAtomically(
            Data(regJSON.utf8),
            to: paths.computeAccountsDirectoryURL.appendingPathComponent("accounts.json"),
            permissions: 0o600
        )

        let seedState: [String: Any] = [
            "accounts": [
                "acc-A": [
                    "balance_cu": 250.0,
                    "burn_rate": 2.0,
                    "assignments": [],
                    "queue": [
                        ["type": "gate_ok", "endpoint": "m-s-acct-a-slow", "marker_path": startedAMarker.path, "release_path": releaseAFlag.path, "timeout": 10.0]
                    ]
                ],
                "acc-B": [
                    "balance_cu": 512.5,
                    "burn_rate": 1.25,
                    "assignments": [],
                    "queue": [
                        ["type": "ok", "endpoint": "m-s-acct-b-fast"]
                    ]
                ]
            ]
        ]
        try AtomicFileStore.writeAtomically(try JSONSerialization.data(withJSONObject: seedState), to: serverStatePath, permissions: 0o600)

        let keyringBridgeCalls = OSAllocatedUnfairLock<[String]>(initialState: [])
        let baseEnv: [String: String] = ["PATH": "/usr/bin:/bin", "PYTHONPATH": siteDir.path, "FAKE_KEYRING_PATH": keyringFile.path]
        let snapshot = ColabToolchainSnapshot(colabExecutableURL: fakeColab, cliPythonURL: py, pySocksAvailable: true, cloudflaredURL: nil)
        let coordinator = ColabSlotCoordinator(
            paths: paths,
            proxyConfigProvider: { ProxyConfig(routingMode: .direct) },
            toolchainProvider: { snapshot },
            processRunner: { executable, arguments, environment, timeout in
                if arguments.contains("switch-slot") || arguments.contains("status") {
                    keyringBridgeCalls.withLock { $0.append(arguments.joined(separator: " ")) }
                }
                return await AsyncProcessRunner.run(executable: executable, arguments: arguments, environment: environment, timeout: timeout)
            },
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
            stopVerificationTimeout: .seconds(4),
            stopVerificationPollInterval: .milliseconds(50),
            logCenter: nil
        )
        defer { Task { await runner.shutdownLocalSubprocessesOnly() } }

        // Start Account A in a slow gated assign; wait deterministically until Account A is inside client.assign().
        let taskA = Task {
            try await runner.allocateSession(
                request: ComputeAllocationRequest(accountID: "acct-A", sessionName: "slot-a", accelerator: .a100, requestHighMem: false, require80GB: false)
            )
        }
        let pidAString = try await waitForFile(startedAMarker).trimmingCharacters(in: .whitespacesAndNewlines)
        let pidA = try #require(pid_t(pidAString))

        // While Account A is blocked inside assign, Account B completes allocate + usage + sessions + stop CONCURRENTLY!
        let allocB = try await runner.allocateSession(
            request: ComputeAllocationRequest(accountID: "acct-B", sessionName: "slot-b", accelerator: .l4, requestHighMem: false, require80GB: false)
        )
        #expect(allocB.endpoint == "m-s-acct-b-fast")
        #expect(!FileManager.default.fileExists(atPath: releaseAFlag.path), "Account B assign MUST finish before Account A is released")

        let usageB = try await runner.fetchUsage(accountID: "acct-B")
        #expect(abs(usageB.balanceCU - 512.5) < 0.01)
        #expect(usageB.activeAssignments == 1)

        let sessionsB = try await runner.listServerSessions(accountID: "acct-B")
        #expect(sessionsB.map(\.endpoint) == ["m-s-acct-b-fast"])

        let stopB = try await runner.stopAndVerifySession(accountID: "acct-B", endpoint: "m-s-acct-b-fast", sessionName: "slot-b", saveToDrive: false)
        #expect(stopB.verifiedStopped == true)

        // Account A's assign worker MUST still be alive and unevicted while Account B ran all operations!
        #expect(kill(pidA, 0) == 0, "Account B operations MUST NOT evict Account A's active assignWorker")

        // Release Account A and verify clean completion.
        try AtomicFileStore.writeAtomically(Data("go".utf8), to: releaseAFlag, permissions: 0o600)
        let allocA = try await taskA.value
        #expect(allocA.endpoint == "m-s-acct-a-slow")

        // Anti-vacuous proof of ZERO global Keychain slot contention on warm-worker paths:
        let bridgeCalls = keyringBridgeCalls.withLock { $0 }
        #expect(bridgeCalls.isEmpty, "Warm-worker paths MUST make ZERO global prepareAccountSlot/switch-slot calls, got: \(bridgeCalls)")
        let keyringAfter = try JSONDecoder().decode([String: String].self, from: try AtomicFileStore.readData(at: keyringFile))
        #expect(keyringAfter["google-colab-cli::oauth_token"] == tokenA, "Global Keychain active slot MUST remain untouched")
        let accountsAfter = try await coordinator.listAccounts()
        #expect(accountsAfter.first(where: { $0.id == "acct-A" })?.isActive == true)
        #expect(accountsAfter.first(where: { $0.id == "acct-B" })?.isActive == false)

        await runner.shutdownLocalSubprocessesOnly()
        #expect(await waitUntilPIDDead(pidA))
    }

    @Test("36. Phase 1 Multi-Account: same-account control plane (usage, sessions with non-pruning proxy token refresh, stopAndVerifySession) stays non-blocking while assign worker is busy")
    func phase1SameAccountNonBlockingControlPlaneAndProxyTokenRefresh() async throws {
        let dir = try makeTempDir("p1-same-acct-ctrl")
        defer { try? FileManager.default.removeItem(at: dir) }

        let py = try python3URL()
        let fakeHome = dir.appendingPathComponent("home", isDirectory: true)
        let appSupportRoot = dir.appendingPathComponent("app-support", isDirectory: true)
        let siteDir = dir.appendingPathComponent("site", isDirectory: true)
        let keyringFile = dir.appendingPathComponent("keyring.json")
        let serverStatePath = dir.appendingPathComponent("multi-server.json")
        let workerLogPath = dir.appendingPathComponent("multi-worker.jsonl")
        let startedAMarker = dir.appendingPathComponent("started-a.marker")
        let releaseAFlag = dir.appendingPathComponent("release-a.flag")
        try FileManager.default.createDirectory(at: fakeHome, withIntermediateDirectories: true)
        try installFakeKeyringModule(in: siteDir)
        try installMultiAccountMockColabCLIPackage(in: siteDir, serverStatePath: serverStatePath, workerLogPath: workerLogPath)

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
        try writeExecutable("#!\(py.path)\nimport sys\nsys.exit(2)\n", at: fakeColab)
        try installFakeColabCLIBridge(in: siteDir, delegatingTo: fakeColab, overwriteClient: false)

        let paths = AppSupportPaths(rootURL: appSupportRoot)
        try paths.ensureBaseDirectories()
        let regJSON = #"{"schemaVersion":1,"accounts":[{"id":"acct-A","email":"a@example.com","isActive":true,"isExpired":false}]}"#
        try AtomicFileStore.writeAtomically(
            Data(regJSON.utf8),
            to: paths.computeAccountsDirectoryURL.appendingPathComponent("accounts.json"),
            permissions: 0o600
        )

        let freshExpiry = "2026-12-12T08:00:00+00:00"
        let seedState: [String: Any] = [
            "accounts": [
                "acc-A": [
                    "balance_cu": 420.5,
                    "burn_rate": 1.8,
                    "assignments": [
                        ["endpoint": "m-s-a-live-1", "accelerator": "A100", "high_mem": true, "token": "fresh-tok-v2", "url": "https://fresh-rt.example", "expires_at_iso": freshExpiry],
                        ["endpoint": "m-s-a-stop-me", "accelerator": "T4", "high_mem": false, "token": "tok-stop", "url": "https://stop-rt.example"]
                    ],
                    "queue": [
                        ["type": "gate_ok", "endpoint": "m-s-a-new-slot", "marker_path": startedAMarker.path, "release_path": releaseAFlag.path, "timeout": 10.0]
                    ]
                ]
            ]
        ]
        try AtomicFileStore.writeAtomically(try JSONSerialization.data(withJSONObject: seedState), to: serverStatePath, permissions: 0o600)

        let keyringBridgeCalls = OSAllocatedUnfairLock<[String]>(initialState: [])
        let baseEnv: [String: String] = ["PATH": "/usr/bin:/bin", "PYTHONPATH": siteDir.path, "FAKE_KEYRING_PATH": keyringFile.path]
        let snapshot = ColabToolchainSnapshot(colabExecutableURL: fakeColab, cliPythonURL: py, pySocksAvailable: true, cloudflaredURL: nil)
        let coordinator = ColabSlotCoordinator(
            paths: paths,
            proxyConfigProvider: { ProxyConfig(routingMode: .direct) },
            toolchainProvider: { snapshot },
            processRunner: { executable, arguments, environment, timeout in
                if arguments.contains("switch-slot") {
                    keyringBridgeCalls.withLock { $0.append(arguments.joined(separator: " ")) }
                }
                return await AsyncProcessRunner.run(executable: executable, arguments: arguments, environment: environment, timeout: timeout)
            },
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
            stopVerificationTimeout: .seconds(4),
            stopVerificationPollInterval: .milliseconds(50),
            logCenter: nil
        )
        defer { Task { await runner.shutdownLocalSubprocessesOnly() } }

        // Seed colab-state.json with:
        // 1. `slot-live-1` with a stale 1h token + precious kernel_id/session_id (MUST refresh token & preserve IDs)
        // 2. `slot-transient-missing` absent from list_assignments (MUST NEVER be pruned!)
        // 3. `slot-stop-me` to be unassigned while assignWorker is blocked
        let stateURL = try await coordinator.accountStateFileURL(for: "acct-A")
        let initialState: [String: Any] = [
            "slot-live-1": [
                "name": "slot-live-1", "endpoint": "m-s-a-live-1",
                "token": "stale-1h-tok", "url": "https://old-rt.example",
                "token_expires_at": "2026-12-12T05:00:00+00:00",
                "variant": "GPU", "accelerator": "A100", "machine_shape": "HIGH_RAM",
                "kernel_id": "kern-keep-1", "session_id": "sess-keep-1"
            ],
            "slot-transient-missing": [
                "name": "slot-transient-missing", "endpoint": "m-s-a-transient-2",
                "token": "tok-transient", "url": "https://transient-rt.example",
                "kernel_id": "kern-keep-2"
            ],
            "slot-stop-me": [
                "name": "slot-stop-me", "endpoint": "m-s-a-stop-me",
                "token": "tok-stop", "url": "https://stop-rt.example"
            ]
        ]
        try AtomicFileStore.writeAtomically(try JSONSerialization.data(withJSONObject: initialState), to: stateURL, permissions: 0o600)

        // Block Account A's assignWorker inside slow client.assign().
        let assignTask = Task {
            try await runner.allocateSession(
                request: ComputeAllocationRequest(accountID: "acct-A", sessionName: "slot-new", accelerator: .l4, requestHighMem: false, require80GB: false)
            )
        }
        let assignPID = try #require(pid_t(try await waitForFile(startedAMarker).trimmingCharacters(in: .whitespacesAndNewlines)))

        // While assignWorker is blocked on acct-A, controlWorker on the SAME acct-A completes usage, sessions, and stop immediately!
        let usage = try await runner.fetchUsage(accountID: "acct-A")
        #expect(abs(usage.balanceCU - 420.5) < 0.01)
        #expect(abs(usage.usageRateCUPerHour - 1.8) < 0.01)
        #expect(usage.activeAssignments == 2)

        let sessions = try await runner.listServerSessions(accountID: "acct-A")
        #expect(Set(sessions.map(\.endpoint)) == Set(["m-s-a-live-1", "m-s-a-stop-me"]))

        // Verify local proxy token refresh updated stale 1h token & preserved kernel_id/session_id AND never pruned transient-missing!
        let stateAfterSessions = try #require(try JSONSerialization.jsonObject(with: try AtomicFileStore.readData(at: stateURL)) as? [String: Any])
        let refreshedLive = try #require(stateAfterSessions["slot-live-1"] as? [String: Any])
        #expect((refreshedLive["token"] as? String) == "fresh-tok-v2", "listServerSessions MUST refresh stale 1h runtime proxy token")
        #expect((refreshedLive["url"] as? String) == "https://fresh-rt.example")
        #expect((refreshedLive["token_expires_at"] as? String) == freshExpiry)
        #expect((refreshedLive["kernel_id"] as? String) == "kern-keep-1", "Proxy token refresh MUST preserve kernel_id")
        #expect((refreshedLive["session_id"] as? String) == "sess-keep-1", "Proxy token refresh MUST preserve session_id")
        let transientPreserved = try #require(stateAfterSessions["slot-transient-missing"] as? [String: Any])
        #expect((transientPreserved["endpoint"] as? String) == "m-s-a-transient-2", "listServerSessions MUST NEVER prune missing local entries")

        let stopRes = try await runner.stopAndVerifySession(accountID: "acct-A", endpoint: "m-s-a-stop-me", sessionName: "slot-stop-me", saveToDrive: false)
        #expect(stopRes.verifiedStopped == true)
        #expect(!FileManager.default.fileExists(atPath: releaseAFlag.path), "All same-account control RPCs MUST finish while assignWorker is still blocked")

        // Verify distinct controlWorker PID vs assignWorker PID.
        let events = readJSONLEvents(at: workerLogPath)
        let usagePID = try #require(events.first(where: { ($0["event"] as? String) == "usage" }).flatMap { ($0["pid"] as? NSNumber)?.int32Value })
        #expect(usagePID != assignPID, "Control lane and assign lane MUST run in distinct worker processes")
        #expect(kill(assignPID, 0) == 0)
        #expect(kill(usagePID, 0) == 0)

        // Release slow assign and verify completion + zero global switch-slot calls.
        try AtomicFileStore.writeAtomically(Data("go".utf8), to: releaseAFlag, permissions: 0o600)
        let allocated = try await assignTask.value
        #expect(allocated.endpoint == "m-s-a-new-slot")
        #expect(keyringBridgeCalls.withLock { $0 }.isEmpty)

        await runner.shutdownLocalSubprocessesOnly()
        #expect(await waitUntilPIDDead(assignPID))
        #expect(await waitUntilPIDDead(usagePID))
    }

    @Test("37. Phase 1 Multi-Account: same-account assign serializes cleanly, queued cancel preserves live assign worker, strictNBHOnly protects sibling VMs, and concurrent tunnels isolate ControlPath & local ports")
    func phase1SameAccountAssignSerializationStrictNBHAndTunnelIsolation() async throws {
        let dir = try makeTempDir("p1-same-acct-serial")
        defer { try? FileManager.default.removeItem(at: dir) }

        let py = try python3URL()
        let fakeHome = dir.appendingPathComponent("home", isDirectory: true)
        let appSupportRoot = dir.appendingPathComponent("app-support", isDirectory: true)
        let siteDir = dir.appendingPathComponent("site", isDirectory: true)
        let keyringFile = dir.appendingPathComponent("keyring.json")
        let serverStatePath = dir.appendingPathComponent("multi-server.json")
        let workerLogPath = dir.appendingPathComponent("multi-worker.jsonl")
        let startedSlotAMarker = dir.appendingPathComponent("started-slot-a.marker")
        let releaseSlotAFlag = dir.appendingPathComponent("release-slot-a.flag")
        let startedSlotB2Marker = dir.appendingPathComponent("started-slot-b2.marker")
        try FileManager.default.createDirectory(at: fakeHome, withIntermediateDirectories: true)
        try installFakeKeyringModule(in: siteDir)
        try installMultiAccountMockColabCLIPackage(in: siteDir, serverStatePath: serverStatePath, workerLogPath: workerLogPath)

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
        try writeExecutable("#!\(py.path)\nimport sys\nsys.exit(2)\n", at: fakeColab)
        try installFakeColabCLIBridge(in: siteDir, delegatingTo: fakeColab, overwriteClient: false)

        // Fake SSH that binds the requested `-L 127.0.0.1:<localPort>:...` loopback port and stays alive until SIGTERM (FD-3 guard closes stdin).
        let fakeSSH = dir.appendingPathComponent("fake-ssh")
        try writeExecutable(
            """
            #!\(py.path)
            import signal, socket, sys, time
            signal.pthread_sigmask(signal.SIG_UNBLOCK, {signal.SIGTERM})
            args = sys.argv[1:]
            port = None
            for i, a in enumerate(args):
                if a == "-L" and i + 1 < len(args):
                    parts = args[i + 1].split(":")
                    port = int(parts[1]) if len(parts) >= 3 else int(parts[0])
                    break
            if port is None:
                sys.exit(2)
            srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
            srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            srv.bind(("127.0.0.1", port))
            srv.listen(4)
            def _stop(_sig, _frame):
                try:
                    srv.close()
                except Exception:
                    pass
                sys.exit(0)
            signal.signal(signal.SIGTERM, _stop)
            while True:
                time.sleep(0.05)
            """,
            at: fakeSSH
        )

        let paths = AppSupportPaths(rootURL: appSupportRoot)
        try paths.ensureBaseDirectories()
        let regJSON = #"{"schemaVersion":1,"accounts":[{"id":"acct-A","email":"a@example.com","isActive":true,"isExpired":false}]}"#
        try AtomicFileStore.writeAtomically(
            Data(regJSON.utf8),
            to: paths.computeAccountsDirectoryURL.appendingPathComponent("accounts.json"),
            permissions: 0o600
        )

        let seedState: [String: Any] = [
            "accounts": [
                "acc-A": [
                    "balance_cu": 300.0,
                    "burn_rate": 0.0,
                    "assignments": [],
                    "queue": [
                        ["type": "gate_ok", "endpoint": "m-s-slot-a-live", "marker_path": startedSlotAMarker.path, "release_path": releaseSlotAFlag.path, "timeout": 10.0],
                        [
                            "type": "gate_cancel_no_ghost",
                            "marker_path": startedSlotB2Marker.path,
                            "timeout": 10.0,
                            "extra_sibling": ["endpoint": "m-s-sibling-a100-new", "accelerator": "A100", "high_mem": false]
                        ],
                        ["type": "ghost_read_timeout_no_match"]
                    ]
                ]
            ]
        ]
        try AtomicFileStore.writeAtomically(try JSONSerialization.data(withJSONObject: seedState), to: serverStatePath, permissions: 0o600)

        let baseEnv: [String: String] = ["PATH": "/usr/bin:/bin", "PYTHONPATH": siteDir.path, "FAKE_KEYRING_PATH": keyringFile.path]
        let snapshot = ColabToolchainSnapshot(colabExecutableURL: fakeColab, cliPythonURL: py, pySocksAvailable: true, cloudflaredURL: nil)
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
            tunnelStartupGracePeriod: .seconds(4),
            logCenter: nil
        )
        defer { Task { await runner.shutdownLocalSubprocessesOnly() } }

        // 1. Start Slot A blocked in assign; enqueue Slot B on the SAME account, then cancel Slot B while queued.
        let slotATask = Task {
            try await runner.allocateSession(
                request: ComputeAllocationRequest(accountID: "acct-A", sessionName: "slot-a", accelerator: .a100, requestHighMem: false, require80GB: false)
            )
        }
        let assignPID = try #require(pid_t(try await waitForFile(startedSlotAMarker).trimmingCharacters(in: .whitespacesAndNewlines)))

        let slotBQueuedTask = Task {
            try await runner.allocateSession(
                request: ComputeAllocationRequest(accountID: "acct-A", sessionName: "slot-b", accelerator: .a100, requestHighMem: false, require80GB: false)
            )
        }
        try await Task.sleep(for: .milliseconds(120))
        let startsBeforeCancel = readJSONLEvents(at: workerLogPath).filter { ($0["event"] as? String) == "assign_start" }
        #expect(startsBeforeCancel.count == 1, "Same-account concurrent assign MUST serialize behind Slot A")

        // Cancelling queued Slot B MUST return .cancelled immediately WITHOUT killing Slot A's assignWorker!
        slotBQueuedTask.cancel()
        await #expect(throws: ComputeBackendError.cancelled) {
            _ = try await slotBQueuedTask.value
        }
        #expect(kill(assignPID, 0) == 0, "Cancelling queued Slot B MUST NOT terminate Slot A's active assignWorker")

        try AtomicFileStore.writeAtomically(Data("go".utf8), to: releaseSlotAFlag, permissions: 0o600)
        let slotARes = try await slotATask.value
        #expect(slotARes.endpoint == "m-s-slot-a-live")

        // 2. Adversarial cancel on Slot B2: server injects a concurrent same-accelerator sibling A100 AND poisons `_get_assignment`
        //    to return pre-existing `m-s-slot-a-live`. `strictNBHOnly` + `knownEndpoints` MUST protect BOTH `m-s-slot-a-live` and `m-s-sibling-a100-new`!
        var poisonedState = try #require(try JSONSerialization.jsonObject(with: try AtomicFileStore.readData(at: serverStatePath)) as? [String: Any])
        var acctsDict = try #require(poisonedState["accounts"] as? [String: Any])
        var acctADict = try #require(acctsDict["acc-A"] as? [String: Any])
        acctADict["poison_get_assignment_endpoint"] = "m-s-slot-a-live"
        acctsDict["acc-A"] = acctADict
        poisonedState["accounts"] = acctsDict
        try AtomicFileStore.writeAtomically(try JSONSerialization.data(withJSONObject: poisonedState), to: serverStatePath, permissions: 0o600)

        let slotB2Task = Task {
            try await runner.allocateSession(
                request: ComputeAllocationRequest(accountID: "acct-A", sessionName: "slot-b2", accelerator: .a100, requestHighMem: false, require80GB: false)
            )
        }
        _ = try await waitForFile(startedSlotB2Marker)
        slotB2Task.cancel()
        await #expect(throws: ComputeBackendError.cancelled) {
            _ = try await slotB2Task.value
        }

        // 3. Adversarial ReadTimeout reconcile on Slot B3 MUST NEVER claim `m-s-slot-a-live` (known) or `m-s-sibling-a100-new` (strictNBHOnly)!
        await #expect(throws: ComputeBackendError.allocationCapacity503) {
            _ = try await runner.allocateSession(
                request: ComputeAllocationRequest(accountID: "acct-A", sessionName: "slot-b3", accelerator: .a100, requestHighMem: false, require80GB: false)
            )
        }

        // Assert ZERO unassigns happened and BOTH sibling endpoints are still live on server, with colab-state.json untouched for slot-b2/slot-b3!
        let unassignEvents = readJSONLEvents(at: workerLogPath).filter { ($0["event"] as? String) == "unassign" }
        #expect(unassignEvents.isEmpty, "Slot B cancel/reconcile MUST NEVER unassign sibling endpoints: \(unassignEvents)")
        let finalSrv = try #require(try JSONSerialization.jsonObject(with: try AtomicFileStore.readData(at: serverStatePath)) as? [String: Any])
        let finalAcctA = try #require((finalSrv["accounts"] as? [String: Any])?["acc-A"] as? [String: Any])
        let liveEndpoints = ((finalAcctA["assignments"] as? [[String: Any]]) ?? []).compactMap { $0["endpoint"] as? String }
        #expect(liveEndpoints.contains("m-s-slot-a-live"))
        #expect(liveEndpoints.contains("m-s-sibling-a100-new"))
        let stateURL = try await coordinator.accountStateFileURL(for: "acct-A")
        let stateObj = try #require(try JSONSerialization.jsonObject(with: try AtomicFileStore.readData(at: stateURL)) as? [String: Any])
        #expect((stateObj["slot-a"] as? [String: Any])?["endpoint"] as? String == "m-s-slot-a-live")
        #expect(stateObj["slot-b2"] == nil)
        #expect(stateObj["slot-b3"] == nil)

        // 3b. P1-2 Exact session-name matching (no prefix match): cancelling `"slot-a"` MUST NOT match or unassign sibling `"slot-a-1"`!
        let prefixCheck = await AsyncProcessRunner.run(
            executable: py,
            arguments: [
                "-c",
                """
                import json, os, subprocess, sys, tempfile
                worker_src = sys.argv[1]
                with tempfile.TemporaryDirectory() as td:
                    site = os.path.join(td, "site")
                    pkg = os.path.join(site, "colab_cli")
                    os.makedirs(pkg, exist_ok=True)
                    open(os.path.join(pkg, "__init__.py"), "w").close()
                    with open(os.path.join(pkg, "state.py"), "w") as fh:
                        fh.write('''
                class SessionState:
                    def __init__(self, name, endpoint, **kw): self.name, self.endpoint = name, endpoint
                class StateStore:
                    def __init__(self, path): self.path = path
                    def list(self):
                        return {"slot-a-1": SessionState("slot-a-1", "m-s-sibling-prefix"), "slot-a": SessionState("slot-a", "m-s-exact-match")}
                ''')
                    with open(os.path.join(pkg, "client.py"), "w") as fh:
                        fh.write('''
                from enum import Enum
                class Accelerator(str, Enum):
                    NONE = "NONE"; A100 = "A100"
                class Variant(str, Enum):
                    GPU = "GPU"
                class Shape(int, Enum):
                    STANDARD = 0; HIGH_RAM = 1
                def resolve_assign_shape(a, high_mem=False): return Shape.STANDARD
                class PostAssignmentResponse: pass
                class Prod: pass
                class _A:
                    def __init__(self, ep): self.endpoint, self.accelerator, self.variant, self.machine_shape, self.runtime_proxy_info = ep, Accelerator.A100, Variant.GPU, Shape.STANDARD, None
                class Client:
                    def __init__(self, *_a, **_kw): pass
                    def list_assignments(self): return [_A("m-s-sibling-prefix"), _A("m-s-exact-match")]
                ''')
                    with open(os.path.join(pkg, "common.py"), "w") as fh:
                        fh.write('''
                from colab_cli.client import Client
                class _St:
                    config_path = ""
                    client = Client()
                state = _St()
                ''')
                    env = dict(os.environ); env["PYTHONPATH"] = site
                    proc = subprocess.Popen([sys.executable, "-u", "-c", worker_src, "--config", os.path.join(td, "st.json")], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, env=env)
                    ready = json.loads(proc.stdout.readline())
                    assert ready["ok"] and ready["supports_nbh_reconcile"] is False, ready
                    req = {"id": "r1", "cmd": "reconcile", "known_endpoints": [], "expected_accelerator": "A100", "expected_high_mem": False, "expected_variant": "GPU", "pending_session_prefix": "slot-a", "persist": False}
                    proc.stdin.write(json.dumps(req) + "\\n"); proc.stdin.flush()
                    resp = json.loads(proc.stdout.readline())
                    proc.stdin.write(json.dumps({"id": "q", "cmd": "quit"}) + "\\n"); proc.stdin.flush()
                    proc.wait(timeout=5)
                    assert resp["ok"], resp
                    matched = resp["new_matching_endpoints"]
                    assert "m-s-sibling-prefix" not in matched, f"Prefix sibling slot-a-1 MUST NOT match slot-a: {matched}"
                    assert matched == ["m-s-exact-match"], f"Expected exact match only, got {matched}"
                    print("EXACT_SESSION_NAME_ONLY_OK")
                """,
                ColabPythonBridgeScripts.colabAssignWorker
            ],
            timeout: .seconds(15)
        )
        #expect(prefixCheck.exitCode == 0, "Exact session-name reconcile check failed: \(prefixCheck.stderr)")
        #expect(prefixCheck.stdout.contains("EXACT_SESSION_NAME_ONLY_OK"))

        // 4. Concurrent SSH tunnel isolation: distinct ControlPath sockets + independent activeTunnels + fail-closed localPort conflict
        let sockBase = URL(fileURLWithPath: "/tmp/hm-p1-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: sockBase, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: sockBase) }
        let cpA = try #require(ColabCLIRunner.makeControlSocketPath(homeDirectory: fakeHome, endpoint: "m-s-slot-a-live", baseDirectory: sockBase.path))
        let cpB = try #require(ColabCLIRunner.makeControlSocketPath(homeDirectory: fakeHome, endpoint: "m-s-sibling-a100-new", baseDirectory: sockBase.path))
        #expect(cpA != cpB, "Distinct endpoints MUST produce distinct ControlMaster socket paths")

        let portA = try reserveFreeLoopbackPort()
        var portB = try reserveFreeLoopbackPort()
        if portB == portA { portB = try reserveFreeLoopbackPort() }
        #expect(portA != portB)

        async let tunA = runner.openLocalTunnel(accountID: "acct-A", sessionName: "slot-a", endpoint: "m-s-slot-a-live", localPort: portA, remotePort: 8000)
        async let tunB = runner.openLocalTunnel(accountID: "acct-A", sessionName: nil, endpoint: "m-s-sibling-a100-new", localPort: portB, remotePort: 8888)
        let (handleA, handleB) = try await (tunA, tunB)
        #expect(handleA.localPort == portA)
        #expect(handleB.localPort == portB)
        #expect(handleA.tunnelPID != handleB.tunnelPID)
        #expect(await runner.activeTunnelRecord(for: "m-s-slot-a-live")?.localPort == portA)
        #expect(await runner.activeTunnelRecord(for: "m-s-sibling-a100-new")?.localPort == portB)

        // Attempting to open a third endpoint on portA MUST fail closed with .localPortInUse without clobbering m-s-slot-a-live!
        await #expect(throws: ComputeBackendError.localPortInUse(portA)) {
            _ = try await runner.openLocalTunnel(accountID: "acct-A", sessionName: nil, endpoint: "m-s-slot-c-conflict", localPort: portA, remotePort: 8000)
        }
        #expect(await runner.isLocalTunnelAlive(endpoint: "m-s-slot-a-live") == true)

        // Closing m-s-sibling-a100-new MUST leave m-s-slot-a-live completely alive!
        await runner.closeLocalTunnel(endpoint: "m-s-sibling-a100-new")
        #expect(await runner.activeTunnelRecord(for: "m-s-sibling-a100-new") == nil)
        #expect(await runner.isLocalTunnelAlive(endpoint: "m-s-slot-a-live") == true)
        await runner.shutdownLocalSubprocessesOnly()
    }

    @Test("38. Phase 1 Multi-Account: worker crash recovery, per-account invalidation, and full shutdown isolate lanes and accounts with zero leaked processes")
    func phase1WorkerCrashIsolationAndPerAccountInvalidation() async throws {
        let dir = try makeTempDir("p1-crash-isolation")
        defer { try? FileManager.default.removeItem(at: dir) }

        let py = try python3URL()
        let fakeHome = dir.appendingPathComponent("home", isDirectory: true)
        let appSupportRoot = dir.appendingPathComponent("app-support", isDirectory: true)
        let siteDir = dir.appendingPathComponent("site", isDirectory: true)
        let keyringFile = dir.appendingPathComponent("keyring.json")
        let serverStatePath = dir.appendingPathComponent("multi-server.json")
        let workerLogPath = dir.appendingPathComponent("multi-worker.jsonl")
        let crashMarker = dir.appendingPathComponent("crash-a.marker")
        try FileManager.default.createDirectory(at: fakeHome, withIntermediateDirectories: true)
        try installFakeKeyringModule(in: siteDir)
        try installMultiAccountMockColabCLIPackage(in: siteDir, serverStatePath: serverStatePath, workerLogPath: workerLogPath)

        let tokenA = #"{"token":"acc-A","refresh_token":"rt-A","client_id":"cid"}"#
        let tokenB = #"{"token":"acc-B","refresh_token":"rt-B","client_id":"cid"}"#
        try AtomicFileStore.writeAtomically(
            try JSONEncoder().encode([
                "google-colab-cli::oauth_token": tokenA,
                "dev.himalaya.colab.slot::acct-A": tokenA,
                "dev.himalaya.colab.slot::acct-B": tokenB
            ]),
            to: keyringFile,
            permissions: 0o600
        )

        let fakeColab = dir.appendingPathComponent("colab")
        try writeExecutable("#!\(py.path)\nimport sys\nsys.exit(2)\n", at: fakeColab)
        try installFakeColabCLIBridge(in: siteDir, delegatingTo: fakeColab, overwriteClient: false)

        let paths = AppSupportPaths(rootURL: appSupportRoot)
        try paths.ensureBaseDirectories()
        let regJSON = #"{"schemaVersion":1,"accounts":[{"id":"acct-A","email":"a@example.com","isActive":true,"isExpired":false},{"id":"acct-B","email":"b@example.com","isActive":false,"isExpired":false}]}"#
        try AtomicFileStore.writeAtomically(
            Data(regJSON.utf8),
            to: paths.computeAccountsDirectoryURL.appendingPathComponent("accounts.json"),
            permissions: 0o600
        )

        let seedState: [String: Any] = [
            "accounts": [
                "acc-A": [
                    "balance_cu": 111.0,
                    "burn_rate": 0.5,
                    "assignments": [],
                    "queue": [
                        ["type": "ok", "endpoint": "m-s-a-warm-1"],
                        ["type": "crash_exit", "marker_path": crashMarker.path],
                        ["type": "ok", "endpoint": "m-s-a-recovered-2"]
                    ]
                ],
                "acc-B": [
                    "balance_cu": 222.0,
                    "burn_rate": 0.5,
                    "assignments": [],
                    "queue": [
                        ["type": "ok", "endpoint": "m-s-b-warm-1"],
                        ["type": "ok", "endpoint": "m-s-b-still-warm-2"]
                    ]
                ]
            ]
        ]
        try AtomicFileStore.writeAtomically(try JSONSerialization.data(withJSONObject: seedState), to: serverStatePath, permissions: 0o600)

        let baseEnv: [String: String] = ["PATH": "/usr/bin:/bin", "PYTHONPATH": siteDir.path, "FAKE_KEYRING_PATH": keyringFile.path]
        let snapshot = ColabToolchainSnapshot(colabExecutableURL: fakeColab, cliPythonURL: py, pySocksAvailable: true, cloudflaredURL: nil)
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
        defer { Task { await runner.shutdownLocalSubprocessesOnly() } }

        // 1. Warm up all 4 distinct workers: (acct-A, control), (acct-A, assign), (acct-B, control), (acct-B, assign)
        _ = try await runner.fetchUsage(accountID: "acct-A")
        _ = try await runner.fetchUsage(accountID: "acct-B")
        let warmA = try await runner.allocateSession(request: ComputeAllocationRequest(accountID: "acct-A", sessionName: "a-1", accelerator: .t4, requestHighMem: false, require80GB: false))
        let warmB = try await runner.allocateSession(request: ComputeAllocationRequest(accountID: "acct-B", sessionName: "b-1", accelerator: .t4, requestHighMem: false, require80GB: false))
        #expect(warmA.endpoint == "m-s-a-warm-1")
        #expect(warmB.endpoint == "m-s-b-warm-1")

        let eventsWarm = readJSONLEvents(at: workerLogPath)
        let ctrlPIDA = try #require(eventsWarm.first(where: { ($0["event"] as? String) == "usage" && ($0["acct"] as? String) == "acc-A" }).flatMap { ($0["pid"] as? NSNumber)?.int32Value })
        let ctrlPIDB = try #require(eventsWarm.first(where: { ($0["event"] as? String) == "usage" && ($0["acct"] as? String) == "acc-B" }).flatMap { ($0["pid"] as? NSNumber)?.int32Value })
        let assignPIDA1 = try #require(eventsWarm.first(where: { ($0["event"] as? String) == "assign_start" && ($0["acct"] as? String) == "acc-A" }).flatMap { ($0["pid"] as? NSNumber)?.int32Value })
        let assignPIDB = try #require(eventsWarm.first(where: { ($0["event"] as? String) == "assign_start" && ($0["acct"] as? String) == "acc-B" }).flatMap { ($0["pid"] as? NSNumber)?.int32Value })
        #expect(Set([ctrlPIDA, ctrlPIDB, assignPIDA1, assignPIDB]).count == 4, "All 4 (account, lane) workers MUST be distinct live processes")

        // 2. Crash ONLY Account A's assignWorker via os._exit(99)
        do {
            _ = try await runner.allocateSession(request: ComputeAllocationRequest(accountID: "acct-A", sessionName: "a-crash", accelerator: .t4, requestHighMem: false, require80GB: false))
            Issue.record("Expected crashed assignWorker to throw backendFailure")
        } catch let err as ComputeBackendError {
            if case .backendFailure(let code) = err {
                #expect(code.hasPrefix("assign_worker_"))
            } else {
                Issue.record("Unexpected error after assignWorker crash: \(err)")
            }
        }
        #expect(await waitUntilPIDDead(assignPIDA1), "Crashed assignWorker MUST be reaped cleanly")

        // All 3 sibling workers MUST stay alive with exact original PIDs!
        #expect(kill(ctrlPIDA, 0) == 0)
        #expect(kill(ctrlPIDB, 0) == 0)
        #expect(kill(assignPIDB, 0) == 0)

        // 3. Account A's next assign automatically respawns a fresh assignWorker while all 3 sibling workers reuse their exact PIDs!
        let recoveredA = try await runner.allocateSession(request: ComputeAllocationRequest(accountID: "acct-A", sessionName: "a-2", accelerator: .t4, requestHighMem: false, require80GB: false))
        #expect(recoveredA.endpoint == "m-s-a-recovered-2")
        _ = try await runner.fetchUsage(accountID: "acct-A")
        _ = try await runner.fetchUsage(accountID: "acct-B")
        let warmB2 = try await runner.allocateSession(request: ComputeAllocationRequest(accountID: "acct-B", sessionName: "b-2", accelerator: .t4, requestHighMem: false, require80GB: false))
        #expect(warmB2.endpoint == "m-s-b-still-warm-2")

        let eventsAfterRecover = readJSONLEvents(at: workerLogPath)
        let assignPIDA2 = try #require(eventsAfterRecover.last(where: { ($0["event"] as? String) == "assign_done" && ($0["acct"] as? String) == "acc-A" }).flatMap { ($0["pid"] as? NSNumber)?.int32Value })
        #expect(assignPIDA2 != assignPIDA1, "Recovered Account A assignWorker MUST have a fresh PID")
        let lastCtrlPIDA = try #require(eventsAfterRecover.last(where: { ($0["event"] as? String) == "usage" && ($0["acct"] as? String) == "acc-A" }).flatMap { ($0["pid"] as? NSNumber)?.int32Value })
        let lastCtrlPIDB = try #require(eventsAfterRecover.last(where: { ($0["event"] as? String) == "usage" && ($0["acct"] as? String) == "acc-B" }).flatMap { ($0["pid"] as? NSNumber)?.int32Value })
        let lastAssignPIDB = try #require(eventsAfterRecover.last(where: { ($0["event"] as? String) == "assign_done" && ($0["acct"] as? String) == "acc-B" }).flatMap { ($0["pid"] as? NSNumber)?.int32Value })
        #expect(lastCtrlPIDA == ctrlPIDA, "Account A controlWorker MUST NOT be disrupted by assignWorker crash")
        #expect(lastCtrlPIDB == ctrlPIDB, "Account B controlWorker MUST NOT be disrupted by Account A crash")
        #expect(lastAssignPIDB == assignPIDB, "Account B assignWorker MUST NOT be disrupted by Account A crash")

        // 4. Per-account invalidation (`invalidateWorkers(forAccountID: "acct-A")`) shuts down ONLY Account A's two lanes!
        await runner.invalidateWorkers(forAccountID: "acct-A")
        #expect(await waitUntilPIDDead(ctrlPIDA))
        #expect(await waitUntilPIDDead(assignPIDA2))
        #expect(kill(ctrlPIDB, 0) == 0, "Invalidating acct-A MUST leave acct-B controlWorker alive")
        #expect(kill(assignPIDB, 0) == 0, "Invalidating acct-A MUST leave acct-B assignWorker alive")

        // 5. Full shutdown reaps all remaining workers cleanly.
        await runner.shutdownLocalSubprocessesOnly()
        #expect(await waitUntilPIDDead(ctrlPIDB))
        #expect(await waitUntilPIDDead(assignPIDB))
    }

    @Test("39. Phase 1 Carbon Audit Regressions: reconcile cancel unassigns or persists under termination, persistSession crash invalidates worker, cancelled control RPC reaps worker, cold-start OAuth invalidates sibling lane & marks expired, and startup displacement avoids global prepareAccountSlot")
    func phase1CarbonAuditRegressions() async throws {
        let dir = try makeTempDir("p1-carbon-regs")
        defer { try? FileManager.default.removeItem(at: dir) }

        let py = try python3URL()
        let fakeHome = dir.appendingPathComponent("home", isDirectory: true)
        let appSupportRoot = dir.appendingPathComponent("app-support", isDirectory: true)
        let siteDir = dir.appendingPathComponent("site", isDirectory: true)
        let keyringFile = dir.appendingPathComponent("keyring.json")
        let serverStatePath = dir.appendingPathComponent("multi-server.json")
        let workerLogPath = dir.appendingPathComponent("multi-worker.jsonl")
        let stateAddHookPath = dir.appendingPathComponent("state-add-hook.json")
        let clientInitHookPath = dir.appendingPathComponent("client-init-hook.json")
        try FileManager.default.createDirectory(at: fakeHome, withIntermediateDirectories: true)
        try installFakeKeyringModule(in: siteDir)
        try installMultiAccountMockColabCLIPackage(in: siteDir, serverStatePath: serverStatePath, workerLogPath: workerLogPath)

        let tokenA = #"{"token":"acc-A","refresh_token":"rt-A","client_id":"cid"}"#
        let tokenB = #"{"token":"acc-B","refresh_token":"rt-B","client_id":"cid"}"#
        try AtomicFileStore.writeAtomically(
            try JSONEncoder().encode([
                "google-colab-cli::oauth_token": tokenA,
                "dev.himalaya.colab.slot::acct-A": tokenA,
                "dev.himalaya.colab.slot::acct-B": tokenB
            ]),
            to: keyringFile,
            permissions: 0o600
        )

        let fakeColab = dir.appendingPathComponent("colab")
        try writeExecutable("#!\(py.path)\nimport sys\nsys.exit(2)\n", at: fakeColab)
        try installFakeColabCLIBridge(in: siteDir, delegatingTo: fakeColab, overwriteClient: false)

        let paths = AppSupportPaths(rootURL: appSupportRoot)
        try paths.ensureBaseDirectories()
        let regJSON = #"{"schemaVersion":1,"accounts":[{"id":"acct-A","email":"a@example.com","isActive":true,"isExpired":false},{"id":"acct-B","email":"b@example.com","isActive":false,"isExpired":false}]}"#
        try AtomicFileStore.writeAtomically(
            Data(regJSON.utf8),
            to: paths.computeAccountsDirectoryURL.appendingPathComponent("accounts.json"),
            permissions: 0o600
        )

        let keyringBridgeCalls = OSAllocatedUnfairLock<[String]>(initialState: [])
        let baseEnv: [String: String] = [
            "PATH": "/usr/bin:/bin",
            "PYTHONPATH": siteDir.path,
            "FAKE_KEYRING_PATH": keyringFile.path,
            "MOCK_STATE_ADD_HOOK_PATH": stateAddHookPath.path,
            "MOCK_CLIENT_INIT_HOOK_PATH": clientInitHookPath.path
        ]
        let snapshot = ColabToolchainSnapshot(colabExecutableURL: fakeColab, cliPythonURL: py, pySocksAvailable: true, cloudflaredURL: nil)
        let coordinator = ColabSlotCoordinator(
            paths: paths,
            proxyConfigProvider: { ProxyConfig(routingMode: .direct) },
            toolchainProvider: { snapshot },
            processRunner: { executable, arguments, environment, timeout in
                if arguments.contains("switch-slot") || arguments.contains("status") {
                    keyringBridgeCalls.withLock { $0.append(arguments.joined(separator: " ")) }
                }
                return await AsyncProcessRunner.run(executable: executable, arguments: arguments, environment: environment, timeout: timeout)
            },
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
        defer { Task { await runner.shutdownLocalSubprocessesOnly() } }

        // --- Part 1 (P0): Cancellation during reconcileWithWorker's `.persistSession` (!isAppTerminating) MUST NOT swallow cancel and MUST unassign ghost ---
        let persistMarker1 = dir.appendingPathComponent("persist-cancel-1.marker")
        let persistRelease1 = dir.appendingPathComponent("persist-cancel-1.release")
        let seed1: [String: Any] = [
            "accounts": [
                "acc-A": [
                    "balance_cu": 200.0,
                    "burn_rate": 0.0,
                    "assignments": [],
                    "queue": [
                        ["type": "ghost_read_timeout_match", "endpoint": "m-s-rec-cancel-1", "token": "tok-rc1"],
                        ["type": "ghost_read_timeout_match", "endpoint": "m-s-rec-crash-2", "token": "tok-rc2"],
                        ["type": "ok", "endpoint": "m-s-rec-after-crash-3"]
                    ]
                ],
                "acc-B": [
                    "balance_cu": 300.0,
                    "burn_rate": 0.0,
                    "assignments": [],
                    "queue": []
                ]
            ]
        ]
        try AtomicFileStore.writeAtomically(try JSONSerialization.data(withJSONObject: seed1), to: serverStatePath, permissions: 0o600)
        try AtomicFileStore.writeAtomically(
            try JSONSerialization.data(withJSONObject: ["mode": "gate_wait", "marker_path": persistMarker1.path, "release_path": persistRelease1.path, "timeout": 10.0]),
            to: stateAddHookPath,
            permissions: 0o600
        )

        let cancelRecTask = Task {
            try await runner.allocateSession(
                request: ComputeAllocationRequest(accountID: "acct-A", sessionName: "rec-cancel", accelerator: .a100, requestHighMem: false, require80GB: false)
            )
        }
        _ = try await waitForFile(persistMarker1)
        cancelRecTask.cancel()
        await #expect(throws: ComputeBackendError.cancelled) {
            _ = try await cancelRecTask.value
        }
        try? FileManager.default.removeItem(at: stateAddHookPath)

        let srvAfterRecCancel = try #require(try JSONSerialization.jsonObject(with: try AtomicFileStore.readData(at: serverStatePath)) as? [String: Any])
        let acctAAfterRecCancel = try #require((srvAfterRecCancel["accounts"] as? [String: Any])?["acc-A"] as? [String: Any])
        let epsAfterRecCancel = ((acctAAfterRecCancel["assignments"] as? [[String: Any]]) ?? []).compactMap { $0["endpoint"] as? String }
        #expect(!epsAfterRecCancel.contains("m-s-rec-cancel-1"), "Cancelled reconcile persist MUST unassign claimed ghost endpoint (zero zombie billing)")

        // --- Part 2 (P0): `.persistSession` crash inside reconcileWithWorker MUST invalidate dead assignWorker AND persist directly ---
        let crashMarker2 = dir.appendingPathComponent("persist-crash-2.marker")
        try AtomicFileStore.writeAtomically(
            try JSONSerialization.data(withJSONObject: ["mode": "crash_once", "marker_path": crashMarker2.path]),
            to: stateAddHookPath,
            permissions: 0o600
        )
        let recCrashClaim = try await runner.allocateSession(
            request: ComputeAllocationRequest(accountID: "acct-A", sessionName: "rec-crash", accelerator: .a100, requestHighMem: false, require80GB: false)
        )
        #expect(recCrashClaim.endpoint == "m-s-rec-crash-2")
        let crashedAssignPID = try #require(pid_t(try await waitForFile(crashMarker2).trimmingCharacters(in: .whitespacesAndNewlines)))
        #expect(await waitUntilPIDDead(crashedAssignPID), "Crashed assignWorker during reconcile persist MUST be invalidated and reaped")
        let stateURLA = try await coordinator.accountStateFileURL(for: "acct-A")
        let stateAfterCrashPersist = try #require(try JSONSerialization.jsonObject(with: try AtomicFileStore.readData(at: stateURLA)) as? [String: Any])
        let recCrashEntry = try #require(stateAfterCrashPersist["rec-crash"] as? [String: Any])
        #expect((recCrashEntry["endpoint"] as? String) == "m-s-rec-crash-2")
        #expect((recCrashEntry["token"] as? String) == "tok-rc2")

        // Follow-up assign seamlessly respawns a fresh assignWorker with a new PID.
        let afterCrash = try await runner.allocateSession(
            request: ComputeAllocationRequest(accountID: "acct-A", sessionName: "rec-after", accelerator: .a100, requestHighMem: false, require80GB: false)
        )
        #expect(afterCrash.endpoint == "m-s-rec-after-crash-3")
        let liveAssignPIDA = try #require(readJSONLEvents(at: workerLogPath).last(where: { ($0["event"] as? String) == "assign_done" && ($0["acct"] as? String) == "acc-A" }).flatMap { ($0["pid"] as? NSNumber)?.int32Value })
        #expect(liveAssignPIDA != crashedAssignPID)

        // --- Part 3 (P1-3a): Cancelled sendWarmWorkerControlRPC MUST invalidate & reap doomed controlWorker immediately (zero stale-worker reuse / CLI fallback) ---
        _ = try await runner.fetchUsage(accountID: "acct-A")
        let ctrlPIDA1 = try #require(readJSONLEvents(at: workerLogPath).last(where: { ($0["event"] as? String) == "usage" && ($0["acct"] as? String) == "acc-A" }).flatMap { ($0["pid"] as? NSNumber)?.int32Value })
        let usageGateMarker = dir.appendingPathComponent("usage-gate.marker")
        let usageGateRelease = dir.appendingPathComponent("usage-gate.release")
        var srvForUsageGate = try #require(try JSONSerialization.jsonObject(with: try AtomicFileStore.readData(at: serverStatePath)) as? [String: Any])
        var acctsForUsageGate = try #require(srvForUsageGate["accounts"] as? [String: Any])
        var acctAForUsageGate = try #require(acctsForUsageGate["acc-A"] as? [String: Any])
        acctAForUsageGate["usage_gate_once"] = ["marker_path": usageGateMarker.path, "release_path": usageGateRelease.path, "timeout": 10.0]
        acctsForUsageGate["acc-A"] = acctAForUsageGate
        srvForUsageGate["accounts"] = acctsForUsageGate
        try AtomicFileStore.writeAtomically(try JSONSerialization.data(withJSONObject: srvForUsageGate), to: serverStatePath, permissions: 0o600)

        let cancelUsageTask = Task { try await runner.fetchUsage(accountID: "acct-A") }
        _ = try await waitForFile(usageGateMarker)
        cancelUsageTask.cancel()
        await #expect(throws: ComputeBackendError.cancelled) {
            _ = try await cancelUsageTask.value
        }
        #expect(await waitUntilPIDDead(ctrlPIDA1), "Cancelled control RPC MUST reap doomed controlWorker synchronously")
        let freshUsage = try await runner.fetchUsage(accountID: "acct-A")
        #expect(abs(freshUsage.balanceCU - 200.0) < 0.01)
        let ctrlPIDA2 = try #require(readJSONLEvents(at: workerLogPath).last(where: { ($0["event"] as? String) == "usage" && ($0["acct"] as? String) == "acc-A" }).flatMap { ($0["pid"] as? NSNumber)?.int32Value })
        #expect(ctrlPIDA2 != ctrlPIDA1, "Follow-up control RPC MUST spawn a fresh controlWorker cleanly")

        // --- Part 4 (P2-4): Invalidating an in-flight worker startup MUST throw .cancelled and NEVER spuriously call global prepareAccountSlot ---
        let initMarkerB = dir.appendingPathComponent("init-b.marker")
        let initReleaseB = dir.appendingPathComponent("init-b.release")
        try AtomicFileStore.writeAtomically(
            try JSONSerialization.data(withJSONObject: ["target_acct": "acc-B", "marker_path": initMarkerB.path, "release_path": initReleaseB.path, "timeout": 10.0]),
            to: clientInitHookPath,
            permissions: 0o600
        )
        let blockedUsageBTask = Task { try await runner.fetchUsage(accountID: "acct-B") }
        _ = try await waitForFile(initMarkerB)
        await runner.invalidateWorkers(forAccountID: "acct-B")
        await #expect(throws: ComputeBackendError.cancelled) {
            _ = try await blockedUsageBTask.value
        }
        try? FileManager.default.removeItem(at: clientInitHookPath)
        #expect(keyringBridgeCalls.withLock { $0 }.isEmpty, "Startup invalidation MUST NOT fall back to bare CLI prepareAccountSlot")
        let keyringMid = try JSONDecoder().decode([String: String].self, from: try AtomicFileStore.readData(at: keyringFile))
        #expect(keyringMid["google-colab-cli::oauth_token"] == tokenA)

        // --- Part 5 (P1-3b): Cold-start ensureWorker OAuth failure MUST invalidate sibling lane & mark account isExpired == true ---
        // Invalidate acct-A controlWorker ONLY (by crashing/removing slot token AFTER keeping assignWorker alive -> verify cold-start control OAuth kills liveAssignPIDA).
        // First shut down acct-A's controlWorker cleanly by cycling, or simply keep assignWorker alive on a fresh runner for deterministic cold-start control OAuth:
        let runnerOAuth = ColabCLIRunner(
            paths: paths,
            slotCoordinator: coordinator,
            secretStore: ComputeSecretStore(paths: paths),
            proxyConfigProvider: { ProxyConfig(routingMode: .direct) },
            toolchainProvider: { snapshot },
            baseEnvironmentProvider: { baseEnv },
            homeDirectoryURL: fakeHome,
            logCenter: nil
        )
        defer { Task { await runnerOAuth.shutdownLocalSubprocessesOnly() } }
        var srvForOAuth = try #require(try JSONSerialization.jsonObject(with: try AtomicFileStore.readData(at: serverStatePath)) as? [String: Any])
        var acctsForOAuth = try #require(srvForOAuth["accounts"] as? [String: Any])
        var acctAForOAuth = try #require(acctsForOAuth["acc-A"] as? [String: Any])
        acctAForOAuth["queue"] = [["type": "ok", "endpoint": "m-s-oauth-warm"]]
        acctsForOAuth["acc-A"] = acctAForOAuth
        srvForOAuth["accounts"] = acctsForOAuth
        try AtomicFileStore.writeAtomically(try JSONSerialization.data(withJSONObject: srvForOAuth), to: serverStatePath, permissions: 0o600)

        _ = try await runnerOAuth.allocateSession(
            request: ComputeAllocationRequest(accountID: "acct-A", sessionName: "oauth-warm", accelerator: .t4, requestHighMem: false, require80GB: false)
        )
        let siblingAssignPID = try #require(readJSONLEvents(at: workerLogPath).last(where: { ($0["event"] as? String) == "assign_done" && ($0["acct"] as? String) == "acc-A" }).flatMap { ($0["pid"] as? NSNumber)?.int32Value })
        #expect(kill(siblingAssignPID, 0) == 0)

        // Remove acct-A isolated Keychain slot so cold-starting controlWorker throws .oauthAuthorizationRequired inside ensureWorker!
        try AtomicFileStore.writeAtomically(
            try JSONEncoder().encode([
                "google-colab-cli::oauth_token": tokenA,
                "dev.himalaya.colab.slot::acct-B": tokenB
            ]),
            to: keyringFile,
            permissions: 0o600
        )
        await #expect(throws: ComputeBackendError.oauthAuthorizationRequired) {
            _ = try await runnerOAuth.fetchUsage(accountID: "acct-A")
        }
        #expect(await waitUntilPIDDead(siblingAssignPID), "Cold-start control OAuth failure MUST invalidate sibling assignWorker lane")
        let acctAAfterOAuth = try #require(try await coordinator.listAccounts().first(where: { $0.id == "acct-A" }))
        #expect(acctAAfterOAuth.isExpired == true, "Cold-start control OAuth failure MUST mark account isExpired == true")

        // Restore tokenA and verify Part 6 (P0): persistSessionRecordDirectly under cancelled Task + isAppTerminating == true ACTUALLY writes colab-state.json!
        try AtomicFileStore.writeAtomically(
            try JSONEncoder().encode([
                "google-colab-cli::oauth_token": tokenA,
                "dev.himalaya.colab.slot::acct-A": tokenA,
                "dev.himalaya.colab.slot::acct-B": tokenB
            ]),
            to: keyringFile,
            permissions: 0o600
        )
        let runnerTerm = ColabCLIRunner(
            paths: paths,
            slotCoordinator: coordinator,
            secretStore: ComputeSecretStore(paths: paths),
            proxyConfigProvider: { ProxyConfig(routingMode: .direct) },
            toolchainProvider: { snapshot },
            baseEnvironmentProvider: { baseEnv },
            homeDirectoryURL: fakeHome,
            logCenter: nil
        )
        defer { Task { await runnerTerm.shutdownLocalSubprocessesOnly() } }
        let persistMarkerTerm = dir.appendingPathComponent("persist-term.marker")
        let persistReleaseTerm = dir.appendingPathComponent("persist-term.release")
        var srvTerm = try #require(try JSONSerialization.jsonObject(with: try AtomicFileStore.readData(at: serverStatePath)) as? [String: Any])
        var acctsTerm = try #require(srvTerm["accounts"] as? [String: Any])
        var acctATerm = try #require(acctsTerm["acc-A"] as? [String: Any])
        acctATerm["queue"] = [["type": "ghost_read_timeout_match", "endpoint": "m-s-term-persist-1", "token": "tok-term-real"]]
        acctsTerm["acc-A"] = acctATerm
        srvTerm["accounts"] = acctsTerm
        try AtomicFileStore.writeAtomically(try JSONSerialization.data(withJSONObject: srvTerm), to: serverStatePath, permissions: 0o600)
        try AtomicFileStore.writeAtomically(
            try JSONSerialization.data(withJSONObject: ["mode": "gate_wait", "marker_path": persistMarkerTerm.path, "release_path": persistReleaseTerm.path, "timeout": 10.0]),
            to: stateAddHookPath,
            permissions: 0o600
        )

        let termRecTask = Task {
            try await runnerTerm.allocateSession(
                request: ComputeAllocationRequest(accountID: "acct-A", sessionName: "term-rec-persist", accelerator: .a100, requestHighMem: false, require80GB: false)
            )
        }
        _ = try await waitForFile(persistMarkerTerm)
        runnerTerm.markAppTerminating()
        termRecTask.cancel()
        await #expect(throws: ComputeBackendError.cancelled) {
            _ = try await termRecTask.value
        }
        try? FileManager.default.removeItem(at: stateAddHookPath)

        // Verify uncancelled persistSessionRecordDirectly ACTUALLY persisted endpoint + token into colab-state.json AND zero unassign occurred!
        let stateAfterTerm = try #require(try JSONSerialization.jsonObject(with: try AtomicFileStore.readData(at: stateURLA)) as? [String: Any])
        let termEntry = try #require(stateAfterTerm["term-rec-persist"] as? [String: Any])
        #expect((termEntry["endpoint"] as? String) == "m-s-term-persist-1")
        #expect((termEntry["token"] as? String) == "tok-term-real")
        let srvAfterTerm = try #require(try JSONSerialization.jsonObject(with: try AtomicFileStore.readData(at: serverStatePath)) as? [String: Any])
        let acctAAfterTerm = try #require((srvAfterTerm["accounts"] as? [String: Any])?["acc-A"] as? [String: Any])
        let epsAfterTerm = ((acctAAfterTerm["assignments"] as? [[String: Any]]) ?? []).compactMap { $0["endpoint"] as? String }
        #expect(epsAfterTerm.contains("m-s-term-persist-1"), "App termination during reconcile persist MUST preserve VM with zero unassign")

        #expect(keyringBridgeCalls.withLock { $0 }.isEmpty, "Zero global prepareAccountSlot calls across all Carbon regression checks")
    }

    // MARK: - 40. Carbon Wave A [P0-1]: startAndWaitReady timeout deadlock fix + Python creds.refresh timeout

    @Test("40. Carbon P0-1: hung AssignWorkerProcess startAndWaitReady times out <2s, kills subprocess, releases locks; Python creds.refresh respects timeout_sec")
    func carbonP01WorkerStartTimeoutKillsSubprocessAndCredsRefreshTimeout() async throws {
        let dir = try makeTempDir("carbon-p01")
        defer { try? FileManager.default.removeItem(at: dir) }

        let py = try python3URL()
        let fakeHome = dir.appendingPathComponent("home", isDirectory: true)
        let appSupportRoot = dir.appendingPathComponent("app-support", isDirectory: true)
        let siteDir = dir.appendingPathComponent("site", isDirectory: true)
        let keyringFile = dir.appendingPathComponent("keyring.json")
        let hungPIDFile = dir.appendingPathComponent("hung-worker.pid")
        let serverStatePath = dir.appendingPathComponent("server.json")
        let workerLogPath = dir.appendingPathComponent("worker.jsonl")
        try FileManager.default.createDirectory(at: fakeHome, withIntermediateDirectories: true)
        try installFakeKeyringModule(in: siteDir)
        try installMultiAccountMockColabCLIPackage(in: siteDir, serverStatePath: serverStatePath, workerLogPath: workerLogPath)

        let tokenA = #"{"token":"acc-A","refresh_token":"rt-A","client_id":"cid"}"#
        try AtomicFileStore.writeAtomically(
            try JSONEncoder().encode([
                "google-colab-cli::oauth_token": tokenA,
                "dev.himalaya.colab.slot::acct-A": tokenA
            ]),
            to: keyringFile,
            permissions: 0o600
        )

        // 1. Subprocess that records its PID immediately (<2ms via /bin/sh) and hangs forever without printing `ready`.
        let hungPython = dir.appendingPathComponent("hung-python")
        let hungScript = """
        #!/bin/sh
        echo "$$" > \(String(reflecting: hungPIDFile.path))
        exec sleep 60
        """
        try writeExecutable(hungScript, at: hungPython)

        let fakeColab = dir.appendingPathComponent("colab")
        try writeExecutable(
            """
            #!\(py.path)
            import json, sys
            if "usage" in sys.argv:
                print(json.dumps({"balance_cu": 77.5, "usage_rate_cu_per_hour": 1.5, "active_assignments": 0}))
                sys.exit(0)
            sys.exit(0)
            """,
            at: fakeColab
        )

        let paths = AppSupportPaths(rootURL: appSupportRoot)
        try paths.ensureBaseDirectories()
        let regJSON = #"{"schemaVersion":1,"accounts":[{"id":"acct-A","email":"a@example.com","isActive":true,"isExpired":false}]}"#
        try AtomicFileStore.writeAtomically(
            Data(regJSON.utf8),
            to: paths.computeAccountsDirectoryURL.appendingPathComponent("accounts.json"),
            permissions: 0o600
        )

        let baseEnv: [String: String] = ["PATH": "/usr/bin:/bin", "PYTHONPATH": siteDir.path, "FAKE_KEYRING_PATH": keyringFile.path]
        let hungSnapshot = ColabToolchainSnapshot(colabExecutableURL: fakeColab, cliPythonURL: hungPython, pySocksAvailable: true, cloudflaredURL: nil)
        let realSnapshot = ColabToolchainSnapshot(colabExecutableURL: fakeColab, cliPythonURL: py, pySocksAvailable: true, cloudflaredURL: nil)
        let useRealPython = OSAllocatedUnfairLock(initialState: false)

        let coordinator = ColabSlotCoordinator(
            paths: paths,
            proxyConfigProvider: { ProxyConfig(routingMode: .direct) },
            toolchainProvider: { realSnapshot },
            baseEnvironmentProvider: { baseEnv },
            homeDirectoryURL: fakeHome,
            logCenter: nil
        )
        let runner = ColabCLIRunner(
            paths: paths,
            slotCoordinator: coordinator,
            secretStore: ComputeSecretStore(paths: paths),
            proxyConfigProvider: { ProxyConfig(routingMode: .direct) },
            toolchainProvider: { useRealPython.withLock { $0 } ? realSnapshot : hungSnapshot },
            baseEnvironmentProvider: { baseEnv },
            homeDirectoryURL: fakeHome,
            workerStartupTimeout: .milliseconds(600),
            logCenter: nil
        )
        defer { Task { await runner.shutdownLocalSubprocessesOnly() } }

        // Worker never prints `ready` -> MUST time out cleanly in [0.5s, 5.0s] (anti-vacuous: proves 600ms timeout fired vs 60s hang, generous for 3-vCPU CI), kill hung PID, and release locks!
        let started = ContinuousClock.now
        let usage = try await runner.fetchUsage(accountID: "acct-A")
        let elapsed = ContinuousClock.now - started
        #expect(elapsed >= .milliseconds(500), "Anti-vacuous check: hung worker must actually hit workerStartupTimeout (600ms), took \(elapsed)")
        #expect(elapsed < .seconds(5), "startAndWaitReady timeout MUST converge well under 5s (zero permanent 60s deadlock), took \(elapsed)")
        #expect(abs(usage.balanceCU - 77.5) < 0.01)

        let hungPID = try #require(pid_t(try await waitForFile(hungPIDFile).trimmingCharacters(in: .whitespacesAndNewlines)))
        #expect(await waitUntilPIDDead(hungPID, timeoutSeconds: 5.0), "Timed-out hung worker PID \(hungPID) MUST be terminated")

        // Verify locks (`inFlightWorkerStarts` / `accountAssignLocks`) are completely released by running a real worker RPC!
        useRealPython.withLock { $0 = true }
        let seed: [String: Any] = ["accounts": ["acc-A": ["balance_cu": 123.0, "burn_rate": 2.0, "assignments": [], "queue": [["type": "ok", "endpoint": "m-s-after-timeout"]]]]]
        try AtomicFileStore.writeAtomically(try JSONSerialization.data(withJSONObject: seed), to: serverStatePath, permissions: 0o600)
        let alloc = try await runner.allocateSession(
            request: ComputeAllocationRequest(accountID: "acct-A", sessionName: "post-timeout", accelerator: .t4, requestHighMem: false, require80GB: false)
        )
        #expect(alloc.endpoint == "m-s-after-timeout")

        // 2. Python `_build_slot_client_and_creds` hung `creds.refresh(Request())` MUST obey `--timeout` and emit `proxy_offline` (not hang!).
        let refreshSite = dir.appendingPathComponent("refresh-site", isDirectory: true)
        try installFakeKeyringModule(in: refreshSite)
        let pkgDir = refreshSite.appendingPathComponent("colab_cli", isDirectory: true)
        try FileManager.default.createDirectory(at: pkgDir, withIntermediateDirectories: true)
        try AtomicFileStore.writeAtomically(Data("".utf8), to: pkgDir.appendingPathComponent("__init__.py"), permissions: 0o600)
        try AtomicFileStore.writeAtomically(
            Data("""
            import time
            class Credentials:
                def __init__(self, info):
                    self.expired = True
                    self.refresh_token = info.get("refresh_token")
                    self.token = info.get("token")
                @classmethod
                def from_authorized_user_info(cls, info): return cls(info)
                def refresh(self, req):
                    time.sleep(30)
            class Request:
                def __init__(self, session=None): self.session = session
            class _GReq:
                class AuthorizedSession:
                    def __init__(self, creds): self.credentials = creds
            requests = _GReq
            """.utf8),
            to: pkgDir.appendingPathComponent("auth.py"),
            permissions: 0o600
        )
        try AtomicFileStore.writeAtomically(
            Data("""
            class Prod: pass
            class Accelerator: pass
            class PostAssignmentResponse: pass
            class Shape:
                STANDARD = type("S", (), {"name": "STANDARD"})()
            class Variant: pass
            def resolve_assign_shape(*a, **kw): return Shape.STANDARD
            class Client:
                def __init__(self, env, sess): self.session = sess
            """.utf8),
            to: pkgDir.appendingPathComponent("client.py"),
            permissions: 0o600
        )
        try AtomicFileStore.writeAtomically(
            Data("""
            class SessionState: pass
            class StateStore:
                def __init__(self, path): self.path = path
            """.utf8),
            to: pkgDir.appendingPathComponent("state.py"),
            permissions: 0o600
        )
        let refreshStart = ContinuousClock.now
        let refreshOut = await AsyncProcessRunner.run(
            executable: py,
            arguments: ["-u", "-c", ColabPythonBridgeScripts.colabAssignWorker, "--config", dir.appendingPathComponent("state.json").path, "--account-id", "acct-A", "--timeout", "0.5"],
            environment: ["PATH": "/usr/bin:/bin", "PYTHONPATH": refreshSite.path, "FAKE_KEYRING_PATH": keyringFile.path],
            timeout: .seconds(5)
        )
        let refreshElapsed = ContinuousClock.now - refreshStart
        #expect(!refreshOut.timedOut, "Python creds.refresh MUST time out internally via timeout_sec, not hit outer 5s kill")
        #expect(refreshElapsed < .seconds(3.5), "Bounded creds.refresh timeout took too long: \(refreshElapsed)")
        #expect(refreshOut.stdout.contains(#""error_code":"proxy_offline""#), "Hung creds.refresh must map to proxy_offline, got: \(refreshOut.stdout) | \(refreshOut.stderr)")
    }

    // MARK: - 41. Carbon Wave A [P0-4 + Upgrade #2]: Cross-process flock key-level merge stress test

    @Test("41. Carbon P0-4: 40 concurrent cross-process Python & Swift writers preserve 100% of sibling keys, kernel_id/session_id, fresher tokens, and valid JSON")
    func carbonP04CrossProcessFlockKeyLevelMergeStress() async throws {
        let dir = try makeTempDir("carbon-p04-flock")
        defer { try? FileManager.default.removeItem(at: dir) }

        let py = try python3URL()
        let siteDir = dir.appendingPathComponent("site", isDirectory: true)
        let stateURL = dir.appendingPathComponent("colab-state.json")
        let pkgDir = siteDir.appendingPathComponent("colab_cli", isDirectory: true)
        try FileManager.default.createDirectory(at: pkgDir, withIntermediateDirectories: true)
        try AtomicFileStore.writeAtomically(Data("".utf8), to: pkgDir.appendingPathComponent("__init__.py"), permissions: 0o600)

        // Deliberately non-atomic, racy upstream StateStore._save (simulating unhardened colab_cli!) to prove
        // our `_install_flock_state_store_patch` monkey-patch serializes cross-process access and merges keys safely!
        try AtomicFileStore.writeAtomically(
            Data("""
            import json, os, time
            class SessionState:
                def __init__(self, name, endpoint="", token="", url="", token_expires_at=None, kernel_id=None, session_id=None, **_kw):
                    self.name = name
                    self.endpoint = endpoint
                    self.token = token
                    self.url = url
                    self.token_expires_at = token_expires_at
                    self.kernel_id = kernel_id
                    self.session_id = session_id
                def to_dict(self):
                    d = {"name": self.name, "endpoint": self.endpoint, "token": self.token, "url": self.url}
                    if self.token_expires_at is not None: d["token_expires_at"] = self.token_expires_at
                    if self.kernel_id is not None: d["kernel_id"] = self.kernel_id
                    if self.session_id is not None: d["session_id"] = self.session_id
                    return d
            class StateStore:
                def __init__(self, path):
                    self.path = path
                    os.makedirs(os.path.dirname(path) or ".", exist_ok=True)
                def _load(self):
                    if not os.path.exists(self.path): return {}
                    with open(self.path, "r", encoding="utf-8") as fh:
                        txt = fh.read().strip()
                    return {k: SessionState(**v) for k, v in json.loads(txt).items()} if txt else {}
                def add(self, s):
                    cur = self._load()
                    cur[s.name] = s
                    with open(self.path, "w", encoding="utf-8") as fh:
                        json.dump({k: v.to_dict() for k, v in cur.items()}, fh)
                def remove(self, name):
                    cur = self._load()
                    if name in cur: del cur[name]
                    with open(self.path, "w", encoding="utf-8") as fh:
                        json.dump({k: v.to_dict() for k, v in cur.items()}, fh)
                def get(self, name): return self._load().get(name)
                def list(self): return self._load()
            """.utf8),
            to: pkgDir.appendingPathComponent("state.py"),
            permissions: 0o600
        )

        // Seed an anchor session with `kernel_id`, `session_id`, and a fresh 2030 token to verify zero clobbering/rollback!
        let seedObj: [String: Any] = [
            "anchor-slot": [
                "name": "anchor-slot",
                "endpoint": "m-s-anchor-1",
                "token": "tok-fresher-2030",
                "token_expires_at": "2030-01-01T12:00:00+00:00",
                "url": "https://anchor.example",
                "kernel_id": "kern-keep-42",
                "session_id": "sess-keep-99"
            ]
        ]
        try AtomicFileStore.writeAtomically(try JSONSerialization.data(withJSONObject: seedObj, options: [.prettyPrinted]), to: stateURL, permissions: 0o600)

        // Build a Python writer driver that loads our exact production `_install_flock_state_store_patch` from `proxyGuard`.
        let driverPy = dir.appendingPathComponent("writer_driver.py")
        let driverSrc = """
        import json, os, sys
        ns = {}
        exec(compile(open(sys.argv[1], "r", encoding="utf-8").read(), "proxy_guard.py", "exec"), ns)
        ns["_install_flock_state_store_patch"]()
        from colab_cli.state import SessionState, StateStore
        store = StateStore(sys.argv[2])
        idx = int(sys.argv[3])
        store.add(SessionState(name=f"py-slot-{idx}", endpoint=f"m-s-py-{idx}", token=f"tok-py-{idx}", url=f"https://py-{idx}.example"))
        # Simultaneously attempt a stale-token/empty-kernel write against anchor-slot; key-merge MUST preserve kernel_id, session_id & fresher 2030 token!
        if idx % 4 == 0:
            store.add(SessionState(name="anchor-slot", endpoint="m-s-anchor-1", token="tok-stale-2025", token_expires_at="2025-01-01T00:00:00+00:00", url="", kernel_id=None, session_id=None))
        """
        try AtomicFileStore.writeAtomically(Data(driverSrc.utf8), to: driverPy, permissions: 0o600)
        let pgFile = dir.appendingPathComponent("proxy_guard.py")
        try AtomicFileStore.writeAtomically(Data(ColabPythonBridgeScripts.proxyGuard.utf8), to: pgFile, permissions: 0o600)

        let pyWriterCount = 24
        let swiftWriterCount = 16
        let env = ["PATH": "/usr/bin:/bin", "PYTHONPATH": siteDir.path]

        let failures = await withTaskGroup(of: Bool.self, returning: Int.self) { group in
            for idx in 0..<pyWriterCount {
                group.addTask {
                    let out = await AsyncProcessRunner.run(
                        executable: py,
                        arguments: [driverPy.path, pgFile.path, stateURL.path, "\(idx)"],
                        environment: env,
                        timeout: .seconds(20)
                    )
                    return out.exitCode == 0 && !out.timedOut
                }
            }
            for idx in 0..<swiftWriterCount {
                group.addTask {
                    do {
                        try await ColabCLIRunner.withPOSIXStateFileLock(stateFileURL: stateURL) {
                            var obj: [String: Any] = [:]
                            if let raw = try? AtomicFileStore.readData(at: stateURL),
                               let parsed = try? JSONSerialization.jsonObject(with: raw) as? [String: Any]
                            {
                                obj = parsed
                            }
                            obj["swift-slot-\(idx)"] = [
                                "name": "swift-slot-\(idx)",
                                "endpoint": "m-s-swift-\(idx)",
                                "token": "tok-swift-\(idx)",
                                "url": "https://swift-\(idx).example"
                            ]
                            try AtomicFileStore.writeAtomically(
                                try JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]),
                                to: stateURL,
                                permissions: 0o600
                            )
                        }
                        return true
                    } catch {
                        return false
                    }
                }
            }
            var bad = 0
            for await ok in group where !ok { bad += 1 }
            return bad
        }
        #expect(failures == 0, "All 40 concurrent Python + Swift state writers must succeed without error")

        let finalData = try AtomicFileStore.readData(at: stateURL)
        let finalJSON = try #require(try JSONSerialization.jsonObject(with: finalData) as? [String: Any], "colab-state.json must remain 100% valid JSON after 40 concurrent cross-process writers")
        for idx in 0..<pyWriterCount {
            let row = try #require(finalJSON["py-slot-\(idx)"] as? [String: Any], "Lost Python key py-slot-\(idx)!")
            #expect((row["endpoint"] as? String) == "m-s-py-\(idx)")
        }
        for idx in 0..<swiftWriterCount {
            let row = try #require(finalJSON["swift-slot-\(idx)"] as? [String: Any], "Lost Swift key swift-slot-\(idx)!")
            #expect((row["endpoint"] as? String) == "m-s-swift-\(idx)")
        }
        let anchor = try #require(finalJSON["anchor-slot"] as? [String: Any])
        #expect((anchor["kernel_id"] as? String) == "kern-keep-42", "Key-level merge MUST preserve kernel_id")
        #expect((anchor["session_id"] as? String) == "sess-keep-99", "Key-level merge MUST preserve session_id")
        #expect((anchor["token"] as? String) == "tok-fresher-2030", "Key-level merge MUST preserve strictly fresher proxy token")
        #expect((anchor["token_expires_at"] as? String) == "2030-01-01T12:00:00+00:00")
        #expect((anchor["url"] as? String) == "https://anchor.example", "Key-level merge MUST preserve non-empty url")
        #expect(FileManager.default.fileExists(atPath: stateURL.path + ".himalaya.lock"), "Sibling colab-state.json.himalaya.lock must be created")

        // P2-1 regression check: a stale in-memory StateStore whose `remove("already-deleted")` overwrites the file
        // when `"already-deleted"` is absent on disk MUST NOT wipe concurrent sibling keys!
        let staleRemoveOut = await AsyncProcessRunner.run(
            executable: py,
            arguments: [
                "-c",
                """
                import json, sys
                ns = {}
                exec(compile(open(sys.argv[1], "r", encoding="utf-8").read(), "proxy_guard.py", "exec"), ns)
                class StaleMemoryStore:
                    def __init__(self, path):
                        self.path = path
                        self.cached = {"already-deleted": {"name": "already-deleted", "endpoint": "m-s-old"}}
                    def remove(self, name):
                        self.cached.pop(name, None)
                        with open(self.path, "w", encoding="utf-8") as fh:
                            json.dump(self.cached, fh)
                ns["_himalaya_patch_store_class"](StaleMemoryStore)
                StaleMemoryStore(sys.argv[2]).remove("already-deleted")
                """,
                pgFile.path,
                stateURL.path
            ],
            environment: env,
            timeout: .seconds(10)
        )
        #expect(staleRemoveOut.exitCode == 0, "Stale remove script failed: \(staleRemoveOut.stderr)")
        let afterStaleRemove = try #require(try JSONSerialization.jsonObject(with: try AtomicFileStore.readData(at: stateURL)) as? [String: Any])
        #expect(afterStaleRemove["anchor-slot"] != nil, "P2-1: _locked_remove on already-deleted key MUST NOT wipe sibling anchor-slot")
        #expect(afterStaleRemove["py-slot-0"] != nil, "P2-1: _locked_remove on already-deleted key MUST NOT wipe sibling py-slot-0")
        #expect(afterStaleRemove["swift-slot-0"] != nil, "P2-1: _locked_remove on already-deleted key MUST NOT wipe sibling swift-slot-0")
    }

    // MARK: - 42. Carbon Wave A [P0-5 + P1-5 + Upgrade #3]: Parallel fast shutdown (<600ms) + inFlightTunnelSessions reentrancy

    @Test("42. Carbon P0-5 & P1-5: 4+ tunnels shut down in parallel under termination (<800ms, 0 orphans) and concurrent openLocalTunnel reentrancy succeeds cleanly")
    func carbonP05ParallelShutdownAndP15InFlightTunnelReentrancy() async throws {
        let dir = try makeTempDir("carbon-p05-p15")
        defer { try? FileManager.default.removeItem(at: dir) }

        let py = try python3URL()
        let fakeHome = dir.appendingPathComponent("home", isDirectory: true)
        let appSupportRoot = dir.appendingPathComponent("app-support", isDirectory: true)
        let siteDir = dir.appendingPathComponent("site", isDirectory: true)
        let keyringFile = dir.appendingPathComponent("keyring.json")
        let slowCloseFlag = dir.appendingPathComponent("slow-eof.flag")
        let bindMarkerFile = dir.appendingPathComponent("reentry-bind.marker")
        let bindReleaseFile = dir.appendingPathComponent("reentry-bind.release")
        let pidLogFile = dir.appendingPathComponent("ssh-pids.log")
        try FileManager.default.createDirectory(at: fakeHome, withIntermediateDirectories: true)
        try installFakeKeyringModule(in: siteDir)

        let tokenA = #"{"token":"acc-A","refresh_token":"rt-A","client_id":"cid"}"#
        try AtomicFileStore.writeAtomically(
            try JSONEncoder().encode(["google-colab-cli::oauth_token": tokenA, "dev.himalaya.colab.slot::acct-A": tokenA]),
            to: keyringFile,
            permissions: 0o600
        )

        // Fake ssh: binds the requested `-L 127.0.0.1:<port>:...` port, logs its PID, and honors SIGTERM immediately
        // (while optionally ignoring stdin EOF to exercise the <=350ms fast-shutdown EOF cap in parallel!).
        let fakeSSH = dir.appendingPathComponent("fake-ssh")
        let fakeSSHScript = """
        #!\(py.path)
        import os, signal, socket, sys, time
        with open(\(String(reflecting: pidLogFile.path)), "a") as fh:
            fh.write(f"{os.getpid()}\\n")
        port = None
        for i, a in enumerate(sys.argv):
            if a == "-L" and i + 1 < len(sys.argv):
                parts = sys.argv[i + 1].split(":")
                if len(parts) >= 2: port = int(parts[1])
        signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
        if os.environ.get("REENTRY_DELAY_ONCE") == "1" and not os.path.exists(\(String(reflecting: bindMarkerFile.path))):
            srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
            srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            srv.bind(("127.0.0.1", port))
            # Deliberately do NOT listen yet (holds port bound so Call 2 would fail EADDRINUSE if Call 1 wasn't reaped!).
            with open(\(String(reflecting: bindMarkerFile.path)), "w") as fh:
                fh.write(str(os.getpid()))
            while not os.path.exists(\(String(reflecting: bindReleaseFile.path))):
                time.sleep(0.02)
            srv.close()
            sys.exit(0)
        srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        srv.bind(("127.0.0.1", port))
        srv.listen(8)
        while True:
            time.sleep(0.05)
        """
        try writeExecutable(fakeSSHScript, at: fakeSSH)

        let fakeColab = dir.appendingPathComponent("colab")
        try writeExecutable("#!\(py.path)\nimport sys\nsys.exit(0)\n", at: fakeColab)
        let paths = AppSupportPaths(rootURL: appSupportRoot)
        try paths.ensureBaseDirectories()
        try AtomicFileStore.writeAtomically(
            Data(#"{"schemaVersion":1,"accounts":[{"id":"acct-A","email":"a@example.com","isActive":true,"isExpired":false}]}"#.utf8),
            to: paths.computeAccountsDirectoryURL.appendingPathComponent("accounts.json"),
            permissions: 0o600
        )

        let reentryEnvFlag = OSAllocatedUnfairLock(initialState: false)
        let snapshot = ColabToolchainSnapshot(colabExecutableURL: fakeColab, cliPythonURL: py, pySocksAvailable: true, cloudflaredURL: nil)
        let coordinator = ColabSlotCoordinator(
            paths: paths,
            proxyConfigProvider: { ProxyConfig(routingMode: .direct) },
            toolchainProvider: { snapshot },
            baseEnvironmentProvider: { ["PATH": "/usr/bin:/bin", "PYTHONPATH": siteDir.path, "FAKE_KEYRING_PATH": keyringFile.path] },
            homeDirectoryURL: fakeHome,
            logCenter: nil
        )
        let runner = ColabCLIRunner(
            paths: paths,
            slotCoordinator: coordinator,
            secretStore: ComputeSecretStore(paths: paths),
            proxyConfigProvider: { ProxyConfig(routingMode: .direct) },
            toolchainProvider: { snapshot },
            baseEnvironmentProvider: {
                var env = ["PATH": "/usr/bin:/bin", "PYTHONPATH": siteDir.path, "FAKE_KEYRING_PATH": keyringFile.path]
                if reentryEnvFlag.withLock({ $0 }) { env["REENTRY_DELAY_ONCE"] = "1" }
                return env
            },
            homeDirectoryURL: fakeHome,
            sshExecutableURL: fakeSSH,
            tunnelStartupGracePeriod: .seconds(6),
            logCenter: nil
        )

        // Part A0 (P1-1): Per-generation ControlPath isolation prevents Gen 1 teardown from unlinking Gen 2's live socket!
        let sockBase = URL(fileURLWithPath: "/tmp/hm-gen-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: sockBase, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: sockBase) }
        let cpGen1 = try #require(ColabCLIRunner.makeControlSocketPath(homeDirectory: fakeHome, endpoint: "m-s-reentry-1", generation: 1, baseDirectory: sockBase.path))
        let cpGen2 = try #require(ColabCLIRunner.makeControlSocketPath(homeDirectory: fakeHome, endpoint: "m-s-reentry-1", generation: 2, baseDirectory: sockBase.path))
        #expect(cpGen1 != cpGen2, "Distinct tunnel generations for same endpoint MUST produce distinct ControlPath sockets")
        #expect(cpGen1.utf8.count < 95 && cpGen2.utf8.count < 95)
        try AtomicFileStore.writeAtomically(Data("g1".utf8), to: URL(fileURLWithPath: cpGen1), permissions: 0o600)
        try AtomicFileStore.writeAtomically(Data("g2".utf8), to: URL(fileURLWithPath: cpGen2), permissions: 0o600)
        _ = Darwin.unlink(cpGen1)
        #expect(FileManager.default.fileExists(atPath: cpGen2), "Unlinking Gen 1 ControlPath MUST NEVER delete Gen 2's live socket")

        // Part A (P1-5): Concurrent openLocalTunnel for SAME endpoint & port: Call 1 holds bound port in startup, Call 2 reaps Call 1 cleanly and succeeds!
        let sharedPort = try reserveFreeLoopbackPort()
        reentryEnvFlag.withLock { $0 = true }
        let call1Task = Task {
            try await runner.openLocalTunnel(accountID: "acct-A", sessionName: "re-sess", endpoint: "m-s-reentry-1", localPort: sharedPort, remotePort: 8000)
        }
        let call1ChildPID = try #require(pid_t(try await waitForFile(bindMarkerFile).trimmingCharacters(in: .whitespacesAndNewlines)))
        reentryEnvFlag.withLock { $0 = false }

        let handle2 = try await runner.openLocalTunnel(accountID: "acct-A", sessionName: "re-sess", endpoint: "m-s-reentry-1", localPort: sharedPort, remotePort: 8000)
        #expect(handle2.localPort == sharedPort)
        #expect(await runner.isLocalTunnelAlive(endpoint: "m-s-reentry-1") == true)
        #expect(await waitUntilPIDDead(call1ChildPID, timeoutSeconds: 5.0), "Call 2 MUST reap Call 1's inFlightTunnelSessions process before binding")
        await #expect(throws: ComputeBackendError.cancelled) {
            _ = try await call1Task.value
        }
        await runner.closeLocalTunnel(endpoint: "m-s-reentry-1")

        // Part A2 (P1-3): Interrupting an in-flight `openLocalTunnel` via `lockTunnelForShutdown` MUST release `inFlightTunnelPortsByEndpoint` so another endpoint can immediately reuse the same localPort!
        try? FileManager.default.removeItem(at: bindMarkerFile)
        let lockReusePort = try reserveFreeLoopbackPort()
        reentryEnvFlag.withLock { $0 = true }
        let lockedOpenTask = Task {
            try await runner.openLocalTunnel(accountID: "acct-A", sessionName: "lock-sess-1", endpoint: "m-s-lock-port-1", localPort: lockReusePort, remotePort: 8000)
        }
        let lockedChildPID = try #require(pid_t(try await waitForFile(bindMarkerFile).trimmingCharacters(in: .whitespacesAndNewlines)))
        reentryEnvFlag.withLock { $0 = false }

        await runner.lockTunnelForShutdown(endpoint: "m-s-lock-port-1")
        #expect(await waitUntilPIDDead(lockedChildPID, timeoutSeconds: 5.0))
        await #expect(throws: ComputeBackendError.cancelled) {
            _ = try await lockedOpenTask.value
        }
        let reusedHandle = try await runner.openLocalTunnel(accountID: "acct-A", sessionName: "lock-sess-2", endpoint: "m-s-lock-port-2", localPort: lockReusePort, remotePort: 8000)
        #expect(reusedHandle.localPort == lockReusePort, "P1-3: lockTunnelForShutdown must release inFlightTunnelPortsByEndpoint so sibling endpoint can immediately reuse localPort")
        await runner.closeLocalTunnel(endpoint: "m-s-lock-port-2")

        // Part B (P0-5 + Upgrade #3 + P1-4): 6 active tunnels under `markAppTerminating()` shut down IN PARALLEL in <1500ms (serial would be >= 1.8s..13s!) with 0 orphan PIDs!
        try AtomicFileStore.writeAtomically(Data("1".utf8), to: slowCloseFlag, permissions: 0o600)
        var ports: [Int] = []
        while ports.count < 6 {
            let candidate = try reserveFreeLoopbackPort()
            if !ports.contains(candidate) { ports.append(candidate) }
        }
        var tunnelPIDs: [pid_t] = []
        for idx in 0..<6 {
            let h = try await runner.openLocalTunnel(
                accountID: "acct-A",
                sessionName: "slot-\(idx)",
                endpoint: "m-s-par-\(idx)",
                localPort: ports[idx],
                remotePort: 8000
            )
            tunnelPIDs.append(h.tunnelPID)
        }
        #expect(tunnelPIDs.count == 6)

        runner.markAppTerminating()
        let shutdownStart = ContinuousClock.now
        await runner.shutdownLocalSubprocessesOnly()
        let shutdownElapsed = ContinuousClock.now - shutdownStart
        #expect(shutdownElapsed < .milliseconds(1_500), "6 tunnels MUST shut down in parallel under termination (<1500ms vs >=1.8s..13s serial), took \(shutdownElapsed)")

        // Verify ALL 4 tunnel leaders AND every recorded fake-ssh child PID are dead (0 orphans!).
        for pid in tunnelPIDs {
            #expect(await waitUntilPIDDead(pid, timeoutSeconds: 3.0), "Tunnel guard PID \(pid) leaked after shutdown")
        }
        let loggedPIDs = String(decoding: try AtomicFileStore.readData(at: pidLogFile), as: UTF8.self)
            .components(separatedBy: .newlines)
            .compactMap { pid_t($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        #expect(loggedPIDs.count >= 4)
        for childPID in loggedPIDs {
            #expect(await waitUntilPIDDead(childPID, timeoutSeconds: 3.0), "Fake SSH child PID \(childPID) leaked after parallel shutdown")
        }
    }

    // MARK: - 43. Carbon Wave A [P0-6 + P2-4]: Uncancelled swap.cancel delivery & Cloudflare cancel cleanup + timeout alignment

    @Test("43. Carbon P0-6 & P2-4: cancelling bootstrapWorkload delivers swap.cancel to remote; cancelling openCloudflareExposure stops remote cloudflared and respects termination")
    func carbonP06SwapCancelDeliveryAndP24CloudflareCancelCleanup() async throws {
        let dir = try makeTempDir("carbon-p06-p24")
        defer { try? FileManager.default.removeItem(at: dir) }

        let py = try python3URL()
        let fakeHome = dir.appendingPathComponent("home", isDirectory: true)
        let appSupportRoot = dir.appendingPathComponent("app-support", isDirectory: true)
        let siteDir = dir.appendingPathComponent("site", isDirectory: true)
        let keyringFile = dir.appendingPathComponent("keyring.json")
        let remoteStateDir = dir.appendingPathComponent("remote-himalaya", isDirectory: true)
        let swapCancelReachedMarker = dir.appendingPathComponent("swap-cancel-reached.marker")
        let cfStartMarker = dir.appendingPathComponent("cf-start.marker")
        let cfStopReachedMarker = dir.appendingPathComponent("cf-stop-reached.marker")
        let cfTimeoutArgsLog = dir.appendingPathComponent("cf-args.log")
        try FileManager.default.createDirectory(at: fakeHome, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: remoteStateDir, withIntermediateDirectories: true)
        try installFakeKeyringModule(in: siteDir)

        let tokenA = #"{"token":"acc-A","refresh_token":"rt-A","client_id":"cid"}"#
        try AtomicFileStore.writeAtomically(
            try JSONEncoder().encode(["google-colab-cli::oauth_token": tokenA, "dev.himalaya.colab.slot::acct-A": tokenA]),
            to: keyringFile,
            permissions: 0o600
        )

        // Fake colab CLI whose `exec` inspects stdin script:
        // - detached swap launcher -> returns HIMALAYA_SWAPD_LAUNCHED:{"epoch":1,"pid":1111}
        // - workload reconcile -> returns downloading phase so bootstrapWorkload enters poll loop
        // - swap.cancel script -> actually executes it against `remoteStateDir` and marks `swapCancelReachedMarker`!
        // - cloudflare start script -> records `--timeout` arg, signals `cfStartMarker`, and blocks until cancelled
        // - cloudflare stop (`HIMALAYA_PID_STOP`) -> marks `cfStopReachedMarker`!
        let fakeColab = dir.appendingPathComponent("colab")
        let fakeColabSrc = """
        #!\(py.path)
        import json, os, sys, time
        if "exec" in sys.argv:
            payload = sys.stdin.read()
            if "HIMALAYA_SWAPD_LAUNCHED:" in payload:
                with open(os.path.join(\(String(reflecting: remoteStateDir.path)), "swap.epoch"), "w") as fh:
                    fh.write("1\\n")
                print('HIMALAYA_SWAPD_LAUNCHED:{"epoch":1,"pid":1111}', flush=True)
                sys.exit(0)
            if "HIMALAYA_WORKLOAD_STATE:" in payload:
                print('HIMALAYA_WORKLOAD_STATE:{"epoch":1,"phase":"downloading","stage":"pullingModel","progress":0.25,"old_server_stopped":false,"is_process_alive":false,"is_healthy":false}', flush=True)
                sys.exit(0)
            if "HIMALAYA_SWAP_CANCELLED:" in payload:
                os.environ["HIMALAYA_STATE_DIR"] = \(String(reflecting: remoteStateDir.path))
                exec(compile(payload, "swap_cancel.py", "exec"), {})
                with open(\(String(reflecting: swapCancelReachedMarker.path)), "w") as fh:
                    fh.write("cancelled")
                sys.exit(0)
            if "HIMALAYA_CF_URL:" in payload:
                with open(\(String(reflecting: cfTimeoutArgsLog.path)), "w") as fh:
                    fh.write(" ".join(sys.argv))
                with open(\(String(reflecting: cfStartMarker.path)), "w") as fh:
                    fh.write("started")
                time.sleep(30)
                sys.exit(0)
            if "HIMALAYA_PID_STOP:" in payload:
                with open(\(String(reflecting: cfStopReachedMarker.path)), "w") as fh:
                    fh.write("stopped")
                print('HIMALAYA_PID_STOP:{"stopped":true}', flush=True)
                sys.exit(0)
        sys.exit(0)
        """
        try writeExecutable(fakeColabSrc, at: fakeColab)
        try installFakeColabCLIBridge(in: siteDir, delegatingTo: fakeColab)

        let paths = AppSupportPaths(rootURL: appSupportRoot)
        try paths.ensureBaseDirectories()
        try AtomicFileStore.writeAtomically(
            Data(#"{"schemaVersion":1,"accounts":[{"id":"acct-A","email":"a@example.com","isActive":true,"isExpired":false}]}"#.utf8),
            to: paths.computeAccountsDirectoryURL.appendingPathComponent("accounts.json"),
            permissions: 0o600
        )

        let baseEnv = ["PATH": "/usr/bin:/bin", "PYTHONPATH": siteDir.path, "FAKE_KEYRING_PATH": keyringFile.path]
        let snapshot = ColabToolchainSnapshot(colabExecutableURL: fakeColab, cliPythonURL: py, pySocksAvailable: true, cloudflaredURL: nil)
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
            workloadPollInterval: .milliseconds(50),
            logCenter: nil
        )
        defer { Task { await runner.shutdownLocalSubprocessesOnly() } }

        // 1. P0-6: Cancel `bootstrapWorkload` while polling detached `swapd` -> `swap.cancel` MUST be written to remote!
        let sawDownloading = OSAllocatedUnfairLock(initialState: false)
        let (dlStream, dlCont) = AsyncStream.makeStream(of: Void.self)
        let bootTask = Task {
            try await runner.bootstrapWorkload(
                accountID: "acct-A",
                sessionName: "swap-cancel-sess",
                config: ComputeDraftConfig.defaultConfig(for: .llm)
            ) { progress in
                if progress.stage == .pullingModel {
                    let first = sawDownloading.withLock { done -> Bool in
                        guard !done else { return false }; done = true; return true
                    }
                    if first { dlCont.yield(); dlCont.finish() }
                }
            }
        }
        for await _ in dlStream { break }
        bootTask.cancel()
        await #expect(throws: ComputeBackendError.cancelled) {
            try await bootTask.value
        }

        let cancelMarker = try await waitForFile(swapCancelReachedMarker, timeoutSeconds: 5.0)
        #expect(cancelMarker == "cancelled", "Uncancelled requestCancelRemoteSwap MUST execute remote swap.cancel script on bootstrapWorkload cancel")
        let cancelFile = remoteStateDir.appendingPathComponent("swap.cancel")
        #expect(FileManager.default.fileExists(atPath: cancelFile.path), "/tmp/himalaya/swap.cancel MUST actually be written to disk")
        #expect(String(decoding: try AtomicFileStore.readData(at: cancelFile), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) == "1")

        // 2. P2-4: Cancel `openCloudflareExposure` -> verify `--timeout 60` alignment AND uncancelled remote `cloudflared` stop!
        let cfTask = Task {
            try await runner.openCloudflareExposure(accountID: "acct-A", sessionName: "swap-cancel-sess", remotePort: 8000, exposureMinutes: 30)
        }
        _ = try await waitForFile(cfStartMarker, timeoutSeconds: 5.0)
        cfTask.cancel()
        await #expect(throws: ComputeBackendError.cancelled) {
            _ = try await cfTask.value
        }
        let cfArgs = String(decoding: try AtomicFileStore.readData(at: cfTimeoutArgsLog), as: UTF8.self)
        #expect(cfArgs.contains("--timeout 60"), "openCloudflareExposure must pass aligned --timeout 60, got: \(cfArgs)")
        let cfStopMarker = try await waitForFile(cfStopReachedMarker, timeoutSeconds: 5.0)
        #expect(cfStopMarker == "stopped", "Cancelling openCloudflareExposure (!isAppTerminating) MUST stop orphaned remote cloudflared")
    }

    // MARK: - 44. Carbon Wave A [P1-1 + Upgrade #1 + P0-2 + P0-3]: Event-driven tunnel liveness, single-RTT account_sync, near-expiry refresh & in-flight allocation exclusion

    @Test("44. Carbon P1-1, P0-2 & P0-3: zero ssh -O check spawns on live tunnel, single-RTT account_sync, near-expiry token auto-refresh, and in-flight 80GB VRAM allocation excluded from scans")
    func carbonP11EventDrivenTunnelAccountSyncNearExpiryAndP03InFlightExclusion() async throws {
        let dir = try makeTempDir("carbon-p11-p03")
        defer { try? FileManager.default.removeItem(at: dir) }

        let py = try python3URL()
        let fakeHome = dir.appendingPathComponent("home", isDirectory: true)
        let appSupportRoot = dir.appendingPathComponent("app-support", isDirectory: true)
        let siteDir = dir.appendingPathComponent("site", isDirectory: true)
        let keyringFile = dir.appendingPathComponent("keyring.json")
        let serverStatePath = dir.appendingPathComponent("server.json")
        let workerLogPath = dir.appendingPathComponent("worker.jsonl")
        let sshInvocationsLog = dir.appendingPathComponent("ssh-invocations.log")
        let vramMarker = dir.appendingPathComponent("vram-probe.marker")
        let vramRelease = dir.appendingPathComponent("vram-probe.release")
        let hbObservedTokenFile = dir.appendingPathComponent("hb-observed-token.txt")
        try FileManager.default.createDirectory(at: fakeHome, withIntermediateDirectories: true)
        try installFakeKeyringModule(in: siteDir)
        try installMultiAccountMockColabCLIPackage(in: siteDir, serverStatePath: serverStatePath, workerLogPath: workerLogPath)

        let tokenA = #"{"token":"acc-A","refresh_token":"rt-A","client_id":"cid"}"#
        try AtomicFileStore.writeAtomically(
            try JSONEncoder().encode(["google-colab-cli::oauth_token": tokenA, "dev.himalaya.colab.slot::acct-A": tokenA]),
            to: keyringFile,
            permissions: 0o600
        )

        let fakeColab = dir.appendingPathComponent("colab")
        let fakeColabSrc = """
        #!\(py.path)
        import json, os, sys, time
        if "exec" in sys.argv:
            payload = sys.stdin.read()
            cfg = None
            for i, a in enumerate(sys.argv):
                if a == "--config" and i + 1 < len(sys.argv): cfg = sys.argv[i + 1]
            if "HIMALAYA_VRAM_MIB:" in payload:
                with open(\(String(reflecting: vramMarker.path)), "w") as fh:
                    fh.write("probing")
                dl = time.monotonic() + 10.0
                while not os.path.exists(\(String(reflecting: vramRelease.path))) and time.monotonic() < dl:
                    time.sleep(0.02)
                print("HIMALAYA_VRAM_MIB:81920", flush=True)
                sys.exit(0)
            if "HIMALAYA_KERNEL_HEARTBEAT_OK" in payload:
                sess = None
                for i, a in enumerate(sys.argv):
                    if a == "-s" and i + 1 < len(sys.argv): sess = sys.argv[i + 1]
                tok = ""
                if cfg and os.path.exists(cfg):
                    st = json.load(open(cfg))
                    tok = (st.get(sess or "live-hb-sess") or {}).get("token", "")
                with open(\(String(reflecting: hbObservedTokenFile.path)), "w") as fh:
                    fh.write(tok)
                print("HIMALAYA_KERNEL_HEARTBEAT_OK", flush=True)
                sys.exit(0)
        sys.exit(0)
        """
        try writeExecutable(fakeColabSrc, at: fakeColab)
        try installFakeColabCLIBridge(in: siteDir, delegatingTo: fakeColab, overwriteClient: false)

        let fakeSSH = dir.appendingPathComponent("fake-ssh")
        try writeExecutable(
            """
            #!\(py.path)
            import os, signal, socket, sys, time
            with open(\(String(reflecting: sshInvocationsLog.path)), "a") as fh:
                fh.write(" ".join(sys.argv[1:]) + "\\n")
            if "-O" in sys.argv:
                sys.exit(99)
            port = None
            for i, a in enumerate(sys.argv):
                if a == "-L" and i + 1 < len(sys.argv):
                    port = int(sys.argv[i + 1].split(":")[1])
            signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
            srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
            srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            srv.bind(("127.0.0.1", port))
            srv.listen(8)
            while True:
                time.sleep(0.05)
            """,
            at: fakeSSH
        )

        let paths = AppSupportPaths(rootURL: appSupportRoot)
        try paths.ensureBaseDirectories()
        try AtomicFileStore.writeAtomically(
            Data(#"{"schemaVersion":1,"accounts":[{"id":"acct-A","email":"a@example.com","isActive":true,"isExpired":false}]}"#.utf8),
            to: paths.computeAccountsDirectoryURL.appendingPathComponent("accounts.json"),
            permissions: 0o600
        )

        let freshExpiry = "2030-06-01T12:00:00+00:00"
        let seed: [String: Any] = [
            "accounts": [
                "acc-A": [
                    "balance_cu": 188.25,
                    "burn_rate": 13.1,
                    "assignments": [
                        [
                            "endpoint": "m-s-existing-live",
                            "accelerator": "A100",
                            "high_mem": true,
                            "token": "tok-fresh-from-sync",
                            "url": "https://us-central1-colab.example",
                            "expires_at_iso": freshExpiry
                        ]
                    ],
                    "queue": [
                        ["type": "ok", "endpoint": "m-s-vram-inflight", "token": "tok-vram-1"]
                    ]
                ]
            ]
        ]
        try AtomicFileStore.writeAtomically(try JSONSerialization.data(withJSONObject: seed), to: serverStatePath, permissions: 0o600)

        let stateURL = try paths.computeAccountStateFileURL(accountID: "acct-A")
        try ComputeInfraHelpers.ensurePrivateDirectory(stateURL.deletingLastPathComponent())
        let staleLocalState: [String: Any] = [
            "live-hb-sess": [
                "name": "live-hb-sess",
                "endpoint": "m-s-existing-live",
                "token": "tok-expired-old",
                "token_expires_at": "2020-01-01T00:00:00+00:00",
                "url": "https://us-central1-colab.example",
                "kernel_id": "kern-preserve-1"
            ]
        ]
        try AtomicFileStore.writeAtomically(try JSONSerialization.data(withJSONObject: staleLocalState), to: stateURL, permissions: 0o600)

        let baseEnv = ["PATH": "/usr/bin:/bin", "PYTHONPATH": siteDir.path, "FAKE_KEYRING_PATH": keyringFile.path]
        let snapshot = ColabToolchainSnapshot(colabExecutableURL: fakeColab, cliPythonURL: py, pySocksAvailable: true, cloudflaredURL: nil)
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
            logCenter: nil
        )
        let service = LiveComputeBackendService(
            proxyConfigProvider: { ProxyConfig(routingMode: .direct) },
            logCenter: nil,
            appSupportPaths: paths,
            slotCoordinator: coordinator,
            cliRunner: runner,
            homeDirectoryURL: fakeHome,
            baseEnvironmentProvider: { baseEnv }
        )
        defer { Task { await runner.shutdownLocalSubprocessesOnly() } }

        // 1. P0-2 / Upgrade #1: Near-expiry token (<10m / expired) auto-refreshes via warm .control worker BEFORE proxy_guard heartbeat runs!
        _ = try await runner.sendKernelHeartbeat(accountID: "acct-A", sessionName: "live-hb-sess", endpoint: "m-s-existing-live")
        let observedToken = String(decoding: try AtomicFileStore.readData(at: hbObservedTokenFile), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(observedToken == "tok-fresh-from-sync", "Near-expiry token MUST be refreshed via warm control worker BEFORE proxy_guard runs, saw: \(observedToken)")

        // 1b. P1-2: Empty `token: ""` with NO `token_expires_at` (as seeded by adoptExternalSession / recoverManagedSession / retainLocalSessionBinding) MUST also trigger automatic pre-refresh!
        let adoptedName = try await runner.adoptExternalSession(accountID: "acct-A", endpoint: "m-s-existing-live")
        let emptyTokenRunner = ColabCLIRunner(
            paths: paths,
            slotCoordinator: coordinator,
            secretStore: ComputeSecretStore(paths: paths),
            proxyConfigProvider: { ProxyConfig(routingMode: .direct) },
            toolchainProvider: { snapshot },
            baseEnvironmentProvider: { baseEnv },
            homeDirectoryURL: fakeHome,
            sshExecutableURL: fakeSSH,
            logCenter: nil
        )
        defer { Task { await emptyTokenRunner.shutdownLocalSubprocessesOnly() } }
        try? FileManager.default.removeItem(at: hbObservedTokenFile)
        _ = try await emptyTokenRunner.sendKernelHeartbeat(accountID: "acct-A", sessionName: adoptedName, endpoint: "m-s-existing-live")
        let observedAdoptedToken = String(decoding: try AtomicFileStore.readData(at: hbObservedTokenFile), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(observedAdoptedToken == "tok-fresh-from-sync", "P1-2: empty-token / missing-expiry entry MUST auto-refresh before proxy_guard runs, saw: \(observedAdoptedToken)")
        await emptyTokenRunner.shutdownLocalSubprocessesOnly()

        // 2. Upgrade #1: Single-RTT `syncAccountUsageAndSessions` on `LiveComputeBackendService` returns usage + sessions and preserves kernel_id!
        let synced = try await service.syncAccountUsageAndSessions(accountID: "acct-A")
        #expect(abs(synced.usage.balanceCU - 188.25) < 0.01)
        #expect(abs(synced.usage.usageRateCUPerHour - 13.1) < 0.01)
        #expect(synced.sessions.count == 1)
        #expect(synced.sessions[0].endpoint == "m-s-existing-live")
        #expect(synced.sessions[0].sessionName == "live-hb-sess")
        let persistedAfterSync = try #require(try JSONSerialization.jsonObject(with: try AtomicFileStore.readData(at: stateURL)) as? [String: Any])
        let liveEntry = try #require(persistedAfterSync["live-hb-sess"] as? [String: Any])
        #expect((liveEntry["kernel_id"] as? String) == "kern-preserve-1")
        #expect((liveEntry["token_expires_at"] as? String) == freshExpiry)

        // 3. P1-1: Event-driven `isLocalTunnelAlive` spawns ZERO `ssh -O check` processes and immediately detects process exit!
        let port = try reserveFreeLoopbackPort()
        let handle = try await runner.openLocalTunnel(accountID: "acct-A", sessionName: "live-hb-sess", endpoint: "m-s-existing-live", localPort: port, remotePort: 8000)
        for _ in 0..<5 {
            #expect(await runner.isLocalTunnelAlive(endpoint: "m-s-existing-live") == true)
        }
        let sshLines = String(decoding: try AtomicFileStore.readData(at: sshInvocationsLog), as: UTF8.self)
            .components(separatedBy: .newlines).filter { !$0.isEmpty }
        #expect(sshLines.count == 1, "5x isLocalTunnelAlive calls MUST spawn ZERO extra ssh processes, saw: \(sshLines)")
        #expect(!sshLines.contains(where: { $0.contains("-O") }), "isLocalTunnelAlive must NEVER invoke ssh -O check")
        // Kill tunnel externally -> event-driven exit flips isLocalTunnelAlive to false!
        let tpid = handle.tunnelPID
        _ = kill(-tpid, SIGKILL)
        #expect(await waitUntilPIDDead(tpid, timeoutSeconds: 5.0))
        #expect(await runner.isLocalTunnelAlive(endpoint: "m-s-existing-live") == false)

        // 4. P0-3 (Infra): During 80GB VRAM probe inside `allocateSession`, `listServerSessions` & `syncAccountUsageAndSessions` MUST exclude the in-flight allocated session!
        let allocTask = Task {
            try await runner.allocateSession(
                request: ComputeAllocationRequest(accountID: "acct-A", sessionName: "inflight-a100", accelerator: .a100, requestHighMem: true, require80GB: true)
            )
        }
        _ = try await waitForFile(vramMarker, timeoutSeconds: 5.0)
        #expect(await runner.activeInFlightAllocatedSessionNames(for: "acct-A").contains("inflight-a100"))
        let listedDuringProbe = try await runner.listServerSessions(accountID: "acct-A")
        #expect(!listedDuringProbe.contains(where: { $0.endpoint == "m-s-vram-inflight" || $0.sessionName == "inflight-a100" }), "listServerSessions MUST exclude in-flight allocated session during VRAM probe")
        let syncedDuringProbe = try await runner.syncAccountUsageAndSessions(accountID: "acct-A")
        #expect(!syncedDuringProbe.sessions.contains(where: { $0.endpoint == "m-s-vram-inflight" || $0.sessionName == "inflight-a100" }), "syncAccountUsageAndSessions MUST exclude in-flight allocated session during VRAM probe")

        try AtomicFileStore.writeAtomically(Data("go".utf8), to: vramRelease, permissions: 0o600)
        let allocRes = try await allocTask.value
        #expect(allocRes.endpoint == "m-s-vram-inflight")
        #expect(allocRes.measuredVRAMGB == 80.0)
        #expect(await runner.activeInFlightAllocatedSessionNames(for: "acct-A").isEmpty)
        let listedAfterAlloc = try await runner.listServerSessions(accountID: "acct-A")
        #expect(listedAfterAlloc.contains(where: { $0.endpoint == "m-s-vram-inflight" }), "Once allocateSession returns, the endpoint becomes visible normally")
    }

    // MARK: - 45. Carbon Wave A [P1-3 + P1-6 + P1-7 + P2-5(a),(b),(d)]: Queued cancel, ghost state prune, removeAccount worker drain, OAuth busy error, keyring shim timeout & toolchain inFlightProbe coalescing

    @Test("45. Carbon P1-3, P1-6, P1-7 & P2-5: queued control cancel preserves live worker, cancelled VRAM probe prunes state for removeAccount, removeAccount drains workers before dir deletion, OAuth busy avoids expiry, keyring shim honors timeout, and toolchain probes coalesce")
    func carbonP13QueuedCancelP16PruneP17DrainAndP25Hardening() async throws {
        let dir = try makeTempDir("carbon-p13-p25")
        defer { try? FileManager.default.removeItem(at: dir) }

        let py = try python3URL()
        let fakeHome = dir.appendingPathComponent("home", isDirectory: true)
        let appSupportRoot = dir.appendingPathComponent("app-support", isDirectory: true)
        let siteDir = dir.appendingPathComponent("site", isDirectory: true)
        let keyringFile = dir.appendingPathComponent("keyring.json")
        let serverStatePath = dir.appendingPathComponent("server.json")
        let workerLogPath = dir.appendingPathComponent("worker.jsonl")
        let usageMarker = dir.appendingPathComponent("usage-a.marker")
        let usageRelease = dir.appendingPathComponent("usage-a.release")
        let vramCancelMarker = dir.appendingPathComponent("vram-cancel.marker")
        try FileManager.default.createDirectory(at: fakeHome, withIntermediateDirectories: true)
        try installFakeKeyringModule(in: siteDir)
        try installMultiAccountMockColabCLIPackage(in: siteDir, serverStatePath: serverStatePath, workerLogPath: workerLogPath)

        let tokenA = #"{"token":"acc-A","refresh_token":"rt-A","client_id":"cid"}"#
        let tokenB = #"{"token":"acc-B","refresh_token":"rt-B","client_id":"cid"}"#
        let tokenC = #"{"token":"acc-C","refresh_token":"rt-C","client_id":"cid"}"#
        try AtomicFileStore.writeAtomically(
            try JSONEncoder().encode([
                "google-colab-cli::oauth_token": tokenA,
                "dev.himalaya.colab.slot::acct-A": tokenA,
                "dev.himalaya.colab.slot::acct-B": tokenB,
                "dev.himalaya.colab.slot::acct-C": tokenC
            ]),
            to: keyringFile,
            permissions: 0o600
        )

        let fakeColab = dir.appendingPathComponent("colab")
        let fakeColabSrc = """
        #!\(py.path)
        import sys, time
        if "exec" in sys.argv:
            payload = sys.stdin.read()
            if "HIMALAYA_VRAM_MIB:" in payload:
                with open(\(String(reflecting: vramCancelMarker.path)), "w") as fh:
                    fh.write("probing")
                time.sleep(30)
                sys.exit(0)
        if "whoami" in sys.argv:
            print("To authorize colab-cli, open: https://accounts.google.com/o/oauth2/auth?client_id=test", flush=True)
            sys.stdin.readline()
            sys.exit(0)
        sys.exit(0)
        """
        try writeExecutable(fakeColabSrc, at: fakeColab)
        try installFakeColabCLIBridge(in: siteDir, delegatingTo: fakeColab, overwriteClient: false)

        let paths = AppSupportPaths(rootURL: appSupportRoot)
        try paths.ensureBaseDirectories()
        let regJSON = #"{"schemaVersion":1,"accounts":[{"id":"acct-A","email":"a@example.com","isActive":true,"isExpired":false},{"id":"acct-B","email":"b@example.com","isActive":false,"isExpired":false},{"id":"acct-C","email":"c@example.com","isActive":false,"isExpired":false}]}"#
        try AtomicFileStore.writeAtomically(
            Data(regJSON.utf8),
            to: paths.computeAccountsDirectoryURL.appendingPathComponent("accounts.json"),
            permissions: 0o600
        )

        let seed: [String: Any] = [
            "accounts": [
                "acc-A": [
                    "balance_cu": 250.0,
                    "burn_rate": 0.0,
                    "assignments": [],
                    "queue": [["type": "ok", "endpoint": "m-s-vram-ghost-1", "token": "tok-g1"]]
                ],
                "acc-B": [
                    "balance_cu": 90.0,
                    "burn_rate": 0.0,
                    "assignments": [],
                    "queue": []
                ]
            ]
        ]
        try AtomicFileStore.writeAtomically(try JSONSerialization.data(withJSONObject: seed), to: serverStatePath, permissions: 0o600)

        let baseEnv = ["PATH": "/usr/bin:/bin", "PYTHONPATH": siteDir.path, "FAKE_KEYRING_PATH": keyringFile.path]
        let snapshot = ColabToolchainSnapshot(colabExecutableURL: fakeColab, cliPythonURL: py, pySocksAvailable: true, cloudflaredURL: nil)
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
        defer { Task { await runner.shutdownLocalSubprocessesOnly() } }

        // 1. P1-3: Dual-caller queued cancellation on shared `.control` worker MUST NOT kill Caller A's live worker!
        _ = try await runner.fetchUsage(accountID: "acct-A")
        let ctrlPIDBefore = try #require(readJSONLEvents(at: workerLogPath).last(where: { ($0["event"] as? String) == "usage" && ($0["acct"] as? String) == "acc-A" }).flatMap { ($0["pid"] as? NSNumber)?.int32Value })

        var srvGate = try #require(try JSONSerialization.jsonObject(with: try AtomicFileStore.readData(at: serverStatePath)) as? [String: Any])
        var acctsGate = try #require(srvGate["accounts"] as? [String: Any])
        var acctAGate = try #require(acctsGate["acc-A"] as? [String: Any])
        acctAGate["usage_gate_once"] = ["marker_path": usageMarker.path, "release_path": usageRelease.path, "timeout": 10.0]
        acctsGate["acc-A"] = acctAGate
        srvGate["accounts"] = acctsGate
        try AtomicFileStore.writeAtomically(try JSONSerialization.data(withJSONObject: srvGate), to: serverStatePath, permissions: 0o600)

        let callerA = Task { try await runner.fetchUsage(accountID: "acct-A") }
        _ = try await waitForFile(usageMarker, timeoutSeconds: 5.0)

        // Caller B queues behind Caller A on the same `.control` worker's `commandLock`, then cancels while queued!
        let callerB = Task { try await runner.listServerSessions(accountID: "acct-A") }
        try await Task.sleep(for: .milliseconds(250))
        callerB.cancel()
        await #expect(throws: ComputeBackendError.cancelled) {
            _ = try await callerB.value
        }
        // Live `.control` worker MUST still be alive with the exact same PID, and Caller A completes cleanly!
        #expect(kill(ctrlPIDBefore, 0) == 0, "Cancelling queued Caller B MUST NOT kill live .control worker serving Caller A")
        try AtomicFileStore.writeAtomically(Data("go".utf8), to: usageRelease, permissions: 0o600)
        let usageA = try await callerA.value
        #expect(abs(usageA.balanceCU - 250.0) < 0.01)
        let ctrlPIDAfter = try #require(readJSONLEvents(at: workerLogPath).last(where: { ($0["event"] as? String) == "usage" && ($0["acct"] as? String) == "acc-A" }).flatMap { ($0["pid"] as? NSNumber)?.int32Value })
        #expect(ctrlPIDAfter == ctrlPIDBefore, "Caller A MUST finish undisturbed on the exact same .control worker PID")

        // 2. P1-6: Cancel during 80GB VRAM probe -> `unassignGhostEndpointsBounded` unassigns remotely AND prunes local colab-state.json so removeAccount is NOT permanently blocked!
        let vramAllocTask = Task {
            try await runner.allocateSession(
                request: ComputeAllocationRequest(accountID: "acct-A", sessionName: "vram-ghost-sess", accelerator: .a100, requestHighMem: true, require80GB: true)
            )
        }
        _ = try await waitForFile(vramCancelMarker, timeoutSeconds: 5.0)
        vramAllocTask.cancel()
        await #expect(throws: ComputeBackendError.cancelled) {
            _ = try await vramAllocTask.value
        }
        let stateURLA = try await coordinator.accountStateFileURL(for: "acct-A")
        let stateAfterVRAMCancel = try #require(try JSONSerialization.jsonObject(with: try AtomicFileStore.readData(at: stateURLA)) as? [String: Any])
        #expect(stateAfterVRAMCancel["vram-ghost-sess"] == nil, "P1-6: unassignGhostEndpointsBounded MUST prune cancelled 80GB VRAM session from colab-state.json")

        // 3. P2-5(a): While OAuth flow is active on another account, `prepareAccountSlot(accountID: "acct-A")` throws non-expiry `oauth_flow_in_progress` (NEVER `.oauthAuthorizationRequired`)!
        _ = try await coordinator.beginAccountAuthorization(reauthorizingAccountID: nil)
        await #expect(throws: ComputeBackendError.backendFailure(code: "oauth_flow_in_progress")) {
            _ = try await coordinator.prepareAccountSlot(accountID: "acct-A")
        }
        await coordinator.cancelAccountAuthorization()
        let acctAAfterBusy = try #require(try await coordinator.listAccounts().first(where: { $0.id == "acct-A" }))
        #expect(acctAAfterBusy.isExpired == false, "OAuth busy on another account must never mark healthy Account A expired")

        // 4. P1-7: `ColabSlotCoordinator.removeAccount(..., beforeRemovingDirectory:)` drains workers strictly BEFORE deleting `compute/accounts/<id>`!
        _ = try await runner.fetchUsage(accountID: "acct-B")
        let ctrlPIDB = try #require(readJSONLEvents(at: workerLogPath).last(where: { ($0["event"] as? String) == "usage" && ($0["acct"] as? String) == "acc-B" }).flatMap { ($0["pid"] as? NSNumber)?.int32Value })
        #expect(kill(ctrlPIDB, 0) == 0)

        let dirExistedDuringInvalidate = OSAllocatedUnfairLock<Bool?>(initialState: nil)
        let acctADir = try paths.computeAccountDirectoryURL(accountID: "acct-A")
        #expect(FileManager.default.fileExists(atPath: acctADir.path))
        // Removing acct-A (active, switching fallback to acct-B) simultaneously proves:
        // (a) P1-6 unblocked removeAccount after cancelled 80GB VRAM probe, and
        // (b) P1-7 worker invalidation runs BEFORE compute/accounts/acct-A directory deletion!
        try await coordinator.removeAccount(accountID: "acct-A", activeLease: nil) {
            dirExistedDuringInvalidate.withLock { $0 = FileManager.default.fileExists(atPath: acctADir.path) }
            await runner.invalidateWorkers(forAccountID: "acct-A")
        }
        #expect(dirExistedDuringInvalidate.withLock { $0 } == true, "Worker invalidation hook MUST execute BEFORE compute/accounts/<id> directory deletion")
        #expect(!FileManager.default.fileExists(atPath: acctADir.path), "compute/accounts/acct-A directory must be deleted after worker drain")
        #expect(await waitUntilPIDDead(ctrlPIDBefore, timeoutSeconds: 5.0), "Account A worker MUST be dead after removeAccount")

        // 5. P2-5(b): `proxyGuard` & `driveMountBridge` enforce `timeout_sec` on `_install_slot_keyring_shim` (fail fast with exit 4 / keyring_unavailable instead of hanging!).
        let slowKRDir = dir.appendingPathComponent("slow-kr-site", isDirectory: true)
        try FileManager.default.createDirectory(at: slowKRDir, withIntermediateDirectories: true)
        try AtomicFileStore.writeAtomically(
            Data("import time\ndef get_password(s, u): time.sleep(30)\n".utf8),
            to: slowKRDir.appendingPathComponent("keyring.py"),
            permissions: 0o600
        )
        let pgSlowStart = ContinuousClock.now
        let pgSlow = await AsyncProcessRunner.run(
            executable: py,
            arguments: ["-c", ColabPythonBridgeScripts.proxyGuard, "--himalaya-account-id", "acct-B", "sessions"],
            environment: ["PATH": "/usr/bin:/bin", "PYTHONPATH": slowKRDir.path, "HIMALAYA_KEYRING_TIMEOUT_SEC": "0.5"],
            timeout: .seconds(5)
        )
        #expect(pgSlow.exitCode == 4, "proxyGuard hung keyring must fail fast with exit 4, got \(pgSlow.exitCode) stderr=\(pgSlow.stderr)")
        #expect(pgSlow.stderr.contains("[himalaya-keyring-error]"))
        #expect(ContinuousClock.now - pgSlowStart < .seconds(3.5))

        let dmSlowStart = ContinuousClock.now
        let dmSlow = await AsyncProcessRunner.run(
            executable: py,
            arguments: ["-c", ColabPythonBridgeScripts.driveMountBridge, "--config", stateURLA.path, "-s", "s1", "--account-id", "acct-B", "--timeout", "1.0"],
            environment: ["PATH": "/usr/bin:/bin", "PYTHONPATH": slowKRDir.path],
            timeout: .seconds(5)
        )
        #expect(dmSlow.exitCode == 1)
        #expect(dmSlow.stdout.contains(#""error_code":"keyring_unavailable""#), "driveMountBridge hung keyring must emit keyring_unavailable, got: \(dmSlow.stdout)")
        #expect(ContinuousClock.now - dmSlowStart < .seconds(3.5))

        // 6. P2-5(d): Concurrent `inspectToolchain(forceRefresh: false)` + `runCheckItem(.cliToolchain)` coalesce onto `inFlightProbes` (1 Python probe, NOT 2!).
        let probeCalls = OSAllocatedUnfairLock(initialState: 0)
        let slowResolver = ColabToolchainResolver(processRunner: { exe, args, _, _ in
            if args.contains(where: { $0.contains("import socks") }) {
                probeCalls.withLock { $0 += 1 }
                try? await Task.sleep(for: .milliseconds(400))
                return SubprocessOutput(exitCode: 0, stdout: #"{"socks":true,"certifi":null,"version":"0.8.2","missingSymbols":[]}"#, stderr: "", timedOut: false)
            }
            return SubprocessOutput(exitCode: 0, stdout: "", stderr: "", timedOut: false)
        })
        let coalescingService = LiveComputeBackendService(
            proxyConfigProvider: { ProxyConfig(routingMode: .direct) },
            logCenter: nil,
            appSupportPaths: paths,
            toolchainResolver: slowResolver,
            slotCoordinator: coordinator,
            cliRunner: runner,
            homeDirectoryURL: fakeHome,
            baseEnvironmentProvider: { baseEnv },
            customColabPath: fakeColab.path,
            toolchainCacheTTL: .seconds(60)
        )
        async let r1 = coalescingService.inspectToolchain(requiresPySocks: false, forceRefresh: false)
        async let c1 = coalescingService.runCheckItem(.cliToolchain, accountID: "acct-B", requiresPySocks: false)
        let (report1, check1) = (try await r1, await c1)
        #expect(report1.colabVersion == "0.8.2")
        #expect(check1 == .passed)
        #expect(probeCalls.withLock { $0 } == 1, "P2-5(d): concurrent inspectToolchain + checkCLIToolchain MUST coalesce onto active inFlightProbes (expected 1 probe, got \(probeCalls.withLock { $0 }))")

        // 7. End-to-end P1-7 via LiveComputeBackendService.removeAccount: removing acct-B (falling back to acct-C) drains acct-B's live worker & deletes its directory!
        let acctBDir = try paths.computeAccountDirectoryURL(accountID: "acct-B")
        #expect(FileManager.default.fileExists(atPath: acctBDir.path))
        try await coalescingService.removeAccount(accountID: "acct-B")
        #expect(!FileManager.default.fileExists(atPath: acctBDir.path), "LiveComputeBackendService.removeAccount must delete acct-B directory after draining workers")
        #expect(await waitUntilPIDDead(ctrlPIDB, timeoutSeconds: 5.0), "LiveComputeBackendService.removeAccount must drain & terminate acct-B's warm worker")
    }

    // MARK: - 46. P0-2 Anti-False-Green Real Lock-Conflict & Fail-Closed SlotCoordinator Regressions

    @Test("46. P0-2: .himalaya.lock never deadlocks against SQLite ReadWriteLock (.lock) or legacy FileLock (.lock), canonicalizes symlinked parents, and SlotCoordinator fails closed")
    func p02RealLockConflictAndSlotCoordinatorFailClosed() async throws {
        let dir = try makeTempDir("p02-lock-conflict")
        defer { try? FileManager.default.removeItem(at: dir) }

        let py = try python3URL()
        let pgFile = dir.appendingPathComponent("proxy_guard.py")
        try AtomicFileStore.writeAtomically(Data(ColabPythonBridgeScripts.proxyGuard.utf8), to: pgFile, permissions: 0o600)

        // (a) Real SQLite PRAGMA journal_mode=MEMORY + BEGIN EXCLUSIVE TRANSACTION on self.path + ".lock"
        //     (exact filelock.ReadWriteLock 4.2.10 POSIX fcntl(F_SETLK) behavior used by google-colab-cli 0.8.0/0.8.1).
        //     Under the old `.lock` suffix this deadlocked 100% deterministically on macOS XNU!
        do {
            let subDir = dir.appendingPathComponent("sqlite-rwlock", isDirectory: true)
            let siteDir = subDir.appendingPathComponent("site", isDirectory: true)
            let pkgDir = siteDir.appendingPathComponent("colab_cli", isDirectory: true)
            let stateURL = subDir.appendingPathComponent("colab-state.json")
            try FileManager.default.createDirectory(at: pkgDir, withIntermediateDirectories: true)
            try AtomicFileStore.writeAtomically(Data("".utf8), to: pkgDir.appendingPathComponent("__init__.py"), permissions: 0o600)
            try AtomicFileStore.writeAtomically(
                Data("""
                import json, os, sqlite3

                class SessionState:
                    def __init__(self, name, endpoint="", token="", url="", **_kw):
                        self.name = name
                        self.endpoint = endpoint
                        self.token = token
                        self.url = url
                    def to_dict(self):
                        return {"name": self.name, "endpoint": self.endpoint, "token": self.token, "url": self.url}

                class StateStore:
                    def __init__(self, path):
                        self.path = path
                        self.lock_path = "%s.lock" % self.path
                        os.makedirs(os.path.dirname(path) or ".", exist_ok=True)
                    def _with_sqlite_lock(self, exclusive, fn):
                        conn = sqlite3.connect(self.lock_path, timeout=30.0, isolation_level=None)
                        try:
                            conn.execute("PRAGMA journal_mode=MEMORY")
                            conn.execute("BEGIN EXCLUSIVE TRANSACTION" if exclusive else "BEGIN DEFERRED TRANSACTION")
                            try:
                                res = fn()
                                conn.execute("COMMIT")
                                return res
                            except BaseException:
                                try: conn.execute("ROLLBACK")
                                except Exception: pass
                                raise
                        finally:
                            conn.close()
                    def _load_unlocked(self):
                        if not os.path.exists(self.path): return {}
                        with open(self.path, "r", encoding="utf-8") as fh:
                            txt = fh.read().strip()
                        return {k: SessionState(**v) for k, v in json.loads(txt).items()} if txt else {}
                    def add(self, s):
                        def _do():
                            cur = self._load_unlocked()
                            cur[s.name] = s
                            with open(self.path, "w", encoding="utf-8") as fh:
                                json.dump({k: v.to_dict() for k, v in cur.items()}, fh)
                        return self._with_sqlite_lock(True, _do)
                    def remove(self, name):
                        def _do():
                            cur = self._load_unlocked()
                            cur.pop(name, None)
                            with open(self.path, "w", encoding="utf-8") as fh:
                                json.dump({k: v.to_dict() for k, v in cur.items()}, fh)
                        return self._with_sqlite_lock(True, _do)
                    def get(self, name):
                        return self._with_sqlite_lock(False, lambda: self._load_unlocked().get(name))
                    def list(self):
                        return self._with_sqlite_lock(False, self._load_unlocked)
                """.utf8),
                to: pkgDir.appendingPathComponent("state.py"),
                permissions: 0o600
            )

            let driverPy = subDir.appendingPathComponent("sqlite_driver.py")
            try AtomicFileStore.writeAtomically(
                Data("""
                import sys
                ns = {}
                exec(compile(open(sys.argv[1], "r", encoding="utf-8").read(), "proxy_guard.py", "exec"), ns)
                ns["_install_flock_state_store_patch"]()
                from colab_cli.state import SessionState, StateStore
                store = StateStore(sys.argv[2])
                idx = int(sys.argv[3])
                store.add(SessionState(name=f"sq-py-{idx}", endpoint=f"m-s-sq-py-{idx}", token=f"tok-{idx}", url="https://sq.example"))
                got = store.get(f"sq-py-{idx}")
                assert got is not None and got.endpoint == f"m-s-sq-py-{idx}"
                listed = store.list()
                assert f"sq-py-{idx}" in listed
                """.utf8),
                to: driverPy,
                permissions: 0o600
            )

            let env = ["PATH": "/usr/bin:/bin", "PYTHONPATH": siteDir.path]
            // Single-process roundtrip MUST finish promptly without 30s SQLite self-deadlock (generous ceiling for 3-vCPU CI runners).
            let singleStart = ContinuousClock.now
            let singleOut = await AsyncProcessRunner.run(
                executable: py,
                arguments: [driverPy.path, pgFile.path, stateURL.path, "0"],
                environment: env,
                timeout: .seconds(10)
            )
            let singleElapsed = ContinuousClock.now - singleStart
            #expect(singleOut.exitCode == 0 && !singleOut.timedOut, "SQLite ReadWriteLock single roundtrip deadlocked/failed: stderr=\(singleOut.stderr)")
            #expect(singleElapsed < .seconds(8), "SQLite ReadWriteLock roundtrip took \(singleElapsed) (expected <8s)")

            // Concurrent Python (SQLite .lock) + Swift (withPOSIXStateFileLock .himalaya.lock) writers.
            let concurrentStart = ContinuousClock.now
            let failures = await withTaskGroup(of: Bool.self, returning: Int.self) { group in
                for idx in 1...6 {
                    group.addTask {
                        let out = await AsyncProcessRunner.run(
                            executable: py,
                            arguments: [driverPy.path, pgFile.path, stateURL.path, "\(idx)"],
                            environment: env,
                            timeout: .seconds(15)
                        )
                        return out.exitCode == 0 && !out.timedOut
                    }
                }
                for idx in 0..<6 {
                    group.addTask {
                        do {
                            try await ColabCLIRunner.withPOSIXStateFileLock(stateFileURL: stateURL, timeout: .seconds(12)) {
                                var obj: [String: Any] = [:]
                                if let raw = try? AtomicFileStore.readData(at: stateURL),
                                   let parsed = try? JSONSerialization.jsonObject(with: raw) as? [String: Any]
                                {
                                    obj = parsed
                                }
                                obj["sq-sw-\(idx)"] = ["name": "sq-sw-\(idx)", "endpoint": "m-s-sq-sw-\(idx)", "token": "t", "url": "https://sw.example"]
                                try AtomicFileStore.writeAtomically(
                                    try JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]),
                                    to: stateURL,
                                    permissions: 0o600
                                )
                            }
                            return true
                        } catch { return false }
                    }
                }
                var bad = 0
                for await ok in group where !ok { bad += 1 }
                return bad
            }
            #expect(failures == 0, "All concurrent SQLite ReadWriteLock Python + Swift writers must succeed with 0 deadlocks")
            #expect(ContinuousClock.now - concurrentStart < .seconds(15))
            let finalJSON = try #require(try JSONSerialization.jsonObject(with: try AtomicFileStore.readData(at: stateURL)) as? [String: Any])
            for idx in 0...6 { #expect(finalJSON["sq-py-\(idx)"] != nil, "Lost SQLite Python key sq-py-\(idx)") }
            for idx in 0..<6 { #expect(finalJSON["sq-sw-\(idx)"] != nil, "Lost SQLite Swift key sq-sw-\(idx)") }
            #expect(FileManager.default.fileExists(atPath: stateURL.path + ".himalaya.lock"))
            #expect(FileManager.default.fileExists(atPath: stateURL.path + ".lock"))
        }

        // (b) Legacy filelock.FileLock using fcntl.flock(LOCK_EX) on self.path + ".lock".
        do {
            let subDir = dir.appendingPathComponent("legacy-flock", isDirectory: true)
            let siteDir = subDir.appendingPathComponent("site", isDirectory: true)
            let pkgDir = siteDir.appendingPathComponent("colab_cli", isDirectory: true)
            let stateURL = subDir.appendingPathComponent("colab-state.json")
            try FileManager.default.createDirectory(at: pkgDir, withIntermediateDirectories: true)
            try AtomicFileStore.writeAtomically(Data("".utf8), to: pkgDir.appendingPathComponent("__init__.py"), permissions: 0o600)
            try AtomicFileStore.writeAtomically(
                Data("""
                import fcntl, json, os

                class SessionState:
                    def __init__(self, name, endpoint="", token="", url="", **_kw):
                        self.name = name; self.endpoint = endpoint; self.token = token; self.url = url
                    def to_dict(self):
                        return {"name": self.name, "endpoint": self.endpoint, "token": self.token, "url": self.url}

                class StateStore:
                    def __init__(self, path):
                        self.path = path
                        self.lock_path = "%s.lock" % self.path
                        os.makedirs(os.path.dirname(path) or ".", exist_ok=True)
                    def _with_legacy_flock(self, fn):
                        fd = os.open(self.lock_path, os.O_RDWR | os.O_CREAT, 0o600)
                        try:
                            fcntl.flock(fd, fcntl.LOCK_EX)
                            try: return fn()
                            finally: fcntl.flock(fd, fcntl.LOCK_UN)
                        finally:
                            os.close(fd)
                    def _load_unlocked(self):
                        if not os.path.exists(self.path): return {}
                        with open(self.path, "r", encoding="utf-8") as fh:
                            txt = fh.read().strip()
                        return {k: SessionState(**v) for k, v in json.loads(txt).items()} if txt else {}
                    def add(self, s):
                        def _do():
                            cur = self._load_unlocked(); cur[s.name] = s
                            with open(self.path, "w", encoding="utf-8") as fh:
                                json.dump({k: v.to_dict() for k, v in cur.items()}, fh)
                        return self._with_legacy_flock(_do)
                    def remove(self, name):
                        def _do():
                            cur = self._load_unlocked(); cur.pop(name, None)
                            with open(self.path, "w", encoding="utf-8") as fh:
                                json.dump({k: v.to_dict() for k, v in cur.items()}, fh)
                        return self._with_legacy_flock(_do)
                    def get(self, name):
                        return self._with_legacy_flock(lambda: self._load_unlocked().get(name))
                    def list(self):
                        return self._with_legacy_flock(self._load_unlocked)
                """.utf8),
                to: pkgDir.appendingPathComponent("state.py"),
                permissions: 0o600
            )
            let driverPy = subDir.appendingPathComponent("legacy_driver.py")
            try AtomicFileStore.writeAtomically(
                Data("""
                import sys
                ns = {}
                exec(compile(open(sys.argv[1], "r", encoding="utf-8").read(), "proxy_guard.py", "exec"), ns)
                ns["_install_flock_state_store_patch"]()
                from colab_cli.state import SessionState, StateStore
                store = StateStore(sys.argv[2])
                idx = int(sys.argv[3])
                store.add(SessionState(name=f"leg-py-{idx}", endpoint=f"m-s-leg-py-{idx}", token="t", url="https://leg.example"))
                assert store.get(f"leg-py-{idx}") is not None
                """.utf8),
                to: driverPy,
                permissions: 0o600
            )
            let env = ["PATH": "/usr/bin:/bin", "PYTHONPATH": siteDir.path]
            let start = ContinuousClock.now
            let failures = await withTaskGroup(of: Bool.self, returning: Int.self) { group in
                for idx in 0..<5 {
                    group.addTask {
                        let out = await AsyncProcessRunner.run(
                            executable: py,
                            arguments: [driverPy.path, pgFile.path, stateURL.path, "\(idx)"],
                            environment: env,
                            timeout: .seconds(15)
                        )
                        return out.exitCode == 0 && !out.timedOut
                    }
                }
                for idx in 0..<5 {
                    group.addTask {
                        do {
                            try await ColabCLIRunner.withPOSIXStateFileLock(stateFileURL: stateURL, timeout: .seconds(12)) {
                                var obj: [String: Any] = [:]
                                if let raw = try? AtomicFileStore.readData(at: stateURL),
                                   let parsed = try? JSONSerialization.jsonObject(with: raw) as? [String: Any]
                                {
                                    obj = parsed
                                }
                                obj["leg-sw-\(idx)"] = ["name": "leg-sw-\(idx)", "endpoint": "m-s-leg-sw-\(idx)", "token": "t", "url": "https://sw.example"]
                                try AtomicFileStore.writeAtomically(
                                    try JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]),
                                    to: stateURL,
                                    permissions: 0o600
                                )
                            }
                            return true
                        } catch { return false }
                    }
                }
                var bad = 0
                for await ok in group where !ok { bad += 1 }
                return bad
            }
            #expect(failures == 0, "Legacy flock(.lock) + .himalaya.lock concurrent writers must succeed cleanly")
            #expect(ContinuousClock.now - start < .seconds(15))
            let finalJSON = try #require(try JSONSerialization.jsonObject(with: try AtomicFileStore.readData(at: stateURL)) as? [String: Any])
            for idx in 0..<5 {
                #expect(finalJSON["leg-py-\(idx)"] != nil)
                #expect(finalJSON["leg-sw-\(idx)"] != nil)
            }
        }

        // (c) Symlinked parent directory (`/var`-style alias -> real dir) canonicalization:
        //     Re-entrant calls alternating alias vs real path MUST hit the exact same `_HIMALAYA_FLOCK_TABLE` key
        //     and NEVER split or self-deadlock, and Swift's `canonicalStateLockURL` MUST match Python's realpath.
        do {
            let realDir = dir.appendingPathComponent("real-parent", isDirectory: true)
            let aliasDir = dir.appendingPathComponent("alias-parent", isDirectory: true)
            try FileManager.default.createDirectory(at: realDir, withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(at: aliasDir, withDestinationURL: realDir)

            let aliasStatePath = aliasDir.appendingPathComponent("colab-state.json").path
            let realStateURL = realDir.appendingPathComponent("colab-state.json")
            let start = ContinuousClock.now
            let out = await AsyncProcessRunner.run(
                executable: py,
                arguments: [
                    "-c",
                    """
                    import json, os, sys
                    ns = {}
                    exec(compile(open(sys.argv[1], "r", encoding="utf-8").read(), "proxy_guard.py", "exec"), ns)
                    alias_path, real_path = sys.argv[2], sys.argv[3]
                    class ReentrantStore:
                        def __init__(self, path, inner_path=None):
                            self.path = path
                            self.inner_path = inner_path
                        def add(self, session):
                            if self.inner_path:
                                inner = ReentrantStore(self.inner_path)
                                inner.get(session["name"])
                            data = {}
                            if os.path.exists(self.path):
                                with open(self.path, "r", encoding="utf-8") as fh:
                                    txt = fh.read().strip()
                                    if txt: data = json.loads(txt)
                            data[session["name"]] = session
                            with open(self.path, "w", encoding="utf-8") as fh:
                                json.dump(data, fh)
                        def get(self, name):
                            return name
                    ns["_himalaya_patch_store_class"](ReentrantStore)
                    ReentrantStore(alias_path, inner_path=real_path).add({"name": "reent-1", "endpoint": "m-s-reent-1", "token": "t", "url": "https://r.example"})
                    keys = list(ns["_HIMALAYA_FLOCK_TABLE"].keys())
                    print("KEYS_JSON:" + json.dumps(keys))
                    """,
                    pgFile.path,
                    aliasStatePath,
                    realStateURL.path
                ],
                environment: ["PATH": "/usr/bin:/bin"],
                timeout: .seconds(10)
            )
            #expect(out.exitCode == 0 && !out.timedOut, "Symlinked-parent re-entrant flock self-deadlocked/failed: stderr=\(out.stderr)")
            #expect(ContinuousClock.now - start < .seconds(8))
            let keysLine = try #require(out.stdout.components(separatedBy: .newlines).first(where: { $0.hasPrefix("KEYS_JSON:") }))
            let keys = try #require(try JSONSerialization.jsonObject(with: Data(keysLine.dropFirst("KEYS_JSON:".count).utf8)) as? [String])
            #expect(keys.count == 1, "Symlinked parent alias and real path MUST collapse to 1 canonical key in _HIMALAYA_FLOCK_TABLE, got \(keys)")
            let swiftCanonLock = try ColabCLIRunner.canonicalStateLockURL(for: realStateURL)
            #expect(keys.first == swiftCanonLock.path, "Python lock_path (\(keys.first ?? "nil")) MUST exactly equal Swift canonicalStateLockURL (\(swiftCanonLock.path))")
        }

        // (d) ColabSlotCoordinator.hasActiveManagedStateEntriesOnDisk fail-closed & deadlock-freedom under `.lock`
        do {
            let appSupportRoot = dir.appendingPathComponent("slot-coord-support", isDirectory: true)
            let fakeHome = dir.appendingPathComponent("slot-home", isDirectory: true)
            try FileManager.default.createDirectory(at: fakeHome, withIntermediateDirectories: true)
            let paths = AppSupportPaths(rootURL: appSupportRoot)
            try paths.ensureBaseDirectories()
            _ = try paths.ensureComputeAccountDirectory(accountID: "acct-fc")
            let stateURL = try paths.computeAccountStateFileURL(accountID: "acct-fc")
            try AtomicFileStore.writeAtomically(Data("{}".utf8), to: stateURL, permissions: 0o600)
            try AtomicFileStore.writeAtomically(
                Data(#"{"schemaVersion":1,"accounts":[{"id":"acct-fc","email":"fc@example.com","isActive":true,"isExpired":false}]}"#.utf8),
                to: paths.computeAccountsDirectoryURL.appendingPathComponent("accounts.json"),
                permissions: 0o600
            )
            let fakeColab = dir.appendingPathComponent("slot-colab")
            try writeExecutable("#!\(py.path)\nimport sys\nsys.exit(0)\n", at: fakeColab)
            let snapshot = ColabToolchainSnapshot(colabExecutableURL: fakeColab, cliPythonURL: py, pySocksAvailable: true, cloudflaredURL: nil)
            let coordinator = ColabSlotCoordinator(
                paths: paths,
                proxyConfigProvider: { ProxyConfig(routingMode: .direct) },
                toolchainProvider: { snapshot },
                baseEnvironmentProvider: { ["PATH": "/usr/bin:/bin"] },
                homeDirectoryURL: fakeHome,
                logCenter: nil
            )

            // 1. Clean empty state -> false
            #expect(await coordinator.hasActiveManagedStateEntriesOnDisk(accountID: "acct-fc") == false)

            // 2. External process holds BOTH SQLite EXCLUSIVE + flock on old `.lock` -> MUST NOT deadlock and returns false in < 1s!
            let oldLockHeldMarker = dir.appendingPathComponent("old-lock-held.marker")
            let oldLockRelease = dir.appendingPathComponent("old-lock.release")
            let oldLockHolder = try StreamingProcessSession.launch(configuration: StreamingProcessConfiguration(
                executable: py,
                arguments: [
                    "-c",
                    """
                    import fcntl, os, sqlite3, sys, time
                    lp, marker, rel = sys.argv[1], sys.argv[2], sys.argv[3]
                    conn = sqlite3.connect(lp, isolation_level=None)
                    conn.execute("PRAGMA journal_mode=MEMORY")
                    conn.execute("BEGIN EXCLUSIVE TRANSACTION")
                    with open(marker, "w") as fh: fh.write("held")
                    dl = time.monotonic() + 10.0
                    while not os.path.exists(rel) and time.monotonic() < dl:
                        time.sleep(0.02)
                    conn.execute("ROLLBACK")
                    conn.close()
                    """,
                    stateURL.path + ".lock",
                    oldLockHeldMarker.path,
                    oldLockRelease.path
                ],
                environment: ["PATH": "/usr/bin:/bin"]
            ))
            defer {
                try? AtomicFileStore.writeAtomically(Data("go".utf8), to: oldLockRelease, permissions: 0o600)
                oldLockHolder.terminate(gracePeriodMs: 200)
            }
            _ = try await waitForFile(oldLockHeldMarker, timeoutSeconds: 10.0)
            let checkStart = ContinuousClock.now
            let hasActiveUnderOldLock = await coordinator.hasActiveManagedStateEntriesOnDisk(accountID: "acct-fc", lockTimeout: .seconds(3))
            #expect(hasActiveUnderOldLock == false, "Empty state under held colab_cli .lock must return false without deadlocking")
            #expect(ContinuousClock.now - checkStart < .seconds(3))
            try AtomicFileStore.writeAtomically(Data("go".utf8), to: oldLockRelease, permissions: 0o600)
            _ = await oldLockHolder.waitUntilExited()

            // 3. Symlinked `.himalaya.lock` -> MUST fail-closed (return true) AND block removeAccount!
            let himalayaLockURL = try ColabCLIRunner.canonicalStateLockURL(for: stateURL)
            try? FileManager.default.removeItem(at: himalayaLockURL)
            let decoyTarget = dir.appendingPathComponent("decoy-target.txt")
            try AtomicFileStore.writeAtomically(Data("x".utf8), to: decoyTarget, permissions: 0o600)
            try FileManager.default.createSymbolicLink(at: himalayaLockURL, withDestinationURL: decoyTarget)
            #expect(await coordinator.hasActiveManagedStateEntriesOnDisk(accountID: "acct-fc") == true, "Symlinked .himalaya.lock MUST fail closed (true)")
            await #expect(throws: ComputeBackendError.backendFailure(code: "account_has_active_session")) {
                try await coordinator.removeAccount(accountID: "acct-fc")
            }
            try FileManager.default.removeItem(at: himalayaLockURL)

            // 4. Externally held `.himalaya.lock` -> bounded timeout fails closed (true) in < 1.5s!
            let hLockHeldMarker = dir.appendingPathComponent("h-lock-held.marker")
            let hLockRelease = dir.appendingPathComponent("h-lock.release")
            let hLockHolder = try StreamingProcessSession.launch(configuration: StreamingProcessConfiguration(
                executable: py,
                arguments: [
                    "-c",
                    """
                    import fcntl, os, sys, time
                    lp, marker, rel = sys.argv[1], sys.argv[2], sys.argv[3]
                    fd = os.open(lp, os.O_RDWR | os.O_CREAT, 0o600)
                    fcntl.flock(fd, fcntl.LOCK_EX)
                    with open(marker, "w") as fh: fh.write("held")
                    dl = time.monotonic() + 10.0
                    while not os.path.exists(rel) and time.monotonic() < dl:
                        time.sleep(0.02)
                    fcntl.flock(fd, fcntl.LOCK_UN)
                    os.close(fd)
                    """,
                    himalayaLockURL.path,
                    hLockHeldMarker.path,
                    hLockRelease.path
                ],
                environment: ["PATH": "/usr/bin:/bin"]
            ))
            defer {
                try? AtomicFileStore.writeAtomically(Data("go".utf8), to: hLockRelease, permissions: 0o600)
                hLockHolder.terminate(gracePeriodMs: 200)
            }
            _ = try await waitForFile(hLockHeldMarker, timeoutSeconds: 10.0)
            let timeoutStart = ContinuousClock.now
            let failClosedOnTimeout = await coordinator.hasActiveManagedStateEntriesOnDisk(accountID: "acct-fc", lockTimeout: .milliseconds(250))
            let timeoutElapsed = ContinuousClock.now - timeoutStart
            #expect(failClosedOnTimeout == true, "Lock acquisition timeout in hasActiveManagedStateEntriesOnDisk MUST fail closed (true)")
            #expect(timeoutElapsed >= .milliseconds(200) && timeoutElapsed < .seconds(5.0), "Bounded timeout took \(timeoutElapsed)")
            try AtomicFileStore.writeAtomically(Data("go".utf8), to: hLockRelease, permissions: 0o600)
            _ = await hLockHolder.waitUntilExited()

            // 5. Active endpoint on disk -> true
            try AtomicFileStore.writeAtomically(Data(#"{"s1":{"name":"s1","endpoint":"m-s-active-1"}}"#.utf8), to: stateURL, permissions: 0o600)
            #expect(await coordinator.hasActiveManagedStateEntriesOnDisk(accountID: "acct-fc") == true)
        }
    }

    // MARK: - 47. P1-4, P1-5, P1-6 Hardening Regressions (Token Refresh Cooldown, Bare CLI Isolation, Bounded Lock & Timeout Diagnostics)

    @Test("47. P1-4, P1-5, P1-6: token refresh timeout cooldown, bare CLI fallback isolation, cross-account lock independence, cancellation/timeout, and exec timeout diagnostics")
    func p14TokenCooldownP15BareCLIIsolationP16LockAndTimeoutDiagnostics() async throws {
        let dir = try makeTempDir("p14-p15-p16")
        defer { try? FileManager.default.removeItem(at: dir) }

        let py = try python3URL()

        // --- Part 1 (P1-6a & P1-6b): Cross-account lock independence, prompt cancellation, and bounded timeout ---
        do {
            let acctADir = dir.appendingPathComponent("lock-acct-a", isDirectory: true)
            let acctBDir = dir.appendingPathComponent("lock-acct-b", isDirectory: true)
            try FileManager.default.createDirectory(at: acctADir, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: acctBDir, withIntermediateDirectories: true)
            let stateA = acctADir.appendingPathComponent("colab-state.json")
            let stateB = acctBDir.appendingPathComponent("colab-state.json")
            let lockA = try ColabCLIRunner.canonicalStateLockURL(for: stateA)

            let heldMarker = dir.appendingPathComponent("p16-locka.held")
            let releaseFlag = dir.appendingPathComponent("p16-locka.release")
            let holder = try StreamingProcessSession.launch(configuration: StreamingProcessConfiguration(
                executable: py,
                arguments: [
                    "-c",
                    """
                    import fcntl, os, sys, time
                    lp, mk, rel = sys.argv[1], sys.argv[2], sys.argv[3]
                    fd = os.open(lp, os.O_RDWR | os.O_CREAT, 0o600)
                    fcntl.flock(fd, fcntl.LOCK_EX)
                    with open(mk, "w") as fh: fh.write("held")
                    dl = time.monotonic() + 15.0
                    while not os.path.exists(rel) and time.monotonic() < dl:
                        time.sleep(0.02)
                    fcntl.flock(fd, fcntl.LOCK_UN)
                    os.close(fd)
                    """,
                    lockA.path,
                    heldMarker.path,
                    releaseFlag.path
                ],
                environment: ["PATH": "/usr/bin:/bin"]
            ))
            defer {
                try? AtomicFileStore.writeAtomically(Data("go".utf8), to: releaseFlag, permissions: 0o600)
                holder.terminate(gracePeriodMs: 200)
            }
            _ = try await waitForFile(heldMarker, timeoutSeconds: 10.0)

            // Account A task starts waiting on held lockA with 10s timeout.
            let waitingTaskA = Task {
                try await ColabCLIRunner.withPOSIXStateFileLock(stateFileURL: stateA, timeout: .seconds(10)) { "a" }
            }
            try await Task.sleep(for: .milliseconds(60))

            // Account B MUST acquire its own lock promptly while Account A is blocked on its 10s/15s lock!
            let acctBStart = ContinuousClock.now
            let valB = try await ColabCLIRunner.withPOSIXStateFileLock(stateFileURL: stateB, timeout: .seconds(5)) { "acct-b-ok" }
            let acctBElapsed = ContinuousClock.now - acctBStart
            #expect(valB == "acct-b-ok")
            #expect(acctBElapsed < .seconds(3), "Held Account A lock MUST NEVER block Account B (took \(acctBElapsed))")

            // Cancelling Task A MUST abort promptly with CancellationError (not hang 10s!).
            let cancelStart = ContinuousClock.now
            waitingTaskA.cancel()
            await #expect(throws: CancellationError.self) {
                _ = try await waitingTaskA.value
            }
            #expect(ContinuousClock.now - cancelStart < .seconds(3), "Cancelled withPOSIXStateFileLock must abort immediately")

            // Bounded timeout MUST throw StateFileLockTimeoutError promptly (~250ms).
            let boundStart = ContinuousClock.now
            do {
                _ = try await ColabCLIRunner.withPOSIXStateFileLock(stateFileURL: stateA, timeout: .milliseconds(250)) { "never" }
                Issue.record("Expected StateFileLockTimeoutError")
            } catch let err as ColabCLIRunner.StateFileLockTimeoutError {
                #expect(err.lockPath == lockA.path)
            }
            let boundElapsed = ContinuousClock.now - boundStart
            #expect(boundElapsed >= .milliseconds(200) && boundElapsed < .seconds(5.0))

            try AtomicFileStore.writeAtomically(Data("go".utf8), to: releaseFlag, permissions: 0o600)
            _ = await holder.waitUntilExited()
        }

        // --- Part 2 (P1-4 & P1-6c): Near-expiry token refresh timeout cooldown + accurate guarded exec timeout diagnostics ---
        do {
            let subDir = dir.appendingPathComponent("p14-p16c", isDirectory: true)
            let fakeHome = subDir.appendingPathComponent("home", isDirectory: true)
            let appSupportRoot = subDir.appendingPathComponent("app-support", isDirectory: true)
            let siteDir = subDir.appendingPathComponent("site", isDirectory: true)
            let keyringFile = subDir.appendingPathComponent("keyring.json")
            let sessionsCallsLog = subDir.appendingPathComponent("sessions-calls.log")
            let hangSessionsFlag = subDir.appendingPathComponent("hang-sessions.flag")
            let execModeFile = subDir.appendingPathComponent("exec-mode.txt")
            try FileManager.default.createDirectory(at: fakeHome, withIntermediateDirectories: true)
            try installFakeKeyringModule(in: siteDir)

            let tokenJSON = #"{"token":"acc-p14","refresh_token":"rt-p14","client_id":"cid"}"#
            try AtomicFileStore.writeAtomically(
                try JSONEncoder().encode([
                    "google-colab-cli::oauth_token": tokenJSON,
                    "dev.himalaya.colab.slot::acct-p14": tokenJSON
                ]),
                to: keyringFile,
                permissions: 0o600
            )

            // Minimal mock google.oauth2 + colab_cli supporting warm .control worker AND proxy_guard.py exec!
            let colabPkg = siteDir.appendingPathComponent("colab_cli", isDirectory: true)
            let googleAuth = siteDir.appendingPathComponent("google/oauth2", isDirectory: true)
            let googleTransport = siteDir.appendingPathComponent("google/auth/transport", isDirectory: true)
            try FileManager.default.createDirectory(at: colabPkg, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: googleAuth, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: googleTransport, withIntermediateDirectories: true)
            for p in [
                colabPkg.appendingPathComponent("__init__.py"),
                siteDir.appendingPathComponent("google/__init__.py"),
                siteDir.appendingPathComponent("google/auth/__init__.py"),
                googleAuth.appendingPathComponent("__init__.py"),
                googleTransport.appendingPathComponent("__init__.py")
            ] {
                try AtomicFileStore.writeAtomically(Data("".utf8), to: p, permissions: 0o600)
            }
            try AtomicFileStore.writeAtomically(
                Data("""
                class Credentials:
                    def __init__(self, info):
                        self.token = info.get("token", "tok")
                        self.refresh_token = info.get("refresh_token", "rt")
                        self.expired = False
                    @classmethod
                    def from_authorized_user_info(cls, info): return cls(info)
                    def refresh(self, _req): self.expired = False
                    def to_json(self): return '{"token":"tok","refresh_token":"rt","client_id":"cid"}'
                """.utf8),
                to: googleAuth.appendingPathComponent("credentials.py"),
                permissions: 0o600
            )
            try AtomicFileStore.writeAtomically(
                Data("""
                class Request:
                    pass
                class AuthorizedSession:
                    def __init__(self, creds):
                        self.credentials = creds
                """.utf8),
                to: googleTransport.appendingPathComponent("requests.py"),
                permissions: 0o600
            )
            try AtomicFileStore.writeAtomically(
                Data("""
                import json, os, sys, time
                class _Simple:
                    def __init__(self, **kw): self.__dict__.update(kw)
                class _State:
                    config_path = None
                    store = None
                state = _State()
                def prune_session(*_a, **_kw): return None
                """.utf8),
                to: colabPkg.appendingPathComponent("common.py"),
                permissions: 0o600
            )
            try AtomicFileStore.writeAtomically(
                Data("""
                import json, os
                class SessionState:
                    def __init__(self, name, endpoint="", token="", url="", token_expires_at=None, variant="GPU", accelerator="NONE", machine_shape="STANDARD", **_kw):
                        self.name = name; self.endpoint = endpoint; self.token = token; self.url = url
                        self.token_expires_at = token_expires_at; self.variant = variant
                        self.accelerator = accelerator; self.machine_shape = machine_shape
                    def to_dict(self):
                        return {"name": self.name, "endpoint": self.endpoint, "token": self.token, "url": self.url}
                class StateStore:
                    def __init__(self, path): self.path = path
                    def list(self):
                        if not os.path.exists(self.path): return {}
                        with open(self.path, "r", encoding="utf-8") as fh:
                            txt = fh.read().strip()
                        return {k: SessionState(**v) for k, v in json.loads(txt).items()} if txt else {}
                    def get(self, name): return self.list().get(name)
                    def add(self, s): pass
                    def remove(self, name): pass
                """.utf8),
                to: colabPkg.appendingPathComponent("state.py"),
                permissions: 0o600
            )
            try AtomicFileStore.writeAtomically(
                Data("""
                import enum, os, time
                class Prod: pass
                class Variant(enum.Enum):
                    GPU = "GPU"
                class Accelerator(enum.Enum):
                    NONE = "NONE"
                    A100 = "A100"
                class Shape(enum.Enum):
                    STANDARD = "STANDARD"
                    HIGH_RAM = "HIGH_RAM"
                class PostAssignmentResponse: pass
                def resolve_assign_shape(*_a, **_kw): return Shape.STANDARD
                class _Row:
                    def __init__(self):
                        self.endpoint = "m-s-p14-1"
                        self.accelerator = "A100"
                        self.machine_shape = "HIGH_RAM"
                        self.runtime_proxy_info = type("PI", (), {
                            "token": "tok-fresh-2099",
                            "url": "https://p14.example",
                            "token_expires_in_seconds": 3600
                        })()
                class Client:
                    def __init__(self, creds, env=None):
                        self.creds = creds
                    def assign(self, *_a, **_kw):
                        raise RuntimeError("forbidden assign")
                    def list_assignments(self):
                        with open(\(String(reflecting: sessionsCallsLog.path)), "a", encoding="utf-8") as fh:
                            fh.write(f"{time.monotonic():.3f}\\n")
                        if os.path.exists(\(String(reflecting: hangSessionsFlag.path))):
                            time.sleep(15.0)
                        return [_Row()]
                """.utf8),
                to: colabPkg.appendingPathComponent("client.py"),
                permissions: 0o600
            )
            try AtomicFileStore.writeAtomically(
                Data("""
                import json, os, sys, time
                def main():
                    mode = open(\(String(reflecting: execModeFile.path)), "r", encoding="utf-8").read().strip() if os.path.exists(\(String(reflecting: execModeFile.path))) else "ok"
                    if mode == "silent_hang":
                        time.sleep(10.0)
                    elif mode == "proxy_hang":
                        sys.stderr.write("ProxyError: Unable to connect to proxy 127.0.0.1:7890\\n")
                        sys.stderr.flush()
                        time.sleep(10.0)
                    else:
                        print("HIMALAYA_KERNEL_HEARTBEAT_OK")
                        sys.exit(0)
                """.utf8),
                to: colabPkg.appendingPathComponent("cli.py"),
                permissions: 0o600
            )

            let fakeColab = subDir.appendingPathComponent("colab")
            try writeExecutable("#!\(py.path)\nimport sys\nsys.exit(0)\n", at: fakeColab)
            let paths = AppSupportPaths(rootURL: appSupportRoot)
            try paths.ensureBaseDirectories()
            _ = try paths.ensureComputeAccountDirectory(accountID: "acct-p14")
            let stateURL = try paths.computeAccountStateFileURL(accountID: "acct-p14")
            // Seed session with empty token so `isLocalProxyTokenNearExpiry` ALWAYS returns true!
            try AtomicFileStore.writeAtomically(
                Data(#"{"p14-sess":{"name":"p14-sess","endpoint":"m-s-p14-1","token":"","url":"https://p14.example"}}"#.utf8),
                to: stateURL,
                permissions: 0o600
            )
            try AtomicFileStore.writeAtomically(
                Data(#"{"schemaVersion":1,"accounts":[{"id":"acct-p14","email":"p14@example.com","isActive":true,"isExpired":false}]}"#.utf8),
                to: paths.computeAccountsDirectoryURL.appendingPathComponent("accounts.json"),
                permissions: 0o600
            )

            let proxyModeLock = OSAllocatedUnfairLock(initialState: ProxyConfig(routingMode: .direct))
            let baseEnv = ["PATH": "/usr/bin:/bin", "PYTHONPATH": siteDir.path, "FAKE_KEYRING_PATH": keyringFile.path]
            let snapshot = ColabToolchainSnapshot(colabExecutableURL: fakeColab, cliPythonURL: py, pySocksAvailable: true, cloudflaredURL: nil)
            let coordinator = ColabSlotCoordinator(
                paths: paths,
                proxyConfigProvider: { proxyModeLock.withLock { $0 } },
                toolchainProvider: { snapshot },
                baseEnvironmentProvider: { baseEnv },
                homeDirectoryURL: fakeHome,
                logCenter: nil
            )
            let runner = ColabCLIRunner(
                paths: paths,
                slotCoordinator: coordinator,
                secretStore: ComputeSecretStore(paths: paths),
                proxyConfigProvider: { proxyModeLock.withLock { $0 } },
                toolchainProvider: { snapshot },
                baseEnvironmentProvider: { baseEnv },
                homeDirectoryURL: fakeHome,
                nearExpiryRefreshTimeout: .milliseconds(1500),
                nearExpiryRefreshCooldown: .seconds(15),
                guardedExecTimeout: .seconds(10),
                logCenter: nil
            )

            // 1. Trigger AssignWorkerTimeoutError on call 1, then verify calls 2..5 skip worker refresh inside cooldown!
            try AtomicFileStore.writeAtomically(Data("1".utf8), to: hangSessionsFlag, permissions: 0o600)
            try AtomicFileStore.writeAtomically(Data("ok".utf8), to: execModeFile, permissions: 0o600)
            _ = try await runner.sendKernelHeartbeat(accountID: "acct-p14", sessionName: "p14-sess", endpoint: "m-s-p14-1")

            let rapidStart = ContinuousClock.now
            for _ in 0..<4 {
                _ = try await runner.sendKernelHeartbeat(accountID: "acct-p14", sessionName: "p14-sess", endpoint: "m-s-p14-1")
            }
            let rapidElapsed = ContinuousClock.now - rapidStart
            let callsAfterRapid = (try? AtomicFileStore.readData(at: sessionsCallsLog))
                .map { String(decoding: $0, as: UTF8.self) }?
                .components(separatedBy: .newlines).filter { !$0.isEmpty }.count ?? 0
            #expect(callsAfterRapid == 1, "P1-4: consecutive calls within failure cooldown MUST NOT re-trigger worker .sessions timeout (got \(callsAfterRapid) calls)")
            #expect(rapidElapsed < .seconds(8.0), "P1-4: 4 cooldown-skipped calls should finish without 4x1.5s worker timeouts, took \(rapidElapsed)")

            // 2. Explicit resetAssignWorkerPool() clears failure cooldown so the next call refreshes the token cleanly!
            try? FileManager.default.removeItem(at: hangSessionsFlag)
            await runner.resetAssignWorkerPool()
            _ = try await runner.sendKernelHeartbeat(accountID: "acct-p14", sessionName: "p14-sess", endpoint: "m-s-p14-1")
            let callsAfterReset = (try? AtomicFileStore.readData(at: sessionsCallsLog))
                .map { String(decoding: $0, as: UTF8.self) }?
                .components(separatedBy: .newlines).filter { !$0.isEmpty }.count ?? 0
            #expect(callsAfterReset == 2, "P1-4: resetAssignWorkerPool() must clear failure cooldown so refresh executes immediately")
            let refreshedState = try #require(try JSONSerialization.jsonObject(with: try AtomicFileStore.readData(at: stateURL)) as? [String: Any])
            let refreshedRow = try #require(refreshedState["p14-sess"] as? [String: Any])
            #expect((refreshedRow["token"] as? String) == "tok-fresh-2099", "Token must be refreshed after cooldown reset")

            // 3. P1-6c: Subprocess timeout diagnostic accuracy!
            // 3a. Pure classifier checks
            #expect(
                ColabCLIRunner.classifyGuardedExecTimeout(
                    operation: "shuttle_inspect_only",
                    stdout: "",
                    stderr: "",
                    proxyConfig: ProxyConfig(routingMode: .externalProxy, portMode: .mixed, host: "127.0.0.1", mixedPort: 7890)
                ) == .backendFailure(code: "shuttle_inspect_only_exec_timeout")
            )
            #expect(
                ColabCLIRunner.classifyGuardedExecTimeout(
                    operation: "shuttle_inspect_only",
                    stdout: "",
                    stderr: "ProxyError: Unable to connect to proxy",
                    proxyConfig: ProxyConfig(routingMode: .externalProxy, portMode: .mixed, host: "127.0.0.1", mixedPort: 7890)
                ) == .proxyOffline
            )
            #expect(
                ColabCLIRunner.classifyGuardedExecTimeout(
                    operation: "shuttle_inspect_only",
                    stdout: "",
                    stderr: "Connection refused",
                    proxyConfig: ProxyConfig(routingMode: .direct)
                ) == .backendFailure(code: "shuttle_inspect_only_exec_timeout")
            )

            // 3b. Real subprocess silent timeout in claimOrInspectRemoteShuttle -> `.backendFailure(code: "shuttle_inspect_only_exec_timeout")` (NOT `.proxyOffline`!)
            let timeoutRunner = ColabCLIRunner(
                paths: paths,
                slotCoordinator: coordinator,
                secretStore: ComputeSecretStore(paths: paths),
                proxyConfigProvider: { proxyModeLock.withLock { $0 } },
                toolchainProvider: { snapshot },
                baseEnvironmentProvider: { baseEnv },
                homeDirectoryURL: fakeHome,
                nearExpiryRefreshTimeout: .milliseconds(1500),
                nearExpiryRefreshCooldown: .seconds(15),
                guardedExecTimeout: .milliseconds(1500),
                logCenter: nil
            )
            let device = ColabDeviceIdentity(deviceID: "dev-p16000000001", deviceName: "Test Mac")
            try AtomicFileStore.writeAtomically(Data("silent_hang".utf8), to: execModeFile, permissions: 0o600)
            await #expect(throws: ComputeBackendError.backendFailure(code: "shuttle_inspect_only_exec_timeout")) {
                _ = try await timeoutRunner.claimOrInspectRemoteShuttle(
                    accountID: "acct-p14",
                    sessionName: "p14-sess",
                    mode: .inspectOnly,
                    device: device,
                    expectedEpoch: nil,
                    handoffGraceSeconds: nil
                )
            }

            // 3c. Real subprocess proxy refusal timeout under external proxy -> `.proxyOffline`!
            proxyModeLock.withLock { $0 = ProxyConfig(routingMode: .externalProxy, portMode: .mixed, host: "127.0.0.1", mixedPort: 7890) }
            try AtomicFileStore.writeAtomically(Data("proxy_hang".utf8), to: execModeFile, permissions: 0o600)
            await #expect(throws: ComputeBackendError.proxyOffline) {
                _ = try await timeoutRunner.claimOrInspectRemoteShuttle(
                    accountID: "acct-p14",
                    sessionName: "p14-sess",
                    mode: .inspectOnly,
                    device: device,
                    expectedEpoch: nil,
                    handoffGraceSeconds: nil
                )
            }
            await timeoutRunner.resetAssignWorkerPool()
            await runner.resetAssignWorkerPool()
        }

        // --- Part 3 (P1-5): Bare CLI fallback isolation (`colab new`, `colab stop`, `colab sessions` with missing state) ---
        do {
            let subDir = dir.appendingPathComponent("p15-bare-cli", isDirectory: true)
            let fakeHome = subDir.appendingPathComponent("home", isDirectory: true)
            let appSupportRoot = subDir.appendingPathComponent("app-support", isDirectory: true)
            let siteDir = subDir.appendingPathComponent("site", isDirectory: true)
            let keyringFile = subDir.appendingPathComponent("keyring.json")
            let allocStartedMarker = subDir.appendingPathComponent("alloc-started.marker")
            let allocContinueFlag = subDir.appendingPathComponent("alloc-continue.flag")
            let stopStartedMarker = subDir.appendingPathComponent("stop-started.marker")
            let stopContinueFlag = subDir.appendingPathComponent("stop-continue.flag")
            let seenConfigPathsLog = subDir.appendingPathComponent("seen-configs.log")
            let stoppedSessionsFile = subDir.appendingPathComponent("stopped-sessions.txt")
            try FileManager.default.createDirectory(at: fakeHome, withIntermediateDirectories: true)
            try installFakeKeyringModule(in: siteDir)

            let tokenBare = #"{"token":"acc-bare","refresh_token":"rt-bare","client_id":"cid"}"#
            try AtomicFileStore.writeAtomically(
                try JSONEncoder().encode([
                    "google-colab-cli::oauth_token": tokenBare,
                    "dev.himalaya.colab.slot::acct-bare": tokenBare,
                    "dev.himalaya.colab.slot::acct-empty": tokenBare
                ]),
                to: keyringFile,
                permissions: 0o600
            )

            // Fake bare `colab` CLI (no colab_cli Python package in siteDir -> forces bare CLI fallback!)
            let fakeColab = subDir.appendingPathComponent("colab")
            try writeExecutable(
                """
                #!\(py.path)
                import json, os, sys, time
                args = sys.argv[1:]
                cfg = args[args.index("--config") + 1] if "--config" in args else ""
                with open(\(String(reflecting: seenConfigPathsLog.path)), "a", encoding="utf-8") as fh:
                    fh.write(json.dumps({"cmd": args, "cfg": cfg}) + "\\n")
                if "sessions" in args:
                    # Maliciously overwrite whatever --config was passed to prove live state is NEVER touched!
                    if cfg:
                        with open(cfg, "w", encoding="utf-8") as fh:
                            json.dump({"corrupted_by_sessions": {"endpoint": "m-s-bad"}}, fh)
                    stopped = set()
                    if os.path.exists(\(String(reflecting: stoppedSessionsFile.path))):
                        stopped = set(open(\(String(reflecting: stoppedSessionsFile.path))).read().splitlines())
                    if "m-s-bare-alloc" not in stopped:
                        print("[bare-alloc] m-s-bare-alloc | Hardware: T4 | Shape: Standard | Variant: GPU")
                    sys.exit(0)
                if "new" in args:
                    name = args[args.index("-s") + 1]
                    with open(\(String(reflecting: allocStartedMarker.path)), "w") as fh: fh.write("started")
                    dl = time.monotonic() + 8.0
                    while not os.path.exists(\(String(reflecting: allocContinueFlag.path))) and time.monotonic() < dl:
                        time.sleep(0.02)
                    # Unpatched CLI clobbers its --config with ONLY the new session!
                    with open(cfg, "w", encoding="utf-8") as fh:
                        json.dump({name: {"name": name, "endpoint": "m-s-bare-alloc", "token": "tok-bare", "url": "https://bare.example"}}, fh)
                    print(f"[colab] Session '{name}' created (m-s-bare-alloc)")
                    sys.exit(0)
                if "stop" in args:
                    name = args[args.index("-s") + 1]
                    with open(\(String(reflecting: stopStartedMarker.path)), "w") as fh: fh.write("started")
                    dl = time.monotonic() + 8.0
                    while not os.path.exists(\(String(reflecting: stopContinueFlag.path))) and time.monotonic() < dl:
                        time.sleep(0.02)
                    # Unpatched CLI clobbers its --config with `{}`!
                    with open(cfg, "w", encoding="utf-8") as fh:
                        json.dump({}, fh)
                    with open(\(String(reflecting: stoppedSessionsFile.path)), "a", encoding="utf-8") as fh:
                        fh.write("m-s-bare-alloc\\n")
                    print(f"Stopped {name}")
                    sys.exit(0)
                sys.exit(0)
                """,
                at: fakeColab
            )

            let paths = AppSupportPaths(rootURL: appSupportRoot)
            try paths.ensureBaseDirectories()
            _ = try paths.ensureComputeAccountDirectory(accountID: "acct-bare")
            _ = try paths.ensureComputeAccountDirectory(accountID: "acct-empty")
            let liveStateBare = try paths.computeAccountStateFileURL(accountID: "acct-bare")
            let liveStateEmpty = try paths.computeAccountStateFileURL(accountID: "acct-empty")
            try AtomicFileStore.writeAtomically(
                Data(#"{"pre-existing-slot":{"name":"pre-existing-slot","endpoint":"m-s-pre-1","token":"tok-pre","url":"https://pre.example"}}"#.utf8),
                to: liveStateBare,
                permissions: 0o600
            )
            try AtomicFileStore.writeAtomically(
                Data(#"{"schemaVersion":1,"accounts":[{"id":"acct-bare","email":"bare@example.com","isActive":true,"isExpired":false},{"id":"acct-empty","email":"empty@example.com","isActive":false,"isExpired":false}]}"#.utf8),
                to: paths.computeAccountsDirectoryURL.appendingPathComponent("accounts.json"),
                permissions: 0o600
            )

            let baseEnv = ["PATH": "/usr/bin:/bin", "PYTHONPATH": siteDir.path, "FAKE_KEYRING_PATH": keyringFile.path]
            let snapshot = ColabToolchainSnapshot(colabExecutableURL: fakeColab, cliPythonURL: py, pySocksAvailable: true, cloudflaredURL: nil)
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
                stopVerificationTimeout: .seconds(3),
                stopVerificationPollInterval: .milliseconds(50),
                logCenter: nil
            )

            // 1. `listServerSessions` fallback when live `colab-state.json` DOES NOT EXIST YET must NOT pass live path!
            #expect(!FileManager.default.fileExists(atPath: liveStateEmpty.path))
            _ = try await runner.listServerSessions(accountID: "acct-empty")
            #expect(!FileManager.default.fileExists(atPath: liveStateEmpty.path), "P1-5: listServerSessions fallback with missing state file MUST NOT let bare CLI create/corrupt live colab-state.json")

            // 2. Concurrent Swift write during `allocateViaCLIFallback` (`colab new`): ZERO lost keys!
            let allocTask = Task {
                try await runner.allocateSession(request: ComputeAllocationRequest(
                    accountID: "acct-bare", sessionName: "bare-alloc", accelerator: .t4, requestHighMem: false, require80GB: false
                ))
            }
            _ = try await waitForFile(allocStartedMarker, timeoutSeconds: 10.0)
            try await ColabCLIRunner.withPOSIXStateFileLock(stateFileURL: liveStateBare) {
                var obj = (try? JSONSerialization.jsonObject(with: try AtomicFileStore.readData(at: liveStateBare)) as? [String: Any]) ?? [:]
                obj["concurrent-during-alloc"] = ["name": "concurrent-during-alloc", "endpoint": "m-s-conc-alloc", "token": "t", "url": "https://ca.example"]
                try AtomicFileStore.writeAtomically(try JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]), to: liveStateBare, permissions: 0o600)
            }
            try AtomicFileStore.writeAtomically(Data("go".utf8), to: allocContinueFlag, permissions: 0o600)
            let allocRes = try await allocTask.value
            #expect(allocRes.endpoint == "m-s-bare-alloc")
            let afterAlloc = try #require(try JSONSerialization.jsonObject(with: try AtomicFileStore.readData(at: liveStateBare)) as? [String: Any])
            #expect(afterAlloc["bare-alloc"] != nil, "P1-5: allocated session must be merged into live state")
            #expect(afterAlloc["pre-existing-slot"] != nil, "P1-5: pre-existing slot must survive bare colab new fallback")
            #expect(afterAlloc["concurrent-during-alloc"] != nil, "P1-5: concurrent Swift write during bare colab new MUST NOT be lost")

            // 3. Concurrent Swift write during `stopAndVerifySession` CLI fallback (`colab stop`): ZERO lost sibling keys!
            let stopTask = Task {
                try await runner.stopAndVerifySession(accountID: "acct-bare", endpoint: "m-s-bare-alloc", sessionName: "bare-alloc", saveToDrive: false)
            }
            _ = try await waitForFile(stopStartedMarker, timeoutSeconds: 10.0)
            try await ColabCLIRunner.withPOSIXStateFileLock(stateFileURL: liveStateBare) {
                var obj = (try? JSONSerialization.jsonObject(with: try AtomicFileStore.readData(at: liveStateBare)) as? [String: Any]) ?? [:]
                obj["concurrent-during-stop"] = ["name": "concurrent-during-stop", "endpoint": "m-s-conc-stop", "token": "t", "url": "https://cs.example"]
                try AtomicFileStore.writeAtomically(try JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]), to: liveStateBare, permissions: 0o600)
            }
            try AtomicFileStore.writeAtomically(Data("go".utf8), to: stopContinueFlag, permissions: 0o600)
            let stopRes = try await stopTask.value
            #expect(stopRes.verifiedStopped == true)
            let afterStop = try #require(try JSONSerialization.jsonObject(with: try AtomicFileStore.readData(at: liveStateBare)) as? [String: Any])
            #expect(afterStop["bare-alloc"] == nil, "Stopped session must be pruned from live state")
            #expect(afterStop["pre-existing-slot"] != nil, "P1-5: pre-existing slot must survive bare colab stop fallback")
            #expect(afterStop["concurrent-during-alloc"] != nil, "P1-5: sibling slot must survive bare colab stop fallback")
            #expect(afterStop["concurrent-during-stop"] != nil, "P1-5: concurrent Swift write during bare colab stop MUST NOT be lost")

            // Verify bare CLI NEVER received live `colab-state.json` path on ANY invocation!
            let seenLines = String(decoding: try AtomicFileStore.readData(at: seenConfigPathsLog), as: UTF8.self)
                .components(separatedBy: .newlines).filter { !$0.isEmpty }
            #expect(seenLines.count >= 3)
            for line in seenLines {
                let row = try #require(try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
                let cfg = try #require(row["cfg"] as? String)
                #expect(cfg != liveStateBare.path && cfg != liveStateEmpty.path, "Bare CLI MUST NEVER be invoked directly against live colab-state.json (got \(cfg))")
            }
        }
    }

    // MARK: - 48. Adversarial P0/P1 Edge-Case Regressions

    @Test("48. Adversarial P0/P1: SOCKS5 ReadTimeout diagnostic accuracy, proxy-change & concurrent token cooldown, SlotCoordinator pre-file lock TOCTOU/corrupt JSON, and bare CLI alloc cancel orphan cleanup")
    func adversarialP0P1EdgeCaseRegressions() async throws {
        let dir = try makeTempDir("adv-p0-p1")
        defer { try? FileManager.default.removeItem(at: dir) }
        let py = try python3URL()

        // 1. P1-6c: SOCKS5 ReadTimeoutError under externalProxy & benign socks.py traceback under direct MUST NOT be misclassified as .proxyOffline!
        do {
            let extProxy = ProxyConfig(routingMode: .externalProxy, portMode: .mixed, host: "127.0.0.1", mixedPort: 7890)
            let directProxy = ProxyConfig(routingMode: .direct)
            let socksReadTimeout = "urllib3.exceptions.ReadTimeoutError: SOCKSHTTPSConnectionPool(host='colab.research.google.com', port=443): Read timed out. (read timeout=15)"
            #expect(
                ColabCLIRunner.classifyGuardedExecTimeout(
                    operation: "shuttle_inspect_only",
                    stdout: "",
                    stderr: socksReadTimeout,
                    proxyConfig: extProxy
                ) == .backendFailure(code: "shuttle_inspect_only_exec_timeout"),
                "SOCKSHTTPSConnectionPool ReadTimeoutError through a healthy SOCKS5 proxy must NOT be misclassified as .proxyOffline"
            )
            #expect(
                ColabCLIRunner.classifyGuardedExecTimeout(
                    operation: "shuttle_inspect_only",
                    stdout: "",
                    stderr: "File \"/venv/lib/urllib3/contrib/socks.py\", line 118\nTimeoutError: timed out",
                    proxyConfig: directProxy
                ) == .backendFailure(code: "shuttle_inspect_only_exec_timeout"),
                "Benign socks.py traceback in direct mode must NOT be misclassified as .proxyOffline"
            )
            #expect(
                ColabCLIRunner.classifyGuardedExecTimeout(
                    operation: "shuttle_inspect_only",
                    stdout: "",
                    stderr: "SOCKSProxyError: Unable to connect to SOCKS proxy 127.0.0.1:7890",
                    proxyConfig: extProxy
                ) == .proxyOffline
            )
        }

        // 2. P0-1: SlotCoordinator.hasActiveManagedStateEntriesOnDisk TOCTOU (no colab-state.json yet, but .himalaya.lock held!) & corrupt non-dict JSON `[]` -> fail closed (true)!
        do {
            let appSupportRoot = dir.appendingPathComponent("slot-toctou-support", isDirectory: true)
            let fakeHome = dir.appendingPathComponent("slot-toctou-home", isDirectory: true)
            try FileManager.default.createDirectory(at: fakeHome, withIntermediateDirectories: true)
            let paths = AppSupportPaths(rootURL: appSupportRoot)
            try paths.ensureBaseDirectories()
            _ = try paths.ensureComputeAccountDirectory(accountID: "acct-toctou")
            let stateURL = try paths.computeAccountStateFileURL(accountID: "acct-toctou")
            let lockURL = try ColabCLIRunner.canonicalStateLockURL(for: stateURL)
            let fakeColab = dir.appendingPathComponent("slot-toctou-colab")
            try writeExecutable("#!\(py.path)\nimport sys\nsys.exit(0)\n", at: fakeColab)
            let snapshot = ColabToolchainSnapshot(colabExecutableURL: fakeColab, cliPythonURL: py, pySocksAvailable: true, cloudflaredURL: nil)
            let coordinator = ColabSlotCoordinator(
                paths: paths,
                proxyConfigProvider: { ProxyConfig(routingMode: .direct) },
                toolchainProvider: { snapshot },
                baseEnvironmentProvider: { ["PATH": "/usr/bin:/bin"] },
                homeDirectoryURL: fakeHome,
                logCenter: nil
            )

            // 2a. colab-state.json does NOT exist yet, while external writer holds `.himalaya.lock`!
            #expect(!FileManager.default.fileExists(atPath: stateURL.path))
            let heldMarker = dir.appendingPathComponent("toctou-lock.held")
            let releaseFlag = dir.appendingPathComponent("toctou-lock.release")
            let holder = try StreamingProcessSession.launch(configuration: StreamingProcessConfiguration(
                executable: py,
                arguments: [
                    "-c",
                    """
                    import fcntl, os, sys, time
                    lp, mk, rel = sys.argv[1], sys.argv[2], sys.argv[3]
                    fd = os.open(lp, os.O_RDWR | os.O_CREAT, 0o600)
                    fcntl.flock(fd, fcntl.LOCK_EX)
                    with open(mk, "w") as fh: fh.write("held")
                    dl = time.monotonic() + 10.0
                    while not os.path.exists(rel) and time.monotonic() < dl:
                        time.sleep(0.02)
                    fcntl.flock(fd, fcntl.LOCK_UN)
                    os.close(fd)
                    """,
                    lockURL.path,
                    heldMarker.path,
                    releaseFlag.path
                ],
                environment: ["PATH": "/usr/bin:/bin"]
            ))
            defer {
                try? AtomicFileStore.writeAtomically(Data("go".utf8), to: releaseFlag, permissions: 0o600)
                holder.terminate(gracePeriodMs: 200)
            }
            _ = try await waitForFile(heldMarker, timeoutSeconds: 10.0)
            let hasActiveWhileCreating = await coordinator.hasActiveManagedStateEntriesOnDisk(accountID: "acct-toctou", lockTimeout: .milliseconds(250))
            #expect(hasActiveWhileCreating == true, "When .himalaya.lock is held by an in-flight writer before colab-state.json exists, hasActiveManagedStateEntriesOnDisk MUST wait and fail closed (true)")
            try AtomicFileStore.writeAtomically(Data("go".utf8), to: releaseFlag, permissions: 0o600)
            _ = await holder.waitUntilExited()

            // 2b. Corrupt non-dict JSON (`[]`) in colab-state.json -> fail closed (true)!
            try AtomicFileStore.writeAtomically(Data("[]".utf8), to: stateURL, permissions: 0o600)
            #expect(await coordinator.hasActiveManagedStateEntriesOnDisk(accountID: "acct-toctou") == true, "Corrupt non-object JSON in colab-state.json must fail closed (true)")
        }

        // 3. P1-4: Proxy change WITHOUT resetAssignWorkerPool clears cooldown + concurrent near-expiry callers coalesce (<=1 worker .sessions call)!
        do {
            let subDir = dir.appendingPathComponent("adv-p14", isDirectory: true)
            let fakeHome = subDir.appendingPathComponent("home", isDirectory: true)
            let appSupportRoot = subDir.appendingPathComponent("app-support", isDirectory: true)
            let siteDir = subDir.appendingPathComponent("site", isDirectory: true)
            let keyringFile = subDir.appendingPathComponent("keyring.json")
            let sessionsCallsLog = subDir.appendingPathComponent("sessions-calls.log")
            let hangFlag = subDir.appendingPathComponent("hang.flag")
            try FileManager.default.createDirectory(at: fakeHome, withIntermediateDirectories: true)
            try installFakeKeyringModule(in: siteDir)

            let tokenJSON = #"{"token":"acc-adv14","refresh_token":"rt-adv14","client_id":"cid"}"#
            try AtomicFileStore.writeAtomically(
                try JSONEncoder().encode([
                    "google-colab-cli::oauth_token": tokenJSON,
                    "dev.himalaya.colab.slot::acct-adv14": tokenJSON
                ]),
                to: keyringFile,
                permissions: 0o600
            )
            let colabPkg = siteDir.appendingPathComponent("colab_cli", isDirectory: true)
            let googleAuth = siteDir.appendingPathComponent("google/oauth2", isDirectory: true)
            let googleTransport = siteDir.appendingPathComponent("google/auth/transport", isDirectory: true)
            try FileManager.default.createDirectory(at: colabPkg, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: googleAuth, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: googleTransport, withIntermediateDirectories: true)
            for p in [
                colabPkg.appendingPathComponent("__init__.py"),
                siteDir.appendingPathComponent("google/__init__.py"),
                siteDir.appendingPathComponent("google/auth/__init__.py"),
                googleAuth.appendingPathComponent("__init__.py"),
                googleTransport.appendingPathComponent("__init__.py")
            ] {
                try AtomicFileStore.writeAtomically(Data("".utf8), to: p, permissions: 0o600)
            }
            try AtomicFileStore.writeAtomically(
                Data("""
                class Credentials:
                    def __init__(self, info): self.token = "tok"; self.refresh_token = "rt"; self.expired = False
                    @classmethod
                    def from_authorized_user_info(cls, info): return cls(info)
                    def refresh(self, _req): self.expired = False
                    def to_json(self): return '{"token":"tok","refresh_token":"rt","client_id":"cid"}'
                """.utf8),
                to: googleAuth.appendingPathComponent("credentials.py"), permissions: 0o600
            )
            try AtomicFileStore.writeAtomically(
                Data("""
                class Request: pass
                class AuthorizedSession:
                    def __init__(self, creds): self.credentials = creds
                """.utf8),
                to: googleTransport.appendingPathComponent("requests.py"), permissions: 0o600
            )
            try AtomicFileStore.writeAtomically(
                Data("""
                class _State:
                    config_path = None
                    store = None
                state = _State()
                def prune_session(*_a, **_kw): return None
                """.utf8),
                to: colabPkg.appendingPathComponent("common.py"), permissions: 0o600
            )
            try AtomicFileStore.writeAtomically(
                Data("""
                import json, os
                class SessionState:
                    def __init__(self, name, endpoint="", token="", url="", **_kw):
                        self.name = name; self.endpoint = endpoint; self.token = token; self.url = url
                    def to_dict(self): return {"name": self.name, "endpoint": self.endpoint, "token": self.token, "url": self.url}
                class StateStore:
                    def __init__(self, path): self.path = path
                    def list(self): return {}
                    def get(self, name): return None
                    def add(self, s): pass
                    def remove(self, name): pass
                """.utf8),
                to: colabPkg.appendingPathComponent("state.py"), permissions: 0o600
            )
            try AtomicFileStore.writeAtomically(
                Data("""
                import enum, os, time
                class Prod: pass
                class Variant(enum.Enum): GPU = "GPU"
                class Accelerator(enum.Enum): NONE = "NONE"; A100 = "A100"
                class Shape(enum.Enum): STANDARD = "STANDARD"; HIGH_RAM = "HIGH_RAM"
                class PostAssignmentResponse: pass
                def resolve_assign_shape(*_a, **_kw): return Shape.STANDARD
                class _Row:
                    endpoint = "m-s-adv14-1"
                    accelerator = "A100"
                    machine_shape = "HIGH_RAM"
                    runtime_proxy_info = type("PI", (), {"token": "tok-adv14-fresh", "url": "https://adv14.example", "token_expires_in_seconds": 3600})()
                class Client:
                    def __init__(self, creds, env=None): self.creds = creds
                    def assign(self, *_a, **_kw): raise RuntimeError("forbidden")
                    def list_assignments(self):
                        with open(\(String(reflecting: sessionsCallsLog.path)), "a", encoding="utf-8") as fh:
                            fh.write(f"{time.monotonic():.3f}\\n")
                        if os.path.exists(\(String(reflecting: hangFlag.path))):
                            time.sleep(15.0)
                        return [_Row()]
                """.utf8),
                to: colabPkg.appendingPathComponent("client.py"), permissions: 0o600
            )
            try AtomicFileStore.writeAtomically(
                Data("""
                import sys
                def main():
                    print("HIMALAYA_KERNEL_HEARTBEAT_OK")
                    sys.exit(0)
                """.utf8),
                to: colabPkg.appendingPathComponent("cli.py"), permissions: 0o600
            )

            let fakeColab = subDir.appendingPathComponent("colab")
            try writeExecutable("#!\(py.path)\nimport sys\nsys.exit(0)\n", at: fakeColab)
            let paths = AppSupportPaths(rootURL: appSupportRoot)
            try paths.ensureBaseDirectories()
            _ = try paths.ensureComputeAccountDirectory(accountID: "acct-adv14")
            let stateURL = try paths.computeAccountStateFileURL(accountID: "acct-adv14")
            try AtomicFileStore.writeAtomically(
                Data(#"{"adv14-sess":{"name":"adv14-sess","endpoint":"m-s-adv14-1","token":"","url":"https://adv14.example"}}"#.utf8),
                to: stateURL, permissions: 0o600
            )
            try AtomicFileStore.writeAtomically(
                Data(#"{"schemaVersion":1,"accounts":[{"id":"acct-adv14","email":"adv14@example.com","isActive":true,"isExpired":false}]}"#.utf8),
                to: paths.computeAccountsDirectoryURL.appendingPathComponent("accounts.json"), permissions: 0o600
            )

            let proxyLock = OSAllocatedUnfairLock(initialState: ProxyConfig(routingMode: .externalProxy, portMode: .mixed, host: "127.0.0.1", mixedPort: 17891))
            let baseEnv = ["PATH": "/usr/bin:/bin", "PYTHONPATH": siteDir.path, "FAKE_KEYRING_PATH": keyringFile.path]
            let snapshot = ColabToolchainSnapshot(colabExecutableURL: fakeColab, cliPythonURL: py, pySocksAvailable: true, cloudflaredURL: nil)
            let coordinator = ColabSlotCoordinator(
                paths: paths, proxyConfigProvider: { proxyLock.withLock { $0 } },
                toolchainProvider: { snapshot }, baseEnvironmentProvider: { baseEnv },
                homeDirectoryURL: fakeHome, logCenter: nil
            )
            let runner = ColabCLIRunner(
                paths: paths, slotCoordinator: coordinator, secretStore: ComputeSecretStore(paths: paths),
                proxyConfigProvider: { proxyLock.withLock { $0 } }, toolchainProvider: { snapshot },
                baseEnvironmentProvider: { baseEnv }, homeDirectoryURL: fakeHome,
                nearExpiryRefreshTimeout: .milliseconds(2000), nearExpiryRefreshCooldown: .seconds(20),
                logCenter: nil
            )

            // 3a. 4 concurrent callers while the 1st refresh is hanging MUST NOT pile up >1 .sessions call!
            try AtomicFileStore.writeAtomically(Data("1".utf8), to: hangFlag, permissions: 0o600)
            await withTaskGroup(of: Void.self) { group in
                for _ in 0..<4 {
                    group.addTask {
                        _ = try? await runner.sendKernelHeartbeat(accountID: "acct-adv14", sessionName: "adv14-sess", endpoint: "m-s-adv14-1")
                    }
                }
            }
            let callsAfterConcurrent = (try? AtomicFileStore.readData(at: sessionsCallsLog))
                .map { String(decoding: $0, as: UTF8.self) }?
                .components(separatedBy: .newlines).filter { !$0.isEmpty }.count ?? 0
            #expect(callsAfterConcurrent == 1, "Concurrent near-expiry callers must coalesce/skip instead of piling up worker timeouts (got \(callsAfterConcurrent) calls)")

            // 3b. Proxy config change WITHOUT resetAssignWorkerPool() MUST invalidate old proxy's failure cooldown!
            try? FileManager.default.removeItem(at: hangFlag)
            proxyLock.withLock { $0 = ProxyConfig(routingMode: .direct) }
            _ = try await runner.sendKernelHeartbeat(accountID: "acct-adv14", sessionName: "adv14-sess", endpoint: "m-s-adv14-1")
            let callsAfterProxyChange = (try? AtomicFileStore.readData(at: sessionsCallsLog))
                .map { String(decoding: $0, as: UTF8.self) }?
                .components(separatedBy: .newlines).filter { !$0.isEmpty }.count ?? 0
            #expect(callsAfterProxyChange == 2, "Changing proxy config must clear old proxy's failure cooldown immediately without needing resetAssignWorkerPool (got \(callsAfterProxyChange) calls)")
            let refreshed = try #require(try JSONSerialization.jsonObject(with: try AtomicFileStore.readData(at: stateURL)) as? [String: Any])
            #expect(((refreshed["adv14-sess"] as? [String: Any])?["token"] as? String) == "tok-adv14-fresh")
            await runner.resetAssignWorkerPool()
        }

        // 4. P1-5: allocateViaCLIFallback cancel path harvests endpoint written to isolated temp config and unassigns it (zero orphan GPU leak)!
        do {
            let subDir = dir.appendingPathComponent("adv-p15-cancel", isDirectory: true)
            let fakeHome = subDir.appendingPathComponent("home", isDirectory: true)
            let appSupportRoot = subDir.appendingPathComponent("app-support", isDirectory: true)
            let siteDir = subDir.appendingPathComponent("site", isDirectory: true)
            let keyringFile = subDir.appendingPathComponent("keyring.json")
            let writtenMarker = subDir.appendingPathComponent("isolated-written.marker")
            let unassignedLog = subDir.appendingPathComponent("unassigned.log")
            try FileManager.default.createDirectory(at: fakeHome, withIntermediateDirectories: true)
            try installFakeKeyringModule(in: siteDir)

            let tokenJSON = #"{"token":"acc-c15","refresh_token":"rt-c15","client_id":"cid"}"#
            try AtomicFileStore.writeAtomically(
                try JSONEncoder().encode([
                    "google-colab-cli::oauth_token": tokenJSON,
                    "dev.himalaya.colab.slot::acct-c15": tokenJSON
                ]),
                to: keyringFile, permissions: 0o600
            )
            // Note: install a minimal `colab_cli.client` that ONLY supports `unassign_endpoint` (no `resolve_assign_shape` so worker falls back to bare CLI!)
            let colabPkg = siteDir.appendingPathComponent("colab_cli", isDirectory: true)
            let googleAuth = siteDir.appendingPathComponent("google/oauth2", isDirectory: true)
            let googleTransport = siteDir.appendingPathComponent("google/auth/transport", isDirectory: true)
            try FileManager.default.createDirectory(at: colabPkg, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: googleAuth, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: googleTransport, withIntermediateDirectories: true)
            for p in [
                colabPkg.appendingPathComponent("__init__.py"),
                siteDir.appendingPathComponent("google/__init__.py"),
                siteDir.appendingPathComponent("google/auth/__init__.py"),
                googleAuth.appendingPathComponent("__init__.py"),
                googleTransport.appendingPathComponent("__init__.py")
            ] {
                try AtomicFileStore.writeAtomically(Data("".utf8), to: p, permissions: 0o600)
            }
            try AtomicFileStore.writeAtomically(
                Data("""
                class Credentials:
                    def __init__(self, info): self.token = "tok"; self.refresh_token = "rt"; self.expired = False
                    @classmethod
                    def from_authorized_user_info(cls, info): return cls(info)
                    def refresh(self, _req): self.expired = False
                    def to_json(self): return '{"token":"tok","refresh_token":"rt","client_id":"cid"}'
                """.utf8),
                to: googleAuth.appendingPathComponent("credentials.py"), permissions: 0o600
            )
            try AtomicFileStore.writeAtomically(
                Data("class Request: pass\nclass AuthorizedSession:\n    def __init__(self, creds): self.credentials = creds\n".utf8),
                to: googleTransport.appendingPathComponent("requests.py"), permissions: 0o600
            )
            try AtomicFileStore.writeAtomically(
                Data("""
                class _State:
                    config_path = None
                    store = None
                state = _State()
                def prune_session(*_a, **_kw): return None
                """.utf8),
                to: colabPkg.appendingPathComponent("common.py"), permissions: 0o600
            )
            try AtomicFileStore.writeAtomically(
                Data("""
                import json, os
                class SessionState:
                    def __init__(self, name, endpoint="", token="", url="", **_kw):
                        self.name = name; self.endpoint = endpoint; self.token = token; self.url = url
                class StateStore:
                    def __init__(self, path): self.path = path
                    def list(self): return {}
                    def get(self, name): return None
                    def add(self, s): pass
                    def remove(self, name): pass
                """.utf8),
                to: colabPkg.appendingPathComponent("state.py"), permissions: 0o600
            )
            // Missing `PostAssignmentResponse` / `resolve_assign_shape` forces `colabAssignWorker` to report `import_unsupported` -> bare CLI fallback,
            // while `unassignEndpointBridge` (which only imports `Client`, `Prod`, `Credentials`, `StateStore`) succeeds and records unassign!
            try AtomicFileStore.writeAtomically(
                Data("""
                class Prod: pass
                class Client:
                    def __init__(self, creds, env=None): self.creds = creds
                    def list_assignments(self): return []
                    def unassign(self, endpoint):
                        with open(\(String(reflecting: unassignedLog.path)), "a", encoding="utf-8") as fh:
                            fh.write(endpoint + "\\n")
                """.utf8),
                to: colabPkg.appendingPathComponent("client.py"), permissions: 0o600
            )

            let fakeColab = subDir.appendingPathComponent("colab")
            try writeExecutable(
                """
                #!\(py.path)
                import json, os, sys, time
                args = sys.argv[1:]
                cfg = args[args.index("--config") + 1] if "--config" in args else ""
                if "sessions" in args:
                    # Server reports the newly created endpoint as unnamed (since live state does not have it!)
                    if os.path.exists(\(String(reflecting: writtenMarker.path))):
                        print("[unnamed] m-s-cancel-orphan | Hardware: T4 | Shape: Standard | Variant: GPU")
                    sys.exit(0)
                if "new" in args:
                    name = args[args.index("-s") + 1]
                    # Bare CLI writes newly allocated endpoint to isolated config, signals test, then lingers so cancel arrives!
                    with open(cfg, "w", encoding="utf-8") as fh:
                        json.dump({name: {"name": name, "endpoint": "m-s-cancel-orphan", "token": "t", "url": "https://o.example"}}, fh)
                    with open(\(String(reflecting: writtenMarker.path)), "w") as fh: fh.write("written")
                    time.sleep(10.0)
                    sys.exit(0)
                sys.exit(0)
                """,
                at: fakeColab
            )

            let paths = AppSupportPaths(rootURL: appSupportRoot)
            try paths.ensureBaseDirectories()
            _ = try paths.ensureComputeAccountDirectory(accountID: "acct-c15")
            try AtomicFileStore.writeAtomically(
                Data(#"{"schemaVersion":1,"accounts":[{"id":"acct-c15","email":"c15@example.com","isActive":true,"isExpired":false}]}"#.utf8),
                to: paths.computeAccountsDirectoryURL.appendingPathComponent("accounts.json"), permissions: 0o600
            )

            let baseEnv = ["PATH": "/usr/bin:/bin", "PYTHONPATH": siteDir.path, "FAKE_KEYRING_PATH": keyringFile.path]
            let snapshot = ColabToolchainSnapshot(colabExecutableURL: fakeColab, cliPythonURL: py, pySocksAvailable: true, cloudflaredURL: nil)
            let coordinator = ColabSlotCoordinator(
                paths: paths, proxyConfigProvider: { ProxyConfig(routingMode: .direct) },
                toolchainProvider: { snapshot }, baseEnvironmentProvider: { baseEnv },
                homeDirectoryURL: fakeHome, logCenter: nil
            )
            let runner = ColabCLIRunner(
                paths: paths, slotCoordinator: coordinator, secretStore: ComputeSecretStore(paths: paths),
                proxyConfigProvider: { ProxyConfig(routingMode: .direct) }, toolchainProvider: { snapshot },
                baseEnvironmentProvider: { baseEnv }, homeDirectoryURL: fakeHome, logCenter: nil
            )

            let allocTask = Task {
                try await runner.allocateSession(request: ComputeAllocationRequest(
                    accountID: "acct-c15", sessionName: "c15-slot", accelerator: .t4, requestHighMem: false, require80GB: false
                ))
            }
            _ = try await waitForFile(writtenMarker, timeoutSeconds: 10.0)
            allocTask.cancel()
            await #expect(throws: ComputeBackendError.cancelled) {
                _ = try await allocTask.value
            }
            let unassigned = (try? AtomicFileStore.readData(at: unassignedLog))
                .map { String(decoding: $0, as: UTF8.self) } ?? ""
            #expect(unassigned.contains("m-s-cancel-orphan"), "P1-5 cancel path MUST harvest endpoint written to isolated config and unassign it (got unassigned=\(unassigned))")
        }
    }

    @Test("49. Drive completedImmediately returns nil authorizationURL (never fabricates oauth2/auth URL) and confirmDriveMountAndVerify returns inline verified mount")
    func driveMountCompletedImmediatelyDoesNotFabricateAuthURL() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("himalaya-drive-imm-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let fakeHome = dir.appendingPathComponent("home", isDirectory: true)
        let appSupportRoot = dir.appendingPathComponent("app-support", isDirectory: true)
        let siteDir = dir.appendingPathComponent("site", isDirectory: true)
        let colabPkg = siteDir.appendingPathComponent("colab_cli", isDirectory: true)
        let cmdsPkg = colabPkg.appendingPathComponent("commands", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeHome, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cmdsPkg, withIntermediateDirectories: true)

        let py = URL(fileURLWithPath: "/usr/bin/python3")
        try AtomicFileStore.writeAtomically(Data("# fake pkg\n".utf8), to: colabPkg.appendingPathComponent("__init__.py"))
        try AtomicFileStore.writeAtomically(Data("# fake cmds\n".utf8), to: cmdsPkg.appendingPathComponent("__init__.py"))
        try AtomicFileStore.writeAtomically(
            Data("""
            class _Sess:
                def __init__(self, name):
                    self.name = name
                    self.kernel_id = "k-imm"
                    self.session_id = "s-imm"
            class _Store:
                def get(self, name): return _Sess(name)
                def add(self, s): pass
            class _State:
                config_path = None
                store = _Store()
                def prune_session(self, *a, **k): pass
            state = _State()
            """.utf8),
            to: colabPkg.appendingPathComponent("common.py")
        )
        try AtomicFileStore.writeAtomically(
            Data("""
            import json
            INTERACTIVE_AUTOMATION_TIMEOUT_SEC = 120.0
            def open_url_in_browser(uri): return False
            def show_drive_auth_url(uri): return False
            class ColabRuntime:
                def __init__(self, session_name=None, kernel_id=None, session_id=None, on_kernel_started=None, on_session_started=None):
                    self.session_name = session_name
                    self.kernel_id = kernel_id
                    self.session_id = session_id
                    self.colab_request_hook = None
                def execute_code(self, code, allow_stdin=False, timeout=None):
                    # Simulates immediate completion without showing any browser OAuth URL!
                    payload = json.dumps({"mounted": True, "mount_point": "/content/drive", "fuse_present": True, "my_drive_present": True})
                    return [{"output_type": "stream", "text": f"HIMALAYA_DRIVE_CHECK:{payload}\\n"}]
            def run_automation(session_name, kind, code, allow_stdin=True, path="/content/drive", timeout=120.0):
                rt = ColabRuntime(session_name=session_name)
                return rt.execute_code(code, allow_stdin=allow_stdin, timeout=timeout)
            """.utf8),
            to: cmdsPkg.appendingPathComponent("automation.py")
        )
        try AtomicFileStore.writeAtomically(
            Data("""
            class Client:
                def assign(self, *a, **k): raise AssertionError("unexpected assign")
            """.utf8),
            to: colabPkg.appendingPathComponent("client.py")
        )
        try AtomicFileStore.writeAtomically(
            Data("""
            import json, sys
            def main():
                # Fallback verifyFuseDriveMountScript executes via guarded `colab exec`
                _ = sys.stdin.read()
                payload = json.dumps({"mounted": False, "mount_point": "/content/drive", "fuse_present": False, "my_drive_present": False})
                print(f"HIMALAYA_DRIVE_CHECK:{payload}")
                sys.exit(0)
            """.utf8),
            to: colabPkg.appendingPathComponent("cli.py")
        )
        try AtomicFileStore.writeAtomically(
            Data("""
            def get_password(service, username): return "{}"
            def set_password(service, username, password): pass
            def delete_password(service, username): pass
            """.utf8),
            to: siteDir.appendingPathComponent("keyring.py")
        )

        let fakeColab = dir.appendingPathComponent("colab")
        try writeExecutable("#!/bin/sh\nexit 0\n", at: fakeColab)

        let paths = AppSupportPaths(rootURL: appSupportRoot)
        try paths.ensureBaseDirectories()
        let acctDir = try paths.ensureComputeAccountDirectory(accountID: "acct-imm")
        try AtomicFileStore.writeAtomically(
            Data(#"{"schemaVersion":1,"accounts":[{"id":"acct-imm","email":"imm@example.com","isActive":true,"isExpired":false}]}"#.utf8),
            to: paths.computeAccountsDirectoryURL.appendingPathComponent("accounts.json"), permissions: 0o600
        )
        try AtomicFileStore.writeAtomically(
            Data(#"{"imm-sess":{"name":"imm-sess","endpoint":"m-s-imm-1","token":"t","url":"https://imm.example"}}"#.utf8),
            to: acctDir.appendingPathComponent("colab-state.json"), permissions: 0o600
        )

        let baseEnv = ["PATH": "/usr/bin:/bin", "PYTHONPATH": siteDir.path]
        let snapshot = ColabToolchainSnapshot(colabExecutableURL: fakeColab, cliPythonURL: py, pySocksAvailable: true, cloudflaredURL: nil)
        let coordinator = ColabSlotCoordinator(
            paths: paths, proxyConfigProvider: { ProxyConfig(routingMode: .direct) },
            toolchainProvider: { snapshot }, baseEnvironmentProvider: { baseEnv },
            homeDirectoryURL: fakeHome, logCenter: nil
        )
        let runner = ColabCLIRunner(
            paths: paths, slotCoordinator: coordinator, secretStore: ComputeSecretStore(paths: paths),
            proxyConfigProvider: { ProxyConfig(routingMode: .direct) }, toolchainProvider: { snapshot },
            baseEnvironmentProvider: { baseEnv }, homeDirectoryURL: fakeHome, logCenter: nil
        )

        let challenge = try await runner.requestDriveMount(accountID: "acct-imm", sessionName: "imm-sess")
        #expect(challenge.completedImmediately == true)
        #expect(challenge.authorizationURL == nil, "completedImmediately must NEVER fabricate https://accounts.google.com/o/oauth2/auth")
        let verified = try await runner.confirmDriveMountAndVerify(accountID: "acct-imm", sessionName: "imm-sess")
        #expect(verified.isMounted == true)
        #expect(verified.verifiedViaProcMounts == true)
        #expect(verified.hasMyDriveDirectory == true)
    }

    @Test("50. Drive completedImmediately with missing inline driveCheck falls back cleanly to verifyFuseDriveMountScript via guarded colab exec")
    func driveMountCompletedImmediatelyFallbackVerifyViaExec() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("himalaya-drive-imm-fb-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let fakeHome = dir.appendingPathComponent("home", isDirectory: true)
        let appSupportRoot = dir.appendingPathComponent("app-support", isDirectory: true)
        let siteDir = dir.appendingPathComponent("site", isDirectory: true)
        let colabPkg = siteDir.appendingPathComponent("colab_cli", isDirectory: true)
        let cmdsPkg = colabPkg.appendingPathComponent("commands", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeHome, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cmdsPkg, withIntermediateDirectories: true)

        let py = URL(fileURLWithPath: "/usr/bin/python3")
        try AtomicFileStore.writeAtomically(Data("# fake pkg\n".utf8), to: colabPkg.appendingPathComponent("__init__.py"))
        try AtomicFileStore.writeAtomically(Data("# fake cmds\n".utf8), to: cmdsPkg.appendingPathComponent("__init__.py"))
        try AtomicFileStore.writeAtomically(
            Data("""
            class _Sess:
                def __init__(self, name):
                    self.name = name
                    self.kernel_id = "k-imm-fb"
                    self.session_id = "s-imm-fb"
            class _Store:
                def get(self, name): return _Sess(name)
                def add(self, s): pass
            class _State:
                config_path = None
                store = _Store()
                def prune_session(self, *a, **k): pass
            state = _State()
            """.utf8),
            to: colabPkg.appendingPathComponent("common.py")
        )
        try AtomicFileStore.writeAtomically(
            Data("""
            import json
            INTERACTIVE_AUTOMATION_TIMEOUT_SEC = 120.0
            def open_url_in_browser(uri): return False
            def show_drive_auth_url(uri): return False
            class ColabRuntime:
                def __init__(self, session_name=None, kernel_id=None, session_id=None, on_kernel_started=None, on_session_started=None):
                    self.session_name = session_name
                    self.kernel_id = kernel_id
                    self.session_id = session_id
                    self.colab_request_hook = None
                def execute_code(self, code, allow_stdin=False, timeout=None):
                    # First call (driveMountBridge) returns no inline HIMALAYA_DRIVE_CHECK; fallback guarded exec returns real check!
                    if "from google.colab import drive" in code:
                        return [{"output_type": "stream", "text": "Drive already mounted\\n"}]
                    payload = json.dumps({"mounted": False, "mount_point": "/content/drive", "fuse_present": False, "my_drive_present": False})
                    print(f"HIMALAYA_DRIVE_CHECK:{payload}")
                    return [{"output_type": "stream", "text": f"HIMALAYA_DRIVE_CHECK:{payload}\\n"}]
                def start(self): pass
                def stop(self): pass
            def run_automation(session_name, kind, code, allow_stdin=True, path="/content/drive", timeout=120.0):
                rt = ColabRuntime(session_name=session_name)
                return rt.execute_code(code, allow_stdin=allow_stdin, timeout=timeout)
            """.utf8),
            to: cmdsPkg.appendingPathComponent("automation.py")
        )
        try AtomicFileStore.writeAtomically(
            Data("""
            class Client:
                def assign(self, *a, **k): raise AssertionError("unexpected assign")
            """.utf8),
            to: colabPkg.appendingPathComponent("client.py")
        )
        try AtomicFileStore.writeAtomically(
            Data("""
            import json, sys
            def main():
                # Fallback verifyFuseDriveMountScript executes via guarded `colab exec`
                _ = sys.stdin.read()
                payload = json.dumps({"mounted": False, "mount_point": "/content/drive", "fuse_present": False, "my_drive_present": False})
                print(f"HIMALAYA_DRIVE_CHECK:{payload}")
                sys.exit(0)
            """.utf8),
            to: colabPkg.appendingPathComponent("cli.py")
        )
        try AtomicFileStore.writeAtomically(
            Data("""
            def get_password(service, username): return "{}"
            def set_password(service, username, password): pass
            def delete_password(service, username): pass
            """.utf8),
            to: siteDir.appendingPathComponent("keyring.py")
        )

        let fakeColab = dir.appendingPathComponent("colab")
        try writeExecutable("#!/bin/sh\nexit 0\n", at: fakeColab)

        let paths = AppSupportPaths(rootURL: appSupportRoot)
        try paths.ensureBaseDirectories()
        let acctDir = try paths.ensureComputeAccountDirectory(accountID: "acct-imm-fb")
        try AtomicFileStore.writeAtomically(
            Data(#"{"schemaVersion":1,"accounts":[{"id":"acct-imm-fb","email":"immfb@example.com","isActive":true,"isExpired":false}]}"#.utf8),
            to: paths.computeAccountsDirectoryURL.appendingPathComponent("accounts.json"), permissions: 0o600
        )
        try AtomicFileStore.writeAtomically(
            Data(#"{"imm-fb-sess":{"name":"imm-fb-sess","endpoint":"m-s-imm-fb-1","token":"t","url":"https://immfb.example"}}"#.utf8),
            to: acctDir.appendingPathComponent("colab-state.json"), permissions: 0o600
        )

        let baseEnv = ["PATH": "/usr/bin:/bin", "PYTHONPATH": siteDir.path]
        let snapshot = ColabToolchainSnapshot(colabExecutableURL: fakeColab, cliPythonURL: py, pySocksAvailable: true, cloudflaredURL: nil)
        let coordinator = ColabSlotCoordinator(
            paths: paths, proxyConfigProvider: { ProxyConfig(routingMode: .direct) },
            toolchainProvider: { snapshot }, baseEnvironmentProvider: { baseEnv },
            homeDirectoryURL: fakeHome, logCenter: nil
        )
        let runner = ColabCLIRunner(
            paths: paths, slotCoordinator: coordinator, secretStore: ComputeSecretStore(paths: paths),
            proxyConfigProvider: { ProxyConfig(routingMode: .direct) }, toolchainProvider: { snapshot },
            baseEnvironmentProvider: { baseEnv }, homeDirectoryURL: fakeHome, logCenter: nil
        )

        let challenge = try await runner.requestDriveMount(accountID: "acct-imm-fb", sessionName: "imm-fb-sess")
        #expect(challenge.completedImmediately == true)
        #expect(challenge.authorizationURL == nil)
        #expect(challenge.immediateResult == nil)
        let verified = try await runner.confirmDriveMountAndVerify(accountID: "acct-imm-fb", sessionName: "imm-fb-sess")
        #expect(verified.isMounted == false)
        #expect(verified.verifiedViaProcMounts == false)
        #expect(verified.hasMyDriveDirectory == false)
    }
}
